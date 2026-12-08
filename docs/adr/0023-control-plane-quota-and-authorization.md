---
status: accepted
---

# Control-plane resources are quota, and every request is authorized against the tenant tree

Kubernetes added fairness to its API server late, after a few clients could crowd out the rest and a single heavy list could take the control plane down ([research/k8s-lessons.md](../research/k8s-lessons.md), lesson 3.2). Here fairness is part of the model from the first build. The control plane's own resources are quota, inherited down the tenant tree like compute: write rate and changeset size, with a fair queue per tenant in front of the store's single writer; query cost, with an estimate before a query runs, row and time limits and a budget per tenant, and reads served from snapshots so they never hold up writes; evaluation of controllers and derivations, by CEL cost estimates and WASM fuel; subscription counts; and history and observation storage and write rate. Authorization follows the same tree: roles are granted on tenants and inherited by their children. Because SQL is the API ([ADR 0012](0012-sql-over-a-logical-schema.md)), every query is filtered to the tenants the actor may read. SQLite has no row-level security, so the filtering is done by the server's query layer, which already translates the logical schema to the physical one.

## Considered Options

- **Global rate limits now, fairness later.** Rejected: once tenants share a control plane without budgets, adding them breaks whoever was using more than their share, and Kubernetes' history shows the retrofit is slow.
- **Authorization per object after the query runs.** Rejected: it leaks counts and timing, and it reads rows only to throw them away.

## Consequences

- The first build carries the tenant on every request, an authorization hook (with a single admin role behind it), metering hooks on every resource listed above, and a simple fair write queue. Real budgets come later, set on the tenant tree.
- Every query plan passes through the query layer's tenant filter, so the translation layer of ADR 0012 is also a security boundary and is tested as one.
- A tenant whose load does not fit shared budgets can move to a nested control plane ([ADR 0022](0022-nested-control-planes.md)).
- Open: what a role contains, whether a fixed set of roles or permissions per kind and operation, is not decided.
- Open: an agent acting on someone's behalf ([ADR 0015](0015-agent-native.md)) needs delegation: a change has to show both the agent and the person it acts for. How delegation is granted and how it limits the agent are not decided.
