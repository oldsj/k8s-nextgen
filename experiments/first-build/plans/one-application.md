# One application, operated

The goal, in the owner's words of 12 December 2026:

> Make one representative stateful household application easy to install, use, change, diagnose and recover from a clean machine, using only the shipped tools and written instructions. Demonstrate it from another device. Measure the complete installation's resource cost under realistic use. Fix the most important usability, safety and resource problems discovered.

Its limits, in the same words:

> No production changes, no real data or credentials, and no expansion into deferred subsystems.

The thought behind it. The unit of progress changes from a feature built to an application operated. Much of what an application needs exists in the build, each piece shown by its own script. The work now is to make the pieces work together for someone who has not read the code: they open the application from another device in a real browser, change its configuration, upgrade its image, rotate a credential, find and repair a deployment that was broken on purpose, and bring back yesterday's data. What they type, what they have to learn and where the documents fail them are counted, and the worst is fixed. Then the whole install is weighed: at rest, with one application, with several, during a backup and a restart.

It is planned at commit `64d085e`, release 12 (open), node protocol 16. No code was written and no machine was started for it. The binary was built once on a laptop to read its usage text. Every "today" below was read from the code, the scripts or the documents at that commit, and says where; a line marked *inference* was reasoned and not read. Paths are under `experiments/first-build` unless they start with `docs/`.

It answers three of the four questions in [intent.md](../../../docs/intent.md): is the first cluster still easy, is it safe with nothing set, and is it simpler than what it replaces. Where easy and safe pull apart, this plan takes the safe side and counts the step it costs, as [first-fifteen-minutes.md](first-fifteen-minutes.md) did.

Sizes are **S** (one build and its script, a few hours of one builder) and **M** (two of those). Every size is a guess. A code in square brackets is a placeholder: the supervisor allots it.

## The answers, in short

1. **The application is Vikunja**, a public to-do and chore list: one web workload, Postgres, two volumes, two secrets, one private route. The second candidate was Immich. Neither was run with its database in the image sweep, so the first thing built is the application's first start ("The application").
2. **The walk today stops at its second task.** The one command the page gives makes a node with no volume group and no restic (`scripts/first/install:595`), so a newcomer cannot declare a volume at all. Every script that shows a volume or a backup installs another way, with a second disk prepared by hand (`scripts/lose-the-machine.sh:339, 382`). Of the nine tasks, only the install works as documented from end to end. The first page covers a page with no data and what to read when it does not start; no public page says how to do the rest ("What each task takes today").
3. **So the first walk gives hints, and counts them.** A fresh agent given only the public documents would stop at task 2 and teach nothing about tasks 3 to 9. In W0 a sealed sheet holds one hint for each task, written from the scripts that show the piece works. Taking a hint is counted as one time the documents were not enough. The repeat walk has the same sheet, and its target is no hint taken.
4. **Another device is a second test machine with a real browser**, on the node's network, that resolves the name and trusts the root by steps the page gives. It stands in for a laptop well and for a phone badly: a phone has no hosts file, and nothing in the build answers a query for the name (`internal/derive/routes.go:168`). The page says so, and the owner decides whether a name a phone can resolve is built (needs-owner 1).
5. **Seven fix slices are named from the reading**, and W0's row reorders them. None needs the seed or the node protocol as planned. If W0 shows one does, all such changes go into one slice, S, in release 12, which is open.
6. **The resource cost is measured with the tool that exists** (`scripts/measure.sh`), which has never been run against a real install (`plans/home-cluster.md`, "Build log: measuring an install"). It gains PSS and a short sampling period for marked events. The machine is the documented one, 2 GiB, and the figure that matters most is how much of it is left.
7. **Nothing here touches the standing install, real data or a real credential.** Every secret in the walk is generated on the test machines and dies with them.

## What each task takes today

Read, not run. "Works as documented" means a public page gives the commands and a measured walk or a script has run them. "Undocumented" means a script shows it and no public page says how. "With friction" names the friction. "Missing" means no path exists that a person could follow without the source.

| # | Task | Today | Commands and concepts, as far as reading tells | How it is known |
|---|---|---|---|---|
| 1 | Install | **Works as documented.** | 2 commands, about 20 s. Concepts: none before the first page | `docs/getting-started.md:24-47`, and its measured rows (`:304-314`) |
| 2a | Declare a web workload and a private HTTPS route with sign-in | **Works as documented**, for a page with no data | 1 file, 1 command. Concepts: workload, route, plan, member | `docs/getting-started.md:49-84`; the eighth measured row |
| 2b | A database beside it, called by name | **Works, undocumented.** | One more workload and `calls`. The callee's name is written into the caller's hosts file | `internal/agent/agent/exe.go:765-774`; `examples/home3/app.json` (`calls: ["pg"]`, `PGHOST=pg`); `scripts/home3.sh:290-296`. Every example is JSON: no TypeScript declaration of an application with data exists anywhere |
| 2c | A volume | **Missing on the documented install.** | The one install command starts the agent with no volume group and installs no LVM. A declared volume then leaves its workload not started: the node fails the start with the words "this node has no volume group: start the agent with --volume-group NAME" and tries again every two seconds. *Inference*: a person reads them under R0112, "the node reports a pinned volume missing"; no script runs the case. By hand: install `lvm2`, make a volume group on a second disk, run the inner install script with `--volume-group` | `scripts/first/install:92` (packages), `:595` (no `--volume-group`); `internal/agent/volume/volume.go:82`; `internal/agent/agent/exe.go:302-308`; `internal/agent/agent/volumes.go:271-286`; `internal/kinds/seed.go:585-589`; `scripts/lose-the-machine.sh:337-339, 382` |
| 2d | Secrets | **Works, undocumented, in two tools.** | `nextgen secret generate NAME FIELD` first, then the declaration names it; apply before the secret exists is refused with the fix (P0501). A value reaches the workload as a file under `/run/secrets/`, mode 0400, or as an environment value. A secret cannot be declared in the file. Concepts: secret, field, version | `internal/admission/secrets.go:38, 510`; `internal/admission/evaluate.go:200-202`; `internal/kinds/seed.go:466-485`; `scripts/stage2.sh:1376-1479` |
| 2e | Backups | **Works with heavy friction, undocumented.** | The node has no restic. The target must be restic's REST server over HTTPS, declared as `backup_target` named `default` in the root tenant with a credential secret. The script that sets one up is not in the bundle: it runs from a checkout on a laptop with ssh to both machines, nine commands. Once a target exists, every volume is backed up daily with nothing set, and with none the plan warns (W0302): those two defaults are right. Concepts: backup target, repository, the root tenant, the recovery key | `scripts/home-trial/install.sh:512`; `internal/kinds/seed.go:153-155, 416-421`; `internal/admission/shapes10.go:79-94`; `internal/admission/backups.go:18-20`; `scripts/first/bundle.sh:64-65`; `scripts/home-trial/backup-target.sh:17-21`; `plans/lose-the-machine.md:1519-1529` |
| 3 | Open it from another device | **Never run in a browser.** On paper: works with friction, half documented | A hosts line on the device; the root copied from the node and trusted, with no steps given for any system; a code read from the browser and typed on the node as root. A device with no hosts file has no path. The root comes only from the command line on the node: port 80 serves a redirect and nothing else | `docs/getting-started.md:276-283`; `internal/derive/routes.go:168, 179-180`; `internal/agent/gateway/proxy.go:755-764`; `plans/first-fifteen-minutes.md:743` |
| 4 | Use it | Not the platform's, but the gateway sets its limits | Bodies of any size; 60 s for an instance to send its response headers; WebSocket over HTTP/1 only | `internal/agent/gateway/proxy.go:20-22, 74-79, 662-692` |
| 5 | Change configuration | **Works, undocumented.** | Edit the file, `apply -f FILE --wait`. The plan prints each changed field, old and new, with its effect (`restart` for an environment value). *Inference* from how a field's value is displayed: the whole environment map is printed twice, old and new, not the one value that changed. The instance is stopped, then started. `--wait` follows a changed workload in the code; no script runs it on a change | `internal/cli/write.go:183-207`; `internal/kinds/types.go:273-288`; `internal/kinds/seed.go:128-144`; `internal/cli/applywait.go:128-134`; `scripts/first-apply.sh:158-163, 175` |
| 6 | Upgrade an image, by digest | **Works, undocumented, with friction.** | The image is written `NAME@sha256:...`; the node checks what it pulled against it. The plan prints the two strings and "replace", nothing more. A tag is allowed, is not resolved and is recorded nowhere: the node runs what it first pulled under that tag. The digest that runs is shown only by `view workload NAME --field image_digest`. The old instance is stopped before the new image is pulled, so the application is down for the pull, and stays down if the pull fails (*inference* from the order in the code). No rollback | `internal/agent/image/image.go:58-65, 164-169, 336-348`; `internal/cli/nodes.go:278-284`; `internal/agent/agent/exe.go:157-175, 270`; `plans/home-cluster.md:604` |
| 7 | Rotate a credential | **One command for a secret only the workload reads; missing for a database password.** | `nextgen secret generate NAME FIELD` writes a new version and restarts every workload that runs the secret, in one changeset; `--plan` shows it first. A database keeps its own copy of the password inside its volume, and Postgres as the examples run it reads the file only when it first makes its data. Nothing runs a command in an instance, and a job cannot hold the old and the new version together: a workload runs one version of a secret. So after the one command the application holds a password its database does not know. No script rotates a database's password | `internal/secrets/service.go:192-195`; `internal/cli/secret.go:46`; `internal/admission/secrets.go:440-449, 719-720`; `examples/postgres/pg.sh:1-3`; `plans/home-cluster.md:560-564`; `scripts/stage2.sh:1376-1479` |
| 8 | See why it is broken, and repair it | **Works when you know which object to ask about; nothing lists what is wrong.** | `apply --wait` ends with the diagnosis, its help, the last lines the process printed and two commands. Later: `explain KIND NAME`, `logs workload NAME`. `status` gives figures for the whole cluster and no diagnosis. `list diagnosis` prints stored objects with no code and no word on whether each is open. An application that cannot reach its database has no diagnosis of its own: *inference*, it shows as R0105 (a port does not accept connections) or R0104 (exited after it was ready, "its last output says why"). A full volume: nothing found | `internal/cli/applywait.go:261-264, 323-347`; `internal/cli/explain.go:85-175`; `internal/cli/cli.go:407-412, 626-655`; `internal/kinds/seed.go:526-590`; `docs/getting-started.md:254-274` |
| 9 | Bring back yesterday's data | **Missing.** | The plan that built backups says so: "the command for that with the app running is not designed". `volume replace` is refused while the node holds the volume (P0511); `from_backup` on a volume already made is refused (R0309). What a test script does on a real node: delete the workloads, delete the volume (the node sets the old copy aside), declare the volume again with `from_backup`, wait, declare the workloads again. A backup is chosen by its identifier or as `newest`, never by time, and the list with times comes only from a command that needs the repository's address, the credential file and the root key. Two volumes are two repositories with nothing that pairs them | `plans/lose-the-machine.md:381`; `internal/api/volumes.go:75-78`; `internal/admission/frombackup.go:15-26`; `internal/agent/agent/restore.go:227-242`; `scripts/backup-node.sh:664-720` (step L5.1); `cmd/nextgen/backup_offline.go:20-37` |
| | The cost of the whole install | **Never measured.** | A tool exists that samples memory, CPU and disk from outside and changes nothing. It has not been run against a real install. It reads RSS and cgroup figures every five minutes, with no PSS. Figures on record are single readings from other work: the server 35 to 61 MiB over 1,000 applies, the agent 22 to 30 MiB, the gateway 18 to 20 MiB, a sandbox's own share about 12 MiB | `scripts/measure.sh:1-60`; `plans/home-cluster.md:1770` ("The sampler has not met a real node"); `plans/home-trial.md:2530-2534, 3062-3066`; `docs/build-plan.md:155` |

**What the table says.** Three things are missing outright and each stops a newcomer: a node that can hold a volume, a way to bring data back while the cluster runs, and a rotation of a password a database also holds. Three more work only from a checkout or with details of the implementation: setting up backups, trusting the root on a device, and finding what is wrong without knowing where to look. The rest works and is written down nowhere a newcomer reads. The pieces are there; the path between them is not.

**Two defaults that are already right**, and stay: a volume is backed up unless it says otherwise, and a route is private and for members unless it says otherwise.

## The application

What it must be: public, small, with a web interface, a database and a volume, able to be filled with generated data, able to start in the Sandbox class as the build runs it today, and not one of the owner's own private applications.

What the image sweep says ([x6-image-sweep/README.md](../../x6-image-sweep/README.md)): of 35 public images, none was run with its database. The sweep stopped at the listener check ("Nothing was served beyond the listener check"), and the three applications that need a database are listed as "Starts, needs X". So no application is known to run whole in the Sandbox class. What is known piece by piece:

- **Postgres runs with a Pinned volume, as user 1000:1000, on a real node**: `docker.io/library/postgres:17.12-alpine3.25` in `examples/postgres/postgres.json`, applied by `scripts/home3.sh:290-296` and `scripts/lose-the-machine.sh:299-315`, and served on the standing install (`scripts/home-stand.sh:597-607`).
- **Valkey starts as it is**, on `::`, at 14 MiB (the sweep's first table).
- **Servers written in Go, Node, Bun, Java, .NET and Rust bind `::` by default** (the sweep, "By rule").
- **The build gives an instance a writable root**, runsc's overlay (`internal/agent/sandbox/spec.go:136-137`), so the sweep's commonest stop, a read-only root, does not apply to the build itself (the sweep says so under "By rule").

Two candidates:

| | Vikunja | Immich |
|---|---|---|
| What it is | To-do and chore lists for a household | The household's photos |
| Workloads | 2: the server, Postgres. A cache (Valkey) is optional | 4: the server, machine learning, Postgres with a vector extension, Valkey |
| Volumes | 2: the database, uploaded files | 2: the database, the photos |
| In the sweep | No. Its database image and its optional cache are | The server ("starts, needs a database"), machine learning (223 MiB) and Valkey are. Its Postgres image is not |
| Memory at rest | Not measured. *Inference*: tens of MiB, a single Go binary | Over 500 MiB before a photo is added (*inference* from the sweep's 223 MiB for one of four) |
| A secret as a file | Yes: any setting is read from a file with `_FILE` on the variable's name (its documentation, "Reading config values from files", read on 12 December 2026) | Yes for the database password (*inference*, from memory of its documentation; not read for this plan) |
| Generated data | Its HTTP API: projects, tasks, attachments | Its HTTP API: generated images |
| An upgrade that changes the database | Yes: it migrates at start | Yes |
| On a machine of 2 GiB | Fits (*inference*) | Tight with the control plane beside it; its machine learning fetches models at first use |

**Chosen: Vikunja.** It is small enough that the walk's minutes are the platform's and not the application's, it fits the documented machine, and it has every part the tasks need: a database to migrate, files beside the database so a restore must bring both back to one moment, a secret that both it and the database hold, and a setting whose change can be seen from outside. Immich is the truer household application and the heavier one; it is the first of the "several" in the resource measurement only if the owner wants it there (needs-owner 4).

Looked at and left: ntfy and copyparty (each keeps its data in a file on a volume, with no database workload); Pocket ID (an identity provider that signs in with passkeys only, so a headless browser cannot use it simply); Seerr (it serves nothing without a media server behind it); RomM (MariaDB, and it writes under `/etc/nginx` at start).

What the walk's application is, exactly:

- **The server**: `docker.io/vikunja/vikunja`, two releases chosen by W0's builder, each written by digest: the release before the newest for task 2, the newest for task 6. Its settings are environment values; its two secrets are files under `/run/secrets/`.
- **Postgres**: the image the build's scripts already run, by digest.
- **Volumes**: `tasks-db` for Postgres and `tasks-files` for uploads (the server keeps them under `/app/vikunja/files`, its documentation says).
- **Secrets**: `tasks-db` with a field `password`, and `tasks` with a field `secret` (the value that signs the application's own sessions). Both made by `nextgen secret generate`, never typed.
- **The route**: `tasks.home.internal`, `certificate: "cluster"`, no `who`, so members only.
- **What the walker is given for it**: the application's own published two-service compose example, word for word, as a person would start from. The walker is not given a declaration.

Not known, and W0's first step finds out before any walker starts: the user the image runs as (*inference*: 1000); that it listens on `::` (*inference*: Go's default for a port with no host); that it starts with a writable root and its files volume and writes nowhere else that matters; that readiness by an open port (`ready_within`, default 10 s, `internal/kinds/seed.go:135`) is long enough for its first migration. If it does not start with a change a declaration can make, the builder says so and the supervisor falls back to a server from the sweep with the same Postgres (needs-owner 4 names the fallback).

## Another device

**What it is.** A second test machine, `D`, of 2 GiB, on the same network as the node `N`, with Chromium driven headless. It holds nothing of the cluster: no program of this project, no token, no checkout. Nothing is installed or trusted on the owner's laptop, which only reaches the two machines over ssh.

**What a person does on a laptop today**, from `docs/getting-started.md:276-283` and the plan of a route (`internal/derive/routes.go:168, 179-180`):

1. Add one line to the hosts file: the node's address, the page's name and the sign-in host's name.
2. Copy `root.pem` from the node (`sudo nextgen authority root > root.pem`) to the device and trust it. No document says how on any system (`docs/getting-started.md:281` says "trust it").
3. Open the page. The browser is sent to the sign-in host and shown a code.
4. Someone with a shell on the node types `sudo nextgen sign-in admit CODE`. The browser goes on by itself: the code page reloads every five seconds with no script (`internal/agent/gateway/builtin.go:54, 268`).

No browser has ever done this. Every script uses curl with a cookie file (`scripts/first-gateway.sh:7`, `scripts/first-admit.sh:13`), and the plans list as not tried: the reload, the `__Host-` cookies across the two hosts, and whether a browser enforces the root's name constraint (`plans/first-fifteen-minutes.md:112, 524, 743`).

**What a person does on a phone today.** Nothing written covers it. From the same sources, and from general knowledge of the two systems, which was not checked for this plan (*inference*):

1. The name: a phone has no hosts file to edit. The home's own resolver, usually the router, must hold a record for both names. That is a step on a device this project does not control, and some routers cannot do it.
2. The root: the file has to reach the phone, and nothing says how. On iOS it is installed as a profile and then switched on under the certificate trust settings, two separate steps. On Android it is installed as a certificate authority under the security settings, and the browser then trusts it.
3. The page, the code and the admit, as on a laptop. The person who admits needs a shell on the node, so in a household the owner admits every phone.

**How the walk stands in for it.** The walker does steps 1 and 2 on `D` with the commands the page gives for "Linux with Chromium": a line appended to `/etc/hosts`, and the root added to the browser's trust store with `certutil` from the distribution's `libnss3-tools`. The walker then drives the browser through one harness command, `./b`, which stands for the person's eyes and fingers and is not counted as a step of the path:

```text
./b open URL        load a page; print its title, its address after redirects, and its visible text
./b text            print the visible text again (after a reload)
./b fill LABEL TEXT type into the field with that label or name
./b click TEXT      click the button or link with that text
./b shot            save a picture of the page in the work folder
```

The harness installs the browser and `./b` on `D` before the walk. That install is the harness's and is not on the path: a person already has a browser.

**What this does not show**, and the page will say:

- **A phone.** It has no hosts file. The name resolves there only if the home's own resolver holds a record for it, which is a step on another device this project does not control. Nothing in the build answers DNS or mDNS for a route's name: the only resolver in the code answers an instance's own declared names (`internal/agent/agent/outside.go:22-27`).
- **Trust on iOS, Android, macOS and Windows.** The page gives the steps for each in words, from each system's own documentation, and says they were not run.
- **A person.** The walker is an agent. It reads the code from the page's text and types it into another shell, as a person reads it from one screen and types it on another.

**One check that is not the walker's.** The root is constrained to the cluster's own domain (`internal/authority/route.go:112-117`), and whether a browser enforces that on a root a person added is listed as not verified. Slice D's independent check serves a certificate for a name outside the domain, signed by the same root, from a listener on `N`, and sees whether Chromium on `D` refuses it. This is the one security claim of the device path.

## The walk

**Who.** A fresh agent with no knowledge of the code. It is given the public documents (`docs/getting-started.md` and, once slice P has written it, the application page), the bundle, the task card, the application's compose example, and three commands: `./m` (the node), `./m --device` (the device) and `./b` (the browser). It may also read what the shipped tool prints: its usage and its output are shipped tools. It may not read the source, the plans, the scripts or the web.

**Where.** Two clean machines made for the run, `N` and `D`, each 2 CPUs, 2 GiB and 20 GiB, and on `N` a second empty disk of 8 GiB for volumes. The harness prepares only what a household already has: the browser on `D`, and a backup target on `D` standing for a disk elsewhere in the house (restic's REST server over HTTPS, append-only, with a generated credential). The walker is handed the target's address, its certificate authority and the credential file, as a person holds the address and password of their own storage.

**The task card.** It says what to reach and never how. Tasks are done in order.

| # | Task, as the card gives it | Done when (checked by the harness with its own commands) |
|---|---|---|
| 1 | Make a cluster on `N` | The four units are active, the node is enrolled, `nextgen status` answers |
| 2 | Host the application at `tasks.home.internal`: private, over HTTPS, members only, its data kept on volumes, its passwords generated and never typed, its volumes backed up to the storage you were handed | Every outcome converged; a page load with no sign-in is sent to the sign-in host and a request that is not a page load gets 401; the target lists one backup of each volume written by this cluster; no secret's value is in a file the walker wrote, in a command it typed, or in an output it was shown |
| 3 | Open it from `D` in the browser, sign in, and make the first account | The harness's own load of the page in the same browser profile shows the application, signed in |
| 4 | Use it | The harness fills it through the application's API from `D`: 20 projects, 1,000 tasks and 40 attachments of 0.5 MiB, all generated. The walker opens one named task in the browser and reads its text back |
| 5 | Change its configuration: nobody new may register | The application's register call is refused; the task from 4 is still there; the walker's note says what the tool printed would change before it changed |
| 6 | Upgrade it to the newer release, by digest | The application reports the newer version; the task from 4 is still there; the walker's note gives the digest that runs, read from the tool |
| 7 | Rotate the database password | The application reads and writes; Postgres refuses the old password (the harness tries it from a job in the same tenant); the walker's note says which version of the secret each workload runs, read from the tool |
| 8 | It has stopped working. Find why and repair it | The application answers with its data; the walker's note names the cause. The harness made two breaks before this task, one after the other: an image digest that does not exist, then the server's call to the database removed |
| 9 | A project was deleted by mistake this morning. Bring back yesterday's data | Before this task the harness waited for a backup of both volumes, marked the time ("yesterday"), deleted one project, made one new task, and waited for a later backup. The project and one of its attachments are back; the task made after the mark is gone, and the walker's note says so; nothing else in the tenant changed |

"Yesterday" is the newest backup before the mark, with a newer one after it, so "the newest backup" is the wrong answer. The schedule's shortest period is a minute (`internal/kinds/seed.go:154`), which is what makes this fit a walk. The mark is set after task 7 in W0 on purpose: a database's passwords are inside its volume, so a restore from before a rotation brings the old password back ("What could go wrong", 2). Slice C's own step tries the other order.

**Hints.** `scripts/oneapp/hints/N.md` holds, for each task, the least a person would need that the documents do not give, in order, each hint one command or one fact. `./m --hint N` prints the next one and records it. The walker is told to ask only when it would otherwise stop. A hint is counted as one time the documents were not enough, and its text is counted in the minutes like any reading.

**What is counted**, for each task and in total:

| Count | How |
|---|---|
| Commands | Lines of `steps.tsv`, as `scripts/first/m` records them, with where each ran (node, device, laptop) |
| Files | Steps that write a file, by `scripts/first/score.py`'s rule |
| Copied | Values carried by hand from one output into a later command, by the same script's rule; the sign-in code is counted apart, since it is copied by design |
| Retries, guesses | By the same script's rules, against the commands of every page the walker was given. A command that only reads (`get`, `list`, `view`, `explain`, `logs`, `status`, usage text) and is not on a page is counted apart as a look, not a guess |
| Hints | Calls of `./m --hint` |
| Concepts | The glossary's terms, the kinds and the command words that appear in what the walker typed or wrote, counted once each, from a list in `scripts/oneapp/concepts.txt` made from `CONTEXT.md` and the usage text. Beside it, the walker's own list of words it had to learn |
| Implementation details | Steps that name what a person should not need: a path under `/etc/nextgen` or `/var/lib/nextgen`, `systemctl` or `journalctl`, an LVM command, `restic` itself, a `debug` command, an `agent` command, a logical volume's or a repository's name. By pattern, listed in the scorer's header |
| Manual steps | Steps that are not a command on the node: the hosts line, trusting the root, typing the code, anything in the browser the task did not ask for |
| Minutes | The commands' own time, and the time between them beside it, as today's row has them |

**The output.** `scripts/oneapp/score.py` reads the work folder alone and prints one row a task and a total, and writes `walk.md`:

```text
| Task | Done | Commands | Files | Copied | Retries | Guesses | Looks | Hints | Concepts | Details | Manual | Minutes | Thinking |
```

and under it, three lists: each hint taken with the task it was taken in; each concept, with the task that first needed it; each implementation detail, with its command. A row is never edited after its run. The rows go into the application page's "Measured walks" and into this plan's build log.

## Decisions

Each is new: for the owner to overturn. **Design** means it would change `docs/`; **Code** means it is a choice of this build.

### 1. The application is Vikunja with Postgres, and the walker starts from its published compose example. **New: for the owner to overturn. Code.**

As "The application" says. Starting from the compose example is what a person does, and it makes the translation countable: every word of the compose file that has no plain counterpart in a declaration is a concept or a guess in the row.

- **Cost.** An application the sweep did not run. W0.0 is its first start and may find a change it needs.

### 2. The first walk gives counted hints. **New: for the owner to overturn. Code.**

Without hints the first walk ends at task 2 and the plan learns one thing. With them it learns something about every task, and the count of hints is the measure of how far the documents fall short. The hints are written from scripts that pass, so each is a thing the build can already do.

- **Where it departs.** [first-fifteen-minutes.md](first-fifteen-minutes.md), decision 15, gave the agent the page and nothing else, and a stop ended the walk. That rule comes back for the repeat walk as its target: no hint taken.
- **Cost.** A hint teaches the walker more than one task's worth. The row of W0 flatters the later tasks a little, and says so.

### 3. Another device is a machine with a headless Chromium, and a phone is not walked. **New: for the owner to overturn. Code.**

As "Another device" says. It is the first time a real browser meets the gateway's sign-in, the cluster's certificate and the application's own pages, which is where the unknowns are.

- **Cost.** The two steps a phone cannot do are described and not shown. The row keeps the words "not run on a phone" until one is.

### 4. A node holds data when install is told where: `sudo ./nextgen/install --data DISK`, or `--data file:SIZE`. **New: for the owner to overturn. Design.**

The first page stays as it is: one command, no data, nothing to choose. The application page begins with one more run of install that names an empty disk, or asks for a file of a given size on the system disk when the machine has one disk. Install then adds LVM and restic from the distribution, makes the volume group, starts the agent with it, and records all of it for `remove`.

- **Safe side.** Install writes to a disk only when it holds nothing: no partition table, no filesystem signature, not mounted, not part of another group. Otherwise it stops and names what it found. It never removes a logical volume, as today (`scripts/first/install`, header).
- **Where it departs.** Principle 6, "it works with nothing set": a first volume now needs one flag. The other way, a file made by default at the first install, takes disk a person did not offer.
- **Cost.** A file on the system disk shares its fate and its space, and the page says so. A volume group on a file needs a unit that attaches it before the agent starts after a reboot.

### 5. Backups are pointed at storage the person already has, with one shipped command. **New: for the owner to overturn. Design.**

`sudo nextgen backup target set --address URL --credential FILE [--ca FILE]` makes the credential's secret and the `backup_target` in the root tenant, sets the store's own backup to the same place, prints the plan first (every volume starts backing up at once), and ends with the three things to keep off the machine: the root key, the declarations, and the target's address with its credential. `sudo nextgen backup list [--volume NAME]` lists a volume's backups with their times, reading the target and the keys the install already holds.

- **What it does not do.** It does not set up the storage. The walk's target is made by the harness, as `scripts/home-trial/backup-target.sh target up` makes one today. A page section says how to run restic's REST server on another machine, from that script.
- **Cost.** Both commands run as root on the node, since the root key is there. A person's laptop cannot list backups.

### 6. A database takes its password from the secret at every start, so a rotation is the one command that exists. **New: for the owner to overturn. Design.**

The command stays `nextgen secret generate NAME FIELD`. What changes is the declaration the page teaches: the database's command sets its own password from the secret's file each time it starts, over its local socket, before it serves. A new version then restarts the database and the application together, the database takes the new password, and the application signs in with it. No job, no second version in one workload, and nothing run inside an instance from outside.

- **What it also mends.** A database's passwords are inside its volume, so a restore from before a rotation brings the old one back. With this pattern the database sets the present password again when it starts on the restored data.
- **The old version is kept**, as today: `secret generate` destroys nothing, and the page gives the line that does.
- **Where it departs.** Nowhere in the design. It is a way to write a declaration, shown in `examples/tasks/` and on the page, and the platform does not know it is there.
- **Cost.** It is written once for each kind of database, and a person who starts from an application's compose example will not write it unprompted: the page must say it where the database is first declared. Between the database's restart and the application's, the application may be refused once and start again. The password passes through the database's own start command: it must reach neither the instance's output, which the API serves, nor a statement log.

### 7. Yesterday's data comes back by one command, by time, with the old copy set aside. **New: for the owner to overturn. Design.**

`nextgen volume restore NAME... --from TIME|ID [--plan]`. For each named volume it takes the newest backup at or before the time. Its plan says which backup of each, when each was taken, which workloads stop, what is lost (every write after), and that the node sets the present copy aside and where. Then it holds the workloads that mount them, has each volume made again from its backup, and lifts the hold when every one is made. Several volumes of one application are named in one command, so that the database and its files come from one moment as nearly as their backups allow, and the plan prints the gap between them.

- **Safe side.** Nothing is deleted: the present copy is set aside on the node, as a deleted volume's is today (`scripts/backup-node.sh:664-720`). The restore is refused when a named volume has no backup at or before the time. No backup is ordered while the workloads are held (release 11, `plans/release-11.md`).
- **How.** Either the path the script shows (the volume declared again with `from_backup`) or `from_backup` with `replacements` raised in one changeset, which plan already accepts for a volume fixed on a node (`internal/admission/frombackup.go:25, 97`; `internal/admission/volreplace.go:13-40`) and no script runs. The command `volume replace` refuses while the node holds the volume (P0511); admission, which sees only the store, does not. The builder takes the one that keeps the volume's backups in one repository, and says which.
- **Cost.** The application is down for the restore. A backup is crash-consistent, not a dump: Postgres replays its log, and a restore reaches only the same major version (`plans/lose-the-machine.md:276`).

### 8. One command says what is wrong now. **New: for the owner to overturn. Design.**

`nextgen problems [--tenant T]` lists each open diagnosis in the tenant: its code, the object, since when, its first line and its help. It exits 5 when any is open and 0 when none is. It is made of reads the caller may already make, one tenant at a time, so it adds no new way to read across tenants.

- **Cost.** One request for each diagnosis, as the scripts do today (`scripts/backup-restore.sh:169-179`). The wording of each diagnosis is the seed's and is not changed by this command (decision 11).

### 9. An image is pulled before the instance it replaces is stopped, and the plan of an image change says what it is. **New: for the owner to overturn. Code.**

On a change of image the node pulls and unpacks the new image first, and stops the old instance only when the new one can start. A pull that fails leaves the old instance running, with R0101 open. The plan of an image change prints the old and new digests on their own lines, says "by tag" for a reference with no digest and what that costs (nothing records which image ran), and `view workload` prints the digest that runs without being asked.

- **Cost.** Disk for two unpacked images during the change. The order of stop and start is otherwise as today: one instance at a time, the old one stopped cleanly first, because a Pinned volume has one writer.

### 10. A device fetches the root from the gateway, and compares its fingerprint. **New: for the owner to overturn. Design.**

The gateway answers `http://ADDRESS/.nextgen/root.pem` on port 80 with the route authority's root and nothing else, in the form a phone or a laptop offers to install. The plan of a route and `nextgen authority root` print the fingerprint to compare. The page gives the trust steps for each system.

- **Where it departs.** [first-fifteen-minutes.md](first-fifteen-minutes.md), decisions 2 and 3: the root came only from the command line on the node. A root fetched over plain HTTP is as good as the comparison a person makes, and many will not make it. What limits the harm is the root's name constraint, which is why slice D's check tries it in a real browser first. If a browser does not enforce the constraint, this decision is withdrawn and the root stays a file a person copies.
- **Cost.** One more thing on port 80. One manual step, the comparison, counted.

### 11. No seed or protocol change unless the first walk asks for one, and then all in one slice. **New: for the owner to overturn. Code.**

Every fix above is planned in the command-line tool, the install scripts, the gateway or the node's agent, with the shapes release 12 has. What reading shows would need the seed, none of it planned: a clearer help for R0104, R0105 and R0112 (a help is part of the seed: release 12's own correction to R0118's help moved its pin); a diagnosis for a volume that is nearly full; a diagnosis for a connection dropped because no call declares it; the list of a volume's backups kept in the store. If W0's row puts any of these among its three worst, they go together into slice S, first and alone, in release 12, which is open.

### 12. The application page is a second page, and the first page keeps its twelve steps. **New: for the owner to overturn. Design.**

`docs/getting-started.md` is brought to release 12 and stays one path of twelve steps with no data. `docs/an-application.md` follows it. Each of its sections needs only the ones before it and can be the last one a person reads: data on a volume; a database beside it; secrets; backups; from another device; change a setting; upgrade; rotate a password; when it is broken; bring back yesterday. Every command on it was run as written.

### 13. The cost is measured in short runs on the documented machine, and the figures go on the application page. **New: for the owner to overturn. Code.**

As slice M says. Half an hour for each state, not days. Disk growth by the day is then a guess from half an hour, and is marked so.

## Slices

One script for the piece, `scripts/one-application.sh`, has a step for each slice; its PASS lines carry the slice's letter. Steps run with fake nodes on the laptop where they can. A step that needs a machine says so and is skipped, by name, when its variable is not set. Machines are test machines of 2 CPUs and 2 GiB. The walk has two of its own, `N` and `D`; besides them at most two are in use at a time, `a` and `b`.

| | Slice | Size | Seed, protocol | Holds | Builder | Machines | Separate check | Needs |
|---|---|---|---|---|---|---|---|---|
| W0 | The walk as it stands today | M | no | `scripts/oneapp/` (new), `examples/tasks/` (new) | lighter; the walker is a fresh agent | `N`, `D` | no | nothing |
| P1 | The first page at release 12, and the application page as today allows | S | no | `docs/getting-started.md`, `docs/an-application.md` (new) | lighter | none | no | W0.0 |
| I | A node that holds data | M | no | `scripts/first/install`, `scripts/first/bundle.sh`, `scripts/home-trial/install.sh`, one error string in `internal/agent/volume` | lighter | `a` | **yes**: install never writes to a disk that holds anything | W0 |
| B | Backups pointed with one command | S | no | `internal/cli/backuptarget.go` (new), `cmd/nextgen/backuptarget.go` (new) | lighter | `a`, `b` | with R | I |
| R | Yesterday's data, by one command | M | no | `internal/cli/volumerestore.go` (new), `cmd/nextgen/volumerestore.go` (new); `internal/api/volumes.go` and `internal/admission/frombackup.go` only if the second way is taken | **strongest** | `a`, `b` | **yes**: nothing is lost by a restore, and nothing of another tenant is touched | B |
| C | A credential rotated by one command | S | no | `examples/tasks/` (after W0), `scripts/rotate.sh` (new), `internal/cli/secret.go` (its last lines only) | lighter | `b` | **yes**: the password reaches no output and no log | W0 |
| X | One command says what is wrong | S | no | `internal/cli/problems.go` (new), `cmd/nextgen/problems.go` (new) | lighter | none (fake nodes) | no | W0 |
| U | An upgrade that says what it is, and pulls first | M | no | `internal/cli/write.go`, `internal/cli/applywait.go`, `internal/cli/nodes.go`; `internal/agent/agent/exe.go`, `internal/agent/image` | lighter for the printing; **strongest** for the node's order | `b` | no | W0 |
| D | Another device | M | no | `internal/agent/gateway`, `internal/derive/routes.go`, `internal/cli/authority.go`, `scripts/device.sh` (new) | **strongest** | `N`, `D` (free between the walks) | **yes**: the root's constraint in a real browser; a code opens only the browser it was shown in; port 80 serves the root and nothing more | W0 |
| M | The cost, measured | M | no | `scripts/measure.sh`, `scripts/measure_report.py`, `scripts/measure-app.sh` (new) | lighter | `a`, `b` | no | W0.0; again after U and R |
| S | Seed changes, gathered | S | **yes, if any** | `internal/kinds`, `internal/release`, `internal/controllers/diagnoses.go` | **strongest** | none (fake nodes) | only if a new diagnosis makes a safety claim | W0's row |
| P2 | The pages, with every fix | S | no | `docs/getting-started.md`, `docs/an-application.md` | lighter | `N`, `D` | no | every fix |
| W1 | The walk repeated | S | no | `scripts/oneapp/` (the row only) | the walker is a fresh agent | `N`, `D` | no | P2 |
| F | The largest avoidable cost, fixed | S or M | not known | named by M | named by M | `a` | no | M |

**Side by side.** W0 runs first and alone, with P1's draft of the first page beside it, which needs no machine. After W0, six builders at once: I, C, X, U, D and M's tooling. None shares a package with another: I holds the install scripts; X, B and R each add their own two files to `internal/cli` and `cmd/nextgen`, where each mode registers itself from its own file (as `cmd/nextgen/controllers.go:8` does); U holds three existing files of `internal/cli` and the node's instance code; C holds the example and one existing file of `internal/cli` that no other slice holds; D holds the gateway and the route's plan lines. B waits for I, and R for B. S, if it exists, goes before all of them. **W0's row may reorder this**: the supervisor ranks the fix slices by the hints, the implementation details and the minutes each would remove, and says in the plan's build log what moved and why.

**Machines.** W0 uses `N` and `D`. Then I on `a`; C and U share `b`, one after the other; D on `N` and `D`; M on `a` and `b` once I and C are off them. Then B and R on `a` and `b`. Then P2 and W1 on `N` and `D`, made clean again. Never more than `a` and `b` besides the walk's two.

### W0. The walk as it stands today

It changes nothing in the product. It exists so that every later slice is judged by the row it changes.

- **Built.**
  - `examples/tasks/`: the harness's own declaration of the application, in TypeScript, the first of an application with data in this tree. The walker never sees it. The hints, the checks and slice M use it.
  - `scripts/oneapp/walk.sh`: prepare, as `scripts/first/measure.sh` does (refuse a machine that is not clean, build the bundle, copy it, write the brief), for two machines; `--check`, the harness's own check of each task; `--break N` and `--mark`, the changes the harness makes before tasks 8 and 9.
  - `scripts/oneapp/m` (the node, `--device`, `--local`, `--hint N`, `--task N` to mark where a task begins), modelled on `scripts/first/m` and writing the same `steps.tsv` with one more column, the task.
  - `scripts/oneapp/b`, the browser's five verbs, and its install on `D`.
  - `scripts/oneapp/fill.py`, the generated data through the application's API, with a fixed seed so that two walks hold the same data.
  - `scripts/oneapp/hints/1.md` to `9.md`, each written from a script that passes and naming it.
  - `scripts/oneapp/score.py`, the row and the three lists, using `scripts/first/score.py`'s rules for commands, files, copied values, retries and guesses unchanged.
  - `scripts/oneapp/target.sh`, the backup target on `D`, from `scripts/home-trial/backup-target.sh target up`.
- **Done when:**
  - `PASS W0.0 the application starts in the Sandbox class from the harness's own declaration: both workloads ready, a task written through its API from the node is read back after both workloads were restarted, and what the declaration had to say that the compose example does not is listed`
  - `PASS W0.1 a headless browser on the device loads the private page by its name over HTTPS with no certificate warning, is shown a code, and reaches the application once the code is admitted; each thing a browser did that curl did not is listed`
  - `PASS W0.2 a fresh agent given the public documents, the task card and the hint sheet attempts every task; steps.tsv has a line for each command and each hint`
  - `PASS W0.3 the harness's own check says done or not done for each task, with none of the walker's commands`
  - `PASS W0.4 the row is printed for each task and in total: commands, files, copied, retries, guesses, looks, hints, concepts, details, manual, minutes`
  - `PASS W0.5 the three lists are printed: each hint with its task, each concept with the task that first needed it, each implementation detail with its command`
  - `PASS W0.6 every place a secret's value appeared in a command, a written file or an output is listed, or none did`
- **The break.** After the walk, the harness applies a digest that does not exist to the server. W0.3 then says tasks 3 to 9 are not done, and names the workload. Put back, it passes.
- **Invariants.** The walker is given nothing but the public documents, the bundle, the task card, the compose example, the storage's address and credential, and its three commands. The check uses none of the walker's commands. A row is never edited after its run.
- **Could go wrong.** The application needs something no declaration can give today. **Fallback:** the builder says what, the supervisor takes the fallback application (needs-owner 4), and W0.0 runs again. The agent cannot be started from a script: the script prints the brief and the folder, as `scripts/first/measure.sh` does.
- **Not in this slice.** Any change to the product. W0.0 and W0.1 are the builder's, with the source in hand, and are not a walk.

### P1 and P2. The pages

- **P1, built.** `docs/getting-started.md` at release 12: the bundle's name, the banner (what is still not there: a name in DNS, passkeys), and "In a browser" rewritten from W0.1, with what a browser did. `docs/an-application.md`, first draft, telling the truth about today: each section gives the commands that work now, from W0's hints, and a box at its top says what is not yet one command.
- **P2, built.** Both pages with every fix that merged, each command copied from a run on `N` and `D`, and the two tables: "Measured walks" and "What it costs".
- **Done when:**
  - `PASS P.1 every command in a command block of both pages was run as written on clean machines, and the page holds none that was not`
  - `PASS P.2 the first page's path is still twelve steps with no data, and its measurement's selftest passes`
  - `PASS P.3 each section of the application page was reached with only the sections above it`
- **The break.** One command on the application page is changed by a word; P.1 fails and names the block.
- **Not in these slices.** A design decision. A change the pages need in `docs/design.md`, `CONTEXT.md` or an ADR is listed under "For the documents" and made in the documents pass.

### I. A node that holds data

- **Built.** Decision 4. `install --data DISK` and `--data file:SIZE`; LVM and restic added and recorded; the group made, named and recorded; the agent started with it; a second run of install with `--data` on a cluster that runs adds data and restarts only the agent, whose instances come back. `remove` and `remove --purge` say what they leave: the group and every logical volume. The node's words for a volume it cannot make name the install command, not the agent's flag.
- **Done when:**
  - `PASS I.1 on a machine installed with no --data, a declared volume leaves its workload not started with one line that names the install command which adds data`
  - `PASS I.2 install --data DISK on that running cluster: the page is still served, the volume is made, and Postgres starts on it`
  - `PASS I.3 a disk with a partition table, a filesystem, a mount or a volume group of another name is refused, named, and not written to: its first and last mebibyte are unchanged`
  - `PASS I.4 --data file:SIZE: the same as I.2 on a machine with one disk, and after a reboot Postgres is back on its data with no command`
  - `PASS I.5 remove --purge leaves the volume group and its volumes, and says so; a second install with the same --data serves the same data`
- **The break.** The check for a filesystem signature is removed; I.3 fails on the disk with a filesystem, before anything is written, because the step compares the disk's bytes itself.
- **Separate check.** One short pass at I.3's claim: a disk that holds anything is never written, by any order of flags, a second run, or a device named by a link.
- **Not in this slice.** A choice of group name, a second group, growing a group, thin volumes.

### B. Backups pointed with one command

- **Built.** Decision 5.
- **Done when:**
  - `PASS B.1 backup target set, given an address, a credential file and an authority file, prints its plan and then every volume has a backup at the target; no value of the credential is in the command, its output or the store's log`
  - `PASS B.2 the store's own backup goes to the same target at its next run, with no file edited by hand`
  - `PASS B.3 backup list --volume NAME prints each backup's identifier and time, newest first, with no address, repository name or key file given`
  - `PASS B.4 a target on the cluster's own machine is refused in words that say why`
- **The break.** The command skips the store's own settings; B.2 fails with the journal's line that the store's backup was skipped.
- **Not in this slice.** Setting up the storage. A second target. A target that is not restic's REST server.

### R. Yesterday's data, by one command

- **Built.** Decision 7.
- **Done when:**
  - `PASS R.1 volume restore --plan, for two volumes and a time, names the backup of each with its time and the gap between them, the workloads that stop, and what is lost; it changes nothing`
  - `PASS R.2 the restore: a row deleted after the time is back, a row written after the time is gone, a file in the second volume has the bytes it had then, and Postgres starts with no command`
  - `PASS R.3 the copy that was there is set aside on the node, and the command's last lines say where and how long it is kept`
  - `PASS R.4 no backup is ordered between the hold and the lift, and the first backup after the lift is of the restored data`
  - `PASS R.5 a time before the oldest backup is refused, and nothing stops`
  - `PASS R.6 killed between the hold and the lift, the command run again finishes the same restore and does not start a second`
- **The break.** The hold is left out; R.4 fails, with a backup ordered while a volume was being made.
- **Separate check.** One short pass with B: a restore loses nothing but the writes after the time; it touches no volume it was not given and none of another tenant; a credential or key appears in no output.
- **Not in this slice.** A restore to a point between two backups. A dump. A restore onto another machine, which `scripts/lose-the-machine.sh` shows.

### C. A credential rotated by one command

- **Built.** Decision 6: the database's start command in `examples/tasks/`, and `scripts/rotate.sh`, which shows it on a real Postgres. No new command. `secret generate` and `secret set` end by naming the workloads that restarted and the version each now runs, if they do not already.
- **Done when:**
  - `PASS C.1 one command, secret generate, on a running application with real Postgres: both workloads restart, the application reads and writes after it, and Postgres refuses the old password`
  - `PASS C.2 the plan of that command, shown first with --plan, names the workloads that restart and writes nothing`
  - `PASS C.3 no value of either version is in the command, its output, either instance's output as the API serves it, or a file outside an instance`
  - `PASS C.4 the old version is kept, and the output gives the command that destroys it`
  - `PASS C.5 the database's volume put back as it was before the rotation, the database starts, takes the present password, and the application reads and writes`
- **The break.** The password step is taken out of the database's start command; C.1 fails, the application refused by its database.
- **Separate check.** One short pass at C.3: the value in the instance's output, in Postgres's own log, in the process list as another workload of the tenant could see it.
- **Not in this slice.** A rotation on a timer. A person's or the owner's token: `token add` and `token remove` do that today, and the page says how. A database that is not Postgres.

### X. One command says what is wrong

- **Built.** Decision 8.
- **Done when:**
  - `PASS X.1 with three workloads broken three ways, problems lists three lines, each with its code, its object, since when and its help, and exits 5`
  - `PASS X.2 with nothing broken it prints one line and exits 0`
  - `PASS X.3 a credential scoped to one tenant lists that tenant's and is refused another's, as every read is`
- **The break.** The command lists stored diagnoses without asking whether each is open; X.2 fails, listing one that ended.
- **Not in this slice.** New wording for any diagnosis (decision 11).

### U. An upgrade that says what it is, and pulls first

- **Built.** Decision 9. Also the plan of a change to one environment value prints that value's line and not the whole map twice.
- **Done when:**
  - `PASS U.1 the plan of an image change prints the old and the new digest, and for a tag says nothing records which image ran`
  - `PASS U.2 view workload prints the digest that runs`
  - `PASS U.3 on a real node, during an image change of a workload with a volume, the old instance answers until the new image is unpacked; the seconds it did not answer are printed, beside the same change before this slice`
  - `PASS U.4 an image that cannot be pulled leaves the old instance answering, with R0101 open and apply --wait ending 5`
  - `PASS U.5 apply --wait on a change waits for the new revision and ends converged`
- **The break.** The node stops the old instance first, as today; U.4 fails, the application not answering.
- **Not in this slice.** Two instances at once. Rollback. Resolving a tag to a digest in the store, which would need the seed.

### D. Another device

- **Built.** Decision 10. The plan of a route names the address of the root and its fingerprint, and gives the hosts line as today. `scripts/device.sh` drives the browser on `D` through the whole of the device path, with its own commands.
- **Done when:**
  - `PASS D.1 the device fetches the root from the gateway on port 80, and its fingerprint is the one authority root prints; any other path on port 80 with no route gets 404`
  - `PASS D.2 with the root trusted and the hosts line added, the browser loads the application with no warning, is shown a code, and after admit reaches the application with no further command`
  - `PASS D.3 a second browser profile that types the first one's code is not signed in`
  - `PASS D.4 the application works through the gateway in the browser: its own sign-in, a page that updates, an upload of 5 MiB and its download`
  - `PASS D.5 after a reboot of the node the same profile opens the application with no command`
- **The break.** The root the gateway serves is another cluster's; D.1 fails on the fingerprint.
- **Separate check.** One short pass: a certificate for a name outside the cluster's domain, signed by the same root and served from the node, is refused by the browser that trusts the root; the code page gives nothing to a browser that was not shown the code; port 80 serves nothing but the root and the redirect.
- **Could go wrong.** The browser does not enforce the constraint. Then decision 10 is withdrawn, the root stays a copied file, and the page says what trusting it means.
- **Not in this slice.** A name a phone can resolve (needs-owner 1). Passkeys. A phone.

### M. The cost, measured

- **What is measured.** With `scripts/measure.sh`, from outside, changing nothing:
  - **Memory**, for each of: the server, the agent, the gateway, the supervisors (one for each instance), each sandbox by its cgroup (which holds gVisor's own share and the application's), and so the database, the cache and the application apart; and what the machine has left. Added: PSS beside RSS, so that pages shared between processes are counted once.
  - **CPU**, as a share of one core, for the same.
  - **Disk**: the store and its log, the image cache (the blobs and the unpacked roots), each volume's size and what is used of it, the room a snapshot takes during a backup, restic's own cache, the journal. And its growth.
  - **Seconds not answered**, from the prober on `D`, for each of: a restart of the server, of the agent and of the gateway; a reboot; a change of one setting; an image upgrade.
- **The states**, half an hour each, on the documented machine (2 CPUs, 2 GiB, 20 GiB and a data disk): the install at rest with nothing declared; with the application at rest; with the application under use (from `D`: one browser session that loads and edits, and the API at one request a second); with the application and five more from the sweep's "as they are" and "named change" tables (Valkey as the application's cache, ntfy, copyparty, mosquitto, a static page); during a backup of both volumes after the fill; during each restart above. Added to the tool: a sample every ten seconds from a note until ten minutes after it, where today it samples every five minutes.
- **Where the figures go.** `scripts/measure-app.sh` runs the states in order and prints one table; it goes into the application page as "What it costs" and into this plan's build log. The samples stay outside the repository, as the tool already insists.
- **Done when:**
  - `PASS M.1 the sampler's first sample on a real install has a figure for every component, with no empty field`
  - `PASS M.2 the table: memory, CPU and disk for each component in each state, and what the machine has left`
  - `PASS M.3 the backup: its seconds, its bytes sent, the largest memory of the agent and of restic during it, and the room its snapshot took`
  - `PASS M.4 the seconds not answered, for each restart, the reboot, the setting and the upgrade`
  - `PASS M.5 the three largest costs that could be avoided are named, each with its figure and what would remove it`
- **The break.** The sampler is pointed at a cgroup path that does not exist; M.1 fails naming the empty field.
- **Limits, known now.** One run of each state. Half an hour is not a day: growth by the day is a guess from it. One machine size. The load is made up.
- **Not in this slice.** Any fix. The store's commit rate. A second node.

### S. Seed changes, gathered

Only if W0's row asks (decision 11). Then: every change to the seed that the fix slices need, in one slice, first and alone, on release 12, with its pin moved once and `scripts/release-12-shapes.sh` and `scripts/carry-forward.sh` run. The supervisor allots each code. What it would hold is not known until W0; the candidates are in decision 11.

- **Done when:** `PASS S.1 release 12's seed pin is the new one, a release 11 store is carried forward in one finalize entry, and each new or reworded diagnosis is raised by a fake node in the words the plan gives`
- **The break.** One reworded help put back; S.1 fails on the words.

### W1. The walk repeated

A fresh agent, clean machines, the pages of P2, the same task card, the same data, the same hint sheet.

- **Done when:**
  - `PASS W1.1 a fresh agent given the two pages and the task card reaches the end of every task, each checked by the harness`
  - `PASS W1.2 the row, beside W0's: hints none, implementation details none, guesses none, or the row and what would bring each to none`
  - `PASS W1.3 no secret's value appeared in a command, a written file or an output`
  - `PASS W1.4 what is still not shown is printed by name: a phone, a person, a restore on another machine`
- **The break.** The application page's section on backups is removed from the walker's copy; W1.2 fails with a hint taken in task 2.
- **Invariants.** A row is never edited after its run. The walker is not the agent of W0.

### F. The largest avoidable cost, fixed

- **Done when:** `PASS F.1 the cost M.5 named first is measured again by M's own table after the fix, and the table prints its figure before and after`
- **The break.** The fix is taken out; F.1 prints the figure it had before.

Named by M.5, so its size and its files are not known. Candidates from reading, none measured: the seconds an upgrade is down for its pull (slice U removes it); the server's memory, which grew from 35 to 61 MiB over 1,000 applies in one earlier reading (`plans/home-trial.md:3062-3066`); one supervisor process for each instance; two copies of an image on disk, the blobs and the unpacked root. One slice, with the figure before and after from M's own table. If it would touch a deferred subsystem, it is written down for the rewrite and not built.

## What could go wrong

1. **The walk flatters the path.** An agent reads usage text faster and more exactly than a person, and never mistypes a code. **Guard:** the counts are of what was typed and learned, not of how hard it felt; the row keeps "not walked by a person" until one walks it (needs-owner 6).
2. **A restore undoes a rotation.** A database's passwords are in its volume. Restoring yesterday's volume after today's rotation brings back yesterday's password, and the application, on the new version, is refused. **Guard:** the database sets the present password at every start (decision 6), and C.5 shows it; the plan of a restore says when a secret that the volume's workloads run has changed since the backup; the old version is kept. A database declared without the pattern is not guarded, and the page says so.
3. **The application is the problem, not the platform.** An application that will not start as its own user, or binds IPv4 only, costs the walk its first day. **Guard:** W0.0 runs before any walker, and a fallback is named.
4. **Hints leak the answer to later tasks.** **Guard:** each hint is one command or one fact for its own task; the scorer prints which hint preceded which command.
5. **Install writes to the wrong disk.** It is the one step in this plan that can destroy data on a real machine. **Guard:** decision 4's checks, I.3, its separate check, and the walk's machines hold nothing.
6. **The root served on port 80 is trusted without the comparison.** **Guard:** the name constraint, tried in a real browser before decision 10 stands; the comparison is a counted manual step on the page.
7. **A registry refuses an anonymous pull** on the day of a walk, as it did late in the image sweep. **Guard:** the walk's images are pulled once by W0.0 and their digests are fixed; a refused pull is reported as the registry's, with R0101's own words.
8. **The measurement measures the test machine.** A nested machine's disk and CPU are not a household's. **Guard:** the table says what it ran on; memory and disk sizes carry over, seconds less so.
9. **Six builders in `internal/cli`.** Each holds its own new files, but a shared helper is tempting. **Guard:** a slice that needs a line in another's file says so in its hand-back and the supervisor makes it at the merge.

## What this plan does not do

- **Nothing in the deferred subsystems**: a GPU, the MicroVM class, WASM, a general scheduler, the store's throughput, more what-if, and the long tail of images beyond what this one application needs. Each waits by the owner's word, and none is on the path of one application on one machine.
- **No second node.** The application, its database, its volumes, the gateway and the control plane are on one machine. Another device is a browser and a place for backups, not a node.
- **No real data, no real credential, no real name.** Every value is generated on a test machine. The name is under the cluster's own domain. No DNS credential and no identity provider is used.
- **No change to the standing install.** Release 12 is open and the standing install is not raised by this plan.
- **A lost machine.** `scripts/lose-the-machine.sh` shows it on two machines. The walk does not, since it needs a third machine and storage that outlives two (needs-owner 5).
- **A name that resolves by itself**, passkeys, and a phone. Described on the page; not built here unless the owner says (needs-owner 1).
- **An outside identity provider.** The built-in sign-in by an admitted code is the one walked.
- **Rollback, two instances during a change, a dump on a schedule, a restore between two backups.**
- **A second application walked.** The measurement runs five more workloads for their cost and does not operate them.

## What needs the owner

Nothing here stops W0. Each has a default that is taken if nothing is said.

1. **A name a phone can resolve.** Nothing in the build answers a query for a route's name, and a phone has no hosts file. To build it is a small DNS answer on the node for the cluster's own domain, and the home's resolver pointed at it for that domain. **Default: not built.** The page gives the hosts line for a laptop and says a phone needs a record at the home's own resolver.
2. **The root fetched from the gateway over plain HTTP** (decision 10). **Default: built, if a real browser enforces the root's constraint; withdrawn if not.**
3. **A node's data on a file when the machine has one disk** (decision 4). **Default: both forms built; the page's path names a second disk, and a box gives the file form with its cost.**
4. **The application.** **Default: Vikunja.** If it will not start with a change a declaration can make, the fallback is Immich's server without its machine learning, on a machine of 4 GiB, and the row says the documented size was exceeded. The "several" of the measurement are from the sweep's tables and do not include Immich.
5. **A lost machine in the walk**, as a tenth task on a third machine. **Default: no.** The script that shows it stays the showing.
6. **A person's walk.** Half an hour of the owner with a phone and the two pages would say more than a second agent. **Default: not asked for.** The row says "not walked by a person".
7. **Seed changes** (decision 11). **Default: none, unless one is among the three worst things W0 finds; then slice S, and the supervisor allots the codes.**
8. **A database that sets its own password at every start** (decision 6), in place of a new rotation command. **Default: taught on the page and in the example, with no new command; the old version of a secret is kept until a person destroys it.**
9. **The load that counts as realistic use** (slice M). **Default: one browser session and one API request a second for half an hour, on data of 1,000 tasks and 20 MiB of files.**

## For the documents

Lines for the documents pass, each when its slice is shown and not before.

- **`AGENTS.md`**, first paragraph, now: "Planned and not built: one application operated from a clean machine by a reader of the public pages (`plans/one-application.md`): installed, opened from another device in a real browser, changed, upgraded, a credential rotated, a broken deployment repaired, yesterday's data brought back, and the whole install's cost measured." Layout line: `docs/an-application.md   The written path from the first page to an application with data, each section walked as written.` when P1 lands.
- **`docs/intent.md`**, "In the author's words", 12 December 2026: the goal and its limits, word for word, as at the head of this plan. "What changed": "**12 December, evening.** The unit of progress changed from a feature built to an application operated: one household application with data, run by someone who reads only the public pages, with what they type and learn counted and the install's cost measured."
- **`docs/build-plan.md`**: an entry after release 12's, "One application, operated", with the slices built and the two rows; and under "Direction", that progress is also counted by the row of the walk.
- **`docs/getting-started.md`**: the banner at release 12; "In a browser" from a real run; "Next" points at the application page first.
- **`docs/design.md`**: principle 6, where a first volume needs install to be told where data goes (decision 4). "Access" or the sign-in section, for the root served by the gateway (decision 10). The secrets section, for a database that takes its password from the secret at every start (decision 6). The volumes and backups section, for a restore in place by time (decision 7), and the order of pull and stop at an image change (decision 9).
- **[ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md)**: the root fetched from the gateway, and what a real browser was seen to do with its constraint, its cookies and the code page.
- **[ADR 0006](../../../docs/adr/0006-volume-classes.md)**: a Pinned volume restored in place, by time, with the present copy set aside. **[ADR 0029](../../../docs/adr/0029-secrets.md)**: rotating a secret that a database also holds, by the database's own start.
- **`CONTEXT.md`**: no new term is planned. "Restore" gains the case of a running cluster if it does not have it; "Rotate" is added only if decision 6 stands.

None is changed by this plan.

## Not verified

Nothing was run but the build of the binary and its usage text. What reading could not settle:

- **Whether Vikunja starts in the Sandbox class**: its user, its listener's address family, what it writes outside its files folder, how long its first migration takes against `ready_within`. Its settings were read from its own documentation on 12 December 2026; its image was not pulled.
- **Under which diagnosis a person reads the node's words when a volume is declared on a node with no volume group.** The node's side was read (`internal/agent/agent/exe.go:302-308`); that it surfaces as R0112 is an inference, and no script runs the case.
- **Whether `apply --wait` on a changed workload has ever run end to end.** The code follows changed workloads; no script calls it on a change.
- **Which diagnosis opens when an application cannot reach its database**, for a wrong password and for a missing call. Not run by any script.
- **What happens when a volume fills.** No code for it was found.
- **Whether the Postgres image the examples use lets its own start command change a role's password over the local socket with no password**, which decision 6 rests on. *Inference* from the image's documented behaviour; `examples/postgres/backup.sh:51` starts a throwaway Postgres with `-A trust`, which is not the same case.
- **Whether `from_backup` with `replacements` raised makes a present volume again on a real node.** Admission reads as accepting the pair in a person's changeset; `volume replace` itself refuses while the node holds the volume; what the node then does with the copy it holds was not read.
- **Whether a volume declared again under the same name writes to the same repository** as before, or starts a new one.
- **Whether the node can pull a new image while the old instance runs** with no change to the node protocol. The order was read in `internal/agent/agent/exe.go`; what the control plane sends at a change of generation was not traced.
- **Whether a bundle install run again keeps a volume group set by hand.** `scripts/home-trial/install.sh:524-526` writes the setting from its flag each time, which suggests not.
- **Anything a real browser does**: the code page's reload, the cookies across the two hosts, the root's name constraint, a name under `.internal` typed with no scheme, HTTP/2, a WebSocket through the gateway from a browser.
- **How a phone would trust the root**, on any system. The steps on the page will come from each system's documentation and will not have been run.
- **What `nextgen waits` prints.** It is in the usage text and was not read.
- **Every figure of cost.** The sampler has never met a real install (`plans/home-cluster.md`, "Build log: measuring an install", Limits).
- **Where the ADRs speak of a restore in place or of rotation.** Their titles were read (0006, volume classes; 0029, secrets); their text was not.

## Build log: X

Slice X, one command says what is wrong, built at commit `6edcb4e` on the laptop with fake nodes. No seed, kind, diagnosis or node protocol changed, no code was allocated, `release.Version` is unchanged, and no machine was used. W0 had not run: nothing of it was needed.

### What was built

- **`internal/cli/problems.go` (new).** `nextgen problems [--tenant T]`. It reads the tenant's diagnoses with one `list` request and keeps those whose `state` field is `open`. At the first open one it reads the kinds the tenant sees, once. For each open one it reads its target (for the kind and name), its history (for its first revision) and itself as of that revision's index (for that index's commit time). It renders the first line and the help from the target kind's declaration of the code, with `internal/diag`, as `view` and `apply --wait` do. It prints one line for each, oldest first: `CODE KIND NAME, open since TIME: FIRST LINE; help: HELP`. It exits 5. With none open it prints `no problems in T: no diagnosis is open` and exits 0. With no `--tenant` it takes the credential's tenant, as other commands do. A refused read ends it through the same `fail` as every command, so it exits and prints what `list` would.
- **`cmd/nextgen/problems.go` (new).** It registers the mode from its own file. `main.go` is unchanged.
- **`scripts/one-application.sh` (new).** The piece's script, with one group so far, X, in a marked block. The script runs one server and one fake node. The frame is written so that other slices' groups can be added beside X: `scripts/one-application.sh [X]...`, and a step that needs a machine prints SKIP by name. X needs none.

### Differences from the plan, and why

- **The three breaks are R0102, R0105 and R0107.** R0101 is not among them. The fake node fails a pull by the workload's name, so a declaration cannot mend it, and X.2 needs the three mended. The three used are each mended by a change to a declaration: an environment value added (`needenv:DB_HOST`), the declared port moved to the one the process listens on (`listen:9090`), and nothing for the caller of the first (`waitfor:x-env`), whose R0107 ends once its callee is ready.
- **X.2 runs last, after X.1 and X.3.** Its break needs diagnoses that ended and are still stored. So X.2 runs on the same tenant once the three are mended. Before it, the step checks that the store keeps at least three ended diagnoses there. The run kept three.
- **Its cost is not one request for each diagnosis.** Decision 8 says it is. It is one `list`, which already carries every diagnosis's fields, then one read of the kinds, then three reads for each open diagnosis. The scripts' `get --id` for each diagnosis (`scripts/backup-restore.sh:169-179`) is not needed: `list` returns the fields.
- **"Since when" is the commit time of the diagnosis's first revision**, in UTC, as RFC 3339 with milliseconds. A diagnosis's present index is not always when it opened: some controllers update an open diagnosis (`internal/controllers/certificates.go:502`, `signin.go:251`, `secrets.go:83`).

### Shortcuts

- If one of the three reads for a diagnosis fails, the line still prints, with what is known. "the object ID" stands in for a target it could not read, and "index I" for a commit time. A refused `list` or kinds read ends the command.
- The scoped credential in X.3 is a reader's (`token add --role reader --tenant x-app`), the narrowest one that reads.

### Pins

Unchanged. `nextgen debug seed --check` prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`, and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results

On the laptop (Darwin arm64), with one fake node at time scale 10. `scripts/one-application.sh`, a single run, printed (dates as printed, in UTC):

```text
== X.1 three broken: three lines, exit 5
R0102 workload x-env, open since 2026-12-13T04:45:37.784Z: x-env exits on start: code 1 after 0.1 s, before it was ever ready; help: the process ends before it is ready; its last output says why
R0105 workload x-port, open since 2026-12-13T04:45:39.204Z: x-port has run 1.4 s (ready_within 1 s); port 8080 does not accept connections; help: declare port 9090, or make the process listen on 8080
R0107 workload x-calls, open since 2026-12-13T04:45:39.405Z: x-calls has run 1.4 s and is not ready; it calls x-env, which is not ready; help: fix x-env first; x-calls is not restarted for this, so it becomes ready by itself once x-env is
PASS X.1 with three workloads broken three ways, problems lists three lines, each with its code, its object, since when and its help, and exits 5

== X.3 a reader scoped to x-app: its own tenant's, and another's refused as list is
the reader in x-other: problems and list both exit 1 with: error[H0101] not found: there is no such object at this read point, or this token may not read it
PASS X.3 a credential scoped to one tenant lists that tenant's and is refused another's, as every read is

== X.2 the three mended: one line, exit 0, with their diagnoses ended and kept
no problems in root/x-app: no diagnosis is open
x-app keeps 3 ended diagnoses; problems prints none of them
PASS X.2 with nothing broken it prints one line and exits 0
```

In X.3 the reader's output for its own tenant is the owner's, byte for byte. In the other tenant, `problems` and `list diagnosis` print the same refusal with the same exit code. The owner's `problems` there lists that tenant's one open diagnosis.

**The break.** The check of the `state` field was turned off, so the command listed every stored diagnosis. Built into a binary of its own and run with `NEXTGEN` set to it, X.1 and X.3 passed and X.2 failed:

```text
FAIL in step "X.2 the three mended: one line, exit 0, with their diagnoses ended and kept": nextgen problems --tenant x-app exited 5, want 0: R0102 workload x-env, open since …
```

It listed the three ended diagnoses. The code was put back, and the script passed again under the pre-check.

**The pre-check.** With `NEXTGEN` unset, `scripts/precheck.sh scripts/one-application.sh` passed build, vet, imports, `stage1`, `stage1-symlink` and `one-application`, and printed `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean. `scripts/stage2.sh` and `scripts/two-tenants.sh`, the scripts this change could disturb, were each run once with `NEXTGEN` unset. `stage2.sh` ended `PASS`. `two-tenants.sh` exited 0 and ended `two tenants: 24 shown, 5 gaps, 11 listed, of 40 rows`. The gaps are the table's own and this slice does not touch them.

### Limits

- Fake nodes only, one run of each step, workloads only. No diagnosis of a volume, route, secret, domain or backup target was listed, although the code renders each from its own kind's declaration.
- A diagnosis is found in the tenant of the object it is about. The backup target's diagnoses and those of other root-tenant objects show only with `--tenant root`. No mode lists every tenant at once.
- A failed outcome with no open diagnosis is not listed. After X.2, the first outcome of `x-calls`'s first revision stays failed while the workload is ready, and `problems` is silent about it.
- A diagnosis that the view marks "not known", opened before a restart or a restore, is printed like any other. Not run.

### Decisions, each new: for the owner to overturn

- **Code.** One line for each problem, with no heading and no further lines: the diagnosis's later lines, the live facts that `view` shows and the command to explain more are left out.
- **Code.** "Since" is a commit time in UTC, not a span ("for 3 min").
- **Code.** Only open diagnoses are problems. A failed outcome whose diagnosis ended, and a workload held for a restore, are not listed unless a diagnosis is open (R0113 is one).
- **Code.** One tenant per run, the credential's by default; no `--all`.
- **Code.** The exit code is 5, the same constant as `apply --wait`'s "a diagnosis is open".

### For the ADRs and `CONTEXT.md`

- [ADR 0017](../../../docs/adr/0017-diagnoses-are-declared.md), consequences: "`nextgen problems` lists a tenant's open diagnoses, each rendered from its kind's declaration with its code, its object, since when and its help, and exits 5 when any is open. It is made of reads the caller may already make, one tenant at a time."
- `CONTEXT.md`: no new term. "Diagnosis" may say that a diagnosis is open or ended, and that only open ones are listed as problems.

### Invariants the steps prove

- `problems` lists exactly the diagnoses in the tenant whose `state` is `open` (X.1, X.2).
- It reads nothing that the same token's `list`, `get`, `history` and `kinds` could not read, and it is refused where they are refused, with their words (X.3).

### The feature table's sentence

"One command says what is wrong: `nextgen problems` lists each open diagnosis in a tenant, one line each, with its code, its object, since when and its help, exits 5 when any is open and 0 when none is, and is refused another tenant as every read is; shown with fake nodes."

### Not verified

- A real node. Diagnoses raised by the agent and not the fake node.
- Kinds other than the workload, as Limits says.
- A tenant with many open diagnoses: the cost is three reads for each, and no figure was taken.
- A diagnosis carried over a restart or a restore ("not known").

## Build log: M, the tooling

Built on `6edcb4e`, release 12 (open), node protocol 16. One builder in its own worktree; nothing committed. This pass builds slice M's tools only, on the laptop against a made-up machine. No machine was made or used, nothing ran over ssh, and the measurement already running against a live install was not touched: its processes, its settings and its folder were left alone. No Go file changed; no seed, protocol or release change.

### What was built

- **`scripts/measure.sh`, the sampler**, still one read-only shell a sample, now reads:
  - **PSS beside RSS** for the server, the agent and the gateway, from each process's `/proc/PID/smaps_rollup` (root, or `sudo -n`, for another user's process). A process whose PSS cannot be read is named in a `sample unreadable` line and its PSS is left out, never written as 0.
  - **The supervisors and restic** as two groups: their number, summed RSS, PSS and CPU, and an identity made of their pids, so CPU is taken between two samples only of the same set. restic is found by its executable's name; it runs only during a backup or a restore.
  - **Each sandbox by its cgroup**, as before (`memory.current`, `memory.peak`, `cpu.stat`), named from `record.json`, now with the summed PSS of the processes in it, so the database, the cache and the application are apart. A count of the sandboxes found is written beside the supervisors' count.
  - **The machine's CPU**, busy and total, from the first line of `/proc/stat`, so the report gives the share of all cores in use.
  - **Disk by part**: the store, its log, its database and snapshots (as before); the image cache (the pulled blobs); the unpacked roots (`exec/` in the agent's folder) and restic's cache (`restic-cache/`), each also by itself, while `disk:agent-dir` keeps the meaning it had; the journal (`/var/log/journal` or `/run/log/journal`); each volume's size and use; the group's size and free room; and **the room a backup's snapshot takes while it stands**: `lvs` on the group, for each `ngsnap-*` volume the room it was given and the share of it the volume's writes used (`internal/agent/volume/snapshot.go`).
  - **A sample every ten seconds from a note until ten minutes after it** (`SAMPLE_DENSE_EVERY`, 10; `SAMPLE_DENSE_FOR`, 600; 0 turns it off). The sampler sees a note by the size of `interventions.tsv`, within one dense interval, and takes the first sample at once. A dense sample is light: no `du`, no `log verify`, no executable hash, so the sampler's own work stays small while it watches. Each sample records `every_s` as the seconds until the next one, and `light`.
  - `MEASURE_CGROUP` (the cgroup mount, `/sys/fs/cgroup`) and `MEASURE_FAKE_ROOT` (for the selftest only: read `/proc`, the cgroup mount and the journal under a made-up machine's folder).
  - The watchdog of each sample now ends its own `sleep`. Before, each sample left a `sleep 120` behind until it ran out; at one sample every ten seconds that would have been twelve at once.
- **`scripts/measure_report.py`**, reading the same three files:
  - Memory rows give `rss`, `pss` and `cgroup` where a sample has them; CPU as before; the machine's CPU busy, as a share of all cores; restic among the components; for each volume group, the largest snapshot room given and used. A sampler gap is now judged by the larger of the two samples' own intervals, so the change between dense and sparse samples is not a gap.
  - **AROUND EACH NOTE**: for the 600 s after each note (`--around`), the machine's least memory left, each component's largest PSS (or cgroup), and the snapshots' largest room.
  - **`--states`**: the one table across the states that `measure-app.sh` marks with the notes `state NAME begin` and `state NAME end`. Memory for each component, median after the first `--settle` seconds (600, the dense time) and the largest in the state; CPU, the mean share of one core after the settle and the largest between two samples; the machine's memory left and its CPU busy; disk at the state's last sample; for each probed label, the seconds not answered in the state and the longest outage; in the state `backup`, each run the agent's journal reported (its seconds, the bytes added at the target and the bytes read), the largest memory of the agent and of restic, and the largest snapshot room; and a LARGEST list, the three largest memory and disk figures, as candidates for M.5. A `~` marks a figure taken before the settle because the state was shorter.
  - **`--check-sample first|last`**: M.1's check of one full sample, the first taken while an instance ran when there is one. It names every figure that is missing, empty or `-`, every `sample unreadable` line, an agent with no unit of its own, and a count of sandboxes that differs from the count of supervisors.
  - A `sample.tsv` written before this change reads the same. Its rows keep the wording they had.
- **`scripts/measure-app.sh`** (new):
  - `run [STATE...]` drives the states in order, each between two notes: `rest`; `app` (`APP_UP` on the node); `use` (`LOAD_CMD` on the laptop for the state, then ended); `more` (`MORE_UP`); `backup` (`BACKUP_UP` at its start and `BACKUP_DOWN` at its end, and the agent's journal lines `backup run ... done:` kept in `app-backup.tsv`); `restart-server`, `restart-agent`, `restart-gateway` (`systemctl restart`, `RESTARTS=1`); `reboot` (`REBOOT=1`); `setting` (`SETTING_CHANGE`); `upgrade` (`UPGRADE`). Thirty minutes each (`STATE_SECONDS`), ten for the last six (`RESTART_SECONDS`). A state whose variable is not set prints `SKIP state NAME: VARIABLE is not set`. It refuses to start unless the measurement's prober and sampler are running in the same folder, and it refuses a missing `MEASURE_OUT`, so it never writes into the tool's default folder. It ends by printing the table.
  - `table [--tsv]`: the one table, from the output folder alone.
  - `check`: M.1 to M.5, each PASS line word for word from this plan, each SKIP with its reason when its machine, state or file is missing, FAIL with what is missing.
  - `selftest`, on the laptop, no machine: a made-up machine of release 12 under a temporary folder (its `/proc` with nine processes, its cgroups with two running sandboxes and one ended, the build's folders with files of known sizes, a backup running with its snapshot), with stand-ins for the commands a Linux machine has and the laptop lacks (`ps`, `du -b`, `find -printf`, `df --output`, `date +%3N`, `vgs`, `lvs`, `sha256sum`, `getconf`). The sampler runs by `/bin/bash` against it through `MEASURE_SSH="env PATH=..."`. 43 checks, below.

### Files

`scripts/measure.sh`, `scripts/measure_report.py`, `scripts/measure-app.sh` (new), this log. Nothing else.

### Differences from the plan, and why

- **`scripts/one-application.sh` is not created.** This pass held only the three files above and this log. M's PASS lines print from `scripts/measure-app.sh check`, which exits 1 when a step fails. The supervisor joins it to the piece's script as M's block, one line: `bash scripts/measure-app.sh ${MEASURE_SETTINGS:+-c "$MEASURE_SETTINGS"} check`, with its SKIP lines as they are.
- **The prober runs where `measure.sh` runs.** The plan names a prober on `D`. `measure-app.sh` reads `probe.tsv` wherever it was written; on the walk's machines, run the measurement on `D` or on the laptop, which reaches `N` the same way for this purpose. Nothing here starts a prober on another machine.
- **Bytes sent are restic's bytes added**, read from the agent's own line at the end of each run (`internal/agent/agent/backup.go:390`), with its seconds. No figure of bytes on the wire is taken.
- **M.5 needs a person.** The table prints the largest figures; which are avoidable, and what removes each, is written by a person into `MEASURE_OUT/avoidable.tsv`, three lines of `FIGURE<TAB>WHAT WOULD REMOVE IT`, and `check` prints them under its PASS line.
- **The application, the five more, the load and the fill are commands given by variables.** `examples/tasks/` and `scripts/oneapp/fill.py` are W0's and do not exist yet.
- **Dense samples are light**, and the table's medians start after the first ten minutes of each state, so the dense samples near the note do not outweigh the state.

### Results

From `experiments/first-build` on the laptop, `MEASURE_SSH`, `MEASURE_OUT` and `APP_SSH` unset, `TMPDIR` in a scratch folder:

- `bash -n` on both scripts, `shellcheck scripts/measure.sh scripts/measure-app.sh`: clean. The sampler taken out of its heredoc: `bash -n` clean; `shellcheck -s bash -e SC2086,SC2046`: one info note, SC2016, on an awk program in single quotes, which is meant. `python3 -I -m py_compile scripts/measure_report.py`: ok.
- `bash scripts/measure-app.sh selftest`: `measure-app selftest: PASS`, 43 checks. They are:
  - one full sample of the made-up machine with no error, and in it: the server's PSS 30 MiB beside its RSS 40 MiB; the agent's unit cgroup; two supervisors with their PSS summed; restic during the backup, one process, PSS 50 MiB; each sandbox by its cgroup and named from `record.json`; a sandbox's PSS the sum of its sandbox and gofer processes; the ended execution's empty cgroup left out; two sandboxes, as many as supervisors; the machine's CPU, 3000 busy ticks of 53400; the unpacked roots, restic's cache, the agent's folder as before, the image cache, the journal and the store's log, each to the byte; the last index from `log verify`; a volume's size and use; the snapshot, one, 64 MiB given and 8 MiB used; `agent drain` and a `grep` not counted; M.1's check passes on it, 69 figures asked;
  - the plan's break as a setting: with `MEASURE_CGROUP=/no/such/cgroup`, M.1's check fails and its first line is `M.1 empty: server cg_mem_b`;
  - with `SAMPLE_EVERY=30`, `SAMPLE_DENSE_EVERY=1` and `SAMPLE_DENSE_FOR=6`: one full sample before a note, at least three light samples a second apart after it, none with a `du` figure or a hash, then full again; the report counts the light samples, finds no sampler gap, and gives under AROUND EACH NOTE the machine's least memory left (1171.9 MiB) and restic's largest PSS;
  - a made-up `sample.tsv` in the format written before this change (no PSS, restic, light, machine CPU or snapshots): the report runs and prints `server, rss 40.0 MiB / 40.0 MiB, cgroup 50.0 MiB / 50.0 MiB, cpu 1.00% / 1.00%`, the supervisors' RSS alone, and the disk's growth per day, as before;
  - that old file with a new sample after it, as a measurement that took the new sampler after a stop and a start would hold: the report runs and gives the server's PSS from the new sample;
  - the table on made-up states (`rest`, `app`, `backup`, `restart-agent`): each state named; the server's PSS in each state; the machine's memory left; the server's CPU, 1 to 4% of one core, the last marked `~`; the machine busy, 5% of all cores; `page` not answered 20 s in `restart-agent` and 0 elsewhere; the backup's 42.5 s, 5.0 MiB added of 20.0 MiB read, restic's largest PSS 70.0 MiB and the snapshot's 3.0 MiB used of 64.0 MiB; the largest three by memory;
  - `check` on those states: `SKIP M.1` (no install), `PASS M.2`, `PASS M.3`, `SKIP M.4: not every one of the six states ran (ran: restart-agent)`, `SKIP M.5`.
- `bash scripts/measure.sh selftest` (the prober's, unchanged): `measure selftest: PASS`.
- `nice -n 19 go build -p 2 -o SCRATCH/nextgen ./cmd/nextgen`, then `debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`; `debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.
- `gofmt -l cmd internal`: nothing. `GOOS=linux go vet ./...`: clean.
- `scripts/precheck.sh scripts/measure-app.sh selftest`, NEXTGEN unset: build 2 s, vet 1 s, imports 1 s, stage1 58 s, stage1-symlink 59 s, measure-app 18 s, `PRECHECK PASS (logs removed)`.

### The break, and each new sub-step broken once

Each break was made with `sed` in a copy of the three files in a scratch folder, so the tree was never edited, and run through `measure-app.sh selftest`. The clean run before and after each passed.

- **The plan's break: the sampler pointed at a cgroup path that does not exist** (the first sample of the selftest given `MEASURE_CGROUP=/no/such/cgroup`): `selftest FAIL: M.1's check finds a figure for every component in it`, its lines `M.1 empty: server cg_mem_b`, `server cg_cpu_usec`, `agent cg_mem_b`, and the sandbox checks fail with it.
- **PSS not read** (`pss()` made empty): the four PSS checks fail, and M.1's check names `server pss_b`, `agent pss_b`, `gateway pss_b`, `supervisors pss_b`, `restic pss_b`.
- **A note not seen** (the size of `interventions.tsv` read as 0): `after the note, at least 3 light samples every second` fails, and so do the report's light count and AROUND EACH NOTE, which then has no sample after the note.
- **`-` not counted as empty in M.1's check**: `... naming the empty field: server cg_mem_b` fails.

### The steps written and not run

Each needs a real install, and the supervisor schedules it:

- **M.1**: `measure-app.sh -c SETTINGS check` with `MEASURE_SSH` set and the measurement running, on the documented machine with the application declared.
- **M.2 to M.4**: `measure-app.sh -c SETTINGS run`, with `APP_UP`, `LOAD_CMD`, `MORE_UP`, `BACKUP_UP` and `BACKUP_DOWN`, `RESTARTS=1`, `REBOOT=1`, `SETTING_CHANGE` and `UPGRADE` set, then `check`. About four and a half hours with the defaults.
- **M.5**: a person writes `avoidable.tsv` from the table, then `check`.
- `run` itself, the reading of the journal in the state `backup`, and every command given by a variable.

### What a running measurement must do to take the new sampler

Stop and start, with the same settings file: `scripts/measure.sh -c SETTINGS stop`, then `start`. A running sampler is a bash process that parsed its sampler when it started, and keeps sampling with the old one until it is stopped; a change to the file does nothing to it. The new samples append to the same `sample.tsv`; the report reads the old lines and the new together, as the selftest shows on a made-up file. The stop and start also restart the prober, which leaves one gap in `probe.tsv`, reported as a gap and not an outage. The settings need nothing new: dense sampling is on by default, and a note written by any copy of the script counts. *Inference*: a checkout that replaces the file writes a new file, and a running shell keeps reading the one it opened, so merging this change does not disturb the running measurement either way.

### Limits

- The made-up machine's `/proc`, cgroup and `lvs` text was written from the formats as known, not captured from a real machine. The sampler's new reads (`smaps_rollup`, `/proc/stat`, `lvs ... snap_percent`, the journal's folders) have not met a real node.
- A backup shorter than the dense interval can fall between two samples, so restic's memory and the snapshot's room may not be seen; `check` says so when M.3 fails. `SAMPLE_DENSE_EVERY` can be lowered for the run.
- Reading `smaps_rollup` walks each process's page tables. Its cost on the node every ten seconds was not measured; the sampler's own shell is not among the figures.
- The agent's unit cgroup holds the supervisors and restic (`KillMode=process`), so the agent's `cgroup` figure includes them; its PSS is its own.
- A state's median is over samples, not over time. One run of each state, one machine size, a made-up load, as the plan says.

### New: for the owner to overturn

1. **New: for the owner to overturn (code). A dense sample is light**: no `du`, no `log verify`, no executable hash.
2. **New: for the owner to overturn (code). The sampler sees a note by the size of `interventions.tsv`**, so a note from any copy of the script counts.
3. **New: for the owner to overturn (code). `measure-app.sh` needs `MEASURE_OUT` set**, and refuses the tool's default folder.
4. **New: for the owner to overturn (code). States are marked by the notes `state NAME begin` and `state NAME end`; the table's median starts after the first `SAMPLE_DENSE_FOR` seconds, and CPU is the mean after it.**
5. **New: for the owner to overturn (code). M.1 is judged on the first full sample taken while an instance ran.** The first state is the install at rest, with no sandbox to read.
6. **New: for the owner to overturn (code). A backup's bytes sent are restic's bytes added**, from the agent's journal line.
7. **New: for the owner to overturn (code). M.5's three costs are a person's file**, `avoidable.tsv`; the table gives candidates.
8. **New: for the owner to overturn (code). The prober runs where `measure.sh` runs**; nothing starts one on `D`.
9. **New: for the owner to overturn (code). M's PASS lines print from `measure-app.sh check`**, joined into `scripts/one-application.sh` by one line.
10. **New: for the owner to overturn (code). The restarts are `systemctl restart` of each unit and the reboot is `systemctl reboot`**; every other state's change is a command in a variable, and a state without its variable is skipped by name.
11. **New: for the owner to overturn (code). `MEASURE_FAKE_ROOT`, a setting for the selftest only, is in the shipped tool.**

No diagnosis code was needed.

### For the ADRs and `CONTEXT.md`

None: a measuring script is not a decision of the design. No new term.

### Invariants the tools keep

The sampler writes nothing on the machine and runs one read-only shell a sample. The table and the report read the output folder alone. The output folder is never under the repository. A file written by the tool before this change is read by the report after it.

### For the feature table

> The whole install's cost is measured from outside: memory as RSS, PSS and each unit's and sandbox's cgroup, CPU as a share of one core, disk by part with its growth and a backup's snapshot room, a sample every ten seconds for ten minutes after each note, and one table across the states (`scripts/measure.sh`, `scripts/measure-app.sh`). Built and shown on a made-up machine on the laptop; not yet run on a real install.

### Not verified

- Every step on a real install: M.1 to M.5, `run`, the journal lines read in the state `backup`.
- That `smaps_rollup` of gVisor's processes is readable with `sudo -n`, and what PSS shows for a sandbox.
- That a node's supervisors and running sandboxes are always equal in number, which M.1's check asks; a job that has ended may break it.
- M.4's and M.5's PASS paths in `check`: only their SKIP paths ran.
- The sampler as a user without root on a real machine, for the new reads.

## Build log: W0

The harness only, built on the laptop with no machine. Nothing in the product changed. The seed and node protocol pins are unmoved (`debug seed --check` sha256:17699fc7…, `debug protocol --check` sha256:eec61b8a…). W0.0 to W0.6 need two machines and a fresh agent: they are written and not run.

**Built.**

- `examples/tasks/`:
  - `app.ts`, the declaration: the server and Postgres, two volumes (`tasks-db`, `tasks-files`), two generated secrets (`tasks-db`, `tasks`), a call from the server to its database, and one private route at `tasks.home.internal` for members.
  - `tasks.ts` and `tasks-upgraded.ts`, which declare it with one image or the other.
  - `images.json`: each image by digest with its tag, and a digest that does not exist, for the break.
  - The header of `app.ts` lists the secrets to generate first and what the declaration says that the compose example does not. W0.0 prints that list.
- `scripts/oneapp/walk.sh`:
  - prepare: both machines checked clean; N's empty second disk found; the bundle built for N's architecture and copied, timed; the storage put up on D; the browser installed on D; the harness copied to N into a root-only folder; the work folder and the brief written and printed;
  - `--check`: each task, then the leak scan;
  - `--score`, `--break 1|2|undo` and `--mark`;
  - `--before N`, which `./m --task N` runs: before task 4 it fills the data; before 7 it records the database secret's version; before 8 it applies break 1, then break 2; before 9 it makes the mark.
- `scripts/oneapp/m`, `b` and `b.py`, the walker's commands:
  - `m` writes `steps.tsv` with a seventh column, the task. `--task N` and `--hint N` are lines of their own.
  - `b` drives a persistent headless Chromium on D. `b --install` puts it there.
- `scripts/oneapp/fill.py`: the generated data, written through the application's API with seed 20261212. It makes 20 projects, 1,000 tasks, 40 attachments of 0.5 MiB, and one named task whose description holds a code word. Its other verbs are for the checks and the mark.
- `scripts/oneapp/hints/1.md` to `9.md`: 3, 10, 5, 2, 2, 3, 5, 4 and 5 hints. Each file names the scripts it was written from.
- `scripts/oneapp/score.py`: the row and the three lists. It imports `scripts/first/score.py`'s rules unchanged.
- `scripts/oneapp/target.sh`: the storage on D, made by `scripts/home-trial/backup-target.sh target up`.
- Beside them:
  - `harness.py`, which runs as root on N. It finds the application from its route, rewrites one object's fields for a break or the mark, makes task 7's database probe, and runs the leak scan.
  - `env.sh`, which says where the machines come from.
  - `card.md`, `compose.yml` and `concepts.txt`.
- `scripts/one-application.sh`, with W0's block:
  - W0.self runs on the laptop; W0.0 to W0.6 follow.
  - Each machine step is skipped by name when its variable is not set.
  - A later run needs only `ONEAPP_N_SSH` and `ONEAPP_D_SSH`, and, for W0.2 to W0.6, the walk's folder in `ONEAPP_WORK`.

**Results on the laptop.** With no machine, `scripts/one-application.sh` gives 8 passed, 0 failed, 7 skipped. W0.self shows:

- every file parses;
- the scorer's 20 checks pass on a made-up walk;
- the data is the same at each run (its digest is sha256:8458013b…);
- `./m` writes its lines;
- each hint sheet names its source;
- on a local server with no node, `examples/tasks` plans five new objects with no refusal and applies, and the upgrade plans one change, the image;
- the harness finds the application from its route alone;
- break 1, break 2 and their undo plan and apply the changes they should; after the undo the declaration plans no change.

W0.2, W0.4 and W0.5 were also run once on a made-up walk of eighteen lines, and passed.

**The break,** on the laptop's local server: break 1 sets the server's image to the missing digest, and the store holds it. Undo puts it back, and the declaration then plans no change. The break on a node is written (`ONEAPP_BREAK=1`) and not run: there, W0.3 must say that tasks 3 to 9 are not done and name the workload.

**What the run on machines needs.**

- **N:** Ubuntu 24.04, 2 CPUs, 2 GiB, 20 GiB, and a second empty disk of 8 GiB.
- **D:** Ubuntu 24.04, 2 CPUs, 2 GiB, 20 GiB.
- **Access:** each machine is reached by a command prefix, in `ONEAPP_N_SSH` and `ONEAPP_D_SSH`, as a user with passwordless sudo. Both reach the internet. `experiments/local.env` has no such lines yet.
- **On D:** `b --install` adds python3-venv, a virtual environment with Playwright 1.49.1, and Chromium with its libraries (`playwright install-deps chromium`). W0.1 adds libnss3-tools when it trusts the root.
- **The storage:** `backup-target.sh target up` on D, port 8000, run from the laptop.
- **Order:** W0.0 and W0.1 run on N and D before the walk. Both machines are then made clean again before `walk.sh` prepares the walk.
- **Start:** `scripts/oneapp/walk.sh` prepares the walk. A fresh agent is then started in the work folder with `agent-brief.txt` and nothing else. After the walk, run `walk.sh --check`, then `scripts/one-application.sh`, with `ONEAPP_BREAK=1` for the break.

**Differences from the plan, and why.**

- The plan says Postgres runs as 1000:1000. The build's Postgres image is alpine, whose user is 70:70, as `examples/postgres` already has it.
- The compose example names Postgres 18 and 18's data layout. The walk's declaration keeps 17.12, which the build already runs, by digest, and its list says so.
- The card names the two releases: 2.7.1 for task 2, 2.8.0 for task 6. The compose example names no tag, which means the newest, so without them task 6 would have no upgrade.
- The break will make task 2 not done as well, through its check that every workload converged. W0.3 counts tasks 3 to 9, as the plan says, and does not fail on task 2.
- Hint 2 can cite the inner install script only for a fresh install with a volume group: no script runs it after the documented install.
- Four hints have no passing script behind them, and each says so: 3.3 (trusting the root in a browser), 6.2 (an image's digest from its tag), 7.3 and 7.4 (a database's password rotated), and part of 9.2 (`get --at`).
- The server's image has no shell. The harness reaches the application from the node, from the device's browser, and through a job of its own (task 7's probe), and never from inside its instance.
- `score.py` counts a look that is run again as a look, not as a retry. The first scorer's walk was one task. Over nine tasks, a status run in each would otherwise count as eight retries.

**New: for the owner to overturn.**

1. The machines are command prefixes, `ONEAPP_N_SSH` and `ONEAPP_D_SSH`, read from the environment or `experiments/local.env`, not host names. Code.
2. The harness checks the application through the walker's own browser profile on D, by the page's own requests. The root is trusted there, so the check uses the trust the walker set up. Code.
3. The scorer adds four rules:
   - looks;
   - manual steps: a browser fill or click outside tasks 3 and 4;
   - implementation details, found by pattern;
   - concepts, from `concepts.txt`, a list made by hand from `CONTEXT.md`, the seed's kinds and the usage text.

   Code.
4. The checks find the application through its route's host alone, whatever the walker named it. Code.
5. Task 7's check uses a job and a secret, both named `oneapp-probe`, in the walker's tenant. The harness makes them, they try the old password against the database, and the harness deletes them. Task 9's comparison of objects leaves them out. Code.
6. A row is never overwritten: `walk.md` and `done.tsv` are written once, and each later check goes to `check-TIME.tsv`. Code.
7. The leak scan:
   - reads every version of every secret in the walker's tenant and in root on N;
   - looks for them in the laptop's work folder, D's home folder and the walker's home folder on N;
   - leaves out the bundle, the storage's credential file and the browser's own folders;
   - works in a root-only folder under `/run`, and removes it after.

   Code.
8. The card names the releases. The harness tells the walker what task 9's "yesterday" is, in a line that `./m --task 9` prints. Design.
9. The mark sets `backup_every` to one minute on both volumes and leaves it so: the walk has no day to wait. Design.

**Not verified.**

- Everything on a machine: W0.0 to W0.6, the break on a node, `walk.sh` prepare, `target.sh`, `b --install`, and every Vikunja API call `fill.py` makes.
- Whether the server and Postgres start in the Sandbox class at all, the plan's first open point.
- Whether today's node stops the old instance before it finds an image missing. If it keeps the old one ready, the break will not show, and W0.3's break step will fail and say so.
- Where the application's front end keeps its sign-in token. `b.py signed-in` reads `localStorage` under `token`.
- `get --at` on a `volume_backup`, which hint 9.2 offers.
- Whether the headless Chromium uses the user's NSS store, and whether the code page's reload works in it.

## Build log: I

Slice I, a node that holds data, built on the laptop with no machine. Its steps I.1 to I.5 are written and were not run. No seed, protocol or release change: the seed check prints `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and the protocol check `sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`, as before.

### What was built

- **`scripts/first/install`.** `--data DISK` and `--data file:SIZE` (whole GiB, 1 to 1024, `file:8G` or `file:8GiB`), and `--adopt-volume NAME`, repeatable, passed to `lib/install.sh`. The disk is decided in two parts. `data_probe` reads the facts and writes nothing: the path a link leads to, whether it is a block device, devices on it and holders of it, mounts of it or of anything on it, swap, `blkid -p` (which reads both ends of the disk), the group `pvs` names, another physical volume of the group `nextgen`, an `O_EXCL` open that the kernel refuses while it is held, and the first and last mebibyte read. `data_verdict` is pure awk over those facts. It prints `empty`, `ours` (the disk holds the group `nextgen`), or `refuse:` and every reason it found, joined. In step 2, before anything changes, a refusal is a `missing` line that names what was found and the disk's name, and the name it leads to when it is a link. Install then ends with "nothing was changed", as for every missing need. lvm2 and restic come in step 3 and are recorded as `datapackage=`, apart from `package=`. For a file, the file is made by `fallocate` at `/var/lib/nextgen-data/volumes.img`, mode 600 in a folder of mode 700, and attached to a loop device. `nextgen-data.service` (oneshot, before the agent) attaches it at each boot and activates the group. The disk is then probed again, and only an `empty` verdict leads to the one write, `pvcreate -qq` and `vgcreate -qq nextgen`, never `--yes`. Install records `data=`, `vg=` and `datafile=`. When the binary and units are the bundle's and running, a change of group rewrites `NEXTGEN_VOLUME_GROUP` in `agent.env`, restarts only the agent, and waits up to 60 s for its `welcomed` line. Otherwise `lib/install.sh install` gets `--volume-group nextgen --backup`, plus any `--adopt-volume`. A later install with no `--data` keeps the group: the record's, else the agent's own setting. On a new store, install lists the labelled logical volumes it finds in the group and names `--adopt-volume` for each. `remove` and `remove --purge` say they keep the group, its logical volumes (counted), the file, and lvm2 and restic. `--purge` disables and removes `nextgen-data.service`. `--join` refuses `--data` and `--adopt-volume`. Sourced, the file defines its functions and returns before anything else, so the laptop can test the verdict. Its step 3 became a function, `aptadd KEY FOR PACKAGES`, called once for each list, with the same words as before for the cluster's own packages.
- **`internal/agent/volume/volume.go`.** The error for a node with no volume group now names the install command where it named the agent's flag: "this node has no place for volumes: on its machine, sudo ./nextgen/install --data DISK (an empty disk) or --data file:SIZE (a file on the system disk) gives it one". The error for a group that is named but not there is unchanged. No test or script reads either.
- **`scripts/home-trial/install.sh`.** Words only. The line printed when restic is missing names the bundle's `install --data`, and a comment says the bundle's install now passes the group.
- **`scripts/one-application.sh`, new.** One group for each slice; slice I's group is marked. I.0 runs on the laptop. I.1 to I.5 run on one machine, in the order I.1, I.3, I.2, I.5, a teardown, I.4, from `ONEAPP_I_SSH`, `ONEAPP_I_DISK` and `ONEAPP_SSH_CONFIG` (the environment or `experiments/local.env`). With none set, each prints SKIP by name and the script exits 0. Before it changes anything on the machine, the script refuses a machine marked live or with an installation, a machine that is not Ubuntu 24.04 on amd64, and a data disk that holds anything. I.3 fingerprints the first and last mebibyte of each disk itself, before and after each install (SHA-256 of `dd` reads), along with the install record and the agent's group setting.
- `scripts/first/bundle.sh` is unchanged: the data functions live in `install`, which the bundle already carries.

### Differences from the plan, and why

- **I.0, a laptop step the plan does not list.** Its PASS line is the builder's: "install's decision on a disk, from its facts alone, takes an empty disk and the node's own group and refuses each other kind by name". It runs on every run with no machine, and it is where the break was shown.
- **The safe side is wider than decision 4's four conditions.** A disk is also refused when it is swap, held by another device, held open by the kernel, smaller than 1 GiB, unreadable, when the group `nextgen` is on another disk, and when its first or last mebibyte holds any byte that is not zero. The last catches data no tool names, and refuses a disk that was wiped with `wipefs` alone, whose bytes remain; the words say so. A disk that holds the group `nextgen` is taken as it is, for I.5.
- **I.4 runs on the machine I.1 to I.5 used,** after the script removes the group from the data disk (`vgremove`, `pvremove`, `wipefs`). The step is the test's own, not install's, and it leaves the machine with one disk in use. This saves a second machine.
- **The break is shown at two levels.** On the laptop, I.0 is given a copy of install with the marked line taken out, and it fails on the ext4 facts. On the machine (`ONEAPP_BREAK=fscheck`, not run), I.3 is expected to fail on the ext4 disk because the words do not name the filesystem, and its bytes are expected to stay unchanged. Two more layers stand there: the first mebibyte of an ext4 disk is not zero, and `pvcreate -qq` answers no to wiping a signature. The plan's wording, "fails ... before anything is written, because the step compares the disk's bytes itself", holds for the bytes. What makes the step fail is the words.

### Results, with the commands

On the laptop (macOS), with `NEXTGEN` unset:

- `scripts/one-application.sh I`: `PASS I.0 ...`, 15 sets of facts decided as expected, `data_size` takes 8G, 8GiB and 1024G and refuses 0G 08G 8 8T abc G 1025G -1G; then SKIP I.1, I.3, I.2, I.5 and I.4, and exit 0.
- `ONEAPP_BREAK=fscheck scripts/one-application.sh I`: `FAIL in step "I.0 ...": facts [... fstype ext4; nonzero first; ]: data_verdict printed "refuse: its first mebibyte holds bytes that are not zero: data no tool here names", which lacks "a filesystem or another signature (ext4)"`. Even with the filesystem clause gone, the disk is refused, by the zero check. Restored: the break edits a copy, and the marked line stands in `scripts/first/install`.
- `gofmt -l cmd internal` prints nothing. `GOOS=linux go vet ./...` passes. `bash -n` passes on both install scripts. `shellcheck -S warning` passes on `scripts/first/install` and `scripts/one-application.sh`. `scripts/home-trial/install.sh` shows the warnings it had before.
- `scripts/precheck.sh scripts/one-application.sh`: build, vet, imports, stage1, stage1-symlink and one-application passed; `PRECHECK PASS`.

### How a machine for I.1 to I.5 is made

A fresh Ubuntu 24.04 amd64 with 2 CPUs, 2 GiB of memory, a 20 GiB system disk and an empty second disk of 8 GiB. It needs passwordless sudo, and the network for Ubuntu's archive, the gVisor release, busybox and `postgres:17.12-alpine3.25`. Then `ONEAPP_I_SSH=<host> ONEAPP_I_DISK=<the second disk, such as /dev/sdb> ONEAPP_SSH_CONFIG=<file> scripts/one-application.sh I`. The script reboots the machine once and leaves it installed with `--data file:4G`: delete the machine afterwards. The break: the same command with `ONEAPP_BREAK=fscheck`, on another fresh machine.

### Shortcuts

- The group's name is fixed, `nextgen`, as the plan's "not in this slice" asks. A node whose agent has another group set by hand keeps it, and `--data` is refused there.
- One group on one disk or one file. A second `--data` that names another disk is refused.
- The loop device for a file is attached with no direct I/O. Writes go through the page cache twice, once for the file and once for the loop device. Not measured.

### New: for the owner to overturn

- **Design.** The first and last mebibyte must be zero. A disk wiped by `wipefs` alone is refused, with words that say so.
- **Design.** The file lives at `/var/lib/nextgen-data/volumes.img`, outside `/var/lib/nextgen`, so `remove --purge` never reaches it. `--purge` removes its unit and keeps the file. A later `--data file:SIZE` attaches it again, at its own size, whatever SIZE says.
- **Design.** `remove --purge` keeps lvm2 and restic, recorded apart as `datapackage=`, with the group they serve.
- **Design.** A later install with no `--data` keeps the agent's group, the record's or one set by hand. Before, the bundle's install emptied it at each reinstall.
- **Design.** `--data` and `--adopt-volume` are for the cluster's own machine: `--join` refuses both. A second machine holds no data in this release.
- **Code.** `--adopt-volume` is passed by the bundle's install to `lib/install.sh`, and lasts until the next install, as there.
- **Code.** A change of group alone restarts only the agent, waiting up to 60 s for its `welcomed` line, and does not run `lib/install.sh`.
- **Code.** I.0 is a laptop step, I.4 runs on I.1's machine after a teardown, and the break is shown at the logic level on the laptop.

### For the documents

- **ADR 0006 (volume classes).** "A node holds Pinned volumes when its install is told where: an empty disk, or a file on the system disk. Install writes to a disk only when it holds nothing it can see: no partition table, no signature, no mount, no group, and zeros at both ends."
- **`docs/design.md`, the install path.** "`install --data` adds the place for volumes on a cluster that runs, and restarts only the agent; no remove takes the group or a volume."
- **`CONTEXT.md`.** No new term. "Pinned volume" may say where it lives on a node installed by the bundle.
- **The feature table.** "A node holds data: `install --data DISK` or `--data file:SIZE`, refused on a disk that holds anything; built, the laptop's step run, the machine's steps written and not run."

### Invariants

- Install writes to a data disk only after two checks that print `empty`, the second just before the write, and only with `pvcreate -qq` and `vgcreate -qq`, never `--yes`.
- No `remove` removes the volume group, a logical volume, or the file.
- A `--data` refused in step 2 changes nothing: no package, no record line, no unit, no setting. A refusal at the second check, only if the disk changed between the two, comes after the packages (and, for a file, the file and its unit) and writes nothing to the disk.

### Not verified

- **I.1 to I.5, and the break on a machine.** None was run.
- **That apply --wait prints the node's line.** The agent does not report a volume missing for a missing group. It retries every 2 s, and the execution fails with the volume's error. That this reaches `apply --wait`, or only `explain`, is read, not seen. I.1 falls back to `explain`.
- **That pg is started again once the agent has its group,** with no new apply, on the same instance.
- **That `blkid -p`, `lsblk`, `findmnt` and the `O_EXCL` open behave on a loop device as on a disk.** Inference.
- **The words of the four refusals I.3 does not make**: swap, a holder, too small and unreadable. Only I.0's facts show them.
- **Whether the scripts that install through the bundle change.** `second-join.sh`, `second-path.sh`, `first-join.sh`, `first/measure.sh`, `first/one-command.sh` and `first/score.py` pass no `--data`. For them, install's output changes only in its usage line, and its step 5 passes `--volume-group` only when the agent already had one. None was run.

## Build log: I on a machine

Slice I's steps I.1 to I.5 run on a test machine made for the run, as "How a machine for I.1 to I.5 is made" says: Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB system disk and an empty second disk of 8 GiB. All six steps pass on a fresh machine, and the break fails I.3 on a second fresh machine with the disk's bytes unchanged. Install and its data checks did not change; the run found three defects, all in the script's own steps, and they are fixed there. No seed, protocol or release change: the seed check prints `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and the protocol check `sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results, with the commands

From `experiments/first-build`, with `NEXTGEN` unset: `ONEAPP_I_SSH=<host> ONEAPP_I_DISK=/dev/sdb ONEAPP_SSH_CONFIG=<file> scripts/one-application.sh I`, on the third fresh machine of the run, 237 s in all:

- `PASS I.0 on the laptop: ...`, as before.
- `PASS I.1 on a machine installed with no --data, a declared volume leaves its workload not started with one line that names the install command which adds data`. Install with no `--data` took 15.6 s, 13.0 s of it packages. `apply --wait` itself ends with the line, exit 5: "the node said: no volume group: this node has no place for volumes: on its machine, sudo ./nextgen/install --data DISK (an empty disk) or --data file:SIZE (a file on the system disk) gives it one". The fallback to `explain` was not needed.
- `PASS I.3 a disk with a partition table, a filesystem, a mount or a volume group of another name is refused, named, and not written to: its first and last mebibyte are unchanged`. Six loop devices of 1 GiB: GPT, ext4, ext4 mounted read-only, the group `ngother`, a link to the ext4 device, and random bytes in the last 4 KiB. Each refused in step 2 with its reason named, "nothing was changed", and its first and last mebibyte the same before and after. The mounted one also gave "the kernel holds it open (Device or resource busy)". The install record, the agent's group setting and the data disk's two ends stayed the same.
- `PASS I.2 install --data DISK on that running cluster: the page is still served, the volume is made, and Postgres starts on it`. Install added restic alone, since the image has lvm2 already, made the group on `/dev/sdb` and restarted only the agent. The page was fetched every half second while install ran: 11 fetches, none failed. The page's instance stayed the same. Postgres became ready on its volume with no further apply, on the same instance, generation 2 to 3.
- `PASS I.5 remove --purge leaves the volume group and its volumes, and says so; a second install with the same --data serves the same data`. "kept: the volume group nextgen on /dev/sdb and its 1 logical volumes, and restic, which install added for it". The second install took the group as it was and named `adopt: home/pg-data`. Postgres printed "Skipping initialization", the marker was there, and the volume had its earlier identity.
- `PASS I.4 --data file:SIZE: the same as I.2 on a machine with one disk, and after a reboot Postgres is back on its data with no command`. The file is 4 GiB on `/dev/loop0`. After the reboot: Postgres ready, the marker there, `nextgen-data.service` active, the file attached.
- The break: `ONEAPP_BREAK=fscheck`, the same command, on a fresh machine. I.0 printed its two failures, on the two sets of ext4 facts, and the machine's steps ran on. I.1 passed. I.3 failed on the ext4 disk: `FAIL in step "I.3 ...": filesystem: install's words do not name "a filesystem or another signature (ext4)": missing data: /dev/loop1 holds something ...: its first mebibyte holds bytes that are not zero: data no tool here names; install exited 1; first and last mebibyte of /dev/loop1 4fab335c994034ad 30e14955ebf13522, then 4fab335c994034ad 30e14955ebf13522`. The disk was still refused, by the zero check, and its bytes did not change. Restored: the break edits copies only, and the marked line stands in `scripts/first/install`.
- `scripts/precheck.sh scripts/one-application.sh I`: `PRECHECK PASS`. `gofmt -l cmd internal` prints nothing. `shellcheck -S warning scripts/one-application.sh` passes.

### What the run changed, and why (only `scripts/one-application.sh`, slice I's block)

- **The root is fetched again after each install that follows `remove --purge` (I.5 and I.4).** The first run failed at I.4 with "the page does not answer". A new store has a new root, and the script still held the first one, so curl refused the page's certificate. I.5 now also fetches the page once, with the new root.
- **In I.4, the root is fetched after the page has converged, not just after install.** The second run failed at I.4 with "authority root". `nextgen authority root`, run at once after a fresh install, failed, and a few seconds later it worked. I.1 already fetched the root after the page converged.
- **I.3's loop devices are 1 GiB, sparse, not 64 MiB.** At 64 MiB, every disk in the first run was also refused as "smaller than 1 GiB". That reason would have hidden the loss of any other check. At 1 GiB, the least install takes, each disk is refused only for what it holds.
- **The break runs on to the machine.** Before, `ONEAPP_BREAK=fscheck` stopped at I.0 on the laptop, so the break on the machine could not run. I.0's failures are now printed and the machine's steps go on. A break run with no machine still ends in a FAIL. When I.3's words fail, the line now also gives the disk's two ends before and after.
- **I.2 notes Postgres' instance and generation before install `--data` and once ready.** This answers a point the first log listed as not verified.

### Found and not fixed (outside the slice's files, or not a defect)

- `nextgen authority root`, run at once after a fresh install, failed once and worked a few seconds later. Install's own last lines tell a person to run it. Its words were not kept.
- `data_probe` stops early when its caller has `set -e`, because `blkid` and `pvs` fail in a pipeline and `pipefail` is set. Install calls it inside `$( )`, where bash does not carry `-e`, so install is not affected. A probe cut short prints no size, and the verdict then refuses. It fails safe, but a script that sources install and calls `data_probe` directly sees a refusal for every disk.
- After the script's teardown (`vgremove`, `pvremove`, `wipefs`), the real data disk is refused by the zero check: its first mebibyte keeps LVM's old metadata. This is decision 4's "zeros at both ends", seen on a real disk.
- The Ubuntu cloud image ships lvm2, so install added restic alone. Install's path that adds lvm2 from the archive was not run on a machine.
- `remove --purge` prints "removed 8" after the typed name, with no subject. Not traced.

### Seen on the machine, for what the first log listed as not verified

- **I.1, the node's line.** It reaches `apply --wait`, both as "the node said:" and as the instance's last line, and `apply --wait` exits 5.
- **I.2, Postgres starts by itself once the agent has its group.** Yes: same instance, its generation one higher, no new apply.
- **The probe on the machine's disks.** `lsblk` lists the system disk's partitions as children, `findmnt` gives its mounts, `blkid -p` names the GPT and ext4, the `O_EXCL` open gives "Device or resource busy" on a mounted partition, the whole system disk and a mounted loop device, and the reads give the size. On the fresh 8 GiB disk install said "empty (8.0 GiB)" (I.2). After the teardown, the disk's `/dev/disk/by-id` link was followed to `/dev/sdb` and gave the same facts as `/dev/sdb`, both refused by the zero check. On loop devices it behaves the same: I.3 and I.4.

### New: for the owner to overturn

- **Code.** I.3's disks are 1 GiB, the least install takes, so that size alone never refuses one.
- **Code.** Under `ONEAPP_BREAK=fscheck`, I.0's failure is printed and the machine's steps still run. The run ends in a FAIL either way.

### Not verified

- One run of each step, on one machine size, one hypervisor and one kind of disk (a virtual SCSI disk). No NVMe, no USB disk, no disk with a real partition table from another system.
- The four refusals I.3 does not make, on a machine: swap, a holder, too small, unreadable. Only I.0's facts show them.
- A second `--data` naming another disk, `--data` on a node whose group was set by hand, and every order of flags past the two I.3 uses. These are left to the separate check.
- Install's path that adds lvm2 from the archive.
- The cost of the double page cache under a loop device.
- The separate check on I.3's claim has not been made.

## Build log: B

Slice B, backups pointed with one command, built at commit `9c80889` on the laptop with one fake node. No seed, kind, diagnosis or node protocol changed, no code was allocated, `release.Version` is unchanged, and no machine was used. The plan's B.1 to B.4 are written to run on two machines and were not run. On the laptop B.4 runs as the plan words it, and B.1f, B.2f and B.3f show what a fake node and a stand-in restic can.

### What was built

- **`internal/cli/backuptarget.go` (new).** Two commands, each run as root on the node, since the files they read and write are the install's own.
  - `nextgen backup target set --address URL --credential FILE [--ca FILE] [--no-check]`. In order:
    - The address must be `https` with a host and no user, query or fragment.
    - A host that is this machine is refused, exit 1, with nothing changed (B.4): `localhost` and names under it, this host's name, a loopback or unspecified address, or any address of a local interface, a name being resolved first.
    - The credential file must be a regular file, mode no wider than 0600, one line `USER:PASSWORD`. The authority file must hold PEM certificates.
    - `/etc/nextgen/server.env` must exist, or nothing is changed, and restic must be found as `backup push` finds it.
    - A `backup_target default` already declared at another address is refused.
    - Unless `--no-check`, the target is tried from this machine: one HTTPS `GET ADDRESS/store/config` under the authority with the credential. 200 or 404 is an answer; 401 and 403 are refused in words.
    - The secret `backup-target` in root is set from the file, its values never printed.
    - The changeset putting `backup_target default` is planned and its plan printed.
    - The store's own settings are written, then the changeset is applied.
    - It ends by saying where backups go, when the store's own runs, and the three things to keep off the machine.
  - The store's own settings are `/etc/nextgen/backup.cred` (0600, the credential's line), `/etc/nextgen/backup-ca.pem` (0644, when an authority is given), and in `/etc/nextgen/backup.env` the lines `NEXTGEN_BACKUP_REPO=ADDRESS/store`, `NEXTGEN_BACKUP_CREDENTIAL` and `NEXTGEN_BACKUP_CA`, every other line kept. Each file is written beside and renamed. The old `backup.env` is kept as `backup.env.before-backup-target` when it changes. These are the names `scripts/home-trial/backup-target.sh enable` writes, so an install that script set up and this command agree.
  - `nextgen backup list [--volume NAME] [--tenant T]`. It reads the target and each volume's repository from the cluster (`view volume`). It reads the credential, the authority, restic and the root key from the install's files: `NEXTGEN_BACKUP_CREDENTIAL`, `NEXTGEN_BACKUP_CA` and `NEXTGEN_RESTIC` in `backup.env`, and `NEXTGEN_SECRET_KEY` in `server.env`, each with the install's default. A volume's key is derived from the root key by tenant and name, as the agent derives it.
    - With `--volume` it prints `volume TENANT/NAME: N backups at the target, newest first`, then one line for each backup, `  ID  TIME  AGE old`: the full 64-digit identifier, the time in UTC as RFC 3339 to the second, and the age.
    - With no `--volume` it prints one line for the store's own repository and one for each volume of the tenant: `LABEL: N backups, the newest ID taken TIME, AGE old`.
    - A repository the target does not hold reads `no backups yet`. One that cannot be listed reads `could not be listed: ERROR`, and the command exits 1.
- **`cmd/nextgen/backuptarget.go` (new).** It wraps the `backup` mode from its own file. `backup target …`, and `backup list` with no `--repo` or `--repos`, go to the new commands. `backup list --repo …`, the command for when the cluster is gone, is unchanged. `main.go` is unchanged.
- **`scripts/one-application.sh`.** Group B in its own marked block; `ALL="X B"` and the header's list of groups.

### Differences from the plan, and why

- **The command does not run the store's backup.** B.2's words are "at its next run". The command writes the settings and says that `systemctl start nextgen-backup.service` runs it now. On a cluster that has run past two timer periods with no target, R0901 may open until that run, and it says so truly.
- **On the laptop B.1 to B.3 are B.1f to B.3f, with their own PASS words.** A fake node writes a backup of each volume to a folder, so "every volume has a backup at the target" is shown at a fake target. The store's own backup is shown by its unit's first line (`ExecCondition`) passing on the written `backup.env`, not by a run. `backup list` is shown against a stand-in restic that lists three backups out of order and records what it was handed. The plan's words print only from the machine steps.
- **B.3f declares the target again, at a loopback address, from the harness.** restic's wrapper opens one connection to the address before it runs restic, and the command refuses a loopback target (B.4). So the harness applies the declaration itself, to an address where it listens.

### Shortcuts

- B.4 knows this machine only. Another node of the same cluster as the target is not refused.
- The target is tried at `ADDRESS/store/config`, a path of restic's REST protocol. A server that answers there with a code other than 200, 404, 401 or 403 is refused as not answering.
- `backup list` lists every snapshot in a repository, whichever store wrote it.

### Pins

Unchanged. `nextgen debug seed --check` prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`, and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results

On the laptop (Darwin arm64), with one fake node at time scale 10 and `NEXTGEN` set to the built binary, `scripts/one-application.sh B`, a single run, printed:

```text
PASS B.4 a target on the cluster's own machine is refused in words that say why
PASS B.1f on a fake node and a fake target: backup target set printed its plan, the fake node wrote a backup of each volume to the target, and no value of the credential is in the command, its output, the store's folder or a log
PASS B.2f on a fake node: the store's own backup settings name the same target, and the store's backup unit would run on them, with no file edited by hand; run again, the command changed nothing
PASS B.3f on a fake node and a stand-in restic: backup list --volume NAME prints each backup's identifier and time, newest first, reading the target from the cluster and the credential, authority and root key from the install's folder; restic is handed none of them in an argument or its environment
SKIP B.1 backup target set on a node, with a real target: OA_NODE_SSH and OA_TARGET_SSH are not set (a node with data, and an empty machine for the target)
SKIP B.2 the store's own backup at the target at its next run: OA_NODE_SSH and OA_TARGET_SSH are not set (a node with data, and an empty machine for the target)
SKIP B.3 backup list --volume on a node: OA_NODE_SSH and OA_TARGET_SSH are not set (a node with data, and an empty machine for the target)
SKIP B.4 on a node: OA_NODE_SSH and OA_TARGET_SSH are not set (a node with data, and an empty machine for the target)
PASS one application: groups B
```

- **B.4** refused five addresses: loopback in IPv4 and IPv6, `localhost`, this host's name, and its address on the default route. After them there was no `backup_target`, no secret `backup-target`, and the install's folder was byte for byte as before.
- **B.1f.** The plan said the target backs up 2 volumes, and the fake target held one backup of each within the minute. The password, made at random for the run, was found by `grep` in no file of the store's folder, the server's output or the fake node's, and in no file of the install's folder but `backup.cred`.
- **B.3f.** `backup list --volume` printed:

```text
volume root/b-app/b-db: 3 backups at the target, newest first
  3333333333333333333333333333333333333333333333333333333333333333  2026-12-12T03:00:00Z  26h43m23s old
  2222222222222222222222222222222222222222222222222222222222222222  2026-12-12T02:00:00Z  27h43m23s old
  1111111111111111111111111111111111111111111111111111111111111111  2026-12-12T01:00:00Z  28h43m23s old
```

The stand-in recorded the repository's location by its SHA-256, which matched `rest:https://USER:PASSWORD@…/root.b-app.b-db`. It recorded a key of 64 hex digits, `RESTIC_CACERT` naming the install's authority file, and no password in its arguments or environment.

**The break.** In a copy of the tree, the call that writes the store's own settings was replaced by nothing. The copy was built to its own binary and the script run with `NEXTGEN` set to it. B.4 and B.1f passed. B.2f failed with the line the store's backup unit writes to the journal when it skips:

```text
FAIL in step "B.2f the store's own settings, read by the store's backup unit's first line": the store's backup unit would skip its run (exit 1): no backup made: no backup target is set in /etc/nextgen/backup.env (NEXTGEN_BACKUP_TARGET, a directory; NEXTGEN_BACKUP_REPO, a target off the machine). The store is on this machine only.
```

The tree itself was never changed. Rebuilt from it, the script passed again.

**The pre-check.** With `NEXTGEN` unset, `scripts/precheck.sh scripts/one-application.sh` passed build, vet, imports, `stage1`, `stage1-symlink` and `one-application` (X and B), and printed `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean.

### The steps written and not run

B.1 to B.4 on two machines run with `OA_NODE_SSH=… OA_TARGET_SSH=… scripts/one-application.sh B`, adding `OA_SSH_CONFIG` and `OA_TARGET_NAME` when needed.

- **The machines.** The node is installed from the bundle with data (slice I's `install --data`, or a volume group and restic as `scripts/lose-the-machine.sh` prepares them) and has no target declared. The target is an empty Ubuntu 24.04 amd64 machine, made by `scripts/home-trial/backup-target.sh target up`. Both give root through `sudo -n`.
- **Setup.** The steps copy the credential and the authority to a root-only folder on the node over ssh's input. They apply a tenant with two 64 MiB volumes and a workload that writes to both.
- **B.1** runs the command and waits up to 300 s for each volume's newest backup in `view volume`. It then looks for the password in every file under `/var/lib/nextgen` and `/etc/nextgen` but `backup.cred`, and in the journal since the command.
- **B.2** starts `nextgen-backup.service`, and needs `backup.last` good and the store's own line in `backup list`.
- **B.3** needs `backup list --volume` newest first, its newest the cluster's record of the newest.
- **B.4** tries `127.0.0.1` and the node's own address; the declared target must be unchanged.

### Limits

- Fake nodes, a fake target folder and a stand-in restic only; one run of each step.
- One target, named `default`. A second, or a move of the target to another address, is refused, not built.
- The command must run as root on the machine that holds `/etc/nextgen`. It cannot point a cluster's backups from another machine.
- The authority is printed whole in the plan, since it is a field of the declaration. It is public.

### New: for the owner to overturn

1. **Design.** The command writes the store's settings and leaves the store's backup to its next run, within the hour, naming the command that runs it now.
2. **Design.** A target already declared at another address is refused, as `backup-target.sh` refuses it. A move is not built.
3. **Code.** The target is tried from the node before anything changes; `--no-check` skips the try.
4. **Code.** There is no `--plan`. The plan is printed after the secret is set and before the files and the declaration change.
5. **Code.** The credential file must be mode 0600, as `backup push` requires.
6. **Code.** The secret's name and the files under `/etc/nextgen` are those of `backup-target.sh`, so the two stay compatible. The secret is written only when the target is new or `backup.cred` differs.
7. **Code.** `backup list` prints full identifiers, newest first, and with no `--volume` the store's own repository beside each volume of the tenant.
8. **Code.** A hidden `--etc DIR` names the install's folder, for the laptop's test.

### For the ADRs and `CONTEXT.md`

- [ADR 0006](../../../docs/adr/0006-volume-classes.md), consequences: "`nextgen backup target set` points a cluster's backups at storage with one command. It tries the target, sets the credential as a secret, declares the target and writes the store's own backup settings beside it. A target on the cluster's own machine is refused."
- `CONTEXT.md`: no new term.

### Invariants the steps prove

- The credential's value is in no command line, no output, no file of the store and no file of the install but `backup.cred` (B.1f; on a node B.1, with the journal).
- One command leaves the cluster's target and the store's own target at the same address (B.1f, B.2f).
- A target on this machine changes nothing (B.4).

### For the feature table

"Backups pointed with one command: `nextgen backup target set` tries the target, keeps the credential out of every command line and output, declares the target, writes the store's own backup settings, and refuses a target on the cluster's own machine; `nextgen backup list --volume` lists a volume's backups newest first; shown with a fake node."

### Not verified

- A real node and a real target: B.1 to B.4 are written and not run.
- The try against a real REST server (`GET …/store/config`), and its refusals of 401 and 403.
- A run of the store's own backup from settings this command wrote.
- `backup list` against real restic, and a repository written by another store.
- A host name that DNS resolves to an address of this machine, beyond this host's own name.

## Build log: U

Built on `6edcb4e`, release 12, node protocol 16. One builder, in its own worktree; nothing committed. No machine was used: U.1, U.2 and U.5 ran on the fake node; U.3 and U.4 are written and not run. No seed change, no protocol change, no diagnosis, no pin moved.

### What was built

- **The plan of an image change** (`internal/cli/write.go`, `imageLines`). Under a workload's `image` line, when it changes, two lines: `old digest sha256:...` and `new digest sha256:...`. A side named by tag reads `new digest none: by tag 1.37` (`latest` when the reference names no tag), and one more line follows: `by tag: nothing records which image ran; the node pulls what the tag names when an instance starts. Name the image NAME@sha256:... to fix it`.
- **The plan of a change of environment** (`envLines`). When either side holds more than one value, the field's line gives a count, `env (field 9): 3 values -> 3 values, 1 changed`, and each value added, removed or changed has its own line under it: `LOG_LEVEL: "info" -> "warn"`, `X added: "1"`, `Y removed: was "2"`. With one value at most on each side the line is as before, which is that value's line already; `scripts/stage5.sh:579` and `:628` read it.
- **`view workload`** (`internal/cli/nodes.go`): an `image` line after `ready`, the digest the node reported for the instance's generation, with the generation and the execution's state: `image     sha256:... (generation 1, running)`, or `none reported yet`. Only when an instance exists.
- **`apply --wait` on a change** (`internal/cli/applywait.go`). The plan printed before the commit also gives the workloads whose change has an effect of replace or restart. For those the wait counts a start only from a report of an instance placed after the commit, by its placement's index, so the clock of ready_within runs for the generation the change placed and not for the one that ran when it was written. A line says when that is: `workload up: generation 2, placed by this change, started; up to ready_within (1m0s) and the settle time (1s) from now`. The outcome the wait ends on was already the change's own, by changeset and revision: what changed is the deadline and the line. U.5's one run shows the case: the wait's first read after the commit saw generation 1 running and ready, which the earlier rule would have counted as the start.
- **The node's order** (`internal/agent/agent/exe.go`, `agent.go`, and a new file, `handover.go`). When a new generation of an instance arrives while its execution runs and has not been asked to stop, the agent makes the new execution beside it as the instance's next (`Agent.next`, `exe.pending`) and leaves the running one alone. The next one prepares: its secrets and files are checked, its files' contents fetched, its image pulled and unpacked, and its user checked not to be root. None of that needs anything the running one holds. Then it takes over: it becomes the current execution, asks the running one to stop, and waits for it to end. Only then does it make the volumes, the namespace, the cgroup and the sandbox, and start. From the stop on, the order is as before: one instance at a time, the old one stopped cleanly first, so a Pinned volume still has one writer. A preparation that fails takes over too: the running one is stopped, and the failure is reported once it has ended (U.4, below). The agent's log says which: `prepared ID, its image pulled and unpacked, while OLD ran: stopping OLD`, or `not prepared ID while OLD ran: stopping OLD; the reason is reported once it has ended`. A new instance, a restart after an end, and a new generation that arrives while the current one is already stopping start as before.
  - **What each side sees.** The report carries one execution for each instance, so while the next one prepares the report shows it, at the new generation, `pulling`, as when the old one was stopped first. The gateway's readiness, the node's rules, the path and the volumes go on with the running execution until the hand-over, so a route keeps answering through the pull and the unpack.
  - **Other cases.** The set leaves the instance out while its next prepares (a hold, a retirement): both are stopped, and the instance is reported stopped only once the running one has ended. A newer generation arrives while one prepares: the preparing one is stopped and a new next is made. The live fields of the generation preparing (ready_within, calls, outside, callers) go to both. The agent stopping stops the next one too.
  - **Fixed on the way.** An execution told to stop while it waited for the generation before it reported itself stopped at once, while that generation could still be running. It now waits for every earlier generation, then ends stopped.
- **`internal/agent/agent/handover_test.go`**: one unit test of the order, with a fake puller and a fake old instance, in three cases: pulled, the pull fails, told to stop. Each checks the order of the steps.
- **`scripts/one-application.sh`**, new: the harness (a server and a fake node) and slice U's steps in one marked block. Machine b is the variable `ONEAPP_B_SSH`, from the environment or `experiments/local.env`.

`internal/agent/image` is in the table and did not change: the cache's pull and its unpack were already two calls.

### Results

From `experiments/first-build`, on the laptop, NEXTGEN unset, the temporary folder a scratch folder, one run of each:

- `bash scripts/one-application.sh`: exit 0. The lines, word for word:
  - `PASS U.1 the plan of an image change prints the old and the new digest, and for a tag says nothing records which image ran`
  - `PASS U.2 view workload prints the digest that runs`
  - `PASS U.5 apply --wait on a change waits for the new revision and ends converged`
  - `SKIP U.3 on a real node, the old instance answers until the new image is unpacked: ONEAPP_B_SSH is not set: no machine b`
  - `SKIP U.4 an image that cannot be pulled, on a real node: ONEAPP_B_SSH is not set: no machine b`
  - and above U.1's line: `the plan of one changed environment value prints that value's line, and not the map`.
- `go test -count=1 -run TestPrepareThenReplace ./internal/agent/agent/`: ok.
- `gofmt -l cmd internal`: nothing. `GOOS=linux go vet ./...`: clean.
- `bash scripts/precheck.sh scripts/one-application.sh`: `PRECHECK PASS (logs removed)`, the slice's script in 47 s.
- `nextgen debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. `nextgen debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.
- `scripts/stage2.sh`: PASS. `scripts/files.sh` with no machine: exit 0, 24 PASS lines, the real steps skipped. `scripts/hold.sh`: "8 of 8 passed".
- `scripts/first-apply.sh`: 8.1 to 8.4 pass; 8.5 fails on its check that no other script passes `--wait`, which names `scripts/second-join.sh`, `scripts/second-path.sh` and `scripts/one-application.sh`. The first two fail it at `6edcb4e` already ("Found wrong in the plan"). A copy with those three lines of 8.5 left out, run from a scratch folder against this tree, passed 8.1 to 8.6.

### The break

One, on the laptop: the order inside `prepareThenReplace` swapped, the hand-over before the preparation, which is the node's order before this slice. `TestPrepareThenReplace` failed in all three cases, for example `got ["stop old" "pull after the old one was asked to stop" "old ended" "unpack after the old one was asked to stop" "returned"]`. Restored, it passes. On a node the same break fails U.3 first: with the start held after the pull, the page does not answer, since the old instance was stopped before the pull ("while the new image was held between its pull and its unpack, the page did not answer with the old image every time"); and U.4: "during the failed pull the page did not answer with the running image every time". Not run.

### Written, not run: U.3 and U.4

`ONEAPP_B_SSH=HOST [ONEAPP_SSH_CONFIG=FILE] [ONEAPP_U_BEFORE=COMMIT] scripts/one-application.sh`. The machine needs root or passwordless sudo, runsc, lvm2, skopeo, curl, openssl and setpriv, outbound HTTPS to Docker Hub or mirror.gcr.io, no nextgen server, agent or gateway running, and no `/etc/nextgen/live`. The script builds this tree's Linux binary and the one of the commit before the slice (`6edcb4e` by default) from `git archive`, copies both and itself to `/var/tmp/nextgen-oneapp-u`, and runs there as root with its own server, agent and gateway, a volume group on a loop device, and the gateway as nobody on loopback with a test certificate, as `scripts/hold.sh` and `scripts/files.sh` do. A workload with a Pinned volume serves the first line `busybox` prints, which names its version, through a route; a probe fetches it every 0.2 s. Its image changes from busybox 1.36, in the run's cache by tag, to busybox 1.37 by its index's digest, which the agent pulls from mirror.gcr.io.

- **U.3**, this tree's binary, with the start held 3 s between the new image's pull and its unpack by the test hook: the agent's log says it prepared the new generation before the old one ended; the page never failed before that line; it answered with the old image at least five times in the 3 s held; no answer of the old image came after one of the new. Then the same change on a store of its own with the commit's binary, without the hold, and the time the page did not answer is printed for each.
- **U.4**, after U.3 on this tree's binary: the image changed to a digest the registry does not have, with `--wait`. It must end 5 with R0101 for that image, R0101 open, the agent's log line that the generation was not prepared, and the page answering with the running image on every fetch until that line. It is built otherwise than the plan's line (below), and says so under its PASS line.

### Differences from the plan, and why

1. **U.4 is not what its line says. Stop and ask.** The plan: an image that cannot be pulled leaves the old instance answering, with R0101 open. As built, the old instance answers through the whole failed pull and is then stopped, and R0101 opens after. Keeping it running with R0101 open needs the control plane, not the node. R0101 opens only on an end that carries the pull's error. After an end the instance goes to backoff, and backoff drops it from the node's set (`view.Assignments` keeps only instances `placed`), which stops anything still running there; a hold counts an instance in backoff as nothing running and holds it at once; and the report carries one execution for each instance, so a node cannot say both that the old one runs and that the new one failed. It needs either two executions of one instance in a report, which is a protocol change, or a capability by which a node says it pulls first, with the controllers keeping an instance whose pull failed in the node's set, and holds and retirement counting it as running. Neither is in this slice's files, and decision 11 keeps the seed and the protocol. A failed preparation is reported only once the old one has ended, because the control plane counts the end of the newest generation as nothing running: a hold or a retirement acting on that end while the old one still ran would break the one writer of a Pinned volume.
2. **`internal/agent/agent/agent.go`** is held beyond the table: the agent decides a replacement in its `assign`. `handover.go` and its test are new files in the package the table names.
3. **Every replacement of a running instance prepares first,** not only a change of image: a change of environment, a restart the control plane decides, a changed file. The order is the same for each; an image already in the cache is a cache hit.
4. **The wait's new line is printed only for a change's new generation,** not for a new workload, whose output stays as it was.
5. **One value on each side keeps the old environment line,** which already shows the value and which stage 5 reads.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design). A new generation of a running instance prepares beside it, and the old one is stopped only once the new one's image is pulled and unpacked,** for every replacement, as decision 9 says for an image. Cost: two unpacked images on the node's disk during a change, three if a newer generation arrives while one prepares.
2. **New: for the owner to overturn (design). A preparation that fails still stops the old instance, and the failure is reported after it has ended** (difference 1).
3. **New: for the owner to overturn (code). While the next generation prepares, the report shows it, `pulling`, in place of the running one;** `view workload` then shows the new generation's state, and its `image` line `none reported yet`, while the route still answers from the old one.
4. **New: for the owner to overturn (code). An execution told to stop while an earlier generation of its instance runs waits for that generation before it ends** (fixed on the way, above).
5. **New: for the owner to overturn (code). The plan's environment lines:** a count, then one line for each value added, removed or changed, only when a side holds more than one value.
6. **New: for the owner to overturn (code). The plan's image lines** say `none: by tag T` for a side with no digest, and the cost line names the fix.
7. **New: for the owner to overturn (code). `view workload` prints the image line only when an instance exists,** with the generation and the state of the execution the digest came from.
8. **New: for the owner to overturn (code). The wait follows the new generation for a change whose effect is replace or restart,** read from the plan it prints first; a change committed without that plan (`apply --no-wait`, or a plan that failed) waits as before.
9. **New: for the owner to overturn (code). U.3's figures are taken through the gateway on loopback, a fetch every 0.2 s,** and the run of this tree holds the start 3 s after the pull to stand for a slow pull; the figure before the slice comes from a run without the hold.
10. **New: for the owner to overturn (code). Machine b is `ONEAPP_B_SSH`,** and the commit before the slice is `ONEAPP_U_BEFORE`, `6edcb4e` by default.

### For the documents

- **`docs/design.md`**, where an instance's new generation is started: "On a new generation of an instance that runs, the node pulls and unpacks the new image first and stops the old instance only then; from the stop on, one instance runs at a time, so a Pinned volume keeps one writer. A pull that fails stops the old instance once it has failed, and R0101 opens when it has ended. Cost: disk for two unpacked images during a change."
- **ADR 0006** (volume classes), consequences: "A change of a workload with a Pinned volume is down from the old instance's stop to the new one's start: the pull and the unpack happen before the stop."
- **`CONTEXT.md`**, Placement generation: "A new generation of a running instance pulls and unpacks its image before the previous one is asked to stop." No new term.

### Invariants the steps show

- U.1 and U.2: the plan's digests are the references' own, and the digest view prints is the one the node reported for the instance's current generation (on the fake node, the SHA-256 of the reference it ran).
- U.5: the start the wait counts is of a generation placed after the commit, and the wait ends converged on the change's own changeset at that generation.
- The unit test: the whole preparation comes before the old instance is asked to stop, and the step returns only once every earlier generation has ended, in each of the three cases.
- U.3, when it runs: between the new image's pull and the old instance's stop the old instance answers; every answer of the old image precedes every answer of the new (one writer at a time).
- U.4, when it runs: during a pull that fails the old instance answers; apply --wait ends 5 with R0101 open.

### The feature-table sentence

"An upgrade says what it is: the plan prints the old and new digests (and what a tag costs), view the digest that runs, apply --wait follows the generation the change placed; the node pulls and unpacks the new image before it stops the old instance, shown on the fake node and by a unit test of the order, with the real node's steps written and not run."

### Found wrong in the plan

- **The break's sentence names U.4;** on a node U.3 fails first, and U.4 also.
- **U.4's line needs the control plane** (difference 1).
- **`scripts/first-apply.sh` 8.5 already fails at `6edcb4e`:** its check that no other script passes `--wait` finds `scripts/second-join.sh:295` and `scripts/second-path.sh:622`. U.4 and U.5's own PASS lines contain the words "apply --wait", and the steps pass the flag, so `scripts/one-application.sh` is a third. The check is not this slice's file; it needs the supervisor's word: a list of the scripts allowed to wait, or the check dropped.
- Row 6 of "What each task takes today" infers that the application is down for the pull and stays down if the pull fails. Reading `exe.go` at `6edcb4e` confirms it: the old execution was asked to stop as soon as the new generation arrived, before any pull.

### Not verified

- **Anything on a real node.** U.3 and U.4 have never run; whether the route keeps answering through the pull (by reading, the gateway's readiness and the rules come from the running execution until the hand-over); whether the agent pulls an image while a sandbox of the same instance runs with no other effect; the disk two unpacked images take.
- **The agent's `assign`** is not covered by a test: the unit test covers only the order inside `prepareThenReplace`, not the lock, the reports, a newer generation arriving during a preparation, the instance left out of the set while one prepares, or a real pull. The laptop's test does not cover the claim on its own; U.3 does.
- **An agent restarted during a preparation.** By reading, the preparing execution's record is found at adoption still preparing and is cleaned, its directory removed; the running one is adopted; the next set makes the next generation again.
- **The control plane's reading of a report at the new generation, `pulling`, while the old instance still runs on the node.** By reading it is what it was sent before the slice, at the same moment.
- **U.5's case against the earlier rule** shows only when the wait's first read sees the old generation, which this run did; it is not forced.

## Build log: U on a machine

Slice U's machine steps, U.3 and U.4, run on one test machine made for the run: Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB disk. It was given runsc at the gVisor release pinned in `scripts/stage4-vm.sh` (20261130.0, from the release's archive, checked against its SHA-512) and skopeo, umoci and bzip2 from the distribution, as `scripts/stage4-vm.sh setup` installs them. lvm2, nftables, curl, openssl and setpriv were in the image already. Both steps pass. The run found one defect in the slice's own files, in `exe.go`, and it is fixed. U.3 gains one check: from the agent's log, the old instance has ended before the new one starts on the volume. The break the plan names, the old order put back, fails U.3 on the machine. No seed, protocol or release change: the seed check prints `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and the protocol check `sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results, with the commands

From `experiments/first-build`, with `NEXTGEN` unset and the temporary folder a scratch folder: `ONEAPP_B_SSH=<host> ONEAPP_SSH_CONFIG=<file> ONEAPP_U_BEFORE=<the commit this tree's change applies to> bash scripts/one-application.sh U`, exit 0. The lines, word for word:

- `PASS U.1 ...`, `PASS U.2 ...` and `PASS U.5 ...` on the fake node, as before.
- U.3, this tree's binary: "the agent pulled the new image (sha256:66a6306d...) 2664 ms after the apply; its start was held 3 s before the unpack"; "the page answered with the old image 14 times in the 3 s the start was held after the pull, and failed only after the agent's line that it had prepared"; "the agent's log: prepared ID-0000000002 (line 9), stopped ID-0000000001 (line 10), started ID-0000000002 (line 11): one writer of the volume at a time".
- U.3, the seconds the page did not answer, fetched every 0.2 s through the gateway:
  - `this tree:                 it did not answer for 1.7 s (7 of 52 fetches failed)`
  - `commit 218bb2207c7d, before the slice: it did not answer for 4.9 s (22 of 38 fetches failed)`
  - `PASS U.3 on a real node, during an image change of a workload with a volume, the old instance answers until the new image is unpacked; the seconds it did not answer are printed, beside the same change before this slice`
- U.4: `apply --wait` ended 5 with `error[R0101] app: image mirror.gcr.io/library/busybox@sha256:7e02... cannot be pulled`, the node's words "manifest unknown", R0101 open. "the running instance answered 3 times during the failed pull, and was stopped after it: it did not answer from its first failure to the end (2 of 10 fetches failed)". Then `PASS U.4 an image that cannot be pulled leaves the old instance answering, with R0101 open and apply --wait ending 5`, and under it `(built otherwise than the plan's line: the old instance answers until the pull has failed and is stopped then, with R0101 open)`. The pull failed fast (skopeo read no manifest), so the old instance answered only about a second of it.
- A first run of the machine's half alone, before the fix below and before the new check, gave the same two figures: 1.7 s and 4.9 s.
- The figure before the slice is 4.9 s with no hold: the new image's pull from the registry, about 2.7 s here, plus the stop and the start. This tree's 1.7 s is the stop and the start alone. A larger image or a slower registry widens the gap before the slice and not this tree's.
- The break the plan names, on the machine: the order inside `prepareThenReplace` put back (the hand-over, the wait, then the preparation), built and run as U.3's binary. U.3 failed: `FAIL in step "U.3 the change, with the binary of after": while the new image was held between its pull and its unpack, the page did not answer with the old image every time (-1)`, the page down 7.9 s (36 of 52 fetches). Restored.
- The new check broken once, on the machine: the wait for the earlier generations left out of `prepareThenReplace`. U.3 failed: `the agent's log does not say ID-0000000001 ended before ID-0000000002 started`, the log reading prepared 2, started 2, stopped 1: two instances on the volume at once. Every other check of U.3 passed in that run, the page down 1.7 s: without the new check U.3 does not see a second writer. Restored.
- On the laptop, once each after the change: `go test -count=1 ./internal/agent/agent/`: ok. `scripts/stage2.sh`: PASS. `scripts/hold.sh`: "8 of 8 passed". `scripts/files.sh` with no machine: exit 0, 24 PASS lines, the real steps skipped. `scripts/precheck.sh scripts/one-application.sh U`, with no machine: `PRECHECK PASS (logs removed)`, the slice's script in 46 s. `gofmt -l cmd internal`: nothing. `GOOS=linux go vet` of the agent and the client: clean. `shellcheck -S warning` of the two scripts: clean.

### What the run changed, and why

- **`internal/agent/agent/exe.go`: a generation told to stop while it waits for the one it replaces now starts nothing.** Seen on the machine: generation 7 had prepared and taken over from 6, which ignored SIGTERM for its 3 s stop_grace; generation 8 was applied meanwhile. The agent's log read `stopped ...06`, `started ...07`, `stopped ...07`, `started ...08`. Generation 7 started on the volume after the control plane had replaced it, and wrote a line to it. The check that it had been told to stop was made only at the hand-over, not after the wait. Before the slice, an execution told to stop while it waited ended stopped and started nothing (`run`). Now, after `prepareThenReplace` returns, an execution found told to stop ends stopped with nothing made, and logs `stopped ID after the generation it replaces ended, before it started`. The same script after the fix: `stopped ...07 after the generation it replaces ended, before it started`, then `started ...08`, and one start fewer on the volume. By reading, the same fault was there when the set leaves the instance out (a hold, a retirement) while a generation that took over waits. Then it would have started on the volume of a held workload after the old one ended. Not run.
- **`scripts/one-application.d/upgrade.sh`, U.3: the agent's log must show the old instance's `stopped` line before the new one's `started` line.** This is decision 9's one writer of a Pinned volume, read from the agent: `stopped` is logged after the container is deleted, and `started` after the sandbox's supervisor starts. The second break above is why: without it, U.3 passed with two instances on the volume. The script's header names the two log lines it now reads.

### Seen on the machine, for what the first log listed as not verified

These were seen once each, with a scratch script built from U.3's own functions on the same machine: one server, agent and gateway, the same Pinned volume and route, this tree's binary. The script is not in the tree.

- **The route answers through the pull and the unpack.** Yes, in U.3: the gateway's readiness and the node's rules stayed with the running execution until the hand-over.
- **A pull and an unpack beside a running sandbox of the same instance.** Nothing else was seen in the agent's log. The running instance's page did not change until the hand-over.
- **The disk during a change.** Sampled every 0.1 s: at most two unpacked bundles at once, 8.6 MiB for busybox (about 4.3 MiB each), in 4 of 102 samples. That is from the new unpack to the old one's clean-up, under half a second here. The image cache grew from 2.1 to 4.2 MiB by the new image, as before the slice. The cost is one more unpacked image while the old one stops; for busybox it is nothing.
- **The agent killed while a generation prepares.** The new generation's record read `preparing`, held after its pull, when the agent got SIGKILL. With no agent, the page still answered from the running instance. After the restart: `took back 1 running, 0 exited, 0 dropped, 0 orphans removed`. The preparing record was cleaned, the same generation prepared again and took over, and the page failed no fetch before the hand-over (then 1.6 s). No skopeo or umoci was left running; the kill came during the hook's hold, not during a pull.
- **A newer generation while one prepares (held after its pull).** The preparing one was stopped, `stopped ...04 before it took over from the generation it replaces`, and the newer one prepared, took over and started. But the newer one waits for every earlier generation, so the instance was down from its hand-over until the held one ended: 7.7 s, with the hold released 6 s after the newer apply. Found, not fixed (below).
- **A newer generation after the next one took over.** The defect fixed above.
- **One writer of a Pinned volume across the hand-over.** In every change: `prepared NEW ... stopping OLD`, then `stopped OLD`, then `started NEW`. The volume's file of start times has one line per started generation. U.3 now checks it.
- **The control plane's reading of a report at the new generation, `pulling`, while the old instance runs.** `apply --wait` printed `generation 3, placed: pulling` and then the diagnosis. Nothing else was looked at.

### Found and not fixed

- **A newer generation waits for the pull of the one it replaced.** While generation N prepares, N+1 arrives. N+1 prepares and takes over, stopping the running one, and then waits for N's pull and unpack to end, which a stop does not interrupt. The instance is down meanwhile. This is not worse than before the slice: then the instance went down when N arrived. Smallest reproduction: U.3's set-up, the hold on N's image, apply N, then apply N+1 with an image already in the cache and no hold, and release the hold some seconds later. The page is down from N+1's hand-over until the hold ends. A fix would leave out of the wait a generation that was stopped before it took over: it made nothing that the instance holds. It changes the wait the slice chose for every earlier generation, so it is left to the owner.
- **U.4's gap line says "it did not answer from its first failure to the end".** That is the built behavior, since the old instance is stopped after the failed pull. The line is correct, but it reads like a failure.
- **The script's default commit before the slice is `6edcb4e`.** This run named the commit this tree's change applies to. Between the two, the agent changed in one line of `internal/agent/volume/volume.go`.

### New: for the owner to overturn

- **Code.** A generation told to stop while it waits for the generation it replaces ends stopped and starts nothing, with the log line `stopped ID after the generation it replaces ended, before it started`.
- **Code.** U.3 fails unless the agent's log has the old instance's `stopped` line before the new one's `started` line.
- **Code.** This run compared against the commit this tree's change applies to, named by `ONEAPP_U_BEFORE`, not the script's default.

### For the documents

- **`docs/design.md`**, beside the build log U's sentence: "A generation told to stop while it waits for the one it replaces starts nothing."
- No new term.

### Invariants the steps show on a real node

- U.3: between the new image's pull and the old instance's stop, the old instance answers; the old instance has ended before the new one starts on the volume; every answer of the old image precedes every answer of the new.
- U.4: during a pull that fails the old instance answers; apply --wait ends 5 with R0101 open.
- Fixed: a generation replaced before it started never starts.

### The feature-table sentence

"An upgrade says what it is: the plan prints the old and new digests (and what a tag costs), view the digest that runs, apply --wait follows the generation the change placed; on a real node the new image is pulled and unpacked while the old instance answers, and a Pinned volume keeps one writer: 1.7 s not answering for a change of busybox, against 4.9 s before."

### Not verified

- One run of each step and each extra look, on one machine size and one network, with busybox (about 4 MiB). A large image's disk cost and a slow real pull were not run: the 3 s hold stands for the slow pull.
- The agent killed during a running skopeo or umoci. The kill came during the hook's hold.
- The extra looks come from a scratch script, not the tracked one. Only the one writer is in U.3.
- One writer is read from the agent's log order and the volume's start lines, not from the kernel: no check of what had the volume open at the moment of the start.
- A report of `pulling` for longer than the progress deadline while the old instance answers.
- The fix's hold case (the set leaves the instance out while a generation that took over waits): by reading only.
- The separate check of the slice's one-writer claim has not been made.

## Build log: W0.0 and W0.1 on machines

W0.0 and W0.1 run on two test machines made for the run, as "What the run on machines needs" in "Build log: W0" says: N, Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB system disk and an empty second disk of 8 GiB; D, the same with no second disk. Both pass, and so does a new step, W0.1n, which shows the browser enforcing the root's name constraint. The application starts in the Sandbox class with the harness's declaration as it stood: nothing in `examples/tasks` changed. The run found five defects, all in the harness's own files, and they are fixed there. Nothing in the product changed. The seed check prints `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and the protocol check `sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results, with the commands

From `experiments/first-build`, with `NEXTGEN` unset: `ONEAPP_N_SSH="ssh -F <config> <N>" ONEAPP_D_SSH="ssh -F <config> <D>" scripts/one-application.sh W0`. The passing run took 115 s on N made clean and D reset to before W0.1. Its lines:

- `PASS W0.0 the application starts in the Sandbox class from the harness's own declaration: ...`, word for word. What it printed:
  - both workloads in the seed's one isolation class, `sandbox`, and two `runsc-sandbox` processes on N;
  - Postgres as 70:70 and the server as 1000:1000, as declared;
  - a task written through the API from the node, read back after a restart of both: Postgres' generation 1 to 2, the server's 3 to 5;
  - times: the bundle built in 27.6 s and copied in 3.9 s; install 9.6 s; `install --data` 1.4 s; from the apply, Postgres ready in 19.4 s and the server in 28.4 s, each with its image's first pull;
  - `apply --wait` exited 5; three exits with a code that was not 0;
  - `free -m` on N with the application up: 1,902 MiB in all, 519 used, 120 free, 1,382 available, no swap.
- `PASS W0.1 a headless browser on the device loads the private page by its name over HTTPS with no certificate warning, ...`, word for word. The code page loaded itself again and went on to `https://tasks.home.internal/login`, titled "Login | Vikunja", 4 s after the admit. The trace and the list of what the browser did that curl did not are printed.
- `PASS W0.1n the device's browser refuses a certificate the cluster's root signed for a name outside its domain, and loads one it signed for a name inside it`. `outside.example.com` was refused with `ERR_CERT_INVALID`. `inside.home.internal`, signed by the same root through the same test hook and served by the same kind of listener, loaded with 200. On N, `openssl verify` gives the outside certificate "permitted subtree violation".
- The break of W0.1n, `ONEAPP_BREAK=nc`, the same command on N made clean again: the outside listener's certificate is signed for `nc-break.home.internal`, and `FAIL W0.1n outside.example.com was refused for another reason than the constraint: ERR_CERT_COMMON_NAME_INVALID`. W0.0 and W0.1 still passed. The break changes only what the harness signs, and an unset variable restores it.
- The root's trust came from the NSS store. With the root deleted from `~/.pki/nssdb` and the browser started again, the sign-in host gave `ERR_CERT_AUTHORITY_INVALID`. The application's page gave `ERR_FAILED`, not a certificate error (see "Seen on the machines").
- `scripts/precheck.sh scripts/one-application.sh W0`: `PRECHECK PASS`. `gofmt -l cmd internal` prints nothing. `shellcheck -S warning scripts/one-application.d/walk.sh` passes.

### What the run changed, and why

- **`scripts/one-application.d/walk.sh`, W0.0.**
  - The node gets its data with `install --data /dev/DISK` on the running cluster. Before, W0.0 ran apt, pvcreate and the inner install script.
  - **The restart is judged by the generation, not the instance's identifier.** The first run failed "not both restarted": a change whose effect is restart keeps the instance and raises its generation. The wait also waits for the generation to move on, not only for ready, which an old generation could still report.
  - **It now prints** each part's time, `apply --wait`'s exit, the count of exits with a code that is not 0 in the agent's journal since the install, `free -m` on N, the isolation field of both workloads, and how many `runsc-sandbox` processes run. The count of sandboxes first came out at 3: `pgrep -f` counted the remote shell whose command line held the pattern.
- **`scripts/one-application.d/walk.sh`, W0.1 and the new W0.1n.**
  - W0.1 times the browser's install.
  - W0.1n is new, as above. Two faults were found in its own first runs and fixed. `authority test-sign` needs the server's `--secret-key`, which W0.1n reads from `/etc/nextgen/server.env`. The gateway's address was read in another function, and `set -u` ended W0.1n with an empty line.
  - The openssl listeners are stopped by their recorded process numbers. A `pkill -f` would match the shell that runs it, whose command line holds the same words.
  - `ONEAPP_KEEP=DIR` keeps the run's own files: the install's output, the traces, the facts.
- **`scripts/oneapp/b.py`, `wait-at`.** The second run failed W0.1 with "the page did not go on by itself". The gateway's journal showed that the page had in fact moved on, 4 s after the admit. Playwright's sync API takes in a page's events only inside its own calls, and `wait-at` polled `page.url` in a `time.sleep` loop, so it read a stale address. It now waits inside `page.wait_for_url`. Fixed, the page moved on in 4 s and 5 s in two runs.
- **`scripts/oneapp/walk.sh`, prepare.** It refused a machine that has `lvm` as not clean. The Ubuntu cloud image ships lvm2, so it would have refused every clean N. It now looks for a volume group instead. With that change, prepare passed on two clean machines (below).
- **`scripts/oneapp/hints/2.md`.** The old 2.1 to 2.4 (apt, pvcreate, the inner install) are now 2.1 and 2.2: the disk, then `sudo ./nextgen/install --data /dev/DISK` on the running cluster. They are written from slice I's steps and W0.0. The rest are renumbered, 2.5 to 2.10 now 2.3 to 2.8. Task 2 now has 8 hints, not 10.

### The answers W0.0 and W0.1 were for

1. **The application in the Sandbox class.** It starts in the Sandbox class with the declaration as W0's builder wrote it. The plan's unknowns came out as follows:
   - The server runs as 1000:1000 and Postgres as 70:70.
   - The server listens on `::`. It started with a writable root and its files volume.
   - `ready_within: "60s"` was enough. Postgres was ready in about 19 s and the server in about 28 s, each with its first pull.
   - **What nobody had planned:** the server starts before its database answers. It exits 1 ("Could not connect to db"), the node starts it again after its backoff, and it is ready about 10 s after Postgres. Nothing in a declaration orders two workloads' starts, so the declaration cannot say what the compose example's `depends_on` says. The cost: `apply --wait` ends at the server's first R0102 with "not converged" and exit 5, while the application becomes ready by itself seconds later.
   - A task written through the API survived a restart of both workloads, which took them together. The server exited once more while its database was restarting.
2. **The browser on D.**
   - Chromium (Playwright 1.49.1's build, headless) trusts a root added to the user's NSS store with certutil, from libnss3-tools. Removed from the store, the same root gives `ERR_CERT_AUTHORITY_INVALID`.
   - The page loads by its name with no certificate error.
   - **The browser enforces the root's name constraint** (W0.1n): a certificate for `outside.example.com` signed by the same root is refused with `ERR_CERT_INVALID`, and one for `inside.home.internal` loads. Chromium's code says invalid; it does not say the name constraint. openssl names the constraint. That the outside certificate differs from the inside one only by its name is from the test hook's code, which signs both the same way.
   - The sign-in goes on by itself. The code page's refresh reloaded it 4 s after the admit, the gateway logged "admitted at the sign-in host" and "signed in", and the browser was sent on to the application's login page.
   - **What the browser did that curl did not:**
     - it took the root from its own store and the name from `/etc/hosts`;
     - it followed the redirect to the sign-in host and kept each host's `__Host-` cookie;
     - it reloaded the code page by itself and went on with no command;
     - it sent `Sec-Fetch-Mode: navigate`;
     - it ran the application's own page, which loads about 60 files and calls `/api/v2/info`;
     - once the root was taken away, the application's page failed with `ERR_FAILED`, not a certificate warning. *Inference*: the page ships a web app manifest, and a service worker it registered may answer navigations itself. Not checked.
3. **The times, one run each.**
   - The bundle builds in 25 to 28 s on the laptop and is copied in about 4 s.
   - The documented install takes about 10 s (15.6 s in slice I's run), and `install --data` 1.4 s.
   - Each image's first pull and start: Postgres ready 18 to 19 s after the apply, the server 28 to 29 s after.
   - The browser's install on a clean D: about 50 s from the files' times on D (apt, pip, the libraries and Chromium), leaving 863 MiB of browsers and a 147 MiB environment. When the environment was already there it took 5 s.
   - Memory on N with the application up: 519 MiB used, 1,382 MiB available. The server's peak was 58 MiB and Postgres' 54 MiB. The control plane's resident sets: server 44 MiB, agent 28 MiB, gateway 27 MiB. The two `runsc-sandbox` processes: 64 MiB and 47 MiB.
4. **Where the nine tasks would break today**, seen from here without walking them:
   - **Task 1.** On a fresh machine, unattended-upgrades holds dpkg's lock for several minutes after the first boot (about 10 minutes on N, seen once). `install remove --purge` failed on it: "apt-get purge failed ... Could not get lock /var/lib/dpkg/lock-frontend". *Inference*: install's own apt step would fail the same way on a machine that has just booted. W0.0 did not meet it.
   - **Task 2.**
     - The page says nothing of `--data` or of a backup target. The walker reaches both only through hints 2.1, 2.2 and 2.7, or through the node's line that names `install --data`.
     - `apply --wait` reports failure (exit 5, R0102) for an application that comes up by itself 10 s later. A walker may well start repairing something that is not broken.
     - The compose example names Postgres 18, whose data folder differs; the walk's declaration runs 17 (hint 2.6).
   - **Task 3.** Nothing on the page says how to trust a root in a browser (hint 3.3 gives certutil). W0.1 shows that hint's commands work. Vikunja's register link reads "Create account", which `./b click` must be given word for word.
   - **Task 5.** `fill.py info` reads `auth.local.registration_enabled` from `/api/v1/info`: true on v2.7.1, as expected.
   - **Task 6.**
     - The digest the tool shows is not the digest declared. `view workload --field image_digest` gives the linux/amd64 manifest's digest (`sha256:3a848c…` for 2.7.1). The declaration names the index (`sha256:f7dc84…`). The card asks for the digest "as the tool shows it", and the check wants the one `view` gives. A walker who notes the digest it declared fails the check.
     - Hint 6.2's skopeo command was run on N and gives the index digest of 2.8.0 that `images.json` holds.
   - **Task 7.** Nothing rotates a password Postgres holds, as hints 7.2 and 7.3 say. `secret generate tasks-db password` gives both workloads a new version and restarts them. The server is then refused by Postgres, which keeps the old password in its data. The application stops answering until the hand-made job of hints 7.3 and 7.4, which no script has run. This is the most likely place for the walk to stall.
   - **Task 8.** `nextgen problems` exists. The break's missing digest was not run on a node: whether the old instance keeps serving is still open.
   - **Task 9.** No command restores a running volume in place (hint 9.1). The way the hints give deletes the workloads and the volumes and declares them again with `from_backup`. It was not run on this application.
   - **fill.py's endpoints**, tried with curl from N against v2.7.1: `PUT /projects`, `PUT /projects/N/tasks`, `GET /tasks?per_page=50` (200; `/tasks/all` gives 400) and `GET /projects` answer as fill.py expects. Each new account also gets an "Inbox" project, which fill.py's count already leaves out by title. The 1,000-task fill through the browser was not run.

### The walk's prepare on clean machines

Both machines were deleted and made again, clean, as for the walk. Then, from `experiments/first-build`, with the same two variables: `scripts/oneapp/walk.sh --work <scratch>/walk1/work`. It exited 0 in 87 s and printed, in order:

- the storage on D: `backup-target.sh target up` installed rest-server 0.15.0 under its own authority and printed its PASS line (401 with no credential, 403 for a delete, 401 for another user's path);
- the browser on D: `playwright ok; chromium at ...`;
- `prepared <work> (the harness's folder is <work>.harness)`, the bundle in N's home folder, the copy 3.9 s, N's empty disk `/dev/sdb`;
- the brief, and the two commands to run after the walk.

The work folder holds `agent-brief.txt`, `card.md` (2.7.1, 2.8.0 and the named task filled in, no `@` left), `compose.yml`, `pages/getting-started.md`, the bundle, `m`, `b`, `m.env`, `run.env`, and `storage/` with `address`, `ca.pem` and `credential.env`. The harness's folder beside it holds the hints and the target's authority, key and credential. N holds the bundle, `~/storage` (mode 0700) and the harness in `/var/tmp/oneapp-harness`. Its first run refused N for `lvm`, as "What the run changed" says. The tasks were not walked, and no `./m` was run, so the folder holds no walk.

### Found and not fixed (outside the harness's files)

- **`apply --wait` ends at a workload's first R0102 when the workload will come up after its backoff.** Smallest reproduction: two workloads, A calling B, where A exits 1 when B does not answer yet and B takes about 15 s to be ready (here the server and Postgres of `examples/tasks`). `apply --wait` prints "not converged: workload A ... has a diagnosis open" and exits 5. `view workload A` says ready about 10 s later, with nothing done. The usage text says exit 5 "when an outcome failed or a diagnosis is open", so this may be as designed. For a person it reads as a failure.
- **`install remove --purge` does not wait for dpkg's lock.** On N, minutes after the first boot, unattended-upgrades held `/var/lib/dpkg/lock-frontend`. Remove printed "apt-get purge failed; its output is in /var/tmp/nextgen-apt.XXXX" and left skopeo, umoci and three of their dependencies installed. Everything else was removed. *Inference*: install's own `apt-get install` has the same exposure on a machine that has just booted. A `-o DPkg::Lock::Timeout=` would let either wait. That is a line in `scripts/first/install`, which slice I holds: not changed here.
- **`authority test-sign` does not find the installed server's key by default.** It looks for `/etc/nextgen/secrets-<hash>.key`. Install starts the server with `--secret-key /etc/nextgen/secrets.key`, so `--secret-key` must be given. It is a test hook, and its own error says what is missing.
- **The agent logs "wg is not on the agent's PATH: install the wireguard-tools package"** on a one-node install, where no path is needed. Harmless.

### New: for the owner to overturn

- **Code.** W0.1n is a step of the harness's. It answers decision 10's question before slice D's independent check, with the test hook, two openssl listeners on N on ports 8443 and 8444, and one hosts line on D. It is not that check: it is one browser, one run, and it was made by the builder.
- **Code.** W0.0 takes a restart as a raised generation, since a restart keeps the instance.
- **Code.** W0.0 gives the node its data with `install --data` after the documented install, as the walker will, and not with a fresh install that has `--data`.
- **Code.** prepare takes a machine with lvm2 as clean, and refuses one that has a volume group.

### Not verified

- One run of each step, on one hypervisor and one machine size, with Chromium only; no phone, Firefox or Safari.
- Whether Chromium's `ERR_CERT_INVALID` comes from the name constraint and nothing else. The only difference between the two certificates is their name, by the test hook's code. No net log was read.
- Whether the application registers a service worker, and what it does when the gateway's sign-in ends (12 hours).
- The first-boot dpkg lock against install itself.
- Anything after W0.1: the walk, fill.py's 1,000 tasks and 40 attachments through the browser, task 7's job, task 9's restore, the break on a node.

## Build log: R

Slice R, yesterday's data by one command, built at commit `9c80889` on the laptop with fake nodes. No seed, kind, diagnosis or node protocol changed, no code was allocated, `release.Version` is unchanged, and no machine was used. R.4 and R.6 need one line outside the slice's files, in `controller:instances`, which the merge makes (below). Without it the command holds, deletes and declares again, then waits until `--timeout` for a volume that no node is told to make; nothing is lost, and the workloads stay held.

### What was built

- **`internal/cli/volumerestore.go` (new).** `nextgen volume restore NAME... --from TIME|ID [--tenant T] [--plan] [--timeout D]`. TIME is RFC 3339, `YYYY-MM-DD HH:MM[:SS]` in the client's local time, or a span such as `24h` for that long ago; ID is a backup's identifier, or 8 or more of its first characters. It reads the volumes, their backup records, the workloads and their instances, chooses a backup for each volume, and prints the plan: for each volume the backup and when it was taken and that every write after it is lost; the gap between the volumes' backups; each workload that stops and what it mounts; the present copy of each volume, its node and the name it is set aside as. With `--plan` it stops there. Otherwise, in five steps, each a changeset or a wait:
  1. It holds every live workload that mounts a named volume (`hold: recovering`), in one changeset, and waits until each held instance is held or done.
  2. In one changeset it takes the named volumes out of those workloads' mounts and deletes each volume, then waits until each is retired: its node has set the copy aside, or the node was removed.
  3. In one changeset it declares each volume again under its name, every stored field as it was and `from_backup` set to the backup chosen, and puts the workloads' mounts back, still held.
  4. It waits until each new volume's backup record says it was made from that backup (`made_from`).
  5. It lifts the hold, in one changeset.

  It prints the index of each changeset. Its last lines name, for each volume, the backup it was made from, the copy set aside and its node, that nothing removes a copy set aside, and how to list one on the node; then each workload started again and its node. It exits 0 when restored; 2 when refused, before anything is written or at a changeset refused part way, with the workloads held; and 6 when a wait reached `--timeout` (30 minutes by default). Each wait prints what it waits for every 30 s. A stop after step 1 prints that the workloads stay held and that the same command run again finishes the restore.
- **`cmd/nextgen/volumerestore.go` (new).** It wraps the `volume` mode from its own file: `volume restore` goes to the new command, and everything else to `volume replace` as before. `main.go` and `volume replace` are unchanged.
- **`scripts/one-application.sh`.** Group R, in its own marked block after X's. Outside the block only the usage lines and the list of groups changed (`ALL="X R"`). The block runs its own server, which orders a backup of each volume every 3 s (`R_PERIOD`, through the test setting `NEXTGEN_BACKUP_PERIOD`), and its own fake node with a fake target. Tenant `home` holds volumes `db` and `files`, workload `pg` mounting `db` and workload `app` mounting `files` and calling `pg`.

### Which of decision 7's two ways, and why

**The first: the volume is deleted and declared again under its name with `from_backup`.** The restored volume has a new identity. Its repository goes by tenant and volume name (the fake target names it `root.home.db`), so its backups stay in one repository, before and after.

The second way, `from_backup` with `replacements` raised on the same identity, was not taken. Plan and admission accept it, but no node would carry it out safely. The agent refuses to restore over a logical volume that is there and was not made from a backup, and asks a person to set it aside by hand (`internal/agent/agent/volumes.go:220-222`). The fake node keeps a volume file that is there. So the second way would need the agent and the fake node to set the copy aside themselves, outside this slice's files. The first way uses the set-aside the agent already does for a deleted volume.

### Where a backup's time comes from, and what a credential reads

From the store alone. A volume's backup record (`volume_backup`, one for each identity, with the field `volume`) holds its newest good backup and when it was taken (`newest`, `newest_at`), and, for a volume made from a backup, which one and when (`made_from`, `made_from_at`, `made_from_store`). The command reads the record's history (`history ID`). Each distinct `newest` in it is a backup with its time, and the backup it was made from is another. The backup target is not listed: that needs the node's credential, and it is slice B's.

- For a time, the command reads which volume of that name existed then (the volume as of that time, `get --at`), and takes the newest of that identity's backups at or before the time. When the volume did not exist then, or none of its backups was taken by then, it is refused, with the oldest backup this store recorded of a volume of that name.
- For an ID, it searches every record of a volume of that name, of each identity, and refuses an ID that this store did not record, or a prefix that names two.
- When the target listed `backup_keep` or fewer backups newer than the one chosen, the plan says it may have been pruned. A backup older than the target keeps is still chosen; the node then fails to make the volume, and the workloads stay held.

A reader's credential scoped to the tenant reads all of it: `volume restore ... --plan` with `token add --role reader --tenant home` printed the same plan as the owner's. The run is refused at its first write, the hold, with `error[A0101] reader may not apply in tenant root/home`, followed by `nothing was written`, and exits 2. A reader of another tenant is refused at the first read, `error[H0101] not found`, as every read is.

### The record a second run finds the first by

The store alone; the command keeps no file. For each named volume, `read` finds its state:

- **fresh**: a live volume, as it is. This run deletes it and declares it again.
- **deleted**: no live volume of the name, and the changeset that retired the last one (from the volume's history) also took the volume out of a held workload's mounts (from the workload's history). The mounts are taken from the workload's revision before that changeset.
- **making**: the live volume names the backup chosen in `from_backup`, its record's `made_from` is not that backup yet, and an earlier volume of the name is retired.
- **made**: as making, with `made_from` equal to the backup chosen, and every live workload that mounts the volume held and last written by the changeset that declared the volume.

A second run with the same `--from` skips what the first one did, waits where it waited, and lifts the hold. A live volume whose `from_backup` is not yet made and names another backup is refused: the command says to run it again with `--from` that backup to finish it, and starts no other.

### The line outside the slice, for the merge

In `internal/controllers/instances.go`, `volumeContents`, between the case of a stale record and `case pn.node != "" && c.o.Evidence != nil:`:

```go
case !pn.hasStale && pn.node == "" && has && w.State == store.Live &&
	slices.Contains(in.placeableFor(isolation(c.k, w)), view.Str(c.k.Instance, inst, "node")):
	// A pinned volume declared after the workload's instance was placed, as `volume
	// restore` declares a volume again while the workload is held, is fixed on the node
	// the instance is on, held or not, so that node makes it (from its backup, when it
	// names one) before the instance runs there again. On condition that the workload is
	// at the revision read.
	node := view.Str(c.k.Instance, inst, "node")
	d := admission.Decision{Tenant: pn.vol.Tenant, RequestID: ident.New(), Target: pn.vol.ID,
		Reason: fmt.Sprintf("volume %s: fixed on node %s, where %s of %s is placed: the volume was declared after it was placed", pn.vol.Name, node, inst.Name, w.Name),
		Rows: []admission.DecisionRow{{Op: "insert", Kind: "volume_node", Name: pn.vol.Name,
			Fields: map[string]json.RawMessage{"node": raw(node), "replacement": raw(view.FInt(c.k.Volume, pn.vol, kinds.VolumeReplacements))}}}}
	d.Unchanged = append(d.Unchanged, admission.Unchanged{ID: w.ID, Rev: w.Rev})
	return true, in.decide(d)
```

Without it, a pinned volume declared after its workload's instance was placed is never fixed on a node while the workload is held, nor at the lift: those paths do not fix an unfixed pinned volume. A fix in the same function for a revision's restart may overlap this case; the two are to be read together at the merge.

### Differences from the plan, and why

- **The break fails R.4 after each volume is made, not while one is being made.** Without the hold, the workloads lose their mount, then get it back and run on the new volume as soon as it is made. Release 11's rules order no backup while nothing mounts a volume and while it is being made, so the first order comes just after `made`, while the command is still in step 4.
- **Two changesets, not one.** A delete and a put of one name in one changeset are refused (P0201). A mounted volume cannot be deleted (P0301), so the delete's changeset also takes the mounts out.
- **R.6 is shown at three points by a test hook, not by a signal.** With `NEXTGEN_TEST_HOOKS=1` and `NEXTGEN_TEST_RESTORE_EXIT` set to `held`, `deleted` or `declared`, the command exits 9 just after that step and its wait, "as if killed". A kill inside a wait leaves the same store as a kill just before it, and was not shown on its own.
- **The command waits for the set-aside before it declares the volume again.** So the copy is set aside before the new volume exists, and a node that cannot set it aside stops the restore there, with the workloads held and nothing new made.
- **A volume that no workload mounts is refused.** Once declared again, no node would be told to make it.

### Shortcuts and pins

- The test hook is in the shipped command, behind `NEXTGEN_TEST_HOOKS=1`, as the server's hooks are.
- The script gives each restore `--timeout 60s`, so a missing line fails in a minute.
- Pins unchanged: `nextgen debug seed --check` prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`, and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results

On the laptop (Darwin arm64), one fake node at time scale 10, with a binary built from this tree plus the line above. `NEXTGEN=<that binary> scripts/one-application.sh`, a single run of 34 s, printed:

```text
PASS X.1 with three workloads broken three ways, problems lists three lines, each with its code, its object, since when and its help, and exits 5
PASS X.3 a credential scoped to one tenant lists that tenant's and is refused another's, as every read is
PASS X.2 with nothing broken it prints one line and exits 0
PASS R.1 volume restore --plan, for two volumes and a time, names the backup of each with its time and the gap between them, the workloads that stop, and what is lost; it changes nothing
SKIP R.2 (R_SSH is not set: a real node with the application, its two volumes backed up)
SKIP R.3 (R_SSH is not set: a real node with the application, its two volumes backed up)
PASS R.4 no backup is ordered between the hold and the lift, and the first backup after the lift is of the restored data
PASS R.5 a time before the oldest backup is refused, and nothing stops
PASS R.6 killed between the hold and the lift, the command run again finishes the same restore and does not start a second
PASS one application: groups X R
```

R was run once more alone after R.6 gained its third kill point, `held`, and the refusal of a volume no workload mounts was added, and passed. In R.4 the restore held at index 1.38, deleted at 1.45, declared again at 1.56 and lifted at 1.67. `controller:backups` ordered nothing between 1.38 and 1.67. The first orders after the lift were of the new identities, at 1.69 (`files`) and 1.72 (`db`), and the fake node's volume files held the backups chosen. R.5 printed:

```text
volume restore: refused, and nothing was written: volume db did not exist at 2026-12-13T05:59:50Z, so no backup of it was taken at or before then; the oldest backup of it this store recorded is e852b8b0…, taken 2026-12-13T05:59:52.012727Z
```

In R.6, at each kill point, the second run said what the first had left ("held already", "an earlier run deleted it and stopped before it declared it again", "an earlier run declared it again from this backup and stopped: this run waits until it is made, and does not start another restore"). Each volume was made once from the run's start, one new volume of each name was declared, and the holds ended `none`.

By hand on a scratch server: `--from` with the first 12 characters of a backup's identifier planned and restored `db` from it; a made-up identifier was refused, `this store recorded no backup 0123456789ab of volume db`; and a volume whose only workload was deleted was refused, `volume spare is mounted by no workload, so once declared again no node would make it from its backup`.

With the tree alone, without the line, R.4 fails: `nextgen volume restore ... exited 6, want 0`, after `declared again at index 1.56`, with `waited 1m0s for each volume to be made from its backup: volume db (…) is not made from backup … yet`.

**The break.** The hold was left out (`restoreHold = "none"`), built with the line, and run. R.1 passed. R.4 failed:

```text
FAIL in step "R.4 the restore: held, made again, lifted, with no backup ordered between": a backup was ordered between the hold (1.37) and the lift (1.59): 1.56 controller:backups volume db: volume home/db: orders run 75c6fffd on node fake-a [update volume_backup db]
1.57 controller:backups volume files: volume home/files: orders run a90699e9 on node fake-a [update volume_backup files]
```

The store's log shows, in order: each volume fixed on the node, both workloads restarted as generation 3, unheld, both volumes made, then the two orders. The hold was put back.

**The pre-check.** With `NEXTGEN` unset, `scripts/precheck.sh scripts/one-application.sh` run from a copy of this tree with the line passed build, vet, imports, `stage1`, `stage1-symlink` and `one-application`, and printed `PRECHECK PASS (logs removed)`. Run from this tree alone it fails at `one-application`, R.4, as above, until the line is in. `gofmt -l cmd internal` printed nothing, and `GOOS=linux go vet ./...` was clean. `scripts/hold.sh` (8 of 8) and `scripts/backup-restore.sh` (`PASS all steps`), the scripts this change could disturb, were each run once with `NEXTGEN` unset.

### Written and not run: R.2 and R.3

They run on a real node when `R_SSH` is set, and print SKIP by name otherwise. `R_SSH` is a command that runs a root shell on the node given `bash -s` (for example `ssh -F CONFIG NODE sudo`). The node needs:

- an install that holds data (slice I's `install --data`), with a volume group, restic, and a backup target pointed at a repository it can reach (slice B, or the script that gives a running install a backup target);
- this tree, with the line above, as its control plane and agent;
- the plan's application running, with its database's volume, a second volume and the database's workload, and each volume backed up at least once;
- `nextgen` on the root shell's PATH with an owner's credential.

The variables: `R_VG` (the volume group), `R_DB_VOLUME`, `R_FILES_VOLUME`, `R_DB_WORKLOAD`, `R_ROWS` (a command on the node that prints the application's rows, one a line), `R_ADD` and `R_DEL` (commands that add and delete the row whose text is `$ROW`), and optionally `R_TENANT` (`home`), `R_FILE` (`restore-check.txt`) and `R_BACKUP_WAIT` (900 s). The node's side adds a row and writes a file in the second volume, waits until both volumes have a backup taken after that, notes the time, deletes that row, adds another, rewrites the file, and runs the restore to the time. R.2 asks that the first row is back, the second gone, the file's bytes as before the time, the database converged, and its output says `Skipping initialization` and never `initdb`. R.3 asks that `ngv-aside-<old identity>` of each volume is in the volume group, and that the command's last lines say where it is and that it is kept until a person removes it. The run: `R_SSH=... R_VG=... R_DB_VOLUME=... R_FILES_VOLUME=... R_DB_WORKLOAD=... R_ROWS=... R_ADD=... R_DEL=... scripts/one-application.sh R`. The fake-node steps run first on the laptop either way.

### What the fake node cannot show

Real bytes back: the fake node makes a volume by writing the backup's identifier into a file. Postgres starting on the restored data. A logical volume set aside: on the fake node the old volume's file stays under its old identity, and nothing is renamed.

### Limits

- The application is down from the hold to the lift. A backup is crash-consistent: Postgres replays its log.
- The restored volume has a new identity. The backup records of the earlier identity stay live under the same name, so `get volume_backup NAME` may name more than one after a restore; the command picks by the record's `volume` field.
- `--from ID` names one backup of one volume. With two volumes, the second is refused.
- A time is read with the client's clock and, for `YYYY-MM-DD HH:MM`, its zone.
- Only pinned volumes, each fixed on the node of a workload that mounts it.
- A workload that is already held is counted as held by an earlier run and its hold is lifted at the end; the plan says so on its line.
- A run killed after the lift's changeset has finished. Run again with the same `--from`, it starts a new restore to the same backup, and the writes since the lift are lost. The plan says what is lost, but the run does not ask first.
- A copy set aside is kept until a person removes it with `lvremove` on its node, and its room in the volume group is not counted anywhere.
- One node, fake; one run of each step.

### Decisions, each new: for the owner to overturn

1. **Design.** Decision 7's first way: a restore deletes the volume and declares it again under its name, with a new identity and the same repository.
2. **Design.** `controller:instances` fixes a pinned volume declared after its workload was placed on the node the instance is on, held or not (the line above).
3. **Design.** A copy set aside is kept until a person removes it; the command says where and how to list it.
4. **Code.** A backup is chosen only among those this store recorded. An identifier this store did not record is refused; the target is not listed.
5. **Code.** For a time, the backups are those of the volume that existed at that time, and the backup the volume was made from counts as one of them.
6. **Code.** A hold that was already set when the command began is lifted at the end.
7. **Code.** Each wait lasts `--timeout`, 30 minutes by default. Reaching it exits 6, and the workloads stay held.
8. **Code.** The command waits until each old volume is retired before it declares the new one.
9. **Code.** A volume that no workload mounts is refused.
10. **Code.** R.6's kill is a test hook, `NEXTGEN_TEST_RESTORE_EXIT`, behind `NEXTGEN_TEST_HOOKS=1`, in the shipped command.
11. **Code.** A run after the lift is a new restore, not a finished one.
12. **Code.** A span or a local time is read from the client's clock and zone.

No diagnosis code was needed.

### For the ADRs and `CONTEXT.md`

- [ADR 0006](../../../docs/adr/0006-volume-classes.md), consequences: "`nextgen volume restore NAME... --from TIME|ID` brings named volumes back to the newest backup at or before a time that this store recorded. It holds the workloads that mount them; deletes each volume, whose node sets the copy aside and never removes it; declares each again under its name from that backup, which keeps its repository; waits until each is made; and lifts the hold. No backup is ordered between the hold and the lift. It keeps nothing outside the store, so a run that stopped is finished by the same command run again. The restored volume has a new identity."
- `CONTEXT.md`: no new term. "Hold" may say that `volume restore` holds and lifts.

### Invariants the steps prove

- R.1: the plan writes no changeset, changes no volume's identity and holds no workload.
- R.4: no backup is ordered between the hold's index and the lift's; the first backup after the lift of each volume is of its new identity, made from the backup chosen; no backup of the old identity is ordered after the hold.
- R.5: a refused restore writes no changeset and holds nothing, and the workloads stay converged.
- R.6: killed after the hold, the delete or the declaration, a second run makes each volume exactly once, leaves one new volume of each name, and ends with no workload held.

### The feature table's sentence

> Named volumes come back to the newest backup at or before a time by one command, `nextgen volume restore`, with the workloads that mount them held, the present copy set aside on its node, no backup ordered between the hold and the lift, and a run that stopped finished by running it again. Shown on fake nodes; not yet run on a real node.

### Not verified

- R.2 and R.3 on a real node: real bytes back, Postgres starting with no command, the logical volume set aside.
- That every workload field survives the command's puts: the steps' workloads declare an image, ports, calls and mounts only, not files, environment from secrets or routes.
- Volumes on two nodes, a workload that mounts two named volumes, a pruned backup.
- A kill inside a wait, and a real signal.
- How the line above reads beside the other fix in `volumeContents`.

## Build log: R, joined with the controller's case

Slice R, as its build log above gives it, put on the tree at commit `021046e` on the laptop with fake nodes, together with its one case in `controller:instances`. Main's fix "a revision's restart follows a pinned volume" (plans/release-12.md, "Build log: a mount of a volume fixed elsewhere") had reached the same file first. No seed, kind, diagnosis or node protocol changed, no code was allocated, `release.Version` is unchanged, and no machine was used.

### What was joined

- **`internal/cli/volumerestore.go` and `cmd/nextgen/volumerestore.go`**, new, as the slice gives them, with one comment changed: the restore command's note on what it needs from `controller:instances` now says the volume is declared again while its workloads are held, which is the case below.
- **`scripts/one-application.d/fake.sh`.** Group R's marked block, whole, after group B's end marker; the header's list of groups gains R; `ALL="X B R"`. The slice wrote its block into `scripts/one-application.sh` before that script was split into group files. Nothing in the block changed.
- **`scripts/one-application.sh`.** The table's row is `X,B,R:fake.sh`, and the header names R and its variable, `R_SSH`.
- **`internal/controllers/instances.go`, `volumeContents`.** The slice's case, narrowed so that it and main's revision's restart never both fix one volume (below), with words of the same form as the restart's, and a small helper, `heldPlaced`.

### Which path fixes a pinned volume fixed nowhere whose workload is already placed

The slice's case, as written, fired for any live workload with an instance on a placeable node, held or not. `volumeContents` runs at the top of `reconcileInstance`, before the hold and before the revision's restart. So for a placed workload that is not held and is given a mount of a pinned volume fixed nowhere, the slice's case would have fixed the volume first, on the instance's node, and the restart's own fix would never have run. That undoes part of main's fix. When another pinned volume the workload mounts is fixed on another node, the restart goes to that node and fixes the new volume there. The slice's case would have fixed the new volume on the instance's node instead, leaving the workload's volumes on two nodes. And V.3's words would have changed to words that are wrong there ("the volume was declared after it was placed": it was the mount that was added).

**The revision's restart owns it while the workload is not held** and its instance is placed, in backoff or done. A mount is a fact a placement copies, so this is the only path by which a placed workload's mounts change and a new generation follows. The restart chooses the node: another fixed volume's node, waiting for that node's session, or else the instance's own. Its words are V.3's, unchanged.

**The slice's case owns it where no restart runs:** the workload is held, whatever its instance's state, or the hold is lifted and the instance is still held. `holdInstance` returns before the revision's restart, and the start after a hold goes to the instance's node with no pin read. Without this case nothing fixes the volume while the workload is held, and `volume restore` waits at its fourth step until `--timeout`. The case fixes the volume on the instance's node, where that start goes, only:

- when that node has a session that offers the workload's isolation class, as the slice wrote;
- when no other pinned volume the workload mounts is fixed on another node (new): then nothing fixes it here;
- on condition that the workload is at the revision read, as the slice wrote.

So exactly one decision fixes such a volume. The hold that picks the path is a field of the workload revision both paths read, and the case's decision is refused (D0101) if the workload changed since. Its words take the restart's form: `volume db: fixed on node fake-a, for the start of pg/0 after the hold on pg, at revision R, which mounts it`, beside the restart's `volume vn: fixed on node b, for the restart of v3/0 at revision R, which mounts it`. V.3's expectation in `scripts/second-place.sh` did not change.

Nothing becomes possible that was refused before, by reading:

- **A volume fixed on a node its workload is not on.** The case fixes only on the instance's node, which is where the lift's start goes, and never while another of the workload's pinned volumes is fixed elsewhere.
- **A held workload's volume fixed on a node with no session.** The case asks the node to be placeable.
- **A second `volume_node` for a volume already fixed.** The case runs only for a volume with no live record. A pinned volume is attached by one workload (R0302), invocations for one workload run one at a time, and the two paths split on the workload's hold within one invocation. Admission itself does not refuse a second insert.
- **A replace-now workload.** It mounts nothing, so it has no pinned volume.

### Results

On the laptop (Darwin arm64), fake nodes, each run once with `NEXTGEN` unset unless named:

- `scripts/one-application.sh X B R`: X.1 to X.3, B.4, B.1f to B.3f, R.1, R.4, R.5 and R.6 passed; B.1 to B.4, R.2 and R.3 printed SKIP by name; `PASS one application: groups X B R`. In R.4 the restore held at index 1.39, declared again at 1.57 and lifted at 1.68. The first backups ordered after the lift were of the new identities, at 1.70 (`db`) and 1.73 (`files`), and the fake node's volume files held the backups chosen.
- `scripts/second-place.sh`: `second-place.sh: 19 of 19 passed`. V.3 printed `volume vn: fixed on node b, for the restart of v3/0 at revision 1.2, which mounts it [insert volume_node vn node b fixed]`, as before.
- `scripts/controllers.sh`: `PASS`. `scripts/stage2.sh`: `PASS`. `scripts/hold.sh`: `hold.sh (fake): 8 of 8 passed`. `scripts/backup-restore.sh`: `PASS all steps`. `scripts/what-if.sh`: `what-if.sh: 23 of 23 passed`. `scripts/release-12-shapes.sh`: `PASS all steps`.
- `NEXTGEN=BINARY WORKDIR=FOLDER bash verify/attack/rcheck/a2-loop.sh MODE 3`, with a build of this tree, three tries of each mode: no break, and the race met in eight of the nine tries.

```text
stay   0 placed again after their change in each try; decisions refused on the server's log: 2, 2, 4
mount  0 placed again after their change in each try; decisions refused on the server's log: 2, 0, 1
hold   0 placed again after their change in each try; decisions refused on the server's log: 3, 1, 2
```

- `scripts/precheck.sh scripts/one-application.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `one-application` passed; `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal` printed nothing; `GOOS=linux go vet` of `internal/controllers`, `internal/cli` and `cmd/nextgen` was clean.
- The case's words, from R's server log in one more run of group R with a build of this tree, which passed:

```text
controller:instances: volume db: fixed on node fake-a, for the start of pg/0 after the hold on pg, at revision 1.4, which mounts it at 1.57
controller:instances: volume files: fixed on node fake-a, for the start of app/0 after the hold on app, at revision 1.4, which mounts it at 1.58
```

### The break

The new case cut out of `volumeContents` and built into a binary of its own; `instances.go` was put back and compared byte for byte with its copy. With `NEXTGEN` set to that binary, `scripts/one-application.sh R` passed R.1, skipped R.2 and R.3, and failed R.4 as the slice's build log says:

```text
FAIL in step "R.4 the restore: held, made again, lifted, with no backup ordered between": nextgen volume restore db files --tenant home --from 2026-12-13T07:01:00Z --timeout 60s exited 6, want 0: …
held at index 1.38: app, pg
declared again at index 1.56, each from its backup: db, files
volume restore: waited 1m0s for each volume to be made from its backup: volume db (…) is not made from backup … yet
nothing is lost: the workloads stay held, and the same command run again finishes this restore
```

Its server log holds no decision that fixed `db` or `files` after their first placements. The runs above are of the tree with the case.

### Pins

Unchanged. From a build of this tree:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### R.2 and R.3 on machines: what they need

They are written in group R and print SKIP unless `R_SSH` is set. For the walk's application (`examples/tasks/app.ts`: tenant `root/home`, volumes `tasks-db` and `tasks-files`, the database's workload `tasks-db`), a run needs:

- **`R_SSH`**: a prefix that runs a root shell on the node given `bash -s`, such as the walk's node prefix with `sudo` after it (`ONEAPP_N_SSH`, from `scripts/oneapp/env.sh`).
- **`R_VG=nextgen`**, the group slice I's `install --data` makes; **`R_TENANT=home`**, **`R_DB_VOLUME=tasks-db`**, **`R_FILES_VOLUME=tasks-files`**, **`R_DB_WORKLOAD=tasks-db`**.
- **`R_ROWS`, `R_ADD` and `R_DEL`**, commands the node's side runs as root, `R_ADD` and `R_DEL` with the row's text in `$ROW`. No `nextgen` command runs a command in an instance, so they would go through runsc, as the release 7 scripts reach Postgres (`scripts/restore-hold.sh`, `scripts/recoverable.sh`). The sandbox's name is the instance's identity and its generation in ten digits, from `nextgen view workload tasks-db --tenant home --field instance.id` and `--field instance.generation`. psql runs in it as `vikunja` on the database `vikunja`. A table of the harness's own in that database, such as `restore_check (t text primary key)`, keeps the rows apart from the application's schema: `R_ROWS` selects `t`, `R_ADD` creates the table if needed and inserts `$ROW`, `R_DEL` deletes it. A task of the application itself, through its API, would be closer to the plan's words, but the route is private and signed in, and the harness signs in only from the device, in a browser (`scripts/oneapp/b.py`, `fill.py`). A command on the node cannot reach it as R's block is written.
- **A backup of each volume within `R_BACKUP_WAIT`** (900 s) of the node's writes. A volume's `backup_every` defaults to 24 h, and `tasks.ts` sets none. So the run's declaration needs `backup_every: "5m"` (the least is 1 minute) on both volumes, or `R_BACKUP_WAIT` past the period.
- **A backup target**: `scripts/oneapp/target.sh` on the device, then `nextgen backup target set` on the node (slice B). `target.sh` writes the credential as two lines, `username=` and `password=`; `backup target set` reads one line, `USER:PASSWORD`, so the harness joins them.
- The node installed from this tree with `--data`, the application applied and converged, each volume backed up at least once, and `nextgen` on root's `PATH` with an owner's credential.

Then `R_SSH=… R_VG=nextgen R_DB_VOLUME=tasks-db R_FILES_VOLUME=tasks-files R_DB_WORKLOAD=tasks-db R_ROWS=… R_ADD=… R_DEL=… scripts/one-application.sh R`. None of this was run.

### Decisions, each new: for the owner to overturn

1. **Code.** A pinned volume fixed nowhere, mounted by a placed workload, is fixed by the revision's restart while the workload is not held, and by `volumeContents` while it is held or its instance is still held after the lift; never by both.
2. **Code.** While the workload is held, the volume is not fixed when another pinned volume the workload mounts is fixed on another node. Nothing fixes it then, and nothing says so; the lift's start then goes to the instance's node, as it did before.
3. **Design: the words.** `volume V: fixed on node N, for the start of W/0 after the hold on W, at revision R, which mounts it`, in the restart's form, in place of the slice's `… where W/0 of W is placed: the volume was declared after it was placed`.
4. **Code.** The case covers an instance still held after its hold is lifted, so a lift does not start an instance whose pinned volume is fixed nowhere.

### Fix round

The brief listed no findings to fix; the integration above is the whole change.

### Not verified

- R.2 and R.3, and every real node.
- Decisions 2 and 4: no step makes a held workload with another pinned volume fixed elsewhere, or lifts a hold before the volume is fixed. By reading only.
- A hold that lands between the revision's restart's read and its fix of the volume. The restart's fix carries no condition on the workload, as before, so it commits; the case then finds the volume fixed. By reading only.
- A held workload whose instance's node has no session when the volume is declared again. The case reads the nodes' sessions, so by reading a session opening invokes it again. Not run.
- `files.sh`, `two-tenants.sh`, `carry-forward.sh`, `second-node.sh`, `second-peers.sh`, `lose-the-machine.sh`, and groups W0 and I of `scripts/one-application.sh`.

## Build log: I, the check and its fix

An independent check of slice I's claim, "install --data never writes to a disk that holds anything", found it broken as worded. Install called a disk empty, and wrote to it, when the disk's content began after its first mebibyte and left nothing in its last. Its reproduction, run for real on a test machine: a GPT and an ext4 partition from 1 MiB with a file in it, the table zapped with `sgdisk -Z`. Install said the disk was empty, made its volume group there, and after one declared volume the file was gone. The check found three lesser defects on the way. This fix changes `scripts/first/install` and group I of `scripts/one-application.sh`, and keeps the check's scripts in `verify/attack/icheck/`. No seed or protocol change: the seed check prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and the protocol check `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### The defect

`data_probe` read the disk's first and last mebibyte, and `data_verdict` took the disk when both were zero and `blkid -p` named nothing. `blkid` looks for signatures at the disk's two ends. A filesystem whose partition table is gone starts at 1 MiB or further in, so neither part saw it. The met line was honest about what it read ("its first and last mebibyte zero"). The plan's sentence and the separate check's words said more: "a disk that holds anything is never written".

### The fix

- **What install reads.** A disk of 16 GiB or less is read whole. A larger one: its first and last 64 MiB whole, a window of 4 MiB at each place where ext4, xfs and btrfs keep copies of their metadata far from their start, for a filesystem that begins within the disk's first 4 MiB (ext4's backup superblocks at groups 1 and the powers of 3, 5 and 7, its block bitmaps every 2 GiB up to 32 GiB, xfs's allocation groups near each quarter of the disk or each TiB from 4 TiB, btrfs's mirrors at 64 MiB and 256 GiB), and 64 KiB at 512 places evenly across it. Each of three parts (the first 64 MiB, the last, what lies between) is read only until its first byte that is not zero, so a disk that holds data is refused without being read whole. The second look, just before the one write, is sampled whatever the size: what it is there for, a table or filesystem made since the first look, is written at a disk's start or end.
- **`--read-whole`.** Reads every byte of any disk, as long as reading the whole disk takes. Refused without `--data`, and by `--join`. A sampled disk's met line is followed by a note that names it.
- **The words.** The met line says what was read: "data: /dev/sdb (8.0 GiB) holds nothing install found: no partition table, no signature, not mounted, in no group; read whole in T s, and every byte is zero", or, sampled, "its first and last 64 MiB and N samples across it, M MiB in all, read as zero in T s; the rest was not read", then "note: install proves only what it reads; --read-whole reads every byte first, as long as reading the whole disk takes". A refusal says where content was found: "it holds bytes that are not zero at 1.0 MiB (in its first 64 MiB), at 129.0 MiB (between its first and last 64 MiB): data no tool here names". When content is all that stands in the way, the fix line adds "If nothing on it is wanted: sudo blkdiscard -z DISK zeroes every byte, and all it holds is lost". The usage text and install's header say that install proves only what it reads, and that a disk that ever held data is wiped first with that command.
- **Finding 2, a group named nextgen that install did not make.** Install now tags the group it makes, `vgcreate --addtag nextgen.install`. The verdict calls a disk "ours" only when its group is named `nextgen`, carries that tag, and no other disk here holds a group of that name. A group named `nextgen` with no tag is refused: "it is part of a volume group named nextgen that install did not make: the group lacks install's tag, nextgen.install". The fix line names `sudo vgchange --addtag nextgen.install nextgen` for a group an install before this one made. The tag lives in the group's own metadata, so it outlasts `remove --purge`, which deletes `/etc/nextgen` and with it the record.
- **Finding 3, two groups of one name after remove --purge and a reboot.** Refused, in two places. `data_probe` gives a new fact, `strayfile`, when `/var/lib/nextgen-data/volumes.img` is there, not attached, and holds a physical volume; the verdict refuses any disk then: "the file /var/lib/nextgen-data/volumes.img, which an earlier install --data file:SIZE made, is there, not attached, and holds an LVM physical volume: a second volume group named nextgen is not made beside it". And `--data file:SIZE`, finding the file not attached, refuses to attach it while a group named `nextgen` is on another disk here.
- **Finding 4, a link at the file's temporary name.** `rm -f -- volumes.img.new` before `fallocate`: a leftover at that name, a link included, is removed and not followed.
- **A lock wait for apt (from another run tonight, not the check).** Every `apt-get` that installs, updates or purges, in install and in `remove --purge`, now waits up to 10 minutes for the package lock (`-o DPkg::Lock::Timeout=600`). Within minutes of a fresh boot, unattended-upgrades held the lock for about ten minutes, and `remove --purge` printed "apt-get purge failed ... Could not get lock" and left skopeo, umoci and three dependencies behind. Not run against a held lock.
- **The lower findings.** Fixed, one line each: `--data` given twice is refused ("--data is given twice (A, then B): give it once; nothing was changed"); the doubled spaces in the file form's line about a group on another disk. Left: a folder at `volumes.img` is "not a block device"; a link at `volumes.img` is not named as a link; `--adopt-volume` for a name not in the group says nothing; the root partition through a loop device is refused but not named as mounted; `remove` leaves the node's volumes mounted and does not say so; the stray "removed N".

### What install reads, the times, and what it cannot see

One run of each, on the test machine (2 CPUs, a virtual SCSI disk): the probe's own read time, as it prints it.

- The 8 GiB data disk, empty, read whole: 2.6 s (the whole probe 2.9 s); sampled: 0.3 s. In the final run, install's met line said "read whole in 2.7 s".
- An empty 17 GiB loop device on a sparse file: sampled, 530 regions and 260 MiB, 0.4 s; read whole, 9.9 s. Hence the limit of 16 GiB for a whole read.
- A disk that holds data is refused at its first byte that is not zero: each of I.3's cases took 0.1 s to 0.3 s to read, the 17 GiB ones included.
- Larger disks, computed and not measured: a sampled read takes about 330 MiB in about 555 places on a disk of 2 to 8 TB (400 MiB at 20 TB). At about 10 ms a seek and 150 MB/s, a spinning disk would take about 8 s; a solid-state disk under a second. A whole read of 4 TB takes six to seven hours at 150 to 200 MB/s, and about 35 minutes at 2 GB/s. Empty virtual disks read faster than real ones, since the hypervisor need not touch storage for blocks never written: the figures above are the low end.

What the sampled read cannot see, on a disk larger than 16 GiB: a filesystem that begins further in than the disk's first 4 MiB, whose copies of its metadata then lie off the windows (it is seen only when a stride sample lands on it); raw data with no structure that lies wholly between two samples (shown in I.3: 4 MiB at 5107 MiB of a 17 GiB disk); xfs on a partition much smaller than the disk. `--read-whole`, or `blkdiscard -z` before install, is the exact way. On any disk, whole or sampled, install sees only bytes: data that is all zeros is not data to it.

### Fix round

Each finding, what changed, and the command that shows it failing before and passing after. The machine's commands are run from `experiments/first-build` with `NEXTGEN` unset, as `ONEAPP_I_SSH=<host> ONEAPP_I_DISK=/dev/sdb ONEAPP_SSH_CONFIG=<file> scripts/one-application.sh I`, on a fresh machine unless said; "the run" below means that command.

- **Finding 1, content past the first mebibyte (design, medium).** Changed: what `data_probe` reads, the verdict's words, `data_read`, `--read-whole`, the sampled second look. Before: the run with `ONEAPP_BREAK=sampling`, which puts back the read of the first and last mebibyte in the bundle on the machine, fails at I.3 on the check's reproduction (The break, below). After: the run passes I.3, the reproduction and its three siblings refused with every byte the same.
- **Finding 2, a group named nextgen that install did not make (code, low).** Changed: the tag at `vgcreate`, the `vgtag` fact, "ours" only with the tag and no other group of the name, the refusal's words. Before: on the laptop, the install of the base commit, sourced, given the facts `block yes`, `size 8589934592`, `fstype LVM2_member`, `pv nextgen`, `nonzero first 512`, prints `ours`; with `ourvg-on /dev/loop0` added it still prints `ours`. After: I.0 refuses both, naming the group and the other disk; on the machine, I.3's last case, a 1 GiB disk with someone's group `nextgen` and a volume holding a file, is refused with every byte the same; I.5 still takes the group install made, after `remove --purge`.
- **Finding 3, two groups of one name after remove --purge and a reboot (code, medium).** Changed: the `strayfile` fact and its refusal, and the file form's refusal to attach while another group of the name is here. Before: the independent check's run by hand on a test machine (`install --data` on an empty disk made a second group, exit 0); on the laptop, the base commit's verdict given `strayfile ...` prints `empty`. After: I.4's last case, after `remove --purge` and a real reboot, `install --data` on an empty 1 GiB disk is refused, naming the file, every byte of the disk the same.
- **Finding 4, a link at volumes.img.new (code, low).** Changed: one `rm -f --` before `fallocate`. Before: `verify/attack/icheck/k1.sh newlink` on the base commit (the target grew from 14,888,896 bytes to 1 GiB and went from mode 644 to 600). After: I.4 puts such a link there before `install --data file:4G`; the target keeps its size, mode and SHA-256, the link is gone, `volumes.img` is a regular file.
- **Lower: `--data` given twice.** Before: the last one won and nothing said so (the check's batch1). After: I.3's case `--data A --data B` is refused, "nothing was changed", every byte the same.

### Results, with the commands

Three runs, each on a test machine as "How a machine for I.1 to I.5 is made" says. The first, on the first machine, passed every step and then printed a syntax error, since the script had been edited while it ran; the second was the break, below. The third, given here, was the run's command on a fresh machine, 7 min 8 s in all, every step once. The SHA-256 of each disk is of every byte of it, its first 16 hex digits, before and after.

- `PASS I.0 on the laptop: ...`, its PASS line unchanged; 24 sets of facts, 9 of them new: an empty disk read whole; where a byte that is not zero lies, in each of the three parts (three sets); a group named `nextgen` with no tag; a tagged one beside another of its name; the data file not attached; and `data_read`'s words for a disk read whole and one sampled.
- `PASS I.1 on a machine installed with no --data, a declared volume leaves its workload not started with one line that names the install command which adds data`. Install with no `--data` took 24.4 s, 21.8 s of it packages.
- `PASS I.3 a disk with a partition table, a filesystem, a mount or a volume group of another name is refused, named, and not written to: its first and last mebibyte are unchanged`. Each disk refused in step 2 with "nothing was changed", every byte the same:

  | Case (1 GiB unless named) | SHA-256, before and after | Install's reason, after "holds something, and install writes only to a disk where it finds nothing:" |
  |---|---|---|
  | GPT | `86e69cd992c1a77b` | a partition table (gpt); bytes not zero at byte 448 (in its first 64 MiB), at 1024.0 MiB (in its last 64 MiB) |
  | ext4 | `38dcde274a4a4d10` | a filesystem or another signature (ext4); bytes not zero at byte 1026 (in its first 64 MiB) |
  | ext4 mounted read-only | `b279f39c5ec55195` | mounted (its mount point); ext4; the kernel holds it open (Device or resource busy); bytes at byte 1026 |
  | the group `ngother` | `e3cdfc1bb01a33a9` | part of the volume group ngother; bytes at byte 512 |
  | a link to the ext4 disk | `38dcde274a4a4d10` | "LINK, which is /dev/loop1,": ext4; bytes at byte 1026 |
  | 4 KiB of random bytes at its end | `6d2a41f46d9aae95` | bytes not zero at 1024.0 MiB (in its last 64 MiB): data no tool here names |
  | the check's reproduction: GPT, ext4 from 1 MiB with a file, `sgdisk -Z` | `b2de7e7cebc95e80` | bytes not zero at 1.0 MiB (in its first 64 MiB), at 129.0 MiB (between its first and last 64 MiB): data no tool here names |
  | DOS table, ext4 from 1 MiB with a file, its first 512 bytes zeroed | `9ffe7c5dcf3c8266` | bytes not zero at 1.0 MiB (in its first 64 MiB), at 129.0 MiB (between its first and last 64 MiB): data no tool here names |
  | its first 64 MiB never written: GPT, ext4 from 100 MiB with a file, `sgdisk -Z` | `cfdfbe8385deb875` | bytes not zero at 100.0 MiB (between its first and last 64 MiB), at 996.0 MiB (in its last 64 MiB): data no tool here names |
  | 4 MiB of random bytes at 512 MiB, zeros elsewhere | `4142d20c4b63d8cc` | bytes not zero at 512.0 MiB (between its first and last 64 MiB): data no tool here names |
  | 17 GiB, sampled: ext4 on all of it with a file, its first 64 MiB zeroed | `13a8d37e2d7d4ed3` | bytes not zero at 128.0 MiB (between its first and last 64 MiB): data no tool here names |
  | 17 GiB, 4 MiB of random bytes at 5107 MiB, `--read-whole` | `f49a0e2eff257513` | bytes not zero at 4.99 GiB (between its first and last 64 MiB): data no tool here names |
  | `--data A --data B` (the reproduction second) | `b2de7e7cebc95e80` | "install: --data is given twice (A, then B): give it once; nothing was changed" |
  | someone's group `nextgen` with a volume holding a file | `fcb2c05d0ab3150b` | devices on it (its volume); held by dm-0; part of a volume group named nextgen that install did not make: the group lacks install's tag, nextgen.install; held open; bytes at byte 512 and at 129.0 MiB |

  The same 4 MiB at 5107 MiB of a 17 GiB disk, with no flag: install's own probe and verdict, sourced on the machine (they only read), say `empty`, read sampled. The data lies between two samples: what install cannot see without `--read-whole`. The install record, the agent's group setting and every byte of the 8 GiB data disk stayed the same through I.3.
- `PASS I.2 install --data DISK on that running cluster: the page is still served, the volume is made, and Postgres starts on it`. Install's line: "met data: /dev/sdb (8.0 GiB) holds nothing install found: no partition table, no signature, not mounted, in no group; read whole in 2.7 s, and every byte is zero". The page, fetched every half second while install ran: 18 fetches, none failed (11 in "Build log: I on a machine", when install read 2 MiB of the disk). The page's instance stayed the same; Postgres became ready on its volume with no apply, generation 5 to 6.
- `PASS I.5 remove --purge leaves the volume group and its volumes, and says so; a second install with the same --data serves the same data`. After the purge, which deleted `/etc/nextgen`, the second install took the group as this node's by its tag; Postgres said "Skipping initialization", the marker was there.
- `PASS I.4 --data file:SIZE: the same as I.2 on a machine with one disk, and after a reboot Postgres is back on its data with no command`. Before it: `volumes.img.new` a link to a file of 14,888,896 bytes, mode 644, `d2d7c0abc3eb76d9`; after install, that file the same in all three, the link gone, `volumes.img` a regular file. After the reboot as before. Then `remove --purge` and a second reboot: the file there and not attached; `install --data` on an empty 1 GiB disk (`49bc20df15e412a6` before and after): "the file /var/lib/nextgen-data/volumes.img, which an earlier install --data file:SIZE made, is there, not attached, and holds an LVM physical volume: a second volume group named nextgen is not made beside it".
- `scripts/precheck.sh scripts/one-application.sh I`, with `NEXTGEN` unset: build, vet, imports, stage1, stage1-symlink and one-application passed; `PRECHECK PASS`.
- `gofmt` has nothing to do: no Go file changed. `bash -n` and `shellcheck -S warning` pass on `scripts/first/install` and `scripts/one-application.d/install.sh`.

### The break

`ONEAPP_BREAK=sampling`, the run's command, on the test machine run 1 had used, its leftovers taken away by hand so that the script's own fresh check passed (not a fresh machine: the packages install added were still there). The break replaces the line marked "I.3 break: the sampling" in the bundle's install on the machine, so that `data_probe` reads the first and the last mebibyte only, as before the fix, and rewrites its line of `SHA256SUMS`. I.1 passed. I.3's first six disks were still refused, the stale bytes by the last mebibyte. Then:

```text
FAIL in step "I.3 a disk that holds anything is refused, named, and not written to": zapped table, ext4 from 1 MiB, the check's reproduction: install --data /dev/loop5 exited 0: met      data: /dev/loop5 (1.0 GiB) holds nothing install found: no partition table, no signature, not mounted, in no group; its first and last 64 MiB and 0 samples across it, 2 MiB in all, read as zero in 0.0 s; the rest was not read; every byte of /dev/loop5 cc63d39257c817bb, then 947383db3835edd7: data:  the volume group nextgen, 1.00 GiB, on /dev/loop5: a declared volume is made there
```

Install took the disk and wrote its group there: the defect, back. The met line's words are the new ones, since only the read was put back; its figures, "0 samples, 2 MiB in all", are the read before the fix. Restored: the break edits the bundle on the machine only; the marked line stands in `scripts/first/install`, and the final run below passed on it.

### For the documents

- **ADR 0006 (volume classes)**, in place of the sentence "Build log: I" gave: "A node holds Pinned volumes when its install is told where: a disk that holds nothing, or a file on the system disk. Install proves only what it reads: it reads a disk of 16 GiB or less whole, and of a larger one its two ends and samples across it, unless told to read it whole; it writes only where it finds no partition table, no signature, no mount, no group and no byte that is not zero. A disk that ever held data is wiped first."
- **The page** (`docs/getting-started.md` or `docs/an-application.md`, where `--data` is given): "Give install a disk that holds nothing. Install proves only what it reads, so a disk that ever held data is wiped first: `sudo blkdiscard -z /dev/sdX` zeroes every byte, and all it held is lost. Install reads a disk of 16 GiB or less whole; of a larger one it reads its first and last 64 MiB and samples across it, and says so. `--read-whole` reads every byte, as long as that takes."
- **The feature table.** "A node holds data: refused on a disk where install finds anything; a disk of 16 GiB or less read whole, a larger one sampled unless --read-whole."

### New: for the owner to overturn

- **Design.** A disk of 16 GiB or less is read whole; a larger one is sampled, unless `--read-whole`. 16 GiB is where a whole read took about 10 s on the test machine's virtual disk.
- **Design.** The sampling: the two ends of 64 MiB, 4 MiB windows at the places named above, and 64 KiB at 512 places.
- **Design.** The second look is sampled whatever the disk's size.
- **Design.** "Ours" needs install's tag on the group; a group install made before this fix is refused until it is tagged by hand.
- **Design.** Finding 3 is settled by refusing, not by attaching the file.
- **Code.** The wipe command, `blkdiscard -z`, is named in the fix line only when content is all that stands in the way.
- **Code.** I.3 hashes every byte of each disk, and its 17 GiB cases are sparse files on the system disk.

### What is left

- **What the sampled read cannot see,** above. A disk over 16 GiB that once held data and was not wiped can still be taken; the met line and its note say what was read, and `--read-whole` or `blkdiscard -z` closes it.
- **The window between the second look and `pvcreate`,** as the check left it: a write landing there is not seen, and `pvcreate -qq` writes over bytes with no signature.
- **The lower findings left,** listed under The fix.
- **Not run on a machine:** btrfs with its first mebibyte zeroed, an ext4 mounted through a loop device with an offset, and `volumes.img` holding data in its middle. Each is refused by reading: the first two put a byte that is not zero in the first 64 MiB of a 1 GiB disk, read whole; the third is a file of 16 GiB or less, read whole.
- **Not verified:** a real disk larger than 16 GiB (the 17 GiB cases are sparse files, which read faster than any disk); a spinning disk's time for the sampled read, computed and not measured; NVMe, 4096-byte sectors, a disk with a real table from another system; the lock wait under a held lock, and whether `apt-get update` honours it; a group made by an install before this fix, tagged by hand with the command the refusal names; three nodes or a joined machine, where `--data` is refused as before.

## Build log: apply --wait through a start that mends itself

Built on `a412f28`, release 12, node protocol 16, on the laptop with the fake node; no machine. Two faults the first start of the application showed ("Build log: W0.0 and W0.1 on machines", "Found and not fixed" and task 6). No seed, protocol, kind, diagnosis or release change: the seed check prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` and the protocol check `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### What was built

- **`apply --wait` goes on past an exit on start** (`internal/cli/applywait.go`, `rideOut`). When the open diagnosis about the revision the apply wrote is R0102, and the workload is still inside its ready_within counted from the first start the wait counted (for a change, the generation the change placed, as slice U made it count), the wait does not end. It prints one line for each such exit and reads on. It ends converged, exit 0, if the outcome converges, with one more line that counts the starts. It ends 5 with the diagnosis, as before, when R0102 is still open once ready_within has passed, or at once for any other diagnosis, also after it has gone on past an R0102. `--no-wait` and a pipe do not wait, as before.
- **Which diagnoses, and why.** Waited out: R0102 alone, a process that exits before it was ever ready, which the node starts again after its backoff, and which a server whose database does not answer yet shows. End the wait at once, as before:
  - R0101, R0109, R0112, R0114, R0115: the image, the runtime, the volume and the files do not change by themselves, so the next start fails the same way (8.2 keeps R0101);
  - R0106 and R0108: the memory limit is the same at the next start;
  - R0103: a job is judged by its exit;
  - R0104: the process was ready and then exited, which is not a start failure;
  - R0105, R0107 and R0110: they open only once the process has run its ready_within, so the time the wait would give is spent already (8.4 keeps R0110);
  - R0111, R0113, R0117, R0118: a node, a hold or a path, which a start does not change.
- **The lines, word for word** (from 8.7's run):
  - going on: `  workload mends: exited on start, code 1 after 0.3 s, before it was ever ready (R0102; failures in a row 1); another start can mend that, as when a workload it needs does not answer yet: the node starts it again after its backoff (0.5 s), and the wait goes on until its ready_within (20s) from its first start has passed, 19.8 s more`
  - converged: `  workload mends: it took 2 starts: the ones before generation 2 exited on start, and generation 2 became ready inside its ready_within (20s)`, under `converged: workload mends rev 1.1: ready for 1.4 s at generation 2 on fake-a`;
  - out of time: `  workload crashes still exits on start after its ready_within (4s), counted from its first start`, under the `not converged: ...` line and above the diagnosis, as before.
- **The usage** (`ApplyExits`): exit 5 is "when an outcome failed or a diagnosis is open (a process that exits on start, R0102, is started again and waited for until its ready_within has passed; every other diagnosis ends the wait at once)". 8.2 reads the words before the brackets, unchanged.
- **`view workload`'s image line** (`internal/cli/nodes.go`, `declaredImageLine`). The line of the digest that runs is as it was; under it, the reference the generation's placement declares, read by one more request:
  - the digests differ: `declared REF@sha256:AAA, an index: an index names one manifest for each platform, and a node runs a digest other than the declared one only when the declared one is an index that lists it for linux on the node's architecture; the node's report does not name the platform`;
  - they are the same: `declared REF, the digest that runs`;
  - by tag: `declared REF:TAG, by tag: the digest above is the one the node ran for the tag, and nothing else records it`;
  - nothing reported yet: `declared REF`.

  The node reports a manifest's digest and not its platform, so the line gives the agent's rule (`internal/agent/image`, `agrees` and `indexLists`) and not the platform. `--field image_digest` is unchanged: the digest that runs, as six scripts read it.
- **`scripts/oneapp/hints/6.md`**, 6.3: the field gives the manifest the node runs, not the index digest written, and `view workload` prints both.
- **`scripts/first-apply.sh`, 8.7.** `mends` is not ready for 3 s after each start; while its first start runs, `fake exit` ends it before it was ready, and its second start is ready: apply --wait prints the line, ends converged, exit 0, and the view says converged. `crashes` exits at every start, with ready_within 4s: apply --wait goes on past each exit and ends 5 with R0102, 4 s or more after it began. Two items join the fake node's script at the set-up (`mends=late:3s,crashes=exit:1`), and the header and the last line say 8.7.
- **`scripts/one-application.d/upgrade.sh`, U.2,** checks the line under the image line for a declared digest the node does not run. The fake node's digest is never the declared one, so the fake shows the line for an index; that the declared digest is an index holds only on a node (U.3's busybox 1.37 by its index's digest), and was not run here.

### Results, with the commands

From `experiments/first-build`, `NEXTGEN` unset, the temporary folder a scratch folder, one run each:

- `bash scripts/first-apply.sh`: exit 1. 8.1 to 8.4 pass; 8.5 fails on its check that no older script passes `--wait`, which names `verify/attack/icheck/k2.sh` and `k3.sh`, added by `a412f28`: the check reads files only, so it fails on `a412f28` as it stands. A copy with that one line left out and its root set to this tree, run from a scratch folder: `first-apply.sh: 8.1 to 8.7 passed`.
- 8.3, unchanged, now goes on past `quits`' exits for its default ready_within of 10 s, five lines, and then ends 5 with R0102 and the last lines, as its checks want.
- `bash scripts/one-application.sh U`: exit 0; U.1, U.2 and U.5 pass, U.3 and U.4 skip with no machine. U.2 printed `            declared docker.io/library/busybox@sha256:0e04b963..., an index: an index names one manifest for each platform, ...` under `  image     sha256:48239e3c... (generation 1, running)`.
- `bash scripts/stage5.sh`: exit 0, its last line `PASS`; 4L skips on the laptop.
- `bash scripts/precheck.sh scripts/first-apply.sh`: build, vet, imports, stage1 and stage1 through a symbolic link pass; `PRECHECK FAIL: first-apply`, at 8.5's check above.
- `gofmt -l cmd internal`: nothing. `GOOS=linux go vet ./internal/cli/ ./cmd/nextgen/`: clean. `shellcheck -S warning` of the two scripts: clean.

### The break

The new branch taken out: the diagnosis's test without `&& !t.rideOut(w, d)`, as before this change. The copy of first-apply.sh: 8.1 to 8.6 pass, and `FAIL in step "8.7 a start that exits, and the next start ready": apply --wait through a start that exited and one that was ready exited 5, want 0`, its output ending at mends' first exit: `not converged: workload mends rev 1.1 has a diagnosis open` and `error[R0102] mends exits on start: code 1 after 0.3 s, before it was ever ready`. Restored, 8.7 passes.

### Fix round

- **Fault 1, apply --wait ends 5 at a first exit that mends itself.** Changed: `internal/cli/applywait.go`. Fails before, passes after: 8.7's first half, in the copy of `scripts/first-apply.sh` (the break above is the code before).
- **Fault 2, view shows a digest other than the one declared, with no word why.** Changed: `internal/cli/nodes.go`, `scripts/oneapp/hints/6.md`. Shown by `bash scripts/one-application.sh U`, U.2's new check; before, view printed no `declared` line.

### For the documents

- **`docs/getting-started.md`, "When it did not work",** after "It exits 5 then, and 6 when it stopped waiting before the page was decided (a pull still running).": "A process that exits as it starts (R0102), as a server does whose database does not answer yet, is started again after a short backoff, and apply waits for it until its `ready_within` has passed: it says so, and ends with 0 if a later start is ready. Every other code ends the wait at once." The row of R0102 gains: "Apply waits for another start until `ready_within`."
- **`docs/design.md`**, where apply --wait is described: the same sentence, and that it reads one diagnosis, R0102, as one a start can mend.
- No ADR changes and no new term.

### New: for the owner to overturn

- **Design.** Only R0102 is waited out. R0104 (exited after it was ready) ends the wait at once, though a restart may mend it too.
- **Design.** The time is the workload's ready_within from the first start the wait counted, not from each start. A backoff longer than what is left of it ends the wait with 5 while the node still starts the workload again.
- **Code.** One line for each exit the wait goes on past, keyed on the instance's failures in a row; the count of starts is the generations from the first start counted to the one that converged.
- **Code.** view's image line is unchanged, and the declared reference is a second line, read from the generation's placement by one more request; the line names the agent's rule, not the platform, which no report carries.
- **Code.** 8.7's two workloads are two items in the fake node's script at the set-up, outside 8.7's own lines.

### Not verified

- Anything on a node: the application of `examples/tasks` was not started again with this change; whether its server's restart lands inside its ready_within of 60 s is from W0.0's figures (ready about 10 s after Postgres), not run.
- A backoff longer than the time left: by reading it ends 5, as before.
- An R0102 whose start and end both fall between two reads of the wait (every 0.25 s): the first generation is then guessed from the instance's state, and the count of starts may be one off. Not forced.
- Two workloads in one apply, one waiting out an R0102 while the other converges: by reading each is decided on its own, as before.
- The `an index` line on a real node, where the declared digest is an index: the fake node only stands in.

## Build log: D

Slice D, another device, built on the laptop on commit `a412f28` with one server, one fake node and the gateway in its test mode. No machine was used. The browser steps are written and print SKIP by name; none ran. No seed, kind, diagnosis or node protocol changed, no code was allocated, and `release.Version` is unchanged.

### What was built

- **`internal/agent/gateway/root.go`**, new. Port 80 serves the cluster's root at one fixed path, `/.nextgen/root.pem`. GET and HEAD get the root as PEM, `application/x-x509-ca-cert`, `Content-Disposition: attachment; filename="root.pem"`, `Cache-Control: no-store`, `nosniff`. Any other method there gets 405 with `Allow: GET, HEAD`. With no root to serve, the path gets 404 and a message naming `nextgen authority root`. The root is taken from the chains the gateway already serves on 443, once at each snapshot, and only when exactly one chain ends in a root of the route authority's shape: self-signed, an authority, a critical name constraint that permits one DNS domain ending in `.internal`, it signed the chain's leaf, and every name of the leaf is under that domain. Two such roots, and none is served and the log says why. The bytes are the PEM `nextgen authority root` prints, byte for byte. The gateway's `loaded:` line gains `root: sha256:… for DOMAIN at /.nextgen/root.pem on port 80`, or why there is none.
- **`internal/agent/gateway/root_test.go`**, new. One test: the cluster's chain is chosen among four that are not of its shape (a root with no constraint, a leaf outside its root's domain, a domain not under `.internal`), and none is served when a second chain of the same shape is there.
- **`internal/agent/gateway/proxy.go`.** The port 80 handler matches the request target, as received, against `RootPath` before it looks at the host. A query, a trailing slash, an encoded letter, dot segments or an absolute address do not match, and fall to the old answers. The table carries the root, set before the table is stored. The header's port 80 line says what it answers.
- **`internal/derive/routes.go`.** `ClusterRoot(chain, domain)`, the checks `authority root` made before, moved here so the plan and the command read the root through one function; `RootFingerprint`; `ClusterRootPath`. `ClusterRouteLines` takes the fingerprint and prints three lines after the hosts line: the root's address on port 80, its fingerprint as `authority root` prints it, and to trust the file only if the device shows that fingerprint. Before the domain's certificate is issued the fingerprint line says it is not known yet. The domain's limits line names the path too.
- **`internal/admission/routes.go`.** For a route with `certificate: cluster`, admission reads the domain's live certificate decision in the root tenant, through the certificate kind's index on its domain, as `issuedFor` does, and passes the root's fingerprint. A domain new in the changeset has none.
- **`internal/cli/authority.go`.** `authority root` calls `derive.ClusterRoot` and `derive.RootFingerprint`. Its line keeps its form, which `docs/getting-started.md` quotes.
- **`scripts/one-application.d/device.sh`**, new, group D, with a row `D:device.sh` and a line in the header of `scripts/one-application.sh`. D.1p and D.1 run on this computer. D.1 again, and D.2 to D.5, run on N and D (`ONEAPP_N_SSH`, `ONEAPP_D_SSH`) through `scripts/oneapp/b` and two scripts it sends beside `b.py`: `d3.py` (a second Chromium profile) and `d4.py` (the application through the first profile, using `fill.FETCH`). Both are parsed on this computer at each run.
- **`scripts/oneapp/hints/3.md`.** Hint 3.2 is now the fetch from port 80 and the fingerprint's comparison; the sources are named. Still five hints.

### What holds by construction, and how

- **Port 80 serves nothing but the root and the redirect.** The plain listener's one handler has three answers: the exact request target `/.nextgen/root.pem` (the root, 405 or 404), a host routed on that address (308 to HTTPS), and anything else (404 `not found`). The comparison is on the bytes of the request line, not on a path that has been cleaned, so no spelling reaches the root but the one. Nothing on port 80 reads a file or reaches a backend. Malformed requests get Go's own 400.
- **The fetched root is the cluster's.** The bytes come only from the chains in the gateway's snapshot. The agent builds the snapshot from what the control plane sends over the node session: the certificates of root-tenant domain decisions. Nothing in a request chooses them. Admission keeps one domain with `certificates: cluster`; an ACME chain ends in an intermediate, not a self-signed root; a supplied certificate is not built. A second candidate makes the gateway serve none rather than choose.
- **The code page gives nothing to a browser that was not shown the code.** Unchanged by this slice, and so by reading (`builtin.go`). A code is an HMAC, under the gateway's key, of a random value sealed in the browser's own host-only cookie. The page reads only its `state` parameter and that cookie. Another browser with the same address holds another value and is shown another code. The admit matches by code, so only the browser holding the cookie the code came from is admitted. D.3 tries it with the first profile's code in the address.

### What a person trusts when they compare the fingerprint

The comparison shows that the file on the device has the same SHA-256 as the root `nextgen authority root` reads from the control plane's store. That holds only if the person reads the fingerprint on the node over a channel they already trust (its console, or SSH to a host key they know), reads all 64 characters, and installs the file they compared. It does not show that the plain HTTP fetch was private. Anyone on the path can see that the device fetched a root, and can swap it; the comparison is the only defence against a swap. It shows nothing about the device itself. Someone who skips the comparison trusts whatever the network gave them. If that was the cluster's root, the name constraint limits it to names under the cluster's domain, which W0.1n showed one browser enforcing. A swapped root carries whatever constraint its maker chose, which may be none.

### Which objects admission reads, and who is shown the lines

For a route with `certificate: cluster` under the cluster's own domain: the domain object (read before, for the route), then the certificate decisions indexed by that domain's identity, in the root tenant, of which it uses a live one whose chain passes `ClusterRoot`. The read is admission's, in the store, not the token's. A token whose line is the route's tenant may not read the domain (`get domain home --tenant root` answers H0101). It is shown the same three lines in its plan, as D.1p checks. The fingerprint is public by nature: the gateway sends the root after the leaf in every handshake of a route under the domain, and serves it on port 80.

### Results

On the laptop (Darwin arm64), each once, with `NEXTGEN` unset:

- `bash scripts/one-application.sh D`:

```text
PASS D.1p the plan of a route names where the gateway serves the root and the fingerprint authority root prints, and a token on the route's tenant alone is shown the same
PASS D.1 the device fetches the root from the gateway on port 80, and its fingerprint is the one authority root prints; any other path on port 80 with no route gets 404
SKIP D.1 on N and D, D.2, D.3, D.4, D.5: ONEAPP_N_SSH and ONEAPP_D_SSH are not both set (N after W0.0, and a device D)
one-application.sh: 2 passed, 0 failed, 1 skipped
PASS one application: groups D
```

  The route's plan, as D.1p printed it:

```text
in a browser on another device, the device trusts the root, and its hosts file holds this line:
  127.0.0.1 tasks.home.internal sign-in.home.internal
the device fetches the root from the gateway, over plain HTTP on port 80: http://127.0.0.1/.nextgen/root.pem
  its fingerprint, which `nextgen authority root` prints on the node: sha256:0d404241…dc35b70e
  trust the file only if the device shows this fingerprint for it: plain HTTP can be changed on the way, and any other root is someone else's, which may vouch for any name at all
```

  D.1 found GET of the plan's address byte for byte what `authority root` prints, at hosts `127.0.0.1`, `nothing.example`, the route's and the sign-in host's. HEAD gave 200 with no body. POST, PUT, DELETE and OPTIONS gave 405. Seventeen other requests at a host with no route gave 404 `not found`: other paths, a query, a trailing slash, near spellings, an encoded letter, dot segments, the sign-in path and an absolute address. A routed host's other path gave 308 to HTTPS.
- `bash scripts/precheck.sh scripts/one-application.sh D`: build, vet, imports, `stage1`, `stage1-symlink` and `one-application` passed; `PRECHECK PASS (logs removed)`.
- `scripts/stage5.sh`: `PASS`; 1.8, 2.8, the type check of `tickets.ts` and 4L printed SKIP, as before.
- `scripts/sign-in-cp.sh`: `sign-in-cp: every step passed`. It reads `bin/nextgen` when `NEXTGEN` is unset and does not build it. The first run stopped at its protocol check because a fresh worktree has no `bin/nextgen`. It passed once `bin/nextgen` was built from this tree; the binary was then removed.
- `scripts/first-apply.sh`: 8.1 to 8.4 passed. 8.5 failed on the base commit's files, not on this slice: `scripts older than the wait that pass --wait or set NEXTGEN_APPLY_WAIT: verify/attack/icheck/k2.sh verify/attack/icheck/k3.sh`. The step greps the tree. Those two scripts came with the check of slice I and use `apply --wait` on purpose. The step's list of newer scripts needs `verify/attack/icheck/`, in a file this slice does not hold. 8.6 was not reached.
- `go test ./internal/agent/gateway/` passed; `go vet ./internal/... ./cmd/...` was clean; `gofmt -l cmd internal` printed nothing.

### The breaks

- **The plan's break: the root the gateway serves is another cluster's.** `ONEAPP_BREAK=root` starts a second server on another root key, only to make its sealed key, and signs the route's name with that cluster's authority (`authority test-sign`). The gateway is handed that certificate in place of this cluster's. D.1 fails on the fingerprint:

```text
FAIL D.1 the root the gateway serves is sha256:04472466…21c83a; authority root prints sha256:dc6c7bfa…f261a3
```

- **D.1p's:** admission passing no fingerprint, built into a binary of its own and run with `NEXTGEN` set to it. D.1p fails with `the owner's plan names the fingerprint ""`; D.1 passes.
- **Port 80's strictness:** the handler matching any path that begins with `RootPath` once cleaned, in place of the exact request target. D.1 fails with `not 404 "not found": /.nextgen/root.pem?x=1:200 /.nextgen/root.pem/:200 /.nextgen/%72oot.pem:200 absolute-form:200`.

After each break the file was put back and its SHA-256 was the same as before.

### Pins

Unchanged. From a build of this tree:

```text
$ nextgen debug seed --check
ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b
$ nextgen debug protocol --check
ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92
```

### D.2 to D.5 on machines: what they need

`ONEAPP_N_SSH` and `ONEAPP_D_SSH`, as for W0. N must be installed from this tree, since the gateway that serves the root is the agent's, with W0.0 done: the application of `examples/tasks` ready behind gateway `home` with its sign-in host. D needs `b --install`; the script runs it when `/opt/oneapp-b/venv` is missing. D.2 takes W0.1's trusted root and hosts line off D and starts both profiles afresh. D.5 reboots N and waits up to ten minutes for the application. Then `scripts/one-application.sh D`. Nothing on the machines was run.

### New: for the owner to overturn

1. **Design.** The root served on port 80 is chosen from the chains the gateway serves, by shape: a self-signed authority whose critical constraint permits one domain under `.internal` and which signed the leaf. Two such roots, and none is served. The control plane sends no root of its own, so the node protocol does not change.
2. **Code.** Port 80 compares the request target, as received, with `/.nextgen/root.pem`; any other spelling falls to the 308 or the 404. Every host gets the root at that path, a routed host's included.
3. **Design: the words.** The plan of a route prints the root's address, its fingerprint and the line to trust the file only if the fingerprint matches, after the hosts line. Before the certificate is issued it says the fingerprint is not known yet. The domain's limits line names the path.
4. **Design.** A token below the root is shown the root's fingerprint in its plan, though it may not read the domain or its certificate: admission reads them.
5. **Code.** The answer is PEM with type `application/x-x509-ca-cert`, attachment `root.pem`, `no-store`.
6. **Code.** `derive.ClusterRoot` is the one check of the root for `authority root` and the plan, moved from `internal/cli`.

### Not verified

- Every step on machines: D.1 on N and D, D.2 to D.5, `d3.py` and `d4.py`. Neither script has run. `d4.py`'s login selectors (`#username`, `#password`, a button with Login) come from reading, not from the application's page. `d3.py` starts a second Chromium headless through Playwright with the executable `b.py` uses.
- That the PEM with this type is offered for install on a phone, on macOS or on Windows. Decision 10 says the page gives each system's trust steps; `docs/getting-started.md` is not changed here.
- Whether the plan of an unchanged route prints its lines, which a person on N would read again.
- A real agent's gateway serving the root. Only the gateway's test mode served it here, from a snapshot built in the script out of what the fake node was sent.
- A domain renamed while the old certificate is still sent, where the gateway should serve none until one is left.
- `scripts/first-apply.sh` 8.6, after the base's 8.5 failure.

## Build log: C

Slice C on the laptop, on commit `a412f28`, with one server and one fake node; no machine was used. Decision 6 is built in the example's declaration, the secret commands end by naming what moved, and group C of `scripts/one-application.sh` holds the five steps: what a fake node and a shell can show runs, and the three steps that need a real Postgres are written and skip by name. No seed, kind, diagnosis code or node protocol changed, and `release.Version` is unchanged.

### What was built

- **`examples/tasks/app.ts`, the password step.** The database's start command now begins with a shell step that runs when `$PGDATA/PG_VERSION` is there, that is, on data that is already there. It starts Postgres with `pg_ctl` on a socket in a folder of the instance's own (`mktemp -d`), with `listen_addresses=''`, `log_statement=none`, `log_min_error_statement=panic` and `log_min_duration_statement=-1`. `psql -X -q -w` connects over that socket and reads its script on standard input from a quoted here-document: `\set VERBOSITY terse`, `\set SHOW_CONTEXT never`, the same three log settings and `password_encryption = 'scram-sha-256'` as session settings, then ``\set pw `cat /run/secrets/db-password` `` and `ALTER ROLE :"role" PASSWORD :'pw'`. Postgres is stopped (`pg_ctl -m fast`), `POSTGRES_PASSWORD_FILE` is unset, and the image's entrypoint starts the server as before. A secret file that is missing or empty, a Postgres that does not start on its socket, or a `psql` that fails each exit 1 with one line that ends "not serving" and holds no value. The step prints one line when it set the password: "password step: the role's password is the secret's present version, set over a socket of this instance's own before serving". On the first start, with no `PG_VERSION`, the step does nothing and the entrypoint makes the data from the same file, as before. The secret's path is one constant, `dbPassword`, used by both workloads. The header's list of what the declaration says that the compose example does not gains the step.
- **`internal/cli/secret.go`, the commands' last lines.** A new function, `printSecretEnd`, called after the changeset is printed by every secret command that writes a version or moves workloads (`generate`, `set`, `roll`; not `destroy`, and not `--json`). For each workload the plan moves: "restarted: workload W, which now runs version N of secret S". For each other object: "moved: KIND NAME, which now runs ...". For each earlier version the moves left: "kept: version N of secret S, with its value; nothing runs it now. nextgen secret destroy S --version N --tenant T destroys its value", or "... with its value: KIND NAME still runs it" when a held workload stays on it. When nothing moved and earlier versions exist, one line says they are kept and how to list and destroy them. With `--plan` the same lines are conditional ("would restart", "would run", "would be kept", "nothing would run it then", "would destroy") and a last line says "nothing was written: this is the plan; the same command without --plan does it". The lines name objects and versions only; nothing in the function can reach a value, since `secrets.Reply` carries none.
- **`scripts/one-application.d/credential.sh`, new: group C.** In `upgrade.sh`'s frame: one server, one fake node at time scale 10, the tenant `home` made as the documented install leaves it, the two secrets generated, `examples/tasks` evaluated by the server (`nextgen evaluate --json`) and applied. On the laptop it prints `PASS C.1s`, `PASS C.2`, `PASS C.1f`, `PASS C.4` and `PASS C.3f`; with `ONEAPP_C_SSH` set it goes on to the plan's own `C.1`, `C.3` and `C.5` on a real node, and with none it prints `SKIP C.1`, `SKIP C.3` and `SKIP C.5` by name. Its header says what each step shows and needs.
- **`scripts/one-application.sh`.** The table gains `C:credential.sh`, and the header a line for group C.
- **`scripts/oneapp/hints/7.md`, rewritten.** Five hints, as before, each from a script that passes or says it is not yet run: 7.1 the one command, with `--plan` first; 7.2 why a Postgres declared as the compose example declares it keeps the old password; 7.3 the password step, where it is in the repository and what it does; 7.4 the old version kept and the line that destroys it; 7.5 `secret_versions`, as before. The two hints that described a hand-made job that no script had run are gone.

### How the password reaches Postgres, and where it cannot go

The value is made by the control plane (`secret generate` takes no value and prints none), kept encrypted in the store, sent to the node, and written by the agent into its ramfs at `/run/nextgen/secrets`, mode 0400, from where it is bound into the instance at `/run/secrets/db-password`. From there, on data that is already there:

1. `cat /run/secrets/db-password`, run by `psql` for its backquoted `\set`, writes the value to a pipe that `psql` reads into a variable in its own memory. `cat` and the shell are given the file's name, never its content.
2. `psql` sends `ALTER ROLE ... PASSWORD '<value>'` over the unix socket in the instance's own folder (`mktemp -d`, mode 0700) to the Postgres it started, which has no TCP listener. Postgres stores a SCRAM verifier in its catalogue, in the volume. The value itself is written to no file.

Why the value cannot appear where C.3 says it must not, each by construction:

- **No argument.** Every argument of every process the step runs is a fixed word, a path, a socket folder or the role's name. The value is read by `psql` from a pipe, and the statement that carries it travels on the socket.
- **No environment.** The value is never put in a variable of the shell. On data that is there, `POSTGRES_PASSWORD_FILE` is unset before the entrypoint, so the entrypoint's `file_env` never reads the file and never exports `POSTGRES_PASSWORD`. The server workload reads its copy through `VIKUNJA_DATABASE_PASSWORD_FILE`, a path, as before.
- **No line of output, which the API serves.** The step's own lines are fixed words. `pg_ctl -s` prints only errors. The Postgres it starts logs no statement, not even a failing one (`log_statement=none`, `log_min_error_statement=panic`, `log_min_duration_statement=-1` on its command line), and the session sets the same three again before the `ALTER ROLE`, so a setting stored on the role or the database cannot bring the statement back into the log. `psql -q` echoes nothing, `-X` reads no `psqlrc`, and its errors are terse with no context, so an error does not quote the statement. A `psql` that is not interactive keeps no history.
- **No file outside an instance.** The step writes nothing but the socket folder, which it removes. The secret's file is the agent's, in memory, as for every secret.

What the construction leaves, said here and in the comment above the step: on the very first start, the image's entrypoint reads the file and exports `POSTGRES_PASSWORD` into its own environment and the server's, inside the instance's sandbox, until its next start; a process that can read that environment can already read the file. The value is in the memory of `psql` and of the Postgres it started while the step runs, and on the socket between them. The verifier, not the value, is in the volume and its backups.

### Differences from the plan, and why

- **The script is group C of `scripts/one-application.sh`, not `scripts/rotate.sh`.** The brief chose it: the plan's other slices since the split live in `scripts/one-application.d/`, one file for each frame, and C uses a fake node's frame and a machine's, as U does.
- **Three steps on the laptop stand beside the plan's five.** C.1 and C.3 need a real Postgres; what the laptop can show of them is printed as `C.1s` (the start command, run by `sh` with stand-ins for `pg_ctl`, `psql` and the entrypoint), `C.1f` (the rotation on the fake node) and `C.3f` (the scan on the laptop). The plan's own `PASS C.1` and `PASS C.3` lines are printed only by the machine steps, word for word.
- **C.5 puts the volume back by copying its data folder's files with the database held, not with `volume restore`.** It shows decision 6 alone: a database on data from before the rotation takes the present password. Slice R's real-node steps are not run either, and a restore from a backup would add restic and a target to the step's needs. The restore's own plan saying that a secret changed since the backup ("What could go wrong", 2) is not built here.
- **The ending applies to `roll` too.** The plan names `generate` and `set`; `roll` moves workloads in the same way and ends with the same lines.
- **No change to `secret generate`'s earlier lines.** It already named each move ("workload tasks: version 1 -> 2; restarts instance tasks/0 at a new placement generation"); the new lines come after the changeset, where a person reads last, and `scripts/stage2.sh`'s checks of the earlier lines hold unchanged.

### Shortcuts and pins

- The stand-ins in C.1s are three links to one small script that records its name, its arguments, its environment and, for `psql`, its input, and that runs the backquoted command of a `\set` as `psql` would, keeping only the SHA-256 of what it read. The command is the one the server evaluated, with one text changed, the secret's path, to a file in the run's folder; the declaration's environment is given to it the same way.
- C.3f reveals both versions as the owner into files of the run's folder (mode 0600), and looks for them raw and in base64 at each of the three alignments, as the node protocol carries a value. Each scan is shown to find what is there: the same scan over the secret's own file finds 1, and over the revealed values finds 2.
- Pins unchanged: `nextgen debug seed --check` prints `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`, and `nextgen debug protocol --check` prints `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.

### Results, with the commands

On the laptop (Darwin arm64), one fake node at time scale 10, each command once, with `NEXTGEN` unset unless said.

`scripts/one-application.sh C` printed:

```text
PASS C.1s the database's start command, run with stand-ins for Postgres's tools: on data that is already there it sets the role's password from the secret's file, over a socket of its own with no TCP listener, before the server starts; on the first start the image's entrypoint makes the data from the same file; a start that cannot set it serves nothing
PASS C.2 the plan of that command, shown first with --plan, names the workloads that restart and writes nothing
PASS C.1f one command, secret generate, on the fake node: one changeset moves both workloads to the new version, each is restarted at a new generation, and the command ends by naming both and the version each now runs
PASS C.4 the old version is kept, and the output gives the command that destroys it
PASS C.3f no value of either version is in the commands typed, their output, the instances' output as the API serves it, the server's folder and logs, or the fake node's folder and log; the start command's part is C.1s
SKIP C.1 one command, secret generate, on a running application with real Postgres: ONEAPP_C_SSH is not set: no node with the application
SKIP C.3 no value of either version in the command, its output, either instance's output or a file outside an instance, on a real node: ONEAPP_C_SSH is not set
SKIP C.5 the database's volume put back as it was before the rotation, on a real node: ONEAPP_C_SSH is not set
PASS one application: groups C
```

C.1s, on data that is there: `pg_ctl psql pg_ctl docker-entrypoint.sh`, in that order; on the first start the entrypoint alone, given `POSTGRES_PASSWORD_FILE`; a failed `psql` exits 1 with Postgres stopped and no entrypoint; an empty secret file exits 1 with no call; "scan: 1 values looked for in 11 places; 0 found". C.2's revisions stayed 1.1, 1.1 and 1.1, the latest version 1, no generation moved. The command, as C.1f printed it:

```text
secret root/home/tasks-db: version 2
  field password: generated, 32 characters from A-Z, a-z and 0-9; shown to nobody; revealed: never
  workload tasks: version 1 -> 2; restarts instance tasks/0 at a new placement generation
  workload tasks-db: version 1 -> 2; restarts instance tasks-db/0 at a new placement generation
committed at index 1.18
changeset 01a26e58-…, 3 outcomes
  update secret tasks-db … rev 1.2
  update workload tasks … rev 1.2
  update workload tasks-db … rev 1.2
restarted: workload tasks, which now runs version 2 of secret tasks-db
restarted: workload tasks-db, which now runs version 2 of secret tasks-db
kept: version 1 of secret tasks-db, with its value; nothing runs it now. nextgen secret destroy tasks-db --version 1 --tenant root/home destroys its value
```

With `--plan` the last lines read "would restart: workload tasks, which would run version 2 of secret tasks-db", the same for `tasks-db`, "would be kept: version 1 of secret tasks-db, with its value; nothing would run it then. nextgen secret destroy tasks-db --version 1 --tenant root/home would destroy its value" and "nothing was written: this is the plan; the same command without --plan does it". In C.4, the printed command run with `--plan` said "secret root/home/tasks-db: the value of version 1 would be destroyed; its record stays". C.3f: "scan: 2 values looked for in 10 places; 0 found".

**The pre-check.** `scripts/precheck.sh scripts/one-application.sh C`, with `NEXTGEN` unset: build, vet, imports, stage1, stage1-symlink and one-application passed, and it printed `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` printed nothing; `bash -n` and `shellcheck` pass on `credential.sh` and on its node half, taken out of it.

**The script that covers secrets today** is `scripts/stage2.sh`, its secrets section (about lines 1360 to 1480: S0401, P0501 to P0506, S0403, generate, set, roll and destroy with held workloads). `scripts/stage2.sh` was run once and printed `PASS`. It checks the lines a secret command printed before this slice, and they are unchanged; it does not check the new last lines.

### The breaks

- **The plan's break, on the laptop: the password step taken out.** `ONEAPP_BREAK=pwstep scripts/one-application.sh C` removes `${passwordStep}` before the entrypoint in the run's copy of `examples/tasks/app.ts`. C.1s failed:

  ```text
  BREAK: the password step is out of the database's start command, in the run's copy of examples/tasks
  FAIL in step "C.1s the database's start command, with stand-ins for Postgres's tools": on data that is there, the calls were [docker-entrypoint.sh ], want [pg_ctl psql pg_ctl docker-entrypoint.sh ]: the server must start only after the password step: stand-in entrypoint: the server would start here
  ```

  The fake node does not run a command, so C.1f to C.4 cannot fail on it. On a real node C.1 would fail as the plan says: the database starts on its data with the old password and the server, given the new one, is refused.
- **The commands' last lines cut out.** A binary built with `printSecretEnd` returning at once, given as `NEXTGEN`. C.1s passed, then C.2 failed: `output lacks "would restart: workload tasks, which would run version 2 of secret tasks-db"`. C.1f and C.4 check the same lines and were not reached; the script stops at its first failure. Restored, and the run above is on the restored tree.
- **The scans** are each shown to find what is there in every run (above), in place of a break.

### Written and not run: C.1, C.3 and C.5 on a real node

They run when `ONEAPP_C_SSH` is set (and `ONEAPP_SSH_CONFIG`, if the machine needs it), each read from the environment or `experiments/local.env` and never printed, as `install.sh` and `upgrade.sh` read theirs. The run: `ONEAPP_C_SSH=<host> ONEAPP_SSH_CONFIG=<file> scripts/one-application.sh C`, with `NEXTGEN` unset or set; the laptop's steps run first either way. The machine needs:

- an install from a bundle of this tree, with `install --data` (a volume group named `nextgen`), as W0.0 leaves its node N; `nextgen` on root's PATH and the owner's credential at `/etc/nextgen/owner.token`; passwordless `sudo`; `python3`, `curl`, `tar` and `mountpoint`; not marked live (`/etc/nextgen/live`);
- the tenant `root/home` with its gateway, as W0.0 leaves it. The application may be there or not: the script applies this tree's `examples/tasks/tasks.ts` (which changes the database's command, so the database restarts once), generating the two secrets if they are missing. It refuses a node whose server runs another image than this tree declares, since the walk's task 6 upgrades it and the script would not take it back;
- outbound access to the registry for the two images, as W0.0 had.

The node's half is written to `/var/tmp/oneapp-c` (mode 0700) with `scripts/oneapp/harness.py`, and run there as root. In order: the application applied and ready; C.5's copy (the database held with `hold: recovering`, the files of its volume's data folder tarred with their owners, the hold lifted); C.1 (an account registered, signed in, a project written and read back through the API from the node; `secret generate tasks-db password`; both workloads at a new generation and ready, the database's output saying the password step set it; the read and write again; the old version, put file to file into a secret of the harness's own, tried by a job and refused by Postgres, `harness.py probe`); C.3 (every version of every secret in `root/home` and `root`, revealed into a folder under `/run`, looked for raw and in base64 in the command, its output, both workloads' output of every generation since the application was ready as the API serves it, the journal since the run began, `/proc/*/cmdline` and `/proc/*/environ` of every process on the host, and every file under `/var/lib/nextgen`, `/etc/nextgen`, `/var/log`, `/root`, `/home`, `/tmp` and `/var/tmp`, files over 1 GiB named and not read); C.5 (held again, the data folder emptied and the copy put back, the hold lifted; the database's output says "Skipping initialization", never "initdb", and the password step's line; a new account registers, signs in, writes and reads). The folder is removed after a pass and kept after a failure. The application stays applied, at the rotated version.

What the machine would show under the break: C.1 fails. The database starts on its data with the old password, the server, given the new one, is refused ("password authentication failed"), and the read and write after the rotation fails with "the application did not register and sign in".

### Limits

- The step costs one more start and stop of Postgres at every start on data that is there: on the stand-ins nothing, on a real Postgres a few seconds, not measured.
- The server and the database restart together. The server may be refused once while the database runs its step, exit, and be started again by the node; `apply --wait` may then say "not converged" for a failure that mends itself (W0.0's finding, not fixed here).
- The step needs the image's local rule to admit the role over the socket with no password, which the image's `initdb` writes (`local all all trust`). A database whose `pg_hba.conf` was changed to ask for a password on the socket would not start, and would say "the role's password was not set from the secret: not serving".
- Postgres only. Each kind of database needs its own step, and a person who declares a database from its compose example will not write it unprompted: the page must give it where a database is first declared (decision 6, Cost).
- The old version is kept until a person destroys it. A held workload that still runs it is named on the "kept" line.
- One fake node, and stand-ins in place of Postgres's tools; one run of each step.

### Decisions, each new: for the owner to overturn

1. **Code.** The password step's form: Postgres on a private socket with statement logging off, `psql` reading the file itself with a backquoted `\set`, the statement's log settings set again in the session, terse errors.
2. **Code.** On data that is there, `POSTGRES_PASSWORD_FILE` is unset before the entrypoint, so the entrypoint never exports the value.
3. **Code.** A start that cannot set the password exits 1 and serves nothing, rather than serving on the old password.
4. **Code.** The secret commands' last lines: "restarted:", "moved:", "kept:" and, with `--plan`, the conditional and "nothing was written". They come after the changeset, and earlier lines are unchanged.
5. **Code.** C.5 puts the volume back by copying its data folder's files with the database held, not with `volume restore`.
6. **Code.** The machine steps assume a node as W0.0 leaves it, refuse one whose server runs another image than this tree declares, and leave the application applied and rotated.
7. **Code.** The laptop's parts are printed as `C.1s`, `C.1f` and `C.3f`, beside the plan's lines, which only a real node prints.

No diagnosis code was needed.

### For the ADRs and `CONTEXT.md`

- [ADR 0029](../../../docs/adr/0029-secrets.md), consequences: "A database that also holds a password, such as Postgres, is declared so that its start command sets its own password from the secret's file at every start, over its own socket, before it serves. A rotation is then the one command `nextgen secret generate`, which restarts the database and every workload that runs the secret together, and a database started on data from before a rotation takes the present password. The platform does not know the step is there. The secret commands end by naming each workload that restarted and the version it now runs, and the earlier version kept with the command that destroys it."
- `CONTEXT.md`: no new term.

### Invariants the steps prove

- C.1s: on data that is there, the server starts only after the step set the password; the value is in no argument, no environment and no output of any process the command runs, nor in `psql`'s input; a step that fails starts no server.
- C.2: the plan writes nothing: the secret's and both workloads' revisions, the latest version and the instances' generations are unchanged.
- C.1f: one changeset moves every workload that runs the secret to the new version and restarts each.
- C.4: a rotation destroys no version.
- C.3f: no value of either version is in the commands, their output, the instances' output as the API serves it, or the server's and the fake node's folders and logs.

### The feature table's sentence

> A database's password is rotated by one command, `nextgen secret generate`, when the database's start command sets its password from the secret at every start, as `examples/tasks` does: both workloads restart, the old version is kept with the line that destroys it, and the value reaches no argument, environment or output. Shown on a fake node and with stand-ins for Postgres's tools; not yet run on a real Postgres.

### Not verified

- C.1, C.3 and C.5 on a real node: a real Postgres taking the password at start, the old one refused, the scan of a real node, a data folder put back.
- That the image's local rule is `trust` (read from the image's documentation and `initdb`'s default, not from the image).
- That the image's entrypoint keeps `POSTGRES_PASSWORD` in the server's environment after the first start (inferred from the entrypoint's source as remembered, not read here).
- That no setting stored on the role or the database can still log the statement: `log_statement`, `log_min_error_statement` and `log_min_duration_statement` are set again in the session; `auto_explain`, `pgaudit` and other modules are not loaded by the image and were not considered further.
- The time the step adds to a start, and to a restart under the agent's stop grace.
- A server that keeps its old connections across the database's restart.

## Build log: U, the check and its fix

An independent check of slice U's claim, on one test machine, narrowed it. One writer of a Pinned volume at a time held on every attack, read from the kernel and from a file on the volume: never two sandboxes of one instance with the volume, never two writers. "A generation the control plane has already replaced or stopped never starts on the volume" was broken in a window, reproduced in two runs of two. Nothing was lost and no two writers were seen, but a hold is what a restore rests on, so the window is closed in the agent, not reworded. The check's scripts are kept in `verify/attack/ucheck/`, with a README. Built on `54d6d9f`; nothing committed.

### The defect

A generation that had taken over read once, under the agent's lock, whether it was told to stop, when the old instance had ended (`exe.go`, the `late` read after `prepareThenReplace`). It then made its volumes, its cgroup, namespace and address, wrote its record as started, started its supervisor and was counted running, and nothing read the stop again in between: about 0.4 s on the check's machine. A newer generation or a hold that reached the agent in that stretch did not prevent the start. The replaced or held generation started on the volume and wrote until its stop ended, its whole stop grace when it ignores TERM. In the check's runs that was 99 and 102 lines by a replaced image's generation (`attacks.sh a3t`, twice) and 99 by a held workload's instance (`a4t`). The agent's log of the first: `prepared ...14 ... stopping ...13`, `stopped ...13`, `started ...14`, `stopped ...14`, `started ...15`. It has no `prepared ...15 ... while ...14 ran`, which the hand-over logs whenever a newer generation finds the current one running, so the newer set reached the agent before 14 was counted running. `run`, the path of an execution that is not pending, read the stop once in the same way, before `start`, and nothing read it after its preparation. By reading, the shape predates the slice.

### The fix

`internal/agent/agent/exe.go`, in `start`, which both paths share. The stop is read again under the agent's lock at each point after which the execution would touch the node:

- **Before the volumes are made**, after the preparation, and for a pending execution after its wait for the generations it replaces. For a pending execution this comes a few lines after the read that was there. For one made by `run` it is new: it also covers a stop that came during its pull and unpack, which nothing read before.
- **Before the supervisor is started**, after the record is written as started, in the same lock that marks the execution as never to start again (`ag.finished`).

An execution found stopped at either read starts nothing. The same `cleanup` a failed start uses undoes what this start made: the namespace and veth, the cgroup, the bundle, the secrets and the declared files. The record is marked ended. A volume is left as it is, mounted, with its data, as on a failed start and across every hand-over. The execution is reported `stopped`, as the existing "stopped ... before it started" case is, and the agent's log says which read caught it:

- `stopped ID after the generation it replaces ended, before it started`: a pending execution, before its volumes, the line the first read already printed;
- `stopped ID after it was prepared, before it started`: an execution made by `run`, before its volumes;
- `stopped ID after its volumes and namespace were made, before it started`: either, before its supervisor.

The ending is one function now, `stoppedBefore`, which the preparation's stopped case uses too, with its words unchanged. No seed, protocol, kind or diagnosis change. `handover.go`, `handover_test.go` and `agent.go` are unchanged.

### What is left of the window

A stop that lands after the second read and before the supervisor exists is not seen until the execution's `watch`, which stops it as a running one: TERM, then KILL at the end of its stop grace. That stretch is the supervisor's fork and exec in `sandbox.StartSupervisor`: finding the agent's own binary, opening `supervise.log` and `cmd.Start`, with no lock taken. It was not measured. By its steps it is about a millisecond, against about 0.4 s before. It cannot be closed while the read and the fork are two steps: closing it would need the agent's lock held across a process start, which this fix does not do, or a supervisor that reads the stop itself, which is more than this fix.

Seen by reading, not attacked, and not part of the window: a stop that lands just after the supervisor's fork, while `runsc run` is still making the sandbox, sends TERM to a container that may not exist yet. `runsc kill` then fails, and the instance runs until the KILL at the end of its stop grace. That is the stop of an execution that has started, as it was before the slice.

### No unit test

The frame in `handover_test.go` covers the order inside `prepareThenReplace` only, with no agent, no lock and no execution. `start` is built for Linux only and touches the machine at every step: records, volumes, namespaces, the supervisor. To land a stop between two of its steps, `start` would need a seam made only for the test. The machine's reproduction below is the evidence.

### The supervisor's addition: the cut tunnel's line

Added at the supervisor's request, from the last run of release 12 on two machines (`plans/release-12.md` on main has that build log; this tree's base does not). The line for a cut tunnel printed `has had no handshake since ... (180 s, past the bound of 180 s)`: the age was cut to whole seconds, so it could equal the bound it says it is past. `internal/agent/agent/path.go`, `pathCutLines`: the age in both of its cut lines is now rounded up to the next whole second. A peer is cut only once its age is past the bound, and the bound is a whole number of seconds, so the age printed is always greater than the bound. `path_test.go`, `TestPathCutLines`, gains two looks: 180.4 s reads `(181 s, past the bound of 180 s)`, and 30.001 s after a peer was added reads `(31 s, past the bound of 30 s)`. The break: the age cut to whole seconds again, and the test fails with `at 180.4 s: ["path: peer node-2 has had no handshake since 2027-01-15T08:00:00Z (180 s, past the bound of 180 s): ..."]`. Restored, it passes. Not run on a machine.

### Results, with the commands

One test machine made for the run through the supervisor's tool: Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB disk and an empty 8 GiB data disk. The check's own scripts were copied to it with this tree's Linux binary (`GOOS=linux GOARCH=amd64 CGO_ENABLED=0 nice -n 19 go build -p 2 ./cmd/nextgen`) at `bin/nextgen` beside them. Then `sudo UCHECK_HOST=<its hostname> bash setup.sh` ran, ending `started ...-0000000001`, and the attacks below each ran once with `sudo bash attacks.sh NAME`. The identifiers below are cut to the generation.

- **`a3t`, first run.** The old instance was setup's, which exits on TERM. The old instance's `stopped` line was seen at ...059584, and the newer apply returned at ...059639. The agent's log: `prepared ...02, its image pulled and unpacked, while ...01 ran: stopping ...01`, `stopped ...01`, `stopped ...02 after its volumes and namespace were made, before it started`, `started ...03`. The file: `2 writers, 2 runs`, generation 1's `m1` lines and then generation 3's `m12t2`. No line was written by generation 2 (`m12t1`), the replaced one. `file: longest overlap of two writers: 0 lines; never two writers interleaved`; `samples with two generations: device in mountinfo 0, an fd on the volume 0, runsc processes alive 0`.
- **`a3t`, second run.** The old instance ignores TERM for its 6 s grace, as in the check's runs. `stopped` was seen at ...085463, and the newer apply returned at ...085500. The log: `prepared ...04 ... stopping ...03`, `stopped ...03`, `stopped ...04 after its volumes and namespace were made, before it started`, `started ...05`. The file has 2 writers and 2 runs, generation 3's lines then generation 5's, with none by generation 4. The overlap is 0, and no sample has two generations.
- **`a4t`.** The hold's apply returned 39 ms after `stopped ...05` was seen. The log: `prepared ...06 ... stopping ...05`, `stopped ...05`, `stopped ...06 after its volumes and namespace were made, before it started`. While held: `runsc list: ; the file's last line: e4d5f013 m12t2 v1.36.1 398`, generation 5's last line. After the hold was lifted: `started ...07`. The file has 2 writers and 2 runs, generation 5's lines then generation 7's `m12t3 v1.37.0`. Generation 6 wrote nothing, and the overlap is 0.
- **`a1`, `a2pre`, `a2`: the plain change still works.** Each logged `prepared N ... stopping N-1`, `stopped N-1`, `started N`, with 2 writers, 2 runs, an overlap of 0 and no sample with two generations. The time with no sandbox was read from the samples' list of runsc processes, from the first sample without the old generation's sandbox to the first with the new one's. It came to 402 ms in `a1` and 426 ms in `a2`; the check read 416 and 402 ms on its machine. The fix adds a lock and a field read on this path and nothing else, so the difference is between runs.
- **The cost in `a3t`.** The replaced generation makes its volumes and namespace and then undoes them before the newest starts. With no sandbox: 1114 ms in the first run and 947 ms in the second. With the break (below) the newest started 7.2 s after the old instance ended, the replaced one's stop grace in between.
- After the runs, `view workload app`: `generation 14, running`, `outcome ... converged at 1.46 for rev 1.15`; `problems --tenant uc`: `no problems in root/uc: no diagnosis is open`.

Every stop the fix caught on the machine was caught by the second read, before the supervisor. The newer set reached the agent while the replaced generation made its volumes and namespace. The read before the volumes was never the one that caught it.

On the laptop, with `NEXTGEN` unset, once each after both changes:

- `nice -n 19 go test -p 2 -count=1 ./internal/agent/...`: `ok` for agent, drain, gateway, image, outlog, volume.
- `bash scripts/one-application.sh U`: `PASS U.1`, `PASS U.2`, `PASS U.5`; U.3 and U.4 `SKIP ... ONEAPP_B_SSH is not set: no machine b`; `PASS one application: groups U`.
- `bash scripts/precheck.sh scripts/first-apply.sh`: `PRECHECK PASS (logs removed)`.
- `nextgen debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. `nextgen debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.
- `gofmt -l internal/agent`: nothing. `GOOS=linux go vet ./internal/agent/agent/`: clean.
- The scripts in `verify/attack/ucheck/` pass neither `apply --wait` nor `NEXTGEN_APPLY_WAIT`: `scripts/first-apply.sh` 8.5's grep finds nothing in them.

### The break

Both new reads were taken out (`if false && ...`), built, and run on the same machine. The agent was killed with SIGKILL and started again on that binary: `took back 1 running`. Then `a3t`: `stopped ...10`, `started ...11`, `stopped ...11`, `started ...12`, with no `prepared ...12 ... while ...11 ran`. The file: `3 writers, 3 runs`, and `lines 2084-2182  id 37335392 m12t1 v1.37.0  counts 0-98`, 99 lines by the replaced generation over its whole stop grace, as in the check. The newer apply returned at ...181491, and the replaced generation's first runsc process was sampled at ...181648. Restored: `exe.go` is byte for byte the fixed file again, and the fixed binary was put back on the machine with the agent started again. One more `a3t` gave `stopped ...13 after its volumes and namespace were made, before it started`, `started ...14`, with no line by generation 13.

### For the documents

- **`docs/design.md`**, beside build log U's sentence: "A generation told to stop before it starts starts nothing: the agent reads the stop again before it makes the volumes and before it starts the sandbox. A stop that lands during the sandbox's own start, about a millisecond, stops it as a running instance." This replaces the narrower sentence that build log "U on a machine" proposed.
- No new term.

### New: for the owner to overturn

- **Code.** The stop is read at three points of a start: after the hand-over's wait (as before), before the volumes and before the supervisor. The last two are new, and they apply to every execution, not only to a pending one.
- **Code.** A stop found at the last read undoes the namespace, cgroup, bundle, secrets and files that this start made and leaves the volume mounted, as a failed start does.
- **Code.** Two new log lines: `stopped ID after it was prepared, before it started` and `stopped ID after its volumes and namespace were made, before it started`.
- **Code.** About a millisecond, the supervisor's fork and exec, is left open, and is not closed by holding the agent's lock across it.
- **Code, the supervisor's addition.** A cut tunnel's age is rounded up to the next whole second.

### Not verified

- `run`'s path, an execution that is not pending, told to stop during its preparation or after it. The new read before the volumes was never the one that caught a stop on the machine; it is shown by reading only.
- The width of what is left, the supervisor's fork and exec: by its steps, not measured.
- A stop that lands while `runsc run` makes the sandbox, after the fork.
- One run of each attack on one machine size, with one small image, and the server and agent run by hand, not by the installer's units. The check's other attacks (a3a, a3w, a3h, a4hp, a4hw, a4dp, a4dw, a5w, a5p, a6, end) were not run again on the fixed agent.
- Everything the check lists as not attacked, in `verify/attack/ucheck/README`.
- The cut tunnel's line on a machine.

## Build log: B, R, C and D on machines

The machine steps of slices B, R, C and D run on two test machines made for the run. N: Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB system disk and an empty second disk of 8 GiB. D: the same, with no second disk. N first ran W0.0, which installs the bundle of this tree, gives the node its data with `install --data`, and starts the application of `examples/tasks`. D held the backup target for B and R, and the browser for D. Every group passes. Both breaks fail as they should. The run found two faults, both in steps of the scripts that had never met a machine, and they are fixed there. Nothing in the product, the seed, the protocol, `examples/tasks` or the hints changed.

### Results, with the commands

From `experiments/first-build`, with `NEXTGEN` set to a build of this tree for the laptop. `ONEAPP_N_SSH`, `ONEAPP_D_SSH`, `ONEAPP_C_SSH` and `ONEAPP_SSH_CONFIG`, `OA_NODE_SSH`, `OA_TARGET_SSH` and `OA_SSH_CONFIG`, and the `R_*` variables of R's header name the two machines. Each time is the whole command's, the laptop's own steps included. One run each, in this order: W0, C, B, R, D. C ran before B because the second machine could not be made yet: the host had too little free memory, and the tool refused.

- **W0**, `scripts/one-application.sh W0`, with N alone, 127 s. `PASS W0.0 the application starts in the Sandbox class from the harness's own declaration: ...`, word for word. Its figures:
  - the bundle built in 32.4 s and copied in 4.3 s; install took 17.0 s and `install --data` 8.5 s;
  - from the apply, Postgres was ready in 15.8 s and the server in 26.1 s, each with its first pull;
  - `apply --wait` exited 0, riding out the server's first exit; there were three exits with a code that was not 0;
  - `free -m` on N with the application up: 1,902 MiB in all, 484 used, 518 free, 1,417 available, no swap.
- **C**, `scripts/one-application.sh C`, 58 s. The laptop's five steps passed as in "Build log: C". Then on N:
  - `PASS C.1 one command, secret generate, on a running application with real Postgres: both workloads restart, the application reads and writes after it, and Postgres refuses the old password`. Before the rotation, an account was registered and a project written and read back. The command printed its changeset of three outcomes and its four last lines. Afterwards a new account wrote and read a project, and a probe with the old password was refused.
  - `PASS C.3 no value of either version is in the command, its output, either instance's output as the API serves it, or a file outside an instance`. Four secret values were looked for in 8 places; 5,537 files were read, none over 1 GiB was skipped, and nothing was found.
  - `PASS C.5 the database's volume put back as it was before the rotation, the database starts, takes the present password, and the application reads and writes`. The data folder held 50 MB.
- **B**, `scripts/one-application.sh B`, 41 s. The laptop's B.4, B.1f, B.2f and B.3f passed. Then, word for word:
  - `PASS target up: rest-server 0.15.0 answers https on port 8000 under the target's authority as <D>; ...`;
  - `PASS B.1 backup target set, given an address, a credential file and an authority file, prints its plan and then every volume has a backup at the target; no value of the credential is in the command, its output or the store's log`. Its plan counted four volumes, the application's two among them. Each test volume's first backup was at the target within 12 s of the command.
  - `PASS B.2 the store's own backup goes to the same target at its next run, with no file edited by hand`. The unit exited 0, and the backup was listed 2 s later.
  - `PASS B.3 backup list --volume NAME prints each backup's identifier and time, newest first, with no address, repository name or key file given`;
  - `PASS B.4 a target on the cluster's own machine is refused in words that say why`.
  - Afterwards `backup list --tenant root/home` on N printed one line for the store and one for each of the application's volumes, each with its newest backup, taken by the command.
- **R**, `scripts/one-application.sh R`, 285 s, most of it waiting for a backup after the writes. The laptop's R.1, R.4, R.5 and R.6 passed. On N:
  - `PASS R.2 the restore: a row deleted after the time is back, a row written after the time is gone, a file in the second volume has the bytes it had then, and Postgres starts with no command`. Postgres's output said `Skipping initialization`. The gap between the two volumes' backups was 4 to 5 s.
  - `PASS R.3 the copy that was there is set aside on the node, and the command's last lines say where and how long it is kept`. Both `ngv-aside-...` volumes were in the volume group.
  - Before R, both volumes of the application were given `backup_every "5m"` by hand, through the harness's `reput` and `apply`, since by default the next backup after `backup target set` comes 24 hours later. `examples/tasks` was not changed.
- **D**, `scripts/one-application.sh D`, 86 s, the reboot included. `PASS D.1p` and the laptop's `PASS D.1`, then on N and D:
  - `PASS D.1 ...`, word for word: D fetched the root from N's gateway on port 80, its fingerprint the one `authority root` prints on N, and 6 other paths gave 404.
  - `PASS D.2 with the root trusted and the hosts line added, the browser loads the application with no warning, is shown a code, and after admit reaches the application with no further command`. The page went on by itself to the application's login page 2 s after the admit.
  - `PASS D.3 a second browser profile that types the first one's code is not signed in`. Before and after the admit, the second profile was shown a code of its own.
  - `PASS D.4 the application works through the gateway in the browser: its own sign-in, a page that updates, an upload of 5 MiB and its download`. The upload was 5,242,880 bytes and came back as the same bytes.
  - `PASS D.5 after a reboot of the node the same profile opens the application with no command`. N went down and was up again 16 s later. The profile was signed in at the gateway and in the application about 30 s after the reboot began.
- `scripts/precheck.sh scripts/one-application.sh` with `NEXTGEN` unset: `PRECHECK PASS`, 215 s. `gofmt -l cmd internal` prints nothing. `shellcheck -S warning` passes on the three changed scripts.

### The breaks

- **C, `ONEAPP_BREAK=pwstep ONEAPP_C_STEPS=node`**, run after the passing run, 333 s. The node's step applies `examples/tasks` with the password step taken out of the database's command, and the steps go on as before. The output was `FAIL in step "C.1 the rotation on a real node": tasks: generation 15, ready unknown, after 300 s`. The server's last output was `failed SASL auth: FATAL: password authentication failed for user "vikunja" (SQLSTATE 28P01)`. The rotation's own command had succeeded and named both workloads. That is the defect the step guards against: Postgres kept the old password. Restored by applying this tree's `examples/tasks` again. The database was ready 11.7 s later, the server about 80 s later after its backoff, and `nextgen problems` printed none.
- **D, `ONEAPP_BREAK=root`**, run before the passing run, 10 s. The laptop's D.1 failed by its own break, on two fingerprints. On the machines, D fetched the root from a stand-in on N, port 8080, that served a root of the same shape this cluster never made. The output was `FAIL D.1 on N and D: the root D fetched is sha256:8ee7…; authority root on N prints sha256:aea0…`. D.2 to D.5 were skipped, so N was not rebooted. The stand-in was stopped after the fetch, and an unset variable restores the step.

### What the run changed, and why

- **`scripts/one-application.d/fake.sh`, R.2 on the node.** The first run failed `restore-check.txt in tasks-files reads:` (empty). The step wrote the file at the root of the volume's filesystem. An instance sees, and a backup holds, the filesystem's `data` folder (`internal/agent/volume`, `DataDir`); the root holds `lost+found`. The copy set aside held the file and the restored volume did not, so the restore was right and the step was wrong. The step now writes and reads in `data`, and a failed write ends it. Postgres's rows had already passed on that run.
- **`scripts/one-application.d/credential.sh`, the node's half.** The first run failed `workload tasks runs docker.io/vikunja/vikunja@sha256:f7dc… and this tree declares secret: not changed`. The `app` step's loop over the two secrets runs `set --`, which replaced the step's own arguments, the image and the break, before they were read. They are now kept in variables before the loop.
- **`scripts/one-application.d/credential.sh`, the break on a node.** `ONEAPP_C_STEPS=node` skips the laptop's five steps and runs only the node's, so that the break meets the node. Under `ONEAPP_BREAK=pwstep` the node's `app` step requires that the database's command has no password step, rather than refusing it. The header says so, and says how to restore the node afterwards.
- **`scripts/one-application.d/device.sh`, the break on the machines.** `ONEAPP_BREAK=root` now also breaks the machine half of D.1. The real gateway serves only the chains the control plane sends it, so it cannot be handed another cluster's root without a change to the product. Instead the file is swapped on the way: a stand-in on N serves another root at the same path on port 8080, and D fetches it from there. The comment says so.

### Seen on the machines

- After `backup target set`, the next backup of a volume comes at its own period, 24 hours by default. On an install younger than a day, the page's `volume restore ... --from 24h` asks for a time before the oldest backup, and R.5 shows that such a time is refused.
- After the break of C, the server took about 80 s to become ready, most of it the backoff from its failed starts.
- After the reboot, the server's first start failed once while its database came up, as on the first start. It was ready about 24 s after the boot.
- `certutil -d sql:DIR -N --empty-password` on a store that already exists does not do nothing: it asks for the store's password. With no terminal it prints `Error opening input terminal for read` and `Invalid password.  Try again.` without end. D.2 makes the store only when it is missing.

### Not verified

- The application page's commands typed by a person: the steps run the same commands through the harness, with `--yes` where the page has the reader type `yes`.
- A restore by a span such as `--from 24h`, or by a backup's identifier, on a machine: R.2 gave an RFC 3339 time.
- The restore's plan for a secret that changed since the backup ("What could go wrong", 2).
- The independent checks of C's and R's claims, still to come.
- The time the password step adds to a start; a second architecture; a device other than headless Chromium on Ubuntu.
- One run of each step and one run of each break.

## Build log: C and D, the check

An independent check of slices C and D found no break and four low things. Two are a few lines each and are fixed here; two are left for the owner. No seed, protocol, kind, diagnosis code or `release.Version` changed.

### The check's verdicts

- **No break** in either slice.
- **D-1, port 80's list of answers, narrowed.** "Build log: D" says the plain listener's one handler has three answers and malformed requests get Go's own 400. Go's own server also answers 431, 501 and 505, and an empty 200 to `OPTIONS *`, before the gateway's handler runs. The 308's body repeats the target, escaped. And the handler built its redirect from the request's target as received: a request line whose target does not begin with `/` left the routed host. `GET x:.evil.example/` with `Host: tasks.home.internal` was answered 308 with `Location: https://tasks.home.internal.evil.example/`. No browser sends such a line. It is fixed below.
- **D-3, narrowed.** A plan's references lines resolve root-tenant names for a tenant token. This is not from slice D, and is left for the owner.
- **C, the image's environment: the build log refuted, in the build's favour.** The sentence that the image's entrypoint leaves the password in the server's environment after the first start is wrong: the entrypoint unsets every `POSTGRES_` variable before it starts the server.
- **C, a hand-chosen password.** A value chosen by hand that has the shape of a Postgres password hash (`md5` and 32 hex digits, or a whole SCRAM verifier) is stored by Postgres as that hash, so the application is locked out until the next rotation. `secret generate` cannot make one. `docs/an-application.md` section 8 now says so in one sentence.
- **The two notes on the code page** are left for the owner.

### The fix

- **`internal/agent/gateway/proxy.go`, `plain()`.** After the exact match of the root's path, the handler reads the target the redirect would use, `r.URL.RequestURI()`. One that does not begin with `/` gets 400 `bad request: the target must begin with /`, whatever the host, before any redirect. An absolute address is read for its path, which begins with `/`, so it keeps its 308 or 404 as before. Nothing else on port 80 changed.
- **`internal/agent/gateway/plain_test.go`, new.** `TestPlainTarget` sends seven request lines through `http.ReadRequest` to the handler: `x:.evil.example/` and `*` at a routed host and at one with none are 400 with no `Location`; a routed host's path and an absolute address at it are 308 to the same host; a host with no route and an absolute address naming one are 404.
- **`scripts/one-application.d/device.sh`, D.1.** After the routed host's 308, curl sends `--request-target 'x:.evil.example/'` at the routed host. D.1 requires 400 with no `Location`.

### Results

On the laptop (Darwin arm64), each once, with `NEXTGEN` unset:

- `go test ./internal/agent/gateway/`: `ok`.
- `bash scripts/one-application.sh D`: `PASS D.1p`; `PASS D.1`, its line ending "a routed host's other path 308 to HTTPS; a target not beginning with / 400 with no Location"; D.1 on N and D and D.2 to D.5 SKIP, with no machines; `one-application.sh: 2 passed, 0 failed, 1 skipped`.
- `bash scripts/sign-in-cp.sh`: `sign-in-cp: every step passed`.
- `bash scripts/stage5.sh`: `PASS`; 4L printed SKIP, as before.
- `nextgen debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. `nextgen debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.
- `gofmt -l cmd internal` printed nothing; `shellcheck -S warning` passed on `device.sh`.

### The break

The refusal taken out of `plain()`. D.1 fails with the `Location` at another host:

```text
FAIL D.1 a target not beginning with / at a routed host: HTTP 308 to "https://tasks.home.internal.evil.example/"
```

The unit test fails on three of its seven lines, `x:.evil.example/` among them, answered 308 to `https://tasks.home.internal.evil.example/`. The file was put back and its SHA-256 was the same as before.

### New: for the owner to overturn

1. **Code.** The refusal reads the target the redirect would use, not the raw request line, so an absolute address keeps its old answer. It applies to every host, a host with no route included, where such a target was 404 before.

### Not verified

- The fix on a machine: D.1 on N and D was not run, and the `nc` request of the check was not sent to a real agent's gateway.
- Other request lines that Go's server passes to the handler with a target that does not begin with `/`, beyond the two the test sends.
- The header comment at the top of `proxy.go` still lists port 80's answers without the 400; this round held `plain()` only.

## Build log: R, the check and its fix

An independent check of slice R's claim, that `nextgen volume restore` brings volumes back as they were at a time and loses nothing but the writes after it, ran on two test machines. What it attacked held, except for five findings: one claim broken narrowly, two narrowed, one wording and one danger in the harness. Each is fixed here. No field, seed, protocol or diagnosis code changed, and both pins are unmoved. Then one run on two fresh test machines: after a restore to a backup, no row the database stamped at or before the backup's stated time was missing, on a volume's first backup and on a later one. With the fix taken out, 40 were.

### The check's verdict, in short

- **Held.** No sandbox of a workload that mounts a restored volume ran between the delete and the lift: 5,137 samples over six restores. No backup ran during a hold. A run killed at each of four places and run again finished the same restore, and the copy set aside was unchanged. A second restore begun 18 ms after the first's delete was refused by admission. Six refusals each changed nothing. A forced reboot just after the declare was survived.
- **1. Broken, narrowly: a backup's time.** The time a backup was listed at, recorded at and restored to was the one restic stamps when it starts. The volume's snapshot is made earlier in the same run. The stated time was later than the data by 3.58 s on a volume's first backup and by 2.17 to 2.42 s on four later ones. With a writer adding a row every 50 ms, 64, 44, 41, 40 and 39 rows stamped at or before the stated time were missing after five restores. The plan's "every write to V after then is lost" did not cover them.
- **2. Narrowed: room.** The present copy is set aside before anything checks that the volume group has room for the new volume. With 892 MiB free and 1 GiB needed, the command waited with the workloads held and printed lvcreate's error every 30 s. `problems` showed only R0113. After room was made by hand the agent did not try again in 62 s, and had to be restarted. No data was lost.
- **3. Narrowed: a restore killed and not run again.** After a kill between the delete and the declare, `problems` says only R0113, whose help is to lift the hold. Lifting it started both workloads with no volume, and the command then refused to finish. What worked was to hold both again and run the same command. Nothing named that way back.
- **4. Words.** A second restore's refusal ended "the same command run again finishes this restore", which would start another restore.
- **5. The harness, on a laptop.** `walk.sh` and `device.sh` made their temporary folder with mktemp and did not stop when it failed, as it does when TMPDIR names no folder. Their cleanup with `ONEAPP_KEEP` set then ran `cp -R "$T/." KEEP/` with T empty, which copies the computer's root folder.

### The fix

- **1. `internal/agent/agent/backup.go` and `internal/restic/restic.go`.** The backup run reads the time just before it makes the LVM snapshot. It gives that instant to restic as the backup's time (`restic backup --time`), and records the same instant as the run's TakenAt, so the target's listing, `backup list`, the store's record and a restore's plan say one time. The error is on one side only, and the comment says so: the snapshot is made after the instant, by the checks `Snapshot` runs and lvcreate's suspend, so the time is never later than the data. A write in that stretch is in the backup though it is after the stated time. The wrapper gains `BackupAt`; `Backup` is `BackupAt` with no time and is unchanged for its other caller, the store's own backup. restic reads `--time` in its local time with the layout `2006-01-02 15:04:05` and takes a fraction of a second, so the child is run with `TZ=UTC` and given the instant in UTC to the nanosecond. On the machines' restic 0.16.4, `--time "2026-12-13 11:20:00.123456789"` under `TZ=UTC` was listed as `2026-12-13T11:20:00.123456789Z`. If the target ever lists another time, the run records the instant all the same and logs a line that says so; the break below shows that line.
- **2. `internal/agent/agent/volumes.go` and `internal/cli/volumerestore.go`.** The store does not hold a volume group's free room, so the command cannot refuse before it changes anything, and no field was added. The plan now says, for each node, how much room the volumes it makes again need beside the present copies, that the copies set aside keep their room, and what happens with less. The agent, before it makes a volume whose logical volume is not there, reads the group's free room. With less than the volume's size it makes nothing and does not ask the target. A restore's run is reported failed with the words, so the command's wait carries them. The agent logs the lack of room once until the volume is made, and tries again every 2 s, the period it already used for a group that is not there yet (`volRetry`), with no restart. lvcreate's own "insufficient free space" is treated the same way, for room that went elsewhere between the read and lvcreate. Before, a volume not made was tried again only at the next Assign that changed it, or at the agent's next start.
- **3. `internal/cli/volumerestore.go` and `docs/an-application.md`.** Every run prints, before its first change: `if this command is interrupted, run the same command again: it finishes this restore; do not lift the hold by hand, which starts the workloads without their volumes`. R0113's help is in the seed, so it is unchanged, and section 10 of the application page gains the sentence instead: if a restore was interrupted, run the same command again, and do not lift the hold by hand, though `problems` shows R0113, whose help says to.
- **4. `internal/cli/volumerestore.go`.** When admission refuses a changeset of this run with a code that is not an access code, the run had written nothing, and the workloads were already held when it read the store, the last line is now: `nothing was written by this run, and the workloads stay held: the store changed after this run read it, as it does while another nextgen volume restore of these volumes is under way; wait for that one to end (it prints "restored in" and lifts the hold), and do not run this command again while it runs: run after its lift, it starts another restore`. Every other stop keeps its words.
- **5. `scripts/one-application.d/walk.sh` and `device.sh`.** A temporary folder that cannot be made, or comes back empty or not a folder, ends the group with a FAIL line that names TMPDIR, before the cleanup is set. The cleanup copies and removes nothing unless T names a folder.
- **The page, section 10.** One sentence for the time, after the sentence on how a backup is chosen: a backup's time is read just before the node takes the volume's snapshot, so every write at or before it is in the backup, and a write in the moment after it may be too. One for the interrupted restore, above.
- **The checks.** Group R gains R.7, on a real node (`R_SSH` and a new `R_PSQL`, SKIP without them): a writer adds a row stamped by Postgres every 50 ms while a backup of the database's volume is taken; after a restore to that backup alone, every row stamped at or before its stated time must be back. The writer and the counter are also kept on their own in `verify/attack/rcheck2/`, with a README, for the first-backup case and the break.

### Fix round

Each finding, what changed, and the command that shows it.

| Finding | What changed | Shown by |
|---|---|---|
| 1, the time | the instant before the snapshot, given to restic and recorded | R.7 on N; `verify/attack/rcheck2/` on N, first backup; the break |
| 2, room | a room line in the plan; the agent checks room and tries again every 2 s, no restart | R.1's plan on the laptop; on N, a restore with 512 MiB free, then room made |
| 3, killed | a line before the first change; a sentence on the page | R.1 and R.6 on the laptop print it; R.2 on N |
| 4, words | the second restore's last sentence | a temporary copy of group R on the laptop, two runs at once after a kill at the hold |
| 5, harness | the group stops when mktemp fails; the cleanup needs a folder | `TMPDIR=<no such folder> ONEAPP_KEEP=<folder> bash scripts/one-application.d/walk.sh W0`, and `device.sh D` |

### Results, with the commands

On the laptop, from `experiments/first-build` with `NEXTGEN` unset:

- `nice -n 19 go test -p 2 -count=1 ./internal/agent/... ./internal/restic/ ./internal/cli/`: `ok` for agent, drain, gateway, image, outlog, volume and restic. `GOOS=linux go vet ./...`: clean. `gofmt -l cmd internal`: nothing. `shellcheck -S warning` passes on the three changed scripts and the two new ones.
- `nextgen debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. `nextgen debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.
- `bash scripts/one-application.sh X B R`: X.1 to X.3, B.4, B.1f to B.3f, R.1, R.4, R.5 and R.6 pass; B.1 to B.4, R.2, R.3 and R.7 SKIP by name; `PASS one application: groups X B R`. R.1's plan prints `room: node fake-a needs 2 GiB free in its volume group to make db 1 GiB, files 1 GiB again, beside the present copies, ...`. R.6's runs print the interrupted line.
- Finding 5: with TMPDIR naming no folder and `ONEAPP_KEEP` set, `walk.sh W0` printed `FAIL W0: no temporary folder could be made under <TMPDIR>: set TMPDIR to a folder that exists` and exited 1; `device.sh D` printed the same for D and exited 1; the keep folder was not made.
- Finding 4: a temporary copy of `fake.sh`, removed after, ran two re-runs at once after a kill at the hold. One finished the restore. The other exited 2: `volume restore: refused: the delete: error[P0205] db: there is no live volume db to delete; error[P0205] files: there is no live volume files to delete`, then the new last sentence. By reading the old code, its last line was `nothing is lost: the workloads stay held, and the same command run again finishes this restore`; the old code was not run.
- `bash scripts/precheck.sh scripts/one-application.sh`: `PRECHECK PASS (logs removed)`.
- `bash scripts/first-apply.sh`: every step passed, 8.5 among them (`PASS 8.5 --no-wait returns at the commit; every script of the build passes as before`). The scripts in `verify/attack/rcheck2/` call no apply.

On two test machines made for the run: N, Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB system disk and an empty 8 GiB second disk; D, the same with no second disk, which held the backup target. With `NEXTGEN` set to a build of this tree, the machines named as in "Build log: B, R, C and D on machines", one run each, in this order:

- **W0**, `scripts/one-application.sh W0` with N alone, 127 s: `PASS W0.0`, the application of `examples/tasks` up from a bundle of this tree.
- **The first backup.** The writer started on N (`verify/attack/rcheck2/writer.sh`), and then **B**, `scripts/one-application.sh B`, 46 s, every step passing as in that build log. `backup target set` took each volume's first backup with the writer running. Then the writer was stopped 3 s after the database volume's first backup was listed, and `count.sh tasks-db <that backup>` printed: `stated 2026-12-13T11:20:44.552049278Z; rows at or before it 542 (107 in its last 5 s), missing after the restore 0; rows after it 659, back after the restore 3`.
- Both volumes were given `backup_every "5m"` by hand, through the harness's `reput` and `apply`, as before. `examples/tasks` was not changed. The copies set aside were removed by hand between runs, since each restore keeps 1 GiB of an 8 GiB group.
- **R**, `scripts/one-application.sh R` with the `R_*` variables and `R_PSQL`, 642 s, most of it waiting for backups. R.1 to R.7 passed. R.2's two backups were 37.8 s apart, since each volume's period counts from its own newest backup. **R.7** caught a later backup, the second of the volume R.2 had restored: `stated 2026-12-13T11:31:49.697355185Z; rows at or before it 5931, missing after the restore 0; rows after it 172, back after the restore 2`. The restored volume's first backup came 2 s after it was made, just after the lift, while Postgres started, and before R.7 began; R.7 waits for the next backup after it begins.
- **Room.** On N, a filler logical volume left 512 MiB free in the group. `volume restore tasks-db --from <the newest backup>` printed in its plan `room: node node-1 needs 1 GiB free in its volume group to make tasks-db 1 GiB again, ...`, then held, deleted and declared again. The agent logged once `waiting: no room to make it: the volume group nextgen has 512 MiB free, and the volume needs 1024 MiB; nothing was made, and this node tries again every 2s until there is room`, and the command's wait line carried the same words. `problems` showed R0113 for the database and R0104 for the server, which exited while its database was held. The filler was removed at 11:33:20.19. The agent began the restore at 11:33:22 and finished it at 11:33:23, and the command lifted the hold and ended 0. The agent was the same process throughout.

### The break

The time given to restic was taken out, and restic's own time recorded again: `c.Backup` in place of `c.BackupAt`, and TakenAt from the target's listing, as before the fix. It was built outside the tree with a Go build overlay, put on N as the agent's binary, and only the agent was restarted (`took back 3 running`). The writer ran until the next backup of the database's volume. The agent's own line showed the gap: `the target lists backup c50a66c6 at 2026-12-13T11:38:26.326699331Z, not at 2026-12-13T11:38:24.150063215Z, the instant before its snapshot`, 2.18 s. `count.sh` then printed: `stated 2026-12-13T11:38:26.326699331Z; rows at or before it 10646 (103 in its last 5 s), missing after the restore 40; rows after it 256, back after the restore 0`, and exited 1. The missing rows ran from 11:38:24.275484 to 11:38:26.293227: the snapshot froze the volume between 0 and 125 ms after the instant the fix states. The tree's `backup.go` was never changed for the break.

### What is left

- **The margin is not a bound.** A row is stamped when its statement runs, and is in the backup once its commit reaches the disk. A row stamped just before the stated instant, whose commit reaches the disk after the snapshot's freeze, would be missing. The stretch between the instant and the freeze, about 0.1 s in the break's run, covered every commit of this writer. Nothing measures it on a slower disk.
- **Room is said, not refused.** The store does not hold a group's free room, so the command still sets the present copy aside before the node finds it lacks room. The workloads then stay held until there is room. `problems` still shows only R0113 meanwhile; the command's wait and the agent's log say why.
- **R0113's help** still says to lift the hold. The page says not to, after an interrupted restore. Changing the help is a seed change.

### Found, not fixed

- **Two restores of the same volumes at once, with different times.** In the temporary copy of group R, after a kill at the delete, two runs started together, one with the same time and one with an earlier time. Both declares were admitted, at indexes 1.152 and 1.153. The later one's backup was made. The other run waited its 60 s and exited 6 with `nothing is lost: the workloads stay held, and the same command run again finishes this restore`. No data was lost: the volume came from one of the two backups asked for, and the copy set aside was intact. Admission accepts a change of `from_backup` on a volume that is not yet made. The fix of finding 4 covers a refusal; this case is not refused.
- **A change that changes nothing is printed at index 0.0.** Two re-runs at once with the same time, after a kill at the delete, both exited 0. One printed `declared again at index 0.0`, the other `lifted at index 0.0`: the second of each pair of identical changes committed nothing.
- **After an agent restart**, the agent logged `volume home/tasks-db (...) set aside as nextgen/ngv-aside-...` for each volume a restore had deleted, five lines, though those copies had been removed by hand and nothing was made.
- `fake.sh`, `install.sh`, `upgrade.sh` and `credential.sh` make their work folder with mktemp and no check. Their cleanups only remove the folder, so an empty name copies nothing.

### Listed by the brief, not built

- A backup the target lists and the store did not record, when it finished 0.18 s after a hold.
- `secret generate` under a hold prints "restarted" for workloads that are held.
- A workload a person held for another reason is lifted at the restore's end.
- The run starts with no question after the plan.

### New: for the owner to overturn

- **Code.** The stated time is read before `Snapshot`'s own checks and lvcreate, not inside lvcreate's suspend. It is earlier than the data by those steps, about 0.1 s here, and never later.
- **Code.** A target that lists another time than the one given: the store records the instant before the snapshot all the same, and the agent logs a line. The done line's words are unchanged, since the measurement's scripts read them.
- **Code.** restic's backup child runs with `TZ=UTC` and is given nanoseconds. The store's own backup keeps restic's time.
- **Code.** The agent reads the group's free room before it makes a volume whose logical volume is not there, at each try. A restore that lacks room is reported failed with the words, and tried again every 2 s, one pending try for each volume, logged once until made.
- **Design.** No refusal before the run, since the store does not hold the room: a line in the plan, which counts only the volumes this run makes again.
- **Code.** The interrupted line is printed by every run, re-runs included, before the hold.
- **Code.** The second restore's sentence is chosen when a refusal carries a code that is not an access code, nothing was written by this run, and the workloads were held when it read. A workload a person held for another reason, with an unrelated refusal, gets the same sentence.
- **Design.** The first-backup case was shown with the writer running through `backup target set`, a volume's first backup ever. A restored volume's first backup is taken just after the lift, while its database starts, so it holds few or no new rows to count.
- **Code.** R.7 is a step of group R on a real node, with a new optional variable, `R_PSQL`.

### Not verified

- One run of each step, of the room case and of the break, on one machine size with one disk.
- A restore across two volumes with the writer; a writer on the second volume's files.
- The time on restic other than 0.16.4 on the machines and 0.19.1 on the laptop.
- The interrupted line and the page's sentence read by a person after a real interruption.
- The retry for room when lvcreate itself refuses, rather than the check before it.
- The second restore's sentence on a machine, and the old words run; the case where both restores pass admission is above.
- The independent check's other attacks, not run again on the fixed build.

## Build log: the first walk, and the harness mended

### The first walk

The first walk was a fresh agent's, on two real test machines, through the harness of slice W0. By its own account it did tasks 1, 2, 3, 5, 6 and 7, in 49 commands with 5 hints; tasks 4, 8 and 9 stopped it. The harness's check said 1 of 9. The harness was at fault more than the product:

- `./m --task N` did nothing for tasks 4, 8 and 9 and told nobody. The machines had been given to the runner in its environment; `m` does not pass the walker's environment to `walk.sh --before`, which then printed SKIP to its log and exited 0. The walk's `--before` steps and its check had never run on machines.
- The check's leak scan counted the storage's user name as a secret's value, and counted the credential file where the application page tells the reader to copy it.
- The check put the named task of task 4's data under task 2, so task 2 could not be done before task 4.
- The application page's four example files were not in the bundle. The walker wrote its own declaration from `nextgen types`, which no page names; most of its 31 guesses were there.
- The storage was handed over as `credential.env`, a shape the page's `backup target set --credential` does not take.

The walker's other friction, real and for the pages: words defined on no page (generation, changeset, outcome, index, and the codes W0302 and E0103); `--plan` on some commands against `plan -f` for a declaration; the store's own backup started with `systemctl`.

### What changed

- **The bundle** (`scripts/first/bundle.sh`) carries the application page's example as `nextgen/examples/tasks/`: app.ts, images.json, tasks.ts and tasks-upgraded.ts. Its header and its listing say so. The application page says to copy it from the bundle with `cp -r nextgen/examples/tasks tasks`; the first page's list of what the bundle holds names it.
- **`./m --task N`** runs `walk.sh --before N` with the work folder's own machines, from `m.env`, and none of the walker's environment. Every mode of `walk.sh` but prepare reads the machines from a prepared walk's `m.env`, whatever the environment says. `--before` with no machines, or a change that fails, exits non-zero, and `m` prints one line: the harness could not prepare the task, so the walk stops here; write that to stuck.txt and do nothing more. The step is recorded with its exit. A task with no change prints "nothing before task N"; anything that is not a task from 1 to 9 is refused.
- **Each change records itself.** `--before 4` writes `before-4.env` after the fill and the fill's own check; `--before 7` refuses when the server runs no version of the database secret; `--before 8` checks each break's apply and records both breaks and the first break's diagnosis; the mark checks every apply and needs both volumes. The check reads `before-4.env` and `before-8.env`: a task whose change never ran is not done.
- **The storage** is handed over as `target up` leaves it on the application page: `address`, `ca.pem` and `credential`, one line USER:PASSWORD, mode 0600, in `storage/` and in `~/storage` on N. The walker's brief describes the three files.
- **The check's scan** (`harness.py scan`) looks only for secret values: a field named like a user name is not looked for, nor a value shorter than 12 characters. It takes `allow=SECRET:PLACE`, and the check allows the storage's password in `storage/credential` on the laptop and on N and in `~/credential` on N, where the page says to copy it; each is printed as allowed, and the summary counts them.
- **The done-conditions**, read again against "The walk" above. Task 2 rests on the workloads being ready and on nothing of the browser's, which is task 3's. Tasks 3 to 9 need the application to answer its own info call in the walker's browser, and 4 to 9 the named task of task 4's data. Found in my walk: after a restore, the volumes set aside are listed as retired beside the new ones, and the check counted them as objects the walker changed, so task 9 could never be done after a real restore. The objects at the mark and at the check are now the live ones. The check ends with a line "N of 9 tasks done".
- **The hints.** 2.3 copies the example from the bundle; 2.7 gives `backup target set` with the three files. 4.1 said `./b fill Search` finds a task, and `./b` does not reach the application's search box. 4.1 now opens the projects from the home page, and a new 4.2 says how the fill dealt the tasks to the projects.
- **A step of W0** (`scripts/one-application.d/walk.sh`, W0.self) runs `./m --task 4` with a harness whose `m.env` names no machines, and `./m --task 9` with no harness: both exit non-zero, print the stop line and keep the exit in steps.tsv. Its break: the `--before` refusal taken out, and the step fails with the first walk's symptom, exit 0 and the log's SKIP.
- **Smaller.** The check's copy of the work folder to N no longer prints GNU tar's warning for each of the laptop's extended attributes. The changed scripts are clean under shellcheck at warning severity.
- **The pages.** The application page names `sudo nextgen types --tenant root/home --out types`, which writes `types/kinds.d.ts`, in one sentence where it describes the declaration, and gives five words in a short list (changeset, outcome, placement, generation, index) with a pointer to the glossary.

### My walk

I walked the nine tasks myself, by the same harness on two real test machines (`N` with an 8 GiB second disk, and `D`), with the pages' commands only, from a prepared work folder and through `./m` and `./b`. I knew the harness and the pages, so the counts are not a newcomer's and are not to be set beside the first walk's. The check: **9 of 9 tasks done.** The table, from `walk.sh --score`, without its two columns of minutes:

| Task | Done | Commands | Files | Copied | Retries | Guesses | Looks | Hints | Concepts | Details | Manual |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | done | 1 | 0 | 0 | 0 | 1 | 0 | 0 | 0 | 0 | 0 |
| 2 | done | 10 | 1 | 0 | 1 | 5 | 0 | 0 | 7 | 0 | 0 |
| 3 | done | 6 | 1 | 2 | 0 | 3 | 0 | 0 | 6 | 0 | 3 |
| 4 | done | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| 5 | done | 3 | 1 | 0 | 0 | 2 | 0 | 0 | 0 | 0 | 0 |
| 6 | done | 5 | 0 | 0 | 0 | 1 | 0 | 0 | 3 | 0 | 0 |
| 7 | done | 4 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 |
| 8 | done | 6 | 0 | 0 | 2 | 2 | 0 | 0 | 2 | 0 | 0 |
| 9 | done | 7 | 0 | 2 | 2 | 2 | 1 | 0 | 1 | 0 | 1 |
| total | 9 of 9 | 42 | 3 | 4 | 5 | 16 | 1 | 0 | 19 | 0 | 4 |

No hint taken and no implementation detail typed. The browser's own steps (`./b`) are not counted as commands, which is why task 4 shows none.

The check was run once before the fix to task 9's objects and said 8 of 9. Its `done.tsv` and `walk.md`, which the check writes only once, were removed and the check run again.

### The faults found in each `--before`

- **4**: none. The fill made 20 projects, 1,000 tasks and 40 attachments, and its own check agreed. The hint for finding the named task was wrong (above).
- **7**: none. It recorded version 1.
- **8**: none. Both breaks applied, and the first's diagnosis, R0101, was recorded.
- **9**: none in the mark. The fault was in the check after it: the retired volumes were counted (above).

### The break

`--before 4` made to do nothing (its case renamed, so a task 4 falls to "nothing before task 4") and its record taken away: `./m --task 4` exits 0 with "nothing before task 4", and the check says "task 4: not done: the harness never filled the application" and 8 of 9. Restored, with the record the real `--before 4` had written, and the check says 9 of 9.

### The product, as the walk met it

- After a restore, the server exited once on its first start, R0102, while its database started, and was then ready; `problems` showed the code until then. The restore lifts both holds at once and orders no start.
- After a restore, `plan -f` of the unchanged declaration shows each volume's `from_backup` going from the backup's identifier to empty: a change the reader did not make. What applying it does was not tried.
- The second break of task 8, the server's call removed, opens no diagnosis: `problems` names only the image. It is found by planning the declaration again with `plan -f`, which shows `calls` coming back.
- `explain workload` after task 8 prints about ninety lines, nine of them "missing: no counted report about generation N", one for each generation before the last.
- Listed, not changed: friction (d), `--plan` on `secret generate` and `volume restore` but `plan -f` for a declaration, where `apply --plan` is a usage error; friction (e), the store's own backup started with `systemctl start nextgen-backup.service`.

### What is left

- The second walk, by a fresh agent on the mended harness.
- `examples/tasks/app.ts`'s header still says the walker never sees it; it is in the bundle now.
- `./b fill` by the label "Email address" found no field on the application's register page; by the field's name, `email`, it did. Not looked into.
- The mark sets both volumes to a backup every minute and nothing sets them back; a walk that applies the declaration after task 9 sees `backup_every` go back to its default.

### New: for the owner to overturn

- **Code.** A prepared walk's `m.env` wins over the environment in every mode but prepare.
- **Code.** The scan leaves out a field named like a user name and any value under 12 characters; generated values are 32.
- **Code.** The storage's password is allowed in three places: `storage/credential` on the laptop and on N, and `~/credential` on N. Anywhere else it is a leak.
- **Code.** Task 9's check compares live objects only, so a volume set aside by a restore is not counted as the walker's change.
- **Design.** Hint 4.2 gives how the fill dealt the tasks, a fact of the harness, since the application's search is out of `./b`'s reach.

### Not verified

- One walk, by the builder, on one machine size; not a fresh reader.
- The stop line read by a fresh walker after a real failure of a `--before` on machines; only W0.self shows it, on the laptop.
- Hints 4.1 and 4.2 as a walker would take them; they are what I did.
- `--warning=no-unknown-keyword` needs GNU tar on N; the check needs a Linux node anyway.

## Build log: the second walk, by a fresh agent

Walked on `0a1c5a1`, release 12, once, on two clean test machines made for it: the node with 2 GiB and an empty 8 GiB second disk, the device with 2 GiB and a browser. The walker was a fresh agent with no terminal, given the work folder that `scripts/oneapp/walk.sh` prepares and nothing else: the two pages, the task card, the application's compose example, the storage's three files, the bundle on the node, and `./m` and `./b`. The supervisor prepared the machines, started the walker, and ran the check and the score after it.

**The check: 9 of 9 tasks done.** No hint asked. No `stuck.txt`.

| Task | Done | Commands | Files | Copied | Retries | Guesses | Looks | Hints | Concepts | Details | Manual | Minutes | Thinking |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | done | 1 | 0 | 0 | 0 | 1 | 0 | 0 | 0 | 0 | 0 | 0.3 | 0.0 |
| 2 | done | 7 | 1 | 0 | 0 | 7 | 0 | 0 | 8 | 1 | 0 | 1.1 | 0.5 |
| 3 | done | 5 | 1 | 1 | 0 | 3 | 1 | 0 | 6 | 0 | 4 | 0.3 | 0.9 |
| 4 | done | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1.2 | 0.5 |
| 5 | done | 5 | 1 | 0 | 0 | 4 | 1 | 0 | 2 | 0 | 0 | 0.4 | 0.4 |
| 6 | done | 3 | 0 | 0 | 0 | 2 | 1 | 0 | 3 | 0 | 0 | 0.4 | 0.2 |
| 7 | done | 3 | 0 | 0 | 0 | 3 | 0 | 0 | 0 | 0 | 0 | 0.1 | 0.7 |
| 8 | done | 5 | 0 | 2 | 0 | 4 | 1 | 0 | 2 | 0 | 0 | 0.5 | 0.4 |
| 9 | done | 6 | 1 | 1 | 0 | 6 | 0 | 0 | 1 | 1 | 0 | 2.6 | 1.2 |
| total | 9 of 9 | 36 | 4 | 4 | 0 | 30 | 5 | 0 | 22 | 2 | 4 | 6.8 | 4.6 |

Minutes are the commands' own time and Thinking the time between them, by the scorer's rule; the walker's whole run took about 13 minutes. A step in the browser is not counted as a command, which is why task 4 shows none. The sign-in code was typed once, counted apart.

**How to read the 30 guesses.** The scorer calls a command a guess when it is not word for word on a page. Most of these are the pages' commands joined on one line or given the walker's own file names, so the count overstates guessing; the scorer's rule is left as it is and the figure is given as it came. What the walker itself named as guessed is below.

**What the check saw, task by task.** 1: the four units active, the node answers. 2: converged and ready; a page load is sent to the sign-in host and an API request gets 401; both volumes backed up; no secret's value found. 3: signed in as the account it made. 4: 20 projects, 1,000 tasks, 40 attachments, and the code word in the note. 5: a new account refused, the named task there, the note names the setting. 6: the newer version runs, and the note holds the digest that runs. 7: a task written and read back, the old password refused, the note gives each workload's version of the secret. 8: the application answers with its data, its image and its call are put right, the note names both causes. 9: the deleted project is back with its 50 tasks and one attachment's same bytes, and the task made after the mark is gone.

**What cost the walker most, in its words.**

- **Seeing a change before making it, and finding what changed.** `apply` has no `--plan`. The page's troubleshooting section names `problems`, `explain`, `logs` and `view`, and not `nextgen plan`, `changesets` or `diff`; the walker found them in the usage text. They are what found task 8's second break, the removed call, which no diagnosis reports.
- **What the pages leave to the reader.** How often to back up: the walker added `backup_every: "10m"` to both volumes by its own choice, since the default of 24 hours would have left nothing to restore to. Where the application's own account password comes from when no password may be typed. Whether to follow the compose file's Postgres 18 or the example's 17.
- **After a restore.** The pages give no way to list the writes that were lost; declarations are not restored, so a backup period changed after the backup's time stays as changed.
- **Words not explained:** superseded and progressing as outcomes; set aside, and how to look inside a copy set aside; a changeset "by owner" when the question is who changed it; `backup_every` shown in milliseconds in a plan though declared as "10m".
- **Details it typed that a reader should not need:** `systemctl start nextgen-backup.service` for the store's backup, and `vgs` once.

**Against the first walk** ("Build log: the first walk, and the harness mended"): 9 of 9 where the harness had counted 1 and the walker 6; 36 commands for nine tasks where 49 went to six; no hint where five were asked. The differences that explain it: the example is in the bundle, the storage's credential is in the shape the command reads, and the harness's changes ran.

**Not verified.** One walk, one agent, one machine size. The walker's notes were read by the supervisor and not checked line by line against the recorded steps. A person has not walked it.

**For the next fixes, in the order the walk suggests:** a way to take a backup now and a sensible default period for an application's volumes; `plan`, `changesets` and `diff` on the page, or `apply --plan`; a diagnosis for a declared call that is gone; a restore that says which objects it does not bring back.

## Build log: apply --plan, and the page's commands for what changed

The second walk's first friction: both walkers looked for a way to see a change before making it, and `apply --plan` was a usage error, while `secret generate` and `volume restore` take `--plan` and a declaration needed `nextgen plan -f`. And the page's troubleshooting named `problems`, `explain`, `logs` and `view`, not `changesets`, `diff` or `plan`, which alone found task 8's removed call. Built on `1aea6b3`, release 12, on the laptop only. No seed, protocol, kind, field, diagnosis code or `release.Version` changed.

### What was built

- **`nextgen apply -f FILE --tenant T --plan`** (`internal/cli/write.go`). Plan's body after its flags are read is now `planOnly`, and both `plan -f` and `apply --plan` call it with the same parsed flags, so the output and the exit status are the same by construction: 0, 2 when anything is rejected, 1 on an error. Nothing is written, and `NEXTGEN_APPLY_WAIT` is not read. Beside `--wait` or `--no-wait` it is a usage error, exit 1: `--plan writes nothing, so there is nothing to wait for: leave out --wait and --no-wait`. Beside `--recover` or `--run`, and beside `--approval`, also a usage error that says why.
- **The usage text** (`cmd/nextgen/main.go`, and apply's and plan's own usage lines). Plan's line ends `(the same as apply -f FILE --tenant T --plan)`; apply's names `apply -f FILE --tenant T --plan (prints what plan -f prints, writes nothing)`.
- **8.8 in `scripts/first-apply.sh`.** Against the fake node, after 8.7: a change that plans clean (exit 0) and one that is rejected (an unknown field, P0103, exit 2). For each, `status --field last`, then `plan -f`, then `apply --plan` with the same arguments, then `status --field last` again: the index must not have moved, the exit must be plan's, and the output must equal plan's byte for byte. Then the workload's `env` must be as it was, and `--plan --wait` and `--plan --no-wait` must each exit 1 with the reason.
- **`docs/an-application.md`.** Section 2: one sentence, under the first apply, that `--plan` in place of `--wait` prints the same plan as `plan -f` and writes nothing. Sections 6 and 7: the plan shown with `--plan` before the apply, and each box names `apply --plan` as run against a stand-in only. Section 9 gains "What changed, and who changed it": `nextgen changesets` (each changeset, oldest first: identifier, index, number of changes, by whom), `nextgen diff --from INDEX --to INDEX` (what changed, field by field, in the plan's form), and `plan -f` of your own declaration as the way to see a change someone else made, with a removed call as the example, in three lines of output from one run against a fake node. It says that a call removed by a changeset opens no diagnosis today; section 9's box names that as not yet built. Section 10 is not touched.

### Differences from the brief

- `cmd/nextgen/main.go` is outside `internal/cli`. Its two lines changed are apply's and plan's usage text, which the brief asks for; nothing else in it changed.
- The brief asked for a refusal beside `--wait` and `--no-wait`. `--recover`, `--run` and `--approval` beside `--plan` are refused too, since `plan -f` takes none of them and falling through to the apply would write.

### Results, with the commands

On the laptop (Darwin arm64), each once unless said, with `NEXTGEN` unset; the scripts under the `laptop-timed` lock:

- `bash scripts/first-apply.sh`, twice, before the break and after it was restored: `PASS 8.1` to `PASS 8.8`, `first-apply.sh: 8.1 to 8.8 passed`. 8.8's lines: `exit 0: apply --plan printed what plan -f printed, and the index stayed at 77`, the same for `exit 2`, and `with --wait or with --no-wait: refused, and the refusal says why`.
- `bash scripts/one-application.sh X`: `PASS X.1`, `PASS X.3`, `PASS X.2`, `PASS one application: groups X`.
- `scripts/precheck.sh scripts/first-apply.sh`: `vet passed`, `imports passed`, `stage1 passed`, `stage1-symlink passed`, `first-apply passed`, `PRECHECK PASS (logs removed)`.
- `go test ./internal/cli/ ./cmd/nextgen/`: no test files in either.
- `nextgen debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. `nextgen debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.
- `gofmt -l cmd internal` printed nothing; `shellcheck -S warning scripts/first-apply.sh` passed.
- The page's example, a scratch script not kept: a server and a fake node on the laptop, two workloads shaped like the application's, the server's call removed by a second changeset. `changesets` listed both, at 1.9 and 1.14; `diff --from 1.9 --to 1.14` printed `calls (field 4): ["tasks-db"] -> []`; `plan -f` of the first file printed `calls (field 4): [] -> ["tasks-db"]    live: applies without a restart`; `problems` printed `no problems in root/home: no diagnosis is open`.

### The break

`return planOnly(wf)` taken out of apply's `--plan` branch, so `--plan` falls through to the apply. 8.8 fails on the index:

```text
FAIL in step "8.8 apply --plan writes nothing": apply --plan moved the store's index from 77 to 79; it printed: committed at index 1.78
```

Restored, and `first-apply.sh` passed 8.1 to 8.8 again.

### New: for the owner to overturn

1. **Code.** `apply --plan` is `plan -f` by the same function, so it takes plan's flags only: `--recover`, `--run` and `--approval` beside it are refused, where a plan of a recovery could have been offered.
2. **Code.** `apply --plan` does not read `NEXTGEN_APPLY_WAIT`, so a script that sets it can still plan.
3. **Design.** Sections 6 and 7 show the plan as a command of its own before the apply, though `apply --wait` prints the same plan before it commits.

### Not verified

- `apply --plan` of a TypeScript source file: it takes the same `planSource` path as `plan -f`, and 8.8 runs a JSON changeset only.
- Any of it on a real machine, or by a walker.
- The index check rests on the fake node and the controllers writing nothing during the step; it held in three runs.
- The page's example output is from a JSON declaration, not from `tasks/tasks.ts`.

### For the documents

- The glossary and the ADRs need nothing: `apply --plan` is a second name for planning, not a new term.
- The feature-table sentence: a change can be seen before it is made with `apply --plan`, which prints what `plan -f` prints and writes nothing, and the application page names `changesets`, `diff` and `plan -f` for what changed and who changed it; on a laptop only.

### Invariants the step proves

- `apply --plan` leaves the store's index where it was, for a clean plan and for a rejected one.
- Its output and exit status equal `plan -f`'s with the same arguments.

## Build log: one restore at a time, and what a restore does not bring back

Three faults of `nextgen volume restore`, each seen on real machines, and each fixed on release 12 with no field, seed, protocol or diagnosis code changed. Both pins are unmoved. (F1) After a restore killed at the delete, two runs at once to different times were both admitted, and the backup the volume came back from was the later write's; the other run waited out its timeout. (F2) After a finished restore, `plan -f` of the person's own declaration showed each restored volume's `from_backup` going to nothing. (F3) Nothing said what a restore does not bring back. Now a second restore that would choose another backup is refused, by the command and by admission, and writes nothing; the declaration plans as no change after a restore; and the plan lists what is not brought back. Shown on the laptop by four new steps of group R, each broken once, and on two test machines once, with a writer in the database: one run admitted, the other refused, and the rows those of the admitted run's backup. With admission's refusal taken out, both declares were admitted again.

### What was built

- **One restore at a time: admission.** A put that changes or clears `from_backup` of a volume fixed on no node yet, whose `from_backup` names a backup by its identifier that no node has made it from (no `made_from` recorded), is refused with R0309, in words of its own: `V is declared to be made from backup ID, and no node has made it yet; from_backup cannot be changed until it has been: the volume is made from one backup, and a change now would let the later of two writes choose it, as when two runs of nextgen volume restore of it overlap`; for a put that clears it, `cannot be cleared until it has been: the volume would be made empty, and the backup given up`. Its help: run the same command again with the same `--from`; once `view volume` says it is made, another restore may choose another backup; to make it empty, delete the volume and declare it again. The fact `node` is `none`. A volume fixed on a node and not made was already refused with R0309 (L6.7a); that path is unchanged. A changeset that also raises `replacements` (`volume replace --empty`) is not refused, as before.
- **Why R0309.** Its rule is the same one: `from_backup` is read once, when a node first makes the volume, and is not changed while that is still to come. Release 12 already gives R0309 its own words for "fixed and not made", whose seed message says "already made"; this is the same use for "fixed on no node and not made". No other code says it, and the seed does not move.
- **One restore at a time: the command.** Its read refuses, exit 2, before it writes anything, when a named volume is declared from another backup and not made from it, and also when it is made from another backup but the workloads that mount it are still held by the restore that declared it (their last write and the volume's are one changeset). The words, followed by `nothing was written by this run`: `volume restore: refused: a restore of volume V is under way: it was declared at index I to be made from backup ID, taken TIME, and no node has made it from that backup yet. One restore of a volume runs at a time: the command that began it, run again with the same --from, finishes it (for volume V alone, --from ID names that backup); this command's --from X chooses another backup, and is refused until that restore has ended or been finished`.
- **When two runs read the store before either wrote.** Each step that admission refuses for a reason that is not access, the delete or the declare, makes the run read the store again. If the restore under way chose another backup, the run is refused with the words above and `nothing was written by this run`, exit 2. If it is the same restore, to the same backups, the run goes on from where the store stands, or ends 0 saying `another run of this restore, to the same backups, finished it`. Before its delete, a run reads each volume again and follows the same path if one is gone or has another identity, so that it does not delete a volume another run has just declared.
- **A change that writes nothing** is no longer printed at index 0.0: `held already, by another run's change`, `declared again already, by another run of this restore, from the same backups: nothing to write`, `lifted already, by another run of this restore: nothing to write`.
- **F2, what applying did before the fix.** On a fake node, with the base commit's build and a temporary copy of group R with one step added after R.4: the plan of the declaration as first applied showed, for each volume, `from_backup (field 7): "786f5ffd…" -> ""    (default)`. Applied, it exited 0, `committed at index 1.76`, one changeset of two outcomes, `update volume db … rev 1.2` and `update volume files … rev 1.2`. The volumes kept their identities; `from_backup` read empty after; pg and app stayed at generation 2; the fake node's volume still held the backup chosen; the decisions after it were the two workloads' outcomes, converged at generation 2, and the next backups, ordered and made as before. So it cleared the field and wrote a changeset, and nothing else: no second restore, no volume emptied, no restart. The controller reads `from_backup` only while a volume is not made.
- **F2, the fix.** A put of a made volume that leaves `from_backup` out, and does not raise `replacements`, keeps the stored value (`keepSpentFromBackup`, in `evaluate.go`'s put of an existing object). The plan shows the volume unchanged and the apply writes nothing. A put that names `from_backup`, empty or not, is read as written, and the rules above judge it. `volume replace --empty` raises `replacements` and leaves the field out, so it is cleared as before. Made means fixed on a node and made there, or `made_from` recorded.
- **F3, "not brought back".** The restore's plan ends with a block, with only the lines that apply:

  ```text
    not brought back:
      writes to each volume after its backup's time, as above
      the declarations: every volume, workload and secret stays as it is declared now; a change since the backups, such as a size, a backup period, an image or a command, stays
      secrets stay at the version each workload runs now: db-pass version 2 (run by pg; version 1 at the backup's time); a copy of a secret kept inside a restored volume, as a database keeps its own password, comes back as it was at the backup: the workload's start must set it again from the secret, or a person must, after the restore
      volumes not named: db, each as it is now
      what the workloads keep outside these volumes, or sent elsewhere since the backups (to another service, by mail), stays as it is
  ```

  The secrets line comes only when a workload that stops runs a secret; the version at the backup's time is read as of the earliest backup chosen for a volume it mounts, and shown only when it differs. The volumes line comes only when the tenant has live volumes not named, and when a stopped workload mounts one of them it adds `; they stop with their workloads, and start again on them as they are: V (which W mounts)`.
- **The page.** Section 10 of `docs/an-application.md` gains a sentence on one restore at a time and on the plan after a restore, and a paragraph on what a restore does not bring back: the writes, the declarations, the secret's copy inside Postgres's data and what the example's password step does about it (it sets the role's password from the secret's file at every start, section 8), what a database without such a step needs (its password set from the secret by hand after the restore), the volumes not named, and what the application keeps elsewhere.
- **The checks.** Group R gains R.8 to R.11 on the fake node, and pg in its setup runs a secret, `db-pass`, for R.11. `verify/attack/rcheck2/two.sh` is new: on a node, a restore of one volume ended at its delete, then two runs at once to two backups, and the rows counted.

### Files

`internal/admission/frombackup.go` (the not-made rule, `refuseUnmade`, `keepSpentFromBackup`), `internal/admission/evaluate.go` (one call), `internal/cli/volumerestore.go`, `scripts/one-application.d/fake.sh` (group R), `verify/attack/rcheck2/two.sh` (new), `docs/an-application.md` (section 10 only), this log.

### Differences from the brief, and why

- **"newest" is not covered by admission's rule.** The rule refuses a change only when `from_backup` names a backup by its identifier. `scripts/backup-restore.sh` L6.5 has the owner plan a change of `from_backup` from `newest`, as `apply --recover` declares it, to a named backup, before the volume is made, and expects it accepted; the brief's rule as first written refused it with R0309. `newest` names no backup yet, so naming one in its place does not replace a choice. The command's own read still refuses a restore of a volume declared from `newest` and not made.
- **R.9 also asks that no run prints an index for a change that wrote nothing**, the "index 0.0" finding of "Build log: R, the check and its fix", so that the step has a break of its own.

### Shortcuts

- The machine break was a build of this tree with the refusal disabled through a Go build overlay outside the tree, put in place of the node's binary with only the server restarted; the tree was not edited for it.
- On the machines the backup period was set by the harness's `reput`, not by a declaration, so that a second backup came in two minutes; the reader's declaration was then given the same period.
- R.8 and `two.sh` end the first restore with the build's test hook (`NEXTGEN_TEST_RESTORE_EXIT=deleted`), as the check of "Build log: R, the check and its fix" did, not with a signal.

### Pins

Both unmoved: no field, kind, seed, protocol or diagnosis code changed. The seed and protocol checks below print the pins release 12 had.

### Results, with the commands

On the laptop, from `experiments/first-build` with `NEXTGEN` unset:

- `nice -n 19 go test -p 2 -count=1 ./internal/admission/ ./internal/cli/`: no test files in either. `GOOS=linux go vet ./...`: clean. `gofmt -l cmd internal`: nothing. `shellcheck -S warning` passes on `fake.sh` and `two.sh`.
- `nextgen debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. `nextgen debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`.
- `bash scripts/one-application.sh X B R`, 75 s: X.1 to X.3, B.4, B.1f to B.3f, R.1, R.4, R.10, R.5, R.6, R.8, R.9 and R.11 pass; B.1 to B.4, R.2, R.3 and R.7 SKIP by name; `PASS one application: groups X B R`. In R.8 the run to the later time was refused by admission at the declare, `error[R0309] db.from_backup: …`, then by its read, exit 2, `nothing was written by this run`; the other declared at 1.258 and lifted at 1.269. In R.9 one run declared and lifted, the other printed `declared again already, …` and `lifted already, …`, both exit 0. R.10's plan: four objects `(unchanged)`, and the apply `unchanged: nothing to propose`.
- `bash scripts/stage3.sh`: `PASS`, 64 s.
- `bash scripts/backup-restore.sh`: `PASS all steps`, 40 s, L6.7a among them. Its first run, before the narrowing above, failed L6.5.
- `bash scripts/precheck.sh scripts/one-application.sh`: `PRECHECK PASS (logs removed)`, 243 s.

On two test machines made for the run: N, Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB disk and an empty 8 GiB second disk; D, the same with no second disk, for the target. With `NEXTGEN` set to a build of this tree, once each, in this order:

- **W0**, `scripts/one-application.sh W0` with N alone, 145 s: `PASS W0.0`, the application of `examples/tasks` up from a bundle of this tree.
- The writer of `verify/attack/rcheck2/` started on N, a row every 50 ms. Then **B**, `scripts/one-application.sh B`, 46 s: `PASS target up`, B.1 to B.4. `backup target set` took the database volume's first backup with the writer running, stated 14:19:18.32.
- Both volumes were given `backup_every "2m"` through the harness's `reput` and `apply`. A copy of the example with `backup_every: "2m"` on both volumes, and nothing else changed, was then applied as the reader's declaration; that apply also took out an environment value the harness had added, so both workloads restarted, and after it the plan showed all five objects unchanged. The second backup was stated 14:21:18.45. The writer was stopped 22 s later.
- **(1)**, `two.sh tasks-db <first> <second>` on N, 31 s. The restore to the first was ended by the test hook just after its delete (exit 9). Then two runs at once. The run to the first backup exited 2: admission refused its declare, `error[R0309] tasks-db.from_backup: tasks-db is declared to be made from backup 11c6251f…, and no node has made it yet; …`, and its read then said `a restore of volume tasks-db is under way: it was declared at index 1.80 to be made from backup 11c6251f…, taken 2026-12-13T14:21:18.45244833Z, …`, and `nothing was written by this run`. The run to the second declared at 1.80, was made, lifted at 1.86 and exited 0. The counts: `backup 85bbe2c9…, stated 2026-12-13T14:19:18.323955983Z: rows at or before it 596, missing after the restore 0; rows after it 2718, back after the restore 2289` and `backup 11c6251f…, stated 2026-12-13T14:21:18.45244833Z: rows at or before it 2883, missing after the restore 0; rows after it 431, back after the restore 2`; `declares admitted 1`; the volume came back from the second backup, the admitted run's.
- **(2)**, on N, after it: `from_backup` read `11c6251f…`, the volume at revision 1.1. `plan -f` of the applied declaration: all five objects `(unchanged)`. `apply --wait` of it: `unchanged: nothing to propose`, `nothing was written, so there is nothing to wait for`, exit 0. Changesets in root/home 12 before and after; `from_backup`, identity and revision unchanged; the database at generation 4 before and after; 2,885 rows.

### The breaks

Each new step was broken once, the code restored, and the step passed again in the run above.

- **R.8, and the one break on the machines: admission's refusal taken out.** On the laptop, the not-made branch of `checkFromBackup` disabled: `FAIL in step "R.8 …": both runs' declares were admitted: declared again at index 1.258, … declared again at index 1.257, …`; the other run waited its 60 s and exited 6 with `nothing is lost: the workloads stay held, and the same command run again finishes this restore`, as the check had seen. On N, the same change built outside the tree with a Go build overlay, put in place of the node's binary, and only the server restarted: `two.sh` printed `declared again at index 1.103` and `declared again at index 1.104`, the run to the first backup waited 90 s and exited 6, the volume came from the second, and `one restore at a time did not hold: exits 6 and 0, declares admitted 2`, exit 1. The node's own binary was put back and the server restarted; the database converged and `problems` printed none. The tree's `frombackup.go` was not changed for the machine break.
- **R.10: `keepSpentFromBackup` not called.** `FAIL in step "R.10 …": the plan of the declaration as first applied changes from_backup of a restored volume`.
- **R.9: the wording for a change that writes nothing taken out.** `FAIL in step "R.9 …": a run printed index 0.0 for a change that wrote nothing`, after `declared again at index 0.0` and `lifted at index 0.0`.
- **R.11: the secrets line not printed.** `FAIL in step "R.11 …": output lacks "    secrets stay at the version each workload runs now: db-pass version 2 (run by pg; version 1 at the backup's time); …"`.

### What is left

- **Two runs that both read the volume as it was, before either wrote.** The re-read before the delete narrows this and does not close it. A delete names a volume by name, not by identity, so a run that stalls between its re-read and its delete for as long as the other run takes from its delete to its declare (the wait for the copies to be set aside, seconds) would delete the volume the other run declared. Nothing is lost then: the copy set aside by the first delete is kept, the volume comes from the later run's backup, and the other run waits out its timeout. For release 13: a delete in a changeset may name the identity it expects, and is refused when the live object of that name is another.
- **A second restore of a made volume whose restore has not lifted its hold** is refused by the command's read only; by the code, admission would accept its delete (not tried). The brief asked admission for the not-made case.
- **R0309's seed message** still says the volume is already made. For release 13, a message that fits every use: `from_backup is read once, when a node first makes the volume, and cannot be changed while that is still to come or once it is made`, and R0113's help, which still says to lift the hold.
- **`keepSpentFromBackup` is admission's**, not the kind's. For release 13: declare in the volume kind that `from_backup` is spent once the volume is made, so that every reader sees it the same way.

### Found, not fixed

- A run that names only some of the volumes of a restore under way, with the same backups, is let go on as the same restore; what it lifts while the other volumes are not made was not tried.
- The refused run prints admission's whole refusal before its own, about six lines. The words of both are kept.

### New: for the owner to overturn

- **Design.** R0309 is used for a change of `from_backup` on a volume fixed on no node and not made, with its own words, and the fact node `none`.
- **Design.** `newest` may still be changed before the volume is made; a named backup may not.
- **Design.** A put that leaves `from_backup` out of a made volume keeps it, where before it cleared it. An empty `from_backup` named on purpose still clears it.
- **Code.** A refused delete or declare that is not an access refusal makes the run read the store again, at most three times; the same restore is followed, another one refuses the run.
- **Code.** The command's read also refuses when the volume is made from another backup and its workloads are still held by that restore, judged by their last write being the volume's.
- **Code.** The secrets line reads each workload as of the earliest backup chosen for a volume it mounts.
- **Code.** R.8 to R.11 are steps of group R; `two.sh` is a script beside the writer and the counter.

### Not verified

- One run of each step, of each machine step and of each break, on one machine size.
- Two runs at once from a restore not begun, both reading the volume before either wrote; the re-read before the delete was not driven to its window.
- A restore of two volumes on the machines; the machine runs restored the database's volume alone.
- The secrets line on a machine after a rotation, and the page's paragraph against a real restore to before a rotation.
- `apply --recover` followed by a change of `newest` to another named backup after one was named.
- `scripts/release-10-shapes.sh`, `files.sh` and the machine scripts that declare `from_backup`, not run.

### Sentences for the ADRs and `CONTEXT.md`

- A volume's `from_backup` is how it is first filled: read once, when a node first makes it, and spent after. Admission refuses a change of the backup named while the volume is not made, and keeps it when a put leaves it out once made.
- One restore of a volume runs at a time: a second that would choose another backup is refused before it writes anything; the same command finishes the first.

### The invariants the steps show

- While a volume is declared from a named backup and not made, no changeset changes that backup (R.8, and on N).
- Two runs of the same restore at once make each volume once (R.9).
- After a restore, the person's declaration writes nothing (R.10, and on N).

### The feature table

One restore at a time: a second restore that would choose another backup is refused, by the command and by admission, and writes nothing; after a restore the declaration plans as no change; the plan says what is not brought back. On a fake node and once on a real node with a writer, with one break each.

## Build log: M on a machine

**What was built.** Slice M ran once on two clean test machines on the build at 1aea6b3. `N` is the documented size: 2 CPUs, 2 GiB, a 20 GiB disk and an empty 8 GiB data disk. `D` held the storage and ran the load; the prober ran on the laptop. The steps:

- the install from the bundle, as `docs/getting-started.md` gives it;
- `install --data` on `N`'s data disk;
- the storage on `D` with `target up`, then `backup target set`;
- `scripts/measure-app.sh` through its eleven states.

Every figure is from **ten-minute states** (`STATE_SECONDS=600`) and three-minute short states (`RESTART_SECONDS=180`), not the plan's half hour. `scripts/measure-app.sh -c SETTINGS check` printed PASS M.1 to M.5. Two defects of the sampler were found on the real node and fixed. One build defect stopped one of the five extra workloads.

**Files.** Only `scripts/measure.sh` and the selftest in `scripts/measure-app.sh` changed. The following stay in the run's scratch folder, outside the repository: the settings file, the declarations of the probe route and of the five extra workloads, the load, the samples and the table.

**What the run did, in order** (from the notes in `interventions.tsv`):

| state | what was done | length |
|---|---|---|
| `rest` | the install with nothing declared | 10 min |
| `app` | the two `secret generate` commands; `apply -f tasks/tasks.ts --wait`, which exited 0 through two R0102 exits of the server before Postgres answered; then a public probe route | 10 min 45 s |
| the fill, between `app` and `use` | `fill.py fill` from `D`: 20 projects, 1,000 tasks, 40 attachments of 0.5 MiB | 61 s |
| `use` | the load below | 10 min |
| `more` | five more workloads declared beside the application; four ran | 10 min 27 s |
| `backup` | both volumes given `backup_every: "1m"` until each had a backup newer than the state's start, then the declaration applied back | 11 min 5 s |
| `restart-server`, `restart-agent`, `restart-gateway` | `systemctl restart` of each | 3 min each |
| `reboot` | `systemctl reboot` of `N` | 3 min |
| `setting` | `ENABLEREGISTRATION` set to `false` in the declaration, then applied | 3 min 17 s |
| `upgrade` | `tasks-upgraded.ts` applied; then `fill.py info` printed `version v2.8.0 registration off` | 3 min 21 s |

**How to read the tables** (`measure_report.py --states --settle 180`):

- Memory is the median after the first 180 s, with the largest value in brackets. CPU is the mean, with the largest value between two samples in brackets.
- The sampler took a sample every 5 s for 180 s after each note, and every 60 s otherwise. A three-minute state therefore has no samples after the settle, and its figures carry a ~.
- Rows for `app` carry identifiers, not names. The first sampler named sandboxes by the `instance` field of `record.json`, which is an identifier on a real node. It was fixed during `app` (see Differences). In `app`, the row `…de4a…` is the server `tasks`, and `…de5d…` is Postgres `tasks-db`.

Memory, MiB:

| component | rest | app | use | more | backup | restart-server | restart-agent | restart-gateway | reboot | setting | upgrade |
|---|---|---|---|---|---|---|---|---|---|---|---|
| server RSS | 40.5 (40.6) | 44.2 (48.9) | 47.6 (48.1) | 48.4 (49.8) | 49.4 (51.5) | ~40.8 | ~41.7 | ~41.8 | ~42.2 | 43.7 | 44.7 |
| server PSS | 28.5 | 29.6 (34.2) | 32.9 | 32.1 | 33.1 (35.2) | ~24.7 | ~25.5 | ~25.6 | ~26.5 | 27.9 | 28.9 |
| server cgroup | 15.6 | 20.0 (25.9) | 24.6 | 25.6 | 26.4 (28.6) | ~15.8 | ~16.5 | ~16.5 | ~49.1 | 50.2 | 51.2 |
| agent RSS | 27.1 | 28.3 | 28.5 | 29.1 | 29.1 | ~29.2 | ~27.5 | ~27.8 | ~27.5 | 27.7 | 27.9 |
| agent PSS | 15.2 | 13.9 | 14.0 | 13.0 | 13.1 | ~13.1 | ~11.8 | ~12.1 | ~11.9 | 12.1 | 12.4 |
| agent cgroup | 9.0 | 657.9 (719.5) | 658.8 | 831.7 (873.3) | 723.8 (838.9) | ~638.6 | ~637.5 | ~637.9 | ~968.4 | 961.7 | 990.7 |
| gateway RSS | 24.0 | 26.8 | 29.2 (29.6) | 28.2 | 28.3 | ~28.4 | ~28.4 | ~26.2 | ~26.0 | 26.8 | 26.8 |
| gateway PSS | 12.1 | 12.4 | 14.6 (15.0) | 12.0 | 12.1 | ~12.2 | ~12.3 | ~10.4 | ~10.5 | 11.2 | 11.2 |
| gateway cgroup | 6.2 | 8.5 | 10.7 | 9.6 | 9.7 | ~9.7 | ~9.8 | ~8.3 | ~8.3 | 9.1 | 9.1 |
| supervisors RSS | 0 | 44.7 (48.8) | 44.6 | 133.4 (138.3) | 133.2 | ~133.2 | ~133.3 | ~133.3 | ~137.9 | 132.5 (140.0) | 132.3 |
| supervisors PSS | 0 | 17.6 (21.8) | 17.6 | 43.8 (49.6) | 43.6 | ~43.6 | ~43.7 | ~43.8 | ~51.7 | 44.4 (51.2) | 44.5 |
| restic RSS / PSS, largest | 0 | 52.7 / 51.3 | 0 | 0 | 62.2 / 70.3 | 0 | 0 | 0 | 0 | 0 | 0 |
| tasks RSS | - | 277.3 (284.8) | 376.9 (383.3) | 340.3 (377.4) | 337.4 | ~336.5 | ~334.4 | ~333.7 | ~293.9 | 275.0 (293.6) | 308.2 (312.8) |
| tasks PSS | - | 246.8 (256.2) | 313.0 (319.8) | 276.6 (312.9) | 274.7 | ~274.1 | ~272.9 | ~272.5 | ~254.8 | 236.0 (254.3) | 268.8 (273.4) |
| tasks cgroup | - | 41.7 (47.6) | 82.8 (85.5) | 65.6 (82.8) | 61.8 | ~58.8 | ~58.2 | ~58.0 | ~49.9 | 41.1 (47.3) | 52.1 |
| tasks-db RSS | - | 322.1 (324.4) | 404.8 (425.5) | 402.9 | 380.1 | ~360.7 | ~363.1 | ~332.4 | ~282.2 | 425.0 | 433.9 (440.1) |
| tasks-db PSS | - | 130.6 (138.0) | 170.5 (174.5) | 157.5 (168.0) | 147.5 | ~138.0 | ~138.1 | ~125.4 | ~101.5 | 125.3 | 130.6 (134.4) |
| tasks-db cgroup | - | 148.3 | 188.6 (192.9) | 165.9 (188.7) | 147.1 (154.8) | ~139.8 | ~139.5 | ~131.9 | ~60.5 | 76.7 | 78.4 |
| copyparty RSS / PSS / cgroup | - | - | - | 239.6 / 165.6 / 58.4 | 240.5 / 166.3 / 58.7 | ~240.4 / 165.9 / 58.5 | ~240.7 / 166.2 / 58.6 | ~240.9 / 166.3 / 58.7 | ~238.2 / 164.1 / 56.7 | 240.5 / 166.0 / 58.6 | 241.0 / 166.5 / 58.9 |
| valkey RSS / PSS / cgroup | - | - | - | 78.8 / 42.6 / 15.6 | 78.9 / 42.6 / 15.6 | ~78.9 / 42.7 / 15.7 | ~78.9 / 42.7 / 15.7 | ~79.0 / 42.7 / 15.7 | ~77.0 / 41.5 / 15.0 | 77.8 / 42.0 / 15.6 | 77.9 / 42.1 / 15.7 |
| static RSS / PSS / cgroup | - | - | - | 73.8 / 34.5 / 20.2 | 74.1 / 34.5 / 20.2 | ~74.1 / 34.6 / 20.2 | ~74.1 / 34.6 / 20.2 | ~74.1 / 34.6 / 20.2 | ~72.4 / 33.6 / 19.7 | 73.8 / 34.9 / 21.0 | 73.9 / 35.0 / 21.0 |
| mosquitto RSS / PSS / cgroup | - | - | - | 56.5 / 24.3 / 13.2 | 56.8 / 24.4 / 13.2 | ~56.8 / 24.4 / 13.2 | ~56.8 / 24.4 / 13.2 | ~56.8 / 24.4 / 13.2 | ~55.0 / 22.9 / 12.1 | 56.4 / 24.3 / 13.5 | 56.5 / 24.3 / 13.6 |
| **machine left** (MemAvailable, median (smallest)) | 1536.0 (1524.8) | 1283.9 (1265.0) | 1241.8 (1232.9) | 1196.1 (1180.8) | 1197.1 (1143.9) | ~1211.8 | ~1215.2 | ~1220.4 | ~1260.5 | 1248.4 (1225.7) | 1234.0 (1201.8) |

CPU, % of one core:

| component | rest | app | use | more | backup | restart-server | restart-agent | restart-gateway | reboot | setting | upgrade |
|---|---|---|---|---|---|---|---|---|---|---|---|
| server | 5.39 (7.80) | 5.34 (7.60) | 5.35 | 5.29 (12.40) | 5.27 | ~4.62 | ~4.67 | ~4.66 | ~4.55 | ~4.71 | ~4.73 |
| agent (process) | 0.45 | 1.11 (2.80) | 1.14 | 2.29 (3.60) | 2.26 | ~2.02 | ~1.43 | ~1.44 | ~2.09 | ~2.08 | ~2.09 |
| agent cgroup | 0.93 | 1.60 (120.90) | 1.70 | 2.82 (63.35) | 2.79 (70.60) | ~2.54 | ~1.93 | ~1.95 | ~4.54 (68.31) | ~2.57 | ~3.19 (25.39) |
| gateway | 0.03 | 0.06 | 0.23 (3.00) | 0.07 | 0.07 | ~0.06 | ~0.06 | ~0.06 | ~0.07 | ~0.07 | ~0.07 |
| supervisors | 0 | 0 | 0.02 | 0.03 | 0.03 | ~0.02 | ~0.03 | ~0.03 | ~0.02 | ~0.02 | ~0.02 |
| tasks | - | 0.38 | 2.97 (15.86) | 0.40 | 0.38 | ~0.36 | ~0.34 | ~0.36 | ~0.67 (8.20) | ~0.60 (7.69) | ~0.39 |
| tasks-db | - | 4.63 (84.50) | 8.08 (16.85) | 4.67 | 4.65 | ~4.42 | ~4.48 | ~4.57 | ~4.74 | ~4.67 | ~4.99 (21.09) |
| copyparty / mosquitto / valkey / static | - | - | - | 0.41 / 0.71 / 0.97 / 0.20 | 0.41 / 0.71 / 0.97 / 0.21 | ~0.38 / 0.65 / 0.98 / 0.19 | ~0.38 / 0.61 / 0.90 / 0.17 | ~0.38 / 0.62 / 0.90 / 0.18 | ~0.40 / 0.65 / 1.00 / 0.21 | ~0.39 / 0.64 / 0.92 / 0.20 | ~0.39 / 0.64 / 0.98 / 0.20 |
| **machine busy**, % of all cores | 4.04 (8.83) | 7.89 (95.99) | 10.57 (58.12) | 9.89 (75.52) | 9.97 (63.07) | 22.80 | 22.47 | 22.53 | 23.53 (84.29) | 22.87 | 23.62 (51.79) |

Disk, at the state's last full sample. The first sampler counted the roots and the agent's folder in apparent bytes; Differences says what was on the disk.

| item | rest | app | use | more | backup | setting | upgrade |
|---|---|---|---|---|---|---|---|
| unpacked roots (apparent) | 0 | 1.41 GiB | 1.41 GiB | 2.57 GiB | 2.57 GiB | 2.57 GiB | 2.57 GiB |
| image cache | 0 | 167.4 MiB | 167.4 MiB | 266.7 MiB | 266.7 MiB | 266.7 MiB | 318.8 MiB |
| restic's cache | - | 1.7 KiB | 1.7 KiB | 1.7 KiB | 121.4 KiB | 121.4 KiB | 121.4 KiB |
| journal | 16 MiB | 16 MiB | 24 MiB | 48 MiB | 56 MiB | 160 MiB | 168 MiB |
| server folder | 1.5 MiB | 3.1 MiB | 3.1 MiB | 3.2 MiB | 3.2 MiB | 3.3 MiB | 3.3 MiB |
| store database / log / snapshots | 1.3 MiB / 189 KiB / 0 | 1.8 MiB / 240 KiB / 1.0 MiB | 1.8 MiB / 242 KiB / 1.0 MiB | 1.8 MiB / 299 KiB / 1.0 MiB | 1.9 MiB / 321 KiB / 1.0 MiB | 1.9 MiB / 356 KiB / 1.0 MiB | 1.9 MiB / 362 KiB / 1.0 MiB |
| volume group free | 8.00 GiB | 6.00 GiB | 6.00 GiB | 6.00 GiB | 6.00 GiB | 6.00 GiB | 6.00 GiB |
| tasks-db used of 1 GiB | - | 48.6 MiB | 66.9 MiB | 66.9 MiB | 66.9 MiB | 66.9 MiB | 67.1 MiB |
| tasks-files used of 1 GiB | - | 32 KiB | 20.0 MiB | 20.0 MiB | 20.0 MiB | 20.0 MiB | 20.0 MiB |
| root filesystem used | 2.40 GiB | 2.98 GiB | 2.99 GiB | 3.28 GiB | 3.32 GiB | 3.38 GiB | 3.43 GiB |

After the run, one full sample on the fixed sampler gave:

- the roots: **601 MiB** allocated (630,697,984 B);
- the image cache: 319 MiB;
- restic's cache: 272 KiB;
- the journal: 117 MiB;
- the root filesystem: 3.45 GiB used of 18.3 GiB.

The root filesystem grew 1.03 GiB from `rest` to `upgrade`.

**The backup** (state `backup`; restic 0.16.4 to the storage on `D`):

| volume | run | seconds | sent of read |
|---|---|---|---|
| `tasks-db` | first | 4.2 | 39.5 MiB of 66.7 MiB |
| `tasks-files` | first | 7.2 | 20.0 MiB of 20.0 MiB |
| `tasks-db` | second, a minute later | 3.7 | 0 B of 66.7 MiB |
| `tasks-files` | second, a minute later | 2.8 | 0 B of 20.0 MiB |

- At its largest, restic used 62.2 MiB RSS and 70.3 MiB PSS. The agent's cgroup reached 838.9 MiB during the state.
- Each volume's snapshot was given 104 MiB. The most used was 10.6 KiB, in one sample.
- `backup target set` took the first backup during `app`. restic then used 52.7 MiB RSS, and its snapshot 6.0 MiB of 104 MiB.

**Seconds not answered.** A prober on the laptop sent a request every 3 s with a 2 s timeout, to two targets:

- `page`: a public route to the server's `/api/v1/info`.
- `gw`: the members route. Its 401 counts as answered.

| state | page | gw | what the journal says |
|---|---|---|---|
| restart-server | 0 | 0 | the server stopped and was listening again in 0.19 s |
| restart-agent | 0 | 0 | stopped and started in 0.02 s; the gateway kept serving its last snapshot and loaded again within 1 s; no sandbox restarted |
| restart-gateway | 0 | 0 | stopped and started within one 3 s probe interval |
| reboot | 18 | 9 | no answer from 14:50:25 to 14:50:31; then the gateway answered 503 until the server's instance was ready, 5.6 s after the kernel's first line |
| setting | 0 | 0 | the new image was prepared while the old instance ran; the old instance stopped and the new one started 0.16 s apart |
| upgrade | 3 | 0 | the same order; one 503; the stop and the start 0.16 s apart |

- A 0 means no probe missed. The probes run 3 s apart, so an outage shorter than 3 s can fall between two of them.
- In `app`, `page` counts 46 s because the probe route was declared after the server was ready.
- `rest` counts all 600 s, since nothing was declared.

**The three avoidable costs** (`avoidable.tsv`, M.5). All three are the build's:

1. **The server with nothing declared uses 5.3% of one core**, the same in every ten-minute state. The store's checkpointer polls the log every 1 ms (`internal/store/member/checkpoint.go`, `DefaultCheckpoints`, `Poll`). Over 10 s on the idle server, `strace -c` counted 20,553 `nanosleep`, 20,874 `epoll_pwait` and 19,199 `futex` calls. Waking on a commit, or polling every 100 ms, would remove most of it. This is inference: neither was tried.
2. **319 MiB of pulled image blobs stay beside 601 MiB of unpacked roots**, for seven images, the upgrade's included. The image cache keeps every blob after its root is unpacked, and each execution unpacks its own full root. Two remedies:
   - drop each blob once it is unpacked, which removes the 319 MiB;
   - unpack each image digest once and share its root read-only, which removes most of the roots.
3. **The supervisors of six sandboxes use 43.8 MiB PSS (133 MiB RSS)**, about 7 MiB PSS each. Each instance has its own supervisor, a copy of the nextgen binary. The agent could supervise its sandboxes itself, or one supervisor could serve the whole node; either removes most of this cost.

Some larger costs are not the build's:

- The application's own processes: the server `tasks` at 269 to 313 MiB PSS, Postgres at 125 to 171 MiB PSS, and copyparty at 166 MiB PSS.
- gVisor's own share: the floor of a small sandbox by cgroup, 13 MiB for mosquitto, 16 MiB for Valkey and 20 MiB for a static nginx page.

**The load, as it was.** It ran on `D` for 590 s. It called the server's own API through the gateway, with the walker's signed-in session.

- Each second, it fetched one page of 50 tasks, as the page's own fetch does.
- Every 10 s, it made one edit: create a task, read it, change its title, delete it.
- Every 60 s, it reloaded the page.

In all: 590 requests, 59 edits, 9 reloads, 0 errors. The load is made up: one session, no browser rendering, and no attachments uploaded during `use`. The plan asks for "one browser session that loads and edits, and the API at one request a second". This load is the second half only.

**Differences, and why.**

**1. The sampler named sandboxes by an identifier.** On a real node, `record.json`'s `instance` is the execution's identifier; the workload's name is `assignment.workload_name`.

- Fixed in `measure.sh`: the name comes from `workload_name`, or from `instance` when a record has no `workload_name`.
- The measurement was stopped and started again inside `app`, with a note.
- The selftest's made-up record now has both fields. Its check is renamed "named from record.json (its workload_name, else its instance)".
- **The break:** with `workload_name` changed to `no_such_key` in a copy, the selftest fails "named from record.json" and "a sandbox's PSS is the sum…".

**2. The sampler counted gVisor's sparse filestore whole.** Each running sandbox's root holds a `.gvisor.filestore.*` file: 1 GiB apparent, a few KiB allocated. `du -sbx` counted 2.75 GiB of roots where 0.6 GiB was used.

- Fixed: `du -sx -B1`, which counts allocated bytes.
- The selftest's `du` stand-in gives allocated bytes for `-B1` and apparent bytes for `-b`. Its fixture gains a sparse 1 GiB filestore in a running root. Its check is renamed "as allocated (a sparse 1 GiB filestore counts nothing)".
- **The break:** with `du -sbx` restored in a copy, the selftest fails that check and "the agent's folder still counts every child but volumes and the cache".
- The table above keeps the run's apparent figures. The allocated figure comes from one sample taken after the run.

**3. A second route for the prober.** The members route cannot be probed without a cookie. So a second, public route, `tasks-probe`, points at the same server's port for `page`, and `gw` counts the members route's 401 as answered.

**4. ntfy did not run, because of a build defect.** The image is `docker.io/binwiederhier/ntfy` v2.33.0, declared by its index digest. It is a Docker manifest list (v2); the other four images are OCI indexes.

- The node refused it with R0109: "the node's image cache holds manifest sha256:ecd92e… under …, not the declared …; the index does not list sha256:ecd92e… for linux/amd64". The index lists ea7f0a… for amd64.
- Inference: the pull stores a manifest whose digest is not the one the index lists. Either the registry or the pull converts a Docker v2 manifest, or the cache keys it by the bytes after a conversion.
- To reproduce: declare that image by its index digest on one node. R0109 appears at the first start.
- The fix belongs in the image pull.
- ntfy was deleted about 2 min into `more`, so `more` ran four extra workloads, not five.

**5. Valkey runs beside the application, not as its cache.** The plan says "Valkey as the application's cache". Wiring it in would change the application's configuration, one more difference from the walk's example. The table has Valkey's own memory, but not its effect on the server.

**6. A declaration change set off the backup**, since no command takes a backup now. Both volumes got `backup_every: "1m"`, and the declaration was applied back once each had a newer backup. The wait caught the second run of `tasks-db`, so each volume has two runs in the state. Each second run sent 0 B.

**7. Dense sampling has a cost of its own.**

- In a three-minute state, every sample is dense: one every 5 s, each over ssh with sudo. "Machine busy" there is 22 to 24% of all cores. After the settle in the ten-minute states, it is 4 to 11%.
- Most of the journal's growth is the sampler's own logins: 142,819 lines and 53 MiB from ssh session scopes, against 435 lines from the gateway. The journal's 168 MiB is mostly not the install's.

**8. The agent's cgroup holds more than the agent.** It reads 640 to 990 MiB, against 12 to 15 MiB of the agent's own PSS. It includes the supervisors and the page cache of the roots the agent unpacked. Linux reclaims page cache, so "machine left" (MemAvailable) is the figure to read. After the reboot the server's cgroup rose from 16 to 49 MiB and stayed there. Inference: this is the page cache of the store, read at start.

**9. A sandbox's PSS can exceed its cgroup.** The server `tasks` shows 269 MiB PSS against a 52 MiB cgroup, and copyparty 166 against 59. A sandbox's mapped file pages, from the image's files and from gVisor's binary, are charged to whichever cgroup first read them. For the machine, the sum of PSS is the fairer total.

**Shortcuts:**

- States of ten and three minutes, not half an hour.
- One run.
- The fill made between two states, outside the samples.
- ntfy left out.

**Pins:**

- The five extra images, each by digest: Valkey, ntfy (failed), copyparty, mosquitto and nginx-unprivileged.
- The application's images, as in `examples/tasks`.
- restic 0.16.4, as the bundle carries it.

**Results, with the exact commands** (each run from `experiments/first-build`):

- `bash scripts/measure-app.sh -c SETTINGS check` printed PASS M.1 to M.5. M.1's first sample was at 13:59:34Z: 69 figures, 2 sandboxes, 1 volume group.
- The plan's break used the same settings with a new output folder and `MEASURE_CGROUP=/no/such/cgroup`, run as `bash scripts/measure-app.sh -c SETTINGS-BREAK check`. It exits 1 and prints:
  - `M.1 empty:` for each of the server, the agent and the gateway (`cg_mem_b` and `cg_cpu_usec`);
  - `processes instances (0 sandboxes found by their cgroup, 6 supervisors)`;
  - `inst:* (no sandbox found by its cgroup)`;
  - `FAIL M.1: the lines above name each empty field`.
- `bash scripts/measure-app.sh selftest` passes on the laptop. Its two breaks are under Differences.
- `shellcheck scripts/measure.sh scripts/measure-app.sh` is clean.

**Limits:**

- These are ten-minute states, so they say nothing of growth over a day.
- One run of each state.
- One machine size: 2 CPUs and 2 GiB.
- A made-up load from one session.
- The prober is 3 s apart, so it cannot see an outage shorter than 3 s.
- The disk table's roots are apparent sizes. The allocated figure comes from one sample after the run.
- Four of the five extra workloads ran. Valkey is not the application's cache.
- Dense sampling inflates the CPU figures of the three-minute states, and the journal.
- None of the three avoidable costs' remedies was tried.

**Assumptions, for the owner to overturn:**

- *Code:* the sampler counts a root's bytes as allocated, not apparent.
- *Code:* a sandbox is named by `assignment.workload_name`.
- *Design:* "machine left" is MemAvailable. A cgroup's figure is read beside it, not added to it.
- *Design:* the store's 1 ms poll is named the largest avoidable cost, ahead of the image cache's blobs, because CPU used at rest is a cost that never ends. By bytes, the blobs are larger.

**ADR and CONTEXT.** No sentence changes.

**Invariants.** None new.

**What it costs**, for the application page:

> These figures come from one machine of the documented size, 2 CPUs and 2 GiB, measured once in ten-minute states under a made-up load. With nothing declared, the install leaves 1.5 GiB of memory free and uses about 5% of one core, almost all of it the store polling its log. The to-do application with its database leaves 1.28 GiB free at rest and 1.24 GiB under one person's use. With four small services beside it, 1.2 GiB is free. The application's server uses about 0.3 GiB and its database about 0.15 GiB. A backup of both volumes takes 4 to 7 s and needs about 70 MiB more memory while it runs. On disk, the images and their unpacked copies take about 0.9 GiB for seven images, the application's volumes 87 MiB with the generated data, and the install's own store under 6 MiB. Restarting the server, the agent or the gateway leaves no request unanswered that a probe every 3 s can see. Changing a setting or upgrading the application's image costs at most one unanswered probe, 3 s. Rebooting the machine costs 18 s.

**Feature table:**

> "The whole install's cost, measured on a real node of the documented size: memory, CPU and disk for each component in eleven states, the backup, and the seconds not answered for each restart, a reboot, a setting and an upgrade (ten-minute states, one run)."

## Build log: the control plane's CPU at rest

The server took about 5% of one core at rest, in every state of the install's measurement. The cause was the store's checkpointer, which read the write-ahead log's index every millisecond (`Poll: time.Millisecond` in `internal/store/member/checkpoint.go`) to see whether a step of 1 MiB had built up. Now each of the apply loop's commits wakes it, and a timer of one second is its fallback. At rest the server takes 0.42% of one core on a test machine, down from 5.47%, and about a quarter of a percent on the laptop, down from about 6.5%. What a checkpoint guarantees is unchanged: the write-ahead log stays bounded under steady writes, a clean stop leaves its marker, and a log snapshot is untouched. The store's write rate did not fall in the scripts that time it, and every timed bound passes; a server under light load now answers about half a millisecond later at the median, because nothing keeps it awake between requests (below). No seed, protocol, field or code number changed, and both pins are unmoved.

### What polled, and what it does now

- **Before.** A goroutine read the index header (two 32-bit words of the `-shm` file, `mxFrame` and `nBackfill`) every millisecond. It ran a background step, a passive checkpoint and then an fsync of the database, when a step's worth of frames was uncopied, or when `Every` (1 s) had passed since the last step with any frame uncopied. Almost every wake-up found nothing to do. With nothing written, it still cost a pread, a timer and a scheduler wake-up a millisecond, and the Go runtime's timer machinery around them: on the machine, about 2,000 nanosleep, 2,000 epoll waits, 1,900 futex calls and 860 preads a second.
- **Now.** Only the apply loop's commits add frames to the log. Each commit, after the apply loop's own restart or backstop if it made one, sends on a channel of one slot without waiting, and the goroutine wakes. It then decides as before: a step when a step's worth is uncopied, or when the floor (`Every`) has passed with frames uncopied. While frames stay uncopied below a step, its timer is set for the floor's due time, so a last small commit is still copied within about a second with no commit after it. Otherwise the timer is the fallback, `Poll`, now one second: at rest, one wake-up a second, one pread.
- **Unchanged.** The apply loop's restart (past 16 MiB) and backstop (past 64 MiB) run on the commit as before, under the same lock as a background step. The clean stop closes the same stop channel and waits for the goroutine, then writes its marker, as before. A log snapshot does not wait on the checkpointer, before or after; its code is unchanged. The `--checkpoint-*` flags and their defaults are unchanged; `Poll` has no flag.
- **Why this and not a slower poll.** A poll of, say, 100 ms would cost a tenth as much at rest, but under steady writes a step would start up to 100 ms after the commit that filled it, and the log would grow past the step by what is written in that time. The wake starts a step on the commit that fills it, sooner than the old poll did, and costs nothing at rest but the fallback.

### Figures, before and after

On the laptop, a server started as `scripts/stage1.sh` starts one (a fresh folder, a loopback port, one token), at rest, its CPU time from `ps -o cputime` over two windows of 60 s after 10 s of settling:

| build | window 1 | window 2 |
|---|---|---|
| before (base commit) | 3.67 s (6.1% of one core) | 4.08 s (6.8%) |
| after | 0.16 s (0.27%) | 0.12 s (0.20%) |

On one test machine made for the run (Ubuntu 24.04, 2 CPUs, 2 GiB), with the first page's install from a bundle of the base commit and its example page workload running, then the same install raised in place with a bundle of this tree (`install` run again; the page was taken back running). At rest, after 30 s of settling, CPU from `/proc/PID/stat` over 120 s, then `strace -c -f -p PID` for 10 s. The base was measured twice:

| process | before | after |
|---|---|---|
| server | 6.57 s and 6.59 s in 120 s: 5.47% and 5.49% of one core | 0.51 s: 0.42% |
| server, system calls in 10 s | 72,951 and 72,699 | 2,384 |
| agent | 0.96 s and 0.95 s: 0.79% | 0.94 s: 0.78% |
| agent's children (the `ip` it runs) | 0.58 s: 0.48% | 0.57 s: 0.47% |
| agent, system calls in 10 s | 21,628 and 21,700 | 20,125 |
| gateway | 0 and 0.01 s: 0% | 0 s: 0% |

The server's calls in 10 s, before: futex 18,986, nanosleep 19,865, epoll_pwait 20,610, pread64 8,614, read and write 1,975 each. After: futex 739, nanosleep 264, epoll_pwait 1,139, write and read 39 each; pread64 is not among the ten most. After the measurement the server was restarted once and its status read `last_stop clean`.

### The other timers

In the server process, firing more often than once a second at rest, both left as they are:

- **The store's Raft tick, every 100 ms** (`internal/store/member/apply.go`, `raftLoop`). It is Raft's clock: a heartbeat each tick and an election after ten. A single voter makes no `Ready` on a tick, so a tick costs a wake-up and a channel send to Raft's goroutine. A tick only while there are other voters would change how a member of three keeps time; it is a design question, not a cheap fix.
- **The run clock, every 100 ms** (`internal/runclock`). It reads the monotonic clock to count the time the process was paused, against a threshold of a second, so that a wait on it does not count time a machine slept. A slower tick would make each pause counted up to a tick late.

Once a second or slower: the token watch, 1 s (`internal/api/nodes.go`); the read of the store backup's record, 1 s (`internal/evidence/backups.go`, from `cmd/nextgen/server.go`); records and certificates, 2 s each; each node's session ping, 5 s; the secrets controller's sweep, 10 s by its comment, schedule not traced; the secret provider asked about each secret, every 10 minutes; the audit, every hour.

Only during an operation, not at rest: the logs follow, 500 ms while a follow is open; the change feed's retry, 1 s after an error; a log snapshot's wait for the durable commit, 10 ms; admission's wait for the member to apply, 10 ms; the controllers' wait to come to rest, 10 and 20 ms; the clean stop's wait for readers, 5 ms; the wait to be leader at open, 100 ms; the authoring watchdog, 1 ms, which runs in the child process that evaluates a `.ts` declaration, and only while it runs.

In the agent, at rest, all listed and none changed. They are not the same kind as the checkpointer: each compares or reads something no event announces today.

- **The session loop, every 50 ms** (`internal/agent/agent/agent.go`): it marshals the inventory, the volumes, the gateway's reports and the backups' to compare them with what it last reported.
- **The gateway push, every 500 ms** (`internal/agent/agent/gateway.go`): it builds the gateway's snapshot and asks for the rules to be rebuilt each time. The rebuild calls `netns.OwnIPv4`, which runs `ip -4 -o addr show`, from two places (the outbound rules and what instances may reach outside); on the machine the agent started 40 programs in 10 s, and a trace of 3 s showed each was `ip`. The agent's children took 0.47% of one core, more than half as much as the agent itself.
- **Each instance's watch, every 200 ms** (`internal/agent/agent/exe.go`): it reads the cgroup's `memory.events` and `memory.stat`; within it, a probe dial each second, the supervisor's liveness each second, a save each 5 s, and a read of the listening ports each 5 s until ready.
- The path's handshakes, 5 s; the token resolve, 30 s. The gateway process: a retry sweep each 5 s; 0 CPU at rest.

### Fix round

- **The finding:** the store's checkpointer polled every 1 ms, about 5% of one core at rest.
- **What changed:** `internal/store/member/checkpoint.go`: `wakeCheckpointer`, called last by `checkpointAfterCommit`; the loop waits on the wake, its timer or the stop; the step's body moved, unchanged, into `checkpointStep`; `DefaultCheckpoints.Poll` is one second. `internal/store/member/member.go`: the channel and a counter of wake-ups, outside the rebuild and Close paths. `internal/store/store.go`: the default policy's comment only.
- **The check:** `nice -n 19 go test -p 2 -count=1 -run Checkpointer -v ./internal/store/member/`. `TestCheckpointerKeepsUpWithCommits` commits two entries of 640 KiB, eight times, and asks that after each pair the uncopied frames fall below a step within 300 ms, a third of the fallback and of the floor, and that the log never passes four steps. It logged `background steps 8, database syncs 8, log peak 331 frames (step 256), restarts 7, wake-ups 18` (restarts: the log rewound to its start). `TestCheckpointerRests` commits one small entry, asks that it be copied within the floor and a second with no commit after it, and then that the checkpointer wake at most 6 times in 2 s at rest: 1 to 2 in the runs.

### The break

The wake on commit taken out (the `defer m.wakeCheckpointer()` line commented out), the fallback of one second left: `TestCheckpointerKeepsUpWithCommits` failed, `round 1: 331 frames uncopied 300ms after the commits, against a step of 256; background steps so far 0`. Restored, it passes.

### Results, with the commands

On the laptop, from `experiments/first-build`, `NEXTGEN` unset:

- `gofmt -l cmd internal`: nothing.
- `nice -n 19 go test -p 2 -count=1 ./internal/store/...`: `ok` for the member, 4.4 s, its clean-stop tests (`stop_test.go`) among them; the other packages have no test files.
- `nextgen debug seed --check`: `ok sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`. `nextgen debug protocol --check`: `ok sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92`. The same for the base build.

The timed scripts, one run each under the laptop's timing lock, the base commit's three store files first, then this tree's:

| script | base | this change |
|---|---|---|
| `scripts/stage1.sh` | `PASS`, 54 s; step 10's runaway writers committed 617, 621, 465 and 463 in their four loads of 6 s; the second tenant's apply took 14.7, 21.3, 19.2 and 20.2 ms | `PASS`, 54 s; 613, 619, 468 and 463; 16.3, 15.9, 29.3 and 19.0 ms, each under its bound |
| `scripts/stage2.sh` | `PASS`, 205 s | `PASS`, 205 s; its timed lines the same, a takeover 3.1 s after the first agent died and a placement after 500 ms |
| `scripts/write-budgets.sh` | `PASS`, 271 s | `PASS`, 271 s |
| `scripts/controllers.sh` | not run | `PASS`, 236 s |
| `scripts/precheck.sh scripts/stage1a.sh` | not run | `PRECHECK PASS (logs removed)`, 143 s: stage1 53 s, stage1-symlink 52 s, stage1a 35 s |

The probe of `write-budgets.sh` step 2 (an update every 500 ms, a get and a list every 200 ms, for 90 s, in a quiet tenant beside a churning one) was slower at the median with this change. To tell it from noise, step 2 alone (`STEPS=2`) was run again, the two builds in turn, and once with this change's fallback set to 1 ms. Medians of apply, get and list, in ms:

| build | runs | apply | get | list |
|---|---|---|---|---|
| base | 3 | 14.6, 16.7, 15.8 | 1.6, 1.8, 1.6 | 2.1, 2.6, 2.3 |
| this change | 4 | 16.8, 17.3, 17.0, 15.8 | 1.9, 2.3, 2.3, 2.1 | 2.7, 2.9, 2.9, 2.7 |
| this change, fallback 1 ms | 1 | 14.6 | 1.3 | 2.0 |

The p99s overlap: apply 26.9, 26.0 and 29.0 ms before, 39.2, 24.0, 29.4 and 27.3 after. Gets and lists never wake the checkpointer, and with the fallback at 1 ms the medians come back, so the cost is not the wake on commit: it is that the process is no longer woken every millisecond, and a request that arrives while every thread is parked waits for one to wake. That reading of the Go runtime and the laptop's idle states is inference; it was not traced. It is about half a millisecond on a get or a list and a millisecond on an apply, under light load, and was not measured on a machine.

### Differences from the brief, and why

- **The base bundle was built from this worktree with the three changed files set back to the base commit**, not from the release 12 checkout the brief named. `scripts/first/bundle.sh` in that checkout would have written the sandbox runtime's archive into it, and that checkout is not to be changed. The store's code there is the same as the base commit's: `checkpoint.go` and `member.go` are byte for byte the same. The bundle said `commit 6ec9455850c3`, with no local change.
- **`internal/store/store.go`** was edited outside the files held, for its comment on the default policy only.
- **"Nothing a script times gets slower" holds for every bound and wall time, not for the probe's medians**, which are printed, not checked: about half a millisecond slower on a get or a list and a millisecond on an apply (above). The change is kept, for the owner to overturn.

### New: for the owner to overturn

- **Code.** `Poll` keeps its name and now means the fallback, at one second; it has no flag, as before.
- **Code.** The wake is sent last in `checkpointAfterCommit`, after the apply loop's own restart or backstop, so a background step does not race the apply loop's for the lock on the same commit.
- **Code.** After a step that leaves a step's worth uncopied (a reader holding the log), the next try waits for the next commit, the floor or the fallback. Before, the poll tried again a millisecond later, each try a checkpoint and an fsync.
- **Design.** A server under light load answers about half a millisecond later at the median than when the poll kept it awake. A timer kept at a millisecond is what cost the 5% of a core, so the change keeps the cost and does not add a warm-up timer.
- **Design.** The Raft tick and the run clock stay at 100 ms.
- **Design.** The agent's polls of 50, 200 and 500 ms, and the two runs of `ip` each 500 ms, are listed, not changed.

### Not verified

- One run of each on one machine size and the laptop; the figures at rest are of one page workload, not of the application with Postgres.
- Steady writes on the machine; the write rate and the probe's latency there were not timed, only on the laptop.
- The cause of the probe's slower medians, read as the process sleeping between requests; one run with a 1 ms fallback supports it, and nothing traced it.
- A write that is not the apply loop's (a snapshot installed from a leader, the rebuild): it is copied by the floor or the fallback, within about a second, as the old poll's floor did, by reading; not driven.
- A member of three: the wake is per member and the code is the same, but no member of three was run.
- Whether the remaining server calls (about 110 epoll waits a second) are only the two 100 ms timers and the Go runtime's own: not traced call by call.

### For the rewrite

Nothing in the control plane polls. Each loop names what wakes it: a commit, a change in the feed, a message from a node, a due time it computed, or a stop; a timer is either a due time the loop set from its own state or a named fallback measured in seconds, and a loop that wakes with nothing to do is a defect to find with `strace -c` at rest. The checkpointer showed the cost: a read every millisecond that almost never found work took 5% of a core on a 2-CPU machine, more than every other process of the install together. The same test fits the node: the agent's session loop and gateway push compare state that changes only on events the agent already sees, and its rules rebuild runs a program twice a second to learn addresses that change rarely.

## Build log: the third walk, by a fresh agent

Walked on `6de154c`, release 13, once, on two clean test machines made for it, of the second walk's shapes. The walker was a fresh agent with no terminal, given the work folder that `scripts/oneapp/walk.sh` prepares and nothing else, with the second walk's brief word for word. The supervisor prepared the machines, started the walker, ran the check and the score, and deleted the machines.

**The check: 9 of 9 tasks done.** No hint asked. No `stuck.txt`. The leak scan found no secret's value.

| Task | Done | Commands | Files | Copied | Retries | Guesses | Looks | Hints | Concepts | Details | Manual | Minutes | Thinking |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| 1 | done | 3 | 1 | 0 | 0 | 3 | 0 | 0 | 5 | 0 | 0 | 0.4 | 0.1 |
| 2 | done | 7 | 1 | 0 | 0 | 7 | 0 | 0 | 7 | 1 | 0 | 1.7 | 0.3 |
| 3 | done | 6 | 1 | 1 | 0 | 3 | 1 | 0 | 4 | 0 | 3 | 0.6 | 1.2 |
| 4 | done | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 0 | 1.4 | 0.4 |
| 5 | done | 2 | 1 | 0 | 1 | 1 | 0 | 0 | 0 | 0 | 0 | 0.3 | 0.1 |
| 6 | done | 3 | 0 | 0 | 0 | 2 | 1 | 0 | 2 | 0 | 0 | 0.4 | 0.1 |
| 7 | done | 3 | 0 | 0 | 0 | 2 | 0 | 0 | 0 | 0 | 0 | 0.1 | 0.7 |
| 8 | done | 6 | 0 | 0 | 1 | 4 | 0 | 0 | 1 | 0 | 0 | 0.4 | 0.3 |
| 9 | done | 6 | 0 | 2 | 0 | 6 | 0 | 0 | 1 | 1 | 0 | 2.4 | 1.0 |
| total | 9 of 9 | 36 | 4 | 3 | 2 | 28 | 2 | 0 | 20 | 2 | 3 | 7.7 | 4.1 |

The walker's whole run took about 13 minutes, as the second walk's did.

**Beside the second walk (the total row; third, then second):** commands 36 and 36; files 4 and 4; copied 3 and 4; retries 2 and 0; guesses 28 and 30; looks 2 and 5; hints 0 and 0; concepts 20 and 22; implementation details 2 and 2; manual 3 and 4; minutes 7.7 and 6.8; thinking 4.1 and 4.6. The counts are close. One walk each, by one kind of walker: a difference of two or three in a count is within what a second walker would move.

**What moved, and why.**

- **Task 5, a change seen before it is made:** 2 commands where the second walk took 5, and no look at the usage text. `apply --plan` printed `env: VIKUNJA_SERVICE_ENABLEREGISTRATION: "true" -> "false"` and that the server starts again. The concepts `plan`, `env` and `explain` were not needed.
- **The backup period:** the walker declared none. The second walk's reader added `backup_every: "10m"` by its own choice; with the default of an hour and 336 kept, this one left it. The concept `backup_every` was not needed.
- **Task 9, the restore:** both volumes came back from one backup set, and the plan said one instant. The walker wrote what did not come back from the restore's own list: the writes after the backup's time, the declarations, the secrets' versions, the copies set aside, the store's own backup.

**What did not move.**

- **The same two implementation details:** `systemctl start nextgen-backup.service` for the store's backup in task 2, which `backup target set` itself prints, and `vgs` once in task 9. `nextgen backup now --store` was on the page and not yet shown on a machine.
- **Task 8, the removed call, was not diagnosed.** The harness breaks two things: the server's image is put to a digest that does not exist, and its call to the database is removed. R0101 opened for the image and stayed open; R0119 replaces only a start or an exit failure, so nothing named the removed call. The walker found it as the second walk's did, with `changesets` and `diff`, and repaired both by applying its own declaration. A removed call is diagnosed when it is the only fault; with an image that cannot be pulled it is not.

**What cost the walker most, in its words.**

- **Words not explained:** backup set, used by `backup list` and `volume restore` before the page explains it; W0302; held (recovering), hold and lift, and R0113 beyond "do not lift by hand"; set aside and the `ngv-aside-` names; "an index" in `view workload` for an image's index, a second sense beside the store's index that the page defines; "session 1.2.2" and "report N" in `view workload`.
- **The pages named the bundle of release 12;** the bundle given was release 13's. The name changed, everything worked.
- **`apply --plan` ends with no line saying nothing was written,** where `secret generate --plan` and `volume restore --plan` have one.
- **The application's own account** needs a password typed into the browser; the pages give no other way.

**Done at this merge, by the supervisor:** the first page names the bundle of release 13; the application page explains a backup set where section 4 first meets one.

**Listed, not done:** `backup target set`'s own last lines still name `systemctl`; R0119 behind R0101; the words above other than backup set; a closing line for `apply --plan`.
