---
status: proposed
---

# Admission is checked in commit order, approvals bind to the diff, and requests are idempotent

An approved plan has to mean that what was approved is what is applied. Binding it to an exact store revision is too strict and not strict enough. Too strict, because the store expects hundreds of decisions a second, so an exact revision would expire before a person finished reading the plan. Not strict enough, because a leader that checks each proposal only against applied state can admit two plans that each take the last unit of a tenant's quota, or that each assume no referrer exists. Both are valid alone, and the replicas would then agree perfectly on a broken invariant. A lost reply also needs a defined answer: the client cannot otherwise tell whether its changeset committed.

The decision:

- **Admission is checked in commit order.** Every precondition (types, references, uniqueness, quota, policy, offers, roles) is checked against the state that includes every earlier accepted proposal, not only applied ones. Controller decisions are proposals and go through the same admission. The first build does this simply: the leader admits one proposal at a time, after the previous one is applied. Pipelining comes only after it is measured.
- **A new leader never inherits a stale view.** A new leader admits against the applied state plus every uncommitted entry in its own log, rebuilt at election, or admits nothing until those entries commit. The state a leader admits against never carries over from an earlier term. Admitting against applied state alone lets two plans take the last unit of quota across a leader change ([spike-admission-model.md](../research/spike-admission-model.md)).
- **A committed entry always applies.** The leader checks every constraint the apply loop enforces, such as names that are unique within one changeset, so apply never meets an entry it must refuse ([ADR 0009](0009-sqlite-under-raft-in-process.md)). Otherwise one changeset that uses a name twice stops the apply loop on every replica, at every restart ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- **An approval binds to what was approved, not to a revision.** It records the actor and any delegation, the cluster, the tenant, the evaluated source input, the policies in force and the canonical diff. The canonical diff names every resolved reference by identity. At apply the server re-plans against the state it admits against: if the diff, including whether each reference resolved, and every rejection-tier check come out the same, including whether the recorded approvals satisfy the policies now in force, the approval stands; otherwise apply fails and the plan is shown again. A policy change that changes none of these does not expire an approval, and neither do unrelated writes elsewhere.
- **Predictions are labeled as predictions.** "This restarts one instance" was true when planned. A hard limit on disruption is a rollout constraint enforced when instances are touched, not a promise of the plan.
- **Requests carry an idempotency key.** A client names each apply with an ID scoped to its actor, and request IDs are ordered per actor. The server checks the ID against stored results and against proposals accepted but not yet committed; a retry of an ID in flight waits until that entry commits or is dropped by a leader change. It replies only after commit, stores the ID with the result in the same commit, returns the stored result on a retry, and rejects the same ID with different content. A rejection is not stored and is not final: it means that attempt did not apply, and a retry or a delayed copy of the same request may still apply. Only an applied result is returned on a retry. Results are kept for a window; after it the server keeps the highest expired ID per actor and answers a retry at or below it as expired, which does not say whether it applied, and never applies it again.
- **Provider operations have a durable identity.** A controller that asks a provider to create a machine, a volume or a DNS record records an operation ID first, and uses the provider's idempotency or a lookup by that identity to find out what happened after a lost reply. Where neither exists, the decision records the result as ambiguous, and explain says so.

## Considered Options

- **Binding to an exact store revision.** Rejected: approvals would expire under machine-rate decisions, and it still misses conflicts between proposals that are in flight.
- **Optimistic checks on written keys only.** Rejected: it misses preconditions that read absent rows (no referrer exists) and inherited state (a role, policy or kind revision).
- **Snapshot isolation held open for review.** Rejected: it holds SQLite's write-ahead log open for as long as a review takes ([ADR 0009](0009-sqlite-under-raft-in-process.md)).
- **Voiding an approval on any change to what it recorded, any policy change included.** Rejected: it keeps the same invariants, but every policy change in a tenant or an ancestor voids every approval waiting below it. At one change per working day and a two-hour review, that is about one approved plan in five ([spike-admission-model.md](../research/spike-admission-model.md)).
- **Storing every rejection under its request ID.** It also keeps one result per ID, and makes a rejection final. Rejected: it costs a log write per rejection, at machine rate, and the ID cannot be used again.

## Consequences

- A plan records the revision it read, and apply re-plans from it.
- Admission is the serial point of the control plane. Its throughput is part of benchmark B1, and the fair queue per tenant ([ADR 0022](0022-control-plane-quota-and-authorization.md)) sits in front of it.
- The log entry records the request ID, actor, delegation and approval with each changeset.
- A client with several requests in flight can be told that a lower ID expired when it never applied, so expired means unknown, not applied or failed.
- A decision admitted between a plan's approval and its apply can take the quota the plan needs, and the plan then fails and must be approved again. Unless quota is charged at admission (see Open), a controller that grows into free headroom can do this every time.
- Scenarios it must survive: two writers race for the last quota slot; an unrelated write lands while an approved plan waits; commit succeeds and the reply is lost; a provider creates a machine and the reply is lost; a leader change while proposals are accepted and uncommitted; a retry while the original is in flight; a rejection whose cause is dropped by a leader change before the retry; a decision takes quota between approval and apply; a policy changes between approval and apply; the target of an approved plan is retired and recreated under the same name before apply; one changeset uses the same name twice.

## Open

- **Whether quota is charged when declared objects are admitted, so decisions only allocate within it.** Charging at admission (the declared count plus the surge its rollout allows) stops machine-rate decisions from refusing an approved plan, at the cost of holding surge headroom while no rollout runs; machine-rate writers of declared objects, such as an autoscaler that raises a declared count, can still refuse an approved plan, so it does not mean approved plans cannot be starved. Leaving quota as it is keeps headroom free, and any controller that grows into it wins every race against a plan that waits for a person.
