# Store spike: SQLite under raft, measured

Spike run on the night of 2026-12-07 to 2026-12-08. Tests [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md) with [0002](../adr/0002-one-revision-per-kind.md), [0003](../adr/0003-declared-decisions-and-observed.md), [0012](../adr/0012-sql-over-a-logical-schema.md) and [0027](../adr/0027-admission-and-idempotent-requests.md), against the go/no-go benchmarks in [control-plane-store-ha.md](control-plane-store-ha.md). Code: `experiments/store-spike/`.

## Verdict

(Written last.)

| Benchmark | Threshold (scaled where marked) | Measured | Verdict |
|---|---|---|---|
| B1 | Go: 5,000/s for 30 min and p99 at most 50 ms at 2,000/s. No-go: under 2,000/s or p99 over 200 ms at 2,000/s. Scaled: 10 min, not 30 | 3 members: 5,000/s applied (99.5%, 60 s); 2,000/s for 10 min 100% applied, p99 474 ms (273 to 474 ms over four runs); 1 member p99 112 to 148 ms | **no-go** on latency (single node, one shared virtual disk); throughput passes |
| B2 | Go: 300 unbatched durable commits/s and 5,000/s grouped. No-go: under 100 unbatched | `FULL`: 101/s three members, 168/s one member; grouped 5,000/s (B1) | **between** (unbatched under the go line, at the no-go line with three members) |
| B3 | Go: applied everywhere in 10 s or less, no election, decision p99 during it at most 2 s. No-go: election or a stall over 10 s | chunks + switch: 8.1 s, no election, p99 534 ms. One entry: 7.6 s, p99 6.9 s. Command: 3.4 s, p99 4.1 s. Chunks with decisions on the same kind: 10.6 s, p99 1.3 s | **go** for chunks + switch; one entry and command miss the p99 line (not no-go: no election, stall under 10 s) |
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

The costs of A: every kind revision and every history partition is a table, so the schema grows with kinds times revisions times partitions, and each schema change costs warm readers about 0.14 s on their next query at this size. That cost also hits B, whose partition and view changes are schema changes too. Kind DDL runs inside the apply loop, in the same transaction as the data, which SQLite supports. Lists and maps as physical child tables multiply rows written and need their own history.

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
- **A schema change costs the next query on every warm reader connection.** The first query after a committed schema change took 137 ms (A) and 145 to 183 ms (B, BJ) at 5k size, 14 to 19 ms at homelab size, against 0.1 ms otherwise. It scales with the database, not the schema, and it hits both layouts. Every new kind, kind revision and (in A) every history partition is a schema change.
- In B a kind with indexed fields costs a scan of the whole `obj` table per index at creation, because `CREATE INDEX ... WHERE kind='volume'` still reads every row. In A it builds on an empty table.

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

(pending: `layoutbench shapes-scale`, run after the next lock hold)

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

### B4: readers against the WAL

### B8: leader kill

### Drivers

## What could not be verified

- **One node, one disk.** All three members are pods on one VM and write to one Hyper-V virtual disk. Fsync latency there is shared and worse than three machines with their own NVMe; network round trips are better. Every three-member number is a single-node number.
- **Other tracks on the node.** Timed runs held the shared benchmark lock, but other tracks' untimed work and memory use were outside our control; the node's OS page cache was under pressure all night.
- **Scaled durations.** B1 ran 10 minutes, not 30; B4's long reader ran 5 minutes, not 10; B6 used 50,000-row partitions over 20 minutes, not seven days.
- **B3 decisions on another kind.** In the main B3 runs decisions wrote the `scale` kind, assuming admission holds writes to a migrating kind (ADR 0027). One extra run let decisions keep writing the migrating kind (see B3).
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

**From the layout comparison:**
- **ADR 0012**, after "A translation layer sits between the logical schema and the physical one": add "Each kind revision is a physical table with typed columns, plus one history table per partition. The logical schema is a set of generated views over them, one per kind and one per kind revision for history. The translation layer resolves a kind's revision at the query's time from a `kind_revs` table, and generates partition-aware SQL: correlated as-of subqueries over a partition union are never generated. Lists and maps appear as child tables (`<kind>_<field>` with the parent's id, a position or key, and the parent's revision in history). A union appears as a tag column plus one column per variant field." The SQL surface open question in `design.md` can point to this.
- **ADR 0002**, in "History is never migrated": add "Old kind revisions keep their own tables; a migration creates the new revision's table and drops only the old current table, in the same transaction as the rewritten objects (150,000 objects: 3.0 s apply, 251 MiB WAL, readers unblocked, on one VM)."
- **ADR 0009**, in the consequence on SQLite's local-file behaviors: add "Every schema change (new kind, kind revision, history partition) costs each warm reader connection about 0.14 s at a 1 GB file on its next query, so kind and partition DDL is batched and kept off hot paths."
- **ADR 0012** (or wherever query isolation is decided, with the query-security spike): "Tables that tenants query are clustered by tenant (`WITHOUT ROWID`, primary key starting with the tenant), so one tenant's query time does not depend on other tenants' rows in that table. Decision tables are not clustered, because clustering costs about a third of their write rate." This applies only if timing side channels between tenants are in scope.


## How to rerun

Everything is in `experiments/store-spike/`. Scripts read the kube context, namespace and node from `experiments/local.env` (not committed).

1. `scripts/deploy.sh` creates the Service and StatefulSet (`k8s/store.yaml`, node substituted from the environment).
2. Build and copy: `cd storespike && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o storespike .`, then `kubectl cp storespike store-N:/data/bin/storespike` and `kubectl cp scripts/start-member.sh store-N:/data/bin/` for N = 0, 1, 2. The cgo variant is built in a pod: `CGO_ENABLED=1 go build -tags mattn -o /data/bin/storespike-cgo .`.
3. Seed in every pod (deterministic, 14 s for 5k): `/data/bin/storespike seed --seedsize 5k --out /data/seed/5k.db` and `--seedsize homelab --out /data/seed/homelab.db`.
4. **Key result:** `scripts/rerun.sh` takes the benchmark lock, runs three members at 2,000 decisions/s for 5 minutes on the 5k envelope and prints per-member p50/p99/max and digests.
5. Any run: `scripts/run.sh RUN MEMBERS SIZE member-flags...` (examples in `scripts/block-*.txt`); `RAFTBASE=/shm` puts the raft log on the pod's memory-backed `emptyDir`; `BIN=/data/bin/storespike-cgo` selects the cgo driver. Per-second CSVs and per-member summaries land in `results/`; `scripts/phases.py results/RUN-m*.csv` gives the window table, `scripts/summarize.py` the summaries.
6. Diagnosis of the p99 (for an independent check): the CSV columns `fsync_ms_p99` (raft-log fsync, per second), `apply_tx_ms_max`, `commit_ms_max`, `bg_ckpt_ms` (background checkpoint duration), and `dev_w_ios`, `dev_w_kb`, `dev_busy_ms`, `dev_wait_w_ms` (from `/proc/diskstats` for the device behind `/data`, so they include every pod's I/O on that disk) against `own_w_kb` (this process's writes). Each summary has `raftlog_fsync` (whole-run fsync distribution). CPU profiles: `curl localhost:8080/debug/pprof/profile` inside a pod during a run.

**Layouts** (from `experiments/store-spike/layoutbench/`, with `experiments/local.env` present): `./deploy.sh` creates the `store-layout` pod and volume and copies the binary in; `./seed.sh` seeds A, B and BJ at both sizes (untimed, about 2 minutes); `./run.sh B 5k` runs one full comparison case (writes, reads, DDL, the migration, as-of across it) under the benchmark lock and copies its output to `results/B-5k-rows.txt`; `./batch.sh "A 5k" "B 5k"` runs several cases in one lock hold. `go run . shapes -db /tmp/shapes` prints the unions, lists and maps example on any machine; `./run.sh A,AC,B,BC 50000 cluster x cluster-50k` reruns the tenant-clustering comparison (about 2 minutes, no seed needed). `lock.sh` only takes the lock in minutes 30 to 59 of the hour, for at most 10 minutes (`NEED_MIN`).


## Objects left in the namespace

All labeled `track=store`: Service `store` (headless), StatefulSet `store` (3 pods, `golang:1.26-bookworm` running `sleep infinity`, each with a 1 GiB memory-backed `emptyDir` at `/shm`), and PersistentVolumeClaims `data-store-0`, `data-store-1`, `data-store-2` (`local-path`, 12 GiB requested). The volumes hold seed files, the last run's database and logs. The ConfigMap `bench-lock` is not ours to leave; it is deleted after each hold.

- Pod `store-layout` and PersistentVolumeClaim `store-layout` (12 GiB, `local-path`), both labelled `track=store` (the layout comparison). The volume holds seeded databases in `/data/seed` and results in `/data/results`.


