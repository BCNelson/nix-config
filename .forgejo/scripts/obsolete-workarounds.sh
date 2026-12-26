#!/usr/bin/env bash
# Print, as JSON, which entries of lib/workarounds.nix are no longer needed
# (see that file for the checks). Used by foreman's workaround-cleanup
# workflow; safe to run by hand: `.forgejo/scripts/obsolete-workarounds.sh`.
#
#   FLAKE        flake to read (default: .)
#   BUILD_TIMEOUT  seconds a "build" probe may take (default: 3600)
#
# Output: {"obsolete": [{"id", "description", "files", "undo"}...],
#          "kept": [{"id", "reason"}...]}
set -euo pipefail

flake=${FLAKE:-.}
build_timeout=${BUILD_TIMEOUT:-3600}

entries=$(nix eval --json "$flake#workarounds" --apply '
  ws: builtins.mapAttrs (_: w: {
    inherit (w) description files undo check;
    out = w.probe.outPath;
    drv = w.probe.drvPath;
  }) ws')

obsolete='[]'
kept='[]'
for id in $(jq -r 'keys[]' <<<"$entries"); do
  e=$(jq --arg id "$id" '.[$id]' <<<"$entries")
  check=$(jq -r .check <<<"$e")
  out=$(jq -r .out <<<"$e")
  drv=$(jq -r .drv <<<"$e")
  hash=$(basename "$out" | cut -d- -f1)
  reason=""
  case $check in
    cache)
      code=$(curl -s -o /dev/null -w '%{http_code}' "https://cache.nixos.org/$hash.narinfo" || echo 000)
      [ "$code" = 200 ] || reason="cache.nixos.org has no build of $(basename "$out") (HTTP $code)"
      ;;
    build)
      if ! timeout "$build_timeout" nix build --no-link "$drv^*" >/dev/null 2>&1; then
        reason="$(basename "$out") still fails to build (or timed out after ${build_timeout}s)"
      fi
      ;;
    *)
      reason="unknown check '$check'"
      ;;
  esac
  if [ -z "$reason" ]; then
    obsolete=$(jq --arg id "$id" --argjson e "$e" '. + [{id: $id, description: $e.description, files: $e.files, undo: $e.undo}]' <<<"$obsolete")
  else
    kept=$(jq --arg id "$id" --arg r "$reason" '. + [{id: $id, reason: $r}]' <<<"$kept")
  fi
done

jq -n --argjson o "$obsolete" --argjson k "$kept" '{obsolete: $o, kept: $k}'
