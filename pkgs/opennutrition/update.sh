#!/usr/bin/env nix-shell
#!nix-shell -i bash -p curl jq nix gnused
# shellcheck shell=bash
# Moves pins.json to upstream's newest release. Pre-releases are skipped. Run
# from anywhere in the repo, then .forgejo/scripts/check-opennutrition.sh, and
# commit pkgs/opennutrition with a pathspec.
#
# The npm hash is learned by building the fetcher with a fake one. That fetcher
# applies oidc.patch too, so a patch that no longer fits stops here, with the
# rejected hunks in the log.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
# Forgejo and Foreman both use shallow disposable clones.
flake=$root
if [[ $(git rev-parse --is-shallow-repository) == true ]]; then
  flake="path:$root"
fi
pins=$root/pkgs/opennutrition/pins.json

tag=$(curl -fsSL https://api.github.com/repos/DuarteSantos8/openNutrition/releases/latest | jq -r .tag_name)
version=${tag#v}
if [[ ! $version =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
  echo "unexpected release tag: $tag" >&2
  exit 1
fi
old=$(jq -r .version "$pins")
# Never backwards: upstream pulling a release must not downgrade a database
# that has already been migrated.
if [[ $(printf '%s\n' "$old" "$version" | sort -V | tail -n1) == "$old" ]]; then
  echo "openNutrition already at $old (latest release: $version)"
  exit 0
fi

write() { # hash npmDepsHash
  jq -n --arg v "$version" --arg h "$1" --arg n "$2" \
    '{version: $v, hash: $h, npmDepsHash: $n}' >"$pins.tmp"
  mv "$pins.tmp" "$pins"
}

hash=$(nix flake prefetch --json "github:DuarteSantos8/openNutrition/$tag" | jq -r .hash)
write "$hash" sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
log=$(nix build --no-link "$flake#opennutrition.npmDeps" -L 2>&1) || true
npm=$(sed -n 's/^ *got: *//p' <<<"$log" | head -n1)
if [[ -z $npm ]]; then
  printf '%s\n' "$log" >&2
  echo "the npm fetcher reported no hash (does oidc.patch still apply?)" >&2
  exit 1
fi
write "$hash" "$npm"
echo "openNutrition $old -> $version"
