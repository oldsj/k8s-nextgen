---
status: proposed
---

# A small purpose-built type system for kinds, with CEL for constraints and policy

Kinds are objects, so the types that describe them live in the store and are evaluated by the server on every plan. Kinds are described with a small fixed set of constructs (scalars with units, enums, records, lists, maps keyed by name, tagged unions, references, labels, optional fields with defaults) and constraints are written in CEL, the same expression language policy uses. The constructs answer specific Kubernetes mistakes: quantities as strings, unions with no tag, and lists that are really maps.

## Considered Options

- **CUE or a similar configuration language as the schema language.** Rejected: more powerful, much harder to learn, and the server needs something it can evaluate quickly and explain clearly.
- **JSON Schema or Protobuf.** Rejected: neither has typed references, units or tagged unions as first-class constructs.
- **A new expression language for constraints.** Rejected: CEL exists, has a Go implementation, always terminates and has no side effects.

## Consequences

- The set of constructs is closed, so a shape it cannot describe cannot be a kind.
- CEL becomes part of the public surface: kind authors and policy authors both write it.

## Open

- **What a text field does with bytes that are not valid UTF-8.** The first build assumes it refuses them: a request whose text holds invalid UTF-8, an overlong encoding or a `\u` escape of a lone surrogate is refused before it is decoded, naming the byte. Without the refusal, each bad sequence committed replaced by U+FFFD, so the value stored was not the value sent and nothing said so ([REPORT.md](../../experiments/first-build/verify/REPORT.md), the `limits` attack). NUL bytes commit and read back exactly. Overturning the choice keeps such text as bytes, which every reader must then handle, or replaces it with a warning in the plan.
