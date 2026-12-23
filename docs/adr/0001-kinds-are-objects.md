---
status: proposed
---

# Kinds are objects in the store, not types compiled into the binary

The typed model is the center of the design, so where types live shapes everything built on it. A kind is itself an object in the store, the built-in kinds ship as a seed changeset, and SDKs are generated from what the server reports. Compiling kinds into the binary as its own types is faster to start, but it recreates the Kubernetes split between built-in types and extension types, and it leaves schema changes outside plan, history and dependency tracking, which is what makes upgrading CRDs dangerous.

Kinds being data does not mean any kind can change at any time. The control plane's own code reads some kinds and fields, and a changeset that changes them breaks the server without any error: renaming a workload's `image` restarts every workload in every tenant, because the code that compares runtime specs reads the field by name; renaming `calls` empties every node's list of peers; and renaming a field of a decision kind leaves the health controller writing a field that no longer exists, with no decision rewritten ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).

## Decision

- **The kind that describes kinds is the server's type system.** Every kind object is checked by code compiled into the server: field names, known types, enum values, defaults that validate, and reference targets that exist. That kind changes only with a server release, never by a changeset.
- **Decision kinds are kinds too.** Placements, instances, outcomes and diagnoses have kind objects in the seed changeset, and each declares which facts its decisions copy ([ADR 0003](0003-declared-decisions-and-observed.md)).
- **Each release declares what its own code reads.** The server lists the kinds and fields the control plane's own code reads, decision kinds included, and the leader refuses a changeset that changes any of them. Such a change ships in a release, through expand and finalize ([ADR 0020](0020-upgrades-expand-finalize-contract.md)). The list is matched by name against the stored kinds, because a release's seed keeps each stored field identity by name ([ADR 0002](0002-one-revision-per-kind.md)).
- **The release owns the whole shape of a kind it seeds,** whether its code reads a field or not. A person may add a field to such a kind, optional or with a default, and every other change to it is refused (P0519): a rename, drop or convert of a field; a change to a field's type, constraints, default, requiredness, effect or index; and a change to the kind's class or to what it converges, copies or diagnoses. If one of those were accepted, the same release would refuse the store at its next start.
- **The plan for a kind change shows everything it touches:** every object it rewrites, grouped by tenant; every other kind that refers to it; and every writer whose last write used an older shape. A change to a field the control plane's own code reads never reaches a plan: it is rejected, and the rejection names the code that reads the field.

## Considered Options

- **Types compiled into the binary.** Rejected: a new kind needs a new binary, extension kinds become a second-class mechanism, and a schema change cannot be planned.
- **An external schema language (Protobuf, CUE) compiled in at build time.** Rejected for the same reason: the schema still lives outside the store.
- **A kind that describes kinds and is checked by its own previous revision.** Rejected: one changeset could change the rules used to check it.
- **Listing the server's own readers in the plan without refusing the change.** Rejected: a plan that names `image` as read by the code that tells nodes what to run, and refuses nothing, still restarts every workload ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- **A bootstrap of three objects checked by code, with the rest admitted as a seed changeset.** Not taken: it turns a bug in the seed into a rejected plan, at the cost of a second write path that runs once per cluster and needs its own tests.

## Consequences

- The store needs a small type system of its own (references, unions, constraints, defaults) before it can hold a single workload.
- A kind's definition has limits, since every write of its objects and every change of the kind is checked against all of it while others wait. A type nests at most 32 levels, which is as deep as a stored value is read back, and a definition has at most 1,000 fields, sub-fields and enum values in all, and as many migration steps (P0104).
- Changing a kind is a changeset, with a plan and a history like any other.
- The control plane's own code cannot assume a kind's shape at compile time without code generated from the seed. The kinds and fields it reads are a contract between a release and the store, checked at admission, so a core kind that the server reads changes only through releases.
- Scenarios it must survive: a changeset that renames a field the server reads; a changeset that changes a decision kind; a changeset that tries to change the kind that describes kinds.
- The bootstrap writes the whole seed in the first entry after Raft's voter entry, through the same apply path as every other entry. Kinds belong to tenants and tenants are objects of a kind, so the loop is cut there, with one write path. Cost: a bug in the seed is a corrupt store, not a rejected plan; the seed is checked by the build. A later release's compatible changes to the seed reach an existing store through its finalize entry, and until v0.1.0 any other change to the seed needs a fresh store ([ADR 0020](0020-upgrades-expand-finalize-contract.md)).
- A kind object is written with every field of the kind that describes kinds, by the bootstrap, by a finalize entry and by a tenant's kind declaration alike; a field this release's code does not set takes its default. Otherwise a release that adds a field to the kind that describes kinds plans as compatible and then fails to apply.

## Open

- **How the kind that describes kinds changes across releases.** If it only ever gains constructs, usable once their release is finalized, today's code can read every past kind revision, at the cost of never removing a construct ([store-evolution.md](../research/store-evolution.md)). Recommended and not yet confirmed: it only gains fields, each through a release's finalize entry, as `migration` was added in the first build.
- **Whether a tenant may define a kind whose name a tenant above or below it already uses.** Names are unique within a tenant, and the design says nothing about kind names across the tree. A kind whose name is used by a tenant above it or below it is refused today, and the same name in a sibling is allowed. Allowing it would let a child's kind hide its parent's of the same name.

## Not built yet

Kinds, the seed, a tenant's own kinds and the refusals above work. Not built: unions, and a kind plan that groups what it touches by tenant and names the kinds that refer to it and the writers on an older shape. A release's changes that are not compatible need a fresh store ([ADR 0020](0020-upgrades-expand-finalize-contract.md)).
