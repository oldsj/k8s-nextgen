# The scheduler across nodes

This piece builds the build plan's "a scheduler that chooses between nodes" in the first build, and plans the four features the build plan names after it. When it is done:

- A node has capacity and facts in the store, and an instance goes to a node where it fits.
- A placement refers to its node by identity, and a node's retirement waits until its instances have left it.
- A workload has several instances, a priority class, constraints, and a tenant with quota.
- A workload that is not placed says why, from the store, with a bound on what it lists.
- The demonstration reports placements a second with fake nodes on one laptop, set beside what other systems report.

It is planned at commit `514e880`. It is a prototype of the design, and a clean rewrite may follow. So each slice names the invariants its script steps prove, in sentences that do not depend on this code. The research behind it is [scheduler-placement.md](../../../docs/research/scheduler-placement.md).

No ADR decides scheduling today. `docs/design.md` has a Scheduling section, and no file under `docs/adr/` is about it. This plan asks for one, ADR 0031 ("What this means for the ADRs").

Left out, with the reasons under "Limits left short of the design": the mesh and any call between nodes; memory images and live moves; a real device in a sandbox; autoscaling and consolidation; the machine provider; placement policy by trust tier and lifecycle; CPU enforced on a node; a second control-plane member.

## Two decisions first

Each is written so the owner can overturn it in one line.

### A. What kind of reference a placement holds to its node

**Today.** `placement.node`, `instance.node`, `volume_node.node` and `node_session.node` are strings holding the node's name (`internal/kinds/seed.go`). The store keeps two obligations as rows, dependency and belongs-to (`internal/entry/entry.go`); evidence "is never a row". A node's retirement waits for nothing: `holding` in `internal/admission/holds.go` reads only decisions that belong to the retiring object, and an instance belongs to its workload. After `node remove`, `controller:instances` finds the removal by reading the node's session record by name.

| | A1. Name string (today) | A2. Reference by identity that blocks removal (dependency) | A3. Reference by identity that holds the node's retirement while the instance is there, and is evidence afterwards | A4. The node's session |
|---|---|---|---|---|
| Removing a node with instances on it | Accepted at once. Nothing in the store links the two; a controller notices by name. | Refused until every instance has gone. A dead machine cannot be removed until its instances are placed elsewhere, and removal is how an operator says it is dead. | Accepted. The node is retiring: no new placement names it, its instances are placed again, and its tombstone is written when the last one has left. A Pinned volume's instance goes to `waiting`, which holds nothing. | Accepted. Every placement on it is void when the session ends, which is at every reconnect. |
| The name returns with a new machine | Old placements read as if on the new machine. A late report is kept out only by the session rules. | A new node object has a new identity; old placements name the old one. | The same as A2, and the old identity still resolves in history after its tombstone. | Sessions already differ. |
| A drain | A flag read by name. | The same as A3. | The node is closed; each instance's reference moves; "what is still on this node" is a lookup of references. | No help: a drained node's session is live. |
| "Where did this run last Tuesday" | A name, which may now be another machine. | An identity. | An identity, with the name and the agent incarnation copied beside it, so the answer names the machine. | A session number, which says when, not where, and needs a second lookup. |
| The scheduler's read set | Names, joined to session records by name. | Rows of `instance` by node identity. | The same as A2; the change feed maps a changed instance row to its node by the field that names it. | A row rewritten at every reconnect: a write per instance per reconnect. |
| Cost | None. The origin's "foreign keys, not label strings" stays unmet for the most-read link in the system. | One line: placements gain a dependency. | A third obligation in the store's reference rows; a row in the holds table; `node remove` returns after a wait. Seed change, fresh store. | A write storm at each reconnect. |

**Recommended: A3.** `instance.node` becomes a reference to the node object that holds the node's retirement while the instance's state is `placed` or `backoff`. `placement.node` becomes a reference with the evidence obligation, because a placement is the record of one generation and is never rewritten. Both rows copy the node's name and its agent incarnation at the time of the decision. `volume_node.node` follows `instance.node`.

**The fact that decided it:** a dead machine must be removable, which A2 forbids, and [ADR 0014](../../../docs/adr/0014-node-modes-trust-tiers-and-lifecycles.md) already says a machine that joins after `node remove` gets "a new node object ... under the name, with a new identity", which makes a name in a placement ambiguous by design.

**To overturn:** "placements keep names" (A1) removes slice 1 and leaves `node remove` as it is.

### B. Whether a node object is a machine or a name slot

**What the documents and the code say today.**

- The glossary has both words. A machine is "a computer the cluster can use ... It exists before it joins the cluster and while it is powered off." A node is "a machine that runs the node agent and has joined the cluster."
- The node object has one field, `actor`. It is written only by enrolment. The machine-like facts (the agent incarnation, the node key, the boot) are on `node_session`, a decision found by the node's name.
- After `node remove` and a new token, a new node object is made with a new identity. That is the machine reading.
- A machine that takes over a name with a new key and a newer token, without `node remove`, keeps the node object. After a restore, "a lost node keeps its node object, and a token added for it afterwards updates the object's actor, so a gateway that refers to the node stays resolved" (ADR 0014). That is the name-slot reading.
- A Pinned volume is a logical volume on one machine's disk, and `volume_node` names the node. If the slot gets a new machine, the store still says the volume is there until the node reports it missing (R0112).

**The best case for a name slot.** People and declared objects think in names. A gateway refers to "the node at the edge", a constraint may name a node, and the home trial has one node that is reinstalled under its name. A slot keeps every such reference resolved across a hardware swap with no change by anyone. It is what the node link built and what the home trial runs on: the reinstall path is "stop the old agent, add a token, start the new one".

**The best case for a machine.** [ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md) gives the rule this project chose for everything else: "Deleting an object and creating another with the same name gives the new one a new identity, so a late report about the old one cannot attach to the new one." A replaced machine is a different thing under the same name. Everything the scheduler reads about a node describes the machine: capacity, CPU architecture, devices, whether it is bare metal, where its Pinned volumes are, and later what it proved it booted. A fleet of thousands replaces machines daily, re-images them, and attests hardware; each of those needs to say which machine, and history needs "which machine ran this" to have one answer.

**What a fleet needs.** Replacement without a person: a provisioned machine gets its credential "tied to the machine object the scheduler already made" (`docs/design.md`, Nodes), so the design already expects an object per machine. Images: an upgrade in place is the same machine and the same key. Hardware identity and attestation: bound to a key that never leaves the machine. All three attach to the node key, not to the name.

**Recommended: a node object is one enrolled machine, and its name is the slot.** A node object's identity lasts as long as its node key. The name is reused at once by the next node object, as every retiring object's name is. Built in two steps:

1. **In this piece:** nothing about enrolment changes. Decisions that name a node also copy its agent incarnation (decision A). The scheduler, the instances controller and history treat the pair of node identity and incarnation as the machine. A machine that takes over a name without `node remove` keeps the node object, and every instance and Pinned volume recorded under the old incarnation reads as lost from the store alone, before any report.
2. **Later, in its own plan:** a takeover with a new key is one log entry that retires the old node object, creates the new one under the name, and carries the references that declared objects hold (a gateway's node) to the new object, recorded in the reference history. Decisions stay on the old identity. Cost: a new rule in ADR 0008, "a declared reference follows a replacement", and a new entry that only enrolment may write.

**The fact that decided it:** the node object already changes identity on `node remove` and rejoin, so today it is a machine on one path and a slot on the other, and a Pinned volume's record is wrong on the slot path until a report corrects it.

**To overturn:** "a node is a name slot" drops step 2 and the copied incarnation becomes the only machine identity, for good. "A node is a machine now" moves step 2 into slice 1, at about one more slice, and changes `node-link.sh` and `typed-refs.sh` wherever a takeover is shown.

## What exists today, checked against the code

1. **Placement weighs nothing.** `reconcileInstance` in `internal/controllers/instances.go` takes `in.placeableFor(isolation)[0]`: the first name, sorted, among nodes whose current session has an open connection and whose Hello lists the isolation class (`Registry.PlaceableFor`, `internal/session/session.go`). No capacity is read.
2. **A workload has one instance.** The instance is named `<workload>/0`. `view.InstanceOf` returns one. The workload kind has no `instances`, `cpu`, priority class or constraint field; it has `memory`, default 256 MiB.
3. **A node object has one field.** `node`: `actor`. The Hello (`internal/nodeproto/schema.go`) carries the isolation classes and the runtime's version, and no memory, CPU, site or device. The protocol is version 10 only.
4. **A tenant has no quota.** `tenant`: `description`, `gateway`. The fair write queue orders writes; nothing counts compute.
5. **A lost node's instances are not placed again.** Only a removed node's are: the instance goes to `waiting`, then to the next placeable node. A node whose session expired keeps its instances in the store.
6. **A Pinned volume fixes its workload's node** at first placement, in `volume_node`, and the workload waits for that node and never goes elsewhere.
7. **A decision has one tenant and one target.** `admission.Decision` names one `Target`, and every row must belong to it (`internal/admission/decide.go`, D0102). So one decision cannot place instances of two workloads.
8. **One proposal is admitted at a time.** [ADR 0027](../../../docs/adr/0027-admission-and-idempotent-requests.md) gives the measured ceiling: 101 to 168 unbatched commits a second on one shared virtual disk, "for changesets and decisions together". A small changeset's turn is about 4 ms in the dev pod ([ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)).
9. **The runtime has six workers for every controller**, an invocation names one object, and a wait is a due time or a declared read (`internal/controllers/runtime.go`). "No node fits" has no wait of its own: such a workload is invoked again "when a node opens a session".
10. **The fake node is one process per node** (`nextgen fake run`), and `nextgen load` applies one-workload changesets from concurrent writers. Neither reports a rate of placements.
11. **Scripts depend on the order.** `stage2.sh` step 9L starts nodes from `fake-e` down to `fake-a` and expects four instances on each, because placement takes the smallest name; `stage2.sh`, `stage4.sh` and `stage5.sh` read `instance.node` of a one-instance workload.

## Constraints

- **The scheduler is built on the controller runtime.** It is not a new controller beside `controller:instances`, because instances and placements have one writer ([ADR 0004](../../../docs/adr/0004-one-writer-per-object.md)). The placement function and its index are a new package, `internal/placer`, called from that controller's invocation (decision 3).
- **Releases.** Every slice here changes the seed. Release 4 exists only in tests, so a fresh store is acceptable, and nothing is carried forward. The supervisor chooses whether the piece rides in release 4 or takes release 5; this plan recommends one release for the piece, raised with slice 1. Only the supervisor raises `release.Version`, writes the seed and protocol pins and allocates codes.
- **The protocol pin moves once,** in slice 2, to version 11.
- **A second code track changes the store's write path** (per-tenant write budgets, in `internal/admission/admit.go` and `internal/fairq`). Slices 1 to 4 touch neither. "Files outside the scheduler's packages" names where the two meet.
- **The gate.** Stages 1 to 4, `typed-refs.sh` and `debug seed --check` for every slice. A passing check is not weakened; "Existing script steps that change" lists each one.
- **Tests stay minimal.** One new script, `scripts/scheduler.sh`, one step per slice, driving the binary from outside with fake nodes. New invariants of the store go into the store's conformance check, in Go.
- **Machines.** Every step runs on the laptop with fake nodes. The throughput step also runs once in a Linux container on the test VM, because the laptop's own file sync is not a Linux disk's. Nothing here needs the trial machine, the hypervisor or the home cluster.
- **Privacy.** The script and the logs name machines generically.

## Decisions for the owner

Each is recommended by the planner and taken for the build unless the owner overturns it.

### 1. Where the placement index lives, how it is rebuilt and how it is checked

- **A. In the control plane's memory, derived from the store.** One slot per node: free memory, free CPU, counts, flags, and the node's facts as small interned numbers. Rebuilt at start, before the first invocation, from three lists: nodes, session records, and instances in a holding state. Kept current from the change feed in commit order. Cost: the runtime gains a hook that runs before the first invocation, and the index is wrong for the time between a commit and the feed's delivery.
- **B. A table in the store, updated in each placement's own entry.** Always right. Cost: a second row written per placement, on the path that already bounds the rate.
- **C. No index; read the store per placement.** Cost: one indexed read per node examined.
- **Recommended: A,** with three checks. Admission is the guarantee (decision 4). `nextgen audit` rebuilds the index and compares it with the live one; a difference is an error with a code and fails any test. The store's conformance check gains `capacity`: no node's placed instances, in classes that are not oversubscribed, exceed its recorded capacity.

### 2. What is a store write and what is an observation

| Fact | Recommended | Why, and the cost |
|---|---|---|
| A keepalive | Observation, as today | The highest rate there is. Nothing is lost by its absence from history. |
| A node's capacity, CPU architecture and devices | Written when a Hello differs from the record | They change with hardware. Cost: one entry per change. |
| A node's site, and later its tier and lifecycle | Declared when the node is admitted; in the first build, on its token line | A node must not be able to claim a site to attract work. Cost: a reinstall elsewhere needs a new token line. |
| A node going away and coming back | Written, as a state of the node's session record, on the due time that expires the session | So "which nodes were away at 03:00" is a query and a re-placement's cause is a stored row. Cost: one entry per transition; a flapping node is held to the decision budget. |
| What a node is actually using | Observation | Not read by placement in this piece. |
| "This workload is not placed, and why" | A diagnosis, opened after a delay, changed only when the set of reasons changes | So the answer survives a restart and is in history. Cost: one entry per waiting workload per change of reasons. |

- **What this does to "why is this not placed".** The reasons are computed from the index, and the index is rebuilt from the store, so the answer is a function of stored state plus which sessions are open. After a start, until a node has opened a session, the answer for that node is "not known since the start", as [ADR 0028](../../../docs/adr/0028-evidence-outcomes-and-watches.md) requires.
- **To overturn the transition write:** the session's state stays in memory, and "why was this moved" names a due time with no stored row behind it.

### 3. One scheduler, or one per concern

- **A. One placement function, called by the one controller that writes instances.** Queue admission, rollouts and preemption are controllers of their own, each writing its own decision kind, and the instances controller reads those. The order between them follows from the declarations.
- **B. A scheduler controller that writes a "chosen node" decision, read by the instances controller.** Cost: two log entries per placement, which halves the rate.
- **C. Separate schedulers for services and jobs.** This is the split the origin names as Kubernetes' mistake.
- **Recommended: A.** "One scheduler" means one function, one index and one explanation for every kind of workload.

### 4. How a placement is made atomic with capacity, quota and other placements

- **Capacity is a precondition of admission, checked in commit order.** A decision that places an instance on a node is refused when the node's recorded capacity, less every instance placed there and every reservation, is short. The refusal has a code and names the figures.
- **The index holds a tentative reservation** from the moment an invocation proposes until the entry applies or is refused, so parallel invocations do not all choose one node.
- **Two decisions want the last slot:** the log orders them. The second is refused, its invocation ends having written nothing, the feed corrects the index, and the workload is invoked again by the change. It draws on the decision budget only when it writes.
- **Quota is a precondition too,** but checked when the workload is declared: a plan whose workloads would pass the tenant's quota for their priority class is refused, as Borg refuses a job at submission. This takes a side on ADR 0027's open choice, for services. A job is different: it is accepted, waits in its tenant's job queue, and is admitted by a decision (decision 9).
- **Cost:** admission reads the instances on one node for every placement. If that read shows in the measured rate, the sum moves to a row the applier keeps, which is a store change and waits for the other track to leave the write path.

### 5. Priority and preemption "by placing again"

- **Four priority classes,** a closed set: `critical`, `standard`, `batch`, `best-effort`. Default `standard`. No numbers.
- **Who may displace whom:** a class displaces only classes below it, and `critical` and `standard` never displace each other. This is the guard against cascades that Borg bands its priorities for.
- **How:** a workload that fits nowhere and may displace writes one decision of a new kind, `reservation`: the node, the amount, the instances to leave, and a due time. Admission counts the reservation against the node, so nothing else takes the room. The reservation is a declared read of the instances controller for each displaced workload, which stops that instance and places it again elsewhere with reason `preempted`, no backoff and no failure counted. When the room is free the waiting workload is placed and the reservation ends. A reservation not used by its due time ends by itself.
- **What "loses no work" can mean before memory images exist.** Three things, and only these: the displaced instance keeps its identity and address; it is told before it is stopped and has its `stop_grace`; and it is placed again at once where it fits, with the record saying it was displaced and by what. Its memory is lost. A job starts its run again. The script prints the run time lost. With a Pinned volume it cannot go elsewhere, so it is never chosen to leave.
- **To overturn:** "no preemption until memory images" removes slice 7's second half; a `critical` workload then waits with a diagnosis.

### 6. Several instances, spread and keeping apart

- `workload.instances`, an integer, default 1, with the `live` change effect. Instances are named `<workload>/0` to `/N-1`; scaling down stops the highest numbers first.
- One decision places every missing instance of a workload, so a workload of 100 instances is one log entry.
- **Spread:** by default the instances of one workload prefer different nodes, and it is a preference. `workload.apart` (`preferred`, `required`, `no`) makes it a rule. By node only in this piece; by a fact such as site in slice 6.
- **Limit, as in Kubernetes:** the rule is checked when placing, and nothing moves instances afterwards to restore it.
- **Everything that reads "the workload's instance"** reads every instance: the outcome converges when all are ready, the view prints a count, the retirement waits for all. The view keeps `instance.*` as instance 0, so one-instance scripts read what they read today.

### 7. Constraints and node facts

- **Facts are typed and closed in this piece:** `site`, `arch`, and from slice 11 `device`. `site` is declared on the token line. `arch`, memory and CPU are reported in the Hello.
- **A workload states constraints** in `workload.where`, a list of records: a fact, `is` or `is not`, a value. No expression language until a kind needs one, as the build plan already says of CEL.
- **The plan warns** when no node's recorded facts match. It is a warning, because the node may join later.
- **Not built:** operator labels with declared keys, zones, trust tier and lifecycle in policy.

### 8. The rate, and whether placements are batched

- The serial point is the log, not the placement function. With one entry per decision the rate is bounded by item 8 of "What exists today": on the order of 100 to 250 decisions a second (inference from earlier measurements, not yet run for placements).
- **A. Measure and report both rates:** the function alone, and placements committed. Change nothing in the store.
- **B. Let one decision name many workloads of one tenant.** Cost: ADR 0030's "an invocation names one object" and `decide.go`'s target rule both change.
- **C. One disk sync for a group of admitted entries.** Cost: it is the write path the other track is changing, and the design defers pipelining until a second member exists.
- **Recommended: A in this piece.** The demonstration prints where the time goes for one placement: the function, admission, the sync, the apply. With those four figures the owner chooses B, C or the build plan's second store, which "moves up if the scheduler's measurement shows the store limits placements".

### 9. Job queues, gangs and fair share

- **A gang is the instances of one job.** `workload.gang: yes` on a job with N instances means one decision places all N or none. No placeholder and no timeout. A gang across several workloads is not built.
- **A job queue is a tenant's line.** There is no queue object in this piece: each tenant has one line of waiting jobs, in commit order. Named queues inside a tenant come later.
- **Fair share follows the tenant tree,** by the same walk as the fair write queue: at each tenant, among its child tenants and its own line, take the one with the lowest dominant share of the cluster's capacity, weighted by `tenant.share` (default 1). A subtree shares its parent's share. A tenant's `quota` is a hard limit per priority class and bounds its whole subtree, as a parent queue's maximum does in YuniKorn.
- **No reclaim.** A tenant that took idle capacity keeps it until its jobs end. Kueue's default is the same. Cost: a late tenant waits for running jobs.
- **A new controller, `controller:queue`,** writes one decision per admitted job. The instances controller reads it, so the order is derived.

### 10. Rollouts over several instances

- **A new controller, `controller:rollouts`,** writes one `rollout` decision per workload revision: the target revision, the last good one, a state (`progressing`, `complete`, `held`) and a reason.
- **One instance at a time,** each waiting for ready for 10 s, as an outcome does today.
- **Held at the last good revision:** when an instance of the new revision is not ready by the progress deadline, the rollout is `held`, no further instance is replaced, and the failed instance is placed again with the facts copied from a sibling's placement at the last good revision. The declaration is not rewritten, and the failed revision is not tried again until the declaration changes.
- **Not built:** an objective other than readiness, surge above the declared count, and a rollout of a one-instance workload other than today's replace.

### 11. What a drain is before live moves

- `nextgen node drain NAME` closes the node to new placements, as a field of the node object written by the same writer as `node remove`. `--plan` prints which instance goes where and which stays, and writes nothing.
- Each instance without a Pinned volume is moved by starting its replacement elsewhere, waiting for ready, then stopping the old one. A one-instance workload is two instances for that time.
- An instance with a Pinned volume stays, and the drain says so by name: "cannot move: volume `data` is pinned".
- **Not built:** the memory, and the connection a client holds. Both need the MicroVM class.

### 12. How the scheduler explains itself

- For a workload not placed, the diagnosis and `explain` give: the number of nodes considered; a count per reason, from a closed list (class not offered, constraint not met and which, memory short, CPU short, device, closed, away, apart rule, quota, waiting in the job queue); and at most five nodes that came closest, each with its shortfall.
- The diagnosis stores the counts and the five names, at most 16 facts. `explain` computes the same at the current index.
- The choice of nodes examined is a function of the index and the workload's identity, so `explain` gives the answer the scheduler acted on.

### 13. The scheduler's own budget, and a burst

- **Nodes examined per placement:** in index order from a start derived from the workload's identity, until 32 that fit are found or every node is seen. Borg's relaxed randomization and Kubernetes' share of nodes scored are the precedents.
- **One answer per shape.** Waiting workloads with the same needs share an equivalence class. A change to a node wakes only the classes that node could now satisfy, and within a class only as many workloads as now fit, oldest first. This is the "wait that many objects share" the controller model's plan left to this one. Cost: the runtime gains a wait on a condition, keyed by class.
- **Workers:** the instances controller is limited to four of the runtime's six workers, so a burst of placements does not hold outcomes and diagnoses back.
- **Re-placement after a node goes away** is limited to one node's worth of instances per lease, for Borg's reason: many quiet nodes may be a partition.
- **Under a burst** the queue of waiting workloads is in the store (they are declared and have no instance), so nothing is lost by a restart, and the order is commit order within a class.

## Order of the slices, and why

Each slice is about three hours to build and one to check.

1. **A placement refers to its node.** First, because every later slice writes placements. No new behaviour for a person but one: a node's retirement waits.
2. **Capacity and fit.** The index, the Hello's figures, admission's check, and the wait.
3. **The rate, and why not placed.** The fleet tool, the two rates, the diagnosis. It comes before more features so that each later slice can be measured against it.
4. **A lost node's instances are placed again.** The transition write and the rate limit.
5. **Several instances, spread and apart.**
6. **Constraints and the site fact.**
7. **Priority classes, tenant quota and preemption by placing again.**
8. **A drain that starts before it stops.**
9. **A rollout held at the last good revision.**
10. **Jobs: a gang, the job queue and fair share.**
11. **A device as a fact, and the whole sentence of row F5.**

The build plan's piece ends at slice 7. Slices 8 to 11 are the four features it names as having "no piece above"; they are planned here because each is a few hours once slices 5 and 7 exist. The supervisor may cut them into a second piece.

If a slice stops: slice 1 stopping leaves names in decisions and every later slice still goes, by name. Slice 2 stopping stops everything. Slice 3 stopping loses the figure and the diagnosis, not the features. Slices 4 to 11 are independent of each other except 7 before 8 and 10, and 5 before 8 and 9.

| Row of the run's feature table | Slice | Shown, or narrowed and what is missing |
|---|---|---|
| F5, one scheduler for a service, a gang, a device, queues and fair share | 10, 11 | Narrowed. One placement function does all of it. Missing: a real device passed into a sandbox (the devices piece); a gang across workloads; named queues; reclaim. |
| 8, a site fact, latency between two nodes, a constraint, a call across sites | 6 | Narrowed. The constraint puts a workload at the right site. Missing: the call across sites and the injected latency, which need a data path between nodes (the mesh, with replication of Portable volumes). |
| 9, a critical workload on a full node, the lower one checkpointed and resumed | 7 | Narrowed. The lower one is displaced, placed again elsewhere and recorded. Missing: the checkpoint, so its memory is lost (memory image identity, then the MicroVM class). |
| 11, a new revision held at the last good one, and the record says why | 9 | Narrowed. Held on readiness. Missing: an objective other than readiness. |
| 5, a drain with a held connection, moved with its memory | 8 | Narrowed. The replacement is ready before the old one stops, in the control plane's record. Missing: the memory and the held connection (the MicroVM class and replication), and any client traffic between nodes. |

## Slices

### Slice 1: a placement refers to its node

- **Builds:** decision A, and step 1 of decision B. A third obligation for a decision's reference to a declared object it does not belong to. A row in the holds table: an instance in `placed` or `backoff` holds its node. `node remove` returns when the node's tombstone is written, or says what it waits for.
- **Done when,** in `scheduler.sh` step 1: (1) `get` of an instance shows its node as an identity with the name beside it; (2) `node remove` of a node with an instance prints that it waits for that instance, and the node reads `retiring` meanwhile; (3) the instance is placed on the second node and the first node then reads `retired`; (4) a new node under the old name has a new identity, and `get --at` of the instance before the removal names the old one; (5) a Pinned volume's instance goes to `waiting` and does not hold the node; (6) the conformance check passes.
- **Invariants:** a live instance in a holding state never refers to a retired node. A placement's node resolves at every read point at or after its entry. A node under a reused name never receives a report counted for the old one's instances.
- **Could go wrong:** the store's tombstone check or reference history may not take a third obligation without work in `internal/store` (not read). **Fallback:** keep the field a string of the identity, as decisions name their workload today, and read the hold through the index on `instance.node`.

### Slice 2: capacity and fit

- **Builds:** `workload.cpu`. Protocol 11: the Hello carries memory, CPU and architecture; the fake node gains `--memory` and `--cpu`. The session record stores them when they change. `internal/placer`: the index, its rebuild hook, feasibility, a score (fullest node that fits, ties by smallest name), tentative reservations. Admission's capacity check. A node that reports no capacity is weighed as today, by name.
- **Done when:** (1) three nodes of different sizes, and workloads go where they fit, shown by `view`; (2) a workload larger than any node waits and is placed when a larger node joins; (3) with the test hook that makes the index stale, a decision for a full node is refused with its code and figures, and the workload is then placed elsewhere; (4) `audit` rebuilds the index and reports no difference, before and after a restart; (5) twenty workloads applied at once onto nodes with room for exactly twenty leave no node over capacity, by the conformance check.
- **Invariants:** no committed entry places more on a node than its recorded capacity. The index after a restart equals the index before it. A refused placement writes nothing.
- **Could go wrong:** the capacity read in admission is slow with hundreds of instances on a node. **Fallback:** cap the read with the index's figure as a first test and read the store only when the index says it is close.
- **Score, for the owner:** fullest-first follows the design's consolidation. Emptiest-first is one line and suits a fixed fleet.

### Slice 3: the rate, and why not placed

- **Builds:** `nextgen fake fleet --nodes N`, one process holding N sessions. `nextgen debug place-bench`, the function with no store. The not-placed diagnosis and the explain section (decision 12). Equivalence classes and the shared wait (decision 13). A `--timing` line per placement in the server's figures.
- **Done when:** (1) a workload that fits nowhere shows its diagnosis with counts per reason and at most five nodes; (2) freeing one node's worth of room invokes only the workloads that now fit, shown by the invocation counters; (3) the throughput step prints the figures under "The throughput figure"; (4) the audit is clean at the end of the run.
- **Invariants:** the diagnosis's counts sum to the nodes considered. Work per change of one node does not grow with the number of waiting workloads that cannot use it.
- **Could go wrong:** N sessions in one process pass the laptop's limit on open files. **Fallback:** several fleet processes, and a smaller N stated.

### Slice 4: a lost node's instances are placed again

- **Builds:** the session record's `away` state, written at the due time that expires the session, and `joined` again on return. Instances without a Pinned volume on an away node are placed again after the lease, with reason `lost`; one with a Pinned volume stays, with R0111. The rate limit of decision 13. A returning node is told to stop what was replaced, as a replaced agent is today.
- **Done when:** (1) a fake node stopped with SIGSTOP is recorded away, and its instances appear elsewhere after the lease and not before; (2) continued, it is recorded joined and reports the old executions stopped; (3) five of six nodes stopped at once move one node's instances per lease, not all; (4) a 40-minute pause of the control plane writes no away record, as stage 2's step 9 requires of everything else.
- **Invariants:** an instance has at most one placement generation that counts. No instance is placed again for the control plane's own absence.
- **Could go wrong:** two copies run until the old node hears. That is the design's "Replace now" for stateless workloads; the script states the overlap it saw.

### Slice 5: several instances, spread and apart

- **Builds:** decision 6, and every reader of "the workload's instance".
- **Done when:** (1) a workload of six instances on three nodes is two on each; (2) `apart: required` with four instances and three nodes places three and says why the fourth waits; (3) scaling from six to two stops the four highest numbers; (4) the outcome converges only when all are ready; (5) deleting the workload retires it after all its instances stop; (6) stages 1 to 4 pass unchanged.
- **Invariants:** the instances of a workload have distinct names and addresses. A workload's retirement completes only when none of its instances holds anything.

### Slice 6: constraints and the site fact

- **Builds:** decision 7. `token add --site`. The plan's warning.
- **Done when:** (1) two fake nodes at two sites, and `where: site is home` puts the workload at the right one, in whichever order the nodes joined; (2) a constraint no node meets warns in the plan and waits with the reason counted; (3) a node cannot change its site by what it reports; (4) spread by site across two sites.
- **Invariants:** no placement violates a constraint of the revision it copies.

### Slice 7: priority classes, quota and preemption by placing again

- **Builds:** `workload.priority_class`, `tenant.quota`, the plan's refusal over quota, the `reservation` kind and decision 5.
- **Done when:** (1) a plan over its tenant's quota for a class is refused with the figures, and a child tenant is bounded by its parent; (2) on full nodes, a `critical` workload displaces a `batch` one, which appears on another node with reason `preempted`, no failure counted, and its address kept; (3) between the reservation and the placement, a third workload that would fit is refused the room; (4) `standard` does not displace `standard`; (5) a workload with a Pinned volume is never chosen to leave; (6) the script prints the displaced job's lost run time.
- **Invariants:** capacity reserved is never given to another. A displaced instance is placed again or waits with a diagnosis; it is never left stopped without a record. Quota in use never passes the limit at any index.
- **Could go wrong:** the quota sum over a subtree is slow. **Fallback:** quota for the workload's own tenant only, and the tree stated as a limit. This slice adds fields to the `tenant` kind, which the other track also changes: it starts after that track's seed change has merged.

### Slice 8: a drain that starts before it stops

- **Builds:** decision 11.
- **Done when:** (1) `node drain --plan` lists each move and each stay; (2) during the drain every workload with one instance has a ready instance at every moment, by the log's order of decisions; (3) a Pinned workload stays and is named; (4) the drained node receives no new placement; (5) `node remove` then completes at once.
- **Invariants:** a drain stops an instance only after its replacement was reported ready for 10 s, or says it cannot.

### Slice 9: a rollout held at the last good revision

- **Builds:** decision 10.
- **Done when:** (1) a good revision replaces four instances one at a time; (2) a revision whose process exits on start replaces one, fails, and the workload reads four ready at the last good revision, with the rollout `held` and its reason naming the diagnosis; (3) the declaration still reads the failed revision; (4) nothing retries it until a new revision is applied; (5) `explain` gives the chain from the changeset to the hold.
- **Invariants:** a held rollout never lowers the count of ready instances below the declared count less one.
- **Could go wrong:** admission may require a placement's copied facts to match the workload's current revision (not read to the end). **Fallback:** the failed instance is stopped and not replaced, and the view says three of four.

### Slice 10: jobs, a gang, the job queue and fair share

- **Builds:** decision 9.
- **Done when:** (1) a gang of four on nodes with room for three places none, with the reason; room for four places all in one log entry; (2) two tenants with equal shares and more jobs than capacity end with equal dominant shares within one job's size; (3) a tenant with share 2 gets twice; (4) a child tenant draws on its parent's share; (5) a service, a gang and a queued job are placed in one run by one function, shown by the cause on each decision.
- **Invariants:** a gang is never partly placed at any index. Among waiting jobs, the next admitted belongs to the tenant with the lowest weighted dominant share.

### Slice 11: a device as a fact

- **Builds:** the fake node's `--device`; a `device` row per device, written from the Hello; `workload.devices`, by model and least memory; Dedicated only; the placement names the device.
- **Done when:** (1) a workload that asks for a device goes to the node that has one; (2) a second asker waits, with the reason; (3) the whole sentence of row F5 in one run.
- **Invariants:** a Dedicated device is named by at most one placement that counts.

## The throughput figure

- **What is measured.** Placements committed a second: instance rows inserted with a node, counted from the log's indexes and commit times between the first apply and the last placement. Not the client's clock.
- **Sizes, each one short run:** 100 nodes and 1,000 workloads; 1,000 nodes and 10,000 workloads; 10,000 nodes and 10,000 workloads if the machine holds the sessions. Each on the laptop, and once in a Linux container on the test VM.
- **Three shapes, reported apart:** (a) one instance per workload, one changeset each, with eight distinct shapes of memory and CPU and nodes that fill; (b) 100 workloads of 100 instances, one decision each; (c) the placement function alone at 5,000 and 100,000 nodes, with no store.
- **Printed with it:** the nodes joined a second; the apply rate with no node (the store alone); refusals by the fair write queue; refusals by the capacity check; the four parts of one placement's time; the server's resident memory; the audit's verdict.
- **What was not exercised, stated beside the number:** no instance ran; fake nodes on the same machine; one store member; no gang, preemption or constraint unless the run says so.
- **Beside it, the table of [scheduler-placement.md](../../../docs/research/scheduler-placement.md), section 6,** with what a unit is and how it was made durable in each system.
- **What would make the number meaningless:** another track or the gate running on the laptop; a load tool that is itself the limit; every workload the same shape, so one answer serves all; nodes that never fill, so the refusal path never runs; an audit that is not clean; a store whose sync does not reach the disk (what the laptop's file sync guarantees was not read); a run so short that start-up dominates. The script refuses to print a rate when the audit fails.
- **Expected,** as an inference to be tested: shape (a) lands within the store's 101 to 168 commits a second, two entries per workload; shape (c) is three or more orders of magnitude above it.

## Codes asked for

Proposed; the supervisor allocates. R08 and P09 are free at `514e880`, and C0103 is asked for by the controller model's slice 4.

| Code | Slice | Meaning |
|---|---|---|
| D0110 | 2 | A decision places an instance on a node without the capacity. It gives the node's capacity, what is placed and reserved, and what was asked. |
| D0111 | 1 | A decision names a node that is retiring, closed, or not live. |
| C0104 | 2 | The placement index differs from one rebuilt from the store. It names the node and both figures. |
| R0801 | 3 | No node fits. Facts: nodes considered, a count per reason, up to five nearest. |
| R0802 | 7 | Displaced by a workload of a higher priority class, and placed again. |
| R0803 | 8 | Cannot be moved off a closed node: a Pinned volume. |
| R0804 | 9 | The rollout is held at the last good revision. |
| R0805 | 10 | The job waits in its tenant's job queue. Facts: its place and its tenant's share. |
| R0806 | 10 | The gang cannot be placed whole. |
| P0901 | 7 | The plan passes the tenant's quota for a priority class. |
| P0902 | 6 | A constraint names a fact that does not exist. |
| W0802 | 6 | No node's recorded facts match the constraint. A warning. |

## Seed and store changes by slice

| Slice | Seed | Store, entry and protocol |
|---|---|---|
| 1 | `instance.node`, `placement.node`, `volume_node.node` become references to `node`; each row gains `node_name` and `incarnation`. | A third obligation in the reference rows. A row in the holds table. Fresh store. |
| 2 | `workload.cpu`. `node_session` gains `memory`, `cpu`, `arch`. | Protocol 11: three Hello fields. The protocol pin moves. |
| 3 | The workload's diagnoses gain R0801. The instances controller's declaration gains its condition wait. | None. |
| 4 | `node_session.state` gains `away`. `placement.reason` gains nothing (`lost` exists). | None. |
| 5 | `workload.instances`, `workload.apart`. | None. |
| 6 | `node.site`; `workload.where`. | The token file's line gains a site. |
| 7 | `workload.priority_class`; `tenant.quota`, a record per class; a decision kind `reservation`; `placement.reason` gains `preempted`. | None, unless the quota sum needs a kept row. |
| 8 | `node.accepts` (`open`, `closed`); `placement.reason` gains `drain`. | None. |
| 9 | A decision kind `rollout`; a declaration for `controller:rollouts`. | None. |
| 10 | `workload.gang`; `tenant.share`; a decision kind `queue_admission`; a declaration for `controller:queue`. | None. |
| 11 | A decision kind `device`; `workload.devices`; `placement.device`. | Protocol 11 gains a devices list, if slice 2 has not shipped; else version 12. |

Every row needs a fresh store. Release 4 exists only in tests, so none is carried forward.

## Files outside the scheduler's packages

The scheduler's own: `internal/placer` (new), `internal/controllers/instances.go`, and new files `queue.go` and `rollouts.go` beside it.

| File | Slices | What changes | Meets the write-budget track |
|---|---|---|---|
| `internal/admission/decide.go` | 1, 2, 7 | one call each to a new `capacity.go` and to the node-reference check | medium, if that track charges decisions inside `Decide` |
| `internal/admission/holds.go` | 1 | one row | none |
| `internal/admission/evaluate.go` | 6, 7 | the plan's warning and the quota refusal, each a call to a new file | low |
| `internal/admission/admit.go`, `internal/fairq` | none | not touched | that track's |
| `internal/entry/entry.go` | 1 | the third obligation | low |
| `internal/kinds/seed.go` | all | the table above | medium: both add fields to `tenant` (slices 7, 10) |
| `internal/store/apply.go`, `refs` reads | 1 | the third obligation, if the fallback is not taken | medium: it is the write path |
| `internal/store/conformance/conformance.go` | 1, 2 | two checks | none |
| `internal/nodeproto/schema.go`, `check.go` | 2, 11 | Hello fields, version 11 | none |
| `internal/session/session.go` | 2, 4 | capacity kept with the Hello; the away transition | none |
| `internal/agent` | 2 | the real agent reports memory and CPU | none |
| `internal/fakenode`, `cmd/nextgen/fake_run.go` | 2, 3, 6, 11 | flags and the fleet mode | none |
| `internal/controllers/runtime.go` | 2, 3 | the hook before the first invocation; the condition wait; a worker limit per controller | none; the controller model's slices 3 to 5 are in the same file |
| `internal/view`, `internal/cli`, `internal/api` | 3, 5, 8 | the explain section, the instance count, `node drain` | high in `cli.go`'s command table: new commands go in a file of their own |
| `cmd/nextgen/server.go` | 2 | wiring, in a function of its own | high |

Slices 1 to 4 keep out of `admit.go` and `internal/fairq` entirely. The one shared hot spot is `decide.go`: this piece adds calls, never logic, there.

## Existing script steps that change

By reading the scripts; none was run against the change.

1. **`stage4.sh`, the step that runs `node remove`,** and **`typed-refs.sh`, step 4, sub-step 7:** each expects "retired node object" from the command. With slice 1 the node is retiring until its instances have left. The command waits for the tombstone, as `apply` waits for convergence, and prints the same line. The same strength: the script still requires the object to be retired when the command returns, and it now also proves the wait.
2. **`stage2.sh`, step 9L,** whose comment says placement takes the smallest name: fake nodes that report no capacity are weighed by name, so the step runs as written. The comment gains "among nodes that report no capacity". No check changes.
3. **`stage2.sh`, step 8,** the release and protocol numbers the overlay matches, if the supervisor raises the release or when the protocol becomes 11. They follow the constants, in the supervisor's commit.
4. **`controllers.sh`, steps 1 and 2,** lines that expect "instance pg/0, placed on node NAME": the name is copied onto the row, so the text is unchanged.
5. **Any step that prints `get` of an instance or a placement in full** shows an identity where it showed a name, with the name beside it. A step that reads `instance.node` through the view still gets the name.

Added, and changing nothing: `scheduler.sh`. The audit that existing scripts run before a server stops gains the index comparison.

## What this means for the ADRs

- **A new ADR, 0031, "One placement function over an index in memory, with capacity admitted in commit order".** Its decision, in sentences: "The scheduler is one function called by the controller that writes instances. It reads a packed index of nodes held in memory, derived from the store and compared with it by the audit scan. Capacity is a precondition of admission, so the index is never the guarantee. A node's capacity and facts are written when they change and its going away and return are written as transitions; keepalives are not. Quota is checked when a workload is declared, and a job is admitted from its tenant's job queue by a decision, in order of dominant share down the tenant tree. A gang is one decision. Room for a displacing workload is held by a reservation, which is a decision."
- **ADR 0008,** under the three obligations, a fourth line: "**Held by.** A decision refers to a declared object it does not belong to, such as an instance's node. It never blocks the target's delete. The target's retirement waits while the decision is in a holding state, and afterwards the reference is evidence." And its first-build paragraph loses "Every decision's node is a name string" once slice 1 lands.
- **ADR 0014,** after "a new node object is made under the name, with a new identity": "A node object is one enrolled machine: its identity lasts as long as its node key, and its name is reused by the next. In the first build a takeover with a new key under an existing name still keeps the node object; decisions tell the two machines apart by the agent incarnation they copy."
- **ADR 0027,** Open, "Whether quota is charged when declared objects are admitted": "Taken for services: a plan over its tenant's quota for a priority class is refused. A job is charged when its job queue admits it."
- **ADR 0030,** Decision, "An invocation names one object": add "A controller may register a wait on a named condition, and the runtime wakes only the objects whose condition a change could satisfy." And Consequences: "Each controller has a limit of workers."
- **`docs/design.md`, Scheduling:** the four priority classes by name; "a job queue is a tenant's line"; and the first-build limits listed below.
- **`CONTEXT.md`:** new terms **Placement index**, **Reservation** (Avoid: nominated node, placeholder), **Dominant share**, **Fact** (Avoid: label, taint). **Node** gains "one enrolled machine".
- **`docs/build-plan.md`:** the scheduler's entry names the eleven slices, and the four features "with no piece above" point at slices 8 to 11.

## What an independent verifier should attack

About an hour each. Each names the command that shows a defect.

1. **Overcommit.** Race applies, restarts and node joins against nodes with room for exactly N. `debug conformance` shows any node over capacity.
2. **A stale index.** Kill the server between a commit and the feed's delivery, restore, compact the log past the feed. `audit` shows any difference.
3. **A reference to a node that is gone.** Remove, rejoin under the name, take over with a new key, restore with the node lost. `get --at` and the reference listing show a placement resolving to the wrong object.
4. **Two copies.** Stop a node, let its instances move, continue it. Its log shows whether it was told to stop, and how long both ran.
5. **A reservation that leaks or is stolen.** Kill the server between the reservation and the placement; delete the displacing workload meanwhile. The conformance check shows room held by nothing.
6. **Quota at the edge.** Two plans that each take the last unit, across a restart, and a child tenant under a parent at its limit.
7. **A gang half placed.** Crash at every point of the gang's decision; shrink the fleet while it waits.
8. **The explanation.** A workload whose stored reasons disagree with `explain` at the same index; a count that does not sum.
9. **A herd.** 10,000 waiting workloads and one node freed: the invocation counters show how many ran.
10. **The figure.** Rerun the throughput step with one shape, with the load tool throttled, and with the audit failing, and see whether the script still prints a rate.
11. **A partition read as failure.** Stop most nodes at once; pause the control plane for 40 minutes. The log shows what was placed again.
12. **A rollout that loops.** A revision that is ready for 9 s and then exits.

## Limits left short of the design

- **No instance moves with its memory,** in a drain or a preemption. Both stop and start.
- **No call crosses nodes.** There is no mesh, so a site is a fact for placement and nothing more.
- **Fake nodes for every step.** The real agent reports its capacity and nothing else new is run on it.
- **CPU is counted and not enforced** on a node.
- **Memory is never oversubscribed, for any class.** The design packs batch and best-effort tighter.
- **A node object is still a name slot on the takeover path** (decision B, step 2).
- **Facts are a closed list.** No operator labels, zones, tier or lifecycle in placement.
- **A gang is one workload; a job queue is one tenant's line; nothing is reclaimed.**
- **A device is a reported fact.** Nothing is passed into a sandbox.
- **No consolidation, autoscaling or machine provider.** Nothing moves an instance to pack better or to restore spread.
- **One placement per log entry and one sync per entry** (decision 8).
- **The holding states and the reason list are code,** not part of a kind.
- **One control-plane member.** The index is the leader's; what a new leader does is rebuild it.
- **Cut-off behaviour is two cases:** an instance with a Pinned volume stays, and every other is replaced after the lease.

## Not determined

- Whether the store's reference rows and tombstone check take a third obligation without a change to the applier. `internal/store` was not read.
- Whether admission lets a placement copy facts from a revision other than the workload's current one (slice 9).
- What the laptop's file sync guarantees for the store's log, and so what "committed" means for the laptop's figure.
- How many sessions one process can hold on the laptop.
- The cost of the capacity read in admission with hundreds of instances on a node.
- Whether any gate step other than those listed reads a node's name from a decision row's raw fields.
- Whether `controller:sessions`, which is not on the runtime, can write the away transition with a cause, or must move onto the runtime first.
- How a Portable volume changes any of this. None exists in the first build.
- Whether the write-budget track charges a controller's decisions inside `Decide`. If it does, the capacity call and its charge meet there.

## Assumed, for the owner to overturn

1. **A placement refers to its node by identity, held while the instance is there** (decision A). To overturn: slice 1 goes.
2. **A node object is one enrolled machine, and its name is the slot, in two steps** (decision B). An outside reviewer and the design's lean disagree on this; the plan sides with the reviewer on meaning and with the design on what is built now.
3. **The scheduler is a function inside `controller:instances`, not a controller of its own** (decision 3). To overturn: a `chosen node` decision kind and two entries per placement.
4. **The index is in memory and admission is the guarantee** (decisions 1 and 4).
5. **A node going away and coming back are log entries** (decision 2). To overturn: one branch, and the cause of a re-placement names a due time only.
6. **Quota is charged when a service is declared.** This settles an open choice of ADR 0027 for services.
7. **Four priority classes; `critical` and `standard` never displace each other; nothing with a Pinned volume is displaced** (decision 5).
8. **"Loses no work" is narrowed to identity, address, notice and immediate placement, with the memory lost.** **Departs from the origin**, feature 9, until memory images exist. The script says what was lost.
9. **A drain starts the replacement before it stops the old instance, and cuts held connections.** **Departs from the origin**, feature 5, until the MicroVM class.
10. **Fair share is weighted dominant share down the tenant tree, with no reclaim, and the job queue is the tenant** (decision 9). To overturn toward named queues: a `job_queue` kind and a reference from the job.
11. **A gang is the instances of one job.**
12. **The site is declared on the token line; hardware facts are reported** (decision 7).
13. **Fullest node first.** To overturn: one line, emptiest first.
14. **Placements are not batched in this piece, and the figure is reported with the store as its bound** (decision 8). The owner chooses the next step from four measured parts.
15. **Slices 8 to 11 are planned here though the build plan gives them no piece.** This is not a reorder: they follow the piece's own scope. To overturn: the piece ends at slice 7.
16. **One release for the piece, on a fresh store; protocol 11 in slice 2.**
17. **32 fitting nodes are enough to choose from; four workers for the instances controller; one node's worth of re-placement per lease.** None is measured.
18. **A new code family is not needed:** the codes fit D, C, R, P and W.
