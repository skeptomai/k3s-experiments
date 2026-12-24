#!/usr/bin/env bash
# Installs or upgrades Pelagos CRI on one or more ipc nodes.
# Run from any machine with SSH access to ipc4 via the tailnet.
# ipc5 and ipc6 are reached by jumping through ipc4.
#
# Installs the latest pelagos release deb (which includes both pelagos and
# pelagos-cri), sets up /usr/local/bin symlinks, writes the pelagos-cri systemd
# unit, installs the run-cilium-bpf.mount unit (pelagos#477 CNI workaround --
# see scripts/install-cilium.sh), and deploys the canonical k3s config from
# config/k3s-server.yaml or config/k3s-agent.yaml in the repo root. Safe to run
# multiple times (idempotent). Before the binary is replaced it also makes sure the needrestart override
# (scripts/install-needrestart-override.sh, a temporary workaround for pelagos#689) is installed on the node.
#
# Role-aware: deploys the server config (k3s-server.yaml on the etcd seed ipc4,
# k3s-server-join.yaml with the token injected on ipc5/ipc6) + the `k3s` unit on
# control-plane nodes, and the agent config + `k3s-agent` unit on workers ipc7-9.
# Role map: scripts/lib/node-roles.sh.
#
# Usage: ./install-pelagos.sh [--version vX.Y.Z] [node...]
#   --version: pin a specific release (default: latest)
#   node: ipc4 | ipc5 | ipc6 | ipc7 | ipc8 | ipc9 | a cloud agent hostname
#         (default: all six ipc nodes; cloud nodes must be named explicitly)
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SERVER="ipc4.taildd208.ts.net"
source "$REPO_ROOT/scripts/lib/node-roles.sh"
DEFAULT_NODES=(ipc4 ipc5 ipc6 ipc7 ipc8 ipc9)
# ipc4's entry is used both for SSH-jump decisions (see install_node) and,
# since 2026-08-24, injected into k3s-server.yaml's node-ip placeholder --
# ipc4's branch in ssh_cmd is keyed on `node == ipc4` directly, not on this
# map being non-empty, so populating it here doesn't change SSH routing.
declare -A NODE_IP=([ipc4]="192.168.88.55" [ipc5]="192.168.88.56" [ipc6]="192.168.88.57" [ipc7]="192.168.88.63" [ipc8]="192.168.88.64" [ipc9]="192.168.88.65")
# Cloud agents have no LAN IP -- reached directly via their own Tailscale
# MagicDNS name instead of jumping through ipc4. SSH user differs too
# (cloud images default to a vendor user, e.g. "ubuntu", not "cb").
declare -A CLOUD_NODE_USER=([aws-graviton-build]="ubuntu")

VERSION_PIN=""
NODES=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION_PIN="$2"; shift 2 ;;
        *) NODES+=("$1"); shift ;;
    esac
done
[[ ${#NODES[@]} -eq 0 ]] && NODES=("${DEFAULT_NODES[@]}")

# If any JOINING control-plane server (a server node other than the etcd seed) is
# targeted, fetch the live server token from the seed to inject into its join
# config. The token is a secret and is never stored in the repo config file.
SERVER_TOKEN=""
for n in "${NODES[@]}"; do
    if is_server_node "$n" && [[ "$n" != "$CLUSTER_INIT_NODE" ]]; then
        echo "=== Fetching server token from $CLUSTER_INIT_NODE (for joining servers) ==="
        SERVER_TOKEN=$(ssh -o StrictHostKeyChecking=no cb@"$SERVER" \
            "sudo cat /var/lib/rancher/k3s/server/token")
        break
    fi
done

echo "=== Fetching Pelagos release ==="
if [[ -n "$VERSION_PIN" ]]; then
    LATEST="$VERSION_PIN"
else
    LATEST=$(gh release list --repo pelagos-containers/pelagos --limit 1 --json tagName --jq '.[0].tagName')
fi
echo "Version: $LATEST"

install_node() {
    local node=$1
    local ssh_cmd svc k3s_config_b64 registries_b64 arch deb_arch deb_url

    if [ "$node" = "ipc4" ]; then
        ssh_cmd="ssh -o StrictHostKeyChecking=no cb@$SERVER"
    elif [[ -n "${NODE_IP[$node]:-}" ]]; then
        ssh_cmd="ssh -o StrictHostKeyChecking=no -J cb@$SERVER cb@${NODE_IP[$node]}"
    else
        # No LAN IP entry -> a cloud node, reached directly over Tailscale.
        ssh_cmd="ssh -o StrictHostKeyChecking=no ${CLOUD_NODE_USER[$node]:-ubuntu}@${node}.taildd208.ts.net"
    fi
    svc=$(k3s_service "$node")

    # BEFORE the pelagos binary is replaced: keep Ubuntu's needrestart from restarting the pause units of the pods that survive the drain (they keep
    # running the old, deleted binary, and the next unattended dpkg upgrade would restart them). Temporary workaround for pelagos#689, see
    # config/needrestart-pelagos.conf. A failure stops the install of this node: the replacement is what arms the problem.
    "$REPO_ROOT/scripts/install-needrestart-override.sh" "$node" || { echo "ERROR: the needrestart override is not in place on $node; not replacing the pelagos binary" >&2; return 1; }

    # Release asset arch matches the target node's actual CPU, not a fleet-wide
    # assumption -- lets one invocation mix amd64 (ipc4-9) and arm64 (cloud) nodes.
    arch=$($ssh_cmd uname -m)
    case "$arch" in
        x86_64)  deb_arch="amd64" ;;
        aarch64) deb_arch="arm64" ;;
        *) echo "ERROR: unrecognized arch '$arch' on $node" >&2; return 1 ;;
    esac
    deb_url=$(gh release view "$LATEST" --repo pelagos-containers/pelagos --json assets \
        --jq ".assets[] | select(.name | test(\"${deb_arch}[.]deb\")) | .url")

    # Role-aware k3s config:
    #   - etcd seed (ipc4)        -> server config (cluster-init)
    #   - joining server (ipc5/6) -> server-join config, token injected
    #   - LAN agent (ipc7-9)      -> agent config (node-class=fastest)
    #   - cloud agent             -> cloud agent config (node-class=cloud-arm64)
    if [ "$node" = "$CLUSTER_INIT_NODE" ]; then
        k3s_config_b64=$(sed -E "s|<NODE_IP>|${NODE_IP[$node]}|" \
            "$REPO_ROOT/config/k3s-server.yaml" | base64 -w0)
    elif is_server_node "$node"; then
        [[ -n "$SERVER_TOKEN" ]] || { echo "ERROR: server token not fetched for $node" >&2; return 1; }
        # Match either placeholder name (IPC1 on master / SEED on the migration branch).
        k3s_config_b64=$(sed -E "s|<INJECTED_AT_INSTALL_FROM_[A-Z0-9]+_TOKEN>|${SERVER_TOKEN}|; s|<NODE_IP>|${NODE_IP[$node]}|" \
            "$REPO_ROOT/config/k3s-server-join.yaml" | base64 -w0)
    elif [[ -n "${NODE_IP[$node]:-}" ]]; then
        k3s_config_b64=$(base64 -w0 < "$REPO_ROOT/config/k3s-agent.yaml")
    else
        k3s_config_b64=$(base64 -w0 < "$REPO_ROOT/config/k3s-agent-cloud.yaml")
    fi
    registries_b64=$(base64 -w0 < "$REPO_ROOT/config/pelagos-registries.toml")

    echo ""
    echo "=== Installing Pelagos $LATEST ($deb_arch) on $node ==="

    $ssh_cmd bash -s "$deb_url" "$svc" "$k3s_config_b64" "$registries_b64" <<'REMOTE'
set -euo pipefail
DEB_URL=$1
K3S_SERVICE=$2
K3S_CONFIG=$(echo "$3" | base64 -d)
REGISTRIES_CONFIG=$(echo "$4" | base64 -d)

echo "--- Installing deb ---"
curl -sL "$DEB_URL" -o /tmp/pelagos.deb
# dpkg -i unpacks but does NOT resolve/configure dependencies — on a fresh base OS
# it leaves the package "unconfigured". ALWAYS run `apt-get install -f` afterwards to
# configure it (and pull any missing dep), then verify. (Piping dpkg to `tail` masks
# its exit code, so the old `|| apt-get` fallback never fired — hence always run it.)
sudo dpkg -i /tmp/pelagos.deb 2>&1 | tail -5 || true
sudo apt-get install -f -y 2>&1 | tail -5
dpkg -l pelagos 2>/dev/null | grep -q "^ii" || { echo "ERROR: pelagos deb failed to configure"; exit 1; }

echo "--- Symlinking binaries ---"
sudo ln -sf /usr/bin/pelagos /usr/local/bin/pelagos
sudo ln -sf /usr/bin/pelagos-cri /usr/local/bin/pelagos-cri

echo "--- Writing systemd unit ---"
sudo tee /etc/systemd/system/pelagos-cri.service >/dev/null <<UNIT
[Unit]
Description=Pelagos CRI gRPC server
Documentation=https://github.com/pelagos-containers/pelagos
After=network.target
Before=${K3S_SERVICE}.service

[Service]
Type=simple
ExecStartPre=/usr/bin/mkdir -p /run/pelagos
ExecStart=/usr/local/bin/pelagos-cri --pelagos-bin /usr/local/bin/pelagos --socket /run/pelagos/cri.sock --metrics-addr 0.0.0.0:9091 \$PELAGOS_CRI_ARGS
Restart=always
RestartSec=5s
Environment=RUST_LOG=info
# Optional per-node settings, e.g. --shim-handler (pelagos-cri-shim-handlers add ...)
EnvironmentFile=-/etc/pelagos/cri.env
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
UNIT

echo "--- Writing run-cilium-bpf.mount unit (pelagos#477 workaround, remove when fixed) ---"
sudo tee /etc/systemd/system/run-cilium-bpf.mount >/dev/null <<'UNIT'
[Unit]
Description=bpffs for Cilium (pelagos#477 workaround -- remove when fixed)
Before=k3s.service k3s-agent.service pelagos-cri.service

[Mount]
What=bpf
Where=/run/cilium/bpf
Type=bpf
Options=rw,nosuid,nodev,noexec,relatime,mode=700

[Install]
WantedBy=local-fs.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now run-cilium-bpf.mount

echo "--- Deploying k3s config ---"
sudo mkdir -p /etc/rancher/k3s
echo "$K3S_CONFIG" | sudo tee /etc/rancher/k3s/config.yaml >/dev/null
echo "Config written:"
sudo cat /etc/rancher/k3s/config.yaml

echo "--- Deploying Pelagos registry mirror config ---"
sudo mkdir -p /etc/pelagos
echo "$REGISTRIES_CONFIG" | sudo tee /etc/pelagos/registries.toml >/dev/null
echo "Registries config written:"
sudo cat /etc/pelagos/registries.toml

echo "--- Narrowing sshd AcceptEnv (LANG LC_* -> LANG) ---"
# Ubuntu's default sshd_config ships "AcceptEnv LANG LC_*", which forwards
# whatever LC_* vars a client happens to have set -- including an empty one.
# Confirmed 2026-09-29: a client-side interactive shell (zsh + Powerlevel10k)
# can end up with LC_CTYPE exported as an empty string (not merely unset;
# verified directly via /proc/<pid>/environ on a live session), and ssh's
# SendEnv LC_* forwards it faithfully. glibc/bash then fail with
# `setlocale: LC_CTYPE: cannot change locale ('')` on every login, even
# though LANG alone is already sufficient here (all six nodes have
# en_US.utf8 installed and LANG=en_US.UTF-8 in /etc/default/locale) -- a
# clean test sending only LANG resolves the full locale correctly with no
# warning. Narrowing AcceptEnv to just LANG makes every node immune to any
# client (this one or a future one) forwarding a bad LC_* value, rather than
# relying on every client's shell config being clean. sed is idempotent --
# safe to re-run.
sudo sed -i 's/^AcceptEnv LANG LC_\* /AcceptEnv LANG /' /etc/ssh/sshd_config
grep -i '^AcceptEnv' /etc/ssh/sshd_config
sudo systemctl reload ssh

echo "--- Stopping $K3S_SERVICE before CRI restart (prevents container process orphaning) ---"
sudo systemctl stop "$K3S_SERVICE" || true
sleep 3

echo "--- Enabling and starting pelagos-cri ---"
sudo systemctl daemon-reload
sudo systemctl enable pelagos-cri
sudo systemctl restart pelagos-cri
sleep 5
sudo systemctl is-active pelagos-cri

echo "--- Starting $K3S_SERVICE ---"
sudo systemctl start "$K3S_SERVICE"

pelagos --version
echo "Done"
REMOTE

    echo "Done: $node"
}

for node in "${NODES[@]}"; do
    install_node "$node"
done

echo ""
echo "=== Node status ==="
sleep 10
ssh -o StrictHostKeyChecking=no cb@"$SERVER" "sudo kubectl get nodes -o wide"
