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

- The server's validation is the authority. The type checker is an editing aid, and a changeset that never passed through it is still fully checked. In the first build the tool refuses four things itself, each with a code and a source position: a file that does not parse or run, an import other than a file in its own folder, an object declared twice, and a reference written as a bare name or with a handle of another kind. Every other check is the server's, and the tool adds the position of the declaring call to each rejection; for a field a layer's `override` wrote, it gives the override's position with the declaring call's below it ([plans/stage5.md](../../experiments/first-build/plans/stage5.md), "Build log: slice 1" and "Build log: slice 2").
- A source file reads nothing of the machine it is evaluated on but the files in its own folder. In the first build it gets no clock, randomness, environment, network, timer, host module or code made from a string, each refused at its line. It reads no file through a link that leads out of its folder, and no file whole as text or bytes through an import attribute. The tool follows no source map but the one it makes. Every file a source file imports runs, whether or not its names are used. Nothing in a source file can suspend: `await` is refused, and a promise rejected with no handler at the end of the run is refused as a throw is, so no error is lost.
- The control plane evaluates a source in a separate process with a budget of time and memory, because the engine has no hard memory limit. First-build limit: the command-line tool evaluates in its own process, with the engine's interrupt at 2 s and a call depth of 2,000, and no memory limit and no hard time limit. A loop in the file's own code is stopped at 2 s with a refusal, but a built-in call the engine cannot interrupt, such as a regular expression that backtracks or a string repeated to 1 GiB, runs and takes memory without bound until a person stops it; Ctrl-C or SIGTERM ends the process at once, before anything is sent.
- The type checker ships as a separate executable. It cannot be linked into the Go binary. The first build ships none. It writes the declarations, and the person's editor or their own `tsc` reads them.
- The two libraries add 14.0 MiB to the first build's binary on macOS arm64, 10.3 MiB stripped, on every machine that carries it, nodes included. Measured once, by linking one call to each into a copy of the prototype.
- Plain style (constants, objects, calls) is a convention, not an enforced subset. The plan is what a reviewer reads. In the first build's examples a layer is an import and one call, and a helper function is used twice: for a command line that two workloads share, and for the fields six workloads share, each written at its call.
- The choice is reversible at the cost of rewriting sources, because nothing in the store or the API depends on the language.

## Open

- **How a third party shares a reusable, parameterised package, and how a source depends on it.** Today a source imports only relative paths inside its own folder, a bundle carries a finished change between clusters rather than a parameterised one, and Helm charts can only be imported ([ADR 0007](0007-import-only-compatibility.md)). So nothing fills the place Helm charts fill. One option is on the table, and it is not decided. A package is a typed function from options to objects. It is published as a content-addressed module, in the cluster's own artifact registry or any OCI registry, and imported by name and hash. The tool fetches and bundles it before the sealed evaluation, so the engine still reads no network. A lockfile records the hashes, and there is no resolver, no version ranges and no install scripts. A package is trusted through endorsements, as bundles are. Cost: a package that needs a runtime's own APIs, such as Node's or a browser's, does not run in the sealed engine, and an upgrade is a new hash written into the lockfile by hand or by a tool.
