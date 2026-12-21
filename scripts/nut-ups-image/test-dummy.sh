#!/bin/bash
# Safe end-to-end test of the nut-ups image against a FAKE UPS (dummy-ups). Run ON nazgul, from a
# directory holding the built image context (it only needs the image `nut-ups:ubuntu26.04`):
#   ssh root@nazgul.taildd208.ts.net 'bash -s' < scripts/nut-ups-image/test-dummy.sh
# Never touches the real UPS, the real NUT stack, port 3493 or any production directory
# (uses /root/nut-ups-test and port 3494). Timer is 5 s here (30 s in production).
#
# Scenarios: (1) baseline: server up, all monitors logged in, nothing shut down
#            (2) 2 s battery glitch: the upssched timer is cancelled, NO FSD
#            (3) sustained outage: FSD reaches BOTH slaves (stand-ins for TrueNAS and the Spark)
set -u
IMG=nut-ups:ubuntu26.04
T=/root/nut-ups-test
PASS=0; FAIL=0
ok()   { echo "PASS  $*"; PASS=$((PASS+1)); }
bad()  { echo "FAIL  $*"; FAIL=$((FAIL+1)); }

cleanup() { for c in nut-ups-test nut-t-obs nut-t-tn; do pelagos rm -f "$c" >/dev/null 2>&1; done; }
cleanup
rm -rf "$T"; mkdir -p "$T/etc" "$T/obs" "$T/tn" "$T/obs-out" "$T/tn-out"

GID=$(pelagos run --rm --network none "$IMG" id -g nut 2>/dev/null | tail -1)
cd "$T/etc"
printf '[cyberpower]\n\tdriver = dummy-ups\n\tport = /etc/nut/test.dev\n\tdesc = "dummy test"\n' > ups.conf
printf 'ups.status: OL\nups.model: LX1500GU3-DUMMY\nups.mfr: CPS\nbattery.charge: 100\nups.load: 11\n' > test.dev
printf 'LISTEN 0.0.0.0 3493\n' > upsd.conf
printf '[upsmon]\n\tpassword = testpw\n\tupsmon master\n' > upsd.users
printf 'MODE=netserver\n' > nut.conf
cat > upsmon.conf <<'EOF'
MONITOR cyberpower@localhost:3493 1 upsmon testpw master
MINSUPPLIES 1
SHUTDOWNCMD "/bin/true"
POWERDOWNFLAG /run/nut/killpower-never
NOTIFYCMD /usr/sbin/upssched
NOTIFYFLAG ONBATT SYSLOG+EXEC
NOTIFYFLAG ONLINE SYSLOG+EXEC
POLLFREQ 1
POLLFREQALERT 1
HOSTSYNC 3
RUN_AS_USER root
EOF
cat > upssched.conf <<'EOF'
CMDSCRIPT /usr/local/bin/nut-upssched-cmd
PIPEFN /run/nut/upssched.pipe
LOCKFN /run/nut/upssched.lock
AT ONBATT * START-TIMER fsd 5
AT ONLINE * CANCEL-TIMER fsd
EOF
chmod 0640 ./*; chgrp "$GID" ./*

pelagos run -d --name nut-ups-test --network bridge -p 3494:3493 -e NUT_DRIVER=dummy-ups --bind-ro "$T/etc":/etc/nut "$IMG" >/dev/null 2>&1
sleep 8
IP=$(pelagos exec nut-ups-test hostname -I 2>/dev/null | awk '{print $1}')
[ -n "$IP" ] || { bad "could not get the server container IP"; cleanup; exit 1; }

for n in obs tn; do
  cat > "$T/$n/upsmon.conf" <<EOF
MONITOR cyberpower@$IP:3493 1 upsmon testpw slave
SHUTDOWNCMD "/bin/sh -c \"echo ran > /out/ran\""
POLLFREQ 1
POLLFREQALERT 1
HOSTSYNC 3
FINALDELAY 1
RUN_AS_USER root
POWERDOWNFLAG /out/killpower
EOF
  chmod 600 "$T/$n/upsmon.conf"
  pelagos run -d --name "nut-t-$n" --network bridge --bind-ro "$T/$n":/etc/nutc --bind "$T/$n-out":/out \
    -e NUT_CONFPATH=/etc/nutc "$IMG" sh -c 'mkdir -p /run/nut; exec upsmon -D' >/dev/null 2>&1
done
sleep 8

ran() { [ -e "$T/$1-out/ran" ] && echo yes || echo no; }
setst() { printf 'ups.status: %s\nups.model: LX1500GU3-DUMMY\nups.mfr: CPS\nbattery.charge: 100\nups.load: 11\n' "$1" > "$T/etc/test.dev"; }

echo "== 1. baseline"
[ "$(upsc cyberpower@127.0.0.1:3494 ups.status 2>/dev/null)" = "OL" ] && ok "server answers on the published port, status OL" || bad "server did not answer / not OL"
n=$(pelagos logs nut-ups-test 2>&1 | grep -c "logged into UPS"); [ "$n" -ge 3 ] && ok "master + 2 slaves logged in ($n logins)" || bad "expected 3 logins, saw $n"
[ "$(ran obs)$(ran tn)" = "nono" ] && ok "no shutdown command ran" || bad "a shutdown ran during baseline"

echo "== 2. 2 s battery glitch (timer 5 s): must NOT raise FSD"
setst OB; sleep 2; setst OL; sleep 9
[ "$(ran obs)$(ran tn)" = "nono" ] && ok "glitch cancelled the timer, no FSD, no shutdown" || bad "FSD fired on a 2 s glitch (obs=$(ran obs) tn=$(ran tn))"

echo "== 3. sustained outage: FSD must reach both slaves"
setst OB
for i in $(seq 1 25); do [ "$(ran obs)$(ran tn)" = "yesyes" ] && break; sleep 1; done
[ "$(ran tn)" = yes ]  && ok "slave 1 (TrueNAS stand-in) ran its shutdown command" || bad "slave 1 did NOT shut down"
[ "$(ran obs)" = yes ] && ok "slave 2 (Spark stand-in) ran its shutdown command" || bad "slave 2 did NOT shut down"
pelagos logs nut-ups-test 2>&1 | grep -q "raising FSD" && ok "upssched raised FSD on the timer" || bad "no 'raising FSD' in the server log"
[ ! -e "$T/etc/killpower-never" ] && ok "no killpower flag created on the host" || bad "killpower flag exists"

cleanup
echo "== result: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
