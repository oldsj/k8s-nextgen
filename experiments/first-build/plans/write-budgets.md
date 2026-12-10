# Per-tenant write budgets, with the runaway writer

This piece gives each tenant a write budget that admission enforces, and a usage figure charged to it, and measures what a runaway writer costs with and without one. It builds the write-rate part of [ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)'s control-plane quota, which the first build has so far carried as a fair write queue and an unused metering hook. When it is done:

- Every committed entry is charged to one tenant: its size in bytes and one entry, under the actor that wrote it, in one of two shares, changes (people and agents) or decisions (controllers). The charge is derived from the entry by the applier, so a rebuild from the log reaches the same figures.
- `nextgen usage --tenant T` prints what T and its subtree have been charged, by share and by actor, and what each budget holds now. A token below the root reads its own subtree's usage and gets the not-found answer for a sibling's.
- A tenant may have a budget for each share, in bytes of log a minute. A changeset or approval that would start while its budget is below zero is refused with Q0102 and a time to retry. A delete, a tombstone, a stop and a change to a child's budget are charged and never refused.
- A child's budget is carved from its parent's, so a subtree never writes more than the budget at its top, and siblings with budgets of their own cannot spend each other's.
- A controller's decision about a tenant's object is charged to that tenant's decisions share. Only a decision that makes something new is held when the share is spent, and the controller decides again from current state when it refills; no worker waits.
- `scripts/write-budgets.sh` runs the runaway writer of [research/operating-a-small-cluster.md](../../../docs/research/operating-a-small-cluster.md), section 6: six objects deleted and recreated every 5 s, and a ten times faster one, each without and with a budget, and prints log bytes a minute, the store's size after its log is compacted, and another tenant's write and read latency at the median and the 99th percentile.

It is planned at commit `514e880`. It is a prototype of the design, and the owner leans toward a clean rewrite afterwards. So each slice names the invariants its script steps prove, in sentences that do not depend on this code.

Left out, with the reasons under "Limits left short of the design": retention of the store's own history, so the store still grows without bound, now at a bounded rate; quota on objects, compute and volumes charged at admission ([ADR 0027, Open](../../../docs/adr/0027-admission-and-idempotent-requests.md#open)); a diagnosis that names a runaway writer; weights in the fair queue; a budget on reads and queries.

**The feature table's row F6** reads: "A tenant below another has its own view, a quota it cannot exceed at admission, and a usage figure charged to it." Stage 3 showed the own view. This piece shows a quota it cannot exceed at admission for one resource, the control plane's log, and a usage figure charged to it for that resource. Left to "quota at admission": a count of objects, instances, CPU, memory and volume bytes charged when declared objects are admitted, with ADR 0027's open choice; query cost per tenant, which waits for query workers; history storage. After this piece the row is still narrowed, to "write budgets and usage for the control plane's log only".

## What exists today, checked against the code

Read at commit `514e880`. Nothing was run for this plan.

1. **The fair write queue is the only per-tenant control on writes.** `internal/fairq/fairq.go` gives one turn at a time, chosen from the root down, least recently served first. An actor with four turns waiting is refused at once (`OverShare`), formatted as Q0101 with HTTP 429 and `Retry-After` in `internal/api/server.go`. It orders writes; it bounds no rate. A tenant that is the only writer gets every turn, about 240 small changesets a second in `stage1.sh` step 10.
2. **The write path.** `POST /v1/apply` reaches `Admitter.Apply` (`internal/admission/admit.go`), which calls `turn`, then `run`: `ancestors` reads the tenant's path for the queue, `fairq.WaitIn` waits for the turn, a fresh view is opened, the turn's function evaluates the changeset and builds the entry, `run` encodes it and refuses P0603 over `entry.MaxBytes` (8 MiB), then `Commit` stamps the commit time and the running time (`internal/store/store.go`, under the store's lock) and waits for the apply. `Decide` (`decide.go`) uses the same `run`, keyed by the target's tenant and the controller as actor. So every entry but the seed and enrolment passes one function, `run`, one at a time, after the entry before it has applied.
3. **The budgets that exist are per request, not per tenant.** The read budget (`store.Budget`: rows and time; `store.ScanBudget` for the server's own walks) refuses R0101 with 422. P0602 refuses more than 1,000 changes in one changeset, P0603 an entry over the cap, P0601 the schema budget, P0604 the number of tenants. Nothing counts what a tenant has written.
4. **The metering hook is unused.** `authz.Meter` (`internal/authz/authz.go`) is an interface with one method, `Write(tenant, rows, bytes)`. Nothing implements or calls it. ADR 0022 and `design.md` (Build path) say the first build carries "metering hooks on every resource"; the code has this one, dead.
5. **The entry already names its tenant and its writer.** `entry.Changeset`, `entry.Approval` and `entry.Decision` each carry `Tenant`; a changeset carries `Writer` and `Agent`, a decision `Controller`. Bootstrap and finalize entries belong to the release. A migration's move rows may be in tenants below the changeset's, but the changeset's tenant is the one that declared the kind. The applier receives the raw payload (`applier.Apply(tx, index, payload)` in `internal/store/apply.go`), so it knows each entry's size without the entry saying it.
6. **Time.** Each entry carries `Time` (wall clock) and `Running`, the cluster's running time, which continues across restarts and does not run while the control plane is stopped or paused (`internal/runclock`). The applier writes both to `store_log` and halts if either goes back.
7. **A deleted and recreated object costs rows that are never removed.** `writeRow` keeps a retired object's row in its kind's table with state retired, and every revision in the kind's history table. A delete of an object nothing holds is one entry with a retire row and a tombstone row; a recreate under the same name is admitted at once, because the name lookup reads live objects only, and gets a new identity. With a node, each cycle also costs decisions: a placement and an instance for the new object, and a stop, an outcome and a tombstone for the old one (the exact count per cycle was not measured). Nothing deletes a history row, a retired row, a stored request reply or a decision ([ADR 0008](../../../docs/adr/0008-identity-references-and-deletion.md): "tombstones grow without bound"; [ADR 0027, Open](../../../docs/adr/0027-admission-and-idempotent-requests.md#open): stored results are kept for ever).
8. **What "compaction" means today.** Only the Raft log is compacted. At each snapshot, every 10,000 entries by default (`--snapshot-every`), the live segments wholly below it are sealed into `raft/history/`, never deleted, until retention removes the oldest past 7 days or 8 GB (`internal/store/raftlog`, `--log-keep-age`, `--log-keep-bytes`). Each snapshot writes a whole copy of the database. The SQLite file never shrinks: there is no history retention, no vacuum, and the file was not made with incremental auto-vacuum. So the store's size after compaction is the database, plus the sealed log, plus the newest snapshots.
9. **`nextgen status` shows no sizes.** It shows indexes (`first`, `last`, `snapshot`, `log_kept_first`), WAL frames and checkpoint counts, and the count of decisions, but no bytes of log, database or snapshots, and nothing per tenant.
10. **`nextgen load`** (`internal/cli/test.go`) runs N writers that each put new objects named `PREFIX-W-I` as fast as admission allows, optionally pausing after each reply, and honours the retry time in a 429's message. It never deletes. `apply --timing` prints one request's time.
11. **Controllers wait in a worker.** The runtime's invocations send decisions through `decider.Do` (`internal/controllers/runtime.go`, line 586), which waits out a Q0101 refusal and resends with the same request ID. Six workers serve every controller. So a refusal that a controller waits out holds one of the six for its length.
12. **Who writes a tenant object.** A tenant `demo` is an object of kind `tenant` in its parent, so a change to it is a write in the parent, by whoever may write there. In the first build only tokens at the root write; a token below the root reads only.

## Decisions for the owner

Each is recommended by the planner and taken for the build unless the owner overturns it. Each ends with what overturning it costs.

### 1. What a write budget counts

- **Options:**
  - **Entries.** One a changeset or decision. Simple, and it bounds turns and log syncs. Blind to size: one 8 MiB migration costs what a one-field update does.
  - **Changes (rows).** Closer to size, but an update of one large list costs one row.
  - **Bytes of log.** The entry's encoded size. This is what fills the log, the sealed history and, roughly, the history tables, since every revision is kept in both. It is a pure function of the entry, so every member and a rebuild compute the same charge.
  - **Bytes kept after compaction.** What the store's files grow by. Closest to the real cost, but it depends on SQLite's pages and on when a checkpoint or snapshot ran, so two members, a rebuild and the planned in-memory store would each charge differently. Admission cannot know it before the entry applies.
- **Recommended: bytes of log, with a fixed 1 KiB added to each entry.** The fixed part stands for what every entry costs whatever its size: the log record's 64 bytes of checksum and chain, its sync, a `store_log` row, a changeset or decision row, a request row. On `stage1.sh`'s entries the kept log measured 1.3 to 1.4 KB an entry ([ADR 0009](../../../docs/adr/0009-sqlite-under-raft-in-process.md)), so a small entry is charged about what it costs on disk, and a run of small entries is not free. The entry count is kept beside the bytes in the usage figure, for display.
- **Over what window: a level on the running clock, like a bucket that refills.** A budget is a rate, R bytes a minute, with ten minutes of it in hand (C = 10 R). The level starts at C, falls by each entry's charge, and rises at R per minute of running time, never above C. A refusable write is admitted while the level is above zero, and its whole charge is taken, so the level can go below zero by one entry. The bound: in any span of T minutes of running time, the refusable entries charged to one budget total at most C + R × T + one entry (at most 8 MiB + 1 KiB).
- **Rejected: fixed windows** (per minute or per hour). A writer gets two windows' worth at each edge, and a window's start has to be agreed. **Rejected: a sliding window over stored entries.** It needs a scan of the window's rows per admission, and a parent's window over many children's rows is too slow.
- **Cost:** two numbers per share where a count would be one, and a person must read a budget in bytes; `usage` prints "about N small changesets" beside it. To overturn toward entries: the charge function returns 1 and R counts entries; nothing else changes.

### 2. Where it is charged in the tenant tree, and how a parent bounds its children

- **Options:**
  - **A. The writing tenant only.** Each tenant's budget bounds its own writes. A tenant that may create children multiplies its budget by making them, unless their budgets are checked against something.
  - **B. The writing tenant and every ancestor, each from its own level.** A parent's budget bounds its whole subtree at once. Cost: one runaway child empties its parent's level, and then every sibling's writes are refused too, which is the harm the budget is meant to stop. It also costs d updates per entry, one per level.
  - **C. The nearest tenant at or above the writer that has a budget, with each child's budget carved from its parent's.** A tenant with a budget of its own is charged to it alone. A tenant without one is charged to its nearest ancestor that has one, sharing it with every such sibling below that ancestor. A budget set on a tenant must fit: the budgets of a tenant's nearest budgeted descendants may total no more than its own, refused at plan time otherwise (P0605). The tenant's own level refills at its budget less what its budgeted descendants hold, so the subtree's total never passes its top's budget.
- **Recommended: C.** Isolation between siblings is bought by giving each a budget of its own, which is the parent's decision to make, as quota in the design is handed down the tree. One level is read and one updated per entry, whatever the depth.
- **Cost:** unbudgeted siblings share one level and can starve each other's writes. A plan that sets a budget walks the subtree of the nearest budgeted ancestor to sum its descendants' budgets, up to 20,000 tenants under the server's scan budget; rare, but not free. To overturn toward B: the applier and admission walk every level; the sibling harm comes back.

### 3. What happens at the limit, and for whom

- **Options:** refuse, with a code and a time to retry; delay inside admission until the level allows; admit and report.
- **Delay is rejected.** Admission is one turn at a time. A request delayed inside its turn would hold the turn and stop every tenant's writes; one delayed before its turn holds a connection and a place in the queue. **Admit and report** is the fallback if refusal breaks something, and is what slice 1 does.
- **Recommended: refuse, never store the refusal, and say when to retry.**
  - **A person's changeset or approval, and an agent's:** refused with Q0102 and HTTP 429, naming the tenant charged (which may be an ancestor), the level, the charge, and the time the level will be above zero, with `Retry-After`. Nothing is proposed, nothing is written, and the request ID stays unused, as for every rejection ([ADR 0027](../../../docs/adr/0027-admission-and-idempotent-requests.md)). The check is made twice: once before the request joins the fair queue, so a tenant in debt takes no turns at all, and again inside the turn, after the entry is encoded, against the state that includes every earlier entry. Only the second decides.
  - **A controller's decision about the tenant's object:** charged to the tenant's decisions share (decision 4). When the share is below zero, a decision that inserts a row (a placement, an instance, a diagnosis, a certificate) is held with Q0103 and a running time at which the share is above zero. The runtime sets a due time then and invokes the controller again from current state, as the damping rule does for a held decision (controllers plan, slice 4). No worker waits, and nothing is queued: the decisions in between are skipped.
  - **A node's report that leads to a decision:** reports are not in the log and are not charged. The decision they lead to is charged as any decision. One that records an end (an instance exited, a volume set aside or lost) is never held; one that starts something again (a restart's new instance) can be held.
  - **The release's entries** (the seed, enrolment, finalize) and `node_session` decisions are not charged to any tenant's budget. Their bytes are counted under the root's usage, as the release's.
- **Cost:** a tenant that is refused must retry; `nextgen load` already honours the retry time. A held placement delays the tenant's own workloads, never another tenant's.

### 4. Whether a controller's decisions are charged to the tenant, and what is never refused

- **Recommended: yes, to the tenant of the object the decision is about, from a share of their own, as the controllers plan recommended.** A tenant's writes cause decisions: one workload deleted and made again costs a placement, an instance, a stop, an outcome and a tombstone. If those were free, a tenant would multiply its writes through the controllers. Charging them also gives the bound across objects that the damping rule, which is per controller and object, leaves open: a controller looping on 5,000 objects writes up to 167 decisions a second under damping alone.
- **A share of their own,** so a tenant's people cannot spend what its controllers need, and the reverse: a tenant that spent one shared level on applies would leave its instances' ends unrecorded and its retirements unfinished.
- **Never refused, and always charged** (one function in admission, `alwaysAdmitted`, so the list can change in one place):
  - a changeset whose every change is a delete;
  - a changeset whose only changes are to child tenants' budget fields, so an administrator can always slow a child down or let it go;
  - a decision whose rows are only tombstones, retirements, an instance's update to an ended state, a volume record's update to aside or lost, or a diagnosis's update that closes it;
  - every `node_session` decision, and every entry by the release's actor.
  Such an entry can take the level below zero. The level is then held at no lower than minus C, so one mass teardown costs the tenant at most twenty minutes of refused writes, not hours.
- **Everything else from a controller is refusable only if it inserts a row.** An update that is not on the list above (an outcome's progress, a diagnosis opened again) is charged and admitted. A loop of such updates is bounded per object by the damping rule and shows in `usage` under its controller; it pushes the share into debt and so delays the tenant's next placement.
- **Cost:** a tenant in debt converges late, and its new workloads wait. To overturn toward "every decision refusable but the list": one line in `alwaysAdmitted`. To overturn toward "decisions are free": the decisions share is never checked; the bound across objects is gone.

### 5. How the budget is stored, so that admission stays deterministic and a replay reaches the same figures

- **Recommended: the applier keeps the levels and the usage in the store, derived only from each entry and the state before it.** For each entry the applier finds the tenant charged (decision 2), from the tenants' budget fields as they stood before the entry, and in the same transaction:
  - adds the entry's bytes and one entry to `store_usage` under (tenant, actor, share);
  - moves that tenant's level in `store_budget` to the entry's running time (refill), subtracts the charge, and clamps it to [−C, C].
  Admission reads the one level row in its fresh view inside the turn, refills it to the running clock's current reading, and admits while it is above zero. The store stamps the entry with a running time no earlier than admission's reading, so the level the applier computes before charging is at least the one admission saw. So an invariant holds that anyone can check from the log alone: **no refusable entry was committed while its level, at its own running time, was zero or below.**
- **Refusals are not replayed.** They are not in the log, as ADR 0027 decides for every rejection. What a replay reproduces is the levels and the usage, and the invariant above. `debug conformance` gains a check that a rebuild reaches the same rows; `nextgen debug budgets --dir D` reads the kept log offline and checks the invariant (slice 2).
- **No entry-format change.** The charge is derived, not carried. An entry cannot carry its own size anyway.
- **Rejected: counters in admission's memory, rebuilt at start.** They work, but are a second copy of what the store can hold, and the rebuild must read the window's entries at every start.
- **Rejected: a charge written into the entry by admission.** It changes the entry format, and the entry would carry a figure the applier must trust.
- **Cost:** one or two more row writes per entry on the apply loop (not measured; small next to the entry's own rows). The rule is code: a release that changes it changes the levels a replay of old entries computes. Since refusals are not stored nothing breaks, but `debug budgets` must apply the rule of the release that wrote each entry, which the first build does not keep (Limits).

### 6. What a restart does to a window

- **Recommended: nothing.** The level and its running time are rows, so a restart neither forgets a debt nor grants a burst. The running clock does not run while the control plane is stopped, so a level does not refill during an outage either: a tenant in debt at a crash is still in debt for the same running time after start.
- **Cost:** a tenant cannot wait out a debt by waiting for an outage, nor gain from one. On wall time instead, a long outage would refill every level. To overturn: refill on commit time; one field read in the refill.

### 7. The usage figure, and who may read it

- **Recommended:** `GET /v1/usage?tenant=T` and `nextgen usage --tenant T` print, for T and each tenant below it: entries and bytes charged since usage was counted, by share; the three heaviest actors in each share; each budget's rate, its level now and, when below zero, when it will be above; and the refusals and holds since the process started (in memory, so a restart zeroes them, and the output says since when).
- **Who reads it:** the tenant's own read-only token, for its subtree; an admin on any ancestor. A sibling's token gets the not-found answer, decided before any read whose cost depends on the tenant, as for every other read below the root. Usage is a measure of a tenant's activity, so it is a channel between tenants if a sibling can read it.
- **Status:** `status` gains `budget_refusals`, `budget_holds`, and the sizes in bytes of the database file, its WAL, the live log, the sealed log and the snapshots, so the script and a person read them without `du`.
- **Cost:** none in the log. The heaviest actors are a sort of a tenant's usage rows at each read.

### 8. How the budget is changed, and by whom

- **Recommended: two fields of the tenant kind, `write_budget` and `decision_budget`, each an integer in bytes a minute, 0 meaning none of its own.** A tenant object lives in its parent, so changing it is a write in the parent, by whoever may write there, and is charged to the parent's changes share (but never refused, decision 4). A tenant's own administrator cannot raise its own budget. In the first build only tokens at the root write, so only root administrators change budgets.
- A change takes effect at the entry that makes it. The level keeps its value, clamped to the new [−C, C]. P0605 refuses a value that does not fit decision 2's rule, or is negative.
- **Cost:** a seed change, the tenant kind's fields 3 and 4. To overturn toward a kind of its own (`budget` objects per tenant): a new seed kind, a reference to the tenant, and a lookup per entry.

### 9. Defaults

- **Recommended: no budget anywhere by default.** Every tenant is charged and has a usage figure, and none is refused until someone sets a budget. Normal use has not been measured, so any default is a guess, and a wrong one breaks the gate: `stage1.sh` step 10 writes about 240 changesets a second for 6 s in one tenant, and `stage3.sh` writes migrations of up to 4 MiB.
- **The demonstration's budgets are set from slice 1's measurement:** a tenth of what the slow runaway writes without one, in each share, so the expected effect is a tenfold cut and the prediction can fail.
- **Departs from the origin in emphasis.** The origin gives each tenant "its own … quota"; here a tenant has a quota only once its parent sets one. To overturn: a cluster default, such as a budget on each new child of the root, is one field on the release's seed for root's children, after normal use is measured.

### 10. What the runaway writer needs beyond a rate

- **The finding:** the runaway of the research note is a growth problem, not a latency problem. Six objects every 5 s is 2.4 changesets a second plus their decisions, perhaps 10 to 20 entries a second (an estimate, slice 1 measures it), a tenth of what one member commits. The fair queue already keeps another tenant's apply within about two turns. What does not stop is growth: every cycle adds a retired row, its history rows, its decisions, a request reply and a few KB of log, none ever removed. At 1.4 KB an entry and 15 entries a second, that is about 1.8 GB of log a day, so the 8 GB default keeps four or five days of the whole cluster's log instead of the days it would keep otherwise: a runaway shortens every tenant's kept history. The database grows by about as much again, and does not shrink.
- **What a budget does:** it bounds the rate of growth per tenant, and so the sum of budgets bounds the cluster's. It does not bound the total.
- **Options for the total:**
  - **A. Leave retention to its own piece.** The demonstration states the growth with and without a budget, in bytes a cycle and a day, as the figures retention must meet.
  - **B. Build a narrow retention here:** drop the history and decision rows of objects retired more than a window ago, keeping a tombstone row with the identity. Cost: as-of reads before the window must say their evidence has expired ([ADR 0002](../../../docs/adr/0002-one-revision-per-kind.md)); deleting rows one by one on the apply path, since history is not partitioned; the freed pages stay in the file, because incremental auto-vacuum must be chosen when the file is made; ADR 0008's rule for how long a tombstone lives; and the conformance checks of history and as-of. That is a piece, not a slice.
- **Recommended: A.** The build plan already places retention, the cold tier and redaction after the first build. This piece reports what retention will need.
- **Cost:** the store still grows without bound; the plan says so, and so will ADR 0022.

### 11. Codes

Q0102 and Q0103 for the refusal and the hold, P0605 for a budget that does not fit (see "Codes asked for").

### 12. Tests

- `debug conformance` gains one check, `usage`: a rebuild from the log reaches the same usage and level rows, and the store's digest covers them.
- `nextgen debug budgets --dir D` reads the kept log and checks the invariant of decision 5. The script runs it at the end of every step.
- Everything else is `scripts/write-budgets.sh`.

## The runaway-writer demonstration

The question: what does a runaway writer cost the store and the other tenants, and does a write budget bound it? The research note's case ran on a small cluster for two days with etcd; this runs it on the first build for minutes, and extrapolates growth linearly, which is an inference.

### The workloads

- **Slow:** tenant `loop`, one person `looper`. Six workloads, `l0` to `l5`, each deleted and recreated under the same name every 5 s: per object and period, one changeset that deletes it and one that puts it, 2.4 changesets a second in all. This is the research note's six listeners deleted and recreated every 5 s.
- **Fast:** the same six every 0.5 s, 24 changesets a second, ten times the slow rate. The as-fast-as-possible case is already `stage1.sh` step 10's.
- **The node:** one fake node (`nextgen fake`), so every recreate is placed and every delete waits for its instance to stop, as with real pods. Time scale 1.
- **The other tenant:** tenant `quiet`, person `owner`, with ten workloads of its own that are left running. `nextgen probe` (slice 1) applies one small update to one of them every 500 ms (alternating a field, so each is a real write), and reads one object and lists the ten every 200 ms, recording each request's time.
- `loop` is driven by `nextgen load --churn 6 --every 5s` (slice 1), which honours Q0101 and Q0102 retry times, counts each, and never drops a cycle silently: a refused recreate is retried, so the object is missing until it lands.

### What is measured, each phase

- **Log bytes a minute:** the growth of `raft/` (live and sealed) over the phase, from `status`'s sizes, and the bytes charged to `loop` and `quiet` from `usage`.
- **The store's size after compaction:** the database, its WAL, the sealed log and the snapshots, read after the phase ends and one more snapshot is taken. Every phase runs with `--snapshot-every 2000`, so several compactions happen inside it.
- **Entries a minute, by tenant and share,** and bytes a cycle: one cycle is one object deleted and recreated, with every decision it causes.
- **The other tenant:** apply, get and list latency, median, 99th percentile and maximum, and the count of requests, over the phase, beside the same figures over a 2-minute baseline with `loop` idle, taken in the same run.
- **The writer:** changesets committed, refused (Q0101, Q0102), decisions held (Q0103), objects missing at the end.
- **The server:** CPU seconds used over the phase (`ps`), so the cost is not only bytes.
- **Machine state,** printed with every result: the load average before and after, whether on power, free disk.

### The runs

1. Slow, no budget: a fresh store, 2 minutes baseline, 15 minutes runaway.
2. Slow, with budgets on `loop` (a tenth of run 1's bytes a minute in each share): a fresh store, the same.
3. Fast, no budget: a fresh store, 1 minute baseline, 3 minutes.
4. Fast, with run 2's budgets: a fresh store, the same.

A fresh store per run, so no run is slowed by the one before it. About 45 minutes in all, on the laptop, run once by the supervisor with nothing else running. The step refuses to start below 8 GiB free (the floor plus the runs' growth, estimated at under 2 GiB), on battery, or with a load average over 2.

### What it must show, and what it only reports

- **Shown, as invariants** (the step fails without them):
  - with a budget, the bytes charged to `loop`'s changes share over any phase are at most C + R × T + one entry, by `debug budgets` over the whole kept log;
  - no refusable entry was committed while its level was at or below zero;
  - no delete, tombstone or stop was refused or held;
  - `quiet` had no request refused;
  - the usage the server reports equals what `debug budgets` computes from the log.
- **Reported, with the prediction written beside it before the run:**
  - log bytes a minute with a budget at no more than a quarter of without (the budget is a tenth; teardown that is never refused and `quiet`'s own writes make up the rest);
  - in the slow case, `quiet`'s latency not moving from its baseline, with or without a budget: the slow runaway is a growth problem;
  - in the fast case, `quiet`'s apply p99 with a budget at or below without.
- **Timings are not pass conditions.** A timing on a laptop moves between runs; a result that contradicts the prediction is reported and rerun once, never turned into a changed bound.

### What would make the numbers meaningless

- **Other load on the laptop.** A build, a test VM, a backup or an indexer moves every latency and the CPU figure. The supervisor runs it alone; the step prints the load average and refuses to start above 2.
- **Battery, or heat.** The laptop must stay on power; a long fast phase may throttle. The step prints whether it is on power.
- **Disk near full.** The disk is the tightest resource, and a nearly full disk slows syncs. The step refuses below 8 GiB.
- **Comparing across runs on different days.** Only phases of one run, each with its own baseline, are compared.
- **A phase with no compaction in it.** At 10 to 20 entries a second, the default 10,000 entries between snapshots would pass in 8 to 16 minutes; `--snapshot-every 2000` puts several inside each phase.
- **The load tool, the probe and the fake node share the laptop's cores with the server.** They do in every run, alike; the server's own CPU is reported.
- **A store that started large.** Each run is on a fresh store, so these are figures for a small store; a store of 200,000 objects is slower to checkpoint ([design.md](../../../docs/design.md), State store), and was not run.

## Order of the slices, and why

1. **Slice 1: usage, charged and read.** Nothing refuses yet. It gives the figures every later slice and the measurement need, and the churn and probe tools, so the runaway is measured before any budget exists.
2. **Slice 2: a budget on people's and agents' writes,** on the tenant itself only.
3. **Slice 3: the tree.** The nearest budgeted tenant, budgets carved from the parent's, P0605.
4. **Slice 4: decisions' share.** It needs the controllers plan's slice 4, which builds the hold this slice uses.
5. **Slice 5: the measured run.**

If a slice stops: slice 1 stopping stops the piece. Slice 2 stopping leaves usage and the measurement without a budget, which slice 5 can still run as runs 1 and 3. Slice 3 stopping leaves a budget on each tenant alone (option A of decision 2), which the demonstration does not need. Slice 4 stopping, or the controllers' slice 4 not having landed, leaves decisions charged and shown and never held (its fallback). Slice 5 can run with whatever has landed.

## Slices

### Slice 1: usage, charged and read

- **Built:**
  - The applier charges every entry, in its own transaction: the tenant (the changeset's, the approval's or the decision's; the root for the release's entries and `node_session` decisions), the actor (the agent, else the writer; the controller), the share, one entry and `len(payload) + 1024` bytes, added to `store_usage`. The table is made by the first entry applied after an open that does not find it, with the index it starts counting from in `store_usage_from`, as the reference history is (`refHistory` in `apply.go`). So a release 4 store gains it without a fresh store, and `usage` says from which index it counts.
  - `GET /v1/usage?tenant=T` and `nextgen usage --tenant T`, behind the same scope check as other reads below the root.
  - `status` gains the sizes of the database, its WAL, the live log, the sealed log and the snapshots.
  - `nextgen load --churn N --every D`: N objects named `PREFIX-I`, each deleted and put again every D, counting Q0101 and Q0102 separately.
  - `nextgen probe --tenant T --duration D`: the other tenant's apply, get and list, with the median, 99th percentile, maximum and count of each.
  - `debug conformance` gains `usage`.
- **Files:**
  - new: `internal/store/usage.go`, `internal/api/usage.go`, `internal/cli/usage.go`, `internal/cli/probe.go`, `scripts/write-budgets.sh`
  - changed: `internal/store/apply.go` (one call), `internal/store/store.go` (the `View` interface gains `Usage`; status sizes), `internal/store/view.go` (`Usage`), `internal/store/member/member.go` (the log's and snapshots' sizes), `internal/store/conformance/conformance.go`, `internal/api/server.go` (one route), `cmd/nextgen/main.go` (two command lines), `cmd/nextgen/log.go` (a `bytes` field in `log read`), `internal/cli/test.go` (`--churn`)
- **Done when (`write-budgets.sh` step 1),** on a fresh store with a fake node, on the laptop or Linux:
  1. `quiet` applies two workloads; `usage --tenant quiet` shows two entries or more in the changes share under `owner`, and the bytes equal the sum of those entries' payload sizes plus 1 KiB each. `log read` prints the entry's JSON re-encoded, so it gains a `bytes` field with the payload's own length (`cmd/nextgen/log.go`, one line).
  2. `load --churn 6 --every 5s --duration 60s` in `loop`. `usage --tenant root` lists `loop` with its changes and decisions shares, and `controller:instances` among the heaviest actors in decisions.
  3. The script prints one cycle's cost: entries and bytes charged to `loop` in each share, divided by the cycles `load` reports. This is the figure slice 5 sets its budgets from.
  4. A token for `quiet` reads `usage --tenant quiet`; the same token asking for `loop` gets the answer a missing tenant gets, word for word.
  5. `kill -9` the server and start it with `--db-check rebuild`: `usage` prints the same figures, and `debug conformance` prints `ok usage`.
  6. `status --field log_sealed_bytes` and the other sizes are numbers, and grow between sub-steps 1 and 2.
- **The invariants these steps prove:**
  - Every committed entry is charged to exactly one tenant, once, with its size.
  - The usage figures are a function of the log: a rebuild reaches the same ones.
  - A tenant below the root reads its own usage and cannot tell a sibling's usage from a missing tenant.
- **Existing script steps that change:** none.
- **What could go wrong:** a failed entry is rolled back with its transaction, so its bytes, which are in the log, are charged to no one (listed under Limits). `refHistory`'s pattern of making a table mid-life may not suit a table the conformance check rebuilds; if not, the table is made at bootstrap and a release 4 store made before it is refused at start, which is a fresh store.
- **Fallback:** the usage figure in memory, rebuilt at start by reading the kept log; step 1's sub-step 5 then shows the same figures after a restart, and no conformance check is added.

### Slice 2: a budget on people's and agents' writes

- **Built:**
  - The tenant kind gains `write_budget` and `decision_budget` (integers, bytes a minute, default 0). Only `write_budget` is enforced in this slice, and only on the tenant itself.
  - `store_budget` (tenant, share, level, running time), kept by the applier as decision 5 says, with the clamp of decision 4.
  - In `run` (`admit.go`): before the queue, a read of the level, and Q0102 if it is at or below zero; inside the turn, after the entry is encoded, the same check against the turn's view, unless `alwaysAdmitted` says the entry is never refused. Decisions are charged and not checked.
  - Q0102 mapped to 429 with `Retry-After` in `internal/api/server.go`, in the message form `load` already parses ("retry after N ms").
  - `nextgen debug budgets --dir D`: reads the kept log, recomputes every level, prints the largest charge in any span against its bound, and exits 1 on a refusable entry committed at or below zero.
- **Files:**
  - new: `internal/admission/budget.go`, `cmd/nextgen/debug_budgets.go`
  - changed: `internal/kinds/seed.go` (two fields), `internal/store/usage.go`, `internal/admission/admit.go` (two calls in `run`), `internal/api/server.go` (one case), `cmd/nextgen/main.go` or `debug.go` (one line)
- **Done when (`write-budgets.sh` step 2),** on a fresh store with a fake node, at time scale 1:
  1. A root administrator sets `write_budget` on `loop` to 60 KiB a minute (C = 600 KiB), with a changeset in root.
  2. `load --churn 6 --every 0.5s --duration 90s` in `loop` meets Q0102. The first refusal names `loop`, its level, the charge and a retry time. `quiet`'s probe over the same 90 s has no refusal.
  3. While `loop` is refused, `delete workload l0 --tenant loop` is admitted.
  4. `debug budgets` reports no refusable entry at or below zero, and the bytes charged to `loop` in the 90 s at most 600 KiB + 90 s × 1 KiB/s + one entry.
  5. With `loop` below zero, `kill -9`, wait 30 s, and start: `usage` prints the level as it was before the kill, refilled only by the running time the server ran between the two reads, not by the 30 s it was down; the next `apply` in `loop` is refused Q0102. `debug budgets` agrees with `usage`.
  6. Setting `write_budget` to 0 on `loop` is admitted while `loop`'s level is below zero, and `loop`'s next apply is admitted.
- **The invariants these steps prove:**
  - Over any span of running time, the refusable writes charged to one budget total at most its capacity, its rate times the span, and one entry.
  - A delete is never refused for a spent budget.
  - A restart neither forgets a debt nor grants a burst.
  - The verdicts' basis is in the log: an offline reading of the log finds every committed refusable entry within its budget.
  - A tenant's spent budget refuses nothing of another tenant's.
- **Existing script steps that change:** none. No tenant has a budget unless a script sets one.
- **What could go wrong:**
  - The running clock admission reads is later than the one the store stamps. The store's lock makes the stamp the later one; `debug budgets` would show it.
  - The pre-check refuses on a stale level: harmless, since only the in-turn check decides, and it is told as a retry.
  - The tenant kind's new fields change the types `nextgen types` writes. No golden copy exists; `stage5.sh` counts kinds, not fields.
- **Fallback:** admit and report: Q0102 becomes a status counter of entries that would have been refused, the invariant is printed and not required, and the demonstration's "with a budget" runs measure nothing. The design's choice stays recommended, not shown.

### Slice 3: the tree

- **Built:** a write is charged to the nearest tenant at or above its own with a budget, and that tenant's level refills at its budget less what its nearest budgeted descendants hold. P0605 at plan time for a budget that does not fit, or is negative. `usage` prints, for each tenant, which budget it draws on.
- **Files:** `internal/admission/budget.go`, `internal/admission/evaluate.go` (one call where a tenant object's fields change), `internal/store/usage.go`, `internal/cli/usage.go`.
- **Done when (`write-budgets.sh` step 3):**
  1. `team` has a budget of 120 KiB a minute; `team/a` and `team/b` have none; `team/c` has 60 KiB. Churn in `team/a` empties `team`'s level; `team/b`'s apply is refused Q0102 naming `team`; `team/c`'s apply is admitted.
  2. Setting `team/b` to 90 KiB is refused P0605, naming `team`, its 120 KiB and the 150 KiB its children would hold. Setting it to 60 KiB is admitted, and `team`'s own level now refills at nothing.
  3. `debug budgets` shows the total charged to `team` and every tenant below it, over any span, within `team`'s bound.
- **The invariants these steps prove:**
  - A subtree's refusable writes never pass the budget at its top.
  - A tenant with a budget of its own is never refused because a sibling spent theirs.
- **Existing script steps that change:** none.
- **Also:** pages for `usage`. Slice 1 reads the tenant asked and every tenant below it in one read, so `usage --tenant root` fails R0101 somewhere between 2,000 and 4,000 tenants below the root (After the independent check). A reply in pages, each its own read, as `referrers` does.
- **What could go wrong:** the plan-time walk of a large subtree passes its read budget at 20,000 tenants; it is refused R0101 and the person sets budgets lower in the tree.
- **Fallback:** decision 2's option A: each budget bounds its own tenant only, and P0605 checks only that a child's budget is not above its parent's. The subtree bound is then not shown.

### Slice 4: decisions' share

- **Needs:** the controllers plan's slice 4, which builds a hold in the runtime: a decision not proposed, a due time when the budget next allows, and a decision again from current state. If it has not landed, this slice builds the charge and the figures only (the fallback).
- **Built:** `decision_budget` enforced in `run` for decisions, after `alwaysAdmitted`, and only for a decision that inserts a row; the refusal is `admission.Held` with the running time it ends, Q0103. `decider.Do` returns `Held` at once instead of waiting, and the runtime turns it into the damping rule's hold. The timed loops not yet on the runtime retry on their next pass. `status` counts holds; `explain` prints a held decision's tenant share and when it ends, beside the damping rule's.
- **Files:** `internal/admission/budget.go`, `internal/decider/decider.go` (one branch), `internal/controllers/runtime.go` (one branch, in the hold the controllers' slice 4 adds), `internal/view/explain.go` (one line).
- **Done when (`write-budgets.sh` step 4),** at `--time-scale 10`, with a fake node:
  1. `loop` has a decision budget of 20 KiB a minute. Churn of six workloads: Q0103 appears in the server's log; `status` counts holds; `explain` of a new workload prints the hold and its end.
  2. Every delete's retirement completes: each deleted workload reads `retired` within the progress deadline, though the share is below zero.
  3. During the hold, a workload applied in `quiet` is placed and ready within the time it takes before the churn starts, plus one second.
  4. After the churn stops, every recreated workload is placed within the share's refill time plus one invocation, and each was placed once: no burst of queued placements.
  5. `debug budgets` reports no inserting decision committed with its share at or below zero.
- **The invariants these steps prove:**
  - A tenant's decisions share bounds the new things its controllers make, across all its objects.
  - What ends or tears down is never held: a tenant over its share still finishes every retirement.
  - A held decision ties up no worker, so another tenant's decisions are not delayed by it.
  - A held decision is made once, from current state, when the share allows.
- **Existing script steps that change:** none.
- **What could go wrong:** the controllers' slice 4 shapes its hold for one object and one controller; a hold that ends when a tenant's share refills may need the runtime to wake many objects at once, which is the wait many objects share that the scheduler also asks for.
- **Fallback:** decisions charged and shown, never held. ADR 0022 then says the bound across objects is still open.

### Slice 5: the measured run

- **Built:** `write-budgets.sh` step 5, the four runs above, and the table it prints. No server code, unless a figure is missing.
- **Files:** `scripts/write-budgets.sh`.
- **Done when (step 5, run by the supervisor alone on the laptop):** the four runs complete, every invariant under "Shown" holds, and the script prints one table per case: rows for baseline, without and with; columns for log bytes a minute, store size after compaction (database, sealed log, snapshots), entries a minute, bytes a cycle, `quiet`'s apply, get and list median, p99 and maximum, `loop`'s commits, refusals and holds, server CPU seconds, and the machine's state.
- **The invariants these steps prove:** those of slices 2 to 4, held for 15 minutes under the research note's own workload; the rest are measurements.
- **What could go wrong:** the fake node cannot keep up at 0.5 s, and retirements pile up. That is a finding about the fake node, reported with the count of retiring objects at the end.
- **Fallback:** the slow case alone, runs 1 and 2.

## Files this piece touches that the other tracks also touch

| File | Slices | This piece | Controllers' slices 4 and 5 | The scheduler |
|---|---|---|---|---|
| `internal/admission/admit.go` | 2, 4 | two calls in `run` | not planned | possible, if capacity is checked in `run` |
| `internal/admission/decide.go` | none | not touched | slice 5: `targetField` | likely: a capacity check on placements |
| `internal/admission/evaluate.go` | 3 | one call | not planned | unlikely |
| `internal/admission/budget.go` | 2, 3, 4 | new | none | none |
| `internal/decider/decider.go` | 4 | one branch | not planned | none |
| `internal/controllers/runtime.go` | 4 | one branch in the hold | slice 4 builds the hold | likely: a wait many objects share |
| `internal/kinds/seed.go` | 2 | two tenant fields | slice 4: the controller kind's budget; slice 5: certificate fields, `domain_records` | likely: node capacity |
| `internal/store/apply.go` | 1 | one call | not planned | unlikely |
| `internal/store/store.go`, `view.go` | 1 | `Usage`; status sizes | slice 4: a count of decisions by controller and target | likely: reads of capacity |
| `internal/store/conformance/conformance.go` | 1 | the `usage` check | not planned | possible |
| `internal/api/server.go` | 1, 2 | one route; one error case | slice 3: routes | possible |
| `internal/view/explain.go` | 4 | one line | slices 3 and 4: the controllers section and the hold | possible |
| `cmd/nextgen/main.go` | 1, 2 | three command lines | possible | possible |
| `internal/cli/test.go` | 1 | `--churn` | none | possible: the placement rate's load |

To keep the meetings small, new code goes in new files (`budget.go`, `usage.go`, `probe.go`, `debug_budgets.go`), and each existing file gains a call or a case. The order matters twice: slice 4 waits for the controllers' slice 4; and `seed.go` changes in three tracks, so each slice that changes it is merged on its own and the supervisor writes the pin after each.

## Seed, store and entry changes by slice

| Slice | Seed | Store layout | Entry |
|---|---|---|---|
| 1 | None. | `store_usage` and `store_usage_from`, made by the bootstrap. A store that lacks them is refused at start, P0521. | None. |
| 2 | The tenant kind gains `write_budget` and `decision_budget`, integers with default 0. | `store_budget`, made the same way. | None. |
| 3 | None. | None. | None. |
| 4 | None. | None. | None. |
| 5 | None. | None. | None. |

- **Release.** Only slice 2 changes the seed. One release for the piece, raised by the supervisor. If release 4 has not left tests when slice 2 lands, the fields ride in release 4 on a fresh store, which is acceptable because release 4 exists only in tests; otherwise release 5 brings a release 4 store forward with one finalize entry, since a new field with a default is a compatible change. No fresh store is needed in that case either.
- **No entry-format change.** What an entry-format change would cost, for comparison: the payload format stays 2 only with optional fields that an older binary halts on ([ADR 0020](../../../docs/adr/0020-upgrades-expand-finalize-contract.md)), so the new field could be written only after the release's finalize; the second store in memory, planned after the scheduler, would have to decode it; and the log is the format a rewrite carries over, so every field added to it is kept for good.
- **No protocol change.** The node protocol is untouched, so the protocol pin does not move.

## Codes asked for

Proposed numbers; the supervisor allocates. Q is the family of the fair queue's refusal, Q0101, and these are refusals of the same kind: nothing was proposed, try again later.

| Code | Slice | Meaning |
|---|---|---|
| Q0102 | 2 | A changeset or approval refused: the write budget it is charged to is spent. It names the tenant charged, the level, the charge and when to retry. HTTP 429 with `Retry-After`. |
| Q0103 | 4 | A decision held: the decisions share of its object's tenant is spent. It names the tenant and the running time the hold ends. Told to the server's log, `status` and `explain`, never to a person's request. |
| P0521 | 1 | A store made before usage was counted, refused at start: its database has no usage tables, or counts from an index other than its bootstrap's. Told on the server's standard error before it serves, by the release plan's refusal path. Used in slice 1. |
| P0605 | 3 | A write budget that does not fit: negative, or the budgets of a tenant's nearest budgeted descendants would total more than its own. It names the tenant, its budget and the total. |

No diagnosis code. A diagnosis that names the runaway writer, which the research note asks for, is left out (Limits).

## Existing script steps that change

None. No tenant has a budget unless `write-budgets.sh` sets one, so `stage1.sh` step 10's runaway, `stage3.sh`'s migrations and every other script admit and refuse exactly as today. New `status` figures are read by name with `--field`, so no script that reads status changes. `nextgen load` gains flags and keeps its output lines. `debug conformance` gains a line, and the scripts look for their own lines by name.

## What an independent verifier should attack

About an hour each. Each names the command that shows a defect.

1. **The bound.** Spread one writer over many actors, agents and child tenants without budgets; alternate large and small changesets; send an 8 MiB migration with the level just above zero; race many writers at the edge of zero. `debug budgets` reports the largest charge in any span against its bound.
2. **The never-refused list.** Find a write that grows the store and passes as a delete: a changeset of deletes that also changes a field; a delete and a put under one name in one changeset; a change to a child's budget that carries another field; a decision that tombstones one row and inserts another. Each must be refusable.
3. **Determinism.** `kill -9` at every apply crash point during churn; rebuild; `debug conformance` and `debug budgets` agree with `usage`. A clock stepped back or forward on the laptop changes no level, since only running time counts.
4. **Restart.** A tenant deep in debt, a server stopped for ten minutes: the debt is the same after start. A paused server (SIGSTOP) likewise.
5. **The tree.** A budget set and then a child added above the parent's remainder in one changeset; a parent's budget lowered below its children's sum; a tenant deleted while its children hold budgets; P0605 raced by two changesets in a row.
6. **Cross-tenant harm.** With one tenant held on its decisions share, do another tenant's placements slow down? Count the runtime's busy workers.
7. **Reading usage.** A token below the root asks for a sibling's usage, a parent's, the root's, and a missing tenant's; the answers for the sibling and the missing tenant are the same, and come in the same time.
8. **The measurement.** Rerun slice 5's slow case once; check its bytes a cycle against `log read`'s own count, and that each phase contains a snapshot.

## Limits left short of the design

- **No retention.** The store and the kept log still grow without bound; a budget bounds only the rate. A delete-and-recreate cycle's retired row, history rows, decisions and request reply are kept for ever (decision 10).
- **One resource.** The budget covers the log. Reads and queries, evaluation, subscriptions, history storage and every compute resource are not budgeted.
- **No default budget** (decision 9).
- **No diagnosis names the runaway writer.** `usage` names the heaviest actors, so a person who looks finds it; nothing tells anyone to look. The research note asks for "a diagnosis that names the writer within minutes".
- **A failed entry is charged to no one.** It is rolled back with its transaction, and its bytes are in the log.
- **The rule is not versioned.** `debug budgets` applies today's rule to every entry; a release that changes the rule makes it misread older entries.
- **Refusals and holds are counted in memory** and zeroed by a restart.
- **The fair queue is unchanged.** It still counts turns, not bytes or time ([ADR 0022, Open](../../../docs/adr/0022-control-plane-quota-and-authorization.md#open)), and has no weights.
- **Budgets are changed only from the root,** because only root tokens write in the first build.
- **Measured once, on the laptop, on small stores, for 15 minutes,** with a fake node. The research note's case ran two days.

## Not determined

- How many entries and bytes one delete-and-recreate cycle costs with a fake node. Estimated at 5 to 8 entries; slice 1 measures it.
- Whether a recreate under the name of an object still retiring is admitted in every case. Read in the code: the name check reads live objects only, so it is; not run under churn.
- How long the applier's extra row writes take per entry. Not measured; small next to the entry's own rows, by reading.
- Whether the controllers' slice 4 hold can end on a tenant's share rather than one object's count, without a wait many objects share.
- Whether the fake node keeps up with six workloads every 0.5 s.
- Whether a decision's update that is not on the never-refused list can loop across many objects fast enough to matter before the damping rule holds it.

## Assumed, for the owner to overturn

Each is a choice the documents do not decide, with what it costs to overturn. One departs from `docs/origin.md` and is marked.

1. **Bytes of log, plus 1 KiB an entry,** on a level that refills on running time with ten minutes in hand (decision 1). To overturn toward entries: the charge function returns 1.
2. **The nearest budgeted tenant is charged, and a child's budget is carved from its parent's** (decision 2). To overturn toward charging every level: one update per level per entry, and siblings can starve each other.
3. **Refuse with a time to retry; never delay inside admission** (decision 3). To overturn toward admit and report: the check becomes a counter.
4. **A controller's decisions are charged to the object's tenant, from a share of their own, and only an inserting decision is held** (decision 4). To overturn: one line in `alwaysAdmitted`.
5. **Deletes, tombstones, ends and a child's budget change are never refused; a debt stops at minus ten minutes' worth** (decision 4). To overturn the clamp: a mass teardown then locks the tenant out for as long as it cost.
6. **Levels and usage are kept by the applier, derived from the entry; no entry-format change** (decision 5). To overturn: admission keeps counters in memory and rebuilds them at start.
7. **Running time, not wall time, so an outage neither refills nor forgets** (decision 6). To overturn: one field in the refill.
8. **Usage readable by the tenant's own tokens and its ancestors' administrators, not by siblings** (decision 7).
9. **Two integer fields on the tenant kind, changed by whoever writes the parent** (decision 8).
10. **No default budget.** **Departs from the origin in emphasis**, which gives each tenant its own quota: here a tenant has one once its parent sets it (decision 9). To overturn: a default on the root's children, once normal use is measured.
11. **No retention in this piece** (decision 10). To overturn: a piece of its own, before this one's measurement means much past a few days.
12. **Q for the codes.** To overturn: a new family.

## What this means for the ADRs

The supervisor edits these from the build log, in the commit that brings each slice. Proposed text:

- **ADR 0022, decision paragraph,** after "write rate and changeset size, with a fair write queue that follows the tenant tree in front of the store's single writer;": add "a write budget per tenant, in bytes of log a minute, with one share for people and agents and one for controllers' decisions;".
- **ADR 0022, Consequences, "The first build carries the tenant on every request, … metering hooks on every resource listed above, and a fair write queue. Real budgets and weights come later, set on the tenant tree."** Replace the last two sentences with: "The first build charges every entry to one tenant, its size in bytes and one entry, by actor and share, in the same transaction as the entry, so a rebuild reaches the same figures, and a tenant reads its own subtree's usage. A tenant may have a write budget for its changes and one for its decisions, each a rate in bytes of log a minute with ten minutes of it in hand, on the running clock, so a restart neither forgets a debt nor grants a burst. An entry is charged to the nearest tenant at or above its own that has a budget, and a child's budget is carved from its parent's, so a subtree never writes more than the budget at its top. A changeset or approval that would start while its budget is below zero is refused (Q0102) with a time to retry. A delete, a tombstone, an end and a change to a child's budget are charged and never refused. No tenant has a budget by default. Weights in the fair queue come later."
- **ADR 0022, Consequences, "Decisions are proposals and pass the same admission, quota and fair queue as changesets …":** add after its first sentence: "A decision is charged to the tenant of the object it is about, from that tenant's decisions share. When the share is spent, only a decision that inserts a row is held (Q0103), and its controller decides again from current state when the share refills; a decision that ends or tears down something is never held. This bounds what a controller makes across all of a tenant's objects, which the damping rule, per object, does not ([ADR 0030](0030-controllers-run-on-declared-reads-and-due-times.md))."
- **ADR 0022, Consequences, a new item:** "A write budget bounds the rate at which a tenant grows the store, not the store's size. Every revision, retired object, decision and stored reply is kept until retention is built, so a writer that deletes and recreates six objects every 5 s grows the log by [slice 5's figure] a day, and the 8 GB default keeps that many fewer days of every tenant's log."
- **ADR 0022, Open, "Whether a write turn is counted or timed":** add "The write budget charges bytes, so a tenant's large changesets cost it more of its budget; the queue still counts turns."
- **ADR 0022, a new Considered Option:** "**Charging every ancestor of the writing tenant.** Rejected: a runaway child empties its parent's budget and every sibling is refused with it."
- **ADR 0009, "The log is kept, and chained", after "about 5.5 hours at 300":** add "A tenant that churns shortens what every tenant keeps: the sum of the write budgets bounds how fast the 8 GB fills, and with no budget nothing does."
- **ADR 0030, Path from the first build, step 4:** add "The bound across a tenant's objects is its decisions share ([ADR 0022](0022-control-plane-quota-and-authorization.md)), held the same way: a due time when it refills, and a decision from current state then."
- **ADR 0027, Consequences:** add "A refusal for a spent write budget is a rejection like any other: it is not stored, and the request ID stays unused."
- **`design.md`, Tenancy, "Control-plane resources are quota":** add "First build: write budgets per tenant, in bytes of log a minute, with a share for changes and one for decisions, charged to the nearest budgeted tenant, with a usage figure each tenant reads ([ADR 0022](adr/0022-control-plane-quota-and-authorization.md))."
- **`design.md`, Build path, "Hooks" item:** "metering hooks for tenants" becomes "a usage figure for every tenant and write budgets"; and the statement that the first build has metering hooks on every resource is corrected, since only the log's writes are metered.
- **`CONTEXT.md`, new terms under Tenancy:** "**Write budget**: A tenant's rate of writing to the control plane's log, in bytes a minute, with one share for its people's and agents' changes and one for its controllers' decisions. Admission refuses a write while its budget is spent; it never refuses a delete or a teardown. _Avoid_: Rate limit, throttle, token bucket." And "**Usage**: What a tenant has been charged for, by resource, share and actor. _Avoid_: Metrics, billing." "Control-plane quota" gains "A write budget is the part built first."
- **`docs/build-plan.md`, What comes after:** the piece is not in the build plan today, though the build rules queue it after stage 5. Add it after stage 5: "**Write budgets per tenant, with the runaway writer** ([plans/write-budgets.md](../experiments/first-build/plans/write-budgets.md)). Every entry is charged to a tenant; a tenant may have a budget in bytes of log a minute for its changes and for its decisions; the runaway of [research/operating-a-small-cluster.md](research/operating-a-small-cluster.md), section 6, is measured with and without one." And "quota charged at admission, with ADR 0027's choice and real budgets, since the first build has metering hooks only" becomes "quota on objects and compute charged at admission, with ADR 0027's choice; the first build budgets only writes to the log".
- **`research/operating-a-small-cluster.md`'s table, "A runaway writer":** not edited (research notes record what was known); the build log points to slice 5's figures instead.

### Contradictions found in the documents

- **ADR 0022 and `design.md`'s Build path say the first build carries metering hooks on every resource.** The code has one interface, `authz.Meter`, that nothing implements or calls.
- **The build plan has no write-budget piece,** while the build rules queue one after stage 5; the build plan's only mention is "quota charged at admission … since the first build has metering hooks only", after the first build.
- **The controllers plan says a decision over its tenant's share "waits … so `internal/decider` needs no change".** Waiting in `decider.Do` holds one of the runtime's six shared workers, so a tenant whose share is spent would slow every other tenant's controllers, against ADR 0030's "different objects run in parallel". This plan holds the decision on a due time instead (decision 3).
- **ADR 0022 says decisions pass "the same admission, quota and fair queue as changesets".** They pass the same admission and queue; no quota is charged to anything yet. Not a contradiction of intent, but the sentence reads as built.

## Build log: slice 1

### What was built

- **The charge** (`internal/store/usage.go`, one call in `internal/store/apply.go`). The applier charges every entry it applies, in the entry's own transaction, after the entry's rows and before its stored reply: one entry and `len(payload) + 1024` bytes, added to one row of `store_usage (tenant, share, actor)`. A changeset or an approval is charged to its tenant, in the share `changes`, under its agent, else its writer. A decision is charged to its tenant, the root when it has none (a `node_session` decision), in the share `decisions`, under its controller. The bootstrap and a release's finalize are charged to the root, in `changes`, under the writer of their first row, the release actor. A failed entry is rolled back with its charge. Empty entries of a new term and configuration changes never reach the applier and are not charged.
- **The bytes counted, exactly.** The payload is the Raft entry's data less the member's 17-byte envelope (a version byte and the 16-byte proposal ID): the entry's JSON encoding as admission wrote it, the bytes the applier decodes. Not counted: the envelope, Raft's own fields (term, index, type), the log segment's record framing and chain hash, the database rows and indexes the entry writes, and the WAL. The fixed 1,024 bytes stand for those. `log read` gains `"bytes"`, the same length, on each normal entry (`cmd/nextgen/log.go`, one line).
- **The tables.** `store_usage` and `store_usage_from (gen, idx)`, made by the bootstrap entry, with its index as the first one counted, so every member and every rebuild count from the same index. No other entry makes them.
- **A store made before this slice is refused** (`internal/admission/usage.go`, a few lines in `ReadPlan` in `internal/admission/release.go`). Once the log is applied, the release plan reads the usage tables. With none, or with a count that does not start at the bootstrap's index, the plan carries refusal P0521 and the server exits before it serves, as it does for a release it cannot bring forward. Nothing is written. A store made before this slice gains the tables only when its database is rebuilt from the start of its log, since the bootstrap then makes them; it then counts from the bootstrap like a new one, and is accepted.
- **The read** (`View.Usage`, `internal/api/usage.go`, one route line in `internal/api/server.go`, `internal/cli/usage.go`). `GET /v1/usage?tenant=T` and `nextgen usage --tenant T [--json]`. One read gives the tenant asked and every tenant below it that has a charge, retired ones included, each by share with its three heaviest actors by bytes and the rest summed, the read's index, and the index counted from. A token whose line holds below the root may ask for its own tenant or one below it. For any other path it gets the missing-tenant answer, H0101, decided from the path alone before the store is opened; then, as `get` decides it, by the tenant's identity before any read whose cost depends on the tenant.
- **Status** (`internal/store/member/sizes.go`, one line in `internal/store/store.go`). Five figures: `db_bytes`, `wal_bytes`, `log_live_bytes` (files in `raft/`), `log_sealed_bytes` (`raft/history/`) and `snapshot_bytes` (`snap/`), read from the directory at each call.
- **The runaway's tools** (`internal/cli/probe.go`, a branch in `internal/cli/test.go`, two command lines in `cmd/nextgen/main.go`). `load --churn N --every D --duration D --prefix P` keeps N objects `P-I`, each deleted and put again once every D, spread across the period. A refused request waits the time it names and is sent again, counted by its code, so Q0101 and slice 2's Q0102 are counted apart. It prints `cycles N`, a delete and a put both committed. `probe --tenant T --duration D` puts ten workloads, then applies one small update every 500 ms and a get and a list every 200 ms, and prints the count, median, 99th percentile and maximum of each, and its refusals and errors. The script does not run `probe`; slice 5 does.
- **The conformance check** `usage` (`internal/store/conformance/usage.go`, three lines in `conformance.go`). On a fresh store, usage counts from the bootstrap's index. It writes in the root and in a tenant below it, and after each entry reads every row of both and of the zero identity: a changeset in the tenant below moves exactly (that tenant, changes, writer), by one entry and its re-encoded payload's length plus 1,024, and no row of the root; a failed entry moves nothing; a decision in the tenant below moves exactly (that tenant, decisions, controller); a changeset in the root and a decision naming no tenant move exactly the root's row. The rows are the same after Close and Open, and a child process that commits two entries, takes a log snapshot, commits two more, half in the tenant below, and exits without Close leaves rows that the parent's rebuild reads back exactly. The store does not check that a changeset's tenant exists, so the tenant below is an identity only.
- **The script** `scripts/write-budgets.sh`, step 1, sub-steps 1.1 to 1.8.

What `usage --tenant root` printed after the churn, in the run with the system's `TMPDIR`:

```text
usage of root and the tenants below it, read at index 1.531
counted from index 1.3; each entry is charged its size in the log plus 1024 bytes
tenant root (live)
  changes: 5 entries, 140220 bytes
    release: 4 entries, 137165 bytes
    owner: 1 entries, 3055 bytes
  decisions: 1 entries, 2385 bytes
    controller:sessions: 1 entries, 2385 bytes
tenant root/loop (live)
  changes: 145 entries, 324252 bytes
    owner: 145 entries, 324252 bytes
  decisions: 372 entries, 942402 bytes
    controller:instances: 150 entries, 444055 bytes
    controller:outcomes: 150 entries, 342777 bytes
    controller:retirement: 72 entries, 155570 bytes
tenant root/quiet (live)
  changes: 2 entries, 5048 bytes
    owner: 2 entries, 5048 bytes
  decisions: 4 entries, 11976 bytes
    controller:instances: 2 entries, 7250 bytes
    controller:outcomes: 2 entries, 4726 bytes
```

### Differences from the plan, and why

1. **The digest does not cover usage.** The conformance check's history check compares the digest as of each index with the digest recorded at that commit, and usage keeps no history, so a digest over it could not be taken as of an index. The `usage` check compares the rows themselves, after Close and Open and after a rebuild.
2. **The sizes are in a new file**, `internal/store/member/sizes.go`, not in `member.go`; the `View` interface is in `view.go`, not `store.go`. Each changed file not made here has the smallest edit.
3. **The reply lists the tenant asked and only those below it with a charge**, not every tenant below it, so a tree of quiet tenants answers in a few lines.
4. **Sub-step 5 compares the figures, not the index.** A restarted server's new leader appends one empty entry of its new term, so the read after the restart is one index later. The script reads the entries between with `log read` and fails if any has a payload.
5. **The script's server closes a log segment at 64 KiB and takes a log snapshot every 200 entries** (`--log-segment-bytes 65536 --snapshot-every 200`). The run seals segments and takes snapshots, sub-step 5 rebuilds from a snapshot, and sub-step 6 checks that `log_sealed_bytes` and `snapshot_bytes` are above zero.
6. **Time scale.** The server and the fake node run at the scripts' scale, 10, as the other scripts do. The churn runs in real time, 60 s; `load` has no time scale. The script takes about 2 min, or 3 when it builds the older binary for sub-step 8.
7. **A store made before this slice is refused, P0521**, where the plan had it counted from the first entry the new binary applies. That first design made the figures depend on when a member opened the store and on which snapshot it rebuilt from.

### Shortcuts

- No Go test: the conformance check is the one the plan names.
- The tenants below the one asked are walked in one read with no page. A tree too large for the read's budget fails with R0101, between 2,000 and 4,000 tenants below the one asked, and the error says to ask for a tenant below it. Paging is slice 3's.
- `probe` was run once by hand for ten seconds beside a server, not by the script.

### Found wrong

- In the first version of the route, the walk listed the root under itself and under each of those, down to the depth limit: the root tenant's own object is listed among the root's tenants. The walk now skips a tenant it has seen. The first run of the script showed it.
- Nothing found wrong in code older than this slice.

### Results

All on the laptop (Darwin arm64), with other agents' builds and scripts running, one run each, from `experiments/first-build`, with a binary built from this tree:

- `go build ./...`, `go vet ./...`, `go test ./...`: clean. `gofmt -l cmd internal`: nothing.
- `scripts/write-budgets.sh` (before the independent check): PASS, sub-steps `PASS 1.1` to `PASS 1.6`, about 80 s, with the system's `TMPDIR` (a symlinked folder ending in `/`) and with a `TMPDIR` that is a real path under `/private/tmp`, each with a prebuilt binary.
- `debug conformance`: `ok usage` after the eleven earlier checks, in `write-budgets.sh` and in `stage1.sh` step 12.
- `scripts/stage1.sh`, `stage2.sh`, `stage3.sh`: PASS.
- `scripts/typed-refs.sh` with a prebuilt release 2 binary: PASS, steps 1 to 4.
- `scripts/controllers.sh`, `scripts/stage5.sh`, `scripts/referrers.sh`: PASS.
- `go run ./cmd/nextgen debug seed --check`: `ok sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8` before and after, unchanged.
- No nested read was reported by any script.
- `probe`, by hand, ten seconds in one tenant while another churned two workloads every second: apply 20, median 16.7 ms, 99th percentile 29.4 ms; get 50, median 0.8 ms; list 50, median 1.1 ms; no refusals or errors.
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`, `sign-in-cp.sh`.
- **Outputs that changed in existing steps.** `status` prints five more figures; `stage1.sh` step 11 reads its listing only to check that `log_history` is absent, and none of the new names contains it, so the check is as strong. `log read` lines gain `"bytes"`; the lines are a sorted JSON object, so `"bytes"` comes first and `stage1.sh`'s and `stage3.sh`'s greps for `"index":N,` and `"entry":` match as before; step 11's printed payload size strips everything up to `"entry":`, so it is the same figure. `debug conformance` prints one more line; `stage1.sh` step 12 and the other scripts look for their own lines by name.

**One cycle's cost**, from sub-step 3 (six workloads, each deleted and put again every 5 s for 60 s, 72 cycles, with a fake node):

| Share | Entries a cycle | Bytes charged a cycle | Of which payload |
|---|---|---|---|
| changes | 2.00 (the delete and the put) | 4,386 | 2,338 |
| decisions | 5.00 (two of `instances`, two of `outcomes`, one of `retirement`) | 12,589 | 7,469 |
| both | 7.00 | 16,975 | 9,807 |

The plan estimated 5 to 8 entries. At 72 cycles a minute, the runaway is charged about 1.2 MB a minute, about 1.76 GB a day, of which about 1.0 GB a day is payload in the log. The bytes vary by a few a cycle between runs: a decision carries times, whose encodings differ in length.

**Apply cost.** `scripts/stage1.sh` step 10 alone (`STEPS=10`), niced, once with a binary built from the base commit and once with this tree's, a few minutes apart, load average about 3.7 from other agents. Changesets committed in 6 s:

| Case | Before | After |
|---|---|---|
| (a) 32 writers in loop | 447 | 452 |
| (b) 32 writers in demo | 401 | 331 |
| (c) 2 writers in loop, 2 ms pause | 345 | 260 |
| (d) 2 writers in demo, 2 ms pause | 368 | 280 |

Both runs passed. The charge adds two statements to each entry's transaction: a read of the root's identity from `store_info` and one upsert. The closed-loop cases fell by about a quarter in this one pair of runs and the saturated case did not. The independent check timed the charge itself at about 24 µs of an entry's 13 ms or so, so the drop is the shared machine's noise, not the charge.

### Limits

- **A store made before this slice is not brought forward.** It is refused at start, P0521, unless its database is rebuilt from the start of its log. Bringing it forward with its count starting where it is needs an entry that starts the count, a release change, which this slice may not make.
- **A failed entry is charged to no one.** Its bytes are in the log.
- **No usage as of an earlier index.** Each reply names its read's index; the conformance digest does not cover usage.
- **Usage rows are kept for ever**, a retired tenant's included.
- **Sizes are read from the directory at each status call**: two stats and three directory reads.
- **Existence can be timed**, as for `referrers`: the first check on the path answers without opening the store, the later checks after a read.

### What this means for the ADRs and `CONTEXT.md`

From the plan's list, what slice 1 makes true now; the budget sentences wait for slices 2 to 4.

**[ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)**

- **Consequences, "The first build carries the tenant on every request, …".** Replace "It meters nothing: a metering hook is declared as one interface, and nothing implements or calls it. Metering, real budgets and weights come later, set on the tenant tree." with:
  > It meters one resource, the control plane's log. The applier charges every entry to one tenant, by share and actor, one entry and its payload's size plus 1 KiB, in the same transaction as the entry, so a rebuild of a store made with it reaches the same figures; a tenant's tokens read its own subtree's usage, and a token below the root gets the missing-tenant answer for any other. The metering hook for other resources is declared as one interface, and nothing implements or calls it. Real budgets and weights come later, set on the tenant tree.

**`docs/design.md`**

- **Build path, "Hooks."** Replace "Nothing is metered: the metering hook is one interface that nothing implements or calls." with:
  > Only writes to the log are metered, as a usage figure per tenant; the metering hook for other resources is one interface that nothing implements or calls.

**`docs/build-plan.md`**

- **Write budgets per tenant.** "(not built; …)" becomes "(slice 1, usage, built; …)". In "Also after the first build", "the first build meters nothing, and the write budgets above are its only planned budget on a tenant" becomes "the first build meters only writes to the log, and the write budgets above are its only planned budget on a tenant".

**`CONTEXT.md`**, a new term under Tenancy, after **Control-plane quota**:

> **Usage**:
> What a tenant has been charged for, by resource, share and actor. The first build charges writes to the control plane's log: each entry one entry and its size plus 1 KiB.
> _Avoid_: Metrics, billing

### The invariants the script's steps prove

1. Every committed entry is charged to exactly one tenant, once, with its size: a tenant's charges are its entries in the log, byte for byte plus the fixed part (sub-step 1; sub-step 7 for every row of the tree against the log; the conformance check, row by row, for changesets and decisions in the root and in a tenant below it and for failed entries).
2. A runaway's charges are its own: the churning tenant's changes and decisions are charged to it, by the actors that wrote them, and the quiet tenant's figures do not move (sub-steps 2 and 3).
3. A tenant below the root reads its own usage and cannot tell a sibling's, its parent's or the root's usage from a missing tenant's (sub-step 4).
4. The usage figures are a function of the log: a rebuild after `kill -9` reaches the same ones (sub-step 5, and the conformance check from a snapshot).
5. The store's sizes on disk are visible and grow with the log, sealed segments and log snapshots included (sub-step 6).
6. A store whose usage would not count from its bootstrap is not served (sub-step 8).

### The feature-table sentence

"A tenant below another has its own view, a quota it cannot exceed at admission, and a usage figure charged to it." Step 1 now shows **a usage figure charged to it**, for one resource, the control plane's log: every entry is charged to one tenant, the tenant reads its own figure and its children's, and no other tenant can read it. It shows no quota: nothing refuses yet (slice 2).

### After the independent check

The independent check (its cases are `verify/attack/write-budgets-slice1-attacks.sh`) found three cases broken and two escapes. What changed:

1. **Usage counts from the bootstrap on every store this build opens.** The bootstrap makes the usage tables; no later entry does. Once the log is applied, the release plan refuses a store with no tables, or one counting from another index, with P0521, and the server exits before it serves: "this store was made before usage was counted: its database has no usage tables, and this build counts usage from the bootstrap only (P0521); start this build on a new directory, or start the store with the build that made it". Sub-step 8 shows it with a store made by a binary built from commit `d448e69` (git archive, inside the script, or `NEXTGEN_WB_BASE`): exit 1, no address written, the store's entries unchanged. A store made before this slice and rebuilt from its log's start gains the tables at its bootstrap and counts from there, so it is accepted.
2. **"Charged to exactly one tenant" is tested.** The conformance check writes in a tenant below the root and compares every row of both, the root's included, with what each entry gives. Sub-step 7 compares `usage --tenant root` with a sum over `log read`, written apart from the store's rule: each share's total and count of actors, and each named actor's row. Two mutants of the charge, each in a copy of this tree:
   - **Charged to the root instead.** The conformance check fails at its first entry, "a changeset in a tenant below the root: tenant (root), changes, actor (writer) moved by 1 entries and 1569 bytes, want 0 and 0". The script fails at sub-step 1, as before.
   - **Charged to its tenant and to the root as well.** The conformance check fails at the same entry with the same words. The script fails at sub-step 5, where it runs the conformance check; with that check taken out of a copy of the script, sub-step 7 fails: the root's changes total 152 entries in usage and 5 in the log, its decisions 377 and 1, its count of decision actors 4 and 1.
3. **Sub-step 3 asserts the decisions too**: from 3 to 8 a cycle. A cycle's put places an instance and records an outcome, and its delete writes at least the retirement's tombstone; 8 is the plan's upper estimate, room for an outcome rewritten or a retry. The changes are asserted exactly: the deletes and puts `load` reports. The run measured 5.00. **Sub-step 6** now sees sealed segments and log snapshots above zero, from the two server flags above.
4. **A subtree read too large for one read says what to do.** `usage --tenant root` reads every tenant below the root in one read with the default budget, 10,000 rows. The check found it fails between 2,000 and 4,000 tenants (2,000 with no child each answered; 2,000 with a child each did not). It still fails, R0101, and now says "the usage of root and the tenants below it is read in one read, which stopped after N tenants: ...; ask for the usage of a tenant below root". Paging is listed under slice 3.

Results after these changes, one run each, on the laptop with other agents running:

- `go build ./...`, `go vet ./...`, `go test ./...`: clean. `gofmt -l cmd internal`: nothing. `debug seed --check`: `ok sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8`, unchanged.
- `scripts/write-budgets.sh`: PASS, sub-steps 1.1 to 1.8, with a `TMPDIR` ending in `/` and `NEXTGEN_WB_BASE` given, and with one not ending in `/` and the older binary built by the script.
- `scripts/stage1.sh`, `stage2.sh`, `stage3.sh`, `typed-refs.sh` (the release 2 binary built by the script), `controllers.sh`, `referrers.sh`: PASS. The starts on older stores in `stage3.sh` and `typed-refs.sh` print the release refusal they printed before; the usage check runs only when the plan has no other refusal.
- The independent check's cases: of the ten that held, nine held in the full run and the tenth, `cost-tenants`, held when run alone (`ONLY=cost-`). The full run stops at the `old-` group: its first start of this build on the older store exits with the P0521 line above, so `old-first`, `old-from`, `old-rebuild` and `old-snapshot` print no verdict. Checked by hand instead: an older store, trusted or with its database rebuilt from an older binary's log snapshot, is refused P0521; with its database rebuilt from its log's start, it is served and counts from the bootstrap, index 1.3, then and after a clean restart. `cost-children` is still broken: it now fails with the message above.

Not fixed, each for slice 2's brief:

- **The root's rows mix three writers.** The release's entries (the bootstrap and each finalize), `controller:sessions`' decisions, which name no tenant, and the root administrator's changesets are all charged to the root. Slice 2 should leave the first two out of the root's budget by actor, or the root's budget would refuse its own administrator for the system's writes.
- **A failed entry's bytes are charged to no one.** They are in the log. Whether a tenant can cause a failed entry at will, and so write to the log without a charge, was not tried.
- **An actor past the three heaviest in a share is not named.** The reply sums the rest; a tenant's own token cannot see which of its many actors wrote them.
