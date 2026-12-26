# nut-ups: nazgul's UPS NUT server in a Pelagos container

Runs `usbhid-ups` + `upsd` + a **master** `upsmon` for nazgul's UPS (UPS A: nazgul, the Spark, the main
router, the MikroTik, the IoT WiFi) in a Pelagos container built from Ubuntu 26.04 (NUT **2.8.4**, same as
ipc4). Replaces TrueNAS's bundled NUT 2.8.0 (HID driver 0.6) for this UPS. Gain: the newer HID driver, so
**measured** watts (`ups.realpower`) and `ups.firmware`. Cutover done 2026-12-21.

TrueNAS stays in the loop as a **remote monitor** (UPS service mode `SLAVE`, remote host `192.168.89.2:3493`).
The Spark's `upsmon` is unchanged (still `cyberpower@192.168.89.2`).

## Files

| File | Role |
|---|---|
| `Remfile`, `entrypoint.sh`, `upssched-cmd.sh` | the image (`nut-ups:ubuntu26.04`, built on nazgul with `pelagos build`) |
| `nut-ups.service`, `nut-ups-run.sh` | systemd unit + wrapper installed on nazgul (`/etc/systemd/system`, `/usr/local/bin/nut-ups-run`) |
| `nut-ups-ctl.sh` | run from omen: `install`, `status`, `cutover`, `rollback` |
| `test-dummy.sh` | safe end-to-end test against a FAKE UPS (`dummy-ups`): `ssh root@nazgul 'bash -s' < test-dummy.sh` |

Config lives only on nazgul, root-only: `/mnt/primary_storage/nut-ups/etc/` (the monitor password is copied from
TrueNAS's own UPS config by `install`; it is never in the repo).

## Build

```
scp Remfile entrypoint.sh upssched-cmd.sh root@nazgul.taildd208.ts.net:/root/nut-ups-build/
ssh root@nazgul.taildd208.ts.net 'cd /root/nut-ups-build && pelagos build -t nut-ups:ubuntu26.04 .'
```
Then `./nut-ups-ctl.sh install` (idempotent, starts nothing) and `./nut-ups-ctl.sh cutover`.

## Design decisions (each one cost something to learn)

- **A master `upsmon` runs inside the container.** TrueNAS's middleware, on its 30 s on-battery timer, runs
  `upsmon -c fsd` locally. As a *slave* that shuts down only nazgul: FSD does **not** propagate to other slaves
  (tested 2026-12-21: the TrueNAS stand-in shut down, the Spark stand-in did not). The master here raises FSD
  from its own `upssched` timer (**25 s**, so it goes out before TrueNAS's own 30 s) so TrueNAS and the Spark
  are both told to shut down. If the Spark misses it, a slave that loses contact with a UPS that was on battery
  shuts down anyway after DEADTIME.
- **No killpower, ever.** `POWERDOWNFLAG` points at a path nothing creates, and `SHUTDOWNCMD` is `/bin/true`.
  TrueNAS already had `powerdown = False`, so nazgul's shutdown did not cut the UPS output before either; UPS A also
  powers the MikroTik and router, and cutting its output would take the network down.
- **The USB node is looked up from sysfs at every start** (`nut-ups-run.sh`), because `/dev/bus/usb/BBB/DDD`
  changes if the UPS re-enumerates; Pelagos `--device` binds one node.
- **Retry forever** (`Restart=always`, `RestartSec=10`, `StartLimitIntervalSec=0`): the lesson of ipc4's
  `nut-server` dying on the systemd start limit after the 2026-12-20 outage.
- Ubuntu 26.04 puts NUT drivers in `/usr/libexec/nut`, not `/lib/nut`.
- `pelagos run` defaults to `pasta` networking, which fails here; the container uses `--network bridge -p 3493:3493`.
- The Prometheus exporter (`scripts/nut-monitoring/nut-textfile-exporter.sh`) now queries
  `${UPS_HOST:-192.168.89.2}` instead of `localhost`, which works in both modes.

## Tested (2026-12-21)

- Fake UPS, `test-dummy.sh`: 8/8 (baseline; a 2 s battery glitch cancels the timer and raises no FSD; a sustained
  outage delivers FSD to both slave stand-ins; no killpower).
- Production: cutover in about 4 s; the master, TrueNAS and the Spark all re-logged in by themselves; one
  deliberate container restart: all three recovered within about 12 s; rollback to TrueNAS's own NUT (HID 0.6) and
  a second cutover both worked, the Spark reconnecting each time.

- **Reboot of nazgul (15:20-15:23 PST, 2026-12-21):** `nut-ups` started by itself at boot and was serving
  within about 90 s of SSH returning; TrueNAS and the Spark re-established on their own; all 14 baseline
  containers, Prometheus (0 targets down) and the cluster were back. It exposed two defects, both fixed after:
  1. `StartLimitIntervalSec=0` was in `[Service]` (systemd ignores it there); it belongs in `[Unit]`.
  2. **A boot-time failure that self-heals (OPEN, cause unknown):** the first `nut-ups` start after every boot fails
     (`upsd: Can't open /etc/nut/ups.conf: Operation not supported`) and the unit's retry works about 15-20 s later
     (seen on three reboots). It is **not** the config file: on the failing boot the pool was mounted once (stable
     mount ID) and both root and the `nut` user could open the file on the host at all times, while inside the
     container root could but the `nut` user could not even *execute* `head` from the image rootfs (`setpriv: failed to
     execute head: Operation not supported`). Other Pelagos containers fail the same way at every boot
     (`spawn 'openbao-satellite' failed ... Not supported (os error 95)`, same for `mktxp`), always before `containerd`
     starts; the first successful start in each boot comes right after it. Tried and discarded: waiting until the
     config is readable as `nut` (passes, then fails anyway) and copying the config to tmpfs (rejected as a workaround
     that does not address the cause). Current state: plain bind mount of `/mnt/primary_storage/nut-ups/etc`, a
     "root can read it" wait, and `diag()` output in `entrypoint.sh` (the container's own view of `/etc/nut` and
     whether root and `nut` can open `ups.conf`, at start and when `upsd` exits). To find the cause use
     `boot-probe/` (needs a planned nazgul reboot; see its README).
  Side effect to remember: **the OpenBao satellite comes back sealed after any nazgul reboot**; run
  `scripts/openbao-satellite-unseal.sh`.

## NOT tested

- A real power event / real FSD on the production UPS (only the fake-UPS equivalent was run).
- A boot without the failed first start: the cause above is still unknown, so every boot has one failed start.
- The UPS re-enumerating (wrapper logic only).

## Operating

- Status: `./nut-ups-ctl.sh status`. Container output: `journalctl -u nut-ups` (not `pelagos logs`; it runs attached).
- Rollback: `./nut-ups-ctl.sh rollback` (container off, TrueNAS back to MASTER with its own driver, a few seconds).
- While in `SLAVE` mode TrueNAS's `nut-driver@cyberpower` unit looped with "ups.conf does not exist" every 15 s (about 5700 syslog lines a day,
  harmless but a smear in the logs once nazgul's syslog was kept). **Masked on 2026-12-26** (`systemctl mask --now nut-driver@cyberpower
  nut-driver-enumerator`): the unit never touched the UPS, and `cutover` now masks it, `rollback` unmasks it first (the rollback needs it).
  The unmask path has not been run live; if a rollback ever starts TrueNAS's driver, `systemctl unmask nut-driver@cyberpower nut-driver-enumerator` and `systemctl daemon-reload`.
  A TrueNAS update may remove the mask: if the loop is back, mask again.
- Upgrading NUT: change the base image / package versions, rebuild, `systemctl restart nut-ups`.
