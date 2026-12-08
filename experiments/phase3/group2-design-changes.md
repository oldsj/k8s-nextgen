# Group 2: changes docs/design.md and CONTEXT.md need

These follow the edits to ADRs 0001, 0002, 0003, 0009, 0012 and 0022. Each item gives the file, the existing sentence quoted exactly (each occurs once), and the replacement. Owner choices left open in those ADRs are in [group2-open-choices.md](group2-open-choices.md); the last section lists open questions design.md should gain or lose for them.

The ADRs now link two research notes they did not link before (`docs/research/agent-platforms.md` from ADR 0003, `docs/research/store-evolution.md` from ADR 0001, plus `evidence-audit.md`, `spike-store.md`, `spike-query-security.md` and `spike-tracer-bullet.md` from several), so `docs/research/sources.md` needs regenerating with `python3 -I scripts/gen_sources.py` (AGENTS.md). This agent did not run it, because the file is outside its six.

## docs/design.md

### State store (ADR 0009)

1. Existing: "SQLite is on probation against go/no-go benchmarks, and the named fallback is in-memory replicated state fed by the same log, with SQLite kept for history and queries."
   Replacement: "SQLite is on probation against go/no-go benchmarks. On one test machine with one shared disk it carried 5,000 decisions a second but missed the latency limit, and the probation is not decidable until benchmark B1 runs on machines with their own drives. The named fallback is in-memory replicated state fed by the same log, with SQLite kept for history and queries. Large kind migrations replicate in chunks behind one switch, and tenant queries never read the writer's file."
   Note for the supervisor: the middle sentence is the one ADR 0009's `<!-- SUPERVISOR -->` marker covers; update both together when the B1 investigation reports.

### Data model and API (ADR 0001)

2. Existing: "Adding or changing a kind is a changeset like any other: it has a plan that shows every object and every other kind it affects, and it has a history."
   Replacement: "Adding or changing a kind is a changeset like any other: it has a plan that shows every object it rewrites in every tenant, every other kind it affects, every writer still on an older shape and the server's own code that reads a changed field, and it has a history."

3. Existing: "There is no split between built-in types and extension types, and SDKs are generated from what the server reports."
   Replacement: "There is no split between built-in types and extension types, and SDKs are generated from what the server reports. Where the server's own code depends on a shape, a changeset cannot change it: the kind that describes kinds is the server's type system and changes only with a release, and each release declares the kinds and fields its code reads, decision kinds included."

### Changing a kind (ADR 0002)

4. Existing: "A compatible change, such as a new optional field with a default, needs nothing extra."
   Replacement: "A compatible change, such as a new optional field with a default, rewrites nothing, and the new field reads as its default."

5. Existing: "An incompatible change carries a migration in the same changeset: the plan lists every object the migration rewrites, and the kind and its objects change in one transaction."
   Replacement: "An incompatible change carries a migration in the same changeset, written as declarative steps that the leader checks and runs on every current object before proposing: the plan lists every object the migration rewrites, and readers see the kind and its objects change at one point, never a mix. A large migration is written in chunks no reader sees and made current by one switch."

6. Existing: "Rolling back is one step."
   Replacement: "Rolling back an incompatible change is a new kind change with its own migration, which can be lossy."

7. Existing (table of demonstrations): "| A kind change that shows every affected object before it runs, and rolls back in one step | Kinds as objects, migrations in the changeset |"
   Replacement: "| A kind change that shows every affected object, in every tenant, before it runs, and leaves history in the shape it was written | Kinds as objects, migrations in the changeset |"
   Why: an incompatible kind change is not undone in one step (ADR 0002).

### Queries (ADR 0012)

8. Existing: "The logical schema is defined by the kinds and never by how the store lays out its files, so the engine does not leak through the API."
   Replacement: "The logical schema is defined by the kinds and never by how the store lays out its files, so the engine does not leak through the API. Tenants write a restricted subset of SELECT that the server compiles into its own SQL, every relation shows a revision only if it belongs to a tenant the actor may read at the query's time, and a tenant query reads data as of a stated time, never the writer's own file."

### Tenancy and access (ADR 0022)

9. Existing: "query cost, with an estimate, row and time limits and a budget;"
   Replacement: "query cost, with an estimate, row, byte and time limits and a budget, each tenant query run in a worker process outside the control plane under operating-system limits and charged to the tenant its actor authenticated as;"

10. Existing: "SQLite has no row-level security, so the server's query layer does the filtering."
    Replacement: "SQLite has no row-level security, so the server's query layer does the filtering: it compiles a restricted subset of SELECT into SQL over relations that each check the tenant of every revision they return."

### Open questions

11. Existing: "- **Store probation.** Whether SQLite passes benchmarks B1, B3, B4 and B6 in [research/control-plane-store-ha.md](research/control-plane-store-ha.md), and whether a large migration replicates as results in chunks or as a pinned deterministic command. If SQLite fails, the fallback is in-memory replicated state fed by the same log ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md))."
    Replacement: "- **Store probation.** Whether SQLite meets benchmark B1's latency limit on real hardware: three machines, each with its own NVMe drive, p99 at 2,000 decisions a second for 30 minutes. On one virtual machine with one shared disk it passed throughput and failed latency; B3 passed with chunked migrations, B6 passed, and B4 bounded the write-ahead log but not under 1 GB ([research/spike-store.md](research/spike-store.md)). Where tenant queries read (a follower, a snapshot reader or a second copy) and which SQLite driver ships are open in [ADR 0009](adr/0009-sqlite-under-raft-in-process.md). If SQLite fails, the fallback is in-memory replicated state fed by the same log."

12. Existing: "What validates the first kind, which kind changes a running binary understands, and how derivations are checked for cycles, conflicting child identities and runaway expansion, charged to the tenant that started them."
    Replacement: "What the bootstrap writes and how the kind that describes kinds changes across releases (it is checked by the server's code and changes only with a release, [ADR 0001](adr/0001-kinds-are-objects.md)), and how derivations are checked for cycles, conflicting child identities and runaway expansion, charged to the tenant that started them."

13. Existing: "- **SQL surface.** How unions, lists and maps appear as tables, how tenant-scoped kind names resolve, and whether the tenant filter is enforced by generated per-kind views over a restricted subset of SELECT."
    Replacement: "- **SQL surface.** What takes over above about 1,000 tenant-defined kinds (more database files, or one generic table with a shared index), whether tables tenants query are clustered by tenant, and how far back an offer reaches ([ADR 0012](adr/0012-sql-over-a-logical-schema.md)). How unions, lists and maps appear, how tenant-scoped kind names resolve and how the tenant filter is enforced are decided there."

14. Existing: "- **Tenant code in the control plane.** Whether WASM controller modules from tenants run out of process."
    Replacement: "- **Tenant code in the control plane.** Whether WASM controller modules and CEL from tenants run out of process. Tenant SQL already does, because SQLite could not bound one query inside a shared process; how query workers are pooled and how grants are resolved for a query are open in [ADR 0022](adr/0022-control-plane-quota-and-authorization.md)."

## CONTEXT.md

15. Existing (Migration): "The transformation of existing objects that an incompatible change to a kind carries with it."
    Replacement: "The transformation of existing objects that an incompatible change to a kind carries with it, written as declarative steps stored on the new kind revision."

## Not changed, but checked

- design.md, "Apply" row of the operations table ("Commits a planned changeset as one transaction, once for each request ID."): still true as readers see it; a chunked migration becomes visible at one switch.
- design.md, "Recent history stays in the store": consistent with ADR 0009's partitions of about 500,000 rows; no change needed.
- design.md, the prior-art bullet "Transactional, queryable state store: empty among orchestrators" is corrected by [state-model-prior-art.md](../../docs/research/state-model-prior-art.md) ("A rewritten prior-art claim"). That correction does not follow from these ADR edits, so it is left to the supervisor.
