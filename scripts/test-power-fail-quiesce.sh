#!/usr/bin/env bash
# Live test of the tenant quiesce step of cluster-power-fail-shutdown.sh and the release step of cluster-post-boot-recovery.sh
# against the lab (Arcology, 3 fixture tenants in arcology-coldstart). Run from omen. Changes the lab and puts it back.
#   T1  QUIESCE_ONLY run: every fixture tenant ends Quiesced, and a tenant created while the wait is running (the #29 race) is caught
#       by the re-sweep and ends Quiesced too; the log must show a second pass
#       The same run takes the pool snapshot (step 0b, Arcology issue #27): the pool's status names an object "power-fail-" that exists in the
#       backup store with the reported size, and the log shows the snapshot AFTER the quiesce step finished. The control run (SNAPSHOT=0) takes none.
#   T2  post-boot release: RELEASE_ONLY run releases exactly the requests with the host's id prefix; a request with another id is untouched
#   T3  everything is Ready again and nothing of the test is left
# The script never reads a missing value as zero: every read goes through num(), which aborts on an empty answer.
set -uo pipefail
NS=arcology-drill-sweep; HERE="$(cd "$(dirname "$0")" && pwd)"; IPC4="cb@ipc4.taildd208.ts.net"
LOG=/tmp/claude-1000/-home-cb-Projects-k3s-experiments/43286850-51c8-4473-895b-28cadf60ba48/scratchpad/pf-test; mkdir -p "$LOG"
PASS=0; FAIL=0
say() { echo "$*"; }
ok() { say "PASS  $1"; PASS=$((PASS+1)); }
bad() { say "FAIL  $1${2:+  ($2)}"; FAIL=$((FAIL+1)); }
ctl() { kubectl --request-timeout=60s "$@"; }
num() { local v; v=$("$@" 2>/dev/null); [[ "$v" =~ ^[0-9]+$ ]] || { echo "FATAL: '$*' did not print a number (got '${v:0:80}')" >&2; exit 3; }; echo "$v"; }
cond_count() { # cond_count <Type> <Status> [namespace]   (counts over all namespaces unless one is given)
  local sel=(-A); [ -n "${3:-}" ] && sel=(-n "$3")
  ctl get vcp "${sel[@]}" -o json | python3 -c 'import json,sys
d=json.load(sys.stdin); t,s=sys.argv[1],sys.argv[2]
print(sum(1 for i in d["items"] if any(c["type"]==t and c["status"]==s for c in i.get("status",{}).get("conditions",[]))))' "$1" "$2"
}
total() { ctl get vcp -A --no-headers | wc -l; }
STORE="${STORE:-http://nazgul.taildd208.ts.net:8480}"; POOL=lab-pool
pool_snap() { ctl get virtualizedcontrolplanedatastore $POOL -o "jsonpath={.status.snapshot.$1}" 2>/dev/null; }
store_hdr() { local f; f=$(mktemp); chmod 600 "$f"; printf 'Authorization: Bearer %s' "$(ctl -n arcology-system get secret arcology-backup-store -o jsonpath='{.data.token}' | base64 -d)" > "$f"; echo "$f"; }
ann() { ctl -n "$1" get vcp "$2" -o jsonpath='{.metadata.annotations.arcology\.skeptomai\.com/quiesce}'; }
cleanup() { trap - EXIT
  # the snapshot object of this test (the request id starts with power-fail-): remove exactly that one from the store, and the request from the pool
  id=$(pool_snap lastID); case "$id" in "$POOL-snap-power-fail-"*) h=$(store_hdr); curl -s -o /dev/null -w "removed $id.db from the store: HTTP %{http_code}\n" -X DELETE -H "@$h" "$STORE/objects/$id.db"; rm -f "$h";; esac
  ctl annotate virtualizedcontrolplanedatastore $POOL arcology.skeptomai.com/snapshot-now- >/dev/null 2>&1
  ctl -n $NS delete vcp --all --wait=true --timeout=300s >/dev/null 2>&1; ctl delete ns $NS --wait=true --timeout=300s >/dev/null 2>&1
  ctl annotate vcp -A --all arcology.skeptomai.com/quiesce- arcology.skeptomai.com/quiesce-until- >/dev/null 2>&1
  say; say "== $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit $?; }
trap cleanup EXIT

# ---- self-test of the readers before anything changes: they must agree with kubectl on the untouched lab
fixtures=$(num total); ready0=$(num cond_count Ready True)
say "lab before: $fixtures tenants, $ready0 Ready, $(num cond_count Quiesced True) Quiesced"
[ "$fixtures" -ge 1 ] && [ "$ready0" = "$fixtures" ] || { say "FAIL self-test: the lab is not all Ready ($ready0 of $fixtures); not starting"; trap - EXIT; exit 1; }

# ---- control: the same script with the step switched off must leave every tenant alone (proves the checks below can fail)
SNAP0=$(pool_snap lastRequest)
ssh -o BatchMode=yes $IPC4 "sudo env QUIESCE=0 SNAPSHOT=0 QUIESCE_ONLY=1 LOGDIR=/tmp/pf-test K='k3s kubectl' bash -s" < "$HERE/cluster-power-fail-shutdown.sh" > "$LOG/control-run.txt" 2>&1
[ "$(num cond_count Quiesced True)" = 0 ] && ! grep -q "pass [0-9]*: " "$LOG/control-run.txt" && grep -q "skipped" "$LOG/control-run.txt" \
  && [ "$(pool_snap lastRequest)" = "$SNAP0" ] && grep -q "pool snapshot skipped" "$LOG/control-run.txt" \
  && ok "control: with QUIESCE=0 SNAPSHOT=0 nothing was quiesced, no pass ran and no snapshot was requested" || bad "control" "$(grep -c 'pass [0-9]*: ' $LOG/control-run.txt) passes, $(num cond_count Quiesced True) quiesced"

# ---- T1: run the real quiesce step on ipc4; create a tenant while it waits
ctl create ns $NS --dry-run=client -o yaml | ctl apply -f - >/dev/null
( ssh -o BatchMode=yes $IPC4 "sudo env QUIESCE_ONLY=1 LOGDIR=/tmp/pf-test K='k3s kubectl' bash -s" < "$HERE/cluster-power-fail-shutdown.sh" > "$LOG/quiesce-run.txt" 2>&1; echo "rc=$?" >> "$LOG/quiesce-run.txt" ) &
RUNPID=$!
sleep 4
ctl apply -f - >/dev/null <<YAML
apiVersion: arcology.skeptomai.com/v1alpha1
kind: VirtualizedControlPlane
metadata: {name: sw-late, namespace: $NS}
spec:
  version: v1.35.5
  replicas: 1
  virtualization: {backend: Plain, plain: {nodeSelector: {node-class: performance}}}
  dataStoreRef: {name: lab-pool, deletePolicy: Delete}
  network: {podCIDR: 10.244.0.0/16, serviceCIDR: 10.96.0.0/12, serviceType: ClusterIP}
YAML
say "created sw-late 4 s after the quiesce step started"
wait $RUNPID
grep -v -i "quantum\|vulnerable\|upgraded\|openssh" "$LOG/quiesce-run.txt" | cut -c1-200
passes=$(grep -c "pass [0-9]*: " "$LOG/quiesce-run.txt"); tot=$(num total); q=$(num cond_count Quiesced True)
[ "$tot" = $((fixtures+1)) ] && ok "T1 the late tenant exists ($tot tenants)" || bad "T1 tenant count" "$tot"
[ "$q" = "$tot" ] && ok "T1 all $tot tenants (fixtures of all three backends and the late one) are Quiesced" || bad "T1 all Quiesced" "$q of $tot"
[ "$passes" -ge 2 ] && ok "T1 the re-sweep ran ($passes passes), which is what caught the late tenant" || bad "T1 re-sweep" "only $passes pass(es) in the log"
grep -q "^rc=0" "$LOG/quiesce-run.txt" && ok "T1 the script exited 0" || bad "T1 script exit" "$(tail -1 $LOG/quiesce-run.txt)"
case "$(ann $NS sw-late)" in host-power-fail-*) ok "T1 requests carry the host id prefix";; *) bad "T1 request id" "$(ann $NS sw-late)";; esac

# ---- T1, snapshot step: the pool answered a power-fail request, the object is in the store with the reported size, and it came after the quiesce
SID=$(pool_snap lastID); SZ=$(pool_snap sizeBytes); h=$(store_hdr)
case "$(pool_snap lastRequest)" in power-fail-*) ok "T1 the pool answered a request with the host's snapshot prefix ($(pool_snap lastRequest))";; *) bad "T1 snapshot request" "lastRequest '$(pool_snap lastRequest)'";; esac
stored=$(curl -s -H "@$h" "$STORE/objects/?prefix=$SID" | python3 -c 'import sys,json
print(sum(e["size"] for e in json.load(sys.stdin) if e["id"]==sys.argv[1]))' "$SID.db" 2>/dev/null); rm -f "$h"
[ -n "$SID" ] && [ "$stored" = "$SZ" ] && [ "${SZ:-0}" -gt 0 ] && ok "T1 the object $SID.db is in the store with the reported $SZ bytes" || bad "T1 snapshot object" "id '$SID' reported '$SZ' stored '$stored'"
qline=$(grep -n "quiesce step finished" "$LOG/quiesce-run.txt" | head -1 | cut -d: -f1); sline=$(grep -n "stored," "$LOG/quiesce-run.txt" | head -1 | cut -d: -f1)
[ -n "$qline" ] && [ -n "$sline" ] && [ "$sline" -gt "$qline" ] && ok "T1 the snapshot step ran after the quiesce step finished (log lines $qline then $sline)" || bad "T1 order" "quiesce line '$qline', snapshot line '$sline'"

# ---- T2: a foreign request must survive the release; ours must go
ctl -n $NS annotate vcp sw-late arcology.skeptomai.com/quiesce="manual-x" --overwrite >/dev/null
ssh -o BatchMode=yes $IPC4 "sudo env RELEASE_ONLY=1 LOGDIR=/tmp/pf-test K='k3s kubectl' bash -s" < "$HERE/cluster-post-boot-recovery.sh" > "$LOG/release-run.txt" 2>&1; rrc=$?
grep -v -i "quantum\|vulnerable\|upgraded\|openssh" "$LOG/release-run.txt" | cut -c1-200
[ "$rrc" = 0 ] && ok "T2 the post-boot script exited 0" || bad "T2 post-boot exit" "rc=$rrc"
[ "$(ann $NS sw-late)" = "manual-x" ] && ok "T2 a request with another id (manual-x) was left alone" || bad "T2 foreign request" "now '$(ann $NS sw-late)'"
left=0; for t in arcology-coldstart/cs-plain arcology-coldstart/cs-kata arcology-coldstart/cs-kubevirt; do [ -n "$(ann "${t%%/*}" "${t##*/}")" ] && left=$((left+1)); done
[ "$left" = 0 ] && ok "T2 the host's requests were released on all $fixtures fixtures" || bad "T2 release" "$left fixture(s) still carry a request"
for _ in $(seq 1 60); do [ "$(num cond_count Ready True arcology-coldstart)" = "$fixtures" ] && break; sleep 4; done
[ "$(num cond_count Ready True arcology-coldstart)" = "$fixtures" ] && ok "T2 the fixtures are Ready again" || bad "T2 fixtures Ready" "$(num cond_count Ready True arcology-coldstart) of $fixtures"
[ "$(num cond_count Quiesced True $NS)" = 1 ] && ok "T2 the tenant with the foreign request is still Quiesced" || bad "T2 foreign tenant still quiesced"
# T3 happens in cleanup (release, delete, namespace gone)
