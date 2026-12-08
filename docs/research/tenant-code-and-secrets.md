# Code and secrets that tenants bring into the platform

Compiled on 2026-12-08. [The design sketch](../design.md) leaves three questions open about what tenants bring into the platform: whether tenant code runs inside the control-plane process, how a source's evaluation is budgeted from fetch to result, and how secret versions stay in step with an external provider and stay out of snapshots and forks. This note studies how existing systems answer each from primary sources, then recommends what this design should do, naming the section or ADR sentence to change and the cost. Terms follow [CONTEXT.md](../../CONTEXT.md) when speaking of this design; each system is described in its own terms.

Other notes already cover parts of this ground, and this one does not repeat them:

- [agent-platforms.md](agent-platforms.md) found that Agent Substrate and kagent inject credentials at an egress proxy so they "never enter the sandbox", fork only files-only snapshots, and pass per-instance facts as files so they are right after a restore from a shared snapshot. Question 3(b) builds on those findings and cites them.
- [store-evolution.md](store-evolution.md), section 2, recommends that derivations declare what they read and write, form an acyclic graph, and run under a deterministic budget (CEL cost units, WASM fuel and an expansion budget per changeset). Question 1 here is about where that code runs, not how its cost is counted.
- [spike-query-security.md](spike-query-security.md) found that SQLite's hard heap limit covers the whole process. Question 1 takes that as given.
- [config-language-bakeoff-typescript.md](config-language-bakeoff-typescript.md), "Sealing and budget", measured goja's limits. Question 2 takes its numbers as given.
- [secrets.md](secrets.md) compared how Kubernetes, Nomad, Vault, SPIRE, Fly.io, systemd, Swarm and ECS deliver secrets. Question 3 is about the two gaps it left: staging with an external provider, and snapshots.

Sourcing: a plain link was opened on that date and the claim was checked against its text. A link marked "(search)" was not opened; the claim rests on what the search result showed. Where source code was read, the link points at the file read, at a tag or commit where one was available. Statements marked "Inference" are this note's reading, not something a source says. Anything else is under "Not verified" at the end of each section.

## Summary

(Written last.)

## 1. Tenant code inside the control plane

### What the design says today

- design.md, Controllers: "Extensions are sandboxed WASM modules that run inside the control plane. Each declares the kinds it reads and the kinds it writes."
- design.md, Policy: rules are "Evaluated inside the control plane during plan ... Nothing outside the process is called, so a policy cannot become a point of failure for the API. Sandboxed modules cover what the expression language cannot express."
- design.md, Tenancy, and [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md): control-plane quota covers "evaluation of controllers and derivations, by CEL cost estimates and WASM fuel".
- [ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md), the row "Malicious tenant through the API": it reaches "The control plane's own resources, through the code and queries a tenant may submit: kinds, CEL, SQL, derivations and WASM controller modules", limited by "CEL cost limits, WASM fuel, query budgets, and the tenant filter on every query. Whether tenant modules run out of process is open". The row for a compromised control plane says it reaches "Everything".
- [ADR 0011](../adr/0011-type-system-and-expression-language.md) chooses CEL because it "always terminates and has no side effects".
- The open question: "Whether WASM controller modules from tenants run out of process."

So five kinds of tenant code meet the control plane: CEL in kinds and policies, SQL queries, derivations, WASM controllers, and (question 2) the TypeScript of a source, which already runs in a separate process.

(Sections below are filled in as the evidence comes in.)

## 2. Evaluation budgets for sources

### What the design says today

- design.md, Authoring: "When the control plane evaluates a source, it does so in a separate process with that budget, never inside itself, because the engine has no hard memory limit of its own." The engine "has no network, no clock and no randomness, and it cannot read files: the tool resolves a source's imports ... and bundles them before evaluation."
- design.md, Delivery from Git: "The control plane evaluates the source in a separate, sealed process with a budget of time and memory, produces a changeset and plans it."
- [ADR 0016](../adr/0016-typescript-as-the-authoring-language.md): "The control plane evaluates a source in a separate process with a budget of time and memory, because the engine has no hard memory limit."
- The open question (*first build*): "One budget around a source's whole pipeline (fetch, bundle, evaluate, validate, result size) and across concurrent evaluations, not only per process."

What the bake-off measured ([config-language-bakeoff-typescript.md](config-language-bakeoff-typescript.md), "Sealing and budget" and "Timings and binary size"), with a default budget of 2 seconds, call depth 2,000 and 256 MiB of heap growth:

- goja stops loops (interrupt), deep recursion (call depth) and doubling strings (its own length limit) natively.
- It has no memory limit and no step count. A watchdog that reads the Go heap every millisecond stopped a doubling array at a process peak of 447 MiB, and could not stop "2 GiB inside one built-in call": "The interrupt cannot land inside a built-in", so the watchdog ended the process.
- A legitimate 10,000-workload source peaked at 213 to 251 MiB, "close to the default 256 MiB memory budget", which the note calls "a flaky budget".
- Nothing ran concurrently. At 213 to 251 MiB a peak each, four evaluations at once hold about 1 GiB (Inference, from those figures).

## 3. Secrets across providers and snapshots

### What the design says today

- design.md, Secrets: "The store never holds a secret's value. A secret object records that a secret exists, its versions and who changed them. Values live in a secret provider." "Versions are immutable and references are pinned ... Rotating is a changeset." "A version is kept while anything refers to it." "One default provider ships in the core ... External secret managers are alternative providers." "Delivery uses the workload's identity, as memory-backed files and a local socket."
- design.md, Workload unit: "A workload can be checkpointed, restored, moved and forked." Autoscaling: scale to zero means "Snapshot an idle workload and release its resources." Data model and API: "For production the alternative is to fork the instance from a snapshot and open the shell in the fork."
- [ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md): a tenant's minimum tier "covers every copy of a tenant's state, not only its running instances: volume replicas, memory snapshots, forks and the gateway that terminates its traffic."
- design.md, Networking and identity: L7 runs "in a small proxy per tenant per node ... run inside a sandbox belonging to the tenant".
- The open question: "How an external provider stages a new secret version before a changeset refers to it, and how a memory snapshot or fork that holds secrets is authorized, encrypted and expired."
