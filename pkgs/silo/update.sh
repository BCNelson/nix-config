#!/usr/bin/env nix-shell
#!nix-shell -i bash -p curl jq nix gnused gawk
# shellcheck shell=bash
# The single-quoted $names below are jq's variables, not the shell's.
# shellcheck disable=SC2016
# Moves pkgs/silo's pins: the server to the newest commit on upstream's main
# (there are no releases; the version is the commit date), and silo-ffmpeg to
# the newest overlay release. The dependency hashes are learned by building
# their fetchers with a fake hash. Run from anywhere in the repo, then
# `nix build .#silo-server` and commit pkgs/silo with a pathspec.
#
# silo-ffmpeg refuses to build when nixpkgs' jellyfin-ffmpeg is not the one
# the overlay targets, so an overlay ahead of nixpkgs shows up as a build
# failure; keep the old ffmpeg pin until nixpkgs catches up.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
# Forgejo and Foreman both use shallow disposable clones.
flake=$root
if [[ $(git rev-parse --is-shallow-repository) == true ]]; then
  flake="path:$root"
fi
dir=$root/pkgs/silo
server=$dir/server.json
ffmpeg=$dir/ffmpeg.json
fake=sha256-AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

edit() { # file jq-args...
  local f=$1 tmp
  shift
  tmp=$(mktemp "$f.XXXXXX")
  jq "$@" "$f" >"$tmp"
  mv "$tmp" "$f"
}

learn() { # flake attr built with a fake hash -> the real one
  local log
  log=$(nix build --no-link "$flake#$1" 2>&1) || true
  sed -n 's/^ *got: *//p' <<<"$log" | head -n1 | grep . || {
    printf '%s\n' "$log" >&2
    echo "building $1 reported no hash" >&2
    exit 1
  }
}

# --- silo-ffmpeg ---
tag=$(curl -fsSL https://api.github.com/repos/Silo-Server/silo-ffmpeg/releases/latest | jq -r .tag_name)
fv=${tag#v}
if [[ $fv != "$(jq -r .version "$ffmpeg")" ]]; then
  fh=$(nix flake prefetch --json "github:Silo-Server/silo-ffmpeg/$tag" | jq -r .hash)
  edit "$ffmpeg" --arg v "$fv" --arg h "$fh" '.version = $v | .hash = $h'
  echo "silo-ffmpeg -> $fv"
fi

# --- silo-server ---
commit=$(curl -fsSL https://api.github.com/repos/Silo-Server/silo-server/commits/main)
rev=$(jq -r .sha <<<"$commit")
if [[ $rev == "$(jq -r .rev "$server")" ]]; then
  echo "silo-server already at ${rev:0:12}"
  exit 0
fi
date=$(jq -r .commit.committer.date <<<"$commit")
info=$(nix flake prefetch --json "github:Silo-Server/silo-server/$rev")
src=$(jq -r .storePath <<<"$info")

gov=$(sed -n 's/^toolchain go\([0-9.]*\)$/\1/p' "$src/go.mod")
[[ -n $gov ]] || gov=$(sed -n 's/^go \([0-9.]*\)$/\1/p' "$src/go.mod")
if [[ $gov != 1.27.* ]]; then
  echo "go.mod wants Go $gov; server.nix builds with go_1_27. Change both." >&2
  exit 1
fi
goh=$(jq -r .go.hash "$server")
if [[ $gov != "$(jq -r .go.version "$server")" ]]; then
  goh=$(nix store prefetch-file --json "https://go.dev/dl/go$gov.src.tar.gz" | jq -r .hash)
fi

edit "$server" --arg v "0-unstable-$(date -ud "$date" +%F)" --arg r "$rev" --arg d "$date" \
  --arg h "$(jq -r .hash <<<"$info")" --arg gv "$gov" --arg gh "$goh" --arg f "$fake" \
  '.version = $v | .rev = $r | .commitDate = $d | .hash = $h
   | .go = {version: $gv, hash: $gh} | .pnpmDepsHash = $f | .vendorHash = $f'
hash=$(learn silo-server.web.pnpmDeps)
edit "$server" --arg h "$hash" '.pnpmDepsHash = $h'
hash=$(learn silo-server.goModules)
edit "$server" --arg h "$hash" '.vendorHash = $h'

echo "silo-server -> ${rev:0:12} ($date)"
