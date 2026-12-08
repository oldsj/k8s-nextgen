# Group 2: choices left for the owner

Each choice below is the `## Open` bullet at the end of the named ADR. The evidence links are to the results notes in `docs/research/`. After them: answers research notes recommend but nobody has decided, evidence that bears on ADRs updated by group 1, and evidence that could not be reconciled.

## Open choices

### ADR 0001: the bootstrap and the kind that describes kinds

- **Choice.** What the first log entry writes, and how the kind that describes kinds changes from one release to the next. Decided already: that kind is checked by code compiled into the server and changes only with a release (held under attack, P0107, [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md), round 2 verification break 5).
- **A three-object genesis entry.** The kind that describes kinds, the tenant kind and the root tenant are written by one entry checked by code; every other core kind is the seed changeset, planned and admitted. A bug in the seed is a rejected plan. Cost: a second write path that runs once per cluster and needs tests of its own. Recommended by research, not decided ([store-evolution.md](../../docs/research/store-evolution.md), section 1).
- **The whole seed written by the bootstrap.** Simpler. Cost: a bug in the seed is a corrupt store.
- **How the kind that describes kinds changes.** Recommended by research, not decided: it only gains constructs, usable once their release is finalized, and never loses one, so today's code reads every past kind revision. Cost: dead constructs stay readable for ever, and a new construct waits a full upgrade.

### ADR 0002: outcomes for shape-only rewrites

- **Choice.** Whether a migration's rewrite of an object that changes nothing that runs gets an outcome.
- **Record one** (built): converged at commit as a shape-only rewrite. The migration appears on each tenant's list of changes, but a failing workload shows as converged for its migrated revision. Evidence: [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md), round 2 decision 8.
- **Record none.** History and the warning on the next apply are the only trace.
- Related, already open in ADR 0004 (group 1): whether tenants whose objects a kind migration rewrites must approve it. ADR 0002 now points there instead of repeating it.

### ADR 0009: where tenant queries read

- **Choice.** Forced: tenant queries never read the writer's file, and each result names the time its data is from. A long reader grew the write-ahead log to 16.7 GB with a 66 s apply stall; a reader cap alone 16.4 GB; cap plus a 60 s gate 3.24 GB, still over the 1 GB target ([spike-store.md](../../docs/research/spike-store.md), B4). A whole-store copy refreshed every second stops keeping up at about 0.2 to 0.3 GB ([spike-query-security.md](../../docs/research/spike-query-security.md), red team B finding B11).
- **A follower.** No copy. Cost: a long reader there holds back that follower's checkpoints the same way, and a one-member installation has no follower. Not measured (B4 put readers on the leader only).
- **A snapshot reader on the same file** (`sqlite3_snapshot_open`), moved forward without a moment free of readers. No copy, fresh data. Cost: untested; each running query still holds back checkpoints.
- **A second database on each member, applied from the same log.** Full isolation. Cost: doubles the apply loop's disk writes, which B1 shows are the expensive part (about 40 to 50 KB per 1.1 KB decision per member).

### ADR 0009: which SQLite driver

- **Choice.** Which driver ships.
- **`modernc.org/sqlite` (pure Go).** One static binary that cross-compiles. Same commit latency as C (B1 single member p99 within run-to-run variance). Costs: frees a reader's page cache about ten times more slowly (29 to 31 ms against 3 to 10 ms for 300 MiB; 1.3 ms either way with a memory map); heap limit not enforced unless memory accounting is turned on before the first open; takes the progress-handler slot; `sqlite_dbpage` compiled in; deadline only on a query's first step. Evidence: [spike-store.md](../../docs/research/spike-store.md) ("Drivers", "Side finding"), [spike-query-security.md](../../docs/research/spike-query-security.md) ("Driver finding").
- **`mattn/go-sqlite3` (cgo).** Faster cache frees. Cost: a C toolchain in every build and every cross-compile.
- **`ncruces/go-sqlite3` (WASM).** Safer defaults (memory accounting on, no raw page access, 256 MB per connection). Costs: turns out-of-memory into a Go panic; probed only, never run under load.

### ADR 0012: clustering tables by tenant

- **Choice.** Whether tables tenants query directly are `WITHOUT ROWID` with the tenant leading the primary key.
- **Cluster.** A tenant's query time stops depending on other tenants' rows in that table (+28% warm and +68% cold falls to +5 to 8%). Costs: about a third of the write rate on those tables, moving an object between tenants 6 times slower, scans across tenants 1.2 times slower; totals that show elsewhere (file size, write latency, WAL growth) are not hidden. Evidence: [spike-store.md](../../docs/research/spike-store.md), "Tenant-leading clustering". The query red team lists tenant-clustered storage among what the real build must have ([spike-query-security.md](../../docs/research/spike-query-security.md), red team A final retest, item 5).
- **Do not cluster.** Full write rate. Cost: the page-locality timing channel (finding N1) stays open.
- Decision tables are not clustered either way.

### ADR 0012: above about 1,000 tenant-defined kinds

- **Choice.** Forced: no per-kind SQLite views, tables named by id, and a budget on schema objects per database file enforced at admission. Every schema change costs every other connection a full reparse: 72 ms at 1,000 kinds, 778 ms at 5,000 (6.2 s each with eight readers at once), plus 32 MiB of parsed schema per connection; `ALTER TABLE ADD COLUMN` costs the apply loop 0.8 s at 5,000 kinds. Evidence: [spike-store.md](../../docs/research/spike-store.md), "Independent verification of the layout comparison".
- **More database files, one per group of tenants.** Each keeps its schema small. Cost: a changeset that spans files is not one transaction (SQLite does not commit attached databases atomically together), and kind changes reach every tenant that sees the kind.
- **One generic table for tenant kinds, JSONB with a shared index table `idx(kind, field, v, id)`.** Constant schema; 7 to 16 ms per 1,000 inserts at 5,000 kinds. Costs: scans 2.6 times slower; the query layer rewrites filters into joins with the index table.
- What decides it: kinds per store and the rate of kind changes, measured with a production-sized reader pool.

### ADR 0012: how far back an offer reaches

- **Choice.** Forced: an offer checks that each revision it returns belongs to the offering tenant. An id-wide offer let the recipient read, as of past times, revisions owned by a third tenant before a move and by an unrelated object before the id was reused (finding N4, high). Evidence: [spike-query-security.md](../../docs/research/spike-query-security.md), red team A final retest.
- **Only the time the offer stood.** The recipient sees nothing from before the offer. Cost: it cannot see how the object got where it is.
- **The object's whole history under the offering tenant.** Cost: shares the offerer's past without a separate grant.

### ADR 0022: workers, grants and tenant code

- **What a role contains** and **delegation**: unchanged open items.
- **A process per query or a pool per tenant.** Process: a fresh address space per query, about 4 ms on Linux, kills up to 92 ms past the deadline. Pool: about 0.1 ms, kills 31 to 49 ms late with 8 tenants at their cap, but idle workers must be retired and their snapshots released (128 idle workers held 429 MB; idle workers kept deleted copies open), and a dying worker and its replacement briefly share one slot's memory limit. Evidence: [spike-query-security.md](../../docs/research/spike-query-security.md), red team B final retest (B5, B12, B15).
- **How grants are resolved for a query.** From the live store at query start: no revocation delay, but a read against the writer's state per query. From the data the query reads: queries stay off the writer, and the revocation bound is that data's lag (281 to 997 ms with a copy refreshed every second, finding N7).
- **Whether tenant controllers and derivations run out of process.** Recommended by research, not decided: WASM modules in a host process per tenant with fuel and a cgroup, CEL in process with four limits ([tenant-code-and-secrets.md](../../docs/research/tenant-code-and-secrets.md), section 1).
- Not choices but unsolved, written into 0022's Consequences: short queries wait behind deadline-length ones (B14); the supervisor's CPU is charged to no tenant (B10, B15).

## Recommended by research, not decided

These bear on the six ADRs but were not written into them as decisions.

- **Kind bootstrap** ([store-evolution.md](../../docs/research/store-evolution.md), section 1): see ADR 0001 above. Also: every field has a stable identity separate from its name, never reused (section 1 item 3, and [state-model-prior-art.md](../../docs/research/state-model-prior-art.md), Record Layer and Dolt). ADR 0002 says only that a renamed field keeps its change effect.
- **Derivation limits** ([store-evolution.md](../../docs/research/store-evolution.md), section 2): a derivation declares the kinds it reads and writes, reads declared objects only, runs once per plan in an acyclic order, and the number and size of derived objects are counted in the plan and charged to the changeset's tenant (ADR 0022).
- **History retention** ([store-evolution.md](../../docs/research/store-evolution.md), section 3): a retention class per kind, and a kind declaring which decisions are kept in full and which as series or rolled up (ADR 0003); snapshots carry only the hot window and the file uses incremental auto-vacuum (ADR 0009). Benchmark B6 ran without the archive tier, so its file-growth result is an upper bound only if the archive writer is left out of the first build.
- **Redaction** ([store-evolution.md](../../docs/research/store-evolution.md), section 4): erasable fields encrypted before they enter a log entry, so destroying a key reaches the Raft log, snapshots and backups (ADR 0009).
- **Restore generations** ([store-evolution.md](../../docs/research/store-evolution.md), section 5): the recovery generation in every revision and in the log entry format, and a restore that re-applies redactions (ADR 0009). ADR 0009 already says a restore starts a new recovery generation.
- **Tenant code in the control plane** ([tenant-code-and-secrets.md](../../docs/research/tenant-code-and-secrets.md), section 1): see ADR 0022 above. Tenant SQL out of process is decided, from the query spike's evidence, not from this recommendation.
- **From prior art** ([state-model-prior-art.md](../../docs/research/state-model-prior-art.md)): list and map fields replicate as element changes, with reference counts per element (ADR 0009's log entry; OVSDB's whole-set entries made a test database two orders of magnitude larger); old kind revisions stay readable as long as history uses them, and historical answers flag rows that break constraints added since (ADR 0002, from Datomic); one default per surface for a query that spans a migration (ADR 0002, from Dolt); a migration's plan lists the subscriptions it affects (ADR 0002); each decision records the controller's version, and it is stated whether a controller's batch commits as one unit (ADR 0003, from Borg and Omega); a node agent's subscription is keyed by an indexed identity and changes its filter incrementally (ADR 0012, from OVN).

## Evidence for ADRs updated by group 1

- **ADR 0020, Open (fix B or fix C).** Fix C "fits only if benchmark B3 shows realistic backfills fit in one entry". B3: 150,000 objects in one 143 MB entry held decision p99 at 6.9 s; chunks behind a switch held it at 534 ms; 3,000 objects in one entry took 182 ms. So a backfill of a large kind does not fit one entry without a multi-second stall, which favors fix B ([spike-store.md](../../docs/research/spike-store.md), B3).
- **ADR 0027.** During a chunked migration, admission holds new writes to the migrating kind until the switch (0.7 s at 500 decisions a second); requests are not rejected. ADRs 0002 and 0009 now say this; 0027 does not. Suggested sentence from the note: "During a chunked migration of a kind, admission holds new writes to that kind for the switch; requests are not rejected."
- **ADR 0028.** ADR 0002 now says a migration reaches subscribers as ordinary changes in log order, so a migration is not a reset cause; 0028's list of reset causes is consistent and needs no change.

## Evidence that could not be reconciled

- **B1's p99 range.** spike-store.md's verdict table gives 273 to 474 ms; its "B1 verdict" paragraph says 295 to 474 ms. The supervisor's log uses 273 to 474; the ADR uses that.
- **Lists and maps.** spike-store.md's "What this means for the ADRs" proposes child tables for lists and maps; its own layout section measures and recommends the hybrid (JSON columns, physical child tables only for collections used as selectors). ADR 0012 follows the measurement.
- **Checkpoints on the apply path.** The tuned harness still lets the writer checkpoint past 16 MiB inside a commit, and the B1 investigator's interim word (supervisor's log, not yet in the note) is that the stalls contained apply-path checkpoints. ADR 0009 says checkpoint work stays off the apply loop "wherever it can" and does not claim it can leave entirely.
- **Who verified what.** The layout comparison and the query spike were independently verified or red-teamed. The store harness numbers (B1 to B8, drivers) are the implementer's; their independent check is the B1 investigation still running. They are stated in the ADRs as one-node measurements.
- **Raft restart and membership.** The tracer's finding that restarting with an applied index lost the voter configuration was "not checked" by its verifier. ADR 0009 states the requirement (a snapshot carries the membership) without citing the finding as measured.
- **Subscribers during a chunked migration.** spike-store.md does not say clearly whether chunk rows reach subscribers as each chunk applies or at the switch. ADR 0002 says only "in log order"; if chunk rows reach subscribers before the switch, subscribers see a mix that queries do not.
- **Kinds per tenant.** The tracer prototype keeps kinds global, in `root` only (P0106); the design has tenant-scoped kinds. Not addressed in these ADRs.
