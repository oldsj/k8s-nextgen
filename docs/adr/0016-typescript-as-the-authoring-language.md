---
status: proposed
---

# TypeScript is the one official authoring language

Configuration reaches the server as JSON, and one language is supported for writing it: TypeScript, evaluated inside the Go binary by a sealed, embedded engine with no Node. Agents write most configuration ([ADR 0015](0015-agent-native.md)), agents write TypeScript more fluently than any configuration language, and types generated from the kinds let an agent or an editor see most mistakes before anything is submitted. The cost is that TypeScript is a general-purpose language: termination and isolation come from the evaluator, not from the language, and a source can be written as a program that is hard to review.

## Considered Options

Compared hands-on in [config-language-bakeoff.md](../research/config-language-bakeoff.md) and [config-language-bakeoff-typescript.md](../research/config-language-bakeoff-typescript.md).

- **Starlark.** Ranked second of three, behind HCL, in the comparison of CUE, Starlark and HCL, which did not include TypeScript: sealed by design, the fastest, and the only candidate with an exact step limit. Rejected because it has no static types, so every mistake is found by running and editors cannot check anything.
- **HCL.** Ranked first in that comparison. Rejected: the best error display, but the most host code, and reuse and layering would be a dialect this project invents.
- **CUE.** Rejected: no 1.0 and no termination guarantee ([cue.md](../research/cue.md)), and in the comparison one way of checking references silently accepted a broken one and another was quadratic.

## Consequences

- The server's validation is the authority. The type checker is an editing aid, and a changeset that never passed through it is still fully checked.
- The control plane evaluates a source in a separate process with a budget of time and memory, because the engine has no hard memory limit.
- The type checker ships as a separate executable. It cannot be linked into the Go binary.
- Plain style (constants, objects, calls) is a convention, not an enforced subset. The plan is what a reviewer reads.
- The choice is reversible at the cost of rewriting sources, because nothing in the store or the API depends on the language.
