# Group 1: choices left for the owner

Each choice below is the `## Open` bullet at the end of the named ADR. The evidence links are to the results notes in `docs/research/`. After them: choices already written into the ADRs on the verifiers' wording that the owner may still want to see, requirements stated without a mechanism, findings not folded in, and evidence that could not be reconciled.

## Open choices

### ADR 0004: tenants and a kind migration that rewrites their objects

- **Choice.** Whether tenants whose objects a root kind's migration rewrites must approve the kind change, or are only told.
- **Told only.** Built: the plan for the kind change groups the rewrites by tenant; another tenant sees nothing beforehand, then finds an outcome `converged: shape-only rewrite`, a history entry by the migration actor, and a warning (W0301) on its next apply. Cost: a tenant has no say before its objects change. Evidence: [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md), round 2 verification, "Other tenants' objects".
- **Approve.** Not built. Cost: any one tenant can hold up a kind change for every tenant that sees the kind. ADR 0002 (Group 2) also bears on this.

### ADR 0008: reusing a retiring object's name

- **Choice.** Whether a name can be reused while the object that held it is still retiring.
- **Keep the name until the retirement completes.** Holds in the admission model (`retire_g7_refuse`). Cost: a recreate under the same name waits for the whole retirement, which can be long while a node is away; this sits uneasily with 0008's own scenario "delete and recreate under one name with a late report from the old instance's node". Evidence: [spike-admission-model.md](../../docs/research/spike-admission-model.md), G7 and verification item 6.
- **Reuse at once, names unique among live objects only.** Also holds (`g7_allowname_liveunique`, 338 states); identities keep the two objects apart. Cost: two objects share a name for a while, and anything resolving a name must skip the retiring one. The verifier calls the "keep the name" variant a design choice, not a forced fix.

### ADR 0008: start order of callers and callees

- **Choice.** Whether a workload waits for the workloads it calls to be ready before it starts.
- **Start at once.** Built and run on the real node: `web` starts with `api`, the plan warns (W0201, W0202), `web` gets R0107 naming `api`'s R0102 only if `web` itself is not ready by its deadline, and it ends by itself when `web` becomes ready. Cost found by the verifier: a cycle in which neither is ready shows each naming the other and hides the real fault, and a caller that stays ready while its callee is down shows nothing. Evidence: [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md), round 3 decision 7 and round 3 verification breaks 3 and 7.
- **Wait.** Not built. Cost (reasoned): the wait must itself be reported or it hides the cause, and a cycle of calls never starts.

### ADR 0017: telling a caller that is still ready

- **Choice.** Whether a caller that is still ready is told when a workload it calls stops being ready.
- **Only when the caller itself is not ready.** Built. Measured cost: a caller that keeps accepting connections while its callee stops listening stays ready with no diagnosis. Evidence: [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md), round 3 verification break 3.
- **Always, as a warning on the caller.** Not built. Cost (reasoned): callers that do not need the callee, or have a fallback, are flagged for a failure they do not have, which is a guess 0017 says a diagnosis must not make.

### ADR 0020: how an expansion reaches the layout

- **Choice.** How release N+1's expansion reaches the layout before finalize, so that rollback until finalize still works. The implementer and the verifier disagree; both fixes hold in the model.
- **Limited forms (fix B, verifier's pick).** Expansions are only forms every N binary applies and keeps blindly (a new table, a new nullable column), in an encoding every release can apply, applied by their own entry before finalize; reads of new fields turn on at the finalized cluster version; finalize recomputes N+1's derived fields on rows N wrote after the expansion. Holds (`generic1`, `generic1lag`, and at releases 0 to 2 `x-generic2-window`, 951,126 states). Costs: renames, type changes and new constraints cannot be expansions (ADR 0002 already splits them into add and drop); the "N preserves fields it does not understand" clause becomes load-bearing (without it `generic1np` fails). Gains: rollback keeps working, and a large backfill can run in chunks before the point of no return.
- **In the finalize entry (fix C, implementer's pick).** The finalize entry itself applies the expansion, as one entry. Holds (`onefinal1lag`); written as two adjacent entries it fails (`atfinal1lag`). Costs: nothing can use the new layout before finalize; a backfill too large for one entry cannot be chunked after finalize without a second switch (the verifier's M4b fails even without lag). The implementer's claimed cost "a failing expansion is found only at finalize" is wrong: the leader evaluates before proposing. Acceptable if benchmark B3 shows realistic backfills fit in one entry.
- Neither was finished at two releases with lagging members (about 19 M and 23 M states in 10 minutes, no violation). Fix A, refusing N once the expansion is logged, is rejected in the ADR (`refuse1storm`). Evidence: [spike-upgrade-model.md](../../docs/research/spike-upgrade-model.md), G2, "The recommendation", "Corrected ADR 0020 sentences".

### ADR 0027: quota and decisions

- **Choice.** Whether quota is charged when declared objects are admitted (declared count plus rollout surge), so decisions only allocate within what their declared object holds.
- **Charge at admission.** Reasoned, then modelled by the verifier: `decisions_charged` holds and the approved plan is never refused by a decision. Costs: surge headroom stays reserved while no rollout runs; a machine-rate writer of declared objects (an autoscaler raising a declared count, a Git sync) still refuses an approved plan (`decisions_declared_rival`). It stops starvation by decisions only.
- **Leave quota as it is.** `decisions_admitted_probe`: a decision admitted between approval and apply takes the last unit and the approved plan is refused; nothing stops it repeating, and the fair queue (ADR 0022) orders writes, not headroom. Evidence: [spike-admission-model.md](../../docs/research/spike-admission-model.md), Q4, "Reasoned claims".

### ADR 0028: what makes an outcome fail

- **Choice.** What turns a target's outcome to failed.
- **The first diagnosis for its revision.** Built: the outcome fails when a diagnosis opens for its revision and stays failed after recovery (`web`'s changeset stays failed while `web` is ready). Cost: a rollout that fails once and recovers is recorded as failed. Evidence: [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md), round 3 decision 6.
- **A progress deadline.** Nomad's `progress_deadline` (default 10 min, reset when an allocation turns healthy). Cost: a real failure is reported only when the deadline passes. Evidence: [state-model-prior-art.md](../../docs/research/state-model-prior-art.md), Nomad, "Allocations and deployments".

## Written into the ADRs on the verifiers' wording, which the owner may want to revisit

- **ADR 0027, rejections.** The ADR says a rejection is not stored and is not final. Storing every rejection under its ID also holds (`pipe_rs`, `reject_stored`) and makes a rejection final, at a log write per rejection at machine rate and a burned ID; it is listed as a rejected option. The supervisor log directs the verifier's wording.
- **ADR 0027, request IDs.** The ADR requires IDs ordered per actor, because the expiry high-water mark works only then. With random IDs there is no high-water mark.
- **ADR 0027, a new leader.** The ADR allows either rebuilding the admission view from the leader's own uncommitted entries at election, or admitting nothing until they commit; both hold (`leader_rebuild2`, `leader_wait`). The first build, which admits only when nothing is pending, is the second.
- **ADR 0020, restores.** The ADR says a restore to before a finalize either re-applies that finalize or requires binaries that support the restored cluster version, and the restore's plan says which (verifier's sentence). The implementer had made "the cluster version is a floor" forced; the verifier calls it one policy of two, and "behavior never flips back across a restore" a new requirement. ADR 0009 (Group 2) carries the restore rule.

## Requirements stated without a mechanism

- **ADR 0028, damping.** Diagnoses of one workload open and end at a bounded rate, and failures in a row are not reset by a brief ready. Measured without it: a flapping workload wrote 15 diagnosis entries a minute without bound; a process that crashed 4 s after each ready restarted about every 10 s and wrote about 24 log entries a minute for ever, labelled "exits on start". The bound and the reset rule are not chosen.
- **ADR 0028, session order.** Sessions stay ordered across a control-plane restart. Measured without it: after `kill -9` the replaced session registered first and its report wrote R0104. Where the order is kept (the log, or local durable state) is not chosen.

## Findings not folded in (recommendations, not measured)

These belong under design.md's open questions as "Recommended answer (not yet decided)", or to other groups' ADRs.

- [state-model-prior-art.md](../../docs/research/state-model-prior-art.md), for ADR 0027: the admission re-check should be the same function the plan ran (Nomad's worst bug class came from two feasibility implementations); gangs need all-at-once admission and a partial commit should be a recorded outcome.
- Same note, for ADRs 0027 and 0017: a declared diagnosis for "decision rejected at admission N times", naming the node and the check, and a breaker that stops the loop.
- Same note, for ADR 0028: a stated cursor retention, an explicit reset and a reset metric for the durable feed; Nomad's blocking query as the simplest watch; ADR 0003's damping should name a bound on decisions per object per minute; for explain after a controller upgrade, a decision records the controller's version (Borg's Fauxmaster).
- [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md), round 3 decisions recommended as built but not decided: `ready_within_s` as a workload field (default 10 s); no liveness rule; one open diagnosis per workload keyed by code and revision; the control plane picks every address; an IPv4-only listener is not ready (R0105); `memory_mib` is both reservation and limit; restart backoff 5 s doubling to 5 min.
- [spike-query-security.md](../../docs/research/spike-query-security.md), N4: an offer that names an id exposes every past version of that id; the suggested fix "offers and grants are tenant- and time-scoped, never id-wide" bears on 0008's offers but was not in this group's sources and is not in the ADR.
- Round 2 of the tracer: the server must declare which kinds and fields its own code reads, and the leader should refuse changes to them. That is ADR 0001 and 0002 (Group 2); ADR 0004 only states that kinds, like every object, have one writer.

## Evidence I could not reconcile

- **Two agents claiming one node name** (tracer round 1 break 13) is still open: the newcomer takes over and the first exits after about 20 s. Nothing says whether that is right; it depends on node identity and authentication (ADR 0014, Group 3). ADR 0028 lists it as a scenario only.
- **Callers' diagnoses ending before the cause's** in a chain (round 3 verification break 8) was seen on the fake node, which lets callers see the callee ready before the control plane's freshness rule does. Whether it happens on a real node, and whether it is wrong, is not settled; ADR 0017 lists the chain as a scenario without an expected order.
- **One writer rests on actor authentication.** P0401 held only for honest clients because the actor was an unauthenticated header. ADR 0004 says the check is only as strong as authentication; how the actor is authenticated is ADR 0022 and 0025.
- **The admission model's limits.** ApplyIsApproved compares labels, not committed rows; multi-operation changesets, ADR 0008's same-changeset exception for deleting a referenced object, several tenants, delegation and provider operations (G10) were not modelled. The ADR 0027 sentences rest on single-operation requests.
- **Superseded outcomes.** ADR 0028 says a superseded target names the changeset that superseded it; the prototype names the changeset of the current revision instead, which the verifier calls slightly wrong. The ADR now says "the changeset that first replaced it".
