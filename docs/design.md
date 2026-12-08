# Next-generation cluster orchestrator: design sketch

- **Status:** Draft, exploratory. Nothing here is built.
- **Date:** 2026-12-07
- **Purpose:** A thought experiment and a solo open-source project, built to learn and to be used by its author first. A product is a long shot, not a goal.
- **Center:** The state model. Built-in nodes, networking, autoscaling and delivery are what the state model makes cheap, not the reason to build.
- **Principle:** Integrated inside, pluggable at the edges. Everything below the API is one product with one supported path.
- **Terms:** Defined in [CONTEXT.md](../CONTEXT.md).
- **Decisions:** Recorded in [adr/](adr/). Every ADR is proposed: it is the starting point, and building tests it.
- **Name:** `k8s-nextgen` is a working name. The final name is chosen at publication and contains neither "k8s" nor "kube", because the system is not Kubernetes-compatible.
- **Audience:** Written to be published for feedback once the design has settled. Not public yet.
- **Scope:** What a greenfield replacement for Kubernetes looks like, what it makes possible, who else is working on parts of it, and what gets built first.

## Summary

Kubernetes is a key-value store of loosely typed objects with dozens of independent polling loops around it. Most of its day-2 pain comes from that foundation: half-applied changes, references that are only name strings, no record of why anything happened, and no history.

This design changes the foundations: the state store, the workload unit, the network model, and how nodes and capacity are managed. Node operating system management and every kind of autoscaling are part of the core, not add-ons. The state store is the most valuable change: its parts exist in other systems, but no orchestrator combines them. The first thing built is the core state model with a minimal runtime on one machine. It does not start as a tool beside existing Kubernetes clusters.

## Principles

Five ideas recur through the design and settle most arguments within it.

1. **The state model is the center.** Transactions, typed references, plan and apply, history and explain come first. Built-in nodes, networking, autoscaling and delivery are what the state model makes cheap.
2. **Integrated inside, pluggable at the edges.** Everything below the API is one product with one supported path. Provider interfaces exist only where the system meets something it cannot choose for the user.
3. **Agent-native.** Agents are the main users of every surface: they write the configuration, read the plans and diagnoses, and operate the cluster. People state intent, approve and audit. See [ADR 0015](adr/0015-agent-native.md).
   - Strict types, explicit over terse, and no shortcuts that exist only to save typing.
   - Every answer from the server is structured data first, with a readable sentence on top. A rejection names the object, the field, the rule and a suggested fix.
   - The server describes itself: kinds, policies and documentation are served by the API, so an agent needs nothing but the cluster.
   - A person who approves a change reads the plan, not the source, so the plan stays readable by a person.
4. **Choices state their limits.** Where options differ in what they can do, there is a small fixed set of named choices, and the plan states each choice's limits when it is made, never when something fails. Choosing a Pinned volume says at once that the workload cannot be moved live. Volume classes, isolation classes, device classes, node modes, node trust tiers and lifecycles, tenant separation levels, priority classes, gateway classes and cut-off behaviors all follow this.
5. **Failures explain themselves.** Every failure has a stable code, the facts, the root cause and a fix, and its message is tested like any other feature. Nobody should need to learn where the system keeps its clues. See [ADR 0017](adr/0017-diagnoses-are-declared.md).

## Problem

- **No transactions.** A change touching ten objects is ten independent writes. A failure in the middle leaves a mixed state.
- **No referential integrity.** A Deployment refers to a Secret by name. Nothing stops the Secret being deleted, and "what depends on this" needs a scan.
- **No causality.** "Why is this pod pending" is answered by reading events and controller logs across several components.
- **No history.** The store holds current state only. "What did the cluster look like at 03:00" needs an external tool.
- **Extension by privileged pod.** An operator is a separate program with broad RBAC and a hand-written reconcile loop.
- **Weak isolation and tenancy.** Containers share a kernel, and namespaces are a naming convention with policy attached.
- **Networking built from parts.** Pod IPs, kube-proxy, CNI, NetworkPolicy and a service mesh each solve a slice.
- **Disruptive moves.** Draining a node kills and restarts its workloads.
- **Nodes managed elsewhere.** The node operating system, its configuration and its upgrades live in a different tool with a different API, so a node upgrade and the workload moves it causes are never one change.
- **Autoscaling as uncoordinated add-ons.** Replica count, pod size, node count and scale to zero are four separate projects with separate signals. They react to each other after the fact and can conflict.
- **VMs as an afterthought.** Long-lived virtual machines run through an add-on that wraps them in pods.

## Goals

- Atomic, plannable changes across any set of objects.
- Typed references between objects, enforced by the server.
- A queryable history of state and of the cause of each change.
- A clear answer to "did my change work, and if not, what is wrong and how do I fix it", without knowing where to look.
- Hard isolation for every instance, with no unsandboxed option, and workloads that can be snapshotted, moved and forked.
- Identity-based networking with no separate mesh.
- One scheduler for services, batch and accelerators.
- Containers, virtual machines and WASM modules as equal primitives.
- An IPv6-only cluster network with one encrypted encapsulation between nodes, no CNI plugin and no virtual-IP proxy. HTTP and gRPC get L7 by default, and other traffic is L4 in eBPF.
- Node operating system, configuration and upgrades managed through the same API as workloads.
- All autoscaling built in and decided in one place: instance count, workload size, node count and scale to zero.
- A gateway and delivery from Git in the core, with a stated rule for what is built in and what is not.
- A way to import existing Kubernetes configuration.
- Postgres runs well: clusters in the style of CloudNativePG on Pinned volumes, and serverless Postgres in the style of Neon, whose compute scales to zero and wakes on a connection and which gives each pull request a copy-on-write branch.

## Non-goals

- Emulating the Kubernetes API. Operators do not run.
- A new container image format. OCI images remain the input.
- Supporting more than one authoring language officially.

## Design

### State store

A transactional, queryable, versioned store replaces etcd. The semantics are closer to FoundationDB or Postgres than to a flat key-value store with watches.

The store is relational and runs inside the control-plane process, behind a narrow interface the rest of the control plane talks to. It is SQLite under a Raft log (`etcd-io/raft`), run as a single-member cluster from the first build, so every write already goes through the log and high availability means adding members, not a redesign. The leader evaluates each changeset or decision once and replicates its row-level results, never SQL statements or pages, and followers apply them in batches. SQLite is on probation against go/no-go benchmarks. On one test machine with one shared disk it carried 5,000 decisions a second but missed the latency limit. The cause was SQLite's checkpoint running inside the apply loop's commit, and SQLite's writes slowing the Raft log's own sync on the shared disk. With SQLite's files off that disk and the Raft loop sending entries to followers before it syncs its own log, as etcd does, p99 fell to 42 ms. Checkpoints therefore never run inside the apply loop's commit. The probation is decided by benchmark B1 on three machines, each with its own NVMe drive. The named fallback is in-memory replicated state fed by the same log, with SQLite kept for history and queries. Large kind migrations replicate in chunks behind one switch, and tenant queries never read the writer's file. A committed entry always applies: every check happens before an entry is proposed. See [ADR 0009](adr/0009-sqlite-under-raft-in-process.md).

- **Multi-object transactions.** A changeset commits fully or not at all.
- **Typed references.** A reference is a foreign key. Deleting a referenced object is rejected or appears in the plan.
- **Full history.** Every revision of every declared object is recorded with the changeset and actor that produced it, and kept as the rules below allow. Decisions and observations have shorter retention.
- **Queries.** Clients query across objects, at the current time or a past one, and subscribe to one kind with filters, not only to a resource type.

History is kept in three ways:

- **Recent history stays in the store**, for a period set by policy per tenant, with a floor the cluster enforces. Decision history is kept in time-partitioned tables, which are dropped whole when they expire.
- **Older history moves to a built-in bucket**, where it can still be queried, more slowly.
- **Redaction is an operation.** It removes a value from history and leaves a record of who removed it, when and why.

### Data model and API

The server owns a typed schema. It expresses things Kubernetes OpenAPI schemas cannot:

- Typed references (`Ref<Secret>`, not a name string).
- Real unions ("exactly one of these").
- Constraints and defaults in the schema itself.

Kinds are data, not code. A kind is itself an object in the store, and the built-in kinds ship as a seed changeset. Adding or changing a kind is a changeset like any other: it has a plan that shows every object it rewrites in every tenant, every other kind it affects, every writer still on an older shape and the server's own code that reads a changed field, and it has a history. There is no split between built-in types and extension types, and SDKs are generated from what the server reports. Where the server's own code depends on a shape, a changeset cannot change it: the kind that describes kinds is the server's type system and changes only with a release, and each release declares the kinds and fields its code reads, decision kinds included. See [ADR 0001](adr/0001-kinds-are-objects.md).

A kind belongs to a tenant and is visible in that tenant's subtree. Core kinds belong to the root, and a kind can be offered to other tenants like any other object. A team defines a kind for itself without cluster-wide rights, and a change to a kind can only affect objects in the subtree that sees it.

**Changing a kind.** The store holds one current revision of each kind, and never holds a current object in a shape that revision does not describe. A compatible change, such as a new optional field with a default, rewrites nothing, and the new field reads as its default. An incompatible change carries a migration in the same changeset, written as declarative steps that the leader checks and runs on every current object before proposing: the plan lists every object the migration rewrites, and readers see the kind and its objects change at one point, never a mix. A large migration is written in chunks no reader sees and made current by one switch, while admission briefly holds new writes to that kind. A rewrite that changes nothing that runs restarts nothing. Rolling back an incompatible change is a new kind change with its own migration, which can be lossy. History is never migrated: a past revision keeps the shape it was written in, and a query as of a past time uses the kinds as they were then. A migration is recorded as its own actor, and every object it rewrites keeps its writer. See [ADR 0002](adr/0002-one-revision-per-kind.md).

Clients built against the old shape are protected by expanding first and contracting later. A rename is two changesets: the first adds the new field and keeps the old one working, and the second removes the old one. The server records which kind revision each writer uses, so the plan for the second changeset lists every source and client still on the old shape, and policy can refuse it while that list is not empty. Input in an older shape the kind still accepts is converted forward through the stored migrations, with a warning.

**Declared state, decisions and observed state.** Objects fall into three classes, each with its own write path. A declared object records what someone asked for and changes only through a changeset. Its history stays small, and every entry in it is a person's or a source's choice. A decision records a choice a controller made about a declared object (a placement, an instance count, scaling to zero). It is durable and replicated like declared state, because explain needs it, but it arrives at machine rate, so the current decision per object is kept and older ones move to partitioned history with shorter retention. An instance is a decision, and so are a changeset's outcome and the start and end of each diagnosis, so none of them is lost when the leader changes. Decisions are proposals and pass the same admission as changesets. A decision copies in the facts it relied on, so its reason outlives the observations, and controllers damp their decisions so they do not write on every fluctuation. An observed object records what is happening (an instance, a node's condition), is written by the system, and refers to the declared object it belongs to. It changes constantly and has the cheapest write path and the shortest retention. A summary such as "3 of 3 ready" is a query, not a stored field. See [ADR 0003](adr/0003-declared-decisions-and-observed.md).

The separation is for writing and storage. For reading, the two are unified: asking for `api` returns one view, made of the declaration, the controllers' decisions about it and the current observations. The view is the default way to read an object. Omega kept the two apart for reading as well, and its builders found the whole picture hard to assemble.

Six rules keep the view honest ([research/combined-view.md](research/combined-view.md)):

1. **The server does the join.** One call returns the view, and it is the default read. A reader can also ask for the declaration alone, cheaply.
2. **The system stamps everything.** Every decision and observation records which revision of the declaration it was computed from, and every observation also names the execution it describes: the instance's placement, the node's session and a sequence number. Only evidence from the current placement, sent by the node it is placed on in that node's current session, counts toward current health, and only a recent report can show an instance ready. See [ADR 0028](adr/0028-evidence-outcomes-and-watches.md). The system does this for every kind. It is never a convention left to a kind's author.
3. **The view never guesses.** It separates "seen", "acted on" and "healthy at this revision". Missing news reads as "not yet known", never as "fine". Observations show their age and expire to "unknown" when their writer goes quiet, and the view says when a part could not be read.
4. **Controllers do not act on a gap.** After the observed store restarts, missing observations mean "not yet reported", and nothing destructive happens until they return.
5. **Summaries are computed when read, never stored.**
6. **Health is defined per kind.** No generic roll-up is correct, so whoever writes a kind also defines what healthy means for it.

**One writer per object.** Every object has exactly one writer. A workload declared by a person or a source is theirs alone. A controller that makes a decision about it, such as the autoscaler choosing a count or the scheduler choosing a node, writes its own object that refers to the workload, with the cause recorded. Nodes write observations. The leader rejects a put or delete by any actor other than an object's writer, kinds included; a kind migration rewrites objects of every writer but keeps each one's writer. No two actors can conflict on an object, no ownership is tracked per field, and the chain from observation to decision to action is what explain walks. See [ADR 0004](adr/0004-one-writer-per-object.md).

**Identity and references.** Every object has an identity that the store assigns and that never changes; a name is unique within a tenant at one time, and a new object under an old name gets a new identity. Authors write one type of reference, and it is in one of two states. A reference may be unresolved when it is created: the plan flags it, and the object that holds it waits, so a workload is not placed until its references resolve. Once it resolves, what it protects depends on what refers. A declared object's dependency stops its target being deleted while the reference remains, unless the same changeset changes or removes every referrer. A decision or observation belongs to its target and is retired with it. History and outcomes refer to an identity at a revision and never block anything. Deleting is a retirement with an outcome: a new reference to the object stays unresolved, controllers tear down what they made, dependents first, and the outcome reports anything still held, such as an instance on a node that is away. Policy decides where unresolved references are forbidden, for example in `payments/prod`. This protects against deleting something in use, keeps the freedom for independent teams to create things in any order, and never makes deletion wait on an extension's hook. See [ADR 0008](adr/0008-identity-references-and-deletion.md).

**Types.** A kind is described with a small purpose-built set of constructs, not an adopted schema language. See [ADR 0011](adr/0011-type-system-and-expression-language.md).

- **Scalars with units.** Quantities, durations and sizes are real types, not strings.
- **Enums, records, lists, and maps keyed by name.**
- **Tagged unions.** Every "one of" says which one.
- **References and labels.**
- **Optional fields with defaults**, stated in the kind.
- **Secret** as a type. A field holding a secret is marked in its kind, so plans, history and the platform's own telemetry hide it by type.
- **Constraints** written in CEL, the same expression language policy uses. It always terminates and has no side effects.
- **A change effect on every field**: live (applied to running instances), restart (instances restart in place) or replace (new instances are created and old ones retired). No field is frozen at creation.

The operations change from CRUD per object to:

| Operation | What it does |
|---|---|
| Plan | Takes a changeset, returns the exact diff and blast radius without committing, with rejections and warnings. |
| Apply | Commits a planned changeset as one transaction, once for each request ID. The changeset then records its outcome. |
| View | Returns one object as its combined view: the declaration, the decisions made about it and the current observations. |
| Query | Reads across objects, at the current time or any past time. |
| Watch | Subscribes to the result of a query. |
| Explain | Returns the causal chain behind an object's current state, ending in a diagnosis when something is wrong. |
| Connect | Opens an interactive stream to an instance: a shell, or a forwarded port. |

**Admission.** Proposals, controller decisions included, are checked in commit order, against every proposal accepted before them, so two plans cannot each take the last unit of a quota. A new leader admits nothing until the entries it inherited are committed or it has rebuilt its view from them, and an entry once committed always applies. An approval binds to what was approved (the actor, the tenant, the evaluated input, the policies and the exact diff, which names each reference by identity), not to a store revision: at apply the server plans again, and if the diff or any rejection-tier check comes out differently, including whether the approvals still satisfy current policy, apply fails and shows the new plan. A client names each apply with a request ID, and a retry after a lost reply returns the original result if the request applied. A rejection is not stored, so a retry is a new attempt. Request IDs are ordered per actor, and a retry whose stored result has expired is answered as expired, which does not say whether it applied, and is never applied again. See [ADR 0027](adr/0027-admission-and-idempotent-requests.md).

**Queries.** Queries are read-only SQL over a logical schema. Each kind appears as a table, a reference is a join, and any query can be run as of a past time, reporting where its evidence ends. The logical schema is defined by the kinds and never by how the store lays out its files, so the engine does not leak through the API. Tenants write a restricted subset of SELECT that the server compiles into its own SQL, every relation shows a revision only if it belongs to a tenant the actor may read at the query's time, and a tenant query reads data as of a stated time, never the writer's own file. Subscriptions are narrower than queries: one kind with filters, and joins along references. A subscription to declared objects and decisions resumes from any cursor within retention; one that includes observations resets with a new snapshot when it cannot resume. See [ADR 0012](adr/0012-sql-over-a-logical-schema.md).

**Connect is checked and recorded like a change.** A shell or a forwarded port needs a role that allows it, and each session is recorded in history with who opened it, when, and to which instance. A tenant's policy can forbid shells. For production the alternative is to fork the instance from a snapshot and open the shell in the fork.

**On the wire.** The API is HTTP with JSON and the seven operations above. The server publishes its kinds, and the command-line tool and SDKs are generated from that. Watch is a streaming HTTP response. Anything can be done with `curl`.

Objects come in two tiers. High-level intent objects ("workload `api` needs this image, this secret, and calls `payments`") are expanded on the server by derivations into low-level primitives. The expansion is deterministic and visible in the plan.

### Outcomes and diagnoses

Applying a change and finding out whether it worked are one act.

**A changeset has an outcome.** After it commits, it is converged, failed with a cause, or still progressing, for each object it changed. A change replaced by a later changeset before it converged is marked superseded, naming the changeset that first replaced it. The outcome is opened in the same log entry as the changeset and keeps the evidence that decided it, so a later failure or recovery changes today's view but never whether yesterday's change worked. Apply returns once the changeset is committed and then waits for the outcome by default and prints it. Nothing after the proposal depends on the client staying connected: the wait can be skipped, and the outcome of any past changeset can be read later by changeset or request ID.

**A failure is a diagnosis, not free text.** Every failure a controller can report is declared in advance, and has four parts:

- **A stable code**, with a longer explanation served by the API.
- **The facts**, as typed fields: the exit code, the last lines of output, how many times it has happened, what is still serving.
- **The root cause**, followed across objects along their references when the diagnosis is read: a workload that is not ready because an instance cannot start, because its image cannot be pulled, because a registry credential has expired. The view shows the deepest known cause, not the surface symptom. When the cause is fixed, a diagnosis that only pointed at it ends by itself.
- **A fix**, where the system knows one.

A diagnosis states what the system observed and never guesses. It opens and ends as a decision, and its end records why: the instance became ready, another diagnosis replaced it, or the workload was retired. A workload's diagnoses open and end at a bounded rate, and a brief ready does not reset the count of failures in a row, so a workload that flaps backs off instead of writing without limit. A kind that someone adds declares its own diagnoses. See [ADR 0017](adr/0017-diagnoses-are-declared.md) and [ADR 0028](adr/0028-evidence-outcomes-and-watches.md). Because diagnoses are typed, they can be queried: every workload failing with one code since Tuesday is one query.

A diagnosis points at the line of the source that declared the object, the way a compiler error does:

```
✗ api did not become ready (changeset 42)

error[R0102]: the main process exits on start
  --> services/api.ts:14   export const api = workload("api", {
  instance api-1 on node pi-3 exited with code 1 after 2.1 s, 4 times in a row
  last output:
      FATAL: environment variable DB_HOST is not set
  help: this workload's env declares DB_PASSWORD and LOG_LEVEL only
  next retry in 40 s. Revision 6 is still serving, so nothing is down.
  more: explain R0102
```

**The plan catches what it can before apply**, in two tiers that are kept visibly apart:

- **Rejections are certain.** They come from what the store knows: types, references, policy, quota.
- **Warnings are predictions.** No node can currently fit this workload, the image does not exist or cannot be pulled, the route's hostname has no DNS record. A warning does not block, because the world can change between plan and apply.

**Messages are tested.** Each diagnosis and each rejection has a test that fixes its wording, so a message cannot degrade unnoticed.

### Authoring

The server accepts plain typed data, JSON on the wire. Configuration is data, not code, by the time it reaches the server, and a change is reviewed through the server's plan, so the source language matters less than it does elsewhere.

There is one official authoring language: TypeScript. See [ADR 0016](adr/0016-typescript-as-the-authoring-language.md).

- **The changeset is JSON and the language is a front end.** The server validates everything against the kinds, whatever produced the changeset. Other languages still work, because the API is data, but they are not supported.
- **Types are generated from the kinds.** The tool reads the kinds from the server and writes the type declarations, never a person. An agent or an editor then sees most mistakes before anything is submitted. The type checker is an editing aid and the server is the authority.
- **Evaluation needs no Node.** The tool strips the types and runs the result in an engine embedded in the Go binary.
- **The engine is sealed.** It has no network, no clock and no randomness, and it cannot read files: the tool resolves a source's imports, including configuration files beside it, and bundles them before evaluation. A source therefore evaluates the same way every time.
- **Evaluation runs under a budget of time and memory.** When the control plane evaluates a source, it does so in a separate process with that budget, never inside itself, because the engine has no hard memory limit of its own.
- **Reuse is ordinary code**: constants, spreads and functions, with no templating of text.
- **Plain style is the convention.** Configuration is written as constants, objects and calls. TypeScript also permits writing it as a program, and nothing enforces the plain style. A reviewer, agent or person, reads the plan, which shows the result whatever the source looked like.

HCL, Starlark and CUE were compared against it hands-on, in [research/config-language-bakeoff.md](research/config-language-bakeoff.md) and [research/config-language-bakeoff-typescript.md](research/config-language-bakeoff-typescript.md).

### Workload unit

Three kinds of workload share one API, one scheduler and one network:

| Kind | What it is | Use |
|---|---|---|
| Container | An OCI image run in a sandbox or a snapshot-able microVM. The default. | Services, jobs, anything that ships as an image |
| Virtual machine | A long-lived VM with its own disks and operating system, in the Proxmox or ESXi sense | Appliances, legacy systems, anything that needs its own kernel |
| WASM module | A WebAssembly module with millisecond start, isolated from its node | Small functions, controller modules |

A workload can be checkpointed, restored, moved and forked, within what the classes of its volumes allow. Virtual machines are a core primitive, as Anderson's essay proposes, not a wrapper around a pod.

An instance has an isolation class, from a closed set, handled like volume classes. No instance runs without one: there is no plain-container class. See [ADR 0013](adr/0013-isolation-classes.md).

- **MicroVM** is a separate kernel per instance, in Cloud Hypervisor or Firecracker; which one is open (see [Open questions](#open-questions)). It is the default where the node provides it. It needs hardware virtualization on the node, which bare-metal machines (including ARM boards) and most Intel cloud VMs provide, and ARM VMs on the three large clouds and GPU instance families on AWS do not. On a cloud VM it runs nested: on one AMD machine a microVM did about 63% of runc's commit-bound Postgres throughput (rough), and random memory reads ran at 80 to 86% of the node's. Nothing was measured on bare metal, and whether MicroVM stays the default on cloud VMs is open ([research/spike-microvm.md](research/spike-microvm.md)).
- **Sandbox** is a user-space kernel in front of the node's kernel, gVisor's `runsc`, for nodes that cannot run microVMs, such as ARM VMs on public clouds. It has weaker isolation and a narrower system-call surface, with no privileged containers, raw block devices or kernel parameters, and each of these limits a workload hits has a diagnosis. It costs workloads heavy in system calls, small file operations or networking: on one node Postgres under gVisor did about half of runc's read-only throughput and 60 to 65% of its read-write throughput. It can snapshot, clone from a snapshot and scale to zero, with resume in a fraction of a second when the memory image is on the node and was written by the node's current gVisor build: on one node a sleeping Postgres answered its first connection in 83 to 128 ms from the page cache and in about 0.4 s from disk. A memory image from another gVisor build is refused, so upgrading gVisor on a node turns its sleeping instances into cold starts. gVisor documents restore on another node with matching CPU features; that was not tested. It cannot move live: a move is stop, copy and restore, with every open connection reset, and the plan says so. A statement that was running may still commit after its client sees the reset, so a client treats the outcome of an interrupted transaction as unknown ([research/isolation-without-kvm.md](research/isolation-without-kvm.md), [research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md)).

A tenant's policy can require the microVM class, and the scheduler then places its workloads only on nodes that provide it. The first build runs instances in the Sandbox class, because it needs no KVM and runs anywhere, including a Linux VM on a Mac. The MicroVM class is built next.

A virtual machine is always exactly one instance, known by name. Many identical copies from one image is what a container workload already is, so the VM kind is for the machine that matters individually.

- It is never rolled out and never replaced by a new copy.
- A change to its CPU or memory is a restart.
- When its node is drained it moves live if its volumes are Portable and its hypervisor moves guests live. Otherwise the plan says it will be stopped and started.

A workload also has one of two lifecycles: it runs until stopped, or it is a job that runs to completion.

**Readiness is one check per workload.** The default needs no configuration: the main process is running and every port the workload declared accepts connections at the instance's address, judged by a probe taken after the process has run for a moment and reported within the last few seconds. A workload can replace it with an HTTP path or a command. Routing, rollouts and changeset outcomes all use this one check. There is no separate liveness check. An instance restarts when its process exits, and a workload can ask to be restarted if it has not been ready for a stated time. Each restart is a new placement generation, decided after a recorded backoff, and the instance counts its failures in a row, so a report from before the restart never counts toward health.

**Configuration files are part of the workload.** A workload declares its files, with content written inline or imported from a file beside the source. They belong to the workload's revision, so a change to a file is a planned rollout and a rollback restores the old content. Configuration shared between workloads is a constant in the source. Large or binary data is an artifact.

An instance normally runs one image, its main. It may also run helpers that share its network identity and volumes, for something that must share a disk or localhost with the main process. Each part has a declared role, main or helper, and a start and stop order. The platform already does the two most common helper jobs, log shipping and, for HTTP and gRPC ports, the L7 proxy, so helpers are the exception.

### Volumes

A volume belongs to one of three classes. Each class has fixed abilities, and a provider implements a class fully or not at all. Nothing is optional within a class.

| Class | What it is | Abilities | Effect on the workload |
|---|---|---|---|
| **Portable** | Storage that follows its instance. The default. | Snapshot, clone, move | Can be forked and moved live |
| **Pinned** | A raw device local to one node. Fastest. | None | The instance stays on its node |
| **Shared** | Storage mounted by many instances at once | Mount from any node | Instances can move, because the volume stays where it is. They cannot be forked. |

What a workload can do follows from the classes of its volumes, and the plan says so at declaration: "this workload cannot be moved live because `data` is pinned". Each class also states whether its move is live or stop-and-copy, so the scheduler knows what a move costs. See [ADR 0006](adr/0006-volume-classes.md).

The default Portable provider on bare metal is copy-on-write storage local to a node, replicated synchronously to one replica in the same site: NVMe, an LVM thin pool (dm-thin), DRBD 9 with protocol C, and virtio-blk to the VMM, with ext4 or XFS in the guest; a Sandbox instance, which has no block devices, gets the filesystem mounted on the host and passed into the sandbox. Under Firecracker the drive uses `Writeback`, because Firecracker's default ignores the guest's flushes: 200 commits made no host `fsync`. The project writes the control logic (provisioning, configuring DRBD, epochs, moves, snapshots) and adopts the data path. A volume has two copies by default and may have three. A live move goes to the replica's node by preference, where the disk is already present; a move anywhere else adds a third replica, waits for it to catch up, then switches. The epoch advances between the source's pause and the destination's open. A failed move resumes the source on its own in Cloud Hypervisor, writing without its disk lock while the migration tool reports success, so the platform decides a move's outcome from the hypervisor's events and fences the losing side through the volume. How a single-primary DRBD volume lets the destination open it is open. Copy-on-write is at the block layer, never ZFS or btrfs, which cost Postgres much of its throughput in published comparisons. dm-thin has its own cost: after a snapshot, the first write to each chunk copies it, which slowed 4 KiB writes to between a tenth and two fifths of their earlier rate in the first second, depending on chunk size (in a VM, indicative). DRBD 9 is a kernel module outside mainline Linux, so managed images ship it, and a self-managed node installs it or offers only Pinned volumes and cloud block storage. On clouds, cloud block storage can be the Portable provider, with stop-and-copy moves, and network block storage is another alternative. The first build has local volumes only, and replication comes after it. See [ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md).

A Portable volume is fenced. Each volume has an epoch, which the control plane grants and which advances whenever the authority to write moves (a replacement, a move, or running degraded on one copy). A copy that has lost its voters' backing cannot complete a write: it blocks while cut off and fails its blocked writes once it meets the newer holder. Each copy keeps the newest epoch it has learned of, across restarts, and stops acting as holder once it learns of a newer one; a restarted copy writes again only under a configuration it has been granted. No write carries an epoch, so this holds only while the control plane grants one holder per epoch and nobody overrides the block; forcing a copy writable is a data-loss decision, recorded with its actor. On DRBD the epoch is carried by DRBD's generation identifiers, compared when two copies connect. A copy of the instance left running on a cut-off node therefore cannot change the volume once its replacement has started. Every Portable provider implements this or it does not implement the class; for cloud block storage it is a forced detach through the cloud's API. Because replication is synchronous, a write is committed only when the replica has accepted it, and a copy that cannot reach its replica blocks instead of diverging. Synchronous replication adds about 40 to 125 µs to a 4 KiB write in published NVMe tests, and more where a drive lacks power-loss protection ([research/evidence-audit.md](research/evidence-audit.md), item 3). See [ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md).

An epoch advance needs a majority of the volume's voters. Without a witness the voters are the two copies and the control plane, and no advance happens without the control plane's answer. With an optional diskless witness, which holds no data, they are the two copies and the witness: the control plane proposes every change of holder, but DRBD lets the holder and the witness run the volume degraded without it, and the control plane learns of that from DRBD's events. Whether to keep that rule is open ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md)). The control plane has one advance pending per volume at a time, reads both copies after a store restore before it proposes or votes, and counts a returning copy current only once its resync has completed at the current epoch. A decision to accept data loss takes effect only once the degraded holder has accepted the new epoch, or its node is known to be powered off and its copy will be discarded when it returns. A TLA+ model check of these rules, rerun independently, held within small bounds ([research/spike-fencing-model.md](research/spike-fencing-model.md)). Either way only one side of a partition can hold a majority, so one side cannot keep writing while the other promotes a replacement. Only a copy known to be current is promoted; otherwise the volume waits, which is a correct result. Without a witness, a volume that loses its replica while the control plane is unreachable stops writing until the control plane or the replica returns, and the plan says so.

A memory snapshot is valid only with the volume state it was taken with. Neither hypervisor nor gVisor records or checks that state, and restoring over a changed disk answered queries, passed integrity checks and lost acknowledged commits with no error, so the platform stores the volume's epoch or snapshot with every memory snapshot and refuses any other state, older or newer. An instance whose volume was written while it slept starts cold instead of resuming. A fork copies the identity a database keeps in its data, so a forked Postgres gets a new timeline or identity, with the origin's replication slots dropped, before it archives WAL or replicates ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md)).

There is no built-in Shared provider at first. Shared volumes come from external providers such as NFS, EFS or CephFS.

A workload that replicates its own data, such as Postgres with Patroni or CockroachDB, declares so, and the plan steers it toward Pinned volumes and states that it then cannot be forked or moved live. A named option, Portable with one copy, keeps fork and scale to zero without replicating twice; serverless Postgres uses it. It has no replica, so its snapshots share its node's failure domain, its cut-off behavior is Stay, and if the node is lost the volume waits for the node or a restore from backup. Its own protocol decides which member may write. Forking a member of a replicated database creates a second instance with the same identity. That hazard is the application's, not the volume's, and the fork operation has to state it.

### Buckets

A bucket is not a volume. It holds files, and is reached over the network with credentials, not mounted.

- **A bucket is a kind with a provider interface.** A workload declares that it uses a bucket the same way it declares that it calls another workload, and access comes from the workload's identity, with no static keys.
- **One default provider ships in the core:** bucket storage on the nodes' own disks. The core uses it for its own large data: artifacts, instance and volume snapshots and bundles. An external S3-compatible service is an alternative provider.
- **Store backups need a target outside the cluster.** The built-in bucket shares the cluster's failure domain, so it can hold only an extra copy, and the plan warns when no external target is set.
- **Immutable data is mounted as an artifact.** Model weights, datasets and static assets are content-addressed, so they are mounted read-only into any instance and cached on nodes, with no bucket involved.

### Networking and identity

The cluster network has one encrypted encapsulation between nodes, no CNI plugin and no virtual-IP proxy, all built in. See [ADR 0023](adr/0023-networking.md) and [research/networking.md](research/networking.md).

- **Addressing: IPv6 inside.** Each cluster picks a random unique local /48 when it is created, or uses a delegated global prefix. Each instance has its own address, which follows it through live moves and is pushed as a route to the nodes that need it. There is no pod CIDR planning, and addresses carry no tenant bits. Each node also has an address in the prefix, and an instance's only IPv6 route is the prefix, through its node.
- **Transport: an encrypted mesh between nodes.** A node opens tunnels on demand to the peers its placements need, and learns no others. It caches their endpoints and keys, so a cut-off node can still reach peers it knows. Blind relays are used only where NAT requires them. All node-to-node traffic is encrypted, including workload traffic. The tunnels run over whatever the underlay offers, including IPv4-only networks and NAT, so IPv6-only inside does not require IPv6 outside, provided the path carries at least 1,340 bytes of IPv4 (1,360 of IPv6). The node agent measures each peer's path MTU and sets the MTU of the routes via that peer from it, because WireGuard's packets carry no DF and a path that drops fragments would otherwise lose them silently. The mesh starts on WireGuard with a post-quantum preshared key, which each pair of nodes derives between themselves in a hybrid P-384 + ML-KEM-1024 exchange authenticated by keys each node publishes, and the target is kernel IPsec keyed by the node agent ([ADR 0024](adr/0024-mesh-transport.md)).
- **Identity: node keys and placements.** Inside the cluster, the sending node checks each packet's source address against the instance's own interface, and the receiving node checks it against the instances placed on the sending node. Short-lived per-workload credentials cover L7, buckets, the gateway and peering. By default they live 12 hours and are renewed hourly, so they outlast a control-plane outage of up to about 11 hours; a tenant can shorten them. A node can obtain addresses and credentials only for instances placed on it.
- **Policy: declared dependencies.** "A calls B" is one object that drives service discovery, authorization and the dependency graph. There is no separate mesh.

A workload reaches only what it declares. Declaring "calls `ledger`" gives its instances a local name, `ledger`, that resolves on the node to healthy instances of the target. A target that is not declared does not resolve at all. Discovery, authorization and the dependency graph are the same fact, so they cannot disagree, and default deny needs no extra policy. Resolution and load balancing happen on the node, which keeps the control plane out of the request path. A target leaving a load-balanced set is drained from the callers' maps before it is removed.

**Ports are typed by protocol.** `http` and `grpc` ports get L7 by default: request metrics, traces, request-rate autoscaling, retries, timeouts and per-route rules, which a workload can turn off per port. L7 runs in a small proxy per tenant per node, started only when that tenant has HTTP or gRPC instances there. It is the node agent's own binary in a proxy mode, run inside a sandbox belonging to the tenant, so the plaintext of two tenants never shares a process. `tcp` and database ports get L4 in eBPF on the node: allow lists from declared dependencies, load balancing, connection metrics, concurrency signals, and detecting the first connection to a scaled-to-zero workload. eBPF cannot hold a packet, so that first connection is held by the node agent or by the tenant's proxy while the workload wakes.

**Outbound is declared too.** A workload declares each external destination it calls, such as `calls https://api.github.com` or `calls 192.168.1.10:5432`, and anything undeclared is blocked. The plan lists every external destination a workload can reach. Opening all outbound is one line, per workload (`calls internet`) or per tenant (`outbound: open`), and enforcement itself is a tenant setting, on by default.

IPv4 exists only at the edges:

- **Inbound.** Gateways accept IPv4 and IPv6 and forward over IPv6.
- **Outbound.** Each instance also gets a node-local IPv4 address, which its node SNATs for traffic to the internet and to private IPv4 networks. NAT64 is used only on nodes with no IPv4 at all.
- **IPv4-only applications.** Software that can speak only IPv4 to another workload gets a node-local IPv4 alias for that declared dependency, translated by the node. Software that listens only on IPv4 cannot be reached at its instance's address, and its instance is not ready.

### Nodes

A node runs in one of two modes, a closed set stated up front. The plan and policy can tell them apart. See [ADR 0014](adr/0014-node-modes-trust-tiers-and-lifecycles.md).

- **Managed.** The node boots the official image, in which one process, the node agent, is the whole userland. It is immutable, has no shell, and upgrades atomically. The image supports a short named list of hardware, starting with virtual machines and growing one platform at a time. It works completely on the hardware it supports.
- **Self-managed.** The same node agent runs as a single binary on a stock Linux that the operator maintains. It runs workloads, joins the mesh and obeys the same API. Immutability and operating system upgrades are the operator's job. The agent changes the machine it runs on: it turns on IPv6 forwarding, adds its own nftables table and an interface holding the node's address in the cluster prefix, and creates a cgroup per instance with swap off. It needs no CNI plugin and leaves the machine's own IPv6 working.

A machine joins under one rule: a node's private key is generated on the node and never leaves it. Joining exchanges a short-lived, single-use credential for an identity tied to that key.

- **Provisioned machines** get the credential from the machine provider when they are created, tied to the machine object the scheduler already made. No person is involved.
- **Machines added by hand are adopted.** The machine shows a short code, and someone with the right role approves it. The approval is a changeset, so the history shows who admitted which machine.
- **Where a security chip exists**, the machine also proves what software it booted before it is admitted, and policy can require that.

Each node has a trust tier, which says whose workloads it may run. Attested is proven when the machine is admitted; the other tiers are declared then, and a node cannot raise its own tier. See [ADR 0014](adr/0014-node-modes-trust-tiers-and-lifecycles.md).

| Tier | What it is |
|---|---|
| Attested | The managed image, with a TPM-backed identity and proof of what it booted |
| Managed | The managed image, with no TPM |
| Self-managed | A stock Linux whose operator has root |
| Personal device | A laptop or desktop |

- **A tenant's placement policy states a minimum tier.** The cluster's default minimum is set when it is created, from the tier of the nodes it starts with, ignoring personal devices: a homelab of self-managed machines defaults to Self-managed, and a cluster on the managed image defaults to Managed. Adding nodes never lowers it, and the plan always shows it. The minimum covers every copy of a tenant's state, not only its running instances: volume replicas, memory snapshots, forks and the gateway that terminates its traffic. Whether a node is bare metal is a separate fact it reports, and policy can require it independently of the tier. Personal devices run only tenants that explicitly allow them, typically a development tenant.
- **Placement is the control.** No transport or credential limits a node with root to less than the instances placed on it. A node learns only the peers its placements need, and can obtain addresses and credentials only for instances placed on it. Volume fencing is no defence against root on a node that holds a copy, which can force that copy writable.
- **Only an Attested node holds the offline secret cache.** On any other node, after a cold boot while cut off, workloads that need secrets wait for the control plane.

Separately from its tier, a node has a lifecycle: Stable, Spot or Intermittent. A spot machine in a cloud may be reclaimed at any time, and a laptop that sleeps comes and goes. Spot is not a trust level: a spot machine is Managed or Attested with a Spot lifecycle, and a laptop is a Personal device with an Intermittent lifecycle.

- **A Spot or Intermittent node receives only work that opts in**: jobs, and workloads marked as tolerating it.
- **When it disappears it is away, not failed.** Nothing alerts and nothing is urgently rescheduled. A job it was running is retried elsewhere or waits, as the job declares.
- **It keeps its cache**, and rejoins and carries on when it returns. Artifacts are content-addressed and cached on nodes, so a laptop that joins as a personal device shares its build cache with the cluster.

Hardware outside the supported list, such as a Raspberry Pi, starts as a self-managed node and becomes managed when its platform joins the list. The rest of this section describes the managed mode, which follows the Talos model.

- **Immutable, minimal operating system.** The node boots a signed, versioned, read-only image. There is no shell, no SSH and no package manager.
- **API only.** Everything on a node is done through the cluster API with short-lived, automatically rotated certificates.
- **Declarative machine configuration.** A node's configuration is an object in the state store, like any workload.
- **Atomic upgrades.** An upgrade writes a new image beside the running one and switches at boot, with automatic rollback if the node fails to come up healthy.
- **Lifecycle as API operations.** Install, upgrade, reboot, reset and decommission are operations with a plan and a history.

The difference from Talos is that nodes and workloads share one store and one API. A fleet operating system upgrade is one planned change: the plan shows which nodes reboot in which order and which workloads move where, and the scheduler moves workloads off each node first, live where their isolation class and volumes allow.

Nodes keep running when cut off from the control plane. Each node persists its assigned state locally and comes back into it even from a cold boot, as Anderson's essay proposes. What happens to a workload on a cut-off node is its cut-off behavior, described under [When the control plane is unreachable](#when-the-control-plane-is-unreachable).

### Controllers

Two parts turn declared state into running state. Both work from current state, never from a sequence of events, which is the property Kubernetes got right: a missed step or a restart loses nothing.

- **A derivation** is a pure function from objects to objects. It turns a high-level workload into its low-level parts. It is deterministic, so it runs inside the plan, and the plan shows everything a change causes downstream.
- **A controller** observes and acts over time: the scheduler, the autoscaler, a node starting an instance, a machine provider calling a cloud. It writes its own objects with the cause recorded.

Extensions are sandboxed WASM modules, run by the control plane under deterministic fuel, never as pods. Each declares the kinds it reads and the kinds it writes. Whether a tenant's modules run inside the control plane's process or in a process of their own is open (see [Open questions](#open-questions)). This replaces operators as pods with broad RBAC and hand-rolled reconcile loops. A controller may use a durable workflow for a long multi-step operation such as a node operating system upgrade, but workflows are not the model.

Two rules govern controllers. The first goes further than Anderson's essay, which proposes one owner per field.

- **One writer per object.** A controller writes only its own objects and never an object that belongs to a person, a source or another controller.
- **Explicit ordering.** Controllers declare what they depend on and are invoked in that order for a given object, instead of each polling independently and converging eventually.

### Scheduling

One scheduler handles services, batch and accelerators, as Borg did. Gang scheduling, job queues, fair share and device topology are built in. Because workloads can move, the scheduler can re-pack continuously.

A workload states one number per resource: what it needs. For a Sandbox instance the memory number is enforced by the host cgroup around its sandbox, with swap off, because gVisor enforces no limit of its own ([ADR 0013](adr/0013-isolation-classes.md)). There is no separate request and limit, and no class inferred from their relationship.

- **CPU above the stated need** is given when the node has it spare, and taken back without harm.
- **Memory is never oversubscribed** for the critical and standard classes, so those instances are not killed for memory they declared. Batch and best-effort work is packed tighter and is the first to go.
- **The autoscaler adjusts the number** over time from what it observes.

Importance is stated as a priority class, one of a small fixed set of names such as critical, standard, batch and best-effort. There are no priority numbers. Each tenant has quota per class, so marking everything critical runs out of critical quota. The class states intent, and the scheduler decides what it means for preemption and for which resources may be oversubscribed. Preempted work is checkpointed if its isolation class and volume classes allow it, and otherwise requeued and retried. GPU workloads generally cannot be checkpointed by the platform and should checkpoint themselves.

A workload can constrain where it runs by what a node is. A node reports typed facts about itself, such as its site, zone and CPU architecture, and an operator can add labels whose keys are declared. A workload states a constraint, such as `site = "home"`, and the plan warns when no node matches. This is selection only, and never how two objects find each other.

For jobs the scheduler provides job queues, gangs (a set of instances placed all together or not at all) and simple ordering: this job after those. A workflow language with branching, retries and parameters is not in the core. Workflow engines run on top and use jobs and ordering underneath. The job interface is kept sufficient for that: launch, watch, read logs, read the exit status, cancel.

A job can declare a schedule and run on a timer. Each run is recorded with its exit status, and with a diagnosis if it failed.

### Devices

A device, such as a GPU, is an object with typed attributes, written by the node that has it: model, memory, capabilities. A workload asks by constraint ("a GPU with at least 24 GB"), and the scheduler and the autoscaler both reason about it.

A device is offered in one of two classes:

- **Dedicated.** The whole device goes to one instance. That instance cannot be snapshotted or moved live, and the plan says so.
- **Shared.** The device is divided among several instances, where the hardware supports it.

GPU nodes start as self-managed nodes, where a stock Linux and the vendor's standard driver packages work as they do anywhere. A managed node has no package manager and no compiler, and its kernel is this project's own build, so a GPU driver has to be built for every kernel the image ships, signed, and included in the image. Other immutable systems do exactly this, so it is ongoing build work, not an obstacle in principle. With a dedicated device passed into a microVM, the driver runs in the guest's kernel, not the node's.

### Autoscaling

All autoscaling is built in and decided by the scheduler in one loop, so the dimensions never work against each other.

| Dimension | Mechanism |
|---|---|
| Instance count (horizontal) | Add or remove instances against a declared target |
| Size (vertical) | Resize in place by hot-plug where the hypervisor allows it (memory on both, vCPUs only on Cloud Hypervisor, and removing memory is best effort), otherwise move live to a node with room |
| Scale to zero | Snapshot an idle workload and release its resources. The node holds the first incoming connection, in the node agent or the tenant's proxy, while the snapshot resumes. On by default where waking is a snapshot resume. |
| Nodes | Request right-sized machines for demand that does not fit, and remove nodes after moving their workloads away |

- **Scale to zero is the default where it is invisible.** It is on for every Container workload on the MicroVM class, whatever its priority class. It is off by default on the Sandbox class, where each sleep resets the instance's open connections and the first wake after a gVisor upgrade is a cold start, and for VMs, which should not suspend by surprise. Whether it stays off on the Sandbox class is open (see [Open questions](#open-questions)). Any workload can set it either way. A priority class says who gets resources first, so a critical workload may sleep, and it gets capacity first when it wakes.
- **Idle has one definition.** For the whole idle timeout a workload has no inbound connections, nothing waiting in a declared message queue, and no meaningful CPU use. A worker doing background work is never idle.
- **Policy on the workload.** A workload declares minimum, maximum, target and idle timeout. A tenant declares a cost ceiling.
- **Signals built in.** CPU, memory, request rate, concurrency and message-queue depth come from the platform itself, with no metrics adapter. Request rate comes from the L7 proxy on HTTP and gRPC ports, and concurrency from connections on every port. The depth of a message queue is known because the queue is a declared dependency.
- **Machines as objects.** A machine provider (a cloud API, bare metal through PXE and a BMC, or Wake-on-LAN for machines at home) is a controller module. Node count can reach zero. A machine that is powered off stays an object, so the autoscaler can turn idle hardware off to save power and wake it when demand returns.
- **Limits live on the machine provider.** It declares the machine types and zones it may use, whether spot machines are allowed, and a maximum count and spend. Workloads never name a pool of nodes. They state what they need and the scheduler chooses. The plan warns when no machine the provider allows can meet a need.
- **Consolidation.** The scheduler continuously packs workloads onto fewer nodes by moving them, live where it can, and releases the empty ones.
- **Planned, not reactive.** Node provisioning starts when the scheduler decides to add instances, not after pods have failed to schedule.

### Rollouts

The plan states what a change does to running instances, from the change effect of each field: "this changeset restarts 10 instances and replaces none". A field whose change is expensive says so, and policy can require approval for it.

A rollout is a controller's decision, written to the controller's own object. When a new revision breaches its objective, the controller records "revision 8 failed its objective; holding at revision 7". The view shows what was declared, what is running and why they differ. The declaration is not rewritten: it stays at revision 8 until a person or a source changes it, and the failed revision is marked so it is not retried in a loop. What Git says and what the cluster was asked for never disagree.

### Gateway

A layer 4 and layer 7 gateway is part of the network layer. Other core features depend on it: it is the IPv4 edge, it holds connections while a scaled-to-zero workload resumes, it shifts traffic during a rollout, and it enforces identity policy on requests.

- **Routes are objects.** A workload is private unless a route points to it. A route names a hostname or a port, the workload it reaches, who may use it and where it is reachable from, and goes through the same plan and apply as anything else.
- **One object for HTTP and raw ports.** A route carries HTTP, or raw TCP or UDP, with the same settings. There is no second mechanism for databases, SSH or game servers.
- **Who and where are separate settings.** A tenant's policy can forbid any value. See [ADR 0025](adr/0025-sign-in-and-route-reach.md).
  - **Who:** `public` (anyone), `signed-in` (any user who signs in through the gateway), or `members` (signed-in users with a role on the route's tenant).
  - **Where:** `internet`, or `private`: only on networks the gateway listens on privately, such as a LAN, a cloud's private network or a VPN.
  - The default is `members` and `private`. Being a node on the mesh grants nothing here: joining the mesh as a node and reaching a route are separate grants.
- **Gateways have classes.** A cluster can run several gateways, such as one on private networks and one on the internet. Each gateway has a class with fixed abilities, implemented by a provider fully or not at all, as volumes and isolation do. A route names a gateway or gets its tenant's default, and the plan states what the chosen class cannot do. See [ADR 0026](adr/0026-gateway-classes.md).

| Class | Example providers | What it cannot do |
|---|---|---|
| **Built-in** (default) | The Go proxy on nodes | Nothing: L7, sign-in, raw TCP and UDP, holding connections while a workload wakes |
| **Cloud L4** | A cloud TCP load balancer or an announced address in front of built-in gateway nodes | Nothing; it forwards to the built-in class |
| **Managed L7** | A cloud application load balancer, or a CDN in front | Whatever the provider lacks, such as holding a connection during a wake |
| **Tunnel** | An outbound tunnel for a cluster behind NAT | Whatever the provider lacks, such as raw UDP |
- **Certificates are handled.** Public certificates come from a certificate provider (ACME by default). Internal certificates come from the cluster's own authority, and they and every encrypted channel in the system use one algorithm baseline, P-384 with ML-KEM-1024 ([ADR 0018](adr/0018-p384-and-ml-kem-1024-crypto-baseline.md)). Go's TLS defaults prefer a different hybrid, so every internal endpoint names the baseline's key exchange explicitly.
- **One proxy implementation.** The gateway and the per-tenant L7 proxy are the same Go proxy in the node agent's binary, built on existing libraries (Caddy embedded as a library brings ACME and HTTP/3) rather than a new HTTP stack. The API is routes and declared dependencies, so the data plane can change, for example to Envoy at the edge, without the API changing.

### Delivery from Git

Continuous delivery from a Git repository is a core feature, and a small one, because the state store already does most of what Argo CD and Flux exist to add.

| What a GitOps tool adds to Kubernetes | Where it comes from here |
|---|---|
| Diff between desired and live state | Plan |
| Applying a set of objects together, in order | Atomic changeset |
| Drift detection and correction | One writer per object: an object owned by a source cannot be written by anyone else |
| History, audit and rollback | Store history |
| Health and sync status | Explain |

What remains is one object, a **source**: a repository and ref, the entry point to evaluate, a target tenant, and a policy (apply automatically, or wait for approval of the plan). The control plane evaluates the source in a separate, sealed process with a budget of time and memory, produces a changeset and plans it. The plan can be posted back to the pull request before merge.

### Clusters

A cluster is one control plane with one store, and every node joined to it. The store's replicas sit in one site, so commits are fast and the store stays simple. Nodes can be anywhere: remote nodes join over the mesh, and node autonomy keeps their instances running when the link to the control plane drops.

The store is not stretched across regions. A stretched store makes every commit wait on a cross-region round trip, and a link failure leaves one side unable to accept changes.

Most of the reasons teams run many Kubernetes clusters do not apply. Isolation between teams and separate environments are handled by tenants with hard isolation. Different sites and clouds are handled by nodes anywhere. Three reasons for a second cluster remain:

- **Limiting damage.** A bad control-plane upgrade or a corrupted store affects one cluster.
- **Disconnected or separately accredited environments.** An air gap or a classification boundary means the clusters cannot share a control plane.
- **Scale** beyond what one control plane holds.

Multi-cluster support is therefore about clusters that are deliberately independent. There is no control plane above the clusters, because its failure would span all of them. See [ADR 0005](adr/0005-no-hub-above-clusters.md).

- **A change travels as a bundle.** Each cluster takes in bundles and applies them under its own policy.
- **A cluster vouches with an endorsement.** A cluster that has run a bundle healthily signs a statement saying so. Promotion is a policy on the receiving cluster: "apply only bundles that `prod-a` has endorsed for 24 hours".
- **Disconnected clusters use the same mechanism.** The bundle and its endorsements are carried on the same media.
- **Connected clusters can peer.** Peered clusters trust each other's identities, so a workload in one can call a workload in the other.
- **Reaching across a peering reuses offers.** A tenant offers an object to a named peer, and a workload in the other cluster declares a dependency on it by peer, tenant and name. Traffic goes from one cluster's gateway to the other's, with per-workload credentials signed by the origin cluster's authority. The two clusters' meshes are never joined, and a collision between their address prefixes is refused when they peer. Nothing is reachable unless both sides declared it, and each side's plan shows what crosses the boundary. There is no namespace shared between clusters.

### The control plane itself

The control plane is never a workload on itself.

- **One binary, two roles.** A machine runs it as a control-plane member, as a node, or both, chosen by its machine configuration.
- **It upgrades like the operating system.** A control-plane upgrade is an image upgrade of those machines, one at a time, with the same automatic rollback.
- **Expand, finalize, contract.** A release makes only expanding changes to the core kinds and the store's own layout, in a form every binary still allowed to run can run on. Once every member runs it, an explicit finalize records the new cluster version at one point in the log, and rollback to the previous release is refused from then on. Each member records the cluster version as it applies finalize, refuses to start a release the cluster version does not allow, halts at any entry it cannot read, and leads only once it has applied the whole log. Contracting changes wait for the next release. Replicas replicate the revisions a changeset produced, never the changeset to be run again, so members on different versions cannot diverge. An upgrade can be rehearsed first in a nested cluster forked from real state. See [ADR 0020](adr/0020-upgrades-expand-finalize-contract.md).
- **Versions overlap by one.** A control plane supports nodes one version behind the cluster version, so finalizing a release is refused while any reachable node's agent is two versions behind it. A node that is away does not block finalize; when it rejoins, its agent checks its release against the cluster version before it takes any work, including work queued before it left, and upgrades first. A control-plane member halted on an older release does block finalize until it is reinstalled or removed. New controller behavior turns on only at the finalized version. Managed nodes get a new agent with their image. Self-managed nodes need an upgrade path for the agent binary, designed before the first release because it is the first upgrade that will ever run.
- **There is a way in when the API is down.** The state can be read from the store's file on a control-plane machine, and a rollback can be started locally.

### When the control plane is unreachable

The control plane is never in the path of a running request. Every core feature states which side of this line it is on.

- **Keeps working.** Nodes hold discovery data, routes, policy and certificates locally, so running instances keep serving, resolving names and authenticating each other. Certificates live long enough to cover an outage. A node can wake a scaled-to-zero workload whose snapshot it holds, taken with its volumes' current state, and, for a Portable volume, whose current epoch it holds. Tunnels open to peers the node already knows.
- **Stops.** Anything that needs a decision: new placements, scaling beyond what one node can do alone, and changesets. Writes to a Portable volume that has lost its replica also stop, unless a witness gives the third vote.

A cut-off node cannot tell whether it is isolated or the control plane is down, and the control plane cannot tell whether the node is dead or unreachable. A cut-off instance therefore never stops itself on a timer: only the control plane can start a replacement, so while it is down no second copy can appear. Each workload has a cut-off behavior, from a closed set, which says when the control plane starts a replacement for an instance on a node it cannot reach:

| Behavior | What happens | Default for |
|---|---|---|
| Stay | No replacement is started while the node is unreachable. | VMs, whatever their volumes; anything with a Pinned volume or a one-copy Portable volume |
| Replace after lease | The control plane waits out the lease, advances the epoch of the instance's Portable volumes through their voters, and starts a replacement on a current copy. The cut-off copy may still be running, but its writes to the volume cannot complete. | Anything else with a Portable volume |
| Replace now | A replacement starts at once, after the epoch of any Portable volume is advanced. A brief overlap is allowed; for a Portable volume, once the fence is acknowledged, it is limited to stale reads. | Stateless workloads |

The default follows from the workload's volumes, so most workloads never set it. The plan shows which behavior applies and how long the lease is. For Replace after lease it also says that fencing covers the volume only: a late copy can still serve stale reads, and what it does outside its volume is not fenced. Safety does not depend on node clocks. The lease wait assumes only that the control plane's own clock runs at close to the right rate, and it exists to avoid replacing on a brief loss of contact. See [ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md).

- **A cut-off node may** restart its own crashed instances and keep serving the names and secrets it was already given.
- **A cut-off node may not** place, scale or start anything new, apart from waking a scaled-to-zero workload as described above.
- **On rejoin the control plane's record wins.** The node stops any instance that was replaced while it was away.
- **A Spot or Intermittent node being away is expected.** Batch work on it is requeued at once, with no waiting period.

### Tenancy

A tenant is a point in a tree of tenants. It owns objects, quota and policy, and it is the unit of cost attribution.

- **Names** are unique within a tenant.
- **Children inherit** policy and quota limits from their parent and are isolated from their siblings. A team's environments are child tenants: `payments/prod` and `payments/staging`.
- **References across tenants** work only when the owning tenant offers the object. A platform team shares one gateway by offering it.
- **Kinds belong to tenants** too, so the reach of a schema change is bounded by the tree.
- **Control-plane resources are quota**, inherited like compute: write rate and changeset size, with a fair queue per tenant in front of the store's single writer; query cost, with an estimate, row, byte and time limits and a budget, each tenant query run in a worker process outside the control plane under operating-system limits and charged to the tenant its actor authenticated as; evaluation of controllers and derivations, by CEL cost estimates and WASM fuel; subscription counts; and history and observation storage and write rate. Kubernetes added fairness to its API server late ([research/k8s-lessons.md](research/k8s-lessons.md), lesson 3.2); here it is in the model from the start. See [ADR 0022](adr/0022-control-plane-quota-and-authorization.md).

How far a tenant is separated from others is a closed set of four levels:

| Level | What is shared | Use |
|---|---|---|
| Shared machines | Nodes. Every instance is still in its own sandbox or microVM. The default. | Teams that trust the platform |
| Dedicated machines | The control plane only. The tenant's subtree runs on machines that hold nothing else. | Protection against hardware side channels and noisy neighbors, compliance, separate billing |
| Nested cluster | The parent's nodes, which supply its capacity. The tenant runs the same binary as workloads, with its own store, version and controllers, joined to the parent by peering. It can be combined with dedicated machines. | Developing and upgrading the platform against real state, throwaway end-to-end environments, platform previews per pull request, tenants too heavy for shared control-plane budgets |
| A separate cluster | Nothing | An air gap or a separate accreditation |

Shared machines, dedicated machines and a separate cluster are each stronger than the last. A nested cluster separates the control plane and not the machines. References between a nested cluster and its parent behave like references across a peering, with no shared transaction, and explain does not cross from one to the other. Tenant-scoped kinds stay the default, because they remove the main reason Kubernetes needs a virtual control plane per tenant. A tenant's history can be forked at a revision into a nested cluster running a new build, to compare the plans and decisions of a new build against the current one. See [ADR 0021](adr/0021-nested-clusters.md).

Dedicated machines are a setting on the tenant, and the scheduler and the machine provider arrange it. A cloud virtual machine dedicated to one tenant still shares its physical host with the cloud's other customers. A node therefore reports whether it is bare metal or a virtual machine, and a tenant's policy can require bare metal. This is separate from the node's trust tier.

### Labels

Labels exist for grouping, not for wiring. Wiring is done by references.

- **Keys are declared on a tenant**, with their allowed values, whether they are required, their default, and who may set them.
- **Queries and policies select by label.** A policy can apply to "everything labeled `data-class: restricted`", and a network rule can say "nothing labeled `internet-facing` may call anything labeled `restricted`". Because dependencies are declared, such a rule is checked at plan time as well as enforced on the network.
- **A label never connects things.** A mistyped label cannot silently disconnect a workload from its callers.

### Access

Every change has an actor: a person, a source or a controller.

- **Roles are granted on tenants** and inherited down the tree. A grant on `payments` covers `payments/prod`.
- **Every request is authorized against the tree.** Because queries are SQL, every query is filtered to the tenants the actor may read. SQLite has no row-level security, so the server's query layer does the filtering: it compiles a restricted subset of SELECT into SQL over relations that each check the tenant of every revision they return. See [ADR 0022](adr/0022-control-plane-quota-and-authorization.md).
- **Access is checked at plan time.** The plan states what the actor may not change, and what needs approval and from whom, before anything is applied.
- **Approval is a property of the changeset.** Two-person review needs no outside tool.
- **People sign in with built-in passkeys or an external provider.** The cluster keeps a small list of users with passkeys (WebAuthn), so the first admin and a homelab need nothing external. Organizations connect an OIDC provider through the identity provider interface. No identity service is shipped. Sources and controllers have identities issued by the cluster. See [ADR 0025](adr/0025-sign-in-and-route-reach.md).

### Secrets

Three things are kept apart: a secret (a static value someone supplies), a workload's identity (issued by the cluster), and an issued credential (short-lived and per instance, such as a database login). Only the first is a secret object. See [research/secrets.md](research/secrets.md).

- **The store never holds a secret's value.** A secret object records that a secret exists, its versions and who changed them. Values live in a secret provider.
- **Versions are immutable and references are pinned.** A workload refers to a specific version. Rotating is a changeset: the plan shows which workloads move to the new version and what that does to their instances. Following the latest version is an explicit opt-in.
- **A version is kept while anything refers to it.** A rollback to a version that has been discarded fails in the plan, not at run time.
- **One default provider ships in the core**, encrypted at rest. External secret managers are alternative providers.
- **Delivery uses the workload's identity**, as memory-backed files and a local socket. Environment variables are an opt-in that the plan flags, because they leak into logs and crash reports.
- **A plan shows "changed", never the value.**
- **A node keeps a sealed copy only when asked.** A secret declared available offline is cached on an Attested node, sealed to the node's hardware, so that a node cut off from the control plane can start its instances again after losing power. Every other secret is in memory only.
- **Bundles carry references, never values.** A site that must carry values gets a separate bundle sealed to the receiving cluster's key.
- **The root key is sealed per control-plane machine** for unattended restart, with recovery shares for new hardware.
- **Backup is one operation with three outputs:** the store, the provider's data, and the root key kept apart.
- **Workloads calling each other need no secrets**, because the network authenticates by identity.

### Policy

A policy is a core kind.

- **Attached to a tenant** and inherited by its children.
- **Evaluated inside the control plane during plan.** Rules are written in a small expression language. Nothing outside the process is called, so a policy cannot become a point of failure for the API. Sandboxed modules cover what the expression language cannot express.
- **Explains itself.** The plan names the policy that blocked a change and the reason.
- **Changing a policy is a changeset.** Its plan lists every existing object that would violate the new rule, before the rule takes effect.
- **Two modes:** enforce and warn.

### Observability

Collection is part of the core, because the platform already owns the runtime, the network and the gateway.

- **Collection with no agents or sidecars.** Logs, resource metrics and connection metrics are produced for every instance, and request metrics and traces for every HTTP or gRPC port that keeps L7 on, each labeled with the object and revision it came from.
- **A recent window, queryable with object history.** The cluster keeps recent telemetry and answers questions that join it to the store: "the logs of the instances that were running revision 7 at 03:00" is one query. Autoscaling, health-gated rollouts and explain all read from it.
- **Objectives as objects.** A service-level objective is declared on a workload and drives rollouts and scaling.
- **Long-term storage is a provider.** Telemetry is exported in OpenTelemetry format to a backend of the operator's choice.
- **Dashboards and paging run on top.** The control plane can serve a small read-only web page for viewing an object, reviewing a plan and reading an explanation. It is off unless the operator turns it on, and it comes after the first build.

### Artifacts

Images, configuration and controller modules are content-addressed, and the cluster acts as its own registry. A bundle is one hash: everything needed to carry a set of workloads to another cluster.

## What is built in

The principle is integrated inside, pluggable at the edges. Everything below the API is one product with one supported path, designed and tested together: the node operating system, the node agent, the network, default storage, the command-line tool and the console. Nothing in the middle is pluggable. There is no network plugin, runtime plugin or ingress plugin, and so no matrix of combinations. Provider interfaces exist only where the system meets something it cannot choose for the user. See [ADR 0010](adr/0010-integrated-inside-pluggable-at-the-edges.md).

Building everything in produces a distribution: separate components bundled together, each with its own state, API and control loop. The aim here is different. A feature is built in when it is expressed in the core's own model, so that it shares the store, the plan and the identity system. Three tests decide where a feature goes.

1. **Shared state.** Does it have to be in the same transaction or plan as the core to be done correctly? Autoscaling, node upgrades, rollouts and delivery from Git all pass.
2. **Load-bearing.** Does another core feature depend on it? The gateway passes (scale to zero, the IPv4 edge), and so does the internal certificate authority (network identity).
3. **The outside world differs.** Is this a place where the system meets something it cannot choose for the user: which cloud or hardware supplies machines, which identity provider, which external secret manager, where long-term telemetry goes? If so, the core defines the interface and ships one default, and the implementation is a provider.

A feature that passes none of these runs on the platform as an ordinary workload.

| Tier | Contents |
|---|---|
| **Core** | State store, API, scheduler, autoscaling, node operating system, network (addressing, mesh, identity, policy), gateway, service discovery and DNS, internal certificate authority, secrets, rollouts, delivery from Git, tenancy and quota, access control and approval, policy, volumes, artifact registry, telemetry collection, a recent queryable telemetry window, objectives |
| **Provider interface, one default shipped** | Machine providers (clouds, bare metal), gateway providers, volume providers, object storage, external secret stores, public certificate issuers, external DNS, identity providers, long-term telemetry storage |
| **Runs on top** | Workflow engines, databases, queues, dashboards and paging, CI, developer portals, ML platforms |

Kubernetes' own history is the caution. Cloud providers and volume plugins started in the core and were moved out behind interfaces, because every built-in implementation is maintained forever. That is why the middle tier exists.

## What this enables

| Feature | Depends on |
|---|---|
| Server-side plan with blast radius; atomic multi-object apply | State store, API |
| "Why" as a query (causal chain for any state) | State store, controllers |
| Time travel: query or diff the cluster at any past time, roll a tenant back | State store |
| Referential integrity; "what depends on this" as a lookup | Data model |
| Non-disruptive node drains, spot reclaims and continuous bin-packing | Live moves of microVMs |
| Scale to zero with fast resume | MicroVM and sandbox snapshots, built-in network layer |
| Instance count, size and node scaling that never conflict | Autoscaling in the scheduler |
| Fleet operating system upgrade as one planned, non-disruptive change | Nodes in the state store, live moves |
| Containers and long-lived VMs on the same nodes, network and policy | VM primitive |
| Knowing at declaration what a stateful workload can and cannot do | Volume classes |
| Seeing which existing objects a new policy would reject before it takes effect | Policy as a kind, plan |
| Clusters joined by peering through their gateways, with no shared address plan | Per-cluster random IPv6 prefixes, gateway |
| Encryption in transit with no service mesh or sidecars | Encrypted node mesh |
| Delivery from Git with the plan shown on the pull request, and no drift | Source object, plan, one writer per object |
| Ingress, certificates and traffic shifting with nothing to install | Gateway |
| Logs and metrics for every instance, and traces for HTTP and gRPC, with nothing to install, queryable together with object history | Built-in collection, store history |
| A kind change that shows every affected object, in every tenant, before it runs, and leaves history in the shape it was written | Kinds as objects, migrations in the changeset |
| Fork production into a debug sandbox; branch an environment per PR | MicroVM and volume snapshots |
| Serverless Postgres: compute that sleeps and wakes on a connection, and a copy-on-write branch per pull request | Portable volumes with one copy, scale to zero, fork |
| A list of every external destination a workload can reach, before it runs | Declared outbound |
| One cluster spanning sites and clouds, with placement as a constraint | Nodes anywhere, encrypted mesh, scheduler |
| Preemption without lost work, where isolation and volume classes allow a checkpoint, and a requeue otherwise | MicroVM checkpoints, scheduler |
| Single-hash bundles; simple air-gapped transfer and endorsement | Content-addressed artifacts |
| Built-in progressive delivery with SLO-gated rollback | Immutable revisions in the store |
| An API safe for agents to operate | Plan, typed diffs, scoped identity |

Rolling a tenant back means a changeset generated from the tenant's declared state at a past revision, shown as a plan like any other. It restores declared objects. It does not restore volume data, secret values that have since been rotated, or what a lossy kind migration discarded, and the plan says which of these apply.

## Kubernetes compatibility

Existing Kubernetes configuration can be imported. The Kubernetes API is never emulated. See [ADR 0007](adr/0007-import-only-compatibility.md).

- **Import.** A tool translates Kubernetes manifests and rendered Helm charts into changesets for the built-in kinds, inferring references from known fields (`secretKeyRef`, selectors, `serviceName`).
- **No emulation.** Operators expect to write status onto objects they do not own and to be served several versions of a type at once. Both contradict the model, so operators do not run.

Existing software falls into three groups:

| Group | Examples | What it takes |
|---|---|---|
| Needs only containers, a network and volumes | Airflow with its Celery or local executor, Temporal, most web services, databases run without an operator | Runs unchanged |
| Calls Kubernetes through a pluggable launcher | Airflow's Kubernetes executor, JupyterHub's spawner, Spark's cluster manager, CI runners | A new plugin for this platform's job interface |
| Built as Kubernetes controllers on custom types | Argo Workflows, Argo CD, Tekton, Kubeflow, cert-manager, every operator | Does not run. Its function is covered by the core, re-expressed as kinds and controllers, or kept on a Kubernetes cluster alongside. |

The examples are from general knowledge of those tools and are unverified.

## Prior art and landscape

Kubernetes' own documented lessons, 56 of them with primary sources, are collected in [research/k8s-lessons.md](research/k8s-lessons.md). Each design decision is checked against that file. Storage-engine options for the state store are assessed in [research/store-options.md](research/store-options.md). How other systems read separately stored state as one picture is covered in [research/combined-view.md](research/combined-view.md). The store under high availability is re-examined in [research/control-plane-store-ha.md](research/control-plane-store-ha.md), the network in [research/networking.md](research/networking.md), and the default Portable provider in [research/volume-storage.md](research/volume-storage.md).

Survey date 2026-12-07. Sources are Hacker News, GitHub and blogs; Reddit was not searchable. Star counts and activity are from the GitHub API on that date. The survey was about a dozen searches, so it does not rule out stealth or internal projects.

### Ground-up orchestrators

| Project | What it is | State |
|---|---|---|
| [Mantissa](https://github.com/MantissaLabs/mantissa) | Rust; no quorum or leader, state replicates by CRDTs and gossip. Author worked on Docker Swarmkit. | 25 stars, active, self-described experimental, tested to ~100 nodes |
| [nebulous](https://github.com/agentsea/nebulous) | Rust; pitched as "a sort of Kubernetes 2.0": global, single binary, Tailnet networking, multi-tenant, live migration | 53 stars, no pushes since July 2025 |
| [Rivet](https://github.com/rivet-dev/rivet) | Rust; stateless functions, stateful workers and containers as primitives, pitched at agent workloads | 7k stars, active |
| [Uncloud](https://github.com/psviderski/uncloud) | Go; no control plane, WireGuard mesh across Docker hosts, aimed at small teams | 5.7k stars, active |
| [Miren](https://github.com/mirendev/runtime) | Go; simpler PaaS on containerd and etcd, launched November 2026 | 125 stars, active |
| [rk8s](https://github.com/rk8s-dev/rk8s) | Kubernetes-compatible reimplementation in Rust | 580 stars |
| [Aurae](https://github.com/aurae-runtime/aurae) | Rust node daemon merging systemd and the kubelet; sits under a scheduler | 1.9k stars |

Most of these aim for "simpler than Kubernetes", not "a better model than Kubernetes".

### By design area

- **Snapshot-able microVMs: crowded.** [Sandstorm](https://github.com/deeplethe/sandstorm) (6k stars) and [tarit](https://github.com/instavm/tarit) do live fork and snapshot for agent sandboxes. [Ravel](https://github.com/valyentdev/ravel) and [Drafter](https://github.com/loopholelabs/drafter) are archived. Fly Machines and Unikraft Cloud are commercial equivalents.
- **Transactional, queryable state store: the parts exist, the combination does not.** [OVSDB](https://www.rfc-editor.org/rfc/rfc7047) has had typed tables, references checked at commit with strong and weak semantics, atomic multi-operation transactions and monitors since 2013, and [Open vSwitch](https://github.com/openvswitch/ovs/blob/main/Documentation/ref/ovsdb.7.rst) added Raft clustering, online schema conversion and monitors that resume after a reconnect. It keeps no history, has no plan step, and a retried write can apply twice. [OVN](https://github.com/ovn-org/ovn/blob/main/ovn-architecture.7.xml) stores intent and derived state in two OVSDB databases and tracks realization on every host with a sequence number. [Nomad](https://developer.hashicorp.com/nomad/docs/concepts/scheduling/how-scheduling-works) keeps its state in memory under Raft ([state_store.go](https://github.com/hashicorp/nomad/blob/main/nomad/state/state_store.go)), schedules optimistically against snapshots with one serial plan applier on the leader, records allocations and deployments as decisions, and lets [`job run -check-index`](https://developer.hashicorp.com/nomad/commands/job/plan) fail if the job changed since `job plan`; the check covers only the job's own index, and history lasts hours. [Omega](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/41684.pdf) committed schedulers' changes to shared cluster state optimistically, and [Borg](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/43438.pdf)'s master re-checks its scheduler's placements, [Datomic](https://docs.datomic.com/reference/filters.html) and [Dolt](https://docs.dolthub.com/sql-reference/version-control/querying-history) answer queries as of a past time, and the [FoundationDB Record Layer](https://arxiv.org/abs/1901.04452) keeps its schema in the store and evolves it. No orchestrator combines changesets across kinds with a plan bound to the diff, kinds that are tenant-scoped objects with migrations in the same changeset, decisions that keep the evidence they used, and an outcome for every changeset. Each of those parts has been built somewhere, and OVSDB's, OVN's and Nomad's scale problems apply to this design directly ([research/state-model-prior-art.md](research/state-model-prior-art.md)). [kine](https://github.com/k3s-io/kine) and [f8n](https://github.com/melgenek/f8n) swap the backend but emulate the etcd API, so they add no transactions, queries or history. [Khronoscope](https://github.com/hoyle1974/khronoscope) does time travel client-side only.
- **Controllers as sandboxed modules: partial.** [wasmCloud](https://github.com/wasmCloud/wasmCloud) orchestrates WASM workloads and [Golem](https://github.com/golemcloud/golem) is durable execution on WASM. Neither uses that as the control plane's extension mechanism.
- **Tenant control planes.** [kcp](https://github.com/kcp-dev/kcp) (2.9k stars) does this while staying Kubernetes-shaped.
- **Node management.** [Talos Linux](https://docs.siderolabs.com/talos/latest/learn-more/philosophy) is the model: a signed read-only image, no shell or SSH, one declarative machine configuration, short-lived certificates. Its [KubeSpan](https://docs.siderolabs.com/talos/latest/networking/kubespan) feature builds a full WireGuard mesh between nodes with automatic discovery. Talos manages nodes through its own API, separate from the Kubernetes API. Talos 1.14 can also run a container directly, without Kubernetes, and its vendor has announced a hypervisor product, which overlaps with this design ([research/node-os.md](research/node-os.md), from search results).
- **Closest in spirit.** [Oxide's Omicron](https://github.com/oxidecomputer/omicron) uses CockroachDB as its control-plane database, for VMs on Oxide racks. CockroachDB became proprietary in November 2024, and Oxide's response was to support the last Apache-licensed line itself ([store-options.md](research/store-options.md)). Its use of saga workflows instead of reconcile loops is from memory and unverified.

### Essays

- [A better Kubernetes, from the ground up](https://blog.dave.tf/post/new-kubernetes/) (David Anderson, 2020): versioned object history, one owner per field, explicit controller dependencies, IPv6 per pod with no Services, overlay or CNI, WireGuard tunnels between nodes, VMs as a first-class primitive, and nodes that keep running without the control plane. The closest written design to this one, and the source of several choices above. It does not cover autoscaling or node operating system management.
- [What would a Kubernetes 2.0 look like](https://matduggan.com/what-would-a-kubernetes-2-0-look-like/) (2025): HCL instead of YAML, pluggable store via kine, a native package manager. Its [HN thread](https://news.ycombinator.com/item?id=44317825) asks mostly for simpler defaults, a better config language and a non-etcd store.
- [Kubernetes 2.0](https://justingarrison.com/blog/2024-06-06-kubernetes-2.0) (Justin Garrison, 2024): optional etcd and a versionless API.

## Why no orchestrator has filled the gap

- **The state model is the API.** Typed references and atomic applies mean a different API, which loses Helm charts, operators and kubectl. Projects that kept compatibility kept the etcd-shaped model.
- **The pain has no buyer.** Half-applied changes and slow diagnosis cost every team a little, and nobody has a budget line for them. Agent sandboxes have paying customers, which is why the microVM layer is crowded.
- **It is a large build.** A control-plane database with history, transactions and watches is a lot of work before it runs a single workload.

## Build path

The core comes first: the store, the typed model, plan and apply, history and explain, driving a minimal runtime that runs real OCI images in the Sandbox class on one machine. The first demonstration is small and proves the center:

1. Declare two workloads with a typed reference between them.
2. See the plan.
3. Apply it atomically.
4. Break something five ways and get a tested diagnosis for each: an image that does not exist, a process that exits on start, a declared port the process never listens on, running out of memory, and a dependency that is not ready.
5. Query the state as it was before.
6. Change a kind incompatibly, and see the plan list every affected object and carry the migration. Steps 5 and 6 also run in the other order.
7. Approve a change, lose the reply, lose the controller, replace the workload under the same name, reconnect the old node, and ask what happened to the original change. The answer names the original object, the applied revision, the controller's decision, what actually ran and any missing evidence.

The first build includes whatever would reshape the store if it were added later, and leaves out whatever can be layered on. Its stages are in the [build plan](build-plan.md).

- **In:**
  - **The model.** The type system with kinds as objects, the kind that describes kinds checked by compiled code, and the list of kinds and fields the release's own code reads. Changesets with plan and apply, references, declared objects, decisions and observed objects with the view, history in the shape it was written, explain, and changeset outcomes and diagnoses. One built-in derivation.
  - **The tenant tree.** Every object's name lives in a tenant, so tenants cannot be added afterward without changing every key. The actor and the tenant are recorded on every request.
  - **Identity and deletion.** Every object has a stable identity, and deletion is a retirement. An object with an unresolved reference waits, so a workload is not placed until its references resolve.
  - **One writer per object**, enforced by the leader on every put and delete, kinds included.
  - **The log and the store.** Every write goes through a single-member Raft log that replicates row-level results, so that adding control-plane members later changes nothing above the log. Every check happens before an entry is proposed, so a committed entry always applies. Each kind revision is a physical table named by an id, with SQL generated by the query layer and no SQLite views, and the number of schema objects in the file has a budget checked at admission.
  - **Kind changes.** Migrations as declarative steps stored on the kind revision, checked and run by the leader before proposing. A large migration is written in chunks and made current by one switch, with admission holding writes to that kind for the switch.
  - **Admission and requests.** Admission is checked in commit order, controller decisions included, one proposal at a time. An approval binds to the canonical diff, which names references by identity, and to its inputs. Every apply carries a request ID, ordered per actor; a rejection is not stored.
  - **Evidence.** Outcomes, diagnosis transitions and instances are decisions, and a changeset's outcome is opened in the changeset's own log entry. A restart is a new placement generation. Evidence counts only from the node the instance is placed on, in that node's current session, at its current placement generation, and the order of each node's sessions is kept durably. Only fresh reports decide, and diagnoses are damped. The node agent protocol carries the session and a sequence number on every report, defined once in a typed schema that both ends are built from.
  - **Queries and subscriptions.** Tenant queries are a restricted subset of SELECT, compiled by the server into relations that apply one visibility rule, run in worker processes outside the control-plane process under operating-system limits, read data as of a stated time and never the writer's file, and are admitted per tenant and charged to the tenant the actor authenticated as. Subscriptions are on one kind with filters, with change capture: a durable feed for declared objects and decisions, and a current-state view with reset for observations.
  - **Authoring.** The command-line tool evaluates a local TypeScript source, so diagnoses can point at source lines.
  - **Hooks.** The authorization hook, with a single admin role behind it, metering hooks for tenants, and a simple fair write queue.
  - **The runtime.** Instances run in the Sandbox class (gVisor) on a self-managed node, because there is no unsandboxed class and the Sandbox class needs no KVM, so it runs anywhere, including a Linux VM on a Mac. The isolation class field exists with one working value, Sandbox. The default readiness check probes every declared port at the instance's address. Calls between instances pass the L4 rules built from declared calls; whether those rules are eBPF or nftables in the first build is open ([ADR 0023](adr/0023-networking.md#open)).
- **Out:** multiple control-plane members, pipelined admission, joined subscriptions, tenant WASM modules (controllers are Go inside the binary), the mesh, the gateway, the L7 proxy, the L4 wake path and scale to zero, replication of volumes (volumes are local only), autoscaling, secrets, policy, the full model of roles, real control-plane budgets, delivery from Git, the managed image and microVMs. The MicroVM class comes next.

Everything else in this document is layered on afterward. The ADRs are the starting point. Those that would reshape the store if they changed later are worked through on paper before the first build starts, so that the core is not shaped by its first demonstration alone, and building tests all of them. Each entry under [Open questions](#open-questions) is settled by an ADR, after measurement or prototype where it needs one, and SQLite's probation by benchmark B1 on machines with their own drives. The sandbox and microVM layers are adopted from existing projects, not built.

The end-to-end demonstration after the first build is serverless Postgres with branches: a Postgres whose compute scales to zero and wakes on a connection, on a Portable volume with one copy, with a copy-on-write branch for each pull request. It exercises scale to zero, fork, Portable volumes and the L4 wake path together. It runs on the Sandbox class: Postgres in gVisor on a host-mounted thin volume checkpoints, restores and forks consistently, provided each memory image is restored with the volume snapshot taken with it, at about half of runc's read-only throughput and about 60% of its read-write throughput on the test node. A branch gets a new Postgres timeline before it archives WAL ([research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md)). Neon, which does this as a service, is the reference ([research/neon.md](research/neon.md)).

Starting as a read-only tool beside existing Kubernetes clusters is rejected. It tests demand, which this project does not depend on, and it forces Kubernetes' object model into the store, which is the thing being rethought.

## Implementation

- **Language.** The control plane is written in Go. The container, node and network ecosystem it reuses is Go, the control plane is I/O-bound, and build and iteration times are short.
- **Isolation.** The sandbox (gVisor's `runsc`) and the hypervisor are separate adopted binaries, whatever language they are written in.
- **Store.** SQLite with `etcd-io/raft`, a single-member cluster in the first build, behind a narrow store interface. A table per kind revision, named by an id, with the SQL generated by the query layer. Checkpoints never run inside the apply loop's commit, and the Raft loop sends entries to followers before it syncs its own log, as etcd does. Which SQLite driver, pure Go or the C library, is open ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)).
- **Network.** WireGuard in the kernel and eBPF on the node. The L7 proxy is the node agent's own binary.
- **Volumes.** dm-thin and DRBD 9, adopted. The control logic is this project's.
- **Authoring.** TypeScript, with the types stripped by esbuild and the result run by goja, both Go libraries.

## Risks

- **Ecosystem gravity.** Kubernetes won on its extensible API and ecosystem, not its internals. Software built as Kubernetes controllers does not run here. It has to be re-expressed, or kept on a Kubernetes cluster alongside.
- **No buyer.** No budget line exists for the problem the state model solves. The project does not depend on one. A product would.
- **Scope.** Changing every foundation at once is too much to build in one step. The build path exists to avoid attempting that.
- **Distribution drift.** Node management, the WireGuard mesh, IPv6, autoscaling, the gateway and delivery from Git can all be assembled today from Talos, Cilium, Karpenter, KEDA, Envoy and Argo CD on Kubernetes. Those features alone do not justify a new system. The parts no distribution can deliver are the state model, plan and apply, causality, and migratable workloads, and the design has to stay centered on them.
- **IPv6-only compatibility.** Per-instance IPv4 egress and per-dependency IPv4 aliases cover IPv4-only clients. Software that listens only on IPv4 cannot be reached at its instance's address until it listens on IPv6 or the node translates for it, and software that carries addresses inside its own protocol may still break.
- **Store latency on real hardware.** On one test machine with a shared disk, SQLite under Raft met the throughput target and missed the latency limit until SQLite's files moved off the Raft log's disk. If it misses on three machines with their own NVMe drives, the store moves to its named fallback, in-memory replicated state fed by the same log, and SQLite keeps history and queries ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)).
- **Parts outside mainline or with one upstream.** DRBD 9 is a kernel module outside mainline Linux, and the Sandbox class depends on gVisor alone. Both have to be tracked against every kernel and release the project ships, and a gVisor upgrade on a node turns its sleeping instances into cold starts, because a memory image restores only under the build that wrote it.

## Open questions

Three groups remain. A choice the measurements leave open is recorded in the `## Open` section of its ADR, with what the evidence forces and what each option costs. An answer recommended by research is written up in its research note and is not decided until an ADR records it. A question still open says what would settle it. The entries marked *first build* need an answer before the first build; the rest can wait.

### Choices the measurements leave open

- **The bootstrap and the kind that describes kinds** (*first build*). What the first log entry writes, and how the kind that describes kinds changes from one release to the next. Option A: a first entry, checked by code, writes only the kind that describes kinds, the tenant kind and the root tenant, and every other core kind is admitted as the seed changeset. Cost: a second write path that runs once per cluster and needs tests of its own; in return, a bug in the seed is a rejected plan. Option B: the bootstrap writes the whole seed. Cost: a bug in the seed is a corrupt store. Separately, if the kind that describes kinds only ever gains constructs, each usable once its release is finalized, today's code reads every past kind revision, at the cost of never removing a construct ([ADR 0001, Open](adr/0001-kinds-are-objects.md#open); [research/store-evolution.md](research/store-evolution.md)).
- **Outcomes for shape-only rewrites.** Whether a migration's rewrite of an object, which changes nothing that runs, gets an outcome. Recording one, converged at commit, puts the migration on each tenant's list of changes, but it can show a failing workload as converged for its migrated revision. Recording none leaves history and a warning on the tenant's next changeset as the only trace ([ADR 0002, Open](adr/0002-one-revision-per-kind.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
- **Tenants and a kind migration that rewrites their objects.** Whether other tenants must approve a kind change that rewrites their objects, or are only told. Told only: the plan groups the rewrites by tenant, and each other tenant finds them in its history and as a warning on its next write. Cost: a tenant has no say before its objects change. Approval first. Cost: any one tenant can hold up a kind change for every tenant that sees the kind ([ADR 0004, Open](adr/0004-one-writer-per-object.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
- **Reusing a retiring object's name.** Whether a name can be reused while the object that held it is still retiring. Kept until the retirement completes: names stay unique among live and retiring objects. Cost: a recreate under the same name waits for the whole retirement, which can be long while a node is away. Reused at once, with names unique among live objects only: identities keep the two objects apart. Cost: anything that resolves a name must skip the retiring one. Both hold in the admission model ([ADR 0008, Open](adr/0008-identity-references-and-deletion.md#open); [research/spike-admission-model.md](research/spike-admission-model.md)).
- **Start order of callers and callees.** Whether a workload waits for the workloads it calls to be ready before it starts. Start at once: the plan warns, the caller's diagnosis names the callee's if the caller is not ready in time, and the caller becomes ready by itself once the callee recovers. Cost: a caller that cannot cope without its callee crash-loops meanwhile, and in a cycle where neither is ready each names the other and the real fault is hidden. Wait: nothing starts against a dependency that is down. Cost: the wait hides why the dependency is down unless the wait is itself reported, and a cycle of calls never starts ([ADR 0008, Open](adr/0008-identity-references-and-deletion.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
- **Where tenant queries read** (*first build*). Tenant queries never read the writer's file: on one node a single long reader grew the write-ahead log to 16.7 GB and stalled apply for 66 s, and a cap on readers with a gate still left 3.24 GB. Option A: a follower. Cost: a long reader holds back that follower's checkpoints in the same way, and a one-member installation has no follower. Option B: a snapshot reader on the same file, moved to each new snapshot. Cost: untested, and each running query still holds back checkpoints. Option C: a second database on each member, applied from the same log. Cost: twice the apply loop's disk writes, which are the expensive part ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open); [research/spike-store.md](research/spike-store.md); [research/spike-query-security.md](research/spike-query-security.md)).
- **Which SQLite driver** (*first build*). The pure-Go driver keeps one static binary that cross-compiles. Cost: memory accounting turned on, a timer of its own for a query's later steps and raw page access refused, and it frees reader caches about ten times more slowly than the C library at the same commit latency. The C library through cgo. Cost: a C toolchain in every build. SQLite compiled to WASM has safer defaults, with memory accounting on and no raw page access. Cost: running out of memory becomes a Go panic, and it was not tested under load ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open); [research/spike-store.md](research/spike-store.md)).
- **Clustering tables by tenant** (*first build*). Whether tables that tenants query lead their primary key with the tenant. Clustered: other tenants' rows slow a tenant's queries by 5 to 8% instead of 28 to 68%. Cost: about a third of the write rate on those tables, moving an object between tenants about six times slower, and scans across tenants 1.2 times slower. Not clustered. Cost: that timing channel between tenants stays open. The choice rests on whether timing channels between tenants are in the threat model ([ADR 0012, Open](adr/0012-sql-over-a-logical-schema.md#open); [research/spike-store.md](research/spike-store.md); [research/spike-query-security.md](research/spike-query-security.md)).
- **Above about 1,000 tenant-defined kinds.** Every schema change makes every other connection reparse the whole schema: 72 ms at 1,000 kinds and 0.8 s at 5,000. Option A: more database files, one per group of tenants. Cost: a changeset that spans files is no longer one transaction. Option B: one generic table for tenant kinds, as JSONB with a shared index table, whose schema never changes and whose inserts stay at 7 to 16 ms per 1,000 at 5,000 kinds. Cost: scans 2.6 times slower, and the query layer rewrites filters into joins with the index table. The number of kinds per store and the rate of kind changes decide it, measured with a reader pool of production size ([ADR 0012, Open](adr/0012-sql-over-a-logical-schema.md#open); [research/spike-store.md](research/spike-store.md)).
- **How far back an offer reaches.** An offer always checks that each revision it returns belongs to the offering tenant. Limited to the time the offer stood. Cost: the recipient cannot see how the object got where it is. The object's whole history under the offering tenant. Cost: it shares the offerer's past without a separate grant ([ADR 0012, Open](adr/0012-sql-over-a-logical-schema.md#open); [research/spike-query-security.md](research/spike-query-security.md)).
- **Which hypervisor runs the MicroVM class.** Only Cloud Hypervisor migrates live or changes vCPUs; Firecracker restores faster, and its default drive mode ignores the guest's flushes, so its drives need `Writeback`. Option A: Cloud Hypervisor. Cost: restores of 0.19 to 0.35 s against Firecracker's 0.11 s; a failed migration resumes the source and reports success, which the platform must catch from the hypervisor's events; and its disk handover on DRBD volumes needs a window with two primaries or a patch (below). Option B: Firecracker. Cost: no live moves of microVMs, so drains, spot reclaims and packing pause every instance they move for a snapshot, copy and restore; no vCPU resize; and a fork must present its clone at the original disk path until a Firecracker release ships `drive_overrides`. Option C: both, chosen per workload. Cost: two hypervisors to build, test and track, and snapshots that cannot cross between them. ([ADR 0013, Open](adr/0013-isolation-classes.md#open); [research/spike-microvm.md](research/spike-microvm.md); [research/evidence-audit.md](research/evidence-audit.md), item 5).
- **Whether MicroVM is the default on cloud VMs.** As written, MicroVM is the default wherever the node provides it. On a cloud VM it runs nested: on one AMD machine that cost about a third of Postgres's commit-bound throughput (rough) and 15 to 20% of random memory access, while gVisor on the same node lost 39 to 54% of read-only and 35 to 40% of read-write throughput. Option A: the default wherever available. Cost: the nested costs above, measured on one machine only; Intel and other outer hypervisors are untested. Option B: the default only on bare metal, with Sandbox on cloud VMs unless a tenant's policy requires MicroVM. Cost: no live moves on cloud VMs by default, and gVisor's costs there ([ADR 0013, Open](adr/0013-isolation-classes.md#open); [research/spike-microvm.md](research/spike-microvm.md)).
- **Scale to zero on the Sandbox class.** Whether it is on by default. On one node a Sandbox wake took 83 to 128 ms from the page cache and about 0.4 s from disk. On by default, as on the MicroVM class. Cost: an instance's open connections reset each time it sleeps, and after a gVisor upgrade its next wake is a cold start. Off by default, as written. Cost: idle Sandbox instances keep their memory ([ADR 0013, Open](adr/0013-isolation-classes.md#open); [research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md)).
- **Whether a declared memory size includes the sandbox's own memory** (*first build*). About 16 MiB of a 64 MiB limit went to gVisor itself, and an instance at the smallest size allowed, 16 MiB, was killed for memory in one of two runs. Included, as built. Cost: a small instance gets less than it declared, and the plan has to warn near the floor. Added on top by the node. Cost: the scheduler's sum includes a per-instance overhead that depends on the class and the gVisor build, measured once, on one VM ([ADR 0013, Open](adr/0013-isolation-classes.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
- **Sleeping instances across a gVisor upgrade.** A memory image restores only under the gVisor build that wrote it. Option A: they cold-start. Cost: they lose their memory, and the first wake after each upgrade takes as long as a start. Option B: the node keeps the previous build until no memory image needs it, as research recommends (below). Cost: two builds per node to track and patch, and a security fix reaches a sleeping instance only when it next starts cold. Option C: the node wakes and checkpoints each sleeping instance under the new build before removing the old one. Cost: every upgrade wakes every sleeping instance on the node ([ADR 0013, Open](adr/0013-isolation-classes.md#open); [research/agent-platforms.md](research/agent-platforms.md)).
- **A second agent that claims a node's name** (*first build*). A second agent that registered with a node's name took over the node's identity; until the first agent heard of it, up to 20 s later, both ran the same instances, and the replaced agent then exited without stopping them. Option A: refuse a second registration while the node's current session is live. Cost: a reinstalled machine with the same name waits until the old session expires or someone removes it. Option B: the newcomer takes over, and the replaced agent stops its instances as soon as it learns. Cost: two copies run until then, and fencing covers only their Portable volumes. Option C: a node is its admitted key, not its name, so an agent without that key cannot claim it. Cost: a reinstalled machine has to be admitted again ([ADR 0014, Open](adr/0014-node-modes-trust-tiers-and-lifecycles.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
- **Telling a caller that is still ready.** Whether a caller that is still ready is told when a workload it calls stops being ready. Only when the caller itself is not ready. Cost: a caller that keeps accepting connections while its callee is down shows nothing. Always, as a warning on the caller. Cost: a caller that does not need that callee, or has a fallback, is flagged for a failure it does not have ([ADR 0017, Open](adr/0017-diagnoses-are-declared.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
- **When signatures move to ML-DSA-87.** Go 1.27 issues and verifies ML-DSA-87 certificates and TLS 1.3 signatures; the public web issues none, and WireGuard, TPMs, passkeys and external OIDC tokens stay classical whatever the cluster chooses. Option A: the cluster's authority and artifact signing both use ML-DSA-87 from the first build. Cost: larger certificates and handshakes on every internal connection, not measured, and every verifier outside Go must support ML-DSA. Option B: artifact signing first, certificates at a date set later. Cost: two signature algorithms in use, and a second change later. Option C: both stay on P-384 until a revised timeline or a disclosure forces a move. Cost: every deployed machine trusts a P-384 signing key that later has to be replaced on every node ([ADR 0018, Open](adr/0018-p384-and-ml-kem-1024-crypto-baseline.md#open); [research/evidence-audit.md](research/evidence-audit.md)).
- **Handing a DRBD volume to Cloud Hypervisor's destination in a live move.** The destination opens the disk about 0.1 s before the source closes it, and after a failed move the source resumes and writes on. Option A: a short window with two primaries, guarded by the control plane's vote as well as quorum. Cost: two primaries are allowed for every move, and safety then rests entirely on the control plane granting one side; with a cut inside the window it was safe in 20 of 20 runs, but every run ended with both copies still primary, so the window's clean end was never exercised, and the model check of the fencing rules has no counterpart for two primaries. Option B: a Cloud Hypervisor change that closes the source's disks where it now only releases their locks. Cost: a patch to carry or send upstream, not built or tested. Option C: no live moves for volumes on DRBD; a move is snapshot, hand over and restore. Cost: the pause grows from about 20 ms to the time it takes to copy the guest's memory, and whether open connections survive that was not tested ([ADR 0019, Open](adr/0019-portable-volumes-fencing-and-replication.md#open); [research/spike-drbd-fencing.md](research/spike-drbd-fencing.md); [research/spike-microvm.md](research/spike-microvm.md)).
- **Running degraded with a witness, without the control plane.** DRBD lets the holder and the witness mark an unreachable replica outdated and go on, with no proposal from the control plane. Every such partition stayed safe, and the stale replica was refused across every restart order tried. Option A: accept DRBD's rule, in which only the active holder may take the volume degraded and the witness only votes. Cost: the control plane learns of a degraded period after it has begun, and the model check covered this rule only at three epochs and never together with accepting data loss. Option B: add the control plane's vote to volumes with a witness too. Cost: with the control plane as the only proposer, the witness makes no partition writable that is not writable without it, and a split with the holder and the control plane on one side and the replica and the witness on the other stops writing. Option C: no witnesses. Cost: what the plan already states for a volume without one ([ADR 0019, Open](adr/0019-portable-volumes-fencing-and-replication.md#open); [research/spike-drbd-fencing.md](research/spike-drbd-fencing.md); [research/spike-fencing-model.md](research/spike-fencing-model.md)).
- **A holder with no peer at all.** With a witness, a holder that had already marked its replica outdated kept writing after it lost the witness too. Option A: DRBD's default. Cost: the volume's only copy keeps changing while no other voter can reach it. Option B: `quorum-minimum-redundancy 2`, which stops writes in that case but not a degraded run that still has its witness. Cost: a degraded volume stops writing whenever its witness restarts or is cut off, until the witness or the replica returns ([ADR 0019, Open](adr/0019-portable-volumes-fencing-and-replication.md#open); [research/spike-drbd-fencing.md](research/spike-drbd-fencing.md)).
- **How an expansion reaches the layout before finalize.** Limited forms: an expansion is only a form every older binary applies and keeps without understanding it, such as a new table or a new optional column, applied by its own entry before finalize; rollback keeps working, and a large backfill runs in chunks before finalize. Cost: renames, type changes and new constraints cannot be expansions, older binaries must keep what they do not understand, and finalize recomputes derived fields on rows the older release wrote after the expansion. In the finalize entry: finalize applies the expansion itself, so no older binary meets it. Cost: nothing uses the new layout before finalize, and a backfill too large for one entry cannot be split after finalize without a second switch. Both hold in the upgrade model. The measurements favour limited forms: on one test node a migration of 150,000 objects as one log entry stalled decisions for almost 7 seconds, while the same migration in chunks behind one switch took about 8 seconds with decisions still flowing, so a large backfill does not fit in the finalize entry without a long stall ([ADR 0020, Open](adr/0020-upgrades-expand-finalize-contract.md#open); [research/spike-upgrade-model.md](research/spike-upgrade-model.md); [research/spike-store.md](research/spike-store.md)).
- **A process per tenant query, or a pool of workers per tenant** (*first build*). A process per query gives each query a fresh address space. Cost: about 4 ms per query on Linux, and a kill that lands up to 92 ms past the deadline. A pool costs about 0.1 ms per query. Cost: idle workers must be retired and their snapshots released, and a dying worker and its replacement briefly share one memory limit ([ADR 0022, Open](adr/0022-control-plane-quota-and-authorization.md#open); [research/spike-query-security.md](research/spike-query-security.md)).
- **How grants are resolved for a query** (*first build*). From the live store at the start of each query. Cost: a read against the writer's state for every query. From the same data the query reads. Cost: a revoked grant keeps working for as long as that data lags the store, about a second ([ADR 0022, Open](adr/0022-control-plane-quota-and-authorization.md#open); [research/spike-query-security.md](research/spike-query-security.md)).
- **Tenant code in the control plane.** Whether a tenant's CEL expressions and WASM controllers and derivations run inside the control plane's process. Tenant SQL already runs outside it, because the query engine could not bound itself. Inside the process. Cost: a tenant's code shares the control plane's memory, its crashes and, under Spectre, its secrets, held back only by the runtime's own limits. Outside, in a module host per tenant. Cost: a second process type to supervise, a process hop per call, and cgo for a runtime with deterministic fuel. Research recommends a split between the two (below) ([ADR 0022, Open](adr/0022-control-plane-quota-and-authorization.md#open); [research/tenant-code-and-secrets.md](research/tenant-code-and-secrets.md)).
- **How an IPv4 alias is translated.** nftables cannot translate between address families. Option A: a relay in the node agent, which keeps the caller's own IPv6 address and added 0.16 ms per round trip on one machine. Cost: every byte of an aliased connection passes through a process on the caller's node. Option B: Jool SIIT in the kernel, with the relay where the module cannot load. Cost: an out-of-tree module to track against every kernel, as DRBD is, and a second IPv6 address per aliasing instance, which the target's node must accept as the caller. Option C: NAT46 in eBPF. Cost: not built or tested ([ADR 0023, Open](adr/0023-networking.md#open); [research/spike-network.md](research/spike-network.md)).
- **IPv4-only listeners.** An instance whose declared port accepts only IPv4 is not ready. Option A: a diagnosis naming the fix. Cost: software that cannot be told to listen on IPv6 does not run. Option B: a port declared `ipv4`, which the node translates from the instance's IPv6 address. Cost: an L4 translation path and a pool of source addresses per node, untested, and the application sees its callers as pool addresses. Option C: an IPv4 address per instance that peers may use. Cost: dual-stack between workloads ([ADR 0023, Open](adr/0023-networking.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md); [research/node-edge-open-questions.md](research/node-edge-open-questions.md)).
- **Which hold wakes a sleeping workload.** Not eBPF, which can only pass or drop a packet: a drop adds the client's retransmit, at least a second, to every wake. On one node, both holds below answered a Postgres instance's first connection in 60 to 130 ms with its artifact in the page cache and 0.4 to 0.5 s from disk, within 5 ms of each other, and a second run of the Sandbox wake took 83 to 128 ms from the page cache ([ADR 0013](adr/0013-isolation-classes.md)). Option A: an NFQUEUE hold in the node agent. Cost: a queue in front of every sleeping workload, and SYNs are dropped while no agent reads it. Option B: the tenant's proxy accepts the connection and relays it. Cost: every byte of a woken L4 connection passes through the proxy for its life, and the proxy runs wherever such connections are held. Option C: the proxy for ports that already go through it, NFQUEUE for the rest. Cost: two wake paths to build and test ([ADR 0023, Open](adr/0023-networking.md#open); [research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md); [research/evidence-audit.md](research/evidence-audit.md)).
- **The L4 rules in the first build: eBPF or nftables** (*first build*). Every L4 rule has been shown to work in nftables, and only the sending node's source check also in eBPF. eBPF from the first build. Cost: the allow lists, the load balancer and the IPv4 translation are programs this project writes and maintains, none of them built yet. nftables first, eBPF later. Cost: the alias needs the relay or Jool, connection state lives in conntrack, and "L4 in eBPF" holds only later ([ADR 0023, Open](adr/0023-networking.md#open); [research/spike-network.md](research/spike-network.md)).
- **When, or whether, kernel IPsec keyed by the node agent replaces WireGuard.** WireGuard can never meet the crypto baseline. On one CPU type behind a userspace switch, kernel ESP cost less CPU per byte than WireGuard, not more; NIC offload, bare-metal throughput on a current kernel and NAT traversal are untested. Option A: stay on WireGuard until a test on two bare-metal machines on Linux 6.19 or later, with and without NIC offload, and a test through common home and cloud NATs settle it. Cost: the mesh stays outside the baseline, and its encryption CPU outside every cgroup. Option B: build the IPsec path now, keeping WireGuard where ESP cannot cross a NAT. Cost: two transports to build and test. Option C: keep WireGuard with the hybrid preshared key for good. Cost: never CNSA-compliant, no NIC offload on fast links, and encryption CPU the scheduler can only estimate ([ADR 0024, Open](adr/0024-mesh-transport.md#open); [research/spike-network.md](research/spike-network.md); [research/evidence-audit.md](research/evidence-audit.md)).
- **Turning the post-quantum exchange off on Self-managed and Personal device nodes.** It runs there by default. Always on. Cost: about 2.3 kB of published keys per node, a few milliseconds of CPU per rotation, and one more listener on the node. An operator may turn it off per node. Cost: recorded traffic to and from that node is protected by Curve25519 alone, and the plan has to say which tenants' traffic crosses it ([ADR 0024, Open](adr/0024-mesh-transport.md#open); [research/spike-network.md](research/spike-network.md)).
- **Quota and decisions.** Whether quota is charged when declared objects are admitted (the declared count plus the surge its rollout allows), so that decisions only allocate within it. Charged at admission: no decision can refuse an approved plan. Cost: surge headroom stays reserved while no rollout runs, and a machine-rate writer of declared objects, such as an autoscaler that raises a declared count, can still refuse one. Left as it is. Cost: any controller that grows into free headroom wins every race against a plan waiting for a person ([ADR 0027, Open](adr/0027-admission-and-idempotent-requests.md#open); [research/spike-admission-model.md](research/spike-admission-model.md)).
- **What makes an outcome fail** (*first build*). The first diagnosis for its revision: a failure shows as soon as it is seen. Cost: a rollout that fails once and then recovers stays failed while its workload runs. A progress deadline, as in Nomad, where it is 10 minutes by default and resets when an instance becomes healthy: a brief failure that recovers converges. Cost: a real failure is reported only when the deadline passes ([ADR 0028, Open](adr/0028-evidence-outcomes-and-watches.md#open); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md); [research/state-model-prior-art.md](research/state-model-prior-art.md)).

### Recommended by research, not decided

Each entry is a research note's answer. Every one is recommended, not decided: none is part of the design until an ADR records it.

**The store and the model**

- **Kind bootstrap** (*first build*). Recommended, not decided. A genesis entry, checked by code, writes the kind that describes kinds, the tenant kind and the root tenant, and the rest of the seed is admitted as a changeset. The kind that describes kinds starts from the constructs of ADR 0011, only gains constructs, and a new construct is usable once its release is finalized. Cost: a second write path that runs once per cluster, and constructs that can never be removed ([research/store-evolution.md](research/store-evolution.md), section 1).
- **Stable field identity.** Recommended, not decided. Every field has an identity separate from its name, never reused, and each migration records how old fields map to new ones, as the FoundationDB Record Layer keeps field numbers. Cost: an identity per field to keep, and a mapping in every migration ([research/store-evolution.md](research/store-evolution.md), section 1; [research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Derivation limits** (*first build*). Recommended, not decided. A derivation declares the kinds it reads and writes, reads declared objects only, and derivations form an acyclic graph checked when one changes. A child's identity comes from its parent, the derivation and a key, a collision rejects the plan, and the number and size of derived objects are counted in the plan and charged to the changeset's tenant. Cost: a derivation cannot read decisions or observations, and every tenant needs an expansion budget ([research/store-evolution.md](research/store-evolution.md), section 2).
- **History retention.** Recommended, not decided. Each kind declares a retention class; recent history stays in the store within a window set by size and time, repeated decisions are kept as series and rolled up, closed partitions are archived per tenant to the bucket and dropped, snapshots carry only the recent window, the file uses incremental auto-vacuum, and a full disk archives early or records a gap. The benchmarks share one assumption: 300 decisions a second at 1.5 kB, with 24 hours in the store as the upper case and 6 hours as the target. Cost: an archive writer, and a second tier for historical queries ([research/store-evolution.md](research/store-evolution.md), section 3).
- **Redaction.** Recommended, not decided. Personal data lives in an object for each person, referred to by identity, and fields marked erasable are encrypted with a key per person from their first write, so destroying the key reaches the Raft log, snapshots and backups. Other redaction rewrites each copy and reports an outcome per copy, every restore re-applies later redactions, and, as in Datomic, redaction is not used for corrections and its own record cannot be redacted. Which kinds are erasable, and how often redactions are batched, stay open. Cost: encryption on the write path for erasable fields, and a key per person to manage ([research/store-evolution.md](research/store-evolution.md), section 4; [research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Restore.** Recommended, not decided. Each restore starts a recovery generation that is part of every revision, cursor, placement, session and credential, so nothing issued before the restore sorts after it. After a restore the control plane reconciles before it acts, nodes report and remove nothing, the cluster version is never lowered, and restores across versions, into a running store or from another cluster are refused. Cost: two-part revisions everywhere, and actuation paused until reachable nodes have reported ([research/store-evolution.md](research/store-evolution.md), section 5).
- **Element changes for lists and maps** (*first build*). Recommended, not decided. List and map fields replicate as changes to their elements, not their whole value, and the index of references is updated per changed element. OVSDB's whole-value entries made a test database about a hundred times larger. Cost: a more complex log entry format ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **As-of queries across kind changes.** Recommended, not decided. Old kind revisions stay readable for as long as history uses them, historical answers flag rows that break rules added to the kind since, and each surface has one stated default for a query that spans a migration. Cost: old kind revisions kept indefinitely, and those checks on historical reads ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Admission re-checks with the plan's own code.** Recommended, not decided. Apply re-checks with the same functions the plan ran, a gang is admitted all at once with a partial commit recorded as an outcome, and a decision rejected again and again gets a declared diagnosis naming the node and the check, and a breaker that stops the loop. Failed re-plans are counted from the first build. Cost: one implementation of every check, shared by plan and apply ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Watches.** Recommended, not decided. A durable feed states how long its cursors last, resumes only when that is cheaper than a new snapshot, resets explicitly with a metric, and paces the resets every observation watch gets after a leader change. A blocking query, as in Nomad, is the simplest form of watch. Cost: a reset is more frequent than a resume would be ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Subscriptions at node scale.** Recommended, not decided. A node agent's subscription is keyed by an indexed identity and changes its filter step by step, the plan for a migration lists the subscriptions it affects, and benchmark B4 measures filter changes and mass resubscription. Joined subscriptions are tested against a full recompute. Cost: an index per subscribed identity, and a larger benchmark ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Outcomes at scale.** Recommended, not decided. One decision per target, aggregated at the leader from observations outside the log; nodes that are away are named, not waited for; and each outcome records the commit time, the time derivations finished, and the first and last time evidence arrived. Cost: aggregation work on the leader ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **What a decision records.** Recommended, not decided. Each decision records the version of the controller that made it, each controller states whether a batch of its decisions commits as one unit, and damping is stated as a bound on decisions per object per minute. Cost: a field on every decision, and a bound each controller must keep ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Memberships.** Recommended, not decided. Decide whether a membership in a group stops its member being deleted, or whether the plan proposes removing it from each group in the same changeset; never remove it silently, as OVSDB's weak references do. Cost: either deletions that need extra edits, or plans that edit groups ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **The in-memory fallback keeps decision history outside memory.** Recommended, not decided. If the store moves to its fallback, decision history stays in SQLite, so explain keeps its answers. Nomad keeps an hour of evaluations because memory is its limit. Cost: two storage paths for decisions ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Secrets in approval records.** Recommended, not decided. An approval's record of the evaluated input hides secret fields by type, or keeps a digest, as plans and history already do. Cost: an approval record cannot be compared byte for byte with its input ([research/state-model-prior-art.md](research/state-model-prior-art.md)).
- **Sources.** Recommended, not decided. A source's inventory is the set of objects it writes, and only a complete evaluation may retire any of them; an evaluation ends in one of five stated end states, a large retirement waits for a person, and an approval survives a new commit only if the canonical diff is unchanged. Releasing or renaming objects between sources is an explicit step. Cost: a failed or partial evaluation retires nothing, so deletions wait for a clean one ([research/store-evolution.md](research/store-evolution.md), section 6a).
- **Import.** Recommended, not decided. A selector becomes a reference only when it matches exactly one workload, NetworkPolicies are evaluated with Kubernetes' own rules before they are translated, the plan shows every change in who can reach what, volumes arrive empty unless adopted or copied, and one pass lists everything dropped. Cost: some imports stop for a person to resolve ([research/store-evolution.md](research/store-evolution.md), section 6b).

**Access**

- **Roles.** Recommended, not decided. A role is a set of (kind category, operation) pairs, granted on a tenant and inherited: the operations are read, use, propose, approve, apply and grant, every kind declares one category, and there are no wildcards over kinds, no per-object grants and no denials outside policy. An actor grants only what it holds, and grants are rows in the store, checked in commit order. Cost: every kind must name a category, and a few built-in roles must be defined and kept ([research/access-and-delegation.md](research/access-and-delegation.md), section 1; [ADR 0022, Open](adr/0022-control-plane-quota-and-authorization.md#open)).
- **Delegation.** Recommended, not decided. A delegation is an object a person creates with a passkey approval, naming the agent, a subtree, a ceiling, an expiry, and propose or apply, never approve or grant. The agent's rights are the ceiling intersected with the person's current grants, tokens carry the person as subject and the agent as the actor acting for them, and approval rules count people. Cost: a new kind and a second identity on every request ([research/access-and-delegation.md](research/access-and-delegation.md), section 2; [ADR 0022, Open](adr/0022-control-plane-quota-and-authorization.md#open)).
- **Revocation.** Recommended, not decided. Workload credentials keep their 12 hours, but each names its instance, node and placement revision and is bound to a key the node holds, and the cluster's own verifiers check the placement, so revocation is a placement change. The plan states the delay per kind of verifier. Cost: verifiers that read placements, and credentials that outside verifiers can only check by signature ([research/access-and-delegation.md](research/access-and-delegation.md), section 3).
- **Raw ports and sign-in.** Recommended, not decided. The command-line tool's `connect <route>` signs a person in and tunnels TCP over extended CONNECT and UDP over CONNECT-UDP to the gateway, and direct connections to a `members` raw route are refused. Cost: a client tool is needed for every raw route that is not public ([research/access-and-delegation.md](research/access-and-delegation.md), section 4).
- **Passkey bootstrap and recovery.** Recommended, not decided. A one-hour single-use link to register a passkey, printed when the cluster is created, two authenticators for roles on the root tenant, replacement links issued by an admin as changesets, a recorded local break-glass command, and a sign-in name chosen once from a closed set and kept from routes. Cost: a person who loses every authenticator needs another admin or the break-glass command ([research/access-and-delegation.md](research/access-and-delegation.md), section 5).

**Tenant code and secrets**

- **Tenant code in the control plane.** Recommended, not decided. CEL stays in the control plane's process with four limits: an estimate when it is registered, cost and memory limits per call, a budget per plan, and caps on input size. Tenant WASM, derivations and controllers alike, runs in a module host process per tenant, with deterministic fuel and a cgroup, and a limit hit is a declared diagnosis on that tenant's own change. Cost: a second process type, cgo in the module host, and a process hop per call ([research/tenant-code-and-secrets.md](research/tenant-code-and-secrets.md), section 1).
- **Evaluation budgets** (*first build*). Recommended, not decided. One budget per evaluation of a source, with a limit for each stage (fetch, bundle, evaluate, output, validate), enforced on Linux by a cgroup per evaluation under one parent cgroup. Evaluations are admitted by memory in a fair queue per tenant, a newer commit replaces a queued one, and an evaluation over a limit reports a diagnosis naming the stage. Cost: enforcement on Linux only, a delegated cgroup subtree, and weaker limits on a laptop ([research/tenant-code-and-secrets.md](research/tenant-code-and-secrets.md), section 2).
- **Staging with external secret providers.** Recommended, not decided. A new version is staged under the platform's token, verified, and only then committed in a changeset that pins the provider's immutable version identifier; versions no changeset used are cleaned up. A provider's availability is a warning in the plan; a reference's validity is a rejection. Cost: an adapter per provider with different guarantees, and Azure cannot be made clean ([research/tenant-code-and-secrets.md](research/tenant-code-and-secrets.md), section 3a).
- **Secrets in snapshots and forks.** Recommended, not decided. Each memory snapshot records the secrets in it, is encrypted with a key of its own under the tenant's key, is resumed once unless declared clone-safe, and expires at the first of its retention, its one resume, or the retirement of a secret version it holds. A restore or fork is a new placement with a new identity, and the tenant's proxy can inject HTTP header credentials for a declared origin, so they never enter a snapshot. Cost: encryption on the resume path, rotations that turn warm wakes into cold boots, and a proxy that holds the tenant's HTTP credentials on the node ([research/tenant-code-and-secrets.md](research/tenant-code-and-secrets.md), section 3b; [research/agent-platforms.md](research/agent-platforms.md)).

**Nodes and the network**

- **Internal protocol** (*first build*). Recommended, not decided. One long-lived connection per node, always dialled by the agent, carrying four messages: opening a session with the agent's full inventory and a session number the control plane issues, ordered by recovery generation, Raft term and a counter; what the node should run, as a full list of identities and then changes against a per-node counter; reports acknowledged by sequence number; and requests to the node on the same connection. Encoding is JSON with zstd, with a format byte so a binary encoding can replace it. Cost: an open connection per node on the leader, and a reconnect from every node at once after a restart, paced by jitter and "retry after" ([research/node-edge-open-questions.md](research/node-edge-open-questions.md), section 1).
- **Machine providers.** Recommended, not decided. Five operations: offerings, create (keyed by the machine object's identity, used as the cloud's idempotency token and as a tag), observe (by tag, compared both ways), an optional power operation, and an idempotent delete. A reclaim notice arrives from the provider or the node agent, whichever is first. Cost: every provider must tag what it creates and list by tag ([research/node-edge-open-questions.md](research/node-edge-open-questions.md), section 2).
- **Self-managed agent upgrades.** Recommended, not decided. The agent fetches a release signed with project keys, whose metadata carries its version and an expiry, installs it beside the running one, and switches by symlink in a rollout with canaries. The previous version watches the new one and switches back unless it adopts every instance and reconnects within minutes. Instances' supervisors run outside the agent's unit, and a node whose operator manages the agent with a package manager can opt out, but then blocks finalize while it is behind. Cost: a second copy of the agent, offline root keys, and a dependency on systemd ([research/node-edge-open-questions.md](research/node-edge-open-questions.md), section 3).
- **IPv6-only rules.** Recommended, not decided. A port can be declared `ipv4` and translated inbound by the node; the resolver never answers one name with both A and AAAA records; and readiness is checked over IPv6. IPv4 between workloads in general waits for demand. Cost: a translation path and a pool of source addresses per node, and per-workload answers from the resolver ([research/node-edge-open-questions.md](research/node-edge-open-questions.md), section 4).
- **A dependency address for each target.** Recommended, not decided. Each declared dependency gets a stable address from a reserved /64, translated per connection in eBPF at the caller's own interface, which also does load balancing and connection metrics; a connect-time rewrite cannot see inside a sandbox or guest. The first connection to a sleeping target is held outside eBPF. Cost: work per packet, connection state on the caller's node, and moves that carry entries ([research/runtime-open-questions.md](research/runtime-open-questions.md), section 2).
- **Outbound levels.** Recommended, not decided. Declared outbound has three levels: address, name (the default for HTTP and HTTPS), and origin, which is verified by the tenant's proxy. The node filters DNS to declared names and never trusts the instance's own SNI or Host header. Cost: a proxy on almost every node, QUIC blocked at the name level, and a name that does not prove the origin ([research/runtime-open-questions.md](research/runtime-open-questions.md), section 4; [research/agent-platforms.md](research/agent-platforms.md)).
- **The per-tenant proxy's memory.** Recommended, not decided. The proxy may run in the tenant's existing sandbox, and a proxy mode built on Go's `httputil.ReverseProxy` alone is the fallback if embedded Caddy costs too much. Cost: a second proxy implementation if the fallback is taken ([research/evidence-audit.md](research/evidence-audit.md), item 7).

**Workloads and scale to zero**

- **Wake triggers and idle.** Recommended, not decided. Four wake triggers: an inbound connection, a queued message, a schedule and an explicit call. Idle counts outbound data as activity and lets a workload hold itself awake or declare itself idle, the default idle timeout is 5 minutes, and scale to zero is on by default only for MicroVM containers that have a port, a queue or a schedule. Cost: fewer workloads sleep, and the control plane polls queues ([research/runtime-open-questions.md](research/runtime-open-questions.md), section 1; [research/agent-platforms.md](research/agent-platforms.md)).
- **Jobs under uncertainty.** Recommended, not decided. Each job declares what happens when its node is cut off: wait, retry after the lease (the default), or retry now. A scheduled time missed during an outage is skipped, made up once (the default) or made up for each miss; a start that would overlap one still running is skipped by default; and a job whose outcome cannot be accounted for is shown as unknown, never as failed. Cost: under the default, a job whose node is cut off can run twice, so it must be safe to run twice ([research/runtime-open-questions.md](research/runtime-open-questions.md), section 3).
- **Runtime defaults.** Recommended, not decided. A workload states `ready_within_s` (default 10 s); there is no liveness rule; one diagnosis is open per workload, keyed by code and revision; the control plane picks every address; `memory_mib` is both the reservation and the limit; and a restart backs off from 5 s, doubling to 5 minutes. Cost: a workload that needs a different shape of check or limit has to say so ([research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
- **A warm pool.** Recommended, not decided. The node agent keeps sandbox shells (network namespace, cgroup, runtime) ready, so a wake does not create them, and resume is measured with and without them. Cost: memory and setup held for workloads that may not wake ([research/agent-platforms.md](research/agent-platforms.md), section 5).
- **Snapshot levels and files-only forks.** Recommended, not decided. A closed set of snapshot levels (volumes, root filesystem, memory) declared per workload for sleep and for fork, with the plan stating what each loses, and a fork that copies files only unless memory is asked for. Cost: one more closed set to explain ([research/agent-platforms.md](research/agent-platforms.md), section 5).
- **Keeping old sandbox runtimes.** Recommended, not decided. This is option B of the choice on gVisor upgrades above. Node images keep the previous runtime build for restores, and the plan for a node upgrade counts the sleeping instances whose memory it would drop. Cost: two runtime builds on every node ([research/agent-platforms.md](research/agent-platforms.md), section 5).
- **Per-instance identity.** Recommended, not decided. An instance can carry an identity of its own, for platforms that run one instance per session of their own customers, refreshed after a restore from a shared snapshot. Cost: more identities to issue and audit ([research/agent-platforms.md](research/agent-platforms.md), section 5).
- **A budget for held connections.** Recommended, not decided. A wake has a stated budget, 5 seconds, one resume per instance however many requests wait, a cap on waiting requests, and a defined error when capacity does not appear. Cost: a wake that needs longer fails visibly ([research/agent-platforms.md](research/agent-platforms.md), section 5).
- **A rate budget for sleep and wake.** Recommended, not decided. Every sleep and wake is a decision, so the store benchmarks include the wake rate agent platforms target, 1,000 a second, or the design states which part of sleep and wake is observed instead. Cost: each wake and each sleep is at least one decision through the store's one writer ([research/agent-platforms.md](research/agent-platforms.md), section 5).

**Isolation and volumes**

- **Cloud Hypervisor, and MicroVM the default on cloud VMs.** Recommended, not decided. Cloud Hypervisor runs the MicroVM class, because only it moves guests live and hot-adds vCPUs, and MicroVM stays the default on cloud VMs, because the nested cost measured is small enough. The migration and hot-plug results were confirmed independently; the nested costs rest on one machine. Cost: Cloud Hypervisor's slower restores and its failed-move behavior, above, and the nested cost on every cloud VM ([research/spike-microvm.md](research/spike-microvm.md); [ADR 0013, Open](adr/0013-isolation-classes.md#open)).
- **With a witness, follow DRBD.** Recommended, not decided. The holder and the witness may run a volume degraded without the control plane, and only the active holder may take it degraded. Every difference between the model check and the DRBD runs came from the model letting only the control plane advance, and letting only the holder propose holds without a further check on voters. Cost: the control plane learns of a degraded period after it has begun ([research/spike-fencing-model.md](research/spike-fencing-model.md); [ADR 0019, Open](adr/0019-portable-volumes-fencing-and-replication.md#open)).
- **Live moves and vertical resize.** Recommended, not decided. Pre-copy is enough for live moves, and a move that does not converge is cancelled, never forced. Memory grows live on both hypervisors and vCPUs only on Cloud Hypervisor, and shrinking needs a move or a restart. The runs behind the first answer were not rerun independently. Cost: a guest that writes faster than the link cannot move live ([research/spike-microvm.md](research/spike-microvm.md)).

### Still open

- **Store latency on real hardware.** Whether SQLite under Raft meets its latency limit. Settled by benchmark B1 on three machines, each with its own NVMe drive, for 30 minutes at 2,000 decisions a second, with checkpoints kept out of the apply loop: a p99 of at most 50 ms passes, over 200 ms fails. On one virtual machine with three members sharing one disk, p99 was 201 to 474 ms; SQLite's checkpoint inside the apply loop's commit was in almost every stall, and SQLite's writes slowed the Raft log's sync from 4.2 to 10.8 ms. With SQLite's files off that disk and the Raft loop sending before it syncs, p99 was 42 ms. Whether a separate checkpointer alone is enough on one shared disk is not shown, and each 1 KB decision wrote 53 KB of write-ahead log unbatched and 23 KB in batches of 50 ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md); [research/spike-store.md](research/spike-store.md)).
- **Store failover beyond a killed process.** A killed leader was replaced in 1.62 s; the loss of a machine or a disk, and a member catching up from a snapshot, were not measured. Settled by those runs on separate machines ([research/spike-store.md](research/spike-store.md)).
- **Membership changes with many members.** Adding, removing and replacing control-plane members, and a restart that keeps the voter configuration, have been reasoned about but not run. Settled by a membership test with several members under load, with the linearizability checker ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)).
- **Subscribers during a chunked migration** (*first build*). Whether rows from a migration's chunks reach subscribers as each chunk applies or only at the switch. If before, subscribers see a mix that queries never do. Settled by a test that subscribes to the migrating kind ([ADR 0002](adr/0002-one-revision-per-kind.md); [research/spike-store.md](research/spike-store.md)).
- **Admission with whole changesets.** The admission model checked single-operation requests: changesets of several objects, the same-changeset exception for deleting a referenced object, several tenants, delegation and provider operations were not modelled. Settled by extending the model to them ([research/spike-admission-model.md](research/spike-admission-model.md)).
- **The damping bound** (*first build*). Diagnoses of one workload open and end at a bounded rate, and a brief ready does not reset the failures in a row; the bound and the reset rule are not chosen. Settled by choosing them and running the flapping and crash-after-ready scenarios against them ([ADR 0028](adr/0028-evidence-outcomes-and-watches.md)).
- **Where the order of sessions is kept** (*first build*). The order of each node's sessions survives a control-plane restart; whether it lives in the log or in local durable state is not chosen. Settled by choosing it and running the restart scenario ([ADR 0028](adr/0028-evidence-outcomes-and-watches.md)).
- **The order in which a chain of diagnoses ends.** A caller's diagnosis was seen to end before its callee's, on a fake node that reports readiness early. Settled by the same chain on a real node, and by stating the expected order ([ADR 0017](adr/0017-diagnoses-are-declared.md)).
- **Real NAT traversal.** Tunnels, blind relays and ESP-in-UDP through common home and cloud NATs have not been tested. Settled by those tests ([ADR 0023](adr/0023-networking.md); [ADR 0024](adr/0024-mesh-transport.md)).
- **NIC offload and current kernels.** The mesh's throughput and CPU cost on bare metal, on a current kernel, with and without NIC offload, at 1, 4 and 32 streams. Settled by that test on two machines ([ADR 0024](adr/0024-mesh-transport.md); [research/evidence-audit.md](research/evidence-audit.md)).
- **A real small-MTU path.** The agent's path MTU measurement on PPPoE or through a VPN. Settled by running two nodes over such a path ([ADR 0023](adr/0023-networking.md); [research/spike-network.md](research/spike-network.md)).
- **IPv6 egress with a delegated global prefix.** An instance's only IPv6 route is the cluster prefix; whether a cluster with a delegated global prefix routes IPv6 to the internet is not decided. Settled with the outbound rules ([ADR 0023](adr/0023-networking.md)).
- **Which software fails on IPv6-only.** Servers with IPv4-only defaults, clustered data systems, client images and traffic through the translators, from the test list in [research/node-edge-open-questions.md](research/node-edge-open-questions.md), section 4; and whether demand appears for IPv4 between workloads.
- **The per-tenant proxy's memory.** About 35 MiB per tenant per node for embedded Caddy plus about 20 MiB for its sandbox is an estimate from published figures. Settled by measuring it at 50 and 500 tenants on one node ([research/evidence-audit.md](research/evidence-audit.md), item 7).
- **A live move on a DRBD volume, end to end.** Whatever the handover choice above, no guest on a DRBD volume has been moved live between two machines, and the end of a window with two primaries has never been exercised. Settled by such moves, with a partition during the move ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md); [research/spike-drbd-fencing.md](research/spike-drbd-fencing.md); [research/evidence-audit.md](research/evidence-audit.md)).
- **Fencing rules not checked together.** A store restore and a decision to accept data loss were never model-checked with a witness; removing the one-pending-advance rule with a witness went uncaught for 22 minutes; and whether DRBD's generation identifiers give the same guarantee as the model's epochs was not checked. Settled by extending the model check to those cases and comparing it with DRBD's rules ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md); [research/spike-fencing-model.md](research/spike-fencing-model.md)).
- **Volumes on real hardware, and three copies.** Fencing was run on virtual switches, with shortened timeouts and a few runs per case; three copies, a move to a third node, power loss and real NICs were not run. Settled by those runs, including a thousand runs with cuts at random points ([research/spike-drbd-fencing.md](research/spike-drbd-fencing.md)).
- **Managed image hardware.** Which platforms join the supported list after virtual machines, and in what order. The image is a kernel plus the node agent as its only userland, so each platform's boot process, firmware and device handling is this project's work. Settled one platform at a time, by need ([research/node-os.md](research/node-os.md)).
- **Vertical resize.** Memory grows live on both hypervisors and vCPUs only on Cloud Hypervisor; removing memory is best effort, and a database whose memory setting needs a restart, such as Postgres's `shared_buffers`, gains only page cache. Which workloads tolerate hot-plug, and when a move or a restart is the only option. Settled by resizing real workloads ([ADR 0013](adr/0013-isolation-classes.md); [research/spike-microvm.md](research/spike-microvm.md)).
- **The pause at the end of a live move.** With pre-copy, in runs not rerun independently, the pause was the memory dirtied during the last pass, sent at link speed, plus about 10 ms: up to 86 ms for a 2 GiB guest writing 1 GiB a second over a fast virtual link inside one machine. A writer faster than the link never converges, and forcing the move to finish paused a guest for 4.5 s, so such a move is cancelled. In one untimed run Cloud Hypervisor's own estimate of the pause was a third of the real one. Settled by moves of guests larger than 3 GiB between two machines on real links ([ADR 0013](adr/0013-isolation-classes.md); [research/spike-microvm.md](research/spike-microvm.md)).
- **Stale address mappings.** How long a peer cut off from the control plane may keep using an address mapping that has since changed. Settled by stating a bound and testing it with a partitioned node ([ADR 0023](adr/0023-networking.md); [research/access-and-delegation.md](research/access-and-delegation.md)).
- **Small state for many sleeping instances.** What thousands of small sleeping instances keep their files on, perhaps a snapshot in the built-in bucket with no copy, and what a wake does when both of a volume's nodes are full. Settled by a design for small state, tested with thousands of sleeping instances ([research/agent-platforms.md](research/agent-platforms.md)).
- **Route reach and gateway listeners.** Whether a route's `where` moves onto the gateway's listeners, so the two do not say the same thing twice. Settled with the gateway ([ADR 0025](adr/0025-sign-in-and-route-reach.md); [research/access-and-delegation.md](research/access-and-delegation.md)).
- **Names.** Every term in [CONTEXT.md](../CONTEXT.md) is provisional until publication. A cold-read review ([research/naming-review.md](research/naming-review.md)) tested each name on a reader who had not seen its definition, and the glossary carries its renames. Two names remain open. The Sandbox isolation class reads as the stronger class and is the weaker one; its technology is gVisor, and its name is open. The project's own name is chosen at publication.
