---
status: accepted
---

# No instance runs unsandboxed; the sandbox class is built first

Every instance runs in the Sandbox class, a user-space kernel in front of the node's kernel in the style of gVisor's `runsc`, or in the MicroVM class. There is no plain-container isolation class, in the first build or later. A first build on plain containers would let workloads come to depend on a shared kernel the design never offers, and the change to real isolation would then break them. The first build runs instances in the Sandbox class, because gVisor needs no KVM and runs on any Linux machine, including a Linux VM on a Mac. The MicroVM class (Firecracker or Cloud Hypervisor) follows soon after. This reverses an edit made earlier on 2026-12-07 that made plain containers the first build. The facts about both classes are in [research/isolation-without-kvm.md](../research/isolation-without-kvm.md).

## Considered Options

- **Plain containers first, isolation added later** (the earlier edit). Rejected: compatibility, performance and what a workload may ask of the kernel would all be learned against a boundary that is later taken away, and tenancy would mean nothing until then.
- **MicroVMs first.** Rejected for the first build: they need KVM, which a Linux VM on a Mac, ARM cloud VMs and several cloud machine types do not offer. They are the next class built.
- **A plain-container class kept for trusted first-party workloads.** Rejected: every tenant boundary would then depend on placement alone, and the closed set of classes would grow a member with no isolation to state.

## Consequences

- Every instance is isolated from its node by at least a user-space kernel, so "hard isolation by default" holds on every node. The MicroVM class adds a separate kernel and live moves, and the plan states the difference.
- The first build inherits gVisor's limits: a subset of Linux system calls, no privileged containers, raw block devices or kernel parameters, and a cost for workloads heavy in system calls, small file operations or networking. Each limit a workload hits needs a diagnosis from the start.
- The isolation class field has one working value, Sandbox, in the first build. MicroVM becomes the default on nodes that provide it once it is built.
- Live moves are not in the first build. A move in the Sandbox class is stop, copy and restore, and every open connection is reset.
- Helpers run inside their instance's sandbox, and so does the per-tenant L7 proxy ([ADR 0025](0025-networking.md)). Both rely on a sandbox always existing.
- The project depends on one upstream, gVisor, for the class every node can offer.
- [ADR 0013](0013-isolation-classes.md) is amended: the sandbox class is built first and the microVM class next.
