---
status: accepted
---

# Declared and observed state live in separate objects

Kubernetes keeps what was asked for (spec) and what is happening (status) in one object, so every status update rewrites the thing a person declared, and people and controllers contend on the same object. Here they are separate classes of object: a declared object changes only through a changeset, and an observed object is written by the system and refers to the declared object it belongs to. A summary such as "3 of 3 ready" is a query, not a stored field. The separation applies to writing and storage only: reading a declared object returns one view that combines the declaration, the decisions about it and the current observations, and that view is the default way to read.

## Considered Options

- **One object with a spec section and a status section, as in Kubernetes.** Rejected: the history of declared state fills with status churn, so it stops being a record of decisions, and the two halves need different write rates and retention that one object cannot give them.

## Evidence against

Omega kept desired and observed state in separate records, and its builders found that this "made it harder to assemble a picture of what was going on". Kubernetes merged the two into one object for that reason (Brian Grant, [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a)). This decision repeats Omega's choice for writing, and takes Kubernetes' choice for reading. Omega's difficulty was on the read side, and Kubernetes' later difficulty (whole-object rewrites for every heartbeat and status update) was on the write side.

## Consequences

- Reading "the state of `api`" always joins at least two objects, so the query layer has to make that join cheap and natural.
- The store has two write paths with different durability, history and retention.

## Note

Decisions, which this ADR does not separate from observed state, are a third class with their own write path and retention. See [ADR 0020](0020-decisions-are-a-third-write-path.md).
