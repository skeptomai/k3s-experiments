#!/usr/bin/env bash
# Usage (on ipc4, as root): cluster-drain-timing.sh [node]   REAL cordon + drain of one node with per-pod timing; then `kubectl uncordon <node>`.
# Real drain of one node with per-pod timing (investigating the 240 s ipc4 drain of the 2026-12-21 drill).
NODE=${1:-ipc4}; CAP=${CAP:-240}; K="k3s kubectl"
LOGDIR=/var/log/cluster-power-fail; mkdir -p $LOGDIR
snap() { $K get pods -A --field-selector spec.nodeName=$NODE --no-headers 2>/dev/null | awk '{print $1"/"$2" "$4}' | sort; }
echo "== pods on $NODE before (ns/name status), with owner kind and grace"
$K get pods -A --field-selector spec.nodeName=$NODE -o json | python3 -c '
import sys,json
for p in json.load(sys.stdin)["items"]:
    o=(p["metadata"].get("ownerReferences") or [{}])[0].get("kind","-")
    g=p["spec"].get("terminationGracePeriodSeconds","-")
    vols=[("pvc" if "persistentVolumeClaim" in v else "hostPath" if "hostPath" in v else None) for v in p["spec"].get("volumes",[])]
    print("%-52s owner=%-12s grace=%-4s vols=%s" % (p["metadata"]["namespace"]+"/"+p["metadata"]["name"], o, g, sorted({x for x in vols if x})))' | sort
t0=$(date +%s.%N)
el() { awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%6.1f", b-a}'; }
echo; echo "== t=0 cordon + drain $NODE (--disable-eviction --grace-period=60 --timeout=${CAP}s, as the power-fail script)"
$K cordon $NODE >/dev/null
( timeout $CAP $K drain $NODE --ignore-daemonsets --delete-emptydir-data --force --disable-eviction --grace-period=60 --timeout=${CAP}s > $LOGDIR/drain-test-$NODE.log 2>&1; echo $? > /tmp/drain-test.rc ) &
rm -f /tmp/drain-test.rc
prev=$(snap)
while :; do
  sleep 1
  cur=$(snap)
  if [ "$cur" != "$prev" ]; then
    # report pods that disappeared or changed status
    diff <(echo "$prev") <(echo "$cur") | grep -E '^[<>]' | while read -r d rest; do
      [ "$d" = "<" ] && echo "t+$(el)s  was: $rest" || echo "t+$(el)s  now: $rest"
    done
    prev="$cur"
  fi
  [ -e /tmp/drain-test.rc ] && break
  [ "$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{print int(b-a)}')" -gt $((CAP+20)) ] && break
done
echo; echo "== drain finished at t+$(el)s rc=$(cat /tmp/drain-test.rc 2>/dev/null)"
echo "== pods still on $NODE (non-daemonset noise included):"; snap
echo "== drain tool log tail:"; tail -8 $LOGDIR/drain-test-$NODE.log | cut -c1-200
