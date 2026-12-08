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
