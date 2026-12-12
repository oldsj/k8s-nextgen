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

## Build log: 2.1, a clean stop at machine shutdown (part one, the laptop)

Built on `638a6f5`. One builder, in its own worktree; nothing committed. Part one is the code, the unit and what the laptop can show. Part two, the PASS lines 2.1.1 to 2.1.4, needs a Linux machine that may be rebooted, and has not run.

### What was built

- **`nextgen agent drain [--dir DIR] [--runsc PATH]`**, run as root while the agent is down. It takes the agent's own lock on the state directory without waiting. A live agent holds that lock for its whole life, so beside one the drain says "refusing: a live agent holds DIR" and stops nothing (exit 1). It holds the lock to the end, so an agent started meanwhile cannot take back an execution half stopped. For each record that is started and has no `exit.json`, all at once: if runsc does not run the container it sends nothing; otherwise `runsc kill TERM`, a wait of up to that execution's stop grace (from the assignment in its record, 10 s when none), then `runsc kill KILL` and a wait of up to 3 s. It prints one line per execution ("stopped in 412ms (its grace 10s)", "killed after its grace of 10s; ended 10.2s after TERM", "not running", or "had not ended 3s after the KILL") and a total. It exits 1 if one did not end. It is the agent's own direct stop (`stopDirect`) without the cleanup, which the next boot does.
- **`nextgen-drain.service`**: oneshot, `RemainAfterExit=yes`, `ExecStart=/bin/true`, `ExecStop=nextgen agent drain`, `Before=nextgen-agent.service`, `After=blk-availability.service local-fs.target lvm2-monitor.service network.target`, `TimeoutStopSec=320`, `WantedBy=multi-user.target`. No `Requires=`, `Wants=`, `BindsTo=` or `PartOf=`. The agent's unit gained `Wants=nextgen-drain.service` in the fix round below, a start only.
- **`install.sh`** installs the unit file with the others, enables it, and starts it after the restart of the units, with `start`, which does nothing to an active unit. The unit is in a variable of its own, `DRAIN`, not in `UNITS`, which install restarts. `remove` stops and disables it after the agent's unit and before `agent clean`, so a removal now stops each instance within its grace before it kills what is left.
- **`scripts/drain.sh`**: L1, L2 and L3 on the laptop, and a SKIP for 2.1.1 to 2.1.4.

### Files

- `internal/agent/drain/drain.go` (new): `Run`, `Options`, the `Sandbox` interface (`sandbox.Runsc` has both methods). No build tag, so its order is tested on the laptop.
- `internal/agent/drain/drain_test.go` (new): `TestOrder` and `TestRefusesBesideAgent`, against a fake runsc in Go.
- `cmd/nextgen/agent.go` (`agentDrain`, the `drain` case) and `cmd/nextgen/agent_usage.go` (the usage line).
- `scripts/home-trial/nextgen-drain.service` (new); `scripts/home-trial/install.sh` (the units' install, enable, start and remove lines, and the header); `scripts/home-trial/nextgen-agent.service` (one comment).
- `scripts/drain.sh` (new).

Not touched: `internal/kinds/seed.go`, `internal/kinds/release.go`, `internal/controllers`, `internal/secrets`, `internal/nodeproto`, the release number, any pin, `install.sh fresh`, `scripts/home-stand.sh`, `scripts/recoverable.sh`.

### The order at shutdown, and what was checked

systemd.unit, `Before=` and `After=`, read from systemd's own `man/systemd.unit.xml`: "When two units with an ordering dependency between them are shut down, the inverse of the start-up order is applied. I.e. if a unit is configured with After= on another unit, the former is stopped before the latter if both are shut down." Ordering is "independent of and orthogonal to" `Requires=` and `Wants=`, so ordering alone ties no restart of one unit to the other. So:

- `Before=nextgen-agent.service`: the drain stops after the agent has stopped. Checked against the text above.
- `After=network.target`: systemd's `docs/NETWORK_ONLINE.md` says its "primary purpose is for ordering things properly at shutdown: ... any unit that has After=network.target can be sure that it is stopped before the network is shut down".
- `After=local-fs.target`: systemd's `src/core/mount.c` (`mount_add_default_ordering_dependencies`) gives every local mount unit that is not `nofail` the orderings `Before=local-fs.target` and `Before=`/`Conflicts=umount.target`. That includes a mount systemd learns of from `/proc/self/mountinfo`, as it learns of the agent's volume mounts. So at shutdown local-fs.target stops before the volumes are unmounted, and the drain stops before local-fs.target. Inference from the source, not run.
- `After=blk-availability.service` and `After=lvm2-monitor.service`: the drain stops before either. That blk-availability's stop unmounted the volumes under running instances is the 11 December investigation's finding. Its unit file (from lvm2) was not read for this part. Part two reads it on the machine (`systemctl cat blk-availability`, `systemctl show -p After,Before nextgen-drain`) and checks the order in the shutdown's journal.
- Both units have default dependencies, so the shutdown transaction stops both (`Conflicts=shutdown.target`), which is when the inverse order applies. The sandboxes' cgroups are under `/sys/fs/cgroup/nextgen`, outside every unit, so no unit's stop signals them before the drain. The supervisors stay in the agent's cgroup after it stops (`KillMode=process`).

### Differences from the plan, and why

1. **The drain is a package of its own**, `internal/agent/drain`, not a function in `internal/agent/agent`, whose files are all Linux only. Its order is then tested on the laptop against a Go fake, the cheap form of the fake runsc the brief offered.
2. **The drain also asks runsc whether the container is gone**, every 500 ms, besides reading `exit.json` every 50 ms. `stopDirect` reads only `exit.json`. Without the question, a container whose supervisor died before the drain would hold the shutdown for its full grace and 3 s more, though nothing runs.
3. **A record not yet started (preparing) and one with `exit.json` are left alone.** A record with no assignment is stopped with the 10 s default grace. The plan says "each execution that has not ended".
4. **`TimeoutStopSec=320`**, from the seed's largest `stop_grace` (300 s) and the drain's 3 s after KILL. L2 reads the seed's maximum, so a raised maximum fails the script until the unit follows.
5. **`remove` drains before `agent clean`** (the plan: "stops it before agent clean on remove"). A removal then takes up to the largest grace in use.

### Shortcuts

- Every running execution costs one `runsc state` at the start of the drain and one every 500 ms while it waits.
- The drain prints to the journal through systemd; nothing else records it.

### Pins

None changed. No seed change, no release raise, no node-protocol change.

### Results (part one)

From `experiments/first-build`, on the laptop, base `638a6f5`.

- `bash scripts/drain.sh`: PASS L1, PASS L2 ("waits 320 s, above the largest grace of 300 s"), PASS L3, SKIP 2.1.1 to 2.1.4, PASS.
- `nice -n 19 go test -p 2 -count=1 -v ./internal/agent/drain`: `TestOrder` (0.53 s) and `TestRefusesBesideAgent` pass. `TestOrder` has seven records: one that ends 100 ms after TERM with a 2 s grace (TERM only); two that ignore TERM with a 400 ms grace (KILL between 400 ms and 1.1 s after TERM, both done within 850 ms in all); and one preparing, one started with `exit.json`, one ended and one runsc reports stopped, to which nothing is sent.
- `scripts/precheck.sh scripts/drain.sh`, NEXTGEN unset: build 4 s, vet 1 s, imports, stage1 52 s, stage1-symlink 52 s, drain 2 s, PRECHECK PASS.
- `GOOS=linux go build ./...` and `GOOS=linux go vet ./...`: clean. `gofmt -l cmd internal`: nothing.
- **Each new sub-step broken once**, run through `scripts/drain.sh`, and restored:
  - L1, KILL without the grace (`waitEnd(o, r, 0)`): FAIL, "db (obeys TERM): sent TERM, KILL, want TERM only" and "stub1: KILL 11µs after TERM".
  - L1, the lock's refusal ignored: FAIL in `TestRefusesBesideAgent`, "Run beside a live agent = 0, want 1", with five signals sent.
  - L1, one execution after another (`wg.Wait()` inside the loop): FAIL, "drain took 1.07s: the stops did not run at once".
  - L2, `After=nextgen-agent.service` in place of `Before=`: FAIL, "Before= is '', not nextgen-agent.service".
  - L2, `TimeoutStopSec=300`: FAIL, "not above the largest stop grace (300000 ms) and 3 s".
  - L2, `blk-availability.service` left out of `After=`: FAIL, "After= lacks blk-availability.service".
  - L3, `systemctl restart $UNITS $DRAIN`: FAIL, "install.sh restarts the drain".
  - L3, the drain before the agent in remove's loop: FAIL, "remove does not stop the drain after the agent".

### Limits

- **Nothing here ran on Linux.** The real runsc, the unit's order at a real shutdown, Postgres's log and the agent's next start are part two.
- **A drain without a reboot leaves exits that the agent reports as exits.** After `systemctl stop nextgen-drain` and an agent start on the same boot, each execution has `exit.json` with code 143 or 137. The agent takes it back as exited, not stopped, so the controller sees a failure and starts a new execution. After a reboot the new boot ID ends every execution anyway, as before.
- **`systemctl stop nextgen-drain` beside a running agent refuses**, by design (2.1.4). systemd counts the unit stopped all the same: `failed`, result `exit-code`. A drain by hand that stops instances (the agent stopped first) leaves it `inactive`; a drain killed at its `TimeoutStopSec` leaves it `failed`, result `timeout`. **In each case the unit drains nothing at a shutdown until it is started again.** The agent's next start, a restart included, starts it (its unit has `Wants=nextgen-drain.service`; the fix round below), and so do `systemctl start nextgen-drain`, `install.sh install` and the next boot. So a person who stops the drain by hand and leaves the agent running should run `systemctl start nextgen-drain` after; `systemctl is-active nextgen-drain` says which state it is in.
- **A `runsc state` that fails for a reason other than a missing container** counts as gone, and the drain stops waiting for that execution.
- **Only `TimeoutStopSec` bounds the shutdown.** A workload that declares a 300 s grace holds a shutdown up to 300 s.

### For part two and for the other builders

- **`install.sh fresh`** (another builder's) stops the units and then runs `agent clean`, which sends KILL. To stop Postgres cleanly there too, fresh would run `systemctl stop nextgen-drain` after the agent's unit is stopped and before `agent clean`. The install that fresh calls starts it again.
- **`scripts/home-stand.sh`** needs nothing to work: `down` goes through `install.sh remove`, which now drains, and `up` through install, which starts the unit. Its status lines (`systemctl is-active` and `is-enabled` of the units) could name `nextgen-drain` too.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). `remove` drains before `agent clean`**, so a removal takes up to the largest grace in use. To overturn: leave the drain out of remove's loop and stop it after `agent clean`.
2. **New: for the owner to overturn (code). The drain counts a container that runsc no longer runs as ended**, without `exit.json`.
3. **New: for the owner to overturn (code). `TimeoutStopSec` is fixed at 320 s**, the seed's largest grace and 3 s, rather than computed from what runs.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for a documents pass, after part two. **`docs/design.md`**, and the ADR that holds the node agent's packaging (home-trial.md's rule that systemd is packaging only):

> **A machine shutdown stops each instance within its stop grace.** A unit of its own, ordered after the agent's and before the volumes, LVM and the network, runs `nextgen agent drain` when it stops: TERM to each execution, KILL after its grace. Restarting or upgrading the agent drains nothing. Cost: a shutdown takes up to the largest stop grace in use longer.

**`CONTEXT.md`**: **Drain** may want an entry:

> **Drain**:
> The clean stop of every instance on a node at machine shutdown, by `nextgen agent drain`.
> _Avoid_: evict, cordon (Kubernetes words for moving work off a node, which a drain does not do)

### The invariants the steps prove

1. **The drain never sends KILL before an execution's own stop grace has passed** (L1).
2. **Beside a live agent the drain sends nothing** (L1, at the unit's level; 2.1.4 on a machine in part two).
3. **An upgrade never restarts the drain**, so it never drains (L3; 2.1.2 on a machine in part two).
4. **At shutdown the drain stops after the agent and before the volumes, LVM and the network** (L2 for the unit's lines; the journal in part two).

### The feature-table sentence

No row was given. Proposed: "A machine shutdown stops every instance within its stop grace, after the agent and before the volumes go: Postgres ends a reboot with its shutdown checkpoint."

## Build log: 2.1, part two (a machine, rebooted)

Same worktree, same base. Nothing in the drain, the unit or `install.sh` changed for part two; `scripts/drain.sh` gained its machine part.

### What was built

- **`scripts/drain.sh` with `DRAIN_SSH` and `DRAIN_DEV`**: after L1 to L3 it builds the Linux binary, copies it with the script, `scripts/home-trial` and `examples/postgres` to `/var/tmp/drain-src` on the machine, and runs itself there as root in three phases. **before**: a volume group on `DRAIN_DEV` (an empty disk: a loop device would not come back by itself after the reboot), `install.sh install`, Postgres and its Pinned volume from `examples/postgres` with 1000 rows, and a stub that ignores TERM with a 5 s stop grace; then 2.1.2, 2.1.4 and D1. The laptop then reboots the machine and waits for a new boot ID. **after**: 2.1.1 and 2.1.3 from the journal of the boot before and the agent's state. **clean**, pass or fail: `install.sh remove --purge`, the logical volumes, the volume group, `pvremove` and `wipefs -a` on `DRAIN_DEV` (only when this run made the group there), and `/var/tmp/drain-src`; it lists what is left.
- **D1**, a step the plan does not name and the brief does: with the agent stopped, `systemctl stop nextgen-drain` stops Postgres cleanly, and its next start replays nothing.

### Differences from the plan, and why

1. **Postgres's image comes from `mirror.gcr.io/library/postgres:17.12-alpine3.25`**, the same image as `examples/postgres` names on Docker Hub, which refuses anonymous pulls at times. The script rewrites the image in its copy of the declaration; `examples/postgres` is not changed.
2. **Only `pg` and `pg-data` from `examples/postgres`**: the dump workload is left out, so the drain stops two executions with known graces.
3. **The upgrade is `install.sh install` with a copy of the same binary**, not a new build: install replaces the binary and restarts the units either way.

### Results (part two)

One machine: Ubuntu 24.04, amd64, 4 CPUs, 8 GiB, systemd 255 (255.4-1ubuntu8.18), runsc release-20261130.0; `DRAIN_DEV` its empty second disk. Three runs; the third passed whole.

- Run 1 and run 2 failed in the script, not the drain: run 1 read the journal's first line of each kind, and the agent and the drain had been stopped earlier in that boot by 2.1.2 and D1; it also looked for "Unmounting", and systemd logged only "Unmounted" for that mount. Run 2 read the drain unit's journal from run 1's boot (the journal is kept across boots). Both fixed: the last line of each kind, either word, and the drain's journal since this run's start. Run 1's journal already showed the right order at its shutdown.
- **Run 3**, `DRAIN_SSH=… DRAIN_DEV=… scripts/drain.sh` (the alias from `MICROVM_SSH` in `experiments/local.env`): PASS L1, L2, L3, setup, 2.1.2, 2.1.4, D1, 2.1.1, 2.1.3, PASS; clean-up "left on the machine: nothing of this run". The lines it judged:
  - setup: `systemctl show` of the unit: Before= the agent; After= blk-availability.service, local-fs.target, lvm2-monitor.service, network.target.
  - 2.1.2: "took back 2 running, 0 exited, 0 dropped"; after the agent restart and after `install.sh install` again, pg and stub ran the same executions with the same sandbox processes; nextgen-drain active since the same moment, and its journal had no drain line.
  - 2.1.4: "nextgen agent drain: refusing: a live agent holds /var/lib/nextgen/agent (its lock: resource temporarily unavailable); drain stops nothing while the agent runs. …" (exit 1); the same executions and processes after.
  - D1: the journal "… (workload pg): stopped in 311ms (its grace 30s)", "… (workload stub): killed after its grace of 5s; ended 5.043s after TERM"; `systemctl stop nextgen-drain` took 5.1 s; pg's log ended "LOG:  database system is shut down", and its next start's "LOG:  database system was shut down at 2026-12-12 05:45:41 UTC"; 1000 rows.
  - The reboot: back with a new boot ID 11 s after it was asked for.
  - 2.1.1, the journal of the boot before (`journalctl -b -1 -o short-monotonic`), seconds after that boot:

    ```text
    140.017686  Stopped nextgen-agent.service
    140.021044  Stopping nextgen-drain.service
    140.263635  … (workload pg): stopped in 215ms (its grace 30s)
    145.099332  … (workload stub): killed after its grace of 5s; ended 5.049s after TERM
    145.101339  Stopped nextgen-drain.service
    145.101626  Stopped target network.target - Network.
    145.120770  Stopping blk-availability.service
    145.153514  Unmounting var-lib-nextgen-agent-volumes-….mount
    145.160018  Unmounted var-lib-nextgen-agent-volumes-….mount
    145.236391  Stopping lvm2-monitor.service
    ```

    network.target, blk-availability and the volume's unmount each came within 60 ms after the drain stopped: they waited for it. The agent at the new boot: "new boot: dropped 2 executions from the previous boot (node restarted)". pg's log before the reboot ended "LOG:  database system is shut down"; its next start's "LOG:  database system was shut down at 2026-12-12 05:45:59 UTC", with no "not properly shut down", "redo starts" or "automatic recovery"; 1000 rows.
  - 2.1.3: the stub "killed after its grace of 5s; ended 5.049s after TERM"; the drain held the shutdown 5.1 s from Stopping to Stopped, against the stub's 5 s grace and pg's 30 s.
- `blk-availability.service` on the machine (lvm2's): `DefaultDependencies=no`, `Before=shutdown.target`, `After=` iscsi, fcoe and rbdmap only, `ExecStop=/usr/sbin/blkdeactivate -u -l wholevg -m disablequeueing -r wait`, `WantedBy=sysinit.target`; enabled and active. Nothing in it orders it after local-fs.target or after any nextgen unit, which is how it unmounted the volumes under running instances; the drain's `After=` is what holds it now.
- **The break, once, on the machine**: `systemctl start $DRAIN; systemctl try-restart $DRAIN` in install (a form L3's text check does not see): FAIL in 2.1.2, "nextgen-drain was started again: active since 76021572, now 107384939". The instances were not stopped even so: the restarted drain ran beside the live agent and refused. Restored, and `cmp` with the copy kept before the break.
- `scripts/precheck.sh scripts/drain.sh`, NEXTGEN unset, after part two: build 3 s, vet 0 s, imports, stage1 53 s, stage1-symlink 54 s, drain 2 s (L1 to L3 and the SKIP), PRECHECK PASS. `gofmt -l cmd internal`: nothing.
- The machine afterwards: no logical volume, volume group or physical volume; no signature on the disk (`blkid -p` exit 2); no `ip netns`, no `nextgen0`, no unit named nextgen*, no `/etc/nextgen`, `/var/lib/nextgen`, `/usr/local/bin/nextgen` or `/usr/local/lib/nextgen`, no user `nextgen-gw`, no mount; `/var/tmp` as before (`nextgen-images`, not this run's, untouched). It was rebooted twice (runs 1 and 3).

### Limits

- One machine, one run that passed whole, one reboot in it. A shutdown under load, many instances, or a volume group other than LVM on one disk was not tried.
- **L3 is a text check.** A restart of the drain in another form (the break above) passes L3; 2.1.2 on a machine catches it.
- A drain beside the live agent refuses, so a restart of the drain while the agent runs drains nothing, by the lock and not by the unit. A restart of both together (`systemctl restart nextgen-agent nextgen-drain`) would stop the agent first, by the order, and drain every instance.
- The 2.1.3 bound shown is the stub's grace and 3 s. A workload with a longer grace that ignores TERM holds a shutdown for that grace, up to 300 s.

### For `install.sh fresh` (another builder's)

Two lines, after the loop that stops the units and before the `say "fresh: units stopped; agent clean: …"` line:

```bash
	# The drain after the agent: each instance stops within its grace before agent clean kills what is left (plans/home-cluster.md, 2.1).
	systemctl stop nextgen-drain.service 2>/dev/null || true
```

The install that fresh calls at its end starts the unit again.

### The invariants, shown on a machine

1. **An agent restart and an upgrade stop no instance** (2.1.2): the same executions, the same sandbox processes, the drain unit not restarted.
2. **Beside a live agent the drain sends nothing** (2.1.4), and that also held under the break.
3. **At shutdown the drain runs after the agent and before network.target, blk-availability, the volumes' unmount and lvm2-monitor** (2.1.1, the journal).
4. **Postgres ends a reboot with its shutdown checkpoint, and its next start replays nothing** (2.1.1).
5. **A workload that ignores TERM is killed at its grace, and the shutdown waits no longer** (2.1.3).

## Build log: 2.1, the fix round (the drain armed again)

Same worktree, same base. An independent check said merge, with one high finding (F1) and a low one (F2), both closed here.

### What was changed

- **F1, the drain unit was not armed again.** A stop of `nextgen-drain` by hand while the agent runs is refused by the drain, and systemd leaves the unit `failed`. A drain by hand with the agent stopped leaves it `inactive`, and a drain killed at its timeout leaves it `failed`. Nothing started it again before the next boot or `install.sh install`, so the next reboot killed Postgres without its stop. **The fix: `Wants=nextgen-drain.service` on the agent's unit.** Each start of the agent, a restart included, now pulls a start of the drain. That start is a no-op when the drain is active, and it starts the drain again when it is `failed` or `inactive`. `Wants=` pulls a start only, so a restart or stop of the agent never restarts or stops the drain. The drain's own unit still has no `Requires=`, `Wants=`, `BindsTo=` or `PartOf=`. `install.sh` is unchanged: its `systemctl start` of the drain after `restart $UNITS` is now redundant and harmless.
- **F2.** The refusal now reads "refusing: another process holds the lock of DIR (…): the live agent, or another drain; drain stops nothing while either runs. Stop the agent first: stopping it leaves every instance running. Run as nextgen-drain's stop, this refusal still leaves the unit stopped, so it does not drain at shutdown until it starts again: systemctl start nextgen-drain, or the agent's next start, which starts it". `drain_test.go` and step 2.1.4 match the new words.
- **`scripts/drain.sh`.** L2 now also requires `Wants=nextgen-drain.service` on the agent's unit, and nothing stronger (`Requires=`, `BindsTo=`, `PartOf=`, `Requisite=`). D1 now starts the agent only, not the drain and the agent: **D1b** checks that the drain is active again. The new step **F1** comes before the reboot. It starts the drain (a no-op after D1b), stops it by hand beside the live agent, and checks that the drain refused, that the unit is not active, and that the instances are the same. It then restarts the agent and checks that the unit is active, that the instances are the same, and that the drain stopped nothing. **F1r**, after the reboot: 2.1.1's checks of Postgres's clean end now come after F1, so they show that the drain was armed again.

### Chosen, for the owner to overturn

- **A stop by hand while the agent keeps running stays a person's own doing.** **New: for the owner to overturn. Code.** The unit is then `failed` until the agent's next start, `systemctl start nextgen-drain`, `install.sh install` or the next boot. A shutdown in that window does not drain. The refusal says so, and the Limits of part one tell a person what state the unit is in and how to arm it. Not done: making the refusal "not a stop" (for example, the drain enqueueing a start of its own unit from inside its stop job). A unit cannot stay active through its own stop job. A start queued from there would sit behind the stop job, or replace it, and at a real shutdown such a job is refused. That is more machinery than the case is worth.

### Results (the fix round)

- Laptop: `go test ./internal/agent/drain/` ok; `scripts/drain.sh` with `DRAIN_SSH` unset: PASS L1, L2 (now "…; the agent's unit wants it, a start only"), L3, the SKIP, PASS.
- The same machine as part two. **Run A**, `DRAIN_SSH=… DRAIN_DEV=… scripts/drain.sh`, before F1 started the drain first: PASS L1, L2, L3, setup, 2.1.2, 2.1.4, D1, D1b, F1, 2.1.1, F1r, 2.1.3, PASS. **Run B**, the same command with the script as it stands: the same PASS lines. Run B's judged lines:
  - D1b: "after the drain by hand: nextgen-drain is inactive; starting the agent only", then "nextgen-drain is active again: the agent's start started it".
  - F1: "the drain refused; systemd holds nextgen-drain failed (exit-code)". After `systemctl restart nextgen-agent` the unit was active, and pg and stub ran the same executions with the same sandbox processes. So systemd does start a unit in `failed` state again when a unit that wants it starts, and a restart counts as a start for this.
  - 2.1.2 is unchanged and passed: after an agent restart and `install.sh install` again, the drain was active since the same moment and had drained nothing. The `Wants=` start was a no-op for an active unit.
  - The reboot, from the journal of the boot before: agent stopped 83.082796, drain stopping 83.089354, drain stopped 88.189086, network.target 88.189544, blk-availability stopping 88.203249, the volume unmounting 88.222302, lvm2-monitor stopping 88.292252. pg's log before the reboot ended "LOG:  database system is shut down"; its next start's "LOG:  database system was shut down at 2026-12-12 06:15:04 UTC"; 1000 rows. The drain held the shutdown 5.1 s.
- **The break, once, on the machine**: the `Wants=nextgen-drain.service` line deleted from the agent's unit. For that run only, L2's new check, D1b's, F1's after the restart, and 2.1.1's order checks were made notes instead of failures, so that the run reached the reboot. Result: D1b "after starting the agent, nextgen-drain is inactive: nothing armed it again"; F1 "after the agent restart, nextgen-drain is failed: the next shutdown would not drain". After the reboot, the journal showed no drain at the shutdown (its last "Stopping nextgen-drain" was F1's, before the agent's stop) and no clean stop of pg. Then **FAIL in 2.1.1: "pg's log before the reboot does not end with its shutdown line"**: that log ended "LOG:  database system is ready to accept connections". A first break run, before F1 started the drain itself, stopped earlier: F1 "the drain did not refuse beside the agent", because the drain was already inactive after D1. That is why F1 now starts it first. Both files were restored from copies kept before the break and compared with `cmp`.
- The machine afterwards (four reboots this round): no logical volume, volume group or physical volume; no signature on the disk (`blkid -p` exit 2); no `ip netns`, no `nextgen0`, no unit named nextgen*, no `/etc/nextgen`, `/var/lib/nextgen`, `/usr/local/bin/nextgen` or `/usr/local/lib/nextgen`, no user `nextgen-gw`, no mount, no runsc process; `/var/tmp` as before.

### Limits

- **A stop by hand beside a live agent** leaves the unit `failed` until it is armed again (above). The window is the time until the agent's next start.
- **`systemctl restart nextgen-agent nextgen-drain`** still drains every instance (the check's F4), as before.
- **Listed, not fixed here:** a drain killed at its own `TimeoutStopSec` leaves the rest to systemd's final kill (the check's F3). A record marked started before its container exists is skipped by the drain (F5).
- One machine and one reboot in each run. `poweroff`, many instances and a 300 s grace were not tried.

### The invariants, shown on a machine

6. **Whenever the agent has started, the drain unit is active**: after a drain by hand with the agent stopped (D1b), and after a refused stop beside the live agent followed by an agent restart (F1). A real reboot after that ends Postgres cleanly (F1r).
7. **Arming the drain stops nothing**: an agent restart and an install with the drain active leave it active since the same moment (2.1.2). An agent restart that starts a failed drain leaves every execution the same (F1).

## Build log: 1.1, logs through the API

Built on `9e2dc04`, release 7. One builder, in its own worktree; nothing committed. Shown on the laptop with fake nodes, and on the spike machine with a real node, runsc and busybox. One new node protocol version (11). No seed change and no release raise.

### What was built

- **`nextgen logs workload NAME --tenant T [--generation G] [--tail N] [--follow] [--bytes B]`.** Stdout carries the output as the node holds it, and nothing else. Stderr carries the rest:
  - the head: "workload W in T: instance I on node N, generation G, STATE", or "(the instance is at generation C now, STATE)" when an earlier generation is read;
  - what the read came to: "B bytes of H held by node N for generation G", with ", which has ended" when it has;
  - for a follow, "end: WHY".
  - `--bytes` reads the last B bytes, at most 1 MiB, which is the default. `--tail N` prints the last N lines of what was read. `--generation` reads an earlier generation that the node still keeps.
- **`GET /v1/logs`**, a read (`authz.Read`).
  - The workload, its instance and the instance's node are read from one view, and the view is closed before the node is asked. Nothing is written.
  - Another tenant's workload and a missing one get the same answer, H0101, before any node is asked.
  - The answer is ndjson, one frame a line: the head, the output's parts, then what the read came to (bytes, held, ended, lost, the cursor). An end or an error can take the place of the last frame.
  - A follow asks the node again every 500 ms from the last cursor. It ends in four cases:
    - the generation has ended: "generation G ended", with the deletion or the hold when there is one;
    - the workload is deleted: "the workload was deleted at revision R; generation G's output ends here";
    - the node's session closes: "node N went away: its session closed";
    - the caller leaves.
  - One follow for each person (or, for a token with no person, each token) and workload. A second is refused with 409: "this person already follows this workload's output: one follow per person and workload".
  - Each frame must reach the caller within 10 s, a write deadline. A reader slower than that loses its read or follow. The node's session never waits for it.
- **When the node cannot be asked**, the head says so, and the command prints what the control plane knows and exits 1. The away line is one of two:
  - "node N is away: it has no open session with the control plane";
  - "node N cannot be asked: the node's agent speaks node protocol version 10, which carries no output; output is read from version 11, an agent of this release".
  - Then the workload's "now:" line from the view, then "diagnosis: …" (or "no diagnosis is open for the workload"), then "the last lines the node reported:" from the evidence.
- **A held workload.** logs reads the instance's generation, which ended at the hold. It adds "the workload is held: recovering since T (index, rev), set by P; this is the output of its last generation". A follow of it ends at once with "generation G ended; the workload is held: …".
- **Node protocol version 11** adds two messages to `Msg`:
  - `output_request` {id, instance, generation, cursor, from_end, size}, from the control plane;
  - `output` {id, data, last, next, held, lost, ended, error}, from the node, in parts of at most 64 KiB, at most 1 MiB for one request.
  - The cursor is the node's. It comes in the last part, and the control plane sends it back for the next read without reading it.
  - `ProtocolMin` stays 10. A version-10 agent is served and is sent no output request (`OutputSince`).
- **The control plane's session.**
  - Requests are numbered per session and travel beside the reports. The reader never waits for a caller.
  - Each request has a queue of 17 parts (1 MiB in 64 KiB parts, and one more). A part that finds the queue full ends that request, never the session.
  - At most 8 requests are in flight per session, and each part must come within 10 s. A node that sends more bytes than were asked ends the request. (The fix round, below, adds a share of 2 for each caller, one deadline for the whole answer, and a bound on the cursor.)
  - `status` gains `output_requests` and `output_bytes_peak`, the most bytes held at once in parts that wait for their callers.
- **The agent.**
  - It answers each request on a goroutine of its own, at most 4 at once; a fifth is refused at once, with "retry". (16 since the fix round.)
  - It reads only the execution's directory, `log.1` then `log`, through a new package, `internal/agent/outlog`, and writes nothing on the node.
  - Its cursor was "INODE:OFFSET" in the first round. The fix round made it a position in the whole output, kept beside the log in `log.pos`, because ext4 gives the next `log` the number the rotation freed (below). When the bytes after a cursor were rotated away the answer says `lost` and goes on from the oldest byte held.
  - An ended execution's log is cut to its last MiB, as before. In the first round the cut wrote `log.cut`; since the fix round it writes `log.pos` again with the new first byte's position.
  - Whether the execution has ended is read before its bytes, so an answer that says ended holds the end.
  - A generation the node does not hold is refused: "this node holds no output of instance I generation G: it did not run here, or its directory was removed (the node keeps the last 3 ended generations of an instance)". The current generation while it is being prepared gets an empty answer.
- **The fake node.**
  - Two behaviours: `print:D`, a line "line %010d" every D, and `bulk:M`, M MiB of 64-byte lines at start.
  - Its output is computed from the record, so 10 MiB costs it nothing to hold. It holds at most 8 MiB of a running execution and 1 MiB of an ended one, as the agent does.
  - It keeps the last 3 ended executions of each instance and answers output requests.
  - `fake run --protocol 10-10` now names version 10's pinned schema. On a version-10 session it handles an output request as an earlier agent would: it drops the connection.
- **`scripts/logs.sh`**: the fake steps, then the real steps over ssh on `LOGS_SSH`, or a SKIP for them.

### Files

- `internal/nodeproto/schema.go` (the two messages), `conn.go` (`OutputSince`, `OutputMax`, `OutputPart`, the message count and kind), `check.go` (version 11 and its pin).
- `internal/session/output.go` (new: `Registry.Output`, the reader's hand-off, `ErrAway`, `OldAgent`, `Figures`); `session.go` and `serve.go` (each connection's protocol version and its requests).
- `internal/api/logs.go` (new); `internal/api/server.go` (the route, the follow set).
- `internal/cli/logs.go` (new); `cmd/nextgen/main.go` (the command); `cmd/nextgen/server.go` (the figures).
- `internal/agent/outlog/outlog.go` and `outlog_test.go` (new, portable); `internal/agent/agent/output.go` (new, Linux); `internal/agent/agent/agent.go` (the session loop's case); `internal/agent/agent/exe.go` (the cut goes through `outlog.Cut`; `capLog` removed).
- `internal/fakenode/output.go` (new), `node.go` (the ended records), `script.go` (the two behaviours); `cmd/nextgen/fake_run.go`.
- `scripts/logs.sh` (new).

Not touched: `internal/kinds`, `internal/release`, `internal/controllers`, `internal/secrets`, the seed, any seed pin, `scripts/home-trial/install.sh`, `scripts/home-stand.sh`, `scripts/recoverable.sh`, `verify/attack/`.

### Differences from the plan, and why

1. **`scripts/logs.sh`, not `scripts/home-cluster.sh`**: the brief named it.
2. **The node already kept ended executions.** The plan says "Today an ended execution's folder is removed". It was not: since the home trial (`20de02c`) the agent kept the last 3 ended directories of each instance, each with its log cut to 1 MiB. What was missing was a way to read them. So `exe.go` changed only where the log is cut.
3. **A cursor, not an offset.** The plan's request names "an offset". The node gives an opaque cursor and takes it back. A byte offset from the generation's first byte would need the node to count what rotation and the cut dropped. The fix round does count it (`log.pos`), and the cursor stays opaque to the control plane.
4. **`log.cut`**: without it, a follow whose cursor points into the log before the cut would read the cut log from the wrong place. `log.pos` took its place in the fix round.
5. **`--bytes B`**: 1.1.6 asks for 2 MiB to show the refusal.
6. **The head carries more than the plan names**: the "now:" line, the diagnosis and the evidence's last lines, so 1.1.5 prints what the control plane knows.
7. **Steps beyond the PASS lines**: bounds (a second follow; a reader that stops), held, mixed versions (fake only), drain (real node only).
8. **More files than the plan lists**: `internal/agent/outlog`, `internal/agent/agent/output.go` and `agent.go`, `internal/fakenode`, `cmd/nextgen/fake_run.go` and `server.go`.

### Shortcuts

- A follow polls the node every 500 ms; the node does not push. Cost: one request on the session every 500 ms for each follow, each at most 1 MiB.
- The fake node's output is computed, not kept.
- The agent opens `log.1` and `log` again for each request.

### Pins

- **Node protocol version 11**: `sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679`, reflected from `nodeproto.Msg` the tree's way; `nextgen debug protocol --check` prints `ok` and that hash. The fix round changed version 11 in place (`lost` became a count of bytes), since it is not merged; the first round's pin was `sha256:65a3fa91…`. Version 10's pin is unchanged, `sha256:7fa0c5f3…`.
- **The seed**: `nextgen debug seed --check` prints `ok sha256:fc30f37089892d73baf2712f960891d19c44b8ac74987378ec1193b2a7a0ded2`, the same as a binary built from `9e2dc04`. Release 7 is unchanged.

### Mixed versions

- **This control plane with a version-10 agent**: served at version 10 and sent no output request. logs exits 1 with "node N cannot be asked: the node's agent speaks node protocol version 10, which carries no output; …", then the now line, the diagnosis and the last lines reported. The session stays open. This was shown twice: with this binary's fake node offering 10-10, and with the fake node of a binary built from `9e2dc04` (`LOGS_OLD_NEXTGEN`).
- **The `9e2dc04` control plane with this agent**: refused S0105, naming both schema hashes. The agent retries, and the fake's instances keep running. An agent sends its own binary's schema hash, so a version-11 agent is not served by a version-10 control plane.
- **`install.sh`'s order is safe.** It restarts `nextgen-server.service` first and then `$UNITS`, which holds the agent. Between the two the running old agent meets the new server and is served at version 10, and then the new agent starts. Where the server and the agent are on different machines, an agent upgraded before its server is refused S0105 until the server is upgraded. Its instances keep running meanwhile.

### Results

From `experiments/first-build`, on the laptop, base `9e2dc04`. The two runs below came before the script's last changes: the second follow's form in bounds (below) and some wording. The code was the same. The precheck ran the script as it stands.

- **The fake steps**, `LOGS_OLD_NEXTGEN=<a binary built from 9e2dc04> NEXTGEN=<this tree's binary> bash scripts/logs.sh fake`: 10 of 10.
  - 1.1.1: the last line 7, and a read right after ends at line 7.
  - 1.1.4: H0101, the same answer as for a workload that does not exist; `output_requests` 13 before and after.
  - 1.1.6: one request 1048576 bytes of 8388608 held; a 2 MiB request refused ("size is 1 to 1048576 bytes, …"). The resident memory went from 44336 KiB to 45328 KiB over 30 reads of 1 MiB; `output_bytes_peak` was 65536.
  - 1.1.7: the store's last index was 14 before and after 1000 reads (65536000 bytes); `output_requests` went from 44 to 1044.
  - 1.1.3: the marker of generation 1 was read while the instance was at generation 2. Generation 999 was refused by the node.
  - 1.1.2: 15 lines, at most 1 behind the node; the follow ended 147 ms after the delete's apply, with "end: generation 1 ended; the workload was deleted at revision 1.2".
  - Bounds: a second follow exited 2 with the refusal. A reader stopped for 12 s lost its follow; once continued it exited 1. The node's session stayed open (`sessions_open` 1, no lost connection).
  - Held, mixed (both parts) and 1.1.5 passed, with "now: stopped (report 7.5 s old, not fresh, …)" and "diagnosis: error[R0102] marker exits on start: code 1 after 0.1 s, before it was ever ready".
- **The real steps** on the spike machine, the ssh part of `. ../local.env; LOGS_SSH=$MICROVM_SSH bash scripts/logs.sh` (the same commands, run without the fake steps a second time): `logs.sh (node): 10 of 10 passed`.
  - 1.1.1: "line 13" to "line 17", newest last; 119 bytes of 119 held.
  - 1.1.4: H0101; `output_requests` 3 before and after.
  - 1.1.6: one request 1048576 bytes of 6291456 held. The resident memory went from 41696 KiB to 41984 KiB over 30 reads of 1 MiB; `output_bytes_peak` 262144.
  - 1.1.7: index 14 before and after; `output_requests` 34, then 1034.
  - 1.1.3: generation 1 printed "marker 1797060347-298835077" and generation 2 "marker 1797060353-67632145". Generation 999 was refused, naming the 3 ended generations kept.
  - 1.1.2: 32 lines, at most 0 behind the node. The follow ended 356 ms after the delete's apply: "end: the workload was deleted at revision 1.2; generation 1's output ends here".
  - Held: the last three lines, and "the workload is held: recovering since …, set by owner"; its follow ended at once.
  - 1.1.5, the agent stopped: "node node-a is away: it has no open session with the control plane", "now: exited (report 16.1 s old, not fresh, …)", "diagnosis: error[R0102] marker exits on start: code 1 after 0.1 s, before it was ever ready", and the marker line among the last lines reported.
  - Drain: 5 ended folders kept and 1 running; `nextgen agent drain --dir …` "1 stopped, 0 killed after their grace, 0 already gone, 0 did not end". `agent clean` reads no state directory, so the kept folders cannot reach it.
  - Two earlier runs failed in the script, not the code: busybox `date` has no `%N`, so the marker became `$(date +%s)-$RANDOM$RANDOM`; and the drain step looked for `"phase":"ended"` where the record is written `"phase": "ended"`.
- `go test ./internal/agent/outlog/` (`TestCursor`: a rotation, a cut that loses bytes, a cursor into the log the cut replaced), `./internal/nodeproto/`, `./internal/agent/...`: ok. `GOOS=linux go vet ./...` and `go vet ./...`: clean. `GOOS=linux go test -c ./internal/agent/agent/`: compiles. `gofmt -l cmd internal`: nothing.
- `scripts/precheck.sh scripts/logs.sh`, NEXTGEN and LOGS_SSH unset, with the script as it stands: build 3 s, vet 0 s, imports, stage1 57 s, stage1-symlink 55 s, logs 47 s (the fake steps, the SKIP for the real ones, and mixed without the earlier binary), `PRECHECK PASS`.
- `STEPS=8 scripts/stage2.sh`, NEXTGEN unset: PASS. Its renamed field now says "is not the pin for protocol version 11, sha256:65a3fa91…: … add version 12 to nodeproto.Pinned", and its mixed pair is refused S0105, naming both hashes.
- **Each invariant and each new sub-step broken once.** Each was a `go build -overlay` of one changed file, so the tree was never edited, and each was run through `NEXTGEN=<broken binary> bash scripts/logs.sh fake`. Each failed where it should:
  - **A read that writes** (logs applies a changeset to root before it reads): FAIL in 1.1.7, "the store's index moved from 58 to 1058 over the reads".
  - **A token of another tenant** (`mayRead`'s answer ignored): FAIL in 1.1.4, "the token of tenant other read tick's output: fake node: instance tick/0 generation 1".
  - **A request larger than the cap** (`OutputMax` at 2 MiB): FAIL in 1.1.6, "one request returned 2097152 bytes, over 1 MiB".
  - 1.1.1, `--tail` taking its lines from the first 80 bytes: FAIL, "tick printed fewer than 7 lines in 60 s".
  - 1.1.2, a follow that ends on the deletion without saying why: FAIL, "the follow's last line does not say the workload was deleted: 213 bytes of 213 held …".
  - 1.1.3, the fake node keeping no ended execution: FAIL, "… --generation 1 exited 1, want 0".
  - 1.1.5, the head without the diagnosis: FAIL, "logs with the agent stopped lacks "diagnosis: error[R01"".
  - Bounds, any number of follows: FAIL, "a second follow of big by the same person was answered: workload big in root/logs: …". The first run of this break hung: the step ran the second follow in the foreground, and once answered it never ended. It was stopped by hand, and the step now runs the second follow in the background and fails when it is still running after 10 s. The run above is with that change.
  - Bounds, no write deadline: FAIL, "the stopped reader's follow still holds flood: this person already follows this workload's output …".
  - Held, the head without the hold: FAIL, "logs of a held workload lacks "the workload is held: recovering since"".
  - Mixed, an output request sent on a version-10 session: FAIL, "logs against a version-10 agent lacks "speaks node protocol version 10, which carries no output"", with "error: node fake-a's connection ended during the read". The earlier agent dropped its session, as a real one would.
  - The drain step was not broken. It checks the drain's existing rule (only a started record without `exit.json` is stopped), which this slice did not change, and a break would cost one more run on the machine.

### Limits

- **An earlier generation is read from the instance's current node.** When the instance has moved, the node that ran that generation is not asked. The home cluster runs each instance on one node.
- **No fallback to an earlier generation.** While the current generation is being prepared, logs prints nothing. The output of the one before is read with `--generation`.
- **What the node holds is the window**: 8 MiB of a running execution (4 MiB in `log.1`, up to 4 MiB in `log`), 1 MiB of an ended one, and the last 3 ended generations of an instance. A follow slower than the output loses bytes and says how many ("lost: N bytes of output here, …", since the fix round; in the first round the notice could be silent or false, the check's F1 and F3).
- **A follow costs one request every 500 ms** on the node's session while it lasts. In the first round a session carried at most 8 requests at once and the agent answered 4, and a follow ended at a refusal. The fix round's bounds are in its own Limits.
- **One follow per person and workload is held in one control plane's memory**, so it counts follows on one member only.
- **`output_bytes_peak` counts parts waiting for callers**, not the HTTP buffers or the JSON frames. 1.1.6 measures the server's resident memory beside it.
- **The fake node's output is computed**, so the fake steps show the protocol and the bounds, not the agent's files. The real steps show those.
- One machine, one node, one run that passed. The real agent dialled the control plane over TLS on loopback. No second machine, and no output larger than 10 MiB.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design). `ProtocolMin` stays 10.** A version-10 agent is served, and logs says it carries no output. To overturn: `ProtocolMin = 11`, so a version-10 agent is refused S0106 and a node is away until its agent is upgraded.
2. **New: for the owner to overturn (design). The cursor is the node's, opaque to the control plane** (a position in the whole output on the agent since the fix round, a byte offset on the fake). The plan said an offset.
3. **New: for the owner to overturn (code). `log.cut`**, a note the cut leaves in the ended execution's directory. Replaced by `log.pos` in the fix round.
4. **New: for the owner to overturn (code). The agent still keeps 3 ended generations of an instance**, not the plan's one. They were already kept, at most 3 MiB of logs for each instance.
5. **New: for the owner to overturn (code). The head, the summary and the end go to stderr**, so stdout is the output alone; the command exits 1 when the node cannot be asked.
6. **New: for the owner to overturn (code). A hidden `--repeat N`** reads N times and prints a count, so 1.1.7's thousand reads are one process.
7. **New: for the owner to overturn (code). The fake node's behaviours `print:D` and `bulk:M`**, and its output computed from the record.
8. **New: for the owner to overturn (design). An earlier generation is read from the instance's current node** (Limits).
9. **New: for the owner to overturn (design). No fallback to the generation before** when the current one has no output yet (Limits).
10. **New: for the owner to overturn (design). Another tenant's workload is answered H0101, as a missing one**, as every other read is, not with 403.
11. **New: for the owner to overturn (code). The figures**: a follow polls every 500 ms; a frame must reach the caller within 10 s; a part must come from the node within 10 s; 8 requests in flight per session and 4 per agent; the follow key is the person, else the token. The fix round changed some of these (its decisions, below).

No diagnosis code was needed: the away answer is the existing diagnosis and evidence, and the refusals are plain errors.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for a documents pass. **ADR 0003** (Consequences) and **`docs/design.md`** (Observability, "Collection with no agents or sidecars"):

> **An instance's output is read from its node, and nothing of it is stored.** `nextgen logs` asks the node over its open session for part of one execution's output, at most 1 MiB a request in parts of 64 KiB, and the reply says which node, which generation and how many bytes the node still holds. Output is an observation: not in the log, not in history, not in a backup, and reading it writes nothing. The node keeps the running execution's output and the last three ended ones of each instance, under a cap. Cost: when the node is away its output cannot be read, and the answer is the diagnosis and the last lines the node reported.

**ADR 0028** (the node protocol) and **ADR 0020** (an agent one version behind):

> Node protocol version 11 adds the output request and its reply. A control plane serves a version-10 agent and sends it no output request, so the control plane is upgraded first; an agent of version 11 is refused by a control plane of version 10.

**`CONTEXT.md`**: **Output** may want an entry:

> **Output**:
> What an instance's processes write to standard output and standard error, held on its node for the running execution and the last ended ones, and read through the API. It is an observation, never stored.
> _Avoid_: Logs (the command's name, kept for familiarity; the term is output, which says it is not a log of the store)

### The invariants the steps prove

1. **Reading output writes nothing to the store**: the last index is the same before and after a thousand reads (1.1.7). Broken by a read that writes, 1.1.7 fails.
2. **Output is readable only by someone who may read the workload**: another tenant's token gets the answer a missing workload gets, and the node is not asked (1.1.4). Broken, 1.1.4 fails.
3. **A request's cost is bounded by its size, not by the output's**: one request returns at most 1 MiB of 6 or 8 MiB held, a larger request is refused, the parts held at once peak at one request's size, and 30 MiB read moved the server's resident memory by under 1 MiB (1.1.6). Broken by a 2 MiB cap, 1.1.6 fails.
4. **A slow reader loses its follow, not the session** (bounds, fake node).

### The feature-table sentence

`docs/design.md`'s row "Logs and metrics for every instance, and traces for HTTP and gRPC, with nothing to install, queryable together with object history" is the nearest. Proposed: "Every instance's output can be read and followed through the API from its node, its last failed start's included, with nothing stored and nothing to install; metrics, traces and queries joined to history are not built."

## Build log: 1.1, the fix round (positions, and a share for each caller)

Same worktree, same base (`9e2dc04`), nothing committed. An independent check said fix F1 first and listed eight more findings. Access, nothing written, mixed versions and the drain all held. This round fixes F1, F2, F8 and F6, finds the cause of F3, and lists F4, F5, F7 and F9. Shown on the laptop with fake nodes and on the spike machine with a real node. No reboot.

### What was changed

- **F1, a follow slower than the output lost output silently.** The cursor "INODE:OFFSET" was not an identity: on ext4 the new `log` takes the inode number the rotation just freed, so a stale cursor matched the wrong file. The check's lag script skipped 215,016 lines (about 20.5 MiB) with no `lost` frame.
  - **The cursor is now a position**: how many bytes the execution wrote before the next byte, in decimal. It names no file. The control plane still sends it back without reading it.
  - **The node keeps the position of `log`'s first byte** in a note beside it, `log.pos`: `{"inode", "base", "older"}`. The supervisor writes it after it opens the first `log` and after each rotation (`base` grows by the size of the log it moved to `log.1`). The cut writes it again with the cut log's base. The note is written to a temporary file and renamed, without fsync.
  - **A reader opens `log`, then `log.1`, then the note**, and opens them again when the note does not describe the files it holds: between a rotation or a cut and its note. It opens them at most 9 times, over about a quarter second. A file number cannot be given to another file while the reader holds the file open, so a note that names the open files is theirs.
  - **A cursor before the oldest byte held says how many bytes were lost**, and the read goes on from the oldest byte. A cursor past the end reads nothing.
  - **An execution with no note**: with no `log.1` its log starts at 0. With `log.1` (a supervisor of an earlier release rotated it) it has no positions: it can be read from its end, and a cursor into it is refused ("… it can be read from its end, not followed").
  - **Node protocol version 11 changed in place**, since it is not merged: `lost` is now the number of bytes lost, in the first part of the answer, before any data. The API sends it as its own frame, `{"read":{"lost":N}}`, before the data that follows the gap. The command prints "lost: N bytes of output here, which the node no longer holds" to stderr at that point. The old "some output was lost" line is gone.
- **F3, a "some output was lost" notice with nothing lost.** The cause, found by reading the first round's code (inferred, not run again on it): a follow caught up at the end of `log` held "A:size", naming that log by its number A. The supervisor then rotated (A became `log.1`), and the execution ended with the new `log` under 1 MiB. So the cut wrote no `log.cut`, and the agent removed `log.1`. The next read's cursor named no file and no cut note, so it read "lost" and began at the new log's first byte, which was the next byte. With positions, that cursor is the new log's base, and the read loses nothing. `TestCaughtUpAtTheEnd` is that case. The F1 change removes it; nothing else was needed.
- **F2, one person's slow reads ended another person's follow and refused everyone's reads on a node.** The 8 requests a session carries were shared by all callers, and a follow ended at the first refusal.
  - **A share for each caller**: one caller (the person, else the token) holds at most 2 of the session's 8 requests at once. The refusal says which bound it met: "node N is answering 2 output requests of this caller, the most one caller has at once; retry", or the session's 8.
  - **A read or a follow that meets a busy session asks again** every 500 ms, for up to 10 s, before it ends with the refusal.
  - **The agent answers 16 requests at once**, not 4: twice the session's bound, so a control plane that keeps its own bound is not refused by the agent.
- **F8, the agent followed a link at an execution's `log`.** The agent now opens `log`, `log.1` and `log.pos` with `O_NOFOLLOW` and `O_NONBLOCK`, and uses a file only when it is a regular file. A link, a FIFO or a device reads as absent, at once: the node holds no output there. The note is read only when it is at most 1 KiB.
- **F6, what a node answers was not bounded beyond the frame.**
  - A cursor longer than 256 bytes (`nodeproto.CursorMax`) is refused before the node is asked. A part that names one ends that request: "node N gave a cursor of B bytes, over 256".
  - A part that says bytes were lost after the first part, or a negative loss, ends the request.
  - **One deadline of 10 s for the node's whole answer**, in place of 10 s for each part. Parts that carry no bytes do not extend it. The time the control plane spends writing a frame to the caller is added back, so a slow caller does not spend the node's time; each such write still has its own 10 s deadline.
  - The first form of this deadline did not add that time back. A caller that took 22 s to receive 1 MiB got 13 of its 16 parts and then "node fake-a did not answer the read whole within 10.0 s", which blamed the node for the caller's slowness. Adding the time back fixed it: 16 of 16 parts in 27 s.

### Files (this round)

`internal/agent/outlog/outlog.go` and `outlog_test.go` (rewritten: positions, the note, the open that follows no link); `internal/agent/sandbox/out.go` (the supervisor writes the note); `internal/agent/agent/exe.go` (the cut is `outlog.Cut` alone); `internal/agent/agent/output.go` (16 at once; `lost` in the first part); `internal/nodeproto/schema.go`, `conn.go` (`CursorMax`), `check.go` (version 11's pin); `internal/session/output.go` and `session.go` (the share, `Busy`, the deadline, the bounds on a part); `internal/fakenode/output.go` (`lost` in bytes); `internal/api/logs.go` (the lost frame, the retry); `internal/cli/logs.go` (the lost line); `scripts/logs.sh` (the lag step). `internal/api/server.go` and `cmd/nextgen/main.go` were not touched again.

### Pins (this round)

- Node protocol version 11: `sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679`. Version 10's pin did not move: `sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28`.
- The seed: `ok sha256:fc30f37089892d73baf2712f960891d19c44b8ac74987378ec1193b2a7a0ded2`, unchanged. Release 7.

### `scripts/logs.sh`: the lag step

A new step, on a real node only, before Bounds. A workload prints 300,000 numbered lines of about 100 bytes (32 MB) at once and stops. A follow through the command reads them through a reader of at most 640 KB a second. The node holds at most 8 MiB of a running execution, so the follow falls behind. The step fails in five cases:

- the last whole line is not 300000;
- a line comes after a later one;
- there is no notice;
- the gaps in the line numbers and the notices differ in number;
- the bytes of the lines skipped are not the bytes the notices name. The skipped lines may hold at most 220 bytes more at each gap: the two lines the gap cuts.

Node mode now has 11 PASS lines, fake mode 10.

### Results (the fix round)

From `experiments/first-build`, with the code as it stands unless a line says otherwise.

- **Unit tests.** `go test -count=1 ./internal/agent/outlog/ ./internal/nodeproto/`: ok.
  - `TestCursor` runs twice: once as is, and once with every file given the same number, to simulate the reused number on any filesystem.
  - `TestCaughtUpAtTheEnd` is F3.
  - `TestNoNote` covers an execution of an earlier release.
  - `TestNotAFile` covers a link and a FIFO at `log`, each answered at once.
  - The same test binary, built for Linux, passed on the spike machine's ext4.
- `gofmt -l cmd internal`: nothing. `go vet ./...` and `GOOS=linux go vet ./...`: clean.
- `nextgen debug protocol --check`: `ok sha256:a9a7ea71…`. `nextgen debug seed --check`: `ok sha256:fc30f370…`.
- `LOGS_OLD_NEXTGEN=<a binary built from 9e2dc04> bash scripts/logs.sh fake`, NEXTGEN unset: `logs.sh (fake): 10 of 10 passed`. The 1.1.6 memory figure: 45056 KiB before 30 reads of 1 MiB, 45696 KiB after; `output_bytes_peak` 65536.
- `scripts/precheck.sh scripts/logs.sh`, NEXTGEN unset: build, vet, imports, stage1 53 s, stage1-symlink 55 s, logs 40 s, `PRECHECK PASS`.
- `STEPS=8 scripts/stage2.sh`, NEXTGEN unset: PASS. Its renamed field now names the new pin ("is not the pin for protocol version 11, sha256:a9a7ea71…").
- **The real steps** on the spike machine, `. ../local.env; LOGS_SSH=$MICROVM_SSH bash scripts/logs.sh` (the ssh part alone): `logs.sh (node): 11 of 11 passed`, then "removed /var/tmp/nextgen-logs on the machine". The lag step:
  - "the follow: 14264190 bytes in 32 s, 133365 whole lines, the last line 300000; 3 notices of lost output, 17913608 bytes in all";
  - "places where the next line is not the one after: 3 (backwards: 0); the lines skipped there: 17913982 bytes; lines not whole: 3".
  - An earlier run of the same step had 2 notices of 15418208 bytes in all, and 2 gaps of 15418476 bytes.
- **The check's lag script** (copied, run on the spike machine as root, `RATE=1M SECS=15 bash vm-lag.sh node`):
  - Before this round: 1 gap, 215,016 lines skipped, no lost frame.
  - After the F1 change: 2 gaps, each with a lost frame at that place. Over the run, `log` and `log.1` traded inode numbers, as in the check.
  - On the final binary, once: the follow kept up (0 gaps, 0 lost frames), so that run shows nothing either way.
  - A copy of the script that also prints each lost frame's place and size ran 4 times after the F1 change. Every lost frame was at a gap, and every gap had one. Each frame's size, against the bytes of the lines skipped there: 30,361,992 against 30,362,115; 15,402,255 against 15,402,408; 1,048,499 against 1,048,683; 55,567,491 against 55,567,675; 43,773,400 against 43,773,400; 1,048,398 against 1,048,582; 32,501,705 against 32,501,901; and, on the final binary, 5,836,831 against 5,836,992. The difference is the bytes of the two cut lines that did arrive. Three of those runs used a build whose control plane had the first form of the deadline; the agent's code was the same.
  - One run of the unchanged script on that build counted 3 lost frames and 2 gaps. It prints no place for a frame without a gap, and its files were removed with the run. Its 3 lines that were not whole are the 2 gaps and the cut at the end. A notice whose data the 15 s cut never delivered fits that. A false notice was not seen in any run that prints each place.
- **The check's cut script** (copied, on the spike machine): a follow of a generation that prints 9 MiB and exits printed "lost: 552000 bytes of output here, which the node no longer holds" once.
  - Its line numbers had 1 gap of 5,520 lines of 100 bytes: 552,000 bytes.
  - It ended with "THE END" and "end: generation 1 ended".
  - The ended generation, read after the cut: 600,308 bytes, and its tail equals the follow's. The folder holds `log.pos`.
  - That follow lost bytes for real, so it does not show the check's case of a follow that kept up. `TestCaughtUpAtTheEnd` shows that case.
- **F2, on a fake stand** made the way the check's scripts expect:
  - The check's end-follow script (copied): "owner2's follow still runs 3 s after kid's eight slow reads".
  - A looping form of it, mine: kid keeps eight slow reads going for 30 s, each started again as it ends. owner2's longest wait between lines was 0.5 s (tick prints one a second), and 10 of kid's reads were refused.
  - On a build with the first form of the deadline, a longer form: owner2's follow kept getting a line a second for 25 s, while 2 of kid's eight reads were served and 6 were refused with the caller's share after the 10 s wait. On the same build, the check's session script: in step 5, none of owner's 40 reads was refused. In step 6, 40 reads of 1 MiB at once by one person were all answered, with `output_bytes_peak` 1179664 and the session open.
- **F6, the check's evil node** (its change to `fake_run.go`, copied and carried by a build overlay): four of its eight modes and two of mine.
  - A 3 MiB cursor: "node fake-a gave a cursor of 3145728 bytes, over 256", after 44 ms.
  - An empty part a second, never the last: "node fake-a did not answer the read whole within 10.0 s", after 10,044 ms.
  - More bytes than asked: "node fake-a sent 1114112 bytes for a request of 1048576".
  - An error with data: "the node: made up".
  - Mine, empty parts as fast as they go: "the read of node fake-a's output did not keep up with its parts, and was ended", after 26 ms.
  - Mine, a loss said in a later part: "node fake-a says bytes were lost in a part that is not its first".
  - The session stayed open throughout, and the server's resident memory went from 44 to 52 MiB. A slow caller (1 MiB at 50 kB/s) got its whole read: 16 parts in 27 s.
- **F8**: `TestNotAFile`, on the laptop and on the spike machine's ext4. The check's node script was not run again.
- **Broken once each, and each failed:**
  - **The agent never says lost** (an overlay of `output.go`), the lag step on the spike machine: FAIL, "no lost notice: the follow kept up with 30 MB, or a gap was silent (2 gaps)". The follow had 0 notices, 2 gaps and 18,011,982 bytes skipped. The message now says 32 MB.
  - **The reader never counts a loss** (an overlay of `outlog.go`): `TestCursor` fails in both forms.
  - **No share for each caller** (`outputPerCaller` 8), the looping check on a fake stand: owner2's longest wait between lines was 10.0 s, against 0.5 s with the share, and none of kid's reads were refused. The follow did not end: the retry carried it to the edge of its 10 s. The check's end-follow script did not fail on this break, since it looks after 3 s, inside the retry's 10 s. So the share keeps a follow fair. The retry alone keeps it alive only while one caller's slow reads end within 10 s.
- **The spike machine afterwards**: no nextgen or runsc process, no `/run/nextgen`, no `nextgen0`, no mount; `/var/tmp` as found.

### Limits (this round)

- **The agent's own refusal still ends a follow.** With 16 at once against a session's 8, it should not happen while one control plane holds the node's session.
- **An execution rotated by a supervisor of an earlier release cannot be followed** after an upgrade, until its next start. It can still be read from its end.
- **A crash of the machine** between a cut's rewrite and its note leaves that execution without positions. So does a note lost because it was not synced. Such an execution can be read from its end, and a follow of it is refused.
- **A note that does not match after a quarter second** refuses a cursor read once, and the follow ends with that error. That needs a supervisor stalled between a rotation and its note.
- **`scripts/logs.sh` has no step for the share.** It was shown with the check's scripts, copied, on a fake stand, and by a break.
- **Listed, not fixed:**
  - F4: an ended generation can keep far less than 1 MiB. The cut keeps the end of `log` and removes `log.1`. Predates the slice.
  - F5: the kept folders of a deleted workload are never removed. Predates.
  - F7: a stopped caller keeps its follow until the socket's buffers fill, and meanwhile it asks the node twice a second. It holds only that caller's own place, and now at most 2 of the session's 8.
  - F9: a deleted workload's output cannot be read, though the node keeps it.

### Chosen, for the owner to overturn

1. **New: for the owner to overturn (design). The cursor is a position in the whole output**, kept by a note beside the log, `log.pos`. The other choice the supervisor named, a rotation count kept with the log, needs the same kind of note and gives no byte count for a loss.
2. **New: for the owner to overturn (design). `lost` is a count of bytes, in the first part, before the data.** Version 11 changed in place, and its pin is new.
3. **New: for the owner to overturn (code). A share of 2 of the session's 8 requests for each caller**, the person, else the token.
4. **New: for the owner to overturn (code). A read or a follow that meets a busy session asks again** every 500 ms for up to 10 s, then ends with the refusal.
5. **New: for the owner to overturn (code). The agent answers 16 requests at once**, twice the session's bound.
6. **New: for the owner to overturn (code). One deadline of 10 s for the node's whole answer**, with the time spent writing to the caller added back. A loss said after the first part ends the request.
7. **New: for the owner to overturn (code). A cursor is at most 256 bytes**, both ways.
8. **New: for the owner to overturn (code). `log.pos` is written without fsync.** A sync at each rotation would cost the supervisor a disk flush every 4 MiB. A lost note costs only the follow of that one execution.

### After the gate: a secret's value in the fake node's ended records

The gate on main with this patch failed the whole `scripts/stage2.sh` at step 16: "the marker is in: …/f16/instances.json". This round had run only its first 8 steps.

- **The cause predates the slice.** The fake node's `Assign` dropped each secret's values into `want`, but started a new instance's record from the set as it came, values included. So a new instance's record held them in the fake's state file until the next assignment set replaced its live fields. Step 16 looked after that. This slice keeps an ended record in the state file (`Ended`). A generation replaced by the next set was kept with its values, and they stayed.
- **The fix** (`internal/fakenode/node.go`, `internal/fakenode/output.go`): a new record starts from the copy without values. `keepEnded` drops the values again, in case a state file was written by an earlier binary. The references stay: secret, version, field names, path, mode.
- **The real agent, read, not run.**
  - `record.json` holds the assignment through `withoutSecretValues`, so names, versions, paths and field names are kept, and no value.
  - Secret files and a spec with secret environment values are written only in the agent's ramfs under `/run/nextgen/secrets/ID`. The bundle's own `config.json` is written before they are added.
  - At the end, `cleanup` deletes the sandbox, removes the bundle, removes the ramfs directory (`RemoveSecrets`), and only then cuts the log and marks the record ended. A start of the agent removes any ramfs directory of an execution it does not know.
  - The kept folder of an ended generation holds `record.json`, `exit.json`, `hosts`, `log` (at most 1 MiB), `log.pos`, `out` and `supervise.log`. Its log holds only what the workload itself printed.
  - The agent's other saved files (`ipv4.json`, volume records, its key, incarnation and boot) hold no assignment.
  - The first independent check looked on the spike machine for the same thing, raw and as base64: no value was on disk under the agent's folder or `/run/nextgen` after the end. It was not looked at again here.
- **Results.** `bash scripts/stage2.sh`, whole, NEXTGEN unset: PASS. Step 16 says "the marker, raw or as base64, is in no file under the work directory (the store, its kept log and snapshots, the sealed file, the server's log, the fake node's log and state) and not in log read". `bash scripts/logs.sh fake`: `logs.sh (fake): 10 of 10 passed`. `gofmt -l` and `GOOS=linux go vet` on the fake node and the command: clean.

## Build log: 1.2, files in a workload

Built on `bdd18b6`, release 7, and raised to release 8. One builder, in its own worktree; nothing committed. Shown on the laptop with fake nodes, and on the spike machine with a real node, runsc, the gateway and the example's web server. Release 8, node protocol version 12 and diagnosis code R0114 were given by the supervisor, and R0115 for the fix round.

### A release 7 store under release 8 (answered before building further)

- **Release 8 refuses a release 7 store, writing nothing, in two steps.** First **P0512**: the placement's copies change, from the eleven workload fields release 7 copies to those and `workload.files`. With that refusal set aside (a scratch build that does not copy the files), it refuses next with **P0522**: the stored declarations of the instances, outcomes and diagnoses controllers differ from release 8's (each now reads or acts on the files, and diagnoses names R0114). The declarations are compared only when nothing else refuses, so the server prints P0512 alone.
- **The field numbers are not the cause.** Compiled against a stored release 7 revision, `files` would take workload field 32 and placement field 31, after every number in use: release 7's workload has top-level fields 1 to 16 and sub-fields 17 to 31, so its `next_field` is 32, and the placement's is 31. A fresh store's seed gives the workload's `files` field 17 and its sub-fields 33 to 37, and the sub-fields after `hold` move up by one: ports 18 and 19, mounts 20 and 21, secrets 22 to 29, outside 30 to 32. The workload's `next_field` is 38.
- **What bringing the store forward would have cost.** Three things, none built:
  1. The placement would not copy the files, against decision 4: the session would read them from the workload's revision at each assignment, so the placement would no longer say exactly what its generation runs.
  2. The release compiler would have to let a kind's copies and a controller's declarations change on a finalize. It refuses both today (P0512, P0522), and decision 2 says the compatible path is not relied on.
  3. Every instance on the store would restart once, since the placement's copies change.
- **Kept as the design**, on the supervisor's word: the owner decided no freeze, and the stand is raised by a fresh store that adopts what is on the machine. Nothing was built to bring copies or declarations forward.
- `scripts/stage3.sh` step 1's sub-step 14 (A on a store an earlier release wrote) now expects P0512 from release 8 on release 5's store, and no longer reaches the declarations. Sub-step 15, added in the fix round, does: a store made by an overlay of this tree whose kinds and copies are release 8's and whose diagnoses controller does not declare R0114 is refused with P0522 alone (below).

### What was built

- **The seed (release 8).**
  - `workload.files`, field 17: a list of records `{path string, text string, base64 string, mode string, user int}`, default `[]`, effect `restart`.
  - The placement copies it: its copies list gains `workload.files`, and the placement gains `files`.
  - **R0114** on the workload, "the node could not deliver a declared file", with the facts workload, path, node and error: "{workload} is not started: node {node} could not deliver its file {path}" and "the node said: {error}". The instances controller reads a failed delivery as a failed start (backoff), not a plain stop; the diagnoses controller opens R0114; an instance's last end gives the reason "declared file P was not delivered: …".
- **Plan.**
  - Under a workload: `files: N, B bytes in all of a cap of 524288 (512 KiB); each is a read-only file in every instance`, then `file PATH: B bytes, sha256 H, mode M, owner O` for each file. For an update: `unchanged`, `changed, A -> B bytes, sha256 OLD -> NEW` (with the mode or the owner when they change), `added` or `removed`.
  - The field's own line shows a summary, `"7 files, 11346 bytes (listed above)"`, and never content. The approval's hash covers the rows, not the display.
  - Refusals, each `error[P0104] NAME.files[I].FIELD` (or `NAME.files` for a cap), writing nothing:
    - a path that is not absolute, has a `.` or `..` component, a `//`, a trailing `/` or a control character, or is over 255 bytes;
    - a path at or below `/proc`, `/sys`, `/dev`, `/etc/hosts` or `/etc/resolv.conf`, or at, below or above `/run/secrets`;
    - a path at, above or beneath another file, a mount, or a secret delivered as a file;
    - both `text` and `base64`, or neither; base64 that does not decode (strict);
    - a mode with any bit but read and execute (`0444` by default, `0555` for a program);
    - more than 64 files, or more than 512 KiB in all once decoded.
- **Node protocol version 12.**
  - `Assignment.files`: each file's path, content (bytes), mode and owner (-1 for the process's user).
  - `Execution.file_path` and `file_error`: the file the node could not deliver, and why.
  - A session below version 12 is sent no file. An instance that declares any is sent with, in their place, a secret delivery `declared-files` whose error reads "the instance's N declared files were not sent: the node's agent speaks protocol version 11, below 12, and cannot deliver them; …". Every agent since version 7 refuses to start an instance with a secret it cannot deliver, so an old agent fails the start (R0109) and never runs it without its files.
  - An assignment set that would pass one frame (4 MiB) withholds files the same way, one instance at a time, so only those instances stay unstarted and the session stays open. Since the fix round the instance new to the node loses its files first, and its workload carries **R0115** at once (below).
- **The agent.**
  - After the secrets, it checks the files with the plan's own rules (`nodeproto.CheckFiles`), against the instance's mounts and secret files.
  - It writes each file into the execution's folder, `files/N`. The folder `files` is 0700 and root's. Each file is created new (`O_EXCL`) with the declared owner, or the process's user, and the declared mode.
  - It makes each file's mount point inside the image's root with `beneath.MountPoint`. Each parent is walked one component at a time with `openat2` (`RESOLVE_BENEATH`, `RESOLVE_NO_SYMLINKS`). A missing parent is made, 0755. A parent that is a symlink, or not a directory, is an error that names the path as the image has it. At the path itself a symlink is removed, never followed, and an empty 0444 file is made in its place; a directory there is an error.
  - Each file is bound read-only at its path in the spec, served by runsc's gofer. Nothing of it is mounted in the node's mount table.
  - A failure fails the start, with `file_path` and `file_error`, and the log says "file PATH: why".
  - `record.json` keeps a note of each file (path, bytes, sha256) and no content. At the end, `cleanup` removes the folder `files`.
- **The fake node** prints `file NAME generation G: PATH B bytes sha256 H mode M user U` for each file it is sent, and keeps no content in the records it keeps for ended executions.
- **`examples/home4`**: `docker.io/nginxinc/nginx-unprivileged:1.30.6-alpine-slim`, its config as a file (`listen 8080;` and `listen [::]:8080;`, mode 0440), and a site of six files: a page, a second page, a style sheet, a script (owner 0, to show the field), a JSON list and a 64 by 64 PNG (9373 bytes). `make.py` builds `web.json` from the folder, choosing text or base64 for each file. 11346 bytes in all.
- **`scripts/files.sh`**: the fake steps, then the real steps over ssh on `FILES_SSH`, or a SKIP for them.

### Files

- `internal/kinds/seed.go` (the field, the copies, R0114), `controllers.go` (the declarations), `reads.go` (`WorkloadFiles`), `release.go` (the pin for 8); `internal/release/release.go` (8).
- `internal/nodeproto/schema.go` (`File`, the two execution fields), `filerule.go` (new: the caps and the rules), `conn.go` (`FilesSince`), `check.go` (version 12 and its pin).
- `internal/admission/files.go` (new: the refusals and plan's lines), `evaluate.go` (the call and the field's display).
- `internal/view/files.go` (new: reading the placement's files), `read.go` (the assignment).
- `internal/session/files.go` (new: withholding below version 12 and past one frame), `serve.go`.
- `internal/derive/derive.go` (the copied fields), `internal/controllers/diagnoses.go` and `instances.go` (R0114, a failed delivery as a failed start), `internal/evidence/evidence.go` (the file fields in an execution's key).
- `internal/agent/agent/exe.go` (the check, the write, the bind, the notes, the clean-up), `internal/agent/state/state.go` (`FileNote`), `internal/agent/sandbox/files.go` (new: `WriteFiles`, `RemoveFiles`), `internal/agent/beneath/mountpoint_linux.go` (new: `MountPoint`).
- `internal/fakenode/node.go` (no content in ended records), `cmd/nextgen/fake_run.go` (the file lines).
- `examples/home4/` (new), `scripts/files.sh` (new); `scripts/stage3.sh` and `scripts/typed-refs.sh` (below).

Not touched: `internal/cli`, `internal/secrets`, `scripts/home-trial/install.sh`, `scripts/home-stand.sh`, `verify/attack/`, the documents.

### Differences from the plan, and why

1. **`scripts/files.sh`, not `scripts/home-cluster.sh`**: the brief named it.
2. **Seven paths, not six.** The example declares its config and a site of six files; 1.2.1's PASS line in the script says so.
3. **Plan's lines are made in `internal/admission`, not `internal/cli`.** They are the workload's derived lines, printed by the plan printer that exists.
4. **The refusals use P0104**, the code for a field's value outside its range, so no code was asked for.
5. **More refusals than the plan lists**: the places the node fills or the sandbox's kernel owns, a path above the secrets' place or above another file, a mode with a write bit, and neither text nor base64. Each is a file the node could not bind safely, or one that would hide another.
6. **The fallback for a missing parent is the main path.** A missing parent is made in the execution's own copy of the image's root, 0755, before the bind. The second fallback (all files under one directory) was not needed.
7. **Steps beyond the PASS lines**: held, a job and an old agent on the fake node; the ended execution's kept folder on the real node.
8. **1.2.10 is not in the script**: the raise on the standing install is the supervisor's.
9. **The real steps read inside the sandbox with `runsc exec` on the node, as root**, as `restore-hold.sh` does: no command runs a process in an instance through the API.

### Shortcuts

- The fake node does not refuse a secret delivery that carries an error, so on a fake node a version-11 session runs the instance without its files. The real agent refuses it (R0109). That was not shown with a real version-11 agent.
- Each execution gets its own copy of the files; nothing is shared between generations.

### Pins

- **The seed**: `nextgen debug seed --check` prints `ok sha256:76eb7574f16901e4806deece66b2400467ad5de1e86c8944ba152353ac299d22`, pinned as release 8 in `internal/kinds/release.go` with a note that release 8 refuses a release 7 store (P0512, then P0522). It moved in the fix round, from `sha256:164caa42…`, for R0115 on the workload and in the diagnoses controller's declaration. Release 7's pin is unchanged.
- **Node protocol version 12**: `sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b`; `nextgen debug protocol --check` prints `ok` and that hash. Versions 10 (`sha256:7fa0c5f3…`) and 11 (`sha256:a9a7ea71…`) are unchanged. `ProtocolMin` stays 10.

### Mixed versions

- **This control plane with a version-11 or version-10 agent**: served at that version and sent no file. An instance that declares files is sent with the refusing delivery, so it does not start; one that declares none is sent as before. Shown with this binary's fake node offering 10 to 11.
- **A version-12 agent against a release 7 control plane**: refused S0105, as a version-11 agent was against a version-10 control plane (`Negotiate`; read, not run). Install the control plane first, as `install.sh` does.
- **Release 8 against a release 7 store**: refused (above).

### Results

From `experiments/first-build`, base `bdd18b6`.

- **`bash scripts/files.sh fake`**, NEXTGEN unset: PASS the fake node steps.
  - 1.2.1: plan printed the seven paths, each with its size and the digest computed by the script, and `files: 7, 11346 bytes in all of a cap of 524288 (512 KiB)`; the field's line `"7 files, 11346 bytes (listed above)"`; no content. The fake node was sent each file with that digest.
  - 1.2.2: `file /usr/share/nginx/html/index.html: changed, 412 -> 421 bytes, sha256 ced61482… -> dc640ccb…` and `restart: a restart at a new placement generation`; generation 2 was sent the new bytes; `get --at 1.8 --field files` gave the old digest.
  - Held: while held at generation 2, a changed file sent the node nothing; at the lift generation 3 started with the file declared while held.
  - Job: the job `once` was sent `/etc/once.conf` (9 bytes, mode 0400) and was done after its exit 0.
  - Old agent: with `--protocol 10-11`, "secret web/0 generation 3: declared-files version 0: not sent: the instance's 7 declared files were not sent: the node's agent speaks protocol version 11, below 12, and cannot deliver them; the instance starts once the agent is upgraded", and no file line.
  - 1.2.4: thirteen refusals, each refused at plan and at apply with its field named (relative, `..`, a second file at one path, `/run/secrets/pw`, `/etc/hosts`, a mount's path, beneath a mount, both, neither, bad base64, 65 files, 600000 bytes, mode 0644); the store's index stayed 27.
  - 1.2.9: the placement's entry is 18153 bytes, 15476 more than the same workload's with no files (2677 bytes), for 11346 bytes of files. The workload's own put is 17059 bytes, and the change of one file 32060 bytes, about twice the put (inference: the entry carries the row before and after). Across runs the placement entry was 18151 to 18153 bytes.
- **The real steps** on the spike machine, `. ../local.env; FILES_SSH=$MICROVM_SSH bash scripts/files.sh` (the fake steps first, then the phases): `PASS all steps`. The image was pulled from Docker Hub.
  - 1.2.1: each site file fetched through the gateway (`https://web.files.test:8443/…`, a test certificate, on loopback) had plan's digest; the config read in the sandbox had plan's digest.
  - 1.2.3: `cmp` of `logo.png`, 9373 bytes.
  - 1.2.5: the process runs as 101; `default.conf` 440 101 101, `app.js` 444 0 101, `logo.png` 444 101 101 (mode, owner, group). As the file's owner: chmod and touch of `default.conf` gave "Read-only file system"; an append to `index.html` "Permission denied". As root with `CAP_DAC_OVERRIDE` and `CAP_FOWNER` (`CapEff: 000000002000042a`): an append gave "Read-only file system". The execution's folder and its `files` are 0700 and root's; the node's mount table holds nothing of them.
  - 1.2.8: the gateway dialled the instance at its IPv6 address on 8080, no diagnosis open. Without the IPv6 line: "error[R0110] web has run 11.9 s (ready_within 10 s); port 8080 accepts connections on IPv4 only, and the cluster reaches instances over IPv6". With the line back, converged and served.
  - 1.2.2: both digests in plan, the new bytes served, `get --at 20` the old digest.
  - The kept folder of the ended generation 3: `exit.json hosts log log.pos out record.json supervise.log`, the record's notes `default.conf:339 about.html:481 app.js:411 index.html:412 links.json:112 logo.png:9373 style.css:218`; no `files`, no bundle, nothing mounted, the page's text in no file there.
  - 1.2.7: "error[R0114] trap is not started: node node-a could not deliver its file /var/run/nextgen-files-probe/x.conf; the node said: /var/run is a symbolic link in the image; a declared file is not written through it"; the instance in backoff; nothing at `/run/nextgen-files-probe` on the node.
  - 1.2.6: after the agent restart the same execution and supervisor, the files served with the same digests; after the reboot (back with a new boot ID), generation 4 -> 5 with each file served with its digest. The execution the reboot ended keeps `hosts log log.pos out record.json supervise.log` and no `files`.
  - The whole script passed twice on the machine; the last run is with the script as it stands. Each run rebooted the machine once, at 1.2.6.
  - Three earlier runs failed in the script, not the code: `runsc exec` runs as the image's user, so "as root" needed `--user 0:0`, and root without capabilities is refused by the modes before the read-only bind is reached, so the step now writes as the file's owner and as root with the two capabilities; the image's `/var/run` is `../run`, not `/run`; and R0114's first line names the path while the node's words are on its second.
- **The other scripts**, NEXTGEN unset:
  - `bash experiments/conformance/run.sh`: `CONFORMANCE PASS 20/20`.
  - `bash scripts/hold.sh`: `hold.sh (fake): 8 of 8 passed`.
  - `bash scripts/logs.sh fake`: `logs.sh (fake): 10 of 10 passed`.
  - `bash scripts/stage3.sh`: PASS, after two changes. Step 7's added field `label` is now workload field 38 (lines 1279, 1299 and 1303). Step 14 expects P0512 (above).
  - `bash scripts/typed-refs.sh`: PASS, after one change that predates this slice. Step 2 runs this tree's fake node against a release 2 control plane, which speaks node protocol version 10 only. Since `8ea8003` (version 11) the fake offered its own newest schema and was refused S0105; the same failure was seen with a binary built from `bdd18b6`. The fake now offers `--protocol 10-10`, naming version 10's pin. Its expected text says release 8.
  - A grep of `scripts/`, `verify/attack/` and `experiments/conformance` for workload sub-field numbers, seed counts and the release found nothing else this release moves (`stage1.sh`'s 22 kinds still hold: no kind was added).
- `go test ./...`: ok. `go vet ./...` and `GOOS=linux go vet ./...`: clean. `GOOS=linux go test -c ./internal/agent/agent/`: compiles. `gofmt -l cmd internal`: nothing.
- `env -u NEXTGEN -u FILES_SSH bash scripts/precheck.sh scripts/files.sh`: build 3 s, vet 0 s, imports, stage1 52 s, stage1-symlink 53 s, files 14 s (the fake steps and the SKIP), `PRECHECK PASS`, with the script as it stands.

### Each new sub-step broken once

Each break was a `go build -overlay` of one changed file, so the tree was never edited. The fake ones ran through `NEXTGEN=<broken binary> bash scripts/files.sh fake`. The real ones ran through `GOFLAGS=-overlay=<file> FILES_SSH=$MICROVM_SSH bash scripts/files.sh`. Each failed before the reboot, and each clean-up left the machine as before. Each failed where it should:

- **1.2.1**, plan without the files' lines (`evaluate.go` appends none): FAIL in 1.2.1 on the fake node, "plan of the example lacks "file /etc/nginx/conf.d/default.conf: 339 bytes, sha256 2bf70334…"".
- **1.2.1 on the machine**, the files written but not bound (`exe.go`): FAIL in 1.2.1, "web: outcome.state is "failed" after 180 s, want "converged"". The image's own config listens on IPv4 only.
- **1.2.2**, a changed file's line with the new digest only (`admission/files.go`): FAIL in 1.2.2, "the plan of a changed file lacks "sha256 ced61482… -> dc640ccb…"".
- **1.2.2**, the files left out of the fields `derive` compares (`derive.go`): FAIL in 1.2.2, "web: instance.generation is "1" after 60 s, want "2"". A changed file gave no new generation.
- **1.2.3**, base64 sent to the node undecoded (`view/files.go`): FAIL in 1.2.1 on the fake node, "file web/0 generation 1: /usr/share/nginx/html/logo.png 9373 bytes sha256 09b1732a… is not in agent.out". The machine's `cmp` reads the same bytes after the gateway, and was not broken on the machine.
- **1.2.4**, `/etc/hosts` not refused (`filerule.go`): FAIL in 1.2.4, "nextgen plan -f …/bad.json --tenant files exited 0, want 2".
- **1.2.5**, the files bound read-write, in the volumes' list (`exe.go`): FAIL in 1.2.5, "the file's owner in the sandbox changed default.conf's mode".
- **1.2.6**, the agent's start removing a running execution's `files` as it takes it back (`adopt.go`): FAIL in 1.2.6's first half, "the files directory is gone after the agent restart".
- **1.2.7**, a plain `MkdirAll` and create through whatever links the image has (`sandbox/files.go`): FAIL in 1.2.7, "trap: diagnosis.code is "R0110" after 120 s, want "R0114"". The instance started. The write went through the image's relative `/var/run` into the image's own `/run`; nothing appeared on the node (Limits).
- **Ended**, no `RemoveFiles` at the end (`exe.go`): FAIL in ended, "the ended execution still has its files directory".
- **Job**, no files for a job (`view/read.go`): FAIL in job, "file once/0 generation 1: /etc/once.conf 9 bytes sha256 is not in agent.out after 30 s".
- **Old agent**, files sent to every version from 10 (`session/files.go`): FAIL in old agent, the refusing delivery's line not in the log after 30 s, and "file web/0 generation 3: …" in its place.
- **Not broken:**
  - Held. It checks release 7's hold, which this slice did not change: a held workload has no assignment, so no file reaches its node. The files' part of it is what the job's and 1.2.1's breaks break.
  - 1.2.9. The placement's entry is smaller than its files only if the placement does not carry them, and the node's files come from the placement alone, so 1.2.1 fails first.
  - 1.2.8. It checks the example's config and R0110, which this slice did not change. Its own second half takes the line out and sees R0110 open.

### What is left on disk after an end, and for how long

- **While an execution runs**: the node holds a copy of each declared file under the execution's folder, in `files`, a folder that is 0700 and root's, so only root on the node can read them, whatever each file's own mode. Inside the sandbox each file has its declared owner and mode and is read-only.
- **At the end**, `cleanup` deletes the sandbox, removes the bundle, removes `files`, and then marks the record ended. Nothing of the files stays bound or mounted: the binds were runsc's, in its own mount namespace, and end with the sandbox.
- **After the end**: the kept folder holds `record.json` (the assignment with each file's content cleared, and a note of each file's path, size and sha256), `exit.json`, `hosts`, `log` (at most 1 MiB), `log.pos`, `out` and `supervise.log`. No copy of a file's content, unless the workload printed it to its own output. The agent keeps the last three ended generations of each instance, so a kept folder lasts until three newer generations of that instance have ended. The kept folders of a deleted workload are never removed (1.1's limit).
- **A reboot** ends the execution without `cleanup`. Its `files` stays on disk, 0700 and root's, until the agent's next start, which cleans every execution the boot ended (shown at 1.2.6).
- **A failed start** (R0114 or any other) cleans up the same way, so a half-written `files` does not stay.

### Limits

- **The image's `/var/run` is a relative link** (`../run`), so a write through it would have landed inside the image's own root, not on the node. 1.2.7 shows the refusal and the diagnosis. That nothing reaches the node through an absolute link rests on the same walk, which refuses any link before it is followed; no image with an absolute link in a declared path was run.
- **The files are in the store three times for each revision**: the workload's revision, each placement generation, and the log's entries (1.2.9). A change of one file writes all of them again.
- **A file is bound over a path; a directory is not.** A path where the image has a directory is refused at the start (R0114), not at plan: plan does not read the image.
- **Plan does not read the image**, so a symlink in a parent directory is found only by the node, at the start.
- **The fake node's old-agent step shows the refusing delivery, not its effect** (Shortcuts).
- One machine, one node, two runs that passed whole. No second machine. The frame filled by files was run on the fake node in the fix round, and by the independent check on the real node before it.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). Below version 12 no file is sent**, and a refusing secret delivery takes their place, so an old agent fails the start with R0109, not R0114. To overturn: `ProtocolMin = 12`, so an old agent is refused at its session and its node is away until it is upgraded.
2. **New: for the owner to overturn (code). An assignment set that would pass one frame withholds files** rather than ending the session: since the fix round the instance new to the node first, with R0115 on its workload at once, and plan warns.
3. **New: for the owner to overturn (design). A declared file's mode holds read and execute bits only**: an instance cannot change a declared file, and the mode says so.
4. **New: for the owner to overturn (design). The refused places**: `/proc`, `/sys`, `/dev`, `/etc/hosts`, `/etc/resolv.conf`, and at, below or above `/run/secrets`. A file at, above or beneath another file, a mount or a secret file is refused.
5. **New: for the owner to overturn (design). A symlink in a parent directory refuses the start (R0114)**; a symlink at the path itself is replaced, not followed; a directory at the path is refused.
6. **New: for the owner to overturn (code). The refusals use P0104**; no new code.
7. **New: for the owner to overturn (code). The copies live in the execution's folder** (`files`, 0700 root), removed at the end; the record keeps notes only.
8. **New: for the owner to overturn (code). The field's display in plan is a summary**, with the files listed as derived lines above it.
9. **New: for the owner to overturn (design). The example has seven files**, the config and a site of six.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for a documents pass. **`docs/design.md`** ("Configuration files are part of the workload") and the ADR on the workload's shape:

> A workload declares up to 64 files, 512 KiB in all, each a path, its content as text or base64, a read-only mode and an owner. The placement copies them, so each generation runs with exactly the files its revision declared; plan prints each file's size and digest and refuses a path the node could not bind safely. The node writes them where only root reaches them and binds each read-only, never through a link in the image; an instance it cannot give every file to does not start (R0114). Every file of every instance on a node travels in one assignment set of at most 4 MiB, as base64, so a node carries about 3 MiB of declared files; the instance new to the node is not sent files that do not fit, its workload says so at once (R0115), and plan warns before. Cost: the files are written to the log again with each placement, and a change of one restarts the workload.

**ADR 0028** (the node protocol): version 12 adds the files to the assignment and a failed delivery to the execution; a control plane sends an older agent no file and refuses its start in their place. `CONTEXT.md` needs no new term: a declared file is part of the workload.

### The invariants the steps prove

1. **An instance runs with exactly the files its workload's revision declared, or it does not start**: the digests at 1.2.1, 1.2.2 and 1.2.6; an old agent is sent a refusal in their place; a failed delivery does not start (1.2.7).
2. **A declared file is never written outside its declared path**: 1.2.7, by the walk that follows no link.
3. **An instance cannot change a declared file**: 1.2.5, as the owner and as root with the capabilities that pass over modes.
4. **A refused changeset writes nothing**: 1.2.4, the index unmoved over fourteen refusals.
5. **No instance's files are withheld in silence** (fix round): the frame step, R0115 at once on the workload new to the node, and plan's warning before it.

### Fix round, after the independent check

The check said merge, with one item to settle first (finding 4) and two worth closing now (findings 1 and 3). R0115 was given by the supervisor. Laptop and fake nodes only; the spike machine was not used.

**1. P0522 is reached again (finding 4).** `scripts/stage3.sh`, step 1, sub-step 15, beside 14:

- An overlay of this tree's `internal/kinds/controllers.go` drops R0114 from the diagnoses controller's declaration, and nothing else. Its `debug seed --check` fails (the seed's hash covers the declarations). Its store gets the demo tenant.
- This tree's binary refuses that store, exit 1, its 3 store entries unchanged and no finalize entry, and the overlay build opens it again at cluster version 8. The plan and the refusal:
  - `error[P0522] controller diagnoses: its stored declaration differs from this release's in diagnoses`
  - `this store was made by another build of release 8: the stored declarations of 1 controllers differ from this build's (P0522): diagnoses; start it with the build that made it, or start this build on a new directory`
- No P0507 and no P0512: P0507 compares the seed's kinds, not the declarations, so a build of the same release whose kinds are the same reaches the declarations' guard and nothing else.
- **Broken once**: a build whose `declarationsRefusal` never refuses (`case len(names) == 0` made `case true`, by overlay) fails sub-step 15: `a-on-decl: the server served`.
- Sub-step 14's comment and the script's header now say what 14 proves: the refusal of an earlier release's store before any write, by P0512 since release 8, with the declarations' guard left to 15.

**2. The silence (finding 1).** What was chosen, the smallest that ends it:

- **(a) R0115 at once.** The session records each instance whose files its node's last assignment set withheld for the frame, with the node, what the set would encode to with every file, and what one set may encode to (4128768 bytes: the 4 MiB frame less 64 KiB for the session's numbers). The diagnoses controller reads that record as an observation it already declares (`node.session`, keyed by instance), and the session invokes it when the record of an instance begins or ends. While the instance is placed and its files are withheld, R0115 is open on its workload: "cap6's declared files are not sent to node fake-a: with them the node's assignment set would encode to 4214646 bytes, past the 4128768 bytes one 4 MiB frame of the node protocol carries", then "the instance that runs keeps running; a new one, or this one after a restart, does not start until its files fit". It ends when a set carries the files again. A what-if reads the record once and its hypothesis does not change it.
- **(b) Plan warns; it does not refuse.** Under each workload whose files the changeset sets, plan prints a `frame:` line, and when files would be withheld a `warning[R0115]` that names them. What plan can know: the control plane chooses a node after plan, so plan knows the node only of a workload that runs now, and takes its next generation to start there. For it, plan sums the declared files, as the set carries them, of every workload placed on that node, with this changeset's, and names the workloads the session would withhold, in the session's order. For a workload that runs nowhere yet, plan names each node where its files would not fit beside the files there, and warns when that is every node. Plan counts the declared files alone: certificates and secret values in the set are not counted, so a node near the frame can withhold more than plan says. Why not refuse: the changeset is valid on another node or after another workload moves, and placement is not plan's to decide; a refusal would also fall on whichever workload came last, not on the one that could move. The build's usual refusal is for a change that cannot run anywhere; the warning for "fits on no node now" is that case, and stays a warning because the nodes' content can change before placement.
- **The order: the newcomer loses.** Changed, since it is small and deterministic: each node keeps, in memory, the instance generations whose files a set sent to its current incarnation carried; when a set must withhold, those keep their files and the others give them up first, the most bytes first, then the first in the set (name order). A changed file is a new generation, so the workload a person just changed is the newcomer. After a reboot (a new incarnation) or a control-plane restart nothing is known, and the order is the most bytes first.
- **The per-node figure**, as the check measured it: every declared file of every workload on one node travels in one assignment set, in one 4 MiB frame, as base64, so a node carries about 3 MiB of declared files in all, about five workloads at the cap. Measured again on the fake node: plan counts 699111 bytes of base64 for a workload at the 512 KiB cap, so 3495555 for five; with a sixth the session's set would encode to 4214646 bytes, past 4128768.
- Shown by `scripts/files.sh fake`, a new step "Frame": five workloads at the cap run with their files; plan of a sixth prints the `frame:` line and "warning[R0115]: workload cap6's declared files fit beside the declared files of no node now (fake-a)"; applied, the sixth is sent the refusing delivery in place of its file and R0115 opens on it at once, while the five keep their files and open nothing; when one of the five is deleted, the sixth is sent its file and R0115 ends.
- **Broken once each**, by overlay, through `NEXTGEN=<broken binary> bash scripts/files.sh fake`:
  - the diagnoses controller never opening R0115 (`diagnoses.go`): the sixth is sent no files and nothing opens, and the step fails, `cap6: diagnosis.code is "" after 30 s, want "R0115"`.
  - the old order, the most bytes first whatever the node holds (`session/files.go`): the session withholds cap1's files, which ran with them, R0115 opens on cap1, and the step fails at the same wait for cap6. That run also shows R0115 on a workload whose instance runs.

**3. The user range (finding 3).** Plan refuses a file's `user` above 2147483647, or below 0: `error[P0104] bad.files[0].user: file /etc/app.conf: user 2147483648 is not a user id the node takes (0 to 2147483647); leave user out for the process's own`. The kind's type still admits up to 4294967294, as a secret's does; plan's own check refuses the rest, with the field named, so the seed's type did not change for it. 1.2.4 now has fourteen refusals.

**Files changed in the fix round:** `internal/nodeproto/filerule.go` (`AssignBudget`), `internal/session/files.go` (`Framed`, the newcomer order), `session.go` (the record, `FilesWithheld`, `OnFramed`), `serve.go` (the record and the instance generations a set carried); `internal/controllers/diagnoses.go` (R0115), `runtime.go` (`filesWithheld`, `FramedChanged`), `whatif.go` (the record read once); `cmd/nextgen/server.go` (the hook); `internal/kinds/seed.go` (R0115), `controllers.go` (the declaration), `release.go` (the pin for 8); `internal/admission/files.go` (the user refusal, `frameLines`), `evaluate.go` (the call); `internal/view/files.go` (`FilesSent`, `NodeFilesSent`); `scripts/files.sh` (the frame step, the fourteenth refusal); `scripts/stage3.sh` (sub-step 15, the words of 14).

**Listed, as the check words them, not fixed:**

- **Every restart writes the files to the log again, and a workload that cannot start does so for ever** (finding 2). A workload at the cap adds about 0.53 MB as text (0.7 MB as base64) for its put, the same for each placement generation, and about 1 MiB to the store's folder for each restart. The two withheld workloads of finding 1 retried on the backoff; the store grew 6 MB in two minutes; at the 5 minute cap that is up to 288 placements a day for each such workload. No budget refused it: a tenant has no write budget unless one is set, and 14 MB of decisions were charged. One changeset may hold 8 MiB: eight workloads at the cap were accepted in one, twenty were refused.
- **A workload that can write the parent directory can put its own file at the path** (finding 5). As uid 1000 owning the parent, the directory was renamed aside and a new file made at the path; the declared bytes stay intact at the moved place. The invariant holds for the file's bytes, not for what is at its path. That rename also copied the declared bytes into the sandbox's own overlay file in the bundle (0644, under 0700 folders, removed with the bundle): the one place besides `log` that held content, and the workload's doing.
- **Copies stay on the node's disk until the agent next starts** after a drain, `agent clean` or a reboot (finding 6). 0700 root throughout. A node that never runs its agent again keeps them.
- **A path may hold Unicode direction and control characters** (U+202E, U+0085, U+FFFD); plan prints them as they are (finding 7).
- **Small** (finding 8): base64 with a newline inside is accepted; a `user` written as the string "0" is taken as 0; refusals made by the schema (an over-long path, a five-digit mode, a negative user, a wrong type) name `NAME.files` with the index in the message, and two use P0102 and P0103, not `NAME.files[I].FIELD` with P0104.
- **Predates the slice** (finding 9): a store folder not made 0700 leaves `state.db` readable by any user of that machine, and it now holds the files; the install script makes the folder 0700 (read). A token scoped to a tenant was refused every read of its own tenant in one run; not looked into.
- **New with the fix round:** a withheld instance that is not running (its start failed) leaves the set while in backoff, so its diagnosis is R0109 naming the frame then, and R0115 again when it is placed: each change damped by the workload's bucket. The record of what a node holds is in memory: after a control-plane restart the order is the most bytes first until sets are sent again. Plan's warning counts files alone, assumes an updated workload stays on its node, and takes each workload of the changeset as new to the node even when its change does not restart it, so the names it gives can differ from the session's. A secret delivered as a file has the same gap finding 3 had (its `user` admits up to 4294967294 at plan; the node takes up to 2147483647; read, not run); not changed here.

**Results of the fix round**, from `experiments/first-build`, NEXTGEN unset:

- `go test ./...`: ok. `GOOS=linux go vet ./...` and `gofmt -l cmd internal`: nothing.
- `nextgen debug seed --check`: `ok sha256:76eb7574f16901e4806deece66b2400467ad5de1e86c8944ba152353ac299d22`. `nextgen debug protocol --check`: `ok sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b`, unchanged (protocol version 12 did not change in the fix round).
- `scripts/files.sh fake`: PASS the fake node steps, the frame step among them (26 s).
- `scripts/stage3.sh`, whole: PASS; sub-step 14 refused with P0512, sub-step 15 with P0522 alone, step 7's rename at field 38 (63 s).
- `scripts/typed-refs.sh`: PASS (21 s). `experiments/conformance/run.sh`: 20 of 20 (18 s).
- `scripts/precheck.sh scripts/files.sh` and `scripts/precheck.sh scripts/stage3.sh`: PRECHECK PASS, each.
- Not run again in the fix round: `scripts/files.sh` on a real node; the fix round changed the control plane and plan, not the agent, and R0115 is the control plane's.

### Second fix round: write-budgets.sh, the same cause as stage3's sub-step 14

The supervisor's gate on main with this change found `scripts/write-budgets.sh` failing in sub-step 1.8. A store made by a release 4 binary from before usage was counted (`d448e69`) is still refused at start, before serving, its entries unchanged. Since release 8 the refusal is P0512, for the placement's copies, which is asked before usage, and the sub-step looked for P0521.

- **Sub-step 1.8 now says what is true.** The store is refused with "release 8 does not bring this store forward from cluster version 4: 1 changes are refused (P0512), and nothing is written". Its entries are unchanged, and the binary that made it opens it again (new). The header and the comment say that 1.8 no longer reaches the usage guard.
- **Sub-step 1.9 reaches P0521 for real.** An overlay of this tree changes two files and nothing else. In `store/usage.go`, its bootstrap makes no usage or budget tables. In `admission/usage.go`, its own check does not ask for them. Its `debug seed --check` passes: its kinds, copies and controller declarations are this tree's, so nothing else is refused first. Its store, with the two tenants, is cleanly stopped. This build refuses it at start, before serving, its entries unchanged, with "this store was made before usage was counted: its database has no usage tables, and this build counts usage from the bootstrap only (P0521)". No other code comes with it, and the overlay build opens the store again.
- **Broken once.** A build that never asks `usageRefusal` (overlay of `admission/release.go`) serves that store, and 1.9 fails: `this build opened the API on a store a build of this release made without the usage tables`.
- **Sub-step 2.8 still holds** (release 4, `8a4ac8f`, on this build's store): P0506, exit 1, entries unchanged; the killed store the same. That check is the older binary's own, and it does not depend on this build's refusal order. Its words still say "a release 5 store"; the store is now at cluster version 8.
- **Looked for the same thing elsewhere** (scripts and verify, for an earlier release's store or binary):
  - `stage3.sh` sub-steps 14 and 15 were done in the first fix round.
  - `typed-refs.sh` step 8 (a release 2 store) passes under release 8; its check does not name a code.
  - `raise-interrupted.sh` (release 6 to this tree, on a test machine) raises to a fresh store that adopts, and names no code. It was not run under release 8.
  - Two of the verifier's older attacks expect P0521 from an older binary's store and would now see P0512: `verify/attack/write-budgets-slice1-attacks.sh` (old-refused) and `write-budgets-slice2-attacks.sh` (rel-r4-store). They are not in the gate and were not edited (the builder may not edit them).
  - The P0506 and P0507 in `stage2.sh`, `cp-shown.sh` and `sign-in-cp.sh` are plan refusals of a changeset, not of a store.

Results: `scripts/write-budgets.sh` whole, NEXTGEN unset: PASS (273 s), with 1.8 refused with P0512, 1.9 refused with P0521 alone, and 2.8's refusal P0506 as before. No Go code changed in this round; `debug seed --check` and `debug protocol --check` print the pins above.
## Build log: 4.2, images with zstd layers

Built on `9c57f46`, release 7. One builder, in its own worktree; nothing committed. Shown on the spike machine with a real node, runsc, skopeo 1.13.3 and umoci 0.4.7. No seed change, no release raise, no node protocol change, no package change.

### The decision

**New: for the owner to overturn (code). The pull stays as it is, and the unpack makes a gzip copy on the node.** The agent pulls an image with zstd layers exactly as before: skopeo copies `docker://REF` into the cache's layout, and the digest the workload names is checked by skopeo against the manifest the registry served, before anything else touches it. Only at unpack, when a layer of the pulled manifest is zstd, the agent has skopeo copy the image from the cache's layout into a layout of its own under `gzip/DIGEST` in the cache, with `--dest-compress-format gzip`, and umoci unpacks that copy. The cache keeps the manifest the registry served under the reference's name, `Pull` returns its digest, and the node reports it (`image_digest`). So a workload that names a digest sees that digest, not the copy's.

The copy is used only when its config is the original's, the same blob by digest, and it has as many layers, each gzip. The config's `diff_ids` are the digests of the original's uncompressed layers, and umoci 0.4.7 refuses a layer whose uncompressed digest is not its `diff_id` ("diffid mismatch", seen on the spike machine with the copy's two layers swapped by hand). So what is unpacked is the original's layers, byte for byte, or nothing.

The other two choices, and why not:

- **Convert at the pull, as the sweep's script did** (`skopeo copy --dest-compress-format gzip docker://REF oci:…`). skopeo still checks the declared digest against what the registry served before it converts. But the layout then holds only the converted manifest, under another digest: `Pull` would return it, and the node would report a digest that is neither the one the workload named nor any the registry has. Keeping the original costs a second layout and nothing else.
- **A newer umoci.** Ubuntu 24.04 packages 0.4.7, which does not read zstd. A later release would come from upstream as a binary, outside the distribution's updates, and `install.sh` would fetch and pin it on every node. Not checked here: which umoci release first reads zstd, and whether its spec output is what `sandbox.PatchSpec` expects. More moving parts than a copy made with tools the node already has.

### What was built

- `internal/agent/image/image.go`: `Unpack` asks `unpackable` for the image to unpack. For an image with no zstd layer that is the cache's own image, as before. For one with a zstd layer it is the gzip copy. The copy is made at the first unpack, checked (`sameImage`), written out with `syncfs` as a pull is, and reused at every later unpack while it is whole and checks out. `check` and `Digest` now share `readManifest` and `layoutDigest` with the copy's checks. `reset` empties the copies with the rest of the cache.
- In the cache's own layout skopeo finds the zstd blobs already there, reuses them and converts nothing (tried: the "copy" was the original manifest under a second name). So the copy goes into a fresh layout.
- `internal/agent/image/image_test.go` (new, portable): the copy is refused with another config, with a layer missing, with a layer left zstd, and with a short blob. It is taken when it is the copy.
- `scripts/zstd-image.sh` (new): the unit test on the laptop, then, with `ZSTD_SSH`, the node steps on a real machine, in the manner of `logs.sh`'s real steps.

### Files

- `internal/agent/image/image.go`, `internal/agent/image/image_test.go` (new), `scripts/zstd-image.sh` (new), this log.

Not touched: `internal/agent/agent`, `internal/agent/sandbox`, `internal/agent/state`, the node protocol, the session, the seed, any pin, and `scripts/home-trial/install.sh`. No package changed: the node already has skopeo and umoci.

### The image

`ghcr.io/home-assistant/amd64-base@sha256:3c3c566f47b7e002ca8843891c89facea423cdd08dec4b34881f89f906398d9d`, the linux/amd64 manifest of that repository's index: two layers of `application/vnd.oci.image.layer.v1.tar+zstd`, 20 MB, 1219 regular files, no whiteouts. A public image, not one built in the script, so the step shows the agent's own pull from a registry. Building one would have needed a registry on the node, and the node's skopeo pulls only over TLS unless `registries.conf` is changed. The digest fixes the image's bytes. If the registry drops it, the setup fails and says so, and another digest-pinned zstd image goes in its place. The gzip image is `busybox:1.37`, from Docker Hub or else from mirror.gcr.io.

### Cost, for a large image

Measured once on the spike machine (4 CPUs) with `homeassistant/home-assistant` 2026.10, linux/amd64 (`sha256:21935614…`): 22 zstd layers, 629 MiB compressed, 2.7 GiB unpacked. Timed with `/usr/bin/time`:

- the pull, as today: 7.0 s wall;
- the gzip copy: 8.5 s wall, 24.9 s user and 1.1 s system CPU (skopeo compresses on every CPU), 131 MiB resident at most, 761 MiB more on disk;
- umoci's unpack of the copy, the same work as today's unpack of a gzip image: 62 s wall. It ran without root, so the agent's own unpack may take a different time.

So a 1 GB zstd image costs about 14 s and 40 CPU-seconds once, at the first unpack, and about 1.2 GB more in the cache for as long as the image is there. Later starts reuse the copy. The cache was never cleaned before this slice either: nothing removes an image that is no longer used, and now its copy stays as well.

### Results

From `experiments/first-build`, on the laptop, base `9c57f46`:

- `. ../local.env; ZSTD_SSH=$MICROVM_SSH bash scripts/zstd-image.sh`: `zstd-image.sh (node): 3 of 3 passed`.
  - 4.2.1:
    - The registry's manifest hashes to the declared digest, and both of its layers are zstd. `z` converged and was ready.
    - umoci on the image as pulled: "blob is not correct mediatype: application/vnd.oci.image.layer.v1.tar+zstd".
    - The node reports `image_digest` `sha256:3c3c566f…`, the declared one, and the cache holds that digest under the reference's name.
    - The copy is manifest `sha256:7bee7638…` with the image's config, `sha256:eeda2bfb…`. Two copies made by hand earlier came out with the same digest, so the conversion is repeatable.
    - Seven files read in the running instance through `runsc exec … sha256sum` match the same files taken from the image's own layers by skopeo's `dir:` transport, `zstd -dc` and `tar`, with no umoci and no copy. The seven are `/bin/busybox`, `/etc/os-release`, `/etc/apk/repositories`, and the two largest of each layer: `libcrypto.so.3`, `libssl.so.3`, `tempio` and `libjemalloc.so.2`.
    - All 1218 other regular files of the instance's root on the node match too. Three files the node itself writes are left out, as the first run found: `/etc/hosts` and `/etc/resolv.conf` (`sandbox.PatchSpec`) and runsc's `.gvisor.filestore.ID`.
  - 4.2.2: `g` runs busybox 1.37, manifest `sha256:66a6306d…`, gzip layers, and the node reports that digest. The cache's `gzip` folder holds only the zstd image's copy.
  - 4.2.3: the same repository with the declared digest's last hex digit changed gets R0101: "the node said: … reading manifest sha256:…9e in ghcr.io/home-assistant/amd64-base: manifest unknown". It is not ready, and no copy is made.
  - Three earlier runs failed in the script, not the code:
    - a wait on `instance.state running` failed, because that field reads "placed", so the steps wait on `ready`;
    - reading the JSON with `tr` and `sed` lost the digest;
    - the root comparison first counted the three files the node writes.
- `go test ./internal/agent/image/`: ok. `go vet` and `GOOS=linux go vet` of `./internal/agent/image` and `./internal/agent/agent`: clean. `gofmt -l cmd internal`: nothing.
- `scripts/precheck.sh scripts/zstd-image.sh`, NEXTGEN and ZSTD_SSH unset: build 5 s, vet 1 s, imports, stage1 52 s, stage1-symlink 54 s, zstd-image 0 s (the unit test and the SKIP for the node steps), `PRECHECK PASS`.

### Breaks

Each break was a `go build -overlay` of `image.go`, so the tree was never edited. Each was run through `ZSTD_LINUX_BIN=<broken binary> ZSTD_SSH=$MICROVM_SSH bash scripts/zstd-image.sh`, and each failed where it should:

- **B1, the copy never made** (`unpackable` always returns the cache's own image): FAIL in 4.2.1, "z: outcome.state is "failed" after 180 s", with error[R0109] "the sandbox did not start" and "the node said: umoci unpack: … blob is not correct mediatype: application/vnd.oci.image.layer.v1.tar+zstd". This is the defect the slice fixes.
- **B2, the guard: a copy of the wrong image, with `sameImage` removed.** The copy's source is busybox's image in the cache, and nothing checks the copy. The zstd workload converged and ran, with busybox's files under the zstd image's name. FAIL in 4.2.1: "the gzip copy's config sha256:30ecbe15… is not the image's sha256:eeda2bfb…". The script's own config check came before its file comparison. With `sameImage` in place, a copy like that is refused before umoci runs (the unit test's "another config" case).
- **B3, every image copied** (the copy made for gzip images too): 4.2.1 passed, then FAIL in 4.2.2: "the cache's gzip folder holds 3c3c566f… 66a6306d…, not only the zstd image's copy".
- 4.2.3 was not broken. Its refusal is skopeo's, on the pull path, which this slice did not change.

### Limits

- One machine, one zstd image of two layers, one run that passed, and one measurement of the large image.
- No image whose zstd layers carry whiteouts was run. umoci applies whiteouts in the copy as it does in any gzip image. The script's own extraction does not apply them, so it refuses such an image rather than compare it wrongly.
- The copy stays in the cache beside the original, and nothing removes either while the cache lives, as before for images.
- The first start of a zstd image pays for the copy: about 14 s and 40 CPU-seconds for 1 GB on 4 CPUs, inside the start's progress deadline. That did not matter at 629 MiB.
- An image whose layers mix zstd and gzip is copied whole. skopeo leaves the gzip layers as they are, so the copy costs only the zstd layers.
- A layer is taken as zstd when its media type contains the word "zstd". The Docker schema 2 type `application/vnd.docker.image.rootfs.diff.tar.zstd` never reaches this code. The independent check found that skopeo 1.13.3 refuses the manifest ("unsupported docker v2s2 media type") when it copies one into an OCI layout, as the pull does, so such an image fails at the pull. The check ran this from a `dir:` source, not a registry; that a registry source behaves the same is inference.
- zstd:chunked: an image made by skopeo 1.13.3 is refused, correctly. That image is itself inconsistent: its layer decompresses to a digest that is not its config's diff_id. A well-formed zstd:chunked image from a registry was not run.
- The cache's lock is held while the copy is made, so other pulls and unpacks on the node wait for it: about 8.5 s for 629 MiB.
- Nothing garbage-collects the cache. Neither an image nor its copy is ever removed while the cache lives. This predates the slice.
- **The independent check's F2, predating the slice, listed and not fixed:** "`Unpack` looks the image up by reference again, under a second take of the lock, and does not check that it is the digest `Pull` returned. A cache reset by another pull in between, with a moving tag, could unpack another digest than the one reported." The fix is not two or three lines in `internal/agent/image`: `Unpack` would have to take the digest `Pull` returned, and its caller, `internal/agent/agent/exe.go`, belongs to another builder. A later slice can give `Unpack` that digest and refuse a mismatch.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). A gzip copy on the node, made at the first unpack,** rather than a conversion at the pull or a newer umoci (The decision, above).
2. **New: for the owner to overturn (code). The copy lives under the cache's `gzip/` folder, named by the original manifest's digest,** and is reused while it is whole and checks out.
3. **New: for the owner to overturn (design). For a zstd image the node reports the digest the registry served,** not the copy's: the image is named by what was pulled, and the copy is only how it is unpacked.
4. **New: for the owner to overturn (code). The test image is a public one pinned by digest** (ghcr.io/home-assistant/amd64-base), not one built in the script.

No diagnosis code was needed. A failed copy is the existing R0109, "the sandbox did not start", with the reason in what the node said.

### What this means for the ADRs and `CONTEXT.md`

Proposed text for a documents pass, in **`docs/design.md`** (the workload unit, images) and the ADR that covers the image pull:

> **An image runs from the bytes its digest names, whatever their compression.** The node pulls an image as the registry serves it and checks the declared digest against that manifest before anything else is done with it. When the unpack tool cannot read a layer's compression (zstd, with umoci 0.4.7), the node makes a gzip copy with the same config and unpacks that. The config's layer digests bind the unpacked files to the original. The node reports the digest it pulled. Cost: the copy's layers on disk beside the original's, and about 40 CPU-seconds per GB once, at the first start.

`CONTEXT.md`: no new term.

### The invariants the steps prove

1. **An instance runs exactly the image its workload named.** The digest the node reports is the declared one. Every file of the running instance's root, but the three the node writes, has the SHA-256 of the image's own layers, read with no umoci and no copy (4.2.1). Broken by a copy of another image with no check (B2), 4.2.1 fails.
2. **The digest is checked before any conversion.** A declared digest the registry does not hold is refused at the pull, and no copy is made (4.2.3).
3. **An image with gzip layers is unpacked from its own layers**, with no copy (4.2.2). Broken by copying every image (B3), 4.2.2 fails.

### The feature-table sentence

The nearest row is the one for images and the workload unit. Proposed: "An image runs from its declared digest whether its layers are gzip or zstd: a zstd image is unpacked from a gzip copy made on the node, bound to the original by its config, and the node reports the original's digest."

## Build log: 4.2, the fix round (a copy umoci refuses is removed)

Same worktree, same base (`9c57f46`), nothing committed. The independent check said merge, and named two low findings. This round fixes F1 and lists F2 (Limits, above), with the other limits the check named.

### What was changed

- **F1: a copy that umoci refuses is removed.** The check found a hole. A copy that passes `sameImage` but that umoci refuses was kept: a layer or config blob whose bytes changed with the sizes intact (its cases A2 and A4). So every later start of that image on that node failed the same way, no new copy was made, and the words named a diffid mismatch, not the copy's folder. Now, when umoci fails on a copy, `Unpack` removes that copy's folder, still under the cache's lock. The error says "image I: its gzip copy DIR was refused by umoci and removed; the next start makes it again: …", followed by umoci's own words. That start fails; there is no second try within it.
- **`removeCopy`** removes only `gzip/DIGEST` of the cache, and follows no link: `gzip` and the copy's folder must each be a directory. Otherwise it removes nothing, and the error says the copy "could not be removed". The making of a copy now clears an earlier one the same way.
- `unpackable` also returns the copy's folder, so `Unpack` knows the image was a copy. Nothing outside `internal/agent/image` changed.

### Files (this round)

- `internal/agent/image/image.go`, `internal/agent/image/image_test.go` (`TestRefusedCopyRemoved`), this log.

### Results (the fix round)

- `go test -count=1 ./internal/agent/image/`: ok. `TestRefusedCopyRemoved` plays umoci with a script that exits 1 with "diffid mismatch", or exits 0, against a cache that holds a zstd image and its copy. Its three cases:
  - refused: the error says the copy was refused and removed, with umoci's words, and the copy's folder is gone;
  - taken: the copy is kept;
  - link: with `gzip` a link to another folder, nothing there is removed, and the error says the copy could not be removed.
- **Broken once**, with `go test -overlay` of an `image.go` whose removal never runs (the behaviour before this round): FAIL in "refused", "Unpack = …umoci unpack: exit status 1: unpack manifest: layer x: diffid mismatch, want the copy refused and removed, with umoci's words", and in "link".
- `gofmt -l cmd internal`: nothing. `go vet` and `GOOS=linux go vet` of `./internal/agent/image` and `./internal/agent/agent`: clean.
- `. ../local.env; ZSTD_SSH=$MICROVM_SSH bash scripts/zstd-image.sh`: `zstd-image.sh (node): 3 of 3 passed`, with the unit tests' PASS before it.
- The check's own A2 and A4 against the real tools (its `run-vm.sh`) were not run again. The unit test shows the removal with umoci played by a script.

### Chosen, for the owner to overturn

1. **New: for the owner to overturn (code). A copy umoci refuses is removed at once, and that start fails.** The next start, after the agent's backoff, makes the copy again. A copy whose blobs keep changing (a failing disk) is therefore made again at every start, at the copy's cost each time.

## Build log: no instance starts as uid 0

Built on `f20e0f5`, release 8. One builder, in its own worktree; nothing committed. No seed change, no release raise, no node protocol change.

### Said first, before the build

1. **Where uid 0 is refused, and with what words.** On the node, at the start of an execution, after umoci has unpacked the image and before anything of the instance runs: the agent reads the user the process would run as (the workload's `user` when set, else the image's own, which umoci has already turned into a number from the image's `/etc/passwd`). If that uid is 0 the execution fails, no supervisor and no sandbox are made, what was prepared is removed, and the node reports a start error. The control plane shows it as R0109, "the sandbox did not start", whose message carries the node's words: which user it was (the image declares none, or declares a user that is uid 0, or the workload's `user` is uid 0), and the fix, set the workload's `user` to a number other than 0. R0109 because a person reads "the sandbox did not start" and then the reason; R0101 is about a pull. No new code, no plan-time refusal: plan does not read images. A plan-time refusal of `user: "0"` and a code of its own are listed for a later slice.
2. **Gid 0 and supplementary groups.** Refused: uid 0 only. A gid of 0, as primary group or among the additional groups umoci reads from the image's `/etc/group`, is allowed. Images made to run as any uid (the OpenShift convention) rely on group 0 owning their writable folders. Group 0 grants no capability; inside the sandbox it opens only files whose group is 0 and whose group bits allow it, as any other group would. The workload's `user` field already sets no additional groups. **New: for the owner to overturn (design).**
3. **A person with a running uid 0 workload.** A volume's root is given to the workload's user only when the node makes the volume (`volume.dataDir` through `MountOwned`, from `nodeproto.Volume.Owner`, the workload's `user`). The Postgres example declares `user: "70:70"`, so its fresh volume's root was `70:70` from the start and Postgres wrote into it. A volume made for a workload with no `user` has a root owned by root, mode 0755, and its files were written by uid 0. When that workload gains `user: N`, nothing changes the owner: the node never changes an existing volume's owner, and this slice adds no recursive change. The process as uid N then cannot write what root wrote. The honest answer is a restore into a fresh volume made for the new user (a dump, then `restore` under the hold), or the later slice that puts a file into a volume. Until the workload gains a `user`, it does not start on this build at all.
4. **Capabilities inside the sandbox.** umoci 0.4.7's spec gives the process three capabilities in all five sets, ambient included: `CAP_AUDIT_WRITE`, `CAP_KILL`, `CAP_NET_BIND_SERVICE` (0x20000420). With ambient set, a process that is not root keeps them across exec, so a uid 1000 instance holds the same three (measured in `no-root.sh` NR.2: CapInh, CapPrm, CapEff, CapBnd and CapAmb all `0000000020000420` as uid 1000). What they give inside the sandbox: binding ports below 1024, signalling the instance's other processes whatever their uid, writing audit records to gVisor's kernel. None reaches the node. Nothing is dropped in this slice: dropping the ambient set is one line, but it takes away a non-root web server's port 80, and ADR 0013's "no added capabilities" reads these three as the baseline. Listed for the owner.

### What was built

- **The refusal, on the node.** `exe.start` now unpacks the image straight after the pull, before any volume, cgroup, address, namespace or sandbox of the instance is made, and calls `sandbox.CheckNotRoot`. It reads the uid the process would run as: the workload's `user` when set (`nodeproto.ParseUser`), else the image's own from the unpacked `config.json`, where umoci 0.4.7 has already written a number (a name is looked up in the image's own `/etc/passwd`). Uid 0 fails the execution: the node's words go to the instance's log and to the execution's start error, the control plane shows R0109, and the agent's backoff tries again later with the same result. The image's declared USER, read from the config blob in the node's cache by the manifest digest the pull returned (`sandbox.ImageUser`), only chooses the words.
- **The words.** R0109's message is fixed by the seed ("{workload}: the sandbox did not start / the node said: {error}"); the node's error is one of:
  - `the image declares no user, so its process would run as uid 0; no instance runs as root: set the workload's user to a number other than 0, such as "user": "1000", one the image's files allow`
  - `the image declares user "root", which is uid 0; ...` (and `"0"`, or any name that is uid 0 in the image)
  - `the workload's user "0:0" is uid 0; ...`
- **A backstop.** `sandbox.PatchSpec`, the last write of the spec before runsc, refuses a spec whose process user is uid 0, missing, or not a whole number from 1 to 4294967294 (as amended in the fix round below). It also covers the hidden `nextgen agent try`, which has no user option, so `try` no longer runs an image that declares no user.
- **Group 0 is allowed**, primary or additional (answer 2).
- **No change to** the seed, R0109's text, the node protocol, the session, plan, any pin, the release, `internal/agent/image` or the volume code.
- **`scripts/no-root.sh`** (new): on the laptop it builds and runs itself inside `STAGE4_VM` as `stage4.sh` does. It makes its images in the run's own cache: busybox 1.37 (copied read-only from the machine's shared cache, else pulled), and three made from it with `umoci config --config.user` under `nextgen.invalid` names, which the agent finds in its cache and never pulls: USER `0`, USER `root`, USER `nobody`.
- **Workloads given a user** so the scripts still run (answer to "name every image"): every busybox workload in `examples/stage4/` (20 workloads in 11 files, `"user": "1000"`, and `/www` moved to `/tmp/www`, since uid 1000 cannot make a folder in `/`); `examples/home1/page.json` (`"user": "1000"`; it already wrote `/tmp`); `examples/home2/counter.json` (`"user": "1000"`, `/www` to `/tmp/www`; its volume is made for uid 1000); `scripts/home-trial/stand/page.json`, the standing install's page (`"user": "1000"`); and the inline busybox workloads in `secrets-node.sh` (`wl`), `hold.sh` (`part`), `logs.sh` (`put`), `zstd-image.sh` (`put`, which also covers its zstd image, which declares no user), `recoverable.sh` (`page`), `files.sh` (`once`), `home-shown.sh` (`churn`, `stream`) and `home2-node.sh` (`out`). Already set, unchanged: `examples/postgres` (`70:70`), `examples/home3/app.json` (`1000:1000`), `examples/home4/web.json` and `files.sh`'s other real images (nginx-unprivileged declares USER 101), `drain.sh` (`70:70`). Left as they are, because only a fake node runs them, which does not check the user: `examples/stage1`, `stage2`, `stage3`, `stage5`, `controllers`, `referrers`, `typed-refs`, and the inline workloads of `stage5.sh` and `dbstart.sh`. They would be refused on a real node.
- **`secrets-node.sh`'s expected words changed with its input**, not weakened: its workloads now run as uid 1000, so the plan says `owner the workload's user, 1000` where it said `owner the user the image's process runs as`, and the reader's file is `stat 400 1000` where it was `stat 400 0`. Its "write refused" now has two reasons, the read-only bind and mode 0400, where for root it had only the bind. So that line no longer shows the bind is read-only by itself; the reader prints a mount count, which the script does not check. Listed, not changed: the step could check the `ro` flag of that mount in `/proc/mounts`.

### Files

- `internal/agent/sandbox/spec.go` (`RootError`, `CheckNotRoot`, `ImageUser`, the backstop in `PatchSpec`, the `User` comment corrected: it said none of the three capabilities is usable by a user other than root, which NR.2 shows is not so).
- `internal/agent/agent/exe.go` (the start path only: unpack and check moved before volumes and the sandbox's preparation).
- `scripts/no-root.sh` (new); the examples and scripts listed above; this log.

### Results

From `experiments/first-build`, on the laptop, `NEXTGEN` unset, base `f20e0f5`:

- `. ../local.env; scripts/no-root.sh`: `no-root.sh: 4 of 4 passed`, with
  - `PASS NR.1 an image that declares no user, with no workload user, is refused (R0109, the words name user and say the image declares none); nothing ran`
  - `PASS NR.2 the same workload with user "1000" runs as uid 1000; it holds CapEff 0000000020000420 (CAP_AUDIT_WRITE, CAP_KILL, CAP_NET_BIND_SERVICE)`
  - `PASS NR.3 an image with USER 0 or USER root, and a workload with user "0" or "0:0", are refused the same way (R0109), each saying which; nothing ran`
  - `PASS NR.4 an image whose USER is the name nobody runs as 65534, read by umoci from the image's own /etc/passwd; user "1000:0" runs, group 0 allowed`
- `. ../local.env; scripts/stage4.sh`: `PASS` (every step, 0 to 6 and the end, on the test VM).
- `. ../local.env; export STAGE4_VM; scripts/secrets-node.sh`: `PASS`, after its two expected words were changed as above. Its first two runs failed on exactly those words.
- `gofmt -l cmd internal`: nothing. `GOOS=linux go vet ./internal/agent/... ./cmd/...`: clean.
- The first run of `no-root.sh` failed NR.3: with the check after the namespace was made, four refused workloads in backoff each had a namespace for a moment. The check was moved before any of it, which is the build above, and the rerun passed.

Not run, and why:

- `hold.sh node` on the test VM: refused at its top, `FAIL: needs lvm2 (vgcreate), for the writer's Pinned volume`; the test VM has no lvm2, and installing it is not this slice's.
- `files.sh`, `logs.sh` and `zstd-image.sh` real steps: they run on the spike machine (`*_SSH=$MICROVM_SSH`), which this slice may not touch.
- `recoverable.sh`: it runs on the test VM, but its steps take long and it shares the VM's `/var/tmp/recoverable.YkMM9K`, which is not this slice's; not run for time.
- `home1.sh`, `home-sign-in.sh`, `home3.sh`, `home2-powercut.sh`, `home2-node.sh`, `home-shown.sh`, `home-stand.sh`, `restore-hold.sh`, `raise-interrupted.sh`, `drain.sh`: the trial machine (the standing install) or the spike machine, neither this slice's.
- The fake-node scripts were not rerun beyond `stage1.sh` in the pre-check: nothing they run changed (the fake node does not read the user), and their examples were not edited.

### Breaks

- **The guard and its backstop both off** (`CheckNotRoot` returning nil whatever the uid, and `PatchSpec`'s check made false): NR.1 FAILS, `w: diagnosis.code is "" after 90 s, want "R0109"`; the view says `ready ... running, ready for 83.7 s`, and the instance's log on the node says `ran as uid=0(root) gid=0(root) groups=10(wheel)`. This is the defect as it was before the slice.
- **The guard off, the backstop on**: NR.1 FAILS, `the view of w lacks "set the workload's user to a number other than 0"`; the node said `no instance runs as root: the process's user is uid 0 or unset in config.json`. Nothing ran; only the words that name the fix were missing.
- Both restored from a saved copy and the file compared; the passing run above is after.

### Limits

- The refusal is on the node, after the pull and the unpack: plan accepts a workload that will be refused, and `user: "0"` passes plan. A plan-time refusal of `user` 0, and a code of its own in place of R0109 (whose help line says "the runtime refused the instance", which is not quite this), are left for a later slice: both are seed changes.
- A refused workload is retried at the agent's backoff, each time unpacking the image again, until its declaration changes.
- R0109's help line is fixed by the seed and generic; the node's words carry the fix.
- The image's words come from the config blob in the cache; if it cannot be read the words fall back to "declares no user" when the workload has none, even when umoci resolved a name to 0. The refusal itself reads the unpacked `config.json` and does not depend on it.
- A name in USER that the image's `/etc/passwd` lacks fails umoci's unpack, an R0109 with umoci's words, as before.
- An existing volume whose files root wrote stays root's (answer 3).
- The three capabilities stay, for every user (answer 4).

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design). Uid 0 only is refused; group 0 runs** (answer 2).
2. **New: for the owner to overturn (design). A USER that is a name runs, when the image's own `/etc/passwd` makes it a number other than 0.** ADR 0013 says "a fixed user set by number". umoci resolves the name at unpack from the image the digest fixes, so the number is fixed by the image; the plan cannot show it, since plan does not read images. The other choice, refusing a name unless the workload's `user` gives a number, would turn away images such as those that declare `USER nobody` or `USER app`.
3. **New: for the owner to overturn (code). The image is unpacked before the volumes are made** (it was after the namespace), so a refused workload gets no volume. An image that cannot be unpacked now fails before a missing volume is reported, where before R0112 could come first.
4. **New: for the owner to overturn (code). R0109 carries the refusal**, with no new code, as the brief asked.
5. **New: for the owner to overturn (design). The three capabilities stay** (answer 4).

### What the standing install needs before it is updated to this build

- The stand's own page, `scripts/home-trial/stand/page.json`, now declares `"user": "1000"`; without it the page would be refused at the update. The example Postgres app (`examples/postgres`, `70:70`; `examples/home3`, `1000:1000`) already names its users.
- The home's own declarations, read in the private folder: the family app declares `1000:1000`, its Postgres and backup `70:70`, and the static pages use an image whose USER is 101. So both apps start under this build as they are. Their volumes were made for those users, so nothing needs a change of owner.
- Any workload on the stand applied by hand with no `user`, from an image that declares none, stops at its next start with R0109; it needs a `user`, and a volume it wrote as root needs a dump and a restore into a fresh volume (answer 3).

### What this means for the ADRs and `CONTEXT.md`

- ADR 0013, Decision, could read: "A workload states the user it runs as, by number; left out, it runs as the image's own configured user, which must not be root. The node agent refuses to start a process whose user is uid 0, from the workload or from the image, and says which and that `user` is the fix." And, under Consequences, beside the three capabilities: "umoci's default spec gives every process three capabilities in all five sets, ambient included, so a user other than root holds them too: binding a port below 1024, signalling the instance's own processes, writing audit records inside the sandbox."
- `CONTEXT.md` needs no new term.

### The invariants the steps prove

- No process of an instance starts with uid 0, whether the uid comes from the workload's `user` or from the image (NR.1, NR.3, and the first break).
- A refused execution leaves no supervisor, sandbox or namespace on the node, watched across its restarts (NR.1, NR.3).
- The same declaration with a `user` other than 0 runs as that user (NR.2, NR.4).

### The feature-table sentence

The node agent refuses to start any instance whose process would run as uid 0, from the workload's user or the image's own, and says which and that the workload's `user` is the fix; shown on a real node, with the refusal broken once.

### Fix round, after the independent check

The check ran about 40 attacks and found nothing ran as uid 0 and a refused start left nothing behind. Three findings were mended or written down here.

- **Finding 1: two more real-node scripts had busybox workloads with no user.** `scripts/node-link.sh` (`marked`, `w4`) and `scripts/home-sign-in.sh` (`app()`: web, other, pub, caller, stranger) now declare `"user": "1000"`. Their commands write only `/tmp` or nothing, so no path moved. Neither was run: both need the trial machine. `bash -n` passes on both. A sweep then looked for every workload with an image and no `user`, in every JSON file under `examples/` and `scripts/` (parsed) and in every inline workload in `scripts/*.sh` (grep). What is left, and why each is not refused on a real node:
  - Run on a real node, but not as uid 0: `examples/home4/web.json` and `files.sh`'s `trap` (nginx-unprivileged declares USER 101); `examples/stage4/s1.json`'s `missing` (its image cannot be pulled, R0101, before the user is read).
  - Run only by fake nodes, which do not read the user (the complete list): the examples under `examples/controllers`, `examples/referrers`, `examples/stage1`, `examples/stage2`, `examples/stage5` and `examples/typed-refs`; the inline workloads of `cp-shown.sh`, `cp-scale.sh`, `certs-testbed.sh`, `controllers.sh`, `dbstart.sh`, `referrers.sh`, `sign-in-cp.sh`, `stage1.sh`, `stage2.sh` (its step 5 is what `node-link.sh` step 3.4 runs, on fake nodes), `stage5.sh`, `typed-refs.sh`, `what-if.sh` and `write-budgets.sh`; and `files.sh`'s `refusal` (plan only) and `cap` (its fake-node steps). Each would be refused on a real node.
- **Finding 2: the backstop compared the printed uid with "0".** A crafted `config.json` with uid `-0` passed it, and `4294967296` passed both checks; runsc keeps 32 bits of a uid, so the second would be uid 0. `PatchSpec` now reads the uid as a number and refuses one that is not a whole number from 1 to 4294967294 (`nonRootUID`; 4294967295 is -1, never a uid). `CheckNotRoot` refuses the same range, with the fix in its words. Shown with the check's own tools on the test VM: its case S (`verify/attack/noroot/speccheck`, built for the VM and run in a scratch folder there) now prints a refusal from both checks for uid absent, `"0"`, `-0.0`, `0.0` and `4294967296`, and `ok` for 1000 and for `1000:0`; workload users with signs, spaces, hex or out of range are refused by `PatchSpec` as before. Its `NOROOT_ONLY=backstop` case, with a binary built with `CheckNotRoot` returning nil (the source restored after): R0109, `the node said: no instance runs as root: the process's user is uid 0, unset, or not a uid from 1 to 4294967294 in config.json`, and nothing running (netns, cgroups, supervisors and sandboxes 0). As the check found before, the backstop alone leaves the refused instance's address in `ipv4.json`; the first check runs before an address is taken.
- **Finding 3, a limit, not changed: an execution started as uid 0 by an earlier build keeps running after the agent is updated.** Adoption (`agent/adopt.go`) takes back a running execution without reading its user, so the instance runs on as uid 0 until its next start, which this build refuses with R0109. What a person does before or after updating a node: set a `user` other than 0 on each such workload, which restarts it as that user. A workload left without one keeps running as root until it next restarts, then stays down with R0109 until it gets one.
- **The documents sentence.** The brief asked for one sentence of `docs/build-plan.md`'s Status paragraph to be replaced. That sentence came to main after this worktree's base (`f20e0f5`), so it is not in this tree and was not edited here. The sentence for the merge, in its place: "The node agent refuses to start an execution whose process would run as uid 0, from the workload's `user` or from the image, and reports R0109 with the fix; group 0 is allowed, and so is a user name that the image's own `/etc/passwd` maps to a number other than 0."

Results of the round, from `experiments/first-build`, `NEXTGEN` unset: see the hand-back's PASS lines (`scripts/no-root.sh` on the test VM, and `scripts/precheck.sh scripts/no-root.sh`).

## Build log: measuring an install

Built on `7fe0503`, release 8. One builder, in its own worktree; nothing committed. It serves outcome E of the goal, in the owner's words: "A small household install, run and measured: one page, one proxy, one database app on the standing install, with availability, idle memory and CPU, disk growth and every manual intervention recorded across a reboot, a release and a recovery drill." It is the tool for decision 14 ("The week is measured from a second machine"). No Go change, no seed change, no release raise, no node protocol change.

### What was built

`scripts/measure.sh` measures a running install from the laptop and changes nothing on it. Its verbs:

- **`probe`** runs until stopped. Every `PROBE_EVERY` seconds (10) it sends one GET to each target of a targets file (`LABEL URL STATUS [TEXT]`), all at once, each with `PROBE_TIMEOUT` (5, always below the interval). It appends one line per request to `probe.tsv`: the UTC time, the label, the HTTP status or `curl:N`, the seconds, and ok or fail. `CODE:body` means the status was right and the body lacked the text. Each round starts with a heartbeat line, so the report can tell no samples from down. Rounds keep a fixed schedule; after a laptop sleep the schedule starts again from the time it wakes. curl gets the settings' root (`--cacert`) and `--resolve` entries. It is given `--max-redirs 0` and `--proto =http,https`, and no request body.
- **`sample`** runs until stopped, or once with `--once`. Every `SAMPLE_EVERY` seconds (300) it pipes one bash script into `$MEASURE_SSH bash -s`, so each sample is one ssh call. The script only reads, and writes no file on the machine (What it reads, below). The laptop prefixes each `component<TAB>figure<TAB>value` line with the sample's UTC time and appends it to `sample.tsv`. A sample that fails, or outruns `SAMPLE_TIMEOUT` (120 s), is recorded as `sample error`, with the exit code and the start of its error output.
- **`note "TEXT"`** appends the UTC time and the text to `interventions.tsv`.
- **`report [--since T] [--until T] [--tsv]`** reads the three files alone, through `scripts/measure_report.py` (standard library, `python3 -I`). Availability, per label: the requests, the share ok, each outage with its start and length, and the longest. An outage runs from the first failed request to the first ok one after it, so it is measured to within one interval. Then the gaps. A gap is two heartbeats further apart than 1.5 intervals plus 2 s. It is never counted as an outage, and an outage that spans one says so. Resources, per component: the median memory when idle and the largest, and CPU as a share of one core between two samples of the same process or execution. That is the median when idle and the largest. Disk per item: first, last and growth per day. Then the reboots (a changed boot id), the restarts (a changed pid or start time) and the executable changes (a changed hash) of the server, the agent and the gateway, samples where one of them was not running, and the interventions in order. `--tsv` prints the same figures as `section, key, figure, value` lines.
- **`start`, `stop`, `status`.** `start` runs `probe`, and `sample` when `MEASURE_SSH` is set, under `nohup` in the background. Each holds a `caffeinate -i -w PID` assertion on its own PID, so the assertion ends with it. Their pid files go in the output folder, and a second `start` is refused while either runs. `stop` ends them.
- **`selftest`** runs the prober and the report against a local `python3 -m http.server` on a random high port, in a folder of its own under `TMPDIR`. It takes the server down for 8 s and stops the prober for 8 s, and checks four things: one outage of 6 to 12 s, one gap that is not an outage, a body without its text never ok, and a second start refused. The pre-check runs this.

Settings come from the environment or from a file given with `-c`. The output folder is `MEASURE_OUT`, by default `~/.nextgen-measure`, and a folder under the repository is refused. The script names no host, address, domain or application; its examples use `example.test` and documentation addresses.

### What the sampler reads, and where the names come from

Nothing was guessed. Each name below is read from the place given:

| What | How it is found | Source |
|---|---|---|
| The server, the agent, the gateway | `ps -eo pid=,args=`: an executable whose name starts `nextgen`, first argument `server`, `agent` (not `agent drain`, `volumes` or `clean`) or `gateway`. Folders come from the arguments `--dir`, `--image-cache` and `--volume-group`. | `scripts/home-trial/nextgen-{server,agent,gateway}.service`, `ExecStart` |
| Their units' cgroups | `/proc/PID/cgroup`. It is read only when the path ends in `nextgen*.service`, so the process has a unit of its own: `memory.current` and `cpu.stat` `usage_usec`. Anything else is recorded as `unit shared` and not read. | the same units; systemd puts each service in `system.slice/<unit>` |
| Each process | `/proc/PID/stat` (utime + stime, and the start time for its identity) and `/proc/PID/status` `VmRSS`. `sha256sum /proc/PID/exe`, its first 12 hex digits. | |
| Supervisors | `nextgen supervise DIR/exec/ID`, one per execution: their number and summed RSS. They live in the agent's unit cgroup (`KillMode=process`). | `internal/agent/sandbox/supervise.go` |
| Each running instance's sandbox | `/sys/fs/cgroup/nextgen/<execution id>` with at least one process in `cgroup.procs`: `memory.current`, `memory.peak`, `cpu.stat` `usage_usec`, and the summed RSS of its processes. It is named by `"instance"` in the agent's `DIR/exec/<id>/record.json`. | `internal/agent/sandbox/cgroup.go`, `internal/agent/state/state.go` |
| The machine | `/proc/sys/kernel/random/boot_id` (8 characters), `/proc/uptime`, `/proc/loadavg`, `/proc/meminfo` (`MemTotal`, `MemAvailable`), the CPU count. | |
| Disk | One `du -sbx` per sample, over each server's `--dir`, each image cache (`--image-cache`, else the agent's `DIR/images`), and each child of the agent's `--dir` but `volumes/` and the cache. `-x` keeps it out of every other filesystem, so it never enters a volume, which the agent mounts at `DIR/volumes/<id>`. Then `df -B1 /` for the root filesystem. | `internal/agent/agent/volumes.go`, `internal/agent/agent/agent.go` |
| The store | Regular files directly in `raft/` and `raft/history/`, which hold the log, counted as `member.Sizes` counts them. `state.db*`, `snap/`. The last index comes from the server's own executable: `/proc/PID/exe log verify --dir DIR`, which "never writes, so it can run beside a server". `MEASURE_LOG_INDEX=0` leaves it out. | `internal/store/member/sizes.go`, `cmd/nextgen/log.go` |
| Volumes | The agent's own executable: `agent volumes --volume-group VG --json` ("It reads only, and needs no agent running"), giving each LV's label, size and mount. `df -B1` on each mount (statfs, no walk). `vgs` for the group's size and free space. | `cmd/nextgen/agent.go`, `internal/agent/volume` |

**Differences from the brief, and why.**

- **No thin pool.** The build's volumes are thick logical volumes, `ngv-<id>`, one per volume (`internal/agent/volume/volume.go`), so there is no pool and no data percent. In their place the sampler records the volume group's size and free space, and each volume's LV size and its filesystem's used and total bytes.
- **The release number is not read.** Every route of the server needs a token (`internal/api/server.go`), and no read-only command prints the release. The sampler records `release needs a token`, and a short hash of each running executable. The report reads a changed hash as a release change, and a changed pid or start time as a restart.
- **The store's index is read without a token,** from the kept log by `nextgen log verify`. It reads the whole kept log at every sample.
- **Redirects are never followed,** not even to a host in the targets file. A target whose answer is a redirect declares the status it expects (302 for a signed-in route).
- **`selftest`** is added so that the pre-check has a check to run that needs no machine.
- **`MEASURE_SSH` is a command, not a host:** `ssh host` or `orb -m VM -u root`, given `bash -s`.

**Idle, decided this way:** a sample is idle when no note falls in the `MEASURE_IDLE_GUARD` seconds before it (900). A CPU interval between two samples is idle when no note falls inside it, nor in the guard before its start. A reboot, a release or a drill is to be marked by a note, and the 15 minutes after it are not idle. A reboot without a note shows in EVENTS, and its samples still count as idle. A process restart breaks the CPU series: no share is taken across two identities.

### Access: what needs root

The sampler runs as the user `MEASURE_SSH` logs in as. If that is not root, it uses `sudo -n` where it works (`MEASURE_SUDO=auto`). Otherwise it reads what it can and records each thing it could not as `sample unreadable`. As an ordinary user, by the modes the build sets:

- **Readable without root:** `/proc/PID/stat`, `status` and `cgroup`; the cgroup files (`memory.current`, `memory.peak`, `cpu.stat`, `cgroup.procs`); the machine's figures; `df /`.
- **Root, or `sudo -n`:**
  - `sha256sum /proc/PID/exe` for processes of another user;
  - the server's folder (made 0700 by `install.sh`): `du`, `find raft/`, and `nextgen log verify`;
  - the agent's folder (its `exec/` is 0700): `ls`, `record.json` for the instance names, and `du`;
  - the image cache, probably, by the same rule;
  - `nextgen agent volumes`, `vgs`, and `df` on the volume mounts under the agent's folder.

  Without them a sample still has every process's memory and CPU, every sandbox's cgroup figures under the execution id, and the machine. It loses disk use, the index, the volumes, the instance names and the executable hashes. The supervisor's `TRIAL_SSH` is root or passwordless sudo (`scripts/home-stand.sh`), so on the standing install everything is read.

### Files

- `scripts/measure.sh` (new), `scripts/measure_report.py` (new), this log. Nothing else.

### Results

From `experiments/first-build`, on the laptop:

- `bash -n scripts/measure.sh` and `shellcheck scripts/measure.sh`: clean. The sampler's script, taken out of the heredoc, passes `bash -n`, and `shellcheck -s bash` with SC2086 and SC2046 excluded (word splitting is meant there). `python3 -I -m py_compile scripts/measure_report.py`: ok.
- **Try 1, the prober against a local web server.** `python3 -m http.server` on a high port on 127.0.0.1, one target `page http://127.0.0.1:PORT/ 200 hello measure`, defaults (`PROBE_EVERY=10`, `PROBE_TIMEOUT=5`). The server ran 40 s, was down 30 s, and ran again. The prober was stopped for 20 s with `stop` and started again, and one note was written. The second `start` was refused ("already running"). The report: `page: 16 requests, 13 ok (81.25%), 1 outage(s)`, the outage at 14:24:19 for 30 s (first failure `curl:7`; the server went down at 14:24:10 and came back at 14:24:40), and `gaps with no samples (not outages): 1` of 21 s, the prober's stop. An earlier run at `PROBE_EVERY=2` with a second target gave the same outage, 30 s, and a gap of 21 s.
- **`scripts/measure.sh selftest`:** `measure selftest: PASS` (one outage of 8 s, one gap of 9 s, the body check, the second start refused).
- **Try 2, the sampler against the laptop's test VM,** `MEASURE_SSH="orb -m $STAGE4_VM -u root"`, `sample --once`, six times between 14:13 and 14:21 UTC. Another agent held the VM and ran its tests there; nothing was started, stopped, written or removed on it. Each sample took 6 to 93 ms on the VM.
  - Five samples found no build process: machine figures, `df /`, and `processes server 0`.
  - One, at 14:19:02, found a server and an agent of the other agent's test: their identity, CPU, RSS (42 MiB and 26 MiB), `unit shared` (not systemd units, so no cgroup was read), their executable's hash (one binary), the server's folder (2.7 MiB), its log (213 KiB), database (2.5 MiB) and snapshots (0), `store:server last_index 43` from `log verify`, the agent's folder and image cache, and `volume_group none`.
  - No instance cgroup, gateway, supervisor or volume was there in any sample.
  - Twice more as the VM's ordinary user with `MEASURE_SUDO=no`: `sample access plain`, the same machine figures. No build process was running then, so the reads that need root were not seen refused (Access, above, is from the modes).
- **The report against those samples** printed both processes' memory, each disk item, `store:server last index 43 -> 43`, and `no server process in 5 of 6 samples`.
- **The sampler's failure paths, on the laptop:** `MEASURE_SSH=false` writes `sample error exit 1`. A stand-in that sleeps 30 s with `SAMPLE_TIMEOUT=3` is killed at 3 s and writes `sample error exit 143`.
- **The parsers on synthetic input,** on the laptop:
  - The `ps` parser picks two servers (one `--dir=X`), two agents (one with `--volume-group` empty, as `${NEXTGEN_VOLUME_GROUP}` empty leaves it), the gateway and a supervisor. It skips `agent drain`, `agent volumes`, `python3 nextgen server` and `grep nextgen server`.
  - The volumes parser reads `agent volumes --json` output, labelled and unlabelled.
- `scripts/precheck.sh scripts/measure.sh selftest`, NEXTGEN unset: build 4 s, vet 1 s, imports, stage1 55 s, stage1-symlink 52 s, measure 38 s, `PRECHECK PASS`.
- `gofmt -l cmd internal`: nothing (no Go file changed).

### Each new sub-step broken once

Each break was made in a copy of the two files with `sed`, in a scratch folder, so the tree was never edited. Each was run through the check that guards it, and each failed:

- **B1, the body check** (the `grep -F` of the text never runs): `CHECK FAIL: a body without the text is not ok`.
- **B2, the heartbeat** (the heartbeat line not written): the prober's 8 s stop no longer shows. `CHECK FAIL: one gap of about 8 s`.
- **B3, the end of an outage** (an ok request does not close it): `page: 15 requests, 11 ok (73.33%), 8 outage(s)` and `CHECK FAIL: one closed outage of about 8 s for page`.
- **B4, the refusal of an output folder under the repository** (the pattern made unreachable): `CHECK FAIL: an output folder under the repository is refused`.
- **B5, the refusal of a second start** (the check removed): `CHECK FAIL: a second start is refused (one prober running, found 2)`.
- **B6, the reboot** (the boot id comparison removed), against a synthetic `sample.tsv` with a restart, a changed executable, a reboot and a note: `reboots seen: none` and `CHECK FAIL: the reboot is reported`. The same file, unbroken, passes three checks. They are the reboot, the restart with the executable change, and CPU 1.00% between the first two samples (3 s of CPU in 300 s), which is idle because the note comes later.
- Not broken: the sampler's `du -x` and its exclusion of `volumes/`. The test VM has no volume and no instance, so a break could not be seen there.

### Limits

- **The sampler has not met a real node.** On the test VM it met a bare server and agent for one sample, and no instance, gateway, systemd unit, supervisor or volume. Those paths ran only on synthetic input, or not at all. The supervisor's first run against the standing install is their first test. Read its first sample line by line, and look for `sample unreadable` lines.
- **One place probes.** The laptop's own network outages count as the target's. So does its first round after waking from sleep, if its network is not back yet: that shows as failures, not as a gap. A note around a known laptop outage keeps it apart in the reading.
- **An outage is measured to one interval** (10 s by default). An outage shorter than one interval can fall between two requests and not be seen.
- **The release number is not recorded** (it needs a token); a changed executable hash stands for it. A rebuild of the same release also changes the hash.
- **`nextgen log verify` reads the whole kept log at every sample.** On the test VM's 213 KiB log the whole sample took 93 ms. The standing install's log was not measured.
- **The `du` walks the instances' unpacked roots** under the agent's `exec/`, once per sample. A root mounted from another filesystem is not counted (`-x`).
- **An instance's RSS sum counts shared pages once per process.** `memory.current`, the cgroup's own figure, is the one to read for an instance. RSS is kept to compare with the processes outside a cgroup.
- **CPU of a process is in clock ticks** (10 ms at the usual 100 Hz). Over 300 s that is a share of 0.003% of one core.
- Times are the laptop's clock, not the machine's.
- `start` keeps no restart: if the laptop reboots, the prober and sampler stay stopped until `start` again. The gap shows in the report.
- Laptop-side tools: bash 3.2 or later, curl, python3 for the report. Machine-side: bash, GNU coreutils (`du -b`, `df --output`, `date +%3N`), procps `ps`, and lvm2 where there is a volume group.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). The output folder defaults to `~/.nextgen-measure`** on the laptop, and a folder under the repository is refused.
2. **New: for the owner to overturn (code). No redirect is followed;** a target declares the redirect status it expects.
3. **New: for the owner to overturn (design). Idle means no note in the interval, nor in the 15 minutes before it.** The supervisor's notes mark the reboot, the release and the drill.
4. **New: for the owner to overturn (code). A changed executable hash stands for a release change,** because the release needs a token. A token on the machine would give the number. The sampler does not use one, so it holds no credential.
5. **New: for the owner to overturn (code). The sampler uses `sudo -n` when it is not root,** and records what it could not read rather than fail.
6. **New: for the owner to overturn (code). The store's index comes from `nextgen log verify`,** which reads the whole kept log every 5 minutes; `MEASURE_LOG_INDEX=0` turns it off.

No diagnosis code was needed.

### What this means for the ADRs and `CONTEXT.md`

None for the ADRs: a measuring script is not a decision of the design. For `docs/build-plan.md`, where the home cluster's week is described, a documents pass could add:

> The week is measured from the laptop by `scripts/measure.sh`. It sends GET requests to each name every 10 s, reads the machine read-only over ssh every 5 minutes, and keeps a log of manual interventions. Its report gives availability with each outage, idle memory and CPU per component, disk growth per day, and the reboots, restarts and releases it saw.

`CONTEXT.md`: no new term.

### The invariants the steps prove

1. **A gap is never counted as an outage.** A stopped prober shows as a gap with no requests in it, and the outage count is unchanged (try 1, `selftest`). With the heartbeat broken (B2), the stop disappears from the report.
2. **An outage is closed by the first ok request after it** and measured from the first failure (try 1, `selftest`). Broken (B3), one outage becomes eight.
3. **A wrong body is a failure, whatever the status** (`selftest`, B1).
4. **The tool writes nothing on the install's machine.** By construction, not by test: the probe sends GET with no body and follows no redirect. The sampler's script has no output redirection to a file and makes no temporary file. It runs only the reads listed above and the build's two read-only commands.

### The feature-table sentence

The nearest row is the one for operating a household install (outcome E). Proposed: "An install is measured from outside, changing nothing on it. `scripts/measure.sh` records availability per name with each outage, idle memory and CPU per component, disk growth per day, reboots, restarts and executable changes, and every manual intervention, and prints a one-minute report."

## Build log: the unpack is bound to the pulled digest

Built on `555778c`, release 8. One builder, in its own worktree; nothing committed. Shown on the laptop's test VM (`STAGE4_VM`, arm64) with a real node, runsc release-20261130.0, skopeo 1.13.3 and umoci 0.4.7. No seed change, no release raise, no node protocol change, no package change, no new diagnosis code. The owner asked for no more proof than needed ("dont over test, we are going to rewrite this anyways"), so this log is short.

### Said first, before the build

1. **Where the cache was read by name between a pull and a running root.** A reference's name in the cache is a hash of the qualified reference, digest included, so `repo@sha256:A` and `repo@sha256:B` have different names.
   - `Pull` with the image already cached, which is every start after the first on a node: it returned the digest under the name, with sizes checked and no comparison with the declared digest.
   - `Pull` after skopeo: the digest was read back from the name. For a declared digest that is an index's (busybox 1.37's `sha256:a7dbc319…`), skopeo writes the manifest it picks for the machine (`sha256:d82c2ab9…` on arm64) under the name; nothing compared the two.
   - `Unpack(ref)`: the name read again, under a second take of the lock, then umoci given `cache:NAME` and resolving it itself. The zstd copy was made by skopeo from `oci:cache:NAME`.
   - `sandbox.ImageUser` read the config by the pulled digest, so the user check and the unpack could read different images.
   - `nextgen agent try` (`cmd/nextgen`, not held here) still calls `Unpack(ref, bundle)`.
2. **The rule.** `Pull` agrees the digest with the reference: for a reference by digest, the manifest under the name must be the declared digest, or one the declared index lists for linux and this architecture. That index is read from the registry before the first pull (`skopeo inspect --raw`), hashed, and kept in the cache under its own digest. `UnpackDigest(ref, digest, bundle)` refuses when the name no longer holds the pulled digest, checks the same agreement, makes a layout for this unpack only (`unpack/HEX` in the cache: that one manifest, its blobs hard links), hashes the manifest, config and every layer there, and only then runs umoci on it. The zstd copy is made from that layout, and its blobs are hashed too. Refusals are R0109 with both digests in the node's words. **umoci already checks blobs as it reads**, shown on the VM: a changed layer (gzip MTIME byte), config and manifest were each refused, "verified reader digest mismatch", the layer's only at its end. The hash here comes before anything is written, names both digests, and covers the zstd blobs, which umoci never reads. **A reference by tag** is not refused, and plan does not refuse one today (the examples name tags). The node trusts its first pull of a tag, and the unpack is then bound to that digest.
3. **What an attacker could still do.** Root on the node can replace the unpacked root or the agent; this closes confusion and races in the cache, not a root attacker. A workload never writes the cache, so without root the open case was the race between `Pull` and `Unpack`: another reference's short image empties the cache (`reset`), and the reference is pulled again with a moved tag. That start would have been reported as one digest and unpacked another. It is now refused. This is inference, not shown.
4. **Cost, measured once on the VM** with the build's own hash: `home-assistant:stable` arm64 (646 MiB compressed), 0.54 s cold and 0.37 s warm; `postgres:17.12-alpine3.25` (112 MiB), 0.09 s cold and 0.06 s warm. That is under a second, so the hash runs at every start and nothing is remembered per boot. It holds the cache's lock while it runs.

### What was built

- `internal/agent/image/image.go`: `Refused`; `Pull`'s agreement check (`agrees`) and the kept index (`keepIndex`); `UnpackDigest` with the name check, the per-unpack layout (`view`) and the hash of every blob (`verify`); `gzipCopy`, which was `unpackable`, made from that layout, hashing the copy and making it again if it fails; a digest is checked as `sha256:` and 64 hex digits before any path is made from it. `Unpack(ref, bundle)` stays for `agent try`, through the same checks.
- `internal/agent/agent/exe.go`, the image lines of the start path: a `Refused` from `Pull` is a start error (R0109), not a pull error (R0101); `UnpackDigest` is called with the pulled digest; an unpack error also goes to the instance's log. A test hook, on only with `NEXTGEN_TEST_HOOKS=1` and `NEXTGEN_TEST_HOLD_UNPACK=FILE`, holds a start between its pull and its unpack.
- `internal/agent/image/image_test.go`: `TestUnpackBoundToDigest`; `TestRefusedCopyRemoved` names its image by its real digest.
- `scripts/unpack-digest.sh` (new): six steps on a real node. Every image is made in the run's own cache under `nextgen.invalid/digest`, each with a `/mark` file.

### Results

From `experiments/first-build`, `NEXTGEN` unset, `STAGE4_VM` exported:

- `scripts/unpack-digest.sh`: `unpack-digest.sh: 6 of 6 passed`.
  - DG.1: the name moved to B while the start was held between its pull of A and its unpack. Refused, R0109: "the node's image cache now holds manifest [B's digest] under it, not [A's digest], the manifest the pull returned for this start; the cache changed between the pull and the unpack; nothing was unpacked". Nothing ran.
  - DG.2: the name moved before a start, so the pull was skipped. Refused, both digests named. Nothing ran.
  - DG.3: two workloads naming the repository with digests A and B ran at once, each printing its own mark and reporting its own digest.
  - DG.4: a layer with one byte of its gzip header changed (still a gzip of the same files), and a config with one digit changed. Each refused before umoci ran: "blob X, its layer 2 of manifest M, hashes to Y (140 bytes) in the node's image cache, not X (140 bytes); nothing was unpacked".
  - DG.5, the zstd path, with zstd images made on the node, not pulled: two ran from their gzip copies. A copy swapped for the other image's was not used: it was made again, and the image ran its own files. A zstd layer changed in the cache was refused although its copy was whole.
  - DG.6: busybox 1.37 named by its index's digest was pulled from Docker Hub and ran `sha256:d82c2ab9…`, the arm64 manifest the index lists, and ran again with the pull skipped.
- `go test ./internal/agent/image/`: ok. `GOOS=linux go vet ./internal/agent/...`: clean. `gofmt -l cmd internal`: nothing.
- `scripts/precheck.sh scripts/unpack-digest.sh`: `PRECHECK PASS` (build, vet, imports, stage1 twice, unpack-digest). A first run failed in `stage1.sh` step 6 ("the old second was not retired"), code this slice does not touch; `stage1.sh` alone then passed, and the precheck passed on its next run.
- `scripts/stage4.sh`: `PASS`.
- `scripts/no-root.sh`: `no-root.sh: 4 of 4 passed`.
- `scripts/zstd-image.sh` without `ZSTD_SSH`: its unit test passed and the node steps were SKIPPED. They need an amd64 machine; DG.5 stands in for them on arm64.

### Breaks

Each break was a `go build -overlay` of `image.go`, run through `NEXTGEN_LINUX_BIN=… scripts/unpack-digest.sh`:

- **B1, the by-digest lookup removed** (`UnpackDigest` unpacks whatever the name holds, unchecked, as before this slice): FAIL in DG.1, "a1 runs, where it should be refused: it reports image digest sha256:1cea1e0c… [A's], and its output is: … mark B". This is the defect: one digest reported, another image's files run.
- Run before the owner's change, not required: hashing nothing failed DG.4 (umoci refused instead, with its own words, "verified reader digest mismatch", not both digests named). Removing the agreement check from `Pull` alone did not fail, because `UnpackDigest` checks the same agreement. Removing it from both failed DG.2 ("a2 runs … reports … B's digest … mark B"). Keeping no index failed DG.6 at the first start, so every reference to an index would be refused without it.

### Limits

- One arm64 machine, one passing run, one cost measurement. No independent check.
- A root attacker is out of scope. A reference by tag is trusted on the node's first pull. For an index, the variant (`v8`) is not compared.
- A refusal because the name holds another image lasts until the cache is put right; the agent does not repair it.
- The hash holds the cache's lock: about 0.5 s for 650 MiB.
- `agent try` is not given the pulled digest; that needs `cmd/nextgen/agent_try.go`, held by another builder.
- The first pull of every reference by digest makes one more request to the registry.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). A refusal from the cache is R0109**, the nearest existing code. A code of its own ("the node's image cache does not hold the image the workload names", both digests as facts) would fit better, and none was allocated.
2. **New: for the owner to overturn (code). A name moved between the pull and the unpack refuses the start**, though unpacking by digest alone would run the right image.
3. **New: for the owner to overturn (code). An index named by digest is kept in the cache**, read from the registry before the first pull.
4. **New: for the owner to overturn (design). A reference by tag stays allowed.** Refusing tags at plan would make "images are content-addressed" (design.md, Artifacts) hold in the first build.

### What this means for the ADRs and `CONTEXT.md`

For `docs/design.md`, Artifacts, the first build's paragraph: "The node unpacks exactly the manifest its pull returned, by digest. It hashes the manifest, config and every layer before the unpack, and refuses the start, naming both digests, when a blob does not hash, when the cache holds another image under the reference, or when the cache changed between the pull and the unpack. A reference to an index runs the manifest the index lists for the node's platform; a reference by tag runs what the node's first pull of it brought. Cost: about 0.5 s per 650 MiB at every start." Also, "The node reports the digest the workload named" is not so for an index, then or now: it reports the platform's manifest. `CONTEXT.md`: no new term.

### The invariants the steps prove

1. The image unpacked is the image the pull returned (DG.1; broken by B1).
2. With the pull skipped, a name is taken only when it holds the declared image (DG.2).
3. Every blob is hashed before the unpack, the zstd original's included (DG.4, DG.5).
4. Two digests of one repository are two images, on one node at once (DG.3).

### The feature-table sentence

The nearest row is the one for images and the workload unit: "The node runs exactly the image its pull returned, by digest: every blob is hashed before the unpack, and a cache that holds another image under the reference refuses the start with both digests named."

## Build log: 1.3, a route narrowed to groups

Built on `f20e0f5`, release 8, and raised to release 9. One builder, in its own worktree; nothing committed. The plan's line "the same release as 1.2" is superseded: the supervisor gave release 9 on 12 December, since release 8 was merged with files in a workload and is being raised on the standing install, so release 8's seed pin and the pins of node protocol versions 10, 11 and 12 do not move. The node protocol gains the field as version 13, and version 12 is still spoken.

### A release 8 store under release 9 (answered before building further)

- **Carried forward, in one finalize entry.** The only seed change is `route.groups`: an optional list of strings, default `[]`, effect `live`. No kind's copies change, no diagnosis is added, removed or reworded, and no controller's declaration changes: no controller reads the field. Plan's checks and the session read it, and neither is a controller. So the release compiler takes it as compatible, and release 9 starting on a release 8 store prints:

  ```text
  release 9 brings this store forward from cluster version 8, in one finalize entry that adds 0 schema objects. The plan:
    ~ kind route revision 1 -> 2
      + groups (field 8): list of string, default []
    cluster version 8 -> 9
  finalize written at index 1.6: cluster version 9
  ```

  then serves at cluster version 9 with `failed_entries` 0. The field is number 8 both in a fresh store and in a store brought forward, since the route has seven fields and no sub-fields.
- **What this costs.** The standing install keeps its store across the raise to release 9: no fresh store and no adoption. Every route already stored reads `groups` as `[]`, and a signed-in route with no groups admits every signed-in person, as it did. No instance restarts: the placement's copies do not change.
- **What it rules out.** A diagnosis that a controller opens when a node cannot serve a route's groups would need that controller to read `route.groups`. Its declaration would change, and a release 8 store would then be refused (P0522). So a route with groups that a node below version 13 is not sent gets a log line from the session, and no diagnosis (below, "Assumed").

### Where groups come from, how long a sign-in keeps them, and what a removal costs

- **From the ID token's `groups` claim, read once, at sign-in.** The gateway takes the claim when it is a JSON list of strings: at most 64, each 1 to 128 bytes of UTF-8 with no control character, no comma and no space at either end (`internal/agent/gateway/oidc.go`, since C4). Anything else refuses the sign-in. No claim at all is a person in no group. The gateway asks for the scope `groups` only when the provider's recorded description lists it (`derive.SignInScopes`). It never calls the provider's userinfo endpoint, so a provider that puts groups only there gives everyone no group.
- **Kept with the sign-in.** The groups are sealed into the 60-second ticket and then into the route's sign-in cookie, with the subject, the name and the email. The cookie lasts the identity provider's `signed_in_for`: 12 hours by default, at least 1 minute and at most 30 days.
- **Compared on every request**, against the route's groups as the gateway holds them now.
- **So a group added at the provider admits at the person's next sign-in**, and the next sign-in comes at once: a person refused at a route is given no cookie there (or loses the one they had), so their next page load goes to the provider, which signs them in again without a prompt when its own session is alive, and the gateway reads their groups afresh (1.3.3).
- **A person taken out of a group at the provider keeps the route until their sign-in ends**, up to `signed_in_for`. Plan says so under each route with groups. Ways to make a removal bite sooner, none of which needs a seed change:
  1. Take the group off the route. Groups are compared per request, and since the fix round a route's change is sent to its node at once, so it bites at the person's next request: the first 403 came 12 to 13 ms after `apply` returned ("Fix round" below). Before the fix round it waited for the next keepalive, up to 5 s. The route's open connections, WebSockets included, end when the gateway loads the change, for everyone on the route (by the code; not shown). It also shuts out everyone else who was admitted only by that group.
  2. Rotate the sign-in key twice, in two changes (`key_rotations` on the identity provider, up by one each time). Only the latest key and the one before it are sent, so every sign-in made before the first rotation stops opening, on every route of the cluster, and everyone signs in again.
  3. Lower `signed_in_for`. That bounds sign-ins made from then on, not those already made.
  4. The person signs out at the route (`/.nextgen/sign-out`) and signs in again: this takes the new groups, but only the person can do it.
- A revocation list of one person's sign-ins, or a lifetime per route, would each need a seed change. Not built.

### What was built

- **The seed (release 9).** `route.groups`, field 8: a list of strings, each at most 128 bytes, default `[]`, effect `live`. Read by plan's route checks and by the session (`kinds.RouteGroups`), and by no controller.
- **Plan.**
  - Under a signed-in route with groups: `who: signed-in: anyone that identity provider P (H) signs in and lists in one of the groups "a" or "b"; any other signed-in person gets 403, on a page that names no group`. Each name is quoted, so a space or a character that prints as nothing shows.
  - Its limits: a person's groups are the provider's claim at sign-in, kept with the sign-in; one added is admitted at their next sign-in; one taken out keeps the route until their sign-in ends, up to `signed_in_for`; a person with no groups claim is in no group.
  - A warning line when the provider's recorded description does not list the scope `groups`: unless the provider sends a groups claim anyway, nobody is admitted.
  - The reach line: a node whose agent does not enforce sign-in, or speaks node protocol below version 13, is not sent the route.
  - Under a signed-in route with no groups, the first line now ends `every signed-in person is admitted, since the route lists no groups`, where it said `no member list is checked`.
  - **P0524**, at `NAME.groups`, for groups on a route whose `who` is not `signed-in`: "groups narrow a signed-in route to some of the people the identity provider signs in, and this route's who is public: set who to signed-in, or remove groups". Plan and apply refuse it and write nothing.
  - **P0104**, at `NAME.groups[I]` or `NAME.groups`, for a name the gateway could never match: empty, over 128 bytes (the seed's own `max_len` refuses it first), not UTF-8, a space at either end, a comma, a control character, listed twice, or more than 64 groups.
- **Node protocol version 13.** `Route.groups`. A session below 13 is sent no route that has groups (`GroupsSince`), and the server logs, once per change, "route T/NAME (HOST, who signed-in, narrowed to N groups) on gateway G is not sent to node N and not served there: its agent speaks protocol version V, below 13, and would admit every signed-in person; the route is served once the agent is upgraded". The same line is in the node's view under `not served`. Neither names a group. Versions 10 to 12 are still spoken.
- **The agent** passes a signed-in route with groups to the gateway in a new list of the snapshot, `group_routes`, with its identity and groups; a route with groups and any other `who` is left out with a note.
- **The gateway.**
  - It reads `group_routes` after the signed-in routes, so that of two routes at one host the one that admits fewer is served. It refuses an entry of `signed_in_routes` that carries groups, and one of `group_routes` with no group or another `who`.
  - On a request with a valid sign-in cookie, a route with groups admits the person only if their sign-in lists one of the route's groups, matched byte for byte. Otherwise: 403, the cookie cleared, and a page that says the host admits only people in certain groups and that a person just added should open the page again. The log line is `sign-in refused: T/NAME: in none of the route's groups (SUB)`.
  - At the hand-over after a sign-in, a person the route does not admit gets the same 403 and no cookie.
  - A route whose groups change gets a new connection channel, so its open connections end at the change.
  - The `loaded:` line counts the routes narrowed to groups.
- **The test provider** (`nextgen debug oidc-provider`): `POST /test/person` takes `groups=G1,G2`, `groups=` (an empty list) or `no-groups=1` (no claim). Without them the person has `family` and `admins`, as every token had before, so earlier scripts see no change.
- **The fake node** prints `    narrowed to N groups: one of the groups "a" or "b"` under such a route.
- **`scripts/groups.sh`**: the fake steps, then the real steps over ssh on `GROUPS_SSH`, or a SKIP for them.

### Files

- In the files this slice held: `internal/kinds/seed.go` (the field), `reads.go` (`RouteGroups`), `release.go` (the pin for 9); `internal/admission/groups.go` (new: P0524 and the names), `signin.go` (the call, the scope check, the lines' inputs); `internal/nodeproto/schema.go` (`Route.Groups`), `conn.go` (`GroupsSince`), `check.go` (version 13 and its pin); `internal/session/signin.go` (`withhold` by protocol), `serve.go` (the call); `internal/agent/gateway/snapshot.go` (`GroupRoutes`, `Route.Groups`), `proxy.go` (`admits`, the load), `signin.go` (`notInGroups`, the two checks).
- **Outside the files held**, each a line or a few:
  - `internal/release/release.go` (9), as the brief told.
  - `internal/view/read.go`: the route's groups into the node's route.
  - `internal/derive/signin.go`: plan's lines and `GroupList`.
  - `internal/agent/agent/gateway.go`: the route under `group_routes`.
  - `cmd/nextgen/fake_run.go` (the fake node's line) and `cmd/nextgen/debug_oidc.go` (a person's groups).
  - `scripts/groups.sh` (new); `scripts/typed-refs.sh` (below); this log.
- Not touched: `internal/controllers` (`signin.go` included: no controller reads the field), `internal/cli`, `scripts/home-trial/install.sh`, `scripts/home-stand.sh`, `verify/attack/`, the documents.

### Differences from the plan, and why

1. **Release 9, not release 8**, on the supervisor's word: release 8 was merged with 1.2 and is being raised on the standing install.
2. **`scripts/groups.sh`**, as the brief named it.
3. **Plan refuses names the gateway could never match** (P0104), beside P0524, which the plan asks for. A route with such a name would admit nobody, in silence.
4. **A node below protocol version 13 is not sent the route at all**, rather than sent it without its groups: its agent would admit every signed-in person. The plan did not say what an older node does.
5. **A refused person gets no cookie**, and loses one they had. That is how "at their next sign-in" in 1.3.3 comes at their next page load, not when a cookie ends.
6. **Steps beyond the PASS lines**: the release 8 store carried forward; a node of version 12 and then 13 again; a person whose token has no groups claim; a removal at the provider and at the route.
7. **The app's log is read through the API** (`logs workload`, slice 1.1): the stock web server's access log names the host, the path and the subject header the gateway sent.

### Shortcuts

- **No diagnosis** for a route a node is not sent because its agent is below version 13: a log line and the node's view only (above, and "Assumed").
- **No real agent of release 8** was run against this control plane. The fake node offering versions 10 to 12 shows what such a session is sent. A gateway process from release 8 given a release 9 snapshot would not read `group_routes` and so would answer 404 on those hosts (read, not run).
- **The test provider signs one person in at a time**, set before each sign-in; it has no login page.

### Pins

- **The seed**: `nextgen debug seed --check` prints `ok sha256:fa29b3f39356c1b73eb4fd6780dd5de96d104e77de5d4adb58e2c4fc1c0b7ef6`, pinned as release 9 in `internal/kinds/release.go` with a note that a release 8 store is carried forward by one finalize entry. Release 8's pin, `sha256:76eb7574f16901e4806deece66b2400467ad5de1e86c8944ba152353ac299d22`, did not move.
- **Node protocol version 13**: `sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6`; `nextgen debug protocol --check` prints `ok` and that hash. Versions 10 (`sha256:7fa0c5f3…`), 11 (`sha256:a9a7ea71…`) and 12 (`sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b`) did not move. `ProtocolMin` stays 10, `ProtocolMax` is 13.

### Mixed versions

- **This control plane with an agent of version 10 to 12**: served at that version; every route with groups is left out of its assignment, with the server's line and the node view's `not served` line; every other route is sent as before. Shown with this binary's fake node offering 10 to 12, then 13 again, which is sent the route.
- **A version-13 agent against a release 8 control plane**: refused S0105, as a version-12 agent was against release 7 (`Negotiate`; read, not run). Install the control plane first, as `install.sh` does.
- **Release 9 on a release 8 store**: carried forward (above), shown by `scripts/groups.sh` on a store a release 8 binary made, with a signed-in route.
- **Release 8 on a release 9 store**: refused as any release below the cluster version is (P0506; not run).

### Results

From `experiments/first-build`, base `f20e0f5`.

- **`bash scripts/groups.sh fake`**, NEXTGEN unset: PASS the fake node steps.
  - Release 8 store: a release 8 binary built from `f20e0f5` made the store (the test provider declared and read, a gateway with a sign-in host, three workloads and route `old`, signed-in, no groups); release 9 printed the plan quoted above ("finalize written at index 1.15: cluster version 9"), cluster version 9, no failed entry, and `get route old --field groups` printed `[]`.
  - 1.3.4: `error[P0524] web.groups: groups narrow a signed-in route to some of the people the identity provider signs in, and this route's who is public: set who to signed-in, or remove groups`, at plan and at apply; and P0104 at plan and at apply for a comma, an empty name, a name listed twice, a space at an end, 129 bytes, 65 groups and a control character. The index stayed 20.
  - 1.3.2: `who: signed-in: anyone that identity provider home (127.0.0.1:19643) signs in and lists in one of the groups "family" or "admins"; any other signed-in person gets 403, on a page that names no group`, and for route `other`: `who: signed-in: anyone that identity provider home (127.0.0.1:19643) signs in; every signed-in person is admitted, since the route lists no groups`.
  - Version 13: the fake node printed `route groups/web web.g.example.com -> web port 8080, who signed-in, where private, 1 backends` and `narrowed to 2 groups: one of the groups "family" or "admins"`; route `other` with no such line.
  - Version 12: routes `other` and `old` sent, `web` not; the server logged and `node fake-a` showed `not served   route groups/web (web.g.example.com, who signed-in, narrowed to 2 groups) on gateway home is not sent to node fake-a and not served there: its agent speaks protocol version 12, below 13, and would admit every signed-in person; the route is served once the agent is upgraded`.
  - Version 13 again: route `web` sent with its groups; no `not served` line.
- **The real steps** on the spike machine, `. ../local.env; GROUPS_SSH=$MICROVM_SSH bash scripts/groups.sh` (the fake steps first, then the phases): `PASS all steps`, and the clean-up left the link, `/run/nextgen` and the cgroup as found, with no nextgen process. The image was pulled from Docker Hub.
  - 1.3.1: alice (`family`) signed in at `https://web.groups.test/` through the gateway on loopback and was served; the app printed `app: web.groups.test /?as=alice 200 subject=alice-1`. bob (`guests`) got 403 at the hand-over, held no cookie for `web`, and his next page load went to the provider (302). The page: "forbidden: you are signed in, but web.groups.test admits only people in certain groups at the identity provider, and your sign-in lists none of them" and "if you were added to one just now, open https://web.groups.test/ again: you will be signed in afresh". bob was served at `other`, which lists no groups. The app behind `web` printed one request line, alice's.
  - No claim: carol, whose ID token has no `groups` claim, got 403 at `web`; the app saw nothing of hers.
  - 1.3.3: with bob given `guests,family` at the provider, his next page load at `web` signed him in again and he was served (`subject=bob-2` in the app's output). The gateway's log had `gateway: sign-in refused: groups/web: in none of the route's groups (bob-2)` and the same for carol, and no group name anywhere; the agent's log had none of bob's groups.
  - Removal: with `family` taken from bob at the provider, his cookie still served him (200). With route `web`'s groups changed to `admins`, his next request got 403 as soon as the gateway loaded the change, his cookie was cleared, his next page load went to the provider, and the app saw nothing. In round 1 the step waited for the load before it asked, and the load came at the next keepalive; the fix round measures from `apply` (below).
- **The other scripts**, with this build (`NEXTGEN` set to it; each builds what else it needs):
  - `bash experiments/conformance/run.sh`: `CONFORMANCE PASS 20/20`.
  - `bash scripts/files.sh fake`: PASS the fake node steps (held, job, old agent, 1.2.4, 1.2.9, frame).
  - `bash scripts/sign-in-cp.sh`: `sign-in-cp: every step passed`. The test provider's tokens are unchanged for it.
  - `bash scripts/stage3.sh`: PASS.
  - `bash scripts/typed-refs.sh`: PASS, after one change: its step 2 expected "release 8 refuses this store at cluster version 2"; the release is now read from `internal/release/release.go`, as `stage3.sh` reads it.
  - `MODE=hook NEXTGEN=<this build> bash scripts/home-sign-in.sh`, as root on the spike machine (the gateway alone, on loopback): `163 passed, 0 failed, 1 not shown`. The one not shown is the gateway from before sign-in (`OLD_NEXTGEN` not set).
  - A grep of `scripts/`, `verify/attack/` and `experiments/conformance` for a release number before "refuses", the protocol range and `ProtocolMax` found nothing else written as 8 or 12: the attack tools read the protocol range and the release from the tree.
- `go test ./...`: ok. `go vet ./...` and `GOOS=linux go vet ./...`: clean. `gofmt -l cmd internal`: nothing.
- From the worktree with `NEXTGEN` and `GROUPS_SSH` unset, `bash scripts/precheck.sh scripts/groups.sh`: build, vet, imports, stage1, stage1-symlink and groups passed, then `PRECHECK PASS (logs removed)`.

### Each new sub-step broken once

Each break was a `go build -overlay` of one changed file, so the tree was never edited. The fake ones ran through `NEXTGEN=<broken binary> GROUPS_NO_R8=1 bash scripts/groups.sh fake`. The real ones ran through `NEXTGEN_LINUX=<broken Linux binary> GROUPS_NO_FAKE=1 GROUPS_SSH=$MICROVM_SSH bash scripts/groups.sh`, and each clean-up left the machine as before. Each failed where it should:

- **1.3.4**, P0524's check taken out (`admission/groups.go`): FAIL in 1.3.4, "nextgen plan -f …/case.json --tenant groups exited 0, want 2".
- **1.3.2**, plan's line for a route with groups made the line for one with none (`derive/signin.go`): FAIL in 1.3.2, "plan of route web lacks "signs in and lists in one of the groups "family" or "admins"; any other signed-in person gets 403, on a page that names no group"".
- **Version 12**, the session's withholding by protocol taken out (`session/signin.go`): FAIL in 12, "a node of version 12 was sent route web: route groups/web web.g.example.com -> web port 8080, who signed-in, where private, 1 backends", that is, the route without its groups.
- **The agent**, a route with groups put among the signed-in routes (`agent/agent/gateway.go`): FAIL at setup on the machine, "1 of those narrowed to groups" not in the gateway's log after 30 s; the gateway refused the entry ("0 of those narrowed to groups"), so the route was not served at all rather than served to everyone.
- **1.3.1**, `admits` always true (`agent/gateway/proxy.go`): FAIL in 1.3.1, "bob, in none of web's groups, got 303 at the hand-over, want 403".
- **1.3.3**, the refusal line naming the person's groups (`agent/gateway/signin.go`): FAIL in 1.3.3, "the gateway's log has no refusal of bob at route groups/web: gateway: sign-in refused: groups/web: in none of the route's groups (bob-2 guests)".
- **Removal**, the 403 not clearing the cookie (`agent/gateway/signin.go`): FAIL in removal, "bob still holds his sign-in cookie for web after the 403".
- **Not broken:** the release 8 store (it checks the finalize, which this slice did not write: one field with a default gives it); no claim (the same `admits` as 1.3.1, which fails first); 13 again (the same withholding as 12).

### Limits

- **A removal at the provider bites only when the person's sign-in ends**, up to `signed_in_for` (12 hours by default). The ways to make it bite sooner are above; none ends one person's sign-in alone.
- **Groups come only from the ID token.** A provider that sends them only from its userinfo endpoint, or names the claim otherwise, gives everyone no group, and the route admits nobody. Plan warns when the provider's recorded description lacks the scope `groups`; it cannot tell what claim a provider will send.
- **Names are matched byte for byte.** `Family` and `family` are two groups, and a provider that sends a group's path or its identifier, not its name, matches nothing. Plan quotes each name so the owner sees what is compared.
- **A refused person makes a round trip to the provider at each page load**, since they hold no cookie at that route, and each refusal is a line in the gateway's log. A script that reloads a refused page can fill the log at the rate it reloads. No limit is set.
- **A node below version 13 does not serve the route at all**, and says so only in the server's log and the node's view. No diagnosis opens on the route (Shortcuts).
- **A gateway from release 8 under an agent from release 9** does not arise in an install made by `install.sh`, which installs one binary for the server, the agent and the gateway and restarts their units together. A gateway handed a snapshot with `group_routes` that it does not know answers 404 on those hosts (read, not run).
- **A change of a route's groups ends every open connection to the route**, the ones of people still admitted too.
- **"The route that admits fewer is served" holds within one gateway entry of a snapshot, not across two entries at one address** (the independent check's finding 2). The gateway keys its hosts by address, and a second gateway entry at the same address that lists the host as signed-in with no groups, or as public, replaces the narrower route without a log line: the check got 200 for a person in no listed group, and for anyone. The control plane does not make such a snapshot today: plan refuses a second route at one host anywhere in the cluster (R0203, tried from another tenant). Plan does accept a second gateway at the first one's address on the same node (exit 0, tried by the check; it predates this slice), so two gateways each with a route at one host are refused only by R0203. Someone on the node link could send the route as public anyway, so this gives them nothing new. The gateway was not changed.
- One machine, one node, one gateway, the test provider, two whole runs of the real steps that passed in round 1 and two in the fix round. No real provider, no real browser.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). A route with groups is not sent to a node below version 13, with a log line and the node view's `not served` line, and no diagnosis.** A diagnosis would need a controller to read `route.groups`, and that would change its declaration and refuse a release 8 store (P0522). To overturn: a controller reads it, and the next raise takes a fresh store.
2. **New: for the owner to overturn (code). The snapshot carries routes with groups in a list of their own, `group_routes`**, so a gateway that does not know them serves nothing there (404), never every signed-in person.
3. **New: for the owner to overturn (design). A refused person is given no cookie at that route, and loses the one they had**, so each page load of a refused person signs in again at the provider. That is what lets a group added at the provider admit at once. The cost is a provider round trip per refused page load.
4. **New: for the owner to overturn (code). Each 403 is logged**, with the route and the person's subject, and never a group.
5. **New: for the owner to overturn (design). Group names are matched byte for byte**, case and all; no folding, no prefix and no path matching.
6. **New: for the owner to overturn (code). Of two routes at one host within one gateway entry, the one that admits fewer is served.** Plan already refuses two routes at one host (R0203); this is the gateway's own defence against a snapshot that has them. Across two gateway entries at one address it does not hold (Limits).
7. **New: for the owner to overturn (code). A change of a route's groups ends its open connections**, as a change of its kind does, so a person a change leaves out loses an open WebSocket too.
8. **New: for the owner to overturn (code). Names the gateway could never match are refused with P0104**, with the gateway's own rule for a person's groups: 1 to 128 bytes of UTF-8, no control character, no comma, no space at either end, at most 64, none twice. No new code.
9. **New: for the owner to overturn (code). Plan prints each group name quoted, with every character outside ASCII escaped** (since the fix round).
10. **New: for the owner to overturn (code). Plan warns when the provider's recorded description does not list the scope `groups`**, and does not refuse: some providers send the claim without the scope.
11. **New: for the owner to overturn (code). The test provider's groups per person** (`groups=`, `no-groups=1`); without them every token keeps `family` and `admins`, as before.
12. **New: for the owner to overturn (code). `scripts/groups.sh` takes `NEXTGEN_LINUX` (a prebuilt Linux binary) and `GROUPS_NO_FAKE=1`**, so a break can run the real steps alone.
13. **New, fix round: for the owner to overturn (code). A change to a route, a gateway, an identity provider or a tenant asks every node's session to resend its set at once**, as a workload, an instance or a removal already did, so nothing that narrows a route waits for the keepalive. The cost is below ("Fix round").

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for a documents pass. **ADR 0025** (sign-in and route reach), in the decision:

> A signed-in route may list groups. The gateway then admits a signed-in person only when the provider's groups claim, read at sign-in and kept with the sign-in, lists one of them, matched exactly; anyone else gets 403 on a page that names no group, and no cookie at that route, so their next page load signs in again. A group added at the provider admits at the person's next sign-in; one taken away keeps the route until the sign-in ends, up to the provider's sign-in lifetime, unless the group is taken off the route, which bites at the next request. Plan refuses groups on a route that is not signed-in (P0524). A node whose agent does not know groups is not sent the route.

**`docs/design.md`** (Gateway, who a route admits): "public, signed-in, or signed-in and in one of the route's groups at the identity provider". **ADR 0028** (the node protocol): version 13 adds a route's groups; a control plane sends an older agent no route that has groups. **`CONTEXT.md`**, the entry for Route: "who may use it (public, signed-in, or signed-in and in one of its groups)". No new term: a group is the identity provider's, and this design does not keep a list of people.

### The invariants the steps prove

1. **A person in none of a route's groups never reaches its app**: 1.3.1, no claim and removal, each by the app's own access log.
2. **No node serves a route with groups to every signed-in person**: version 12 is not sent it, the gateway refuses it among the signed-in routes (the agent's break), and a version-13 node enforces it.
3. **No group is written to a log or a refusal page**: 1.3.3 on the gateway's and the agent's logs, the 403's page, and the session's line at version 12.
4. **A refused changeset writes nothing**: 1.3.4, the index unmoved over eight refusals.
5. **A release 8 store is carried forward with every route reading `groups` as `[]`**, which admits as before.

### The feature table

The nearest row is the one for sign-in at the gateway. Proposed: "A signed-in route can be narrowed to the identity provider's groups: a person in none gets 403 and the app sees nothing; a group added admits at the next sign-in, one removed keeps the route until the sign-in ends (12 hours by default)."

### Fix round, after the independent check

The independent check found that a change to a route's groups reached the gateway at the session's next keepalive, up to about 5 s later, not at the person's next request. It measured a person shut out being served 5, 42 and 42 more times (over up to 4.8 s), and every one of those requests reached the app. On a node below version 13, a route that gained groups was withdrawn only after 41 and 42 more requests, the same wait. The cause is in the change feed: it asked the sessions to resend their sets only for a removal, a workload or an instance. The check also found two low points (below). This round changed `internal/controllers/feed.go`, `internal/derive/signin.go`, `scripts/groups.sh` and this log. The seed and the node protocol did not change.

**What the kick costs.** The change feed now asks every node's session to resend its set when a route, a gateway, an identity provider or a tenant changes, as it already did for a workload, an instance or a removal.

- **One kick.** A kick is a send, without waiting, on each open session's channel, and the channel holds one. The session then reads the store once and works out the node's whole set: assignments, gateways and their routes, volumes, certificates and sign-in keys. It sends the set only when it differs from the last one sent. Each session already does that work at every keepalive, every 5 s.
- **What a route change costs.** One more of those reads for each connected node. One snapshot goes to each node whose set changed, which means the nodes with a gateway that serves the route.
- **No storm.** The feed kicks once per row, not once per commit. A changeset of many routes therefore kicks many times, but each session's channel holds one kick. A burst gives at most one set being made and one waiting for each node, whatever the number of rows.
- **Who writes these rows.** Routes, gateways, identity providers and tenants are written by people, so these kinds add few kicks beside those that instance rows already caused.

**What else narrows access, and what it waits for.** Each item comes from reading the code. Only a route's groups were measured.

- Groups narrowed, `who` changed from public to signed-in, or `where` changed from internet to private: at once, through the route kick. For groups, measured at 12 to 13 ms (below).
- A route removed: at once. Its tombstone kicked before this round. A route that something still holds is first marked retiring, and that row now kicks too. A retiring route is not sent.
- A route that gains groups is withdrawn from a node below version 13: through the same kick. Not measured since this change.
- A gateway's reach or address changed: at once, through the gateway kick. A gateway removed: at once, through its tombstone.
- An identity provider's issuer, client or `signed_in_for` changed: at once, through the identity provider kick. A lower `signed_in_for` bounds only sign-ins made from then on, since each cookie carries its own end.
- A tenant's default gateway changed: at once, through the tenant kick.
- A sign-in key rotation: the key before it is still sent for one sign-in lifetime after the newest version is written, on purpose. It is dropped when the next set is made, at the next keepalive, so up to 5 s after that lifetime ends. Listed, not changed: the drop follows the clock, not a change, so no kick fits it.
- A new version of the identity provider's client secret: sent at the next keepalive, up to 5 s. It does not narrow who is admitted. Listed, not changed.
- An API grant removed: at the next API request, since each request reads the grants from the store.
- A node's role grant removed: checked only when the node's session opens (read, not run). A node token taken out of the token file ends that node's sessions.

**The change.** In `dispatch` (`internal/controllers/feed.go`), the condition for a kick gains the route, gateway, identity provider and tenant kinds. That is one line of the condition and its comment. Nothing else in `internal/controllers` changed.

**Measured** on the spike machine. After each change to route `web`'s groups that left bob out, he asked every 0.1 s from the moment `apply` returned, each request with a path of its own, until his first 403. The step runs three rounds, letting him back in between them.

- **With the kick:** 13, 12 and 12 ms, with no request served before the 403 (the final whole run). The run before the tenant kind was added: 13, 13 and 12 ms.
- **Without the kick** (break b8, below): the first round failed at 1156 ms with 10 requests served. Before the tenant kind was added, the same break failed at 1046 ms with 9 served. Earlier runs of it gave 936, 1043 and 1047 ms. On this machine some other change kicked the sessions about 1 s after each apply (not traced). The check's 4.8 s is the keepalive.

**The script's removal step** now measures the time itself.

- After `apply` returns, bob asks every 0.1 s until his first 403. The step fails at 7 s.
- It asserts that his first 403 came in under 500 ms, in each of three rounds.
- It asserts that the gateway logged a new load, that the app logged exactly the requests that were served (counted by their paths) and not the refused one, and that bob's cookie was cleared.
- The bound is 500 ms, not 1 s. Without the kick the first 403 came at about 1 s on this machine, and with a 1 s bound and one round the break once passed (936 ms).

**Round 1's claims, corrected.** Round 1 said, in "Where groups come from", item 1, that a group taken off the route "bites at the person's next request (shown)". It did not until this round, because the step waited up to 20 s for the gateway to load before it asked. That item and the Results bullet now say so.

**Finding 2, written as a limit.** "The route that admits fewer is served" holds within one gateway entry, not across two entries at one address (Limits, above). The gateway was not changed.

**Finding 4, fixed.**

- Plan printed a zero-width space and a no-break space escaped, but a decomposed letter raw. So "café" with a composed letter and "cafe" with a combining accent looked the same, though the gateway compares them as two names.
- Plan's who line now quotes each group name with every character outside ASCII escaped (`strconv.QuoteToASCII` in `derive.GroupList`): `"caf\u00e9", "cafe\u0301" or "zero\u200bwidth"`. Step 1.3.2 plans a route with those three names and checks the line.
- Not fixed: plan's field line, `groups (field 8) = [...]`, still prints the names raw. It is written by `internal/cli`, which this round could not touch. It sits beside the who line, which tells the names apart.

**Results of this round**, from `experiments/first-build`:

- `GROUPS_SSH=$MICROVM_SSH bash scripts/groups.sh` (the fake steps, then the real steps on the spike machine) printed `PASS all steps`, and the clean-up left the machine as found. Two PASS lines are new:
  - 1.3.2 ends "(names that look alike are told apart: every non-ASCII character escaped)".
  - Removal reads "his first 403 came 13 ms with 0 served, 12 ms with 0 served, 12 ms with 0 served after apply returned, in three rounds (bound 500 ms each, asking every 0.1 s)".
- With `NEXTGEN` set to this build, `bash scripts/sign-in-cp.sh` printed `sign-in-cp: every step passed` and `bash scripts/controllers.sh` printed `PASS` (46 steps, 1.1 to 5.10, none failed).
- From the worktree with `NEXTGEN` and `GROUPS_SSH` unset, `bash scripts/precheck.sh scripts/groups.sh`: build, vet, imports, stage1, stage1-symlink and groups passed, then `PRECHECK PASS (logs removed)`.
- `go test ./...`: ok. `go vet ./...` and `GOOS=linux go vet ./...`: clean. `gofmt -l cmd internal`: nothing.
- The pins did not move: `nextgen debug seed --check` prints `ok sha256:fa29b3f39356c1b73eb4fd6780dd5de96d104e77de5d4adb58e2c4fc1c0b7ef6` and `nextgen debug protocol --check` prints `ok sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6`.

**Each change broken once**, by a `go build -overlay` as before:

- **b8**, the four new kinds taken out of the kick's condition: FAIL in removal, "round 1: bob's first 403 at web came 1156 ms after apply returned, want under 500 ms (10 requests served before it)".
- **b9**, `strconv.Quote` in place of `strconv.QuoteToASCII`: FAIL in 1.3.2, "plan of route web with names that look alike lacks "lists in one of the groups "caf\u00e9", "cafe\u0301" or "zero\u200bwidth"; any other"". The plan printed the three names raw.

**Not run in this round:**

- The check's three attack scripts under `verify/attack/`.
- The wait measured for a route withdrawn from a node below version 13.
- `scripts/home-sign-in.sh`, the conformance suite, `files.sh`, `stage3.sh` and `typed-refs.sh`, since the gateway, the seed and the protocol did not change.
- A sign-in key rotation or a client secret change, timed.

## Build log: a cache that cannot vouch is a miss

Built on `382d8f2`, release 10 (open). One builder, in its own worktree; nothing committed. A defect found on the install that keeps its store: an agent of release 9 or later refused every start of an image named by its index's digest when the cache had been filled by a release 8 agent. That agent wrote the manifest skopeo chose under the reference, and no index. The newer agent found no index to vouch for that manifest, refused ("... and no index sha256:D that lists it; the cache was changed after the pull ..."), and never pulled again. On the install carried from release 8 to 9, eight instances stayed down at the first reboot until the cache was set aside by hand. No seed change, no release raise, no node protocol change, no new diagnosis code, no new controller.

### What was built

- `internal/agent/image/image.go`. `agrees` returns `*unvouched` when the cache holds a manifest under a reference by digest that is not the declared digest and holds **no blob** of the declared digest. `Pull` takes that as a miss: it does not reset the cache, it reads the index from the registry (`keepIndex`, hashed against the declared digest before it is kept), runs skopeo, and checks what skopeo wrote against the kept index (`vouched`), exactly as for a first pull. On success it writes one line: "image REF: the node's image cache holds manifest M under REF, not the declared D, and no index D that lists it, so the cache could not vouch for it; pulled it again: the registry served index D, which lists manifest M for linux/ARCH, and the cache now holds both". On failure the error says both: "..., so the cache cannot vouch for it; it was pulled again, and the pull failed: ERROR". That is a failed pull (R0101), retried with the usual backoff. An index kept for the miss is removed again if skopeo then fails, so the cache is left as it was. `UnpackDigest`, after a pull, still refuses an unvouched manifest (`vouched`): the index vanished between the pull and the unpack. `Cache.Logf` takes the line; nil writes it to standard error.
- `internal/agent/image/image_test.go`: `TestUnvouchedIsAMiss`, with skopeo played by a script. Twice with the registry down: a failed pull naming both digests, the cache unchanged, one try each time. Then with it back: pulled, index kept, one line, then served from the cache.
- `scripts/unpack-digest.sh`: steps U.a, U.b and U.c; a `DIGEST_SSH` mode (with `DIGEST_SSH_CONFIG`) that runs the node part over ssh, as `zstd-image.sh` does. U.b makes the registry unreachable with a `skopeo` wrapper first on the agent's PATH, which sends the real skopeo through a proxy that nothing serves while a file exists.
- `scripts/carry-forward.sh`: **not changed.** The fake node cannot show this. It has no image cache: it reports the SHA-256 of the image's name as the digest (`internal/fakenode/sim.go`, `fakeDigest`) and never pulls or unpacks. So restarting an instance on it passes with the defect or without it. A real-node step would be this. A real node's agent of the old release starts a workload named by an index's digest. The store and the agent are then raised. The agent restarts on the new binary with its cache kept, and the step checks that the instance runs again with the same `image_digest`, that the cache now holds the index, and that the agent's output has one "pulled it again" line. Not built.

### Miss or refusal, case by case

A reference by digest, `REPO@D`, with manifest M under its name in the cache:

- **M is D**: taken, no pull (unchanged).
- **M is not D, and the cache holds no blob D**: **miss**. This is the release 8 cache. A different image cannot come in through it. The index the registry serves must hash to D, or nothing is kept and the pull fails. skopeo copies by digest. The manifest it writes must be one the kept index lists for linux and this architecture, or the start is refused. The manifest is hashed by `check`, and every blob is hashed again at the unpack (`verify`). So the miss trusts nothing the cache held that a first pull would not.
- **M is not D, blob D is in the cache and is an index that does not list M**: **refusal** (R0109), as before. The cache contradicts itself. U.c.
- **M is not D, blob D is in the cache and does not hash to D, or is not an index**: **refusal**, as before (DG.2 is the second: blob D is image A's manifest, under a name pointed at B). No agent leaves this state, since a release 8 agent never wrote an index and a manifest named by its own digest sits under that digest.
- **Blob D is there but cannot be read** for a reason other than absence: refusal, as before.
- **A blob of M that does not hash to its digest**: refusal (DG.4, DG.5), as before.
- **A declared digest that is not sha256 and 64 hex digits**: refusal, as before.
- **The name moved between the pull and the unpack**, or the index vanished in that gap: refusal (DG.1), as before. The next start meets a miss and pulls again.

### Results

From `experiments/first-build`, `NEXTGEN` and `STAGE4_VM` unset, on a fresh amd64 test VM (Ubuntu 24.04, runsc, skopeo 1.13.3, umoci 0.4.7) reached through the supervisor's ssh configuration:

- `DIGEST_SSH=… DIGEST_SSH_CONFIG=… NEXTGEN_LINUX_BIN=… scripts/unpack-digest.sh`: `unpack-digest.sh: 9 of 9 passed`, run three times (once inside the precheck). The new lines:
  - `PASS U.a a cache holding busybox's manifest under its index's digest and no index: one more pull, the agent says why, the instance runs sha256:66a6306d…, and the cache now holds the index`
  - `PASS U.b the same with the registry unreachable: the start fails saying the cache cannot vouch and the pull failed, the cache is left as it was, and with the registry back the next start succeeds`. The view said "error[R0101] ub: image docker.io/library/busybox@sha256:a7dbc319… cannot be pulled / the node said: the node's image cache holds manifest sha256:66a6306d… under …, not the declared sha256:a7dbc319…, and no index sha256:a7dbc319… that lists it, so the cache cannot vouch for it; it was pulled again, and the pull failed: skopeo inspect …: proxyconnect tcp: … connection refused".
  - `PASS U.c an index in the cache that does not list the manifest under its name is still refused (R0109), and nothing is unpacked`
  - DG.1 to DG.6 passed unchanged.
- `scripts/precheck.sh scripts/unpack-digest.sh` (with the ssh variables set): build, vet, imports, stage1, stage1-symlink, unpack-digest passed; `PRECHECK PASS (logs removed)`.
- `go test ./internal/agent/... ./cmd/...`: ok. `go vet ./...`, `GOOS=linux go vet ./internal/agent/...`: clean. `gofmt -l cmd internal`: nothing.

### Breaks

- **The main one, the miss turned back into the refusal** (a `go build -overlay` of `image.go` whose `Pull` returns `vouched`'s refusal for an unvouched manifest, which is what the code did before): `FAIL in step "U.a …": ua: ready is "unknown" after 120 s, want "ready"`. The view showed the incident's own words: R0109, "the node's image cache holds manifest sha256:66a6306d… under docker.io/library/busybox@sha256:a7dbc319…, not the declared …, and no index … that lists it", failures in a row 5, backoff 80 s. DG.1 to DG.6 passed with the break.
- By `go test -overlay`, not on a node: a cache index that does not list M taken as a miss failed `TestUnpackBoundToDigest` ("the pull skipped", which wants a refusal). The failed pull's error without the miss's words failed `TestUnvouchedIsAMiss` ("want sha256:… in it").

### Limits

- The release 8 cache was made by removing the kept index from a cache this agent filled. A release 8 agent ran the same skopeo copy into the same layout, so the two should be the same layout, but that is inference: no release 8 agent was run.
- One amd64 machine. arm64 was not run. No independent check.
- Not shown: the kept index removed after a skopeo copy that fails once the index was read (in U.b the read itself fails first).
- `nextgen agent try` takes the same path, but it was not run.
- The line goes to the agent's standard error, which is its output and journal, not `DIR/log`, until the agent wires `Cache.Logf` (below).

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). Only a missing blob of the declared digest is a miss.** A blob of the declared digest that is there and does not vouch is refused, as before. This keeps DG.2 a refusal: there the cache holds image A's manifest by its own digest, under a name pointed at B. The brief's words, "no index with the declared digest in the cache", would also make that case a miss. A miss would still be safe there, since the pull re-verifies.
2. **New: for the owner to overturn (code). A miss keeps the cache.** It does not empty it as a short image does. Other images stay, which matters when the registry is unreachable.
3. **New: for the owner to overturn (code). The line goes to standard error when no `Logf` is set.** One line outside this slice's files would put it in `DIR/log` too: in `internal/agent/agent/agent.go`, after `ag.logw` is opened, `ag.cache.Logf = ag.logf`.
4. **New: for the owner to overturn (code). A failed pull after a miss is R0101**, the code for any failed pull, with both facts in the node's words. No new code.

### What this means for the ADRs and `CONTEXT.md`

For `docs/design.md`, Artifacts, the first build's paragraph, after the sentence on refusals: "A cache that holds, under a reference by digest, a manifest it cannot vouch for, with no index of the declared digest, is a miss: the node pulls again with every check of a first pull. A cache that contradicts itself is refused." `CONTEXT.md`: no new term.

### The invariants the steps prove

1. A cache an older agent filled does not stop a start: the node pulls again, and runs the manifest the declared index lists (U.a; broken by the main break).
2. A failed pull after a miss leaves nothing that stops a later pull, and says both causes (U.b).
3. A cache that contradicts itself is still refused, and nothing is unpacked (U.c, DG.2).

### The feature-table sentence

The row for images and the workload unit gains: "A cache filled by an older agent is pulled again, not refused: what the cache cannot vouch for is a miss, and what contradicts it is refused."
