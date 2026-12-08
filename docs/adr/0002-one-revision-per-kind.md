---
status: proposed
---

# One current revision per kind, migrations in the changeset, and history kept in the shape it was written

Kubernetes serves several versions of a type at once, translates between them with conversion code, and migrates stored objects lazily, which is what makes upgrading CRDs dangerous: the store can hold shapes the current code no longer understands. Here the store holds exactly one current revision of each kind. An incompatible change to a kind must carry a migration in the same changeset, the plan lists every object it rewrites, and readers see the kind and its current objects change at one point: the old revision or the new one, never a mix.

The rules for current objects:

- **A migration is data.** It is a list of declarative steps (rename, set a default, drop, convert with a built-in function), stored on the new kind revision. The leader checks the steps for totality against the old and new kinds, fallback values included even when no current object needs them, runs them on every current object before proposing, and the log carries the rewritten rows. A migration that fails on any object is refused before anything is proposed, naming the object ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- **A compatible change rewrites nothing.** A change is compatible when two checks pass: every old field keeps its type and every new field is optional or has a default, and every current object validates against the new kind, which catches a narrowed range or enum. A field it adds reads as its default, so a kind revision describes a stored object together with its defaults.
- **A large migration is built in chunks and becomes visible at one switch.** The rewritten rows are written into the new kind revision's tables in entries of about 1,000 rows that readers cannot see, and one switch entry makes the new revision current. Rows changed during the build are converted into the switch entry, while admission briefly holds new writes to that kind. At 150,000 objects this took 8 to 11 seconds on one test node, with no election and decisions still applying ([ADR 0009](0009-sqlite-under-raft-in-process.md), [spike-store.md](../research/spike-store.md)).
- **A rewrite that changes nothing that runs restarts nothing.** A renamed field keeps its change effect, and a rewrite does not supersede the outcome of an earlier changeset. Fields the server's own code reads cannot be renamed by a changeset at all ([ADR 0001](0001-kinds-are-objects.md)).
- **A migration is its own actor.** The changeset that changes a kind records the actor who applied it. The objects it rewrites keep their writers: whoever declared each one stays its only writer, and the migration appears in each object's history as its own entry.
- **A kind change reaches every tenant that sees the kind.** The plan groups the rewrites by tenant. Whether those tenants must approve first, or are told afterwards through their history and a warning on their next apply, is open in [ADR 0004](0004-one-writer-per-object.md).
- **A source behind a migration is told, not overridden.** The kind revision names the oldest shape it accepts. Input in an accepted older shape is converted forward through the stored migrations, with a warning, and recorded with the kind revision it was written in; that record is how the plan for the contracting changeset lists the writers still on the old shape.
- **Subscribers see a migration as ordinary changes.** Each rewritten object reaches every subscriber of the kind in its new shape, in log order. With 5,000 subscribers and 150,000 rewrites on one test node, none was dropped ([spike-store.md](../research/spike-store.md)).

History is different. Any query can run as of a past time ([ADR 0012](0012-sql-over-a-logical-schema.md)), and a tenant can be rolled back, so the rules for history across a kind change are part of the same decision:

- **History is never migrated.** A past revision stays in the shape its kind had when it was written, together with the kind revision it was written under. Kind revisions are themselves history.
- **An as-of query uses the schema of its time.** It resolves every table against the kind revisions current at that time, exactly: as of the migration's log entry the new shape applies, and one entry earlier the old one. A query over a span uses the union of the columns of the kind revisions in it, and every row, decisions included, carries the kind revision it was written under. SQL has no absent value, so a column a row's kind revision lacks is marked absent in the answer, through joins and expressions, not filled in.
- **Results state their coverage.** A historical answer reports where its evidence ends: expired retention, observations that were never kept, redacted values. "No unhealthy workloads at 03:00" and "no observations from 03:00" are different answers.
- **Today's authorization applies to old rows.** A historical grant does not let anyone read history today. Every row, copied decision fact and explanation is filtered by the actor's current rights: kinds are resolved at the as-of time, rights at the present.
- **Rolling a tenant back is a new changeset of current shapes.** It is computed from the tenant's past declared state, converted forward through the migrations since, and shown as a plan. What a lossy migration dropped is listed as not restorable. Kinds are not rolled back with it.
- **Rolling back an incompatible kind change is a new kind change** with its own migration, which may itself be lossy.

## Considered Options

- **Several served versions with conversion, as in Kubernetes.** Rejected: stored objects drift from the current schema, conversion runs outside any plan, and a failed upgrade has no single point to roll back to.
- **Migrate history along with current objects.** Rejected: it rewrites the record of what was asked for, a lossy migration destroys it, and a large kind would rewrite all its history in one transaction.
- **Keep history only as opaque documents outside the SQL schema.** Rejected: as-of queries and joins with telemetry are among the main reasons to keep history.
- **Rewrite a large kind in one transaction.** Rejected: Borg's high-cardinality objects "could exceed what could be done in a single transaction" (Brian Grant, [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a)), OVSDB's one-step conversion stalled its Raft leader at scale ([state-model-prior-art.md](../research/state-model-prior-art.md)), and on one test node one entry of 150,000 objects held decisions back for about 7 seconds ([ADR 0009](0009-sqlite-under-raft-in-process.md)).

## Consequences

- A client built against the old shape of a kind breaks at the moment an incompatible change is applied. Incompatible changes are therefore made in two changesets, expanding first and contracting later, and the plan for the contracting changeset lists every writer still on the old shape.
- The logical schema is versioned by kind revision, and the query layer can bind a query to a set of revisions.
- A migration's plan lists the fields it drops, and a tenant's rollback plan repeats them.
- A large migration costs time, not one stalled transaction, and its guarantee to readers holds at the switch.
- Scenarios it must survive: a kind migration and an as-of query in both orders, with two sources writing objects of the migrated kind; a kind change racing an apply in the old shape; writes to the migrating kind during a chunked build; a crash in the middle of applying a kind change.

## Open

- **Whether a rewrite that changes only an object's shape has an outcome.** Recording one, converged at commit as a shape-only rewrite, puts the migration on each tenant's list of changes, but it can show a failing workload as converged for its migrated revision. Recording none leaves history and the warning on the next apply as the only trace.
