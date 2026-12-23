# The platform's plan

This is the plan for the whole platform in Rust: what runs, what each part may do, the interfaces between them, the budgets, and the slices that build it. A builder reads this page, [FOUNDATION.md](FOUNDATION.md) (the rules of the store and the typed core, which still bind), and the files its slice names.

The design is [docs/design.md](../docs/design.md) with [the ADRs](../docs/adr). The Go build under `experiments/first-build` is the reference for behavior and is frozen. [docs/rewrite-lessons.md](../docs/rewrite-lessons.md) says what it taught. The ADRs hold what this plan decided; where the two differ, one of them is wrong and both are corrected in one commit.

**The aim:** better than Kubernetes, not equal to it. The parts that make it better are the atomic changeset with a plan, history, one writer per object, declared reads, diagnoses that name a cause, isolation by default, and nothing polled. A slice that would weaken one of these to finish stops and says so.

Library facts below were read at crates.io or in the crate's source on 22 December 2026.

## 1. The shape

### Processes

Decided: **several small programs in one bundle, put in place by one command** ([ADR 0032](../docs/adr/0032-each-privilege-is-its-own-program.md)). The design said one binary with two roles.

| Program | Runs as | Privileges | Does | Lives |
|---|---|---|---|---|
| `ngd` | user `nextgen` | None. No capability, no new privileges, its own state folder, no JIT memory. | The store, admission, controllers, the API, the nodes' sessions, sealed secrets, calls to certificate authorities and DNS. | One a control-plane machine |
| `ng-agent` | root | Full. Listens on no network port. | Makes the node match its assignment set: sandboxes, network, volumes, backups. | One a node |
| `ng-super` | root, inside the instance's supervisor cgroup | What starting `runsc` needs, and no additional group. Reads nothing an instance wrote but its output bytes. | Starts one execution, stays the parent of gVisor's processes, keeps its output, writes how it ended. Outlives the agent. | One an execution |
| `ng-fetch` | a user number of its own, one for each fetch at a time, with no name on the node | None. Two modes: `pull` has the network and writes blobs; `build` has no network and turns blobs into one image file. | Everything that reads a registry's or an image author's bytes. | One a pull, then exits |
| `ng-edge gateway` | a user number of its own, with no name on the node | None. The agent starts it, opens its listening sockets and passes them to it. | TLS, routes, sign-in at the gateway, the relay to IPv4-only ports. | One a node with a gateway or a relay. Outlives the agent. |
| `ng-edge resolve` | a user number of its own, with no name on the node | None. The agent starts it, opens its two sockets, port 53 of the node's cluster address, and passes them to it. | Answers instances' name lookups, with addresses for declared names only. | One a node that has an instance. Outlives the agent. |
| `nextgen` | the person, or root for `install`, `join`, `raise`, `remove` | The caller's. | The command line, the evaluator of TypeScript (a child of itself, with no token and an empty environment), install. | One a command |

`ngstore` stays a test tool and is not in the bundle; `ngd store verify|read|rebuild` gives an operator the same on files, for when the API is down.

Adopted as programs: `runsc` with three of its sidecars, `mkfs.erofs` (section 4 has the pins of both), `restic` (all in the bundle, pinned by version and SHA-256), and from the distribution `nft`, LVM, `mkfs.ext4`, util-linux. Later `cloud-hypervisor`. WireGuard is the kernel's.

**Why several.** A root process should not contain an HTTP server, a database, a script engine or an image parser: in Rust a linked crate can run code before `main`, so what is linked is part of the attack surface. A bug in the resolver must not reach a certificate's key. A supervisor for each instance must cost about a megabyte: with one Go binary it cost 22 MiB resident each. **The cost:** seven programs to build, about 60 MiB stripped together against Go's 35.8 MiB for one; a node that is no control-plane machine carries about 25 MiB of ours. gVisor is more than all of it: 68 MiB on arm64 and 72 on amd64 (row b3). All are one release and are raised together. The person still copies one file and runs one command.

**On disk:** `/usr/local/bin/nextgen`, `/usr/local/lib/nextgen/` (the rest), `/etc/nextgen/` (root key, tokens, credential files), `/var/lib/nextgen/{store,secrets,node}`, `/run/nextgen/` (sockets, and a `tmpfs` that is never swapped, `noswap`, for secrets; it has a size, which a `ramfs` cannot). systemd starts two units, `nextgen-server` and `nextgen-agent`, and a drain at shutdown. The agent's unit has `Delegate=yes`, `KillMode=process`, `MemorySwapMax=0`, since it holds secrets, and systemd's own default `KeyringMode=private`, since gVisor's processes keep the session keyring of whoever started the agent. Instances live under `nextgen.slice/i-<id>/`, supervisors beside them under `nextgen.slice/s-<id>/`, which have no swap either, since `runsc run` reads the spec there, the gateway under `edge/`, the resolver under `resolver/` and a fetch under `fetch-<n>/`, so each one's memory is its own cgroup's.

**First machine supported:** Ubuntu 24.04, kernel 6.8, amd64 and arm64, both from the first slice. 26.04 joins in M2 as the upgrade's second system.

### Crates

New crates beside the fourteen in FOUNDATION.md. The allow table in `checks/deps.sh` holds the last column.

| Crate | Owns | Workspace crates it may depend on |
|---|---|---|
| `ng-nodeproto` | The node protocol: types, codec, versions and their pins, the proof's transcript, refusal codes, `Reason`. Also the messages between agent and edge. No I/O. | `ng-model` |
| `ng-apitypes` | The API's requests and answers, used by `ng-api`, the command line and scripts' tools. No I/O. | `ng-model` |
| `ng-crypto` | The only crate that names `rustls`, `tokio-rustls`, `aws-lc-rs`, `rcgen`. The TLS settings of ADR 0018, the authority, pins, key derivation, sealing, signatures. | none |
| `ng-control` | The controller runtime: declared reads, triggers, due times, budgets, the shells around `ng-decide`'s functions, nodes' observations in memory. | `ng-model`, `ng-storeapi`, `ng-kinds`, `ng-admission`, `ng-decide`, `ng-nodeproto` |
| `ng-session` | The control plane's end of the node link; builds a node's assignment set; turns reports into observations and ends into decisions. | `ng-model`, `ng-kinds`, `ng-control`, `ng-secrets`, `ng-nodeproto`, `ng-crypto`, `ng-apitypes` |
| `ng-secrets` | Sealed values, their versions, generate and rotate. Values leave it only inside a node's session. | `ng-model`, `ng-kinds`, `ng-control`, `ng-crypto`, `ng-apitypes` |
| `ng-outside` | Steps with outside systems: ACME, DNS records, identity providers' metadata, sign-in. | `ng-model`, `ng-kinds`, `ng-control`, `ng-decide`, `ng-secrets`, `ng-crypto`, `ng-apitypes` |
| `ng-view` | What a person reads: views, explain, problems, what-if. Words are made here and nowhere else. | `ng-model`, `ng-kinds`, `ng-authz`, `ng-control`, `ng-decide`, `ng-nodeproto`, `ng-apitypes` |
| `ng-agent` | The program: the link, the reconcile loop, the sockets for the edge. | `ng-model`, `ng-nodeproto`, `ng-crypto`, `ng-sandbox`, `ng-nodenet`, `ng-volume` |
| `ng-sandbox` | One execution: OCI spec, `runsc`, cgroup, user range, records, output files. | `ng-model`, `ng-nodeproto` |
| `ng-nodenet` | Links, addresses, nftables, WireGuard, the relay's and resolver's rules. | `ng-model`, `ng-nodeproto` |
| `ng-volume` | LVM volumes, labels, mounts, snapshots, freeze, `restic`. | `ng-model`, `ng-nodeproto` |
| `ng-super` | The program. Standard library and `rustix` only. | none |
| `ng-fetch` | The program. | `ng-model`, `ng-nodeproto`, `ng-crypto` |
| `ng-edge` | The program, both roles. | `ng-model`, `ng-nodeproto`, `ng-crypto` |
| `ng-author` | TypeScript to a changeset, and the declarations an editor reads. | `ng-apitypes` |
| `ng-install` | Install, join, raise, remove: check everything, then change. | `ng-apitypes`, `ng-crypto`, `ng-nodeproto` for the join file |
| `ng-cli` | The program `nextgen`. | `ng-apitypes`, `ng-crypto`, `ng-author`, `ng-install` |
| `ng-fakenode` | A node with no machine under it, for tests of the control plane. Never in the bundle. | `ng-model`, `ng-nodeproto`, `ng-crypto` |

**Bans, checked on the whole dependency tree and not only direct edges** (`cargo tree`, in `checks/deps.sh`): the tree of `ng-agent` holds no `axum`, `hyper`, `openraft`, `rusqlite`, `oci-client`, `hickory-*`, `rquickjs`, `swc_*`, `tar`, and no `tokio`: the agent is one thread that owns the link, one worker for each instance, and `poll` on file descriptors, so `ng-crypto` keeps its async half behind a feature, and shipped programs are built one package at a time, since a workspace build joins features. The tree of `ng-super` is `rustix` and what it needs. `checks/root-crates.txt` lists every external crate in those two trees with its version, and the gate fails when the list and the tree differ: a new crate that runs as root is a line in a diff. Only `ng-fetch` names `oci-client` and `tar`; only `ng-edge` names `hickory-proto`, until `ng-outside` writes DNS records; only `ng-outside` names `instant-acme`; only `ng-author` names `rquickjs` and `swc_ts_fast_strip`. `unsafe` stays forbidden outside `ng-seglog` and `ng-sqlstate`.

**Existing crates that change:** `ng-model` (a decision's body gains `controller` and `trigger`), `ng-kinds` and the seed (kinds level with release 13, then the fields below), `ng-admission` (finalize, a decision's read set, node capacity, old-shape input), `ng-authz` (the closed channel, section 4), `ng-api` (areas), `ng-decide` (functions), `ng-server` (wiring, TLS). `ng-storeapi`, `ng-seglog` and `ng-member` do not change before M3, but for `term()` in the first and the last (W1).

`ng-api` keeps its ban on store crates. It parses, finds the caller, and calls one plain function of the crate that owns the area (`ng_secrets::set(ctx, caller, req)`). The new crates it calls return `ng-apitypes` values and never a `Reader`.

### Interfaces typed in before their bodies

A short **seam slice** before each wave types in, from this page, the kinds, protocol items, API types, routes and function signatures the wave needs. A signature with no body answers "declared, not built" (P0525). One builder does it at medium, and the architect reads it before the wave starts. Builders then fill in crates that no other builder touches. `ng-nodeproto`, `ng-apitypes`, `ng-crypto`, `ng-api`, `ng-server`, the seed, the root `Cargo.toml` and `checks/deps.sh` change only in a seam slice, or by a line a hand-back asks for and the supervisor adds at the merge.

```rust
// ng-nodeproto. A reason is a code with its figures. The control plane makes the words.
pub enum Reason {
    ImageNotFound, ImageAuth, ImageUnreachable, ImageDigest { want: Hash, got: Hash }, ImageForm { what: ImageForm },
    NoRoom { of: Room, need: u64, free: u64 },          // Room: Memory, VolumeGroup, Disk
    UserRange { uid: u32 }, UserUnknown,                // see section 4: refused beside a volume or a secret file; a name the image does not hold
    VolumeMissing { volume: Id }, VolumeForeign { volume: Id }, SecretMissing { secret: Id, version: u64 },
    FileDigest { path: String }, PathToPeer { node: Id }, Tool { tool: Tool, exit: i32 }, Internal,
}
/// What a tool printed, at most 512 bytes. Shown to a person and never read by code: it has no
/// PartialEq and no accessor but Display, so a match on it does not compile.
pub struct Detail(String);
pub struct Fault { pub reason: Reason, pub detail: Option<Detail> }

// ng-sandbox, ng-nodenet, ng-volume: plain blocking calls, each safe to repeat. The agent calls them
// from one worker for each instance. After an agent restart `found` is what is on the machine.
pub fn start(e: &Execution, d: &Dirs) -> Result<Started, Fault>;    // Execution: image file, argv, env, user, limits, mounts, netns
pub fn stop(id: ExecId, grace: Duration, d: &Dirs) -> Result<(), Fault>;
pub fn ended(id: ExecId, d: &Dirs) -> Result<Option<EndRecord>, Fault>;   // from the supervisor's file
pub fn forget(id: ExecId, d: &Dirs) -> Result<(), Fault>;           // the record, by rule 2 of section 3; not its output
pub fn found(d: &Dirs) -> Result<Vec<Found>, Fault>;                // each with its user range, which no other may take
pub fn apply(want: &NetPlan) -> Result<NetState, Fault>;            // the node's whole network, in one nftables transaction
pub fn ensure(v: &VolumeItem) -> Result<Mounted, Fault>;

// ng-control. A function in ng-decide answers; the shell reads for it, writes for it and keeps its due time.
// The declaration is the store's object of the kind `controller` (ng-kinds), and no second one in code.
pub trait Controller: Send + Sync {
    fn name(&self) -> &'static str;                                 // of its declaration: acts on, reads, observes, writes, due times, budget
    fn decide(&self, view: &View<'_>, now: Now) -> Answer;          // Nothing(why) | Wait(until, why) | Write(Decision)
}
// The view holds the fields the declaration reads and the observations it observes, of the object and of what its
// reads lead to, and nothing else. A wait names what ends it, one of five: a time, a node heard or no longer, a set
// that a node has applied, a row, or room of a size.
// The crate that holds a controller hands it to the runtime, which knows none by name.
```

### Refused

containerd, CNI plugins and Kubernetes' interfaces between them; a proxy in each instance; eBPF before M5; gRPC and protobuf (strict JSON in frames is readable in a log, and the frames are small); a message bus; a plug-in system; a second database; a metrics stack of our own; `pingora` (an edge proxy's framework, where `hyper` with 130 lines passed the same 17 checks in [the proxy spike](../docs/research/spike-rust-proxy.md)); `openidconnect` 4.1.0 (it brings a second set of crypto crates beside `aws-lc-rs`, `rsa` among them); an async trait layer over the node's tools; a web console in M1; a workflow engine; configuration of what can be decided.

## 2. Trust boundaries and threats

Who may attack, what holds, what shows it. "Pass" is an independent security check by someone who did not build it.

| # | The attacker has | Must not get | What holds the line | Shown by |
|---|---|---|---|---|
| T1 | The network beside a machine | Anything but public routes | Ports 443 and 80 on the gateway's address, 7643 for the API and nodes, nothing else. TLS 1.3 with the one internal key exchange; the server pinned by the cluster authority's key; a token on every request; one not-found answer. | `scripts/tls.sh` connects to every endpoint with each other group, suite and version and must be refused; a port scan in `scripts/one-machine.sh` |
| T2 | An image, a registry or a mirror | The node; another image's cache entry | `ng-fetch` holds no privilege; every blob is hashed against the declared digest's chain before it is read; **no path from an image is ever created on the node**: layers are merged as a stream into one EROFS file, which only the sandbox's own kernel reads. A taken `build` can at worst write a hostile file, and gVisor's kernel meets it inside the sandbox. | A corpus of hostile layers and manifests; a fuzz target for the merge; pass P1, with damaged EROFS files given to the pinned `runsc`, which A5 did not try |
| T3 | Code in an instance | The node, a neighbor, an undeclared network | gVisor; a user range of its own, so uid 0 inside is an unprivileged number outside, for the application and for gVisor's own processes; no capability on the node; `runsc`'s seccomp filter; one cgroup with memory, CPU, process and swap limits; a filesystem of its own, of a fixed size, for all it writes outside volumes; its own network namespace, a source check, calls and destinations allowed by declaration. | `scripts/node/isolate.sh` runs the attempts from inside; pass P1 for the sandbox, P2 for the network |
| T4 | A tenant's token | Another tenant's objects, names, values, figures; more than its quotas | The read proof (FOUNDATION.md); writes judged inside the turn; quotas and write budgets; per-tenant readers; CPU shares by tenant; words made in one crate from what the caller may read. | Contract cases, `scripts/boundary.sh`; pass P2, again in M2 |
| T5 | A person's or an agent's token | Use after its end; more than its line | Expiry on every line, 90 days at most by default; a browser's sign-in ends with the token; an agent is bounded by its own line and its person's; no token can write a token. | Contract cases; pass P3 |
| T6 | A node's join file or its key | Another node's work | The file enrolls one key once, before its time. The key never leaves the node and signs the TLS connection it is used on. A node is sent only what is placed on it, and only its own instances' reports count, in its current session. `node remove` locks it out: it ends the node's session, facts and key, and until it is built a joined node's delete is refused (P0525). | `scripts/stolen-node.sh`: a copied file, a copied key, a report for another node's instance; pass P4 |
| T7 | Root on one node | Anything not placed there | What is placed there is lost: its secrets, volumes, gateway keys and image cache. **Stated, not prevented.** No protocol message names a path, a command or a user on a node, so a node cannot be used to reach another through the control plane. Peers accept from it only its own instances' addresses. | T6's script; M3's pass on the path between nodes |
| T8 | The gateway process | The node; keys of other gateways | No capability; its sockets are given; a system-call filter; it holds the keys of its own routes only; its socket to the agent carries typed messages and accepts none that changes the node. | Pass P3 |
| T9 | `ngd` | A shell on a node | It can place any sandboxed workload and read every secret: **losing `ngd` loses the cluster's applications.** It cannot run anything on a node outside a sandbox, for T7's reason. | Review of `ng-nodeproto` at every version |
| T10 | The backup target | Contents; a restore of its own making | `restic` encrypts under a key derived from the root key; the store's backup has a keyed manifest. The writer's credential cannot delete. The target can lose or withhold backups, and the control plane compares its record with the target's list each day (M2). | M2's scripts and pass |
| T11 | A crate, a tool or the build | Root on machines | Exact pins and `Cargo.lock`; `cargo-deny` 0.22.3 for advisories, licenses and sources; the root programs' short crate list (above); adopted programs by SHA-256; actions pinned by commit; builds on hosted runners with no secret; the crate list embedded by `cargo-auditable` 0.7.8. Signed bundles in M2. | The gate; a changed byte in the bundle refuses the install |
| T12 | A machine's disk | Secrets at rest | Nothing in M1: the root key is a file only root reads, on the same disk. Stated on the first page. Sealing it to a TPM is M5's. | Not shown |

A side channel between tenants on one node (cache, disk rate, timing) is not closed. The design says so and offers a machine of its own.

## 3. The node protocol

Decided: **designed again, with Go's meaning and none of its bytes** ([ADR 0033](../docs/adr/0033-the-node-link.md)). Nothing speaks Go's protocol that will be kept: its standing install and its nodes are replaced. Version 17 still carries the shapes of versions 10 to 16, puts at most one execution of an instance in a report, sends words where the control plane needs figures, and must fit a node's whole set in one frame. What survives is what the lessons say to keep: one schema for both ends, numbered versions with pins, sessions ordered by the store, evidence that counts only from the current session and generation, sent state rather than events.

**The connection.** The agent dials the control plane on the API's port, TLS 1.3, protocol name `ng-node/1`. There is no HTTP parser between a node and its session. The control plane's certificate is checked against the pinned authority: `sha384:` and the hex of the SHA-384 of its public key (the DER `SubjectPublicKeyInfo`), carried by a join file and every credential file. `ngd` has one listener, TLS on loopback too, and hands a connection to `ng-api` or `ng-session` by that name. The plain listener the contract cases use today becomes a feature of test builds. A second name, `ng-bulk/1`, opens a separate connection for file contents and output, so nothing large delays the link; its first frame carries the session's number and an HMAC-SHA-384, under the `bulk_key` of the `Welcome`, of its own exporter.

**Frames.** `length u32 | JSON`, at most 1 MiB, unknown fields refused. In `ng-bulk/1`, one request frame and then raw bytes with a length and a SHA-256.

**The proof.** The node signs, with its P-384 key, `"nextgen node 1" | exporter (32 bytes, RFC 9266) | hello without the proof`. The enrollment token goes only in the first hello, after the server's pin has been checked, and binds the key.

**The types** are `ng-nodeproto`'s `v1`, written out in `pins/node-1.txt`; this page does not repeat them. What to know before reading them:

- `Hello { body, proof }`: the proof signs the very bytes of `body`. A hello is at most 16 KiB and says who the node is and its facts, not what it runs. The answer is `Opening`, a `Welcome` or a `Refusal`, a type of its own, so nothing else can come first.
- The first frame after a `Welcome` is a whole `Report`. Nothing is decided for the node before it.
- `SetBegin { version, from }`: `from` is the version changed, or none for a whole set. The first set of a session is whole. A node whose version is not `from` closes the connection and gets a whole one.
- `Put(Item)` and `Drop(ItemId)`. A route and a signed-in browser are items of their own, so no item grows with the cluster. An `ItemId` says its kind.
- An execution's `Phase` holds what is true in that phase and no other. `Ended` is one of them.
- `Ends` holds at most 100, oldest first, and at most 100 are out at once. One that is not stored yet holds up no other.

**The rules.**

1. **A set is applied whole.** Items between `SetBegin` and `SetEnd` are kept aside; the node acts when the digest over every item's name and the SHA-256 of its JSON matches. A set has no size limit. An item has one, a frame, so what would not fit is refused when it is written: a workload's `command` and `env` above 256 KiB together, counted as JSON (A4), more than 256 of its ports, calls, destinations or secrets, 64 of its files or mounts, 8 of its scratch folders or 4,096 variables (W1), a secret version above 256 KiB (B8). Nothing accepted is ever withheld for room. An item that cannot be made is left out and told; it never ends the set or the session.
2. **An end is repeated until it is stored.** The supervisor's record is synced to the node's disk before the process starts, and its end is sent until `EndsStored` names it, which the control plane sends after the decision that holds it has committed, or at once when there is nothing left to hold it. An exit is never lost to a restart of either side. The control plane stores an end before it decides what follows: an end waits for no room and no revision. **The record goes when its end is stored and the node's set no longer asks for that instance at that generation.** Until then the execution is reported as `Ended`. So an instance the node does not list has not run there, and a job that ended is not started again by an agent that restarts between the two. A node keeps the newest 20 ends of an instance; each end says how many before it were not kept, so a loss is told once, beside the instance it is of.
3. **More than one execution of an instance.** Each start is an `ExecId`. An upgrade can pull and start the next while the old one answers. A node that has had no session for 30 s starts again what ends, at the same generation, after the same backoff, and never a job that ended with 0. The control plane records such an end and makes no new generation while a later execution of that generation is there.
4. **Reports are state.** Sent when something changed, or when a set was applied, since a delete waits for the version a report names; at most five a second, and answered by nothing. A report is one frame, which by estimate holds the state of about 4,500 executions, more than a node is asked to run. A ping every 10 s; a session expires 30 s after the last word, on the running clock (ADR 0028). A session's number is the recovery generation, the store's term and a counter, so a new session writes nothing: `node_session` is written when the incarnation, the key, the boot or the release changed.
5. **What a node enforces, it publishes.** A mesh key, an isolation class, a volume group: each a fact with a value. No capability number.
6. **What a controller decides by is stored.** `Facts` become a `node_facts` decision when they change in kind, or in size by more than 5%. A controller that needs a node's protocol or free room reads that object, as a declared read, and not the session.
7. **No message names a path, a command or a user of the node.**

**The door** (B1). Whoever has proved nothing costs little and shuts no one out: 32 handshakes at once from one address, 64 unproven nodes at once with 10 s and 16 KiB for a hello, 10 s for the head of an API request, 75 s for an API connection that says nothing. `skeleton.sh` opens 2,000 silent connections of each sort, and the node and a person are still served.

**How it evolves.** Each version is a module that is frozen when a release ships it. A macro writes each version's description (every message, field and type, the proof's context, the refusal and reason codes) to `pins/node-1.txt`, and the gate compares it and its hash. A control plane speaks its own release's version and the one before; a node one release behind joins. A hello names the one version it is written in. A control plane that does not speak it answers with those it speaks, in a form that is the same in every version, and the node tries again with the newest it shares. A new field is a new version. Recorded frames of each shipped version stay in `golden/` and are decoded by every later gate. The description, its hash and the frames can be written again in one commit, so from the first release on the gate also compares a shipped version's files with that release's tag (C6).

**How the store evolves without a fresh one** ([ADR 0020](../docs/adr/0020-upgrades-expand-finalize-contract.md)). From the first release that is installed anywhere, every later one carries its store.

- The seed states every field's identity, so a new store and a carried one agree.
- A newer release brings its kinds and controllers' declarations in one `Finalize` entry, all or nothing. It judges the store on a read-only copy first, and a refusal writes nothing.
- A release halts before an entry it cannot read, during a rebuild too, before it writes a marker (already in the log's payload header; the snapshot's stamp is judged the same way).
- Tables derived from entries carry a version and are rebuilt when it is older.
- `golden/store-N/` holds a small store of each shipped release. Every later gate opens a copy, finalizes it, rebuilds it from the log, and compares the digests.

## 4. What was left open, decided

| Question | Decision | Cost | ADR |
|---|---|---|---|
| **Images that declare root** | They run as published. Every sandbox gets a range of 65,536 user numbers of its own on the node, from 1,000,000,000 up; uid 0 inside is the first of them. `runsc` starts both its processes in that user namespace, so an escape from any image lands as an unprivileged number, where in the Go build gVisor's kernel process ran as the node's root for every image. Nine capabilities, inside only: chown, dac_override, fowner, fsetid, kill, setgid, setuid, setpcap, net_bind_service. The Whole machine class still refuses uid 0. | A workload whose start user is above 65,535 is refused (R0109) if it has a volume or a secret file, and runs otherwise. A process that changes to such a number later gets `Invalid argument` from the volume, with no diagnosis. About 50,000 ranges a node. `runsc` maps each volume by its mount's `uidMappings`, so numbers on disk are the image's own. The plan says "as root inside its sandbox". | 0013 |
| **A writable `/run`** | An image's own `/run` is writable, as every path is, in the instance's overlay. Nothing is mounted over it by itself, since images ship folders there that a database needs. A workload that sets another `user` may declare `scratch: ["/run"]`: empty memory-backed folders owned by its user, inside its memory limit. `/tmp` is the exception: where an image's is empty, gVisor mounts memory there with no size, so we declare it with one. Each such folder has a quarter of the instance's memory. | One more field; a person must know the image wants it. The diagnosis for a start that ends at once names it. A `/tmp` that fills returns an error, where without a size it ended the instance. | 0013 |
| **How an image reaches a sandbox** | One EROFS file for each image, made by `ng-fetch build` with the bundle's `mkfs.erofs` and read by gVisor's own EROFS, by annotation (`dev.gvisor.spec.rootfs.type`). One image gives one file, byte for byte (rule 10 below). Blobs are deleted after the file is made; the manifest chain is kept. Writes go to an overlay with a size limit, on a filesystem of the execution's own. | Not compressed, since gVisor reads no compressed EROFS: a Postgres image of 113 MiB in blobs takes 303 MB. No extended attributes, so file capabilities in an image are lost. An unpacked root in a range also works, is no faster, and stays the way back. | 0013 |
| **What bounds the overlay on the node** | gVisor keeps the overlay's limit itself, so a taken gVisor process could write past it. Each execution's root folder and `runsc`'s log are therefore on an ext4 filesystem of their own, in a file whose blocks are reserved when it is made (`mkfs.ext4 -E nodiscard`: without it, the blocks go back at once). The overlay is 256 MiB unless the workload declares `root_size`; the file is an eighth larger, so the application meets gVisor's limit first. The file counts against the node's disk (`NoRoom`, `Disk`). | The space is taken whether it is used or not: 7.3 GiB for 26 instances. 8 to 36 ms a start on arm64 and 94 on amd64, a loop device each, and one more field. Refused: one filesystem for all overlays, where one taken instance starves the rest; project quotas, since they cannot be turned on for a mounted root filesystem and Ubuntu's base kernel package has no quota module; a check by the agent, which acts after the disk is full. | 0013 |
| **How gVisor reaches a volume** | Directly (`directfs`), and every other mount through its gofer. `initdb` on a volume took 1.8 times as long through the gofer, on both machines. | The system-call filter of an instance with a volume lets gVisor's kernel open and write files. What it can reach is that volume, mapped, `nosuid,nodev`, on a device of its own. An instance with no volume has the narrow filter. | 0013 |
| **IPv4-only listeners** | A port may say `ipv4: true`. The edge then relays TCP from the instance's address to the port over the node's own IPv4 link, once the node's rules have let the caller through. The port is ready when the application answers on IPv4. It is never turned on by itself: every caller then looks like the node, and an application that trusts a sign-in header by its sender would trust all of them. The plan warns when the workload also has a signed-in route. R0110 stays, and prints the line to add. | Callers' addresses are lost for that port. A user-space hop on the callee's node. One caller has 250 connections of the node's 2,000, and begins 200 a second. UDP comes with M4. | 0023 |
| **Tenant channel: whether a root object exists** | Closed. A plan answers a reference that leaves the caller's tenants with one line, the same bytes whether the name is missing, exists or is not offered: "resolves if it exists and is offered to you". After the commit the view says "waiting or withheld". | A person's typing mistake in such a name gets the vaguer line. The parent sees the real one. | 0022 |
| **Tenant channel: a quota above the line** | Not there for a tenant with a memory quota of its own: it counts against its parent as a whole, so the parent's limit never refuses its members (built, Q0202). A tenant with none draws on its parent's and can find what is left by bisecting. A quota of tenants works the same way (Q0204), and without one the store's room for tenants can be found so too. The plan that makes such a tenant warns of it, and a refusal gives the parent's figures only to a token that reads the parent. | Stated and not closed. The way to close it is to give the tenant a quota. | 0022 |
| **Tenant channel: the cluster-wide index** | Kept and stated. Indexes say how much the whole cluster writes, and so does the time a commit takes. | Hiding it would make a read point a sealed token in every answer and script. | 0022 |
| **Case 86, input in an older shape** | Built, as the ADR says. Input that does not fit the current shape is tried against the shapes the kind accepts, newest first, and converted by the migration's stored steps, with a warning. A kind accepts one shape back unless it says otherwise. The object records the kind revision it was written in. | One more check, on the path that would refuse. Input that fits the current shape is never converted, so a meaning that changed under the same shape is not caught. | 0002 |
| **Evidence kept only in memory** | Stays in memory. What must survive is made durable where it arises: ends are repeated until stored, facts a controller decides by are decisions (section 3), and nothing is decided for a node until it has reported since the control plane started, or its grace has run out. | For up to one report after a start, a view says "not heard since the control plane started". | 0003, 0028 |
| **Defaults filled at the write** | Still filled, and the object keeps the list of fields that were (field identity 0, which the store treats as any other value). A put that leaves out a field keeps the value the object has if that value was a default. A release may change a default: new objects get it, old ones keep theirs until someone writes the field. | One file applied before and after such a release can give two results. The view marks each defaulted field and its release's default today. | 0002 |
| **Reasons as words** | `Reason`, above: a code and figures. `ng-view` makes every sentence. A tool's own words travel beside it as `Detail`, which code cannot read. A diagnosis's facts are the reason's figures. | A new kind of failure on a node is a new protocol version; until then it is `Internal` with its detail. | 0017 |
| **Placement with no capacity** | Built in A4 and B7a. A node may be given what it reports less what it keeps: its memory, less 512 MiB for the system, less a stated share for our own programs; each instance is charged its declared memory and 32 MiB. Admission refuses a placement that would pass it, as stale (D0101), so two decisions cannot both take the last room. With no node that fits, the workload waits with R0120, which says what it needs and not what is free. A node object's `memory_overcommit`, from 1.0 to 2.0, is a person's choice and the plan shows it. | A machine holds fewer declared services: 26 that declared 11.3 GiB and used 4.4 GiB fitted on 8 GiB in Go, and need `memory_overcommit: 1.7` here or truer declarations. The view prints peak against declared. | 0014 |
| **Backup thinning** | Default for a set: every hour for 48, one a day for 14, one a week for 8. Done on the target's machine by a timer with a credential no node holds. Never the newest good backup, never part of a set. The control plane marks what is gone after its daily comparison. | The target needs our program on it, or its own rule. A target that is only a bucket is not thinned in M2. | 0006 |
| **Copies set aside** | Each has an end: 7 days, or sooner when the group has under 10% free, oldest first, never the only copy of a volume whose restore has not finished. | After it, an undo is gone. The plan and the view print the time. | 0006 |
| **TypeScript from Rust** | `swc_ts_fast_strip` 62.0.0 (Apache-2.0, 20 December 2026) in strip-only mode, which replaces types by blanks, so a line and column in an error or a declaration are the file's own and no source map exists. QuickJS through `rquickjs` 0.15.0 (MIT, 27 November 2026), with its memory limit and its interrupt counter as a limit in steps. In a child process with an empty environment. | No `enum`, `namespace` or parameter properties. 132 crates in the command line's tree, none in a program on a node or in `ngd`. QuickJS is C. | 0016 |
| **DNS and ACME** | `instant-acme` 0.8.6 (Apache-2.0, 3 December 2026): DNS-01, renewal information, account import. DNS writes by hand over two providers' interfaces: RFC 2136 with TSIG by `hickory-proto` 0.26.4 (24 November 2026), and Cloudflare's API. The node's resolver parses with the same crate. | Every other DNS provider is a module to write, or a delegated zone that takes RFC 2136. | 0026 |
| **TLS and crypto** | `rustls` 0.23.49 with `aws-lc-rs` 1.20.0, set to one key exchange, `SECP384R1MLKEM1024`, and one suite, `TLS13_AES_256_GCM_SHA384`, for everything internal. Both are fields of its provider, read in its source. So ADR 0018's exception for AES-128 between internal endpoints **goes**. Public clients at the gateway get the common groups, and TLS 1.2. `rcgen` 0.14.12 issues P-384 certificates with name constraints marked critical. `aws-lc-rs` also does key derivation, sealing and signatures. | A C library in every program that speaks TLS. `rustls` 0.24 will be a slice of its own. The ML-DSA support in these crates exists and is not used yet. | 0018 |
| **HTTP** | `hyper` 1.13.1 at the edge, for calls out and in `ngd`'s listener, which limits each connection; `axum` 0.8.9 in `ng-api`, whose router `ng-server` serves. `oci-client` 0.20.0 only in `ng-fetch`, where its 145 crates run with no privilege. | The gateway's safe defaults are ours to write: the spike's two misses (two `Host` lines, a header over 64 KiB) are B4's first checks. | 0026 |
| **What confines the edge, and its memory** | `seccompiler` 0.5.0, with `libc` 0.2.191 for the calls' numbers: the program puts its own system-call filter on every thread it has. `tikv-jemallocator` 0.8.0, with its background thread, as the edge's allocator. | jemalloc is C, in the program that faces the internet. The C library's allocator kept 298 MiB a minute after 10,000 connections closed, jemalloc 39 MiB, and `mimalloc` 0.1.52 kept 181 MiB (B4, one run each on arm64). | 0026, 0032 |
| **Token signatures** | `jsonwebtoken` 12.0.0 on its `aws_lc_rs` feature; the sign-in flow by hand over it. | About 400 lines that a library would give. | 0025 |
| **Store: the open decisions of the foundation** | Generic tables; a rebuild after every unclean stop; halt on any error outside the verdicts; a base on every entry; strict JSON; two snapshots; one proposal at a time. All stand. | As FOUNDATION.md states. The one to revisit is the last, if B14 shows the apply budget missed. | 0009 |

The language itself is [ADR 0031](../docs/adr/0031-the-platform-is-written-in-rust.md).

### How an execution is started

A5 ran the sandbox of this section on amd64 and arm64. Its [README](../experiments/x8-sandbox-root/README.md) has the whole OCI spec, the flags and the runs; `spec.py` and `super.py` there are the model for `ng-sandbox` and `ng-super`. These rules bind B1, B2 and B5. Each comes from a run there, or is marked.

1. **No additional group.** `ng-super` calls `setgroups([])` before it starts `runsc`. gVisor's processes keep their starter's groups and cannot drop them: started with group 0, root inside read a node file of mode 0640.
2. **`--directfs` stays at its default, on.** Turned off by the flag, gVisor's kernel runs as uid 65534, the same for every instance. It is turned off by annotation, `dev.gvisor.spec.mount.NAME.directfs: "off"`, on each mount that is not a volume.
3. **`run --detach`, with `ng-super` as child subreaper, and without the sidecar `runsc-fd-parking`.** Otherwise a root process of gVisor stays beside each instance. `ng-super` reaps the process in the pid file; its exit status is the application's.
4. **At least one mount goes through the gofer.** `/etc/hosts` is always there and does it. With none, a start with the overlay on disk fails.
5. **A raw volume is mounted `nosuid,nodev`, beneath a folder of mode 0700.** Root inside can leave a set-user program on a volume, and the node would run it as its own root.
6. **A new cgroup for each execution, with our limits written before the start**: `memory.max`, `memory.swap.max`, `memory.oom.group`, `pids.max`, and the CPU's (not tried there). `runsc` writes no memory limit into a cgroup that exists. Never start again in one after `cgroup.kill`: the kernel kills what is cloned into it.
7. **Output through a pipe, or a file opened to append.** On one plain file, standard output and error overwrite each other.
8. **All that gVisor can write on the node's disk is on the execution's own filesystem**: the root folder, where the overlay's file is made, and `runsc`'s `--log`, which the gofer holds open for writing. Its folders are the node's root's, so a taken gVisor process can write the content of those two files and make, replace or link no name there (`isolate.sh` tries). Mounted `nosuid,nodev`; unmounted and its file deleted once the end is recorded. (`bound.sh`) After a restart of the machine the agent deletes the files it finds.
9. **Secret and declared files are owned by a number of the range.** Root inside cannot read a file of the node's root with mode 0400. (`bound.sh`) A range is given out again only when the last process of its execution has ended and these files are gone (inference). A secret, the spec that names it as a variable, and `runsc`'s own state, which repeats the spec, are in the `tmpfs` for secrets and nowhere else; the spec goes once `runsc` has read it.
10. **The image file keeps its files' times, and two makings of one image are equal.** `mkfs.erofs --quiet -x-1 -T0 --mkfs-time -U UUID --tar=f`: with `--mkfs-time` the 0 is only the time the file system was made, and the UUID is the first 16 bytes of the manifest's digest. (`images.sh`) Programs use the times: nginx makes a page's `ETag` from its time and length, and Python takes a cached module for stale when its source's time differs. `ng-fetch` records the SHA-256 of the file it made. 1.7.1, which Ubuntu 24.04 carries, has no `--mkfs-time`, gives files times up to 4 s off, and takes the bytes of a file past 4 GiB for further entries. So `mkfs.erofs` comes with the bundle, and `ng-fetch build` refuses one older than the pin. `ng-fetch` also records whether the image's `/tmp` is empty; one that is not is left as it is.
11. **What an agent had started may outlive it.** `kill -9` of the agent leaves its tools running, and one that ends its work later would undo the next agent's: put back an older route, or take away the rules. So `mount`, `mkfs.ext4`, `ip` and `nft` hold the agent's lock on its state for as long as they run, and an agent that starts waits for the last of them. It says for which after 2 s, and `timeout` ends each after a minute. A `ng-fetch` or `ng-edge` that was still on its way into its cgroup finds that cgroup gone, and ends. Of an execution whose supervisor was lost, the supervisor's cgroup is ended before the instance's: a `runsc run` in the first would still start the application. (`life.sh`)

**The pins.** gVisor release-20261130.0, for `runsc` and, in `gvisor-bin/` beside it, `gvisor_sentry`, `gvisor-sentry-prewarmer` and `gvisor-proc-umounter`. The release's other four sidecars are left out. erofs-utils 1.9.4, for `mkfs.erofs`: its source, SHA-256 `7d135aa2550326a5acf20f53c518aea5a8900015ce50700044e40f818c31dd80`, built static by [bundle/mkfs-erofs.sh](bundle/mkfs-erofs.sh), about 1 MiB.

| | arm64 | amd64 |
|---|---|---|
| `gvisor.tar.bz2`, SHA-512 | `a4b84d18a5908a9aecf9fc4267d0832d8232a7cb199bd0b29a71c7f08aace9935a2fc98f543b29ac1479524a59a2837ba5e1716d2cf81cf1d0714cb83d07c617` | `8f8f9763dc3dc7df0962ad1cd694d06542154f9b56bfc5d385d94efb698a55e5bef9835841840f173725c3a8f029c33d786f6902225dbd05edeb5984fa2c2a55` |
| `runsc`, SHA-256 | `9dfe4ea6efc878d7c22d4e1340bdd533fcd626a56f330947d76166d05766eb36` | `dd4eb307fa9af2954ab8995fdbbfaa52b598b226f5ab30b2bcf33eaa37df58a2` |
| `gvisor_sentry`, SHA-256 | `acfe50233d016cf5b6096335b32fb5fb70530dc00589c8d9c1d58d3156a49a72` | `68c68456240ae23d8a1ed8cfc38c2036974beab4ad72ee379000c6f0f60ce467` |

A new release of gVisor is taken by running `run.sh` and `bound.sh` against it, on both architectures.

## 5. Budgets

Rust must be no worse than Go, or this page says why. Go's figures are from [rewrite-lessons.md](../docs/rewrite-lessons.md) section 6, [rewrite-measured.md](../docs/research/rewrite-measured.md), [the proxy spike](../docs/research/spike-rust-proxy.md), [the one-application log](../experiments/first-build/plans/one-application.md) and [together1.md](../experiments/first-build/plans/home-in-shadow.d/together1.md); most are single runs.

`scripts/budget.sh` measures every row on a machine it is given (2 CPUs, 2 GiB, the documented size), writes one tab-separated line for each (`id`, value, budget, unit, machine, commit), and fails when a value passes its budget. It prints the disk's own synced write beside the rows that depend on it. B14 owns it; a slice whose crate a row names runs that row.

| Id | Figure | Go | Budget | How |
|---|---|---|---|---|
| m1 | `ngd` resident, idle, one node | 40.5 MiB | 24 MiB | `VmRSS`, median of 10 minutes after 3 |
| m2 | `ngd` with the page's application | 44 to 49 MiB | 32 MiB | the same |
| m3 | `ngd` after 5,000 applies, then 20 lists of 1,000 objects | 79 to 94, then 93 to 120 MiB | 40, then 48 MiB | the foundation holds 24 to 26 MiB after the load and 85 to 110 after the lists: lists are to be written out as they are read |
| m4 | `ng-agent` resident, 1 instance, 26 instances | 28 MiB; 241 MiB of its own memory at 26 | 14 MiB, 28 MiB | the same |
| m5 | `ng-edge gateway` idle; for each open TLS connection; 60 s after 10,000 close | 24 to 29 MiB; 40 KiB; 158 MiB | 10 MiB; 32 KiB; 60 MiB | the spike's load client. The spike's proxy kept 232 MiB until its allocator was set |
| m6 | `ng-super`, each | 22 MiB resident, 7 to 9 by share | 2 MiB resident. B5: 0.3, 0.1 by share (arm64) | `VmRSS`; linked statically against musl |
| m7 | An idle instance's cost beyond its application | about 12 MiB in its cgroup, and supervisor, by share | 16 MiB, all of it. A5 measured 7 to 8, good to about 3, with neither network nor `ng-super`. B5: 7.2 to 11.0 in four runs with both (arm64). B6: 12.7 in one run, a tenth of the resolver's process in it | the machine's available memory before and after 10 instances of `sleep`: `scripts/node/figures.sh` |
| c1 | `ngd` CPU at rest, 1 node, then 26 instances | 0.42% of a core, 1.3% | 0.3%, 0.6% | `/proc/PID/stat` over 10 minutes |
| c2 | `ng-agent` CPU at rest, 26 instances | 10.4% of a core | 2% | the same |
| s1 | `ngd`, first good answer: empty store; after `kill -9` at 5,000 entries | 507 to 752 ms; 3.0 to 3.3 s | 150 ms; 500 ms | `measure.sh` |
| s2 | From commit to ready, image on the node, `sleep` with one port | not measured on its own | 0.9 s, at most 0.7 s of it ours outside `runsc`. A5 measured 18 ms (arm64) and 35 ms (amd64) for `/bin/true` from start to end, with no network and a warm cache. B5, and again with B6's network: 0.20 s, median of 20 on arm64, from the set's arrival to the report, so without `ngd`'s part | the outcome's times and the agent's spans; `figures.sh` for the node's part |
| s3 | From commit to the first refused request at the gateway | 12 to 13 ms | 20 ms | B4's client |
| s4 | A changed call, from the set's arrival until it holds, beside 26 instances and 104 calls | within a second | 200 ms. B6: 65 ms, median of 40, 74 at most (arm64) | `figures.sh` |
| a1 | One small apply, alone, median | 8.3 to 15.9 ms on a disk of about 6 ms a sync | one synced write and 3 ms | `measure.sh` |
| a2 | Applies a second, one client | 45 to 89 on the same disk | 0.6 of the disk's synced writes a second | `measure.sh` |
| b1 | Stripped: `ngd`; `ng-agent`; `ng-super`; `ng-edge`; `ng-fetch`; `nextgen`; all | 35.8 MiB for one binary that is all of them | 18; 7; 1; 8; 10; 16; 60 MiB | `ls`. All is more than Go's: the reason is section 1 |
| b3 | Adopted, in the bundle: `runsc` and its three sidecars, `mkfs.erofs` | not counted | 76 MiB; 68.9 on arm64 (17.6, 50.3 and 1.0), 73.4 on amd64 (18.7, 53.7 and about 1) | `ls` |
| b2 | A clean release build; the gate; `cargo check` of one crate after one line | 41 s; none; none | 6 minutes; 10 minutes; 5 s, on 4 CPUs | `gate.sh` prints each step's time |
| i1 | Install on a clean machine; second node's join | 19 to 25 s; 24 s | 25 s; 25 s, most of it packages | `scripts/one-machine.sh` |
| n1 | `ngd` CPU with 500 instances on 5 fake nodes: place all; one new command; a start until all nodes are heard | not measured | 3 s; 20 ms; 2 s. B1: 14.3 s; 90 ms; 9 s. W2: 3.4 s; 20 ms; 0.5 s. B7a: 2.7 s; 13 ms; 0.4 s | `FIGURES=1 scripts/controllers.sh` |

**Rules that keep them.** Nothing wakes on a timer unless a declared due time or a peer's silence needs it. The agent reads a cgroup's events and a process's end by file descriptor and does not scan. A readiness check runs often until the first pass, then every 5 s. Release builds use thin LTO and one codegen unit; if b2 is missed, LTO goes to the bundle's build only.

## 6. Slices: M0's rest, and M1

**For every slice.** It owns the crates it names and touches no other. It ends with its script's PASS, its one break shown and put back, `check-all.sh`, and a hand-back that lists what it did not verify. A script tests from outside, through the API, the command line and the machine, so it outlives the code. A slice that needs a line in a seam file asks for it in the hand-back. Effort is Opus at medium unless marked **X** (xhigh). Node scripts live in `scripts/node/`, run as root on a machine they are given, and leave it as they found it.

### M0's rest

| Slice | Claim | Owns | After | Demonstration | The one break |
|---|---|---|---|---|---|
| **A1** Contract to release 13 (merging, as cases 90 to 107) | The cases say what releases 11 to 13 added: file contents once by digest, the files quota, `cut_off`, backup defaults, approvals over both. | `experiments/conformance`; for the core's part `ng-kinds`, `ng-admission`, `ng-api`, the seed | | Every case but 86, in memory, on disk, with kills | The digest left out of a file's reference: the sharing case fails |
| **A2** Store to release 13 (begun) **X** | A release halts before an entry above it, in a rebuild too, and a refused start writes nothing. | `ng-sqlstate`, `ng-member` | | `fault-one.sh damage`, with every file hashed before and after a refusal | The release test out of the rebuild |
| **A3** The seams for M1 **X** | The interfaces of sections 1 and 3 compile. TLS offers what ADR 0018 says and nothing else, to a server whose certificate comes from an authority derived from the root key and is checked by its pin. | `ng-nodeproto`, `ng-apitypes`, `ng-crypto`, empty crates for the rest, `Cargo.toml`, `checks/`, `deny.toml`, `pins/` | A1, A2 merged | `scripts/tls.sh` against a small server; the pin check; `cargo-deny`; the root crate list; stale "PLAN.md" section names in comments moved to FOUNDATION.md | A second key exchange offered: `tls.sh` fails |
| **A4** The core's decided rules **X** | Case 86 passes; a defaulted field stays the write's; the finalize entry carries kinds and declarations; a decision is refused when an object it read has changed (D0101); node capacity is checked in the turn; the name channel of section 4 is closed and the quota one is warned of; the seed has every kind M1 needs (`node_facts`, `node_session`, `diagnosis`, `controller`, and the rest of release 13's). | `ng-model`, `ng-kinds`, `ng-admission`, `ng-authz`, `ng-memstore`, `ng-storecheck`, the seed, new cases | A1, A2 merged; beside A3 | All cases; cases 108 on for each rule; `boundary.sh` with the plan's bytes compared for a missing and a hidden name; `golden/store-0` finalized | The read set ignored: the race case passes a stale decision |
| **A5** Spike: root inside, nobody outside (done: **yes**, on amd64 and arm64) **X** | Four published images that start as root, Postgres among them, run under the pinned `runsc` with a user range, an EROFS root, an overlay with a limit and an id-mapped volume, all at once. The node sees no process of the instance or of gVisor as uid 0 while it runs. | `experiments/x8-sandbox-root` | beside all | `run.sh`, 36 checks of 36, and `bound.sh`, on each | The mapping out: 7 checks fail, uid 0 is seen on the node |
| **A6** What the pass after A4 found **X** | An agent holds no more than its person holds now; an approval names both, is applied once and counts only while its approver has the role; one tenant cannot use up the store's room for tenants (Q0204); a name others wait for costs its maker nothing; a `user` that is not a number is refused (P0104). | `ng-admission`, `ng-authz`, `ng-model`, `ng-storeapi`, `ng-memstore`, `ng-sqlstate`, `ng-storecheck`, the seed, cases 122 on | A4 | The cases, in memory, on disk, with kills; `tenant-attack.sh` | The person's own lines left out of what an agent holds |
| **A7** Fair turns and reads **X** | No tenant's writes or reads hold up another tenant, a controller or a node's session. The queue of ADR 0022: from the root down, the one served least recently; a controller waits as its own actor, beside the tenants under the root; a person or an agent with four waiting is refused (Q0101). A person's read uses the tenants' connections, never the system's, and one tenant below the root holds at most half. | `ng-admission`, `ng-authz`, one function of `ng-api` | A6 | `scripts/fair.sh`: a small apply alone, then beside 32 writers of 1,000 objects, 32 listers and a tenant with 256 children; a node keeps its session; ADR 0022's bound over 20,000 random turns | First come, first served: the bound fails |

**What A5 leaves open.** Single short runs, on kernel 6.8 in two virtual machines, of four images. Not run: calls out over IPv6 (an instance with only an IPv6 address did answer the node, on arm64), a hostile EROFS file, a restart of the machine, many instances under load, XFS. `taken.sh` stands for a gVisor process that was taken: it has the range's uid and capabilities and not that process's open descriptors, of which only the overlay's file and `runsc`'s log were looked at. No flaw of gVisor or of the kernel was used. `runsc` itself runs as root for the moment of a start, an `exec`, a kill and a delete.

**Parallel:** A1, A2 and A5; then A3 and A4. Then A6, then A7, each alone in the core's crates. **Security:** one pass after A4 on the tenant boundary and the closed channels. **M0 ends** with A6: every case passing and this plan reviewed. A7 is done before B7 and B8 start.

### M1, wave 1: a page that runs

B1 is the walking skeleton and starts first. Nothing waits for more than A3 and A5.

| Slice | Claim | Owns | Demonstration | The one break |
|---|---|---|---|---|
| **B1** The skeleton **X** | Apply a page through the API; the agent runs it sandboxed on a real machine; `curl` to its address answers. `ngd` or the agent killed with `kill -9` at any moment changes nothing for the page, and starts nothing twice. | `ng-session`, `ng-control`, `ng-decide`, `ng-agent`, `ng-sandbox`, `ng-super`, `ng-nodenet`, `ng-fakenode`, `ng-server`, `ng-api`'s node routes | `scripts/node/skeleton.sh`, on a VM and in CI on hosted amd64 and arm64 machines: enroll, apply, curl, 20 kills of each, a new command (a new generation), delete, nothing left. The image file is made by the script. The start keeps the ten rules of section 4 from the first day, but 5, which needs a volume | Taking back what runs is left out: a second copy starts |
| **B2** Images **X** | A reference by tag, index digest, Docker list digest or manifest digest becomes one image file whose every byte was checked against the declared digest; hostile input ends in a `Reason` and touches nothing outside `ng-fetch`'s folder. | `ng-fetch` | `scripts/node/images.sh`: a local registry and 20 public images; gzip and zstd layers; whiteouts and links across layers compared with an unpacked reference; a registry that lies about each blob in turn; a private registry with a password; rule 10 of section 4 | The layer hash not compared |
| **B3** The command line and TypeScript | `nextgen apply -f page.ts` prints the plan and applies it; every refusal carries the file's own line; the evaluator reads nothing but its folder and ends within its limits. | `ng-cli`, `ng-author` | `scripts/cli.sh` against `ngd` in memory: `apply`, `--plan`, `--wait` with exit codes 0, 5 and 6, `plan`, `get`, `list`, `history`, `diff`, `delete`; the shipped examples; 12 files that try to escape or to run forever | The step limit out |
| **B4** The gateway **X** | Given a state file, the edge serves its routes over TLS by name, changes routes and certificates under load with no failed request, refuses what it must, and signs a browser in by code. | `ng-edge` (gateway) | `scripts/edge.sh`: the spike's 17 checks, the two it missed, slow and oversized requests, WebSocket, the built-in sign-in, rows m5 and s3 | The sender's own sign-in headers are let through |

B1's limits, on purpose: one node, one port, no volume, no secret, address reachable from the node only, two diagnoses. While `ngd` is away, what ends stays ended (B5, B7). It calls the functions of section 1 with thin bodies, so wave 2 fills them without touching the agent's loop.

### M1, wave 2: whole parts

Two seam slices first. B5 and B6 need W1 alone; B7a and B8 need both.

| Slice | Claim | Owns | Demonstration | The one break |
|---|---|---|---|---|
| **W1** The types of wave 2 | Every field, item, message, API type, route and signature that B5 to B9 fill in compiles and answers "declared, not built": `root_size`, `scratch`, secrets, declared files, calls, destinations, mounts, output, explain, problems, what-if. The session's number is by term. So the protocol's description and frames are written again once. | `ng-nodeproto`, `ng-apitypes`, `ng-api`, `ng-kinds`, the seed, `pins/`, `golden/node-1`, `term()` in the store's crates, `ng-session`; signatures in the crates of B5 to B9 | `link.py` grows: 100 reconnects of one node leave the log's index where it was, and session numbers still sort after a `kill -9` of `ngd` | A decision written for each session: the index moves |
| **W2** The control seam **X** | A controller's view holds declared observations only; a wait names what ends it, and nothing else wakes it; controllers are registered by their crates; a node is not heard yet, heard, or silent since a time; a node's set is made area by area, and an item that cannot be made is left out and told; one tenant's changes do not hold up another's. | `ng-control`, `ng-decide`, `ng-session`, `ng-fakenode`, `ng-server`'s wiring | `scripts/node/control.py` on fake nodes: each of the five waits ends by its own cause and by no other; `skeleton.sh` and `link.py` as before | The wake for room out: a workload that waits for room stays unplaced after another is deleted |

| Slice | Claim | Owns | Demonstration | The one break |
|---|---|---|---|---|
| **B5** The sandbox, whole **X** | T3's sandbox half: user range, limits that hold, scratch folders, secret and declared files, stop with grace, output kept with positions, more than one execution; a cut-off node restarts what ends; every image of B2's list starts as published. The agent runs `ng-fetch` and `ng-edge` and hands the edge its sockets. | `ng-sandbox`, `ng-super`, `ng-agent` | `scripts/node/isolate.sh` (attempts from inside), `limits.sh` (memory, processes, disk of the overlay, the part of the node's own disk that stays free; the cgroup's own files read), `life.sh` (stop, output, cut off, kills at bad moments, what cannot be given back), `images-run.sh` by hand; x8's `bound.sh` and `taken.sh` turned on our own instances, for the rules of section 4; rows m6, m7, s2 | The user range out; then the cgroup limit out; then the execution's own filesystem out |
| **B6** The node's network **X** | An instance reaches its declared calls and destinations and nothing else, by name; two tenants on one node cannot reach each other; everything is in one nftables transaction. A callee that listens on IPv4 alone is told as that, and is relayed where its port says so. | `ng-nodenet`, `ng-edge` (resolve), the network of `ng-agent` | `scripts/node/net.sh`: a matrix of who reaches what, IPv4 and IPv6, spoofed sources, the node's own ports, metadata addresses, lookups of undeclared names, a rule set cut half-way by a kill, the relay and who may call through it; `life.sh`: no request lost over a change of generation, and an open one kept; rows s2 and s4 | The source check out; then the connection marks out: `life.sh` loses the open request; then who may call a relayed port not judged: `net.sh` fails |
| **B7a** Controllers, outcomes, diagnoses **X** | Each failure of the Go list that needs no certificate or path between nodes gives its code, its figures, its cause followed across calls, and its end; a changeset has an outcome that no later change rewrites; a workload and its volumes are placed within what a node has; an end of a generation that a cut-off node restarted is recorded and starts nothing; no loop writes without end and no missed trigger stays hidden; no text made here tells a tenant more than it may know; row n1; at rest, nothing is written and nothing asked. | `ng-control`, `ng-decide`, `ng-session`, `ng-fakenode` | `scripts/controllers.sh` on fake nodes: R0101 to R0111, R0113, R0114, R0117, R0119 to R0121; a chain, a cycle of two callers, a flap; a loop held by its budget over a kill; a kill after each decision; two tenants' texts searched; an audit scan that finds nothing, there and in the other node scripts | One declared read out: the audit scan finds the missed trigger. A node's figure in one reason: the search of the texts finds it |
| **B7b** Views, explain, what-if **X** | What a person reads comes from the same functions: explain, `problems`, what-if. | `ng-view`, `ng-api` | What-if for a silent node against what then happens | |
| **B8** Secrets **X** | A value is written once, sealed under the root key, delivered only to a node that runs its workload, readable in no answer, log, plan, backup of the store or crash; rotated by one command. | `ng-secrets`, `ng-crypto` (sealing) | `scripts/secrets.sh`: set, generate, import, roll, adopt; a marker value searched for in every file, log and answer; a wrong root key refused, writing nothing | A value put in the changeset's reply |

**Security:** P1 after B2 and B5 (images, sandbox). P2 after B6 and B7b (network, and what one tenant can learn from views, explain and what-if).

### M1, wave 3: an application with data and a name

A seam slice first: gateways, routes, domains, certificates, sign-in, node join. B9's part is in W1.

| Slice | Claim | Owns | Demonstration | The one break |
|---|---|---|---|---|
| **B9** Volumes **X** | A volume is made once, labeled, mounted for the workload that declares it, kept through restarts, kills, a power cut and a deleted workload; a deleted volume is set aside with an end; no disk that holds anything is ever written. | `ng-volume`, `ng-agent` | `scripts/node/volumes.sh`: Postgres under load through 10 kills and a hard power-off; a foreign label; a full group (R0112 with figures); a disk with bytes in its middle | The label test out |
| **B10** Certificates, DNS, sign-in **X** | A route under a domain gets its certificate and its record unasked, from the cluster's authority or by ACME; a person signs in by a code or an identity provider; groups and members decide; the loss of either service leaves what serves serving. | `ng-outside`, `ng-session` (gateway items), `ng-edge` (provider sign-in), `ng-decide`, `ng-crypto` (route certificates) | `scripts/names.sh` against a local ACME server and name server: issue, renew by its due time, revoke, a failed challenge (R0201 on); a browser on another machine; a removed token ends its sign-in | The name constraint out: the root vouches for a name outside |
| **B11** Install, join, remove **X** | One command makes a cluster on a clean machine or says what is missing and changes nothing; again, it changes nothing; `remove --purge` leaves nothing; a second machine joins by one file. | `ng-install`, `bundle/` (units, build script), the CI job for it | `scripts/node/install.sh` on both architectures: a changed byte in the bundle, each missing requirement, a kill at each step and a second run, each unit's sandbox settings read back, `stolen-node.sh`, row i1 | The bundle's sums not checked |
| **B12** The rest of the command line | Every command the two pages use, with the words and next steps they promise: `explain`, `problems`, `logs`, `secret`, `sign-in`, `node`, `token`, `volume`, `authority`, `what-if`. | `ng-cli`, `ng-author` (declarations for an editor) | `scripts/cli.sh` grows; each error's printed next command is run by the script and works | One command's token test out: it answers for another tenant |

**Security:** P3 after B8 and B10 (secrets, tokens, sign-in, gateway, authority). P4 after B11 (install, join file, node credential, units, bundle).

### M1, wave 4: the claim

| Slice | Claim | Owns | Demonstration |
|---|---|---|---|
| **B13** The pages | `docs/getting-started.md` and `docs/an-application.md` are true of this build: a page, then an application with Postgres, a generated secret, a route with a certificate, a sign-in, a change seen before it is made, a mistake found by its diagnosis, history, a reboot. | the two pages, `examples/`, `scripts/one-machine.sh` | The script runs every command of both pages on a clean machine, on both architectures |
| **B14** Budgets | Every row of section 5 is met or this page says why. | `scripts/budget.sh`, `scripts/measure.sh` | One table, three runs |
| **B15** The walk | A fresh agent given the first page and the bundle does it all with no hint. | none | The walk's own record: commands, guesses, minutes, beside Go's 36 commands and 13 minutes |

**Order and parallel work.** A3 → B1, B2, B3, B4 → W1 beside A7 → B5 beside W2 → B6 beside B7a → B7b beside B8 and B9 → P2 → seam → B10, B11, B12 → B13, B14 → B15. W1 waits for A6, B1 and B4, whose files it changes. B6 waits for B5, which owns the agent's loop; B7a and B8 wait for A7 and W2; B7b waits for B7a; B9 waits for B5 and B7a. W1 carries B9's types too, so that B9 waits for no other seam. Four builders in each wave, no crate shared inside one. At most two Rust builds run at once on the development machine, so in practice two builders compile while two read, write or run on a VM. Within a wave the first to be handed out is B1, then B2; B5, then W2; B9, then B11. The architect reviews after wave 1 (does the loop hold), after wave 3, and at the end.

**What M1 leaves out, and refuses by name at plan:** backups, a restore, work placed on a second node, the path between nodes, `cut_off: replace-now`, rollouts of more than one instance, UDP, devices, exits, jobs on a schedule, Git sources, SQL.

## 7. M2 to M6 in outline

Each is planned in full before it starts.

**M2, trustworthy with data.**
- **C1** Backup sets as one stored record, one order, one report; hourly by default; `backup now`, with who asked in the record. **C2** The freeze undone by something that is not the agent. **C3** Restore of a set, fenced to the identities it read. **C4** The store's own backup and restore, and `ngd` on a second machine from it. **C5** A lost machine recovered. **C6** `nextgen raise`: a new release with the store kept, on Ubuntu 24.04 and 26.04, one release behind and one skipped; bundles signed. **C7** Two tenants whole: CPU shares, disk rate, budgets, a tenant's token end to end. **C8** Thinning, the daily comparison, `target up`. **C9** Registry credentials for a tenant (moved here from M4; B2 has built the pull). **C10** Kill, power-cut and full-disk scripts over all of it, for a day.
- **Spike before C1:** what undoes a freeze when the agent is stopped, and whether one LVM transaction can snapshot several volumes, which would need no freeze.
- **Unknown:** the store on a real drive under power loss. Every cut so far was a virtual disk's.

**M3, several machines.**
- **D1** Three members on three machines: the transport under ADR 0018 (it is plain TCP with JSON now), the members' frames as a protocol of our own with a version, membership by one command. **D2** Clients and nodes that follow the leader. **D3** The path between nodes: WireGuard with the preshared key taken from the two nodes' TLS connection. **D4** Placement over nodes, drain, `replace-now`, a silent node. **D5** More than one instance; rollouts with rollback; balancing at the gateway and between callers. **D6** A gateway on two nodes. **D7** Rolling upgrade of three machines. **D8** A node keeps its last set sealed on disk and starts it with the control plane away. **D9** A partition script: one way, lossy, flapping, three nodes.
- **Spikes:** the voter that lost its log (FOUNDATION.md; a model in TLA+ or Quint, then `openraft`'s behavior), before D1; `defguard_wireguard_rs` 0.12.7 (Apache-2.0) against speaking to the kernel directly, before D3. `wireguard-control` is LGPL and `rustables` GPL, so neither is used.
- **Unknown:** `openraft` 0.10.2 under real network faults. The rule "one crate names it" is the way out if it fails.

**M4, what the home needs that Go could not do.**
- **E1** A step before a workload on its own volume. **E2** Schedules. **E3** UDP routes, and the IPv4 relay for UDP. **E4** Shared volumes over NFS and SMB, attached and never made. **E5** Devices by attribute: USB, video, then GPU through gVisor's own driver path. **E6** Exits (x2 showed the shape). **E7** An attached network (x4). **E8** Postgres with a standby, as a kind with its controller, not a chart. **E9** Delivery from Git: a source evaluated by the same child as the command line's, with approvals. **E10** Import from Kubernetes manifests and rendered charts: once, to a source file a person owns. **E11** Objectives and the metrics they need.
- **Spikes at M3's end:** each device class against the pinned `runsc`; what the network filesystems do under gVisor with locks.

**M5, stronger and lighter.**
- **F1** The MicroVM class on Cloud Hypervisor behind `ng-sandbox`'s same calls. **F2** Memory images for both classes. **F3** Scale to zero; wake by a held connection, or datagram (x3). **F4** Builds and CI runners in a class of their own choosing. **F5** The root key sealed to a TPM. **F6** Request figures at the edge for autoscaling.
- **Spike before M5:** boot, memory and disk flushes of a guest on the machine with KVM.

**M6, the home in shadow.** **G1** The shadow harness on this build. **G2** Every service that runs, together, 48 hours, one upgrade and one machine loss inside it. **G3** A cutover page for each service: what moves, how it goes back, what is lost. **G4** The same rows measured on the cluster it replaces.

**What each later thing needs left open now:**

| Later | Kept open by |
|---|---|
| Portable volumes (ADR 0019) | A volume's class is an enum its node item names; a volume's node is a decision (`volume_node`), never a field a person writes; an instance's address and identity do not name its node; epochs have a place beside the generation |
| Live moves | More than one execution of an instance in the protocol; the edge and peers take an instance's place as an item that can change while it runs |
| Postgres branches | Snapshots and clones are calls of `ng-volume` and not steps inside a backup; a volume can state what it was made from |
| WASM | `Isolation` and the image reference are enums with a digest, and nothing above `ng-sandbox` assumes an OCI image has processes |
| Rented machines | A machine exists before its node; join needs only a file that a provider's API can hand to it; `Facts` are values |
| The managed node | The agent uses systemd for start and stop only; every tool it runs is called by one crate; no file outside the four folders of section 1 |
| More than one cluster | Identities and routes never assume one store; the log names its store |
| SQL over history | Entries hold typed rows by field identity, so a second, typed database can be fed from the log; the row rule of ADR 0012 is the read proof's |

## 8. What needs the owner

Nothing here blocks M1.

| What | Recommendation | First needed |
|---|---|---|
| A DNS name used for nothing else, and a token limited to its zone | A spare name, or a delegated part of an owned one. Without it, B10 ends on a local certificate authority and says so. | The end of B10 |
| Where backups go that outlives both machines | The storage already in the home, by a `rest-server` on it; then one paid bucket off the premises. | C5; the bucket before M6 |
| A signing key for bundles | A P-384 key kept in the password manager, used by hand at a release. The builders never hold it. | C6 |
| Read-only credentials: the private registry, the VPN provider, the Git host | One of each, limited to reading. | C9, E6, E9 |
| A time when the GPU may be used | One evening, agreed the day before. | E5 |
| Each cutover, and anything new reachable from outside the home | One service at a time, from its G3 page. | After M2 for the first small one; M6 |

## 9. Not known when this was written

- What A5 leaves open (section 6), and whether every tool the images use works as a mapped root. The 20 images of B2's list start as published on arm64 (B5, `images-run.sh`): 20 images are not all images, and it was not run on amd64.
- Whether `mkfs.erofs` 1.9.4 takes every image's merged stream well. It did for B2's 20, compared entry by entry with what `umoci` unpacks. It looks through a whole folder for each new name, so a folder may hold 40,000 entries (15 s) and no more.
- Whether hosted CI machines let `runsc` run with a user range. Their kernel is newer than the one tried. A5's README has a workflow for it that has not been run. If not, the node scripts run on the test machines at each merge and not in CI.
- Crates counted by `cargo tree` for Linux on amd64; no build of the new set was made, so b1 and b2 are estimates from the foundation's 8.9 MiB `ngd` and the spike's 6.5 MB proxy.
