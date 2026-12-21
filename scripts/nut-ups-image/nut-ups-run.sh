#!/bin/bash
# Runs the nut-ups container (installed on nazgul as /usr/local/bin/nut-ups-run, started by nut-ups.service).
# The UPS's USB node (/dev/bus/usb/BBB/DDD) changes if the UPS re-enumerates, so look it up from sysfs on every start.
set -eu
NODE=""
for d in /sys/bus/usb/devices/*; do
  [ "$(cat "$d/idVendor" 2>/dev/null)" = 0764 ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = 0601 ] || continue
  NODE=$(printf '/dev/bus/usb/%03d/%03d' "$(cat "$d/busnum")" "$(cat "$d/devnum")")
  break
done
[ -n "$NODE" ] && [ -e "$NODE" ] || { echo "CyberPower UPS (0764:0601) USB device not found" >&2; exit 1; }
PELAGOS="$(command -v pelagos)"
"$PELAGOS" rm -f nut-ups >/dev/null 2>&1 || true
echo "starting nut-ups with UPS at $NODE"
exec "$PELAGOS" run --name nut-ups --network bridge -p 3493:3493 --device "$NODE" \
  --bind-ro /mnt/primary_storage/nut-ups/etc:/etc/nut nut-ups:ubuntu26.04
