# Red team B: final retest, after the second fix round

What was tested: the builder's second-round code, unchanged, run from
`harness3/` (a copy of the current code plus `zz_rtb.go`).

The default construction now has three parts:
- worker processes in cgroups;
- a read copy of the store refreshed every second (`VACUUM INTO`, opened
  immutable);
- admission by top-level tenant, with a fair queue (the waiting tenant with
  the fewest queries running gets the next free slot).

Environment and method:
- **Machine:** a Linux arm64 VM, 7 CPUs and 8 GB, as root, in my own cgroup
  tree.
- **Store files:** small stores on tmpfs, which is where the builder ran.
  The 170 MB and 1.7 GB stores are on the VM's disk.
- **Fixture:** the fixture plus my extra tenants, 47 MB in all, unless the
  text says otherwise. The extra tenants are root/v1..v32, root/u1..u8, the
  child tenants root/a/c1..c8 and the expired actors e1..e64.
- **Bob:** a second tenant running his ordinary query, which takes 4–10 ms
  alone.
- **Runs:** 4–8 s each. "Pool" is the long-lived worker model; "proc" is a
  process per query.

Scripts: `repro-b11`…`b15` (they use `lib3.sh`). They need Go and root on
Linux.

## Earlier findings, final state

### B5: kill lateness (bounded in pool, still soft in proc)

| Load | Pool: past deadline, max | Proc: past deadline, max | Bob |
|---|---|---|---|
| alice ×16 | 31 ms (p99 12) | | p99 17 ms |
| alice ×32, mode gv | 33 ms | | p99 12 ms |
| 8 real tenants ×4 | 39–49 ms (p99 31–37) | **92 ms** (p99 69) | pool p99 147–174 ms; proc p99 195 ms |

The pool figures match the builder's (37–49 ms). Proc mode is still late
under load: up to 92 ms, because process starts compete for the same 7 CPUs.

### B7: tenant readers hold the writer (fixed at the fixture's size, not beyond)

Fixture size, 17 MB, alice's 4 slots busy, read copy on:

| Journal | TRUNCATE | Inserts failed | Insert p99 / max |
|---|---|---|---|
| WAL | 15 of 15 | 0 | 0.65 / 1.05 ms |
| rollback, busy_timeout 0 | — | 14–19 of ~360, with or without tenants (these come from the copy's own reads) | 0.87 ms |
| rollback, busy_timeout 1 s | — | 0 | 35 / 89 ms |

The final WAL was 0.05 MB, against 12.7 MB before the fix. This does not hold
as the store grows: see B11.

### B8: one tenant's actors take every slot (fixed, but see B13)

8 actors of root/a ×4, then 48 actors ×4:
- bob p99 17 and 18 ms, 0 failures;
- the attackers' queue time is about 1.45 s, and 456 of their queries are
  refused with `over:queue`.

8 child tenants root/a/c1..c8 ×4 are charged to root/a and capped at 4 slots,
so splitting a tenant into children gains nothing.

### B9: pool workers killed by the kernel (fixed alone, a residue under load)

alice's 109 MB query:
- alone: `over:bytes` 86 of 86, 0 kernel kills.
- 4 tenants ×4: 2 kernel kills in 450 queries, against 27 with
  `QS_RECYCLE=0`. Both are explained under B15.

### B10: output escaping (supervisor memory fixed, its CPU not charged)

Supervisor peak RSS:
- 13 rows of 75 kB with `<`: 59–60 MB, from 4 tenants ×4;
- with `"`: 46 MB, ending `over:bytes`;
- before the fix: 203 MB.

The supervisor now spends **2.1–2.2 CPUs** decoding those rows. That CPU is
charged to no tenant, and it runs at the supervisor's cpu.weight of 10000.
Bob's p99 goes from 16 to 54–66 ms.

## New findings

### B11 (high): the read copy stops working between about 170 MB and 300 MB

The copy reads the live store, so while it runs it is itself the reader that
blocks the truncating checkpoint.

One `VACUUM INTO` (the builder's `refresh`) while a WAL writer inserts a 4 kB
row every 20 ms:

| Store | Copy time | TRUNCATE during the copy | Insert p99 / max | WAL max |
|---|---|---|---|---|
| 17 MB (disk) | 81 ms | 1 of 2 | 4.1 / 5 ms | 0.1 MB |
| 47 MB (tmpfs), light load | 96–120 ms | | | |
| 47 MB, 8–32 tenants at their cap | 200–290 ms (max 326 in proc) | | | |
| 187 MB (disk) | 666 ms | 1 of 6 | 31 / 32 ms | 0.5 MB |
| 187 MB (tmpfs) | 264 ms | 1 of 4 | 0.3 ms | 0.3 MB |
| 1.7 GB (disk) | **6.1–6.5 s** | **1 of 40** | 72–77 / 234 ms | 4.6 MB |

The periodic copy at 187 MB on disk, with alice's 4 slots busy (`storehold`):
- **1 s period:**
  - the copy takes p50 656 ms and max 816 ms, so it is on the live store
    65–80% of the time;
  - TRUNCATE succeeds 4 of 10;
  - insert p50 rises from 0.3 to 7.7 ms, p99 69 ms.
- **250 ms period:** this stands in for 1.7 GB at 1 s, a copy longer than its
  period.
  - The ticker drops ticks and the copies run back to back.
  - TRUNCATE succeeds 1 of 9.
  - The WAL grows to 5.3 MB in 8 s, which is B7's growth again, this time
    caused by the store itself.
  - Insert max 668 ms.

At 1.7 GB, with copies running back to back:
- **Staleness:** about 13 s (one copy plus the copy already in progress).
- **Writes:** about 260 MB/s of copy writes, continuously.
- **Disk:** three copies of the store at once (the live store, the old copy
  and the new one).

Tenants can slow the copy 2–4x through CPU contention (the 47 MB row). They
cannot make it larger through queries. They can make many more copies exist
(B12).

With a rollback journal, the refresh has no busy_timeout and no retry:
- it failed with SQLITE_BUSY 6 of 15 times against a writer at 17 MB;
- a failure leaves an empty `copy-N.db` behind, and the old copy keeps being
  served.

**Viability on this VM:** at a 1 s period the full copy is acceptable up to
about 100 MB. Between about 170 and 300 MB it uses most of the period. Beyond
that it brings B7 back. The builder already says it "does not scale as
built"; these numbers put the limit at about 0.2–0.3 GB.

Repro: `repro-b11-copy-scale.sh`.

### B12 (high): idle pool workers keep deleted copies on disk

A pool worker keeps the copy of its last query open until its next query, so
the supervisor's `os.Remove` frees nothing.

Results:
- 8 tenants querying 1.1 s apart, then idle: **7 deleted copies still open,
  282 MB, for a 40 MB store**.
- 32 tenants: 6 copies, 241 MB, held by 128 idle workers.

The disk held this way is bounded only by the number of idle workers times
the store size. At 1.7 GB, 8 pinned copies are about 14 GB. On tmpfs, which
is where the builder ran, that space is RAM. When the disk fills, the refresh
fails and staleness grows without limit. Proc mode pins nothing: 0 copies.

Repro: `repro-b12-pinned-copies.sh`.

### B13 (high): admission is charged to whichever tenant the actor's shortest grant names

`admissionKey` picks the actor's shortest grant, and alphabetical order breaks
ties. It does not use the tenant the actor belongs to.

The test: actor `mal` of root/m is given a read grant on root/b. Because
"root/b" sorts before "root/m", mal's queries are charged to **bob's**
tenant. With mal ×4 cross joins, bob's own queries:
- go from 605 to 48 completed in 5 s;
- p50 rises from 7 to 90 ms and p99 from 20 to 220 ms.

The same run with alice as the attacker leaves bob untouched. So any tenant
that shares data with you can use up your admission budget, and keep its own
budget for itself.

A second form: an actor with no valid grant gets its own key
(`actor:<name>`), so it has a separate budget of 4. 64 actors whose grant
expired, ×4 loops, every query refused:
- **260 worker processes**;
- supervisor RSS 299 MB, CPU 135% of one core;
- bob p99 58 ms against 17 ms;
- in proc mode, supervisor RSS 575 MB and bob p99 91 ms.

The cached `home` map, the slot map and the round-robin ring never forget a
key.

Repro: `repro-b13-admission-key.sh`.

### B14 (medium): short queries wait behind deadline-length ones

The queue is fair:
- a steady tenant is not starved (queue p99 41 ms against 12 bursting
  tenants);
- bursting tenants are served (p99 103–165 ms).

But an ordinary query waits for a deadline-length query to free a slot.
Tenants each at their cap with cross joins (pool), bob's ordinary query:

| Active tenants | Bob queue p50 / p99 | Bob total p50 / p99 | Kill late, max |
|---|---|---|---|
| 8 | 12 / 93 ms | 41 / 147 ms | 49 ms |
| 16 | 25 / 149 ms | 71 / 199 ms | 55 ms |
| 32 | 410 / 445 ms | 449 / 492 ms | 43 ms |

Bob gets about one slot in (N+1)/16 rounds of about 220 ms. At about 150
active tenants that reaches the 2 s queue limit, and bob is refused with
`over:queue`. There is no lane for short queries and no per-tenant query
rate.

The supervisor's own RSS grows with the number of tenants: 79, 117 and 165
MB. It holds a 1 MB read buffer per pool worker.

Repro: `repro-b14-short-behind-long.sh`.

### B15 (medium): answering before reaping, recycling and idle workers

- **Overlap.** The slot is handed back at SIGKILL, so a dying or recycled
  worker and its replacement can share the slot's 128 MB `memory.max`.
  - With alice's 109 MB query ×4, 56 of 669 samples showed two processes in
    one slot, at up to 109 MB.
  - With 4 tenants ×4, 150 such samples, at up to 127.6 MB, and 2 kernel
    kills. Each is reported to the tenant as `over budget: memory`.
  - It only ever affects the same tenant.
  - No pile-up: at most 2 processes per slot, 24 across 20 slots.
- **Recycling does not make a cheap CPU burn.** The cheapest query that leaves
  more than 16 MB of anonymous memory costs about 45 ms itself, against about
  6 ms of worker CPU for the respawn, which is charged to the tenant's own
  cgroup. Queries of 300–550 rows stayed at 13–16 MB and were not recycled.
- **The supervisor's own CPU is the cheap target.** A `SELECT 1` flood from 4
  tenants ×4 gives:

  | Mode | Queries | Supervisor CPU | Bob p99 |
  |---|---|---|---|
  | pool | 32,122 in 4 s | 93% of a core | 35 ms |
  | proc | 2,809 | 50% of a core, plus 6.2 ms of worker CPU per spawn | 65 ms |

  None of the supervisor's CPU is charged to a tenant, and there is no
  per-tenant rate limit.
- **Idle workers are never retired.**
  - Each tenant that has ever queried keeps 4 worker processes: 3.4 MB each,
    plus a cgroup and a copy pinned (B12).
  - 32 tenants left 128 processes using 429 MB.

Repro: `repro-b15-overlap-and-idle.sh` and `repro-b12`.

## Verdict

Worker processes, the read copy and per-tenant admission together make the
per-query budget hold. Time, memory and output are bounded on Linux, and at
the fixture's size another tenant's writes and queries are protected.

The tenant budget does not yet hold. The real build must get these right:

1. **Charge each query to the tenant the actor belongs to**, taken from its
   authenticated identity. Never derive it from a grant, and never fall back
   to a per-actor key (B13).
2. **Keep readers off the writer's file without copying the whole store**,
   using an incremental replica or a snapshot handoff. Bound the disk that old
   snapshots hold: idle workers must drop their copy or be retired (B11, B12).
3. **Retire idle workers.** Count supervisor CPU and memory per tenant, and
   rate-limit queries per tenant (B12, B15).
4. **Keep the kill independent of CPU load.** Pool workers or a protected
   supervisor; proc mode reached 92 ms past the deadline (B5).
5. **Separate short queries from deadline-length ones.** Otherwise "fair"
   still means waiting about 220 ms × N/16 (B14).
