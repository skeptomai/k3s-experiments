# OpenBao: instances, credentials, recovery, rebuild

Written 2026-11-28 after the in-cluster instance was replaced (k3s-experiments#30). Cause: the original init output (root token and recovery
keys) from the 2026-08-05 migration (#13) was never saved, so the instance ran but could not be administered. Never again: the init output goes
to two places the moment it is printed (below).

## The three things called "OpenBao"

| Instance | Role | Where | Credentials |
|---|---|---|---|
| in-cluster | PKI backend for cert-manager (`vault-pki-issuer`); Arcology root-material backup (`arcology/` mount) | namespace `openbao`, `openbao-0/1/2` (Raft, ipc4-6), `manifests/openbao/` | init output + admin token on nazgul (below) |
| nazgul satellite | Transit auto-unseal for the in-cluster one, nothing else | Pelagos container on nazgul, `192.168.89.2:8200` | Shamir init output (5 unseal keys, 3 needed, plus root token) lives **only in 1Password** (`OpenBao satellite init`); `/mnt/primary_storage/openbao-satellite/k3s-cluster-autounseal-token.txt` holds the Transit token |
| experiment 34 demo | throwaway dev mode | `openbao-demo` | fixed token `demo-root-token`; irrelevant |

## Where the in-cluster credentials live

- `/mnt/primary_storage/openbao-cluster/openbao-init.txt` on nazgul (root, 0600): 5 recovery keys (3 needed) and the initial root token.
- `/mnt/primary_storage/openbao-cluster/admin-token` on nazgul (root, 0600): **periodic** token (period 768 h) with policy `admin`, renewed daily by the job below.
  For daily admin work; keep the root token for break-glass. Do not mint admin tokens with a plain `-ttl`: a non-periodic token hits the 768 h system maximum
  from its creation however often it is renewed (the first admin token, made that way on 2026-11-28, was replaced on 2026-11-29). A periodic one needs
  `bao token create -policy=admin -period=768h -orphan` with the root token.
- `/mnt/primary_storage/openbao-cluster/token-accessors` and `ca.crt` on nazgul: the token-maintenance job's inputs (accessors of the tokens it renews, the CA for verified TLS).
- **Token renewal and expiry alerting (2026-11-29):** `scripts/openbao-token-maint/` installs `openbao-token-maint.service` and `.timer` on nazgul (`install.sh`). Daily at 06:30 it renews the admin
  token (`renew-self`) and the Arcology token (`renew-accessor`, using the admin token), waits, reads each expiry back, and writes `openbao_token_*` metrics to the node_exporter textfile collector;
  the rules are in home-monitoring `rules/openbao-tokens.yml` (expiring under 14 d and 3 d, renewal stale over 36 h, renew failed, not periodic, metrics missing). OpenBao caps every token's effective TTL
  at the system maximum (768 h = 32 days) even when its period is longer, so **the Arcology token (period 1 year) also lapses in about a month without this job**. Two behaviours worth knowing: a lookup
  straight after a renewal is sometimes stale for a few seconds (the job waits and retries, and treats a TTL still below the renewal's lease as a failure); renewals through the NodePort land on any pod.
- Second copy of the init output: 1Password, Private vault, Secure Note `OpenBao in-cluster init` (saved and verified 2026-11-28: 5 recovery key lines + root token). Keep the two in step.
- The satellite init output (5 Shamir unseal keys + root token): 1Password, Private vault, Secure Note `OpenBao satellite init` (5 unseal key lines + root token re-verified 2026-12-21, and proven by a real seal/unseal cycle). This is now the **only** copy: the plaintext `/mnt/primary_storage/openbao-satellite/openbao-init.txt` on nazgul was deleted 2026-12-21 so that root on nazgul no longer holds a full unseal quorum. nazgul is ZFS (copy-on-write), so the freed blocks are not securely erased; no snapshot, replication or sync task covered the file. If that residue matters, rotate the keys (`bao operator rotate-keys`, needs 3 current keys) and update the note. The unseal keys are perpetual (not one-use) until rotated.
- `~/.config/arcology/openbao-token` on omen and Secret `arcology-openbao` (keys `token`, `ca.crt`) in `arcology-system`: Arcology's scoped token
  (policy `arcology-root-material`: create/read/update under `arcology/` only).
- cert-manager needs no stored credential: it logs in with Kubernetes auth (role `cert-manager`).
- The unseal Transit token is Secret `openbao-autounseal-token` in namespace `openbao` (the satellite's token, not an admin credential).

Read a credential without printing it, for example: `export BAO_TOKEN=$(ssh root@nazgul.taildd208.ts.net cat /mnt/primary_storage/openbao-cluster/admin-token)`.
Note the pods themselves carry the Transit token as `BAO_TOKEN`: when exec-ing into a pod, pass your own with `env BAO_TOKEN=... bao ...`.

## Recovery

The in-cluster instance auto-unseals through the satellite, so a restart needs nothing from you as long as nazgul's satellite is up and unsealed
(the satellite itself needs 3 of its 5 Shamir keys after a restart, e.g. every nazgul reboot).
If the in-cluster pods are in CrashLoopBackOff with `Error configuring seal "transit" ... Vault is sealed`, the satellite is sealed: from omen run
`scripts/openbao-satellite-unseal.sh` (pulls the keys from 1Password with one `op` prompt and sends 3 over SSH stdin to nazgul; keys never touch nazgul's disk).
The pods then recover on their own after their next back-off retry (a few minutes). `--check` verifies the 1Password note without unsealing.

Root token lost but an admin-capable token survives: `scripts/openbao-verify-recovery.sh` is the procedure (generate-root with 3 recovery keys; the
script revokes the throwaway token, drop that line to keep one). Proven on the live instance 2026-11-28: PASS.

**No valid token at all (recovery keys only) needs a config change first.** Tested 2026-11-28 on the live instance and on a scratch instance of the same image:
- Live, default config: `PUT /v1/sys/generate-root-token/attempt` with no token answers 403, and the legacy unauthenticated `PUT /v1/sys/generate-root/attempt`
  answers 405 (disabled). So recovery keys alone cannot start a generation. OpenBao 2.6 made the new endpoint authenticated and turned the legacy one off by default.
- Scratch instance (OpenBao 2.6.1, Shamir seal, listener `disable_unauthed_generate_root_endpoints = false`): the legacy endpoint started a generation with no token,
  one unseal share completed it, and the decoded token was `root`. The option is a **listener** field (as top-level it is ignored with a "unknown or unsupported field" warning).
- Two traps: `bao operator generate-root -decode` calls the authenticated status endpoint and 403s without a token, so decode by hand (the token is the base64-decoded
  `encoded_token` XORed byte-wise with the OTP string); and the pods carry the Transit token as `BAO_TOKEN`, so blank it for these calls (`env BAO_TOKEN= bao ...`).
- Also tested on a scratch instance with the **same Transit seal as the live cluster** (satellite, key `k3s-cluster-unseal`, the existing unseal token; `scripts/openbao-autounseal-drill.sh`, 10 of 10 PASS on 2026-11-28/29): init issues 5 recovery keys and the instance auto-unseals; after its process is killed it comes back unsealed with its data and no human step; 3 of 5 recovery keys mint a root token with no prior token; 1 key alone does not. The same sequence has since been run on the live pods (see below).

Break-glass procedure when every token is gone. **Run on the live instance on 2026-11-29**: option enabled and the pods rolled one at a time (each auto-unsealed), `generate-root` started with no token,
3 of the 5 real recovery keys completed it, the minted token was `root` and was revoked at once, the original root and admin tokens were unaffected, then the option was removed and the pods rolled again
(unauthenticated endpoints back to 403 and 405). The window with the option on was a few minutes. Also proven on scratch instances:
1. Suspend Flux for `openbao` (`kubectl -n flux-system patch kustomization openbao --type merge -p '{"spec":{"suspend":true}}'`).
2. In ConfigMap `openbao-config` add `disable_unauthed_generate_root_endpoints = false` inside `listener "tcp" { ... }`, then `kubectl -n openbao rollout restart sts/openbao` (auto-unseal brings the pods back).
3. `kubectl -n openbao exec openbao-0 -- env BAO_TOKEN= bao write -force -format=json sys/generate-root/attempt` returns a `nonce` and an `otp`.
4. For 3 recovery keys: `kubectl -n openbao exec -i openbao-0 -- env BAO_TOKEN= bao write -format=json sys/generate-root/update key=<recovery key> nonce=<nonce>`; the third answer carries `encoded_token`.
5. Decode: `python3 -c 'import base64,sys; e,o=sys.argv[1:]; print("".join(chr(x^y) for x,y in zip(base64.b64decode(e+"="*(-len(e)%4)),o.encode())))' <encoded_token> <otp>`.
6. Use the root token to mint a new admin token, revoke the root token, and **undo step 2** (remove the option, restart, resume Flux): with it on, anyone on the network can cancel or hijack a generation.

Old data from before the replacement is kept, unused, at `/var/lib/openbao-data-old-20261128` on ipc4, ipc5 and ipc6 (about 16 MB each). It holds the
previous Raft state (including the old PKI intermediate key). Delete it once nobody could want it: `sudo rm -rf` on each node.

## Rebuild from scratch (also the procedure used on 2026-11-28)

Prerequisites: Flux bootstrapped, `cert-manager` and `internal-ca` Ready, the nazgul satellite up and unsealed, Secret `openbao-autounseal-token`
present in namespace `openbao`.

1. Suspend Flux Kustomizations `vault-pki` and `openbao` (`kubectl -n flux-system patch kustomization X --type merge -p '{"spec":{"suspend":true}}'`).
2. Replacing an existing instance only: scale `sts/openbao` to 0; delete PVCs `data-openbao-0/1/2`; on ipc4-6 move `/var/lib/openbao-data/*` aside (not delete);
   clear `claimRef` on PVs `openbao-data-ipc4/5/6`; delete CertificateRequest `openbao-pki-intermediate` in `cert-manager`.
3. Resume `openbao`. The pods start uninitialised and Transit-unsealed (`bao status`: `Initialized false`).
4. Initialise, piping the output straight to nazgul so it is never displayed:
   `kubectl -n openbao exec openbao-0 -- bao operator init -recovery-shares=5 -recovery-threshold=3 | ssh root@nazgul.taildd208.ts.net 'umask 077; mkdir -p /mnt/primary_storage/openbao-cluster; cat > /mnt/primary_storage/openbao-cluster/openbao-init.txt'`
   Then store the same output in 1Password. `openbao-1` and `-2` join through `retry_join` and auto-unseal; confirm 3 voters with `bao operator raft list-peers`.
5. PKI: `BAO_TOKEN=<root> scripts/setup-openbao-pki.sh` (new intermediate signed by `internal-ca-issuer`, role `home-lab`, Kubernetes auth role `cert-manager`).
6. Resume `vault-pki`; `vault-pki-issuer` goes Ready. Delete the TLS Secrets of certificates it issued (`https-demo/hello-tls`, `ipvs-demo/ipvs-demo-tls`) so
   cert-manager re-issues them from the new intermediate.
7. Create the admin policy and token (policy `admin`: `path "*"` with create, read, update, delete, list, sudo; `bao token create -policy=admin -period=768h -orphan`), store at
   `/mnt/primary_storage/openbao-cluster/admin-token`, record its accessor in `token-accessors`, and install the renewal job (`scripts/openbao-token-maint/install.sh`).
8. Arcology: `hack/openbao/setup.sh` in the arcology repo (pass the admin token), create Secret `arcology-openbao` with `token` and `ca.crt`
   (`kubectl -n openbao get secret openbao-tls -o jsonpath='{.data.ca\.crt}' | base64 -d`), `make deploy-lab OVERLAY=config/lab-openbao IMG=<built image>`.
9. `scripts/openbao-verify-recovery.sh` must print PASS twice.

A rebuild of the whole cluster from Git brings OpenBao back through Flux (`clusters/ipc/openbao.yaml`, `vault-pki.yaml`) up to step 3; steps 4 to 9 are manual
and need the nazgul satellite. The init output of the previous instance is useless for a fresh Raft store: a new init always produces new keys.
