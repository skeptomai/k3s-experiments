---
title: "NVKE and KubeVirt"
subtitle: "How control planes are created today, and how viable KubeVirt-hosted control planes are as an integration: an analysis"
date: "2026-12-07 (draft; read from source, nothing run)"
toc: true
toc-depth: 1
toc-title: "Contents"
numbersections: true
---

# Purpose and status {#sec-purpose}

This document analyses a possible extension to **NVKE**, an open-source (Apache-2.0) multi-cluster Kubernetes management plane built on Cluster API, which
is in preview: running its control-plane nodes as **KubeVirt virtual machines**. It treats that as a **stretch goal** and asks how viable it is. It covers:

1. how NVKE creates a workload cluster's control plane today,
2. what KubeVirt and the Cluster API Provider for KubeVirt (CAPK) contribute,
3. what would have to be built, and
4. what is still unknown.

It uses only NVKE's public repository and documents and CAPK's upstream sources. It takes no position on whether NVKE should adopt the extension.

**Status of the KubeVirt route, stated first because it is easy to get wrong.** KubeVirt support is **not in NVKE's main branch.** It exists as one open
pull request (#2403, "run infra provider nodes as KubeVirt VMs"), whose review status is "review required". Its author says in the description that
the code "hasn't been deployed end to end yet". What does exist on main is the *generic* route it builds on: the `infra` provider, which accepts
Cluster API manifests from the caller. Everything below about KubeVirt is therefore a description of a proposal plus the machinery it relies on.

**Evidence labels.** **[S]** read in the cited source (code, ADR, documentation or pull-request text). **[I]** inference from general knowledge. **[?]**
open: the sources do not say. Nothing in this document was run or measured.

**Sources and their dates.**

- NVKE's public repository: main at commit `e306a7e` (2026-12-07; the agent and controller code in this document was read at that commit); PR #2403
  (branch head `c31089b`, 2026-11-25; last activity 2026-12-02); the architecture ADR `docs/adrs/20261105-capi-architecture.md` (status: proposed);
  `docs/operate/infrastructure-providers.md`; the decision record in PR #2518 (see [other hosting options](#sec-others)).
- CAPK, `kubernetes-sigs/cluster-api-provider-kubevirt`: latest release v0.11.2 (2026-03-03); API types and FAQ on main (2026-11-25).

# Background: the pieces {#sec-background}

## NVKE {#sec-nvke}

NVKE is a fleet manager for Kubernetes clusters. One installation has a **management cluster** that runs the NVKE management plane, and many
**workload clusters** that belong to its users [S]. A workload cluster's control plane is made of dedicated machines that NVKE obtains from an
infrastructure provider and turns into Kubernetes nodes.

| Piece | What it does [S] |
|---|---|
| `controller/` | REST API backed by PostgreSQL, a Temporal worker that runs provisioning workflows, and reconcilers |
| `agent/` (`nvke-agent`) | a gRPC server on every node, reached over mTLS, that runs `kubeadm init` and `join`, installs the CNI, drains and reboots |
| `management-engine/` | the newer Kubernetes-native layer (`NVKECluster`, `NodePool`, `ControlPlaneClass` and other CRDs) |
| node image (`os-image/`) | the OS image every node boots; it carries `nvke-agent` and the SPIRE agent; built as a QCOW2 disk image |
| infrastructure provider | a Cluster API (CAPI) provider that supplies the machines; NVKE has built-in support for two |

## Cluster API, as NVKE uses it {#sec-capi}

Cluster API describes machines with three objects that NVKE creates for every node [S]:

- a **`Machine`**, the generic object CAPI controllers watch;
- an **infrastructure machine** (a provider-specific kind), owned by the infrastructure provider, which does the provider-specific work of making a
  machine exist;
- a **bootstrap Secret** holding the node's cloud-init user data.

The infrastructure provider is the only part that knows what a machine physically is. NVKE's own code (the controller and the agent) is meant to be
the same whatever the provider is. That separation is what the KubeVirt route depends on, and it is also where the open design argument sits (see
[viability](#sec-viability)).

## The infrastructure routes on main {#sec-routes}

The supported provider set is closed [S]: two built-in providers, for which NVKE builds the provider's objects itself, and `infra`.
**`infra` accepts raw Cluster API manifests from the caller**: a cluster-level infrastructure object and a machine template, which must be of any kind
in the `infrastructure.cluster.x-k8s.io` group (`ValidateInfrastructureManifestBytes`, `manifestvalidate.go`). NVKE's own documentation says `infra`
"is not an infrastructure provider in its own right". It is how a caller brings a provider NVKE has no built-in support for, and it is how the local
test stack supplies mock provider objects. CAPK's `KubevirtCluster` and `KubevirtMachineTemplate` are in that API group.

# How NVKE creates a control plane today {#sec-today}

The sequence below is the flow for a workload cluster on bare metal through a built-in provider (from `docs/operate/infrastructure-providers.md` and
`provision_cluster.go`) [S].

```mermaid
sequenceDiagram
    participant Op as Operator
    participant MP as NVKE controller<br/>(Temporal workflow)
    participant Prov as Infrastructure provider<br/>(bare-metal provider)
    participant Node as Control-plane machine
    Op->>MP: create cluster (API or nvkectl)
    MP->>Prov: Cluster and provider cluster object
    loop each control-plane node
        MP->>Prov: bootstrap Secret, Machine, infra machine (from template)
        Prov->>Node: request the machine, which boots the node image
        Note over Node: SPIRE agent attests the node (by TPM on bare metal)
    end
    MP->>Node: configure kube-vip on the initial node
    MP->>Node: kubeadm init (through nvke-agent, over mTLS)
    MP->>Node: install the CNI and node-local DNS, label namespaces
    MP->>Node: kubeadm join on the other nodes
    MP-->>Op: cluster Ready
```

In words:

1. **Records.** The controller writes the cluster row and an outbox row in one database transaction; a worker starts the Temporal workflow.
2. **CAPI objects.** The workflow creates the `Cluster` and the provider's cluster object. For each node it renders the infra machine from a template,
   builds the bootstrap Secret and applies the `Machine` (`CreateMachine`, `machine.go`).
3. **Machine boots.** The provider obtains a machine and boots the node image with the bootstrap Secret as user data. The image carries `nvke-agent`
   and a SPIRE agent; the SPIRE agent proves the node's identity to the SPIRE server on the management cluster before the node gets join material.
4. **Address.** For a cluster with more than one control-plane node (and for upgrades and replacement) the caller must supply an API-server address
   at creation, called the control-plane VIP; **kube-vip** is configured on the initial node to hold it.
5. **kubeadm.** The controller calls `nvke-agent` on the initial node to run `kubeadm init`, then installs the CNI and node-local DNS. The other nodes
   run `kubeadm join` with a token. kubeadm runs the API server and etcd as static pods of the node's kubelet; NVKE's rendered kubeadm configuration
   uses local etcd, so each control-plane node runs its own etcd member [S]. [The next subsection](#sec-kubeadm) explains where kubeadm runs and what a
   static pod is.
6. **Day two.** Certificate renewal, etcd encryption, key rotation, upgrades and node replacement are further workflows that use the same agent.

Two properties of this design matter for everything that follows [S]:

- **The unit is a node.** A control-plane node is a machine with a full OS, a kubelet and a container runtime; the cluster's control plane is the static
  pods on those nodes. The agent's own interface reflects this: the decision record in PR #2518 counts 14 of the 53 agent RPCs as acting on static pods.
- **The provider supplies only the machine.** Everything after "the machine boots" is NVKE's, and is meant to be identical for every provider.

## Where kubeadm runs, and what a static pod is {#sec-kubeadm}

**A static pod** is a pod that the kubelet runs directly from a manifest file in a directory on its own node (for kubeadm, `/etc/kubernetes/manifests`),
with no scheduler and no API-server request involved. A control plane needs this because the API server has to be running before anything can ask
Kubernetes to run it. The kubelet watches the directory and starts whatever manifests it finds, and once an API server exists it shows read-only "mirror"
copies of them there [I: general Kubernetes behaviour]. An ordinary pod, such as a Deployment's, is an object in an API server that gets scheduled onto a
node.

**kubeadm is a command, not a pod.** It runs once, as a process on the node itself, and exits. What NVKE does, from the agent and controller code [S]:

1. The controller calls the `ExecuteKubeadmInit` RPC (over mTLS) on `nvke-agent`, which runs on the node as `nvke-agent.service`. The RPC returns at
   once; the agent does the rest in a background goroutine and the controller polls the node's status.
2. The controller supplies the kubeadm configuration, rendered in `controller/internal/kubeadmconfig/init.go`: an `InitConfiguration` and
   `ClusterConfiguration` with local etcd and its extra flags (a 16 GB backend quota among them), the pod and service subnets, kubelet memory
   reservations, optional authentication and etcd-encryption settings, and an option to skip kube-proxy.
3. The agent writes that configuration and any prerequisite files to disk (and, if etcd encryption is requested, the encryption config), then runs
   `kubeadm init --config <file> --upload-certs` through a command runner on the node. Without a configuration file it builds the arguments instead: pod
   CIDR, control-plane endpoint and `--upload-certs`.
4. kubeadm generates the certificates and kubeconfigs, writes the static-pod manifests for the API server, controller manager, scheduler and local
   etcd, and starts the kubelet, which runs them through the node's container runtime. kubeadm waits for the control plane to be healthy and exits
   [I: general kubeadm behaviour].
5. When kubeadm exits, the agent parses the join commands out of its output, tightens the kubelet's file modes, installs the CNI (inside the init
   handler or by a separate `InstallCNI` call, depending on the cluster's CNI install mode) and disables kubelet self-registration.
6. For `kubeadm join`, `ExecuteKubeadmJoin` treats the node as a control-plane node if the join string or join configuration contains
   `--control-plane`, runs `kubeadm join` (with a join configuration the controller renders in `kubeadm_join.go`, written to a file, if one is
   supplied), and after a failed join runs `kubeadm reset -f` before retrying.

**The agent also edits static pods itself** [S]. It writes kube-vip as a static pod (`/etc/kubernetes/manifests/kube-vip.yaml`, a credential-less,
active/active BGP configuration) *before* `kubeadm init`, because the other manifests do not exist yet. It patches the `kube-apiserver` manifest in
place, keeping timestamped backups outside the manifests directory so the kubelet does not start a second pod from a backup. For some operations,
such as an etcd defragmentation, it "parks" a manifest by moving it out of the directory so the kubelet stops that pod, then restores it. The decision
record in PR #2518 counts 14 of the agent's 53 RPCs as acting on static pods.

**Where kubeadm runs, in each hosting form**

- **Bare metal:** on the machine's own OS.
- **KubeVirt VM:** inside the VM's guest OS. The infra cluster sees only the `virt-launcher` pod; the static pods belong to the guest's own kubelet and are
  not objects in the infra cluster's API.
- **Kata pod:** inside the pod's container, which acts as the node.
- **Hosted control plane with no kubelet:** there is no node, so no kubeadm and no static pods; the components would run as ordinary pods.

# CAPK: how Cluster API makes a KubeVirt VM {#sec-capk}

CAPK is a Cluster API *infrastructure* provider that makes each CAPI machine a KubeVirt `VirtualMachine`. The VMs can run in the management cluster or in
a different cluster (the **infra cluster**), reached through a kubeconfig Secret (`infraClusterSecretRef`) [S]. Its API, from the source:

| Object | What it describes [S] |
|---|---|
| `KubevirtCluster` | the cluster's infrastructure: the control-plane endpoint, an optional template for the Service that fronts the control-plane nodes (default type `ClusterIP`, so the workload cluster is reachable only inside the infra cluster unless the type is set to `LoadBalancer`), SSH keys, and the infra-cluster kubeconfig |
| `KubevirtMachine` | one VM: a full `VirtualMachine` spec (`virtualMachineTemplate`), a provider ID, and a bootstrap check (how CAPK confirms the guest finished bootstrapping: over SSH by default, or none) |
| `KubevirtMachineTemplate` | the template CAPI copies into a `KubevirtMachine` per node |

How a node comes up with CAPK [S][I]: CAPI hands the bootstrap Secret (cloud-init data) to CAPK; CAPK creates the `VirtualMachine` with that data; KubeVirt
starts a `virt-launcher` pod, which runs libvirt and QEMU, and the guest boots its disk; cloud-init runs; CAPK checks the bootstrap and sets the node's
provider ID. The guest disk is whatever the template says: a container disk (an OCI image carrying the disk file) or a `DataVolume` imported by
KubeVirt's Containerized Data Importer from a URL or PVC (CAPK's FAQ shows both). CAPK's own images are built with the Kubernetes image-builder project.

**What CAPK does not do, per its own FAQ and API [S]:**

- **It does not give a VM a stable address.** The FAQ says anyone using CAPK for long-lived clusters "will suffer" from a VM changing IP on reboot, and
  lists three workarounds: a CNI with stable addresses (kube-ovn, OVN-Kubernetes), a secondary Multus network with static MACs and a DHCP mapping, or
  ephemeral VMs (`runStrategy: Once`).
- **It does not make a VM routable from outside the infra cluster.** By default the VM has a pod IP, and the only built-in front is the control-plane
  `Service` described above.
- **It gives a VM no workload identity.** There is nothing equivalent to a TPM attestation.
- **Guest CNI can collide with the host's.** A workload cluster's CNI running inside VMs on a cluster that has its own CNI needs a tunnelled mode
  (VXLAN) on a non-default port; the FAQ gives Calico, Cilium and Flannel settings.

The second and third bullets are the gaps PR #2403 fills for NVKE's node agent (next section). The first (stable addresses) and the fourth (CNI
collisions) are not addressed in it [?].

# How NVKE would run control-plane nodes as KubeVirt VMs {#sec-nvke-kubevirt}

## The route {#sec-route}

NVKE's own decision record (in PR #2518) describes the KubeVirt form in one sentence of its options list [S]: it "keeps the node agent and the workflows
too, with no change to the agent, and takes the virtual machine template from the caller on the `infra` path"; it adds KubeVirt, and one load-balancer
address per node agent, to the cluster that runs the VMs, and CAPK to the management cluster; the control plane or node pool can choose that its agent
takes its token from a metadata service, which needs TLS/JWT with external mTLS and a metadata sidecar in each VM's pod.

So the route is:

1. install KubeVirt in the infra cluster and CAPK in the management cluster;
2. create the cluster with the `infra` provider, supplying a `KubevirtCluster` and a `KubevirtMachineTemplate` for the control plane (and one per node
   pool);
3. NVKE then does what it always does, with the `KubevirtMachine` as the infra machine (`CreateMachine` renders the supplied template for each node);
4. PR #2403's additions make that work (below).

```mermaid
flowchart TB
  subgraph MC["Management cluster"]
    NV["NVKE controller + Temporal workflows"]
    CAPK["CAPK (infra provider)"]
    SP["SPIRE server"]
    NV -->|"Cluster, Machine, bootstrap Secret,<br/>KubevirtMachine (from the caller's template)"| CAPK
  end
  subgraph IC["Infra cluster (may be the same cluster)"]
    KV["KubeVirt"]
    subgraph POD["virt-launcher pod"]
      subgraph VMN["VM: node image"]
        AG["nvke-agent"]
        KB["kubelet + kubeadm static pods:<br/>API server, etcd, ..."]
      end
    end
    SVC["LoadBalancer Service per VM<br/>(created by NVKE)"]
    SID["ClusterSPIFFEID per VM<br/>(created by NVKE)"]
  end
  CAPK -->|"creates the VirtualMachine"| KV --> POD
  NV -->|"mTLS, at the Service address"| SVC --> AG
  SP -.->|"identity for the VM's pod"| SID
```

## What PR #2403 adds {#sec-pr}

The PR description and code [S] say CAPK "doesn't make a VM routable or give it an identity", so when a node's `Machine` points at a `KubevirtMachine`, the
controller adds three things:

- **Reachability.** It creates a `LoadBalancer` Service (`externalTrafficPolicy: Local`) in the infra cluster in front of the VM's pod, selected by a
  per-node label (`<NVKE label domain>/node-id`) so a reused node name cannot match the previous node's pod. It records the Service's address on the node
  and dials `nvke-agent` there. The machine is not reported ready until the address is assigned. (`kubevirt_spiffe_controller.go`; the controller requeues
  every 15 s while it waits for the load balancer.)
- **Identity.** A new per-control-plane or per-pool option, `nodeIdentity`, is `spireAgent` (the default, today's behaviour) or `metadataService`. A
  `metadataService` node gets no SPIRE agent configuration and no join token; its agent is given a metadata-service URL instead, and the controller creates
  a `ClusterSPIFFEID` that selects the VM's `virt-launcher` pod by CAPK's labels and registers an identity containing the node's UUID, so the token's
  subject maps onto the node record. It requires TLS/JWT with external mTLS, and node-pool validation rejects it otherwise.
- **Cleanup.** A finalizer on the `KubevirtMachine` deletes the Service and the `ClusterSPIFFEID` when the machine is deleted, because they live in
  another cluster and no owner reference can reach them. A new nullable `nodes.capi` database column records the classification (additive migration).

Everything else is unchanged: the node image, `nvke-agent`, `kubeadm init` and `join`, kube-vip, the CNI install and the day-two workflows [S].

## What a control-plane node looks like end to end {#sec-e2e}

Putting the pieces together [S][I]: the operator creates the cluster with `infra` and a KubeVirt template; NVKE creates the objects as in the bare-metal
flow; CAPK creates a VM per control-plane node; the VM boots the NVKE node image, which starts `nvke-agent`; NVKE creates the per-VM Service and
`ClusterSPIFFEID`, waits for the address, and, once the agent answers, runs `kubeadm init` on the first VM and `join` on the others. The control plane is
the kubeadm static pods inside the VMs, run by each guest's own kubelet: the infra cluster sees only the `virt-launcher` pods. The API-server address
given at creation is held by kube-vip as before (but see the open questions under [viability](#sec-viability)).

# Other hosting options NVKE's own documents name {#sec-others}

NVKE's architecture ADR (proposed) lists "potential hosting models" for a control-plane provider: infrastructure machines that join the workload cluster
as control-plane nodes (the model above and today's bare-metal flow), "backing infrastructure managed privately by the provider", and "hosted control
planes" [S]. The decision record in PR #2518 compares ways to give NVKE control-plane nodes when the host cluster has no VM operator [S]. It lists five
options and marks one as "chosen". Read "chosen" narrowly: it is the option that record's author picked to **build first, as an experiment**. The
record's status is "proposed", it calls the provider "an experiment" and "not a supported way to host a control plane", and **PR #2518 was closed on
2026-12-04** (it was a draft; I found no stated reason in its comments [?]).

| Option | What it means | Why it was or was not picked, per the record |
|---|---|---|
| **A node as a Kata pod** (chosen) | A new provider starts one Kata pod per control-plane node. The pod runs a node image with systemd, containerd, the kubelet and `nvke-agent`; its container is privileged, but the privilege stays inside the Kata guest. kubeadm runs inside it as on bare metal. | Keeps the node agent and the workflows and adds no VM operator to the host cluster. In this form NVKE configures no kube-vip: the caller supplies an endpoint address that forwards to the ready API servers. |
| **A node as a KubeVirt VM** (through CAPK) | As described above | Also keeps the agent and workflows, with no change to the agent. It adds KubeVirt, one load-balancer address per node agent and CAPK to the management cluster. The record says both forms can exist side by side on the `infra` path and that it "does not say yet which cluster takes which form". |
| **A hosted control plane with no kubelet** | The API server and the other components run as ordinary pods; there is no node, kubelet or static pod. | "Has the smallest guest, but needs new agent code for the RPCs that act on static pods and gives NVKE a second lifecycle." |
| **Pods that exist before the request** (the provisioned provider) | Pods are created in advance and NVKE adopts them. | Made a cluster in the lab with no change to NVKE, but NVKE cannot delete that cluster, replace a node or roll out. |
| **A LoadBalancer address per pod as the node address** | Each pod is reached through a Service address. | Pod traffic between the control-plane nodes failed in 6 of 6 directions, and etcd needed two special settings. |

# Viability of the integration {#sec-viability}

This section is the analysis the rest of the document supports. Items tagged [S] are read in the sources, [I] are inference, and [?] are open.

## What carries over unchanged {#sec-carry}

- **The orchestration.** NVKE's controller, workflows and `nvke-agent` treat a control-plane node as a machine and do not care how it was made. A
  KubeVirt VM running the NVKE node image fits that model, and the decision record says the KubeVirt form needs "no change to the agent" [S].
- **A route that needs no new provider code.** The `infra` provider already accepts CAPK's `KubevirtCluster` and `KubevirtMachineTemplate` from the
  caller [S].
- **The identity and reachability work exists as a proposal.** PR #2403 supplies the per-VM Service and SPIFFE registration, and a way for an agent to
  authenticate from a metadata service [S].

## What is open {#sec-open}

- **Maturity.** The PR is open and has not been deployed end to end by its author. CAPK's own API is `v1alpha1` [S].
- **How much KubeVirt-specific code NVKE should carry.** A reviewer's general comment on the PR: branching "all over the place to treat kube-virt VMs
  differently than other types of Machines is not good ... the nvke-controller code should not need to know if the infra provider is kube-virt or not",
  and "kube-virt is not a first class citizen in the nvke-controller". The author agreed to move some of it behind configuration (which is why
  `nodeIdentity` exists). The end state the discussion points at is provider-neutral ways to say how a machine is reached and how it proves who it is
  [S]; whether that lands is open.
- **One load-balancer address per VM.** The author says this "is fine for a handful of control plane VMs, but it won't scale to many VM nodes and needs a
  pool sized for them. Open to alternatives" [S].
- **The control-plane VIP inside a VM** [?]. NVKE holds the API-server address with kube-vip on the control-plane nodes, which the agent runs as a static
  pod in a credential-less, active/active BGP configuration [S]. (The Kata-pod form configures no kube-vip and takes a caller-supplied endpoint instead
  [S].) Whether that works for a guest whose network is a KubeVirt pod interface, or what replaces it, is not addressed in the PR's files that I read.
- **Node image to VM disk** [?]. NVKE builds a QCOW2 image for bare metal. Turning it into a container disk or a `DataVolume` for KubeVirt is not part of
  the PR.
- **Address stability and CNI interplay** [S, applicability ?]. CAPK's FAQ warns about VM addresses changing on reboot and about guest/host CNI
  collisions (above). The PR's files do not mention them.
- **Timing and footprint** [?]. Neither NVKE's documents nor the PR give memory, startup or replacement times for a KubeVirt control-plane node.

## Dependencies and risks {#sec-risks}

- **An unmerged upstream change** [S]. The reachability and identity pieces live in one open PR, and a maintainer has objected to their current shape. The
  route works without it only if the caller solves reachability and identity another way [I].
- **Two lifecycles** [S]. The decision record names "a second lifecycle" as the cost of a hosted control plane with no kubelet. The KubeVirt form avoids
  that, because it stays node-shaped, but it adds a VM platform to operate (KubeVirt's components and CRDs) [I].
- **Networking, not orchestration, is the weak point** [I]. Of the open items, the VIP, address stability, CNI interplay and the per-VM load balancer
  are all about how a guest sits on the infra cluster's network; the agent and workflow side is the part the sources say is unchanged.

## Checks that would settle it, in order {#sec-checks}

These are suggestions [I]; each turns a [?] above into a measured result.

1. Boot the NVKE node image as a KubeVirt VM through CAPK, with a test infra cluster, and run `kubeadm init` and `join` through `nvke-agent`. This tests
   the image-to-disk step and the guest's networking together.
2. Decide the API-server address for a VM-hosted control plane: kube-vip as today, or a caller-supplied endpoint as in the Kata-pod form.
3. Reboot a control-plane VM and see what happens to its address and to the etcd member.
4. Measure memory, time to Ready and replacement time for a full-node VM, since none are published.
5. Re-check the PR's review state before building on it.

# Appendix: terminology {#app-terms}

- **Management cluster / workload cluster:** the cluster that runs NVKE, and a cluster that NVKE creates for a user.
- **Infra cluster:** the cluster where CAPK creates the VMs; it can be the management cluster or another one.
- **`infra` provider:** NVKE's generic route; the caller supplies Cluster API infrastructure manifests instead of NVKE building them.
- **Control-plane node:** here, a machine (or VM) running a kubelet with the API server, controller manager, scheduler and etcd as static pods.
- **Static pod:** a pod the kubelet runs directly from a manifest file on its own node, with no scheduler or API-server request involved.
- **kubeadm:** a command that bootstraps a Kubernetes node. It runs once on the node, writes certificates and the static-pod manifests, and exits.
- **`nvke-agent`:** the gRPC agent in the node image that runs `kubeadm` and other node operations for the controller.
- **kube-vip:** a static pod that holds the cluster's API-server address on the control-plane nodes.
- **SPIRE / SPIFFE ID:** the workload-identity system NVKE uses for node attestation; a `ClusterSPIFFEID` registers an identity for pods matching a
  selector.
- **CAPK:** Cluster API Provider for KubeVirt.
- **`virt-launcher`:** the pod KubeVirt creates around each VM; it runs libvirt and QEMU.
