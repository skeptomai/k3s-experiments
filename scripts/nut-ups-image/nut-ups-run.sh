#!/bin/bash
# Runs the nut-ups container (installed on nazgul as /usr/local/bin/nut-ups-run, started by nut-ups.service).
#
# 1. The UPS's USB node (/dev/bus/usb/BBB/DDD) changes if the UPS re-enumerates, so look it up from sysfs on every start.
# 2. The config is COPIED to a tmpfs (/run/nut-ups/etc) and that copy is what the container mounts. Reason (nazgul reboot
#    tests 2026-12-21): this unit starts the moment TrueNAS finishes importing the data pool, and for a few seconds after
#    that upsd (running as the container's nut user) fails to open /etc/nut/ups.conf on the pool's NFSv4-ACL dataset with
#    "Operation not supported", while root (the driver, and this script) reads it fine. Waiting until the file was readable
#    as the nut user did not help (it passed, then upsd failed 3 s later), so take the pool out of the picture: the copy is
#    made as root and lives on tmpfs, where permissions are plain POSIX. The source of truth stays on the pool.
set -eu
SRC=${NUT_CONF_DIR:-/mnt/primary_storage/nut-ups/etc}
RUN=${NUT_RUN_DIR:-/run/nut-ups/etc}
NUT_GID=${NUT_GID:-101}          # gid of `nut` inside the image (id nut)
WAIT_TRIES=${WAIT_TRIES:-150}    # x 2 s = 5 min for root to be able to read the source, then fail and let systemd retry

for _ in $(seq 1 "$WAIT_TRIES"); do
  [ -r "$SRC/ups.conf" ] && [ -r "$SRC/upsd.users" ] && break
  echo "waiting for $SRC to be readable (pool still importing?)" >&2
  sleep 2
done
[ -r "$SRC/ups.conf" ] || { echo "config $SRC/ups.conf not readable" >&2; exit 1; }

rm -rf "$(dirname "$RUN")"
mkdir -p "$RUN"
chmod 0750 "$(dirname "$RUN")" "$RUN"
cp "$SRC"/* "$RUN"/
chown 0:"$NUT_GID" "$(dirname "$RUN")" "$RUN" "$RUN"/*
chmod 0750 "$(dirname "$RUN")" "$RUN"
chmod 0640 "$RUN"/*

NODE=""
for d in /sys/bus/usb/devices/*; do
  [ "$(cat "$d/idVendor" 2>/dev/null)" = 0764 ] && [ "$(cat "$d/idProduct" 2>/dev/null)" = 0601 ] || continue
  NODE=$(printf '/dev/bus/usb/%03d/%03d' "$(cat "$d/busnum")" "$(cat "$d/devnum")")
  break
done
[ -n "$NODE" ] && [ -e "$NODE" ] || { echo "CyberPower UPS (0764:0601) USB device not found" >&2; exit 1; }
[ -n "${DRY_RUN:-}" ] && { echo "dry run: config copied to $RUN, would start with UPS at $NODE"; exit 0; }
PELAGOS="$(command -v pelagos)"
"$PELAGOS" rm -f nut-ups >/dev/null 2>&1 || true
echo "starting nut-ups with UPS at $NODE (config from $RUN)"
exec "$PELAGOS" run --name nut-ups --network bridge -p 3493:3493 --device "$NODE" \
  --bind-ro "$RUN":/etc/nut nut-ups:ubuntu26.04
