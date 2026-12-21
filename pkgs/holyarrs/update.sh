#!/usr/bin/env nix-shell
#!nix-shell -i bash -p curl jq nix gnused
# shellcheck shell=bash
# The single-quoted $names below are jq's variables, not the shell's.
# shellcheck disable=SC2016
# Moves pkgs/holyarrs to upstream's latest GitHub release. The dependency
# hashes are learned by building their fetchers with a fake hash. Run from
# anywhere in the repo, then `nix build .#holyarrs` (it also runs the
# patch's test) and commit pkgs/holyarrs with a pathspec. If
# ./key-for-person.patch no longer applies, rebase it on the new tag.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
dir=$root/pkgs/holyarrs
pin=$dir/source.json
repo=HolyArrs/HolyArrs
fake=sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

edit() { # jq-args...
  local tmp
  tmp=$(mktemp "$pin.XXXXXX")
  jq "$@" "$pin" >"$tmp"
  mv "$tmp" "$pin"
}

learn() { # flake attr built with a fake hash -> the real one
  local log
  log=$(nix build --no-link "$root#$1" 2>&1) || true
  sed -n 's/^ *got: *//p' <<<"$log" | head -n1 | grep . || {
    printf '%s\n' "$log" >&2
    echo "building $1 reported no hash" >&2
    exit 1
  }
}

# The patch is ours until upstream does #2514 (see package.nix).
issue=$(curl -fsSL "https://api.github.com/repos/$repo/issues/2514" | jq -r .state) || issue=unknown
if [[ $issue != open ]]; then
  echo "NOTE: HolyArrs#2514 is $issue: see the TODO in pkgs/holyarrs/package.nix about dropping key-for-person.patch" >&2
fi

version=$(curl -fsSL "https://api.github.com/repos/$repo/releases/latest" | jq -r .tag_name)
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "unexpected release tag '$version'" >&2
  exit 1
fi
if [[ $version == "$(jq -r .version "$pin")" ]]; then
  echo "holyarrs is already at $version"
  exit 0
fi

info=$(nix flake prefetch --json "github:$repo/$version")
src=$(jq -r .storePath <<<"$info")

gov=$(sed -n 's/^toolchain go\([0-9.]*\)$/\1/p' "$src/go.mod")
[[ -n $gov ]] || gov=$(sed -n 's/^go \([0-9.]*\)$/\1/p' "$src/go.mod")
if [[ $gov != 1.27.* ]]; then
  echo "go.mod wants Go $gov; package.nix builds with go_1_27. Change both." >&2
  exit 1
fi
goh=$(jq -r .go.hash "$pin")
if [[ $gov != "$(jq -r .go.version "$pin")" ]]; then
  goh=$(nix store prefetch-file --json "https://go.dev/dl/go$gov.src.tar.gz" | jq -r .hash)
fi

edit --arg v "$version" --arg h "$(jq -r .hash <<<"$info")" --arg gv "$gov" --arg gh "$goh" --arg f "$fake" \
  '.version = $v | .hash = $h | .go = {version: $gv, hash: $gh} | .npmDepsHash = $f | .vendorHash = $f'
edit --arg h "$(learn holyarrs.web.npmDeps)" '.npmDepsHash = $h'
edit --arg h "$(learn holyarrs.goModules)" '.vendorHash = $h'

echo "holyarrs -> $version"
