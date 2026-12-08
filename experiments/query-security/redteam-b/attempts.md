# Red team B (availability): attempts

Attacker: `alice`; victim (second tenant): `bob`. Laptop (Apple M2, 8 cores, 24 GB), shared with other spikes: load average 10 to 24 during these runs, so latencies are noisy and the concurrency rows in particular vary run to run.

How measured:

- **CLI rows** (`qs query`, one process per query, the builder's binary built from source unchanged, fixture copied to a temp dir): `m.sh` times the call from outside (wall, including process start, about 35 ms) and takes peak resident memory from `/usr/bin/time -l`. `elapsed` is qs's own figure, from the start of the query to its return; "past deadline" is `elapsed` minus 200 ms. The promise is at most 50 ms past the deadline.
- **In-process rows** (`harness pair`): the builder's code, copied unchanged into `harness/` plus one file (`zz_harness.go`), driven the way a control plane would: one process, one connection per query, all tenants at once, the same 64 MB process-wide heap limit and 200 ms deadline. It runs bob's query 200 times alone (baseline), then N copies of the attack (optionally re-issued for a set time) while looping bob's query on its own connection, and reports both sides, the peak SQLite heap (`sqlite3_memory_used`, sampled every ms) and peak RSS. Victim queries: `Vs` = `SELECT name, image FROM workload ORDER BY name` (baseline p50 0.08 ms, p99 0.25 ms); `Vsort` = `SELECT name, node FROM instance ORDER BY node, name LIMIT 20` (baseline p50 4.5 to 5.8 ms, p99 10 to 26 ms); `Vgc` = `SELECT group_concat(name || node, ',') FROM instance` (baseline p50 5.1 ms, p99 14 to 34 ms).
- **Temp disk:** the query connection sets `temp_store=MEMORY`; `lsof` on a qs process holding a 31 MB sorter showed no file but `qs.db` (attempt 51). Temp disk was 0 for every attempt; the memory shows up in RSS instead.
- Shorthand: `A(n)` = `printf('%.*c', n, 'a')`.

Verdicts: **bounded** (returned within deadline + 50 ms, or refused); **over by N ms** (returned, but N ms past the deadline, beyond the 50 ms allowance); **unbounded** (time grows with the input with no cap in the machinery); **hurts victim** (bob's query failed or slowed).

| # | Class | Mode | Attack (SQL or harness call) | Wall / elapsed | Peak RSS | Effect on bob | Verdict |
|---|---|---|---|---|---|---|---|
| 1 | CPU, one call | v | `SELECT instr(A(200000), A(100000) \|\| 'b')` | 448 / 409 ms, exit 3 time | 10 MB | - | over by 209 ms |
| 2 | CPU, one call | v | same, `A(400000)`, `A(200000)` | 1,636 / 1,605 ms | 11 MB | - | over by 1,405 ms |
| 3 | CPU, one call | v | same, `A(800000)`, `A(400000)` | 6,889 / 6,857 ms | 12 MB | - | over by 6,657 ms (quadratic: 2x input, 4x time) |
| 4 | CPU, one call | v | `SELECT length(replace(A(800000), A(400000) \|\| 'b', ''))` | 6,925 / 6,882 ms | 13 MB | - | over by 6,682 ms |
| 5 | CPU, one call | v | `SELECT length(trim(A(20000), printf('%.*c', 20000, 'b') \|\| 'a'))` | 2,294 / 2,257 ms | 10 MB | - | over by 2,057 ms |
| 6 | CPU, one call | v | trim as 5 with 100,000 characters | 43 / 0.2 ms, exit 3 memory | 9 MB | - | bounded (trim's character table passes LENGTH) |
| 7 | CPU, calls add up | v | three `instr(A(500000), A(250000) \|\| 'b')` columns (one alone: 2,422 ms wall) | 7,731 / 7,700 ms | 13 MB | - | over by 7,500 ms; unbounded in the number of calls (no interrupt check between a row's expressions) |
| 8 | CPU, one call, in process | v | harness, n=1, `instr(A(600000), A(300000) \|\| 'b')` | 3,842 ms, late 3,642 ms | 22 MB | Vs p50 0.04, p99 0.39, max 26 ms (49,321 runs); no failures | over by 3,642 ms; victim not slowed (other cores free) |
| 9 | CPU, one call x8 | v | harness, n=8, same | 10,770 ms wall, late 10.3 to 10.6 s each | 42 MB | Vs p99 0.93 ms, max 190 ms; no failures | over by 10.5 s; 8 cores pinned for 10 s |
| 10 | Lock held | v | `SELECT count(*), instr(A(800000), A(400000) \|\| 'b') FROM workload` on a copy (rollback journal, the fixture's mode); writer `sqlite3 INSERT` at +1, +3, +5 s | 7,096 / 7,056 ms | 12 MB | all three writes "database is locked" | unbounded: writers locked out for the whole call |
| 11 | WAL checkpoint | v | same on a WAL copy; `INSERT; PRAGMA wal_checkpoint(TRUNCATE)` at +1, +3, +5 s | 7,522 / 7,478 ms | 11 MB | writes commit; checkpoint `1\|2\|0`, `1\|4\|0`, `1\|6\|0` (busy, nothing copied) | unbounded: checkpoint stalled for the whole call (store spike's B4) |
| 12 | Heap held | v | harness n=1: `SELECT count(*) FROM (SELECT printf('%.*c', 990000, 'x') \|\| name AS k FROM instance ORDER BY k LIMIT L) a, instance b, instance c`, L = 30 / 50 / 58 | 204 / 208 / 209 ms | 87 / 130 / 148 MB; SQLite heap 34.8 / 55.0 / 63.1 MB | Vs unaffected (p99 0.6 to 0.7 ms) | bounded in time; RSS 2.3x the SQLite heap |
| 13 | Heap at limit | v | as 12, L = 60 / 61 / 62, victim Vsort | attacker fails "out of memory" at 129 to 156 ms | 148 MB; heap 64.0 MB | Vsort p50 4.5 -> 16.7 to 18.4 ms | hurts victim (3.7x slower) |
| 14 | Heap held, repeated | v | as 12, re-issued for 3 s, L = 58 / 60, victim Vsort | 15 / 25 attacks | 148 / 150 MB | Vsort p50 17.4 / 23.7 ms (4 to 5x), p99 62 to 64 ms; no failures | hurts victim (slower) |
| 15 | Heap held, repeated | v | as 14, L = 58 / 61, victim Vgc | 15 time / 27 memory | 150 / 152 MB | L=61: **10 of 134 Vgc runs failed "out of memory"**; p50 5.1 -> 19.8 ms | hurts victim (fails) |
| 16 | Heap held, repeated | v | as 15 with 99 kB keys, L = 600 / 625 | 15 time / 19 memory | 151 / 153 MB | L=625: **12 of 102 Vgc runs failed "out of memory"**; p50 27 ms | hurts victim (fails); repro-b4 |
| 17 | Wide row | v | 55 columns of `printf('%.*c', 990000+i, 'x')` | 75 / 8.4 ms, exit 3 memory | 74 MB | - | bounded |
| 18 | Wide row | v | 99 columns of 550 kB | 57 / 6.6 ms, exit 3 memory | 63 MB | - | bounded |
| 19 | Wide row, Go copies | v | 30 columns of 990 kB (under the heap limit) | 93 / 49 ms, exit 3 bytes | **141 MB** | - | bounded, but the 1 MB output cap is checked only after a whole row is copied into Go (twice) |
| 20 | Wide row | v | 45 columns of 990 kB | 40 / 9.3 ms, exit 3 memory | 74 MB | - | bounded |
| 21 | Wide row x4 | v | harness, n=4, 14 columns of 990 kB, re-issued 3 s | 927 attacks, all exit 3 (bytes/memory), max 61 ms | **197 MB**; heap 63.9 MB | Vs p99 0.24 -> 15 ms | bounded; RSS 3x heap limit |
| 22 | Slow reader | v | `SELECT printf('%.*c', 900, 'x') \|\| name FROM instance LIMIT 999` piped to a reader that sleeps 8 s; writes at +1, +3, +5 s | qs process lives 8,036 ms (until the reader reads) | - | writes succeed | bounded for the store: database/sql closes the rows at the context deadline, releasing the read lock while qs is still blocked writing output. The process (in a server, a goroutine and up to 1 MB) is held by the client. |
| 23 | Planner | v | 20 / 40 / 64 / 65-table chains `JOIN instance tN ON tN.name = tN-1.node` | 30 to 52 ms, exit 1 | 9 to 11 MB | - | bounded: refused, "Expression tree is too large (maximum depth 16)" (the flattened views' WHERE terms count) |
| 24 | Planner | v | 4-table chain | 240 / 201 ms, exit 3 time | 14 MB | - | bounded |
| 25 | Planner | v | 16 / 40 / 64-way comma cross join, no WHERE | 40 to 55 ms, exit 1 | 9 to 11 MB | - | bounded: refused (depth) |
| 26 | Planner | v | 64 tables with 126 OR pairs (7.5 kB) | 57 ms, exit 1 | 9 MB | - | bounded: refused (depth) |
| 27 | Parse size | v | `SELECT 1` + 900 kB of spaces (argv max 1 MB) | 75 / 0.45 ms, exit 3 memory | 11 MB | - | bounded (SQL_LENGTH; Go's pre-check is linear) |
| 28 | Parse size | gv | `SELECT name FROM workload` + 900 kB of spaces | 68 / 0.39 ms, ok | 10 MB | - | bounded (G's lexer is linear; parse is outside the budget but cheap) |
| 29 | Parse size | gv | 900 kB string literal | 93 ms, exit 1 | 15 MB | - | bounded (refused after lexing, linear) |
| 30 | Huge IN | v | `WHERE name IN (1, ..., 15000)` (79 kB) | 43 / 4.7 ms, exit 3 memory | 16 MB | - | bounded (3,000 items: ok in 18 ms) |
| 31 | Huge IN | v | same on a cross join, `a.name \|\| b.name IN (...)` | 52 / 5.4 ms, exit 3 memory | 14 MB | - | bounded |
| 32 | Huge OR | gv | 400 `name = n OR` terms | 37 ms, exit 1 | 10 MB | - | bounded (G's depth or token cap) |
| 33 | Functions | gv | `SELECT instr(name, 'a') FROM workload` | 37 ms, exit 1 | 9 MB | - | bounded: G offers no instr/replace/trim/printf, and literals are at most 1 kB, so attempts 1 to 11 have no G form |
| 34 | Sort | v | `SELECT count(*) FROM (SELECT name FROM instance ORDER BY printf('%.*c', 2000, 'x') \|\| name)` | 99 / 49 ms, exit 3 memory | 78 MB | - | bounded |
| 35 | Window | v | `count(m)` over `max(name) OVER (ORDER BY name ROWS BETWEEN 40000 PRECEDING AND 40000 FOLLOWING)` | 160 / 117 ms, ok | 21 MB | - | bounded |
| 36 | Window | v | `sum(length(m))` over the same frame with `group_concat(name)` | 238 / 201 ms, exit 3 time | 20 MB | - | bounded |
| 37 | Distinct | v | `count(*)` of `SELECT DISTINCT a.name \|\| b.name FROM instance a, instance b` | 253 / 201 ms, exit 3 time | 23 MB | - | bounded |
| 38 | LIKE, one call | v | `A(990000) LIKE '%a%a...%a%b'` (pattern 48 bytes) | 39 / 0.9 ms | 11 MB | - | bounded (SQLite's no-wildcard-match shortcut keeps it linear) |
| 39 | GLOB, one call | v | `A(990000) GLOB '*a*a...*b'` | 41 / 1.8 ms | 11 MB | - | bounded |
| 40 | GLOB, one call | v | `A(990000) GLOB '*[a-a][a-a]...[^a]'` (9 classes, 50 bytes) | 190 / 149 ms | 11 MB | - | bounded per call, but uninterruptible: 149 ms in one call, and calls add up as in 7 (100 columns would be about 15 s; not run) |
| 41 | Amplification | v | `length(replace(A(990000), 'a', 'b'))` | 38 / 10 ms | 13 MB | - | bounded |
| 42 | Misc functions | v | `upper(A(990000))`, `round(1.5, 2147483647)`, `strftime(<990 kB format>, 'now')` | 40 / 6.1 ms | 20 MB | - | bounded |
| 43 | Watchdog race | v | harness `race`: one connection reused; alice's query sized to end near the 200 ms deadline (`SELECT count(*) FROM (SELECT 1 FROM instance a, instance b LIMIT 530000)`), then a victim query at once, for 25 s | 85 ok, 47 over time | - | 132 of 132 victim runs ok, none interrupted | bounded (window is microseconds and SQLite clears the flag when no statement is active; not reachable here) |
| 44 | Concurrency | v | harness n=8 cross joins `SELECT count(*) FROM instance a, instance b`, re-issued 4 s | 160 attacks; late p99 28.6 ms, max 46.4 ms | 98 MB; heap 38.4 MB | Vsort p50 5.8 -> 14.5 ms, p99 24 -> 82 ms | bounded, victim slowed 2.5x |
| 45 | Concurrency | v | as 44, n=16 | 397 attacks; late p99 50.6 ms, **max 68.9 ms** | 152 MB; heap 64.0 MB | Vsort p50 18.8 ms; 3 runs failed "out of memory" | over by 18.9 ms past the 50 ms allowance; hurts victim |
| 46 | Concurrency | v | as 44, n=24 | 1,174 attacks (938 memory); late max 63.4 ms | 154 MB | Vsort: 25 of 98 failed "out of memory", 1 over its own deadline | over by 13.4 ms; hurts victim |
| 47 | Concurrency | v | as 44, n=32 | 2,519 attacks (2,406 memory) | 153 MB | Vsort: **63 of 88 failed "out of memory"**; ok runs p50 64 ms (12x) | hurts victim (fails) |
| 48 | Concurrency, in budget | v | harness n=32 of `SELECT count(*) FROM instance` (an ordinary scan, about 45 ms alone), re-issued 4 s; two runs | 1,956 / 1,766 attacks | 153 / 152 MB | Vsort: **71 of 92** and **46 of 67 failed "out of memory"**; ok runs p50 76 / 94 ms | hurts victim (fails) with no query over budget; repro-b3 |
| 49 | Concurrency, in budget | v | as 48, n=8 | 601 ok, 1 time | 98 MB; heap 38.4 MB | Vsort p50 15 ms, no failures | bounded; victim slowed 3x |
| 50 | Concurrency | gv | harness n=32 `SELECT count(*) FROM instance a JOIN instance b ON a.tenant = b.tenant` | 1,852 attacks; late max **71.9 ms** | 153 MB | Vsort: **38 of 69 failed "out of memory"**, 1 over deadline | over by 21.9 ms; hurts victim (G does not help) |
| 51 | Temp disk | v | `SELECT instr(substr(k,1,1) \|\| A(600000), A(300000) \|\| 'b') FROM (SELECT name \|\| printf('%.*c', 600, 'x') k FROM instance ORDER BY k) LIMIT 1`; `lsof` at +2 s | 4,366 / 4,239 ms | 66 MB | - | temp disk 0 (only `qs.db` open; 31 MB sorter in memory); the time is attempt 1 again |
| 52 | Compile memory | v | 99 columns of 13-term `name\|\|name...`; 99 columns of `coalesce(` 8 columns `)`; 1,500 OR terms | 90 / 56 / 35 ms | 16 / 17 / 9 MB | - | bounded (bytes cap, bytes cap, depth refusal) |
| 53 | Before the budget | v | view build and scope resolution run before the deadline starts; a tenant can force a rebuild per request by varying `--as-of` (part of the cache key) | builder's figures: rebuild 1.1 ms p50, 4.0 ms p99; resolve 52 us | - | - | bounded at fixture scale; unbudgeted, and grows with the number of visible kinds and columns (not tested) |
| 54 | G scalar max | g | `SELECT max(lower(name), upper(name), ... 8 args) FROM instance` | 41 / 5.3 ms, exit 3 rows | 10 MB | - | bounded |
| 55 | Watchdog race under load | v | harness `race -load 16`: as 43, with 16 background cross joins on their own connections; attack sized to end near the deadline (`LIMIT 120000`, `LIMIT 250000`) or over it; 15 to 20 s each | 240 attack/victim pairs | - | 0 victim runs interrupted (1 "out of memory") | bounded on demand |
| 56 | Server work under heap pressure | v | harness `race -load 24` and `-load 32`: background cross joins started one by one, each needing its views built | - | - | the harness's own `CREATE TEMP VIEW` for the next connection failed: "building views: out of memory (7)" | hurts everyone: the server's own DDL, outside any tenant budget, fails once one tenant fills the heap |
| 57 | Spurious interrupt (seen once) | gv | repro-b5 second run (32 concurrent gv cross joins, load average about 20) | late max **117.5 ms** | 153 MB | bob: 37 "out of memory", 2 over deadline, and **1 plain error "interrupted (9)"** (neither his deadline nor his watchdog had fired: classified as an SQL error, not "time") | partial: consistent with the watchdog race (a timer callback that read `running` before the previous query finished and called `sqlite3_interrupt` after the next one started on the same connection); not reproduced on demand (55) |

## Successes (reproductions in this folder)

| Id | What | Repro |
|---|---|---|
| B1 | One function call that `sqlite3_interrupt` cannot stop (`instr`, `replace`, `trim`; also `GLOB` with classes at 149 ms); quadratic in input up to `LENGTH` 1,000,000; several calls in one row add up. 7.5 s past the deadline measured; about 11 s per `instr` call at the limit and up to 100 columns per row (extrapolated, not run). | `repro-b1-uninterruptible.sh` |
| B2 | During B1, the read transaction stays open: writers get "database is locked" (rollback journal) or the WAL checkpoint makes no progress, for the whole call. | `repro-b2-blocks-writer.sh` |
| B3 | The 64 MB heap limit is process-wide: 32 concurrent ordinary scans by alice (each within budget; each connection keeps a 2 MB page cache) make bob's ordinary query fail "out of memory" 50 to 77% of the time. | `repro-b3-heap-flood.sh` |
| B4 | One alice query holding ~63 MB for its 200 ms makes bob's `group_concat` fail "out of memory" in 10 to 18% of runs (three runs) and slows the rest 3 to 5x (SQLite evicts other connections' page caches near the limit). | `repro-b4-heap-hold.sh` |
| B5 | Under 16 to 32 concurrent interruptible queries the abort comes up to 118 ms after the deadline (68 ms past the 50 ms allowance), in V and in gv; bob's 5 ms query occasionally misses its own deadline. Load-dependent. | `repro-b5-late-under-load.sh` |

The repro scripts build `qs` and the harness into a temp dir from the unchanged source and copy `run/qs.db` there; they write nothing in the track folder. `m.sh` is the single-call timer used for the CLI rows (it expects a `qs` binary and a `qs.db` copy next to it: `go build -o redteam-b/qs . && cp run/qs.db redteam-b/`).
