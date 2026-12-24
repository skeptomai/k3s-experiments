#!/usr/bin/env bash
# Recreate the KubeVirt virt-handler pod of the given nodes, one at a time, ONLY on nodes that have no VM pod.
#
#   scripts/recreate-virt-handler.sh node...
#
# Why the guard: reproduced 2026-12-24 (pelagos#689): a VM that lives through a virt-handler restart cannot be cleaned up by the new handler.
# Under Pelagos the new handler's /var/lib/kubelet hostPath bind is NOT recursive: the container-disk bind mounts that exist when it starts are
# visible to it only under /pods/..., while its record names /var/lib/kubelet/pods/..., so at VM stop it finds the record, decides the disk is not
# mounted, unmounts nothing, and the launcher pod is stuck terminating on "unlinkat ... device or resource busy". A node with a virt-launcher pod
# (any phase, terminating included) is therefore refused. For a node with a running VM, quiesce or stop the VM first, then recreate the handler.
# Per node: guard, delete the handler pod, wait for the new one Ready (a different UID), check the node, and check that no live sandbox of the node
# sandbox does not run on a deleted pelagos binary (pelagos#691).
set -uo pipefail
[ $# -ge 1 ] || { echo "usage: $0 node..." >&2; exit 2; }
SERVER="ipc4.taildd208.ts.net"
declare -A NODE_IP=([ipc5]="192.168.88.56" [ipc6]="192.168.88.57" [ipc7]="192.168.88.63" [ipc8]="192.168.88.64" [ipc9]="192.168.88.65")
say() { echo "$(date +%T) $*"; }; die() { say "STOP: $*"; exit 1; }
rsh() { local n=$1; shift; if [ "$n" = ipc4 ]; then ssh -o BatchMode=yes -o ConnectTimeout=15 "cb@$SERVER" "$@"; else ssh -o BatchMode=yes -o ConnectTimeout=15 -J "cb@$SERVER" "cb@${NODE_IP[$n]}" "$@"; fi; }
handler() { kubectl -n kubevirt get pods -l kubevirt.io=virt-handler --field-selector "spec.nodeName=$1" -o jsonpath='{range .items[*]}{.metadata.name} {.metadata.uid} {.status.phase} {.status.containerStatuses[0].ready}{"\n"}{end}' 2>/dev/null; }
launchers() { local out; out=$(kubectl get pods -A -l kubevirt.io=virt-launcher --field-selector "spec.nodeName=$1" -o name 2>/dev/null) || { echo "ERR"; return; }; echo "$out" | grep -c .; }
node_ready() { [ "$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }

# self-test of the readers before anything is touched
for n in "$@"; do
  node_ready "$n" || die "$n is not Ready (or no such node)"
  h=$(handler "$n"); [ "$(echo "$h" | grep -c .)" = 1 ] || die "self-test: expected one virt-handler pod on $n, read: '$h'"
  l=$(launchers "$n"); [[ "$l" =~ ^[0-9]+$ ]] || die "self-test: cannot read the virt-launcher pods of $n"
  # cross-check the reader against a second source: the number of VMIs reported running on the node can never exceed the launcher pods read
  vr=$(kubectl get vmi -A -o json 2>/dev/null | python3 -c 'import json,sys; print(sum(1 for i in json.load(sys.stdin)["items"] if i.get("status",{}).get("nodeName")==sys.argv[1] and i.get("status",{}).get("phase")=="Running"))' "$n") || die "self-test: cannot read the VMIs"
  [[ "$vr" =~ ^[0-9]+$ ]] && [ "$vr" -le "$l" ] || die "self-test: $vr running VMI(s) on $n but only $l launcher pod(s) read: the reader is wrong"
  say "$n: virt-handler $(echo $h | cut -d' ' -f1), VM pods on the node: $l"
done
for n in "$@"; do
  l=$(launchers "$n"); [ "$l" = 0 ] || die "$n has $l virt-launcher pod(s): refusing (a VM that lives through a handler restart cannot be cleaned up, pelagos#689)"
  old=$(handler "$n"); oldname=$(echo $old | cut -d' ' -f1); olduid=$(echo $old | cut -d' ' -f2)
  say "=== $n: deleting $oldname"
  kubectl -n kubevirt delete pod "$oldname" --wait=false >/dev/null || die "delete of $oldname failed"
  end=$(( $(date +%s) + 300 )); ok=0
  while [ "$(date +%s)" -lt "$end" ]; do
    cur=$(handler "$n"); if [ -n "$cur" ] && [ "$(echo $cur | cut -d' ' -f2)" != "$olduid" ] && [ "$(echo $cur | cut -d' ' -f3,4)" = "Running true" ]; then ok=1; break; fi; sleep 5
  done
  [ "$ok" = 1 ] || die "$n: the new virt-handler is not Ready after 300 s"
  node_ready "$n" || die "$n is not Ready after the recreation"
  # after the recreation no LIVE sandbox of the node may run on a deleted pelagos binary (orphans of reaped sandboxes are not counted, pelagos#692)
  live=$(rsh "$n" 'ids=$(sudo k3s crictl --runtime-endpoint unix:///run/pelagos/cri.sock pods -o json 2>/dev/null | python3 -c "import json,sys; print(\" \".join(p[\"id\"][:12] for p in json.load(sys.stdin)[\"items\"]))"); [ -n "$ids" ] || { echo ERR; exit 0; }; l=0; for u in $(systemctl list-units "pelagos-sbx-*" --no-legend --plain | cut -d" " -f1); do p=$(systemctl show "$u" -p ExecMainPID --value); [ -n "$p" ] && [ "$p" != 0 ] || continue; sudo readlink /proc/$p/exe 2>/dev/null | grep -q "(deleted)" || continue; case " $ids " in *" ${u:12:12} "*) l=$((l+1));; esac; done; echo $l')
  [ "$live" = 0 ] || die "$n: $live live sandbox(es) still on a deleted binary after the recreation (read: '$live')"
  say "    $n: new handler $(echo $(handler "$n") | cut -d' ' -f1) Ready; live sandboxes on a deleted binary: 0"
  [ "$(launchers "$n")" = 0 ] || die "$n: a VM pod appeared during the recreation"
  say "=== $n done"
done
say "DONE: $* (nodes with VM pods were refused, none were touched)"
