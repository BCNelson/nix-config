# Mint a new root token from the recovery key(s), with no existing token.
#
# Break glass: run as root on romeo. Reads recovery key shares from stdin,
# one per line (prompting when stdin is a terminal), and prints the new root
# token on stdout and nothing else there, so it can be piped:
#
#   sudo openbao-generate-root
#   printf '%s\n' "$key" | ssh romeo.b.nel.family sudo openbao-generate-root
#
# It talks to the recovery socket (../openbao.nix): the only listener serving
# the token-less /v1/sys/generate-root/* endpoints. The 2.7 bao CLI only uses
# the token-required /v1/sys/generate-root-token/*, and its -decode asks the
# server too, hence curl and a local decode.

sock=${OPENBAO_RECOVERY_SOCKET:-/run/openbao/recovery.sock}
[ -S "$sock" ] || { echo "no recovery socket at $sock (is openbao running?)" >&2; exit 1; }

api() { curl -fsS --unix-socket "$sock" "$@"; }

# A half-finished attempt would reject our nonce; start clean.
api -X DELETE http://localhost/v1/sys/generate-root/attempt >/dev/null
attempt=$(api -X PUT -d '{}' http://localhost/v1/sys/generate-root/attempt)
nonce=$(jq -r .nonce <<<"$attempt")
otp=$(jq -r .otp <<<"$attempt")
required=$(jq -r .required <<<"$attempt")

complete=false
for ((i = 1; i <= required; i++)); do
  if [ -t 0 ]; then
    read -rsp "Recovery key $i/$required (hidden): " key
    echo >&2
  else
    read -r key || { echo "expected $required recovery key(s) on stdin" >&2; break; }
  fi
  progress=$(jq -n --arg key "$key" --arg nonce "$nonce" '{key: $key, nonce: $nonce}' |
    api -X PUT --data @- http://localhost/v1/sys/generate-root/update) || {
    unset key
    api -X DELETE http://localhost/v1/sys/generate-root/attempt >/dev/null || true
    echo "the server rejected that key" >&2
    exit 1
  }
  unset key
  if [ "$(jq -r .complete <<<"$progress")" = true ]; then
    complete=true
    break
  fi
done

if [ "$complete" != true ]; then
  api -X DELETE http://localhost/v1/sys/generate-root/attempt >/dev/null || true
  echo "root generation did not complete" >&2
  exit 1
fi

# encoded_token = base64(token XOR otp)
python3 -I -c '
import base64, sys
enc = base64.b64decode(sys.argv[1] + "=" * (-len(sys.argv[1]) % 4))
print(bytes(a ^ b for a, b in zip(enc, sys.argv[2].encode())).decode())
' "$(jq -r .encoded_token <<<"$progress")" "$otp"
