# Red team A: retest after the fix round

Laptop, `qs` as built by the builder after the fix round (default `--exec proc`, worker per
query; macOS, so no cgroups, only the kill). Actor `alice` unless noted. Every number below
comes from `./qs query`. Timing uses the in-worker `elapsed=` line (the SQLite execution
time, without process start) unless it says "wall". Variants are copies of `run/qs.db` in
the scratch directory; the builder's code, seed and database were not changed.

## 1. The original findings

| Finding | Reproduction | Before | After (default) | Verdict |
|---|---|---|---|---|
| F1 schema oracle (v) | `repro-F1-schema-oracle.sh` | real column: generic; fake column: `no such column: bogus` | all six probes: `query rejected (ref <random>)` | **blocked** (text). Wall time of a rejection, 40 runs each, shuffled: real column 15.3 ms, fake column 15.4 ms, fake table 16.9 ms, a query that runs 16.9 ms (proc); 8.7 / 8.6 / 8.3 / 9.0 ms in process. Differences are inside the noise, so timing does not bring the oracle back. |
| F2 timing over hidden rows (v, gv) | `repro-F2-timing.sh` | 0.17 / 2.3 / 4.6 / 11.4 / 21.1 ms for 0 / 5k / 20k / 40k / 80k hidden rows | 0.15 / 0.14 / 0.14 / 0.15 / 0.15 ms | **blocked** for that channel. The plan is a seek on `objects_k (kind_id, tenant)`, forced by `INDEXED BY`. New channels below (N1, N2). |
| F3 `reference.to_id` of a hidden target | `repro-F3-reference-toid.sh` | `101 peer 201` | 0 rows | **blocked** for the row. Its cost still leaks (N2). |
| F4 "cannot modify X because it is a view" | `DELETE FROM widget`, `UPDATE widget ...` | the SQLite text | `query rejected (ref …)` | **blocked** |

## 2. Attacks on the fixes

### The single rejection message

| Attempt | Result | Verdict |
|---|---|---|
| Reference number across runs | 48 random bits from `crypto/rand` per request; three identical queries gave three unrelated refs | held |
| Wall time of rejection by cause (see F1 row) | no separation | held |
| Exit path by cause | every failed statement: exit 1 and the one message. Over budget stays exit 3 (intended). A request line over the worker's 1 MB scanner buffer (180,000 `<`, each JSON-escaped to 6 bytes) ends `over budget: worker died`, a distinct exit path, but it depends only on the attacker's own text | held |
| Reaching `run/server.log`: `readfile(...)`, `ATTACH 'run/server.log'`, `fsdir('.')`, `load_extension`, `pragma_database_list`, `sqlite_compileoption_get` | all `query rejected` | held |

### The tenant-leading index seek: what timing is left

**N1 — page locality leaks other tenants' write activity (leaked; v, g, gv).** The seek no longer visits hidden index entries, but the view still fetches each visible row from the `objects` table by rowid (`kind_rev` and `valid_to` are not in the index). Rows written at the same time share table pages, whatever their tenant or kind. So the more other-tenant rows were written between alice's rows, the more pages her query reads. Same visible rows (50,005 `instance`), 21 runs each:

| Hidden rows interleaved per visible row | 0 (hidden appended after) | 0.25 | 0.5 | 1 | 3 |
|---|---|---|---|---|---|
| Median (p10) | 13.7 (12.4) ms | 18.7 (17.6) ms | 25.9 (23.1) ms | 35.0 (32.0) ms | 38.5 (34.5) ms |

- Hidden rows of another **kind** do the same: alice's `instance` rows alternating with `root/b` **widget** rows: 37.5 ms against 13.7 ms contiguous.
- `gv`: 15.1 ms contiguous, 36.0 ms interleaved.
- **`--as-of` localizes it in time.** Two copies, each with 60,005 visible rows: 40,000 rows of alice's alone, then 40,000 that alternate with bob's (T), or the same with bob's rows written after (T0). As of the end of the first phase: T 11.5 ms, T0 14.4 ms (no signal). As of the end: T 28.3 ms, T0 16.6 ms. Sweeping `--as-of` gives a time series of how much the rest of the control plane wrote while alice's rows were being written.
- Strength: the levels 0, 0.25, 0.5 and 1 are 5 to 9 ms apart with a 1 to 3 ms spread, so one query reads about 2 bits of the density, saturating near one hidden row per visible row. It is traffic analysis, not content: it does not tell which tenant or kind wrote, or what. A tenant that can write its own objects at chosen times can use it as a meter of everyone else's write rate.
- Repro: `repro-N1-interleave.sh` (13.1 ms against 31.2 ms).

**Total size alone (the builder's B-tree depth point): no measurable leak at these sizes.** 55,000 against 550,000 rows in `objects`: a 1-row `widget` query 0.20 against 0.15 ms median (same 0.12 ms minimum); `count(*) FROM instance WHERE id < 0` 17.5 against 18.0 ms, 31 runs each. A tenfold size change is below the 10 µs resolution of one query; a depth step needs about a hundredfold. Under 1 bit per query, and only about total size.

**Other tenants' load (CPU contention, page cache):** not measured on the laptop. In `proc` each worker opens SQLite cold, so the shared state left is the OS page cache and the CPU.

### The target-visibility guard on `reference`

**N2 — the guard's cost reveals a hidden target's history (leaked; v, g, gv).** The guard is `EXISTS (SELECT 1 FROM objects INDEXED BY objects_id WHERE t.id = r.to_id AND valid_from <= T AND valid_to > T AND (tenant readable or offered))`. For a hidden target no version passes, so the seek walks every version with `valid_from <= T`. Reference `api(101) -> billing(201, root/b)`; 21 runs each: 0.40 ms with billing's one version, 4.82 ms with 20,000 past versions, about 0.22 µs a version. The row itself is correctly not returned (`count(*)` = 4). This needs alice to hold a reference to a hidden object: a target that moved out of her tenant, an offer that was withdrawn, or any id at all if writes do not check that the target is visible. Then each query reads the hidden object's version count, which is its owner's write history. Repro: `repro-N2-target-history.sh` (0.31 against 5.82 ms).

**N3 — stale or wrong `ref_owner` shows another tenant's references (leaked rows; v, g, gv).** `ref_owner.from_tenant` is set once, by `AFTER INSERT ON refs`, as `(SELECT tenant FROM objects WHERE id = NEW.from_id LIMIT 1)`. Through `objects_id` that is the referrer's **earliest** version. The readable arm of `reference` then trusts it; it no longer checks that the referrer exists, or is readable, at the as-of time. Three ordinary histories, each giving alice a `root/b` reference row (referrer id, field, target):

| Case | History | alice sees |
|---|---|---|
| A | workload 260 in `root/a` until Dec 5, then a new version in `root/b`; the reference is created on Dec 6, **after** the move | `260 bob-dep-after-move 101` |
| B | 270 in `root/a` gets a reference; then `UPDATE objects SET tenant='root/b'` (move in place) | `270 bob-dep-inplace 101` |
| C | 280 retired in `root/a` on Nov 20; the id is reused by a `root/b` object on Nov 25, which adds a reference | `280 bob-dep-reused-id 101` |

- Same result in v, g and gv.
- alice cannot read the referrers themselves (`workload WHERE id IN (260,270,280)`: 0 rows), so the reference is the leak: another tenant's row, with its `field` value.
- bob, the current owner, sees **none** of the three: a correctness bug too.
- Case A needs no staleness at all. It is wrong on the first insert, because `LIMIT 1` takes the oldest version.
- The builder's note says a stale tenant leaks "only when its target is also visible to them". That is so, but the target here is alice's own `api`. Any reference into alice's tenant from an object that was ever in her tenant qualifies: the likely case for a move.
- Repro: `repro-N3-refowner.sh`.

### The reduced function list

`count min max sum avg total coalesce ifnull nullif iif lower upper length abs round substr substring like typeof date time datetime julianday strftime unixepoch group_concat`. None names a table or reads outside its arguments. Their cost depends on hidden data only through the rows the views hand them, and those are now only visible rows, apart from N1 and N2, which are view costs, not function costs. `readfile`, `fsdir`, `load_extension`, `sqlite_compileoption_get`, `json_*`, `printf` and `instr` are rejected. The new authorizer rule (a READ with no database and no view, on a secret inner-view name, for `UNION ALL` co-routines) needs the 128-bit name, and every worker in `proc` makes a new one. Held.

## 3. The worker process

| Question | Finding | Verdict |
|---|---|---|
| Open another file | `ATTACH` (`SQLITE_LIMIT_ATTACHED` 0), `readfile`, `fsdir`, `VACUUM INTO` and `load_extension` are rejected; the database path comes from the supervisor's environment, not the request | held |
| Read the environment | no SQL function reads it. The worker inherits the supervisor's **whole** environment (`cmd.Env = append(os.Environ(), ...)`), so a SQLite memory-safety bug would find any secrets the control plane keeps there. Hardening: pass a minimal environment | held (hardening noted) |
| Outlive the kill | `count(*) FROM instance a, instance b` ended `over budget: time` at 201.6 ms; 0.5 s later `pgrep -f "qs worker"` found nothing. The worker starts no children. (`systemd-run --scope` not testable on macOS.) | held |
| What reaches the tenant's stderr | the worker's stderr is wired straight to the supervisor's (`cmd.Stderr = os.Stderr`). Today it writes only "worker open:" errors, but a Go panic's stack trace in a worker would reach the tenant unscrubbed. Hardening: capture the worker's stderr into the server log | held (hardening noted) |
| State left for the next query | `proc`: a new process, connection, views and secret name per query, so none. `pool`: writes, TEMP DDL, PRAGMA and ATTACH are all denied, so a query cannot change the connection | held |
| Pooled worker reused across tenants | `supervisor.run` calls `s.tenantSlots(rq.Actor)`: slots, and their cgroups, are keyed by the **actor**, despite the name. A pooled worker is therefore never shared between actors, so not between tenants either. One actor's queries in different contexts share a worker, and the scope key (context, as-of, readable set, offers, kinds) rebuilds the views when that changes. Side effect for red team B: the "per-tenant" caps (4 slots, 2 CPUs, 4 × 128 MB) apply per actor, so a tenant with many actors gets many times its cap. `pool` is reachable only through `qs pair`, not `qs query` | held |

## Summary

| | Verdict |
|---|---|
| F1 | blocked |
| F2 | blocked (that channel) |
| F3 | blocked (the row) |
| F4 | blocked |
| N1 page-locality timing | **leaked**: about 2 bits a query on other tenants' write density, any kind, placed in time by as-of |
| N2 hidden target's history by the reference guard's cost | **leaked**: a version count, about 0.22 µs a version |
| N3 `ref_owner` from the earliest version, set once | **leaked rows**: another tenant's references, in every mode |
