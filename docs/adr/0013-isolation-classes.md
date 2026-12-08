---
status: accepted
---

# Isolation comes in a closed set of classes; the sandbox class is built first and the microVM class next

MicroVMs need hardware virtualization on the node. As of December 2026 that excludes ARM VMs on the three large clouds, GPU instance families on AWS, and some smaller providers, while bare-metal machines (ARM boards included) and most Intel cloud VMs provide it. An instance therefore has an isolation class from a closed set, MicroVM or Sandbox, with fixed abilities that the plan states at declaration, following the same pattern as volume classes. There is no plain-container class ([ADR 0024](0024-no-unsandboxed-workloads.md)). The first build runs instances in the sandbox class, which needs no KVM, and the microVM class is built next. A tenant's policy can require the microVM class.

## Considered Options

- **Require hardware virtualization on every node, with one class.** Rejected: it shuts out ARM and GPU nodes on rented clouds, and adding a class later would change the model.

## Consequences

- Every instance is sandboxed, but a separate kernel per instance is true only on nodes that provide the microVM class. A tenant that needs it must say so in policy.
- The sandbox class can snapshot, restore, clone and scale to zero, but cannot move live. If it is what most cloud users get, live moves become the exception there.
