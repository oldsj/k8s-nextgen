# A second node

The first build has run several fake nodes since stage 2 and exactly one real node at a time. This plan decides the smallest honest second real node and how it is shown. The outcome, in one sentence (decision 1):

> One command on a second machine joins it to the cluster. A page placed there is served through the gateway on the first machine, over a path between the two that is encrypted and authenticated. A tenant's network rule holds between the machines as it does on one. When the second machine is switched off, the page answers again from the first within 90 seconds, and nobody types anything.

It is planned at commit `4663769`, release 10, node protocol version 14. No code was written or run for it. Every "exists" below was read from the code at that commit; nothing was started on any machine. Paths are under `experiments/first-build` unless they start with `docs/`.

It answers the first two questions in [intent.md](../../../docs/intent.md) for the second machine: is it still easy, and is it safe with nothing set. Where they pull apart it takes the safe side and counts the step.

**What a second node does not give.** The control plane, the store and the one gateway stay on the first machine. When the first machine stops, nothing answers, with one node or with two. What covers the loss of the first machine is [lose-the-machine.md](lose-the-machine.md): backups that leave the machine and a fresh store on another one. This plan does not change that, and every page that describes it says so.

Sizes are **S** (one build and one check) and **M** (two of those). Every size is a guess. Codes in square brackets are placeholders: [release-11.md](release-11.md) allots them.

## What a second real node has today, and what it lacks

| | Has, in the code | Lacks |
|---|---|---|
| **Enrolment** | `nextgen token add --file F --node NAME --out FILE --server URL --authority PIN` writes a credential file holding the server, the authority's pin and the node's token (`internal/cli/cli.go`). The agent takes a credential file as `--token-file` and reads only the token from it (`cmd/nextgen/token_flag.go`). The control plane serves TLS 1.3 beyond loopback with `--listen-tls IP:PORT`, and its leaf is checked by the pin and a fixed name, so any address works (`cmd/nextgen/server_tls.go`, `internal/authority`). The node key is made on the node and proved in every session; a second key under a recorded name needs a newer token (S0111, `internal/session/serve.go`). A fake node in a namespace joined this way (`scripts/node-link.sh`, step 5). | No real second machine has joined. `scripts/home-trial/install.sh` fixes the TLS listener at loopback and has no flag for it. Both install scripts always install the server, the agent and the gateway: there is no form for a machine that runs only the agent. The agent does not read the server or the pin from the file. A node's token never expires (`token add` refuses `--expires` with `--node`) and enrols any key until one is recorded. No claim by a short code. |
| **Placement** | A workload has one instance. It goes to the placeable node with the smallest name: `in.placeableFor(isolation)[0]` (`internal/controllers/instances.go`). A removed node's instances are placed again on the next placeable node. | Nothing is weighed, so with `node-1` and `node-2` everything goes to `node-1`. [scheduler.md](scheduler.md) is planned and not built. A node whose session expired keeps its instances in the store for ever: no controller decides anything until a person runs `node remove` ([what-if.md](what-if.md), answer 3). The Hello carries no memory, architecture or whether the node takes volumes. |
| **The path from an instance on node 2 to the gateway on node 1** | Addresses are ready for it: the cluster's /48, a node's address in subnet 0 and an instance's in subnet 1 come from identities, not from the node (`internal/netaddr`), and the Welcome tells each node the prefix and its own address. A route's backend is sent to the gateway's node whatever node its instance is on (`internal/view/read.go`, `route`). | There is no path. A node has a route only to its own instances' /128s (`internal/agent/netns`). The gateway reads a backend's readiness from its own node's inventory, so a backend elsewhere is never ready (`internal/agent/agent/gateway.go`). The forward chain accepts a packet only between two of this node's own instance interfaces and drops everything else to or from one (`internal/agent/netns/rules.go`). The design asks for an encrypted mesh between nodes on WireGuard ([ADR 0023](../../../docs/adr/0023-networking.md), [ADR 0024](../../../docs/adr/0024-mesh-transport.md)); none of it is built, and nothing between nodes is encrypted or authenticated because nothing passes. |
| **A tenant's network rule across nodes** | On one node, shown on a real one: two tenants' instances reach each other only by a declared call, and a call is written only inside a tenant ([two-tenants.md](two-tenants.md), N1). A call to an instance on another node is refused on the caller's node, on purpose: "the callee's own check cannot be made here" (`netns.Flow`). So the default is deny. | A declared call across nodes does not pass either. `scripts/two-tenants.sh` lists `net.othernode` (`outside` naming another node's address) as "not read: one node only in this plan". The callee's node is not told who its callers on other nodes are. |
| **Volumes** | Pinned, fixed on a node at first placement (`volume_node`). A workload whose volume is fixed on a node waits for that node and is placed nowhere else; after `node remove` it is held with R0111 until `volume replace --empty`. | Placement does not know which node has a volume group. A volume does not move. While its node is only silent, no diagnosis says so. |
| **The control plane** | One server, one store, on the first machine. A lost machine is brought back as a fresh store on another machine from its backup, its kept key and its saved declarations ([lose-the-machine.md](lose-the-machine.md)). | A second node does not make the control plane survive the first machine, and this plan does not try. A second control-plane member is left to the rewrite ([build-plan.md](../../../docs/build-plan.md), Direction). |
| **Secrets on the node session** | A secret's value is read from the provider as the session sends it, only to the node its instance is placed on, over TLS 1.3 with the pin and the key's proof. A capture of a fake node's link held no token and no value (`node-link.sh`, 5.3). | Not shown on a second real machine. Once an instance can be placed on either node, a secret reaches whichever node holds it, and the plan does not say which nodes that may be. |
| **What-if and diagnoses for a silent node** | `nextgen what-if node NAME silent\|rebooted` answers from the controllers' own functions, shown on one real node and on fake ones. | With one real node the question was about the node the control plane sits beside. For a silent node the true answer today is "nothing is decided", and no diagnosis opens: a person is not told that a node is away. |

## Decisions

Each is the planner's, and every one is new: for the owner to overturn in one line.

### 1. What counts as "a second node". **New: for the owner to overturn. Design.**

- **A. Join, place, reach, and be replaced when lost** (the sentence at the top). One instance for each workload, as today. The second node is room, and a place a page moves from when its machine stops.
- **B. A, with a workload that declares two instances, one on each node, and a gateway that sends to both.** This is what a person means by "it survives a machine". It needs `workload.instances`, an instance name other than `<workload>/0`, every reader of `view.InstanceOf`, backends as a set, and a rollout over two: slices 1 to 5 and 9 of [scheduler.md](scheduler.md). It also survives only the second machine, since the gateway is on the first.
- **C. Join only.** The second machine enrols and runs what needs no route and no call from elsewhere. Small, and not honest: a page placed there cannot be served.

**Recommended: A.** It is the least that makes the second machine useful and its loss boring. Cost: between the machine stopping and the page answering again there is an outage of up to the stated time, and B's "no outage at all" stays with the scheduler plan. The 90 seconds is a session's expiry (30 s after the node was last heard, `internal/timing`), one decision, and a start from a cached image; a pull is on top and is printed apart.

**To overturn:** "two instances" moves scheduler.md's slices 1 and 5 in front of this plan.

### 2. How the second machine joins: one file, two commands. **New: for the owner to overturn. Design. Departs from design.md, Nodes.**

- **A. A credential file made on the first machine.** `sudo ./nextgen/install node node-2` on the first machine writes `node-2.cred` in the current folder, mode 0600, given to the person who ran sudo, as `token add --out` already does. The person copies it to the second machine beside the bundle and runs `sudo ./nextgen/install --join node-2.cred` there. The second machine gets the agent and the drain unit and nothing else: no server, no gateway, no store, no owner's token.
- **B. A claim, as the design says** ("the machine shows a short code, and someone with the right role approves the claim"). The second machine is given the cluster's address and pin, shows a code, and `sudo nextgen node admit CODE` on the first admits it, like `sign-in admit`. Nothing secret is copied. It needs a route on the control plane that a machine with no credential may call, a claim object in the seed, its limits against anyone who can reach the port, and an agent that waits to be admitted.
- **C. Today's pieces by hand:** `token add --node`, the pin, the address, three values into an environment file. No new code, six values to copy, and a token that never expires.

**Recommended: A.** Nearly all of it exists. What the file is:

- **One file, four facts and one secret:** the control plane's address, the authority's pin, the node's name, the cluster's architecture, and the node's token. Install prints where the file is and never the token.
- **What it lets its holder do:** enrol one machine as that node, once. The first key that enrols with it is recorded, and after that the file opens nothing without that machine's node key (S0111, built). Whoever enrols receives what is placed on that node, the secrets of its instances included.
- **For how long:** one hour for the first enrolment (`--expires` on a node's token, meaning "enrol by"). Unused after the hour it is refused, and the first machine makes another. Once a key is recorded the hour no longer matters: the node's sessions go on by key and token, as today.
- **What asking for it changes on the first machine,** and nothing before: the control plane's TLS listener moves from loopback to the machine's address (one restart of the server; the agent reconnects and no instance stops), and install adds the package that holds `wg`. A first cluster that never asks for a second node listens on loopback only, as now.

Cost: a file with a secret is copied between machines by the person, and the design's rule ("a short-lived, single-use credential") is met by an hour and a key binding, not by a claim. A claim (B) is the design's answer and is listed, not built. The glossary's "Claim" stays unbuilt; the file is a credential file, not a "join token".

**To overturn:** "claim it" replaces slice J's file with B, at about M more and one seed kind.

### 3. The path between nodes: kernel WireGuard between the two agents, keys published through the control plane. **New: for the owner to overturn. Design. Departs from ADR 0024 and from build-plan.md, Direction.**

- **A. One WireGuard device on each node, a peer for each node its placements need.** Each agent makes a WireGuard key on its node, beside the node key, and says its public half and its endpoint in its Hello. The control plane records them and sends each node its peers: the other node's key, endpoint and node address, and the /128 of each instance there that this node has a reason to reach or be reached by. WireGuard accepts a packet from a peer only when its source is one of those addresses, which is the design's check, "the receiving node checks it against the instances placed on the sending node". No preshared key.
- **B. A, with the preshared key taken from a TLS 1.3 exporter between the two agents** (the option ADR 0024 leaves open). Each agent listens, each proves its node key, and the pair rotates. One more listener on every node and a protocol between agents.
- **C. ADR 0024's own three-message exchange.** Not built anywhere, the project's own cryptography, and its prototype had seven faults. Not in a prototype that will be rewritten.
- **D. No path: a gateway on each node, serving only that node's instances.** It keeps build-plan.md as written ("the mesh and mutual TLS" are left to a rewrite). A route's workload must then sit on its gateway's node, a call never crosses, and a page whose machine stops has no gateway to answer at. It is two islands with one control plane.
- **E. Plain routes over the underlay.** Refused: the design says all traffic between nodes is encrypted, workload traffic included.

**Recommended: A.** It is the smallest path that is encrypted, authenticated between nodes, and shaped as the design's mesh. What it is and is not:

- **Encrypted and authenticated by** WireGuard's own handshake on Curve25519, between keys the control plane published. A machine that is not a node has no key and reaches no instance.
- **Below the crypto baseline.** With no preshared key, traffic recorded between the machines is protected by Curve25519 alone ([ADR 0018](../../../docs/adr/0018-p384-and-ml-kem-1024-crypto-baseline.md)). The plan of a cluster with two nodes says so in one line. B closes it and is listed.
- **The control plane is the trust root for the keys,** as ADR 0024 already says: one that publishes a false key stands in the middle.
- **A node learns only the peers its placements need,** as the design says: a node with no instance that calls or is called across has no peer.
- **Not built:** relays, NAT, measuring a path's MTU, rotating the node's WireGuard key, the per-tenant proxy and mutual TLS. Both machines must reach each other directly, the second the first on the control plane's TCP port and each the other on one UDP port. TCP's segment size is clamped to the device's MTU, set by hand at 1420.
- **It departs from build-plan.md,** which leaves the mesh to the rewrite. This is its smallest part, taken because tier 4 of the same page ("on two nodes") cannot be served without a path. If the owner holds to the page as written, the plan is D, and decision 1 falls back to "join, place and reach on each node's own gateway", with no replacement.

Cost: a kernel module and a package (`wireguard-tools`) on every node, one UDP port open between the machines, 60 bytes on every packet between nodes over IPv4 and 80 over IPv6, and CPU for every byte.

### 4. Where an instance goes, and what happens when its node is silent. **New: for the owner to overturn. Design.**

- **Placement: the placeable node with the least declared memory placed on it, ties by name.** Read from the store; a node reports nothing new. A workload that mounts a volume keeps today's rule, the smallest name, because placement cannot tell which node has a volume group, and the second machine joins with none. Cost: a node can still be over-filled, as today (`res.room` stays listed), and placement no longer puts everything on the first name, which changes steps in older scripts that read `instance.node` (slice P lists them).
- **A silent node: the design's cut-off behavior, from the workload's volumes, with nothing to set.** A workload with no volume is **Replace now**: when its node's session has expired, it is placed again on another placeable node as a new generation, with the reason in the decision. A workload that mounts a volume is **Stay**: nothing is placed, and a diagnosis [silent] on the workload names the node, since when, and that it waits because its volume is there. A job that is done and a held workload are left alone. "Replace after lease" needs Portable volumes and is not built.
- **On rejoin the control plane's record wins:** the returned node is not sent the instance, and its agent stops the copy it held. Nothing moves back.
- **Not taken:** a `cut_off` field on the workload. The default follows the volumes, as the design says most workloads never set it.

Cost: a stateless page may run twice for as long as a cut-off node stays up, with one address; the gateway sends to the copy the store names. After a restart of the control plane no session expires for the grace (65 s), so a reboot of the first machine replaces nothing unless the second machine's agent is slower than that to return.

### 5. What is refused or listed, not built. **New: for the owner to overturn. Code.**

- **Volumes do not move.** A workload with a volume stays with its node. Bringing it up elsewhere is a restore from its backup (`from_backup`, built), by a person. Listed.
- **A second control plane, a second gateway.** Listed, with the sentence under "What a second node does not give" printed by `install node`.
- **More than two nodes.** Nothing in the design of this plan stops at two: peers are per pair. It is shown with three fake nodes and two real ones, and a third real node is listed as not shown.
- **Different architectures.** Refused at join: the credential file carries the cluster's architecture, and `install --join` on a machine of another one stops before it changes anything. An image is pinned for one architecture and placement does not read a node's.
- **Machines that cannot reach each other directly,** through NAT or across sites. Listed; the mesh's relays are the rewrite's.
- **A volume group on the second node, and backups from it.** Listed: the second machine joins with none.
- **`workload.instances`, capacity, constraints by node facts, a drain that moves.** scheduler.md's.

### 6. What needs release 11, and what does not. **New: for the owner to overturn. Code.**

A second node needs a seed change and a protocol change, so it rides on release 11. Asked of [release-11.md](release-11.md), which this plan does not edit:

1. **`node_session` gains two optional fields:** `mesh_key` (the node's WireGuard public key, a string) and `mesh_endpoint` (an IP and a UDP port). They are written with the node key, by the sessions controller, and are in history: who published which key is the trust root of decision 3. A store with neither carries forward; a node with neither has no path.
2. **Node protocol version 15.** `Hello` gains `mesh_key` and `mesh_endpoint`. `Assign` gains `peers`: for each, the node's name, key, endpoint, node address and the instance addresses allowed from it. `Assignment` gains `callers`: the address and node of each instance on another node that may call it, with the ports. `Call` and `Backend` gain `node`; `Backend` gains `ready`, as the control plane last heard it, used only for a backend on another node. A capability number, 3, says the agent enforces the path; a session below version 15 or below capability 3 is sent no peer, and a call or a backend that would cross to it is withheld (item 3).
3. **Two diagnosis codes,** declared on `workload`: [silent], "the workload's node is silent" (node, since, and whether it stays or was placed again); and [no-path], "its instance is on a node that another node has no path to" (the two nodes and why: no key published, or an agent that does not enforce the path). Both are opened by `controller:diagnoses`.
4. **Controller declarations, if they must change:** `controller:instances` reads the memory of the placements on each node, and `controller:diagnoses` raises the two codes. Whether either is a new declared read was not settled here (P0522); if it is, release 11's one finalize entry carries it.

Not needed from the seed: the join's hour (a field of a line in the token file), placement by memory (a read), the install's new forms, and the mesh device (the node's).

If release 11 cannot take item 1, the fallback is the keys held in the control plane's memory from each Hello. Cost: after a restart of the control plane a node is told its peer only once the peer has said Hello again, and nothing records who published a key.

### 7. How it reaches a person: a section of the page, and three rows of the table. **New: for the owner to overturn. Design.**

- **`docs/getting-started.md` gains "Next: a second machine"**, after the optional section and outside the measured path, with its own end marker so `scripts/first/measure.sh` can score it apart. It needs the cluster from the path, a second machine of the same kind, and the same bundle on it. Target: **eight typed steps to the second page served from the second machine, twelve to the end, no guess, one value put in by hand** (the second machine's address, in the copy). The steps: make the file; copy it; unpack; `install --join`; list the nodes; save a second page; apply it with `--wait`, which names the node it runs on; add its name to `page.curl` and fetch it; switch the second machine off; wait; fetch again; ask where it runs now.
- **The section's first paragraph says what a second machine is not:** not a copy of the cluster, and nothing answers while the first is down.
- **`scripts/two-tenants.sh`:** `net.othernode` leaves LISTED and is shown by a new file `scripts/two-tenants.d/75-othernode.sh` on two real nodes: with nothing declared, an instance on one machine reaches nothing at the other machine's own address; declared as an `outside` prefix and port it does, and the plan lists it. `net.packet` and `net.outside` gain "and across nodes", shown by the same file. `res.room` stays LISTED and its words change to "placement reads declared memory placed, not a node's capacity".

## The build

Slice 0 is release 11's and lands first. J, P, C and N then share no package and can be built side by side; `cmd/nextgen` is shared by J and C at the level of files, named below. D comes last.

### 0. The shapes, in release 11 (not this plan's builder)

Decision 6, items 1 to 4: `internal/kinds`, `internal/nodeproto`, `internal/release`. The fake node says an empty `mesh_key` until slice C.

### J. One file, one command (S)

- **Holds:** `scripts/first/install` (the forms `node NAME` and `--join FILE`), `scripts/home-trial/install.sh` and its unit files (a `--listen-tls` setting; an install of the agent and the drain alone), `scripts/first/bundle.sh` if the bundle's list changes; `cmd/nextgen/agent.go` and `token_flag.go` (the agent takes the server and the pin from the credential file); `internal/cli` (`token add --node --expires`, the architecture in the file); `internal/authz` (a node's line with an enrol-by time); `internal/api/nodes.go` (a first enrolment past the time is refused before the session opens). Its script is `scripts/second-join.sh`.
- **Done when:**
  - `PASS J.1 before a second node is asked for, the control plane's TLS port answers on loopback only: a connection from the second machine is refused`
  - `PASS J.2 install node node-2 writes one file, mode 0600, and prints no token; it names the server, the pin, the node, the architecture and the hour`
  - `PASS J.3 on the second machine, unpack and install --join: node-2 is enrolled, in N seconds; the machine runs the agent and the drain, and no server, gateway, store or owner's token is on it`
  - `PASS J.4 the same file with another key is refused S0111, and names the command that makes a new file`
  - `PASS J.5 a file whose hour has passed is refused for a first enrolment; node-2, enrolled within its hour, still reconnects after it`
  - `PASS J.6 a file that names another architecture stops install --join before anything changes`
  - `PASS J.7 install remove on the second machine leaves no unit, file or package install added; node remove node-2 on the first ends it`
- **One break:** take the enrol-by test out; J.5 fails.
- **Machines:** two VMs of 2 GiB.
- **Check:** yes, one short pass at the file's limits: what a copy of it opens before, during and after the enrolment, and that no token is printed, logged or left in a process's environment on either machine.
- **Could go wrong.** Moving the listener off loopback changes the address the first machine's own agent and tool dial. **Fallback:** listen on every address and leave the local agent on loopback, and say that the port is then open on every interface.

### P. Placement by placed memory, and a silent node's instances (M)

- **Holds:** `internal/controllers` only: `instances.go` (the choice; Replace now and Stay), `diagnoses.go` ([silent]), `whatif.go` where an answer's words change. Its script is `scripts/second-place.sh`, on fake nodes.
- **Done when:**
  - `PASS P.1 with two fake nodes, a second workload goes to the node with less memory placed; the decision's reason gives both figures`
  - `PASS P.2 a workload that mounts a volume goes to the smallest name, as before`
  - `PASS P.3 a node stops answering: after its session expires, a workload with no volume is placed again on the other node as its next generation, with no failure counted; the reason names the node and when it was last heard`
  - `PASS P.4 a workload with a volume on the silent node is placed nowhere; [silent] opens on it and says it stays and why; it closes when the node returns`
  - `PASS P.5 a held workload and a job that is done are left as they are`
  - `PASS P.6 the node returns: it is not sent the replaced instance, and the instance stays where it was placed again`
  - `PASS P.7 what-if node NAME silent, asked before P.3, named the same instances, nodes and generations that were then decided`
  - `PASS P.8 after a restart of the control plane with both nodes away for less than the grace, nothing is placed again`
- **One break:** make the volume test always false; P.4 fails, since the workload is placed on the other node with an empty volume.
- **Machines:** none; fake nodes on the build machine.
- **Check:** yes, one short pass at one claim: a workload with a volume is never started on another node while its node is silent, through a restart of the control plane and a node that returns mid-decision.
- **Older steps that change:** every step that expects the smallest name among several placeable nodes. `stage2.sh` step 9L is one; `node-link.sh` 5.2 places a workload on the second of two nodes and was not read for how. The builder lists each and changes the expectation, never the rule.

### C. The control plane's half of the path (M)

- **Holds:** `internal/session` (records the two fields at a session's opening; builds `peers` and `callers`; withholds for a node below capability 3), `internal/view` (`node` and `ready` on a backend, `node` on a call), `internal/fakenode`, and `cmd/nextgen/fake_run.go` alone if the fake's flags change. Its script is `scripts/second-peers.sh`, on fake nodes.
- **Done when:**
  - `PASS C.1 each node's node_session records its mesh key and endpoint; history shows the decision that wrote them`
  - `PASS C.2 with a route on node A to an instance on node B, A is sent B as a peer allowing B's node address and that instance alone, and B is sent A allowing A's node address`
  - `PASS C.3 a declared call across nodes: the caller's node is sent the callee's node as a peer, and the callee's assignment names the caller`
  - `PASS C.4 a node with no instance that calls or is called across is sent no peer`
  - `PASS C.5 an instance that leaves a node leaves every peer's allowed addresses in the next assignment`
  - `PASS C.6 a node whose agent does not enforce the path is sent no peer, the route's backend there is withheld, and [no-path] names both nodes`
  - `PASS C.7 three fake nodes: each pair is told only what that pair needs`
- **One break:** send every node every other node's instances; C.4 fails.
- **Machines:** none.
- **Check:** with N's, below.

### N. The node's half of the path (M)

- **Holds:** `internal/agent/netns` (the device, its peers, a route for each allowed address with the node's address as source, the rules), `internal/agent/agent` (the WireGuard key file beside the node key, the Hello, peers and callers from the assignment), `internal/agent/gateway` (a backend on another node is ready as it was sent). Its script is `scripts/second-path.sh`.
- **The rules, in words.** From an instance out to the device: only an address and port it holds a call to. From the device in to an instance: only a source, an instance and a port the assignment named. From the device to the node itself: nothing new. Each of the three holds alone: the caller's node, WireGuard's allowed addresses, and the callee's node.
- **Done when:**
  - `PASS N.1 a page on node-2 answers through the gateway on node-1, at its name`
  - `PASS N.2 a capture between the machines during twenty fetches holds the node link's TLS and the path's UDP port and nothing else; the page's marker is in none of it`
  - `PASS N.3 each node's device lists one peer, with the allowed addresses C.2 names and no other`
  - `PASS N.4 a call declared inside a tenant, from an instance on node-2 to one on node-1, reaches it by name`
  - `PASS N.5 another tenant's instance on node-2 does not reach it, by address, on the same port`
  - `PASS N.6 with node-2's own rule removed by hand, node-1 still drops N.5's packet; with node-1's removed and node-2's back, node-2 drops it`
  - `PASS N.7 from node-2 itself, outside any instance, a connection to an instance on node-1 that nothing on node-2 calls is dropped`
  - `PASS N.8 a 1 MiB body crosses whole in both directions`
  - `PASS N.9 the agent stopped on either node: the page still answers; the device, its peers and the rules stay`
- **One break:** leave the peer's allowed addresses as the whole prefix; N.6's first half fails.
- **Machines:** two VMs of 2 GiB; the check takes a third, which is not a node.
- **Check:** yes, with C, one pass at two claims. Traffic between nodes: nothing of a workload's is readable on the link, and a machine that is not a node, or a node sending as an instance placed elsewhere, reaches nothing. A tenant's rule across nodes: N.5 and N.6 from the attacker's side, the IPv4 addresses included.
- **Could go wrong.** gVisor's network stack may not honour the clamped segment size or a "packet too big". **Fallback:** the instance's interface is made with the device's MTU, for new instances, and the limit is listed. The agent shells out to `wg`, as it does to `ip` and `nft`; if that is too slow to rebuild at every assignment, peers are changed one at a time.

### D. The demonstration, the page and the rows (S)

- **Holds:** `scripts/second-node.sh`, `scripts/two-tenants.d/75-othernode.sh` and the three rows of `scripts/two-tenants.sh`; `scripts/first/measure.sh` and `score.py` for the section's marker. The section of `docs/getting-started.md` is a documents pass by the supervisor, from this slice's words.
- **One break:** stop the path's device on the second machine by hand; 3.1 fails.
- **Machines:** two VMs of 2 GiB, taken from `experiments/local.env`.
- **Check:** none of its own; it is a script.

## The demonstration: `scripts/second-node.sh`

Two fresh machines, the bundle on both, the first taken through `docs/getting-started.md`.

- `PASS 1.1 install node node-2 on the first machine writes one file and says what a second machine does not give`
- `PASS 1.2 unpack and install --join on the second machine: node-2 is enrolled; steps typed so far and seconds`
- `PASS 2.1 a second page is applied; its instance is on node-2, and apply --wait says so`
- `PASS 3.1 the second page answers at its name through the gateway on the first machine`
- `PASS 3.2 a capture between the machines holds only the node link and the path; the page's marker is in none of it`
- `PASS 4.1 two tenants, one instance on each machine: a call declared inside a tenant crosses; the other tenant's instance reaches nothing across`
- `PASS 4.2 outside naming the other machine's address: nothing with nothing declared; reached, and listed in the plan, when declared`
- `PASS 5.1 what-if node node-2 silent names the second page as placed again on node-1, and anything with a volume as staying`
- `PASS 5.2 the second machine is switched off: the second page answers again within 90 s, from node-1; the seconds are printed, the pull apart`
- `PASS 5.3 what was decided is what 5.1 predicted`
- `PASS 5.4 the second machine is switched on: node-2 rejoins, runs no copy of the page, and the page stays on node-1`
- `PASS 5.5 the two machines cut off from each other for a minute, both up: the page is placed again; when the cut ends node-2 stops its copy, and one execution is left`
- `PASS 6.1 the first machine reboots: both pages answer with no command; where each runs is printed`
- `PASS 6.2 with the first machine off, nothing answers, and the script says so: that is lose-the-machine's`
- `PASS 7.1 the section of getting-started.md walked by the measurement: steps, guesses and minutes against eight, twelve and none`
- `PASS 7.2 nothing is left on either machine that the script made`

## What could go wrong

- **Release 11 slips or cannot carry `node_session`'s fields.** Decision 6's fallback: keys in memory.
- **Replace now on a flapping link.** A link that drops for longer than a session's expiry places a page again each time, and leaves two copies until the node returns. The decision's reason says when the node was last heard; damping is not built, and 5.5 measures one cut only.
- **The first machine's own firewall.** A stock Ubuntu 24.04 has none on; a machine that does must open the control plane's TCP port and the path's UDP port. `install node` and `install --join` each check that the other side answers and name the port when it does not.
- **A second page's image is not on the first machine.** The 90 seconds then waits on a pull. Printed apart, never hidden.
- **Readiness of a backend on another node lags** by up to one report. A request in that window gets the gateway's answer for a backend that is down, as today for a local one that just stopped.
- **Older scripts** that read where a one-instance workload was placed (slice P).

## What the rewrite should take from it

- An instance's address comes from its identity and not its node, so a second node needed no change to addresses, names or calls. Keep that.
- One fact, "this instance is placed on that node", gives the peer, the allowed addresses and both nodes' rules. The three layers are checked one at a time because each must hold alone.
- The cut-off behavior follows the volumes and nothing was set. Whether that default survived real use is what slice P's script records.
- A join is one value. What a person copies, what it opens and for how long are written in the command's own output.
- What did not fit: placement without capacity, a path without a preshared key, readiness through the control plane. Each is a line here, with why.

## Not settled

- Whether reading placements' memory by node, or raising the two diagnoses, changes a controller's declared reads (P0522). Read `internal/kinds/controllers.go` and `internal/admission/declarations.go` before slice 0 closes.
- How `node-link.sh` 5.2 puts a workload on the second of two nodes today, and so whether the new choice breaks it.
- Whether gVisor's network stack honours a clamped segment size. Nothing was run.
- The real seconds from a machine stopping to its page answering. 90 is expiry plus a guess.
- What a workload with a volume does when placed on a node with no volume group. The second machine joins with none and such a workload keeps the smallest name; a first machine that is silent at that moment was not read through.
- Whether the plan of a workload should name the nodes its secrets may reach, now that there are two. Not decided; listed for [ADR 0029](../../../docs/adr/0029-secrets.md).
- Whether release 11 exists as a plan when this is built: it was not there to read.

## What would change the documents

Made by the supervisor, in one documents pass after slice D: design.md, Nodes (a second machine has joined; the token's hour), Networking (the part of the mesh that is built and what is not), "When the control plane is unreachable" (Replace now and Stay built, from the volumes); build-plan.md, Direction (the mesh's first part is no longer left to the rewrite, if decision 3 stands); ADR 0014, 0023 and 0024 (the limits above); the glossary's "Cut-off behavior" needs no change.
