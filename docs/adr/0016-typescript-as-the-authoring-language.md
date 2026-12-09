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

## Open

- **How a third party shares a reusable, parameterised package, and how a source depends on it.** Today a source imports only relative paths inside its own folder, a bundle carries a finished change between clusters rather than a parameterised one, and Helm charts can only be imported ([ADR 0007](0007-import-only-compatibility.md)). So nothing fills the place Helm charts fill. One option is on the table, and it is not decided. A package is a typed function from options to objects. It is published as a content-addressed module, in the cluster's own artifact registry or any OCI registry, and imported by name and hash. The tool fetches and bundles it before the sealed evaluation, so the engine still reads no network. A lockfile records the hashes, and there is no resolver, no version ranges and no install scripts. A package is trusted through endorsements, as bundles are. Cost: a package that needs a runtime's own APIs, such as Node's or a browser's, does not run in the sealed engine, and an upgrade is a new hash written into the lockfile by hand or by a tool.
