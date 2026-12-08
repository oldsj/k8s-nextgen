# Spike: a model of admission, approvals and request IDs (ADR 0027)

Status: done (2026-12-08). G10 (provider operation identity) was cut, as the plan allowed. Throwaway model in `experiments/admission-model/`.

## Questions

1. Under the rule as written, do these hold? Q1 a tenant's quota is never exceeded. Q2 a resolved dependency's target is never retired while the referrer remains. Q3 a name is unique within a tenant. Q4 what is applied under an approval is exactly the approved diff. Q5 each request ID is applied at most once, and every reply for one ID carries the same result, including across a leader change.
2. The rejected design (the leader checks each proposal against applied state only): print the counterexample in which two plans each take the last unit of quota.
3. What does ADR 0027 leave unspecified? Each choice the model forces is a finding. Where the rule as written breaks an invariant, find the smallest change that restores it.
4. Informally: can machine-rate decisions keep a person's approved plan from ever applying?

## Setup

- TLA+ checked with TLC 2026.12.06 on Temurin Java 25.0.4, on the laptop (an 8-core Apple M2, 24 GB). Two TLC workers, 3 GB heap, each run boxed at 10 minutes. Other tracks' TLC runs shared the laptop, so run times are indicative only.
- Bounds (unless a row says otherwise): one tenant, 2 clients, quota 1, at most 4 identities, at most 2 pending entries, 1 leader change, 1 or 2 requests per client, at most 3 writes by other actors.
- Runs were short (seconds), so by the supervisor's leave they ran as a third TLC process at one worker and a 2 GB heap, boxed at 2 minutes (`LONG=1 ./tlc.sh` restores the two-slot wait, two workers and a 10-minute box). The longest run, `combined`, took 86 s.
- No bound reductions from the plan's list were needed.
- Command: `cd experiments/admission-model && ./run.sh` (all variants) or `./run.sh <variant> ...`. `run.sh` writes `cfg/<variant>.cfg` and calls `tlc.sh`, which waits until fewer than two TLC runs are going on the laptop.

## Model

One module, `Admission.tla`, with switches for the variants; `MC.tla` holds the scripts and starting states.

- **Raft is solved.** The committed log is a sequence. A leader change keeps some prefix of the uncommitted entries (they may have reached a majority) and drops the rest. That is the only Raft fact the model uses. Terms, votes and followers are left out.
- **Messages.** Requests and replies live in a set that only grows, as in Lamport's `Paxos.tla`. That models loss, delay, reordering and duplication at once: the leader may take any request again at any time, so a client retry needs no action of its own. A client sends its next request only once the previous one has some reply.
- **Row results are never re-run.** The leader evaluates a proposal once, against the state it admits against, and the entry carries its rows (ADR 0009). Commit applies the rows and stores the request's result in the same step. The leader's in-memory overlay is the state it admits against; under the rule as written it is the applied state plus every accepted, uncommitted entry.
- **Objects.** An object has a store-assigned identity (a counter, never reused), a name, quota uses, one reference (by name as written, plus the identity it resolved to, if any) and a phase: live, retiring, gone. A retiring object still holds its quota and its name. Deleting commits a retirement; another actor's write later completes it. Controller decisions are nameless objects that take one unit of quota.
- **Other actors** (deletes, retirement completion, recreates, policy changes, decisions) are one script, taken in order, each admitted like any proposal unless a switch says otherwise.
- **Approvals.** A client item marked approved is planned against the leader's view when it is sent, and the approval records the canonical diff, the policy version and the number of approvers the policy then required. A ghost copy of the diff with every reference resolved to an identity is what `ApplyIsApproved` compares against. At apply the server re-plans against the overlay and compares.
- **Per-variant scripts.** Each run explores only the race it is about, so the state spaces stay small and every trace is short. The price: the model shows a rule breaks, or holds within these bounds, not that it holds in general.

Left out: several tenants and inherited quota, changesets with several operations, delegation, the fair queue, time (an ID window is a count of expiries here), and the content-mismatch reply (`conflict`) for a reused request ID.

## Results

| Variant | Setting | Invariants checked | Result | Distinct states | Depth | Run time | Trace |
|---|---|---|---|---|---|---|---|
| `serial` | first build: one proposal at a time | Q1–Q5 | holds | 377 | 15 | 1 s | |
| `serial_big` | same, 2 leader changes, 3 pending, 5 identities | Q1–Q5 | holds | 981 | 17 | 1 s | |
| `pipe` | pipelined, overlay rebuilt at election, rejections not stored (as written) | Q1–Q5 | **OneResult violated** (G3) | 115 | 8 | 2 s | `out/pipe.trace.txt` |
| `pipe_narrow` | as `pipe`; Q5 narrowed to applied results | Q1–Q4, AtMostOnce, OneAppliedResult | holds | 495 | 16 | 1 s | |
| `pipe_rs` | as `pipe`, rejections stored | Q1–Q5 | holds | 471 | 16 | 1 s | |
| `pipe_rs_big` | same, 2 leader changes, 3 pending, 5 identities | Q1–Q5 | holds | 1,243 | 18 | 1 s | |
| `pipe_bug` | `pipe_rs` with a planted bug: commit without storing the result | Q1–Q5 | OneResult violated (bug caught) | 63 | 6 | 1 s | `out/pipe_bug.trace.txt` |
| `applied_quota` | rejected design: admit against applied state | Q1–Q5 | **QuotaOK violated** | 61 | 7 | 1 s | `out/applied_quota.trace.txt` |
| `applied_ref` | same, a reference and a delete | Q1–Q5 | **NoDangling violated** | 57 | 7 | 1 s | `out/applied_ref.trace.txt` |
| `applied_name` | same, two creates under one name | Q1–Q5 | **NameUnique violated** | 57 | 7 | 1 s | `out/applied_name.trace.txt` |
| `leader_committed` | new leader admits against applied state only | Q1–Q5 | **QuotaOK violated** (G1) | 81 | 8 | 1 s | `out/leader_committed.trace.txt` |
| `leader_stale` | new leader admits against the overlay it last held | Q1–Q5 | **QuotaOK violated** (G1) | 143 | 8 | 1 s | `out/leader_stale.trace.txt` |
| `leader_wait` | new leader admits nothing until inherited entries commit | Q1–Q5 | holds | 211 | 11 | 1 s | |
| `leader_rebuild2` | overlay rebuilt from own log, 2 leader changes | Q1–Q5 | holds | 197 | 11 | 2 s | |
| `dedupe` | request ID checked against committed results only | Q1–Q5 | **AtMostOnce violated** (G2) | 12 | 6 | 1 s | `out/dedupe.trace.txt` |
| `earlyreply` | reply at accept | Q1–Q5 | **OneResult violated** | 76 | 9 | 1 s | `out/earlyreply.trace.txt` |
| `reject` | rejection not stored, quota then freed | Q1–Q5 | **OneResult violated** (G3) | 96 | 9 | 1 s | `out/reject.trace.txt` |
| `reject_stored` | rejection stored in a commit | Q1–Q5 | holds | 126 | 10 | 1 s | |
| `expire_forget` | stored ID dropped after a window | Q1–Q5 | **AtMostOnce violated** (G4) | 13 | 7 | 1 s | `out/expire_forget.trace.txt` |
| `expire_hwm` | dropped, with a per-actor high-water mark | Q1–Q5 | holds | 12 | 7 | 1 s | |
| `identity_name` | diff names references by name; t retired, recreated | Q1–Q5 | **ApplyIsApproved violated** (G6 path, shortest) | 83 | 6 | 1 s | `out/identity_name.trace.txt` |
| `identity_name_rsv` | name diff that records resolution state | Q1–Q5 | **ApplyIsApproved violated** (G5: recreate) | 365 | 10 | 2 s | `out/identity_name_rsv.trace.txt` |
| `identity_id` | diff names references by identity | Q1–Q5 | holds | 461 | 12 | 1 s | |
| `retire_g6_name` | approved reference's target retired before apply, name diff | Q1–Q5 | **ApplyIsApproved violated** (G6) | 54 | 6 | 1 s | `out/retire_g6_name.trace.txt` |
| `retire_g6_id` | same, identity diff | Q1–Q5 | holds | 72 | 8 | 1 s | |
| `retire_g7_allowref` | a new reference may resolve to a retiring object | Q1–Q5 | **NoDangling violated** (G7) | 109 | 6 | 1 s | `out/retire_g7_allowref.trace.txt` |
| `retire_g7_allowname` | a retiring object's name may be reused | Q1–Q5 | **NameUnique violated** (G7) | 127 | 6 | 0 s | `out/retire_g7_allowname.trace.txt` |
| `retire_g7_refuse` | both refused | Q1–Q5 | holds | 261 | 11 | 1 s | |
| `policy_strict_u` | any policy change voids the approval (design.md); unrelated change | Q1–Q5, NoUnrelatedInvalidation | invariants hold; **probe fails** (approval voided) | 17 | 4 | 0 s | `out/policy_strict_u.trace.txt` |
| `policy_strict_r` | strict; relevant change (approver count raised) | Q1–Q5 | holds | 92 | 8 | 1 s | |
| `policy_results_u` | re-run every check incl. approver count (ADR 0027); unrelated change | Q1–Q5, NoUnrelatedInvalidation | holds, probe holds | 100 | 8 | 1 s | |
| `policy_results_r` | results; relevant change | Q1–Q5 | holds | 92 | 8 | 1 s | |
| `policy_nocount_r` | re-run checks but not the approver count; relevant change | Q1–Q5 | **ApplyIsApproved violated** (G8) | 66 | 6 | 1 s | `out/policy_nocount_r.trace.txt` |
| `decisions_bypass` | decisions checked against applied state | Q1–Q5 | **QuotaOK violated** (G9) | 42 | 6 | 1 s | `out/decisions_bypass.trace.txt` |
| `decisions_admitted` | decisions through the same admission | Q1–Q5 | holds | 48 | 8 | 1 s | |
| `decisions_admitted_probe` | same | NoDecisionInvalidation | **probe fails** (decision defeats approved plan) | 15 | 4 | 1 s | `out/decisions_admitted_probe.trace.txt` |
| `combined` | every fix together: approved plan with a reference, a rival create, a retirement, a relevant policy change, a decision, an expiry; quota 2, 2 leader changes, 3 pending | Q1–Q5 | holds | 467,329 | 24 | 86 s | |
| `combined_bug` | `combined` with `NEWLEADER = committed` planted | Q1–Q5 | NoDangling violated (bug caught) | 1,139 | 7 | 1 s | `out/combined_bug.trace.txt` |

From `pipe` on, the fix for each earlier gap is the base for later variants: overlay rebuilt at election, IDs checked against the overlay, reply at commit, rejections stored (except in `pipe`, `pipe_narrow` and `reject`), identity diff, `results` policy check. Each variant changes one switch from that base, so each failure has one cause. Trace files are under `experiments/admission-model/`; each passing variant has a failing twin, which serves as its planted-bug check.

## The rejected design

Admit against applied state only (`applied_quota`, quota 1, nothing held):

1. Client c1 sends "create x, 1 unit"; client c2 sends "create y, 1 unit".
2. The leader takes c1's request. Applied state holds 0 of 1 units, so the check passes. Entry 1 is accepted, not yet committed.
3. The leader takes c2's request. Applied state still holds 0 of 1 units (entry 1 is not applied), so the check passes again. Entry 2 is accepted.
4. Entry 1 commits: x holds 1 unit. Reply to c1: ok, revision 1.
5. Entry 2 commits: y holds 1 unit. The tenant holds 2 of 1 units. Every replica agrees.

- References (`applied_ref`): x is admitted with a resolved reference to t; a delete of t is admitted because applied state has no referrer; both commit, and x points at a retiring t.
- Names (`applied_name`): two creates of x are each admitted against applied state with no x; both commit, and two live objects share the name x.

## Findings

| Gap | What the ADR says | What the model forced | Smallest fix | Variant and trace |
|---|---|---|---|---|
| G1 leader change | 0027: checked against "every earlier accepted proposal"; silent on a new leader | A new leader that admits against applied state (inherited entries invisible) or against the overlay it held when it last led lets two plans take the last unit: n1 accepts x, n2 takes over holding x uncommitted, admits y against applied state, both commit | A new leader rebuilds its overlay from applied state plus every uncommitted entry in its own log, or admits nothing until those entries commit; an overlay never outlives a term | `leader_committed`, `leader_stale` fail; `leader_rebuild2`, `leader_wait` hold |
| G2 retry in flight | 0027: "stores the ID with the result in the same commit" | A retry that arrives while the original is accepted but uncommitted is evaluated again and applied twice (revisions 1 and 2) | Check the ID against accepted, uncommitted proposals too; such a retry waits for the commit's result | `dedupe` |
| G3 rejections | 0027: "returns the original result on a retry" | A rejection commits nothing, so a retry can succeed later and the client holds "rejected" and "ok" for one ID. It needs no freeing by anyone: in `pipe`, c2's delete of t is rejected because an accepted x refers to t, a leader change drops x, and the retry of the delete succeeds | Narrow the promise: a rejection means "not applied" and a retry with the same ID is a new attempt; only an applied result is returned on retry (`pipe_narrow` holds). The alternative, storing every rejection, also holds (`pipe_rs`) but costs a log write per rejection at machine rate and burns the ID | `pipe`, `reject` fail; `pipe_narrow`, `pipe_rs`, `reject_stored` hold |
| — reply timing | 0027: silent | A reply sent at accept says "ok" for an entry a leader change then drops; the retry is rejected | Reply only after commit | `earlyreply` |
| G4 ID lifetime | 0027: silent | Once a stored ID is dropped, a late retry applies again | Keep results for a window (a lookup in the log's history by ID is the same thing with a longer window, ending when history partitions are dropped); after it, keep a per-actor high-water mark and answer a retry at or below it "expired", never apply | `expire_forget` fails, `expire_hwm` holds |
| G5 names in the diff | 0027: "the canonical diff"; 0008: "the plan resolves them to identities" | A diff that names references by name stays "the same" after t is retired, completed and recreated, so the approved plan applies against the new t (#2), which nobody approved | The canonical diff names every resolved reference by identity | `identity_name_rsv` fails, `identity_id` holds |
| G6 target retired after approval | 0027: re-plan at apply; 0008: unresolved references are allowed | With a name diff, a reference that resolved at plan and is unresolved at apply leaves the diff unchanged, so the plan applies with a dangling-by-name reference nobody approved | The diff records each reference's resolution (the identity diff does this) | `retire_g6_name` / `identity_name` fail, `retire_g6_id` holds |
| G7 retiring targets and names | 0008: a retirement makes "no new decisions"; silent on new referrers and on name reuse | Allowing a new reference to resolve to a retiring object breaks NoDangling at once; allowing a retiring object's name to be reused puts two objects under one name | A retiring object keeps its name until the retirement completes, and a new reference to it stays unresolved | `retire_g7_allowref`, `retire_g7_allowname` fail; `retire_g7_refuse` holds |
| G8 policy changes | 0027: stands if "every rejection-tier check" comes out the same; design.md: fails "if anything that was approved has changed" | Both readings keep the invariants, provided the re-check includes whether the recorded approvals still satisfy the policy now in force. Without that (`nocount`), a plan approved by one person under a one-approver policy applies after the policy requires two | Re-plan re-runs every rejection-tier check including approval sufficiency; follow ADR 0027, not design.md (see Approvals) | `policy_nocount_r` fails; `policy_strict_*`, `policy_results_*` hold |
| G9 decisions | 0027: "every precondition" for every proposal; silent on decisions | A decision checked against applied state takes the unit an accepted approved plan already holds: quota exceeded. Through the same admission the invariants hold, but a decision admitted between approval and apply makes the approved plan fail | Decisions go through the same admission (required for Q1). The starvation needs a separate rule; see Q4 below | `decisions_bypass` fails; `decisions_admitted` holds; `decisions_admitted_probe` shows the refusal |
| G10 provider operations | 0027: record an operation ID first | Not modelled (cut first, as planned) | | |

## Approvals

Does an approval stand at apply? "Strict" is design.md's reading (any change to anything approved, including the policy set, voids it). "Results" is ADR 0027's (re-plan, and it stands if the identity diff and every rejection-tier check, approval sufficiency included, come out the same).

| Interleaving between approval and apply | Strict | Results | Variant |
|---|---|---|---|
| Unrelated write elsewhere | stands | stands | `pipe_rs`, `combined` |
| Unrelated policy change | **fails** (plan shown again) | stands | `policy_strict_u`, `policy_results_u` |
| Relevant policy change (more approvers required) | fails | fails | `policy_strict_r`, `policy_results_r` |
| Referenced target retired | fails (identity diff changes) | fails | `retire_g6_id` |
| Target retired and recreated under the same name | fails (identity diff changes) | fails | `identity_id` |
| A decision takes the quota the plan needs | fails (quota check) | fails | `decisions_admitted_probe` |

Both readings keep every invariant. They differ only in liveness. Under strict, any policy change in the tenant voids every approval waiting in it; since policy is inherited down the tenant tree, a change at any ancestor does the same for the whole subtree. If policy changes reach a tenant at rate λ and a review takes T, strict refuses a fraction 1 − e^(−λT) of approved plans: one change per 8-hour working day and a 2-hour review refuses about 22%; with ten tenants' worth of inherited changes, about 92%. Results refuses only plans the change actually affects. This is arithmetic, not a model result: TLC checks safety, not rates. Recommendation: ADR 0027's reading, and design.md's sentence changed to match.

### Q4: can machine-rate decisions keep an approved plan from applying?

Yes, under the rule as written. `decisions_admitted_probe` is the one-round trace: c1's plan for the last unit is approved (step 2), a controller decision for one unit is admitted (step 3), and the approved apply is refused on quota (step 4). Nothing in ADR 0027 or 0022 stops this repeating. Decisions arrive at hundreds a second; a person's plan waits minutes to hours between approval and apply. Any controller that grows into free headroom (scale-out, surge instances during a rollout, rescheduling) will win every race, and each refusal sends the person back to plan and approval. The fair queue (ADR 0022) does not help: it orders writes by rate, not quota headroom.

Reasoned, not modelled: the smallest rule that removes this is that quota is charged when a declared object is admitted (its declared count, the surge its rollout allows), and decisions only allocate within what their declared object already holds. A decision that would need more is refused, not admitted against free headroom. Then a decision cannot take headroom an approved plan needs, because only admitted changesets, in commit order, consume headroom. In the model this is a decision with zero uses, which trivially never defeats a plan; the work is in the ADR's quota accounting, not the checker.

## What could not be verified

- Changesets with several operations, and ADR 0008's exception for a changeset that changes or removes every referrer of what it deletes. Every request here is one operation.
- Several tenants, quota inherited down the tenant tree, and delegation.
- The fair queue per tenant and admission throughput (benchmark B1). The model says nothing about rate.
- Raft itself: terms, votes, which entries a new leader holds. The model takes "a new leader holds a prefix of the uncommitted entries" as given.
- Time. A request-ID window is a count of expiries here, not a duration, and an approval has no age.
- Stale reads: plans are computed against the leader's current view, never a follower snapshot.
- An unresolved reference resolving later when its target appears (ADR 0008's "dependents wait"). References resolve only when their object is created.
- A retry with the same ID and different content (`conflict`) is not modelled.
- Bounds are small (2 clients, quota 1, 2 pending, 1 or 2 leader changes). A pass means no counterexample within them.

## What this means for the ADRs

**ADR 0027.**

- After "The first build does this simply: the leader admits one proposal at a time, after the previous one is applied.", add: "A new leader admits against the applied state plus every uncommitted entry in its own log, rebuilt at election, or admits nothing until those entries commit. The state a leader admits against never carries over from an earlier term. Controller decisions are proposals and go through the same admission."
- Replace "At apply the server re-plans against current state: if the diff and every rejection-tier check come out the same, the approval stands, otherwise apply fails and the plan is shown again." with: "The canonical diff names every resolved reference by identity. At apply the server re-plans against the state it admits against: if the diff, including whether each reference resolved, and every rejection-tier check come out the same, including whether the recorded approvals satisfy the policies now in force, the approval stands; otherwise apply fails and the plan is shown again. A policy change that changes none of these does not expire an approval."
- Replace "The server stores the ID with the result in the same commit, returns the original result on a retry, and rejects the same ID with different content." with: "The server checks the ID against stored results and against proposals accepted but not yet committed; a retry of an ID in flight waits for its commit. It replies only after commit, stores the ID with the result in the same commit, returns the stored result on a retry, and rejects the same ID with different content. A rejection is not stored: it means not applied, and a retry with the same ID is a new attempt. Results are kept for a window; after it the server keeps a high-water mark per actor and answers a retry at or below it as expired, never by applying it again."
- Add to Consequences: "Scenarios it must survive" gains "a leader change while proposals are accepted and uncommitted; a retry while the original is in flight; a decision taking quota between approval and apply."
- Add an open item, or a decision if accepted: "Quota is charged when declared objects are admitted; decisions allocate within what their declared object holds, so machine-rate decisions cannot starve an approved plan."

**ADR 0008.**

- After "Deleting a declared object commits a retirement: no new decisions are made about it," add: "it keeps its name until the retirement completes, and a new reference to it stays unresolved,".
- Replace "Names are for people and for authoring, and the plan resolves them to identities." with "Names are for people and for authoring; the plan resolves them to identities, and the diff a person approves names each resolved reference by identity."

**ADR 0022.** In the first paragraph, after "with a fair queue per tenant in front of the store's single writer", optionally add: "(the queue orders writes; it does not reserve quota headroom, which is charged when declared objects are admitted)". Only if the quota rule above is accepted.

**ADR 0009.** No change. The log entry already carries the request ID, which is what a lookup of a retry in history needs.

**design.md** (Admission paragraph, not an ADR): replace "if anything that was approved has changed, apply fails and shows the new plan" with "if the diff or any rejection-tier check comes out differently, including whether the approvals still satisfy current policy, apply fails and shows the new plan", to match ADR 0027.

## How to rerun

    cd experiments/admission-model
    ./run.sh                      # every variant, one line each; about 90 s on the laptop
    ./run.sh pipe applied_quota   # named variants only
    python3 trace.py out/applied_quota.trace.json   # a trace as numbered steps

`run.sh` writes `cfg/<variant>.cfg` from its table and calls `tlc.sh`. Exit 0 is a pass, 12 an invariant violation. `Admission.tla` is the model, `MC.tla` the scripts.

## Independent verification

Done on 2026-12-08 by a verifier who did not write the model, on the same laptop and with the same TLC jar (one worker for short runs, two for the long probe runs on `combined`, which waited for a slot). The original model was not edited. Everything ran in a scratch copy under `experiments/.verify/admission-model/`. The scripts worth keeping, and their raw output, are in `experiments/admission-model/verify/` (`setup.sh` rebuilds the scratch copy; `results/` holds the outputs).

### Rerun

`./run.sh` in the copy, with only the jar path changed. Every row matches the note's table: same result, same distinct states, same depth.

| Variant | Note | Rerun | Distinct (note / rerun) | Depth (note / rerun) | Match |
|---|---|---|---|---|---|
| `serial` | holds | holds | 377 / 377 | 15 / 15 | yes |
| `pipe` | OneResult violated | OneResult violated | 115 / 115 | 8 / 8 | yes |
| `pipe_narrow` | holds | holds | 495 / 495 | 16 / 16 | yes |
| `pipe_rs` | holds | holds | 471 / 471 | 16 / 16 | yes |
| `serial_big` | holds | holds | 981 / 981 | 17 / 17 | yes |
| `pipe_rs_big` | holds | holds | 1,243 / 1,243 | 18 / 18 | yes |
| `pipe_bug` | OneResult violated | OneResult violated | 63 / 63 | 6 / 6 | yes |
| `applied_quota` | QuotaOK violated | QuotaOK violated | 61 / 61 | 7 / 7 | yes |
| `applied_ref` | NoDangling violated | NoDangling violated | 57 / 57 | 7 / 7 | yes |
| `applied_name` | NameUnique violated | NameUnique violated | 57 / 57 | 7 / 7 | yes |
| `leader_committed` | QuotaOK violated | QuotaOK violated | 81 / 81 | 8 / 8 | yes |
| `leader_stale` | QuotaOK violated | QuotaOK violated | 143 / 143 | 8 / 8 | yes |
| `leader_wait` | holds | holds | 211 / 211 | 11 / 11 | yes |
| `leader_rebuild2` | holds | holds | 197 / 197 | 11 / 11 | yes |
| `dedupe` | AtMostOnce violated | AtMostOnce violated | 12 / 12 | 6 / 6 | yes |
| `earlyreply` | OneResult violated | OneResult violated | 76 / 76 | 9 / 9 | yes |
| `reject` | OneResult violated | OneResult violated | 96 / 96 | 9 / 9 | yes |
| `reject_stored` | holds | holds | 126 / 126 | 10 / 10 | yes |
| `expire_forget` | AtMostOnce violated | AtMostOnce violated | 13 / 13 | 7 / 7 | yes |
| `expire_hwm` | holds | holds | 12 / 12 | 7 / 7 | yes |
| `identity_name` | ApplyIsApproved violated | ApplyIsApproved violated | 83 / 83 | 6 / 6 | yes |
| `identity_name_rsv` | ApplyIsApproved violated | ApplyIsApproved violated | 365 / 365 | 10 / 10 | yes |
| `identity_id` | holds | holds | 461 / 461 | 12 / 12 | yes |
| `retire_g6_name` | ApplyIsApproved violated | ApplyIsApproved violated | 54 / 54 | 6 / 6 | yes |
| `retire_g6_id` | holds | holds | 72 / 72 | 8 / 8 | yes |
| `retire_g7_allowref` | NoDangling violated | NoDangling violated | 109 / 109 | 6 / 6 | yes |
| `retire_g7_allowname` | NameUnique violated | NameUnique violated | 127 / 127 | 6 / 6 | yes |
| `retire_g7_refuse` | holds | holds | 261 / 261 | 11 / 11 | yes |
| `policy_strict_u` | invariants hold; probe fails | NoUnrelatedInvalidation violated | 17 / 17 | 4 / 4 | yes |
| `policy_strict_r` | holds | holds | 92 / 92 | 8 / 8 | yes |
| `policy_results_u` | holds, probe holds | holds | 100 / 100 | 8 / 8 | yes |
| `policy_results_r` | holds | holds | 92 / 92 | 8 / 8 | yes |
| `policy_nocount_r` | ApplyIsApproved violated | ApplyIsApproved violated | 66 / 66 | 6 / 6 | yes |
| `decisions_bypass` | QuotaOK violated | QuotaOK violated | 42 / 42 | 6 / 6 | yes |
| `decisions_admitted` | holds | holds | 48 / 48 | 8 / 8 | yes |
| `combined` | holds | holds | 467,329 / 467,329 | 24 / 24 | yes |
| `combined_bug` | NoDangling violated | NoDangling violated | 1,139 / 1,139 | 7 / 7 | yes |
| `decisions_admitted_probe` | probe fails | NoDecisionInvalidation violated | 15 / 15 | 4 / 4 | yes |

The probe-only rows (`policy_strict_u` and `decisions_admitted_probe`) stop at the probe, so they do not check Q1 to Q5 over the whole state space. `policy_strict_u` without the probe holds (97 distinct states), so the note's "invariants hold" is right.

### Reachability: is the model vacuous?

`verify/Probe.tla` extends `MC` with two ghost variables: a set of event tags, and a count of inherited entries still pending since the last leader change. Each `P_*` probe below states that something never happens. TLC should violate it wherever the variant claims to exercise that thing. R means reached (violated, as wanted); a dot means unreachable in that variant. Each cell is a separate run of `probe.sh`.

| Probe: never ... | serial | serial_big | pipe_narrow | pipe_rs | pipe_rs_big | leader_wait | leader_rebuild2 | reject_stored | expire_hwm | identity_id | retire_g6_id | retire_g7_refuse | policy_strict_r | policy_results_u | policy_results_r | decisions_admitted |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| two entries pending | . | . | R | R | R | R | R | R | . | R | R | R | R | R | R | R |
| quota full | R | R | R | R | R | R | R | R | . | . | . | . | R | R | R | R |
| a leader change | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R |
| a leader change that keeps an entry | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R |
| a leader change that drops an entry | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R |
| an admission on top of inherited entries | . | . | R | R | R | . | R | R | . | R | R | R | R | R | R | R |
| a retry while its entry is in flight | . | . | R | R | R | R | R | R | R | R | R | R | R | R | R | R |
| a rejection | R | R | R | R | R | R | R | R | . | . | . | R | . | . | . | R |
| a rejected ID later applied | . | . | **R** | . | . | . | . | . | . | . | . | . | . | . | . | . |
| an approved apply refused by re-plan | . | . | . | . | . | . | . | . | . | R | R | . | R | . | R | . |
| an approved apply committed | . | . | . | . | . | . | . | . | . | R | R | . | R | R | R | R |
| a resolved reference applied | R | R | R | R | R | . | . | . | . | R | R | R | . | . | . | . |
| a retiring object | R | R | R | R | R | . | . | R | . | R | R | R | . | . | . | . |
| an "expired" reply | . | . | . | . | . | . | . | . | R | . | . | . | . | . | . | . |
| an approved apply after a policy change | . | . | . | . | . | . | . | . | . | . | . | . | R | R | R | . |
| a decision applied | . | . | . | . | . | . | . | . | . | . | . | . | . | . | . | R |
| every other-actor write admitted | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R | R |
| overlay ≠ applied + pending (consistency, must hold) | . | . | . | . | . | . | . | . | . | . | . | . | . | . | . | . |

On `combined` (`verify/ProbeX.tla`, two workers), all twelve probes were reached: an approved apply committed; one committed after another actor's write had been accepted while the approval waited; one after a relevant policy change; one alongside a decision; one alongside a retiring object. Also a decision, an "expired" reply, an admission on top of inherited entries, a re-plan refusal, a rejection, and every other-actor write admitted. `combined` is not vacuous.

What the probes found:

- **The base script never produces a quota rejection.** In `ScriptBasic` both quota-taking creates are named `x`, and the name check runs before the quota check, so the second create is always refused for its name. Quota does fill, but `serial`, `serial_big`, `pipe_rs` and `pipe_rs_big` never exercise Q1's check: removing the quota check (mutation M1 below) leaves all four passing. Q1 is covered by the quota scripts (`leader_*`, `reject_stored`, `decisions_admitted`, `combined`) and, for the serial and pipelined rules, by two runs added here, `serial_quota` and `pipe_quota`, which both hold.
- **With `MaxPending = 2`, a retry can be admitted only while its own entry is at the head of pending**, because admission needs fewer than two entries pending. So the G2 fix is checked only in its trivial form in the `pipe*` variants at that bound; `pipe_rs_big` and `combined` (three pending) check it properly (M7).
- **"An approved plan waits while an unrelated write lands" is reached only in `combined`.** `pipe_rs` has no approved item, although the Approvals table cites it.
- `OverlayOK` (the leader's overlay equals applied state plus pending, outside the `wait` variant) holds in every variant, which supports the model's central construction.

### Mutation

`verify/mutate.sh` plants one bug at a time in a fresh copy of `Admission.tla`, then checks the named variants with the standard invariants.

| Bug planted | Caught by (variant: invariant) | Survives in | Verdict |
|---|---|---|---|
| M1 drop the quota check | `leader_rebuild2`, `reject_stored`, `decisions_admitted`, `combined`: QuotaOK | `serial`, `serial_big`, `pipe_rs`, `pipe_rs_big` | Q1 is vacuous in the base script (above) |
| M2 the delete's referrer check reads applied state, not the overlay | `pipe_rs`, `pipe_rs_big`, `retire_g6_id`, `retire_g7_refuse`, `combined`: NoDangling | `serial` | fine: in serial the overlay is applied state |
| M3 forget to store an applied result | `serial`, `pipe_rs`, `reject_stored`, `combined`: OneResult; `expire_hwm`: AtMostOnce | none | fine |
| M4 a new reference may resolve to a retiring object | `pipe_rs`, `identity_id`, `retire_g6_id`, `retire_g7_refuse`, `combined`: NoDangling | none | fine |
| M5 skip the approval re-check at apply | `identity_id`, `retire_g6_id`, `policy_results_r`, `combined`: ApplyIsApproved | `decisions_admitted` | fine: nothing changes the diff there |
| M6 a decision skips admission | `decisions_admitted`, `combined`: QuotaOK | none | fine |
| M7 the ID-in-flight check looks only at the head of pending | `pipe_rs_big`, `combined`: OneResult | `serial`, `pipe_rs` | fine at three pending; vacuous at two (above) |
| M8 approval sufficiency checked against applied policy, not the overlay | `policy_results_r`, `combined`: ApplyIsApproved | `policy_results_u` | fine |
| M9 the committed row refers to a different identity than the diff names | none | `pipe_rs`, `identity_id`, `retire_g6_id`, `combined` (578,494 states) | **ApplyIsApproved is too weak** |
| M10 the high-water mark is not recorded on expiry | `expire_hwm`: AtMostOnce | none | fine |
| M11 a stored rejection is also replied to at once | `pipe_rs`, `reject_stored`: OneResult | none | fine |
| M12 admission counts a retiring object's quota as free | `reject_stored`: QuotaOK | `pipe_rs` | fine (no retiring object holds quota there) |
| M13 the shared `Holds` helper ignores retiring objects | none | `pipe_rs`, `reject_stored`, `retire_g7_refuse` | invariants share definitions with admission |
| M14 the rebuilt overlay drops the last inherited entry | `pipe_rs`, `pipe_rs_big`, `combined`: NoDangling; `leader_rebuild2`: QuotaOK | none | fine |

Too weak:

- **ApplyIsApproved (Q4)** compares the diff label the entry carries with the approval. It never compares the rows that commit. With the identity diff it is the admission check itself (`DiffSame` is `e.idd = a.idd`), so it catches a skipped or wrong re-check, but not a diff that misdescribes what is written (M9 survives everything, including `combined`). Q4 as stated, "what is applied ... is exactly the approved diff", is not what the model checks. A stronger form would derive the diff from the committed rows.
- **QuotaOK, NoDangling and NameUnique** are written with the same helpers (`Holds`, `Used`, the phase rules) that admission uses. A wrong helper changes the check and the invariant together (M13). This is acceptable for a design model, but the invariants check that admission is applied consistently, not that the helpers are right.

### Extra runs

| Run | Setting | Result |
|---|---|---|
| `serial_aswritten` | first build, rules as written: rejections not stored, ID checked against committed results only | holds (287 states), but the base script never frees anything a rejection depended on |
| `serial_aswritten_reject` | same, the `reject` script (quota freed after a rejection) | **OneResult violated**: G3 applies to the first build |
| `serial_aswritten_dedupe` | same, the `dedupe` script | holds (8 states): G2 does not arise when admission waits for pending to drain |
| `serial_quota`, `pipe_quota` | the note's fixes, two plans racing for the last unit | hold (68 and 78 states) |
| `serial_leader_committed` | serial, `NEWLEADER = "committed"` | QuotaOK violated, but only because that switch freezes the new leader's overlay at election and never adds inherited entries when they commit: a model artefact, not G1. The note's pipelined `leader_committed` trace is the real race (y admitted while x is still pending) |
| `retire_g6_name_rsv` | name diff that records whether each reference resolved, target retired before apply | holds (72 states) |
| `g7_allowname_liveunique` | a retiring object's name may be reused; uniqueness required among live objects only | holds (338 states) |
| `decisions_charged` | quota-charging fix: a decision takes no new quota (it allocates within its declared object's charge) | holds; the approved plan is never refused (probe unreached, 113 states) |
| `decisions_declared_rival` | an approved plan races a machine-rate *declared* create for the last unit | invariants hold; the approved plan is refused (probe reached) |

### Faithfulness to ADR 0027 and ADR 0008

The model is a fair reading of the core rule: admission against applied state plus accepted proposals, results stored in the commit, and re-planning at apply. Things it assumes or omits that the note does not list:

- ADR 0027's precondition list includes types, offers and roles; only references, uniqueness, quota and an approver count are modelled.
- "A plan records the revision it read, and apply re-plans from it" (0027, Consequences) is not modelled; the approval holds the diff, not a revision.
- Request IDs are per-client sequence numbers, and each client has one request outstanding. ADR 0027 says only "an ID scoped to its actor". The G4 fix depends on this (below).
- Decisions have no target and never retire, so ADR 0008's "belongs to ... retired with its target" is absent, and a decision holds its quota for ever.
- 0008's rename, tombstones and offer withdrawal are absent.

Each gap in turn:

| Gap | Real consequence of the ADR as written? | Fix sufficient in the model? |
|---|---|---|
| G1 | Partly. Both failing readings (`committed`, `stale`) contradict 0027's "every earlier accepted proposal ... not only applied ones". The gap is the missing mechanism: how a new leader knows the accepted set. It does not affect the first build, which admits only when nothing is pending, inherited entries included | Yes: `leader_rebuild2`, `leader_wait`, and admissions on top of inherited entries are reached; M14 is caught |
| G2 | Yes, for pipelining only. The first build is immune (`serial_aswritten_dedupe`) | Yes (M7 caught at three pending) |
| G3 | Yes, including in the first build (`serial_aswritten_reject`) | The stored-rejection fix, yes. The narrowed promise holds only for the weaker invariant, and its wording in the note is wrong (below) |
| G4 | Yes: the ADR is silent on ID lifetime | Yes in the model, under its assumption of ordered IDs with one request in flight per actor |
| G5 | Mostly a clarification. 0008's Consequences already say "every ... reference carries the identity" and the plan resolves names to identities, so a name diff is already unfaithful to 0008. Against 0027 alone it is a fair finding | Yes (`identity_id`) |
| G6 | **No, a strawman.** 0008 says an unresolved reference is one "the plan flags", so a diff that hides whether a reference resolved contradicts 0008. A name diff that records resolution holds (`retire_g6_name_rsv`). G6 is not a separate gap | n/a |
| G7 | References: yes; M4 is caught everywhere. Names: **a design choice, not a forced finding.** The failure comes from NameUnique counting retiring objects, which encodes the answer. Allowing reuse with uniqueness among live objects holds (`g7_allowname_liveunique`), and identities keep the two objects apart | References yes; names either way |
| G8 | Weakly. `nocount` is not a fair reading of 0027, which lists policy among the preconditions. The real finding is that design.md's "if anything that was approved has changed" differs from 0027 | Yes |
| G9 | Weakly. `bypass` contradicts 0027's "every precondition" once decisions are proposals, which the log makes them. Worth stating | Yes (M6 caught) |

### Reasoned claims

- **Refusal arithmetic.** Correct: 1 − e^(−0.25) = 22.1% and 1 − e^(−2.5) = 91.8%. It assumes changes arrive as a Poisson process at a working-day rate, and that the window runs from plan to apply, which matches the model (the approval is recorded when the plan is made).
- **The quota-charging fix (Q4).** Modelled in `decisions_charged`: once decisions take no new quota, a decision can no longer defeat the approved plan. But that is true by construction, as the note says. `decisions_declared_rival` shows the limit: a machine-rate writer of *declared* objects (an autoscaler or a Git sync that raises a declared count) still refuses the approved plan in the same way. The fix removes starvation by decisions only, and only if growth beyond the declared count never happens through decisions. It also keeps rollout surge headroom reserved whenever it is charged at admission. The note's "machine-rate decisions cannot starve an approved plan" is correct as far as it goes; it should not be read as "approved plans cannot be starved".

### Claims that are overstated, unfaithful or wrong

1. **"`serial` (first build) holds Q1–Q5" is overstated.** It runs with the note's fixes (rejections stored, IDs checked against the overlay, overlay rebuilt). Under the first build as written, Q5 fails (`serial_aswritten_reject`), and Q1 is never exercised by its script (M1 survives). The note should also say that G1 and G2 arise only once admission is pipelined, while G3 and G4 apply to the first build.
2. **The Approvals table cites `pipe_rs` for "Unrelated write elsewhere: stands".** `pipe_rs` has no approved item; only `combined` covers this scenario.
3. **The G3 fix's wording is wrong.** "A rejection is not stored: it means not applied" fails in `pipe_narrow`. There, an ID answered "rejected" later applies, with no new action by the client: c2's delete of t is rejected, a leader change drops the entry that blocked it, and a delayed copy of the same request deletes t (`P_rejThenApplied`). The narrowed promise is consistent, but a rejection is not final.
4. **The G4 fix silently needs ordered IDs.** A high-water mark per actor assumes IDs are ordered per actor, and that an actor's lower IDs are finished before a higher one expires; the model's clients are sequential. With random IDs there is no high-water mark, and with several requests in flight an unapplied lower ID would be answered "expired". Either the ADR requires ordered IDs, or "expired" must be documented as "unknown".
5. **"A retry of an ID in flight waits for its commit"** should be "waits until that entry commits or a leader change drops it". A dropped entry never commits, and the model re-evaluates the retry after the drop.
6. **G6 and the name half of G7 are not consequences of the ADRs** (see the gap table). The proposed 0008 sentence "it keeps its name until the retirement completes" is one valid choice, not a fix the model forces. It also costs something the note does not mention: a recreate under the same name waits for the whole retirement, which can be long when a node is away. That sits uneasily with 0008's own scenario "delete and recreate under one name with a late report from the old instance's node".
7. **"Each passing variant has a failing twin, which serves as its planted-bug check"** overstates. The twins flip design switches the author anticipated; independent bugs M9 and M13 survive every variant.

Corrected ADR sentences, where they differ from "What this means for the ADRs":

- ADR 0027, request IDs: in place of "a retry of an ID in flight waits for its commit", use "a retry of an ID in flight waits until that entry commits or is dropped by a leader change". In place of "A rejection is not stored: it means not applied, and a retry with the same ID is a new attempt", use "A rejection is not stored and is not final: it means that attempt did not apply, and a retry or a delayed copy of the same request may still apply. Only an applied result is returned on a retry." In place of the high-water-mark sentence, use "Request IDs are ordered per actor. Results are kept for a window; after it the server keeps the highest expired ID per actor and answers a retry at or below it as expired, which does not say whether it applied, and never applies it again."
- ADR 0027, the quota open item: add "Machine-rate writers of declared objects can still refuse an approved plan; charging at admission only stops decisions from doing so."
- ADR 0008: keep "a new reference to it stays unresolved". Record name reuse during a retirement as an open choice rather than adding "it keeps its name until the retirement completes", or add that sentence together with its cost: a recreate under the same name waits for the retirement.
- The note's proposed ADR 0027 re-plan sentence and its G1, G2 (apart from the wording above), G5, G8 and G9 sentences are confirmed as stated.
