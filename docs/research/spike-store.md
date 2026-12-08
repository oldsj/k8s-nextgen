# Store spike: SQLite under raft, measured

Spike run on the night of 2026-12-07 to 2026-12-08. Tests [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md) with [0002](../adr/0002-one-revision-per-kind.md), [0003](../adr/0003-declared-decisions-and-observed.md), [0012](../adr/0012-sql-over-a-logical-schema.md) and [0027](../adr/0027-admission-and-idempotent-requests.md), against the go/no-go benchmarks in [control-plane-store-ha.md](control-plane-store-ha.md). Code: `experiments/store-spike/`.

## Verdict

| Benchmark | Threshold (scaled where marked) | Measured | Verdict |
|---|---|---|---|
| B1 | Go: 5,000/s for 30 min and p99 at most 50 ms at 2,000/s. No-go: under 2,000/s or p99 over 200 ms at 2,000/s. Scaled: 10 min, not 30 | 3 members: 5,000/s applied (99.5%, 60 s); 2,000/s for 10 min 100% applied, p99 474 ms (273 to 474 ms over four runs); 1 member p99 112 to 148 ms | **no-go** on latency (single node, one shared virtual disk); throughput passes |
| B2 | Go: 300 unbatched durable commits/s and 5,000/s grouped. No-go: under 100 unbatched | `FULL`: 101/s three members, 168/s one member; grouped 5,000/s (B1) | **between** (unbatched under the go line, at the no-go line with three members) |
| B3 | Go: applied everywhere in 10 s or less, no election, decision p99 during it at most 2 s. No-go: election or a stall over 10 s | chunks + switch: 8.1 s, no election, p99 534 ms. One entry: 7.6 s, p99 6.9 s. Command: 3.4 s, p99 4.1 s. Chunks with decisions on the same kind: 10.6 s, p99 1.3 s | **go** for chunks + switch; one entry and command miss the p99 line (not no-go: no election, stall under 10 s) |
| B4 | Go: WAL under 1 GB and a checkpoint at least every 60 s under the reader-age policy. No-go: WAL cannot be bounded without breaking a requirement. Scaled: 5-minute reader | No policy: 16.7 GB and a 66 s apply stall. 30 s cap alone: 16.4 GB. Cap plus 60 s gate: bounded at 3.24 GB, full checkpoint every 44 s or less, leader p99 1.2 s | **not met as run** (bounded, so not no-go; WAL 3.2 times the go line; a shorter gate was not run) |
| B6 | Go: file flat after retention, write p99 during compaction at most 1.5 times baseline, no `VACUUM`. Scaled: 20 min at 2,000/s, 25 s partitions, 5 min retention | File +2.5 MB over 1.75 M decisions after retention; p99 267 vs 215 ms (1.24 times); no `VACUUM`; drops of 500,000 rows take 61 ms, 2 M rows 1.1 s | **go** (scaled) |
| B7 | Go: new follower current in 5 min or less, no write block over 100 ms | not measured | **not run** (cut first) |
| B8 | Go: writes resume in 5 s or less, subscriptions resumed in 30 s or less, no lost or duplicate decisions. No-go: any lost decision or resumption over 60 s | Apply gap 1.62 s; 0 lost, 0 duplicated of 239,998; subscriptions on a surviving member never stopped | **go** (process kill on one node) |

**Not run or cut:** B7 (snapshot and catch-up of a 20 GB follower) was cut first, as the plan orders. The etcd reference run, the consumer-SSD repeat, arm64, B9 and B10 were out of scope. B5 and the layout comparison are the layout track's (sections "Layouts" and "As-of across a migration"). All durations are scaled (marked). Everything ran on one node, so every three-member number is a single-node number.

**In one paragraph.** SQLite under raft carried 5,000 decisions/s with three members and kept history flat with partition drops (B6 go), survived a leader kill without losing or duplicating a decision (B8 go), and migrated 150,000 objects in 8 s with decisions flowing when the migration was chunked behind one switch (B3 go for that variant only). It fails on latency: p99 at 2,000/s is 273 to 474 ms, set by SQLite commits slowed by write amplification on one shared disk, not by raft (B1 no-go as measured). Long readers are the other risk: neither no policy nor a per-transaction cap bounded the WAL (16.4 to 16.7 GB in 5 minutes); only a gate that periodically holds new readers did, at 3.2 GB with a 60 s period (B4 not met as run).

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

**Single member** (one raft member, so no replication; fsynced raft log plus batched apply), 5,000-node envelope, `synchronous=NORMAL`, modernc, 60 s per step, open loop. Latency is intended-send to applied on the leader. "Applied in window" counts entries applied during the step's own 60 s. Run `b1s-ramp`.

| Members | Size | Sync | Offered/s | Applied in window | p50 ms | p99 ms | max ms | CPU (cores) | Peak WAL |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 5k | NORMAL | 2,000 | 99.9% | 17.7 | 111.8 | 275.5 | 0.50 | 20 MB |
| 1 | 5k | NORMAL | 5,000 | 99.9% | 59.3 | 125.9 | 168.2 | 0.83 | 23 MB |
| 1 | 5k | NORMAL | 10,000 | 94.3% | 1,619 | 3,794 | 3,954 | 1.06 | 29 MB |
| 1 | 5k | NORMAL | 20,000 | 44.7% (about 8,900/s) | 39,260 | 65,699 | 65,949 | 1.25 | 29 MB |

Whether another track's timed run overlapped `b1s-ramp`: no; we held the benchmark lock for it. Untimed work by other tracks (builds, seeding) was not excluded, and the clean single-member 2,000/s point was rerun below (`b1s-2000`).

Single member: highest sustained step 5,000/s; saturation at about 9,000 to 9,400 applied/s. p99 at 2,000/s is 112 ms, above the 50 ms go line (the latency is dominated by fsyncs on the shared virtual disk: raft-log fsync p99 was 10 to 30 ms per `Ready`, and apply transactions up to about 100 ms). Apply is not CPU-bound: the process used about one core at saturation.

**Three members** (the real B1 shape), same settings, run `b1-ramp`, held the lock. Latency on the leader (member 3 lines are within 15% of it; followers apply the same batches slightly later). No leader change, term stayed 2, digests of `k_instance_r1` equal on all three members after 2.2 million entries.

| Members | Size | Sync | Offered/s | Applied in window (leader) | p50 ms | p99 ms | max ms | CPU (leader cores) | Peak WAL |
|---|---|---|---|---|---|---|---|---|---|
| 3 | 5k | NORMAL | 2,000 | 99.7% | 111.8 | 352.5 | 624.6 | 0.52 | 21 MB |
| 3 | 5k | NORMAL | 5,000 | 99.5% | 332.1 | 638.4 | 827.5 | 0.85 | 40 MB |
| 3 | 5k | NORMAL | 10,000 | 65.1% | 16,427 | 33,508 | 33,543 | 1.01 | 40 MB |
| 3 | 5k | NORMAL | 20,000 | 33.0% | 81,688 | 116,172 | 116,172 | 1.28 | 40 MB |

Throughput holds to 5,000/s (applied at least 99% of offered) but **latency does not**: p99 is 352 ms at 2,000/s, over the 200 ms no-go line. Under the plan's definition ("highest sustained" needs p99 under 200 ms) no tested step qualifies. Where the time goes, at 2,000/s on the leader: raft-log fsync p99 averaged 47 ms per second (max 125 ms) with three members fsyncing on one virtual disk, against 10 to 30 ms single-member; apply transactions of about 25 to 80 entries took 85 to 520 ms (the writer's own checkpoint every 16 MiB of WAL, which fsyncs, sits inside one of them). The members are not CPU-bound (half a core at 2,000/s).

**Sustained runs** (one lock hold, back to back). Since no step met the p99 line, the 10-minute run used 2,000/s, the lowest ramp step (the plan caps it at 5,000/s; 5,000/s already showed p99 638 ms in the ramp).

| Run | Members | Sync | Offered/s | Length | Applied in window | p50 ms | p99 ms | p99.9 ms | max ms | Leader changes | Digests equal |
|---|---|---|---|---|---|---|---|---|---|---|---|
| `b1s-2000` (clean rerun of the single-member point) | 1 | NORMAL | 2,000 | 60 s | 99.9% | 25.8 | 147.5 | 237.2 | 293.0 | 0 | n/a |
| `b1-2000-10m` | 3 | NORMAL | 2,000 | 10 min | 100.0% | 101.2 | 474.4 | 1,068 | 1,587 | 0 | yes |
| `b1-2000-full` | 3 | FULL | 2,000 | 5 min | 99.9% | 162.8 | 294.9 | 455.9 | 682.0 | 0 | yes |

Numbers are leader-side; followers' p99 was 545 and 556 ms (NORMAL) and 332 ms (FULL). The FULL run having a lower p99 than the NORMAL run is run-to-run variance on the shared disk, not a property of FULL: the 10-minute run covers more checkpoint and fsync spikes. The database grew 1.9 MB/s at 2,000/s (about 935 bytes per decision, almost all history), WAL stayed under 31 MB, resident memory reached 2.5 GB per member (1 GiB of it the page cache). Over 1.2 million decisions the three members' `k_instance_r1` digests were equal.

**Entry bytes.** A decision entry is 1,133 bytes of JSON on average, for one row of about 1 KB: the envelope (request ID, tenant, actor, cause, times, kind, revision) costs about 130 bytes. Rows are whole logical field values, not per-field diffs; for this row shape (one changed field, `node`, plus 700 bytes of copied facts that change every decision) a diff would save little. The OVSDB lesson (whole-set values in the log) applies to kinds with large list or map fields, which this spike did not have.

#### Why p99 is about 350 ms at 2,000/s with three members

Two extra runs in the store lock slot (02:00 to 02:29, no other track's timed run could overlap): `b1-2000-diag` (as `b1-ramp`'s first step, 120 s, with commit timing and node disk counters) and `b1-2000-shm` (identical, but every member's raft log on a memory-backed `emptyDir`, so raft fsyncs cost nothing). Per-second numbers on the leader; correlation is between the second's decision p99 and the column.

| Run | p50 ms | p99 ms | max ms | Raft fsync p99 (whole run) | Entries per apply batch (median) | Slowest SQLite `COMMIT` per second, median / p90 / max | corr(p99, slowest commit) | corr(p99, raft fsync p99) | corr(p99, background checkpoint ms) |
|---|---|---|---|---|---|---|---|---|---|
| `b1-2000-diag` | 107 | 273 | 424 | 44 ms per second median, 68 max | 46 | 111 / 150 / 306 ms | +0.90 | +0.50 | +0.03 |
| `b1-2000-shm` | 3.3 | 382 | 887 | 0.002 ms | 3.5 | 93 / 129 / 781 ms | +1.00 | n/a | -0.17 |

What this shows:

1. **The median is the raft log's fsync; the tail is SQLite's commit.** Taking the raft fsync away dropped p50 from 107 ms to 3 ms and left p99 where it was (382 ms). In both runs the second's p99 tracks the slowest SQLite `COMMIT` in that second almost exactly (corr 0.90 and 1.00), and that commit is 90 to 110 ms in a typical second and up to 300 to 780 ms in the worst.
2. **The commit is slow even for 3 entries.** With the raft log in memory, batches shrank to 3.5 entries and commits still took 93 ms at the per-second max, so it is not batch size. With `synchronous=NORMAL` a WAL commit does not fsync, except when it crosses the `wal_autocheckpoint` (4,096 pages, 16 MiB) and runs the checkpoint itself, which fsyncs both files.
3. **The disk is busy with our own writes.** In the store slot the node's disk wrote 250 to 310 MB/s and 20,000 to 23,000 write operations/s, busy 83% of each second in the diag run; idle, before the run, it wrote 0.2 MB/s. Three members at 2,000 decisions/s is therefore about 40 to 50 KB written per decision per member, against 1.1 KB of entry: each decision dirties about a dozen 4 KB pages (current-table leaf and its five index leaves, a history leaf and its index, the request-dedup row and index), every commit writes those pages whole into the WAL, and the checkpoint writes them again into the database file. This write amplification, on one virtual disk shared by three members, is the most likely cause of the slow commits (writes stall in the kernel's dirty-page throttling and behind the other members' I/O).
4. **Not other tracks.** These runs were inside the store slot with the lock held; the disk counters show the I/O is ours (it scales with our load and is near zero before the run). The background checkpointer does not line up with the slow seconds (corr 0.03 and -0.17).

What is not proven: whether the slow commit seconds are the writer's own autocheckpoint or write throttling. Separating them needs one run with `wal_autocheckpoint=0` and a larger background `PASSIVE` interval, and `bpftrace`/`perf` on `fsync` and `balance_dirty_pages` inside a member, neither done. Commands for an independent check:

```
scripts/run.sh b1-2000-diag 3 5k --steps 2000:120 --deadline 5m
RAFTBASE=/shm scripts/run.sh b1-2000-shm 3 5k --steps 2000:120 --deadline 5m
scripts/p99why.py results/b1-2000-diag-m3.csv     # leader is the member whose summary says leader=True
scripts/p99why.py results/b1-2000-shm-m3.csv
```

The result for ADR 0009: the latency budget at 2,000 decisions/s is spent in SQLite's page-level write amplification on the apply path, not in raft. Fewer indexes on decision tables, history written as append-only rows without secondary indexes, or larger apply batches with the raft fsync kept would all reduce it; none was tried.

### B1 verdict

**No-go on this hardware, as measured.** Throughput passes (5,000/s applied for 60 s with three members, and 2,000/s for 10 minutes with 100% applied, no elections), but p99 at 2,000/s is 295 to 474 ms with three members on one shared virtual disk, over the 200 ms no-go line, and 148 ms even single-member. The median is set by the raft-log fsync (removing it took p50 from 107 ms to 3 ms) and the tail by slow SQLite commits caused by page-level write amplification on one shared disk (removing the raft fsync left p99 at 382 ms); see the section above. Not CPU. This is a single-node number and it does not settle whether three machines with their own NVMe would pass; it does say that the design's latency budget depends on fsync latency and on keeping checkpoint I/O off the apply path, and that both need engineering, not defaults.

### B2: unbatched commits

One proposer, closed loop: propose one decision, wait until it is applied on the leader, repeat, for 60 s. Through raft, so every commit is a raft-log fsync on a quorum plus an SQLite commit.

| Run | Members | Sync | Commits/s | p50 ms | p99 ms | max ms |
|---|---|---|---|---|---|---|
| `b2-normal` | 3 | NORMAL | 153 | 5.7 | 16.1 | 321.9 |
| `b2-full` | 3 | FULL | 101 | 8.5 | 25.8 | 277.5 |
| `b2s-full` | 1 | FULL | 168 | 5.2 | 14.8 | 80.1 |

The plan's thresholds: go at 300 or more unbatched, no-go under 100. Three members with `FULL` sit on the no-go line (101/s); single member with `FULL` is 168/s, in between. The research note's B2 is a single machine writing SQLite directly; ours goes through raft and our own fsynced log, so each commit pays two fsyncs (log and, with `FULL`, the WAL). The disk itself does about 430 `O_DSYNC` 4 KB writes/s (planner's `dd`), so 168 commits/s at two fsyncs each is close to what it allows. **Grouped:** B1 above is the grouped number (5,000/s applied single and three-member).

### B3: migration during decisions

The migration takes `instance` from r1 to r2: adds `zone` (derived from the instance's node), renames `reason` to `explanation`, changes `cpu_milli` (integer) to `cpu` (text, `"250m"`). Every migrated object gets a new revision and a history row under r2; r1 history is untouched (ADR 0002). Decisions run at 500/s on the `scale` kind throughout; the migration starts 20 s in, and the run continues 30 s after it is applied on the leader. 5,000 subscribers (one per node) are attached to the leader's hub. The three variants and their precedents:

| Variant | What travels through raft | Precedent |
|---|---|---|
| `mig_one` | one entry with all 150,000 converted rows | OVSDB's original online `convert`: the leader converts and the result is replicated as one atomic step; it stalled Raft clusters at OVN scale (Launchpad bug 1999605) |
| `mig_cmd` | one small entry naming the transform and the binary version; each member converts its own rows in one transaction | OVSDB's 2023 fix (Open vSwitch 3.2): the log carries the bare schema and every server converts locally |
| `mig_chunk` | 150 entries of 1,000 converted rows into the r2 table, invisible until one `mig_switch` entry flips `kind_revs` | the FoundationDB Record Layer's index build: write-only while built, then marked readable |

Runs `b3-one`, `b3-cmd`, `b3-chunk` (three members, 5k envelope, 150,000 instances, lock held, in the 02:00 store slot). Latency is per decision (intended send to leader apply). "Migration total" is from starting to build the rows to the switch being applied on the leader. All three members ended with identical digests of `k_instance_r1`, `k_instance_r2` and `k_scale_r1`, and r1 rows were unchanged (same r1 digest in all three runs). No leader change, no dropped messages.

| Variant | Raft bytes for the migration | Per migrated row | Migration total | Apply time of the migration on each member | Decisions applied in the migration window | Decision p99 during migration (leader) | Decision max | Decision p99 in the 30 s after |
|---|---|---|---|---|---|---|---|---|
| `mig_one` | 143.1 MB in one entry | 954 B | 7.6 s | 2.7 to 2.8 s | 26.8% | 6,862 ms | 6,905 ms | 187 ms |
| `mig_cmd` | 160 B in one entry | 0.001 B | 3.4 s | 1.43 to 1.48 s | 3.5% | 4,061 ms | 3,450 ms (the pre-phase tail also caught it) | 103 ms |
| `mig_chunk` | 150 entries of 954 KB (143.1 MB) plus a 7 KB switch | 954 B | 8.1 s | 15 ms per chunk, interleaved | 98.9% | 534 ms | 801 ms | 142 ms |

Baseline before the migration (same runs, 500 decisions/s): leader p99 56 to 219 ms. A decision entry is 1,064 bytes in these runs (the scale kind); with the per-row diff (only changed columns) the chunked form would be smaller still, but this spike ships whole rows, as ADR 0003 describes migrations today.

**Homelab envelope** (`b3-one-homelab`, 3,000 instances, `mig_one`, 100 subscribers): the single entry was 2.9 MB, the migration took 182 ms end to end, decision p99 during it was 172 ms (baseline 62 ms) and 3,000 events reached the subscribers within 167 ms. At homelab size the simplest variant is harmless; the problem is purely one of scale.

**Against the precedents.**

- `mig_one` behaves like OVSDB's original conversion: one 143 MB entry froze the apply loop on all three members for about 2.8 s and the whole pipeline (build, replicate, fsync, apply) for 6.9 s, during which only 27% of decisions arrived on time and p99 went to 6.9 s. This agrees with OVSDB's experience in direction. The cluster survived here because the heartbeat timeout was not hit (100 ms tick, election after 10 ticks, heartbeats kept flowing on separate goroutines); with a larger table or a slower disk it would not. Two of the leader's outgoing messages were over 1 MiB (the entry itself to each follower).
- `mig_cmd` matches OVSDB's fix: the log carries 160 bytes and every member runs the same `INSERT … SELECT` locally. It is the fastest (3.4 s) but it is still one SQLite write transaction of 150,000 rows plus their history, and nothing else can apply while it runs: decisions queued behind it for 1.5 s on every member and p99 reached 4.1 s. OVSDB's fix removed the replication cost, not the local conversion cost; the same is true here. It also requires every member to run the same binary version for the transform (the entry names it), which ADR 0012's upgrade order already has to guarantee.
- `mig_chunk` plus `mig_switch` matches the Record Layer's write-only index build then mark readable. It costs the same bytes as `mig_one` and takes as long, but decisions kept flowing: 98.9% applied in the window, p99 534 ms against a 56 to 219 ms baseline. It is the only variant that keeps the decision path inside a second.

**Decisions on the migrating kind** (`b3-chunk-same`, the supervisor's extra run): decisions keep writing `instance` at 500/s while the chunks are built and applied. The chunks are built from a snapshot of r1 taken at the start, so decisions that land on r1 afterwards would be lost by the switch. The rule implemented is **catch-up then block**: when the last chunk is applied, the proposer blocks new `instance` decisions (an admission-side lock), proposes a barrier entry so every earlier decision is applied, queries the r1 rows changed since the migration started, converts them, and puts them into the `mig_switch` entry; decisions resume, converted to r2 by the proposer, as soon as the switch is applied. Measured (leader):

| | Value |
|---|---|
| Rows changed during the build, carried in the switch | 4,914 (catch-up query 151 ms; switch entry larger accordingly) |
| Decisions on `instance` blocked | 671 ms |
| Migration total | 10.6 s (8.1 s with decisions on another kind) |
| Decisions applied in the migration window | 97.6% |
| Decision p99 / max during migration | 1,328 / 1,397 ms (switch phase max 1,506 ms) |
| Decision p99 before / after | 301 / 664 ms |
| Digests on three members | equal |

Subscribers on `instance` saw r1 decisions until the switch, then 150,000 `mig_chunk` events, 4,914 `mig_switch` catch-up events and r2 decisions, in log order; none dropped. The alternative rules, conflict (reject decisions that touch an already-migrated row) or a longer block (stop the kind for the whole build), were not run: conflict needs per-row tracking of the snapshot and makes decisions fail during a migration; blocking for the whole build would stall `instance` decisions for about 8 s here. Catch-up costs one extra query and a sub-second stall, and scales with the rows changed during the build, not with the kind's size. The p99 before the migration (301 ms) is higher than with decisions on `scale` (56 to 219 ms) because `instance` rows have more indexes, consistent with the write-amplification evidence under B1.

**Subscriptions across the migration** (5,000 subscribers on the leader, one per node):

- `mig_one` and `mig_chunk`: subscriptions survived, and each subscriber received one event per migrated instance on its node (150,000 events in total, none dropped), tagged `instance/r2/mig_one` or `instance/r2/mig_chunk`. Lag from apply to delivery was 7.1 s for `mig_one` (all at once, at the end) and p50 421 ms / p99 794 ms for `mig_chunk`.
- `mig_cmd`: subscribers received **nothing**. The rows changed inside one local SQL statement and the hub, which publishes from applied entries, never saw them. A watcher on `instance` would keep r1-shaped rows until it resubscribed. Using local conversion therefore needs an explicit "kind revision changed, re-list" event to every subscriber of the kind.
- **Resubscribe storm** (all 5,000 subscribers re-query their node's `instance` rows from r2 at once, 16 concurrent readers, 150,000 rows): 0.70 to 0.80 s until all were current. Decisions on the leader in that second had p99 712 ms (`mig_cmd`), 907 ms (`mig_one`, still draining the migration backlog) and 114 ms (`mig_chunk`, where the backlog was already gone). The storm itself is cheap; the backlog it lands on is what hurts.

### Layouts

**Recommendation: layout A, typed tables per kind revision, behind generated views that are the logical schema.** Reasons, all measured below: on scans B is 3 to 8 times slower (the non-indexed filter takes 32 ms in A, 90 ms with JSONB and 258 ms with JSON text), the whole-kind as-of query is twice as slow, and the 150,000-object migration takes 2.2 times as long (3.0 s against 6.6 s, which matters because that transaction stalls the only apply loop). Indexing a field, or creating a kind with indexed fields, scans only that kind's table in A but all of `obj` in B (68 ms against 429 ms; 7.6 ms against 154 ms). A wrong or absent column fails at prepare time. B's files are 10 to 16% larger. B wins only where nothing is hot: adding an optional field takes 0.4 ms against 1.6 ms, it has fewer schema objects, and lists and maps come free as `json_each` views.

The costs of A: every kind revision and every history partition is a table, so the schema grows with kinds times revisions times partitions, which is housekeeping rather than a speed cost: the reader cost first attributed to schema changes turned out to follow every write (see "DDL at run time"). Kind DDL runs inside the apply loop, in the same transaction as the data, which SQLite supports. Lists and maps as physical child tables multiply rows written and need their own history.

**Hybrid for collections.** Store scalar fields and unions as typed columns. Store lists and maps as JSON columns, presented as child-table views through `json_each`. Make physical child tables only for collections that need an index, such as labels used as selectors.

**Tenant-leading clustering** (`WITHOUT ROWID`, primary key starting with tenant) removes most of the cross-tenant timing effect the query-security red team found. It costs about a third of the write rate in A at 1 KB rows, makes moving an object between tenants 6 times slower, and makes administrator scans about 1.2 times slower. Use it on the tables that tenants query directly (declared objects) if the timing channel is in the threat model. Do not use it on the decision tables, which take machine-rate writes. Measured below.

**What would change this:** B (with JSONB) becomes the better choice if kinds or their revisions churn so often that schema growth and reader schema reloads dominate, for example thousands of tenant-defined kinds with frequent revisions. It also does if write rate at large batches became the store's limit while queries stayed point lookups. A cold-cache measurement, where B's larger files hurt more, would only strengthen A.

Code: `experiments/store-spike/layoutbench/` (its own Go program; no raft). Raw output, including `EXPLAIN QUERY PLAN` for every query, is in `layoutbench/results/`.

**What was compared.** Single process, `modernc.org/sqlite` v1.64.0 (SQLite 3.54.1), WAL, `synchronous=NORMAL`, one writer connection and one reader connection, each with a 1 GiB page cache warmed by reading every table and index before timing (see "Page cache" above). Pod `store-layout`: 3 CPU, 6 GiB, its own 12 GiB `local-path` volume on **the same one VM and shared virtual disk** as the harness. Every number below is from that one VM, with other tracks running untimed work alongside; timed runs held the benchmark lock.

- **A, typed.** One table per kind revision (`k_instance_r1(id PRIMARY KEY, rev, tenant, workload, node, cpu_milli INT, ...)`), history per kind revision and partition (`h_instance_r1_p0000`, `PRIMARY KEY(id, rev)`, index `(tenant, rev)`), and `kind_revs(kind, kind_rev, from_rev, to_rev, cols)` as the ADR 0012 translation table.
- **B, generic.** `obj(kind, kind_rev, id, rev, tenant, f TEXT JSON, PRIMARY KEY(kind, kind_rev, id))`, index `(kind, tenant)`, partial expression indexes per indexed field (`ON obj(json_extract(f,'$.node')) WHERE kind='instance'`); history `hist_pNNNN(kind, kind_rev, id, rev, tenant, op, f, PRIMARY KEY(kind, id, rev))`.
- **BJ.** B with `f` stored as JSONB (`jsonb(?)` on write, `json_extract` on read).
- **Both layouts expose the same logical views**: `instance` (current) and `hv_instance_r1`, `hv_instance_r2` (history per kind revision, a `UNION ALL` with one arm per partition). In A a view is a rename; in B it is `json_extract(f,'$.field') AS field ... WHERE kind='instance' AND kind_rev=1`. So the SQL the query layer generates is **identical text in both layouts**; only the view definitions differ.
- **Data.** The plan's envelopes, seeded deterministically: 5k = 5,000 nodes, 10,000 workloads, 150,000 instances (about 1 KB, 700 bytes of copied facts), filler to 1,000,000 objects, one history row each, 500 tenants. Homelab = 20,000 objects, 20 tenants. Writes are instance decisions: upsert the current row, insert a history row, insert the request ID, write `applied_index`, in one transaction per batch; rows arrive already decoded (B's time includes `json.Marshal`).

#### 5,000-node size (1,000,000 objects)

| Metric | A typed | B JSON text | BJ JSONB |
|---|---|---|---|
| File after seed | 805 MiB | 925 MiB | 866 MiB |
| File after 113,000 decisions | 905 MiB | 1,051 MiB | 968 MiB |
| Writes, 1 row per tx (2 runs) | 1,893 / 1,938 rows/s, p99 24 ms | 1,695 / 1,947 rows/s, p99 24 to 27 ms | 1,669 rows/s, p99 26 ms |
| Writes, 100 rows per tx | 3,794 / 3,820 rows/s, p99 62 to 65 ms | 3,637 / 3,559 rows/s, p99 71 to 89 ms | 3,930 rows/s, p99 62 ms |
| Writes, 2,000 rows per tx | 10,521 / 10,848 rows/s, p99 227 to 239 ms | 8,840 / 8,733 rows/s, p99 295 to 363 ms | 9,830 rows/s, p99 255 ms |
| Point lookup, p50 / p99 | 0.03 / 0.09 ms | 0.05 / 0.12 ms | 0.04 / 0.11 ms |
| Point as-of, p50 / p99 | 0.10 / 0.18 ms | 0.18 / 0.35 ms | 0.17 / 0.24 ms |
| As-of join (tenant, 300 rows), p50 / p99 | 15.7 / 19.1 ms | 19.2 / 25.4 ms | 17.8 / 21.1 ms |
| Tenant list (300 rows), p50 / p99 | 0.46 / 3.3 ms | 2.1 / 3.7 ms | 0.71 / 3.4 ms |
| Indexed field (`node`), p50 / p99 | 0.12 / 0.20 ms | 0.21 / 0.37 ms | 0.16 / 0.29 ms |
| Non-indexed field (`reason`, 150 rows), p50 / p99 | **32 / 36 ms** | **258 / 314 ms** | **90 / 122 ms** |
| Whole-kind as-of (count by zone, 150,000 objects + history) | 0.93 s | 1.93 s | 1.59 s |
| New kind + 100 objects, one tx (DDL and data together) | 7.6 ms | **154 ms** (two partial indexes scan all of `obj`) | 152 ms |
| Add an optional field (compatible, new kind revision) | 1.6 ms (`ALTER TABLE ADD COLUMN` on current table and current partition) | 0.4 ms (views only) | 0.4 ms |
| Index an existing field (`instance.mem_mib`) | 68 ms (150,000-row table) | **429 ms** (scans 1,000,000-row `obj`) | 241 ms |
| Migration r1 to r2, 150,000 objects, one tx, applying row results | **3.0 s** (commit 1.1 s), WAL 251 MiB | **6.6 s** (commit 2.1 s), WAL 316 MiB | 6.5 s (commit 1.8 s), WAL 317 MiB |
| Same migration as a SQL command on each member | 2.7 s, WAL 251 MiB | 10.8 s, WAL 309 MiB | 8.6 s, WAL 309 MiB |
| Leader evaluation of that migration (read and compute rows, outside apply) | 0.56 s | 1.08 s | 0.81 s |

All query plans are the same shape in both layouts (`EXPLAIN QUERY PLAN` in `results/*-eqp.txt`): primary key, tenant index, field index and per-partition history index searches. B's extra cost is `json_extract` on every row it touches, which is why it shows most on scans: the non-indexed filter is 8 times slower with JSON text and 3 times with JSONB, and the whole-kind as-of query twice as slow. Write cost is within the run-to-run noise of this disk at 1 and 100 rows per transaction; at 2,000 rows B is about 15 to 20% slower. B's file is 10 to 16% larger (keys repeated in every row).

#### Homelab size (20,000 objects)

Everything is small: point and point as-of under 0.15 ms p99 in all layouts; as-of join (150 rows) p99 5.6 ms A, 10.3 ms B, 7.4 ms BJ; non-indexed filter p99 0.4 ms A, 8.8 ms B, 1.9 ms BJ; the 3,000-object migration 92 ms A, 135 ms B, 130 ms BJ. Homelab write rates varied by more than 2 times between runs of the same layout (A at 1 row per tx: 1,985/s, then 857/s), so they say only that the disk is shared; they do not separate the layouts.

#### DDL at run time

- **DDL and data in one transaction works in both layouts.** SQLite DDL is transactional: `CREATE TABLE`, `CREATE INDEX`, `CREATE VIEW`, `ALTER TABLE ADD COLUMN` and the `kind_revs` row commit or roll back with the objects. A follower applying a "create kind" entry needs no separate step.
- **Readers are never blocked** by DDL, by index builds or by the 150,000-object migration: a reader polling every 2 ms during each transaction saw p50 under 0.1 ms and max 3 ms (A) and 7.7 ms (B) during the row-result migration, always the old columns before commit and the new ones after, and no errors. During the SQL-command migration one reader query in every layout stalled 0.32 to 0.38 s near the commit (layout-independent; not diagnosed).
- **Any commit by another connection empties a reader connection's page cache, not only a schema change.** First seen as a schema-change cost: the first query after a committed schema change took 137 ms (A) and 145 to 183 ms (B, BJ) at 5k size, 14 to 19 ms at homelab size, against 0.1 ms otherwise. The follow-up (`flush` phase, `results/{A,B}-5k-flush.txt`, one run each) committed a one-row data update instead: the warm reader's next point read took 283 ms (A) and 319 ms (B), and a scan of the instance table 240 ms against 83 ms warm (A), 573 ms against 332 ms (B). After `CREATE TABLE` the point read took 39 to 53 ms, because the cache had already been emptied once. In WAL mode SQLite resets a connection's whole page cache when it starts a read transaction and finds that the WAL changed since its last one. The 0.1 s to 0.3 s first read is the time to free a nearly full 1 GiB cache; after that, pages come from the OS cache. So a large per-connection page cache helps only the writer connection, and the read numbers in this section, taken with no concurrent writes, are best cases for a store that takes writes. Untested remedies: memory-mapped I/O (`mmap_size`), which shares the OS cache, or a small reader cache.
- In B a kind with indexed fields costs a scan of the whole `obj` table per index at creation, because `CREATE INDEX ... WHERE kind='volume'` still reads every row. In A it builds on an empty table.
- **Schema size with 300 kinds** (`schema` phase, `results/{A,B}-schema300.txt`, one run each; 300 kinds with two indexed fields each and 12 history partitions): A has 12,907 schema objects and a 49 MiB empty file, and creating them took 5.1 s. B has 1,246 objects and a 2.7 MiB file, created in 0.3 s. Opening a connection and running its first query takes 63 ms in A and 44 ms in B, because SQLite parses the whole schema per connection. A reader's first query after one more kind is created takes 70 ms in A and 52 ms in B. Prepared queries are as fast as with few kinds. **But B's inserts slow down with the number of kinds:** 1,000 rows of one kind took 779 ms in B against 9.5 ms in A. Every insert into the shared `obj` table evaluates the `WHERE kind=...` clause of every kind's partial index (600 here). So B moves the cost of many kinds from the schema onto every write. One run each; that slowdown should be confirmed before it is relied on.

#### Unions, lists and maps

Worked example (`layoutbench shapes`, output in `results/shapes.txt`; laptop, correctness only). Logical kind `service` with `endpoint` a union `http{port, path} | tcp{port} | unix{socket}`, `ports` a list of `{name, port}`, and `labels` a map of text to text. Proposed logical tables, **the same in both layouts**:

```
service(id, rev, tenant, name, endpoint_case, endpoint_http_port, endpoint_http_path, endpoint_tcp_port, endpoint_unix_socket)
service_ports(service_id, ord, name, port)      -- a list is a child table with its position
service_labels(service_id, key, value)          -- a map is a child table keyed by the map key
hv_service, hv_service_ports, hv_service_labels -- history; child rows carry the parent's rev
```

A tenant writes, in either layout:

```sql
SELECT name FROM service WHERE endpoint_case = 'http' AND endpoint_http_port = 8080;
SELECT s.name FROM service s JOIN service_labels l ON l.service_id = s.id
 WHERE l.key = 'team' AND l.value = 'core';
SELECT s.name, p.ord, p.name, p.port FROM service s JOIN service_ports p ON p.service_id = s.id ORDER BY s.name, p.ord;
-- as of rev R: child rows at the parent's resolved revision
SELECT key, value FROM hv_service_labels WHERE service_id = 'svc-a'
   AND rev = (SELECT max(rev) FROM hv_service WHERE id = 'svc-a' AND rev <= :R);
```

Both layouts returned identical rows for all seven queries. In A the child tables are physical (`k_service_r1_ports`, `k_service_r1_labels` with an index on `(key, value)`, and history copies). In B they are views over the stored document: `SELECT o.id AS service_id, l.key, l.value FROM obj o, json_each(o.f,'$.labels') l WHERE o.kind='service'`, and the union columns are `json_extract(f,'$.endpoint.http.port')` with `endpoint_case` from `json_type`.

The awkward parts, as found:
- **A union is a tag plus one nullable column per variant field.** `endpoint_http_port IS NULL` means "another variant" or "absent", so `endpoint_case` must always be shown. A enforces exclusivity with `CHECK` constraints; B cannot, so the server must validate on write. A union with a list inside a variant needs another child table named after the path.
- **Lists need an explicit ordinal.** In A, removing or reordering one element rewrites every child row; in B the position is the JSON array index.
- **Child-table history multiplies writes in A.** Four services cost 28 physical rows in A and 8 in B; changing one label and removing one port cost 12 rows in A (current children deleted and reinserted, and the full child sets copied into history at the new rev) against 2 in B. Writing only changed children would need "rev of the last change" joins in every as-of query.
- **A map selector is indexable only in A.** B's `json_each` view scans every service of the kind and its labels (`SCAN l VIRTUAL TABLE`). An expression index on `json_extract(f,'$.labels.team')` would help only if the query layer rewrote the join into that expression.
- **History of child rows is free in B** (they live inside the parent's history row) and costs a second partitioned table per list or map in A.

#### Tenant-leading clustering

Asked for after the query-security red team ([spike-query-security.md](spike-query-security.md)) found that one tenant's query time grows when other tenants' rows share its table pages. Variant per layout (`layoutbench cluster`, output in `results/cluster-50k.txt`): **AC** keeps the current instance table as `WITHOUT ROWID` with `PRIMARY KEY(tenant, id)` and history `PRIMARY KEY(tenant, id, rev)`, plus a unique index on `id` and a history index on `(id, rev)` for lookups by id alone; **BC** does the same to `obj` (`PRIMARY KEY(kind, tenant, id)`) and `hist`. The red team's shape: tenant t1's 50,000 instance rows read with `SELECT * FROM instance WHERE tenant = 't1'`, written either alone or with one row of tenant t2 written between each of t1's. The envelope: 50,000 instances and 50,000 filler objects arriving in random order over 500 tenants. Cluster node, one lock hold, warm cache unless stated.

| | A rowid | AC clustered | B rowid | BC clustered |
|---|---|---|---|---|
| t1's 50,000 rows, alone / interleaved, warm p50 | 67 / 85 ms (+28%) | 62 / 67 ms (+8%) | 230 / 250 ms (+9%) | 225 / 238 ms (+6%) |
| Same, fresh connection (cold SQLite cache) | 132 / 222 ms (+68%) | 125 / 132 ms (+5%) | 317 / 430 ms (+36%) | 307 / 326 ms (+6%) |
| Writes, 1 / 100 / 2,000 rows per tx (rows/s) | 3,402 / 7,212 / 16,378 | 2,442 / 4,899 / 9,276 | 2,936 / 5,870 / 12,473 | 1,149 / 2,875 / 6,743 |
| Write p99 per batch at 100 / 2,000 rows | 29 / 136 ms | 34 / 246 ms | 31 / 174 ms | 70 / 344 ms |
| Seed in random tenant order (rows/s) | 65,782 | 36,145 | 36,512 | 20,810 |
| File after seed | 98 MiB | 115 MiB | 130 MiB | 162 MiB |
| Point by (tenant, id), p50 / p99 | 0.035 / 0.093 ms | 0.030 / 0.20 ms | 0.050 / 0.23 ms | 0.041 / 0.28 ms |
| Point by id only (administrator), p50 / p99 | 0.023 / 0.091 ms | 0.026 / 0.076 ms | 0.041 / 0.13 ms | 0.039 / 0.13 ms |
| Point as-of, p50 / p99 | 0.064 / 0.13 ms | 0.055 / 0.14 ms | 0.093 / 0.22 ms | 0.078 / 0.15 ms |
| Tenant list (100 rows), p50 / p99 | 0.26 / 0.77 ms | 0.17 / 0.72 ms | 0.62 / 1.30 ms | 0.51 / 1.03 ms |
| By node, all tenants (administrator, indexed), p50 | 0.037 ms | 0.041 ms | 0.052 ms | 0.072 ms |
| Count by node, all tenants (administrator scan), p50 | 5.1 ms | 6.3 ms | 169 ms | 192 ms |
| Move 100 objects to another tenant, one tx, p50 / p99 | 2.3 / 17 ms | 14.6 / 26 ms | 3.8 / 19 ms | 33.8 / 54 ms |

What it shows:
- **Clustering removes most of the interleaving effect**: from +28% warm and +68% cold to +5 to 8% in A, and from +36% cold to +6% in B. In B the effect is smaller to begin with because `json_extract` dominates the time, but B's `obj` also interleaves every kind, not only every tenant.
- **It costs about a third of the write rate in A and about half in B**, larger files, and larger p99 per batch. These are 1 KB rows in a `WITHOUT ROWID` table, which SQLite's documentation advises against for rows larger than about a twentieth of a page (4 KB pages here), and each write also maintains the extra unique index on `id`. A 16 KB page size or moving the facts out of the clustered row might narrow it; not measured.
- **Administrator queries across tenants cost little more**: indexed lookups the same, a full scan of the kind 1.2 times slower. Reads by (tenant, id), as-of and tenant lists are the same or slightly faster.
- **Moving an object to another tenant changes its primary key**: it is a delete and an insert in the clustered table, 6 times (A) and 9 times (B) slower per object, still 0.15 to 0.34 ms each. History rows stay under the tenant that wrote them, which is correct, but an object's full history by id then needs the `(id, rev)` index across tenants.
- With clustering by tenant, a query cannot learn from timing how many rows other tenants have **in that table**. It does not hide totals that show elsewhere (file size, write latency, WAL growth, the cache).

#### Unions, lists and maps at scale

100,000 services, each with 4 labels and 1 to 4 ports (`shapes-scale`, `results/shapes-scale-100k.txt`, cluster node, one run of 200 queries each). A writes 900,000 physical rows where B writes 100,000.

| Query | A (child tables) p50 / p99 | B (`json_each` views) p50 / p99 |
|---|---|---|
| Label selector `team=X` (10,000 matches) | 17 / 23 ms | 295 / 310 ms |
| Services with a port named X (57,711 matches) | 128 / 131 ms | 511 / 523 ms |
| One service with its labels | 0.029 / 0.14 ms | 0.049 / 0.13 ms |

A's label selector uses the `(key, value)` index; B unpacks every service's JSON. Point reads with their collections cost the same in both. The port query has no index in either layout, and A is still 4 times faster. So the hybrid (JSON columns for collections, physical child tables only for collections used as selectors) keeps B's write cost where nobody queries across objects, and A's speed where selectors do.

### As-of across a migration

Migration `instance` r1 to r2 (adds `zone` from the node, renames `reason` to `explanation`, `cpu_milli` 250 becomes `cpu` "250m"), in one transaction, history kept in its old shape: r1 history stays in `h_instance_r1_*` (A) or as `kind_rev=1` rows in `hist_*` (B). Each migrated object gets a new revision and an r2 history row. The digest of the current r2 rows (sorted, all logical columns) was **identical in A, B and BJ** for each variant, so the layouts are interchangeable in content.

**What the query layer generates, in both layouts.** Step 1, resolve the kind revision current at R:

```sql
SELECT kind_rev, cols FROM kind_revs WHERE kind = 'instance' AND from_rev <= :R AND (to_rev IS NULL OR to_rev >= :R)
```

Step 2, query that revision's history view. The text is the same in A and B; only the view behind it differs:

```sql
-- point as of R (Q1 at R before the switch -> r1 columns; Q2 after -> r2 columns)
SELECT * FROM hv_instance_r1 WHERE id = ?1 AND rev <= ?2 ORDER BY rev DESC LIMIT 1
-- whole kind as of R (count by zone); zone is not a column of r1, so the layer emits NULL and marks it absent
SELECT :R AS as_of, NULL AS zone, count(*) FROM (
  SELECT * FROM (SELECT *, row_number() OVER (PARTITION BY id ORDER BY rev DESC) AS rn
                 FROM hv_instance_r1 WHERE rev <= :R) WHERE rn = 1 AND op = 'put') GROUP BY 2
-- one object's history across the migration: the column superset, absent columns NULL, kind_rev says which apply
SELECT 1 AS kind_rev, rev, reason, cpu_milli, NULL AS explanation, NULL AS cpu, NULL AS zone FROM hv_instance_r1 WHERE id = ?1
UNION ALL
SELECT 2, rev, NULL, NULL, explanation, cpu, zone FROM hv_instance_r2 WHERE id = ?1 ORDER BY rev
```

The views behind it:

```sql
-- A
CREATE VIEW hv_instance_r1 AS SELECT id, rev, tenant, op, workload, node, cpu_milli, mem_mib, reason, facts, actor, req_id FROM h_instance_r1_p0000
  UNION ALL SELECT ... FROM h_instance_r1_p0001;
-- B
CREATE VIEW hv_instance_r1 AS SELECT id, rev, tenant, op, json_extract(f,'$.workload') AS workload, ..., json_extract(f,'$.reason') AS reason, ...
  FROM hist_p0000 WHERE kind='instance' AND kind_rev=1 UNION ALL SELECT ... FROM hist_p0001 WHERE kind='instance' AND kind_rev=1;
```

**What each query returned (5k size; the same shapes in A, B and BJ).** In A, for `i104570`, Q1 before the switch returned the r1 columns `reason = reason-565, cpu_milli = 1900`; Q2 after it returned the r2 columns `explanation = reason-565, cpu = 1900m, zone = zone-a`. The history query returned two r1 rows and one r2 row, with absent columns NULL. Count by zone returned one group of 150,000 with `zone` absent before the switch, and after it zone-a 50,166, zone-b 49,759, zone-c 50,075, identical in all three layouts. Asking the r1 view for `zone` or `explanation` fails at prepare time in **both** layouts (`no such column`), because B's columns are also view columns. Only SQL written against B's raw table, `json_extract(f,'$.zone')`, returns NULL without error, so B is safe only while tenants never see `obj` and `hist` (ADR 0012 already requires that) and the translation layer checks columns against `kind_revs.cols`.

| As-of timing, 5k, p50 / p99 | A | B | BJ |
|---|---|---|---|
| Point, before the switch | 0.075 / 0.18 ms | 0.14 / 0.25 ms | 0.13 / 0.25 ms |
| Point, after | 0.034 / 0.074 ms | 0.053 / 0.11 ms | 0.060 / 0.12 ms |
| Join for a tenant, before | 15.0 / 20.7 ms | 17.5 / 24.1 ms | 17.1 / 20.3 ms |
| Join for a tenant, after | 13.9 / 24.8 ms | 16.6 / 19.6 ms | 16.4 / 19.9 ms |
| Count by zone, whole kind, before (r1) | 0.93 s | 1.93 s | 1.59 s |
| Count by zone, after (r2) | 0.49 s | 1.20 s | 1.01 s |

**A trap in both layouts.** The obvious as-of join, with a correlated `rev = (SELECT max(rev) FROM hv_x WHERE id = i.id AND rev <= R)` per side, cannot push the correlated `id` term into the arms of a `UNION ALL` partition view, so each subquery scans the whole history: at homelab size 131 ms in A and over 20 s (stopped) in B, against 3 to 5 ms for the `row_number()` form above. The query layer must generate partition-aware SQL, whichever layout: non-correlated filters (`tenant = ?`, `rev <= ?`) are pushed into every arm; correlated ones are not.

Whole-kind as-of queries read all history of the kind up to R (0.5 to 2 s at 150,000 objects). Time-travel over a whole large kind needs a budget or a periodic full-state checkpoint per partition; that holds for both layouts.

### B6: partition drops

**`b6`** (three members, 5k envelope, 2,000 decisions/s for 20 minutes, history partitions of 50,000 revisions, keep the newest 12, so each partition covers 25 s and the retention window is 5 minutes; scaled from seven days at 300/s: the same file-growth question in 2.4 million decisions and 36 drops). 03:00 to 03:20, lock held. A drop is a raft entry (`part_drop`, 61 bytes) that drops the partition's tables and the request-dedup rows below its boundary.

| Measure | Value |
|---|---|
| Database file at the first drop (306 s) | 1,468.4 MB |
| Database file at the last drop (1,181 s), after 1.75 million more decisions | 1,470.9 MB (+2.5 MB; without drops it would have grown about 1.6 GB) |
| WAL | 37 MB throughout |
| Decision p99 outside drops / within 3 s of a drop (leader) | 215 ms / 267 ms (**1.24 times**); followers 247 / 284 and 252 / 319 ms |
| Decision max outside / within drops | 2.6 s (the first 12 s of the run, before any drop) / 552 ms |
| `VACUUM` | never run |
| Leader changes, dropped messages | 0, 0; digests equal on three members |

**B6: go, scaled.** File growth is flat after the retention window, compaction keeps up, and decision p99 during drops is within 1.5 times the baseline, with no `VACUUM`. The baseline itself is the B1 latency problem (p99 about 215 ms at 2,000/s).

**Drop time by partition size** (`droptime`, single member, no raft, no concurrent load, one partition table with a secondary index, `synchronous=NORMAL`), store-0's volume, 02:17, lock held:

| Rows in the partition | Partition size | `DROP TABLE` | Checkpoint after | Freed pages (to the freelist, not the OS) |
|---|---|---|---|---|
| 50,000 | 43 MB | 11 ms | 11 ms | 10,551 |
| 500,000 | 433 MB | 61 ms | 7 ms | 105,593 |
| 2,000,000 | 1.73 GB | 1,114 ms | 11 ms | 422,197 |

A drop is one write transaction, so on the apply path it blocks every other apply for its duration: up to 61 ms for partitions of 500,000 decisions (at 300/s, about 28 minutes of history per partition), over a second at 2 million. Partitions should therefore stay at or below about 500,000 rows. The freed pages are reused by later inserts (the file does not need `VACUUM` to stop growing, see the run below), but the file never shrinks.


### B4: readers against the WAL

Three members, 5k envelope, 2,000 decisions/s for 6 minutes on the leader, with 5,000 subscribers on the leader's hub, 20 point as-of queries/s (random instance, random revision within the last 20,000), one reader transaction opened 10 s in and held for 5 minutes (scaled from 10), and an online backup (`VACUUM INTO`) at 60 s. Readers and the backup run on the leader, the worst place for them. Background `PASSIVE` checkpoint every second plus the writer's autocheckpoint at 16 MiB, as in B1.

**`b4-nocap` (no reader-age policy)**, 02:11 to 02:17, lock held:

| Measure | Value |
|---|---|
| WAL peak (leader) | **16.7 GB** after 5 minutes (about 3.3 GB per minute at 2,000/s); followers stayed under 67 MB |
| Checkpoints completed on the leader while the reader was open | none (the reader's snapshot pins every frame after it) |
| Decision p99 on the leader while the reader was open | 105 to 180 ms per second, *lower* than baseline, because no checkpoint I/O ran |
| When the reader closed | the next commit ran the autocheckpoint over 16.7 GB of WAL: **one commit took 65.6 s**; apply on the leader stopped for that long while raft kept committing (followers applied normally). At 371 s, as the load ended, the leader stepped down (CheckQuorum, term stayed 2, no new leader before the run ended); its raft-log fsyncs were normal up to then, and why it missed its quorum check was not traced |
| Whole-run decision p99 / max on the leader | 64.4 s / 66.7 s (followers 664 ms / 1.39 s) |
| Point as-of query | p50 0.81 ms, p99 14.0 ms, 7,098 queries, 1 error |
| Online backup (`VACUUM INTO`, 1.6 GB database) | 7.0 s, during which decisions kept applying |
| Subscriptions | 718,852 of 719,998 events delivered on the leader (the rest were in flight when it stepped down), none dropped; lag p99 equal to the stall |

So with no reader-age policy the WAL is not bounded, and the bill arrives when the reader closes, as one checkpoint inside one commit.

**`b4-cap30` (each read transaction capped at 30 s; the long reader reopens immediately)**, 04:00 to 04:07, lock held:

| Measure | Value |
|---|---|
| WAL peak (leader) | **16.4 GB**: the cap did not bound it |
| Checkpoints on the leader while the reader ran | 323 partial, 0 that reset the WAL; longest gap between full checkpoints 302 s |
| Decision p99 / max on the leader | 4.19 s / 6.83 s. Every time a reader closed, one commit took 0.77 to 0.94 s; when the last one closed, one commit took 5.8 s (the remaining checkpoint and WAL reset) |
| Followers (no readers) | p99 664 ms, max 1.06 s |
| Point as-of query | p50 0.76 ms, p99 22.0 ms, 7,098 queries, 0 errors |
| Online backup (`VACUUM INTO`) | 5.1 s |
| Subscriptions | all 719,988 events delivered, none dropped |

Why: the background `PASSIVE` checkpoint did copy frames into the database (323 partial checkpoints), but SQLite can only restart the WAL from the beginning when no reader is using it. A reader that reopens the moment the old one closes always holds a snapshot, so the file only grows. A per-transaction age cap is therefore **not** a reader-age policy that bounds the WAL; the policy needs a gate: periodically stop admitting new read transactions, let the current ones finish or hit the cap, run a `RESTART` checkpoint, then reopen. That gated policy is the next run.

**`b4-gate` (30 s cap plus a gate every 60 s: stop new long readers, wait for the open one, `RESTART` checkpoint, reopen)**, 05:00 to 05:06, lock held:

| Measure | Value |
|---|---|
| WAL peak (leader) | **3.24 GB**, bounded (each gate reset it) |
| Gate cycles | 5; each waited 12 to 16 s for the open reader, then the `RESTART` took 0.8 to 1.4 s |
| Longest gap between checkpoints that completed fully | 44 s |
| Decision p99 / max on the leader | 1.20 s / 2.26 s; one commit of 0.5 to 1.0 s per gate cycle (the `RESTART` holds the writer) |
| Followers (no readers) | p99 810 to 826 ms |
| Point as-of query | p50 0.82 ms, p99 13.7 ms, 7,093 queries, 0 errors |
| Online backup (`VACUUM INTO`) | 4.3 s |
| Subscriptions | all 719,998 events delivered, none dropped |

So a gate bounds the WAL, and a full checkpoint completed at least every 44 s (the go line is every 60 s), but at this gate period the WAL peaked at 3.2 GB, over the 1 GB go line. The WAL grows about 40 to 45 MB/s at 2,000 decisions/s on this schema, so staying under 1 GB needs gate period plus reader cap under about 20 s; that is an estimate from this run's growth rate, not a measurement. The cost of the gate is a long reader that is paused for up to the cap each cycle, and a writer stall of about 1 s per `RESTART`.




### B8: leader kill

`b8` (three members, 5k envelope, 2,000 decisions/s for 120 s, 5,000 subscribers on member 1's hub). The generator runs on member 1, which is never the leader (leadership is transferred away first); proposals reach the leader by raft's proposal forwarding. At 60 s `scripts/b8.sh` sends SIGKILL to the leader's process. The generator keeps every request until it is applied on member 1 and re-proposes it, with the same request ID, if it has not been applied within 2 s; dedup is the `requests` table (ADR 0027). 04:07, lock held.

| Measure | Value |
|---|---|
| Longest gap in applied entries on the surviving members | **1.62 s** (kill to the new leader's first commit) |
| Decision latency p99 / max over the run | 2.41 s / 2.80 s (the 2 s retry delay is in this) |
| Requests issued / applied once / applied twice / never applied | 239,998 / 239,998 / 0 / 0 |
| Re-proposals | 3,304 (all for proposals dropped while there was no leader; none was a duplicate) |
| Subscriptions on member 1 | all 239,998 events delivered, none dropped, through the failover (no reconnect needed: the hub is fed from member 1's own apply) |
| Digests, surviving members | equal |

**B8: go**, with the qualifications under "What could not be verified" (process kill, not machine loss; subscriptions on the killed member are not modelled as reconnecting clients).


### Drivers

The same code built with the cgo driver (`mattn/go-sqlite3` v1.14.53, build tag `mattn`, built inside a pod), 04:09 to 04:12, lock held:

| Run | Driver | Members | p50 ms | p99 ms | max ms |
|---|---|---|---|---|---|
| `cgo-b1s-2000` | mattn (cgo) | 1 | 16.7 | 116.3 | 325 |
| `b1s-2000` / `b1s-ramp` step | modernc | 1 | 17.7 to 25.8 | 111.8 to 147.5 | 275 to 293 |
| `cgo-b1-2000` | mattn (cgo) | 3 | 93.5 | 228.0 | 426 |
| `b1-2000-diag` / `b1-ramp` step | modernc | 3 | 107 to 112 | 273 to 353 | 424 to 625 |

The cgo driver is within run-to-run variance single-member and somewhat lower with three members (one run each, so not established). Neither changes the B1 verdict: the time is in I/O, not in the driver. CPU per decision was not compared.


## What could not be verified

- **One node, one disk.** All three members are pods on one VM and write to one Hyper-V virtual disk. Fsync latency there is shared and worse than three machines with their own NVMe; network round trips are better. Every three-member number is a single-node number.
- **Other tracks on the node.** Timed runs held the shared benchmark lock, but other tracks' untimed work and memory use were outside our control; the node's OS page cache was under pressure all night.
- **Scaled durations.** B1 ran 10 minutes, not 30; B4's long reader ran 5 minutes, not 10; B6 used 50,000-row partitions over 20 minutes, not seven days.
- **B3 decisions on another kind.** In the main B3 runs decisions wrote the `scale` kind, assuming admission holds writes to a migrating kind (ADR 0027). One extra run let decisions keep writing the migrating kind (see B3).
- **B3 sizes.** Rows are shipped whole (954 bytes per migrated row); per-field diffs were not tried. One run per variant; the decision p99 baselines moved between 56 and 219 ms across the three runs, so differences under a few hundred milliseconds between variants are noise.
- **B3 subscriptions** are an in-process hub on the leader fed from applied entries; there is no network client and no resume-from-revision protocol, so "resubscribe" is a re-query of the kind by node, 16 at a time.
- **B4 readers on the leader only.** The long reader, as-of queries and backup ran on the leader, the worst placement; followers were not loaded with readers. Each configuration ran once.
- **B8** kills the leader process with SIGKILL, not the machine or its disk; the generator runs on a follower and retries unapplied requests after 2 s, so "resume" includes that retry delay. Subscriptions on the killed member are not reconnected by a client; the surviving members' hubs simply keep delivering.
- **Disk budget.** The no-cap B4 run briefly used 16.7 GB of WAL on one volume (truncated afterwards); peak store use was about 25 GB of the 40 GB budget.
- **No etcd reference run**, no consumer-SSD repeat, no arm64, no mixed SQLite versions (B9), no fairness (B10).

**Layouts** (`layoutbench`):
- All layout numbers come from one VM on one shared virtual disk, single process, no raft. Write rates at 1 and 100 rows per transaction moved by up to 2 times between runs of the same layout, so only the larger gaps (scans, index builds, migration) separate the layouts.
- The page caches were warmed before timing. Cold reads would widen B's gap, because its files are larger.
- One partition boundary only (seed in `p0000`, writes in `p0001`). With many partitions, every `UNION ALL` history view grows an arm per partition in both layouts, and in A also per kind revision.
- Unions, lists and maps were tried on one small kind for correctness, plus one scaled timing. Nested lists, maps of structs and their migrations were not tried.
- The 0.32 to 0.38 s reader stall near the commit of the SQL-command migration, seen in every layout, was not diagnosed.
- The clustering comparison used a smaller envelope (50,000 instances and 50,000 filler objects, 500 tenants), and one run per variant.
- JSONB was tried; STORED generated columns as a middle path were not (they cannot be added with `ALTER TABLE`, so adding one means rebuilding a table).


## What this means for the ADRs

**From B1 to B4 and B6 (store track):**
- **ADR 0009**, "Followers apply entries in batches.": add "Measured on one node with three members on one virtual disk: 5,000 decisions/s applied, but p99 at 2,000/s was 273 to 474 ms. The median is the raft-log fsync; the tail is SQLite commits slowed by page-level write amplification (about 40 to 50 KB written per 1.1 KB decision). Decision tables keep few secondary indexes, and the apply path never runs a checkpoint." The probation sentence stays: B1 is a no-go on this hardware.
- **ADR 0009**, consequence "Large migrations are the hardest case …": replace the last sentence with "Large migrations replicate as results in chunks of about 1,000 rows into the new kind revision's table, invisible until one switch entry; writes to the migrating kind during the build are caught up into the switch entry and briefly blocked by admission (B3: 150,000 objects in 8 to 11 s, decision p99 0.5 to 1.3 s, no election). One-entry results and pinned commands both stall every member's apply loop for seconds (p99 4 to 7 s) and a command also bypasses subscriptions."
- **ADR 0009**, consequence on SQLite's local-file behaviors, after "no reader holds it open for a review": add "Long read transactions have an age cap and pass a gate: periodically the store stops admitting new long readers, waits for open ones to finish or reach the cap, and restarts the WAL. A cap alone does not bound the WAL (a 30 s cap with readers reopening back to back still reached 16.4 GB in 5 minutes at 2,000 decisions/s); a 60 s gate bounded it at 3.2 GB, so the gate period plus the cap is sized from the write rate, and with no policy one 5-minute reader grew it to 16.7 GB and the checkpoint after it stalled the apply loop for 66 s. Checkpoints run outside the apply loop." And after "the freed pages stay in the file": "A partition drop is one write transaction on the apply path (61 ms at 500,000 rows, 1.1 s at 2 million), so partitions stay at about 500,000 rows or fewer."
- **ADR 0002**, consequence on very large kind changes: replace "Whether large migrations are chunked behind a single visible switch is settled by benchmark B3" with "Large migrations are chunked behind a single visible switch (B3); the switch entry carries the rows changed during the build, so the invariant 'the kind and its current objects change in one transaction' holds at the switch."
- **ADR 0027**: add "During a chunked migration of a kind, admission holds new writes to that kind for the switch (measured 0.7 s at 500 decisions/s); requests are not rejected."
- **ADR 0012**: no change from these runs.

**From the layout comparison:**
- **ADR 0012**, after "A translation layer sits between the logical schema and the physical one": add "Each kind revision is a physical table with typed columns, plus one history table per partition. The logical schema is a set of generated views over them, one per kind and one per kind revision for history. The translation layer resolves a kind's revision at the query's time from a `kind_revs` table, and generates partition-aware SQL: correlated as-of subqueries over a partition union are never generated. Lists and maps appear as child tables (`<kind>_<field>` with the parent's id, a position or key, and the parent's revision in history). A union appears as a tag column plus one column per variant field." The SQL surface open question in `design.md` can point to this.
- **ADR 0002**, in "History is never migrated": add "Old kind revisions keep their own tables; a migration creates the new revision's table and drops only the old current table, in the same transaction as the rewritten objects (150,000 objects: 3.0 s apply, 251 MiB WAL, readers unblocked, on one VM)."
- **ADR 0009**, in the consequence on SQLite's local-file behaviors: add "In WAL mode a reader connection's page cache is emptied whenever another connection has committed, so only the writer keeps a warm in-process cache; readers rely on the OS page cache (or memory-mapped I/O) and should keep small caches. On the spike VM, the first read after a write cost 0.3 s with a full 1 GiB reader cache."
- **ADR 0012** (or wherever query isolation is decided, with the query-security spike): "Tables that tenants query are clustered by tenant (`WITHOUT ROWID`, primary key starting with the tenant), so one tenant's query time does not depend on other tenants' rows in that table. Decision tables are not clustered, because clustering costs about a third of their write rate." This applies only if timing side channels between tenants are in scope.


## How to rerun

Everything is in `experiments/store-spike/`. Scripts read the kube context, namespace and node from `experiments/local.env` (not committed).

1. `scripts/deploy.sh` creates the Service and StatefulSet (`k8s/store.yaml`, node substituted from the environment).
2. Build and copy: `cd storespike && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o storespike .`, then `kubectl cp storespike store-N:/data/bin/storespike` and `kubectl cp scripts/start-member.sh store-N:/data/bin/` for N = 0, 1, 2. The cgo variant is built in a pod: `CGO_ENABLED=1 go build -tags mattn -o /data/bin/storespike-cgo .`.
3. Seed in every pod (deterministic, 14 s for 5k): `/data/bin/storespike seed --seedsize 5k --out /data/seed/5k.db` and `--seedsize homelab --out /data/seed/homelab.db`.
4. **Key result:** `scripts/rerun.sh` takes the benchmark lock, runs three members at 2,000 decisions/s for 5 minutes on the 5k envelope and prints per-member p50/p99/max and digests.
5. Any run: `scripts/run.sh RUN MEMBERS SIZE member-flags...` (every timed run of the night is a line in `scripts/block-0200.txt`, `block-0300.txt`, `block-0400.txt`, `block-0500.txt`; `scripts/block.sh FILE` runs one inside the lock); B8 is `scripts/b8.sh b8 60`; `RAFTBASE=/shm` puts the raft log on the pod's memory-backed `emptyDir`; `BIN=/data/bin/storespike-cgo` selects the cgo driver. Per-second CSVs and per-member summaries land in `results/`; `scripts/phases.py results/RUN-m*.csv` gives the window table, `scripts/summarize.py` the summaries.
6. Diagnosis of the p99 (for an independent check): the CSV columns `fsync_ms_p99` (raft-log fsync, per second), `apply_tx_ms_max`, `commit_ms_max`, `bg_ckpt_ms` (background checkpoint duration), and `dev_w_ios`, `dev_w_kb`, `dev_busy_ms`, `dev_wait_w_ms` (from `/proc/diskstats` for the device behind `/data`, so they include every pod's I/O on that disk) against `own_w_kb` (this process's writes). Each summary has `raftlog_fsync` (whole-run fsync distribution). CPU profiles: `curl localhost:8080/debug/pprof/profile` inside a pod during a run.

**Layouts** (from `experiments/store-spike/layoutbench/`, with `experiments/local.env` present): `./deploy.sh` creates the `store-layout` pod and volume and copies the binary in; `./seed.sh` seeds A, B and BJ at both sizes (untimed, about 2 minutes); `./run.sh B 5k` runs one full comparison case (writes, reads, DDL, the migration, as-of across it) under the benchmark lock and copies its output to `results/B-5k-rows.txt`; `./batch.sh "A 5k" "B 5k"` runs several cases in one lock hold. `go run . shapes -db /tmp/shapes` prints the unions, lists and maps example on any machine; `./run.sh A,AC,B,BC 50000 cluster x cluster-50k` reruns the tenant-clustering comparison (about 2 minutes, no seed needed). `lock.sh` only takes the lock in minutes 30 to 59 of the hour, for at most 10 minutes (`NEED_MIN`).


## Objects left in the namespace

All labeled `track=store`: Service `store` (headless), StatefulSet `store` (3 pods, `golang:1.26-bookworm` running `sleep infinity`, each with a 1 GiB memory-backed `emptyDir` at `/shm`), and PersistentVolumeClaims `data-store-0`, `data-store-1`, `data-store-2` (`local-path`, 12 GiB requested). The volumes hold seed files, the last run's database and logs. The ConfigMap `bench-lock` is not ours to leave; it is deleted after each hold.

- Pod `store-layout` and PersistentVolumeClaim `store-layout` (12 GiB, `local-path`), both labelled `track=store` (the layout comparison). The volume holds seeded databases in `/data/seed` and results in `/data/results`.



## Independent verification of the layout comparison

Written by a verifier who did not run the layout comparison. Everything here was rerun or measured fresh; the author's files are unchanged. Scripts and raw output: `experiments/store-spike/layoutbench/verify/` (`vb/` is the Go program, `results/` its output). Same pod (`store-layout`, 3 CPU, 6 GiB), same SQLite (3.54.1 through `modernc.org/sqlite` v1.64.0), same one VM and shared virtual disk. Timed runs held the benchmark lock as owner `store-layout`. Runs marked "laptop" ran on the laptop (Apple M2) and are for cause and shape, not for comparison with cluster numbers.

### Headline comparison, rerun three times

The author's code, unchanged (built from `layoutbench/` as `/data/bin/lb-orig`), at the 5,000-node size (1,000,000 objects), phases `write,read,ddl,mig`, on a fresh copy of each seed per run (`verify/rerun.sh`, `results/r{1,2,3}-{A,B,BJ}.txt`, `summarize.py`). Three runs per layout in two lock holds (02:38 to 02:41 and 03:38 to 03:44), layout order rotated between rounds. Cells: median of three (lowest to highest), with the author's single run beside it.

| Metric | A typed: median (range) | author | B JSON: median (range) | author | BJ JSONB: median (range) | author |
|---|---|---|---|---|---|---|
| Writes, 1 row per tx, rows/s | 1,960 (1,490 to 1,970) | 1,893 | 1,990 (1,980 to 2,020) | 1,695 | 2,050 (2,040 to 2,060) | 1,669 |
| Writes, 100 rows per tx, rows/s | 4,020 (3,840 to 4,050) | 3,794 | 3,820 (3,760 to 3,900) | 3,637 | 4,000 (3,970 to 4,140) | 3,930 |
| **Writes, 2,000 rows per tx, rows/s** | **11,200 (11,200 to 11,300)** | 10,521 | **9,330 (9,320 to 9,420)** | 8,840 | **10,100 (10,100 to 10,200)** | 9,830 |
| Batch p99 at 2,000 rows | 232 ms (222 to 235) | 239 | 270 ms (268 to 278) | 295 to 363 | 247 ms (243 to 250) | 255 |
| Point, p50 / p99 | 0.031 / 0.095 ms | 0.03 / 0.09 | 0.046 / 0.094 ms | 0.05 / 0.12 | 0.043 / 0.091 ms | 0.04 / 0.11 |
| Point as-of, p50 / p99 | 0.103 / 0.164 ms | 0.10 / 0.18 | 0.164 / 0.239 ms | 0.18 / 0.35 | 0.161 / 0.220 ms | 0.17 / 0.24 |
| As-of join, p50 / p99 | 16.1 / 20.0 ms | 15.7 / 19.1 | 18.8 / 21.5 ms | 19.2 / 25.4 | 18.0 / 20.6 ms | 17.8 / 21.1 |
| **Tenant list, p50** / p99 | **0.43 ms (0.40 to 0.44)** / 2.8 | 0.46 / 3.3 | **1.96 ms (1.96 to 1.96)** / 3.4 | 2.1 / 3.7 | **0.68 ms (0.67 to 0.69)** / 3.2 | 0.71 / 3.4 |
| Indexed field (`node`), p50 / p99 | 0.113 / 0.188 ms | 0.12 / 0.20 | 0.198 / 0.319 ms | 0.21 / 0.37 | 0.156 / 0.319 ms | 0.16 / 0.29 |
| **Non-indexed filter, p50** / p99 | **31.8 ms (31.0 to 32.1)** / 33.6 | 32 / 36 | **245 ms (244 to 245)** / 266 | 258 / 314 | **81.5 ms (81.4 to 81.8)** / 91.3 | 90 / 122 |
| **New kind + 100 objects** | **9.0 ms (4.5 to 15.2)** | 7.6 | **142 ms (140 to 145)** | 154 | **137 ms (133 to 148)** | 152 |
| Add an optional field | 1.5 ms (1.4 to 1.7) | 1.6 | 0.32 ms | 0.4 | 0.40 ms | 0.4 |
| Index an existing field | 64 ms (63 to 65) | 68 | 397 ms (397 to 400) | 429 | 223 ms (222 to 224) | 241 |
| **Migration, 150,000 objects, apply** (commit) | **2.9 s (2.8 to 3.0)** (0.99 s) | 3.0 (1.1) | **5.9 s (5.8 to 6.0)** (1.75 s) | 6.6 (2.1) | **5.8 s (5.8 to 6.0)** (1.57 s) | 6.5 (1.8) |

**The headline holds.** Every number the author reported is within about 10% of the median of three reruns, and the spread between reruns is small (under 3% for the 2,000-row write rate, the reads and the migration). The layout ordering is the same in every run: A writes about 20% faster than B and 11% faster than BJ at 2,000 rows per transaction; the tenant list is 4.5 times faster than B and 1.6 times faster than BJ; the non-indexed filter 7.7 and 2.6 times; the migration 2.0 times; creating a kind with indexes 15 times. At 1 and 100 rows per transaction the three layouts are within the noise of this disk (A's lowest single-row run, 1,490 rows/s, was its first). The migration gap is slightly smaller than the author's (2.0 times rather than 2.2) because B and BJ were 10% faster in the reruns.

### Is the comparison fair?

From reading `main.go` and the author's `EXPLAIN QUERY PLAN` output, and from the decomposition below:

- **Settings are identical.** All three layouts open through the same two functions: WAL, `synchronous=NORMAL`, `busy_timeout`, a 1 GiB `cache_size` per connection, one writer and one reader connection; page size 4,096 and no auto-vacuum in all three seed files.
- **B has the indexes a competent per-kind-partial-index design would have**: expression indexes `ON obj(json_extract(f,'$.node')) WHERE kind='instance'` on exactly the two fields A indexes, `(kind, tenant)` for A's tenant index, the primary key for point reads, and per-partition `(kind, id, rev)` and `(kind, tenant, rev)` on history. Every query has the same plan shape in both layouts; the generated views do not defeat any index (the planner proves the partial index's `WHERE kind='instance'` from the view's filter).
- **Incidental differences, all small or inherent:** B's keys carry the kind name as text (`'instance'`) in every primary-key and index entry; B's writes include `json.Marshal` in Go; B's non-indexed filter walks the `(kind, kind_rev, id)` key and looks each row up by rowid, while A scans its own table in order (inherent to sharing one table across kinds). In the migration, A loads a fresh table and builds its indexes after the load, while B rewrites 150,000 rows in place in the 1,000,000-row `obj` (the primary key changes because `kind_rev` is in it) and maintains its expression indexes row by row; inserting new rows and deleting the old would not be cheaper.
- **Where the design of B, not generic storage, is the cost:** "new kind + 100 objects" (142 to 154 ms) is the two partial indexes scanning all of `obj`, and the 300-kind write slowdown is the quadratic cursor list above. Both disappear with a shared index table, at the price of rewriting filters.
- **Read numbers are best cases for both layouts**: they were taken on a reader that had just been warmed, with no writes in between. Under writes the reader's cache is emptied (see the page-cache section).

- **Where B's non-indexed time goes** (`vb fair`, laptop, homelab size; `results/` will hold the cluster run `fair.txt` if its lock hold completed): A 0.25 ms; B 4.9 ms; B with a `VIRTUAL` generated column for the field 4.87 ms (no help, it is still `json_extract` per row); B with a `STORED` generated column 0.53 ms; BJ 1.15 ms. So the gap is JSON extraction per row, as the author says, and a stored column closes most of it at a write cost.
- **DDL with data in one transaction** (`vb ddltx`, laptop): prepared statements survive an `ALTER TABLE ADD COLUMN` (re-prepared transparently), but `SELECT *` on the physical table silently changes its column count (14 to 15) while the same statement through the view stays at 11. Generated SQL should name columns.

### Side finding: a commit empties every reader's page cache

Reproduced and sized (`vb cache`, cluster node, lock hold 04:37 to 04:40; `results/cache-5k.txt`, `results/cache-homelab.txt`). A reader connection is warmed, another connection commits a one-row update, and the reader's next point read is timed; four times per setting, refilling the cache each time. Layout A, 5k size (805 MiB file).

| Reader `cache_size` | Cache filled to | First point read after a commit, p50 | Next read | Under a writer at 100 commits/s: point p50 / p99, tenant list p50 |
|---|---|---|---|---|
| 2,000 KiB | 2 MiB | 0.14 ms | 0.04 ms | 0.07 / 0.25 ms, 1.19 ms |
| 64 MiB | 65 MiB | 26 ms | 0.08 ms | 0.08 / 1.24 ms, 2.10 ms |
| 256 MiB | 263 MiB | 104 ms | 0.09 ms | 0.08 / 1.23 ms, 2.10 ms |
| 1 GiB (the author's setting) | 807 MiB | **300 ms** | 0.11 ms | 0.08 / 1.43 ms, **2.11 ms** |
| any of the above, with `mmap_size` 2 GiB | 0 MiB (pages are mapped) | **1.3 ms** | 0.05 ms | 0.06 / 0.55 ms, **0.44 ms** |
| (steady state, no writes, 1 GiB cache) | | 0.033 ms | | tenant list 0.42 ms |

At homelab size (39 MiB file, 16 MiB cached) the first read is 5.4 to 5.8 ms, 0.28 ms with mmap.

- **Confirmed: any commit by another connection empties the whole cache, and the first read pays to free it, about 0.37 ms per MiB cached on the cluster node.** `cache_used` drops to zero after one commit in every setting. Under a steady writer the reader's cache never refills, so a big reader cache buys nothing: the tenant list ran at 2.1 ms under 100 commits/s with 64 MiB to 1 GiB caches, five times its 0.42 ms steady time and slower than with a 2 MB cache.
- **Most of the free time is this driver.** A CPU profile of the 300 ms first read (`cache-reset.prof`) is 80% `madvise` system calls from `modernc.org/memory`'s allocator returning freed page buffers to the kernel and 10% `sqlite3MemSize`. The C library resets too (a scan after a commit is 2 to 3 times slower than warm), but freeing a 300 MiB cache took 3 to 10 ms in C against 29 to 31 ms in this driver, both on the laptop on the same file (`ctest_cache2.py`, `results/ctest-cache-laptop.txt`, `results/cache-big-laptop-go.txt`).
- **Shared cache is not a cure.** With `cache=shared` the reader's first read after a commit is 0.04 ms, but a reader of a table with an open write transaction blocks (3 s timeout reached) on SQLite's table locks, which stalls readers behind every apply batch.
- **What removes it: memory-mapped I/O with a small reader cache.** With `mmap_size` above the file size the reader's pages come from the kernel's mapping, the reset costs 1.3 ms at 805 MiB, and reads under a steady writer run at their no-write speed (tenant list 0.44 ms). The writer keeps its large cache (it is not reset by its own commits). The catch is the author's B1 finding: mmap pages are the OS page cache, which this shared node evicted; on a node with memory for the database file it is the right setting, and the store's memory budget should count the file, not a per-connection cache. A C driver would cut the free cost about tenfold but not the refill.

### B's slowdown with many kinds: cause found

Reproduced on the cluster node: 1,000 inserts of one kind into `obj` took 651 ms with 300 kinds (author: 779 ms) and **7.9 s with 1,000 kinds**. It is not linear in the number of kinds. On the laptop (`vb bins`, `results/bins-laptop.txt`), 1,000 inserts took 7 ms at 10 kinds, 81 ms at 100, 1.49 s at 300 and 6.4 s at 600: quadratic in the number of partial indexes on `obj` (two per kind).

Cause, from a CPU profile of the inserts at 600 kinds: 67% of the time is in `sqlite3BtreeCloseCursor` and 27% in `btreeCursor`. Every `INSERT` into a table opens a write cursor on **every** index of that table, including partial indexes whose `WHERE kind = '...'` is false for the row, and SQLite keeps open cursors in one linked list per database file that both opening (to flag other cursors on the same b-tree) and closing (to unlink) walk. With 1,200 indexes on `obj`, each statement does about 1,200 × 1,200 list steps. The VDBE program also grows linearly (100 opcodes per insert with the kind's own two indexes; 31,853 with 1,200). Plain `INSERT` or `ON CONFLICT DO UPDATE`, new ids or conflicts, a literal or a bound `kind`: all the same. Dropping the other kinds' partial indexes brings 1,000 inserts back to 4 to 7 ms.

So the slowdown is a property of "one shared table with per-kind partial indexes", not of generic storage. A generic layout that keeps secondary fields in one shared index table, `idx(kind, field, v, id)` `WITHOUT ROWID`, maintained by the writer, inserts 1,000 rows (with two index rows each) in 7 ms at 300 kinds and 16 ms at 5,000 kinds, and looks up by field in 0.015 ms (`vb bidx`, laptop). Its price is that the query layer has to rewrite a filter on an indexed field into a join with `idx`; a generated view cannot do that.

The same quadratic applies to any one table with many indexes, so it does not hurt A (three or four indexes per table).

### Layout A with thousands of kinds

The author measured A at 300 kinds only, and found B's insert slowdown there. Kinds here are data that tenants create, so A was measured at 300, 1,000, 2,500 and 5,000 kinds (`vb kinds` builds the files, `vb kindsm` measures them; `results/kindsm-*.txt`). Each kind as the author's `schema` phase makes it, with two history partitions: in A a current table with three indexes (tenant and two fields), two history tables each with an index, a current view and a history view (13 schema objects); in B two partial indexes on `obj` and two views. Files were built on the laptop (empty tables) and measured on the cluster node in one lock hold, 02:51 to 02:53.

| Kinds | 300 | 1,000 | 2,500 | 5,000 |
|---|---|---|---|---|
| A: schema objects / schema SQL text | 3,904 / 0.3 MB | 13,004 / 1.1 MB | 32,504 / 2.8 MB | 65,004 / 5.5 MB |
| A: file with every table empty | 13.5 MiB | 45 MiB | 112 MiB | 225 MiB |
| A: open a connection and run its first query, p50 | 11 ms | 61 ms | 245 ms | **788 ms** |
| A: schema memory per connection (`SQLITE_DBSTATUS_SCHEMA_USED`) / process RSS per connection | 1.9 / 3.9 MiB | 6.3 / 13 MiB | 16 / 28 MiB | **32 / 52 MiB** |
| A: a warm reader's first query after another connection's DDL, p50 | 14 ms | 72 ms | 253 ms | **778 ms** |
| A: same, eight readers at once, each | 142 ms | 762 ms | 2.3 s | **6.2 s** |
| A: prepare a two-kind join, p50 | 0.013 ms | 0.013 ms | 0.015 ms | 0.017 ms |
| A: a 2,000-row write transaction, p50 | 16.5 ms | 18.4 ms | 18.0 ms | 17.4 ms |
| A: same with a new kind created in it | 20.7 ms | 30.4 ms | 48.9 ms | **86.8 ms** |
| A: same with one `ALTER TABLE ... ADD COLUMN` in it | 31.9 ms | 86.9 ms | 262 ms | **803 ms** |
| A: creating one kind on its own, p50 (laptop, while building) | 1.6 ms | 5.6 ms | 16 ms | 40 ms |
| B: schema objects / schema SQL text | 1,213 / 0.3 MB | 4,013 / 1.0 MB | 10,013 / 2.4 MB | 20,013 / 4.8 MB |
| B: open and first query, p50 | 10 ms | 49 ms | 183 ms | 627 ms |
| B: schema memory / RSS per connection | 2.9 / 5.4 MiB | 9.6 / 19 MiB | 24 / 45 MiB | 48 / 86 MiB |
| B: prepare a two-kind join, p50 | 0.25 ms | 0.83 ms | 2.1 ms | 5.6 ms |
| B: 1,000 inserts of one kind, one transaction | 651 ms | 7.9 s | not run | not run |

What it shows:
- **Every schema change costs every connection a full schema reparse.** SQLite keeps the parsed schema per connection; a DDL commit by anyone bumps the schema cookie, and each other connection reparses all of `sqlite_schema` before its next statement. At 5,000 kinds that is 0.78 s per reader per DDL, in any kind, by any tenant. In this driver concurrent reparses did not run in parallel: eight readers took 6.2 s each, about eight times one. With the C library (below) seven concurrent reparses took 2.7 times one, so they overlap partly but still slow each other. Prepared statements are kept but re-prepared transparently.
- **`ALTER TABLE ADD COLUMN` reparses the whole schema inside the writer's transaction**, so the common compatible change (an optional field) costs the apply loop 0.8 s at 5,000 kinds, against 1.6 ms in the author's run with a handful of kinds. Creating a kind costs O(schema) too (SQLite rescans `sqlite_schema` to load the new objects): 70 ms of extra apply time at 5,000 kinds, 40 ms on its own. The next plain transaction after either is not slower.
- **Memory per connection grows with kinds**: 32 MiB of parsed schema (52 MiB of RSS) per connection at 5,000 kinds. With a reader pool of 16 connections per member that is close to 1 GiB per member before any page cache.
- **Planning stays flat in A** (each kind's own table has few indexes); in B it grows, because the planner considers every partial index on `obj` (5.6 ms to prepare a join at 5,000 kinds).
- **B as built is no better on the reload costs**: its two views per kind carry long `json_extract` column lists, so its schema text and parse time are about the same as A's and its parsed schema is larger. The reparse cost comes from per-kind objects in SQLite's schema, mostly views; it is not specific to typed tables. Removing the views halves A's cost but not B's (below).
- **A kind per tenant with the same name** cannot use the kind name as the table name: SQLite identifiers are case-insensitive (`k_Foo` and `k_foo` collide), and every view lives in the one schema, so "each tenant sees its own `instance`" cannot be done with one view per kind; the translation layer has to map (tenant, kind) to a table id (`k_<id>_r<rev>`) and rewrite names, and then the per-kind views are not needed at all. Five hundred tenants each defining the same ten kinds is 5,000 kinds in the table above.
- **Not a driver artifact.** The same A file at 5,000 kinds opened with the C library (SQLite 3.54.0 through Python, laptop, `ctest.py`, `results/ctest-laptop-A5000.txt`): open and first query 357 ms, `ALTER TABLE ADD COLUMN` transaction 411 to 780 ms, a reader's first query after it 394 to 401 ms, seven readers at once 1.05 to 1.10 s each (2.7 times one). The laptop is faster per core than the VM; the shape is the same.
- **Views are about half of it in A.** Without the two per-kind views (the translation layer emitting SQL against the physical tables instead), A at 5,000 kinds has 55,004 objects and 4.2 MB of schema text, and open plus first query took 267 ms instead of 504 ms with the views (laptop). Tables and indexes alone still cost O(kinds) on every reparse. B without views is worse, not better: its 10,000 partial indexes on one table make schema loading quadratic (32, 183 and 737 ms at 1,000, 2,500 and 5,000 kinds, laptop).

**Kind revisions.** If every incompatible kind change makes a new physical table (as ADR 0012 says), old revisions keep their history tables forever (ADR 0002: history is never migrated). 500 kinds with 20 revisions each and two history partitions, built on the laptop (`vb revs`, `results/build-laptop.txt`): A has **20,502 tables and 73,004 schema objects** (7.4 MB of schema SQL, a 258 MiB file of empty tables, 2 min 49 s to create); B has 5 tables and 11,513 objects (all views; 5.6 MB of SQL, 11 MiB). Each partition boundary adds a history table per live kind, and each revision adds one more, so with weekly partitions kept for a year the same 500 kinds would have about 500 × (52 + 20) = 36,000 history tables, each with two indexes. An as-of query that spans revisions is a `UNION ALL` of one history view per revision, each a `UNION ALL` of one arm per partition, with the column superset and NULLs for absent columns (the author's Q3); in B the same SQL works through views, or one scan of each partition with `kind_rev IN (...)`.

### Recommendation

The author recommends layout A, typed tables per kind revision, behind generated views. The measured advantages are real and reproduced: on the hot paths (decision writes in large batches, the tenant list, scans, the migration that stalls the apply loop) A is 1.2 to 7.7 times faster, and nothing in the fairness review takes that away. For the kinds the system itself defines, and for any kind read as hot as `instance`, I agree with A.

The comparison does not cover what grows with tenants: the number of kinds. With kinds as tenant data, the dominant cost is not the row layout but the number of objects in SQLite's schema. At 5,000 kinds every DDL by anyone costs every other connection a 0.8 s reparse, an `ALTER TABLE ADD COLUMN` costs the apply loop 0.8 s, and each connection holds 32 MiB of parsed schema. A pays it per table; B as built pays it too (views, and partial indexes that also make its inserts quadratic). So my recommendation is A, with three changes:

1. **No per-kind SQLite views.** The translation layer (ADR 0012 already rewrites tenant SQL) should emit SQL against physical tables named by a kind id, not by the kind's name. That halves A's schema, removes the case-insensitive name collision, and lets two tenants each have an `instance`.
2. **A budget on schema objects per database file**, enforced at admission: kinds × (current table + indexes) + kinds × revisions × partitions × history tables. Below about 1,000 kinds (reparse 72 ms, 6 MiB per connection) A as is works. Above it, tenant-defined kinds need either more database files (one per tenant group, each with its own schema) or a generic table for them.
3. **If a generic table is used for tenant kinds, use JSONB with one shared index table `idx(kind, field, v, id)`, not per-kind partial indexes.** Its schema is constant, inserts stay at 7 to 16 ms per 1,000 at 5,000 kinds, and the cost is the 2.6 times slower scans measured here.

**What would change my mind.** The number of kinds per store and the rate of kind changes. If kinds per store stay in the hundreds and kind DDL is a few per hour, plain A, views included, is the right answer and point 2 is moot. If tenants define thousands of kinds and query them as heavily as system kinds, the measurement that decides is a reader pool of the production size under the expected DDL rate (reparse latency and memory per member), against the same queries on JSONB with a shared index table.

### Not finished in this verification

Queued under the lock when this section was written (04:41), results to appear in `verify/results/` if the holds ran: `fair.txt` (non-indexed decomposition on the cluster node), `ddltx.txt` (DDL in a 2,000-row transaction at 1M objects, readers during it), `revsm.txt` (open time and cross-revision as-of on the 20-revision files), `kindsm-{A,B}5000-noviews.txt` (5,000 kinds without views on the cluster node). The no-views and revision numbers above are laptop numbers. The 8-reader reparse serialization was measured only in this driver on the cluster node and in C on the laptop.

## Independent investigation of the B1 latency

The question: is B1's "no-go" a verdict on SQLite under Raft, or on the disk? B1 failed on latency: with three members at 2,000 decisions a second, p99 was 273 to 474 ms, against a 50 ms go line and a 200 ms no-go line. This section is by an investigator who did not write the harness, and the author's sections above are unchanged. The work used a copy of the committed harness with timing added for each entry. A trace records about a dozen timestamps for each leader decision, from its intended send time to after its SQLite commit. Same envelope as the author's runs (5k, `synchronous=NORMAL`, modernc), 2,000 decisions a second for 120 s, the first 5 s dropped. One difference: the investigation's seed is the 5k seed without its two filler tables (279 MB rather than 907 MB), so that a member's database fits in a pod's 1 GiB memory-backed directory. The code and scripts are in `experiments/store-spike/verify/`.

### Test beds and their sync latency

Each figure is from 10,000 writes of 4 KB, each followed by the sync call named (`verify/syncbench`).

| Bed | Sync call | p50 | p99 | max |
|---|---|---|---|---|
| The cluster node: a Hyper-V VM, one virtual disk shared by the three pods | `fdatasync` | about 2.3 ms (the author's figure); 4.2 ms p50 and 13 ms p99 per raft `Ready` with three members fsyncing | | |
| An OrbStack VM on the laptop, virtio disk | `fdatasync` | 1.76 ms | 8.2 ms | 45 ms |
| The same VM, `/dev/shm` | `fdatasync` | 0.001 ms | 0.006 ms | 0.28 ms |
| The laptop's NVMe, native | `fsync` (reaches the drive's cache only) | 0.05 ms | 1.7 ms | |
| The laptop's NVMe, native | `F_BARRIERFSYNC` | 0.33 ms | 2.6 ms | |
| The laptop's NVMe, native | `F_FULLFSYNC` (what Go's `File.Sync` uses) | 5.0 ms | 9.3 ms | |

The OrbStack VM's sync is real: it costs about as much as the cluster's. Neither VM resembles the specified hardware: three machines, each syncing in 0.1 to 0.3 ms. Three members in the one OrbStack VM were CPU-bound, with p99 79 to 171 ms even with every file in memory. The native laptop runs were spoiled by other work (load average 18 to 22). Neither is used below for three-member figures. The OrbStack VM is used for single-member runs, where it was clean, and the cluster for all three-member results.

### Where the time goes

Each decision's time from its intended send to its leader-side apply is split into the parts below. The figures are the p99 of each part, in ms, on the leader. Applied p99 is the B1 latency. Raft-commit p99 stops when the entry is committed in raft, before apply.

| Part (trace segment) | Cluster, 3 members, as committed (`c3-disk`) | Cluster, SQLite in memory, raft log on disk (`c3-shm`) | The same, with etcd's ordering (`c3-shm-sa`) | OrbStack, 1 member, on disk (`s1-disk`) | OrbStack, 1 member, all in memory (`s1-shm`) |
|---|---|---|---|---|---|
| Generator lag (`gen`; harness only) | 2.4 | 2.3 | 2.3 | 6.9 | 7.2 |
| Waiting to be proposed, until the raft `Ready` (`toraft`) | 38.5 | 12.2 | 11.9 | 106.5 | 0.3 |
| Raft append and fsync (`fsync`) | 43.5 | 16.8 | 15.0 | 92.5 | 0.1 |
| Replication round trip, until committed (`repl`) | 70.3 | 29.1 | 14.4 | 0.6 | 0.2 |
| Commit until handed to apply (`topush`) | 41.8 | 15.2 | 0.0 | 63.0 | 0.0 |
| Waiting in the apply queue (`applyq`) | 78.0 | 4.3 | 4.5 | 157.5 | 4.4 |
| SQLite apply: execute (`exec`) | 8.4 | 2.2 | 2.1 | 25.8 | 2.9 |
| SQLite apply: `COMMIT`, which includes the autocheckpoint (`commit`) | 100.6 | 9.8 | 9.8 | 185.2 | 3.0 |
| Checkpoint on the apply path (explicit checkpoint mode only) | n/a | n/a | n/a | n/a | n/a |
| **Applied p50 / p99** | **84 / 201** | **24 / 68** | **15 / 42** | **35 / 420** | **3.4 / 13.5** |
| Raft-commit p99 | 114.5 | 51.8 | 36.7 | 187.9 | 7.4 |
| Entries per raft fsync, p50 / p99 | 22 / 84 | 8 / 28 | 8 / 26 | 6 / 86 | 1 / 5 |

The parts' p99s do not add up to the total's p99. The trace and the `decompose.py` output for each run also give each part's share of the slowest 1%.

- In `c3-disk`, the raft side (`toraft`, `fsync`, `repl` and `topush`) is 60% of the slowest 1%, and the apply side (queue plus `COMMIT`) is 35%.
- In `c3-shm`, the raft side is 92%.
- In `s1-disk`, `COMMIT` is 37%, the apply queue 21%, and waiting for raft 20%.

The baseline (`c3-disk`, p99 201 ms) is lower than the author's 273 to 474 ms. The likely reason is the smaller seed: the run had the same code, rate, members and disk.

**The checkpoint, measured separately.** The committed harness sets `wal_autocheckpoint=4096`. SQLite therefore runs the checkpoint inside the `COMMIT` that crosses 16 MiB of WAL, so its cost appears in `commit`. To time it on its own, one single-member OrbStack run turned autocheckpoint off and ran a PASSIVE checkpoint on the apply goroutine after the `COMMIT`. In that run the raft log was in memory and SQLite was on the disk (`s1-rshm-app`).

- The run had 464 checkpoints, 0.8% of transactions. Their times were p50 83 ms, p99 132 ms, max 163 ms.
- 99% of the 467 stall episodes (decisions over 50 ms, overlapping episodes merged) contained a checkpoint, and every checkpoint fell inside a stall.
- `COMMIT` outside checkpoints had p99 2.3 ms.
- Applied p99 was 126 ms. Raft-commit p99 was 7.2 ms.

### Stall analysis and the five checks

1. **Checkpoint stalls.** This is the stall mechanism. The stalls were counted by the generator, which is open loop: each decision has an intended send time on a 1 ms ticker, and latency counts from that time.
   - In `s1-disk` there were 400 stall episodes in 115 s. Their median length was 143 ms; the largest lasted 2.7 s, and the largest 20 held 26% of slow decisions. The stalls are many, regular and similar, one per checkpoint, not a few rare events.
   - The variants (OrbStack, one member, raft log in memory, p99 in ms):

     | Variant | p99 |
     |---|---|
     | committed mode: autocheckpoint plus a background pass every second | 147 |
     | checkpoint on the apply goroutine (`app`) | 126 |
     | "smart" (a background pass every 50 ms; the apply goroutine checkpoints only when little is left to copy) | 330, worse: the background pass competes for the same disk |
     | `synchronous=FULL` | 193 |
     | `synchronous=OFF` | 21 |
     | every file in memory | 13.5 |

   - Splitting the files with a bind mount: with the WAL in memory and the database on disk, p99 was 149 ms. With the database in memory and the WAL on disk, it was 212 ms. Either half on the slow disk is enough, because a checkpoint fsyncs both.
2. **Reader effect.** None in B1. Besides the writer, the only connection is the checkpointer, and B1 has no readers. The all-in-memory run, at 13.5 ms, shows no stall from emptied caches.
3. **Batching.** The apply loop already batches what has queued.
   - On the cluster disk the batches were 24 entries per transaction at the median and 130 at p99.
   - With everything fast they were 1 to 2.
   - Larger batches do not shorten a checkpoint. They only spread it over more decisions.
4. **GC and JSON.**
   - About 42 GC cycles in 120 s. Pauses peaked at 4 ms (once 10 ms).
   - Decoding a batch's JSON costs p99 0.3 to 2.5 ms. Encoding costs 0.01 ms.
   - Neither matters.
5. **Generator.**
   - The open-loop generator lags its intended send times by p99 2.3 ms on the cluster and 7 ms on the laptop VM. That is small, and it counts against the store.
   - The harness's raft loop is not etcd's:
     - It fsyncs, then sends, then hands committed entries to apply, all in series.
     - So a follower's append waits for the leader's fsync.
     - A committed entry waits for the next fsync before it is applied (`topush`).
   - etcd sends before its own fsync and applies before saving. `-sendfirst -applyfirst` does the same. It took the cluster run with SQLite in memory from 68 to 42 ms.

**The supervisor's three items.**

- *Why does a 1 KB decision cost 40 to 50 KB of writes?* `verify/scripts/walamp.py` counted WAL pages per decision on the 5k seed, in a copy using Python's sqlite3. Each decision with the committed schema touches these 4 KB pages: the kind table's leaf, three secondary-index leaves, the history row and its index, the `requests` row and its index, and the metadata. It also touches interior pages.

  | Variant | Batch 1 | Batch 5 | Batch 50 | Batch 500 |
  |---|---|---|---|---|
  | Committed schema, 4 KB pages | 13.3 pages = 53 KB | 8.5 pages = 34 KB | 5.8 pages = 23 KB | 3.7 pages = 15 KB |
  | No secondary indexes on the decision table | | 3.7 pages = 15 KB | | 1.25 pages = 5 KB |
  | History append-only, without its index | | 6.9 pages = 28 KB | | 3.7 pages = 15 KB |
  | 1 KB pages | | 11.4 pages = 12 KB | | |

  So the author's 40 to 50 KB is the unbatched figure. Its two causes are page size and secondary indexes. The page-cache spill threshold does not apply: the writer's cache is 1 GiB and no transaction spills. These counts are of WAL frames. A checkpoint copies each distinct page once, so it writes less, but those writes are random.
- *What is slow in `COMMIT` with `synchronous=NORMAL`?* The checkpoint that the autocheckpoint runs inside it, not the WAL write.
  - With the checkpoint taken out of `COMMIT`, `COMMIT` had p99 2.3 ms with the WAL on the disk.
  - Every apply-path checkpoint coincided with a stall.
  - The memory-and-disk splits are under check 1 above.
  - One more effect appears only on the cluster: SQLite's writeback competes with the raft log's fsync on the one virtual disk.
    - With SQLite on the disk, the raft fsync per `Ready` was p50 10.8 ms and p99 42 ms.
    - With SQLite in memory it was 4.2 ms and 13.6 ms.
    - Even with `synchronous=OFF` it was 5.8 ms and 26 ms.
- *The decisive run.* SQLite's files were in memory and the raft log was on the real disk with real fsync, with three members on the cluster. p99 was 68 ms as committed and 42 ms with etcd's ordering, against 201 ms with SQLite on the disk. The cause is SQLite's file writes to this virtual disk. Its checkpoints stall the apply loop, and its writeback slows the raft log's fsync. Raft on the same disk is not the cause. Once the ordering is fixed, the raft path alone gives p99 under 50 ms even at 4 ms per fsync. So the design question is not whether SQLite under Raft can work. It is how the apply loop bounds its commit latency when the database's storage is slow. Two other things move SQLite off the critical path but cost durability: `synchronous=OFF` on the cluster disk gave p99 171 ms, and `synchronous=OFF` with sendfirst and applyfirst on disk gave 155 ms.

### Answers

1. **Is the cause sync latency, the design, or the harness?** Mostly sync latency, through SQLite's checkpoints and writeback on the shared virtual disk.
   - Moving SQLite's files to memory took the cluster's p99 from 201 to 68 ms.
   - Part of the cause is the harness: its raft loop is ordered fsync, then send, then apply. Changing that took 68 ms to 42 ms.
   - The design contributes write amplification of 34 to 53 KB per decision at the batch sizes seen. This makes each checkpoint larger.
   - The design is also where the checkpoint runs: inside the apply loop's `COMMIT`. The tail comes from that placement, not from SQLite's per-decision work. `exec` plus `COMMIT` outside checkpoints is a few ms.
2. **What p99 does the evidence support on three machines with 0.1 to 0.3 ms syncs?** Not measured. The estimate is 20 to 50 ms, and it is bounded on both sides.
   - Raft-commit p99 was 7.4 ms with a memory-speed raft log (one member, OrbStack). It was 37 ms with three members fsyncing at about 4 ms on one shared disk.
   - With SQLite in memory, the apply side adds p99 about 10 ms (`COMMIT` 9.8 ms).
   - The unknown is the checkpoint on NVMe. A 16 MiB WAL is copied as a few thousand random 4 KB writes and then fsynced; on NVMe that plausibly takes 5 to 30 ms. Checkpoints come every few dozen transactions on the cluster, so their length is the p99.
   - With the committed configuration, p99 under 50 ms is plausible on that hardware but not demonstrated.
3. **What is the cheapest change that brings p99 under 50 ms, and what does it cost in durability?**
   - First, etcd's ordering in the raft loop. The leader sends before its own fsync, and committed entries go to apply before the next save. This costs no durability: raft's rules allow it, and etcd does it.
   - Second, keep checkpoints out of the apply loop's `COMMIT`. Set `wal_autocheckpoint=0`, and run checkpoints in a separate goroutine at a rate that keeps the WAL bounded. This also costs no durability, because the raft log is the durable record.
   - This bed only proved the combination with SQLite's files in memory (42 ms). In production, the equivalent is SQLite on storage that is fast or separate from the raft log's disk.
   - The background checkpointer alone was not demonstrated. On the laptop VM, where one disk serves both, it competed with the apply loop and made p99 worse.
   - `synchronous=OFF` is cheaper to write. On the laptop VM it reached 21 ms with one member, but on the cluster it gave 171 ms. Its cost: a power loss during a checkpoint can corrupt the database file, after which the member must be rebuilt from a snapshot or from a peer. ADR 0009 does not allow it.
4. **ADR 0009 probation.** Proposed sentence: "B1's latency is not yet decidable: on the shared virtual disk the p99 at 2,000 decisions a second (201 to 474 ms) came from SQLite checkpoints and writeback contending with the raft log on one disk, and fell to 42 ms with SQLite's files off that disk and etcd's send-before-fsync ordering; the deciding measurement is B1 on three machines with their own NVMe drives, 30 minutes at 2,000 decisions a second, with checkpoints kept out of the apply loop, reporting per-part p99 with the `verify` trace." The ADR's current probation paragraph already says "not yet decidable" and names the same deciding run. This adds the cause and the two required harness changes.

### How to rerun

The files are in `experiments/store-spike/verify/`. To build the instrumented member, run `cd storespike && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build`. The flags this copy adds to the committed member are listed below.

| Flag or env var | Effect |
|---|---|
| `--trace FILE` | Writes the leader's per-entry CSV. |
| `--fsyncsim D` | The raft log sleeps for D instead of fsyncing. |
| `--sendfirst`, `--applyfirst` | Use etcd's ordering. |
| `--ckpt app\|bgonly\|smart` | Selects a checkpoint mode. |
| `STORE_RESULTS` | Sets the results directory. |

- On the cluster:
  - Copy the binary to `/data/v/bin/storespike` in each pod.
  - Make the seed without filler tables in each pod, at `/data/v/seed/5knf.db`. Start from `VACUUM INTO` of the 5k seed, then `DROP TABLE k_filler_r1, h_filler_r1_p0000` and `VACUUM`.
  - `scripts/hold.sh "c3-shm 3 shm" "c3-disk 3 disk" "c3-shm-sa 3 shm --sendfirst --applyfirst"` takes the lock, which it only does in minutes 00 to 24. It runs each case through `scripts/runc.sh` (`DBLOC=shm` puts SQLite in the pod's `/shm`; the raft log always stays on `/data`), then releases the lock.
  - Analyse a run with `python3 scripts/decompose.py results/c-c3-shm-m<leader>-trace.csv`, where the leader's file is the non-empty one.
- On a Linux VM: `ORB_VM=<machine> scripts/batch.sh NAME 1 "s1-disk disk" "s1-shm shm" "s1-rshm-app rshm --ckpt app"`. This calls `runv.sh` inside the VM; `rshm` means the raft log is in memory.
- For checkpoint attribution, run `scripts/stallckpt.py`.
- For write amplification, run `python3 scripts/walamp.py SEED.db WORKDIR`.
- For sync latency, run `syncbench`.
- The decomposition output of every run cited in this section, the write-amplification counts, and the summaries of the B3 and B8 reruns are in `verify/results/`. Trace CSVs are not kept, because of their size: each run is about 50 MB.

### Reruns of B3 and B8

These reruns ran in the 07:00 store slice, with the lock held, three members, and the author's 5k seed. The binary was built from the committed code (`git archive HEAD`), without the investigation's instrumentation. Each case ran once. The script is `verify/scripts/runb.sh`, run through `hold2.sh`.

- B3 used decisions on `scale` at 500 a second and 5,000 subscribers.
- B8 ran at 2,000 decisions a second with the generator on member 1, and SIGKILLed the leader 60 s after start.

| Case | Measure | Author | Rerun | Held? |
|---|---|---|---|---|
| B3, `mig_chunk` behind one switch | Migration total (build to switch applied on the leader) | 8.1 s | 8.45 s | yes |
| | Decision p99 / max during migration (leader) | 534 / 801 ms | 691 / 799 ms | yes, still under 1 s |
| | Decisions applied in the migration window | 98.9% | 97.0% | yes |
| | Apply per chunk | 15 ms | about 17 ms (max 41) | yes |
| | Elections; digests on three members; subscriber events | none; equal; 150,000, none dropped | none; equal; 150,000, none dropped | yes |
| B3, `mig_one` (one entry) | Migration total | 7.6 s | 9.2 s | yes, slower |
| | Decision p99 during migration (leader) | 6,862 ms | 8,214 ms | yes, slower |
| | Decisions applied in the migration window | 26.8% | 24.6% | yes |
| | Apply time of the 143 MB entry on each member | 2.7 to 2.8 s | 2.8 to 3.1 s | yes |
| | Elections; digests | none; equal | none (two messages over 1 MiB, as before); equal | yes |
| B8, leader kill at 2,000/s | Longest gap in applied entries (`max_apply_stall_ms`) | 1.62 s | 1.76 s | yes |
| | Requests issued / applied once / duplicated / lost | 239,998 / 239,998 / 0 / 0 | 239,998 / 239,998 / 0 / 0 | yes |
| | Re-proposals | 3,304 | 3,706 | yes |
| | Decision p99 / max over the run | 2.41 / 2.80 s | 2.45 / 2.83 s | yes |
| | Subscriber events on member 1; digests on survivors | 239,998, none dropped; equal | 239,998, none dropped; equal | yes |

All the author's B3 and B8 conclusions held.

- The chunked migration keeps decisions under a second.
- The one-entry migration freezes every member's apply loop for about 3 s and pushes p99 to 7 to 8 s.
- The leader kill loses and duplicates nothing.

One difference is worth noting. In the 30 s after the chunked migration, the leader's p99 was 748 ms, against 142 ms for the author. That window includes the resubscribe storm and the checkpoints of the 143 MB just written. It is the same checkpoint effect as in B1.

The first two B8 attempts did not kill the leader because of bugs in the rerun script, now fixed in `runb.sh`. The first could not reach the status endpoint. The second killed the leader only after the run had ended. Both are kept, as complete runs without a kill, under `experiments/.verify/store/results/b8-first` and `b8-second`, which is not in the repository. Their outputs were not used in the table.

## The cheap case: one member on one consumer NVMe drive

The question: the first build runs one store member on one machine with a consumer NVMe drive, and admits one proposal at a time. With SQLite's files on the disk and every sync durable, what are the commit latency and the sustainable rate, and is that enough for a homelab? No earlier run answers it. The 42 ms above had SQLite's files in memory, and every run with SQLite on a disk used a shared virtual disk. This section is by a third investigator. The sections above are unchanged.

### The machine and the harness

- **The machine is a laptop, not a Linux server.** Apple M2 (8 cores), 24 GB, the internal NVMe drive, APFS, macOS. All runs were native darwin/arm64 builds. It was the only consumer NVMe machine available. Linux's `fdatasync` and macOS's sync calls differ (below), and other consumer drives flush their caches faster or slower than this one.
- **Load.** The laptop ran other light work throughout. The load average was 2.1 to 4.9 at the start and end of each run (logged in each `results/*.txt`), on 8 cores. The runs held 0.5 to 1 core.
- **The harness** is the investigator's instrumented copy (`verify/storespike`), from `git archive HEAD`. It builds on macOS unchanged and was used with its trace and `decompose.py`. Three changes, in `verify/cheap/harness.patch`:
  1. `SQLITE_FULLFSYNC=1` opens every connection with `PRAGMA fullfsync` and `checkpoint_fullfsync` on, and the writer logs the pragmas it got.
  2. **A generator bug, fixed.** The committed open-loop generator released entry k at (k+1)/rate but stamped its intended send time k/rate. So it charged every decision one interval that was not the store's. That is 0.5 ms at 2,000 a second and negligible above. At 10 a second it is 100 ms: the first 10-a-second run had p50 101 ms, of which 93 ms was the generator. Those first runs are kept as `results/*-oldgen*` and not used.
  3. None in the store's logic. All runs used etcd's ordering (`--sendfirst --applyfirst`), the cheapest fix the investigation found. With one member only `applyfirst` matters. It hands entries committed by the previous `Ready` to apply before this `Ready`'s sync. That costs no durability.
- **Setup of every run.** One member. The Raft log and SQLite's files were both on the laptop's disk, with a fresh copy of the seed for each run (a real copy, not an APFS clone). `synchronous=NORMAL`, modernc (SQLite 3.54.1), `GOMAXPROCS=4`. The rest is as in "The setup" above: 1 GiB page cache, upsert, one history row and one `requests` row per decision, batched apply. The homelab seed has 20,000 objects (18 MB) and the large seed 1,000,000 objects (907 MB). Each run lasted 3 minutes unless stated. Every run's data was deleted after it ended, and no run used more than 4 GB. A watchdog stopped a run if its files passed 4 GB, which happened once. Latency runs from intended send to applied on the member. "Applied" counts the whole run. The per-part figures come from the trace, which drops the first 5 s.

### Sync calls on this drive

Each sync call ran after 10,000 appends of 4 KB (`syncbench`, `results/syncbench-disk.txt`). The figures repeat the investigation's.

| Sync call | What it guarantees | p50 | p99 | max | Rate, one at a time |
|---|---|---|---|---|---|
| `fsync` | Data handed to the drive. It may sit in the drive's volatile cache, in any order. | 0.04 ms | 1.7 ms | 6.9 ms | 9,550/s |
| `F_BARRIERFSYNC` | `fsync`, plus a barrier: writes before it reach the media before writes after it. No cache flush. | 0.20 ms | 1.4 ms | 11.7 ms | 3,713/s |
| `F_FULLFSYNC` | The drive flushes its cache to the media. It survives power loss. | 4.07 ms | 5.3 ms | 33.9 ms | 242/s |
| `F_FULLFSYNC` on a RAM disk (run 5) | | 0.02 ms | 0.06 ms | 0.28 ms | 39,024/s |

Which call each layer uses:

- **The Raft log** (`File.Sync` in the harness) uses `F_FULLFSYNC`, which is what Go's `os.File.Sync` does on macOS. `RAFT_SYNC=barrier` or `fsync` switches it for run 3.
- **SQLite (modernc v1.64.0, darwin).** SQLite's unix layer calls `F_FULLFSYNC` only when the sync is flagged "full". That flag comes from `PRAGMA fullfsync` for commits and from `PRAGMA checkpoint_fullfsync` for checkpoints. Both are off by default, so by default every SQLite sync on macOS is a plain `fsync`.
  - With `synchronous=NORMAL` in WAL mode, a commit does not sync. Only a checkpoint syncs: the WAL, then the database file.
  - With `FULL`, every commit also syncs the WAL.
  - A plain `fsync` checkpoint on macOS is not durable. After a power loss the WAL can already have been reset while the copied pages are still lost in the drive's cache, and that corrupts the database file, not just its tail.
  - So every run below turned both pragmas on (the writer logged `fullfsync=1 checkpoint_fullfsync=1`), which makes SQLite's checkpoint as durable as Linux's `fsync`. One run with the macOS default is shown for comparison.
  - On Linux, `fsync` and `fdatasync` flush the drive's cache, so they correspond to `F_FULLFSYNC`.
- **This drive's full flush is slow.** At 4 ms it is above the 0.4 to 3 ms that ADR 0009 gives for consumer NVMe. A Linux machine with another consumer drive may do better.

### Results

All runs used the Raft log on `F_FULLFSYNC` and SQLite on the disk with full-flush checkpoints unless the row says otherwise. Every decision offered was applied in every completed run. "In COMMIT" is the committed checkpoint mode: an autocheckpoint at 4,096 pages (16 MiB) runs inside the apply loop's `COMMIT`, with a background `PASSIVE` pass every second.

| Run | Seed | Checkpoint | Offered/s | Applied/s | p50 ms | p99 ms | max ms | Raft-commit p99 ms | Load avg, start / end |
|---|---|---|---|---|---|---|---|---|---|
| 1 `r1-10` | 20k | in COMMIT | 10 | 10.0 | 7.6 | **12.4** | 46.4 | 8.1 | 2.2 / 2.3 |
| 1 `r1-300` | 20k | in COMMIT | 300 | 300.0 | 8.3 | **44.9** | 77.0 | 15.0 | 2.3 / 3.2 |
| 1 `r1-300-auto` | 20k | SQLite default: 1,000 pages (4 MiB) in COMMIT, no background pass | 300 | 300.0 | 9.2 | 64.2 | 176.7 | 21.8 | 3.7 / 2.6 |
| 2 `r2-in` | 20k | in COMMIT (as the spike ran) | 2,000 | 2,000 | 10.2 | **91.7** | 210.1 | 21.9 | 3.2 / 3.1 |
| 2 `r2-app` | 20k | outside COMMIT, on the apply goroutine after it (`app`) | 2,000 | 2,000 | 9.8 | 89.9 | 211.9 | 22.2 | 3.0 / 3.7 |
| 2 `r2-out` | 20k | outside the apply loop: background `PASSIVE` only (`bgonly`) | 2,000 | about 2,000 until stopped | 70.0 | **215.9** | 292.0 | 15.7 | 3.5 / 2.7 |
| 2 `r2-auto` | 20k | SQLite default, 4 MiB in COMMIT | 2,000 | 2,000 | 12.9 | 64.2 | 200.4 | 25.5 | 2.1 / 4.0 |
| 2 `r2-smart` | 20k | the investigation's `smart` | 2,000 | 2,000 | 10.4 | 91.7 (58.5 after the first 5 s) | 219.4 | 30.2 | 4.0 / 2.7 |
| 2 `r2-in-plainfsync` | 20k | in COMMIT, SQLite on its macOS default plain `fsync` (not durable) | 2,000 | 2,000 | 9.8 | 72.3 | 194.6 | 20.5 | 2.6 / 3.5 |
| 3 `r3-full` | 20k | in COMMIT; one in flight, Raft log on `F_FULLFSYNC` | closed loop | **193** | 5.1 | 9.2 | 40.7 | 7.6 | 2.8 / 2.3 |
| 3 `r3-barrier` | 20k | the same, Raft log on `F_BARRIERFSYNC` | closed loop | **2,472** | 0.3 | 1.6 | 77.7 | 0.9 | 2.3 / 2.1 |
| 3 `r3-fsync` (60 s) | 20k | the same, Raft log on plain `fsync` (not durable) | closed loop | 3,895 | 0.2 | 1.4 | 38.4 | | 2.2 / 2.1 |
| 4 `r4-homelab-app` | 20k | `app` | 300 | 300.0 | 8.2 | 59.3 | 89.9 | 14.5 | 3.6 / 2.2 |
| 4 `r4-1m-app` (10 min) | 1M | `app` | 300 | 300.0 | 9.8 | **116.3** | 261.1 | 20.1 | 2.2 / 3.1 |
| 4 `r4-1m-in` | 1M | in COMMIT | 300 | 300.1 | 8.7 | 109.6 | 208.5 | 19.9 | 3.7 / 4.9 |
| 4 `r4-1m-auto` | 1M | SQLite default, 4 MiB in COMMIT | 300 | 300.0 | 10.4 | 105.3 | 161.3 | 24.3 | 2.6 / 3.5 |
| 5 `r5-ram-in` | 20k | in COMMIT; Raft log and SQLite on a 3 GB RAM disk | 2,000 | 2,000 | 1.4 | **12.7** | 44.6 | 2.4 | 3.1 / 3.7 |

Notes on the runs:

- **`r2-out` did not bound the WAL.** With autocheckpoint off and only a background `PASSIVE` pass every second, the WAL grew about 21 MB/s, to 3.6 GB in 170 s. The watchdog then stopped the run. Its figures come from the trace of the 322,262 decisions before that. This is the spike's original finding again: a background pass never sees the writer idle, so the WAL never restarts. Checkpoints outside the apply loop need a way to restart the WAL, and that way has not been built.
- **`r2-smart`.** Its whole-run p99 includes a stall in the first seconds. After the first 5 s it was 58.5 ms.
- **Repeat runs.** Each configuration ran once. The 300-a-second homelab run in COMMIT ran twice: 44.9 ms here, and 50.6 ms in the run with the generator bug, about 47 ms with the generator's 3.3 ms taken off. At 2,000 a second, `r2-in` and `r2-app` came within 2 ms of each other. Differences of 10 ms between single runs should not be read as real.

### Where the time went

Below is the p99 of each part, in ms, from the trace. The parts are those of the investigation's table above. `topush` was 0 in every run because of etcd's ordering, and `repl` was 0.1 ms or less.

| Part | `r1-10` | `r1-300` | `r2-in` | `r2-auto` | `r2-app` | `r4-1m-in` | `r4-1m-app` | `r3-full` | `r5-ram-in` |
|---|---|---|---|---|---|---|---|---|---|
| Generator lag (`gen`) | 1.5 | 2.4 | 2.5 | 1.7 | 2.4 | 2.1 | 4.1 | 0.1 | 1.7 |
| Waiting for the raft `Ready` (`toraft`) | 0.1 | 7.1 | 8.9 | 9.6 | 9.0 | 9.2 | 7.9 | 0.1 | 0.5 |
| Raft log append and `F_FULLFSYNC` (`fsync`) | 6.9 | 8.6 | 12.4 | 14.2 | 12.5 | 12.0 | 11.2 | 7.4 | 0.7 |
| Waiting in the apply queue (`applyq`) | 0.3 | 21.2 | 52.1 | 33.0 | 54.2 | 77.6 | 88.9 | 0.2 | 7.5 |
| SQLite execute (`exec`) | 1.0 | 1.9 | 13.1 | 6.9 | 12.7 | 1.8 | 1.8 | 0.7 | 1.4 |
| SQLite `COMMIT`, with any autocheckpoint (`commit`) | 5.0 | 10.5 | 41.2 | 34.4 | 14.9 | 13.3 | 10.9 | 1.5 | 1.9 |
| Checkpoint after `COMMIT` (`ckpt`, `app` mode only) | | | | | 45.3 | | 0.0 (p99; it runs in 0.4% of transactions) | | |
| **Applied p99** | **12.2** | **44.8** | **87.6** | **63.4** | **89.0** | **103.9** | **115.8** | **9.1** | **12.5** |
| Raft-commit p99 | 8.1 | 15.0 | 21.9 | 25.5 | 22.2 | 19.9 | 20.1 | 7.6 | 2.4 |

What the parts show:

- **The Raft path meets the line everywhere.** Raft-commit p99 was 8 to 30 ms in every run on the disk, at every rate, on both seeds. A single member with `F_FULLFSYNC` at 4 ms is not the problem.
- **The tail is SQLite's checkpoint and the queue behind it.**
  - In the slowest 1% of decisions, the apply queue plus `COMMIT` (or the explicit checkpoint) was 77% of the time in `r1-300`, 73% in `r2-in`, 80% in `r4-1m-app` and 89% in `r4-1m-in`.
  - A `COMMIT` without a checkpoint had p99 1.5 to 2.3 ms at 300 a second, and 10 ms at 2,000.
  - Timed on their own (`app` mode), 16 MiB checkpoints with full flushes took:

    | Seed and rate | Checkpoints | p50 | p99 | max |
    |---|---|---|---|---|
    | 20k, 300/s | 149 in 180 s | 49 ms | 63 ms | 67 ms |
    | 20k, 2,000/s | 487 | 54 ms | 84 ms | 141 ms |
    | 1M, 300/s, 10 minutes | 509 | 103 ms | 125 ms | 217 ms |

- **Checkpoint length grows with database size, not with time.**
  - On the 1,000,000-object seed each checkpoint took about twice as long as on the 20,000-object seed, at the same rate and the same 16 MiB of WAL. The likely reason: the same number of decisions dirties more distinct pages spread across a larger file, and the checkpoint writes each distinct page once, at random.
  - Over the 10-minute run it did not grow. The median of each second's p99 was 112 to 119 ms in every minute, while the file grew from 924 to 1,075 MB.
  - Smaller checkpoints did not rescue the large seed: 4 MiB autocheckpoints gave 105 ms.
- **What the durable flush costs in the checkpoint.** The same 2,000-a-second run with SQLite's macOS default plain `fsync` had p99 72 ms, against 92 ms with full flushes. The flushes are about a fifth of the tail. Most of it is the checkpoint's own random writes and the decisions queued behind them.
- **The RAM disk floor.** With every file on a RAM disk at 2,000 a second, p99 was 12.7 ms. That is this machine's no-disk floor, against 13.5 ms in the investigation's OrbStack VM. The harness and SQLite's apply cost about the same on both.

### Answers

1. **Homelab rates, SQLite on the disk, one consumer NVMe machine: yes on a homelab-sized database, no on a large one.**
   - On the 20,000-object database, p99 was 12 ms at 10 decisions a second and 45 ms at 300 a second, with every sync a full flush. The second figure has little margin: about 47 ms in the repeat, and 59 to 64 ms with the other two checkpoint settings.
   - On the 1,000,000-object database, 300 a second gave p99 104 to 116 ms in all three checkpoint settings. That misses 50 ms but stays under the 200 ms no-go line.
   - A homelab's database is nearer the small seed. These are the first runs with SQLite on a real disk to meet 50 ms.
2. **At 2,000 a second: no.** p99 was 64 ms with SQLite's default 4 MiB checkpoints inside `COMMIT`, 88 to 92 ms with the spike's 16 MiB checkpoints, and worse when checkpoints were moved out of the apply loop:
   - `bgonly`: 216 ms, and its WAL grew without bound.
   - `smart`: 58 to 92 ms.
   - The Raft path's own p99 was 16 to 30 ms. On this drive the deciding variable is the cost of the checkpoint, not Raft and not where the checkpoint runs.
3. **One proposal at a time: 193 commits a second with the Raft log on `F_FULLFSYNC`, and 2,472 a second with `F_BARRIERFSYNC`.**
   - With `F_FULLFSYNC`, p99 was 9 ms. Each commit pays one full flush of about 4 ms plus about 1 ms of apply.
   - With `F_BARRIERFSYNC`, p99 was 1.6 ms.
   - 10 a second sustained uses 5% of the durable ceiling, so it is enough with a wide margin.
   - Bursts of 300 a second are over it. A one-second burst of 300 changesets and decisions takes about 1.6 s to admit when each must apply before the next is proposed. The backlog grows by about 107 a second for as long as the burst lasts.
   - For a homelab, an occasional 1.6 s burst is tolerable. It does not meet a 50 ms p99 during the burst. Batching meets that: at 300 a second batched, p99 was 45 ms. So would `F_BARRIERFSYNC`, at a cost in durability.
4. **The durability trade between the sync calls.**
   - **`F_FULLFSYNC`** is the only call here that survives a power cut. A decision that was acknowledged stays.
   - **`F_BARRIERFSYNC`** survives a process crash and a kernel panic, because the data has reached the drive. It orders writes but does not flush the cache, so a power cut can drop the last few milliseconds of acknowledged entries. Because of the barrier, the log comes back as a consistent prefix and is not torn.
     - With one member there is no other copy. Those decisions are gone, although their callers were told they had committed. ADR 0027's idempotent requests let a caller retry, but anything already acted on (a placement started, an observation recorded) disagrees with the store.
     - With three members on separate machines, a lost tail on one member is recovered from the others. Losing it everywhere needs a simultaneous power cut.
   - **Plain `fsync`** on macOS gives no order. A power cut can leave a torn log, and SQLite checkpoints synced this way can corrupt the database file.
   - On Linux, `fdatasync` is the flush. Linux has no standard call like the barrier.
   - A laptop's battery makes a power cut rare. A homelab mini PC without a UPS does not.
5. **What this changes in ADR 0009's probation paragraph.** Add after "No run with SQLite's files on a disk has met 50 ms." (and change that sentence to "No run with SQLite's files on a shared virtual disk has met 50 ms."):

   > "One member on one laptop with a consumer NVMe drive (Apple M2 under macOS, not a Linux server), with SQLite's files on the disk and every sync a full cache flush of about 4 ms, met 50 ms at homelab rates on a 20,000-object database (p99 12 ms at 10 decisions a second and 45 ms at 300) but not on the 1,000,000-object database (104 to 116 ms at 300 a second) or at 2,000 a second (64 to 92 ms), because SQLite's checkpoints stall the apply loop, and they took twice as long on the larger database, while the Raft path's p99 stayed at 8 to 30 ms; admitting one proposal at a time, it reached 193 durable commits a second, so 10 a second sustained fits with a wide margin and a burst of 300 takes about 1.6 s to admit."

   The B2 figures in the same paragraph ("101 to 168 unbatched durable commits a second ... that rate is its ceiling") stand for the shared virtual disk. On this drive the ceiling is 193, set by its 4 ms flush.

### What could not be verified

- **Linux on consumer NVMe.** No Linux machine with a consumer NVMe drive was available. A Linux `fdatasync` on another consumer drive may flush faster than this drive's 4 ms, which would raise the one-at-a-time ceiling and shorten checkpoints.
- **Durability under a power cut.** No power cut was tested. The durability statements for each sync call come from their documented semantics.
- **Length and repeats.** No run was longer than 10 minutes, so the 30-minute benchmark was not run. Each configuration ran once, apart from the 300-a-second homelab point.
- **Other ways to shorten checkpoints.** Fewer secondary indexes on the decision table, 1 KB pages, a WAL that restarts outside the apply loop, and checkpoints smaller than 4 MiB were not tried. The write-amplification counts above suggest the first two would cut a checkpoint's size by half or more.
- **Three members** were not run on this machine.

### How to rerun

From the repository root:

```
mkdir -p experiments/.verify/store-cheap && git archive HEAD experiments/store-spike | tar -x -C experiments/.verify/store-cheap --strip-components=2
cd experiments/.verify/store-cheap/verify && patch -p0 < ../../../store-spike/verify/cheap/harness.patch
(cd storespike && go build -o ../bin/storespike-darwin .) && (cd syncbench && go build -o ../bin/syncbench .)
export W=$PWD/../w BIN=$PWD/bin/storespike-darwin
cd ../../../store-spike/verify/cheap
./chain1.sh   # run 1 (10/s, 300/s) and run 2 (2,000/s: in COMMIT, app, bgonly)
./chain2.sh   # run 3 (one in flight: F_FULLFSYNC, F_BARRIERFSYNC, fsync) and the extra run-2 variants
./chain3.sh   # run 4 (300/s, homelab and 10 minutes on the 1M seed) and run 5 (RAM disk)
./chain4.sh   # 300/s with 4 MiB checkpoints, and the 1M seed in COMMIT
```

- `run.sh NAME SIZE ARGS...` runs one member and samples the load average and WAL size every 10 s. It stops the run at 4 GB. It writes `results/NAME.txt` (summary and `decompose.py` output), `NAME-m1-summary.json` and the per-second CSV, then deletes the run's data and trace.
- `RAFT_SYNC` chooses the Raft log's sync call, `SQLITE_FULLFSYNC=1` turns on SQLite's full flushes, and `LOC=ram RAMDISK=...` puts both on a RAM disk.
- The sync figures come from `bin/syncbench DIR 10000 fsync|barrier|fullfsync`.
