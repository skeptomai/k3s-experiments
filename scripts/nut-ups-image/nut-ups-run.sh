#!/bin/bash
# Runs the nut-ups container (installed on nazgul as /usr/local/bin/nut-ups-run, started by nut-ups.service).
#
# 1. The UPS's USB node (/dev/bus/usb/BBB/DDD) changes if the UPS re-enumerates, so look it up from sysfs on every start.
# 2. The config is bind-mounted straight from the pool. Known issue (open): at every nazgul boot the first start fails
#    in the container with "Operation not supported" (non-root processes in freshly spawned Pelagos containers, before
#    containerd is up; not the config file) and the systemd retry works ~15-20 s later. See README.md, the diag() output
#    in entrypoint.sh and boot-probe/. Waiting for the file to be readable and copying it to tmpfs were both tried
#    and do not address the cause.
set -eu
CONF=${NUT_CONF_DIR:-/mnt/primary_storage/nut-ups/etc}
WAIT_TRIES=${WAIT_TRIES:-150}    # x 2 s = 5 min for root to be able to read the config, then fail and let systemd retry

for _ in $(seq 1 "$WAIT_TRIES"); do
  [ -r "$CONF/ups.conf" ] && [ -r "$CONF/upsd.users" ] && break
  echo "waiting for $CONF to be readable (pool still importing?)" >&2
  sleep 2
done
[ -r "$CONF/ups.conf" ] || { echo "config $CONF/ups.conf not readable" >&2; exit 1; }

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
