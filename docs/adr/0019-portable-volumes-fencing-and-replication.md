---
status: proposed
---

# Portable volumes are fenced by epochs, and replicate with DRBD under the project's own control logic

Live moves, fork, scale to zero and replacing an instance on an unreachable node all rest on the default Portable provider. A cut-off node cannot tell whether it is isolated or the control plane is down, and the control plane cannot tell whether the node is dead or unreachable. If a cut-off copy stopped itself when a lease expired, a control-plane outage longer than the lease would stop every workload with a Portable volume, the default class. But only the control plane can start a replacement, so while it is down no second copy can appear, and a cut-off copy has no reason to stop. The protection is therefore at the volume.

**Fencing.** Each copy of a Portable volume holds an epoch. The epoch advances whenever the authority to write moves: when an instance is replaced, when it moves to another node, and when a volume is allowed to run degraded on one copy. A copy rejects any write carrying an older epoch. A cut-off copy keeps running under every cut-off behavior, and fencing makes it harmless to the volume.

**One authority per volume.** An epoch advance needs acceptance from a majority of the volume's voters, and the control plane only proposes it. With two copies and no witness, the voters are the two copies and the control plane. With a diskless witness, the voters are the two copies and the witness, and the control plane is not a voter. In either configuration only one side of a partition can hold a majority, so the side that keeps writing and the side that promotes a replacement can never both exist. This follows DRBD's own quorum rule, in which a former minority cannot regain quorum merely by reconnecting to a diskless tiebreaker.

**Only a current copy is promoted.** A copy that missed writes acknowledged while the volume ran degraded is not current, and a higher epoch cannot recreate those writes. The control plane promotes only a copy known to be current. Otherwise the volume waits for the current copy to return, or for an explicit decision to accept the data loss, recorded with its actor. An indefinite safe stop is a correct result.

**The cut-off behaviors** differ only in when the control plane starts a replacement:

| Behavior | What happens | Default for |
|---|---|---|
| Stay | No replacement while the node is unreachable. | VMs, whatever their volumes; anything with a Pinned volume; Portable with one copy |
| Replace after lease | The control plane waits out the lease, advances the epoch through the voters, then starts a replacement on a current copy. | Anything else with a Portable volume |
| Replace now | The epoch advances first, then a replacement starts at once. Once the fence is acknowledged, the overlap is limited to stale reads. | Stateless workloads |

**The default provider on bare metal** is NVMe, then an LVM thin pool (dm-thin, with small chunks such as 64 KiB), then DRBD 9 with protocol C, which replicates synchronously to one replica in the same site. A MicroVM instance gets it as virtio-blk, with ext4 or XFS inside the guest. A Sandbox instance has no block devices, so the filesystem is mounted on the host on top of the DRBD device and passed into the sandbox. Fencing is unchanged, because it acts below the filesystem. This is the stack LINSTOR runs in production ([research/volume-storage.md](../research/volume-storage.md)). The project writes the control logic that LINSTOR provides, not the data path: provisioning thin volumes, configuring DRBD resources, epochs, moves and snapshots. DRBD 9 is an out-of-tree kernel module from LINBIT, and mainline Linux carries only 8.4, so managed images ship it, and a self-managed node either installs it or offers only Pinned volumes and cloud block storage. On clouds, cloud block storage can be the Portable provider, with stop-and-copy moves, and its fence is a forced detach through the cloud's API.

The decisions within it:

- **Synchronous only, for now.** Asynchronous replication would lose recent writes on failover and saves only about 60 µs per write.
- **Two copies by default, three allowed per volume.** A third copy covers a second disk failure during a rebuild. It does nothing for partitions.
- **Copy-on-write is at the block layer**, in dm-thin. ZFS and btrfs are never used for database volumes: they gave 12 to 75% of ext4's pgbench read-write throughput.
- **Live moves prefer the replica's node**, where the disk is already present. A move to any other node adds it as a third replica, waits for it to catch up, then switches.
- **Self-replicating databases default to Pinned.** A named option, **Portable with one copy**, keeps snapshot, fork and scale to zero without replicating twice. It has no replica: its snapshots and clones live in the same thin pool, so they share the node's failure domain, and if the node is lost the volume is unavailable until the node returns or the volume is restored from a backup. The plan says so.
- **Store backups need an external target**, and the plan warns when none is set. The built-in bucket shares the cluster's failure domain.
- **No built-in Shared provider at first.** Shared volumes come from external providers: NFS, EFS, CephFS.
- **Replication is built after the first build**, in which volumes are local only.

## Considered Options

- **Self-stop when the lease expires.** Rejected: it turns a control-plane outage into an outage of every default stateful workload, and its safety depends on the node's clock agreeing with the control plane's.
- **Self-stop only when the node can reach neither the control plane nor its volume's replica.** Rejected: it still stops workloads during an outage that a fenced volume makes safe, and it adds a second timer.
- **Default Portable volumes to Stay.** Rejected: a Portable workload on a node that has died would wait for a person, which throws away what the Portable class is for.
- **The control plane and the witness both as tiebreakers.** Rejected: a partition with the primary and witness on one side and the replica and control plane on the other gives two writers.
- **A replication device of our own, in the kernel or through ublk, with the epoch native.** Rejected for now: a large project to reach what DRBD already does. Revisited if mapping epochs onto DRBD proves awkward.
- **An SPDK engine, as Mayastor and Longhorn v2 use.** Rejected: it reaches the VMM through vhost-user, which Firecracker cannot snapshot today, and it needs dedicated cores and huge pages.
- **LINSTOR as shipped.** Rejected: a second controller with its own state beside the store, where epochs, moves and snapshots have to be decisions in the store.
- **ZFS or btrfs as the copy-on-write layer.** Rejected for the database cost above.
- **Asynchronous replication as a per-volume option.** Rejected for now, for the reason above.
- **A required witness.** Rejected: it adds a third node to every small cluster. It stays optional, and the plan states the cost of going without.

## Consequences

- Safety does not depend on node clocks. The one clock assumption is that the control plane's own clock runs at close to the right rate while it waits out the lease. The wait only avoids replacing on a brief loss of contact; the epoch prevents two writers.
- Fencing covers the volume, nothing else. A late copy can still serve stale reads, and anything it does outside its volume, such as calling another service, is not fenced. The plan says so for Replace after lease.
- Every Portable provider rejects writes from a stale epoch and promotes only a current copy, or it does not implement the class.
- Because replication is synchronous, a write is committed only when the replica has checked its epoch and accepted it. A copy that cannot reach its replica blocks instead of diverging, unless the voters let it run degraded.
- A volume without a witness that loses its replica while the control plane is unreachable stops writing until the control plane returns. The plan says so.
- A cut-off node can wake a scaled-to-zero instance with a Portable volume only if it holds that volume's current epoch. Waking on another node is a new holder and needs a majority of the voters.
- A store restore can bring back older epochs than a surviving node holds. After a restore, volumes whose holders cannot be reached stay unavailable until those holders are reconciled or fenced.
- A thin pool that runs out of space stops every Portable volume on its node, so pool usage is a node condition with its own diagnosis, and snapshots and branches count against it.
- A three-member self-replicating database on two-copy Portable volumes writes six copies and waits on two round trips per commit, which is why Pinned is its default.
- The project tracks DRBD 9 releases against every kernel the managed image ships. Pinned volumes are a thick logical volume or a whole NVMe namespace, with no copy-on-write and no replication.
- Spikes from the research note gate the provider. Above all, spike 2 tests fencing under partition, including the primary-and-witness against replica-and-control-plane split, how epochs map onto DRBD, and promotion after a degraded write. A separate spike runs Postgres in gVisor on a host-mounted thin volume, with checkpoint, restore and fork.
