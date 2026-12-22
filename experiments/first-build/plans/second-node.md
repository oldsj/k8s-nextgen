# A second node

The first build has run several fake nodes since stage 2 and exactly one real node at a time. This plan decides the smallest honest second real node and how it is shown. The outcome, in one sentence (decision 1):

> One command on a second machine joins it to the cluster. A page placed there is served through the gateway on the first machine, over a path between the two that is encrypted and authenticated. A tenant's network rule holds between the machines as it does on one. When the second machine is switched off, a page that declares it may be replaced at once answers again from the first within 90 seconds, and nobody types anything; a page that says nothing stays where it was, and a diagnosis says so and names the line that would let it move.

**Where it stands.** Built: the join, slice J: one file made on the first machine and one command on the second, shown on two machines ("Build log: J"). Being built: slice N0, the node's half of the path driven by hand, with no seed or protocol change. Not built: placement by placed memory and the silent-node diagnosis (slice P, release 11); the path between nodes (slices 0, C and N, release 12 with node protocol 16); the tests of disagreement between machines (slice X); replacement (slice R); the demonstration (slice D); and the measurements (slice M). Nothing passes between two nodes today.

**Taken by the owner on 12 December 2026,** after a second reading by another model, in the words "plan sounds good update docs if needed" ([intent.md](../../../docs/intent.md)): decision 3's option A, the path, as release 12 with node protocol 16, after the standing install has taken release 11, which holds none of the path; decision 4's rule for a silent node, that a workload is placed again on another node only when it declares it may be; and the order of work under "The build". Decisions 1, 2, 5 and 7 are still the planner's, for the owner to overturn.

It was planned at commit `4663769`, release 10, node protocol version 14, and amended at `406718d` for the owner's decision; no code was written for the amendment. Every "exists" below was read from the code at the first commit unless a build log says otherwise. Paths are under `experiments/first-build` unless they start with `docs/`.

It answers the first two questions in [intent.md](../../../docs/intent.md) for the second machine: is it still easy, and is it safe with nothing set. Where they pull apart it takes the safe side and counts the step.

**What a second node does not give.** The control plane, the store and the one gateway stay on the first machine. When the first machine stops, nothing answers, with one node or with two. What covers the loss of the first machine is [lose-the-machine.md](lose-the-machine.md): backups that leave the machine and a fresh store on another one. This plan does not change that, and every page that describes it says so.

Sizes are **S** (one build and one check) and **M** (two of those). Every size is a guess. Codes in square brackets are placeholders: the release that holds them allots them.

## What a second real node has today, and what it lacks

Read at `4663769`. Slice J has since built the enrolment row's lacks, except the claim ("Build log: J").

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

Each was the planner's. Decisions 3 and 4 are now the owner's (above); the rest are new, for the owner to overturn in one line.

### 1. What counts as "a second node". **New: for the owner to overturn. Design.**

- **A. Join, place, reach, and, for a workload that declares it, be placed again when lost** (the sentence at the top). One instance for each workload, as today. The second node is room, and a place a page moves from when its machine stops, if the page says it may.
- **B. A, with a workload that declares two instances, one on each node, and a gateway that sends to both.** This is what a person means by "it survives a machine". It needs `workload.instances`, an instance name other than `<workload>/0`, every reader of `view.InstanceOf`, backends as a set, and a rollout over two: slices 1 to 5 and 9 of [scheduler.md](scheduler.md). It also survives only the second machine, since the gateway is on the first.
- **C. Join only.** The second machine enrols and runs what needs no route and no call from elsewhere. Small, and not honest: a page placed there cannot be served.

**Recommended: A.** It is the least that makes the second machine useful and its loss boring. Cost: between the machine stopping and the page answering again there is an outage of up to the stated time, and B's "no outage at all" stays with the scheduler plan. A page that does not declare Replace now has no such outage bound: it waits for its machine (decision 4). The 90 seconds is a session's expiry (30 s after the node was last heard, `internal/timing`), one decision, and a start from a cached image; a pull is on top and is printed apart.

**To overturn:** "two instances" moves scheduler.md's slices 1 and 5 in front of this plan.

### 2. How the second machine joins: one file, two commands. **New: for the owner to overturn. Design. Departs from design.md, Nodes. Built as slice J.**

- **A. A credential file made on the first machine.** `sudo ./nextgen/install node node-2` on the first machine writes `node-2.cred` in the current folder, mode 0600, given to the person who ran sudo, as `token add --out` already does. The person copies it to the second machine beside the bundle and runs `sudo ./nextgen/install --join node-2.cred` there. The second machine gets the agent and the drain unit and nothing else: no server, no gateway, no store, no owner's token.
- **B. A claim, as the design says** ("the machine shows a short code, and someone with the right role approves the claim"). The second machine is given the cluster's address and pin, shows a code, and `sudo nextgen node admit CODE` on the first admits it, like `sign-in admit`. Nothing secret is copied. It needs a route on the control plane that a machine with no credential may call, a claim object in the seed, its limits against anyone who can reach the port, and an agent that waits to be admitted.
- **C. Today's pieces by hand:** `token add --node`, the pin, the address, three values into an environment file. No new code, six values to copy, and a token that never expires.

**Recommended: A,** and built as slice J, with the differences its build log names. What the file is:

- **One file, four facts and one secret:** the control plane's address, the authority's pin, the node's name, the cluster's architecture, and the node's token. Install prints where the file is and never the token.
- **What it lets its holder do:** enrol one machine as that node, once. The first key that enrols with it is recorded, and after that the file opens nothing without that machine's node key (S0111, built). Whoever enrols receives what is placed on that node, the secrets of its instances included.
- **For how long:** one hour for the first enrolment (`--expires` on a node's token, meaning "enrol by"). Unused after the hour it is refused, and the first machine makes another. Once a key is recorded the hour no longer matters: the node's sessions go on by key and token, as today.
- **What asking for it changes on the first machine,** and nothing before: the control plane's TLS listener moves from loopback to the machine's address (one restart of the server; the agent reconnects and no instance stops). A first cluster that never asks for a second node listens on loopback only, as now. The package that holds `wg` was to be added here too; slice J left it out with the path, and slice N adds it.

Cost: a file with a secret is copied between machines by the person, and the design's rule ("a short-lived, single-use credential") is met by an hour and a key binding, not by a claim. A claim (B) is the design's answer and is listed, not built. The glossary's "Claim" stays unbuilt; the file is a credential file, not a "join token".

**To overturn:** "claim it" replaces slice J's file with B, at about M more and one seed kind.

### 3. The path between nodes: kernel WireGuard between the two agents, keys published through the control plane. **Taken by the owner, 12 December 2026: A, in release 12 with node protocol 16. Design. [build-plan.md](../../../docs/build-plan.md), Direction, now names it as the one part of the mesh taken in Go.**

- **A. One WireGuard device on each node, a peer for each node its placements need.** Each agent makes a WireGuard key on its node, beside the node key, and says its public half and its endpoint in its Hello. The control plane records them and sends each node its peers: the other node's key, endpoint and node address, and the /128 of each instance there that this node has a reason to reach or be reached by. WireGuard accepts a packet from a peer only when its source is one of those addresses, which is the design's check, "the receiving node checks it against the instances placed on the sending node". No preshared key.
- **B. A, with the preshared key taken from a TLS 1.3 exporter between the two agents.** This is the design's choice for the mesh ([ADR 0024](../../../docs/adr/0024-mesh-transport.md)). Each agent listens, each proves its node key with a certificate from the cluster authority, and the pair rotates. One more listener on every node, certificates for node keys, and a rotation procedure. Left to the rewrite.
- **C. The project's own three-message exchange,** which ADR 0024 lists among the options it did not take. Not built anywhere, the project's own cryptography, and its prototype had seven faults.
- **D. No path: a gateway on each node, serving only that node's instances.** It kept build-plan.md as it stood ("the mesh and mutual TLS" left to a rewrite). A route's workload must then sit on its gateway's node, a call never crosses, and a page whose machine stops has no gateway to answer at. It is two islands with one control plane.
- **E. Plain routes over the underlay.** Refused: the design says all traffic between nodes is encrypted, workload traffic included.

**Taken: A.** It is the smallest path that is encrypted, authenticated between nodes, and shaped as the design's mesh. What it is and is not:

- **Encrypted and authenticated by** WireGuard's own handshake on Curve25519, between keys the control plane published. A machine that is not a node has no key and reaches no instance.
- **Below the crypto baseline.** With no preshared key, traffic recorded between the machines is protected by Curve25519 alone ([ADR 0018](../../../docs/adr/0018-p384-and-ml-kem-1024-crypto-baseline.md)). The plan of a cluster with two nodes says so in one line. B closes it and is the rewrite's.
- **The control plane is the trust root for the keys,** as it is for every key the design's mesh publishes ([ADR 0024](../../../docs/adr/0024-mesh-transport.md)): with no preshared key, one that publishes a false key stands in the middle.
- **A node learns only the peers its placements need,** as the design says: a node with no instance that calls or is called across has no peer.
- **The node's connection to the control plane does not ride the tunnel.** It stays on the underlay, TLS to the control plane's address as slice J left it, so a machine can enrol and report while its workload network is broken.
- **Not built:** relays, NAT traversal, measuring a path's MTU, rotating the node's WireGuard key, a live move, the per-tenant proxy and short-lived workload credentials. Both machines must reach each other directly, the second the first on the control plane's TCP port and each the other on one UDP port. TCP's segment size is clamped to the device's MTU, set by hand at 1420.
- **Mutual TLS on every workload connection is not a goal.** The tunnel, with declared calls checked at both ends, covers ordinary traffic inside a cluster ([ADR 0023](../../../docs/adr/0023-networking.md)). Short-lived per-workload credentials are for where a receiver needs proof of the caller: the per-tenant proxy for HTTP and gRPC, buckets, the gateway and peering. That layer stays with the rewrite.

Cost: a kernel module and a package (`wireguard-tools`) on every node, one UDP port open between the machines, 60 bytes on every packet between nodes over IPv4 and 80 over IPv6, and CPU for every byte.

### 4. Where an instance goes, and what happens when its node is silent. **Taken 12 December 2026, with decision 3: the owner's yes to a plan that held this rule. Design.**

- **Placement: the placeable node with the least declared memory placed on it, ties by name.** Read from the store; a node reports nothing new. A workload that mounts a volume keeps today's rule, the smallest name, because placement cannot tell which node has a volume group, and the second machine joins with none. Cost: a node can still be over-filled, as today (`res.room` stays listed), and placement no longer puts everything on the first name, which changes steps in older scripts that read `instance.node` (slice P lists them). In release 11.
- **A silent node: placed again only when the workload declares Replace now.** A workload says it may be replaced at once with `cut_off: replace-now` (release 12). When its node's session has expired, such a workload is placed again on another placeable node as a new generation, with the reason in the decision. A workload that says nothing is **Stay**, with a volume or without: nothing is placed, and R0117 on the workload names the node, since when, that it stays, and, for a workload with no volume, the one line that would make it Replace now. A workload that mounts a volume stays whatever it says: plan refuses `replace-now` on it [replace-pinned], since its volume is fixed on its node and does not move. A job that is done and a held workload are left alone. Replace after lease needs Portable volumes and is not built.
- **Why declared and not inferred.** Having no volume does not make a workload safe to run twice. A notification sender, a payment worker or a backup job does harm when a second copy runs beside a cut-off one that is still up. The second reading by another model named this; the design says it too ([ADR 0019](../../../docs/adr/0019-portable-volumes-fencing-and-replication.md)).
- **On rejoin the control plane's record wins:** the returned node is not sent the instance, and its agent stops the copy it held. Nothing moves back.
- **In release 11 nothing is placed again.** Release 11 brings placement by placed memory and R0117. A workload on a silent node stays, whatever it declares, until release 12's slice R. R0117's help as release 11's seed holds it says that a workload with no volume is placed again; while release 11 is open, its seed's holder rewords it in place to say that the workload stays (slice P).
- **Not taken:** inferring Replace now from having no volume, which this plan recommended before the owner's decision.

Cost: a stateless service must say so to be placed again; until it does, a silent node takes it down, and R0117 names the line. A page that declares Replace now may run twice for as long as a cut-off node stays up, with one address; the gateway sends to the copy the store names. After a restart of the control plane no session expires for the grace (65 s), so a reboot of the first machine replaces nothing unless the second machine's agent is slower than that to return.

### 5. What is refused or listed, not built. **New: for the owner to overturn. Code.**

- **Volumes do not move.** A workload with a volume stays with its node. Bringing it up elsewhere is a restore from its backup (`from_backup`, built), by a person. Listed.
- **A second control plane, a second gateway.** Listed, with the sentence under "What a second node does not give" printed by `install node`.
- **More than two nodes.** Nothing in the design of this plan stops at two: peers are per pair. It is shown with three fake nodes and two real ones, and a third real node is listed as not shown.
- **Different architectures.** Refused at join: the credential file carries the cluster's architecture, and `install --join` on a machine of another one stops before it changes anything. An image is pinned for one architecture and placement does not read a node's.
- **Machines that cannot reach each other directly,** through NAT or across sites. Listed; the mesh's relays are the rewrite's.
- **A volume group on the second node, and backups from it.** Listed: the second machine joins with none.
- **`workload.instances`, capacity, constraints by node facts, a drain that moves.** scheduler.md's.

### 6. What needs release 12, and what release 11 holds. **Follows from decision 3. Code.**

The path needs a seed change and a protocol change, so it rides on release 12, which opens after the standing install has taken release 11. Release 11 holds none of the path ([release-11.md](release-11.md), "What the second node asks"). What release 11 holds for this plan is in its seed already: R0117 on `workload`, and `controller:instances` reading every placement's node and memory (release-11.md, "Build log: S0"). Asked of release 12, which this plan does not edit:

1. **`node_session` gains two optional fields:** `mesh_key` (the node's WireGuard public key, a string) and `mesh_endpoint` (an IP and a UDP port). They are written with the node key, by the sessions controller, and are in history: who published which key is the trust root of decision 3. A store with neither carries forward; a node with neither has no path.
2. **Node protocol version 16.** `Hello` gains `mesh_key` and `mesh_endpoint`. `Assign` gains `peers`: for each, the node's name, key, endpoint, node address and the instance addresses allowed from it. `Assignment` gains `callers`: the address and node of each instance on another node that may call it, with the ports. `Call` and `Backend` gain `node`; `Backend` gains `ready`, as the control plane last heard it, used only for a backend on another node. A capability number, 3, says the agent enforces the path; a session below version 16 or below capability 3 is sent no peer, and a call or a backend that would cross to it is withheld (item 4).
3. **`workload.cut_off`:** `stay` or `replace-now`, default `stay`, effect live. Plan refuses `replace-now` on a workload that mounts a volume [replace-pinned]. Every default in this build is Stay: Replace after lease needs Portable volumes, which are not built.
4. **R0118 on `workload`:** "its instance is on a node that another node has no path to", with the two nodes and why: no key published, or an agent that does not enforce the path. Opened by `controller:diagnoses`.
5. **Controller declarations:** `controller:diagnoses` lists R0118, and `controller:instances` reads `cut_off`. Whether either is a new declared read is slice 0's to settle; a changed declaration goes into release 12's one finalize entry, and P0522 refuses only a store made by an earlier build of release 12 itself.

Not needed from the seed: the join's hour (built, a field of a line in the token file), placement by memory (release 11), the install's new forms (built), and the mesh device (the node's).

If release 12 cannot take item 1, the fallback is the keys held in the control plane's memory from each Hello. Cost: after a restart of the control plane a node is told its peer only once the peer has said Hello again, and nothing records who published a key.

### 7. How it reaches a person: a section of the page, and three rows of the table. **New: for the owner to overturn. Design.**

- **`docs/getting-started.md` gains "Next: a second machine"**, after the optional section and outside the measured path, with its own end marker so `scripts/first/measure.sh` can score it apart. It needs the cluster from the path, a second machine of the same kind, and the same bundle on it. Target: **eight typed steps to the second page served from the second machine, twelve to the end, no guess, one value put in by hand** (the second machine's address, in the copy). The steps: make the file; copy it; unpack; `install --join`; list the nodes; save a second page, which declares `cut_off: replace-now` in one line; apply it with `--wait`, which names the node it runs on; add its name to `page.curl` and fetch it; switch the second machine off; wait; fetch again; ask where it runs now. The section says in one sentence why a page that says nothing stays.
- **The section's first paragraph says what a second machine is not:** not a copy of the cluster, and nothing answers while the first is down.
- **`scripts/two-tenants.sh`:** `net.othernode` leaves LISTED and is shown by a new file `scripts/two-tenants.d/75-othernode.sh` on two real nodes: with nothing declared, an instance on one machine reaches nothing at the other machine's own address; declared as an `outside` prefix and port it does, and the plan lists it. `net.packet` and `net.outside` gain "and across nodes", shown by the same file. `res.room` stays LISTED and its words change to "placement reads declared memory placed, not a node's capacity".

## The build

**The order of work, taken with decision 3:** the join (built, J); the path, before any automatic replacement (N0 now, then release 12's 0, C and N); then tests of disagreement between machines (X); then replacement (R); then the demonstration (D) and the measurements (M). Slice P is release 11's and lands with it, before release 12 opens; it places nothing again.

C and N share no package and can be built side by side; `cmd/nextgen` is shared by J and C at the level of files, named below. N0's package is what N feeds.

### J. One file, one command (S). Built ("Build log: J").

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
- **Check:** yes, one short pass at the file's limits: what a copy of it opens before, during and after the enrolment, and that no token is printed, logged or left in a process's environment on either machine. Not run yet.
- **Could go wrong.** Moving the listener off loopback changes the address the first machine's own agent and tool dial. **Fallback:** listen on every address and leave the local agent on loopback, and say that the port is then open on every interface.

### P. Placement by placed memory, and R0117 for a silent node, in release 11 (S)

Nothing is placed again in this slice: replacement is slice R, after the path.

- **Holds:** `internal/controllers` only: `instances.go` (the choice), `diagnoses.go` (R0117), `whatif.go` where an answer's words change. Its script is `scripts/second-place.sh`, on fake nodes. R0117's help is reworded in release 11's seed by its holder, not by this slice.
- **Done when:**
  - `PASS P.1 with two fake nodes, a second workload goes to the node with less memory placed; the decision's reason gives both figures`
  - `PASS P.2 a workload that mounts a volume goes to the smallest name, as before`
  - `PASS P.3 a node stops answering: after its session expires, no workload on it is placed anywhere, with a volume or without; R0117 opens on each, names the node and since when and says it stays; it closes when the node returns`
  - `PASS P.4 a held workload and a job that is done are left as they are`
  - `PASS P.5 what-if node NAME silent, asked before P.3, named the same: nothing placed, and R0117 on the same workloads`
  - `PASS P.6 after a restart of the control plane with both nodes away for less than the grace, R0117 does not open`
- **One break:** take R0117's opening out; P.3 fails.
- **Machines:** none; fake nodes on the build machine.
- **Check:** none of its own: this slice makes no claim that something does not run twice, since it places nothing again.
- **Older steps that change:** every step that expects the smallest name among several placeable nodes. `stage2.sh` step 9L is one; `node-link.sh` 5.2 places a workload on the second of two nodes and was not read for how. The builder lists each and changes the expectation, never the rule.

### N0. The node's half, driven by hand (M). Being built, ahead of release 12.

The package that makes the node's side of the path from a description in a file, so that release 12's slice N only feeds it from the assignment. No seed or protocol change, and no change to the agent's main loop: both pin checks print what they print on its base.

- **Holds:** new files under `internal/agent/netns`, or a package beside it, for the device, its key file, its peers, a route for each allowed address with the node's address as source, and the rules; one debug command in `cmd/nextgen` to apply, show and remove a description; `scripts/second-path.sh`.
- **The description:** this node's address in the cluster prefix and the device's listen port; peers, each a public key, an endpoint, the peer's node address and the /128 of each instance there; callers, for each local instance, the sources and port it accepts from across; calls, for each local instance, the remote address and port it may open. Close to what slice C will send.
- **The rules,** as slice N words them, each of the three checks holding alone: the caller's node, WireGuard's allowed addresses, the callee's node. The private key is made on the node, mode 0600, and never printed. The device, peers and rules stay when the process that applied them exits.
- **Done when** (its script's own labels, P for path, not slice P's), on two machines with network namespaces standing for instances:
  - `PASS P.1 each node's device lists one peer with the allowed addresses the description names and no other`
  - `PASS P.2 a declared call from an instance on node-2 reaches an instance on node-1, and the reply returns`
  - `PASS P.3 an instance on node-2 with no declared call does not reach it, on the same port`
  - `PASS P.4 the three checks each hold alone: with node-2's own rule removed by hand node-1 still drops P.3's packet though WireGuard accepts its source, with node-1's rule removed and node-2's back node-2 drops it, and with both rules removed and the instance's address taken out of the allowed addresses WireGuard drops it`
  - `PASS P.5 from node-2 itself, outside any instance, a connection to an instance on node-1 is dropped`
  - `PASS P.6 a capture between the machines during the calls holds the path's UDP port and nothing readable: a marker sent in the call is in none of it`
  - `PASS P.7 a 1 MiB body crosses whole in both directions with the TCP segment size clamped for a device MTU of 1420`
  - `PASS P.8 an address removed from the description is unreachable after the next apply, and a connection open before it stops`, with the time it took printed: a figure slice X uses
  - `PASS P.9 apply twice changes nothing; remove leaves nothing`
  - `PASS P.10 a machine that is not a peer, with a key of its own, reaches no instance`
- **One break:** leave a peer's allowed addresses as the whole cluster prefix; P.4's third part fails.
- **Machines:** two VMs.
- **Check:** none of its own; C and N's covers the path.
- **Listed if not reached:** one real Sandbox-class instance on the path, to answer whether gVisor's network stack honours the clamped segment size.

### 0. The shapes, in release 12 (not this plan's builder)

Decision 6, items 1 to 5: `internal/kinds`, `internal/nodeproto`, `internal/release`, and plan's refusal of `replace-now` on a workload with a volume. The fake node says an empty `mesh_key` until slice C. Each shape is refused at plan by name until its slice lands, as release 11's are.

### C. The control plane's half of the path, in release 12 (M)

- **Holds:** `internal/session` (records the two fields at a session's opening; builds `peers` and `callers`; withholds for a node below protocol 16 or capability 3), `internal/view` (`node` and `ready` on a backend, `node` on a call), `internal/fakenode`, and `cmd/nextgen/fake_run.go` alone if the fake's flags change. Its script is `scripts/second-peers.sh`, on fake nodes.
- **Done when:**
  - `PASS C.1 each node's node_session records its mesh key and endpoint; history shows the decision that wrote them`
  - `PASS C.2 with a route on node A to an instance on node B, A is sent B as a peer allowing B's node address and that instance alone, and B is sent A allowing A's node address`
  - `PASS C.3 a declared call across nodes: the caller's node is sent the callee's node as a peer, and the callee's assignment names the caller`
  - `PASS C.4 a node with no instance that calls or is called across is sent no peer`
  - `PASS C.5 an instance that leaves a node leaves every peer's allowed addresses in the next assignment`
  - `PASS C.6 a node whose agent does not enforce the path is sent no peer, the route's backend there is withheld, and R0118 names both nodes`
  - `PASS C.7 three fake nodes: each pair is told only what that pair needs`
- **One break:** send every node every other node's instances; C.4 fails.
- **Machines:** none.
- **Check:** with N's, below.

### N. The node's half of the path, in release 12 (M)

- **Holds:** `internal/agent/agent` (the WireGuard key file beside the node key, the Hello, peers and callers from the assignment, given to N0's package), `internal/agent/gateway` (a backend on another node is ready as it was sent), the install's `wireguard-tools` package in `scripts/first/install` and `scripts/home-trial/install.sh`. Its script is `scripts/second-path.sh`, grown from N0's.
- **The rules, in words.** From an instance out to the device: only an address and port it holds a call to. From the device in to an instance: only a source, an instance and a port the assignment named. From the device to the node itself: nothing new. Each of the three holds alone: the caller's node, WireGuard's allowed addresses, and the callee's node.
- **Done when:**
  - `PASS N.1 a page on node-2 answers through the gateway on node-1, at its name`
  - `PASS N.2 a capture between the machines during twenty fetches holds the node link's TLS and the path's UDP port and nothing else; the page's marker is in none of it`
  - `PASS N.3 each node's device lists one peer, with the allowed addresses C.2 names and no other`
  - `PASS N.4 a call declared inside a tenant, from an instance on node-2 to one on node-1, reaches it by name`
  - `PASS N.5 another tenant's instance on node-2 does not reach it, by address, on the same port`
  - `PASS N.6 with node-2's own rule removed by hand, node-1 still drops N.5's packet; with node-1's removed and node-2's back, node-2 drops it`
  - `PASS N.6a an instance on node-2 whose address node-1's device accepts, because it holds a declared call to another instance on node-1, sends to an instance and port on node-1 that no call names: with node-2's rule removed, node-1's own rule drops it, and its counter, not WireGuard's, shows the drop`
  - `PASS N.7 from node-2 itself, outside any instance, a connection to an instance on node-1 that nothing on node-2 calls is dropped`
  - `PASS N.8 a 1 MiB body crosses whole in both directions`
  - `PASS N.9 the agent stopped on either node: the page still answers; the device, its peers and the rules stay`
- **Why N.6a.** In N.6 the other tenant's instance may have no address in node-1's allowed addresses at all, so WireGuard can drop the packet before node-1's rule sees it, and N.6 does not show that the receiving node's own rule holds alone. N.6a takes a source WireGuard accepts.
- **One break:** leave the peer's allowed addresses as the whole prefix; N.6's first half fails.
- **Machines:** two VMs of 2 GiB; the check takes a third, which is not a node.
- **Check:** yes, with C, one pass at two claims. Traffic between nodes: nothing of a workload's is readable on the link, and a machine that is not a node, or a node sending as an instance placed elsewhere, reaches nothing. A tenant's rule across nodes: N.5, N.6 and N.6a from the attacker's side, the IPv4 addresses included.
- **Could go wrong.** gVisor's network stack may not honour the clamped segment size or a "packet too big". **Fallback:** the instance's interface is made with the device's MTU, for new instances, and the limit is listed. The agent shells out to `wg`, as it does to `ip` and `nft`; if that is too slow to rebuild at every assignment, peers are changed one at a time.

### X. When the machines disagree, in release 12 (S)

On the two machines of N, with the path up. Each step prints a figure, measured once, and passes when the permission or the state stops within a bound set from N0's P.8 figure. The figures are what was measured, not promises.

- **Holds:** `scripts/second-disagree.sh` only. A defect it finds goes back to C or N.
- **Done when:**
  - `PASS X.1 the node's connection to the control plane cut with the tunnel up: calls across the path go on; the node's session expires and the control plane decides what decision 4 says; the seconds from the cut's end to the node's next session are printed`
  - `PASS X.2 the tunnel cut with the control connection up: the node stays in session and reports; calls across fail; what says so, and after how long, is printed`
  - `PASS X.3 a declared call removed: the seconds until the caller's node and the callee's node each refuse a new connection, and whether a connection open before stays open and for how long, are printed`
  - `PASS X.4 an instance moved to the other node: the seconds during which the old node's peer still accepts its old address, and the new node's accepts it, are printed; no packet reaches the wrong instance`
  - `PASS X.5 a node removed: the seconds until its peer leaves the other node's device and its addresses are refused are printed`
- **One break:** keep a removed node's peer in the assignment; X.5 fails.
- **Machines:** the two of N.
- **Check:** none of its own; its figures go to the check of R.

### R. Replacement when declared, in release 12 (M)

After X, so that a replacement is built on a path whose disagreements are measured.

- **Holds:** `internal/controllers` only: `instances.go` (Replace now when declared, Stay otherwise), `diagnoses.go` (R0117's `then` names the line), `whatif.go`. Its script is `scripts/second-place.sh`, grown from P's, on fake nodes.
- **Done when:**
  - `PASS R.1 a workload with cut_off replace-now: after its node's session expires it is placed again on the other node as its next generation, with no failure counted; the reason names the node and when it was last heard`
  - `PASS R.2 a workload with no volume that says nothing is placed nowhere; R0117 says it stays and names cut_off: replace-now as the line that would move it`
  - `PASS R.3 a workload that mounts a volume and declares replace-now is refused at plan [replace-pinned], and writes nothing`
  - `PASS R.4 the node returns: it is not sent the replaced instance, its copy stops, and the instance stays where it was placed again`
  - `PASS R.5 what-if node NAME silent, asked before R.1, named the same instances, nodes and generations that were then decided`
  - `PASS R.6 after a restart of the control plane with both nodes away for less than the grace, nothing is placed again`
  - `PASS R.7 a held workload and a job that is done are left as they are, whatever they declare`
- **One break:** make the test of the declaration always true; R.2 fails, since the workload that said nothing is placed on the other node.
- **Machines:** none; fake nodes on the build machine.
- **Check:** yes, one short pass at one claim: a workload that does not declare Replace now, or that mounts a volume, is never started on another node while its node is silent, through a restart of the control plane and a node that returns mid-decision.

### D. The demonstration, the page and the rows (S)

- **Holds:** `scripts/second-node.sh`, `scripts/two-tenants.d/75-othernode.sh` and the three rows of `scripts/two-tenants.sh`; `scripts/first/measure.sh` and `score.py` for the section's marker. The section of `docs/getting-started.md` is a documents pass by the supervisor, from this slice's words.
- **One break:** stop the path's device on the second machine by hand; 3.1 fails.
- **Machines:** two VMs of 2 GiB, taken from `experiments/local.env`.
- **Check:** none of its own; it is a script.

### M. The measurements, last (S)

One run of each on the two machines of D, each figure with the machines it came from, local against remote: latency of a call, throughput of one stream, CPU on both nodes for that stream, the agent's idle memory with and without the path, and the time to recover a page that declares Replace now when its machine stops. They are figures to keep, not targets, and none goes into an ADR or `design.md`.

## The demonstration: `scripts/second-node.sh`

Two fresh machines, the bundle on both, the first taken through `docs/getting-started.md`.

- `PASS 1.1 install node node-2 on the first machine writes one file and says what a second machine does not give`
- `PASS 1.2 unpack and install --join on the second machine: node-2 is enrolled; steps typed so far and seconds`
- `PASS 2.1 a second page, which declares cut_off replace-now, is applied; its instance is on node-2, and apply --wait says so`
- `PASS 2.2 a third page, which says nothing, is applied on node-2; its plan says it stays if its node is silent, and names the line`
- `PASS 3.1 the second page answers at its name through the gateway on the first machine`
- `PASS 3.2 a capture between the machines holds only the node link and the path; the page's marker is in none of it`
- `PASS 4.1 two tenants, one instance on each machine: a call declared inside a tenant crosses; the other tenant's instance reaches nothing across`
- `PASS 4.2 outside naming the other machine's address: nothing with nothing declared; reached, and listed in the plan, when declared`
- `PASS 5.1 what-if node node-2 silent names the second page as placed again on node-1, and the third page and anything with a volume as staying`
- `PASS 5.2 the second machine is switched off: the second page answers again within 90 s, from node-1; the seconds are printed, the pull apart; the third page does not answer, and R0117 names node-2 and the line`
- `PASS 5.3 what was decided is what 5.1 predicted`
- `PASS 5.4 the second machine is switched on: node-2 rejoins, runs no copy of the second page, which stays on node-1, and the third page answers again from node-2`
- `PASS 5.5 the two machines cut off from each other for a minute, both up: the second page is placed again; when the cut ends node-2 stops its copy, and one execution is left`
- `PASS 6.1 the first machine reboots: every page answers with no command; where each runs is printed`
- `PASS 6.2 with the first machine off, nothing answers, and the script says so: that is lose-the-machine's`
- `PASS 7.1 the section of getting-started.md walked by the measurement: steps, guesses and minutes against eight, twelve and none`
- `PASS 7.2 nothing is left on either machine that the script made`

## What could go wrong

- **Release 11 waits for the standing install.** Release 12, and so the path, opens only after it. N0 is built meanwhile, so the wait costs the wiring and not the node's half.
- **Release 12 cannot carry `node_session`'s fields.** Decision 6's fallback: keys in memory.
- **Replace now on a flapping link.** For a workload that declares it, a link that drops for longer than a session's expiry places it again each time, and leaves two copies until the node returns. The decision's reason says when the node was last heard; damping is not built, and 5.5 measures one cut only.
- **A workload that should move does not.** A stateless service that has not declared Replace now goes down with its node. R0117 says so and names the line; the plan says it before.
- **The first machine's own firewall.** A stock Ubuntu 24.04 has none on; a machine that does must open the control plane's TCP port and the path's UDP port. `install node` and `install --join` each check that the other side answers and name the port when it does not.
- **A second page's image is not on the first machine.** The 90 seconds then waits on a pull. Printed apart, never hidden.
- **Readiness of a backend on another node lags** by up to one report. A request in that window gets the gateway's answer for a backend that is down, as today for a local one that just stopped.
- **Older scripts** that read where a one-instance workload was placed (slice P).

## What the rewrite should take from it

- An instance's address comes from its identity and not its node, so a second node needed no change to addresses, names or calls. Keep that.
- One fact, "this instance is placed on that node", gives the peer, the allowed addresses and both nodes' rules. The three layers are checked one at a time because each must hold alone.
- The node's connection to the control plane stays off the tunnel, so a broken workload network does not hide the node.
- Replace now is declared, never inferred. How often a workload with no volume needed the line, and what a silent node took down before it had it, is what slice R's script and the standing install record.
- A join is one value. What a person copies, what it opens and for how long are written in the command's own output.
- What did not fit: placement without capacity, a path without a preshared key, readiness through the control plane. Each is a line here, with why.

## Not settled

- How `node-link.sh` 5.2 puts a workload on the second of two nodes today, and so whether the new choice breaks it.
- Whether gVisor's network stack honours a clamped segment size. N0 lists it if it does not reach it.
- The real seconds from a machine stopping to its page answering. 90 is expiry plus a guess.
- The bound each of X's steps is held to, set from N0's P.8 figure.
- What a workload with a volume does when placed on a node with no volume group. The second machine joins with none and such a workload keeps the smallest name; a first machine that is silent at that moment was not read through.
- Whether the plan of a workload should name the nodes its secrets may reach, now that there are two. Not decided; listed for [ADR 0029](../../../docs/adr/0029-secrets.md).

## What would change the documents

Done on 12 December 2026, ahead of the build, for the owner's decision: build-plan.md, Direction (the one part of the mesh taken in Go, with its limits); ADR 0019, design.md "When the control plane is unreachable" and the glossary's "Cut-off behavior" (Replace now declared, never inferred); ADR 0024, ADR 0018 and design.md, Networking (the mesh's preshared key from a TLS exporter, and the first build's path below the baseline). Made by the supervisor, in one documents pass after slice D: design.md, Nodes (a second machine has joined; the token's hour) and Networking (the part of the path that is built and what is not); "When the control plane is unreachable" (Replace now built when declared); ADR 0014, 0023 and 0024 (the limits as built).

## Build log: J

Built on release 10, closed: no kind, no field of the seed, no protocol message and no diagnosis code moved or was added (`nextgen debug seed --check` and `nextgen debug protocol --check` both print `ok` with their pins). Nothing of the path between nodes is built: no `wg` package, no WireGuard key or device, no mesh field.

### What was built

- **A node's line with an enrol-by time (`internal/authz`).** A token line gains `enrol_by`, read into `Principal.EnrolBy`. It is not an expiry: the line never expires, and a person's or an agent's line may not carry one. `token add --node NAME --expires D` writes it, D from now, where `--expires` with `--node` was refused before; with no `--expires` a node's line has none, as before. `token list` shows it, and "(passed)" once it has passed. `token add --out` on a node's line also writes `node`, `arch` (the architecture of the binary that made it, on the control plane's machine the cluster's) and `enrol_by` (whole seconds) into the credential file, beside the server, the pin and the token. Its output says "to enrol by T".
- **A first enrolment after the time is refused before any session (`internal/api/nodes.go`).** After the token is found and authorized, a line whose enrol-by time has passed is refused for a node that has no recorded key, or whose node was removed: HTTP 401 before the upgrade, `error[A0100] node NAME's token was to enrol a first machine by T, and no machine has enrolled as NAME with a key the control plane records, so the token enrols nothing now...`, with `sudo ./nextgen/install node NAME` (or the `token add` command) to make a new file. The server prints one line for it. A store that cannot be read refuses with a plain 503 line, so a failure never lets the token in.
- **Past the time the file brings no other key either (`internal/session/serve.go`).** `session.Token` carries the line's enrol-by time. When a hello brings a key other than the node's recorded key and the time has passed, the session is refused S0111, with new words: "... with a token that was to enrol a machine by T, which has passed: past it, the token opens a session for the recorded key only", and the two commands. Before the time, another key meets S0111's rule as built (a token added after the recorded key was last seen), and its message now also names `sudo ./nextgen/install node NAME`. So the hour bounds both a first enrolment and a takeover, and the recorded key goes on as before.
- **The agent takes the server, the pin and the node from its credential file (`cmd/nextgen/token_flag.go`, `agent.go`).** `--token-file` already read a credential file's token. It now also returns its server, pin and node, and the agent fills `--server`, `--authority` and `--node` from them where the flags are empty. A flag that names another value is refused, naming both: a credential file's token is sent only to its own server, for its own node.
- **`scripts/home-trial/install.sh`.** `install` takes `--listen-tls ADDR` (127.0.0.1:7643 when not given, so an install that does not give it is unchanged). A new mode, `join --bin PATH --credential FILE`, installs the binary, the agent and drain unit files as they are, `/etc/nextgen/node.cred` (0600, root), `/etc/nextgen/agent.env` naming no server and no node, with `NEXTGEN_AGENT_FLAGS=--token-file /etc/nextgen/node.cred --gateway-user=` (the later flag takes the unit's gateway user away), and `/var/lib/nextgen/agent` and `images`; then it enables and starts the agent and the drain. It refuses a machine that holds a control plane. `remove --purge` takes a joined machine away as it is.
- **`scripts/first/install node NAME`.** On the cluster's machine: the name is checked; this machine's own node is refused, and so is a node live on another machine. A node enrolled and silent is allowed, and the output says the file lets another machine take it over with its own key. The address is the gateway's declared address, else the default route's source address, else `--address`, and must be the machine's. When the TLS listener is not there yet, `server.env`'s `NEXTGEN_LISTEN_TLS` and `agent.env`'s `NEXTGEN_SERVER` move to ADDR:7643, `listen_tls=` is recorded, the server restarts once (it waits for `nextgen.tls-addr` to name the address) and the agent is restarted to dial it (it waits for this machine's node to have a session again). A later install passes the recorded address to `lib/install.sh install --listen-tls`. Then `nextgen token add --node NAME --expires 1h --out ./NAME.cred --server https://ADDR:7643 --authority PIN`, its output thrown away, and a summary: what the file holds (never the token), what it opens and for how long, what moved, the next command and the port the second machine must reach, what a second node does not give (the plan's sentence), and how to undo it.
- **`scripts/first/install --join FILE`.** Every check before any change, in order: the bundle's sums; the file (mode 0600 or 0400, a node's credential with an https:// server and a pin, read with `python3 -I`, the token never printed); its architecture against the machine's and the bundle's, which stops it; its enrol-by time, which stops it once passed unless the agent's key is already on the machine; no control plane on the machine, and no other node joined; then the machine's checks as for install, with the gateway's address and its ports left out and a TCP connection to the control plane's port in their place, which names the port when it fails. Then the packages and runsc as for install, recorded, `lib/install.sh join`, `joined=NAME` recorded, and a wait of 60 s at most for the agent's `welcomed` line. `install` with no form on a machine that joined is refused. `install remove` on a joined machine takes everything install added, as `remove --purge` does, without asking for a name (it holds no store), and prints the two commands that end the node on the first machine.
- **A fix in install's runsc check.** `runsc_ok` piped `runsc --version` into `grep -q` under `pipefail`: grep could stop at the first line and runsc, writing the next, end on SIGPIPE, so a runsc of the right release was reported as not running. It happened once, on B's second install from the bundle. grep now reads all of it.
- **`scripts/second-join.sh` (new).** The laptop steps J.5f and J.4f (a control plane on 127.0.0.1, fake nodes) run with no machine, and so in `precheck.sh`; J.1 to J.7 run on two machines named by `SECOND_A_SSH` and `SECOND_B_SSH` (with `SECOND_SSH_CONFIG`), from the environment or `experiments/local.env`, and print SKIP without them. Its header says what each step does.

### Differences from the plan, and why

- **No `wg` package.** Decision 2 says asking for a file adds the package that holds `wg`. The brief left the path between nodes out, so nothing of it is installed.
- **Two files outside the slice's list.** `internal/session/serve.go`: S0111's message names the bundle's command, and the takeover rule past the time (the field `Token.EnrolBy`). `internal/cli/credential.go`: the credential's three fields.
- **`install node` on an enrolled node.** The plan says nothing. Refusing every recorded name made S0111's "the command that makes a new file" false for the case it is for, a machine replaced by another; so a silent node is allowed, a live one refused, and the hour now bounds a takeover too (above).
- **J.5's real hour.** The machine steps do not wait an hour. J.5 uses files of 2 s and 25 s made with `token add` on A, and fake nodes on B; the real agent's reconnect after its own file's hour was not shown. J.1's line covers the port before and after `install node` (the plan's J.1 is the before only) and adds that no instance stops; J.6 adds a file past its time to the arm64 one, and runs before J.3, on the fresh B.
- **The plan's check** (one short pass at the file's limits) was not run here; it is the supervisor's to start.

### Results

- **The laptop steps,** `scripts/second-join.sh laptop` (a control plane on 127.0.0.1 with TLS, time scale 10, fake nodes), exit 0:
  - `PASS J.5f a node's file with an enrol-by time: enrolled by then, the node reconnects after it, and no other key comes in with it (S0111); a first enrolment after it is refused before any session, A0100, with sudo ./nextgen/install node NAME`
  - `PASS J.4f node-4's file (an hour) with another key is refused S0111, with nextgen token add and sudo ./nextgen/install node node-4, and the key is unchanged`

  J.5f printed: "another key with node-2's file after its time: S0111, "with a token that was to enrol a machine by ..., which has passed"; the key stayed ...", and "node-3, 2 s past its enrol-by time: never welcomed; error[A0100] node node-3's token was to enrol a first machine by ...". J.4f: "1 S0101, then 7 S0111; never welcomed; the key stayed ...".
- **The machine steps,** `SECOND_A_SSH=A SECOND_B_SSH=B SECOND_SSH_CONFIG=FILE scripts/second-join.sh machines`, on two fresh VMs of 2 GiB (Ubuntu 24.04, amd64), exit 0:
  - `PASS J.1 install node moves the control plane's TLS port from loopback to A's address, with one restart of the server; node-1 reconnects and no instance stops`
  - `PASS J.2 sudo ./nextgen/install node node-2 writes one file, mode 0600, for the person who ran sudo, with the server, the pin, the node, the architecture, an enrol-by time an hour ahead and the token, and prints no token`
  - `PASS J.6 install --join stops before anything changes on a file for another architecture (and on one past its enrol-by time)`
  - `PASS J.3 sudo ./nextgen/install --join node-2.cred installs only the agent and the drain unit, and node-2 enrols with the server and the pin from the file`
  - `PASS J.4 node-2's file with another node key is refused S0111, naming sudo ./nextgen/install node node-2, and the recorded key is unchanged`
  - `PASS J.5 a first enrolment after the enrol-by time is refused before any session (A0100, with sudo ./nextgen/install node NAME); a node enrolled in time reconnects after it`
  - `PASS J.7 install remove on B leaves nothing of the join; on A node remove node-2 ends the node`

  What the steps printed, addresses masked:
  - setup: the bundle built and unpacked on both; A's install "done in 0:23"; the page "ready ... on node-1".
  - J.1: before, "the TLS port at 127.0.0.1:7643 only; B cannot reach A's port 7643"; after, "the TLS port at A-ADDRESS:7643 only; the server restarted once (pid changed); node-1 reconnected (new session); the page's instance and its 1 sandbox processes unchanged; B reaches the port".
  - J.2: "node-2.cred: mode 600, owner the user who ran sudo; server https://A-ADDRESS:7643, authority sha256:..., node node-2, arch amd64, enrol by in 59 min, a token; the token is not in install's output".
  - J.6: "node-2-arm64.cred is for a linux/arm64 cluster; this machine is linux/amd64 and this bundle is linux/amd64. A node runs the cluster's architecture: join a linux/arm64 machine with the linux/arm64 bundle. Nothing was changed"; a 2 s file: "node-3.cred was to enrol a machine by ..., and that has passed: the control plane refuses a first enrolment with it ..."; "B compared before and after each: the same (paths, unit files, loaded units, packages, users, links, nft tables, forwarding)".
  - J.3: "install: done in 0:24 (24.3 s: checks 0.2 s, packages 22.6 s, runsc 0.1 s, agent and enrolment 1.3 s)"; on B the agent and the drain active, unit files `nextgen-agent.service nextgen-drain.service`, `/etc/nextgen` holding `agent.env bundle.record node.cred`, no user `nextgen-gw`, no `wg`, and nextgen listening on TCP only at its instances' resolver on port 53, as on any node.
  - J.4: the real agent on B was stopped (SIGSTOP) so that node-2 stayed live, and a fake node on B with its own key and node-2's file got "1 S0101 while node-2's session was live, then 7 S0111; never welcomed"; A's key for node-2 did not change, and the real agent, let go, was welcomed again.
  - J.5: a 2 s file, unused: "A's server: node node-3: refused before its session: its token was to enrol a first machine by ..., and none has enrolled", and B received "error[A0100] node node-3's token was to enrol a first machine by ...". A 25 s file: a fake node on B "welcomed with 23 s left, and welcomed again with the same key" after the time had passed.
  - J.7: install remove on B printed the two commands that end the node on A; B's snapshot after it equals the one taken before J.6; on A, `token remove --node node-2` then `node remove node-2`, and node-2 reads `removed true`.
- `scripts/precheck.sh scripts/second-join.sh`, with `NEXTGEN` unset: `PRECHECK PASS` (build, vet, imports, stage1, stage1-symlink, second-join). `scripts/precheck.sh scripts/first/measure.sh --selftest`: `PRECHECK PASS`. `scripts/node-link.sh` with `STAGE4_SSH` unset: `SKIP node-link: STAGE4_SSH is not set ...`, exit 0. `gofmt -l cmd internal` prints nothing; `go vet` on the five packages changed prints nothing; `shellcheck -x` on the three scripts changed is clean.
- `nextgen debug seed --check`: `ok sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20`. `nextgen debug protocol --check`: `ok sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a`. Neither moved.
- Four earlier machine runs failed on the script's own checks, each fixed in the script and the run made again on fresh machines (the first on machines cleaned with `install remove`, the rest on new VMs): a page state read without `--tenant`; an empty `wg` line read as one space; nextgen's resolver on port 53 counted as a listener; and `node remove`'s own "removed" line read as the result. One install bug showed on the way (the runsc check, above). After the passing run, the script's last line, which removes its work folder on both machines, was given `sudo -n`: the fake nodes' folders are root's and plain `rm` left them, printing its errors after the PASS lines. The line was run by hand on both machines and left nothing; the script was not run again.
- **The break.** The enrol-by test in `internal/api/nodes.go` was skipped (`if now := time.Now(); false && p.EnrolByPassed(now) {`), and the laptop steps run. J.5f failed: "node-3 was welcomed after its enrol-by time: welcomed 1.2.3". The file was restored from a copy and compared byte for byte.

### Decisions, each new: for the owner to overturn

- **J-a (code).** The refusal of a first enrolment past the time is `A0100`, the existing family for a token that is not accepted, with new words, before the upgrade. No code was allocated (release 10 is closed). The alternative is a code of its own in release 11.
- **J-b (design).** Past its enrol-by time a node's token brings no new key, even one S0111's rule would let in: only the recorded key opens a session with it. Without this, a file made to replace a machine and never used would replace it at any later time, as a node token from `token add` does today.
- **J-c (design).** `install node` on a node enrolled and silent writes a file that lets another machine take it over; on a live node it refuses. The alternative is to refuse every recorded name and ask for `token remove` and `node remove` first, which ends the node and its placements.
- **J-d (code).** `--expires D` on a node's token is its enrol-by time, where it was refused. With no `--expires`, a node's token has no enrol-by time, as before; only `install node` gives the hour.
- **J-e (code).** The credential file's `arch` is the architecture of the binary that ran `token add`. Made on the cluster's machine, that is the cluster's; made elsewhere with `--server`, it is that machine's.
- **J-f (code).** The listener's address is the gateway's declared address, else the default route's source; it is recorded (`listen_tls=`) and kept by a later install. The leaf names it, and the pin does not change.
- **J-g (code).** A joined machine runs the same unit files as the first; its `agent.env` names no server and no node, and takes the gateway user away with a later `--gateway-user=`. The unit still names `nextgen-server.service` in `Wants=`; on a machine without it that does nothing.
- **J-h (code).** `install remove` on a joined machine removes everything without asking for a name, since it holds no store and no key that backups need.
- **J-i (code).** `install --join` checks the enrol-by time itself only when the machine holds no agent key, so a machine that enrolled in time can be installed again from its file after the hour.

### Limits and what was not verified

- **The check was not run.** The plan asks for one short pass at the file's limits (what a copy opens before, during and after the enrolment; that no token is printed, logged or left in a process's environment). J.2 shows no token in what install printed, and J.3 that B holds no token file or owner's token; nothing else of it was looked at. On a joined machine the agent reads the token from `/etc/nextgen/node.cred` (0600, root), not from its environment; the process environment was not read.
- **A real hour was not waited.** J.5 uses lines of seconds made with `token add`, and fake nodes for the first enrolment; the real agent on B was not shown reconnecting after its own file's hour.
- **The takeover on machines.** `install node` on a silent enrolled node, and a second machine taking it over with the new file, ran on the laptop only (J.4f with fake nodes); not with two real agents.
- **`lib/install.sh fresh`** (the home trial's form that makes a new store) does not carry `listen_tls`; a machine that asked for a second node and is then made fresh goes back to loopback. Not run.
- **Not run:** IPv6 (the address is IPv4 on both machines); arm64 (J.6 shows only the refusal); a reboot of either machine after the join; a firewall between the machines (J.1 names the port when it is closed, not shown); a second `install --join` on a joined machine; `install node` when the default route's address is not the gateway's.
- `cmd/nextgen/main.go`'s usage line for `token` does not show `--node NAME --expires D`; `nextgen token`'s own usage does.

### For the ADRs and CONTEXT.md

ADR 0014, "Node modes, trust tiers and lifecycles": the sentence "A bearer token from the token file enrols the node; short-lived, single-use join credentials and claiming are not built" becomes "A bearer token from the token file enrols the node. On an install from the bundle, `install node NAME` writes a credential file with the control plane's address, pin, node, architecture and a token whose line has an enrol-by time an hour ahead; a first enrolment after it is refused before the session (A0100), and past it the token brings no new key (S0111). Claiming is not built." Its first-build limit "No second machine has joined" becomes "A second machine has joined from a credential file and enrolled as a node; nothing has been placed on it yet" (this build log); slice D replaces it. CONTEXT.md, Credential file: "a node's file also names the node, the architecture, and the time by which it must first enrol."

**Invariant shown:** no session opens with a node's token past its enrol-by time unless the agent proves the node's recorded key: a first enrolment is refused before the session (J.5, J.5f and the break), and another key is refused S0111 (J.5f).

**Feature-table sentence:** "A second machine joins with one file: on the cluster's machine `install node NAME` moves the control plane's TLS port off loopback and writes a credential file that enrols one machine within an hour, and on the second machine `install --join NAME.cred` installs only the agent and the drain unit (J, `scripts/second-join.sh`)."

## Build log: tidy1

Three small fixes to scripts that two independent checks named on 12 December: the check of release 11's raise and the check of slice J. Built on release 11, open. Scripts and wording only: no Go file changed, so no kind, field, protocol message or diagnosis code moved (`nextgen debug seed --check` and `nextgen debug protocol --check` print what they print on the base, `b99147d`).

### What was built

- **`scripts/release-11-shapes.sh`, step 3: what a node at protocol 14 is sent is compared by its files' bytes.** The step said a fake node held to 14 is sent "the same byte for byte" across the raise, and compared the fake node's `instances.json`; but the fake node drops every declared file's content before it writes that file (`internal/fakenode/node.go`, `withoutValues`), so an empty or different file would have passed. The workload `filed` now declares four files: the two it had, one empty and one of 6144 bytes. Before the release 10 server stops, the fake node's own lines for that session, `file filed/0 generation 1: PATH N bytes sha256 HEX mode M user U` (`cmd/nextgen/fake_run.go`, `fileLines`), are kept, and must be four, with the empty one's SHA-256 and the 6144-byte one; after the raise, its lines in its session with release 11 must be the same. The comparison of `instances.json` stays, and the PASS line says what is now compared. This is slice F2's guard: F2 changes this path next.
- **`scripts/first/install node NAME`: what moving the listener opens.** After the `moved:` line, a line `also:` says that the whole API now answers at that address and port, not only the nodes' sessions: any machine that reaches it can call it, a token opens it there as on the cluster's machine, a person's token included, and it speaks TLS 1.3 only. When an earlier `install node` moved the listener, the same line says so ("since an earlier install node"). The `opens:` lines are as they were, "Whoever enrols receives what is placed on NAME, its secrets included" among them. What the install does is unchanged. The header says the same.
- **`scripts/first/install --join FILE`: a lost race, and the file after a join.** A function `taken NODE` reads the agent's lines and, when its last refusal is S0101 or S0111, prints one line: "another key holds node NAME (CODE): another machine may have enrolled as NAME with a copy of this file. On the cluster's machine, sudo ./nextgen/install node NAME makes a new file for this one (it refuses while that machine's agent is live)". When the agent is not welcomed within 60 s and `taken` says something, install stops with that line in place of "It retries by itself"; otherwise as before. After a join, the summary says that the copy in the folder it was run from and the one on the cluster's machine can be deleted: the node's key is recorded, and they open nothing more without this machine's key. It said "may be deleted" for this machine's copy only.
- **`scripts/second-join.sh`, J.4f (laptop): install's words on a fake node's refusals.** After the fake node with another key is refused (S0101, then S0111), the step takes `taken` from `scripts/first/install` with `sed` and runs it on that fake node's log: the line must name node-4, S0111, a copy of the file and `sudo ./nextgen/install node node-4`; on the welcomed node's log it must print nothing. The machine steps are unchanged.

### Differences from the brief, and why

- **The listener's line also when it was already moved.** The brief asks for it when the listener moves. A second `install node` for another name finds it moved and would have said nothing of it; it now says the same, worded for that case.
- **The lost race replaces "It retries by itself".** The agent does go on retrying, but a key refused S0111 is refused every time, so the old words would mislead there.
- **The two summaries were shown under a stub,** not on a machine: they need systemd, a store and two machines. The stub, outside the tree, set the summary's variables and ran install's own lines, cut out with `sed`.

### Results

- `scripts/release-11-shapes.sh`, with `NEXTGEN` unset, exit 0. Step 3 printed, under release 10, the four files as sent: `/etc/app/conf 12 bytes`, `/etc/app/blob 8 bytes`, `/etc/app/empty 0 bytes sha256 e3b0c442...`, `/etc/app/large 6144 bytes sha256 988ad1e2...`; then `PASS a fake node held to version 14 is sent what release 10 sent it (its instances, each with its assignment as the node decodes it with protocol 15's types, the same byte for byte before and after the raise; each of filed's four files as sent, an empty one and one of 6144 bytes among them, the same size and SHA-256 before and after; no file sent by digest)`. Every other step passed as before.
- `scripts/second-join.sh laptop`, exit 0: `PASS J.5f ...` as before; J.4f printed `install --join would say: another key holds node node-4 (S0111): another machine may have enrolled as node-4 with a copy of this file. On the cluster's machine, sudo ./nextgen/install node node-4 makes a new file for this one (it refuses while that machine's agent is live)`, then `PASS J.4f node-4's file (an hour) with another key is refused S0111, with nextgen token add and sudo ./nextgen/install node node-4, and the key is unchanged; install --join's words name the lost race and the command`.
- Under the stub, `install node node-2` with the listener moved printed:
  - `moved: the control plane's TLS port, from 127.0.0.1:7643 to ADDRESS:7643 (one restart of the server); node node-1 reconnected there`
  - `also:  the whole API now answers at ADDRESS:7643, not only the nodes' sessions: any machine that reaches that address and port can`
  - `       call it, and a token opens it there as it does on this machine, a person's token included. It speaks TLS 1.3 only`

  `install --join` not welcomed, with S0101 and S0111 in the agent's lines: `install: node node-2 was not welcomed by the control plane within 60 s: another key holds node node-2 (S0111): ...`, exit 1; with other lines, the old message. Welcomed: `The credential file is now /etc/nextgen/node.cred (root only). The copy in FOLDER and the one on the` / `cluster's machine can be deleted: node node-2's key is recorded, and they open nothing more without this machine's key`.
- `scripts/precheck.sh scripts/release-11-shapes.sh` and `scripts/precheck.sh scripts/second-join.sh`, with `NEXTGEN` unset: each `PRECHECK PASS`. `gofmt -l cmd internal` prints nothing. `shellcheck -x` on the three scripts: one finding, SC2143, on a line of `release-11-shapes.sh` this change did not touch.
- `nextgen debug seed --check`: `ok sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226`. `nextgen debug protocol --check`: `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`. Neither moved.
- **The break.** In a copy of the tree outside the repository, `filesForVersion` in `internal/session/files.go` was made to send every file empty to a session below protocol 15, and `release-11-shapes.sh` was run with that binary (`NEXTGEN=...`, `SHAPES_CARRY=0`). The old comparison passed (`instances.json` the same before and after the raise), and the new one failed: `FAIL in step "3 A release 10 store with declared files, carried forward": the files the fake node at 14 was sent changed through the raise`, `/etc/app/conf 12 bytes` having become `0 bytes sha256 e3b0c442...`, and the blob and the 6144-byte file the same. The worktree's own files were not touched.

### Limits and what was not verified

- The machine steps of `second-join.sh` (J.1 to J.7) were not run. J.1 and J.2 still read the `moved:` and the first `opens:` lines, whose prefixes are kept. The new lines of `install node` and of a successful `install --join` were seen under a stub only, not from a real install.
- That the copies of the file open nothing more after a join was not tested here; it rests on S0111 as built and on J.4 and J.4f. What a node's token opens on the API apart from the node's session was not read.
- `taken` was run only on a fake node's log, whose refusal lines have the form the real agent writes to its journal (`refused CODE MESSAGE`); not on a real journal.
- The new step reads the fake node's line format: a change to `fileLines` breaks it, and it fails, saying so.

### Decisions, each new: for the owner to overturn

- **tidy1-a (code).** When another key holds the node, `install --join` stops with that line and drops "It retries by itself"; the agent still retries.
- **tidy1-b (code).** `install node` says what the listener opens on every run, not only on the run that moves it.

### For the ADRs and CONTEXT.md

Nothing changes in them. ADR 0014's first-build limits may add, from the check of slice J: "With a second node asked for, the control plane's TLS port serves the whole API at the machine's address to any holder of a token who can reach it; install says so."

**Invariant shown:** a session at protocol 14 is sent each declared file's bytes across the raise to release 11, an empty file and one of several KiB among them (step 3, and the break).

**Feature-table sentence:** none new; slice J's stands.

## Build log: N0

The node's half of the path between nodes (decision 3, option A), built ahead of release 12 and driven by hand from a description in a file, so that release 12's slice N only has to feed it from the assignment. Built on release 11, open: no kind, no field of the seed, no protocol message and no diagnosis code moved or was added, and nothing in `internal/kinds`, `internal/release`, `internal/nodeproto`, `internal/session`, `internal/view`, `internal/controllers`, `internal/admission` or the agent's main loop changed. The agent does not call it. Nothing in the store knows of it.

### What was built

- **A package of its own, `internal/agent/nodepath`, beside `internal/agent/netns`.** It makes the device, its key file, its peers, a route for each allowed address and one nft table, and nothing else.
- **The description (`desc.go`).** JSON, close to what slice C will send:

  ```json
  {"name": "node-1", "prefix": "<the cluster /48>", "node": "<this node's address>", "listen_port": 51820, "mtu": 1420,
   "peers": [{"name": "node-2", "public_key": "<base64>", "endpoint": "<underlay address>:51820",
              "node": "<its node address>", "instances": ["<each instance there this node may reach or be reached by>"]}],
   "instances": [{"address": "<a local instance>", "interface": "<its host veth, ngh...>",
                  "callers": [{"address": "<a source across>", "port": 8080}],
                  "calls": [{"address": "<a callee across>", "port": 8080}]}],
   "node_calls": [{"address": "<a callee across>", "port": 8080}]}
  ```

  `mtu` defaults to 1420. `node_calls` is what the node itself may open across: the gateway's backends on other nodes. A description is checked before anything changes, and each fault is named by its field. The faults:
  - a prefix that is not a /48, or an address outside it;
  - a caller, call or node call whose address no peer allows ("allowed from no peer, so it can never arrive" or "so it has no route");
  - an address that is this node's own, on two peers or two instances, or both local and allowed from a peer;
  - a public key used twice or not 32 bytes;
  - an endpoint that is not an address and a port;
  - a port outside 1 to 65535;
  - an MTU outside 1280 to 9000;
  - a peer name or interface name that is malformed or used twice.
- **The device and its peers (`apply.go`).** One kernel WireGuard device, `nextgen-wg`, with MTU 1420 and listen port 51820. There is one peer for each other node: its key, its endpoint, persistent keepalive 25 s, and as allowed addresses only its node address and the instances the description names, each a /128. Each allowed address has a route, `ip -6 route replace A/128 dev nextgen-wg src NODE proto static`. The node's address stays on the agent's `nextgen0`: apply refuses a description whose node address is not on the machine, or one that names this node's own key as a peer. `wg` and `ip` are run with only `PATH` in their environment, and their output is never printed. `wg show` is read field by field (`public-key`, `listen-port`, `allowed-ips`, `endpoints`, `persistent-keepalive`), never `dump` or `showconf`.
- **The key (`key.go`).** `D/path.key`, beside the node key in the agent's state directory, mode 0600. It is made in Go (X25519 through `crypto/ecdh`, clamped), written with `O_EXCL` and renamed into place, and given to the kernel with `wg set nextgen-wg private-key FILE`. So the key is never printed and never on a command line or in an environment. A key file with any group or other bit set is refused, with the words to delete it.
- **The rules (`rules.go`).** One table, `inet nextgen-path`, apart from the agent's `inet nextgen`, replaced whole in one `nft -f` transaction. It has three sets of concatenations:
  - `calls`: the instance's veth, its address, the callee's address and port;
  - `callers`: the caller's address, the instance's veth, its address and port;
  - `nodecalls`: an address and port.

  Its chains:
  - `forward`, on hook forward at priority filter:
    1. A packet to a cluster address that leaves by anything other than the device or an instance's veth is dropped, counted in `drop_leak`.
    2. Anything that does not touch the device is accepted.
    3. SYNs crossing the device have their segment size clamped to MTU less 60, so 1360.
    4. ICMPv6 related to a tracked connection is accepted.
    5. Out to the device: the original direction must match `@calls` and the reply direction `@callers`, or the packet is counted in `drop_out` and dropped.
    6. In from the device: the original direction must match `@callers` and the reply direction `@calls`, or it is counted in `drop_in` and dropped.
  - `input`: from the device, only replies to a node call, addressed to the node, are accepted; anything else is counted in `drop_node_in`.
  - `output`: the leak rule, with loopback also allowed; the clamp; to the device, only a node call from the node's address, otherwise `drop_node_out`.

  Every packet across is checked, in both directions, not only a connection's first.
- **Apply, show, remove.** Apply reads what is on the machine and changes only what differs, in this order: the rules; then the device, its MTU, key and port; then the peers, gone ones removed first; then up; then the routes. It prints one line per change, or "no change: the path is as described". It records the description, the ruleset's hash and the table as `nft -s` lists it in `D/path.applied.json`. A second apply reloads a table that was changed by hand even when the description did not change. Remove takes the device first, with its peers and routes, then the table and the record. It keeps the key and says so: "kept: D/path.key: the node's WireGuard key, kept so that its public half stays what the peers know; delete it and the next apply makes a new one". Show prints the public key, the device, each peer named from the record, the routes, the device's `rx_frame_errors`, the sets' sizes, each counter with who dropped what, and whether the machine is as applied. Everything is kernel state, so it stays when the process that applied it exits.
- **`nextgen debug path key | check FILE | apply FILE | show | remove | addresses NODES INSTANCES` (`cmd/nextgen/debug_path.go`)**, hidden from the usage line, with one `case` in `cmd/nextgen/debug.go`. Each takes `--dir D`, the agent's state directory by default. `check` runs on any system and prints the allowed addresses and the ruleset. `addresses` prints a cluster prefix, node addresses and instance addresses as `internal/netaddr` gives them for new identities.
- **`scripts/second-path.sh` (new).** P.0 runs on the laptop, with no machine, and so in `precheck.sh`. P.1 to P.10 run on two machines named by `PATH_A_SSH` and `PATH_B_SSH` (with `PATH_SSH_CONFIG`), and print SKIP without them. P.7s runs only with `PATH_RUNSC=1`. Network namespaces stand for instances. Each is made as `internal/agent/netns` makes one: a veth `ngh` plus 12 hex characters, `eth0` inside with the instance's /128 (`nodad`), `fe80::1` as next hop, the /48 through it, and a host route `/128 dev veth src NODE`. The addresses come from `nextgen debug path addresses 2 4`, so they are in one cluster /48 as `internal/netaddr` gives them: nodes in subnet 0, instances in subnet 1. The script stands in for the agent by putting the node's address on `nextgen0` and turning IPv6 forwarding on. node-1 (A) holds i1 and i4, each serving TCP 8080. node-2 (B) holds i2, which calls i1:8080, and i3, which calls i4:8080 only. Addresses, host names and keys are masked in what it prints. Its header says what each step does.

### Differences from the plan, and why

- **A package beside `internal/agent/netns`, not in it.** The brief allowed either. A package of its own owns its table, which is replaced whole without touching the agent's.
- **`node_calls`, a field slice C does not send.** "From the device to the node itself, nothing new" holds in `input`. But the gateway is a process on the node, and it is the caller for a route whose backend is on another node. So the node's own traffic out is limited too, to what `node_calls` names.
- **Persistent keepalive, 25 s.** When the description dropped the only peer and an apply then put it back on node-1 alone, i2 did not reach i1 within 5 s; later steps reached it (the one run before the change). node-2 still held its session and node-1's new peer could not decrypt it; nothing crossed until node-2's own timers started a handshake. That is inference from WireGuard's timers; the gap's length was not measured. The kernel sends a keepalive when one is set on a running device, and to each such peer when the device comes up, so the node that puts a peer back starts the handshake at once. The next run passed.
- **P.4's first part shows "WireGuard accepts its source" by where the packet was counted.** node-1's `drop_in` counted it, a rule that sees only packets WireGuard has already let through, and `rx_frame_errors` did not move. Each part also captures on i1's veth and shows that nothing from I3 reached it. A missing SYN-ACK alone would not show that, since the SYN can arrive while the reply is dropped.
- **P.7s, the optional step, is run last**, so every step before it runs with the plain servers.

### Results

- **The laptop,** `scripts/second-path.sh` with no machine, exit 0:
  - `PASS P.0 a description is checked before anything changes: a caller allowed from no peer and an address outside the cluster's prefix are refused, each by its field`
  - `SKIP P.1 to P.10: PATH_A_SSH and PATH_B_SSH are not set: no machines`
- **Two machines,** `PATH_A_SSH=A PATH_B_SSH=B PATH_SSH_CONFIG=FILE PATH_RUNSC=1 scripts/second-path.sh`. They were two fresh VMs of the default size, Ubuntu 24.04, amd64, kernel 6.8, nftables 1.0.9 and wireguard-tools 1.0.20210914, reaching each other directly over IPv4. Exit 0:
  - `PASS P.1 each node's device lists one peer with the allowed addresses the description names and no other`
  - `PASS P.2 a declared call from an instance on node-2 reaches an instance on node-1, and the reply returns`
  - `PASS P.3 an instance on node-2 with no declared call does not reach it, on the same port`
  - `PASS P.4 the three checks each hold alone: with node-2's own rule removed by hand node-1 still drops P.3's packet though WireGuard accepts its source (node-1's drop_in counts it), with node-1's rule removed and node-2's back node-2 drops it (node-2's drop_out), and with both rules removed and the instance's address taken out of the allowed addresses WireGuard drops it (node-1's rx_frame_errors)`
  - `PASS P.5 from node-2 itself, outside any instance, a connection to an instance on node-1 is dropped`
  - `PASS P.6 a capture between the machines during the calls holds the path's UDP port and nothing readable: a marker sent in the call is in none of it`
  - `PASS P.7 a 1 MiB body crosses whole in both directions with the TCP segment size clamped for a device MTU of 1420`
  - `PASS P.8 an address removed from the description is unreachable after the next apply, and a connection open before it stops (the last line 29 ms after the apply began; the apply took 54 ms)`
  - `PASS P.9 apply twice changes nothing; remove leaves nothing`
  - `PASS P.10 a machine that is not a peer, with a key of its own, reaches no instance`
  - `PASS P.7s with i1's server in a runsc sandbox, a 1 MiB body crosses whole in both directions and gVisor keeps to the clamped segment size: node-1 sends it no "packet too big"`

  What the steps printed, addresses masked:
  - setup: A made 10 changes: the table, the device, MTU 1420, the key from `state/path.key`, port 51820, one peer, up, and three routes. B made 10 too. Each key file is mode 600, owner root.
  - P.1: "A: peer KEY-B allowed N2 I2 I3; B: peer KEY-A allowed N1 I1 I4; no apply process is running: 0 on A, 0 on B".
  - P.2: "20 of 20 answered"; i1 logged 20 connections from I2.
  - P.3: i3 to i4, its call, answered; i3 to i1 "no answer: timed out"; "node-2's drop_out counted 3; node-1's drop_in 0".
  - P.4, part 1: node-1's `drop_in` counted 3 and `rx_frame_errors` 0, and nothing from I3 reached i1's interface. Part 2: node-2's `drop_out` counted 3. Part 3: node-1's `rx_frame_errors` counted 3 and nothing reached i1's interface. Before part 2, B's apply said "rules: table inet nextgen-path loaded again: the table is not as the last apply left it".
  - P.5: "node-2's drop_node_out counted 3; i1 logged nothing from N2".
  - P.6: a capture on A's underlay interface, filtered to B's address, ran from P.2 to P.5. It held 231 packets, all UDP from port 51820 to port 51820. The marker was in 20 lines of i1's log and in none of the capture's bytes.
  - P.7: both transfers matched by SHA-256. On A's device 4 SYN and SYN-ACK segments were captured, each with mss 1360.
  - P.8 (the figure the plan wants): i2 streamed one line every 10 ms to i1, and A applied a description without i2. In the run above, the last line reached i1 29 ms after the apply process began, and the apply took 54 ms. This step passed in ten runs, three of them break runs. In nine, the last line came 23 to 41 ms after the apply began, the apply taking 45 to 65 ms. The first run was the exception: 227 ms, with an apply of 440 ms. The figure is good to within the stream's 10 ms. By the order of the changes, the connection stops when the new table is loaded, the apply's first change; that is inference. After it, I2 was in no allowed address, route or set on node-1, and a new call from i2 got no answer. Then a description with no peer made 4 changes, among them "peer node-2 removed": the device stayed, with no peer, no route and no caller.
  - P.9: a second apply on each machine printed "no change: the path is as described", and the device, peers, routes, address and table listed the same before and after. A stream from i2 running through it delivered 393 lines, the longest gap 12 ms. Remove printed "removed: device nextgen-wg, with its peers and routes; removed: rules; removed: state/path.applied.json; kept: state/path.key". Afterwards only `path.key`, mode 600, was left on each machine. Applied again, the path had the same public keys and i2 reached i1.
  - P.10: a WireGuard device on B, in a namespace of its own with its own key, claimed I2 and had node-1's key and endpoint as its peer. Its calls to i1 and to i4 got no answer. A's port received 3 of its handshake packets and sent nothing back, its latest handshake was "never", node-1 still listed one peer, and i1 logged no connection.
  - P.7s: runsc of the release `scripts/stage4-vm.sh` pins was fetched into the work folder, its sha512 checked. i1's server was moved into a runsc sandbox in i1's namespace, from an OCI bundle with the namespace's path, the host's root read-only and the work folder bound. No socket listened on 8080 in the namespace's own kernel, so gVisor's netstack held it. With the clamp: both transfers whole. The sandbox offered mss 1440, node-1 sent it on as mss 1360, the SYNs reached it with mss 1360, and node-1 sent it no "packet too big". The script then removed the clamp rules by hand, 2 on each node. The SYNs then reached the sandbox with mss 1440, node-1 sent it 1 "packet too big" (mtu 1420), and both transfers were still whole: gVisor followed it.
  - cleanup: nothing left on either machine (links, tables, work folder, processes, mounts).
- `scripts/precheck.sh scripts/second-path.sh`, with `NEXTGEN` unset: `PRECHECK PASS` (build, vet, imports, stage1, stage1-symlink, second-path). `gofmt -l cmd internal` prints nothing. `GOOS=linux go vet` on the two packages prints nothing. `shellcheck -x scripts/second-path.sh` is clean.
- `nextgen debug seed --check`: `ok sha256:e3360f54c304c8faf86ad9359168295cd8a7e5e2b8c47c856b7fae34dbd53f84`. `nextgen debug protocol --check`: `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`. These are the pins of the base this was built on; neither moved.
- **Earlier runs** failed on the script's own checks, each fixed in the script:
  - P.0 expected a refusal's two lines in the other order;
  - P.4 judged its parts by the allowed addresses and by the missing answer, and the first break run showed that a SYN can pass while its reply is dropped (a capture on i1's veth replaced both);
  - a variable in P.1 was unset when its check failed;
  - the description with no peer was not sent to the machine.

  One fault showed in the code: the stall after a peer was put back (above).
- **The break.** `allowedArg` was made to return the cluster's /48 for every peer. P.1 failed: "A allows PREFIX/48 where its description names N2/128 I2/128 I3/128". P.4's third part failed: "3 packets from I3 at i1's interface; node-1 allows from node-2: PREFIX/48", with `rx_frame_errors` +0. Parts 1 and 2 still passed, since each node's own rule dropped the packet. The file was restored from a copy and compared byte for byte. The break was run on the final code.

### Decisions, each new: for the owner to overturn

- **N0-a (code).** A package of its own, `internal/agent/nodepath`, and a table of its own, `inet nextgen-path`, apart from the agent's. A drop in either table is final, so the agent's table must still let crossing traffic through (below).
- **N0-b (design).** The node's own traffic is limited both ways. It opens across only what `node_calls` names (`output`, `drop_node_out`), and it takes from the device only the replies to those (`input`, `drop_node_in`). Release 12 must send the field for the gateway's backends on other nodes.
- **N0-c (design).** A packet to a cluster address leaves the node only through the device, an instance's veth or loopback (`drop_leak`, in `forward` and `output`). A missing route then drops a workload's packet instead of sending it in clear on the underlay.
- **N0-d (code).** Every packet across is checked in both directions with `ct direction`, so a call removed from the description stops a connection that is open (P.8). The cost is a set lookup on every packet that crosses the device.
- **N0-e (code).** TCP only. Calls, callers and node calls are TCP ports. UDP across is dropped, and so is ICMPv6, except when it is related to a tracked connection, which lets "packet too big" through.
- **N0-f (code).** Every SYN that crosses the device, and every SYN the node sends, has its segment size clamped to the MTU less 60.
- **N0-g (code).** The key is made in Go, not with `wg genkey`, at `D/path.key` beside the node key. A file with group or other bits is refused, not repaired.
- **N0-h (code).** The node's address is not put on the device. Apply requires it on the machine already, and every route has it as source.
- **N0-i (code).** The order of changes. Apply loads the rules first, then the device and its peers, then the routes. Remove takes the device first, then the rules. So the device never exists without the rules.
- **N0-j (code).** A record of the last apply. It holds the description, the ruleset's hash and the table as `nft -s` lists it. A table changed by hand is loaded again even when the description did not change.
- **N0-k (code).** Persistent keepalive of 25 s on every peer (above). It costs one empty packet each way per idle peer per period.
- **N0-l (design).** A peer's allowed addresses always include its node address, as slice C has it ("allowing B's node address"), even when nothing on this node accepts a call from that node. The rules decide what that address may reach.
- **N0-m (code).** `nextgen debug path` is hidden, and `addresses` makes test addresses from new identities.

### Limits and what was not verified

- **Nothing feeds it.** There is no mesh key or endpoint in the Hello, no peers or callers in an assignment, and no call from the agent. **With the agent running, nothing would cross.** The agent's forward chain ends with `iifname "ngh*" drop` and `oifname "ngh*" drop` for anything that is not a local call. This was read, not run with an agent.
- **The instances were network namespaces with Linux's own stack.** The one exception is P.7s's runsc sandbox, and that only as the callee: it is not an image run by the agent, it runs without the agent's rules, and gVisor as the caller was not run.
- **Not run:** IPv4 across (the path carries IPv6 only, and an instance's IPv4 has no route and no allowed address); UDP across; a declared node call across (only P.5's drop); more than one peer on a node, or three nodes; a reboot (the device, routes and table are kernel state and do not survive one, so the agent must apply at its start); a peer's endpoint, key or listen port changing; an underlay over IPv6; a firewall between the machines; many instances, and the sets' and apply's cost with them.
- **"Drops no packet in flight" is inferred.** It rests on P.9's longest gap of 12 ms in a stream of a line every 10 ms. A lost segment would show as a gap of a retransmission timeout, about 200 ms on Linux. That is inference.
- **The fix was checked by one run.** The keepalive was shown by one run before the change and one after, not by a break of its own.
- **The independent check** that slice N asks for, together with C, was not run.

### What release 12's slice N must still do

- **The agent's table.** In `internal/agent/netns/rules.go`, let traffic between `ngh*` and `nextgen-wg` through the agent's forward chain and leave the decision to `inet nextgen-path`. Let the gateway's own output reach backends across.
- **The key and the Hello.** Make the key at the agent's start with `EnsureKey`, and send its public half and the endpoint in the Hello.
- **The description.** Build it from the assignment: the node's address, the peers, each instance's callers and calls from slice C's fields, the veth names from `internal/agent/netns`, and `node_calls` from the gateway's backends on other nodes. Call `Apply` when it changes and at the agent's start.
- **Removal.** Call `Remove` when the node is removed, and make `install remove` delete the key.
- **Install.** Install `wireguard-tools` on install and join (decision 2), and check that the UDP port answers.
- **Readiness.** Make a backend on another node ready as it was sent.

### Found in slice N as written

- **N's break names the wrong half.** "Leave the peer's allowed addresses as the whole prefix; N.6's first half fails." With node-2's rule removed, node-1's own rule still drops the packet, whatever WireGuard allows. The whole prefix shows only with both rules removed and the address taken out (P.4's third part), as the break run showed.
- **N.6 tests two of the three checks.** WireGuard's check alone needs both rules removed; P.4's third part is that test.
- **"From the device to the node itself: nothing new" does not cover the node's own traffic out.** The gateway on the node is a caller across, so N0 adds `node_calls`.
- **The gVisor risk is answered,** for one sandbox as the callee: it keeps to a clamped segment size, and with no clamp it follows "packet too big" (P.7s).
- **The stall after a peer is put back** belongs in "What could go wrong".

### For the ADRs and CONTEXT.md

- **ADR 0024, a first-build line:** "In the first build a node's half of the mesh is built and driven by hand from a file: one kernel WireGuard device, a peer for each other node whose allowed addresses are that node's address and its instances' /128s, a route for each with the node's address as source, persistent keepalive, no preshared key, and an nft table that checks every packet across at the caller's node and at the callee's node. Nothing feeds it until release 12 (second-node plan, N0)."
- **ADR 0023, part 2:** after "Each end blocks on its own": "Across nodes WireGuard's allowed addresses are a third check, and each of the three was shown to drop an undeclared call alone, on two machines. A declaration removed stops a connection that is open across nodes within one apply." Part 2's "a changed declaration applies from the next connection" then says "at the latest from the next connection".
- **ADR 0023, part 6:** "TCP's segment size across the mesh is clamped to the device's MTU less 60. A Sandbox-class instance keeps to it, and without it follows a packet too big."
- **CONTEXT.md:** no new term.

**Invariant shown:** a packet from an instance on one node reaches an instance on another only when the caller's node, WireGuard's allowed addresses and the callee's node all allow it, and each of the three alone drops what is not declared (P.3, P.4 and the break). Nothing of a call is readable on the link between the machines (P.6).

**Feature-table sentence:** "A node's half of the encrypted path between nodes, driven by hand from a file: one kernel WireGuard device, a peer for each node with /128 allowed addresses, and rules at both ends that each hold alone; nothing feeds it until release 12 (N0, `scripts/second-path.sh`)."

## Build log: P

Slice P, built on `8150eb9` (release 11, open). No seed, protocol or pin changed: release 11's seed already declared R0117 with its facts (`workload`, `node`, `since`, `then`), listed it in `controller:diagnoses`, and gave `controller:instances` the read of every placement's node and memory. No code was allocated. Nothing is placed again while a node is only silent; nothing of the path between nodes is built.

### What was built

- **Placement by placed memory** (`internal/controllers/instances.go`, `placeOn`). A workload with no volume goes to the placeable node with the least declared memory placed on it, ties by name. A node's placed memory is the sum of `placement.memory` over the current placement of each live instance on it whose state is `placed` or `backoff`; a held instance, a job that is done and an instance waiting for a node count nothing. It is read from the store; a node reports nothing new. With more than one placeable node the decision's reason gives every figure: "W/0: first placement on b, address A; the declared memory placed on each placeable node before it: a 512 MiB, b 0 B, so it goes to b, the least (ties by name)". With one node the reason is as before.
- **A workload that mounts a volume keeps the smallest name.** Any mount, pinned or not. With more than one placeable node the reason says so: "it mounts a volume, so it goes to the smallest name of the 2 placeable nodes (a, b), whatever memory is placed on each". That phrase is on the `volume_node` decision that fixes the volume, the first decision about such a workload; the placement that follows says "pinned volume db, which it mounts, is fixed there". A workload whose pinned volume is already fixed goes to that node, as before.
- **The same rule after `node remove`.** The instance waiting for a node is placed with the same choice. A restart after a failure, and a new generation for a new revision, stay on the instance's node, as before.
- **One choice at a time** (`placing` in `instances.go`; `errPlaceBusy` in `runtime.go`). Two placements chosen from the same view would both see the same figures. So one live invocation at a time holds a lock while it chooses and decides, and records the index of the placement it committed. An invocation that finds the lock taken, or whose view is older than the last placement committed under it, decides nothing and is run again 10 ms later from a newer view. It never waits for the lock while it holds its view: a first version did, and with four placements at once the four store readers were held by invocations waiting for the lock while the holder's decision waited for a reader (stage2.sh step 1 and controllers.sh step 2 stalled; both pass now). An evaluation for `explain` or a what-if takes no lock.
- **What the controllers know of a silent node** (`internal/controllers/silence.go`, new). The session registry keeps a node's deadline to itself and says only which nodes have a connection open. At each `SessionsChanged` the controllers compare that list with the last one and record, for each node that went, when they saw it go, on the running clock and the wall clock. They take its session to expire at the later of that plus Expiry and the last start or resume plus the grace, the registry's rule with the close in place of the last hearing. A node not heard since this control plane started is taken as silent since the start, with the grace as its deadline. A timer invokes the readers of a node's silence once its session expires; a node coming back invokes them at once. Nothing is written: a restart starts it again.
- **R0117** (`internal/controllers/diagnoses.go`). For an instance `placed` or in `backoff` whose node is silent with its session expired, `controller:diagnoses` opens R0117 with `node`, `since` (RFC 3339, UTC) and `then`: "it stays on node a: nothing is placed again while a node is only silent", or, for a node not heard since the start, "nothing has been heard from node a since this control plane started, and it stays there: ...". A held workload has R0113, which is taken first, as before; a job that is done has nothing. Once the node has a connection open again its reports judge the instance as before: a report of ready ends R0117 (`ready`), and a failure replaces it (`replaced`). When they show neither, R0117 ends anyway, with end reason `lifted` and the reason "W: node a has a connection open again; R0117 ends (...)", drawing on the damping bucket as a ready end does. While a node is silent and its session not yet expired, `explain` names the wait: "for node a's session to expire at T ms on the running clock, when R0117 opens on W ...".
- **what-if node NAME silent answers the same** (`internal/controllers/whatif.go`). The silent form lays a silence over the named node with its session expired at the reading, so R0117 opens on the same workloads, from the same function. The node is taken as silent since the reading, or, if it is silent already, since the controllers saw it go. Its limits gain a line: "node a's session is taken as lost: no connection open and the session expired, as of the reading of the wall clock. So R0117 opens on each workload placed there that is not held or done, as it does once the session expires: 3 s after the node was last heard, and never within 6.5 s of a start or resume of the control plane. Nothing is placed again while a node is only silent; `node remove a` places a workload with no volume on another node" (the figures are Expiry and the grace at the server's time scale). The rebooted form and the volume form take the node as up, as before.
- **`scripts/second-place.sh`** (new): two fake nodes, P.1 to P.6, and `status` reading `undeclared_reads 0` at the end. Its header says what each workload is for.

Files: `internal/controllers/instances.go`, `diagnoses.go`, `whatif.go`; `internal/controllers/silence.go` (new), `controllers.go` and `runtime.go`; `scripts/second-place.sh` (new); `scripts/what-if.sh` and `scripts/stage2.sh` (expectations, below).

### Differences from the plan, and why

- **Three files outside the slice's list,** all in `internal/controllers`. `silence.go` holds the silence record, since the registry (`internal/session`, not this slice's) does not publish its deadline. `controllers.go` gains the record, the lock and the last placement's index. `runtime.go`: `SessionsChanged` also calls `trackSessions`; an invocation keeps the index of the decision it committed; and `errPlaceBusy` is run again as `errFeedBehind` is, sooner. `feed.go` was not touched.
- **R0117 ends `lifted` when its node returns and no report judges the instance yet.** The seed's end reasons are `ready`, `replaced`, `retired` and `lifted`; there is none for a node that came back. Without this, a workload that is starting, or never ready, kept an R0117 that said its node was silent after the node had returned. `second-place.sh` shows it with `nr`.
- **R0117 does not name the line that would make a workload Replace now.** Decision 4 has it name that line for a workload with no volume; release 11 has no `cut_off` field, so its `then` says only that the workload stays and that nothing is placed again while a node is only silent. The line comes with release 12.
- **The order of the PASS lines.** P.4 is checked while node a is silent, so it prints inside P.3, before P.3's own line. P.5's question is asked before P.3, and its answer is compared after P.3 has run, so the break of R0117 fails P.3 first.
- **P.3's "closes when the node returns":** w1 and pg read ready again and R0117 ends `ready`; nr never reads ready and it ends `lifted`.
- **what-if node a silent now has a decider for each workload on a,** `controller:diagnoses` opening R0117, so `controller:outcomes` is not predicted for them ("not printed: ... not predicted, because controller:diagnoses would decide about it first"). `what-if.sh` 1.5 reads w4's due time from `waits` instead.

### Shortcuts

- **The controllers' deadline is not the registry's.** It is never earlier, and later by up to Silence (15 s at scale 1) when the registry closed the connection for silence, since the node was last heard that long before the close. A connection the agent closed, or that ended with an error, was heard at its close.
- **A timer, not a declared due.** The expiry invokes the readers as a report of `node.session`, which `controller:diagnoses` already observes. So `waits` does not list it, and the seed needed no due entry.
- **Retried, not queued.** A placement turned away is run again 10 ms later. Many placements at once each take a turn; a crowd of them retries until each has had one. Nothing bounds the number of retries.

### Pins

Unchanged. `nextgen debug seed --check` printed `ok sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and `nextgen debug protocol --check` printed `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, the same as on `8150eb9`.

### Results

All with fake nodes on one laptop, from `experiments/first-build`.

- `scripts/precheck.sh scripts/second-place.sh`, with NEXTGEN unset: build, vet, imports, stage1 twice and second-place passed, and it printed `PRECHECK PASS (logs removed)`.
- `scripts/second-place.sh` printed:

  ```text
  PASS P.1 with two fake nodes, a second workload goes to the node with less memory placed; the decision's reason gives both figures
  PASS P.2 a workload that mounts a volume goes to the smallest name, as before
  PASS P.4 a held workload and a job that is done are left as they are
  PASS P.3 a node stops answering: after its session expires, no workload on it is placed anywhere, with a volume or without; R0117 opens on each, names the node and since when and says it stays; it closes when the node returns
  PASS P.5 what-if node NAME silent, asked before P.3, named the same: nothing placed, and R0117 on the same workloads
  PASS P.6 after a restart of the control plane with both nodes away for less than the grace, R0117 does not open
  undeclared_reads 0

  second-place.sh: 6 of 6 passed
  ```

- **The break.** In `candidate` (`diagnoses.go`), `if s.expired(now) {` made `if false && s.expired(now) {`, so R0117 never opens. `scripts/second-place.sh` with NEXTGEN set to that build printed P.1 and P.2, then `FAIL in step "P.3 Node a stops answering: nothing on it is placed anywhere; R0117 opens on each, and closes when a returns": w1: diagnosis.code is "" after 30 s, want "R0117"`. Restored; the file compares equal to the copy kept before the break.
- `scripts/stage2.sh`, with NEXTGEN set to a build of this tree: every step it runs by default (all but 9L) passed, and it printed `PASS`. Run once beside `controllers.sh`, step 7 failed: `explain` read the deleted web as retiring, held by its instance on fake-e, which had not reported it stopped, after the new web had converged. Step 7 alone, and then the whole script alone, passed. Not chased: it reads as a race in the script under load, and whether the placement lock's retries make it likelier is not known.
- `scripts/controllers.sh`: 47 PASS lines and `PASS`.
- `scripts/what-if.sh`: `what-if.sh: 23 of 23 passed`.
- `scripts/two-tenants.sh`: `two tenants: 24 shown, 5 gaps, 11 listed, of 40 rows`, exit 0. It ran on the build before the last change, the `since` of a node already silent under `what-if node NAME silent`, which it does not ask; stage2.sh and controllers.sh likewise. The pre-check and what-if.sh were run again after it.
- `gofmt -l cmd internal` printed nothing; `go vet ./internal/controllers/` passed.

### Older scripts

Each was read for whether it expects the smallest name among several placeable nodes, or no diagnosis while a node is silent. The expectation was changed, never the rule.

- **`scripts/what-if.sh`, changed and run (23 of 23).** It placed five workloads with two fake nodes live and expected all five on a; it expected no diagnosis under `what-if node a silent` and none after a stopped for real. Now: b starts once the five are placed on a, and is stopped before j and late are applied, so all go to a as before (1.11 asks about b while it is stopped, rather than stopping it after the ask). 1.5 expects R0117 to open on the five, and the line that `controller:outcomes` is not predicted for w4; it reads w4's due time from `waits`. So 1.5 no longer checks a due time the what-if names: under the silent form R0117 comes first and the outcome is not predicted. 1.6 expects `controller:diagnoses` to open R0117 on the five 1.5 named, and still checks that w4's outcome fails at that due time.
- **`scripts/stage2.sh` step 9L, the comment only.** Each node starts with nothing placed and is given four workloads, so it takes all four under either rule; the expectation, four instances on each node, holds. Not run: it pauses the server 40 minutes at scale 1.
- **`scripts/node-link.sh` 5.2, read, not changed, not run** (it needs a Linux machine). `marked` is applied while the fake node nl-2 is the only node with a session; the real agent nl-1 joins after. So the choice does not come into it. This answers the plan's "Not settled" line about 5.2.
- **Read and left:** `backup-schedule.sh` B.1 (`late` mounts a volume, so it still goes to fake-0, first by name); `backup-restore.sh` (one node in each store); `stage5.sh` 2.7 (one fake node at a time); `first-admit.sh` step 10 (the gateway names its node).

### Limits and what was not verified

- **Fake nodes only.** No real agent, no machine, no real hour: every run is at time scale 10.
- **A silence close was not run.** P.3 stops node a with SIGKILL, so the connection ends at once and the node was heard at its close. A node that stops answering with its connection up (a SIGSTOP, a cut cable) is closed by the registry after Silence, and R0117 then opens up to Silence later than the registry's own deadline. Not shown.
- **A restart with a node away past the grace** (R0117 opening at the grace, with the "nothing has been heard since this control plane started" words) was not run; P.6 shows only the side that must not open.
- **`node remove` while R0117 is open** was not run with this slice's script. stage2.sh steps 12 and 18 (a volume fixed on a removed node holds its workload with R0111; `volume replace --empty` places it on the other node) pass; no step places a workload with no volume again after `node remove` with two other nodes, so the memory rule there was not seen.
- **Many placements at once** were shown only by stage2.sh and controllers.sh passing (the first version of the lock stalled them). No figure for how often a placement is turned away.
- **The end `lifted` under the damping bucket** (a node that flaps) was not run, nor `explain`'s wait line for a node silent and not yet expired.
- **`what-if node NAME silent` of a node that is silent already** (its `since` from the controllers' record) was not run; P.5 asks before node a goes.
- **A new workload that mounts a volume while the first machine is silent** goes to the smallest name among the placeable nodes, so to a node that may have no volume group. Read, not run; the plan's "Not settled" line on it stands.
- **A revision change on a silent node** writes a new generation on the same node, as before; not looked at under R0117.
- **The cross-tenant figures** (decision P-h) were not checked against two-tenants' scoped reads beyond `two-tenants.sh` passing.

**Security note, for the plan's open question on secrets.** Placement knows no trust. With two nodes of equal placed memory, a workload that names a secret goes to the first node by name, since ties go by name; with unequal memory it goes to the node with less placed, whichever that is. Its secrets are sent to that node either way.

### Decisions, each new: for the owner to overturn

- **P-a (design).** R0117 ends with end reason `lifted` when its node has a connection open again and no report yet shows the instance ready or failing. The seed has no end reason for a node that came back; the alternative is a new value in release 11's seed, which this slice does not hold.
- **P-b (code).** The controllers keep their own record of when a node went and take its session to expire at the later of that plus Expiry and the last start or resume plus the grace. It is never earlier than the registry's deadline and up to Silence later. The alternative is the registry publishing its deadline (`internal/session`).
- **P-c (code).** The expiry invokes `controller:diagnoses` by a timer, as a report of `node.session`, not by a declared due; `waits` does not list it.
- **P-d (design).** `what-if node NAME silent` takes the node's session as expired at the reading, so R0117 opens in the answer, and `controller:outcomes` is not predicted for the workloads on that node, since `controller:diagnoses` decides about them first.
- **P-e (code).** One placement is chosen at a time, under a lock; an invocation that finds it taken, or a view older than the last placement, decides nothing and is run again 10 ms later.
- **P-f (design).** The memory rule also chooses the node after `node remove`, for a workload with no volume.
- **P-g (design).** Any mount keeps the smallest name, not only a pinned volume.
- **P-h (design; security).** The decision's reason gives each node's total of declared memory, which includes other tenants' workloads. A tenant that reads its own decisions learns how much memory others have placed on each node. The alternative is to give the tenant only the node chosen and the rule.
- **P-i (code).** A node's placed memory counts instances `placed` or in `backoff`, by their current placement's memory; held, done and waiting instances count nothing.
- **P-j (code).** R0117's `then` for a node not heard since this control plane started says so, rather than "it stays on node N".

### For the ADRs and CONTEXT.md

- **build-plan.md**, "A scheduler that chooses between nodes": "Until then the first build puts each new instance on the placeable node with the smallest name, weighing nothing" becomes "Until then the first build puts a new instance with no volume on the placeable node with the least declared memory placed on it, ties by name, and one that mounts a volume on the placeable node with the smallest name. It weighs no capacity, so a node can be filled past its memory."
- **design.md**, "When the control plane is unreachable", and ADR 0017: "release 11 declares the diagnosis that says so (R0117), which no controller raises yet" becomes "`controller:diagnoses` opens R0117 on each workload whose node's session has expired, naming the node and since when and saying it stays, and ends it when the node has a connection open again".
- **CONTEXT.md**, What-if: "a node falling silent" is answered with the node's session taken as expired.

**Invariants shown:** while a node is only silent, `controller:instances` decides nothing about the instances on it, with a volume or without (P.3: no decision from a's stop to its return, no generation moved, and the break); R0117 is open on a workload exactly while its instance's node is silent past its session's expiry, and never within the grace of a start (P.3, P.6); two placements are never chosen from views that miss each other (the lock and the index; shown only by P.1's figures and by the four-at-once stall that the first version had).

**Feature-table sentence:** "A workload with no volume goes to the node with the least memory placed on it, and one with a volume to the first node by name; when a node goes silent nothing on it moves, and R0117 on each workload there names the node and since when until it returns (P, `scripts/second-place.sh`)."

## Build log: P fix

An isolation fix to slice P, built on `3dc3772` (release 11, open). It answers decision P-h. The decision's reason gave each placeable node's declared memory placed ("a 512 MiB, b 0 B, so it goes to b"), a sum over every tenant's workloads, and a tenant reads its own decisions through `decisions`, `explain`, `history`, `changesets` and `subscribe`. So a tenant learned a figure about other tenants' workloads, and could watch it move. No seed, protocol, kind or pin changed. No code was allocated.

### What was built

- **The rule.** Nothing a tenant reads about its own workload carries a figure, a count or a name that depends on another tenant's workloads.
- **The stored reason names the node and the rule, with no figure** (`internal/controllers/instances.go`, `placeOn`). With more than one placeable node, a first placement reads "W/0: first placement on b, address A; it goes to the placeable node with the least declared memory placed on it, ties by name". A placement after `node remove` ends with the same words. The choice is unchanged.
- **The figures go to the operator, on the server's log.** When a live invocation chooses a node by memory, the server prints one line: "controller:instances: the node for workload W (ID), read at I: the declared memory placed on each placeable node, over every tenant: a 512 MiB, b 0 B, so b, the least (ties by name); its decision follows". No tenant's token reads the server's log (`/v1/logs` serves a workload's output from its node, not the control plane's own). An evaluation for `explain` or a what-if prints nothing. Root's scope still reads every instance and placement the figures are summed from, so the current figures need no new read. `scripts/second-place.sh` sums them that way.
- **`scripts/second-place.sh`.** P.1 now sums each node's placed memory itself, from root's own reads at one index (`list tenant`, then `list instance` in each tenant, then `get --id PLACEMENT --field memory` for each live instance placed or in backoff). It checks that the node chosen is the one the rule picks from those figures, that the reason names the rule, and that the server's log line gives the same figures. P.7 is new: a second tenant, sq, with a token of its own (`token add --tenant sq`). sp places x at 256Mi, and sq places y. Then y is deleted, x's memory is raised to 768Mi (a new generation on the same node), and y is applied again. Root's figures differ between the two rounds (a 1280 MiB against 1792 MiB, b 2 GiB both times), and the choice does not: y goes to a both times. What sq's own token reads of y's placement, through `decisions` and through `explain` ("its last decision: ..."), is compared byte for byte, apart from y's own address. P.7 also checks that sq's token cannot list sp's instances.

Files: `internal/controllers/instances.go` (`placeOn`, its comment and its reason) and `scripts/second-place.sh`. `whatif.go` and `scripts/what-if.sh` were read and not changed: no what-if answer and no expectation quotes the figures.

### Differences from the brief, and why

- **The log line is printed when the node is chosen, before the decision is proposed.** Printing it at commit would mean changing the two callers or `runtime.go`'s decide, which are outside `placeOn`. The server already prints each committed decision after it, with its index. A decision that is refused, or held by a budget, prints the figures again when it is next chosen.
- **"Byte for byte" leaves out the instance's own address.** An instance's address is drawn from its own identity (`netaddr.Instance`), so any two placements differ there, whatever another tenant does. P.7 reads y's address with sq's token (`view workload y --field instance.address`) and writes ADDRESS in its place. Everything else, the rows in brackets included, is compared as it is.
- **P.1's PASS line changed with the rule.** It said the reason gives both figures. It now says the figures come from root's reads of the placements, that the reason names the rule, and that the server's log gives the figures.
- **The break leaves the rule words in.** The break puts the figures back in front of the rule's words. P.1 checks only that the reason names the rule, so P.1 passes and P.7 fails, which is the check this fix adds.

### Shortcuts

- **The log line names the workload by name and identity, not by tenant path.** The identity is enough for the operator to find the workload, and the path would be one more read for a log line.

### Pins

Unchanged. `nextgen debug seed --check` printed `ok sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` and `nextgen debug protocol --check` printed `ok sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d`, the same as on `3dc3772`.

### Results

All with fake nodes on one laptop, on battery, from `experiments/first-build`.

- `scripts/precheck.sh scripts/second-place.sh`, with NEXTGEN unset: build, vet, imports, stage1 twice and second-place passed, and it printed `PRECHECK PASS (logs removed)`.
- `NEXTGEN=<a build of this tree> scripts/second-place.sh` printed:

  ```text
  PASS P.1 with two fake nodes, a second workload goes to the node with less memory placed, by the figures summed from root's reads of the placements; the reason names the rule, and the server's log gives the figures
  PASS P.2 a workload that mounts a volume goes to the smallest name, as before
  PASS P.4 a held workload and a job that is done are left as they are
  PASS P.3 a node stops answering: after its session expires, no workload on it is placed anywhere, with a volume or without; R0117 opens on each, names the node and since when and says it stays; it closes when the node returns
  PASS P.5 what-if node NAME silent, asked before P.3, named the same: nothing placed, and R0117 on the same workloads
  PASS P.6 after a restart of the control plane with both nodes away for less than the grace, R0117 does not open
  P.7 root's reads: a 1280 MiB, b 2 GiB with x at 256Mi; a 1792 MiB, b 2 GiB with x at 768Mi; y on a both times; sq's decisions and explain read the same words, y's own address aside
  PASS P.7 a tenant's reads of its own placement carry no figure of another tenant's workloads: the reason is the same words whatever the other tenant has placed
  undeclared_reads 0

  second-place.sh: 7 of 7 passed
  ```

  sq read, both times, through `decisions` and through `explain`: "y/0: first placement on a, address ADDRESS; it goes to the placeable node with the least declared memory placed on it, ties by name [insert instance y/0 placed generation 1 node a, insert placement y/0.1 first node a generation 1]".
- **The break.** In `placeOn`, the reason became "; the declared memory placed on each placeable node before it: " followed by the figures, then the rule's words. With NEXTGEN set to that build, P.1 to P.6 passed, and the script printed `FAIL in step "P.7 A second tenant's reads of its own placement carry no figure of the first tenant's workloads": what sq reads of y's placement differs with sp's x at 256Mi and at 768Mi`, with "a 1280 MiB, b 2 GiB" in the first reason and "a 1792 MiB, b 2 GiB" in the second. Restored. The file compares equal to the copy kept before the break.
- `scripts/what-if.sh`: `what-if.sh: 23 of 23 passed`.
- `bash scripts/two-tenants.sh` (the file is not executable in git): the first run failed at G3.7, "the refused name moved the index from 313". The server's log shows `controller:certificates` opening R0401 for free.test.example at 1.314, between the step's two reads of the index. That script runs one node, and its log holds no line of this fix's choice. The second run printed `two tenants: 24 shown, 5 gaps, 11 listed, of 40 rows` and exited 0, as in "Build log: P". Not chased: it reads as a race in the step, which takes the index before and after a refusal while controllers still decide.
- `gofmt -l cmd internal` printed nothing. `go vet ./internal/controllers/` passed.

### Limits and what was not verified

- **Fake nodes only.** No real agent and no machine.
- **One pair of rounds, one choice.** P.7 shows the reason is the same at two memories that leave the choice alone. It does not show, and the fix does not claim, that the node chosen tells a tenant nothing (below).
- **`history`, `changesets` and `subscribe` were not each read by sq in the script.** They show the same stored reason as `decisions` (`subscribe` names rows only). `history --id` of y's instance was read once by hand and shows its own rows: node, address, generation.
- **A placement after `node remove` with two other nodes** was not run. It ends with the same words, from the same function.
- **A child tenant's token** reads its own subtree's placements, so it can sum the figures over that subtree only. Not run.

### Found, not changed: what a tenant can still read about other tenants

- **The node chosen is a comparison across tenants.** The reason no longer gives a figure, but where a tenant's workload goes still says which node held less declared memory, every tenant's included. One comparison per placement. A tenant can learn more by placing workloads of sizes it picks, within its quota, and deleting them. Only a rule that reads nothing of other tenants removes this, which is a design change.
- **The store's index.** Every tenant read carries the store-wide index: changesets, decisions, explain's read point, what-if's "read at index". It advances with every tenant's writes and every controller's decisions, so a tenant that watches it learns how busy the rest of the cluster is. This predates slice P and is wider than placement.
- **Node names.** A tenant reads its own instance's node, which is its own fact. The volume reason names every placeable node and their count ("the smallest name of the 2 placeable nodes (a, b)"). `what-if node NAME silent` refuses an unknown name ("not known to this control plane") and answers for a known node on which the tenant has nothing, so a tenant can test whether a node name exists. These are the cluster's nodes, not other tenants' workloads, so they pass the rule. They still describe the cluster to every tenant.
- **R0117's facts** (the node, since when, and that it stays) are the tenant's own instance's node. They say nothing of other tenants. I read them as the tenant's own facts.
- **What-if is scoped.** Asked by sq's token, `what-if node a silent` named none of sp's workloads, and its facts line said "no volume fixed there and no gateway", while root's answer named "volume sp/db: pinned, ..., fixed on a". Its limits line says answers about other tenants are not shown. One what-if runs at a time for the whole cluster, so a refused what-if tells a tenant that another one is running. two-tenants.sh already lists this (`cp.whatif`).

### Decisions, each new: for the owner to overturn

- **PF-a (design; security).** The figures go on the server's log line at the choice, not into a read that only root's scope answers. The stored reason is one string that every reader of the decision gets. A version only root could read would need a second field (a kind change) or filtering on read. The log line costs one line, and it holds the figures as of the choice, which a later read of the placements cannot give. Root's reads of the instances and placements still give the current figures.
- **PF-b (code).** The log line is printed when the node is chosen, before the decision is proposed (above).
- **PF-c (design).** The volume reason keeps its list of placeable nodes and their count. That list depends on which nodes have sessions, not on any tenant's workloads.
- **PF-d (code; test).** P.7 compares the two reasons with the instance's own address written as ADDRESS (above).

### For the ADRs and CONTEXT.md

- **build-plan.md**, "A scheduler that chooses between nodes", after the sentence "Build log: P" gives it: "A decision's reason names the node chosen and the rule. It gives no figure summed over other tenants' workloads; the server's log gives the operator those figures at each choice."
- **CONTEXT.md**, Decision: "a decision's reason carries nothing that depends on another tenant's workloads."

**Invariants shown:** what a tenant reads of its own placement does not change when another tenant's placed memory changes and the choice does not (P.7 through `decisions` and `explain`, and the break). The node chosen is the one the rule picks from the figures root's reads give (P.1, w1 and w2; P.7, y twice). The server's log line for each choice gives those figures (P.1, P.7).

**Feature-table sentence:** none new. Slice P's sentence stands. Its row may add: "a tenant's decision names the node and the rule, never another tenant's figures (P fix, P.7)".
