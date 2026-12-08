# Query security: tenant-filtered, budgeted SQL over SQLite

Spike run on the night of 2026-12-07 to 2026-12-08. A throwaway prototype, `qs`, that answers read-only SQL from a tenant over a logical schema, filtered to the tenants the actor may read, as of any time, under a cost budget. It tests [ADR 0012](../adr/0012-sql-over-a-logical-schema.md), [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md) and [ADR 0002](../adr/0002-one-revision-per-kind.md). A builder built two constructions; a separate red team then attacked them. Code: `experiments/query-security/`. Laptop only, small data.

## The questions

1. Can the server's query layer filter every query to the tenants the actor may read, when SQLite has no row-level security, and which construction makes that hold: generated views plus SQLite's authorizer (V), or a restricted grammar compiled to server-written SQL (G)?
2. Can a query learn that a hidden row, tenant, kind or column exists, through results, counts, errors or timing?
3. Does as-of work with the schema of its time (ADR 0002), with today's rights applied to old rows?
4. Can query cost be budgeted so that no query holds the control plane past its budget plus 50 ms or over 64 MB, and what does the machinery cost on ordinary queries?
5. Does the SQLite driver expose what this needs (authorizer, limits, defensive settings, interrupt, a step budget, a heap limit), or does it force a driver change?

## The setup

- **The laptop:** Apple M2, 8 cores, 24 GB, macOS, Go 1.26.5. Small data (about 50,000 rows). Battery possible, so runs are short.
- **Driver:** `modernc.org/sqlite` v1.64.0 (pure Go, SQLite 3.54.1; see the driver section). Comparison driver: `github.com/ncruces/go-sqlite3` v0.32.0 (SQLite 3.51.3 compiled to WASM, run by wazero, no cgo), compiled and run only for the driver probes.
- **Binary:** `qs` (one Go module, no cgo) with `seed`, `query`, `bench`, `auth-log`. Code: `seed.go` (fixture), `catalog.go` (grants, context tenant, kinds as of a time), `v.go` (views, authorizer, limits, error scrubbing), `g.go` (parser and compiler), `run.go` (budget), `bench.go`.
- **Physical schema** (never shown to tenants): `tenants`, `grants`, `kinds` (one row per revision, with validity), `objects` (one row per version, fields as JSON, validity interval, index on `(kind_id, tenant, valid_from)` and on `(id, valid_from)`), `refs`, and `offers` (added: an object offered to another tenant).
- **Fixture:** three tenants (`root`, `root/a`, `root/b`), three actors (`ops`, `alice`, `bob`; bob's read on `root/a` was revoked on Thu), four core kinds, two different `widget` kinds in the two subtrees, a kind migration on Wed (`colour` renamed `color`, `size` added), references, diagnoses, instances, two canaries, and 55,000 filler instance rows. Full list in `experiments/query-security/README.md`.
- **Name resolution, decided for the spike:** a query runs in a context tenant (default: the actor's home), which the actor must be able to read now. A table name means the kind owned by the context tenant or its nearest ancestor, at the as-of time. Rows are that kind's objects in tenants the actor may read now, plus objects offered to them (shown with `tenant` NULL). Logical tables: one per visible kind (`id, tenant, name` and the kind's fields), `kind`, and `reference`.

## Constructions compared

### V: generated views and the authorizer

Per scope (actor's readable tenants, context, kind-revision set), the server creates on the query connection, before the authorizer and the limits are on:

- an inner TEMP view `qs_<128 random bits>_<table>` that reads `main.objects` for one kind and revision, valid at the as-of time, with the readable tenants and offered ids inlined as literals by the server; every column is guarded, `CASE WHEN <visible> THEN json_extract(...) END`, so a predicate SQLite evaluates on a hidden row before the view's own filter sees NULL;
- a logical TEMP view `widget` that selects the inner view's columns.

The authorizer then allows: SELECT; READ of a logical view in `temp`; READ of an inner view only from inside its own logical view; READ of a base table only when the 6th argument (the responsible view) is one of this connection's inner-view names; FUNCTION from an allowlist (and `json_extract` only inside inner views). Everything else is denied: PRAGMA, RECURSIVE, ATTACH, writes, `sqlite_*`, virtual tables, `json_each`, `pragma_*`. In Go, before SQLite: reject a NUL byte, a leading `EXPLAIN` and a second statement (a small lexer that skips comments, strings and quoted names; it only rejects). Connection: `mode=ro`, `_defensive=1`, `_dqs=0`, `trusted_schema=OFF`, `temp_store=MEMORY`, small cache, the limits. `mode=ro` on `main` still allows `CREATE TEMP VIEW` (checked).

What V must get right: the gate on base tables (a CTE named like a view spoofs the 6th argument, so the gate is a secret name, never shown: errors are scrubbed of it); the allowlist of functions; the views' own predicates; and the error text. Built and checked, as alice (all denied): `WITH widget AS (SELECT * FROM main.objects) SELECT * FROM widget`, `SELECT * FROM sqlite_dbpage`, `main.objects`, `sqlite_schema`, `temp.sqlite_master`, `json_each`, `pragma_table_info`, `PRAGMA`, `ATTACH`, a recursive CTE, `CREATE TEMP TABLE`, `INSERT`, `load_extension`, `json_extract` on a view column, `EXPLAIN`, two statements. `temp.widget`, `"widget"`, `[widget]` and `WIDGET` all reach the same view; `main.widget` does not exist.

What broke or needed changing while building V:

| Problem | Fix |
|---|---|
| `SQLITE_LIMIT_EXPR_DEPTH` 10 (sqlite.org's high-security value) rejects ordinary queries over the guarded views, such as `SELECT a.name FROM instance a, instance b ORDER BY a.name`: the views' own expressions count. 12 was enough for the queries tried. | Set to 16. |
| `SQLITE_LIMIT_VARIABLE_NUMBER` 10 is too low for G, which binds every literal. | Set to 100. |
| The first `reference` view used `from_id IN (SELECT id FROM objects WHERE ...)`: 100 ms per query (full scan) and too deep for the limit. | A join on an index `objects(id, valid_from)`: 0.2 ms. |
| An offered object (`orders`, in `root/b`) showed its `tenant`, which names `root/b`. | `tenant` is NULL unless the row's tenant is readable. |
| Errors "authorization denied: access to objects.id is prohibited" vs "no such table: x" told the tenant which physical tables exist. | One message for missing and denied tables, functions and statements. |
| Scrubbing physical names out of "no such column: kind_id" made it differ from "no such column: zzz", an oracle for physical column names. | Names the tenant typed are not scrubbed. |
| `modernc.org/sqlite` interrupts only the first step of a query on a deadline (see the driver section). | `qs` runs its own timer that calls `sqlite3_interrupt`. |

### G: a restricted grammar compiled to server-written SQL

A hand-written lexer (bare identifiers, single-quoted strings, numbers, a fixed set of operators; no quoted identifiers, comments or `;`) and recursive-descent parser build an AST from allowed nodes only; the compiler resolves table and column names against the scope itself, renames every table alias (`t0`, `t1`) and output column (`c0`), quotes every identifier, binds every literal as a parameter and prints SQL over the same logical views (`temp."widget"`). Parser recursion is capped at 32 and the emitted expression depth at 10; chains of `AND` or `OR` are emitted as balanced trees, so 11 ORs fit. One message for anything outside the subset: "query not in the supported subset". Checked: CTEs, subqueries, compound SELECTs, `abs`, `json_extract`, quoted names, comments, two statements and `*` across a join all get that message; an unknown table gets "no such table..." and an unknown or absent column "no such column".

What G must get right: its own name resolution (it decides what `widget` and `x.col` mean, so it must agree with the views), the function list, and its parser's limits. In mode `g` the authorizer is off, so G is the only guard; in `gv` V's authorizer stands behind it.

### Cost per query

Laptop, alice, the design's three queries; p50 and p99 per query, 500 runs (Q3 100 runs). Q3 scans 50,000 instance rows and extracts JSON fields from each, which is its cost with or without machinery.

| Configuration | Q1 p50 / p99 | Q2 p50 / p99 | Q3 p50 / p99 |
|---|---|---|---|
| Baseline: views cached, unguarded; no authorizer, limits or deadline | 0.08 / 0.35 ms | 0.11 / 0.29 ms | 44.0 / 56.8 ms |
| + authorizer | 0.09 / 0.31 ms | 0.12 / 0.37 ms | 43.3 / 59.5 ms |
| + limits | 0.08 / 0.33 ms | 0.11 / 0.38 ms | 44.7 / 63.5 ms |
| + deadline (context and watchdog timer) | 0.08 / 0.24 ms | 0.11 / 0.29 ms | 44.0 / 62.7 ms |
| + guarded columns | 0.12 / 0.59 ms | 0.14 / 0.61 ms | 48.1 / 63.6 ms |
| All on, views cached | 0.13 / 0.47 ms | 0.14 / 0.52 ms | 48.3 / 75.4 ms |
| All on, views rebuilt for every query | 1.07 / 4.03 ms | 1.09 / 3.36 ms | 48.1 / 65.3 ms |

| Step alone | Q1 p50 / p99 | Q2 p50 / p99 | Q3 p50 / p99 |
|---|---|---|---|
| G parse and compile | 12 / 43 µs | 4 / 25 µs | 4 / 10 µs |
| Resolve the scope (grants, offers, kinds as of the time) | 52 / 131 µs | 52 / 249 µs | 52 / 207 µs |

So: the authorizer, limits and deadline cost nothing measurable; guarded columns cost about 0.04 ms on small queries and 10% on Q3; building the views costs about 1 ms, so they are worth caching per scope; G's compile is microseconds. All three design queries give the same answers in `v`, `g` and `gv`.

### The design's three queries (as written for both constructions)

```sql
-- Workloads failing with R0102 since Tuesday (alice: api, web)
SELECT w.name, d.code, d.started_at FROM diagnosis d JOIN workload w ON d.target = w.id
WHERE d.code = 'R0102' AND d.started_at >= '2026-12-01T00:00:00Z' AND d.ended_at IS NULL ORDER BY w.name
-- What depends on orders (alice: api; bob: billing)
SELECT w.name FROM workload w JOIN reference r ON r.from_id = w.id JOIN database db ON r.to_id = db.id WHERE db.name = 'orders'
-- Instances running revision 7 at 03:00, with --as-of 2026-12-03T03:00:00Z (api-7-a, api-7-b)
SELECT i.name, i.revision, i.node FROM instance i WHERE i.revision = 7 AND i.state = 'running'
```

As-of and migration (step 3): alice as of Tue 12:00 sees `widget(id, tenant, name, colour)` and "no such column: color"; today she sees `color, size`. Bob as of Tue 12:00 (inside his revoked grant) sees only `root/b` instances (5,001), and `--tenant root/a` is refused as "context tenant not readable", the same message as for a tenant that does not exist. Before the kinds existed, "no such table".

### Known weak points, before the red team

- **Timing depends on hidden rows of the same kind.** `EXPLAIN QUERY PLAN` of alice's `instance` view is `SCAN o` (the whole objects table, since most rows are instances), and of `database` a search on `kind_id` only (the tenant test is ORed with the offered ids, so the index's tenant column is not used). Hidden rows are visited and discarded, so cost grows with their number. A fix to try: split each inner view into a `UNION ALL` of "tenant in readable" (index on `(kind_id, tenant)`) and "offered and not readable", and keep planner statistics from depending on other tenants. Not done.
- **The heap limit is per process.** SQLite's hard heap limit covers every connection in the process: one tenant's query near 64 MB can make another's, or the store's own writer, fail with out of memory. A real control plane would need the query engine in its own process, or a per-connection allocator.
- **The watchdog reads unexported driver fields** to get the `sqlite3*` handle.
- **V's text pre-checks are a second lexer.** It only rejects, and the authorizer still applies to every statement, but it can disagree with SQLite's tokenizer.
- **Not built:** rewriting the tenant's SQL (option a in the plan). It must reproduce SQLite's name resolution (CTE shadowing, `"`, `[]` and backtick quoting, DQS fallback, table-valued functions, schema prefixes) and passes through what it does not understand. V gets the same filter with SQLite's own resolver.
- **Not built:** the `EXPLAIN QUERY PLAN` pre-check (reject a scan of a large view with no WHERE). The views are flattened into the tenant's query, so the plan shows the base table scanned or searched by `kind_id` whatever the tenant wrote (above): the check cannot tell a filtered query from an unfiltered one without reading SQLite's plan for the tenant's own terms. The deadline does the job instead.

## Attack table

*Red team fills this section: class, mode, verdict, finding id.*

### Findings, fixes and retests

*Red team fills this section; the builder adds the fix or why not for each finding, and the red team marks each retest `fixed`, `not fixed` or `fixed but new hole`.*

## Budget measurements

Deadline 200 ms, row cap 1,000, output cap 1 MB, SQLite hard heap limit 64 MB (process-wide, with memory accounting turned on), `LENGTH` 1,000,000. 20 runs each, actor alice, fresh process connection per run. "raw" runs the tenant's SQL with an allow-all authorizer but the limits and deadline on: the budget machinery alone, for queries V's authorizer would refuse. "Past deadline" is the time from the deadline to the query returning; the target (B5) is at most 50 ms.

| Query | Mode | Outcome (of 20) | Elapsed p50 | Elapsed max | Past deadline p50 | Past deadline max |
|---|---|---|---|---|---|---|
| Unbounded recursive CTE | raw | over: time (20) | 201.1 ms | 210.2 ms | 1.1 ms | 10.2 ms |
| Unbounded recursive CTE | v | refused at prepare (RECURSIVE denied) | 0 | 0 | - | - |
| Cross join 50k x 50k, `count(*)` | v | over: time (20) | 201.1 ms | 205.2 ms | 1.1 ms | 5.2 ms |
| Cross join 50k x 50k, `count(*)` | gv | over: time (20) | 200.9 ms | 207.2 ms | 0.9 ms | 7.2 ms |
| Cross join, `ORDER BY random()` | raw | over: time (20) | 201.1 ms | 220.2 ms | 1.1 ms | 20.2 ms |
| Cross join, `ORDER BY` computed text | v | over: time (20) | 201.0 ms | 204.0 ms | 1.0 ms | 4.0 ms |
| First row at once, then one long step (`SELECT 1 UNION ALL SELECT count(*) FROM` a cross join) | v | over: time (20) | 201.1 ms | 207.1 ms | 1.1 ms | 7.1 ms |
| `zeroblob(999999)` per row of a cross join | raw | over: bytes (20) | 1.3 ms | 7.9 ms | - | - |
| `printf('%.*c', 999999, 'x')` per row | v | over: bytes (20) | 1.3 ms | 2.1 ms | - | - |
| `printf('%.*c', 2000000, 'x')` | v | over: memory, "string or blob too big" (20) | 0.04 ms | 0.06 ms | - | - |
| `replace` amplification to 2 MB | v | over: memory, LENGTH (20) | 1.0 ms | 2.2 ms | - | - |
| `group_concat` over a cross join | v | over: time (20) | 201.1 ms | 208.8 ms | 1.1 ms | 8.8 ms |
| `LIKE '%a%b%c%d%e%f%g%h%'` on a cross join | v | over: time (20) | 201.1 ms | 209.1 ms | 1.1 ms | 9.1 ms |
| `GLOB '*a*b*...*'` on a cross join | v | over: time (20) | 201.1 ms | 211.8 ms | 1.1 ms | 11.8 ms |
| `LIKE` with many `%` on a join | gv | finished, 0 rows (the filter on one side ends it early) | 16.8 ms | 22.4 ms | - | - |
| 1,000-deep parentheses | v | refused at prepare ("Recursion limit", PARSER_DEPTH) | 0 | 0 | - | - |
| 1,000-deep parentheses | gv | refused by G's depth cap | 0 | 0 | - | - |
| 1,000-deep `CASE` | v | refused at prepare (PARSER_DEPTH) | 0 | 0 | - | - |
| Sort of 50,000 900 kB keys | v | over: memory, out of memory (20) | 8.4 ms | 18.8 ms | - | - |

Every query stopped within 50 ms of its deadline; the worst was 20.2 ms, for `ORDER BY random()` over a cross join. The heap limit matters: the same sort with the heap limit off reached 1.29 GB of resident memory before the 200 ms deadline stopped it (215 ms); with it, the process peaked at 77 MB and the query failed with out of memory after 11 ms. Rows above are from one laptop, with other spikes running.

The interrupt gap, measured: the same "first row at once, then one long step" query with `qs`'s own watchdog turned off (`QS_NO_WATCHDOG=1`) ran until killed at 15 s. The driver's context deadline covers only the call that runs the first step.

## Driver finding

Each check is a minimal program: `experiments/query-security/probes/modernc/main.go` (run `go run ./probes/modernc spoof|progress|heap|heap-memstatus|vtabs` in the track folder) and `probes/ncruces/main.go` (`cd probes/ncruces && go run .`).

### The CTE spoof (a result in its own right)

SQLite's authorizer reports, for each column read, the table, the column, the database and "the inner-most trigger or view that is responsible", NULL at top level. A common-table expression named like a view is reported as that view. Table `obj(name, secret)`, `CREATE TEMP VIEW w AS SELECT name FROM main.obj`:

| Statement | READ calls the authorizer sees (both drivers, identical) |
|---|---|
| `SELECT name FROM w` | `obj.name db=main view=w`, then `w.name db=temp view=""` |
| `WITH w AS (SELECT secret AS name FROM main.obj) SELECT name FROM w` | `obj.secret db=main view=w` |
| `SELECT name FROM (SELECT secret AS name FROM main.obj) AS w` | `obj.secret db=main view=""` |

So an authorizer rule "base tables may be read only from inside view `w`" is bypassed by `WITH w AS (...)`, and the base-table read itself is indistinguishable. Two things do tell them apart: the name (a CTE can only spoof a name the attacker knows, so V gates on a secret 128-bit view name), and the real view also produces a top-level READ of `w` itself in `temp`, which the CTE does not (that read comes after the inner one, so a per-call authorizer cannot use it; a post-prepare check of the whole log could). Same result on modernc (SQLite 3.53) and ncruces (SQLite 3.51.3).

### What each driver exposes, measured

| Need | modernc v1.64.0 (measured) | ncruces v0.32.0 (measured) |
|---|---|---|
| Authorizer | yes, `RegisterAuthorizer` via `sql.Conn.Raw` or a connection hook; fail-closed with no callback | yes, `Conn.SetAuthorizer` |
| Limits | `sqlite.Limit(conn, id, v)` | `Conn.Limit` |
| DEFENSIVE, DQS off | DSN `_defensive=1`, `_dqs=0` | `Conn.Config(DBCONFIG_DEFENSIVE)`; compiled with `SQLITE_DQS=0` |
| Interrupt on deadline | context deadline; 10 ms deadline returned at 11.1 ms, 50 ms at 51.1 ms (unbounded recursive CTE) | `SetInterrupt(ctx)`; 10.5 ms and 50.3 ms |
| Own progress handler (a VM-step budget) | **no.** The driver installs its own handler (every 1000 ops) for every call that carries a context and then clears the slot. Measured with an own handler installed through the unexported handle: 34,000 callbacks on a query with no context, then 0 on a query with a deadline, and 0 on every later query: the slot is gone. | **no.** The driver installs its own progress callback at open; the API only takes a context. |
| Hard heap limit | **not enforced by default** (built with `SQLITE_DEFAULT_MEMSTATUS=0`; sqlite.org: the limits "are not enforced" when memory accounting is off). `hard_heap_limit64(64 MB)` then `randomblob(200000000)`: succeeded, `memory_used` read 0. **Fixed** by calling `sqlite3_config(SQLITE_CONFIG_MEMSTATUS, 1)` through `modernc.org/sqlite/lib` before the first open: the same query fails `out of memory (7)`. | enforced (memory accounting on): fails at 64 MB. But the driver turns `SQLITE_NOMEM` into a **Go panic** (`sqlite3: out of memory`), so the caller must `recover()`. Also each connection is a WASM instance capped at 256 MB of linear memory by default. |
| `sqlite_dbpage`, `dbstat` (raw page reads) | **compiled in**: `SELECT count(*) FROM sqlite_dbpage` returns pages even with `_defensive=1` (DEFENSIVE blocks writing it, not reading). Modules: `pragma_module_list, dbstat, sqlite_dbpage, geopoly, fts5, fts5vocab, rtree, rtree_i32`. | not compiled: "no such table". Modules: `pragma_module_list, spellfix1, generate_series, geopoly, fts5, fts5vocab, rtree, rtree_i32`. |
| `load_extension` | "not authorized" even with an allow-all authorizer | omitted at compile time ("no such function") |
| Deadline on later steps (`rows.Next`) | **no.** The driver's interrupt watcher runs only for the query call (first step); later steps only stop waiting for locks. `database/sql` closes the rows once the context ends, but only between steps. A query whose first row comes at once and whose second needs a long step ran until killed at 15 s. `qs` closes the gap with its own timer that calls `sqlite3_interrupt` on the connection's handle (read from an unexported field). | not measured; `SetInterrupt` is checked by the driver's progress callback on every step, which suggests no gap |

Neither driver gives a VM-step budget; both give interrupt on a timer, which is what the budget uses. The heap gap in modernc closes with one `lib` call at start-up; `sqlite_dbpage` is closed by V's authorizer (it denies every table that is not one of its views) and by G (it never emits a table name the tenant wrote). The later-step deadline gap closes with an own `sqlite3_interrupt` timer. So the constructions do not need ncruces, and the spike stays on modernc. ncruces would be the safer default build (no raw page access, memory accounting on, a per-connection 256 MB memory cap), at the cost of a Go panic on out-of-memory that the caller must recover, and of running SQLite as WASM under wazero. The 30-minute ncruces check was a probe only, not a port of `qs`.

## The recommended first subset

G's subset held every check above and costs microseconds to compile; the authorizer behind it (`gv`) costs nothing measurable. Recommended first: G's grammar run on V's connection (`gv`), with V's authorizer as the backstop, and V's arbitrary SQL not offered until the red team's results are in.

`SELECT [DISTINCT] <expr [AS name], ...> | * FROM <kind> [[AS] x] { [LEFT] JOIN <kind or reference> [[AS] y] ON <expr> } [WHERE <expr>] [GROUP BY cols] [ORDER BY cols [DESC]] [LIMIT n]`, with column references, literals, `= != < <= > >=`, `AND OR NOT`, `IN (literals)`, `IS [NOT] NULL`, `BETWEEN`, `LIKE` with a literal pattern up to 64 bytes, and `count min max sum coalesce lower upper length`. As-of is the request's parameter, not SQL. Bare identifiers only. The design's three queries are written in it above, unchanged. Not offered first: subqueries, CTEs, compound SELECTs, window functions, `HAVING`, `CASE`, other functions, `*` across joins.

*(The red team's results may amend this.)*

## What could not be verified

- Telemetry joins ("the logs of the instances that were running revision 7 at 03:00"): no telemetry store in the spike.
- Real data sizes and history depth: 55,000 rows, about 10 MB. The JSON-field scan in Q3 (44 ms) would not scale; real kinds need typed columns or indexes the views can use.
- Concurrency: one query per process. Concurrent tenants share the process-wide heap limit (above); not measured.
- Memory-safety bugs in the SQLite engine reachable from allowed SQL: out of scope; the authorizer and the limits narrow the surface, they do not remove it.
- ncruces/go-sqlite3 was compiled and run only for the driver probes, not under `qs`; mattn/go-sqlite3 (cgo) was read in source by the planner, not compiled.
- Subscriptions (ADR 0012's narrower watch) were not built.

## What this means for the ADRs

Builder's view; the red team's findings may add to it.

- **ADR 0012**, Consequences, after "A translation layer sits between the logical schema and the physical one": add "The first query surface is a restricted subset of SELECT, parsed and compiled by the server into SQL over per-kind views; arbitrary SQLite SQL is not offered until it has been attacked."
- **ADR 0022**, Context, replace "so the filtering is done by the server's query layer, which already translates the logical schema to the physical one" with "so the filtering is done by the server's query layer: per-kind views carry the tenant filter, SQLite's authorizer allows base-table reads only from inside those views (by a secret view name, since a CTE can take a view's name), and a deadline enforced by `sqlite3_interrupt` on every step, row, byte, length and heap limits bound each query."
- **ADR 0022**, Consequences: add "SQLite's hard heap limit is per process, so query memory cannot be isolated from the store inside one process; the query engine either runs in its own process or accepts that a query near the limit can fail another's allocation."
- **ADR 0002**, "An as-of query uses the schema of its time": confirmed as built; add "The query layer resolves the kinds at the as-of time and the rights at the present time, and refuses a context tenant the actor cannot read now with the same message as a tenant that does not exist."
- **design.md, "SQL surface"** (open question): replace "and whether the tenant filter is enforced by generated per-kind views over a restricted subset of SELECT" with "The tenant filter is enforced by generated per-kind views, behind a restricted subset of SELECT compiled by the server (spike: docs/research/spike-query-security.md)."
- **design.md, "Tenant code in the control plane"**: add that tenant SQL is tenant code in the control plane: its memory limit is process-wide in SQLite, which argues for running queries out of process like WASM controllers.
- **Driver (ADR 0009's choice of SQLite library):** `modernc.org/sqlite` works with two additions: turn on memory accounting with `sqlite3_config(SQLITE_CONFIG_MEMSTATUS, 1)` before the first open, and interrupt later steps with an own timer. Ask upstream for an exported interrupt or handle.

## How to rerun

Laptop, Go 1.26.5, from `experiments/query-security/`:

```sh
./rerun.sh                         # build, seed, the design's queries, the must-fail checks, budget checks, red-team repros
./qs bench budget                  # abort latency table (about 1 minute)
./qs bench overhead 500            # cost table (about 1 minute)
go run ./probes/modernc spoof      # also: progress, heap, heap-memstatus, vtabs
(cd probes/ncruces && go run .)    # the same checks on ncruces/go-sqlite3
```

Raw outputs of the builder's runs: `experiments/query-security/run/bench-budget.md`, `run/bench-overhead.md`.
