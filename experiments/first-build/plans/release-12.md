# Release 12: the path between two nodes, wired, and Replace now when declared

Release 12 does two things the owner took on 12 December 2026. It wires the encrypted path between two nodes to the control plane: the node's half is built and driven by hand ([second-node.md](second-node.md), "Build log: N0"), and nothing feeds it yet. And it places a workload on a silent node again only when the workload declares `cut_off: replace-now`. Both need one seed change and node protocol 16, landed once, by one slice, before the others start.

This plan was written on 12 December 2026 at commit `4932ecf`: release 11, open, and node protocol 15. No code was written for it. Every "today" below was read from the code at that commit, and the place is named. Where the code contradicts second-node.md, the code is right, and the last section lists each case. `8ff55ce`, which landed after this base, changed only the words of a placement's reason, and nothing here rests on those words. The codes `R0118` and `P01xx` [replace-pinned] are **placeholders**. Release 12 and protocol 16 are the next numbers; the supervisor gives them.

Release 12 opens once the standing install has taken release 11 ([release-11.md](release-11.md), Part 3). Until then none of it lands.

## What is there today, checked against the code

| What | Where | Fact |
|---|---|---|
| A call is declared | `internal/kinds/seed.go`, `workload.calls` | A list of references to workloads, default `[]`, effect live, resolved inside the caller's tenant. The callee's ports are its declared `ports`, and their protocol is `tcp` only. **So a call needs no new field** |
| A node is told its calls | `internal/view/read.go`, `assignment` | Each call gives the callee instance's address and the callee's ports, whatever node the callee is on |
| A call across is dropped | `internal/agent/agent/rules.go`, `internal/agent/netns/rules.go` | A flow is built only for a local callee. The forward chain ends `iifname "ngh*" drop` and `oifname "ngh*" drop` |
| A route's backends | `view/read.go`, `route`; `internal/agent/agent/gateway.go`, `gatewayPush` | The gateway's node is sent every backend's address, whatever node it is on. Readiness comes from that node's own inventory, so a backend on another node is never ready and gets no request |
| An address stays with its instance | `internal/controllers/instances.go`, `restart("lost")` | An instance placed on another node keeps its address. Only its node and generation change |
| The node's half of the path | `internal/agent/nodepath` | `Description{name, prefix, node, listen_port, mtu, peers, instances, node_calls}`. `Check` refuses an address that is both local and allowed from a peer, and a caller or call that no peer allows. `EnsureKey` keeps `path.key` in the agent's state directory. Nothing calls it |
| The Hello's proof | `internal/nodeproto/key.go`, `ProofMessage` | Signs the node, incarnation, run and node key, bound to the TLS connection's exporter. Every other field of the Hello travels on a connection that only the node key's holder opened |
| `node_session` | `seed.go`; `internal/session/serve.go`, `open` | Fields `node, incarnation, since_session, agent, replaced, key, state, boot`. The sessions controller writes it at a first join, a rejoin after removal, a new boot and a takeover. The same incarnation on the same boot writes nothing |
| Where the first machine's agent dials | `scripts/home-trial/nextgen-agent.service`; `scripts/first/install`, `install node` | The control plane on loopback. `install node` moves the TLS listener to the machine's own address and restarts the agent to dial it there |
| Capability | `internal/nodeproto`; `agent.go` | An integer level. The agent sends 2, which turns on sign-in; the session gates sign-in on 2 or more |
| A silent node | `internal/controllers/diagnoses.go`, `silence.go` (slice P) | Nothing is placed again. R0117 opens on each instance there that is placed or in backoff, once the session expires 30 s after the node was last heard. After a restart of the control plane, nothing expires within the grace of 65 s |
| R0117 | `seed.go`; `diagnoses.go` | Facts `workload`, `node`, `since`, `then`. `then` is words that the controller writes. P0514 refuses any change to a diagnosis's facts in a later release; new wording is allowed. An open R0117 ends `lifted` once the instance's node has a connection open again, and its words say so |
| Reasons | `seed.go` | `placement.reason`: `first, failure, lost, revision, lifted`. `diagnosis.end_reason`: `ready, replaced` (by another code, named in `replaced_by`), `retired, lifted` |
| What a node's set withholds | `session/serve.go`, `setFramed`; `internal/controllers/runtime.go`, `filesWithheld` | R0115's pattern. The session records, for each instance, what the node's set withholds. `controller:diagnoses` reads that record as the observation `node.session`, with no read of the store |
| A node that returns | `internal/agent/agent/agent.go`, `assign` | An execution missing from the set is stopped: TERM, then a kill after the workload's stop grace (default 10 s, at most 300 s). Reports about it are refused with E0102 |
| Timing | `internal/timing` | A keepalive every 5 s. The agent reconnects after 15 s with no frame, with backoff and full jitter up to 30 s. A session expires 30 s after the node was last heard |

## Decisions

### Taken by the owner, 12 December 2026

1. **The path is option A of [second-node.md](second-node.md), decision 3.** Each node has one kernel WireGuard device and a peer for each node its placements need. Each peer's allowed addresses are that node's address and the /128 of each instance there that this node has a reason to reach or be reached by. There is no preshared key. The node's connection to the control plane stays off the tunnel. **Design.**
2. **A workload declares `cut_off: stay | replace-now`, default `stay`.** Replace now is declared, never inferred. A workload that mounts a volume stays whatever it says, and plan refuses `replace-now` on it [replace-pinned]. A held workload and a job that is done are left alone. **Design.**
3. **The path comes before any automatic replacement.** Slices C, N and X land before R. **Design.**
4. **Mutual TLS on every workload connection is not a goal.** The tunnel, with declared calls checked at both ends, covers ordinary traffic inside the cluster. **Design.**

### New: for the owner to overturn

5. **There is no capability 3: a mesh key in the Hello is the agent's promise to enforce the path. Code.** An agent at 16 that sends no key is a node with no path. The alternative is second-node's capability 3, a second signal that would have to agree with the key.
6. **The agent publishes a key only when it can make the path. Code.** At its start the agent makes `path.key` with `EnsureKey`. It sends the public half only when it finds `wg` and a dry run of loading the kernel's `wireguard` module succeeds. Otherwise it sends no key and logs one line that names what is missing. Cost: a machine without the `wireguard-tools` package runs as it does today, and R0118 opens when something would cross.
7. **The endpoint's address comes from the connection, unless the agent states one. Code.** `mesh_endpoint` is `:PORT` or `ADDR:PORT`. When the agent gives no address, the control plane takes the source address of the agent's TLS connection. A loopback source records none, and that node has no path. The port is 51820 unless set by an agent flag. This works because the second machine connects from the address the first reaches it at, and the first machine's agent dials its own address once `install node` has run. Fake nodes, and a machine with more than one address, state theirs. The alternative is a flag that the install writes on both machines. An endpoint is not trusted: a wrong one cuts the pair and exposes nothing. The key is what is trusted.
8. **`node_session` records the key and the endpoint, and history keeps them. Design.** The sessions controller writes them when a session opens, in the same decision as the other fields, and only when either differs from the record. The same Hello again writes nothing. Who published which key is the trust root of decision 1. A removed node keeps its record and is nobody's peer. If this cannot be built, the fallback is second-node's: the keys are held in memory from each Hello.
9. **The agent derives the node's own calls across, and the callee's node is told about them. Code.** This corrects N0's finding. A gateway calls across from its node's address. The agent's `node_calls` are each route backend whose address a peer allows, at the route's port. The callee's assignment lists the gateway node's address as a caller on that port. The alternative is an explicit `node_calls` list in the set, one more field derived from the same rows.
10. **A backend on another node carries its readiness. Design.** `Backend.ready` is set only for a backend on another node. Its value is the health the control plane last heard (`evidence.Health`). The lag is at most one report plus one keepalive (5 s), because the set is rebuilt at each keepalive. A backend on a node with no path is sent without `ready`, so it gets no request.
11. **A session below 16 is sent exactly what release 11 sends it. Code.** It gets no peer and no new field. Its calls and backends across fail closed, as they do today. No other node is sent a peer for it, and R0118 names it.
12. **R0118 follows R0115's pattern. Code.** When the session builds a set, it records each instance that needs a node it cannot give as a peer, and why. `controller:diagnoses` opens R0118 from the observation `node.session` (key `p:` and the instance), and ends it `lifted` when the record ends. The session writes nothing to the store for it.
13. **R0117's line goes into its `then`, not into a new fact. Code.** The brief asked for R0117's facts to gain the line that would make a workload replace now. P0514 refuses any change to the facts, so the line goes into the words of `then` and a reworded help (shapes, below).
14. **A replacement reuses the reason `lost`. R0117 opens on a replace-now workload only when no other node can take it. Code.** A replacement's words name the silent node and when it was last heard. When another node is placeable, the replacement happens at the same expiry, so R0117 does not open. An R0117 already open ends `lifted` once the instance is placed elsewhere, and its words name the new node. The alternative widens `placement.reason` with `cut_off` and `end_reason` with `placed_again`. Both are compatible changes.
15. **On return, the store wins, and an address is never in a peer while a local execution still holds it. Code.** Second-node decision 4 holds: the returned node is not sent the instance, and its agent stops its copy. The agent keeps the address out of every peer until that copy's interface is gone, and only then applies the path with it. Otherwise `Check` refuses the description, and the routes from `netns` and `nodepath` for one /128 overwrite each other.
16. **`cut_off` is live and is not copied into the placement. Code.** Copying it would change the placement's copies, and P0512 would refuse a release 11 store. A change to `cut_off` moves nothing that runs. A workload changed to `replace-now` while its node is already silent is placed again at the controller's next invocation.
17. **S0 lands the whole seed and protocol 16. Code.** Plan refuses `replace-now` as not built (P0525) until R lands, and refuses it on a workload with a mount [replace-pinned] from S0 on. The fake node speaks 16: it sends a key made for each run, takes `--endpoint ADDR:PORT`, `--no-path` and `--protocol 10-15`, and prints the peers and callers it is sent.

## The shapes, exactly

### The seed

- **`workload.cut_off`**, the last field of `workload`, after `files`:
  `{"name":"cut_off","type":{"base":"enum","values":["stay","replace-now"]},"default":"stay","effect":"live"}`
- **`node_session.mesh_key` and `mesh_endpoint`**, the last fields of `node_session`, after `boot`. 44 characters is the base64 of a 32-byte key, and 64 holds `[IPv6]:port`:
  `{"name":"mesh_key","type":{"base":"string","max_len":44},"default":"","effect":"live"},`
  `{"name":"mesh_endpoint","type":{"base":"string","max_len":64},"default":"","effect":"live"}`
- **What plan refuses** (`internal/admission/shapes12.go`, with one call beside `checkShapes11` in `internal/admission/controllers.go`):
  - `cut_off: replace-now` on a workload with any mount: `P01xx` [replace-pinned], for good: "workload W mounts volume V, which is fixed on its node, so it cannot be placed elsewhere while that node is silent: remove cut_off, or keep it at stay";
  - `replace-now` at all: P0525, not built, until slice R.
- **R0117**, facts unchanged. The help is reworded: "bring node {node} back. While a node is only silent, a workload that declares cut_off: replace-now and mounts no volume is placed on another node, and any other waits for its node. After node remove, a workload with no volume is placed on another node, and one that mounts a volume is held until its volume is replaced (volume replace --empty)". The words of `then`:
  - with no volume, at stay: "it stays on node N: nothing is placed again while a node is only silent, unless the workload says it may be, with the line cut_off: replace-now";
  - with a mount: "it mounts volume V, which is on node N, so it stays there";
  - at replace-now, with no other placeable node: "it declares cut_off: replace-now, and no other node can take it: WHY";
  - the "nothing has been heard since this control plane started" form, kept.
- **R0118**, new, on `workload`. Its title: "the workload's instance has no path to a node it needs". Its facts are `workload`, `node`, `other` and `why`, all required strings. Its message: "{workload}'s instance on node {node} has no path to node {other}: {why}\na call, a caller or a route from the gateway that would cross between the two nodes is dropped at both ends". Its help: "both nodes need an agent that speaks node protocol 16 and has published a WireGuard key and an endpoint: install this release on node {other}, with its wireguard-tools package (install --join and install node install it), and let each machine reach the other on the path's UDP port, 51820 by default; nextgen node {other} shows what it published". The words of `why`:
  - "node X's agent speaks node protocol P, below 16";
  - "node X published no key: its agent found no WireGuard (the wireguard-tools package or the kernel's module)";
  - "node X published no endpoint: its agent reaches the control plane from loopback".
- **No new kind, placement reason or end reason** (decision 14). `scripts/stage1.sh`'s kind count does not change.
- **The declarations.** `controller:instances` reads `cut_off` on `workload` self. `controller:diagnoses` reads `cut_off` on `workload` self and lists R0118. Both go into the one finalize entry. `internal/kinds/reads.go` gains `WorkloadCutOff`, with its readers: plan, which refuses `replace-now` until R; `controller:instances` and `controller:diagnoses` (R).

### Node protocol 16, message by message

- **Hello.** Two new fields: `MeshKey *string`, tagged `mesh_key,omitempty`, the WireGuard public key in base64, and `MeshEndpoint *string`, tagged `mesh_endpoint,omitempty`, `:51820` or `ADDR:PORT`. They are sent at the Hello only. A changed key or endpoint takes effect at the next session. `ProofMessage` does not change.
- **Welcome.** No change.
- **Assign.** One new field: `Peers []Peer`, tagged `peers,omitempty`. A `Peer` has `name`, `public_key`, `endpoint` (`ADDR:PORT`), `node_address` and `instances` (a list of addresses). A node gets a peer only when both nodes speak 16, both have published a key and an endpoint, and a placement gives a reason. The reasons are a call, a caller, or a route backend on one node with its gateway on the other. `Instances` holds the addresses placed on the peer that this node calls, or that call this node's instances, or that this node's gateway sends requests to. The peer's node address is always allowed (N0-l).
- **Assignment.** One new field: `Callers []Caller`, tagged `callers,omitempty`. A `Caller` has `address`, `node` and `ports` (a list of `Port`). Each caller is on another node that has a path: an instance that refers to this workload through `workload.calls`, with this workload's declared ports, or a gateway's node address, with the route's port.
- **Backend.** One new field: `Ready *bool`, tagged `ready,omitempty`, set only for a backend on another node (decision 10).
- **Nothing else.** `Call`, `Gateway`, `Route`, `Report`, `Ack` and the rest do not change: no `node` on a call or a backend, and no capability 3. The agent tells that a call or backend crosses when its address is one a peer allows.
- **A node held to 15** is sent what release 11 sends it (decision 11). An agent at 16 that meets a release 11 control plane is refused S0105, as now: install the control plane first.
- **The constants.** `PathSince = 16`, `ProtocolMax = 16`, `Pinned[16]` new. `ProtocolMin` stays 10, and the pins of 10 to 15 do not move.

### The rule for field identities

Neither has numbers to assign. In the seed, the compiler gives a field its identity in order. A new field goes last in its kind and takes the next free identity, and no field is reordered, renamed or retyped. In the protocol, a field's JSON name is its identity in every version. A name is never reused for another meaning or type. A new field is a pointer or a list with `omitempty`, so a frame to an older session is byte for byte what it was (the four rules in `internal/nodeproto/check.go`).

### A release 11 store carried forward

One finalize entry adds `cut_off` (every workload reads `stay`), the two `node_session` fields (every row reads `""`), R0118, R0117's new help, and the two changed declarations. It rewrites no object. This is shown by `scripts/carry-forward.sh --expect carried`, run from release 11's last commit. P0522 refuses only a store made by an earlier build of release 12.

## The build

| Slice | Holds | Builder | Machines | A separate check? |
|---|---|---|---|---|
| **S0. The shapes** | `internal/kinds`, `internal/release`, `internal/nodeproto`; `internal/admission/shapes12.go` and its one call; the fake node's decoding of 16; `scripts/release-12-shapes.sh` | the strongest | none | **Yes, one short pass:** a release 11 store is carried unchanged. Data safety |
| **C. The control plane's half** | `internal/session`, `internal/view`, `internal/fakenode`, `cmd/nextgen/fake_run.go`, `internal/cli/nodes.go`; R0118's lines in `internal/controllers/diagnoses.go` and `runtime.go`; `scripts/second-peers.sh` | the strongest | none | **With N** |
| **N. The node's half** | `internal/agent/agent`, `internal/agent/netns`, `internal/agent/gateway`, `internal/agent/nodepath`; `cmd/nextgen/agent.go` (the port flag); `scripts/first/install` and `scripts/home-trial/install.sh`; `scripts/second-path.sh`, grown | the strongest | two VMs of 2 GiB | **Yes, one pass with C,** on a third VM that is not a node. Security and isolation |
| **X. When the machines disagree** | `scripts/second-disagree.sh` only | lighter | N's two | No |
| **R. Replace now when declared** | `internal/controllers` (`instances.go`, `diagnoses.go`, `whatif.go`, `silence.go`); one line of `shapes12.go`, named in its brief; `scripts/second-place.sh`, grown | the strongest | none | **Yes, one short pass:** a workload that stays is never started elsewhere. Data safety |
| **D. The demonstration** | `scripts/second-node.sh`, `scripts/two-tenants.d/75-othernode.sh` and three rows of `two-tenants.sh`; the section's marker in `scripts/first/measure.sh` and `score.py` | lighter | two VMs | No |
| **M. The measurements** | figures only, as second-node's slice M | lighter | D's two | No |

**The order.** S0 runs alone. Then C and N are built side by side: they share no package, and `cmd/nextgen` only at the level of files. N's steps on machines run once C has merged, on N's tree merged with main. The check of C and N follows, and X may run beside it on two machines of its own. R follows X, by the taken order (decision 3). D comes after R, and M is last. Three slices get a separate check: S0, C with N, and R.

### S0. The shapes

- `PASS pins: release 12's seed and protocol 16's schema are their pins; release 11's seed and protocol versions 10 to 15 are what they were`
- `PASS a release 12 server starts on a fresh store`
- `PASS a release 11 store is carried forward in one finalize entry: every workload reads cut_off stay, every node_session reads mesh_key and mesh_endpoint empty, and no instance is started again` (`scripts/carry-forward.sh --expect carried`, from release 11's last commit)
- `PASS the three new fields have the same identities on the carried store and on a fresh one`
- `PASS nextgen debug release-plan on a copy of the release 11 store prints the plan the server then prints, and writes no entry`
- `PASS cut_off replace-now is refused at plan as not built (P0525), and on a workload with a mount as [replace-pinned]; nothing is written`
- `PASS a fake node held to version 15 is sent, byte for byte, the frames a release 11 control plane sends it`
- `PASS status reads undeclared_reads 0`
- **The break:** add `cut_off` to the placement's copies. `carry-forward.sh --expect carried` then fails: the store is refused with P0512, and nothing is written.
- **Lists as not built:** everything that reads the new fields.

### C. The control plane's half

On fake nodes, each giving its endpoint with `--endpoint`.

- `PASS C.1 each node's node_session records its mesh key and endpoint in one decision, shown in history; the same Hello again writes nothing; a new key writes one decision`
- `PASS C.2 a route on node A's gateway to an instance on node B: A is sent B as a peer allowing B's node address and that instance alone; B is sent A allowing A's node address alone, and the instance's assignment names A's node address as a caller on the route's port; the backend carries ready as B last reported it`
- `PASS C.3 a declared call from an instance on B to one on A: B is sent A as a peer allowing the callee; the callee's assignment names the caller's address and node, with the callee's ports`
- `PASS C.4 a node with no call, caller or route across is sent no peer`
- `PASS C.5 an instance placed again on another node leaves the old node's allowed addresses and enters the new one's in the next set each node is sent`
- `PASS C.6 a node held to 15, and one at 16 with no key: neither is anyone's peer; a backend there is sent without ready; R0118 names both nodes and why, and ends once the node speaks 16 with a key`
- `PASS C.7 three nodes and two tenants: each pair is told only what it needs, and no instance of tenant b is in a peer or a caller list because of tenant a's calls`
- `PASS C.8 one node alone at 16 with a key is sent no peer and no caller: its frames are byte for byte what it is sent at 15`
- `PASS status reads undeclared_reads 0`
- **The break:** send every node every other node's instances. C.4 and C.7 fail.
- **Lists as not built:** a real agent; a closed UDP port (Not settled, 1).

### N. The node's half

On two VMs, with the real agent and C merged. This corrects slice N as second-node.md wrote it ("Found in slice N as written"). The break names the half that fails. N.6 covers all three checks. The node's own calls are `node_calls`, derived as decision 9 says. The stall after a peer is put back stays fixed by N0's keepalive.

- `PASS N.0 node-1 alone at 16: no device, no nextgen-path table, no socket on the path's port; path.key is mode 600; with wg taken off the PATH, the Hello says no key and the log says why`
- `PASS N.1 a page on node-2 answers at its name through the gateway on node-1`
- `PASS N.2 a capture between the machines during twenty fetches holds the node link's TLS and the path's UDP port and nothing else; the page's marker is in none of it`
- `PASS N.3 each node's device lists one peer, with the allowed addresses C.2 names and no other`
- `PASS N.4 a call declared inside a tenant, from an instance on node-2 to one on node-1, reaches it by name`
- `PASS N.5 an instance on node-2 in the same tenant with no call, and another tenant's, do not reach it on the same port, by IPv6 or IPv4 address`
- `PASS N.6 with both agents stopped, so neither loads its rules again, each check holds alone: with node-2's rule opened, node-1's drop_in drops N.5's packet; with node-1's opened and node-2's back, node-2's drop_out drops it; with both opened and the source outside node-1's allowed addresses, node-1's WireGuard drops it and nothing reaches the instance's interface`
- `PASS N.6a a source WireGuard accepts, because it holds a declared call, sends to an instance and port that no call names: with node-2's rule opened, node-1's own rule drops it, and its counter shows the drop`
- `PASS N.7 from node-2 itself, outside any instance, a connection to an instance on node-1 is dropped (drop_node_out)`
- `PASS N.8 a 1 MiB body crosses whole in both directions`
- `PASS N.9 the agent stopped on either node: the page still answers, and the device, its peers and the rules stay; started again, its apply changes nothing`
- `PASS N.10 node-2 rebooted: the page answers again with no command once its agent is back`
- **The break:** allow every peer the whole prefix. N.3 fails, and so does N.6's third part, at the callee's node, where WireGuard is the only check left. Its first two parts still pass. Second-node's break named N.6's first half, which still passes.
- **Lists as not built:** gVisor as the caller; more than one peer on a real node; a change of endpoint or key while running.

### X. When the machines disagree

Second-node's X.1 to X.5, unchanged except for X.4: `PASS X.4 an instance placed again on the other node: the seconds during which each node's peer accepts its address are printed; on neither node is the address on a local interface and in a peer at once; no packet reaches the wrong copy`. **The break:** keep a removed node's peer in the set. X.5 fails. A defect it finds goes back to C or N.

### R. Replace now when declared

On fake nodes. A placement's reason carries no figure from another tenant (`8ff55ce`).

- `PASS R.1 a workload with cut_off replace-now: after its node's session expires it is placed again on the other node as its next generation, reason lost, naming the node and when it was last heard, with no failure counted; R0117 does not open`
- `PASS R.2 a workload with no volume that says nothing is placed nowhere; R0117's then says it stays and names cut_off: replace-now as the line that would move it`
- `PASS R.3 a workload that mounts a volume and declares replace-now is refused at plan [replace-pinned], and writes nothing`
- `PASS R.4 the node returns: it is not sent the replaced instance, its copy stops within the stop grace, reports about that copy are refused E0102, and the instance stays where it was placed again`
- `PASS R.5 what-if node NAME silent, asked before R.1, named the instances, nodes and generations that were then decided`
- `PASS R.6 after a restart of the control plane with both nodes away for less than the grace, nothing is placed again`
- `PASS R.7 a held workload and a job that is done are left as they are, whatever they declare`
- `PASS R.8 replace-now with no other placeable node stays, and R0117 says no other node can take it; once one is placeable the instance is placed there, and R0117 ends lifted, naming that node`
- `PASS status reads undeclared_reads 0, and the audit scan decides nothing`
- **The break:** make the test of the declaration always true. R.2 fails: the workload that said nothing is placed on the other node.
- **Lists as not built:** a fence; damping of a link that flaps; the line in R0117 for a workload whose volume could move.

## The demonstration: `scripts/second-node.sh`

Two fresh VMs with the bundle on both, the first taken through `docs/getting-started.md`. The script picks memories so that the placement rule puts each page where the step needs it, and checks that it did.

- `PASS 1.1 install node node-2 writes one file, installs wireguard-tools, and says what a second machine does not give and that the path is below the crypto baseline`
- `PASS 1.2 install --join on the second machine: node-2 is enrolled, and nextgen node node-2 shows the key and endpoint it published`
- `PASS 2.1 a page that declares cut_off replace-now runs on node-2, and apply --wait says so`
- `PASS 2.2 a page that says nothing runs on node-2; its plan says it stays if its node is silent, and names the line`
- `PASS 3.1 the replace-now page answers at its name through the gateway on the first machine`
- `PASS 3.2 a capture between the machines holds only the node link and the path; the page's marker is in none of it`
- `PASS 4.1 two tenants, one instance of each on each machine: a call declared inside a tenant crosses by name; the same tenant's instance with no call, and the other tenant's, reach nothing across`
- `PASS 4.2 the three checks, with both agents stopped: each, with the other two opened by hand, drops an undeclared call alone, named by its counter; the agents started again load their rules again`
- `PASS 4.3 outside naming the other machine's address: nothing reaches it with nothing declared; it is reached, and listed in the plan, when declared`
- `PASS 5.1 what-if node node-2 silent names the replace-now page as placed again on node-1, and the other page as staying`
- `PASS 5.2 the second machine is switched off: the replace-now page answers again within 90 s, from node-1, with the seconds printed and the pull apart; the other page does not answer, and R0117 names node-2 and the line`
- `PASS 5.3 what was decided is what 5.1 predicted`
- `PASS 5.4 the second machine is switched on: node-2 rejoins on a new boot and runs no copy of the replace-now page; the other page answers again from node-2`
- `PASS 5.5 a third page, replace-now, on node-2; the machines cut off from each other for 60 s, both up: it is placed again on node-1 while node-2's copy runs on; when the cut ends, node-2 is sent no copy and stops it within 45 s, and one execution is left; no packet from node-2's copy reached an instance on node-1`
- `PASS 6.1 the first machine reboots: every page answers with no command, and nothing was placed again; where each runs is printed`
- `PASS 6.2 with the first machine off, nothing answers, and the script says so: that is lose-the-machine's`
- `PASS 7.1 the section of getting-started.md walked by the measurement: steps, guesses and minutes against eight, twelve and none`
- `PASS 7.2 nothing is left on either machine that the script made`

**The break:** stop the path's device on the second machine by hand. 3.1 fails.

### When the cut-off node returns: two copies

**What the design says** ([ADR 0019](../../../docs/adr/0019-portable-volumes-fencing-and-replication.md)): the cut-off instance keeps running in every case. With a Portable volume, Replace now advances the epoch first, so a late copy cannot write, and the overlap is limited to stale reads once the fence is acknowledged. With no volume there is nothing to fence, which is why Replace now is declared and never inferred.

**What the prototype does:** there is no fence. Both copies run for as long as the cut lasts, and they share one address. The other node's WireGuard accepts that address only from the node the store places it on. So the old copy reaches nothing across, and nothing across reaches it, from the moment each node applies its next set (X.4 measures that moment). Instances on the cut-off node itself that call it still reach the old copy until it stops. When that node's agent connects again, its first set lacks the instance. The agent sends the copy TERM, then kills it after the workload's stop grace. Reports about it are refused with E0102 and count for nothing. **Which copy stops:** always the one on the node the store no longer names, whichever started first. **How fast:** the reconnect (up to the 30 s cap, with jitter, after a long cut) plus the stop grace (10 s by default), so 45 s with a margin, as 5.5 holds it. Nothing moves back. After a reboot (5.4) the old copy is already gone, so two copies show only when both machines are up and cut off from each other.

## What it does not do

- **No preshared key, and no rotation.** Traffic is protected by Curve25519 alone, below the crypto baseline: whoever later breaks it can read a recording. `install node` and the page say so in one line. The key is made once. A new one comes only from deleting `path.key` and restarting the agent, and it is published at the next session.
- **One path, between two machines that reach each other directly.** The second machine reaches the first on the TCP port, and each reaches the other on one UDP port. There are no relays and no NAT traversal. The MTU is not measured: it is fixed at 1420, and TCP's segment size is clamped to 1360. Peers are per pair, so nothing stops at two nodes, but three nodes are shown only as fake ones.
- **TCP and IPv6 only across.** `ports` allows only `tcp` in the seed, so UDP across would need that enum widened, rules for it and a test. An instance's IPv4 has no route across and is dropped at its own node. A second address family would go into every set, route and allowed list. Neither is cheap enough here.
- **No fence and no damping.** A replace-now workload may run twice while a cut-off node stays up. A link that keeps dropping for longer than a session's expiry places it again each time, until nothing is left to move to.
- **No trust in placement.** A workload's secrets go to whichever node the rule picks. What an operator can do today:
  - join only a machine trusted as much as the first;
  - `node remove` one that is not;
  - keep a workload on the first machine by giving it a volume. A workload with any mount goes to the smallest name, and its volume then fixes it there. That is a side effect, not a control.

  **The smallest thing that would let a workload say where it may run, for the owner to decide, not built:** `workload.nodes`, a list of node names, default empty for any. Placement and Replace now would choose only among them, and plan would warn when none of them is joined. The alternative is `tenant.nodes`, set by the parent tenant, which keeps the choice with the operator. Either is a seed field: decided before S0 lands, it goes into release 12; otherwise it waits for release 13.

## What could go wrong

1. **Release 11 waits for the standing install,** and release 12 waits for release 11.
2. **A closed UDP port.** WireGuard does not answer a packet it cannot authenticate, so nothing can probe the port. The pair never makes a handshake, the page does not answer, and the control plane does not know why (Not settled, 1).
3. **An address moves between a local interface and a peer.** If the agent keeps the order wrong, `Check` refuses the description, or two routes for one /128 overwrite each other. Guard: decision 15, and X.4.
4. **An agent restart longer than the expiry** places that node's replace-now workloads again, while its own instances run on (the unit's `KillMode=process`). An agent's update takes seconds. On one node there is nowhere to move.
5. **An apply that fails half way.** The rules load first (N0-i). The agent's own table lets an instance's interface reach the device and nothing else, so with no device a packet is dropped, never sent in clear.
6. **Two nodes at different protocols during a raise.** R0118 stays open until both are raised. The order is the control plane, then each agent.
7. **The lag of a backend's readiness across nodes,** up to one report and one keepalive. A request in that window meets a backend that is down, as one does today for a local backend that just stopped.

## What the rewrite should take from it

- An address comes from identity, not from the node. So a move changes only peers, and a second node needed no change to names or calls.
- One fact, "this instance is placed on that node", gives the peers, the allowed addresses and both nodes' rules. Each of the three checks must hold alone, and is tested alone.
- A node says what it enforces by what it publishes, here a key, rather than by a level to keep in step.
- Readiness of a backend across nodes, carried through the control plane, is a lag. The rewrite's mesh may check health directly.
- With no volume, Replace now is bounded only by a reconnect and a stop grace. A real bound needs an epoch or a lease on the node.

## What would change the documents

These are made by the supervisor, in one pass after slice D:

- `docs/design.md`: Networking (the part of the path that is built), Nodes, and "When the control plane is unreachable" (Replace now is built when declared; with no volume there is no fence, and the store wins on return);
- ADR 0019's first-build sentence ("replaces nothing yet");
- ADR 0023 (three checks across nodes, the node's own calls, the clamp);
- ADR 0024 (the path is wired, and the endpoint comes from the connection);
- ADR 0028 (protocol 16, and a published key in place of a capability level);
- CONTEXT.md, "Cut-off behavior" and "Protocol version". No new term.

## What the standing install needs

It has one node, so release 12 must change nothing it runs.

1. **Release 11 taken and closed first.**
2. **Nothing new on its machine.** It needs no `wireguard-tools`: without it, the agent publishes no key, and `node_session` is not written. With it, the key is written once and the endpoint stays empty, since its agent dials loopback. With no peer the agent makes no device, no table and no listening port (N.0, C.8). No workload declares `replace-now`, and there is nowhere to move one.
3. **How that is shown.** On a laptop: `carry-forward.sh --expect carried`. Then `nextgen debug release-plan` on a copy of the install's store, from its newest store backup. Expected: changed `workload` and `node_session`, R0118 new, R0117 reworded, two changed declarations, and no new kind. Then `scripts/raise-rehearsal.sh` on a fresh one-node test machine from release 11's tree. After it, five readings:
   - `ip link show nextgen-wg` fails;
   - `nft list table inet nextgen-path` fails;
   - no UDP socket listens on 51820;
   - every instance keeps its execution and start time;
   - `status` reads `undeclared_reads` 0.
4. **Before the raise,** a store backup taken and listed at the target, and every volume's newest backup good. Release 11 refuses a raised store, so the way back is that backup.
5. **The raise,** the control plane first, then the agent, as release 11's was. The same five readings are taken on the install.

## Not settled

1. **A closed UDP port.** (a) The agent logs a peer with no handshake 60 s after it was applied. (b) The report carries each peer's last handshake, and R0118 gains the reason "no handshake from node X since T". (a) is cheaper. (b) needs a protocol field, so it must be settled before S0.
2. **A node's device once its last peer goes.** (a) It is kept, with no peer, as N0's P.8 left it. (b) It is removed, so that the node is as one that never had a peer. (a) is cheaper.
3. **Trust in placement:** `workload.nodes` or `tenant.nodes`, or neither (above). The owner's, before S0.
4. **The bounds:** the 90 s of 5.2 and the figures of X, each set from its first run.
5. **gVisor as the caller** keeping the clamped segment size. N0 ran it as the callee only.

## Found wrong, in second-node.md and the code

- **R0117's facts cannot gain a field.** P0514 refuses it, so the line goes into `then` (decision 13). Second-node's slice R already put it there.
- **Capability 3, and `node` on `Call` and `Backend` (decision 6, item 2), are not needed** (decisions 5 and 9). `Backend` gains `ready`.
- **"`Hello` gains `mesh_endpoint`, an IP and a UDP port":** the first machine's agent dials loopback until `install node` runs. The endpoint's address comes from the connection (decision 7).
- **C.6's "the route's backend there is withheld":** the backend is sent without `ready`, and a set sent at 15 does not change (decisions 10 and 11).
- **Slice N, as "Found in slice N as written" names it:** the break, N.6, and the node's own calls are corrected in N above.
- **"`install node` and `install --join` each check that the other side answers and name the port":** a WireGuard port answers nothing it cannot authenticate (Not settled, 1).
- **"Readiness of a backend on another node lags by up to one report":** it is up to one report and one keepalive.
- **Whether `controller:diagnoses` and `controller:instances` declare new reads (decision 6, item 5):** both do. Both declarations change.
- **In the code:** R0117's end, for an instance placed on another node, would say its node "has a connection open again". R words it (decision 14).
- **In the code, on release 11 today:** since slice P, a workload with no volume can be placed on a second real node. There, a route on the first machine's gateway never reaches it, because readiness is local only, and a caller across is dropped. Nothing diagnoses it. Until release 12 a second machine is fit only for workloads with no route and no caller across. R0118 is what names it.
