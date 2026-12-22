# boot-probe: find why non-root processes in new Pelagos containers get EOPNOTSUPP at nazgul boot

**Not installed.** Install it only for a planned, approved nazgul reboot (Plex, Forgejo, the registries, Prometheus
and Grafana go down ~3 min and the OpenBao satellite reseals: unseal with `scripts/openbao-satellite-unseal.sh`).

## The problem it is for (2026-12-21, see `../README.md`)

At every nazgul boot the first `nut-ups` start fails (`upsd: Can't open /etc/nut/ups.conf: Operation not supported`,
or `setpriv: failed to execute head: Operation not supported` in the container diagnostics) and the unit's retry
works ~15-20 s later. Other Pelagos containers fail the same way (`pelagos: error: spawn 'openbao-satellite' failed:
Failed to spawn process: Not supported (os error 95)`, same for `mktxp`), in every boot, always before `containerd`
starts. Ruled out: the config file, the pool mount (mount ID is stable; root and nut read the file fine on the host),
a stale bind mount. Root cause unknown. The overlay rootfs layers are on the boot pool (`/var/lib/pelagos`, acltype off).

## What the probe records (`/root/nut-probe/`, for the first ~170 s of boot)

- `probe.log`: every ~0.3 s a throwaway `pelagos run --user 100:101 ... head -c1 /etc/passwd`, ok/FAIL, with uptime
  and whether containerd, docker, apparmor, ix-etc and middlewared are active; a `FLIP fail->ok` line at the transition.
- `bpf.log`: `bpftrace` kretprobes on the permission / exec / LSM functions that return -95, and the kernel stack when
  `execve` fails (`kstack`), so the failing function is named.
- `S1-fail.*` and `S2-ok.*`: modules, sysctls, mounts, cgroups, active units and filesystems at the first failure and
  the first success. `diff S1-fail.sysctl S2-ok.sysctl` etc. shows what changed.

## Install / remove

```
scp nut-probe.sh root@nazgul.taildd208.ts.net:/usr/local/bin/nut-probe.sh
scp nut-probe.service root@nazgul.taildd208.ts.net:/etc/systemd/system/nut-probe.service
ssh root@nazgul.taildd208.ts.net 'chmod +x /usr/local/bin/nut-probe.sh && systemctl daemon-reload && systemctl enable nut-probe.service'
# ... planned reboot, read /root/nut-probe/, then remove it:
ssh root@nazgul.taildd208.ts.net 'systemctl disable nut-probe.service; rm -f /etc/systemd/system/nut-probe.service /usr/local/bin/nut-probe.sh; systemctl daemon-reload'
```
`bpftrace` and `perf` exist on nazgul, `strace` does not. The probe starts in `sysinit.target`, so it is running before
`nut-ups` and the other containers.
