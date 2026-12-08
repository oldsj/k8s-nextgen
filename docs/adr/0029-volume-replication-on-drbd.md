---
status: accepted
---

# Portable volumes replicate with DRBD under the project's own control logic

Live moves, fork, scale to zero and Replace after lease all rest on the default Portable provider, and the design described it in one sentence. Replication is a core feature, built after the first build, in which volumes are local only. On bare metal the default Portable provider is NVMe, then an LVM thin pool (dm-thin, with small chunks such as 64 KiB), then DRBD 9 with protocol C, which replicates synchronously to one replica in the same site, then virtio-blk to the VMM, with ext4 or XFS inside the guest. This is the stack LINSTOR runs in production ([research/volume-storage.md](../research/volume-storage.md)). The project writes the control logic that LINSTOR provides, not the data path: provisioning thin volumes, configuring DRBD resources, epochs, moves and snapshots. DRBD 9 is an out-of-tree kernel module from LINBIT, and mainline Linux carries only 8.4, so managed images ship it, and a self-managed node either installs it or offers only Pinned volumes and cloud block storage. On clouds, cloud block storage can be the Portable provider instead, with stop-and-copy moves.

The decisions within it:

- **Synchronous only, for now.** Asynchronous replication would lose recent writes on failover and saves only about 60 µs per write.
- **Two copies by default, three allowed per volume.** A third copy covers a second disk failure during a rebuild. It does nothing for partitions.
- **The third vote is the control plane, plus an optional diskless witness.** A witness holds the epoch and no data, and defers to the store.
- **Replacement waits out the lease, then fences, then replaces**, as [ADR 0019](0019-leases-are-enforced-by-fencing.md) has it. A workload can choose Replace now instead, which for a Portable volume fences first and replaces at once. Once the fence is acknowledged, the lease wait guards only against stale reads.
- **Copy-on-write is at the block layer**, in dm-thin. ZFS and btrfs are never used for database volumes: they gave 12 to 75% of ext4's pgbench read-write throughput.
- **Live moves prefer the replica's node**, where the disk is already present. A move to any other node adds it as a third replica, waits for it to catch up, then switches.
- **Self-replicating databases default to Pinned**, with a named option, Portable with one copy, that keeps fork and scale to zero without replicating twice.
- **Store backups need an external target**, and the plan warns when none is set. The built-in bucket shares the cluster's failure domain.
- **No built-in Shared provider at first.** Shared volumes come from external providers: NFS, EFS, CephFS.

## Considered Options

- **A replication device of our own, in the kernel or through ublk, with the epoch native.** Rejected for now: a large project to reach what DRBD already does. Revisited if mapping store-issued epochs onto DRBD proves awkward.
- **An SPDK engine, as Mayastor and Longhorn v2 use.** Rejected: it reaches the VMM through vhost-user, which Firecracker cannot snapshot today, and it needs dedicated cores and huge pages.
- **LINSTOR as shipped.** Rejected: a second controller with its own state beside the store, where epochs, moves and snapshots have to be decisions in the store.
- **ZFS or btrfs as the copy-on-write layer.** Rejected for the database cost above.
- **Asynchronous replication as a per-volume option.** Rejected for now, for the reason above.
- **A required witness.** Rejected: it adds a third node to every small cluster. It stays optional, and the plan states the cost of going without.

## Consequences

- A volume without a witness that loses its replica while the control plane is unreachable must stop writing until the control plane returns. The plan says so.
- A cut-off node can wake a scaled-to-zero instance with a Portable volume only if it holds that volume's current epoch. Waking on the replica's node is a new holder and needs the control plane or a witness.
- The project tracks DRBD 9 releases against every kernel the managed image ships.
- Pinned volumes are a thick logical volume or a whole NVMe namespace, with no copy-on-write and no replication.
- Spikes from the research note gate the provider, above all spike 2, fencing under partition, which also tests how store-issued epochs map onto DRBD.
- A three-member self-replicating database on two-copy Portable volumes writes six copies and waits on two round trips per commit, which is why Pinned is its default.
