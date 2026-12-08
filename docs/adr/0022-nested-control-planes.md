---
status: proposed
---

# A tenant can run a nested control plane, joined by peering

Kubernetes' experience is that a namespace is not a tenant, and that a virtual control plane per tenant on shared nodes is the pattern that works ([research/k8s-lessons.md](../research/k8s-lessons.md), lesson 9.1). Its main reason is that CRDs are cluster-global, so two tenants cannot run different versions of one type. Here kinds belong to tenants and are visible only in their subtree, which removes that reason, so tenant-scoped kinds stay the default. Some needs remain that only a separate control plane meets: developing and upgrading the platform itself, throwaway end-to-end environments, and tenants too heavy for a shared control plane's budgets ([ADR 0023](0023-control-plane-quota-and-authorization.md)). A tenant can therefore run a nested cluster: the same binary run as workloads on the parent's nodes, with its own store, version and controllers. It is joined to the parent through the existing peering and offers ([ADR 0005](0005-no-hub-above-clusters.md)), and it gets capacity from the parent the way a cluster gets machines from a machine provider.

## Considered Options

- **A virtual control plane for every tenant, with a small root that only hands out capacity** (a microkernel shape). Rejected: a larger and riskier design, every reference between teams crosses a control-plane boundary, and the single-transaction guarantees that are the center of the design would stop at each tenant.
- **No nested control planes, only tenant-scoped kinds.** Rejected: the platform could not be developed or upgraded against real state without a second full cluster, and a tenant too heavy for shared budgets would have nowhere to go but a separate cluster.

## Consequences

- Tenant separation has a fourth level, nested cluster, which separates the control plane and not the machines. It can be combined with dedicated machines.
- A tenant's history can be forked at a revision into a nested control plane running a new build, and the plans and decisions of the two compared. Seed migrations and upgrades ([ADR 0021](0021-upgrades-expand-finalize-contract.md)) can be rehearsed this way before they reach the parent, and a pull request to the platform can get its own preview.
- References between a nested cluster and its parent lose single-transaction guarantees and behave like references across a peering: offered, declared on both sides and shown in each plan.
- Explain does not cross from one control plane to another. A cause in the parent shows in the nested cluster as an observation of its capacity, not as a link in its chain.
- Scheduling has two levels: the parent places the nested cluster's nodes, and the nested scheduler places instances on them.
- Each nested cluster is another control plane to upgrade and back up. It may run a different version from its parent, so what joins them, capacity and peering, has to stay compatible across versions.
- The parent is not a hub above the nested cluster. It supplies machines and holds no state of the nested cluster's.
