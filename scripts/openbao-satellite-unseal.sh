#!/usr/bin/env bash
# Unseal the OpenBao Transit satellite on nazgul using the Shamir keys held in 1Password.
# Run from omen. The keys are NOT stored on nazgul; they are piped over SSH stdin to a
# local curl on nazgul and never written to disk or printed.
#
#   scripts/openbao-satellite-unseal.sh            # unseal if sealed (needs 3 of 5 keys)
#   scripts/openbao-satellite-unseal.sh --check    # verify the 1Password note only (counts, no keys)
#
# One `op item get` call => one 1Password prompt.
set -euo pipefail

ITEM="OpenBao satellite init"
VAULT="Private"
NAZGUL="root@nazgul.taildd208.ts.net"
SAT="https://192.168.89.2:8200"   # reachable from nazgul itself (not from omen directly)
MODE="${1:-unseal}"

notes="$(op item get "$ITEM" --vault "$VAULT" --fields notesPlain)"
# `op` may wrap the note in quotes
notes="${notes#\"}"; notes="${notes%\"}"

keys=()
while IFS= read -r line; do keys+=("$line"); done < <(printf '%s\n' "$notes" | sed -nE 's/^Unseal Key [0-9]+: *([^ ]+).*/\1/p')
has_root=no
printf '%s\n' "$notes" | grep -qE '^Initial Root Token: *[^ ]+' && has_root=yes

echo "1Password note '$ITEM': ${#keys[@]} unseal key line(s), root token present: $has_root"
if [ "$MODE" = "--check" ]; then
  [ "${#keys[@]}" -eq 5 ] && [ "$has_root" = yes ] && { echo "OK: 5 keys + root token"; exit 0; }
  echo "INCOMPLETE: expected 5 keys + root token" >&2; exit 1
fi
[ "${#keys[@]}" -ge 3 ] || { echo "need at least 3 keys, found ${#keys[@]}" >&2; exit 1; }

status() { ssh "$NAZGUL" "curl -sk $SAT/v1/sys/seal-status"; }
sealed="$(status | sed -nE 's/.*"sealed":(true|false).*/\1/p')"
[ "$sealed" = true ] || { echo "satellite already unsealed (sealed=$sealed)"; exit 0; }

for k in "${keys[@]:0:3}"; do
  printf '{"key":"%s"}' "$k" | ssh "$NAZGUL" "curl -sk -X PUT $SAT/v1/sys/unseal -d @-" \
    | sed -nE 's/.*"sealed":(true|false).*"progress":([0-9]+).*/sealed=\1 progress=\2/p'
done
sealed="$(status | sed -nE 's/.*"sealed":(true|false).*/\1/p')"
[ "$sealed" = false ] && echo "satellite unsealed" || { echo "still sealed" >&2; exit 1; }
