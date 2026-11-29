#!/usr/bin/env bash
# Installs the cold-start capture (script, service, timer) on a node and enables the timer. Default node: ipc9 (the Kata node).
# Run from omen: scripts/coldstart-capture/install.sh [node]
set -euo pipefail
cd "$(dirname "$0")"; NODE=${1:-ipc9}
if [ "$NODE" = ipc4 ]; then J=(); T=cb@ipc4.taildd208.ts.net; else J=(-J cb@ipc4.taildd208.ts.net); T=cb@$NODE; fi
scp -q "${J[@]}" arcology-coldstart-capture.sh arcology-coldstart-capture.service arcology-coldstart-capture.timer "$T:/tmp/"
ssh "${J[@]}" "$T" 'sudo install -m 755 /tmp/arcology-coldstart-capture.sh /usr/local/bin/arcology-coldstart-capture.sh && sudo install -m 644 /tmp/arcology-coldstart-capture.service /tmp/arcology-coldstart-capture.timer /etc/systemd/system/ && rm -f /tmp/arcology-coldstart-capture.* && sudo mkdir -p /var/lib/arcology-captures && sudo systemctl daemon-reload && sudo systemctl enable --now arcology-coldstart-capture.timer && systemctl list-timers arcology-coldstart-capture.timer --no-pager | head -4'
