#!/usr/bin/env bash
# Is a hung external call in the CRI stop path bounded? Validation for pelagos#673 item 2 (PELAGOS_CRI_CALL_TIMEOUT_SECS) on 0.65.122 or later.
#
#   scripts/validate-cri-bounded-calls.sh <node>        (the node MUST be cordoned and drained of workloads; it is changed and restored)
#
# What it changes on <node>, all removed again by the exit trap (and checked): a PATH wrapper for `systemctl` that hangs only for `stop`
# (/usr/local/lib/hangtest/systemctl, in effect in P1 and P2), a CNI wrapper /opt/cni/bin/cilium-cni (installed for P3 only) that hangs only for CNI_COMMAND=DEL and otherwise runs the
# real plugin (the CRI looks in /opt/cni/bin before the k3s data dir; the directory does not exist on a normal node), and a systemd
# drop-in on pelagos-cri.service that sets PATH and PELAGOS_CRI_CALL_TIMEOUT_SECS. The CRI is restarted between phases the way
# install-pelagos.sh does it (k3s-agent stopped first). Reboot the node afterwards: restarting a CRI under running pods can orphan
# host-network containers.
#
# Phases, each times how long a one-container pod (SIGTERM handler: 1 s) takes to be gone after `kubectl delete`:
#   P0 baseline        no wrappers, default environment
#   P1 control         `systemctl stop` hangs, bound at the default (30 s):      must be slower than baseline by about 25 s or more
#   P2 systemctl 5 s   `systemctl stop` hangs, PELAGOS_CRI_CALL_TIMEOUT_SECS=5:  must be within baseline + 12 s, journal line "did not finish within 5s"
#   P3 CNI DEL 5 s     CNI DEL hangs, PELAGOS_CRI_CALL_TIMEOUT_SECS=5:           must be within baseline + 12 s, journal line "plugin ... did not finish within 5s"
# P1 is the proof that the injected hang is real and that the bound is what ends it; without it P2 and P3 would pass for any reason.
# Exit 0 only if all phases hold. Runs through ipc4; the node is reached directly (ipc4) or by jumping through ipc4.
set -u
NODE=${1:?usage: $0 <node>}
NS=lab-cri-bound; DROPIN=/etc/systemd/system/pelagos-cri.service.d/zz-hangtest.conf; WRAP=/usr/local/lib/hangtest; CNIW=/opt/cni/bin
SSH4="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new cb@ipc4.taildd208.ts.net"
if [ "$NODE" = ipc4 ]; then SSHN="$SSH4"; else SSHN="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -J cb@ipc4.taildd208.ts.net cb@$NODE"; fi
K="sudo k3s kubectl"; fail=0; prepared=0

say() { echo "$*"; }
bad() { echo "FAIL $*"; fail=1; }
nodeget() { $SSH4 "$K get node $NODE -o jsonpath='$1'" 2>/dev/null; }

# ---- preconditions: the node exists, is cordoned, and runs nothing but DaemonSet pods
[ -n "$(nodeget '{.metadata.name}')" ] || { echo "FAIL no such node: $NODE"; exit 2; }
[ "$(nodeget '{.spec.unschedulable}')" = true ] || { echo "FAIL $NODE is not cordoned; refusing (kubectl cordon + drain it first)"; exit 2; }
nonds=$($SSH4 "$K get pods -A -o json --field-selector spec.nodeName=$NODE" | python3 -c 'import json,sys
d=json.load(sys.stdin)
print(sum(1 for p in d["items"] if p["status"].get("phase") not in ("Succeeded","Failed") and not any(o.get("kind")=="DaemonSet" for o in p["metadata"].get("ownerReferences",[]))))')
[ "${nonds:-1}" = 0 ] || { echo "FAIL $NODE still has $nonds non-DaemonSet pod(s); drain it first"; exit 2; }
say "== node $NODE: $(nodeget '{.status.nodeInfo.containerRuntimeVersion}'), cordoned, only DaemonSet pods"

restart_cri() { # restart the CRI with the drop-in as it is now, then wait for the node and the CRI socket
  $SSHN "sudo systemctl stop k3s-agent; sudo systemctl daemon-reload; sudo systemctl restart pelagos-cri; sleep 3; sudo systemctl start k3s-agent" >/dev/null 2>&1
  for _ in $(seq 1 60); do [ "$(nodeget '{.status.conditions[?(@.type=="Ready")].status}')" = True ] && break; sleep 3; done
  sleep 15
}
cri_env() { $SSHN "sudo cat /proc/\$(systemctl show -p MainPID --value pelagos-cri)/environ | tr '\\0' '\\n' | grep -E '^(PATH|PELAGOS_CRI_CALL_TIMEOUT_SECS)='" 2>/dev/null; }

cleanup() {
  trap - EXIT
  say "== restoring $NODE"
  $SSH4 "$K delete ns $NS --wait=false >/dev/null 2>&1"
  $SSHN "sudo rm -f $DROPIN; sudo rmdir /etc/systemd/system/pelagos-cri.service.d 2>/dev/null; sudo rm -rf $WRAP; sudo rm -f $CNIW/cilium-cni; sudo rmdir $CNIW 2>/dev/null; sudo rmdir /opt/cni 2>/dev/null; true" >/dev/null 2>&1
  [ $prepared -eq 1 ] && restart_cri
  left=$($SSHN "ls $DROPIN $WRAP $CNIW 2>&1 | grep -v 'No such file' | wc -l" 2>/dev/null | tr -d '\r\n')
  env_now=$(cri_env | tr '\n' ' ')
  if [ "${left:-1}" = 0 ] && ! echo "$env_now" | grep -q -E "hangtest|CALL_TIMEOUT"; then say "restored: no wrapper, drop-in or CNI wrapper left; CRI environment clean ($env_now)"
  else say "FAIL RESTORE INCOMPLETE: leftovers=$left env=$env_now  -> fix by hand before uncordoning"; fail=1; fi
  [ $fail -eq 0 ] && say "RESULT: pass" || say "RESULT: FAIL"
  exit $fail
}
trap cleanup EXIT

# ---- one measurement: create a pod pinned to the node, delete it, print the seconds until it is gone
one_stop() { # name
  $SSH4 "$K create ns $NS >/dev/null 2>&1; cat <<YAML | $K -n $NS apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  nodeName: $NODE
  terminationGracePeriodSeconds: 60
  containers:
  - name: c
    image: docker.io/library/busybox:latest
    command: [\"sh\",\"-c\",\"trap 'sleep 1; exit 0' TERM; while true; do sleep 1; done\"]
YAML
for i in \$(seq 1 60); do [ \"\$($K -n $NS get pod $1 -o jsonpath='{.status.phase}' 2>/dev/null)\" = Running ] && break; sleep 2; done
[ \"\$($K -n $NS get pod $1 -o jsonpath='{.status.phase}' 2>/dev/null)\" = Running ] || { echo NOTRUN; exit 0; }
sleep 2
t0=\$(date +%s.%N); $K -n $NS delete pod $1 --wait=false >/dev/null
for i in \$(seq 1 1500); do [ -z \"\$($K -n $NS get pod $1 -o name 2>/dev/null)\" ] && break; sleep 0.2; done
echo \"\$(date +%s.%N) \$t0\" | awk '{printf \"%.1f\", \$1-\$2}'"
}
journal_since() { $SSHN "sudo journalctl -u pelagos-cri --since '@$1' --no-pager 2>/dev/null | grep -E 'did not finish within|timed out after'" 2>/dev/null; }
within() { awk -v t="$1" -v l="$2" 'BEGIN{exit !(t+0 <= l+0)}'; }

# ---- P0 baseline
b=$(one_stop base); say "P0 baseline: pod gone after ${b}s"
case "$b" in NOTRUN|"") bad "P0 the test pod never ran (nothing was tested)"; exit 1;; esac

# ---- install the wrappers (they do nothing until the drop-in puts them on the CRI's PATH or the CNI is called)
prepared=1
$SSHN "sudo mkdir -p $WRAP $CNIW /etc/systemd/system/pelagos-cri.service.d
sudo tee $WRAP/systemctl >/dev/null <<'EOF'
#!/bin/sh
# hangs for 'stop' only; everything else goes to the real systemctl
[ \"\$1\" = stop ] && exec sleep 600
exec /usr/bin/systemctl \"\$@\"
EOF
sudo chmod 755 $WRAP/systemctl" >/dev/null 2>&1
$SSHN "test -x $WRAP/systemctl && test -x /var/lib/rancher/k3s/data/current/bin/cilium-cni" || { bad "systemctl wrapper not installed, or the real cilium-cni is missing"; exit 1; }

# The CNI wrapper is installed only for P3: with it present from the start it hangs CNI DEL in P1 and P2 too, and the three phases
# stop measuring one fault each (the first version of this script did that and its P1 took 122 s because of two CNI DEL timeouts).
cni_wrapper_on() {
  $SSHN "sudo mkdir -p $CNIW
sudo tee $CNIW/cilium-cni >/dev/null <<'EOF'
#!/bin/sh
# hangs for CNI DEL only; everything else goes to the real plugin
[ \"\$CNI_COMMAND\" = DEL ] && exec sleep 600
exec /var/lib/rancher/k3s/data/current/bin/cilium-cni \"\$@\"
EOF
sudo chmod 755 $CNIW/cilium-cni; test -x $CNIW/cilium-cni" >/dev/null 2>&1 || { bad "CNI wrapper not installed"; exit 1; }
}

dropin() { # <path-prefix> <timeout-or-empty>
  { echo "[Service]"; echo "Environment=PATH=$1/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/snap/bin"; [ -n "$2" ] && echo "Environment=PELAGOS_CRI_CALL_TIMEOUT_SECS=$2"; } \
    | $SSHN "sudo tee $DROPIN >/dev/null"
}

# ---- P1 control: systemctl stop hangs, default bound
dropin "$WRAP:" ""; restart_cri; say "   CRI env: $(cri_env | tr '\n' ' ')"
s=$(date +%s); t1=$(one_stop p1); say "P1 control (systemctl stop hangs, default 30 s bound): pod gone after ${t1}s"
if [ "$t1" = NOTRUN ] || [ -z "$t1" ]; then bad "P1 the test pod never ran"
elif within "$t1" "$(awk -v b="$b" 'BEGIN{print b+20}')"; then bad "P1 control was not slowed (${t1}s vs baseline ${b}s): the injected hang is not reaching the CRI, so P2/P3 prove nothing"
else say "PASS P1 the hang is real: ${t1}s against a ${b}s baseline"; fi
say "   journal: $(journal_since $s | tail -1 | cut -c60-200)"

# ---- P2 systemctl stop hangs, 5 s bound
dropin "$WRAP:" 5; restart_cri; say "   CRI env: $(cri_env | tr '\n' ' ')"
s=$(date +%s); t2=$(one_stop p2); say "P2 systemctl stop hangs, PELAGOS_CRI_CALL_TIMEOUT_SECS=5: pod gone after ${t2}s"
lim=$(awk -v b="$b" 'BEGIN{print b+12}')
if [ "$t2" = NOTRUN ] || [ -z "$t2" ]; then bad "P2 the test pod never ran"
elif within "$t2" "$lim" && journal_since $s | grep -q "systemctl stop.*did not finish within 5s"; then say "PASS P2 bounded: ${t2}s <= ${lim}s, and the CRI logged the kill of systemctl stop"
else bad "P2 not bounded: ${t2}s (limit ${lim}s) or no 'systemctl stop ... did not finish within 5s' line: $(journal_since $s | tail -2 | cut -c60-200)"; fi

# ---- P3 CNI DEL hangs, 5 s bound (the systemctl wrapper is no longer on PATH)
cni_wrapper_on; dropin "" 5; restart_cri; say "   CRI env: $(cri_env | tr '\n' ' ')"
s=$(date +%s); t3=$(one_stop p3); say "P3 CNI DEL hangs, PELAGOS_CRI_CALL_TIMEOUT_SECS=5: pod gone after ${t3}s"
if [ "$t3" = NOTRUN ] || [ -z "$t3" ]; then bad "P3 the test pod never ran"
elif within "$t3" "$lim" && journal_since $s | grep -q "CNI DEL.*did not finish within 5s"; then say "PASS P3 bounded: ${t3}s <= ${lim}s, and the CRI logged the kill of the CNI plugin"
else bad "P3 not bounded: ${t3}s (limit ${lim}s) or no 'CNI DEL ... did not finish within 5s' line: $(journal_since $s | tail -2 | cut -c60-200)"; fi
exit $fail
