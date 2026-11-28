#!/usr/bin/env bash
# Proves the in-cluster OpenBao recovery path works: uses 3 of the 5 recovery keys (from the init file on nazgul) to mint a
# throwaway root token via `bao operator generate-root`, checks it with `token lookup`, then revokes it. Prints no secret.
# OpenBao 2.6 made generate-root an AUTHENTICATED endpoint (sys/generate-root-token), so this needs a token that may call it too:
# it uses the admin token saved next to the init file. What this proves: admin token + 3 recovery keys => a fresh root token.
# NOT proven: recovery from recovery keys alone with no valid token at all (2.6 docs do not say; see docs/openbao.md).
# See docs/openbao.md and k3s-experiments#30.
# Usage: scripts/openbao-verify-recovery.sh        (run from omen; needs ssh to nazgul and kubectl)
set -euo pipefail
DIR=${OPENBAO_DIR:-/mnt/primary_storage/openbao-cluster}
INIT=$DIR/openbao-init.txt
NAZGUL=${NAZGUL:-root@nazgul.taildd208.ts.net}
# The pod carries the Transit unseal token as BAO_TOKEN, which is not valid for this; replace it with the admin token.
AUTH=$(ssh "$NAZGUL" "cat $DIR/admin-token")
bx() { kubectl -n openbao exec -i openbao-0 -- env BAO_TOKEN="$AUTH" bao "$@"; }
jget() { python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }

# Make sure no earlier attempt is pending, then start a new one.
bx operator generate-root -cancel >/dev/null 2>&1 || true
START=$(bx operator generate-root -init -format=json)
NONCE=$(printf '%s' "$START" | jget nonce); OTP=$(printf '%s' "$START" | jget otp)
echo "generate-root started (nonce ${NONCE:0:8}...)"

ENC=""
for i in 1 2 3; do
  KEY=$(ssh "$NAZGUL" "awk -v n=$i '/^Recovery Key /{ if (\$3 == n\":\") print \$NF }' $INIT")
  [ -n "$KEY" ] || { echo "FAIL  recovery key $i not found in $INIT" >&2; bx operator generate-root -cancel >/dev/null 2>&1 || true; exit 1; }
  OUT=$(printf '%s\n' "$KEY" | bx operator generate-root -nonce="$NONCE" -format=json -)
  [ "$(printf '%s' "$OUT" | jget complete)" = True ] && ENC=$(printf '%s' "$OUT" | jget encoded_token)
  echo "  provided recovery key $i"
done
unset KEY
[ -n "$ENC" ] || { echo "FAIL  generate-root did not complete after 3 keys" >&2; exit 1; }

TOK=$(bx operator generate-root -decode="$ENC" -otp="$OTP")
POL=$(kubectl -n openbao exec -i openbao-0 -- env BAO_TOKEN="$TOK" bao token lookup -format=json | python3 -c 'import json,sys; print(",".join(json.load(sys.stdin)["data"]["policies"]))')
[ "$POL" = root ] && echo "PASS  recovery keys minted a working root token (policies: $POL)" || { echo "FAIL  token policies: $POL" >&2; exit 1; }
kubectl -n openbao exec -i openbao-0 -- env BAO_TOKEN="$TOK" bao token revoke -self >/dev/null
unset TOK
echo "PASS  throwaway root token revoked; the saved recovery keys are proven good"
