# Stage 3, narrowed: kind changes and history

This stage keeps a store usable when a newer release opens it, makes its history queryable, and carries one migration. A newer build opens a store made by an older one. It brings the store's kinds up to its own seed with one finalize entry when every change is compatible: a new kind, a new optional or defaulted field, or a new index. It refuses any other change with a plan and writes nothing. History can be read as of a log index or a commit time, for one object or a whole list, with each reference shown as it was then. A diff between two indexes works for one object or for one tenant. A kind a tenant declared can change incompatibly through a declared migration. The migration is checked before it is proposed and written in one entry, so a crash leaves the kind either old or new. The first demonstration's steps 5 and 6 run end to end, in both orders. A nested store read now fails at once instead of stalling, and the server's own reads no longer share connections with the API's.
Left out:
- by the three cuts: query workers and reads away from the writer's file, chunked migration behind a switch, and subscriptions;
- also: migrations of the release's own kinds, rolling a tenant back, typed references inside records, and more than one control-plane member.

## Order of the slices, and why

1. **Slice R: one read at a time, enforced.** It comes first. It is the smallest slice. It changes the store interface that slice 2 builds on, because history and as-of move onto the View. Its short connection wait also keeps the later slices' new reads from turning a mistake into a 60 s stall: reads at start, a migration's object scan and a tenant diff's history scan.
2. **Slice 1: a store survives a newer release.** It comes before history because it decides where a kind revision's rows live. A compatible revision extends its predecessor's tables. History reads must follow that rule, so building them first would mean building them twice. Slice 3 reuses its kind-revision path and its finalize entry.
3. **Slice 2: history that can be asked.** It needs only slice R. It is tested across slice 1's kind revisions.
4. **Slice 3: one declared migration.** It needs slice 1, because the migration steps are a new field of the kind that describes kinds, and only a release adds one (decision 14). It also needs slice 1's compatible path.
5. **Slice 4: the first demonstration's steps 5 and 6, in both orders.** It needs slices 2 and 3.

If a slice stops (see each slice's last line), the next slice that does not depend on it starts:
- If slice 1 stops, slice 3 falls back to decision 14's option (b).
- If slice 2 stops, slice 4 shows step 6 only.
- If slice 3 stops, slice 4 shows step 5 only.

Each stop is written down under "Build log" at the end of this file.

## Decisions for the owner

Each decision is recommended by the planner and taken for the build unless the owner overturns it.

### 1. How a newer release's kind changes reach an older store

- **Options:**
  - (a) At start, before admission opens, the server writes one **finalize** entry through the log. It carries:
    - the new kind revisions and the new kinds;
    - the updated kind objects;
    - an actor for each new controller;
    - the new cluster version.
    This is ADR 0020's open option "in the finalize entry", for one member.
  - (b) An expansion entry first, and a finalize later, once the owner allows it (ADR 0020's limited-forms option).
  - (c) The binary rewrites the database on open, outside the log. ADR 0020 already rejects this, and it would make the in-memory fallback unreachable.
- **Recommended:** (a).
- **Cost:**
  - Once the newer release has started on a store, the older release is refused on it. No rollback is built.
  - The finalize entry is new, with its own crash point.
  - It holds only for one control-plane member.

### 2. Where a compatible change's objects live

- **Options:**
  - (a) The new kind revision **extends** its predecessor's tables. The revision records `extends` (its predecessor's identity). The applier adds a column per new field, with the field's default as a constant, to both the kind table and the history table, and creates or drops an index. No row is rewritten.
  - (b) New tables, with every object rewritten into them in the same entry.
  - (c) New tables, with objects moving when next written and reads spanning both. This is the lazy migration ADR 0002 rejects.
- **Recommended:** (a). It is what "a compatible change rewrites nothing" asks for. It also removes design.md's limit that the route host check sees only the current route kind, because every route stays in one table.
- **Cost:**
  - "Each kind revision is a table of its own" becomes true only for incompatible changes (CONTEXT.md, ADR 0002, ADR 0009).
  - Every SQL statement that names a table goes through one lookup: the first revision of the `extends` chain.
  - Adding a column costs what ADR 0002 measured: 87 ms at 1,000 kinds and 803 ms at 5,000, inside the apply transaction. SQLite's documentation says ADD COLUMN changes no row on disk and older rows read the default. The default must be a plain constant, never an expression.
  - A new index is a full pass over the kind's rows inside the apply. This was not measured.

### 3. What the release compares

- **Options:**
  - (a) The stored seed kinds must equal the compiled seed.
  - (b) One direction: the release's own needs.
    - Every seed kind and field must be present in a compatible shape, or it is added.
    - Kinds and fields the store holds beyond the seed stay as they are. ADR 0020 already says a release keeps fields it does not understand.
    - The release's diagnosis declarations replace the stored ones when they only add codes or change wording.
- **Recommended:** (b). A root changeset may change a seed kind's fields that the release does not read (ADR 0001). Under (a), the next start would refuse such a store.
- **Cost:**
  - Two stores of one release can differ in fields the release does not read.
  - A release cannot remove a seed field in this build.

### 4. Field identities across releases

- **Options:**
  - (a) A release's seed kinds are compiled against the stored revision. A field keeps its stored identity by name, and a new field takes the stored `next_field`. `ReleaseReads` is resolved by name against the stored kinds.
  - (b) The seed states every identity explicitly.
- **Recommended:** (a). The seed assigns identities in list order (`compile` with no previous revision).
- **Why it matters (verified in the code):** last night's `remove_records` was inserted as the 12th of the domain kind's 17 fields.
  - In a store made before that change, the five fields after it hold identities one lower than the compiled seed now gives them.
  - `kindkind.go:392` compares `ReleaseReads`' compiled identities with stored ones. That check is wrong for such a store. It is harmless today only because such a store is refused at start.
- **Cost:**
  - Compiled identities no longer equal stored ones.
  - Any code that uses a compiled identity against a stored kind is a bug. Only `kindkind.go:392` was found.

### 5. Which changes a finalize entry accepts

- **Accepted as compatible:**
  - a new kind;
  - a new field that is optional or has a default;
  - an index added or dropped;
  - a diagnosis declaration added or reworded;
  - a constraint widened: a longer `max_len`, a wider range, or an added enum value;
  - a new controller's actor.
- **Refused:**
  - a field's base type changed;
  - a field removed;
  - a required field without a default;
  - a constraint narrowed;
  - `class`, `converges` or `copies` changed;
  - a kind removed;
  - a diagnosis code removed.
- **Options:**
  - (a) Exactly these lists.
  - (b) Also accept narrowing after checking every current object, which is ADR 0002's second check.
- **Recommended:** (a).
- **Cost:** a release that narrows needs a fresh store until release migrations exist.

### 6. What an older release does with a newer store

- **Rules at start, and in restore's check:**
  - If the store's cluster version is above this release, the store is refused. Nothing is written.
  - If they are equal and decision 3's comparison finds a difference, the store is refused: "made by another build of release N; raise the release to bring it forward".
  - If the store's cluster version is lower, it is brought forward when every change is compatible. Otherwise it is refused with a plan.
- **ADR 0020's rule:** a member refuses a store "more than one release below" it.
  - (a) Enforce it.
  - (b) Do not enforce it while only compatible changes are brought forward, because those compose.
- **Recommended:** (b).
- **Cost:**
  - ADR 0020 and CONTEXT.md's "Cluster version" get a first-build limit. The rule returns once contractions exist.
  - Binaries built before slice 1 have no version check. By inference, they fail when they decode a changed seed kind, because stored kind revisions are decoded strictly (`store.go:335`) and `extends` is unknown to them.
  - Such a binary still runs on a store whose only change is a new kind. It is disposable, like every store before v0.1.0.

### 7. A pin for the seed

- **Options:**
  - (a) Pin the seed's hash per release in a table, like the node protocol's pin, and check it with `debug seed --check` in stage 1's script.
  - (b) No pin. Decision 6 catches a forgotten version bump only when a store is opened.
- **Recommended:** (a).
- **Cost:**
  - One more pin to edit with each seed change.
  - The pin is checked by the debug command, not at start, so stage 2's release overlay, which builds release N+2 with the same seed, still runs.

### 8. The entry format

- **Options:**
  - (a) Keep format 2 and add these as optional fields:
    - the `finalize` type and its release fields;
    - `extends` on a kind revision;
    - a `move` row and its source revision;
    - the migration on a changeset.

    An older binary halts on them through its strict decoding (`entry.go:220`). That is ADR 0020's rule that an entry field is written only after finalize.
  - (b) Bump to format 3.
- **Recommended:** (a).
- **Why:** `Decode` accepts only `V == Format`. A bump alone would make the new binary unable to replay an older store's log, and replay happens at a rebuild, in restore, and when applying entries after a crash.
- **Cost:** the format number no longer names every field. The first real bump must also accept older formats. That is a v0.1.0 item.

### 9. Past references

- **Options:**
  - (a) A reference history table, `(src, field, pos, gen, idx) -> target`. The applier writes a row whenever a reference's target changes, from the entry's reference sets and resolves, in the same transaction.
  - (b) Derive a past target from the name at read time.
  - (c) Store targets on each history row.
- **Recommended:** (a).
  - (b) is wrong when an object is replaced under the same name, because references bind to identity (ADR 0008).
  - (c) misses resolves, which arrive in later entries without a new revision.
- **Cost:**
  - By inference, about 60 bytes per change of a reference's target. For 150,000 objects with two references each, written once, that is about 18 MB. Slice 2 measures it.
  - The fallback keeps the same history.
  - A store made before slice 2 has no reference history. An as-of read before that point says the references are not known.

### 10. A read by time

- **Options:** (a) commit time; (b) running time.
- **Recommended:** (a). A time resolves to the last entry at or before it, through `store_log`, and the answer names the index. A time before the bootstrap is refused.
- **Cost:** commit time is the leader's clock. The log never lets it go back (`apply.go`), but it can be wrong.

### 11. A tenant diff

- **Options:**
  - (a) Scan the history tables of the kinds the tenant can see, under `ScanBudget`.
  - (b) An index on `(tenant, gen, log_index)` on every history table.
  - (c) A per-entry list of the objects it touched.
- **Recommended:** (a) now, with one measurement. Put (b) on the v0.1.0 list.
- **Cost:** a tenant diff reads all history of those kinds, bounded by 60 s and 10,000,000 rows. It was not measured at scale.

### 12. Reader pools and the connection wait

- **Options:**
  - (a) One connection pool of 8, split by two counters: the server's own readers get 4 and the API gets 4. Waiting for a connection fails after 1.5 s with an error naming the pool. The read budget's time starts after the connection is held.
  - (b) Two separate pools.
  - (c) One pool with a shorter wait.
- **Recommended:** (a).
- **Cost:**
  - Four more SQLite connections, each parsing the schema once. That cost grows with the number of kinds.
  - A busy server returns errors after 1.5 s instead of waiting up to the budget.

### 13. Making a nested read impossible to write

- **Options:**
  - (a) Remove `History` and `AsOf` from `Store`, so every read goes through one `View`. The nested-read check, which today runs only under test hooks, is always on: an inner `Read` fails at once and names the outer read's caller.
  - (b) Keep today's test-only check.
  - (c) Make `Read` take a callback.
- **Recommended:** (a).
- **Cost:**
  - Go cannot make nesting a compile error.
  - The check finds the goroutine's identity on every read. By inference this costs a few microseconds.
  - Nesting across goroutines is not caught, but it fails within 1.5 s.

### 14. Where migration steps are written

- **Options:**
  - (a) A new field, `migration`, on the kind object: field 7 of the kind that describes kinds. A release adds it through slice 1.
  - (b) A section of the change in the changeset, stored on the kind revision only.
- **Recommended:** (a). The steps are part of the kind as authored, so `get kind` and its history show them. It also puts slice 1 through a real release change of the hardest kind.
- **Cost:**
  - `release.Version` becomes 2.
  - Stage 2's release overlay changes (`scripts/stage2.sh`, lines 772-799). It uses `sed 's/^const Version = 1$/…'` and asserts "release 1 is below the cluster version 3 minus one".
  - Slice 3 depends on slice 1.
  - It answers ADR 0001's open question (below).
  - If slice 1 stops, slice 3 uses (b).

### 15. Migration steps and their checks

- **Options:**
  - (a) Four steps:
    - rename;
    - set default;
    - drop;
    - convert, from a fixed table: string to int, int to string, string to enum, enum to enum by a map, and a value to a list of one.

    Every convert has a fallback of the new type. The leader checks the steps against every live and retiring object before anything is proposed.
  - (b) Allow expressions.
- **Recommended:** (a). A migration whose steps rewrite no value, such as renames only, extends the table and writes no rows. Field identities make a rename free.
- **Cost:** a change the table does not cover takes two kind changes: add a field and copy values by hand, then drop the old field.

### 16. The rewritten rows

- **Options:**
  - (a) One `move` row per live or retiring object, in one entry with the new revision. Each move row carries all the object's new values. The object's writer is kept and its revision goes up by one.
    - History stays in the old tables.
    - Gone objects stay where they are, so `ObjectByID` still finds them.
    - The rewritten rows get no outcome, which answers ADR 0002's open question.
    - A migration whose encoded entry is above a measured limit is refused. Until that is measured, the limit is 4 MiB, half the entry cap.
  - (b) Record an outcome, converged at commit, for each rewritten object.
- **Recommended:** (a).
- **Cost:**
  - A tenant's list of changes does not show the rewrite, so only history and a warning on the next write do (decision 17).
  - Kinds above the limit cannot change incompatibly until chunks exist. At 3,000 objects, one entry took 182 ms.
  - (b) would double the entry and halve the limit.

### 17. Other tenants' objects in a migration

- **Options:**
  - (a) Told. The plan groups the rewrites by tenant. Each other tenant gets a warning in the plan, and a warning on its next write to a rewritten object.
  - (b) Approve. Every affected tenant approves.
- **Recommended:** (a).
- **Cost:** a parent tenant can change the shape of a child tenant's objects without the child's consent.

### 18. Typed references inside records

- **Scope:**
  - Inside records: a workload's secret (`secrets[].secret`) and volume (`mounts[].volume`).
  - Plain strings today: a route's gateway and a gateway's node.
- **Options:**
  - (a) In this stage.
  - (b) As this stage's first migration.
  - (c) After this stage and before v0.1.0, as a seed change on a fresh store.
- **Recommended:** (c).
- **Why:**
  - These are fields the release reads, so a changeset may not change them. A release migration of seed kinds is not built.
  - A reference inside a record is refused today (`record.go:212`). (Built since: [typed-references.md](typed-references.md), slice 1.)
  - `store_refs`' key `(src, field, pos)` cannot name a sub-field, so the key must change. That is a layout choice the v0.1.0 freeze must make anyway. (Not so since this stage's decision 4: a sub-field has its own identity, so the key names it. The key need change only for a record inside a map or a nested record; typed-references.md, decision 1.)
  - A gateway's node cannot be a reference until nodes are objects named by their node name. Today a node is an actor whose name is its identity.
- **Cost:**
  - By inference, one to two days, plus one fresh trial store.
  - Until then, deleting a secret or a volume is guarded by bespoke checks, not the general dependency rule.

## The open choices in the ADRs that block a slice

Build-plan stage 3's "Blocked by" list, answered for the narrowed stage, plus the open choices the narrowed slices meet:

1. **Where tenant queries read** (ADR 0009). This is deferred by the first cut and blocks nothing. History reads run on the writer's file, in the API's pool (decision 12).
2. **A process per query or a pool** (ADR 0022). Deferred by the first cut. Blocks nothing.
3. **How grants are resolved** (ADR 0022). This blocks slice 2.
   - Answer: from the live store, as every read does today. An as-of read checks today's grants, not the grants at the read point.
   - Cost: a person granted access today can read the tenant's past from before the grant. A person whose grant was revoked cannot read that past at all.
4. **Other tenants and a kind migration** (ADR 0004). Blocks slice 3. Answer: Told (decision 17).
5. **An outcome for a shape-only rewrite** (ADR 0002). Blocks slice 3. Answer: none (decision 16).
6. **How an expansion reaches the layout before the point of no return** (ADR 0020). Blocks slice 1. Answer: in the finalize entry, for one member (decision 1).
7. **What a restore to before a finalize does** (ADR 0020). Blocks slice 1's restore change.
   - Answer: option A in effect. A restored store at an older cluster version is brought forward at the next start, and restore's plan says so.
   - Cost: the restored store is not exactly the state that was backed up once the server starts.
8. **How the kind that describes kinds changes across releases** (ADR 0001). Blocks slice 3.
   - Answer: it only gains fields, through a finalize entry.
   - Cost: a field or construct of it is never removed.
9. **How an absent column is marked through joins** (ADR 0002). Deferred with the query language. Blocks nothing. As-of and diff show each object in its own kind revision.

## The three cuts, and what each defers

- **Query workers, and reads away from the writer's file.** Deferred:
  - the query grammar and its compiler;
  - the per-tenant query visibility rule beyond today's grants;
  - workers under cgroups;
  - admission and charging of queries;
  - ADR 0009's choice of where queries read;
  - the absent marking through joins.
  - Build-plan stage 3's "done when" steps 5 and 6. Only "another tenant's object gets the same message as a missing one" is kept, for history reads.

  Effect: a long tenant diff runs on the writer's file and holds back WAL checkpoints for up to its 60 s budget. Decision 12's split keeps it off the controllers' connections.
- **The chunked migration.** Deferred:
  - staged rows;
  - the switch entry;
  - holding writes at the switch;
  - the 150,000-object crash test (step 4);
  - ADR 0002's open choice on when subscribers see chunks.

  Effect: a migration is limited to one entry (decision 16).
- **Subscriptions.** Deferred:
  - the feed for tenants;
  - the current-state view with reset;
  - the watch in the command-line tool;
  - step 7.

  The internal `Subscribe` the controllers use stays, and must carry the new move rows (slice 3).

## Assumed, for the owner to overturn

- One control-plane member, as in stages 1, 2 and 4.
- Stores are still disposable until v0.1.0. This stage makes compatible seed changes survive. It does not promise anything else.
- The home trial stays paused. Its store is not brought forward by this work, though the slice 3 binary would do it.
- All code stays under `experiments/first-build/`. Paths below are relative to it.
- One new script, `scripts/stage3.sh`, holds every slice's check as numbered steps. Like `stage1.sh`, it needs bash 3.2 and no jq, runs in a fresh temporary directory, and supports `STEPS=`.

## Slices

### Slice R: one read at a time, enforced

- **Built:**
  - `History` and `AsOf` leave the `Store` interface and live only on `View`. Every caller reads inside one view.
  - Two reader counters over one pool of 8: the server's own and the API's, 4 each.
  - Waiting for a connection fails after 1.5 s with "store: all 4 API readers are in use (waited 1.5 s)", or the same naming the server's readers. The read budget's time starts once the connection is held.
  - The API server is handed a store handle that draws on the API counter.
  - The nested-read check is always on. An inner `Read` on a goroutine that holds a view fails at once with an error naming both callers. The test-hook report file stays for the scripts' gate.
- **Files:**
  - `internal/store/store.go`, `internal/store/view.go`, `internal/store/readcheck.go`
  - `internal/store/member/member.go` (pool size)
  - `internal/api/server.go` (`object()`, `history()`)
  - `internal/controllers/outcomes.go` (`convergeDelete` reads history in its own view)
  - `internal/view/explain.go`
  - `internal/store/conformance/conformance.go` (call sites at lines 241 and 561; new checks `pools` and `nested`)
  - `cmd/nextgen/server.go`
  - `scripts/stage1.sh` (add `pools nested` to the conformance list at line 704)
  - `scripts/stage3.sh` step R
- **Done when:**
  1. `go build ./...` passes, and `grep -rn 'Store.History\|Store.AsOf\|\.AsOf(ctx' internal cmd` finds nothing outside `internal/store`.
  2. Conformance `nested`: with a view open, a second `Read` on the same goroutine returns the nested-read error within 50 ms.
  3. Conformance `pools`: with all 4 API readers held, a server read opens within 100 ms, and a fifth API read fails in 1.0 to 2.0 s with the text "API readers are in use".
  4. `stage3.sh` step R: `history --id` and `get --at` on a stage 1 object give the same output as before the slice.
  5. Stages 1, 2 and 4 pass, and the nested-read report files are empty.
- **What could go wrong:**
  - A caller that held a view and called `Store.History` is rewritten to read twice and reopens the old deadlock. The always-on check makes it fail in the scripts.
  - Explain's `e.History` callback may run inside another view.
  - The 1.5 s wait may surface as new failures in the stage 4 run on the VM. Those are real held reads to fix, not to retry.
- **Fallback cost:** none. The interface gets narrower.
- **Seam:** holds.
- **Protocol pin:** unchanged.
- **Implementer:** strong general model.
- **Verifier:** none beyond the scripts.
- **If it does not pass after about an hour:** write down which check failed and which caller nests. Slice 1 starts. Slice 2 adds its view methods on whatever exists.

### Slice 1: a store survives a newer release

- **Built:**
  - `kinds.KindRev` gains `extends`.
  - A release compiler (`internal/kinds/release.go`) compares the store's seed kinds with the compiled seed under decisions 3, 4 and 5. It returns a plan: each kind, field, index, diagnosis and actor change, marked compatible or refused with a code.
    - The kind that describes kinds is compared field by field with `kindKind()`, because `compile` refuses it.
    - `ReleaseReads` resolves by name.
  - `admission.Finalize(ctx)` replaces `sameSeed`. It runs after `adm.Run` in `cmd/nextgen/server.go`. It applies decision 6's version rules, prints the plan, then refuses and exits, or commits one finalize entry and goes on.
    - The finalize entry is written by the release's actor and is made only of row-level parts: kind revisions, kind-object updates and inserts, actor inserts, and the version.
    - Restore runs the same plan as a dry run.
  - The applier applies an `extends` revision as decision 2 describes. It updates `store_info.cluster_version` and clears the store's cached seed revisions.
  - Reads find a revision's table through its `extends` chain.
  - An object read from a shared table reports the kind's current revision, so admission writes rows under it.
  - New refusal codes go in the P05 series after the last one used.
- **Files:**
  - `internal/kinds/types.go`, `internal/kinds/kindkind.go` (`compile` for a release against a stored revision: new identity, `N+1`, `extends`)
  - `internal/kinds/release.go` (new), `internal/kinds/reads.go`
  - `internal/admission/release.go` (new)
  - `internal/entry/entry.go` (`finalize` type, release fields)
  - `internal/store/apply.go`, `internal/store/schema.go` (table lookup, add-column and index statements, schema objects for an extension)
  - `internal/store/view.go`, `internal/store/store.go` (cached seed revisions)
  - `cmd/nextgen/server.go`, `cmd/nextgen/restore.go`, `cmd/nextgen/debug.go` (`debug seed --hash|--check`, decision 7)
  - `scripts/stage1.sh` (the seed pin)
  - `scripts/stage3.sh` step 1
- **The check's binaries:**
  - Binary A is the slice's tree as it is: release 1.
  - Binary B is built with `go build -overlay`, the method stage 2 uses:
    - `release.go` says `const Version = 2`;
    - one added file in `internal/kinds`, named to sort first so its `init` runs before `reads.go`'s (inference), edits `seedKinds` to make last night's three kinds of change: a new declared kind no code reads, a new defaulted list field inserted mid-list in `domain`, and an index on an unindexed field.
  - Binary C is like B but with a field's base type changed, a field removed, and a required field added without a default.
- **Done when (`stage3.sh` step 1):**
  1. A makes store S. It applies stage 1's examples and one domain, saves every object's `get` output, and records S's last index L0.
  2. B starts on S. Its first lines are a plan naming exactly: `+ kind <new>`, `~ kind domain revision 1 -> 2` with `+ <field> ... default []`, the indexed field, and `cluster version 1 -> 2`. Then the server serves.
     - `cluster_version` reads 2, and `failed_entries` reads 0.
     - The last index is L0 + 1.
  3. `list kind --tenant root` shows the two changed kinds at kind revision 2, the new kind at revision 1, and every other kind at revision 1.
  4. Every object A wrote reads the same through B, field by field. The new field reads as `[]`. Each object's identity, revision and history length are unchanged.
  5. `get kind domain` shows every field that existed in S with S's identity. The new field's identity is S's `next_field`, not the compiled position.
  6. `schema_objects` grows by exactly the new kind's count plus 1 for the new index.
  7. A put that sets the new field on an existing domain applies.
  8. Restarting B adds no entry.
  9. A copy of S is started under B with the crash point `apply-rows` in the finalize entry's apply, then restarted. Either `cluster_version` is 1 and no revision 2 exists, or the state matches assertions 2 to 6. Never a mix.
  10. A on the brought-forward store exits non-zero before admission opens, with a line naming cluster version 2 and release 1. Restoring a backup of it with A is refused with the same reason.
  11. C on a fresh copy of S exits non-zero with a plan naming each refused change and its code. S's last index and cluster version are unchanged.
  12. `debug seed --check` prints `ok` for the tree, and fails for B's seed under release 1.
  13. Stages 1, 2 and 4 pass.
- **How last night's three seed changes would have gone:**
  1. `dns_record`: a new decision kind (6 schema objects), the `records` controller's actor, and new diagnosis declarations on existing kinds (R0213, R0703, R0410). One finalize entry: the new kind with its own tables, the actor inserted, and the kinds with new declarations at a new revision that extends their tables with no change to their tables.
     - Without the actor, today's code fails when that controller first resolves itself (`admission/actors.go`).
  2. `domain.remove_records`: compatible. Domain revision 2 extends revision 1 with one column whose default is the constant `'[]'`, under S's `next_field`. The five later fields keep their stored identities (decision 4).
  3. `route.host` indexed: compatible. Route revision 2 extends revision 1, and the partial index on live rows is created in the entry. Every route stays in one table, so the host check covers them all.
  4. The reworded diagnosis texts and R0214 (commit `be1f823`) are compatible re-declarations.
- **What could go wrong:**
  - A SQL site still names `k_<revision id>` and reads an empty or missing table. Assertion 4 catches it.
  - Rows written under the object's old revision fail the field check.
  - The cached seed revisions go stale after the finalize entry.
  - A `DEFAULT` value encoded differently from `toSQL`.
  - Changing the kind that describes kinds breaks every kind read. That happens in slice 3, but this slice's compiler must allow it.
  - The overlay's `init` order.
- **Fallback cost:** slightly dearer. The fallback must give an added field its default for objects written before it. The DDL stays SQLite-side, and the entry stays row-level.
- **Seam:** holds. The DDL is generated in `internal/store` from the kind revision, and the entry carries no SQL.
- **Protocol pin:** unchanged. `release.Version` stays 1 in this slice. B's 2 is an overlay.
- **Implementer:** strongest model.
- **Verifier:** yes (below).
- **If it does not pass after about an hour:** write down the failing assertion and which of the three changes fails. Slice 2 starts, without its as-of-before-finalize assertion. Slice 3 uses decision 14 (b) and builds the compatible path itself.

### Slice 2: history that can be asked

- **Built:**
  - On `View`:
    - `AsOf(at, id)`;
    - `ListAsOf(at, tenant, kind)`;
    - `KindRevAt(kind, at)`;
    - `RefsFromAt(at, id)`;
    - `IndexAt(time)`;
    - `Changed(tenant, a, b)` (decision 11).

    A history row's kind revision is the kind's newest revision at or before the row's log index. History spans every table of the kind's revisions.
  - The reference history table (decision 9). The applier writes a row when a target changes, from the entry's reference sets and resolves.
  - The API and CLI:
    - `get KIND NAME --at INDEX|TIME`;
    - `list KIND --tenant T --at …`;
    - `diff --from A --to B --id ID`;
    - `diff --from A --to B --tenant T`.

    Each answer names its read point: "as of index G.I, commit time …".
  - The diff reuses the plan's object and field diff form.
  - `Show` takes the kind revision and the references of the read point. This fixes `get --at` showing today's references.
  - Another tenant's object, and a missing one, get one message.
- **Files:**
  - `internal/store/view.go`, `internal/store/apply.go`, `internal/store/schema.go` (the reference history table, made by the member at open when missing, with the index it was made at)
  - `internal/api/server.go` (`Show`, the routes), `internal/cli/cli.go`
  - `internal/store/conformance/conformance.go` (check `refhistory`)
  - `scripts/stage3.sh` step 2, and examples under `examples/stage3/`
- **Done when (`stage3.sh` step 2):** tenant `demo` with child `demo/sub`, kinds `team` and `ticket` (`ticket.team` is a reference). Person p1 writes team `t1` (identity X) and tickets a and b, both pointing at t1, at index I0, commit time T0.
  - At I1: ticket a's size changes from "3" to "5", and ticket b points at team t2.
  - At I2: t1 is deleted.
  - At I3: a new t1 (identity Y) is created.
  1. `get ticket b --at I0 --field team.resolved` prints X. At I1 and at I3 it prints t2's identity. The pre-slice code prints t2's identity at I0, which is the defect.
  2. `get ticket a --at T0` prints "as of index I0" and size 3. A time before the bootstrap is refused.
  3. `list ticket --tenant demo --at I0` prints exactly a and b, with their values at I0.
  4. `diff --id a --from I0 --to I3` prints the size change 3 to 5 and nothing else.
  5. `diff --tenant demo --from I0 --to I3` prints exactly:
     - ticket a, changed;
     - ticket b, changed;
     - team t1 (X), retired;
     - team t1 (Y), new;
     - team t2, new.

     It prints nothing from `demo/sub`.
  6. A person granted only `demo/sub` gets the same message for `get ticket a --at I0 --tenant demo` as for a ticket that does not exist, and the same for `diff --tenant demo`.
  7. With slice 1's binaries: on a store A made and B brought forward, `get domain D --at <L0>` shows no `remove_records`, and `get domain D` shows it as `[]`.
  8. The crash point `apply-rows` in an entry with reference sets, then a restart: conformance `refhistory` finds that every newest reference history row equals the current `store_refs` target.
  9. 10,000 target changes grow the file by under 250 bytes each. The script prints the number.
  10. Stages 1, 2 and 4 pass.
- **What could go wrong:**
  - `store_log` and `store_kind_revs.log_index` carry no recovery generation, so a time, or a kind revision at an index, may resolve wrongly across a generation. This is not verified; see the end of the plan.
  - The reference history and `store_refs` drift apart.
  - The tenant diff scan exceeds `ScanBudget` on large stores.
- **Fallback cost:** none beyond today. The fallback puts history in its SQLite projection, and the reference history is derived from row-level parts of the entry, which the projection applies the same way.
- **Seam:** holds.
- **Protocol pin:** unchanged.
- **Implementer:** strong general model.
- **Verifier:** recommended (below).
- **Benchmark (optional, one hour):** how long does `diff --tenant` take over 150,000 history rows on the test VM? Above 2 s, decision 11 (b) moves into the v0.1.0 list as required.
- **If it does not pass after about an hour:** write down the failing assertion. Slice 3 starts. Slice 4 shows step 6 only.

### Slice 3: one declared migration

- **Built:**
  - The kind that describes kinds gains field 7, `migration` (decision 14). `release.Version` becomes 2. A store made by slice 2's binary is brought forward by the finalize entry, so the kind that describes kinds gets revision 2, extending revision 1.
  - The kind-change path for changesets opens for declared kinds. It replaces `P0504 kind changes come in stage 3`.
    - A compatible change makes an extending revision and rewrites nothing. A narrowing is accepted only if every current object validates.
    - An incompatible change must carry steps (decision 15).
  - `internal/kinds/migrate.go` checks the steps' totality and fallback types before anything is proposed. It then applies them to each live and retiring object of the kind, in every tenant that sees it, under `ScanBudget`.
  - Admission builds one entry: the new revision with its own tables, the kind object update, and one `move` row per object (decision 16). It refuses the entry above the size limit.
  - The plan:
    - lists every rewritten object, grouped by tenant, with old and new values;
    - says "0 objects rewritten" for renames only;
    - warns each other tenant (decision 17);
    - prints the entry's size against the limit;
    - names the code that reads a field the change touches, and refuses that change.
  - The applier moves each row: an insert into the new tables, a delete from the old kind table, and `store_objects` updated. It checks each row's previous revision, so a concurrent decision fails the whole entry.
  - A dropped reference field's references go in the same entry.
  - A warning on the next write to a rewritten object.
  - Crash point `apply-move`, halfway through the move rows.
- **Files:**
  - `internal/kinds/kindkind.go`, `internal/kinds/migrate.go` (new)
  - `internal/release/release.go`
  - `internal/admission/evaluate.go` (`kindChange` when a previous revision exists), the admission plan types
  - `internal/entry/entry.go` (the `move` op, the migration on a changeset)
  - `internal/store/apply.go`, `internal/store/view.go`
  - `internal/store/subscribe.go` (moves reach internal watchers)
  - `cmd/nextgen/debug.go` (`debug store --kind K` prints live counts per revision)
  - `scripts/stage2.sh` (lines 772-799: the overlay's version and messages for release 2)
  - `scripts/stage3.sh` step 3
- **Done when (`stage3.sh` step 3):**
  1. On a fresh store, `get kind kind` lists `migration` as field 7. A store made by slice 2's binary is brought forward with one finalize entry naming `+ migration`.
  2. Adding an optional `note` to `ticket` makes revision 2, extending revision 1. The plan says 0 objects are rewritten, and no ticket's revision changes.
  3. Changing `size` from string to int without steps is refused. The refusal names the field and says the change carries no migration.
  4. A convert with a fallback of the wrong type is refused before anything is proposed. The refusal names the step, and the last index is unchanged.
  5. With 500 tickets across `demo` and `demo/sub`, written by two persons, a convert of `size` to int with fallback 0:
     - the plan lists all 500 by tenant, with a warning for `demo/sub`, and the entry size;
     - after apply, `debug store --kind ticket` prints revision 3 with 500 live and revisions 1 and 2 with 0;
     - every ticket's writer is unchanged;
     - `history --id` of one ticket shows its earlier revisions in their own shapes and the newest at revision 3;
     - the kind object has one outcome, and the rewritten rows have none.
  6. A crash at each of three points, each on a fresh copy, then a restart. After each, the live count is 500 in exactly one revision, and that revision is the kind's current one.
     - `admit-propose`: the kind is still old. Retrying with the same request ID applies it once.
     - `apply-move`: the kind is new.
     - `reply-before`: the kind is new, and the retry replies `replayed`.
  7. Renaming `note` to `remark` rewrites 0 objects and keeps the field's identity.
     - On the root workload kind, a field added by changeset and then renamed leaves every workload's revision unchanged, and no decision entry names it within 5 s.
     - Renaming `image` is refused, naming the code that reads it.
  8. A migration above the size limit is refused, naming both sizes.
  9. A write to a rewritten ticket in `demo/sub` shows the rewrite warning once.
  10. Stages 1, 2 and 4 pass, with stage 2's overlay updated.
- **Benchmark (one hour, one question):** what is the largest encoded migration entry that applies in under 1 s on the test VM? The answer sets the limit, at most 4 MiB.
- **What could go wrong:**
  - A move row's previous-revision check fails against the retirement controller's writes to retiring objects. That fails the entry, and the kind stays old, which is correct.
  - Internal subscribers misread a move.
  - The migration's canonical diff and its approval hash grow with every object.
  - Changing the kind that describes kinds through slice 1 breaks kind reads. Assertion 1 catches it first.
- **Fallback cost:** slightly dearer. The fallback must apply a `move` row. It never runs the steps, because the entry carries their results.
- **Seam:** holds. The steps run over values in `internal/kinds`, and the moves are applied in `internal/store`.
- **Protocol pin:** unchanged. The release number is a value in the hello, not part of the pinned schema.
- **Implementer:** strongest model.
- **Verifier:** yes (below).
- **If it does not pass after about an hour:** write down the failing assertion. Slice 4 shows step 5 only.

### Slice 4: the first demonstration's steps 5 and 6, in both orders

- **Built:** a script only, `scripts/stage3.sh` step 4, and examples in `examples/stage3/`. It reuses slice 2's tenants and kinds and two persons. Each order runs on a fresh store.
- **Order A, step 5 then step 6:**
  - Step 5: slice 2's assertions 1 to 6.
  - Step 6: the convert of `size`. The plan lists every affected object by tenant and carries the migration. Each writer is kept.
  - A changeset changing `route.host` to an int is refused, naming its reader.
  - Then step 5 again: `get ticket a --at I0` still shows size `"3"`, a string, in kind revision 1, with team X. `diff --id a --from I0 --to now` shows `"3"` (revision 1) against 5 (revision 3).
- **Order B, step 6 then step 5:** the migration first. Then `get --at`, `list --at` and `diff` at a point before it show the earlier shapes and references, and a time before the migration resolves to an index before it.
- **Done when:** both orders print every assertion and exit 0. Stages 1, 2 and 4 pass.
- **Not shown, because of the cuts:**
  - a watch seeing the migration;
  - a query language over the past;
  - the 150,000-object migration.
- **Fallback cost:** none.
- **Protocol pin:** unchanged.
- **Implementer:** strong general model.
- **Verifier:** none beyond the script.
- **If it does not pass after about an hour:** write down the failing assertion and the order it failed in.

## Verifiers

Each verifier gets at most 45 minutes. Its findings are fixed or listed here.

- **Slice 1 (required, strongest model).** Attack:
  - an older binary on a newer store, including a pre-slice-1 build;
  - identity shifts from mid-list inserts;
  - diagnosis rewording and removal;
  - a new controller without its actor;
  - a crash inside the finalize entry;
  - restore in both directions;
  - a narrowed enum;
  - a root changeset's change to an unread seed field followed by a release.

  One real replay: build the trial binary at commit `5643ef5`, the one before `dns_record`, make a store, start slice 1's binary on it with release 2, and list every refusal, split into kind changes and anything else that changed beside the store.
- **Slice 3 (required, strongest model).** Attack:
  - a mixed state after a crash at every crash point;
  - a concurrent decision on a moving object;
  - totality, with values that do not convert, a rename onto an existing name, and a drop of a reference field that something depends on;
  - the size limit;
  - history and as-of across the migration;
  - other tenants' objects and writers;
  - a migration on a kind the release reads.
- **Slice 2 (recommended, strongest model, 30 minutes).** Attack:
  - cross-tenant reads through as-of, list and diff;
  - references across replacement under one name;
  - time resolution at exact boundaries;
  - the reference history after a crash.

## Model classes

| Slice | Implementer | Why |
|---|---|---|
| R | strong general | small, mechanical, checked by the scripts |
| 1 | strongest | it changes stored data and the store's layout on open |
| 2 | strong general, with a strongest-model verifier | read paths, with one authorization rule |
| 3 | strongest | it rewrites stored objects, and needs crash safety |
| 4 | strong general | a script |
| Benchmarks | strong general | one question each |

Until 14 December, BUILD-RULES runs every subagent on Opus, medium to xhigh. "Strongest" then means Opus at xhigh.

## Not in this stage

- Migrations of the release's own kinds, and contractions.
- More than one control-plane member.
- Rollback of a tenant.
- Retention and redaction of history.
- Typed references inside records (decision 18).
- An index for tenant diffs (decision 11).
- Unions, labels and the secret type in kinds.

## What a v0.1.0 store freeze would still need

1. A migration path for the release's own kinds, with expand and contract across releases. Until then every incompatible seed change needs a fresh store.
2. ADR 0020's finalize for several members, and its restore rule decided for good.
3. The chunked migration, or a stated size limit promised per release.
4. `store_refs`' key for references inside records (decision 18), and the typed references themselves.
5. The tenant-diff index on history tables (decision 11), if the benchmark shows a need.
6. A recovery generation in `store_log` and `store_kind_revs`, or proof that indexes never restart across generations.
7. Which entry formats a release reads (decision 8), and the frozen format.
8. Where tenant queries read (ADR 0009), if the answer is a second database.
9. How unions appear as tables, and the constructs not yet built.
10. Whether history rows are ever deleted or changed (retention, redaction). This decides whether the history tables are append-only.
11. A logical export and import (ADR 0009, Open), so that the freeze covers the logical format and not SQLite's.
12. More than one indexed field per kind. Today `createTable` indexes only the last one marked.

## For the owner

- Overturn any of decisions 1 to 18. The ones with the widest reach:
  - 2: compatible revisions extend tables;
  - 6 (b): no one-release-below rule while changes are only compatible;
  - 14: migration steps on the kind that describes kinds;
  - 16: no outcome for rewritten rows;
  - 17: tenants are told, not asked;
  - 18: typed references after this stage.
- Confirm the answers to the open choices listed above. They are recorded as the current choice in each ADR, as for stages 1 and 2.
- Nothing needs the owner's hands. The checks run on the laptop and the test VM, and stage 4's script needs the test VM as before.

## What this means for the ADRs

The supervisor applies these.

### ADR 0001

- **Open, "How the kind that describes kinds changes across releases":** move to the decision. "It only gains fields, each through a finalize entry. The first build adds `migration` as its field 7."
- **"Each release declares what its own code reads":** add "matched by name against the stored kinds. A release's seed keeps each stored field identity by name."

### ADR 0002

- **"A compatible change rewrites nothing":** add "Its kind revision extends its predecessor's tables. A new field becomes a column whose default SQLite supplies for older rows, and an index is created or dropped, inside the apply transaction."
- **"A large migration is built in chunks…":** add the limit "The first build writes a migration in one entry, refuses one above a measured size, and builds no chunks or switch."
- **Open, "Whether a rewrite that changes only an object's shape has an outcome":** record "none" as the first build's choice.

### ADR 0004

- **Open, "Whether tenants approve a kind migration…":** record "Told" as the first build's choice.

### ADR 0008

- Add: "An as-of read shows each reference's target as it was. The store records every change of a target, at about 60 bytes each by inference (measured in stage 3)."

### ADR 0009

- **Replace** "A store made by an older build is refused at start … none is built" with: "A store made by an older release is brought forward at start by one finalize entry when every change is compatible, and refused with a plan otherwise. A store at a newer cluster version is refused."
- **"One read at a time" (four readers):** "two counters over one pool: four readers for the server and four for the API. A wait over 1.5 s fails. A nested read fails at once."
- **The store interface:** history and as-of reads are on the snapshot reader (the View).

### ADR 0012

- Add the limit: "In the first build, the one-message rule covers history reads. The query language is not built."

### ADR 0020

- **Open, "How an expansion reaches the layout…":** record "in the finalize entry" for the first build's one member.
- **Open, "What a restore to before a finalize does":** record option A in effect.
- **Consequences, the start rule:** add the first-build limit from decision 6 (b), and the rule that a store at the same version but with a different seed is refused.

### ADR 0028

- If it says every object a changeset writes gets an outcome, add the exception for a migration's rewritten rows. This was not re-read for this plan.

### design.md

- **"State store":**
  - The as-of limit at line 88 becomes: "As-of reads exist for one object and for a list, at a log index or a commit time resolved to one, with references and the kind revision of that time. A diff between two indexes exists for one object and one tenant. There is no rollback, no query language, and no read away from the writer's file."
  - Add the one-entry migration limit beside "Large kind migrations replicate in chunks behind one switch".
- **"Changing a kind":** add the `extends` rule, and the four steps.
- **"Scale and restarts":** replace the sentence on a store made by an older build with ADR 0009's new sentence. Remove "the host check sees only the route kind's current revision".
- **Open questions:** answer or remove these:
  - "Outcomes for shape-only rewrites";
  - "Tenants and a kind migration";
  - "How the kind that describes kinds changes across releases";
  - "A route's host check sees only the current route kind";
  - "The first demonstration's steps 5 and 6 have never run" (if slice 4 passes).
- **Build path, steps 5 and 6:** add that stage 3 runs them, as step 7 names stage 2.

### CONTEXT.md

- **Kind revision:** "a compatible change's kind revision extends its predecessor's table; an incompatible change's has a table of its own; history keeps every object in the kind revision it was written in, found by the log index it was written at."
- **Finalize:** add "With one control-plane member, the finalize entry is written at start and carries the release's compatible changes to its kinds."
- **Cluster version:** add decision 6's first-build limit.
- **Migration:** add "Its steps are rename, set default, drop and convert. A migration whose steps rewrite no value writes no rows."
- **Switch:** add "not built in the first build".

### build-plan.md

- Rewrite stage 3 as narrowed:
  - **Builds:** this plan's slices.
  - **Leaves out:** the three cuts, and what each defers.
  - **Done when:** steps 1 to 3 as narrowed here. Step 4 becomes the one-entry crash test; steps 5 to 7 are deferred, except the one-message rule for history.
  - **Blocked by:** answered as above.
  - **Decides:** "how lists and maps appear" stays JSON; unions are deferred.

## Inference, and what I could not verify in the code

- **Inference:**
  - A binary built before slice 1 fails on a store brought forward when it decodes a changed seed kind, because of strict decoding at `store.go:335`. With only a new kind, it runs.
  - The reference history costs about 60 bytes per change.
  - The goroutine check costs a few microseconds per read.
  - The overlay file's `init` runs first because `go build` orders files by name.
  - The typed-references estimate.
- **Not verified:**
  - Whether log indexes restart in a new recovery generation. `store_log` and `store_kind_revs` have no generation column, and time and kind-revision lookups depend on it.
  - Whether the crash-point mechanism can target one entry type or the nth hit (`internal/crashpoint` was not read).
  - Whether a failed entry undoes all its rows when one row's previous-revision check fails. This was read as one transaction in `apply.go`, but move rows do not exist yet.
  - How `subscribe.go` would carry a move.
  - Whether controllers cache kind revisions beyond the store's own cache.
  - Whether stage 1's field-list step lists the fields of the kind that describes kinds, and so changes with field 7.
  - Whether any workload field goes unread by the release.
  - Which kinds R0213 and R0703 are declared on (read from their wording only).
  - The time to create an index on a large table inside an apply.
  - ADR 0028's exact wording on outcomes.
- **The search for compiled field identities used against stored kinds** found only `kindkind.go:392`. The search was by grep and is not exhaustive.

## Build log

### Build log: slice R

Built as the slice says. `History` and `AsOf` are on the View only (`View.AsOf(at, id)` is new). One member pool of 8 reader connections is split by two counters, 4 for the server's own readers and 4 for the API (`internal/store/readers.go`). The API server and its grant reads get `store.ForAPI(s)`. A wait for a place fails after 1.5 s with "store: all 4 API readers are in use (waited 1.5 s)", or the same naming the server's readers, and matches `store.ErrReadersBusy`. A read's budget starts once its place is held. The nested-read check is always on: an inner read on a goroutine that holds a view fails at once with `store.ErrNestedRead`, naming both call sites, and is still written once per pair to stderr and to the file `NEXTGEN_READ_CHECK` names. Conformance has two new checks, `pools` and `nested`. `scripts/stage3.sh` has step R.

Measured on the laptop, one run of `debug conformance`: with the 4 API readers held, a server read opened in about 1 ms; a fifth API read failed after 1.50 s; a nested read was refused in about 0.5 ms.

Where the code forced a different choice, or the plan was silent:

- **Files beyond the plan's list.** `internal/store/readers.go` is new: the counters, their wait and the API handle. `internal/store/subscribe.go` changed, because a subscription's kind-revision read now takes a server reader under the same rules. `internal/api/nodes.go` changed, because `view.Explainer` lost its `History` callback: explain reads history through the view it is given.
- **The store's own short reads follow the same rules.** `Status`, the first commit's read of the last entry's times, and a subscription's kind-revision read each take a place on a counter and are refused on a goroutine that holds a view. A refused `Status` leaves the store's own figures at zero and the member's in place; it has no error to return.
- **Admission's reads for an API request are the API's.** Stage 1 step 13 failed three runs in three with the plan's split alone: after a restart on 5,000 tenants, four start-up walks held every server reader for over 1.5 s (`controllers/controllers.go:124`, `controllers/records.go:242`, `controllers/signin.go:110`, `secrets/service.go:667`), and a person's `apply`, whose plan admission reads through the server's handle, failed with "all 4 server readers are in use". These were long walks, not nested reads. The fix: `cmd/nextgen/server.go` marks every API request's context (`store.ForAPIRequest`), and a read made under a marked context draws on the API's counter whichever handle makes it. Admission, the controllers, the sessions and the secrets service keep the server's handle; their reads made under a request's context (an apply's plan, and by inference a node's session reads on its HTTP request) count as the API's, and their own work as the server's. Step 13 then passed three runs in three. The busy error now also lists where the held readers were opened.
- **What this leaves.** With the server's readers held by start-up walks, a controller's own read still fails after 1.5 s and is retried on its next pass. On a store of 5,000 tenants each start-up walk takes over 1.5 s on the laptop (not measured more closely). Nothing in the scripts shows this as a failure.
- **One budget for history and its display.** `GET /v1/history` and `GET /v1/object?id=&at=` read and show the object in one view, so the history and its display share one budget (10,000 rows by default) where before each had its own.
- **A view that is never closed.** Its place on the counter comes back when its budget ends, because the connection does. Its goroutine's later reads fail as nested until it is closed.
- **The conformance run's own report.** The `nested` check makes one nested read on purpose. `scripts/stage1.sh` step 12 gives the conformance run a report file of its own and requires exactly that one line in it.
- **Step R's comparison.** Step R compares with a binary from before the slice. It builds one from `BASE_REF` (default: the commit this plan was written at) by exporting `experiments/first-build` at that commit into its temporary directory, then deletes the export. `NEXTGEN_BASE` gives a prebuilt one instead. On one store, the older binary writes a workload at two revisions; `history --id`, `get --id --at` at both revisions and at an index before the object existed, and `get --id` print the same text and exit codes from both binaries.

#### What this means for the ADRs

- **ADR 0009, "One read at a time":** as the plan says above. Add the limit: "A nested read on one goroutine fails at once. Nesting across goroutines is not detected; it fails after the 1.5 s wait. The store's own status read, refused under a held view, shows zero figures."
- **ADR 0009, the store interface:** add `View.AsOf(index, object)` beside `View.History(object)`.
- **ADR 0009, the two counters:** add "A read made for an API request draws on the API's four, admission's included; the server's four are for its own work: start-up, the controllers and the services' checks."
- **ADR 0012 (or wherever the API's read budget is stated):** "A history read and its display share one read's budget." Not re-read for this slice; the supervisor places it.

### Build log: slice 1

Built as the slice says. `KindRev` has `extends`. `internal/kinds/release.go` is the release compiler: `PlanRelease` compiles each seed kind against the stored revision (`compile` with a previous revision keeps identities by name and gives a new field the stored `next_field`), compares the kind that describes kinds by identity only, and classifies each change under decision 5 with codes P0506 to P0516. `internal/admission/release.go` reads the store (`ReadPlan`), applies decision 6's rules, prints the plan, and commits one finalize entry (`Finalize`) or returns the refusal. `cmd/nextgen/server.go` runs it after `adm.Run` when the seed was found; `sameSeed` is gone. Restore runs `ReadPlan` on its throwaway copy. The applier checks a finalize entry's versions (the store must be at `from`), sets `cluster_version`, and applies an `extends` revision as `ALTER TABLE ... ADD COLUMN f<id> TYPE DEFAULT <constant>` on both tables plus the index change, all generated in `internal/store/schema.go` from the revision the entry carries. Every read and write finds a revision's tables through the first revision of its chain. `debug seed --hash|--check` and `kinds.SeedPins` pin the seed; `scripts/stage1.sh` step 1 checks the pin. `scripts/stage3.sh` step 1 has the thirteen assertions; 1 to 12 pass on the laptop, and stages 1, 2 and 4 pass (13).

Measured, one run on the laptop: the store from step 1 (four objects, 132 schema objects) went to 138 with B's three changes, the new kind's 5 and one index. The finalize entry's apply time and an index build on a large table were not measured.

Where the code forced a different choice, or the plan was silent:

- **The bootstrap entry now carries its cluster version.** Assertion 9 found a mix on its first run: a crash in the finalize entry's apply left an unclean stop, the restart rebuilt the database from the log, and the replayed bootstrap recorded the replaying binary's version (2), so the replayed finalize entry failed ("from cluster version 1, and the store is at 2"): cluster version 2 with every kind at revision 1. `entry.FromSeed` now sets `rel` on the bootstrap entry (from 0, to this release), and the applier records that version; a bootstrap entry without `rel` was written by release 1. This is one more optional field in entry format 2. A binary built before slice 1 halts on such an entry if it ever replays it (strict decoding), as decision 6 expects of those binaries.
- **No cached seed revisions to clear.** The store caches the seed's kind object identities, which never change, not their revisions. Each view resolves a kind's current revision, and the revision an object reads as, once, and keeps them for its life. So a finalize entry leaves nothing stale and the applier clears nothing.
- **What "the current revision" means for an object.** An object stored under revision R reads as its kind's newest revision on the same tables. `get` reports it, and admission writes the next row under it. History and as-of reads use it too, so a history row written before the finalize shows the added column's default (`keep_records = []`), though the field did not exist then. Slice 2 needs each row's own kind revision for its as-of-before-finalize assertion.
- **No tripwire on a row's kind revision.** The applier accepts a row under any revision of a chain. One written under an older revision after a finalize would leave the added columns as they are. Admission never writes one, and nothing refuses one.
- **Codes beyond decision 5's lists.** A changed default, a changed effect and changed sub-fields of a list of records are refused (P0516): decision 5 lists none of them. A required field made optional is accepted as a widening. A new seed kind whose name a tenant below the root already holds, or a root kind of a seed name that the release did not write, is refused (P0515).
- **Decision 3's "fields beyond the seed stay" does not arise.** A release compares only the kinds its actor wrote, and P0504 still refuses every person's change to those, so a stored field the seed lacks is refused as removed (P0509).
- **The last index.** Each start appends raft's empty entry when the member is elected, so the log's last index grows by one per start. The step counts the store's entries in the log (`log read`, entries with a payload) instead: 7 for S, 9 after the finalize and one put, 9 after a restart, and unchanged by C.
- **The backup in assertion 10 is made by the step**, in the form `scripts/home-trial/backup.sh` writes (snapshot, log, token file, MANIFEST of SHA-256 lines, then `nextgen backup mac`), from the stopped server. backup.sh needs GNU `stat`, `sha256sum`, `mv -T` and `head -n -N`, which macOS lacks. Restore's own path is the real one.
- **Paths not exercised by step 1.** B adds no controller and no diagnosis, drops no index, and leaves the kind that describes kinds alone, so the finalize entry's actor inserts, the diagnosis lines, `DROP INDEX` and the kind-kind comparison ran only in review. A restore of a compatible older store (it says the next start brings it forward) did not run either.
- **The overlay's `init` order** is inferred from the Go specification's advice that build systems present a package's files in name order. Step 1 does not show it: reads.go's `init` would pass on either order with B's seed.
- **Files beyond the plan's list.** `internal/store/actors.go` (actors and grants through their kinds' current revisions), `internal/admission/admission.go` (the wait for the applied index, shared with `Finalize`). The Store and View interfaces are unchanged, so conformance has no new check.

#### What this means for the ADRs

- **ADR 0009, the entry format:** the bootstrap entry records the cluster version the store starts at, so a database rebuilt from the log by a newer release starts from the version the store was made at.
- **ADR 0009, "A store made by an older build is refused at start":** replace as the plan says above; built.
- **ADR 0002, "A compatible change rewrites nothing":** as the plan says above; built. Add the limit "Until history rows carry their own kind revision, a history row written before an extension reads the added field's default."
- **ADR 0001, "Each release declares what its own code reads":** as the plan says above; built. Add "Each release pins its seed's hash; a seed change without a new release fails `debug seed --check`."
- **ADR 0020, the start rule and restore:** as the plan says above; built for one member. Restore refuses a backup of a store at a newer cluster version with the server's reason.
- **ADR 0020 or ADR 0002, the compatible list:** a changed default, effect or record sub-field is refused in the first build, beside decision 5's refused list.
- **CONTEXT.md, Kind revision and Finalize:** as the plan says above. Add to Kind revision: "an object reports its kind's current revision when that revision shares its tables".
- **design.md, "Changing a kind" and "Scale and restarts":** as the plan says above. The route host check's limit can go once a route revision extends its tables; no route revision was made in this slice.

### Verification and fix: slice 1

The verifier attacked slice 1 on the laptop and found one medium defect and two lows. Crashes in the finalize entry's apply, refusals, field identities, defaults, an older binary on a newer store and one real replay all held.

**The finding.** A release that adds a field to the kind that describes kinds was planned as compatible, and then its kind-object inserts failed to apply ("insert lacks field 7"): kind objects were built from `KindRev.Values()`, which fills only the fields it knows.
With a new kind in the same release, the finalize entry was committed and failed at apply, one more failed entry each start, and restore's dry run said the next start brings the store forward.
Alone, the finalize applied and then every tenant's kind declaration failed to apply, on a store the older release refuses. Slice 3 makes exactly this change (decision 14).

**What changed.**
- `kinds.WithDefaults(kr, vals)` fills every field of a kind revision that a row lacks with its default, or absent where it has none, as `Validate` does for an omitted field. A required field with no default stays missing, so the applier still refuses it. `KindRev.ObjectValues(kindKR)` is `Values()` filled that way for the revision of the kind that describes kinds the row is written with. The finalize entry (`admission/release.go`), a tenant's kind declaration (`admission/evaluate.go`) and the bootstrap's kind objects (`kinds/seed.go`) all use it, so a later field of the kind that describes kinds needs no change at any of them. For the bootstrap it changes nothing today: the seed pin holds.
- A kind object the finalize entry updates is compared with its stored fields filled the same way. A field the kind that describes kinds gains reads its default in the stored row (the column's `DEFAULT`), so a release that adds one does not write an update row for every kind object.
- `store.CheckEntry(e, known)` (new, `internal/store/check.go`) runs the applier's own checks on an entry without the store: an extending revision is the next of its kind, its table change is one `extendTable` makes (each new column's default included), and every insert sets every field of its kind revision. The applier calls the same functions (`nextRevision`, `insertComplete`), so the two cannot drift. It takes and returns only kinds and entry types; no SQL or SQLite type leaves the package. What needs the store's rows (an identity or a live name taken, the tripwire, a later revision of the kind) is not checked there.
- `ReadPlan` builds the finalize entry and runs `CheckEntry` on it, rather than `Finalize` building it after the plan is printed. The server's start and restore's dry run both run `ReadPlan`, so one seam covers fix steps 2 and 3. A failed check refuses the store with a plan line `error[P0517] the finalize entry would not apply: <the applier's reason>` and the refusal "its finalize entry would not apply (P0517), and nothing is written; this is a defect of the release". `Finalize` commits the entry that was checked. P0517 is new, in `kinds/release.go`.
- The log entry's format, the node protocol pin and the seed pin are unchanged. `ReadPlan` builds and checks the entry inside its one read; neither reads the store.

**The command that shows it.** `CASES=2 verify/attack/stage3-slice1.sh` printed `2. DEFEATED`; it now prints `2. HELD`. KKN (the field and a new kind) brings the store forward and serves, and KK's store takes a tenant's kind declaration. Both stores have no failed entries. The inferred class was run once with a scratch copy of the script, not kept: a release whose new field's default holds a NUL is refused at start with P0517 and the applier's reason. The store's entries and database are unchanged, a second start writes nothing, and restore's dry run of a backup refuses with the same line instead of saying "brings it forward".

**Open, from the verifier: two lows, not fixed here.**
- **A refused start changes the store's files, not its entries or state.** Raft's empty election entry, its applied index in `state.db` and the `CLEAN` marker are written before the plan is read. A P0517 refusal does the same. The cheap fix is to say "writes no store entry" in the plan and the ADR. To write nothing at all, check the cluster version and the plan before the member campaigns: a larger change to the start order, not needed to proceed.
- **A row under an older revision of a chain loses the added fields in its history row.** Inferred by reading, not run; the verifier found no real path that writes one in a single-member build. A fix refuses such a row with a verdict, or writes the history row with the chain's full column list. Showing it needs a small program that proposes a hand-made entry, about 15 minutes.

**What the verifier did not run:** the checkpoint-mid crash point (about 10 minutes, with a large uncopied WAL); a release that drops a controller, or adds one with no actor (about 5 minutes); the finalize entry's apply time with many kinds and an index build on a large table (about 20 minutes at 100,000 rows); attack 8 by construction (about 15 minutes); P0504 against a seed field no code reads (about 10 minutes of reading). Assertion 10 of step 1 was not re-run by the verifier; it passes in `scripts/stage3.sh`.

**For slice 3.** `Values()` still knows six fields. Until it learns the migration field, kind objects get that field's default. When it learns it, a kind with no migration must render exactly the field's default (for `[]`, the same canonical bytes), or every kind object gets an update row at the finalize. A finalize entry that the applier would fail is now refused at start as P0517; a tenant's changeset is not run through `CheckEntry`.

#### What this means for the ADRs

- **ADR 0020, the start rule:** add "The plan's finalize entry is run through the applier's own checks before it is proposed, at start and in restore's dry run. An entry that would fail is refused (P0517), and nothing is written."
- **ADR 0001 or ADR 0011, the kind that describes kinds:** add "A kind object is written with every field of the kind that describes kinds; one this release's code does not set takes its default."

### Build log: slice 2

Built as the slice says, with the departures below. On the View: `KindRevAt`, `ListAsOf`, `ObjectAsOf`, `RefsFromAt`, `IndexAt`, `CommitTimeAt` and `Changed` are new (`internal/store/history.go`), and `History` and `AsOf` moved there. A history row reads in the kind revision current at its own log index, and an object's history spans every table of its kind's revisions. The reference history is two tables, `store_ref_history (src, field, pos, gen, idx) -> kind, tenant, name, target, obligation` and `store_ref_history_from`, the index from which it is complete. The applier writes a row in the entry's own transaction when a reference set changes a position's name, kind or target, when a resolve gives it a target, and when a position goes (a row with no kind). The API and CLI have `get KIND NAME --at`, `get --id --at`, `list KIND --at`, `diff --id` and `diff --tenant`. `at` takes `G.I`, a bare counter in the current generation, or an RFC 3339 commit time; an index after the applied one is refused. Each as-of answer prints "as of index G.I, commit time T" first. `ShowAt` shows the kind revision and the references of the read point; `GET /v1/history` shows each revision's references as of its own index. Conformance has the check `refhistory`, and `scripts/stage1.sh` step 12 requires it. `scripts/stage3.sh` has step 2, with examples in `examples/stage3/`.

Measured, one run each on the laptop: 10,000 reference target changes grew the stopped store's database by 110 bytes each (assertion 9: 1,110,016 to 2,211,840 bytes, the roster's own 100 history rows included). The tenant diff's time on a large store was not measured; the optional benchmark was not run.

Where the code forced a different choice, or the plan was silent:

- **The scenario.** In the plan, ticket a points at t1 throughout, so deleting t1 at I2 is refused: a reference is a dependency (ADR 0008). In step 2, ticket a points at t2 at I0, before t2 exists, and resolves when t2 is written at I1. Ticket b is as the plan says. Assertions 1, 4 and 5 keep their wording. The owner writes as p1.
- **Delete of a tenant's own kinds.** Admission allowed delete for workloads, volumes, routes and domains only, so team t1 could not be deleted. It now also allows it for a declared kind that a tenant below the root declared and nothing converges (`converges: commit`). Such a delete is a retire, and a dependency still refuses it.
- **The reference history table is made by the applier, not by the member at open.** A new store gets it in the bootstrap entry, complete from index 0. A store bootstrapped by an older binary gets it in the first entry this release applies: the applier creates the tables, copies `store_refs` into it at the index before that entry, and records that index as where the history starts. The member does not know the store's schema, and making the table inside an applied entry keeps it in the log's path: a rebuild from the log by this release has the history from the bootstrap. Before the recorded index, an as-of read says "references not known" (decision 9). Step R shows this on the store the older binary wrote.
- **One row for the old references.** The member's transaction has `Exec` and `QueryRow` and no `Query`, so the applier reads a field's old references as one JSON array (`json_group_array`) to compare them with the new set. The member is unchanged.
- **Grants below the root, for reads only.** Assertion 6 needs a person granted only `demo/sub`, and grants below the root were not built. Now a token line may carry `"tenant"`, `token add --tenant T` writes it, enrolment writes the grant on that tenant (named `ROLE-ACTOR-` plus the tenant identity's last 12 digits, since a name holds 63 characters), and restore prints `--tenant` in its token commands. A tenant that does not exist yet leaves the grant waiting, with a line in enrolment's log, until a later start. `authz.Grants.Scope` gives the tenants an actor may read. Four routes take such a token: object, objects, history and diff. Each checks the object's or tenant's place under a granted tenant, in the request's one view. Every other route still needs admin on the root and refuses with A0101. `token add --tenant` is the one change to `cli.go`'s flags beyond the commands the plan names.
- **One not-found answer.** `error[H0101] not found: there is no such object at this read point, or this token may not read it`, with status 404, for every as-of read and diff that finds no tenant, kind or object, and for every read by a token granted below the root that finds nothing or finds another tenant's object. A current read by an admin of the root keeps its old messages, so step R's comparison of current reads still holds.
- **Step R normalizes three intended changes.** As-of reads now name their read point, show the references of the read point, and give the one not-found answer. Step R leaves those lines out of its comparison with the older binary and checks them on their own. Before this slice, `get --id --at` showed today's references, which was the defect.
- **Which object a name means at an index.** `ObjectAsOf` takes the object that was live under that name then, or else the one written last. `list --at` lists objects by the names they had then.
- **What a diff shows.** Fields are compared as the API displays them. A reference that resolved in between is not a change: the field's value is the name. An object written again with the same values is left out. A tenant diff covers the tenant's own objects, not its children's, of the declared kinds visible from it (its own and its ancestors'), and leaves decision and observation kinds out. It runs in one view under `ScanBudget`; one object's diff runs under the default budget.
- **How a history row is read in its kind revision.** A table's rows are read with the columns of the newest revision on that table, then the fields that the revision current at the row's index lacks are dropped. Assertion 7 shows it with slice 1's B. Assertion 7 names `keep_records`, the field step 1 adds, where the plan says `remove_records`.
- **Assertion 9's shape.** A roster holds 100 references, and each write points all of them at other teams, so the reference history dominates the growth. One object with one reference, rewritten 10,000 times, would also add a history row of its own per change.
- **Files beyond the plan's list.** `internal/store/history.go`, `internal/api/history.go` (new), `internal/store/store.go` (a cached flag), `internal/api/client.go`, `internal/api/wire.go`, `internal/authz/authz.go`, `internal/admission/actors.go`, `internal/admission/evaluate.go`, `cmd/nextgen/main.go`, `cmd/nextgen/restore.go`, `scripts/stage1.sh`. Step 1's overlay builds moved into a function, which step 2 uses for B.
- **Not verified:** `store_log` and `store_kind_revs.log_index` carry no generation. `IndexAt` returns an index in the current generation, and `KindRevAt` compares counters only. Neither is right across a recovery generation, and no step crosses one.

**For slice 3.** A migration's rewritten rows are history rows like any other. Each reads in the kind revision current at its index, and an object's history spans the tables of every revision of its kind, so a migration to new tables needs no change here. A migration that changes a reference field must write its reference sets in the same entry, or the reference history and `store_refs` drift apart; conformance `refhistory` compares the two. Each tenant diff scans all history of the kinds visible from the tenant, so a migration's rewrite of 150,000 rows lands in every diff whose range covers it.

#### What this means for the ADRs

- **ADR 0008:** as the plan says above, with the measured cost: "about 110 bytes per change of a target, measured in stage 3 with the referring object's own history row included". Add the limit: "A store made before the reference history keeps it from the first entry a later release applied; an as-of read before that says the references are not known."
- **ADR 0009, the store interface:** add `KindRevAt`, `ListAsOf`, `ObjectAsOf`, `RefsFromAt`, `IndexAt`, `CommitTimeAt` and `Changed` beside `History` and `AsOf`, and the two reference history tables to the store's own tables.
- **ADR 0012:** as the plan says above. Add: "An as-of read, a diff, and any read by a token granted below the root give one not-found answer (H0101) for a missing object and another tenant's object."
- **ADR 0022:** the first build has grants below the root for reads only: admin on a tenant reads that tenant and those below it through get, list, history and diff, and nothing else.
- **ADR 0003 or ADR 0028:** a tenant diff shows declared kinds only.
- **design.md, "State store":** as the plan says above.
- **CONTEXT.md:** if "read point" is to be a term: "the log index an as-of answer was read at, and that index's commit time".

### Verification and fix: slice 2

The verifier attacked slice 2 on the laptop and found three medium defects and seven lows. No other tenant's data was read, no write got through, and the reference history matched `store_refs` after every crash point. All three mediums are fixed here. The token granted below the root stays, narrowed to a read-only token bound to its own tenant.

**Medium 1. A scoped read told another tenant's large object from a missing one.**
`history`, and `object` and `diff` by identity, read the object before the scope check, so a long history in another tenant answered `422 R0101` in 16 ms against `404 H0101` in 0.8 ms for a missing identity.
- **Changed:** `View.Owner(id)` (new, `internal/store/history.go`) reads an object's tenant and kind revision from two rows by primary key, whatever its size or history. `scopeID` in `internal/api/history.go` runs it, and the scope check, before `History`, `AsOf`, `ObjectByID` or a diff's reads. A missing object, another tenant's and a secret get H0101 there, after the same small reads. A token that reads everything skips it.
- **Shown by:** `slice2_setup.sh`, a token on `demo/sib`, `slice2_longhist.sh`, then 20 requests each. Before: `history other-tenant: 422 median 0.018734s error[R0101] store: the read passed its budget` against `history missing: 404 median 0.000859s error[H0101]`. After: `history other-tenant: 404 median 0.000783s error[H0101] …` and `history missing: 404 median 0.000730s error[H0101] …`. `object` by identity, with and without `at`, and `diff --id` answer the same way (0.72 to 0.80 ms; before, 4.5 ms against 0.9 ms).

**Medium 2. `get --at P --field F.resolved` printed `none` when the references at P were not known.**
- **Changed:** `cli.Get` refuses a `.resolved` field when the answer carries `RefsUnknown`: it prints the reason and exits 1.
- **Shown by:** `slice2_oldstore.sh OLD NEW WORK`, OLD the binary at `0101ed4`. Before: `-- get ticket b --at 1.8 --field team.resolved` printed `none`, exit 0. After: `ticket b: references not known: store: the references at that index are not known: this store has kept the history of references from index 1.10`, exit 1. From the copy index on it prints the target, exit 0.

**Medium 3. A token line's tenant limited the actor's grants, not the token, so a "scoped" token could be root admin.**
- **Changed:** the scope binds the token itself. `Principal.Below()` is true when the token's own line holds below the root. `Grants.Authorize` refuses such a principal every operation, so every route but the four that check a read's scope answers A0101, whatever other grants its actor holds. `Grants.Scope` gives it `Path`, the line's tenant, never `All`; `mayRead` admits a tenant only at or below `Path`, and only while the actor holds admin on `Path`. A token whose line holds on the root reads through those routes only if its actor is admin on the root.
- **Why this choice and not refusing a mix at `token add`:** the check is made where every request passes, from the line the request's token came from, so no file content can widen it: a mix written by hand, by an older build or by restore cannot fail open. Refusing a mix needs checks at `token add`, at load and at enrolment, and the other direction (a root line added later for a scoped person) still has to be caught. It is also smaller: about 20 lines in `authz.go`, none in enrolment.
- **Shown by:** `token add --file $TOK --person owner --role admin --tenant root/demo/sub` gives token T. Before: `NEXTGEN_TOKEN=T nextgen status --field applied` printed `10071`, and T read `root/demo`'s ticket a. After: `error[A0101] owner may not read: this token holds on root/demo/sub, below the root, so it may only read that tenant and the tenants below it, through get, list, history and diff`, exit 2, and ticket a in `demo` answers H0101. The owner's root token still works. A root line added later for p2 gives p2 a root token; p2's scoped token still answers A0101 for status and H0101 for `demo`.
- **With it:** `token add --tenant` checks each name in the path by the tenant name rule, at most 64 below the root, and refuses `root/`, `root//demo`, `root/demo/./sub`, `root/demo/sub/` and `ROOT/demo` (Low 9). A scoped tenant diff runs under the request's default budget, not `ScanBudget` (Low 8, for scoped tokens). A scoped token reads no `secret` object through get, list, history or diff, and a tenant diff leaves them out (Low 10: run, it was real, it now answers H0101). `token add` prints "read only, below the root" for such a line, and restore prints `--tenant T   # read only, below the root`.
- **Still holds:** `slice2_scope.sh`, run with p2's token and with the owner's scoped token, gives the same 266 answers for each: 15 `200`, all inside `demo/sub`; 91 `403 A0101`; 153 byte-identical `404 H0101`; one `404` for `/v1/debug`, which has no route. No other tenant's object was read and no write got through. The nested-read log stayed empty.

**The lows.**
- **4, an index in a generation that never existed is accepted: open.** About 15 minutes: refuse an `at` whose generation the store has not had. The real-generation case needs a store that crossed a recovery generation, about an hour to build.
- **5, `list --at` with no objects does not name its read point: open.** About 20 minutes: a read point in a response header, printed by the CLI.
- **6, a time in the future is accepted: open.** About 10 minutes: refuse a time after the view's newest commit time.
- **7, a delete of a commit-only kind below the root leaves the object `retiring`: open.** About 30 minutes in the applier, in slice 3's files; it is clutter only.
- **8, a scoped token's tenant diff could hold an API reader for 60 s: closed for scoped tokens.** An admin on the root still diffs under `ScanBudget`, so four such diffs can hold the API's readers. Not measured at scale.
- **9, `token add --tenant` accepts paths that can never be tenants: closed.** A path already in a token file is not checked again; it fails closed, as before.
- **10, a scoped token reads secret metadata: closed.** A scoped token still sees a reference field's value that names a secret, as it sees any name in its tenant's objects.

**What the verifier did not run:** a recovery-generation crossing for `IndexAt`, `CommitTimeAt` and `KindRevAt` (about an hour to build the path); `ScanBudget` at scale and four parallel diffs exhausting the pool (tens of millions of history rows, hours to write); two entries in one commit millisecond (none in 10,000 writes); an entry that fails at apply (no API path); stages 1, 2 and 4. After the fix, stages 1 and 2 and `STEPS="R 1 2" scripts/stage3.sh` pass on the laptop; stage 4 was not run.

**For slice 3 and slice 4.** `View` gains `Owner`, one line in `view.go`. A route that a scoped token may use must call `scopeID` (by identity) or `mayRead` and `mayReadKind` (by tenant and kind) before any read whose cost depends on the target. A new read route is closed to scoped tokens unless it is registered with `authAs(…, true, …)`.

#### What this means for the ADRs

- **ADR 0022:** say what a token granted below the root is in the first build. A token line may name a tenant below the root. Such a token is read only and bound to its line: whatever other grants its actor holds, it reads that tenant and those below it, through get, list, history and diff (the API's object, objects, history and diff routes), and only while its actor holds admin on that tenant. It reads no secret object, not even its metadata. A missing object and one it may not read get one answer, decided before any read whose cost depends on the object. Its tenant diff runs under the default read budget. Every other request made with it is refused (A0101). Nothing else of authorization below the root is built: no writes, no other roles, no inheritance of grants into the token, no delegation.
- **ADR 0012:** the not-found rule above gains "decided before any read whose cost depends on the object".

### Build log: slice 3

Built on tree `0d3860d5` (slice 2 and its fix, and the other track's node link N0 to N3), as the slice says, with the departures below.

- **The kind that describes kinds** has field 7, `migration`, a list of records, default `[]`, and `next_field` 8. `release.Version` is 2, and release 2's seed pin is `sha256:3f99d6e0…5d7c5c`. A store made by slice 2's binary is brought forward by one finalize entry whose plan has `~ kind kind revision 1 -> 2` and `+ migration (field 7): list of record {}, default []`.
- **A step** is `{"step", "field", "to", "value", "map", "fallback"}`: `rename` takes `to`, `default` takes `value`, `drop` takes only its field, and `convert` takes `fallback` and, for enum to enum, `map`. The steps are written on the kind object and carried on the kind revision (`KindRev.Migration`). Putting a kind again with the same steps is no change.
- **`kinds.CheckKindChange`** (`internal/kinds/migrate.go`) compiles the put against the current revision and returns a `Change`: the new revision, whether it rewrites values (`Rewrite`) or only checks them (`Scan`, for a narrowing or a field made required), and the plan's lines. A change without a rewrite extends the current revision's tables. A rewrite gets tables of its own. `Change.Migrate` turns one object's values into the new revision's, a convert falling back on failure, and validates them.
- **Admission** (`internal/admission/migrate.go`, `evaluate.go`): a put of an existing kind becomes the kind object's update, written by the person, and a `migration`. The scan lists every live and retiring object of the kind in the declaring tenant and every tenant below it, in the turn's one view, and builds one `move` row per object with all its new values, its writer, and its revision one up. A dropped reference field's empty reference sets go in the same entry. The entry is checked with `store.CheckEntry` and its encoded size against `MigrationMaxBytes` (4 MiB) before it is proposed.
- **The applier** (`internal/store/move.go`): a revision with tables of its own and N above 1 must be the kind's next, of a declared kind. Each move deletes the row from the earlier table at its previous revision and state live or retiring, inserts it into the new table and its history, and points `store_objects` at the new revision. After the moves, any live or retiring object left in an earlier table fails the entry. An insert under an earlier revision after the migration fails too. Crash point `apply-move` is hit halfway through the move rows.
- **The plan** prints, under `migration of kind K: revision F -> T`, the kind's lines, the rewritten objects by tenant with each change (values clipped at 120 bytes), a `warning[W0801]` per other tenant, `N objects checked`, `N objects rewritten` (also `0`), and `entry size N bytes, of a migration limit of 4194304`. `apply` prints `N objects rewritten into the kind's new revision, with no outcome each`.
- **`debug store --dir D --kind K`** reads the database file read-only, while the server runs or not, and prints `K revision N: C live (tables of its own | extends revision M; tenant ID)`.

Measured, one run each on the laptop: the 500-ticket convert's entry was 160,923 bytes, about 320 bytes a ticket. 100 objects of 45,000 bytes converted to a list made a 4,531,157-byte entry, refused. The benchmark (the largest entry that applies in under 1 s on the test VM) was not run: about an hour, by assertion 8's shape with growing values and the apply time from the server's log.

Where the code forced a different choice, or the plan was silent:

- **No migration part on the changeset.** Decision 8 lists one. The steps are on the kind object, so the changeset's diff and approval hash cover them, and the entry carries their results. The entry gains only the `move` op and two optional row fields, `from` (the revision read) and `retiring`.
- **The move rows are ordinary rows of the canonical diff.** A migration's diff, and an approval's hash, grow by one line per object, as the plan warns.
- **References are not stepped.** A convert or default of a field that holds references, and a new reference field with a default, are refused (P0518, P0516): setting a reference needs resolution per object, which admission does only for the changeset's own rows. A reference field may be dropped; its references are emptied in the same entry.
- **One step per field, top-level fields only.** A change to a record's sub-fields is refused (P0516).
- **A changeset that changes a kind writes no object of it** (P0518). The scan reads every object at the kind's current revision; a write to one in the same entry would race its own move.
- **The kind's tenant and below.** A kind is visible from its declaring tenant and every tenant below it, so those are the tenants scanned. A shadowing name is refused there already.
- **A person's change to a root seed kind survives the release.** Assertion 7 adds a field to `workload` by changeset. At the release's next start, its seed would otherwise drop it (P0509). The release path now reads the kind object's history for the last revision the release wrote (`releaseWrote`), keeps every field and the steps added since, and plans no finalize when nothing else differs. Limit: a person's rename of a seed field the release does not read makes the next release's plan refuse the store, since the seed names the old field. Not built: a release that carries steps.
- **A kind read back can be put again.** Assertion 7 puts back `get kind workload`'s fields. A record sub-field's default in the stored form (`{"s":"tcp"}`) was refused; it is now taken as a field's default already was (`internal/kinds/record.go`).
- **A change to what the release reads** is refused with P0501 naming the reader, for a field a step touches as well as for a changed one: `error[P0501] workload.image (field 1): read by this release (runtime spec compare)`.
- **The warning on the next write** is found from the kind object's history: a revision that shares the object's changeset and log index. A later change to the kind does not hide it. It is read once per kind per turn. Assertion 9 runs after the rename of assertion 7's first part to show this. `plan` and `apply` both print it. Both routes are registered without `authAs(…, true, …)`, so they stay closed to a token granted below the root, as the slice 2 fix requires; `debug store` reads a file on the server's machine and has no route.
- **Read budget.** A turn whose changeset puts a kind, and an approval's turn, read under `ScanBudget` (10 million rows, 60 s), as do their plans. Such a turn can hold one of the API's readers that long.
- **Failure at apply, not at admission, for a page boundary.** The scan pages each tenant's objects by name, 1,000 at a time. Retired objects can share a name with a live one. If a page ends inside such a group, an object can be missed, and the applier's completeness check fails the entry: the kind stays old and `failed_entries` counts it. Not seen; it needs over 1,000 objects of a kind in one tenant with retired namesakes at the boundary.
- **Stage 2's overlay** builds release 4 and runs a fake at release 6; release 2, this tree, is the one below the cluster version minus one. Stage 1 prints "the seed matches its release's pin". `verify/attack/stage3-slice1.sh` builds release 3 and adds field 8 after `migration`.
- **Step 3 of `scripts/stage3.sh`** builds slice 2's binary from `SLICE2_REF`, the commit before this slice by default (`5b75c17`). It first named a tree id (`0d3860d5`) that no commit held; the commit's copy of the first build is the same, byte for byte. Assertion 9 prints before assertion 7.
- **Files beyond the plan's list:** `internal/kinds/types.go`, `internal/kinds/release.go`, `internal/kinds/record.go`, `internal/admission/release.go`, `internal/admission/admit.go`, `internal/admission/decide.go`, `internal/admission/types.go`, `internal/admission/migrate.go` (new), `internal/store/move.go`, `internal/store/counts.go`, `internal/store/member/file.go` (new), `internal/store/check.go`, `internal/store/store.go`, `internal/cli/write.go`, `cmd/nextgen/debug_store.go` (new), `scripts/stage1.sh`, `verify/attack/stage3-slice1.sh`. `internal/store/subscribe.go` passes a move to watchers with op `move`, all fields set, and a move of a retiring object stays retiring; no internal watcher watches a kind a tenant declared, so none acts on it yet. `internal/store/view.go` is unchanged: the View already reads a kind through its current revision's tables.
- **Not exercised:** a narrowing checked against every object, a `default` or `drop` step, enum to enum by a map, a migration through an approval, and a move against a concurrent decision (the tripwire is the delete at the previous revision). A person's change to a seed kind under a newer release was run only as a restart of the same release.

**For slice 4.** A kind's objects can now sit in a later revision's tables: read them through the View (`Object`, `List`, `ObjectByID`), never by table. A move row's `KindRev` is the new revision and `From` the one read. A migration's turn reads under `ScanBudget`. `debug store --kind K` gives live counts per revision without a server.

#### What this means for the ADRs

- **ADR 0001:** as the plan says above. Add: "A migration's steps are written on the kind as its `migration` field: rename, default, drop, and convert from a fixed table (string to int, int to string, string to enum, enum to enum by a map, and a value to a list of one), each convert with a fallback of the new type. One step per field. In the first build no step sets or converts a reference, and a record's sub-fields do not change."
- **ADR 0002:** as the plan says above, with the measured size: "a 500-object migration was 161 KB, about 320 bytes an object; the limit is 4 MiB until measured". Add: "A changeset that changes a kind writes no object of that kind."
- **ADR 0004:** as the plan says above, with the warning's code and that a later change to the kind does not hide it.
- **ADR 0020:** add: "A person's change to a kind the release seeds survives the release's next start: the release keeps every field added since it last wrote the kind. A rename of a seeded field is not carried across releases."
- **ADR 0028:** as the plan says above: the kind object's update has an outcome, the move rows have none.
- **ADR 0009:** the entry's `move` row, with `from` and `retiring`, and the rule that a migration's entry is checked whole before it is proposed.
- **design.md, "Changing a kind":** as the plan says above, and the reference limit.

### Verification and fix: slice 3

The verifier attacked slice 3 on the laptop and found two highs, one medium and five lows. Every crash point held and the log rebuilt the same database; the scan's paging, a person's change to a seed kind and the writer rule for kinds did not. All three are fixed here, with lows 2 and 3. The two build-log bullets above that name the page boundary and a rename of a seed field as limits no longer hold: both are now refused at admission.

Each finding was run first with its command on the unfixed tree, and the same command shows the fix. The attack scripts are in `verify/attack/slice3_*.sh`. Each takes `NEXTGEN` (a built binary) and `W` (a scratch directory).

**High 1. The scan paged by name alone, so an object behind a namesake at a page boundary was skipped.**
`View.List` took the last name of a page and read `name > ?` next. A retiring object shares its name with the live one that replaced it. When a page of 1,000 ended inside such a group, the rest of the group was never read. The scan then checked 1,000 objects of 1,001, so a narrowing committed with a live ticket that broke the kind. A convert's entry failed at apply on the tripwire and counted in `failed_entries`. The API's `list` read the first page only: it showed 1,000 rows, the retiring b among them and the live b not.
- **Changed:**
  - `View.List` and `View.ListAsOf` page on (name, id). They take and return a `store.Position`, which is opaque outside `internal/store`: `List(tenant, kind, from Position, limit) ([]Object, Position, error)`. `Position.Done()` says the last page has been read. `store.ListAll(v, tenant, kind)` reads every page. No caller builds SQL or knows the order.
  - `View.Holding(tenant, kind)` counts a kind's live and retiring objects in one tenant, across every revision's tables. Before a kind change is proposed, admission compares the number of objects the scan checked with the sum of `Holding` over the tenants it scanned, in the same view. When they differ, the change is refused with P0520 (`internal/admission/migrate.go`), which names it a defect of the build. P0520 has not fired: showing it would need a broken scan.
- **Callers:** every caller of the store's `List` and `ListAsOf` was read.
  - Paging loops now carry the position: `cmd/nextgen/restore.go`, `internal/secrets/service.go`, `internal/secrets/show.go`, `internal/admission/signin.go`, `release.go`, `edgedelete.go`, `volumes.go`, `migrate.go` (the scan and its walk of the tenants below), four loops in `internal/admission/secrets.go`, one in `internal/view/signin.go`, and four in `internal/view/read.go`.
  - These callers read only the first page, at most 1,000 rows, and now read every page through `ListAll`: `internal/admission/signin.go`, `edgedelete.go`, `volreplace.go`, `routes.go`, one in `secrets.go`, two in `internal/view/signin.go`, four in `internal/view/read.go`, two in `internal/controllers/records.go`, and one in `controllers/certificates.go`.
  - The API's objects route (`list`, `list --at`) reads every page.
  - Cleared: `ObjectAsOf` reads one name. The other `List` methods in the tree belong to the runtime, LVM, the DNS writer and the secrets service, not the store.
- **Shown by:** `bash verify/attack/slice3_paging.sh`. The script now prints HELD or BROKE; its first version is kept in the BROKE branch.
  - Before: the narrowing's plan read `1000 objects checked against revision 2` and its apply committed. The convert's plan rewrote 1,000 objects, and its apply printed `tripwire: 1 live or retiring objects of ticket are left in revision 1's tables`, with `failed_entries 1`.
  - After: `HELD: (a) the narrowing to max_len 2 is refused, naming the live ticket b` (`error[P0104] b.size: … must be at most 2 bytes long, got 11`, at plan and at apply). `HELD: (b) the convert moves all 1,001 live and retiring tickets, b included; no failed entry` (1,001 checked and rewritten, revision 1 holds 0 live and revision 2 holds 1,000, `failed_entries 0`).

**High 2. A person's rename or drop of a seed kind's field committed, and then the same binary refused the store.**
At start, the release compares the root's seed kinds with its seed. A store at the same release whose seed kinds differ is refused (P0507). `releaseWrote` keeps the fields a person added, but a renamed or dropped seed field still differs. The other side was checked too, on the unfixed tree. Four more changes were each accepted and each stopped the same binary from starting with P0507: widening `secret.provider`'s enum, indexing it, changing its effect and removing its default. Dropping the kind's diagnoses did the same. Changes to class, converges and copies, and added or reworded diagnoses, were already refused. Added fields, optional or by a default step, on `secret` and `workload`, started fine.
- **Changed:** admission's `kindChange` runs `kinds.CheckSeedChange` for a kind in the root tenant that has a seed kind's name. P0519 refuses two kinds of change:
  - to a field the seed has: a rename, a drop, a convert, any step, or a change to its type, constraints, default, requiredness, effect or index;
  - to the kind itself: its class, converges, copies or diagnoses.

  The message names the seed kind: `error[P0519] secret.provider (field 3): this change renames it to prov, and it is a field of the seed kind secret: the release owns the shapes of its seed kinds' fields, so a person may only add fields to a seed kind`. A field a person added is theirs to change as on any kind. An added field, required with a default step or optional, is still allowed.
- **Shown by:**
  - `bash verify/attack/slice3_seed2.sh`, which now prints HELD or BROKE. Before: `sr apply: exit 0`, then the restart: `did not start: … its seed differs from this build's (P0507)`. The drop (sd) did the same. After: `HELD: sr: refused, P0519, naming the seed field`, `HELD: sr: the same binary starts on the store`, and the same two lines for sd.
  - `bash verify/attack/slice3_seedside.sh` (new) makes 17 changes to `secret`, and one to `workload`, each on its own copy of a fresh store. All 17 print HELD. Twelve changes are refused: eight of them with P0519 (widen, index, effect, no default, rename, convert, drop, and dropping the diagnoses), the rest by the checks that were already there. Three adds are accepted, and after each one the same binary starts and `debug seed --check` prints ok.

**Medium 3. Another person's change to a kind took the kind's writer.**
The writer check (P0401) ran on objects, and a put of a kind went to `kindChange` before it. Before: p3's added field to owner's kind `ticket` committed, and p3 became the kind's writer. p3's well-formed convert of `ticket` also committed, and rewrote 51 of owner's and p3's tickets.
- **Changed:** in `internal/admission/evaluate.go`, a put of an existing kind is checked against the kind object's writer before `kindChange`. Another writer's change is refused: `error[P0401] ticket: its writer is owner`. The kind's own writer may still migrate objects that other writers wrote, and those keep their writers.
- **Assumed, for the owner to overturn:** a kind the release wrote (a seed kind) is exempt from the writer rule. Any admin may add fields to `workload`, as stage 3's assertion 7 does. After that add, the person is the kind's writer, and another person's add is refused with P0401.
- **Shown by:** `bash verify/attack/slice3_writer.sh`. The script now prints HELD or BROKE and runs the inferred case on a fresh copy. After:
  - `HELD: p3's added field is refused, P0401`
  - `HELD: the kind's writer is still owner`
  - `HELD: p3's convert is refused, P0401`
  - `HELD: p3's well-formed convert is refused at plan and apply, P0401, and the log does not move`
  - `HELD: owner's convert rewrites p3's tickets in demo/sub, and s3 keeps writer p3`

  In `slice3_misc.sh`, p3's apply of owner's kind is now refused with P0401, and the kind's writer stays owner.

**The lows.**
- **L2, a diff across kind revisions: done.**
  - A diff marks a field that one side's kind revision lacks as `(absent)`, not `null`. An update across kind revisions names them: `~ ticket a ID (kind revision 1 -> 3)`, then `note (field 3): (absent) -> ""`.
  - An as-of read of a row whose kind revision is not the kind's revision at the read point prints `shape      kind revision 1, as it was written; the kind was at revision 2 at this read point`.
  - The wire gains `from_rev` and `to_rev`, `old_absent` and `new_absent` (all omitted when zero, so a plan's or approval's diff hashes as before), and `kind_rev_n` and `kind_rev_now` on an as-of object.
  - Not built: reading a row in the kind's shape at the read point (with note, defaulted). The read says the shape differs instead. Shown by `bash verify/attack/slice3_asof.sh` and step 4 of `scripts/stage3.sh`.
- **L3, a quoted number as an int's fallback: done.** A convert's fallback, or a default step's value, written as a JSON string for an int field is refused with P0518: `the fallback "0" is not of the new type int: it is a string; write the number without quotes`. `bash verify/attack/slice3_totality.sh` prints this refusal where it printed an accept. The script prints, and the reader judges, so it was not changed.
- **L1, L4 and L5: open, as recorded.**
  - L1: a drop of a reference field and a delete of its target in one changeset are refused (P0301). This fails closed; two changesets work.
  - L4: an approval's description pairs a retiring and a live namesake by name. The hash and the moves are right.
  - L5: the plan's entry size and the logged entry differ by about 120 bytes. The limit is half the entry maximum.

**New codes.** P0519 (a person's change to a seed kind's shape; `internal/kinds/migrate.go`) and P0520 (the scan's count differs from the store's; internal; `internal/admission/migrate.go`). Already there and not changed: `internal/admission/secrets.go` uses P0501 to P0507 for secret refusals, the same numbers as `kinds`' P0501 to P0507. One code then has two meanings, for example P0507: "the secret is the control plane's own" and "the store's seed kinds differ".

**Run after the fix**, on the final tree, on the laptop:
- every `slice3_*.sh` once. paging, seed2, writer and seedside print HELD and no BROKE. crash holds at all 8 points: 32 HELD, in 18 s where the report gives about 4 minutes. approval (P0702, P0704), asof, edges, misc, race (3 rounds, `failed_entries 0`), refs (drift 0, the rebuild matches), release (release 3 starts on the store and keeps label), seed (P0501, P0502), size (90 blobs in one 4,078,104-byte entry in 0.32 s; 94 refused with P0603) and totality give the report's results, apart from L3 and the fixed findings;
- `go build`, `go vet ./cmd/... ./internal/...` and `gofmt -l cmd internal` are clean;
- `debug protocol --check` prints `ok sha256:7fa0c5f3…ae28`, and `debug seed --check` prints `ok sha256:3f99d6e0…5d7c5c`, both unchanged;
- stages 1, 2, 3 and 4: see the last bullet of slice 4's check below.

**Not run, from the verifier's list, and still not run:**
- live instances on a node during a workload's move (about 20 minutes on a test machine);
- a three-member cluster: a follower rebuilding from the log, and a leader change during the apply (about 20 minutes);
- the retirement controller's tombstone racing a migration, read and not run (about 10 minutes);
- the read budget at scale (about 15 minutes on a quiet machine);
- two kinds rewritten in one changeset, whose step (c) is refused for its own fault (about 2 minutes);
- a test like `slice3_paging.sh` for the other paged callers, such as workloads under a secret or volume check. They were changed by reading. About 15 minutes;
- the benchmark.

#### Slice 4's check

The verifier's report on slice 4 found three mediums against step 4 of `scripts/stage3.sh`. They are handled here, because the L2 fix changes the lines they name.
- **M1, check 5.9.** At LM the kind is revision 2, with note. The script asserted the row in revision 1 without note, and its line claimed more than that. Now 5.9 asserts `get kind ticket --at LM` describes revision 2, and that `get ticket c --at TLM` prints the `shape` line above. Its line says the row reads in the revision it was written under. A new "not shown, short of ADR 0002" block names the missing read in the kind's shape at the read point.
- **M2, reads by time between entries.** 5.12 is new:
  - `get ticket c --at TM` resolves to M, size 0. TM is the convert's commit time, taken from the header of `diff --from LM --to M`.
  - `--at` one millisecond before TM resolves to LM, size `"XL"`. When LM and M share a commit millisecond, the script says so and skips this read; that has not happened.
  - 6.3 now asserts that LM is the entry just before M (slice 4's L4).
- **M3, the migration in each object's history.** Each object's history now names the migration at its entry. The API's history answer gains `migration` (changeset, applied by, kind, revision). A revision is marked as the migration's when it shares the kind object's changeset and index, read from the kind's history once per request. The CLI prints:

  `rev 1.2 at index 1.22 by the migration of kind ticket to revision 3 (changeset …, applied by owner), writer p3 kept, live`

  6.5 is new. It asserts this line for ticket a (owner's) and ticket c (p3's), each with its own writer kept. Still open against ADR 0002 and design.md ("recorded as its own actor"): the migration is named in the entry, not given an actor of its own.
- **The rewrite in demo/sub.** 5.11 is new: `diff --tenant demo/sub --from LM --to M` shows exactly tickets q `"4" -> 4` and s `"2" -> 2`. Slice 4's L5 asked for this.
- **Changed by L2:** 5.8 now wants `~ ticket a ID (kind revision 1 -> 3)` and `note (field 3): (absent) -> ""`, where it wanted `null` (slice 4's L1). The diff lines in 5.10 gain the same header suffix. The check there compares the first three words, so it is unchanged.
- **Not done:** slice 4's L2 (6.4 checks the plan's refusal), L3 (6.1 checks that no ticket got a new revision) and L6 (order A's second pass labelled apart).
- **The stages, after all the changes above, on the final tree:** stage 1 passed in 50 s, stage 2 in 200 s and stage 3 (every step) in 47 s on the laptop, and stage 4 passed in 117 s in the test VM. No stage reported a nested read.

#### What this means for the ADRs

- **ADR 0004:** kinds obey the single-writer rule, as the ADR says ("kinds included"). A put of an existing kind by anyone but its writer is refused (P0401). This holds for a migration step as for an added field. A kind's writer may migrate objects that other writers wrote, and those keep their writers. In the first build, a kind the release wrote is open to any admin's added field, and the person becomes its writer. That exemption is an assumption for the owner to overturn.
- **ADR 0001 and ADR 0020:** a person may only add fields to a kind the release seeds, optional or by a default step. The release owns the rest of the kind's shape. A rename, drop, convert or step on a seed field, any change to a seed field's type, constraints, default, requiredness, effect or index, and any change to the kind's class, converges, copies or diagnoses are refused (P0519). Without that refusal, the same release refuses the store at its next start (P0507). Replace slice 3's sentence "A rename of a seeded field is not carried across releases" with this rule.
- **ADR 0009:** a list is paged by an opaque position on (name, id), never by name alone. Retired and retiring objects share names with live ones, so a page can end inside a group of namesakes. A migration's scan is checked against the store's count of the kind's live and retiring objects, in the same read, before it is proposed (P0520, a defect of the build).
- **ADR 0002:**
  - A migration appears in each object's history as its own entry. The entry names the kind change's changeset and the actor who applied it, and the object's writer is kept. Giving the migration an actor of its own is not built.
  - A diff marks a field that one side's kind revision lacks as absent, not null, and names the kind revisions when they differ.
  - An as-of read shows a row in the kind revision it was written under. When the kind was at another revision at the read point, the read says so. Reading in the shape at the read point is not built.

### Build log: slice 4

Built on tree `6f9a6127` (slices R, 1, 2 and 3 with their fixes, and the other track's node link) as the slice says: a script step and its examples, with no change to product code. `scripts/stage3.sh` step 4 runs the first demonstration's steps 5 and 6 in both orders, each on a fresh store. Step 2's history and its assertions 1 to 6 moved into two functions, `h_setup` and `h_step5`, which step 2 and step 4 both call; step 2's output is unchanged. New examples in `examples/stage3/`: `kind-ticket-note.json` (ticket revision 2, an optional `note`), `kind-ticket-int.json` (`size` from string to int, a convert with fallback 0), `p3-tickets.json` and `p3-sub-tickets.json` (tickets c and q, written by a second person).

**The store, in both orders.** Step 2's history: tenant `demo` with child `demo/sub`, kinds `team`, `ticket` and `roster` declared in `demo`, and indexes I0 to I3 as slice 2's build log gives them. Then p3, a second person and admin on the root, writes ticket c in `demo` with size `"XL"` and ticket q in `demo/sub` with size `"4"`. So five tickets of the migrated kind, written by two persons: a, b and s by the owner, c and q by p3. Step 6 is two changes: `note` added (revision 2, extending revision 1's tables, nothing rewritten), then `size` converted from string to int with fallback 0 (revision 3, tables of its own).
**Order A: step 5, step 6, then step 5 again.**
- Step 5, before any migration: slice 2's assertions 1 to 6 hold as in step 2 (A5.1 to A5.6).
- Step 6:
  - The plan of `note` says `0 objects rewritten`, revision 1 to 2, extending revision 1's tables.
  - The plan of the convert says `migration of kind ticket: revision 2 -> 3, tables of its own` and `~ size (field 1): converted from string to int, fallback 0`. It lists every affected ticket under its tenant, with its writer and its change: in `root/demo` a `"5" -> 5`, b `"1" -> 1` and c `"XL" -> 0` (the fallback); in `root/demo/sub` q `"4" -> 4` and s `"2" -> 2`. It warns `demo/sub` (W0801) and gives the entry's size, 3,726 bytes of 4,194,304.
  - After apply, `get kind ticket` describes revision 3 and carries the convert step in `migration`, `debug store --kind ticket` gives revision 3 five live and revisions 1 and 2 none, and every ticket's writer is unchanged.
  - A changeset putting the root `route` kind with `host` as an int, with a convert step for it, is refused, and the log does not move: `error[P0501] route.host (field 1): read by this release (plan's route checks; the node's gateways)`.
- Step 5 again, after the migration:
  - Assertions 1 to 6 hold unchanged.
  - `get ticket a --at I0` shows size `"3"`, a string, in kind revision 1 (the identity `get kind ticket --at I0` describes as revision 1), and no `note`. Today ticket a is size 5 in kind revision 3.
  - `diff --id a --from I0 --to <applied index>` shows `size (field 1): "3" -> 5` and `note (field 3): null -> ""`.
  - `list ticket --at LM`, LM the last index before the convert, shows a `"5"`, b `"1"` and c `"XL"`, all strings. LM's commit time resolves to LM, and ticket c read at that time is `"XL"` in revision 1.
  - `diff --tenant demo --from LM --to M`, M the convert's index, shows exactly kind ticket (its fields and `migration (field 7): [] -> [{"fallback":0,"field":"size","step":"convert"}]`) and tickets a, b and c with their size changes, c's `"XL" -> 0` among them. Nothing from `demo/sub`.

**Order B: step 6, then step 5.** The same store and the same step 6, with no as-of read before it. Then every step 5 assertion of order A's second pass holds, reading only points before the migration: slice 2's assertions 1 to 6 (as-of by index and by time, the list at I0, the object diff, the tenant diff, and one answer for another tenant's object and a missing one), the earlier shapes and references (`get ticket a --at I0`: `"3"` in revision 1, its team t2 not yet resolved; `get ticket b --at I0`: team t1, identity X), the time just before the migration resolving to LM, below M, and the two diffs across it.

**Departures, where the plan or the brief was more than the build or the scenario allows.**
- **"with team X".** In slice 2's scenario ticket a points at t2 at I0, unresolved until I1, because a reference is a dependency and t1 is deleted at I2 (slice 2's build log). So the script checks a's reference at I0 as `t2 unresolved`, and ticket b's as t1 with identity X.
- **"5 (revision 3)".** The convert makes revision 3 because a compatible change, `note`, comes first, as in slice 3. Without it the convert would make revision 2.
- **"--to now".** `diff` takes an index or a commit time, not `now`. The script passes the applied index from `status`.
- **The diff does not name kind revisions.** `diff --id a` across the migration prints `"3" -> 5`: the quotes show the type, but no line says revision 1 or 3. The script shows the revisions with `get --at` on each side. To print them, the diff would carry both sides' kind revision numbers: about 15 lines in `internal/api/history.go` and `internal/cli/cli.go`. Not done, since nothing is wrong in what it prints.
- **Two persons.** Slice 2's p2 holds a read-only token below the root and cannot write. p3, admin on the root as in slice 3, writes c and q, so "each writer is kept" covers two writers, as build-plan stage 3's "done when" asks.
- **The route change carries a convert step**, so that the reader is the only reason for the refusal. Without one, P0508 would be named beside P0501.

**What the build shows short of the design, beside its sentences.**
- ADR 0002: "A query over a span uses the union of the columns of the kind revisions in it … a column a row's kind revision lacks is marked absent in the answer, not filled in." A diff across a kind change shows a field the earlier revision lacked as `null` (`note (field 3): null -> ""`), not marked absent. Queries are cut, so the mark exists nowhere yet. Cost of a mark in the diff: a flag on each side of a field's change and its words in the CLI, about 15 lines.
- ADR 0002: "An as-of query uses the schema of its time … as of the migration's log entry the new shape applies, and one entry earlier the old one." At LM, after `note` and before the convert, the kind was at revision 2. `get ticket c --at LM` and `list --at LM` show each row in revision 1, the revision it was written under, with no `note` and no mark that the kind had one then. The answer names the row's revision, not the one current at the read point. By inference from slice 2's rule (a row is read in the revision current at its own index), not checked against a read made at LM: a current read then would have shown `note` as `""`.
- design.md, Build path, step 5: "Query the state as it was before." Shown by `get --at`, `list --at` and `diff`, not by a query: query workers are the first cut.

**Not shown, because of the three cuts** (the script prints these three lines):
- a watch seeing the migration: subscriptions are cut, so there is no feed for tenants and no watch in the command-line tool. The internal `Subscribe` carries the move rows, and no controller watches a declared kind.
- a query language over the past: query workers are cut.
- the 150,000-object migration: the chunked migration is cut. A migration is one log entry of at most 4 MiB, about 13,000 tickets at slice 3's 320 bytes an object.

**Defects found:** none. No assertion failed on product code.

**Runs**, one each, on the laptop unless named: `STEPS=4 scripts/stage3.sh` passed. The whole `scripts/stage3.sh` (steps R, 1, 2, 3 and 4, its binaries built and vetted first) passed in 46 s. `scripts/stage1.sh` passed in 48 s, `scripts/stage2.sh` in 200 s, and `scripts/stage4.sh` inside the laptop's test VM in 115 s, each with no nested read reported. `go build` and `go vet` are clean, and `debug protocol --check` and `debug seed --check` print `ok` with the pins unchanged. No timing check failed, so none was run a second time.

#### What this means for the ADRs

- **design.md, "Build path":** after step 6, a line as the first build shows it: "Steps 5 and 6 ran in both orders in stage 3 of the first build, on a kind a tenant declared, five objects in two tenants written by two persons: the plan listed each object by tenant with its writer and change and carried the migration, `route.host` was refused naming its reader, and after the migration `get --at`, `list --at` and `diff` gave the earlier shapes, kind revisions and references. Not shown: a watch seeing the migration, a query language over the past, and a migration of 150,000 objects, which the stage's cuts leave out."
- **design.md, limits:** remove "The first demonstration's steps 5 and 6 have never run."
- **ADR 0002:** beside "marked absent in the answer, not filled in", add: "In the first build there is no query; a diff across a kind change shows a field the earlier revision lacked as null, not marked absent." Beside "An as-of query uses the schema of its time", add: "In the first build an as-of read shows each row in the kind revision it was written under, which the answer names, not in the revision current at the read point."
- **build-plan.md, stage 3, "Done when" 1:** shown by `scripts/stage3.sh` step 4, with two persons writing objects of the migrated kind.

## Critical files for implementation

- `experiments/first-build/internal/store/apply.go`
- `experiments/first-build/internal/store/view.go`
- `experiments/first-build/internal/kinds/kindkind.go`
- `experiments/first-build/internal/admission/evaluate.go`
- `experiments/first-build/cmd/nextgen/server.go`
