---
status: proposed
---

# Kinds are objects in the store, not types compiled into the binary

The typed model is the center of the design, so where types live shapes everything built on it. A kind is itself an object in the store, the built-in kinds ship as a seed changeset, and SDKs are generated from what the server reports. Compiling kinds into the binary as Go structs is faster to start, but it recreates the Kubernetes split between built-in types and extension types, and it leaves schema changes outside plan, history and dependency tracking, which is what makes upgrading CRDs dangerous.

Kinds being data does not mean any kind can change at any time. The control plane's own code reads some kinds and fields, and a changeset that changes them breaks the server without any error: renaming a workload's `image` restarts every workload in every tenant, because the code that compares runtime specs reads the field by name; renaming `calls` empties every node's list of peers; and renaming a field of a decision kind leaves the health controller writing a field that no longer exists, with no decision rewritten ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).

The decision:

- **The kind that describes kinds is the server's type system.** Every kind object is checked by code compiled into the server: field names, known types, enum values, defaults that validate, and reference targets that exist. That kind changes only with a server release, never by a changeset.
- **Decision kinds are kinds too.** Placements, instances, outcomes and diagnoses have kind objects in the seed changeset, and each declares which facts its decisions copy ([ADR 0003](0003-declared-decisions-and-observed.md)). The prototype built neither: its decision rows carried no kind revision ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- **Each release declares what its own code reads.** The server lists the kinds and fields the control plane's own code reads, decision kinds included, and the leader refuses a changeset that changes any of them. Such a change ships in a release, through expand and finalize ([ADR 0020](0020-upgrades-expand-finalize-contract.md)). The release's code reads a declared kind's field only through the list's own declarations, so a read the list lacks cannot be written. The guard is at run time. Before it, the first build's review found the list could drift from what the code read. The list names fields, and is matched by name against the stored kinds, because a release's seed keeps each stored field identity by name ([ADR 0002](0002-one-revision-per-kind.md)). Each release pins its seed's hash, and a seed changed without a new release fails the pin's check in stage 1's script; the pin is checked by a debug command, not at start.
- **The plan for a kind change shows everything it touches:** every object it rewrites, grouped by tenant; every other kind that refers to it; and every writer whose last write used an older shape. A change to a field the control plane's own code reads never reaches a plan: it is rejected, and the rejection names the code that reads the field.

## Considered Options

- **Go structs compiled into the binary.** Rejected: a new kind needs a new binary, extension kinds become a second-class mechanism, and a schema change cannot be planned.
- **An external schema language (Protobuf, CUE) compiled in at build time.** Rejected for the same reason: the schema still lives outside the store.
- **A kind that describes kinds and is checked by its own previous revision.** Rejected: one changeset could change the rules used to check it.
- **Listing the server's own readers in the plan without refusing the change.** Rejected: a plan that names `image` as read by the code that tells nodes what to run, and refuses nothing, still restarts every workload ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).

## Consequences

- The store needs a small type system of its own (references, unions, constraints, defaults) before it can hold a single workload.
- Changing a kind is a changeset, with a plan and a history like any other.
- The control plane's own Go code cannot assume a kind's shape at compile time without code generated from the seed. The kinds and fields it reads are a contract between a release and the store, checked at admission, so a core kind that the server reads changes only through releases.
- Scenarios it must survive: a changeset that renames a field the server reads; a changeset that changes a decision kind; a changeset that tries to change the kind that describes kinds.
- The bootstrap writes the whole seed in the first entry after Raft's voter entry, through the same apply path as every other entry. Kinds belong to tenants and tenants are objects of a kind, so the loop is cut there, with one write path. Its demonstration writes the seed once, survives a crash in the seed's own apply, and rebuilds it from a log snapshot. Cost: a bug in the seed is a corrupt store, not a rejected plan, so the demonstration's first step checks the seed ([stage1b.md](../../experiments/first-build/plans/stage1b.md), "Stage 1: state at the end"). A later release's compatible changes to the seed reach an existing store through its finalize entry, and until v0.1.0 any other change to the seed needs a fresh store ([ADR 0020](0020-upgrades-expand-finalize-contract.md)).
- A kind object is written with every field of the kind that describes kinds, by the bootstrap, by a finalize entry and by a tenant's kind declaration alike; a field this release's code does not set takes its default. Before this, a release that added a field to the kind that describes kinds planned as compatible and then failed to apply, and every tenant's kind declaration after it failed (found by the stage 3 verification). The alternative, a first entry of three objects checked by code with the rest admitted as a seed changeset, turns such a bug into a rejected plan at the cost of a second write path that runs once per cluster and needs its own tests.

## Open

- **How the kind that describes kinds changes across releases.** If it only ever gains constructs, usable once their release is finalized, today's code can read every past kind revision, at the cost of never removing a construct ([store-evolution.md](../research/store-evolution.md)). The first build's choice, recommended and not yet confirmed: it only gains fields, each through a release's finalize entry. The finalize path accepts such a field: a release that added one, with a new kind beside it, brought a store forward and the store then took a tenant's kind declaration. Stage 3's plan adds migration steps as its next field; that is not built ([plans/stage3.md](../../experiments/first-build/plans/stage3.md), decision 14 and "Verification and fix: slice 1").
- **Whether a tenant may define a kind whose name a tenant above or below it already uses.** Names are unique within a tenant, and the design says nothing about kind names across the tree. The first build refuses a kind whose name is used by a tenant above it or below it, and allows the same name in a sibling (found by the stage 1 verification). Allowing it would let a child's kind hide its parent's of the same name.
