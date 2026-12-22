# Build log: shadowb, a track of services through the harness

The aim, as in shadow0: every service of the home cluster whose image is public is run from its real image on a test machine, in the Sandbox class, with generated data and no credentials, and gets one row. This slice runs one track of the home's services through `scripts/shadow.sh` as shadow0 built it, and writes a blocked row for each service that needs a subsystem the build does not have. The service folders and the rows stay outside the repository; this log names services only by kind.

Base commit `0cfd320`, with the fix for an image named by a Docker manifest list's digest. No code, script, seed or protocol change: the harness was used as it is, and nothing under `experiments/first-build` changed but this file.

## The machine

One test machine: 2 GiB, 2 CPUs, a 30 GiB disk and an empty 16 GiB data disk, Ubuntu 24.04, a bundle of `0cfd320` built by `scripts/first/bundle.sh`. Test machines were held to 8 GiB in all that night, so the node was its own backup target.

`bash scripts/shadow.sh setup` with `SHADOW_TARGET_SSH` naming the node itself installed by the pages (`install` in 17 s, `install --data` on the empty disk, `postgresql-client`), then stopped: `backup-target.sh target up` refuses a machine that holds an install ("the target belongs on another machine; nothing was changed"). `nextgen backup target set` with an address on 127.0.0.1 refuses too, by design ("a backup kept on the cluster's own machine is lost with the machine"). The target was then made by hand the way `scripts/restore-room.sh` makes one on main: restic's rest-server 0.15.0, its tarball checked against the pinned SHA-256, on 127.0.0.1:8000 with TLS, a certificate for IP 127.0.0.1, `--append-only --private-repos` and a generated password, as a systemd unit; the secret `backup-target` set in the root tenant; and `backup_target default` applied as a changeset. `setup` run again printed "a backup target is declared already: kept" and `PASS shadow setup`.

## Results

Each service was run by

```
SHADOW_NODE_SSH=NODE SHADOW_SSH_CONFIG=CONFIG SHADOW_ROWS=ROWS bash scripts/shadow.sh DIR...
```

in six runs of one to four folders and one run of 24 blocked folders, never two at once. 38 rows were written. Taking the last row of each folder, 34 services:

- **Runs with a named change, every step: 7.** Each started, answered over HTTP straight to the instance, kept a file marker in its volume through a restart and through `backup now` and `volume restore` of its backup set, and had its memory read after 60 s idle.
- **Runs with a named change, no data: 3**, the owner's own images that are public: (a), (b) and (e); no marker, since no data path was known.
- **Blocked: 24**, with no run.
- **Fails: 0.** Four earlier rows of four of the folders above fail; each was run again after the cause was found, below.

The seven, by kind, with the memory at rest and what each needed against its image's defaults:

| Kind | Memory at rest | Seconds a, b, c, d | Named changes |
|---|---|---|---|
| A media manager for series | 91 of 512 MiB | 34, 0, 22, 24 | the application's own binary as the command, since the image's s6-overlay init refuses a `/run` owned by root and the build has no tmpfs mount; `/config` a volume; a user by number |
| A media manager for films | 110 of 512 MiB | 31, 0, 28, 19 | the same three |
| A media manager for indexers | 99 of 512 MiB | 27, 1, 24, 19 | the same three |
| A torrent client, its core | 18 of 256 MiB | 19, 0, 19, 13 | its binary as the command with `HOME` and the XDG folders at `/config`; its legal notice accepted on the command line; `/config` a volume; a user by number. Its VPN exit and UDP for peers are blocked |
| A panel for a home-automation radio, its UI | 83 of 256 MiB | 28, 0, 27, 20 | its store folder a volume; a user by number. The radio, a device, is blocked |
| A video downloader | 188 of 512 MiB | 67, 0, 56, 55 | a setting of its own that turns on IPv6 (its web UI listens on IPv4 only otherwise); two volumes, restored as one set; a user by number |
| Home automation, its core | 456 of 1024 MiB | 119, 0, 137, 124 | its Python module started directly; `/config` a volume; a user by number. Devices, mDNS and UDP discovery are blocked |

Every one of the seven is declared by the digest of the OCI index the home pins. No diagnosis opened in a passing row.

The three of the owner's images that are public: a web application, answering 307 to a visitor who has not signed in (83 MiB at rest), with its listen address changed from `0.0.0.0` to `::`; a queue in front of a model server, answering 200 on its health path (83 MiB), with a declared config file (the image has none and exits without one) that listens on `::`, names an upstream that does not resolve, and turns auth on with one generated key delivered as an environment variable; and a development web front (471 of 512 MiB), with its listen address changed to `::`. Whether an image of the owner's is public was read by an anonymous `skopeo inspect --raw` from the node, which holds no registry credential: twelve answered unauthorized or forbidden and got a blocked row ("a registry credential"), one of them also built for arm64 only.

The 24 blocked rows: UDP (a game server, an exporter that polls devices); a device (a bridge for a second home-automation radio); a VPN exit (a VPN client); a GPU (a camera recorder); privileges the class refuses (an image builder); a forge credential (two CI runners, a dependency updater); a model credential (four agent images); a registry credential (twelve of the owner's images); and a release image (the owner's development server image, which compiles its source at each start and declares no port).

The four earlier failing rows, each superseded:

- The torrent client, (a), R0109: the declaration named the client's binary at the wrong path; the agent's line said "failed to load ...: no such file or directory". The image's own run script named the right one.
- Home automation, (a), R0112: the volume group was full (below).
- The owner's web application, (b): `expect` asked 200 on `/` and it answered 307.
- The queue, (a), R0102: no config file ("Config file not found").

## Found

- **Set-aside volumes fill the node.** A deleted volume's logical volume is renamed `ngv-aside-<id>` "for a later purge", and so is the volume a restore replaces; at this base no command removes either (`nextgen volume aside remove` came later, on main). The harness deletes each service's volumes, so each 1 GiB volume it ran left 2 GiB set aside: after the first seven runs that held volumes, 15 set-aside volumes, 1020 MiB free of 16 GiB, and home automation's volume was not made. The harness's header says the volumes' data is deleted with them; it is kept. Between runs, with no shadow tenant holding a live volume, they were removed by hand with `lvremove -y`, without `--force`.
- **R0112 says "missing" when the node has no room.** Reproduction on the node with 16 GiB free: one workload of any image with a mount of `volume("big", { class: "pinned", size: "20Gi" })`, `nextgen apply -f FILE --tenant T --wait`, exit 5. The diagnosis: "error[R0112] idle is not started: node node-1 reports its pinned volume big missing", with the help "the volume's data is not where the node keeps it; check the node's volume group". The instance's last line says what is so: "no room to make it: the volume group nextgen has 16380 MiB free, and the volume needs 20480 MiB; nothing was made, and this node tries again every 2s until there is room". The probe's objects were deleted after.

No defect of the build stopped a service.

## The harness's limits met

- `setup` cannot make the node its own backup target: `target up` refuses a machine with an install, and `backup target set` refuses a loopback address. What it would need: a form that runs the target on the node's loopback and declares it by a changeset, as `scripts/restore-room.sh` does, when `SHADOW_TARGET_SSH` names the node.
- The cleanup leaves set-aside volumes, above: a long run of services needs them removed after each, which on main `nextgen volume aside remove` can do.
- A second run of a folder appends a second row; the first stays. A table of services needs the last row of each folder.
- A blocked folder needs a node, since its row is written there.
- Two runs at once on one node would rewrite the node's copy of the script while the other reads it; runs were kept one at a time.
- (b) checks one HTTP status and text; a sign-in redirect counts as an answer. No service in this track needed TCP alone.
- The file marker is written by the node into the volume's folder, as in shadow0: it shows the volume's data through a restart and a restore, not that the service reads it.
- A service whose real use is blocked but whose core runs gets the verdict "runs with a named change", with a change line that starts "blocked:"; the verdict column does not say the run was partial.

## Limits

- One run of each service, one machine size (2 GiB, 2 CPUs), one network. Memory is one reading of the sandbox cgroup's `memory.current` after 60 s.
- No outside was declared: nothing fetched anything, so no download, update check or index was tried.
- The owner's development web front reached 471 of its 512 MiB; a smaller limit was not tried.
- Users by number were the harness's choice where the image declares root, and guessed for one image whose user is named.
- No independent check: the slice makes no security, isolation or data-safety claim.
- No sub-step was added, so there was nothing new to break.

## Decisions, each new: for the owner to overturn

- Code: the node is its own backup target, on loopback, declared by a changeset past `backup target set`'s refusal, as `restore-room.sh` does; the backups are on the same machine, which only a test node may do.
- Code: set-aside volumes were removed by hand with `lvremove` between services, on a node whose build has no command for it.
- Design: a service whose real use needs a missing subsystem but whose core runs is run, and its row says what is blocked in a change line, not in the verdict.
- Design: an image of the owner's counts as public when an anonymous read of its manifest succeeds; a development image that compiles at each start is blocked on "a release image", not run.

## For the rewrite

- s6-overlay images refuse a `/run` owned by root as a non-root user; their application's own binary, started as the image's run script starts it, ran in every case tried here. A tmpfs mount owned by the workload's user would let such an image run as published.
- A node that keeps every deleted or replaced volume needs a removal that a person or a policy runs, or a test of many services fills it within the hour.

## Sentences for the ADRs and CONTEXT.md

None needed. R0112's words for a volume that cannot be made, above, are for whoever next touches the volume diagnoses.

## The feature-table sentence

Ten more of the home's services run from their real images on a test node by `scripts/shadow.sh`, seven of them through start, answer, restart, backup and restore, and 24 have a row naming the subsystem or credential that blocks them.
