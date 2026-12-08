# Four questions at the edge between the control plane and its nodes

Compiled on 2026-12-08. [The design sketch](../design.md) lists four open questions where the control plane meets its nodes and the machines under them: the internal protocol between the control plane and node agents, the interface a machine provider implements, how the agent on a self-managed node is upgraded and rolled back, and whether IPv6-only inside the cluster works for real software. This note studies how existing systems answer each from primary sources, then recommends what this design should do, naming the section or ADR sentence to change and the cost. Terms follow [CONTEXT.md](../../CONTEXT.md) when speaking of this design; each system is described in its own terms.

Tonight's other notes cover nearby ground, and this one does not repeat them: [k8s-lessons.md](k8s-lessons.md) has Kubernetes' node heartbeat redesign (KEP-589) and the cost of list and watch filtering; [state-model-prior-art.md](state-model-prior-art.md) has Nomad's blocking queries and its batching of allocation updates into the Raft log; [runtime-open-questions.md](runtime-open-questions.md) has Nomad's `disconnect` block and what happens to jobs on a lost node; [store-evolution.md](store-evolution.md) has the recovery generation and what a node agent does after a store restore; [networking.md](networking.md) section 2.6 has the EKS egress model, DNS64's cost and GitHub's missing AAAA records; [evidence-audit.md](evidence-audit.md) has the mesh throughput figures.

Sourcing: a plain link was opened on that date and the claim was checked against its text. Where source code was read, the link points at the file at the commit read. A link marked "(search)" was not opened; the claim rests on what the search result showed for that page. Statements marked "Inference" are this note's reading, not something a source says. Anything else is under "Not verified" at the end of each section.

## Summary

(Written last.)

## 1. The internal protocol between the control plane and node agents

### What the design and the prototype say now

The open question reads: "The public API is HTTP with JSON. The protocol between the control plane and its own node agents has both ends under this project's control, and could be a binary streaming protocol." Other sections already constrain it:

- Nodes can be anywhere, behind NAT and on links that drop, and keep running when cut off (design.md, Clusters and When the control plane is unreachable). A Spot or Intermittent node that disappears is away, not failed (ADR 0014).
- The control plane "supports nodes one version behind" (design.md, The control plane itself; ADR 0020).
- "Every observation names its execution. A report carries the instance's placement generation, the node's session and a sequence number", and raw observations "are held by the leader, re-reported by nodes after a leader change" ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)).

The tracer-bullet prototype ([spike-tracer-bullet.md](spike-tracer-bullet.md), protocol in `experiments/tracer-bullet/PROTOCOL.md`) used JSON over HTTP/1.1 with three calls, all dialled by the agent: a session open (`POST /v1/node/register`, with a random session ID made at agent start), a long poll for the node's complete desired set (`GET /v1/node/assignments?since=<version>`, where the version is the highest log index of any instance row on that node), and reports (`POST /v1/node/reports`, each with a per-session sequence number, sent on every change and every 5 s with the full set the agent holds). It had to add an `unknown_node` answer after a control-plane restart, to which the agent opens the same session again. Its break attempts found that sessions had no order, so an old session could make itself current again, and that evidence was not matched to the node the instance was placed on.

(Evidence and recommendation follow.)

## 2. The machine provider interface

### What the design says now

"A machine provider (a cloud API, bare metal through PXE and a BMC, or Wake-on-LAN for machines at home) is a controller module. Node count can reach zero workers. A machine that is powered off stays an object, so the autoscaler can turn idle hardware off to save power and wake it when demand returns." The provider "declares the machine types and zones it may use, whether spot machines are allowed, and a maximum count and spend", and "Node provisioning starts when the scheduler decides to add instances, not after pods have failed to schedule" (design.md, Autoscaling). "Provisioned machines get the credential from the machine provider when they are created, tied to the machine object the scheduler already made" (design.md, Nodes). A machine "exists before it joins the cluster and while it is powered off" (CONTEXT.md). The open question: "What is the interface a machine provider implements?"

(Evidence and recommendation follow.)

## 3. Upgrading the agent on a self-managed node

### What the design says now

"Managed nodes get a new agent with their image. Self-managed nodes need an upgrade path for the agent binary, designed before the first release because it is the first upgrade that will ever run" (design.md, The control plane itself). ADR 0020: the control plane "supports agents one version behind", finalize is refused "while any reachable node is on that list", and a node that rejoins "upgrades before it receives work. A node that cannot upgrade is retired and adopted again." ADR 0018: "Node images and artifacts are signed with ECDSA P-384 for now." The prototype's agent ran each sandbox under a small supervisor that outlives the agent, and a restarted agent adopted its running containers without restarting them (spike-tracer-bullet.md, break attempt 8).

(Evidence and recommendation follow.)

## 4. IPv6-only inside: what breaks

### What the design says now

Each instance has its own IPv6 address on the cluster network. "Each instance also gets a node-local IPv4 address, which its node SNATs for traffic to the internet and to private IPv4 networks. NAT64 is used only on nodes with no IPv4 at all." "Software that can speak only IPv4 to another workload gets a node-local IPv4 alias for that declared dependency, translated by the node" (design.md, Networking and identity; ADR 0023 item 7). The Risks section already says: "Software that must accept IPv4 connections from other workloads, or that carries addresses inside its own protocol, may still break." The open question: "Are per-instance IPv4 egress and per-dependency IPv4 aliases enough for real-world software, or does some software need IPv4 between workloads?"

(Evidence and recommendation follow.)

## Every sentence to change

(Collected at the end.)
