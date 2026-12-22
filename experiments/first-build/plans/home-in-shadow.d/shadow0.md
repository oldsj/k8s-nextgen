# Build log: shadow0, the harness of the home in shadow and three pilot services

The aim: every service of the home cluster whose image is public is run from its real image on test machines, in the Sandbox class, with generated data and no credentials, and gets one row: runs; runs with a named change; or blocked on a named gap. This slice builds the harness that makes a row and runs three pilot services through it. Later slices run the rest with it. The services, their declarations and the rows stay outside the repository; the harness names no service, and this log names the pilots only by kind.

Base commit `5eaa2d8`, release 13 as it closed. No code, seed or protocol change: `nextgen debug seed --check` and `nextgen debug protocol --check` print ok.

## What was built

`scripts/shadow.sh`, three forms:

- `bash scripts/shadow.sh setup`: once, on a fresh node and a second machine. Installs by the pages (`install`, then `install --data DISK`), adds `postgresql-client` on the node for the SQL marker, makes a backup target on the second machine with `scripts/home-trial/backup-target.sh target up` and declares it with `nextgen backup target set`, as `scripts/release-13.d/machines.sh` does.
- `bash scripts/shadow.sh DIR...`: for each service folder, a row. The folder holds `service.ts`, the declaration, and `expect`, which names what to check. The service runs in tenant `root/sh-NAME`, its secrets generated on the node. The steps: (a) starts, `apply --wait` exits 0 and every workload is ready; (b) answers, a GET from the node to the instance's address gets the status and text `expect` names, and through the cluster's gateway when it names a route; (c) a marker written, the workload restarted by one harmless change, an environment variable added by `override()` in a generated file that imports the declaration, a new generation ready, the marker read back the same; (d) `backup now` of the volume, the marker changed, `volume restore` of the volume's backup set to that backup, every workload ready, the first marker read back; (e) after 60 s idle, each workload's cgroup `memory.current` in MiB beside what it declared. The marker is a file in the volume's data folder on the node, a row in a table by `psql` from the node with the password revealed into a file, or an HTTP PUT then GET. A folder with `blocked X` gets the row "blocked: needs X" and is not run. Each row also records the image reference kind (tag, index digest, manifest digest, from the declared reference and the digest the node runs), the named changes listed in `expect`, the diagnoses seen, and each step's seconds. A step that fails writes the row with the diagnosis, the apply's lines and each workload's last lines, and the service's later steps are skipped. Pass or fail, the tenant is then emptied.
- `bash scripts/shadow.sh table`: the rows as a markdown table.

Without `SHADOW_NODE_SSH` it prints SKIP and exits 0. The script's header is the reference for `expect`.

## Results

`bash scripts/shadow.sh setup` on two fresh test machines, the node with 4 GiB, 2 CPUs and a 16 GiB data disk, the target with 2 GiB, a bundle of `5eaa2d8`: `PASS shadow setup: the node is installed by the pages, with a place for volumes and a backup target`.

`bash scripts/shadow.sh NOTIFY MEDIA OBJECTS` (three folders), one run, under the laptop lock, exit 0, last line `shadow: 3 rows written, 0 of them fails`:

```
PASS shadow (a notification server) (a) starts: apply --wait exit 0 and every workload ready
PASS shadow (a notification server) (b) answers: yes (200 with the text "healthy":true, straight to the instance)
PASS shadow (a notification server) (e) memory at rest after 60 s: 24 MiB of 128 MiB declared
PASS shadow (a media request application) (a) starts: apply --wait exit 0 and every workload ready (db and the application)
PASS shadow (a media request application) (b) answers: yes (200 with the text "version", straight to the instance)
PASS shadow (a media request application) (c) restart: the marker written, db restarted by one changed setting (generation 1 to 2), the marker read back the same
PASS shadow (a media request application) (d) restore: backup now of db (set: db config), the marker changed, volume restore to backup 986d3a9d, the first marker read back
PASS shadow (a media request application) (e) memory at rest after 60 s: db 60 MiB of 256 MiB declared; the application 179 MiB of 512 MiB declared
PASS shadow (an object store) (a) starts: apply --wait exit 0 and every workload ready
PASS shadow (an object store) (b) answers: yes (200, straight to the instance)
PASS shadow (an object store) (c) restart: the marker written, the store restarted by one changed setting (generation 1 to 2), the marker read back the same
PASS shadow (an object store) (d) restore: backup now of data (set: data), the marker changed, volume restore to backup dc242f02, the first marker read back
PASS shadow (an object store) (e) memory at rest after 60 s: 34 MiB of 256 MiB declared
```

The lines are as printed with the folder names replaced by kinds. Seconds per step: the notification server a 17, b 0; the application a 51, b 5, c 21, d 50; the object store a 19, b 1, c 19, d 13. Each row's verdict: "runs with a named change". No diagnosis opened in any of the three.

The pilots, by kind, and what each needed against its image's defaults:

- A notification server, no data. A user by number (the image declares root, which the node refuses) and its `serve` subcommand as the command. Declared by tag: the home pins a Docker manifest list's digest, refused on this release; its linux/amd64 manifest's digest was refused too (below).
- A media request application with the plain `postgres` 18 image, a generated password and two volumes, joined by a declared call, so a backup set. Both by the digest of their OCI index, as the home pins them. The application's config folder a volume (x6: read-only), its database password read from the secret's file into the variable it reads by a shell before the image's own command, and each image's own user by number. The SQL marker is in the database's volume; the restore brought both volumes back as one set.
- An object store with its objects as files in a volume. By its OCI index's digest. Its data folder a volume and its log folder moved to `/tmp` by its own setting (x6: it exits when it cannot write `/logs`), and its own user by number. The marker is a file in its volume.

## The break

The restore taken out: line `nx volume restore $MEMBERS ...` in step (d) replaced by `OUT="the break: no restore" CODE=0`. Run on the object store: (a) to (c) passed, then `FAIL shadow ...: fails at (d) restore`, the row's (d) `no (read back "shadow-...-two" after the restore, want the first marker shadow-...-one)`, exit 1. The script restored from a kept copy and checked: `shasum -a 256 -c` printed `scripts/shadow.sh: OK`.

## Found, not fixed

- **An image named by one platform's Docker manifest digest is refused.** The node pulled it, but its cache holds the manifest converted, under another digest, so the declared digest never matches and the pull fails: "the node's image cache holds manifest sha256:e2a9... under ...@sha256:29fc..., not the declared sha256:29fc..., and no index ... that lists it". The same family as a Docker manifest list's digest, which another slice fixes; whether that fix covers a platform manifest's digest was not checked here. A tag works.
- **A tenant cannot be deleted** (`delete` refuses a tenant in this stage, P0504), and no command deletes a secret. The harness empties the tenant instead: routes, workloads and volumes. Each service leaves an empty tenant and its secrets on the test node.
- **The answer is HTTP only.** A service that speaks another protocol on TCP, an MQTT broker say, needs a TCP mode the harness does not have.

## Limits

- One run of each pilot, one machine size, one network. Memory after 60 s is a single reading of `memory.current`; the sandbox's own process outside the cgroup is not counted.
- (b) goes straight to the instance. The gateway form (`route`) is written and was not run: no pilot declares a route.
- The `http` marker form was not run: no pilot uses it.
- The file marker is written on the node into the volume's data folder, not by a job in the sandbox. It shows the volume's data across a restart and a restore, not that the service reads it.
- The SQL marker is read by `psql` 16 from Ubuntu against Postgres 18.
- (c) restarts one workload, the one `expect` names; for the application that is its database.
- A failure path was seen in the debug runs (the refused image, a parse of `backup now`'s lines), not in the run above.
- No independent check: the harness makes no security, isolation or data-safety claim of its own.

## Decisions, each new: for the owner to overturn

- Code: the file marker is written through the node's path to the volume's data folder, as `machines.sh` writes its counters, and not by a one-shot job mounting the volume, which the brief named.
- Code: the SQL marker uses `psql` installed on the node by setup, with the password revealed by `secret reveal` into a mode 600 file, not a job with the database's image.
- Code: the restart's harmless change is an environment variable `SHADOW_RESTART` added by `override()` in a file that imports the declaration; the declaration itself is never edited.
- Code: the tenant is emptied, not removed, since this stage cannot remove it.
- Code: the rows file is named by `SHADOW_ROWS`, kept outside the repository, since the rows name services. (At the merge: the builder's default, a git-ignored file in the main checkout found through `git rev-parse --git-common-dir`, became a variable the script requires.)
- Design: "runs with a named change" counts a user by number as a named change, since the node refuses root.

## For the rewrite

- A harness that runs one service per tenant through start, answer, restart, backup and restore found two gaps of the build in its first hour that no demonstration had met: an image named by a platform manifest's digest, and a tenant that cannot be removed. Running real images early finds what scripted examples do not.
- The image reference kind a person must choose is a cost on every declaration: a Docker list's digest, a platform manifest's digest, an OCI index's digest and a tag behave differently. The rewrite should accept every form the registry serves and keep what it served.

## The feature-table sentence

A public service is run from its real image on a test node in a tenant of its own and gets one row, by `scripts/shadow.sh`: it starts, answers, keeps a marker through a restart and through a backup and a restore, and its memory at rest is read; three of the home's services passed every step once.
