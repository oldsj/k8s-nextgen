# Release 12: the path between two nodes, wired, and Replace now when declared

Release 12 does two things the owner took on 12 December 2026. It wires the encrypted path between two nodes to the control plane: the node's half is built and driven by hand ([second-node.md](second-node.md), "Build log: N0"), and nothing feeds it yet. And it places a workload on a silent node again only when the workload declares `cut_off: replace-now`. Both need one seed change and node protocol 16, landed once, by one slice, before the others start.

This plan was written on 12 December 2026 at commit `4932ecf`: release 11, open, and node protocol 15. No code was written for it. Every "today" below was read from the code at that commit, and the place is named. Where the code contradicts second-node.md, the code is right, and the last section lists each case. `8ff55ce`, which landed after this base, changed only the words of a placement's reason, and nothing here rests on those words. The codes `R0118` and `P01xx` [replace-pinned] are **placeholders**. Release 12 and protocol 16 are the next numbers; the supervisor gives them.

Release 12 opens once the standing install has taken release 11 ([release-11.md](release-11.md), Part 3). Until then none of it lands.

**Release 12 is closed.** The standing install took it on 13 December 2026 with its store kept, so its seed and node protocol 16 no longer change; what a later fix corrects in its code is a change, not a release. The raise and the start that refused during it are in the last build logs below. What follows it is [release-13.md](release-13.md).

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

**Found wrong in this plan, after S0 and its check.** "The rule for field identities" holds on a carried store only: there a new field takes its kind's next free identity. A fresh compile numbers every top-level field of a kind before any sub-field, so on a fresh store `workload.cut_off` is 18 and every sub-field after it moves up one, where a store carried from release 11 gives it 40, and the check read 38 on a store carried straight from release 10. Reads go by name, so nothing rests on the number ("Build log: S0"). And "A release 11 store carried forward" is not the only path: release 12 also carries a release 10 store straight forward, release 11's changes and its own in one finalize entry. The check of S0 ran that once. `scripts/carry-forward.sh --expect carried --also-from ba6b56f` now covers it, as F.8 ("Build log: tidy").

## Build log: S0

Release 12's whole seed and node protocol 16's schema, built ahead of the release and held unmerged until release 11 closes. Nothing new is served. Plan refuses `cut_off: replace-now`, and nothing fills or reads the new fields. "Release 11's last commit", for the carry-forward, is the release 11 of this slice's base, `d4ab7a9`.

### What was built

- **Release 12 and its pin** (`internal/release/release.go`, `internal/kinds/release.go`). `SeedPins[11]` is not touched.
- **The seed** (`internal/kinds/seed.go`), exactly as "The seed" above gives it:
  - `workload.cut_off`, last, after `files`;
  - `node_session.mesh_key` and `mesh_endpoint`, last, after `boot`;
  - R0117's help reworded, with its facts unchanged;
  - R0118, new, last of the workload's diagnoses.
- **Declarations** (`internal/kinds/controllers.go`). `controller:instances` reads `cut_off` on `workload` by self. `controller:diagnoses` does too, and lists R0118. `internal/kinds/reads.go` gains `WorkloadCutOff`.
- **Node protocol 16** (`internal/nodeproto`):
  - `Hello.mesh_key` and `Hello.mesh_endpoint`, each a pointer to a string;
  - `Assign.peers`, a list of `Peer` (`name`, `public_key`, `endpoint`, `node_address`, `instances`);
  - `Assignment.callers`, a list of `Caller` (`address`, `node`, `ports`);
  - `Backend.ready`, a pointer to a bool;
  - `ProtocolMax` 16, `Pinned[16]` and `PathSince`.

  Each new field is left out when absent. Nothing fills any of them.
- **Plan's refusals** (`internal/admission/shapes12.go`, new; one call beside `checkShapes11` in `internal/admission/controllers.go`). On a workload with any mount, `replace-now` is refused with P0108 [replace-pinned] at `cut_off`, in the plan's words, for good. On any other workload it is refused with P0525, not built, until slice R. The mount check comes first, so a workload with a mount always gets P0108.
- **A test hook to read the frames.** `nodeproto.Conn` gains `Tap`, which is given each received payload before it is decoded. The fake node gains a hidden `--test-frames FILE`, refused without `NEXTGEN_TEST_HOOKS=1`, which appends each frame to FILE as it came. The fake node decodes protocol 16 with the schema's own types, so nothing else in it changed.
- **Scripts:**
  - `scripts/release-12-shapes.sh`, new;
  - `scripts/release-11-shapes.sh` prints `SKIP` and exits 0 on a tree that is not release 11, as `release-10-shapes.sh` does;
  - `scripts/stage3.sh`, step 7, expects field 41 for a person's new workload field, where it expected 40. On a fresh store `cut_off` takes 18 and the sub-fields move up one, so the kind's next free identity is 41.

### Differences from the plan, and why

- **The plan's identity line is false for `cut_off`, and the script does not print it.** The plan says "PASS the three new fields have the same identities on the carried store and on a fresh one", and its rule says a new field "takes the next free identity". That holds on a carried store only. A fresh compile numbers every top-level field of a kind before any sub-field (`compile`, `internal/kinds/kindkind.go`). `workload` has lists of records, so on a fresh store `cut_off` is 18 and every sub-field after it moves up one. On the carried store `cut_off` is 40, release 11's next free identity. `node_session` has no record, so `mesh_key` 9 and `mesh_endpoint` 10 are the same on both. The script prints what holds instead:
  - on the carried store, each new field is its kind's next free identity, and every other field and sub-field keeps the identity release 11 gave it;
  - on a fresh store, `node_session`'s two are the same, and no top-level field of `workload` moves but `cut_off`.

  This is not new. Plans/stage3.md, decision 4, says compiled identities no longer equal stored ones and reads go by name. The standing install's store already differs from a fresh one: it was raised from release 6 to 7, and release 7 added `workload.hold`. Release 11's S0 could claim equal identities only because its new fields were sub-fields, which are numbered last on both. Making them equal would mean the seed stating every identity, which is stage 3's option (b), or numbering a fresh compile's fields in another order. Either would change every fresh store's identities.
- **R0117's words of `then` are not changed.** The plan lists them under the seed, but they are `controller:diagnoses`' text in `internal/controllers/diagnoses.go`, which slice R holds. The stay form would also tell a person to write `cut_off: replace-now`, which plan refuses until R. The reworded help, which is seed, is in.
- **The fake node does less than decision 17 says.** It does not send a key made for each run, and has no `--endpoint`, no `--no-path` and no printing of peers and callers. The brief gives those to slice C. At release 12 the fake node offers 16 and sends no key, so it is a node with no path. `--protocol 10-15` was already there.
- **A test hook,** `Conn.Tap` and the fake node's `--test-frames`, added because the step 5 comparison needs the frames as they came. Decoded and encoded again, they would hide a field that is sent and not decoded.
- **The PASS lines carry the plan's words with a parenthetical of what was counted,** but for the identity line above.

### Shortcuts

- **The hook is outside this slice's own files,** as in release 11: one line in `internal/admission/controllers.go`.
- **The frames file holds secret values and file contents.** It is written in the script's work folder, which a pass removes and a failure keeps, like the rest of it.
- **`carry-forward.sh` prints no ADDED line for `node_session`.** Its object comparison names only the workload's new field. `release-12-shapes.sh` reads each `node_session` itself, after the raise and after the fake node reconnects.

### Pins

- Release 12's seed: `sha256:132f59ca6a6e5cfa5d85b70ef372c02d04ba4affde3619caebe99aef6c985546`.
- Node protocol 16's schema: `sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

Both are first pins. Unmoved, as checked by step 1 against the list in `release-12-shapes.sh`:

| Pin | Value |
|---|---|
| release 11 | `sha256:04761b6dd2ef084b9797543418953cf0d5d3c3da5fcb53c145fe886491434226` |
| protocol 10 | `sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28` |
| protocol 11 | `sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679` |
| protocol 12 | `sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b` |
| protocol 13 | `sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6` |
| protocol 14 | `sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a` |
| protocol 15 | `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d` |

**Held unmerged: what a change to release 11 costs.** Release 11's pins appear three times: `SeedPins[11]` in `internal/kinds/release.go`, `Pinned[10]` to `Pinned[15]` in `internal/nodeproto/check.go`, and the list `OLD_PINS` in step 1 of `release-12-shapes.sh`. If release 11's seed or protocol 15 moves before it closes, a rebase does four things:
1. It takes main's `SeedPins[11]` and `Pinned[15]`.
2. It writes the same values into `OLD_PINS`.
3. It sets `SeedPins[12]` and `Pinned[16]` to what `nextgen debug seed --check` and `nextgen debug protocol --check` print. Release 12's seed pin moves with any change to release 11's seed, since the seed is one text. Protocol 16's pin moves only if protocol 15's schema does.
4. It runs `scripts/release-12-shapes.sh`.

Step 3 of the script reads release 11's identities and next free identity from the release 11 store, so it needs no edit. `stage3.sh`'s field 41 moves if release 11 gives `workload` another field or sub-field.

### Results

`scripts/release-12-shapes.sh`, on a laptop, with fake nodes. With `NEXTGEN` unset it builds the binary, and builds release 11 from this repository's history: the parent of the commit that raises the release, or HEAD while that commit is not made.

```text
PASS pins: release 12's seed and protocol 16's schema are their pins; release 11's seed and protocol versions 10 to 15 are what they were
PASS a release 12 server starts on a fresh store (cluster version 12, seed sha256:132f59ca6a6e5cfa5d85b70ef372c02d04ba4affde3619caebe99aef6c985546, no failed entry)
PASS a release 11 store is carried forward in one finalize entry: every workload reads cut_off stay, every node_session reads mesh_key and mesh_endpoint empty, and no instance is started again (workloads web api done filed held; node_session fake-a before and after the fake node at 15 reconnected; the instance list and the fake node's instances, each with its identity, generation, start time and assignment, the same byte for byte; the 20 entries before it unchanged, cluster version 12, no failed entry; scripts/carry-forward.sh --expect carried with the same binaries: 30 checks passed, among them 5 that no instance is started again)
PASS the three new fields' identities: each is its kind's next free identity on the carried store, every other field and sub-field keeping the one release 11 gave it (workload cut_off=40; node_session mesh_key=9 mesh_endpoint=10); a fresh store gives node_session's two the same, and workload's cut_off 18, since it numbers top-level fields before sub-fields: the plan's "the same identities on the carried store and on a fresh one" holds for node_session's two, not for cut_off (plans/release-12.md, "Build log: S0")
PASS nextgen debug release-plan on a copy of the release 11 store prints the plan the server then prints, and writes no entry (14 lines, line for line; the copy's 20 entries unchanged, no finalize entry; the store's own directory untouched)
PASS cut_off replace-now is refused at plan as not built (P0525), and on a workload with a mount as [replace-pinned]; nothing is written ([replace-pinned] is P0108; by plan and by apply, the index staying 8; cut_off stay, and cut_off left out, plan with a mount and without)
PASS a fake node held to version 15 is sent, byte for byte, the frames a release 11 control plane sends it (every frame release 12 sent it is the same bytes as one release 11 sent, its session number, a set's version, an ack's sequence number, a ping's tick and the welcome's cluster version, 11 then 12, aside; release 12's sets are release 11's last set; no peers, callers, ready, mesh_key or mesh_endpoint)
PASS status reads undeclared_reads 0 (the carried store, once the fake node at 15 had taken its set from release 12; the fresh store, after step 4)
PASS all steps
```

The raise's plan, as the server printed it and as `debug release-plan` printed it first:

```text
release 12 brings this store forward from cluster version 11, in one finalize entry that adds 0 schema objects. The plan:
  ~ kind workload revision 1 -> 2
    + cut_off (field 40): enum, default "stay"
    ~ diagnosis R0117: reworded
    + diagnosis R0118
  ~ kind node_session revision 1 -> 2
    + mesh_key (field 9): string, default ""
    + mesh_endpoint (field 10): string, default ""
  ~ controller instances: its declaration changes in reads
      reads: + workload [cut_off] by self
  ~ controller diagnoses: its declaration changes in diagnoses, reads
      diagnoses: + R0118
      reads: + workload [cut_off] by self
  cluster version 11 -> 12
```

The two refusals, as plan printed them:

```text
error[P0525] w1.cut_off: cut_off replace-now is not built in release 12: a workload whose node is silent waits for it (plans/release-12.md, slice R); leave cut_off out, or set it to stay
error[P0108] w2.cut_off: workload w2 mounts volume data, which is fixed on its node, so it cannot be placed elsewhere while that node is silent: remove cut_off, or keep it at stay
```

Step 5 compared release 11's session of 21 frames (welcome, assign, ack, ping, file_content) with release 12's of 11 (welcome, assign, ack, ping). Both sessions were at protocol 15.

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/precheck.sh scripts/release-12-shapes.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `release-12-shapes` passed; `PRECHECK PASS (logs removed)`.
- `scripts/carry-forward.sh --from d4ab7a9 --expect carried`: `PASS carry-forward: CARRIED, release 12 on a store of release 11, in 22 s`. Its five F.5 checks say no instance was started again.
- `scripts/stage2.sh`: `PASS`.
- `scripts/stage3.sh`: `PASS`. Step 7 reads field 41.
- `scripts/files.sh` (the fake node steps): `PASS the fake node steps`.
- `scripts/second-place.sh`: `second-place.sh: 7 of 7 passed`. Its fake nodes offer up to 16, by the schema's constants, and send no key. The version each session took was not read.
- `scripts/release-11-shapes.sh` prints its `SKIP` line and exits 0.
- `go test ./internal/nodeproto/ ./internal/controllers/` passed. `go vet` on the changed packages was clean, and `gofmt -l cmd internal` printed nothing.

**The break,** as the plan gives it. `workload.cut_off` was added to the placement's copies, with a `cut_off` field of the same type on `placement`, and the binary was built. `scripts/carry-forward.sh --expect carried`, release 11 against that binary, then failed:

```text
REFUSED: release 12 on a store of release 11
FAIL the outcome is REFUSED, --expect carried
      error[P0512] copies change from [workload.image workload.command workload.ports workload.isolation workload.lifecycle workload.memory workload.env workload.mounts workload.secrets workload.secret_versions workload.user workload.files] to [... workload.files workload.cut_off]
PASS refused by name: error[P0512]
PASS the store's entries are unchanged, byte for byte (34 entries)
PASS no finalize entry
FAIL carry-forward: REFUSED with 1 failed checks, in 7 s
```

The seed was restored, and `debug seed --check` read release 12's pin again.

**One break of each new step.** Each was undone at once. A break that changes the seed also set release 12's pin to the broken seed for its run, since step 1 would fail first otherwise.

| Break | Where it failed |
|---|---|
| protocol 13's pin changed by one character in the source | step 1: "the protocol pin of 13 moved" |
| `mesh_key`'s default set to `none` | step 3: "node_session fake-a reads mesh_key "none" after the raise, want empty" |
| `cut_off` placed before `files` in the seed | step 3: "a fresh store moves workload's top-level fields" |
| the call to `checkShapes12` taken out | step 4: plan of a workload with `replace-now` exited 0 |
| `Assign.peers` without `omitempty` | step 5: release 12's assign frames hold `"peers"`, and its sets are not release 11's last set |

**Not run here:** a real node, or the agent at 16 (it offers 16 at release 12, through the schema's constants, and sends no key). An agent at 16 meeting a release 11 control plane was not run. Nor were `scripts/raise-rehearsal.sh`, `two-tenants.sh` (another builder holds it), the standing install's store, or any script not named here.

### Limits

- Nothing new is served. No session's key or endpoint is written, no set carries a peer, a caller or a backend's readiness, and nothing opens R0118. `cut_off` is accepted only at `stay` or left out.
- Step 5 compares one scenario's frames: a set with secrets, declared files, a mount, a call, a job, a held workload and a gateway's route. Release 12's session sent no `file_content`, since the fake node already held the files. No backup or restore order was in either session.
- A carried store's `cut_off` identity differs from a fresh store's, as described above. The code reads it by name.
- **`scripts/two-tenants.d/80-cpu.sh` fails at release 12 on a real node, and was not changed.** Its step at line 378 accepts an agent's session at protocol 14 or 15 only, and at release 12 the agent speaks 16. The fix is one more case, `*", protocol 16"`. The file sits under `two-tenants.sh`, which another builder holds, and it needs a real node.

### Assumptions, each new: for the owner to overturn

1. **Not settled, 1, taken as (a): a node's report does not carry each peer's last handshake.** The agent logs a peer with no handshake. Protocol 16 has no field for it, and R0118 has no reason "no handshake" (design; the supervisor's default).
2. **Not settled, 3, taken as neither: there is no `workload.nodes` and no `tenant.nodes`.** Placement knows no trust, as in release 11 (design; the supervisor's default).
3. [replace-pinned] is P0108, refused at plan and at apply on a workload with any mount, not only a pinned volume. The message names the first mount's volume (code).
4. A workload with a mount and `replace-now` gets P0108, not P0525 (code).
5. R0117's words of `then` wait for slice R, though the plan lists them with the seed (code).
6. The fake node's frames hook is behind `NEXTGEN_TEST_HOOKS=1`. `nodeproto.Conn.Tap` is a field any caller could set, and only the fake node does (code).
7. The frame comparison sets aside the session number, a set's version, an ack's sequence number, a ping's tick and the welcome's cluster version. A frame of any other layout fails it (code).
8. `release-11-shapes.sh` skips on a later release (code).
9. The script states the identities that hold in place of the plan's line (code).

### Sentences for the ADRs and CONTEXT.md

For the supervisor's pass after slice D:

- ADR 0028: "Protocol version 16 adds the node's WireGuard key and endpoint to its Hello, the peers of a node's assignment set, an instance's callers on other nodes and a backend's readiness on another node. Each is a pointer or a list left out when absent, so a session below 16 is sent what release 11 sends it."
- ADR 0019 and design.md, "When the control plane is unreachable": "A workload declares `cut_off: stay | replace-now`, default `stay`. Release 12 declares it. Plan refuses `replace-now` on a workload with any mount for good (P0108), and on any workload until it is built (P0525)."
- ADR 0017: "R0118 names an instance with no path to a node it needs."
- CONTEXT.md, "Cut-off behavior": the field is `cut_off`, and a workload with any mount stays.
- For the rewrite: a new top-level field of a kind that has lists of records has one identity on a store carried forward and another on a fresh store. Reads go by name. A seed that states every identity would make them equal.

### Invariants

- A release 11 store is carried forward in one finalize entry. Every workload reads `cut_off` `stay`, every `node_session` reads `mesh_key` and `mesh_endpoint` empty, and no instance is started again.
- A session at protocol 15 is sent what release 11 sends it, byte for byte, but for the session number, the set's version, the ack's sequence number, the ping's tick and the welcome's cluster version.
- `cut_off: replace-now` is never applied in release 12 until slice R, and never on a workload with a mount.
- Release 11's seed pin and the pins of protocol 10 to 15 do not move.

### The feature-table sentence

Release 12 (node protocol 16) declares a workload's cut-off behaviour and what a node publishes for the path between nodes, and refuses `replace-now` at plan. It carries a release 11 store forward in one finalize entry, and sends a node held to protocol 15 what release 11 sends it.

## Build log: C

The control plane's half of the path between nodes, on fake nodes, built on slice S0 and held unmerged with it. A node at protocol 16 publishes a key and an endpoint, and its `node_session` records them. Each node is sent the peers its own placements need and no others, its instances' callers on other nodes, and the readiness of a route's backend on another node. A session below 16 is sent none of it. R0118 opens on an instance that needs a node it has no path to, and ends when the path exists. No agent was changed, and no real node was used.

### What was built

- **What a Hello publishes** (`internal/session/path.go`, new: `meshOf`). Only at protocol 16 or above. A key is recorded when it is base64 of 32 bytes. An endpoint `ADDR:PORT` is recorded as stated, in its canonical form. `:PORT` takes the address from the connection's source, and a loopback or unspecified source records none (decision 7). A port of 0, a zone, an unspecified or a multicast address records none. Anything malformed records none, with one line in the server's log, and `nextgen node` shows the same line under "published".
- **The record** (`internal/session/serve.go`, `open`). The key and endpoint go into the one decision each case of `open` already writes (a first join, a join after removal, a takeover), and only where they differ from the record. The reason gains "; for the path between nodes, key K and endpoint E". The same agent again writes nothing when nothing changed. With a new key or endpoint it writes one decision, "node N: the same agent again, run R; for the path between nodes, …", or adds them to the decision for a new boot. A session below 16 publishes nothing, so a node that returns at 15 has its key and endpoint cleared.
- **What each node is sent** (`internal/session/path.go`, `pathFor`, called from `assign` in `serve.go`). It reads the placement facts from the store at the set's own read (`internal/view/path.go`, new: `Path` and `NodeActors`): each live, placed, not held instance with an address, on a joined node; each instance's declared calls, resolved in the workload's own tenant to instances among those; each route on a gateway of those nodes, to its backend's instance. For the node whose set is built:
  - a call from one of its instances to one on node M: M is a peer, allowing the callee's address;
  - a call from an instance on M to one of its instances: M is a peer, allowing the caller's address, and the callee's assignment names the caller, with its node and the callee's ports;
  - its gateway's route to a backend on M: M is a peer, allowing the backend's address, and the backend carries `ready` as M last reported it (`evidence.Health`);
  - a gateway on M with a route to one of its instances: M is a peer allowing its node address alone, and the instance's assignment names M's node address as a caller on the route's port.

  A pair has a path when neither node has a reason against it: a session below 16, no key, or no endpoint. Peers, callers and readiness are filled only at 16 and only for a pair with a path. Peers are sorted by name, with each one's key and endpoint from its record and its node address from its actor. With fewer than two joined nodes nothing is read and nothing is sent. A node whose token was removed is left out, as a removed node is.
- **R0118** (`pathFor` and `setPathless` in `path.go`; R0118's lines in `internal/controllers/diagnoses.go` and `runtime.go`). At every protocol, the set records each of the node's instances that needs a node it has no path to: the first such node by name, and why, the other node's reason named before this node's own. The record is in memory only, as R0115's is. A change to it reaches `controller:diagnoses` through `OnFramed`, as the observation `node.session` with the key `p:` and the instance. The candidate is checked for a placed instance after R0115. R0118 ends `lifted` once the record ends, and the end draws on the damping bucket as a ready end does.
- **A kick on every open** (`serve.go`). A new session can change what every other node is sent (its protocol, its record), so every session rebuilds its set at once, not at its next keepalive.
- **`nextgen node NAME`** (`internal/cli/nodes.go`; `Info` in `internal/session/session.go`). Three lines for a joined node: `path` (ready, or none and why; the recorded key and endpoint), `published` (why something the Hello gave was recorded as none, when it was) and `peers` (the peers of the last set built for it). `--field` takes `protocol`, `mesh_key`, `mesh_endpoint`, `path` and `peers`.
- **The fake node** (`cmd/nextgen/fake_run.go`), as decision 17 gives it. At 16 it makes an X25519 key for each run and prints "path key K, endpoint E" at its start. `--endpoint ADDR:PORT` (default `127.0.0.1:51820`) and `--no-path` are new. It prints its peers, its instances' callers and its backends' readiness each time they change. `internal/fakenode` was not changed.
- **`scripts/second-peers.sh`**, new: three fake nodes, two tenants, a gateway on the first node, and two more nodes for C.5 and C.6, then a second control plane with one node for C.8. Each fake node writes the frames it receives (`--test-frames`), and the script reads each node's last set from them.

### Differences from the plan, and why

- **No controller reads the two new fields.** Controllers read `node_session` through `view.NodeSession`. When it read `mesh_key` and `mesh_endpoint`, the read check failed `controller:instances` with C0101. The two fields are now read only by `NodeSession.WithMesh`, which only `internal/session` calls. A controller that needs them would need its declaration changed, which is a change to the seed.
- **R0118's end names no node.** The plan gives no words. `controller:diagnoses` does not declare `diagnosis.facts`, so the end cannot read which node the open diagnosis named. The reason is "W: its instance's node has a path to every node it needs, or needs none now; R0118 ends".
- **A node whose token was removed, and not yet removed itself, is left out of the path.** The plan does not say. Without this, R0118 opened on the callee of an instance there, for the moment between `token remove` and `node remove`, with a reason the plan does not have.

### Shortcuts

- **Each set reads every tenant's placements, calls and routes.** `view.Path` reads them at each rebuild of each node's set, which is at each keepalive. The cost grows with nodes times instances, and was not measured.
- **A what-if reads the registry's record of what a set lacks as it is now.** It has no copy of its own.
- **The records of a removed node stay in memory** until the control plane restarts. Each is keyed by instance and generation, so none applies to a later generation.

### Pins

Unmoved. `nextgen debug seed --check` prints `ok sha256:132f59ca6a6e5cfa5d85b70ef372c02d04ba4affde3619caebe99aef6c985546`, and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results

`scripts/second-peers.sh`, on a laptop, with fake nodes and `NEXTGEN` unset, so it vets and builds the binary:

```text
PASS C.1 each node's node_session records its mesh key and endpoint in one decision, shown in history; the same Hello again writes nothing; a new key writes one decision
PASS C.2 a route on node A's gateway to an instance on node B: A is sent B as a peer allowing B's node address and that instance alone; B is sent A allowing A's node address alone, and the instance's assignment names A's node address as a caller on the route's port; the backend carries ready as B last reported it
PASS C.3 a declared call from an instance on B to one on A: B is sent A as a peer allowing the callee; the callee's assignment names the caller's address and node, with the callee's ports
PASS C.4 a node with no call, caller or route across is sent no peer
PASS C.5 an instance placed again on another node leaves the old node's allowed addresses and enters the new one's in the next set each node is sent
PASS C.6 a node held to 15, and one at 16 with no key: neither is anyone's peer; a backend there is sent without ready; R0118 names both nodes and why, and ends once the node speaks 16 with a key
PASS C.7 three nodes and two tenants: each pair is told only what it needs, and no instance of tenant b is in a peer or a caller list because of tenant a's calls
PASS C.8 one node alone at 16 with a key is sent no peer and no caller: its frames are byte for byte what it is sent at 15
PASS status reads undeclared_reads 0
second-peers.sh: 8 of 8 passed
```

What the nodes were sent in the passing run, as the script sums each node's last set:

```text
C.6, once node-5 and node-6 speak 16 with a key:
node-1: caller of a/db: a/front from node-2 ports 5432/tcp; caller of a/db: a/mover from node-3 ports 5432/tcp; peer node-2 instances a/front,a/slow,a/web; peer node-3 instances a/mover; peer node-5 instances a/old; peer node-6 instances a/nokey; ready a/nokey true; ready a/old true; ready a/slow false; ready a/web true
node-5: caller of a/old: node:node-1 from node-1 ports 8080/tcp; peer node-1 instances none
C.7:
node-1: caller of a/db: a/front from node-2 ports 5432/tcp; caller of a/db: a/mover from node-3 ports 5432/tcp; peer node-2 instances a/front,a/slow,a/web; peer node-3 instances a/mover; ready a/slow false; ready a/web true
node-2: caller of a/slow: node:node-1 from node-1 ports 8080/tcp; caller of a/web: node:node-1 from node-1 ports 8080/tcp; caller of b/api: b/front from node-3 ports 9000/tcp; peer node-1 instances a/db; peer node-3 instances b/front
node-3: peer node-1 instances a/db; peer node-2 instances b/api
```

**The break,** as the plan gives it: every node sent every other node's instances, a loop added to `pathFor` that allowed each instance on another node. With `SECOND_PEERS_KEEP_GOING=1`, which judges each step and goes on, C.2 to C.7 failed and C.1 and C.8 passed. C.4 and C.7 failed as the plan says:

```text
MISS in step "C.4 node-3 has a call (b/front to b/db) but nothing across": node node-3's last set says
      peer node-1 instances a/db; peer node-2 instances a/front,a/slow,a/web,b/api
    want
      nothing
MISS in step "C.7 three nodes and two tenants; b/front now calls db and api": node node-3's last set says
      peer node-1 instances a/db; peer node-2 instances a/front,a/slow,a/web,b/api
    want
      peer node-1 instances a/db; peer node-2 instances b/api
second-peers.sh: FAILED: C.2 C.3 C.4 C.5 C.6 C.7
```

The loop was taken out, and the binary built again.

**One break of each new step.** Each was built into a binary of its own, and the code was put back at once.

| Break | Where it failed |
|---|---|
| every node sent every other node's instances (the plan's) | C.2 to C.7, as above |
| the key and endpoint not recorded: `withMesh` given no fields | C.1: "node_session node-1 reads mesh_key "", want the key its fake node printed" |
| R0118 never opened: the candidate's check skipped | C.6: "a/old: diagnosis.code is "" after 30 s, want "R0118"" |
| a node alone given a path, and readiness sent for a backend on the gateway's own node | C.8: "a frame at 16 holds ready", "the last set at 16 is not the last set at 15, byte for byte" |

The C.8 break first passed. Its node, solo, stated the endpoint `192.0.2.1solo:51820`, which is recorded as none, so solo had no path and nothing was sent. The script now gives solo `192.0.2.20:51820`, and checks at 16 that solo's record holds its key and endpoint and that `nextgen node solo --field path` reads `ready`. The break then failed C.8, run from a copy of the script holding only C.8.

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/precheck.sh scripts/second-peers.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `second-peers` passed; `PRECHECK PASS (logs removed)`.
- `scripts/release-12-shapes.sh`: `PASS all steps`. Its fake node at 15 is sent what release 11 sends it, byte for byte, with release 11 built from commit `6638be9`.
- `scripts/second-place.sh`: `second-place.sh: 7 of 7 passed`. Its two fake nodes now publish a key at 16. Nothing crosses between them, since none of its workloads calls another or has a route, and nothing it checks changed.
- `scripts/files.sh` (the fake node steps): `PASS the fake node steps`, and `SKIP` for the real steps.
- `nextgen debug seed --check` and `nextgen debug protocol --check`: both pins, as above.
- `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean.

**Not run here:** a real node or the agent; any script not named above. Among those are scripts that start a fake node at 16 more than once on one folder (`node-link.sh`, `drain.sh`, `controllers.sh`, `hold.sh`, `second-join.sh`, `two-tenants.sh` and others). Each such start now writes one `node_session` decision, since the fake node makes a key for each run, and the fake node prints one more line at its start. A script that counts the decisions or waits for a still index around a restart could see that.

### Limits

- **No real agent.** Slice N builds the node's half. Nothing here shows that a node applies what it is sent.
- **A closed UDP port is not seen** (Not settled, 1). A pair with keys and endpoints has a path as far as the control plane knows.
- **A backend's readiness is as old as its node's last report** plus one keepalive, since the set is rebuilt at each keepalive and sent only when it changed.
- **R0118's help names the wrong node when the lack is the instance's own node's.** See "Found wrong in the shapes" below.
- **A node that goes silent keeps its last record of what its instances lack.** Whether R0117 or R0118 shows while both apply was not read.
- **`fake run`'s usage text** (`cmd/nextgen/fake.go`, not this slice's file) does not list `--endpoint` and `--no-path`.
- **Not tried:** two tenants whose instances share one node pair in both directions at once; a node that changes its endpoint alone; a removed node that joins again with a key; a takeover by a new incarnation with a key; a malformed key or endpoint from a fake node; a session that ends while its set is being built.

### Found wrong in the shapes

- **R0118's help names `{other}` only:** "install this release on node {other} … nextgen node {other} shows what it published". When the node without a path is the instance's own, the help names the wrong node. In C.6, a route backend on a node held to 15 reads "old's instance on node node-5 has no path to node node-1: node node-5's agent speaks node protocol 15, below 16", and its help says to install this release on node-1. The message is right; the help needs words that name the node the reason names, which is a change to the seed and moves its pin. Not changed here.

### Assumptions, each new: for the owner to overturn

1. A key or endpoint that is malformed is recorded as none, with a line in the server's log and in `nextgen node` (code).
2. A stated loopback endpoint is recorded. Only a loopback source address, for `:PORT`, records none (code).
3. The fake node's default endpoint is `127.0.0.1:51820` (code).
4. A node is judged from its record and the protocol of its open session. A node with no open session since the control plane started is judged by its record alone (code).
5. A node that returns at 15 has its key and endpoint cleared from the record (design).
6. Nothing of the path is read or sent with fewer than two joined nodes (code).
7. A node whose token was removed is left out of the path, as a removed node is (design).
8. Every new session makes every session rebuild its set (code).
9. R0118 goes on the instances at both ends of a call, and on a route's backend, not on anything on the gateway's side (design).
10. R0118 names the first needed node by name, and the other node's reason before the instance's own node's (code).
11. R0118 is checked after R0115 and before the codes from an execution's end, so while it is open it hides those (code).
12. R0118's record reaches `controller:diagnoses` through `OnFramed`, with the key `p:` (code).
13. R0118's end draws on the damping bucket (code).
14. R0118's end names no node (code).
15. `nextgen node` shows the path, what was refused of the Hello, and the last set's peers (code).
16. The fake node prints its peers, callers and readiness when they change (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0024: "A node is sent as peers only the nodes its own instances call, are called by, or share a route with. Each peer allows that node's address and those instances' addresses alone. A call is resolved in its own tenant, so another tenant's calls give no reason."
- ADR 0024: "A node's key and endpoint are recorded on its `node_session` in the decision that opens its session, and only when they changed."
- ADR 0023: "A route's backend on another node carries its readiness as its node last reported it."
- ADR 0017: "R0118 is opened from the session's record of what a node's set lacks. It is held in memory and written nowhere."
- CONTEXT.md, a "Peer" entry, apart from "Peering", which is between clusters: "A node another node's assignment set names for the path between nodes, with that node's key, endpoint and node address and the instance addresses there it may exchange packets with. Avoid: neighbour."

### Invariants

- A node is sent a peer only for a placement of its own: a call, a caller, or a route with a backend or gateway on that node.
- A call is resolved in the caller's tenant. Another tenant's calls add no peer and no caller.
- A session below 16 is sent no peer, no caller and no readiness, and no node is sent a peer for it.
- One node alone at 16 is sent what it is sent at 15, byte for byte, but for the welcome's protocol.
- No controller reads `mesh_key` or `mesh_endpoint`.

### The feature-table sentence

Release 12's control plane records each node's key and endpoint, tells each node only the peers, callers and backends' readiness its own placements need, and names in R0118 an instance with no path to a node it needs.

## Build log: N

**BUILT AND NOT YET RUN ON A REAL NODE.** The real agent's half of the path between nodes, at node protocol 16, built on the ahead branch above slice S0, without slice C. No machine was used. The laptop tests cover what touches no session: from a set to the description that `internal/agent/nodepath` applies. `scripts/second-path.sh` has real steps N.0 to N.10, written and never run; with no machines they print `SKIP`. Nothing here is proved on a kernel until those steps pass on two machines with C merged.

### The run on two machines, and what to look at first

Two fresh Ubuntu 24.04 machines (amd64, 2 GiB each, passwordless sudo, nothing of nextgen on them), which reach each other over IPv4 on TCP 7643 and UDP 51820 and can fetch packages and one image. A tree with C merged on this slice. From `experiments/first-build`:

```sh
NODEPATH_A_SSH=<first machine> NODEPATH_B_SSH=<second machine> scripts/second-path.sh wired
# with an ssh configuration file for them:
NODEPATH_A_SSH=<first machine> NODEPATH_B_SSH=<second machine> NODEPATH_SSH_CONFIG=<file> scripts/second-path.sh wired
# or the three set in experiments/local.env, and then:
scripts/second-path.sh wired
```

`PATH_KEEP=1` keeps the captures on the machines after a failure. The steps reboot the second machine once (N.10), leave the cluster on the first and node-2 on the second, and print how to remove them. `scripts/second-path.sh` with no mode runs P.0, P.1 to P.10 (with `PATH_A_SSH` and `PATH_B_SSH`) and then N.0 to N.10; P leaves its machines as it found them, so the same two may serve both.

Look first at, on each machine:

1. `journalctl -u nextgen-agent.service -o cat | grep '^path: '`. The hello's line says the key it published, or why it published none. Then one line for each thing the description left out, each change an apply made, and `path: no change: the path is as described (N peers)`. An apply that failed says so once and is tried again at each rebuild of the rules.
2. `sudo nextgen debug path show`: the description as applied, whether the machine is still as applied, and the five counters.
3. `sudo wg show nextgen-wg`: the peer, its endpoint, its allowed addresses and its last handshake.
4. On the first machine, `sudo nextgen get node_session node-2 --tenant root --field mesh_key`, and the same for `mesh_endpoint` and for node-1: what C recorded from each hello.

If a set carries no peer, the agent logs the hello's line and nothing more about the path: look at C. If the page does not answer at N.1 while both devices list their peer, look at the gateway's readiness. A backend on another node counts as ready only once an applied peer allows its address (assumption 5 below).

### What was built

- **`internal/agent/agent/path.go`** (new, any system). From what the agent holds (this node's name, key, prefix and address, the set's peers, its live instances with their veths, callers and calls, the addresses its interfaces still hold, and the gateway's backends), it builds the `nodepath.Description` for one apply:
  - one peer for each node the set names, allowed that node's address and the instances there that the set names;
  - for each local instance with something across, its callers on other nodes and its calls to them;
  - `node_calls`: the gateway's backends that a peer allows, at the route's port (decision 9).

  What it cannot apply it leaves out and says in a note, and it applies the rest:
  - a peer whose key, name, endpoint or node address cannot be applied as sent;
  - a peer with this node's own key;
  - a second peer with a name, key or node address already given;
  - an address an interface of this node still holds (decision 15);
  - an address another peer is allowed;
  - a caller that no peer allows, or that the peer allowing it does not name as its node.

  A port that is not TCP is left out without a note. So are a call and a backend that no peer allows. With no peer it gives nothing, unless the device or a record is already there (N.0, and Not settled 2 as (a)). `nodepath`'s own check runs last. `PathPort` is 51820.
- **`internal/agent/agent/pathnode.go`** (new, Linux):
  - **The key.** At the agent's start, `path.key` is made or read with `nodepath.EnsureKey`, mode 0600, whether or not WireGuard is on the machine.
  - **The hello.** At each connection the agent looks for `wg` on its PATH and for the kernel's module (loaded, built in, or a dry run of `modprobe`). With both, and a session that may speak 16, the hello carries the key and `:PORT`. Without them it carries no key, and one line, logged once per change, names what is missing.
  - **Each set.** Its peers are kept, and none below 16 (decision 11). The rebuild of the rules that follows applies the description only when it differs from what this process last applied. Nothing is applied before the process's first set.
  - **The gateway.** `pathReady` gives a backend's readiness.
  - **S0102 and S0110** take the path away with everything else, and S0110 takes the key too.
- **`internal/agent/agent/path_test.go`** (new). Five tests on the laptop: a set's peers and callers to the device's peers and allowed addresses, the three sets and the counters; the description unchanged when the set repeats; a peer gone when it leaves the set, and the device kept with none; nothing made with no peer; what is left out and its note.
- **`internal/agent/agent/agent.go`** gains:
  - `Options.PathPort` and the agent's `path` state;
  - the key made after the node's identity;
  - the hello's fields;
  - the set's peers taken after its gateways;
  - each execution keeping its assignment's `callers`;
  - the path removed when the agent stops everything, after the IPv6 forward is undone and before its own table goes (N0-i).
- **`internal/agent/agent/rules.go`.** Each rebuild of the rules builds the description, writes the agent's table, with the device's lines while the path is in use, and then applies the path when it changed.
- **`internal/agent/netns/rules.go`.** `Ruleset` takes the device's name. When given one, it adds two lines before `iifname "ngh*" drop`: IPv6 from an instance's veth to the device is accepted, and from the device to a veth. Without them the agent's own table drops everything that crosses. The path's table is what checks it.
- **`internal/agent/agent/gateway.go`.** A backend's `ready` comes from `pathReady`. A backend on another node has its readiness in the set (decision 10), and counts only while an applied peer allows its address. One on this node counts as its execution last reported.
- **`internal/agent/agent/adopt.go`.** `nextgen agent clean` also removes the device, its routes and its table.
- **`internal/agent/nodepath/apply.go`.** `Remove("")` takes only the kernel's parts, because `agent clean` has no state directory. **`internal/agent/nodepath/desc.go`** gains `AllowedIPs`, for the test.
- **`cmd/nextgen/agent.go`.** `--path-port`, 1 to 65535, default 51820 (decision 7).
- **`scripts/first/install`:**
  - `install node` installs `wireguard-tools`, recorded, after its checks and before the listener moves. When the listener did not move, it restarts the agent so that the hello publishes the key, and waits for the session.
  - Its summary says which packages it installed, that each machine must reach the other on UDP 51820, and, in one line, that the path has no preshared key and is below the crypto baseline. The line that said nothing between the machines is built is gone.
  - `install --join` installs `wireguard-tools` with its packages.
- **`scripts/home-trial/install.sh`.** `remove` deletes `nextgen-wg` and the table `inet nextgen-path`, should `agent clean` not have run. Its header says that `path.key` goes with the agent's directory.
- **`scripts/second-path.sh`.** The mode `wired`, the steps N.0 to N.10 with their helper `wlib.sh`, and the order above. P.0 to P.10 are unchanged. The `SKIP` of P.1 to P.10 now exits 1 when an earlier step failed, where it exited 0.

### Differences from the plan, and why

- **No address flag.** Decision 7 says that a machine with more than one address states its address. The real agent has a port flag only, so such a machine's endpoint is the source address of its TLS connection. The plan names only the port's flag for the agent.
- **`cmd/nextgen/agent_usage.go` does not show `--path-port`.** It is not this slice's file. One line is wanted there: `[--path-port PORT]`.
- **N.0 to N.10 read the session's key and endpoint with `nextgen get node_session NAME --tenant root --field mesh_key`.** That works on the pinned shapes. Step 1.2 of the plan expects `nextgen node node-2` to show them, which is C's to add.
- **The brief's general rule asks for a break of each new sub-step; this slice has one break,** as its own brief says.

### Shortcuts

- The path is applied from the agent's rebuild of its rules, with no loop of its own. A failing apply is tried again at every rebuild: after each set, each change to an execution, and every 0.5 s on a node with a gateway. Its failure is logged once until it changes.
- N.6 opens a node's check by deleting the path table's rule that counts into `drop_out` or `drop_in`, by its handle. It puts the table back by applying, with `nextgen debug path apply`, the description the agent last applied, read from the record of the last apply.
- The N steps install `tcpdump` on the first machine when it is missing, and leave it.

### Pins

Unchanged. On this tree, from a build of `cmd/nextgen`:

```text
$ nextgen debug seed --check
ok sha256:132f59ca6a6e5cfa5d85b70ef372c02d04ba4affde3619caebe99aef6c985546
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### Results

On a laptop only. Each was run once, with `NEXTGEN` unset.

- `go test -count=1 -v ./internal/agent/agent/`: nine tests pass, the four of the node's copy of files and the five new ones (`TestPathFromASet`, `TestPathUnchangedWhenTheSetRepeats`, `TestPathPeerLeavesTheSet`, `TestPathNothingMadeWithNoPeer`, `TestPathLeavesOutWhatItCannotApply`).
- `GOOS=linux go build ./...` and `GOOS=linux go vet ./...`: clean. `gofmt -l cmd internal` prints nothing.
- `scripts/precheck.sh scripts/second-path.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `second-path` passed; `PRECHECK PASS (logs removed)`. `scripts/second-path.sh` alone prints P.0's `PASS`, `SKIP P.1 to P.10` and `SKIP N.0 to N.10`, and exits 0. `scripts/second-path.sh wired` prints its `SKIP` and exits 0.
- `scripts/files.sh`, the fake node steps: 24 `PASS` lines, the real steps `SKIP`, exit 0.
- `bash -n` and `shellcheck` on `scripts/second-path.sh`: clean. `shellcheck -S warning` on `scripts/first/install`: clean.

**The break,** as the plan gives it. `allowedArg` in `nodepath/desc.go` was made to return the whole prefix for every peer. `go test ./internal/agent/agent/`:

```text
--- FAIL: TestPathFromASet (0.00s)
    path_test.go:75: the device:
         got  ["node-2 AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI= 192.0.2.2:51820 fd00:1:2::/48"]
         want ["node-2 AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI= 192.0.2.2:51820 fd00:1:2::2/128,fd00:1:2:1::a2/128,fd00:1:2:1::c2/128"]
--- FAIL: TestPathLeavesOutWhatItCannotApply (0.00s)
    path_test.go:166: the device:
         got  ["node-2 AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI= 192.0.2.2:51820 fd00:1:2::/48"]
         want ["node-2 AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI= 192.0.2.2:51820 fd00:1:2::2/128,fd00:1:2:1::c2/128"]
FAIL
```

The other three tests still passed. The file was restored and compared byte for byte with its copy, and the tests passed again. On two machines the same break should fail N.3, and N.6's third part at the callee's node, where WireGuard is the only check left.

**Not run:** every real step, N.0 to N.10; the agent on any Linux machine; a session at 16 with a control plane, since C is not on this base; the install scripts' new lines; the gateway reaching a backend across.

### Limits

- **Nothing here has run on a kernel.** The description and its notes are tested. The device, the routes, both tables, the hello's key and the gateway across are not.
- **For a short time after the gateway's node restarts its agent,** a backend on another node counts as not ready: from the first push to the gateway until the first apply, which follows the first set (inferred, not run).
- **`scripts/second-join.sh`, J.3,** fails on this tree: it requires that WireGuard is not installed on the second machine, and `install --join` now installs it. Its check is not this slice's to change. It wants the opposite.
- **`scripts/two-tenants.d/80-cpu.sh`** still accepts sessions at 14 or 15 only, as S0's log says.
- **`docs/getting-started.md`, "Optional: a second machine",** says nothing between the machines is wired until release 12. That is for the documents pass when release 12 lands.
- **N.5 checks IPv4 by the body that answers.** Each node gives IPv4 from its own pool, the same range on both, so srv's IPv4 may be a local instance's on node-2. Only srv's own answer counts as reached.
- **One peer only:** the steps never give a node more than one peer.

### Assumptions, each new: for the owner to overturn

1. **The agent has a port flag and no address flag** (code).
2. **`wg` and the module are looked for at each connection,** so the hello changes at the next session after `wireguard-tools` is installed (code).
3. **Not settled 2, taken as (a).** A node whose last peer goes keeps its device with no peer. A node that never had one makes nothing (design; the plan's leaning).
4. **What counts as "the path is in use":** a description applied by this process, or the device on the machine. Only then is a description with no peer applied, and only then does the agent's table carry the device's lines (code).
5. **The gateway counts a backend on another node as ready only while an applied peer allows its address,** as well as when the set says ready (design).
6. **A caller is kept only when the peer allowing its address has the name the caller gives as its node** (design).
7. **The description lists only instances with something across.** An instance with no caller and no call across is in no set (code).
8. **`nextgen agent clean` removes the path's device and table** (code).
9. **The key is made whether or not WireGuard is present,** and published only with both (decision 6, as read; code).
10. **Nothing is applied before the first set of a process,** so a restarted agent changes nothing until it is told (code).
11. **An ended execution's address stays out of every peer while its veth exists** (decision 15, as read; code).
12. **A failing apply is tried again at every rebuild of the rules,** every 0.5 s on a node with a gateway (code).
13. **`install node` restarts the agent when it installed `wireguard-tools` and the listener did not move** (code).
14. **`path.key` goes only with `remove --purge`,** or after S0110 (code).
15. **The variable names `NODEPATH_A_SSH`, `NODEPATH_B_SSH` and `NODEPATH_SSH_CONFIG`** (code).
16. **In `scripts/second-path.sh` with no mode, P.1 to P.10 run before N.0 to N.10** (code).

### Sentences for the ADRs and CONTEXT.md

For the documents pass once the steps have run:

- ADR 0023: "A node publishes its WireGuard key in its hello only when it finds `wg` and the kernel's module. The key is its promise to enforce the path. A node with no peer makes no device, no table and no socket."
- ADR 0023: "A node applies its peers and rules from each set only when they changed. An agent that stops leaves the device, its peers and its rules in place. An agent that starts again changes nothing until a set says otherwise."
- ADR 0014 or the gateway's ADR: "A gateway counts a backend on another node as ready when the set says so and the node's path allows its address."
- CONTEXT.md, Path: "A node's half of the path is its device, one peer for each node it reaches, and the path's table. All three are built from the assignment set."

### Invariants

The laptop tests prove these of the description. N.0 to N.10 are to prove them on a kernel.

- A peer is allowed only its node's address and the instances there that the set names, never the whole prefix.
- An address an interface of this node holds is never allowed from a peer.
- A caller, a call and a node call that no peer allows are never in the rules.
- A node sent no peer, with no device, makes nothing.
- The same set gives the same description, and the agent applies nothing for it.

### The feature-table sentence

Release 12's node agent (node protocol 16) publishes its WireGuard key when it can enforce the path, applies the peers and callers of each set to its device and rules, lets the gateway reach a backend on another node, and keeps the path while it is stopped. It is built and not yet run on a real node.

## Build log: N on two machines

Slices C and N together on two real nodes for the first time: the real agents at node protocol 16, wired to the control plane, on the ahead branch with both slices. `scripts/second-path.sh wired` ran three times, each on two fresh machines made for that run (Ubuntu 24.04, amd64, 2 GiB, 2 CPUs, one network, nothing of nextgen on them). The first run, on the tree as C and N left it, passed N.0 to N.10 with no change to any code. Nothing failed on the machines, so no fix went to the agent, the control plane or the shapes. The one change is to the script's words, and one check in N.10, so that the lines print as this plan writes them and the plan's break fails only what it names.

### What was built

- **No code.** `internal/agent`, `internal/session` and `internal/view` are as slices C and N left them.
- **`scripts/second-path.sh`**, mode `wired`:
  - Each `PASS` line of N.0 to N.10 now reads word for word as "N. The node's half" above. Eight of them read differently before. N.2 and N.9 already matched. What the old lines added (which instances, the counters, the seconds) is now a note above the line.
  - N.10's last check compares node-2's device after the reboot with the device before it. It compared the device with the addresses C.2 names, which is N.3's check, so under the plan's break N.10 would have failed too, for N.3's reason.

### Differences from the plan, and why

- **N.10 checks "as before", not "as C.2 names".** The plan's line for N.10 says only that the page answers again with no command. The script also checks that node-2's device is as it was before the reboot, which its note always said. N.3 checks the addresses.
- **None other.** The commands of "Build log: N" ran as written, with `NODEPATH_SSH_CONFIG` for the machines' ssh configuration and `TMPDIR` set to a scratch folder.

### Shortcuts

None new. The N steps install `tcpdump` on the first machine when it is missing. These machines had it.

### Pins

Unmoved. `nextgen debug seed --check` prints `ok sha256:132f59ca6a6e5cfa5d85b70ef372c02d04ba4affde3619caebe99aef6c985546`, and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results

From `experiments/first-build`, with `NEXTGEN` unset:

```sh
NODEPATH_A_SSH=<first machine> NODEPATH_B_SSH=<second machine> NODEPATH_SSH_CONFIG=<file> bash scripts/second-path.sh wired
```

The last run, on two fresh machines with the tree as handed back, in 246 s from the bundle's build to the last line:

```text
PASS N.0 node-1 alone at 16: no device, no nextgen-path table, no socket on the path's port; path.key is mode 600; with wg taken off the PATH, the Hello says no key and the log says why
PASS N.1 a page on node-2 answers at its name through the gateway on node-1
PASS N.2 a capture between the machines during twenty fetches holds the node link's TLS and the path's UDP port and nothing else; the page's marker is in none of it
PASS N.3 each node's device lists one peer, with the allowed addresses C.2 names and no other
PASS N.4 a call declared inside a tenant, from an instance on node-2 to one on node-1, reaches it by name
PASS N.5 an instance on node-2 in the same tenant with no call, and another tenant's, do not reach it on the same port, by IPv6 or IPv4 address
PASS N.6 with both agents stopped, so neither loads its rules again, each check holds alone: with node-2's rule opened, node-1's drop_in drops N.5's packet; with node-1's opened and node-2's back, node-2's drop_out drops it; with both opened and the source outside node-1's allowed addresses, node-1's WireGuard drops it and nothing reaches the instance's interface
PASS N.6a a source WireGuard accepts, because it holds a declared call, sends to an instance and port that no call names: with node-2's rule opened, node-1's own rule drops it, and its counter shows the drop
PASS N.7 from node-2 itself, outside any instance, a connection to an instance on node-1 is dropped (drop_node_out)
PASS N.8 a 1 MiB body crosses whole in both directions
PASS N.9 the agent stopped on either node: the page still answers, and the device, its peers and the rules stay; started again, its apply changes nothing
PASS N.10 node-2 rebooted: the page answers again with no command once its agent is back

second-path: N.0 to N.10 passed
```

The first run, on the tree as C and N left it, passed every step in 258 s, with the old wording.

What the machines showed, from the notes of the last run and from the first run's machines:

- **The hello.** With no `wg`, node-1's agent logged "path: the hello publishes no key, so this node has no path to another node: wg is not on the agent's PATH: …", and node-1's `mesh_key` read empty. Once `install node` had installed `wireguard-tools`, node-1 published its key with endpoint `A-ADDRESS:51820`, which the control plane took from the connection's source. node-2 published its own on its first session. Each was recorded in the decision that opened the session.
- **The devices.** node-1 allowed N2, the page and cli from node-2. node-2 allowed N1 and srv from node-1. The agents' logs held no note of anything left out and no failed apply. `nextgen debug path show` read `as applied: yes`. `nextgen node node-2` read `path ready` and `peers node-1`. `status` read `undeclared_reads 0`.
- **N.1.** The page answered through the gateway at the first fetch after both devices listed their peer.
- **N.2.** Twenty fetches, 235 packets between the machines: 6 TCP on 7643 and 229 UDP between the two 51820s, nothing else. The marker was in none of them.
- **N.5 and N.6.** node-2's `drop_out` counted 7 packets for the three instances with no call. With both agents stopped and each check opened by hand: node-1's `drop_in` dropped page to srv (+3); node-2's `drop_out` dropped it (+2); with both rules opened, node-1's WireGuard dropped other's packets (`rx_frame_errors` +3), and none reached srv's interface.
- **N.10.** node-2 answered ssh 11 s after the reboot command, and the page answered through node-1's gateway 14 s after it.
- **After the steps,** `install remove` on node-2 and `install remove --purge` on node-1 each left no device, no `nextgen-path` table, no `path.key` and no socket on 51820.

**The break,** as the plan gives it: every peer allowed the whole prefix. `allowedArg` in `internal/agent/nodepath/desc.go` was made to return the cluster's /48, the bundle was built from that tree, and the steps ran on two fresh machines (254 s). Two steps failed, as the plan says:

```text
FAIL N.3 A allows <prefix>::/48 where C.2 and C.3 name N2/128 PAGE6/128 CLI6/128  B allows <prefix>::/48 where C.2 and C.3 name N1/128 SRV6/128
  1. node-2's drop_out deleted by hand: page -> srv:8080 dropped at node-1's drop_in (+3)
  2. node-1's drop_in deleted, node-2's back: page -> srv:8080 dropped at node-2's drop_out (+3)
  3. both deleted, other (not in node-1's allowed addresses) -> srv:8080: NOT dropped by WireGuard alone (rx_frame_errors 0 -> 0, 3 packets at srv's interface)
FAIL N.6 each check alone (above)
```

N.6's first two parts still passed, and every other step passed: N.10 too, with the device "as before" at the /48. The file was put back from its copy, and the last run above was built from the tree as handed back.

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/precheck.sh scripts/second-path.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `second-path` passed; `PRECHECK PASS (logs removed)`.
- `scripts/second-peers.sh`: `second-peers.sh: 8 of 8 passed`.
- `go test -count=1 ./internal/agent/agent/`: `ok`.
- `GOOS=linux go vet ./...`: clean. `gofmt -l cmd internal` printed nothing. `bash -n` and `shellcheck` on `scripts/second-path.sh`: clean.

### Limits

- **One run of each,** on one machine size, on one network where the two machines reach each other directly.
- **One peer on each node.** Three nodes, and a node with two peers, were not run on real nodes.
- **A change of endpoint or key while running** was not run.
- **R0118 on a real node** was not run: both nodes always had a path. C.6 shows it on fake nodes only.
- **A closed UDP port** (Not settled, 1) was not run.
- **Both instances in N.4 and N.8 run in runsc,** so a gVisor sandbox was the caller and the callee across the path, and 1 MiB crossed whole each way. Whether the device's clamp of the segment size or the sandbox's own handling did the work was not looked at. This touches Not settled, 5, and does not settle it.
- **`scripts/second-join.sh`'s J.3** was not run. As "Build log: N" says, it wants the second machine without WireGuard, and `install --join` now installs it.

### Assumptions, each new: for the owner to overturn

1. **N.10 checks that node-2's device after the reboot is as before, not as C.2 names** (code). N.3 checks the addresses.
2. **A step's `PASS` line carries the plan's words alone. Its figures and names go in a note above it** (code).

### Sentences for the ADRs and CONTEXT.md

The sentences of "Build log: C" and "Build log: N" stand as written, and N.0 to N.10 now show them on two real nodes. Nothing to add.

### Invariants

What "Build log: N" listed as proved of the description, now shown on a kernel by N.0 to N.10:

- A peer is allowed only its node's address and the instances there that the set names, never the whole prefix (N.3; the break).
- Each of the three checks holds alone: the caller's node, WireGuard at the callee's node, and the callee's node's rules (N.6, N.6a).
- The node itself opens nothing across but its node calls (N.7).
- A node alone at 16 makes nothing of the path (N.0).
- Between the machines there is the node link's TLS and the path's UDP and nothing else, and no workload's bytes in the clear (N.2).
- A stopped agent leaves the path, and a restarted one changes nothing (N.9). A rebooted node's path comes back with no command (N.10).

### The feature-table sentence

Release 12's path between two nodes runs on two real nodes: a page on one answers through the other's gateway, a declared call crosses by name, nothing else crosses, and each of the three checks holds alone (N.0 to N.10).

## Build log: tidy

Five small points left by S0, C, N and the check of S0, built on the ahead branch at `6bb21a6` and held unmerged with it. One change to the seed, so release 12's seed pin moves once. No agent code and no node protocol changed, no diagnosis code was allocated, and `release.Version` is unchanged. No machine was used.

### What was built

1. **R0118's help names the node its reason names** (`internal/kinds/seed.go`, `internal/session/path.go`, R0118's line in `internal/controllers/diagnoses.go`). R0118 gains a fifth fact, `lacking`, a required string: the node its `why` names, which is the node to install. `pathFor` already took `why` from the other node's reason first and the instance's own node's second. It now records which node that was, in `Pathless.Lacking`, and `controller:diagnoses` passes it with the other facts. The help says "install this release on node {lacking}, … nextgen node {lacking} shows what it published", where it said `{other}`. The message is unchanged. `scripts/second-peers.sh`, C.6: after R0118's lines, `view workload` for `nokey` (its instance on node-6, at 16 with no key) and for `old` (its instance on node-5, held to 15), and each help must name that node in both places.
2. **Step 5 of `scripts/release-12-shapes.sh` holds release 12 against the check's control.** In step 3, once release 11 has stopped, the script copies the stopped store, its secret key and the fake node's directory. Step 5 starts release 11 on the copy, at an address of its own, and a fake node at 15 on the copied directory. It takes that node's frames until a set and a keepalive, stops both, and holds release 12's first session after the raise against that session, byte for byte, with the same masks as before. Release 11's last set before its stop is printed for the record only. A restart alone can change a set, since a grant enrolled at the next start adds a member to a route, so release 11 before its stop is not what release 12 must match. The check of S0 ran its control this way.
3. **J.3 of `scripts/second-join.sh` expects `wireguard-tools`.** Since slice N, `install --join` installs it on purpose: the agent publishes its key only once it finds `wg`. J.3 failed if B had `wg`. It now fails unless `wg` is on the path and the package reads `install ok installed`, and its summary and PASS line say so.
4. **Usage.** `agent`'s usage lists `[--path-port PORT]` (`cmd/nextgen/agent_usage.go`), and `fake run`'s lists `[--endpoint ADDR:PORT|:PORT] [--no-path]` (`cmd/nextgen/fake.go`).
5. **The plan, and a store of release 10.** A paragraph under "Found wrong, in second-node.md and the code" corrects "The rule for field identities" and names the release 10 path. `scripts/carry-forward.sh --also-from COMMIT` adds F.8. Once every check of the run holds, the script runs again in a folder of its own, with COMMIT's binary as the old one and this run's new binary, and F.8 passes when that run is CARRIED with every check holding. It was cheap because the script already takes prebuilt binaries: F.8 builds one more binary and runs the same checks once more. COMMIT must be of a release below the old one. Without the flag a run is unchanged.

### Differences from the plan, and why

- **"The shapes, exactly" still gives R0118 four facts and `{other}` in its help.** The seed has five facts and `{lacking}`. This log is the record, as S0's differences are.
- **Step 5's "the frames a release 11 control plane sends it"** now means release 11 reopened on a copy of its stopped store, not release 11 before its stop.

### Shortcuts

- **F.8 runs only with `--also-from`.** The pre-check's `scripts/carry-forward.sh --expect carried` does not run it.
- **Step 5's control is one session,** held for a set and one keepalive, as release 12's session is.

### Pins

Release 12's seed pin moved once, by this change, to `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. S0's first pin was `sha256:132f59ca6a6e5cfa5d85b70ef372c02d04ba4affde3619caebe99aef6c985546`, and no install took it. `nextgen debug seed --check` prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`, and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`, unmoved. Release 11's seed pin and protocols 10 to 15 did not move: step 1 of `release-12-shapes.sh` passed, and `internal/nodeproto` is unchanged.

### Results

On a laptop, with fake nodes and `NEXTGEN` unset, so each script vets and builds the binary. `scripts/second-peers.sh`: `second-peers.sh: 8 of 8 passed`. C.6 printed:

```text
    error[R0118] old's instance on node node-5 has no path to node node-1: node node-5's agent speaks node protocol 15, below 16
    error[R0118] nokey's instance on node node-6 has no path to node node-1: node node-6 published no key: its agent found no WireGuard (the wireguard-tools package or the kernel's module)
    old's help: both nodes need an agent that speaks node protocol 16 and has published a WireGuard key and an endpoint: install this release on node node-5, with its wireguard-tools package (install --join and install node install it), and let each machine reach the other on the path's UDP port, 51820 by default; nextgen node node-5 shows what it published
PASS C.6 a node held to 15, and one at 16 with no key: neither is anyone's peer; a backend there is sent without ready; R0118 names both nodes and why, and ends once the node speaks 16 with a key
```

`scripts/release-12-shapes.sh`: `PASS all steps`, release 11 built from commit `6638be9`. Step 5 printed:

```text
  release 11 reopened on a copy: 8 frames (3 ack, 1 assign, 2 file_content, 1 ping, 1 welcome); release 12 after the raise: 11 frames (5 ack, 1 assign, 4 ping, 1 welcome); the last set 3029 bytes; 0 frames before the first welcome; release 11's last set before its stop is the same bytes
```

The fake node started on the copy asked for its two files' contents again. The one that stayed up through the raise did not. Each frame release 12 sent is one release 11 sent, so the two `file_content` frames change nothing.

`scripts/carry-forward.sh --expect carried --also-from ba6b56f`, release 11 from commit `703a68f`: every check of F.0 to F.7 passed, then F.8 ran the same 30 checks on a store of release 10, all passing, and printed (the run's time cut):

```text
PASS F.8 a store of release 10 is carried straight to release 12, in one finalize entry, every check of its run holding (30 passed: PASS carry-forward: CARRIED, release 12 on a store of release 10, …)
PASS carry-forward: CARRIED, release 12 on a store of release 11, …
```

Release 10's raise printed a plan of 30 lines where release 11's printed 14, and F.2 compared 226 objects, none differing but for added fields.

`scripts/precheck.sh scripts/release-12-shapes.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `release-12-shapes` passed; `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean.

**The break.** R0118's help was put back to `{other}`, with the fact `lacking` kept, and built into a binary of its own; the tree was not changed. With `NEXTGEN` set to that binary, `scripts/second-peers.sh` passed C.1 to C.5 and failed C.6:

```text
FAIL in step "C.6 node-5 held to 15, and node-6 at 16 with no key": nokey's R0118 help does not name node node-6, the node its reason names: both nodes need an agent that speaks node protocol 16 and has published a WireGuard key and an endpoint: install this release on node node-1, with its wireguard-tools package (install --join and install node install it), and let each machine reach the other on the path's UDP port, 51820 by default; nextgen node node-1 shows what it published
```

**Not run here:** J.3 and every other real step of `second-join.sh`, which need two machines; a store made by a build at S0's seed opened by this build, which P0522 should refuse; `second-place.sh`, `files.sh`, `two-tenants.sh`, `raise-rehearsal.sh`, and any script not named above.

### Limits

- **No script makes R0118 with `lacking` the other node.** In C.6 each R0118 is on a route's backend whose own node lacks the path. A caller on a node with a path, calling an instance on a node without one, would show it.
- **An open R0118 whose `why` moves to the other node** while it stays open was not read: whether its facts and help follow.
- **J.3 is written, not run.** J.7 compares the packages before J.6 and after `install remove`. `scripts/first/install` records `wireguard-tools` among the packages `--join` added, and `remove` on a joined machine purges what it recorded, so J.7 should hold unchanged. Not run.

### Assumptions, each new: for the owner to overturn

1. R0118 gains a fact, `lacking`, rather than a help that names both nodes (design: a seed shape).
2. `lacking` follows the order `why` already had: the other node first, then the instance's own (code; C's assumption 10).
3. Step 5's control is a new fake node at 15 on a copy of the node's directory, against release 11 on a copy of its stopped store at an address of its own (code).
4. F.8 is a flag, `--also-from`, that runs the whole script again on the older binary, not a step of every run (code).
5. J.3 asks for `wg` on the path and the package's status `install ok installed` (code).
6. "The shapes, exactly" is left as written, and this log records the fifth fact (plan).

### Sentences for the ADRs and CONTEXT.md

- ADR 0017: "R0118's help names the node that lacks the path, which may be the instance's own node or the other."
- None for CONTEXT.md.

### Invariants

- R0118's help names the node its reason names.
- A store of release 10 is carried straight to release 12 in one finalize entry, and no instance is started again.

### The feature-table sentence

Unchanged. R0118 now names which of the two nodes to install.

## Build log: X

Slice X on two real nodes: second-node's X.1, X.2, X.3 and X.5, and this plan's X.4, as one new script, `scripts/second-disagree.sh`, on the tree as "Build log: tidy" and the documents' commit left it. No code of the build changed. It ran four times, each on two fresh machines made for that run (Ubuntu 24.04, amd64, 2 GiB, 2 CPUs, one network, nothing of nextgen on them): a first run that found three faults in the script's own checks, a second that passed every step, the break, and the last run on the tree as handed back. Nothing failed for a reason in the agent or the control plane. Two things the steps print are gaps, not failures of a step: nothing says the tunnel is cut (X.2), and a route's backend on a silent node stops answering through the gateway while it runs and its path is up (X.1).

### What was built

- **No code.** `internal/session`, `internal/agent` and `internal/view` are as the base commit left them.
- **`scripts/second-disagree.sh`**, new. Its set-up is `second-path.sh wired`'s, cut to what the steps need: the bundle built once and copied to both machines, a cluster on the first (`install`), `install node node-2`, `install --join` on the second, both mesh keys waited for. Three busybox workloads, placed by declared memory: srv (1 GiB, serving 8080, with a CGI stream of timestamps every 0.1 s) on node-1; page (256 MiB, a route on node-1's gateway) and cli (256 MiB, a declared call to srv) on node-2. Then one comparison of the two machines' clocks through the laptop, best of three; every figure across the machines is corrected by it, and the offset is printed.
  - **A cut** is a table of the script's own, `inet ngx-cut`, on the second machine, at priority -50, dropping the one port to and from the first machine's address in both directions. The script adds it and removes it. No service a step is about is stopped.
  - **X.1** cuts TCP 7643. While it lasts, cli calls srv and the page is fetched through node-1's gateway, each every two seconds or so. The step reads node-2's session until it has expired, then waits for R0117 on page and cli. It passes when every call answered, R0117 names node-2 and its `then` reads "it stays on node node-2", and neither instance moved or changed its generation. It then removes the cut and reads the seconds to the "welcomed" line in node-2's agent log. The page's answers through the gateway are printed, not judged.
  - **X.2** cuts UDP 51820 for 60 s, twice the session's expiry. It passes when node-2 stays in the same session with time left at every read, page reads ready at every read, and every call from cli to srv fails. What said so is printed: R0118 on cli or srv, a line in either agent's log, `nextgen node node-2`'s path, and each device's last handshake. Then the seconds from the cut's end until a call answers.
  - **X.3** starts a stream from srv inside cli, then applies cli with no calls. A watcher on each machine reads every 0.1 s until the caller's node has neither the call in its `calls` set nor srv's address in its peer, and the callee's node has neither cli in its `callers` set nor cli's address in its peer. Then a new connection must fail, and the stream's last line, stamped by srv, is set against the apply. Then the call is put back, so that X.4 moves a caller as well as a route's backend.
  - **X.4 and X.5** share one removal of node-2: `token remove`, then `node remove`. Before it, the script saves node-2's WireGuard key, starts a capture on page's interface on node-2 of what node-1 sends it, a sampler on each machine every 0.1 s (node-2's peer present; for page's and cli's addresses, in a peer's allowed addresses, on a local route), and a loop of page fetches through the gateway. X.4 passes when page and cli are on node-1 with their addresses, no sample on either machine has an address on a local interface and in a peer at once, node-2's peer never allowed its own instances, no packet reached node-2's copy after `node remove` returned, the page answers from node-1's copy, and node-1's peer stopped allowing each address within the bound. X.5 passes when node-2's peer left node-1's device within the bound and is not there now, and a WireGuard device on the second machine, in a namespace of its own, with node-2's old key, claiming node-2's address, its peer node-1, gets no handshake and no connection to srv.
  - The work folder on each machine, `/var/tmp/nextgen-disagree`, and what the steps made (the cut table, captures, samplers, the stream, the namespace) are removed at the end. The cluster on the first machine is left, and the last line says how to remove it.

### Differences from the plan, and why

- **X.4 moves the instances by removing their node.** Release 12 has no replacement (`cut_off: replace-now` is refused), and the plan let the slice choose among what the build offers. The move must keep the address, or there is no "wrong copy" to reach and no address in a peer and on an interface at once. A revision, a lost execution and a lifted hold place on the same node; a new workload has a new identity and so a new address; a drain is the agent's own at machine shutdown, and the node it leaves is silent, so its workloads stay (decision 4). Removing the node places page and cli on node-1 with the same addresses, so it is the one move that tests the claim. X.4 and X.5 therefore measure one removal.
- **X.4's "wrong copy" is node-2's copy.** Node-2's agent stops its instances and removes its device as soon as it is told it was removed (S0110), within about a second, so the two copies overlap only that long. The capture shows nothing from node-1 reached node-2's copy after `node remove` returned. The overlap the plan describes, a cut-off node that keeps its copy running, needs replace-now and is not reached.
- **X.2's "what says so" is printed, and passes when nothing says so.** The plan's line asks for it to be printed. Nothing does: see "Found".
- **X.3's "refuse" is read on the machines,** as the call and the address gone from each node's set and peer, then shown by one new connection that fails. The drop counters are printed and not judged. A new connection was refused with `drop_out` and `drop_leak` both +0, since once srv's address leaves node-2's peer, WireGuard has nowhere to send it.
- **The bounds the plan left to the first run** (Not settled 4) are in "Results".

### Shortcuts

- The page fetched through the gateway in X.1 is printed, not judged.
- X.1's reads of the session are about every two seconds, so the expiry is known to about that.
- The stream in X.3 is one wget inside cli's sandbox, run through `runsc exec`.
- One break, the plan's, as AGENTS.md asks of a builder. The builder's checklist also asks for a break of each new sub-step. X.1 to X.4 were not broken.

### Pins

Unmoved. No pin was read on these machines, since no code changed. The seed is `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and node protocol 16 `sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`, as "Build log: tidy" gives them.

### Results

From `experiments/first-build`, with `NEXTGEN` unset:

```sh
NODEPATH_A_SSH=<first machine> NODEPATH_B_SSH=<second machine> NODEPATH_SSH_CONFIG=<file> bash scripts/second-disagree.sh
```

The last run, on two fresh machines with the tree as handed back, in 315 s from the bundle's build to the last line:

```text
PASS X.1 the node's connection to the control plane cut with the tunnel up: calls across the path go on; the node's session expires and the control plane decides what decision 4 says; the seconds from the cut's end to the node's next session are printed
PASS X.2 the tunnel cut with the control connection up: the node stays in session and reports; calls across fail; what says so, and after how long, is printed
PASS X.3 a declared call removed: the seconds until the caller's node and the callee's node each refuse a new connection, and whether a connection open before stays open and for how long, are printed
PASS X.4 an instance placed again on the other node: the seconds during which each node's peer accepts its address are printed; on neither node is the address on a local interface and in a peer at once; no packet reaches the wrong copy
PASS X.5 a node removed: the seconds until its peer leaves the other node's device and its addresses are refused are printed

second-disagree: X.1 to X.5 passed
```

What the last run's notes printed, with the second run's figure and the break run's where they differ:

- **X.1.** Every call from cli to srv answered while the node link was cut (23 of 23). Node-2's session expired 25.9 s after the cut began (30.9 s in the second run, read every two seconds or so). R0117 opened on page and cli 42.8 s after the cut began, naming node-2, with its `then` "it stays on node node-2". Nothing moved and no generation changed. The page through node-1's gateway first failed 13.1 s after the cut began and answered 6 of 21 fetches: see "Found" 2. From the cut's end to node-2's next session: 5.2 s (5.6 s; 9.6 s in the break run), read from the "welcomed" line in node-2's agent log. R0117 ended with that session.
- **X.2.** UDP 51820 was cut for 66.1 s. Node-2 stayed in the same session with time left at every read, page read ready at every read, every call from cli to srv failed, and the page through the gateway never answered. Nothing said so: see "Found" 1. Each device's last handshake was 160 s old when the cut ended. From the cut's end to a call answering again: 0.8 s (0.9 s).
- **X.3.** The caller's node held neither the call nor srv's address 0.1 s after the apply. The callee's node held neither cli as a caller nor cli's address 0.1 s after it (0.2 s each in the second run). A new connection then failed. The stream opened before the apply stopped: its last line, stamped by srv, was 0.9 s before the apply's start (0.3 s in the second run), and nothing came after it. The rules check each packet's conntrack direction, so an open connection does not outlive its call.
- **X.4.** `token remove` and `node remove` took 0.7 s together. page and cli went to node-1 as generation 2 with their addresses. On node-1, its peer last allowed page's and cli's addresses 0.4 s after the first command. page's address was on a local interface from 0.9 s and cli's from 1.4 s. None of 78 samples had an address in both. On node-2, its peer never allowed its own instances. Their addresses left its interfaces at 0.8 to 0.9 s, and its device was gone at 1.1 s. No sample had both. The capture on page's interface on node-2 held 50 packets from node-1 in the 2 s before the first command and none after `node remove` returned. The page through the gateway failed from 0.7 s and answered again from node-1's copy at 2.0 s.
- **X.5.** Node-2's peer left node-1's device 0.5 s after the first command (0.6 s in the second run). A WireGuard device with node-2's old key, claiming its address, got no handshake from node-1 and no connection to srv.
- **The clocks** differed by 1 ms (2 ms and -5 ms in the other runs), measured over round trips of about 0.2 s each.

**The bounds** the plan left to the first run (Not settled 4), with what the second run, the break run and the last run measured:

| Bound | Value | Measured |
|---|---|---|
| X.1, the cut's end to the next session | 45 s, the 5.5 figure of "When the cut-off node returns" | 5.6 s, 9.6 s, 5.2 s |
| X.2, how long the tunnel is cut | 60 s, twice the session's expiry | held 62.3 s, 67.4 s, 66.1 s |
| X.3, the apply to both nodes holding neither the call nor its address | 5 s | 0.2 s, 0.2 s, 0.1 s |
| X.4 and X.5, the first command to node-1's peer no longer allowing each address, and to node-2's peer leaving | 5 s | 0.5 to 0.6 s, kept (the break), 0.4 to 0.5 s |

**The first run** failed three steps, each for a fault in the script's own check. Its figures matched the later runs'. X.1 looked for "stays" in R0117's line, but the word is in the `then` that `view workload` prints. X.2 compared page's `ready` field with `true`, but the field reads `ready`. X.3 required node-2's `drop_out` to count the refused connection, and it did not. Each was fixed in the script, and X.3 now puts the call back before X.4. The bounds of X.3 and X.4 were narrowed from 15 s to 5 s after the second run.

**The break,** as the plan gives it: keep a removed node's peer in the set. `pathFor` in `internal/session/path.go` was wrapped so that it remembered each node's last peers. It put a peer back, with no instances, in every later set once that peer's node was removed or its actor was no longer live. The bundle was built from that tree and the steps ran on two fresh machines. X.5 alone failed:

```text
  node-2's peer left node-1's device never after the first command (in it last at 93.5 s); node-1 now lists 1 peers
  a WireGuard device on B with node-2's old key, claiming N2, its peer node-1: to srv:8080 closed; its latest handshake 1797137188 (0 is never)
FAIL X.5 (above; the bound is 5 s)
```

The old key made a handshake with node-1. srv's port stayed closed, because once the instances left node-2, node-1's own rule allows no caller at node-2's address. X.1 to X.4 passed. X.4 passed because the kept peer carries no instances, so once page and cli moved, no peer on node-1 held their addresses. The file was put back from its copy, and `git status` no longer lists it. After the break run, before the last run, X.5's two notes were reworded to cover a kept peer and a handshake's age.

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/precheck.sh scripts/second-disagree.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `second-disagree` passed (the last a SKIP, with no machines named); `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal` printed nothing. `bash -n` and `shellcheck -S warning` on `scripts/second-disagree.sh`: clean.

### Limits

- **One run of each** that counts, on one machine size and one network where the two machines reach each other directly. The second run and the last agree to within a few seconds on every figure; that is two runs, not a spread.
- **One peer a node, no third node.**
- **No replace-now, so no two copies on two live, cut-off machines.** X.4's copies overlap for about a second, and only because node-2 was removed.
- **X.2 cut both directions of one UDP port.** A path that loses packets, or one direction only, was not run.
- **X.1 cut the node link in both directions.** A half-open connection, where the agent keeps writing into a dead socket, was not run; nor was a cut shorter than the session's expiry.
- **A connection open across an apply was one stream,** from a gVisor sandbox, of small lines every 0.1 s.
- **X.1 to X.4 were not broken,** only X.5, by the plan's break.
- **The clock offset** is one measure through the laptop, with round trips of about 0.2 s each, so a figure across the machines is good to about a tenth of a second.

### Assumptions, each new: for the owner to overturn

1. **X.4 moves the instances by removing their node,** the one move that keeps an address in release 12, and X.4 and X.5 share that removal (code).
2. **A cut is a table of the script's own on the second machine,** both directions of one port with the first machine's address, at priority -50 (code).
3. **X.2 holds the cut for 60 s,** twice the session's expiry, and passes when what says so is printed, even when it is nothing (code).
4. **X.3's refusal is read in each node's sets and peer** and then shown by one new connection; drop counters are not required (code).
5. **X.3 puts the call back before X.4,** so that the removal moves a caller as well as a route's backend (code).
6. **X.5's "its addresses are refused" is shown by a WireGuard device with the removed node's old key** that claims its address and gets no handshake (code).
7. **X.1 asks R0117's `then` to read "it stays on node node-2"** as what decision 4 says, with no instance moved or started again (code).
8. **The bounds,** in "Results", each set from the first runs with a margin (plan: Not settled 4).

### Found

1. **Nothing says the tunnel is cut** (the agent; the design's assumption 1 under "Build log: S0"). With UDP 51820 cut in both directions for 60 s and the node link up, every call across failed, and nothing said so: no diagnosis on cli or srv, no line in either agent's log but "no change", `nextgen node node-2` read path `ready`, and each device's last handshake was about 160 s old when the cut ended (`nextgen debug path show` prints it). S0's first assumption took Not settled 1 as (a), "the agent logs a peer with no handshake"; that log line was never built. Smallest reproduction: two nodes with a path and a declared call across; on the second, drop UDP 51820 to and from the first in a table of its own; call across for a minute; read `journalctl -u nextgen-agent` on both and `nextgen node node-2`. Not fixed here.
2. **A route's backend on a silent node stops answering through the gateway while it runs and its path is up** (the control plane: a backend's ready comes from `evidence.Health`, which reads unknown once the last report is older than `Fresh`, 15 s). In X.1 the page through node-1's gateway first failed 13.1 s after the cut began, while page ran on node-2 and the tunnel was up, and answered 6 of 21 of the fetches. Declared calls are not gated by ready and answered every time. Decision 4 says the workload stays; nothing in the plan says whether its route should go on. Smallest reproduction: a route on node-1's gateway to a backend on node-2; cut TCP 7643 on node-2; fetch through the gateway every two seconds. For the owner: whether a route to a silent node's backend should go on while the path is up.

### Sentences for the ADRs and CONTEXT.md

- ADR 0023 or the path's ADR: "A node cut from the control plane keeps its path: declared calls across go on, and its session expires as for any silent node. A path cut while the node link is up is not seen: the node stays in session and nothing says the calls fail." (The second sentence is true of the prototype and is a gap; see "Found" 1.)
- ADR 0023: "A removed node's peer leaves every other node's device within a second, and its key gets no handshake."
- None for CONTEXT.md.

### Invariants

- A removed node's peer leaves the other node's device, and its old key gets no handshake (X.5; the break).
- An address is never on a local interface and in a peer of the same node at once while an instance moves with its address (X.4).
- A removed call leaves both nodes' sets and peers within a second, and an open connection across stops with it (X.3).
- A node cut from the control plane keeps its path and its workloads, and nothing is placed again (X.1).

### The feature-table sentence

Release 12's path between two nodes holds when the machines disagree: a node cut from the control plane keeps its calls across, a removed call or node is refused within a second, and an instance moved with its address is never in a peer and on an interface at once (X.1 to X.5). A cut path is not yet seen by anything.

## Build log: R

Replace now when declared, on fake nodes, on release 12's branch after the tidy. Built ahead of slice X and held as a patch: by the owner's decision 3 it lands after X.

### What was built

- **`internal/controllers/instances.go`.** `replaceNow(k, w)` is the one test of the declaration, asked by both controllers: `cut_off` reads `replace-now` and the workload mounts no volume. In `reconcileInstance`, after the waiting case and before the revision check, an instance placed or in backoff whose workload replaces now reads its node's silence (`in.silent`, the `node.session` observation the controller already declares):
  - while the node is silent and its session has not expired, it waits, and explain names the expiry;
  - once the session has expired, with another node placeable for its isolation class, it is placed again there as its next generation (`placeOn`, under the placement lock), with reason `lost`, its failures in a row unchanged and no backoff. The decision's reason reads `W/0: placed again as generation G on N: node M has not been heard since T and its session has expired; W declares cut_off: replace-now and mounts no volume, so it is not left there, and no failure is counted`, then the placement rule's words when more than one node is placeable. T is the time R0117 gives as `since`. A node not heard since the start reads `has not been heard since this control plane started at T`;
  - with no other node placeable, it waits for a node's session, and R0117 says so.
  A held workload goes to `holdInstance` before this, and a done job is neither placed nor in backoff, so both are left as they are. Nothing else moves an instance off a silent node.
- **`internal/controllers/diagnoses.go`.** R0118's lines are unchanged.
  - `candidate`: once the session has expired, a workload that replaces now gets no R0117 while another node is placeable (the candidate is unknown, and explain says controller:instances places it). R0117's `then` takes the plan's words: `it declares cut_off: replace-now, and no other node can take it: no other node has a connection open that offers isolation class C`; for a mount `it mounts volume V, which is on node N, so it stays there`; the "nothing has been heard since this control plane started" form, kept, for a workload with no volume on a node not heard since the start; otherwise `it stays on node N: nothing is placed again while a node is only silent, unless the workload says it may be, with the line cut_off: replace-now`. The wait before the expiry says what follows it for a workload that replaces now.
  - `reconcileDiagnosis`: an open R0117 whose instance is on another node than when it opened ends `lifted`, whatever the reports say, drawing on the bucket. Its reason: `W: W/0 is placed again on node N, as generation G; R0117 ends`. The node it was on is read from the instance as of the diagnosis's index (`AsOf`), a read of the instance's `node`, which the controller declares. The end P built, `node N has a connection open again`, is kept for a workload whose node came back.
- **`internal/controllers/whatif.go`.** No new logic: the what-if evaluates the same functions under its hypothesis, so a replace-now workload on the silent node reads `restarts` on the other node with reason `lost`. Its limits line for `silent` now says that a replace-now workload with no volume is placed again on another placeable node, R0117 opens on it only when no other node can take it, and every other workload stays; the line of forms not asked says that every move to another node but a replace-now workload's under silent is not built.
- **`internal/admission/shapes12.go`.** The P0525 refusal of `replace-now` on a workload with no mount is removed. P0108 on a workload with a mount stays.
- **`internal/controllers/silence.go`.** Unchanged.
- **`scripts/second-place.sh`.** R.1 to R.8 and the status line, word for word, after P.7, on the same cluster, which holds by then w1, pg, h (held), j (done), nr, x and sq's y on a and w2 on b. `fakenode` takes further fake run arguments, and every fake node runs with `NEXTGEN_TEST_HOOKS=1` so that R.4 can pass `--test-frames`. P.3 checks R0117's new words: the stay form with the line for w1 and nr, the mount form for pg. It was the first half of the stay form for all three. It prints `16 of 16 passed`.

### Differences from the plan, and why

- **P.3's words.** P.3 checked `it stays on node a: nothing is placed again while a node is only silent` for pg too. With the plan's mount form pg reads `it mounts volume db, which is on node a, so it stays there`, so P.3 now checks each in full. Its `PASS` line is unchanged.
- **R.1 names "when it was last heard" as the time the controllers saw the node's connection close,** the time R0117 gives as `since`. silence.go says that is later than the last hearing by up to the silence time when the connection was closed for silence. The words say "has not been heard since T", which is true either way.
- **R.3 runs after R.2,** while a is away, behind a wait for the index to stand still for three seconds, as the tidy of release 11 does. It also checks that neither the volume nor the workload of the refused change exists.
- **R.5 is asked before R.1 and checked after R.4,** as P.5 is. **R.7 is checked after R.6,** so h and j are seen across a's silence and a restart.
- **R.2 reads where each workload is before it waits for R0117,** so that the break fails on the move it makes, not on a diagnosis that never opens.
- **The brief's general rule asks for a break of each new sub-step; this slice has one break,** the plan's, as the brief says.

### Shortcuts

- The fake node stops a copy missing from its set at once. R.4 shows "within the stop grace" as: the copy reads stopped in the fake node's state file within the workload's stop grace (10 s) of the node's session opening. A real agent's stop with the grace is not run here.
- R.4 reads the fake node's `instances.json` with awk, by the instance's identity before its `stopped_at`.
- The break was shown on a copy of the script with P.3 to P.5 cut out, because P.3 fails first. The copy is not kept.

### Pins

Unchanged. On this tree, from a build of `cmd/nextgen`:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### Results

On a laptop, with fake nodes. Each was run once.

- `scripts/second-place.sh`, with `NEXTGEN` set to a build of this tree, before R.2's order was changed (below): `second-place.sh: 16 of 16 passed`. R.1, R.5 and R.8 printed:

```text
    rn/0: placed again as generation 2 on b: node a has not been heard since 2026-12-13T04:00:51Z and its session has expired; rn declares cut_off: replace-now and mounts no volume, so it is not left there, and no failure is counted [update instance rn/0 placed generation 2 node b, …]
      restarts  rn/0 of root/sp/rn: generation 1 to 2 on node b, reason lost, failures 0 (unchanged), last end none
    error[R0117] rn's node b has been silent since 2026-12-13T04:01:12Z
    rn: rn/0 is placed again on node a, as generation 3; R0117 ends [update diagnosis rn/0 R0117 ended lifted]
```

  R.4 printed: `a's 1 assignment sets name no rn; its copy stopped within 0 s of its session (stop grace 10 s); 2 of its reports refused E0102 for rn`.
- `scripts/precheck.sh scripts/second-place.sh`, with `NEXTGEN` unset, after R.2's order was changed: build, vet, imports, `stage1`, `stage1-symlink` and `second-place` passed; `PRECHECK PASS (logs removed)`.
- With `NEXTGEN` unset: `scripts/what-if.sh`: `what-if.sh: 23 of 23 passed`. `scripts/second-peers.sh`: `second-peers.sh: 8 of 8 passed`. `scripts/stage2.sh`: `PASS`, exit 0. `scripts/controllers.sh`: `PASS`, exit 0.
- `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean.

**The break,** as the plan gives it. `replaceNow` was made to read `true && len(view.FMounts(k.Workload, w)) == 0`, built into a binary of its own. With `NEXTGEN` set to it, `scripts/second-place.sh` passed P.1 and P.2 and failed P.3, which runs first and holds the same claim for release 11's workloads:

```text
FAIL in step "P.3 Node a stops answering: nothing on it is placed anywhere; R0117 opens on each, and closes when a returns": w1: diagnosis.code is "" after 30 s, want "R0117"
```

A copy of the script with P.3 to P.5 cut out passed P.1, P.2, P.6, P.7 and R.1, and failed R.2. In its first run R.2 waited for R0117 before it read where w1 was, and failed on the wait. R.2 now reads each workload's node and generation first, and the copy failed as the plan says:

```text
FAIL in step "R.2 A workload with no volume that says nothing stays, and R0117 names the line that would move it": w1 is on node b, want a: it was placed again
```

`instances.go` was restored and compared byte for byte with its copy. The pre-check above ran on the restored tree.

**Not run here:** `scripts/release-12-shapes.sh` (its step 4 fails on this tree, under Limits), `files.sh`, `two-tenants.sh`, `carry-forward.sh`, `second-node.sh` and every real node; a workload changed to `replace-now` while its node is already silent (decision 16); a replace-now workload in backoff; a revision changed while the node was silent.

### Limits

- **Two copies can run while a cut-off node is away.** The control plane's own decisions never place one instance on two nodes: the instance has one node, and the old node's set no longer holds it. A node that is cut off and still running keeps its copy until it reaches the control plane again and is sent its set. No fence stops it sooner.
- **A workload in backoff on a silent node is placed again at once** on another node, its backoff not waited for, when it replaces now.
- **R0117's `then` for a mount names the instance's node as the volume's.** For a pinned volume that is where it is fixed. A volume that could move is not distinguished (the plan lists its line as not built).
- **The "nothing has been heard since this control plane started" form names no line,** as the plan keeps it. A workload with no volume on a node not heard since the start is not told the line.
- **`scripts/release-12-shapes.sh`, step 4, fails on this tree.** It plans `cut_off: replace-now` on a workload with no mount and requires P0525, which this slice removes. Its check is not this slice's to change. It wants `w1 replace-now none` moved to the accepted list, and its `PASS` line made to say that replace-now is refused only with a mount.
- **No damping of a link that flaps.** A node that comes and goes around its expiry can move a replace-now workload more than once.
- **A replacement that is refused again and again leaves no diagnosis.** While another node is placeable, controller:diagnoses opens nothing for a replace-now workload at the expiry, and leaves the move to controller:instances.
- **`internal/kinds/reads.go`** still describes `workload.cut_off`'s readers as "plan, which refuses replace-now until R (P0525)". It is a description, not this slice's file. It wants "plan, which refuses replace-now on a workload with a mount (P0108)".

### Assumptions, each new: for the owner to overturn

1. **A replace-now workload in backoff on a silent node is placed again at once,** once the session has expired, and its backoff is not waited for. The failures in a row are kept (code).
2. **The replacement is decided before the revision check.** A workload whose revision also changed while its node was silent is placed again once: the new placement copies the revision as it is then, its reason is `lost`, not `revision`, and its failures in a row are kept where a revision's restart resets them. Read in code, not run (code).
3. **"When it was last heard" is the time R0117 gives as `since`:** when the controllers saw the connection close, or the start of the control plane for a node not heard since. The words say "has not been heard since T" (design: the words).
4. **The order of R0117's `then`:** replace-now with no other node, then a mount, then the "nothing has been heard since this control plane started" form, then the stay form with the line. A workload with a mount on a node not heard since the start gets the mount form (code).
5. **The mount form names the first mount's volume and the instance's node** as where that volume is (code).
6. **The "nothing has been heard since this control plane started" form is kept as it was,** with no line, as the plan says to keep it (plan, as read).
7. **An open R0117 ends lifted when the instance's node differs from its node at the diagnosis's index,** read with `AsOf`. The end draws on the damping bucket, as every end but a retirement's and a hold's does (code).
8. **With another node placeable, controller:diagnoses opens nothing at the expiry for a replace-now workload:** its candidate is unknown and its explain names controller:instances. If the replacement were refused, R0117 would not open (code).
9. **R.4's "within the stop grace" is checked on the fake node's state file,** where the fake node stops a copy at once (script).

### Sentences for the ADRs and CONTEXT.md

For the documents pass when release 12 lands:

- ADR on placement and silence: "While a node is only silent, an instance stays where it is. A workload that declares `cut_off: replace-now` and mounts no volume is the exception: once its node's session expires it is placed again on another placeable node, as its next generation with reason lost, and no failure is counted. With no other node placeable it stays, and R0117 says so."
- Same ADR: "The old node's set no longer holds a replaced instance. When that node returns it stops its copy, and its reports about it are refused. Until then two copies may run: no decision places one instance on two nodes, and nothing fences a node that is cut off."
- CONTEXT.md, Cut-off: "What a workload says happens while its node is only silent: `stay`, the default, or `replace-now`, for a workload with no volume."

### Invariants

`scripts/second-place.sh` shows these on fake nodes:

- A workload that does not declare `replace-now`, or mounts a volume, is never placed on another node while its node is only silent.
- A replace-now workload is placed again only once its node's session has expired, never within the grace of a start, and only on a node with a connection open.
- One instance has one node: the replacement moves the instance, and the old node is not sent it.
- A held workload and a job that is done are not moved, whatever they declare.
- What-if for a silent node names what is then decided.

### The feature-table sentence

A workload with no volume that declares `cut_off: replace-now` is placed again on another node once its node's session has expired, and stays, with R0117 saying so, when no other node can take it. Any other workload stays on a silent node. Built and run on fake nodes; not yet on two machines (slice X and the demonstration).

### The check, and its fix

The independent check found one defect, in a race, and it is the fix round's only finding (data safety). The replacement was committed on condition that the instance was as read, and nothing about the workload: a changeset that landed between controller:instances' read and its commit was ignored. So a workload set to stay, given a mount of a pinned volume fixed on the silent node, or held in that moment was still placed again on the other node; in the mount form it then read ready there, converged, with no diagnosis, against a volume the store has on the silent node.

**The fix, in `internal/controllers/instances.go`.** The replacement's decision names the workload at the revision read in `Unchanged` (`admission.Unchanged`, as a backup order does since release 11), so admission refuses it as stale (D0101) when the workload has changed since. It also names the chosen node's `node_session` row at the revision read, so a node removed after the read is not given the instance.

**When the decision is refused.** `decide` logs `decision refused, read again later`, and the invocation ends with the refusal. The runtime counts it in `controller_retries`, keeps it as the pair's last failure for explain (`It is tried again by itself, at most 5 s apart`, cleared by the next invocation that ends without one), and invokes the pair again 50 ms later; the delay doubles only while refusals follow one another. The changeset that made the read stale has already queued a change for the pair, so the controller reads again at once from the newer revision. Nothing was committed: the instance's failures in a row and its backoff are as they were. In the runs below a refused workload then stayed on its node with R0117 (stay), was restarted there for its new revision (mount), or was held (hold).

**What else the decision rests on, each read:**

- The hold is the workload's own field, so the workload's revision covers it. A retire writes a revision too.
- The instance's row was already a condition, by its previous revision.
- The silent node's silence is what this control plane observes; nothing is written when a node's connection closes or opens again. Not a condition. A node that returns between the read and the commit loses the instance as if it had returned just after the commit: its next set lacks it, and it stops its copy.
- The chosen node: its connection closing writes nothing either, so a placement onto a node that has just gone silent is not refused. The workload mounts no volume, and it is placed again after that node's own expiry. Its removal writes its record: conditioned, as above.
- The memory placed on each node is read under the placement lock, which already orders the placements this controller makes.

**The three other placements, read, and each given the same line on the workload's revision.** None relied on the race.

- The first placement. Before, a hold set after the read gave a held workload a placement, and a mount set after it gave a workload with a pinned volume a node chosen by memory, since admission copies the workload's facts into the placement at commit. Now either refuses it, and it is decided from the new revision. The decision that fixes a pinned volume before a first placement is left: its target is the volume, and the placement that follows reads the workload again.
- The placement after `node remove`: the same.
- A revision's restart. Before, a restart decided from revision N committed with revision N+1's facts, copied at commit, and its reason named N. Now it is refused and decided from N+1. The result differs only when N+1 holds or retires the workload.

**The reproduction,** the checker's, kept as `verify/attack/rcheck/` with a README: 24 replace-now workloads on node a, a stopped, and eight changesets landing around the expiry that set three workloads each to stay, to stay with a mount of a pinned volume fixed on a, or hold them.

```text
$ NEXTGEN=BINARY WORKDIR=FOLDER bash verify/attack/rcheck/a2-loop.sh MODE TRIES
```

Before the fix, mode stay, on the tree as the slice left it, from the checker's own copy:

```text
try 1: a2 stay base 2.95 step 0.03: 24 workloads, 7 placed again, 17 stayed, 0 placed again after their change
try 2: a2 stay base 2.95 step 0.03: 24 workloads, 6 placed again, 18 stayed, 2 placed again after their change
break shown in try 2
BROKEN: r4 was placed again by the decision at 1.62; one index before, at 1.61, the workload read cut_off="stay" hold="none" mounts=""
    cause: a report of node.session by node a; read at 1.60; declaration revision 1.1
```

After the fix, three tries of each mode: no break, and the race met in six of the nine tries.

```text
stay   0 placed again after their change in each try; decisions refused on the server's log: 0, 2, 2
mount  0 placed again after their change in each try; decisions refused on the server's log: 2, 0, 3
hold   0 placed again after their change in each try; decisions refused on the server's log: 2, 1, 0
controller:instances: decision refused, read again later: error[D0101] r19: stale: the object … is at rev 1.2, decided from 1.1 (r19/0: placed again as generation 2 on b: …)
controller:diagnoses: r19: opens error[R0117] r19's node a has been silent since …
```

**The break.** The replacement's line on the workload removed, in a binary of its own: mode mount broke in its first try. `instances.go` was restored and compared byte for byte with its copy.

```text
BROKEN: r6 was placed again by the decision at 1.190; one index before, at 1.189, the workload read cut_off="stay" hold="none" mounts="[{"path":"/data","volume":"v6"}]"
  r6 now: b/g2/placed diag= cut_off=stay
  volume    v6 at /data, pinned 64 MiB, on node a, made
```

**Results,** each once, with `NEXTGEN` unset: `scripts/second-place.sh`: `16 of 16 passed`. `scripts/what-if.sh`: `23 of 23 passed`. `scripts/release-12-shapes.sh`: `PASS all steps`. `scripts/controllers.sh`: `PASS`. `scripts/stage2.sh`: `PASS`. `scripts/hold.sh`: `hold.sh (fake): 8 of 8 passed`. `scripts/precheck.sh scripts/second-place.sh`: `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean. The pins are unchanged:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

**Left, and not run.** The race against the three other placements was not attacked; their line is shown only by the scripts above passing. A workload already placed on one node that is given a mount of a pinned volume fixed on another node is restarted where it is, with no refusal and no diagnosis; and given a mount of a pinned volume fixed nowhere, it is restarted where it is and the volume is never fixed. The check found the first; both are older than this slice (the tree before it does the same, on fake nodes), and neither is fixed here. By the code, a real agent does not start such an instance: the volume is not among its node's volumes, so it reports it missing (R0112) and the instance fails in backoff where it is. A placement onto a node whose connection closes between the read and the commit is not refused (above).

## Build log: D

The demonstration on two real machines, on release 12's branch with R applied. Run three times on two test machines of 2 GiB and two CPUs each, both on one network: once with the plan's break, on an earlier copy of the script; once more on the same two machines, cleaned by the first run's 7.2; and once on two fresh machines made for it, the run below.

### What was built

- **`scripts/second-node.sh`, new.** The plan's `PASS` lines 1.1 to 7.2 word for word, each the plan's words alone, with its figures in notes above it. The machines come from `SECOND_NODE_A_SSH`, `SECOND_NODE_B_SSH`, `SECOND_NODE_SSH_CONFIG`, `SECOND_NODE_START_A` and `SECOND_NODE_START_B`, from the environment or `experiments/local.env`; with any of the four needed ones unset it prints `SKIP` and exits 0. It refuses a machine that holds an install or is marked live. It builds the bundle, takes the first machine through `docs/getting-started.md` steps 1 to 3 to its page, then walks the section on a second machine through `scripts/first/m`, recording each command as the measurement does. Every workload is placed by its declared memory, chosen so that the rule (least declared memory placed, ties by name) puts it where the step needs it, and the script dies if it lands elsewhere. A cut is a table of its own on the second machine (`inet nextgen-second-cut`), dropping the first machine's address both ways, made and removed by the script; the trap removes it if the script stops. A failed step prints `FAIL` and the script goes on, so a break shows every step it breaks. Names, addresses, keys and the home folder are written as `A-HOST`, `A-ADDRESS`, `KEY-A` and `~` in everything it prints.
  - `SECOND_NODE_BREAK=1` sets the path's device down on the second machine before 3.1, and after it sets it up and restarts that machine's agent.
  - `SECOND_NODE_BOUND_52` and `SECOND_NODE_BOUND_55` set the bounds of 5.2 and 5.5, 90 s and 45 s by default.
- **`scripts/two-tenants.d/75-othernode.sh`, new.** N3.1 to N3.3 on a cluster of two real nodes that is already up. It needs `TWO_TENANTS_A_SSH` and `TWO_TENANTS_B_SSH`, and exits 2, not run here, without them. `second-node.sh` runs it at 4.3. It claims `net.othernode` for N3.1. N3.2 (a packet between two tenants across nodes) and N3.3 (outside naming the other tenant's instance address across nodes) print `PASS` and claim no row, since `net.packet` and `net.outside` are 70-node.sh's and a row has one file. It makes tenants n3a and n3b, places n3a-web, then n3b-big at 4Gi declared and n3b-small, so that one of the two n3b workloads is on the other node from n3a-web; that one is the probe. Its workloads are deleted at the end. The two tenants stay, empty: a tenant is not deleted in this stage (P0504).
- **`scripts/two-tenants.sh`, four rows.** `net.othernode` is now closed by N3, with "needs two real nodes"; `net.packet` and `net.outside` read "on one node and across nodes" and name N3.2 and N3.3; `res.room`'s words are decision 7's, "placement reads declared memory placed, not a node's capacity". Run on a laptop, 75 does not run, so the table reads 24 shown, 6 gaps, 10 listed, where it read 24, 5 and 11: `net.othernode` moved from listed to a gap that two nodes close.
- **The section's marker.** `scripts/first/score.py` takes a third argument, the text of a heading: the page's commands are then the `sh` blocks from `## HEADING` to `<!-- end of the section`, or to the next `## ` heading when there is no marker. Without it nothing changes. `scripts/first/measure.sh --check --work DIR --section HEADING` scores a walk of one section and checks nothing on a machine; `--selftest` gains three checks of a section with its marker (1 command, 1 retry, 6 guesses), and passes.

### Differences from the plan, and why

- **2.2: the plan's words for a workload that says nothing are the field's line.** The plan prints `cut_off (field 18) = "stay"    (default)` and no words on what stay means while a node is silent. 2.2 passes on that line and says so in a note: what-if (5.1) and R0117 (5.2) say what it means. See Found wrong.
- **4.3 holds the claim only for N3.1,** the row the plan names. N3.2 and N3.3 run and pass in the same file, with no row.
- **5.5's capture starts once the cut is in place.** In the break run it started just before, and caught one fetch r3 on node-2 makes of srv across, as it declares, before the cut took hold: 6 packets, and 5.5 failed. The claim is about the cut and after.
- **6.1: "nothing was placed again" is read as every workload on the node it was on.** The reboot ends every execution on node-1, so each starts again there as its next generation (page 1 to 2, rn 2 to 3, srv 1 to 2, bsrv 1 to 2, r3 2 to 3). The break run compared generations and failed on that. Node-2's workloads keep theirs.
- **7.1 scores the section by its heading.** Today's page has "Optional: a second machine", four commands, and no command to unpack the bundle on the second machine or to remove the install there. The script types both, so the walk counts two guesses, and the target is printed `not met`. When the page gains "Next: a second machine", the script scores that heading instead. 7.1 passes when every command of the walk exits 0; the figures against eight, twelve and none are printed, not checked. The copy of the bundle and the file is the script's own, timed, and counted in the minutes. A fresh agent's walk was not run.
- **7's removal runs before 7.1's scoring,** so that the section's own removal commands are in the walk.

### Shortcuts

- The break run was made on an earlier copy of the script, before the changes to 4.3, 5.5 and 6.1 above and before its restore restarted the agent. Its 3.1 is the plan's break. Its other failures were the script's.
- 4.2's "the agents started again load their rules again" is read from the drop rules in `nft list table inet nextgen-path` before and after, and the agent's log line.
- 5.2's pull, apart, is A's agent log for the new execution. The image was already on node-1, so there was no pull to time.
- 5.4's "runs no copy" is read from `runsc list` on the second machine.

### Pins

Unchanged. On this tree, from a build of `cmd/nextgen`:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### Results

`scripts/second-node.sh`, with the five variables set to two fresh test machines and `TMPDIR` set, on fresh machines: `second-node: 1.1 to 7.2 passed`, exit 0. Its figures:

- 1.1: one new file in the user's folder, `node-2.cred`, mode 600; `wg` on the first machine. 1.2: the copy of the bundle and the file took 6 s; `nextgen node node-2` printed `path ready; key KEY-B; endpoint B-ADDRESS:51820`.
- 2.1: `converged: workload rn rev 1.1: ready for 10.8 s at generation 1 on node-2`.
- 3.1: rn answered at once through the gateway on the first machine, its certificate checked against the cluster's root. 3.2: twenty fetches, twenty answers; 235 packets between the machines, 6 TCP on the node link's port, 229 UDP between the two path ports, none other; the marker in none.
- 4.1: by name across, cli to srv and bcli to bsrv answer; by address with no call, st and other to srv, bcli to srv, st, other and cli to bsrv reach nothing; node-2's `drop_out` counted 18. 4.2: each check alone dropped st to srv or other to srv: node-1's `drop_in` +3, node-2's `drop_out` +2, node-1's WireGuard (`rx_frame_errors` +3) with 0 packets at srv's interface. Started again, each agent logged `table inet nextgen-path loaded again: the table is not as the last apply left it`.
- 4.3: with no outside, the probe on node-2 opened no TCP connection to node-1's machine on 22; declared, the plan printed `outside (field 14): [] -> [{"destination":"A-ADDRESS","port":22,"protocol":"tcp"}]    live: applies without a restart`, and it opened one. n3a-web's IPv6 address in outside was refused at plan, P0104, "IPv6 destinations are not built"; its IPv4 address was admitted and reached nothing.
- 5.1: `restarts  rn/0 of root/home/rn: generation 1 to 2 on node node-1, reason lost`, every other workload on node-2 `stays`, R0117 opening on each.
- 5.2: rn answered from node-1 33 s after the poweroff command; st did not answer (`no instance is ready`), and R0117 read `it stays on node node-2: nothing is placed again while a node is only silent, unless the workload says it may be, with the line cut_off: replace-now`. 5.3: every workload's node and generation as 5.1 said.
- 5.4: node-2 on a new boot, no execution of rn on it, st answering from node-2.
- 5.5: r3 placed again on node-1 44 s into the cut of 60 s, while node-2's copy ran; node-2's copy stopped 6 s after the cut ended; one execution left, on node-1; 0 packets from r3's address on node-1's path device during the cut and after.
- 6.1: every page answered 14 s after the reboot command, every workload on the node it was on. 6.2: from the second machine, rn at the first machine's gateway: curl exit 28.
- 7.1: six steps, two guesses (the unpack and `install remove` on the second machine), no retry, no copied text, no file; 0:34 of the commands' own time and the copy. 7.2: nothing left on either machine, the packages included.

The run before it, on the same two machines cleaned by the break run's 7.2, also passed every line. Its figures differ by a few seconds: rn again 33 s, r3 moved at 43 s and node-2's copy stopped 1 s after the cut.

**The break,** as the plan gives it: the path's device on the second machine set down by hand before 3.1. 3.1 failed, `rn did not answer through the gateway in 30 s: 'bad gateway'`. 3.2 failed after it, none of twenty fetches answering, the capture still holding only the node link and the path. Setting the device up again did not bring rn back within 30 s: see Found wrong. The script now restarts the second machine's agent after the device is set up; that restore has not run.

Also, with `NEXTGEN` unset: `scripts/precheck.sh scripts/second-node.sh` printed `PRECHECK PASS (logs removed)` (build, vet, imports, `stage1`, `stage1-symlink`, and `second-node`, which skips with no machines). `scripts/two-tenants.sh` exited 0, `two tenants: 24 shown, 6 gaps, 10 listed, of 40 rows`, 75 not run there. `scripts/first/measure.sh --selftest` passed. `gofmt -l cmd internal` printed nothing. No Go file was changed by this slice.

### Found wrong, not fixed here

- **A path device set down and up by hand stays without its routes** (the node's half). Setting a link down removes the routes through it, and the agent applies its path again only when its set changes or it starts. Smallest reproduction: on a node with a peer, `ip link set nextgen-wg down; ip link set nextgen-wg up`; `ip -6 route show dev nextgen-wg` prints nothing and a page across answers `bad gateway` until the node's set next changes or its agent restarts. In the break run the routes came back when the next workload was placed.
- **The plan does not say what `stay` means while a node is silent** (the control plane's words). For a workload that says nothing it prints only the field's line and `(default)`. The plan of slice D asks that it say the workload stays if its node is silent, and name the line.
- **The section "Optional: a second machine" gives no command to unpack the bundle on the second machine or to remove the install there.** The documents pass after this slice owns the page.

### Limits

- One run of each, on one machine size and one network; two machines, one peer each. The break was run once, on an earlier copy of the script.
- 6.2 shows only that nothing answers with the first machine off. That is lose-the-machine's.
- 7.1 is the script's own walk, not a fresh agent's. The section it scored is today's, not the eight-step path the target is set for.
- 4.3's tenants n3a and n3b stay in the cluster, empty, until 7's purge.
- The probe of 4.3 declares 4Gi on a machine of 2 GiB: placement reads declared memory, not capacity, and an idle `sleep` does not use it.

### Assumptions, each new: for the owner to overturn

1. **The bounds stay at 90 s and 45 s.** The runs measured 33 s for 5.2 twice, and a stop 1 s and 6 s after the cut for 5.5. The bounds hold a reconnect after a long cut (up to 30 s, with jitter) and a stop grace of 10 s, which these runs did not reach (design: bounds).
2. **6.1's "nothing was placed again" means every workload on the node it was on;** a new generation on the same node after the reboot is not a placement elsewhere (script).
3. **5.5 counts packets from the cut on,** not from before it (script).
4. **7.1 passes when the walk completes,** and prints met or not met against eight, twelve and none, without failing on them (script).
5. **2.2 takes the plan's `cut_off` line, with `(default)`, as the plan saying the workload stays** (design: the words).
6. **75 claims one row, `net.othernode`;** N3.2 and N3.3 print `PASS` with no row (script).
7. **The section is found by its heading's text,** "Next: a second machine" if the page has it, else "Optional: a second machine", and ends at `<!-- end of the section` or the next `## ` heading (script).
8. **The break's restore restarts the second machine's agent** after setting the device up (script).

## Build log: M

Figures only, from the same run of `scripts/second-node.sh` on two fresh test machines of 2 GiB and two CPUs each, on one network, and the run before it on the same machines. Nothing was tuned between them.

- **Latency of a call, local against across.** 50 fetches of a 25-byte page, each a new `wget`, from cli on node-2, timed inside its sandbox by `/proc/uptime`: to st on node-2, 0.76 s (15.2 ms a call); to srv on node-1 across the path, 0.80 s (16.0 ms a call). The run before: 15.6 ms and 16.0 ms. Each call starts a process and opens a connection, so the figure is mostly that cost, and the path adds under a millisecond.
- **A 32 MiB stream to cli, one each way.** From st on the same node, 0.17 s, about 1580 Mbit/s; from srv across the path, 0.28 s, about 960 Mbit/s. The run before: 1790 and 866 Mbit/s. CPU busy on both machines over each window, from `/proc/stat` read over ssh, so a little wider than the stream: local, 19% on the first and 24% on the second; across, 24% and 27%.
- **The agent's memory (VmRSS).** node-1: 26008 kB after the install, before `install node` and any path; 28256 kB at M, with its path, its peer and five instances more. node-2: 25836 kB just after its join, before any peer; 27884 kB at M, with its path and its peer.
- **Time to place again and to stop,** from 5.2 and 5.5 above: 33 s from the poweroff command to the replace-now page answering from node-1, against a session expiry of 30 s; 43 and 44 s into a cut for the move; 1 and 6 s after the cut for node-2's copy to stop.

**Limits.** One run each, two machines on one network and one host, one stream each way and one size of page. The latency includes a process start per call. The CPU figure is the whole machine's, with the sandbox, the gateway and the agent in it, and the window is wider than the stream. No figure was taken with more than one peer, on a network with loss, or for the time a node takes to join.

## Build log: a mount of a volume fixed elsewhere

One fix in controller:instances, on fake nodes, after slice R and its check: the case "The check, and its fix" leaves at its end. No seed or protocol change.

### The finding

A workload placed on one node, then given a mount of a pinned volume fixed on another node, was restarted for its new revision where it was, with no refusal and no diagnosis. Given a mount of a pinned volume fixed nowhere, it was restarted where it was, and the volume was never fixed. The first placement and the placement after `node remove` already followed the volume; the revision's restart did not. By the code, a real agent told to start such an instance does not find the volume among its node's volumes, reports it missing (R0112), and the instance fails in backoff where it is.

### What was built

- **`internal/controllers/instances.go`, the revision's restart only.** Before it decides, it reads the pinned volumes the new revision mounts (`pins`), as the first placement does, and takes the node of the first one fixed (`pinnedNode`):
  - **Fixed on another node that has a session offering the workload's isolation class:** the restart goes there, as the next generation with reason `revision` and failures in a row reset, as before. Its reason ends with where it moves from and the first placement's words for a fixed volume (`fixedWhy`): `W/0: revision R needs a new generation; restart as generation G on N, failures in a row reset; it moves from node M; pinned volume V, which it mounts, is fixed there`. A job that is done reads `it runs again as generation G on N` with the same ending. The move takes the placement lock, since the memory placed on two nodes changes, so the next choice by memory reads after it.
  - **Fixed on another node with no such session:** no decision. It waits on `node.session`, as the first placement does, and explain reads `waiting for node N to have a session, to restart W/0 for revision R: a pinned volume it mounts is fixed there, and it is placed nowhere else; generation G stays on M until then`. A node's session opening invokes it again.
  - **Fixed nowhere:** fixed first, by a decision on the volume, on the node the instance will run on: the node of a pinned volume it mounts that is fixed, or else the instance's own. The decision reads `volume V: fixed on node N, for the restart of W/0 at revision R, which mounts it`, then the fixed volume's words when there is one. Its entry invokes the controller again, and the restart follows. `fixVolume` takes the words for the placement it fixes the volume for; the first placement's, the placement's after `node remove` and `volumeContents`' are unchanged.
  - **Fixed on the instance's node, or no pinned volume:** as before, word for word.
  The decision keeps its condition on the workload at the revision read (D0101 when the workload changed since).
- **`scripts/second-place.sh`.** A setup and V.1 to V.3 after R.8, before the audit scan, on the same cluster. In the setup, `vfix` mounts two new pinned volumes, va1 and va2, is placed on a, the smallest name, which fixes both there, and is deleted: a pinned volume is attached by one workload (R0302), and a deleted workload's volumes stay fixed. v1, v2 and v3 have no volume and are placed on b, which holds less memory than a by then; each placement checks the rule picks b from root's reads first. The count line reads `19 of 19 passed`.
- **`internal/controllers/whatif.go`.** Unchanged: what-if evaluates the same function, and no line of its words says where a revision restarts.

### Two pinned volumes fixed on two nodes

Not built, as the brief says. What happens to it after this change:

- **Admission refuses it at the workload's commit,** with R0306: `W attaches pinned volume V on node N and pinned volume O on node M; it can run on only one node`. A pinned volume is attached by one workload (R0302), so a volume is fixed only for its own workload's placements, and each of those fixes it on the node of the first volume already fixed. A change to the workload does not reach the case.
- **It can still be stored, by reading, not run:** the decision that fixes a volume names the volume and carries no condition on the workload. A workload at revision R mounting V, fixed nowhere, has V fixed on M decided from R; a revision R+1 that adds O, fixed on N, admitted before that decision commits, sees only O fixed and passes R0306; then V is fixed on M. A store written before R0306 could hold it too.
- **Once stored, the first fixed volume in the mounts' order decides,** in the revision's restart as in the first placement and the placement after `node remove`. The restart goes to that volume's node, or waits for it, and its reason names that volume alone. The other volume is not on that node: the node is told to attach it and does not hold it, so by the code a real agent reports it missing (R0112) and the instance fails in backoff there. Nothing refuses it, and no diagnosis says the workload's volumes are on two nodes. That wants a code of its own for a stored workload, beside R0306 at admission.

### Differences from the brief, and why

- **V.3 runs before V.2,** so V.1 and V.3 run on two live nodes, and the stop of a in V.2 comes last. V.2 also shows the restart going to a once a returns.
- **The move takes the placement lock;** the brief did not say. The restart on the same node takes none, as before.
- **The words for a volume fixed for a restart are new:** `for the restart of W/0 at revision R, which mounts it` in place of `for the first placement of W`, which would be wrong there. The placement's reason is `revision`, which exists.

### Shortcuts

- The break was one build with the new block cut out of the revision's restart; the whole script ran against it, and V.1 is the first step it reaches.
- V.2 reads that nothing was decided for v2 two seconds after the apply, as P.3 and R.2 wait two seconds.

### Pins

Unchanged. On this tree, from a build of `cmd/nextgen`:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### Results

On a laptop, with fake nodes. Each was run once, with `NEXTGEN` unset unless named.

- `scripts/second-place.sh`: `second-place.sh: 19 of 19 passed`. V.1 to V.3 printed:

```text
    v1/0: revision 1.2 needs a new generation; restart as generation 2 on a, failures in a row reset; it moves from node b; pinned volume va1, which it mounts, is fixed there [update instance v1/0 placed generation 2 node a, insert placement v1/0.2 revision …]
PASS V.1 a placed workload given a mount of a pinned volume fixed on another node is restarted on that node, and its reason says it moves there for that volume
    volume vn: fixed on node b, for the restart of v3/0 at revision 1.2, which mounts it [insert volume_node vn node b fixed]
PASS V.3 a placed workload given a mount of a pinned volume fixed nowhere has the volume fixed on its node first, and is restarted there
    evaluated now, not applied: waiting for node a to have a session, to restart v2/0 for revision 1.2: a pinned volume it mounts is fixed there, and it is placed nowhere else; generation 1 stays on b until then. No due time: …
PASS V.2 with the volume's node silent, the restart waits for that node and is not started where the instance is; explain says what it waits for, and the restart goes there once the node returns
```

- `scripts/what-if.sh`: `what-if.sh: 23 of 23 passed`. `scripts/controllers.sh`: `PASS`. `scripts/stage2.sh`: `PASS`. `scripts/hold.sh`: `hold.sh (fake): 8 of 8 passed`. `scripts/release-12-shapes.sh`: `PASS all steps`.
- `scripts/precheck.sh scripts/second-place.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `second-place` passed; `PRECHECK PASS (logs removed)`.
- The race fix of slice R still holds. With `NEXTGEN` set to a build of this tree, `NEXTGEN=BINARY WORKDIR=FOLDER bash verify/attack/rcheck/a2-loop.sh MODE 3`, three tries of each mode: no break, and the race met in eight of the nine tries. Mode mount gives a mount of a volume fixed on the instance's own node, so the new branch does not move it.

```text
stay   0 placed again after their change in each try; decisions refused on the server's log: 4, 3, 2
mount  0 placed again after their change in each try; decisions refused on the server's log: 1, 1, 2
hold   0 placed again after their change in each try; decisions refused on the server's log: 1, 0, 2
```

- `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean.

**The break.** The new block cut out of the revision's restart, leaving the restart on the instance's node, built into a binary of its own. With `NEXTGEN` set to it, `scripts/second-place.sh` passed P.1 to R.8 and failed V.1:

```text
FAIL in step "V.1 A workload placed on b, given a mount of a pinned volume fixed on a, is restarted on a": v1 is at generation 2 on node b, want a, where va1 is fixed: it was restarted where it was
```

`instances.go` was restored and compared byte for byte with its copy. The runs above are of the restored tree.

**Not run here:** `files.sh`, `two-tenants.sh`, `carry-forward.sh`, `second-node.sh`, `second-peers.sh` and every real node; the race against the revision's restart; a move from a node that is silent; a job that is done given a mount; a volume after `volume replace --empty`; two pinned volumes fixed on two nodes.

### Limits

- **No diagnosis while it waits.** R0111 opens only for an instance waiting for a node. Here the instance stays placed on M, runs the old revision and can read ready; only explain says what it waits for. By reading.
- **While it waits, an end of the old generation is not counted.** The controller returns at the wait, before the end of an execution is read, so the old generation on M that exits is not restarted there, and no failure or backoff is recorded until N returns and the restart goes there. By reading.
- **Two copies can run while M is silent and N is not.** The restart moves the instance to N; M keeps its copy of the old revision, which mounts nothing of the volume, until it reaches the control plane and is sent its set, as for replace-now.
- **The chosen node's record is not a condition of the move,** unlike replace-now's. A node removed between the read and the commit is given the instance; the next invocation sees it removed and the instance waits for a node, then for the volume's node. By reading, not run.
- **A volume fixed nowhere is fixed on the instance's node even when that node is silent.** The first placement fixes one only on a placeable node. The restart went to that node before this change too. By reading.
- **A volume after `volume replace --empty`** counts as fixed nowhere here, as it does in the first placement and the placement after `node remove`: the restart fixes it again, empty, on the node the instance will run on, with the words `fixVolume` already has for it. Not run.

### Assumptions, each new: for the owner to overturn

1. **The move keeps reason `revision`** and resets the failures in a row, as a restart on the same node does; no new reason (code).
2. **While the volume's node has no session, the old generation stays where it is and runs,** and its ends are not counted until the restart; nothing is stopped (code).
3. **A volume fixed nowhere is fixed on the node the instance will run on, whether or not that node has a session** (code).
4. **The move takes the placement lock,** and only the workload's revision is its condition (code).
5. **The words:** `; it moves from node M; pinned volume V, which it mounts, is fixed there`, the wait's, and `for the restart of W/0 at revision R, which mounts it` (design: the words).
6. **Two pinned volumes fixed on two nodes, once stored, follow the first fixed in the mounts' order,** with no refusal and no code, as every placement does (code).
7. **No diagnosis while the restart waits;** explain alone says it (design).

### What a real node would add

The stop of the old copy on M with its stop grace and the start on N with the volume attached, in that order or overlapping; the volume's data as N holds it; and, for V.3, the volume made by the node and recorded as existing. None was run: fake nodes only.

### Fix round

- **The finding:** a placed workload given a mount of a pinned volume fixed on another node, or fixed nowhere, was restarted where it was (data safety: a volume the store has on one node, mounted on another).
- **What changed:** the revision's restart in `internal/controllers/instances.go`, above.
- **The check that failed before and passes after:** `scripts/second-place.sh`, V.1 to V.3, with `NEXTGEN` unset. Before, shown by the break below: `FAIL in step "V.1 …": v1 is at generation 2 on node b, want a, where va1 is fixed: it was restarted where it was`.

## Build log: the cut tunnel's log line

A fix in the node's agent for "Build log: X", "Found" 1: nothing said the tunnel between two nodes is cut. It builds S0's first assumption, which took Not settled 1 as (a): the agent logs a peer with no handshake. No seed or protocol change. **Built and tested on the laptop only.** The real step is written into X.2 of `scripts/second-disagree.sh` and has not run on two machines.

### Fix round

- **The finding** ("Build log: X", "Found" 1): with UDP 51820 cut both ways and the node link up, every call across failed, no diagnosis opened, neither agent logged anything but "no change", and `nextgen node node-2` read the path `ready`.
- **What changed:** each agent logs one line when a peer in use has had no handshake past the bound, and one when its handshake returns.
- **The check that failed before and passes after:** X.2 of `scripts/second-disagree.sh` now requires both lines on both agents; on the tree before this fix it would fail, since no such line exists (by reading: not run). On the laptop, `go test -count=1 -run TestPathCut ./internal/agent/agent/`: the two new tests fail under the break below and pass on the fixed tree.

### What was built

- **`internal/agent/agent/path.go`** (any system, so its test runs on the laptop). The bounds and the pure functions that decide, from facts that touch no machine:
  - `pathPeerCut`: one peer's facts (in use or not, its latest handshake, when this process first applied it) and the time in; whether it passes no traffic, and since when, out.
  - `pathCutLines`: one look over every applied peer, given the peers the last look found cut; the lines to log, one for each peer whose verdict changed, and the peers cut now. A line is logged once a change, not once a look.
  - `pathPeersOf`: the facts of each peer of the applied description that the device lists, with whether it is in use.
  - `pathParseHandshakes`: the output of `wg show nextgen-wg latest-handshakes`.
- **`internal/agent/agent/pathnode.go`** (Linux). `pathLook` reads the handshakes with one `wg show` and logs the lines, under the rules' lock; with no description applied by this process it reads nothing. `pathApply` records when each peer's key was first applied by this process; `pathRemove` forgets it and the cut peers. A failed read of the handshakes is logged once a change.
- **`internal/agent/agent/rules.go`.** The rules goroutine calls `pathLook` every 5 s between rebuilds. The timer is new and slower than the agent's existing ones (the gateway's 0.5 s, the session's 50 ms). It is the only loop that runs on every node: a node with no gateway rebuilds its rules only on a change, so the rebuild alone would never look.
- **`internal/agent/agent/path_test.go`** gains `TestPathCutVerdict` (seven cases of facts in, verdict out) and `TestPathCutLines` (a peer in use and an idle one, both with a handshake at t0: nothing at 100 s; one line for the peer in use at 181 s and none for the idle one; nothing more at 186 s; one line when the handshake returns; a peer never answered, nothing at 30 s after it was added and one line at 31 s; a cut peer that leaves the device, one line and then nothing).
- **`scripts/second-disagree.sh`, X.2 only.** The cut is held at least 60 s, as before, and then until both agents have logged that the tunnel is cut, up to 200 s. After the cut ends it waits up to 45 s for each agent's line that the handshake is back. Each line is read from the agent's journal with its time, and the notes print it and after how long. X.2 now passes only when both agents logged exactly one line that the tunnel is cut while it lasted and one that the handshake is back, besides what it required before. Its `PASS` line is word for word as before.

### The bound, and why

WireGuard's own timers set it. Every peer on a node has a persistent keepalive of 25 s (`nodepath.Keepalive`, slice N0), so the device sends to each peer at least that often, idle or not, and the side that began a session makes a new handshake once the session is 120 s old (REKEY_AFTER_TIME). A working peer's latest handshake is therefore not much older than 120 s plus one keepalive; "Build log: X" saw handshakes about 94 s old before its cut. A session's keys are refused 180 s after its handshake (REJECT_AFTER_TIME), so past 180 s no packet passes at all.

- **A peer with a handshake** is cut once its latest handshake is older than **180 s**, and the line says since that handshake. Past it the claim "every call across fails" is certain, not inferred.
- **A peer with no handshake yet** is cut **30 s** after this process first applied it, and the line says since then. Adding a peer with a keepalive sends a handshake at once, and one is retried every 5 s (REKEY_TIMEOUT), so six have gone unanswered.
- **The look** is every 5 s, so a line comes up to 5 s after its bound.

The cost of the certain bound: a cut is said between 35 s and 185 s after it begins, depending on how old the handshake was when it began. A tighter bound, such as 150 s, would say it sooner but rests on the keepalive's timing rather than the protocol's refusal.

### A peer in use, and an idle one

A peer is **in use** when one of its allowed addresses (its node's address or an instance there) is a caller or a call of an instance on this node, or a node call of this node's gateway: what the applied description already holds. Only a peer in use is reported.

What could not be told: with a keepalive on every peer, the device's transfer counters grow on an idle peer too, and an idle peer has a fresh handshake as often as a busy one, so neither tells wanted from idle. The declaration does, and it is what the brief asks for. What the agent cannot tell is whether an instance actually tried a call during the cut: a peer in use whose calls are all quiet is still reported, which is right here, since with the keepalive a stale handshake means the tunnel is down whatever is sent. An idle peer whose tunnel is cut is not reported at all.

### The lines, exactly

```text
path: peer node-2 has had no handshake since 2027-01-15T08:00:00Z (181 s, past the bound of 180 s): every call across between this node and node node-2 fails
path: peer node-2 has had no handshake since it was added at 2027-01-15T07:59:50Z (31 s, past the bound of 30 s): every call across between this node and node node-2 fails
path: peer node-2 has a handshake again at 2027-01-15T08:03:10Z, after none since 2027-01-15T08:00:00Z: calls across between this node and node node-2 pass again
path: peer node-2 is no longer reported: no call across uses it now
path: peer node-2 is no longer reported: it is not on the device now
```

The last two close a reported cut when the peer stops being in use or leaves the device, so that the log's last word on a peer is not a cut that no one watches.

### What X.2 should print on two machines

```sh
NODEPATH_A_SSH=<first machine> NODEPATH_B_SSH=<second machine> NODEPATH_SSH_CONFIG=<file> bash scripts/second-disagree.sh
```

X.1, X.3, X.4 and X.5 as before. X.2's notes, with the figures expected from the timers and "Build log: X":

- the cut held between 60 s and 200 s, longer than before; node-2 in session at every read, page ready at every read, every call from cli to srv failed;
- `what said so: agent log: …`, the first line found, where before it printed nothing;
- `node-1's agent said the tunnel is cut S s after the cut began: path: peer node-2 has had no handshake since T (A s, past the bound of 180 s): every call across between this node and node node-2 fails`, with S between 35 and 190 and A between 180 and 190; the same for node-2's agent naming peer node-1, within about 5 s of node-1's, since both ends share one handshake;
- `lines that the tunnel is cut while it lasted: node-1's agent 1, node-2's 1 (one a change, not one a look); nextgen node node-2 reads path 'ready', since the node's report carries none of it`;
- each device's last handshake when the cut ended, over 180 s old;
- the cut's end to cli's call answering again, about 1 s;
- `node-1's agent said the handshake is back S s after the cut's end: path: peer node-2 has a handshake again at …`, and the same for node-2's naming node-1, each S under about 6 s: X.2's own calls start a handshake at once, and the look adds up to 5 s;
- then, word for word as before: `PASS X.2 the tunnel cut with the control connection up: the node stays in session and reports; calls across fail; what says so, and after how long, is printed`.

The script runs up to about 140 s longer than before.

### Differences from the brief, and why

- **The laptop test is `go test`, not a script step.** A script step would sit outside X.2's block, the only part of the script held.
- **X.2 now requires the lines.** Before, it passed when nothing said so; a pass that did not need the fix would not test it. The cut is held longer so that the line can come.
- **`nextgen node NAME` is unchanged** and still reads the path `ready` during a cut: carrying this would need a protocol field. A diagnosis (R0118 with "no handshake from node X since T", Not settled 1 (b)) is left to the rewrite.

### Pins

Unmoved, from a build of `cmd/nextgen` on this tree:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### Results

On the laptop only, each once, with `NEXTGEN` unset:

- `go test -count=1 -v -run TestPath ./internal/agent/agent/`: seven tests pass, the five of slice N and `TestPathCutVerdict` and `TestPathCutLines`.
- `GOOS=linux go build ./...` and `GOOS=linux go vet ./internal/agent/...`: clean. `gofmt -l cmd internal` prints nothing. `bash -n` and `shellcheck -S warning` on `scripts/second-disagree.sh`: clean.
- X.2's reading of the journal (`x2lines` with its patterns), run on the laptop against a made-up journal in the `short-unix` format: the line that the tunnel is cut found with its time, counted once, the line that the handshake is back found, and nothing from before the cut.
- `scripts/precheck.sh scripts/second-disagree.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `second-disagree` (its `SKIP`, with no machines named) passed; `PRECHECK PASS (logs removed)`.
- `scripts/second-peers.sh`: `8 of 8 passed`. `scripts/second-place.sh`: `16 of 16 passed`.

**The break,** at the function level: the handshake's age taken out of `pathPeerCut`, so that only a peer that never had a handshake is judged cut. `go test -count=1 -run TestPath ./internal/agent/agent/`:

```text
--- FAIL: TestPathCutVerdict (0.00s)
    path_test.go:200: in use, a handshake 181 s ago: got cut false since 0001-01-01 00:00:00 +0000 UTC, want true since 2027-01-15 08:00:00 +0000 UTC
--- FAIL: TestPathCutLines (0.00s)
    path_test.go:232: at 181 s: want one line with "path: peer node-2 has had no handshake since 2027-01-15T08:00:00Z (181 s, past the bound of 180 s): every call across between this node and node node-2 fails", got []
FAIL
```

The five older path tests still passed. `path.go` was restored from its copy and compared byte for byte, and the tests passed again. On two machines the same break should fail X.2 alone, with no line that the tunnel is cut on either agent.

### Limits

- **Nothing here has run on a kernel.** The reading of `wg show nextgen-wg latest-handshakes`, the journal's lines and the timings above are from the code and WireGuard's documented timers.
- **The page and `nextgen node` still read ready.** Only the agents' logs say so; a person must read `journalctl -u nextgen-agent` on a node.
- **A cut is said 35 s to 185 s after it begins.**
- **A peer cut in one direction only, or one that loses some packets,** is said only if no handshake gets through for 180 s.
- **A restarted agent** counts a peer that never had a handshake from its own first apply, and forgets what it had reported: a cut still there is said again past the bound.
- **A node cut from the control plane** looks at its peers just the same: the look is in the rules goroutine, not the session.

### Assumptions, each new: for the owner to overturn

1. **The bound is 180 s for a peer that has had a handshake, WireGuard's REJECT_AFTER_TIME, and 30 s for one that never had** (code).
2. **"In use" is read from the applied description**, not from counters or attempts: a caller, a call or a node call across names one of the peer's addresses (code).
3. **The look is every 5 s,** on a new timer in the rules goroutine (code).
4. **A reported cut is closed by a line when the peer stops being in use or leaves the device** (code).
5. **X.2 holds the cut until both agents say so, up to 200 s, and requires the lines** to pass (code).
6. **No diagnosis and no report field**: the page reads ready during a cut until the rewrite (design; the brief's).

## Build log: the shapes' check, its scripts kept

Four scripts of S0's independent check were kept in `verify/attack/s012check/`, with a README, so that the rewrite has them. `frames.py` reads a `--test-frames` file and walks every frame for protocol 16's keys. It also compares two sessions path by path and byte by byte. `a6.sh` sends a node held to 14 and then to 15 to the raised store. Its control is release 11 reopened on a copy of the stopped store, so a restart's own changes are kept apart from the raise's. `scn.sh` builds a release 11 store richer than the builder's, and its `dump` reads every object of every kind at an index. `a7.sh` sends `cut_off: replace-now` through every door. `lib.sh` keeps only the helpers these four use. Each script's paths now come from its own folder, its binaries from `NEXTGEN` and `NEXTGEN_R11`, and its work folder from `WORKDIR`. Nothing else in the scripts changed. The check's two setup scripts, which make the work folder that `a6.sh` and `a7.sh` run on, were not kept: the README lists what they did, step by step. `a7.sh` wants S0's codes, so since slice R its P0525 doors print a miss on release 12 as built, and the README says how to turn them round. Checked: `bash -n` on each script and `python3 -I -m py_compile` on `frames.py`. Not run since the move: the laptop-timed lock stayed busy for the ten minutes allowed. No code of the build changed, and no pin moved.

## Build log: the rehearsal of release 12

Run on `a412f28`, release 12, open: the standing install's raise from release 11 to release 12, rehearsed on one fresh test machine before the install takes it. One builder, in its own worktree; nothing committed. No Go change. `scripts/raise-rehearsal.sh` gains the five readings of "What the standing install needs", item 3, as checks after the raise and again after the reboot, and two reads it prints once. This is a run, not a slice, so no break was made.

**No manual step was needed** at any point: not after the raise, not after the reboot, not after the agent's restart. Every line passed on the first run.

### The machine and the command

- A fresh `nextgen-` test VM made for this run and deleted after it: amd64, Ubuntu 24.04, 2 CPUs and 2 GiB, the default memory, with a second, empty 20 GiB disk.
- Prerequisites from `scripts/stage4-vm.sh install`. lvm2, python3, openssl and nftables were already in the image; wireguard-tools was not, and was not installed. The volume group `nextgen` on the second disk (`pvcreate`, `vgcreate`).
- The old tree: `git archive 57a2675 experiments/first-build`, release 11's last code commit, which the standing install runs.
- From `experiments/first-build`, with `NEXTGEN` unset: `REHEARSAL_SSH="ssh -F CONFIG HOST" REHEARSAL_OLD_TREE=<57a2675's experiments/first-build> bash scripts/raise-rehearsal.sh`. The script is still committed without its executable bit, so `bash` goes in front, as in the last rehearsal.
- The run exited 0 in 108 s from start to the machine clean again. The machine took 208 s to make.

### Results

- `PASS H.1 release 11's stand is up and its check passes: count 2, cluster version 11, 5 of 5 instances running`
- `PASS H.1d release 11 runs the workload digest, declared by index digest, as execution ...-0000000001; release 11's image cache holds the index blob`
- `PASS H.2 up from release 12 brought the store forward in 1 finalize entry, and check passes with the count gone on: 2 -> 4`
- `PASS H.2 the cluster version is 12 (got 12); controllers lists 10; undeclared reads 0; every instance runs (5 kept, 0 started again)`
- `PASS H.2 reading 1: ip link show nextgen-wg fails (exit 1): the machine has no device nextgen-wg`
- `PASS H.2 reading 2: nft list table inet nextgen-path fails (exit 1): the machine has no table nextgen-path`
- `PASS H.2 reading 3: no UDP socket on port 51820 (ss -uan lists 0)`
- `PASS H.2 reading 4: every instance kept its execution and start through the raise: 5 of 5 kept`
- `PASS H.2 reading 5: status reads undeclared_reads 0`
- `PASS H.3 reading 1` to `reading 3`, word for word as at H.2, after the reboot
- `PASS H.3 reading 4: no sandbox outlives a reboot: each instance was started again once, at the next generation, for the node's restart: 5 of 5`
- `PASS H.3 reading 5: status reads undeclared_reads 0`
- `PASS H.3d after the reboot the workload digest runs again as ...-0000000002 (it was ...-0000000001), from the cache release 11's agent filled; pulled again: 0`
- `PASS H.3 after the reboot every instance runs with no command but reads, check passes and the count goes on: 4 -> 6; the page answered 11 s after the kernel's start; images pulled again: 0`
- `PASS H.4 after the agent's restart every instance runs (5 kept their execution and start, 0 started again), check passes and the count goes on: 6 -> 8`
- `PASS H.5 the recovery drill: backup.sh, then restore-drill.sh on it, rc 0`
- `the machine is clean again`, `PASS raise-rehearsal: release 11 to 12 under data, a reboot, an agent restart and a drill, with no manual step, in 108 s`

What up printed about the store, word for word: `the new build opens the stand's store: no raise`. The server's plan at its first start under release 12, from its journal, is the one this plan expects: `workload` gains `cut_off`, `node_session` gains two fields, R0118 new, R0117 reworded, two controllers' declarations changed, no new kind:

```text
release 12 brings this store forward from cluster version 11, in one finalize entry that adds 0 schema objects. The plan:
  ~ kind workload revision 1 -> 2
    + cut_off (field 40): enum, default "stay"
    ~ diagnosis R0117: reworded
    + diagnosis R0118
  ~ kind node_session revision 1 -> 2
    + mesh_key (field 9): string, default ""
    + mesh_endpoint (field 10): string, default ""
  ~ controller instances: its declaration changes in reads
      reads: + workload [cut_off] by self
  ~ controller diagnoses: its declaration changes in diagnoses, reads
      diagnoses: + R0118
      reads: + workload [cut_off] by self
  cluster version 11 -> 12
finalize written at index 1.43: cluster version 12
```

- **The instances through the raise.** All five (page, pg, pg-backup, app, digest) kept their execution (generation 1), sandbox pid and creation time. The release 11 agent kept its session to the new server at protocol 15 (`welcomed 1.5.1, protocol 15`, then `welcomed 1.6.1, protocol 15`). The install then restarted it as release 12's agent: `welcomed 1.8.1, protocol 16` and `took back 5 running, 0 exited, 0 dropped, 0 orphans removed`.
- **Read once: the path on a machine with no wireguard-tools.** `wireguard-tools is not installed; wg is not on the PATH`. The release 12 agent's lines about the path at its first start, word for word (the key is the test machine's, now gone):
  - `path: made the node's WireGuard key /var/lib/nextgen/agent/path.key, mode 0600; public key <the key>`
  - `path: the hello publishes no key, so this node has no path to another node: wg is not on the agent's PATH: install the wireguard-tools package (install node and install --join do) and restart the agent`

  After the reboot it logged the second line alone: the key was read, not made.
- **After the reboot.** The agent logged `new boot: dropped 5 executions from the previous boot (node restarted)` and `welcomed 1.9.1, protocol 16`. The instances controller's last decision for each reads `execution 1 lost: node node-1 restarted (session 1.9.1); restart at once as generation 2`.
- **The drill.** The backup did not leave the machine, because the stand sets no repository, and backup.sh says so.

### What changed in the script

- A helper `path` in the root script: the exit of `ip link show nextgen-wg`, of `nft list table inet nextgen-path` (or that there is no nft to ask, which fails the reading), and the count of UDP sockets on 51820 from `ss -Huan`.
- A function `readings`, called after H.2's two lines and again after the reboot, printing five PASS or FAIL lines. The fourth at H.2 is compare's output made a check: every instance kept, or the ones started again named with the decision's reason. The fourth at H.3 is what a reboot allows: each instance started again once, at the next generation, with the last decision naming the node's restart. A failure counts in `FAILS` and does not stop the run, as H.2's own lines do.
- At H.2, printed once and not checked: whether wireguard-tools is installed and where `wg` is, and the agent's `path:` lines since the raise. At H.3: the agent's `path:` lines since the boot, and compare from H.2 to H.3.
- The header says all of this. The expectations held as they were: `controllers` lists ten under release 12, which adds no controller. No line was weakened or removed.

### Differences from the brief

- The brief's fourth reading, "every instance keeps its execution and start time", cannot hold through a reboot. At H.3 it is read as each instance started again once, for the node's restart, and for nothing else.
- No break: the brief says this is a run.

### Found

- **A release 12 agent writes `path.key` on the standing install's machine** at its first start, mode 0600, with or without wireguard-tools. That is as built and as N.0 shows, but item 2 of "What the standing install needs" says "Nothing new on its machine": the one new thing is that file. It publishes nothing: with no `wg` the hello carries no key.
- Nothing in the code needs a fix from this run.

### Limits

- One run. The machine had 2 GiB, not the standing install's 4 GiB. amd64 only. No household app beyond the stand's own and the digest workload.
- Not read: `node_session`'s `mesh_key` and `mesh_endpoint` on the raised store (expected empty, since the hello carried no key). Not run: the same with wireguard-tools installed, where the key is published once and the endpoint stays empty.
- The readings are taken after the raise and after the reboot, not after the agent's restart (H.4).

### Assumptions, each new: for the owner to overturn

1. **The fourth reading after the reboot is "started again once, at the next generation, for the node's restart"** (code, in the script).
2. **A machine with no nft fails the second reading,** since nothing could be asked (code, in the script).

### For the ADRs and `CONTEXT.md`

- ADR 0020, first build: "Release 12 brought a release 11 stand forward on a real node with no wireguard-tools, in one finalize entry that adds no schema object. No instance was started again, and the node made no device, no table and no socket for the path between nodes, before and after a reboot."
- `CONTEXT.md`: no new term.

### Invariants the run shows

1. **A raise keeps the data.** The count goes on through the raise, the reboot and the agent's restart.
2. **On a real node, a raise starts no instance again** when no declaration changed.
3. **A node with no peer makes nothing of the path,** on a raised store as on a fresh one, and after a reboot.
4. **The raised store backs up and restores.**

### The feature-table sentence

"One script rehearses the standing install's raise from release 11 to release 12 on a test machine. The store is brought forward in one finalize entry, Postgres's data are kept, no instance is started again, and the node makes no device, table or socket for the path between nodes. After a reboot and an agent restart, every instance is back with no manual step."

## Build log: the last run on two machines

Release 12's last demonstration of two nodes, on two real test machines, from the tree as "One application, a fix: install --data reads what it claims before it writes" left it. Nothing was built and nothing in the tree changed but this log: both scripts passed whole as they stand. Three things had not met a machine. `scripts/second-node.sh` had not run since its work folder, its cut table and its marker were renamed `nextgen-second` at its merge. X.2 of `scripts/second-disagree.sh` had been changed, on a laptop only, to need each agent's line that the tunnel is cut and its line that the handshake is back, and that line had never run on a kernel. And slice U moved the agent's order at an image change since "Build log: D". After this run the two-node work stops.

### What was run

- **The machines.** Two fresh test machines made for the run: Ubuntu 24.04.5, amd64, 2 GiB, 2 CPUs, a 20 GiB disk, one network on which they reach each other directly, passwordless sudo, nothing of nextgen on them. `tcpdump` and `nft` came with the image; nothing else was installed. They were set up as "Build log: D" says its machines were.
- **Three runs on the same two machines,** each once: `second-node.sh` whole; then `second-disagree.sh` whole, on the machines as 7.2 left them; then the break, `second-disagree.sh` whole again, on the machines cleaned by the install's own removal (`install remove` on the second, `install remove --purge` on the first, the work folder removed). The machines were deleted after the break.
- **No file changed** but `plans/release-12.md`, by this log. No script needed a fix: the rename's names ran as they are, and 7.2 found nothing left on either machine, so the trap, the cut and the clean-up use the new names throughout.

### Differences from the brief, and why

- **The break ran as the whole script,** with the bundle built from the broken tree, so that `install` put the broken binary on both machines, as the brief's "rebuilt and installed on both" asks, rather than a binary swapped onto a running pair.
- **The machines were not made again between runs.** They were cleaned by 7.2 and by `install remove`, and each script's own check found them fresh. Each agent's journal from the earlier runs stayed on the machine; X.2 reads only the lines from its own cut on, so an earlier run's line does not count.

### Pins

Unmoved. On this tree, from a build of `cmd/nextgen`:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### Results

From `experiments/first-build`, with `NEXTGEN` unset:

```sh
SECOND_NODE_A_SSH=<first machine> SECOND_NODE_B_SSH=<second machine> SECOND_NODE_SSH_CONFIG=<file> \
  SECOND_NODE_START_A=<command> SECOND_NODE_START_B=<command> TMPDIR=<folder> bash scripts/second-node.sh
NODEPATH_A_SSH=<first machine> NODEPATH_B_SSH=<second machine> NODEPATH_SSH_CONFIG=<file> TMPDIR=<folder> bash scripts/second-disagree.sh
```

`scripts/second-node.sh`, exit 0, in about 14 minutes:

```text
PASS 1.1 install node node-2 writes one file, installs wireguard-tools, and says what a second machine does not give and that the path is below the crypto baseline
PASS 1.2 install --join on the second machine: node-2 is enrolled, and nextgen node node-2 shows the key and endpoint it published
PASS 2.1 a page that declares cut_off replace-now runs on node-2, and apply --wait says so
PASS 2.2 a page that says nothing runs on node-2; its plan says it stays if its node is silent, and names the line
PASS 3.1 the replace-now page answers at its name through the gateway on the first machine
PASS 3.2 a capture between the machines holds only the node link and the path; the page's marker is in none of it
PASS 4.1 two tenants, one instance of each on each machine: a call declared inside a tenant crosses by name; the same tenant's instance with no call, and the other tenant's, reach nothing across
PASS 4.2 the three checks, with both agents stopped: each, with the other two opened by hand, drops an undeclared call alone, named by its counter; the agents started again load their rules again
PASS 4.3 outside naming the other machine's address: nothing reaches it with nothing declared; it is reached, and listed in the plan, when declared
PASS 5.1 what-if node node-2 silent names the replace-now page as placed again on node-1, and the other page as staying
PASS 5.2 the second machine is switched off: the replace-now page answers again within 90 s, from node-1, with the seconds printed and the pull apart; the other page does not answer, and R0117 names node-2 and the line
PASS 5.3 what was decided is what 5.1 predicted
PASS 5.4 the second machine is switched on: node-2 rejoins on a new boot and runs no copy of the replace-now page; the other page answers again from node-2
PASS 5.5 a third page, replace-now, on node-2; the machines cut off from each other for 60 s, both up: it is placed again on node-1 while node-2's copy runs on; when the cut ends, node-2 is sent no copy and stops it within 45 s, and one execution is left; no packet from node-2's copy reached an instance on node-1
PASS 6.1 the first machine reboots: every page answers with no command, and nothing was placed again; where each runs is printed
PASS 6.2 with the first machine off, nothing answers, and the script says so: that is lose-the-machine's
PASS 7.1 the section of getting-started.md walked by the measurement: steps, guesses and minutes against eight, twelve and none
PASS 7.2 nothing is left on either machine that the script made

second-node: 1.1 to 7.2 passed
```

Its figures, beside "Build log: D"'s where they differ:

- 1.2: the copy of the bundle and the file took 5 s. 2.1: `converged: workload rn rev 1.1: ready for 11.0 s at generation 1 on node-2`.
- 3.2: twenty fetches, twenty answers; 200 packets between the machines, 6 TCP on 7643, 194 UDP between the two 51820s, none other; the marker in none.
- 4.1: node-2's `drop_out` +17. 4.2: node-1's `drop_in` +2, node-2's `drop_out` +3, node-1's WireGuard `rx_frame_errors` +3 with 0 packets at srv's interface; started again, each agent logged `table inet nextgen-path loaded again: the table is not as the last apply left it`.
- 5.2: rn answered from node-1 34 s after the poweroff command (33 s twice in D). Its image was already on node-1, so A's agent logged only `started` for the new execution, with no pull.
- 5.5: r3 placed again on node-1 41 s into the cut; node-2's copy stopped 1 s after the cut ended (1 s and 6 s in D's two runs); one execution left, on node-1; 0 packets from r3's address on node-1's path device.
- 6.1: every page answered 14 s after the reboot command; on node-1 each started again as its next generation, on the same node.
- 7.1: six steps, no guess, no retry, 0:32: met. D counted two guesses, because the section then gave no command to unpack the bundle on the second machine or to remove the install there. It gives both now.
- M, from the same run: a call 17.0 ms local and 15.2 ms across, each a new `wget`; a 32 MiB stream at 1491 Mbit/s local and 994 Mbit/s across; the agents' VmRSS 26328 kB to 28432 kB on node-1 and 26228 kB to 28068 kB on node-2. Close to D's figures; the local call, 17.0 ms, is above D's 15.2 and 15.6 ms.

`scripts/second-disagree.sh`, on the same machines after 7.2, exit 0, in about 340 s with the bundle's build (315 s in "Build log: X", whose cut was held 66.1 s):

```text
PASS X.1 the node's connection to the control plane cut with the tunnel up: calls across the path go on; the node's session expires and the control plane decides what decision 4 says; the seconds from the cut's end to the node's next session are printed
PASS X.2 the tunnel cut with the control connection up: the node stays in session and reports; calls across fail; what says so, and after how long, is printed
PASS X.3 a declared call removed: the seconds until the caller's node and the callee's node each refuse a new connection, and whether a connection open before stays open and for how long, are printed
PASS X.4 an instance placed again on the other node: the seconds during which each node's peer accepts its address are printed; on neither node is the address on a local interface and in a peer at once; no packet reaches the wrong copy
PASS X.5 a node removed: the seconds until its peer leaves the other node's device and its addresses are refused are printed

second-disagree: X.1 to X.5 passed
```

- **X.1.** Every call from cli to srv answered while the node link was cut (21 of 21). Node-2's session expired 26.3 s after the cut began; R0117 opened on page and cli at 41.0 s, its `then` "it stays on node node-2". Nothing moved. The page through node-1's gateway first failed at 15.6 s and answered 7 of 19, as in "Build log: X", "Found" 2. The cut's end to node-2's next session: 11.1 s (5.2 to 9.6 s before; the bound is 45 s).
- **X.3.** Each node held neither the call nor its address 0.1 s after the apply. A new connection failed. The stream open before stopped: its last line was 0.3 s before the apply's start.
- **X.4 and X.5.** `token remove` and `node remove` took 0.7 s. page and cli moved to node-1 as generation 2 with their addresses. Node-1's peer last allowed both at 0.4 s; cli's address was on a node-1 interface from 1.0 s and page's from 1.5 s; none of 80 samples on node-1 and 85 on node-2 had an address in a peer and on an interface at once. 49 packets reached node-2's copy in the 2 s before the first command and none after `node remove` returned. Node-2's peer left node-1's device at 0.5 s; a device with node-2's old key got no handshake and no connection to srv.
- **The clocks** differed by 1 ms.

### The cut tunnel's lines, on a real kernel

X.2 cut UDP 51820 both ways on the second machine and held the cut 88.6 s, until both agents had said so. Node-2 stayed in session with time left at 9 of 9 reads, page read ready at every read, and every call from cli to srv failed (9 of 9). Each line below is the agent's journal entry, its time on its own machine's clock, word for word:

```text
node-2's agent, 08:03:28.207 UTC, 81.8 s after the cut began:
path: peer node-1 has had no handshake since 2026-12-13T08:00:28Z (180 s, past the bound of 180 s): every call across between this node and node node-1 fails
node-1's agent, 08:03:32.600 UTC, 86.2 s after the cut began:
path: peer node-2 has had no handshake since 2026-12-13T08:00:28Z (184 s, past the bound of 180 s): every call across between this node and node node-2 fails
node-1's agent, 08:03:37.600 UTC, 1.0 s after the cut's end:
path: peer node-2 has a handshake again at 2026-12-13T08:03:36Z, after none since 2026-12-13T08:00:28Z: calls across between this node and node node-2 pass again
node-2's agent, 08:03:38.207 UTC, 1.6 s after the cut's end:
path: peer node-1 has a handshake again at 2026-12-13T08:03:36Z, after none since 2026-12-13T08:00:28Z: calls across between this node and node node-1 pass again
```

- **The bounds held.** "Build log: the cut tunnel's log line" said a cut is said 35 s to 185 s after it begins: 81.8 s and 86.2 s. The handshake was 98 s old when the cut began, so each line came at the agent's first look past 180 s, the two 4.4 s apart, within the 5 s between looks. The ages printed, 180 s and 184 s, are within the 180 s to 190 s that log expected. The lines that the handshake is back came 1.0 s and 1.6 s after the cut's end, under its "about 6 s" and under X.2's bound of 45 s.
- **One line a change, not one a look:** each agent logged one line that the tunnel is cut while it lasted, and one that the handshake is back.
- `wg show nextgen-wg latest-handshakes` read on a real device as `pathParseHandshakes` expects, and the journal's `short-unix` lines (`SECONDS.MICROS HOST nextgen[PID]: MESSAGE`) read as `x2lines` expects. Nothing in `path.go` or `pathnode.go` needed a change.
- Still true, and printed: `nextgen node node-2` read the path `ready`, and no diagnosis opened on cli or srv. Each device's last handshake was 187 s old when the cut ended. A call answered again 0.8 s after the cut's end.
- **Seen again, in second-node.sh's run.** At 5.2, with the second machine switched off, node-1's agent logged at 07:54:10.996 UTC `path: peer node-2 has had no handshake since 2026-12-13T07:51:10Z (180 s, past the bound of 180 s): every call across between this node and node node-2 fails`, and, once node-2 was back at 5.4, at 07:54:15.996 UTC `path: peer node-2 has a handshake again at 2026-12-13T07:54:12Z, after none since 2026-12-13T07:51:10Z: calls across between this node and node node-2 pass again`. 5.5's cut of 60 s, under the bound, logged nothing, as it should.

### The break

The agent's look at its path taken out: the ticker's call to `pathLook` removed from `rulesLoop` in `internal/agent/agent/rules.go`, the bundle built from that tree, and `second-disagree.sh` run whole on the cleaned machines. X.2 alone failed:

```text
  the cut, on B for UDP 51820 to and from A, held 199.9 s (the session's expiry is 30 s): node-2 in session 1.4.3 with time left at 20 of 20 reads; page ready at 20 of 20; cli's calls to srv failed 20 of 20; the page through node-1's gateway answered 0 of 20
  what said so: nothing in 199.9 s: no diagnosis on cli or srv, no line in either agent's log but "no change", and nextgen node node-2 reads path 'ready'
  node-1's agent logged no line that the tunnel is cut in 199.9 s (the bound is 200 s)
  node-2's agent logged no line that the tunnel is cut in 199.9 s (the bound is 200 s)
  lines that the tunnel is cut while it lasted: node-1's agent 0, node-2's 0 (one a change, not one a look); nextgen node node-2 reads path 'ready', since the node's report carries none of it
  node-1's agent logged no line that the handshake is back within 45 s of the cut's end
  node-2's agent logged no line that the handshake is back within 45 s of the cut's end
FAIL X.2 (above)
```

X.1, X.3, X.4 and X.5 passed, with figures close to the run above: in X.1 the session expired at 28.0 s and the next session came 10.0 s after the cut; X.3's 0.2 s each; X.4's removal 0.7 s and X.5's 0.5 s. `rules.go` was put back from its copy and compared byte for byte; `git status` no longer lists it. The pins above, `go test -count=1 ./internal/agent/agent/` and the pre-checks below are of the restored tree.

Also, with `NEXTGEN` unset: `scripts/precheck.sh scripts/second-node.sh` and `scripts/precheck.sh scripts/second-disagree.sh` each printed `PRECHECK PASS (logs removed)` (build, vet, imports, `stage1`, `stage1-symlink`, and the script's own `SKIP` with no machines). `gofmt -l cmd internal` printed nothing. `go test -count=1 ./internal/agent/agent/` passed.

### Found, not fixed here

1. **The line can read "180 s, past the bound of 180 s"** (node-2's above). The age is truncated to whole seconds, and `wg` gives the handshake in whole seconds, so the first look past the bound prints 180 when the age is under 181 s. The line is right, since the age is past the bound, but it reads as if it were not. The brief allows a change to `path.go` only for a line that is missing or wrong because of the device's output or the journal, and this is neither. Smallest fix: round the age up, or print "more than 180 s", in `pathCutLines`.
2. **After the break's longer cut, a call answered 5.0 s after the cut's end,** where the runs with the line took 0.8 s. The devices' last handshake was 298 s old then, against 187 s. Not looked into; it may be WireGuard's own pacing of handshake attempts, one each 5 s (REKEY_TIMEOUT), by inference only.
3. **The documents still say the line has not run on two machines:** `docs/getting-started.md`, the section on a second machine, and the summary in `AGENTS.md`. That section's sentence on the walk names two guesses for commands the section did not then give; it now gives both, and this walk counted none. For the documents pass.

### Limits

- **One run of each,** and one break, on one machine size, one network and one pair of machines, one peer each.
- **Slice U's new order is met only as a first start.** No step of either script changes a running instance's image, so a new execution prepared beside a running one, then handed over, was not run here. Both scripts pass on the tree that has it.
- **X.2 cut both directions of one UDP port,** with the handshake 98 s old when the cut began. A cut that begins just after a handshake, which the bound puts near 185 s, was not run, nor a path that loses some packets or one direction only.
- **The journal persisted across the runs.** X.2 reads from its own cut on; nothing an earlier run logged was counted.
- **The machines were reused, not made again,** for the second script and the break; each passed the script's own check that it was fresh.

### Assumptions, each new: for the owner to overturn

1. **The break runs the whole script with the broken binary in the bundle,** installed by `install` on both cleaned machines (code).
2. **Machines cleaned by 7.2 or by `install remove` count as fresh** for the next script, as each script's own check decides (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0023 or the path's ADR: "A path cut while the node link is up is said by each node's agent in its log, once, 35 s to 185 s after the cut begins, and once when the handshake returns. The control plane does not see it: the node stays in session, its path reads ready, and no diagnosis opens." This replaces the second sentence "Build log: X" gave.
- None for CONTEXT.md.

### Invariants

- On a real kernel, each agent logs one line when a peer in use has had no handshake past 180 s, and one when its handshake returns; with the look taken out, neither is logged (X.2; the break).
- Every invariant of "Build log: D" and "Build log: X" held again on the tree as it stands.

### The feature-table sentence

Release 12's two nodes pass their whole demonstration on two real machines on the tree as it stands, `second-node.sh`'s eighteen lines and `second-disagree.sh`'s five. A tunnel cut while the node link is up is said in each node's agent log, 82 s and 86 s after the cut began, and its return 1 to 2 s after the cut ended. The control plane, `nextgen node` and the page still read ready.

## Build log: the standing install's raise, and the start that refused

Run on `d03c467`, release 12, which the standing install had just taken with its store kept. One builder, in its own worktree; nothing committed. No seed, protocol, schema or code-number change: both pins print `ok`, unmoved.

### What happened on the install

About eleven minutes before the raise, the store's own backup ran under release 11. It took a log snapshot at index 361, which was also the applied index, and compacted the log below it. In the raise the server unit was stopped and started four times in fifteen seconds: once for a cold copy of the store's folder, then by the stand's up and by install. The first three starts read `database check (rebuild): ok` and `last stop: clean`. The third was release 12's first start: it wrote the finalize entry at index 365 and listened, and systemd said Started. 43 ms later systemd stopped it. It printed `stopped` and exited 0.

The fourth start, 20 ms later, read `the last stop was not clean: no clean-stop marker`, rebuilt from the log snapshot, and refused: the snapshot at 361 "was not written by this release's applier". It exited 1, and install failed there. The unit stayed starting for 60 s, the bound of its ExecStartPost. Then systemd started the same binary on the same folder again. That start rebuilt from the same snapshot, applied entries 362 to 366, and ran. The agent took back all 14 running instances, every check of the install passed, and no data was lost. The control plane was away 63 s; the applications served throughout. Three rehearsals of this raise had passed, and none of them took a store backup just before the raise.

### Q1: why a clean stop left no marker

The member writes the clean-stop marker only when the database's write-ahead log is gone after every connection closes. SQLite removes that log when its last connection closes. `Close` closed the reader pool with Go's `database/sql` `DB.Close`, which closes only idle connections. A connection that a read still holds is closed when that read ends, after `Close` has returned. So a stop that came while a read was open found the log still there. `writeCleanMarker` returned an error, and the server threw it away: `defer s.Close()` in `server.go` kept no error, and `stopped` is printed before it runs. The process exited 0 with no marker.

A stop tens of milliseconds after a start lands while the controllers' first passes still read. install.sh's `install` restarted the server before `nextgen authority`, then restarted all its units, the server again, a few commands later. That second restart is the stop 43 ms after Started.

Shown on a test machine with the fix taken out (below): a restart issued as soon as the previous one returned stopped the server 7.5 ms after systemd's Started. It printed `stopped` and exited 0, and the line this change adds said why:

```
nextgen server: the store did not stop cleanly, so its next start rebuilds the database: member: no clean-stop marker: state.db-wal still holds 8272 bytes after close, with 1 reader connections still open
```

### Q2: why one start refused and the next accepted, and which was right

The release test of the stamp depends on `SameRelease`. The store sets it from the cluster version in `state.db`, read before the member opens. The member then judged the snapshot's copy by that flag. That is a fact about the database the rebuild was about to replace, not about the copy.

- The fourth start read cluster version 12 in `state.db`, since the finalize was applied, so `SameRelease` was set. The rebuild removed `state.db` and put the snapshot's copy in its place, at cluster version 11, stamped release 11 at index 361. The copy's stamp had to name release 12, so it refused. The copy stayed in place.
- The fifth start read cluster version 11 from that copy, so `SameRelease` was not set. The same copy passed: its stamp names a release no newer than 12, at the applied index. It applied 362 to 366, the finalize included.

**The acceptance was right; the refusal was too strict.** It was not a safety catch. The stamp guards one thing: that the database was written by the applier of the release that will go on from it, so that state another release's applier wrote, perhaps differently, is not trusted. A downgrade is one case, and a newer release's database another. A snapshot's copy at cluster version 11, stamped by release 11 at its own index, is exactly what every raise starts from. There release 12 opens a database that release 11's applier wrote at cluster version 11, and applies the log after it, the finalize included. The rebuild from the log's start, used when there is no snapshot, does the same with no stamp test at all. That is why the three rehearsals passed: their stores had no log snapshot.

What could differ is how release 12's applier applies the entries after the snapshot that release 11's would have applied. Here there were no such entries. 362, 363, 364 and 366 are the empty entries a leader appends when it is elected, one for each start that got that far (the journal's `log 362..362` to `362..366`). 365 is the finalize, which release 11 never applies. And from release 11's last code commit (`57a2675`) to this tree, `internal/store`, `internal/store/member` and `internal/entry` are unchanged. Only `internal/kinds` changed (the seed, the controllers' declarations, the reads, the release plan), and the finalize carries that.

**The install now running is sound and needs no mending.** Its `state.db` is the snapshot's copy plus the same five entries the first release 12 start applied. The one step worth taking is a store backup under release 12, so that the newest log snapshot is release 12's. The install's hourly backup does that by itself. Until it runs, an unclean stop rebuilds from release 11's snapshot. That is now accepted on every start (below).

### Q3: what else leaves the marker missing after a stop

By the code, besides an open read:

- An error from any step of `Close`: reading the applied index, closing a pool or a file, the fsync of `state.db`, or the marker's write, rename or directory sync. Each now prints the line above.
- A log snapshot under way at the stop (the store's backup). `Close` now waits for it.
- Another process that holds `state.db` open, such as a person's `sqlite3`. The log stays while it is open.
- A stop signal between the store's open, which takes the marker, and the line that began to catch stop signals. That line came after the open and after the restore checks, so a stop there killed the process. The line is now before the open.
- The deliberate exits: admission's `os.Exit(1)` at the commit deadline, a member halt, the crash points of the tests.
- SIGKILL after systemd's 30 s TimeoutStopSec, or any signal the server does not catch.

Each of these is a stop that the next start must treat as not clean, and it now does so from the snapshot as well as from the log's start.

### The fix

- **The same folder gets the same answer.** `internal/store/member/stamp.go`, `snapshotStamp`: a snapshot's copy is judged by its own cluster version, read from the copy. A copy at this release's cluster version, or at none it can read, must carry this release's stamp, as before. A copy at an earlier cluster version predates this release's finalize, so its stamp may name any release from the copy's cluster version up to this one. One below the copy's cluster version is still refused: that release applied a finalize above its own release. The index test is unchanged. An accepted earlier stamp prints one line:

  ```
  member: the log snapshot at 39 is release 11's, at cluster version 11, from before this release's finalize: release 12 goes on from it and applies the log after it, as on a store it brings forward
  ```

- **A clean stop leaves its marker however soon it comes.** `member.go`, `Close`: once `closed` is set, no read begins (`read.go`, `Read` returns `ErrClosed`). `Close` waits for a log snapshot under way, then for the reads already begun to end, up to 5 s, before it closes the pools. The server's reads run under the context a stop cancels, so most end at once. Past 5 s it goes on and writes no marker, and says so.
- **A stop that leaves no marker is said.** `cmd/nextgen/server.go` prints `Close`'s error. The exit status is unchanged. The stop signals are caught from just before the store opens.
- **Restarts in a row**, found and changed:
  - `scripts/home-trial/install.sh`, `install`: it restarted the server, then restarted all of `$UNITS`, the server again, a few commands later. Removed: the second restart now restarts the agent and the gateway only.
  - `install.sh`, `fresh`, when old settings are carried: a restart right after `install`. It now waits for `status` to answer first.
  - `scripts/home-stand.sh`, `up`, when the test identity provider is set (every stand): a restart right after install. It now waits for `status` to answer first.
  - `raise` in `home-stand.sh`: stop, copy, start. `systemctl start` returns only once the server answers, so it is unchanged.
- **The rehearsal gains the case.** In `scripts/raise-rehearsal.sh`, H.1s runs release 11's `backup.sh` just before the raise, so release 11's log snapshot is the newest, at the applied index. H.2s puts a watcher on the machine before up. It follows the server's journal to release 12's finalize line. Then `systemctl start` joins the start under way and returns when systemd says Started, and the watcher restarts the server at once, as install.sh's second restart did. The stop must come under 100 ms after Started. A watcher that followed the journal to systemd's own Started line came 54 to 108 ms after it, so the bound failed once on the fixed tree for the watcher's own slowness. After up, it restarts the server, then again as soon as that returns, five times, with `systemctl reset-failed` before each pair (below). H.2k kills the server with SIGKILL while release 11's snapshot is still the newest. Systemd's next start must rebuild from it and serve.
- Tests: `internal/store/member/stop_test.go`. `Close` with a read open leaves the marker, and a read after `Close` gets `ErrClosed`. `snapshotStamp` gets eight cases.

### The runs

- **The machine,** made for the run and deleted after it: Ubuntu 24.04 amd64, 2 GiB, a second disk of 20 GiB with the volume group `nextgen` on it, and the prerequisites from `scripts/stage4-vm.sh install`, run on the machine itself. The old tree is `git archive 57a2675 experiments/first-build`.
- **The command,** from `experiments/first-build` with `NEXTGEN` unset: `REHEARSAL_SSH="ssh -F CONFIG HOST" REHEARSAL_OLD_TREE=<57a2675's experiments/first-build> bash scripts/raise-rehearsal.sh`.
- **On the laptop,** with `NEXTGEN` unset: gofmt lists nothing; `go test ./internal/store/... ./cmd/nextgen/` passes (of these, only the member package has tests); `bash scripts/stage1.sh` and `bash scripts/stage2.sh` print PASS; `nextgen debug seed --check` prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`, both unmoved; `scripts/precheck.sh scripts/raise-rehearsal.sh` prints `PRECHECK PASS`.
- **The fixed tree, whole,** exit 0 in 145 s, and again in 151 s with the script as it stands, whose only change since is that the restarts' errors come in order (`exec 2>&1`). The new lines of the first, word for word:

  ```
  PASS H.1s the store's backup ran under release 11 just before the raise: its log snapshot at index 39 is the newest on disk (the applied index was 39)
  -- the watcher: restarted, rc 0
  -- restarted twice in a row: five tries
  PASS H.2s the server was stopped 16 ms after its first start under release 12 (systemd's Started to its Stopping), and its next start read "last stop: clean"
  PASS H.2s after five more restarts each straight after a start, since the raise no start refused the store, no stop said the store did not stop cleanly, and the 12 starts after the first under release 12 read "last stop: clean"
     member: rebuilding /var/lib/nextgen/server/state.db: the last stop was not clean: no clean-stop marker
     member: the log snapshot at 39 is release 11's, at cluster version 11, from before this release's finalize: release 12 goes on from it and applies the log after it, as on a store it brings forward
     last stop: not clean: no clean-stop marker
     rebuilt from snapshot 39, and entries 40..56
  PASS H.2k the server killed while release 11's log snapshot at 39 was the newest: its next start rebuilt from that snapshot and the log after it, the finalize entry included; check passes, the count goes on: 4 -> 6, 5 of 5 instances kept their execution and start
  PASS raise-rehearsal: release 11 to 12 under data, after the store's backup, with the server stopped straight after its first start under release 12 and killed while release 11's log snapshot was the newest, then a reboot, an agent restart and a drill, with no manual step, in 145 s
  ```

  Every line of the earlier rehearsal passed as before: H.1, H.1d, H.2 and its five readings, H.3 and its readings, H.3d, H.4 and H.5. In the second run the watcher's stop came 80 ms after Started, and every other line read as above.
- **The fixed tree, the run before those:** every line passed but one. The watcher of that run followed the journal to systemd's Started line and stopped the server 108 ms after it, past the bound, and its next start read `last stop: clean`. The watcher was changed to wait with `systemctl start`, as above.

### The break

The tree with `member.go`, `stamp.go` and `read.go` as they were at `d03c467`, so with neither the snapshot rule nor the wait in `Close`. The new lines in `server.go` and `clean.go` were kept, to see why a stop left no marker. Same machine, same command.

- **With the script as it stands, the rehearsal fails twice with the refusal's line.** At H.2s, one of the back-to-back restarts stopped the server while a read was open. That stop printed the Q1 line, `state.db-wal still holds 8272 bytes after close, with 1 reader connections still open`, and the next start refused:

  ```
  FAIL H.2s after five more restarts each straight after a start, since the raise no start refused the store (it did: member: refusing to start: the log snapshot at 37 was not written by this release's applier (state.db is at applied index 37, but its stamp says release 11 applied through index 37: another release's applier wrote it, and this is release 12); this build does not rebuild from the log below a snapshot), no stop said the store did not stop cleanly (one did: the store did not stop cleanly, so its next start rebuilds the database: member: no clean-stop marker: state.db-wal still holds 8272 bytes after close, with 1 reader connections still open), ...
  ```

  At H.2k the kill gives the same refusal, then the next start accepts the same snapshot, as on the install:

  ```
  member: rebuilding /var/lib/nextgen/server/state.db: the last stop was not clean: no clean-stop marker
  nextgen server: member: refusing to start: the log snapshot at 37 was not written by this release's applier (state.db is at applied index 37, but its stamp says release 11 applied through index 37: another release's applier wrote it, and this is release 12); this build does not rebuild from the log below a snapshot
  member: rebuilding /var/lib/nextgen/server/state.db: the last stop was not clean: no clean-stop marker
  last stop: not clean: no clean-stop marker
  rebuilt from snapshot 37, and entries 38..51
  FAIL H.2k the server killed while release 11's log snapshot at 37 was the newest: its next start rebuilt from that snapshot and the log after it, the finalize entry included, but a start refused: member: refusing to start: the log snapshot at 37 ...
  FAIL raise-rehearsal: 2 failed; the machine is left as it is
  ```

  Every other line passed.
- **The open read at a stop is a race; the kill is not.** In the break's earlier run, H.2k failed with the same refusal and H.2s passed: every stop straight after a start left its marker. Over all the runs with the fix taken out, 26 stops came within 100 ms of systemd's Started, and two left no marker: the one above, 13.3 ms after Started, and one by hand 7.5 ms after it, whose line is under Q1. The others were the watcher at 54 to 79 ms and back-to-back restarts at 5 to 11 ms. So H.2s catches the first fault only sometimes on the stand's five workloads. H.2k fails every time.
- **The unit test fails on the old member:** `Close with a read open: member: no clean-stop marker: state.db-wal still holds 24752 bytes after close, with 1 reader connections still open`.

### Found, not fixed

- **systemd's start limit refuses a start with no word from the server.** Five starts in 10 s is the default. The first form of H.2s, ten restarts in about 2 s, met it: `Start request repeated too quickly`, the unit failed, and the server stayed down until the next step's reboot. The rehearsal now clears the count before each pair of restarts. The raise on the install made four starts in fifteen seconds, under it. A raise with more restarts in a row could meet it, and the control plane would then stay down with no line of its own.
- **A refused start holds the unit starting for 60 s.** ExecStartPost waits for `nextgen.addr` up to 60 s even after the main process has exited. So the control plane was away 63 s and not about 2 s. Making the wait end when the main process is gone would shorten every failed start.
- **The applier does not halt at a finalize above its release.** ADR 0020 says a binary does. `finalize` in `internal/store/apply.go` checks only that the entry starts from the store's cluster version. A release 11 binary would apply a finalize to 12, and refuse the store only at its next start. On one node this needs a person to start the old binary against a raised log.

### Limits

- One run of each on one machine size (2 GiB, amd64), with the stand's five workloads and not the install's fourteen.
- The open read at the stop is a race, hit twice in 26 stops with the fix taken out (above). That the fix closes it rests on the unit test and on the fixed runs' clean stops, 30 within 100 ms of a start in three runs, not on a run that is known to have had a read open at the stop.
- The watcher's stop came 16, 80 and 108 ms after Started in the three fixed runs, by two forms of the watcher. Its own latency can pass the bound of 100 ms with no fault of the product, as it did once.
- Not run: a stop with a read held past 5 s, a log snapshot under way at the stop, or a second process holding `state.db` open.
- The snapshot rule was run only with release 11's copy under release 12. A copy two or more releases older was not run. The rule accepts it, since its stamp names a release from its own cluster version up, as the rebuild from the log's start accepts every release's entries.

### Assumptions, each new: for the owner to overturn

1. **A snapshot's copy at an earlier cluster version is trusted with a stamp from that version up to this release** (design and code). The other way was for release 12's first start to write a log snapshot of its own once the finalize is applied. That would still leave the window between the finalize and the snapshot, and a start refusing its own store in it.
2. **`Close` waits up to 5 s for open reads** (code). TimeoutStopSec is 30 s.
3. **A close that writes no marker prints a line and still exits 0** (code). The next start's rebuild is the recovery, and an exit 1 would only make systemd count a failure.
4. **The stop signals are caught from before the store opens** (code). A stop during the open now waits for the open to finish, then closes.
5. **Two of the three restarts in a row wait for `status` rather than being removed** (code, in the scripts): each follows a change to the server's settings that only a restart applies.

### For the ADRs and `CONTEXT.md`

- ADR 0020, first build: "A rebuild from a log snapshot taken before a release's finalize trusts the earlier release's stamp, from the snapshot's cluster version up to this release, and applies the log after it, the finalize included. That is the same base a raise starts from."
- The "Open" item in ADR 0020 and `docs/design.md` on a start after a store is brought forward and a kill can say this case is settled.
- `CONTEXT.md`: no new term.

## Build log: the check of the start that refused, and its fix

One independent check of the fix in the section above (`c9af06e`), on the laptop, against release 11's and release 12's binaries on loopback. Then one builder, the fix round, on `a8bf889`, whose store packages are `c9af06e`'s, in its own worktree, on the laptop alone; nothing committed. No seed, protocol, schema or code-number change: both pins print `ok`, unmoved.

### The check

| Attack | Verdict |
|---|---|
| 1. Divergence by replay: the entries release 11 applied after its log snapshot, replayed by release 12 from that snapshot | **held**: the same database in all 76 tables; only `store_meta` and `store_stamp` differ. Three comparisons, two histories |
| 2. Stamps the rule must refuse | **narrowed**: each was refused on a first start. Under `--db-check full`, `quick` or `off`, the next start accepted a copy stamped below its own cluster version. The install runs the default, `rebuild`, where three starts gave one answer |
| 3. Kills around the finalize, during the rebuild, with the newer of two snapshots damaged | **held**: one finalize entry before and after; no fall back to an older snapshot; the same refusal twice, files unchanged |
| 4. `Close` with a read held past 5 s | **held**: it waits 5 s, says why it wrote no marker, and the next start rebuilds to the same rows |

What attack 1 rests on. The applier has no gate on cluster version or release: it writes the rows an entry carries, and admission is not run again on a replay. From release 11 to 12 the replay is sound because the applier's code is the same in both releases, not because anything checks it. Nothing pinned it: the rehearsal's kill step checks that the server serves, not that the rebuilt state is the applied one.

The findings, each low:

1. After a refused rebuild, the refused copy stayed as `state.db`. Under `full`, `quick` or `off` the next start read that file directly. It judged its stamp by the rule for `state.db`, whose release test had no floor, and served from it. So one folder got two answers: refused, then served.
2. A copy below cluster version 5 got two different refusals from one folder. The second start wrote before it refused, with P0521.
3. `rebuild` removed the stopped store's `state.db`, `-wal` and `-shm` before it read the copy's stamp. So a refusal had already replaced the stopped store with the refused copy. This is older than `c9af06e`, and it is what let finding 1 happen.
4. An older binary writes into a newer release's folder before it refuses. Release 11, with the database lost, rebuilt from release 12's copy, applied three entries, left a clean-stop marker, then refused with P0506. Older than `c9af06e`.

Also: the lines for a damaged newest snapshot named the file, but did not say the start was refused or what to do. A stop can take 10 s: 5 s of the HTTP server's shutdown, then 5 s of `Close`.

### The fix

- **One place judges a database's stamp, by that database's own cluster version** (finding 1). `internal/store/member/stamp.go`, `stampProblem`. `state.db` at a start and a snapshot's copy before a rebuild now go through the same function. It reads the cluster version from the database it judges. A database at this release's cluster version, or at none it can read, must carry this release's stamp. One at an earlier cluster version may carry a stamp from that version up to this release. The index test is unchanged. Before, the direct path's release test took `SameRelease`, which the store set from the `state.db` it read before the member opened, and no floor; only the snapshot path passed a floor. `snapshotStamp` and `stampCheck` are gone. The member no longer reads `Options.SameRelease`.
- **A copy is judged before anything of the stopped store is removed** (finding 3). `member.go`, `rebuild` calls `judgeSnapshot` first. It opens the snapshot's data file where it lies, read-only and immutable (`sqlite.OpenCopy`), and judges its stamp and, under a page check, its pages. Only then are `state.db`, `-wal`, `-shm` and `-journal` removed and the copy put in place. A refused start leaves the folder as it was.
- **The member's looks before it opens write nothing.** `checkMetaFormat` and `peekDBApplied` opened `state.db` with `mode=ro`. On a database in WAL mode that makes `-wal` and `-shm` when they are missing, and writes `-shm` when they are not. Both now go through `peekOpen`: immutable when there is no `-wal`, or an empty one; read-only through the `-wal` when it has data, where SQLite still writes `-shm`, which holds no data. Found by the script's new hash: on the fixed rule, a refusal of the kept folder changed `state.db-shm`, and of the copied folder `state.db-shm` and `state.db-wal`.
- **Finding 2 falls out of the other two.** The refused copy below 5 is never put in place. Each start rebuilds and refuses the snapshot again, and writes nothing.
- **The lines for a damaged newest snapshot** begin `refusing to start:` and end with what to do. There are three: the snapshot's metadata cannot be read, its data file does not match its size and SHA-256, and, under a page check of a damaged `state.db`, the copy's pages are damaged too. Each ends:

  ```
  restore the store from its backup (nextgen restore --from), and remove nothing in DIR by hand: this build rebuilds only from the newest log snapshot and the log after it, never from an older snapshot
  ```

  After an unclean stop, `nextgen debug release-plan --dir` on a copy of a store whose newest snapshot was damaged three ways, on `a8bf889` and on this tree (the folder as DIR, the hashes shortened):

  ```
  a8bf889:   the store does not open: DIR/snap/0000000000000004.snap: snapshot is damaged
  this tree: the store does not open: member: refusing to start: the newest log snapshot cannot be read: DIR/snap/0000000000000004.snap: snapshot is damaged; restore the store from its backup (nextgen restore --from), and remove nothing in DIR by hand: ...
  a8bf889:   the store does not open: DIR/snap/0000000000000004.data: size 500000 sha256 31998826..., but the snapshot says size 1052672 sha256 4736fc45...
  this tree: the store does not open: member: refusing to start: the newest log snapshot, at 4, is damaged: DIR/snap/0000000000000004.data: size 500000 sha256 31998826..., but the snapshot says size 1052672 sha256 4736fc45...; restore the store from its backup (nextgen restore --from), and remove nothing in DIR by hand: ...
  ```

  The metadata truncated gives the first pair; the data file truncated, or one byte of it changed, the second.
- **Tests:** `stop_test.go`, `TestSnapshotStamp` becomes `TestStampByOwnClusterVersion`: its eight cases, now through `stampProblem`.

### The scripts kept

Both are in `verify/attack/stampcheck/` with a README. They run from `experiments/first-build` with `NEXTGEN` unset, which builds this tree's binary, or set to a binary to test.

- **`second-start.sh`**, the checker's, extended. It makes a store of this release and edits its newest log snapshot's copy to read cluster version one below this release and a stamp two below, which the rule refuses. It writes the copy's new SHA-256 into the snapshot's metadata. Three folders are made from it. `lost` has no `state.db`. `kept` is as the kill left it. `copied` has the refused copy as `state.db`, in WAL mode, as a refused start of `c9af06e` left it. Each is started three times under each of the four checks. Every start must give the answer its case wants. After each refusal every file in the folder but `state.db-shm` must hash as before the first start. With `below5` the copy reads cluster version 4 with no stamp table instead, and only `lost` and `kept` are started (finding 2). The checker's form had the `lost` folder alone and no hash.
- **`replay.sh`** with `dump.py`, the checker's `a1c.sh` cleaned. It builds the earlier release's binary from the earlier release's tree, given as its argument or as `STAMPCHECK_OLD_TREE`, never written into the script. It makes the earlier release's store: a history before a log snapshot, the snapshot, a history after it, and a clean stop. It copies the folder, removes the clean-stop marker, and has this release open the copy as a start does (`nextgen debug release-plan --dir`), so it rebuilds from the earlier release's snapshot and replays the entries after it with this release's applier. Then every table's schema and rows are compared, sorted. Only `store_meta` and `store_stamp` may differ. The checker's form compared a store it had made by hand under release 11.

### The runs

On the laptop, from `experiments/first-build`, with `NEXTGEN` unset, under the laptop's lock for timed runs.

- `gofmt -l internal/store` lists nothing. `go test ./internal/store/...` passes.
- `bash verify/attack/stampcheck/second-start.sh`: twelve lines, each PASS, exit 0 (below).
- `bash verify/attack/stampcheck/second-start.sh below5`: eight lines, each PASS, exit 0 (below).
- `bash scripts/precheck.sh verify/attack/stampcheck/second-start.sh`: build, vet, imports, stage1, stage1 through a symlinked TMPDIR, then the script; `PRECHECK PASS`.
- `bash scripts/stage2.sh`: `PASS`.
- `nextgen debug seed --check` prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`, both unmoved.
- `bash verify/attack/stampcheck/replay.sh OLD_TREE`, with release 11's `experiments/first-build` at `57a2675`, exit 0:

  ```
  the earlier release, at cluster version 11: its log snapshot at 21, then entries 22..93 applied by it after the snapshot, and a clean stop
     member: the log snapshot at 21 is release 11's, at cluster version 11, from before this release's finalize: release 12 goes on from it and applies the log after it, as on a store it brings forward
     applied by the earlier release: store_meta (1, 2, 93, 2, '08012800') store_stamp (1, 11, 93)
     replayed by this release:       store_meta (1, 2, 94, 3, '08012800') store_stamp (1, 12, 94)
     76 tables, 1047 rows; changesets 29, decisions 61, kind revisions 30, failed entries 0
  PASS replay: this release's rebuild from the earlier release's log snapshot at 21, replaying entries 22..93, gives the earlier release's database in every table and every row but store_meta and store_stamp
  ```

  Index 94 is the entry a leader appends when it is elected, written by the start that rebuilt. The attempt before it stopped in `dump.py`, which opened the earlier release's database, in WAL mode with no `-wal` beside it, with `mode=ro`, and SQLite could not open it. `dump.py` now opens it immutable when no `-wal` holds data, as the member's looks do.
- `scripts/raise-rehearsal.sh` is not touched by this change and was not run.

Each finding, what changed, and the command that shows it:

| Finding | What changed | The command that shows it |
|---|---|---|
| 1. The refused copy read directly, with no floor | `stampProblem`, one rule for `state.db` and the copy | `second-start.sh`: `lost` and `copied` under `full`, `quick` and `off` |
| 2. Two refusals below cluster version 5 | Nothing of its own: the copy is never put in place | `second-start.sh below5`: `lost`, and `kept` under `rebuild` |
| 3. The stopped store removed before the copy is judged | `judgeSnapshot` before the removal; `peekOpen` | `second-start.sh`: the hash after every refusal |
| The lines for a damaged newest snapshot | Three lines, each a refusal that says what to do | `nextgen debug release-plan --dir` on a store with its newest snapshot damaged, after an unclean stop |
| The replay pinned from outside | `replay.sh`, `dump.py` | `replay.sh OLD_TREE` |

### Before and after

`second-start.sh`, its lines on `a8bf889` and on the fixed tree, one line for each folder and check. On `a8bf889` the store packages are `c9af06e`'s.

| Folder | Check | `a8bf889` | This tree |
|---|---|---|---|
| lost | rebuild | refused three times; the first refusal left the copy as `state.db` | refused three times, every file as it was |
| lost | full, quick, off | refused, then served twice from the refused copy | refused three times, every file as it was |
| kept | rebuild | refused three times; the first refusal had changed `state.db` and `state.db-wal` | refused three times, every file as it was |
| kept | full, quick, off | served three times | served three times |
| copied | rebuild | refused three times; the first refusal had changed `state.db` | refused three times, every file as it was |
| copied | full, quick, off | served three times from the refused copy | refused three times, every file as it was |
| lost, below5 | each check | refused the snapshot, then twice refused the store below cluster version 5 (P0521) | refused the snapshot three times, every file as it was |
| kept, below5 | rebuild | the same as lost | refused the snapshot three times, every file as it was |
| kept, below5 | full, quick, off | served three times | served three times |

On `a8bf889`, word for word, three of the twelve lines and one of below5's eight:

```
FAIL lost --db-check rebuild: three starts, one answer: refused-the-snapshot, but a refusal changed files in the folder, after start 1: state.db
FAIL lost --db-check full: three starts of the same folder: refused-the-snapshot|serves|serves| want refused-the-snapshot
FAIL copied --db-check off: three starts of the same folder: serves|serves|serves| want refused-the-snapshot
FAIL lost --db-check rebuild: three starts of the same folder: refused-the-snapshot|exited:nextgen server: this store is at cluster version 4, below 5: a build of release 4 from before usage was counted may have written it without charging, ...
```

Exit 1, both. On this tree, the first and last of the twelve, and the first of below5's eight:

```
PASS lost --db-check rebuild: three starts, one answer: refused-the-snapshot, and every file in the folder as it was
PASS copied --db-check off: three starts, one answer: refused-the-snapshot, and every file in the folder as it was
PASS lost --db-check rebuild: three starts, one answer: refused-the-snapshot, and every file in the folder as it was
```

The `kept` folder under `full`, `quick` and `off` serves on both: its own `state.db` passes, so no rebuild asks about the snapshot.

### The break

The tree with one change, in `openDatabase`: after `stampProblem` on the direct path, a stamp at the applied index that names a release no newer than this one, and this one when the store's `SameRelease` is set, is accepted. That is `c9af06e`'s rule for `state.db`, with no floor. Same script:

```
FAIL copied --db-check full: three starts of the same folder: serves|serves|serves| want refused-the-snapshot
FAIL copied --db-check quick: three starts of the same folder: serves|serves|serves| want refused-the-snapshot
FAIL copied --db-check off: three starts of the same folder: serves|serves|serves| want refused-the-snapshot
```

Exit 1; the other nine lines passed. The `lost` folder no longer reaches the direct path, since the refused copy is never put in place, so the break shows where the copy is already `state.db`, as a refused start of `c9af06e` left it. Restored, the script passes (above).

### Listed, not fixed

- **A refusal leaves the folder as it was only on the snapshot's path.** It holds for the stamp and damage refusals of the newest snapshot, the ones the script checks. A refusal that comes after the copy is in place, or after the member has opened `state.db` to write (an applied index past the log's last entry, a term the log does not hold there), can leave files changed. Not run.
- **The clean-stop marker is taken when the store opens, before the member decides anything.** A start that refuses after a clean stop has already removed the marker, so the folder has changed and the next start takes the unclean path. None of the script's folders has a marker. Not run.
- **A `state.db` itself below cluster version 5 is not stamp-checked.** The store keeps no stamp there, the member applies the log, and the server refuses with P0521 at every start, the same answer. Whether it writes first was not checked: `below5` does not start the copied folder.
- **`SameRelease` is still set** in `internal/store/store.go` and named in a comment of `internal/store/stamp.go`, outside this piece. The member's field says it is not read.
- **`store.refuseNewer` opens `state.db` read-only through a `-wal` with data**, which writes `state.db-shm`. The script leaves that file out of its hash.
- **The line for unreadable snapshot metadata is matched by the path prefix of `raftlog`'s error text**, since `raftlog` returns no typed error.
- Not this piece's: an older binary writes into a newer release's folder before it refuses (finding 4); a stop can take 10 s.

### Limits

- Laptop only, loopback, one store shape for `second-start.sh` (three tenants and a log snapshot) and one history for `replay.sh`. No machine, no systemd, no real node.
- `replay.sh` covers the entry kinds its history has. It lacks a failed entry, routes, gateways, certificates, approvals, migrations, secret rolls, backups and a real node agent. It was run once, against release 11's tree at `57a2675`.
- The third damaged-snapshot line, the copy's pages damaged too, was not made to happen: it needs a `state.db` and a snapshot both damaged, under a page check.
- A copy two or more releases older than this release was not run.

### Assumptions, each new: for the owner to overturn

1. **`state.db-shm` is left out of the script's hash** (code). SQLite's shared-memory index of the write-ahead log holds no data, and every read through a `-wal` with data writes it, the store's own look included.
2. **`Options.SameRelease` is kept, not read** (code). Removing it touches `internal/store`, which this piece does not hold.
3. **The damaged-snapshot lines name `nextgen restore --from`** (words), the store's own restore from a backup.
4. **The copy is judged in place, through an immutable read of the snapshot's data file** (code). The other way was to copy it to a side file, judge that, then rename: one more copy of the database on disk, and a file to clean up after a refusal.
5. **The member's looks open `state.db` immutable when no `-wal` holds data** (code). With one that holds data they read through it, which writes `state.db-shm`.
6. **Under `full`, `quick` and `off`, a folder whose own `state.db` passes serves from it even when its snapshot would be refused** (design; the behaviour before, unchanged). The snapshot is judged only when a rebuild needs it.
7. **The break is the direct path's release test with no floor** (code), since with finding 3 mended the lost folder never reaches the direct path. The script gained the copied folder to show it.
8. **Finding 2 is not mended on its own** (code): it falls out of the other two, and `second-start.sh below5` shows it. A `state.db` that is itself below cluster version 5 is listed above.

### For the rewrite

- A refusal leaves what it refuses untouched: judge a replacement before removing what it replaces, and open what is only judged read-only and immutable.
- One place judges a database's stamp, reading every fact it judges from that database, never a flag set from another file.
- A check from outside that a rebuilt state equals the applied one. The applier has no gate on release, so a replay across releases is sound only while the applier's code is unchanged; `replay.sh` is that check for one pair of releases.

### For the ADRs and `CONTEXT.md`

- ADR 0020, first build: "A start judges a database's stamp by that database's own cluster version, whether it is `state.db` or a log snapshot's copy, and judges a copy before it removes anything of the stopped store."
- `CONTEXT.md`: no new term.
