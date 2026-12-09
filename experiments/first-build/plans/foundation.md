# Foundation pass: entry format 2, the kept log, and the seams

This pass comes before any new stage. It changes the stored formats once, while every store is disposable. It also fixes what the review (the first build's review) and the store study ([store-unconstrained.md](../../../docs/research/store-unconstrained.md)) found cheap to change now and expensive later.

The two scripts stay the tests. A slice adds a script line only where a new behaviour would otherwise have no check. After every slice, `scripts/stage1.sh` and `scripts/stage2.sh` pass in the dev pod. On the laptop, build only with `nice -n 19 go build -p 2`.

The owner's decisions come first. Each one is recommended, not decided. The slices and the ADR sentences assume the recommendation.

## Decisions for the owner

### 1. Actors and grants
- **Options.**
  - (a) Actors are objects of a seed kind `actor`, with identities. Roles are objects of a seed kind `grant`: an actor, a tenant and a role. Writer, agent, actor and controller are identities in every row, history row, request key and entry.
  - (b) The token file assigns identities, and grants stay in the file.
  - (c) Names, as now.
- **Recommended: (a).** Stage 3 filters queries by grants at the query's time, so grants must be in the store (design.md, "Roles").
  - Only enrolment writes actors and grants. At start, the server makes them match the token file, through changesets written by the release's actor.
  - `token add` chooses the actor's identity. This is the only identity chosen outside admission.
- **Who applies an approval, under (a).** **An approval is for a named proposer.** An approval records its approver and the actor it is for. Only that actor applies it, directly or through an agent acting for them, and is the writer of what it creates. Any other actor is refused, naming the proposer. Cost: an approval cannot be handed to a third person, who needs an approval of their own. This settles ADR 0027's open item, listed under the review's "Settle before more is built".
  - Approver-only was considered: it gives no review by a second person.
  - Letting anyone apply, with the approver as writer, was considered: the proposer never owns what was approved.
- **Overturning.**
  - (b) saves two kinds and enrolment, but stage 3 then adds grants to the store anyway.
  - (c) costs nothing now, and a rewrite of every stored row later.
  - Letting any admin apply an approval means removing one check.

### 2. Records, tagged unions and observed kinds
- **Options.**
  - (a) Build records and unions now. That means the kind kind, validation, input, the plan's diff and display: roughly 1,500 lines that stages 1 and 2 never use.
  - (b) Decide the representation now, and build it where it is first used.
  - (c) Flatten records and unions into top-level fields.
- **Recommended: (b).**
  - A record or union field holds one value, carried whole in the entry like a list or map. A record is a JSON object keyed by sub-field identity. A union is `{"t": variant identity, "v": value}`.
  - Sub-field identities come from the kind's one identity space and are never reused.
  - A query shows a union as ADR 0012 says: a tag column and a column per variant. How an engine stores it is the engine's business.
  - An observed kind belongs to a third class, `observed`. Its kind object is in the store and checked like any other, and its objects are never in the log. A member keeps each object's current observation in memory, rebuilt from reports after a restart, with no history.
  - Nothing stored changes when these are built, because values already carry JSON and the kind kind only gains constructs (ADR 0001, Open).
  - Stage 4 builds records first, for its ports.
- **Overturning.** (a) adds the pass's largest slice. (c) is cheap now, but rules out a list of records, such as ports.

### 3. The version rule
- **Options.**
  - (a) Schema-hash equality, as now: the control plane and every node are one build.
  - (b) Numbered protocol versions, each with a pinned schema hash.
    - The hello carries a version range and the agent's release.
    - The control plane picks the highest version both sides have.
    - The cluster version is in the store and in the welcome.
    - A log entry or stored kind definition with a field the release does not know halts the member.
  - (c) As (b), but entries keep unknown fields, as Protobuf does.
- **Recommended: (b).**
  - ADR 0020 needs agents one release behind.
  - A new entry field is written only after finalize, and a binary below the cluster version refuses to start. So an unknown entry field means a binary that should not be running, and ADR 0020 already says such a member halts.
  - Unknown *kind* fields are already kept, by field identity.
  - Keeping unknown entry fields, (c), is what the review suggests. It lets two releases store different things from one entry, which is the drift the review found.
- **Overturning.** (a) is a revert of about 100 lines. (c) needs a raw side map in every stored record.

### 4. The commit time
- **Options.**
  - (a) The leader's wall-clock millisecond, never below the previous entry's.
  - (b) A hybrid logical clock: the same, plus a counter.
  - (c) The time inside each identity, as now. It can step back, and not every entry has one.
- **Recommended: (a), plus a second number on every entry: the cluster's running time.** It continues from the last entry after a restart.
  - As-of needs a per-entry time that never decreases. A counter adds nothing the log index does not already give.
  - Deadlines need a time that no wall-clock step moves (slice 3).
  - Cost: a clock stepped ahead drags commit times ahead until real time catches up, so status shows the lead.
  - Cost: running time between the last entry and a stop is lost. That moves deadlines later, never earlier.
- **Overturning.** Before v0.1.0, it costs a fresh store. After v0.1.0, every stored entry carries the meaning.

### 5. What the log keeps, and for how long
- **Options.**
  - (a) Every sealed segment.
  - (b) A window by age and size.
  - (c) Nothing below the newest snapshot, as now.
- **Recommended: (b), by default 7 days and 8 GB, whichever comes first.**
  - The oldest sealed segment goes first, and status shows the first index kept.
  - Disk at about 1 KB an entry (the study): 43 MB a day at 0.5 entries a second, 173 MB at 2, 0.86 GB at 10, 1.0 GB at the home cluster's 12, and 26 GB at 300.
  - So 8 GB holds a week at the home cluster, and about 7 hours at 300 entries a second. Measured in slice 2, the stage 1 script's entries take 1.3 to 1.4 KB each, so 8 GB holds about five and a half days at 12 entries a second, and about 5.5 hours at 300. The defaults stay.
  - Format 2 adds 64 bytes a record, about 6% at 1 KB.
  - SQLite's history tables do not change and still keep everything, so history is on disk twice.
- **What waits, with its cost.**
  - The logical checkpoint, as the recovery point in place of the SQLite copy. It holds rows by kind revision in the entry's value encoding, with the chain at its index. Cost: about 600 lines, and a file near the size of current state per snapshot, which is not measured.
  - Serving History and AsOf from the kept log.
- **Overturning.** The defaults are a setting. (c) loses the chain's record beyond one snapshot.

### Also assumed, for the owner to overturn
- **Source position.**
  - It is `{path, line}` on each declared row, as the client read it.
  - The request's content hash covers it, so a retry is the same request.
  - The canonical diff does not cover it, so reformatting a file does not void an approval.
  - A change of position alone writes nothing, so a stored position can be stale until the next real change.
- **The history partition key is derived, not stored.** It is the top-level tenant, the kind's retention class and a window of commit time. The entry already carries all three, so partitioning later needs no format change. The first build does not partition.
- **An entry fails in only three ways:** its previous revision does not match, its identity exists, or its live name is taken. This is the study's verdict rule.
  - Any other apply error, a panic included, halts the member at that entry. Today such an entry is recorded as failed.
  - Cost: an applier bug stops the member until a fixed release, the same way on every member.
- **A suspend counts as a pause.**
  - When the wall clock moves ahead of the monotonic clock by more than the threshold, the running clock takes it as a pause of that length.
  - A forward wall-clock step looks the same, and costs one grace period.
- **Identities in the API.** Objects and records carry `writer` as today's display string, and `writer_id` as the identity. Scripts and attacks that read `writer` keep working.

## Entry format 2, the one break

**What changes now, together:**
- **Entry** (`internal/entry`):
  - `Format = 2`.
  - `Time` is the commit time in Unix ms. `Running` is the cluster's running time in ms.
  - These become identities: `Row.Writer`, `Changeset.Writer` and `Agent`, `Approval.Writer` and `Agent`, `Request.Actor`, and `Decision.Controller`.
  - `Row.Source` is optional.
  - `Decode` refuses unknown fields.
- **Rows** (`internal/store/schema.go`):
  - `writer BLOB` on every `k_` and `h_` table, and on `store_changesets` and `store_approvals`. Their `agent` is a nullable BLOB.
  - `store_requests` is keyed by `(actor BLOB, id)`.
  - `store_decisions.controller` is a BLOB.
  - A new table, `store_log (idx INTEGER PRIMARY KEY, time, running)`, at about 25 bytes an entry.
  - `store_info.cluster_version`, and `store_meta` format 2.
  - Kind definitions decode strictly.
- **Seed:**
  - Kind `actor`. Fields: `type`, which is person, agent, node, controller or release; and `for`, a reference to an actor, for agents.
  - Kind `grant`. Fields: `actor`, `tenant`, and `role`, which is admin or node.
  - The release reads both kinds whole.
  - The release's actor and the five controllers are seeded as actor objects.
  - The instance kind loses `backoff_until` (slice 3).
- **Log segments** (`internal/store/raftlog`):
  - Segment format 2.
  - Each entry record carries its payload's SHA-256 and `chain(i) = SHA-256(chain(i-1) ‖ index ‖ term ‖ payload hash)`, with `chain(0)` all zeros.
  - A re-written index recomputes the chain from `i-1`.
  - The snapshot descriptor, now `v: 2`, records the chain at its index.
- **Token file:** each line holds the actor's identity, type, name, the identity of the person an agent acts for, and roles.
- **Node protocol:**
  - The hello gains `protocol_min`, `protocol_max` and `release`.
  - The welcome gains `protocol` and `cluster_version`.
  - The hello stays decodable by every release.

**What can be added later without another break:**
- records and unions, inside JSON values;
- the observed class;
- history partitions;
- the logical checkpoint, as a new file beside each snapshot;
- dropping old payloads, since each record keeps its payload's hash;
- protocol versions after 1;
- more roles, and grants below the root, as new enum values;
- new entry fields, behind finalize.

## Refusing an old store

Every format check runs before the member removes its clean-stop marker or opens any file for writing. So a refused store is left exactly as it was. Each check prints one line and exits non-zero:

```
nextgen: /path/D holds a store in format 1 (log segment raft/0000000000000001.seg); this release reads format 2 only. Stores are disposable until v0.1.0: remove /path/D and start again.
```

The checks run in this order:
1. The token file. A line with no actor identity: the message names the file and line, and says to make the tokens again.
2. Each log segment's header.
3. The snapshot descriptor (`snap/*.snap`).
4. The format in `store_meta`.

`entry.Decode` still halts on any other format, for an entry that gets past these checks.

What else changes with it:
- The scripts and `scripts/dbstart.sh` make fresh stores and tokens, so they change only where a slice says.
- `verify/attack/dbdamage2.go` parses segments. The verifier updates it in the independent pass.
- No example changes. Slice 1 adds one.

## Slices

**Ownership.** Two implementers can work at once.
- A owns slices 1 and 3. B owns slices 2, 4 and 5.
- Slice 0 is already in the working tree, and its author finishes it.
- A slice edits only its own steps of a script. New steps are appended at the end.
- Shared files are edited in separate hunks:
  - `internal/store/member/member.go`: A adds the format check, B adds the retention options.
  - `cmd/nextgen/main.go`: A adds `token remove`, B adds `log`.
  - `internal/store/store.go`: A first, then B in slice 5.

**Order.**
1. Slice 0 lands first.
2. Slices 1 (A) and 2 (B) run in parallel.
3. After slice 1: slices 3 (A) and 4 (B).
4. After slices 1 and 2: slice 5 (B).
5. Then the independent pass.

### Slice 0: the reads list, the two weak checks, and explain (in the working tree)
The uncommitted changes recorded in `plans/stage2.md`, "After the review", already do this work:
- Declared-kind fields are read only through `kinds.ReadField` declarations, all ten workload fields included.
- Step 7's `missing:` check names the exact line.
- Step 2's `flapcall` calls `flappy`.
- Explain counts a report that the outcome's decision records, and says once which reports came before the start.

Its "Evidence" is not written yet.
- Finish it as written.
- Its limit stands: the guard works at run time, and `KindRev.FieldByName` bypasses it. The independent pass looks for bypasses.
- **Done when:** `scripts/stage2.sh` and `STEPS=8 scripts/stage1.sh` pass, and the evidence is filled in.

### Slice 1 (A): entry format 2, actors and grants
**Files:**
- `internal/entry/*`, `internal/authz/*`, `internal/admission/*`, `internal/api/*`, `internal/cli/*`
- `internal/kinds/seed.go`, and two lines in `internal/kinds/reads.go`
- `internal/store/{schema,apply,view,store}.go`, and the format check in `internal/store/member/member.go`
- `cmd/nextgen/{server,main}.go`
- a new `internal/release` package (`Version = 1`)
- `examples/stage1/second.json` (new)
- `scripts/stage1.sh` steps 1, 2, 6 and 7

**What changes:**
- Everything in "Entry format 2" except the segments, the protocol and `backoff_until`.
- **Times.**
  - Admission's propose path is the one place proposals are encoded. It sets `Time = max(wall now, last Time)` and `Running = max(base + process running time, last Running)`. Base and last come from the last applied entry.
  - The bootstrap entry gets both in `entry.FromSeed`.
  - The applier halts if either one decreases, and writes `store_log`.
- **Enrolment.** It runs after the member leads and has applied its log, and before the API serves.
  - One changeset per new actor, with its grants.
  - One changeset retiring the actors whose token lines are gone, grants first.
- **Authorization.** `AdminOnly` becomes `Grants`, which reads the live store. It allows admin on the root tenant, or node for a node's own sessions.
- **Display.** Identities show as today's strings: `owner`, `owner via agent-a`, `controller:instances`, `node:fake-a` and `release`. A retired actor shows as `second (retired)`. So the scripts' writer checks keep their text.
- **Source.** `apply -f` fills in path and line. `get --field source` prints `path:line`.
- **Status** gains `cluster_version`, and `commit_lead_ms`: the commit time's lead over the wall clock, when positive.
- **`token remove --file F --person P [--agent A] | --node N`** removes token lines.
- **Script changes.**
  - Step 1: the message counts 10 kinds.
  - Step 2: one `get --field source` check.
  - Step 6: second applies `second.json`. Second's token is removed and added again. After a restart, second's put of the same object is refused P0401, naming `second (retired)`.
  - Step 7: owner approves a change for second, and second applies it and is its writer. Owner approves another change for second; loop and owner each try to apply it, and are refused with a new P07 code that names second.
- **Done when:** `scripts/stage1.sh && scripts/stage2.sh` pass on format 2, and `STEPS="6 7" scripts/stage1.sh` prints both refusals.

### Slice 2 (B): the kept log
**Files:**
- `internal/store/raftlog/raftlog.go`
- `internal/store/member/snapshot.go`, and the retention options in `internal/store/member/member.go`
- `cmd/nextgen/log.go` (new) and `cmd/nextgen/main.go`
- `scripts/stage1.sh` step 11 (new)

**What changes:**
- **Segment format 2 and the chain**, as above.
  - At open, the member verifies the chain over the live log, starting from the newest snapshot's chain value.
  - A chain mismatch on a record whose checksum is good is damage, never a torn tail. The member refuses to start, naming the segment, offset and index.
- **Sealing.** `Compact` renames segments wholly below the snapshot into `raft/history/`, and syncs both directories. Retention then removes the oldest sealed segments past `--log-keep-age` or `--log-keep-bytes`. Status shows `log_kept_first`.
- **`nextgen log verify --dir D`** checks every record's checksum, payload hash and chain, across history and live segments. It prints the range and the last chain value, or the first bad segment, offset and index.
- **`nextgen log read --dir D --from I [--to J]`** prints each entry, decoded, as one JSON line.
- Both commands read files only. Sealed segments never change.
- **`--log-segment-bytes`**, default 64 MiB, lets a script seal segments.
- **Step 11.** Use small segments, make 200 applies, then run `snapshot`. Then check:
  - `raft/history` holds segments;
  - `log verify` passes;
  - `log read --from 3 --to 3` prints the bootstrap entry;
  - a byte flipped inside a sealed record makes `log verify` name that record;
  - a restart with `--log-keep-bytes 1`, then a snapshot, empties `raft/history` and moves `log_kept_first`;
  - setting a live segment's format to 1 makes `server` print the refusal above and leaves the directory unchanged.
- **Done when:** `STEPS="1 11" scripts/stage1.sh` passes.

### Slice 3 (A): clocks
**Files:**
- `internal/runclock/runclock.go`
- `internal/controllers/{controllers,outcomes,instances,diagnoses}.go`
- `internal/view/workload.go`
- the instance kind in `internal/kinds/seed.go`
- `cmd/nextgen/debug_clock.go`

**What changes:**
- **The cluster's running time** is the last applied entry's `Running` at start, plus the process's running clock. Controllers and the view read only this. No wall time is stored or compared.
- **Progress deadline.** It is the changeset entry's `Running` plus `ProgressDeadline`, or the last resume plus `Grace` if that is later. Both are in running time. `out.ID.Time()` is no longer used.
- **Backoff.**
  - `backoff_ms` stays and `backoff_until` goes.
  - A backoff ends at its row's entry's `Running` plus `backoff_ms`.
  - The diagnosis damping window reads the running times of its transitions' entries, not `ID.Time()`.
- **Suspend.** At each tick, the clock compares the wall delta, read with `Round(0)`, with the monotonic delta. If the wall delta is ahead by more than the threshold, that is a pause of that length, with cause `wall`. `debug clock` prints the cause.
- **The one test.**
  - Go's documentation says the monotonic clock may stop while the computer sleeps. So today a sleep is probably not seen as a pause.
  - The owner runs this on the laptop, natively, and only once the benchmark is done: run `nextgen debug clock --for 5m`, and sleep the machine for at least 60 s.
  - With a build from before this slice, it should print no pause. That settles finding 9 by a run, not inference.
  - After this slice, it should print one pause of about the sleep's length, with cause `wall`.
  - The result goes into ADR 0028.
- **Existing checks.**
  - stage2 steps 1, 9 and 9L already cover deadlines, backoff and the grace after a pause.
  - Steps 5 and 7 restart the control plane, and a deadline now leaves out the downtime. Check the waits in those steps.
- **Done when:** `scripts/stage2.sh` passes, and the laptop sleep prints the pause.

### Slice 4 (B): the handshake's version range
**Files:**
- `internal/nodeproto/{schema,check}.go`
- `internal/session/serve.go`
- `internal/fakenode/*`
- `cmd/nextgen/debug_protocol.go` and `cmd/nextgen/fake*.go`
- `scripts/stage2.sh` step 8

**What changes:**
- **Pinned versions.** `nodeproto.Pinned` maps each protocol version to its schema hash. Only version 1 exists. `debug protocol --check` fails when the schema's hash is not the newest version's pin, and says to add a version.
- **The handshake.** The control plane picks the highest version both ranges contain.
  - No common version: refused S0106, naming both ranges.
  - The same version with another schema hash: refused S0105, as now.
  - An agent release below the cluster version minus one: refused S0107.
  - The welcome carries the chosen version and the cluster version. The agent takes no work if its release is above the cluster version plus one.
- **A hidden fake flag**, `--protocol MIN-MAX`.
- **Step 8.**
  - `nextgen-c debug protocol --check` fails, naming the pin.
  - A fake started with `--protocol 2-2` is refused S0106.
  - The mixed pair's S0105 check stays.
- **Done when:** `STEPS=8 scripts/stage2.sh` passes.

### Slice 5 (B): the store's seam
**Files:**
- `internal/store/conformance/` (new) and `cmd/nextgen/debug_conformance.go` (new)
- `internal/store/{store,apply}.go` and `internal/store/member/apply.go`
- `internal/kinds/kindkind.go`
- `scripts/stage1.sh` step 12 (new)

**What changes:**
- **Verdicts.** The applier names the three failures and records them as today. Anything else halts the member.
- **Engine limits, marked.**
  - A comment block at the top of `store.go` lists what is SQLite's own: Status's write-ahead log and checkpoint figures, `View.SchemaObjects`, `SchemaObjectsFor`, `CheckFile`, `Checkpoints`, `Options.Member`, and the field caps.
  - Status's engine figures move under `Status.Engine`. The names `status --field` takes do not change.
  - The caps in `kindkind.go` become the engine's named limits, and the refusal says "the store's engine".
- **`nextgen debug conformance --dir D`.** It runs on a fresh store, through `store.Store` and `store.View` only. It prints `ok NAME`, or the first difference. Each check comes from an invariant the scripts already show:
  1. Verdicts: three crafted commits each fail with their own verdict, and change nothing else (stage1 steps 5 and 6).
  2. Replay: the digest after Close and Open equals the digest before (stage1 step 3).
  3. Rebuild: a child process commits past a snapshot and exits without Close. Open rebuilds to the same digest (stage1 step 1).
  4. Subscribe: from revision R, each later commit arrives once, in order. Below the first index after a compaction, Subscribe returns ErrCompacted, never a gap (stage2's sessions).
  5. History and as-of: AsOf at index i gives the digest taken after commit i. History lists each revision once, in order.
  6. Times and chain: `Time` and `Running` never decrease, and the chain at the last index survives a restart and a compaction.
- **The digest** is a SHA-256 over every object's identity, kind revision, revision, writer and fields, in identity order.
- **Done when:** `STEPS=12 scripts/stage1.sh` passes.

## The independent pass

This is a brief for a verifier who built none of this.

**Limits.** At most 45 minutes, in the dev pod, at the commit the slices end on.

**First, rerun the earlier attacks:** `COMMIT=<commit> DEST=/work/verify3 experiments/first-build/verify/run.sh stage2 fairtree dbdamage2`. Update `dbdamage2.go` for segment format 2 first.

**Then attack, in this order, and stop at the time limit:**
1. **The damaged-log cut, on the chained log.** Kill the member. Then damage:
   - a middle record;
   - a record, with its checksum recomputed after the change;
   - a sealed segment;
   - the history directory as a whole.

   Expected: every damage short of a torn tail is refused, or named by `log verify`. No damage makes the member serve a shorter log without saying so.
2. **Identities.**
   - Remove a person and add them again.
   - Check whether an agent and its person share request-ID scope.
   - Apply another actor's approval.
   - Enrol a node and a person under one name.

   Expected: no new actor inherits an old actor's objects, requests or approvals.
3. **Deadlines and backoff across restarts.**
   - kill -9 during a backoff, and near a progress deadline.
   - SIGSTOP across one of them.
   - Restart several times.

   Expected: none fires before its length in running time, or before one grace period after the last start or resume.
4. **The four stage 2 fixes that only their builder checked.**
   - Alternating codes: use a caller whose own code is not R0105.
   - Backoff for lost executions.
   - The queue key for a missing tenant.
   - Explain after a restart, for a failed outcome and for a node that is away.
5. **Reads the list lacks.** Look for a read of a declared kind's field that bypasses `kinds.ReadField`, through `FieldByName` or any other way. In a scratch copy with the stage 3 refusal lifted, rename that field.
6. **The version rule.**
   - Fakes with overlapping ranges and with disjoint ranges.
   - The same version with another schema.
   - A release two behind.
   - An entry with an unknown field, made with a scratch build.

   Expected: S0106, S0105 and S0107 for the agents, and a halt that names the entry.

**Report.** Write `verify/REPORT-foundation.md`, with findings ranked by severity. Give each finding a line that `run.sh` can rerun.

## What this means for the ADRs

The builder edits none of these. The owner changes them together.

**ADR 0001.** After "Such a change ships in a release, through expand and finalize", add:
> The release's code reads a declared kind's field only through the list's own declarations, so a read the list lacks cannot be written. The guard is at run time (the first build's review, finding 2).

**ADR 0003.** At the end of the "Observed objects" bullet, add:
> An observed kind is a kind of the observed class: its kind object is in the store and checked like any other, and its objects are never in the log. A member keeps each object's current observation in memory, rebuilt from reports after a restart, with no history.

**ADR 0004.**
- Replace "The writer is a column on every row from the first log entry." with:
  > The writer is an actor's identity, never its name, in a column on every row from the first log entry. Actors are objects in the store, so a person removed and added again under one name is a new writer and inherits nothing.
- After "...until names were restricted to characters that cannot form it (REPORT.md, finding 9).", add:
  > Request IDs are now scoped to the actor's identity.

**ADR 0009.**
- Replace "the storage engine's own limits included: a kind has at most 1,000 fields and field identities up to 1,000,000, so its table stays under SQLite's 2,000 columns." with:
  > the engine's own limits included, which the store names as the engine's: in SQLite a kind has at most 1,000 fields and field identities up to 1,000,000, so its table stays under 2,000 columns.
- Replace "The apply loop is the only writer of the state database, and it never stops on a data error: an entry whose rows break a constraint is rolled back and recorded as failed, the same way on every member." with:
  > The apply loop is the only writer of the state database. An entry fails in only three ways, fixed by the entry format and not by the engine: its previous revision does not match, its identity exists, or its live name is taken. A failed entry is rolled back and recorded, the same way on every member. Any other error, a panic included, halts the member at that entry.
- At the end of that same bullet, add:
  > Since entry format 2, the panicking entry halts the member instead.
- After the torn-tail rule, add a new rule:
  > **The log is kept, and chained.** At each snapshot, segments wholly below it are sealed into a history directory, not deleted, and are removed only under a retention setting of age and size, by default 7 days and 8 GB. Each entry record carries its payload's SHA-256 and a chain hash over the previous record's chain, its index, its term and that payload hash. The snapshot records the chain at its index, and a member verifies the chain over its live log at start. At about 1 KB an entry, the kept log grows 1.0 GB a day at the home cluster's 12 entries a second, and 26 GB a day at 300 ([store-unconstrained.md](../research/store-unconstrained.md)).
- After "Decision history lives in time-partitioned tables in the same database file, dropped whole.", add:
  > A partition is keyed by top-level tenant, the kind's retention class and a window of commit time, all carried by the entry. The first build does not partition.
- Replace "The log entry format is part of the design: tenant, kind, object identity, revision, operation, logical field values, changeset, request ID, actor and cause, with the kind revision each row follows." with:
  > The log entry format is part of the design: tenant, kind, object identity, revision, operation, logical field values, changeset, request ID, the writer's and actor's identities, cause, source position, the leader's commit time and the cluster's running time, with the kind revision each row follows. A member that meets an entry field it does not know halts (ADR 0020).
- Replace "A logical export and import exists and is tested, because snapshots, restore and any engine change depend on it. A conformance suite runs against every implementation of the interface, including a history checker for linearizable commits and gap-free subscriptions." with:
  > Restore and any engine change need a logical export and import, which is not yet built (Open). Conformance checks run against the store's interface (`nextgen debug conformance`): the three verdicts, replay, rebuild, gap-free subscription, history and as-of, and commit times that never decrease. A history checker for linearizable commits comes with a second member.
- Under Open, add two items:
  > **A logical checkpoint as the recovery point.** Rows by kind revision in the entry's value encoding, with the chain at its index, written beside each snapshot, so that the database copy becomes a fast path. Cost: about 600 lines, and per snapshot a file near the size of current state, not measured. Until it exists, recovery depends on a SQLite file.

  > **A member that lost log entries** ([store-unconstrained.md](../research/store-unconstrained.md), section 5.6). With more than one member, a member that starts after an unclean stop does not vote until it has caught up with a leader elected after it started, and a member whose chain shows damage inside its log rejoins under a new identity. The rule needs a way out for when every member stopped uncleanly. It stays a design note until a model in TLA+ or Quint checks it, before three members run.

**ADR 0011.**
- After the first paragraph, add:
  > Records and tagged unions are values of one field, carried whole in a log entry like lists and maps. A record is a JSON object keyed by sub-field identity, and a union names its variant's identity and holds its value. Sub-field identities come from the kind's one identity space and are never reused. How a query shows them is ADR 0012's, and how an engine stores them is the engine's.
- Under Consequences, add:
  > Changing one sub-field writes the whole field, and a change effect belongs to a top-level field.

**ADR 0012.**
- "Each kind revision is a physical table named by an id" becomes "In the current engine, each kind revision is a physical table named by an id".
- Replace "Scalar fields and unions are typed columns; lists and maps are JSON columns shown as child tables." with:
  > Scalar fields are typed columns; lists and maps are JSON columns shown as child tables.
- Replace "A time resolves to the last entry at or before it." with:
  > A time resolves to the last entry whose commit time is at or before it. The leader gives each entry a commit time that never decreases.
- In the list of system columns, "writer" becomes "writer (an actor's identity, shown by name)".

**ADR 0020.**
- Replace "and an N leader preserves fields it does not understand when it writes results." with:
  > and an N leader preserves kind fields it does not understand, by field identity, when it writes results. A field of the entry format itself is written only after finalize, so a member that meets one it does not know halts.
- After the sentence on the handshake that is never contracted, add:
  > The hello carries the agent's release and a range of protocol versions, each version with a pinned schema. The control plane picks the highest version both speak, and refuses an agent with no common version, or with another schema at the same version. The first build records cluster version 1 at bootstrap and sends it in the welcome.

**ADR 0022.** Replace "an authorization hook (with a single admin role behind it)" with:
> an authorization hook that reads grant objects from the store (an actor, a tenant and a role, admin or node)

**ADR 0027.** Move the Open item "Who may apply an approval, and who is then the writer." into the decision, as:
> **An approval is for a named proposer.** An approval records its approver and the actor it is for. Only that actor applies it, directly or through an agent acting for them, and is the writer of what it creates. Any other actor is refused, naming the proposer. Cost: an approval cannot be handed to a third person, who needs an approval of their own.

**ADR 0028.**
- After "...whether it was stopped, suspended, starved of CPU or restarted.", add:
  > Each log entry carries the running time, so it continues from the last entry after a restart. A suspend stops the monotonic clock too, so a suspend is found as the wall clock moving ahead of the monotonic clock by more than the threshold. A forward wall-clock step counts as a pause as well, at the cost of one grace period.
- Replace "A target that has not converged ten minutes after its changeset fails" with:
  > A target that has not converged within ten minutes of running time after its changeset fails
- Replace the Open item "Which clock backoff and the progress deadline read." with a Consequence, followed by the laptop sleep's result:
  > Backoff and the progress deadline are measured in running time, from the entry that started them, so no wall-clock step moves them. Cost: running time between the last entry and a stop is lost, which moves them later, never earlier.

**design.md.**
- In "One writer per object", before "When an agent acts for a person", add "Writers and actors are identities of actor objects in the store, never names."
- Under "Types", after the "Tagged unions" item, add "Records and unions are values of one field, carried whole and keyed by sub-field identity."
- "ten minutes after its changeset" becomes "ten minutes of the control plane's running time after its changeset".
- In the first build's "The model", add "actors and grants as objects".
- "The authorization hook, with a single admin role behind it" becomes "The authorization hook, reading grant objects with two roles, admin and node".
- Remove two open questions, "Who may apply an approval" and "Which clock backoff and the progress deadline read". Add two, "A member that lost log entries" and "A logical checkpoint", each pointing to ADR 0009, Open.

**CONTEXT.md.**
- **Actor:** "A person, a source or a controller that makes a change." becomes "A person, an agent, a source, a node or a controller that makes a change. Each is an object in the store, with an identity."
- **Writer:** add "It is recorded as the actor's identity, never its name."
- **Observed object:** add "Its kind is of the observed class, and its objects are never in the log."
- New **Grant:** "A role given to an actor on a tenant, inherited by the tenant's children. A grant is an object in the store. _Avoid_: Binding, permission"
- New **Commit time:** "The time the leader gives a log entry: its clock's time, or the previous entry's if that is later, so it never decreases. An as-of time resolves to the last entry at or before it. _Avoid_: Timestamp"
- New **Running time:** "Time the control plane has spent running. It stops while the control plane is stopped, suspended or paused. Each log entry carries it, so it continues after a restart. _Avoid_: Uptime, monotonic time"
- New **Source position:** "The file and line a declaration was read from, kept on its revision. _Avoid_: Location"
- New **Protocol version:** "A numbered shape of the node protocol, with a pinned schema. A node and the control plane speak the highest version both have. _Avoid_: Schema hash"

**build-plan.md.**
- Replace "upgrades between releases, with ADR 0020's choice, safe to leave out because the first build is one release that refuses changes to what it reads;" with:
  > upgrades between releases, with ADR 0020's choice; the first build carries the cluster version and the protocol range they need. Stores and nodes are disposable until v0.1.0: a release may refuse a store or an agent from an earlier one, and says so at start;
- In "A second control-plane member", "the conformance suite with its linearizability and gap-free history checker" becomes "the linearizability and gap-free history checker, beside the conformance checks the foundation pass adds".
- Before stage 3, add:
  > The foundation pass ([plans/foundation.md](../experiments/first-build/plans/foundation.md)): entry format 2, the kept log and the seams.

## Not in this pass
- Three members, stage 3, stage 4, tenant queries, and moving state to memory.
- Building records, unions and the observed class. Stage 4 builds records first.
- The logical checkpoint; History and AsOf served from the kept log; dropping old payloads; history partitions.
- A model of the section 5.6 rule, in TLA+ or Quint. It comes before three members.
- Node identity and clone detection, before stage 4.
- Another writer's reference pinning or resolving an object, before stage 3b.
- More roles, grants below the root, and limits on delegation.
- The real-stack load run of finding 6, when measurement resumes.
- Everything the review lists under "Can wait":
  - turns counted, not timed;
  - request-result expiry;
  - the 4 MiB update limit;
  - the 30 s stall exit;
  - failing snapshots, and a damaged newest snapshot;
  - the forged marker;
  - CPU steal, and a runaway writer.

## Build log: slice 2

Built in a scratch copy of HEAD (b089314) and run in the dev pod at `/work/found-2`. `STEPS="1 11" scripts/stage1.sh` and `scripts/stage1a.sh` pass. Then I ported the slice into the main tree, which does not build yet while slice 1 is under way.

**Segment format 2 and the chain** (`internal/store/raftlog/raftlog.go`).
- **Segments.** The segment header carries version 2, and so do the snapshot file and its descriptor.
- **Entry records.** Each one is the payload's SHA-256, then the chain, then the entry. That is 64 bytes more per record.
- **The chain.** `chain(i) = SHA-256(chain(i-1) ‖ index ‖ term ‖ payload hash)`, with index and term as 8 bytes little-endian and `chain(0)` all zeros. The payload is the Raft entry's data, so the chain does not depend on the entry format.
  - `Save` computes it from `chain(i-1)`. A re-written index replaces the chain from there on.
  - The snapshot descriptor records the chain at its index.
- **At open.** The member checks every live record's payload hash and chain, starting from the newest snapshot's chain. The record at the snapshot's index must carry that chain.
  - A record with a good checksum but a wrong payload hash or chain is refused, naming the segment, offset and index. That holds wherever the record is, so it is never taken for a torn tail.
  - A record below the snapshot whose predecessor is not in the live segments is taken as the starting point.

**What the member can detect now, and what it cannot.**
- **The earlier rules still hold.** A torn tail is only the last, incomplete record of the last segment. A complete record after a bad one, or a cut below the clean-stop marker's index, is refused.
- **New: re-chained or edited records.** A record that was replaced, edited and re-checksummed, or moved is refused, wherever it is.
- **Still undetectable: the whole log cut short after a kill.** With nothing after the cut and no clean-stop marker, a cut at a record boundary or inside the last record looks exactly like a torn tail on one member. The quorum covers it once there are three members.

**Sealing and retention.**
- **Sealing.** `Compact` moves the segments wholly below the snapshot into `raft/history/` and syncs that directory. Sealed files are never written again.
- **Retention.** Retention then removes the oldest sealed segments while they are older than `--log-keep-age` or together pass `--log-keep-bytes`.
- **Defaults.** 7 days and 8 GB, with `--log-segment-bytes` at 64 MiB. They are settings: `member.Options.Log`, which is a `raftlog.Retention`, and three server flags.
- **Status** shows `log_kept_first`.

**`nextgen log verify --dir D` and `log read --dir D --from I [--to J]`** (`cmd/nextgen/log.go`, `internal/store/raftlog/verify.go`).
- **What they read.** Files only, sealed then live segments in sequence order.
- **`verify`** checks every record's checksum, payload hash and chain. It prints the range, the segments and bytes, whether the chain was checked from `chain(0)`, and the last chain value. Otherwise it prints the first bad segment and offset, with the index, or "the record after index N" when the checksum is bad.
- **`read`** unwraps the member's envelope: version 1, then a 16-byte proposal ID. It prints the entry's JSON.

**Refusing format 1.**
- **The check.** `raftlog.CheckFormat` reads every segment header, live and sealed, and every `snap/*.snap`, before anything else. `member.Open` calls it first, before the directory lock, the clean-stop marker or any file opened for writing.
- **The message.** The server prints the plan's one line, with `nextgen:` in front.
- **Step 11 checks it.** It sets a live segment's version to 1 after a clean stop. The refusal is one line, and every file, `CLEAN` included, is byte for byte unchanged.

**Step 11** (appended to `scripts/stage1.sh`) is as the plan lists, on a fresh member with 4 KiB segments.
- **Order.** It stops the main server and starts the fresh member. At the end it restarts the fresh member, so the final `stop` works.
- **What the run showed:**
  - 51 sealed segments;
  - `log verify` from `chain(0)` over indexes 1 to 203;
  - `log read --from 3 --to 3` prints the bootstrap;
  - a flipped byte named by `log verify` at its record's offset;
  - `--log-keep-bytes 1` empties `raft/history` and moves `log_kept_first` from 1 to 206;
  - the format 1 refusal.

**The kept log's size per entry,** measured in step 11:
- **All entries.** 203 entries took 291,332 bytes, 1,435 bytes an entry.
- **The script's own applies,** without the first segment and its bootstrap: 1,335 bytes an entry on disk.
- **The payload.** One workload put's entry is about 1.3 KB of JSON. So these entries are about 30 % above the plan's assumed 1 KB. At that size, 8 GB holds about five and a half days at the home cluster's 12 entries a second, not a week, and about 5.5 hours at 300. The defaults stay as they are.
- **The format's own cost** is 64 bytes a record of hashes, plus the existing 9 bytes of record header, the 17-byte envelope and the hard-state record each save writes.
- **Not measured:** larger segments. The 4 KiB segments add a header and a hard-state record every three or so entries.

**Ported into the main tree:**
- **Whole files:**
  - `internal/store/raftlog/raftlog.go`, rewritten;
  - `internal/store/raftlog/verify.go`, new;
  - `cmd/nextgen/log.go`, new.
  - `internal/store/member/snapshot.go` needed no change.
- **Hunks in `internal/store/member/member.go`:**
  - `Options.Log raftlog.Retention`, after `DBCheck`;
  - `raftlog.CheckFormat(dir)` at the top of `Open`, before `os.MkdirAll`. A's marked call was not there yet; A's `store_meta` check can follow it.
  - `OpenSynced(dir, peekCleanIndex(dir), o.Log)`;
  - `Status.LogKeptFirst`, and its value in `Status()`.
- **Other hunks:**
  - `internal/store/store.go`: one line, `add("log_kept_first", ms.LogKeptFirst)`, after `add("snapshot", ...)`.
  - `cmd/nextgen/main.go`: one line, the `"log"` mode.
  - `cmd/nextgen/server.go`: the `raftlog` import; three flags in the usage line; the three flag definitions before `--db-check`; `o.Member.Log = ...` after `o.Member.DBCheck`; and the `FormatError` line in `runServer`.
  - `scripts/stage1.sh`: `STEPS` defaults to include 11; `EX11=$WORK/w-template.json` after `D=$WORK/main`; step 11 before the final `stop`.

**Checked in the main tree:** `go vet ./internal/store/raftlog ./internal/store/member` passes. `./cmd/nextgen` does not build yet, because of slice 1's `internal/view` errors, which are not in this slice.

## Build log: slice 1

**Built.**
- **Entry format 2.** `entry.Format = 2`. Each entry carries `time` (commit time, Unix ms) and `running` (running time, ms). Writer, agent, actor and controller are identities everywhere: rows, history rows, changesets, approvals, request keys and decisions. `Row.Source` (`path:line`) is kept on the object and is not in the canonical diff. Decoding refuses unknown fields, which halts the member.
- **Stamping.** `store.Commit` stamps both times inside a new `member.ProposeFunc`, under a lock held until raft takes the proposal, so log order is stamp order. The applier halts the member if either time goes back, and writes `store_log`.
- **Actors and grants.** Two seed kinds, so the seed has 10. The seed makes actors for the release and the five controllers. At each start, after the seed and before the API serves, enrolment makes the actors and grants match the token file. It writes one changeset per new or changed actor and one retiring the actors whose lines are gone, grants first. Only the release's actor writes actor and grant objects; anyone else is refused `P0402`. `authz.Grants` reads live grants at each request: admin on the root allows everything but a node session; node allows a node session.
- **Tokens.** Each line holds the actor's identity, type, name, an agent's person and roles. `token add` prints the identity and reuses it for a second token of the same actor. `token remove --file F (--person P [--agent A] | --node N)` removes lines; the actor is retired at the next start, and a person added again is a new actor.
- **An approval is for a named proposer.** `approve --for PERSON` defaults to the approver. The approval entry and its row carry the proposer (`for_actor`). The approval's diff is evaluated as the proposer. Apply by any actor whose writer is not the proposer is refused `P0704`, naming the proposer. The approver gains no ownership. Self-approval is allowed in the first build.
- **Verdicts.** A failed entry's reason starts with its verdict: `prev` (the tripwire), `identity` (a primary key), `name` (the live-name index) or `other` (any other data error). An `other` entry is still rolled back and recorded as failed, and the member keeps running. Status shows `failed_prev`, `failed_identity`, `failed_name` and `failed_other`.
- **Environment errors are not verdicts.** Today the member's transaction records an I/O or disk-full error as `txn.fault`; `applyOne` treats it as fatal, so the process exits before anything is recorded, and the restart replays the batch.
- **Refusing an old store.** The token file is read before the store is opened. Then come B's segment and snapshot header checks (`raftlog.CheckFormat`, which covers `snap/*.snap`), then a new read-only check of `store_meta`. A store refused at `store_meta` was left byte-for-byte unchanged in a hand check. `createStoreTables` writes format 2, and `readApplied` refuses any other.
- **Status** gains `cluster_version` (the release's, 1) and `commit_lead_ms`. The API adds `writer_id` and `source` to objects, and `get --field source|writer_id`. `apply -f` fills in each change's file and line.

**Departures.**
- **Stamping is in the store's commit, not admission's propose path.** The seed and enrolment commit without admission's queue, and only a lock around the proposal itself keeps log order equal to stamp order. This adds `ProposeFunc` and `proposeMu` to `member.go`, a file shared with B.
- **An actor object's name is its identity,** with the display name in a `display` field. Object names allow only `[a-z0-9-]`, and a person, an agent and a node may share a name. A grant is named `<role>-<actor identity>`.
- **`for`, `actor` and `tenant` hold identities as text, not references.** A reference resolves by name, and actor names are not unique.
- **An agent's person is created if the token file has no line of their own,** with no role.
- **Controllers' and the release's identities** are found by display name among the seed's actors, and cached.
- **Step 6 uses `by-second`, made from `d.json`, not a new `second.json`.** `examples/stage1/second.json` already exists: step 10 has owner write a workload named `second`, which a second-owned object would block. No example file was added.
- **`approve --for` names a person.** An agent or a node cannot be named as a proposer.

**Wrong in the plan.**
- "Stamp in admission's propose path" would leave the seed and enrolment unstamped, and does not hold log order to stamp order.
- `examples/stage1/second.json` is not new (above).

**For the owner.**
- **The fourth verdict.** The plan's "any other error halts the member" is not built; it reverses an earlier finding. `other` is recorded and counted instead. Deciding to halt on it is one line in `store/apply.go`.
- **Verdicts are read from SQLite's error text** (`UNIQUE constraint failed: ...name` or `...id`). A driver that words them differently would put every conflict under `other`.
- **A retired actor named again in the token file stops the start.** It cannot happen through `token add`, which makes a new identity once the old line is gone, but a hand-edited file can do it.
- **Self-approval** is allowed in the first build, as asked.

**Runs, in the dev pod under `/work/found-1`.** `scripts/stage1.sh` passed, all 11 steps. `scripts/stage2.sh` passed at its default scale. `STEPS="6 7" scripts/stage1.sh` passed and printed both new refusals: `P0401 by-second: its writer is second (retired)`, and `P0704 approval ... is for second`, once for loop and once for owner. By hand, an old token line and a `store_meta` of format 1 were each refused in one line, and the store's files were unchanged.

## Build log: slice 3

Built on HEAD 1b88850.

**Built.**
- **The cluster's running time.** `runclock.Clock` gains `SetBase`, `Cluster` and `LastResumeCluster`. The server starts the clock before it opens the store. Once the log is applied, it sets the base from the last applied entry's `Running`, and prints "running time continues from N s". The store stamps each entry's `Running` from `Cluster()`, never below the last entry's. This replaces slice 1's process time (`store.Options.Clock`).
- **Progress deadline.** It is the running time of the entry that made the outcome (`out.Index`, its changeset's entry), plus `ProgressDeadline`, or the last resume plus `Grace` if that is later. Both are in running time. `out.ID.Time()` is gone.
- **Backoff.** `backoff_until` is gone from the instance kind. A backoff ends at the running time of the entry that wrote it (`inst.Index`), plus `backoff_ms`. `view` shows `retry_in_ms` from the same sum, and `view workload` prints "next retry in N s".
- **Damping.** A rebuilt bucket reads the running times of its transitions' entries, not `ID.Time()`. The buckets keep their `time.Time` API: running times are placed on a line by `runclock.At`, and every `now` the controllers and the view pass comes from the same line.
- **`View.RunningAt(index)`** reads an entry's running time from `store_log`. Controllers and the view read no wall time.
- **Suspend.** Each reading compares the wall clock's movement, read with `Round(0)`, with the monotonic clock's. When the wall clock is ahead by more than the threshold, that is a pause with cause `wall`. It counts as a resume, so the grace restarts. `debug clock` prints the cause of each pause.

**Departures.**
- **A wall pause is not subtracted from running time.** The monotonic clock never counted the sleep, so running time already leaves it out. Subtracting it again would move running time back. So `running_lag_ms` counts only monotonic gaps.
- **`store.go` holds a small hunk:** the `Clock` option and two lines in `stamp`. It is a file B also edits for slice 5.

**Steps 5 and 7.** Neither waits on a deadline: both wait for convergence or a generation. A deadline that leaves out downtime does not change them. Both passed unchanged.

**The laptop sleep test (the owner's).** Run natively on the laptop:
`bin/nextgen debug clock --for 5m`, then sleep the machine for at least 60 s and wake it.
A pass, with this build, prints one line like
`pause 63.2 s, cause wall (the wall clock moved 63.2 s ahead of the monotonic clock, which moved 0.1 s; resumed 14:02:11.480)`,
and the end line counts 1 pause. If the monotonic clock kept running through the sleep, the line says `cause monotonic` instead. Either way the pause is found; the cause settles finding 9. With a build from before this slice, a sleep that stops the monotonic clock prints no pause.

## Build log: slice 4

Built on 1b88850. The handshake now carries a version range, as the plan's slice 4 writes it.

**What changed:**
- **The hello** carries `protocol_min`, `protocol_max` and `release`. **The welcome** carries `protocol` and `cluster_version`. A hello that sends none of the three reads as version 1 of release 1, so an agent from before ranges still negotiates.
- **`nodeproto.Pinned`** holds version 1's schema hash. `debug protocol --check` fails when the schema's hash is not the pin of `ProtocolMax`, and says to add the next version.
- **`nodeproto.Negotiate`** picks the highest version both ranges hold. Then it refuses in this order:
  - S0106 when there is no version in common, naming both ranges;
  - S0105 when the schema hash is not the chosen version's;
  - S0107 when the agent's release is below the cluster version minus one.
- **The session registry** reads the cluster version from the store at start. A hello is now negotiated after the "starting" check (S0104), because the cluster version is not known before it.
- **The fake** has two hidden flags, `--protocol MIN-MAX` and `--release N`. A fake whose release is above the cluster version plus one logs `takes no work` after the welcome, closes, and asks again after the reconnect cap. It reports nothing.

**Step 8 adds four checks.**
1. (c)'s own `--check` names the pin.
2. A fake offering 2-2 is refused S0106.
3. Step 8 builds a control plane as release 3, with a build overlay on `internal/release`, on a store of its own. A release 1 fake is refused S0107: "the agent's release 1 is below the cluster version 3 minus one".
4. Against the same release 3 control plane, a `--release 5` fake takes no work.

The step needs one more build, and it does not use the main server's store.

**Results, in the pod:** `STEPS=8 scripts/stage2.sh` and the whole `scripts/stage2.sh` both pass, with no step skipped.

**Limits:**
- Only version 1 exists, so the step never chooses a version below the newest. It does not show a version older than the newest one still being served under its pin.
- The cluster version is read once, at start. A finalize that raises it while the server runs would need the registry to read it again. Finalize is not built.

**Runs, in the dev pod under `/work/found-3`.** `scripts/stage2.sh` passed at its default scale, steps 1 to 9. `scripts/stage1.sh` passed, all 11 steps. The tree copied to the pod held B's slice 4 work in progress as well. By hand on the laptop, `debug clock` with a SIGSTOP of 2 s printed `pause 2.0 s, cause monotonic`.

## Build log: slice 5

Built on 1b88850, in the main tree, beside slice 3. Under the coordinator's verdict rule, not the plan's "anything else halts".

**Verdicts, decided from data.**
- The applier decides all three verdicts from rows it reads in the entry's own transaction:
  - **prev**: the update matched no row at the previous revision. This was already from data.
  - **identity**: an insert's identity is in `store_objects`. The applier reads this before inserting.
  - **name**: an insert's live name is taken in its kind's table. The applier reads this before inserting. Decision kinds are skipped, because their names are not unique.
- `verdict` now reads a typed error. SQLite's error text decides nothing, so another driver or engine gives the same verdicts.
- Any other data error is `other`: rolled back, recorded as failed, counted as `failed_other`, and the member keeps running. That includes a unique-index error the applier did not check first, so a missing check shows up in status.
- A panic in the applier is now `other: panic: ...`. Before, it was recorded with no verdict, and no `failed_*` counter included it.
- Environment errors are unchanged. The member's transaction marks I/O, disk-full and the like as a fault, and the process exits before recording anything (`member/apply.go` needed no change).
- **Cost:** two indexed lookups per inserted row.

**SQLite's parts, marked.**
- A block at the top of `store.go` lists what is SQLite's own:
  - Status's engine figures;
  - `View.SchemaObjects` and `SchemaObjectsFor`;
  - `CheckFile`;
  - the checkpoint policy;
  - `Options.Member`;
  - the field caps.
- `Status.Engine` holds the schema-object count, the write-ahead log and checkpoint figures, the database syncs and the pragmas. The `status --field` names have not changed.
- The caps are now `kinds.EngineMaxFields` and `kinds.EngineMaxFieldID`. Their refusals say "the store's engine allows ...".

**`nextgen debug conformance --dir D`** (`internal/store/conformance`) uses `store.Store` and `store.View` only, on a fresh store. It adds one kind of its own and writes objects, then runs these checks:
1. **verdicts:** three crafted commits fail as `prev`, `identity` and `name`. The digest does not move, each counter rises by one, and `failed_other` stays at 0.
2. **replay:** the digest after Close and Open equals the one before.
3. **rebuild:** a child process (`--child`, hidden) commits 3 updates, takes a snapshot, commits 4 more, prints its digest and exits without Close. Open rebuilds (no clean-stop marker) to the same digest.
4. **subscribe:** from the applied revision, 7 successful commits arrive once each, in order. A failed commit between them does not arrive. After a snapshot, Subscribe from below the first index returns ErrCompacted, and from the first index it succeeds.
5. **history:** AsOf at every index the run recorded gives the digest taken after that commit. Each object's History has one revision per write, consecutive and in log order.
6. **times:** the commit and running times never decrease over the run, and the chain at an index is unchanged after a restart and after a compaction.

For check 6 the store gained `Store.Chain(i)`, the log's chain at index i, with ErrCompacted below the newest snapshot. The chain at the last index is no good for this: a restart appends an entry for the new term, so the last index moves.

The run takes about 1 s in the pod. Check 1 has been shown to catch a fault: a build where `verdict` always returns `other` fails with `FAIL verdicts: entry 9: want verdict prev, got "other: ..."`. The other five checks have not been tried against a broken store.

**Step 12** of `scripts/stage1.sh` runs the command, needs the six `ok` lines, and checks that the rebuild really rebuilt.

**Results, in the pod:**
- `STEPS=12 scripts/stage1.sh` passes, and so does the whole `scripts/stage1.sh`, steps 1 to 12. The whole `scripts/stage2.sh` passes too.
- The first full run failed at stage 1 step 6 and stage 2 step 1, because the name check also applied to outcomes, a decision kind. The fix was to skip decision kinds.

**Not done:**
- The digest covers the objects the run wrote, read by identity. The View has no "every object" read, so the digest is not over the whole database.
- Check 4 does not show delivery across a restart.
- The halt rule waits for the owner.

## Build log: fixes after the independent check

Built on 6d237e1. Three fixes in the kept log, each checked by the attack that showed it: `verify/attack/logcut.go` and `dbdamage2`, run from this working tree in the pod.

**1. A log cut short after a kill is refused (T1, T2, L2).**
- Before the log is opened, the member reads `state.db`'s applied index through a read-only connection. A file it cannot read gives 0, which is no evidence. The log adds the highest commit index any of its hard-state records holds.
- A log that ends below the clean-stop marker, state.db's applied index or that commit index is refused before anything is cut, in one line naming each one it fell short of. For example: "raft log: the log ends at index 222, but state.db has applied index 226: acknowledged entries are missing; refusing to start (--accept-log-loss starts anyway, dropping entries 223 to 226)".
- `server --accept-log-loss` starts anyway. It logs the entries it drops, and lowers the hard state's commit to the log's end.
- **In logcut,** T1 (the last live segment deleted), T2 (two records short) and T3 (cut to 60 %, dbdamage2's L2) are refused after a kill and after a clean stop. With the override, all three start and say what they dropped. dbdamage2's L2 after a kill is refused too.
- **What this still cannot see:**
  - A cut that also took state.db's newer pages with it, as after a power loss with the relaxed sync: state.db's applied index then falls with the log.
  - A cut within entries that were written but never committed or applied.
  - Any cut when state.db is missing or unreadable and the cut also removed the hard-state records past the new end.
- On one member these look like a torn tail. Only a second member's log can show them.

**2. Missing history is named, not taken for retention (H4, H5).**
- Before retention removes any sealed segment, it writes `raft/retained` and syncs it. The file records the first index it keeps and chain(first − 1), read from the segments it is about to remove. Without the file, nothing was ever removed, and the kept log must begin at index 1 after chain(0).
- At start, a kept log that begins above the recorded index, or whose first record does not chain from the recorded value, is named on stderr and in status as `log_history`. Start does not refuse: sealed history is not read at start.
- `log verify` fails and names it. When retention has run, it checks the chain "from the chain retention recorded before index N".
- **In logcut:**
  - H4 (history deleted) gives "history missing: the kept log begins at index 146, but retention has removed nothing".
  - H5 (oldest half deleted) gives the same at index 71.
  - H1 to H3 are still named.
- Step 11 now checks that the kept log still verifies after retention, chained from the record, with no `log_history` in status.

**3. The entry's type is in the chain (R5).**
- `chain(i) = SHA-256(chain(i-1) ‖ index ‖ term ‖ type ‖ payload hash)`, with the type as one byte.
- Stores are disposable until v0.1.0, so the segment format stays 2. A store written before this change fails its chain check at the first entry.
- R5 (a put turned into a voter change, checksum recomputed) is now refused at start and named by `log verify`.

**Not fixed, by design: R4.** An edit with every later chain recomputed passes on one member, after a kill or a clean stop. The chain shows that a log is consistent with itself, not that it is the log that was committed. Telling them apart needs a quorum, or an anchor kept outside the member. ADR-facing text must not claim that the chain detects a rewritten log.

**The attack's expectations** (`verify/attack/logcut.go`):
- T cases now count as broken unless refused, and there are three override cases.
- R4 is reported as a known limit and not counted.
- Two cases whose mutation missed its target are reported and not counted. U2 found no `"workload"` to rename. R6 removed a hard-state record, which holds no state.
- `lcChainNext` takes the type, so R4 still recomputes a valid chain.
- With these changes, logcut and dbdamage2 both report "the claim held".

**Results, in the pod:** `STEPS="1 11 12" scripts/stage1.sh` passes.
