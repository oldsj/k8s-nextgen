# Spike: a model of admission, approvals and request IDs (ADR 0027)

Status: in progress (2026-12-08). Throwaway model in `experiments/admission-model/`.

## Questions

1. Under the rule as written, do these hold? Q1 a tenant's quota is never exceeded. Q2 a resolved dependency's target is never retired while the referrer remains. Q3 a name is unique within a tenant. Q4 what is applied under an approval is exactly the approved diff. Q5 each request ID is applied at most once, and every reply for one ID carries the same result, including across a leader change.
2. The rejected design (the leader checks each proposal against applied state only): print the counterexample in which two plans each take the last unit of quota.
3. What does ADR 0027 leave unspecified? Each choice the model forces is a finding. Where the rule as written breaks an invariant, find the smallest change that restores it.
4. Informally: can machine-rate decisions keep a person's approved plan from ever applying?

## Setup

- TLA+ checked with TLC 2026.12.06 on Temurin Java 25.0.4, on the laptop (an 8-core Apple M2, 24 GB). Two TLC workers, 3 GB heap, each run boxed at 10 minutes. Other tracks' TLC runs shared the laptop, so run times are indicative only.
- Bounds (unless a row says otherwise): one tenant, 2 clients, quota 1, at most 4 identities, at most 2 pending entries, 1 leader change, 1 or 2 requests per client, at most 3 writes by other actors.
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

| Variant | Invariants checked | Result | Distinct states | Depth | Run time | Trace file |
|---|---|---|---|---|---|---|

## The rejected design

## Findings

| Gap | What the ADR says | What the model forced | Smallest fix | Variant and trace |
|---|---|---|---|---|

## Approvals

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

## How to rerun
