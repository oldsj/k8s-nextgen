---
status: proposed
---

# Nodes are managed or self-managed, and each has a trust tier and a lifecycle

The design wants a tightly integrated node operating system, but writing one from nothing would consume the project, and on real hardware a kernel is only part of the work: firmware, device handling, networking and each platform's boot process are normally done by a distribution. A node therefore runs in one of two modes. A **managed** node boots the official image, a kernel plus the node agent as its only userland, which supports a short named list of hardware starting with virtual machines, where the hardware is uniform and simple. A **self-managed** node runs the same agent as a binary on a stock Linux the operator maintains, with immutability and upgrades left to them.

Laptops, spot machines and self-managed machines whose operators have root all join as nodes, and no choice of transport or credential limits a node with root to less than the workloads placed on it ([research/networking.md](../research/networking.md), section 3). What is placed on which node is the real control, so it is stated as a property of each node and a rule in each tenant's policy:

- **Trust tier**: **Attested** (the managed image, with a TPM-backed identity and proof of what it booted), **Managed** (the managed image, no TPM), **Self-managed** (the operator has root) or **Personal device** (a laptop or desktop). A node's mode is one input to its tier.
- **Lifecycle**: **Stable**, **Spot** (may be reclaimed at any time) or **Intermittent** (comes and goes, like a laptop that sleeps). Spot is not a trust level: a spot machine in AWS is Managed or Attested with a Spot lifecycle, and a laptop is a Personal device with an Intermittent lifecycle.
- **A tenant's placement policy states a minimum tier.** The cluster's default minimum is set when it is created, from the tier of the nodes it starts with, ignoring personal devices, so a homelab of self-managed machines works without configuration. Adding nodes never lowers it. Personal devices run only tenants that explicitly allow them, typically a development tenant.

## Who can reach what

| Attacker | What it can reach | What limits it |
|---|---|---|
| Passive or active on the underlay | Nothing in the clear. Between Managed and Attested nodes, recorded traffic stays confidential if either Curve25519 or the hybrid P-384 + ML-KEM-1024 exchange holds. On other nodes the exchange runs by default, but traffic can flow before it completes, under Curve25519 alone, and whether it can be turned off there is open ([ADR 0024](0024-mesh-transport.md)) | Mesh encryption and the post-quantum preshared key |
| Malicious tenant workload, no escape | Only its declared dependencies and declared external destinations. It cannot forge a source address: its node drops anything from its interface that does not carry its own address, and the receiving node checks the address against the instances placed on the sending node | Sandbox or microVM isolation, declared dependencies, the sending node's check by interface and the receiver's check ([ADR 0023](0023-networking.md)). Hardware side channels are covered only by dedicated machines |
| Malicious tenant through the API | The control plane's own resources, through the code and queries a tenant may submit: kinds, CEL, SQL, derivations and WASM controller modules | Control-plane quota ([ADR 0022](0022-control-plane-quota-and-authorization.md)): CEL cost limits, WASM fuel, query budgets, and the tenant filter on every query. Tenant SQL runs in worker processes outside the control plane, under operating-system limits. Whether tenant controllers and derivations run out of process too is open |
| Root on a node (a self-managed operator, or an escape from a sandbox) | Every instance placed on that node: its plaintext, its volumes, the credentials issued for it, and its address. It learns only the peers those placements need. Fencing is no defence against it: no write carries an epoch, so root can force the copy of a volume held there writable, and DRBD accepts it ([ADR 0019](0019-portable-volumes-fencing-and-replication.md)) | Placement policy's minimum tier. A node can obtain addresses and credentials only for instances placed on it. Need-to-know peering |
| Root on the node an instance has just left | The moved instance's address, until every peer has the new route | Routes are pushed only to the nodes that hold one, so few must update |
| Stolen or compromised laptop | What root on a node can reach, limited to tenants that allow Personal devices. Cached peer endpoints and public keys | No offline secret cache, because it is not Attested. Being a mesh node grants nothing at the gateway. Removing the node from its peers' tables revokes it |
| Compromised control plane | Everything: it issues identities and decides placements | Nothing in this design. A separate cluster is the boundary |

## Considered Options

- **An image with systemd underneath and the agent as its only service.** Rejected as the target shape: "nothing else runs here" would be a property of what is in the image, not of the architecture. Its tooling remains the fallback if supporting a hardware platform in the one-process image becomes too costly.
- **Talos as the base.** Rejected: two APIs, two certificate authorities and two configuration stores per node, against one store and one API.
- **Managed only.** Rejected: hardware outside the list could not join at all.
- **All nodes equal.** Rejected: a laptop or a self-managed machine would receive any tenant's workloads, and a tenant could not tell where its plaintext lives.
- **Spot as a tier between Managed and Self-managed.** Rejected: whether a machine may leave and who controls its software are different questions, and folding them together puts cloud spot machines beside laptops.
- **A fixed default minimum of Managed.** Rejected: a homelab of self-managed machines would run nothing until someone changed the setting.
- **Personal devices allowed by default.** Rejected: a laptop is the node most likely to be lost, and a tenant that has not thought about it should not find its workloads there.

## Consequences

- Kernel builds, firmware and hardware handling for every platform on the supported list are this project's work for as long as the platform stays on it.
- Guarantees that depend on the image (immutability, atomic upgrade, verified boot) hold only on managed nodes, so policy has to be able to require them. Two modes exist to test, though both run the same agent.
- Attested is proven by the TPM when a machine is admitted. The other tiers are declared when it is admitted, by the provisioning machine provider or by the person who approves the adoption. A node can always be treated as a lower tier than it qualifies for, and it cannot raise its own tier.
- The offline secret cache is held only on Attested nodes.
- Placement policy states a minimum tier per tenant, inherited down the tenant tree. It covers every copy of a tenant's state, not only its running instances: volume replicas, memory images, forks and the gateway that terminates its traffic. Whether a node is bare metal or a virtual machine is a separate fact the node reports, and policy can require bare metal independently of the tier.
- Spot and Intermittent nodes receive only work that opts in. A node away under either lifecycle is away, not failed.
- GPU nodes start as self-managed, so a tenant that needs GPUs before the managed image supports them must accept the Self-managed tier.
- The control plane orders each node's sessions, and the order survives a control-plane restart, so a replaced session cannot open again and have its reports count. The order is kept in the log, as the node's current agent incarnation ([ADR 0028](0028-evidence-outcomes-and-watches.md)).
- On a self-managed node the agent changes the machine it runs on. On one VM it turned on IPv6 forwarding, added its own nftables table and an interface holding the node's address in the cluster prefix ([ADR 0023](0023-networking.md)), and created a cgroup per instance with swap off ([ADR 0013](0013-isolation-classes.md)). It needed no CNI plugin. The machine's own IPv6 kept working, but on that VM the kernel was already ignoring router advertisements, so whether turning on forwarding disturbs a machine that relies on them is untested ([research/spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- The first build runs on one self-managed node and has no placement policy.
- A second agent under a node's name waits. Its session is refused while the node's current session is live, and it takes over only after that session expires: 3.0 to 3.2 s in the first build, with the expiry scaled down tenfold. An agent whose incarnation was replaced is told to stop its instances when it next connects. Cost: a reinstalled machine with the same name waits until the old session expires, and no command yet removes a node's record. Letting the newcomer take over at once would run two copies until the old agent learned, up to 20 s in the prototype, with fencing covering only their Portable volumes ([research/spike-tracer-bullet.md](../research/spike-tracer-bullet.md); [ADR 0019](0019-portable-volumes-fencing-and-replication.md)), and would need a limit on takeovers.

## Open

- **What detects two agents with one recorded incarnation.** Two agents from a cloned machine or a copied state directory carry the same incarnation and token. Both were welcomed and kept replacing each other's session, losing 20 restarts in about 2 s ([REPORT-stage2.md](../../experiments/first-build/verify/REPORT-stage2.md), finding 4). Refusing a second session does not catch it, and admitting a node by its key covers a copied key no better, by inference: detecting a clone needs something the copy cannot carry.
