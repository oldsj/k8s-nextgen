---
status: proposed
---

# Objects have stable identities; references may start unresolved, are protected once resolved, and deletion is a retirement

Kubernetes references are name strings with no integrity, which was deliberate: it lets independent people and tools create objects in any order. The cost is that nothing stops an object in use from being deleted, and its owner references and finalizers, added to manage deletion, are a common source of stuck objects ([research/k8s-lessons.md](../research/k8s-lessons.md)). Here:

- **Every object has an identity separate from its name.** The store assigns it at creation and it never changes. A name is unique within a tenant at one time. Deleting an object and creating another with the same name gives the new one a new identity, so a late report about the old one cannot attach to the new one. Renaming keeps the identity and the history.
- **Authors write one kind of reference, in one of two states.** It may be unresolved when created: the plan flags it, and the object that holds it waits, so a workload is not placed until its references resolve. Policy decides where unresolved references are forbidden. An unresolved reference is stored with its target's tenant, kind and name, and the leader resolves it in the entry that creates the target, so the apply loop resolves nothing. The first build does this, and its demonstration resolves a waiting reference in the entry that creates the target ([stage1b.md](../../experiments/first-build/plans/stage1b.md), "Stage 1: state at the end").
- **The server gives a resolved reference one of three obligations, by the class of the referring object:**
  - **Dependency.** A declared object refers to another declared object. Its target cannot be deleted while the reference remains, unless the same changeset changes or removes every referrer.
  - **Belongs to.** A decision or observation refers to the declared object it is about. It never blocks deletion, and it is retired with its target.
  - **Evidence.** History, a decision's copied facts and a changeset's outcome refer to an identity at a revision. They never block anything, and they keep resolving after the target is gone.
- **Deletion is a retirement with an outcome.** Deleting a declared object commits a retirement: no new decisions are made about it, a new reference to it stays unresolved, its controllers tear down what they made (instances stop, addresses and credentials are released), and the outcome reports what is still held and by whom. A reference allowed to resolve to a retiring object would be left dangling when the retirement completes ([spike-admission-model.md](../research/spike-admission-model.md)). Teardown follows the dependencies, dependents first. The retirement completes when nothing holds the object, or reports what is unreachable, such as an instance on a node that is away. The prototype built only the first: with the node away, the delete's outcome stayed progressing for ever ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)). Nothing waits on a hook an extension wrote.
- **A tombstone outlives the object.** The identity stays recorded long enough to reject stale reports and late writes, at least as long as the longest lease and credential lifetime. In the first build it lives as long as the object's history, and with no history compaction yet, tombstones grow without bound.
- **A writer changes only by a recorded transfer.** Moving an object from one source to another is a changeset that names both writers ([ADR 0004](0004-one-writer-per-object.md)).
- **Withdrawing an offer is always possible.** A referrer in another tenant or a peered cluster does not block it. The referrer's view shows the dependency as denied or unavailable, and both tenants' plans show it.

## Considered Options

- **References must resolve at commit, with weak references marked by the kind's author.** Rejected: a changeset is refused whenever another team has not yet created its half, and whether a reference may wait depends on the situation, not on the kind.
- **No integrity, as in Kubernetes.** Rejected: deleting something in use is the dangerous case and is cheap to prevent.
- **One obligation for every reference.** Rejected: every placement and observation would block every delete.
- **Owner references and finalizers, as in Kubernetes.** Rejected: deletion then waits on arbitrary code, and the dependency graph is written by convention.
- **Names as identity.** Rejected: delete and recreate under one name would join the new object to the old one's history and late reports.

## Consequences

- A typo in a reference is not an error by default. It shows in the plan as unresolved, and a tenant that wants it to be an error says so in policy.
- Every consumer of a reference has to handle the unresolved state.
- Every log entry, row and reference carries the identity. Names are for people and for authoring; the plan resolves them to identities, and the diff a person approves names each resolved reference by identity ([ADR 0027](0027-admission-and-idempotent-requests.md)).
- A deletion's plan lists every dependent that blocks it and everything the retirement will tear down.
- Scenarios it must survive: delete and recreate under one name with a late report from the old instance's node; delete a workload while its node is away; withdraw an offer while the consuming cluster is offline; create a reference to an object that is retiring; start a workload whose dependency exits on start, then fix the dependency.
- Names are unique among live objects only. A retiring object's name is reused at once, identities keep the two objects apart, and every lookup by name skips the retiring one ([spike-admission-model.md](../research/spike-admission-model.md)). So step 7 of the first build's demonstration recreates a workload under its name while the old instance's node is silent ([design.md](../design.md#build-path)). Cost: for a while two objects share a name, and anything that resolves a name must skip the retiring one. Keeping names until retirement completes would make a recreate wait for the whole retirement, which can be long while a node is away.
- A workload starts at once, whatever the state of the workloads it calls. If it is not ready in time, its diagnosis names the callee's ([ADR 0017](0017-diagnoses-are-declared.md)), and it becomes ready by itself once the callee recovers ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)). Cost: a caller that cannot cope without its callee crash-loops meanwhile. Waiting for callees would hide why a callee is down unless the wait were itself reported, and a cycle of calls would never start.
- The first build bears this out only in part. A workload's calls, a route's target and a domain's and an identity provider's credentials are typed references. A workload's secrets and volumes, a route's and a tenant's gateway, a gateway's node and every decision's node are name strings, because a reference inside a record is not built. Wiring looks a typed reference up again by name rather than following its resolved identity, and a secret's values are kept under its name. Cost: a renamed or recreated object can be taken for the old one, and deleting a volume in use is refused by a check for that kind alone.

## Open

- **What an identity reveals.** The first build assumes 128 bits in the UUIDv7 layout: a 48-bit millisecond time from the leader's clock, then random bits. It reveals when its object was created, to the millisecond, which history shows anyway, and nothing about tenant, name, count or rate, as a counter would. Uniqueness rests on the random bits. When every decision created an object, on a 1,000,000-object database, time-ordered identities cut the pages a checkpoint writes by 30% against random ones, because new identities land at the right-hand edge of the primary-key and history indexes; latency at 300 decisions a second did not change ([store-sizing.md](../research/store-sizing.md), Part 1). Overturning the choice for random identities hides creation times and costs those writes.
