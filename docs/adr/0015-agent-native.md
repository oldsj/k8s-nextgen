---
status: proposed
---

# Agent-native

Agents are expected to be the main users of this system: they write the configuration, read the plans and diagnoses, and operate the cluster, while people state intent, approve changes and audit what happened.

## Decision

The design favors rigor over convenience in what is written (strict types, explicit over terse, no shortcuts that exist only to save typing; a declaration is still short, because each kind's defaults fill in what it leaves out and the plan shows every default it filled in), makes every answer from the server structured data an agent can act on, and has the server describe its own kinds, policies and documentation. One surface is kept readable for people, the plan, because a person who approves a change has to understand what they are approving.

## Considered Options

- **Design the authoring experience for people typing by hand.** Rejected: it buys terseness and forgiving syntax at the cost of precision, and those are costs an agent does not need paid.
- **Hold every surface to a standard of being read by people.** Rejected: people read little of what agents write, and the standard costs precision where an agent needs it.

## Consequences

- How hard a language or model is for a person to learn counts for little. How well agents write it counts for more.
- An agent's fluency in a language depends on how much of that language exists to learn from, so an uncommon language needs a fast, strict checker to make up for it.
- The surfaces meant for people are few and chosen: the plan, a diagnosis, and the history of who changed what.
- The server describes its kinds in one read: `GET /v1/kinds?tenant=T` returns every kind revision the tenant sees, to any token that may read the tenant. Cost: a token scoped to a tenant sees the names and shapes of kinds declared above it.
- One surface is given to nobody, agent or person: no route gives a secret's value back ([ADR 0029](0029-secrets.md)). An agent pipes a new value in from a manager and never sees it. Cost: a value nobody kept, such as a generated database password, is read by an instance that has it, which is a changeset with its writer's name. Root on a control-plane machine can still read every value with no record, so the rule limits what tokens see, not what the machine's owner can.

## Not built yet

The server describes its kinds, and does not describe its policies and its documentation yet.
