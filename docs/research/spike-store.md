# Store spike: SQLite under raft, measured

Spike run on the night of 2026-12-07 to 2026-12-08. Tests [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md) with [0002](../adr/0002-one-revision-per-kind.md), [0003](../adr/0003-declared-decisions-and-observed.md), [0012](../adr/0012-sql-over-a-logical-schema.md) and [0027](../adr/0027-admission-and-idempotent-requests.md), against the go/no-go benchmarks in [control-plane-store-ha.md](control-plane-store-ha.md). Code: `experiments/store-spike/`.

## Verdict

(Written last.)

| Benchmark | Threshold (scaled where marked) | Measured | Verdict |
|---|---|---|---|
| B1 | | | |
| B2 | | | |
| B3 | | | |
| B4 | | | |
| B6 | | | |
| B7 | | | not run |
| B8 | | | |

## The questions

1. **B1.** Sustained replicated decision writes with batched apply on three members: highest sustained rate, and commit p99 at 2,000/s.
2. **B2.** Unbatched durable commits: one proposer in flight, through raft.
3. **B3.** A 150,000-object kind migration while decisions arrive at 500/s, three ways: results in one entry, results in 1,000-row chunks behind one switch entry, and a pinned command.
4. **Layouts.** Typed tables per kind (A) against generic object tables with JSON fields (B).
5. **B6.** Partitioned decision history dropped whole.
6. **B4.** Subscriptions, as-of queries, a long reader and an online backup against WAL growth.
7. **B8.** Leader kill. **Drivers.** `modernc.org/sqlite` against the cgo `mattn/go-sqlite3`.

## The setup

- **Hardware.** A 24-vCPU amd64 VM on a Ryzen 9 5900XT with NVMe through a Hyper-V virtual disk (reported as rotational), XFS. Three members as pods on that one node, 3 CPU and 6 GiB each (requests = limits), each with its own 12 GiB `local-path` volume on the same virtual disk. **All members share one disk and one kernel**: fsync contention is worse than on three machines, network round trips are better. Other spike tracks ran on the same node during the night; timed runs held the shared benchmark lock, but untimed work from other tracks (and their memory use) was not under our control. The node had about 5 GB of free memory, so the OS page cache did not keep our database files resident (see "Page cache" below).
- **Software.** Go 1.26 (image `golang:1.26-bookworm`), `go.etcd.io/raft/v3` v3.7.0, `modernc.org/sqlite` v1.64.0 (SQLite 3.54.1) unless a row says otherwise.
- **Raft.** Tick 100 ms, `ElectionTick 10`, `HeartbeatTick 1`, `PreVote` and `CheckQuorum` on, `MaxSizePerMsg` 1 MiB, `MaxCommittedSizePerReady` 8 MiB, `MaxInflightMsgs` 256, `MaxUncommittedEntriesSize` 2 GiB. The log is our own segment file (`[len][crc32][type][proto]`, 64 MiB segments), one fsync per `Ready`. Transport: one TCP connection per peer and direction, length-prefixed `proto.Marshal` frames, a 4,096-message queue per peer. Snapshot every 100,000 applied entries, log compacted to 50,000 behind.
- **Entries.** Engine-neutral JSON: `{v, op, req, tenant, actor, cause, sim, t0, ph, rows:[{kind, kind_rev, id, op, f:{...}}], arg}`. The leader evaluates; every member applies rows. A decision is one `instance` placement row of about 1 KB (700 bytes of copied facts).
- **Apply.** A separate goroutine drains committed entries (up to 2,000 per transaction), upserts the current row (`INSERT ... ON CONFLICT(id) DO UPDATE`), inserts a history row into the partition for the revision (`h_instance_r1_pNNNN`, 50,000 revisions per partition), records the request ID (`INSERT OR IGNORE INTO requests`, skip on conflict: ADR 0027), and writes `applied_index`, in one transaction.
- **SQLite.** WAL, `synchronous=NORMAL` unless stated, `journal_size_limit` 64 MiB, `cache_size` 1 GiB, one writer connection. Checkpoints: a background connection runs `wal_checkpoint(PASSIVE)` every second, and the writer's own autocheckpoint is raised to 4,096 pages (16 MiB) so that it finds little left to copy and the WAL restarts from the beginning. Layout A (typed tables per kind revision, ADR 0012 translation table `kind_revs`).
- **Data.** The 5,000-node envelope: 5,000 nodes, 10,000 workloads, 150,000 instances, 10,000 `scale` objects, filler (300-byte rows) to 1,000,000 objects, and one history row per object. 907 MB file, seeded deterministically in 14 s on each member. Homelab: 20,000 objects, 18 MB.
- **Load.** Open loop: a 1 ms ticker hands due proposals to 8 sender goroutines; each entry carries its intended send time, and latency is apply time minus intended send time (so queueing counts; no coordinated omission). On the leader that is commit-and-apply latency.

#### Tuning done before any reported number (and why)

Three changes were made after smoke runs, each because a profile showed the cause. They are part of the design that was measured, and they are findings in their own right:

1. **Page cache.** The first smoke run applied about 450 entries/s at 1,000/s offered, p50 12 s: the apply goroutine sat in `pread`, because the node's OS cache held only 260 MB of the 931 MB file and a random 4 KB read on this virtual disk costs milliseconds. Fix: a 1 GiB SQLite page cache in the process, warmed at start by scanning the current tables and their indexes (untimed). **The store needs its hot current tables in memory it owns; the OS cache cannot be counted on in a shared node.**
2. **Checkpoints off the apply path.** With SQLite's default autocheckpoint (1,000 pages, run inside the committing writer), single-member 3,000/s gave p99 353 ms, and the profile showed the apply goroutine in `fsync` inside `walCheckpoint`. Moving checkpoints to a background connection (PASSIVE, every second) alone let the WAL grow without bound (3.9 GB in 35 s), because the writer is almost always mid-transaction and never restarts the WAL. Forcing `RESTART` from the background when the WAL passed 128 MB blocked the writer up to 900 ms (p99 876 ms at 3,000/s). The hybrid above keeps the WAL at 17 to 29 MB.
3. **Upsert instead of `INSERT OR REPLACE`.** `REPLACE` deletes and reinserts, so every index is rewritten. The upsert only touches indexes whose columns changed.

With all three, single member, 20 s steps: 3,000/s p99 252 ms, 6,000/s p99 313 ms (smoke runs, not the reported B1). WAL write volume is large: about 35 KB of WAL per 1 KB decision at small batch sizes (each entry dirties several random 4 KB pages: the current row, the node index, history, the request table).

## Results

### Feasibility and probe

The StatefulSet of three pods (3 CPU, 6 GiB, a 12 GiB `local-path` volume each) scheduled and ran on the cluster node within a minute. Pod DNS works (`store-1.store` resolves from `store-0`).

The planner's probe (`probe/`: one raft member, fsynced log file, batched SQLite apply, 64 closed-loop proposers of 1 KB entries, 20,000 entries), rerun in `store-0` at 3 CPUs: **12,590 entries/s, p50 4.9 ms, p99 18.1 ms** (the planner measured 12,967/s, p99 17.9 ms at 2 CPUs). Single member, closed loop, no indexes: an upper bound, not a B1 result.

### B1: sustained replicated decisions

### B2: unbatched commits

### B3: migration during decisions

### Layouts

(Owned by the layout implementer; `experiments/store-spike/layoutbench/`.)

### As-of across a migration

(Owned by the layout implementer.)

### B6: partition drops

### B4: readers against the WAL

### B8: leader kill

### Drivers

## What could not be verified

## What this means for the ADRs

## How to rerun

## Objects left in the namespace
