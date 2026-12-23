#!/usr/bin/env bash
# Ordered cluster shutdown on a sustained power loss. Runs ON ipc4 as root, from /etc/nut/upssched-cmd when the
# 5-minute on-battery timer fires (replacing the bare `upsmon -c fsd`). NOT INSTALLED YET: see the README notes below.
#
#   0. quiesce the tenants     (Arcology: ask every VirtualizedControlPlane to checkpoint and stop, wait until all are Quiesced,
#                               and sweep again until no tenant appeared meanwhile; see "Quiesce" below)
#   0b. snapshot the datastore pools (Arcology pool snapshot, issue #27: with the tenants stopped nothing writes, so the snapshot is the final
#                               state; bounded by SNAPSHOT_CAP, a failure is logged and never delays the shutdown)
#   1. cordon every node       (nothing can reschedule onto a node that is about to go down)
#   2. stop the workloads      (drain all six nodes in parallel, bounded by DRAIN_CAP seconds; PDBs are bypassed with
#                               --disable-eviction because on a power loss availability no longer matters; KubeVirt VMs
#                               get their normal termination grace to power off)
#   3. FSD                     (`upsmon -c fsd`: ipc5-9 shut themselves down, ipc4 last; FSD = Forced ShutDown)
#
# Whatever step 2 does or fails to do, step 3 ALWAYS runs: the UPS battery is finite, so a hung drain must not
# stop the shutdown. DRY_RUN=1 changes nothing (server-side dry runs, no FSD).
#
# Open design points (see docs/ and the conversation of 2026-12-21):
#  - ipc4's upsmon HOSTSYNC (default 15 s) is how long the master waits for slaves to log out before it shuts itself
#    down; slaves log out when THEY START shutting down, and UPS B then cuts its output ~60 s after ipc4 is off
#    (ups.delay.shutdown), so workers have roughly 75 s to finish. With the workloads already drained that is very likely
#    enough, but it is unproven. Consider HOSTSYNC 120 and a larger `offdelay` in ups.conf.
set -u
DRY_RUN=${DRY_RUN:-0}
DRAIN_CAP=${DRAIN_CAP:-240}          # seconds, whole drain phase. Basis: the nightly shutdown logged on nazgul
                                     # (/var/log/cluster-scheduler.log, Nov 2026) drained all 6 nodes ONE AFTER ANOTHER in 26-30 s
                                     # typically, 94 s and 155 s on the two slowest nights; this drains them in parallel. 7 of 745
                                     # node drains ever timed out. Not measured for this script: only a real run does that.
GRACE=${GRACE:-60}                   # pod termination grace during the drain
QUIESCE=${QUIESCE:-1}                # 0 skips the tenant quiesce step
QUIESCE_CAP=${QUIESCE_CAP:-200}      # seconds for the whole quiesce step. Basis: each tenant's checkpoint deadline is 180 s (Arcology
                                     # --quiesce-deadline-seconds); measured on the lab 2026-12-22: 10 tenants of all three backends were
                                     # Quiesced in 35 s. Whatever happens the drain and the FSD still run.
QUIESCE_VALID=${QUIESCE_VALID:-30}   # minutes the request stays valid; post-boot recovery releases it earlier when power returns sooner
SNAPSHOT=${SNAPSHOT:-1}             # 0 skips the pool snapshot step
SNAPSHOT_CAP=${SNAPSHOT_CAP:-60}     # seconds to wait for the pools' snapshots. Basis: a 4.7 MB snapshot of the lab pool took 0.4 s from the pool to
                                     # the store (2026-12-23, hack/lab/pool-snapshot-drill.sh); a pool near its 2 GiB quota would need much longer, so
                                     # the wait is bounded and the shutdown goes on whatever the outcome (the manager keeps retrying in the background)
QUIESCE_ONLY=${QUIESCE_ONLY:-0}      # 1: run the quiesce and snapshot steps and stop (testing); never cordons, drains or raises FSD
NODES=${NODES:-"ipc4 ipc5 ipc6 ipc7 ipc8 ipc9"}
K=${K:-"k3s kubectl"}
LOGDIR=${LOGDIR:-/var/log/cluster-power-fail}   # persistent: /tmp is wiped by the reboot that follows (lost the ipc4 drain log on 2026-12-21)
mkdir -p "$LOGDIR" 2>/dev/null || LOGDIR=/tmp
log() { logger -t cluster-power-fail "$*" 2>/dev/null; echo "$(date -Is) $*"; }
dry=""; [ "$DRY_RUN" = 1 ] && dry="--dry-run=server"

log "start (DRY_RUN=$DRY_RUN, drain cap ${DRAIN_CAP}s)"

# ---- 0. quiesce the tenants (Arcology host quiesce, issue #26; the re-sweep is the #29 decision of 2026-12-22)
# One request id for the whole event: post-boot recovery releases exactly the requests that carry this prefix, never somebody else's.
QID_PREFIX=host-power-fail-
tenant_count() { $K get vcp -A --no-headers 2>/dev/null | wc -l; }
quiesced_count() { $K get vcp -A -o json 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin)
print(sum(1 for i in d["items"] if any(c["type"]=="Quiesced" and c["status"]=="True" for c in i.get("status",{}).get("conditions",[]))))' 2>/dev/null; }
quiesce_tenants() {
  if [ "$QUIESCE" != 1 ]; then log "0/3 tenant quiesce skipped (QUIESCE=$QUIESCE)"; return 0; fi
  if ! $K get crd virtualizedcontrolplanes.arcology.skeptomai.com >/dev/null 2>&1; then log "0/3 no VirtualizedControlPlane CRD: no tenants to quiesce"; return 0; fi
  local qid until end pass n n2 left rcw
  qid="${QID_PREFIX}$(date +%s)"; until=$(date -u -d "+${QUIESCE_VALID} minutes" +%FT%TZ); end=$(( $(date +%s) + QUIESCE_CAP )); pass=0
  log "0/3 quiesce tenants (request $qid, valid until $until, cap ${QUIESCE_CAP}s)"
  while [ "$(date +%s)" -lt "$end" ]; do
    pass=$((pass+1)); n=$(tenant_count)
    [ "${n:-0}" = 0 ] && { log "    no tenants"; return 0; }
    $K annotate vcp -A --all $dry "arcology.skeptomai.com/quiesce=$qid" "arcology.skeptomai.com/quiesce-until=$until" --overwrite >/dev/null 2>&1 \
      || log "    annotate failed in pass $pass (continuing)"
    [ "$DRY_RUN" = 1 ] && { log "    DRY RUN: $n tenants would be annotated and waited for"; return 0; }
    left=$(( end - $(date +%s) )); [ "$left" -lt 5 ] && left=5
    $K wait --for=condition=Quiesced vcp --all -A --timeout="${left}s" >/dev/null 2>&1; rcw=$?
    n2=$(tenant_count)
    log "    pass $pass: $n tenants annotated, wait rc=$rcw, tenants listed now $n2"
    # stable only if the wait covered everything AND no tenant appeared (or went) meanwhile; a tenant created during the wait has no annotation
    [ "$rcw" = 0 ] && [ "$n2" = "$n" ] && break
  done
  log "    quiesce step finished: $(quiesced_count) of $(tenant_count) tenants Quiesced"
}
quiesce_tenants

# ---- 0b. snapshot the pools, now that the tenants have stopped writing (Arcology issue #27). The request id is new each time, so the snapshot is
# a new object (<pool>-snap-power-fail-<time>.db in the backup store); manual snapshots are never deleted by retention, so these accumulate, one per
# power loss. Every outcome is logged; none stops the shutdown.
SID_PREFIX=power-fail-
pool_field() { $K get virtualizedcontrolplanedatastore "$1" -o "jsonpath={.status.snapshot.$2}" 2>/dev/null; }
snapshot_pools() {
  if [ "$SNAPSHOT" != 1 ]; then log "0b/3 pool snapshot skipped (SNAPSHOT=$SNAPSHOT)"; return 0; fi
  if ! $K get crd virtualizedcontrolplanedatastores.arcology.skeptomai.com >/dev/null 2>&1; then log "0b/3 no pool CRD: nothing to snapshot"; return 0; fi
  local pools p req end answered
  pools=$($K get virtualizedcontrolplanedatastores -o name 2>/dev/null | sed 's|.*/||')
  [ -z "$pools" ] && { log "0b/3 no pools"; return 0; }
  req="${SID_PREFIX}$(date +%s)"; end=$(( $(date +%s) + SNAPSHOT_CAP ))
  log "0b/3 snapshot pools: $(echo $pools) (request $req, cap ${SNAPSHOT_CAP}s)"
  [ "$DRY_RUN" = 1 ] && { log "    DRY RUN: each pool would get the annotation snapshot-now=$req and be waited for"; return 0; }
  for p in $pools; do
    $K annotate virtualizedcontrolplanedatastore "$p" "arcology.skeptomai.com/snapshot-now=$req" --overwrite >/dev/null 2>&1 || log "    annotate $p failed (continuing)"
  done
  while [ "$(date +%s)" -lt "$end" ]; do
    answered=1; for p in $pools; do [ "$(pool_field "$p" lastRequest)" = "$req" ] || answered=0; done
    [ "$answered" = 1 ] && break; sleep 2
  done
  for p in $pools; do
    if [ "$(pool_field "$p" lastRequest)" = "$req" ]; then
      case "$(pool_field "$p" lastID)" in *"-snap-$req") log "    $p: snapshot $(pool_field "$p" lastID).db stored, $(pool_field "$p" sizeBytes) bytes, revision $(pool_field "$p" revision)";;
        *) log "    $p: request answered without a snapshot: $(pool_field "$p" message)";; esac
    else log "    $p: no snapshot within ${SNAPSHOT_CAP}s (continuing; last message: '$(pool_field "$p" message)')"; fi
  done
}
snapshot_pools
[ "$QUIESCE_ONLY" = 1 ] && { log "QUIESCE_ONLY: stopping here"; exit 0; }

log "1/3 cordon all nodes"
# Each node we cordon is also annotated, so cluster-post-boot-recovery.sh uncordons ONLY these after the power returns
# (never a node somebody cordoned on purpose).
ANN=cluster.skeptomai.com/power-fail-cordon
for n in $NODES; do
  if $K cordon $dry "$n" >/dev/null 2>&1; then
    [ "$DRY_RUN" = 1 ] || $K annotate node "$n" "$ANN=$(date -Is)" --overwrite >/dev/null 2>&1
    echo "    cordoned $n"
  else echo "    cordon $n failed (continuing)"; fi
done

log "2/3 drain all nodes in parallel (cap ${DRAIN_CAP}s)"
pids=()
for n in $NODES; do
  ( timeout "$DRAIN_CAP" $K drain "$n" $dry --ignore-daemonsets --delete-emptydir-data --force \
      --disable-eviction --grace-period="$GRACE" --timeout="${DRAIN_CAP}s" >"$LOGDIR"/drain-"$n".log 2>&1; \
    echo "    drain $n: rc=$?" ) &
  pids+=($!)
done
for p in "${pids[@]}"; do wait "$p"; done
for n in $NODES; do   # what is still there (and so what held the drain)? kept in the persistent log dir
  rem=$($K get pods -A --field-selector spec.nodeName="$n" --no-headers 2>/dev/null | grep -v -E "Completed|Succeeded" | awk '{print $1"/"$2" "$4}')
  [ -n "$rem" ] && { echo "$rem" > "$LOGDIR/remaining-$n.txt"; log "pods still on $n after the drain phase: $(echo "$rem" | wc -l) (see $LOGDIR/remaining-$n.txt)"; }
done
left=$($K get pods -A --no-headers 2>/dev/null | grep -v -E "Completed|Succeeded|Evicted" | wc -l)
log "drain phase finished; pods still listed: $left (daemonset/static pods remain by design)"

if [ "$DRY_RUN" = 1 ]; then
  log "3/3 DRY RUN: would run: upsmon -c fsd"
  exit 0
fi
log "3/3 raising FSD"
exec /usr/sbin/upsmon -c fsd
