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
- **Driver:** `modernc.org/sqlite` v1.64.0 (pure Go, SQLite 3.53.x; see the driver section). Comparison driver: `github.com/ncruces/go-sqlite3` v0.32.0 (SQLite 3.51.3 compiled to WASM, run by wazero, no cgo), compiled and run only for the driver probes.
- **Binary:** `qs` with `seed`, `query`, `bench`, `auth-log`.
- **Fixture:** see `experiments/query-security/README.md`.

## Constructions compared

(filled below as built)

## Attack table

*Red team fills this section.*

### Findings and retests

*Red team fills this section.*

## Budget measurements

(filled below)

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

Neither driver gives a VM-step budget; both give interrupt on a timer, which is what the budget uses. The heap gap in modernc closes with one `lib` call at start-up; `sqlite_dbpage` is closed by V's authorizer (it denies every table that is not one of its views) and by G (it never emits a table name the tenant wrote). So the constructions do not need ncruces, and the spike stays on modernc. ncruces would be the safer default build (no raw page access, NOMEM surfaced, a per-connection memory cap), at the cost of the panic on NOMEM and running SQLite in an interpreter/compiler (wazero).

## The recommended first subset

(filled below)

## What could not be verified

(filled below)

## What this means for the ADRs

(filled below)

## How to rerun

(filled below)
