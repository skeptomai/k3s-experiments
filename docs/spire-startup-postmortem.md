# SPIRE Startup Post-Mortem (2026-07-19)

After nightly cluster shutdown (21:00) and restart (05:00), all SPIRE agents were in
CrashLoopBackOff at ~13:25 UTC when the cluster was uncordoned. Two separate problems.

## Problem 1: stale trust bundle in ConfigMap

### Symptom

All agents crashed within 30 seconds with:

```
level=error msg="Agent crashed" error="create attestation client: failed to dial
dns:///spire-server:8081: context deadline exceeded: connection error: desc =
\"transport: authentication handshake failed: x509svid: could not verify leaf
certificate: x509: certificate signed by unknown authority\""
```

### Root cause

The SPIRE server's `k8sbundle` Notifier plugin is responsible for keeping the
`spire-bundle` ConfigMap in sync with the server's active trust bundle. When the server
pod restarts, the Notifier pushes the current bundle to the ConfigMap on startup — but
only if the Kubernetes API is reachable at that moment.

At 05:00, nodes are powered on and k3s starts automatically. The SPIRE server StatefulSet
(which has a PVC for its SQLite data) comes up on ipc4 and the Notifier fires. However,
at that moment the cluster API server may not yet be fully accepting requests — the
Notifier call fails silently, and the stale bundle stays in the ConfigMap.

The server's CA had rotated since the bundle was last successfully pushed (the ConfigMap
had a CA from 2026-07-17 13:00–2026-07-18 13:01, expired). Agents loaded this stale
bundle and then failed the TLS handshake because the server's current leaf cert was
signed by a newer CA not in the bundle.

### Fix

Pull the current bundle from the server and patch the ConfigMap manually:

```
kubectl exec -n spire spire-server-0 -c spire-server -- \
  /opt/spire/bin/spire-server bundle show > /tmp/spire-bundle.pem
kubectl create configmap -n spire spire-bundle \
  --from-file=bundle.crt=/tmp/spire-bundle.pem -o yaml --dry-run=client \
  | kubectl apply -f -
kubectl delete pods -n spire -l app=spire-agent
```

### Mitigation needed

The morning startup script (`scripts/cluster-scheduler/morning-on.sh`) now uncordons
nodes only after all 6 are Ready, which delays pod scheduling until the API server is
stable. This gives the k8sbundle Notifier a better chance of succeeding on server
startup. However, the server starts before pods are scheduled to run, so a race remains
if the server pod comes up before the API server is accepting writes.

A more robust fix would add a startup probe or init step that verifies the ConfigMap
contains a non-expired certificate before the server pod is considered ready. This is
tracked as a GitHub issue.

## Problem 2: ipc9 slow TPM attestation (~76 seconds)

### Symptom

After the bundle was fixed and agents restarted, five agents attested in 11–34 seconds.
The ipc9 agent consistently took ~76 seconds, appearing stuck between log lines:

```
level=info msg="SVID is not found. Starting node attestation"
... 76 seconds of silence ...
level=info msg="Node attestation was successful"
```

### TPM hardware map (corrected)

The cluster has two different TPM vendors across the six nodes:

| Node | Manufacturer | Chip | Type | Attestation time |
|------|-------------|------|------|-----------------|
| ipc4 | `0x4E544300` NTC | Nuvoton NPCT75x | Discrete | ~23s |
| ipc5 | `0x4E544300` NTC | Nuvoton NPCT75x | Discrete | ~23s |
| ipc6 | `0x4E544300` NTC | Nuvoton NPCT75x | Discrete | ~23s |
| ipc7 | `0x4E544300` NTC | Nuvoton NPCT75x | Discrete | ~23s |
| ipc8 | `0x49465800` IFX | Infineon SLB9672 | Discrete | ~34s |
| ipc9 | `0x49465800` IFX | Infineon SLB9672 | Discrete | ~76s |

Both NPCT75x and SLB9672 are discrete TPM chips (separate silicon from the CPU) — an
earlier version of this table mislabeled the Nuvoton nodes as "Firmware (fTPM)", which
was incorrect; NPCT75x is not a firmware/PTT-style TPM.

The HP Elite Mini 800 G9 (ipc4-6) ships with either Infineon SLB9672 or Nuvoton
NPCT760HABYX depending on production lot. ipc7-9 are the Intel Core i5-12500 (non-T)
machines; ipc7 received a Nuvoton chip, ipc8 and ipc9 received Infineon.

### Root cause: TPM2_CreatePrimary takes 24 seconds on ipc9's chip

Traced with bpftrace on ipc9 during a SPIRE agent pod restart. The trace watched
`write()`/`read()` syscalls on `/dev/tpmrm0` from the `spire-agent` process and timed
each one.

The entire 76-second delay comes from three `write()` calls, each 99 bytes, each
blocking inside the kernel `write()` syscall for ~24.2 seconds:

```
write(99 bytes) -> TPM command sent
write done in 24171 ms
read() returned 490 bytes in 0 ms

write(99 bytes) -> TPM command sent
write done in 24250 ms
read() returned 490 bytes in 0 ms

write(99 bytes) -> TPM command sent
write done in 24266 ms
read() returned 490 bytes in 0 ms
```

A 99-byte command returning a 490-byte response is `TPM2_CreatePrimary` generating an
RSA 2048-bit Storage Root Key (SRK). SPIRE's tpm_devid plugin calls `CreatePrimary`
three times per attestation (to load the DevID key, create the attestation key, and
load the attestation key into separate transient SRK contexts).

3 × 24.2s = 72.6 seconds. The remaining ~3.4 seconds are all other TPM operations
(key loads, flushes, the ActivateCredential challenge) which complete in milliseconds.

The blocking happens inside the kernel `write()` — the TPM hardware on ipc9 takes
24 seconds to generate/return an RSA 2048-bit SRK. This is hardware behavior, not a
software timeout or retry loop.

### Why ipc8 is faster despite same model and firmware

ipc8 also has an Infineon SLB9672 with the same firmware version (`0xF0016`) and
attests in ~34s, implying its `CreatePrimary` takes ~10s per call rather than ~24s.
Both are the same chip model. The difference is likely one of:

- Different silicon production lots with different RSA key generation performance
- ipc9's chip is in a partially degraded state (NV storage wear, etc.)
- Some prior provisioning put ipc9's TPM in a state that makes RSA operations slower
  (ipc9 has an extra persistent handle at `0x81000002` — an RSA signing key with an
  authorization policy — that ipc8 does not have)

The extra handle `0x81000002` on ipc9 is worth investigating: it has
`fixedtpm|fixedparent|restricted|sign` attributes and an authorization policy, and was
not placed there by `provision-tpm-devid.sh`. Its origin is unknown.

### Current status

The liveness probe (`initialDelaySeconds: 15, periodSeconds: 60, failureThreshold: 3`)
allows up to ~135 seconds before killing the container. At 76 seconds, ipc9 attests
comfortably within this window and runs stably afterwards.

### Eviction test results (2026-07-19)

The persistent handle `0x81000002` was evicted from ipc9 and CreatePrimary timed
5 consecutive times:

| Run | Time |
|-----|------|
| 1 (immediately after eviction) | 51.7s |
| 2 | 10.6s |
| 3 | 9.1s |
| 4 | 8.5s |
| 5 | 8.5s |

Before eviction: 24s consistently. After eviction: ~9s in steady state. The first
call after eviction was slower still (51s), consistent with the chip completing
internal cleanup of the evicted key's state before settling.

The handle was an RSA 2048-bit `restricted|sign` key with an authorization policy —
the attribute pattern of an Attestation Identity Key (AIK) provisioned by external
software (Windows Hello, HP BIOS attestation, or similar). Its presence appears to
have created background crypto coprocessor contention that competed with CreatePrimary.
We do not have a datasheet explanation for the exact mechanism; the improvement is
empirical.

**The handle has been permanently evicted.** `scripts/provision-tpm-devid.sh` does
not create anything at this address, so it will not return on reinstall.

**Correction (2026-07-19, controlled trials):** The 9s per-call times observed
immediately after eviction did not persist. Subsequent controlled trials (see below)
show ipc9's CreatePrimary still takes ~24s per call. The eviction test data showing
9s was transient — likely the chip was still in a warm state from the just-completed
eviction operation. The eviction did not fix the underlying slowness.

### Controlled trial results (2026-07-19)

An 8-trial controlled experiment was run to measure the impact of the SRK-reuse patch
(see `docs/drafts/spire-tpmdevid-persist-srk.md` and `experiments/28-spire-tpmdevid-patch/`).

**Controls:** ipc9 isolated via nodeAffinity (production DaemonSet excluded), taint to
prevent other scheduling, TPM handles verified before and after every trial, 60s cooldown
between trials.

**Interleaved timing results (trials 1–6):**

| Trial | Variant | Duration |
|---|---|---|
| 1 | unpatched | 77s |
| 2 | patched | 28s |
| 3 | unpatched | 153s |
| 4 | patched | 28s |
| 5 | unpatched | 77s |
| 6 | patched | 28s |

**bpftrace call-count confirmation (trials 7–8):**

| Trial | Variant | write(99 bytes) calls | Duration each |
|---|---|---|---|
| 7 | unpatched | 3 | 24,294ms / 24,353ms / 24,400ms |
| 8 | patched | 1 | 24,300ms |

The unpatched per-call time (~24s) is unchanged from the original trace. The eviction
did not affect it. The patch reduces calls from 3 to 1, giving a consistent 28s
attestation time. The 153s outlier in trial 3 shows per-call time is variable on this
chip; that variance compounds with 3 calls but is absorbed by a single call.

### Remaining investigation

1. Run the same bpftrace on ipc8 to confirm its CreatePrimary time is ~10s and
   understand the 34s vs 27s gap between the two Infineon nodes.
2. ~~Patch SPIRE's `tpm_devid` plugin~~ — **DONE.** Patch reduces CreatePrimary from
   3 calls to 1 for RSA DevIDs. Proven correct and effective. Draft upstream issue +
   patch in `docs/drafts/spire-tpmdevid-persist-srk.md`. Not yet filed.

## Problem 3: stale trust bundle recurs under the new signer-http bootstrap (2026-12-16)

Same symptom as Problem 1 (`x509: certificate signed by unknown authority` dialing
`spire-server:8081`), four months after the ConfigMap/`k8sbundle` Notifier bootstrap
path was replaced with the TPM-signed `verify-bundle` initContainer + `signer-http`
service (`manifests/spire/agent-bundle-verifier.yaml`,
`manifests/spire/server-bundle-signing.yaml`) -- proving the new mechanism inherited
the same failure category rather than eliminating it, just via a different trigger.

### Symptom

`spire-agent-56fk4` on ipc9 sat in `CrashLoopBackOff` for 8 days (2338+ restarts, pod
age 19 days) before being noticed, surfaced only indirectly as a user-reported
"SVIDs expiring" symptom alongside an unrelated authentik crash loop. Confirmed live
(2026-12-16): signature verification against the server's TPM public key succeeded on
every restart and the bundle it wrote was byte-for-byte current -- the bootstrap
mechanism itself was not broken. The failure was pod-specific: this one Pod had never
been recreated since 2026-11-27, so its `verify-bundle` initContainer -- which only
runs once per Pod lifecycle, not on every container restart -- had not fetched a new
bundle in 19 days.

### Root cause chain (reconstructed from Loki, 30-day retention)

1. **2026-11-27 13:04 UTC** -- pod created, attested successfully, ran healthy for
   11 days.
2. **2026-12-08 ~14:40-15:00 UTC** -- a brief SPIRE-server-side disruption (correlates
   with `spire-server-0` and `spire-agent-tmrdm` both showing an 8-day pod age as of
   2026-12-16, i.e. recreated that same day). Multiple agents logged
   `dial dns:///spire-server:8081: timed out` in this window, including
   `spire-agent-pvr45` (ipc5) -- confirming this part was shared, not ipc9-specific.
   Every other agent recovered within ~3 minutes once connectivity returned, via
   normal SVID renewal over its already-established mTLS session (which does not touch
   the bootstrap bundle at all).
3. **ipc9 did not recover** -- its dial failures continued for 2+ more hours past when
   `pvr45` had already recovered. `journalctl -u k3s-agent.service` on ipc9 shows
   `"NodeIPs changed for the node"` firing roughly every 1-2 minutes through that whole
   window (confirmed still recurring live today, unrelated to this incident -- see the
   ipc9 node-IP-flap investigation, root-caused to Kata/KubeVirt VM-backed workloads on
   that node, *not* a NIC or address-lease fault). Each flap forces a kube-proxy
   nftables full rebuild; sustained back-to-back for hours, this is a plausible
   explanation for ipc9 specifically losing connectivity to `spire-server` for far
   longer than the shared blip that briefly hit everyone else.
4. At **14:54:51** ipc9's agent logged `"current SVID has already expired and reattest
   agent failed"` -- its SVID had just expired at the exact moment connectivity was
   down, forcing it onto the full node-reattestation path, which depends on the
   bootstrap bundle (11 days old at that point, since it was never refreshed after step
   1). The other agents' SVIDs apparently hadn't expired yet at the moment the shared
   blip hit, so they never needed this path at all.
5. Over the following ~2 days of continuous crash-loop retries (none of which re-run
   `verify-bundle` -- same Pod, same initContainer, already "Completed"), the server's
   normal CA rotation (~12h cycle, pruned ~24-48h after activation) aged every root CA
   out of that 11-day-old bundle. The error mode flipped from `timed out` to
   `certificate signed by unknown authority` around 2026-12-08 16:00 and has been
   permanently stuck there since -- 8 more days, until manually recovered.

### Fix

Same as Problem 1's immediate mitigation, different mechanism underneath:

```
kubectl -n spire delete pod spire-agent-56fk4
```

This forces the DaemonSet to recreate the Pod, which re-runs `verify-bundle` against a
fresh bundle from `signer-http`. Confirmed working 2026-12-16: new pod attested
successfully within ~2 minutes.

### Mitigation needed

The architectural gap from Problem 1 is still unresolved, just relocated: whatever
bootstraps trust at Pod creation (ConfigMap push then, initContainer fetch now) only
ever happens once per Pod lifecycle, but an agent that loses its SVID can end up
needing that bootstrap trust again arbitrarily long after creation. Nothing currently
distinguishes "agent crash-looping for a transient reason that will self-resolve" from
"agent permanently wedged on a stale bootstrap bundle and will never recover without
intervention." Options, not yet implemented:

- Make `verify-bundle` a regular (non-init) sidecar or a `postStart`/periodic refresh
  so the bundle doesn't go stale past the server's own CA rotation+prune window, or
- Add a liveness probe (or external alert) specifically for "agent has been in
  `CrashLoopBackOff` for longer than one CA rotation+prune cycle" distinct from a
  generic crash-loop alert, since by definition this failure mode cannot self-heal.
- See `alerting-improvements.md` Gap 7 -- the generic restart-rate alert that should
  have surfaced this fired correctly and continuously for 8 days, but as a
  low-priority warning with a blank node label, which is almost certainly why it went
  unnoticed until a user reported symptoms independently.
