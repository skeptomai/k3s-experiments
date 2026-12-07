---
title: "Kata Containers and KubeVirt"
subtitle: "How each one hosts a control plane: an explainer"
date: "2026-12-07"
toc: true
toc-depth: 1
toc-title: "Contents"
numbersections: true
---

# Purpose {#sec-purpose}

Kamaji's hosted control planes are being replaced by a homegrown implementation. The replacement will run each hosted control plane inside a virtual
machine, using one of two technologies: **Kata Containers**, where each control plane pod runs inside its own microVM selected with a Kubernetes
`RuntimeClass`, or **KubeVirt**, where each control plane runs inside its own full VM managed as a Kubernetes `VirtualMachine` object.

This document explains how each one works and what a control plane looks like under each. Where measurements exist they are given side by side, but
nothing is scored and no choice is recommended.

**Evidence labels.** **[S]** from a cited source or product documentation. **[M]** measured on this cluster (one cluster, one hardware class, mostly
light load; not production figures). **[I]** inference from general knowledge. **[?]** unverified or open.

**Design and configuration tags.** **[design]** marks a fact that follows from how the technology works. **[config]** marks a fact that follows from
how the prototype set the technology up, so different settings could change it. A figure tagged [config] describes the prototype, not a limit of the
technology.

**Where the measurements were taken.** The numbers come from a prototype controller (Arcology) that implements both designs as backends, run on a
six-node lab cluster; its records are in the Arcology repository under `docs/results/`. The cluster's CRI runtime is Pelagos, not containerd. The Kata
figures are Kata runtime-rs 4.4.0 with QEMU and virtio-fs under Pelagos 0.65.119; the KubeVirt figures are KubeVirt v1.8.4 on the same cluster. The two
Secret-propagation tests (`experiments/35-kubevirt-secret-propagation/` and `experiments/36-kata-secret-propagation/`) are separate single runs, in a
nested environment on stock containerd. The container stack described below is containerd's, the common case; the structure is the same under
Pelagos, but the measurements were not taken on containerd.

# Background {#sec-background}

This section gives only what the two designs need. The terminology and a more detailed description of the container stack are in the
[appendix](#app-terms). Readers who know both technologies can skip to [the two designs](#sec-designs).

## The container stack, in brief {#sec-stack}

Both technologies are described in terms of one stack. The kubelet speaks CRI to a
high-level runtime (containerd or CRI-O). That runtime starts a small per-pod *shim* over the
shim v2 API, and the shim runs the low-level OCI runtime (runc), which creates the
container. The [appendix](#app-stack) describes each layer.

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
`TenantControlPlane` resource describes each one, and bare-node workers connect inward through a load balancer. The replacement keeps that shape and
changes only what runs the control plane pods: a microVM per pod (Kata) or a VM per control plane (KubeVirt). Plain pods without a VM, as in Kamaji,
are the reference point for the measurements below.

## KubeVirt {#sec-kubevirt}

KubeVirt makes a VM a Kubernetes object, and runs it inside a pod. In plain terms: the
pod's container image is a normal OCI image whose process is libvirt and QEMU. The
container runtime (e.g. containerd) starts that process exactly as it starts any
container, and QEMU then boots the VM. To the runtime, the kubelet, and the scheduler this
is an ordinary pod, so KubeVirt adds nothing to the runtime: no shim, no RuntimeClass (see
[the stack diagram](#sec-stack)).

It is ordinary only to that machinery. Three things make it an unusual pod:

- **It needs things from the node:** `/dev/kvm` (exposed through a device plugin that
  `virt-handler` registers and passed through by the runtime), host paths for `virt-handler` (the launcher pod itself has none on this cluster), and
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

**Properties of KubeVirt:**

- **Runtime requirement** [design]: a launcher pod with `/dev/kvm`; no shim and no RuntimeClass, so any runtime that can supply the required devices and host paths can run it [S].
- **What it adds to the cluster** [design]: four components (`virt-operator`, `virt-api`, `virt-controller`, and `virt-handler` on every node), a
  `virt-launcher` pod per VM, and about 19 CRDs (v1.8.4 on this cluster) [S][M]. It is a general-purpose VM platform with a wide ecosystem, including a
  Cluster API provider for VM-based clusters [S].
- **The VM is an object** [design]: it has VM verbs (console, ssh, snapshot, live migration) [S].
- **The guest** [design]: a normal OS with its own kernel and init, so debugging inside it uses ordinary Linux tooling [I]. The operator builds,
  bootstraps and patches the OS image of every control plane VM, so there are two layers to operate: the VM object and the guest OS [I].
- **Footprint** [design: a guest OS runs inside the VM, the likely main cost [I]]: one idle control plane uses about 854 MiB, 918 MiB under light load, against about 265 MiB
  as a plain pod [M].
- **Memory request** [config]: the prototype sizes the guest at 1792 MiB and sets no memory request, so KubeVirt requests the whole guest plus its own
  overhead, 2072 MiB, while a control plane uses 854 to 918 MiB; the 12 control planes per node reached is the scheduler's arithmetic on that request, not
  a hardware limit (16 GiB of memory was still free) [M]. KubeVirt documents ways to request less (a request below the guest size, `memoryOvercommit`, a
  smaller guest); none was tried, and they trade the scheduler's refusal for node memory pressure [S].
- **Secret delivery** [design]: delivered as a disk (an ISO), a Secret never updates in a running guest; delivered as a virtio-fs filesystem, it does
  (about 78 s in one measurement, bounded by the kubelet's Secret sync) [S][M]. Updates therefore need the filesystem mode, which needs virtio-fs
  support in the guest kernel; whether virtio-fs-delivered config blocks live migration is unconfirmed [?].

## Kata Containers {#sec-kata}

Kata is selected per pod with a `RuntimeClass`. It sits **under** the high-level runtime
(containerd or CRI-O) as a replacement for the runc *shim*: it implements the same shim v2
interface, but where the runc shim calls runc, the Kata shim boots a microVM (see
[the stack diagram](#sec-stack)). It plays the shim and low-level runtime roles together; it
is a sibling of `containerd-shim-runc-v2`, not of runc itself.

- containerd (or CRI-O) still does image pulls, snapshots, the CRI API, and pod/container
  lifecycle. Only the last step differs: for `runtimeClassName: kata`, it launches
  `containerd-shim-kata-v2`, which boots a microVM (QEMU, Cloud Hypervisor,
  Firecracker or Dragonball; see [below](#sec-vmms)) and talks to a Kata agent inside it. The agent starts the OCI containers
  in the guest.
- RuntimeClass is not replaced; it is how a pod picks a handler. `kata` is registered
  beside the default `runc`, and both can coexist on a node.
- Everything above the runtime (scheduler, kubelet, Services, probes, `kubectl logs/exec`)
  behaves as for normal pods. RuntimeClass can carry a pod-overhead value so the
  scheduler accounts for the VM's own memory.
- The VM boundary sits at the **pod**, so all of a pod's containers share one microVM.

**Properties of Kata:**

- **Runtime requirement** [design]: a runtime that hosts shim v2 (containerd or CRI-O) and a per-node install of the shim, guest kernel and guest
  image; a pod selects it with a `RuntimeClass`, which is the only new API object [S].
- **What Kubernetes sees** [design]: ordinary pods. The scheduler, kubelet, Services, probes, `kubectl logs/exec`, GitOps and metrics work as for any
  pod, and all of a pod's containers share one microVM [S].
- **The guest** [design]: a minimal guest with no general-purpose OS [I]. The guest kernel ships with Kata and is managed per node, so there is no
  per-control-plane OS to build and patch [S]. The VM is only quasi-invisible: `uname -r` shows the guest kernel, and host namespaces, `hostPath` and
  device access behave differently [S].
- **Node-level machinery** [design]: the shim, guest kernel image and VMM version are installed on each node, so a fault in one affects every Kata pod
  that shares it on that node [I].
- **Migration and storage** [design]: no live migration. Storage reaches the guest through an extra layer (virtio-fs or a block device), which matters for
  etcd's fsync-latency sensitivity; that was not measured [I].
- **Footprint** [design, with the guest's memory file as the main cost]: one idle control plane uses about 609 MiB, 628 MiB under light load, against
  about 265 MiB as a plain pod [M].
- **Guest memory is a file on the node** [design]. With the default `shared_fs = "virtio-fs"`, the runtime starts each microVM with its guest RAM as a
  file in the host's `/dev/shm` (`memory-backend-file`, `share=on`; observed on a live QEMU process), and the runtime-rs configuration has no setting
  for where that file lives. Only touched pages occupy it (about 590 MB per control plane here, not the whole guest). [M]
- **The node's capacity for that file** [config]: `/dev/shm` is a tmpfs capped at 50% of RAM by default, and the node's other users of shared memory draw
  on the same space. What a node does at the cap depends on admission control and accounting around it, which are not part of Kata itself
  (`RuntimeClass.overhead` is the Kubernetes mechanism for the scheduler to count the VM's memory). On the lab's Pelagos runtime before 0.65.120, a node
  at the default cap ran 25 control planes cleanly and, from the 26th, the running ones failed too (a SIGBUS to QEMU when the tmpfs filled). With the
  admission guard added in 0.65.120, which refuses a sandbox when `/dev/shm` free space is below the pod's memory limit plus 256 MiB, 23 control planes
  ran and the 24th was refused with an error naming `/dev/shm`, while the running ones were unaffected [M].
- **Secret delivery** [design]: a Secret volume updates in a running Kata pod as in any pod: about 57 s in one run, against 76 s for an ordinary pod in
  the same test (within the kubelet's sync jitter, so "no measurable delay" rather than "faster"; nested virtualization, stock containerd) [M].

## What is under the VM: KVM, the VMM, and what the guest can reach {#sec-vmm}

**Both use the same hardware virtualization.** On Linux each VM is a KVM guest: a user-space *VMM* (virtual machine monitor) opens `/dev/kvm` and
presents virtual devices to the guest. KubeVirt's VMM is QEMU, run through libvirt inside the launcher pod. Kata's VMM is chosen in the runtime's
configuration file and can be QEMU, Cloud Hypervisor, Firecracker or Dragonball [S]. (The measurements in this document used Kata with QEMU.)

**KubeVirt's launcher pod is not privileged here.** On this cluster (KubeVirt v1.8.4) the launcher's compute container runs non-root (uid 107) with one
added capability (`NET_BIND_SERVICE`) and no hostPath volumes; it receives `/dev/kvm`, `/dev/net/tun` and `/dev/vhost-net` as device-plugin resources
[M]. The privileged component is `virt-handler`, the per-node DaemonSet, which runs with `privileged: true` [M]. Older KubeVirt versions ran the
launcher as root [I], so this depends on the version.

**Kata's processes run on the node.** On the lab's Kata node (under Pelagos 0.65.120, Kata runtime-rs 4.4.0) the shim (`containerd-shim-kata-v2`), QEMU and
`virtiofsd` all run as root [M]. QEMU had the full capability set (`CapEff` `0x1ffffffffff`), `NoNewPrivs` off and no seccomp filter. `virtiofsd` ran as a
parent with no capabilities and a child with a reduced set (`0x880000df`), `NoNewPrivs` on and a seccomp filter [M]. This is one node under one runtime; whether
another runtime, or a rootless hypervisor option, changes it was not checked [?]. For comparison, KubeVirt's QEMU runs inside the launcher pod under the
security context described above.

**The guest reaches the host only through the VMM.** Virtio devices (disk, network, vsock and others) are paravirtual devices the VMM presents; the guest
talks to the VMM process, not directly to the host kernel [I]. A guest sees host files only where one is explicitly shared. Kata does this with
virtio-fs: on the Kata node each sandbox has its own `virtiofsd` whose shared directory is limited to that sandbox's directory under
`/run/kata-containers/shared/sandboxes/` [M]. KubeVirt shares files only if a virtio-fs volume is configured (for example a Secret); its disks are
otherwise block devices backed by a container disk or a PVC [S].

**One VM per control plane in both designs** (per replica, where a control plane runs several for HA). Kata creates one microVM per *pod*, so the
control plane's containers (API server, controller manager, scheduler) share that one VM and *N* control planes are *N* microVMs. Each microVM boots its own running kernel, but from one guest kernel image
installed on the node (`/opt/kata/share/kata-containers/` on the lab node) [M]. KubeVirt also creates one VM per control plane, but each VM boots its own
disk image, an operating system the operator builds and patches, and those images can differ [S].

### The VMMs Kata can use {#sec-vmms}

Sources: Kata's `docs/hypervisors.md` and `docs/how-to/how-to-use-kata-containers-with-firecracker.md`, and Cloud Hypervisor's own `docs/` (`fs.md`,
`hotplug.md`, `live_migration.md`, `vfio.md`). "Not checked" means this document did not verify the cell.

| | QEMU | Cloud Hypervisor | Firecracker | Dragonball |
|---|---|---|---|---|
| Written in | C | Rust | Rust | Rust |
| Origin | long-standing general-purpose emulator and VMM | newer, "a more modern hypervisor" | created for AWS Lambda; "minimal and lightweight" | created by Ant Group and Alibaba Cloud |
| How Kata runs it | a separate process | a separate process | a separate process | **in the same process as Kata's Rust shim** |
| GPU support in Kata [S] | yes (the best supported) | no | no | no |
| Confidential computing in Kata (Intel TDX, AMD SEV-SNP) [S] | yes | no | no | no |
| Shared filesystem to the guest | virtio-fs (used on the lab cluster) | virtio-fs (documented upstream) | **none: Kata needs a block device as the VM's backing store, through containerd's `devmapper` snapshotter** | not checked |
| Hotplug and live migration | not checked | documented upstream | not checked | not checked |

What follows from the table: QEMU is the broadest choice and the only one Kata supports for GPUs and confidential computing; the Rust VMMs are smaller
and simpler, but give up those features in Kata; Firecracker additionally changes how storage reaches the guest, which matters for a stateful workload
such as etcd [S][I].

# Side by side {#sec-side}

## How the two work, facet by facet {#sec-facets}

Each row asks the same question of both technologies. Evidence labels and design and configuration tags are as defined in the Purpose section.

| Facet | KubeVirt | Kata |
|---|---|---|
| What creates the VM | a process inside a container: libvirt and QEMU in the launcher pod [S] | the runtime's shim, before any container exists [S] |
| Unit that is managed | the VM, a machine [design] | the pod [design] |
| What the management cluster sees | `VirtualMachine` and VMI objects, and one launcher pod per VM [S] | ordinary pods [S] |
| What runs in the VM | a full guest OS with its own kernel and init; the control plane runs as systemd units or as static pods under a guest kubelet [S][I] | the pod's own containers, started by the `kata-agent` in a minimal guest [S] |
| Who owns the guest OS | the operator: an image is built, bootstrapped and patched per control plane [I] | Kata: guest kernel and image installed per node, outside the control plane [S] |
| VMs per control plane | one per replica [S] | one microVM per pod, so one per replica [S] |
| VMM | QEMU, through libvirt [S] | QEMU, Cloud Hypervisor, Firecracker or Dragonball, chosen in configuration [S] |
| What Kubernetes tooling reaches | the launcher (`kubectl logs/exec`); the guest through `virtctl console` or `ssh`, or a guest agent [S] | the containers, as for any pod [S] |
| Runtime requirement | a launcher pod with `/dev/kvm` (device plugin) and `virt-handler` on each node [S] | a shim v2 runtime and a per-node install of shim, kernel and image; a RuntimeClass [S] |
| Components added | operator, API, controller, `virt-handler` per node; about 19 CRDs [M] | shim, guest kernel and VMM on each node; one RuntimeClass [S] |
| Live migration | supported (needs shared storage that can attach to another node) [S][I] | not supported [S] |
| Storage to the guest | block devices (PVC, hostDisk or container disk); virtio-fs optional [S] | virtio-fs by default, or a block device [S] |
| Config updates to a running guest | a disk never updates; a virtio-fs filesystem does (78 s, one run) [S][M] | an ordinary Secret volume updates (57 s, one run) [M] |
| Where guest memory comes from | the launcher pod's memory budget [S] | a file in the node's `/dev/shm` by default [design][M] |
| Privilege | launcher: non-root (uid 107), one added capability, no hostPath, `/dev/kvm` through the device plugin; `virt-handler`: privileged [M] | the shim, QEMU and `virtiofsd` run as root on the node; QEMU had the full capability set and no seccomp filter, while `virtiofsd` had a reduced set and a filter (lab node, Pelagos runtime) [M] |

## Measurements, side by side {#sec-measure}

Source: the prototype's light-load and density records (2026-11-29 and 2026-12-02, Pelagos 0.65.119, Kubernetes v1.35.5 control planes). One control plane at a
time on a 12-core 32 GB node, Plain and KubeVirt on one node and Kata on a second of the same class; three runs each, light load of 40 requests per
second, zero errors. These are the prototype's numbers [M], from one cluster at light load, not production figures.

| Per control plane | Plain pod | Kata | KubeVirt |
|---|---|---|---|
| Time to Ready | 10 s (10-11) | 16 s (15-16) | 45 s (44-46) |
| Memory, idle | 265 MiB (257-277) | 609 MiB (603-619) | 854 MiB (843-860) |
| Memory under light load, mean (peak) | 296 MiB (312) | 628 MiB (643) | 918 MiB (938) |
| CPU, idle | 38 m | 67 m | 74 m |
| CPU under light load, mean (peak) | 188 m (224) | 220 m (246) | 228 m (253) |
| Request latency p50 / p95 / p99 | 10.5 / 20.8 / 25.3 ms | 12.9 / 24.3 / 29.3 ms | 13.7 / 25.0 / 30.3 ms |

The differences in CPU and latency are small next to the differences in memory and time to Ready: under load the API server's own work dominates the CPU.

The next table is **configuration-dependent**, and should not be read as a limit of any technology.

| Control planes reached on one node | Plain pod | Kata | KubeVirt |
|---|---|---|---|
| Count reached at the prototype's defaults | 73 | 25 (26th failed, Pelagos 0.65.119) | 12 |
| What stopped it [config] | CPU requests (135 m declared per pod, about 41 m used) | the node's `/dev/shm` capacity (about 590 MB of guest memory per control plane, tmpfs capped at 50% of RAM) | memory requests (about 2072 MiB declared per VM pod, about 854 to 918 MiB used) |
| Memory still free at the limit | about 6.8 GiB | not the limiting factor (about 13 GB of memory was still available when `/dev/shm` filled) | about 16 GiB |
| Effect of changing the setting [M] | lowering the requests raises the ceiling | `/dev/shm` at 70% of RAM: 36 reached; with 0.65.120's guard at the 50% default: 23 ran and the 24th was refused | not tried |

# The two designs {#sec-designs}

For each design, the replacement's controller stays the same shape: it watches a hosted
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
- **Overhead:** measured at about 344 MiB more than a plain pod at idle (609 MiB against 265 MiB), most of it the guest's memory file in `/dev/shm`
  (see above) [M].
- **HA:** several apiserver replicas on different nodes. The apiserver is stateless, so
  live migration is not needed [I].
- **Datastore:** external kine/Postgres (makes the control plane pods stateless, as drawn above) or a separate etcd StatefulSet. etcd under Kata
  needs fsync latency measured; with an external database the same concern moves to the database [I]. The measurements in this document used a
  third arrangement: a shared three-member etcd pool serving many control planes [M].
- **Networking:** ordinary Services and LoadBalancers. Kata bridges the pod network into the
  VM, which may cost some network performance [?].
- **Konnectivity** (a tunnel that lets the API server reach nodes it cannot route to): not drawn. If it is kept, its server runs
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
- **Overhead:** higher per hosted control plane: a guest OS, its services, and a kubelet and runtime or hand-built systemd units [I]. Measured at
  about 854 MiB idle against 609 MiB for Kata and 265 MiB for a plain pod [M]. With no memory request set, as in the prototype, KubeVirt requests the whole guest
  plus its own overhead (2072 MiB for a 1792 MiB guest), so the scheduler reserves more than twice what a control plane uses [M].
- **Bootstrap:** PKI and config reach the guest through cloud-init (a disk that never updates in a running guest) or, where the guest kernel supports it,
  a virtio-fs filesystem that does update (see the Secret limits above), rather than as mounted Secrets [S][M].
- **HA:** multiple VMs per control plane, or a single VM restarted or live-migrated
  (migration needs shared RWX storage) [I].
- **Beyond what Kamaji offers:** live migration, disk snapshots (useful for an etcd disk),
  and a control plane that behaves like a normal machine.
- **Konnectivity:** not drawn. If it is kept, its server runs
  as a process in the guest beside the API server, and its agents run on the bare workers [I].

## How a control plane gets created {#sec-chain}

In both designs the operator applies one resource describing the hosted control plane (the
analogue of `TenantControlPlane`). The replacement's controller observes it and writes
lower-level resource definitions. It creates nothing itself; downstream controllers act on
what it writes.

```mermaid
flowchart TB
  op["Operator applies the<br/>hosted-control-plane resource"] --> ctl["The replacement's controller<br/>observes it"]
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
resource definitions the replacement's controller writes; everything after them is done by other
controllers and the node.

# Appendix: Terminology {-#app-terms}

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
- **Konnectivity:** the tunnel (an API-server-side server and agents on the nodes) that lets the control plane reach nodes it cannot route to directly.
