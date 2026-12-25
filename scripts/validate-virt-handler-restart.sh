#!/usr/bin/env bash
# Regression test for pelagos#695 (fixed in 0.65.127): restarting a KubeVirt virt-handler under a RUNNING VM must not lose the handler's view of the
# VM's container-disk mounts, and deleting the VM afterwards must clean up.   scripts/validate-virt-handler-restart.sh <node>
# A throwaway cirros VMI is started on the node (namespace val-vh695, removed at the end), then:
#   S  self-tests of the readers, BEFORE the fault: the pod's mounts are visible on the node, and the handler can read its own mount table
#   (info) what the NEW virt-handler (after its pod is deleted and recreated) sees of the pod's mounts; NOT a verdict: on 0.65.126 it sees the mount too
#   V2 after the VMI is deleted, the launcher pod is gone within 120 s
#   V3 the node has no mount left under the pod's directory
# Before 0.65.127 this failed (negative control on ipc9, 0.65.126, 2026-12-24: V2 pod still there after 132 s, V3 one mount left); a node whose runtime is older than 0.65.127 is only tested if FORCE=1,
# and a failure there then leaves a leaked mount on the node (cleanup needs a plain umount of exactly that path, see pelagos#695).
# DESTRUCTIVE to the handler on the node only; the node must have no other VM pod (the handler restart would hit it): the script refuses otherwise.
set -uo pipefail
NODE=${1:?usage: $0 <node>}; NS=val-vh695; VMI=cirros-vh695; PASS=0; FAIL=0
SERVER="ipc4.taildd208.ts.net"
declare -A NODE_IP=([ipc5]="192.168.88.56" [ipc6]="192.168.88.57" [ipc7]="192.168.88.63" [ipc8]="192.168.88.64" [ipc9]="192.168.88.65")
say() { echo "$(date +%T) $*"; }
ok() { say "PASS  $1"; PASS=$((PASS+1)); }
bad() { say "FAIL  $1${2:+  ($2)}"; FAIL=$((FAIL+1)); }
die() { say "STOP: $*"; exit 1; }
rsh() { if [ "$NODE" = ipc4 ]; then ssh -o BatchMode=yes -o ConnectTimeout=15 "cb@$SERVER" "$@"; else ssh -o BatchMode=yes -o ConnectTimeout=15 -J "cb@$SERVER" "cb@${NODE_IP[$NODE]}" "$@"; fi; }
[ "$NODE" = ipc4 ] || [ -n "${NODE_IP[$NODE]:-}" ] || die "unknown node $NODE"
rt=$(kubectl get node "$NODE" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}'); rtv=${rt#pelagos://}; rtv=${rtv%%+*}
[ "$(printf '%s\n%s\n' 0.65.127 "$rtv" | sort -V | head -1)" = 0.65.127 ] || [ "${FORCE:-0}" = 1 ] || die "$NODE runs '$rt': this test needs 0.65.127 or later (FORCE=1 to run it anyway, and expect a leak)"
[ "$(kubectl get pods -A --field-selector "spec.nodeName=$NODE" -o name | grep -c virt-launcher)" = 0 ] || die "$NODE already has a virt-launcher pod"
cleanup() { trap - EXIT; kubectl delete ns "$NS" --wait=true --timeout=180s >/dev/null 2>&1; say; say "== summary: $PASS passed, $FAIL failed"; [ "$PASS" -gt 0 ] && [ "$FAIL" -eq 0 ]; exit $?; }
trap cleanup EXIT
node_mounts() { rsh "grep -c /var/lib/kubelet/pods/$1 /proc/self/mountinfo" 2>/dev/null; }                      # mounts of the pod uid on the node
handler_pod() { kubectl -n kubevirt get pods -l kubevirt.io=virt-handler --field-selector "spec.nodeName=$NODE" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null; }
handler_mounts() { kubectl -n kubevirt exec "$(handler_pod)" -c virt-handler -- cat /proc/1/mountinfo 2>/dev/null | grep -c "/var/lib/kubelet/pods/$1"; }   # counts only the kubelet path (the handler also has /pods/<uid>/... mounts that match the bare uid)

say "validate-virt-handler-restart on $NODE ($rt), $(date -Is)"
kubectl create ns "$NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
sed "s/namespace: default/namespace: $NS/; s/name: cirros-test/name: $VMI/; s/kubernetes.io\/hostname: ipc8/kubernetes.io\/hostname: $NODE/" "$(dirname "$0")/../experiments/25-kubevirt-vm/vmi-cirros.yaml" | kubectl apply -f - >/dev/null || die "could not create the VMI"
for _ in $(seq 1 60); do [ "$(kubectl -n $NS get vmi $VMI -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] && break; sleep 4; done
[ "$(kubectl -n $NS get vmi $VMI -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] || die "VMI not Running within 240 s"
POD=$(kubectl -n $NS get pods -o name | grep virt-launcher | head -1 | sed 's|pod/||'); UID_=$(kubectl -n $NS get pod "$POD" -o jsonpath='{.metadata.uid}')
[ -n "$POD" ] && [ -n "$UID_" ] || die "no launcher pod"
say "VMI Running; launcher $POD uid $UID_"

# ---- S: readers, before the fault
n0=$(node_mounts "$UID_"); [[ "$n0" =~ ^[0-9]+$ ]] && [ "$n0" -ge 1 ] || die "self-test: the node shows '$n0' mounts of the pod (want >= 1)"
h0=$(handler_mounts "$UID_"); [[ "$h0" =~ ^[0-9]+$ ]] || die "self-test: cannot read the handler's mount table"
say "S ok: $n0 mount(s) of the pod on the node; the (old) handler sees $h0"

# ---- the fault: restart the handler under the running VM
OLD=$(handler_pod); OLDUID=$(kubectl -n kubevirt get pod "$OLD" -o jsonpath='{.metadata.uid}')
kubectl -n kubevirt delete pod "$OLD" --wait=true --timeout=180s >/dev/null || die "could not delete $OLD"
for _ in $(seq 1 60); do p=$(handler_pod); [ -n "$p" ] && [ "$(kubectl -n kubevirt get pod "$p" -o jsonpath='{.metadata.uid}' 2>/dev/null)" != "$OLDUID" ] && [ "$(kubectl -n kubevirt get pod "$p" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ] && break; sleep 4; done
NEW=$(handler_pod); [ "$NEW" != "$OLD" ] && [ -n "$NEW" ] || die "no new Ready handler within 240 s"
say "handler recreated: $OLD -> $NEW"
h1=$(handler_mounts "$UID_")
say "INFO the new handler sees ${h1:-?} mount(s) under the pod's kubelet path (node: $n0). Information only: it is also true on 0.65.126, so what differs is NOT visibility; V2/V3 are the verdicts."

# ---- V2/V3: delete the VM
kubectl -n $NS delete vmi $VMI --wait=false >/dev/null; T0=$(date +%s)
for _ in $(seq 1 60); do kubectl -n $NS get pod "$POD" >/dev/null 2>&1 || break; sleep 2; done
d=$(( $(date +%s) - T0 ))
kubectl -n $NS get pod "$POD" >/dev/null 2>&1 && bad "V2 launcher pod gone within 120 s" "still there after ${d}s" || ok "V2 launcher pod gone after ${d}s"
n1=$(node_mounts "$UID_"); [ "$n1" = 0 ] && ok "V3 no mount of the pod left on the node" || bad "V3 mounts left on the node" "$n1 under /var/lib/kubelet/pods/$UID_ (a plain umount of exactly that path clears it)"
