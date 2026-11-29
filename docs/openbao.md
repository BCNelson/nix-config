# OpenBao for Forgejo Actions

OpenBao runs on romeo at `https://bao.romeo.b.nel.family` and is reachable
from the tailnet only (including job containers on romeo's runner). It is
configured in `nixos/romeo/services/openbao.nix`; auth, policies and mounts
come from `openbao-bootstrap` (`nixos/romeo/services/openbao/bootstrap.sh`).

## Storing a secret

Secrets for a repo live under `ci/<owner>/<repo>/`. A job of that repo can
read them and nothing else.

```
bao kv put -mount=ci bcnelson/my-repo/deploy token=...
```

## Reading it from a workflow

The job needs `enable-openid-connect: true`, and has to ask for the audience
`https://bao.romeo.b.nel.family`. Fork pull requests get no ID token, so they
cannot log in.

```yaml
jobs:
  deploy:
    runs-on: docker
    enable-openid-connect: true
    steps:
      - name: Fetch secrets from OpenBao
        run: |
          BAO=https://bao.romeo.b.nel.family
          jwt=$(curl -fsS -H "Authorization: Bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" \
            "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$BAO" | jq -r .value)
          token=$(jq -n --arg jwt "$jwt" '{role: "forgejo-actions", jwt: $jwt}' \
            | curl -fsS -X POST --data @- "$BAO/v1/auth/jwt/login" | jq -r .auth.client_token)
          echo "::add-mask::$token"
          secret=$(curl -fsS -H "X-Vault-Token: $token" \
            "$BAO/v1/ci/data/${{ github.repository }}/deploy" | jq -r .data.data.token)
          echo "::add-mask::$secret"
          echo "DEPLOY_TOKEN=$secret" >> "$GITHUB_ENV"
```

`hashicorp/vault-action` should also work with `method: jwt`, `role:
forgejo-actions` and `jwtGithubAudience: https://bao.romeo.b.nel.family`,
but it has not been tested against Forgejo.

## Operations

- **Seal:** static key from agenix (`openbao_unseal_key`), so OpenBao unseals
  itself at boot. The raft data in backups is useless without that key, and
  the key is useless without the master keys.
- **Data:** `/mnt/vault/data/level1/openbao` (snapshots, syncoid to vor, borg).
- **Recovery key and root token** came from the one-time `bao operator init`;
  both live in Bitwarden. The recovery key cannot unseal (the static seal
  does that); it mints a new root token when none is left.
- **Tokens:** sierra has its own orphan root-policy token (display name
  `sierra`) in `$XDG_CONFIG_HOME/openbao/token`, which `romeo-bao` reads.
  Make standalone tokens with `-orphan`: a plain `bao token create` makes a
  child, and revoking the parent revokes it too.
- **Lost every token (break glass):** needs root on romeo *and* the recovery
  key. OpenBao 2.7 refuses token-less generate-root on the tailnet listener,
  so it only works on romeo's private socket:

  ```
  ssh -t romeo.b.nel.family sudo openbao-generate-root
  ```

  It prompts for the recovery key and prints a new root token.
- **Audit log:** stdout, so it's in romeo's journal (`journalctl -u openbao`).
- **More owners:** edit `OWNERS` in `bootstrap.sh` (e.g. add `home-first`)
  and rerun `openbao-bootstrap`.

## APK signing (Transit)

`apk/` is a Transit mount with the release keys of the apps that
bcnelson/oscar-os publishes for other Android devices (oscar-os
`docs/key-policy.md`). The private keys are imported non-exportable, so
nothing can read them back over the API; jobs only get a signature.

| Key                                    | Role (`auth/jwt/role/…`) | Who can log in                          |
|----------------------------------------|--------------------------|-----------------------------------------|
| `oscar-assist`, `-launcher`, `-automate` | `apk-<app>`              | a push of tag `<app>-v*` in oscar-os    |
| `oscar-dev`                            | `apk-dev`                | a push to `main` in oscar-os            |

Each role's token (15 minutes, no `default` policy) can call
`apk/sign/<its key>` and read that key's public half. `openbao-bootstrap`
makes the mount, roles and policies but never a key: keys come from oscar-os's
`scripts/signing-key.sh` (Bitwarden backup first, then import). Apps are
listed in `APK_APPS` in `bootstrap.sh`.

A job logs in like the example above, with `role: "apk-<app>"`, then signs a
digest (RSA 4096 → SHA-512, as apksig does for keys over 3072 bits):

```
curl -fsS -H "X-Vault-Token: $token" -X POST \
  --data "{\"input\":\"$digest_b64\",\"prehashed\":true,\"signature_algorithm\":\"pkcs1v15\"}" \
  "$BAO/v1/apk/sign/oscar-assist/sha2-512"
```

What stops someone else signing: the role checks repository, ref and event in
Forgejo's signed ID token, so it comes down to who can push `*-v*` tags (and
`main`) to oscar-os. Protect those tags in Forgejo.

Limits of "non-exportable": root on romeo has the raft data and the unseal
key, so it has the keys; so does anyone with a backup of
`level1/openbao` *and* the agenix master key. The Bitwarden item is the
deliberate exportable copy.
