#!/usr/bin/env bash
# Installs the token-maintenance job on nazgul (script, service, timer) and enables the timer. Run from omen: scripts/openbao-token-maint/install.sh
set -euo pipefail
cd "$(dirname "$0")"; N=${NAZGUL:-root@nazgul.taildd208.ts.net}
scp -q openbao-token-maint.sh "$N:/usr/local/bin/openbao-token-maint.sh"
scp -q openbao-token-maint.service openbao-token-maint.timer "$N:/etc/systemd/system/"
ssh "$N" 'chmod 755 /usr/local/bin/openbao-token-maint.sh && systemctl daemon-reload && systemctl enable --now openbao-token-maint.timer && systemctl list-timers openbao-token-maint.timer --no-pager | head -3'
