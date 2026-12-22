#!/usr/bin/env bash
# Does a pod with many containers stop them concurrently? Validation for pelagos#673 (concurrent StopPodSandbox) on 0.65.122 or later.
#
#   scripts/validate-pod-stop-concurrency.sh <node> [containers=6] [handler-seconds=8]
#
# Creates a throwaway pod (namespace lab-stop-concurrency) pinned to <node> with N containers, each trapping SIGTERM and taking
# <handler-seconds> to finish, deletes it, and times how long the pod object takes to go. PASS: every container logged TERM and
# graceful-done, and the pod is gone in < handler-seconds + 6 (a serial stop takes about N x handler-seconds). Also reads the CRI's
# pelagos_cri_stop_step_duration_seconds{step=...} counts before and after, which must rise for stop_containers, kill_pause,
# stop_unit and cni_del. Runs through ipc4; reaches the node directly (ipc4) or by jumping through ipc4.
set -u
NODE=${1:?usage: $0 <node> [containers] [handler-seconds]}; N=${2:-6}; H=${3:-8}
NS=lab-stop-concurrency; DIR=/tmp/stopconcurrency
SSH4="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new cb@ipc4.taildd208.ts.net"
if [ "$NODE" = ipc4 ]; then SSHN="$SSH4"; else SSHN="ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new -J cb@ipc4.taildd208.ts.net cb@$NODE"; fi
K="sudo k3s kubectl"; fail=0
ip4=$($SSH4 "$K get node $NODE -o jsonpath='{.status.addresses[?(@.type==\"InternalIP\")].address}'" | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1)
steps() { $SSHN "curl -s --max-time 20 http://$ip4:9091/metrics" 2>/dev/null | grep '^pelagos_cri_stop_step_duration_seconds_count' | sed -E 's/.*step="([a-z_]+)"\} ([0-9]+)/\1 \2/'; }
get() { echo "$1" | awk -v s="$2" '$1==s{print $2}'; }

$SSHN "sudo rm -rf $DIR; sudo mkdir -p $DIR; sudo chmod 777 $DIR" >/dev/null 2>&1
$SSH4 "$K delete ns $NS --wait=true >/dev/null 2>&1; $K create ns $NS >/dev/null"
echo "== node $NODE: $($SSH4 "$K get node $NODE -o jsonpath='{.status.nodeInfo.containerRuntimeVersion}'"), $N containers x ${H}s handler"
before=$(steps)
[ -n "$before" ] || echo "NOTE: no stop-step metric lines before (the node has not stopped a pod since its CRI started); counts start from 0"

{ echo "apiVersion: v1"; echo "kind: Pod"; echo "metadata: {name: many, namespace: $NS}"; echo "spec:"; echo "  nodeName: $NODE"; echo "  terminationGracePeriodSeconds: 60"
  echo "  volumes: [{name: m, hostPath: {path: $DIR, type: Directory}}]"; echo "  containers:"
  for i in $(seq 1 "$N"); do
    echo "  - name: c$i"; echo "    image: docker.io/library/busybox:latest"; echo "    volumeMounts: [{name: m, mountPath: /m}]"
    echo "    command: [\"sh\",\"-c\",\"trap 'echo c$i TERM >> /m/events; sleep $H; echo c$i graceful-done >> /m/events; exit 0' TERM; echo c$i started >> /m/events; while true; do sleep 1; done\"]"
  done; } | $SSH4 "$K apply -f - >/dev/null"
for _ in $(seq 1 90); do [ "$($SSH4 "$K -n $NS get pod many -o jsonpath='{.status.phase}' 2>/dev/null")" = Running ] && break; sleep 2; done
phase=$($SSH4 "$K -n $NS get pod many -o jsonpath='{.status.phase}'"); started=$($SSHN "sudo grep -c started $DIR/events 2>/dev/null" | tr -d '\r\n')
if [ "$phase" != Running ] || [ "${started:-0}" -ne "$N" ]; then echo "FAIL setup: pod phase=$phase, $started of $N containers started (nothing was tested)"; fail=1
else
  t=$($SSH4 "t0=\$(date +%s.%N); $K -n $NS delete pod many --wait=false >/dev/null; for i in \$(seq 1 600); do [ -z \"\$($K -n $NS get pod many -o name 2>/dev/null)\" ] && break; sleep 0.2; done; echo \"\$(date +%s.%N) \$t0\" | awk '{printf \"%.1f\", \$1-\$2}'")
  term=$($SSHN "sudo grep -c ' TERM' $DIR/events" | tr -d '\r\n'); gd=$($SSHN "sudo grep -c graceful-done $DIR/events" | tr -d '\r\n')
  limit=$(awk -v h="$H" 'BEGIN{print h+6}')
  if [ "${term:-0}" -eq "$N" ] && [ "${gd:-0}" -eq "$N" ] && awk -v t="$t" -v l="$limit" 'BEGIN{exit !(t+0 < l)}'; then echo "PASS concurrent stop: $N of $N handlers ran and finished, pod gone after ${t}s (serial would be about $((N*H))s)"
  else echo "FAIL concurrent stop: TERM=$term graceful-done=$gd of $N, pod gone after ${t}s (limit ${limit}s)"; fail=1; fi
fi
after=$(steps)
for s in stop_containers kill_pause stop_unit cni_del; do
  b=$(get "$before" $s); a=$(get "$after" $s)
  if [ "${a:-0}" -gt "${b:-0}" ]; then echo "PASS metric $s: ${b:-0} -> $a"; else echo "FAIL metric $s: ${b:-0} -> ${a:-0} (did not rise)"; fail=1; fi
done
$SSH4 "$K delete ns $NS --wait=false >/dev/null 2>&1"; $SSHN "sudo rm -rf $DIR" >/dev/null 2>&1
[ $fail -eq 0 ] && echo "RESULT: pass" || echo "RESULT: FAIL"; exit $fail
