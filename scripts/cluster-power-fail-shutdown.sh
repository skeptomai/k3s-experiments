#!/usr/bin/env bash
# Ordered cluster shutdown on a sustained power loss. Runs ON ipc4 as root, from /etc/nut/upssched-cmd when the
# 5-minute on-battery timer fires (replacing the bare `upsmon -c fsd`). NOT INSTALLED YET: see the README notes below.
#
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
NODES=${NODES:-"ipc4 ipc5 ipc6 ipc7 ipc8 ipc9"}
K=${K:-"k3s kubectl"}
LOGDIR=${LOGDIR:-/var/log/cluster-power-fail}   # persistent: /tmp is wiped by the reboot that follows (lost the ipc4 drain log on 2026-12-21)
mkdir -p "$LOGDIR" 2>/dev/null || LOGDIR=/tmp
log() { logger -t cluster-power-fail "$*" 2>/dev/null; echo "$(date -Is) $*"; }
dry=""; [ "$DRY_RUN" = 1 ] && dry="--dry-run=server"

log "start (DRY_RUN=$DRY_RUN, drain cap ${DRAIN_CAP}s)"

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
