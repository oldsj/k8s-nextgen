# What the rewrite should retain and change

- **Status:** Draft, 12 December 2026, written when release 11 had closed and release 12 was open; brought up to date on 13 December, when every slice of release 12 was built and it was still open; the standing install took release 12 later that day, which closed it. It gathers what the first build under `experiments/first-build` taught, for a rewrite to start from without reading every build log.
- **Sources:** the plans and their build logs, the ADRs, the independent checks under `verify/attack/`, the scripts, and the commit messages. Every claim names where it is shown. Plan paths are under `experiments/first-build/plans/`, scripts under `experiments/first-build/scripts/`. Inference is marked as inference.
- **What it does not do:** it measures nothing new. It does not choose the rewrite's language or runtime, and it does not begin the rewrite's design.
- **Where it divides from [build-plan.md](build-plan.md):** "Direction" there says where the Go build goes, what it leaves to a rewrite, and when a rewrite starts. This document says what a rewrite should take from the Go build and what it should do differently. A slice's limits and figures stay in its build log; this document points at them.

## 1. Interfaces that survived

Each held through releases that changed the seed, real machines and independent checks. Each is worth keeping in the shape described.

**The store and its finalize step.** One apply loop is the only writer to SQLite, under a one-member Raft log whose entries carry row-level results. Every check runs before proposing, so a committed entry always applies, and no SQLite type crosses the store's interface (`stage1b.md`, "`internal/store`: the narrow interface"). A newer release brings an older store forward in one finalize entry when every change is compatible, and refuses it with a plan otherwise. Evidence: `stage1.sh` with a kill at each crash point; `carry-forward.sh` F.0 to F.8; the standing install took releases 10 and 11 with its store kept (build-plan.md); an independent check of the carry-forward from release 11 held on every attack (commit 0045403); six power cuts with every acknowledged write kept (design.md, Build path). Keep exactly: "refuse, do not repair" (`stage1a.md`, "Decided here"); a finalize entry that is all or nothing, an older release that refuses a raised store and writes nothing, and `debug release-plan` on a copy printing the server's own plan (`carry-forward.md`, Invariants); conformance run through the store interface alone (`foundation.md`).

**The seed and its pins.** Kinds are objects, and the release lists the fields its own code reads, so a change to one is refused naming its reader (P0501, `stage3.sh` step 3). The seed and each node protocol version have a pinned hash, checked by `debug seed --check` and `debug protocol --check`; the commits that change either say whether a pin moved. Keep the pins, with two cautions. The canonical encoding inherits Go's JSON escaping, which a rewrite in another language must match byte for byte or replace with a new format number and new pins (`store-pieces.md`, decision 19). And a new field takes one identity on a fresh store and another on a carried one; reads go by name, so nothing rests on it today (`release-12.md`, "What would change the documents").

**The node protocol and its versions.** Defined once, as shared types that the control plane, the agent and the fake node are all built from, with a schema hash (`stage2.md`, "The schema, defined once"). This answered the prototype's field sent as `ipv4` and read as `ipv4_accepting` (build-plan.md, "How the build works"). The hello carries a range of numbered versions, and a session below the newest is sent byte for byte what the release before sends it. Evidence: versions 10 to 16 kept; `release-12-shapes.sh` step 5 compares the frames of a node held to 15 with release 11's; release 10's agent kept its session through the raise to 11 (`release-11.md`, "Build log: the rehearsal of release 11, early"). Keep: one schema, byte-for-byte older sessions, and a node saying what it enforces by what it publishes, such as a key, rather than by a level kept in step (`release-12.md`). The pin covers neither the proof's context string nor the refusal codes (`node-link.md`).

**Diagnoses as declared codes.** Every failure is a code with typed facts, a message and a help (ADR 0017). `stage2.sh` step 1 and `stage4.sh` step 1 give each of eight failures its diagnosis. Nearly every script checks codes, so the catalogue is what lets those scripts run against another implementation (inference from the scripts' checks). Keep the codes and their facts; the words are where defects kept appearing (section 4).

**Declared reads for controllers.** A controller is invoked only when a declared read changes, a report changes what it read, or a due time comes. A read outside its declaration fails the invocation, and a decision records its trigger, its read index and its declaration's revision (ADR 0030; `controllers.md`, slices 2 to 4; `controllers.sh` steps 2 to 5). Seven of ten controllers run this way. A decision that carries the objects it read, refused at admission when one changed (D0101), closed a race between a hold and a backup order (commit 4932ecf), and the same line closed one in Replace now (`release-12.md`, "The check, and its fix"). Keep both, and make the read set the condition by default (section 4, item 4).

**Plan and apply.** A changeset's plan returns differences and refusals as data; apply carries a request ID ordered per actor; an approval binds to the canonical diff (`stage1.sh` steps 3 to 7). `apply` at a terminal waits and exits 0, 5 or 6 by outcome (`first-apply.sh`). A refusal writes nothing, checked by the store's index not moving. Keep all of it.

**Holds.** A workload can be held while its data is restored, with `held` and `done` instance states and a lift only a person's changeset makes (`recoverable.md`, B1; `hold.sh`). The standing install was restored from a dump under the hold (build-plan.md), `lose-the-machine.sh` D.11 fails when the writer is not held, and no backup is ordered while every workload that mounts the volume is held (`release-11.md`, slice B). Keep.

**Backups and restore.** Backups run on the node into stock restic repositories, so the data outlives the prototype (`lose-the-machine.md`, "Decisions"). One store writes each repository, its own included, until `backup continue` names another; a volume made from a backup is marked until restored, and nothing starts empty. Evidence: three runs of `lose-the-machine.sh` on two machines, one by an independent check whose two findings were fixed (commit ba6b56f). Keep all three rules.

**References by digest.** The node unpacks exactly the manifest its pull returned, every blob hashed first; a cache that cannot vouch is a miss (`unpack-digest.sh`). Declared files are stored once and sent by digest, and a content whose bytes do not match starts nothing, R0114 (`files.sh`, real steps on one node). Keep.

**The path between nodes.** An address comes from the instance's identity, not its node. One fact, "this instance is placed on that node", gives the peers, the allowed addresses and both nodes' rules, and each of the three checks holds alone; the node link stays off the tunnel. Evidence: `second-path.sh wired` on two machines, and an independent isolation pass with no defect (build-plan.md, release 12). Keep what `second-node.md` and `release-12.md` list under "What the rewrite should take from it".

**The install path.** One command from a bundle checks the machine before it changes anything, a second run proposes nothing, and `remove --purge` leaves nothing (`first/one-command.sh`). A join is one file, and its output says what it opens and for how long (`second-join.sh`). A fresh agent given only [getting-started.md](getting-started.md) reached its last step with no guess (`first/measure.sh`). Keep "check everything, then change".

## 2. Abstractions that bent or failed

**A fresh store per release.** Planned: a release that needs a new seed starts on a fresh store (`home-trial.md`, decision 15). That cost a wiped store its knowledge of the machine's volumes. The build then adopted volumes by label, secrets from the kept file, and the certificate and DNS records (`recoverable.md`), and from release 9 carried stores forward. Controller declarations were not carried until P0522 had stranded stores (commit 66f0a83). The rewrite should carry a store forward from its first release, declarations included.

**Bulk data in session frames.** Files went inline in a node's assignment set, one frame of at most 4 MiB, about five workloads at the file cap (`home-cluster.md`, 1.2; `release-11.md`, Context). Release 11 moved them to content by digest. Backups never used frames (`lose-the-machine.md`, "Decisions"). The rewrite should send nothing large through the session.

**Field identities.** Fields have an identity apart from their name (build-plan.md, stage 1 choices), but sub-field identities differ per kind, so copies are re-keyed by name (`stage4.md`), and a fresh store and a carried one number a new field differently (`release-12.md`). Reads went by name throughout. Whether identities earn their cost is open; a seed that states every identity would make the two stores agree (`release-12.md`).

**The store's identity across fresh stores.** A fresh store gives every tenant a new identity, so DNS ownership is carried by the root key, and two live stores under one root key take each other's records (`recoverable.md`, decisions 7 and 5). One cluster identity derived from the root key was "noted for the rewrite".

**Readiness across nodes through the control plane.** A backend's readiness on another node reaches the gateway through the control plane, which is a lag of up to one report and one keepalive (`release-12.md`, "What the rewrite should take from it"). Worse, a backend is ready only while its node's last report is under 15 s old, so cutting the node's control connection takes a running page down: in `second-disagree.sh` X.1 the route through the first node's gateway first failed 13.1 s into the cut and answered 6 of 21 fetches, while the backend ran and the path was up, and declared calls, which are not gated by ready, answered every time (`release-12.md`, "Build log: X", Found 2). The rewrite should decide what a route does while its backend's node is only silent, and its mesh may check health directly.

**The path's health is not in the report.** The node report says nothing of the path, so with only the path's UDP port cut every call across failed while the node stayed in session, its path read ready and no diagnosis opened (`release-12.md`, "Build log: X", Found 1). The fix is a line in each agent's log, 35 to 185 s after the cut begins, for a peer in use only ("Build log: the cut tunnel's log line"); a diagnosis needs a report field, which a protocol change would bring. The rewrite should carry each peer's last handshake in the report from the start (inference).

**One execution an instance in a report.** The agent keeps each instance's current execution, and the control plane counts an execution at another generation than the placement's as late (E0103). So a report cannot say that an old generation still answers while the next is being pulled, which an upgrade that pulls first and keeps the old instance answering needs (`one-application.md`, slice U, U.4). The rewrite's protocol should allow more than one execution of an instance at once.

**Placement without capacity.** A workload with no volume goes to the node with the least declared memory placed on it, which "weighs no capacity, so a node can be filled past its memory" (`second-node.md`, P fix). Nodes in decisions are still name strings, so a removed node does not retire its instances (`typed-references.md`, Limits; ADR 0008).

**Capability levels.** A node's capability number gated what it was sent (`c4-sign-in.md`); release 12 replaced it with a published key (`release-12.md`, Found wrong).

**Readers and the fair queue.** The planned split of readers failed; reads are marked by context and a nested read fails, but only on the same goroutine (`stage3.md`, slice R). Before that a controller's second read stopped every read in the server (commit aaa3460). The fair write queue was replaced twice, after two writers starved newcomers (`stage1b.md`, fixes after verification).

**Evidence in memory.** ADR 0003's observed class is not built: reports live in memory and are lost at a restart (`stage2.md`, "Not handled").

**Guarantees left to reading the code.** "Evaluated, not applied" in explain rests on reading the code, not on the types (`controllers.md`, slice 3). What-if's start set is a copy of the scan, and "the two can drift apart" (`what-if.md`, W1). A refused store is recognised by its error text (`recoverable.md`, C1a). The hash chain does not detect a rewritten log (`foundation.md`, R4). R0108, a child killed for memory alone, does not hold in the sandbox, which kills the whole instance (`stage4.md`).

## 3. Guarantees still only on paper

Each is claimed by the design or an ADR and shown by no demonstration or check. "Show:" gives what the documents say would show it.

- **A second control-plane member and failover** (ADR 0009). Show: a linearizability and gap-free history checker, membership changes under load, failover beyond a killed process (build-plan.md, "What comes after", 3).
- **The store on real drives** (ADR 0009). Show: B1, B2, B4 and B7 on three machines with their own NVMe, B1 p99 at most 50 ms (build-plan.md, "The store's probation"). A member that lost log entries needs a model-checked rule (ADR 0009, Open).
- **Fencing of Portable volumes, and Replace now** (ADR 0019). Show: three copies, power loss and a live move on DRBD end to end (build-plan.md, "What comes after", 4). Replace now with no volume has no fence: "a real bound needs an epoch or a lease on the node" (`release-12.md`).
- **The mesh's post-quantum preshared key, rotation, relays, NAT traversal** (ADRs 0018, 0024). Release 12's path has none, below the baseline (build-plan.md, Direction). Show: conformance tests that connect to every endpoint (ADR 0018).
- **The MicroVM class, Whole machine, the performance class** (ADR 0013). Show: guest flushes counted, KVM measured on bare metal (build-plan.md, "What comes after", 2).
- **Tenant queries in worker processes under limits** (ADRs 0012, 0022). Cut from stage 3. Show: "a query past its limits" (build-plan.md, Cuts). The timing channel between tenants stays open, since keys are not clustered by tenant.
- **Subscriptions with cursors and an honest reset** (ADR 0028). Show: a watch's reset (build-plan.md, Cuts).
- **Chunked migrations behind one switch** (ADRs 0002, 0020). Show: 150,000 objects in chunks with its crash test (build-plan.md, Cuts).
- **Upgrades in place across members, the contract step, rollback before finalize** (ADR 0020). Show: "mixed-version tests elect an old leader mid-upgrade" (ADR 0020, Consequences).
- **Approvals required by policy, CEL constraints, tagged unions** (ADRs 0027, 0011). Not stated.
- **Placement by trust tier, attestation, the managed image** (ADR 0014). Not stated.
- **The cycle where the real fault must show** (ADR 0017). Show: the ADR's scenario of a cycle of two workloads.
- **Passkeys; the Cloud L4, Managed L7 and Tunnel gateway classes** (ADRs 0025, 0026). Not stated.
- **No hub above clusters, import-only compatibility, nested clusters, integrated inside** (ADRs 0005, 0007, 0021, 0010). Nothing built. Not stated.

## 4. Classes of defect the checks kept finding

1. **A check that could never fire.** The check that an instance started read a state "which never says running, so it could not fire" (commit a3f1756); a comparison of files the fake node blanks would have passed an empty file (commit e92d5b6). About six times. Practice: one break of the slice's main claim, shown to fail and restored, now an AGENTS.md rule (commit f490380).
2. **A count or comparison at the wrong protocol version or baseline.** Plan counted every file inline, as a node below 15 is sent them, and warned on 10 of 25 applies (commit 6638be9); release 12's frames were compared with the wrong release 11 set (commit d782ae1). Practice: compare against the older release run on the same store, byte for byte.
3. **A race between a controller's decision and a script's read.** A decision from an earlier step landed between a step's two reads of the index, in about 14 steps across three scripts; the fix waits for two equal reads three seconds apart, which "makes that rare, not impossible" (commit 6638be9). Practice (inference): a way to ask the server that it is at rest.
4. **A race between a controller's read and the commit.** A backup order committed one index after a hold (commit 4932ecf). Replace now's decision named only the instance's row, so a workload set to stay, held or given a mount between the read and the commit was still moved; an independent check found it before it merged (`release-12.md`, "The check, and its fix"). The decision that fixes a pinned volume still names no workload, so a race can store a workload whose two pinned volumes are fixed on two nodes ("Build log: a mount of a volume fixed elsewhere"). Practice: a decision names every row it was decided from, and is refused when one changed.
5. **A carry-forward that missed something.** Controller declarations (commit 66f0a83); an older agent's image cache that refused eight instances at the first reboot after a raise (commit 530b0c9); a release 10 store carried by release 12 with no script covering it (commit 0045403). Practice: `carry-forward.sh` with earlier entries compared byte for byte, and `--also-from` for an older release.
6. **Field identities and counts written into scripts.** Field 40 and a count of 27 kinds in `stage3.sh` (commit a028b3e); expected words of an older release failing a whole gate. Practice: reads by name.
7. **A message naming the wrong object.** R0118's help named the wrong node (commit d782ae1); others in about seven commits. Practice: a step that reads the help and checks the node it names against the reason's.
8. **A message that crosses a tenant's line.** A placement's reason summed memory over all tenants (commit 8ff55ce); a members plan named members above the tenant (commit 49739dd). Practice: "not yours" and "absent" as the same bytes (`two-tenants.sh`, R1).
9. **A refusal that wrote something.** An adopt refused part way had written some (commit af5c0ad). Practice: check that the store's index does not move.
10. **A rule written for one kind or one case.** A volume-only retirement check (`controllers.md`, slice 1); one writer per repository held for volumes and not the store's own (commit ba6b56f). DNS checks looked at A and AAAA only (`verify/attack/level3-dns-foreign-check.sh`).
11. **A crash window between two related writes.** Tombstone and outcome (`verify/attack/controllers-slice1-outcome.sh`); an execution started twice, fixed by recording `started` first (`stage4.md`); a backup's copy and hash (`verify/attack/level3-backup-race.sh`). Practice: crash points built into the binary from stage 1.
12. **Trusting content an attacker chooses.** Image symlinks followed as root (`verify/attack/level2-image-symlink.sh`); a forged backup MANIFEST restored (`verify/attack/level3-restore.sh`).
13. **Script hygiene.** A fake node left running after every run (commit 78c7a72); `runsc --version` piped into `grep -q` under `pipefail` reported a good runsc as missing (`second-node.md`, "Build log: J").
14. **One script grown by several builders.** Builders working side by side each added a group to a piece's one script, and it was joined afterwards as a small script over a folder of group files, each file claiming its groups or rows (`one-application.sh` and `one-application.d/`, commit bb1e348; `two-tenants.sh` and `two-tenants.d/`). Practice: start each piece's script in that shape.

## 5. Outside demonstrations that carry over

**Would run against a rewrite with little change**, because they drive only the command-line tool, HTTP, ssh, curl or a packet capture: `home1.sh`, `home2-powercut.sh`, `home2-node.sh`, `home3-postgres.sh`, `home-restore-drill.sh`, `secrets-node.sh`, `first-join.sh` and `first/` (`one-command.sh`, `measure.sh`, `egress.py`, `score.py`), `store-backup.sh`, `backup-offline.sh`, `restic-wrapper.sh` and `measure.sh`. `raise-rehearsal.sh` and `no-root.sh` are mostly outside, each with one read of the build's code. Most also check exact codes, so they carry only with the catalogue. The written path in [getting-started.md](getting-started.md), walked by a fresh agent, carries as it is.

**Tied to this build** (by test hooks, `nextgen debug`, the fake node built from this protocol's types, the SQLite file, or `internal/` paths): the stage scripts, `controllers.sh`, `write-budgets.sh`, `referrers.sh`, `what-if.sh`, the release shapes scripts, `carry-forward.sh`, `files.sh`, `hold.sh`, `logs.sh`, the backup scripts with fake nodes, `node-link.sh`, `second-peers.sh`, `second-place.sh`, `second-path.sh` (driven through `debug path apply`) and most of `two-tenants.d/`. Their step lists and invariants, written in sentences, carry; their code does not. `two-tenants.d/` files 10 to 65 use only the tool and codes, but inside the fake node's frame.

**Not carried at all:** the attack programs in Go under `verify/attack/`, which import the store's internals. Their cases, listed in each header, are the part to keep.

Build-plan.md asks that a replacement be checkable without the Go build, with invariants, example changesets, protocol traces and failure cases kept as data (Direction, "When a rewrite starts"). By the classification above, about fifteen scripts meet that today.

## 6. Costs measured

Each figure is one run on one machine unless stated; the build log gives the rest of its limits.

- **The first path:** 12 steps, 0 guesses, 1:25 (min:s) for a fresh agent ([getting-started.md](getting-started.md), "Measured runs"). Install 19 to 25 s over four runs, 16 to 21 s of it the package manager (`first-fifteen-minutes.md`, slice 4). A second node's join 24.3 s, 22.6 s of it packages (`second-node.md`, "Build log: J").
- **A raise:** release 10 to 11 rehearsed in 107 s, five instances kept and none restarted, on a machine of half the standing install's memory (`release-11.md`, "Build log: the rehearsal of release 11, early").
- **Losing the machine:** 28.8 s, 31.5 s and 26.6 s to recover, with 44.0 s, 53.7 s and 51.2 s of writes lost, at a 60 s period on a 48 MB volume, two machines of 2 GiB (`lose-the-machine.md`, "Build log: L8" and "losefix").
- **The control plane's restore drill:** 106 s to page and database, 65 s of it waiting out the old node's session (`home-trial.md`, "Build log: the restore drill").
- **Backups:** a 256 MiB volume's first backup 6.8 s, the writer's longest gap 242 ms; 1 GiB in 17.6 s, target on loopback (`lose-the-machine.md`, "Build log: L3"). A run a hold stops still leaves its backup if restic wrote it in about its last 1.3 s (`release-11.md`, slice B).
- **Memory:** idle server, agent and gateway 16, 37 and 5 MiB by cgroup (`home-trial.md`, "Build log: the trial VM"). The sandbox's share about 12 MiB, under a 32 MiB floor, idle workloads only (`stage4.md`, slice 1). The server grew 35.2 to 60.6 MiB over 1,000 changes, log entries held until a snapshot (design.md, Build path); the controller runtime keeps 2 to 3 KiB for every object ever triggered (`controllers.md`, slice 2).
- **CPU between tenants:** one busy instance against a neighbour's eight got 45.5% with groups, 11.1% without, on 2 CPUs (`two-tenants.md`, "Build log: N2").
- **Per start:** hashing a 646 MiB image 0.54 s (`home-cluster.md`, the unpack bound to the digest); a 629 MiB zstd image's first start 8.5 s and 761 MiB more cache (`home-cluster.md`, 4.2); an evaluation in its own process about 15 ms (`stage5.md`, slice 4).
- **A change reaching a node:** a route narrowed to groups refused its first request 12 to 13 ms after apply (`home-cluster.md`, 1.3).
- **Power cuts:** back 7 to 8 s after a kernel cut and 68 to 71 s after a cut from the host; no acknowledged write lost (`home-trial.md`, "Build log: C2").
- **The store:** an object about 320 bytes, so about 13,000 in a 4 MiB entry; 3,000 migrated in 182 ms (`stage3.md`). One member held p99 50 ms at 300 decisions a second up to 3,000,000 objects, on a laptop (research/store-sizing.md). A workload deleted and put again costs 7 entries, about 17 KB (`write-budgets.md`, slice 1).

- **The path between nodes:** a call across costs under a millisecond more than one on the same node; a 32 MiB stream ran at about 960 Mbit/s across and about 1,580 Mbit/s on one node; the agent's memory grew by about 2 MiB with its path and one peer; two machines of 2 GiB on one network (`release-12.md`, "Build log: M"). A replace-now workload answered from the other node 33 s after its node was switched off, against a session expiry of 30 s ("Build log: D").

Not measured: the path's CPU on its own, with more than one peer, or on a network with loss (`release-12.md`, "Build log: M"); the cost of reading every tenant's placements at each rebuild of a node's set (`release-12.md`, slice C); what committing several entries in one write gains (build-plan.md, Direction).

## 7. What the first build never tried

These recur across build logs as "not run", "not built" or "listed". The rewrite should not assume any of them works.

- **More than one of anything central:** one control-plane member (build-plan.md, Status; `foundation.md`); two nodes at most, one peer a node (`release-12.md`, "Build log: N on two machines"); one instance a workload (build-plan.md, stage 4).
- **Disagreement beyond one clean cut, and a node that lies while it is a real peer.** Two machines that disagree were run once, each cut in both directions of one port (`release-12.md`, "Build log: X"); a cut one way, a lossy path, a half-open node link, a link that flaps around the session's expiry and three nodes were not ("Build log: X" and "Build log: R", Limits; build-plan.md, the isolation check).
- **IPv6 in the first path and the join, and on the path between nodes as a target** (`first-fifteen-minutes.md`, "Build log: first10"; `second-node.md`, "Build log: J"; `lose-the-machine.md`, "standbak").
- **One architecture per result** (`first-fifteen-minutes.md`, slice 4; `home-cluster.md`, "a cache that cannot vouch"; build-plan.md, the raise rehearsal).
- **Large data:** volumes above about 48 MB in recovery, above 256 MiB in a backup run (`lose-the-machine.md`, L5 and L8).
- **A backup target off the premises, or one that outlives both machines** (`lose-the-machine.md`, L8 and L9).
- **Rotation:** of the node's WireGuard key, the root key, the backup credential (`second-node.md`, "Decisions"; `home-trial.md`, secrets fixes; `lose-the-machine.md`, "standbak").
- **Real races,** where a hook made them instead (`release-11.md`, "Build log: F3 on a node"; `controllers.md`, slice 3).
- **A full disk** beyond one instance's root filesystem cap (`stage4.md`; `lose-the-machine.md`, L0b).
- **Side channels between tenants:** UDP and ICMP, the image cache, disk I/O, network rate (`two-tenants.md`, "What isolation must be shown"; build-plan.md, Two tenants).
- **A browser or a person on the first path** (build-plan.md, slice 9).
- **A finalize killed part way** (`carry-forward.md`, its listed items).

## 8. Open decisions the rewrite needs

Each was taken by a builder as the smallest thing that works and marked for the owner to overturn. This lists pointers with the default taken; the argument is where it points. The word "overturn" appears about 650 times across the plans, most in `lose-the-machine.md`, `home-cluster.md`, `first-fifteen-minutes.md` and `two-tenants.md`; decisions the owner has since taken, such as the path and the rule for a silent node, are left out.

- **Store and log format.** Halting on an `other` verdict waits for the owner (`foundation.md`). A list of records gains sub-fields only last, optional and with no default (`release-11.md`). The canonical encoding is Go's JSON escaping, RFC 8785 the named alternative (`store-pieces.md`, decision 19). The eleven choices of stages 1 and 2, field identities among them, were confirmed by the owner (build-plan.md, "How the build works"), though field identities bent (section 2).
- **Rollback, delegation and bundles.** Rollback of one tenant's own objects by name, departing from the origin; what an agent's token may write; what a bundle's one hash covers (`store-pieces.md`).
- **Node trust and the link.** The authority derived from the root key, the pin, and what a stolen node token can do (`node-link.md`, its ten recommendations). A token past its enrol-by time brings no new key; `install node` on a silent node writes a takeover file (`second-node.md`, J).
- **Placement and silence.** A placement refers to its node by identity, the scheduler as a function inside the instances controller (`scheduler.md`, A, B and its assumptions). R0117 ends when the node returns; a decision's reason carries no other tenant's figure (`second-node.md`, P). A replace-now workload in backoff is placed again at once, and the replacement is decided before a revision's restart (`release-12.md`, "Build log: R"). A revision's restart moves to a pinned volume's node and keeps reason `revision` ("Build log: a mount of a volume fixed elsewhere").
- **The path between nodes.** TCP only; a node returning at 15 has its key cleared; a removed token drops the node from the path; the gateway trusts a backend only behind an applied peer (`second-node.md`, N0; `release-12.md`, slices C and N). A cut path is logged after 180 s with no handshake, or 30 s for a peer that never had one, for a peer in use as read from the applied description (`release-12.md`, "Build log: the cut tunnel's log line").
- **Sign-in.** One sign-in host per gateway, 12-hour fixed sign-ins, identity in headers trusted by source address (`c4-sign-in.md`). `members` as the default; codes admitted from the command line; admit with no request ID (`first-fifteen-minutes.md`, slices 5 to 7). Two fixed roles, a credential file and no `--token`, 90-day expiry (`two-tenants.md`, "Decisions").
- **Tenancy and budgets.** Budgets in bytes of log plus 1 KiB an entry, deletes never refused, no default budget, departing from the origin (`write-budgets.md`, its assumptions). Memory quota at admission, equal CPU for top-level tenants (`two-tenants.md`, G4 and N2). What-if answers need a root token (`what-if.md`).
- **Secrets and keys.** DNS ownership carried by the root key; secrets adopted by tenant path (`recoverable.md`, decisions 5 to 7). Backup keys by two HKDF steps; the root key and target credential in plain 0600 files in one folder (`lose-the-machine.md`, "Decisions" and "standbak").
- **Volumes and backups.** A backup belongs to its volume; the recovery key is the root key; a lost machine is restored as a fresh store; the repository tags (`lose-the-machine.md`, "Decisions"). Volume labels as LVM tags, "for the rewrite: the label belongs with the data" (`recoverable.md`, decision 2). A push sends nothing with the store's server down (build-plan.md, "losefix").
- **Controllers and what-if.** Step records, not a workflow engine; controllers in Go, not WASM, departing from the origin (`controllers.md`, its assumptions). What-if as the controllers' own functions, never a second model (`what-if.md`).
- **Install.** One distribution release; the bundle's five programs; apply's exit codes 5 and 6 (`first-fifteen-minutes.md`). The operating system's own five outbound services allowed by name (`first-fifteen-minutes.md`, "Build log: first11").
- **Carrying a store forward.** A finalize entry writes controller declarations, and one is carried only if no row depends on it; a release may take a store two releases older directly (`carry-forward.md`, its decisions; `release-10-shapes.md`). A store made before usage was counted is refused (`write-budgets.md`).

## Not found

- No README of results under `verify/attack/`: most attack scripts print their outcome when run, and only header comments record what broke. The reports they cite are not in the tree.
- No attack script aims at the path between nodes or at declared files; the isolation pass's results are in build-plan.md and commit 64d085e only.
- No measured figure for placement rate, nodes joining, or the store with a second member.
- No commit message names a flaky step as such, though several steps passed on a second run (commit 8ff55ce).
- No evidence either way on whether the decisions marked for the owner have been confirmed since, beyond those build-plan.md records as the owner's.
