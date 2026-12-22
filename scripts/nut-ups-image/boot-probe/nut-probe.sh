#!/bin/bash
# TEMPORARY boot probe v2 (nut-ups / boot-time EOPNOTSUPP investigation, 2026-12-21). Output in /root/nut-probe/.
D=/root/nut-probe; rm -rf "$D"; mkdir -p "$D"
LOG=$D/probe.log
snap() { # snap <name>
  { lsmod | sort; } > "$D/$1.lsmod" 2>&1
  sysctl -a 2>/dev/null | sort > "$D/$1.sysctl"
  { cat /proc/mounts; } > "$D/$1.mounts" 2>&1
  { echo "controllers: $(cat /sys/fs/cgroup/cgroup.controllers 2>&1)"; echo "subtree: $(cat /sys/fs/cgroup/cgroup.subtree_control 2>&1)"; ls /sys/fs/cgroup | head -60; } > "$D/$1.cgroup" 2>&1
  { systemctl list-units --state=active --no-legend --plain 2>/dev/null | awk '{print $1}' | sort; } > "$D/$1.units"
  cat /proc/filesystems > "$D/$1.filesystems"
}
timeout 170 bpftrace -e '
kretprobe:inode_permission,kretprobe:security_inode_permission,kretprobe:generic_permission,kretprobe:do_open_execat,kretprobe:bprm_execve,kretprobe:security_bprm_check,kretprobe:security_bprm_creds_for_exec,kretprobe:security_file_open,kretprobe:ima_bprm_check,kretprobe:ima_file_check,kretprobe:apparmor_bprm_creds_for_exec,kretprobe:apparmor_file_open,kretprobe:ipe_bprm_check_security
/(int32)retval == -95/ { printf("%d ms %s comm=%s pid=%d uid=%d\n", nsecs/1000000, probe, comm, pid, uid); }
kretprobe:do_execveat_common /(int32)retval == -95/ { printf("%d ms EXECVE-FAIL comm=%s pid=%d\n", nsecs/1000000, comm, pid); print(kstack); }' > "$D/bpf.log" 2>&1 &
snap S0-early
prev=""; flipped=0; n=0
while [ $SECONDS -lt 170 ]; do
  n=$((n+1))
  up=$(cut -d' ' -f1 /proc/uptime)
  out=$(timeout 25 pelagos run --rm --network none --user 100:101 nut-ups:ubuntu26.04 head -c1 /etc/passwd 2>&1 >/dev/null | tr '\n' ' ' | cut -c1-110)
  [ -z "$out" ] && res=ok || res="FAIL:$out"
  st=$(systemctl is-active containerd docker apparmor ix-etc middlewared 2>&1 | tr '\n' ',')
  echo "up=$up #$n $res  [containerd,docker,apparmor,ix-etc,middlewared]=$st" >> "$LOG"
  case "$res" in ok) cur=ok;; *) cur=fail;; esac
  if [ "$cur" = fail ] && [ ! -e "$D/S1-fail.lsmod" ]; then snap S1-fail; fi
  if [ "$cur" = ok ] && [ "$prev" = fail ] && [ "$flipped" = 0 ]; then snap S2-ok; flipped=1; echo "up=$up FLIP fail->ok" >> "$LOG"; fi
  prev=$cur
  sleep 0.2
done
