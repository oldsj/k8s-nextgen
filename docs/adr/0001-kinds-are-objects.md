---
status: proposed
---

# Kinds are objects in the store, not types compiled into the binary

The typed model is the center of the design, so where types live shapes everything built on it. A kind is itself an object in the store, the built-in kinds ship as a seed changeset, and SDKs are generated from what the server reports. Compiling kinds into the binary as Go structs is faster to start, but it recreates the Kubernetes split between built-in types and extension types, and it leaves schema changes outside plan, history and dependency tracking, which is what makes upgrading CRDs dangerous.

## Considered Options

- **Go structs compiled into the binary.** Rejected: a new kind needs a new binary, extension kinds become a second-class mechanism, and a schema change cannot be planned.
- **An external schema language (Protobuf, CUE) compiled in at build time.** Rejected for the same reason: the schema still lives outside the store.

## Consequences

- The store needs a small type system of its own (references, unions, constraints, defaults) before it can hold a single workload.
- Changing a kind is a changeset. Its plan must show every object and every other kind the change affects.
- The control plane's own Go code cannot assume a kind's shape at compile time without code generated from the seed changeset.
