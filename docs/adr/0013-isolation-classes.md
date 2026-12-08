---
status: proposed
---

# Every instance is isolated, in one of a closed set of classes; the Sandbox class is built first

Every instance runs in one of two isolation classes, with fixed abilities that the plan states at declaration, following the same pattern as volume classes:

- **Sandbox**: a user-space kernel in front of the node's kernel, gVisor's `runsc`. It needs no hardware virtualization.
- **MicroVM**: a separate kernel per instance, in Firecracker or Cloud Hypervisor. It needs hardware virtualization on the node. As of December 2026 that excludes ARM VMs on the three large clouds, GPU instance families on AWS and some smaller providers, while bare-metal machines (ARM boards included) and most Intel cloud VMs provide it.

There is no plain-container class, in the first build or later. A first build on plain containers would let workloads come to depend on a shared kernel the design never offers, and the change to real isolation would then break them. The first build runs instances in the Sandbox class, because gVisor runs on any Linux machine, including a Linux VM on a Mac. The MicroVM class is built next and becomes the default on nodes that provide it. A tenant's policy can require the MicroVM class. The facts about both classes are in [research/isolation-without-kvm.md](../research/isolation-without-kvm.md).

## Considered Options

- **Require hardware virtualization on every node, with one class.** Rejected: it shuts out ARM and GPU nodes on rented clouds, and adding a class later would change the model.
- **Plain containers first, isolation added later.** Rejected: compatibility, performance and what a workload may ask of the kernel would all be learned against a boundary that is later taken away, and tenancy would mean nothing until then.
- **MicroVMs first.** Rejected for the first build: they need KVM, which a Linux VM on a Mac, ARM cloud VMs and several cloud machine types do not offer.
- **A plain-container class kept for trusted first-party workloads.** Rejected: every tenant boundary would then depend on placement alone, and the closed set of classes would grow a member with no isolation to state.

## Consequences

- Every instance is isolated from its node by at least a user-space kernel, so "hard isolation by default" holds on every node. A separate kernel per instance holds only on nodes that provide the MicroVM class, and a tenant that needs it says so in policy.
- The Sandbox class can snapshot, restore on another node with matching CPU features, clone and scale to zero, with resume in seconds. It cannot move live: a move is stop, copy and restore, and every open connection is reset. On clouds where it is what most nodes offer, live moves are the exception.
- The first build inherits gVisor's limits: a subset of Linux system calls, no privileged containers, raw block devices or kernel parameters, and a cost for workloads heavy in system calls, small file operations or networking. Each limit a workload hits needs a diagnosis from the start.
- Portable volumes reach a Sandbox instance as a filesystem mounted on the host and passed into the sandbox, since gVisor has no block devices ([ADR 0019](0019-portable-volumes-fencing-and-replication.md)).
- The isolation class field has one working value, Sandbox, in the first build.
- Helpers run inside their instance's sandbox, and so does the per-tenant L7 proxy ([ADR 0023](0023-networking.md)). Both rely on a sandbox always existing.
- The project depends on one upstream, gVisor, for the class every node can offer.
