# Configure OpenBao for Forgejo Actions. Idempotent: rerun it after editing.
#
# Runs as a privileged client: log in first (`bao login`, which stores the
# token in ~/.vault-token) or export BAO_TOKEN, with the root token from
# `bao operator init` or an admin token. BAO_ADDR is set system-wide on romeo;
# on sierra run it as `romeo-bao bootstrap`.
#
# What it sets up:
#   ci/                 KV v2 mount. Secrets for a repo live at
#                       ci/<owner>/<repo>/<name>.
#   auth/jwt            trusts Forgejo's Actions OIDC issuer.
#   role forgejo-actions
#                       any job of a repo owned by one of $OWNERS that asked
#                       for audience $AUDIENCE. The token's identity alias is
#                       the repository ("owner/repo").
#   policy forgejo-actions
#                       read ci/<that repo>/*, templated on the alias, so one
#                       role serves every repo and none can read another's.
#   policy admin        everything except what only root can do, for the
#                       per-machine admin tokens (e.g. sierra's), so the root
#                       token can stay in Bitwarden. Mint one with:
#                         bao token create -orphan -policy=admin \
#                           -display-name=sierra -period=720h
#                       -orphan so revoking root, or another token, does not
#                       take it down too; -period so it never hits a max TTL
#                       but lapses after 30 days unused (`bao token renew`).
#                       Longer periods are clamped to the 32-day system max.
#
# The audit device is not here: OpenBao only accepts audit devices declared
# in its config (../openbao.nix).

if [ "$(bao status -format=json 2>/dev/null | jq -r .initialized)" != true ]; then
  echo "OpenBao at ${BAO_ADDR:-?} is not initialised yet: run 'bao operator init' first." >&2
  exit 1
fi
if ! bao token lookup >/dev/null 2>&1; then
  echo "Not logged in: run 'bao login' with the root token (or export BAO_TOKEN)." >&2
  exit 1
fi

ISSUER="https://git.bcnelson.dev/api/actions"
AUDIENCE="https://bao.romeo.b.nel.family"
# Forgejo users/orgs whose repos may log in. JSON list.
OWNERS='["bcnelson"]'

if ! bao secrets list -format=json | jq -e '."ci/"' >/dev/null; then
  bao secrets enable -path=ci -version=2 kv
fi

if ! bao auth list -format=json | jq -e '."jwt/"' >/dev/null; then
  bao auth enable jwt
fi

bao write auth/jwt/config \
  oidc_discovery_url="$ISSUER" \
  bound_issuer="$ISSUER"

accessor=$(bao auth list -format=json | jq -r '."jwt/".accessor')

# The alias name is the `repository` claim (user_claim below), e.g.
# "bcnelson/nix-config", so this resolves to ci/data/bcnelson/nix-config/*.
#
# Since 2.6 (CVE-2026-71543) OpenBao refuses a substitution containing "/"
# unless the policy opts in, and Forgejo has no claim with the bare repo name.
# Opting in is safe here: the value is the Forgejo-signed `repository` claim,
# whose two halves Forgejo limits to [A-Za-z0-9_.-], with the owner pinned by
# the role's bound_claims. The only slash is the owner/name separator, and it
# cannot reach a path outside ci/<owner>/<repo>/. Wildcards stay refused.
# (`bao policy write` has no flag for it, hence the raw sys/policy write.)
policy=$(
  cat <<EOF
path "ci/data/{{identity.entity.aliases.${accessor}.name}}/*" {
  capabilities = ["read"]
}
path "ci/metadata/{{identity.entity.aliases.${accessor}.name}}/*" {
  capabilities = ["read", "list"]
}
EOF
)
jq -n --arg policy "$policy" '{policy: $policy, allow_slashes_in_identity_templates: true}' |
  bao write sys/policy/forgejo-actions -

bao policy write admin - <<'EOF'
path "*" {
  capabilities = ["create", "read", "update", "patch", "delete", "list", "sudo"]
}
EOF

jq -n \
  --arg aud "$AUDIENCE" \
  --argjson owners "$OWNERS" \
  '{
    role_type: "jwt",
    bound_audiences: [$aud],
    bound_claims: { repository_owner: $owners },
    user_claim: "repository",
    claim_mappings: {
      ref: "ref",
      ref_protected: "ref_protected",
      event_name: "event_name",
      workflow: "workflow",
      actor: "actor",
      sha: "sha"
    },
    token_policies: ["forgejo-actions"],
    token_ttl: "15m",
    token_max_ttl: "1h"
  }' | bao write auth/jwt/role/forgejo-actions -

# ---- APK signing (bcnelson/oscar-os) ----
# apk/                Transit mount holding the release keys of the apps
#                     oscar-os publishes for other Android devices. Keys are
#                     made offline, backed up to Bitwarden, then imported
#                     non-exportable by oscar-os's scripts/signing-key.sh;
#                     nothing here creates or deletes a key.
#   oscar-<app>       release key, usable only by role apk-<app>: a push of
#                     the tag <app>-v* in $APK_REPO.
#   oscar-dev         the .dev builds' key, usable by role apk-dev: a push to
#                     main in $APK_REPO.
# A role's token can call sign/ on its one key and read its public key; no
# role can read ci/, and the forgejo-actions role cannot reach apk/.
APK_REPO="bcnelson/oscar-os"
APK_APPS=(assist launcher automate)

if ! bao secrets list -format=json | jq -e '."apk/"' >/dev/null; then
  bao secrets enable -path=apk transit
fi

apk_role() { # apk_role ROLE POLICY KEY REF-GLOB [REPO]
  local role="$1" policy="$2" key="$3" ref="$4" repo="${5:-$APK_REPO}"
  bao policy write "$policy" - <<EOF
path "apk/sign/$key" { capabilities = ["update"] }
path "apk/sign/$key/*" { capabilities = ["update"] }
path "apk/keys/$key" { capabilities = ["read"] }
EOF
  # glob: only the ref has a wildcard; repository and event_name match exactly.
  jq -n \
    --arg aud "$AUDIENCE" --arg repo "$repo" --arg ref "$ref" --arg policy "$policy" \
    '{
      role_type: "jwt",
      bound_audiences: [$aud],
      bound_claims_type: "glob",
      bound_claims: { repository: $repo, ref: $ref, event_name: "push" },
      user_claim: "repository",
      claim_mappings: { ref: "ref", workflow: "workflow", actor: "actor", sha: "sha" },
      token_policies: [$policy],
      token_no_default_policy: true,
      token_ttl: "15m",
      token_max_ttl: "30m"
    }' | bao write "auth/jwt/role/$role" -
}

for app in "${APK_APPS[@]}"; do
  apk_role "apk-$app" "apk-sign-$app" "oscar-$app" "refs/tags/$app-v*"
done
apk_role apk-dev apk-sign-dev oscar-dev "refs/heads/main"

# ---- APK signing (home-first/homefirst) ----
# Same mount and role shape, a different repo. The JWT mount itself trusts any
# repo on git.bcnelson.dev; each role binds its one repository exactly (only
# forgejo-actions is limited to $OWNERS), so this is no wider than oscar's.
#   homefirst-tendant  tendant release key, role apk-homefirst-tendant: a push
#                      of a CalVer tag (refs/tags/YYYY.M.NN[-beta.N|-rc.N]).
#   homefirst-dev      the dev.homefirst.tendant.dev builds' key, role
#                      apk-homefirst-dev: a push to main.
# Keys are imported by homefirst's own scripts/signing-key.sh.
HOMEFIRST_REPO="home-first/homefirst"
apk_role apk-homefirst-tendant apk-sign-homefirst-tendant homefirst-tendant "refs/tags/20*" "$HOMEFIRST_REPO"
apk_role apk-homefirst-dev apk-sign-homefirst-dev homefirst-dev "refs/heads/main" "$HOMEFIRST_REPO"

missing=()
for key in "${APK_APPS[@]/#/oscar-}" oscar-dev homefirst-tendant homefirst-dev; do
  bao read "apk/keys/$key" >/dev/null 2>&1 || missing+=("$key")
done
[ ${#missing[@]} = 0 ] ||
  echo "APK keys not imported yet: ${missing[*]} (oscar-os / homefirst: scripts/signing-key.sh)."

echo "OpenBao configured: role forgejo-actions, secrets under ci/<owner>/<repo>/, policy admin, APK signing roles apk-<app>, apk-dev and apk-homefirst-{tendant,dev}."
