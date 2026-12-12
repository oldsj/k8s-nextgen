# The original prompt, answered by GPT-6.3-Astra

On 11 December 2026 the prompt in [origin.md](origin.md) was given, word for word, to GPT-6.3-Astra at xhigh effort, through the Codex command line. It ran in an empty folder, so it could not see this repository or the first answer. The answer is kept here word for word, with two changes to fit this page: its headings sit two levels lower, and a chart it drew as a local file is replaced by a note.

This is another model's reading of the same question, kept beside the first. It decides nothing: `design.md` and the ADRs are the decisions. [origin.md](origin.md) is still the north star. [origin-fable-max.md](origin-fable-max.md) is a second reading by the first answer's own model.

This file is not edited to match the design.

## The prompt

> think big. what could a completely greenfield, modern reimplementation of a kubenetes-like cluster orchestrator/ service runner thing / compute generalizer  look like. and what are cool features that would be possible or more easy to implement if we could compared to k8s

## The answer

I think there's room for something **fundamentally more ambitious than a better Kubernetes.**

I'd want a distributed operating system where all the compute I have access to behaves like one computer. My laptop, a couple of mini PCs, a NAS, a GPU workstation, a rented bare-metal server, and some ephemeral cloud capacity.

And I'd want to be able to do things like this.

```console
$ compute what-if shutdown server-03
$ compute fork production --ttl 4h
$ compute why photos is slow
$ compute lend laptop --until 8am
$ compute optimize --objective power
$ compute rewind infrastructure --to yesterday
$ compute survive --loss any-single-machine
$ compute run ./render --budget $5 --finish-by 6pm
```

I'd make those native operations.

The interesting question is what abstractions you'd need underneath to make all of that possible.

### 1. Rethink the fundamental primitives

Kubernetes inherited a lot of its design from the problem of running containers across a fleet of servers.

I'd start with five primitives.

| Primitive | Represents |
|---|---|
| **Work** | Something that needs to happen or remain available |
| **Resources** | Anything capable of satisfying a requirement |
| **State** | Persistent information with explicit durability and ownership rules |
| **Capabilities** | Permission to access a resource or perform an operation |
| **Intent** | Constraints, objectives and acceptable tradeoffs |

A container becomes one possible implementation of work.

A machine becomes one possible provider of resources.

A cluster becomes a collection of resources sharing some degree of trust and coordination. You might never need to explicitly create one.

Conceptually, the architecture would look something like this.

```mermaid
flowchart TD
    A[Applications and user intent] --> B[Versioned dependency graph]
    B --> C[Planner and simulator]
    C --> D[Execution and reconciliation]
    D --> E[Resource providers]

    E --> F[Containers and processes]
    E --> G[VMs and microVMs]
    E --> H[GPUs and accelerators]
    E --> I[Storage and databases]
    E --> J[Cloud and remote capacity]

    D --> K[Observations and event history]
    K --> C
```

The planner is where things get really interesting.

### 2. Describe outcomes instead of infrastructure

Imagine deploying a photo management application with a hypothetical configuration language like this.

```hcl
application "photos" {
  service "api" {
    run = "oci://photos-api"

    availability = 99.95%
    latency.p95  = 100ms
    survive      = loss(1, machine)

    expose = home.network
    access = [database, originals.read]
  }

  database "database" {
    engine     = postgres
    durability = synchronous(2)
    recovery   = within(60s)
    history    = 30d
  }

  dataset "originals" {
    location = home
    copies   = 3
    encrypt  = true
  }

  task "index" {
    run       = "oci://photo-indexer"
    input     = originals.changed
    finish_by = tomorrow(6am)

    prefer = [gpu, idle_cpu]
    allow = [home, trusted_laptops]
  }

  optimize = [reliability, power, cost]
}
```

The system figures out replica counts, placement, networking, storage, failover, resource reservations and scheduling.

You can override individual decisions when you care.

The key is that the system understands **why** the infrastructure exists. That gives it enough information to make decisions across resources that are currently managed independently.

Latency and availability would be measurable objectives, with explicit uncertainty. Hard constraints like data residency would be enforced independently.

### 3. Make scheduling a continuous optimization problem

This is probably where I'd invest the most engineering effort.

Instead of primarily asking where a workload fits, the scheduler could continuously evaluate the entire operating environment.

- What machines could we turn off?
- Would moving the computation closer to its data be cheaper?
- Can this batch job wait for cheaper electricity?
- Can we temporarily borrow capacity reserved for failover?
- Would adding memory to one machine eliminate the need for another machine?
- Can we finish this work before its deadline without waking the GPU server?

Consider a simplified example using hypothetical throughput figures. Try taking the GPU tower offline and lending the system a laptop.

*(The answer drew a chart here, as a file on the machine it ran on. It is not kept.)*

The scheduler knows the amount of remaining work, how quickly different machines can process it, when resources are available and what tradeoffs are permitted.

That's particularly interesting because it means **time becomes a schedulable resource.**

You could have workloads that reserve future capacity, opportunistically consume spare capacity, or trade execution speed for cost.

#### The inverse scheduler

Something else I'd absolutely want.

```console
$ compute optimize --survive loss-of-any-node

Current monthly cost      $182
Proposed monthly cost     $119

Changes
  Consolidate 14 services onto 3 machines
  Suspend 2 machines during low demand
  Relocate 180 GB of replicated state
  Reserve 6 GB for emergency failover

Remaining violation
  DNS depends on a single network switch
```

Or even better.

```console
$ compute what-hardware-should-i-buy --budget $500

Adding 64 GB RAM to server-02 satisfies
all outstanding placement constraints.

A new compute node is unnecessary.
```

Capacity planning becomes a native feature of the orchestrator.

### 4. Make the entire system branchable

This is the feature that would make me want to build it.

Imagine Git semantics for running infrastructure.

```console
$ compute fork production --name experiment
```

The system creates a logical branch of the running environment.

- Identical stateless services can be shared where isolation permits.
- Databases get copy-on-write snapshots.
- Object storage gets a writable overlay.
- Changed services run independently.
- External effects such as sending emails are redirected to test providers.
- Secrets and permissions are scoped to the branch.
- Unchanged components consume minimal additional resources.

Now you can do this.

```console
$ compute switch experiment
$ compute upgrade postgres@18
$ compute replay traffic --last 30m
$ compute compare production experiment
```

```text
                         Production    Experiment

API p99 latency             142ms          98ms
Peak memory                 3.2GB          2.8GB
Failed requests              0.1%          0.1%
Storage growth              12MB          410MB

Compatibility
  2 queries require migration
```

You could fork an entire application for every pull request, every debugging session, or every coding agent.

You could even branch **just the dependency subtree** that you're changing.

```console
$ compute fork production/api --include downstream
```

This requires storage providers that support snapshots, explicit management of external side effects, and isolation of branch credentials. Arbitrary external systems would need adapters or remain inaccessible.

But designing for that from day one changes what's possible.

### 5. Build a time-traveling control plane

I'd make the control plane event-sourced, with immutable revisions, indexed snapshots and a record of every meaningful decision.

Every action would retain its causal history.

```console
$ compute why restarted photos-api
```

```text
14:32:18  Process terminated
           └─ Memory allocation denied
              └─ Memory reservation reduced
                 └─ Placement plan #8192
                    └─ GPU workload admitted
                       └─ Policy revision a83f21
```

Then you'd get queries like these.

```console
$ compute diff --from 14:25 --to 14:35
$ compute explain outage --last 1h
$ compute show topology --at yesterday
$ compute simulate --without change-a83f21
```

The orchestrator becomes an incredibly useful incident investigation tool.

I'd also make the planner executable against historical snapshots. You could replay last Tuesday's workload against a new scheduling algorithm, a different hardware configuration or a proposed policy change.

Restoring infrastructure intent and restoring application data would be separate operations with separate safety controls.

### 6. Give applications a distributed standard library

This is where the compute generalizer idea gets particularly interesting.

Imagine a program could request distributed resources as naturally as it creates a thread or opens a file.

Hypothetical pseudocode.

```go
workers := compute.Group(
    MaxWorkers(100),
    Budget("$2"),
    Deadline(10 * time.Minute),
)

results := workers.Map(images, resizeImage)
```

Or request a GPU temporarily.

```go
gpu := compute.Acquire(
    GPU.Memory(24 * GB),
    Duration(5 * time.Minute),
)

defer gpu.Release()
```

Or spawn a process somewhere near a dataset.

```go
process := compute.Spawn(
    "./analyze",
    Near(dataset),
    Memory(32 * GB),
)
```

The application doesn't need cluster-admin credentials, a dedicated operator, or an understanding of the underlying scheduling system.

It receives a bounded allocation from its parent.

**Compute allocations could be recursive.**

```text
My infrastructure
├── Personal services
│   ├── Photos
│   │   ├── API
│   │   └── Temporary indexing workers
│   └── Media server
├── Development
│   ├── Coding agent A
│   │   └── Disposable build environment
│   └── Coding agent B
│       └── Integration test environment
└── Borrowable spare capacity
```

Each subtree could have its own budget, priorities, permissions, resource guarantees and even scheduling strategy.

An application could operate its own little cluster inside its allocation without requiring another actual control plane.

### 7. Make networking an implementation detail

I'd remove IP addresses from the normal application model almost entirely.

Applications would receive typed handles to other services.

```hcl
service "api" {
  requires {
    database = postgres.primary
    cache    = redis
    payments = billing.charge
  }
}
```

The runtime could choose the most appropriate transport.

| Placement | Possible transport |
|---|---|
| Same process | Direct function call |
| Same machine | Shared memory or Unix socket |
| Same LAN | Encrypted network connection |
| Different sites | Authenticated overlay |
| Disconnected | Durable queue, where supported |

The dependency declaration also becomes the basis for authorization.

A service that needs to submit an image for processing doesn't necessarily need unrestricted network access to the image processor or credentials for its entire storage bucket.

Some interesting consequences follow.

- **Automatic network policy** derived from granted capabilities.
- **Per-request routing** across different application revisions.
- **Dependency-aware placement** based on observed communication patterns.
- **Automatic locality optimization** for high-volume communication.
- **Transparent service activation** when a request arrives.
- **Native traffic recording and replay** for permitted, suitably sanitized requests.

Existing TCP applications could work through compatibility adapters. Applications using the native interface would get richer guarantees.

### 8. Treat state as a first-class scheduling concern

I'd give stateful workloads considerably more attention than stateless ones.

The orchestrator should understand concepts like these.

- Which copy is authoritative?
- Which replicas are eligible for promotion?
- What is the maximum acceptable data loss?
- Can this workload operate read-only?
- Can this dataset be moved while serving traffic?
- Which failure domains contain its copies?
- When was recovery last successfully tested?

Imagine scheduling a machine reboot.

```console
$ compute plan reboot server-01
```

```text
1. Move database leadership to server-02
2. Verify replication convergence
3. Fence previous writer
4. Transfer active application sessions
5. Relocate remaining workloads
6. Reboot server-01
7. Restore preferred placement

Estimated interruption    0 seconds
Estimated completion      4 minutes

Blocked
  minecraft has 3 active players
  Migration requires application checkpoint
```

You could make availability-aware maintenance a native operation.

The application or storage engine would still need to implement its own consistency and checkpoint protocols. The orchestrator would coordinate those protocols and refuse operations it couldn't perform safely.

### 9. Support graceful degradation as a native feature

Today's infrastructure tends to think in terms of healthy or unhealthy workloads.

I'd let applications explicitly declare multiple operating modes.

```hcl
application "photos" {
  mode "full" {
    features = [browse, upload, search, recognition]
  }

  mode "reduced" {
    features = [browse, upload, search]
  }

  mode "emergency" {
    features = [browse_cached]
    readonly = true
  }
}
```

The scheduler could actively choose an operating mode based on resource availability.

Imagine a homelab during a power outage.

```text
UPS runtime remaining     42 minutes

Proposed changes
  Suspend CI and development environments
  Pause background media processing
  Disable photo recognition
  Consolidate essential applications
  Shut down GPU workstation
  Preserve DNS, authentication and networking

Estimated UPS runtime     2h 38m
```

You could have a physical power budget for your entire infrastructure.

Or an automatic low-power mode at night.

Or a disaster mode that prioritizes essential services when several machines disappear.

### 10. Features I'd put on the wishlist

Some of these are individually achievable today. Having a coherent underlying model makes them much easier to combine.

| Feature | What it would enable |
|---|---|
| **Live workload migration** | Move supported processes, VMs and sessions between machines during maintenance. |
| **Native scale to zero** | Suspend idle services while retaining their identity and activation endpoints. |
| **Compute lending** | Let laptops and desktops contribute resources while idle or charging. |
| **Global content-addressed storage** | Deduplicate identical binaries, images, dependencies and immutable datasets across the fleet. |
| **Automatic fault injection** | Continuously validate declared failure tolerances in isolated environments. |
| **Resource markets** | Allow workloads to set budgets and bid for scarce compute. |
| **Execution caching** | Skip previously completed deterministic work when its inputs haven't changed. |
| **Data gravity scheduling** | Move computation to large datasets automatically. |
| **Hardware-aware compilation** | Select or build optimized binaries for the hardware actually assigned. |
| **Dependency-aware upgrades** | Verify compatibility and coordinate changes across an application graph. |
| **Disposable infrastructure** | Give any user, agent or process a complete environment with a hard expiration time. |
| **Offline operation** | Let sites continue operating autonomously during connectivity loss, subject to their consistency requirements. |
| **Whole-system garbage collection** | Identify unused resources, orphaned state and obsolete revisions through reachability. |
| **Automatic disaster recovery rehearsals** | Periodically restore backups into isolated branches and verify application behavior. |
| **Resource accounting by request** | Trace the compute, storage, network and financial cost of a particular operation. |

### 11. What I'd do differently from Kubernetes architecturally

Kubernetes has an excellent extensibility model. Its ecosystem already provides pieces of this vision through projects such as [Kueue](https://kueue.sigs.k8s.io/docs/concepts/workload/), [Dynamic Resource Allocation](https://kubernetes.io/docs/concepts/resource-management/dynamic-resource-allocation/) and the [scheduler simulator](https://github.com/kubernetes-sigs/kube-scheduler-simulator).

The biggest greenfield opportunity is changing what the system knows and how decisions are coordinated.

| Area | Kubernetes model | Greenfield model |
|---|---|---|
| Fundamental unit | Pod | Durable work identity |
| Desired state | Individual API resources | Versioned application graph |
| Scheduling | Workload placement | Continuous fleet optimization |
| Configuration | Resource specifications | Typed, composable intent |
| Deployment | Reconciliation of resources | Planned graph transitions |
| Networking | Network endpoints and services | Capability-based communication |
| Storage | Volumes and claims | Datasets with explicit semantics |
| Extensions | Controllers and API extensions | Pluggable resource providers |
| History | Current state plus external history | Native event and decision history |
| Simulation | Separate tools | Same planner as production |
| Isolation | Cluster and namespace boundaries | Hierarchical resource and trust boundaries |
| Failure handling | Reconciliation and recovery | Explicit failure scenarios and operating modes |

One concrete example is that the [Kubernetes API operates on individual resources](https://kubernetes.io/docs/reference/using-api/api-concepts/#single-resource-api), and its built-in dry run evaluates API requests up to persistence.

I'd make an entire proposed infrastructure revision the unit of planning.

```console
$ compute plan
```

```text
Revision 842 → 843

Resources
  +2 execution instances
  -1 database replica
  +40 GB storage

Predicted effects
  Monthly cost              +$8.14
  Peak memory               +1.2 GB
  Cross-site traffic        -340 GB/month

Safety checks
  ✓ All dependencies satisfied
  ✓ No additional public exposure
  ✓ Storage durability retained
  ✗ Cannot survive loss of rack B

Alternative available
  Place database replica on server-07
  Additional monthly cost $1.20
```

The desired revision could be committed atomically. Physical changes would execute through recoverable, ordered transitions with explicit compensation and rollback behavior.

### 12. How I'd actually build the control plane

I'd keep the core surprisingly small.

**A replicated state and event store**

Maintains immutable intent revisions, ownership, leases and decision history.

**An incremental planner**

Evaluates changes against a snapshot of the world. Uses constraint solving for hard requirements, heuristics for optimization, and fast local decisions for urgent recovery.

**A resource provider protocol**

Every provider implements a common interface along these lines.

```text
discover()
describe()
estimate()
plan()
reserve()
execute()
observe()
release()
```

A GPU, a PostgreSQL deployment, a cloud VM, a local process and a storage array could all participate through this protocol, with provider-specific operations where required.

**A lightweight machine agent**

Runs workloads, manages isolation, reports capabilities and continues executing previously authorized work when disconnected.

**An optional application SDK**

Enables richer functionality such as checkpointing, distributed execution, progress reporting, capability delegation and graceful degradation.

I'd also avoid requiring a single globally consistent control plane for every operation. Independent sites should be able to schedule within delegated budgets and ownership boundaries. Operations requiring exclusive ownership would retain strong coordination and fencing.

---

### The really big idea

I think the three most transformative features would be:

1. **Infrastructure that you can fork, inspect, simulate and replay.**
2. **Compute that applications can dynamically acquire, subdivide and release.**
3. **A scheduler that understands the objectives of the system and can reason about alternatives.**

Together, those start to blur the boundaries between an operating system, Kubernetes, Terraform, a distributed execution engine, a build system and a cloud provider.

And interestingly, I think **a homelab might be one of the best places to develop this.**

You have heterogeneous hardware, limited resources, unreliable availability, interesting networking constraints, storage locality, power consumption concerns, and workloads ranging from critical infrastructure to completely disposable experiments.

I'd want the first version to run on a single machine as a genuinely excellent service runner. Install the same binary on a second machine and it becomes a distributed system. Add a workstation and it becomes a batch compute platform. Add remote capacity and it becomes a private cloud.

No architectural migration between those stages.

The ultimate success criterion would be that I could throw another computer into my house, turn it on, and have everything I already run become measurably faster, cheaper, more resilient, or more capable without having to redesign any of it.
