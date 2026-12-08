---
status: accepted
---

# One current revision per kind, with migrations carried in the changeset

Kubernetes serves several versions of a type at once, translates between them with conversion code, and migrates stored objects lazily, which is what makes upgrading CRDs dangerous: the store can hold shapes the current code no longer understands. Here the store holds exactly one current revision of each kind. An incompatible change to a kind must carry a migration in the same changeset, the plan lists every object it rewrites, and the kind and its objects change in one transaction.

## Considered Options

- **Several served versions with conversion, as in Kubernetes.** Rejected: stored objects drift from the current schema, conversion runs outside any plan, and a failed upgrade has no single point to roll back to.

## Consequences

- A client built against the old shape of a kind breaks at the moment an incompatible change is applied. Incompatible changes are therefore made in two changesets, expanding first and contracting later, and the plan for the contracting changeset lists every writer still on the old shape.
- A kind change over a very large number of objects is one large transaction, so the store must handle that or the migration must be made incremental without breaking the invariant. Borg hit this limit: its high-cardinality objects "could exceed what could be done in a single transaction" (Brian Grant, [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a)).
