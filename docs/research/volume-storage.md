# The default Portable volume provider

Compiled on 2026-12-07. This file checks one sentence in [the design sketch](../design.md): "The default portable provider is copy-on-write storage local to a node, replicated to a second node." Live moves, fork, scale to zero and the Replace-after-lease behavior all rest on it, and a design review found it under-specified. Three decisions are already approved in principle: the replica holds an epoch and rejects writes from a replaced instance, so fencing happens at the volume instead of through self-stop timers; Portable replicates synchronously by default; and workloads that replicate themselves are steered to Pinned. All three are recorded in [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md). This file tests those decisions against existing systems and fills in the mechanism. Terms follow [CONTEXT.md](../../CONTEXT.md). Volume classes are from [ADR 0006](../adr/0006-volume-classes.md), and isolation classes and VMM limits are from [ADR 0013](../adr/0013-isolation-classes.md) and [isolation-without-kvm.md](isolation-without-kvm.md).

Sourcing: a plain link was opened on that date and the claim was checked against its text. A link marked "(search)" was not opened; the claim rests on what the search result showed for that page. Statements marked "Inference" are this file's reading, not something a source says. Anything else is under "Not verified".

## Summary

- **The proposed stack exists.** LINSTOR/Piraeus runs thin LVM with DRBD replication between nodes, almost word for word the design's sentence. Mayastor and Ceph fence at the storage with a token the control plane controls, which matches the approved direction. No equivalent was found for Longhorn.
- **Synchronous replication roughly triples QD1 write latency on fast NVMe** (about 31 µs to 91 µs in one DRBD measurement) and stays far below EBS gp3's "single-digit millisecond".
- **Two data copies need a third vote** (DRBD's diskless tiebreaker, Ceph's monitors, Mayastor's etcd). The control plane can be that vote, at the cost of stopping writes when it is unreachable and the replica is lost.
- **Epoch fencing protects data, not stale reads or side effects** of a cut-off copy. That gap has to be stated, not closed with clocks.
- **The replica's node is the cheapest move target**, and copy-on-write filesystems (ZFS, btrfs) give databases 12–75% of ext4's read-write pgbench throughput, so the copy-on-write belongs at the block layer (dm-thin).
- **Database operators prefer local storage and their own replication**, and store backups cannot live only in the built-in bucket.

## 1. Existing systems

- **LINSTOR / Piraeus with DRBD.** DRBD replicates a block device between nodes with three protocols. With protocol A, a write is complete "as soon as the local disk write has finished". Protocol B is "memory synchronous". With protocol C, a write is complete "only after both the local and the remote disk write(s) have been confirmed" ([DRBD 9 user guide](https://linbit.com/drbd-user-guide/drbd-guide-9_0-en/), §2.3). LINSTOR places DRBD resources on LVM or thin LVM and adds a diskless tiebreaker automatically, and "in the latest versions of LINSTOR, the auto-tiebreaker function is enabled by default" ([LINBIT forum](https://forums.linbit.com/t/how-exactly-are-tiebreakers-set/791) (search)). Inference: this is the design's sentence already built and in production, so it is the reference point for everything below.
- **Longhorn v1.** A per-volume engine on the pod's node "synchronously replicates the volume across multiple replicas stored on multiple nodes", and errored replicas are rebuilt from the healthy ones. Snapshots are differencing layers, and Longhorn is "crash-consistent" ([Longhorn concepts](https://longhorn.io/docs/1.10.0/concepts/)). When every replica has failed, it salvages from the highest revision counter, or, with the counter disabled (now the default), from the largest head file modified within five seconds of the newest. The docs concede that the counter "does not guarantee data consistency" ([Longhorn revision counter](https://documentation.suse.com/cloudnative/storage/1.9/en/high-availability/revision_counter.html) (search)). A bug up to v1.5.1 left "two active engines" after a live migration. The KB article does not say whether replicas reject the stale engine ([Longhorn KB](https://longhorn.io/kb/troubleshooting-two-active-engines/)).
- **Longhorn v2 (SPDK).** Claimed up to 10 times v1 "in certain scenarios" ([SUSE](https://www.suse.com/c/kubecon-eu-2026-longhorn-lightning-storage) (search)). It needs one dedicated core and 2 GiB of huge pages per node ([SUSE docs](https://documentation.suse.com/en-us/cloudnative/virtualization/v1.8/en/storage/longhorn-v2-data-engine.html) (search)).
- **OpenEBS Mayastor (SPDK, NVMe-oF).** A per-volume "nexus" writes to replicas over NVMe/TCP, and failover recreates it elsewhere "with exactly the same NQN and same set of replica devices". Fencing: "the new nexus always reinstalls its own reservation keys on all replicas when opening them", and a reservation conflict drops the replica from the old nexus's I/O path. Switchover steps are logged in etcd ([Mayastor HA design](https://github.com/openebs/mayastor/blob/develop/doc/design/ha-failover.md), read through the GitHub API). Inference: this is the approved replica-held epoch, carried as a reservation key, with etcd as the authority.
- **Ceph RBD.** Exclusive-lock "ensures that only a single client can write to an RBD image at any given time". A dead client's lock "is never gracefully released", so the new client breaks it and blocklists the old one through the monitors: "Blocklisting is thus a form of storage-level resource fencing." Without `--exclusive`, cooperating clients can still pass the lock back and forth ([Ceph exclusive locks](https://docs.ceph.com/en/reef/rbd/rbd-exclusive-locks/)).
- **Portworx and Simplyblock.** Portworx writes "synchronously ... to all of the replicas" at factor 1–3 and calls repl=2 "often sufficient" for Postgres ([Portworx](https://docs.portworx.com/portworx-enterprise/deploy-your-applications/application-install-with-kubernetes/postgresql/storage-configuration) (search)). Simplyblock uses erasure coding over NVMe/TCP instead of replication ([simplyblock](https://simplyblock.io/use-cases/nvme-database-kubernetes/) (search)); only vendor material was found.
- **Fly.io volumes are not replicated.** A volume is "a slice of an NVMe drive on the same physical server" and "Fly.io does not automatically replicate data among the volumes". Fly takes daily snapshots and tells users to "always provision at least two volumes per app" ([Fly volumes](https://docs.fly.io/volumes/overview)). Fly chose this because a SAN in every region was too expensive. It moves a Machine with a volume by "kill, clone, boot" on dm-clone: the destination boots at once and reads unhydrated blocks from the source over iSCSI (NBD hung kernel threads during network faults) while the rest copies in the background. Fly's stated medium-term direction is log-structured virtual disks on object storage ([Making Machines Move](https://fly.io/blog/machine-migrations/)).
- **Loophole Labs Drafter and Silo.** Drafter live-migrates Firecracker VMs with a "customizable hybrid pre- and post-copy strategy" over 64 KiB blocks, treating memory and disk alike as devices with copy-on-write overlays. It reports migrations "typically below 100ms within the same data center" and depends on "a custom optimized Firecracker fork". Silo, its storage layer, moves the least volatile blocks first, prioritizes blocks the destination reads, and syncs dirty blocks at the end. Both repositories were archived in 2025 ([Drafter](https://github.com/loopholelabs/drafter), [Silo](https://github.com/loopholelabs/silo)).
- **E2B.** Snapshots live in object storage as diffs against a template. Writes go to a per-sandbox copy-on-write cache "exposed to Firecracker as an NBD block device", memory loads lazily through userfaultfd, and resume prefers the node that has the data cached ([E2B architecture](https://raw.githubusercontent.com/e2b-dev/infra/main/docs/ARCHITECTURE.md)).
- **VMM constraints.** Cloud Hypervisor's live migration does not copy disks: "disk images, must be available at the same paths on both machines". Its default downtime target is 300 ms ([Cloud Hypervisor live migration](https://raw.githubusercontent.com/cloud-hypervisor/cloud-hypervisor/main/docs/live_migration.md)). Firecracker's vhost-user block support is in developer preview, "snapshotting is not supported for microVMs that have vhost-user devices", and the shared guest memory it needs slows page faults by "up to 24%" ([Firecracker vhost-user block](https://github.com/firecracker-microvm/firecracker/blob/main/docs/api_requests/block-vhost-user.md)). Design consequence: the volume reaches the VMM as an ordinary host block device, so the storage stack lives on the host, below the VMM. A userspace vhost-user backend (the SPDK route) would break snapshots on Firecracker today. The VMM's migration handles memory, and the storage layer has to make the disk present on the destination.

## 2. What synchronous replication costs

| Setup | 4 KiB write latency at QD1 | Source |
|---|---|---|
| Local NVMe RAID-10 (PM983) | ~31 µs (32,200 IOPS) | [drbd-user, Nov 2020](https://lists.linbit.com/pipermail/drbd-user/2020-November/025747.html) |
| DRBD protocol A, 2×25 GbE direct link | ~33 µs (30,200 IOPS) | same |
| DRBD protocol C, same link | ~91 µs (11,000 IOPS) | same |
| Local NVMe (OCI DenseIO, Longhorn baseline) | 24 µs write, 79 µs read | [Longhorn benchmark wiki](https://github.com/longhorn/longhorn/wiki/Performance-Benchmark) |
| Ceph RBD Reef, 3× replication, 100 GbE, fresh cluster | 0.42 ms avg, 0.75 ms p99.9 (sync seq write) | [Ceph blog, 2023](https://ceph.io/en/news/blog/2023/reef-freeze-rbd-performance/) |
| EBS io2 / io2a | "under 500 microseconds for 16KiB" | [EBS docs](https://docs.aws.amazon.com/ebs/latest/userguide/general-purpose.html) |
| EBS gp3 | "single-digit millisecond", 3,000 baseline IOPS | same |

- The latencies in the table are 1/IOPS at QD1 and were derived here, not reported by the poster. A LINBIT engineer in the same thread put protocol C's floor at about 58 µs (send, remote write, acknowledge) and said DRBD reached 63% of the theoretical maximum ([drbd-user](https://lists.linbit.com/pipermail/drbd-user/2020-November/025751.html) (search)).
- **Distance dominates.** With protocol C between AWS availability zones (1.3 ms ping), 4 KiB random writes at QD32 fell from 3,015 IOPS to 1,226 IOPS with 20 ms of added latency ([LINBIT, Jan 2024](https://linbit.com/blog/the-impact-of-network-latency-on-write-performance-when-using-drbd/)). Inference: synchronous Portable volumes belong within one site. A replica in another zone turns every fsync into a cross-zone round trip.
- **Database throughput.** No pgbench comparison of local NVMe, replicated node-local storage and EBS on the same hardware was found. Percona's i4i study found EBS "consistent" but not fastest, Rook degrading under concurrency, and differences narrowing "significantly" when data fit in memory, with no TPS figures on the page ([Percona, April 2025](https://www.percona.com/blog/choosing-the-right-storage-for-postgresql-on-kubernetes-a-benchmark-analysis/)). One blog measured Longhorn 1.7.1 at 811 read IOPS against 7,757 for a local PV ([DEV](https://dev.to/yepchaos/persistent-storage-in-kubernetes-from-longhorn-to-openebs-5f7e) (search)). Inference: the data path can cost more than the replication round trip.
- **Inference on what this means for commits.** A Postgres commit is about one WAL fsync, so commit latency on a synchronously replicated volume is roughly local fsync plus one round trip, about 60 µs on a good 25 GbE link. That still beats gp3 by an order of magnitude. An asynchronous Portable volume would cost almost nothing per write but turn failover into "lose the last few writes", which Replace-after-lease promises not to do.

## 3. Fencing, epochs and the third vote

How each system checked prevents two writers:

| System | Token | Who issues it | Third vote |
|---|---|---|---|
| DRBD 9 | Quorum, plus generation identifiers and data generation tags ("the node that received more writes becomes the synchronization source") | The DRBD peers themselves | A diskless tiebreaker node. "A node that has lost quorum cannot regain quorum by connecting to a diskless node" |
| Mayastor | NVMe reservation key on each replica | The control plane, through etcd | etcd |
| Ceph RBD | Exclusive lock plus an OSD blocklist | The new client, through the monitors | Monitor quorum |
| Longhorn v1 | Revision counter, used for salvage only | The engine | None found |

- **DRBD with two nodes.** "DRBD quorum requires at least three nodes but a third node which acts as an arbitrator can be diskless" (§2.23). On losing quorum the primary returns `io-error` or does `suspend-io`, because "protecting against data divergence always takes priority over ensuring service availability" (§5.23). Without quorum, two nodes fence by STONITH, and if fencing cannot be confirmed "I/O stays suspended until the nodes reconnect" (§8.5) ([DRBD 9 user guide](https://linbit.com/drbd-user-guide/drbd-guide-9_0-en/)).
- **Piraeus HA controller.** "When DRBD reports a resource as promotable, there can't be any currently running Pods on other nodes using the volume". It deletes those pods, taints the node and force-detaches. Fast failover needs at least two replicas plus a tiebreaker, and the recommended setting is `on-no-quorum: suspend-io` ([piraeus-ha-controller](https://github.com/piraeusdatastore/piraeus-ha-controller)). Inference: Piraeus moves the safety decision out of Kubernetes timeouts and into the storage's quorum, as the approved decision does.

**What the epoch scheme needs.** Inference throughout, built from the systems above.

1. **The control plane's store issues epochs.** Granting a volume to an instance is a decision object (one writer, [ADR 0004](../adr/0004-one-writer-per-object.md)) that carries `(volume, epoch, holder instance, holder node)`. Epochs only increase.
2. **Each replica persists the highest epoch it has accepted** and rejects any write tagged with a lower one. The primary's local copy enforces the same rule against its own instance. This is Mayastor's reservation key and Ceph's blocklist, carried in the replication protocol.
3. **A new holder is installed by bumping the epoch at the surviving replica before the new instance starts.** Once the replica has accepted epoch N+1, the old primary's writes fail. Under synchronous replication it cannot acknowledge anything to its application, so nothing it acknowledged can be lost or diverge.
4. **Degrading to one copy is an epoch change.** If the replica disappears, the primary may continue alone only after the control plane records "epoch N+1, one copy, holder P". This mirrors DRBD's `quorum-minimum-redundancy` choice. Without that record the primary suspends I/O.
5. **On rejoin, the copy with the lower epoch is discarded and resynced** from the holder, as with DRBD generation identifiers. Dirty-region bitmaps keep the resync short.

**The split-brain cases with two copies.** P is the primary's node, R the replica's node and C the control plane.

| Partition | What happens |
|---|---|
| P cut off from C and R | P's synchronous writes block. C bumps the epoch at R and starts the instance on R, where the data is already local. On rejoin, P's unacknowledged tail is discarded. Safe, with no clock involved. |
| R cut off, P still reaches C | P's writes stall until C records degradation to one copy (step 4), then resume. One copy is at risk until a new replica is built. |
| P reaches R, both lose C | Nothing changes. Writes continue. |
| P loses R and C, and C cannot reach R either | P suspends I/O. No safe choice exists without a vote. This is DRBD's two-node problem. |
| C down entirely, R fails | P suspends writes until C returns. This conflicts with "keeps working" in design.md's outage section. |

- **Is two copies enough?** Two copies plus a third vote is what DRBD, Piraeus, Portworx ("repl 2") and Fly's "two volumes per app" amount to. Inference: a third data copy covers a second disk failure during a rebuild. It does nothing for partitions, which need only a vote. Using the control plane as the vote makes the last two rows a cost. A diskless witness on a third node, holding the epoch but no data and deferring to the store, removes that cost. Mayastor and Ceph use the control-plane vote, and DRBD offers both.
- **What fencing does not cover.** A fenced copy can still serve reads from its local data and make outbound calls. Under synchronous replication it can do this only while it cannot reach R, because its first write stalls, and once R has the new epoch, that write is rejected. Inference: a copy should stop on its first rejected write and suspend I/O on a stalled one. Read-only stale service during a partition remains possible, and the plan should state it for Portable workloads. ADR 0019 keeps waiting out the lease before replacing. Once the fence is acknowledged at R, that wait protects only against stale reads, so it could be shortened.
- **Waking from zero while cut off.** design.md lets a cut-off node wake a scaled-to-zero workload whose snapshot it holds. Inference: that is safe without the control plane only on the node that last held the current epoch. Waking on the replica's node is a new holder and needs an epoch bump, so it needs the control plane or a witness.

## 4. Copy-on-write layer and move protocol

| Layer | Snapshot and clone | Database cost | Notes |
|---|---|---|---|
| dm-thin / LVM thin | Instant, "arbitrary depth of recursive snapshots" with a single structure "to avoid this degradation with depth" | Block-level only. The guest keeps ext4 or XFS. Chunk size is fixed at pool creation: 64 KiB for heavy snapshot use, 512 KiB for thin provisioning alone | Metadata lives on a separate device and can be mirrored ([kernel docs](https://docs.kernel.org/admin-guide/device-mapper/thin-provisioning.html)). LINSTOR uses it |
| ZFS zvol | Native, with send/receive | ZFS dataset pgbench read-write on NVMe: 61k vs ext4's 85k TPS at scale 100, and 3.8k–6.1k vs 30.5k at scale 10,000, but "exceptionally clean and consistent behavior" ([Vondra, EDB, Oct 2022](https://enterprisedb.com/blog/postgres-vs-file-systems-performance-comparison)) | Out-of-tree module. The figures are for datasets, not zvols |
| btrfs | Native | 33k vs 85k TPS at scale 100. Throughput sometimes falls "close to 0 TPS", and "not particularly well suited for databases" (same source) | |
| qcow2 | In-file, needs a QEMU-family VMM | Not measured here | Not available in Firecracker (Not verified) |
| SPDK lvol | Native in Mayastor and Longhorn v2 | Fast, but needs dedicated cores and huge pages | Needs vhost-user or NVMe-oF to reach the VM, which rules out Firecracker snapshots today |

Inference: dm-thin under DRBD protocol C (the LINSTOR stack) is the lowest-risk default, because the copy-on-write happens at the block layer and the guest database runs on ext4 or XFS as it would on bare metal. The one measured copy-on-write penalty that matters is first-write-after-snapshot amplification: overwriting a 4 KiB page in a 64 KiB chunk shared with a snapshot copies the whole chunk. Spike 3 measures it.

**Move protocols seen.** Pre-copy is QEMU's mirror job: bulk copy, mirror new writes, emit `BLOCK_JOB_READY`, then pivot with `block-job-complete` ([QEMU live block operations](https://www.qemu.org/docs/master/interop/live-block-operations.html)). Post-copy with hydration is Fly's dm-clone. Drafter combines the two and adds S3-assisted bulk transfer.

**Inference: the replica changes the move.** With a synchronous replica already on R:

- **Move to R** (the cheap case). Pause the VM, flush, bump the epoch to R, migrate memory, and resume on R with the disk local. Cloud Hypervisor's "disks available at the same path" requirement is then met for free. A new replica is built in the background.
- **Move to a third node T.** Add T as a third synchronous replica. Its catch-up is pre-copy, with the dirty bitmap as the mirror. Once T is in sync, do the "move to R" step with T in R's place, then drop the old primary or the old replica. Post-copy (dm-clone-style hydration) is the fallback for large, cold volumes, at the cost of reads over the network until hydration finishes, and it needs the source to stay up.
- **The scheduler should prefer R as a move target**, and placement should choose the replica's node with the instance's future moves in mind.
- **Fork** is a dm-thin snapshot on the holder plus a clone. A fork that serves as a debug sandbox can start with one copy and gain a replica lazily.
- **Scale to zero** keeps both copies in place. The memory snapshot goes to the holder's disk and the replica's disk, so either node can wake the instance, subject to the epoch rule above.

## 5. Snapshot consistency

- **One volume.** A block snapshot taken while the database runs is crash-consistent, and Postgres treats it as a crash: it "will replay the WAL", provided WAL is on the same snapshot. A `CHECKPOINT` beforehand shortens recovery ([Postgres file-system backup](https://www.postgresql.org/docs/current/backup-file.html)).
- **Several volumes.** "If your data files and WAL log are on different disks ... the snapshots must be simultaneous." Otherwise, shut down or use a base backup (same source). Kubernetes made VolumeGroupSnapshot generally available in v1.36 (May 2026) for "crash-consistent snapshots for a set of volumes" without application quiescence ([Kubernetes blog](https://kubernetes.io/blog/2026/05/08/kubernetes-v1-36-volume-group-snapshot-ga/) (search)).
- **Inference.** Pausing a microVM stops all its I/O, so snapshotting every volume of one instance during the pause gives multi-volume crash consistency for that instance for free. Snapshots across several instances (an application and its database) need either a group operation that pauses them together or an application-level backup. The plan should say which applies.

## 6. Self-replicating databases on replicated volumes

- **CloudNativePG.** Because it handles resiliency through instances, "defining additional replicas at the storage level can lead to write amplification". It suggests dropping storage replicas to one, praises local storage for "shared-nothing architectures", and, where Longhorn or Ceph is used, says one physical disk should not hold blocks from two instances of the same cluster ([CloudNativePG storage](https://github.com/cloudnative-pg/cloudnative-pg/blob/main/docs/src/storage.md)).
- **CockroachDB.** "Local disks typically provide better performance than remotely attached disks". It suggests raising the replication factor from 3 to 5 on local disks, rather than replicating the disk underneath ([CockroachDB on Kubernetes](https://docs.cockroachlabs.com/docs/stable/kubernetes-performance.md)). Older documentation says to avoid shared storage such as NFS and Ceph ([production checklist v19.1](https://www.cockroachlabs.com/docs/v19.1/recommended-production-settings) (search)).
- **Vitess and Crunchy.** Vitess treats semi-sync replicas as the durability layer, enough to relax `sync_binlog` ([Vitess](https://vitess.io/docs/reference/features/mysql-replication/) (search)). Red Hat material on Crunchy calls the two layers combinable "for maximum resiliency" ([Red Hat](https://www.redhat.com/en/blog/crunchy-data-postgresql-red-hat-openshift-container-storage) (search)). Neither gives a storage recommendation.
- **Inference.** A three-instance Postgres with synchronous replication, on Portable volumes, writes six copies, and each commit waits on two network round trips. The approved steering to Pinned is supported by the operators that state a view. One cost remains: a Pinned database member cannot be moved live or forked, so draining a node becomes a database failover. That is what these operators expect.

## 7. Where the control plane's backups go

design.md line 259 puts "store backups" in the default bucket "on the nodes' own disks". Inference: that bucket shares the cluster's failure domain, and its index and credentials probably live in the store it backs up, so a whole-site loss takes both. Tailscale and Fly keep their SQLite control planes' backups in external object storage ([sqlite-control-plane.md](sqlite-control-plane.md)), and design.md line 511 already wants backup outputs "kept apart". Recommendation: store backups go to a target outside the failure domain (an external S3-compatible service, another cluster's bucket, or an operator's machine pulling them). Copies in the built-in bucket are a convenience, and the plan warns when no external target is set. The built-in bucket's metadata must be rebuildable from its objects, so that restoring the store does not depend on the bucket.

## Proposed mechanism for the default Portable provider

- **Layers on each node:** NVMe, then an LVM thin pool (64 KiB chunks, metadata on a mirrored separate device), then a thin volume per Portable volume, then the replication device, then a host block device given to the VMM as virtio-blk. The guest formats it with ext4 or XFS.
- **Replication:** synchronous (DRBD protocol C semantics) to one replica in the same site. Two copies by default, with incremental resync from dirty bitmaps.
- **Fencing:** the five-step epoch scheme in section 3. Epochs are issued by the store in the volume-grant decision and enforced by every copy. A copy without a grant or without its peer suspends I/O, and a copy whose write is rejected stops.
- **Third vote:** the control plane, plus an optional diskless witness on a third node that defers to the store.
- **Moves, fork and sleep:** as in section 4. Moves go to the replica's node by preference, or elsewhere through a third replica. Fork is a thin snapshot plus a clone. Scale to zero keeps both copies.
- **Pinned default:** a thick LV or a whole NVMe namespace passed to the VMM, with no copy-on-write and no replication. This class is for self-replicating databases and very large volumes.
- **Shared default:** none built in at first. External NFS, CephFS or a cloud file service through the provider interface. Inference: a built-in shared filesystem is a project of its own, and nothing found here argues for building one early.

## Decisions for the user

1. **Replication engine.** (a) DRBD 9 in the managed kernel, with the epoch layered on DRBD's own generation identifiers and quorum. (b) A replication device of our own, in-kernel or ublk, with the epoch native. (c) An SPDK-based engine (Mayastor-like). **Recommendation: (a) for the first build, behind the provider interface.** It is proven with dm-thin, and its §5.23 and §8.5 semantics already match the approved fencing. (c) conflicts with Firecracker snapshots and needs dedicated cores. Revisit (b) if mapping store-issued epochs onto DRBD proves awkward (spike 2).
2. **Third vote.** (a) The control plane only. (b) The control plane plus an optional diskless witness. (c) A required witness. **Recommendation: (b).** The plan states that with (a) alone, a volume that loses its replica during a control-plane outage stops writing.
3. **Replication mode.** (a) Synchronous only. (b) Synchronous by default, with asynchronous as a per-volume setting that the plan labels "failover may lose recent writes". **Recommendation: (a) for now.** Asynchronous replication breaks Replace-after-lease's "never two copies, no loss" promise and saves only about 60 µs per write.
4. **Replica count.** (a) Two copies fixed. (b) Two by default, three allowed. **Recommendation: (b).** Three copies cover a second disk failure during a rebuild. They do not help with partitions.
5. **Replacement timing (ADR 0019).** (a) Wait out the lease, then fence, then replace, as the ADR drafts it. (b) Fence, then replace at once. **Recommendation: (a) by default, with (b) as a per-workload setting** for workloads that tolerate a short window of stale reads, since fencing already makes the volume safe.
6. **Copy-on-write layer.** (a) dm-thin. (b) ZFS zvols. (c) Per-VMM image formats. **Recommendation: (a).**
7. **Self-replicating workloads.** (a) Steer them to Pinned by default (approved). (b) Also allow Portable with one copy (CloudNativePG's suggestion), which keeps fork and snapshot but gives up moves on node loss. **Recommendation: (a), and offer (b) as a named option.**
8. **Store backups.** (a) The built-in bucket. (b) An external target required, with a plan warning when none is set. **Recommendation: (b).**
9. **Shared default.** (a) Build one. (b) External providers only. **Recommendation: (b).**

## Spikes

1. **Write cost.** fio 4 KiB QD1 sync writes and pgbench (scale 1,000 and 10,000, `synchronous_commit=on`) on raw NVMe, dm-thin alone, and dm-thin with DRBD protocol C, over 25 GbE in one rack, from inside a microVM. Pass: median QD1 latency at most raw plus 100 µs, and pgbench read-write TPS at least 60% of raw at scale 1,000.
2. **Fencing under partition.** A Jepsen-style harness that cuts P from C, R from C, P from R, and all three, during a write workload, with epoch bumps driven by a stub store. Pass: across 1,000 runs, zero acknowledged writes lost, zero writes accepted at a stale epoch, and the replacement's first write within 3 s of the fence decision.
3. **Snapshot cost.** pgbench throughput in the 60 s after a dm-thin snapshot, at 64 KiB and 512 KiB chunks. Pass: the dip stays under 30% and recovers within 60 s. Also measure 1,000 snapshots on one volume. Pass: no measurable throughput loss from snapshot depth.
4. **Live move to the replica's node.** A Cloud Hypervisor microVM with an 8 GiB RAM Postgres under pgbench. Pass: the pause seen by clients is at most 300 ms (CH's default target), with no connection resets.
5. **Move to a third node.** A 100 GiB volume holding 20 GiB of data. Pass: the sync rate is at least 70% of link speed after trimming discarded blocks, the foreground p99 latency increase stays under 2× during sync, and the cutover meets spike 4's limit.
6. **Wake while cut off and rebuild.** Waking on the epoch holder succeeds without the control plane, and waking on the replica's node is refused without a witness. Rebuilding a 500 GiB replica runs at no less than 50% of link speed with foreground p99 under 2× baseline.

## Not verified

- Protocol C overhead on current kernels and 100 GbE. The only QD1 figure is one user's 2020 test. LINBIT's E4 test was not opened.
- Longhorn v2 and Mayastor latency figures. No primary numbers were found, and the Medium and itnext benchmarks returned 403.
- Whether Longhorn replicas reject writes from a stale engine.
- Whether Firecracker accepts a host block device (rather than a file) as a drive with full snapshot support, and whether Cloud Hypervisor's migration works with a DRBD device at the same path.
- DRBD generation-identifier details (§7.4 and §16.2 were not reached in the guide).
- The Portworx, Simplyblock, Vitess and Crunchy claims marked "(search)".
- The cost of zvol (as opposed to dataset) ZFS for databases, and qcow2 support in each VMM.
- Fly's LSVD status, which was seen only in forum results.
