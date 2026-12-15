#!/usr/bin/env nix-shell
#!nix-shell -i bash -p curl jq nix gnused
# shellcheck shell=bash
# Pins pkgs/holyarrs to upstream's latest GitHub release. Each release ships
# bare static binaries and a SHA256SUMS file; this checks the prefetched
# hashes against it before writing them.
set -euo pipefail

dir=$(cd "$(dirname "$0")" && pwd)
file=$dir/package.nix
repo=HolyArrs/HolyArrs

current=$(sed -n 's/^  version = "\(.*\)";/\1/p' "$file")
version=$(curl -fsSL "https://api.github.com/repos/$repo/releases/latest" | jq -r .tag_name)
if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "unexpected release tag '$version'" >&2
  exit 1
fi
if [[ $version == "$current" ]]; then
  echo "holyarrs is already at $version"
  exit 0
fi

sums=$(curl -fsSL "https://github.com/$repo/releases/download/$version/SHA256SUMS")
sed -i "s/^  version = \".*\";/  version = \"$version\";/" "$file"
for arch in amd64 arm64; do
  name=holyarrs_${version}_linux_$arch
  want=$(awk -v n="$name" '$2 == n { print $1 }' <<<"$sums")
  info=$(nix store prefetch-file --json "https://github.com/$repo/releases/download/$version/$name")
  got=$(nix hash convert --hash-algo sha256 --to base16 "$(jq -r .hash <<<"$info")")
  if [[ -z $want || $want != "$got" ]]; then
    echo "$name: SHA256SUMS says '$want', download is '$got'" >&2
    exit 1
  fi
  sri=$(jq -r .hash <<<"$info")
  # The hash line follows its arch line.
  sed -i "/arch = \"$arch\";/{n;s|hash = \".*\";|hash = \"$sri\";|}" "$file"
done

echo "holyarrs: $current -> $version"
