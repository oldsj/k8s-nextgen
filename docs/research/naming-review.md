# Naming review: cold read of the glossary

Date: 2026-12-07. Method: guess every term from its name alone (appendix), then read `CONTEXT.md`, then skim `docs/design.md` and three ADRs for usage only. The reader is a model with a strong Kubernetes and cloud background, which is also the background of the agents and reviewers who will meet these words.

## Result

60 terms reviewed: **38 OK, 11 COLLIDES, 8 MISLEADING, 3 VAGUE.**

- **OK**: the cold guess matched the definition.
- **MISLEADING**: the cold guess differed in a way that causes a real mistake.
- **COLLIDES**: two terms are easily confused, or one word carries two meanings.
- **VAGUE**: the word says almost nothing on its own.

The five that matter most, because the wrong reading points a security or operations decision the wrong way:

1. **Sandbox** (isolation class) reads as the safer option and is the weaker one. Recommend **Shared-kernel**.
2. **Sealed / Unsealed node** reads as "locked down" or, to Vault users, as "out of service / ready". It means "has a security chip". Recommend **Hardware-keyed node / Software-keyed node**.
3. **Hosted node** reads as "someone else runs it". It means "you maintain the OS yourself". Recommend **Self-managed node**.
4. **Migration** means a kind's data transformation in the glossary and moving instances between nodes in the design. Recommend keeping **Migration** for kinds and using **Move** for instances.
5. **Container** (known issue). Recommend keeping **Container** as the kind and calling the inner parts **main** and **helpers**, never "containers".

## All terms

| Term | Class | Severity | Recommendation |
|---|---|---|---|
| Object | COLLIDES | medium | Keep. Call bucket contents "files"; stop saying "object store" |
| Kind | COLLIDES | medium | Keep. Stop calling Container/VM/Component "kinds of workload" unless they are Kinds; say "form" |
| Declared object | OK | | |
| Observed object | OK | | See "Unclear relationships": controller decisions have no name |
| Reference | OK | | |
| View | VAGUE | medium | Combined view |
| Derivation | OK | | |
| Controller | OK | | |
| Secret | COLLIDES | low | Keep for the object. "Secret value" for the value; "Hidden" for the field type |
| Issued credential | OK | | |
| Policy | VAGUE | medium | Change rule |
| Label | OK | | |
| Actor | OK | | |
| Writer | MISLEADING | low | Sole writer |
| Migration | COLLIDES | high | Keep for kinds. "Move" for instances |
| Cluster | OK | | |
| Peering | OK | | Sounds like Pairing; see Pairing |
| Attestation | MISLEADING | medium | Endorsement |
| Tenant | OK | | Definition wording; see below |
| Export | COLLIDES | medium | Offer |
| Workload | OK | | |
| Helper | OK | | Definition depends on the Container decision |
| Priority class | OK | | |
| Isolation class (MicroVM, Sandbox) | MISLEADING | high | Rename the value Sandbox to Shared-kernel |
| Change effect (live, restart, replace) | OK | | |
| Rollout | OK | | |
| Job | OK | | See "Unclear relationships" |
| Gang | OK | | |
| Queue | COLLIDES | medium | Job queue |
| Instance | COLLIDES | low | Keep. Never use for cloud VMs |
| Container | COLLIDES | high | Keep as the kind; inner parts are "main" and "helpers" |
| VM | COLLIDES | low | Keep. Never call a Machine a "virtual machine" |
| Component | MISLEADING | medium | WASM module |
| Route (Members, Authenticated, Public) | OK | | "Members" does not say members of what; see notes |
| Cut-off behavior (Stay, Replace after lease, Replace now) | OK | | |
| Lease | OK | | |
| Objective | OK | | |
| Volume | OK | | |
| Portable volume | OK | | |
| Pinned volume | OK | | Definition wording; see below |
| Shared volume | OK | | |
| Bucket | OK | | Its collision is counted under Object |
| Artifact | OK | | |
| Machine | OK | | Both Machine and Node are needed; see "Known issues" |
| Node | OK | | Definition wording; see below |
| Managed node | OK | | |
| Hosted node | MISLEADING | high | Self-managed node |
| Sealed node | MISLEADING | high | Hardware-keyed node |
| Unsealed node | MISLEADING | high | Software-keyed node |
| Pairing | COLLIDES | low | Adoption |
| Device (Dedicated, Shared) | OK | | |
| Ephemeral node | MISLEADING | medium | Part-time node |
| Provider | OK | | Only clear with a qualifier ("volume provider") |
| Machine provider | COLLIDES | low | Keep for the implementation; "Machine pool" for the configured account or hardware |
| Changeset | OK | | |
| Plan | OK | | |
| Revision | OK | | |
| Source | VAGUE | medium | Git source |
| Approval | OK | | |
| Bundle | OK | | |

## Details for every term that is not OK

Line numbers refer to `docs/design.md`.

### High severity

**Sandbox (value of Isolation class): MISLEADING**

- Guessed: the stronger option. "Sandboxed" normally means extra isolation (gVisor-style), on top of a container.
- Means: the weaker of the two classes, a hardened container for nodes that cannot run microVMs (line 216).
- Why it matters: a reviewer sees `isolation: Sandbox` and reads a security upgrade. It is the downgrade. The design also uses "sandbox" for three other things: WASM modules ("a sandboxed WASM module"), control-plane extension modules, and "debug sandbox" / "agent sandboxes", which are microVMs, the *other* class.
- Candidates:
  - **Shared-kernel**: names the exact property that is weaker. Holds only if the chosen technology shares the node's kernel, which is an open question in the design.
  - **Hardened container**: the design's own description. Adds one more meaning to "container".
- Related: the default for a Container workload is `isolation: MicroVM`, so "MicroVM" sits next to the VM workload form. MicroVM is the accurate word; see VM for the usage rule.

**Sealed node / Unsealed node: MISLEADING**

- Guessed: a locked-down, immutable node with no shell. Second guess, from Vault: sealed means locked and out of service until someone unseals it, and unsealed means ready.
- Means: the node has a security chip that can protect keys, so it may hold secrets while cut off. Unsealed means no chip.
- Why it matters: three wrong readings are available.
  - "Sealed" as immutable describes a Managed node, a different axis.
  - A Vault user reads "unsealed" as the healthy state and "sealed" as needing action. "Keep this tenant off Unsealed nodes" reads backwards.
  - "Unsealed" implies something was sealed and then opened. Here it is a fixed hardware property.
  - The design also uses "sealed" for the config engine (no network or files, line 194) and for sealed copies of secrets and the root key. The node is not sealed; it can seal things.
- Candidates:
  - **Hardware-keyed node / Software-keyed node**: says where the node's keys live, follows the common "hardware-backed / software-backed" contrast, and reads as a fixed property.
  - **Offline-secrets node** (and plain "node" otherwise): names the one ability a reviewer cares about.

**Hosted node: MISLEADING**

- Guessed: unsure; most likely a node someone else runs for you, as in "hosted control plane" or "hosted service".
- Means: the node agent runs on a stock Linux that the operator maintains. It is the do-it-yourself mode.
- Why it matters: in cloud vocabulary "managed" and "hosted" are near-synonyms, both meaning "the provider runs it". Here they are opposites. A reviewer reads "hosted" as the hands-off choice when OS patching is theirs.
- Candidates:
  - **Self-managed node**: the standard opposite of "managed" (EKS uses this exact pair) and it says whose job the OS is. It is not the avoided "Unmanaged", which sounds unsupported.
  - **Installed node**, paired with **Imaged node** for the managed mode: names how each comes to exist.

**Migration: COLLIDES**

- Guessed: moving a running workload from one node to another.
- Means: the transformation of existing objects that an incompatible kind change carries.
- Why it matters: the design uses the word both ways. "Live-migrate", "workloads migrate", "MicroVM migration" and "migration" for node drains appear about a dozen times, next to kind migrations. "This changeset carries a migration" can be read as "instances will move".
- Candidates:
  - Keep **Migration** for kinds and call instance movement a **Move** ("live move", "stop-and-copy move"). The design already says "moved" and "its move is live or stop-and-copy" (lines 211, 240).
  - If "live migration" must stay for instances, always write **Kind migration** for the other.

**Container: COLLIDES** (known issue)

- Guessed: an OCI container, the isolated process.
- Means: the form of workload that runs OCI images. The same word is also used for each thing inside an instance (line 228, and the Helper definition).
- A third meaning is hiding: the runtime mechanism. A Container workload runs in a microVM by default ("Container in a microVM", line 207), the weaker isolation class is a "hardened container", and the first build runs "plain containers" (line 633).
- Recommendation: **keep Container for the workload form, and call the inner parts "main" and "helpers"**. Never use bare "container" for the inner parts. Where a collective word is needed, "parts".
  - `Container` is understood on first sight as "you supply an OCI image". That is the property a first-sight reader needs.
  - The inner collision only shows in the rare multi-part instance, and `main:` / `helpers:` read correctly in config with no definition.
  - Cost: "a Container in a MicroVM" needs one sentence of explanation, and the Helper definition must stop saying "a container inside an instance".
- Why not **App**: it says nothing about OCI images; in everyday use it means a group of workloads; Argo CD users read "Application" as what this design calls a Source; and "app" is on Workload's own avoid list. If App is chosen anyway, the inner parts can simply be "containers" and the Helper definition stands as written.

### Medium severity

**Component: MISLEADING** (known issue)

- Guessed: a part of the control plane, or a part of an application.
- Means: the workload form that is a sandboxed WASM module.
- Why it matters: only readers who know the WASM Component Model get it right. The design itself uses "components" in the generic sense (lines 37, 517).
- Candidates:
  - **WASM module**: the definition's own words, and it names the technology the way "VM" does.
  - **Module** as a short form. Bare "module" also means a TypeScript module in the authoring language, so prefer the qualified form.

**Object: COLLIDES** (known issue)

- Guessed: a stored API record. Matched.
- Collision: Bucket is "a named store of objects", and the design says "object store" and "Object storage" (lines 246, 251) for the S3-style thing while "the store" holds Objects. "Object store" literally reads as "the store of Objects".
- Recommendation: keep **Object**, which has the same meaning as in Kubernetes, and fix the other side. A bucket holds **files**. Say "bucket storage". "Object store" is already on Bucket's avoid list; the design does not follow it yet.
- Candidate if Object itself is renamed: **Record**, the definition's own word. "Declared record" and "observed record" read well. The cost is every ADR title and phrase built on "object".

**Kind: COLLIDES**

- Guessed: the type of an object. Matched.
- Collision: the glossary also says a Workload is "of one kind: Container, VM or Component" and defines Container as "the kind of workload". From the text it is not possible to tell whether Container is a Kind (a type in the store) or a variant of one Workload kind. The sample `workload("api", {...})` (line 169) suggests the second.
- Why it matters: an agent writes the wrong shape, and a reviewer cannot tell which kind's migration or policy applies.
- Candidates for the second sense: **form** ("a workload takes one of three forms"), or **workload type**.

**Export: COLLIDES**

- Guessed: making something reachable from another tenant or cluster. Matched.
- Collision: configuration is written in TypeScript, where `export` is a keyword that appears on the first line of every declaration (`export const api = workload(...)`, line 169). It has nothing to do with an Export. The design also says telemetry "is exported" (line 506).
- Why it matters: a reviewer scanning a config file sees `export` everywhere and either ignores real Exports or reads a TypeScript export as a cross-tenant grant.
- Candidates:
  - **Offer**: the design already says a platform team "offers a shared gateway by exporting it" (line 453).
  - **Permit**: plain, but closer to access roles. "Grant" is taken by role grants; "Share" is on the avoid list.

**Queue: COLLIDES**

- Guessed: a waiting line for jobs. Matched. Second guess: a message queue.
- Collision: the design uses both. "Queue depth is known because the queue is a declared dependency" (line 357) is a message queue, and "queues" appear in the list of things that run on top (line 529). The glossary entry has no Avoid list.
- Candidates:
  - **Job queue**, always qualified.
  - **Backlog**: plain, and has no messaging meaning.

**Attestation: MISLEADING**

- Guessed: cryptographic proof that a node booted what it should (TPM remote attestation).
- Means: a cluster's signed statement that it has run a given bundle healthily.
- Why it matters: the design has real boot attestation too, unnamed, right beside security chips: "the machine also proves what software it booted" (line 281). Readers attach the word to that. "Policy requires an attestation" reads as "nodes must prove their boot state" when it means "another cluster must have run this bundle".
- Candidates:
  - **Endorsement**: a cluster endorses a bundle. Plain English.
  - **Run record**: says what is being stated. Clashes if Object is renamed to Record.

**Ephemeral node: MISLEADING**

- Guessed: a short-lived node that is thrown away (spot, autoscaled).
- Means: a node that comes and goes, is "away, not failed" when gone, keeps its cache and carries on when it returns. A developer laptop is the first example.
- Why it matters: "ephemeral" says short-lived and discarded, which is also its Kubernetes meaning (ephemeral storage, ephemeral containers). A laptop that has been in the cluster for two years is not ephemeral. Readers assume its cache and identity are wiped on leaving, or that these nodes are autoscaler throwaways.
- Candidates:
  - **Part-time node**: present some of the time, and absence is normal.
  - **Roaming node**: fits laptops, fits spot machines less well.
  - "Intermittent" is the accurate adjective and is on the avoid list.

**View: VAGUE**

- Guessed: a saved query or projection over objects, like a database view; or the read-only permission (`view` role in Kubernetes).
- Means: the combined reading of one declared object: its declaration, the controllers' decisions and the current observations. It is the default read.
- Why it matters: "view" alone does not say "combined" or "of one object". It suggests something users define, many of them.
- Candidates:
  - **Combined view**: the research note already uses this name.
  - **Full view**.

**Policy: VAGUE**

- Guessed: a rule that allows or denies something; the word does not say what.
- Means: a rule attached to a tenant that a changeset must satisfy, evaluated during plan.
- Why it matters: the design uses "policy" for at least four other things: identity policy on network requests (lines 260, 370), a source's apply-or-wait setting (line 394), autoscaling bounds on a workload (line 356), and history retention (line 84). A reader cannot tell which are Policy objects.
- Candidates:
  - **Change rule**: says what it gates.
  - **Tenant rule**: says where it lives.
  - Either way, call the other four "setting" or "network rule".

**Source: VAGUE**

- Guessed: where configuration comes from, such as a Git repository. Roughly matched.
- Why it is still a problem: the word does four jobs. It is the Source object (repository and ref), a type of actor ("a person, a source or a controller"), source code ("the line of the source that declared the object", line 163), and plain English in the glossary's own Machine provider definition ("the source of machines"). "An object owned by a source" cannot be read without the glossary.
- Candidates:
  - **Git source**, always qualified.
  - **Git feed**.

### Low severity

**Writer: MISLEADING**

- Guessed: an actor with write permission, one of possibly several.
- Means: the one actor allowed to change a given object.
- Why it matters: `writer` reads like a role in an access list, so a reviewer expects a second writer can be added. Line 102 also uses "each writer" for any client that writes objects of a kind. Ownership words appear beside it ("owned by a source", "theirs alone") while a Tenant "owns objects".
- Candidates:
  - **Sole writer**: puts the exclusivity in the name.
  - **Author**: one per object, plain. It suggests who created the object more than who may change it.

**Secret: COLLIDES**

- Guessed: a stored sensitive value.
- Means: an object recording that a value exists; the value lives outside the store. The design adds a third sense: "Secret as a type", a marking on a field so plans and history hide it (line 128).
- Why it matters: a reader expects to find the value in the object, or confuses a `Ref<Secret>` with a field marked secret.
- Candidates: keep **Secret** for the object; write **secret value** for the value; name the field marking **Hidden** or **Sensitive**.

**Instance: COLLIDES**

- Guessed: one running copy of a workload. Matched. Second guess: a cloud VM.
- Collision: the glossary's own Ephemeral node entry says "a spot instance", meaning a cloud VM, which in this vocabulary is a Machine. Machine providers are clouds, where "instance" and "instance type" are the standard words.
- Recommendation: keep **Instance** and never use it for cloud VMs ("spot machine").
- Candidate if renamed: **Copy**, the definition's own word. It reads oddly for a VM, which is always exactly one.

**VM: COLLIDES**

- Guessed: a virtual machine run as a workload. Matched.
- Collision: three things carry the name. VM is a workload form; MicroVM is the isolation class around a Container's instance; and a Machine may be "virtual" (line 274, "starting with virtual machines", means Machines).
- Recommendation: keep **VM** for the workload form and never write "virtual machine" for a Machine ("cloud machine").
- Candidate if renamed: **Full VM**, which contrasts directly with MicroVM.

**Pairing: COLLIDES** (with Peering)

- Guessed: a one-time handshake that joins a machine to the cluster. Matched.
- Collision: Pairing (admit one machine by a short code) and Peering (two clusters trust each other) differ by one vowel and are both about joining things in trust. Easy to mistype, mishear, or for an agent to swap.
- Candidates:
  - Rename Pairing to **Adoption**: admitting a machine that someone added by hand.
  - Or rename Peering to **Trust link**.

**Machine provider: COLLIDES**

- Guessed: a plugin that creates and deletes machines through a cloud API.
- Means, per the glossary: "a cloud account, or a pool of bare-metal hardware", which is a configured thing. Per Provider and line 358 it is an implementation, "a controller module".
- Why it matters: "add a machine provider" can mean install new code or add a second cloud account.
- Candidates: keep **Machine provider** for the implementation and name the configured account or hardware pool a **Machine pool** (the definition already says "pool") or **Machine supply**.

## Known issues: assessment

- **Container**: see above. Keep Container for the workload form; inner parts are "main" and "helpers".
- **Component**: see above. WASM module.
- **Object versus bucket objects**: see above. Keep Object; buckets hold files.
- **Machine and Node: both are needed.**
  - A machine exists with no node: requested from a provider, powered off, or waiting to be admitted. The scheduler creates machine objects before any node exists (line 279), and node count can reach zero (line 358).
  - A machine that runs only the control plane is not a node (line 420).
  - The split matches Cluster API usage with the same meaning, so nothing is shifted.
  - What needs fixing is usage, not the names. A rule that holds: **Machine** is the computer and its supply, power and cost; **Node** is that computer's membership in the cluster as a place instances run. One machine has at most one node.
  - Line 298 uses both words for one thing: "Declarative machine configuration. A node's configuration is an object".

## Unclear relationships from names alone

- **Machine / Node**: the same thing at two stages, or two things? Two stages, plus a role (see above).
- **Declared object / Observed object / (decision)**: the View is made of declarations, decisions and observations, but only two have glossary terms. A controller's decision object (the scheduler's placement, the autoscaler's count) is not clearly declared or observed. A third term, **Decision**, is missing.
- **Changeset / Plan / Outcome / Bundle**: the names do not show the order (changeset, then plan, then apply, then outcome). In Terraform the "plan" is the proposed change; in CloudFormation a "change set" is the preview. Bundle and Changeset both sound like "a set of changes packed together"; a bundle carries artifacts and configuration, and it is not stated whether it contains or produces a changeset.
- **Workload / Job**: Job reads like a fourth form beside Container, VM and Component (it is a Kind in Kubernetes). It is a lifecycle that any form may have.
- **VM / MicroVM / virtual Machine**: covered under VM.
- **Managed or Hosted / Sealed or Unsealed / Ephemeral**: three independent properties of a node, all phrased "adjective node". Names alone do not show they are independent, or that a node has one value on each.
- **Peering / Export / Route**: three ways across a boundary. Names alone do not show that Peering gives trust only and an Export is still needed, or that Route is for traffic from outside while Export is for references.
- **Secret / Issued credential**: stored versus minted is clear after reading, less so from names. "Lease" is on Issued credential's avoid list while Lease is its own term for something unrelated.
- **Actor / Writer / Source / Controller**: Writer is a role an actor holds on one object; Source is both an object and an actor.
- **Approval / Pairing**: an Approval is consent *to* a changeset; approving a pairing code *is* a changeset (line 280).
- **Shared volume / Shared device**: "many mount it at once" versus "divided among several".
- **Kind / class / mode / audience / behavior / form**: six words for "one of a closed set". "Class" is used consistently for four of them (priority, isolation, volume, device). Node "mode" and the workload "kind" are the odd ones out.

## Definitions that use another glossary term in a different sense

- **Tenant**: "A node in a tree". Node is a glossary term.
- **Node**: "booted the cluster's operating system". A hosted node runs a stock Linux, so the definition excludes it.
- **Ephemeral node**: "a spot instance". Instance is a glossary term; this is a Machine.
- **Pinned volume**: "a raw device". Device is a glossary term for GPUs and similar.
- **Machine provider**: "The source of machines". Source is a glossary term.
- **Bucket**: "a named store of objects". Both "store" and "object" are taken.
- **Helper**: "A container inside an instance".
- **Route audience "Members"**: members of what? The cold guess was the tenant; it means people and clients on the cluster's mesh with the right role. "Internal" says that more directly.
- Design line 146 uses two avoided words in one sentence: "service `api`" (Service) and "compile" (Compiler) for what the glossary calls a Derivation.

## Not assessed

- **Outcome, Diagnosis, Warning** are in the glossary but were not in the list of names, so there is no cold guess for them.
- The cold guesses for Container, Component, Bucket and Machine/Node were primed by the brief, which described those issues in advance. The appendix marks where.
- Whether Container, VM and Component are Kinds in the store or variants of one Workload kind. The answer decides how the Kind finding is fixed.
- Which technology backs the Sandbox class (an open question in the design). "Shared-kernel" fits only if it shares the node's kernel.
- `docs/design.md` was skimmed by search, not read in full, and only ADRs 0003, 0013, 0014 and 0016 were searched. Usage elsewhere may add or remove collisions.
- One reader's guesses. A reader without a Kubernetes background would guess differently for Kind, Label, Lease and Gang.

## Appendix: Step 1 guesses (written before reading any definition)

Each line is what I would assume the term means in a cluster orchestrator with no definition in front of me, plus the Kubernetes or common infrastructure meaning where there is one.

The task brief told me four things in advance (Container is both a workload kind and the inner part of an instance; Component is a WASM module; Bucket stores S3-style objects; Machine and Node may overlap). Where that leaked into a guess I say so and give the guess I would have made without it.

| Term | Cold guess | Kubernetes / common usage |
|---|---|---|
| Object | Any stored record in the cluster's API/store. | K8s: same (API object). Also an S3 object (a blob in a bucket). |
| Kind | The type or schema of an object. | K8s: same. Also `kind`, the Kubernetes-in-Docker tool. |
| Declared object | An object a person or agent wrote: desired state. | K8s: roughly `spec`. |
| Observed object | An object the system writes to report what actually exists: actual state. | K8s: roughly `status`, but as a whole object rather than a field. |
| Reference | A pointer from one object to another by name or ID. | K8s: ownerReference, secretKeyRef, etc. |
| View | A read-only projection or saved query over objects, like a database view. Possibly a permission scope ("view" role). | K8s: the `view` ClusterRole (read-only access). |
| Derivation | A rule that computes one object from others. Second guess: a build recipe. | Nix: a derivation is a build recipe. No K8s meaning. |
| Controller | A loop that watches objects and acts to make reality match them. | K8s: same. |
| Secret | A stored sensitive value (password, key, token) that workloads consume. | K8s: same, a stored object. |
| Issued credential | A short-lived credential the cluster mints for a workload or person (token, certificate), as opposed to a stored secret. | Vault dynamic secrets, SPIFFE SVIDs, K8s projected service account tokens. |
| Policy | A rule that allows or denies something. Which something (access, network, admission, placement) is not clear from the word. | K8s: NetworkPolicy, admission policy, PodSecurity; IAM policy. |
| Label | A key/value tag on an object, used to select groups of objects. | K8s: same. |
| Actor | An identity that does things: a person, an agent, or a service. Second guess: an actor-model unit of compute. | Audit logs: "actor". Actor model (Erlang, Akka, Ray, Dapr actors). |
| Writer | An actor with write permission. Second guess: the owner of a field or object (who last wrote it). | K8s: field manager in server-side apply. RBAC roles named reader/writer. |
| Migration | Moving a running workload or VM from one node to another. Second guess: a schema or data version upgrade. | Live migration (VMs); database/schema migration. |
| Cluster | A set of nodes under one control plane. | K8s: same. |
| Peering | Connecting two clusters so they can reach or trust each other. | VPC peering, BGP peering. |
| Attestation | Cryptographic proof that a node (or workload) is what it claims to be and booted what it should. Second guess: a signed supply-chain statement about an image. | TPM/remote attestation; SLSA/in-toto attestations. |
| Tenant | An isolated team or customer inside a cluster; the ownership and isolation boundary. | Common multi-tenancy usage; K8s approximates with namespaces. |
| Export | Making something (a service) reachable from another tenant or cluster. Second guess: dumping data or config out of the cluster. | K8s MCS ServiceExport; "export" as data dump. |
| Workload | A user-defined application the cluster runs. | K8s: umbrella for Deployment, StatefulSet, Job, etc. |
| Helper | A secondary process running beside the main one (a sidecar). Second guess: a utility function or template helper. | Helm `_helpers.tpl`. |
| Priority class | A scheduling and preemption tier. | K8s: PriorityClass, same. |
| Isolation class (MicroVM, Sandbox) | How strongly an instance is walled off from the host. MicroVM = Firecracker-style small VM. Sandbox = gVisor-style user-space kernel. | K8s: RuntimeClass. "Pod sandbox" in CRI means the pod's shared environment. In agent tooling a "sandbox" is a disposable execution environment. |
| Change effect (live, restart, replace) | What changing a field does to running instances: applied in place, process restarted, or instance recreated. | No direct K8s term; Terraform "forces replacement". |
| Rollout | Gradual replacement of an old version of a workload by a new one. | K8s: same (`kubectl rollout`), Argo Rollouts. |
| Job | A workload that runs to completion. | K8s: same. |
| Gang | A group of instances that must be scheduled all together or not at all. | Gang scheduling (Volcano, Kueue, Slurm). |
| Queue | A waiting line for jobs, with quota and ordering. Second guess: a message queue. | Kueue, Slurm, YARN queues; SQS/RabbitMQ. |
| Instance | One running copy of a workload (a replica). Second guess: a cloud VM. | Cloud: EC2 "instance" is a VM. |
| Container | An OCI container: an isolated process tree from an image. (Brief told me it is also a workload kind; cold, I would only have guessed the process.) | K8s: one container inside a pod. |
| VM | A virtual machine run as a workload. Second guess: the VM a node runs on. | KubeVirt VM; cloud VM. |
| Component | A part of the control plane (scheduler, API server). Second guess: a part of an application. (Brief told me it is a WASM module; cold, I would not have guessed that.) | K8s: "control plane components". WASM Component Model. |
| Route (audiences: Members, Authenticated, Public) | A rule that exposes a workload over HTTP at a hostname/path. Audiences say who may reach it: tenant members, any logged-in user, anyone. | OpenShift Route, Gateway API HTTPRoute. Also a network routing-table entry. |
| Cut-off behavior (Stay, Replace after lease, Replace now) | What happens to instances when their node loses contact with the control plane: keep running, replace after a timeout, replace immediately. Second guess: what happens at a deadline or quota limit. | K8s: node `unreachable` taint and eviction timeout. |
| Lease | A time-limited claim that must be renewed or it lapses. | K8s: Lease (node heartbeat, leader election). DHCP lease. |
| Objective | A target the system tries to hold, such as latency or availability (an SLO). Second guess: what the scheduler optimizes for. | SLO; optimization objective. |
| Volume | Storage attached to an instance. | K8s: same, though K8s volumes also include config and scratch space. |
| Portable volume | A volume that can follow its instance to another node (network-attached). Second guess: movable between clusters. | K8s: network-backed PV. |
| Pinned volume | A volume tied to one node (local disk). | K8s: local PV with node affinity. |
| Shared volume | A volume many instances can mount at once. | K8s: ReadWriteMany. |
| Bucket | An S3-style object storage bucket. | S3, GCS. |
| Artifact | A built output: an image, a WASM module, a package. Second guess: files a job produces. | OCI artifact; CI artifacts. |
| Machine | A physical or virtual computer, before or apart from its role in the cluster. | Cluster API: Machine is the infrastructure record that becomes a Node. |
| Node | A machine that has joined the cluster and runs workloads. | K8s: same. |
| Managed node | A node whose OS and lifecycle the cluster (or a provider) looks after for you. | EKS managed node groups. |
| Hosted node | Unclear. A node run on someone else's infrastructure? A node that is itself a guest inside something? Hard to tell apart from "managed". | "Hosted control plane" (HyperShift): runs elsewhere, operated for you. |
| Sealed node | A locked-down node: immutable OS, no shell, possibly attested. Second guess (Vault sense): locked and unusable until unsealed. | Vault: sealed = cannot serve until unsealed. TPM sealing. Talos-style immutable nodes. |
| Unsealed node | A node an admin can log into and change. Second guess (Vault sense): unlocked and ready for service, i.e. the healthy state. | Vault: unsealed = operational. |
| Pairing | A one-time handshake that joins a node or device to a cluster. Second guess: linking two clusters. | Bluetooth pairing; `kubeadm join`. |
| Device (Dedicated, Shared) | A hardware accelerator such as a GPU. Dedicated = one instance owns it; Shared = sliced among several. Second guess: an edge or personal device joined to the cluster. | K8s: DRA devices, device plugins. MDM: "device" = laptop/phone. |
| Ephemeral node | A short-lived node (spot, autoscaled, torn down after use). | ZooKeeper ephemeral znode; spot/preemptible instances. K8s "ephemeral containers", "ephemeral storage". |
| Provider | A plugin that connects the cluster to some outside system. Which system is not clear from the word. | Terraform provider; K8s cloud provider; identity provider. |
| Machine provider | A plugin that creates and deletes machines through a cloud or hypervisor API. | Cluster API infrastructure provider. |
| Changeset | A group of changes submitted and applied together. | CloudFormation change set (a preview of changes); Changesets (npm release tool). |
| Plan | A preview of what a change would do before it is applied. Second guess: a placement plan from the scheduler; a pricing tier. | `terraform plan`. |
| Revision | An immutable numbered version of an object or workload config. | Knative Revision, Deployment revision, Helm revision. |
| Source | Where configuration comes from, such as a git repository. Second guess: where an image or data comes from; an event source. | Flux Source; Argo CD "source". |
| Approval | A person's sign-off on a change before it takes effect. | PR approval; CI manual approval gates. |
| Bundle | A packaged set of objects shipped and installed together. Second guess: a set of CA certificates. | OLM bundle; Helm chart (loosely); trust bundle. |
