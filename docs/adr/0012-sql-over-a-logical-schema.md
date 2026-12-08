---
status: proposed
---

# Queries are read-only SQL over a logical schema

Queries across objects and across time are the center of the design, and operators already know SQL. Queries are read-only SQL in which each kind appears as a table, a reference is a join, and any query can be run as of a past time. The schema queried is logical: it is defined by the kinds, never by how the store lays out its files, because details of etcd leaked through Kubernetes' watch interface and could never be removed.

## Considered Options

- **A purpose-built query language.** Rejected: something new to learn and to build tools for, with no gain over SQL for joins and time.
- **Filters on one kind at a time.** Rejected: "what depends on this" and "what was running then" are joins.
- **Exposing the store's own tables.** Rejected: every change to the storage layout would break users.

## Consequences

- A translation layer sits between the logical schema and the physical one, and it must be kept even when the two happen to look alike.
- Subscriptions are narrower than queries: one kind with filters, and joins along references. Watching arbitrary SQL is not offered.
