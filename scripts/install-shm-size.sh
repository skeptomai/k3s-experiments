#!/usr/bin/env bash
# Size /dev/shm persistently on Kata nodes.
#
# Kata guest RAM is a file in /dev/shm (about 600 MiB per small control plane), and the default tmpfs is capped at 50% of RAM.
# On a 31 GB node that admits about 24 control-plane pods; 70% admits about 36. A remount alone is lost at reboot.
# An /etc/fstab line does NOT work here (systemd's fstab generator accepts it but creates no unit for /dev/shm; checked on ipc9), so this
# installs a oneshot unit, shm-size.service, that remounts /dev/shm with the size before the container runtime and k3s start.
# Growing a tmpfs is non-disruptive; pages are only used when written, but they compete with everything else for RAM.
#
# Usage: install-shm-size.sh <SIZE|PCT> [node...]      e.g. install-shm-size.sh 70% ipc9      (default node: ipc9, the Kata node)
# Sizing: see docs/kata-shm-sizing.md in the Arcology repo. Pelagos-side tracking: pelagos#669.
set -euo pipefail

SIZE="${1:?usage: install-shm-size.sh <SIZE|PCT> [node...]}"; shift || true
[[ "$SIZE" =~ ^[0-9]+(%|[kKmMgG])?$ ]] || { echo "bad size: $SIZE" >&2; exit 2; }
NODES=("$@"); [[ ${#NODES[@]} -eq 0 ]] && NODES=(ipc9)

IPC4_HOST="cb@ipc4.taildd208.ts.net"
SSH_OPTS="-o StrictHostKeyChecking=accept-new -o ConnectTimeout=10 -o BatchMode=yes"
declare -A NODE_IP=([ipc4]="192.168.88.55" [ipc5]="192.168.88.56" [ipc6]="192.168.88.57" [ipc7]="192.168.88.63" [ipc8]="192.168.88.64" [ipc9]="192.168.88.65")

for node in "${NODES[@]}"; do
  if [[ "$node" == "ipc4" ]]; then ssh_cmd="ssh $SSH_OPTS $IPC4_HOST"; else ssh_cmd="ssh $SSH_OPTS -J $IPC4_HOST cb@${NODE_IP[$node]}"; fi
  echo "Sizing /dev/shm on $node to $SIZE..."
  $ssh_cmd "sudo SIZE='$SIZE' bash -s" <<'ENDSSH'
set -euo pipefail
# drop the ineffective fstab line an earlier version of this script wrote
sed -i '/managed by install-shm-size.sh/d' /etc/fstab
cat > /etc/systemd/system/shm-size.service <<EOF
[Unit]
Description=Size /dev/shm for Kata guest memory
After=local-fs.target
Before=pelagos-cri.service k3s.service k3s-agent.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/bin/mount -o remount,size=${SIZE} /dev/shm
[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable shm-size.service >/dev/null 2>&1
systemctl restart shm-size.service
findmnt /dev/shm -o TARGET,SIZE,OPTIONS
systemd-analyze verify /etc/systemd/system/shm-size.service 2>&1 | grep -v -E 'pelagos-cri|k3s' || true
ENDSSH
done
