---
status: proposed
---

# Every object has exactly one writer

Kubernetes lets any permitted client write any field, and retrofitted per-field ownership through server-side apply, which reports conflicts but does not prevent two writers. Here every object has exactly one writer: a workload declared by a person or a source is theirs alone, and a controller that decides something about it (a count, a placement) writes its own object that refers to the workload, with the cause recorded. This removes field tracking and write conflicts, and gives each controller's decisions their own history, which is the chain explain walks.

The rule is enforced when a changeset or decision is evaluated, not assumed. A put or delete by any actor other than the object's writer is rejected, for every object, kinds included, and the writer changes only by a recorded transfer ([ADR 0008](0008-identity-references-and-deletion.md)). Left unenforced, the rule fails silently: another actor's edit simply becomes the object's writer ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)). One path is exempt. A kind migration rewrites the objects of every writer that hold the kind, is recorded as its own actor, and keeps each object's writer ([ADR 0002](0002-one-revision-per-kind.md)).

## Considered Options

- **One owner per field, enforced by the API** (Anderson's essay, and the stricter form of server-side apply). Rejected: it needs ownership tracked for every field of every object, merge rules for lists and unions, and it still mixes one actor's decisions into another actor's object history.
- **Two writers merged field by field, as Nomad does.** Rejected: a Nomad job is written by a person and by the autoscaler, so a scale event expires the person's `-check-index` and `job run` needs `-preserve-counts`, and an allocation has two writers whose fields the store merges ([state-model-prior-art.md](../research/state-model-prior-art.md)).

## Consequences

- The effective state of a workload is spread across several objects (the declaration, the scaling decision, the placements, the observations), so reading it is always a join.
- More kinds exist, because each decision needs a kind of its own.
- A person cannot override a controller's decision by editing a field. Overrides have to be modeled as declared input the controller reads.
- The check is only as strong as the authentication of the actor on each request. An actor that can claim another's name can write as that writer.
- A rollback applied by someone other than the writer is rejected like any other write, so it goes through the writer or a recorded transfer.
- Scenarios it must survive: another actor puts or deletes a person's workload; another actor changes a seed kind; a kind migration rewrites objects in two tenants; a tenant rollback applied by a different actor.

## Open

- **Whether tenants approve a kind migration that rewrites their objects, or are only told.** Told only: the plan for the kind change groups the rewrites by tenant, and each other tenant finds them afterwards in its history and as a warning on its next write, with no say before they happen. Approve: every tenant whose objects are rewritten approves the kind change, which gives it a say but lets any one tenant hold up a kind change for every tenant that sees the kind.
