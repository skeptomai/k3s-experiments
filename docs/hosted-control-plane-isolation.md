---
title: "Replacing Kamaji's Hosted Control Planes"
subtitle: "Kata Containers vs KubeVirt: decision analysis"
date: "2026-11-22; revised 2026-12-02 with measurements; corrected 2026-12-09 (draft for review)"
toc: true
toc-depth: 1
toc-title: "Contents"
numbersections: true
header-includes:
  - |
    ```{=latex}
    \usepackage{tocloft}
    \usepackage{etoolbox}
    \renewcommand{\cftsecfont}{\small}
    \renewcommand{\cftsecpagefont}{\small}
    \renewcommand{\cftsubsecfont}{\footnotesize}
    \renewcommand{\cftsubsecpagefont}{\footnotesize}
    \setlength{\cftbeforesecskip}{2pt}
    \setlength{\cftbeforesubsecskip}{0pt}
    \setlength{\cftbeforetoctitleskip}{0pt}
    \setlength{\cftaftertoctitleskip}{6pt}
    \renewcommand{\cfttoctitlefont}{\Large\bfseries}
    \AtBeginEnvironment{longtable}{\small}
    ```
---

# Purpose and scope {#sec-purpose}

## Goal

Kamaji's hosted control planes will be replaced by a homegrown implementation. That
decision is made elsewhere and is not revisited here. The open decision is **what hosts the
replacement's control planes**. Two technologies are available to the project, and the
replacement will use one of them:

- **Kata Containers**: each control plane pod runs inside its own microVM, selected with a
  Kubernetes `RuntimeClass`.
- **KubeVirt**: each control plane runs inside its own full VM, managed as a Kubernetes
  `VirtualMachine` object.

This paper scores the two against four criteria (weight, complexity, reliability and
resilience in operations, and incident debugging and mitigation) and lays out the data
behind the scores so that any reader can check it. **It takes no side.**

A third option, **plain pods** (a control plane in an ordinary pod, no VM), was built and measured alongside the other two as a
reference baseline. It is not scored; it shows what each VM layer costs and is the right choice when a separate kernel per control plane is
not required (see the [decision guide](#sec-decision)).

## Summary of findings

*Revised 2026-12-02. The first version of this paper was almost entirely inference. Since then both designs were built as backends of a
prototype controller and measured on a six-node cluster, so the quantities behind the scorecard (footprint, density, recovery, code size) are now [M]; the structural reasoning is still [S] and [I].*

- **Under equal weights Kata scores 42 and KubeVirt 35.** Kata leads because it is lighter and simpler to build. That lead is thinner than
  first scored (42 to 34), and it depends on one assumption: that the target runtime hosts shim v2, which containerd does.
- **One score moved on measurement** (below; KubeVirt D2, 2 to 3). Kata's C1 went to 2 on the default configuration and returned to 3 once the Kata design was reviewed and configured (2026-12-03). Re-examined on 2026-12-09 for the Pelagos 0.65.120 guard, it stays 3. Ten others did not move; six of those now rest on measurements rather than inference.
- **KubeVirt overtakes Kata only if runtime coupling counts more than 4.5 times a typical criterion** (it was 5 times in the first version). See
  [sensitivity](#sec-sensitivity).
- **Kata has a failure mode the first version missed, and it is closable.** Its guest memory lives in a node tmpfs (`/dev/shm`); at the default
  size a node holds 25 control planes and, past that, the already-running ones fail too. With the tmpfs sized (70% of RAM), the VM's memory
  declared as `RuntimeClass` overhead and a per-node slot cap below the tmpfs capacity, 32 ran clean and the 33rd was refused by the scheduler; with
  the cap set too high the same failure returned at 38 ([M], one node, idle). The [decision guide](#sec-decision) lists the prerequisites.
  *Update 2026-12-09:* Pelagos 0.65.120 added an admission guard that refuses a Kata sandbox when the node's free `/dev/shm` is below the pod's
  memory limit (or 640 MiB) plus 256 MiB. At the default size a node then admitted 23 control planes and refused the 24th, with no collapse and the
  running ones unaffected ([M], one node, idle, 2026-12-05). The collapse described here is therefore the behaviour of Pelagos before 0.65.120. The
  shared tmpfs, its sizing and the cold-start failure (pelagos#659) remain. Re-scored on 2026-12-09: Kata's C1 stays 3 (see the [scorecard](#sec-scorecard)); no other score moves.
- **Measured footprint, one control plane:** Kata 609 MiB and 16 s to Ready; KubeVirt 854 MiB and 45 s; plain pod 265 MiB and 10 s. CPU
  under load is about the same for the two VM designs.

| Question | Kata | KubeVirt | What moved |
|---|:-:|:-:|---|
| C1, failure blast radius | 3 (was 3, **2** on the default configuration) | 4 | Default Kata on Pelagos before 0.65.120: past about 25 per node running control planes fail too (7 of 7 sweeps). From 0.65.120 the runtime refuses instead (23 Ready, 24th refused), so 3 on both the default and the configured setup. Configured Kata with a slot cap: refused at the cap, no collapse; cap set too high: collapse returns |
| D2, silent-failure risk | 4 | 2 to **3** | A silently stopped component was detected through readiness; only the API server is probed |

## A known weakness of this comparison {#sec-weakness}

*Added 2026-12-03. Updated the same day: the Kata design review and test are done (below); the KubeVirt review is not.*

**The two backends that produced the measurements were built before anyone reviewed how each runtime works, and the tests were built around
those designs.** Each design should have been examined first (how the runtime allocates guest memory, what it does at capacity, what admission
control and accounting the controller needs), and the tests designed from that. They were not. The measurements are real, but they describe
the designs as built, not the best that either technology can do.

What the record shows for Kata:

- The prototype's Kata backend is a thin layer over the plain-pod backend: one `RuntimeClass`, a memory limit of 4 times the request, and the
  node install script's defaults. The design and plan documents never mention `shared_fs`, `file_mem_backend`, huge pages or
  `RuntimeClass.overhead`. The memory backing was first looked at after the density sweeps had failed.
- Kata's runtime starts each microVM with its guest RAM as a file in the host's `/dev/shm` (`memory-backend-file`, `share=on`; observed on a
  live QEMU process), a consequence of the default `shared_fs = "virtio-fs"`. The runtime-rs configuration has no setting for where that file
  lives. That part is Kata's design [M]; what the controller does about it is ours.
- The "25 control planes per node, then a node-wide collapse" result is therefore the behaviour of **Kata with default settings and no admission
  cap**. It is not a limit of Kata. Raising the tmpfs cap moved it to 36. Pelagos 0.65.120 later added a guard that refuses at the default size (see the
  update in the summary).

What this does to the paper:

- **C1 for Kata was provisional, and is now re-scored.** The design review (Arcology `docs/kata-design-review.md`) was done and option A tested
  (`docs/results/kata-option-a.md`): with a sized tmpfs, declared overhead and a slot cap, 32 control planes ran clean and the 33rd was refused;
  with 48 slots (above what the tmpfs holds) 36 fit and at 38 running control planes were lost. So the failure is closable by configuration, and
  C1 returns to 3. It is not a 4: the cap's correctness depends on the touched memory per microVM staying near 600 MB, the tmpfs is shared by
  everything on the node, and the cold-start failure (pelagos#659) is separate. **Re-examined on 2026-12-09 for the Pelagos 0.65.120 guard: still 3.** The
  guard turns the default-size collapse into a clean refusal, so the 2 for the default configuration no longer applies to that runtime version. It does
  not earn a 4, because the guard checks free space when a sandbox is created (guests that touch more memory later are not covered, and it was
  tested on one node with idle control planes), the tmpfs is still shared by everything on the node, and pelagos#659 is still open. A 4 would need the
  guard shown to hold under heavy guest load and #659 closed.
- **The comparison is still uneven.** KubeVirt's 12 per node is the scheduler's limit under the memory requests chosen, was never pushed past, and its
  backend had no more design review than Kata's. Neither side is shown at its best.
- **Tried for Kata:** a sized tmpfs, declared overhead and a slot cap (option A, above). **Documented, not run:** `shared_fs = none` with
  containerd's EROFS snapshotter (option B; needs containerd 2.2 or newer, which the Pelagos lab is not; by source reading Secrets and ConfigMaps
  still reach the guest). **Not tried:** huge pages, a different VMM (Cloud Hypervisor, Dragonball), the Go runtime's `file_mem_backend`.

The KubeVirt review is now written (Arcology `docs/kubevirt-design-review.md`) and nothing in it has been run. It found the same shape of gap: the backend
sizes the guest at 384 MiB plus 4 times the components' requests (1792 MiB) and sets no memory request, so KubeVirt requests the whole guest plus its own
overhead (2072 MiB) while a control plane uses 854 to 918 MiB. **The 12 per node is the scheduler's arithmetic under that sizing, not a hardware limit**
(16 GiB was free), and KubeVirt's documented options (a request below the guest size, `memoryOvercommit`, a smaller guest) were never considered. They
trade the scheduler refusal for node memory pressure, so they need a cap and a test past the limit, as Kata did.

Next step: test the main KubeVirt option (a request near measured use, a cap, a sweep past it), then re-score. Until then the Kata figures are for a
configured Kata and the KubeVirt figures are for an unreviewed KubeVirt, so **the 12 against 32 per node comparison is not yet fair**.

## Scope and stipulations

- **In scope:** choosing between Kata and KubeVirt as the VM layer for hosted control
  planes.
- **Out of scope:** why Kamaji is being replaced; other candidates (vcluster appears only as
  reference material in [Appendix B](#app-vcluster)); confidential computing, which is
  background only ([Appendix C](#app-coco)).
- **Target environment:** workloads use SPIFFE/SPIRE identity, and Konnectivity has been
  removed where possible (see [5.6](#sec-identity) and [5.7](#sec-connectivity)).
- **Management cluster runtime:** containerd with runc, which hosts shim v2. Both Kata and
  KubeVirt are already in use elsewhere in the organisation. This is stated by the
  requester, not measured here [S].
- **Workers are ordinary bare nodes** in every design. No design in this paper puts tenant
  workers in VMs. Only the control planes run in VMs.
- Terms such as *hosted control plane* and *node level* are defined in
  [Appendix A](#app-terms).

## How to read this paper

- **Decision-makers:** this section, then [Decision criteria](#sec-criteria),
  [Scorecard](#sec-scorecard), [Viability](#sec-viability) and
  [Decision guide](#sec-decision).
- **Readers new to one of the technologies:** [Background](#sec-background).
- **Readers who know both technologies:** skip to [the two designs](#sec-designs).
- **Readers checking the scores:** [Analysis](#sec-analysis).

## Evidence labels

Much of the analysis is still inference, so every claim of consequence carries a label:

- **[S]**: from a cited source or product documentation.
- **[M]**: measured or observed working on this cluster: the Secret-propagation tests
  (`experiments/35-kubevirt-secret-propagation/` and `experiments/36-kata-secret-propagation/`, a single run each), the SPIRE experiment
  (`experiments/34-spire-openbao-secrets/`), and the Arcology prototype's density, light-load, drill and pool measurements (Arcology repository,
  `docs/results/`; see [Appendix E](#app-sources)).
- **[I]**: inference from general knowledge. Not measured or tested here.
- **[?]**: unverified or open; listed in [Appendix D](#app-open).

**Paths in the Arcology repository** (`docs/...`, `hack/lab/results/...`), cited throughout for the prototype's design reviews, results and the scorecard
reasoning, are **internal and not published** with this paper. The paper states the figures and findings it relies on; the cited files are the
author's working records.

Every [M] is one cluster, one hardware class and (mostly) light load; none is a production figure. Anything unlabelled in the background and
design sections is [S] or [I] as the surrounding text says, and the [validation plan](#sec-spike) records what is still unmeasured.

# Decision criteria {#sec-criteria}

Four criteria families, each split into sub-criteria. Scores in the
[scorecard](#sec-scorecard) run from 1 to 5, where 5 is best for the operator running the
system.

| Family | Question it answers | Sub-criteria |
|----------|------------|--------------------|
| **A. Weight** (light vs heavy) | What does it cost to run, per control plane and as a platform? | A1 per-control-plane overhead; A2 platform footprint |
| **B. Complexity** (simple vs complex) | How much must we build, learn, and keep consistent? | B1 what our controller must build; B2 guest OS lifecycle; B3 coupling to the runtime |
| **C. Reliability and resilience** | How does it behave when parts fail, and when we change it? | C1 failure blast radius; C2 HA and self-healing; C3 upgrade and rollback safety |
| **D. Incident debugging and mitigation** | When it breaks at 3 a.m., how fast can we see why and fix it? | D1 visibility in standard tooling; D2 silent-failure risk; D3 diagnosing platform faults; D4 mitigation toolbox |

The criteria do not capture everything a team might care about. See
[what the scorecard does not cover](#sec-notcovered).

# Background {#sec-background}

This section gives only what the comparison needs. Reference detail is in the appendices
([the container stack](#app-stack) and [Kamaji's functions](#app-kamaji)). Readers who know
both technologies can skip to [the two designs](#sec-designs).

## The container stack, in brief {#sec-stack}

Both technologies are described in terms of one stack. The kubelet speaks CRI to a
high-level runtime (containerd or CRI-O). That runtime starts a small per-pod *shim* over the
shim v2 API, and the shim runs the low-level OCI runtime (runc), which creates the
container. [Appendix A](#app-stack) describes each layer.

The three cases in one diagram (a normal pod in green, a Kata pod in amber, a KubeVirt VM in
blue). They share kubelet and containerd, and each diverges at a fork: Kata at the shim,
KubeVirt only after the launcher container exists.

```mermaid
flowchart TB
  K["kubelet"] -->|CRI| C["containerd<br/>unchanged in all three"]
  C -->|"shim v2"| RS["runc shim<br/>normal pod and KubeVirt"]
  C -->|"shim v2"| KS["kata shim<br/>Kata pod"]
  RS --> R["runc"]
  R --> NC["container<br/>a normal pod ends here"]
  R --> LC["launcher container<br/>KubeVirt"]
  LC --> Q["libvirt + QEMU"] --> VM["microVM: guest OS"] --> VP["your processes"]
  KS --> KM["microVM: kata-agent"] --> KC["your containers"]
  classDef normal fill:#bbf7d0,stroke:#15803d,color:#000
  classDef kata fill:#fde68a,stroke:#b45309,color:#000
  classDef kubevirt fill:#bfdbfe,stroke:#1d4ed8,color:#000
  class NC normal
  class KS,KM,KC kata
  class LC,Q,VM,VP kubevirt
```

- **KubeVirt takes the standard path** down to the launcher container and diverges only
  after that container exists: the VM is created by a process *inside* a container.
- **Kata diverges earlier**, at the shim: the VM is created by the runtime itself, before
  any container exists.
- Both end up with a microVM below the pod, but created by different things at different
  layers. That is the structural difference behind "above the CRI" (KubeVirt) and "below
  the CRI" (Kata).
- KubeVirt's other components (`virt-handler` on each node, `virt-controller` and
  `virt-api` in the control plane) are not layers in this stack. They are
  Kubernetes-side machinery that creates the launcher pod and manages the VM.

## Kamaji, the system being replaced {#sec-kamaji}

Kamaji runs each hosted control plane as ordinary pods on a management cluster's nodes, so
control planes share the host kernel (separated by namespaces and cgroups only). A
`TenantControlPlane` resource describes each one. Bare-node workers connect inward through a
load balancer. The architecture diagram and the eight functions Kamaji performs, which the
[effort map](#sec-effort) follows, are in [Appendix B](#app-kamaji).

**What a VM boundary addresses:** hosted control planes sharing a kernel. An
escape from one control plane's apiserver pod would expose other control planes'
certificates and secrets. A VM boundary closes that gap. Both candidates provide one.

## KubeVirt {#sec-kubevirt}

KubeVirt makes a VM a Kubernetes object, and runs it inside a pod. In plain terms: the
pod's container image is a normal OCI image whose process is libvirt and QEMU. The
container runtime (e.g. containerd) starts that process exactly as it starts any
container, and QEMU then boots the VM. To the runtime, the kubelet, and the scheduler this
is an ordinary pod, so KubeVirt adds nothing to the runtime: no shim, no RuntimeClass (see
[the stack diagram](#sec-stack)).

It is ordinary only to that machinery. Three things make it an unusual pod:

- **It needs things from the node:** `/dev/kvm` (exposed through a device plugin that
  `virt-handler` registers and passed through by the runtime), particular host paths, and
  extra memory for QEMU itself. A runtime that cannot supply these cannot run KubeVirt.
- **The container is only a wrapper.** The pod being Running means the wrapper is alive,
  not that the guest inside is healthy.
- **Kubernetes tooling stops at the wrapper:** `kubectl logs` and `kubectl exec` reach the
  launcher, not the guest.

The components:

1. **Objects.** `VirtualMachine` / `VirtualMachineInstance` (VMI) CRDs.
2. **virt-controller** watches VMIs and creates one **virt-launcher pod** per VMI. That
   pod is what the scheduler places and what carries CPU/memory requests.
3. **virt-handler** is a DaemonSet (one per node). It acts on the node on the launcher's
   behalf and handles migration and node labelling.
4. **Inside the launcher pod**, `virt-launcher` runs libvirt (virtqemud), which runs
   **QEMU/KVM** against `/dev/kvm`. The guest is a full VM with its own kernel and init.
5. **virt-api** hosts webhooks and subresources (console, VNC, ssh). **virt-operator**
   installs and upgrades everything dynamically.

```mermaid
flowchart TB
  subgraph NODE["Node"]
    CR["container runtime<br/>unchanged: starts the launcher image like any other"]
    subgraph LP["virt-launcher pod"]
      subgraph QP["libvirt + QEMU process"]
        subgraph GU["Guest: own kernel, own init"]
          W["whatever the VM's owner runs"]
        end
      end
    end
  end
  CR -->|starts| LP
```

- **Disks** reach QEMU as a PVC, hostDisk, or container disk (an OCI image the runtime
  pulls as an extra container in the launcher pod, whose only job is carrying the disk
  file).
- **Networking:** the pod gets a normal pod IP; the guest NIC is bridged/NATed onto it, so
  Services and NetworkPolicy apply at the pod boundary.
- **Resources:** requests/limits apply to the launcher pod; guest RAM comes out of the
  pod's memory budget.
- **Observability:** to reach the guest use `virtctl console` / `virtctl ssh` / a guest
  agent.

**The case for KubeVirt** (its strongest points):

- It is portable across runtimes: it needs only a launcher pod with `/dev/kvm` [S].
- The VM is a first-class object, so operators get VM verbs: console, ssh, snapshot, live
  migration [S].
- The guest is a normal OS, so debugging uses familiar Linux tooling [I].
- It is a general-purpose platform with a wide ecosystem, including a Cluster API provider
  for VM-based clusters [S].

**Known limits:**

- It is heavier per instance and as a platform: a guest OS per control plane, plus an
  operator, four components and about 19 CRDs [S].
- Two layers to operate (the VM object and the guest OS), and the OS inside every control
  plane VM must be built and patched [I].
- Secret delivery matters for certificate rotation. Delivered as a disk (an ISO), a Secret
  never updates in a running guest; delivered as a virtiofs filesystem, it does (about 78 s
  in one measurement, bounded by the kubelet's Secret sync) [S][M]. Rotation therefore needs
  the filesystem mode, which needs virtiofs support in the guest kernel, and whether
  virtiofs-delivered config blocks live migration is unconfirmed [?].

## Kata Containers {#sec-kata}

Kata is selected per pod with a `RuntimeClass`. It sits **under** the high-level runtime
(containerd or CRI-O) as a replacement for the runc *shim*: it implements the same shim v2
interface, but where the runc shim calls runc, the Kata shim boots a microVM (see
[the stack diagram](#sec-stack)). It plays the shim and low-level runtime roles together; it
is a sibling of `containerd-shim-runc-v2`, not of runc itself.

- containerd (or CRI-O) still does image pulls, snapshots, the CRI API, and pod/container
  lifecycle. Only the last step differs: for `runtimeClassName: kata`, it launches
  `containerd-shim-kata-v2`, which boots a microVM (QEMU, Cloud Hypervisor, or
  Firecracker) and talks to a Kata agent inside it. The agent starts the OCI containers
  in the guest.
- RuntimeClass is not replaced; it is how a pod picks a handler. `kata` is registered
  beside the default `runc`, and both can coexist on a node.
- Everything above the runtime (scheduler, kubelet, Services, probes, `kubectl logs/exec`)
  behaves as for normal pods. RuntimeClass can carry a pod-overhead value so the
  scheduler accounts for the VM's own memory.
- The VM boundary sits at the **pod**, so all of a pod's containers share one microVM.

**The case for Kata** (its strongest points):

- It is the lighter of the two per instance: a minimal guest with no general-purpose OS
  [I].
- The control plane stays ordinary pods, so existing Kubernetes tooling, GitOps, probes and
  metrics keep working unchanged [S].
- No guest OS to build and patch per control plane; the guest kernel ships with Kata and
  is managed per node [S].
- No new API surface in the cluster beyond a RuntimeClass [S].

**Known limits:**

- Needs a runtime that hosts shim v2 (containerd or CRI-O) and a per-node install of the
  shim, guest kernel and image [S].
- The VM machinery is node-level: a bad shim, guest kernel image or VMM version affects
  every pod that shares it on that node [I].
- No live migration; storage reaches the guest through an extra layer (virtio-fs or a block
  device), which matters for etcd's fsync-latency sensitivity [I].
- "Invisible VM" is only quasi: `uname -r` shows the guest kernel, host namespaces,
  `hostPath` and device access behave differently, and startup time and memory overhead are
  higher [S].

# The two designs {#sec-designs}

For each design, the controller we build stays the same shape: it watches a hosted
control plane resource and writes lower-level resources. What differs is what it writes
and where the VM boundary falls. Plain pods without a VM (Kamaji today) are the reference
point for density; VMs do not inherently reduce resource use, since savings come from
packing many control planes onto shared nodes.

## Kata design {#sec-design-kata}

Same pod shape as Kamaji, but each hosted control plane pod runs inside its own microVM
with its own guest kernel. All the pod's containers share one VM.

The control plane stays an ordinary pod of the management cluster: the management scheduler
places it, the host kubelet manages it, and it appears in `kubectl get pods`. The
`kata-agent` inside the VM is part of the Kata runtime, not a pod. The Kata shim on the host
starts the VM and tells the agent which containers to run, and the agent starts them in the
guest. There is no second kubelet and there are no second pod objects.

```mermaid
flowchart TB
  subgraph WK["Workers - bare nodes, not VMs"]
    kl["kubelet"]
  end
  LB["LoadBalancer / ingress"]
  kl --> LB
  subgraph MN["Management cluster node - host kernel"]
    sh["host kubelet + containerd + kata shim"]
    subgraph VA["microVM A - own guest kernel"]
      direction LR
      ag1["kata-agent<br/>(runtime helper, not a pod)"]
      subgraph PA["Control plane A: a normal pod"]
        a1["apiserver"]
        a2["controller-manager"]
        a3["scheduler"]
      end
      ag1 -.->|starts containers| PA
    end
    subgraph VB["microVM B - own guest kernel"]
      direction LR
      ag2["kata-agent<br/>(runtime helper, not a pod)"]
      subgraph PB["Control plane B: a normal pod"]
        b1["apiserver"]
        b2["controller-manager"]
        b3["scheduler"]
      end
      ag2 -.->|starts containers| PB
    end
    sh -->|boots VM| VA
    sh -->|boots VM| VB
  end
  DS[("External datastore: kine + Postgres, keeps pods stateless")]
  LB --> MN
  PA --> DS
  PB --> DS
```

- **Shape:** the controller writes the same Deployment/StatefulSet it would for plain pods,
  with `runtimeClassName: kata`.
- **Overhead:** measured at 609 MiB idle per one-replica control plane, against 265 MiB for the same control plane in a plain pod, about 340 MiB more
  (guest kernel, VMM and guest memory) [M]; see criterion [A. Weight](#sec-weight).
- **HA:** several apiserver replicas on different nodes. The apiserver is stateless, so
  live migration is not needed [I].
- **Datastore:** external kine/Postgres (makes the control plane pods stateless) or a
  separate etcd StatefulSet. etcd under Kata needs fsync latency measured; with an external
  database the same concern moves to the database [I].
- **Networking:** ordinary Services and LoadBalancers. Kata bridges the pod network into the
  VM, which may cost some network performance [?].
- **Konnectivity:** not drawn. If it is kept (see [5.7](#sec-connectivity)), its server runs
  as a sidecar beside the API server in the same pod, and its agents run on the bare workers [I].

```{=latex}
\newpage
```

## KubeVirt design {#sec-design-kubevirt}

Each hosted control plane runs in its own VM. The VM contains only the control plane (the
hosted cluster's workers are still bare nodes, shown on the left). The management cluster
runs only a launcher pod around QEMU; the control plane lives inside a guest OS that the
operator has to build, bootstrap, and patch. Here the control plane is shown as static pods
under a guest kubelet (systemd units are the alternative).

```mermaid
flowchart LR
  subgraph WK["Workers - bare nodes, not VMs"]
    kl["kubelet"]
  end
  LB["LoadBalancer / ingress"]
  subgraph MN["Management cluster node - host kernel + container runtime + virt-handler"]
    subgraph LA["virt-launcher pod A"]
      subgraph QA["libvirt + QEMU process"]
      subgraph GA["Control plane VM A - full OS"]
        os1["guest kernel + systemd + sshd + cloud-init"]
        kb1["guest kubelet + container runtime"]
        subgraph SA["Hosted control plane A - static pods"]
          a1["apiserver"]
          a2["controller-manager"]
          a3["scheduler"]
        end
      end
      end
    end
    subgraph LB2["virt-launcher pod B"]
      subgraph QB["libvirt + QEMU process"]
      subgraph GB["Control plane VM B - full OS"]
        os2["guest kernel + systemd + sshd + cloud-init"]
        kb2["guest kubelet + container runtime"]
        subgraph SB["Hosted control plane B - static pods"]
          b1["apiserver"]
          b2["controller-manager"]
          b3["scheduler"]
        end
      end
      end
    end
  end
  DS[("Datastore: etcd on a guest disk, or external kine + Postgres")]
  kl --> LB
  LB --> GA
  LB --> GB
  SA --> DS
  SB --> DS
```

- **Shape:** the controller writes VM-level resources. Each hosted control plane gets one or
  more VMs with the control plane running inside as systemd units or as static pods under a
  kubelet (a kubelet and container runtime per control plane VM).
- **Overhead:** higher than Kata: a guest OS, services, and a kubelet and runtime or hand-built systemd units [I]. Measured at 854 MiB idle per
  one-replica control plane, about 1.4 times Kata's 609 MiB [M]; see criterion [A. Weight](#sec-weight).
- **Bootstrap:** PKI and config injected through cloud-init or similar, not mounted Secrets
  [I].
- **HA:** multiple VMs per control plane, or a single VM restarted or live-migrated
  (migration needs shared RWX storage) [I].
- **Beyond what Kamaji offers:** live migration, disk snapshots (useful for an etcd disk),
  and a control plane that behaves like a normal machine. Nobody requires these, but they
  are credited as incident tools under D4 in the [scorecard](#sec-scorecard).
- **Konnectivity:** not drawn. If it is kept (see [5.7](#sec-connectivity)), its server runs
  as a process in the guest beside the API server, and its agents run on the bare workers [I].

## How a control plane gets created {#sec-chain}

In both designs the operator applies one resource describing the hosted control plane (the
analogue of `TenantControlPlane`). The replacement's controller observes it and writes
lower-level resource definitions. It creates nothing itself; downstream controllers act on
what it writes.

```mermaid
flowchart TB
  op["Operator applies the<br/>hosted-control-plane resource"] --> ctl["Our controller<br/>observes it"]
  ctl -->|"writes (Kata design)"| kres["Deployment / StatefulSet<br/>runtimeClassName: kata<br/>Service, Secrets"]
  ctl -->|"writes (KubeVirt design)"| vres["VirtualMachine, disk / PVC,<br/>cloud-init Secret, Service"]
  kres --> dc["Deployment and ReplicaSet controllers<br/>create the Pods"]
  vres --> vc["virt-controller creates the VMI<br/>and the virt-launcher pod"]
  dc --> kn["scheduler binds, kubelet, containerd,<br/>Kata shim boots a microVM"] --> kcp["control plane containers run"]
  vc --> vn["scheduler binds, kubelet, container runtime<br/>runs the launcher: libvirt + QEMU"] --> vg["guest boots and runs the control plane"]
  classDef kata fill:#fde68a,stroke:#b45309,color:#000
  classDef kubevirt fill:#bfdbfe,stroke:#1d4ed8,color:#000
  classDef written stroke-width:4px
  class kres,dc,kn,kcp kata
  class vres,vc,vn,vg kubevirt
  class kres,vres written
```

Amber is the Kata design, blue the KubeVirt design. The thick-bordered nodes are the
resource definitions our controller writes; everything after them is done by other
controllers and the node.

# Analysis against the criteria {#sec-analysis}

## A. Weight {#sec-weight}

Both put a VM under each unit. The overhead difference is **what is inside the VM and what
manages it**, not the VM itself. The structural comparison below is [S] and [I]; the measured footprint follows it.

| | Kata microVM | KubeVirt VM |
|---|---|---|
| Guest OS | Minimal kernel, tiny rootfs, `kata-agent` as essentially the only userland. No systemd, sshd, or cloud-init | General-purpose OS image: systemd, journald, sshd, cloud-init, etc. |
| Guest RAM sized for | Just the containers | An OS plus the workload |
| Management stack | Shim + VMM (QEMU, Cloud Hypervisor, or Firecracker) | `virt-launcher` + libvirt + QEMU in the pod, plus extra memory KubeVirt reserves for those processes |
| Device model | Can be trimmed to a minimum (especially Cloud Hypervisor / Firecracker) | Typically QEMU with a fuller PC-style device model and UEFI firmware |
| Boot time | Under a second to a few seconds | Seconds to tens of seconds (full OS boot) |
| API surface | None (a RuntimeClass) | `virt-operator`, 4 components, ~19 CRDs |
| Where the VM machinery lives | On the node, outside the API: shim, guest kernel and image, VMM, RuntimeClass config | At the API level: operator, launcher image, VM image and objects |
| What you maintain | Guest kernel and shim versions, per node | The KubeVirt install, **plus the OS inside every VM** |

The gap is a default, not a law. A stripped-down Linux guest in KubeVirt shrinks its
overhead a lot, and Kata with QEMU is not free (a VMM process and guest kernel per pod).
Kata's guest is minimal by design; KubeVirt's is whatever the VM's owner brings.

**Measured [M]** (one-replica control plane, one at a time, 90 s idle then 240 s at 40 requests per second, three runs each, zero errors):

| Per control plane | Plain pod (reference) | Kata | KubeVirt |
|---|---|---|---|
| Memory idle / under load | 265 / 296 MiB | 609 / 628 MiB | 854 / 918 MiB |
| CPU idle / under load | 38 / 188 m | 67 / 220 m | 74 / 228 m |
| Request latency p99 | 25 ms | 29 ms | 30 ms |
| Time to Ready | 10 s | 16 s | 45 s |
| Control planes per node | 73 by CPU request | 25 by default; 32 clean with the sized configuration (36 is the tmpfs limit at 70%) | 12 by memory request |

The gap is **1.5 times in memory, none in CPU under load, and 3 times in time to Ready**: smaller than "minimal guest versus full OS" suggested for
memory and CPU, larger for start time and for how many fit on a node. Two further findings: Kata's `RuntimeClass` declared no overhead, so its
pods used 1.8 times the memory they requested; and under even light load a plain pod used 1.4 times its CPU request, so ceilings computed
from requests or idle figures are optimistic. Basis: Arcology `docs/results/light-load.md` and `density-plain-kubevirt.md`.

## B. Complexity {#sec-complexity}

**B1, what our controller must build.** With Kata, the controller writes the same resources
as for plain pods plus one field. With KubeVirt it writes VM-level resources and must also
supply everything the guest needs to bootstrap (images, cloud-init, PKI injection). See
[how a control plane gets created](#sec-chain). Measured [M] in the prototype's non-test Go: the Kata backend is 104 lines on top of the
plain backend's 362; the KubeVirt backend is 757 lines plus a guest agent (424), a manifest (79) and an agent command (96), and needs a guest
image pipeline.

**B2, guest OS lifecycle.** With Kata the guest kernel ships with the Kata install and is
patched per node by the operator. With KubeVirt the OS inside every control plane VM is
built, patched and kept consistent by whoever owns the images. Measured [M]: KubeVirt needed a guest image per Kubernetes version with pinned
checksums; Kata ran the upstream control-plane images by tag.

**B3, coupling to the runtime.** This is structural and differs sharply:

- **KubeVirt sits above the CRI.** It only needs the runtime to run a launcher pod with
  `/dev/kvm`, plus a few node paths and cgroup access, so it is portable across runtimes.
- **Kata sits below the CRI.** It plugs in as a shim v2 host in containerd/CRI-O, so it is
  only as portable as the runtime's support for that interface.

| | Runtime hosts shim v2 (containerd / CRI-O) | Runtime without shim v2 support |
|---|---|---|
| Kata | First-class: shim, usually installed via `kata-deploy`; mainstream, well-trodden | Needs the runtime to host shim v2 or launch Kata itself, a feature the runtime's authors must build |
| KubeVirt | Works, independent of the runtime | Works, subject to the runtime supplying devices, paths and cgroups |

The target management cluster runs containerd, so it sits in the left column and the
runtime-coupling concern does not arise in practice. The scores below are unchanged: that
Kata is a shim v2 host rather than a layer above the CRI is a structural difference that
remains. Because both Kata and KubeVirt are already in use elsewhere, neither design's
platform footprint (A2) is treated as already paid for.

Which column applies depends on the target deployment's runtime. This is the single
criterion most sensitive to deployment facts this paper does not have (see the
[sensitivity analysis](#sec-sensitivity)).

## C. Reliability and resilience {#sec-reliability}

**Where the VM machinery lives.** This is the structural difference behind much of this
family. Kata's machinery (the shim, the guest kernel and image, the VMM, and the
RuntimeClass handler config) lives **on the node**, outside the Kubernetes API, and is
installed per node. A `kata-deploy` DaemonSet is a common way to do that, which makes the
rollout API-driven even though the artifacts are node-level. KubeVirt's machinery lives
**at the API level**: the operator, the launcher image that carries QEMU and libvirt, and
the guest image and VM objects, all changed with ordinary Kubernetes rollout mechanisms [S].

**C1, failure blast radius.** Each microVM runs its own kernel instance, so running state
is never shared between pods. What is shared is the artifacts: every pod using a Kata
handler on a node boots the same guest kernel image and runs the same shim and VMM
versions. A bad version or config therefore affects all of them, mostly as pods start or
restart (a running microVM keeps what it booted with), and a latent bug can fail them
together on a common trigger [I]. The QEMU and libvirt binaries are shared in the same way
under KubeVirt, since they ship in the launcher image, so that part is a push. The
difference is the guest image: Kata's is uniform by design, while a KubeVirt guest image can
easily vary per VM (staged rollouts, a canary image), though if every control plane VM uses
one standard image the exposure is the same. KubeVirt's controllers are cluster-wide (a
controller fault affects VM scheduling while running VMs keep running) [I].

**What measurement added [M].** The expected Kata failure was start-time and node-scoped. The measured one is worse: each microVM's memory is a
file in the node's `/dev/shm`, which by default is capped at half the RAM. Past about 25 control planes per node (36 with the cap raised to
70%) the tmpfs fills and **control planes that were already Ready fail too**; this reproduced in every sweep that went past 24 (seven of seven). That was Pelagos up to 0.65.119; from 0.65.120 the runtime refuses the next
sandbox instead (23 Ready, the 24th refused at the default size, 2026-12-05 [M]).
The cause is configurable, and was configured on 2026-12-03 [M]: with the tmpfs at 70%, `RuntimeClass.overhead` of 320 Mi, 50 m CPU and one slot, and
32 slots, 32 control planes ran clean and the 33rd to 36th stayed Pending (no collapse); with 48 slots the tmpfs filled at 36 and at 38 running
control planes were lost (the VMM exited with status 255; the signal was not seen in this run, and was seen later as SIGBUS at the default size, see the open questions). So Kata's failure at capacity is a scheduler refusal when
configured and a node-wide loss when the cap is set too high. Kata's own default overhead for CPU (250 m) was about 8 times the measured VM cost (about 30 m).
KubeVirt at its limit stops at Pending ("Insufficient memory"), 12 per node, with no collapse seen (never pushed past that point). Separately,
a Kata cold-start failure on the Pelagos runtime (pelagos#659) took a node's Kata control planes down for 2.5 hours after a boot.

**C2, HA and self-healing.** Kata control planes are replicated stateless pods: a drained
or failed node reschedules them and replicas cover the gap [I]. KubeVirt control planes
get availability from multiple VMs per control plane, or from VM restart or live
migration; each VM carries a full OS, so the same redundancy costs more [I]. Measured [M] by killing a replica under 40 requests per second: Kata
recovered in 2 to 6 s with 0 to 2 failed requests; KubeVirt in 33 s with none; a plain pod in 2 s. Eviction on KubeVirt becomes a live evacuation.

**C3, upgrade and rollback safety.** Kata: the control plane rolls like any Deployment;
machinery changes roll node by node (e.g. a `kata-deploy` DaemonSet), with canaries by node
or by an additional RuntimeClass handler. KubeVirt: guest images can be canaried per VM,
disk snapshots allow rollback, and platform upgrades go through the operator. Roughly even
[I].

## D. Incident debugging and mitigation {#sec-ops}

What the human operator does day to day once control planes are running. With Kata they
manage Kubernetes objects and the microVM is a runtime detail. With KubeVirt they manage
two layers: the VM object, its launcher pod and the host, and a guest OS running the
control plane, each with its own tooling, logs, and failure modes.

| Task | Kata | KubeVirt |
|---|---|---|
| Node-level work | Install and upgrade shim, guest kernel, and RuntimeClass per node (e.g. `kata-deploy` or node provisioning) | None beyond the runtime and `virt-handler`; the KubeVirt install itself is API level |
| See what's running | `kubectl get pods` | `kubectl get vmi`, then look inside the guest |
| Logs | `kubectl logs apiserver` | `kubectl logs` shows the launcher only; guest logs need `virtctl console/ssh` or an in-guest shipper |
| Shell in | `kubectl exec` | `virtctl ssh/console` into a guest OS |
| Health checks | Normal probes per component | Probes on the VM as a whole (KubeVirt supports readiness/liveness probes on a VMI [?]); per-component health comes from inside the guest |
| Metrics | Per-pod and per-container from the usual stack | Launcher and VM level from the host; per-component usage lives inside the guest |
| Resource sizing | Per-container requests and limits, plus RuntimeClass overhead | One size for the whole VM; per-component limits only via guest cgroups |
| Upgrade a control plane | Bump the image tag, rolling update | Roll the VM: rebuild or replace the OS image, or upgrade in place inside the guest |
| Rotate certificates | Secret volumes; the Kata agent polls the host mount and copies changes into the guest (inotify events only for mounts up to 8 files and 1 MB; poll interval unstated) [S]. Measured: a rotated Secret reached the pod in 57 s, no slower than a runc control pod (76 s) [M] | Deliver the Secret as a virtiofs filesystem: changes reach the running guest (about 78 s measured, kubelet-bound) [M]. As a disk it never updates [M] |
| Drain a node | Pod reschedules, replicas cover it | VM restarts, or live-migrates if configured |
| Scale | Change replicas | A pool of VMs, each a separate OS |

**Where failures show up.** Kata's VM machinery is node-level (see C1 above): a bad shim,
guest kernel image, or VMM version affects the pods that share it on that node, and
diagnosis needs node access and Kata's own logs and console, not `kubectl` alone. In the
normal case the operator never thinks about the VM. KubeVirt's machinery is API-level, so
platform faults leave traces in launcher and `virt-handler` pod logs, VMI conditions and
events, and the guest console, all reachable with standard tooling (D3).
KubeVirt makes the VM an everyday concern: the launcher pod can be Running while the guest
is hung or still booting, so without guest-aware probes Kubernetes shows healthy (measured [M]: with the API server's `/readyz` as the VM's
readiness, a silently stopped component was detected, though a stopped scheduler or controller manager is not what that probes); guest OS
patching becomes routine across every control plane VM; and a bad apiserver flag means
getting into the guest, not editing a pod spec.

**Mitigation toolbox.** Kata: reschedule, roll back an image, cordon a node; a node-level
fault needs node access. KubeVirt: restart a VM, live-migrate away from a bad node
(needs shared storage), roll a disk back from a snapshot, and open a console on a broken
guest. KubeVirt's toolbox is richer; Kata's is simpler.

## Secret rotation: which Secrets need live propagation {#sec-secrets}

A Secret needs live propagation (delivery that updates a running control plane, followed by
the consuming software re-reading it) only if **all three** of these hold [I]:

1. It **changes while the control plane is running**.
2. It reaches the control plane as a **file**.
3. Restarting the control plane to pick up the change is **not acceptable**.

If any one fails, the delivery mode does not matter and rotation can be a restart or a
rollout.

| Secret | Rotates while running? | Needs live propagation? |
|---|---|---|
| Serving certificates (apiserver, Konnectivity server) | Periodically, as certificates expire | Candidate, if a restart is undesirable. Whether the apiserver reloads them on a file change is unverified [?] |
| Client certificates and kubeconfigs (controller-manager, scheduler, admin) | Periodically | Candidate, same condition |
| Datastore client certificates (etcd, or kine's database) | Periodically | Candidate |
| Datastore credentials (e.g. a Postgres password behind kine) | If a secrets manager rotates them | Candidate, if the client re-reads them |
| Cluster, front-proxy and etcd CAs | Rarely (years); rotation is heavy and also touches the workers | No: plan it as a rollout, not a live update |
| Service-account signing key | Rarely; the old public key must stay valid during the overlap | No: normally a restart |
| Encryption-at-rest keys | Rarely | Probably restart-based; newer apiservers may reload the config [?] |
| Bootstrap and join tokens | Short-lived, but stored as objects in the hosted cluster's own API, not as files in the control plane | No: they never mount into the control plane |

What this means for each design:

- **Kata (replicated pods).** A rolling restart across the apiserver replicas rotates every
  Secret above with no outage, so live propagation matters only if even that restart is
  unwanted. Kata's design doc describes propagation by polling and copying into the guest
  [S]. In experiment 36 (Kata 4.4.0 runtime-rs with QEMU, the Secret mounted over virtiofs)
  a rotated certificate reached a running pod after 57 s, against 76 s for a runc pod on the
  same kubelet, so Kata added no measurable delay beyond the kubelet's own sync [M]. As with
  KubeVirt, a service that read its certificate once kept serving the old one [M].
- **KubeVirt (a VM per control plane).** A restart means rebooting or rolling a VM, which is
  heavier, so live propagation matters more. It needs the Secret delivered as a **virtiofs
  filesystem**: a Secret delivered as a disk (or baked in through cloud-init) never updates
  [M]. A Secret set once at boot can use any delivery mode. The consuming software must then
  reload: in the test, a service that read its certificate once kept serving the old one
  [M].
- **Latency floor.** Either way, the kubelet's periodic Secret sync bounds how quickly a
  change arrives (about 78 s in one measurement) [M].
- **Rotation frequency sets the stakes.** With yearly certificates, restart-based rotation
  is fine under both designs. With short-lived certificates (hours or days) or emergency
  revocation, live propagation and its latency become much more valuable.

This is not scored separately in the [scorecard](#sec-scorecard); it bears on C3 and D4
only if rotation is frequent. The [validation plan](#sec-spike) covers the untested parts.

## Workload identity (SPIFFE/SPIRE) {#sec-identity}

**Stipulation:** the target environment uses SPIFFE/SPIRE, and workloads exchange their
SPIFFE identity (an SVID) for keys and credentials from a secrets manager.

**What it removes.** An SVID is delivered through the Workload API, a streaming call over a
Unix socket, not through a Secret volume. Rotation is pushed to the workload, and any key
exchanged for the SVID is fetched on demand. A credential that travels this way never meets
the [Secret propagation](#sec-secrets) question: no kubelet sync, no virtiofs-versus-disk
choice, no latency floor [I].

**What has been shown.** Experiment 34 ran this chain end to end in an ordinary pod on this
cluster (node-level agent, host-path socket, Kubernetes attestor): the pod fetched a
JWT-SVID over the Workload API, logged in to OpenBao with it, and read a secret. The SVID
sat in an `emptyDir` and the pod spec held no static credential, so no Secret volume was
involved at any step [M]. OpenBao's role is configured to accept only that exact SPIFFE ID
and audience. The experiment did not cover rotation or timing, so
the "pushed to the workload" and "no latency floor" claims stay [I], and it did not run
inside a VM boundary, so everything in the table below stays as labelled. Where the control plane's credentials (datastore access,
encryption keys, even certificates) can be fetched this way at start or on rotation, the
controller never writes them as Secrets, and most of 5.5 does not apply.

**What it moves.** The usual SPIRE arrangement is one node-level agent serving every
workload on the node through a host-path socket. Both designs put the control plane behind
a VM boundary the host agent cannot see into, so the assumed design here is an agent
**inside the boundary**, in the same OS as the control plane processes and running next to
them. That is one agent per control plane, not per node, and each agent is a separate
"node" that the SPIRE server must attest [I].

| Concern | Kata | KubeVirt |
|---|---|---|
| Where the agent runs | A sidecar container in the same pod, so inside the same microVM as the apiserver | A service in the guest OS (for example a systemd unit) beside the apiserver process |
| Workload API socket | A Unix socket on a volume shared by the containers inside the guest; nothing crosses the VM boundary | A local path in the guest |
| Attesting the agent to the SPIRE server | Must be done from inside the microVM, for example with a projected service-account token or a join token [?] | Must be done from inside the guest, for example with a join token or a TPM-based method [?] |
| Attesting the workload to the agent | The Kubernetes attestor relies on the host's view of the kubelet and may not fit; the Unix attestor (UID, path) is the likelier choice [?] | The Unix attestor (UID, path) in the guest |
| What gets an identity | Pod identity is natural; the pod boundary is the workload boundary | The guest's processes get identities from the in-guest agent; the VM is an extra level to model [I] |
| Lifecycle | Agent rides in the pod spec | Agent is part of the guest image and is patched with it |

A different design keeps one host agent and tunnels its socket into the VM over vsock. It is
not pursued here, since the agent beside the workload matches the intended deployment.

**What it does not change.** kube-apiserver, kube-controller-manager and kube-scheduler are
not SPIFFE-aware. They read certificate files, so a helper must write the SVID to files
inside the pod or guest. Those files are local, so they sidestep Secret propagation, but
whether each component reloads on a file change is still open [?]. Short SVID lifetimes make
that question more pressing than it is for yearly certificates. The answer is the same for
both designs, so it affects neither design's score; it only decides whether a rotation needs
a restart, which is cheaper for a pod than for a VM.

**Bootstrap.** Something must still prove the control plane's identity the first time, and
the control plane's own root material (cluster CA, service-account signing key) has to come
from somewhere. If it is fetched from the secrets manager with the SVID, the controller
holds no key material; if the controller still generates it, those items remain Secrets
as in 5.5.

**Reading.** SPIFFE lowers the weight of Secret delivery in both designs, and raises the
weight of getting an agent and an attestation path into the VM boundary. The
attestation path is a prerequisite for both. This is not scored separately; it feeds the
effort map ([item 2](#sec-effort)) and the [validation plan](#sec-spike).

## Control plane to node connectivity (Konnectivity) {#sec-connectivity}

**Stipulation:** Konnectivity has been removed from the target environment where possible, so
this paper treats it as optional and absent by default. Kamaji enables it by default and
allows it to be disabled [S], so removing it is a departure from Kamaji's default.

**What it is for.** The API server sends its outbound connections to the cluster it manages
through an egress selector, and Konnectivity is the reference proxy for it. With the
`cluster` selector configured, these connections go through the proxy [S]:

- kubelet-bound requests (logs, attach, exec, port-forward) and the pods, nodes and services
  proxy subresources;
- calls to **service-backed** admission webhooks;
- calls to aggregated API servers (metrics-server is the common one).

Webhooks configured with a URL instead of a service use the separate `controlplane`
selector [S]. Kamaji's own documentation lists logs, exec, port-forward, metrics and health
collection, and does not mention webhooks or aggregated APIs; those come from the upstream
design (KEP-1281) and the kube-apiserver source (Appendix E). When the control plane network
cannot route to those addresses, Konnectivity gives the API server a reverse tunnel, because
the workers dial out instead of being dialled.

**Without it,** the control plane needs a direct route:

| Path | Needs | Kata | KubeVirt |
|---|---|---|---|
| API server to kubelet (node IP, port 10250) | A route from the control plane to worker node IPs | An ordinary pod egress path [I] | Guest egress, normally NATed through the launcher pod's address [I] |
| API server to worker pod IPs (service-backed webhooks, aggregated APIs) | A route to the workers' pod network, or those components on host networking | Same | Same |
| Workers to API server | A reachable address (Service or load balancer) | Same | Same |

**Where it breaks.** The kubelet path is usually easy. The pod-IP path is what Konnectivity
exists for: if the workers' pod network is an overlay the control plane cannot route into,
then every webhook and aggregated API on a worker fails, and the options are host-networked
components, a routed pod network, or keeping Konnectivity for that case alone [I].

**Difference between the designs.** None of substance. Both put the API server inside
a VM with an ordinary egress path, so the routing requirement is the same.
Where Konnectivity is kept, its server runs beside the API server (a sidecar under Kata, a
process in the guest under KubeVirt) and its agents run on the bare workers [I]. In the
KubeVirt design, NAT to the guest is one more hop to reason about when tracing a failed
call to a kubelet [I]. This is not scored.

# Scorecard {#sec-scorecard}

Scores are ordinal judgments from 1 to 5 (5 is best for the operator), **proposed for
reviewers to challenge**. Even where the basis is measured, the score is a judgment about what the measurement means. Each carries its
evidence label.

**What changed since the first version** (the full table follows): one score (KubeVirt D2), as in the [summary](#sec-purpose), and Kata's C1, which dropped to 2 on the default configuration, returned to 3 after the design review, and stayed 3 when re-examined for the Pelagos 0.65.120 guard (2026-12-09); six bases moved from [I] to [M]
with the score unchanged (A1, B1, B2, C2, and the evidence for D2 and D3).

| | Sub-criterion | Kata | KubeVirt | Basis |
|-----|------------------------|:----------:|:-------------:|------------------------------------------------|
| A1 | Per-control-plane overhead | 4 | 2 | [M] idle 609 vs 854 MiB, under light load 628 vs 918 MiB, ready 16 vs 45 s; CPU about equal; capacity 32 per node configured (25 default) vs 12 |
| A2 | Platform footprint | 4 | 2 | [S] RuntimeClass + per-node shim vs operator, 4 components, ~19 CRDs |
| B1 | What our controller must build | 4 | 2 | [M] non-test Go lines: Kata 104 (a layer over Plain), KubeVirt 757 plus guest agent and manifest 599, plus a guest-image pipeline |
| B2 | Guest OS lifecycle | 4 | 2 | [M] KubeVirt needs a guest image per Kubernetes version; Kata uses the upstream images by tag |
| B3 | Coupling to the runtime | 2 | 4 | [S] needs shim v2 host vs needs devices and paths only |
| C1 | Failure blast radius | 3 | 4 | [M] Kata default on Pelagos before 0.65.120: node-wide loss at the tmpfs limit (7 of 7 sweeps past 24, scored 2); from 0.65.120 the runtime refuses a sandbox when free `/dev/shm` is low (23 Ready, 24th refused, no collapse, one node, idle); configured (sized tmpfs, overhead, slot cap): refused at the cap, 32 clean, but the loss returns if the cap is set too high; still 3 and not 4: the guard checks at admission only (untested under heavy guest load), the tmpfs is shared, and pelagos#659 is open; KubeVirt stops at Pending (not pushed past 12; not design-reviewed) |
| C2 | HA and self-healing | 4 | 3 | [M] drills: Kata kill recovery 2 to 6 s, 0 to 2 failed requests; KubeVirt evacuation on eviction, kill recovery 33 s, 0 failed requests |
| C3 | Upgrade and rollback safety | 3 | 3 | [I] even: node-by-node machinery rollout and simple pod rollout vs per-VM canaries and snapshots |
| D1 | Visibility in standard tooling | 5 | 2 | [S] kubectl works vs launcher-only |
| D2 | Silent-failure risk | 4 | 3 | [M] KubeVirt: a silently stopped component was detected through readiness; only the API server's `/readyz` is probed |
| D3 | Diagnosing platform faults | 2 | 4 | [M] for Kata (#659 needed node-level volatile evidence and capture scripts), [I] for KubeVirt |
| D4 | Mitigation toolbox | 3 | 4 | [I] reschedule/rollback vs restart/migrate/snapshot/console |
| | **A. Weight** (sum of A1-A2) | 8 | 4 | |
| | **B. Complexity** (sum of B1-B3) | 10 | 8 | |
| | **C. Reliability** (sum of C1-C3) | 10 | 10 | |
| | **D. Debugging** (sum of D1-D4) | 14 | 13 | |
| | **Total (equal weights)** | **42** | **35** | |

Totals went from 42 / 34 to 42 / 35 (Kata's C1 went down to 2 and back to 3). The 2026-12-09 re-examination for the Pelagos 0.65.120 guard left every score and total unchanged. These are proposals for the reviewers; the reasoning for each score is in the Arcology repository,
`docs/results/scorecard-rescore.md` (with `light-load.md`, `density-plain-kubevirt.md` and `pool-sweep.md`).

**A caution on A1.** The score gap (4 against 2) is larger than the measured memory gap (1.5 times) and CPU gap (none) alone would justify. It
holds because Kata fits about twice as many control planes per node at default settings and starts three times faster. A reviewer who wants
the score to track memory alone could defend 4 against 3, which would move the totals to 42 / 36 and the crossover in the chart below from 4.5 times
to 4.

**How to read it.** Under equal weights Kata scores higher, mainly because the Weight and
Complexity families structurally favour a lighter design. KubeVirt's strengths show up in
runtime portability (B3), failure blast radius (C1), diagnosing platform faults (D3) and
mitigation tools (D4), and Reliability is a tie. A lead on points is not the decision: most scores are inferences,
and the [validation plan](#sec-spike) is how to replace them with measurements.

## Sensitivity to weights {#sec-sensitivity}

The ranking depends on what reviewers agree matters. Examples, recomputed from the
table above:

| Weighting | Kata | KubeVirt | Leads |
|---|:-:|:-:|---|
| Equal weights | 42 | 35 | Kata |
| Runtime coupling (B3) counts 3x | 46 | 43 | Kata |
| Runtime coupling (B3) counts 4x | 48 | 47 | Kata |
| Runtime coupling (B3) counts 5x | 50 | 51 | KubeVirt |
| Ignore Weight (A) | 34 | 31 | Kata |
| Reliability and debugging only (C + D) | 24 | 23 | Kata |
| Mitigation toolbox (D4) counts 5x | 54 | 51 | Kata |

```mermaid
---
config:
  themeVariables:
    xyChart:
      plotColorPalette: "#76B900, #000000"
---
xychart-beta
    title "Total score as B3 counts for more"
    x-axis "B3 counts as N typical sub-criteria" ["1x", "2x", "3x", "4x", "5x"]
    y-axis "Total score" 30 --> 55
    line [42, 44, 46, 48, 50]
    line [35, 39, 43, 47, 51]
```

*Green: Kata. Black: KubeVirt. The lines cross at 4.5 times (the first version of the scorecard crossed at 5; with Kata's C1 at 2 it crossed at 4).*

The most consequential finding is that **KubeVirt overtakes Kata only if runtime coupling
(B3) counts more than 4.5 times a typical sub-criterion** (they tie at 4.5). That is plausible when the
management cluster's runtime cannot host shim v2, and implausible when it is containerd or
CRI-O. The target runs containerd, so the case that would flip the result does not apply
to it. No other scenario tested flips the result.

## What the scorecard does not cover {#sec-notcovered}

These could matter and are not scored. Reviewers should decide whether to add them:

- **Team familiarity and skills.** People differ in which technology they know best,
  and operating what you know is easier. This is an organizational fact, not a technical
  one.
- **Ecosystem and maturity.** KubeVirt is a general-purpose VM platform with a wide
  ecosystem; Kata is widely used to run pods in microVMs. Neither is scored on track record.
- **Boundary strength.** Both give a VM boundary. Attack surface differs (QEMU's fuller
  device model versus trimmed VMMs such as Cloud Hypervisor or Firecracker) and is not
  scored.
- **Capabilities beyond Kamaji's.** Live migration and snapshots are credited only as
  incident tools (D4), not as features.

# Viability {#sec-viability}

## What must be true for each option {#sec-prereq}

| | Kata | KubeVirt |
|---|---|---|
| Runtime | containerd or CRI-O (shim v2 host) on every node that runs control planes | Any runtime that supplies `/dev/kvm`, node paths, and cgroups |
| Hardware | Hardware virtualization (KVM) on those nodes | Hardware virtualization (KVM) on those nodes |
| Node provisioning | Install shim, guest kernel and image, and RuntimeClass on each node | None beyond the runtime |
| In-cluster install | RuntimeClass (and usually a `kata-deploy` DaemonSet) | `virt-operator`, its components and CRDs |
| Node memory | A `/dev/shm` sized for the guests (about 600 to 650 MB per control plane), and `RuntimeClass.overhead` declared [M] | Memory requests sized for the whole VM (about 850 to 920 MiB) |
| Storage | A path for etcd or a database that tolerates the VM storage layer | A shared RWX storage class if live migration is wanted |
| Guest images | None to build | An OS image per control plane, built and patched |

## Where the effort goes {#sec-effort}

What Kamaji does, and whether the work differs between the options (numbering from
[Kamaji's functions in Appendix B](#app-kamaji)):

| Kamaji function | Kata design | KubeVirt design |
|---|---|---|
| 1. Controller writes resources | Deployment/StatefulSet + `runtimeClassName` | VM + disk + cloud-init + Service |
| 2. PKI and rotation | Mounted Secrets; updates reach the guest through the agent's polling copy [S]; reached a running pod in 57 s, same as a runc pod within noise [M] | Secret as a virtiofs filesystem propagates updates [M]; cloud-init or a Secret disk does not [M] |
| 3. Datastore | Same either way (external kine/Postgres or etcd); measure fsync under each | Same either way |
| 4. Konnectivity (absent in the target where possible; see [5.7](#sec-connectivity)) | Same either way: a routable path, or the tunnel kept where it cannot be removed | Same, with guest NAT as one more hop |
| 4b. Workload identity (SPIFFE; see [5.6](#sec-identity)) | Agent as a pod sidecar, attested from inside the microVM | Agent in the guest image, attested from inside the guest |
| 5. Addons | Same | Same |
| 6. Worker bootstrap | Same | Same |
| 7. Upgrades and version skew | Roll the pod image; node-level shim/guest kernel upgrades are separate | Roll the VM image or upgrade in the guest; OS patching on top |
| 8. CAPI contract | Same | Same |

Items 3-6 and 8 do not differ and therefore do not discriminate between the options. The
effort difference sits in items 1, 2 and 7. The controller work that does not depend on the
choice (PKI rotation, upgrade orchestration, datastore isolation) looks small and is not.

## Risks and unknowns {#sec-risks}

- **Platform defects, KubeVirt.** A documented defect (`virt-controller` creating two
  launcher pods per VMI on multi-API-server deployments, KubeVirt v1.8.4) blocks VM launch
  until patched. Applicability depends on whether the target management cluster runs more
  than one API server, and upstream status was not checked [S]; see
  `experiments/25-kubevirt-vm/virt-controller-two-pod-race-bug.md`. No equivalent entry
  exists for Kata, which reflects that Kata was not investigated to the same depth, not an
  absence of defects.
- **etcd storage latency.** etcd is fsync-latency-sensitive. Under Kata, storage reaches the
  guest through an extra layer; under KubeVirt, through a virtual disk. Measure under both
  [?].
- **Secret rotation.** KubeVirt: a rotated Secret reaches a running guest only in virtiofs
  filesystem mode, and a service that reads its certificate once (as one test service did)
  still needs a restart [M]. Kata: propagates, no slower than a runc pod on the same kubelet (57 s versus 76 s, one run,
  runtime-rs, nested virtualization) [M]. Either way the delay is bounded below by the
  kubelet's Secret sync (57 to 78 s measured) [M]. Whether the
  real control plane components reload certificates on change is a separate question [?].
- **Silent failure (KubeVirt).** A Running launcher pod with a dead guest is invisible to
  Kubernetes without guest-aware probes [I]. With the API server's `/readyz` wired as the VM's readiness, a silently stopped component was
  detected [M]; components that probe does not cover are not.
- **Node-level blast radius (Kata).** One bad node-level change can affect all Kata pods
  that share the changed artifacts on a node [I]. Measured [M]: at the default `/dev/shm` size, going past about 25 control planes on a node
  failed the Ready ones too (Pelagos before 0.65.120; from 0.65.120 the runtime refuses the next sandbox instead) (with a slot cap below the tmpfs capacity the scheduler refused instead; with the cap set too high the loss returned), and a cold-start failure took a node's Kata control planes down for 2.5 hours (pelagos#659).
- **Network overhead (Kata).** Bridging pod networking into the VM may cost performance
  [?].

## Validation plan {#sec-spike}

Most scores are inferences. A short joint spike, run jointly by people with different backgrounds, would
replace the most contested ones with measurements:

1. **Overhead (A1):** done for one control plane at idle and light load, and for per-node density (Arcology M14). Still open: heavy load, many
   tenants under load, and KubeVirt pushed past its scheduler limit.
2. **etcd latency (risks):** run the same etcd load under each; compare fsync latency.
3. **Failure injection (C1, C2, D2):** partly done: replica kill and eviction drills for both, a silent-component stop for KubeVirt, and the
   Kata capacity collapse. Still open: a real node drain, a hung guest, and a killed shim or VMM.
4. **Debugging exercise (D1, D3, D4):** plant an apiserver misconfiguration under each
   design; time how long operators with different backgrounds take to find and fix it.
5. **Certificate rotation (C3, risks):** done for KubeVirt delivery (experiment 35) and for Kata
   (experiment 36); repeat with the actual control plane components, recording whether each
   needs a restart, and repeat the Kata run on bare metal with the target runtime and shim.
6. **Identity (effort map 4b):** get a SPIRE agent and attestation working inside one Kata
   pod and one KubeVirt guest; record the moving parts and whether an SVID reaches the
   control plane components as files that they reload.
7. **Runtime fact-finding (B3):** resolved. The target management cluster runs containerd,
   which hosts shim v2 (stated by the requester [S]), so this was the factor most able to
   change the result and it does not. Nothing further to do unless the runtime changes.

# Decision guide {#sec-decision}

The scorecard still leans Kata under equal weights (42 to 35), but the lead is thinner than it was: KubeVirt overtakes Kata when runtime
coupling counts more than 4.5 times a typical sub-criterion, and Reliability is a tie. That is not a recommendation by
itself: the scores are ordinal judgments and the unscored factors (team familiarity, ecosystem, boundary strength) cut in both directions.
What the evidence now supports are decision rules.

**Measured footprint, for orientation** (one-replica control plane, 12-core 32 GB node, light load of 40 requests per second):

| | Plain pods (reference, not scored) | Kata | KubeVirt |
|---|---|---|---|
| Memory idle / under load | 265 / 296 MiB | 609 / 628 MiB | 854 / 918 MiB |
| Time to Ready | 10 s | 16 s | 45 s |
| Control planes per node | 73 by CPU request (nearer 55 by use under load) | 25 by default; 32 with the sized configuration (tmpfs limit 36), refused by the scheduler at the cap | 12 by memory request (about 28 by use) |
| Separate kernel per control plane | no | yes | yes |

For the target, the shim v2 condition below is met, and both technologies are already operated elsewhere, so neither the runtime nor the
"already operated" argument separates the two.

- **Choose Plain pods** when the goal is density and a shared host kernel is acceptable for the tenants. It is the densest and the simplest;
  its gaps (no security context, no per-tenant network policy, no default limits) are in the backend and are listed in `docs/plain-hardening-gaps.md`.
- **Choose Kata** if a VM boundary is required, the target runtime hosts shim v2 (or can be made to), operators value staying in the `kubectl`
  workflow, and per-instance weight and start time matter (about 1.5 times lighter than KubeVirt in memory, 3 times faster to Ready). **Only with
  these in place**, because of what the measurements showed:
  1. size the guest-memory tmpfs (`/dev/shm`) for the number of control planes per node, at about 600 to 650 MB each plus headroom, **and** cap
     the number per node below that (tested: 70% of RAM, 32 slots as an extended resource carried in the `RuntimeClass` overhead; 36 is the limit);
     when the tmpfs fills, the node's Ready control planes fail with it, so keep an alert on its use (Pelagos 0.65.120 and later refuse a new
     sandbox when free space is low, which turns that failure into a refusal; the tmpfs is still shared, so the alert still matters);
  2. declare `RuntimeClass.overhead` (tested: 320 MiB memory, 50 m CPU, one slot; Kata's own CPU default of 250 m is about 8 times too high for
     this workload) so the scheduler counts the microVM (without it pods use 1.8 times what they request);
  3. keep the memory-limit factor at 4 until a heavier load run says otherwise;
  4. treat pelagos#659 (the cold-start failure) as a known risk on the Pelagos runtime until it is closed.
- **Choose KubeVirt** if the target runtime cannot host shim v2 and will not change, if operators prefer VM semantics (console, snapshots,
  migration) for incident response, if the platform is already operated for other VM workloads, or if a node-wide collapse at capacity is not
  acceptable. It costs about 1.5 times Kata's memory, starts in 45 s, and replacing a VM takes 1.5 to 3 minutes, which sets the pace of upgrades
  and certificate rotation.
- **Either VM runtime is defensible** otherwise. A mixed fleet is reasonable, because the choice is one block in the control plane's spec.

**What would change this guidance:** a heavier or many-tenant load measurement (every number above is for one tenant at light load), a Kata run
past the `/dev/shm` limit on a different runtime (the finding is from QEMU under Pelagos), KubeVirt pushed past its scheduler limit to see whether it
degrades gracefully, or a different weighting of runtime coupling.

**Next steps:** have reviewers agree the weights and any added criteria; apply the Kata prerequisites above and re-run the Kata density sweep;
run the heavier-load and many-tenant measurement; then re-score again. The target runtime is settled (containerd, shim v2), so it is no longer
an open item.

# Appendix A: Terminology {-#app-terms}

- **Management cluster:** the Kubernetes cluster that runs the hosted control planes.
- **Hosted control plane:** the apiserver and other control plane pods the management
  cluster runs on behalf of another cluster.
- **Hosted cluster:** a hosted control plane plus its workers. Here the workers are always
  ordinary bare nodes.
- **Tenant:** only the owner or user of a hosted cluster (as in "untrusted tenants"). It is
  not part of the control plane. Kamaji's CRD name `TenantControlPlane` is the one
  exception, being a proper name.
- **Operator:** the human running the infrastructure. Software that follows the Kubernetes
  operator pattern is named explicitly (e.g. `virt-operator`).
- **Controller / reconciler:** a *controller* watches resources and drives actual state
  toward the state they describe; the *reconciler* is the function inside it that runs on
  each event. A controller does not create pods or VMs directly: it writes further resource
  definitions to the API server, and other controllers (and finally the kubelet) act on
  those.
- **Node level vs API level:** *node level* is software installed on each management-cluster
  node's own OS, underneath Kubernetes, with no API object representing it (for Kata: the
  container runtime's Kata shim, the guest kernel and image, the VMM, and the RuntimeClass
  handler config). It is installed per node, diagnosed on the node host (journald, shim
  logs), and a fault there affects every pod using it on that node. *API level* is objects
  in the Kubernetes API (Deployments, VMs, Secrets), managed with `kubectl` and GitOps.
- **CRI, shim, OCI runtime:** see [the container stack](#app-stack), below.

## The container stack {-#app-stack}

```mermaid
flowchart LR
  K["kubelet"] -->|CRI| C["containerd or CRI-O<br/>high-level runtime"]
  C -->|"shim v2"| S["containerd-shim-runc-v2<br/>the shim, one per pod"]
  S -->|"exec per container"| R["runc<br/>low-level OCI runtime"]
  R --> P["the container process<br/>namespaces + cgroups"]
```

- **kubelet** speaks CRI and knows nothing about runc.
- **containerd / CRI-O** is the high-level runtime: it serves CRI, pulls images, manages
  snapshots and storage, creates the pod sandbox, and tracks container lifecycle. It does
  not start the container process itself.
- **The shim** is a small long-lived process per pod, spoken to over the shim v2 API. It
  launches the low-level runtime, stays alive after that exits to hold stdio and report the
  exit status, and is why containers survive a containerd restart.
- **runc** is the low-level OCI runtime: given an OCI bundle (a rootfs plus a config), it
  sets up namespaces and cgroups, execs the process, and exits. crun, youki, and gVisor's
  `runsc` fill the same role.
- containerd picks the shim from the pod's RuntimeClass handler (`io.containerd.runc.v2`
  for normal pods, `io.containerd.kata.v2` for Kata).

# Appendix B: Kamaji and vcluster, for reference {-#app-vcluster}

## Kamaji architecture and functions {-#app-kamaji}

The diagram shows Kamaji's default configuration, with Konnectivity enabled.

```mermaid
flowchart LR
  subgraph WK["Workers - bare nodes, not VMs"]
    kl["kubelet + konnectivity agent"]
  end
  LB["LoadBalancer / ingress"]
  subgraph MN["Management cluster node - ONE shared host kernel"]
    subgraph PA["Hosted control plane A pod"]
      a1["kube-apiserver"]
      a2["controller-manager"]
      a3["scheduler"]
      a4["konnectivity server"]
    end
    subgraph PB["Hosted control plane B pod"]
      b1["kube-apiserver"]
      b2["controller-manager"]
      b3["scheduler"]
      b4["konnectivity server"]
    end
  end
  DS[("DataStore: shared etcd or kine + Postgres")]
  kl --> LB
  LB --> PA
  LB --> PB
  PA --> DS
  PB --> DS
```

**What Kamaji does** [S] (sources in [Appendix E](#app-sources); the pod placement is the
easy part). The numbering is used by the [effort map](#sec-effort):

1. A controller that watches a hosted-control-plane resource and writes the pods and
   supporting resources for it (the easy, visible part).
2. PKI: per-cluster CA, certificates, kubeconfigs, and their rotation (hard to get right).
3. Datastore provisioning for each hosted control plane, with real isolation if shared.
   Kamaji separates the datastore declaratively (a `DataStore` resource): shared etcd by
   default, dedicated etcd optional, and kine allows MySQL or Postgres.
4. Konnectivity, enabled by default and possible to disable: the server runs as a sidecar in
   the control plane pod and agents run on the hosted cluster's workers.
5. Addons (CoreDNS, and the Konnectivity agent when it is enabled) installed via the hosted
   cluster's own apiserver.
6. Worker bootstrap: join tokens, kubeadm-style. Kamaji does not manage worker lifecycle.
7. Upgrades and version-skew handling.
8. The Cluster API (CAPI) contract: control plane endpoint, ready/initialized status,
   kubeconfig secret. Kamaji ships a CAPI control plane provider.

## Comparison with vcluster {-#app-vcluster-compare}

vcluster is not a candidate in this paper; this comparison explains what Kamaji is by
contrast. Web research; the best head-to-head comparisons were on vCluster's own blog, so
treat them as vendor-biased, and the projects' own docs were preferred where they
disagreed.

| | Kamaji | vcluster |
|---|---|---|
| Model | `TenantControlPlane` CRD; each hosted control plane's apiserver and controller components run as pods in a management cluster, built on kubeadm | Virtualizes the control plane; a syncer translates objects between the virtual and host clusters |
| Datastore | Separate and declarative via a `DataStore` CRD. Shared etcd by default, dedicated etcd optional, kine allows MySQL/Postgres | Not confirmed in sources |
| Worker nodes | Out of scope: you bring nodes, no lifecycle management | Four modes: shared, dedicated, private (v0.27+), standalone (v0.29+) |
| Control plane to node path | Konnectivity reverse tunnel, enabled by default; a sidecar in the control plane pod when enabled | Depends on mode |
| Cluster API | Control plane provider (`KamajiControlPlane`) | Not found in sources |

One vCluster post claims Kamaji runs a dedicated etcd per hosted control plane; Kamaji's
own docs say shared by default, so the docs were followed.

- **Kamaji is infrastructure-shaped.** One job (control planes as pods), exposed through a
  CAPI provider so fleet tooling can drive it.
- **vcluster is virtual-cluster-shaped.** In shared-node mode, workloads from different
  virtual clusters share the host's kernel and nodes; vcluster's docs say that is not a
  security boundary for untrusted tenants. Private-node mode moves toward Kamaji's territory.

# Appendix C: Confidential computing, background only {-#app-coco}

Not a requirement of this decision. Included because Kata is the basis of the Confidential
Containers (CoCo) ecosystem, so it bears on the Kata option if confidentiality is ever
required.

CoCo is a CNCF sandbox project (status per a June 2026 arXiv paper; incubation not
confirmed) that runs each pod in a TEE-backed VM using Kata. Kata alone protects the host
from the workload; CoCo's threat model is the reverse, protecting the workload from an
untrusted host or cluster admin.

- **Trustee:** attestation service + key broker (KBS). The pod VM proves its identity and
  measurements; secrets are released only if attestation passes.
- **In-guest components:** Attestation Agent and Confidential Data Hub fetch secrets and
  manage encrypted data. Images are pulled inside the guest so the host never sees them in
  plaintext.
- **Peer pods:** variant for clouds without nested virtualization. The `kata-remote`
  runtime class creates the pod VM as a separate cloud instance instead of nesting it.
- **Recent (2026):** OpenShift sandboxed containers 1.12 + Trustee 1.1 (April 2026) added
  bare metal and AI workload support, plus GPU attestation through Trustee.

**KubeVirt's separate confidential track** is a different mechanism and applies to full
VMs, not pods:

- **AMD SEV-SNP:** experimental since v1.7.0 via `launchSecurity.snp`. Requires the
  `WorkloadEncryptionSEV` feature gate, UEFI boot, SecureBoot disabled in the guest. No
  live migration, no attestation.
- **Intel TDX:** proof of concept as of November 2025 (sidecar tells QEMU to apply
  protections; Trustee for attestation; needs Linux 6.16+). No release note found
  confirming upstream support since. Verify before relying on it.

# Appendix D: Open questions {-#app-open}

- Kata Secret propagation was measured once (experiment 36) on runtime-rs inside a nested
  VM, and the agent's poll interval is still unstated; it was hidden behind the kubelet's
  sync. Repeat on bare metal, with the Go shim and with the target runtime, and for
  Secrets larger than the inotify limit (8 files, 1 MB)?
- Does virtiofs-delivered config block KubeVirt live migration in current versions? Sources
  differ.
- Do the real control plane components (kube-apiserver and others) reload certificates on
  file change, or need a restart? (An engineering fact to verify. It is the same in both
  designs, so it does not change the scorecard.)
- Does KubeVirt support readiness and liveness probes on a VMI in the way assumed here?
- What is the upstream status of the KubeVirt multi-API-server race (v1.8.4)?
- ~~Does the target management cluster's runtime host shim v2?~~ Answered: yes, containerd
  with runc (requester-stated [S]). See [5.2](#sec-complexity) and the validation plan.
- Does the target management cluster run more than one API server?
- Where is the one-pool datastore limit? The sweep reached 136 idle control planes with flat latency and stopped on node capacity, not on the
  pool; its behaviour at several hundred tenants, and under load, is unmeasured. Tail latency stepped up at about 50 tenants without a cause found.
- ~~Which system call fails when the Kata guest-memory tmpfs fills?~~ Answered 2026-12-04: a SIGBUS is delivered to the QEMU process by itself on a page
  fault (six times in one run), and none of the traced calls returned ENOSPC. The guest memory file is sparse and pages are allocated on first touch
  (Arcology `docs/results/kata-run-g.md`).
- Does the slot cap hold under heavy load, when guests touch more than the 600 MB seen at light load? Not measured; the cap assumes a fixed figure.
- Does Kata without virtio-fs (option B, EROFS snapshotter on containerd 2.2 or newer) remove the shared tmpfs and cost less memory? Documented from
  source, not run: the lab's runtime is not containerd.
- Do the Kata findings hold on a different runtime (the density and cold-start results are QEMU under Pelagos)?
- What is Kata's network overhead for hosted control plane traffic?
- Has KubeVirt TDX support landed upstream since November 2025? Has CoCo moved past CNCF
  sandbox? (Background only.)
- What is vcluster's datastore and Cluster API story? (Reference only.)

# Appendix E: Sources {-#app-sources}

- [What are Confidential Containers? (Red Hat)](https://www.redhat.com/ja/blog/learn-about-confidential-containers)
- [arXiv 2606.03323](https://arxiv.org/html/2606.03323)
- [Red Hat Trustee docs, bare metal](https://docs.redhat.com/en/documentation/openshift_sandboxed_containers/1.12/html/deploying_red_hat_build_of_trustee_for_workloads_running_on_bare-metal_servers/trustee-discover_metal-trustee)
- [Confidential containers on OpenShift bare metal (Red Hat Developer)](https://developers.redhat.com/index%2Ephp/articles/2026/06/04/overview-confidential-containers-openshift-bare-metal)
- `experiments/34-spire-openbao-secrets/` (this repository): SPIRE JWT-SVID exchanged for an OpenBao secret in an ordinary pod
- `experiments/35-kubevirt-secret-propagation/` (this repository): Secret rotation reaching a KubeVirt guest
- [KubeVirt confidential computing docs](https://kubevirt.io/user-guide/cluster_admin/confidential_computing/)
- [Intel TDX VMs with Trustee on OpenShift](https://developers.redhat.com/articles/2025/11/05/setting-intel-tdx-vms-trustee-openshift)
- [KubeVirt and Kata use cases (Superuser)](https://superuser.openinfra.org/articles/kubevirt-kata-containers-vm-use-case/)
- [KubeVirt: disks and volumes](https://kubevirt.io/user-guide/storage/disks_and_volumes/)
- [KubeVirt: ContainerPath volumes](https://kubevirt.io/user-guide/storage/containerpath_volumes/)
- `experiments/36-kata-secret-propagation/` (this repository): Secret rotation reaching a Kata pod
- Arcology repository (`~/Projects/arcology`), `docs/results/`: `density-plain-kubevirt.md` (per-node density, runs A to F), `light-load.md`,
  `pool-sweep.md`, `scorecard-rescore.md` and `scorecard-evidence.md` (the criterion-by-criterion basis), and the A9 drill logs
  `hack/lab/results/drills-20261202-*.txt`; harness in `hack/lab/`
- [Kata design: inotify and watchable mounts](https://github.com/kata-containers/kata-containers/blob/main/docs/design/inotify.md)
- [vCluster: Kamaji vs vCluster (vendor)](https://www.vcluster.com/blog/kamaji-vs-vcluster-kubernetes-scaling)
- [Kamaji: tenant control plane](https://kamaji.clastix.io/concepts/tenant-control-plane/)
- [Kamaji: datastore](https://kamaji.clastix.io/concepts/datastore/)
- [Kamaji: Konnectivity](https://kamaji.clastix.io/concepts/konnectivity/)
- [KEP-1281: Network proxy (Kubernetes enhancements)](https://github.com/kubernetes/enhancements/tree/master/keps/sig-api-machinery/1281-network-proxy): which outbound API server traffic uses which egress selector
- [Kubernetes: Control plane to node communication](https://kubernetes.io/docs/concepts/architecture/control-plane-node-communication/)
- [Kubernetes: Set up Konnectivity service](https://kubernetes.io/docs/tasks/extend-kubernetes/setup-konnectivity/)
- [kube-apiserver source: webhook egress dialers](https://github.com/kubernetes/kubernetes/blob/master/staging/src/k8s.io/apiserver/pkg/util/webhook/authentication.go) (service-backed webhooks use `cluster`, URL-backed use `controlplane`; read on master, November 2026)
- [kube-aggregator source: aggregated API egress dialer](https://github.com/kubernetes/kubernetes/blob/master/staging/src/k8s.io/kube-aggregator/pkg/apiserver/apiserver.go)
- [kmetal: hosted control plane](https://kmetal.clastix.io/docs/concepts/hosted-control-plane/)
- [vCluster architecture overview](https://www.mintlify.com/loft-sh/vcluster/architecture/overview)
- [vCluster nodes](https://www.vcluster.com/docs/architecture/nodes)
- [vCluster v0.27 private nodes](https://vcluster.com/blog/vcluster-v-027-private-nodes)
