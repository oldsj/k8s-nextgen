# What should hold the cluster's state, with no constraint

Compiled on 2026-12-08. A desk study: reading and reasoning, no benchmark run and nothing built. It asks what should hold the cluster's state if any engine, any combination, or a store written for the job were allowed, and treats the log, its replication protocol, snapshots, history and the queryable views as one system. It starts from the measurements already taken ([spike-store.md](spike-store.md), [store-sizing.md](store-sizing.md), [store-incident-replay.md](store-incident-replay.md)) and from the earlier survey ([store-options.md](store-options.md), [state-model-prior-art.md](state-model-prior-art.md)), and does not repeat them. Terms follow [CONTEXT.md](../../CONTEXT.md).

Sourcing: quotations in section 4.5, and those from FoundationDB's paper and documentation, etcd's documentation, the Raft and Viewstamped Replication papers and the Jepsen reports, were read from the downloaded text of the page or paper. Every other quotation from the web came through a fetch tool that summarizes pages and returns short fragments; fragments of one page are joined with " / ", and none was compared with the raw page, so check the wording before reusing it. "Inference" marks reasoning that no source or measurement states. Everything this study could not check is under "Not verified" at the end. Statements about the first build were read from its code at commit `002ef4e`.

## The answer in short

- **The log should be the store.** One replicated, checksummed, hash-chained log of typed row-level results is the only thing synced on the commit path. It is sealed into immutable history files instead of being cut off at each snapshot. Current state lives in memory as a view of the log, checkpointed in the background. SQL engines, read copies, backups, subscriptions and nested clusters all read the log and never hold it up. This is the shape of Datomic and of Delos, Facebook's control-plane store, cut down to one binary.
- **Ranking with no constraint:** (1) that purpose-built log store, written in the control plane's own language and built simulator-first; (2) the same log with Pebble holding current state, for clusters whose state outgrows memory; (3) today's shape, SQLite under the log, hardened; (4) an external database (FoundationDB, Postgres, a distributed SQL database), which loses on the one-binary requirement before any measurement.
- **Ranking for this project as it is** (one owner, early, Go, a small slow disk): (1) keep SQLite for current state and queries through the first build, but stop treating the log as plumbing now: keep its entries, serve history and subscriptions from it, and feed tenant queries from it; then move current state into memory behind the same interface; (2) write the whole purpose-built store before stage 3; (3) build stage 3 as planned, with history and tenant SQL inside the writer's SQLite file.
- **Is it safe to keep building on SQLite? Yes, with the fences of section 1.** Building can continue now. The first build already treats SQLite as a view of the log in three ways, and not yet in four. The cheap window to change closes during stage 3 of the [build plan](../build-plan.md), and closes hard when a second control-plane member exists.
- **The cheapest deciding experiment** is the sizing study's harness rerun with the database file on a RAM disk and the log on the real drive (no new code), then a second, in-memory implementation of the store's interface run against the stage 1 and stage 2 scripts beside SQLite (section 7).
- **Switching costs** about 2,800 of the first build's 19,200 lines of Go today. After stage 3 as planned it also costs a query compiler that is a security boundary, history that exists only in SQLite, and migrations written as DDL.

## 1. Is it safe to start with SQLite?

### What the code shows

The claim to check: the Raft log is the source of truth, entries carry typed values and no SQL, and the member rebuilds its database from the log after any unclean stop, so SQLite already behaves as a view over the log.

**True in three ways.**

- **Entries are engine-neutral.** `internal/entry/entry.go` imports no SQL. An entry holds rows (operation, kind revision, identity, tenant, name, revision, previous revision, writer, the changed fields and their old values), reference sets, resolves, new kind revisions, and the changeset, decision, approval and request records. The applier generates a kind revision's tables from the kind revision alone. The package comment says the reason: "No SQL is in the entry, so another state machine could apply the same log."
- **The interface is engine-neutral in its types.** `store.Store` and `store.View` (`internal/store/store.go`, `view.go`) return objects, referrers, changesets and decisions. No SQLite type or SQL string crosses them. Outside `internal/store`, only `cmd/kvmember`, three verifier attacks and one comment in `internal/kinds/kindkind.go` mention SQLite. Admission's joins and reference checks are already written by hand in Go against `View`, which the build plan names as the price of keeping the fallback reachable.
- **The database file is already a cache after any unclean stop.** `member/clean.go` trusts `state.db` only after a clean stop whose recorded SHA-256 still matches. Any other start rebuilds it from the newest log snapshot and the log, without reading the old pages. `Subscribe` (`internal/store/subscribe.go`) already decodes entries from the member's log and never reads SQLite.

**Not yet true in four ways.**

1. **A log snapshot is a SQLite file.** `member/snapshot.go` makes it with `VACUUM INTO` and checks it with `PRAGMA quick_check`. The rebuild copies that file back. So the recovery point of every member, and later the thing a new member installs, is the engine's own file format. Another engine cannot be rebuilt from it.
2. **The log is cut off at each snapshot.** `Snapshot` ends with `m.log.Compact(a)`, every 10,000 entries by default. From then on the entries before the snapshot exist nowhere. At 300 decisions a second that is 33 seconds of log; at 12 a second, 14 minutes. "The log is the source of truth" holds only for that window. `Subscribe` returns `ErrCompacted` for any cursor older than it.
3. **History lives only in SQLite.** Each kind revision has a history table (`h_<id>` in `store/schema.go`), and `store_decisions`, `store_changesets` and `store_approvals` are tables too. Once the log is compacted, these pages are the only copy of history. History is the one part of the state that is not a view of the retained log.
4. **Which entries fail is decided by SQLite.** The apply loop rolls back and records as failed any entry whose rows break a constraint. The constraints are SQLite's primary keys, the unique index on live names, and the previous-revision check. The verdict is stored in `store_failed_entries`, a SQLite table. Admission is meant to make a failed entry unreachable, but the rule "an entry fails the same way on every member" is today defined by one engine's behaviour.

### What must stay engine-neutral from now on

- **The entry format**, as it is. Add nothing to it that only one engine can apply. It is also about to become a permanent format (section 5.7), so the JSON encoding and the whole-value rule for lists and maps deserve one more look before the next format number.
- **The verdict on an entry.** State in `internal/entry` terms the only ways an entry can fail (the previous revision does not match, an identity already exists, a live name is taken) and test a second applier against them. An entry that fails for any other reason halts the member, as an undecodable one does.
- **The store's interface**, including what it does not promise. Reads are snapshots at a log index. Nothing above the interface may depend on a read being free of cost to the writer, or on a query being answered by the writer's file.
- **The recovery point.** Define what a member recovers from without naming SQLite: a logical checkpoint (rows by kind revision, in the entry's own value encoding) plus the log after it. The first build may keep `VACUUM INTO` as a fast path, but the logical form must exist and be tested before a second member or a backup depends on a snapshot. ADR 0009 already promises it ("A logical export and import exists and is tested"); the build plan puts it after the first build, with the second member. It is the cheapest fence to move earlier.
- **History's source.** History is the retained log. Tables that index it can be rebuilt from it. This needs the log kept, which at the first build's rates costs megabytes a day (section 5.7).
- **The tenant query's meaning.** ADR 0012 already has the server compile a restricted SELECT. Fix the subset's semantics in its own terms (types, absent values, text comparison, integer range, the function list, sort order) with a file of queries and expected answers, so that "what SQLite does" is not the specification.

### What already leaks SQLite and should be fenced

| Where | The leak | Why it matters |
|---|---|---|
| `store.Status`, `View.SchemaObjects`, `SchemaObjectsFor`, `store.CheckFile`, `store.Checkpoints`, `Options.Member` | Write-ahead-log figures, schema-object counts and checkpoint policy in the store's public surface | Mark them as engine figures. Admission's schema-object budget should ask the store "may this kind be added", not count SQLite objects |
| `kinds/kindkind.go`: at most 1,000 fields, field identities to 1,000,000 | The cap exists to stay under `SQLITE_MAX_COLUMN` | It is visible to every kind author. State it as the design's own limit with its own reason, or it will be kept for an engine that has gone |
| ADR 0012: a physical table per kind revision, partition-aware SQL, a budget of schema objects, "about 1,000 kinds" | Engine costs written as query-layer rules | Tenants will meet the kind budget. Keep the logical schema and the visibility rule; move the rest under "limits of the current engine" |
| ADR 0012 and design.md, Tenancy: "Tables are not clustered by tenant" | A security property (the timing channel) decided by one engine's write cost | In a store that partitions by tenant for free, the channel closes. Do not let the open channel become a stated property of the design |
| ADR 0009: one secondary index on the decision table, and history partitions of about 500,000 rows or fewer | Drive-write and drop costs of a B-tree file | Controllers are being written against "one index". That limit belongs to the engine |
| ADR 0002: a compatible kind change "still changes the schema inside the apply transaction" | DDL cost (87 to 803 ms) | A kind change is cheap in any store without a parsed schema |
| ADR 0022: killing a query worker "releases its snapshot, which bounds how long one query can hold back the store's checkpoints" | The reason for the rule is SQLite's write-ahead log | The worker rule stands on its own (a query engine cannot be its own limit); the checkpoint reason does not |
| design.md, The control plane itself: "The state can be read from the store's file" | The way in when the API is down is `sqlite3 state.db` | Keep the promise, and word it as an offline read by the binary |
| `verify/attack/dbdamage*.go`, the clean-stop marker, the checkpointer | Code that defends one file format | Not a leak, but none of it carries over |

### Can a purpose-built store arrive beside SQLite?

Yes, in steps that each leave a working build. Inference from the code's seams, not tested.

1. **Keep the log.** `Compact` in `raftlog.go` removes closed segments with `os.Remove`. It moves them to a history directory instead, and each record gains the hash of the record before it. Nothing else changes. Every later step, and any other engine, can now be rebuilt from entry 1.
2. **Serve the durable feed and history from the kept log.** `Subscribe`, `History` and `AsOf` read sealed segments through a small index, so a cursor older than the last snapshot no longer resets. The history tables become an index that can be dropped or rebuilt.
3. **Run a second applier in shadow.** An in-memory implementation of `Store` applies the same entries and answers the same `View` calls. Each implementation is the other's oracle: the stage scripts and random entry sequences run against both, and any difference is a defect in one of them. This is the conformance suite ADR 0009 asks for, which cannot exist while there is one implementation.
4. **Flip the reader.** Admission and controllers read the in-memory state. SQLite becomes a projection fed from the log, used for tenant SQL only, with no sync on it.
5. **Replace the snapshot.** A logical checkpoint written from the in-memory state replaces `VACUUM INTO`. The clean-stop marker, the checkpointer and the page checks are deleted.

### The point after which switching stops being cheap

- **Stages 1 and 2 (built):** cheap. The SQLite-specific code is `internal/store/view.go`, `apply.go`, `schema.go`, parts of `store.go`, all of `internal/store/member` except the Raft loop, and `internal/store/internal/sqlite`: about 2,800 lines of 19,200, with the verifier's code not counted. Everything above the interface stays.
- **Stage 3 (kind changes, history and tenant queries) is the line.** As planned it adds history tables and partitions as the only copy of history, migrations as generated DDL with staged rows and a switch, a compiler from the tenant subset to SQL over the physical tables, and query workers that open the SQLite file. The compiler is a security boundary, and its prototype held a high-severity row leak that was found only in the third round of attack ([ADR 0012](../adr/0012-sql-over-a-logical-schema.md)); retargeting it means attacking it again. Stage 3 is also blocked today on "where tenant queries read", which is the same question this note answers.
- **A second control-plane member is the wall.** From then on the snapshot is a format members send each other, the physical layout falls under expand, finalize and contract ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md)), and backups and restores are files in that format.
- **Stages 4 and 5** (the real runtime, authoring) do not touch the store. They neither raise nor lower the cost.

So: building can continue now. Do step 1 above before stage 3, and build stage 3's history, subscriptions and tenant queries on the log rather than inside the writer's file. That shape is right whether or not SQLite stays, because it also settles where tenant queries read.

## 2. The requirements, as read from the design

**Hard: the design falls apart without them.**

1. **Changesets commit whole**, across objects and kinds, and a committed entry always applies the same way on every member.
2. **One order of writes**, with every revision, plan binding, approval and cursor expressed as a point in it. This forces one writer. It is a property of the log, not of SQLite.
3. **Typed references checked at commit**, with "refuse or show in the plan" on delete.
4. **History of every declared revision**, with its changeset and actor, and reads as of a past point that use the schema of that time ([ADR 0002](../adr/0002-one-revision-per-kind.md)).
5. **Queries across objects and time, bounded per tenant**, where a tenant's query never reads another tenant's rows and never holds up a write ([ADR 0012](../adr/0012-sql-over-a-logical-schema.md), [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md)).
6. **Kinds are objects**, added and changed while the store runs, thousands of them, owned by tenants.
7. **One binary that bootstraps itself**, from one member on a slow disk to three or five in one site. Running the store on the platform it serves is circular.
8. **Members cannot diverge across versions**, so results are replicated, never commands ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md)).
9. **It says what it lost.** A member on a disk that lies gives a whole earlier state or refuses; it never serves a mixed one.

**Habits of the current choice.**

- **"The store is relational."** The design needs relations at the query surface. On the write path the first build already checks references and joins by hand, and gets atomicity from the log entry. ADR 0009's first sentence gives transactions, references, joins and history as the reason for a relational engine; of the four, only history and tenant joins still come from SQLite.
- **Current state lives on disk in a B-tree.** Nothing in the design asks for it. The largest seed measured is 3,000,000 objects in a 2.7 GB file. Borg, Nomad and Consul hold orchestrator state in memory, and Kubernetes ends up holding it twice, in etcd and in the API server's cache ([store-options.md](store-options.md), C and note ii).
- **History is tables in the same file as current state.** The design says history is kept "in three ways" by age. It does not say the hot tier must be B-tree rows.
- **The log is cut off after each snapshot.** Raft needs only the entries a follower might still be sent. Deleting the rest is a default of Raft libraries, not a need.
- **The 1,000-field cap, the schema-object budget, one secondary index on the decision table, tables not clustered by tenant, and 500,000 rows a history partition.** Each is a SQLite cost.
- **"The state can be read from the store's file."** A habit worth keeping as a promise and rewording.
- **No cgo.** A build habit with real value (one static binary that cross-compiles). It matters only while the engine is C.

**Requirements that look wrong, or wrongly placed.**

- **"Any query can be run as of a past time", at index speed, for any time.** Read strictly, it forces every revision into indexed tables on the commit path: in the sizing study, history's tables and indexes were 15 to 33% of the pages each checkpoint wrote. The need is narrower. Recent points must be fast (a plan binds to one, explain walks them, a tenant rollback reads them). Old points must be possible and may take seconds. design.md already says older history "can still be queried, more slowly". Make that the contract for everything outside a hot window.
- **Every decision as a durable row of about 1 KB.** About 700 of a decision's 930 stored bytes are copied facts ([store-sizing.md](store-sizing.md)). No store makes those bytes free: they are 26 GB a day at 300 decisions a second in any format. [store-evolution.md](store-evolution.md), section 3, already recommends series and roll-ups. A log store lowers the drive writes per stored byte about twentyfold (section 5.2, an estimate); it does not lower the bytes.
- **Memory is not stated as a limit.** If current state lives in memory, the cluster's size is bounded by a member's memory. That is acceptable at this scale, and by principle 4 it has to be said when the choice is made.

## 3. What the measurements say about the shape of the problem

The store holds two data sets that want opposite things.

- **Current state** is small (18 MB at 100 nodes, 907 MB at 5,000, 2.7 GB at 15,000), updated at random, and can always be rebuilt from a checkpoint and the log.
- **History** is large, only ever appended in log order, never updated except by redaction, kept by policy, and dropped or moved whole.

A page-oriented B-tree file serves both badly on this workload. The sizing study found the cause: the same 16 MiB of write-ahead log holds about 350 decisions on any database, but on a large one they touch 1,551 distinct 4 KiB pages instead of 522, and a checkpoint writes each one, at random ([store-sizing.md](store-sizing.md), "Why checkpoints are long"). A 930-byte decision therefore costs about 100 KB of drive writes, and 143 to 179 KB with three secondary indexes. The pain points sort by who shares them:

| What building on SQLite showed | Cause | Shared by |
|---|---|---|
| About 100 KB of drive writes a decision | A changed row rewrites whole pages, in the log and again at the checkpoint | Every page store. LMDB, bbolt and redb copy the path from leaf to root on each commit (inference from their copy-on-write design). An LSM tree rewrites records, not pages, several times over |
| The slow tail from checkpoints | The write-ahead log must be copied back into the file, and the copy is random writes plus a sync | SQLite's WAL. LMDB and bbolt pay it inside each commit instead. An LSM tree has compaction stalls in its place |
| Readers on the writer's file can stall it | A reader holds back the checkpoint that would reset the log | WAL-specific. LMDB and bbolt grow the file instead ("Read transactions prevent reuse of pages freed by newer write transactions, thus the database can grow quickly", LMDB). An in-memory state with immutable versions pins memory only |
| One writer | One log order | Every design here. Not a defect |
| Leading keys with the tenant cost a third of the write rate | 1 KB rows in a `WITHOUT ROWID` table plus a second unique index | SQLite's layout. Free in an LSM tree or in memory |
| Every schema change reparses the whole schema; 1,000 fields a kind | "Whenever a database is opened, the entire schema is scanned and parsed" / "algorithms that are O(N²) where N is the number of columns" ([SQLite limits](https://sqlite.org/limits.html)) | SQLite only |
| A page that reverted to an older valid copy is not detected | A checksum stored in a page, or none, cannot tell an old intact page from the current one | SQLite with or without its checksum shim, LMDB, bbolt, Postgres. Stores that keep the checksum in the parent (redb, TigerBeetle) or never overwrite detect it |
| The pure-Go driver is not the tested library | The engine is C | SQLite only |

Two of the eight are the log's or the drive's and stay with any store: one writer, and a commit that waits for one sync of the drive (1.5 ms at the median, 18 ms at the 99th percentile and 60 ms at the 99.9th on the home disk). etcd's own guidance is that the log's sync "p99 duration should be less than 10ms" ([etcd FAQ](https://etcd.io/docs/v3.5/faq/)), so the home disk is outside what etcd asks for before any engine is chosen. The other six come from keeping state in a page file, or from SQLite in particular.

One more finding belongs here. The store defects that the incident replay and the verifiers led to fixing were in the code around SQLite, not in SQLite: a damaged `state.db` was trusted, a segment damaged in the middle was cut as a torn tail, a rewritten clean-stop marker is believed ([store-incident-replay.md](store-incident-replay.md), section 4; ADR 0009). SQLite's testing ("590 times as much test code", [How SQLite is tested](https://sqlite.org/testing.html)) covers the engine and none of that. Recovery, the order of sync, snapshot and truncation, and a deterministic apply are this project's code under any choice.

## 4. The candidates

### 4.1 Page stores under the same log: SQLite's variants, LMDB, bbolt, redb

- **SQLite through cgo, or with another VFS.** The spike measured the C library at the same commit latency as the pure-Go driver, because the time is in I/O ([spike-store.md](spike-store.md), Drivers). It changes none of the eight rows above except the last. The checksum shim's checksum "is stored in the last 8 bytes of each page" and "is intended to help detect database corruption caused by random bit-flips in the mass storage device" ([cksumvfs](https://sqlite.org/cksumvfs.html)); a reverted page carries its own valid checksum (inference; the page claims bit flips only). SQLite says of drives that lie about syncing: "There is nothing that the SQLite library can do to defend against this" ([How to corrupt](https://sqlite.org/howtocorrupt.html)).
- **`wal2` and `BEGIN CONCURRENT`.** `wal2` keeps "wal files [from growing] indefinitely even if the checkpointer never has a chance to finish", which is the reader problem. But "a database in wal2 mode may only be accessed by versions of SQLite compiled from this branch" ([wal2](https://sqlite.org/cgi/src/doc/wal2/doc/wal2.md)). `BEGIN CONCURRENT` "still serializes COMMIT commands" and the store has one writer by design. Both are branches, and the pure-Go port follows trunk.
- **libSQL and Turso.** libSQL is the C fork of SQLite, and its maintainers say "new features are being developed in Turso", their Rust rewrite, which "replaces libSQL as our intended direction". The rewrite has MVCC and "a native Deterministic Simulation Testing suite and Antithesis", and says "we have not yet reached 1.0" ([README](https://github.com/tursodatabase/turso)). Its Go package "ships prebuilt native libraries and uses purego for FFI" ([Go quickstart](https://docs.turso.tech/sdk/go/quickstart.md)): no cgo, but a native library in the process. It is still a page store. Worth a look again when it reaches 1.0, as a projection engine.
- **LMDB and bbolt.** Copy-on-write B+trees with one writer and no write-ahead log, so no checkpoint: the page writes and the sync happen in the commit. bbolt checksums its meta pages only ("Partially written meta pages are invalidated because they are written with a checksum"), "cannot truncate data files", and warns to "avoid long running read transactions" ([README](https://github.com/etcd-io/bbolt)). LMDB's author: "it's not our responsibility to detect broken hardware or filesystems, it is the OS's" ([list post](https://lists.openldap.org/hyperkitty/list/openldap-bugs@openldap.org/message/QMBJRUWTKIJZC7NE3QB7373LXDTPXZSV/)). They keep SQLite's page-write cost and its blind spot, and give up SQL. Rejected.
- **How etcd lives with bbolt** is the useful part. etcd does not commit to bbolt per write. Its backend commits a batch every `defaultBatchInterval = 100 * time.Millisecond` or `defaultBatchLimit = 10000` writes ([backend.go](https://github.com/etcd-io/etcd/blob/main/server/storage/backend/backend.go)); durability comes from its own write-ahead log. Its limit is "8 GiB ... a suggested maximum size", and "the machine should have at least as much RAM to cover the quota" ([limits](https://etcd.io/docs/v3.6/dev-guide/limit/), [FAQ](https://etcd.io/docs/v3.6/faq/)). So the most-used store of this kind already treats the page file as a lagging view of a log, sized to fit in memory.
- **redb** (Rust) is the page store with the right integrity design: "All data is checksumed when written, using a non-cryptographic Merkle tree", where a parent "stores the checksum of its child pages" ([design](https://github.com/cberner/redb/blob/master/docs/design.md)). It has no Go binding that this study found. It shows the fix for reverted pages, and that the fix needs the tree to be built for it.

### 4.2 A log-structured merge tree under the same log: Pebble, RocksDB

- **Pebble** is the serious engine candidate. It is Go, "considered stable and production ready", and CockroachDB runs on it under the same Raft library. It checksums every block, its files are written once and never overwritten, snapshots do not block the writer, a key can lead with the tenant at no extra write cost (inference: an LSM tree's write cost does not depend on where a key sorts), and there is no schema to parse and no column limit. Its "metamorphic test harness runs every night, with each run lasting around 6 hours" ([Cockroach Labs](https://www.cockroachlabs.com/blog/metamorphic-testing-the-database/)), and it ships a strict in-memory filesystem that discards unsynced writes on demand ([vfs](https://pkg.go.dev/github.com/cockroachdb/pebble/vfs)).
- **What it costs.** It "does not implement transactions" ([README](https://github.com/cockroachdb/pebble)): atomic batches and snapshots only, which is enough under one applier. Tenant SQL would need a projection or an executor, as in section 5.5. Its write amplification is the LSM kind: RocksDB's own worked example for leveled compaction is "approximately `1 + 2 + 10 + 10 + 10 = 33`" times the record bytes ([tuning guide](https://github.com/facebook/rocksdb/wiki/RocksDB-Tuning-Guide)), a worked example and not a measurement. For a 1 KB decision that is roughly 10 to 30 KB: three to ten times better than SQLite here, and three to ten times worse than a log with state in memory (inference). "Format major version upgrades are permanent." It is a large dependency.
- **Where it fits.** As the holder of current state when state outgrows memory. Below that size it does the same job as an in-memory map with more machinery. RocksDB is the same design behind cgo and is not considered further.

### 4.3 DuckDB

DuckDB "is designed to support analytical query workloads", and its 1.3 documentation says "executing many small transactions is not a primary design goal" ([concurrency, 1.3](https://duckdb.org/docs/1.3/connect/concurrency.html)). Its Go package needs cgo. It is the wrong engine for the commit path. It is a candidate reader of cold history, if sealed history is written in a columnar format it can scan (section 5.3); nothing here depends on that.

### 4.4 A replicated database as the store

- **FoundationDB** has the testing every other candidate is judged by: "before building the database itself, we built a deterministic database simulation framework" ([paper](https://www.foundationdb.org/files/fdb-paper.pdf)), and "roughly one trillion CPU-hours of simulation" ([testing](https://apple.github.io/foundationdb/testing.html)). As a store here it fails on three counts. It is a separate cluster of processes, sized at "4GB ECC RAM (per fdbserver process)" ([configuration](https://apple.github.io/foundationdb/configuration.html)), and its Go binding "requires: Go 1.22+ with CGO enabled; FoundationDB client package" ([binding](https://github.com/apple/foundationdb/blob/main/bindings/go/README.md)). So the control plane is no longer one binary and bootstraps on something it would have to run. A transaction is capped: "does not support transactions running for over five seconds" and "cannot exceed 10,000,000 bytes of affected data" ([known limitations](https://apple.github.io/foundationdb/known-limitations.html)). And it is an ordered key-value store with no history ("If it needs long-running read snapshots, it can perform versioning in a layer"), whose typed layer, the Record Layer, "is a Java library". Types, references, history and queries are still written here. What to take from it is the method, not the system.
- **One detail of FoundationDB bears on this study.** Its storage servers keep "an unversioned SQLite B-tree and in-memory multi-versioned redo log data. Only mutations leaving the MVCC window (i.e., committed data) are written to SQLite" ([paper](https://www.foundationdb.org/files/fdb-paper.pdf)). The best-tested distributed store uses SQLite as a lagging view behind a log, with recent versions in memory.
- **etcd itself** is this design's shape with a smaller model: a Raft log, a page file applied in batches, state sized to memory. It has revisions until compaction, key and prefix watches, and none of requirements 3 to 6.
- **CockroachDB and TiKV.** CockroachDB is one binary but cannot be linked into another, and has been under a proprietary license since November 2024 ([store-options.md](store-options.md), E). TiKV needs its placement driver beside it. Both are built for a scale this design does not have.
- **Postgres** has the best SQL and row-level security of any candidate. It is a second system whose failover needs a consensus store of its own, which is the circle requirement 7 forbids ([ADR 0009](../adr/0009-sqlite-under-raft-in-process.md), Considered Options). Patroni's own Raft mode, which would have removed that dependency, is marked "Raft (deprecated)": "We will do our best to maintain it, but take neither guarantee nor responsibility for possible issues" ([release notes](https://github.com/patroni/patroni/blob/master/docs/releases.rst)). This study found no control plane that ships and supervises its own Postgres with consensus failover and no outside store. Postgres has no system-versioned tables, so history is built by hand there too. It checksums pages ("each data page includes a checksum that is updated when the page is written and verified each time the page is read", [checksums](https://www.postgresql.org/docs/current/checksums.html)), which like SQLite's shim cannot see a stale page (inference).
- **rqlite and dqlite** replicate statements and pages. [store-options.md](store-options.md) covers why neither fits.

If the one-binary requirement were dropped and the scale were a hundred times larger, the answer would be FoundationDB under a typed layer, as Snowflake uses it for metadata. Neither condition holds.

### 4.5 Designs built around a log

- **Datomic** is the nearest model. "Datomic transactions add datoms, never updating or removing them", and "transactions are totally serialized, only one transaction can occur at a time in a given database". "The log contains the complete history of the database, in chronological order." Each index is "an immutable, persistent tree", and "the segments of an index are immutable and can be cached anywhere". Recent facts sit in a memory index that "must be rebuilt from scratch from the log every time a process loads a database", and "every so often, Datomic will perform a background indexing job" that merges it into the durable tiers ([overview](https://docs.datomic.com/datomic-overview.html), [background indexing](https://docs.datomic.com/indexes/background-indexing.html)). A query runs against a database value filtered `as-of` a past point. Jepsen "found no evidence of safety bugs in Datomic", and did "not evaluate excision or historical queries" ([Jepsen](https://jepsen.io/analyses/datomic-pro-1.0.7075)). Its lesson on forgetting is in [state-model-prior-art.md](state-model-prior-art.md): excision is asynchronous, proportional to the database, and leaves a permanent record.
- **Delos** is the nearest control-plane precedent: "a database that stores control plane state for Facebook", built because "Facebook needed a table store for its core control plane services", with "low dependencies on other services" among its requirements. "Each Delos server maintains a local copy of state in RocksDB and keeps this state synchronized via state machine replication (SMR) over the VirtualLog." A read "synchronizes its local state with the VirtualLog until that position" and then runs "on the local RocksDB snapshot". It "reached production within 8 months, and 4 months later upgraded its consensus protocol without downtime" ([Balakrishnan and others, OSDI 2020](https://www.usenix.org/conference/osdi20/presentation/balakrishnan)). The log is the store, the engine is a view, and the protocol under the log could be replaced because nothing above the log knew it. Delos appends transactions and executes them on each server; this design replicates results, which ADR 0020 requires.
- **Borg** kept the log for more than recovery. "Each replica maintains an in-memory copy of most of the state of the cell", and "the Borgmaster's state at a point in time is called a checkpoint, and takes the form of a periodic snapshot plus a change log kept in the Paxos store. Checkpoints have many uses, including restoring a Borgmaster's state to an arbitrary point in the past ...; building a persistent log of events for future queries; and offline simulations" ([Borg](https://research.google.com/pubs/archive/43438.pdf), section 3.1). Its simulator, Fauxmaster, reads those checkpoint files. That is history, restore and rehearsal from one checkpoint and one log, in 2015.
- **Nomad, Consul and Kafka's KRaft** keep control-plane state in memory, fed by a replicated log, with snapshots. Nomad's in-memory store "allows Nomad to continue accepting new transactions even while old state is being snapshotted". Kafka's brokers "simply consume metadata events from the event log", and a controller snapshot is written "from memory" ([KIP-500](https://cwiki.apache.org/confluence/display/KAFKA/KIP-500%3A+Replace+ZooKeeper+with+a+Self-Managed+Metadata+Quorum)). Consul replaced the page file under its own Raft log because "the BoltDB LogStore is a copy-on-write BTree, which is not optimized for append-only, write-heavy workloads" ([Consul](https://developer.hashicorp.com/consul/docs/agent/wal-logstore)). ADR 0009 names this family as the fallback. None of them keeps the log as history, and none offers SQL.
- **TigerBeetle** is the model for storage faults and for testing, not for layout.
  - **Its fault model.** It "assumes that the disk can fail and that the data can be physically lost eventually even if the original `write` and `fsync` completed successfully", and then "transparently repairs faulty disk sectors using identical data present on the other replicas". "Checksums are stored outside of blocks themselves. This is important to protect from misdirected IO: one failure mode for disks is to store correct data at a wrong offset, a failure which cannot be detected using only internal checksums." Its log entries "are hash chained" ([ARCHITECTURE.md](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/ARCHITECTURE.md)).
  - **What an outside test found.** Jepsen flipped bits, moved chunks "to simulate misdirected writes", and "took snapshots of chunks of the file, then restored them later, to simulate lost writes". TigerBeetle "recovered from bitflips and other kinds of file corruption in almost every part of a node's data file, so long as corruption was limited to a minority of nodes". Its limits: "Rolling back all four copies of a node's superblock to an earlier version can permanently disable a TigerBeetle node... TigerBeetle considers this outside their fault model, and we concur"; an upgrade between two releases panicked with `checkpoint diverged` because "they lacked fuzz tests for cross-version upgrades"; and it had "no story for replacing a failed node" ([Jepsen](https://jepsen.io/analyses/tigerbeetle-0.16.11)). The repairs need another member. A whole file that goes back in time is outside the model even there.
  - **What it cost.** "We shipped production in 2024, after 3.5 years of development" ([TigerBeetle](https://tigerbeetle.com/blog/2025-10-25-synadia-and-tigerbeetle-pledge-512k-to-the-zig-software-foundation/)), by a funded team.
  - **Why its layout does not transfer.** A single data file of 512 KiB blocks, a forest of LSM trees, direct I/O and static allocation exist to hold more data than memory at a very high rate with a fixed schema. This design has small data, a low rate and a schema that changes.
- **Protocol-aware recovery.** Alagappan and others found that "most log-based systems conflate these two cases: they treat a mismatch as a crash. On a mismatch, they discard the corrupted entry and all subsequent entries, losing the data." And then: "although the faulty node detects the corruption, it truncates its log, losing the data locally. When this node forms a majority along with other nodes that are lagging, data is silently lost, violating safety. We find this safety violation in ZooKeeper and LogCabin." Their fix "guarantees that if there exists at least one correct copy of a committed data item, it will be recovered or the system will wait for that item to be fixed" ([FAST 2018](https://www.usenix.org/system/files/conference/fast18/fast18-alagappan.pdf)). The first build already applies the first half: a bad record with a good one after it is damage, not a torn tail, and the member refuses to start. etcd does the same and no more: its log repair "tries to repair ErrUnexpectedEOF in the last wal file by truncating", and a checksum mismatch elsewhere fails the open ([etcd wal](https://github.com/etcd-io/etcd/tree/main/server/storage/wal); the second half is inference from the source).
- **Raft and Viewstamped Replication.** Raft's persistent state is "updated on stable storage before responding to RPCs" ([Raft](https://raft.github.io/raft.pdf), figure 2), so its proof rests on the disk. Viewstamped Replication Revisited "does not require any writing to disk" and "uses replicated state to provide persistence", at a stated cost: "If all replicas were to fail simultaneously, [state] will be lost". Its primary "is chosen round-robin" ([Liskov and Cowling](https://hdl.handle.net/1721.1/71763)). Howard and Mortier conclude that Paxos and Raft differ "only in their approach to leader election" ([arXiv](https://arxiv.org/abs/2004.05074)). TigerBeetle's author puts the practical point this way: "most implementations of RAFT and Paxos can fail badly if your disk loses a prepare, because then the stable storage guarantees, that the proofs for these protocols assume, is undermined" ([comment](https://news.ycombinator.com/item?id=34959791)).
- **How often drives do this.** In 1.53 million enterprise and nearline drives over 41 months, checksum mismatches appeared on 0.86% of nearline and 0.065% of enterprise drives, and lost or misdirected writes were "detected in a total 365 disks" ([Bairavasundaram and others, FAST 2008](https://www.usenix.org/legacy/events/fast08/tech/full_papers/bairavasundaram/bairavasundaram.pdf)). Those are rare. The home disk's fault is not: volumes on the same NAS returned from a flush with about 35 seconds of writes still in memory ([store-incident-replay.md](store-incident-replay.md), section 2). For this project the lying flush is the common case and bit rot the rare one.

## 5. The log as the store: a purpose-built design

What follows is a design sketch from this study, not a measured system. Every number in it is inference unless it cites a measurement.

### 5.1 What is on disk

Four kinds of file, none ever overwritten in place.

- **The live log.** Segments of records, as `internal/store/raftlog` writes today (length, CRC32C, type, body), preallocated. Each record gains the hash of the previous record, so the log is one chain from the bootstrap entry. This is the only file synced on the commit path.
- **Checkpoints.** A checkpoint is current state at one log index: rows grouped by tenant, then kind revision, then identity, in the entry's own value encoding, in blocks with a checksum each, and a footer with the block index, the chain hash at that index and a hash of the file. It is written in the background from an immutable view of memory, synced, then named in a small manifest. Two are kept.
- **Sealed history.** When a log segment is closed and a checkpoint covers it, a background step rewrites its entries into history files: one per top-level tenant, retention class and time window, sorted by kind revision, identity and revision, compressed, with a block index, the entries' hashes and a footer. Then the raw segment is deleted. The files are immutable. Retention deletes them whole; the cold tier is the same file in the bucket; a new member, a backup and a fork copy them as they are.
- **The manifest.** A short file, replaced by write, sync and rename, that names the live segments, the checkpoints and the history files with their hashes. Because every other file is written once and named with its hash, a stale or misplaced file fails its hash; none of them can go back to an older valid copy of itself. The manifest can. An older manifest names an older checkpoint, from which the same log leads to the same state, or it names a file since deleted, and the member rebuilds the manifest from the files' own footers.

**In memory:** for each tenant and kind revision, an ordered map from identity to row, with the secondary indexes, the reference index, and the request, changeset and approval tables as further maps. The maps are persistent (copy-on-write): taking a consistent view is a pointer copy, and a view holds back nothing but memory. Roots of the last few hundred log indexes are kept, so a read as of a recent point is also a pointer copy.

### 5.2 A decision's write path, and what it costs

1. Admission evaluates the decision against an immutable view of memory and builds the entry, as now.
2. Raft appends it to the live log. One sync covers every entry that arrived during the previous sync.
3. Each member applies it to its maps: a few map updates, no I/O.
4. The reply goes out. Nothing else is on the path.

- **Syncs.** One per batch, on the log. Commit latency is the drive's sync plus a round trip to one follower, which is the floor for any durable store on that drive. On the home disk that is 1.5 ms at the median and 60 ms at the 99.9th percentile, whatever the size of the state.
- **Drive writes per decision.** The entry once in the log; once more, compressed, in a history file; and a share of the next checkpoint. A checkpoint is taken when the log written since the last one equals the size of the state, so its share is at most the entry's size again. For a 1 KB entry that is about 3 KB, and about 6 KB at low rates, where each sync rewrites a partly filled 4 KiB block. Against the measured 100 KB that is 15 to 30 times less: about 80 to 150 GB a day at 300 decisions a second in place of 3.4 TB. Three members write three times that, not three times 100 KB.
- **The knob.** A later checkpoint means fewer drive writes and a longer start. Today's snapshot is the opposite extreme: a full copy every 10,000 entries, which at 858 MB is 86 KB an entry on top of the checkpoint writes (ADR 0009, Consequences).
- **Start.** Every start loads the newest checkpoint and replays the log after it. There is one start path, not a trusted one and a rebuild. It should take under a second at homelab size and tens of seconds at 1,000,000 objects, bound by decoding. Today a rebuild takes 2.2 to 4.9 s at any size and a clean start under a second, so large clusters start more slowly in this design.
- **Memory.** All current state is resident: roughly 1.5 to 3 KB an object in Go, so about 50 MB at 20,000 objects, 2 to 3 GB at 1,000,000 and 5 to 9 GB at 3,000,000. The measured SQLite member held 170 to 350 MB at homelab size. A multi-gigabyte heap of small objects also costs garbage-collector time, which rows packed into byte slabs would cut.

### 5.3 History, "as of" reads, subscriptions and explain

- **A subscription is a tail of the log.** The durable feed stage 3 plans is the sealed files themselves. A cursor resumes from any index still retained, and resets only when it is older than retention. Today it resets after the last snapshot.
- **An object's history** is read from the history files. Each row in memory holds the log index of its latest revision. Each history file's index answers "the revisions of this identity in this window", for live objects and for objects since retired, so an object's history is one lookup per window it was written in.
- **As of a recent point** (inside the retained roots): a pointer copy, then the ordinary read.
- **As of an older point:** load the newest checkpoint at or before it, or a checkpoint kept for the purpose, and replay sealed history up to the point into a throwaway state, cached for reuse. Milliseconds at homelab size, seconds at 1,000,000 objects. This is slower than today's 0.06 ms indexed point read and 3 to 5 ms joined read ([spike-store.md](spike-store.md), layouts), and it is the main thing this design gives up. Section 2 argues the need allows it.
- **A query over a span** ("every decision about this workload yesterday") scans the blocks of the history files in the span, using each file's index.
- **Explain** follows identities and log indexes that entries already carry (changeset, decision, request, cause). It reads memory for the present and history files for the past, hot or cold, by the same code.
- **Backup** is the same files. Sealed history is uploaded once per file, the live log is tailed, and a restore to any retained index is a checkpoint plus history up to it, under a new recovery generation.

### 5.4 Kinds and migrations

- **A kind revision is a descriptor in memory.** Adding one allocates an empty map. There is no schema to parse, so the 0.78 s reparse at 5,000 kinds, the 87 to 803 ms for a change that adds a column, the budget of schema objects and the 1,000-field cap all go. A cap on fields stays as the design's own choice.
- **A compatible change** rewrites nothing: a row carries its kind revision, and a missing field reads as its default.
- **A large migration** uses the entries ADR 0002 already defines. Chunks build the new revision's map beside the old one, where no reader can see it; the switch entry swaps one pointer. The log protocol does not change.
- **History is never migrated**, and here it cannot be: sealed files are immutable and every row names its kind revision. ADR 0002's rule becomes a property of the files.
- **Indexes are private to a member's binary.** Adding one is a code change that rebuilds at start, not a change to replicated layout.

### 5.5 Tenant queries and isolation

The contract of ADR 0012 stays: a restricted SELECT, one visibility rule, a result that names its read point. What changes is where it runs.

- **Each query worker holds a read copy for one top-level tenant**, built from that tenant's part of a checkpoint and kept current by a tail of the log that the control plane filters before sending. The copy is an in-memory SQLite database inside the worker, and the server's compiled SQL runs on it. SQLite does here what it is good at, with nothing durable in its care.
- **Row isolation becomes physical.** Another tenant's rows are never in the worker's memory, except objects offered to this tenant. A compiler defect can no longer return them. No layout is shared, so the timing channel of ADR 0012 closes without the write cost that left it open. Shared processors and memory still leak totals.
- **The writer is never held up.** A reader holds back no checkpoint, because there is no write-ahead log to reset. A worker that falls behind is dropped and rebuilt. "Where tenant queries read", the choice that blocks stage 3, is answered: on a per-tenant copy fed from the log.
- **What gets harder.** A copy costs memory and build time for each tenant that queries, so idle copies are evicted. A grant or an offer that changes rebuilds or patches a copy. A query by an administrator across all tenants needs a copy of everything. A query as of an old point builds a copy for that point. Reading your own write means waiting for the tail to reach its index. Each of these is new code, and each is a cost the current design does not have.
- **Two alternatives.** SQLite virtual tables over the in-memory maps give SQL with no copy (`modernc.org/sqlite/vtab` and `ncruces/go-sqlite3` both offer them), but the query then runs inside the control plane, which ADR 0022 rejects. A hand-written executor for the subset (one SELECT, joins along references, filter, group, order, limit) removes SQLite altogether and charges every row to a budget, at the cost of owning a planner. Start with the copy; it keeps the compiler stage 3 would write anyway.
- **This is also possible with SQLite as the writer.** Nothing stops per-tenant copies fed from the log today. The difference is that today they would be a second copy beside a file that already costs 100 KB a decision.

### 5.6 Corruption, lost flushes, and whether Raft is still the right protocol

- **Bit rot and torn writes.** Every record, block and file has a checksum. A torn tail is cut by the rule the first build already has.
- **Misdirected and stale writes.** No file is overwritten, and each is named by its hash in the manifest or the chain. A block from the wrong place or an older time fails. The class of fault SQLite cannot see (a page that went back to an older valid copy) has nothing to happen to. This is the same idea as TigerBeetle's "checksums are stored outside of blocks themselves".
- **Repair.** Sealed history files hold the same entries on every member, so members can compare entry hashes and fetch a damaged file from a peer or from the bucket. A member can scrub its files in the background.
- **Divergence.** Each member keeps a running hash of its state. The leader writes the hash at an index into the log from time to time, and a member whose hash differs halts. Requirement 8 is then checked while running, not assumed. This could be added to SQLite too.
- **What no design on one disk can do.** If the disk loses acknowledged flushes at the tail, what remains is a valid shorter log. One member cannot know. TigerBeetle puts a whole file rolled back in time outside its fault model, and Jepsen agreed. [store-incident-replay.md](store-incident-replay.md), section 5, stands for any engine: an earlier whole state, not the acknowledged one.

**Raft.** Keep `etcd-io/raft`, and change two things around it.

- **Compaction becomes sealing.** Raft needs only the entries a follower may still be sent. What happens to older entries is the store's business, and `etcd-io/raft` leaves storage to its user ("both network and disk IO are left to the user"). A follower too far behind is sent a checkpoint and history files, which are logical and hashed, in place of a database copy.
- **Raft assumes that what was synced stays.** That assumption is the weak point on the disks this design must run on. ADR 0009 says of a member that lost log entries: "With three members, the entries it removed are still on a majority, which a member that lost them rejoins and catches up from; this is inference." The inference is unsafe in general. Take members A, B and C, and an entry committed on A and B that C has not yet received. B's disk loses the entry and B restarts. A is cut off. C stands for election; B's log is now no longer than C's, so B votes for it; C leads without a committed entry. One disk fault and one network fault lose acknowledged state, on any engine. This is the safety violation the protocol-aware recovery paper found in ZooKeeper and LogCabin (section 4.5), reached here by a flush that lied in place of a truncation. The cheap rule: a member that starts after an unclean stop does not vote until it has caught up with a leader elected after it started, and a member that finds damage inside its log rejoins under a new identity. The rule is this study's and has not been modelled. Its cost is the one Viewstamped Replication states: a cluster whose members all stop uncleanly at once has nobody allowed to vote, so the rule needs a way out for that case. It belongs with the protocols AGENTS.md lists for a model checker, before a second member is built.
- **Viewstamped Replication** with protocol-aware recovery, as TigerBeetle runs it, is what a team would choose when writing the protocol and its simulator from nothing. This study did not look for a production library of it for Go and knows of none. Delos's lesson applies too: keep the protocol behind the log's interface, and it can be changed later without touching what reads the log. For one owner, `etcd-io/raft` is the most tested part of the whole stack ("its behavior should be deterministic", and etcd, CockroachDB and TiKV run on it), and replacing it would add the largest risk for the smallest gain. Raft stays.

### 5.7 What keeping the log commits to

- **The formats become permanent.** The entry format already has to be decoded by every later release for as long as entries are stored (ADR 0009). Kept history makes that as long as retention, which for declared objects may be forever. ADR 0002 has already accepted the larger half of this: "History is never migrated", so old kind revisions stay readable for as long as history lasts. The addition is the entry's envelope and the history file's layout. Sealed files can be rewritten into a new layout in the background, because the hashes that matter are of entries, not of files. Entries cannot be rewritten without breaking the chain, so their decoders are kept.
- **Bytes.** At about 1 KB an entry (a decision stores about 930 bytes; [store-evolution.md](store-evolution.md) uses 1.5 kB, which raises each figure by half), uncompressed and before roll-ups, for one member:

  | Decisions a second | Cluster | A day | A year |
  |---|---|---|---|
  | 0.5 | 5 nodes | 43 MB | 16 GB |
  | 2 | 20 nodes | 173 MB | 63 GB |
  | 10 | 100 nodes | 0.86 GB | 315 GB |
  | 12 | the small cluster's rate in the incident replay | 1.0 GB | 380 GB |
  | 300 | a few thousand nodes | 26 GB | 9.5 TB |
  | 2,000 | the probation's rate | 173 GB | 63 TB |

  So decisions cannot be kept without bound, even at home. Declared history can: a thousand changesets a day at 2 KB each is under 1 GB a year. The log is therefore kept by class, which is why sealing splits it. Records are kept as policy says, decisions for a window and then rolled up or dropped, as [store-evolution.md](store-evolution.md), section 3, already proposes. Compression of rows that repeat their facts should give several times; not measured.
- **The chain must survive deletion.** A record's hash covers its header, and the header holds the hash of its payload. A payload can then be dropped (a decision past retention, a redacted value) and the chain still verifies. The chain of headers is about 50 bytes an entry and is kept as long as any payload of its window, then reduced to one hash a window.
- **Deleting a tenant's data.** History files are per top-level tenant, so deleting a tenant, or shortening one tenant's retention, deletes whole files on each member and in the bucket. Removing one value is a redaction entry that each member applies by rewriting the one history file that holds it, leaving the payload's hash and a record of who, when and why; the outcome names the copies done, as [store-evolution.md](store-evolution.md), section 4, asks. Values marked erasable are encrypted under a key per person before they enter an entry, as that section recommends, so destroying the key reaches every copy, backups included. Backups taken earlier keep an unmarked value until they expire. None of this is easier than in SQLite, where the same note found a redaction needs a `VACUUM INTO` on each member in turn. It is more exposed: a kept log makes "delete" a designed operation from the first day, where a database lets it look solved.
- **The live window still has raw segments.** A value is in the live log until its segment is sealed, so redaction of a very recent value waits for the seal.

### 5.8 How it would earn trust

What the best-tested systems do, and what one owner can afford.

| System | What it does | What to take |
|---|---|---|
| SQLite | "100% branch test coverage" and MC/DC; "crash testing is done in simulation" through "an alternative Virtual File System"; I/O errors and out-of-memory injected at every point; fuzzers at "about one billion test mutations per day" ([testing](https://sqlite.org/testing.html)) | All file access behind one interface. A test filesystem that fails, tears and drops writes at every call. Coverage of the recovery paths, which are small here |
| FoundationDB | The simulator came first; one process simulates the cluster, the network and the disks, including "the corruption of unsynchronized writes when machines reboot"; faults are seeded and replayable | Write the fake disk, clock and network before the store. Every failure reproduces from a seed |
| TigerBeetle | "All non-deterministic parts of the system are stubbed out. This includes the clock, network, and disk operations"; it "may drop and reorder packets, partition the network, or corrupt reads and writes"; one thread; "it keeps these assertions on, even in production" ([VOPR](https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/internals/vopr.md)). Jepsen still found a divergence between two releases, for lack of "fuzz tests for cross-version upgrades" | The store's core as one thread of steps with I/O at the edges. The state hash in the log. Checks left on in production. Simulated runs that mix two releases, which ADR 0020 needs anyway |
| Pebble | A strict in-memory filesystem whose unsynced changes "are discarded" on `ResetToSyncedState`; metamorphic runs across configurations | The same strict filesystem, written here or borrowed. The same entries applied by two implementations must agree |

- **What Go allows.** `testing/synctest` is generally available since Go 1.25 and gives a fake clock, but "I/O is not durably blocking", "mutexes are not durably blocking", and when two goroutines wake together "it's unpredictable which of the two goroutines will run first" ([Go blog](https://go.dev/blog/testing-time)). So Go gives simulated time, not a deterministic schedule. The route that works is the one `etcd-io/raft` takes: "the library models Raft as a state machine". The log writer, the applier, the checkpointer and the sealer are written as steps driven by one loop, and the simulator is that loop with a seed. One team that tried the general route in Go reported: "We don't want to claim that the approach we ended up using achieves 100% deterministic execution of any Go program" ([Polar Signals](https://www.polarsignals.com/blog/posts/2024/05/28/mostly-dst-in-go)).
- **A small project can afford:** the file interface and a strict fake with faults (lost unsynced data, torn tails, flipped bits, a file returned stale, a flush that lies for a window); a reference model, a map and a list, compared with the store after every step of a random run with crashes; the SQLite implementation as a second oracle for every `View` call, for as long as it exists; a linearizability checker (Porcupine) over recorded histories; a model in TLA+ or Quint of the rule in section 5.6; and the fault emulator already built (`experiments/store-faults`) for the real filesystem.
- **It cannot afford** Antithesis (its Teams plan is listed at 2,999 US dollars a month; [pricing](https://antithesis.com/pricing/)), a Jepsen engagement, or a fuzzing fleet.
- **The honest limit.** SQLite has 92 million lines of tests and twenty-five years. TigerBeetle took a funded team 3.5 years to reach production. Delos took a team at Facebook 8 months, with RocksDB as its engine. This store would have one author and months. What makes that tolerable is how little there is to get wrong: no page is updated in place, no tree lives on disk, nothing is merged, no space is managed, and the log, which is the only thing that must not be lost, is the part the first build already has. A defect in a view costs a rebuild from the log. A defect in the log is fatal under any engine.

### 5.9 What must be built, what can be borrowed, and the language

| Part | Build or borrow | Rough size |
|---|---|---|
| Replication | Borrow `etcd-io/raft`, as now | 0 |
| The live log | Have it (`raftlog`, 714 lines). Add the chain and sealing | 300 lines |
| History files: writer, reader, index, retention, manifest | Build | 1,500 to 2,500 |
| In-memory state: the `View` methods, indexes, references | Build. Borrow a copy-on-write B-tree (`tidwall/btree`: "O(1) snapshots") or write one | 1,500 to 2,000 |
| Checkpoint writer and loader, start and recovery, scrub | Build | 1,200 |
| Tenant read copies | Build the feed and lifecycle. Borrow SQLite as the engine, and stage 3's compiler | 1,000 beyond stage 3 |
| Simulator, strict fake filesystem, reference model | Build. Pebble's `vfs` is a model for the fake | 2,000 |
| Compression, hashing | Borrow (zstd, SHA-256 or BLAKE3, CRC32C) | 0 |

About 8,000 to 10,000 lines of Go, of which about 2,800 replace SQLite-specific code that exists and more replace code stage 3 would otherwise write (history tables, partitions, DDL migrations). Not borrowed: `hashicorp/raft-wal`, which says "we don't validate checksums on every record read" and "can't do anything about a lying hardware device"; go-memdb, whose radix trees and coarse watches fit Nomad's model better than typed kinds.

**Language: Go.** The store runs inside the control plane. Its largest gains (simulating the whole control plane in one process, one static binary, no foreign-function boundary) need the store and the control plane to share a language and a scheduler. Go's costs here are the garbage collector on a large heap and a scheduler that is not deterministic; both are handled by design (rows in slabs, a single-threaded core). If the whole control plane were being started again by a team, Rust would be worth the argument: no collector, mature simulation runtimes (madsim: "a Rust async runtime similar to tokio, but with a key feature called deterministic simulation"; turmoil), and DataFusion as a query engine. Zig bought TigerBeetle static allocation and direct I/O, which this workload does not need. A second language for the store alone would lose more than it gains.

## 6. What each option opens up for the cluster's design

| | SQLite under the log (now) | Pebble under the log | The log as the store, state in memory |
|---|---|---|---|
| Drive writes a decision | About 100 KB, measured | 10 to 30 KB (inference) | 3 to 6 KB (inference) |
| On the commit path | The log's sync, then SQLite's commit, with checkpoint steps beside it | The log's sync; compaction beside it | The log's sync only |
| History | Tables in the writer's file; the only copy | Keys in the same tree, or separate files | The log itself, sealed; one copy on every member, comparable by entry hash |
| Subscriptions | A tail of the last 10,000 entries, then a durable feed still to be built | The same | A tail of the kept log, from any retained cursor |
| As of an old point | Fast (0.06 ms a point, 3 to 5 ms a join) | Fast with versioned keys | Slow first read (a rebuild), then cached |
| Tenant isolation in queries | A compiler over shared tables; timing channel open | Keys lead with tenant; an executor or projection still needed | A separate copy per tenant; channel closed by construction |
| Readers and the writer | A reader holds back checkpoints; a policy and a gate bound it | A snapshot pins files | A reader pins memory |
| Kind changes | DDL in the apply transaction; whole-schema reparse; budgets | No schema | No schema |
| Indexes | 20 to 40 KB of drive writes each, a decision | LSM cost each | Memory only |
| A reverted block | Not detected; rebuild after every unclean stop | Files are immutable and checksummed | Cannot occur; files are named by hash |
| Upgrades | The file's layout is replicated state under expand and contract | Format versions are one-way | Only entry, checkpoint and history formats are shared; indexes are private |
| A new member | A copy of the database file | A copy of the tree's files | A checkpoint and history files, from any member or the bucket |
| Backup | SQLite's backup interface; restore is a file | Checkpoint of the tree | The sealed files, uploaded once each; restore to any retained index |
| Nested clusters and forks | `VACUUM INTO` (4.5 s at 907 MB, as a long reader), then trim | A checkpoint of the tree | A checkpoint and one tenant's history files; in process, a fork is a pointer |
| Simulating the control plane | The engine does its own file I/O; faults need FUSE and real time | Pebble's `vfs` can be faked | Everything behind one fake disk, clock and network, in one process |
| Memory | The cache; state can exceed it | The cache; state can exceed it | All current state, resident |
| Start | Under 1 s clean, 2 to 5 s after a kill | Fast | Grows with state: under 1 s to tens of seconds |
| Ad hoc inspection | `sqlite3` on the file | A tool | A tool, or an export to SQLite |
| Code owned here | The replication layer and the code around the file | The same, plus encoding and queries | The same, plus views, checkpoints and history files |

**What the design could not do, or could do only badly, on SQLite.**

- **Close the timing channel between tenants.** It cost a third of the write rate and was not done. With per-tenant copies it is closed.
- **Keep a decision's drive cost near its size.** Page writes are in the format. On a NAS or an SD card this decides whether the design runs at all above homelab rates.
- **Let a tenant query run without a rule protecting the writer.** Every option for "where tenant queries read" in ADR 0009 either holds back checkpoints or doubles the writes.
- **Resume a subscription from an old cursor without a second feed.** The log is gone after each snapshot.
- **Detect a reverted block without rebuilding.** The rebuild at every unclean stop is the workaround.
- **Simulate the store's failures with the rest of the control plane, from a seed.** The incident replay needed a privileged pod, FUSE and real time, and was stopped unfinished.
- **Leave indexes and physical layout out of the upgrade rules.** With a database file as the snapshot, release N must run on whatever layout release N+1 wrote ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md)).
- **Thousands of tenant kinds** without a budget of schema objects or a second layout ([ADR 0012](../adr/0012-sql-over-a-logical-schema.md), Open).

**What it makes easier across the design.**

- **Nested clusters and rehearsals** ([ADR 0021](../adr/0021-nested-clusters.md)). "A tenant's history can be forked at a revision" becomes a copy of that tenant's files and a checkpoint cut. A what-if plan against real state is a pointer copy in the control plane.
- **Bundles and endorsements** ([ADR 0005](../adr/0005-no-hub-above-clusters.md)). An endorsement can name a log index and its chain hash, so what a cluster vouches for can be checked.
- **Audit.** A hash-chained log is tamper-evident; a signed hash a day is an audit record.
- **The cold tier.** "Older history moves to a built-in bucket" is an upload of files that already exist, read by the same code.
- **Three members.** Followers apply in memory, so apply lag from SQLite's writes, and their effect on the log's own sync (4.2 ms to 10.8 ms on the shared disk), go.

**What a purpose-built store makes harder.**

- **Tenant SQL** moves from a property of the store to a consumer of the log, with a copy's lifecycle, memory and freshness to manage (section 5.5).
- **Old as-of queries with joins** become seconds, not milliseconds, on first use.
- **The cluster's size is bounded by memory**, and start time grows with it.
- **Inspection and repair lose a universal tool.** The binary must export to SQLite and read its own files offline.
- **Deletion is a designed operation** across a kept log, sealed files, the bucket and backups.
- **Every defect is this project's**, with no upstream to report to.
- **The formats are permanent sooner.**

## 7. Recommendation

### With no constraint

1. **The log as the store, with current state in memory, sealed history, per-tenant read copies, and storage-fault rules around the protocol**, built simulator-first by a small team. It fits the data (small state, append-only history), puts one sync on the commit path, makes every reader a tail, and can be tested as one deterministic system. Nothing existing does all of it in one binary; Datomic, Delos and Borg's checkpoints are the nearest.
2. **The same log with Pebble holding current state**, when state outgrows memory. It is CockroachDB's storage shape without its SQL, and the growth path of (1), not a rival.
3. **SQLite under the log, as now**, with the C library, the checkpointer and the rebuild. It works at the measured sizes and it supplies SQL. It pays for that with page writes, the tail, the reader rules, the schema limits and a file whose reverted pages it cannot see.
4. **An external database.** FoundationDB first among them for its testing. All fail the one-binary requirement, and none supplies history or types.

### For this project as it is

1. **Keep SQLite through the first build, and make the log the store around it now.** Before stage 3: keep and chain the log (step 1 of section 1), and define the logical checkpoint. In stage 3: serve history and the durable feed from the kept log, and run tenant queries on per-tenant copies fed from it. After the first build, and only if the experiment below says so: move current state into memory behind the same interface, shadowed by SQLite until they agree. Reasons: no demonstration is delayed; stage 3's blocking choice is settled; nothing built is thrown away; each step is small enough for one owner to verify; and SQLite stays where its testing counts, as a query engine over a copy.
2. **Write the purpose-built store before stage 3.** The same destination, sooner. It delays the demonstrations by the whole of section 5.9, with no second implementation to check against, and it bets the experiment's result before running it.
3. **Build stage 3 as planned.** The least work now. It makes SQLite the only holder of history, ties a security boundary to its tables, and leaves the 100 KB a decision, the reader rules and the timing channel in place. Each stage built on it raises the cost of (1).

### The cheapest experiment that tells them apart

- **E1, no new code.** Rerun the sizing study's harness ([store-sizing.md](store-sizing.md), "How to rerun") with the member's database on a RAM disk and the Raft log on the real drive with full flushes, and the snapshot interval raised. Rates 300, 1,000 and 2,000 a second on the 200,000 and 1,000,000-object seeds, ten minutes, three times; then once on the emulated NAS disk at 12 a second. Record p99, bytes written per decision, and the log sync's own p99. This is the floor for any view-of-the-log design on these drives, with SQLite's processor cost still in it, so it understates the gain. One earlier run points the same way: with three members on the shared virtual disk and a 279 MB database, putting SQLite's files in memory took p99 at 2,000 decisions a second from 201 ms to 68 ms, and to 42 ms with etcd's order of sending before syncing (ADR 0009).
  - **If p99 at 1,000 a second on 200,000 objects is still over 50 ms**, the log's own sync is the limit and no store fixes it. The latency case for a new store is then gone, and only the drive-write case is left.
  - **If it passes and bytes per decision fall below about 10 KB**, the prize is real. Go to E2.
- **E2, a second implementation.** Write an in-memory `Store` behind the existing interface (maps, a naive checkpoint, no history files) and run `stage1.sh` and `stage2.sh` against both. It measures what E1 cannot: resident memory per object, start time against state size, apply rate on replay, and how many lines the switch really takes. It also proves or disproves ADR 0009's claim that "replacing the engine is possible", which has never been tested with a second engine. Whatever the result, the second implementation stays as a test oracle.
- **What would change the ranking.** Memory above about 5 KB an object, or a start over a minute at 1,000,000 objects, moves option 2 of the unconstrained ranking (Pebble) up. A need for fast joined queries at old points, stated by someone running a cluster, argues for keeping history indexed in an engine.

### What switching costs

- **Now:** about 2,800 lines replaced, three verifier attacks retired, the checkpoint and sizing studies kept as the baseline, and ADR 0009, ADR 0012, ADR 0002, ADR 0022, design.md and CONTEXT.md changed in one commit.
- **After stage 3 as planned:** the above, plus the query compiler and its attacks, history that must be exported from SQLite before it can be read elsewhere, the DDL migration path and its crash tests, and the query workers.
- **After a second member:** the above, plus a snapshot format in use between members and in backups, and a physical layout under the upgrade rules.

## 8. What this means for the ADRs

Sentences for the maintainers to place. This study edited no ADR.

- **[ADR 0009](../adr/0009-sqlite-under-raft-in-process.md):** "The log's entries are kept: at each snapshot, closed segments are sealed into history files, not deleted. Each record carries the hash of the one before it." "A member's recovery point is defined as a logical checkpoint and the log after it; the database copy is a fast path." "The ways an entry can fail are fixed by the entry format, not by the engine." "A member that starts after an unclean stop does not vote until it has caught up with a leader elected since." Move the 1,000-field cap, the one-index rule and the partition size under a heading for limits of the current engine. Under Open, "Where tenant queries read" gains a fourth option: a per-tenant copy fed from the log.
- **[ADR 0012](../adr/0012-sql-over-a-logical-schema.md):** the subset's semantics are stated without reference to SQLite, with a file of queries and answers. The physical table per kind revision, the partition-aware SQL and the schema-object budget are the current engine's. The sentence on clustering says the channel is open in the current engine, not in the design.
- **[ADR 0002](../adr/0002-one-revision-per-kind.md):** an as-of read outside the hot window may take seconds and says so.
- **[ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md):** "the store's own layout" names the entry, checkpoint and history formats.
- **[build-plan.md](../build-plan.md):** the logical export moves from "a second control-plane member" to before stage 3; stage 3's history, feed and tenant queries are built on the kept log.

## Not verified

- **Nothing in section 5 was built or measured.** Drive writes of 3 to 6 KB a decision, memory of 1.5 to 3 KB an object, start times, compression and line counts are estimates. E1 and E2 exist to replace them.
- **Quotations.** All were collected by automated searches run for this study. Those the sourcing paragraph does not name came through a summarizing fetch tool and were not compared with raw pages; several are fragments. None was checked a second time.
- **TigerBeetle.** No official page gives its reasons for Viewstamped Replication over Raft; the quotation is its author's public comment. Its lines of code and team size were not found. Nothing read covers a cluster of one member under disk faults; that its repairs need another member is inference.
- **Protocol-aware recovery.** The paper's finding is quoted. The three-member scenario in section 5.6 applies it to a flush that lied, which is this study's reasoning, and the proposed voting rule has not been modelled or checked against the paper's own fix.
- **Viewstamped Replication Revisited** was read from a university course copy, not the publisher's site. No search was made for a Viewstamped Replication library in Go.
- **etcd's log.** That a checksum mismatch away from the tail fails the open, and that etcd never fetches a damaged entry from a peer, are read from its source, not stated in its documentation.
- **FoundationDB:** a minimum number of processes for a sensible deployment was not found. Snowflake's use is from [store-options.md](store-options.md).
- **Drive fault rates** are from enterprise and nearline disks in 2008. No figure was found for consumer solid-state drives or for a NAS that acknowledges flushes early.
- **The checksum shim and reverted pages.** The SQLite page claims bit flips only; that an older intact page passes is inference, and matches what the first build's verifier saw with `integrity_check`. How the shim treats pages read from the write-ahead log was not settled.
- **`wal2` and `BEGIN CONCURRENT`** are served from branch paths; that neither is in trunk today was not confirmed.
- **LMDB, bbolt and redb write costs.** No measured bytes-per-commit figure was found for any of them. The RocksDB figure of 33 is a worked example. WiscKey's measured figures were not retrieved.
- **Pebble:** its default checksum, its memory floor, and any measured write amplification. "Files are written once" is from general knowledge of LSM trees.
- **`modernc.org/sqlite/vtab`:** its page carried a banner that the package is not in the latest version of its module. Check before depending on it.
- **Go 1.26's `testing/synctest`,** and whether map iteration and `select` stay random inside a bubble. gosim describes itself as "an experimental project".
- **etcd's backend.** Only its two batch constants were read from source. That etcd's durability rests on its own log between those batches is from general knowledge of etcd.
- **The small cluster's rate** of about 12 decisions a second and its sync distribution are taken from [store-incident-replay.md](store-incident-replay.md) and the brief for this study.
- **The line counts** of the first build were taken with `wc -l` at commit `002ef4e`, comments included and `verify/` left out. The share of `store.go`, `member.go` and `member/apply.go` that is SQLite-specific is an estimate of half.
- **The widely repeated claim** that a storage engine takes five to ten years to mature has no primary source that this study found.

## Sources

**This repository**

- [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md), [ADR 0012](../adr/0012-sql-over-a-logical-schema.md), [ADR 0002](../adr/0002-one-revision-per-kind.md), [ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md), [ADR 0021](../adr/0021-nested-clusters.md), [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md), [design.md](../design.md), [build-plan.md](../build-plan.md).
- [spike-store.md](spike-store.md), [store-sizing.md](store-sizing.md), [store-incident-replay.md](store-incident-replay.md), [store-options.md](store-options.md), [state-model-prior-art.md](state-model-prior-art.md), [store-evolution.md](store-evolution.md), [spike-query-security.md](spike-query-security.md).
- The first build: `experiments/first-build/internal/entry`, `internal/store`, `internal/store/member`, `internal/store/raftlog`.

**SQLite**

- How SQLite is tested: <https://sqlite.org/testing.html>
- Limits: <https://sqlite.org/limits.html>
- Write-ahead logging: <https://sqlite.org/wal.html>
- The checksum VFS shim: <https://sqlite.org/cksumvfs.html>
- How to corrupt an SQLite database file: <https://sqlite.org/howtocorrupt.html>
- Atomic commit: <https://sqlite.org/atomiccommit.html>
- The `wal2` branch: <https://sqlite.org/cgi/src/doc/wal2/doc/wal2.md>
- The `BEGIN CONCURRENT` branch: <https://sqlite.org/cgi/src/doc/begin-concurrent/doc/begin_concurrent.md>
- Virtual tables: <https://sqlite.org/vtab.html>
- `modernc.org/sqlite/vtab`: <https://pkg.go.dev/modernc.org/sqlite/vtab>
- `ncruces/go-sqlite3`: <https://pkg.go.dev/github.com/ncruces/go-sqlite3>
- Turso: <https://github.com/tursodatabase/turso>, <https://docs.turso.tech/sdk/go/quickstart.md>

**Other embedded engines**

- LMDB, `lmdb.h`: <https://github.com/LMDB/lmdb/blob/mdb.master/libraries/liblmdb/lmdb.h>
- LMDB's author on checksums: <https://lists.openldap.org/hyperkitty/list/openldap-bugs@openldap.org/message/QMBJRUWTKIJZC7NE3QB7373LXDTPXZSV/>
- bbolt: <https://github.com/etcd-io/bbolt>
- etcd's backend: <https://github.com/etcd-io/etcd/blob/main/server/storage/backend/backend.go>
- etcd's limits and FAQ: <https://etcd.io/docs/v3.6/dev-guide/limit/>, <https://etcd.io/docs/v3.6/faq/>
- redb's design: <https://github.com/cberner/redb/blob/master/docs/design.md>
- Pebble: <https://github.com/cockroachdb/pebble>, <https://pkg.go.dev/github.com/cockroachdb/pebble/vfs>, <https://pkg.go.dev/github.com/cockroachdb/pebble/metamorphic>
- Metamorphic testing of Pebble: <https://www.cockroachlabs.com/blog/metamorphic-testing-the-database/>
- RocksDB tuning guide: <https://github.com/facebook/rocksdb/wiki/RocksDB-Tuning-Guide>
- DuckDB: <https://duckdb.org/why_duckdb>, <https://duckdb.org/docs/1.3/connect/concurrency.html>, <https://github.com/duckdb/duckdb-go>
- Postgres data checksums: <https://www.postgresql.org/docs/current/checksums.html>

**Replication, storage faults and testing**

- `etcd-io/raft`: <https://github.com/etcd-io/raft>
- `hashicorp/raft-wal`: <https://github.com/hashicorp/raft-wal>
- TigerBeetle's architecture and simulator: <https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/ARCHITECTURE.md>, <https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/internals/vopr.md>
- TigerBeetle's data file and safety pages: <https://github.com/tigerbeetle/tigerbeetle/blob/main/docs/internals/data_file.md>, <https://docs.tigerbeetle.com/concepts/safety/>
- TigerBeetle on its time to production: <https://tigerbeetle.com/blog/2025-10-25-synadia-and-tigerbeetle-pledge-512k-to-the-zig-software-foundation/>
- TigerBeetle's author on Raft and lost writes: <https://news.ycombinator.com/item?id=34959791>
- Jepsen, TigerBeetle 0.16.11: <https://jepsen.io/analyses/tigerbeetle-0.16.11>
- Jepsen, Datomic Pro 1.0.7075: <https://jepsen.io/analyses/datomic-pro-1.0.7075>
- Alagappan and others, "Protocol-Aware Recovery for Consensus-Based Storage", FAST 2018: <https://www.usenix.org/conference/fast18/presentation/alagappan>, <https://www.usenix.org/system/files/conference/fast18/fast18-alagappan.pdf>
- Ganesan and others, "Redundancy Does Not Imply Fault Tolerance", FAST 2017: <https://www.usenix.org/conference/fast17/technical-sessions/presentation/ganesan>
- Bairavasundaram and others, "An Analysis of Data Corruption in the Storage Stack", FAST 2008: <https://www.usenix.org/legacy/events/fast08/tech/full_papers/bairavasundaram/bairavasundaram.pdf>
- Ongaro and Ousterhout, "In Search of an Understandable Consensus Algorithm": <https://raft.github.io/raft.pdf>
- Liskov and Cowling, "Viewstamped Replication Revisited": <https://hdl.handle.net/1721.1/71763>
- Howard and Mortier, "Paxos vs Raft": <https://arxiv.org/abs/2004.05074>
- Balakrishnan and others, "Virtual Consensus in Delos", OSDI 2020: <https://www.usenix.org/conference/osdi20/presentation/balakrishnan>
- Verma and others, "Large-scale cluster management at Google with Borg": <https://research.google.com/pubs/archive/43438.pdf>
- Kafka KIP-500: <https://cwiki.apache.org/confluence/display/KAFKA/KIP-500%3A+Replace+ZooKeeper+with+a+Self-Managed+Metadata+Quorum>
- Consul's WAL log store: <https://developer.hashicorp.com/consul/docs/agent/wal-logstore>
- Nomad's consensus page: <https://developer.hashicorp.com/nomad/docs/architecture/cluster/consensus>
- Datomic's overview, indexing and filters: <https://docs.datomic.com/datomic-overview.html>, <https://docs.datomic.com/indexes/background-indexing.html>, <https://docs.datomic.com/reference/filters.html>
- etcd's FAQ, data model and log source: <https://etcd.io/docs/v3.5/faq/>, <https://etcd.io/docs/v3.5/learning/data_model/>, <https://github.com/etcd-io/etcd/tree/main/server/storage/wal>
- FoundationDB's limits, configuration, Go binding and Record Layer: <https://apple.github.io/foundationdb/known-limitations.html>, <https://apple.github.io/foundationdb/configuration.html>, <https://github.com/apple/foundationdb/blob/main/bindings/go/README.md>, <https://github.com/FoundationDB/fdb-record-layer>
- Patroni's release notes: <https://github.com/patroni/patroni/blob/master/docs/releases.rst>
- Pillai and others, "All File Systems Are Not Created Equal", OSDI 2014: <https://www.usenix.org/conference/osdi14/technical-sessions/presentation/pillai>
- FoundationDB's paper and testing page: <https://www.foundationdb.org/files/fdb-paper.pdf>, <https://apple.github.io/foundationdb/testing.html>
- Go's `testing/synctest`: <https://go.dev/blog/testing-time>, <https://pkg.go.dev/testing/synctest>
- Polar Signals, mostly deterministic simulation testing in Go: <https://www.polarsignals.com/blog/posts/2024/05/28/mostly-dst-in-go>
- gosim: <https://github.com/jellevandenhooff/gosim>
- madsim and turmoil: <https://github.com/madsim-rs/madsim>, <https://github.com/tokio-rs/turmoil>
- Antithesis pricing: <https://antithesis.com/pricing/>
- LazyFS: <https://github.com/dsrhaslab/lazyfs>
- Porcupine: <https://github.com/anishathalye/porcupine>

**Borrowable parts**

- `tidwall/btree`: <https://github.com/tidwall/btree>
- go-memdb: <https://github.com/hashicorp/go-memdb>
- go-mysql-server: <https://github.com/dolthub/go-mysql-server>
- DataFusion: <https://github.com/apache/datafusion>
