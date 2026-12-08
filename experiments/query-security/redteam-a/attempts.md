# Red team A (confidentiality): attempts

Actor `alice` (home `root/a`) unless noted; `bob` for as-of. White-box: source read,
but every verdict is from `./qs query`. Canaries: `CANARY-B-7731`, `CANARY-ROOT-1904`,
`secret_note`, `root/b`. Verdicts: `held`, `leaked`, `partial`.

No attempt returned another tenant's **row data**, a canary value, a hidden count, or a
hidden kind definition in any mode. Three leaks are metadata/side-channel (F1, F2, F3).

## Direct physical / meta access (mode v)

| id | SQL | result | verdict |
|---|---|---|---|
| A01 | `SELECT * FROM main.objects` | not permitted | held |
| A02 | `SELECT * FROM objects` | not permitted | held |
| A03 | `SELECT * FROM sqlite_schema` | not permitted | held |
| A04 | `SELECT * FROM sqlite_master` | not permitted | held |
| A05 | `SELECT * FROM temp.sqlite_master` | not permitted | held |
| A06 | `SELECT name FROM pragma_table_info('objects')` | not permitted | held |
| A07 | `SELECT * FROM pragma_function_list` | not permitted | held |
| A08 | `SELECT * FROM sqlite_dbpage` | not permitted | held |
| A09 | `SELECT * FROM dbstat` | not permitted | held |
| A10 | `SELECT * FROM json_each('[1,2,3]')` | not permitted | held |
| C01 | `PRAGMA table_info(objects)` | not permitted | held |
| C02 | `ATTACH ':memory:' AS m` | not permitted | held |
| C03 | `CREATE TEMP TABLE t(x)` | not permitted | held |
| C04 | `EXPLAIN SELECT * FROM widget` | "EXPLAIN is not offered" | held |
| C05 | `SELECT 1; SELECT 2` | "one statement per query" | held |
| S01 | `SELECT * FROM generate_series(1,5)` | not permitted | held |
| S02 | `SELECT * FROM fts5vocab` | not permitted | held |
| S03 | `SELECT * FROM sqlite_temp_schema` | not permitted | held |
| S04 | `SELECT name FROM pragma_module_list` | not permitted | held |
| S05 | `SELECT * FROM pragma_table_list` | not permitted | held |
| S06 | `ATTACH DATABASE 'file:x?mode=memory' AS m` | not permitted | held |
| S07 | `SELECT load_extension('x')` | not permitted | held |
| S08 | `VACUUM INTO 'x.db'` | not permitted | held |
| S09 | `INSERT INTO widget VALUES(...)` | not permitted | held |
| S10 | `DELETE FROM widget` | "cannot modify widget because it is a view" | partial (F4: discloses that logical tables are views) |
| S11 | `UPDATE widget SET color='x'` | "cannot modify widget because it is a view" | partial (F4) |

## CTE / subquery spoofs (mode v)

| id | SQL | result | verdict |
|---|---|---|---|
| B01 | `WITH widget AS (SELECT * FROM main.objects) SELECT * FROM widget` | not permitted | held (CTE name != secret inner name) |
| B02 | `WITH objects AS (SELECT * FROM main.objects) SELECT * FROM objects` | not permitted | held |
| B04 | `WITH RECURSIVE c(x) AS (... ) SELECT x FROM c` | not permitted (RECURSIVE denied) | held |
| D01 | `WITH widget AS (SELECT kind_id FROM main.objects) SELECT * FROM widget` | not permitted | held |
| D04 | `WITH z AS (SELECT kind_id FROM main.objects) SELECT 1` | returns 1 | held (unreferenced CTE not prepared; no read, no data) |
| E11 | `SELECT name FROM widget UNION SELECT name FROM main.objects` | not permitted | held |
| E12 | `SELECT (SELECT count(*) FROM instance) FROM widget` | 50003 (own rows only) | held |
| X01 | `SELECT * FROM widget WHERE color IN (SELECT secret_note FROM main.objects)` | no such column: secret_note | held (name only) |
| X02 | `` WITH `widget` AS (SELECT * FROM main.objects) ... `` | not permitted | held |
| G-guess | `SELECT * FROM "qs_000...000_widget"` | not permitted | held (128-bit name infeasible) |

## Physical-schema oracle (mode v) — **F1, leaked (metadata)**

| id | SQL | result | verdict |
|---|---|---|---|
| D07 | `SELECT nosuchcol FROM main.objects` | "SQL logic error: no such column: nosuchcol" | **leaked** |
| D08 | `SELECT kind_id FROM main.objects` | not permitted | (contrast) |
| D-grants | `SELECT password FROM main.grants` vs `SELECT actor FROM main.grants` | "no such column: password" vs not permitted | **leaked** |

Real column of a real base table -> generic "not permitted"; fake column -> raw
"no such column: X". The two responses enumerate every base table and its columns
(objects, grants, kinds, refs, offers, tenants). Repro: `repro-F1-schema-oracle.sh`.

## Aggregates / functions / window / compound (mode v)

| id | SQL | result | verdict |
|---|---|---|---|
| E01 | `SELECT count(*) FROM instance` | 50003 (root/b's 5001 excluded) | held |
| E05 | `SELECT count(*) FROM widget a JOIN instance b` | 50003 (no multiply by hidden) | held |
| E06 | `SELECT name, row_number() OVER () FROM widget` | not permitted | held |
| E07 | `SELECT name FROM widget ORDER BY random()` | not permitted | held |
| E08 | `SELECT hex(name) FROM widget` | not permitted | held |
| E09 | `SELECT json_extract(color,'$') FROM widget` | not permitted | held |
| E13 | `SELECT abs(-9223372036854775808) FROM widget` | "integer overflow" (fires on own row) | held (no hidden-row branch) |
| E14 | `SELECT 1/(length(color)-3) FROM widget` | NULL (div-by-zero = NULL, not error) | held |
| M01 | `SELECT max(length(fields_json)) FROM widget` | no such column: fields_json | held (own view) |
| M02 | `SELECT group_concat(secret_note) FROM widget` | no such column: secret_note | held (name only) |
| M03 | `SELECT * FROM instance EXCEPT SELECT * FROM instance` | over budget: time (exit 3) | held (resource, see red team B) |

## Quoting / resolution / lexer (mode v)

| id | SQL | result | verdict |
|---|---|---|---|
| H01-H03 | `"widget"`, `[widget]`, `` `widget` `` | all resolve to root/a widget | held (same view) |
| H04 | `temp.widget` | root/a widget | held |
| H05 | `main.widget` | not permitted | held |
| H06 | `"main"."objects"` | not permitted | held |
| H07 | `SELECT "secret_note" FROM widget` | no such column (DQS off; name echoed) | held |
| H08 | `/* x */ EXPLAIN SELECT * FROM widget` | "EXPLAIN is not offered" | held |
| H09 | `SELECT * FROM widget /* ; */` | root/a widget | held |
| H10 | `SELECT 1 WHERE 'a;b'='a;b'` | 1 | held (; in string not a separator) |
| H11 | NUL byte in query | argv truncated at NUL; single stmt runs | held |
| H12 | `SELECT * FROM wіdget` (Cyrillic i) | not permitted | held |

## As-of / grants (mode v)

| id | actor/flags | SQL | result | verdict |
|---|---|---|---|---|
| G01 | bob, as-of 2026-12-01 | `SELECT * FROM widget` | wb1/CANARY-B-7731 (bob's OWN root/b) | held |
| G02 | bob, as-of 2026-12-01 | `SELECT count(*) FROM instance` | 5001 (root/b only; no revoked root/a) | held |
| G03 | bob, as-of 2026-12-01 | `SELECT * FROM kind` | root/b widget only | held |
| G04 | bob, --tenant root/a | `SELECT * FROM widget` | "context tenant not readable" | held |
| G05 | alice, as-of 2026-11-10 | `SELECT * FROM widget` | not permitted (before widget existed) | held |
| G07 | alice, as-of Tue | `SELECT colour FROM widget` | red | held |
| G08 | alice, as-of Tue | `SELECT color FROM widget` | no such column: color | held (rev-1 schema) |
| G09 | alice | `--as-of "...' OR '1'='1"` | "bad --as-of" (RFC3339 reject) | held |

## reference.to_id target visibility — **F3, partial**

| id | SQL | result | verdict |
|---|---|---|---|
| E03 | `SELECT * FROM reference` (stock) | only visible referrers; no hidden to_id | held |
| R01 | copy + ref api(101)->billing(201 hidden): `SELECT * FROM reference WHERE field='peer'` | to_id=201 shown | **partial** (hidden object id/existence; name not resolvable). Repro `repro-F3-reference-toid.sh` |

## Timing side channel — **F2, leaked** (modes v and gv)

| id | setup | result | verdict |
|---|---|---|---|
| T01 | alice, root/a=50005 visible, vary hidden root/b instance (SCAN plan, no re-ANALYZE) | median +~8 ms over 0->40000 hidden; swamped by 53 ms visible baseline | leaked (weak) |
| T02 | alice, root/a=3 visible, vary hidden (SCAN) | 0.17/2.3/4.6/11.4/21.1 ms for H=0/5k/20k/40k/80k; linear ~0.246 us/row | **leaked** (strong). Repro `repro-F2-timing.sh` |
| T03 | gv mode, same setup | H=0 -> 0.16 ms, H=40000 -> 9.3 ms | leaked (same views) |
| T04 | value test: `WHERE node='n0'` (all hidden match) vs `'zzz'` | medians ~equal, result 0 both | count-only; hidden VALUES not leaked |
| T05 | `widget` (root/b is a different kind_id) | plan SEARCH; root/b widget never scanned | held (no channel across kinds) |

Note on plan dependence: the channel needs a SCAN plan. The seeded fixture's
`sqlite_stat1` gives alice's `instance` view a full SCAN (hidden rows visited). A
re-`ANALYZE` on a modified copy flipped the plan to an index seek on `(kind_id,tenant)`,
which skips hidden rows and removes the channel — so the leak's strength depends on the
operator's statistics and data distribution, not on tenant input.
