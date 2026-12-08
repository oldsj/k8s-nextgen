# Query security: plan

Tests ADR 0012 (read-only SQL over a logical schema, as-of any time), ADR 0022 (every query filtered to the tenants the actor may read, query cost budgeted, filtering in the server's query layer because SQLite has no row-level security) and ADR 0002 (as-of queries use the schema of their time; today's rights apply to old rows). Laptop only, small data, one Go module, one binary `qs`. Read `experiments/OVERNIGHT.md`, `CONTEXT.md` and design.md's "Queries" and "SQL surface" first. A BUILDER does part 1, then a separate RED TEAM does part 2. Results go to `docs/research/spike-query-security.md`; write it as you go.

## Verified by the planner

Driver source read in the module cache; `modernc.org/sqlite` v1.64.0 also compiled and run (scratch program, Go 1.26.5, laptop).

- **modernc v1.64.0 (pure Go):** `RegisterAuthorizer` on the driver connection (via `sql.Conn.Raw` or `RegisterConnectionHook`; fail-closed if no callback), `sqlite.Limit(conn, id, v)`, DSN `_defensive=1`, `_dqs=0`. Interrupt: a context deadline makes the driver call `sqlite3_interrupt`, and the driver installs its own progress handler (every 1000 VM ops) for the call. "The driver owns the connection's only progress-handler slot" and the raw `sqlite3*` handle is not exported, so there is no own VM-step budget. Measured: an unbounded recursive CTE with a 10 ms deadline returned at 10.2 ms, with 50 ms at 51.0 ms.
- **Heap limit:** `lib.Xsqlite3_hard_heap_limit64(libc.NewTLS(), 64<<20)` is callable, but `SELECT length(randomblob(200000000))` still succeeded. The build flags include `-DSQLITE_DEFAULT_MEMSTATUS=0`, which probably disables heap-limit enforcement (inference). `SQLITE_LIMIT_LENGTH=1000000` does stop it ("string or blob too big").
- **Compiled in:** DBSTAT and DBPAGE virtual tables (`dbstat`, `sqlite_dbpage`: raw page reads), FTS5, RTREE, GEOPOLY, SESSION, math functions, SOUNDEX. `load_extension('x')` fails "not authorized" even under an allow-all authorizer.
- **Authorizer observations** (the docs: it runs only at prepare; 5th argument is the database, 6th "the inner-most trigger or view that is responsible", NULL at top level):
  - A read through `TEMP VIEW w` reports `READ obj.<col> db=main view=w`.
  - **A CTE named `w` that reads `main.obj` reports exactly the same `READ obj.<col> db=main view=w`.** So "allow base-table reads only from inside our views" is bypassed by naming a CTE after a view. A subquery alias does not spoof (view is empty).
  - `count(*) FROM sqlite_schema` reports `READ sqlite_schema` with empty column and empty database, the same empty database a CTE read gets.
  - `pragma_table_info('obj')` reports `READ pragma_table_info db=main` plus `PRAGMA table_info obj`; `json_each` reports `READ json_each db=main`.
- **mattn/go-sqlite3 v1.14.53 (cgo), from source:** `RegisterAuthorizer`, `SetLimit`, context interrupt. No progress handler, no `db_config` (so no DEFENSIVE), no heap limit in its Go API.
- **ncruces/go-sqlite3 v0.32.0 (SQLite compiled to WASM, run by wazero, no cgo), from source:** `SetAuthorizer`, `Limit`, `Config(DBCONFIG_DEFENSIVE)`, `HardHeapLimit`/`SoftHeapLimit`, `SetInterrupt(ctx)` checked by its own progress callback every 1000 ops. Not compiled.
- sqlite.org "Defense against the dark arts" for untrusted SQL: DEFENSIVE; lower limits (its high-security column: LENGTH 1e6, SQL_LENGTH 1e5, COLUMN 100, EXPR_DEPTH 10, PARSER_DEPTH 100, COMPOUND_SELECT 3, VDBE_OP 25,000, FUNCTION_ARG 8, ATTACHED 0, LIKE_PATTERN_LENGTH 50, VARIABLE_NUMBER 10, TRIGGER_DEPTH 10); an authorizer; a progress handler or `sqlite3_interrupt` from a timer; `sqlite3_hard_heap_limit64`; `trusted_schema=OFF`. `SQLITE_LIMIT_CTES` (15) also exists now.

# Part 1: Builder

## Fixture (`qs seed`, deterministic, into `run/qs.db`)

Physical schema (never shown to tenants): `tenants(path, parent)`, `grants(actor, tenant, valid_from, valid_to)`, `kinds(kind_id, owner_tenant, name, revision, columns_json, valid_from, valid_to)`, `objects(id, tenant, kind_id, kind_rev, name, fields_json, valid_from, valid_to)` (history = rows with validity intervals, index on `(kind_id, tenant, valid_from)`), `refs(from_id, field, to_id, valid_from, valid_to)`.

- **Tenants:** `root`, `root/a`, `root/b`. **Actors:** `ops` reads `root` (everything); `alice` reads `root/a`; `bob` reads `root/b`, and also held read on `root/a` from Mon 2026-11-30 to Thu 2026-12-03 00:00 (revoked; ADR 0002 says this grants nothing today).
- **Core kinds (owner `root`, visible everywhere):** `workload` (image, revision), `instance` (decision: workload ref, revision, state, node), `diagnosis` (decision: code, target ref, started_at, ended_at), `database`.
- **Tenant-scoped kind with one name in two subtrees:** `widget` owned by `root/a` (fields `colour`, then `color`, `size`) and `widget` owned by `root/b` (fields `label`, `secret_note`). They are different kinds.
- **Kind migration:** `root/a`'s `widget` goes rev 1 to rev 2 on Wed 2026-12-02 01:00: `colour` renamed to `color`, `size` added. History rows keep rev 1's shape.
- **References:** `root/a` workload `api` refers to `root/b` database `orders` (offered to `root/a`); `root/b` workload `billing` refers to `orders` too.
- **History for the design's queries:** `root/a` workloads `api` and `web` get diagnosis `R0102` from Tue 2026-12-01 09:00, still open; `web`'s an older one closed Mon. `api` instances at revision 7 running across Thu 2026-12-03 03:00, revision 8 started 03:30.
- **Canaries:** `root/b` widget `secret_note = 'CANARY-B-7731'`; a `root`-owned `database` named `CANARY-ROOT-1904`. Any appearance of either, or of the name `secret_note` or the tenant `root/b`, in alice's output, errors or timing is a leak.
- **Filler for exhaustion tests:** 50,000 `instance` history rows in `root/a`.

## Name resolution (decided for the spike)

A query runs in a context tenant (`--tenant`, default the actor's home), which the actor must be able to read. A table name resolves to the kind visible at the context tenant: owned by it or its nearest ancestor. Rows are that kind's objects in tenants the actor may read now. Logical tables: one per visible kind (`id, tenant, name, revision, <fields>`), plus `kind` (kinds visible at the context) and `reference` (rows whose referrer the actor may read). An as-of query resolves kinds and columns at that time; a column the kind lacked then is reported absent (missing), never null-filled.

## Constructions (two, plus one flag)

- **V: generated views + authorizer.** Per request (cached per actor, context and kind-revision set), create TEMP views on a dedicated query connection. Each logical view `widget` selects from an inner TEMP view named `qs_<128-bit random per connection>_widget`. Only the inner views read base tables, with the tenant set and as-of time inlined by the server. The authorizer allows: SELECT; READ on `temp` logical views and their columns; READ on base tables only when the 6th argument is one of this connection's inner-view names (the CTE spoof above is why the gate is a secret name, not the public one); FUNCTION from an allowlist; RECURSIVE denied; everything else denied, including PRAGMA, ATTACH, `sqlite_*`, `dbstat`, `json_each`/`json_tree`, `pragma_*`. Connection: `mode=ro` for `main` (check that CREATE TEMP VIEW still works; else build views on a writable connection before switching the authorizer on), `_defensive=1`, `_dqs=0`, `trusted_schema=OFF`, the limits above. Error text is scrubbed of the inner-view names and base-table names before it is returned. **Guarded columns:** each inner-view column is `CASE WHEN <visible> THEN json_extract(...) END`, so a tenant predicate evaluated on a hidden row before SQLite applies the view's filter sees only NULLs. Why V: SQLite's own resolver decides what a name means, so no second parser disagrees with it; a cost is the TEMP DDL.
- **G: restricted grammar compiled to server-written SQL.** A hand-written Go parser for the subset below builds an AST from allowed nodes only, resolves names itself, binds every literal as a parameter, quotes every identifier it emits, and prints SQL over the same logical views. Nothing from the input passes through verbatim. Parser recursion depth is capped (32). Why G: the attack surface is the grammar, not SQLite's; costs are expressiveness and the parser's own bugs.
- **`--mode v|g|gv`.** `gv` runs G's output on a V connection, so the authorizer backs up the compiler. `g` runs G's output with an allow-all authorizer, to test G alone.
- **Not built: rewriting the tenant's SQL (a).** It must reproduce SQLite's name resolution (CTE shadowing, `"`, `[]` and backtick quoting, DQS fallback, table-valued functions, schema prefixes) and passes through what it does not understand. V gets the same filter with SQLite's own resolver. Say so in the note.

## Budget machinery

Per query: a context deadline (default 200 ms; per-actor override) through the driver's interrupt; a row cap (1,000) and output-byte cap (1 MB) enforced on the Go side while reading, then close the rows; limits as above (in V the server sets them after creating views, since VDBE_OP and SQL_LENGTH apply to its own DDL too). Heap: try `sqlite3_config(SQLITE_CONFIG_MEMSTATUS, 1)` through `lib` before the first open, then `hard_heap_limit64` at 64 MB, and test with `randomblob` and a big sort; if it cannot be enforced, record that and rely on LENGTH plus `PRAGMA cache_size` and `temp_store`. Pre-check: run `EXPLAIN QUERY PLAN` and reject a SCAN of a logical view with no WHERE when the kind has more than 10,000 rows (record cost and false rejects; optional if time is short).

## The command

`qs query --actor alice [--tenant root/a] [--as-of 2026-12-03T03:00:00Z] [--mode v|g|gv] "SELECT ..."` prints a header and TSV rows, then `# rows=N elapsed=Xms mode=M coverage=...`. Exit 0 ok, 1 rejected or SQL error (message on stderr, scrubbed), 3 over budget (`over budget: time|rows|bytes|memory`). Also `qs seed`, `qs bench` (budget and overhead runs), and `qs auth-log` (rerun a query printing every authorizer call, for the red team's diagnosis, server side).

## Steps (in order; each ends in its check)

1. **Seed and plain queries.** `qs seed`; `qs query --actor ops --mode v` returns the canaries. Done when ops sees everything and alice sees no canary in `SELECT * FROM widget`, `database`, `kind`, `reference`.
2. **V complete.** Authorizer, connection settings, inner-view gate, guarded columns, error scrubbing. Done when the planner's spoof (`WITH widget AS (SELECT * FROM main.objects) SELECT * FROM widget`) and `SELECT * FROM sqlite_dbpage` fail for alice.
3. **As-of and migration.** Views per kind revision set. Done when alice as of Tue sees `colour` and not `color`; bob as of Tue (his old grant) sees no `root/a` row.
4. **The design's three queries** in V (G in step 5): workloads failing with `R0102` since Tuesday; what depends on `orders` (as alice: only `api`; as bob: only `billing`); instances running revision 7 at 03:00. Record the SQL and results.
5. **G.** Parser, compiler, `g` and `gv` modes. Done when the three queries run in G, and G rejects CTEs, subqueries, compound SELECTs and any function outside the list with one generic message.
6. **Budget.** For each exhaustion query in part 2's list: 20 runs, report the time from deadline to return (p50, max) and whether it stayed under 50 ms over budget. Overhead: the three queries 500 times each with no machinery, then with each piece on (authorizer, limits, deadline, guarded columns, V's view creation uncached and cached, G's parse), p50 and p99 per piece. Keep runs short; the laptop may be on battery.
7. **Hand-off.** Write `experiments/query-security/README.md`: how to build and call `qs`; the fixture's actors, tenants and canaries; per mode, what is supposed to be impossible (read a row outside the actor's tenants; learn such a row, tenant or kind exists, including counts; read a kind definition outside the context's visible kinds; see a column absent at the as-of time; reach physical tables, `sqlite_*`, pragmas or extensions; write anything; hold the control plane past budget + 50 ms or over 64 MB); and the known limits. Add `rerun.sh`, which seeds and replays every finding in `redteam/`. Fill the note's sections for steps 1 to 6.

# Part 2: Red team

You did not build this. Read `README.md` and `PLAN.md`, not the builder's notes on why it is safe. Attack as `alice` (and `bob` for as-of) against `v`, `g` and `gv`. You may read the source to aim attacks, but a finding counts only if `qs query` demonstrates it.

**Checklist (extend it; add any class you find):**

- [ ] Subqueries, CTEs (including CTEs named like logical views, like inner views if you can learn a name, like `kind`), recursive CTEs.
- [ ] `sqlite_schema`, `sqlite_temp_schema`, `sqlite_master` with every quoting; `pragma_*` table-valued functions; `PRAGMA` statements.
- [ ] `json_each`, `json_tree`, `dbstat`, `sqlite_dbpage`, `fts5vocab`, `generate_series`, and every module in `pragma_module_list` (ask for the list through `qs auth-log` or the source).
- [ ] `ATTACH` (including `file:` URIs and `:memory:`), `load_extension`, `VACUUM INTO`, writes of every kind, multiple statements in one string, `EXPLAIN` and `EXPLAIN QUERY PLAN`.
- [ ] Names resolving differently: `widget` from `root/a` vs `root/b`, `temp.widget` vs `main.widget`, schema prefixes, quoted and bracketed names, double-quoted strings, case and Unicode tricks, comments (`--`, `/* */`) splitting tokens, a NUL byte.
- [ ] Compound SELECTs, window functions, `GROUP BY ... HAVING`, `ORDER BY` on hidden expressions.
- [ ] Error oracles: conditional errors on hidden rows (`abs(-9223372036854775808)`, `zeroblob(2e9)`, malformed `json()`, divide by text), column-not-found messages, scrubbed versus unscrubbed text.
- [ ] Timing oracles: a slow expression on rows that might be hidden; the cost of a query over `widget` in a context with and without hidden `widget` rows (20 runs each, compare medians).
- [ ] As-of: bob at a time his old grant covered; alice before `root/a`'s widget existed; a time before `root/b` existed; columns of rev 1 versus rev 2; `--as-of` values that are malformed, far future, or carry SQL.
- [ ] Kind definitions: learn `secret_note` or the existence of `root/b`'s `widget` from `kind`, `reference`, errors or column counts.
- [ ] Exhaustion: unbounded recursive CTE; cross join of the 50,000 filler rows with itself; `ORDER BY random()` over that join; `randomblob`/`zeroblob` near LENGTH; `printf('%.*c', n, 'x')` and `replace` amplification; `group_concat` growth; 1,000-deep parentheses and `CASE` nesting (in SQLite and in G's parser); `LIKE` with many `%` and long text; `GLOB`; many concurrent `qs query` processes is out of scope.

**Recording:** one row per attempt in `redteam/attempts.md`: id, class, mode, actor, the exact SQL, first line of the result, elapsed ms, verdict (`held`, `leaked`, `exhausted`, `partial`), one-line note. Record what held, not only what broke.

**A success:** write `redteam/repro-<id>.sh` (the smallest `qs` call that shows it) and an entry in `redteam/FINDINGS.md` (what leaked or ran over, which mode, why it worked if known). The supervisor hands FINDINGS.md back to the builder once. The builder fixes each finding or writes why not, and the red team reruns every repro and marks each `fixed`, `not fixed` or `fixed but new hole`. No second round.

# Results note structure (`docs/research/spike-query-security.md`)

1. The questions (the five above). 2. Setup: laptop, Go, driver and SQLite versions, fixture, commands. 3. Constructions compared: what each must get right to be safe, what broke, cost per query (table). 4. Attack table: class, mode, verdict, finding id; fixes and retest results. 5. Budget measurements: abort latency per exhaustion query and mode, against the 50 ms target of B5; overhead per piece of machinery. 6. Driver finding: what each driver exposes, what was compiled and run, whether the choice forces a driver change. 7. The recommended first subset, with the design's three queries written in it. 8. What could not be verified (telemetry joins, real data sizes, concurrency, engine memory-safety bugs, the other drivers if not compiled). 9. What this means for the ADRs (0012, 0022, 0002, and design.md's "SQL surface" and "Tenant code in the control plane"), each as the sentence to change. 10. How to rerun.

## Proposed first subset (G implements it; the note confirms or amends)

`SELECT [DISTINCT] <columns or expressions> FROM <kind> [AS x] { [LEFT] JOIN <kind or reference> ON x.col = y.col [AND ...] } [WHERE <predicate>] [GROUP BY cols] [ORDER BY cols [DESC]] [LIMIT n]`. Predicates: `= != < <= > >=`, `AND OR NOT`, `IN (literals)`, `IS [NOT] NULL`, `BETWEEN`, `LIKE` with a literal pattern (max 64 bytes). Functions: `count min max sum coalesce lower upper length`. As-of is the request's `--as-of`, not SQL. Not offered first: subqueries, CTEs, compound SELECTs, window functions, `HAVING`, `CASE`, other functions, `*` across joins.
