---
status: proposed
---

# Control-plane resources are quota, and every request is authorized against the tenant tree

Kubernetes added fairness to its API server late, after a few clients could crowd out the rest and a single heavy list could take the control plane down ([research/k8s-lessons.md](../research/k8s-lessons.md), lesson 3.2). Here fairness is part of the model from the first build. The control plane's own resources are quota, inherited down the tenant tree like compute: write rate and changeset size, with a fair queue per tenant in front of the store's single writer; query cost, with an estimate before a query runs, row, byte and time limits on each query and a budget per tenant, and reads served away from the writer's file so they never hold up writes; evaluation of controllers and derivations, by CEL cost estimates and WASM fuel; subscription counts; and history and observation storage and write rate. Authorization follows the same tree: roles are granted on tenants and inherited by their children. Because SQL is the API ([ADR 0012](0012-sql-over-a-logical-schema.md)), every query is filtered to the tenants the actor may read. SQLite has no row-level security, so the filtering is done by the server: tenants write a restricted subset of SELECT, and the server compiles it into SQL over relations that each check the tenant of every revision they return ([ADR 0012](0012-sql-over-a-logical-schema.md)).

A query engine cannot be its own limit. Inside one process, one call to a built-in SQLite function never checks the interrupt and ran 6.7 s past a 200 ms deadline, and SQLite's heap limit is per process, so one tenant's queries made another tenant's fail for lack of memory ([spike-query-security.md](../research/spike-query-security.md)). The decision for tenant queries:

- **Tenant queries run in worker processes outside the control plane.** Each runs under operating-system limits (a cgroup per worker with a memory limit and no swap, CPU per tenant, a process count) and is killed at its deadline plus a small margin. SQLite's own limits stay as the first, graceful line, not the bound. Killing a worker also releases its snapshot, which bounds how long a query can hold back the store's checkpoints.
- **Only functions whose cost is linear in a capped input.** Text lengths are capped, and functions that can amplify their input, such as `replace`, `printf`, `trim`, `instr` and `glob`, are not offered.
- **Query admission is per tenant.** There is a cap per tenant, a cap in total, and a queue that serves the waiting tenant with the fewest running queries first. A query is charged to the tenant the actor authenticated as, never to a tenant it holds a grant on: charging an actor's grant let one tenant spend another's budget, cutting that tenant from 605 queries to 48 in the same time.
- **Tenant queries never read the writer's file,** and each result names the time its data is from ([ADR 0009](0009-sqlite-under-raft-in-process.md)).

## Considered Options

- **Global rate limits now, fairness later.** Rejected: once tenants share a control plane without budgets, adding them breaks whoever was using more than their share, and Kubernetes' history shows the retrofit is slow.
- **Authorization per object after the query runs.** Rejected: it leaks counts and timing, and it reads rows only to throw them away.
- **Tenant queries inside the control-plane process, bounded by SQLite's interrupt and heap limit.** Rejected: see above. Neither bound holds against a single function call or another tenant's memory use.

## Consequences

- The first build carries the tenant on every request, an authorization hook (with a single admin role behind it), metering hooks on every resource listed above, and a simple fair write queue. Real budgets come later, set on the tenant tree.
- Every query plan passes through the query layer's tenant filter, so the translation layer of ADR 0012 is also a security boundary and is tested as one.
- Decisions are proposals and pass the same admission, quota and fair queue as changesets ([ADR 0003](0003-declared-decisions-and-observed.md), [ADR 0027](0027-admission-and-idempotent-requests.md)). The fair queue orders writes by rate and reserves no quota, so a controller that grows into free headroom can take quota an approved plan needs. Whether quota is charged when declared objects are admitted is open in ADR 0027.
- With worker processes the per-query budget holds; the per-tenant budget does not yet. On one Linux VM: a kill landed up to 31 to 49 ms past the deadline with 8 tenants at their cap, within a 50 ms target only because the margin is 30 ms (up to 92 ms with a process per query); a light tenant's short queries waited behind deadline-length ones, p99 147, 199 and 492 ms with 8, 16 and 32 tenants at their cap; idle workers were never retired and kept the snapshots they last read open; and the supervisor's CPU for small queries and for decoding rows, about one and two CPUs, was charged to no tenant. Each of these needs a mechanism before tenants share a store at scale.
- A revoked grant keeps working for as long as the data queries read lags the store (about a second with a copy refreshed every second), plus any query already running. That lag is the revocation bound unless grants are resolved from the live store.
- A tenant whose load does not fit shared budgets can move to a nested cluster ([ADR 0021](0021-nested-clusters.md)).

## Open

- **What a role contains:** a fixed set of roles, or permissions per kind and operation.
- **Delegation.** An agent acting on someone's behalf ([ADR 0015](0015-agent-native.md)) needs it: a change has to show both the agent and the person it acts for. How delegation is granted and how it limits the agent are not decided.
- **A process per query, or a pool of workers per tenant.** A process per query gives each query a fresh address space and costs about 4 ms on Linux, and its kill lands later. A pool costs about 0.1 ms per query, but its workers must be retired and their snapshots released, and a dying worker and its replacement can briefly share one slot's memory limit.
- **How grants are resolved for a query.** From the live store at the start of each query, which removes the revocation delay at the cost of a read against the writer's state for every query; or from the same data the query reads, which keeps queries off the writer entirely and makes the data's age the stated revocation bound.
- **Whether tenant controllers and derivations run out of process too.** Tenant queries do, because the engine could not limit itself; whether CEL and WASM evaluation of tenant code needs the same boundary is open in design.md.
