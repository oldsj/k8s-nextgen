# Next-generation cluster orchestrator: design sketch

- **Status:** Draft, exploratory. Nothing here is built.
- **Date:** 2026-12-07
- **Purpose:** A thought experiment and a solo open-source project, built to learn and to be used by its author first. A product is a long shot, not a goal.
- **Center:** The state model. Built-in nodes, networking, autoscaling and delivery are what the state model makes cheap, not the reason to build.
- **Principle:** Integrated inside, pluggable at the edges. Everything below the API is one product with one supported path.
- **Terms:** Defined in [CONTEXT.md](../CONTEXT.md).
- **Name:** `k8s-nextgen` is a working name. The final name is chosen at publication and contains neither "k8s" nor "kube", because the system is not Kubernetes-compatible.
- **Audience:** Written to be published for feedback once the design has settled. Not public yet.
- **Scope:** What a greenfield replacement for Kubernetes looks like, what it makes possible, who else is working on parts of it, and what gets built first.

## Summary

Kubernetes is a key-value store of loosely typed objects with dozens of independent polling loops around it. Most of its day-2 pain comes from that foundation: half-applied changes, references that are only name strings, no record of why anything happened, and no history.

This design changes the foundations: the state store, the workload unit, the network model, and how nodes and capacity are managed. Node operating system management and every kind of autoscaling are part of the core, not add-ons. The state store is the most valuable change and the one nobody else is building. The first thing built is the core state model with a minimal runtime on one machine. It does not start as a tool beside existing Kubernetes clusters.

## Principles

Five ideas recur through the design and settle most arguments within it.

1. **The state model is the center.** Transactions, typed references, plan and apply, history and explain come first. Built-in nodes, networking, autoscaling and delivery are what the state model makes cheap.
2. **Integrated inside, pluggable at the edges.** Everything below the API is one product with one supported path. Provider interfaces exist only where the system meets something it cannot choose for the user.
3. **Agent-native.** Agents are the main users of every surface: they write the configuration, read the plans and diagnoses, and operate the cluster. People state intent, approve and audit. See [ADR 0015](adr/0015-agent-native.md).
   - Strict types, explicit over terse, and no shortcuts that exist only to save typing.
   - Every answer from the server is structured data first, with a readable sentence on top. A rejection names the object, the field, the rule and a suggested fix.
   - The server describes itself: kinds, policies and documentation are served by the API, so an agent needs nothing but the cluster.
   - A person who approves a change reads the plan, not the source, so the plan stays readable by a person.
4. **Choices state their limits.** Where options differ in what they can do, there is a small fixed set of named choices, and the plan states each choice's limits when it is made, never when something fails. Choosing a Pinned volume says at once that the workload cannot be moved live. Volume classes, isolation classes, device classes, node modes, spot nodes, hardware-keyed nodes, tenant separation levels, priority classes, route audiences and cut-off behaviors all follow this.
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
- Hard isolation by default, and workloads that can be snapshotted, moved and forked.
- Identity-based networking with no separate mesh.
- One scheduler for services, batch and accelerators.
- Containers, virtual machines and WASM modules as equal primitives.
- An IPv6-only, encrypted cluster network with no overlay, no CNI plugin and no proxy layer.
- Node operating system, configuration and upgrades managed through the same API as workloads.
- All autoscaling built in and decided in one place: replicas, workload size, node count and scale to zero.
- A gateway and delivery from Git in the core, with a stated rule for what is built in and what is not.
- A way to import existing Kubernetes configuration.

## Non-goals

- Emulating the Kubernetes API. Operators do not run.
- A new container image format. OCI images remain the input.
- Supporting more than one authoring language officially.

## Design

### State store

A transactional, queryable, versioned store replaces etcd. The semantics are closer to FoundationDB or Postgres than to a flat key-value store with watches.

The store is relational and runs inside the control-plane process, behind an interface the rest of the control plane talks to. The first build uses SQLite on one machine. How the store is replicated across control-plane replicas is not decided, and is settled by prototype experiments, not on paper. See [ADR 0009](adr/0009-relational-in-process-store.md).

- **Multi-object transactions.** A changeset commits fully or not at all.
- **Typed references.** A reference is a foreign key. Deleting a referenced object is rejected or appears in the plan.
- **Full history.** Every version of every object is kept, with the changeset and actor that produced it.
- **Queries.** Clients query across objects and subscribe to a query, not only to a resource type.

History is kept in three ways:

- **Recent history stays in the store**, for a period set by policy per tenant, with a floor the cluster enforces.
- **Older history moves to a built-in bucket**, where it can still be queried, more slowly.
- **Redaction is an operation.** It removes a value from history and leaves a record of who removed it, when and why.

### Data model and API

The server owns a typed schema. It expresses things Kubernetes OpenAPI schemas cannot:

- Typed references (`Ref<Secret>`, not a name string).
- Real unions ("exactly one of these").
- Constraints and defaults in the schema itself.

Kinds are data, not code. A kind is itself an object in the store, and the built-in kinds ship as a seed changeset. Adding or changing a kind is a changeset like any other: it has a plan that shows every object and every other kind it affects, and it has a history. There is no split between built-in types and extension types, and SDKs are generated from what the server reports. See [ADR 0001](adr/0001-kinds-are-objects.md).

A kind belongs to a tenant and is visible in that tenant's subtree. Core kinds belong to the root, and a kind can be offered to other tenants like any other object. A team defines a kind for itself without cluster-wide rights, and a change to a kind can only affect objects in the subtree that sees it.

**Changing a kind.** The store holds one current revision of each kind, and never holds an object in a shape that revision does not describe. A compatible change, such as a new optional field with a default, needs nothing extra. An incompatible change carries a migration in the same changeset: the plan lists every object the migration rewrites, and the kind and its objects change in one transaction. Rolling back is one step. See [ADR 0002](adr/0002-one-revision-per-kind.md).

Clients built against the old shape are protected by expanding first and contracting later. A rename is two changesets: the first adds the new field and keeps the old one working, and the second removes the old one. The server records which kind revision each writer uses, so the plan for the second changeset lists every source and client still on the old shape, and policy can refuse it while that list is not empty.

**Declared and observed state.** Objects fall into two classes. A declared object records what someone asked for and changes only through a changeset. An observed object records what is happening (an instance, a node's condition), is written by the system, and refers to the declared object it belongs to. A summary such as "3 of 3 ready" is a query, not a stored field. The history of declared state stays small, and every entry in it is a decision. Observed state changes constantly and has a cheaper write path and shorter retention. See [ADR 0003](adr/0003-declared-and-observed-objects.md).

The separation is for writing and storage. For reading, the two are unified: asking for `api` returns one view, made of the declaration, the controllers' decisions about it and the current observations. The view is the default way to read an object. Omega kept the two apart for reading as well, and its builders found the whole picture hard to assemble.

Six rules keep the view honest ([research/combined-view.md](research/combined-view.md)):

1. **The server does the join.** One call returns the view, and it is the default read. A reader can also ask for the declaration alone, cheaply.
2. **The system stamps everything.** Every decision and observation records which revision of the declaration it was computed from. The system does this for every kind. It is never a convention left to a kind's author.
3. **The view never guesses.** It separates "seen", "acted on" and "healthy at this revision". Missing news reads as "not yet known", never as "fine". Observations show their age and expire to "unknown" when their writer goes quiet, and the view says when a part could not be read.
4. **Controllers do not act on a gap.** After the observed store restarts, missing observations mean "not yet reported", and nothing destructive happens until they return.
5. **Summaries are computed when read, never stored.**
6. **Health is defined per kind.** No generic roll-up is correct, so whoever writes a kind also defines what healthy means for it.

**One writer per object.** Every object has exactly one writer. A workload declared by a person or a source is theirs alone. A controller that makes a decision about it, such as the autoscaler choosing a count or the scheduler choosing a node, writes its own object that refers to the workload, with the cause recorded. Nodes write observations. No two actors can conflict on an object, no ownership is tracked per field, and the chain from observation to decision to action is what explain walks. See [ADR 0004](adr/0004-one-writer-per-object.md).

**References.** There is one type of reference, and it is in one of two states. A reference may be unresolved when it is created: the plan flags it, and whatever depends on it waits. Once it resolves, its target cannot be deleted while the reference remains, unless the same changeset changes or removes every referrer. Policy decides where unresolved references are forbidden, for example in `payments/prod`. This protects against deleting something in use and keeps the freedom for independent teams to create things in any order. See [ADR 0008](adr/0008-references.md).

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
| Apply | Commits a planned changeset as one transaction. The changeset then records its outcome. |
| View | Returns one object as its combined view: the declaration, the decisions made about it and the current observations. |
| Query | Reads across objects, at the current time or any past time. |
| Watch | Subscribes to the result of a query. |
| Explain | Returns the causal chain behind an object's current state, ending in a diagnosis when something is wrong. |
| Connect | Opens an interactive stream to an instance: a shell, or a forwarded port. |

**Queries.** Queries are read-only SQL over a logical schema. Each kind appears as a table, a reference is a join, and any query can be run as of a past time. The logical schema is defined by the kinds and never by how the store lays out its files, so the engine does not leak through the API. Subscriptions are narrower than queries: one kind with filters, and joins along references. See [ADR 0012](adr/0012-sql-over-a-logical-schema.md).

**Connect is checked and recorded like a change.** A shell or a forwarded port needs a role that allows it, and each session is recorded in history with who opened it, when, and to which instance. A tenant's policy can forbid shells. For production the alternative is to fork the instance from a snapshot and open the shell in the fork.

**On the wire.** The API is HTTP with JSON and the seven operations above. The server publishes its kinds, and the command-line tool and SDKs are generated from that. Watch is a streaming HTTP response. Anything can be done with `curl`.

Objects come in two tiers. High-level intent objects ("service `api` needs this image, this secret, and calls `payments`") compile on the server into low-level primitives. The compilation is deterministic and visible in the plan.

### Outcomes and diagnoses

Applying a change and finding out whether it worked are one act.

**A changeset has an outcome.** After it commits, it is converged, failed with a cause, or still progressing. Apply waits for the outcome by default and prints it. The wait can be skipped, and the outcome of any past changeset can be read later.

**A failure is a diagnosis, not free text.** Every failure a controller can report is declared in advance, and has four parts:

- **A stable code**, with a longer explanation served by the API.
- **The facts**, as typed fields: the exit code, the last lines of output, how many times it has happened, what is still serving.
- **The root cause**, followed across objects along their references: a workload that is not ready because an instance cannot start, because its image cannot be pulled, because a registry credential has expired. The view shows the deepest known cause, not the surface symptom.
- **A fix**, where the system knows one.

A diagnosis states what the system observed and never guesses. A kind that someone adds declares its own diagnoses. Because diagnoses are typed, they can be queried: every workload failing with one code since Tuesday is one query.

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
- **The engine is sealed.** It has no network, no files, no clock and no randomness, so a source evaluates the same way every time.
- **Evaluation runs under a budget of time and memory.** When the control plane evaluates a source, it does so in a separate process with that budget, never inside itself, because the engine has no hard memory limit of its own.
- **Reuse is ordinary code**: constants, spreads and functions, with no templating of text.
- **Plain style is the convention.** Configuration is written as constants, objects and calls. TypeScript also permits writing it as a program, and nothing enforces the plain style. A reviewer, agent or person, reads the plan, which shows the result whatever the source looked like.

HCL, Starlark and CUE were compared against it hands-on, in [research/config-language-bakeoff.md](research/config-language-bakeoff.md) and [research/config-language-bakeoff-typescript.md](research/config-language-bakeoff-typescript.md).

### Workload unit

Three kinds of workload share one API, one scheduler and one network:

| Kind | What it is | Use |
|---|---|---|
| Container in a microVM | An OCI image run inside a snapshot-able microVM. The default. | Services, jobs, anything that ships as an image |
| Virtual machine | A long-lived VM with its own disks and operating system, in the Proxmox or ESXi sense | Appliances, legacy systems, anything that needs its own kernel |
| WASM module | A WebAssembly module with millisecond start, isolated from its node | Small functions, controller modules |

A workload can be checkpointed, restored, moved and forked, within what the classes of its volumes allow. Virtual machines are a core primitive, as Anderson's essay proposes, not a wrapper around a pod.

An instance has an isolation class, from a closed set, handled like volume classes. See [ADR 0013](adr/0013-isolation-classes.md).

- **MicroVM** is the default. It needs hardware virtualization on the node, which bare-metal machines (including ARM boards) and most Intel cloud VMs provide.
- **Sandbox** is a hardened container for nodes that cannot run microVMs, such as ARM VMs on public clouds. It has weaker isolation and cannot be snapshotted, forked or moved live, and the plan says so.

A tenant's policy can require the microVM class, and the scheduler then places its workloads only on nodes that provide it. Only the microVM class is built first.

A virtual machine is always exactly one instance, known by name. Many identical copies from one image is what a container workload already is, so the VM kind is for the machine that matters individually.

- It is never rolled out and never replaced by a new copy.
- A change to its CPU or memory is a restart.
- When its node is drained it moves live if its volumes are Portable. Otherwise the plan says it will be stopped and started.

A workload also has one of two lifecycles: it runs until stopped, or it is a job that runs to completion.

**Readiness is one check per workload.** The default needs no configuration: the main process is running and the ports the workload declared accept connections. A workload can replace it with an HTTP path or a command. Routing, rollouts and changeset outcomes all use this one check. There is no separate liveness check. An instance restarts when its process exits, and a workload can ask to be restarted if it has not been ready for a stated time.

**Configuration files are part of the workload.** A workload declares its files, with content written inline or imported from a file beside the source. They belong to the workload's revision, so a change to a file is a planned rollout and a rollback restores the old content. Configuration shared between workloads is a constant in the source. Large or binary data is an artifact.

An instance normally runs one image, its main. It may also run helpers that share its network identity and volumes, for something that must share a disk or localhost with the main process. Each part has a declared role, main or helper, and a start and stop order. The platform already does the two most common helper jobs, log shipping and the network proxy, so helpers are the exception.

### Volumes

A volume belongs to one of three classes. Each class has fixed abilities, and a provider implements a class fully or not at all. Nothing is optional within a class.

| Class | What it is | Abilities | Effect on the workload |
|---|---|---|---|
| **Portable** | Storage that follows its instance. The default. | Snapshot, clone, move | Can be forked and moved live |
| **Pinned** | A raw device local to one node. Fastest. | None | The instance stays on its node |
| **Shared** | Storage mounted by many instances at once | Mount from any node | Instances can move, because the volume stays where it is. They cannot be forked. |

What a workload can do follows from the classes of its volumes, and the plan says so at declaration: "this workload cannot be moved live because `data` is pinned". Each class also states whether its move is live or stop-and-copy, so the scheduler knows what a move costs. See [ADR 0006](adr/0006-volume-classes.md).

The default portable provider is copy-on-write storage local to a node, replicated to a second node. Cloud block storage and network block storage are alternative providers.

Forking a member of a replicated database creates a second instance with the same identity. That hazard is the application's, not the volume's, and the fork operation has to state it.

### Buckets

A bucket is not a volume. It holds files, and is reached over the network with credentials, not mounted.

- **A bucket is a kind with a provider interface.** A workload declares that it uses a bucket the same way it declares that it calls another workload, and access comes from the workload's identity, with no static keys.
- **One default provider ships in the core:** bucket storage on the nodes' own disks. The core uses it for its own large data: artifacts, instance and volume snapshots, bundles and store backups. An external S3-compatible service is an alternative provider.
- **Immutable data is mounted as an artifact.** Model weights, datasets and static assets are content-addressed, so they are mounted read-only into any instance and cached on nodes, with no bucket involved.

### Networking and identity

The cluster network has three layers, all built in.

- **Addressing: IPv6 only.** Every workload gets a routable IPv6 address. There is no overlay, no CNI plugin, no NAT inside the cluster and no proxy layer for virtual service addresses. Address space never runs out, there is no pod CIDR planning, and two clusters never have overlapping ranges, so joining clusters or sites is a routing change.
- **Transport: a WireGuard mesh between nodes.** Nodes discover each other, exchange keys and form a full mesh automatically, as Talos KubeSpan does. All node-to-node traffic is encrypted, including workload traffic, which KubeSpan leaves to the CNI by default. The mesh runs over whatever the underlay offers, including IPv4-only networks and NAT, so IPv6-only inside does not require IPv6 outside.
- **Policy: identity and declared dependencies.** Every workload has a cryptographic identity. "A calls B" is one object that drives service discovery, authorization and the dependency graph. There is no separate mesh.

A workload reaches only what it declares. Declaring "calls `ledger`" gives its instances a local name, `ledger`, that resolves on the node to healthy instances of the target. A target that is not declared does not resolve at all. Discovery, authorization and the dependency graph are the same fact, so they cannot disagree, and default deny needs no extra policy. Resolution and load balancing happen on the node, which keeps the control plane out of the request path.

IPv4 exists only at the edges:

- **Inbound.** Gateways accept IPv4 and IPv6 and forward over IPv6.
- **Outbound.** Traffic to IPv4-only destinations goes through NAT64 with DNS64.
- **IPv4-only applications.** A workload can opt in to a local translation shim (464XLAT) that gives it an IPv4 stack inside its own network namespace.

### Nodes

A node runs in one of two modes, a closed set stated up front. The plan and policy can tell them apart. See [ADR 0014](adr/0014-managed-and-self-managed-nodes.md).

- **Managed.** The node boots the official image, in which one process, the node agent, is the whole userland. It is immutable, has no shell, and upgrades atomically. The image supports a short named list of hardware, starting with virtual machines and growing one platform at a time. It works completely on the hardware it supports.
- **Self-managed.** The same node agent runs as a single binary on a stock Linux that the operator maintains. It runs workloads, joins the mesh and obeys the same API. Immutability and operating system upgrades are the operator's job.

A machine joins under one rule: a node's private key is generated on the node and never leaves it. Joining exchanges a short-lived, single-use credential for an identity tied to that key.

- **Provisioned machines** get the credential from the machine provider when they are created, tied to the machine object the scheduler already made. No person is involved.
- **Machines added by hand are adopted.** The machine shows a short code, and someone with the right role approves it. The approval is a changeset, so the history shows who admitted which machine.
- **Where a security chip exists**, the machine also proves what software it booted before it is admitted, and policy can require that.

A node with a security chip that can hold keys the disk cannot leak is a hardware-keyed node.

- **A hardware-keyed node** can hold the offline secret cache.
- **Any other node** never holds it. After a cold boot while cut off, its workloads that need secrets wait for the control plane. Policy can require hardware-keyed nodes for a tenant's workloads.

Separately from its mode, a node declares whether it is expected to stay. A spot node is one that may leave at any time: a developer laptop, or a spot machine in a cloud.

- **It receives only work that opts in**: jobs, and workloads marked as tolerating it.
- **When it disappears it is away, not failed.** Nothing alerts and nothing is urgently rescheduled. A job it was running is retried elsewhere or waits, as the job declares.
- **It keeps its cache**, and rejoins and carries on when it returns. Artifacts are content-addressed and cached on nodes, so a laptop that joins as a spot node shares its build cache with the cluster.

Hardware outside the supported list, such as a Raspberry Pi, starts as a self-managed node and becomes managed when its platform joins the list. The rest of this section describes the managed mode, which follows the Talos model.

- **Immutable, minimal operating system.** The node boots a signed, versioned, read-only image. There is no shell, no SSH and no package manager.
- **API only.** Everything on a node is done through the cluster API with short-lived, automatically rotated certificates.
- **Declarative machine configuration.** A node's configuration is an object in the state store, like any workload.
- **Atomic upgrades.** An upgrade writes a new image beside the running one and switches at boot, with automatic rollback if the node fails to come up healthy.
- **Lifecycle as API operations.** Install, upgrade, reboot, reset and decommission are operations with a plan and a history.

The difference from Talos is that nodes and workloads share one store and one API. A fleet operating system upgrade is one planned change: the plan shows which nodes reboot in which order and which workloads move where, and the scheduler moves workloads off each node live first.

Nodes keep running when cut off from the control plane. Each node persists its assigned state locally and comes back into it even from a cold boot, as Anderson's essay proposes. What happens to a workload on a cut-off node is its cut-off behavior, described under [When the control plane is unreachable](#when-the-control-plane-is-unreachable).

### Controllers

Two parts turn declared state into running state. Both work from current state, never from a sequence of events, which is the property Kubernetes got right: a missed step or a restart loses nothing.

- **A derivation** is a pure function from objects to objects. It turns a high-level workload into its low-level parts. It is deterministic, so it runs inside the plan, and the plan shows everything a change causes downstream.
- **A controller** observes and acts over time: the scheduler, the autoscaler, a node starting an instance, a machine provider calling a cloud. It writes its own objects with the cause recorded.

Extensions are sandboxed WASM modules that run inside the control plane. Each declares the kinds it reads and the kinds it writes. This replaces operators as pods with broad RBAC and hand-rolled reconcile loops. A controller may use a durable workflow for a long multi-step operation such as a node operating system upgrade, but workflows are not the model.

Two rules govern controllers. The first goes further than Anderson's essay, which proposes one owner per field.

- **One writer per object.** A controller writes only its own objects and never an object that belongs to a person, a source or another controller.
- **Explicit ordering.** Controllers declare what they depend on and are invoked in that order for a given object, instead of each polling independently and converging eventually.

### Scheduling

One scheduler handles services, batch and accelerators, as Borg did. Gang scheduling, job queues, fair share and device topology are built in. Because workloads can move, the scheduler can re-pack continuously.

A workload states one number per resource: what it needs. There is no separate request and limit, and no class inferred from their relationship.

- **CPU above the stated need** is given when the node has it spare, and taken back without harm.
- **Memory is never oversubscribed** for the critical and standard classes, so those instances are not killed for memory they declared. Batch and best-effort work is packed tighter and is the first to go.
- **The autoscaler adjusts the number** over time from what it observes.

Importance is stated as a priority class, one of a small fixed set of names such as critical, standard, batch and best-effort. There are no priority numbers. Each tenant has quota per class, so marking everything critical runs out of critical quota. The class states intent, and the scheduler decides what it means for preemption and for which resources may be oversubscribed.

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
| Replicas (horizontal) | Add or remove instances against a declared target |
| Size (vertical) | Resize CPU and memory in place by hot-plug where the microVM allows it, otherwise move live to a node with room |
| Scale to zero | Snapshot an idle workload and release its resources. The network layer holds the first incoming connection while the snapshot resumes. On by default where waking is a snapshot resume. |
| Nodes | Request right-sized machines for demand that does not fit, and remove nodes after moving their workloads away |

- **Scale to zero is the default where it is invisible.** It is on for every Container workload on the MicroVM class, whatever its priority class. It is off by default on the Sandbox class, where waking is a cold start, and for VMs, which should not suspend by surprise. Any workload can set it either way. A priority class says who gets resources first, so a critical workload may sleep, and it gets capacity first when it wakes.
- **Idle has one definition.** For the whole idle timeout a workload has no inbound connections, nothing waiting in a declared message queue, and no meaningful CPU use. A worker doing background work is never idle.
- **Policy on the workload.** A workload declares minimum, maximum, target and idle timeout. A tenant declares a cost ceiling.
- **Signals built in.** CPU, memory, request rate, concurrency and message-queue depth come from the platform itself, with no metrics adapter. The depth of a message queue is known because the queue is a declared dependency.
- **Machines as objects.** A machine provider (a cloud API, bare metal through PXE and a BMC, or Wake-on-LAN for machines at home) is a controller module. Node count can reach zero workers. A machine that is powered off stays an object, so the autoscaler can turn idle hardware off to save power and wake it when demand returns.
- **Limits live on the machine provider.** It declares the machine types and zones it may use, whether spot machines are allowed, and a maximum count and spend. Workloads never name a pool of nodes. They state what they need and the scheduler chooses. The plan warns when no machine the provider allows can meet a need.
- **Consolidation.** The scheduler continuously packs workloads onto fewer nodes by moving them live, and releases the empty ones.
- **Planned, not reactive.** Node provisioning starts when the scheduler decides to add replicas, not after pods have failed to schedule.

### Rollouts

The plan states what a change does to running instances, from the change effect of each field: "this changeset restarts 10 instances and replaces none". A field whose change is expensive says so, and policy can require approval for it.

A rollout is a controller's decision, written to the controller's own object. When a new revision breaches its objective, the controller records "revision 8 failed its objective; holding at revision 7". The view shows what was declared, what is running and why they differ. The declaration is not rewritten: it stays at revision 8 until a person or a source changes it, and the failed revision is marked so it is not retried in a loop. What Git says and what the cluster was asked for never disagree.

### Gateway

A layer 4 and layer 7 gateway is part of the network layer. Other core features depend on it: it is the IPv4 edge, it holds connections while a scaled-to-zero workload resumes, it shifts traffic during a rollout, and it enforces identity policy on requests.

- **Routes are objects.** A workload is private unless a route points to it. A route names a hostname or a port, the workload it reaches, and an audience, and goes through the same plan and apply as anything else.
- **One object for HTTP and raw ports.** A route carries HTTP, or raw TCP or UDP, with the same audiences. There is no second mechanism for databases, SSH or game servers.
- **The audience is one of three.** A tenant's policy can forbid any of them.
  - **Members** is the default: people and machines on the cluster's mesh with the right role. Nothing is exposed to the internet.
  - **Authenticated** is reachable from the internet, and the gateway requires a login first.
  - **Public** is open to the internet.
- **The public address comes from a provider.** A cloud load balancer, an announced address, or an outbound tunnel for a cluster behind NAT.
- **Certificates are handled.** Public certificates come from a certificate provider (ACME by default). Internal certificates come from the cluster's own authority.
- **The proxy is an implementation detail.** The API is routes and declared dependencies. The data plane behind it (Envoy or another proxy) can change without the API changing.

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

A cluster is one control plane with one store, and every node joined to it. The store's replicas sit in one site, so commits are fast and the store stays simple. Nodes can be anywhere: remote nodes join over the WireGuard mesh, and node autonomy keeps their instances running when the link to the control plane drops.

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
- **Reaching across a peering reuses offers.** A tenant offers an object to a named peer, and a workload in the other cluster declares a dependency on it by peer, tenant and name. Traffic goes over WireGuard between the two clusters. Nothing is reachable unless both sides declared it, and each side's plan shows what crosses the boundary. There is no namespace shared between clusters.

### The control plane itself

The control plane is never a workload on itself.

- **One binary, two roles.** A machine runs it as a control-plane member, as a node, or both, chosen by its machine configuration.
- **It upgrades like the operating system.** A control-plane upgrade is an image upgrade of those machines, one at a time, with the same automatic rollback.
- **Versions overlap by one.** A control plane supports nodes one version behind, and changes to the store's own layout follow the expand-then-contract rule used for kinds.
- **There is a way in when the API is down.** The state can be read from the store's file on a control-plane machine, and a rollback can be started locally.

### When the control plane is unreachable

The control plane is never in the path of a running request. Every core feature states which side of this line it is on.

- **Keeps working.** Nodes hold discovery data, routes, policy and certificates locally, so running instances keep serving, resolving names and authenticating each other. Certificates live long enough to cover an outage. A node can wake a scaled-to-zero workload whose snapshot it holds.
- **Stops.** Anything that needs a decision: new placements, scaling beyond what one node can do alone, and changesets.

A cut-off node cannot tell whether it is isolated or the control plane is down, and the control plane cannot tell whether the node is dead or unreachable. Each workload therefore has a cut-off behavior, from a closed set:

| Behavior | What happens | Default for |
|---|---|---|
| Stay | The instance keeps running where it is. No replacement is started. | VMs, and anything with a Pinned volume |
| Replace after lease | The instance holds a lease, a time-limited permission to run. The cut-off copy stops itself when the lease expires, and only then does a replacement start. There are never two copies. | Anything with a Portable volume |
| Replace now | A replacement starts at once. A brief overlap is allowed. | Stateless workloads |

The default follows from the workload's volumes, so most workloads never set it. The plan shows which behavior applies and how long the lease is.

- **A cut-off node may** restart its own crashed instances and keep serving the names and secrets it was already given.
- **A cut-off node may not** place, scale or start anything new.
- **On rejoin the control plane's record wins.** The node stops any instance that was replaced while it was away.
- **A spot node being away is expected.** Batch work on it is requeued at once, with no waiting period.

### Tenancy

A tenant is a point in a tree of tenants. It owns objects, quota and policy, and it is the unit of cost attribution.

- **Names** are unique within a tenant.
- **Children inherit** policy and quota limits from their parent and are isolated from their siblings. A team's environments are child tenants: `payments/prod` and `payments/staging`.
- **References across tenants** work only when the owning tenant offers the object. A platform team shares one gateway by offering it.
- **Kinds belong to tenants** too, so the reach of a schema change is bounded by the tree.

How far a tenant is separated from others is a closed set of three levels, each stronger than the last:

| Level | What is shared | Use |
|---|---|---|
| Shared machines | Nodes. Every instance is still in its own microVM. The default. | Teams that trust the platform |
| Dedicated machines | The control plane only. The tenant's subtree runs on machines that hold nothing else. | Protection against hardware side channels and noisy neighbors, compliance, separate billing |
| A separate cluster | Nothing | An air gap or a separate accreditation |

Dedicated machines are a setting on the tenant, and the scheduler and the machine provider arrange it. A cloud virtual machine dedicated to one tenant still shares its physical host with the cloud's other customers. A node therefore reports whether it is bare metal or a virtual machine, and a tenant's policy can require bare metal.

### Labels

Labels exist for grouping, not for wiring. Wiring is done by references.

- **Keys are declared on a tenant**, with their allowed values, whether they are required, their default, and who may set them.
- **Queries and policies select by label.** A policy can apply to "everything labeled `data-class: restricted`", and a network rule can say "nothing labeled `internet-facing` may call anything labeled `restricted`". Because dependencies are declared, such a rule is checked at plan time as well as enforced on the network.
- **A label never connects things.** A mistyped label cannot silently disconnect a workload from its callers.

### Access

Every change has an actor: a person, a source or a controller.

- **Roles are granted on tenants** and inherited down the tree. A grant on `payments` covers `payments/prod`.
- **Access is checked at plan time.** The plan states what the actor may not change, and what needs approval and from whom, before anything is applied.
- **Approval is a property of the changeset.** Two-person review needs no outside tool.
- **People come from an external identity provider.** Sources and controllers have identities issued by the cluster.

### Secrets

Three things are kept apart: a secret (a static value someone supplies), a workload's identity (issued by the cluster), and an issued credential (short-lived and per instance, such as a database login). Only the first is a secret object. See [research/secrets.md](research/secrets.md).

- **The store never holds a secret's value.** A secret object records that a secret exists, its versions and who changed them. Values live in a secret provider.
- **Versions are immutable and references are pinned.** A workload refers to a specific version. Rotating is a changeset: the plan shows which workloads move to the new version and what that does to their instances. Following the latest version is an explicit opt-in.
- **A version is kept while anything refers to it.** A rollback to a version that has been discarded fails in the plan, not at run time.
- **One default provider ships in the core**, encrypted at rest. External secret managers are alternative providers.
- **Delivery uses the workload's identity**, as memory-backed files and a local socket. Environment variables are an opt-in that the plan flags, because they leak into logs and crash reports.
- **A plan shows "changed", never the value.**
- **A node keeps a sealed copy only when asked.** A secret declared available offline is cached on a hardware-keyed node, sealed to the node's hardware, so that a node cut off from the control plane can start its instances again after losing power. Every other secret is in memory only.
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

- **Collection with no agents or sidecars.** Logs, resource metrics, request metrics and traces are produced for every instance, each labeled with the object and revision it came from.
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
| **Provider interface, one default shipped** | Machine providers (clouds, bare metal), volume providers, object storage, external secret stores, public certificate issuers, external DNS, identity providers, long-term telemetry storage |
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
| Scale to zero with millisecond resume | MicroVM snapshots, built-in network layer |
| Replica, size and node scaling that never conflict | Autoscaling in the scheduler |
| Fleet operating system upgrade as one planned, non-disruptive change | Nodes in the state store, live moves |
| Containers and long-lived VMs on the same nodes, network and policy | VM primitive |
| Knowing at declaration what a stateful workload can and cannot do | Volume classes |
| Seeing which existing objects a new policy would reject before it takes effect | Policy as a kind, plan |
| Clusters and sites joined by routing, with no address conflicts | IPv6-only addressing, WireGuard mesh |
| Encryption in transit with no mesh or sidecars | WireGuard mesh |
| Delivery from Git with the plan shown on the pull request, and no drift | Source object, plan, one writer per object |
| Ingress, certificates and traffic shifting with nothing to install | Gateway |
| Logs, metrics and traces for every instance with nothing to install, queryable together with object history | Built-in collection, store history |
| A kind change that shows every affected object before it runs, and rolls back in one step | Kinds as objects, migrations in the changeset |
| Fork production into a debug sandbox; branch an environment per PR | MicroVM and volume snapshots |
| One cluster spanning sites and clouds, with placement as a constraint | Nodes anywhere, WireGuard mesh, scheduler |
| Preemption without lost work | MicroVM checkpoints, scheduler |
| Single-hash bundles; simple air-gapped transfer and endorsement | Content-addressed artifacts |
| Built-in progressive delivery with SLO-gated rollback | Immutable revisions in the store |
| An API safe for agents to operate | Plan, typed diffs, scoped identity |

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

Kubernetes' own documented lessons, 56 of them with primary sources, are collected in [research/k8s-lessons.md](research/k8s-lessons.md). Each design decision is checked against that file. Storage-engine options for the state store are assessed in [research/store-options.md](research/store-options.md). How other systems read separately stored state as one picture is covered in [research/combined-view.md](research/combined-view.md).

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
- **Transactional, queryable state store: empty.** [kine](https://github.com/k3s-io/kine) and [f8n](https://github.com/melgenek/f8n) swap the backend but emulate the etcd API, so they add no transactions, queries or history. [Khronoscope](https://github.com/hoyle1974/khronoscope) does time travel client-side only.
- **Controllers as sandboxed modules: partial.** [wasmCloud](https://github.com/wasmCloud/wasmCloud) orchestrates WASM workloads and [Golem](https://github.com/golemcloud/golem) is durable execution on WASM. Neither uses that as the control plane's extension mechanism.
- **Tenant control planes.** [kcp](https://github.com/kcp-dev/kcp) (2.9k stars) does this while staying Kubernetes-shaped.
- **Node management.** [Talos Linux](https://docs.siderolabs.com/talos/latest/learn-more/philosophy) is the model: a signed read-only image, no shell or SSH, one declarative machine configuration, short-lived certificates. Its [KubeSpan](https://docs.siderolabs.com/talos/latest/networking/kubespan) feature builds a full WireGuard mesh between nodes with automatic discovery. Talos manages nodes through its own API, separate from the Kubernetes API. Talos 1.14 can also run a container directly, without Kubernetes, and its vendor has announced a hypervisor product, which overlaps with this design ([research/node-os.md](research/node-os.md), from search results).
- **Closest in spirit.** [Oxide's Omicron](https://github.com/oxidecomputer/omicron) uses CockroachDB as its control-plane database, for VMs on Oxide racks. CockroachDB became proprietary in November 2024, and Oxide's response was to support the last Apache-licensed line itself ([store-options.md](research/store-options.md)). Its use of saga workflows instead of reconcile loops is from memory and unverified.

### Essays

- [A better Kubernetes, from the ground up](https://blog.dave.tf/post/new-kubernetes/) (David Anderson, 2020): versioned object history, one owner per field, explicit controller dependencies, IPv6 per pod with no Services, overlay or CNI, WireGuard tunnels between nodes, VMs as a first-class primitive, and nodes that keep running without the control plane. The closest written design to this one, and the source of several choices above. It does not cover autoscaling or node operating system management.
- [What would a Kubernetes 2.0 look like](https://matduggan.com/what-would-a-kubernetes-2-0-look-like/) (2025): HCL instead of YAML, pluggable store via kine, a native package manager. Its [HN thread](https://news.ycombinator.com/item?id=44317825) asks mostly for simpler defaults, a better config language and a non-etcd store.
- [Kubernetes 2.0](https://justingarrison.com/blog/2024-06-06-kubernetes-2.0) (Justin Garrison, 2024): optional etcd and a versionless API.

## Why the state-store gap is empty

- **The state model is the API.** Typed references and atomic applies mean a different API, which loses Helm charts, operators and kubectl. Projects that kept compatibility kept the etcd-shaped model.
- **The pain has no buyer.** Half-applied changes and slow diagnosis cost every team a little, and nobody has a budget line for them. Agent sandboxes have paying customers, which is why the microVM layer is crowded.
- **It is slow to build.** A control-plane database with history, transactions and watches is multi-year work before it runs a workload.

## Build path

The core comes first: the store, the typed model, plan and apply, history and explain, driving a minimal runtime that runs real containers on one machine. The first demonstration is small and proves the center:

1. Declare two workloads with a typed reference between them.
2. See the plan.
3. Apply it atomically.
4. Break something five ways and get a tested diagnosis for each: an image that does not exist, a process that exits on start, a port already in use, running out of memory, and a dependency that is not ready.
5. Query the state as it was before.
6. Change a kind incompatibly, and see the plan list every affected object and carry the migration.

The first build includes whatever would reshape the store if it were added later, and leaves out whatever can be layered on.

- **In:** the type system with kinds as objects, changesets with plan and apply, references, declared and observed objects with the view, one writer per object, history, explain, changeset outcomes and diagnoses, and the tenant tree. Every object's name lives in a tenant, so tenants cannot be added afterward without changing every key. The actor is recorded on every changeset.
- **Out:** replication, the mesh, the gateway, autoscaling, secrets, policy, roles, delivery from Git, the managed image and microVMs. Instances run as plain containers on a self-managed node. The isolation class field exists with one working value.

Everything else in this document is layered on afterward. The design of the whole system is settled on paper before the first build starts, so that the core is not shaped by its first demonstration alone. The microVM layer is adopted from existing projects, not built.

Starting as a read-only tool beside existing Kubernetes clusters is rejected. It tests demand, which this project does not depend on, and it forces Kubernetes' object model into the store, which is the thing being rethought.

## Implementation

- **Language.** The control plane is written in Go. The container, node and network ecosystem it reuses is Go, the control plane is I/O-bound, and build and iteration times are short.
- **MicroVMs.** The hypervisor is a separate adopted binary, whatever language it is written in.
- **Store.** SQLite on one machine for the first build, behind a store interface.
- **Authoring.** TypeScript, with the types stripped by esbuild and the result run by goja, both Go libraries.

## Risks

- **Ecosystem gravity.** Kubernetes won on its extensible API and ecosystem, not its internals. Software built as Kubernetes controllers does not run here. It has to be re-expressed, or kept on a Kubernetes cluster alongside.
- **No buyer.** No budget line exists for the problem the state model solves. The project does not depend on one. A product would.
- **Scope.** Changing every foundation at once is a decade of work. The build path exists to avoid attempting that.
- **Distribution drift.** Node management, the WireGuard mesh, IPv6, autoscaling, the gateway and delivery from Git can all be assembled today from Talos, Cilium, Karpenter, KEDA, Envoy and Argo CD on Kubernetes. Those features alone do not justify a new system. The parts no distribution can deliver are the state model, plan and apply, causality, and migratable workloads, and the design has to stay centered on them.
- **IPv6-only compatibility.** Software that binds only to IPv4, hardcodes IPv4 literals or speaks to IPv4-only peers needs the translation shim, and some will still break.

## Open questions

None of these needs an answer before the first build. Each is settled by prototyping or measuring, except names, which are settled before publication.

- **Replication of the store.** The leading option is a Raft library replicating changesets into SQLite on each replica, with an in-memory store for observed objects ([research/store-options.md](research/store-options.md)). It has no direct precedent in this shape. The open parts are whether replicas re-run a changeset or apply its resulting revisions, and how large changesets and snapshots behave. [research/sqlite-control-plane.md](research/sqlite-control-plane.md) lists eleven prototype experiments that settle it.
- **Internal protocol.** The public API is HTTP with JSON. The protocol between the control plane and its own node agents has both ends under this project's control, and could be a binary streaming protocol.
- **Sandbox class.** What technology provides the sandbox isolation class, and when is it built?
- **Managed image hardware.** Which platforms join the supported list after virtual machines, and in what order? The image is a kernel plus the node agent as its only userland, so each platform's boot process, firmware and device handling is this project's work ([research/node-os.md](research/node-os.md)).
- **Hypervisor.** Which hypervisor runs the microVMs? Firecracker documents snapshots but no live migration, and requires identical hardware and software on restore. Cloud Hypervisor documents live migration. The move feature depends on this choice.
- **IPv6-only.** Is the translation shim enough for real-world software, or is dual-stack inside the cluster needed as an escape hatch? Where do workload prefixes come from: unique local addresses, or a delegated global prefix?
- **Machine providers.** What is the interface a machine provider implements?
- **Vertical resize.** Which workloads tolerate CPU and memory hot-plug, and when is a move the only option?
- **Mesh scale.** A full WireGuard mesh grows with the square of the node count. At what size does it need a hierarchy or on-demand tunnels?
- **Names.** Every term in [CONTEXT.md](../CONTEXT.md) is provisional until publication. A cold-read review ([research/naming-review.md](research/naming-review.md)) tested each name on a reader who had not seen its definition, and the glossary carries its renames. Two names remain open. The Sandbox isolation class reads as the stronger class and is the weaker one, and its name waits on the choice of technology. The project's own name is chosen at publication.
