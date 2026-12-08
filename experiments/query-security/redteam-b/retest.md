# Red team B: retest after the fix round

Target: the fix round's default path. Each tenant query runs in a worker process with
cgroup limits:

- memory.max 128 MB, swap 0 and pids.max 64 per slot;
- 2 CPUs per actor;
- a kill at deadline + 30 ms;
- admission caps of 4 per actor and 16 globally, with a 2 s queue.

Two old paths were also tested: `--exec inproc` and `QS_LEGACY=1`.

All memory and kill numbers come from a Linux arm64 VM with 7 CPUs and 8 GB. Everything ran
as root, in my own cgroup tree and a temp directory, never the builder's. I did not reuse the
builder's table; every number below is my own measurement.

How things were measured:

- Wall time and outcomes come from the harness (`harness2/`), which is the builder's
  fix-round code unchanged plus `zz_rtb.go`. Its `multi` command drives the real `supervisor`
  from goroutines.
- "Worker peak" is the slot cgroup's `memory.peak`. "Tenant dir" is the actor directory's
  `memory.peak`.
- "Supervisor RSS" is the harness process's own peak RSS from getrusage. The supervisor runs
  inside that process and outside every cgroup.
- Bob's query is the second tenant's ordinary query:
  `SELECT name, node FROM instance ORDER BY node, name LIMIT 20`, which takes 5–8 ms alone.

The scripts are `repro-b3`–`b8` and `b10` in this folder. Each builds into a temp directory
and needs root on Linux for the cgroup part.

## Original findings

| | Before (in process) | After (workers, default) | Verdict |
|---|---|---|---|
| B1 uninterruptible instr/replace/trim | up to 7.5 s past deadline | instr, replace, trim, printf, char, hex, zeroblob are gone, and every variant is "query rejected" in 7–17 ms. With `QS_LEGACY=1`: killed at 231–237 ms (32–35 ms past the deadline), wall 236–246 ms, worker 3–6 MB; with a 100 MB worker also 32–35 ms. | **Bounded** |
| B2 reader blocks writer and checkpoint | 7 s | Builder's `ckpt` against my copy: first write gets through 306–309 ms after the query starts (rollback journal and WAL). A killed worker always releases its lock and snapshot. 0 lingering processes. | **Bounded per query, not per tenant** (see B7) |
| B3 32 concurrent scans, bob out of memory | bob OOM 50–77% | alice ×32 `count(*)`: alice queues (p50 313 ms). Bob 0 failures, p50 8.8 ms, p99 24 ms (proc); p50 7.8, p99 27 (pool). Worker ≤15 MB, supervisor 12–28 MB. | **Bounded** |
| B4 heap hold, bob out of memory | bob OOM 10–18% | printf is gone. The same hold built with group_concat (~46 MB of SQLite heap, worker 109 MB) ends in "over budget: bytes" (proc) or a kernel kill (pool, B9). Bob's group_concat: 0 failures, p50 9–15 ms, p99 ≤39 ms. | **Bounded** for bob; see B9 |
| B5 aborts late under load | up to 118 ms | Alone: 31–35 ms past. alice ×16 / ×32 gv: p99 52–59 ms, max 57–68 ms. 4 actors ×4: max 49 ms; 8 actors ×4: max 94 ms; 48 actors: 86 ms. | **Bounded, with a soft edge**: the 30 ms margin becomes up to ~95 ms when the CPUs are oversubscribed |
| B6 watchdog race (spurious "interrupted") | 1 spurious failure | In process, one connection, 10 ms deadline, queries sized to end at the deadline: 1,848 + 1,592 victim runs, 0 "interrupted". With 200 ms: 0 of 300. One victim `over:time` under load came from its own deadline. | **Fixed** |

## New findings

### B7: one slot held back to back stalls the store's writers (High for the store)

One tenant can loop a query that ends at the deadline (cross join, 204 ms, "over budget:
time"), so one of its 4 slots always holds a read transaction. Each query releases its lock,
but the next one takes it again within a few ms. A writer in another process sees this:

- **Rollback journal** (the fixture's mode), with alice using 1 or 4 slots:
  - with busy_timeout 0, 271 of 276 inserts fail SQLITE_BUSY;
  - with busy_timeout 1 s, every insert succeeds but waits p50 196 ms and p99 229–246 ms.
    The writer runs 7x fewer writes (29 against 263 in 6 s).
  - With no tenant reading: 265 of 265 succeed, at p50 0.5 ms.
- **WAL**:
  - writes go through and PASSIVE checkpoints back-fill most frames;
  - `wal_checkpoint(TRUNCATE)` succeeds 1 of 19 times (against 18 of 18 with no reader);
  - the WAL grows: 4.8 MB in 10 s with 1 slot, 12.7 MB with 4 slots (at a 200 kB/s write
    load), against 49 kB with no reader.
  - It grows as long as the tenant keeps looping. Nothing in the budget limits a tenant's
    query rate or the share of time it holds a snapshot.

Repro: `repro-b7-slot-holds-store.sh`.

### B8: admission is per actor, so one tenant with many actors takes everything (High)

`tenantSlots(rq.Actor)` is keyed by actor. Actors a2…a8 and x1…x64 all read root/a, which
models one tenant's service accounts. The global queue is FIFO: fair per request, not per
tenant.

Pool, cross-join attack. Bob's own query takes 5–6 ms alone.

| Attacker actors ×4 | Bob queue p50/p99 | Bob total p50/p99 | Bob failures |
|---|---|---|---|
| 4 (all 16 slots) | 0 / 0 | 28 / 143 ms | 0 |
| 8 ("8 tenants at cap"; bob is the ninth) | 223 / 290 ms | 248 / 308 ms (~48x) | 0 |
| 16 | (not split) | 681 ms p50 | not recorded |
| 48 | about 2 s | about 2 s | 1 of 3 "over budget: queue", only 3 queries completed in 6 s |

With 8 real tenants at their cap (the CPU-fairness question), a ninth tenant's ordinary query
waits about 250 ms. Most of that is queueing: after admission it takes p50 22 ms and p99
54 ms. The supervisor is not CPU-protected, and the actor directories' 2-CPU limits add up to
more than the 7 CPUs. Kill lateness grows to 94 ms.

Repro: `repro-b8-actor-fanout.sh`.

### B9: pool workers are killed by the kernel every second run (Medium)

The query `WITH b AS MATERIALIZED (SELECT group_concat('<<<<<<<<<<','') s FROM (SELECT 1 FROM
instance LIMIT 7500)), c AS MATERIALIZED (SELECT i.name||b.s k FROM b, instance i LIMIT 600)
SELECT k FROM c` peaks the worker at 109 MB in proc mode and ends cleanly with "over budget:
bytes".

In pool mode, alice ×1 for 4 s gives:

- 49 "bytes" and 46 kernel OOM kills ("over budget: memory");
- slot memory.peak 128 MB, actor directory 248 MB (446 MB with 4 slots).

The long-lived worker's Go heap and freed SQLite pages are still charged when the next run
starts, so the 48 MB SQLite heap limit does not keep the worker under 128 MB. On each kill,
the tenant sees "over budget: memory". The supervisor respawns the worker, and other tenants
are not affected: bob p50 9–11 ms. What the kill costs: a respawn per query, and the
pool-mode memory budget is decided by the kernel, not by SQLite.

Repro: `repro-b4-heap-hold.sh` (pool part).

### B10: JSON escaping amplifies output in the supervisor (Medium)

Six-fold escaping turns `<` into `<`. The 1 MB byte cap is applied to rows before
encoding. In the slowest case, 13 rows of 75 kB `<` cost:

- the worker 28 MB;
- the supervisor about 12 MB per query in flight.

With 4 actors ×4 in pool mode:

- the supervisor, which is outside every cgroup, reaches 203 MB RSS, against 71 MB for the
  same query with `x`;
- 128 of 277 attack queries are killed for time, because the encoding runs past the deadline
  under contention;
- bob's p50 is 36 ms and p99 115 ms.

16 global slots × 6 MB of escaped JSON bound this at a few hundred MB. That is bounded, but it
is not charged to the tenant.

Repro: `repro-b10-escape.sh`.

## Probes that found nothing

- **Super-linear functions under the new list and the 100 kB LENGTH limit:**
  - LIKE with `%`/`_` patterns against 50 kB strings: 22–26 ms;
  - lower/upper/substr on 76 kB: 8 ms;
  - sort of 400 keys of 76 kB: 4 ms;
  - strftime with a built format: rejected.
  - `group_concat(DISTINCT …)` stops at "memory" with a 74 MB worker.
  - I found nothing that runs past the deadline without a VDBE step.
- **Ignoring or delaying the kill:** SIGKILL cannot be caught, and SQL has no way to fork.
  - Workers have 5 threads, 12 fds (the DB twice plus cgroup directories), and pids.peak 5–6
    of 64.
  - Pdeathsig is set, so no child is left behind.
  - A 100 MB worker is killed as fast as a 3 MB one (32–35 ms past).
  - Only CPU contention makes the kill later (B5, B8).
- **Temp space:** temp_store=MEMORY, and no files appeared under /tmp during the runs. Temp
  space counts against the cgroup, not the disk.
