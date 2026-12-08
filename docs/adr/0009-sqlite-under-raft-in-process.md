---
status: proposed
---

# The store is relational and in-process: SQLite under Raft from the first build, replicating row-level results

The center of the design needs multi-object transactions, references checked at commit, joins and history, which a relational engine supplies and a key-value store does not. The control plane must be one self-bootstrapping binary, which rules out an external database. Decisions arrive at machine rate, and upgrades need replicas that cannot diverge across versions ([ADR 0020](0020-upgrades-expand-finalize-contract.md)). None of the shipped SQLite replication layers fits: each replicates SQL statements, pages, or rows without consensus ([research/control-plane-store-ha.md](../research/control-plane-store-ha.md)).

The store is therefore embedded SQLite behind `etcd-io/raft`, inside the control-plane process and behind a narrow store interface. It runs as a single-member Raft cluster from the first build, so every write goes through the log and going highly available means adding members, not a redesign. The leader evaluates each changeset or decision once, outside the apply loop, and replicates its engine-neutral row-level results, never SQL statements, pages or SQLite session blobs. Followers apply entries in batches. Decision history lives in time-partitioned tables in the same database file, dropped whole. How proposals are admitted, and what an approval binds to, is [ADR 0027](0027-admission-and-idempotent-requests.md).

SQLite is on probation: the research note's benchmarks B1, B3, B4 and B6 are the go/no-go tests, and the named fallback is the Borg and Nomad shape, in-memory replicated state fed by the same log, with SQLite as a projection on each replica for history and SQL. The deployment targets are clouds and bare metal, edge and homelab machines alike.

## Considered Options

- **A Go key-value engine plus Raft, as etcd is built.** Rejected: transactions, references, history and queries would all be written by hand.
- **Postgres as the control-plane store.** It fits the relational model well: row-level security, MVCC, statement timeouts, and managed offerings on every cloud. Rejected: high availability on bare metal, edge and homelab needs a second system with its own failover manager (Patroni itself needs etcd or Consul), running it on the platform it serves is circular, and the first build is a single machine, so Postgres would not even start faster. etcd has the same shape as the choice made here, Raft over an embedded single-writer file (bbolt), so the limits accepted are ones Kubernetes has lived with.
- **FoundationDB or a distributed SQL database.** Rejected: a second system to run before the orchestrator exists, and FoundationDB caps a transaction at 10 MB.
- **A shipped SQLite replication layer (rqlite, dqlite, LiteFS, Litestream, libSQL, Marmot, mvsqlite).** Rejected: statement replication re-executes and can diverge across versions, page replication says nothing about which objects changed and couples every replica's physical layout, and row replication without consensus cannot hold "one placement per instance". dqlite also has a poor operational record as a Kubernetes datastore.
- **Single-machine SQLite first, Raft added later.** Rejected: the write path, admission and the apply loop would all change when replication arrived. A one-member log costs little and settles their shape now.
- **In-memory replicated state from the start.** Rejected for now: no SQL, no history, and joins and references written by hand. It is the fallback if SQLite fails its probation.

## Consequences

- The replication layer is this project's own code, and its correctness is the hardest part of the store.
- The store interface is narrow: commit returning a revision, a snapshot reader with a cost budget, subscribe from a revision, history and as-of reads, and the layout finalize. No SQLite type crosses it, so replacing the engine is possible. Replacing the relational model is not.
- A logical export and import exists and is tested, because snapshots, restore and any engine change depend on it. A conformance suite runs against every implementation of the interface, including a history checker for linearizable commits and gap-free subscriptions.
- The log entry format is part of the design: tenant, kind, object identity, revision, operation, logical field values, changeset, request ID, actor and cause, with a logical schema version.
- Behind the fsynced Raft log, SQLite runs in WAL mode with `synchronous=NORMAL`, never `OFF`, which can corrupt the file on power loss. The applied index is written in the same transaction as each batch. The order of fsync, snapshot publication and log truncation is defined so that a verified snapshot plus the log suffix can always rebuild the database, which matters most on a one-member installation with no peer to copy from. It is tested by cutting power during a checkpoint and during compaction.
- A store restore starts a new recovery generation. Watches and approvals from before it are invalidated, and the control plane resumes actuation only after reconciling with nodes that hold later state than the restored store, such as newer volume epochs ([ADR 0019](0019-portable-volumes-fencing-and-replication.md)).
- SQLite's local-file behaviors are operational concerns: write-ahead log growth under long-lived readers (no reader holds it open for a review), file size that shrinks only with a blocking vacuum, and backups that must use the backup interface. Dropping a whole partition reclaims history without row-by-row deletes, but the freed pages stay in the file. Partitions stay in one file, because SQLite does not commit attached databases atomically together.
- Large migrations are the hardest case, since one transaction stalls the only apply loop. Whether they replicate as results in chunks behind one visible switch, or as a pinned deterministic command, is settled by benchmark B3.
- Raw observations stay out of the log, as Nomad and Borg keep them ([ADR 0028](0028-evidence-outcomes-and-watches.md)).
- An external Postgres backend for cloud installs is possible later through the narrow interface. It is not promised.
