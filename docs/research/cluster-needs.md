# What a cluster needs: the design's coverage

Compiled on 2026-12-12. This note lists what an operator needs from a cluster, one row for each need, and says how far the design covers it and whether the first build shows it. The aim is one list to choose from when deciding what to build, so that a need is left out on purpose and not by oversight. It decides nothing.

Sourcing:

- **The needs** come from three places: the sections of [design.md](../design.md); what one home cluster went through ([operating-a-small-cluster.md](operating-a-small-cluster.md), cited as S and a section number); and what one shared platform went through ([operating-a-shared-platform.md](operating-a-shared-platform.md), cited as P and a section number). A need with no citation is this note's own, from general knowledge of running Kubernetes, and is inference.
- **The design's cover** is read from `design.md`, in full, on 2026-12-12, and from a search of the ADRs and the glossary. The other research notes were not read: a need covered only there is marked by what `design.md` says of it.
- **The first build's state** is what `design.md`, [build-plan.md](../build-plan.md) and the home cluster plan's build logs say of release 8. No script was run.

## How to read it

**Design:**

- **Decided**: `design.md` says what happens, and an ADR records it.
- **Outline**: `design.md` says what happens in a few lines, and no ADR records the rules.
- **Recommended**: a research note's answer, listed in `design.md` as recommended and not decided.
- **Open**: listed under [Open questions](../design.md#open-questions).
- **Absent**: not in `design.md`, the ADRs or the glossary.
- **Out**: left out on purpose, and the design says so.

**First build:** built, part or no. A dash means the row is not something to build.

## Summary

- **The store and the model are decided and largely built.** All 14 needs there are decided, and 10 are built or part built.
- **Six sections of `design.md` cite no ADR:** Rollouts, Policy, Buckets, Artifacts, Labels and Delivery from Git. Scheduling, Devices and Observability cite one each, for a single point. These are where the outlines are.
- **Twenty-two needs are absent.** They fall in six groups:
  - data protection: a backup of a volume, a volume that grows, encryption at rest
  - the supply of images: a registry credential, rules on where an image comes from, a node's image cache, a limit on an instance's root filesystem
  - the seam with a cloud: resources beside the cluster, a workload's identity toward a cloud, a machine that cannot be had
  - what software asks of the platform: members with stable names, a workload that calls the API, what a package may ask of a tenant, an application's own OIDC client, a limit on planned moves, kernel settings
  - an enterprise network: an inspecting proxy with its trust roots, a stable outbound address
  - evidence: a record of reads and refusals, validated cryptographic modules, an agent a site requires on every node, clocks kept in step
- **The depth of the design follows what was built.** The state store has pages and the supply of images has two sentences. That is the order of the build, not the order of what a cluster needs.

## The store and the API

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| A change to several objects that commits whole or not at all | Decided | [State store](../design.md#state-store), [ADR 0027](../adr/0027-admission-and-idempotent-requests.md) | Built, within one tenant | P1, P2 |
| A plan with the exact diff, and an approval bound to it | Decided | [ADR 0027](../adr/0027-admission-and-idempotent-requests.md) | Built | P1 |
| References the store checks; a list of what refers to an object | Decided | [ADR 0008](../adr/0008-identity-references-and-deletion.md) | Part: a decision names its node as text | P1, P5 |
| One writer per object | Decided | [ADR 0004](../adr/0004-one-writer-per-object.md) | Built | P1, P5 |
| History, reads as of a past time, a diff between two points | Decided | [ADR 0002](../adr/0002-one-revision-per-kind.md), [ADR 0012](../adr/0012-sql-over-a-logical-schema.md) | Part: one object or one kind, no query language | P9 |
| A tenant rolled back to an earlier time | Decided | [What this enables](../design.md#what-this-enables) | No | — |
| Queries across objects | Decided; where they read is open | [ADR 0012](../adr/0012-sql-over-a-logical-schema.md) | No: cut from stage 3 | — |
| Watches | Decided; details recommended | [ADR 0028](../adr/0028-evidence-outcomes-and-watches.md) | No: cut from stage 3 | — |
| An outcome for each change, and declared diagnoses | Decided | [ADR 0017](../adr/0017-diagnoses-are-declared.md), [ADR 0028](../adr/0028-evidence-outcomes-and-watches.md) | Built | S9, P5 |
| Why something has not happened | Decided | [ADR 0030](../adr/0030-controllers-run-on-declared-reads-and-due-times.md) | Part: six of nine controllers, a root token only | S9, P3 |
| What would happen if a node were lost | Decided | [ADR 0030](../adr/0030-controllers-run-on-declared-reads-and-due-times.md) | Built: a node silent or rebooted | P2 |
| A tenant's own kinds, with migrations | Decided | [ADR 0001](../adr/0001-kinds-are-objects.md), [ADR 0002](../adr/0002-one-revision-per-kind.md) | Part: one migration, one entry | — |
| Extensions as sandboxed modules | Decided in outline; where tenant code runs is open | [Controllers](../design.md#controllers), [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md) | No | P11 |
| A share of the control plane for each tenant | Decided | [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md) | Part: write budgets; reads have no share | S6 |

## Authoring and delivery

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| A typed authoring language with layers for each environment | Decided | [ADR 0016](../adr/0016-typescript-as-the-authoring-language.md) | Built | P1 |
| Delivery from a repository | Outline; details recommended | [Delivery from Git](../design.md#delivery-from-git) | No | P1, P4 |
| Removing what a source no longer declares | Recommended | [Recommended by research](../design.md#recommended-by-research-not-decided), Sources | No | P1 |
| A third party's software as a package with options | Open | [ADR 0016](../adr/0016-typescript-as-the-authoring-language.md), Open | No | P4 |
| What a package may ask of a tenant: compute, secrets, routes, a database | Absent | — | No | P4 |
| Promotion from one cluster to another | Decided | [ADR 0005](../adr/0005-no-hub-above-clusters.md) | No | P3 |
| A rehearsal on a copy of real state | Decided | [ADR 0021](../adr/0021-nested-clusters.md) | No | P3 |
| Import of Kubernetes configuration | Decided; details recommended | [ADR 0007](../adr/0007-import-only-compatibility.md) | No | P4 |
| Software built on the Kubernetes API | Out | [ADR 0007](../adr/0007-import-only-compatibility.md) | — | P11 |

## Workloads

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| An image run isolated, as a stated user, with no added privilege | Decided | [ADR 0013](../adr/0013-isolation-classes.md) | Part: the Sandbox class; the rule against root is in ADR 0013, and the first build does not yet enforce it | P9 |
| A separate kernel per instance; long-lived virtual machines; WASM modules | Decided | [ADR 0013](../adr/0013-isolation-classes.md) | No | — |
| Configuration files as part of a workload | Decided | [Workload unit](../design.md#workload-unit) | Built: release 8 | — |
| One readiness check, and a restart with backoff | Decided | [Workload unit](../design.md#workload-unit), [ADR 0028](../adr/0028-evidence-outcomes-and-watches.md) | Built | P5 |
| A job that runs to completion; a job on a schedule | Outline; behaviour under a cut-off recommended | [Scheduling](../design.md#scheduling) | Part: a job that exits 0 is done; no schedule | P4 |
| A step before the main process; an order between workloads | Outline: helpers have a start order, a job runs "after those" | [Workload unit](../design.md#workload-unit) | No | P4, P5 |
| More than one instance, and how a rollout replaces them | Outline: two paragraphs, no batch size | [Rollouts](../design.md#rollouts) | No | — |
| A rollout held at the last good revision | Outline | [Rollouts](../design.md#rollouts) | No | — |
| A limit on how many instances a planned move stops at once | Absent, except for a volume's last current copy | [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) | No | S7, P2 |
| Members with stable names and a volume each, for clustered software | Absent | — | No | P11 |
| A workload that starts other workloads | Outline: one sentence on a job interface | [Scheduling](../design.md#scheduling), [ADR 0007](../adr/0007-import-only-compatibility.md) | No | P11 |
| A shell, a command or a forwarded port in an instance | Decided | [Data model and API](../design.md#data-model-and-api) | No | P10 |
| A look inside an image that has no shell | Outline: a fork, and a shell in the fork | [Data model and API](../design.md#data-model-and-api) | No | — |
| Scale to zero, and a wake on the first connection | Decided | [ADR 0013](../adr/0013-isolation-classes.md), [ADR 0023](../adr/0023-networking.md) | No | P3 |
| Scaling of count and size | Outline | [Autoscaling](../design.md#autoscaling) | No | P4 |
| CPU and memory as one stated number each | Outline | [Scheduling](../design.md#scheduling) | Built: memory by cgroup | P4 |
| A limit on an instance's root filesystem and scratch space | Absent: "Nothing limits" it | [Workload unit](../design.md#workload-unit) | No | P3 |
| Kernel settings, huge pages and pinned CPUs | Absent; the Sandbox class allows no kernel parameters | [ADR 0013](../adr/0013-isolation-classes.md) | No | — |

## Volumes and data

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| A volume on one node | Decided | [ADR 0006](../adr/0006-volume-classes.md) | Built | — |
| A volume that is replicated, moves and is fenced | Decided; several choices open | [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) | No | P2 |
| A volume many instances attach | Decided | [ADR 0006](../adr/0006-volume-classes.md) | No: one experiment | P2 |
| Snapshot, clone and fork | Decided | [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) | No | P4 |
| A lost volume never replaced silently | Decided | [ADR 0006](../adr/0006-volume-classes.md) | Built | P2 |
| A backup of a volume or database: schedule, target, a diagnosis when stale | Absent | — | No: a workload's own dumps | S8, P2 |
| A backup that leaves the machine | Open | [Still open](../design.md#still-open) | No | S8 |
| A restore with the writers held | Decided | [Workload unit](../design.md#workload-unit) | Built, as a script | P4 |
| A volume that grows | Absent | — | No | P3 |
| Encryption of volumes at rest | Absent | — | No | — |
| Buckets | Outline: four points | [Buckets](../design.md#buckets) | No | P10 |
| A database for a tenant, with a login issued to each instance | Out for the database; open for the login | [What is built in](../design.md#what-is-built-in), [Still open](../design.md#still-open) | No | P2, P4 |

## Network

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| An address for each instance, with no address planning | Decided | [ADR 0023](../adr/0023-networking.md) | Built, on one node | P10 |
| Encryption between nodes | Decided; the transport is open | [ADR 0024](../adr/0024-mesh-transport.md) | No | — |
| A workload reaches only what it declares | Decided | [ADR 0023](../adr/0023-networking.md) | Built: L4 rules, one node | P6, P7 |
| Request metrics, retries and rules for HTTP | Decided | [ADR 0023](../adr/0023-networking.md) | No | — |
| Declared outbound destinations, listed in the plan | Decided | [ADR 0023](../adr/0023-networking.md) | Built: TCP, IPv4 destinations | P7, P8 |
| Outbound through a proxy that inspects TLS; extra trust roots | Absent | — | No | P8 |
| A stable outbound address, for an allow list elsewhere | Absent | — | No | — |
| Software that speaks only IPv4 | Open | [ADR 0023](../adr/0023-networking.md) | Part | — |
| A workload on a network outside the cluster; a VPN exit | Decided | [ADR 0023](../adr/0023-networking.md) | No: two experiments | — |
| Calls between clusters | Decided | [ADR 0005](../adr/0005-no-hub-above-clusters.md) | No | — |

## The edge

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| Routes for HTTP and raw ports | Decided | [ADR 0025](../adr/0025-sign-in-and-route-reach.md), [ADR 0026](../adr/0026-gateway-classes.md) | Part: HTTP on one node | P5 |
| A certificate for each route, unasked | Decided | [ADR 0025](../adr/0025-sign-in-and-route-reach.md) | Built: DNS challenge | — |
| DNS records the cluster writes and owns | Decided | [Gateway](../design.md#gateway) | Built: dynamic update only | — |
| Sign-in at the gateway | Decided; the first build's choices are not | [ADR 0025](../adr/0025-sign-in-and-route-reach.md) | Part: a test provider, no browser | P6 |
| An application that keeps its own OIDC client | Absent | — | No | P6 |
| A private name that resolves inside and outside | Open | [ADR 0025](../adr/0025-sign-in-and-route-reach.md) | No | P6 |
| A gateway that survives a node, and a restart that drops no connection | Outline: classes and "an announced address" | [ADR 0026](../adr/0026-gateway-classes.md) | No: a restart ends every connection | — |
| Request limits and the caller's address at the gateway | Outline: "per-route rules" | [Gateway](../design.md#gateway) | No | P5 |

## Identity, access and secrets

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| People sign in to the cluster | Decided; bootstrap and recovery recommended | [ADR 0025](../adr/0025-sign-in-and-route-reach.md) | Part: tokens in a file | P10 |
| Roles on tenants; an agent acting for a person | Recommended | [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md), Open | No: two roles, on the root | P4, P9 |
| An identity provider's groups as grants | Outline: "a group is never a writer" | [Data model and API](../design.md#data-model-and-api) | No | P6 |
| A second person's approval | Decided | [ADR 0027](../adr/0027-admission-and-idempotent-requests.md) | Built | P4 |
| A removed grant ends what it opened | Decided | [Access](../design.md#access) | Built: tokens | P6 |
| An identity for each workload, inside the cluster | Decided | [ADR 0023](../adr/0023-networking.md) | No | P6 |
| A workload's identity toward a cloud or another verifier | Absent | — | No | P10 |
| A workload that calls the cluster's own API | Absent: an actor is a person, an agent, a source, a node or a controller | — | No | P11 |
| Secrets with versions, delivery and a recorded reveal | Decided | [ADR 0029](../adr/0029-secrets.md) | Built: the default provider | P4 |
| A secret store outside the cluster | Decided as a provider; staging recommended | [ADR 0029](../adr/0029-secrets.md) | No | — |
| Issued credentials, expiry and reminders | Open | [Still open](../design.md#still-open) | No | P2 |
| A registry credential | Absent: one mention, in an example | — | No | P4, P8 |
| Rules checked at plan time | Outline: five points | [Policy](../design.md#policy) | No | P4, P7 |
| Rules on where an image comes from and what signed it | Absent | — | No | P8 |

## Nodes and capacity

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| A machine joins with a key it made | Decided | [ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md) | Part: a bearer token that can be used again | — |
| A managed image, and an upgrade as one planned change | Decided | [ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md), [ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md) | No | S7, P1 |
| An agent upgrade on a self-managed node | Recommended | [Recommended by research](../design.md#recommended-by-research-not-decided) | No | — |
| A drain that moves instances | Decided | [ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md) | Part: a stop at shutdown, nothing moves | S7, P2 |
| Machines made and removed for demand | Outline; the provider's operations recommended | [Autoscaling](../design.md#autoscaling) | No | P1, P3 |
| A machine that cannot be had: a diagnosis, another type, a reservation | Absent | — | No | P3 |
| A scheduler: fit, priority, preemption, queues, gangs | Outline | [Scheduling](../design.md#scheduling) | No: the node with the smallest name | S7 |
| Devices such as GPUs | Outline | [Devices](../design.md#devices), [ADR 0013](../adr/0013-isolation-classes.md) | No: the experiment has not run | P3 |
| Machines dedicated to a tenant | Decided | [Tenancy](../design.md#tenancy), [ADR 0021](../adr/0021-nested-clusters.md) | No | P3, P4 |
| An agent a site requires on every node | Absent: the platform's own plumbing is in the node agent, and nothing else runs on a node | [ADR 0013](../adr/0013-isolation-classes.md) | No | P9 |
| A node's disk: the image cache's size and clean-up, a full disk | Absent, except a thin pool's limits | [Volumes](../design.md#volumes) | No | P3 |
| Clocks kept in step | Absent; safety "does not depend on node clocks" | [When the control plane is unreachable](../design.md#when-the-control-plane-is-unreachable) | — | — |

## Tenancy and cost

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| A tree of tenants, with four levels of separation | Decided | [ADR 0021](../adr/0021-nested-clusters.md), [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md) | Part: the tree; no grant below the root | P4 |
| A quota on compute, refused at plan time | Decided; when it is charged is open | [ADR 0027](../adr/0027-admission-and-idempotent-requests.md) | No | P4 |
| Usage charged to a tenant | Decided | [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md) | Part: bytes of log only | — |
| Cost: prices, the cost of idle capacity, a ceiling | Outline: a cost ceiling is named | [Autoscaling](../design.md#autoscaling), [Tenancy](../design.md#tenancy) | No | P3 |
| A tenant reads its own output, explain and what-if | Recommended, with roles | [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md), Open | No: a root token only | P9 |

## Seeing what happens

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| An instance's output | Decided | [ADR 0028](../adr/0028-evidence-outcomes-and-watches.md) | Built: from the node, three ended generations | P9 |
| Metrics and traces, and a recent window joined to history | Outline | [Observability](../design.md#observability) | No | P9 |
| Objectives that drive rollouts and scaling | Outline | [Observability](../design.md#observability) | No | — |
| Export to long-term storage | Decided as a provider | [What is built in](../design.md#what-is-built-in) | No | P9 |
| The control plane's own health, as diagnoses | Outline: `status` names a stopped change feed | [Controllers](../design.md#controllers) | Part | S10 |
| A diagnosis reaches a person | Out: "Dashboards and paging run on top" | [Observability](../design.md#observability) | — | S10, P2 |
| Who changed what, and why | Decided | [ADR 0004](../adr/0004-one-writer-per-object.md), [ADR 0030](../adr/0030-controllers-run-on-declared-reads-and-due-times.md) | Built | P9 |
| A record of reads and of refused requests, with export | Absent: "A rejection is not stored" | [ADR 0027](../adr/0027-admission-and-idempotent-requests.md) | No | P9 |
| A page for viewing an object and a plan | Outline, after the first build | [Observability](../design.md#observability) | No | — |

## The control plane itself

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| A backup of the store, and a restore that is held until a person lifts it | Decided | [The control plane itself](../design.md#the-control-plane-itself), [ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md) | Built, on one machine | S8 |
| More than one control-plane member | Decided; several questions open | [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md) | No | S5 |
| An upgrade in place, with a way back until finalize | Decided | [ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md) | Part: compatible changes; otherwise a raise on a fresh store | P1 |
| The version that runs, on record | Decided | [ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md) | Built | P1 |
| Instances keep serving while the control plane is away | Decided | [When the control plane is unreachable](../design.md#when-the-control-plane-is-unreachable) | Part | S5 |
| A way in when the API is down | Outline: one point | [The control plane itself](../design.md#the-control-plane-itself) | No | S5, P10 |
| Limits met at plan time, never at the next start | Decided | [ADR 0022](../adr/0022-control-plane-quota-and-authorization.md) | Part | S6 |
| The smallest machine a member runs on | Open | [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md) | Part: sized, on one drive | S1 |

## Supply chain, compliance and the cloud

| Need | Design | Where | First build | Evidence |
|---|---|---|---|---|
| The cluster as its own registry; a release as one hash | Outline: two sentences | [Artifacts](../design.md#artifacts) | No | P4, P8 |
| Transfer to a cluster with no network | Decided | [ADR 0005](../adr/0005-no-hub-above-clusters.md) | No | P8 |
| One baseline of algorithms, with a post-quantum exchange | Decided | [ADR 0018](../adr/0018-p384-and-ml-kem-1024-crypto-baseline.md) | Part: the node link and the API | — |
| Cryptographic modules validated by a standards body | Absent | — | — | P9 |
| A node that proves what it booted | Decided | [ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md) | No | — |
| A value removed from history | Recommended | [Recommended by research](../design.md#recommended-by-research-not-decided) | No | — |
| Cloud resources beside the cluster: file systems, access roles, endpoints | Absent; machines, buckets, DNS and secret stores are providers | [What is built in](../design.md#what-is-built-in) | No | P1, P10 |

## What the table says

- **Counted by row, the design decides about half.** Of 126 needs: 66 decided, 24 in outline, 5 recommended, 6 open, 22 absent and 3 out. A row with two words is counted by its first.
- **The first build shows 24 in whole and 21 in part.** None of the 24 is under nodes and capacity, tenancy and cost, or the supply chain.
- **The absent needs are cheap to state and dear to meet later only where they shape a kind.** Three of them do, and are the ones to settle on paper before the kinds they touch are fixed:
  - a backup as an object, which touches the volume kind and the plan of every change of class
  - a workload as an actor, which touches the actor kind and one writer per object
  - members with stable names, which touches what an instance's identity is
- **The rest can be layered on,** as the build path asks: registry credentials, trust roots, a record of reads, capacity that cannot be had.
- **Three needs are out on purpose:** software built on the Kubernetes API, a database for a tenant, and paging. The shared platform's work makes the cost of the first two concrete.

## Not verified

- **The counts are this note's own tally** of the rows above, made once.
- **"Absent" means not found by search** in `design.md`, the ADRs and the glossary on 2026-12-12. A research note or a plan under `experiments/first-build/plans` may cover a row marked absent; the home cluster plan does for a declared scratch directory, a pull credential and a route narrowed to groups.
- **"First build"** was not checked against the code or by a run.
- **The list of needs is not complete.** It has no row for Windows nodes, for machines of another CPU architecture in one cluster beyond a node's typed facts, or for a service that bills tenants.
