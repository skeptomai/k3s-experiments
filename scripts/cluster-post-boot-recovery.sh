#!/usr/bin/env bash
# Post-boot recovery for the k3s cluster after a power loss. Runs ONCE at boot on ipc4 as root
# (cluster-post-boot-recovery.service). Idempotent: when nothing is wrong every step is a no-op.
#
# Found by the 2026-12-21 shutdown drill (docs: orgfiles home-network/power-budget.md):
#   1. Nodes cordoned by cluster-power-fail-shutdown.sh stay cordoned across the reboot (cordons live in etcd), so
#      nothing would schedule.  -> uncordon ONLY nodes carrying our annotation, never one cordoned on purpose.
#   2. SPIRE agents come back not Ready (stale bootstrap bundle after a power cycle).  -> recycle them if they are
#      not all Ready after a settle period (same fix as scripts/cluster-scheduler/morning-on.sh).
#   3. Flux kustomizations that failed on the startup race (e.g. internal-ca hitting cert-manager's webhook before it
#      had endpoints) sit in a 10 minute backoff.  -> request a reconcile for the not-Ready ones.
#   4. Tenant control planes quiesced by cluster-power-fail-shutdown.sh stay stopped until their request expires (30 minutes),
#      even when the power came back sooner.  -> release exactly the requests that carry the host's id prefix.
# Every wait is bounded; nothing here can hang the boot.   DRY_RUN=1: log what it would do, change nothing.
set -u
DRY_RUN=${DRY_RUN:-0}
K=${K:-"k3s kubectl"}
ANN=cluster.skeptomai.com/power-fail-cordon
LOGDIR=${LOGDIR:-/var/log/cluster-power-fail}
mkdir -p "$LOGDIR" 2>/dev/null || LOGDIR=/tmp
LOG="$LOGDIR/post-boot.log"
RELEASE_ONLY=${RELEASE_ONLY:-0}   # 1: run only the tenant release (testing)
log() { local m="$(date -Is) $*"; echo "$m" | tee -a "$LOG"; logger -t cluster-post-boot "$*" 2>/dev/null; }
act() { if [ "$DRY_RUN" = 1 ]; then log "DRY RUN: would run: $*"; else "$@"; fi; }
ready_nodes() { $K get nodes --no-headers 2>/dev/null | awk '$2 ~ /^Ready/ {n++} END {print n+0}'; }
total_nodes() { $K get nodes --no-headers 2>/dev/null | wc -l; }

log "start (DRY_RUN=$DRY_RUN)"

# 0. API reachable (<= 10 min)
for _ in $(seq 1 120); do $K get nodes >/dev/null 2>&1 && break; sleep 5; done
$K get nodes >/dev/null 2>&1 || { log "API still not reachable after 10 min; giving up"; exit 1; }

# 1. let the other nodes come up (<= 10 min); proceed with whatever is Ready after that
for _ in $(seq 1 120); do [ "$(ready_nodes)" -ge "$(total_nodes)" ] && break; sleep 5; done
log "nodes Ready: $(ready_nodes)/$(total_nodes)"

# 2. uncordon the nodes WE cordoned
for n in $($K get nodes -o json | python3 -c '
import sys,json
for n in json.load(sys.stdin)["items"]:
    if "cluster.skeptomai.com/power-fail-cordon" in (n["metadata"].get("annotations") or {}): print(n["metadata"]["name"])'); do
  if $K get node "$n" --no-headers | awk '{exit !($2 ~ /^Ready/)}'; then
    log "uncordoning $n (cordoned by the power-fail script)"
    act $K uncordon "$n" >/dev/null
    act $K annotate node "$n" "$ANN-" >/dev/null
  else
    log "$n carries the power-fail annotation but is not Ready yet; leaving it cordoned"
  fi
done
others=$($K get nodes --no-headers | awk '$2 ~ /SchedulingDisabled/ {print $1}' | tr '\n' ' ')
[ -n "$others" ] && log "still cordoned (not by us, left alone): $others"

# 2b. release the tenants the power-fail script quiesced (only requests whose id starts with host-power-fail-)
if $K get crd virtualizedcontrolplanes.arcology.skeptomai.com >/dev/null 2>&1; then
  mine=$($K get vcp -A -o json 2>/dev/null | python3 -c '
import sys,json
for i in json.load(sys.stdin)["items"]:
    if ((i["metadata"].get("annotations") or {}).get("arcology.skeptomai.com/quiesce") or "").startswith("host-power-fail-"):
        print(i["metadata"]["namespace"]+"/"+i["metadata"]["name"])')
  if [ -z "$mine" ]; then log "no tenant carries a host power-fail quiesce request"
  else
    for t in $mine; do
      log "releasing tenant $t (quiesced by the power-fail script)"
      act $K -n "${t%%/*}" annotate vcp "${t##*/}" arcology.skeptomai.com/quiesce- arcology.skeptomai.com/quiesce-until- >/dev/null
    done
  fi
fi
[ "$RELEASE_ONLY" = 1 ] && { log "RELEASE_ONLY: stopping here"; exit 0; }

# 3. SPIRE agents: give them a settle period, recycle once if not all Ready
sleep "${SETTLE:-60}"
want=$(ready_nodes)
have=$($K get pods -n spire -l app=spire-agent --no-headers 2>/dev/null | grep -c ' 1/1')
if [ "$have" -ge "$want" ]; then
  log "SPIRE agents Ready $have/$want: nothing to do"
else
  log "SPIRE agents Ready $have/$want: recycling the agent pods"
  act $K delete pods -n spire -l app=spire-agent --ignore-not-found --wait=false >/dev/null
  for _ in $(seq 1 16); do   # <= 4 min
    have=$($K get pods -n spire -l app=spire-agent --no-headers 2>/dev/null | grep -c ' 1/1')
    [ "$have" -ge "$want" ] && break; sleep 15
  done
  log "SPIRE agents Ready $have/$want after the recycle"
fi

# 4. Flux: wait (<= 5 min) for cert-manager's webhook to have endpoints, then nudge anything not Ready (3 rounds)
for _ in $(seq 1 60); do
  [ -n "$($K -n cert-manager get endpoints cert-manager-webhook -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null)" ] && break; sleep 5
done
for round in 1 2 3; do
  bad=$($K get kustomizations -A --no-headers 2>/dev/null | awk '$4 != "True" {print $1"/"$2}')
  [ -z "$bad" ] && { log "Flux: all kustomizations Ready"; break; }
  log "Flux round $round: requesting reconcile of: $(echo $bad)"
  for b in $bad; do
    act $K -n "${b%%/*}" annotate --overwrite kustomization "${b##*/}" "reconcile.fluxcd.io/requestedAt=$(date +%s)" >/dev/null
  done
  sleep 45
done
left=$($K get kustomizations -A --no-headers 2>/dev/null | awk '$4 != "True" {print $2}' | tr '\n' ' ')
[ -n "$left" ] && log "Flux: still not Ready after the nudges: $left"

log "done"
