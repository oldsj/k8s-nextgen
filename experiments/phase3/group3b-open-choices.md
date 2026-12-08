# Group 3b: choices left for the owner

Each choice below is an `## Open` bullet at the end of the named ADR, with what the evidence forces and what each option costs. The evidence links are to the notes in `docs/research/`. After them come answers that research notes recommend but nobody has decided, notes for ADRs outside this group, and evidence that could not be reconciled.

Every spike behind these choices has an independent check: the DRBD fencing runs, the fencing model, the Sandbox (gVisor) Postgres runs and the microVM runs. Every number carries its conditions in the ADRs: the microVM runs used nested virtualization on one AMD host; the DRBD runs used three arm64 VMs on one laptop with tightened timeouts; the gVisor runs used one VM; most figures come from a handful of runs.

## Open choices

### ADR 0013: which hypervisor runs the MicroVM class

- **Choice.** Forced: only Cloud Hypervisor migrates live or changes vCPUs; Firecracker restores faster, and its default drive mode ignores guest flushes, so its drives need `Writeback` ([spike-microvm.md](../../docs/research/spike-microvm.md)).
- **Cloud Hypervisor.** Cost: restores of 0.19 to 0.35 s against Firecracker's 0.11 s; a failed migration resumes the source and reports success, which the platform must catch from events; its disk handover needs a dual-primary window or a patch on DRBD volumes (ADR 0019 choice 1).
- **Firecracker.** Cost: no live moves of microVMs, so drains, spot reclaims and bin-packing pause every instance they move for a snapshot, copy and restore; no vCPU resize; until a release ships `drive_overrides`, a fork must present its clone at the original disk path ([evidence-audit.md](../../docs/research/evidence-audit.md), item 5).
- **Both, chosen per workload.** Cost: two hypervisors to build, test and track, and snapshots that cannot cross between them.

### ADR 0013: whether MicroVM is the default on cloud VMs

- **Choice.** As written, MicroVM is the default wherever the node provides it; design.md lists this as an open question. Forced: nested, it cost about a third of commit-bound throughput (rough) and 15 to 20% of random memory access on one AMD host; gVisor on the same node lost 39 to 54% of read-only and 35 to 40% of read-write throughput.
- **Default wherever available, as written.** Cost: the nested costs above, measured on one host; Intel and other outer hypervisors are untested.
- **Default only on bare metal, Sandbox on cloud VMs unless policy requires MicroVM.** Cost: no live moves on cloud VMs by default, and gVisor's costs there.

### ADR 0013: whether scale to zero is on by default for the Sandbox class

- **Choice.** design.md has it off, "where waking takes seconds". Forced: on one node a Sandbox wake took 83 to 128 ms from the page cache and about 0.4 s from disk ([spike-sandbox-postgres.md](../../docs/research/spike-sandbox-postgres.md)).
- **On by default.** Cost: an instance's open connections reset each time it sleeps, and after a runsc upgrade its next wake is a cold start.
- **Off by default.** Cost: idle Sandbox instances keep their memory, for a reason the measurement no longer supports.

### ADR 0013: whether a declared memory size includes the sandbox's own memory

- **Choice.** Forced: about 16 MiB of a 64 MiB limit went to gVisor itself; the smallest size allowed, 16 MiB, was accepted, and its instance was killed for memory in one of two runs.
- **Included, as built.** Cost: a small instance gets less than it declared, and the plan has to warn near the floor.
- **Added on top by the node.** Cost: the scheduler's sum includes a per-instance overhead that depends on the class and the runsc build, measured once, on one VM.

### ADR 0013: sleeping instances when runsc is upgraded on a node

- **Choice.** Forced: a memory image restores only under the runsc build that wrote it (refused both ways between two releases).
- **They cold-start.** Cost: they lose their memory, and the first wake after each upgrade takes as long as a start.
- **The node keeps the previous runsc build until no image needs it.** Cost: two builds per node to track and patch, and a security fix reaches a sleeping instance only when it next starts cold.
- **The node wakes and re-checkpoints each sleeping instance under the new build first.** Cost: every upgrade wakes every sleeping instance on the node.

### ADR 0019: how a live move hands a single-primary DRBD volume to Cloud Hypervisor's destination

- **Choice.** Forced: the destination opens the disk about 0.1 s before the source closes it, and after a failed move the source resumes and writes on ([spike-microvm.md](../../docs/research/spike-microvm.md), [spike-drbd-fencing.md](../../docs/research/spike-drbd-fencing.md)).
- **A short dual-primary window, guarded by the control plane's `fence-peer` vote as well as quorum.** Cost: `allow-two-primaries` on for every move, with safety resting entirely on the control plane granting one side. Safe in 20 of 20 runs with a cut inside the window, but every run ended with both copies still primary, so the window's clean end was never exercised; DRBD's guide advises quorum or fencing, not both; the fencing model has no counterpart.
- **A Cloud Hypervisor change that closes the source's disks where it now only releases their locks.** Cost: a patch to carry or upstream, not built or tested.
- **No live moves for volumes on DRBD; a move is snapshot, hand over and restore.** Cost: the pause grows from about 20 ms to the time it takes to copy the guest's memory; whether open connections survive was not tested.

### ADR 0019: whether, with a witness, the holder may run degraded without the control plane

- **Choice.** Forced: DRBD lets the holder and the witness mark an unreachable replica outdated and go on, with no proposal from the control plane, and the control plane cannot veto it; every such partition stayed safe ([spike-drbd-fencing.md](../../docs/research/spike-drbd-fencing.md)). The fencing model, rerun independently, agrees once it lets the holder do so ([spike-fencing-model.md](../../docs/research/spike-fencing-model.md), V6 and V7).
- **Accept DRBD's rule: only the active holder takes the volume degraded on itself, and the witness only votes.** Cost: the control plane learns of a degraded period after it has begun. The model held with this rule and no further check at three epochs, two writes and one crash across every partition; four epochs did not finish, and it was never checked together with accepting data loss.
- **Add the control plane's `fence-peer` vote to volumes with a witness too.** Cost: with the control plane as the only proposer, the witness makes no partition writable that is not writable without it (model), and the split with the holder and control plane on one side and the replica and witness on the other stops writing. Quorum and fencing together on one resource were tested only for live-move windows.
- **No witnesses.** Cost: what the plan already states for a volume without one.

### ADR 0019: whether a holder may keep writing with no peer at all

- **Choice.** Forced: with a witness, a holder that had already marked its replica outdated kept writing after it lost the witness too. `quorum-minimum-redundancy 2` froze it in that case, and does not stop the degraded run with the witness.
- **DRBD's default.** Cost: the volume's only copy keeps changing while no other voter can reach it.
- **`quorum-minimum-redundancy 2`.** Cost: a degraded volume stops writing whenever its witness restarts or is cut off, until the witness or the replica returns.

### ADR 0014: what happens when a second agent claims a node's name

- **Choice.** Forced: a second agent that registered with a node's name took over the node's identity; until the first agent heard of it, up to 20 s later, both ran the same instance generation, and the replaced agent then exited without stopping its instances ([spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md)). ADR 0028 lists the case among the scenarios the protocol must survive.
- **Refuse a second registration while the node's current session is live.** Cost: a reinstalled machine with the same name waits until the old session expires or someone removes it.
- **The newcomer takes over, and the replaced agent stops its instances as soon as it learns.** Cost: two copies run until then, and fencing covers only their Portable volumes.
- **A node is its admitted key, not its name.** Cost: a reinstalled machine has to be admitted again.

## Recommended by research, not decided

- **Cloud Hypervisor for the MicroVM class, and MicroVM kept the default on cloud VMs.** Recommended by research, not decided ([spike-microvm.md](../../docs/research/spike-microvm.md), Recommendation). The author's case: only Cloud Hypervisor migrates live and hot-adds vCPUs, and the nested cost is small enough. The verifier confirmed the migration and hot-plug results; the nested costs rest on one host.
- **With a witness, follow DRBD: the holder and the witness may run degraded without the control plane.** Recommended by research, not decided ([spike-fencing-model.md](../../docs/research/spike-fencing-model.md), V7). The fencing model's verifier found that every difference between the model and the DRBD runs comes from the model letting only the control plane advance, and that letting only the active holder propose holds without the voter check the model's author proposed.
- **Keep the previous runsc build on a node for restores, and have a node upgrade's plan count the sleeping instances whose memory it will drop.** Recommended by research, not decided ([agent-platforms.md](../../docs/research/agent-platforms.md), item 4). This is the middle option of the runsc-upgrade choice.
- **Live move cutover and vertical resize.** The microVM note proposes answers for both design.md open questions ([spike-microvm.md](../../docs/research/spike-microvm.md), "design.md, Live move cutover" and "design.md, Vertical resize"): pre-copy is enough and a non-converging move is cancelled; memory grows live on both hypervisors, vCPUs only on Cloud Hypervisor, and shrinking needs a move or a restart. Recommended by research, not decided; the dirty-rate runs behind the first were not rerun independently.
- **The demonstration runs on the Sandbox class.** Already in design.md's build path. The sandbox spike supports it with corrected costs: about half of runc's read-only and about 60 to 65% of its read-write throughput on a quick disk ([spike-sandbox-postgres.md](../../docs/research/spike-sandbox-postgres.md), Independent verification).

## Rules from the fencing model, now decisions in ADR 0019

The fencing model's independent verification landed at 07:30 (SUPERVISOR-LOG, update 48). These rules were confirmed or found sufficient there, and ADR 0019 now states them as decisions: a copy keeps the newest epoch it learns of and stops acting as holder once it learns of a newer one (G7); one pending advance per volume (G6); accepting data loss takes effect only once the degraded holder has accepted, or its node is known to be powered off and its copy discarded (G3); after a store restore the control plane reads both copies before it proposes or votes (G5); a restarted copy writes only under a configuration it has been granted (G2); a returning copy is current only once its resync completed at the current epoch (G1/G8). Not adopted: the voter check (G4) and the witness storing a configuration (G9), which the model needs only if the witness or a copy other than the active holder may propose; they appear in ADR 0019's witness choice. Not adopted either: making a replica's return an epoch advance, which no counterexample forces.

## Notes for other ADRs

- **ADR 0023**, Open item on the wake hold: it still says its figures are "not yet rerun independently". The sandbox verifier has rerun them and they held: proxy 127.7 ms and NFQUEUE hold 125.9 ms from the page cache, about 0.38 s from disk, one SYN per connection in a packet capture ([spike-sandbox-postgres.md](../../docs/research/spike-sandbox-postgres.md), Independent verification).
- **ADR 0023** does not say that gVisor's netstack takes the interface's address when the sandbox is created, so the address has to be on the interface before create or restore. ADR 0013 now states it.
- **ADR 0009**: its restore sentence ("reconciling with nodes that hold later state than the restored store") is consistent with ADR 0019, which now requires reading both copies of a Portable volume, not only the holder the restored store names.
- **ADR 0028** already holds the durable ordering of node sessions and lists "two agents that claim one node" as a scenario; ADR 0014's Open item is the choice it leaves.
- **ADR 0022** already has tenant queries in worker processes; ADR 0014's threat table now says so and leaves controllers and derivations open, as ADR 0022 does.
- **ADR 0006** needs no change.

## Evidence that could not be reconciled

- **No DRBD write carries an epoch.** The model's rule G7 has a copy adopt a newer epoch "from a vote, a grant or a replicated write". ADR 0019 states it as "from a vote, a grant or its peer", relying on DRBD's generation identifiers, compared when copies connect. Neither track checked that the two give the same guarantee.
- **Accepting data loss with a witness.** The DRBD-shaped witness rule was never checked together with G3, and a store restore (G5) was never checked with a witness. The model author's voter check conflicts with G3 unless a recorded data-loss decision is exempt; ADR 0019 avoids the conflict by not adopting the voter check.
- **One pending advance with a witness.** Removing the rule with a witness went 22 minutes uncaught in the model; the verifier could not say whether another rule covers it or the bug lies beyond the bounds. ADR 0019 keeps the rule.
- **The dual-primary window** (ADR 0019 choice 1, first option) combines quorum and fencing on one resource, which DRBD's guide advises against, and the model has no counterpart.
- **The microVM verifier's timed reruns were not taken under the benchmark lock**; the migration pause came out a few milliseconds longer. The dirty-rate migration runs and the wake times were not rerun at all.
- **gVisor against Kata ratios** are confounded by the node kernel's CPU mitigations: a system call cost 13 times more on the node than in a guest, so read-only results above runc's in a microVM reflect the node, not the guest.
- **MicroVM as the default on cloud VMs**: ADR 0013 still states it as the default everywhere, while design.md lists it as an open question; ADR 0013's Open item now carries the choice, so the two agree once the design agent links it.
