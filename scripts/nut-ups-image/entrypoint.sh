#!/bin/bash
# NUT UPS server for nazgul: HID driver + upsd + a master upsmon, in one container (Pelagos).
# Config is bind-mounted read-only at /etc/nut (ups.conf, upsd.conf, upsd.users, nut.conf,
# and, for the master monitor, upsmon.conf + upssched.conf).
#
# Why a master upsmon here: a *slave* `upsmon -c fsd` (which is what TrueNAS's middleware runs on the
# 30 s on-battery timer once TrueNAS is a remote monitor) shuts down only that one host; FSD does not
# propagate to the other slaves (tested 2026-12-21). The master in this container raises the FSD flag
# on the upssched timer so that every slave (TrueNAS, the Spark) is told to shut down, as on ipc4.
#
# What this container never does: ask the UPS to cut its output (no killpower). UPS A also powers the
# MikroTik and the router; cutting output on nazgul's shutdown would take the network (and with it the
# cluster's FSD path) down. Its upsmon SHUTDOWNCMD is a no-op (the hosts that matter shut themselves down).
#
# If the driver or upsd dies, the container exits non-zero so the owning systemd unit restarts it.
# upsmon is respawned in place (after a real FSD it exits by design).
set -u
UPS_NAME="${UPS_NAME:-cyberpower}"
DRIVER="${NUT_DRIVER:-usbhid-ups}"

mkdir -p /run/nut
chown nut:nut /run/nut
chmod 0770 /run/nut

# Diagnostics for the boot-time "Can't open /etc/nut/ups.conf: Operation not supported" (nazgul reboots 2026-12-21):
# print this container's own view of /etc/nut and whether root and nut can open ups.conf, at key moments.
diag() {
  echo "diag[$1] $(date -Is)"
  grep -E ' /etc/nut ' /proc/self/mountinfo | awk '{print "  mountinfo: id=" $1, "dev=" $3, "opts=" $6, $(NF-1), $NF}'
  for who in root nut; do
    if [ "$who" = root ]; then out=$(head -c1 /etc/nut/ups.conf 2>&1 >/dev/null)
    else out=$(setpriv --reuid=nut --regid=nut --clear-groups head -c1 /etc/nut/ups.conf 2>&1 >/dev/null); fi
    echo "  open ups.conf as $who: ${out:-ok}"
  done
}
diag before-driver

drv="$(command -v "$DRIVER" 2>/dev/null || ls /usr/libexec/nut/"$DRIVER" /lib/nut/"$DRIVER" /usr/lib/nut/"$DRIVER" 2>/dev/null | head -1)"
[ -n "$drv" ] || { echo "driver $DRIVER not found" >&2; exit 2; }
upsd_bin="$(command -v upsd || ls /usr/sbin/upsd /sbin/upsd 2>/dev/null | head -1)"
[ -n "$upsd_bin" ] || { echo "upsd not found" >&2; exit 2; }

echo "starting driver $drv for $UPS_NAME"
"$drv" -a "$UPS_NAME" -u root -F &
drv_pid=$!

# upsd needs the driver socket; wait up to 60 s for it
for _ in $(seq 1 60); do
  [ -S "/run/nut/$DRIVER-$UPS_NAME" ] && break
  kill -0 "$drv_pid" 2>/dev/null || { echo "driver exited before creating its socket" >&2; exit 1; }
  sleep 1
done

diag before-upsd
echo "starting upsd"
"$upsd_bin" -u nut -F &
upsd_pid=$!

mon_loop_pid=""
if [ -f /etc/nut/upsmon.conf ]; then
  sleep 2
  echo "starting master upsmon (respawned if it exits)"
  (
    while :; do
      upsmon -F
      echo "upsmon exited rc=$?; restarting in 5 s" >&2
      sleep 5
    done
  ) &
  mon_loop_pid=$!
fi

term() { kill "$drv_pid" "$upsd_pid" $mon_loop_pid 2>/dev/null; pkill -x upsmon 2>/dev/null; wait; exit 0; }
trap term TERM INT

# Only the driver and upsd are fatal; the upsmon loop is not waited on.
while :; do
  kill -0 "$drv_pid" 2>/dev/null || { echo "driver exited; stopping the container" >&2; break; }
  kill -0 "$upsd_pid" 2>/dev/null || { echo "upsd exited; stopping the container" >&2; diag upsd-exited; break; }
  sleep 2
done
kill "$drv_pid" "$upsd_pid" $mon_loop_pid 2>/dev/null
pkill -x upsmon 2>/dev/null
wait
exit 1
