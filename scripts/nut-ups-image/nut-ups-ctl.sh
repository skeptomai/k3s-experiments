#!/usr/bin/env bash
# Control script (run from omen) for moving nazgul's UPS NUT server into the nut-ups Pelagos container.
#
#   nut-ups-ctl.sh install    copy the unit + wrapper, create /mnt/primary_storage/nut-ups/etc (idempotent).
#                             Does NOT start anything and does NOT touch TrueNAS's NUT.
#   nut-ups-ctl.sh status     what is running where, and what the UPS reports
#   nut-ups-ctl.sh cutover    TrueNAS -> remote-monitor ("SLAVE") of the container, container takes the UPS.
#                             Refuses unless the UPS is online (OL). A few seconds to a minute without a NUT server.
#   nut-ups-ctl.sh rollback   undo cutover: container off, TrueNAS back to MASTER with its own driver.
#
# The monitor password is read from TrueNAS's own UPS config on nazgul and written straight into
# root-only files there; it is never printed or stored in the repo.
set -euo pipefail
NZ=root@nazgul.taildd208.ts.net
HERE="$(cd "$(dirname "$0")" && pwd)"
IP=192.168.89.2
TIMER=25   # container's on-battery -> FSD timer; TrueNAS's own local timer is 30 s, so FSD goes out first
cmd="${1:-status}"

remote() { ssh "$NZ" "$@"; }

case "$cmd" in
install)
  scp -q "$HERE/nut-ups-run.sh" "$NZ:/usr/local/bin/nut-ups-run"
  scp -q "$HERE/nut-ups.service" "$NZ:/etc/systemd/system/nut-ups.service"
  remote "chmod 0755 /usr/local/bin/nut-ups-run && systemctl daemon-reload"
  remote "TIMER=$TIMER bash -s" <<'REMOTE'
set -eu
D=/mnt/primary_storage/nut-ups/etc
mkdir -p "$D"
if [ -f "$D/upsd.users" ]; then echo "config already present in $D (left unchanged)"; exit 0; fi
GID=$(pelagos run --rm --network none nut-ups:ubuntu26.04 id -g nut | tail -1)
PW=$(midclt call ups.config | python3 -c 'import sys,json; print(json.load(sys.stdin)["monpwd"])')
[ -n "$PW" ] || { echo "no monitor password in TrueNAS UPS config" >&2; exit 1; }
umask 077
cd "$D"
printf '[cyberpower]\n\tdriver = usbhid-ups\n\tport = auto\n\tdesc = ""\n' > ups.conf
printf 'LISTEN 0.0.0.0 3493\n' > upsd.conf
printf 'MODE=netserver\n' > nut.conf
printf '[upsmon]\n\tpassword = %s\n\tupsmon master\n' "$PW" > upsd.users
cat > upsmon.conf <<EOF
MONITOR cyberpower@localhost:3493 1 upsmon $PW master
MINSUPPLIES 1
SHUTDOWNCMD "/bin/true"
POWERDOWNFLAG /run/nut/killpower-never
NOTIFYCMD /usr/sbin/upssched
NOTIFYFLAG ONBATT SYSLOG+EXEC
NOTIFYFLAG ONLINE SYSLOG+EXEC
HOSTSYNC 15
RUN_AS_USER root
EOF
cat > upssched.conf <<EOF
CMDSCRIPT /usr/local/bin/nut-upssched-cmd
PIPEFN /run/nut/upssched.pipe
LOCKFN /run/nut/upssched.lock
AT ONBATT * START-TIMER fsd $TIMER
AT ONLINE * CANCEL-TIMER fsd
EOF
chmod 0640 ./*; chgrp "$GID" ./*
unset PW
echo "created config in $D:"; ls -l "$D"
REMOTE
  echo "installed. Nothing started. Next: $0 status, then $0 cutover"
  ;;
status)
  remote "IP=$IP bash -s" <<'REMOTE'
echo "== TrueNAS UPS mode: $(midclt call ups.config | python3 -c 'import sys,json; c=json.load(sys.stdin); print(c["mode"], c["remotehost"] or "")')"
echo "== nut-ups.service: active=$(systemctl is-active nut-ups) enabled=$(systemctl is-enabled nut-ups 2>&1)"
echo "== listener on 3493:"; ss -ltnp | grep 3493 | sed -E 's/ +/ /g' | cut -c1-110
echo "== UPS via upsc cyberpower@$IP:"; upsc cyberpower@$IP 2>/dev/null | grep -E '^(ups.status|ups.model|ups.load|battery.charge|battery.runtime|driver.version.data|ups.firmware|ups.realpower)' | tr '\n' ';'; echo
REMOTE
  ;;
cutover)
  remote "IP=$IP bash -s" <<'REMOTE'
set -eu
st=$(upsc cyberpower@localhost ups.status 2>/dev/null || true)
case "$st" in OL|"OL CHRG") ;; *) echo "ABORT: UPS status is '$st', not online" >&2; exit 1;; esac
[ "$(midclt call ups.config | python3 -c 'import sys,json; print(json.load(sys.stdin)["mode"])')" = MASTER ] || { echo "ABORT: TrueNAS is not in MASTER mode (already cut over?)" >&2; exit 1; }
[ -f /mnt/primary_storage/nut-ups/etc/upsd.users ] || { echo "ABORT: run install first" >&2; exit 1; }
pelagos image ls | grep -q '^nut-ups:ubuntu26.04' || { echo "ABORT: image nut-ups:ubuntu26.04 missing" >&2; exit 1; }
echo "1/4 TrueNAS -> remote monitor of $IP:3493 (this stops its own driver and upsd)"
midclt call ups.update "{\"mode\":\"SLAVE\",\"remotehost\":\"$IP\",\"remoteport\":3493}" >/dev/null
echo "2/4 start the container"
systemctl start nut-ups
echo "3/4 wait for the UPS to answer through the container"
for i in $(seq 1 60); do upsc cyberpower@$IP ups.status >/dev/null 2>&1 && break; sleep 1; done
upsc cyberpower@$IP ups.status >/dev/null 2>&1 || { echo "FAILED: no answer from the container after 60 s -- run: nut-ups-ctl.sh rollback" >&2; exit 1; }
echo "4/4 enable at boot; mask TrueNAS's own driver units (in SLAVE mode there is no ups.conf, so nut-driver@cyberpower would fail and restart every 15 s, about 5700 log lines a day; rollback unmasks them)"
systemctl enable nut-ups >/dev/null 2>&1
systemctl mask --now nut-driver@cyberpower.service nut-driver-enumerator.service >/dev/null 2>&1
systemctl daemon-reload; systemctl reset-failed nut-driver@cyberpower.service nut-driver-enumerator.service 2>/dev/null || true
echo "cutover done; UPS status: $(upsc cyberpower@$IP ups.status)"
REMOTE
  ;;
rollback)
  remote "IP=$IP bash -s" <<'REMOTE'
set -u
echo "1/3 stop and disable the container"
systemctl disable --now nut-ups 2>&1 | tail -1
pelagos rm -f nut-ups >/dev/null 2>&1
echo "2/3 TrueNAS back to MASTER with its own driver (unmask its driver units first: cutover masks them)"
systemctl unmask nut-driver@cyberpower.service nut-driver-enumerator.service 2>&1 | tail -1
systemctl daemon-reload
midclt call ups.update '{"mode":"MASTER","remotehost":""}' >/dev/null
for i in $(seq 1 30); do upsc cyberpower@localhost ups.status >/dev/null 2>&1 && break; sleep 1; done
echo "3/3 UPS status via TrueNAS: $(upsc cyberpower@localhost ups.status 2>&1)  driver: $(upsc cyberpower@localhost driver.version.data 2>&1)"
REMOTE
  ;;
*) echo "usage: $0 install|status|cutover|rollback" >&2; exit 2;;
esac
