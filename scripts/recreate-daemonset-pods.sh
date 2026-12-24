#!/usr/bin/env bash
# Recreate the daemonset pods of the given nodes, one node at a time, so that their pause processes are created by the CURRENT pelagos
# (pelagos#689 / #691: pause units start from /var/lib/pelagos/pause-bin/ and survive a replacement of /usr/bin/pelagos). Daemonset pods survive a
# node drain, so after a Pelagos rollout their pause units are still on the old, deleted binary.
#
#   scripts/recreate-daemonset-pods.sh [--dry-run] node...         e.g.  scripts/recreate-daemonset-pods.sh ipc7 ipc9 ipc8 ipc5 ipc6 ipc4
#
# Per node, in three groups, each followed by a wait until every daemonset has its pod on the node Ready again (a NEW pod, a different UID):
#   A  node-exporter, promtail, spire-agent, speaker (MetalLB; its LoadBalancer announcement can move for a moment)
#   B  cilium-envoy, then cilium (the datapath keeps forwarding while the agent restarts)
#   C  kube-vip-ds (control-plane nodes only; the API VIP can move for a moment)
# EXCLUDED on purpose: virt-handler (kubevirt). A VM that lives through a virt-handler restart can lose the handler's container-disk mount records
# (pelagos#689 root-cause chain); recreate it later, on a node with no running VM, or when the question is settled. This script refuses to touch it.
# After a node, the pause units on a deleted binary that still belong to a LIVE sandbox must be exactly virt-handler's (1). Pause units on a deleted binary
# whose sandbox the CRI no longer knows are ORPHANS (2026-12-24: needrestart restarted pause units whose sandboxes the CRI then reaped; the restarted units
# kept running); they are reported, never touched. Any failed step stops the run; nothing is retried.
set -uo pipefail
DRY=0; NODES=()
for a in "$@"; do case "$a" in --dry-run) DRY=1;; -h|--help) sed -n 2,16p "$0"; exit 0;; -*) echo "unknown option $a" >&2; exit 2;; *) NODES+=("$a");; esac; done
[ ${#NODES[@]} -gt 0 ] || { echo "no nodes given" >&2; exit 2; }
SERVER="ipc4.taildd208.ts.net"
declare -A NODE_IP=([ipc5]="192.168.88.56" [ipc6]="192.168.88.57" [ipc7]="192.168.88.63" [ipc8]="192.168.88.64" [ipc9]="192.168.88.65")
say() { echo "$(date +%T) $*"; }
die() { say "STOP: $*"; exit 1; }
rsh() { local n=$1; shift; if [ "$n" = ipc4 ]; then ssh -o BatchMode=yes -o ConnectTimeout=15 "cb@$SERVER" "$@"; else ssh -o BatchMode=yes -o ConnectTimeout=15 -J "cb@$SERVER" "cb@${NODE_IP[$n]}" "$@"; fi; }
num() { local v; v=$("$@" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] || die "reader '$*' did not print a number (got '${v:0:80}')"; echo "$v"; }

# daemonset pods on a node: "namespace pod uid daemonset ready(True|False)"; fails loudly on an unreadable answer
ds_pods() { kubectl get pods -A --field-selector "spec.nodeName=$1" -o json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
for p in d["items"]:
    o=[r for r in p["metadata"].get("ownerReferences",[]) if r["kind"]=="DaemonSet"]
    if not o: continue
    rdy=any(c["type"]=="Ready" and c["status"]=="True" for c in p.get("status",{}).get("conditions",[]))
    print(p["metadata"]["namespace"],p["metadata"]["name"],p["metadata"]["uid"],o[0]["name"],rdy)
' ; }
# pause units of a node running a deleted binary, split into "live orphan": live = the CRI still has that sandbox; orphan = it does not
deleted_split() { rsh "$1" 'ids=$(sudo k3s crictl --runtime-endpoint unix:///run/pelagos/cri.sock pods -o json 2>/dev/null | python3 -c "import json,sys; print(\" \".join(p[\"id\"][:12] for p in json.load(sys.stdin)[\"items\"]))"); [ -n "$ids" ] || { echo "ERR no sandbox list"; exit 0; }; l=0; o=0; for u in $(systemctl list-units "pelagos-sbx-*" --no-legend --plain | cut -d" " -f1); do p=$(systemctl show "$u" -p ExecMainPID --value); [ -n "$p" ] && [ "$p" != 0 ] || continue; sudo readlink /proc/$p/exe 2>/dev/null | grep -q "(deleted)" || continue; id=${u:12:12}; case " $ids " in *" $id "*) l=$((l+1));; *) o=$((o+1));; esac; done; echo "$l $o"'; }
under_pausebin() { rsh "$1" 'n=0; for u in $(systemctl list-units "pelagos-sbx-*" --no-legend --plain | cut -d" " -f1); do p=$(systemctl show "$u" -p ExecMainPID --value); [ -n "$p" ] && [ "$p" != 0 ] || continue; sudo readlink /proc/$p/exe 2>/dev/null | grep -q "^/var/lib/pelagos/pause-bin/" && n=$((n+1)); done; echo $n'; }
node_ready() { [ "$(kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
all_settled() { [ "$(num sh -c "kubectl get pods -A --no-headers | awk '\$4!=\"Running\" && \$4!=\"Completed\" && \$4 !~ /^ExitCode/ {n++} END {print n+0}'")" = 0 ]; }

# recreate_group <node> <label> <daemonset names...>: delete those daemonsets' pods on the node, wait for new Ready ones
recreate_group() {
  local node=$1 label=$2; shift 2; local want=("$@") old targets=() line ns pod uid ds rdy
  old=$(ds_pods "$node") || die "cannot read the daemonset pods of $node"
  while read -r ns pod uid ds rdy; do for w in "${want[@]}"; do [ "$ds" = "$w" ] && targets+=("$ns $pod $uid $ds"); done; done <<< "$old"
  [ ${#targets[@]} -gt 0 ] || { say "    group $label: no such pods on $node, nothing to do"; return 0; }
  for t in "${targets[@]}"; do case "$t" in *virt-handler*) die "refusing to touch virt-handler";; esac; done
  say "    group $label: ${#targets[@]} pod(s): $(for t in "${targets[@]}"; do set -- $t; echo -n "$4 "; done)"
  [ "$DRY" = 1 ] && return 0
  for t in "${targets[@]}"; do set -- $t; kubectl -n "$1" delete pod "$2" --wait=false >/dev/null 2>&1 || die "delete of $1/$2 failed"; done
  local end=$(( $(date +%s) + 300 )) olduids ok
  olduids=$(for t in "${targets[@]}"; do set -- $t; echo "$3"; done)
  while [ "$(date +%s)" -lt "$end" ]; do
    ok=1; now=$(ds_pods "$node") || { sleep 5; continue; }
    for t in "${targets[@]}"; do set -- $t
      echo "$now" | awk -v d="$4" -v u="$3" '$4==d && $3!=u && $5=="True" {f=1} END {exit f?0:1}' || ok=0
    done
    [ "$ok" = 1 ] && break; sleep 5
  done
  [ "$ok" = 1 ] || die "group $label on $node: not every new pod is Ready after 300 s ($(echo "$now" | awk '$5!="True"{print $4}' | tr '\n' ' '))"
  node_ready "$node" || die "$node is not Ready after group $label"
  say "    group $label: new pods Ready"
}

# ---- self-test of the readers on the untouched cluster
for n in "${NODES[@]}"; do
  node_ready "$n" || die "$n is not Ready (or no such node)"
  lines=$(num sh -c "kubectl get pods -A --field-selector spec.nodeName=$n -o json | python3 -c 'import json,sys; print(sum(1 for p in json.load(sys.stdin)[\"items\"] if any(r[\"kind\"]==\"DaemonSet\" for r in p[\"metadata\"].get(\"ownerReferences\",[]))))'")
  [ "$lines" -ge 5 ] || die "self-test: only $lines daemonset pods read on $n"
  d=$(deleted_split "$n") || die "self-test: cannot count pause units on $n"; [[ "$d" =~ ^[0-9]+\ [0-9]+$ ]] || die "self-test: pause split '$d' on $n"
  say "$n: $lines daemonset pods; pause units on a deleted binary (live sandbox / orphan): $d; $(under_pausebin "$n") under pause-bin"
  [ "${d% *}" -ge 1 ] || die "self-test: no live sandbox on a deleted binary on $n, but virt-handler's must be one: the unit-id reader is wrong"
done
all_settled || die "pods are not all settled; fix that first"

for n in "${NODES[@]}"; do
  say "=== $n"
  d0=$(deleted_split "$n"); [[ "$d0" =~ ^[0-9]+\ [0-9]+$ ]] || die "cannot split the pause units of $n"; u0=$(num under_pausebin "$n")
  recreate_group "$n" A node-exporter promtail spire-agent speaker
  recreate_group "$n" B cilium-envoy cilium
  recreate_group "$n" C kube-vip-ds
  [ "$DRY" = 1 ] && continue
  sleep 10; all_settled || { sleep 30; all_settled || die "pods did not settle after $n"; }
  d1=$(deleted_split "$n"); [[ "$d1" =~ ^[0-9]+\ [0-9]+$ ]] || die "cannot split the pause units of $n after the recreation"; u1=$(num under_pausebin "$n")
  say "    $n: on a deleted binary (live / orphan) $d0 -> $d1 (want live = 1: virt-handler's; orphans are only reported), under pause-bin $u0 -> $u1"
  [ "${d1% *}" = 1 ] || die "$n: ${d1% *} live sandboxes still run on a deleted binary, expected 1 (virt-handler's)"
  say "=== $n done"
done
say "DONE: ${NODES[*]} (virt-handler pods untouched)"
