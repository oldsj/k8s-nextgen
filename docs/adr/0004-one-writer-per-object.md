---
status: proposed
---

# Every object has exactly one writer

Kubernetes lets any permitted client write any field, and retrofitted per-field ownership through server-side apply, which reports conflicts but does not prevent two writers. Here every object has exactly one writer: a workload declared by a person or a source is theirs alone, and a controller that decides something about it (a count, a placement) writes its own object that refers to the workload, with the cause recorded. This removes field tracking and write conflicts, and gives each controller's decisions their own history, which is the chain explain walks.

The rule is enforced when a changeset or decision is evaluated, not assumed. A put or delete by any actor other than the object's writer is rejected, for every object, kinds included, and the writer changes only by a recorded transfer ([ADR 0008](0008-identity-references-and-deletion.md)). Left unenforced, the rule fails silently: another actor's edit simply becomes the object's writer ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)). One path is exempt. A kind migration rewrites the objects of every writer that hold the kind, is recorded as its own actor, and keeps each object's writer ([ADR 0002](0002-one-revision-per-kind.md)). A changeset's log entry also carries an object its actor does not write: the changeset's opening outcome, a decision whose writer is the controller that tracks outcomes ([ADR 0028](0028-evidence-outcomes-and-watches.md)).

## Considered Options

- **One owner per field, enforced by the API** (Anderson's essay, and the stricter form of server-side apply). Rejected: it needs ownership tracked for every field of every object, merge rules for lists and unions, and it still mixes one actor's decisions into another actor's object history.
- **Two writers merged field by field, as Nomad does.** Rejected: a Nomad job is written by a person and by the autoscaler, so a scale event expires the person's `-check-index` and `job run` needs `-preserve-counts`, and an allocation has two writers whose fields the store merges ([state-model-prior-art.md](../research/state-model-prior-art.md)).

## Consequences

- The effective state of a workload is spread across several objects (the declaration, the scaling decision, the placements, the observations), so reading it is always a join.
- More kinds exist, because each decision needs a kind of its own.
- A person cannot override a controller's decision by editing a field. Overrides have to be modeled as declared input the controller reads.
- The check is only as strong as the authentication of the actor on each request. An actor that can claim another's name can write as that writer. In the prototype the actor was an unauthenticated header, so the check held only for honest clients ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- A rollback applied by someone other than the writer is rejected like any other write, so it goes through the writer or a recorded transfer. A colleague cannot roll back a person's workload without one.
- Scenarios it must survive: another actor puts or deletes a person's workload; another actor changes a seed kind; a kind migration rewrites objects in two tenants; a tenant rollback applied by a different actor.

## Open

- **Whether tenants approve a kind migration that rewrites their objects, or are only told.** Told only: the plan for the kind change groups the rewrites by tenant, and each other tenant finds them afterwards in its history and as a warning on its next write, with no say before they happen. Approve: every tenant whose objects are rewritten approves the kind change, which gives it a say but lets any one tenant hold up a kind change for every tenant that sees the kind.
- **What a writer is for a team, and for an agent acting for a person.** The first build assumes the person: an agent's writes carry the person as writer and the agent as the actor, and groups are not built. It showed a cost beyond two identities on every write. Request IDs are scoped to the actor, and a scope written as the text "person via agent" let a person given that literal name share the agent's scope, until names were restricted to characters that cannot form it ([REPORT.md](../../experiments/first-build/verify/REPORT.md), finding 9). Overturning the choice makes the agent its own writer, so an agent's write to an object its person declared is refused like any other writer's. The writer is a column on every row from the first log entry. The person: an agent's writes carry the person as writer and the agent as the actor acting for them, so the person can change what the agent wrote. Cost: two identities on every write, and the person's writer rights reach whatever the agent touches. The agent: each agent is its own writer. Cost: a person cannot edit or roll back their own agent's work without a recorded transfer. A team: the writer is a group, so colleagues can roll back each other's work. Cost: "one writer" then means one group, and the history must still name the person or agent who acted ([research/access-and-delegation.md](../research/access-and-delegation.md), section 2).
- **Whether another writer's reference may pin an object or resolve a waiting reference.** The writer rule covers puts and deletes, not references. In the first build, another writer's reference to a person's object blocked that person's delete of it, and another writer that created the name a person's unresolved reference waited on resolved that reference to its own object ([REPORT.md](../../experiments/first-build/verify/REPORT.md), finding 7; [ADR 0008](0008-identity-references-and-deletion.md)). Neither is refused, and the design does not say whether either should be.
