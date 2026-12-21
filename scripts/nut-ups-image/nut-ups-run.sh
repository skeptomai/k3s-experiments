#!/bin/bash
# Runs the nut-ups container (installed on nazgul as /usr/local/bin/nut-ups-run, started by nut-ups.service).
#
# 1. The UPS's USB node (/dev/bus/usb/BBB/DDD) changes if the UPS re-enumerates, so look it up from sysfs on every start.
# 2. TrueNAS imports the data pool from its middleware (not from a systemd unit), so right after boot this unit can
#    start while /mnt/primary_storage is still being imported; upsd (as the container's nut user) then fails to open
#    /etc/nut/ups.conf with "Operation not supported" and the container restarts (seen at the 2026-12-21 reboot test:
#    two failed starts, third one fine). Wait until the config is readable as that user before starting.
set -eu
CONF=${NUT_CONF_DIR:-/mnt/primary_storage/nut-ups/etc}
NUT_UID=${NUT_UID:-100}   # uid/gid of `nut` inside the image (id nut)
NUT_GID=${NUT_GID:-101}
WAIT_TRIES=${WAIT_TRIES:-150}   # x 2 s = 5 min, then start anyway and let systemd retry

for _ in $(seq 1 "$WAIT_TRIES"); do
  setpriv --reuid="$NUT_UID" --regid="$NUT_GID" --clear-groups head -c1 "$CONF/ups.conf" >/dev/null 2>&1 && break
  echo "waiting for $CONF/ups.conf to be readable (pool still importing?)" >&2
  sleep 2
done

NODE=""
for d in /sys/bus/usb/devices/*; do
  [ "$(cat "$d/idVendor" 2>/dev/null)" = 0764 ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = 0601 ] || continue
  NODE=$(printf '/dev/bus/usb/%03d/%03d' "$(cat "$d/busnum")" "$(cat "$d/devnum")")
  break
done
[ -n "$NODE" ] && [ -e "$NODE" ] || { echo "CyberPower UPS (0764:0601) USB device not found" >&2; exit 1; }
[ -n "${DRY_RUN:-}" ] && { echo "dry run: would start with UPS at $NODE"; exit 0; }
PELAGOS="$(command -v pelagos)"
"$PELAGOS" rm -f nut-ups >/dev/null 2>&1 || true
echo "starting nut-ups with UPS at $NODE"
exec "$PELAGOS" run --name nut-ups --network bridge -p 3493:3493 --device "$NODE" \
  --bind-ro "$CONF":/etc/nut nut-ups:ubuntu26.04
