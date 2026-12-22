#!/usr/bin/env bash
# Does a pod get its SIGTERM and its grace period? Validation for pelagos#671 / #672 after a Pelagos upgrade.
#
#   scripts/validate-pod-grace.sh <node>
#
# Creates a throwaway pod (namespace lab-grace-validate) pinned to <node> whose PID 1 is a shell with a SIGTERM trap, deletes
# it, and reads timestamped markers the container appended to a hostPath file on that node. Cases:
#   short  handler needs 4 s,  terminationGracePeriodSeconds 60  -> PASS needs: TERM and graceful-done, pod gone in < 15 s
#   long   handler needs 20 s, terminationGracePeriodSeconds 60  -> informational: with #671 only the CRI still caps the
#                                                                    grace at 10 s (#672); after #672 PASS needs graceful-done
#   plain  `sleep` as PID 1 (ignores SIGTERM)                    -> informational: how long the pod takes to go
# Exit 0 only if the `short` case passes (and `long` too when LONG_MUST_PASS=1). Runs through ipc4; reads markers from the node.
set -u
NODE=${1:?usage: $0 <node>}
NS=lab-grace-validate
DIR=/tmp/gracevalidate
SSH4="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new cb@ipc4.taildd208.ts.net"
if [ "$NODE" = ipc4 ]; then  # ipc4 is the jump host: jumping through it to itself is refused ("jumphost loop")
  SSHN="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new cb@ipc4.taildd208.ts.net"
else
  SSHN="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -J cb@ipc4.taildd208.ts.net cb@$NODE"
fi
K="sudo k3s kubectl"
fail=0

$SSHN "sudo rm -rf $DIR; sudo mkdir -p $DIR; sudo chmod 777 $DIR" >/dev/null 2>&1
$SSH4 "$K delete ns $NS --wait=true >/dev/null 2>&1; $K create ns $NS >/dev/null"

mkpod() { # name, command-json
  $SSH4 "cat <<YAML | $K -n $NS apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  nodeName: $NODE
  terminationGracePeriodSeconds: 60
  volumes: [{name: m, hostPath: {path: $DIR, type: Directory}}]
  containers:
  - name: c
    image: docker.io/library/busybox:latest
    volumeMounts: [{name: m, mountPath: /m}]
    command: $2
YAML
for i in \$(seq 1 60); do [ \"\$($K -n $NS get pod $1 -o jsonpath='{.status.phase}' 2>/dev/null)\" = Running ] && break; sleep 2; done; sleep 2"
}
trapper() { # name, cleanup seconds
  mkpod "$1" '["sh","-c","trap '"'"'echo $(date +%s) '"$1"' TERM >> /m/events; sleep '"$2"'; echo $(date +%s) '"$1"' graceful-done >> /m/events; exit 0'"'"' TERM; echo $(date +%s) '"$1"' started >> /m/events; while :; do sleep 1; done"]'
}
delete_and_time() { # name -> prints seconds until the pod object is gone
  $SSH4 "t0=\$(date +%s.%N); $K -n $NS delete pod $1 --wait=false >/dev/null; for i in \$(seq 1 600); do [ -z \"\$($K -n $NS get pod $1 -o name 2>/dev/null)\" ] && break; sleep 0.2; done; awk -v a=\$t0 -v b=\$(date +%s.%N) 'BEGIN{printf \"%.1f\", b-a}'"
}
marks() { $SSHN "sudo cat $DIR/events 2>/dev/null | grep -c ' $1 $2'" 2>/dev/null | tr -d '\r\n'; }

echo "== node $NODE: $($SSH4 "$K get node $NODE -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}'")"

trapper short 4;  t=$(delete_and_time short)
term=$(marks short TERM); done_=$(marks short graceful-done)
if [ "${term:-0}" -ge 1 ] && [ "${done_:-0}" -ge 1 ] && awk -v t="$t" 'BEGIN{exit !(t+0 < 15)}'; then echo "PASS short : handler ran and finished, pod gone after ${t}s"
else echo "FAIL short : TERM=${term:-0} graceful-done=${done_:-0} pod gone after ${t}s (expected both markers and < 15 s)"; fail=1; fi

trapper long 20;  t=$(delete_and_time long)
term=$(marks long TERM); done_=$(marks long graceful-done)
if [ "${done_:-0}" -ge 1 ]; then echo "PASS long  : 20 s handler finished inside the 60 s grace, pod gone after ${t}s"
else echo "INFO long  : TERM=${term:-0} graceful-done=${done_:-0}, pod gone after ${t}s (the CRI cap is #672)"; [ "${LONG_MUST_PASS:-0}" = 1 ] && fail=1; fi

mkpod plain '["sleep","3600"]'; t=$(delete_and_time plain)
echo "INFO plain : PID 1 without a handler, pod gone after ${t}s"

$SSH4 "$K delete ns $NS --wait=false >/dev/null 2>&1"; $SSHN "sudo rm -rf $DIR" >/dev/null 2>&1
[ $fail -eq 0 ] && echo "RESULT: pass" || echo "RESULT: FAIL"
exit $fail
