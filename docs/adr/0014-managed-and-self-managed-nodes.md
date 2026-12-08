---
status: accepted
---

# Nodes are managed or self-managed; the managed image is one process on a kernel, with a supported-hardware list

The design wants a tightly integrated node operating system, but writing one from nothing would consume the project, and on real hardware a kernel is only part of the work: firmware, device handling, networking and each platform's boot process are normally done by a distribution. A node therefore runs in one of two modes. A managed node boots the official image, a kernel plus the node agent as its only userland, which supports a short named list of hardware starting with virtual machines, where the hardware is uniform and simple. A self-managed node runs the same agent as a binary on a stock Linux the operator maintains, with immutability and upgrades left to them.

## Considered Options

- **An image with systemd underneath and the agent as its only service.** Rejected as the target shape: "nothing else runs here" would be a property of what is in the image, not of the architecture. Its tooling remains the fallback if supporting a hardware platform in the one-process image becomes too costly.
- **Talos as the base.** Rejected: two APIs, two certificate authorities and two configuration stores per node, against one store and one API.
- **Managed only.** Rejected: hardware outside the list could not join at all.

## Consequences

- Kernel builds, firmware and hardware handling for every platform on the supported list are this project's work for as long as the platform stays on it.
- Guarantees that depend on the image (immutability, atomic upgrade, verified boot) hold only on managed nodes, so policy has to be able to require them.
- Two modes exist to test, though both run the same agent.

## Note

A node's mode is one input to its trust tier (Attested, Managed, Self-managed or Personal device), which tenant placement policy uses. See [ADR 0026](0026-threat-model-and-node-trust-tiers.md).
