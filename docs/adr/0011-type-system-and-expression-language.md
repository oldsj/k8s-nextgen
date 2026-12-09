---
status: proposed
---

# A small purpose-built type system for kinds, with CEL for constraints and policy

Kinds are objects, so the types that describe them live in the store and are evaluated by the server on every plan. Kinds are described with a small fixed set of constructs (scalars with units, enums, records, lists, maps keyed by name, tagged unions, references, labels, optional fields with defaults) and constraints are written in CEL, the same expression language policy uses. The constructs answer specific Kubernetes mistakes: quantities as strings, unions with no tag, and lists that are really maps.

Records and tagged unions are values of one field, carried whole in a log entry like lists and maps. A record is a JSON object keyed by sub-field identity, and a union names its variant's identity and holds its value. Sub-field identities come from the kind's one identity space and are never reused. A record's sub-field may be a reference, which the store keeps under that identity ([ADR 0008](0008-identity-references-and-deletion.md)); the first build allows it in a list of records only, not in a record inside a map or inside another record. How a query shows them is [ADR 0012](0012-sql-over-a-logical-schema.md)'s, and how an engine stores them is the engine's. The representation is decided and built with stage 4, which needs records for ports; unions are not built. Building either changes nothing stored, because field values already carry JSON and the kind that describes kinds only gains constructs.

## Considered Options

- **CUE or a similar configuration language as the schema language.** Rejected: more powerful, much harder to learn, and the server needs something it can evaluate quickly and explain clearly.
- **JSON Schema or Protobuf.** Rejected: neither has typed references, units or tagged unions as first-class constructs.
- **A new expression language for constraints.** Rejected: CEL exists, has a Go implementation, always terminates and has no side effects.

## Consequences

- The set of constructs is closed, so a shape it cannot describe cannot be a kind.
- CEL becomes part of the public surface: kind authors and policy authors both write it.
- Changing one sub-field of a record or union writes the whole field, and a change effect belongs to a top-level field.

## Open

- **What a text field does with bytes that are not valid UTF-8.** The first build assumes it refuses them: a request whose text holds invalid UTF-8, an overlong encoding or a `\u` escape of a lone surrogate is refused before it is decoded, naming the byte. Without the refusal, each bad sequence committed replaced by U+FFFD, so the value stored was not the value sent and nothing said so (found by the stage 1 verification). NUL bytes commit and read back exactly. Overturning the choice keeps such text as bytes, which every reader must then handle, or replaces it with a warning in the plan.
