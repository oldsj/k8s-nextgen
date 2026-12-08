---
status: accepted
---

# The store is SQLite under Raft from the first build, replicating row-level results

[ADR 0009](0009-relational-in-process-store.md) chose a relational store inside the control-plane process, SQLite for the first build, and left replication to prototypes. Decisions now arrive at machine rate, upgrades need replicas that cannot diverge across versions ([ADR 0021](0021-upgrades-expand-finalize-contract.md)), and none of the shipped SQLite replication layers fits: each replicates SQL statements, pages, or rows without consensus ([research/control-plane-store-ha.md](../research/control-plane-store-ha.md)). The store is therefore embedded SQLite behind `etcd-io/raft`, run as a single-member Raft cluster from the first build, so every write goes through the log and going highly available means adding members, not a redesign. The leader evaluates each changeset or decision once, outside the apply loop, and replicates its engine-neutral row-level results, never SQL statements, pages or SQLite session blobs. Followers apply entries in batches. A plan binds to a store revision and is re-validated against it at apply, instead of holding a snapshot open while someone reviews it. Decision history lives in time-partitioned tables in the same database file, dropped whole. SQLite is on probation: the research note's benchmarks B1, B3, B4 and B6 are the go/no-go tests, and the named fallback is the Borg and Nomad shape, in-memory replicated state fed by the same log, with SQLite as a projection on each replica for history and SQL. The deployment targets are clouds and bare metal, edge and homelab machines alike.

## Considered Options

- **Postgres as the control-plane store.** It fits the relational model well: row-level security, MVCC, statement timeouts, and managed offerings on every cloud. Rejected: high availability on bare metal, edge and homelab needs a second system with its own failover manager (Patroni itself needs etcd or Consul), running it on the platform it serves is circular, and the first build is a single machine, so Postgres would not even start faster. etcd has the same shape as the choice made here, Raft over an embedded single-writer file (bbolt), so the limits accepted are ones Kubernetes has lived with.
- **A shipped SQLite replication layer (rqlite, dqlite, LiteFS, Litestream, libSQL, Marmot, mvsqlite).** Rejected: statement replication re-executes and can diverge across versions, page replication says nothing about which objects changed and couples every replica's physical layout, and row replication without consensus cannot hold "one placement per instance".
- **Single-machine SQLite first, Raft added later.** Rejected: the write path, the plan's binding to a revision and the apply loop would all change when replication arrived. A one-member log costs little and settles their shape now.
- **In-memory replicated state from the start.** Rejected for now: no SQL, no history, and joins and references written by hand. It is the fallback if SQLite fails its probation.

## Consequences

- The store interface is narrow: commit returning a revision, a snapshot reader with a cost budget, subscribe from a revision, history and as-of reads, and the layout finalize. No SQLite type crosses it.
- A logical export and import exists and is tested, because snapshots, restore and any engine change depend on it. A conformance suite runs against every implementation of the interface, including a history checker for linearizable commits and gap-free subscriptions.
- The log entry format is part of the design: tenant, kind, object, revision, operation, logical field values, changeset, actor and cause, with a logical schema version. Layout changes happen at a finalize entry.
- Behind the fsynced Raft log, SQLite can run with relaxed `synchronous`, with the applied index written in the same transaction as each batch.
- A plan whose read set has changed by apply fails, and the change is planned again. No reader holds the write-ahead log open for a review.
- Dropping a whole partition reclaims history without row-by-row deletes or a blocking `VACUUM`. Partitions stay in one file, because SQLite does not commit attached databases atomically together.
- Large migrations remain the hardest case, since one transaction stalls the only apply loop. Whether they replicate as results in chunks or as a pinned deterministic command is settled by benchmark B3.
- Observed objects keep their cheaper write path ([ADR 0003](0003-declared-and-observed-objects.md)). The research note recommends keeping them out of the log entirely, as Nomad and Borg do.
- An external Postgres backend for cloud installs is possible later through the narrow interface. It is not promised.
