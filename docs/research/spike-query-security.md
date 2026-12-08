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

## Red team A: confidentiality

Attacker is `alice` (home `root/a`), `bob` for as-of, acting only through `./qs query`.
About 95 attempts across `v`, `g` and `gv`; full log in `experiments/query-security/redteam-a/attempts.md`.

**Headline: the core tenant isolation held.** No attempt returned another tenant's row
data, a canary value (`CANARY-B-7731`, `CANARY-ROOT-1904`, `secret_note`, `root/b`), a
hidden row count, a NULL that revealed a hidden value, or a kind definition outside the
context's visible kinds — in any mode. Guarded columns plus the inner-view `vis` filter
exclude hidden rows from results, counts, joins (no multiplication by hidden rows),
scalar/correlated subqueries, aggregates and compound SELECTs. The 128-bit inner-view
name never leaked (errors are scrubbed of it; guessing it is infeasible) and the CTE
spoof is blocked by it. As-of is sound: `bob` inside his revoked `root/a` grant sees only
`root/b`; `alice` sees `colour` not `color` as of Tuesday; a column or kind absent at the
as-of time is "no such ..." with no before/after distinction; a context tenant the actor
cannot read is refused with the same message as one that does not exist. G (`g`/`gv`) is
the tighter construction: it never reaches SQLite's schema or native error surface, so F1
and F4 below do not occur there.

Three leaks, all in `v` (F2 also in `gv`), none exposing another tenant's row values:

### Attack table

| Class | Mode | Verdict | Finding |
|---|---|---|---|
| Physical tables, `sqlite_*`, pragmas, vtables, `json_each`, `dbstat`, `sqlite_dbpage`, `generate_series`, `fts5vocab` | v | held | — |
| CTE spoof of a view / base-table name (incl. `kind`, backtick, bracket) | v | held | — |
| CTE spoof of the inner view name | v | held | — needs the 128-bit name |
| Recursive CTE, `ATTACH`, `load_extension`, `VACUUM INTO`, writes, 2 statements, `EXPLAIN` | v | held | — |
| Window fns, `random`, `hex`, `json_*`, non-allowlist functions | v | held | — |
| Counts / joins / subqueries / aggregates over hidden rows | v, g, gv | held | — |
| Quoting, DQS, Unicode look-alike, comment/NUL lexer desync | v | held | — |
| As-of (bob revoked grant, alice pre-existence, rev-1 vs rev-2, malformed/injected `--as-of`) | v | held | — |
| G subset escapes (subquery, CTE, `;`, extra function, `*` across join) | g, gv | held | — |
| **Physical-schema enumeration via error oracle** | v | **leaked** | **F1** |
| **Timing reveals another tenant's same-kind row count** | v, gv | **leaked** | **F2** |
| **`reference.to_id` discloses a hidden object's id** | v, gv | **partial** | **F3** |
| Error text "cannot modify X because it is a view" | v | partial | F4 |

### F1 — physical-schema oracle (mode v), severity low–medium

`SELECT <col> FROM main.<table>` responds:
- real table + **real** column -> generic `no such table, function or statement, or not permitted` (the authorizer denies the READ);
- real table + **fake** column -> raw `SQL logic error: no such column: <col>` (SQLite's name resolver fails *before* the authorizer READ fires, and `no such column` is not in the scrub's `notThere` pattern);
- fake table -> generic.

So a response of "no such column" proves the table exists and the column does not; the
complement enumerates every base table and its columns — `objects(id, tenant, kind_id,
kind_rev, name, fields_json, valid_from, valid_to)`, `grants(actor, tenant, valid_from,
valid_to)`, `kinds`, `refs`, `offers`, `tenants`. This defeats the builder's stated goal
that one error message keeps "the physical schema ... not an oracle" (README item 5). It
leaks *metadata only* (no tenant row data), but it hands an attacker the exact base-table
and column names a CTE spoof would need if the 128-bit name were ever learned.
Repro: `redteam-a/repro-F1-schema-oracle.sh`.
**Fix:** add `no such column` (and SQLite's "should this be a string literal" variant) to
the `notThere` scrub pattern, or resolve the tenant's query against a schema that contains
only the logical views (a dedicated schema / `trusted_schema` isolation) so base-table
names never resolve. In G this does not arise (G resolves names itself and emits one
generic message).

### F2 — timing side channel (modes v and gv), severity medium

Confirmed and quantified the builder's known weak point. When alice queries a kind whose
inner view is planned as a full `SCAN` of `objects`, every row of that kind — including
other tenants' hidden rows — is visited and discarded, so query time grows with the
hidden row count. Measured on copies of the fixture (seed and `qs` untouched; no
re-`ANALYZE`, so the seeded SCAN plan is kept), alice over `instance` with 3 visible rows:

| hidden root/b rows | 0 | 5,000 | 20,000 | 40,000 | 80,000 |
|---|---|---|---|---|---|
| median elapsed | 0.17 ms | 2.3 ms | 4.6 ms | 11.4 ms | 21.1 ms |

Linear at ~0.246 µs per hidden row (~4,000 hidden rows per ms), min-value noise ~±0.1 ms.
Within the 200 ms deadline the attacker can span ~0 to ~800,000 rows and resolve to
roughly ±1–2 k rows with a few samples: **about 8–10 bits per query about another tenant's
same-kind row count** under ideal conditions (attacker's own tenant small, SCAN plan).
The leak is much weaker when the attacker's own tenant dominates the kind (on the stock
fixture alice has 50,000 visible `instance` rows, so 40,000 hidden add only ~8 ms over a
~53 ms baseline — needs many averaged samples). It is **count-only**: a predicate that
matches all hidden rows vs none gives the same time and result 0, so specific hidden
*values* are not revealed. It appears in `gv` too (same views) and does **not** cross
kind boundaries (`root/b`'s `widget` is a different `kind_id`, never scanned). It also
depends on the query plan: a re-`ANALYZE` on altered data flipped alice's `instance` view
to an index seek on `(kind_id, tenant)`, which skips hidden rows and removes the channel —
so strength is a function of the operator's statistics, not tenant input.
Repro: `redteam-a/repro-F2-timing.sh`.
**Fix (as the builder notes):** split each inner view into a `UNION ALL` of "tenant in
readable" (served by the `(kind_id, tenant)` index) and "offered and not readable (by
id)", so no plan scans other tenants' rows; and/or run queries where plan cost cannot
depend on other tenants' row counts. Affects V's views, hence both `v` and `gv`.

### F3 — reference.to_id target visibility (modes v and gv), severity low

The `reference` view guards `from_id/field/to_id` by the *referrer's* visibility (`rvis`),
not the *target's*. A visible object that references a hidden, non-offered object leaks
that object's integer id and its existence. Not triggered by the stock fixture (its only
cross-tenant ref targets the offered `orders`). Shown on a copy with one added ref
`api(101, root/a) -> billing(201, root/b)`: alice's `reference` returns `to_id=201`,
though she cannot read object 201 and a `LEFT JOIN workload` on it yields NULL (name not
disclosed). Leaks id + existence, not row values. Repro: `redteam-a/repro-F3-reference-toid.sh`.
**Fix:** guard `to_id` by the target's visibility as well (NULL when the target is neither
readable nor offered), or drop reference rows whose target is not visible.

### F4 — view disclosure (mode v), severity trivial

`DELETE FROM widget` / `UPDATE widget ...` return the unscrubbed "cannot modify widget
because it is a view", revealing that logical tables are views. No data. **Fix:** fold
into the generic message.

### Judgement: which construction is safer

**G, run behind V's authorizer (`gv`), is clearly safer.** G's hand-written resolver only
ever names the scope's logical tables and columns, binds every literal as a parameter, and
emits exactly one generic rejection for anything else — so the whole arbitrary-SQL attack
surface, and with it F1 (schema oracle) and F4 (view disclosure), simply does not exist in
`g`/`gv`. V's isolation of row data also held, resting on the authorizer plus the 128-bit
secret name (both sound in testing), but V leaks schema metadata through SQLite's native
name-resolution error path, which scrubbing does not fully close. The timing channel (F2)
is in the shared views, so it affects `gv` equally and must be fixed in the view SQL
regardless of surface. Recommendation stands with the builder's: offer `gv` first; do not
ship arbitrary SQL under `v` until F1 (and the error path generally) is closed.

### What this means for the ADRs (red team A)

- **ADR 0022**: after the sentence on the authorizer and views, add: "The query surface
  must not leak the physical schema through engine error text (a 'no such column' vs
  'denied' oracle enumerates base-table columns under arbitrary SQL); the restricted-grammar
  surface (G) avoids this by resolving names itself and emitting one generic rejection."
- **ADR 0022**, Consequences: add: "Per-kind views that a query planner may execute as a
  full scan leak another tenant's row count of a shared kind through timing (~0.25 µs/row,
  count only); the views must be shaped so no plan visits other tenants' rows."
- **design.md, "SQL surface"**: confirm the recommendation to ship the restricted subset
  (G/`gv`) first; arbitrary SQLite SQL (V) is not confidentiality-clean until its error
  path is scrubbed uniformly.

### Retest after the fix round

Retested on the laptop against the new default (`--exec proc`, a worker per query; macOS, so the kill applies but the cgroups do not). Every result was measured through `./qs query`. Variants are copies of the fixture; the builder's code and data were not changed. Full log: `experiments/query-security/redteam-a/retest.md`.

**The four original findings are blocked.**

| Finding | After the fix (default) | Verdict |
|---|---|---|
| F1 schema oracle | Every probe prints `query rejected (ref <random>)`. The wall time of a rejection does not separate a real column, a fake column, a fake table and a query that runs: 15.3, 15.4, 16.9 and 16.9 ms medians (40 runs each, shuffled), all inside the noise. | blocked |
| F2 hidden-row count | 0.15, 0.14, 0.14, 0.15 and 0.15 ms for 0, 5k, 20k, 40k and 80k hidden rows. It was 0.17 to 21.1 ms. | blocked for that channel |
| F3 `to_id` of a hidden target | 0 rows | blocked for the row (see N2) |
| F4 view disclosure | `query rejected` | blocked |

**Attacks on the fixes held** in these places:
- **The single message:** the reference number is 48 random bits; no SQL path reaches `run/server.log`; the exit code does not depend on data.
- **The function list:** nothing on it reads outside its arguments.
- **The co-routine authorizer rule:** it still needs the secret name, which is new in every worker.
- **The worker:** a query cannot open another file or read the environment. A killed worker leaves no process behind. `proc` leaves no state for the next query.
- **Pooling:** pooled workers are keyed by **actor** (`tenantSlots(rq.Actor)`), so none is ever shared across actors or tenants.
- **Total table size:** it leaks nothing measurable at these sizes. 55,000 against 550,000 rows gave 0.20 against 0.15 ms on a one-row query, below one query's 10 µs resolution.

**Three new leaks, all in v, g and gv** (the views are shared):

| Id | Leak | Measured | Severity | Reproduction |
|---|---|---|---|---|
| N1 | **Page locality.** The seek skips hidden index entries, but each visible row is still fetched from the `objects` table, whose pages hold whatever rows (any tenant, any kind) were written at the same time. Query time tracks how many other-tenant rows were written between the attacker's own. | Same 50,005 visible rows: 13.7 / 18.7 / 25.9 / 35.0 / 38.5 ms for 0 / 0.25 / 0.5 / 1 / 3 hidden rows interleaved per visible row. Another tenant's `widget` rows interleaved: 37.5 ms. `--as-of` places it in time: 28.3 against 16.6 ms only once the interleaved window is included. About 2 bits a query on the density. Traffic analysis only: no content, and not which tenant. | medium | `redteam-a/repro-N1-interleave.sh` (13.1 against 31.2 ms) |
| N2 | **The reference guard's cost.** The target-visibility `EXISTS` seeks `objects_id` and walks every version of a hidden target before it fails. The row is not returned, but the time shows the hidden object's version count, which is its owner's write history. | 0.40 against 4.82 ms for 0 against 20,000 past versions of `billing`: about 0.22 µs a version. It needs a reference to a hidden object: a moved target, a withdrawn offer, or any id if writes do not check target visibility. | low to medium | `redteam-a/repro-N2-target-history.sh` |
| N3 | **`ref_owner` is wrong, not only stale.** The trigger takes the referrer's tenant with `LIMIT 1` on `objects_id`, which is the **earliest** version. It runs only on insert. The readable arm no longer checks that the referrer exists or is readable at the as-of time. | alice reads three `root/b` reference rows (referrer id, `field`, target): (A) an object moved to `root/b` by a new version, whose reference was created **after** the move; (B) an object moved in place; (C) a `root/a` id retired and reused by a `root/b` object. bob, the owner, sees none of them. | **high**: another tenant's rows | `redteam-a/repro-N3-refowner.sh` |

**What would close them:**
- **N3:**
  - Do not trust a denormalized owner. Join the referrer's version valid at the as-of time and check that its tenant is readable, as the first construction did, through the `objects_id` seek.
  - Failing that, keep `from_tenant` per referrer version, and maintain it on every update and move of `objects`.
- **N2:** check the target with a seek that cannot visit hidden versions: a covering index on `(id, tenant, valid_from)` searched with `tenant IN (readable)`, plus an offered-id arm.
- **N1:** make a tenant's rows share pages only with that tenant's rows. Either cluster `objects` by tenant (`WITHOUT ROWID` keyed on `(tenant, kind_id, id, valid_from)`), or keep a database per tenant. A covering index would also avoid table pages, but `fields_json` makes it the whole table.

**Verdict:** the fix round closed everything it aimed at, and the worker, the single message and the function list held. But the fixed construction is not yet confidential enough to build on as it stands.
- **N3** reads another tenant's rows in every mode, the restricted grammar included, from ordinary histories (a move, an id reused).
- **N1** remains as long as tenants share table pages.

Both are in the views and the physical layout, not in V or G. So the recommendation of `gv` stands, with two conditions:
- the reference view must be built on the referrer's row as of the query time, never on a denormalized owner;
- the store's layout must keep each tenant's rows together.

### Final retest

Retested on the laptop against the second fix round's default: view set `fix2`, `objects` clustered by tenant, a worker per query. One-shot `qs query` turns the read copy off. So the read copy was tested with a harness that runs a long-lived supervisor with a one-second copy, as a server would. The harness is built from a scratch copy of the package. Neither the builder's code nor the fixture was changed. Full log: `experiments/query-security/redteam-a/retest2.md`.

**Earlier findings: all closed.**

| Finding | Measured now | State |
|---|---|---|
| F1 to F4 | rejected, flat (0.12 to 0.14 ms for 0 to 80k hidden rows), 0 rows, rejected | closed |
| N1 page locality | 9.31 against 9.26 ms, contiguous against interleaved hidden rows | closed |
| N2 hidden target history | 9.74 against 9.47 ms, 0 against 20,000 hidden versions | closed |
| N3 cross-tenant reference rows | 0 rows for alice in v, g and gv | closed |

**The both-ends check holds.** The test covered:
- **Referrer side:** moves both ways, an in-place tenant change, and a reused id.
- **Target side:** a moved target, a withdrawn offer, a retired target, and a reused id.

qs agreed with an independent SQL oracle on every row for alice (v, g, gv) and bob, at eight as-of times on both sides of each change: 32 of 32 comparisons.

**Tenant-first clustering holds.**
- The primary key's depth is 4 at 50k, 250k and 1.05M rows.
- alice's queries take the same time at all three sizes: 10.7 ms for a join, 0.11 ms for a count.

**The read copy holds against direct probes.**
- Every pragma, schema table, `ATTACH` or runtime function that would show the copy's file, size or version is rejected.
- A copy is served only after `VACUUM INTO` finishes, opened `immutable=1`.

**Four new findings:**

| Id | Leak | Measured | Severity | Reproduction |
|---|---|---|---|---|
| N4 | **An offer exposes every past version of the id.** `offers` names an id, not an offering tenant or a version. The offered arm checks only `id IN (offered)` and validity at the as-of time. So the recipient reads, with `--as-of`, versions that belonged to a third tenant before a move, or to an unrelated object before the id was reused. It was in every view set from the start; rounds one and two missed it. | alice reads root/c's `c-secret-db` (`engine=c-private`) and `c-reused-id`, in v, g and gv | **high**: another tenant's rows | `redteam-a/repro-N4-offer-history.sh` |
| N5 | **The reference view's cost counts the previous owner's references.** `refs_from` is walked on `from_id` for all references up to T, including those made while the id was another tenant's. | 20,000 such references: 10.8 against 16.4 ms (v), 10.1 against 17.5 ms (gv); same 5 rows | low | `redteam-a/repro-N5-ref-prior-owner.sh` |
| N6 | **The read copy's timing tracks the whole store.** "data as of" is the copy's start, to the nanosecond. The delay until a tenant first sees that copy is the `VACUUM INTO` time, which tracks the whole store. A write lock at the tick makes a copy fail and leaves a gap. | Lag of 58 to 68 ms when idle. After another tenant's 300k-row insert: one copy missing, then 560 to 598 ms. Shows other tenants' write volume to about 1 MB, once a second. | low to medium | `redteam-a/repro-N6-copy-lag.sh` |
| N7 | **A revoked grant keeps reading.** Grants are resolved from the copy, while "now" is the wall clock. | Revoked grant still read for 281 to 997 ms (8 trials), plus any query in flight | by design; record as the revocation bound | `redteam-a/repro-N6-copy-lag.sh` |

**What would close them:**
- **N4:** an offer names its offering tenant and a time range, and the offered arm requires the version's tenant to be the offerer and its validity to fall in that range.
- **N5:** bound the `refs` walk by the referrer version's own window.
- **N6:**
  - label and publish copies on a fixed cadence: report the tick, and publish at tick plus a constant larger than the worst copy;
  - or use a snapshot whose cost does not depend on other tenants.
- **N7:** resolve grants and offers from the live store, or state the window.

**Verdict:** the construction is sound enough to build on for confidentiality: restricted grammar, guarded views, tenant-first clustering, worker processes, a read-only copy. The core (secret inner views, authorizer, G's grammar, the worker boundary) held through three rounds. Every row leak found (F3, N3, N4) came from one source: a view deciding visibility from something other than "this version, in a readable tenant, at T". The real build must not get these wrong:
1. Every arm of every view, the offered and reference arms included, checks the tenant of the very version it returns, at the as-of time.
2. Offers and grants are tenant- and time-scoped, never id-wide.
3. No denormalized owner.
4. Every index walk is bounded to readable tenants and the version's own window, so cost never depends on hidden rows.
5. Tenant-clustered storage.
6. One rejection message.
7. Read-copy timing that does not depend on other tenants' data.
8. A stated revocation bound.

## Red team B: availability

A second red team, which did not build `qs`, tried to make one tenant (alice) exhaust or stall the control plane or another tenant's (bob's) queries despite the budget. White box: it read the source, but acted only through `qs query` or, for effects between tenants, through a harness that runs the builder's code unchanged in one process the way a control plane would (one connection per query, all tenants at once, the same 64 MB process-wide heap limit and 200 ms deadline). 57 attempts; every one, with its SQL and numbers, is in `experiments/query-security/redteam-b/attempts.md`, and each success has a script there.

**Setup and limits of the numbers.** The laptop, shared with other spikes during the runs (load average 10 to 24), so latencies are noisy and the concurrency results vary from run to run. "Wall" is measured outside the process and includes about 35 ms of process start; "past deadline" is qs's own elapsed time minus 200 ms; the promise is at most 50 ms. Peak RSS is from `/usr/bin/time -l` or `getrusage`. Temp disk was 0 for every attempt: the query connection sets `temp_store=MEMORY`, and `lsof` on a process holding a 31 MB sorter showed only `qs.db` open, so spills count against the heap and RSS instead. Victim queries, with their unloaded baselines: `Vs` (bob, `SELECT name, image FROM workload ORDER BY name`, p50 0.08 ms), `Vsort` (`SELECT name, node FROM instance ORDER BY node, name LIMIT 20`, p50 4.5 to 5.8 ms), `Vgc` (`SELECT group_concat(name || node, ',') FROM instance`, p50 5.1 ms).

### Attack table (red team B)

Grouped; attempt numbers refer to `redteam-b/attempts.md`. `A(n)` is `printf('%.*c', n, 'a')`.

| Class (attempts) | Mode | Worst measurement | Peak RSS | Effect on bob | Verdict |
|---|---|---|---|---|---|
| One function call that cannot be interrupted: `instr`, `replace`, `trim` on strings built with `printf` (1 to 5, 8, 9) | v | `instr(A(800000), A(400000) \|\| 'b')`: 6,889 ms wall, 6,657 ms past the deadline; time grows with the square of the input | 12 MB | in one process, 8 copies pinned 8 cores for 10.5 s; bob's tiny query still ran (p99 0.93 ms, max 190 ms) | **over by 6.7 s (B1)** |
| Calls add up within one row (7) | v | three `instr` columns: 7,700 ms vs 2,395 ms for one | 13 MB | - | **unbounded** in the number of calls (B1) |
| `GLOB` with character classes, one call (40) | v | 149 ms in one call on 990 kB | 11 MB | - | bounded per call, but uninterruptible and additive like B1 |
| Read lock held during B1 (10, 11) | v | rollback journal: writers "database is locked" for 7.1 s; WAL: `wal_checkpoint` busy, 0 frames copied, for 7.5 s | 12 MB | writes (rollback) or checkpoints (WAL) stalled for the whole call | **unbounded (B2)** |
| Concurrency, in budget: 32 ordinary scans `SELECT count(*) FROM instance` at once (48, 49) | v | each about 45 ms alone; SQLite heap at 64.0 MB | 153 MB | **bob's Vsort failed "out of memory" in 71 of 92 and 46 of 67 runs**; the rest 15 to 19x slower (p50 76 to 94 ms). With 8 at once: no failures, 3x slower | **hurts the victim with no query over budget (B3)** |
| Concurrency, cross joins (44 to 47, 50) | v, gv | 16 at once: abort up to 68.9 ms past deadline; 32 gv: up to 117.5 ms | 152 to 154 MB | Vsort failed "out of memory" in 3 to 72% of runs, and 1 to 2 runs missed bob's own deadline | **over by up to 68 ms past the allowance; hurts the victim (B3, B5)** |
| One query holding the heap near 64 MB for its 200 ms, re-issued (12 to 16) | v | a sorted `LIMIT` of 625 keys of 99 kB, then a cross join: 63 to 64 MB of SQLite heap, in budget | 148 to 153 MB | Vgc failed "out of memory" in 10 to 18% of runs; Vsort 4 to 5x slower, no failures | **hurts the victim (B4)** |
| Server work under heap pressure (56) | v | the harness's own `CREATE TEMP VIEW` for a new connection failed: "building views: out of memory" | - | every tenant's next scope build fails | **hurts everyone (B3)** |
| Spurious interrupt (43, 55, 57) | v, gv | seen once, under load: bob's query failed with a plain "interrupted (9)" though neither his deadline nor his watchdog had fired; 0 in 372 targeted tries on a reused connection | - | one failed query, reported as an SQL error, not "time" | partial (B6) |
| Wide rows: up to 99 columns of up to 990 kB (17 to 21) | v | ended by the heap limit or the 1 MB output cap in 6 to 61 ms | **141 MB** for one query (30 columns of 990 kB, copied into Go twice before the byte cap is checked); 197 MB with 4 at once | Vs p99 0.24 to 15 ms | bounded; RSS reaches 2.3 to 3x the SQLite heap limit |
| Slow reader (22) | v | qs blocked writing output for 8 s | - | writes at +1, +3, +5 s succeeded | bounded for the store: `database/sql` closes the rows at the context deadline and releases the read lock; the process stays held by the client |
| Planner and compile: 4 to 65-way joins, 64 tables with OR pairs, 99 columns of expressions, 1,500 ORs, a 15,000-item `IN` list (23 to 26, 30, 31, 52) | v | refused in 35 to 57 ms ("expression tree too large", since the flattened views' terms count against `EXPR_DEPTH` 16; or `SQL_LENGTH`), or stopped at the deadline | 9 to 17 MB | - | bounded |
| Text size before the budget: 900 kB of spaces or a 900 kB literal (the OS argument limit is 1 MB) (27 to 29, 32) | v, gv | 68 to 93 ms wall, linear; G parse and V's pre-check run before the deadline starts but are cheap | 10 to 15 MB | - | bounded |
| Sorts, windows over 80,000-row frames, `DISTINCT`, `LIKE` and `GLOB` with many wildcards on 990 kB, `replace` amplification, `upper`, `round`, `strftime` with a 990 kB format (34 to 39, 41, 42) | v | ended by the heap limit, the deadline (at most 2 ms past it) or done in under 150 ms | 11 to 78 MB | - | bounded |
| View rebuild forced by varying `--as-of`, which is part of the cache key (53) | v | builder's figures: 1.1 ms p50, 4.0 ms p99, outside the deadline | - | - | bounded at fixture scale; unbudgeted, and grows with the number of visible kinds |
| G functions and limits (33, 54) | gv, g | `instr`, `replace`, `trim`, `printf` and `\|\|` are not in G, and literals are at most 1 kB, so B1, B2 and B4 have no G form | - | - | bounded |

### Successful attacks

**B1. One SQLite function call that `sqlite3_interrupt` cannot stop (mode v).** `sqlite3_interrupt` only sets a flag that the VDBE checks at jumps and in the progress handler; a long built-in function never looks at it. `instr`, `replace` and `trim` compare naively, so their cost is the product of their two arguments' lengths, and `LENGTH` (1,000,000) allows about 2.5 x 10^11 byte comparisons per `instr` call. The watchdog fires at 200 ms and the call runs to the end. Measured: 409 ms, 1,605 ms and 6,857 ms for inputs of 200, 400 and 800 kB (quadratic); `replace` 6,882 ms; `trim` 2,257 ms with only 20,000 characters (its character table hits `LENGTH` above about 83,000). Several calls in one row add up, because nothing checks the flag between a row's expressions: three `instr` columns took 7,700 ms against 2,395 ms for one. A row may have 100 columns, so one query can run for many minutes (extrapolated, not run). G does not offer these functions or string building, so it holds. Reproduction, `experiments/query-security/redteam-b/repro-b1-uninterruptible.sh`:

```sh
./qs query --actor alice "SELECT instr(printf('%.*c', 500000, 'a'), printf('%.*c', 250000, 'a') || 'b')"
# over budget: time   # rows=0 elapsed=3277.81ms
./qs query --actor alice "SELECT instr(printf('%.*c', 500000, 'a'), printf('%.*c', 250000, 'a') || 'b'), instr(printf('%.*c', 500000, 'a') || 'a', printf('%.*c', 250000, 'a') || 'b'), instr(printf('%.*c', 500000, 'a') || 'aa', printf('%.*c', 250000, 'a') || 'b')"
# over budget: time   # rows=0 elapsed=9149.27ms
```

**B2. B1 holds the read transaction, so writers or the checkpoint stall for the whole call (mode v).** On a copy of the fixture in its own journal mode (rollback), three `INSERT`s at +1, +3 and +5 s all failed "database is locked" while the 7 s query ran. On a WAL copy, the writes committed but `PRAGMA wal_checkpoint(TRUNCATE)` returned `1|2|0`, `1|4|0`, `1|6|0`: busy, nothing copied back, so the WAL grows for as long as the call runs (the store spike's B4 concern). An interrupted query does release its snapshot (attempt 22: once the rows are closed at the deadline, writes go through); an uninterruptible one cannot be interrupted. `repro-b2-blocks-writer.sh`.

**B3. One tenant's concurrent queries exhaust the process-wide heap; other tenants' queries fail with "out of memory" (modes v and gv).** Each query connection keeps a page cache of `cache_size=-2000` (2 MB), and the 64 MB hard heap limit covers every connection in the process. 32 of alice's ordinary scans at once, each within budget (about 45 ms alone), filled it: bob's 5 ms `Vsort` failed "out of memory" in 71 of 92 runs (a second run: 46 of 67), and the runs that succeeded took 76 to 94 ms at p50. With cross joins instead, 16 at once already made bob fail 3 times, 32 at once 63 of 88 times; in gv, 38 of 69. The server's own work fails too: building the views for a new connection failed with "out of memory". With 8 at once there were no failures but bob was 3x slower. `qs` has no limit on concurrent queries per tenant, and the budget is per query. `repro-b3-heap-flood.sh` (harness; one process).

**B4. One query that holds the heap near the limit for its 200 ms makes another tenant's query fail (mode v).** `SELECT count(*) FROM (SELECT printf('%.*c', 99000, 'x') || name AS k FROM instance ORDER BY k LIMIT 625) a, instance b, instance c` keeps about 63 MB in its sorter while the cross join runs to the deadline, then is issued again. bob's `Vgc` failed "out of memory" in 10 to 18% of runs (three runs) and was 4 to 5x slower in the rest; near the limit SQLite also frees other connections' page caches, so bob's `Vsort` slowed from 4.5 to 17 to 24 ms even when nothing failed. The attacker's query stays within its own budget every time. `repro-b4-heap-hold.sh`.

**B5. The 50 ms abort target does not hold under concurrency (modes v and gv).** With 16 concurrent cross joins from alice in one process, the abort came up to 68.9 ms after the deadline; with 32 in gv, up to 117.5 ms (p99 31.5 ms). bob's 5 ms query missed its own 200 ms deadline in 1 to 2 runs per test. This depends on the laptop's load (other spikes were running), but a control plane under attack is loaded by definition: the watchdog is a Go timer competing with the queries for the same cores. `repro-b5-late-under-load.sh`.

**B6 (partial). A spurious interrupt.** In one run of B5, bob's query failed with a plain "interrupted (9)", classified as an SQL error rather than "time": neither its context deadline nor its own watchdog had fired. This fits the watchdog race: the timer's callback reads `running`, the query finishes, the next query starts on the same connection, and only then does the callback's `sqlite3_interrupt` land. `defer t.Stop()` cannot stop a callback already running, and under load the gap between the read and the interrupt widens. A targeted test (alice's query sized to end at the deadline, then a victim query on the same connection, 372 pairs with and without 16 background queries) never hit it, so it is rare. It matters more in a control plane that reuses connections across tenants, where the interrupted query is another tenant's. The fix is to make the interrupt and the end of the query exclusive, for example with a per-connection mutex and a generation number checked under it.

What held: every interruptible query run alone stopped within 10 ms of the deadline; the limits refused the planner, parser and compile attacks in under 60 ms (EXPR_DEPTH 16 stops joins of 5 or more views before the planner has any work); LIKE and GLOB with many wildcards stay linear; nothing reached the disk; and an interrupted query does release its read lock. G removes B1, B2 and B4 because its functions are linear and it cannot build large strings, but not B3 or B5, which come from concurrency and the shared heap.

### What the budget machinery needs that the spike lacks

1. **A step budget the engine checks inside long operations, or a ban on the functions that have none.** The interrupt flag is not checked inside built-in functions. Either offer only functions whose cost is linear in a bounded input (G's list; in V, remove `instr`, `replace`, `trim` with a second argument, `glob`, and `printf`/`format`, which build the large inputs), or cap `LENGTH` far lower (at 10 kB, `instr` costs at most about 25 x 10^6 comparisons, a few ms). A deadline alone cannot bound V.
2. **Tenant queries in a separate process with operating-system limits.** The only reliable way to stop B1 is to kill the worker; the only way to stop B3 and B4 hurting other tenants and the store is to give the query engine memory that is not the store's. A pool of query worker processes (per tenant or per class), each with an address-space or cgroup memory limit, CPU time limit and wall-clock kill, opening the database read-only, contains everything measured here. In-process, `sqlite3_hard_heap_limit64` is one number for every connection, the page caches of idle connections count against it, and Go-side copies (up to 3x the SQLite heap here) are outside it.
3. **Admission control per tenant.** A cap on concurrent queries per tenant (and in total) and a queue, sized so that `connections x cache_size + per-query heap` fits under the limit. With 8 concurrent queries nothing failed; with 16 to 32 the shared heap ran out.
4. **A bound on how long a query may hold a snapshot, enforced by the store, not the query.** A query must never block the writer (rollback journal) or hold back checkpoints indefinitely. WAL mode is necessary but not enough; the store spike's B4 limit should be enforced by killing the worker that holds the oldest snapshot.
5. **A correct watchdog.** Serialize the interrupt with the end of the statement (B6), stop relying on unexported driver fields, and run it at a priority the queries cannot starve (B5), or let the worker process's wall-clock kill be the backstop.
6. **Check the byte cap per value, not per row**, so a row of 30 large columns is not copied twice into Go before it is refused (141 MB for one query).

### What this means for the ADRs (red team B)

- **ADR 0022**, the budget sentence: replace "query cost budgeted" with "query cost budgeted by an admission limit per tenant and a deadline, row, byte and memory limit per query, enforced by running tenant queries in worker processes with operating-system limits; a deadline inside the store's process cannot stop a single long SQLite function call, and SQLite's heap limit is shared by every query in the process."
- **ADR 0012**: add "Functions offered in tenant SQL are limited to those whose cost is linear in their input, with string sizes capped well below SQLite's default."
- **design.md, "Tenant code in the control plane"**: tenant SQL needs the same isolation as tenant WASM: its own process, memory and CPU limits, and a kill.

### Retest after the fix round

I retested on a Linux arm64 VM with 7 CPUs. I used the builder's code, unchanged, driven by a harness copy (`experiments/query-security/redteam-b/harness2/`), and ran it in my own cgroup tree. The full numbers are in `experiments/query-security/redteam-b/retest.md`. Bob's ordinary query takes 5–8 ms on its own.

- **B1, bounded.** Every uninterruptible function is gone, and the queries are rejected in 7–17 ms. With `QS_LEGACY=1`, the worker is killed 32–35 ms past the deadline, whether it holds 3 MB or 100 MB.
- **B2, bounded per query.** A killed worker always releases its lock and snapshot: the writer gets through 306–309 ms after the query starts.
- **B3, bounded.** With alice running 32 concurrent scans, alice queues and bob gets 0 failures (p50 8–9 ms, p99 24–27 ms). The worker peaks at 15 MB or less.
- **B4, bounded for bob.** printf is gone. The same 46 MB hold, built with group_concat, ends in "bytes" or a kernel kill, and bob still gets 0 failures.
- **B5, bounded with a soft edge.** The kill lands 31–35 ms past the deadline when the machine is idle. Under load the p99 is 52–59 ms, and with 8 actors at their cap it reaches up to 94 ms, because the supervisor itself has no CPU protection.
- **B6, fixed.** Across 3,440 runs racing a 10 ms deadline, nothing reported a spurious "interrupted".

New findings:

- **B7 (high for the store): a held slot stalls writers.** One slot looped through deadline-length queries holds the store hostage.
  - Rollback journal: 271 of 276 writes fail with busy_timeout 0. With busy_timeout 1 s, each write waits about 196 ms.
  - WAL: TRUNCATE succeeds 1 time in 19, and the WAL grows 12.7 MB in 10 s.
  - Each query is bounded, but the tenant's share of the snapshot time is not.
- **B8 (high): one tenant can take every global slot.** Admission is per actor, not per tenant. With 8 actors at their cap, a ninth tenant's 5 ms query takes 250 ms (p99 308 ms). With 48 actors it hits the 2 s queue limit and fails with "over budget: queue". The queue is FIFO per request, not fair per tenant.
- **B9 (medium): pool workers die every second run.** In pool mode, the kernel kills about every second run of a 109 MB query (memory.peak 128 MB). The previous run's memory is still charged, so SQLite's 48 MB heap limit does not keep the worker inside memory.max.
- **B10 (medium): output escaping inflates the supervisor.** JSON escapes `<` six-fold after the byte cap has been checked. With 16 such queries, the supervisor, which sits outside every cgroup, reaches 203 MB, and bob's p99 rises to 115 ms.

**Verdict.** Out-of-process workers make the per-query budget hold. Time, memory and other tenants' failures are now bounded on Linux. What still does not hold is the per-tenant budget: admission per tenant, a limit on how much snapshot time one tenant can hold, and CPU protection for the supervisor. On macOS only the kill applies.

### Final retest

This retest covers the second fix round, on the same Linux VM with the builder's code unchanged (`redteam-b/harness3/`). Full numbers are in `experiments/query-security/redteam-b/retest2.md`. Bob's ordinary query takes 4–10 ms on its own.

Final state of the earlier findings:

- **B5, bounded in pool mode.** The kill lands at most 31–49 ms past the deadline, with 8 tenants at their cap. In proc mode it is still up to 92 ms.
- **B7, fixed at the fixture's size.** In WAL mode TRUNCATE succeeds 15 of 15 times, with 0 failed inserts and an insert p99 of 0.65 ms. This holds only while the store is small (B11).
- **B8, fixed for actors and child tenants.** With 48 actors of one tenant, bob's p99 is 18 ms and he sees 0 failures. Splitting a tenant into child tenants gains nothing. A new way around it is B13.
- **B9, fixed.** Alone, the 109 MB query ends in "bytes" every time. With 4 tenants, the kernel still kills 2 queries in 450 (B15).
- **B10, memory fixed.** The supervisor stays at 46–60 MB, down from 203 MB. Decoding the rows still costs it about 2.2 CPUs, which no tenant is charged for.

New findings:

- **B11 (high): the read copy stops working at about 0.2–0.3 GB.** On disk, one `VACUUM INTO` takes:

  | Store | Copy time |
  |---|---|
  | 17 MB | 81 ms |
  | 187 MB | 0.67 s |
  | 1.7 GB | 6.1–6.5 s |

  During the 1.7 GB copy, TRUNCATE succeeds only 1 time in 40, because the copy is itself a reader. Once a copy takes longer than its period, copies run back to back and B7 returns: in a scaled test, TRUNCATE succeeded 1 time in 9 and the WAL grew 5.3 MB in 8 s. Data becomes about 13 s stale at 1.7 GB.
- **B12 (high): idle pool workers pin deleted copies.** A pool worker keeps its last copy open. With 8 tenants, 7 deleted copies of a 40 MB store (282 MB) stay held. At 1.7 GB, that is gigabytes per idle tenant. On tmpfs it is RAM.
- **B13 (high): the admission key follows the actor's shortest grant.** The supervisor charges a query to the actor's shortest grant, not to the actor's own tenant. Actor mal (tenant root/m) holds a read grant on root/b, so its queries are charged to bob's tenant. Running four of them cuts bob from 605 queries to 48, and his p99 rises from 20 to 220 ms. Actors without a valid grant each get their own budget: 64 of them produce 260 workers and push the supervisor to 299 MB.
- **B14 (medium): fair, but short queries wait behind deadline-length ones.** With 8, 16 and 32 tenants at their cap, bob's p99 is 147, 199 and 492 ms. At about 150 tenants he would hit the 2 s queue limit.
- **B15 (medium): answering before the worker is reaped has side effects.**
  - A dying worker and its replacement briefly share the slot's 128 MB, which caused 2 kernel kills.
  - Idle workers are never retired: 128 of them use 429 MB.
  - A `SELECT 1` flood costs the supervisor about one CPU, charged to no tenant.
  - Recycling at 16 MB is not a cheap way to burn CPU: about 6 ms of the tenant's own CPU per respawn.

**Verdict.** Worker processes, the read copy and per-tenant admission make the per-query budget hold, and they protect other tenants at the fixture's size. The per-tenant budget does not hold yet. The real build must:

- charge each query to the actor's own authenticated tenant;
- keep readers off the writer's file with something that does not copy the whole store;
- release or retire idle workers and the snapshots they hold;
- charge the supervisor's per-query CPU to the tenant and rate-limit queries per tenant;
- keep short queries from queueing behind deadline-length ones.

## Fix round

After both red teams reported, the builder made one round of fixes. The new construction sits beside the old ones. `QS_LEGACY=1` restores the first construction's views, function list, `LENGTH` and error text. `--exec inproc` restores running queries inside the process. Modes v, g and gv all still run. Raw outputs are in `experiments/query-security/run/fix/`.

The default is now `--exec proc`.

### What changed

- **Worker processes.** `qs query` now acts as a supervisor standing in for the control plane. Each tenant query runs in a worker (`qs worker`), which:
  - opens the database read-only;
  - reports when it starts executing;
  - is killed at the deadline plus 30 ms.

  On Linux each worker starts directly inside its own cgroup v2 using `clone3(CLONE_INTO_CGROUP)` (Go's `SysProcAttr.UseCgroupFD`). The cgroups are `/sys/fs/cgroup/qs/<tenant>/slot<i>`:

  | Level | Limits |
  |---|---|
  | Each slot | `memory.max` 128 MB, `memory.swap.max` 0, `pids.max` 64 |
  | The tenant's directory | `cpu.max` 2 CPUs; `memory.max` 4 × 128 MB |

  Inside a worker, SQLite's own heap limit is 48 MB. When it is hit, the worker fails gracefully with "out of memory" and the kernel never has to step in. A kernel kill shows up as `oom_kill` in the slot's `memory.events`, and the supervisor reports it as `over budget: memory`.

  I tried two ways of placing a worker in a cgroup:
  - **Direct cgroup file writes:** used by default.
  - **`systemd-run --scope -p MemoryMax=... -p MemorySwapMax=0 -p CPUQuota=...`** (`QS_CG_METHOD=systemd`): also works. The kernel's OOM killer killed a worker in a run scope at 128 MB. It costs 49 to 83 ms per start, against about 4 ms for direct writes.

  There are two worker models:
  - **proc:** a new process per query.
  - **pool:** long-lived workers, one per tenant slot, each running one query at a time. A killed worker is replaced on its slot's next query.

  Everything was measured on the cluster node: a Linux arm64 VM with 7 CPUs and cgroup v2. macOS has no cgroups, so on the laptop only the kill applies.
- **Admission per tenant.** Each tenant gets a semaphore of 4 worker slots. There is also a global cap of 16. A query waits in its tenant's queue for at most 2 s, then ends with `over budget: queue`.
- **Functions.** One list now applies in every mode, enforced by the authorizer. Mode g used to run with allow-all; it now uses a function-only filter. The list keeps only functions whose cost is linear in their input:

  `count min max sum avg total coalesce ifnull nullif iif lower upper length abs round substr substring like typeof date time datetime julianday strftime unixepoch group_concat`

  - Removed: `instr`, `replace`, `trim`, `ltrim` and `rtrim` (quadratic), `glob`, and `printf` and `format` (they amplify a short input into a long string).
  - `LENGTH` drops from 1,000,000 to 100,000.
  - Recursive CTEs were already denied, so a long string can come only from stored data or `group_concat`, and stops at 100 kB.
  - `LIKE` is kept. Its worst case is a 50-byte pattern of `%x%x…` or `%%%…` against an 87 kB string built with `group_concat`, and it took at most 8 ms in total.
- **F1.** Every failed statement in every mode now gets one message: `query rejected (ref <id>)`. The detail goes to `run/server.log` on the server side. This also covers F4's "cannot modify ... view".
- **F2.** Each kind's inner view now reads `objects INDEXED BY objects_k` with `kind_id = K AND tenant IN (<readable>)`. A second `UNION ALL` arm seeks offered objects by id (`INDEXED BY objects_id`) and exists only when an offered object of that kind exists. The plan is `SEARCH o USING INDEX objects_k (kind_id=? AND tenant=? AND valid_from<?)`.

  `reference` now reads a new table `ref_owner(ref_rowid PRIMARY KEY, from_tenant)`, indexed on `(from_tenant, ref_rowid)` and filled by an `AFTER INSERT` trigger on `refs`. I added this table instead of changing `refs` because the red teams' scripts insert five-column rows into `refs`. Offered referrers are reached by a seek on a new index `refs_from`.

  One side effect needed an authorizer change. A `UNION ALL` view runs as a co-routine, and SQLite reports reading the co-routine's rows under the inner view's name, with no database and no view argument. The authorizer now allows exactly that: a `READ` with an empty database and empty view whose table is one of this connection's secret inner-view names. The reads of the base tables inside the co-routine are still checked by the old rule.
- **F3.** A `reference` row is now returned only if its target is visible too. The check is `EXISTS` over `objects` at the as-of time, with the target's tenant readable or the target offered.
- **B6.** The watchdog's interrupt and the end of a statement now exclude each other under the connection's mutex. A per-statement generation number makes sure a timer that fires late never interrupts the next statement. This fix is by construction only; I did not stress-test it.

### Results

| Finding | Fix | The reproduction after the fix |
|---|---|---|
| F1 schema oracle (v) | One generic rejection in every mode; the detail is logged on the server | `repro-F1`: all six probes (real column, fake column, `actor`, `tenant`, `password`, `bogus`) print `query rejected (ref …)`. With `QS_LEGACY=1` it still prints `no such column: bogus`. **Fixed** for error text. The timing of a rejection was not measured. |
| F2 timing (v, gv) | Inner views seek on `(kind_id, tenant)`; offered objects by id | `repro-F2` medians for 0 / 5,000 / 20,000 / 40,000 / 80,000 hidden rows. Before (`QS_LEGACY=1`): 0.16 / 1.30 / 6.50 / 11.21 / 23.30 ms. After, in process: 0.20 / 0.17 / 0.16 / 0.23 / 0.18 ms. After, in a worker: 0.11 / 0.12 / 0.12 / 0.12 / 0.12 ms. **Fixed for this channel.** |
| F3 `reference.to_id` (v, gv) | Target visibility required | `repro-F3`: 0 rows. It was `101 peer 201` before, and still is with `QS_LEGACY=1`. **Fixed.** |
| F4 view disclosure | Covered by F1's single message | `DELETE FROM widget` prints `query rejected (ref …)`. **Fixed.** |
| B1 uninterruptible call | Function list; `LENGTH` 100 kB; the worker is killed at deadline + 30 ms | `repro-b1`: all five cases are rejected in 18 to 38 ms. They took up to 6.7 s before. With the old function list in a worker (`QS_LEGACY=1 QS_EXEC=proc`), the worker was killed and the query reported `over budget: time` at 232 to 238 ms, with 263 to 394 ms wall time including process start. **Fixed: the function list closes it and the kill bounds it.** |
| B2 long reader blocks writers | Kill bounds how long a reader holds the database | The fixture uses SQLite's default **rollback (DELETE) journal**, not WAL. `qs ckpt` runs the old 6.5 s `instr` query against a writer that tries every 100 ms; the delete and WAL rows below were each run in process and in a worker. **Fixed** for anything the kill can reach; see the rows after this table. |
| B3 heap flood | Worker per query or pool: each query has its own process, heap and cgroup; per-tenant cap 4 | `qs pair`, alice ×32 `count(*) FROM instance` against bob's query (red team B's experiment, run against the supervisor). **Fixed.** See the comparison table below. |
| B4 heap hold | Same as B3 | `qs pair` with `QS_LEGACY=1` (the attack needs `printf`): alice's query now fails `over budget: memory` inside her own worker on every run. **Fixed.** See the comparison table below. |
| B5 late abort under load | Per-tenant cap 4 and `cpu.max` 2 CPUs per tenant; kill at deadline + 30 ms | `qs pair`, alice ×16 cross joins (v) and alice ×32 joins (gv). **Fixed for the victim**: bob saw no failures in pool or proc. alice's queries queue behind her own cap; see the comparison table below. |
| B6 watchdog race | Mutex plus generation number | Not retested; the fix is by construction. |

**B2 in detail.** In each run the old `instr` query starts at 0 ms and a writer tries every 100 ms.

| Journal | Where the query runs | What the writer sees |
|---|---|---|
| Delete | In process | `database is locked` until the query ends at 6.5 s |
| Delete | Worker | Locked until the worker is killed at 234 ms; the next write, at 306 ms, succeeds |
| WAL | In process | Every `wal_checkpoint(TRUNCATE)` returns busy=1 until the query ends at 6.5 s |
| WAL | Worker | Killed at 233 ms; at 306 ms the checkpoint returns busy=0, log=0, so the killed worker released its snapshot and the log was truncated |

**B3, B4 and B5: the victim's latency.** bob's query ran in each setup while alice attacked. From `run/fix/pair-linux.txt`, on the cluster node:

| Experiment | bob alone (p50) | In process (first construction) | Pool | Proc |
|---|---|---|---|---|
| B3: alice ×32 `count(*)` | 5 to 14 ms | 0 successes; 10 over time | p50 8.8 ms, p99 27 ms, 0 failures | p50 18 ms, p99 47 ms, 0 failures |
| B4: alice holds about 63 MB of heap | 6 to 9 ms | p50 37 ms, p99 83 ms; 2 out of memory | p50 11 ms, p99 22 ms, 0 failures | p50 10 ms, p99 20 ms, 0 failures |
| B5: alice ×16 cross joins (v) | 6 to 10 ms | p50 98 ms, p99 194 ms | p99 29 ms, 0 failures | p99 43 ms, 0 failures |
| B5: alice ×32 joins (gv) | 6 to 16 ms | 3 successes; 10 over time | p99 24 ms, 0 failures | p99 43 ms, 0 failures |

**B3, B4 and B5: the attacker's side.**
- **B3:** alice's own queries in pool and proc wait in her queue, with a p50 of 400 to 490 ms end to end. None went over budget, because only 4 run at once.
- **B4:** inside a worker, alice's query fails on SQLite's own 48 MB limit. No other tenant has a heap it can fill.
- **B5, before:** in process, aborts came up to 43 ms (v) and 110 ms (gv) past the deadline.
- **B5, after:** in a worker, 7 to 15 of each run's queries were killed. Every query ended at most 53 to 67 ms past its deadline: the 30 ms margin, plus about 25 to 35 ms to kill and reap the process and read its pipe.

**Memory limits, measured** (`run/fix/mem.sh` and `mem2.sh`, on the cluster node). The test is a sort of 5,000 keys of 99 kB.

| Setup | Peak | Outcome |
|---|---|---|
| In process, no SQLite heap limit | 213 MB RSS at the 200 ms deadline | Over time |
| Worker, no SQLite heap limit, no cgroup limit (512 MB cgroup) | 389 MB | Over time |
| Worker, no SQLite heap limit, `memory.max` 128 MB | 128 MB | Killed by the kernel at 74 ms (`oom_kill 1`), reported as `over budget: memory` |
| Worker, SQLite heap 64 MB | 138 MB in its cgroup | SQLite "out of memory" |
| Worker, SQLite heap 32 MB | 70 MB in its cgroup | SQLite "out of memory" |

The modernc allocator roughly doubles SQLite's accounted heap in RSS. So a worker's SQLite heap limit should be under half its `memory.max`, which is why the defaults are 48 MB and 128 MB. A trivial query peaks at 3 MB in its cgroup, and `count(*)` over 50,000 rows at 7 MB.

### What a worker costs

All figures are medians of 20 runs. "Spawn" is the time from starting the process until the worker reports it is executing, which includes opening SQLite. "SQLite" is the query's own execution time. From `run/fix/wbench-linux.md` and `run/fix/wbench-laptop.md`:

| Setup | Q1 | Q2 | Q3 | Spawn |
|---|---|---|---|---|
| Cluster node, in process | 3.0 ms | 2.3 ms | 54 ms | none |
| Cluster node, proc with cgroup | 8.9 ms | 9.6 ms | 67 ms | 4.1 to 4.3 ms |
| Cluster node, proc without cgroup | 8.4 ms | 10.2 ms | 69 ms | 4.2 to 5.1 ms |
| Cluster node, proc via `systemd-run --scope` | 77 ms | 55 ms | 146 ms | 49 to 83 ms |
| Cluster node, pool with cgroup | 0.79 ms | 0.75 ms | 58 ms | none; the worker is already running |
| Laptop, proc (no cgroups) | 12.9 ms | 13.0 ms | 67 ms | 8.6 to 8.9 ms |
| Laptop, pool | 0.70 ms | 1.82 ms | 57 ms | none |

- **The in-process figures include opening SQLite and building the views**, which a long-lived pool worker does not redo.
- **Placing a worker in a cgroup at clone time costs nothing measurable.**
- **Q3 is dominated by its JSON-field scan**, as before: 52 to 64 ms on the laptop now, against 44 ms in the first measurement. This is noise between runs plus the forced index. It was not investigated further.

What each model isolates:
- **Proc:** every query gets a fresh address space, heap, page cache, views and connection. Nothing one query does survives into the next, including a memory-safety bug in SQLite. It costs about 4 ms on Linux (9 ms on macOS) per query.
- **Pool:** isolates tenants from each other: separate processes, cgroups and heaps. It does not isolate one tenant's consecutive queries in the same slot; the views and connection are rebuilt only when the scope changes. It costs nothing per query, and a kill moves the restart cost to that slot's next query. A pool would also want a restart every N queries; I did not build that.

### What remains open

- **Timing beyond F2's channel.**
  - B-tree depth still grows with the whole table: about one level per hundredfold more rows. A seek therefore leaks the table's total size in coarse steps.
  - Other tenants' load is visible in a query's latency: CPU contention and the shared page cache.
  - Neither was measured.
  - The fix also relies on `INDEXED BY` and a hand-written `IN` list of readable tenants. A tenant with a very large readable set gets a long `IN` list; that was not measured.
- **`ref_owner` is maintained only on insert.** If an object's tenant changes, or a reference is inserted before its referrer, `from_tenant` is stale or NULL. NULL fails closed. A stale tenant shows the old tenant a reference, but only when its target is also visible to them. A real store must maintain it through the object's history.
- **The authorizer now allows a co-routine read under a secret inner-view name.** This rests on the 128-bit secret prefix, as the base-table rule already did.
- **F1 residual:** a rejection and an over-budget result are still told apart, as intended. Whether the timing of a rejection reveals which check failed was not measured.
- **CPU fairness across many tenants.** `cpu.max` caps each tenant at 2 CPUs, but the global cap of 16 is above the node's 7 CPUs. With many tenants busy at once, each gets less than its cap. Only two tenants were measured.
- **The kill's own lateness.** Killed queries end 53 to 67 ms past the deadline: inside the 250 ms goal for a 200 ms deadline, but only because the margin is 30 ms. Under heavier node load this was not measured.
- **macOS:** only the kill applies; there are no memory or CPU limits. Production must run workers on Linux.
- **B6** is fixed by construction but was not stress-tested.
- **Red team B's `repro-b3` to `repro-b5`** build their own harness, which is a copy of the first construction running in process. Run unchanged, they still measure the first construction. The equivalent runs against workers are `run/fix/pair.sh`.

## Second fix round

Both red teams retested the worker construction (their "Retest after the fix round" subsections) and found seven new problems. This round fixes only those. Code in `experiments/query-security/`, raw outputs in `run/fix2/`. Laptop runs used `qs query` (a worker process per query); Linux runs used the Linux VM (7 CPUs, cgroup v2) as root, with red team B's own harness (`redteam-b/harness2/`) built against this code. The earlier constructions still run: `QS_LEGACY=1`, `QS_VIEWS=fix1` (with `QS_LAYOUT=rowid` at seed time, for the old layout), and `--exec inproc`.

### What changed

- **Row layout (N1).** `objects` is now a WITHOUT ROWID table whose primary key is `(tenant, kind_id, id, valid_from)`, plus an index `objects_tv (tenant, id, valid_from, valid_to)`. A tenant's rows sit together in the B-tree whatever order they were written in. Kind views read through the primary key with `INDEXED BY`, seeking `tenant IN (readable) AND kind_id = K`.
- **References (N3).** The `reference` view no longer reads `ref_owner`; nothing about ownership is stored. A reference row is shown when:
  - its referrer has a version valid at the query time in a readable tenant (the view starts from those rows and joins `refs` by `from_id`); and
  - its target has a valid version in a readable tenant, or is an offered object.
  The view is computed once per query (`CROSS JOIN` to fix the join order, `LIMIT -1` so it is not flattened into the outer query). References whose referrer is only offered to the actor, not readable, are no longer shown: a design choice that keeps the check to one direction.
- **Target check (N2).** Both target checks seek by `(tenant, id)` or by offered id, as of the query time, so a hidden target that is not offered is never looked up by id: its version history is not walked.
- **Read copy (B7).** A long-lived supervisor makes an immutable copy of the store every second (`VACUUM INTO`, about 50 ms for the 17 MB fixture) and points new queries at the newest copy (`immutable=1`: no locks, no WAL). A copy is deleted when no query uses it. A tenant query therefore never holds a lock or snapshot on the live store. Results carry "data as of <copy time>", and "now" in a query means that time. `QS_READ_COPY=0` turns it off.
- **Admission by tenant (B8).** The admission key is the top-level tenant where the actor holds its grant (for example `root/a`), not the actor. Per-tenant cap 4, global cap 16. A free slot goes to the waiting tenant with the fewest queries running, round-robin among equals. The queue holds 256 waiters and then rejects with `over budget: queue`. `QS_ADMIT=actor` restores the old key.
- **Memory outcome (B9).** After each query a pool worker's anonymous memory (from its cgroup's `memory.stat`) is checked; above 16 MB the worker is stopped and the next query gets a fresh one. A worker the kernel kills is always reported as `over budget: memory`.
- **Output (B10).** Workers stream one JSON line per row, without HTML escaping, and count the encoded bytes against the 1 MB cap. They stop with `over budget: bytes` at the cap. The supervisor reads lines through a buffer of the cap plus 4 kB and kills a worker that exceeds it.
- **Kill lateness (B5).**
  - The supervisor answers as soon as it has sent SIGKILL. It no longer waits for the process to be reaped, which took up to 58 ms for a worker in a CPU-throttled tenant.
  - Tenant `cpu.max` uses a 10 ms period, not 100 ms.
  - The supervisor moves itself into its own cgroup with `cpu.weight` 10000 against 100 for all workers together, as asked. It is on by default, but it was not shown to help (below).

### Results

| Finding | Reproduction after the fix | Before |
|---|---|---|
| N3 (high) | `repro-N3-refowner.sh`: alice sees 0 rows in modes v, g, gv; bob 0 (target 101 is in root/a, hidden from him) | alice saw bob's reference |
| N1 (medium) | `repro-N1-interleave.sh`: C50 10.4 ms, I50 11.2 ms. Curve below: flat | C50 13.7 ms, I50 35 ms |
| N2 (low–medium) | `repro-N2-target-history.sh`: 13.1 ms with 0 hidden target versions, 13.2 ms with 20,000. Control `run/fix2/n2-control.sh`: 20,000 extra versions of the target or of an unrelated hidden object both cost the same as none, within 1 ms | grew with the target's versions |
| B7 (high) | Their script, read copy on: WAL with alice's 4 slots busy: TRUNCATE 18 of 19, WAL 0.0 MB at the end, insert p99 0.68 ms, 0 failures. Rollback journal, alice busy: 15 of 267 inserts busy at busy_timeout 0 (the copy's own reads), 0 of 261 at 1 s with p99 56 ms | delete: 271 of 276 busy; WAL: TRUNCATE 1 of 19, +12.7 MB in 10 s |
| B8 (high) | `repro-b8`: 4 and 8 actors of one tenant: bob p99 13 and 16 ms, 0 failures. 48 actors: attacker gets `over:queue` 456 times, bob p99 28 ms, 0 failures, supervisor 22 MB | bob starved |
| B9 (medium) | `run/fix2/b9.sh`, pool: alice's 109 MB query ends `over budget: bytes` 56 of 56 times, 0 kernel kills. Without recycle (`QS_RECYCLE=0`): 43 bytes and 24 kills. Proc mode: bytes every time | kill every second run |
| B10 (medium) | `repro-b10`: supervisor peak 26 MB. `run/fix2/b10q.sh`: with `<` (no longer escaped) the 13 rows of 75 kB pass (under the cap); with `"` (escaped to 2 bytes) `over:bytes` 525 of 525; supervisor 26 and 27 MB; bob 0 failures | supervisor 203 MB |
| B5 residual | Their script: kill lateness max 31 ms (one tenant ×16), 11 ms (×32), 15 ms (8 actors). Eight real tenants ×4 (`run/fix2/b5-tenants.sh`): max 37–49 ms, p99 31–34 ms | max 94 ms; 8 tenants 74–162 ms |
| B1–B4, B6 | Unchanged: B1 every probe rejected; B2 0 busy; B3 bob p99 16–26 ms; B4 `over:bytes` with 0 OOM kills in pool and proc; B6 0 spurious interrupts (2 of 1,572 victim queries over time at a 10 ms deadline under load) | |
| F1–F3 | F1 every probe "query rejected"; F2 flat at 0.15–0.25 ms from 0 to 80,000 hidden rows; F3 0 rows | |

N1, the red team's interleaving curve, laptop, median of 15 runs of `qs query` in a worker process. alice's 50,000 `instance` rows are written interleaved with R hidden root/b rows of another kind per visible row (`run/fix2/n1-curve.sh`):

| Hidden rows per visible row | 0 | 0.25 | 0.5 | 1 | 3 |
|---|---|---|---|---|---|
| Before (rowid table), `count(*) WHERE node IS NULL` | 21.3 ms | 29.5 ms | 31.0 ms | 42.0 ms | 47.5 ms |
| After (tenant-clustered), the same | 20.7 ms | 19.0 ms | 18.4 ms | 18.6 ms | 19.2 ms |
| Before, `count(*)` | 12.2 ms | 16.5 ms | 22.1 ms | 29.5 ms | 34.0 ms |
| After, `count(*)` | 9.7 ms | 12.9 ms | 11.9 ms | 9.6 ms | 12.6 ms |

After the change the spread is noise; before, the time doubled.

B7, the mechanisms compared (`run/fix2/b7.sh`, `qs storehold`, Linux VM, pool workers). alice keeps 4 slots busy with deadline-length queries for 10 s. A writer inserts a 4 kB row every 20 ms with a PASSIVE checkpoint after each and a TRUNCATE every 25th:

| Journal, mechanism | Inserts failed | Insert p99 | WAL max / at end | bob p99 | Cost |
|---|---|---|---|---|---|
| delete, none | 465 of 466 | | | 15 ms | |
| delete, read copy | 22 of 463 (0 with busy_timeout 200 ms, p99 42 ms) | 1.2 ms | | 22 ms | copy p50 55 ms, max 85 ms, each second |
| delete, gate | 460 of 463 | | | 149 ms | |
| WAL, none | 0 | 0.45 ms | 12.2 / 12.2 MB; TRUNCATE 1 of 19 | 20 ms | |
| **WAL, read copy** | **0** | **1.4 ms** | **0.13 / 0.05 MB; TRUNCATE 18 of 19** | **25 ms** | **copy p50 46 ms, max 73 ms, each second** |
| WAL, gate | 0 | 1.5 ms | 1.4 / 0 MB | 157 ms | every second, admission stops until running queries finish (quiesce p50 146 ms, max 210 ms), then TRUNCATE |

**The mechanism that works is WAL plus the read copy.** The other candidates:

- **The gate** bounds the WAL but stalls every tenant for up to a deadline each period; bob's p99 goes from 20 to 157 ms.
- **A per-tenant budget of snapshot-held time** does not bound several tenants together: their snapshots overlap, and the store never gets a reader-free moment.
- **wal2 and BEGIN CONCURRENT** are not in modernc.org/sqlite (probed: `probes/wal2/`).
- **PASSIVE checkpoints alone** were already running in the "none" row: they copy pages but cannot reset the WAL while a reader holds an old snapshot. The WAL grew all the same.

The read copy's cost:

- **Copy time.** A full copy every period takes about 50 ms of one CPU per second for 17 MB, growing with the store.
- **Disk.** One to three copies of the store on disk.
- **Staleness.** Results are up to one period plus the copy time old, about 1.1 s.
- **Query cost.** bob's latency did not change measurably (p99 25 against 20 ms).

Cost of the N3 fix, the design's queries in the Linux VM (`run/fix2/wbench-linux.md`, SQLite time p50 in a pool worker):

| Query | First fix round's views | This round's views |
|---|---|---|
| Q1 | 0.14 ms | 0.36 ms |
| Q2 (references) | 0.75 ms | 26.7 ms (24.5 ms in mode gv) |
| Q3 (as-of) | 120 ms | 59 ms |

Both columns use the new layout. Q2 now costs about 25 ms because the reference view walks every version of the readable tenant's referrers once per query. That cost grows with the size of the reader's own history, not with other tenants'. Q3 halved because the kind view now seeks by tenant and kind in the primary key.

### What stays open

- **B5.** A kill lands up to about 50 ms late with 8 tenants saturating a 7-CPU node. That is inside the 250 ms goal for a 200 ms deadline, only because the margin is 30 ms.
  - The supervisor's `cpu.weight` made no measurable difference: max 104 and 162 ms with it, 74 and 98 ms without, before the other two changes. It is kept but not relied on.
  - What helped was answering at SIGKILL and the 10 ms `cpu.max` period.
  - A killed worker may take tens of ms to exit, and its slot's cgroup can briefly hold it and its replacement together.
  - With the global cap (16) above the CPU count (7), a ninth tenant waits about 100 ms for a slot even when it is fair.
- **The read copy does not scale as built.** Copying the whole store every second is fine at 17 MB and not at gigabytes. A real store needs one of:
  - an incremental copy (a replica that applies the WAL);
  - a reader that can be moved to a new snapshot without a reader-free moment (`sqlite3_snapshot_*`, compiled into modernc, untested here);
  - a store whose engine has no reader-held checkpoint (wal2, if a driver ships it).
  The finding stands for any design where tenant readers share the writer's file.
- **Staleness is now part of the query contract.** "now" is the copy's time, up to about 1.1 s old. A query cannot see its own tenant's write of the last second.
- **N3's cost** is about 25 ms per reference query on the fixture, and it grows with the readable tenants' version count. Indexing `refs` by `(to_id)` and checking the referrer second would help when the target is selective; that was not tried.
- **References with an only-offered referrer** are not shown.
- **Timing still not measured:**
  - B-tree depth, which reflects the whole table's size in coarse steps;
  - CPU and page-cache contention between tenants;
  - the length of the readable-tenant `IN` list.
- **macOS:** only the kill applies.
- **Red team B's harness counts the supervisor's `sup` cgroup as a tenant directory** in its "tenant dir max" figure.
- **An immediate `over budget: queue`** invites a client to retry in a hot loop. A real API should return a retry-after.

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
- **ADR 0022**, Consequences (after the fix round): add "Tenant queries do not run in the control plane's process. Each runs in a worker process that opens the store read-only, under operating-system limits (a cgroup v2 per worker: memory with no swap, CPU per tenant, a process count) and is killed at its deadline plus a small margin; admission caps concurrent queries per tenant and in total. In-process limits (SQLite's heap limit, `sqlite3_interrupt`) stay as the graceful first line, not the bound: the heap limit is per process and one function call never checks the interrupt. Killing a worker releases its read lock or WAL snapshot, so the kill also bounds how long a query can hold back writers and checkpoints."
- **ADR 0022 or design.md**, the per-kind views: add "A tenant's views reach rows only through an index seek on the tenant (and offered objects by id), so a query never visits another tenant's rows and its cost does not depend on them; references are visible only when both ends are."
- **ADR 0012**: add "Every failed tenant statement gets one message with a reference; the detail is logged on the server only."
- **ADR 0002**, "An as-of query uses the schema of its time": confirmed as built; add "The query layer resolves the kinds at the as-of time and the rights at the present time, and refuses a context tenant the actor cannot read now with the same message as a tenant that does not exist."
- **design.md, "SQL surface"** (open question): replace "and whether the tenant filter is enforced by generated per-kind views over a restricted subset of SELECT" with "The tenant filter is enforced by generated per-kind views, behind a restricted subset of SELECT compiled by the server (spike: docs/research/spike-query-security.md)."
- **design.md, "Tenant code in the control plane"**: add that tenant SQL is tenant code and runs out of process, like WASM controllers: workers on Linux, a long-lived pool per tenant (about 0.1 ms per query) or a process per query (about 4 ms) where a fresh address space per query is worth it.
- **ADR 0022**, Consequences (second fix round): add "Tenant queries run in worker processes outside the control plane, against a read-only copy of the store that the store refreshes on its own schedule, never against the writer's file; a result names the time its data is from. Admission is per tenant (the tenant an actor acts for, not the actor), with a per-tenant cap, a global cap and a queue that serves the waiting tenant with the fewest running queries first."
- **ADR 0012**, Consequences: add "Physical rows are clustered by tenant: the tenant is the leading column of the objects table's primary key, so a tenant's query reads only its own pages and its cost is independent of other tenants' rows and write patterns. Nothing derived about ownership is stored beside a row; the visibility of a reference is computed from both ends' own versions at the query's time."
- **ADR 0009** (storage engine and driver): add "Under WAL, a reader holding a snapshot blocks every checkpoint from resetting the WAL; the driver offers neither wal2 nor BEGIN CONCURRENT, so the store must keep tenant readers off its own file (a periodically refreshed read copy, or a replica) rather than rely on reader-free moments."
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

Raw outputs of the builder's runs: `experiments/query-security/run/bench-budget.md`, `run/bench-overhead.md`; the fix round's in `run/fix/`.

Fix round, on a Linux machine with cgroup v2, as root (cgroup writes):

```sh
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build -o qs-linux .   # on the laptop
mkdir -p /tmp/qs-fix && cp qs-linux /tmp/qs-fix/qs && cp run/qs.db /tmp/qs-fix/qs.db
cd /tmp/qs-fix && QS_DB=$PWD/qs.db ./qs wbench -n 20           # worker cost; QS_CG_METHOD=systemd for systemd-run
bash <track>/run/fix/pair.sh                                    # B3, B4, B5 for inproc, pool, proc
bash <track>/run/fix/mem.sh; bash <track>/run/fix/mem2.sh       # cgroup memory kill and peaks
bash <track>/run/fix/ckpt.sh                                    # B2: delete journal and WAL, in process and worker
```

Second fix round, Linux as root, with binaries in `/tmp/qs-fix2/`: `qs` (this code) and `harness2` (red team B's `zz_rtb.go` built together with this code's `.go` files):

```sh
bash <track>/run/fix2/rtb-all.sh        # red team B's b3 to b10 with their harness; SCRIPTS=... selects
bash <track>/run/fix2/b5-tenants.sh     # kill lateness with eight real tenants
bash <track>/run/fix2/b7.sh             # B7: journals x mechanisms (none, copy, gate)
bash <track>/run/fix2/b9.sh; bash <track>/run/fix2/b10q.sh
```

Laptop: `run/fix2/n1-curve.sh <label>` (N1 curve; seed with `QS_LAYOUT=rowid` for the before row) and `run/fix2/n2-control.sh`.
