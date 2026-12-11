# The home cluster: a cutover class by class

This plan takes a household's services from its existing cluster to this build, one workload class at a time. It starts from a standing install on the trial machine: the current release, left running, with a static page and the example Postgres app served through the built-in gateway at test names. It ends when the Go experiment's finish line is met (below).

It is planned at commit `71dc257`, release 5. Nothing was run for it. Every "exists" below was read from the code on that commit. The home's own details stay private: they appear here as classes and generic descriptions, as in [home-trial.md](home-trial.md). The existing cluster is **production**. It stays as the way back for the whole cutover, and this work turns nothing off there.

It is a plan, and a prototype's plan: a clean rewrite may follow, so what this build proves is written as sentences that do not depend on its code.

Sizes are **S** (one build and one check, the size [scheduler.md](scheduler.md) gives its slices), **M** (two of those) and **L** (three or more). Every size is a guess.

## The finish line

The Go experiment is done when five things are true.

1. Classes 1 to 3 are served from this build and not from production, for a week, across a reboot and a restore drill.
2. It has at least two nodes: work is placed by capacity, and placed again when a node is lost.
3. Classes 4, 5 and 7 each run on it, or have a measured answer for why not and what a rewrite must do instead. Class 6 stays on production unless the MicroVM class carries it.
4. No release after the real cutover needs a fresh store, and a bundle exported from one store and imported into another exists.
5. The learnings are written, with two measurements: the commit rate with one disk sync for each entry and for a group; a microVM checkpointed and restored on another node.

The classes are those of [home-trial.md](home-trial.md):

1. Static or near-static family pages, with no state.
2. Stateless proxies to things outside the cluster.
3. Web apps with Postgres, signing users in through an OIDC provider.
4. Media servers and downloaders on shared files. Some need a GPU, and one sends everything through a VPN.
5. UDP and raw-TCP game servers. Each keeps a world on a block volume and wakes when a player joins.
6. Platform pieces: a registry, build caches, CI runners, image builds, an agent runtime, monitoring.
7. Home automation, on a second network, reaching its radios over the network.

## What exists today, checked against the code

| What | Where it is in the code | Shown by |
|---|---|---|
| A workload from an OCI image in the Sandbox class: command, environment, memory, a user, TCP ports, declared calls, a service or a job | `internal/kinds/seed.go` (`workload`), `internal/agent` | `stage4.sh`, `home1.sh` |
| The built-in gateway: routes by host, HTTPS with one wildcard certificate for each declared domain by DNS challenge, port 80 redirects, WebSockets carried, no limit on a body | `internal/agent/gateway/proxy.go`, `internal/controllers/certificates.go` | `home1.sh`, `certs-testbed.sh` |
| A route is `public` or `signed-in`. `members` is refused at plan (R0205), and so is `where: internet`. Certificates `own`, `supplied` and `cluster` are refused (R0207) | `internal/derive/routes.go` (`Unserved`, `CertificateUnbuilt`) | `home1.sh` |
| Sign-in at the gateway against an outside OIDC provider. The app gets the person in headers: name, subject, issuer, email and groups | `internal/agent/gateway/signin.go` | `home-sign-in.sh`, `home3.sh` |
| DNS records written for routes, for two DNS methods | `internal/controllers/records.go`, `internal/dnswrite` | `cp-shown.sh` |
| Secrets: values in a sealed file beside the store, delivered to a workload as files in memory or as environment variables | `internal/secrets`, `secretRefRecord` in the seed | `secrets-node.sh` |
| Declared outbound: a name, an IPv4 address or prefix, or `internet`, TCP only. A private address is allowed when declared | `internal/admission/outside.go` | `home-fence.sh` |
| Pinned volumes: a thick logical volume on one node. `portable` and `shared` are in the kind's list and refused (R0301) | `internal/agent/volume`, the `volume` kind | `home2-node.sh`, `home2-powercut.sh` |
| Postgres as an ordinary service on a Pinned volume, with nightly dumps to a second volume from a looping workload | `examples/postgres` | `home3-postgres.sh` |
| A restart after a reboot and after a power cut | `scripts/home-trial/*.service`, `internal/agent/agent/adopt.go` | `home2-powercut.sh`, `home3.sh` |
| A backup of the control plane, hourly, authenticated, to a folder on the same machine; `nextgen restore`; a restored control plane held until a person says it is the live one | `scripts/home-trial/backup.sh`, `cmd/nextgen/restore.go` | `backup-drill.sh`, `home-restore-drill.sh` |
| An instance's output, kept on its node in one file and one rotated file. Root reads it there. The last five lines ride in a diagnosis | `internal/agent/sandbox/supervise.go`, `internal/agent/agent/exe.go` (`lastLines`) | read from the code |
| TLS between a node and the control plane on another machine | [node-link.md](node-link.md) | `node-link.sh` |
| A newer release opens an older store when every seed change is compatible (below) | `internal/kinds/release.go` (`classify`) | `stage3.sh` |
| Authoring in TypeScript from a file on a person's machine | [stage5.md](stage5.md) | `stage5.sh` |

What does not exist, each checked by a search of the code on this commit:

- **Config files.** A workload has no field for a file. The examples write their content from the command line.
- **Credentials for a private registry.** The image pull (`internal/agent/image/image.go`) passes none.
- **Logs through the API.** No command reads an instance's output.
- **UDP.** `ports[].protocol` and `outside[].protocol` are lists of one value, `tcp`.
- **A route by path.** A route names a host and one workload.
- **A route narrowed to a group.** The gateway sends the groups to the app and does not check them.
- **Shared volumes, devices, exits, attached networks.** None has a field or a kind.
- **More than one instance of a workload, placement by capacity, and a lost node's instances placed again.** [scheduler.md](scheduler.md) plans them.
- **A path between nodes.** The node's rules refuse a call whose callee is on another node (`internal/agent/netns/rules.go`), and the gateway reaches only instances on its own node.
- **Scheduled work.** A looping service stands in ([home-trial.md](home-trial.md), decision 16).
- **Sleep and wake.** Every workload is always on and holds its memory.
- **A backup that leaves the machine**, and a command that moves data into or out of a volume.
- **Delivery from a repository, and deleting what a file no longer declares.** A person runs `apply` and `delete`.

**IPv4-only listeners are refused** (R0110, [ADR 0023](../../../docs/adr/0023-networking.md)). Two of the home's own static pages are configured to listen on IPv4 only today. Each app is checked for this in shadow, before its name moves.

**An image that must start as root does not run.** There are no added capabilities ([ADR 0013](../../../docs/adr/0013-isolation-classes.md)). Several of the home's class 4 images start as root and then drop to a user. Each is checked in shadow.

## The seven classes

For each: what the home's services of the class need, what exists, the smallest version that carries them, what it changes in the seed, and what only the owner can give. The seed changes are gathered into one list under "The seed, and its freeze".

### Class 1: static pages

- **The home's.** Three pages. Two are a stock, unprivileged web server image with the site's files and the server's own config mounted as config files: at most six files and about 350 KiB for one page, one of them a binary icon. The third is a private image, and some paths on its host go to a class 3 app.
- **Exists.** Everything but the files: the image, the port, the route, the certificate, the restart after a reboot. Level 1 of the home trial is this class with its content written by a command.
- **The smallest version.** Config files in the workload (slice 1). Then the two stock pages move as they are, with the server's config changed to listen on `::`. The third page moves with its class 3 sibling, because it needs a route by path and a pull credential.
- **Seed.** `workload.files`, copied to the placement.
- **Only the owner can give.** A DNS credential for the real domain, so this build can hold its own wildcard certificate for it. The change of each name's record in the home's resolver, which is also the way back. A rule that lets the children's network reach this build's gateway.

### Class 2: stateless proxies

- **The home's.** Three names that today go straight from production's gateway to a device or console on the home network: one over HTTPS to a console with a certificate of its own making, one over plain HTTP, one to the home-automation machine. A fourth is an authenticated queue in front of two machines on the home network, configured by a file.
- **Exists.** `outside` takes a private IPv4 address and a TCP port. A route carries WebSockets, which consoles use.
- **The smallest version.** One stock proxy image for each destination, with its config as a file (slice 1) and one `outside` entry. No new field (decision 5). The proxy must accept the console's own certificate, by a pinned root or by not checking it; the plan cannot show which, because it is in the proxy's config.
- **Seed.** Nothing beyond class 1's.
- **Only the owner can give.** The destinations. Whether names that today are guarded only by the network they are reachable from become `signed-in` (decision 6).

### Class 3: web apps with Postgres and sign-in

- **The home's.** About ten apps. Most have one Postgres database, two of them with a second copy on another machine and an archive of the write-ahead log. Some check the person themselves through the provider; some rely on production's gateway to sign people in and to admit only one group. One splits a path to a second workload that wakes on a request. One serves a device that cannot speak TLS, at an address of its own. Two need shared files and belong with class 4. One is the OIDC provider itself. Several images are private. Several have work on a timer.
- **Exists.** Level 2 of the home trial: a Pinned volume, secrets as files, a `signed-in` route with identity headers, `outside`, a job for a migration, nightly dumps, the power cut, the restore drill.
- **The smallest version.**
  - Config files (slice 1) and logs through the API (slice 2).
  - A pull credential (slice 4).
  - A route by path prefix, and a route narrowed to groups (slice 6).
  - A command that moves a file into and out of a volume (slice 7), so a dump moves in by script.
  - Backups that leave the machine, and the drill from the outside copy (slice 8).
  - One copy of each database with nightly dumps (decision 7). An app that has two copies and an archive today loses both until Portable volumes exist. That is a step back in what a lost disk costs, from minutes to a day, and the owner accepts it for each app or the app stays.
- **What cannot move.** The page for the device without TLS: a route is never served without TLS ([ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md)). It stays on production. That is a measured answer, not a gap to build.
- **Seed.** `workload.pull` copied to the placement; `route.path`; `route.groups`.
- **Only the owner can give.** One client registered at the provider, with this build's one redirect address ([home-trial.md](home-trial.md), "For the owner: moving a real household app"). Each app's secret values, entered once. The order of the apps. For each app, a yes to one copy. Whether the provider itself moves (decision 11). A node with more memory than the trial machine has: a guess is 8 GiB for the apps of this class that can move.

### Class 4: media on shared files, a GPU and a VPN exit

- **The home's.** A media server. Three library managers and a request app on one mount, where an import is a hard link. A download client whose every packet leaves through a VPN provider's tunnel, with a port the provider forwards and changes. A downloader on a timer. An upload page for the children. A camera recorder that decodes on one GPU and detects on another, on a second network.
- **Exists.** Nothing. `volume.class: shared` is refused.
- **Gates,** each one script and one answer in its own folder under `experiments/`: hard links made, renamed and unlinked over NFS by two sandboxes on one share; a WireGuard client inside a sandbox; video decode on a consumer NVIDIA card in a sandbox.
- **The smallest version, if the gates say yes.**
  - A Shared volume as [ADR 0006](../../../docs/adr/0006-volume-classes.md) has it: an export declared once with one owner, mounted on the node, attached whole or at a path inside, read-only or read-write, every write made as the volume's owner.
  - An exit as ADR 0023 has it: the download client names the tunnel's workload as its only way out, and the node enforces it.
  - A device as a fact of a node and a need of a workload ([scheduler.md](scheduler.md), slice 11).
  - A second node: the storage network and the GPU are on different machines.
- **If a gate says no,** that part goes to the MicroVM class ([microvm-class.md](microvm-class.md)) or to the rewrite, and this class has its measured answer.
- **Seed.** `mounts[]` gains `read_only` and `inside`. `volume` gains a provider, a location and an owner, and `size` stops being required. `workload.devices`, `workload.exit` and `workload.needs`, each copied to the placement.
- **Only the owner can give.** An export of the shared files to the node's address. The VPN provider's credentials. The machine with the GPU: it is a worker of production, and it runs this build only when it leaves production.

### Class 5: UDP game servers that wake on a player

- **The home's.** A lobby that is always on. Worlds, each at an address of its own, each on a block volume, each using a range of UDP ports. A keeper that starts a world when an allowed player asks and stops it when it is empty, by changing the world's declared size through production's API. A router for a TCP game protocol that wakes a world at login. Two port forwards from the internet.
- **Exists.** Nothing for UDP. A Pinned volume carries a world.
- **Gate.** A UDP route, and a hold on the first datagram while a workload wakes.
- **The smallest version.** UDP ports and port ranges on a workload; a raw route by port on a gateway; one gateway object for each address a world must keep, since a route never gets an address of its own (ADR 0025); worlds always on (decision 10). The wake the home has today is the application's: it needs a token that lets one workload change one field of another, which is the agent's write token ([store-pieces.md](store-pieces.md), slice 6) and is not in this build's run.
- **Seed.** `ports[].protocol` gains `udp` and a port gains a range end; `outside[].protocol` gains `udp`; `route.protocol` and a range on a route; `gateway.reach` gains `internet`.
- **Only the owner can give.** The port forwards and the names at the home's router. Anything reachable from the internet waits for the owner's word.

### Class 6: platform pieces

- **The home's.** A registry, build caches, CI runners and a remote development machine in microVMs, image builds, an agent runtime, a GitOps controller, update bots, the monitoring stack and the alert chain, a secrets operator, node power management, a database operator, storage drivers.
- **Stays on production.** So production is not turned off at this build's finish line.
- **What this build replaces with its own controllers,** for the classes that move: the certificate manager, the DNS writer, the gateway controllers, the secrets operator and the database operator. It does not replace the request-driven scale to zero or the GitOps controller.
- **What the classes that move still use from production:** its monitoring, to probe this build's names and the age of its dumps; its alert chain.
- **Seed.** Nothing.

### Class 7: home automation on a second network

- **The home's.** The automation hub runs today on a machine outside production. Its move into production is prepared and not done. It needs one fixed address and hardware address on the devices' network, because devices call back to it and the home's resolver and rules name it. Two radio bridges share that address, because the board that serves the radios over TCP admits only it. A message broker runs beside them.
- **So the way back for this class is not production.** It is the machine the hub runs on now.
- **Exists.** Nothing.
- **Gate.** A second interface inside a sandbox, with multicast arriving on it.
- **The smallest version.** An attached network as ADR 0023 has it: a `network` object an admin declares, and a workload's attachment with a fixed address and hardware address. Each bridge becomes its own workload and reaches the radio board by a declared `outside` entry, so the board must admit the node's address on that network.
- **Seed.** A kind `network`; `workload.networks`, copied to the placement.
- **Only the owner can give.** The devices' network on the node's port. The day of the hub's move, which the household notices. The radio board's allow list.

## What the classes share that is not built

| Need | Classes | The smallest version | Slice |
|---|---|---|---|
| Config files | all | Files in the workload, inline, capped | 1 |
| Logs through the API | all | `nextgen logs`, read from the node over its session, never stored | 2 |
| A pull credential | 1, 3 | A workload names a secret; the node pulls with it from memory | 4 |
| A route by path, a route narrowed to groups | 3 | Two optional fields on a route | 6 |
| Data into and out of a volume | 3, 5 | `nextgen volume put` and `get`, a stream over the node's session | 7 |
| Backups that leave the machine | 3, 5 | The sealed backup and the dumps copied to a target the owner names, and their age watched | 8 |
| A path between nodes | 3 on two nodes, 4 | Routes on one shared link, unencrypted (decision 8) | 10 |
| The home's declarations in one private place, applied by one script | all | A folder outside this repository; `scripts/home-cutover.sh` applies it | 3 |
| Work on a timer | 3, 4 | Looping services (decision 9) | none |
| Wake on a request | 3, 4, 5 | Always on (decision 10) | none |

## The seed, and its freeze

**What the code brings forward.** A newer release opens an older store, and writes one finalize entry, when every change to the seed is one of these (`classify` and `fieldChanges` in `internal/kinds/release.go`): a new kind; a new field that is optional or has a default; a constraint widened, such as a value added to a top-level list of values; a field no longer required; a new diagnosis; a diagnosis reworded; a new index.

**What it refuses,** with a plan and nothing written: a field's type changed (P0508); a field removed (P0509); a new required field (P0510); a constraint narrowed (P0511); a kind's class, its `converges` or **what it copies** changed (P0512); a kind removed (P0513); a diagnosis removed or its facts changed (P0514); a default or an effect changed, or **the sub-fields of a list of records changed** (P0516).

Two of those matter here. The `placement` kind copies eleven fields of the workload, so any new workload field the node must be told changes `copies` and is refused. And `ports`, `outside`, `mounts` and `secrets` are lists of records, so a new protocol value or a new sub-field in any of them is refused.

No pair of real releases has used the compatible path. Release 4 and release 5 each started on a fresh store, for reasons of their own.

**The freeze** (decision 2) is the release from which every later seed change is on the compatible list. It is not "no seed change ever". It is shown by one drill before it is trusted (slice 9).

**One list of every seed change still needed.** "Before" means it is refused by today's release compiler, so it lands before the freeze.

| # | Change | For | Today's release compiler | When |
|---|---|---|---|---|
| 1 | `instance.node`, `placement.node` and `volume_node.node` become references to a node ([scheduler.md](scheduler.md), slice 1) | two nodes | refused: a type changes | before |
| 2 | `workload.cpu`, copied; a node's session records memory, CPU and architecture (scheduler slice 2) | two nodes | refused: `copies` changes | before |
| 3 | A node's session gains the state `away` (scheduler slice 4) | two nodes | compatible | either |
| 4 | `workload.files`, copied | all | refused | before, slice 1 |
| 5 | `workload.pull`, copied | 1, 3 | refused | before, slice 4 |
| 6 | `ports[].protocol` gains `udp`; a port gains a range end | 5 | refused: sub-fields change | before, slice 5 |
| 7 | `outside[].protocol` gains `udp` | 5 | refused | before, slice 5 |
| 8 | `mounts[]` gains `read_only` and `inside` | 4 | refused | before, slice 5 |
| 9 | `workload.devices`, copied | 4 | refused | before, slice 5 |
| 10 | `workload.exit` and `workload.needs`, copied | 4 | refused | before, slice 5 |
| 11 | `workload.networks`, copied | 7 | refused | before, slice 5 |
| 12 | A kind `network` | 7 | compatible | with 11 |
| 13 | `volume` gains a provider, a location and an owner; `size` no longer required | 4 | compatible | with 8 |
| 14 | `route.path`, `route.groups` | 3 | compatible | slice 6 |
| 15 | `route.protocol` and a range; `gateway.reach` gains `internet` | 5 | compatible | either |
| 16 | `workload.isolation` and `placement.isolation` gain `microvm` ([microvm-class.md](microvm-class.md), slice 2) | 6, and the way out for 4, 5, 7 | compatible | either |
| 17 | The MicroVM piece's slices 3 to 5: two decision kinds, `workload.sleep`, `workload.node`, new states and reasons, `placement.memory` | finish line 5 | compatible, unless `workload.node` is copied | check at its slice |
| 18 | The seed changes of the two pieces in flight: write budgets slice 3 and the controller model's slice 5a | the store | not classified here | before |

Not on the list: several instances of one workload, constraints, priority classes and quota (scheduler slices 5 to 7). The home's finish line does not need them. If they are wanted later, `workload.instances` is a field the node is not told, and is compatible.

**Declare ahead, refuse at plan** (decision 3). Rows 6 to 13 go into the seed in one slice, before their classes are built. Plan refuses each with a diagnosis that says this release does not build it, as it does today for a Portable volume (R0301), a `members` route (R0205) and a certificate of a route's own (R0207). Each class's slice then removes a refusal and changes no shape.

**What must be in before the freeze.**

1. Every row marked "before".
2. Two shown things: the release compiler brings a store with real class 1 and 2 declarations forward across one compatible change, on the trial machine, with a Pinned volume's data intact; and a release whose controller declarations changed does the same. ADR 0020 lists what a finalize entry writes, and a controller's declaration object is not on the list; whether one is rewritten was not determined from the code.
3. The two open findings on a store that must live, closed or accepted in writing: an older binary's start can leave a store no build opens ([ADR 0009](../../../docs/adr/0009-sqlite-under-raft-in-process.md), Open), and one refused start after a release is raised ([ADR 0020](../../../docs/adr/0020-upgrades-expand-finalize-contract.md), Open).
4. Anything that changes an entry's encoding or the snapshot's. Nothing planned does. The spike on one disk sync for a group of entries is a spike and changes no format here.
5. A bundle of a tenant's declarations, exported and imported ([store-pieces.md](store-pieces.md), slices 1 and 2). It is the second half of finish line 4, and it is the way out if the freeze fails: export, a fresh store, import, and each database restored from its dump.

**The node protocol is not part of the freeze.** It has one version at a time, so the control plane and every node take a new binary together. On one machine that is one install. A supervisor process outlives its agent, so instances run through it.

## The order of the cutover

Each stage has a gate, and a way back that needs nothing from this build.

| Stage | What moves | Before the freeze? | Gate | The way back |
|---|---|---|---|---|
| 0 | Nothing. The standing install serves a page and the example app at test names | yes | It answers after a reboot | Not needed |
| 1 | Classes 1 and 2 **in shadow**: the real content and the real destinations, at test names | yes | Slice 1. Each page's bytes equal production's; each proxy reaches its destination; each app listens on `::` | Not needed: no real name has moved |
| 2 | Classes 1 and 2 at their real names | yes | The owner's DNS credential, record changes and network rule. Slice 3's script checks each name before and after | The name's record is put back. The home's resolver holds it for five minutes |
| 3 | **The freeze** | | "What must be in before the freeze" | A fresh store and a re-apply, while only classes 1 and 2 are here |
| 4 | Class 3, one app at a time, the least missed first. Each runs in shadow on last night's dump first | no | Slices 4, 6, 7 and 8. The owner's yes to one copy, for that app. The move back rehearsed once | The record is put back, and this build's last dump is restored into production's database |
| 5 | A second node, on test machines first | no | Scheduler slices 1 to 4; slice 10 | The second node is removed; its instances are placed on the first |
| 6 | **The week**: classes 1 to 3, a reboot, a restore drill from the outside copy | no | Stage 4 complete for every app the owner moves | As stage 4 |
| 7 | Classes 4, 5 and 7, each after its gate: it runs, or it has its measured answer | no | Its experiment; its slice | Each still runs where it runs today |
| 8 | The learnings | | | |

**Why classes 1 and 2 move before the freeze** (decision 1). Their whole state is their declaration. A fresh store costs a re-apply by script and some minutes. They also find, on real names, what the freeze must hold.

**Why class 3 waits for it.** A wiped store does not know an old volume ([home-trial.md](home-trial.md), decision 15), so a fresh store costs a restore from a dump for every database.

**What "this work turns nothing off" costs.** Production's copy of a moved app keeps running at no name. For class 3 its database stops receiving writes and falls behind, and the move back restores this build's dump over it. For the five minutes the resolver holds the old record, a write can still land on production; the owner either accepts that or stops the old app himself.

**The trial machine becomes the first node of the home** (decision 13). From stage 2 it is live: scripts that set up and clean a machine refuse to run there, and the gate's node scripts use another machine. `home-shown.sh`, `home3.sh` and `node-link.sh` all write to the trial machine today.

## Served for a week, across a reboot and a restore drill

What that sentence needs that is not built, or not shown at this size:

| Need | Today | The smallest version | Slice |
|---|---|---|---|
| Config files as part of a workload | none | slice 1 | 1 |
| Logs through the API | root reads a file on the node | slice 2 | 2 |
| Backups that leave the machine | hourly, authenticated, into a folder on the same disk; the dumps on a second volume of the same machine | The sealed backup and each dump copied to a target off the machine. The secrets file in it is sealed; the rest is not secret values but does name everything, so the copy is encrypted to a key the owner holds | 8 |
| The age of the last outside copy, watched | none | A file with the last success on the target, which production's monitoring reads | 8 |
| The restore drill from the outside copy | shown on the test bed from a local backup: control plane restored, node enrolled anew, volume replaced empty, dump restored, a person signed in | The same five steps on a fresh machine, from the outside copy only, with a real app's data, timed | 8 |
| The drill beside a live install | a restored control plane is held until a person says it is the live one | Shown once that the held copy writes no DNS record and orders no certificate while the live one serves | 8 |
| A reboot | shown for the example app | The same with every moved app: the time from power-on to every name answering, written down | 12 |
| A probe from outside the machine | none | A loop on a second machine that asks every real name once a minute for the week and keeps the answers | 12 |
| No fresh store in the week | every release so far started fresh | the freeze | 9 |
| A new binary without a fresh store | the install script | One upgrade inside the week, same release | 12 |
| The machine marked live | scripts clean it | A marker file the destructive scripts refuse on | 3 |

The root key of the secrets file is in one file on the machine. A copy in the owner's password manager is a step only the owner can take, and without it an outside backup restores nothing.

## Decisions

Each is taken on this plan's recommendation and is the owner's to overturn.

### 1. The real cutover is the first class 3 app

- **Options.** (a) Classes 1 and 2 move before the freeze, and "the real cutover" in finish line 4 is the first app whose data lives here. (b) No real name moves until the freeze.
- **Recommended: (a).** The owner uses real pages sooner, and the freeze is tested by real declarations.
- **Cost.** Until the freeze, a release with a seed change takes those pages down for the length of a re-apply.
- **New: for the owner to overturn.** Overturning costs the wait.

### 2. The freeze is "compatible changes only", shown by a drill

- **Options.** (a) From the freeze, every seed change is one the release compiler brings forward. (b) No seed change at all after the freeze. (c) Build what brings the refused changes forward.
- **Recommended: (a).** It builds nothing: stage 3 built the path. (b) cannot hold, because classes 4, 5 and 7 are built after class 3 moves. (c) is work in the applier and admission, the areas this build is told to spend least on.
- **Departs from** this build's rule that upgrades in place are not planned: it relies on the one that exists, and proves it once.
- **New: for the owner to overturn.**

### 3. Declare ahead, refuse at plan

- **Options.** (a) The shapes classes 4, 5 and 7 need go into the seed before the freeze, each refused at plan until built. (b) Teach the release compiler two more compatible changes: a new copied field with a default, and a new defaulted sub-field or a widened value list in a list of records.
- **Recommended: (a),** with the shapes taken from ADRs 0006, 0023 and 0025.
- **Cost.** A shape is fixed before its experiment has run. A wrong one costs (b), or the way out of "What must be in before the freeze", item 5.
- **New: for the owner to overturn.** Overturning for (b) is one M slice in the store's foundation areas.

### 4. Config files are inline in the workload and copied to the placement

- **Options.** (a) A list of files on the workload: a path, text or base64, a mode, an owner; capped; copied to the placement as the environment is. (b) The placement records one digest, and the node is sent the files of the workload revision the placement names. (c) Files as artifacts named by hash, held by the control plane.
- **Recommended: (a).** It is the path every other workload field takes, and the plan shows each file's size and digest.
- **Cost.** Every placement writes the files to the log again, so a 350 KiB page costs that much for each restart after a failure. The decision budget bounds a crash loop; the write budget is charged.
- **Follows `docs/design.md`,** "Configuration files are part of the workload": content written inline, belonging to the workload's revision. It departs in one place: the design says "Large or binary data is an artifact", and this slice carries a small binary file inline as base64, because artifacts are not built ([store-pieces.md](store-pieces.md), slice 3). The origin's "Images, config and controller modules are hashes" is (c). **New: for the owner to overturn.**

### 5. A class 2 proxy is a workload

- **Options.** (a) A stock proxy image for each destination, with `outside`. (b) A route that names an outside destination, served by the gateway itself.
- **Recommended: (a).** It needs no new kind of route, and the node's rules bound what the proxy reaches. (b) is shorter to write and puts outbound traffic in the gateway's own process, which ADR 0025 does not have.
- **Cost.** One sandbox for each destination, about 64 MiB each.
- **New: for the owner to overturn.**

### 6. One gateway; names once guarded by their network become `signed-in`

- **Options.** (a) One gateway address that every home network may reach; a name that production guarded only by which network could reach its gateway becomes `signed-in`. (b) One gateway object for each reach, at its own address, with the home's router deciding who reaches which. The node protocol carries a list of gateways; two on one node were not run.
- **Recommended: (a).** It is stronger than what it replaces.
- **Cost.** Those names now need the provider to be up, and a console's own sign-in comes second.
- **New: for the owner to overturn.** Overturning costs one check that two gateways serve on one node, and rules at the router.

### 7. One copy of each database, with nightly dumps

[home-trial.md](home-trial.md), decision 14, stands. An app that has two copies and a log archive on production has one copy and a day's loss here. **The owner says yes for each app,** because it changes what a lost disk costs. Continuous archiving is not in this plan.

### 8. The path between nodes is routes on one link, not encrypted

- **Options.** (a) Both nodes on one link; the control plane tells each node its peers' instance addresses; each node routes to them and applies its rules at both ends. (b) The mesh of [ADR 0024](../../../docs/adr/0024-mesh-transport.md).
- **Recommended: (a),** the same thing [microvm-class.md](microvm-class.md) builds as its decision 9, built once for both.
- **Departs from ADR 0023,** whose network between nodes is encrypted. The plan of a workload placed away from what it calls says so in plain words.
- **New: for the owner to overturn.** Overturning costs the mesh, an L piece with a plan of its own.

### 9. Work on a timer stays a looping service

[home-trial.md](home-trial.md), decision 16, stands.

### 10. Nothing wakes

Apps that sleep on production run always on here and hold their memory. Game worlds run always on, or the class has its measured answer. Scale to zero comes after the first build. **New: for the owner to overturn.** Overturning waits for scale to zero.

### 11. Class 6 stays, and the OIDC provider moves last or not at all

The provider is a class 3 app by its shape and a platform piece by what depends on it. Recommended: it moves last, after the week has been served once without it, or stays. If it stays, finish line 1 is met for every class 3 app but one, and the report says so. **For the owner.**

### 12. The home's declarations live in a private folder

Outside this repository, applied by `scripts/home-cutover.sh` from a path in the local environment file. There is no delivery from a repository and no deleting of what a file no longer declares; a removed app is deleted by name. **New: for the owner to overturn.**

### 13. The trial machine is the home's first node

It leaves the test rota at stage 2. **New: for the owner to overturn.** Overturning is the restore drill onto another machine.

### 14. The week is measured from a second machine

A probe on the node cannot see the node down. **New: for the owner to overturn.**

## Slices, in order

Slices 1 to 3 are written out. The rest are one line each and get their detail when they are next.

One new script for the piece, `scripts/home-cluster.sh`, one step for each slice. Steps 1 and 2 run on the laptop with its test VM as the node. Step 3 runs against the trial machine and drives `scripts/home-cutover.sh`, the tool the owner and the supervisor use for every later name.

| # | Slice | Size | Needs | Changes the seed |
|---|---|---|---|---|
| 1 | Files in a workload | M | nothing | yes |
| 2 | Logs through the API | S | nothing | no |
| 3 | Classes 1 and 2: in shadow, then at real names | S | 1; the owner, for real names | no |
| 4 | A pull credential | S | 1 | yes |
| 5 | The remaining shapes, declared ahead | M | the experiments' answers, as far as they have come | yes |
| 6 | A route by path; a route narrowed to groups | S | nothing | yes, compatible |
| 7 | A file into and out of a volume | S | nothing | no |
| 8 | Backups that leave the machine, and the drill from the outside copy | M | 7; the owner's target and key | no |
| 9 | The freeze drill | M | 4, 5; scheduler slices 1 and 2; the pieces in flight merged or shelved | no |
| 10 | A path between two nodes on one link | M | scheduler slices 1 to 4 | no |
| 11 | Class 3, app by app | S each | 4, 6, 7, 8, 9; the owner | no |
| 12 | The week: the probe, the reboot, the upgrade, the report | S | 3, 8, 9, 11 for every app the owner moves | no |
| 13 | Shared volumes | M | the hard-link experiment says yes; 5; 10 | no |
| 14 | An exit | M | the tunnel experiment says yes; 5 | no |
| 15 | A device on a node | M | the GPU experiment says yes; 5; scheduler slice 11 | no |
| 16 | UDP ports, a raw route | M | the UDP experiment says yes; 5 | compatible |
| 17 | An attached network | M | the second-interface experiment says yes; 5 | no |

Scheduler slices 1 to 4, the MicroVM piece's slices 1 to 5, the bundle and the two measurements are in their own plans and run beside these.

### Slice 1: files in a workload

- **Where.** The laptop, and its test VM for the node steps. Not the trial machine.
- **Built.**
  - `workload.files`: a list of records. Each has `path` (absolute, at most 255 bytes), one of `text` and `base64`, `mode` (default `0444`) and `user` (default the workload's). Effect `restart`. Default empty.
  - Caps: 64 files, and 512 KiB in all once decoded. The largest page the home has needs about 350 KiB.
  - The placement copies the field. The assignment carries it. One new node protocol version.
  - Plan prints, for each file, its path, size and SHA-256, and for a changed file the old and new of both. It refuses, writing nothing: a path that is not absolute or has a `..`; two files at one path; a path that is a secret's path, a mount's path or beneath a mount; both `text` and `base64`; bad base64; a cap passed.
  - The agent writes the files into a directory of the execution that only root can write, and binds each one read-only at its path. It uses the checks secrets use for a path beneath the image's root, so a symlink in the image is not followed.
  - An example, `examples/home4`: a stock unprivileged web server image, its config as a file listening on `::`, and a site of six files, one binary. A `make.py` builds the JSON from a folder, as `examples/home3` does.
- **Files.** `internal/kinds/seed.go`, `internal/kinds/release.go` (the pin, by the supervisor), `internal/admission` (a new `files.go`), `internal/nodeproto/schema.go` and `check.go`, `internal/session` (the assignment), `internal/agent/agent/exe.go`, `internal/agent/sandbox` (the spec), `internal/cli` (plan's lines), `scripts/home-cluster.sh`, `examples/home4`.
- **Done when,** in `scripts/home-cluster.sh` step 1:
  - `PASS 1.1` plan of the example prints six paths with sizes and digests and the total against the cap; after apply, each file fetched through the gateway has the digest plan printed.
  - `PASS 1.2` one file changed: plan says the workload restarts and shows both digests; the new bytes are served; `get --at` the earlier index shows the old digest.
  - `PASS 1.3` the binary file comes back byte for byte.
  - `PASS 1.4` each refusal above is refused at plan with its field named, and the store's index does not move.
  - `PASS 1.5` inside the sandbox the file has the declared mode and owner, and a write to it fails.
  - `PASS 1.6` after an agent restart the instance still runs with its files, and after a reboot the next generation has them.
  - `PASS 1.7` a file whose path lies under a symlink in the image is not written through it; the instance does not start, and the diagnosis names the path.
  - `PASS 1.8` prints the bytes one placement of the example adds to the log. No bound: it is the cost decision 4 names.
- **Break first.** For each sub-step the builder breaks the code it guards once, sees it fail, restores it, and names the break in the build log.
- **Invariants.** An instance runs with exactly the files its workload's revision declared, or it does not start. A declared file is never written outside its declared path. An instance cannot change a declared file. A refused changeset writes nothing.
- **Seed and release.** `workload.files`; `placement.files`; `placement.copies` gains `workload.files`. One release, a fresh store. The standing install is set up again by its script.
- **Could go wrong.** A bind of one file needs its parent directory to exist in the image. **Fallback:** the parent is made in the execution's root before the bind; if that cannot be done safely, all files land under one declared directory, and the plan says so.
- **Codes asked for.** One diagnosis on the workload, "the node could not deliver a declared file", with the path and the reason. Placeholder `R01XX`.
- **Not in this slice.** A file larger than the cap, which belongs in an image or on a volume. Content "imported from a file beside the source", the design's way to write it in TypeScript: the example builds its JSON with a script. A diff of a text file's lines in plan.

### Slice 2: logs through the API

- **Where.** The laptop and its test VM.
- **Built.**
  - `nextgen logs workload NAME --tenant T [--generation G] [--tail N] [--follow]`.
  - The control plane asks the node over the node's open session: two new messages, a request that names an execution, an offset and a size, and a reply that carries bytes. One new node protocol version, shared with slice 1 if they land together.
  - Nothing is stored. An instance's output is an observation ([ADR 0003](../../../docs/adr/0003-declared-decisions-and-observed.md)): it is not in the log, not in history, and not in a backup.
  - Who may read: a token that may read the workload. The reply says which node, which generation and how many bytes the node still holds.
  - The node keeps the output of an instance's last ended generation as well as the running one, each under today's cap, so the output of a start that failed can still be read after the next start. Today an ended execution's folder is removed.
  - Bounds: at most 1 MiB for each request; one follow for each person and workload; a follow ends when the generation ends and says so.
- **Files.** `internal/nodeproto`, `internal/session`, `internal/api`, `internal/cli` (a new `logs.go`), `cmd/nextgen/main.go`, `internal/agent/agent/exe.go`, `scripts/home-cluster.sh`.
- **Done when,** in `scripts/home-cluster.sh` step 2:
  - `PASS 2.1` a workload that prints a line a second: `logs --tail 5` prints five lines, the newest last.
  - `PASS 2.2` `--follow` prints new lines within two seconds and ends, with a line that says why, when the workload is deleted.
  - `PASS 2.3` a workload that prints a marker and exits 1: after its next start, `logs --generation` of the failed one prints the marker.
  - `PASS 2.4` a token of another tenant is refused, and the refusal names no line of output.
  - `PASS 2.5` with the node's agent stopped, the command says the node is away and prints what the diagnosis holds.
  - `PASS 2.6` a workload that prints 10 MiB: one request returns at most 1 MiB, and the server's memory does not grow by the output's size.
  - `PASS 2.7` the store's index is the same before and after a thousand log requests.
- **Invariants.** Reading output writes nothing to the store. Output is readable only by someone who may read the workload. A request's cost is bounded by its size, not by the output's.
- **Seed and release.** None.
- **Could go wrong.** A slow reader holds the node's session. **Fallback:** replies are cut into parts no larger than 64 KiB, interleaved with the session's other messages, and a reader that does not keep up loses the follow, not the session.
- **Not in this slice.** Export to an outside system; search; output older than the node's cap.

### Slice 3: classes 1 and 2, in shadow and then at real names

- **Where.** The trial machine's standing install. This is the first slice that touches it, and it adds to it only.
- **Built.**
  - `scripts/home-cutover.sh`, with steps `shadow`, `check NAME`, `cut NAME`, `back NAME` and `status`. It reads the home's declarations from a private folder named in the local environment file, and prints no name or address.
  - The private folder holds, for each service, its declaration with two hosts: the test name and the real name. `shadow` applies the test names. `cut` adds the real name's route. `back` removes it.
  - `check NAME` asks the gateway for the real name without using DNS, as `home1.sh` does, and compares: for a page, the SHA-256 of each file with what production serves at that name; for a proxy, the status and one header of the destination's answer.
  - `cut NAME` runs `check`, applies the route, then prints the one record the owner changes and waits until the name resolves to this build's gateway and answers.
  - The marker of a live machine: a file whose presence makes `home3.sh`, `home-shown.sh`, `node-link.sh` and the test bed's set-up and clean refuse, with its path in the message. `cut` writes it at the first real name.
  - The domain for the real names declared once, with the owner's DNS credential, certificates only: the records half stays off, because the home's resolver holds those names.
- **Done when,** in `scripts/home-cluster.sh` step 3, each printed with names replaced by numbers:
  - `PASS 3.1` `shadow` applies every class 1 and class 2 declaration; each converges; none has an open diagnosis; in particular none has R0110.
  - `PASS 3.2` `check` passes for each: pages byte for byte against production, proxies by status.
  - `PASS 3.3` after a reboot of the trial machine every test name answers, and the time is printed.
  - `PASS 3.4` with the marker present, each destructive script refuses and changes nothing.
  - `NOTRUN 3.5` to `3.7` until the owner gives the credential and changes a record: the real domain's certificate is issued; `cut` of one page ends with the real name answering from this build; `back` ends with it answering from production.
- **Invariants.** A real name moves only after its content was shown equal at this build. Moving a name back needs nothing from this build. A machine marked live is never cleaned by a test.
- **Seed and release.** None.
- **Could go wrong.** A stock image listens on IPv4 only and has no setting for it. **Fallback:** that service stays in shadow with its diagnosis, and the list of such services decides whether ADR 0023's option for IPv4-only software is built.
- **Needs the owner.** The DNS credential for the real domain. Each record change. The rule for the children's network.

## What this plan does not cover

- The plan of each class 4, 5 and 7 slice. Each waits for its experiment.
- The mesh, replication, Portable volumes, a second control-plane member, scale to zero, serverless Postgres, rollback, the agent's write token.
- Continuous archiving of a database's log.
- Delivery from a repository.
- Turning production off, or moving any machine out of it. Those are the owner's.

## What would change the ADRs

- **ADR 0020.** If decision 2 holds, the first build has one shown upgrade in place, of compatible changes with one member, and a stated list of what it refuses.
- **ADR 0023.** Decision 8 adds an unencrypted path between nodes on one link, as a stated departure for the first build.
- **ADR 0025.** A route by path prefix and a route narrowed to groups are new text. Decision 6 says nothing new: who and where are already separate.
- **The design's "files are part of the workload".** Decision 4 gives it a first shape and a cap.
- **ADR 0006.** Nothing, until the hard-link experiment answers.

## Not determined

- Whether a finalize entry rewrites a controller's declaration object when a release changes it.
- Whether two gateway objects serve on one node.
- Which of the home's images listen on IPv4 only, and which must start as root. Shadow finds out.
- The memory the home's class 3 apps need together. 8 GiB is a guess.
- What the standing install's script does on a release with a new seed, beyond what its brief says.
- Whether the release compiler has been run between two real releases. The code and `stage3.sh` say it works between test releases.
- The answers of the five experiments.
