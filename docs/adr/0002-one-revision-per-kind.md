---
status: proposed
---

# One current revision per kind, migrations in the changeset, and history kept in the shape it was written

Kubernetes serves several versions of a type at once, translates between them with conversion code, and migrates stored objects lazily, which is what makes upgrading CRDs dangerous: the store can hold shapes the current code no longer understands. Here the store holds exactly one current revision of each kind. An incompatible change to a kind must carry a migration in the same changeset, the plan lists every object it rewrites, and the kind and its current objects change in one transaction.

History is different. Any query can run as of a past time ([ADR 0012](0012-sql-over-a-logical-schema.md)), and a tenant can be rolled back, so the rules for history across a kind change are part of the same decision:

- **History is never migrated.** A past revision stays in the shape its kind had when it was written, together with the kind revision it was written under. Kind revisions are themselves history.
- **An as-of query uses the schema of its time.** It resolves every table against the kind revisions current at that time. A query that spans a migration says which schema it uses, and a column that does not exist on one side is reported as absent, not filled in.
- **Results state their coverage.** A historical answer reports where its evidence ends: expired retention, observations that were never kept, redacted values. "No unhealthy workloads at 03:00" and "no observations from 03:00" are different answers.
- **Today's authorization applies to old rows.** A historical grant does not let anyone read history today. Every row, copied decision fact and explanation is filtered by the actor's current rights.
- **A migration is its own actor.** The changeset that changes a kind records the actor who applied it. The objects it rewrites keep their writers: whoever declared each one stays its only writer, and the migration appears in each object's history as its own entry.
- **A source behind a migration is told, not overridden.** When a source next evaluates to the old shape, its plan says the kind has changed and shows the migrated form. Until the contracting changeset, the server accepts the old shape and converts it, as the expanding change promised.
- **Rolling a tenant back is a new changeset of current shapes.** It is computed from the tenant's past declared state, converted forward through the migrations since, and shown as a plan. What a lossy migration dropped is listed as not restorable.

## Considered Options

- **Several served versions with conversion, as in Kubernetes.** Rejected: stored objects drift from the current schema, conversion runs outside any plan, and a failed upgrade has no single point to roll back to.
- **Migrate history along with current objects.** Rejected: it rewrites the record of what was asked for, a lossy migration destroys it, and a large kind would rewrite all its history in one transaction.
- **Keep history only as opaque documents outside the SQL schema.** Rejected: as-of queries and joins with telemetry are among the main reasons to keep history.

## Consequences

- A client built against the old shape of a kind breaks at the moment an incompatible change is applied. Incompatible changes are therefore made in two changesets, expanding first and contracting later, and the plan for the contracting changeset lists every writer still on the old shape.
- The logical schema is versioned by kind revision, and the query layer can bind a query to a set of revisions.
- A migration's plan lists the fields it drops, and a tenant's rollback plan repeats them.
- A kind change over a very large number of objects is one large transaction, so the store must handle that or the migration must be made incremental without breaking the invariant. Borg hit this limit: its high-cardinality objects "could exceed what could be done in a single transaction" (Brian Grant, [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a)). Whether large migrations are chunked behind a single visible switch is settled by benchmark B3 and a measured size limit ([ADR 0009](0009-sqlite-under-raft-in-process.md)).
- A scenario it must survive: a kind migration and an as-of query in both orders, with two sources writing objects of the migrated kind.
