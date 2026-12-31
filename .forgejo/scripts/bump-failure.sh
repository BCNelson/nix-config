#!/usr/bin/env bash
set -euo pipefail
workflow=$1
[ -n "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" ] || { echo "no ID token (enable-openid-connect)"; exit 1; }
resp=$(curl -fsS -H "Authorization: bearer $ACTIONS_ID_TOKEN_REQUEST_TOKEN" "$ACTIONS_ID_TOKEN_REQUEST_URL&audience=$FOREMAN")
# {"value":"<jwt>"}, taken apart in plain shell.
jwt=${resp#*\"value\":\"}
jwt=${jwt%%\"*}
case "$jwt" in eyJ*) ;; *) echo "unexpected ID token response shape"; exit 1 ;; esac
if [ "$FOREMAN_TEST" = true ]; then
  input="{\"run_url\": \"$RUN_URL\", \"inject\": true, \"dry_run\": true, \"hosts\": [\"romeo-2\"]}"
else
  input="{\"run_url\": \"$RUN_URL\"}"
fi
trigger() {
  curl -fsS -m 30 "$@" -H "Authorization: Bearer $jwt" -H 'Content-Type: application/json' \
    -d "{\"input\": $input}" "$FOREMAN/api/v1/workflows/$workflow/trigger"
}
trigger --connect-to "foreman.h.b.nel.family:443:host.containers.internal:443" || trigger
echo
