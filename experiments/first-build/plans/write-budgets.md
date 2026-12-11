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
| Q0104 | 3 | A delete, or a change to a child tenant's budget, refused: the allowance of the budget it draws on is spent. It names the tenant, the allowance's level and rate, the charge and when to retry. HTTP 429 with `Retry-After`. |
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

## Build log: slice 2

### What was built

- **Two fields on the tenant kind** (`internal/kinds/seed.go`): `write_budget` (field 3) and `decision_budget` (field 4), integers in bytes a minute, from 0 to 1 TiB, default 0, 0 meaning none. Only `write_budget` is enforced, and only on the tenant itself. A tenant object lives in its parent, so a budget is set by a changeset in the parent.
- **The level** (`internal/store/budget.go`, new; one call at the end of `applier.charge` in `internal/store/usage.go`). The bootstrap entry makes `store_budget (tenant, share, rate, level, running)` and `store_budget_from (idx, release)`, the latter holding the release's actor, the writer of the bootstrap's first row. For each entry, in the entry's transaction, after its usage charge, one function, `store.StepLevels`, moves the levels:
  - A changeset or an approval whose writer is not the release's actor, in a tenant with a level, refills the level at R per minute of running time to the entry's own running time, never above C = 10 R, and takes the charge, `len(payload) + 1024` bytes. A refusable entry takes its whole charge. An entry admission never refuses takes the level no lower than −C, and never raises it.
  - Then each row of this entry that inserts a tenant object with a `write_budget`, or updates one's `write_budget`, sets that tenant's level: a budget made new starts full; a change of rate refills at the old rate to the entry's running time, then clamps to the new [−C, C]; 0 removes the level.
  - Decisions, the bootstrap and finalize entries move no level. A failed entry is rolled back with its usage and its level.
  - The level is kept in units of 1/60,000 byte, so a rate of R bytes a minute refills exactly R units a millisecond, with no rounding. A level refills only at its rate, however far below −C a large refusable entry took it: it is full once the running time since its row passes (C − level) / R, found by division, so no product leaves an int64 at the field's maximum (`Level.At`, shared by the applier, admission, `usage` and `debug budgets`).
- **The stamp** (`internal/store/member/stamp.go`, new; `internal/store/stamp.go`, new; lines in `member.go`, `apply.go` and `store.go`, listed below). This build trusts a database only if this release's applier applied its last entry:
  - `state.db` holds one row, `store_stamp (release, idx)`. Each apply transaction writes this release and the transaction's last index, beside `store_meta`'s applied index. A log snapshot is a copy of `state.db`, so it carries the stamp.
  - At start, two tests (`stampProblem`). **The index test**: the stamp is there and its index is the database's applied index. It applies to every store from release 5 up, whatever its cluster version. An older release's applier moves the applied index and not the stamp, or makes a database with no stamp table, so this is the test that catches its writes. **The release test**: on a store at this release's cluster version, or a new one, the stamp names this release. On a store from release 5 up that this release has not yet finalized, an earlier release's stamp is accepted, and a later one's is not. The release test cannot be stricter there: the release that brings a store forward opens it at the cluster version below its own, after the earlier release's applier wrote every entry, so its own stamp cannot be there yet (stage 3 starts the next release on this release's store).
  - A database that fails either test is not trusted. It is rebuilt as a damaged one is: from the newest log snapshot, or from the log's start when there is none. A snapshot used for that must pass the same tests; if it does not, the start is refused, since rebuilding from the log below a snapshot is not built (Limits). A snapshot of a store above this release is let through to the release plan's refusal (P0506).
  - Which stores: one from release 5 up, or a new one, is stamped and checked as above. One below release 5 is neither: it is refused once applied (P0521), and its database is left for its own release.
  - Cost: one row update per apply transaction (a batch of entries), and at start one read of one row. A rebuild costs what a rebuild costs today; it happens only when another release's applier wrote the database.
  - Before the member opens the store, `store.Open` reads `state.db`'s cluster version and refuses a store above this release with P0506, the release plan's text, before any rebuild, clean-stop marker or applied entry. After a clean stop it reads the file as immutable; with a write-ahead log left, read-only through it. So this build leaves a later release's store as it was, except that a refused start makes a `state.db-shm` when a `-wal` is there and the `-shm` is not (a killed store has both).
- **What is never refused** (`store.AlwaysAdmitted`, the same function for the applier, admission and `debug budgets`): every entry that is not a changeset or an approval; every entry by the release's actor; a changeset whose rows are all retirements, tombstones, rows of the root's outcome kind, or updates of a tenant object other than the changeset's own tenant that change `write_budget` or `decision_budget` and nothing else. A changeset that declares a kind, sets or resolves a reference, or has no rows is refusable. An approval is refusable.
- **Admission** (`internal/admission/budget.go`, new; two calls in `admit.go`). In `turn`, before the request joins the fair queue, a person's or an agent's request reads its tenant's level and is refused with Q0102 if, refilled to the store's running time now, it is at or below zero. A request whose changeset is all deletes or all puts of tenants skips this check, since it may be one that is never refused; so does an apply of an approval whose approved changeset has that shape, read before the queue. A request whose ID its actor has already used skips it too: one more row read, only while the level is spent. So a tenant in debt can send a used ID to the queue as often as one not in debt can; its turn writes nothing. Its turn returns the stored reply of the committed request, or P0701 for other content (ADR 0027). In `run`, after the entry is encoded and before it is proposed, the same check is made against the turn's view, unless `AlwaysAdmitted` says the entry is never refused. Only this second check decides. The turn's view is now closed after the check, not before the encoding.
- **The running time admission reads** (`Store.RunningNow`, `internal/store/budget.go`; one line in the interface in `store.go`). It is the larger of the running clock's reading and the last entry stamped or applied. The store's stamp, made later under its propose lock, takes the larger of the same clock's reading and the last entry stamped, and the clock never goes back, so an entry's running time is never below the reading admission refilled to. The level only rises with running time, so the level the applier computes before the charge is never below the level admission saw.
- **Q0102** (`internal/api/server.go`, one case). HTTP 429 with `Retry-After` in whole seconds, rounded up. The message: "error[Q0102] tenant root/loop has spent its write budget: its level is −2263 bytes, refilling at 600 bytes a minute; refused before its turn; nothing was written; retry after 226206 ms". Refused in its turn, "refused before its turn" is replaced by "this changeset would be charged about N bytes". `load` reads the retry time as it did. `status` gains `admit_budget_refused_before` and `admit_budget_refused_in_turn`, counted since the process started.
- **`usage`** (`internal/api/usage.go`, `internal/cli/usage.go`): for each tenant with a budget, its rate, its capacity, its level refilled to the running time of the reply and, when at or below zero, the running time until it is above. In JSON the same, with the running time read at.
- **`nextgen debug budgets --dir D`** (`cmd/nextgen/debug_budgets.go`, new; one case in `debug.go`). It reads the database file read-only and the kept log from the bootstrap to the last entry the database applied, skips the entries the applier recorded as failed, and runs `StepLevels` on each entry with its own running time. It fails on: a refusable entry committed while its level, at its running time, was at or below zero; an entry whose running time is not the one the store logged for its index; an entry the store neither logged nor recorded as failed; a level that differs from the store's row; a burst over the bound below. It prints, for each tenant that had a budget, its level as the store holds it, the refusable and never-refused entries and bytes charged to it, the lowest level a refusable entry was admitted at, and the largest burst: the largest amount by which the refusable charges over any span of running time at one rate passed the rate times the span, found in one pass, against the capacity plus the largest refusable entry.
- **A store from release 4 or older is refused** (`internal/admission/usage.go`). After slice 1's checks, `usageRefusal` refuses a store whose cluster version is below 5, or whose database has no budget tables, with P0521: "this store is at cluster version 4, below 5: a build of release 4 from before usage was counted may have written it without charging, and this build counts usage and keeps write budgets from the bootstrap only (P0521); start this build on a new directory, or start the store with the build that made it".
- **`load`** prints the first refusal of each code, "first refusal Q0102: ...", when it met more than one (`internal/cli/probe.go`). The line "first refusal: ..." is unchanged.
- **The conformance check `usage`** (`internal/store/conformance/budget.go`, new; a call and the levels in the compared text in `usage.go`). After slice 1's steps, a writer that is not the release's actor gives the tenant below the root a budget of 600 bytes a minute, by inserting its tenant object in the root. After each entry the check compares the level row with the plan's rule written apart from the store's: refusable changesets until the level is below −C/2; a changeset by the release's actor, a decision and a failed entry, which move nothing; deletes until one is held at −C; a change of rate; a budget of 0, which removes the row; and a budget given again, which starts full. The level rows are part of the text compared after Close and Open and after the child's rebuild from a snapshot, whose entries in the tenant below are now by that writer, so the rebuild moves a level.
- **The script**, `scripts/write-budgets.sh` step 2, sub-steps 2.1 to 2.11. `STEPS` defaults to "1 2".

### Lines changed in files this slice did not create

| File | Lines (added, removed) | What |
|---|---|---|
| `internal/release/release.go` | 1, 1 | `Version = 5` |
| `internal/kinds/seed.go` | 6, 1 | the tenant kind's two fields, and a comment |
| `internal/kinds/release.go` | 5, 0 | the release 5 seed pin |
| `internal/store/usage.go` | 5, 2 | `charge` calls `levels` after the usage upsert |
| `internal/store/store.go` | 14, 0 | `RunningNow` in the interface; a `budgets` flag; the refusal of a newer store and the stamp's options in `Open` |
| `internal/store/view.go` | 3, 0 | `Budgets` in the `View` interface; a field that holds, for one read, whether levels are kept and the release's actor |
| `internal/store/member/member.go` | 37, 0 | the stamp's two options; its check in `openDatabase`; the check of a snapshot's copy after a rebuild; the table made at open |
| `internal/store/member/apply.go` | 6, 0 | the stamp written in `applyBatch` |
| `internal/admission/admit.go` | 30, 7 | the check before the queue in `turn`, with the request ID; an approval's shape; the check in the turn in `run`; two status figures |
| `internal/admission/admission.go` | 1, 0 | the refusal counters |
| `internal/admission/usage.go` | 23, 0 | the refusal of a store below release 5 |
| `internal/api/server.go` | 6, 0 | Q0102 to 429 |
| `internal/api/usage.go` | 25, 2 | budgets in the reply |
| `internal/cli/usage.go` | 7, 0 | budgets printed |
| `internal/cli/probe.go` | 13, 3 | the first refusal of each code |
| `cmd/nextgen/debug.go` | 3, 1 | `debug budgets` |
| `internal/store/conformance/usage.go` | 20, 8 | the levels in the compared text; the call; the child's second writer |
| `scripts/write-budgets.sh` | 485, 3 | step 2; header lines; `STEPS` default; `R4_REF`; an `integer` helper |
| `scripts/typed-refs.sh` | 2, 2 | the release number, below |

### What the release raise touched

- `internal/release/release.go`: `Version` 4 to 5.
- `internal/kinds/release.go`: `SeedPins[5]`. Release 4's pin is unchanged.
- `internal/admission/usage.go`: the refusal above, with P0521, the existing code for an older store, through the existing path (the release plan's refusal, before the server serves).
- `scripts/typed-refs.sh` line 438: `need "release 4 refuses this store at cluster version 2, ...` became `need "release 5 refuses ...`. The server prints `release.Version` in that line. The check is as strong as before: the same words, with this tree's number. Line 418, a comment, says this tree is release 5.
- No other script names this tree's release. `stage2.sh` step 8 reads `release.go` and builds a release two above it; `stage3.sh` reads it into `RA`; both follow the raise. `stage1.sh` counts 22 kinds, unchanged.

**The raise closes the older-store gap.** Slice 1's check found that a binary from before usage was counted, at the same release, opens a store made by a build that counts, writes uncharged entries, and leaves a store this build serves (`old-mixed`). Now this build is release 5 and the older binaries are release 4: they refuse a release 5 store (P0506), and this build refuses every store at release 4 or below (P0521). A release 4 binary still writes the database of a release 5 store that was not stopped cleanly: it rebuilds it with its own applier, without the budget tables, before it refuses, and marks it cleanly stopped. So this build does not trust a database another release's applier wrote (the stamp, above): it rebuilds it from the log, and the figures it serves are this build's applier's, from the bootstrap. Sub-step 2.8 shows both the clean and the killed store, and sub-step 1.8 the refusal of an older store. The independent check's `old-mixed` case no longer reaches a verdict: its second start, of the older binary (`d448e69`, release 4) on a store this build made, exits with "this store is at cluster version 5, above release 4: a release does not open a store that a newer release brought forward (P0506); start it with release 5 or later", and the script stops there (exit 2), as it expects that start to succeed. The older binary writes no entry to the log; it does write the database of a killed store, which this build then rebuilds. Its `old-rebuilt` case, which slice 1 accepted (an older store with its database deleted, rebuilt from its log's start, served and counted from the bootstrap), is now refused too: "this store is at cluster version 4, below 5 ... (P0521)".

### Differences from the plan, and why

1. **A refusable entry takes its whole charge; only a never-refused entry stops at −C.** The plan says each charge is clamped to [−C, C]. Clamping a refusable entry would let one large entry admitted at a level just above zero cost at most C + level, and so break the bound the plan states (C + R × T + one entry) for an entry larger than C. The clamp for a never-refused entry is `max(level − charge, min(level, −C))`: it takes the level no lower than −C and never raises one that is already lower.
2. **The root's budget cannot be set by a person.** The root tenant's object is the release's: a root administrator's put of it is refused P0401 ("its writer is release"). So sub-step 2.6 shows a parent in debt changing a child's budget with `loop` as the parent and `loop/sub` as the child, the changeset in `loop` by a root administrator. The rule leaves the release's entries out of every level by actor, and `controller:sessions`' decisions out because decisions move no level in this slice.
3. **A request may skip the check before the queue by its shape, or by its request ID.** A changeset whose changes are all deletes, or all puts of tenants, goes to its turn without the first check, since it may be one that is never refused, and the check in its turn decides; so does an apply of an approval whose approved changeset has that shape. Without this, a delete would be refused before the queue while the level is below zero. A request whose ID its actor has already used goes to its turn too, which returns a committed request's stored reply. The cost: a tenant in debt can still spend turns on puts of tenants that are then refused, within its share of the queue.
4. **The first refusal names no charge when it is made before the queue.** The request has not been evaluated, so its entry's size is not known. A refusal in the turn names it ("this changeset would be charged about N bytes"; about, since the store's stamp changes the entry's length by a few bytes). Once a tenant is in debt nearly every refusal is made before the queue, so sub-step 2.3 shows a refusal in the turn with a put of a tenant.
5. **Sub-step 2.3 deletes `b-0`, not `l0`.** The tenant was still in debt from the churn when the script lowered its budget, so the put of `l0` was refused and `l0` never existed.
6. **Sub-steps 2.3 to 2.7 run at 600 bytes a minute.** After the churn the level refills at 1 KiB a second, so it is above zero within seconds. At 600 bytes a minute (C = 6,000 bytes) a few puts spend it and the debt lasts minutes, long enough for the restart, the 30 s down and the 100 refusals.
7. **Time scale 10, not 1.** `--time-scale` divides only the stage 2 timings (the fake node's and the controllers'). The running clock passes at the rate of wall time whatever the scale; the scale only sets how often the clock checks for a pause. So a budget's figures are in real time at any scale, and the script keeps the scale of its step 1. Step 2 takes about 3 min 20 s of wall time: the churn's 90 s (105 s with the last retries), the 30 s down, the rest under a minute.
8. **Sub-step 2.5 compares the levels by running time, not by "unchanged".** The running clock starts again from the last entry's running time, so the first read after the start is behind the last read before the kill by the running time since the last entry (−14 ms in one run, where the kill came just after an entry; without limit in general, Limits). The script checks that the level moved by exactly the rate times the running time between the two reads (within 1 byte of rounding), and that this running time is within 15 s, where 30 s of wall time would have refilled 300 bytes.
9. **`debug budgets` reads kind revisions from the database** as well as from the log's entries, and the store's root from `store_info`; the levels, the verdicts and the bound come from the log alone.
10. **The usage reply reads two more rows per tenant** (the budget tables), and `status` names its figures `admit_budget_refused_before` and `admit_budget_refused_in_turn`, not `budget_refusals`.

### Shortcuts

- No Go test: the conformance check is the one the plan names.
- `debug budgets` reads the whole kept log into memory, as `log read` does. It needs the log to reach back to the bootstrap and says so when it does not. It can run beside a server while no budgeted tenant writes; its reads of the database are not one transaction.
- `RunningNow` assumes one member proposes. With several, a new leader's first stamp could fall below a reading another member's admission took; the first build runs one member.
- The check before the queue reads the store once more per person's or agent's request: one read of up to three rows.
- Refusals are counted in memory, as the plan says.

### Found wrong

- **In code older than this slice:** nothing. Two facts read while building it:
  - **A failed entry costs nothing, and a tenant cannot cause one at will.** The applier's verdicts (prev, identity, name, held, a missing or retired row) are each checked by admission in the turn, against a view that holds every earlier entry, and one turn runs at a time. So a failed entry means admission and the applier disagree, which is a defect, and it is recorded in `store_failed_entries` and counted in `status`. If a tenant found one, each such entry would still need its level above zero to be admitted, and would take a turn of its share of the queue; it would cost no level, so the bound would not hold for it. `debug budgets` counts them and the script asserts none in step 1.
  - **The root's object is the release's** (difference 2).
- **In this slice, found by the independent check's script:** `cost-tenants`, which held in slice 1 when run alone, broke: `usage --tenant root` over 2,000 tenants stopped after 2,001 with R0101. Each tenant's budget read cost two more rows of the read's 10,000 (whether the tables exist, and the release's actor). Those two are now read once per read (a field on the view, one line in `view.go`), so a tenant with no budget costs no row more than in slice 1; `cost-tenants` holds again, 2,000 tenants listed, median 179 ms. `cost-children` is broken as in slice 1.
- **In this slice, found by its own runs:** sub-step 2.8 read `debug budgets`' output before writing it (two lines in the wrong order); one full run failed there and the order is fixed. the first conformance run committed a tenant object that set only `write_budget`; the store refuses an insert that does not set every field. The script's first runs met: the quiet tenant's token cannot write, so the probe runs with the owner's; the first refusal `load` printed was a Q0101 when the queue refused first, hence the per-code line; the put of `l0` refused at once (difference 5); the running clock behind after the start (difference 8). `debug budgets` run on the conformance store, which commits without admission, reports the refusable entries committed below zero and a burst over the bound, as it should.

### Pins

- Seed: release 4 `sha256:ad373730d399aedd49bfbf63cf84f8a65a42cdd52e223dd54c0af438746ab5b8` (kept), release 5 `sha256:16ceb0df9f1922cf41a9e434ed1a191c065f464c37f396e3e8038df753e6bcf2`. `debug seed --check` prints `ok` with the second.
- Sub-step 2.8's release 4 binary: commit `8a4ac8f` (`R4_REF`, or `NEXTGEN_WB_R4`). Sub-step 1.8's: `d448e69`, as before.

### Results

All on the laptop (Darwin arm64), with other agents' builds and scripts running, from `experiments/first-build`:

- `go build ./...`, `go vet ./...`, `go test ./...`: clean. `gofmt -l` on the files this slice touched: nothing.
- `debug seed --check`: `ok sha256:16ceb0df9f1922cf41a9e434ed1a191c065f464c37f396e3e8038df753e6bcf2`.
- `debug conformance`: every check ok, `ok usage` last, with the levels.
- `scripts/write-budgets.sh`, steps 1 and 2: PASS, sub-steps 1.1 to 1.8 and 2.1 to 2.8, with a `TMPDIR` ending in `/` and the binaries built by the script (about 4 min), and with one not ending in `/` and prebuilt binaries (about 3 min 45 s).
- `scripts/stage1.sh`, `stage2.sh`, `stage3.sh`, `typed-refs.sh` (with a prebuilt release 2 binary), `controllers.sh`, `stage5.sh`, `referrers.sh`: PASS.
- The independent check's script for slice 1, with a binary built from `d448e69` as the older one: every case that held in slice 1 holds, from `log-rejected` to `old-snapshot`; `cost-tenants` holds after the fix above (2,000 tenants, median 179 ms); `cost-children` is broken as in slice 1; `old-mixed` stops at the older binary's refusal (above).
- Not run: `stage4.sh`, `cp-shown.sh`, `certs-testbed.sh`, `sign-in-cp.sh`.

**The refusals**, from the run with a `TMPDIR` ending in `/` (the figures below are from it too, unless a range is given):

```text
error[Q0102] tenant root/loop has spent its write budget: its level is -1902 bytes, refilling at 61440 bytes a minute; refused before its turn; nothing was written; retry after 1857 ms
error[Q0102] tenant root/loop has spent its write budget: its level is -4207 bytes, refilling at 600 bytes a minute; this changeset would be charged about 2164 bytes; nothing was written; retry after 420684 ms
```

**The churn at 61,440 bytes a minute** (sub-step 2.2): 90 s of six workloads deleted and put again every 0.5 s, 153 cycles; `load` met Q0102 186 to 191 times and Q0101 16 to 250 times across runs, and took about 105 s with its retries. The quiet tenant's probe over the same 90 s: 180 applies, median 12 to 15 ms, 99th percentile 33 to 86 ms, no refusal and no error.

**The bound** (sub-step 2.4): the refusable writes charged to `loop` were 370,893 bytes over 105,559 ms of running time, against the limit 614,400 + 61,440 × 105,559 / 60,000 + one entry of 2,424 = 724,916 bytes. `debug budgets` found the largest burst over the rate, over any span, 308,619 bytes against its bound of 616,824; the lowest level a refusable entry was admitted at, 3 bytes.

**`debug budgets`** after the churn, in sub-step 2.4:

```text
log indexes 3..1841: 1838 entries applied and checked, 0 failed and skipped (rolled back, no charge)
tenant loop (01a25ffa-4110-7649-bde8-4e801266d206): rate 61440 bytes a minute; level -2422 bytes at running 187999 ms, as the store holds it
  charged to its level: 153 refusable entries, 370893 bytes, from running 82440 to 187999 ms; 153 never refused, 354057 bytes
  the lowest level a refusable entry was admitted at: 3 bytes (each must be above zero)
  the largest burst of refusable charges over the rate times its span: 308619 bytes; the bound, the capacity 614400 plus the largest refusable entry 2424: 616824 bytes
budgets ok: no violation
```

**`usage` in debt** (sub-step 2.5, another run):

```text
tenant root/loop (live)
  write budget (changes): 600 bytes a minute, 6000 at most; level now -4509 bytes, spent: above zero in 450885 ms of running time
  changes: 454 entries, 1062258 bytes
```

**A restart** (sub-step 2.5): −4,206 bytes at running 188,361 ms before `kill -9`; after 30 s down and a start, −4,206 bytes at 188,398 ms. In these runs the kill came within a second of the last entry, and the running time between the two reads was −32 to +37 ms. That is not a bound: the clock goes back by the time since the last entry (Limits).

**A refusal writes nothing** (sub-step 2.7): between indexes 541 and 1,841, across the churn's refusals, the log holds 306 changesets of `loop`'s, `load`'s 153 deletes and 153 puts; then 100 refused applies leave the last index at 1,854.

**Apply cost.** `scripts/stage1.sh` step 10 alone (`STEPS=10`), niced, three runs each way, alternating, a binary built from the base commit `8a4ac8f` and one from this tree. Load average (1 minute) 3.7 to 5.8 during the runs, 6.8 to 7.7 over 5 minutes. Changesets committed in 6 s:

| Case | Before: runs 1, 2, 3 | After: runs 1, 2, 3 | Median before, after |
|---|---|---|---|
| (a) 32 writers in loop | 456, 666, 541 | 669, 526, 593 | 541, 593 |
| (b) 32 writers in demo | 423, 653, 537 | 670, 528, 489 | 537, 528 |
| (c) 2 writers in loop, 2 ms pause | 390, 406, 427 | 491, 427, 441 | 406, 441 |
| (d) 2 writers in demo, 2 ms pause | 494, 408, 436 | 489, 430, 440 | 436, 440 |

All twelve runs passed. The spread between runs of one binary (up to 46 %) is larger than any difference between the binaries; no cost of the level is visible at this load. The applier adds, per entry, one read of the release's actor (cached after the first) and, for a tenant with a budget, one read and one upsert of its row; a person's or agent's request adds one read of up to three rows before the queue and one in its turn.

### Limits

- **Only the tenant's own budget is enforced.** A tenant in debt can write through a child it made with no budget; the tree (charging the nearest budgeted tenant, P0605) is slice 3's.
- **Decisions are charged to usage, not to a level.** `decision_budget` is stored and not read. Slice 4.
- **Entries that are never refused have no bound of their own.** A changeset that only changes child tenants' budgets, or only deletes, is charged and admitted at any level, and takes the level no lower than −C. The independent check sent 200 changesets that each change a child's budget, from a tenant in debt: 200 of 200 were admitted in 4.3 s, 429,951 bytes charged, about 6 MB a minute, while the level stayed at −C. Today only a root administrator can send such a changeset, since a token below the root writes nothing in this build. Slice 3 must settle it (below).
- **The running clock goes back at a restart by the time since the last entry.** It starts again from the last entry's running time, not from its last reading: the independent check saw 12 s and 51 s, and on a store where nothing writes, each restart takes that refill back. No debt is forgotten and no burst granted, since the level only falls when the clock goes back. A `Retry-After` given before the restart is too short by that idle time: a tenant is still in debt for the same running time or longer.
- **A refused `secret generate` grows the secrets provider's file.** The value is sealed before admission, which then refuses it (Q0102) and writes nothing to the store; nothing sweeps the sealed value. The order is older than this slice; this slice makes the refusal common for a tenant in debt.
- **`usage` of the root fails at about 3,000 budgeted tenants** (R0101): each budget is one more row of the read's 10,000. Slice 1's limit, met sooner; paging is slice 3's.
- **A store can be left that no build opens.** It is reached only by starting an older release's binary on this build's store when that start makes a log snapshot due: the older binary rebuilds the database with its own applier, takes an unstamped snapshot of it, and refuses (P0506). Shown with `--snapshot-every 20` on a killed store; at the default interval, a store killed one entry short of a multiple of 10,000 past its last snapshot. This build then refuses its own store: "the log snapshot at N was not written by this release's applier ... this build does not rebuild from the log below a snapshot", with `--db-check rebuild` and with `state.db` deleted too. No way out is built: with the snapshot and the database moved aside the start fails ("raft log: entries begin at N+1, but the snapshot ends at 0"), and the older binary refuses the store. Nothing is lost: the entries are intact in the log's segment files, and `log read` prints all of them; the member keeps the files and moves its first index past the snapshot. A way out needs a rebuild from the kept log below a snapshot, or a command that drops an unstamped snapshot and resets the log's start; neither is built.
- **The stamp is per database, not per entry.** It says who applied the last entry, not every one: a database another release wrote is rebuilt whole. A store from release 4 or below carries none, and is refused (P0521).
- **A refusal before the queue names no charge** (difference 4).
- **The rule is not versioned.** `debug budgets` applies this build's rule to every entry; release 5 is the first with levels, so every store it serves was written under this rule.
- **A failed entry costs no level** (Found wrong).
- **The root's budget cannot be set by a person** (difference 2).
- **A tenant deleted with a budget keeps its level row.** A retirement does not touch it; nothing reads it.
- **The refusal counters are in memory** and zeroed by a restart.
- **One member.** `RunningNow`'s bound holds for one proposer (Shortcuts).
- **Measured once, on the laptop, with other agents' builds running.**

### Assumed, for the owner to overturn

1. **A refusable entry's charge is not clamped** (difference 1). To overturn: one `max` in `StepLevels`; the bound then holds only for entries up to C.
2. **The check before the queue is skipped by a request's shape** (difference 3). To overturn: evaluate the changeset before the queue, which costs a read of the tenant's objects outside the turn, or refuse deletes before the queue while in debt.
3. **A store at release 4 or below is refused, not brought forward.** To overturn: a finalize entry that starts the levels, and a way to tell which of a store's entries were charged; slice 1's check showed a release 4 store cannot say.
4. **`decision_budget` is a field now, unread.** It is in the seed so slice 4 needs no seed change for it.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for the supervisor.

**[ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)**

- **Consequences, the paragraph slice 1 changed** ("It meters one resource, the control plane's log. ..."). After "Real budgets and weights come later, set on the tenant tree." replace that sentence with:
  > A tenant may have a write budget, a rate in bytes of log a minute with ten minutes of it in hand, set on its tenant object by its parent. The applier keeps its level on the running clock, in the entry's transaction, so a restart neither forgets a debt nor grants a burst, and a rebuild reaches the same level. Admission refuses a person's or agent's changeset or approval while the level is at or below zero (Q0102, HTTP 429, with a time to retry); nothing is written. A changeset of deletes, or one that only changes a child's budget, is charged and never refused, and takes the level no lower than minus ten minutes' worth. No tenant has a budget by default. The first build enforces a tenant's own budget only, and charges decisions to usage and not to a budget. Weights in the fair queue come later.
- **Consequences, a new item:**
  > No refusable entry is committed while its budget's level, at the entry's own running time, is at or below zero. The store stamps each entry with a running time no earlier than the one admission refilled the level to, so this can be checked from the kept log alone (`nextgen debug budgets`).

**[ADR 0027](../../../docs/adr/0027-admission-and-idempotent-requests.md)**, Consequences, a new sentence:

> A refusal for a spent write budget is a rejection like any other: nothing is stored and the request ID stays unused. A retry of a request that committed gets its stored reply while its tenant's budget is spent.

**`docs/design.md`**

- **Tenancy, "Control-plane resources are quota":** add
  > First build: a write budget per tenant on its people's and agents' writes to the log, in bytes a minute, refused at admission when spent; deletes are never refused ([ADR 0022](adr/0022-control-plane-quota-and-authorization.md)).
- **Build path, "Hooks":** "Only writes to the log are metered, as a usage figure per tenant;" becomes "Only writes to the log are metered, as a usage figure per tenant, and budgeted, by a write budget a parent sets on a tenant;".

**`docs/build-plan.md`**, **Write budgets per tenant:** "(slice 1, usage, built; …)" becomes "(slices 1, usage, and 2, a budget on people's and agents' writes, built; …)".

**`CONTEXT.md`**, a new term under Tenancy, after **Usage**:

> **Write budget**:
> A tenant's rate of writing to the control plane's log, in bytes a minute, with ten minutes of it in hand, set by its parent. Admission refuses a person's or agent's write while the budget is spent, and never refuses a delete.
> _Avoid_: Rate limit, throttle, token bucket

### The invariants step 2 proves

1. **No refusable entry was committed while its level was at or below zero**, read from the log by a rule written once and applied again offline (2.4, after the churn and again after 2.3; 2.5 after the restart; 2.8 on another store; the conformance check after each entry). `debug budgets` exits 1 on the conformance store, which commits without admission, so the check can fail.
2. **Over any span of running time at one rate, the refusable writes charged to one budget total at most its capacity, the rate times the span and one entry** (2.4).
3. **A refusal writes nothing**: across the churn's refusals the log holds exactly the changesets `load` counted as admitted, and 100 refusals leave the last index where it was (2.7).
4. **A delete, and a parent's change to a child's budget, are never refused** while the tenant's level is below zero (2.3, 2.6).
5. **A tenant's spent budget refuses nothing of another tenant's**: the quiet tenant's probe over the same 90 s has no refusal and no error (2.2).
6. **A restart neither forgets a debt nor grants a burst**: the level after `kill -9`, 30 s down and a start is the level before, moved only by the running time the server ran (2.5).
7. **The levels are a function of the log**: after each entry, after Close and Open, and after a rebuild from a snapshot (the conformance check), and `debug budgets`' levels equal the store's rows (2.4, 2.5).
8. **A release 4 binary does not open a release 5 store**, and writes no entry to it; when it has rebuilt a killed store's database before refusing, this build rebuilds it again and serves the same usage and level rows (2.8). This build does not open a store from release 4 or older (1.8).
9. **Refusals are made both before the turn and in it** (2.9).
10. **A committed request's replay is answered while its tenant is in debt**, and a new request is refused (2.10).
11. **No debt is forgiven by time alone**: a level far below −C is still below zero 20 minutes of running time later (the conformance check, 2.11).

### The feature-table sentence

"A tenant below another has its own view, a quota it cannot exceed at admission, and a usage figure charged to it." Step 2 now shows **a quota it cannot exceed at admission**, for one resource, the control plane's log, and for one tenant's own people's and agents' writes: over any span its admitted writes stay within its capacity plus its rate times the span plus one entry, checked from the log. It does not show the quota across the tree (a tenant can still write through an unbudgeted child) or on decisions; slices 3 and 4.

### After the independent check

The check found two high findings, two medium and four low, and two mutations step 2 did not catch. Each is fixed or listed:

1. **Any debt was forgiven after 20 minutes of running time** (high). `Level.At` returned a full level once the running time since the row passed 20 minutes, whatever the level. It now refills only at the rate: full once the time passes (C − level) / R, by division, in steps when the gap itself passes an int64. The conformance check gains a store of its own beside its directory (`DIR.debt`), with a running clock it holds: a tenant at 60 bytes a minute (C = 600 bytes) is charged one entry of more than 21 C at a full level, read 20 minutes and 1 s later (still below zero, above zero later by `AboveIn`), and a delete is stamped there. `debug budgets` on that store finds no violation (sub-step 2.11). `debug budgets` runs `StepLevels` and so `At`; it needs no case of its own.
2. **A release 4 binary started once on a killed store rebuilt its database and marked it clean** (high). The stamp, above. The check's `rel-r5-snapshot` holds. Its `rel-r5-killed` still reports broken, because it compares the database right after release 4's start with the one before, and release 4's own code rebuilds it: this build cannot stop that. What the case was after holds: this build then serves its own store, rebuilt from the log, with no person deleting `state.db`; sub-step 2.8's killed-store form shows usage and the level rows equal to those before release 4's start. This build's own start now reads the store's cluster version and refuses a newer store before it rebuilds or applies anything.
3. **Entries that are never refused have no bound of their own** (medium, design). Not fixed; listed under Limits, with the check's figure, and below.
4. **A committed request's replay was refused in debt** (medium). The request is looked up before the check before the queue; a replay of a committed put in debt answers its stored reply, and a new request is refused as before (sub-step 2.10).
5. **An approved delete was refused in debt** (low). An apply of an approval reads the approved changeset before the queue and skips the first check if its shape may pass; the check in the turn decides by rows, as for a changeset sent plainly.
6. **The running clock goes back at a restart by the time since the last entry** (low). Not changed; the build log's figure is corrected and the cost listed under Limits.
7. **Step 2 missed two mutations** (low). Sub-step 2.9 requires refusals both before the turn and in it, by `status` and by the refusals' words. Sub-step 2.5 reads the level again after the first entry stamped after the start, a delete: the entry's running time must follow the read before it by less than 15 s, and the level after it must be the rule's from the read before, within 2 bytes.
8. **`usage` at 3,000 budgeted tenants; a refused `secret generate`** (low). Listed under Limits.

**What slice 3 must not build on.**

- **A refusal at start as recoverable.** "Not written by this release's applier" on a log snapshot has no way out today (Limits: a store no build opens). Slice 3 adds rows that depend on other rows: build the rebuild from the kept log below a snapshot, or a command that drops an unstamped snapshot and resets the log's start, before more depends on the database.
- **The stamp as more than an index check across a raise.** The next release accepts release 5's stamp on a store it has not finalized; what it checks there is that the stamp's index is the applied index.
- **A debt as lasting.** A parent's change of rate clamps the level to the new [−C, C], so it cuts any debt to ten minutes of the new rate, and 0 then a rate fills it. Slice 3 has a parent's budget move its children's: decide whether that path clamps too.
- **A used request ID as rare.** A request whose ID its actor has used reaches the queue from a tenant in debt; the check found about 5,900 a second from 8 connections, each answered P0701 or the stored reply in its turn, writing nothing, another tenant's applies beside it unchanged. A slice that does work in the turn before the request lookup would give that work away.

**What slice 3 must settle.** A bound on entries that are never refused: a tenant in debt that changes its children's budgets, or deletes, writes to the log without limit (200 changesets in 4.3 s, 429,951 bytes, about 6 MB a minute in the check). Today only a root administrator can send them. Once a token below the root writes, a cap is needed: a rate of its own for such entries, or a charge to the parent's level. With it, paging for `usage` across many tenants.

**Changes in `internal/store`, line by line** (another track's slice touches `view.go` and `conformance/conformance.go`; this round touches neither):

- `internal/store/budget.go` (this slice's): `Level.At` rewritten, 14 lines for 6; one sentence in `StepLevels`' comment; the `math` import.
- `internal/store/stamp.go` (new, 59 lines): `refuseNewer`, the read of the cluster version and the P0506 refusal; `FirstStamped`. After a clean stop, with no write-ahead log left, it opens `state.db` as immutable, so a refused start makes no `-wal` or `-shm` file (stage 1 step 11 checks the directory is unchanged); with one, read-only through it.
- `internal/store/store.go`: the `release` import, and 8 lines in `Open` before `member.Open`: the refusal, then the stamp's two options.
- `internal/store/member/stamp.go` (new, 56 lines): the table; `stampProblem`, with its two tests; `newerStore`, which lets a snapshot of a later release's store through to the release plan's refusal.
- `internal/store/member/member.go`: 7 lines in `Options` (`Stamp`, `SameRelease`); 3 in `openDatabase` that ask `stampProblem` once the pages pass; 20 after a rebuild from a snapshot that check its copy's stamp; 7 that make the table and its row after `createStoreTables`.
- `internal/store/member/apply.go`: 6 lines in `applyBatch`, after the applied index, that write the stamp.
- `internal/store/conformance/budget.go` (this slice's): the 20-minute shortcut removed from the plan's rule; `usageDebt`, its held clock and `DebtDir`.
- `internal/store/view.go`: unchanged in this round (3 lines from the slice, above).

**New sub-steps**: 2.5 gains its second read; 2.8 gains the killed-store form; 2.9, 2.10 and 2.11 are new. No other step changed.

**Found by the reruns.** Stage 1 step 11 failed once: the first read of the cluster version opened `state.db` read-only, which made `-wal` and `-shm` files beside it, and a refused start must leave the directory as it was. It is now opened as immutable when no write-ahead log is left. In admission, the refusal before the queue named the tenant by its identity for a run, because it opened a second read while holding the first; it now reads the path in the same view.

**After the confirmation.** The independent check confirmed the round and found that the stamp was checked only at this release's cluster version: this tree built as release 6 trusted a release 5 database an older binary had rewritten, served its level rows and stamped them as its own. The stamp's two tests are now split as above: the index test on every store from release 5 up, the release test as before. Its `rel-next` case now sees release 6 rebuild that database ("state.db is at applied index 55, but its stamp says release 5 applied through index 52") and serve the level rows of before, `debug budgets` ok. The case still prints BROKEN, because it compares the whole row dump and the next release's own new term and finalize entry move the last index (54 to 57); no level row differs. It also corrected the Limits line on a snapshot without this release's stamp (above).

Stage 3 step 10 failed once: the release 5 binary's restore of a release 6 backup opens a copy with no database, so the cluster version could not be read first, and the member refused the snapshot's copy for its release 6 stamp before the release plan could name the cluster version. A snapshot copy whose store is above this release now passes the stamp check, and the release plan refuses it with P0506, as before.

### At the merge

- **The seed pin.** This slice was built beside slice 4 of the controller model, which changed two controller declarations at release 4 (pin `sha256:d627fb5f9f869821ec2bdcb421984aedf3a4f54ecd2eb8737928aadec8a550de`). Merged over it, release 5's seed carries both changes, and its pin is `sha256:c5ae1e052ec90f2652ef7769c3fec53cce37da010bfad3efc2abb8927c5eaec3`. The pins given above are this slice's own tree before the merge.
- **Two files renamed.** Both slices added `internal/store/budget.go` and `internal/store/conformance/budget.go`. This slice's are `levels.go` in both folders; the controller model's keep the name.
- **A limit found by the independent check's last pass, for the next release raise.** A release killed after it brought a store forward, while the newest log snapshot is still the previous release's, refuses its next start once: "the log snapshot was not written by this release's applier". The start after that serves with the right rows, because the refused start has already replaced the database with the snapshot's copy. It holds from a raise until the new release's first log snapshot. Nothing shows at release 5, which starts on a fresh store. To settle before the next raise: take a log snapshot at finalize, or accept the previous release's stamp on a snapshot from before the finalize.

## Build log: slice 3

### What was built

- **The budget along the tree** (decision 2, option C). A write is charged to the nearest tenant at or above its own that has a write budget. A budgeted tenant's level, the **changes** level, refills at its **own rate**: its `write_budget` less the budgets of its nearest budgeted descendants. So the own rates in a subtree add up to its top's budget, and the subtree never refills faster than its top allows. `store.Draws` finds the budget a tenant draws on; admission uses it before the queue and in the turn, and the refusal names both tenants: "error[Q0102] tenant root/team has spent its write budget: ...; a write in root/team/b draws on the budget of root/team; ...". At an own rate of 0 it adds "(the budgets of the tenants below it hold all of it: lower one to write here)", and its `Retry-After` is 60 s.
- **What a change of budgets does to the levels.** `StepLevels` still runs once per entry, for the applier and for `debug budgets`. For a tenant Y whose budget changes, and A, the nearest budgeted tenant above Y, each level is first refilled at its old rate to the entry's running time:
  - **Y gains a budget.** Y's own rate is its budget less what the budgets below it hold. With an A, each of Y's levels starts with what A's has above zero, up to Y's capacity, taken from A's. When A's changes level is at or below zero, Y's changes level takes its share of A's debt instead: A's level times Y's own rate over A's old own rate, rounded toward more debt, and A keeps the rest. The debt follows the rate (fix round). A's own rate falls by Y's. With no A, Y's levels start full, as in slice 2.
  - **Y's budget changes.** Y's own rate moves by the change, and A's moves the other way. With an A, no level is raised: each is lowered to its new capacity when above it. With no A, each is clamped to its new [−C, C], as in slice 2.
  - **Y's budget goes to 0.** Y's levels are removed. With an A, Y's changes level passes to A's, debt included, and only the allowance's debt passes to A's allowance. A's own rate rises by Y's, and each of A's levels is lowered to its capacity when above it. With no A, Y's levels go.
- **P0605**, at plan time, in a new file `internal/admission/budgettree.go`, called once from `evaluate`. For each tenant object in the changeset whose `write_budget` is set, it refuses:
  - a budget below what the budgets under that tenant already hold, naming the tenant, its budget and the total;
  - a change that makes the budgets below the nearest budgeted tenant at or above the changeset's tenant total more than that tenant's budget, naming it, its budget and the total. For example: "error[P0605] tenant.write_budget: tenant root/team has a write budget of 122880 bytes (120 KiB) a minute, and the budgets of its nearest budgeted tenants below it would total 153600 bytes (150 KiB)".
  
  A negative value is refused too, but the tenant kind's own bounds (`min 0`) refuse it first, so that branch is not reached through the API.
- **The allowance: a bound on the entries a spent level never refuses.** Every budgeted tenant has a second level, the allowance, in the share `allowance` of the same table. It refills at the tenant's whole budget, not its own rate, and holds ten minutes of it. An entry on the never-refused list (a changeset of deletes, or one that only changes child tenants' budgets) is charged as before to the changes level, no lower than −C, and is charged whole to the allowance of the same tenant. Admission refuses it in its turn while that allowance is at or below zero, with `Q0104` ("error[Q0104] tenant root/flip has spent its write budget's allowance for deletes and child budgets: ..."), HTTP 429 with `Retry-After`. The code is one constant, `admission.CodeAllowance`.
- **`usage` in pages**, each page its own read, as `referrers` does. The walk is depth first, children by name, read one child at a time, so a page stops after `--limit` tenants (default 500, at most 1,000) wherever it is. A truncated reply names the last tenant it read (`--after ID`). The next page reads the tenants from the asked one down to that tenant again, then goes on with its children and its later siblings, then up the tree. An `--after` not below the asked tenant is refused. For each tenant shown, `usage` prints the budget it draws on ("  draws on the budget of root/team"), and for a budgeted tenant its budget, what the budgets below it hold, and its allowance. The JSON reply gains `visited`, `truncated` and `next`, and each budget gains `budget`, `held`, `allowance_level` and `allowance_capacity`. Tenants are listed depth first by name, where slice 2 sorted them by path.
- **`debug budgets` over the tree.** It builds the tenant tree from the log's tenant inserts and runs the one rule over it. It compares both shares' rows with the store's. Beside slice 2's checks, it adds:
  - no never-refused entry committed while its allowance was at or below zero;
  - per tenant, the largest burst of never-refused charges over its budget times the span, against ten minutes of the budget plus the largest such entry;
  - per top (a budgeted tenant with no budgeted tenant above it), every refusable entry charged anywhere in its subtree, with the largest burst over the top's budget times the span, against ten minutes of the budget plus one entry for each level charged.

  A top's span starts again when its budget changes or it stops being a top.
- **`write-budgets.sh` step 3**, seven sub-steps, on a store of its own; the seventh came in the fix round. `STEPS` defaults to "1 2 3".

### Files

- `internal/store/levels.go` (slice 2's): `StepLevels` along the tree, with `LevelTree` (a level, a parent, every budgeted level) in place of one level lookup, and `LevelChange` in place of `Set`; `ShareAllowance`; `Level.AboveIn` returns −1 at a rate of 0; `Budgets.Allowance`; `Draws`; the applier's reads of the tree in its transaction (`levelTree`), one row at a time, since the apply loop's transaction reads single rows.
- `internal/store/usage.go`: `PositionAfter`, 5 lines.
- `internal/admission/budget.go`: `Draws` before the queue and in the turn; the allowance check in the turn; `CodeAllowance`; `Spent` gains `From` and `Allowance`, and `Code()`.
- `internal/admission/budgettree.go` (new): P0605.
- `internal/admission/evaluate.go`: the code constant and the call, 4 lines.
- `internal/api/usage.go`: the paged walk.
- `internal/cli/usage.go`: `--limit`, `--after`, and the new lines.
- `cmd/nextgen/debug_budgets.go`: the tree, the allowance and the top's bound.
- `scripts/write-budgets.sh`: step 3, its header lines, and `STEPS`.

Not touched: `internal/api/server.go` (the allowance's refusal is a `*admission.Spent` and maps to 429 as Q0102 does), `internal/store/view.go`, `internal/store/conformance/*`, the seed, the release, the entry format and the node protocol.

### Differences from the plan, and why

1. **The never-refused bound is a second level, not a charge to the parent's level.** "What slice 3 must settle" offered "a rate of its own for such entries, or a charge to the parent's level". Charging the parent's level would let a parent in debt neither delete nor lower a child's budget, the way out the never-refused list exists for. A rate of its own, the allowance, at the tenant's whole budget, keeps both and bounds them. (Assumed 1.)
2. **A budget made below another does not start full.** The plan says a budget made new starts full (slice 2). Inside a budgeted subtree, a full start would let a parent mint ten minutes of a child's rate each time it removes and makes the child's budget. It starts with what the one above has above zero, and below a spent one with its share of the debt. (Assumed 2.)
3. **The plan's file list missed three files**: the paging needs `internal/api/usage.go` and a constructor for `store.Position`, which lives in `view.go` with unexported fields. `PositionAfter` is in `usage.go`, so `view.go` is untouched. P0605 is in a file of its own, so `evaluate.go` gains one call and one constant.
4. **P0605's negative branch is not reached through the API**: the tenant kind refuses a negative `write_budget` first (min 0).
5. **"Existing script steps that change: none" is wrong.** Two checks in step 2 move because of the tree (below, Found wrong).

### Shortcuts

- **The applier finds what the budgets below a tenant hold by reading every budgeted tenant's row**, one row at a time, and walking each one's parents, when an existing tenant gains a budget. A tenant inserted with a budget holds nothing below it and skips the scan. At 20,000 budgeted tenants and depth 64 that is up to 20,000 row reads and 20,000 parent reads in one entry's apply. A cached parent is read once.
- **P0605 walks the subtree in the view** when an existing tenant without a budget is given one, stopping at budgeted tenants. A large subtree passes the read's budget and the apply fails with R0101, as the plan's "What could go wrong" says.
- **`usage` reads one child at a time**, one query each, so a page of 500 tenants is about 1,500 small queries in one read.

### Found wrong

- **A spent tenant wrote on through a child it gave a budget to** (found by the independent check; fixed in the fix round). As first built, a budget made below a spent one started at 0 with a rate of its own, so it was above zero a millisecond later and admitted one entry of any size. Removing the child's budget passed its debt up, and the cycle repeated: 12 of 12 puts of about 120 KB each were admitted through a child at 1 byte a minute, with the top spent. `debug budgets` reported the violation on those stores; admission let it through. Step 3 never made a budget in debt and wrote below it, so it did not meet it. Now the new level takes its share of the debt (Assumed 2), and sub-step 3.7 runs the cycle.
- **Step 2 moved in two places because of the tree.** The numbers are those of the file at 013155d.
  - **Line 770, sub-step 2.6**: `need "  write budget (changes): 600 bytes a minute, 6000 at most; level now 6000 bytes" "usage --tenant loop"`. In 2.6, loop (600 bytes a minute, in debt) gives its child sub a budget of 600. In slice 2 sub started full. Now sub's own rate is all of loop's, so it takes all of loop's debt, and refills at 600 bytes a minute. When root then sets loop's budget to 0, sub keeps its level: a removal above does not refill the levels below. The check now reads the line without its last figure, then needs sub's level below zero and no more than 2,200 bytes (the change's own charge) below loop's level read at the top of 2.6. Then loop, under no budget, removes sub's budget, so that 2.7 and 2.10 meet loop with all of its 600 bytes a minute, as in slice 2. This is the independent check's change, with the level test moved for the fix.
  - **Line 956, sub-step 2.10**: `need committed "a put in loop with a request ID"`. With sub's budget left in place, loop's own rate after 2.10 sets it to 600 again was 0, and the put was refused Q0102. With sub's budget removed in 2.6 it is not touched, and passes. (Sub-step 2.7 makes the same setting; it waits only for a refusal, and now meets it at 600 bytes a minute again.)
- **The allowance's check in the turn first refused the release's own entries.** `StepLevels` charges the release's actor to no level, but `budgetInTurn` would have read the allowance for them. Found on reading, before any run hit it; the check now skips the release's actor, as the rule does.
- **The line "draws on the write budget of PATH" first broke the attack's harm-scope**, which counts the lines holding "write budget" in a tenant's own usage. The line now reads "draws on the budget of PATH", and harm-scope holds.

### Pins

The seed pin is unchanged: `sha256:c5ae1e052ec90f2652ef7769c3fec53cce37da010bfad3efc2abb8927c5eaec3`. No release raise, no entry-format change, no node-protocol change, no new table or column. The allowance is rows of the existing `store_budget` table, share `allowance`.

### Results

One run each, on the laptop, loopback only, from `experiments/first-build`. These are the build's, before the fix round; the fix round's are under "Fix round".

- `scripts/write-budgets.sh`, NEXTGEN unset: PASS 1.1 to 1.8, PASS 2.1 to 2.5, then `FAIL in step "2. ...": usage --tenant loop lacks "  write budget (changes): 600 bytes a minute, 6000 at most; level now 6000 bytes"`; usage read `level now 0 bytes`. That is the moved line 770 (Found wrong).
- `STEPS=3 scripts/write-budgets.sh`, NEXTGEN unset: PASS 3.1 to 3.6, PASS 3. The figures it judged:
  - 3.1: 6 puts of 100 workloads in team/a took team to −110818 bytes; team/b's apply: "error[Q0102] tenant root/team has spent its write budget: ...; a write in root/team/b draws on the budget of root/team; refused before its turn; ..."; team/c's apply admitted, its own level about 611,900 bytes.
  - 3.2: team/b at 92160 refused "error[P0605] tenant.write_budget: tenant root/team has a write budget of 122880 bytes (120 KiB) a minute, and the budgets of its nearest budgeted tenants below it would total 153600 bytes (150 KiB)"; at 61440 admitted; team's own rate 0, `above_in_ms` −1, a put in team/a refused "refilling at 0 bytes a minute (the budgets of the tenants below it hold all of it: lower one to write here)", retry after 60000 ms.
  - 3.3: "as a top, root/team and every tenant below it: 7 refusable entries, 726268 bytes; the largest burst over its budget 122880 bytes a minute times its span: about 725,200 bytes; the bound, ten minutes of the budget 1228800 plus one entry of 120623 for each of the 2 levels charged: 1470046 bytes".
  - 3.4: 4546 tenants (wide, 45 children, 100 below each) in 10 pages of at most 500, each its own read; the 46 with a charge each shown once; `--limit 1001` refused, and an `--after` not below the asked tenant refused.
  - 3.5: flip at 600 bytes a minute, spent; 200 changes of its child's budget: 2 admitted, 198 refused Q0104; the live log grew by 2402 bytes, the last index from 69 to 71. `debug budgets`: "never refused and charged to its allowance: 2 entries; the lowest allowance one was admitted at: 888 bytes"; "the largest burst of never-refused charges over its budget times its span: 4225 bytes; the bound, ten minutes of its budget 6000 plus the largest such entry 2114: 8114 bytes".
  - 3.6: `load --churn` in team/c, `kill -9` after 6 s, a start: `debug budgets` prints budgets ok on the killed store and after the start, both shares' rows equal to the rule run over the log; `usage` reads team/c at the log's row refilled to its running time.
- A copy of the script outside the tree, with only lines 770 and 956 adapted (the first without its last figure, the second's `setbudget loop 600` before it at 1200), NEXTGEN set to this build and NEXTGEN_WB_BASE and NEXTGEN_WB_R4 to binaries of d448e69 and 8a4ac8f: PASS 1.1 to 1.8, 2.1 to 2.11, 3.1 to 3.6, PASS. In 2.6, sub's level after loop's budget goes is 0, not 6000.
- `scripts/stage1.sh`, NEXTGEN unset: PASS.
- `scripts/typed-refs.sh`, NEXTGEN unset: PASS.
- `go build ./... && go vet ./... && go test ./... && go run ./cmd/nextgen debug seed --check`: ok, `ok sha256:c5ae1e052ec90f2652ef7769c3fec53cce37da010bfad3efc2abb8927c5eaec3`.
- `gofmt -l cmd internal`: nothing.
- `nextgen debug conformance --dir <an empty folder>`: 13 checks, all ok (verdicts, replay, rebuild, subscribe, history, times, pools, nested, refhistory, records, retirement, usage, budget).
- `verify/attack/write-budgets-slice2-attacks.sh`, NEXTGEN set, no older binary: before this slice 20 HELD, 2 BROKEN, 13 NOT RUN, 3 NOTE; after, 18 HELD, 4 BROKEN, 13 NOT RUN, 3 NOTE.
  - shape-flips: BROKEN to HELD, "0 of 200 changes of a child's budget admitted in debt". Its flips set the child to about 2000 bytes a minute under a parent at 600, so P0605 refuses them at plan time; it no longer measures the allowance. Sub-step 3.5 does.
  - shape-mixed, shape-own, shape-child: HELD to BROKEN. Each waits for Q0102 and is now refused P0605 at plan time instead, since each gives a child a budget above its parent's 600 bytes a minute (2000, 1000000 and 1000000000). Each is still refused and writes nothing; shape-own's rate after is still 600. The cases match the code, not the outcome.
  - shape-through, a NOTE: "0 of 10 puts in its child root/loop/sub ... are admitted" (slice 2: 10 of 10). The child without a budget now draws on loop's. The note's fixed words still say "charged to the child and to no budget".
  - none-secret is BROKEN as before: a secret is sealed before the refusal. Not this slice's.

### Limits

- **A subtree's never-refused entries are bounded per budgeted tenant, not per subtree.** Each allowance refills at its tenant's whole budget, and budgets nest: a child's budget is part of its parent's. So a subtree with budgets nested d deep may write never-refused entries at up to d times its top's budget, plus ten minutes of each. Bounding them by the top's budget alone means sharing the allowance up the tree, so a sibling's deletes could refuse another's.
- **A tenant's own rate can be 0.** Once the budgets below a tenant hold all of it, every refusable write in that tenant, and in its children without budgets of their own, is refused until a child's budget is lowered. The refusal says so. Lowering one is never refused for the changes level and is bounded by the allowance.
- **A store whose nested budgets were set by a slice 2 build is trusted.** Its rows follow slice 2's rule (each budget bounds its own tenant only, no allowance row); this build charges by the tree from then on, and `debug budgets` reports the difference as a violation. `--db-check rebuild` replays the log under this build's rule.
- **Before the queue, admission now walks up the tree** to the budget a request draws on: one row of levels and one tenant row a level, up to 64 levels, for every person's or agent's request, outside the turn. A used request ID is looked up only after that, as before, and only when the budget is spent.
- **Tenants are not deleted or moved in this build.** The rule does not handle a budgeted tenant that disappears; nothing reaches that.
- **The allowance of a tenant that loses its budget is not returned** above zero to the one above it, only its debt. A parent that makes and removes child budgets loses allowance each time.
- **`usage` pages are not one snapshot.** A tenant added on a branch a page has passed is not shown; one added ahead of it is.
- **One member; measured once, on the laptop.**

### Assumed, for the owner to overturn

1. **New: for the owner to overturn. The never-refused bound is the allowance:** every budgeted tenant's second level, which refills at its whole budget, holds ten minutes of it, and refuses a delete or a change to a child's budget while at or below zero (`Q0104`). Over any span at one budget, the never-refused entries charged to one tenant total at most ten minutes of its budget, its budget times the span, and one entry. The check's attack of 200 changes of a child's budget, from a tenant at 600 bytes a minute in debt, now commits 2 (sub-step 3.5); slice 2 committed 200, about 6 MB a minute.
   - **Why it cannot lock a tenant in.** The allowance is only charged while it is above zero, so it is never more than one entry below zero, plus the debts of children's allowances that pass up when their budgets are removed. Its rate is the whole budget, above 0 for every budgeted tenant, so it is above zero again within about one entry's charge divided by the budget: under a second at 120 KiB a minute and 2 KB entries, two to three minutes at 600 bytes a minute. A tenant whose own rate is 0 still has its whole budget as its allowance, so it can always delete and lower its children's budgets.
   - **The smallest that bounds them.** It adds no table, no field and no code beyond one refusal. The level, the charge and the refill are the slice 2 rule. Admission reads one more row, only for entries on the never-refused list.
   - **To overturn toward "no bound":** remove the allowance check in `budgetInTurn` (one `if`). Slice 2's figure comes back, about 6 MB a minute from a tenant in debt.
   - **To overturn toward "charge them to the parent's level, refusable":** remove them from `AlwaysAdmitted`. Deletes and the lowering of a child's budget are then refused in debt, the lock-in the list exists to prevent.
   - **To overturn toward a bound per subtree:** charge every allowance up the tree and refuse on any. A sibling's deletes could then refuse another's.
2. **New: for the owner to overturn. A budget made below another starts with what the one above has above zero, up to its capacity, taken from it; below one at or below zero, it takes its share of the debt: the debt follows the rate.** The share is the level above times the new own rate over the old own rate above, rounded toward more debt; the one above keeps the rest. Each level in the subtree is then above zero no sooner than the spent one would have been, and each then admits one entry, the bound's "one entry for each level charged". Starting full, or at 0 below a spent one, cost the subtree bound: a full start adds ten minutes of the child's rate at each make-and-remove, and a start at 0 let a spent tenant write one entry through the child at each make-and-remove (Found wrong). To overturn toward refusing the making of a child's budget while the level above is spent: one check in admission, and sub-step 2.6's passing check ("loop below zero changes its child's budget: admitted") becomes a refusal.
3. **New: for the owner to overturn. Inside a budgeted subtree no change of budgets forgives a debt.** A changed budget lowers a level to its capacity and never raises it. A removed budget's debt passes to the budget above. A debt is paid at the rate, or forgiven by a writer under no budget: at a top, slice 2's clamp to [−C, C] stays, and a top's budget removed forgives its own levels. Neither forgives the levels below. To overturn toward slice 2's clamp everywhere: one branch in `StepLevels`; the subtree bound then holds only between changes of budgets.
4. **New: for the owner to overturn. When a top's budget is removed, the budgets below it keep their levels.** They become tops with whatever they held, which may be a debt (step 2's line 770). To overturn: they start full, as a budget made new at a top does. That costs nothing in the bound, since the writer who removes a top's budget is under no budget, but it forgives their debts.
5. **New: for the owner to overturn. The allowance is charged to the tenant whose changes level is charged**, the nearest budgeted one, not the tenant written in. A child without a budget deletes from its parent's allowance.
6. **New: for the owner to overturn. `usage` lists tenants depth first, by name**, where slice 2 sorted them by path. They differ only where a name holds a character that sorts before "/".

### What slice 4 must not build on

- **The allowance as a bound per subtree.** It bounds one tenant's never-refused entries; nested budgets add up (Limits). A decisions share along the tree has the same choice to make.
- **A store whose budgets were nested by a slice 2 build.** Its rows are not the tree's until rebuilt.
- **The scan of every budgeted tenant in the apply** when an existing tenant gains a budget. It is linear in budgeted tenants, inside the apply loop. Slice 4's decisions share should not add a second scan; keep what the budgets below hold in a row if it needs it.
- **The walk up the tree before the queue for every request.** It is up to 64 levels of two rows. A deep tree makes every request pay it before the queue; a used request ID pays it too, before its lookup, as before slice 3 it paid one row.

### Settled from "What slice 3 must not build on"

- **A refusal at start as recoverable.** Nothing in this slice runs at start or adds a refusal there. The new rows (the allowance, own rates that depend on the budgets below) are written by the applier from the log, like slice 2's, so a rebuild reaches them; sub-step 3.6 shows it after `kill -9`. The way out of an unstamped snapshot is still not built.
- **A debt as lasting.** A parent's change of its own budget now moves its own rate and the levels of the tenants that draw on it, and never the level of a child with a budget of its own. Inside a budgeted subtree, no change of budgets raises a level: a debt is paid at the rate, or passes up when a budget is removed. At a top, slice 2's clamp stays: the writer there is under no budget. (Assumed 3 and 4.)
- **A used request ID as rare.** A used ID from a tenant in debt writes nothing: in the turn, the replay of a committed request and P0701 come before evaluation, P0605 and the budget check, so this slice adds no work in the turn before the lookup. Before the queue, the walk up the tree comes before the lookup, at most 64 levels (Limits). The ID is no way round the tree's bound: a replay answers the stored reply of an entry already charged, and anything else is refused.

### Codes

- **`Q0104`**, allocated by the supervisor: an entry a spent level never refuses (a changeset of deletes, or of changes to child tenants' budgets), refused because the allowance of the budget it draws on is spent. Names the tenant, the allowance's level, its rate, the charge and the time to retry. HTTP 429 with `Retry-After`. Q0103 is slice 4's.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for the supervisor.

**[ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md)**, Consequences, the paragraph slice 2's text added. Replace "The first build enforces a tenant's own budget only, and charges decisions to usage and not to a budget." with:

> A write is charged to the nearest tenant at or above its own that has a write budget, and a budget is shared with the budgets below it: a tenant's level refills at its budget less what its nearest budgeted descendants hold, and a budget that does not fit is refused when it is planned (P0605). So a subtree never writes more than its top's budget allows. Deletes and changes to a child's budget are charged besides to an allowance that refills at the tenant's whole budget, and are refused only while it is spent. The first build charges decisions to usage and not to a budget.

And the Consequences item slice 2 added gains a second sentence:

> No entry that a spent budget never refuses is committed while its allowance is at or below zero, and the refusable entries charged within a subtree, over any span, stay within ten minutes of its top's budget, the budget times the span, and one entry for each level charged; `nextgen debug budgets` checks both from the kept log.

**`docs/design.md`**, Tenancy, the first-build sentence slice 2 proposed, becomes:

> First build: a write budget per tenant on its people's and agents' writes to the log, in bytes a minute, shared down the tenant tree and refused at admission when spent; deletes are refused only when a second, larger allowance is spent ([ADR 0022](adr/0022-control-plane-quota-and-authorization.md)).

**`docs/build-plan.md`**, Write budgets per tenant: "(slices 1, usage, and 2, a budget on people's and agents' writes, built; …)" becomes "(slices 1, usage, 2, a budget on people's and agents' writes, and 3, the budget along the tree, built; …)".

**`CONTEXT.md`**, the term **Write budget** becomes:

> **Write budget**:
> A tenant's rate of writing to the control plane's log, in bytes a minute, with ten minutes of it in hand, set by its parent and shared with the tenants below it that have none of their own. The budgets of a tenant's children may not total more than its own. Admission refuses a person's or agent's write while the budget is spent; a delete is refused only while the budget's allowance, which refills at the whole budget, is spent too.
> _Avoid_: Rate limit, throttle, token bucket

### The invariants step 3 proves

1. **A subtree's refusable writes never pass the budget at its top**: over any span at one budget, the refusable writes charged anywhere in the subtree total at most ten minutes of the top's budget, the budget times the span, and one entry for each level charged, read from the log (3.3; 3.7, where a spent tenant gives a child a budget, writes through it and removes it, eight times; and `debug budgets` after 3.5 and 3.6).
2. **A tenant with its own budget is never refused because a sibling spent theirs**: with team's level spent by team/a, team/c's write is admitted (3.1). Once a tenant has its own level, only its own charges lower it.
3. **The never-refused bound**: over any span at one budget, the deletes and changes to child budgets charged to one tenant's allowance total at most ten minutes of its budget, the budget times the span, and one entry; 200 changes of a child's budget from a tenant in debt commit 2 (3.5).
4. **The levels are a function of the log**: after `kill -9` mid-churn and a start, `debug budgets` reaches the store's rows, both shares, by the rule over the log, and `usage` reads the log's row refilled to its running time (3.6).

### The feature-table sentence

"A tenant below another has its own view, a quota it cannot exceed at admission, and a usage figure charged to it." Step 3 shows **a quota it cannot exceed at admission across the tree**, for the control plane's log: a tenant's people's and agents' writes, and those of every tenant below it, stay within its write budget, checked from the log. It does not show the quota on decisions; slice 4.

### Fix round

The independent check found one defect to fix before the merge, and a gap in step 3 that let it through. Each item below is the finding, what changed, and the command that shows it. One run each, on the laptop, loopback only, from `experiments/first-build`.

1. **A spent tenant wrote on through a child it gave a budget to.** Code, high.
   - **The change.** In `StepLevels`, a tenant that gains a budget below one whose changes level is at or below zero takes its share of that debt: the level above times the new own rate over the old own rate above, rounded toward more debt (`debtShare`, in `math/big`, since a level times a rate can pass 64 bits). The one above keeps the rest. A level above zero is carved as before. So each level in the subtree reaches zero no sooner than the spent one would have, and each then admits one entry, which is the bound's own "one entry for each level charged". The allowance is unchanged: the change of a child's budget is itself charged to the allowance above, and refused Q0104 while it is spent.
   - **Before**, a build with the new branch switched off: `NEXTGEN=<that build> ONLY=shed bash verify/attack/write-budgets-slice3-attacks.sh` printed BROKEN three times: shed-one 12 of 12 puts of about 120 KB admitted through a child at 1 byte a minute, shed-many 15 of 15, shed-full 8 of 8.
   - **After**: `NEXTGEN=<this build> ONLY=shed bash verify/attack/write-budgets-slice3-attacks.sh` printed HELD three times: 0 of 12, 0 of 15, 0 of 8, and `debug budgets` exit 0 with no violation line on each store. In shed-full the parent's changes of the child's budget were refused Q0104 57 times and sent again.
   - "The debt follows the rate" holds in the code as built: the share is the only place a level is made below a spent one, and the removal already passed the debt back up.
2. **Step 3 had no sub-step that made a budget in debt and wrote below it.** Code, medium.
   - **Sub-step 2.6**, the independent check's change: the usage line is read without its last figure; sub's level must be below zero and no more than 2,200 bytes below loop's level read at the top of 2.6 (the change's own charge). With the fix, sub's own rate is all of loop's, so it takes all of loop's debt: the run read sub at −6000 bytes with loop at −6000. Then loop, under no budget, removes sub's budget, so 2.7 and 2.10 meet loop with all of its 600 bytes a minute. Line 956 (2.10) is not changed.
   - **Sub-step 3.7**, new: `shed` at 61440 bytes a minute is spent by puts of 100 workloads in itself; then eight times it gives its child `kid` 1 byte a minute, puts 100 workloads in `kid`, and removes kid's budget, waiting on Q0104 when the allowance is spent; then `debug budgets` must print `budgets ok: no violation`.
   - **Broken once**: `NEXTGEN=<the build with the branch switched off> STEPS=3 scripts/write-budgets.sh` passed 3.1 to 3.6 and failed 3.7: "violation: tenant root/shed: its subtree's burst of 1686398 bytes over its budget passes the bound of 855650", 14 refusable entries charged in the subtree.
   - **Whole**: `scripts/write-budgets.sh`, NEXTGEN unset: PASS 1.1 to 1.8, 2.1 to 2.11, 3.1 to 3.7, PASS. 3.7 printed "0 admitted, 8 refused; kid's level after its last gain -3 bytes", the refusal "error[Q0102] tenant root/shed/kid has spent its write budget: its level is -3 bytes, refilling at 1 bytes a minute; refused before its turn; nothing was written; retry after 136052 ms", and the top's line "6 refusable entries, 723750 bytes; the largest burst ...: 723111 bytes; the bound ...: 735025 bytes".
3. **The plan.** "What was built", "Differences" 2, "Found wrong", Limits, "Assumed" 2 and 4, "What slice 4 must not build on", "Codes" and invariant 1 restated to match.
4. **The code.** `Q0104`, allocated, replaces the placeholder in `admission.CodeAllowance`, the script (3.5 now matches "error[Q0104] tenant root/flip ...") and this plan, and has a row in the codes table. `load` and `probe` now count it as a code.

The rest of the pre-check, NEXTGEN unset: `nice -n 19 go build -p 2 ./...` ok; `go vet ./...` ok; `gofmt -l cmd internal` prints nothing; `go test ./...` ok; `go run ./cmd/nextgen debug seed --check` prints `ok sha256:c5ae1e052ec90f2652ef7769c3fec53cce37da010bfad3efc2abb8927c5eaec3`; `scripts/stage1.sh` PASS; `shellcheck scripts/write-budgets.sh` prints nothing.

Not fixed, as the check listed them: the bound's last term grows with the number of budgets below a top; the allowance is carved away by setting up budgets; changes of budgets destroy level; one changeset that gives 1,000 tenants a budget holds up every tenant's commits; three slice 2 attack cases print BROKEN for a correct refusal.

### Left open by the confirmation

The check of the fix round found the same defect in one more shape, and it is merged as it stands: the piece stops at this slice, with one fix round.

- **A subtree whose top's own rate is 0 still writes on.** `team` has a budget and its child `c` holds all of it, so `team`'s own rate is 0, and `c` is spent. One changeset in `team` gives `b` 1 byte a minute and lowers `c` by 1, naming `b` first; P0605 admits it, since together they add nothing. `b` starts at 0 with a rate, and puts in `b` are admitted: 8 of 8 of about 119 KB, past the top's bound, and `debug budgets` exits 1 with a violation. With `c` named before `b` it holds.
- **The cause** is a choice of the fix round: `debtShare` gives the new level no debt when the old own rate above is 0 or less.
- **The smallest change, by reading, not run:** a part above 0 against a whole of 0 or less takes all of the debt, as a part at or above the whole already does. A sub-step beside 3.7 with this shape would keep it shown.
- **Shown by** `verify/attack/write-budgets-slice3-confirm.sh`: `swap-first` prints BROKEN, `swap-last` HELD.

So step 3's sentence holds for the shapes it runs, and not for this one.
