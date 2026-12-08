---
status: accepted
---

# References may start unresolved, and are protected once resolved

Kubernetes references are name strings with no integrity, which was deliberate: it lets independent people and tools create objects in any order. The cost is that nothing stops an object in use from being deleted. Here there is one type of reference with two states: it may be unresolved when created (the plan flags it and dependents wait), and once resolved its target cannot be deleted while the reference remains. Policy decides where unresolved references are forbidden.

## Considered Options

- **References must resolve at commit, with weak references marked by the kind's author.** Rejected: a changeset is refused whenever another team has not yet created its half, and whether a reference may wait depends on the situation, not on the kind.
- **No integrity, as in Kubernetes.** Rejected: deleting something in use is the dangerous case and is cheap to prevent.

## Consequences

- A typo in a reference is not an error by default. It shows in the plan as unresolved, and a tenant that wants it to be an error says so in policy.
- Every consumer of a reference has to handle the unresolved state.
