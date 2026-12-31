#!/usr/bin/env bash
set -euo pipefail
kind=$1
api() { curl -fsS -m 30 -H "Authorization: token $TOKEN" -H 'Content-Type: application/json' "$@"; }
api "$API/pulls?state=open&limit=50" > /tmp/prs.json || { echo "::warning::could not list PRs"; exit 0; }
prs=$(jq -r --arg branch "foreman/$kind-fix" '.[] | select(.head.ref == $branch or ($branch == "foreman/flake-fix" and (.head.ref | startswith("foreman/flake-fix-")))) | .number' /tmp/prs.json) || { echo "::warning::could not parse PRs"; exit 0; }
for n in $prs; do
  echo "closing #$n"
  api -X POST -d "{\"body\": \"The daily $kind bump succeeded on its own ($RUN_URL), so this fix for an earlier failed bump is stale. Closing; foreman opens a fresh one if a later bump fails.\"}" "$API/issues/$n/comments" >/dev/null || true
  api -X PATCH -d '{"state": "closed"}' "$API/pulls/$n" >/dev/null || echo "::warning::could not close #$n"
done
[ -n "$prs" ] || echo "no open $kind-fix PR"
