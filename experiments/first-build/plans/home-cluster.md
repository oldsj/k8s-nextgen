# The home cluster: the cutover in tiers

This plan takes a household's services from its existing cluster to this build. It was first written on 10 December 2026 at release 5, as a cutover class by class behind a seed freeze. The owner changed the direction on 11 December 2026 ([build-plan.md](../../../docs/build-plan.md), "Direction"): the Go build is experimental, its finish line is the home services in five tiers, and there is **no freeze**. A release may need a fresh store, and a kind's shape is not declared ahead of the slice that needs it. This rewrite follows that. It overturns the first version's decisions 2 and 3, and says so where they stand.

It is planned at commit `af5c0ad`, release 6. No code was written or run for it. Every "exists" below was read from the code at that commit. Every "shown" names its script, or one of two runs made since the first version: a shadow run of one real app on the standing install on 11 December 2026, and a sweep of public images on 12 December 2026 ([x6-image-sweep](../../x6-image-sweep/README.md), on main one commit later). The home's own details stay private. They appear here as workload classes and generic descriptions. The existing cluster is **production**. It stays as the way back, and this work turns nothing off there.

Sizes are **S** (one build and one check), **M** (two of those) and **L** (three or more). Every size is a guess.

## Where the home stands against each tier

| Tier | What it asks | Where the home stands today |
|---|---|---|
| 1 | Static pages and stateless proxies, at real names with real sign-in | **Not met.** The standing install serves a test page and the example app behind a signed-in route, at test names, under a test authority and a test identity provider, and comes back after a reboot. None of the home's pages or proxies has run here: a workload cannot carry a config file. Real names wait for two things from the owner |
| 2 | One real web app on plain Postgres on a Pinned volume, used for real, surviving a reboot and a release | **Half met.** One real app ran on the standing install from its real image, at a test name, with a fresh database: its migration, a sign-in, writes read back, one reboot, a nightly dump and a restore check. Three workarounds. Not met: real data, a real name, and a release |
| 3 | Every web app with Postgres that can move, with backups off the machine, served for a week | **Not started.** No backup leaves the machine. The machine has about 4 GiB of memory, enough for one or two apps. A private image cannot be pulled |
| 4 | Media, game servers and home automation, on two nodes | **Not started.** One node. Four of five experiments answered yes, each with conditions; the GPU experiment has not run. Every service the root rule and the capability rule stop is in this tier |
| 5 | The platform pieces | **Not run on the Go build, by decision.** They stay on production and wait for a rewrite |

## The finish line, and what is dropped from the first version

The finish line is the Direction's: tiers 1 to 4 served from this build, tier 5 left where it is. The first version's five-part finish line is replaced.

**Kept from the first version.**

- The seven workload classes (below), the list of what exists and what does not, and the rule that production is the way back.
- Its slices for config files and for logs, as written, and its script for moving one name.
- Decisions 4 to 14, each marked under "Decisions".
- The week: served across a reboot and a restore drill, measured from a second machine.

**Dropped, and why.**

- **The freeze, its drill, and "what must be in before the freeze"** (decision 2, old slice 9). The owner decided against a freeze. A release that refuses an older store now costs a re-apply and an adoption ([recoverable.md](recoverable.md)), not lost data.
- **Shapes declared ahead and refused at plan** (decision 3, old slice 5). The experiments show the cost of the idea. The first version had an exit as a workload that holds the tunnel; the experiment found that an exit is a tunnel the node holds ([x2](../../x2-wireguard-exit/README.md)). A shape declared ahead on 10 December would have been wrong on 11 December.
- **"No release after the real cutover needs a fresh store", and the export bundle** (old finish line 4). The Direction leaves upgrades in place and the bundle to a rewrite.
- **The MicroVM class as the way out** for a class the Sandbox class cannot carry, and the microVM measurement (old finish lines 3 and 5). The Direction leaves the class to a rewrite. A class that cannot run now ends with a measured answer and stays on production.
- **The one list of every seed change still needed.** Each slice below names its own seed change. No list is kept ahead of the slices.

**The classes,** those of [home-trial.md](home-trial.md), and the tier each falls in:

| Class | What | Tier |
|---|---|---|
| 1 | Static or near-static family pages, with no state | 1 |
| 2 | Stateless proxies to things outside the cluster | 1 |
| 3 | Web apps with Postgres, signing people in through an OIDC provider | 2 (the first), 3 (the rest) |
| 4 | Media servers and downloaders on shared files; some need a GPU, one sends everything through a VPN | 4 |
| 5 | UDP and raw-TCP game servers, each with a world on a block volume | 4 |
| 6 | Platform pieces: a registry, build caches, CI runners, image builds, an agent runtime, monitoring | 5 |
| 7 | Home automation, on a second network, reaching its radios over the network | 4 |

## What exists today, checked against the code

Paths are under `experiments/first-build`.

| What | Where it is | Shown by |
|---|---|---|
| A workload from an OCI image in the Sandbox class: command, environment, memory, a user by number, TCP ports, declared calls, a stop grace, a service or a job | `internal/kinds/seed.go:115-129`, `internal/agent` | `stage4.sh`, `home1.sh` |
| The built-in gateway: routes by host, HTTPS with one wildcard certificate for each declared domain by DNS challenge, WebSockets carried | `internal/agent/gateway`, `internal/controllers/certificates.go` | `home1.sh`, `certs-testbed.sh`; a WebSocket upgrade through it in the shadow run |
| A route is `public` or `signed-in`; `members` and `where: internet` are refused at plan | `seed.go:152-160`, `internal/derive/routes.go` | `home1.sh` |
| Sign-in at the gateway against an outside OIDC provider, with the person passed to the app in headers | `internal/agent/gateway/signin.go` | `home-sign-in.sh`, `home3.sh` |
| Secrets in a sealed file, delivered as files in memory or as environment variables; plan warns when a value goes to the environment | `internal/secrets`, `internal/admission/secrets.go` | `secrets-node.sh`; the shadow run |
| Declared outbound: a name, an IPv4 address or prefix, or `internet`, TCP only | `internal/admission/outside.go` | `home-fence.sh` |
| Pinned volumes; `portable` and `shared` are in the kind's list and refused | `internal/agent/volume`, `seed.go:134-135` | `home2-node.sh`, `home2-powercut.sh` |
| Postgres as an ordinary service on a Pinned volume, with nightly dumps to a second volume from a looping workload; the example can also POST each dump to an address | `examples/postgres`, `examples/postgres/backup.sh:17`, `:36-38` | `home3-postgres.sh`; the shadow run, with Postgres 18 |
| A root filesystem an instance can write, kept beside its bundle and capped at 512 MiB; it does not outlive the execution | `internal/agent/agent/exe.go:749-757`, `internal/release/release.go:20-23` | read from the code |
| The standing install: the three units, a test page and the example app left running on the trial machine, marked live so that every test script refuses it | `scripts/home-stand.sh`, `scripts/home-trial/` | `home-stand.sh check`, before and after a reboot |
| A fresh store adopts people's secrets from the kept file under the kept key | `internal/secrets/adopt.go` ([recoverable.md](recoverable.md), A2) | `recoverable-secrets.sh` |
| A control-plane backup, hourly, to a folder on the same machine; `nextgen restore`; a restored control plane held until a person says it is the live one | `scripts/home-trial/backup.sh`, `cmd/nextgen/restore.go` | `backup-drill.sh`, `home-restore-drill.sh` |
| TLS between a node and the control plane on another machine | [node-link.md](node-link.md) | `node-link.sh` |
| The home's declarations in a private folder outside this repository, applied by one script; it was written for the shadow run and is not in the tree | none | the shadow run: a second apply proposed nothing |

**What the shadow run of the first app showed.** The app ran from its real public image as user 1000, with Postgres 18 as its own user, each with 512 MiB reserved and about 90 to 125 MiB in use at rest. It needed one setting to listen on `::`. It survived a reboot with its data. Its dump workload restored the newest dump into a scratch database beside the live one and compared row counts. What it lacked, in the order met:

1. **A job that exits 0 is restarted as a failure.** The instances controller counts any end as a failure. Worked round by running the one-time setup inside the app's own command.
2. **No step that must finish before the main process, and no order between workloads.** `calls` does not hold a start until the callee is ready. Worked round by a retry loop in a wrapper, which spent three or four failed tries at every start while Postgres came up, and which copies the image's own command into the declaration by hand.
3. **No environment value built from a secret and other text.** Worked round by the same wrapper, which reads the secret's file and builds the database's address.
4. **No command runs a process in an instance.** A restore cannot be run "inside Postgres's instance". It ran from the dump workload's sandbox over the network, which works.
5. **No logs through the API.** Every result was read on the node as root.
6. **No hold.** A restore over the live database cannot be made safe short of deleting the app. [recoverable.md](recoverable.md), B1, is this.
7. **A deleted volume's storage is set aside and nothing in the API removes it.**
8. **A machine shutdown stops no instance cleanly.** The agent's unit stops the agent only, by design, and nothing else stops instances. They die at the operating system's last step, with no stop grace. Postgres recovered from its log at both reboots. A stop through the control plane is clean: a fast shutdown in under half a second.

**What does not exist,** each checked by a search of the code at `af5c0ad`:

- **Config files.** A workload has no field for a file.
- **Logs through the API, and a process run in an instance.**
- **Credentials for a registry.** The image pull (`internal/agent/image/image.go`) passes none. An anonymous pull from a large public registry was refused for rate after about 60 images in the sweep.
- **Images with zstd layers.** The agent unpacks with umoci 0.4.7, which cannot read them; one of the home's images has them.
- **UDP.** `ports[].protocol` and `outside[].protocol` are lists of one value, `tcp`.
- **A route by path, and a route narrowed to a group.** The gateway passes a person's groups to the app and does not check them.
- **Shared volumes, devices, exits, attached networks.** None has a field or a kind.
- **CPU as a declared need, more than one instance of a workload, placement by capacity, and a lost node's instances placed again.** [scheduler.md](scheduler.md) plans them. Today a node that falls silent changes nothing until a person runs `node remove` ([what-if.md](what-if.md), fact 10).
- **A path between nodes.** The gateway reaches only instances on its own node.
- **Scheduled work, and sleep and wake.** A looping service stands in for the first; every workload is always on.
- **A backup that leaves the machine** as part of the install, and a command that moves data into or out of a volume.
- **A hold, and adoption of volumes, the certificate and DNS records by a fresh store.** Planned in [recoverable.md](recoverable.md); A1 and B1 are being built.

## The strict rules, and what each costs

The Sandbox class has three rules that stop software as it is published. The sweep ran 35 public images under them, and the same results were counted against the home's own list: 48 service rows, with the Postgres image counted once for each service that has one. Services whose images need a pull credential were not tried and are not counted.

| Rule | Images stopped, of 35 | The home's rows stopped, of 48 | Where they fall |
|---|---|---|---|
| An image that must start as root does not run ([ADR 0013](../../../docs/adr/0013-isolation-classes.md)) | 6 | 6 | All in tier 4 |
| A listener must be reachable on IPv6 (R0110, [ADR 0023](../../../docs/adr/0023-networking.md)) | 8 | 12 | Tier 1: three. Tier 2: one. Tier 4: four. Tier 5: two. Two more are small servers of the home's own |
| No added capabilities (ADR 0013) | 1 | 1 | Tier 4 |
| None: runs as it is | 11 | 13 | |

A fourth figure in the sweep is **not a rule of this build**: 16 images write to a path they do not declare as a volume, and the sweep gave them a read-only root. The build gives an instance a root it can write. Most of the 16 would start here. What they write is lost when the execution ends, so each such path that holds data must become a declared volume ("What could go wrong", 3).

Each rule has the same three options: (a) keep the rule and change the service's declaration; (b) a declared exception, which the plan of the workload shows; (c) loosen the rule for every workload. The default in force is (a) for all three. Each recommendation below is the owner's to overturn.

### Starting as root: 6 services

- **Which.** All six use an init that starts as root and then drops to a user. Four are three library managers and a download client, built on one family of images. One is the home automation hub. One is the camera recorder. Of the 35 images, 27 declare root; apart from these six and the VPN client, none failed for its user.
- **(a) Keep the rule.** Four run when `/run` is a directory in memory owned by the workload's user. The hub runs when its own program is started directly, past its init. The camera recorder did not run with any change tried. Cost: slice 4.3, a declared scratch directory, which is one small seed change; the hub's declaration carries a command copied from inside its image, which must follow the image; the camera recorder has no answer here.
- **(b) A declared exception.** ADR 0013 already names it: capabilities as "an explicit closed list on the workload, shown in the plan, never a default". The list an init needs to change owners and drop to a user would be about five. Cost: a seed and node protocol change of size M; the process is root inside the sandbox while its init runs; a Shared volume's rule that every write is made as the volume's owner must still hold; and it was not run, so it is not known that these inits then work under gVisor.
- **(c) Loosen.** Every workload gets those capabilities. Cost: the plan no longer says which workloads hold them. Not recommended.
- **Recommended: (a).** It moves five of six with one small slice. (b) is tried once, by hand in an experiment, only if the camera recorder is still wanted on this build after the GPU experiment. Until then the camera recorder's measured answer is "does not run as a fixed user".

### Listeners reachable on IPv6: 12 services

- **Which.** In none of the twelve is it the software's limit. Each has a setting, and several are the home's own configs and scripts: three static pages whose web server config says `listen 8080` with no IPv6 line; the first app, where one environment value was enough (shown); two small servers of the home's own that bind the wildcard IPv4 address by default; a media server, a broker, a radio bridge's first-run page and a downloader in tier 4; a registry and a database in tier 5.
- **(a) Keep the rule.** Each service's declaration carries one line: an environment value, or a line in a config file. Cost: the config-file changes need slice 1.2. Four of the settings are named from documentation and were not run. R0110 names the port and the fix when a service is missed.
- **(b) A declared exception.** ADR 0023's option B: a port declared `ipv4`, which the node translates from the instance's IPv6 address. Cost: a translation path and a pool of source addresses on each node, and the application sees its callers as pool addresses. Size L.
- **(c) Loosen.** IPv4 addresses for instances, inside the cluster. ADR 0023 rejects it: two address families everywhere.
- **Recommended: (a).** No service found needs (b). It is built when the first one is found that has no setting.

### No added capabilities: 1 service

- **Which.** The VPN client, which wants to administer the network and open a tunnel device.
- **(a) Keep the rule.** The service is not moved at all. An exit replaces it: the node holds the tunnel, and the download client declares the exit as its only way out ([ADR 0023](../../../docs/adr/0023-networking.md), part 10; [x2](../../x2-wireguard-exit/README.md)). Cost: slice 4.5.
- **(b) A declared exception.** The experiment tried a tunnel inside the sandbox in two ways: a device the node hands in, and a client that holds the capability. Neither carried traffic both ways in the Sandbox class. It is not an option here.
- **Recommended: (a).** With an exit, this rule stops none of the home's services.

## Slices, tier by tier, in order

One script for the piece, `scripts/home-cluster.sh`, has a step for each slice that is shown on test machines; its PASS lines carry the slice's number. Slices that touch the standing install are driven by `scripts/home-cutover.sh`, which reads the home's private folder and prints numbers in place of names.

**Every seed change is a release, and every release is raised on the standing install under what runs there.** The raise is `install.sh fresh` with adoption (recoverable.md, A1 and C1). So seed changes are gathered: one release for tier 1, one for tier 3, one for two nodes, and one for each tier 4 kind as its slice comes (decision 15).

**Before tier 1,** from [recoverable.md](recoverable.md), in its own order: A1 (volumes labelled and adopted), A2 (merged), B1 (the hold, the release after 6), A3 (the certificate adopted), A4 (DNS records recognised), C1 (the stand and the drill use both). This plan adds nothing to them. It needs A1 and C1 before its first release, and A3 before a real certificate exists ("What could go wrong", 1).

| # | Slice | Size | Seed | Release | Node protocol | Needs |
|---|---|---|---|---|---|---|
| 1.1 | Logs through the API | S | no | no | yes | nothing |
| 1.2 | Files in a workload | M | yes | yes, with 1.3 | yes | recoverable A1, C1 |
| 1.3 | A route narrowed to groups | S | yes | with 1.2 | yes | nothing |
| 1.4 | Pages and proxies in shadow | S | no | no | no | 1.2 |
| 1.5 | Real names and real sign-in | S | no | no | no | 1.3, 1.4; recoverable A3; the owner |
| 2.1 | A clean stop at machine shutdown | S | no | no | no | nothing |
| 2.2 | A job that exits 0 ends | S | no, or with B1's | with B1's | no | nothing |
| 2.3 | A release raised under the running app | | | | | recoverable B1 and C1; it is their step, listed here for the order |
| 2.4 | The first app with real data, at its real name | S | no | no | no | 2.1, 2.3, 1.5; the owner |
| 3.1 | Backups that leave the machine, and the drill from the outside copy | M | no | no | no | the owner's target and key copy |
| 3.2 | What the second app needs: a pull credential, a route by path, steps before the main process, an environment value from a secret | M | yes | yes, one | yes | the second app chosen |
| 3.3 | A file into and out of a volume | S | no | no | yes | nothing |
| 3.4 | The apps, one by one | S each | no | no | no | 3.1, 3.2; the owner, for each |
| 3.5 | The week | S | no | no | no | 3.4 for every app the owner moves |
| 4.1 | Two nodes: placement by capacity, a lost node, a path between nodes | L | yes | yes | yes | [scheduler.md](scheduler.md) slices 1 to 4; a second machine |
| 4.2 | Images with zstd layers | S | no | no | no | nothing |
| 4.3 | A declared scratch directory | S | yes | yes | yes | nothing |
| 4.4 | Shared volumes | M | yes | yes | yes | 4.1; the owner's export |
| 4.5 | An exit | M | yes | yes | yes | the owner's tunnel credentials |
| 4.6 | UDP ports and a raw route | M | yes | yes | yes | nothing |
| 4.7 | An attached network | M | yes | yes | yes | the owner's network on the node |
| 4.8 | A device on a node | M | yes | yes | yes | the GPU experiment says yes |
| 4.9 | Tier 4's services, class by class | S each | no | no | no | their slices; the owner |

[what-if.md](what-if.md) runs beside these. Its first slice is useful before tier 4: it says what a lost node would do before a second node exists.

### Tier 1: static pages and stateless proxies, at real names with real sign-in

#### 1.1 Logs through the API

Kept from the first version as written. The shadow run read every result as root on the node, which is why it comes first.

- **Built.**
  - `nextgen logs workload NAME --tenant T [--generation G] [--tail N] [--follow]`.
  - The control plane asks the node over the node's open session: a request that names an execution, an offset and a size, and a reply that carries bytes. One new node protocol version.
  - Nothing is stored. An instance's output is an observation ([ADR 0003](../../../docs/adr/0003-declared-decisions-and-observed.md)): not in the log, not in history, not in a backup.
  - Who may read: a token that may read the workload. The reply says which node, which generation and how many bytes the node still holds.
  - The node keeps the output of an instance's last ended generation as well as the running one, each under today's cap, so the output of a start that failed can be read after the next start. Today an ended execution's folder is removed.
  - Bounds: at most 1 MiB for each request; one follow for each person and workload; a follow ends when the generation ends and says so.
- **Files.** `internal/nodeproto`, `internal/session`, `internal/api`, `internal/cli` (a new `logs.go`), `cmd/nextgen/main.go`, `internal/agent/agent/exe.go`, `scripts/home-cluster.sh`.
- **Done when:**
  - `PASS 1.1.1 a workload that prints a line a second: logs --tail 5 prints five lines, the newest last`
  - `PASS 1.1.2 --follow prints new lines within two seconds and ends, with a line that says why, when the workload is deleted`
  - `PASS 1.1.3 a workload that prints a marker and exits 1: after its next start, logs --generation of the failed one prints the marker`
  - `PASS 1.1.4 a token of another tenant is refused, and the refusal names no line of output`
  - `PASS 1.1.5 with the node's agent stopped, the command says the node is away and prints what the diagnosis holds`
  - `PASS 1.1.6 a workload that prints 10 MiB: one request returns at most 1 MiB, and the server's memory does not grow by the output's size`
  - `PASS 1.1.7 the store's index is the same before and after a thousand log requests`
- **Invariants.** Reading output writes nothing to the store. Output is readable only by someone who may read the workload. A request's cost is bounded by its size, not by the output's.
- **Could go wrong.** A slow reader holds the node's session. **Fallback:** replies are cut into parts no larger than 64 KiB, interleaved with the session's other messages, and a reader that does not keep up loses the follow, not the session.
- **Not in this slice.** Export to an outside system; search; output older than the node's cap; a process run in an instance.

#### 1.2 Files in a workload

Kept from the first version as written, with one change: its release is no longer a step towards a freeze. It is the first release this plan raises on the standing install, with the first app's data kept by adoption.

- **Built.**
  - `workload.files`: a list of records. Each has `path` (absolute, at most 255 bytes), one of `text` and `base64`, `mode` (default `0444`) and `user` (default the workload's). Effect `restart`. Default empty.
  - Caps: 64 files, and 512 KiB in all once decoded. The largest page the home has needs about 350 KiB.
  - The placement copies the field (`seed.go:243` lists what it copies today). The assignment carries it. One new node protocol version, shared with 1.1 if they land together.
  - Plan prints, for each file, its path, size and SHA-256, and for a changed file the old and new of both. It refuses, writing nothing: a path that is not absolute or has a `..`; two files at one path; a path that is a secret's path, a mount's path or beneath a mount; both `text` and `base64`; bad base64; a cap passed.
  - The agent writes the files into a directory of the execution that only root can write, and binds each one read-only at its path. It uses the checks secrets use for a path beneath the image's root, so a symlink in the image is not followed.
  - An example, `examples/home4`: a stock unprivileged web server image, its config as a file with a `listen [::]:8080;` line, and a site of six files, one binary. A `make.py` builds the JSON from a folder, as `examples/home3` does. The sweep found that this image's own script for adding the IPv6 line does not run here, so the line belongs in the declared config.
- **Files.** `internal/kinds/seed.go`, `internal/kinds/release.go` (the pin, by the supervisor), `internal/admission` (a new `files.go`), `internal/nodeproto/schema.go` and `check.go`, `internal/session` (the assignment), `internal/agent/agent/exe.go`, `internal/agent/sandbox` (the spec), `internal/cli` (plan's lines), `scripts/home-cluster.sh`, `examples/home4`.
- **Done when:**
  - `PASS 1.2.1 plan of the example prints six paths with sizes and digests and the total against the cap; after apply, each file fetched through the gateway has the digest plan printed`
  - `PASS 1.2.2 one file changed: plan says the workload restarts and shows both digests; the new bytes are served; get --at the earlier index shows the old digest`
  - `PASS 1.2.3 the binary file comes back byte for byte`
  - `PASS 1.2.4 each refusal is refused at plan with its field named, and the store's index does not move`
  - `PASS 1.2.5 inside the sandbox the file has the declared mode and owner, and a write to it fails`
  - `PASS 1.2.6 after an agent restart the instance still runs with its files, and after a reboot the next generation has them`
  - `PASS 1.2.7 a file whose path lies under a symlink in the image is not written through it; the instance does not start, and the diagnosis names the path`
  - `PASS 1.2.8 the example's page answers on IPv6 and has no R0110; with the listen line taken out of the declared config, R0110 opens and names the port`
  - `PASS 1.2.9 prints the bytes one placement of the example adds to the log` (no bound: it is the cost decision 4 names)
  - `PASS 1.2.10 the release was raised on the standing install: the first app's rows are there and its secret was adopted, with nobody typing it`
- **Break first.** For each sub-step the builder breaks the code it guards once, sees it fail, restores it, and names the break in the build log.
- **Invariants.** An instance runs with exactly the files its workload's revision declared, or it does not start. A declared file is never written outside its declared path. An instance cannot change a declared file. A refused changeset writes nothing.
- **Could go wrong.** A bind of one file needs its parent directory to exist in the image. **Fallback:** the parent is made in the execution's root before the bind; if that cannot be done safely, all files land under one declared directory, and the plan says so.
- **Codes asked for.** One diagnosis on the workload, "the node could not deliver a declared file", with the path and the reason. Placeholder `R01XX`.
- **Not in this slice.** A file larger than the cap, which belongs in an image or on a volume. Content imported from a file beside the source, the design's way to write it in TypeScript. A diff of a text file's lines in plan.

#### 1.3 A route narrowed to groups

New in tier 1; the first version had it with class 3. Decision 6 puts names that production guarded only by their network behind `signed-in`. Today `signed-in` admits every person the provider signs in, and the gateway is to be reachable from every home network. So a console's name would open to every account the household has (decision 16).

- **Built.** `route.groups`, a list of group names, default empty, allowed only with `who: signed-in`. The gateway admits a signed-in person only if one of their groups is listed, and answers 403 with a page that names no group otherwise. Plan says in words who a route admits. The route reaches the gateway in the node's snapshot, so the node protocol gains the field.
- **Done when:**
  - `PASS 1.3.1 a route with groups: a person in a listed group is served; a person in none gets 403; the app saw no request from the second`
  - `PASS 1.3.2 the plan of the route names the groups, and the plan of a signed-in route with none says every signed-in person is admitted`
  - `PASS 1.3.3 a group added at the provider admits the person at their next sign-in, and the gateway's log names the route and no group of the person's`
  - `PASS 1.3.4 groups on a public route is refused at plan`
- **Seed and release.** `route.groups`. The same release as 1.2.
- **Not in this slice.** `who: members`, which stays refused; a route by path (3.2).

#### 1.4 Pages and proxies in shadow

- **Where.** The standing install. It adds to it only.
- **Built.**
  - `scripts/home-cutover.sh`, with steps `shadow`, `check NAME`, `cut NAME`, `back NAME` and `status`. It reads the home's declarations from the private folder named in the local environment file, and prints no name or address. It takes over from the apply script written for the shadow run.
  - The private folder holds, for each service, its declaration with two hosts: the test name and the real name. `shadow` applies the test names. `cut` adds the real name's route. `back` removes it.
  - `check NAME` asks the gateway for the real name without using DNS, as `home1.sh` does, and compares: for a page, the SHA-256 of each file with what production serves at that name; for a proxy, the status and one header of the destination's answer.
  - Each proxy is one stock proxy image with its config as a declared file and one `outside` entry (decision 5).
- **Done when,** each line printed with names replaced by numbers:
  - `PASS 1.4.1 shadow applies every tier 1 declaration; each converges; none has an open diagnosis, R0110 in particular`
  - `PASS 1.4.2 check passes for each: pages byte for byte against production, proxies by status`
  - `PASS 1.4.3 a proxy to a console with a certificate of its own making answers, and its declared config says how the certificate is trusted`
  - `PASS 1.4.4 after a reboot of the machine every test name answers, and the time from power-on is printed`
  - `PASS 1.4.5 a second shadow proposes nothing`
- **Invariants.** A real name moves only after its content was shown equal at this build. A machine marked live is never cleaned by a test.
- **Could go wrong.** A page whose host sends some paths to a tier 3 app cannot move alone. It waits for 3.2, as the first version said.

#### 1.5 Real names and real sign-in

- **Where.** The standing install. The domain and the identity provider are one declared file each there (`scripts/home-trial/stand/domain.json`, `idp.json`); a real domain and a real provider are those two files changed, with their secrets set. The changed copies live in the private folder, never in the tree.
- **Built.** Nothing in the binary. `cut NAME` runs `check`, applies the route, prints the one record the owner changes, and waits until the name resolves to this build's gateway and answers. The real domain is declared for certificates only: the records half stays off, because the home's resolver holds those names.
- **Done when:**
  - `PASS 1.5.1 the real domain's wildcard certificate is issued by the real authority, and the gateway serves it`
  - `PASS 1.5.2 a person signs in through the real provider at a signed-in name and the app sees their name; a person outside the route's groups gets 403`
  - `PASS 1.5.3 cut of one page ends with the real name answering from this build, from each home network that should reach it`
  - `PASS 1.5.4 back ends with the name answering from production`
  - `PASS 1.5.5 a release raised after this: the same certificate is served (same serial) and no new order was made`
  - `NOTRUN` for each until the owner gives the token and the client and changes a record.
- **Invariants.** Moving a name back needs nothing from this build.

### Tier 2: one real web app on plain Postgres, used for real

The app has run in shadow. What is left is a clean stop, a release, real data and a real name.

#### 2.1 A clean stop at machine shutdown

- **Why.** Fact 8 of the shadow run. Every database on the install ends each reboot without a shutdown checkpoint.
- **Built.**
  - A subcommand, `nextgen agent drain`, run as root while the agent is down. For each execution that has not ended, at once, it sends the stop the control plane sends, waits up to that execution's stop grace, then kills. It refuses while a live agent holds the state directory. The next boot already clears what is left.
  - A unit of its own, ordered so that at shutdown it stops after the agent has stopped and before volumes, LVM and the network go down, with a stop timeout above the largest stop grace. Nothing ties it to the agent's unit, so restarting or upgrading the agent drains nothing.
  - `install.sh` installs and enables it, keeps it out of the units an upgrade restarts, and stops it before `agent clean` on `remove`.
- **Done when:**
  - `PASS 2.1.1 a reboot: Postgres's log ends with its shutdown line, the next start replays nothing, and the rows are there`
  - `PASS 2.1.2 an agent restart and an install of a new binary stop no instance: each execution's identity is the same after as before`
  - `PASS 2.1.3 a workload that ignores the stop is killed at its stop grace, and the shutdown is not held longer than the largest grace`
  - `PASS 2.1.4 drain run beside a live agent refuses and stops nothing`
- **Seed, release, node protocol.** None.
- **Decision.** The drain belongs to a unit, not to the agent's own handling of a stop signal (decision 17).

#### 2.2 A job that exits 0 ends

- **Why.** Fact 1. `lifecycle: job` is accepted and an instance has a `done` state (`seed.go:278`), but any end restarts the instance with backoff. [stage2.md](stage2.md) says a failure is "any end of a service, or a job's non-zero exit", so this is a gap against that plan.
- **Built.** In the instances controller, a job's exit 0 ends the instance as `done` with no restart, and the changeset's outcome converges. A non-zero exit keeps today's backoff. If it lands with the hold's release, this slice is its PASS lines only.
- **Done when:**
  - `PASS 2.2.1 a job that exits 0 runs once: one generation, state done, no backoff, and its outcome converged`
  - `PASS 2.2.2 a job that exits 1 is restarted with backoff, and its diagnosis carries its last lines`
  - `PASS 2.2.3 a job applied again unchanged does not run again; a job changed runs once more`
- **Not in this slice.** Order between jobs, and a job that runs before a service starts (3.2 has the step inside one workload).

#### 2.3 A release raised under the running app

This is recoverable.md's steps 2.1 and 3.1: the release with the hold is raised on a machine where the app runs, and the app's rows and secret are there afterwards. It is listed so the order is plain: tier 2's "surviving a release" is met there, not by a slice of this plan.

#### 2.4 The first app with real data, at its real name

- **Built.** Nothing in the binary. The cutover script gains `restore NAME FILE`: it holds the app's workloads but the database ([recoverable.md](recoverable.md), B1), puts the dump on the dumps volume, restores it from the dump workload over the network into the live database, compares row counts, and lifts the hold. The dump reaches the volume by root's copy on the node until 3.3 is built; the script says so each time (decision 18).
- **Done when:**
  - `PASS 2.4.1 the app is held: its instance is stopped and view says held; the database runs`
  - `PASS 2.4.2 production's dump is restored; every table's row count equals the dump's; the plan of the lift names what starts`
  - `PASS 2.4.3 after the lift a real account signs in at the test name and reads its own data`
  - `PASS 2.4.4 the move back was rehearsed once: this build's newest dump restores into a scratch database on production's side, with equal counts`
  - `PASS 2.4.5 cut: the real name answers from this build; a write made there is in the next dump`
  - `PASS 2.4.6 a reboot and a release after the cut: the same account, the same rows, no row lost between the last write and the stop`
- **Could go wrong.** In shadow on real data the app may act on the outside world: send a notice, call another service. **Guard:** in shadow its `outside` list holds only what the check needs, and the node's fence refuses the rest.

### Tier 3: every web app with Postgres that can move, backups off the machine, a week

#### 3.1 Backups that leave the machine, and the drill from the outside copy

Kept from the first version (old slice 8).

- **Built.** The sealed control-plane backup and each app's dumps are copied to a target off the machine that the owner names, encrypted to a key the owner holds: the secrets file in a backup is sealed, and the rest names everything the home runs. The example's dump workload already POSTs each dump when given an address. A file on the target records the last success, for production's monitoring to read. The restore check the shadow run added (restore the newest dump into a scratch database, compare counts) becomes part of `examples/postgres`.
- **Done when:**
  - `PASS 3.1.1 after one period the target holds the control-plane backup and each database's newest dump, and none opens without the owner's key`
  - `PASS 3.1.2 the drill on a fresh machine, from the outside copy only: control plane restored, node enrolled, volumes replaced empty, dumps restored, a person signed in, each step timed`
  - `PASS 3.1.3 beside the live install, the restored control plane is held: it writes no DNS record and orders no certificate while the live one serves`
  - `PASS 3.1.4 with the target unreachable for two periods the dump workload says so in its diagnosis, and the age file is not advanced`
- **Needs the owner.** The target and a credential that may only write to it. A copy of the secrets root key in the owner's password manager: without it an outside backup restores nothing.

#### 3.2 What the second app needs

Four small changes, each a seed and node protocol change, gathered into one release. Each is built only when the app next in line needs it (decision 19).

| Part | What | Why |
|---|---|---|
| A pull credential | `workload.pull` names a secret; the node pulls with it from memory | Several of the home's images are private. It also serves a public registry that limits anonymous pulls |
| A route by path | `route.path`, a prefix; the longest match wins | One page sends some paths to an app |
| Steps before the main process | `workload.before`: commands run to completion in the same sandbox, in order, before `command`; a failed step is a diagnosis that names it and keeps its output | Fact 2: a migration |
| An environment value from a secret | A `template` on a secret delivered to the environment, with the value URL-encoded where the template says | Fact 3: a database address |

- **Done when:**
  - `PASS 3.2.1 a private image is pulled with the declared secret; without it the diagnosis says the registry refused, and the credential is in no log and no file on disk`
  - `PASS 3.2.2 two routes on one host: a path under the prefix reaches the second workload, every other path the first`
  - `PASS 3.2.3 a workload with a before step: the step's output is in the log before the main process's first line; a step that exits 1 keeps the main process from starting, and the diagnosis names the step`
  - `PASS 3.2.4 the first app declared with a before step and a template, and no wrapper: plan shows the template with no value, and the app starts with no failed try`
  - `PASS 3.2.5 the release was raised on the standing install with the first app's real data kept`
- **Not in this slice.** Order between workloads. A step still retries until its database answers.

#### 3.3 A file into and out of a volume

Kept from the first version (old slice 7). `nextgen volume put` and `get`, a stream over the node's session, for a workload that is held or not running.

- `PASS 3.3.1 a dump put into a dumps volume has the same SHA-256 when read back with get`
- `PASS 3.3.2 put to a volume whose writer runs is refused, and names the writer`
- `PASS 3.3.3 another tenant's token is refused, and nothing was written`

#### 3.4 The apps, one by one

Each app repeats 2.4: shadow on last night's dump, hold, restore, lift, check, cut, with the move back rehearsed once. The least missed goes first. The shadow step also checks three things the sweep found: every path the app writes data to is a declared volume; it listens on `::`; and its image unpacks.

- `PASS 3.4.N.1` to `3.4.N.6`, as 2.4's lines, for app N.
- `PASS 3.4.N.7 after a restart the app has every file it wrote before it: nothing it needs was in its root`

**What cannot move,** kept from the first version: a page for a device that cannot speak TLS. A route is never served without TLS ([ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md)). It stays on production, as a measured answer.

#### 3.5 The week

Changed from the first version, which asked for no fresh store inside the week. A release raised inside the week is now part of the test.

- `PASS 3.5.1 a probe on a second machine asked every real name once a minute for seven days; the answers are kept, and each gap is explained`
- `PASS 3.5.2 one reboot inside the week: every database stopped cleanly, and the time from power-on to every name answering is written down`
- `PASS 3.5.3 one release raised inside the week with a fresh store: every app's rows and secrets are there, the certificate was not ordered again, and the time the names did not answer is written down`
- `PASS 3.5.4 the restore drill from the outside copy ran inside the week on another machine and disturbed nothing`
- `PASS 3.5.5 the report lists every app that moved, each that did not and why, and what the week cost in memory and disk`

### Tier 4: media, game servers and home automation, on two nodes

Each slice here gets its own plan when it is next; its shape is taken from the experiment, not declared ahead. Sizes are guesses.

#### 4.1 Two nodes

[scheduler.md](scheduler.md), slices 1 to 4: a placement refers to its node, capacity and fit, the rate and why not placed, a lost node's instances placed again. Then a path between the two nodes on one link, not encrypted (decision 8): the control plane tells each node its peers' instance addresses, each node routes to them and applies its rules at both ends, and the gateway reaches an instance on the other node.

- `PASS 4.1.1 a workload that does not fit on the first node is placed on the second, and view says why`
- `PASS 4.1.2 a route on the first node's gateway serves an instance on the second`
- `PASS 4.1.3 a call between workloads on different nodes is allowed when declared and refused when not, at both ends`
- `PASS 4.1.4 the second node is powered off: what-if said what would happen, and that is what the controllers decide`
- `PASS 4.1.5 an instance with a Pinned volume on the lost node waits for it by name and is not started empty elsewhere`

What "lost" means is decided there: today a silent node changes nothing until `node remove` (decision 20).

#### 4.2 Images with zstd layers

The agent's unpack fails on them. Either the pull converts the layers, as the sweep's script did, or the unpack tool is replaced.

- `PASS 4.2.1 an image with zstd layers runs, and its files have the digests of the image's own`

#### 4.3 A declared scratch directory

`workload.scratch`: a list of paths, each a directory in memory owned by the workload's user, counted in its memory. It is what the root rule's option (a) needs.

- `PASS 4.3.1 an image whose init refuses a /run owned by root runs as a fixed user with /run declared as scratch, and listens on ::`
- `PASS 4.3.2 what is written to scratch counts against the workload's memory, and plan says so`
- `PASS 4.3.3 a scratch path at or under a mount, a secret or a declared file is refused at plan`

#### 4.4 Shared volumes

As [ADR 0006](../../../docs/adr/0006-volume-classes.md) has them: an export declared once with one owner, attached whole or at a path inside, read-only or read-write. From [x1](../../x1-nfs-hard-links/README.md): it works only on an export that maps every request to the volume's owner, or does not squash root; on a root-squashing export a sandbox cannot write.

- `PASS 4.4.1 two workloads on one Shared volume: one links, renames over and unlinks the other's file, and the file's owner is the volume's`
- `PASS 4.4.2 an export that squashes root is refused when the volume is first attached, with the export's condition named`
- `PASS 4.4.3 a read-only attachment cannot write, and the plan lists every workload that can write and at which path`
- `PASS 4.4.4 the two workloads on different nodes see each other's new file within the bound the plan states`

#### 4.5 An exit

As [ADR 0023](../../../docs/adr/0023-networking.md), part 10, rewritten from [x2](../../x2-wireguard-exit/README.md): a tunnel the node holds, with routing rules and firewall rules on the workload's interface. The VPN client image is not moved. No forwarded port at first (decision 21).

- `PASS 4.5.1 a workload that declares the exit reaches the internet from the provider's address, for IPv4 and for name lookups`
- `PASS 4.5.2 with the tunnel down nothing leaves: no packet from the workload is seen on the node's own link`
- `PASS 4.5.3 with either layer removed by hand, the other alone still lets nothing out`
- `PASS 4.5.4 the plan of the workload says its only way out is the exit, and the provider's key is in no log`

#### 4.6 UDP ports and a raw route

`ports[].protocol` gains `udp` and a port gains a range end; a route by port on a gateway; one gateway object for each address a world must keep, since a route never gets an address of its own (ADR 0025). Worlds are always on (decision 10). [x3](../../x3-udp-wake-hold/README.md) showed that a first datagram can be held while a server wakes; that result goes to a rewrite.

- `PASS 4.6.1 a UDP client on the home network reaches a game server through the gateway's address and port, and the server sees traffic from the gateway`
- `PASS 4.6.2 two worlds at two gateway addresses on one node each answer on the same port`
- `PASS 4.6.3 a world's volume holds its data across a restart and a reboot`

Anything reachable from the internet waits for the owner's word.

#### 4.7 An attached network

As ADR 0023, part 11, and [x4](../../x4-second-interface/README.md): a `network` object an admin declares; a workload's attachment with a fixed address and hardware address; the interface made in the workload's namespace before the sandbox starts. The node must speak for the sandbox's group joins and give it routes for multicast.

- `PASS 4.7.1 the hub's instance has the declared address and hardware address on the devices' network, and keeps both across a restart`
- `PASS 4.7.2 discovery by mDNS and SSDP works both ways, also behind a switch that snoops group membership`
- `PASS 4.7.3 nothing crosses between the attached network and the cluster interface, and the plan says in words that the call rules do not cover the attached network`

#### 4.8 A device on a node

Gated on the GPU experiment, which has not run. If it says no, the classes that need the card have their measured answer and stay on production.

- `PASS 4.8.1 a workload that needs the device is placed only on the node that has it, and decodes video on it`

#### 4.9 Tier 4's services, class by class

Each service moves as in 3.4, after its slice. The way back for home automation is not production: it is the machine the hub runs on today.

- `PASS 4.9.N.1 the service runs in shadow as a fixed user, with no added capability, listening on ::`
- `PASS 4.9.N.2 its real use works: a file imported by a hard link, a download through the exit, a device paired, a player joined`
- `PASS 4.9.N.3 it comes back after a reboot of its node`

### Tier 5: the platform pieces

No slice. They stay on production. What this build replaces with its own controllers, for the tiers that move: the certificate manager, the DNS writer, the gateway controllers, the secrets operator and the database operator. What the moved tiers still use from production: its monitoring, to probe this build's names and the age of its backups, and its alert chain.

## What each tier needs from the owner

Kinds of thing only. Each has a default that is in force until the owner says otherwise.

| Tier | What | The default without it |
|---|---|---|
| 1 | A DNS API token that may edit the one zone, for the certificate's challenge | Test names, reachable from the laptop only |
| 1 | One client registered at the identity provider, with this build's one redirect address | The test provider |
| 1 | A fixed address for the machine: the gateway's address is a lease today | The install is brought up again if it changes |
| 1 | A rule that lets the children's network reach the gateway | Family pages reachable from the main network only |
| 1 | Yes or no: names once guarded by their network go behind sign-in | Yes |
| 1 | Each name's record change in the home's resolver | The owner's, each time |
| 2 | A dump of the first app's real data, and a yes to one copy with nightly dumps for it | The app runs with a fresh, empty database |
| 2 | The app's secret values, entered once | Generated values, for a fresh database |
| 3 | Memory for the machine: 12 to 16 GiB carries the apps that can move | 4 GiB: one or two apps |
| 3 | A backup target off the machine with its own write credential, and a copy of the secrets root key in the owner's password manager | Backups stay on the machine's own disk |
| 3 | A pull credential for the private images | Public images only |
| 3 | For each app: a dump, a yes to one copy, its secrets; the order of the apps; whether the identity provider itself moves | Each app waits |
| 4 | A second machine, and which one leaves production first | One node |
| 4 | An export of the shared files to the nodes, set to map every request to one owner | Class 4 waits |
| 4 | The VPN provider's tunnel credentials | The download client waits |
| 4 | The GPU for an experiment: production's camera recorder holds it today | The experiment is not run |
| 4 | The devices' network on a node's port; the day of the hub's move; the radio board's allow list | Home automation waits |
| 4 | Port forwards at the home's router, and the word for anything reachable from the internet | Game servers on the home network only |
| 5 | Nothing | |

## Decisions

Decisions 1 to 14 are the first version's, each marked **kept**, **changed** or **overturned**. Decisions 15 to 22 are new, each marked as design or code, and each is the owner's to overturn.

### 1. The real cutover is the first class 3 app. **Changed.**

The order it argued for stands and is now the Direction's: pages and proxies first, then one app with data. The freeze it was ordered against is gone, and so is the phrase "the real cutover".

### 2. The freeze is "compatible changes only", shown by a drill. **Overturned by the owner, 11 December 2026.**

There is no freeze. A release may need a fresh store, and releases 3 to 6 each did. What stands in its place: every seed change is a release; a fresh store adopts the machine's volumes, secrets, certificate and records ([recoverable.md](recoverable.md)); the release compiler's compatible path is not relied on and is not drilled. Upgrades in place are left to a rewrite.

### 3. Declare ahead, refuse at plan. **Overturned by the owner, 11 December 2026.**

A kind's shape is declared in the slice that needs it, after its experiment. The first version's own class 4 shows why: its exit was a workload, and the experiment made it a tunnel the node holds.

### 4. Config files are inline in the workload and copied to the placement. **Kept.**

Cost, as before: every placement writes the files to the log again. It follows `docs/design.md`, "Configuration files are part of the workload", and departs from it in carrying a small binary file inline, because artifacts are not built.

### 5. A class 2 proxy is a workload. **Kept.**

One stock proxy image for each destination, with `outside`. About 64 MiB each; the sweep measured a stock web server at 24 MiB at rest.

### 6. One gateway; names once guarded by their network become `signed-in`. **Kept, with decision 16.**

The owner's default is yes. Cost: those names need the provider to be up.

### 7. One copy of each database, with nightly dumps. **Kept.**

The owner says yes for each app. Added from the shadow run: the dump workload also restores its newest dump into a scratch database and compares counts, which loads the live Postgres for some seconds each time.

### 8. The path between nodes is routes on one link, not encrypted. **Kept.**

It now serves tier 4 only. It departs from ADR 0023, whose network between nodes is encrypted; the mesh is left to a rewrite.

### 9. Work on a timer stays a looping service. **Kept.**

With 2.2, a one-time job can also be applied once and end.

### 10. Nothing wakes. **Kept.**

Scale to zero as a feature is left to a rewrite. The experiment on holding a first datagram is kept for it.

### 11. Class 6 stays, and the OIDC provider moves last or not at all. **Changed.**

Class 6 is tier 5: not run on the Go build, by the Direction, no longer by this plan's choice. The provider part is kept. The sweep found the provider's image runs as its own user once it has its key and a volume for its data.

### 12. The home's declarations live in a private folder. **Kept.**

It exists, with an apply script, since the shadow run. `scripts/home-cutover.sh` takes that script's place in the tree.

### 13. The trial machine is the home's first node. **Kept.**

It is already marked live by the standing install.

### 14. The week is measured from a second machine. **Kept.**

### 15. One release for each batch of seed changes, raised under what runs. **New: for the owner to overturn. Code.**

- **Options.** (a) Seed changes are gathered into one release for each tier, and each release is raised on the standing install with adoption. (b) A release for each slice.
- **Recommended: (a).** Each raise stops every name for the length of a re-apply, ends every sign-in session, and leaves the store's history with the old store. Fewer raises cost less, and each one is still a recovery shown on real data.
- **Cost.** A slice whose seed change is ready waits for the others in its batch.

### 16. A route narrowed to groups comes in tier 1. **New: for the owner to overturn. Design.**

- **Options.** (a) Build `route.groups` before any name once guarded by its network moves. (b) Move those names behind plain `signed-in`. (c) Keep those names on production until tier 3.
- **Recommended: (a).** With (b), a console's name opens to every account at the provider, on a gateway every home network reaches. That is weaker than the network guard it replaces for those accounts.
- **Departs from** ADR 0025 only in adding text: a route narrowed to groups is not in it.

### 17. The drain at shutdown is a unit of its own. **New: for the owner to overturn. Design.**

- **Options.** (a) A separate unit runs `nextgen agent drain` at shutdown. (b) The agent drains when it is stopped while the system is stopping. (c) Sandboxes are run detached, so the system's last signal reaches each process.
- **Recommended: (a).** It keeps home-trial.md's rule that systemd is packaging only: the units decide when, and the binary offers the command. An agent restart still stops nothing. (b) makes the agent ask systemd a question. (c) still stops instances after the volumes and the network are gone.
- **Cost.** A machine shutdown takes up to the largest stop grace longer.

### 18. Real data goes in through the dump workload; no process is run in an instance. **New: for the owner to overturn. Design.**

- **Options.** (a) A restore runs from the dump workload's sandbox, over the network, with the app held. (b) Build `nextgen exec`: a process run in an instance, with its input and output streamed through the API.
- **Recommended: (a).** It was shown, and it needs nothing built. (b) is a new way into every instance, with its own permission and record; `docs/design.md`'s job interface is "launch, watch, read logs, read the exit status, cancel", and has no such step.
- **Cost.** The dump reaches the dumps volume by root's copy on the node until 3.3; a person cannot look around inside a running instance at all.

### 19. Steps before the main process, and an environment value from a secret, wait for a second app. **New: for the owner to overturn. Design.**

- **Options.** (a) The first app keeps its wrapper; both are built in 3.2 when a second app needs them. (b) Build both now.
- **Recommended: (a),** the default in force. One app is not enough to fix either shape.
- **Departs from** `docs/design.md`, which has ordering between jobs ("this job after those") and no step inside a workload. `before` is new text if it is built.

### 20. What a silent node means is decided with the scheduler, at tier 4. **New: for the owner to overturn. Design.**

Today nothing is moved and no diagnosis opens until a person runs `node remove`. On one node that is right. On two it decides whether "placed again when a node is lost" is automatic. [what-if.md](what-if.md) gives the answer in advance either way.

### 21. An exit has no forwarded port at first. **New: for the owner to overturn. Design.**

ADR 0023 leaves it open. Option B there: no forwarded port. Cost: the download client is slower, or cannot accept connections. Option A is built if the measured cost is too high.

### 22. The strict rules stay, and each service is changed by its declaration. **New: for the owner to overturn. Design.**

The three recommendations under "The strict rules, and what each costs". Together they move every counted service but the camera recorder, with one small slice (4.3) and an exit that the design already has. Overturning for a declared list of capabilities is one M slice and one experiment.

## What could go wrong

1. **A raise at a real authority orders the certificate again.** Until recoverable A3, each fresh store makes a new account and a new order, and a real authority limits duplicate certificates. So 1.5 waits for A3, or no release is raised while a real certificate is held.
2. **`signed-in` admits everyone the provider knows.** Decision 16. Until 1.3 is in, no name once guarded by its network is cut.
3. **Data written to the image's root is lost at a restart.** The root is writable, capped at 512 MiB, and belongs to one execution. Sixteen of the 35 images in the sweep write to a path they do not declare. An app that keeps data there looks well until its first restart. Step 3.4.N.7 is the check.
4. **A database ends a reboot without a checkpoint** until 2.1 is installed. Postgres recovered each time so far. No real data moves before 2.1.
5. **A raise pulls every image again.** recoverable.md's `fresh` sets the store's directory aside, and the image cache lives beside the store. With some dozens of images and a public registry that limits anonymous pulls, a raise could stall on the registry. The cache should be kept in place across `fresh`; this was read from the plan's text, not from A1's code.
6. **A raise ends every session and forgets history.** People sign in again, tokens are new, and `get --at` an earlier index answers only in the store set aside. This is the stated cost of no freeze, met at each release in the week.
7. **Memory is both the reservation and the limit.** The machine has about 4 GiB. An app and its Postgres and its dump workload reserve 1.25 GiB as first declared, and about 0.75 GiB if each is cut to what it used. Ten apps do not fit until the owner gives memory.
8. **A write lands on production after a cut.** The home's resolver holds the old record for five minutes. The owner accepts that for each app or stops the old app himself.
9. **An app starts before its database.** There is no order between workloads. An app that does not retry fails and is restarted with backoff, which works and is slow; with 3.2 the retry is in a declared step.
10. **A wrapper drifts from its image.** Until 3.2 the first app's declaration holds a copy of the image's own command. An image upgrade that changes it starts the old command.
11. **A private page or app cannot be tried at all** until 3.2's pull credential. Several of the home's services were not in the sweep for this reason, so their rule costs are unknown.
12. **Shared files over NFS keep four defects** the experiment found: leftover files that hold data until a sandbox stops, locks that do not reach between sandboxes, a `close` that drops an out-of-space error, and a stale handle on a reused inode over two mounts. Class 4 runs with them or has its measured answer.
13. **The camera recorder has no path.** It fails the root rule with every change tried, and its real use needs the GPU experiment. It may be the first service whose answer is "stays on production".
14. **The trial machine is one disk.** Until 3.1, the control-plane backup, the dumps and the data are on it together.

## What this plan does not cover

- The plan of each tier 4 slice. Each is written when it is next, from its experiment.
- The mesh, replication, Portable volumes, a second control-plane member, scale to zero, serverless Postgres, rollback, the agent's write token, the MicroVM class, upgrades in place, the export bundle. The Direction leaves them to a rewrite.
- Continuous archiving of a database's log.
- Delivery from a repository, and deleting what a file no longer declares.
- Turning production off, or moving any machine out of it. Those are the owner's.

## What would change the ADRs

- **ADR 0013.** A declared scratch directory (4.3) is new text. If decision 22 is overturned, the closed list of capabilities it already names gets a first shape.
- **ADR 0020.** Nothing now. The first version would have added a shown upgrade in place; that is dropped.
- **ADR 0023.** Decision 8 adds an unencrypted path between nodes on one link, as a stated departure. Decision 21 takes option B of its open choice on a forwarded port, for now.
- **ADR 0025.** A route by path prefix and a route narrowed to groups are new text.
- **`docs/design.md`.** Decision 4 gives "files are part of the workload" a first shape and a cap. Steps before the main process (3.2) are new text beside its ordering of jobs.

## Not verified

- No code was run for this plan. The two runs it leans on were each one run on one machine, and their notes are kept outside the repository; the sweep's public write-up is linked above.
- The sweep's counts for the home are of public images only, tried under runsc directly and not under this build's agent. Four IPv6 settings and the s6 images under a declared scratch directory were not run in the build.
- That an init of the s6 kind runs with declared capabilities under gVisor (option (b) of the root rule) was not run anywhere.
- Whether a Pinned volume mounted at `/run` would serve in place of a scratch directory. It would need no build; it was not tried.
- What recoverable A1's `fresh` does with the image cache, and whether a fresh store's raise keeps the gateway's address and the node's enrolment, were not read: A1 is being built.
- Whether the hold's release also carries the job fix (2.2).
- Whether two gateway objects serve on one node (4.6 needs it).
- The memory the home's apps need together. 12 to 16 GiB is a guess from one app's figures and the sweep's single readings.
- The logs slice's facts about what the agent keeps of an ended execution were read at the first version's commit and not read again.
- Which of the private images listen on IPv4 only, start as root or write to their root. Shadow finds out.
- The GPU experiment's answer.
