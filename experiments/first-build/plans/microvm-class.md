# The MicroVM class

This piece plans the build plan's "The MicroVM class", on Cloud Hypervisor ([ADR 0013](../../../docs/adr/0013-isolation-classes.md)), in the first build. It is planned at commit `8ee6055`. Nothing was run for it. It is a prototype of the design, and a clean rewrite may follow, so each slice names its invariants in sentences that do not depend on this code.

Three sentences of the origin are what its demonstrations must show. Each is quoted from [docs/origin.md](../../../docs/origin.md), word for word.

1. **Run as a microVM, checkpointed with its memory, restored on another node.** "**Snapshot-able microVMs as the default workload unit.** Firecracker-style VMs give hard isolation, with WASM components as the lightweight tier under the same API. The key property is that any workload can be checkpointed, restored, moved and forked."
2. **A node drained while a client holds a connection, the workload moving with its memory.** "**Non-disruptive node drains.** Workloads live-migrate, so node upgrades, spot reclaims and continuous bin-packing stop being disruptive events."
3. **A critical workload on a full node, the lower one checkpointed and resumed.** "**Preemption without lost work.** A lower-priority training job is checkpointed and resumed elsewhere instead of killed."

The design has moved from the origin in one place here, and says why: the hypervisor is Cloud Hypervisor, not Firecracker, because only it moves a guest live (ADR 0013). `docs/design.md` states the first sentence as "A workload can be checkpointed, restored, moved and forked, within what the classes of its volumes allow", and the third as "Preempted work is checkpointed if its isolation class and volume classes allow it, and otherwise requeued and retried."

When the piece is done:

- A workload with `isolation: microvm` runs in its own kernel, one Cloud Hypervisor process per instance, on a node that offers the class.
- A checkpoint writes a memory image on the node, and the store records its memory image digest by a decision. A restore is accepted only under the digest the store holds.
- An instance moves to a named node with its memory, by checkpoint and restore or live, and keeps its identity and address.
- A drain moves a microVM instance live while a client's connection stays open, and a displaced lower-priority instance is checkpointed and resumed.

Left out, with reasons under "What this plan does not cover": every volume on a microVM instance, fork, scale to zero, resize, devices, the VM kind, the mesh, bare metal, and unlike CPUs.

## What the origin asks, and what exists today

**The code, read at `8ee6055`.**

1. **One runtime, called by name.** The agent holds `rs sandbox.Runsc` (`internal/agent/agent/agent.go`, `Agent`), a concrete type. There is no runtime interface. `exe.start` (`internal/agent/agent/exe.go`) writes the record, checks secrets, pulls the image (`image.Cache.Pull`, skopeo into one OCI layout), readies volumes (`vols.ready`), makes the cgroup (`sandbox.CreateCgroup`), the network (`netns.Setup`), unpacks the image (`image.Cache.Unpack`, umoci), patches the OCI spec (`sandbox.PatchSpec`), writes the record as started, then starts the instance's supervisor process (`sandbox.StartSupervisor`, which runs `nextgen supervise`). `sandbox.Supervise` runs `runsc run` and writes the exit.
2. **Fifteen call sites reach runsc directly,** by a search: `State`, `Kill`, `Delete`, `Exec`, `List` and `Version`, in `agent.go` (`Run`), `exe.go` (`watch`, `checkSupervisor`, `cleanup`, `stopDirect`) and `adopt.go` (`adoptRead`, `removeOrphans`, `Clean`, `endBoot`). `sandbox.Supervise` and `SuperviseWait` run `runsc run` and `runsc wait`. `state.Record` has fields `Runsc`, `RunscRoot`, `RunscArgs`, `Bundle`, `Spec`, `NetNS`, `Veth`, `Cgroup`.
3. **The network of an instance** is a namespace and a veth pair (`netns.Setup`): the instance's /128 on `eth0`, `fe80::1` on the node's side, a /128 route to the veth, and a node-local IPv4. The names come from the execution's ID (`netns.Names`), which changes with each placement generation. The L4 rules are one nft table keyed by the veth's name (`netns.Ruleset`, built by `Agent.ruleset`). A call whose callee is on another node is refused: `netns.Flow` says "CalleeVeth is empty when the callee is not on this node; such a flow is then refused". No call crosses nodes today.
4. **Taking instances back.** `adoptRead` reads the records, asks runsc for each state, and keeps what runs; `afterWelcome` cleans the rest and `removeOrphans` removes containers, namespaces, veths and cgroups no record names. A record is written as started before the supervisor process exists.
5. **Listening ports** are read by running `cat` inside the sandbox (`rs.Exec` in `exe.watch`). Readiness probes dial the instance's address from the node (`internal/agent/probe`).
6. **Volumes** are thick logical volumes for Pinned only (`internal/agent/volume`, `LVM.Ensure`), mounted on the node and bound into the sandbox. The `volume` kind's class enum already lists `portable`; nothing builds it.
7. **The node protocol** is version 10 only (`internal/nodeproto/check.go`). `Hello.Classes` is a list, sent as `["sandbox"]` (`agent.go`, `connect`); `Hello.Runtime` is one string. `Assignment` carries `Isolation`, `Address` ("kept across generations") and no order to checkpoint, restore or move. `Execution` has five states and nothing about a memory image.
8. **The seed** (`internal/kinds/seed.go`): `workload.isolation` and `placement.isolation` are enums with one value, `sandbox`. `instance.state` is `placed`, `backoff`, `stopped`, `done`, `waiting`. `placement.reason` is `first`, `failure`, `lost`, `revision`. No kind holds a memory image.
9. **Placement** takes the first name among nodes whose session lists the class (`reconcileInstance` in `internal/controllers/instances.go`, through `Registry.PlaceableFor` in `internal/session/session.go`). A workload has one instance. Nothing moves an instance while its node is joined.

**The spikes.** Both drove Cloud Hypervisor v55.0 from shell, under nested virtualisation on one AMD machine.

- [spike-microvm.md](../../../docs/research/spike-microvm.md) (`experiments/microvm-spike`, `lib.sh` and `q1` to `q5`): boot, memory image and restore, a live move between two network namespaces in one machine (`q2mig.sh`: `receive-migration` on the destination, `send-migration` on the source, the outcome read from the event monitor file), the disk handover traced (`q2disk.sh`), hot-plug, and a wake. Its independent check found that a failed live move resumes the source without its disk lock while the tool exits 0.
- [spike-memory-image-identity.md](../../../docs/research/spike-memory-image-identity.md) (`experiments/microvm-node`, `mvn.sh`, `demo.sh`, `verify/attack.sh`): the checkpoint order, the manifest, the block map check on dm-thin, restore onto a child volume, fork, and kills inside the pause. Its independent check got mismatched pairs past it in six ways. `mvn.sh` is not reused: two of its defects accept a restore that loses data. What carries over is the order of a checkpoint, the manifest, and the rules ADR 0019 took from the check.
- Not measured by either: bare metal; a second machine; a restore from an image not in the page cache; another CPU model; guests above 3 GiB; what Cloud Hypervisor reports for a failed memory image or restore; whether each guest flush reaches the node's device.

**What a second runtime beside gVisor has to implement.** Everything the agent asks of runsc today: its build, start under the supervisor process, state, stop with a grace time, forced stop, removal, a list for orphans, and the listening ports. Then four things runsc is not asked for: checkpoint, restore, send and receive. And the pieces around it that are gVisor-shaped: a root filesystem that is a block device and not a bundle directory; an interface that is a tap and not a veth in a namespace; a record that names a hypervisor; and a way to learn the process's exit code from inside a guest.

## What must exist first and does not

- **Memory image identity in the store.** Decided in [ADR 0019](../../../docs/adr/0019-portable-volumes-fencing-and-replication.md), built nowhere. The build plan puts it under serverless Postgres. This piece builds the part that needs no volume: the manifest, the digest recorded by a decision, the check at restore, one resume. The block map and the volume snapshot wait for dm-thin.
- **Copy-on-write volumes on dm-thin.** Not built; only Pinned exists. A memory image can be paired only with a volume that can be snapshotted in the pause ([ADR 0006](../../../docs/adr/0006-volume-classes.md)), so this piece gives a microVM instance no volume at all (decision 8).
- **The scheduler.** [plans/scheduler.md](scheduler.md) is not built. A move between two named nodes needs none of it: today's rule places on the smallest name that offers the class, and this piece adds a field that names the node (decision 6). Its slice 1 changes only what kind of value names a node. "A node with room" needs its slice 2. A drain needs its slices 2, 5, 7 and 8. Preemption needs its slices 2 and 7.
- **A second node.** The build has one real node today, and every script so far runs on machines that need no KVM. "Another node" needs two amd64 VMs with KVM, which here is nested: the project's spike VM (4 CPUs, 8 GiB, an empty 40 GiB disk) and a second small one (2 CPUs, 3 GiB, an empty 10 GiB disk), on one physical machine so that the CPU model matches, joined by one L2 link. A held connection needs a third machine for the client and the control plane (1 CPU, 1 GiB, no KVM). That is 12 GiB in all.
- **What nesting does to the timings.** Every exit from the guest costs more: device I/O, timers, and page faults during a restore. The spikes' figures are all nested: starting processes took seven times as long in a nested guest as on the node, and the same 1 GiB image took 0.12 s to write on one machine and 0.64 s on another. Every time this piece prints is provisional. A step passes on what happened, and on a time only where the bound is loose.
- **A path between two nodes.** There is no mesh and the rules refuse a call to another node (item 3 above). Decision 9 adds the least that lets an address move.

## Decisions

Each is marked as following from an ADR, or as new and the owner's to overturn, with what overturning costs.

### 1. Build under nested virtualisation now

- **A. Wait for a bare-metal machine,** as the build plan's item 2 says: "KVM on bare metal is measured first". Cost: the piece waits for hardware the project does not have.
- **B. Build nested, count what can be counted first, and mark every figure provisional.** Cost: no timing here settles an open question of ADR 0013.
- **Recommended: B.** Slice 1 counts guest flushes and the pause above 1 GiB before any code. **New: for the owner to overturn.** To overturn: the piece starts after one bare-metal run of slice 1.

### 2. How the agent drives Cloud Hypervisor

- **One process per instance,** started by the instance's supervisor process, which outlives the agent as it does for a sandbox. The record names the hypervisor before it starts (ADR 0019).
- **Through its API socket, from Go.** A small HTTP client over the Unix socket, and a reader of the event monitor. Not `ch-remote`: the spike's shell paid a process per call, and the tool's exit code lies about a failed move.
- **Behind one interface.** A new package holds the calls of "What a second runtime has to implement", with two implementations. `exe.go` and `adopt.go` call the interface.
- **The alternative,** a branch on the class inside `exe.start`: fewer files now, and two copies of adoption and cleanup later.
- **Follows from ADR 0013 and ADR 0019.** The interface's shape is **new**; to overturn costs a refactor inside `internal/agent` and nothing outside it.

### 3. Where the kernel and the root filesystem come from, and how the node talks to the guest

- **The kernel** is one guest kernel per release, named by its SHA-256 and held on the node. The spikes used a kernel built for Firecracker's tests. Cost: a kernel to track; an image cannot bring its own.
- **The root.** Options: (A) the OCI image, unpacked as today, written into a read-only ext4 image with `mkfs.ext4 -d`, cached by the image's digest and named by its own SHA-256, with a writable layer in the guest's memory; (B) the unpacked directory shared in with virtio-fs. Cost: a second process per instance, shared guest memory, and a memory image over a device another process serves, which no spike ran; (C) an image format made for this, such as erofs. Cost: a kernel option and a tool nobody here has run.
- **Recommended: A.** The manifest then names the root by content, as ADR 0019 asks. Writes to the root count against the instance's declared memory and travel in its memory image. Cost: building the image takes time and node storage per image, not measured; a workload that writes much to its root runs out of memory, and the plan says so.
- **The guest's first process** is the project's own, in an initramfs built from the agent's binary. It mounts the root and the writable layer, sets the address, hostname, hosts file and user, starts the image's command, forwards the stop signal, and reports the exit code and the listening ports. There is no container inside the guest.
- **What the instance is given** (environment, hosts, secrets) reaches the guest on a small read-only device the agent builds in memory that is never swapped, in a fixed byte layout, so its digest can go in the manifest. Not the kernel command line, which the guest and the memory image's files show.
- **Control** (stop, ports, exit) goes over a vsock the agent dials. Cost: whether the pinned kernel has vsock, and what a restore does to it, are not known. The fallback is a port on the guest's link-local address.
- **New: for the owner to overturn.** To overturn the root costs the image step and one manifest field. To overturn the first process costs slice 2.

### 4. The guest's network

- **A tap in place of the veth,** on the node, with the same node-side address, the same /128 route, the same IPv4, and the name the rules already key on. The guest's first process sets the instance's address and its one IPv6 route. The rules need no change.
- **The tap's name and the guest's MAC come from the instance's identity,** not the execution's: a live move sends the VM's configuration, which names the tap, and the guest keeps its MAC.
- **Alternatives:** a namespace with a bridge and a tap inside, as the spike had. Cost: one more hop and nothing gained, since the guest has its own stack. A macvtap. Cost: the rules key on an interface the node does not route through.
- **Follows from [ADR 0023](../../../docs/adr/0023-networking.md)** (an address per instance; rules on the node's forward path). The rules stay nftables; `docs/design.md` says "eBPF with the MicroVM class", which this piece does not build.

### 5. What a checkpoint is

In order, as ADR 0019 gives it: the agent writes an intent; pauses the guest; has the hypervisor write the memory image to files; resumes or stops the guest; hashes the files; writes the manifest and renames it into place; reports the digest. The control plane records the digest by a decision. A memory image exists from the rename on the node and counts from the record in the store.

- **The manifest names:** the hypervisor's build and binary digest, the guest kernel, the root image, the device of decision 3, each image file by size and SHA-256, the CPU facts of decision 12, and `volumes: none`. "None" is a stated value: an instance with any volume is refused a checkpoint (decision 8), so an unreadable list can never read as an empty one.
- **The volume snapshot in the same pause** is the step this piece leaves a marked place for and does not build.
- **A kill inside the pause** leaves a paused guest with an intent and no manifest. The agent resumes it at its next start and removes what the intent names.
- **Follows from ADR 0019.** The manifest for an instance with no volume is **new**; to overturn costs nothing built, since the volume fields are added when dm-thin arrives.

### 6. Where the record lives, and who asks

- **A decision kind `memory_image`:** the instance, its placement generation, the node that holds it, the digest, the build, the size, a state (`held`, `used`, `discarded`) and a reason. Written by `controller:instances`, which is the one writer of instances ([ADR 0004](../../../docs/adr/0004-one-writer-per-object.md)).
- **A decision kind `move`,** a step record in the sense of [ADR 0030](../../../docs/adr/0030-controllers-run-on-declared-reads-and-due-times.md): the instance, from, to, the mode (`restore`, `live`), a state, the image, a reason (`declared`, `drain`, `preempted`) and the failure.
- **Who asks.** Options: (A) two declared fields, `workload.sleep` (`no`, `yes`) and `workload.node` (a reference to a node, optional), both with the `live` change effect, so a checkpoint or a move is a changeset with a plan; (B) commands that only an administrator may run, as `node remove` is. Cost: no plan, and an order that is not in the declaration.
- **Recommended: A.** The plan says what will happen: "moves api/0 from A to B by checkpoint and restore; connections stall for about N s". Cost: `workload.node` is a pin that the scheduler's `where` later takes over, and `sleep` by hand is what scale to zero later does by itself.
- **Every checkpoint and restore here is a decision.** That takes a side on [ADR 0003](../../../docs/adr/0003-declared-decisions-and-observed.md)'s open choice for declared sleeps and moves only.
- **New: for the owner to overturn.** To overturn A for B costs two commands and removes two fields; the controller's steps are the same.

### 7. Restore, on the same node and on another

- **On the same node:** the image is on the node's disk. The agent checks, in ADR 0019's order and refusing at the first failure: the manifest hashes to the digest the store gave; the node's build, kernel and CPU are those named; the root and the device match; each file matches. Then it starts the hypervisor from the image, with all memory read first (`copy`), because a guest restored on demand refuses a new memory image for about a second.
- **On another node, what moves** is the image's files and nothing else. The root is rebuilt there from the same OCI digest and must hash the same.
- **The channel.** Options: (A) agent to agent over TCP, each chunk sealed with AES-256-GCM under a key the control plane makes for this one move and sends to the two nodes only; (B) through the control plane. Cost: the control plane in the data path, at the size of a guest's memory; (C) plain TCP checked by the digest. Cost: the workload's secrets cross the link in the clear.
- **Recommended: A.** Nodes hold no certificates today, so a key per move is the smallest thing that gives both secrecy and integrity; the digest check still decides.
- **One resume.** The image is `used` once an instance runs from it, and both nodes delete their files. A restore that is refused starts the instance cold and says its memory was lost and why. That is safe only because it has no volume.
- **New: for the owner to overturn.** To overturn the channel costs slice 5's transfer and nothing in the store.

### 8. Volumes in this piece: none

- **A. No volume on a microVM instance.** A workload with `isolation: microvm` and a mount is refused at plan. Cost: no database is shown; the workload in every demonstration keeps its state in memory.
- **B. A volume on storage both nodes reach,** such as a network block device. Cost: a second provider nobody has decided on, and a fence for it.
- **C. A Pinned volume, attached as a block device.** Cost: it can never be checkpointed (ADR 0006), so it shows none of the three sentences.
- **Recommended: A.** A Portable volume with one copy cannot leave its node without replication, which is the build plan's item 4. **Departs from the origin:** "any workload" is, until Portable volumes exist, a microVM workload with no volume. **New: for the owner to overturn.** To overturn for C costs one slice and adds the flush path to it.

### 9. Two nodes on one link

- **How the address follows the instance.** Options: (A) the nodes share one L2 link; each node answers neighbour discovery on it for the addresses of the instances it runs, and the destination claims the address with an unsolicited advertisement when its guest runs; (B) the control plane pushes a route per instance to the nodes that need it, as ADR 0023 says. Cost: a protocol field, and one commit inside every cutover.
- **Who may connect.** The rules refuse every call between nodes. Options: (A) a test flag on the agent that passes TCP from one named prefix on the link to instances' declared ports; (B) a declared call between two nodes, with the callers of each instance sent to its node. Cost: that is the mesh's first slice.
- **Recommended: A and A,** as a test bed. Nothing on the link is encrypted, which **departs from ADR 0023**, and the flag is refused without a debug setting. **New: for the owner to overturn.** To overturn costs the mesh; nothing else in this plan depends on how an address is carried.

### 10. A live move against checkpoint and restore

- **What the spike measured for a live move:** a 2 GiB guest near idle moved in 0.77 s with a client-seen gap of 21 ms (19 to 28) and no client error; with real dirtying the gap was 47 to 86 ms; on a link shaped to 1 Gbit/s, 164 ms; a writer faster than the link never converged, and forcing it paused the guest for 4.5 s. All inside one machine, nested.
- **What it measured for checkpoint and restore:** 0.12 to 0.69 s to write a 1 GiB image, and 0.2 to 0.35 s from the hypervisor's start to the first answer, 1.3 to 1.6 s with the checks. Between two nodes the instance is also absent while the image crosses the link, about 9 s per GiB at 1 Gbit/s (computed). Whether an open connection survives that was not tested.
- **Which sentence uses which.** The first uses checkpoint and restore. The third does too: the image waits. The second says "live-migrate", so it uses a live move, and falls back to checkpoint and restore when the move does not converge.
- **What the client sees, and what keeps its address.** The connection's state is in the guest's memory and the address is the instance's own, so nothing between the client and the guest holds state. In a live move the client sees one gap. In checkpoint and restore it sees silence for the absence, and continues if its own timeouts allow. No gateway is in the path here.
- **The outcome is read from the hypervisor's events on both sides,** never from the call's reply, and a move that does not converge is cancelled, never forced (ADR 0013).
- **The fence for an instance with no volume.** ADR 0019 fences the losing side through the volume. Here the source's agent takes the tap down at the guest's pause and pauses the guest again if it ever resumes; it runs again only on the control plane's word.
- **Follows from ADR 0013 and ADR 0019.** The fence by the interface is **new**; to overturn costs slice 7's failure steps.

### 11. Preemption with a checkpoint

- **What changes in the scheduler's slice 7.** Where it stops the displaced instance, an instance that can be checkpointed is checkpointed and then stopped. Its row reads `asleep` with reason `preempted`, and its placement says `memory: kept`. The reservation's room is free when the image is recorded.
- **Where the image waits:** on the disk of the node it was taken on, in the agent's image store, counted against a stated share of that store. A node that is lost takes the image with it, and the instance then starts cold.
- **Resumed where.** Elsewhere at once, where it fits, by the move of decision 7. If nowhere fits, it waits asleep, with a diagnosis, and resumes on the same node from the local image when room returns.
- **How long.** A retention time, after which the image is discarded and the next start is cold, recorded as such.
- **If the checkpoint fails,** the instance is stopped and placed again with its memory lost, as the scheduler's slice 7 does today.
- **New: for the owner to overturn.** To overturn costs slice 9 only.

### 12. What the control plane refuses

- **Another hypervisor build.** The Hello names each runtime's build and binary digest. A restore or a move is not ordered to a node whose build differs from the image's, and the agent checks again. Nothing read says a stored image restores under a later version (ADR 0013), so equal is the rule. **Follows from ADR 0013.**
- **Another CPU.** The spikes found nothing: no restore ran under another CPU model. Cloud Hypervisor's documentation says a mixed fleet needs a CPU profile. This piece uses none: the Hello carries the CPU's model and a digest of its feature flags, and a move between unlike nodes is refused with both named. Cost: no move between unlike machines. **New: for the owner to overturn**; to overturn costs a profile per fleet and a run on two CPU models.
- **Also refused:** a checkpoint of an instance with any volume; a second restore of a used image; a report of an image for a placement generation that is not current; a manifest that does not hash to the store's digest, even when the node's own files agree with each other.

### 13. Who may read a memory image

A memory image holds everything the workload held, its secrets included.

- **Nodes:** only the node that took it and the node of its one move. [ADR 0014](../../../docs/adr/0014-node-modes-trust-tiers-and-lifecycles.md) puts memory images under the tenant's minimum trust tier; the first build has one tier and checks nothing.
- **People and agents:** nobody. No API returns an image's bytes. The store holds the digest, the size and the build, readable as the instance is.
- **At rest** the files are readable only by root on the node and are not encrypted. Whoever is root on the node can already read the guest's memory.
- **Taken from the design's recommendation** on secrets in memory images: one resume; discarded at use, at a build change, at the instance's retirement and at its retention. **Not built:** a key per image under the tenant's key, and discarding at the retirement of a secret version.
- **New: for the owner to overturn.** To overturn toward encryption at rest costs memory equal to the image at every restore, or a sealed format, which ADR 0019 leaves open.

### 14. The default class stays Sandbox

ADR 0013 makes MicroVM the default on bare-metal nodes that offer it. The seed's default stays `sandbox`, because the first build's scripts run on machines with no KVM. **Departs from the origin,** whose default workload unit is a microVM. **New: for the owner to overturn.** To overturn costs a default computed from the nodes present.

## Slices

One new script, `scripts/microvm.sh`, one step per slice. Sub-steps marked (F) also run on a laptop against the fake node, which pretends a checkpoint and reports a digest. Every block device this piece changes is on the dedicated empty disk: the agent's volume group, and a filesystem for the image store.

**Machines.** N1 is the spike VM. N2 is the second node. C is the client's machine. Installed on N1 and N2: the Cloud Hypervisor static binary and the guest kernel, each checked against a SHA-256 the script pins; `skopeo`, `umoci`, `e2fsprogs`, `lvm2`, `nftables`, `iproute2` and `runsc`; the `nextgen` binary built for amd64.

### Slice 1: two counts before any code

- **Where:** N1. No product code.
- **Built:** a script step that drives the hypervisor as the spikes did, with a scratch logical volume on the dedicated disk as the guest's second device.
- **Done when:**
  - `PASS 1.1` 200 `fsync` calls in the guest raise the device's flush count on the node by at least 200, and 200 writes with no `fsync` raise it by fewer than 20.
  - `PASS 1.2` a 2 GiB guest with its memory filled is paused, imaged and restored with a marker in its memory intact; the pause is printed for 1 GiB and 2 GiB.
  - `NOTRUN 1.3` bare metal, printed as not run.
- **Invariant:** a flush the guest was told succeeded reached the node's device.
- **Could go wrong:** the counter counts something else; the control half of 1.1 is there to show it.
- **Fallback:** if flushes do not arrive, the piece goes on, because it has no volume, and ADR 0013's "what would overturn it" has a finding.

### Slice 2: a workload runs as a microVM

- **Where:** N1.
- **Built:** the runtime interface and the Cloud Hypervisor implementation of start, state, stop and removal; the root image step; the guest's first process and its initramfs; the tap; the cgroup around the hypervisor; the seed's `microvm` value; the Hello's classes from what the node has.
- **Files:** new `internal/agent/runtime`, `internal/agent/microvm`, `internal/guest`; changed `internal/agent/agent/exe.go`, `agent.go`, `internal/agent/sandbox/supervise.go`, `internal/agent/state/state.go`, `internal/agent/netns`, `internal/kinds/seed.go`, `cmd/nextgen/agent.go`, `supervise.go`.
- **Done when:**
  - `PASS 2.1` `node NAME --field classes` reads `sandbox,microvm`; with KVM hidden by a flag it reads `sandbox`, and a microVM workload waits, naming the class.
  - `PASS 2.2` a workload with `isolation: microvm` converges, answers on its port at its address, and prints a kernel version that is not the node's; one hypervisor process runs in the instance's cgroup.
  - `PASS 2.3` a Sandbox workload that declares a call to it connects, and one that does not is refused.
  - `PASS 2.4` its process exits 3, and the report shows exit code 3 and the next placement generation after a backoff.
  - `PASS 2.5` deleting it delivers the stop signal, which its output shows, and leaves no hypervisor process, tap, cgroup or image layer.
  - `PASS 2.6` a 256 MiB instance that writes 300 MiB to its root fails inside the guest, and the node's disk does not grow by it.
  - `PASS 2.7` prints the time to ready and the hypervisor's own memory. No bound.
- **Invariants:** a microVM instance shares no kernel with its node or with another instance. The node's rules bind a microVM instance as they bind a sandbox. A record names every hypervisor before it starts. Nothing of an ended instance remains.
- **Could go wrong:** the pinned kernel lacks the overlay or vsock; `mkfs.ext4 -d` drops an owner or a file capability; the image step is slow for a large image.
- **Fallback:** control over a link-local port; one root image prepared by the script, with the image step stated as not built.

### Slice 3: a checkpoint, and its digest in the store

- **Where:** N1; (F) on a laptop.
- **Built:** decision 5 on the node; `workload.sleep`; the `memory_image` kind; `instance.state` gains `asleep`; the controller's order and its recording decision; the new protocol version with every field this piece uses; the fake node's pretence; the image store's share.
- **Files:** `internal/agent/microvm`, `internal/agent/agent/exe.go`, `internal/nodeproto/schema.go`, `check.go`, `internal/session`, `internal/controllers/instances.go`, `internal/kinds/seed.go`, `controllers.go`, `internal/fakenode`, `internal/view`.
- **Done when:**
  - `PASS 3.1` (F) the plan for `sleep: yes` says the instance is checkpointed and stopped and where its image is kept; after it, the instance reads `asleep` and one `memory_image` row reads `held` with the node, the generation, the build, the size and the digest; `explain` gives the chain from the changeset.
  - `PASS 3.2` on the node the manifest hashes to the stored digest, each file has the recorded size and SHA-256, the manifest says `volumes: none`, and no hypervisor runs.
  - `PASS 3.3` the agent is killed between the pause and the manifest: after its restart the guest answers, the partial image is gone, and the store holds no row for it.
  - `PASS 3.4` (F) a report of an image at a placement generation that is not current is refused and writes nothing.
  - `PASS 3.5` (F) a microVM workload with a mount is refused at plan, with the volume named.
  - `PASS 3.6` with the image store over its share the checkpoint is refused, the instance keeps answering, and a diagnosis says why.
- **Invariants:** the store records a digest only after a node reported a finished image, and nothing on a node says which digest is current. A checkpoint that does not finish leaves the instance running and no image. No instance stays paused past the agent's next start.
- **Could go wrong:** the hypervisor has no event for a failed memory image, so the agent must judge by the reply and the files; a store that fills during the write.
- **Fallback:** `sleep` works only as stop and cold start, with the image written and not recorded, and the first sentence is not shown.

### Slice 4: a restore on the same node, and what is refused

- **Where:** N1; (F) on a laptop.
- **Built:** `sleep: no` restores; the check of decision 7; one resume; the cold start with its diagnosis; `placement.reason` gains `resume`, and `placement.memory` (`kept`, `lost`).
- **Done when:**
  - `PASS 4.1` a workload that counts in memory reads N before it sleeps and at least N after it wakes, and the guest's uptime did not start again.
  - `PASS 4.2` with one byte of the image changed the restore is refused naming the file, and the instance starts cold with a diagnosis that its memory was lost.
  - `PASS 4.3` with the manifest edited and its digest recomputed on the node, the restore is refused, because the store's digest differs.
  - `PASS 4.4` with the hypervisor binary replaced by another build, no restore is ordered, the image reads `discarded`, and the start is cold.
  - `PASS 4.5` (F) a second restore of a used image is refused at admission.
  - `PASS 4.6` the agent is killed between the hypervisor's record and its start, and again after its start: afterwards the instance has one hypervisor or none, and never one no record names.
  - `PASS 4.7` prints the pause, the write, the checks and the time to the first answer.
- **Invariants:** a restore runs only under the digest the store holds. Any difference in build, kernel, root, device or image bytes refuses before a process starts. A memory image is resumed at most once. A refused restore ends in a recorded cold start, never in a stopped instance with no record.
- **Could go wrong:** a restore's failure has no event either; the rewritten configuration is not accepted.
- **Fallback:** hash-only checks with the build compared as a string.

### Slice 5: a restore on another node, by naming it

- **Where:** N1 (node and control plane) and N2. The second VM is needed from here.
- **Built:** `workload.node`; the `move` step record, mode `restore`; the transfer of decision 7; the Hello's builds and CPU facts; the claim of decision 9; `instance.state` gains `moving`; `placement.reason` gains `move`.
- **Done when:**
  - `PASS 5.1` the counting workload runs on N1; the plan for `node: N2` says it moves by checkpoint and restore; afterwards the instance has the same identity and address, the next placement generation on N2, and a count of at least N with the guest's uptime unbroken.
  - `PASS 5.2` N1 then holds no hypervisor, tap or image file; the image reads `used`; `explain` gives changeset, move, image, placement.
  - `PASS 5.3` with one byte changed in transit, N2 refuses, the move reads `failed`, and the instance resumes on N1 from the image still held there, its count unbroken.
  - `PASS 5.4` with N2 reporting another build, and then another CPU, the move is not started, the instance never pauses, and the diagnosis names both values.
  - `PASS 5.5` with N1's agent stopped after the image is recorded, the instance reads `moving` and waits on N1 by name; continued, the move completes.
  - `PASS 5.6` a capture of the transfer, through `nextgen debug tap`, does not contain a marker the guest holds in memory.
  - `PASS 5.7` prints the image's size, the transfer's rate and how long the instance was absent.
- **Invariants:** an instance runs on at most one node at any time. A memory image leaves a node only sealed under a key the control plane gave to the two nodes of that move. A failed move loses no memory while the source holds the image.
- **Could go wrong:** the root rebuilt on N2 does not hash as on N1, because `mkfs.ext4` is not reproducible; the two VMs report different CPU flags.
- **Fallback:** the root image is copied with the memory image and checked by its digest. If the CPUs differ, the check compares the model only and the limit is stated.

### Slice 6: what a kill leaves, and secrets

- **Where:** N1; N2 for one step.
- **Built:** taking a microVM instance back after an agent restart; orphans of this class; the images a node should hold, sent in the assignment set; the audit's check of `held` rows.
- **Done when:**
  - `PASS 6.1` the agent is killed while an instance answers; it goes on answering; the restarted agent reports it ready at the same placement generation.
  - `PASS 6.2` the hypervisor is killed: its end is recorded as lost and the instance starts again after a backoff.
  - `PASS 6.3` a secret delivered as a file and as a variable reaches the process, and a search of the agent's directories on disk for its value finds nothing while it runs.
  - `LIMIT 6.4` after a checkpoint the image's files do contain the value, are readable by root only, and are gone after the resume.
  - `PASS 6.5` a hypervisor with no record, and an image directory the store does not know, are removed after the welcome.
  - `PASS 6.6` an instance asleep before a restart of the node's operating system, shown with the boot test hook, wakes from its image afterwards with its count unbroken.
  - `PASS 6.7` `audit` reports a `held` row that no node holds.
- **Invariants:** an agent restart changes no instance. Every hypervisor, tap and image on a node is named by a record or removed.
- **Could go wrong:** a guest restored from an image does not match what the agent's record says of it. **Fallback:** an instance found in a state the record does not explain is stopped and started cold.

### Slice 7: a live move, with a client's connection held

- **Where:** N1, N2 and C. The third machine is needed from here.
- **Built:** `move` mode `live`: receive on the destination, send on the source with a pause budget and cancel at the timeout; the outcome from both event monitors; the fence of decision 10; the test flag of decision 9; the choice of mode (live when both nodes match and the instance has no volume).
- **Done when:**
  - `PASS 7.1` a client on C holds one TCP connection and sends a number every 10 ms. Across `node: N2` the same socket answers every number in order, the server's count never resets, and the longest gap is printed and is under 2 s.
  - `PASS 7.2` one decision moved the instance; the `move` row reads `done`, `live`, with the pause the hypervisor reported; N1 holds no hypervisor; C's neighbour entry for the address names N2.
  - `PASS 7.3` with N2's hypervisor killed during the first pass, the instance goes on answering on N1 on the same connection, the row reads `failed` with the event, and N2 holds no guest.
  - `PASS 7.4` with the link cut just after N2's guest resumes, N1's guest is paused again and its tap carries no packet after its pause; the control plane then stops it.
  - `PASS 7.5` a guest that dirties memory faster than a shaped link is not moved: the move is cancelled at its timeout, the longest gap stays under 2 s, and the row says it did not converge.
- **Invariants:** at most one copy of an instance sends or receives at any time. A move's outcome is what the hypervisor's events say. A failed live move leaves the instance where it was, with its connections. A move is cancelled, never forced.
- **Could go wrong:** the pinned build lacks an option the current documentation lists (TLS for the stream, the cancel strategy); C's neighbour cache ignores the claim; dirty tracking under nesting is slow.
- **Fallback:** the second sentence is shown by slice 5's move with the connection held: the client sees silence, then the count continues. It is not live, and the script says so.

### Slice 8: a drain moves instances with their memory

- **Where:** N1, N2 and C. Needs the scheduler's slices 2, 5, 7 and 8.
- **Built:** in the drain of the scheduler's decision 11, a microVM instance with no volume is moved, not replaced: live, then by checkpoint and restore if the live move is cancelled, then by replacement. `node drain --plan` gains a line per instance.
- **Done when:**
  - `PASS 8.1` `node drain N1 --plan` says for each instance: moves live; moves by checkpoint and restore; is replaced, with connections reset; or stays, with the Pinned volume named.
  - `PASS 8.2` the drain moves a microVM service while C's connection stays open and its count unbroken, and replaces a Sandbox service as the scheduler's slice 8 does.
  - `PASS 8.3` N1 receives no new placement, and `node remove N1` then completes at once.
  - `PASS 8.4` with no node that fits and matches, the instance stays and the drain says why.
  - `PASS 8.5` `explain` gives drain, move, placement.
- **Invariants:** a drain stops no microVM instance it could move. One instance exists throughout, where the scheduler's slice 8 has two.
- **Could go wrong:** the scheduler's drain and this move both write the instance in one invocation.
- **Fallback:** with no `node drain`, the script sets `workload.node` for each workload on N1. A person names the destination and the node is not closed.

### Slice 9: preemption with a checkpoint

- **Where:** N1 and N2; (F) on a laptop. Needs the scheduler's slices 2 and 7.
- **Built:** decision 11; `memory_image` gains a retention due time; the `asleep` wait and its diagnosis.
- **Done when:**
  - `PASS 9.1` N1 is full with a `batch` microVM job that counts; a `critical` workload that fits only N1 is applied; the job is checkpointed, the critical one is placed, and the job resumes on N2 with reason `preempted`, `memory: kept`, no failure counted, its address kept and its count unbroken. The script prints the run time lost, 0 s, and the time absent.
  - `PASS 9.2` with N2 full too, the job waits asleep with its image held on N1 and a diagnosis; when the critical workload is deleted it resumes on N1 from the local image.
  - `PASS 9.3` (F) between the reservation and the placement a third workload is refused the room.
  - `PASS 9.4` a Sandbox `batch` job displaced in the same run is stopped and placed again with `memory: lost`, and its lost run time is printed.
  - `PASS 9.5` past a short retention the image reads `discarded`, and the job's next start is cold and says so.
  - `PASS 9.6` with the image store over its share, the job is stopped and placed again with its memory lost, and the critical workload is placed all the same.
- **Invariants:** a displaced instance that can be checkpointed loses no memory while a node holds its image. Room reserved is free only once the image is recorded. A displaced instance is asleep with a record, running, or waiting with a diagnosis.
- **Could go wrong:** the reservation ends before a slow checkpoint finishes.
- **Fallback:** by hand: `sleep: yes` on the job, apply the critical workload, then `node: N2` and `sleep: no`. The scheduler's choice, the reservation and the priority classes are left out.

## Seed, release, entry-format and node-protocol changes

| Slice | Seed | Release and store | Entry format | Node protocol |
|---|---|---|---|---|
| 1 | None | None | None | None |
| 2 | `workload.isolation` and `placement.isolation` gain `microvm` | Fresh store | None | None: `Hello.classes` gains a value, and `Hello.runtime` names both builds |
| 3 | Decision kind `memory_image`; `workload.sleep`; `instance.state` gains `asleep`; the instances controller's declaration reads the new kind | Fresh store | None | One new version, for the whole piece: `Hello` gains runtimes, CPU facts and the image store's size; `Assignment` gains an order; `Assign` gains the images to keep; `Report` gains images and moves |
| 4 | `placement.reason` gains `resume`; `placement.memory` | Fresh store | None | None |
| 5 | `workload.node`; decision kind `move`; `instance.state` gains `moving`; `placement.reason` gains `move` | Fresh store | None | None |
| 6 | None | None | None | None |
| 7 | None (`move.mode` has `live` from slice 5) | None | None | None |
| 8 | None beyond the scheduler's slice 8 | None | None | None |
| 9 | `memory_image` gains a due time; `instance` gains the reason it sleeps | Fresh store | None | None |

The scheduler's plan moves the protocol to version 11 in its slice 2. This piece takes the next free version once, in slice 3. No slice changes an entry's encoding or the applier.

## Codes asked for

Families and meanings only; numbers are given when each is built.

- **P:** a microVM workload with a mount; `sleep: yes` on a workload that cannot be checkpointed.
- **W:** what a move or a sleep will do to open connections; `workload.node` names a node that does not offer the class.
- **R:** the microVM did not start; a checkpoint did not finish; a restore was refused and the start was cold; a move failed and the instance stayed; asleep after displacement, waiting for room.
- **D:** a decision records or uses a memory image that is not current, not held, or already used; a restore is placed on a node whose recorded build or CPU differs.
- **E:** a node's report of an image or a move that counts for nothing.
- **C:** a held memory image that no node reports.

## The shortest path to each sentence

| Sentence | Fewest slices | Scheduler slices | What the narrowing leaves out |
|---|---|---|---|
| 1. Run as a microVM, checkpointed with its memory, restored on another node | 2, 3, 4, 5 | None | Any volume; the scheduler's choice of node; fork; another CPU model; encryption at rest; bare metal |
| 2. A drain with a held connection, moved with its memory | 2, 3, 4, 5, 7, naming the node | None | The drain itself: the node is not closed and a person names the destination. Volumes; encrypted traffic between nodes; a declared caller |
| 2, whole | Add 8 | 2, 5, 7, 8 | Volumes; the mesh |
| 3. A critical workload on a full node, the lower one checkpointed and resumed | 2, 3, 4, 5, by hand | None | The scheduler's choice of whom to displace, the reservation and the priority classes. It is then sentence 1 told as a preemption |
| 3, whole | Add 9 | 2, 7 | Volumes; a job with a device |

**The first sentence needs two VMs and no scheduler slice,** not even the first. Today's placement puts the workload on the smaller name; `workload.node` names the other. The scheduler's slice 1 would change the field that names a node from a string to a reference, and nothing else here. Slice 1 of this plan is a count, not a dependency; slice 6 hardens what slices 2 to 5 built.

## If this piece moved up

The order that shows the three sentences soonest:

1. This plan's slices 1 to 5: the first sentence, on two VMs.
2. This plan's slice 7: the second sentence, narrowed, on three machines.
3. The scheduler's slices 1 and 2, then its slice 7; then this plan's slice 9: the third sentence, whole.
4. The scheduler's slices 5 and 8; then this plan's slice 8: the second sentence, whole.
5. This plan's slice 6, and the scheduler's slices 3, 4, 6 and 9 to 11.

The two plans run on different machines, so steps 1 and 2 can go beside the scheduler's first slices. They meet in `internal/controllers/instances.go`, `internal/kinds/seed.go` and `internal/nodeproto/schema.go`, and each takes one protocol version.

What it delays: the scheduler's measured rate of placements (its slice 3), which the second store waits for; a lost node's instances placed again; constraints, rollouts, jobs and devices; the three pieces on the store alone; and serverless Postgres, which the build plan puts before this piece. Memory image identity would then be built first for a guest with no volume, and its volume half, the part two spikes found hardest, would still be ahead.

## What an independent check should attack

1. **Two copies.** Cut the link, kill either hypervisor, and kill either agent at each event of a live move. Each tap's packet counts show whether both ran.
2. **A forged image.** Rewrite the manifest, its files and the node's own records together, and ask for it under the store's digest and under its own.
3. **A used or stale image.** Restore one twice; restore one taken at an earlier placement generation; restart the control plane between the report and the record.
4. **A kill at every step** of a checkpoint, a transfer and a restore, on both nodes. `audit` and a list of processes show what is left.
5. **The secret.** Search the node's disk, the transfer and the store for a value the guest holds.
6. **The plan's words.** A move the plan called live that paused for seconds; a sleep the plan did not announce.

## What this plan does not cover

- **Volumes of any class on a microVM instance,** and so the block map, the volume snapshot in the pause, flushes on a real workload's path, and a live move's volume handover.
- **Fork, scale to zero, the wake hold, and restore modes other than `copy`.**
- **Resize by hot-plug, devices, virtio-fs and Shared volumes, and the VM kind.**
- **The mesh.** Traffic between the two nodes is plain, on one link, for one test client.
- **Unlike CPUs and other hypervisor builds:** refused, not handled. No CPU profile, no restore across versions.
- **Encryption of an image at rest, fs-verity, and a key per tenant.**
- **Bare metal, guests above 2 GiB, Intel, and any figure that is not nested.**
- **A tenant's policy that requires the class, the class as a default, and trust tiers.**
- **CPU counts and vCPUs.** Every guest has one vCPU until the scheduler's `workload.cpu` exists.
- **Helpers, the per-tenant proxy and eBPF rules in a guest.**

## What would change the ADRs

No ADR is edited by this plan.

- **ADR 0013,** "The MicroVM class is built after the first build": it would say what is built, and add what the ADR does not decide today: "A MicroVM instance boots a guest kernel the release pins, on a read-only root image built from the OCI image and named by its content; what it writes to its root is held in its memory."
- **ADR 0013,** "Not measured: ... whether every flush a guest sends reaches the node, as Firecracker's were counted; and what Cloud Hypervisor reports for a failed snapshot or restore": slices 1, 3 and 4 answer both, nested.
- **ADR 0013,** "nothing read says a stored memory image restores under a later version": unchanged, and it gains the CPU: "nor on another CPU model; a move between unlike nodes is refused."
- **ADR 0019,** "The memory image digest. It is the digest of a manifest that names ... the snapshot by the digest of its block map": add "An instance with no volume has a manifest that says so."
- **ADR 0019,** "fences the losing side through the volume (its epoch or its DRBD role), never through the hypervisor's lock": add "An instance with no volume is fenced by its interface on the source node."
- **ADR 0019,** Open, Option C, "whether open connections survive that was not tested": slice 5's fallback step answers it for one client.
- **ADR 0023,** "The cluster network is IPv6-only and encrypted" and "is pushed to peers as a route": the test link departs from both, and the ADR would name it as a test bed only.
- **ADR 0003,** Open, "Which part of sleeping and waking is a decision": taken for declared sleeps and moves: each is a decision.
- **ADR 0014,** "It covers every copy of a tenant's state ... memory images": unchanged; not checked in the first build.
- **`docs/design.md`,** "Secrets in snapshots and forks. Recommended, not decided": one resume and the four discards are built; the key per image is not. And "eBPF with the MicroVM class": not with this piece.
- **`docs/build-plan.md`,** item 2: "KVM on bare metal is measured first" becomes a count under nesting, with bare metal still owed; and the piece no longer waits for serverless Postgres if it moves up.
- **`CONTEXT.md`:** a new term, **Checkpoint**, the act that writes a memory image (Avoid: snapshot, suspend, freeze); **Move** gains "with its memory, live or by checkpoint and restore".

## Not determined

- Whether Cloud Hypervisor v55.0 has every option the current documentation lists for a live move, and what it reports for a failed memory image or restore.
- Whether the pinned guest kernel has the overlay filesystem and vsock, and what a restore or a live move does to an open vsock.
- Whether `mkfs.ext4 -d` gives the same bytes on two nodes, and keeps owners and file capabilities.
- Whether a restore on a second VM of the same physical machine sees the same CPU flags.
- Whether a client's neighbour cache takes the destination's claim at once, and how the node's proxy answers behave with forwarding as the agent sets it.
- How long building a root image takes for a large OCI image, and the smallest memory a guest starts in.
- Whether an open TCP connection survives an absence of tens of seconds on the client stacks that matter.
- Whether admission lets `controller:instances` write a `move` and a `memory_image` in the decision that changes the instance. `internal/admission/decide.go` was not read to the end.
- Whether the three machines can share one L2 link where the VMs run.
