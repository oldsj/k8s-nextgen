---
status: proposed
---

# Admission is checked in commit order, approvals bind to the diff, and requests are idempotent

An approved plan has to mean that what was approved is what is applied. Binding it to an exact store revision is too strict and not strict enough. Too strict, because the store expects hundreds of decisions a second, so an exact revision would expire before a person finished reading the plan. Not strict enough, because a leader that checks each proposal only against applied state can admit two plans that each take the last unit of a tenant's quota, or that each assume no referrer exists. Both are valid alone, and the replicas would then agree perfectly on a broken invariant. A lost reply also needs a defined answer: the client cannot otherwise tell whether its changeset committed.

The decision:

- **Admission is checked in commit order.** Every precondition (types, references, uniqueness, quota, policy, offers, roles) is checked against the state that includes every earlier accepted proposal, not only applied ones. The first build does this simply: the leader admits one proposal at a time, after the previous one is applied. Pipelining comes only after it is measured.
- **An approval binds to what was approved, not to a revision.** It records the actor and any delegation, the cluster, the tenant, the evaluated source input, the policies in force and the canonical diff. At apply the server re-plans against current state: if the diff and every rejection-tier check come out the same, the approval stands, otherwise apply fails and the plan is shown again. Unrelated writes elsewhere do not expire an approval.
- **Predictions are labeled as predictions.** "This restarts one instance" was true when planned. A hard limit on disruption is a rollout constraint enforced when instances are touched, not a promise of the plan.
- **Requests carry an idempotency key.** A client names each apply with an ID scoped to its actor. The server stores the ID with the result in the same commit, returns the original result on a retry, and rejects the same ID with different content.
- **Provider operations have a durable identity.** A controller that asks a provider to create a machine, a volume or a DNS record records an operation ID first, and uses the provider's idempotency or a lookup by that identity to find out what happened after a lost reply. Where neither exists, the decision records the result as ambiguous, and explain says so.

## Considered Options

- **Binding to an exact store revision.** Rejected: approvals would expire under machine-rate decisions, and it still misses conflicts between proposals that are in flight.
- **Optimistic checks on written keys only.** Rejected: it misses preconditions that read absent rows (no referrer exists) and inherited state (a role, policy or kind revision).
- **Snapshot isolation held open for review.** Rejected: it holds SQLite's write-ahead log open for as long as a review takes ([ADR 0009](0009-sqlite-under-raft-in-process.md)).

## Consequences

- A plan records the revision it read, and apply re-plans from it.
- Admission is the serial point of the control plane. Its throughput is part of benchmark B1, and the fair queue per tenant ([ADR 0022](0022-control-plane-quota-and-authorization.md)) sits in front of it.
- The log entry records the request ID, actor, delegation and approval with each changeset.
- Scenarios it must survive: two writers race for the last quota slot; an unrelated write lands while an approved plan waits; commit succeeds and the reply is lost; a provider creates a machine and the reply is lost.
