# Admission model: plan

Track `admission-model`. Results note: `docs/research/spike-admission-model.md`. Follow `experiments/OVERNIGHT.md` (where you may write, privacy, one TLC run at a time). The laptop only; no cluster. Before you start, read ADR 0027, ADR 0008 (references, retirement, names), ADR 0022 (first paragraph: quota and the fair queue), ADR 0009 (the leader evaluates once and replicates row results; the log entry format), the "Admission" paragraph of `docs/design.md`, and the CONTEXT.md entries Changeset, Plan, Approval, Policy, Decision, Reference, Retirement, Identity, Actor, Tenant.

## Questions

1. Under the rule as written, do these hold? Q1 a tenant's quota is never exceeded. Q2 a resolved dependency's target is never retired while the referrer remains. Q3 a name is unique within a tenant. Q4 what is applied under an approval is exactly the approved diff. Q5 each request ID is applied at most once, and every reply for one ID carries the same result, including across a leader change.
2. The rejected design (the leader checks each proposal against applied state only): print the counterexample in which two plans each take the last unit of quota.
3. What does ADR 0027 leave unspecified? Each choice the model forces is a finding. Where the rule as written breaks an invariant, find the smallest change that restores it.
4. Informally: can machine-rate decisions keep a person's approved plan from ever applying?

## Tool: TLA+ with TLC (verified for this track, 2026-12-08)

Use the jar the fencing track installed; do not reinstall it. TLC 2026.12.06 on Temurin Java 25.0.4. A smoke spec run from this folder, through the jar's relative path with `-workers 3`, printed a planted quota violation as a 3-state trace in 0.4 s, and its passing twin printed `Model checking completed. No error has been found.`

Write `tlc.sh` here. It waits until no other TLC run is going, as OVERNIGHT.md requires:

    #!/bin/sh
    # Usage: ./tlc.sh NAME [MODULE]   checks MC_NAME.cfg against MODULE.tla (default Admission), boxed at 10 minutes
    name=$1; mod=${2:-Admission}
    mkdir -p out states
    while pgrep -f tla2tools >/dev/null; do sleep 15; done
    rm -rf "states/$name"
    timeout 600 java -XX:+UseParallelGC -Xmx6g -cp ../fencing-model/tools/tla2tools.jar tlc2.TLC -workers 3 -deadlock \
      -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" "$mod.tla" > "out/$name.log" 2>&1
    echo "exit=$? $name"
    grep -E "Error:|violated|No error|distinct states|depth of the complete|Finished in|Semantic|Parse" "out/$name.log" | head -12

- `-deadlock` turns deadlock checking off (a bounded model stops when its bounds are hit). Exit 0 is a pass, 12 an invariant violation; anything else is a spec or config error, so read the log.
- A `CONSTRAINT` or `INVARIANT` in a cfg must name an operator defined in the module, not an expression. TLC checks invariants on a successor before a `CONSTRAINT` prunes it, so put every bound in the action's guard; the smoke test reported a false violation in a state its constraint had excluded.
- Where a variant needs its own definitions (a client script, say), write `MC_<name>.tla` that `EXTENDS Admission`, bind constants with `CONSTANT Script <- ScriptQuota` in the cfg, and run `./tlc.sh <name> MC_<name>`.
- Put `states/` in a `.gitignore` here. `-simulate num=200000` is a last resort and must be labelled as simulation in the note.
- Docs: TLC options at https://github.com/tlaplus/tlaplus/blob/master/general/docs/current-tools.md; syntax at https://learntla.com; message sets as in Lamport's `Paxos.tla` in https://github.com/tlaplus/Examples. Reading `../fencing-model/Fencing.tla` for idioms is fine; do not edit it.

## Model sketch (one module `Admission.tla`, variants by constants)

Level: one tenant; one leader at a time; Raft treated as solved and not modelled. The committed log is a sequence. The leader evaluates each proposal once and the entry carries its row results (ADR 0009), so committing an entry applies its rows; nothing is re-run on commit. A leader change keeps some prefix of the uncommitted entries (they may have reached a majority) and drops the rest; this is the only Raft fact the model needs.

Constants: `Clients` ({c1, c2}; c3 only where named), `Names` ({t, x}), `Ids` (three identities), `Quota` (1), `Nodes` ({n1, n2}, the nodes that can lead), `Script[c]` (each client's requests, set per variant so a run explores only the race it is about), the bounds below, and the switches in the variant table.

Variables:
- `db`, the applied state: `obj[i]` = [name, uses, ref (an identity, a name or none), resolved, phase ∈ {none, live, retiring, gone}]; `results` (request ID → result, written in the same commit as the rows); `hwm[actor]` (only in the `expire` fix).
- `log`: committed entries [rid, actor, rows, appr, result]. `pending`: the leader's accepted, uncommitted entries, in order.
- `leader`; `ov[n]`, each node's in-memory overlay, the state it admits against. The correct rule is `ov[leader]` = `db` with `pending` applied.
- `msgs`: a set that only grows, holding `Req(rid, body, appr)` and `Rep(rid, result)`, as in `Paxos.tla`. This models loss, delay, reordering and duplication at once, so a client retry needs no action: the leader may take any request again at any time.
- `approvals`: [id, actor, diff, policyVer, approvers]. `policy`: [ver, needApprovers]. Ghost `apprIds[a]`: the approved diff with every reference resolved to an identity, whatever form the canonical diff takes.
- Counters for the bounds.

Actions:
- `Admit(m)`, the leader takes a request. Request ID first: if `results` has it (or the overlay, per `DEDUPE`), reply with the stored result, or `conflict` if the body differs; if it is in `pending`, do nothing. Otherwise evaluate against the overlay (against `db` in the rejected design): the name is not held by a live or retiring object; each reference resolves to a live target (`RETIRING` decides whether a retiring target counts); a delete has no live referrer holding a resolved dependency; the uses held by live and retiring objects plus the new uses ≤ `Quota`; policy (below). Accept: append to `pending` with its rows and `results[rid]`, and update the overlay. Reject: reply `rejected` at once, or (switch `REJECTSTORED`) append an entry that stores only the result.
- `Commit`: the head of `pending` moves into `log` and `db` in one step; then `Rep(rid, [ok, rev])` joins `msgs`, where `rev` is the log index, so a second apply shows as a different result. Switch `EARLYREPLY` replies at accept instead.
- `LeaderChange(n, k)`: keep `pending[1..k]`; set `ov[n]` by `NEWLEADER`: `rebuild` (`db` plus the kept entries), `committed` (`db` only, while the kept entries are still pending), `stale` (whatever `ov[n]` held when n last led), `wait` (admit nothing until the kept entries are committed). `SERIAL` (the first build) admits only when `pending` is empty.
- `PlanApprove(c)`: plan the client's changeset against the leader's overlay and record an approval. The canonical diff names each reference by identity or by name (switch `DIFF`). The apply then goes out as a request carrying the approval.
- Re-plan at apply, inside `Admit`: recompute the diff against the overlay and compare it with the approval's. `POLICYCHECK`: `strict` (any change of `policy.ver` fails the apply), `results` (re-run every rejection-tier check, including the approver count under the current policy), `nocount` (re-run the checks but not the approver count).
- Environment, each bounded: `Retire(i)` (a delete commits a retirement; `Gone(i)` finishes it later), `Recreate` (a new identity under an old name), `PolicyChange(kind)` (unrelated: bumps `ver` only; relevant: raises `needApprovers`), `Decide` (a controller decision that takes one unit of quota; `DECISIONS`: `admitted` goes through `Admit`, `bypass` checks `db` only), `Expire(rid)` (`EXPIRE`: `forget` drops the stored result; `hwm` drops it but keeps the actor's high-water mark, and a retry at or below it gets `expired`).

Invariants:
- `QuotaOK` (Q1): the uses held in `db` ≤ `Quota`.
- `NoDangling` (Q2): no object holding a resolved dependency points at a target that is retiring or gone.
- `NameUnique` (Q3): no two live or retiring objects share a name.
- `ApplyIsApproved` (Q4): every log entry with an approval wrote exactly `apprIds` of that approval, and met the approver count in force when it committed.
- `AtMostOnce` and `OneResult` (Q5): each request ID changed rows in at most one log entry; for each ID, every `Rep` in `msgs` carries the same result (`expired` excepted in the `hwm` fix).
- `TypeOK`. Bounds live in the action guards (see the tool notes).
- Probes, expected to fail so that TLC prints a trace: `NoUnrelatedInvalidation` (no apply fails because of a policy change its plan did not depend on); `NoDecisionInvalidation` (no approved apply fails because a decision took the quota).

## Variants (one `MC_<name>.cfg` each)

| Name | Setting | Expect |
|---|---|---|
| `serial` | as written for the first build: one proposal at a time; results stored in the commit; one leader change | all hold |
| `pipe` | as written in general: pipelined, overlay of every accepted proposal, `NEWLEADER = rebuild` | all hold |
| `applied` | rejected design: pipelined, admit against `db` only | `QuotaOK` fails (two plans take the last unit). Rerun with the reference and name scripts for one `NoDangling` and one `NameUnique` trace |
| `leader` | `pipe` with `NEWLEADER = committed`, then `stale`, then `wait` | first two fail (G1); `wait` holds |
| `dedupe` | `pipe`, request ID checked against committed results only | `AtMostOnce` fails (G2) |
| `earlyreply` | `pipe`, reply at accept | `OneResult` fails across a leader change |
| `reject` | `pipe`; a request rejected by quota, the quota freed, the request taken again | `OneResult` fails as written (G3); holds with `REJECTSTORED` |
| `expire` | `pipe` with `EXPIRE = forget`, then `hwm` | `AtMostOnce` fails, then holds (G4) |
| `identity` | approve, then `t` retired and recreated, then apply; `DIFF = name`, then `identity` | `ApplyIsApproved` fails by name (G5) |
| `retire` | an approved plan refers to `t`, `t` retired before apply; and a new reference to a retiring `t` | G6, G7 |
| `policy` | `POLICYCHECK` = `strict`, `results`, `nocount`, with both kinds of policy change | strict safe, probe shows unrelated changes expire approvals; results safe; nocount fails `ApplyIsApproved` (G8) |
| `decisions` | `DECISIONS` = `bypass`, then `admitted` | bypass fails `QuotaOK`; admitted safe, and the probe shows a decision defeating an approved plan (G9) |

## Gaps to settle (the as-written reading first, then the alternative to test)

- G1 "Every earlier accepted proposal" across a leader change. As written, admission sees every accepted proposal, and the first build waits for the previous one to apply. Unsaid: what a new leader admits against while entries it inherited are uncommitted, and whether a node's overlay survives losing and regaining leadership. Test `committed` and `stale` against `rebuild` and `wait`. Likely fix: the overlay is rebuilt from the node's own log at every election, and a new leader admits nothing until an entry of its own term commits.
- G2 A retry that arrives while the original is accepted but not committed. As written: "stores the ID with the result in the same commit", which says nothing about IDs in flight. Test: dedupe on committed results vs on the overlay.
- G3 Rejections. As written, a rejection commits nothing, so nothing is stored; a retry after the quota frees up succeeds, and the client can hold both answers. Test: store rejections (a write per rejection, at machine rate) vs define a rejection as "not applied; a retry is a new attempt" and narrow the promise to applied results.
- G4 How long request IDs are kept, and what a retry after that gets. As written: nothing. Test `forget` (double apply) vs a per-actor high-water mark that answers `expired`. The log entry records the request ID (ADR 0009), so a lookup by ID in history is the other candidate; say which the model supports.
- G5 Names or identities in the canonical diff. As written: "the canonical diff"; ADR 0008 has the plan resolve names to identities. Test a name-based diff with delete and recreate between approval and apply.
- G6 A referenced object retired after approval. As written: re-plan at apply. Unsaid: whether a reference that resolved at plan and is unresolved at apply changes "the diff" (an unresolved reference is allowed by default). Test: the diff includes each reference's resolution state vs not.
- G7 A new reference to a retiring object, and a name still held by one. As written: a retirement makes "no new decisions"; silent on new referrers and on reusing the name before the retirement completes. Test: allow vs refuse for each.
- G8 Policy changes. ADR 0027: the approval records "the policies in force" and stands if "every rejection-tier check" comes out the same; design.md: apply fails "if anything that was approved has changed". Test `strict` vs `results`, and whether the approver count itself is re-checked (`nocount`).
- G9 Decisions. As written, "every precondition" is checked for every proposal; silent on whether controller decisions, at machine rate, take the same path and may defeat an approved plan. Test `bypass` vs `admitted`; with `admitted`, show the starvation trace.
- G10 (cut first) Provider operations. A separate `Provider.tla`: a controller records an operation ID, calls the provider, loses the reply and restarts. Invariant: one machine per decision. Variant: call before recording the ID.

## Bounds

Start: 2 clients, `Quota = 1`, 3 identities, at most 2 pending, 1 leader change (2 in `stale`), 1 policy change, 1 decision, 1 expiry, 2 requests per client. If a run passes 10 minutes or 6 GB: narrow that variant's scripts first; then remove delivered requests from `msgs` but keep replies, adding a `Retry` action bounded at 1; then at most 1 pending except in `applied`, `leader` and `dedupe`; then `SYMMETRY` over clients with equal scripts. State each reduction in the note.

## Steps (start to 05:30; then write up)

1. 10 min. Create the results note with the structure below; `tlc.sh`, `.gitignore`, `out/`.
2. 60 min. `Admission.tla` with quota, names, references and request IDs (approvals, policy and decisions switched off), `MC_serial.cfg` and `MC_pipe.cfg`. Done when both complete with no error inside 10 minutes and a planted bug (commit without storing the result) is caught. Record distinct states, depth and run time.
3. 20 min. `applied`. Done when the quota trace prints; write it in the note as numbered steps (who plans, what each leader check saw, the two commits).
4. 40 min. `leader`, `dedupe`, `earlyreply`, `reject`, `expire`.
5. 50 min. Approvals and policy: `identity`, `retire`, `policy`.
6. 30 min. `decisions`.
7. 15 min. `run.sh`: reruns every variant and prints one line each.
8. From 05:30. Finish the note: findings, ADR changes, rerun commands.

For each failure: write the trace and the smallest fix in the note, rerun with the fix, and record both runs. Add each result to the note as it lands.

## What to cut first

G10 (`Provider.tla`); then `earlyreply`; then `retire` (reason from `identity` and mark it "reasoned"); then the `admitted` probe in `decisions`. Never cut `serial`, `pipe`, `applied`, `leader`, or the Q1 to Q5 invariants.

## Results note structure (`docs/research/spike-admission-model.md`)

1. Questions (the four above).
2. Setup: TLC and Java versions, the laptop described generically, the bounds, the exact commands.
3. Model: one paragraph per abstraction (Raft solved, and a leader change keeping a prefix; the message set; row results never re-run; per-variant scripts) and what each leaves out.
4. Results table: Variant | Invariants checked | Result (holds / violated) | Distinct states | Depth | Run time | Trace file.
5. The rejected design: the quota counterexample as numbered steps; the reference and name traces in one line each.
6. Findings table: Gap | What the ADR says (0027, or 0008, 0009, 0022) | What the model forced | Smallest fix | Variant and trace.
7. Approvals: Interleaving (unrelated write, unrelated policy change, relevant policy change, retirement, recreate under the same name, decision) | Approval stands or fails, under each reading.
8. What could not be verified: changesets with several operations (ADR 0008's same-changeset exception), several tenants and inherited quota, delegation, the fair queue and throughput (benchmark B1), Raft itself, time (an ID window is a count here, not a duration), stale reads.
9. What this means for the ADRs: per ADR (0027 first, then 0008, 0009, 0022 as touched), the sentence to change and the new sentence.
10. How to rerun: `./run.sh`.
