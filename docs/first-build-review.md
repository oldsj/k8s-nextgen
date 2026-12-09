# Review of the first build as a foundation

An independent review of the design and of stages 1 and 2 of the [build plan](build-plan.md), made on 8 December 2026 at commit `002ef4e` by a reviewer who had not seen the work. The question was whether this is a good foundation to keep building on, and whether the remaining steps are the right ones. The findings are the reviewer's; nothing here is decided. Paths are relative to `experiments/first-build/` unless they start with `docs/`.

## Verdict

Yes, keep building on it, on conditions. The layering is real: SQL lives only in `internal/store`, log entries carry results and no SQL, and both demonstration scripts pass. But five things frozen into the log entry and row format are not settled, and the store's "go" was measured on a different code path from the one that was built. The remaining stages have the right content in the wrong order while the store is in doubt: the store-neutral work comes first.

**What was run.** `scripts/stage1.sh` passed in 32.6 s and `scripts/stage2.sh` in 2 min 36 s on an Apple laptop. One probe ran against a throwaway server. Everything else was checked by reading.

## Findings, ranked by cost if left

**1. Writers and actors are names, not identities.**
- Where: `internal/entry/entry.go` (`Writer string` on every row); `internal/store/schema.go` (`writer TEXT` on every table and history table, and requests keyed by `actor TEXT`); `internal/authz/authz.go` (principals come from a token file, not the store).
- Why it matters: [ADR 0008](adr/0008-identity-references-and-deletion.md) rejects names as identity for objects, yet a person removed and added again under the same name inherits every object and request-ID scope. Teams, delegation and grants ([ADR 0004](adr/0004-one-writer-per-object.md), [ADR 0022](adr/0022-control-plane-quota-and-authorization.md)) will need an identity here, which changes every row, history row and log entry.
- Stage 3 shows `writer` to queries and needs per-tenant read grants at the query's time. No grant exists: there is one admin role, and stage 3's list of what it builds does not add one.
- Do: before stage 3, make principals objects with identities, store identities as writer and actor, and add a minimal grant object. It is cheap now, because stores are still disposable.

**2. The list of fields the release reads is kept by hand and is already wrong.**
- Where: `internal/kinds/reads.go` lists workload fields 1 to 7 and 9. The server also reads `ready_within` (field 8) and `stop_grace` (field 10) by name, in `internal/view/read.go` and `internal/controllers/diagnoses.go`.
- Checked by probe: renaming either field is refused only by the temporary refusal "kind changes come in stage 3". Renaming `image` gets the real refusal.
- Why it matters: stage 3 lifts the temporary refusal. Its step 3 renames "a workload field the server does not read", and by this list those are exactly the two fields the server does read. The script would pass while readiness deadlines break.
- Do: derive the list from the code, or add a check that fails when a read by name is not listed, before stage 3.

**3. The type system stops short of what the design names, and no stage completes it.**
- Where: `internal/kinds/types.go` has scalars, enum, reference, list and map. Records, tagged unions, labels and secrets are refused. There are two classes, declared and decision; there is no observed kind.
- Why it matters: the workload has one `port` integer, while stage 4 probes "every declared port". Stage 3 designs migrations, the canonical diff and the table layout on flat fields, and [ADR 0012](adr/0012-sql-over-a-logical-schema.md) gives unions a tag column plus a column per variant. Stage 3 builds a current-state view for observations, and observations are only a map in memory.
- Do: before stage 3, build records and tagged unions, or decide they are JSON columns, and say what an observed kind is.

**4. There is no version or skew rule, while formats freeze.**
- Where: `internal/entry/entry.go` (format 1; any other halts the member). `internal/session/serve.go` refuses any agent whose schema hash differs, so the control plane and every node must be the same build. The store holds no cluster version.
- By reading: unknown JSON fields are dropped on decode, so an additive change without a format bump would make members store different kind definitions.
- Claim against code: the build plan calls leaving upgrades out safe. That holds only while every store and node is disposable. [ADR 0020](adr/0020-upgrades-expand-finalize-contract.md) needs agents one release behind.
- Do: write "stores are disposable until v0.1.0" into the build plan. Before stage 4 builds a real agent, add a cluster version to the store and to the handshake, a version range in place of hash equality, and a rule to keep unknown fields.

**5. The log entry carries no commit time, no history partition key and no source position.**
- Where: `internal/entry/entry.go`; the system columns in `internal/store/schema.go` have a log index and no time.
- Why it matters: stage 3 resolves "as of 03:00" to a log index. The only time today is the wall-clock millisecond inside each identity, which can step backwards. History is a full row copy per revision in one table per kind revision, decisions included, while [ADR 0009](adr/0009-sqlite-under-raft-in-process.md) and ADR 0012 describe time-partitioned tables dropped whole; a query compiler built on the present layout gets reworked. Stage 5 prints the source line of a declaration, and a change has nowhere to carry it.
- Do: add a leader-assigned, non-decreasing time per entry. Decide the partition key and where a source position lives, and whether it is in the content hash, before stage 3.

**6. The store's "go" was measured on a different code path.**
- Where: the sizing study used the spike's member with a synthetic applier, batched applies and no admission ([research/store-sizing.md](research/store-sizing.md)). The stage 1 plan says so: nothing measures throughput under admission's real entries.
- Measured in this review: the first build admits one proposal at a time, and a turn took 5.1 to 5.5 ms on an empty database, about 185 writes a second, on the same class of laptop that got a go at 300 a second.
- Inference: real entries cost more per decision than the synthetic one, because they also write a history copy and the object, decision and request records.
- Do: say so in the report. When measurement resumes, make one ten-minute run of the real stack on 200,000 objects. That is also the baseline any study of another store needs.

**7. Can the store be replaced? Yes today, at a known cost that stage 3 will raise.**
- Sound: only `internal/store` holds SQL, about 4,400 of 19,200 lines.
- The interface is `Store` (8 methods) plus `View` (about 25 purpose-built reads). No conformance suite or logical export exists, though ADR 0009 describes both.
- The Raft loop and SQLite are fused in `member`. The applier receives a SQL transaction, the log snapshot is a SQLite file, and the clean-stop marker hashes that file. Another embedded engine means rewriting `member` and `store`, about 3,500 lines.
- The code above the store depends on a replicated log, not on SQLite: cursors are log indexes, and session numbers carry the Raft term. A store without its own log must supply a commit index and a fencing term. That is the expensive swap.
- Stage 3's query compiler, and workers reading the database file from other processes, would be the most SQLite-specific code in the plan.
- Do: write conformance checks at the store's interface now, from the two scripts' invariants. Hold the tenant-query half of stage 3 until the store question is answered.

**8. "Adding members is not a redesign" is untested, and the upper layers assume the process leads for life.**
- Where: `internal/store/member/apply.go` is fatal on any Raft message. The session registry reads the term once at start. Admission waits for the log only at start. Damping buckets and evidence are process memory.
- Why it matters: two High findings were cases only a second member can catch. Stage 3's switch entry and cursor rules have leader-change behaviour that one member cannot show.
- Do: once the store is chosen, run a minimal three members (transport, a leader change with the process alive, a snapshot to a follower) before serverless Postgres and the MicroVM class.

**9. A machine suspend is probably not seen as a pause (inference, not run).**
- Where: `internal/runclock/runclock.go` finds pauses by gaps in Go's monotonic clock. That clock runs through a stopped process, which is what was tested, but not through a laptop or VM suspend.
- Effect: the progress deadline and backoff read the wall clock. After a suspend they see a forward step with no pause detected, so progressing outcomes would fail on resume. [ADR 0028](adr/0028-evidence-outcomes-and-watches.md) says "stopped, suspended, starved".
- Do: put both deadlines on the running clock with the remaining time stored, and test with one laptop sleep, before stage 4.

**10. The newest fixes were checked only by their builder.**
- This covers the four stage 2 fixes, the fair queue that follows the tenant tree, and the rebuild rule's damage attack. Each earlier independent pass found a High defect in the previous round's fixes. The two weak checks are still in stage 2's script.
- Do: one 45-minute independent pass over these fixes, and fix the two checks, before building on them.

## The remaining steps

The scope is right. The order should change.

1. **Next: a short foundation pass, no new stage.** Decide findings 1, 3, 4 and 5 in the ADRs and move to entry format 2. Fix finding 2. Add the conformance checks from finding 7. Run the independent pass from finding 10.
2. **Then stage 4, the real runtime.** It is store-neutral, it is where the prototype broke most, and it tests the node protocol before more depends on it. Settle first: the handshake's shape (with room for node keys even if TLS waits), clone detection, the clocks, and a command that removes a node.
3. **Split stage 3.**
   - 3a, now or beside stage 4: kind changes with one-entry migrations, history, as-of by time, and an admin-only budgeted read for demonstration step 5.
   - 3b, after the store question and a grant model: the tenant-query boundary, query workers, chunked migrations with the switch, and subscriptions. No step of the first demonstration needs 3b.
4. **Stage 5 stays last.** Only its source-position decision moves up.
5. **Missing from the plan:** three members; upgrade hooks; node identity; a grant object; the retention layout; records, unions and observed kinds; a load run of the real stack.

## The open findings

**Settle before more is built:**
- Who may apply an approval, and who is then the writer. With finding 1, before stage 3.
- A cloned agent identity. Before stage 4.
- Wall-clock deadlines. Before stage 4.
- Explain's in-memory evidence, which prints contradictory lines after a restart. Before stage 4 reruns step 7.
- The two weak script checks. Now.
- Another writer's reference pinning or resolving an object, and reads slowing writes. Before 3b: they become a security matter and a load matter once tenants query.

**Can wait:**
- Turns counted, not timed, and shares under the root.
- Request-result expiry and the retry after a tenant is deleted. The ordering contract is decided before any SDK makes IDs.
- The 4 MiB update limit.
- The 30 s stall exit, failing snapshots, a damaged newest snapshot, and the forged marker.
- CPU steal, a runaway writer and three members. These go with the store decision.

## Not looked at

- The networking, volume, isolation and gateway ADRs (0013, 0019, 0023 to 0026), and most research notes.
- The correctness of the log, the checkpointer, the fair queue and the canonical diff.
- The verifiers' attack code.
- Linux, unscaled stage 2, and any benchmark or fault run.
- Other stores.
