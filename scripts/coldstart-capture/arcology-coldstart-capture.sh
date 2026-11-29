#!/usr/bin/env bash
# Records the evidence for pelagos#659 (a Kata pod on ipc9 is not recovered for ~2.5 h after a node cold boot) while it is happening, with no human or
# Claude session present. Runs ON ipc9 from arcology-coldstart-capture.timer at 30, 60, 120 and 180 minutes after boot. Read-only: it only observes.
#
# Why a timer: the journal survives a reboot, but /run is tmpfs, so the Kata shared directory and the pelagos-cri evidence bundle
# (/run/pelagos-cri/shim/diag, written by v0.65.119 after repeated rejected Creates) are lost at the 21:00 shutdown or when the sandbox is deleted.
# The captures go to /var/lib/arcology-captures/boot-<boot time>/<HHMMSS>/ on disk; the newest 7 boots are kept. Fetch them with
# arcology repo hack/lab/coldstart-captures.sh (coldstart.sh check does it on a failure). A capture on a healthy boot is useful as a baseline.
# Usage: arcology-coldstart-capture.sh        (as root; CAPTURE_ROOT overrides the directory)
set -u
ROOT=${CAPTURE_ROOT:-/var/lib/arcology-captures}
BOOT=$(date -d "$(uptime -s)" +%Y%m%d-%H%M%S)
D="$ROOT/boot-$BOOT/$(date +%H%M%S)"
mkdir -p "$D" && cd "$D" || exit 0
t() { timeout 60 "$@" 2>&1; }          # every command is bounded and a failure never stops the capture
{
  echo "captured:  $(date -Is)"; echo "boot:      $(uptime -s)"; echo "uptime_s:  $(cut -d. -f1 /proc/uptime)"
  echo "host:      $(hostname)"; echo "pelagos:   $(pelagos --version 2>&1 | head -1)"; echo "kernel:    $(uname -r)"
} > meta.txt
t journalctl -b -u pelagos-cri --no-pager -o short-iso | gzip -c > pelagos-cri.journal.gz
# kubelet lines can be several KB each (a 3000-line tail was 12.9 MB): cut each to 1500 chars and compress
t journalctl -b -u k3s-agent --no-pager -o short-iso | grep -i -E "kata|sandbox|RunPodSandbox|CreateContainer|rpc error|ENOENT" | tail -n 3000 | cut -c1-1500 | gzip -c > k3s-agent-kata-errors.txt.gz
{ echo "# find /run/kata-containers -ls"; t find /run/kata-containers -ls; } > kata-run-tree.txt
{ echo "# ls -laR /run/kata-containers/shared/containers/passthrough/watchable"; t ls -laR /run/kata-containers/shared/containers/passthrough/watchable; } > kata-watchable.txt
{ echo "# ls -laR /run/pelagos-cri"; t ls -laR /run/pelagos-cri; } > pelagos-cri-run-tree.txt
[ -d /run/pelagos-cri/shim/diag ] && cp -a /run/pelagos-cri/shim/diag ./diag 2>/dev/null          # the v0.65.119 evidence bundle, if it exists
{ echo "# pelagos ps"; t pelagos ps; } > pelagos-ps.txt
{ echo "# processes of interest"; ps -eo pid,ppid,etimes,stat,args --sort=etimes | grep -E "kata|qemu|virtiofsd|cloud-hyp|pelagos|containerd-shim" | grep -v grep; } > processes.txt 2>&1
{ echo "# findmnt -R /run/kata-containers"; t findmnt -R /run/kata-containers; echo "# df -h /run /var/lib"; t df -h /run /var/lib; } > mounts.txt
{ echo "# systemctl status pelagos-cri k3s-agent"; t systemctl status pelagos-cri k3s-agent --no-pager -l; } > units.txt
t dmesg -T | tail -n 300 | gzip -c > dmesg.tail.gz
chmod -R go+rX "$D"
# keep the newest 7 boots only (explicit pattern, inside $ROOT)
ls -1d "$ROOT"/boot-* 2>/dev/null | sort | head -n -7 | xargs -r rm -rf
echo "captured to $D ($(du -sh "$D" | cut -f1))"
