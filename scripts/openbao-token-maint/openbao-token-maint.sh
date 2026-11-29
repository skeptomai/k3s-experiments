#!/usr/bin/env bash
# Renews the in-cluster OpenBao's long-lived tokens and writes their expiry as Prometheus textfile metrics (k3s-experiments#30).
# Runs ON NAZGUL as a daily systemd timer (openbao-token-maint.timer); the admin token never leaves nazgul.
#
# Why it exists: the admin token (policy admin) and the Arcology token (policy arcology-root-material) are PERIODIC tokens. OpenBao caps a token's
# effective TTL at the system maximum (768 h = 32 days) even when its period is longer, so both expire in about a month unless renewed.
# Each run: renew the admin token (renew-self), renew every other token listed in token-accessors by accessor using the admin token,
# read each token's expiry back, and write openbao_token_* metrics. Alert rules: home-monitoring rules/openbao-tokens.yml.
#
# Files (all under $DIR, default /mnt/primary_storage/openbao-cluster, mode 600 except ca.crt):
#   admin-token       the admin token itself
#   token-accessors   lines "<name> <accessor>" for the tokens to renew by accessor (accessors are not credentials, but kept private)
#   ca.crt            the CA that signed OpenBao's serving certificate (verified TLS, no -k)
# Reaches OpenBao through the NodePort 30930 on any of the three server nodes (first healthy one wins), presenting the certificate's own name.
# Prints no secret. Exit 0 if everything renewed and was read back, 1 otherwise (the metrics still say which part failed).
# Usage: openbao-token-maint.sh [--dry-run]   (--dry-run reads and reports expiry, renews nothing, writes no metrics)
set -uo pipefail
DIR=${DIR:-/mnt/primary_storage/openbao-cluster}
OUTDIR=${TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}; OUT="$OUTDIR/openbao_tokens.prom"
STATE=${STATE_DIR:-/var/lib/openbao-token-maint}; NODES=${NODES:-"192.168.88.55 192.168.88.56 192.168.88.57"}
HOST=openbao.openbao.svc.cluster.local; PORT=30930
DRY=0; [ "${1:-}" = "--dry-run" ] && DRY=1
umask 077; mkdir -p "$STATE"; HDR=$(mktemp); trap 'rm -f "$HDR"' EXIT
now=$(date +%s); fails=0; declare -A EXP TTL PER OKR

pick_node() { for ip in $NODES; do
  code=$(curl -sS --max-time 8 --cacert "$DIR/ca.crt" --resolve "$HOST:$PORT:$ip" -o /dev/null -w '%{http_code}' "https://$HOST:$PORT/v1/sys/health?standbyok=true" 2>/dev/null)
  case "$code" in 200|429) echo "$ip"; return 0;; esac; done; return 1; }
api() { # api <token-file-with-header> <method> <path> [json]  (the token is passed through a header file, never on the command line)
  local h=$1 m=$2 p=$3 d=${4:-}; curl -sS --max-time 15 --cacert "$DIR/ca.crt" --resolve "$HOST:$PORT:$NODE" -H "@$h" -X "$m" ${d:+-d "$d"} "https://$HOST:$PORT/v1/$p"; }
jget() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1" 2>/dev/null; }
to_epoch() { python3 -c 'import sys,datetime; print(int(datetime.datetime.fromisoformat(sys.argv[1].replace("Z","+00:00")).timestamp()))' "$1" 2>/dev/null; }
record() { # record <name> <lookup-json>: expiry, ttl and periodic flag from a lookup answer
  local n=$1 j=$2 e; e=$(printf '%s' "$j" | jget 'd["data"]["expire_time"]'); [ -n "$e" ] || return 1
  EXP[$n]=$(to_epoch "$e"); TTL[$n]=$(printf '%s' "$j" | jget 'd["data"]["ttl"]'); PER[$n]=$(printf '%s' "$j" | jget '1 if d["data"].get("period") else 0'); }

NODE=$(pick_node) || { echo "no OpenBao node answered healthy on :$PORT" >&2; NODE=""; fails=1; }
declare -A LD ACC; NAMES=("admin")
if [ -n "$NODE" ]; then
  printf 'X-Vault-Token: %s\n' "$(cat "$DIR/admin-token")" > "$HDR"
  while read -r name acc; do [ -n "${name:-}" ] && [ -n "${acc:-}" ] && { NAMES+=("$name"); ACC[$name]=$acc; }; done < "$DIR/token-accessors"
  # Phase 1: renew everything. The answer carries the lease duration the token was renewed to.
  for n in "${NAMES[@]}"; do
    OKR[$n]=0
    if [ $DRY = 1 ]; then OKR[$n]=1; continue; fi
    if [ "$n" = admin ]; then j=$(api "$HDR" POST auth/token/renew-self '{}'); else j=$(api "$HDR" POST auth/token/renew-accessor "{\"accessor\":\"${ACC[$n]}\"}"); fi
    ld=$(printf '%s' "$j" | jget 'd["auth"]["lease_duration"]')
    if [ -n "$ld" ] && [ "$ld" -gt 0 ] 2>/dev/null; then LD[$n]=$ld; OKR[$n]=1; else echo "renew $n: no lease duration in the answer" >&2; fi
  done
  # Phase 2: read back. A lookup straight after a renewal is sometimes stale for a few seconds (seen 2026-11-29: the old TTL right after the renewal, the
  # reset TTL 3 s later), so wait first, and retry while the TTL is still far below what the renewal reported. A renewal that never shows up is a failure.
  [ $DRY = 1 ] || sleep 5
  for n in "${NAMES[@]}"; do
    for try in 1 2 3 4; do
      if [ "$n" = admin ]; then j=$(api "$HDR" GET auth/token/lookup-self); else j=$(api "$HDR" POST auth/token/lookup-accessor "{\"accessor\":\"${ACC[$n]}\"}"); fi
      record "$n" "$j" || { echo "lookup $n: failed" >&2; break; }
      [ $DRY = 1 ] || [ -z "${LD[$n]:-}" ] || [ "${TTL[$n]}" -ge $(( LD[$n] - 120 )) ] && break
      sleep 5
    done
    if [ $DRY = 0 ] && [ -n "${LD[$n]:-}" ] && [ "${TTL[$n]:-0}" -lt $(( LD[$n] - 120 )) ]; then OKR[$n]=0; echo "renew $n: reported lease ${LD[$n]}s but the token shows ttl ${TTL[$n]}s after retries" >&2; fi
    [ -n "${EXP[$n]:-}" ] || OKR[$n]=0
    [ "${OKR[$n]}" = 1 ] || fails=$((fails+1))
  done
fi
for n in "${!EXP[@]}"; do echo "$n: expires $(date -d @"${EXP[$n]}" '+%F %T %Z') (ttl ${TTL[$n]}s, periodic=${PER[$n]}, renewed=${OKR[$n]:-0})"; done
[ $DRY = 1 ] && exit $([ $fails = 0 ] && echo 0 || echo 1)

[ $fails = 0 ] && echo "$now" > "$STATE/last_success"
last=$(cat "$STATE/last_success" 2>/dev/null || echo 0)
TMP="$OUT.$$"; mkdir -p "$OUTDIR"
{
  echo '# HELP openbao_token_expiry_timestamp_seconds When the token expires (unix time), read back after the renewal'
  echo '# TYPE openbao_token_expiry_timestamp_seconds gauge'
  for n in "${!EXP[@]}"; do echo "openbao_token_expiry_timestamp_seconds{token=\"$n\"} ${EXP[$n]}"; done
  echo '# HELP openbao_token_ttl_seconds Remaining TTL read back after the renewal'
  echo '# TYPE openbao_token_ttl_seconds gauge'
  for n in "${!TTL[@]}"; do echo "openbao_token_ttl_seconds{token=\"$n\"} ${TTL[$n]}"; done
  echo '# HELP openbao_token_periodic 1 if the token is periodic (renewals reset its TTL); 0 means it hits the maximum TTL no matter how often it is renewed'
  echo '# TYPE openbao_token_periodic gauge'
  for n in "${!PER[@]}"; do echo "openbao_token_periodic{token=\"$n\"} ${PER[$n]}"; done
  echo '# HELP openbao_token_renew_success 1 if the last renewal of this token succeeded'
  echo '# TYPE openbao_token_renew_success gauge'
  for n in "${!OKR[@]}"; do echo "openbao_token_renew_success{token=\"$n\"} ${OKR[$n]}"; done
  echo '# HELP openbao_token_maint_last_run_timestamp_seconds Last run of the maintenance job (success or not)'
  echo '# TYPE openbao_token_maint_last_run_timestamp_seconds gauge'
  echo "openbao_token_maint_last_run_timestamp_seconds $now"
  echo '# HELP openbao_token_maint_last_success_timestamp_seconds Last run in which every token was renewed and read back'
  echo '# TYPE openbao_token_maint_last_success_timestamp_seconds gauge'
  echo "openbao_token_maint_last_success_timestamp_seconds $last"
} > "$TMP" && chmod 644 "$TMP" && mv "$TMP" "$OUT"
exit $([ $fails = 0 ] && echo 0 || echo 1)
