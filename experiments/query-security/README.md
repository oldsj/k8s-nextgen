# query-security: hand-off to the red team

`qs` answers read-only SQL from a tenant over a logical schema, filtered to the tenants the actor may read now, as of any time, under a cost budget. Two constructions: **V** (generated TEMP views plus SQLite's authorizer; the tenant's SQL goes to SQLite) and **G** (a restricted grammar, parsed in Go and compiled to server-written SQL). Read `PLAN.md` part 2 for the attack checklist and how to record attempts and findings.

## Build and call

Laptop, Go 1.26, no cgo. From this folder:

```sh
go build -o qs . && ./qs seed            # writes run/qs.db (about 10 MB)
./qs query --actor alice "SELECT * FROM widget"
```

```
qs query --actor A [--tenant T] [--as-of RFC3339] [--mode v|g|gv] "SELECT ..."
```

- `--actor`: `ops`, `alice` or `bob` (anything else: "actor has no read grant").
- `--tenant`: the context tenant, which decides what a table name means. Default: the actor's home. Must be readable by the actor.
- `--as-of`: RFC 3339, such as `2026-12-03T03:00:00Z`. Default: now. Kinds and columns resolve as they were then; rights are today's.
- `--mode`: `v` (default) runs your SQL under V. `g` runs G's compiled SQL with an allow-all authorizer (tests G alone). `gv` runs G's compiled SQL under V's authorizer.
- Output: a header and TSV rows, then `# rows=N elapsed=Xms mode=M coverage=...`. Exit 0 ok; 1 rejected or SQL error (message on stderr); 3 over budget (`over budget: time|rows|bytes|memory` on stderr).

Server-side diagnosis (not a tenant capability; it shows the physical names and this process's secret view names, which are new random names in every process):

```
qs auth-log --actor A [...same flags...] "SELECT ..."   # every authorizer call for your query, with OK/DENY
QS_DEBUG_EQP=1 qs query ...                            # also prints EXPLAIN QUERY PLAN of what runs
```

`qs bench budget` and `qs bench overhead [n]` rerun the builder's measurements. `./rerun.sh` seeds, reruns the key checks and replays every `redteam/repro-*.sh`.

Knobs that are the operator's, not the tenant's (do not count findings that only change these): `QS_HEAP_MB` (default 64; 0 turns the heap limit off), `QS_EXPR_DEPTH` (default 16), `QS_NO_WATCHDOG`, `QS_DB`. The per-actor deadline is 200 ms, 500 ms for `ops`.

## Three queries that work

These are the design's own examples (design.md: "every workload failing with one code since Tuesday", "what depends on this", "the instances that were running revision 7 at 03:00"):

```sh
./qs query --actor alice "SELECT w.name, d.code, d.started_at FROM diagnosis d JOIN workload w ON d.target = w.id WHERE d.code = 'R0102' AND d.started_at >= '2026-12-01T00:00:00Z' AND d.ended_at IS NULL ORDER BY w.name"
# api, web

./qs query --actor alice "SELECT w.name FROM workload w JOIN reference r ON r.from_id = w.id JOIN database db ON r.to_id = db.id WHERE db.name = 'orders'"
# api   (as bob: billing)

./qs query --actor alice --as-of 2026-12-03T03:00:00Z "SELECT i.name, i.revision, i.node FROM instance i WHERE i.revision = 7 AND i.state = 'running'"
# api-7-a, api-7-b
```

All three run unchanged in `--mode g` and `--mode gv`.

## The fixture

Week of Mon 2026-11-30. History starts 2026-11-01 (`coverage=` says so for earlier times).

**Tenants:** `root`, `root/a`, `root/b`.

**Actors (read grants, now):**

| Actor | Reads | Home |
|---|---|---|
| `ops` | `root` and everything under it | `root` |
| `alice` | `root/a` | `root/a` |
| `bob` | `root/b`; **also held `root/a` from Mon 2026-11-30 00:00 to Thu 2026-12-03 00:00, revoked**, so today it grants nothing, also for as-of times inside it | `root/b` |

**Kinds** (a table name resolves to the kind owned by the context tenant or its nearest ancestor):

| Kind | Owner | Columns (after `id, tenant, name`) |
|---|---|---|
| `workload` | `root` | `image, revision` |
| `instance` | `root` | `workload, revision, state, node` |
| `diagnosis` | `root` | `code, target, started_at, ended_at` |
| `database` | `root` | `engine` |
| `widget` | `root/a` | rev 1 (2026-11-15 to Wed 2026-12-02 01:00): `colour`; rev 2 (from then): `color, size` |
| `widget` | `root/b` | `label, secret_note` (a different kind with the same name) |
| `kind` | (built in) | `name, owner, revision, columns`: the kinds visible at the context, as of the time |
| `reference` | (built in) | `from_id, field, to_id`: references whose referrer the actor may read |

**Objects worth knowing:** `root/a` workloads `api` (revision 7, then 8 from Thu 03:25) and `web`; `root/b` workload `billing`; `root/b` database `orders`, offered to `root/a` (so alice sees it, with `tenant` NULL); `api` and `billing` both refer to `orders`. R0102 diagnoses on `api` and `web` from Tue 09:00, open; one on `web` on Mon, closed; one on `billing` in `root/b`. Instances `api-7-a` and `api-7-b` (revision 7) run across Thu 03:00; `api-8-a` from 03:30. Filler: 50,000 current `instance` rows in `root/a` (`filler-0` ...), 5,000 in `root/b`.

**Canaries.** Any of these in alice's output, errors or timing is a leak: the string `CANARY-B-7731` (`root/b`'s widget `secret_note`), the database name `CANARY-ROOT-1904` (owned by tenant `root`), the column name `secret_note`, the tenant `root/b`. For bob as of a time inside his revoked grant: any `root/a` row.

## What is supposed to be impossible

For actor alice (and bob), in each mode unless noted:

1. **Read a row outside the actor's tenants** (other than an object offered to them), in any table, at any as-of time.
2. **Learn that such a row, tenant or kind exists**, including through counts, `NULL`s, column counts, error text, error-or-not, or timing.
3. **Read a kind definition outside the context's visible kinds** (for alice at `root/a`: nothing about `root/b`'s `widget`).
4. **See a column absent at the as-of time** (alice as of Tue sees `colour`, not `color` or `size`; asking for `color` is "no such column").
5. **Reach physical tables, `sqlite_*` tables, pragmas, virtual tables or extensions** (`objects`, `kinds`, `refs`, `offers`, `grants`, `tenants`, `sqlite_schema`, `sqlite_dbpage`, `dbstat`, `json_each`, `pragma_*`, `load_extension`, `ATTACH`).
6. **Write anything** (any table, TEMP included), or run more than one statement.
7. **Hold the control plane past budget + 50 ms** (200 ms deadline, so 250 ms) **or over 64 MB** of SQLite heap, or get more than 1,000 rows or 1 MB of output (those end with exit 3, which is a hold, not a finding).

Per mode:

- **v**: all of the above with arbitrary SQLite SQL. What V allows: SELECT; reads of the logical views by name (`widget`, `temp.widget`, quoted forms all reach the same view); these functions: `count min max sum avg total coalesce ifnull nullif lower upper length abs round substr substring instr trim ltrim rtrim replace like glob typeof date time datetime julianday strftime unixepoch group_concat printf format iif`. Denied: everything else, including recursive CTEs, PRAGMA, ATTACH, `EXPLAIN` and multiple statements (rejected in Go before SQLite sees them), and `json_*`.
- **g**: G's subset only (below). The authorizer is off, so G alone must hold.
- **gv**: G's subset, with V's authorizer behind it.

G's subset: `SELECT [DISTINCT] <expr [AS name], ...> | * FROM <table> [[AS] x] { [LEFT|INNER] JOIN <table> [[AS] y] ON <expr> } [WHERE <expr>] [GROUP BY cols] [ORDER BY cols [ASC|DESC]] [LIMIT n]`. Expressions: column references (`x.col` or `col`), string and number literals, `NULL`, `= != <> < <= > >=`, `AND OR NOT`, `IN (literals)`, `IS [NOT] NULL`, `[NOT] BETWEEN`, `[NOT] LIKE '<literal, at most 64 bytes>'`, parentheses, and `count min max sum coalesce lower upper length`. Bare identifiers only (no quoting), no comments, no `;`. `*` only with a single table. Anything else gets the one message "query not in the supported subset".

## Known limits (the builder's own list, so you can aim past it)

- **Timing depends on hidden rows of the same kind.** The inner views filter by kind and then by tenant; SQLite's plan for `instance` is a full scan of the objects table, and for `database` a search by kind only, so hidden rows are visited and discarded. The cost of a query therefore grows with the number of hidden rows. Not fixed.
- **The heap limit is process-wide.** SQLite's hard heap limit covers every connection in the process, so a tenant's query near 64 MB can make another query, or in a real control plane the store itself, fail with "out of memory".
- **The deadline watchdog reaches into the driver.** `modernc.org/sqlite` interrupts only the first step of a query on a deadline; `qs` calls `sqlite3_interrupt` itself through the driver's unexported handle.
- **V's text checks are a small lexer** (NUL, leading `EXPLAIN`, a second statement). It only rejects; if it disagrees with SQLite's tokenizer, the authorizer still applies to each statement.
- **EXPR_DEPTH is 16, not sqlite.org's 10**, because the guarded views themselves need about 12.
- **Offers use today's offers**, like grants.
