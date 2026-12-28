#!/usr/bin/env bash
# Deploys PXE config files from repo to nazgul:
#   - MAC-*.ipxe boot scripts → netbootxyz menus directory
#   - autoinstall user-data/meta-data → pxe_assets/autoinstall/
# Run from omen after committing changes to pxe/.
#
# TAILSCALE AUTH KEY: the autoinstall templates in this (PUBLIC) repo hold the placeholder __TS_AUTHKEY__, never a key
# (a real key sat in them from 2026-06-01 until 2026-12-28). The key is injected here at deploy time into a private
# temp file and copied to nazgul; it is never written into the repo. Where the key comes from, in order:
#   1. env TS_AUTHKEY (tskey-auth-...), 2. 1Password: `op read "$TS_AUTHKEY_OP_REF"` (default
#   op://Private/Tailscale auth key (k3s nodes)/credential; ONE 1Password prompt appears, approve it).
# Create the key in the Tailscale admin console (Settings -> Keys): short expiry (they last at most 90 days), ideally
# single-use, preauthorized. A node only needs it while it is (re)installed. ALLOW_NO_TS_KEY=1 deploys without a key
# (new nodes then come up without Tailscale and need a manual `tailscale up`).
#   bash scripts/deploy-pxe-configs.sh --self-test    # fake key, nothing is sent anywhere
set -euo pipefail

REPO="$(cd "$(dirname "$0")/.." && pwd)"
NAZGUL_MENUS_PATH="/mnt/.ix-apps/app_mounts/netbootxyz/config/menus"
NAZGUL_MENUS="root@nazgul:${NAZGUL_MENUS_PATH}"
NAZGUL_AI_PATH="/mnt/primary_storage/pxe_assets/autoinstall"
NAZGUL_AUTOINSTALL="root@nazgul:${NAZGUL_AI_PATH}"
TS_AUTHKEY_OP_REF="${TS_AUTHKEY_OP_REF:-op://Private/Tailscale auth key (k3s nodes)/credential}"
TMPFILES=()
cleanup() { [ ${#TMPFILES[@]} -gt 0 ] && rm -f "${TMPFILES[@]}"; return 0; }
trap cleanup EXIT

# resolve_key: sets TS_KEY (may be empty only with ALLOW_NO_TS_KEY=1); returns 1 with a message otherwise.
resolve_key() {
    TS_KEY="${TS_AUTHKEY:-}"
    if [ -z "$TS_KEY" ] && [ "${ALLOW_NO_TS_KEY:-0}" != 1 ]; then
        if command -v op >/dev/null 2>&1; then
            echo "Reading the Tailscale auth key from 1Password ($TS_AUTHKEY_OP_REF): approve the prompt." >&2
            TS_KEY="$(op read "$TS_AUTHKEY_OP_REF" 2>/dev/null)" || TS_KEY=""
        fi
    fi
    if [ -z "$TS_KEY" ] && [ "${ALLOW_NO_TS_KEY:-0}" != 1 ]; then
        echo "ERROR: no Tailscale auth key. Set TS_AUTHKEY, or store one at $TS_AUTHKEY_OP_REF, or ALLOW_NO_TS_KEY=1 (see the header)." >&2
        return 1
    fi
    if [ -n "$TS_KEY" ] && ! [[ "$TS_KEY" =~ ^tskey-auth-[A-Za-z0-9]+-[A-Za-z0-9]+$ ]]; then
        echo "ERROR: the key does not look like a Tailscale auth key (tskey-auth-...)." >&2
        return 1
    fi
}

# render_userdata TEMPLATE OUTFILE : substitutes the placeholder (key via the environment, never argv) into a 0600 file.
render_userdata() {
    TS_KEY_ENV="$TS_KEY" python3 - "$1" "$2" <<'PY'
import os, sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src).read().replace("__TS_AUTHKEY__", os.environ.get("TS_KEY_ENV", ""))
fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600); os.write(fd, text.encode()); os.close(fd)
PY
}

if [ "${1:-}" = "--self-test" ]; then
    fail=0; ok() { echo "  ok: $1"; }; bad() { echo "  FAIL: $1"; fail=1; }
    T="$(mktemp -d)"; TMPFILES+=("$T/rendered"); trap 'rm -rf "$T"' EXIT
    FAKE="tskey-auth-kFAKE0000CNTRL-FAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE"
    tpl="$(ls "$REPO"/pxe/autoinstall/*/user-data | head -1)"
    grep -q "__TS_AUTHKEY__" "$tpl" && ok "template carries the placeholder" || bad "template has no placeholder"
    if grep -rEq "tskey-(auth|client|api)-[A-Za-z0-9]{8,}[-A-Za-z0-9]*[A-Za-z0-9]{20,}" "$REPO/pxe"; then bad "a real-looking Tailscale key is in pxe/"; else ok "no real-looking Tailscale key anywhere in pxe/"; fi
    TS_AUTHKEY="$FAKE" ALLOW_NO_TS_KEY=0 resolve_key && [ "$TS_KEY" = "$FAKE" ] && ok "fake key accepted" || bad "fake key rejected"
    render_userdata "$tpl" "$T/rendered"
    ! grep -q "__TS_AUTHKEY__" "$T/rendered" && ok "placeholder gone after rendering" || bad "placeholder left"
    [ "$(grep -c "$FAKE" "$T/rendered")" = 1 ] && ok "fake key present exactly once" || bad "fake key count wrong"
    [ "$(diff "$tpl" "$T/rendered" | grep -c '^>')" = 1 ] && ok "only the key line differs from the template" || bad "other lines differ"
    [ "$(stat -c %a "$T/rendered")" = 600 ] && ok "rendered file is mode 600" || bad "rendered file mode is $(stat -c %a "$T/rendered")"
    (TS_AUTHKEY="not-a-key" resolve_key 2>/dev/null) && bad "malformed key accepted" || ok "malformed key refused"
    (PATH=/nonexistent:/usr/bin/nothing TS_AUTHKEY="" ALLOW_NO_TS_KEY=0 resolve_key 2>/dev/null) && bad "empty key accepted" || ok "no key and no 1Password -> refuses to deploy"
    (TS_AUTHKEY="" ALLOW_NO_TS_KEY=1 resolve_key 2>/dev/null) && ok "ALLOW_NO_TS_KEY=1 allows an empty key" || bad "ALLOW_NO_TS_KEY ignored"
    [ "$fail" = 0 ] && echo "SELF-TEST PASSED" || { echo "SELF-TEST FAILED"; exit 1; }
    exit 0
fi

resolve_key

echo "Deploying pxe-control.sh to nazgul..."
scp "$REPO/scripts/pxe-control.sh" "root@nazgul:~/pxe-control.sh"

echo "Deploying MAC iPXE boot scripts (as disabled)..."
for f in "$REPO"/pxe/MAC-*.ipxe; do
    name="$(basename "$f")"
    echo "  $name"
    scp "$f" "${NAZGUL_MENUS}/${name}.disabled"
    ssh root@nazgul "chown apps:apps ${NAZGUL_MENUS_PATH}/${name}.disabled"
done

echo "Deploying autoinstall configs..."
for dir in "$REPO"/pxe/autoinstall/*/; do
    mac="$(basename "$dir")"
    echo "  $mac"
    # Create the dir with mode 0755 FIRST — nginx (the netboot asset server)
    # needs the traverse (x) bit to serve user-data/meta-data, or cloud-init
    # gets 403 and the autoinstall stalls. A bare scp into a missing dir left
    # it 0744 (no group/other x), which silently broke new nodes' installs.
    ssh root@nazgul "mkdir -p '${NAZGUL_AI_PATH}/${mac}' && chmod 755 '${NAZGUL_AI_PATH}/${mac}'"
    rendered="$(mktemp)"; TMPFILES+=("$rendered")
    render_userdata "$dir/user-data" "$rendered"
    if grep -q "__TS_AUTHKEY__" "$rendered"; then echo "ERROR: placeholder left in the rendered user-data for $mac" >&2; exit 1; fi
    scp "$rendered" "${NAZGUL_AUTOINSTALL}/${mac}/user-data"
    scp "$dir/meta-data" "${NAZGUL_AUTOINSTALL}/${mac}/"
    ssh root@nazgul "chmod 644 '${NAZGUL_AI_PATH}/${mac}/user-data' '${NAZGUL_AI_PATH}/${mac}/meta-data'"
done

echo "Done."
