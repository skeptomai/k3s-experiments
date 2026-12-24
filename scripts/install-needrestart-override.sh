#!/usr/bin/env bash
# Install (or remove, or check) the needrestart override that keeps Ubuntu's needrestart from restarting Pelagos pause units.
# TEMPORARY WORKAROUND for pelagos-containers/pelagos#689; see config/needrestart-pelagos.conf for the reason and for when to remove it.
#
#   scripts/install-needrestart-override.sh [--check|--remove] [node...]     (default nodes: ipc4 ipc5 ipc6 ipc7 ipc8 ipc9)
#
# Default: write /etc/needrestart/conf.d/50-pelagos.conf (root, 644) if it is missing or differs, then prove that needrestart still reads its
# configuration (`needrestart -b -r l`, list only, never restarts anything; a broken drop-in would break the dpkg post-invoke hook of every apt
# run) and that it knows the override. --check changes nothing and exits 1 if a node is off. --remove deletes the file.
# Idempotent. STATUS 2026-12-24: the override was removed from all six nodes (`--remove`) and install-pelagos.sh no longer calls this script, because
# pelagos#689/#691 (0.65.125) made pause units run from /var/lib/pelagos/pause-bin/; see CLAUDE.md. Kept for the case that this ever regresses.
set -uo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$REPO_ROOT/config/needrestart-pelagos.conf"; DST=/etc/needrestart/conf.d/50-pelagos.conf
SERVER="ipc4.taildd208.ts.net"
declare -A NODE_IP=([ipc4]="192.168.88.55" [ipc5]="192.168.88.56" [ipc6]="192.168.88.57" [ipc7]="192.168.88.63" [ipc8]="192.168.88.64" [ipc9]="192.168.88.65")
MODE=install; NODES=()
for a in "$@"; do case "$a" in --check) MODE=check;; --remove) MODE=remove;; -h|--help) sed -n 2,12p "$0"; exit 0;; -*) echo "unknown option $a" >&2; exit 2;; *) NODES+=("$a");; esac; done
[ ${#NODES[@]} -gt 0 ] || NODES=(ipc4 ipc5 ipc6 ipc7 ipc8 ipc9)
[ -s "$SRC" ] || { echo "missing $SRC" >&2; exit 2; }
WANT=$(sha256sum < "$SRC" | cut -d' ' -f1)
rsh() { local n=$1; shift; if [ "$n" = ipc4 ]; then ssh -o BatchMode=yes -o ConnectTimeout=15 "cb@$SERVER" "$@"; else ssh -o BatchMode=yes -o ConnectTimeout=15 -J "cb@$SERVER" "cb@${NODE_IP[$n]}" "$@"; fi; }
bad=0
for n in "${NODES[@]}"; do
  [ -n "${NODE_IP[$n]:-}" ] || { echo "$n: not an ipc node, skipped"; continue; }
  have=$(rsh "$n" "[ -f $DST ] && sudo sha256sum $DST | cut -d' ' -f1; true") || { echo "$n: FAIL cannot reach the node"; bad=1; continue; }
  case "$MODE" in
    remove)
      if [ -n "$have" ]; then rsh "$n" "sudo mv $DST /root/50-pelagos.conf.removed-\$(date +%s)" && echo "$n: removed (the file was moved to /root)" || { echo "$n: FAIL remove"; bad=1; }; else echo "$n: not installed"; fi;;
    check|install)
      if [ "$have" != "$WANT" ]; then
        if [ "$MODE" = check ]; then echo "$n: FAIL the override is ${have:+different}${have:-missing}"; bad=1; continue; fi
        rsh "$n" "sudo install -d -m 755 /etc/needrestart/conf.d && sudo tee $DST >/dev/null && sudo chmod 644 $DST && sudo chown root:root $DST" < "$SRC" || { echo "$n: FAIL write"; bad=1; continue; }
        echo "$n: wrote $DST"
      fi
      # Prove two things. (1) needrestart still reads its whole configuration with the drop-in (a broken drop-in would break the dpkg post-invoke hook of
      # every apt run): `needrestart -b -r l` is list-only and restarts nothing. (2) The override does its job: replay needrestart 3.11's own decision
      # (the first sorted override_rc regex that matches a service name decides; /usr/sbin/needrestart lines 1135-1168) on the real configuration files
      # for one pause unit (must be skipped) and for fwupd.service (must still be restarted). List mode cannot show this: it prints every candidate
      # before the overrides are applied.
      out=$(rsh "$n" 'sudo needrestart -b -r l 2>&1; echo rc=$?; perl -e '"'"'our %nrconf=(override_rc=>{}); for my $f ("/etc/needrestart/needrestart.conf", sort glob("/etc/needrestart/conf.d/*.conf")) { do $f; print "CFGERR $f $@\n" if $@ } my @k=sort keys %{$nrconf{override_rc}}; for my $rc (@ARGV) { my $r=1; for my $re (@k) { next unless $rc =~ /$re/; $r=$nrconf{override_rc}->{$re}; last } print "DECIDE $rc ".($r?"restart":"skip")."\n" }'"'"' pelagos-sbx-0123456789ab.service fwupd.service 2>&1')
      rc=$(echo "$out" | sed -n 's/^rc=//p' | tail -1)
      if [ "$rc" = 0 ] && echo "$out" | grep -q "NEEDRESTART-VER" && ! echo "$out" | grep -q CFGERR \
         && echo "$out" | grep -q "^DECIDE pelagos-sbx-0123456789ab.service skip" && echo "$out" | grep -q "^DECIDE fwupd.service restart"; then
        echo "$n: ok (override present; needrestart parses its configuration; pause units are skipped, other services are still restarted)"
      else echo "$n: FAIL needrestart rc=$rc"; echo "$out" | grep -E "CFGERR|DECIDE|rc=" | head -5 | sed 's/^/    /'; bad=1; fi;;
  esac
done
exit $bad
