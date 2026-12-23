---
status: proposed
---

# TypeScript is the one official authoring language

Configuration reaches the server as JSON, and one language is supported for writing it: TypeScript, evaluated by a sealed engine built into the command-line tool, with no Node. Agents write most configuration ([ADR 0015](0015-agent-native.md)), agents write TypeScript more fluently than any configuration language, and types generated from the kinds let an agent or an editor see most mistakes before anything is submitted. The cost is that TypeScript is a general-purpose language: termination and isolation come from the evaluator, not from the language, and a source can be written as a program that is hard to review.

## Decision

- **The tool strips the types in place and runs the result in QuickJS.** The types are taken out by `swc_ts_fast_strip`, which is written in Rust, in its strip-only mode: each type becomes blanks, so every line and column in an error or a declaration is the source file's own, and no source map exists to be wrong. QuickJS is embedded through `rquickjs`. It has a memory limit, and it calls back at a steady count of its own steps, which the tool counts and stops at. Both are in the command-line tool only: no program on a node and no control plane links them. Costs: `enum`, `namespace` and parameter properties are refused, since taking them out would need code in their place; QuickJS is C; and the stripper brings about 130 crates, whose versions are locked.
- **The server's validation is the authority.** The type checker is an editing aid, and a changeset that never passed through it is still fully checked. The tool refuses four things itself, each with a code and a source position: a file that does not parse or run, an import other than a file in its own folder, an object declared twice, and a reference written as a bare name or with a handle of another kind. Every other check is the server's, and the tool adds the position of the declaring call to each rejection; for a field a layer's `override` wrote, it gives the override's position with the declaring call's below it.
- **A source file reads nothing of the machine it is evaluated on but the files in its own folder.** It gets no clock, randomness, environment, network, timer, host module or code made from a string, each refused at its line. It reads no file through a link that leads out of its folder, and no file whole as text or bytes through an import attribute. Every file a source file imports runs, whether or not its names are used. Nothing in a source file can suspend: `await` is refused, and a promise rejected with no handler at the end of the run is refused as a throw is, so no error is lost.
- **Each evaluation runs in a child process, on a person's machine too.** The engine cannot be stopped inside a built-in call, and a child turns that, and an engine defect that ends its process, into a refusal. The tool starts the child from its own binary with an empty environment, so it holds no token, and with its three pipes and no other descriptor. The child opens no file: it asks for each import over its pipe, and the parent reads it. Before it is given a byte of the source it gives up opening files and sockets, writing files and starting processes.
- **The child is no sandbox against a fault of QuickJS itself.** A file that takes the engine over runs as the person: it can name, move and remove their files and signal their processes, and cannot read or write a file or connect. Off Linux there is also no limit on address space.
- **One budget holds for each evaluation, with a limit for each stage.** Reading: 1,000 files, 1 MiB a file and 16 MiB in all. The run: 50,000,000 steps of the engine, 256 MiB of memory and 4 MiB of stack. The child as a whole: 10 s on the clock. The result: 1,000 objects and 8 MiB, which is what a changeset may hold. Every stop is one refusal, T0201 to T0206, and nothing partial is sent. No option raises a limit, so a file gives the same changeset for everyone.
- **The limit that decides is the count of steps,** the same on every machine. The clock is only a guard behind it, set far above what the steps need. One case is left: a file that catches its own stack overflow or its own lack of memory can count how far it got.

## Considered Options

Compared hands-on in [config-language-bakeoff.md](../research/config-language-bakeoff.md) and [config-language-bakeoff-typescript.md](../research/config-language-bakeoff-typescript.md).

- **Starlark.** Ranked second of three, behind HCL, in the comparison of CUE, Starlark and HCL, which did not include TypeScript: sealed by design, the fastest, and the only candidate with an exact step limit. Rejected because it has no static types, so every mistake is found by running and editors cannot check anything.
- **HCL.** Ranked first in that comparison. Rejected: the best error display, but the most host code, and reuse and layering would be a dialect this project invents.
- **CUE.** Rejected: no 1.0 and no termination guarantee ([cue.md](../research/cue.md)), and in the comparison one way of checking references silently accepted a broken one and another was quadratic.

## Consequences

- **The type checker is not in the bundle.** The tool writes the declarations, and the person's editor or their own `tsc` reads them.
- Plain style (constants, objects, calls) is a convention, not an enforced subset. The plan is what a reviewer reads.
- The choice is reversible at the cost of rewriting sources, because nothing in the store or the API depends on the language.

## Open

- **How a third party shares a reusable, parameterised package, and how a source depends on it.** Today a source imports only relative paths inside its own folder, a bundle carries a finished change between clusters rather than a parameterised one, and Helm charts can only be imported ([ADR 0007](0007-import-only-compatibility.md)). So nothing fills the place Helm charts fill. One option is on the table, and it is not decided. A package is a typed function from options to objects. It is published as a content-addressed module, in the cluster's own artifact registry or any OCI registry, and imported by name and hash. The tool fetches and bundles it before the sealed evaluation, so the engine still reads no network. A lockfile records the hashes, and there is no resolver, no version ranges and no install scripts. A package is trusted through endorsements, as bundles are. Cost: a package that needs a runtime's own APIs, such as Node's or a browser's, does not run in the sealed engine, and an upgrade is a new hash written into the lockfile by hand or by a tool.

## Not built yet

The tool evaluates a file and applies it. Not built: an evaluation by the control plane, which would run in a process of its own with the same budget; a cgroup for each evaluation on Linux; the written declarations; and packages.
