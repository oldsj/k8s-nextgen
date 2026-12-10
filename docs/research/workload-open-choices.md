# The open choices that block serverless Postgres and the MicroVM class

Compiled on 2026-12-09. [build-plan.md](../build-plan.md), "What comes after", names two pieces after the scheduler: serverless Postgres on the Sandbox class, and the MicroVM class. Both are blocked by choices the ADRs leave open. This note gives a recommendation for each such choice, so that the build can proceed on it, and says which choices block the first slice and which can wait.

It does not repeat what the project has already measured or read. The measurements are in [spike-sandbox-postgres.md](spike-sandbox-postgres.md) and [spike-microvm.md](spike-microvm.md). The earlier reading is in [evidence-audit.md](evidence-audit.md) (items 2, 4 and 5), [runtime-open-questions.md](runtime-open-questions.md) (section 1), [sandbox-passthrough.md](sandbox-passthrough.md), [isolation-without-kvm.md](isolation-without-kvm.md) and [neon.md](neon.md). What is new here was read for the open choices: gVisor's restore path in source, Firecracker's and Cloud Hypervisor's snapshot, versioning and live-migration documents as they stand today, how Neon, Fly, Knative and systemd hold a first connection, and the kernel's stated limits for dm-thin and NFQUEUE.

Sourcing: every source below was fetched on that date. Repository files were read at the commits named in their links (gVisor `16618a5`, Firecracker `cc139d8`, Cloud Hypervisor `ea35cd0`, Neon `fa50421`); kernel files and the Knative and systemd sources were read on their main branches. Each quotation was then matched by a script against the fetched text, with only line breaks and markup removed. Statements marked "Inference" are this note's reading, not something a source says. A number described as "computed" was worked out here from a quoted formula. Anything else is under "Not verified" at the end.

Nothing the project has measured ran on bare metal. Section 8 lists which recommendations rest on numbers from nested virtualization on one AMD machine or from an arm64 VM, and need a rerun.

## Summary

Ranked. The first three block the first slice of serverless Postgres.

1. **Which hold wakes a sleeping workload (ADR 0023): Option C, built as its NFQUEUE half first.** A port that already passes through a proxy is held by that proxy. Any other port, which includes Postgres, is held by the node agent, which queues the SYN and releases it when the instance listens, and then leaves the path. The first slice builds only the NFQUEUE half, because the per-tenant proxy does not exist yet. Blocks the first slice.
2. **Sleeping instances across a runsc upgrade (ADR 0013): Option A, they start cold.** gVisor compares the two build names as strings and refuses any difference, and it tags a release every week. Fly, which sleeps Firecracker guests, discards memory images on "system maintenance or updates" and tells users to "Always design for both resume and cold start paths." Option B as worded has no end for an instance that keeps sleeping and waking. Blocks the first slice, because the record of a memory image must hold the build that wrote it.
3. **Scale to zero on the Sandbox class by default (ADR 0013): Option A, on,** for a workload that declares something that can wake it. Both costs the ADR lists for it exist in the MicroVM class too, by the hypervisors' own documents. It does not block code, since a workload can set it either way, but the plan's wording depends on it.
4. **Three smaller choices no ADR lists as open, which the first slice still makes** (section 4): idle is counted from bytes, not from open connections; a segment that is not a SYN, sent to a sleeping instance, gets a reset; and the node agent refuses a new volume snapshot or branch before a thin pool fills, because dm-thin's own behavior at full is a 60 s stall and then write errors.
5. **Which hypervisor runs the MicroVM class (ADR 0013): this note's reading is Cloud Hypervisor, Option A, and the recommendation waits for the spike the build is about to run.** Since the project's microVM spike, Cloud Hypervisor has documented a restore mode that shares the page cache as Firecracker's does, a guarantee that a newer version accepts a live migration from the two before it, a way to cancel a move, and an event stream it aims to keep stable. Firecracker's documents say a memory image restores only on identical software and hardware, and its `drive_overrides` is still unreleased. Section 5 lists what the spike must measure. Blocks the MicroVM class.
6. **MicroVM as the default on cloud VMs (ADR 0013): Option A, provisionally.** It rests entirely on one machine's nested numbers. It does not block building the class, which the build can only run nested in any case. It can wait for bare metal.
7. **Can wait.** ADR 0019's three choices block replication, not either piece: the first slice uses a Portable volume with one copy. This note recommends only on the handover (Option C first, Option B as the aim, never Option A) and has no new evidence on the two witness choices. ADR 0023's other five choices, ADR 0013's tunnel device, and the open choices in ADRs 0024 and 0027 are on neither path. ADR 0006 has no open choice.

## 1. Which hold wakes a sleeping workload

**The choice, as [ADR 0023](../adr/0023-networking.md) words it.** "Which hold wakes a sleeping workload. Forced: not eBPF." Option A: "an NFQUEUE hold of the SYN by the node agent. Cost: a netfilter queue in front of every sleeping workload, and SYNs are dropped while no agent reads the queue." Option B: "the tenant's proxy accepts the connection and relays it. Cost: every byte of a woken L4 connection passes through the proxy for its life, and the tenant's proxy has to run wherever such connections are held, not only where the tenant serves HTTP." Option C: "the proxy for ports that already go through it, NFQUEUE for the rest. Cost: two wake paths to build and test."

**What the project already knows.** On one node the two holds differed by about 5 ms, and a dropped SYN cost 1.04 s ([spike-sandbox-postgres.md](spike-sandbox-postgres.md), Q4). Every shipped system the audit found that wakes without a delay the client sees is a proxy or a listening socket on the node ([evidence-audit.md](evidence-audit.md), item 2).

**What was read for this note.**

- **Neon holds in a proxy that it runs anyway.** Its proxy asks the control plane to wake the compute and retries. The defaults are in source: waking is `"num_retries=8,base_retry_wait_duration=100ms,retry_wait_exponent_base=1.6"`, commented "Total delay for 8 retries with 100ms base delay and 1.6 backoff factor is about 7s", and connecting to the woken compute is `"num_retries=5,base_retry_wait_duration=200ms,retry_wait_exponent_base=2"`, "about 6s" ([config.rs](https://github.com/neondatabase/neon/blob/fa504217c61bbcaf5c512d75830564541f917f8f/proxy/src/config.rs); the loop is in [wake_compute.rs](https://github.com/neondatabase/neon/blob/fa504217c61bbcaf5c512d75830564541f917f8f/proxy/src/proxy/wake_compute.rs)). What Neon publishes for the wake itself: "When you connect to an idle compute, Neon automatically activates it. Activation generally takes a few hundred milliseconds" ([compute lifecycle](https://neon.com/docs/introduction/compute-lifecycle)), and the same figure "not counting other factors that can add to latencies such as the physical distance between your application and database or startup times of other services that participate in your connection process" ([connection latency](https://neon.com/docs/connect/connection-latency)). It gives no percentiles, and its advice to users is to "Increase your connection timeout".
- **Fly holds in its edge proxy.** "When a request arrives and no Machine is running, Fly Proxy starts a stopped Machine and routes the request to it. A cold start takes about 2 seconds or more for common apps", and "Resuming a suspended Machine takes a few hundred milliseconds" ([autostop and autostart](https://fly.io/docs/launch/autostop-autostart/)). No method or percentile is given.
- **Knative's holder leaves the path once an instance exists.** Its networking object controls "the switch between having the activator as a buffer on the data path (for example when scaled to zero) or routing to the application instances directly (when scaled above zero)" ([SYSTEM.md](https://github.com/knative/serving/blob/main/docs/scaling/SYSTEM.md)). It can leave because it holds requests, not connections.
- **systemd never enters the path.** With `Accept=no`, "all listening sockets themselves are passed to the started service unit" ([systemd.socket](https://www.freedesktop.org/software/systemd/man/latest/systemd.socket.html)). The kernel holds the waiting connections: `Backlog=` "Specifies the number of connections to queue that have not been accepted yet", capped by a sysctl that "typically defaults to 4096". Where the service cannot take a socket, systemd's own answer is a relay: `systemd-socket-proxyd` "is a generic socket-activated network socket forwarder proxy daemon for IPv4, IPv6 and UNIX stream sockets" ([systemd-socket-proxyd](https://www.freedesktop.org/software/systemd/man/latest/systemd-socket-proxyd.html)). No latency figure is published for either.
- **What NFQUEUE does when nobody reads it.** "If there is no userspace application listening to that queue, then all packets will be dropped", and "You can also enable the bypass option which will skip the enqueue of the packet to userspace if no application is listening to the queue" ([nftables wiki](https://wiki.nftables.org/wiki-nftables/index.php/Queueing_to_userspace)). A queue's default length is 1,024 packets: `#define NFQNL_QMAX_DEFAULT 1024` ([nfnetlink_queue.c](https://github.com/torvalds/linux/blob/master/net/netfilter/nfnetlink_queue.c)).

Inference: the systems that keep their holder in the path for a connection's life (Neon, Fly) are the ones with a proxy in that path for other reasons: sign-in, routing, TLS. Where there is no such proxy, the waker gets out of the way (Knative above zero, systemd always). That is Option C's rule.

**A limit of the project's own measurement.** The spike's NFQUEUE rule sat on the output hook of the client's own kernel, with client and instance on one node. With a 1.5 s restore it counted no SYN retransmit. Inference: that is an effect of where the hold sat. Linux skips a retransmit while its earlier copy of the packet is still queued on the same machine: "we can detect if a prior transmit of a packet is still in a qdisc or driver queue. In this case, there is very little point doing a retransmit" ([tcp_output.c](https://github.com/torvalds/linux/blob/master/net/ipv4/tcp_output.c), `skb_still_in_host_queue`). A caller on another node has no such knowledge. It retransmits its SYN after 1 s, and the hold on the instance's node then sees two SYNs for one connection. The hold therefore has to expect duplicates, and no run has shown that case.

**Recommendation: Option C, with only its NFQUEUE half in the first slice.**

- A port that already passes through a proxy is held there: an `http` or `grpc` port with L7 on, in the tenant's proxy, and a route, at the gateway. The proxy accepts the connection and waits. This half is built when the per-tenant proxy is.
- Any other port is held by the node agent on the instance's node. An nftables rule on the forward path sends a SYN for a sleeping instance to a queue. The agent starts one wake per instance however many SYNs wait, and releases them when the instance listens. Nothing relays the connection afterwards.
- The queue has no bypass. With bypass, a SYN would reach a namespace with no listener while the agent is down, and the client would be refused, as the spike's "none" row was. Without it the SYN is dropped, and the client's own retransmit tries again a second later.
- The node wakes an instance it holds without asking the control plane, and reports it afterwards. [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) already allows this for a node that holds the volume's current epoch and the paired memory image.
- A held connection has a budget, the 5 s the design already proposes ([design.md](../design.md), "A budget for held connections"). Past it the agent drops the SYN and records why.

**Limits and costs.**

- Two wake paths in the end. The first slice has one.
- While the agent is down or restarting, every wake waits at least the client's retransmit: 1 s on Linux and Apple systems, 3 s on Windows ([evidence-audit.md](evidence-audit.md), item 2).
- A queue holds 1,024 packets by default, and a full queue drops. A burst of first connections above that falls back to retransmits.
- UDP is not covered. Holding a first datagram stays open, as the ADR says.
- The hold was measured only with the client on the instance's own node, on one amd64 node that is itself a VM. A caller on another node, a caller across the mesh, and a guest behind a tap are untested.

**What would overturn it.** A forward-path hold that fails for a caller on another node or for a MicroVM instance's tap: those ports would then be held by a relay (Option B for them). Or a relay measured at no cost that matters for a long-lived Postgres connection, for example spliced in the kernel: one path would then be simpler than two.

## 2. What happens to sleeping instances when runsc is upgraded on a node

**The choice, as [ADR 0013](../adr/0013-isolation-classes.md) words it.** "Forced: a memory image restores only under the runsc build that wrote it. Option A: they cold-start. Cost: they lose their memory, and the first wake after each upgrade takes as long as a start. Option B: the node keeps the previous runsc build until no image needs it. Cost: two builds per node to track and patch, and a security fix reaches a sleeping instance only when it next starts cold."

**Evidence.**

- **The rule is an exact string comparison, in source.** `if checkpointVersion != currentVersion {` returns "runsc version does not match across checkpoint restore, checkpoint: %v current: %v" ([controller.go](https://github.com/google/gvisor/blob/16618a5856c9dd1b208240fb84a5aae27e6ab630/runsc/boot/controller.go)). The spike saw that error in both directions. gVisor's checkpoint and restore guide does not state the rule at all ([guide](https://github.com/google/gvisor/blob/16618a5856c9dd1b208240fb84a5aae27e6ab630/g3doc/user_guide/checkpoint_restore.md)). What it does state for moving an image between machines is a CPU check: "gVisor verifies that the target host machine possesses all the CPU features enabled on the machine where the checkpoint snapshot was created."
- **gVisor tags a release every week.** The repository's tags on the day of reading ran from `release-20261005.0` to `release-20261207.2`: ten dated releases in ten weeks, and four point releases among them ([tags](https://github.com/google/gvisor/tags)). Its install guide says "For production use, the latest release is recommended" ([install.md](https://github.com/google/gvisor/blob/16618a5856c9dd1b208240fb84a5aae27e6ab630/g3doc/user_guide/install.md)).
- **Fly takes Option A for Firecracker guests.** "Snapshots aren’t guaranteed to persist. Cold starts may happen if:", and the list includes "The machine is migrated to a different host" and "We perform system maintenance or updates". Its advice: "Always design for both resume and cold start paths." ([suspend and resume](https://fly.io/docs/reference/suspend-resume/)).
- **The MicroVM class has the same limit.** Firecracker: "Snapshots must be resumed on an software and hardware configuration which is identical to what they were generated on" ([snapshot-support.md](https://github.com/firecracker-microvm/firecracker/blob/cc139d86ca393bedd57760e34ee97fa281a5ecae/docs/snapshotting/snapshot-support.md)), and its state format "does not allow backwards compatible changes in the state, so essentially every change in the microVM state description will result in bump of the format's `MAJOR` version" ([versioning.md](https://github.com/firecracker-microvm/firecracker/blob/cc139d86ca393bedd57760e34ee97fa281a5ecae/docs/snapshotting/versioning.md)). Cloud Hypervisor is the one runtime of the three with a guarantee across versions, and it is worded for live migration, not for a stored image (section 5).

Inference: Option B has no natural end. An instance woken under the previous build writes its next memory image with that build. An instance that sleeps and wakes every few minutes therefore stays on the old build for as long as it lives, and "until no image needs it" does not arrive. Bounding it needs a further rule, such as one last wake under the old build followed by a stop in place of a sleep.

Inference: a start after a discarded image is safe for the volume. The paired volume snapshot is the volume's current state, because nothing writes a sleeping instance's volume. Postgres starts on it by crash recovery, which is the disk-only branch the spike ran: 3.6 s to the first answer, and 7.3 s under load, in an arm64 VM.

**Recommendation: Option A, with four rules.**

- The record of a memory image holds the build that wrote it. [CONTEXT.md](../../CONTEXT.md) already defines a memory image as one that "restores only under the runtime build that wrote it".
- The agent compares builds before it tries a restore. A wake never begins with a restore that is bound to fail.
- When a node's build changes, the agent discards the images it holds and releases the volume snapshots paired with them. They pin space in the thin pool.
- The plan says, for every workload with scale to zero on, that a wake may be a start: what is only in memory is lost, as in a crash.

**Limits and costs.**

- Each node upgrade turns the next wake of every sleeping instance on that node into a start. For Postgres that is seconds, inside the held-connection budget in the one run that measured it.
- How often this happens is the project's choice, not gVisor's: a managed node image carries one runsc build per release of the platform. A self-managed node that follows gVisor's weekly releases pays it weekly.
- Software that keeps state only in memory and takes minutes to rebuild it should not sleep. The plan can say so and cannot detect it.

**What would overturn it.** gVisor accepting an image from an earlier build. Or starts measured on real hardware that exceed the held-connection budget for common workloads, on nodes upgraded often: the bounded form of Option B above would then be worth its second build.

## 3. Whether scale to zero is on by default for the Sandbox class

**The choice, as [ADR 0013](../adr/0013-isolation-classes.md) words it.** "Forced: on one node, a Sandbox wake took 83 to 128 ms from the page cache and about 0.4 s from disk. Option A: on by default, as on the MicroVM class. Cost: an instance's open connections reset each time it sleeps, and after a runsc upgrade its next wake is a cold start. Option B: off by default. Cost: idle Sandbox instances keep their memory, though a wake took well under a second." [design.md](../design.md) gives the present rule its reason: "Scale to zero is the default where it is invisible."

**Evidence.**

- **Sleep is not invisible in the MicroVM class either.** Firecracker: "It is also not guaranteed that the state of the network connections survives the process", and "Guest network connectivity is not guaranteed to be preserved after resume" ([snapshot-support.md](https://github.com/firecracker-microvm/firecracker/blob/cc139d86ca393bedd57760e34ee97fa281a5ecae/docs/snapshotting/snapshot-support.md)). Fly, on the same hypervisor: "On resume, the machine thinks its network connections are still live. External systems (databases, APIs) may disagree", and "TCP connections may survive if the remote side keeps them open" ([suspend and resume](https://fly.io/docs/reference/suspend-resume/)).
- **gVisor's behavior is the more definite one.** With the node's network stack: "Sockets that were connected at checkpoint time return `ECONNRESET`, and `epoll_wait` on them returns `EPOLLERR | EPOLLHUP` immediately. Applications must reconnect after restore." Listening sockets "are re-created during restore and keep accepting new connections" ([guide](https://github.com/google/gvisor/blob/16618a5856c9dd1b208240fb84a5aae27e6ab630/g3doc/user_guide/checkpoint_restore.md)). Inference: an application told at once that a socket is dead is better off than one that believes in a connection its peer has dropped.
- **The model for the demonstration resets connections on every sleep, by default.** Neon: "By default, Neon scales a compute to zero after 5 minutes of inactivity" ([connection latency](https://neon.com/docs/connect/connection-latency)). "Only the truly inactive connections are closed after the defined period of inactivity", and "When connections are closed due to a compute being suspended, anything that exists within a session context is forgotten and must be recreated before being used again" ([compute lifecycle](https://neon.com/docs/introduction/compute-lifecycle)).
- **The second cost is shared too.** Section 2: a memory image is tied to the software that wrote it in all three runtimes.
- **The wake times are of one order.** Sandbox: 83 to 128 ms from the page cache and about 0.4 s from disk. MicroVM, nested: 0.23 s and 0.36 s. Published: "a few hundred milliseconds" for Neon and for a suspended Fly Machine.

**Recommendation: Option A.** Scale to zero is on by default in the Sandbox class under the same rule as the MicroVM class, with the narrowing [runtime-open-questions.md](runtime-open-questions.md) already recommends: only for a workload that declares something that can wake it. The design's reason changes with it. Scale to zero is the default where a wake takes well under a second and the plan states what a sleep does: connections open at the sleep are gone at the wake, the clock jumps, and a wake may be a start.

**Limits and costs.**

- Every Sandbox workload that declares a port and sets nothing will sleep after its idle time. The home trial's workloads are all in the Sandbox class, so this changes each of them unless it says otherwise.
- An application that does not reconnect on `ECONNRESET` breaks at its first wake. The plan can say so and cannot detect it.
- The numbers are from one amd64 node that is itself a VM, with two image sizes, 45 MB and 480 MB, no memory limit and no volume snapshot in the path.

**What would overturn it.** A wake from disk above a second at common image sizes on a real node. Or common software that fails after a reset of its idle sockets, found by turning it on in the home trial. Or a rule that the two classes must differ by default for a reason not yet stated.

## 4. Three choices the first slice makes that no ADR lists as open

They are small, and each is forced by a source read for this note.

**Idle is counted from bytes, not from open connections.** [design.md](../design.md) says an idle workload "has no inbound connections". A Postgres with a client's connection pool attached then never sleeps. Neon closes such connections: "Only the truly inactive connections are closed". Recommendation: a workload is idle when no connection of its instance, in either direction, has carried payload for the whole idle time, counted on the node at the instance's interface. A TCP keepalive carries no payload and does not count. Cost: Neon looks inside Postgres and "treats an \"idle-in-transaction\" connection as active to avoid breaking application logic that involves long-running transactions"; the node cannot see a transaction. A client that holds a transaction open and silent for the whole idle time loses it at the sleep. Nothing committed is lost. A workload that must avoid this holds itself awake, through the hold [runtime-open-questions.md](runtime-open-questions.md) recommends, and for Postgres a helper in the instance can do it. The first slice states the limit and builds no helper.

**A segment that is not a SYN, sent to a sleeping instance, gets a reset.** A client whose connection was open at the sleep sends on it later. If the node dropped that segment the client would wait out its own retransmits. Recommendation: the node answers with a TCP reset, as [ADR 0023](../adr/0023-networking.md) already does for an address a node no longer holds. The client reconnects, and its SYN is the wake. Inference; no source read here describes this case.

**The node agent refuses a new volume snapshot or branch before a thin pool fills.** The kernel's document for dm-thin ([thin-provisioning](https://docs.kernel.org/admin-guide/device-mapper/thin-provisioning.html), read as its source on the main branch) states these limits:

- **Full of data.** "If data space is exhausted the pool will either error or queue IO according to the configuration". "The default is to queue the IO until more space is added or the 'no_space_timeout' expires", and that "defaults to 60 seconds". After it, in LVM's words, "the queued writes will return an error to the caller, e.g. the file system. This can result in file system damage that requires repair" ([lvmthin(7)](https://man7.org/linux/man-pages/man7/lvmthin.7.html)).
- **Full of metadata.** "If metadata space is exhausted or a metadata operation fails: the pool will error IO until the pool is taken offline and repair is performed".
- **Metadata size.** "we suggest you calculate the number of bytes to use in the metadata device as 48 * $data_dev_size / $data_block_size", more for "large numbers of snapshots which are recording large amounts of change", and "The largest size supported is 16GiB". Computed: at the 64 KiB chunks ADR 0019 chose, a 1 TiB pool needs about 0.8 GiB of metadata by that formula, and 16 GiB of metadata covers about 21 TiB of data.
- **Chunk size is fixed for a pool's life.** "$data_block_size cannot be changed after the thin-pool is created."
- **A snapshot of a device in use needs a suspend, and the kernel does not check.** "If the origin device that you wish to snapshot is active, you must suspend it before creating the snapshot to avoid corruption. This is NOT enforced at the moment, so please be careful!"
- **Volumes per pool.** A device's identifier is "an arbitrary unique 24-bit identifier chosen by the caller": about 16.7 million volumes, snapshots and branches together.

Recommendation: the agent sizes metadata when it creates a pool, by the kernel's formula with room for snapshots. It keeps the kernel's default at full. It refuses a new snapshot, branch or sleep above a stated share of data or of metadata, with the pool's own diagnosis, since each sleeping instance pins one volume snapshot and each branch another. It suspends a thin device before it snapshots it, inside the pause in which the memory image is taken. Cost: a node near its limit refuses a branch, or keeps an idle instance awake, when the kernel would have let it try.

## 5. Which hypervisor runs the MicroVM class

Since this section was written the spike has run ([spike-memory-image-identity.md](spike-memory-image-identity.md)) and [ADR 0013](../adr/0013-isolation-classes.md) decides Cloud Hypervisor. The section is kept as it was read on the day.

**The choice, as [ADR 0013](../adr/0013-isolation-classes.md) words it.** "Forced: only Cloud Hypervisor migrates live or changes vCPUs; Firecracker restores faster, and its default drive mode ignores guest flushes, so its drives need `Writeback`." Option A: Cloud Hypervisor, at the cost of slower restores, a failed migration that "resumes the source and reports success", and a handover on DRBD volumes that needs a dual-primary window or a patch. Option B: Firecracker, at the cost of no live moves, no vCPU resize, and a fork that must present its clone at the original path "until a release ships its `drive_overrides`". Option C: both, chosen per workload.

**The recommendation waits for a spike.** The build is about to run one hypervisor driven as the node agent would drive it, with a memory image taken in the same pause as a volume snapshot. What follows is a reading of the sources. It is not a recommendation to build on until that spike hands back.

**What the documents say today, side by side.** Cloud Hypervisor's latest release is v55.0, of 19 November 2026, and Firecracker's is v1.18.0, of 9 November 2026.

| | Cloud Hypervisor | Firecracker |
|---|---|---|
| Where a memory image restores | No rule stated for a stored image. For a live migration: "Starting with `v54`, Cloud Hypervisor guarantees migration compatibility from the previous two versions (\"n-2\")", and "Backward migrations, such as `v54 -> v52`, are **not** supported" | "Snapshots must be resumed on an software and hardware configuration which is identical to what they were generated on"; across kernels of the node it is "considered unstable" |
| Unlike CPUs | "reliable usage in a **heterogeneous fleet** need the use of a matching **CPU profile**, which are available since `v55`" | "Snapshots are not compatible across CPU architectures and even across CPU models of the same architecture" |
| Restore without copying memory first | `ondemand`, through userfaultfd. `copyonwrite`: "guest RAM is created by mapping the snapshot memory file copy-on-write", "so many VMs restored from the same snapshot share it". The default is the eager `copy` | The `File` backend maps the memory file privately, at "the cost of having to keep the guest memory file around for the entire lifetime of the resumed microVM" |
| Pointing a restore at another volume path | The image's `config.json` "is stored in a human readable format so that it could be modified between the snapshot and restore phases" | `drive_overrides` on `PUT /snapshot/load`, listed under "Unreleased" in the changelog |
| Smaller images after the first | A delta of a guest restored copy-on-write "writes only the guest pages that changed since the restore" | "Diff snapshots are still in developer preview" |
| A guest's flush | Not read; the spike measures it | The default mode is `Unsafe`, in which "the device will not advertise the VirtIO `flush` feature to the guest driver"; the project measured it as no `fsync` on the node |
| Live move | Pre-copy, with `downtime_ms` that "Defaults to `300ms`", a `timeout_strategy` that "Defaults to `cancel`", `vm.cancel-migration`, and a post-copy mode marked "experimental" | None |
| Learning an outcome | An event monitor "intended as machine readable text format for management software to learn about the state of the VMM or the outcome of certain actions"; "We aim to keep the events stable, so that management software can rely on them" | The API's replies; no event stream was found in the documents read |
| Telling a guest it was cloned | A VM Generation ID device: "The device is always present and needs no configuration" | A VMGenID device, with a stated limit for images taken early in boot |

Sources: Cloud Hypervisor's [snapshot_restore.md](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/ea35cd031602b69364a605dfa7299560f8e8ff5d/docs/snapshot_restore.md), [live_migration.md](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/ea35cd031602b69364a605dfa7299560f8e8ff5d/docs/live_migration.md), [event-monitor.md](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/ea35cd031602b69364a605dfa7299560f8e8ff5d/docs/event-monitor.md) and [release-notes.md](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/ea35cd031602b69364a605dfa7299560f8e8ff5d/release-notes.md); Firecracker's [snapshot-support.md](https://github.com/firecracker-microvm/firecracker/blob/cc139d86ca393bedd57760e34ee97fa281a5ecae/docs/snapshotting/snapshot-support.md), [versioning.md](https://github.com/firecracker-microvm/firecracker/blob/cc139d86ca393bedd57760e34ee97fa281a5ecae/docs/snapshotting/versioning.md), [block-caching.md](https://github.com/firecracker-microvm/firecracker/blob/cc139d86ca393bedd57760e34ee97fa281a5ecae/docs/api_requests/block-caching.md) and [CHANGELOG.md](https://github.com/firecracker-microvm/firecracker/blob/cc139d86ca393bedd57760e34ee97fa281a5ecae/CHANGELOG.md).

Four more facts bear on the choice.

- **Cloud Hypervisor's own document states the project's memory image rule.** For an image taken while the source is kept: "its live disk content diverges from the memory captured in the snapshot", so "you should copy the disk images while the VM is still paused, and restore the daemon's snapshot against those copies. Otherwise, you might end up in an undefined state leading to possible bugs" (snapshot_restore.md). It states the rule and leaves the check to the caller, as [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) found.
- **It can hand a memory image to another process without writing a file.** An offload daemon "can transform the payload on the fly (encrypt, compress, stream to object storage, etc.) without ever touching local disk", at the price that "Every guest memory region must use shared memory (`shared=on`) or hugepage backing." The design recommends that each memory image be encrypted with a key of its own; this is where that would attach.
- **The failed-move defect is still open.** Issue [#9208](https://github.com/cloud-hypervisor/cloud-hypervisor/issues/9208) was open on the day of reading: "If the OK response does not reach the source, the source treats the migration as failed and resumes the VM too", and "The source also resumes without its disk locks." The move events now include `vm.migration-finished` and `vm.migration-failed`. The event list has no failure event for a snapshot or a restore.
- **Fly's advice bounds what a Firecracker image is used for in production.** Suspend is for a Machine with "≤ 2 GB memory (For larger memory sizes, suspend is discouraged due to increased suspend times)" ([suspend and resume](https://fly.io/docs/reference/suspend-resume/)). Firecracker's own guidance for the cache mode it defaults to is "recommended for use cases with ephemeral storage, such as serverless environments". Inference: both describe a hypervisor aimed at instances without durable volumes, which is not this design's default workload.

**This note's reading: Cloud Hypervisor, Option A.** The sources strengthen what the microVM spike recommended. The two things Firecracker led on were a faster restore and a restore that shares the page cache. Cloud Hypervisor now documents a mode for the second, added in v54, and the spike timed only its `copy` and `ondemand` modes, so the first is no longer a measured gap. Cloud Hypervisor is the only one of the two with any stated compatibility across its own versions, with a way to cancel a move, and with events meant for the program that drives it. Firecracker would add to the two limits the ADR already lists a third: by its own documents a memory image cannot outlive an upgrade of Firecracker, of the node's kernel, or a change of CPU model.

**Its limits and costs.**

- Cloud Hypervisor moves fast: three feature releases and two releases of fixes between July and November 2026, v55.0 with a "Security Fixes" section. The project tracks it as it tracks gVisor.
- Its guarantee across versions is for live migration. Nothing read says a stored image restores under a later version, so section 2's rule applies to it until shown otherwise.
- Its device model is larger than Firecracker's (Inference; no count was made).
- Every number the project has for either hypervisor is from nested virtualization on one AMD machine.

**What the spike must measure to settle it.**

1. **The pause.** With Postgres under write load: the client-seen gap for pause, memory image, thin-device suspend, volume snapshot and resume, and how it splits between those steps. At 1 GiB and at one larger size, with the image synced to the drive.
2. **The pairing.** A restore onto the paired volume snapshot passes every check the earlier spikes used. A restore onto an older or a newer state of the volume is refused by the driver, and the note says where the identity is stored and where it is checked.
3. **A fork.** Whether a restore can be pointed at a clone of the volume by editing `config.json`, or needs the clone presented at the original path.
4. **Restore to first answer** in `copy`, `ondemand` and `copyonwrite` modes, with the image in the page cache and with it read from the drive. `copyonwrite` has not been timed.
5. **Driving it from events.** Whether pause, snapshot, restore and resume, and their failures, can be told from the event monitor and the API's replies alone. In particular what a failed snapshot (a full drive) and a failed restore report, since no failure event is listed for either.
6. **Flushes.** Whether 200 commits in the guest make 200 flushes reach the thin device, as the Firecracker `Writeback` test counted.
7. **The hold.** Whether a SYN queued on the node's forward path is held and released for a guest behind a tap, as section 1 needs.
8. **What a sleeping instance costs the node.** The size of its memory image on the drive, and the memory charged to a restored instance in each mode.

**What would overturn the reading.** A driver that cannot tell a failed snapshot or restore from a good one without reading logs. Guest flushes that do not reach the device. A restore in every mode that, read from the drive, takes more than a second at 1 GiB, with live moves put off: Firecracker's restore would then weigh more. Or live moves dropped from the design.

## 6. Whether MicroVM is the default on cloud VMs

**The choice, as [ADR 0013](../adr/0013-isolation-classes.md) words it.** "Forced: on a cloud VM it runs nested, which cost about a third of commit-bound throughput (rough) and 15 to 20% of random memory access on one AMD machine; gVisor on the same node lost 39 to 54% of read-only and 35 to 40% of read-write throughput. Option A: the default wherever available. Cost: the nested costs above, measured on one machine only; Intel and other outer hypervisors are untested. Option B: the default only on bare metal, with Sandbox on cloud VMs unless a tenant's policy requires MicroVM."

**Evidence.** Nothing new was read. The evidence is the project's own: the figures in the choice, and one more that cuts the other way, that starting processes took seven times as long in a nested guest as on the node ([spike-sandbox-postgres.md](spike-sandbox-postgres.md)). [The origin](../origin.md) names "Snapshot-able microVMs as the default workload unit".

**Recommendation: Option A, provisionally, and it can wait.** On the one node measured, a nested MicroVM cost Postgres less than gVisor did, and it gives each instance its own kernel. The choice does not block building the class: the build has only nested KVM to run on, and the default matters only on a node that offers both classes.

**Limits and costs.** It rests entirely on nested virtualization on one AMD machine, under one outer hypervisor, with rough commit figures. A workload that starts many processes may do worse in a nested guest than under gVisor; gVisor's own cost for that was not measured.

**What would overturn it.** A nested cost on Intel, or under a large cloud's hypervisor, well above the one measured. Or a class of common workloads, such as builds, that runs slower in a nested guest than in the Sandbox class.

## 7. Choices that can wait

**[ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md)'s three choices block replication, not these pieces.** The first slice of serverless Postgres uses a Portable volume with one copy: no DRBD, no witness and no peer. The MicroVM class is built before replication, so its first slice has no replicated volume and no live move to hand a volume over in.

- **How a live move hands a single-primary DRBD volume to Cloud Hypervisor's destination.** Recommendation: Option C first, a move that is a memory image, a handover and a restore. It reuses memory image identity and the wake path, and needs nothing new from DRBD or from Cloud Hypervisor. Option B, the upstream change, is the aim: the origin asks for moves that do not disrupt. Upstream already tracks a neighbouring item, taking the disk locks again when a move fails at its last step (issue #9208), which is not the change Option B needs. Never Option A: the project's own runs ended with both copies primary every time, and its model has no counterpart for two primaries. Cost of Option C: the pause is the time to write, copy and restore the guest's memory, and whether open connections survive it was not tested. This rests on the project's earlier evidence; the only new fact is that the upstream issue is still open.
- **Whether, with a witness, the holder may run degraded without the control plane, and whether a holder may keep writing with no peer at all.** No recommendation. Nothing new was read, and neither is on the path of the two pieces.

**[ADR 0013](../adr/0013-isolation-classes.md), which class provides a tunnel device, and the same choice in ADR 0023.** Not on either path. It is settled by the experiment the build plan already names, a WireGuard client in a sandbox.

**[ADR 0023](../adr/0023-networking.md)'s other four choices.** How an IPv4 alias is translated, IPv4-only listeners, IPv6 egress with a delegated prefix, and how long a cut-off node keeps a stale address mapping: none is on either path. Postgres listens on IPv6. Holding a first UDP datagram stays open and is not needed.

**[ADR 0024](../adr/0024-mesh-transport.md).** Its three choices concern the mesh between nodes. The first slice wakes an instance from its own node. A wake from another node needs the mesh, which is a later piece.

**[ADR 0027](../adr/0027-admission-and-idempotent-requests.md).** One of its choices touches a wake: whether quota is charged when declared objects are admitted. Inference: if it is, a sleeping instance keeps its quota and a wake is never refused for quota; if it is not, a wake can be refused when another workload has grown into the room. The first build only meters, so this waits until quota is built, and it is one more reason for charging at admission.

**[ADR 0006](../adr/0006-volume-classes.md).** No open choice. Its one bearing is already stated there: a workload with a Shared volume cannot be forked, and its memory image does not cover that volume.

## 8. What rests on numbers that need a rerun

Nothing was measured on bare metal. The build plan already gates the demonstration on a rerun on an amd64 machine with its own NVMe drive.

| Recommendation | Rests on | From | Rerun |
|---|---|---|---|
| The hold (section 1) | The two holds within 5 ms of each other; a dropped SYN costs 1.04 s | One amd64 node that is itself a VM, client and instance on that node | With the client on another machine, and across the mesh once it exists |
| Sleepers start cold (section 2) | A start by crash recovery in 3.6 s, 7.3 s under load | An arm64 VM on a laptop | On the amd64 machine with NVMe |
| Sandbox default (section 3) | Wakes of 83 to 128 ms from the page cache, about 0.4 s from disk | The same amd64 node, two image sizes, no volume snapshot in the path | On a real node, with the volume snapshot in the path and a memory limit set |
| Thin pool rules (section 4) | Documented limits only; the copy-on-write cost after a snapshot (10 to 40% of the earlier write rate) | An arm64 VM on a laptop | On NVMe, as the build plan says |
| The hypervisor reading (section 5) | Restore, snapshot and live-move times for both hypervisors | Nested virtualization on one AMD machine | The spike first, nested; then KVM on bare metal |
| MicroVM default on cloud VMs (section 6) | Nested MicroVM against gVisor for Postgres | Nested virtualization on one AMD machine | On Intel and under one large cloud's hypervisor, when there is a machine to rent |

The recommendations in sections 1 to 4 would survive slower numbers by a wide margin: a wake of 0.4 s has more than half a second before a client's first retransmit. The two in sections 5 and 6 would not, and say so.

## What this means for the ADRs

Proposed wording only. This note edits no ADR.

**[ADR 0023](../adr/0023-networking.md).**

- Part 2, replace the sentence that begins "The first connection to a sleeping workload is held, not dropped, until the instance has resumed" with: "The first connection to a sleeping workload is held, not dropped, until the instance has resumed. A port that already passes through a proxy, an `http` or `grpc` port with L7 on or a route at the gateway, is held by that proxy, which accepts the connection and waits. Any other port is held by the node agent on the instance's node: a rule on the forward path sends the SYN to a queue (NFQUEUE), the agent starts one wake for the instance however many SYNs wait, and it releases them when the instance listens. Nothing relays the connection afterwards. The queue has no bypass, so while no agent reads it a SYN is dropped and the client's retransmit tries again. A segment that is not a SYN, sent to a sleeping instance, is answered with a reset. The node wakes an instance it holds without asking the control plane. An eBPF program cannot hold a packet."
- Consequences, add: "Only the node agent's hold is built with serverless Postgres; the proxy's arrives with the per-tenant proxy. The hold was measured with the client on the instance's own node. A caller on another node retransmits its SYN after a second, so the hold expects two SYNs for one connection; that case, and a guest behind a tap, have not been run. A queue holds 1,024 packets by default and drops beyond that."
- Open, replace "Which hold wakes a sleeping workload" with: "**Holding a first UDP datagram while a workload wakes.** The waker must keep the datagram until the instance can read it. systemd does this by passing the listening socket itself to the service, and no proxy that holds UDP for a sleeping service was found ([research/sandbox-passthrough.md](../research/sandbox-passthrough.md), section 5)." The two sentences on who may wake a workload move to part 2.

**[ADR 0013](../adr/0013-isolation-classes.md).**

- Consequences, in the bullet that begins "The Sandbox class can snapshot, clone and scale to zero", replace "An image from another runsc build is refused, so upgrading runsc on a node turns its sleeping instances into cold starts." with: "A memory image records the runsc build that wrote it, and runsc refuses any other. When a node's build changes, the node agent discards the memory images it holds and the volume snapshots paired with them, and each sleeping instance's next wake is a start on its volume as it stands. No earlier build is kept on a node. The plan says, for every workload with scale to zero on, that a wake may be a start."
- Consequences, add: "Scale to zero is on by default in both classes, for a workload that declares something that can wake it. Neither class makes a sleep invisible: under gVisor a socket connected at the sleep returns a reset at the wake, and Firecracker's and Fly's documents say a guest's connections may not survive. The plan says so."
- Open, remove "Whether scale to zero is on by default for the Sandbox class" and "What happens to sleeping instances when runsc is upgraded on a node".
- Open, "Which hypervisor runs the MicroVM class": no change until the spike hands back. Two facts can be added now. To Option A: "Since v54 it accepts a live migration from its two previous versions, and since v55 it has CPU profiles for unlike machines; its issue on a lost final reply was still open on 9 December 2026." To Option B: "By its own documents a memory image restores only on identical software and hardware, and `drive_overrides` was still unreleased on 9 December 2026, with v1.18.0 the latest release."
- Open, "Whether MicroVM is the default on cloud VMs": keep, and add "Research recommends Option A, provisionally; the choice does not block building the class ([research/workload-open-choices.md](../research/workload-open-choices.md), section 6)."

**[ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md).**

- "A memory image belongs to one volume state", add: "The record of a memory image also holds the runtime build that wrote it. The node agent suspends a thin device before it snapshots it, inside the same pause; the kernel asks for this and does not enforce it."
- Consequences, the bullet that begins "A thin pool that runs out of space stops every Portable volume on its node", add: "dm-thin queues writes to a full pool for 60 s by default and then fails them, and a pool whose metadata fills fails every write until it is taken offline and repaired. The node agent therefore sizes metadata when it creates a pool (the kernel's limit is 16 GiB, about 21 TiB of data at 64 KiB chunks by the kernel's own formula) and refuses a new snapshot, branch or sleep above a stated share of data or metadata. A pool's chunk size cannot be changed after it is made."
- Open, "How a live move hands a single-primary DRBD volume to Cloud Hypervisor's destination", add: "Research recommends Option C first and Option B as the aim ([research/workload-open-choices.md](../research/workload-open-choices.md), section 7)."

**ADRs [0006](../adr/0006-volume-classes.md), [0024](../adr/0024-mesh-transport.md) and [0027](../adr/0027-admission-and-idempotent-requests.md).** No change.

**[design.md](../design.md), which ADR 0013's open choice points at.**

- Autoscaling: "Scale to zero is the default where it is invisible. It is on for every Container workload on the MicroVM class, whatever its priority class. It is off by default on the Sandbox class, where each sleep resets the instance's open connections and the first wake after a gVisor upgrade is a cold start, and for VMs, which should not suspend by surprise." becomes "Scale to zero is the default where a wake takes well under a second. It is on for every Container workload, in either isolation class and whatever its priority class, that declares something that can wake it. It is off by default for VMs, which should not suspend by surprise. A sleep is not invisible: connections open at the sleep are gone at the wake, the clock jumps, and a wake after the node's runtime was upgraded is a start."
- The idle rule: "has no inbound connections" becomes "has no connection, inbound or outbound, that carried payload". Add: "The node cannot see a transaction, so a client that holds one open and silent for the whole idle time loses it at the sleep."
- Open questions: remove "Scale to zero on the Sandbox class", "Sleeping instances across a gVisor upgrade" and "Which hold wakes a sleeping workload", leaving the UDP hold.

**[build-plan.md](../build-plan.md), "What comes after".**

- Item 1, replace "The wake hold, scale to zero and the L4 wake path, blocked by ADR 0023's choice of hold and ADR 0013's choices on the Sandbox default and on sleeping instances across a runsc upgrade." with "The wake hold, scale to zero and the L4 wake path: the node agent's NFQUEUE hold, with idle counted from payload bytes, and a memory image discarded when the node's runsc build changes."
- Item 2, "blocked by ADR 0013's choices of hypervisor and of the default on cloud VMs" becomes "blocked by ADR 0013's choice of hypervisor, which waits for the hypervisor spike; the default on cloud VMs is taken as MicroVM for now".

## Not verified

- **The hold from another node.** That a remote caller's retransmitted SYN reaches the hold as a second packet is inferred from the kernel's source, not run. So is the claim that the spike's count of no retransmits came from holding on the client's own kernel.
- **A reset for a segment sent to a sleeping instance.** Recommended by analogy with ADR 0023's rule for a moved address. No source was found that describes it, and it was not run.
- **gVisor's own network stack across a restore.** The guide's sentences on connected sockets are under `--network=host`. What a connected TCP socket in gVisor's own stack does after a restore was not read.
- **Whether a suspend of a thin device also writes out a mounted filesystem's unwritten pages.** The fork in [spike-sandbox-postgres.md](spike-sandbox-postgres.md) passed its checks with the sandbox stopped; the manual for `dmsetup` was not read here.
- **Whether a stored Cloud Hypervisor image restores under a later version.** The n-2 guarantee is worded for live migration. The snapshot document says nothing either way.
- **How Cloud Hypervisor treats a guest's flush**, and what its events report for a failed snapshot or restore. Both are left to the spike.
- **Firecracker without live migration or a shared filesystem.** Taken from the project's earlier notes, not read again.
- **Neon's proxy as a whole.** Two files were read, the wake loop and its retry defaults. That the proxy stays in the path for a connection's life is an inference from what kind of proxy it is.
- **Percentiles for any published wake.** Neon and Fly both say "a few hundred milliseconds" and give no method. Knative and systemd publish no figure.
- **gVisor's release cadence beyond ten weeks**, and whether a point release changes the build name that is compared. The spike saw `release-20261130.0` and `release-20261207.0` refuse each other; two point releases of one date were not tried.
- **The count of Cloud Hypervisor's releases** is from its releases list for July to November 2026 only. The relative size of the two hypervisors' device models was not counted.
- **Not covered, for time.** Intel and cloud nested-virtualization costs (section 6 has no new reading). The two witness choices in ADR 0019. Whether a workload in gVisor can be told from inside that it was restored: the guide describes `/proc/gvisor/checkpoint` for this, which would serve a forked Postgres that must take a new timeline, and it was not tried.
