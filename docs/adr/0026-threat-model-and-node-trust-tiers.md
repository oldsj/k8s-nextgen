---
status: accepted
---

# Nodes have a trust tier and a lifecycle, and placement policy sets a minimum tier

Laptops, spot machines and self-managed machines whose operators have root all join as nodes, and no choice of transport or credential limits a node with root to less than the workloads placed on it ([research/networking.md](../research/networking.md), section 3). What is placed on which node is the real control, so it is stated as a property of each node and a rule in each tenant's policy. Each node has a trust tier: **Attested** (the managed image, with a TPM-backed identity and proof of what it booted), **Managed** (the managed image, no TPM), **Self-managed** (the operator has root) or **Personal device** (a laptop or desktop). Separately, each node has a lifecycle: **Stable**, **Spot** (may be reclaimed at any time) or **Intermittent** (comes and goes, like a laptop that sleeps). Spot is not a trust level: a spot machine in AWS is Managed or Attested with a Spot lifecycle, and a laptop is a Personal device with an Intermittent lifecycle. A tenant's placement policy states a minimum tier. The cluster's default minimum is set when it is created, from the tier of the nodes it starts with, ignoring personal devices, so a homelab of self-managed machines works without configuration; adding nodes never lowers it. Personal devices run only tenants that explicitly allow them, typically a development tenant.

## Who can reach what

| Attacker | What it can reach | What limits it |
|---|---|---|
| Passive or active on the underlay | Nothing in the clear. Recorded traffic stays confidential if either Curve25519 or the hybrid P-384 + ML-KEM-1024 exchange holds ([ADR 0027](0027-mesh-transport.md)) | Mesh encryption and the post-quantum preshared key |
| Malicious tenant workload, no escape | Only its declared dependencies and declared external destinations. It cannot forge a source address, because its node sets it and the receiver checks it against the address table | Sandbox or microVM isolation, declared dependencies, the receiver's check. Hardware side channels are covered only by dedicated machines |
| Root on a node (a self-managed operator, or an escape from a sandbox) | Every instance placed on that node: its plaintext, its volumes, the credentials issued for it, and its address. It learns only the peers those placements need | Placement policy's minimum tier. A node can obtain addresses and credentials only for instances placed on it. Need-to-know peering |
| Root on the node an instance has just left | The moved instance's address, until every peer has the new route | Routes are pushed only to the nodes that hold one, so few must update |
| Stolen or compromised laptop | What root on a node can reach, limited to tenants that allow Personal devices. Cached peer endpoints and public keys | No offline secret cache, because it is not Attested. Being a mesh node grants nothing at the gateway. Removing the node from its peers' tables revokes it |
| Compromised control plane | Everything: it issues identities and decides placements | Nothing in this design. A separate cluster is the boundary |

## Considered Options

- **A fixed default minimum of Managed.** Rejected: a homelab of self-managed machines would run nothing until someone changed the setting.

- **All nodes equal.** Rejected: a laptop or a self-managed machine would receive any tenant's workloads, and a tenant could not tell where its plaintext lives.
- **Spot as a tier between Managed and Self-managed.** Rejected: whether a machine may leave and who controls its software are different questions, and folding them together put cloud spot machines beside laptops.
- **Personal devices allowed by default.** Rejected: a laptop is the node most likely to be lost, and a tenant that has not thought about it should not find its workloads there.

## Consequences

- Attested is proven by the TPM when a machine is admitted. The other tiers are declared when it is admitted, by the provisioning machine provider or by the person who approves the adoption. A node can always be treated as a lower tier than it qualifies for, and it cannot raise its own tier.
- The offline secret cache is held only on Attested nodes. The term hardware-keyed node is retired in favor of the Attested tier.
- Placement policy states a minimum tier per tenant, inherited down the tenant tree. Whether a node is bare metal or a virtual machine is a separate fact the node reports, and policy can require bare metal independently of the tier.
- Spot and Intermittent nodes receive only work that opts in. A node away under either lifecycle is away, not failed.
- GPU nodes start as self-managed ([design](../design.md), Devices), so a tenant that needs GPUs before the managed image supports them must accept the Self-managed tier.
- The first build runs on one self-managed node and has no placement policy. The default minimum tier applies once policy exists; for a cluster of self-managed nodes it is Self-managed.
- This refines [ADR 0014](0014-managed-and-self-managed-nodes.md): a node's mode, Managed or Self-managed, is one input to its tier.
