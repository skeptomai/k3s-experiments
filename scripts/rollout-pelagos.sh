#!/usr/bin/env bash
# Roll a Pelagos release onto nodes, one at a time, and stop at the first problem.
#
#   scripts/rollout-pelagos.sh v0.65.123 ipc7 ipc9 ipc8 ipc5 ipc6 ipc4      (run from omen)
#
# Per node: cordon, drain, scripts/install-pelagos.sh --version, wait for Ready, CHECK the node reports the target runtime,
# uncordon, wait for every pod to settle, run scripts/validate-pod-grace.sh (LONG_MUST_PASS=1). Any failed step stops the whole rollout
# and prints what to look at; a node that is not Ready on the target version is left cordoned. Nothing here treats a timeout as success.
# For control-plane nodes it also requires all three etcd members Ready before and after. ipc4 (the seed) goes last: you choose the order.
set -uo pipefail
VER=${1:?usage: $0 vX.Y.Z node...}; shift; [ $# -ge 1 ] || { echo "no nodes given" >&2; exit 2; }
WANT=${VER#v}; HERE="$(cd "$(dirname "$0")" && pwd)"
say() { echo "$(date +%T) $*"; }
die() { say "STOP: $*"; exit 1; }
num() { local v; v=$("$@" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] || die "reader '$*' did not print a number (got '${v:0:80}')"; echo "$v"; }

node_ready() { kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
node_rt() { kubectl get node "$1" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}' 2>/dev/null; }
nodes_total() { kubectl get nodes --no-headers | wc -l; }
nodes_ready() { kubectl get nodes --no-headers | awk '$2 ~ /^Ready/ {n++} END {print n+0}'; }
etcd_ready() { kubectl get nodes -l node-role.kubernetes.io/etcd --no-headers | awk '$2 ~ /^Ready/ {n++} END {print n+0}'; }
# pods that are neither Running nor finished (Completed/ExitCode:0 job pods are fine)
unsettled() { kubectl get pods -A --no-headers | awk '$4!="Running" && $4!="Completed" && $4 !~ /^ExitCode/ {n++} END {print n+0}'; }
wait_until() { # wait_until <seconds> <description> <command...>: true when the command succeeds, false on timeout
  local lim=$1 desc=$2; shift 2; local end=$(( $(date +%s) + lim ))
  while [ "$(date +%s)" -lt "$end" ]; do "$@" >/dev/null 2>&1 && return 0; sleep 5; done
  say "timed out after ${lim}s waiting for: $desc"; return 1
}
settled() { [ "$(unsettled)" = 0 ]; }
node_is_ready() { [ "$(node_ready "$1")" = True ]; }   # a function, so wait_until re-reads the node every time
virt_handler_ok() { local r; r=$(kubectl -n kubevirt get ds virt-handler -o jsonpath='{.status.numberReady}/{.status.desiredNumberScheduled}' 2>/dev/null); [ -z "$r" ] || [ "${r%/*}" = "${r#*/}" ]; }

# ---- self-test of the readers on the untouched cluster: every number must be sane before anything is changed
T=$(num nodes_total); R=$(num nodes_ready); E=$(num etcd_ready); U=$(num unsettled)
say "before: $R of $T nodes Ready, $E etcd members Ready, $U unsettled pods"
[ "$R" = "$T" ] && [ "$T" -ge 1 ] || die "not every node is Ready; fix that first"
[ "$U" = 0 ] || die "$U pods are not Running; fix that first"
for n in "$@"; do [ -n "$(node_rt "$n")" ] || die "no such node: $n"; done

for n in "$@"; do
  say "=== $n: $(node_rt "$n") -> $WANT"
  case "$(node_rt "$n")" in *"$WANT"+*|*"$WANT") say "$n already runs $WANT; skipping it"; continue;; esac
  [ "$(num etcd_ready)" = "$E" ] || die "etcd members Ready changed ($(num etcd_ready), was $E); not starting $n"
  kubectl cordon "$n" >/dev/null || die "cordon $n failed"
  timeout 420 kubectl drain "$n" --ignore-daemonsets --delete-emptydir-data --timeout=360s >/tmp/rollout-drain-"$n".log 2>&1 \
    || { tail -4 /tmp/rollout-drain-"$n".log; die "drain of $n failed or timed out (it stays cordoned)"; }
  out=$(timeout 580 bash "$HERE/install-pelagos.sh" --version "$VER" "$n" 2>&1); rc=$?
  echo "$out" | grep -E "^pelagos 0|Done: $n|ERROR|rror:" | sed 's/^/    /'
  [ "$rc" = 0 ] && echo "$out" | grep -q "Done: $n" || die "install on $n failed (rc=$rc); it stays cordoned"
  wait_until 360 "$n Ready" node_is_ready "$n" || die "$n did not become Ready (it stays cordoned)"
  case "$(node_rt "$n")" in *"$WANT"*) say "    $n reports $(node_rt "$n")";; *) die "$n is Ready but reports '$(node_rt "$n")', not $WANT (it stays cordoned)";; esac
  sleep 30
  kubectl uncordon "$n" >/dev/null || die "uncordon $n failed"
  wait_until 600 "every pod Running" settled || { kubectl get pods -A --no-headers | awk '$4!="Running"&&$4!="Completed"&&$4!~/^ExitCode/{print "    "$1"/"$2" "$4}'; die "pods did not settle after $n"; }
  wait_until 300 "virt-handler on every node" virt_handler_ok || die "virt-handler not Ready everywhere after $n"
  [ "$(num etcd_ready)" = "$E" ] || die "etcd members Ready is $(num etcd_ready) after $n, was $E"
  LONG_MUST_PASS=1 timeout 500 bash "$HERE/validate-pod-grace.sh" "$n" > /tmp/rollout-grace-"$n".log 2>&1; grc=$?
  tail -4 /tmp/rollout-grace-"$n".log | sed 's/^/    /'
  [ "$grc" = 0 ] || die "validate-pod-grace.sh failed on $n"
  say "=== $n done"
done
say "ROLLOUT OK: $* are on $WANT; $(num nodes_ready) of $(num nodes_total) nodes Ready"
