# Group 3b: changes docs/design.md and CONTEXT.md need

These follow the edits to ADRs 0013, 0014 and 0019. Each item gives the file, the existing sentence quoted exactly (each occurs once in `docs/design.md` as read at about 07:30 US Eastern, while another agent was editing other sections), and the replacement. Owner choices left open in those ADRs are in [group3b-open-choices.md](group3b-open-choices.md); the open-questions items below say how design.md should list them. Every number carries its conditions in the ADRs; the replacements keep the shortest form of them.

ADR 0013 now links `spike-sandbox-postgres.md`, `spike-microvm.md`, `spike-tracer-bullet.md` and `evidence-audit.md`; ADR 0014 links `spike-tracer-bullet.md`; ADR 0019 links `spike-drbd-fencing.md`, `spike-fencing-model.md`, `spike-microvm.md`, `spike-sandbox-postgres.md` and `evidence-audit.md`. No new external source was added. `docs/research/sources.md` may need regenerating with `python3 -I scripts/gen_sources.py` (AGENTS.md); this agent did not run it, because the file is outside its three.

## docs/design.md

### Workload unit (ADR 0013)

1. Existing: "**MicroVM** is the default where the node provides it. It needs hardware virtualization on the node, which bare-metal machines (including ARM boards) and most Intel cloud VMs provide."
   Replacement: "**MicroVM** is the default where the node provides it. It needs hardware virtualization on the node, which bare-metal machines (including ARM boards) and most Intel cloud VMs provide. On a cloud VM it runs nested: on one AMD host that cost about a third of Postgres's commit-bound throughput (rough) and 15 to 20% of random memory access, while in-memory reads kept their speed ([research/spike-microvm.md](research/spike-microvm.md))."
   Why: ADR 0013 Consequences. Whether the default holds on cloud VMs stays an open question (item 20).

2. Existing: "It can snapshot, restore on another node with matching CPU features, clone from a snapshot and scale to zero, with resume in seconds rather than the microVM's sub-second resume. It cannot move live: a move is stop, copy and restore, with every open connection reset, and the plan says so ([research/isolation-without-kvm.md](research/isolation-without-kvm.md))."
   Replacement: "It can snapshot, clone from a snapshot and scale to zero, with resume in a fraction of a second when the image is on the node and was written by the node's current gVisor build: on one node a sleeping Postgres answered its first connection in 83 to 128 ms from the page cache and in about 0.4 s from disk. An image from another gVisor build is refused, so upgrading gVisor on a node turns its sleeping instances into cold starts. gVisor documents restore on another node with matching CPU features; it is untested here. It cannot move live: a move is stop, copy and restore, with every open connection reset, and the plan says so. A statement that was running may still commit after its client sees the reset, so a client treats the outcome of an interrupted transaction as unknown ([research/isolation-without-kvm.md](research/isolation-without-kvm.md), [research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md))."
   Why: ADR 0013 Consequences. The Sandbox class resumed in 0.1 to 0.4 s, so the contrast with the microVM's sub-second resume no longer holds.

### Scheduling (ADR 0013)

3. Existing: "A workload states one number per resource: what it needs."
   Replacement: "A workload states one number per resource: what it needs. For a Sandbox instance the memory number is enforced by the host cgroup around its sandbox, with swap off, because gVisor enforces no limit of its own ([ADR 0013](adr/0013-isolation-classes.md))."
   Why: ADR 0013 Consequences; with swap on, a 64 MiB limit only made the process swap. Whether the number includes gVisor's own memory is open (item 23).

### Volumes (ADR 0019)

4. Existing: "The default Portable provider on bare metal is copy-on-write storage local to a node, replicated synchronously to one replica in the same site: NVMe, an LVM thin pool (dm-thin), DRBD 9 with protocol C, and virtio-blk to the VMM, with ext4 or XFS in the guest; a Sandbox instance, which has no block devices, gets the filesystem mounted on the host and passed into the sandbox."
   Replacement: "The default Portable provider on bare metal is copy-on-write storage local to a node, replicated synchronously to one replica in the same site: NVMe, an LVM thin pool (dm-thin), DRBD 9 with protocol C, and virtio-blk to the VMM, with ext4 or XFS in the guest; a Sandbox instance, which has no block devices, gets the filesystem mounted on the host and passed into the sandbox. Under Firecracker the drive uses `Writeback`, because Firecracker's default ignores the guest's flushes: 200 commits made no host `fsync`."
   Why: ADR 0019, default provider paragraph.

5. Existing: "A live move goes to the replica's node by preference, where the disk is already present; a move anywhere else adds a third replica, waits for it to catch up, then switches."
   Replacement: "A live move goes to the replica's node by preference, where the disk is already present; a move anywhere else adds a third replica, waits for it to catch up, then switches. The epoch advances between the source's pause and the destination's open. A failed move resumes the source on its own in Cloud Hypervisor, writing without its disk lock while the migration tool reports success, so the platform decides a move's outcome from the hypervisor's events and fences the losing side through the volume."
   Why: ADR 0019, decision "A live move hands the volume over inside the pause". How a single-primary DRBD volume accepts the destination's open is open (item 24).

6. Existing: "Copy-on-write is at the block layer, never ZFS or btrfs, which cost databases much of their throughput."
   Replacement: "Copy-on-write is at the block layer, never ZFS or btrfs, which cost Postgres much of its throughput in published comparisons. dm-thin has its own cost: after a snapshot, the first write to each chunk copies it, which slowed 4 KiB writes to between a tenth and two fifths of their earlier rate in the first second, depending on chunk size (in a VM, indicative)."
   Why: ADR 0019 decisions; evidence-audit item 4 and the sandbox spike's verification.

7. Existing: "Each copy holds an epoch, which advances whenever the authority to write moves (a replacement, a move, or running degraded on one copy), and a copy rejects writes that carry an older epoch."
   Replacement: "Each volume has an epoch, which the control plane grants and which advances whenever the authority to write moves (a replacement, a move, or running degraded on one copy). A copy that has lost its voters' backing cannot complete a write: it blocks while cut off and fails its blocked writes once it meets the newer holder. No write carries an epoch, so this holds only while the control plane grants one holder per epoch and nobody overrides the block; forcing a copy writable is a data-loss decision, recorded with its actor."
   Why: ADR 0019, Fencing, in the DRBD verifier's wording. With DRBD no write carries an epoch and no copy checks one.

8. Existing: "Because replication is synchronous, a write is committed only when the replica has checked the epoch, and a copy that cannot reach its replica blocks instead of diverging. What synchronous replication costs is checked in [research/volume-storage.md](research/volume-storage.md)."
   Replacement: "Because replication is synchronous, a write is committed only when the replica has accepted it, and a copy that cannot reach its replica blocks instead of diverging. Synchronous replication adds about 40 to 125 µs to a 4 KiB write in published NVMe tests, and more where a drive lacks power-loss protection ([research/evidence-audit.md](research/evidence-audit.md), item 3)."
   Why: ADR 0019 Consequences and the corrected cost of synchronous replication.

9. Existing: "An epoch advance needs a majority of the volume's voters, and the control plane only proposes it. Without a witness the voters are the two copies and the control plane. With an optional diskless witness, which holds the epoch and no data, they are the two copies and the witness."
   Replacement: "An epoch advance needs a majority of the volume's voters. Without a witness the voters are the two copies and the control plane, and no advance happens without the control plane's answer. With an optional diskless witness, which holds no data, they are the two copies and the witness: the control plane proposes every change of holder, but DRBD lets the holder and the witness run the volume degraded without it, and the control plane learns of that from DRBD's events. Whether to keep that rule is open ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md))."
   Why: ADR 0019, One authority per volume. On DRBD with a witness, the holder and the witness outdated the replica and went on without the control plane in every run.

10. Existing: "Without a witness, a volume that loses its replica while the control plane is unreachable stops writing until the control plane returns, and the plan says so."
    Replacement: "Without a witness, a volume that loses its replica while the control plane is unreachable stops writing until the control plane or the replica returns, and the plan says so."
    Why: ADR 0019 Consequences (verified on DRBD).

11. New sentences, at the end of the paragraph that begins "An epoch advance needs a majority of the volume's voters": "The control plane has one advance pending per volume at a time, reads both copies after a store restore before it proposes or votes, and counts a returning copy current only once its resync has completed at the current epoch. A decision to accept data loss takes effect only once the degraded holder has accepted the new epoch, or its node is known to be powered off and its copy will be discarded when it returns. A TLA+ model check of these rules, rerun independently, held within small bounds ([research/spike-fencing-model.md](research/spike-fencing-model.md))."
    Why: ADR 0019, rules from the model check that its independent verification confirmed (G6, G5, G1/G8, G3).

11a. New paragraph, after that one: "A memory snapshot is valid only with the volume state it was taken with. Neither hypervisor nor gVisor records or checks that state, and restoring over a changed disk answered queries, passed integrity checks and lost acknowledged commits with no error, so the platform stores the volume's epoch or snapshot with every memory snapshot and refuses any other state, older or newer. A fork copies the identity a database keeps in its data, so a forked Postgres gets a new timeline or identity, with the origin's replication slots dropped, before it archives WAL or replicates ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md))."
    Why: ADR 0019 decisions; observed on Cloud Hypervisor, Firecracker and gVisor.

### Autoscaling (ADR 0013)

12. Existing: "| Size (vertical) | Resize CPU and memory in place by hot-plug where the microVM allows it, otherwise move live to a node with room |"
    Replacement: "| Size (vertical) | Resize in place by hot-plug where the hypervisor allows it (memory on both, vCPUs only on Cloud Hypervisor, and removing memory is best effort), otherwise move live to a node with room |"
    Why: ADR 0013 Consequences (hot-plug, verified).

### When the control plane is unreachable (ADR 0019)

13. Existing: "A node can wake a scaled-to-zero workload whose snapshot it holds, and, for a Portable volume, whose current epoch it holds."
    Replacement: "A node can wake a scaled-to-zero workload whose snapshot it holds, taken with its volumes' current state, and, for a Portable volume, whose current epoch it holds."
    Why: ADR 0019 Consequences.

14. Existing: "The cut-off copy may still be running, but its writes to the volume are rejected."
    Replacement: "The cut-off copy may still be running, but its writes to the volume cannot complete."
    Why: no write carries an epoch, so nothing "rejects" a write; the cut-off copy blocks (item 7).

### Nodes (ADR 0014)

15. Existing: "A node learns only the peers its placements need, and can obtain addresses and credentials only for instances placed on it."
    Replacement: "A node learns only the peers its placements need, and can obtain addresses and credentials only for instances placed on it. Volume fencing is no defence against root on a node that holds a copy, which can force that copy writable."
    Why: ADR 0014, who can reach what; ADR 0019, no write carries an epoch.

### Build path (ADR 0013, 0019)

16. Existing: "It runs on the Sandbox class: Postgres in gVisor on a host-mounted thin volume checkpoints, restores and forks consistently, provided each memory image is restored with the volume snapshot taken with it ([research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md))."
    Replacement: "It runs on the Sandbox class: Postgres in gVisor on a host-mounted thin volume checkpoints, restores and forks consistently, provided each memory image is restored with the volume snapshot taken with it, at about half of runc's read-only throughput and about 60% of its read-write throughput on the test node. A branch gets a new Postgres timeline before it archives WAL ([research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md))."
    Why: the sandbox verifier's corrected costs (read-write is not near parity on a quick disk) and the fork-identity hazard. The design-and-glossary agent already wrote the first half of this sentence; this adds the costs.

### Risks (ADR 0013)

17. Existing: "DRBD 9 is a kernel module outside mainline Linux, and the Sandbox class depends on gVisor alone. Both have to be tracked against every kernel and release the project ships."
    Replacement: "DRBD 9 is a kernel module outside mainline Linux, and the Sandbox class depends on gVisor alone. Both have to be tracked against every kernel and release the project ships, and a gVisor upgrade on a node turns its sleeping instances into cold starts, because an image restores only under the build that wrote it."
    Why: ADR 0013 Consequences (refused both ways between two releases).

### Open questions (ADRs 0013, 0014, 0019)

If the design-and-glossary agent has already regrouped this section, apply each item to the matching bullet. Owner choices with options and costs are in [group3b-open-choices.md](group3b-open-choices.md).

18. Existing: "**Hypervisor.** Which hypervisor runs the microVMs? Firecracker documents snapshots but no live migration, and requires identical hardware and software on restore. Cloud Hypervisor documents live migration. The move feature depends on this choice."
    Replacement: "**Hypervisor.** Which hypervisor runs the microVMs? Under nested virtualization, Cloud Hypervisor migrated a 2 GiB Postgres guest with a 21 to 25 ms pause, hot-added vCPUs and memory, and restored in 0.19 to 0.35 s; Firecracker restored in 0.11 s, has no live migration, cannot change vCPUs after boot, and needs `Writeback` drives. The move feature depends on this choice ([ADR 0013](adr/0013-isolation-classes.md))."

19. Existing: "**Vertical resize.** Which workloads tolerate CPU and memory hot-plug, and when is a move the only option?"
    Replacement: "**Vertical resize.** Memory grows live on both hypervisors and vCPUs only on Cloud Hypervisor; removing memory is best effort, and a database whose memory setting needs a restart, such as Postgres's `shared_buffers`, gains only page cache. Which workloads tolerate hot-plug, and when is a move or a restart the only option?"

20. Existing: "**MicroVM default on cloud VMs.** Nested virtualization can slow memory-heavy workloads such as Postgres badly. Whether MicroVM is the default on cloud VMs or only on bare metal."
    Replacement: "**MicroVM default on cloud VMs.** On one AMD host, nesting cost Postgres about a third of its commit-bound throughput (rough) and 15 to 20% of random memory access, and none of its in-memory read speed; gVisor on the same node lost 39 to 54% of read-only throughput. Whether MicroVM is the default on cloud VMs or only on bare metal ([ADR 0013](adr/0013-isolation-classes.md))."

21. Existing: "**Live move cutover.** A sub-second cutover for a large guest needs pre-copy while it runs. What is measured: dirty-page rate, bytes left at cutover, and connections held by the node's proxy or NAT."
    Replacement: "**Live move cutover.** With pre-copy, in runs not rerun independently, the pause was the memory dirtied during the last pass, sent at link speed, plus about 10 ms: up to 86 ms for a 2 GiB guest dirtying 1 GiB/s over a fast virtual link inside one host. A writer faster than the link never converges, and forcing the cutover paused a guest for 4.5 s, so such a move is cancelled. In one untimed run Cloud Hypervisor's own estimate of the pause was a third of the real one. What remains: real links between hosts, guests larger than 3 GiB, and the volume handover on DRBD ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md))."

22. New bullet, after "**Scale to zero and wake triggers.**": "**Scale to zero on the Sandbox class.** Whether it is on by default. A Sandbox wake took 83 to 128 ms from the page cache on one node, but a sleeping instance's open connections reset, and a gVisor upgrade turns its next wake into a cold start ([ADR 0013](adr/0013-isolation-classes.md))."

23. New bullet, after "**Vertical resize.**": "**Sandbox memory overhead.** About 16 MiB of a Sandbox instance's memory goes to gVisor itself. Whether the declared number includes it or the node adds it on top ([ADR 0013](adr/0013-isolation-classes.md))."

24. New bullet, after "**Live move cutover.**": "**Portable volume fencing.** How a live move hands a single-primary DRBD volume to Cloud Hypervisor's destination, and whether, with a witness, the holder may run degraded without the control plane, and may keep writing with no peer at all ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md))."

25. New bullet, after "**Self-managed agent upgrades.**": "**Sleeping instances across a gVisor upgrade.** Whether they cold-start, the node keeps the old gVisor build, or the node re-checkpoints them under the new one ([ADR 0013](adr/0013-isolation-classes.md))."

26. New bullet, after "**Internal protocol.**": "**Two agents with one node name.** Whether a second registration is refused, takes over with the old agent stopping its instances, or is impossible because a node is its admitted key ([ADR 0014](adr/0014-node-modes-trust-tiers-and-lifecycles.md))."

## CONTEXT.md

27. Existing: "A number held by each copy of a Portable volume, advanced whenever the authority to write moves: a replacement, a move, or running degraded on one copy. An advance needs a majority of the volume's voters. A copy rejects writes carrying an older epoch."
    Replacement: "A number the control plane grants for a Portable volume, advanced whenever the authority to write moves: a replacement, a move, or running degraded on one copy. An advance needs a majority of the volume's voters. A copy that has lost its voters' backing cannot complete a write."
    Why: ADR 0019, Fencing. No write carries an epoch, and on DRBD the copies hold generation identifiers, not the number.

28. Existing: "A node that holds a Portable volume's epoch but none of its data. With a witness, the volume's voters are its two copies and the witness, and the control plane only proposes epoch advances."
    Replacement: "A node that votes on a Portable volume's epoch but holds none of its data. With a witness, the volume's voters are its two copies and the witness; the control plane proposes every change of holder, and on DRBD the holder and the witness can run the volume degraded without it."
    Why: ADR 0019, One authority per volume. The fencing model's G9 (the witness also stores the configuration it last accepted) is needed only with a voter check, which ADR 0019 does not adopt (DRBD's shape, in which only the holder goes degraded, needed none in the model), so it is not applied here.

## Left alone, for the supervisor to weigh

- design.md, Autoscaling: "It is off by default on the Sandbox class, where waking takes seconds, and for VMs, which should not suspend by surprise." The stated reason no longer matches the measurement (83 to 128 ms from the page cache), but the default is the owner's to keep or change (ADR 0013, Open; item 22). If the owner keeps it off, the reason needs rewording, for example to the connection resets and the cold start after a gVisor upgrade.
- design.md, the Sandbox bullet's "It has weaker isolation and a narrower system-call surface." Unchanged; nothing measured bears on it.
- design.md, "Writes to a Portable volume that has lost its replica also stop, unless a witness gives the third vote." Still true; unchanged.
- ADR 0023's Open item on the wake hold still says its numbers are "not yet rerun independently". The sandbox verifier has since rerun them and they held (83 to 128 ms; one SYN per connection in a packet capture). That ADR is outside this group's three.
