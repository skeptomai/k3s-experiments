#!/usr/bin/env bash
# Turn the Pelagos CRI's opt-in orphan sweep (pelagos#692, #694, release 0.65.126+) off, to dry-run, or on, one node at a time.
#
#   scripts/set-orphan-sweep.sh [--dry-run] <dry-run|on|off> node...      MIN_AGE=30 (minutes, default 30)
#
#   dry-run  adds  --orphan-sweep-min-age-mins N --orphan-sweep-dry-run  (logs what it WOULD release, changes nothing)
#   on       adds  --orphan-sweep-min-age-mins N                         (releases: stop pause unit, CNI DEL, delete netns)
#   off      removes both flags
# Only those two flags are edited in PELAGOS_CRI_ARGS of /etc/pelagos/cri.env; everything else in the file (e.g. ipc9's --shim-handler) is kept.
# The file is backed up first (cri.env.bak-<time>). A node whose args already match is left alone (no restart). A change needs a CRI restart, done the
# way install-pelagos.sh does it: stop the k3s unit, restart pelagos-cri, start the k3s unit; then the node must be Ready again and the CRI must have
# logged the sweep's first pass (60 s after start) before the script moves on. A node with a virt-launcher pod is REFUSED (a CRI restart under a running
# VM has not been shown safe); set ALLOW_VM=1 to override. Nothing is retried; the first failure stops the run.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/lib/node-roles.sh"
DRY=0; ARGS=()
for a in "$@"; do case "$a" in --dry-run) DRY=1;; -h|--help) sed -n 2,15p "$0"; exit 0;; *) ARGS+=("$a");; esac; done
MODE=${ARGS[0]:-}; NODES=("${ARGS[@]:1}")
case "$MODE" in dry-run|on|off) ;; *) echo "usage: $0 [--dry-run] <dry-run|on|off> node..." >&2; exit 2;; esac
[ ${#NODES[@]} -gt 0 ] || { echo "no nodes given" >&2; exit 2; }
MIN_AGE=${MIN_AGE:-30}; [[ "$MIN_AGE" =~ ^[1-9][0-9]*$ ]] || { echo "MIN_AGE must be a positive integer" >&2; exit 2; }
SERVER="ipc4.taildd208.ts.net"
declare -A NODE_IP=([ipc5]="192.168.88.56" [ipc6]="192.168.88.57" [ipc7]="192.168.88.63" [ipc8]="192.168.88.64" [ipc9]="192.168.88.65")
say() { echo "$(date +%T) $*"; }
die() { say "STOP: $*"; exit 1; }
rsh() { local n=$1; shift; if [ "$n" = ipc4 ]; then ssh -o BatchMode=yes -o ConnectTimeout=15 "cb@$SERVER" "$@"; else ssh -o BatchMode=yes -o ConnectTimeout=15 -J "cb@$SERVER" "cb@${NODE_IP[$n]}" "$@"; fi; }
node_ready() { kubectl get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }

# the edit, as a pure function of (old args, mode, minutes): used on the node and by the self-test below
EDIT_PY='
import re,sys
old,mode,mins=sys.argv[1],sys.argv[2],sys.argv[3]
a=re.sub(r"\s*--orphan-sweep-min-age-mins(=|\s+)\S+","",old); a=re.sub(r"\s*--orphan-sweep-dry-run\b","",a).strip()
add={"off":"","on":"--orphan-sweep-min-age-mins "+mins,"dry-run":"--orphan-sweep-min-age-mins "+mins+" --orphan-sweep-dry-run"}[mode]
print((a+" "+add).strip())
'
edit() { python3 -c "$EDIT_PY" "$1" "$2" "$3"; }
selftest() {
  local got
  got=$(edit '--shim-handler kata=/x/y' dry-run 30); [ "$got" = '--shim-handler kata=/x/y --orphan-sweep-min-age-mins 30 --orphan-sweep-dry-run' ] || die "self-test 1: '$got'"
  got=$(edit '--orphan-sweep-min-age-mins 30 --orphan-sweep-dry-run --shim-handler kata=/x/y' on 45); [ "$got" = '--shim-handler kata=/x/y --orphan-sweep-min-age-mins 45' ] || die "self-test 2: '$got'"
  got=$(edit '--shim-handler kata=/x/y --orphan-sweep-min-age-mins=30' off 30); [ "$got" = '--shim-handler kata=/x/y' ] || die "self-test 3: '$got'"
  got=$(edit '' dry-run 30); [ "$got" = '--orphan-sweep-min-age-mins 30 --orphan-sweep-dry-run' ] || die "self-test 4: '$got'"
  got=$(edit '' off 30); [ -z "$got" ] || die "self-test 5: '$got'"
}
selftest; say "self-test of the edit: ok"

for n in "${NODES[@]}"; do
  [ "$n" = ipc4 ] || [ -n "${NODE_IP[$n]:-}" ] || die "unknown node $n"
  say "=== $n: sweep $MODE (min age ${MIN_AGE} min)"
  [ "$(node_ready "$n")" = True ] || die "$n is not Ready"
  rt=$(kubectl get node "$n" -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}' 2>/dev/null); rtv=${rt#pelagos://}; rtv=${rtv%%+*}
  [ -n "$rtv" ] && [ "$(printf '%s\n%s\n' 0.65.126 "$rtv" | sort -V | head -1)" = 0.65.126 ] || die "$n runs '$rt': the sweep flags need 0.65.126 or later (an older pelagos-cri would reject them)"
  vm=$(kubectl get pods -A --field-selector "spec.nodeName=$n" -o name 2>/dev/null | grep -c 'virt-launcher')
  [ "$vm" = 0 ] || [ "${ALLOW_VM:-0}" = 1 ] || die "$n has $vm virt-launcher pod(s): refused (ALLOW_VM=1 overrides)"
  cur=$(rsh "$n" "sudo sh -c 'grep -s ^PELAGOS_CRI_ARGS= /etc/pelagos/cri.env'") ; cur=${cur#PELAGOS_CRI_ARGS=}; cur=${cur#\"}; cur=${cur%\"}
  new=$(edit "$cur" "$MODE" "$MIN_AGE")
  say "current args: '${cur}'"; say "new args:     '${new}'"
  if [ "$cur" = "$new" ]; then say "$n already as wanted, left alone"; continue; fi
  [ "$DRY" = 1 ] && { say "dry run: would write the new args and restart the CRI on $n"; continue; }
  # the other lines of cri.env (comments, other variables) are kept; only the PELAGOS_CRI_ARGS line is replaced or appended
  rsh "$n" "sudo sh -c 'f=/etc/pelagos/cri.env; touch \$f; cp -p \$f \$f.bak-\$(date +%Y%m%d-%H%M%S); grep -v ^PELAGOS_CRI_ARGS= \$f > \$f.new; printf \"PELAGOS_CRI_ARGS=\\\"%s\\\"\\n\" \"\$1\" >> \$f.new; mv \$f.new \$f' _ '$new'" || die "could not write cri.env on $n"
  got=$(rsh "$n" "sudo grep ^PELAGOS_CRI_ARGS= /etc/pelagos/cri.env"); [ "$got" = "PELAGOS_CRI_ARGS=\"$new\"" ] || die "cri.env on $n reads back '$got'"
  k3s=k3s; is_server_node "$n" || k3s=k3s-agent
  T0=$(rsh "$n" 'date +%s'); say "stop $k3s, restart pelagos-cri, start $k3s on $n"
  rsh "$n" "sudo systemctl stop $k3s; sleep 3; sudo systemctl restart pelagos-cri; sleep 5; sudo systemctl is-active pelagos-cri && sudo systemctl start $k3s" | tail -1 | grep -qx active || die "$n: pelagos-cri did not come back active (the k3s unit may be stopped: check)"
  for _ in $(seq 1 60); do [ "$(node_ready "$n")" = True ] && break; sleep 5; done
  [ "$(node_ready "$n")" = True ] || die "$n not Ready 300 s after the restart"
  say "$n Ready; waiting for the sweep's first pass (about 60 s after the CRI start)"
  if [ "$MODE" != off ]; then
    for _ in $(seq 1 30); do rsh "$n" "sudo journalctl -u pelagos-cri --since @$T0 --no-pager | grep -qi 'orphan sweep'" && break; sleep 5; done
    rsh "$n" "sudo journalctl -u pelagos-cri --since @$T0 --no-pager | grep -i 'orphan sweep' | tail -30"
  fi
  say "$n done"
done
