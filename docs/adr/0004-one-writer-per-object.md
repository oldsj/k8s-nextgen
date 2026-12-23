---
status: proposed
---

# Every object has exactly one writer

Kubernetes lets any permitted client write any field, and retrofitted per-field ownership through server-side apply, which reports conflicts but does not prevent two writers.

## Decision

Every object has exactly one writer: a workload declared by a person or a source is theirs alone, and a controller that decides something about it (a count, a placement) writes its own object that refers to the workload, with the cause recorded. This removes field tracking and write conflicts, and gives each controller's decisions their own history, which is the chain explain walks.

- The rule is enforced when a changeset or decision is evaluated, not assumed. A put or delete by any actor other than the object's writer is rejected, for every object, kinds included, and the writer changes only by a recorded transfer ([ADR 0008](0008-identity-references-and-deletion.md)). A put of an existing kind by anyone but the kind's writer is refused (P0401), its migration steps included; the kind's writer may migrate objects other writers wrote, and those keep their writers. Left unenforced, the rule fails silently: another actor's edit simply becomes the object's writer ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).
- One path is exempt. A kind migration rewrites the objects of every writer that hold the kind, is recorded as its own actor, and keeps each object's writer ([ADR 0002](0002-one-revision-per-kind.md)).
- A sign-in, which a person's admit writes, may be ended by two others and changed by none: enrollment, when the person's right ends, and the controller `sign-in`, for its time or after a sign-out at a gateway ([ADR 0025](0025-sign-in-and-route-reach.md)). Admission lets that one controller end that one kind, by name, and enrollment ends what a person leaves.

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
- When an agent acts for a person, the person is the writer and the agent is the actor, so the person can change what the agent wrote.
  - The writer is an actor's identity, never its name, in a column on every row from the first log entry. Actors are objects in the store, so a person removed and added again under one name is a new writer and inherits nothing.
  - Actors, their grants and nodes are objects of three seed kinds, `actor`, `grant` and `node`, and only enrollment writes them: the server makes them match its credential file, retiring the actors whose lines are gone, and a retired actor's objects stay its own ([ADR 0022](0022-control-plane-quota-and-authorization.md)). Cost: two identities on every write, and the person's writer rights reach whatever the agent touches. Request IDs are scoped to the actor's identity.
  - Groups are not writers: "one writer" means one person or one agent, so colleagues cannot roll back each other's work without a recorded transfer ([research/access-and-delegation.md](../research/access-and-delegation.md), section 2).

## Open

- **Whether a person may add a field to a kind the release seeded.** Today a kind whose writer is still the release accepts an added field from a person who may write kinds at the root, and that person becomes the kind's writer, so a seed kind's writer changes without a recorded transfer and a second person is then refused. It is the one exemption from the writer check on kinds ([ADR 0001](0001-kinds-are-objects.md)). The kinds that enrollment and tenancy write, `tenant`, `actor`, `grant` and `node`, are the release's as a whole and take no added field: a person's required field on `node` would make enrollment fail for every new node. Alternative: only the release writes the kinds it seeds, and a person's extra field lives on a kind of their own that refers to the object; cost, a second object per extended object. The owner has not confirmed either.
- **Whether tenants approve a kind migration that rewrites their objects, or are only told.** Told only: the plan for the kind change groups the rewrites by tenant, and each other tenant finds them afterwards in its history and as a warning on its next write, with no say before they happen. Approve: every tenant whose objects are rewritten approves the kind change, which gives it a say but lets any one tenant hold up a kind change for every tenant that sees the kind. Told is recommended and not yet confirmed: the plan warns each other tenant (W0801), and so does that tenant's next write to a rewritten object, which a later change to the kind does not hide. Cost: a parent tenant can change the shape of a child tenant's objects without the child's consent. That leads away from the origin's tenants, each with its own control plane, which would own their objects outright; the reason is that a kind declared by a parent belongs to the parent, and one tenant must not hold up a kind change for every tenant that sees the kind.
- **Whether another writer's reference may pin an object or resolve a waiting reference.** The writer rule covers puts and deletes, not references. Another writer's reference to a person's object blocks that person's delete of it, and another writer that creates the name a person's unresolved reference waits on resolves that reference to its own object ([ADR 0008](0008-identity-references-and-deletion.md)). Neither is refused, and the design does not say whether either should be.

## Not built yet

The writer check, on kinds too, works. Not built: a recorded transfer, a tenant's rollback, the warning W0801, the admit of a sign-in, and what has the controller end one.
