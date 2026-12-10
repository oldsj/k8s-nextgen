# Serverless Postgres on the Sandbox class

This plan covers the piece the build plan calls "Serverless Postgres on the Sandbox class": compute that sleeps and wakes on a connection, on a Portable volume with one copy, with a copy-on-write branch per pull request ([build-plan.md](../../../docs/build-plan.md), "What comes after", item 1). When it is done:

- A workload that has carried no payload for its idle time is checkpointed to a memory image, its sandbox and its cgroup are gone, and the store records the memory image digest.
- The first connection to it is held on the node, the instance is restored from that memory image, and the connection is answered. A restore the checks refuse becomes a start on the volume as it stands, and says why.
- A volume of class `portable` with one copy is a thin volume in a pool on its node, mounted on the node and passed into the sandbox.
- `nextgen fork` makes a new workload on a copy-on-write child of a running workload's volume, in one changeset. Both accept writes. `nextgen branch` does it for a pull request, in a tenant of its own, and `nextgen branch delete` removes it.
- `scripts/serverless-postgres.sh` shows each of these, with the refusals, and prints what each wake and fork cost.

It is planned at commit `8ee6055`. It is a prototype of the design, and a clean rewrite may follow, so each slice names the invariants its script steps prove in sentences that do not depend on this code. It writes no ADR. "What would change the ADRs" lists the sentences building may move.

## What the origin asks

From [origin.md](../../../docs/origin.md), word for word:

> **Snapshot-able microVMs as the default workload unit.** Firecracker-style VMs give hard isolation, with WASM components as the lightweight tier under the same API. The key property is that any workload can be checkpointed, restored, moved and forked.

> 6. **Scale to zero with millisecond resume.** Workloads restore from a snapshot rather than cold booting.

> 7. **Fork production.** You can clone a running workload and its volume copy-on-write into a debug sandbox, or branch a whole environment for a PR preview.

From [design.md](../../../docs/design.md), word for word:

> Postgres runs well: clusters in the style of CloudNativePG on Pinned volumes, and serverless Postgres in the style of Neon, whose compute scales to zero and wakes on a connection and which gives each pull request a copy-on-write branch.

> The end-to-end demonstration after the first build is serverless Postgres with branches: a Postgres whose compute scales to zero and wakes on a connection, on a Portable volume with one copy, with a copy-on-write branch for each pull request. It exercises scale to zero, fork, Portable volumes and the L4 wake path together.

> A branch is cut off from its parent's WAL archive before it runs, and gets a new Postgres timeline before it archives WAL

The demonstration is held to two sentences:

1. "A workload with no traffic stops using memory, and the first request to it is answered from a restored image; the time is measured."
2. "A running Postgres is forked with its volume; both copies accept writes; a branch is made for a pull request."

Neither sentence is in `origin.md` or `design.md` in those words. They are a wording of the lines quoted above, and this plan treats the quoted lines as what the origin asks.

Three places where this plan stops short of the origin, each said again where it is decided:

- **"Millisecond resume."** The spike's wake was 83 to 128 ms with the image in the page cache and about 0.4 s from disk, with no check in the path. The checks this plan adds (a hash of the image, a block map read, a mount) are expected to add 0.1 to 0.6 s. The target is a wake under one second, printed in parts.
- **"Clone a running workload."** The first fork built copies files only and starts the copy cold (decision 13). A fork with memory is a later slice.
- **"Branch a whole environment."** A branch copies the workloads named and their Portable volumes into a tenant of its own. Routes, secrets and calls out of the tenant are not copied (decision 15).

## What exists today, checked against the code

All paths are under `experiments/first-build`.

- **How a sandbox is started.** `(*exe).start` in `internal/agent/agent/exe.go` writes the execution's record, pulls the image (`image.Cache.Pull`), readies each volume (`(*vols).ready`), makes the cgroup (`sandbox.CreateCgroup`), the network namespace and veth (`netns.Setup`), unpacks the bundle, patches the spec (`sandbox.PatchSpec`) and starts a supervisor (`sandbox.StartSupervisor`). Its first lines refuse a second start: "An execution starts at most once." An execution is one placement generation.
- **The supervisor** (`sandbox.Supervise` in `internal/agent/sandbox/supervise.go`) runs `runsc run` in the foreground and writes `exit.json` when it returns. It has no restore mode. `runsc checkpoint` stops the sandbox, so today the supervisor would record a sleep as an end.
- **The runsc wrapper** (`internal/agent/sandbox/runsc.go`) has `Version`, `List`, `State`, `Kill`, `Delete`, `Wait` and `Exec`. It has no `checkpoint`, `restore`, `pause` or `resume`. The only top-level flags are `--root` and, when a root write limit is set, `--overlay2=root:self,size=N` (`rootfsArgs`). No `--network` flag is passed, so instances run on gVisor's own network stack. The spike's wake times were measured with `--network=host` and no memory limit.
- **The network.** The network namespace and veth are named from the execution's id (`netns.Names`), so they end with the execution. The instance's address is kept across generations. `netns.Ruleset` writes one nftables table: allow lists keyed by the caller's veth and the callee's veth, on the forward hook, and an output chain for the gateway's user. Nothing queues a packet, and no rule counts payload.
- **Volumes.** `internal/agent/volume/volume.go` keeps Pinned volumes: `LVM.Ensure` makes a thick logical volume (`lvcreate --type linear`) named `ngv-<id>` in the agent's volume group, `MountOwned` formats it ext4 once and mounts it, and `LVM.Aside` renames a deleted one. `(*vols).ready` in `internal/agent/agent/volumes.go` returns the directory passed into the sandbox. Nothing makes a thin pool, a snapshot or a child.
- **The volume kind** (`internal/kinds/seed.go`) has `class` (portable, pinned, shared), `size` and `replacements`. Admission refuses `portable` with R0301 (`internal/admission/volumes.go`; the text is `derive.VolumeAbility`). There is no field for the number of copies.
- **Decisions.** `placement` copies the workload's fields and has `reason` (first, failure, lost, revision). `instance` has `state` (placed, backoff, stopped, done, waiting) and `due_ms`. `volume_node` fixes a Pinned volume's node by name. No kind records a memory image.
- **The instances controller** (`reconcileInstance` in `internal/controllers/instances.go`) places, restarts with backoff, and fixes volumes (`fixVolume`, `reconcileVolume`). The runtime gives it due times through `waitUntil` and `waitReport` (`internal/controllers/runtime.go`); the `report` form is how the reset rule waits on `ready_for_ms`. The observations a controller may declare are `instance.readiness`, `instance.state`, `instance.execution`, `volume.state` and `node.session` (`kinds.Observations`). The controller model's slice 4, a bound on a controller's decisions for one object, is not built, so nothing bounds a loop of sleeps and wakes but this plan's own rule (decision 8).
- **The node protocol** (`internal/nodeproto/schema.go`) is at version 10. `Assignment` has no start mode and no memory image; `Execution` has the states pulling, running, exited, failed and stopped; `Volume.Class` is `pinned`; `Hello` lists isolation classes and no volume classes.
- **The gateway** (`internal/agent/gateway/proxy.go`) is an HTTP reverse proxy that dials a backend with a fixed dial budget. ADR 0023 has a port that passes through a proxy held by that proxy, and says only the node agent's hold is built with serverless Postgres. Postgres's port does not pass through the gateway. This piece builds the node agent's hold only; the gateway's dial to a sleeping workload is held by it like any other connection from the node, for as long as the gateway's own dial budget, 3 s (`dialTimeout`).
- **Tenants.** A tenant cannot be deleted: `internal/admission/evaluate.go` allows a delete only for workloads, volumes, routes, domains, gateways and a tenant's own kinds.
- **The test bed** (`scripts/home-trial/testbed.sh`) makes a volume group on a sparse 4 GiB file on a loop device in the laptop's Linux test VM. Thick volumes worked there. Whether that VM's kernel has the `thin-pool` target or `nfnetlink_queue` was not checked for this plan.

## What must exist first and does not

- **Memory image identity in the store.** ADR 0019 decides the rule. None of it is code. A spike built it for Cloud Hypervisor on dm-thin ([spike-memory-image-identity.md](../../../docs/research/spike-memory-image-identity.md)). What carries over: the manifest's fields, the block map as the test of a volume's state, and the order of a checkpoint. What its independent check added: the volume held with no other opener from the check until use, an unreadable block map refused, no snapshot in a pool near 2^24 snapshots, and a runtime recorded before it starts. Its script is not reused: it compares the block map with a side file and not with the digest in the manifest, and it reads a failed block map read as an empty map; each accepts a restore that loses data.
- **What no spike ran for the Sandbox class.** The check before the node mounts the volume. In this class the node, not a guest, holds the filesystem, and that changes three things. A mount writes the volume, so the block map must be read before it. The node's page cache is not in the memory image, so every write the sandbox made, synced or not, must be in the volume snapshot; the spike that forked Postgres passed with `dmsetup suspend` freezing ext4, and whether a snapshot through LVM flushes the same way was not checked. And "paused" does not describe a sleep: `runsc checkpoint` stops the sandbox when the image is written. Slice 1 runs these before any Go is written.
- **Copy-on-write volumes on dm-thin on the node.** The home trial built only Pinned volumes. Slice 6 builds Portable with one copy.
- **The wake hold.** ADR 0023 decides it. The spike's program (`experiments/sandbox-postgres/wake/nfq`) held a SYN from a client on the node's own output hook, on another machine than either test machine here. A caller in another sandbox on the forward path was not run.
- **From the scheduler piece: nothing this piece cannot do without.** It is built on one node. A Portable volume with one copy stays on its node, so `volume_node` fixes it as it fixes a Pinned one. What is rebuilt when the scheduler lands: `volume_node.node` and the new `memory_image.node` become references by identity; a sleeping instance releases its memory in the placement index and a wake must fit; a fork may then be placed on another node, which needs the volume there and is out of this piece. Until then a wake on a full node fails at the cgroup, as any start does.
- **From the store pieces: nothing required.** A branch is made with a root token or a tenant administrator's. The write token scoped to a tenant ([store-pieces.md](store-pieces.md), slice 6) is what a pull request's automation should hold, and slice 8 uses it if it exists.

## Decisions

Each is taken for the build unless the owner overturns it. Each is marked "follows from" an ADR, or "new: for the owner to overturn" with the cost to overturn.

### 1. What "sleeps" is on the Sandbox class

- **Options.** (a) A checkpoint to a memory image and a restore. Measured: a checkpoint in 135 ms idle and about 235 ms warm; the first answer 83 to 128 ms through a hold with the image in the page cache, about 0.4 s from disk; images of 45 MB and 480 MB; one amd64 node that is itself a VM. (b) A stop and a start. Measured, for a start by crash recovery on a snapshot taken under load: 3.6 s to the first answer in an arm64 VM on an idle laptop, and 7.3 s with other VMs running. A start after a clean stop was not timed apart.
- **Recommended: (a), with (b) as the answer to every refusal.** The sentence says "a restored memory image", and the origin says "restore from a snapshot rather than cold booting".
- **Follows from ADR 0013 and ADR 0019.** Cost: a memory image as large as the instance's memory on the node's disk for every sleeping instance, and every limit in decision 6.

### 2. A sleep is a decision that also decides the next placement generation; a wake is the node's

- **Forced by the code:** an execution is one placement generation and starts once, and only reports at the current generation count. A wake cannot restart the old execution, and a new generation is the control plane's to decide. ADR 0003 leaves open which part of sleeping and waking is a decision.
- **Options.** (a) Every sleep and every wake is a decision made before it happens: a wake waits for a commit. (b) The policy is declared and the node sleeps and wakes on its own: explain keeps a wake only as long as reports last. (c) The sleep is a decision, and it carries the next placement generation with the start mode `on-connection`. The node starts that execution when a connection arrives, with no question asked, and reports how it started; the control plane then records the wake.
- **Recommended: (c).** One entry at the sleep (the instance to `asleep`, the next placement), one when the node reports the memory image (decision 4), one after the wake. Three entries a cycle, about 7 KB charged at the measured 2.4 KB an entry. A workload cycles at most once per idle time (decision 8).
- **New: for the owner to overturn.** Toward (b): drop the two later entries and keep the record on the node; explain then answers "why did it wake" from reports only. Toward (a): the hold waits for a commit on every wake, and a node cut off from the control plane wakes nothing.

### 3. Where the memory image lives, and the order of a checkpoint in this class

- **Where.** In the agent's directory, `images/<instance>/<nonce>/`, on the node's own filesystem, mode 0700, never on the volume and never in the thin pool. `runsc` never overwrites an image, so each checkpoint gets a new directory.
- **The manifest** is a file beside it. It names: the runsc build, by version string and the binary's SHA-256; each image file by size and SHA-256; the read-only root by the OCI image's digest; the top-level runsc flags; the instance, the placement generation and a nonce; the parent's digest, for a fork; and, for each Portable volume, the pool's UUID, the snapshot's name and thin id, and the SHA-256 of the snapshot's block map. The memory image digest is the SHA-256 of the manifest. A workload with no volume has no volume part.
- **The order of a sleep.** (1) Write an intent that names the image directory and the snapshot. (2) Put the hold in place (decision 7). (3) `runsc checkpoint`: the sandbox stops when the image is written. (4) Unmount each Portable volume, which writes out every page. (5) Take the thin snapshot; it is never activated. (6) Deactivate the volume, so nothing can open it while the instance sleeps. (7) Hash the image files, read the snapshot's block map, write the manifest, sync, and rename it into place. The memory image exists from that rename. (8) Remove the old execution's cgroup. (9) Report the digest.
- **Why unmount inside the pause.** A snapshot of a cleanly unmounted filesystem holds every write, and the volume's block map then equals the snapshot's until something writes it. Left mounted, an idle ext4 may write on its own, and the next mount writes in any case. Slice 1 measures both.
- **What a crash leaves.** An intent with no manifest: the sandbox is running or gone. If it runs, the hold is removed and it runs on. If it is gone, the instance ends as any execution does and is placed again by a start. What the intent names is removed.
- **Follows from ADR 0019** for the manifest, the snapshot in the same pause and the intent. **New** for this class: step 4 before step 5, and step 6. Cost to overturn toward a snapshot of the mounted volume: the wake can then never use the instance's own volume and always makes a new child (one more snapshot count a wake), and the flush question below becomes a data-loss question for every sleep.

### 4. The store's record of a memory image

- **Options.** Fields on the instance; or a decision kind of its own.
- **Recommended: a decision kind, `memory_image`,** written by `controller:instances` from the node's report: the instance, the placement generation it restores into, the node, the digest, the runsc build, the volume and its snapshot, the parent's digest, and a state (taken, used, discarded) with a reason. The assignment carries the digest back to the node. The agent restores only under a digest the assignment carried, and a manifest that does not hash to it is refused. Until the assignment carries it, a connection waits in the hold.
- **A memory image is used once.** After a wake reports ready, the agent removes the image and its snapshot and the record goes to `used`. Each sleeping instance pins one snapshot, and a snapshot makes every first write to a chunk a copy.
- **New: for the owner to overturn.** Toward fields on the instance: one kind fewer, and a fork's image, which belongs to two instances, has no natural home.

### 5. How an image is checked at restore

- **Options** (ADR 0019, Open). (A) Hash every file on every restore: 0.6 s a GiB on one VM; at that rate, about 30 ms for a 45 MB image and 0.3 s for a 480 MB one (computed, not measured). (B) Seal the image with fs-verity when written: the image check fell to 0.05 s on one VM; it needs a filesystem with fs-verity under the agent's directory, and a damaged block is found after the instance runs.
- **Recommended: (A) for this build,** with each wake printing its parts, so the measured cost decides (B).
- **New: for the owner to overturn.** Research recommends (B). Cost to move: one slice, and a requirement on the node's filesystem.

### 6. What is refused, and what happens then

- **Refused,** in this order, at the first failure, each with a code that names the part: the manifest does not hash to the digest the assignment carried; the node's runsc build or flags are not the ones named; the root or an image file does not match; the snapshot is missing; the block map cannot be read; the snapshot's block map does not hash to the manifest's; the volume has another opener or a device stacked on it; the volume's own block map does not equal the snapshot's.
- **The check runs before the mount.** The agent activates the volume, opens it exclusively, reads both block maps under one metadata snapshot of the pool, and mounts only after they match. It holds the volume from that open until the sandbox has the directory.
- **After a refusal: a start on the volume as it stands,** in the same pre-decided placement generation, reported as a start with the code. The image and its snapshot are removed. Nothing is hidden: `view` shows the wake was a start and why.
- **A changed runsc build.** At its start the agent compares its runsc build with each manifest's. It removes every memory image of another build and the snapshot paired with it, and reports them discarded. Each such instance's next wake is a start.
- **No snapshot, so no sleep, branch or fork,** when the pool is above 80% of its data or 80% of its metadata, or its snapshot counter is within 65,536 of 2^24. The instance stays awake with a diagnosis on the volume.
- **Follows from ADR 0019 and ADR 0013.** The two shares and the margin are new numbers; each is one constant.

### 7. What holds the first connection

- **Recommended: the node agent's NFQUEUE hold,** as ADR 0023 decides for a port that passes through no proxy. While an instance is asleep its next execution's network namespace, veth and address are already made, so the address still routes. Two base chains, on forward and on output, later than the allow lists: a SYN to a sleeping instance's veth goes to the queue, and any other TCP segment to it is answered with a reset. A caller the allow lists drop never reaches the queue, so only a declared caller wakes a workload.
- **One wake however many SYNs wait.** The agent starts the restore on the first, releases all of them when every declared port accepts, and removes the instance from the hold.
- **For how long.** The workload's `wake_within`, default 5 s, at most 60 s. The design recommends 5 s.
- **What the client sees when the budget ends.** Options: drop the held SYNs, and the client waits out its own connect budget, which can be minutes; or answer them with a reset, and the client sees "connection refused" at once. Recommended: a reset. The instance keeps starting, and the next connection finds it or wakes nothing new.
- **Limits.** While the agent is down a SYN is dropped and the client's retransmit tries again after about 1 s. The queue holds 1,024 packets. UDP is not held. A caller in a sandbox retransmits its SYN after about a second (an inference, not run), so the hold may release two SYNs for one connection.
- **Follows from ADR 0023** for the hold. **New:** the output chain, the budget's field and the reset when it ends. Cost to overturn the reset: one verdict. The hold needs one new Go dependency, the netlink queue library the spike used.

### 8. Who decides to sleep, and where "no traffic" is observed

- **Who.** `controller:instances`, on a due time of the `report` form, as the reset rule already waits on `ready_for_ms`. The node reports `idle_for_ms` for each execution. When it reaches the workload's `idle_after`, in a fresh report, the controller writes the sleep.
- **Where it is observed.** On the node, at the instance's veth, in the agent's nftables table: one counter per instance of TCP segments that carry the PSH flag, in either direction. The agent reads the counters every second and keeps the time of the last change. A keepalive carries no PSH. A report is sent when an idle instance carries payload again.
- **The node has the last word.** Between the decision and the checkpoint the agent reads its counter again. If payload arrived, it does not sleep and reports why; the controller takes the sleep back.
- **The bound.** After a wake, idle time counts from the wake's first payload, so one instance sleeps at most once per `idle_after`. The seed's minimum for `idle_after` is 5 s, the default 5 minutes.
- **Not counted:** CPU use and declared queues. A memory image keeps background work as it was, so it resumes at the wake; what is lost is the time asleep. A client that holds a transaction open and silent for the whole idle time loses it.
- **Follows from ADR 0013** for the definition. **New:** the PSH counter as the measure of payload, which misses a sender that never sets PSH, and leaving CPU out. Cost to overturn: conntrack byte accounting in place of the counter, in one function of the agent.

### 9. Which workloads sleep

- **Follows from ADR 0013:** `scale_to_zero` is on by default for a workload that declares a port. The plan says, for each such workload: connections open at the sleep are gone at the wake, the clock jumps, and a wake may be a start.
- **New, a narrowing: a workload with a Pinned volume does not sleep in this build,** and the plan says so. ADR 0006 has it sleep by stopping and wake cold. Cost to build that later: no memory image, the same hold, one slice.
- **New: a memory image holds whatever the process held in memory, secrets included, in the clear on the node's disk.** The design's recommendation, an image encrypted under the tenant's key and resumed once, is recommended and not decided; this build builds "resumed once" only. The plan prints one line for a workload that has secrets and may sleep. To overturn: such a workload sleeps by stopping, at the cost of the sentence for it.
- **Existing scripts.** Their workloads sit idle for less than 5 minutes between steps, and a script that does not may set `scale_to_zero` off. Slice 5 lists the steps it had to change.

### 10. Portable volumes with one copy, on an LVM thin pool

- **Options for the pool.** LVM thin volumes in the agent's volume group: the Pinned code's names, flags and activation at boot carry over, a snapshot's activation is skipped by default, and a snapshot through `lvcreate` took 106 to 512 ms on one VM. Or dm-thin driven by `dmsetup`: 32 to 72 ms a snapshot, and the agent must keep and reload every table itself.
- **Recommended: LVM,** one pool `ngpool` in the volume group, 64 KiB chunks, metadata sized by the kernel's formula with room for snapshots. A sleep's pause is not seen by anyone; a fork's is, and pays the difference.
- **The block map** is read with `thin_dump` from a metadata snapshot of the pool, one reader at a time for each pool. The snapshot counter is read from the same dump's superblock.
- **`copies: 1` is written, never assumed.** The design's Portable volume has two copies by default. This build has no replication, so a `portable` volume without `copies: 1` is refused, with a message that says two copies need replication.
- **Follows from ADR 0019.** **New:** LVM over `dmsetup`. Cost to overturn: one package's calls, and boot-time activation written by hand.

### 11. What one node with no replication means, and how the plan says so

- **The fact.** A volume, its snapshots, every branch of it and every memory image paired with it are on one node's disk, in one pool. If that disk is lost, all of them are lost together. A branch is not a backup. If the node is away, the volume waits for it; its cut-off behavior is Stay.
- **How it is said.** `plan` prints, for every Portable volume: "volume X is portable with one copy on node N: its snapshots and branches share its pool; if that disk is lost they are lost with it; keep a backup off the node". `fork` and `branch` print the same for the child. A lost volume follows the rule Pinned volumes have: the node reports it missing, creates nothing, and a person acknowledges the loss.
- **Follows from ADR 0019.**

### 12. What a fork is in the store

- **Options.** (a) A command with no declared object. (b) Declared objects: a new volume with `from`, a reference to its parent volume, and a new workload with `fork_of`, a reference to its parent workload, in one changeset. (c) A kind `fork`.
- **Recommended: (b), with `nextgen fork` as the command that writes it.** The server expands the command in its turn, as rollback does: it reads the parent's declared fields at one read point, writes the new workload and one child volume for each Portable volume it mounts, and admits the changeset like any other. The fork has its own identities, its own instance and its own address. Nothing of the parent changes.
- **What the node does.** It snapshots the parent's volume inside one freeze, makes the child volume as a thin child of that snapshot, removes the snapshot once the child exists, and starts the fork on the child.
- **`from` holds the parent.** Deleting a volume that a child was made from is refused, naming the child. dm-thin does not need this; a person who deletes a parent with branches probably erred.
- **Refused at plan time:** a fork of a workload with a Pinned or Shared volume; a parent on another node than the pool; a pool above its shares.
- **New: for the owner to overturn.** Toward a `from` that holds nothing: one obligation fewer, and a parent can be deleted under its branches.

### 13. A fork copies files only, unless memory is asked for

- **Options.** Files only: the parent's volume is frozen for 41 to 81 ms, and the fork starts cold, by crash recovery, in 3.6 to 7.3 s on an arm64 VM. With memory: the parent pauses for about 150 ms, and both answer 0.45 to 1.2 s after the fork began; it needs memory image identity, the same node and the same runsc build, and it copies what was in memory, secrets included.
- **Recommended: files only by default, `--memory` to ask for memory.** The design recommends the same and has not decided it. A branch for a pull request is files only. Slice 7 builds files only; slice 10 builds `--memory`.
- **New: for the owner to overturn, and a departure from the origin's "clone a running workload".** Toward memory by default: slice 10 moves before slice 7, and the fork sentence waits for slices 2, 3 and 9.

### 14. A fork's identity: cut off first, then a new timeline

- **The rule follows from ADR 0019:** a fork is cut off from its parent's WAL archive and replication peers before it runs, and a forked Postgres gets a new timeline, with the parent's replication slots dropped, before it archives WAL or replicates.
- **Cut off, by the platform.** The fork's workload does not inherit `secrets`, `outside` or `calls`. Outbound traffic is refused unless declared, so a fork with none of the three has no credential for the archive and no path to it. The changeset states any it wants, and the plan lists what was dropped.
- **A new timeline, by the workload.** A new field, `fork.prepare`, is a command run once, to its end, in a sandbox on the child volume before the fork's first start. The Postgres example's command starts Postgres as a standby on its own WAL, promotes it, drops every replication slot and stops it. The fork then starts on timeline 2. The spike measured that restart and promotion at 1.1 to 2.2 s.
- **With memory there is no such moment.** A fork with memory keeps its parent's timeline and system identifier. The plan says so, and it is cut off as above.
- **New: for the owner to overturn.** `fork.prepare` is one more field on the workload. Without it, only the cut-off protects an archive.

### 15. A branch per pull request is a tenant per branch

- **Options.** (a) A child tenant for each branch, holding the forked workloads and volumes under their own names. (b) Objects in the parent's tenant with a suffix. (c) A kind `branch`.
- **Recommended: (a).** Names are unique within a tenant, so the branch keeps the parent's names. Usage is charged to the branch. A write token scoped to the branch's tenant, held by an agent, is all a pull request's automation needs. `nextgen branch --from T --workloads W… --as T/pr-123` is one changeset: the tenant, and a fork of each named workload.
- **What deletes it.** `nextgen branch delete T/pr-123`: one changeset that deletes every workload and volume in the tenant. The node removes each child volume. A tenant cannot be deleted today, so the empty tenant stays, and its name can be branched into again. Nothing deletes a branch on its own; `status` lists branches with their age and their pool blocks.
- **Who calls it.** The automation of a pull request, outside the cluster. Delivery from Git is not built, so the script plays the open and the close.
- **New: for the owner to overturn, and short of the origin's "whole environment":** routes, secrets and calls across tenants are not copied. Toward (b): no tenant per branch, a suffix on every name, and no scope for a token.

### 16. Tests

One script, `scripts/serverless-postgres.sh`, a step for each slice, each step a list of `PASS n.m` lines. No unit tests but for the pure functions safety rests on: the manifest's digest and the block map's comparison, a table test each. Each slice's check takes single short runs.

## Slices

Two machines. **The laptop's Linux test VM**: arm64, gVisor at the pinned release, where stage 4 runs. **The spike VM**: amd64 Linux with KVM, kernel 6.8, and an empty 40 GiB second disk, where the memory image spike ran. Nothing in this plan touches a block device but two: a sparse file of at most 4 GiB under the test bed's directory, on a loop device, in the laptop's VM; and the spike VM's empty second disk, named to the script by `SPG_DISK`, which the script refuses unless `blkid -p` finds no signature on it and it is not the root disk. The laptop's disk runs near full, so each step checks free space before it makes the file.

**Installed.** Both machines need what stage 4 installs (`scripts/stage4-vm.sh install`: runsc at the pinned release, skopeo, umoci, nftables, iproute2) and the Postgres image in the image cache; `psql`, `pgbench` and `pg_amcheck` are run from that image inside a sandbox. The hold needs the kernel's netlink queue. The thin pool needs `lvm2`, `thin-provisioning-tools` and the kernel's `thin-pool` target. The spike VM had the last three when the memory image spike ran; whether it has runsc was not checked. Nothing is installed on a machine marked live.

Slices 2 to 5 need no volume and run in the laptop's VM. Slices 6 to 10 need a thin pool. The two tracks can be built side by side after slice 1.

### Slice 1: the unknowns of this class, by script, before any Go

- **Built:** `scripts/spg-probe.sh`, shell only. It drives `runsc`, LVM and nftables directly, as the agent will.
- **Files:** new `scripts/spg-probe.sh`; `scripts/stage4-vm.sh` gains `lvm2` and `thin-provisioning-tools` to install, and the two kernel features to check.
- **Where:** part A in both VMs; part B in the spike VM on `SPG_DISK`, and in the laptop's VM on the loop file if A.1 passes there.
- **Done when:**
  - `PASS 1.1` each VM prints whether `dmsetup targets` lists `thin-pool` and whether an nftables `queue` rule loads. A missing one names the slices that then move to the other VM.
  - `PASS 1.2` with the agent's flags (gVisor's own network stack, `--overlay2=root:self,size=N`, a 256 MiB cgroup limit) and one client connection open and silent, `runsc checkpoint` succeeds; the script prints what `runsc run` returned.
  - `PASS 1.3` a restore into a new network namespace with the address put back answers on the port; a file written to the root before the checkpoint reads back; the cgroup's peak during the restore is printed against its limit.
  - `PASS 1.4` a restore run in the foreground returns when the sandbox ends, or the script prints that it does not and the supervisor must wait instead.
  - `PASS 1.5` on a thin volume with ext4: a file written and not synced, then a snapshot through `lvcreate` of the mounted volume; the snapshot's child holds the file's bytes.
  - `PASS 1.6` unmount, snapshot, then compare block maps: the volume's equals the snapshot's. After one mount and unmount it does not. The script prints whether a mounted, idle volume's block map changed in 60 s.
  - `PASS 1.7` a checkpoint, unmount, snapshot, then a restore onto the remounted volume: 100 acknowledged rows written before the sleep are present, and `pg_amcheck` is clean.
  - `PASS 1.8` the control: the same image restored after 100 more rows were written by a start in between loses them or serves old data. This shows the probe can see the loss the rule prevents.
- **Invariants:** a memory image restored onto the volume state it was taken with keeps every acknowledged write. An unsynced write made before the pause is in the snapshot.
- **What could go wrong:** the checkpoint refuses an open connection on gVisor's own stack; the root overlay's file is not in the image; a restore exceeds the memory limit; `lvcreate -s` does not flush.
- **Fallback:** each failure narrows a later slice and is written into this plan before that slice starts: `--network=host` for instances that sleep; a refusal to sleep with a connection open; no root write limit on instances that sleep; an explicit `fsfreeze` before the snapshot.

### Slice 2: a memory image on the node, with no volume

- **Built:** `Runsc.Checkpoint`, `Restore`, `Pause`, `Resume`. `internal/agent/memimage`: the manifest, its digest, the intent, the checks of decision 6 without the volume part, and the removal of images of another build. The supervisor's restore mode, and an end it records as a sleep when the intent says so. `nextgen debug sleep` and `debug wake` on the node, which drive one execution with no control plane.
- **Files:** new `internal/agent/memimage/*.go`, `cmd/nextgen/debug_sleep.go`; changed `internal/agent/sandbox/runsc.go`, `supervise.go`, `internal/agent/state/state.go`, `cmd/nextgen/supervise.go`.
- **Where:** the laptop's VM.
- **Done when (`serverless-postgres.sh` step 2),** with a small web server that counts requests in memory:
  - `PASS 2.1` after `debug sleep` no process of the sandbox runs, its cgroup is gone, and the manifest hashes to the digest printed.
  - `PASS 2.2` `debug wake` under that digest answers, and the counter continues from its value before the sleep, which a start would reset.
  - `PASS 2.3` a wake under another digest, with one byte of an image file changed, and with the manifest edited and its digest recomputed, is each refused with its own code and starts nothing.
  - `PASS 2.4` with the agent's runsc path pointed at a copy that reports another build, the agent's start removes the image and says so.
  - `PASS 2.5` `kill -9` of the agent at each of three points (after the intent, during the checkpoint, before the rename) leaves a running sandbox or an ended one, never a manifest without its image, and the next start removes what the intent names.
- **Invariants:** a restore happens only under the digest asked for. A memory image exists only from its manifest's rename. A crash in a sleep never leaves an instance that is neither running nor ended.
- **What could go wrong:** a container id cannot be reused for the restore; the supervisor cannot tell a checkpoint's end from a crash without the intent.
- **Fallback:** the restore runs detached and the supervisor waits on it, as `SuperviseWait` does for a lost supervisor.

### Slice 3: the store records the digest, and a sleep is a decision

- **Built:** the seed: `instance.state` gains `asleep`, `placement.reason` gains `wake`, the kind `memory_image`. The protocol: an assignment's start mode and digest, an execution's `asleep` state, its memory image and how it started. `reconcileInstance`: a sleep on request, the record from the report, the wake recorded after. `nextgen sleep W` and `nextgen wake W`, for a person. The outcomes and diagnoses controllers read `asleep` as converged. `view` and `explain` say asleep since when, and how the last wake started.
- **Files:** changed `internal/kinds/seed.go`, `internal/kinds/controllers.go`, `internal/nodeproto/schema.go`, `check.go`, `internal/controllers/instances.go`, `outcomes.go`, `diagnoses.go`, `internal/agent/agent/exe.go`, `agent.go`, `adopt.go`, `internal/fakenode`, `internal/view`, `cmd/nextgen`.
- **Where:** the laptop's VM; the fake node for 3.4.
- **Done when (step 3):**
  - `PASS 3.1` `nextgen sleep` makes the instance `asleep` at generation N+1, and the store's `memory_image` holds the digest the node's manifest hashes to.
  - `PASS 3.2` `nextgen wake` restores it; the request counter continues; `view` says the wake was a restore; the record reads `used` and the image is gone from the node.
  - `PASS 3.3` with the manifest rewritten on the node and its digest recomputed, the wake is a start with the refusal's code in `view`, and the counter is back at zero.
  - `PASS 3.4` the workload's outcome stays converged across a sleep, and no diagnosis opens.
  - `PASS 3.5` after `kill -9` of the control plane while asleep, the same answers; after a restart of the agent while asleep, the instance is still asleep and wakes by a restore.
- **Invariants:** the node restores only under a digest the store holds. A wake that is not a restore is recorded as a start, with its reason. A sleeping workload is converged.
- **What could go wrong:** adoption after an agent restart treats a prepared, unstarted execution as dropped.
- **Fallback:** an agent restart while asleep discards the image, and the next wake is a start; the limit is stated.

### Slice 4: the first connection wakes it

- **Built:** the hold of decision 7: the two chains, the queue reader in the agent, one wake for many SYNs, the reset for other segments, `wake_within` and the reset when it ends. The sleeping execution's network namespace, veth and cgroup made at the sleep.
- **Files:** new `internal/agent/hold/*.go`; changed `internal/agent/netns/rules.go`, `internal/agent/agent/rules.go`, `exe.go`, `internal/kinds/seed.go` (`wake_within`), `go.mod`.
- **Where:** the laptop's VM if `PASS 1.1` found the queue there, else the spike VM.
- **Done when (step 4):**
  - `PASS 4.1` a caller workload that declares the call connects to the sleeping workload and is answered; the time from its connect to the answer is printed in parts (checks, restore, listen).
  - `PASS 4.2` ten callers at once cause one restore, and all ten are answered.
  - `PASS 4.3` a workload that does not declare the call does not wake it: the instance is still asleep after its attempt.
  - `PASS 4.4` a caller that held a connection open across the sleep gets a reset on its next write, reconnects, and is answered.
  - `PASS 4.5` with the restore made to take longer than `wake_within` by a test hook, the caller sees a refused connection at the budget, not later.
  - `PASS 4.6` a connection from the node itself, as the gateway would dial, wakes it too.
- **Invariants:** a declared caller's first connection to a sleeping workload is answered or refused within the budget. An undeclared caller cannot wake a workload. Many first connections cause one wake.
- **What could go wrong:** the test VM's kernel has no queue target; a SYN released after the listener is up is dropped by the sandbox's stack; a reset cannot be sent from the chain as planned.
- **Fallback:** when the budget ends the held SYNs are dropped and the client waits out its own budget; 4.5 is then reported and not required.

### Slice 5: idle is measured, and the controller sleeps the workload

- **Built:** the counter of decision 8 and `idle_for_ms` in the report; the observation `instance.traffic`; `scale_to_zero` and `idle_after` on the workload; the controller's due time; the node's last word; the plan's lines of decision 9.
- **Files:** changed `internal/agent/netns/rules.go`, `internal/agent/agent/exe.go`, `internal/nodeproto/schema.go`, `internal/kinds/seed.go`, `controllers.go`, `internal/controllers/instances.go`, `internal/evidence/evidence.go`, `internal/derive`.
- **Where:** the laptop's VM.
- **Done when (step 5),** with `idle_after: 5s`:
  - `PASS 5.1` a workload with no traffic is asleep within 10 s; no process of it runs and its cgroup is gone; the image's size on disk is printed.
  - `PASS 5.2` the first request to it is answered, `view` says from a restored memory image, and its in-memory counter continued. This is sentence 1, for a workload with no volume.
  - `PASS 5.3` a caller sending one request every 2 s keeps it awake for 30 s.
  - `PASS 5.4` an open connection that sends only keepalives does not keep it awake.
  - `PASS 5.5` `explain` names the due time before the sleep and the decision after it, and `waits --reports` lists it.
  - `PASS 5.6` a request that arrives between the decision and the checkpoint is answered with no reset, and the sleep is taken back.
  - `PASS 5.7` `scale_to_zero: off`, and a workload with a Pinned volume, stay awake, and the plan says why for the second.
- **Invariants:** a workload sleeps only after its whole idle time with no payload in either direction. A sleep never resets a connection that carried payload within the idle time. One instance sleeps at most once per idle time.
- **What could go wrong:** the PSH counter misses real payload or counts keepalives; an earlier stage's script leaves a workload idle past the default.
- **Fallback:** count every TCP segment longer than its headers through conntrack's byte counters; 5.4 is then reported and not required.

### Slice 6: a Portable volume with one copy

- **Built:** `volume.Thin`: the pool, a thin volume, a snapshot, a child, the block map and the counter read, the shares of decision 6. The volume kind's `copies`. Admission accepts `portable` with `copies: 1`. `volume_node` fixes it. The node reports the volume classes it offers and its pool's figures. The plan's line of decision 11.
- **Files:** new `internal/agent/volume/thin.go`; changed `internal/agent/agent/volumes.go`, `internal/admission/volumes.go`, `internal/derive/routes.go`, `internal/kinds/seed.go`, `internal/nodeproto/schema.go`, `internal/controllers/instances.go`, `scripts/home-trial/testbed.sh` (a thin pool in the test group).
- **Where:** the spike VM on `SPG_DISK`; the laptop's VM on the loop file if `PASS 1.1` allows.
- **Done when (step 6):**
  - `PASS 6.1` `examples/serverless-postgres` applies: Postgres on a `portable` volume answers, and its volume is a thin volume in the pool.
  - `PASS 6.2` the plan prints the one-copy line, naming the node.
  - `PASS 6.3` `portable` without `copies`, and with `copies: 2`, is each refused with its code.
  - `PASS 6.4` rows committed before `kill -9` of the sandbox, and before a restart of the agent, are present after.
  - `PASS 6.5` with the pool's data share pushed above 80% by a test volume, a new volume's snapshot is refused with the pool's code, and the running workload keeps writing.
  - `PASS 6.6` with the thin volume removed behind the agent's back, the node reports it missing and makes nothing, as for a Pinned volume.
- **Invariants:** an acknowledged commit on a Portable volume survives the end of its instance. A volume is never made again empty under the same identity. One copy is never given without being asked for.
- **What could go wrong:** LVM's thin pool monitoring grows the pool on its own; the loop file fills the laptop's disk.
- **Fallback:** the spike VM only.

### Slice 7: a fork, files only

- **Built:** `volume.from`, `workload.fork_of` and `fork.prepare`; `nextgen fork`; `placement.reason` gains `fork`; the node's freeze, snapshot, child and removal; the cut-off of decision 14; the one-shot prepare execution; the plan's lines.
- **Files:** new `cmd/nextgen/fork.go`, `internal/admission/fork.go`; changed `internal/kinds/seed.go`, `internal/agent/agent/volumes.go`, `exe.go`, `internal/agent/volume/thin.go`, `internal/controllers/instances.go`, `internal/nodeproto/schema.go`, `examples/serverless-postgres`.
- **Where:** as slice 6.
- **Done when (step 7),** with a writer committing one row at a time to the parent:
  - `PASS 7.1` `nextgen fork pg --as pg-fork` is one changeset; the fork answers at its own address; the time the parent's volume was frozen and the time to the fork's first answer are printed.
  - `PASS 7.2` every row acknowledged before the fork began is in the fork, and `pg_amcheck` is clean on both.
  - `PASS 7.3` a row written to each after the fork is in that one only. Both accept writes. This is the first two clauses of sentence 2, files only.
  - `PASS 7.4` the fork reports timeline 2 and no replication slot; the parent reports timeline 1 and its slot.
  - `PASS 7.5` the fork has none of the parent's secrets, and a connection from it to the parent's declared outside destination is refused.
  - `PASS 7.6` deleting the parent's volume is refused, naming the fork's; after the fork is deleted it is accepted.
  - `PASS 7.7` a fork of a workload with a Pinned volume is refused at plan time.
- **Invariants:** a fork holds every write its parent had acknowledged when the fork began, and none after. Neither writes the other's volume. A fork cannot reach what its parent's credentials reach unless its own declaration says so.
- **What could go wrong:** the prepare command needs the image's entrypoint; the snapshot of a mounted volume misses unsynced pages (`PASS 1.5`).
- **Fallback:** no `fork.prepare`: the fork keeps timeline 1, 7.4 is reported and not required, and only the cut-off protects an archive.

### Slice 8: a branch per pull request

- **Built:** `nextgen branch` and `nextgen branch delete`; the branch's tenant; `status` lists branches with age and pool blocks. With the store pieces' write token, the script's "automation" uses one scoped to the branch.
- **Files:** new `cmd/nextgen/branch.go`; changed `internal/admission/fork.go`, `internal/api/server.go`, `cmd/nextgen/server.go`.
- **Where:** as slice 6.
- **Done when (step 8):**
  - `PASS 8.1` `nextgen branch --from app --workloads pg --as app/pr-1`, and the same for `pr-2`, each make one tenant with a Postgres that answers and holds the parent's rows as of its own moment.
  - `PASS 8.2` a schema change applied in `pr-1` is in neither `app` nor `pr-2`. This completes sentence 2, files only.
  - `PASS 8.3` `nextgen usage` charges each branch's entries to its own tenant.
  - `PASS 8.4` `branch delete app/pr-1` is one changeset; the node's pool no longer holds its volume; `pr-2` and `app` still answer.
  - `PASS 8.5` a token scoped to `app/pr-2` cannot read or delete `app/pr-1`'s objects (only if the write token exists; otherwise the line says so).
  - `PASS 8.6` with the pool above its share, a third branch is refused with the pool's code and writes nothing.
- **Invariants:** a branch's writes reach no other branch and not its parent. Deleting a branch frees its blocks and nothing else. A refused branch leaves nothing behind.
- **What could go wrong:** a tenant created and filled in one changeset is not admitted today.
- **Fallback:** two changesets, the tenant first; 8.1's "one changeset" is narrowed and said.

### Slice 9: a sleep with a Portable volume

- **Built:** the volume part of decisions 3 and 6: the order with the unmount, the snapshot and the deactivation; the block map in the manifest; the check before the mount; the exclusive hold; the counter's margin.
- **Files:** changed `internal/agent/memimage`, `internal/agent/volume/thin.go`, `internal/agent/agent/volumes.go`, `exe.go`.
- **Where:** the spike VM on `SPG_DISK`.
- **Done when (step 9),** with Postgres and `idle_after: 5s`:
  - `PASS 9.1` Postgres with no traffic sleeps; its first connection is answered from a restored memory image; every row acknowledged before the sleep is present; the wake's parts are printed. This is sentence 1 for Postgres.
  - `PASS 9.2` with the volume activated, mounted, written and unmounted by hand while it sleeps, the wake is a start with the block map's code, and the row written by hand is present: nothing was rolled back.
  - `PASS 9.3` with `thin_dump` made to fail by a test hook, at the sleep and at the wake, the first keeps the instance awake and the second is a start; neither records an empty block map.
  - `PASS 9.4` with the volume held open by another process at the wake, the restore is refused with its code.
  - `PASS 9.5` with the margin set by a test hook below the pool's counter, the sleep is refused and the instance stays awake with the pool's diagnosis.
  - `PASS 9.6` twenty cycles of sleep and wake under a writer between them lose no acknowledged row, and `pg_amcheck` is clean at the end.
- **Invariants:** a restore runs only on a volume whose block map equals the one recorded with the memory image. A volume written while its instance slept is never restored over. A block map that cannot be read is never taken for an empty one.
- **What could go wrong:** the wake's checks exceed a second; the unmount is slow under dirty pages.
- **Fallback:** every wake of a workload with a volume restores onto a new child of the snapshot, or, failing that, such a workload sleeps by stopping and 9.1 is narrowed to a start.

### Slice 10: a fork with memory, and the run that counts

- **Built:** `nextgen fork --memory`: pause, snapshot, checkpoint with the parent left running, resume; the fork's own manifest and digest, naming the parent's; the restore on the child at the fork's address. Then the whole script on a machine with its own NVMe.
- **Files:** changed `cmd/nextgen/fork.go`, `internal/agent/memimage`, `internal/agent/agent/exe.go`, `internal/controllers/instances.go`.
- **Where:** the spike VM for the build; an amd64 machine with its own NVMe for the measured run.
- **Done when (step 10):**
  - `PASS 10.1` a fork with memory answers at its own address with the parent's rows, and the parent's longest gap between commits is printed.
  - `PASS 10.2` both accept writes and neither sees the other's; the fork's `memory_image` names the parent's digest.
  - `PASS 10.3` the plan says the fork keeps its parent's timeline and what it was cut off from.
  - `PASS 10.4` the whole script passes twice in a row on the NVMe machine, and prints: the wake from the page cache and from disk, a fork's parts, and small writes in the first second after a snapshot against before.
- **Invariants:** a fork with memory and its parent each keep every write acknowledged to them. The parent's memory image is not used up by a fork.
- **What could go wrong:** a restore at a new address on gVisor's own stack; the measured wake is above a second.
- **Fallback:** forks stay files only; 10.4 runs without 10.1 to 10.3 and says so.

## Seed, release, entry-format and node-protocol changes

| Slice | Seed | Node protocol | Entry format |
|---|---|---|---|
| 1, 2 | None. | None. | None. |
| 3 | `instance.state` gains `asleep`. `placement.reason` gains `wake`. New decision kind `memory_image`. The instances declaration writes it. | An assignment's start mode and memory image digest. An execution's `asleep` state, its memory image, how it started and a refusal's code. | None. |
| 4 | The workload gains `wake_within`. | An assignment carries it. | None. |
| 5 | The workload gains `scale_to_zero` and `idle_after`. New observation `instance.traffic`. | An execution's `idle_for_ms`. | None. |
| 6 | The volume gains `copies`. | `Hello` lists volume classes. A volume's class `portable`. A node's pool figures in its report. | None. |
| 7 | The volume gains `from`. The workload gains `fork_of` and `fork`. `placement.reason` gains `fork`. | A volume's parent. An assignment's prepare command. | None. |
| 8 | None. | None. | None. |
| 9 | None. | None: the manifest's volume part stays on the node. | None. |
| 10 | None. | An assignment's fork with memory. | None. |

- **Release.** One release above release 4 for the piece, on a fresh store, since stores are disposable until v0.1.0 and widened enums and a new kind are seed changes. Slices 3 to 7 each change the seed; if they land apart, each rides in the same unreleased number.
- **Protocol.** One version above whichever is current when slice 3 lands. The scheduler's plan asks for a version too, so the number is fixed when the first of the two is built. Slices 4 to 7 and 10 add fields to that same version while it is unreleased.
- **No entry-format change.** Every new record is a row of a decision kind.

## Codes asked for

Families and meaning; numbers are allocated when each slice is built.

| Family | Slice | Meaning |
|---|---|---|
| A new family for memory images | 2, 9 | One code for each refusal of decision 6, in its order: digest, build or flags, image file, root, snapshot missing, block map unreadable, block map changed, volume open elsewhere. Told in the execution's report, `view` and `explain`. |
| R01, a workload's diagnoses | 3, 4, 5 | The last wake was a start, with the memory image code. A wake did not finish within `wake_within`. A sleep was taken back for traffic (told in explain only). |
| R03, a volume's refusals and diagnoses | 6, 7, 9 | `portable` needs `copies: 1`. The node offers no thin pool. The pool is above its data or metadata share. The pool is near its snapshot counter's limit. A fork's parent has a Pinned or Shared volume. A volume's parent is on another node. |
| W, the plan's warnings | 5, 6, 7 | Connections are reset at a wake and a wake may be a start. A memory image holds the workload's secrets on the node's disk. One copy, one disk. What a fork did not inherit. A fork with memory keeps its parent's timeline. |
| P, refusals of a request | 7, 8 | A fork or branch whose name exists. A branch whose parent tenant has none of the named workloads. |

## The shortest path to each sentence

- **Sentence 1, narrowed: slices 2, 3, 4 and 5,** after slice 1's part A. Five slices with it, all in the laptop's VM, with no thin pool. It shows `PASS 5.1` and `PASS 5.2`: a workload with no traffic stops using memory, and its first request is answered from a restored memory image. **What the narrowing leaves out:** any volume, so it is not Postgres and the pairing rule is not exercised; the wake time on real hardware; a caller on another node. Sentence 1 for Postgres needs slices 6 and 9 as well: seven slices.
- **Sentence 2, narrowed: slices 6, 7 and 8,** after slice 1. Four slices with it, on the spike VM. It shows `PASS 7.3`, `PASS 7.4` and `PASS 8.2`: a running Postgres is forked with its volume, both accept writes, and a branch is made per pull request. **What the narrowing leaves out:** the fork's memory, so the copy starts cold in seconds and is not "a running workload" cloned; a pull request's own automation; tenant deletion; real hardware. Slice 10 adds memory.
- The two paths share only slice 1, so both sentences can be shown narrowed after eight slices, slice 1 and seven more, built on two machines side by side.

## What this plan does not cover

- **Replication, a second node and moves.** One copy, one node. A memory image restored on another node is untested and not built.
- **The MicroVM class.** The manifest and the store's record are written to carry over; nothing here runs a hypervisor.
- **A proxy's own hold,** ADR 0023's second wake path. A route's request reaches a sleeping workload only through the agent's hold on the gateway's dial, within the gateway's 3 s dial budget.
- **Wake triggers other than a connection:** a queued message, a schedule, an explicit hold by the workload. `nextgen wake` exists for a person.
- **Encryption of a memory image,** its retention, and a rule for secrets in forks beyond not inheriting them.
- **A workload with a Pinned volume sleeping by a stop.**
- **A warm pool** beyond the one prepared execution of a sleeping instance.
- **Deleting a tenant,** an expiry on a branch, and a branch made by delivery from Git.
- **A pool at its counter's limit:** refused, with no way to replace the pool.
- **Capacity:** a sleeping instance's memory is not counted anywhere, and a wake on a full node fails as a start does.
- **Throughput.** gVisor's cost for Postgres stays the spike's figure until the NVMe run.
- **A power cut** between the image's sync and the manifest's rename. The home trial's power cycle script is not extended.

## What would change the ADRs

No ADR is edited by this plan. Building may move these sentences:

- **ADR 0003, Open, "Which part of sleeping and waking is a decision."** Decision 2 is a third option: the sleep decides the next placement generation, and the wake is reported and then recorded.
- **ADR 0019, "A checkpoint's order, and what a crash leaves."** For the Sandbox class the order gains an unmount before the snapshot and a deactivation after it, and "an instance the agent finds paused with an intent and no manifest is resumed" has no Sandbox counterpart: a sleep's checkpoint ends the sandbox.
- **ADR 0019, "The check at restore":** "until the hypervisor has opened it" becomes, for this class, until the node has mounted the volume, and the block map is read before the mount. Slice 1 decides whether "on the instance's own volume when its block map still equals the snapshot's" can hold for a mounted filesystem at all.
- **ADR 0019, "whether that suspend also writes out a mounted filesystem's unwritten pages was not checked."** `PASS 1.5` answers it for a snapshot through LVM.
- **ADR 0019, Open, "How a memory image is checked at restore."** Decision 5 takes Option A and measures.
- **ADR 0019, "A fork gets its own identity."** Decision 14 adds who does each half: the platform cuts off by not inheriting, and the workload's `fork.prepare` takes the new timeline. A fork with memory cannot take one.
- **ADR 0023, item 2, "a rule on the forward path sends the SYN to a queue."** Decision 7 adds the output path and what happens when the budget ends. "A segment that is not a SYN... is answered with a reset", an inference there, is run by `PASS 4.4`.
- **ADR 0013, "counted on the node at the instance's interface."** Decision 8 names the measure, and leaves CPU out of idle. The wake figures there gain a memory limit, gVisor's own network stack and a volume snapshot in the path.
- **ADR 0006, "it sleeps by stopping and wakes cold."** Not built (decision 9).
- **ADR 0008.** `volume.from` is a reference that holds its target after its work is done (decision 12).
- **ADR 0022.** A branch is a tenant, and a tenant cannot be deleted.
- **`design.md`, "Scale to zero with fast resume"** and the origin's "millisecond resume": the measured wake with its checks.
- **`CONTEXT.md`.** Terms asked for: Sleep, Wake, Fork, Branch and Wake hold. "Fork" and "branch" are used in the design and are not in the glossary.

## Not verified for this plan

- Whether the laptop's test VM has the `thin-pool` target or the netlink queue. Neither VM was started.
- What `runsc checkpoint` does with gVisor's own network stack and an open connection, with a root write limit, and under a memory limit. The spike used `--network=host`, no root limit and no memory limit.
- That `lvcreate -s` of a mounted thin volume flushes unsynced pages, and that a snapshot's activation is skipped by default in the LVM version on the test machines.
- That a reset can be sent from the two chains as decision 7 describes, and that a PSH counter tells payload from keepalives.
- That a tenant and objects in it are admitted in one changeset.
- The state of the spike VM and its second disk today.
- No code was run for this plan. Every function named under "What exists today" was read, not executed.
