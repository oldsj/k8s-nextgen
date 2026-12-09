# Home trial: from the first build to a class 3 app beside the existing cluster

This plan takes the first build from stage 4 to a real household web app on one trial machine, beside the existing cluster. The app has a Postgres database and signs users in. The owner set this target: workload class 3 below.

The home cluster's details stay private and appear here only as classes. The machines are the laptop, the Hyper-V host and **the trial VM**. The existing cluster is **production**. Its gateway already proxies to machines outside it; this plan calls it **the front**.

The scripts stay the tests. Each decision is recommended, not decided, and the slices assume the recommendation.

The workload classes, from the owner's cluster:
1. Static or near-static family pages, with no state.
2. Stateless proxies to things outside the cluster.
3. Web apps with Postgres, which sign users in through an OIDC provider that runs in production.
4. Media servers and downloaders on NFS. Some need a GPU.
5. UDP and raw-TCP game servers. Each has a world on a block volume and wakes when a player joins.
6. Platform pieces: a registry, build caches, CI runners, image builds and an agent runtime.
7. Home automation, which needs an address of its own on a second network. Its radios are reached over the network.

## What home use needs that stage 4 lacks

Ranked by how soon a real household service hits it.

| # | Need | Level | What the design says | The smallest version here | What it cuts | Stopgap? |
|---|---|---|---|---|---|---|
| 1 | A way in from the LAN, with TLS | 1 | Routes are objects. The built-in gateway is a Go proxy with ACME (ADRs 0025, 0026) | A `route` kind with `front: external`. The agent publishes a TCP port to the front. The front keeps the names and TLS | Its own TLS, names, sign-in and wake | The kind stays. `external` is for the trial only |
| 2 | Restart after a reboot | 1 | Agent self-upgrade and systemd scopes come before the first release | Two units with `KillMode=process`. A new boot ID drops every execution and places new ones | Transient scopes | Yes, `KillMode` |
| 3 | Logs | 1 | Collection without agents, a recent window, OpenTelemetry export | The supervisor rotates the log at a cap. Root reads it on the node | Reading through the API, and export | Yes |
| 4 | IPv4-only listeners | 1 | ADR 0023 option A: refused, with a diagnosis | Choose images that listen on `::` | Software that cannot | No: it is the ADR |
| 5 | Data on the node | 2 | Three classes. Pinned is a thick LV (ADR 0006) | A `volume` kind whose only class is `pinned`: a thick LV, mounted on the node and passed into the sandbox | Portable, Shared and snapshots | No |
| 6 | Restart after a power cut | 2 | The store rebuilds after an unclean stop | Volumes are mounted before anything starts. A hard power-off is tested | Nothing | No |
| 7 | Secrets | 2 | The store never holds a value. A provider holds it, under a root key sealed to each machine. Delivery is by files in memory | A `secret` kind, a file provider encrypted with a root key, files on tmpfs, and the node protocol over loopback | Sealing, rotation and issued credentials | The key file |
| 8 | Outbound, and names | 2 | Declared per workload, behind node SNAT, filtered by name. Undeclared names do not resolve | An `outside` field, forwarding for the pool, masquerade, allow sets, and a resolver for declared names only | UDP and IPv6 egress | No |
| 9 | Backups | 2 | Three outputs, an external target, a restore that has been shown to work | Dumps from a workload, and copies of the control plane made by a host timer. Both are rehearsed | Incremental backup past the kept log, and in-place restore | The timer and the loop |
| 10 | Upgrade without a wipe | 2 | Expand, finalize, contract (ADR 0020) | Freeze format 2, allow only compatible seed changes, and finalize at start | Contract, several members, mixed releases | No: ADR 0020 with one member |
| 11 | Pulls from a private registry | 2, if needed | Credentials are secrets | `skopeo --authfile`, written from a secret into memory | Nothing | No |
| 12 | Config files | Later | Files are part of the workload | Pick apps that take settings from the environment or from secret files | All config files | Deferred |
| 13 | More than one instance or node | Never, in this plan | Replicas, the mesh, several members | One VM holds the control plane and the agent | Everything | Not applicable |

## The front: does "production's gateway plus a published port" hold?

**It holds for classes 1, 2 and 3.** They are HTTP apps. The front already terminates TLS, owns the names and proxies to machines outside production. Point a route on the front at a port published on the trial VM. The trial then needs no gateway, names or TLS of its own. Production stays the fallback, and reverting is one commit in its repository.

**What it costs.**
- It departs from ADR 0026 and from the design's gateway. This cluster does not drive the front, so the plan cannot say what the front loses for each route. The trial's side is a cut-down built-in class: it forwards TCP, with no TLS, no sign-in and no wake.
- Sign-in happens in the app, through its own OIDC client. `who` can only be `public`, because this cluster checks no one.
- Production carries a route to the trial. When the trial is down, the front shows errors until the route is reverted.
- The hop from the front to the trial is plain HTTP. The front already sees every request in clear, so this exposes only the network path between the two.
- Class 5 cannot use it. UDP, and a port forwarded from the internet, do not pass through an HTTP gateway.

**What the node needs on the network.**
- One static IPv4 address on a VLAN of its own. It needs no IPv6 on the LAN and announces no addresses.
- The published port is a Go TCP forwarder in the agent. It listens on that address and dials the instance's IPv6 address. DNAT is not used: nftables cannot translate IPv4 to IPv6, and DNAT to the node-local IPv4 would need listeners that accept IPv4.
- An nft input rule lets only the front's source prefixes reach each published port. Those are the addresses the front's traffic leaves with. That is usually production's node addresses after SNAT, not the front's load-balancer address. Check which before writing the rule.
- The router's rules repeat the input rule, because the trial's own rules are what is under test.
- At first, routes go only on the front's gateway for the home LAN, never on the public tunnel.

## Level 0: stage 4 on the trial VM

**What runs: nothing a household can use.**
- No way in from the LAN, no way out, and no names.
- No data that survives.
- An IPv4-only listener is never ready.
- Nothing restarts after a reboot.
- The next release wipes the store.

**What it proves.** Stage 4's runtime works on the trial's hypervisor and architecture, and the trial cannot reach production.

**Demonstration.** On the trial VM, `scripts/stage4.sh` passes, then `scripts/home-fence.sh` passes. The fence script also prints fsync p50 and p99 on the store's disk.

**Slices: 2.** Gates:
- stage 4 passes on the laptop;
- decision 1 is made, and the trial VM exists;
- the router has rules for the trial's VLAN, as described under Safety. Only the owner can configure these.

## Level 1: a static page through the front

**What runs:** class 1. A page in an image that listens on `::` is reached from the LAN at a name production already serves. It survives a reboot of the trial VM.

**Demonstration: `scripts/home1.sh`.** It runs from the laptop over ssh, or in place on the trial VM.
- **Step 0. Checks.**
  - The trial is named in `experiments/local.env`.
  - `stage4-vm.sh check` and the fence script pass.
  - The units are installed.
  - It refuses to run on a VM marked live.
- **Step 1. Apply.** `examples/home1/` holds the page and its route.
  - `plan` shows the route as public, private and `front: external`, and lists what it lacks: TLS on the hop, sign-in and wake.
  - The page becomes ready.
- **Step 2. Through the front.** The script fetches the URL named in `local.env` and finds the page's marker. With no URL set, this check prints SKIP.
- **Step 3. Refusal.** From the node's own address, the published port is refused, because that address is not in `from`.
- **Step 4. Agent restart.** The page serves again once the agent adopts its execution. The script prints the gap at the published port.
- **Step 5. Reboot.** The VM reboots.
  - The old execution ends as dropped, and a new one becomes ready.
  - The page is back through the front.
  - The script prints the time from boot to ready.
- **Step 6. Log cap.** A workload writes logs fast, and its log stays under the cap.
- **End. Removal.** The route is deleted. The listener closes and its input set empties.

**Slices: 4.** Gates:
- level 0 passes;
- decision 2 is made;
- the owner adds one route on the front, in production's repository, plus a router rule from the front's sources to the published port;
- the trial VM can pull the page's image without credentials.

## Level 2: a class 3 app

**What runs:**
- one class 3 app;
- its Postgres;
- a nightly dump that leaves the machine;
- a weekly restore test.

Classes 1 and 2 also run. Class 2 arrives at step C4.

**Postgres runs as an ordinary workload first.** The design's serverless Postgres needs several things:
- Portable volumes with one copy, which bring snapshot, clone, move and epochs;
- scale to zero;
- the wake hold.

That is the build plan's next phase, not a trial step. The honest first step is Postgres as one `service` on a Pinned volume. Pinned is a permanent class, so this is not throwaway work. Moving to serverless Postgres later takes one dump and one restore.

**The steps, in order. 12 slices.**

**C1. A Pinned volume.** 2 slices. B does the kind, mounts, placement and protocol. A does LVM, the mount, passing the volume in, and adoption.
- A seed kind `volume`. Its only class is `pinned`. It has a size, and a node that is fixed at first placement.
- A workload field `mounts`: records of a volume and a path. Postgres's data directory goes in a subdirectory, because ext4's `lost+found` stops `initdb`.
- The agent makes a thick LV in a volume group kept for this, on its own virtual disk.
  - It formats an LV only if the LV has no filesystem signature.
  - It mounts the LV on the node before the instance starts, and binds it into the sandbox.
  - Deleting a volume renames its LV for a later purge. Nothing else removes an LV.
- **Gate: a measurement.** A commit counter runs inside the sandbox, and the hypervisor powers the VM off hard. Not one acknowledged commit may be lost. If one is, stop: the virtual disk's cache lies.

**C2. Restart after a power cut.** 1 slice, A.
- At boot the server starts first. The agent follows and mounts volumes before it starts anything.
- The store rebuilds after the unclean stop. Postgres recovers from its own WAL.
- The script cuts power from inside the VM with the kernel's immediate-reboot trigger, which skips sync and unmount. The owner repeats the cut once from the hypervisor, which also drops its cache.
- **Gate:** no acknowledged write is lost, in the store or in Postgres.

**C3. Secrets.** 2 slices. B does the kind, the provider and the CLI. A does delivery and the pull auth file.
- A seed kind `secret` records versions and who changed them, never a value.
  - The default provider is a file on the trial VM, encrypted with a root key that sits in a separate root-only file.
  - `nextgen secret set NAME` reads the value from stdin.
- A workload field takes records of a secret, a pinned version and a path.
  - The agent fetches values over loopback and writes them to read-only files in memory.
  - An environment variable is allowed, and the plan flags it.
- **Gate:** a marker value appears nowhere in the store, in `log read`, in the agent's state directory or in any script log.

**C4. Outbound and names.** 2 slices. B does the field and the protocol. A does the rules and the resolver.
- A workload field `outside`: records of a destination and a port.
  - A destination is a name, an IPv4 prefix or `internet`.
  - `internet` means public addresses only. Private ranges must be named.
- The node forwards IPv4 for the pool only. It masquerades to its own address and keeps an allow set for each instance. TCP only. The instance gets a default IPv4 route to the pool's first address.
- The agent runs a resolver on the pool's first address.
  - It answers declared names only.
  - It asks the node's resolver, and adds each answer to the instance's allow set for the answer's TTL.
  - It gives no AAAA answers: instances have no IPv6 egress (ADR 0023).
- The app declares the OIDC provider's name on port 443. On the LAN that name resolves to the front, so sign-in reaches production through the front.
- **Gate:** the fence script, run inside an instance that declares `internet`, still reaches nothing in production.

**C5. Backups and the restore test.** 2 slices, both B: one for Postgres, one for the control plane.
- **A dump workload.**
  - It is a `service` that loops. Each night it runs `pg_dump` to the owner's off-machine target, keeps a few dumps, and pings the owner's alerting.
  - Looping stands in for scheduled jobs.
- **A restore-test workload, weekly.**
  - It fetches the newest dump, restores it into a scratch Postgres, checks it, and reports.
  - A failed or missing report raises an alert.
- **The control plane.**
  - A host timer copies the newest snapshot, the sealed log segments, the token file, the node keys and the provider file to the same target.
  - The root key is kept apart, in the owner's password manager.
- **`nextgen volume replace NAME --empty`.** The owner uses it to acknowledge, explicitly, that a Pinned volume's data is gone, so it can be rebuilt on a new machine.
- **Gate:** the restore drill, described below, passes once end to end.

**C6. Upgrade without a wipe.** 2 slices. B does 3a's compatible kind change and the finalize at start. A does the agent's state format and adoption across an upgrade.
- Three formats freeze for the trial store: entry format 2, the snapshot format and the agent's state format.
- A release may add seed kinds, fields with defaults, enum values and diagnoses. Nothing else.
- At start, a newer release writes the seed expansion as one entry and records the cluster version. A release with an incompatible change refuses the store, in one line.
- The agent binary is replaced while the supervisors keep running, so Postgres does not restart.
- This step comes after every seed change this plan makes.
- **Gate:**
  - 3a's compatible kind change has landed;
  - the owner has decided to freeze;
  - an upgrade from release N to N+1 that adds a field runs while Postgres serves, and history stays intact.

**C7. The app, and the move.** 1 slice, B: `scripts/home3.sh` and `examples/home3/`.
- The app is one `service`.
  - It listens on `::` and calls Postgres.
  - It declares the OIDC provider in `outside`.
  - It gets its secrets as files.
  - It uses a new OIDC client, registered only for the trial's name.
- Its route goes on the front's gateway for the home LAN, at a new name. The existing deployment keeps its own name.
- **Gate:** every check in the next section.

**Decisions inside level 2:** numbers 4 to 9.

## Running a household database on one node with one copy

**What the owner accepts.**
- **Losing up to a day.** If the disk, the VM or the host is lost, every write since the last dump is lost. With nightly dumps that is up to a day. Continuous WAL archiving would cut it to minutes (decision 6).
- **No second copy.** If the filesystem or Postgres is corrupted, there is nothing to fail over to. The restore test is the only proof that the dumps work.
- **Downtime at every reboot.** Updates on the Hyper-V host, trial upgrades and power cuts each take the app down. It stays down until the VM boots, the store rebuilds and Postgres recovers.
- **New code holds the data.** The agent names, formats and mounts LVs, and a bug there can lose a volume. C1's guards narrow that risk, and the dumps cover it.
- **A disk that lies.** If the virtual disk acknowledges a flush it never made, Postgres loses commits silently. C1's gate catches this once. A later change to the host's settings can bring it back.
- **Two clusters must be up.** The app needs both the trial and production's front and OIDC provider. The trial adds failure modes and removes none.

**Before a household app moves:**
- **The restore drill.**
  - On a fresh VM: restore the control plane from its copy, enrol the node anew, replace the volume empty, and restore Postgres from last night's dump.
  - The drill ends with the app signing a user in.
  - Time it, and write the time down.
- **The weekly restore test** has passed four times in a row.
- **The power-off gates** of C1 and C2 have passed on the trial's real host.
- **The old deployment keeps running,** with its database and its backups.
  - The move back has been rehearsed once: revert the route, then restore the trial's dump into the old database.
- **Monitoring.** Production probes the app through the front, and alerts on a dump older than a day.
- **The trial VM is marked live.** Destructive scripts refuse to run on it, and unattended agents may not touch it.
- **The first app is one whose lost day of writes the household can tolerate.**

**What never moves while there is one control-plane member and no replicated storage:**
- databases the household cannot lose a day of, including those that run two instances today;
- the OIDC provider, the registry, the secret operator's source, DNS, and anything else production needs to start or recover;
- backup targets. Backups leave the trial VM, and never land on the production NAS disk;
- anything that must stay up while the trial reboots.

## How much of the home cluster each level can ever take

| Class | Level | What it needs that this plan does not give |
|---|---|---|
| 1. Static pages | 1 | Nothing. |
| 2. Stateless proxies | 2, from C4 | Nothing, as long as it is TCP. |
| 3. Postgres apps with sign-in | 2 | Only one instance, with a lost day accepted. Two Postgres instances on two machines need a second node, and either Pinned volumes on each with Postgres's own replication, or replicated storage. |
| 4. Media on NFS, GPU | None | Shared volumes (ADR 0006), gated by an experiment on hard links over NFS under gVisor. An NVIDIA device in the Sandbox class, gated by an experiment on a consumer card. An exit (ADR 0023) for the download client. A second node. |
| 5. Game servers | None | UDP ports: `protocol` is `tcp` only. Routes that name a range of ports (ADR 0025), on a gateway that is not an HTTP one. A block volume. Scale to zero, and a hold for a first UDP datagram, which is open. |
| 6. Platform pieces | None | The registry could run at level 2 but must not move. Image builds need privileges that a sandbox does not give. The agent runtime needs the MicroVM class. |
| 7. Home automation | None | An attached network (ADR 0023), which is decided and not built. No isolation class has shown the extra interface yet. |

Far away, across the classes:
- **The VPN that a download client sends everything through.** It becomes an exit (ADR 0023), which is decided and not built. The exit needs a tunnel device, which is unproven inside the sandbox; otherwise it waits for the MicroVM class.
- **iSCSI and NFS.** Both are external volume providers, and under ADR 0006 each must implement a class fully. There is no built-in Shared provider. An iSCSI provider would need Portable's snapshot, clone, move and fencing.
- **The Postgres operator.** It never runs here: the platform's own controllers replace operators. Its two instances on separate machines need two nodes, with Pinned volumes on each.
- **Scale to zero.** HTTP apps that wake on a request and game worlds that sleep both come with serverless Postgres, after the first build. Until then trial apps are always on, and hold their memory all the time.
- **Mixed architectures, sleeping nodes and the small boards.** They need more nodes and the Intermittent node lifecycle (ADR 0014).

At most, this plan takes classes 1 and 2 and the least critical class 3 apps.

## Order against stages 3a, 3b and 5

- **Levels 0 and 1** follow stage 4 and need nothing from stage 3. Stores stay disposable. After each release, `home1.sh` applies `examples/home1/` again to a fresh store. That is the stopgap upgrade.
- **C1 to C5** need nothing from stage 3. They change the seed, before the freeze.
- **C6** needs one part of 3a: the compatible kind change, which applies a new kind revision without rewriting objects. Pull that part forward. The rest of 3a, and all of 3b, can follow.
- **Before the freeze,** check 3a, 3b and stage 5 for anything that changes the entry format or the snapshot format, or changes the seed incompatibly. Land it first, or accept a later export and import, which loses history.
- **Stage 5,** TypeScript authoring, is not needed. The declarations are files in a repository, applied by a script. Stage 5 would later let diagnoses point at source lines.
- **The sequence:**
  1. stage 4;
  2. level 0;
  3. level 1;
  4. C1 to C5, beside 3a;
  5. 3a's compatible kind change;
  6. C6;
  7. C7.

## Safety beside production

**Where.**
- Not on the NAS, and not on the machine that holds production's control plane or its storage. The research note measured what neighbours on that disk do to sync.
- Not on a machine that sleeps or powers off on demand, and not on the laptop.
- The store and the volume group get separate virtual disks, and neither sits on the NAS.

**Network.** The trial gets its own VLAN behind the router, with default drop.
- **In:** from the front's source prefixes to the published ports; from the admin zone to ssh.
- **Out:**
  - the internet;
  - the front's LAN address on 443, for sign-in;
  - the registry it pulls from;
  - the backup target;
  - the router's resolver;
  - time.
- **Never:**
  - production's API or its nodes;
  - the NAS, for block, file or admin;
  - the router's admin;
  - the family and admin zones.
- The control-plane API listens on loopback. The laptop reaches it through ssh.

**Credentials.** The trial holds none of production's: no kube credentials, no token for the password-manager operator, no NAS login. Its OIDC client is new and belongs to it alone.

**Removal, in order.**
1. Revert the front's route in production's repository.
2. Take a last dump to the backup target.
3. Run `nextgen route delete`, then `token remove --node N` and `nextgen node remove N`.
4. Stop the units, then delete the VM and its virtual disks.
5. Remove:
   - the router rules;
   - the trial's DHCP and DNS entries;
   - its OIDC client;
   - its line in BUILD-RULES.

Then check that the front serves the old backend and that the trial's address answers nothing.

**Checks before anything household-facing points at the trial:**
- the level's script passes twice in a row on the trial VM;
- the fence script passes from the VM, and from level 2 on, also from inside an instance;
- the reboot and power-off steps pass;
- during the trial's power cut and its backup, production shows no change in its control plane's sync p99, and the production worker on the Hyper-V host is unaffected;
- reverting the front's route has been done once and timed;
- BUILD-RULES and OVERNIGHT name the trial VM and say what agents may do there.

## Decisions for the owner

### 1. Where the trial runs
- **Options.**
  - (a) A new `nextgen-` VM on the Hyper-V host, with static memory, a CPU cap and its own virtual disks on that host's local disk.
  - (b) A spare machine that is always on.
  - (c) A VM on the laptop.
- **Recommended: (a),** if the Hyper-V host never sleeps. Give it about 4 GiB and 2 vCPUs, enough for the store's 512 MB, Postgres, the app and gVisor's share of each.
- **Cost:** it shares a host with a production worker.
- **Overturning:** cheap. The move is the restore drill.

### 2. The front
- **Options.**
  - (a) Production's front, with a TCP port published by the agent.
  - (b) This project's built-in gateway, with its own names, and TLS from ACME or the cluster authority.
  - (c) Both.
- **Recommended: (a),** for both levels.
- **Cost:**
  - departures 1 and 2 below;
  - plain HTTP between the front and the trial;
  - classes 4, 5 and 7 cannot use it.
- **Overturning:** cheap. The route's `front` field gains the value `built-in`, and no data moves.

### 3. How an outside destination is declared
- **Options.**
  - (a) A new field, `outside`.
  - (b) Widen `calls` to take names and prefixes, as the design writes it.
- **Recommended: (a).** The kind system has no union types yet, and `calls` keeps its type.
- **Overturning:** a seed change. It is free before the freeze; after it, it needs a compatible change or an export.

### 4. Volumes
- **Options.**
  - (a) Pinned on a thick LV in a dedicated volume group, as its own kind.
  - (b) A directory on the root filesystem.
  - (c) Portable with one copy, on dm-thin.
- **Recommended: (a).**
  - (b) has no size limit and shares the store's disk.
  - (c) needs the full Portable class (ADR 0006).
- **Overturning:** one dump and restore for each database.

### 5. Postgres
- **Options.**
  - (a) An ordinary service on Pinned.
  - (b) Serverless Postgres.
- **Recommended: (a).**
- **Cost:** no fork, no move and no scale to zero. Backups are dumps.
- **Overturning:** one dump and restore for each database, once (b) exists.

### 6. Backups
- **Options.**
  - (a) Nightly dumps and a weekly restore test, as production does now.
  - (b) (a), plus continuous WAL archiving.
- **Recommended: (a) first,** and (b) before any app whose day of writes matters.
- **Overturning:** cheap. (b) is one added workload.

### 7. Secrets
- **Options.**
  - (a) The default provider, with its root key in a root-only file and a copy in the owner's password manager.
  - (b) The same provider, with the key sealed to the VM's virtual TPM.
  - (c) An external provider that reads the password manager.
- **Recommended: (a).** It is a stopgap for sealing.
- **Overturning:** the values are entered again into the new provider. References stay.

### 8. When the store stops being disposable
- **Options.**
  - (a) Freeze format 2 for the trial store, allow only compatible seed changes, and finalize at start (C6).
  - (b) Pin one release for the life of the trial.
  - (c) At each release, export the declarations and import them into a fresh store.
- **Recommended: (a).**
  - (b) blocks every fix.
  - (c) loses history. A volume declared again could also bring up an empty LV under a live name.
- **Cost:** a release that needs an incompatible change must first ship an export and an import.
- **Overturning:** expensive once a household app depends on it.

### 9. Scheduled work
- **Options.**
  - (a) Looping services.
  - (b) A scheduled-job lifecycle.
- **Recommended: (a),** as a stopgap.
- **Overturning:** cheap. Only the two backup workloads change.

### Also assumed, for the owner to overturn
- One VM holds both the control plane and the agent. The node protocol stays on loopback, so it carries secrets without TLS.
- Only the root tenant is used.
- The trial VM is amd64.
- There are no config files. The first app is configured through the environment and secret files.
- Logs are read on the node, as root.

### Departures from the ADRs and the build plan
None of these is hidden in a slice. When the trial starts, each one is either written into its ADR or reverted.
1. **ADR 0026, ADR 0023 and the design's gateway.**
   - This cluster does not drive the front. `front: external` is outside ADR 0026's closed set of classes.
   - The trial's built-in side forwards TCP only, with no TLS, sign-in or wake. That breaks "fully or not at all".
   - The listener faces the LAN, from the node.
2. **ADR 0025.**
   - `who` takes only `public` and `where` only `private`, and a route must state both.
   - Users sign in through the app's own OIDC client, not at the gateway.
3. **The design's secrets.** The root key is a file, not sealed to each machine.
4. **ADR 0020.** With one member, finalize happens at start, inside the release, rather than as a separate step.
5. **The build plan.** The trial's store stops being disposable before v0.1.0.
6. **Stage 4's "Not in this stage".** `KillMode=process` stands in for transient scopes, and looping services stand in for scheduled jobs.

## Slices for levels 0 and 1

Two implementers work after stage 4.
- **A** owns `internal/agent/**`, `cmd/nextgen/{agent,supervise}*.go`, `scripts/stage4-vm.sh` and `scripts/home-trial/`. A also owns `scripts/stage4.sh` during slice 1.
- **B** owns everything else.
- **Order.**
  - Slices 1 and 2 run at once.
  - Then slices 3 and 5 run at once.
  - Slice 4 follows slice 3's schema.
  - Slice 6 runs beside slice 4.

### Slice 1 (A): stage 4 on any Linux VM
- **Files:** `scripts/stage4-vm.sh`, `scripts/stage4.sh`.
- `stage4-vm.sh install` installs the requirements inside any Linux VM, as root.
- When `STAGE4_SSH` in `local.env` names a host, `stage4.sh` copies the Linux binary there and runs over ssh.
- **Done when:** `STAGE4_SSH=<the trial> scripts/stage4.sh` passes on the trial VM.

### Slice 2 (B): the fence
- **Files:** `scripts/home-fence.sh`. Its header documents its keys in the uncommitted `local.env`.
- It reads two lists from `local.env`: targets that must be refused, and targets that must answer. It runs as root on the trial VM.
- It prints each target as REFUSED or OPEN, then the fsync p50 and p99 on the store's disk.
- With `--netns`, it runs inside an instance's network namespace, which level 2 uses.
- **Done when:** `scripts/home-fence.sh` exits 0 on the trial VM, and exits 1 when the router's resolver is added to the list of targets that must be refused.

### Slice 3 (B): the route kind, and protocol 3
- **Files:** `internal/kinds/seed.go`, `internal/derive/derive.go`, `internal/controllers/diagnoses.go`, `internal/nodeproto/schema.go`, `internal/fakenode/`, `scripts/stage2.sh`.
- A seed kind `route`, with these fields:
  - `to`, a workload, and `port`;
  - `listen`, the port on the node;
  - `front`, whose only value is `external`;
  - `who`, whose only value is `public`;
  - `where`, whose only value is `private`;
  - `from`, records of a prefix.

  `who`, `where` and a non-empty `from` are required.
- Diagnoses:
  - a port the workload does not declare;
  - a `listen` port that another route already uses;
  - an empty `from`.
- The node's desired state gains `publish` entries. Each holds the listen port, the instance's address, the port and the prefixes.
- The protocol moves to version 3. A version mismatch is refused, in one line.
- `plan` names what the route lacks.
- **Done when:** `scripts/stage1.sh && scripts/stage2.sh` pass, with one new last step showing the fake node receiving `publish`, and each of the three diagnoses.

### Slice 4 (A): the published port
- **Files:** `internal/agent/publish/` (new), `internal/agent/netns/rules.go`, `cmd/nextgen/agent.go`.
- `nextgen agent --publish-address A` names the node's LAN address.
- For each `publish` entry, the agent listens on that address and forwards each connection to the instance's IPv6 address, with half-close.
- An nft input set, keyed by port and prefix, lets only the route's prefixes reach a published port. Everything else sent to that address is dropped.
- On restart, the agent listens again from its records before it reports.
- While an instance is not ready, new connections are refused, not held.
- **Done when:** `STEPS="1 2 3 4" scripts/home1.sh` passes on the trial VM.

### Slice 5 (A): boot, units and the log cap
- **Files:** `scripts/home-trial/nextgen-server.service`, `scripts/home-trial/nextgen-agent.service`, `scripts/home-trial/install.sh`, `internal/agent/state/boot_linux.go`, `internal/agent/sandbox/supervise.go`.
- **The units.** Both use `Restart=always`.
  - The server starts first, on loopback.
  - The agent starts after it, and retries until the server answers.
  - The agent's unit uses `KillMode=process`, so stopping the agent leaves supervisors running for adoption.
- **A new boot ID.**
  - The agent clears stale namespaces and rules.
  - It reports every old execution as dropped, with the reason `node restarted`.
  - The controller places new executions.
- **The log.** The supervisor rotates it at 4 MiB by default, and keeps one older file.
- **`install.sh`** installs the binary and the units. It writes the live marker only when asked.
- **Done when:** `STEPS="5 6" scripts/home1.sh` passes on the trial VM.

### Slice 6 (B, beside slice 4): the script
- **Files:** `scripts/home1.sh`, `examples/home1/`.
- It runs steps 0 to 6 and End, as described under Level 1, from the laptop over ssh or in place.
- It follows stage 4's SKIP rules. It never wipes a store on a VM that has the live marker.
- **Done when:** with no trial named, `scripts/home1.sh` on the laptop prints `SKIP home1:` and exits 0; with the trial named, it passes twice in a row.

## Not in this plan

- Building anything for classes 4, 5 and 7. Their decisions are in ADRs 0006, 0013, 0023 and 0025.
- A second node or a second control-plane member.
- Scale to zero, serverless Postgres, and the built-in gateway's TLS and sign-in.
- Logs through the API, config files, and IPv4-only listeners (ADR 0023 option B).
