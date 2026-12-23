---
status: proposed
---

# Nodes are managed or self-managed, and each has a trust tier and a lifecycle

The design wants a tightly integrated node operating system, but writing one from nothing would consume the project, and on real hardware a kernel is only part of the work: firmware, device handling, networking and each platform's boot process are normally done by a distribution. Laptops, spot machines and machines whose operators have root all join as nodes too, and no choice of transport or credential limits a node with root to less than the workloads placed on it ([research/networking.md](../research/networking.md), section 3).

## Decision

A node runs in one of two modes. A **managed** node boots the official image, a kernel plus the node agent as its only userland, which supports a short named list of hardware starting with virtual machines, where the hardware is uniform and simple. A **self-managed** node runs the same agent as a binary on a stock Linux the operator maintains, with immutability and upgrades left to them.

What is placed on which node is the real control, so it is stated as a property of each node and a rule in each tenant's policy:

- **Trust tier**: **Attested** (the managed image, with a TPM-backed identity and proof of what it booted), **Managed** (the managed image, no TPM), **Self-managed** (the operator has root) or **Personal device** (a laptop or desktop). A node's mode is one input to its tier.
- **Lifecycle**: **Stable**, **Spot** (may be reclaimed at any time) or **Intermittent** (comes and goes, like a laptop that sleeps). Spot is not a trust level: a spot machine in AWS is Managed or Attested with a Spot lifecycle, and a laptop is a Personal device with an Intermittent lifecycle.
- **A tenant's placement policy states a minimum tier.** The cluster's default minimum is set when it is created, from the tier of the nodes it starts with, ignoring personal devices, so a homelab of self-managed machines works without configuration. Adding nodes never lowers it. Personal devices run only tenants that explicitly allow them, typically a development tenant.

### Where a workload is placed

- **Where a workload goes.** Of the nodes that have room for it and can give what it asks for, the one with the most room, the first by name among equals. No tier is weighed yet: whoever holds a node receives what is placed on it, its secrets included. A pinned volume, once fixed on a node, fixes there every workload that mounts it: a first placement, a placement after `node remove` and a restart for a new revision each go to that node, or wait for it while it has no session. Two pinned volumes fixed on two nodes are refused at admission (R0306).
- **A node is never given more than it has.** A node reports its memory, what it keeps for itself and its own programs, and the room in its volume group and on its disk. The control plane stores that as a decision about the node, `node_facts`, written when a value changes in kind or by more than 5%, not at each report.
  - An instance is charged its declared memory and 72 MiB: 64 that its sandbox may take beside it, and 8 for its supervisor and its secrets. The charge is worked out when it is placed and kept in the placement, so a later release with another figure changes nothing that is placed ([ADR 0013](0013-isolation-classes.md)). A tenant's quota counts what is declared, so many small instances take more of a node than the quota shows: 104 MiB for one that declares 32.
  - A placement that would pass what is left is refused in its own admission turn, as stale (D0101), so two placements decided at once cannot both take the last room.
  - When no node fits, the workload waits with a diagnosis (R0120) that gives what it asks and what no node delivers. What each node has free is left out, since its tenant reads the diagnosis and other tenants' workloads make that figure; an operator reads it in the view of the nodes.
  - A node's object may set `memory_overcommit`, from 1.0, the default, to 2.0; the plan that raises it says what a full node then does.
  - The view of a node prints declared, used and peak memory and the limit side by side, so a declaration that is too large is easy to see. Used and peak hold the sandbox's part too, so they are read against the limit.
  - Cost: a machine holds fewer services whose declarations are too large. 26 services that declared 11.3 GiB and used 4.4 GiB ran together on 8 GiB in the first build, which weighs no node's size; here the same set needs an overcommit of about 1.8, or truer declarations.
  - A new pinned volume is fixed on a node by the decision that places the first workload which mounts it, and that node's volume group must have the room for its declared size, less what is fixed there already; a node with no volume group is given none. From then on the workload is placed on that node and no other.

### How a node proves who it is

The link itself, its messages and its versions are [ADR 0033](0033-the-node-link.md).

- **A node's key is a P-384 key** ([ADR 0018](0018-p384-and-ml-kem-1024-crypto-baseline.md)) made on the node, which never leaves it. Every session proves it: the node's first message signs a fixed text, the connection's TLS exporter and the message itself. The control plane checks the proof against its own end's exporter, never one the node sends, so a message relayed from one TLS connection to another is refused, even through a relay that holds a trusted certificate.
- **A join file binds one key to one node, once.** An admin of the root adds the node and gets the file: the control plane's address, its authority's pin, the node's name and a secret that ends after an hour. The secret is sent once, to a server already checked. After that the file opens nothing: another key with it is refused, and so is a file past its time. Nothing of a file is kept in the store. Cost: whoever steals a file before the machine has used it can join first.
- **One answer for whoever is not admitted,** whatever the cause; the control plane's own log says which.
- **A second machine under a node's name waits.** Its session is refused while the node's current one is live, and says for how long. Letting the newcomer take over at once would run two copies until the old agent learned, up to 20 s in the prototype, with fencing covering only their Portable volumes ([research/spike-tracer-bullet.md](../research/spike-tracer-bullet.md); [ADR 0019](0019-portable-volumes-fencing-and-replication.md)), and would need a limit on takeovers.

### The one port

**A node's session and the API run only over TLS 1.3, on loopback too.** The key exchange is the baseline's hybrid alone, and the chain is P-384 signed with ECDSA and SHA-384 ([ADR 0018](0018-p384-and-ml-kem-1024-crypto-baseline.md)).

- The control plane's certificate chains to the cluster authority, whose key is derived from the secrets root key ([ADR 0029](0029-secrets.md)). A node and a client pin the authority, `sha384:` and the hash of its public key, and check one fixed name, never the address they dialed. One whose control plane does not chain to its pin sends nothing, so nothing an impostor says reaches it.
- The certificate has a fresh key at each start, held in memory, lives 7 days and is renewed in process, with no revocation. Its start is the authority's own, not the hour it was made, so a machine whose clock is behind can still connect ([ADR 0018](0018-p384-and-ml-kem-1024-crypto-baseline.md)).
- **Whoever has proved nothing costs little and shuts no one out.** A handshake, a node's first message and a request's head each have 10 s, and a connection to the API may say nothing for 75 s. 256 may shake hands at once, 32 from one address; 64 nodes may be unproven, 32 from one address; and 256 connections to the API may be open, 64 from one address. With no place left, the one that has been silent longest is sent away.
- With a second node, the port serves the whole API at the machine's address to any holder of a token who can reach it.
- **A node taken over by root** reaches on another node only what its own instances' declared calls and routes name, and reads everything placed on it.

### How a node ends

- **A node that has joined is removed, not deleted.** A node that never joined is deleted as any object is; the delete of one that has joined is refused, since it would leave the node's session, facts and key behind.
- **`node remove` ends all three,** and everything that concerns a node finds it by its identity and never by its name, so nothing of a removed node passes to the next one of its name. It is refused while a gateway refers to the node (A0105), changing nothing then. Removal is an update to the node's session record, not a deletion: it retires the node's object, and ends the open session with an order to stop everything.
- **The agent then stops its instances, deletes its key and exits.** One that was away hears it when it returns and proves its key. The node's instances wait with no node, then are placed again, keeping their identity and address, but for those with a volume there.
- With a new join file the machine joins again with a new key, under a new node object with a new identity.
- **A restore asks the person restoring whether each recorded node is lost or kept.** A lost node is locked out: its record ends at the restore, and the restored store refuses its key and every join file made before the restore, so a machine joins under the name only with a file made afterwards and a new key. The lock-out fails closed: a file that cannot be told from one older than the restore is refused. A lost node keeps its node object, so a gateway that refers to it stays resolved. A kept node keeps its key: a restored control plane has the same authority, derived from the same root key, so its agent reconnects with its pin unchanged, and another agent waits the full grace. Restore prints no claim it has not made true.

### What the agent does on a machine

- **On a self-managed node the agent changes the machine it runs on.** It guards IPv6 forwarding as it guards IPv4: it writes a marker, loads a rule that forwards only to and from instances, then turns the setting on, and turns it off when the node has nothing left and the marker says it turned it on. Forwarding is needed even on one node, because a call between two instances enters on the caller's interface and leaves on the callee's. It also adds its own nftables tables and an interface holding the node's address in the cluster prefix ([ADR 0023](0023-networking.md)), and makes a cgroup for each execution with swap off ([ADR 0013](0013-isolation-classes.md)). Links that learned their route from the network keep it.
- **On a self-managed node, systemd is packaging only.** Its units start the agent's binary at boot and restart it, and run the drain at shutdown, and the agent asks nothing else of systemd. Instances are run by the project's own supervisor processes, which outlive the agent; the agent's unit is set so that stopping it leaves them running, and the agent takes them back when it starts. No supervisor gets a systemd scope, and nothing in the agent calls a systemd interface. The reason is one code path for both node modes: in the managed image the agent is the whole userland and there is no systemd. This departs from the research's recommendation of a transient scope or delegated slice per supervisor and a watcher in its own transient unit ([research/node-edge-open-questions.md](../research/node-edge-open-questions.md), section 3). Cost: the agent does its own supervision, restarts and upgrade switching on every node. On stock Linux it makes its own cgroups beside systemd's, under a subtree that its unit has delegated to it.
- **A machine shutdown stops each instance within its stop grace.** `ng-agent drain` sends every running execution on the node the stop signal of its image, waits each one's stop grace and then kills it, and refuses while a live agent or another drain holds the node's lock. Since stopping the agent leaves instances running, the drain is a unit of its own, ordered after the agent's and before the network and the volumes go, and runs at shutdown only. Once all have ended it unmounts the node's volumes and takes away its network, so taking a node off a machine runs the same drain. The agent's unit asks for it, so each start of the agent arms it again, and a restart or an upgrade of the agent drains nothing. At a shutdown the drain moves nothing: the instances stay placed and are started again after the boot. Costs: a shutdown takes up to the longest stop grace in use longer; a drain unit stopped by hand beside a running agent leaves the next shutdown undrained until the agent's next start; and a drain without a reboot counts one failure for each workload. In the managed image, which has no systemd, the agent would drain at shutdown itself; that is not designed further.
- **The agent never follows a path a tenant's data controls.** Every file it touches inside a volume's filesystem is resolved beneath that directory by the kernel (`openat2`), and it works on the opened file, never on a path. An image's files are never on the node at all ([ADR 0013](0013-isolation-classes.md)). Cost: a kernel older than Linux 5.6 is refused, with no fallback.

## Who can reach what

| Attacker | What it can reach | What limits it |
|---|---|---|
| Passive or active on the underlay | Nothing in the clear. Between Managed and Attested nodes, recorded traffic stays confidential if either Curve25519 or the hybrid P-384 + ML-KEM-1024 exchange holds. On other nodes the exchange runs by default, but traffic can flow before it completes, under Curve25519 alone, and whether it can be turned off there is open ([ADR 0024](0024-mesh-transport.md)) | Mesh encryption and the post-quantum preshared key |
| Malicious tenant workload, no escape | Only its declared dependencies and declared external destinations. It cannot forge a source address: its node drops anything from its interface that does not carry its own address, and the receiving node checks the address against the instances placed on the sending node | Sandbox or microVM isolation, declared dependencies, the sending node's check by interface and the receiver's check ([ADR 0023](0023-networking.md)). Hardware side channels are covered only by dedicated machines |
| Malicious tenant through the API | The control plane's own resources, through the code and queries a tenant may submit: kinds, CEL, SQL, derivations and WASM controller modules | Control-plane quota ([ADR 0022](0022-control-plane-quota-and-authorization.md)): CEL cost limits, WASM fuel, query budgets, and the tenant filter on every query. Tenant SQL runs in worker processes outside the control plane, under operating-system limits. Whether tenant controllers and derivations run out of process too is open |
| Root on a node (a self-managed operator, or an escape from a sandbox) | Every instance placed on that node: its plaintext, its volumes, the credentials issued for it, and its address. It learns only the peers those placements need. Fencing is no defense against it: no write carries an epoch, so root can force the copy of a volume held there writable, and DRBD accepts it ([ADR 0019](0019-portable-volumes-fencing-and-replication.md)) | Placement policy's minimum tier. A node can obtain addresses and credentials only for instances placed on it. A node is given the content of a declared file only for an instance placed on it; asking for another digest gets an error and no bytes. Need-to-know peering |
| Root on the node an instance has just left | The moved instance's address, until every peer has the new route | Routes are pushed only to the nodes that hold one, so few must update |
| Stolen or compromised laptop | What root on a node can reach, limited to tenants that allow Personal devices. Cached peer endpoints and public keys | No offline secret cache, because it is not Attested. Being a mesh node grants nothing at the gateway. Removing the node from its peers' tables revokes it |
| Compromised control plane | Everything: it issues identities and decides placements | Nothing in this design. A separate cluster is the boundary |

## Considered Options

- **An image with systemd underneath and the agent as its only service.** Rejected as the target shape: "nothing else runs here" would be a property of what is in the image, not of the architecture. Its tooling remains the fallback if supporting a hardware platform in the one-process image becomes too costly.
- **Lean on systemd on stock Linux**: a transient scope for each supervisor, and agent upgrades driven by systemd units, as the research recommends ([research/node-edge-open-questions.md](../research/node-edge-open-questions.md), section 3). Not taken: less code on a self-managed node, but a second behavior to keep beside the managed image's, which has no systemd.
- **Talos as the base.** Rejected: two APIs, two certificate authorities and two configuration stores per node, against one store and one API.
- **Managed only.** Rejected: hardware outside the list could not join at all.
- **A node's room weighed by nobody**. Rejected: under pressure the node thrashes or the kernel kills whatever it chooses, its agent included, and nobody is told why. **A figure that follows the node's free memory.** Rejected: it moves as the page cache grows, so placement would chase it.
- **All nodes equal.** Rejected: a laptop or a self-managed machine would receive any tenant's workloads, and a tenant could not tell where its plaintext lives.
- **Spot as a tier between Managed and Self-managed.** Rejected: whether a machine may leave and who controls its software are different questions, and folding them together puts cloud spot machines beside laptops.
- **A fixed default minimum of Managed.** Rejected: a homelab of self-managed machines would run nothing until someone changed the setting.
- **Personal devices allowed by default.** Rejected: a laptop is the node most likely to be lost, and a tenant that has not thought about it should not find its workloads there.

## Consequences

- Kernel builds, firmware and hardware handling for every platform on the supported list are this project's work for as long as the platform stays on it.
- Guarantees that depend on the image (immutability, atomic upgrade, verified boot) hold only on managed nodes, so policy has to be able to require them. Two modes exist to test, though both run the same agent.
- Attested is proven by the TPM when a machine is admitted. The other tiers are declared when it is admitted, by the provisioning machine provider or by the person who approves the claim. A node can always be treated as a lower tier than it qualifies for, and it cannot raise its own tier.
- The offline secret cache is held only on Attested nodes.
- Placement policy states a minimum tier per tenant, inherited down the tenant tree. It covers every copy of a tenant's state, not only its running instances: volume replicas, memory images, forks and the gateway that terminates its traffic. Whether a node is bare metal or a virtual machine is a separate fact the node reports, and policy can require bare metal independently of the tier.
- Spot and Intermittent nodes receive only work that opts in. A node away under either lifecycle is away, not failed.
- GPU nodes start as self-managed, so a tenant that needs GPUs before the managed image supports them must accept the Self-managed tier.
- **The control plane orders each node's sessions,** and the order survives a control-plane restart, so a replaced session cannot open again and have its reports count. A session's number holds the recovery generation, the term its control plane led in, and a count ([ADR 0033](0033-the-node-link.md)).

## Open

- **What stops a clone that runs alone.** Forced: two agents from a cloned machine or a copied state directory carry the same key. A second live agent process is refused while the first has its session, and an agent refuses a state directory made on another machine. A clone that runs alone, with the original switched off, is not told apart, and cloned disks often keep the machine ID; the live connection wins even when it is the clone, and the operator then removes the node. Option A: a ratchet, a new secret in each welcome that the agent stores and shows next time. Cost: a field in the welcome and the hello, a protocol version, a durable write per session, and a crash between receiving and storing the secret locks the true node out until it is removed. Option B: nothing until attested nodes. Cost: below the Attested tier a lone clone runs as the node.
- **When a known node may bring a new key.** Option A: with a join file made after the recorded key was last heard, held in memory. Cost: after a control-plane restart, a file made before it is refused for a new key. Option B: a key changes only through removal. Cost: a machine that is reinstalled with its volumes intact must first be removed, which gives them up. Option C: last heard is kept in the store with the node's session record. Cost: a write more for each session. Taken: option B. A joined node gets no second file (P0528), so a machine that is installed again is removed first and added again.

## Not built yet

A self-managed node joins by its file, proves its key, reports its facts and is given work by its room, on the one port above. Not built:

- **The managed image, trust tiers, lifecycles and placement policy.** Every node is weighed alike.
- **`node remove`:** its route is declared, and the command and the delete of a joined node are refused (P0525) ([rewrite/PLAN.md](../../rewrite/PLAN.md), B11b).
- **The agent's refusal of a state directory made on another machine.** A copied one is stopped only by the session of the first.
- **Work on a second node and the path between nodes** (M3), R0306 with them.
- **A restore,** and what it asks of each node.
- **Claiming a machine that shows up by itself,** the TPM's identity, attestation and the offline secret cache.
