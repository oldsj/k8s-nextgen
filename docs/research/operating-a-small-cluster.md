# Operating a small cluster: what goes wrong with one control plane

Compiled on 2026-12-08. This note gathers what goes wrong with a small Kubernetes cluster that has one control-plane machine and one etcd member, from monitoring figures, a member's log and incident notes. The aim is to test the design against a small installation, of the kind the design says it serves. The figures are examples of what such an installation shows, and the cluster is not described.

Quantiles from etcd's histograms are interpolated inside power-of-two buckets, so a p99 of 18 ms means between 16 and 32 ms, near the bottom. Statements marked "Inference" are this note's reading, not something measured. Anything not checked is under "Not verified".

## Summary

- **The disk is the problem the design shares.**
  - A shared consumer disk syncs with a median under 2 ms, and with a p99 of 16 to 18 ms, three times the consumer NVMe drive on which the store met its latency limit.
  - Several syncs a day take over half a second.
  - The design's store syncs twice per decision, so such a disk is a harder case than any the spikes ran. It is also outside the probation as written.
- **The worst incidents are not about the store's speed.** They are:
  - the machine under a VM taking the control plane's CPU
  - a controller that recreated objects every few seconds for days
  - neighbours on the same disk
  - a restore nobody had rehearsed
- **The design answers the runaway writer and the noise in the store on paper.** Its answers are control-plane quota, observations kept out of the log and damped diagnoses. It does not address:
  - starvation by the machine underneath
  - a control plane that returns from a long pause
  - backup cost
  - the control plane's own health
  - the footprint of a member

## What hurt, with numbers

### 1. Sync latency on a shared consumer disk

etcd's write-ahead log sync, against the disks the store spike used ([spike-store.md](spike-store.md)):

| Disk | Sync p50 | p99 | Tail |
|---|---|---|---|
| The spike's shared virtual disk, where B1 failed | about 2.3 ms | | |
| A laptop VM's virtio disk | 1.76 ms | 8.2 ms | max 45 ms |
| A laptop's consumer NVMe, full flush ([the cheap case](spike-store.md#the-cheap-case-one-member-on-one-consumer-nvme-drive)) | 4.07 ms | 5.3 ms | max 33.9 ms |
| **A virtual disk on shared consumer SSDs** | **1.5 ms** | **18.1 ms** | **p99.9 60.8 ms; several syncs a day over 0.5 s** |

- **Slow applies.** etcd reported about 40 applies an hour over its 100 ms threshold, the slowest at 604 ms.
- **The same disk can differ sixfold.** The median was 9.0 ms under one VM and 1.5 ms under another, with no cause found.

### 2. Neighbours on the same disk

| Neighbour | Effect on the control plane |
|---|---|
| Formatting a new volume with discard | One sync of 20 s, failed readiness probes, controllers restarted |
| Writes at 201 MiB/s, queue depth 32 | WAL p99 197 and 123 ms in two minutes, applies up to 473 ms |
| Dumping several databases at once | WAL p99 88 ms for a minute, from 31 ms |
| A nightly TRIM | WAL p99 35 to 57 ms, from 31 ms |
| An hourly backup of the whole store | The whole database streamed out every hour, about 30 s each time |

A storage test beside a control plane needs a watcher that stops it on a slow sync.

### 3. Flushes that return early

A storage target can acknowledge a sync tens of seconds before the data leaves its memory, when its driver's default leaves FUA and sync-cache emulation off. A median sync that is faster than a drive's own full flush is a sign of it, and proves nothing.

### 4. CPU taken by the machine underneath

When the machine under a control plane's VM is busy, the VM can lose more than half of its CPUs to steal for the length of an hour, with almost no iowait.

- **API.** The controllers' calls took 7 to 13 s at p99.
- **Controllers.** Six failed to renew their leader-election leases within 5 s, lost them and crash-looped.
- **etcd.** WAL p99 114 ms, commit p99 185 ms, and 1,397 slow applies in the hour.
- **What helps.** An alert on steal. What an operator wants is a control plane that is made to work there by quotas and priorities.

### 5. One control-plane machine

- **Its reboot stops everything that decides at once.** Workloads keep running, but nothing can be placed or changed.
- **What people assume** is that workers are fine without the control plane. They then learn that a database's failover needs one that is up.

### 6. Writers that do not stop

- **A controller in a loop.** One that recreates a failed object with no backoff made about 4,300 pods an hour. Over two days:

  | Measure | Before | After |
  |---|---|---|
  | etcd keys | about 7,300 | about 30,000 (mostly Events, which expire after an hour) |
  | Event writes | 0.33/s | 6/s |
  | Raft proposals | 11.5/s | 33 to 38/s |
  | etcd database | 212 MB | 408 MB (58% of it free space) |
  | API requests | 53/s | 100/s |
  | Log syncs a day | 1 million | 3.1 million |
  | Control plane's CPU, daily average | 38% | 75% |

  Nothing alerted on the loop itself. The fragmentation it caused did.
- **Repeated applies.** The same objects applied again at 2 to 3 a second each cost the API server three times its usual CPU, and the writer is hard to name.

### 7. Restarts, reboots and drains

- **After one worker reboots,** another holds most of the pods. Pods with no CPU request run at the lowest CPU weight and starve.
- **Drains hang.** A database primary's disruption budget allows no eviction, and the upgrade keeps evicting the node's other pods.
- **Restart storms** follow a memory incident, or one worker that resets again and again: hundreds of restarts in an hour.

### 8. Backups and restore

- An hourly backup of the whole store costs the commit path every hour, and one kept on the same machine is lost with it.
- A restore that nobody has rehearsed is not known to work.

### 9. State that misleads

Each is a way Kubernetes or a tool on it shows state, and each misled a person or an agent.

1. **A delivery tool shows Synced while the live object has not changed.** The field was immutable, so the tool's dry run failed.
2. **An upgrade looks not started,** when its drain is blocked by a disruption budget and retried.
3. **A sync operation waits for days** on an object stuck in Terminating. Its retries do not run out.
4. **A check seconds after a reboot** reads a node as up before it was.
5. **An alert that matches any etcd** fires for another one's.

### 10. Alerts

- **Many alerts active at once** hide the one that matters.
- **The stock etcd alerts are blind to the band that hurts here.** They fire at a sync p99 over 0.5 s or a commit p99 over 0.25 s. Nothing fires on a tail between 50 and 500 ms, on steal, or on churn by one writer.

## How a small cluster is operated

- **Through agents, more and more.** A person steers a supervisor that briefs worker sessions.
- **Diagnosis is rare but expensive.** An incident took about three times the commands of an application's change.
- **One shell command in seven is a polling loop:** waiting for a sync, a readiness, an upgrade or a backup to finish.
- **The recurring questions are:**
  - Is it healthy now, and what is waiting on me?
  - Why am I seeing these alerts?
  - Do workers survive without the control plane?
  - Is a highly available control plane worth three times the memory?
  - Why can't machine configuration and upgrades be GitOps?
  - How do I stop one thing from hurting everything?

## The design's answer to each

Classes:
- **Answered**: the design does something about it. The table says whether a spike measured it.
- **Answered differently**: a different approach, with its cost.
- **Same weakness**: the design has the same exposure.
- **Not addressed**: nothing in the design covers it.

| Problem | Class | The design's answer, and its cost | Measured? |
|---|---|---|---|
| Sync latency on a shared consumer disk (section 1) | **Same weakness** | A decision waits on a Raft log sync and a SQLite commit sync, plus checkpoints that grow with the database ([State store](../design.md#state-store), [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)). Inference: with a 16-18 ms sync p99 here, against 5.3 ms in the cheap case, decision p99 at homelab rates would sit near or over the 50 ms limit. The probation runs on "three machines, each with its own NVMe drive", which such a machine is not ([Choices the measurements leave open](../design.md#choices-the-measurements-leave-open)). | No. The cheap case gave p99 12 ms at 10 decisions a second and 45 ms at 300 on 20,000 objects ([ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)). |
| Neighbours on the same disk (section 2) | **Same weakness** | Nothing keeps the store's disk apart from volume I/O or names a neighbour as the cause. | No |
| Flushes that return early (section 3) | **Same weakness** | The store trusts the sync, as etcd does. A single member that loses acknowledged decisions cannot tell. A recovery generation could expose it when nodes report newer numbers, but that choice is open ([Choices the measurements leave open](../design.md#choices-the-measurements-leave-open)). | No |
| One control-plane machine stops every decision (section 5) | **Same weakness** | The first build has one member, and adding members comes later ([Build path](../design.md#build-path)). "There is a way in when the API is down" reads the store's file on the control-plane machine, so it covers a hung API, not a stopped machine ([The control plane itself](../design.md#the-control-plane-itself)). | — |
| Workloads during a control-plane outage (section 5) | **Answered** | Nodes keep discovery data, routes, policy and certificates. A node can wake a sleeping workload from a memory image it holds. Cut-off behaviors keep a cut-off instance from being doubled ([When the control plane is unreachable](../design.md#when-the-control-plane-is-unreachable)). | Lightly: a server killed with `kill -9` and restarted ([spike-tracer-bullet.md](spike-tracer-bullet.md)). Wake without the control plane is out of the first build. |
| CPU taken by the machine underneath (section 4) | **Not addressed** | Control-plane quota and the fair write queue govern tenants inside the control plane ([ADR 0022](../adr/0022-control-plane-quota-and-authorization.md)). They cannot give the control plane CPU that the machine under it takes, and no diagnosis reads steal. | No |
| Controllers crash-looping on lost leases (section 4) | **Answered differently** | Controllers are Go inside the one binary, so there are no leader-election leases over the API to lose. Cost: one process to starve. When it stalls, every controller and the store stall together. | No |
| A control plane that returns from a long pause (sections 4 and 5) | **Not addressed** | Inference: after a pause, every node's lease lapses at once, and "Replace now", the default for stateless workloads, could start replacements for all of them on return. The design states one clock assumption, that the control plane's clock runs at close to the right rate ([ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md)), and no rule for its own absence. | No |
| A runaway writer (section 6) | **Answered, not measured** | Control-plane quota per tenant. A fair write queue. Restart backoff from 5 s doubling to 5 minutes. Damped diagnoses ([ADR 0022](../adr/0022-control-plane-quota-and-authorization.md), [ADR 0028](../adr/0028-evidence-outcomes-and-watches.md), [Recommended by research, not decided](../design.md#recommended-by-research-not-decided)). The first build has metering hooks and "a simple fair write queue"; real budgets come later. Cost the design does not state: it keeps every revision of declared objects, so a churning writer grows history faster than etcd's compacted keyspace unless retention by kind, recommended but not decided, bounds it. | Damping only: before it, the prototype wrote 15 to 24 log entries a minute for one flapping workload. |
| Events and status filling the store (section 6) | **Answered, not measured** | Raw observations stay out of the log: the leader holds them and nodes re-report them ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)). Decision history lives in time-partitioned tables dropped whole ([State store](../design.md#state-store)). | No |
| Repeated applies costing CPU (section 6) | **Answered in part** | Control-plane resources are quota per tenant ([ADR 0022](../adr/0022-control-plane-quota-and-authorization.md)), and evaluation budgets are recommended. No document says that a changeset with an empty plan writes nothing, and the cost of planning the same source again is unmeasured. | No |
| Hourly full backup from the store, kept on the same machine (sections 2 and 8) | **Not addressed** | "Store backups need an external target, and the plan warns when none is set" ([ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md)). Nothing says how a backup is taken or what it costs the commit path. | No |
| Restore never rehearsed (section 8) | **Not addressed** | Restore with a recovery generation is recommended, not decided, and whether revisions carry one is open ([Open questions](../design.md#open-questions)). | No |
| A member's footprint, and the cost of high availability | **Not addressed** | Unmeasured. [store-sizing.md](store-sizing.md) asks for the smallest machine; its results are not in. | No |
| Machine configuration and upgrades split across tools; drains that hang (section 7) | **Answered, not built** | Nodes and their lifecycles are kinds in the same store and API ([ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md), [Nodes](../design.md#nodes)). Upgrades are image upgrades with expand, finalize and contract ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md)). The plan says what a drain will stop. No ADR names a diagnosis for a drain that a database's rules block. | The upgrade model only ([spike-upgrade-model.md](spike-upgrade-model.md)) |
| Placement imbalance and CPU starvation after a reboot (section 7) | **Answered differently** | One number per resource. Memory is never oversubscribed for critical and standard work. Priority classes with quota per class. Continuous re-packing ([Scheduling](../design.md#scheduling)). Cost: lower packing. CPU above the stated need is only given when spare, so best-effort work can still starve. | No |
| State that misleads (section 9) | **Answered** | An outcome per target with a terminal meaning: converged, failed or superseded. Declared diagnoses. Retirement in place of finalizers. Watches that resume or reset ([Outcomes and diagnoses](../design.md#outcomes-and-diagnoses), [ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)). | In the tracer bullet, which found one gap: a crash between commit and the opening outcome left no outcome. |
| The control plane's own health is not visible (section 10) | **Not addressed** | [Observability](../design.md#observability) covers instances. Nothing declares diagnoses for the store's sync tail, stalls, starvation of the control-plane process, write rate per actor, or backup cost. | No |
| Write ceiling | **Answered** | One proposal at a time admits 101 to 168 commits a second ([ADR 0027](../adr/0027-admission-and-idempotent-requests.md)). Inference: a small cluster would make a few decisions a second, because leases, events and status would not be log writes. A 16-18 ms sync p99 would lower the ceiling in the worst seconds to roughly 25 to 30 a second. | B2 and the cheap case |

**Count.**
- **Answered:** 7, including the two "not measured", one "in part" and one "not built". None was measured on a machine like this one.
- **Answered differently:** 2.
- **Same weakness:** 4.
- **Not addressed:** 6.

## What this means for the design

### Requirements

1. **State the minimum control-plane machine and test on it.**
   - A common one is a small VM on a shared machine with a virtual disk on consumer SSDs. Its sync distribution is in section 1.
   - Either the store's probation includes a machine like this, or the design says it does not support one.
   - Record the sync distribution beside every result.
2. **Report the control plane's own health as diagnoses, not only as metrics.**
   - the store's sync tail and stalls
   - CPU taken from the control-plane process
   - write rate by actor
   - the cost of a backup
   - a disk that acknowledges flushes too fast to be durable
3. **Bound runaway writers in the first build.**
   - Control-plane quota per actor and tenant.
   - History retention by kind, so a writer that churns cannot grow the store without bound.
   - A diagnosis that names the writer within minutes.
4. **Give the control plane a rule for its own absence.**
   - After a pause or a restart, a lease that lapsed while the control plane was away does not count against the node.
   - Nothing is replaced until nodes have had a session to report.
5. **Specify backup.**
   - Taken without stalling the commit path, and incremental where it can be.
   - Sent off the control-plane machine.
   - Restored with a recovery generation, in a demonstration rather than a runbook.
6. **Measure a member's memory and CPU** at a small cluster's size before claiming that high availability is "adding members". Memory for three members is a common reason to refuse it.

### Scenarios to demonstrate

Each comes with the numbers above.

1. **A slow disk.** Replay this disk's distribution under the store: p50 1.5 ms, p99 18 ms, p99.9 60 ms, several syncs a day over 0.5 s, and once a 20 s sync. No acknowledged decision is lost, a diagnosis names the slow sync, and no node session lapses because of it.
2. **A neighbour.** On the same disk, writes at 200 MiB/s at queue depth 32, and a format with discard.
3. **A starved control plane.** Take 2.5 of 4 CPUs for 40 minutes. Decisions slow down but keep their order, nothing restart-loops, a diagnosis says the control plane is starved, and nothing is replaced because the control plane fell behind.
4. **The control plane's machine off for 30 minutes.** Instances keep serving with their names and certificates. On return, nothing is replaced only because every lease lapsed.
5. **A runaway controller.** Retire and recreate an instance every 5 seconds for each of six objects, about 4,300 an hour, for an hour. The store's growth stays within a stated bound, other tenants' write p99 does not move, and a diagnosis names the writer.
6. **A flush acknowledged early, then power loss.** The member notices when a node reports a session, placement generation or revision newer than its own, says so, and holds actuation.
7. **A full backup while serving, then a restore.** Measure decision p99 during the backup. Then restore while nodes hold newer state.

## Not verified

- **Why the same disk gives a different median** under two VMs.
- **How the design's store would perform on such a disk.** Every statement above about that is inference. The measurement is missing.
