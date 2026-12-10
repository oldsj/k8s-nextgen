# Placing workloads across nodes: the index, the commit, and what is written down

Compiled on 2026-12-10. [The design sketch](../design.md) says "one scheduler handles services, batch and accelerators, as Borg did", and no ADR yet decides how it works. The first build places each instance on the placeable node with the smallest name and weighs nothing. This note reads how other systems place work on machines, what they keep in memory and what they write down, how they settle two decisions that want the same capacity, and how they divide capacity between tenants. It then says what applies to a design with a transactional store and declared controllers ([ADR 0030](../adr/0030-controllers-run-on-declared-reads-and-due-times.md)). The plan built from it is [plans/scheduler.md](../../experiments/first-build/plans/scheduler.md). Terms follow [CONTEXT.md](../../CONTEXT.md) when speaking of this design; a quoted source keeps its own words.

Other notes cover nearby ground and are not repeated: [state-model-prior-art.md](state-model-prior-art.md) covers Nomad's evaluations and plan queue as a state model; [controller-model.md](controller-model.md) covers triggers and order; [spike-admission-model.md](spike-admission-model.md) covers admission in commit order; [store-sizing.md](store-sizing.md) covers the store's commit rate.

Sourcing: a plain link was opened on that date and the quotation was copied from its text. The Borg, Omega and dominant resource fairness papers were read as text extracted from their PDFs; the extraction joined some words and dropped ligatures, and spacing was restored by hand in the quotations. Statements marked "Inference" are this note's reading. Everything not checked is under "Not verified".

## Summary

1. **The fast schedulers keep placement state in memory and treat the durable store as the truth they are checked against.** Borg's scheduler "operates on a cached copy of the cell state". Karavel keeps "packed arrays of allocatable resources, taints and labels" and says "the arena is a cache; the log is the truth". None of them reads the durable store to place one workload.
2. **Every one of them decides optimistically and checks at the commit.** Borg's master "will accept and apply these assignments unless they are inappropriate". Omega: "at most one such commit will succeed in the case of conflict". Nomad's plan queue does "partial or complete rejections of a plan". Karavel: "the proposer's own filter is an optimization, never the guarantee". This is the design's admission in commit order ([ADR 0027](../adr/0027-admission-and-idempotent-requests.md)), reached from the other side.
3. **None writes a keepalive to the durable log. What they write is the change of state.** Karavel: "Heartbeats aren't writes", and "only 'node unreachable' / 'node recovered' transitions are logged". Borg's link shards report "only differences". The design already keeps reports out of the log ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)); what it lacks is the written transition.
4. **The published rates measure different things.** 14,000 to 16,000 a second is a pod bound to a simulated node, with writes batched (Karavel, up to 4,096 writes per disk sync) or buffered (k8s-1m). This design writes each placement as an admitted decision with its cause, one log entry and one disk sync at a time, which earlier measurements put at 101 to 168 commits a second on one shared virtual disk. The honest comparison is against those systems' durable commit rate, and the scheduler's own speed is a separate figure.
5. **Quota is checked when work is admitted, not when it is placed.** Borg: "Quota-checking is part of admission control, not scheduling". Kueue decides "when a job should wait, when a job should be admitted to start" and leaves placement to the scheduler.
6. **Fair share between tenants has one well-studied rule, dominant resource fairness, and a tree form in YuniKorn and Kueue.** It orders who is admitted next. It does not need its own scheduler.
7. **A gang is one all-or-nothing commit.** Omega says so in those words and measured the cost: about twice the conflicts. Kubernetes and YuniKorn, with no such commit, hold capacity with waiting pods or placeholder pods and a timeout.

## 1. The two write-ups on one million nodes

### k8s-1m

["k8s-1m Overview"](https://bchess.github.io/k8s-1m/) (no author named on the page; last updated 2026-07-08) sets out "to create a fully functional Kubernetes cluster with 1 million active nodes" and to "schedule 1 million pods in 1 minute".

- **The cost it found first is the keepalive.** "By default, each kubelet updates its Lease every 10 seconds." "At a scale of 1 million nodes, that alone translates to 100K writes per second just to keep the nodes 'alive.'"
- **Its answer is to stop making those writes durable.** "Always stop writing Event and Lease to disk." Its replacement for etcd, mem_etcd, runs "one replica, keep all state in memory", and "by default, files are written in buffered mode, so put calls can complete before the data is durably written to disk". With a sync on each write, "fsync caps performance at about 100K, while buffering to disk grows above 1M".
- **The scheduler is split across many processes.** "Each Scheduler is responsible for doing filtering and scoring against its own subset of the overall nodes." The run used 289 scheduler replicas on 8,670 cores. Conflicts are assumed rare and checked late: "presume that multiple pods can be scheduled at the same time without conflicts", and "we still check to see if a conflict arises before committing".
- **The figure:** "Approximately 14K pods scheduled per second", at one million simulated nodes. The test waits "for all pods to have a spec.nodeName", so a pod is bound, not run. "So far all of these experiments are run using kwok instead of real kubelets." For its 100,000-node run the page says "the pods have no nodeSelector or affinity".
- **Its own limits:** "It doesn't quite work up to 1M node scale"; "I wouldn't classify this as 'production-ready'"; the node-loss path was not distributed ("To be fair, I didn't implement this"); "At scale, the biggest aggregate limiter is Go's garbage collector."

### Karavel

["Solving the k8s-1m Problem"](https://kyle.cascade.family/posts/solving-the-k8s-1m-problem/) (published December 3, 2026) builds on that diagnosis and takes the opposite shape: the store, the scheduler and node liveness "collapsed into a single Rust process". Its code is [github.com/solarkennedy/karavel](https://github.com/solarkennedy/karavel). The licence is Apache 2.0: the README says so, and the `LICENSE` file is the Apache License, Version 2.0, with the copyright line of its appendix left unfilled. The README calls it a "research prototype" and says "it has not yet been run at 1M nodes, across several machines, or with real containers".

- **The placement index.** "The Scheduler runs in-process over a columnar index." Its [architecture document](https://github.com/solarkennedy/karavel/blob/main/docs/ARCHITECTURE.md) gives the layout: "Struct of arrays, one slot per node"; free CPU, free memory, free pod slots and flags in atomic arrays; "taint sets and topology domains are interned to small IDs"; "Roaring bitmaps for everything selector-shaped". The reason given in the post is to stop "re-decoding EVERY pod and node through watch streams".
- **It is derived state.** "The arena is a cache; the log is the truth." The scheduler's table is "rebuilt from the published objects at start and after a lagged watch". "The applier extracts index keys itself", so "a buggy proposer cannot corrupt an index", and a restart "doubles as a determinism check".
- **Keepalives are not writes.** "Heartbeats aren't writes. Kubelets PUT a Lease every 10 s." "Only 'node unreachable' / 'node recovered' transitions are logged." The architecture document: "renewals are never log entries", and a lease read back after a restart has "a stale renewTime".
- **Two decisions for one slot.** Each scheduler thread "keeps local tentative reservations for bindings it has proposed but the applier has not yet applied". The single applier "rejects on overcommit", and "rejected bindings return to the scheduler with backoff". Its measured conflict rate is a warning: "~10% rejections when every pod fills a node, >100% when a preferred affinity makes every pod want the same node".
- **Durability is kept, and batched.** "The target is etcd's guarantee and nothing beyond it." "One disk sync per batch. The applier batches up to 4096 writes."
- **The figures.** The post's largest run "was 100,000 nodes and 100,000 pods, on a single 32-vCPU machine", with simulated nodes on two other machines. The README reports 15.6 to 16.4 thousand pods a second "Scheduled and Running", against 156 a second for unmodified Kubernetes v1.37.1 on the same machine. "Running" here is a simulated node's answer. Its [results file](https://github.com/solarkennedy/karavel/blob/main/docs/RESULTS.md) also records a re-run of 2026-12-02 that "sustained only ~1,550 pods/s" and says "the pod-throughput axis is not representative in this re-run". On a laptop it reports "1,236 pods/s on 8 laptop threads" at one million nodes and "160k pods/s on SchedulingBasic at 5000 nodes, 8 laptop threads" for the scheduler alone.
- **Its own limits.** "The 1M run did not happen." "The goal at 1M is 17k pods/s", and the architecture document calls that "a projection". Its scheduler "does not implement volume binding, volume zones or attach limits", and "PodDisruptionBudgets are not consulted in choosing victims". Three replicas on separate machines and real kubelets are on its list of work not done.

Inference: the two agree on what is expensive (durable keepalives, decoding objects again for every reader) and disagree on the cure (289 schedulers, or one process with an index). The second cure is available here without any of the first's machinery, because this design's scheduler already lives in the process that holds the store.

## 2. Borg and Omega

[Large-scale cluster management at Google with Borg](https://research.google/pubs/large-scale-cluster-management-at-google-with-borg/) (Verma and others, EuroSys 2015; [PDF](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/43438.pdf)):

- **Two steps.** The algorithm has two parts: "feasibility checking, to find machines on which the task could run, and scoring, which picks one of the feasible machines" (section 3.2).
- **A cached copy, checked by the master.** "A scheduler replica operates on a cached copy of the cell state." "The master will accept and apply these assignments unless they are inappropriate (e.g., based on out of date state)" (section 3.4).
- **Three things made it scale.** Score caching; equivalence classes ("Borg only does feasibility and scoring for one task per equivalence class"); and relaxed randomization ("the scheduler examines machines in a random order until it has found 'enough' feasible machines to score"). Without them, scheduling a cell's workload from scratch "did not finish after more than 3 days", against "a few hundred seconds" with them.
- **Node reports are compressed before they reach the state machine.** "The Borglet always reports its full state, but the link shards aggregate and compress this information by reporting only differences to the state machines."
- **Quota is admission.** "Quota-checking is part of admission control, not scheduling: jobs with insufficient quota are immediately rejected upon submission" (section 2.5).
- **Preempted work waits to be placed again.** "We add the preempted tasks to the scheduler's pending queue, rather than migrate or hibernate them." The paper warns that "preemption cascades could occur" between close priorities and bands its priorities to stop them.
- **It explains itself.** "Borg provides a 'why pending?' annotation, together with guidance on how to modify the job's resource requests."
- **It limits re-placement after a node goes quiet.** Borg "rate-limits finding new places for tasks from machines that become unreachable, because it cannot distinguish between large-scale machine failure and a network partition".
- **Rate.** "Several cells have arrival rates above 10000 tasks per minute", about 167 a second, on a master using "10–14 CPU cores".

[Omega: flexible, scalable schedulers for large compute clusters](https://research.google/pubs/omega-flexible-scalable-schedulers-for-large-compute-clusters/) (Schwarzkopf and others, EuroSys 2013; [PDF](https://static.googleusercontent.com/media/research.google.com/en//pubs/archive/41684.pdf)) makes the commit explicit. Each scheduler has "a private, local, frequently-updated copy of cell state", and "once a scheduler makes a placement decision, it updates the shared copy of cell state in an atomic commit. At most one such commit will succeed in the case of conflict". Two kinds of commit: "incremental transactions, which accept all but the conflicting changes", and "an all-or-nothing transaction to achieve gang scheduling: either all tasks of a job are scheduled together, or none are". Its measurement of the second: it "does increase conflict fraction by about 2×", so "this option should only be used on a job-level granularity", and "clearly, incremental transactions should be the default".

## 3. Kubernetes: the framework, gangs and Kueue

- **One decision at a time, written later.** [The scheduling framework](https://kubernetes.io/docs/concepts/scheduling-eviction/scheduling-framework/): "Scheduling cycles are run serially, while binding cycles may run concurrently."
- **Not every node is scored.** [Scheduler performance tuning](https://kubernetes.io/docs/concepts/scheduling-eviction/scheduler-perf-tuning/): the default share of nodes scored falls by "a linear formula that yields 50% for a 100-node cluster" and "10% for a 5000-node cluster", with "a hardcoded minimum value of 100 nodes", and "the scheduler iterates over the nodes in a round robin fashion".
- **Preemption does not reserve.** [Pod priority and preemption](https://kubernetes.io/docs/concepts/scheduling-eviction/pod-priority-preemption/): the pending pod's `nominatedNodeName` is set, but "Pod P is not necessarily scheduled to the 'nominated Node'". Also: "respecting PDB is best effort", and "scheduler does not perform cross-node preemption".
- **Spread is checked only when placing.** [Topology spread constraints](https://kubernetes.io/docs/concepts/scheduling-eviction/topology-spread-constraints/): "There's no guarantee that the constraints remain satisfied when Pods are removed."
- **Gangs arrived late and hold pods back.** [Gang scheduling](https://kubernetes.io/docs/concepts/scheduling-eviction/gang-scheduling/) is marked "Beta since Kubernetes v1.37; disabled by default". "Gang scheduling ensures that a group of Pods are scheduled on an 'all-or-nothing' basis." The guarantee holds at first placement only: the count "can drop below this threshold if running Pods are later deleted or evicted".
- **Kueue is a second system for the queue.** [Its overview](https://kueue.sigs.k8s.io/docs/overview/): "Kueue decides when a job should wait, when a job should be admitted to start", and "pod-to-node scheduling" is left to the scheduler. Queues that share a [cohort](https://kueue.sigs.k8s.io/docs/concepts/cohort/) "can borrow unused quota from each other", and "cohorts may be organized in a tree structure". Taking lent quota back is off by default: `reclaimWithinCohort` is "`Never` (default)" ([ClusterQueue](https://kueue.sigs.k8s.io/docs/concepts/cluster_queue/)).

Inference: the split between Kueue and the scheduler is the origin's complaint, "Kubernetes split it into add-ons". The division of labour inside it is still right: one step admits a job against quota and fair share, another chooses nodes.

## 4. Nomad

[How scheduling works](https://developer.hashicorp.com/nomad/docs/concepts/scheduling/how-scheduling-works): "Multiple schedulers are running in parallel without locking or reservations, making Nomad optimistically concurrent." "As a result, schedulers might overlap work on the same node and cause resource over-subscription." "The plan queue allows the leader node to protect against this and do partial or complete rejections of a plan." Ranking is bounded by kind of work ([schedulers](https://developer.hashicorp.com/nomad/docs/concepts/scheduling/schedulers)): for batch work "it uses the power of two choices described in Berkeley's Sparrow scheduler to limit the number of nodes that are ranked". [Preemption](https://developer.hashicorp.com/nomad/docs/concepts/scheduling/preemption) has a guard against cascades: "only allocations from jobs with a priority delta of 10 or greater" are candidates.

Its published rates: the [C1M page](https://www.hashicorp.com/c1m) reports "a rate of 3,750 containers per second" for one million containers on 5,000 machines with five servers, on Nomad 0.3.1; the [C2M page](https://www.hashicorp.com/c2m) "an average rate of nearly 1,500 containers per second" for two million on 6,100 machines. C2M names the two limits this design shares: plans "must be serially validated by the Raft leader and committed by a quorum", and status updates "are serialized via Raft and therefore are limited by disk IO throughput". It also notes that packing raises conflicts: schedulers "are much more likely to make overlapping optimistic placements when using binpacking than when using spread".

## 5. Fair share

[Dominant Resource Fairness](https://www.usenix.org/conference/nsdi11/dominant-resource-fairness-fair-allocation-multiple-resource-types) (Ghodsi and others, NSDI 2011; [PDF](https://www.usenix.org/events/nsdi11/tech/full_papers/Ghodsi.pdf)) is "a generalization of max-min fairness to multiple resource types". For each user it computes the share of each resource: "the maximum among all shares of a user is called that user's dominant share". The rule: "at each step, DRF picks the user with the lowest dominant share among those with tasks ready to run". The paper claims four properties: sharing incentive, strategy-proofness ("a user cannot increase her allocation by lying about her requirements"), envy-freeness and Pareto efficiency. Its weighted form is "a generalization of both DRF and weighted max-min fairness".

[Apache YuniKorn's queues](https://yunikorn.apache.org/docs/user_guide/queue_config) put that on a tree: "queues can have hierarchical structure"; "the usage of a parent queue is the sum of the usage of all queues, leafs and parents, below the parent queue"; "maximum resources when configured place a hard limit"; "guaranteed resources are used in calculating the share of the queue"; and "preemption uses the guaranteed resource of a queue as a base which a queue cannot go below". Its [gangs](https://yunikorn.apache.org/docs/user_guide/gang_scheduling) reserve capacity with placeholder pods, with a timeout that defaults to 15 minutes.

## 6. What applies here, and what does not

**Applies.**

- **An index in memory, derived from the store, never the guarantee.** The scheduler runs in the control plane's process, beside the store. A packed table of nodes (free memory and CPU, flags, interned facts) is rebuilt from the store at start and kept current from the log in commit order. Borg, Nomad and Karavel all do this. The check against the store is the audit scan the controller runtime already has: rebuild the table and compare.
- **Admission is the guarantee.** A placement is a decision, and decisions are admitted in commit order ([ADR 0027](../adr/0027-admission-and-idempotent-requests.md)). Capacity becomes one more precondition checked there. Two decisions that want the last slot are then ordered by the log, and the second is refused. This is Omega's commit and Nomad's plan queue, and the store gives it without a new mechanism.
- **Tentative reservations in the index** between a proposal and its commit, as Karavel keeps them, so that parallel invocations do not all choose the same node. Karavel's conflict figures say this matters most when placements are packed.
- **Equivalence classes and a bound on nodes examined.** Workloads with the same needs are the same question. They share one answer per change of the index, and one wait.
- **Keepalives stay observations; a node going away or coming back is written.** The design already keeps reports out of the log. Writing the two transitions, damped, makes "which nodes were away at 03:00" a query, at the cost of one log entry per transition.
- **Quota at admission, placement after.** A workload over its tenant's quota is refused in the plan, as Borg refuses a job at submission. A job waits in its tenant's job queue and is admitted by a decision.
- **A rate limit on re-placing a quiet node's instances**, for Borg's reason: one cannot tell many failed machines from a partition.
- **A gang as one decision.** One log entry places every instance of the gang or none. No placeholder, no timeout, no partial state to clean up.
- **Fair share by dominant share, down the tenant tree.** The tenant tree already orders writes ([ADR 0022](../adr/0022-control-plane-quota-and-authorization.md)); the same walk, with dominant share in place of "served least recently", orders job admission.

**Does not apply.**

- **Sharding the scheduler across processes**, as k8s-1m does. It exists to get around one serial scheduler reading through an API server. Here the serial point is the log, and more schedulers would not move it.
- **Relaxing durability to reach a rate.** k8s-1m's buffered writes and its "stop writing Event and Lease to disk" answer a store that was asked to make keepalives durable. This design never asked that.
- **Batching placements into one write, yet.** Karavel's 4,096 writes per sync is the largest single reason its rate is two orders above what one entry per decision can give. The store here admits one proposal at a time by decision, with pipelining deferred until a second member exists. Inference: this, not the placement function, will bound the measured rate.
- **A stored work item per trigger**, as Nomad's evaluations are. [ADR 0030](../adr/0030-controllers-run-on-declared-reads-and-due-times.md) already rejected it.
- **Placeholders and nominated nodes.** Both hold capacity outside the transaction that will use it. A reservation written as a decision does the same job and is counted by admission.
- **Kubernetes' filter and score plugin points.** The first build has one placement function. Extension is a question for the controller model's extensions, not for the scheduler.

**The comparison of rates, stated so it cannot mislead.**

| System | Rate | Nodes and work | What a unit is | Durability per unit | Machines |
|---|---|---|---|---|---|
| k8s-1m | about 14,000 a second | 1,000,000 simulated nodes | a pod with a node name set | in-memory store, buffered log by default | 289 scheduler machines, 8,670 cores |
| Karavel | 15,600 to 16,400 a second (about 1,550 in a later re-run) | 100,000 simulated nodes, 100,000 pods | a pod a simulated node calls running | synced, up to 4,096 writes per sync | one 32-vCPU machine for the control plane |
| Unmodified Kubernetes, as Karavel measured it | 156 a second | the same | the same | etcd | the same machine |
| Nomad C1M | 3,750 a second | 5,000 machines, 1,000,000 containers | a container scheduled and placed | Raft, quorum of 5 | 5 servers |
| Borg | arrivals above 167 a second in several cells | tens of thousands of machines | a task arriving | Paxos, 5 replicas | 10 to 14 cores on the master |
| This design, before the scheduler | 101 to 168 commits a second | none | one admitted log entry | one sync per entry, one member | one shared virtual disk |

None of these rows is the same experiment. The last row is the ceiling the plan expects to meet.

## Not verified

- The k8s-1m page does not say whether its one-million-node run synced its log. Karavel's documents say it did not ("fsync off, as k8s-1M ran it"); that is Karavel's statement about another project.
- Karavel's figures were not reproduced, and its code was not read: only its README and four documents under `docs/`. Its documents disagree with each other in places (whether Events are in the log; a timer wheel against a sweep every 5 s for liveness), and the post's core count for k8s-1m (9,646) differs from the README's (8,670) by, it seems, the API servers and the store.
- Neither project's linked sub-pages (Karavel's phase notes and history; k8s-1m's page on running it) were read.
- Borg and Omega were read as extracted text, in the sections quoted, not end to end. Borg's priority bands and Omega's fine-grained conflict detection were read only around the quotations.
- The body of the dominant resource fairness paper was read for the definition, the rule and the weighted form. Its proofs were not read.
- Kueue's formula for a queue's share under fair sharing was not on the pages read. Volcano was not read; YuniKorn stands for tree queues.
- Nomad's pages read do not say whether a keepalive is written to its log, nor that one job has one evaluation in flight. [state-model-prior-art.md](state-model-prior-art.md) says heartbeats are kept off its log; that was not checked again.
- The Kubernetes enhancement proposal for gangs was read only in part, and its history section gives two different target versions for the feature's promotion.
- Whether Kubernetes or Nomad treats a node record as a machine or as a name a machine registers under was not looked up. The plan's second decision rests on this project's own documents and code.

## Recommendation

1. Keep a packed placement index in the control plane's memory. Rebuild it from the store at start, keep it current from the log, and have the audit scan compare it with a fresh rebuild.
2. Make capacity a precondition that admission checks in commit order, so the index can be wrong without a node ever being overcommitted.
3. Write a node's capacity and facts when they change, and its going away and coming back, damped. Write no keepalive and no usage figure.
4. Check quota when a workload is declared and when a job leaves its job queue. Order job admission by dominant share down the tenant tree.
5. Place a gang in one decision, and hold capacity for a preemption with a reservation that is itself a decision.
6. Report two rates, never one: decisions the scheduler can make a second with no store, and placements committed a second with it. Set them beside the table above with its last two columns.
