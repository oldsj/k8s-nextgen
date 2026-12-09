# Operating a small cluster: what one home control plane went through

Compiled on 2026-12-08. This note studies one home Kubernetes cluster over 45 days, from late October to early December 2026. It covers the cluster's single etcd member, what went wrong with its control plane, and how its operator worked with it. The aim is to test the design against a real small installation, of the kind the design says it serves. The cluster and its operator are not named. Machine names, addresses and configuration are left out.

Sourcing: the numbers come from four places:

- the cluster's own monitoring: etcd's and the node exporter's histograms, and the API server's request counters
- about 11 hours of the etcd member's log
- the operator's incident notes
- the operator's working sessions with coding agents, searched by keyword

Quantiles from etcd's histograms are interpolated inside power-of-two buckets, so a p99 of 18 ms means between 16 and 32 ms, near the bottom. Statements marked "Inference" are this note's reading, not something measured. Anything not checked is under "Not verified".

## Summary

- **The disk is the problem the design shares.**
  - The control plane's disk syncs with a median of 1.5 to 1.8 ms, the same as the shared virtual disk on which SQLite failed benchmark B1.
  - Its p99 is 16 to 18 ms, three times the consumer NVMe drive on which the store met its latency limit.
  - Several syncs a day take over half a second.
  - The design's store syncs twice per decision, so this machine is a harder case than any the spikes ran. It is also outside the probation as written.
- **The worst incidents were not about the store's speed.** They were:
  - the machine under the VM taking the control plane's CPU
  - a controller that recreated objects every few seconds for days
  - neighbours on the same disk
  - a restore nobody had rehearsed
- **The design answers the runaway writer and the noise in the store on paper.** Its answers are control-plane quota, observations kept out of the log and damped diagnoses. It does not address:
  - starvation by the machine underneath
  - a control plane that returns from a long pause
  - backup cost
  - the control plane's own health
  - the footprint of a member

## The cluster

- **Control plane.**
  - One VM, 4 vCPU and 8 GB, on a NAS appliance with a 4-core, 8-thread embedded x86 CPU from 2018.
  - The NAS also runs its vendor's file services and indexers, a second VM for the cluster's management service, and the iSCSI targets for cluster volumes.
  - The vendor's hypervisor gives every VM the same CPU weight and no quota.
- **Disk.**
  - One virtual disk image on a RAID 1 pair of consumer SATA SSDs without power-loss protection.
  - The same pair carries the databases' volumes, and wrote about 575 GB a day per SSD.
- **Software.**
  - etcd 3.7 with one member, on Kubernetes 1.37.
  - An immutable Kubernetes OS, with a separate management service for machine configuration, upgrades and hourly etcd backups.
  - GitOps for everything above the machines.
- **Workers.** Seven, from a 24-vCPU VM on a desktop down to three Raspberry Pi 4s. About 320 pods.
- **Load.**
  - Normally about 7,300 etcd keys and 170 MB of live data.
  - 12 Raft proposals a second normally, 33 to 38 under churn, and 74 at the 5-minute peak.
  - Kubernetes used 5.1 to 6.0 GB of the VM's 8 GB, 3.8 GB of it in the API server.
- **Rejected.** A three-member control plane. Each member would need about 8 GB, and on the Pis every write would wait on a USB SSD's sync.

## What hurt, with numbers

### 1. Sync latency on a shared consumer disk

etcd's write-ahead log sync on the control plane's disk, against the disks the store spike used ([spike-store.md](spike-store.md)):

| Disk | Sync p50 | p99 | Tail |
|---|---|---|---|
| The spike's shared virtual disk, where B1 failed | about 2.3 ms | | |
| A laptop VM's virtio disk | 1.76 ms | 8.2 ms | max 45 ms |
| A laptop's consumer NVMe, full flush ([the cheap case](spike-store.md#the-cheap-case-one-member-on-one-consumer-nvme-drive)) | 4.07 ms | 5.3 ms | max 33.9 ms |
| **This control plane, 16 days** | **1.5 ms** | **18.1 ms** | **p99.9 60.8 ms; 97 syncs over 0.5 s and 9 over 1 s** |
| **This control plane, last 24 hours** | **1.8 ms** | **15.9 ms** | **p99.9 32.0 ms; 7 syncs over 0.5 s** |
| The previous control-plane VM, same NAS and same SSDs, 27 days | 9.0 ms | 31.5 ms | p99.9 104.8 ms; 54 syncs over 1 s |

- **Backend commit.** etcd's own commit of its database, batched every 100 ms, had p50 3.0, p99 28.7 and p99.9 99.9 ms. Its hourly p99 was over 25 ms in 68% of hours and over 50 ms in 2%.
- **Slow applies.** In 11 hours of log, etcd reported 440 applies over its 100 ms threshold, about 40 an hour, the slowest at 604 ms.
- **The VM rebuild.** When the control-plane VM was rebuilt on the same NAS and disk pair, the median sync fell from 9.0 to 1.5 ms. Nobody found why: the etcd version, the kernel and the guest's disk were the same.

### 2. Neighbours on the same disk

| Neighbour | Effect on the control plane |
|---|---|
| Formatting a new volume with discard | One sync of 20.16 s, 218 slow-apply warnings, 3 of 18 readiness probes failed, controller manager and scheduler restarted |
| Writes at 201 MiB/s, queue depth 32 | WAL p99 197 and 123 ms in two minutes, applies up to 473 ms |
| Dumping seven databases at once | WAL p99 88 ms for a minute, from 31 ms |
| The NAS's nightly TRIM | WAL p99 35 to 57 ms, from 31 ms |
| The hourly etcd backup | The whole 401 MB database streamed out in about 30 s, every hour, with etcd warning each time that the snapshot took too long to send |

- **Stop rules.** After the first stall the operator ran every storage test under a watcher that stopped it on any slow sync, any apply over 1 s, or a WAL p99 over 46 ms.

### 3. Flushes that returned early

- **On the volumes.** A sync returned about 35 seconds before the data left the NAS's RAM. The storage driver's default left the target's FUA and sync-cache emulation off. Turning them on fixed it for the volumes.
- **On the control plane's own disk.** This is a different path, and it was never tested. Inference: its 1.5 ms median is faster than the laptop NVMe's 4 ms full flush, which fits a flush that stops at a cache. SATA flush costs vary, so this proves nothing.

### 4. CPU taken by the machine underneath

A file copy of 1.1 million files set off the NAS's indexers, and the NAS's load reached about 27. For 40 minutes the control-plane VM lost 2.1 to 2.7 of its 4 vCPU to steal, with iowait under 0.05.

- **API.** The controllers' API calls took 7 to 13 s at p99.
- **Controllers.** Six controllers, the controller manager and the scheduler among them, failed to renew their leader-election leases within 5 s, lost them and crash-looped.
- **etcd.** In that hour, WAL p99 was 114 ms, commit p99 185 ms, and there were 1,397 slow applies.
- **What fixed it.** The operator stopped eight of the NAS's services by hand.
- **What was added.** A page when steal passes 0.5 cores for 2 minutes. The vendor's CPU weights cannot be changed. The operator's stated want was a control plane that stays on this machine and is made to work by quotas and priorities.

### 5. One control-plane machine

- **A NAS reboot stops everything at once:** the API, the management service and every network volume. A power-off took about 30 minutes.
- **Workloads kept running,** as Kubernetes keeps pods, but nothing could be placed or changed.
- **The operator's first assumption** was that workers would be fine without the control plane. The second was that a database's failover needs a control plane that is up.

### 6. Writers that do not stop

- **A runner controller in a loop.**
  - Two source repositories moved, and the controller's listeners for them began to fail. The controller recreates a failed listener with no backoff, so six listeners were deleted and recreated every 5 seconds each, about 4,300 pods an hour.
  - Over two days:

    | Measure | Before | After |
    |---|---|---|
    | etcd keys | about 7,300 | about 30,000 (mostly Events, which expire after an hour) |
    | Event writes | 0.33/s | 6/s |
    | Raft proposals | 11.5/s | 33 to 38/s |
    | etcd database | 212 MB | 408 MB (58% of it free space) |
    | API requests | 53/s | 100/s |
    | Log syncs a day | 1 million | 3.1 million |
    | Control plane's CPU, daily average | 38% | 75% |

    The fragmentation raised an alert.
  - Nothing alerted on the loop itself for about 30 hours. When this note was compiled, it was still running, with its fix waiting to merge.
- **A suspected apply loop.**
  - In several multi-day windows, CRDs were re-applied at about 3.2 a second, and other objects at 2 to 3 a second each.
  - The API server used 3.0 to 3.6 of the VM's 4 cores during those windows, against 0.9 to 1.2 outside them.
  - The source was not established.

### 7. Restarts, reboots and drains

- **After one worker rebooted,** another held 83 pods against its 9. Pods with no CPU request ran at the lowest CPU weight and starved. The reboot took 12.5 minutes, then the cluster was unhealthy for about 10 more, and one controller lost leader election. Nightly reboots were suspended.
- **Upgrades through the management service hung on drains.** Database primaries' disruption budgets allow no evictions, and the service kept evicting the node's other pods.
- **Restart storms.** In 45 days, 141 hours had 15 or more container restarts cluster-wide. The worst were:
  - 1,187, in a memory incident
  - 747, while one worker reset about ten times

### 8. Backups and restore

- Hourly full etcd backups, about 140 MB each when they were set up, are kept 14 days on the same NAS.
- Restore and rebuild of the control plane were never rehearsed.

### 9. State that misled the agents

The operator's agents corrected themselves on these. Each is a way Kubernetes or a tool on it shows state.

1. **The GitOps tool showed Synced while the live object had not changed.** The field was immutable, so the tool's dry run failed. The agent had said the merge would recreate the object.
2. **An upgrade looked not started.** In fact its drain was blocked by a disruption budget, while the management service retried evictions.
3. **A sync operation waited for days** on a database object stuck in Terminating. The agent said the retries would run out; they would not.
4. **A check ran seconds after a reboot** and read a node as up before it was, which gave a false failure.
5. **An alert matched any etcd.** It fired for the management service's embedded etcd during a DNS outage, while the cluster's etcd was fine.

### 10. Alerts

- **53 alerts were active at once** when this note was compiled.
- **The stock etcd alerts are blind to the band that hurt here.** They fire at a sync p99 over 0.5 s or a commit p99 over 0.25 s. Nothing fires on a tail between 50 and 500 ms, on steal, or on churn by one writer.

## How the operator works

- **Through agents.** The operator steers through a supervisor agent that briefs worker sessions.
  - In 45 days: 129 sessions and 99 subagent transcripts.
  - 3,023 operator prompts, often one word: "status", "go", "try again".
  - 37,615 shell commands.
- **What the sessions were for:**

  | Category | Share of sessions | Share of shell commands |
  |---|---|---|
  | Applications and home services | 40% | 25% |
  | Cluster operations | 35% | 21% |
  | — nodes, capacity and upgrades | 15% | |
  | — storage and databases | 9% | |
  | — incidents and diagnosis | 8% | |
  | — alerts | 3% | |
  | CI and developer tooling | 13% | 15% |
  | Network and router | 10% | 7% |
  | The supervisor's own sessions | | 32% |

- **Diagnosis is rare but expensive.** Incident sessions are 8% of sessions and 12% of the operator's prompts. Each ran about 94 Kubernetes commands, against about 27 in an application session.
- **One shell command in seven is a polling loop:** an agent waiting for a sync, a readiness, an upgrade or a backup to finish.
- **The recurring questions were:**
  - Is it healthy now, and what is waiting on me?
  - Why am I seeing these alerts?
  - Do workers survive without the control plane?
  - Is a highly available control plane worth three times 8 GB?
  - Why can't machine configuration and upgrades be GitOps?
  - Why does a copy to the NAS take the control plane down?
  - How do I stop one thing from hurting everything?

## The design's answer to each

Classes:
- **Answered**: the design does something about it. The table says whether a spike measured it.
- **Answered differently**: a different approach, with its cost.
- **Same weakness**: the design has the same exposure.
- **Not addressed**: nothing in the design covers it.

| Problem | Class | The design's answer, and its cost | Measured? |
|---|---|---|---|
| Sync latency on a shared consumer disk (section 1) | **Same weakness** | A decision waits on a Raft log sync and a SQLite commit sync, plus checkpoints that grow with the database ([State store](../design.md#state-store), [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)). Inference: with a 16-18 ms sync p99 here, against 5.3 ms in the cheap case, decision p99 at homelab rates would sit near or over the 50 ms limit. The probation runs on "three machines, each with its own NVMe drive", which this machine is not ([Choices the measurements leave open](../design.md#choices-the-measurements-leave-open)). | No. The cheap case gave p99 12 ms at 10 decisions a second and 45 ms at 300 on 20,000 objects ([ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)). |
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
| A member's footprint, and the cost of high availability (the cluster) | **Not addressed** | Unmeasured. [store-sizing.md](store-sizing.md) asks for the smallest machine; its results are not in. | No |
| Machine configuration and upgrades split across tools; drains that hang (section 7) | **Answered, not built** | Nodes and their lifecycles are kinds in the same store and API ([ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md), [Nodes](../design.md#nodes)). Upgrades are image upgrades with expand, finalize and contract ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md)). The plan says what a drain will stop. No ADR names a diagnosis for a drain that a database's rules block. | The upgrade model only ([spike-upgrade-model.md](spike-upgrade-model.md)) |
| Placement imbalance and CPU starvation after a reboot (section 7) | **Answered differently** | One number per resource. Memory is never oversubscribed for critical and standard work. Priority classes with quota per class. Continuous re-packing ([Scheduling](../design.md#scheduling)). Cost: lower packing. CPU above the stated need is only given when spare, so best-effort work can still starve. | No |
| State that misleads (section 9) | **Answered** | An outcome per target with a terminal meaning: converged, failed or superseded. Declared diagnoses. Retirement in place of finalizers. Watches that resume or reset ([Outcomes and diagnoses](../design.md#outcomes-and-diagnoses), [ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)). | In the tracer bullet, which found one gap: a crash between commit and the opening outcome left no outcome. |
| The control plane's own health is not visible (section 10) | **Not addressed** | [Observability](../design.md#observability) covers instances. Nothing declares diagnoses for the store's sync tail, stalls, starvation of the control-plane process, write rate per actor, or backup cost. | No |
| Write ceiling | **Answered** | One proposal at a time admits 101 to 168 commits a second ([ADR 0027](../adr/0027-admission-and-idempotent-requests.md)). Inference: this cluster would make a few decisions a second, because leases, events and status would not be log writes. A 16-18 ms sync p99 would lower the ceiling in the worst seconds to roughly 25 to 30 a second. | B2 and the cheap case |

**Count.**
- **Answered:** 7, including the two "not measured", one "in part" and one "not built". None was measured on a machine like this one.
- **Answered differently:** 2.
- **Same weakness:** 4.
- **Not addressed:** 6.

## What this means for the design

### Requirements

1. **State the minimum control-plane machine and test on it.**
   - This cluster's is a 4-vCPU, 8 GB VM on a shared 4-core NAS, on a virtual disk on consumer SATA SSDs without power-loss protection. Its sync distribution is in section 1.
   - Either the store's probation includes a machine like this, or the design says it does not support one.
   - Record the sync distribution beside every result. The same disk gave a median of 9.0 ms under one VM and 1.5 ms under another.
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
6. **Measure a member's memory and CPU** at this cluster's size before claiming that high availability is "adding members". Here, three members at 8 GB each was the reason high availability was refused.

### Scenarios to demonstrate

Each comes with this cluster's numbers.

1. **A slow disk.** Replay this disk's distribution under the store: p50 1.5 ms, p99 18 ms, p99.9 60 ms, several syncs a day over 0.5 s, and once a 20 s sync. No acknowledged decision is lost, a diagnosis names the slow sync, and no node session lapses because of it.
2. **A neighbour.** On the same disk, writes at 200 MiB/s at queue depth 32, and a format with discard.
3. **A starved control plane.** Take 2.5 of 4 CPUs for 40 minutes. Decisions slow down but keep their order, nothing restart-loops, a diagnosis says the control plane is starved, and nothing is replaced because the control plane fell behind.
4. **The control plane's machine off for 30 minutes.** Instances keep serving with their names and certificates. On return, nothing is replaced only because every lease lapsed.
5. **A runaway controller.** Retire and recreate an instance every 5 seconds for each of six objects, about 4,300 an hour, for an hour. The store's growth stays within a stated bound, other tenants' write p99 does not move, and a diagnosis names the writer.
6. **A flush acknowledged early, then power loss.** The member notices when a node reports a session, placement generation or revision newer than its own, says so, and holds actuation.
7. **A full backup while serving, then a restore.** Measure decision p99 during the backup. Then restore while nodes hold newer state.

## Not verified

- **Why the median sync fell sixfold when the control-plane VM was rebuilt** on the same NAS and disks.
- **Whether the control-plane VM's flushes reach the SSDs' media.**
- **The source of the suspected apply loop.**
- **How the design's store would perform on this disk.** Every statement above about that is inference. The measurement is missing.
- **The session categories** were assigned by keyword and title, so the shares are approximate.
