---
status: proposed
---

# Every object has exactly one writer

Kubernetes lets any permitted client write any field, and retrofitted per-field ownership through server-side apply, which reports conflicts but does not prevent two writers. Here every object has exactly one writer: a workload declared by a person or a source is theirs alone, and a controller that decides something about it (a count, a placement) writes its own object that refers to the workload, with the cause recorded. This removes field tracking and write conflicts, and gives each controller's decisions their own history, which is the chain explain walks.

## Considered Options

- **One owner per field, enforced by the API** (Anderson's essay, and the stricter form of server-side apply). Rejected: it needs ownership tracked for every field of every object, merge rules for lists and unions, and it still mixes one actor's decisions into another actor's object history.

## Consequences

- The effective state of a workload is spread across several objects (the declaration, the scaling decision, the placements, the observations), so reading it is always a join.
- More kinds exist, because each decision needs a kind of its own.
- A person cannot override a controller's decision by editing a field. Overrides have to be modeled as declared input the controller reads.
