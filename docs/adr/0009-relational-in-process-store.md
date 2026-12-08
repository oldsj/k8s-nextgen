---
status: accepted
---

# The store is relational and in-process; SQLite for the first build; replication decided by prototype

The center of the design needs multi-object transactions, references checked at commit, joins and history, which a relational engine supplies and a key-value store does not, and the control plane must be one self-bootstrapping binary, which rules out an external database. The store is therefore relational and runs inside the control-plane process, behind a store interface, and the first build uses SQLite on a single machine. How the store is replicated is deliberately left open: the leading option (a Raft library replicating changesets into SQLite) has no direct precedent, and its risks are ones that experiments answer and paper does not.

## Considered Options

- **A Go key-value engine plus Raft, as etcd is built.** Rejected: transactions, references, history and queries would all be written by hand.
- **Postgres, FoundationDB or a distributed SQL database.** Rejected: a second system to run before the orchestrator exists, and FoundationDB caps a transaction at 10 MB.
- **dqlite or rqlite as shipped.** Rejected: dqlite has a poor operational record as a Kubernetes datastore, and rqlite is a standalone server without multi-statement transactions.

## Consequences

- The replication layer, when built, is this project's own code, and its correctness is the hardest part of the store.
- SQLite's local-file behaviors become operational concerns: write-ahead log growth under long-lived readers, file size that only shrinks with a blocking vacuum, and backups that must use the backup interface.
- Because the store sits behind an interface, replacing the engine after the first build is possible. Replacing the relational model is not.

## Note

How the store is replicated is now decided: SQLite under `etcd-io/raft`, as a single-member cluster from the first build, replicating row-level results. See [ADR 0028](0028-sqlite-with-raft-from-the-first-build.md).
