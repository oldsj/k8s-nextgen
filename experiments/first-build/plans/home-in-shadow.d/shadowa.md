# Build log: shadowa, fourteen more of the home's services through the harness

The aim, as in shadow0: every service of the home cluster whose image is public is run from its real image on a test node, in the Sandbox class, with generated data and no credentials, and gets one row. This slice runs shadow0's notification server again by the image fix's path, and the next fourteen services of the list, through `scripts/shadow.sh`, unchanged. The services, their declarations and the rows stay outside the repository; this log names each by kind only.

Base commit `0cfd320`. No code, script, seed or protocol change: `git status --short` lists only this file.

## The machines

Two test machines made again for the run, as shadow0 sized them: the node 4 GiB, 2 CPUs, a 30 GiB disk and a 16 GiB data disk; the backup target 2 GiB, 2 CPUs. A bundle of `0cfd320` built from this worktree, which has the fix for an image named by a Docker manifest list's digest. `bash scripts/shadow.sh setup` with `SHADOW_BUNDLE` naming it: `PASS shadow setup: the node is installed by the pages, with a place for volumes and a backup target`, release 13, commit `0cfd320114e3`, psql 16.16.

Each service then by `bash scripts/shadow.sh DIR`, one folder at a time, with `SHADOW_ROWS` naming the private rows file. The game server ran last and alone.

From `experiments/first-build`, `NEXTGEN` unset: `bash scripts/precheck.sh scripts/shadow.sh setup` printed `PRECHECK PASS (logs removed)`, with shadow's step a SKIP; `gofmt -l cmd internal` printed nothing.

## Results

Fifteen folders, twenty rows: four folders were run again, one of them twice, after a row showed a fault of the declaration or of the test node, and the earlier rows stay in the file. By each folder's last row: **12 run with a named change, 2 fail at (d) on one defect of the build, 1 blocked.**

| Service, by kind | Last verdict | Steps | Memory at rest |
|---|---|---|---|
| a notification server, by its Docker manifest list's digest | runs with a named change | a b; no data | 54 MiB of 128 |
| a page server | runs with a named change | a b; no data | 19 MiB of 64 |
| a proxy | runs with a named change | a b; no data | 26 MiB of 128 |
| a file server | runs with a named change | a b c d (HTTP marker) | 50 MiB of 192 |
| an MQTT broker | fails at (d): the defect below | a c; (b) not asked | not read |
| an identity provider | runs with a named change | a b c d | 23 MiB of 128 |
| a budget application | runs with a named change | a b c d | 61 MiB of 256 |
| an image registry | fails at (d): the defect below | a b c | not read |
| a Go module proxy | runs with a named change | a b c d | 20 MiB of 256 |
| a Nix binary cache proxy | blocked: needs a step before the server on its own volume | not run | |
| a probing exporter | runs with a named change | a b; no data | 14 MiB of 64 |
| a network controller's exporter | runs with a named change | a b; no data | 16 MiB of 64 |
| a graph database | runs with a named change | a c d; (b) not asked | 28 MiB of 512 |
| a game library with its own Postgres | runs with a named change | a b c d (SQL marker, a set of two) | 58 and 633 MiB of 256 and 1536 |
| a game server with a router beside it | runs with a named change | a c d; (b) not asked | 976 and 20 MiB of 1792 and 64 |

Every one of the seventeen images was declared by digest: ten by the OCI index digest the home pins; two by the Docker manifest list digest the home pins (the notification server and the probing exporter), which the node refused before the image fix and now runs; five whose home reference has no digest by the digest their tag named on 13 December 2026 (three OCI indexes, two Docker manifest lists). The first row, the notification server of shadow0 declared again by its list's digest with nothing else changed: (a) in 19 s, (b) `{"healthy":true}`.

What the services needed against their images' defaults, by kind of change, counted over the fourteen declared:

- **A user by number: 14**, every workload of each. Most of the images declare root or no user, which the node refuses, and ran as a user the image names or as 1000; the rest name their own user, given by number.
- **A writable path as a volume: 10.** Every service with data.
- **A config file as a declared file: 4.** The page server's IPv6 listen line, the proxy's listener on `::` with IPv4 taken too, the broker's listener on every address (it listens on loopback only with none), the registry's minimal config on `[::]`.
- **A listen address by flag or variable: 2** (the graph database's Bolt on `::`, the controller exporter's on `[::]`).
- **A secret through the image's own `_FILE` variable or `file://`: 3.** None needed a shell to read one.
- **Outside names: 3** (the module proxy, the cache proxy, the game server). `internet` alone was tried first and is not enough: below.
- **A smaller worker count and limit: 1.** The game library's four web workers were killed at a limit of 1 GiB 75 s after start (R0106); one worker and 1.5 GiB ran.

The game library's database is the plain Postgres image, as shadow0's application had, not the other database its compose example names: its driver allows Postgres.

## Defect of the build found

**`volume restore` is refused for a volume whose workload declares a file.** The hold puts the workload back as stored, and as stored its declared files carry `content` and `size`, which admission refuses from anyone but the turn (P0409). So nothing restores such a volume. Two of the fourteen met it at (d), and any workload with a config file and a volume will. The cause, by reading: `workloadPut` in `internal/cli/volumerestore.go` copies every stored field into a put; `checkShapes11` in `internal/admission/shapes11.go` refuses a put of a workload whose files set `content` or `size`.

The smallest reproduction, on the node, in a tenant of its own:

```ts
const v = volume("v", { class: "pinned", size: "64Mi" });
workload("w", {
  image: IMAGE, // any small image with a shell, by digest
  user: "1000:1000", command: ["sh", "-c", "exec sleep 2147483647"], memory: "64Mi",
  files: [{ path: "/etc/repro.txt", text: "one\n" }],
  mounts: [{ volume: v, path: "/v" }],
});
```

`nextgen apply -f repro.ts --wait`, `nextgen backup now v`, then `nextgen volume restore v --from ID` exits 2:

```
volume restore: refused: the hold: error[P0409] w.files[0].content: a declared file's content is set from its text or base64 when its content is stored, never by a person
  help: give the file's text or base64, and leave content and size out; error[P0409] w.files[0].size: ...
nothing was written
```

The same declaration with the `files` line taken out restores, exit 0, and the hold is lifted. Nothing was written by the refused restore, so no data is lost; the volume simply cannot be brought back from its backups by this command.

## Limits of the build met, not defects

- **`internet` alone reaches nothing by name.** The node's resolver answers only names a workload declares, and only to a workload that declares one, as design.md says. The module proxy with `internet` on 443 started, then timed out on every lookup and answered 404. With its two names declared it ran every step. Almost all software reaches the internet by name, so `internet` is useful only beside the names.
- **No step before a server on its own volume.** The cache proxy's server exits with `no such table: config` until its `migrate` command has run on its database, and its image has no shell to run both. A job that runs `migrate` on the same volume is refused at plan: a pinned volume is attached by one workload (R0302). It is blocked.
- **A full volume group is named as a missing volume.** The game library's second run never started: the diagnosis was R0112, "node node-1 reports its pinned volume NAME missing"; the agent's journal said the group had 764 MiB free and the volume needed 1024. The application page already says that only the journal says why.

## Limits of the harness met

- **(b) is HTTP only.** The broker, the graph database and the game server speak their own protocols on TCP; each declares no answer and the row says (b) not asked.
- **The cleanup does not delete the volumes' data.** A deleted volume is set aside on the node, as a restore's present copy is, and nothing removes either. After seventeen rows nineteen copies filled the 16 GiB group and the next start waited for room. Between services, on the test node only, they were removed by hand with `lvremove`. The harness's own header says the data goes with the volumes; it does not.
- **(a) passes on a start that does not last.** The game library's first run passed (a) and was killed at its limit within the next minute; (b) then failed.
- **A folder run again appends a second row.** The rows file keeps every row; the last for a folder is the one that counts.
- The image kind column calls a Docker manifest list an "index digest". `ref` says which.

## Faults of the declarations, fixed and run again

The file server's first row failed at (d): a PUT to an existing name made a copy beside it, and the query parameter that asks to replace works only for a multipart upload. With the server's own setting that lets a PUT replace a file, every step passed. The module proxy's first row failed at (b), by the outside names above. The game library's first two rows failed, by its memory and by the full group above.

## Not run, or not verified

- One run of each service, one machine size, one network. Memory is one reading after 60 s idle.
- The file marker is written by the node into the volume's folder, not by the service: for the graph database, the broker, the registry and the game server it shows the volume across a restart and a restore, not that the service reads it.
- Only the controller exporter's failure to poll was read in its own output: it retries a controller at a reserved `.invalid` name, its lookup times out, and it serves its own metrics, which count one failed refresh.
- The broker, graph database and game server were not spoken to in their protocols.
- No break: this slice adds no step and changes no code.

## Decisions, each new: for the owner to overturn

- Design: an image the home names with no digest is declared by the digest its tag named on the day of the run, and `ref` says so.
- Design: the game library runs on the plain Postgres image in place of the database its compose example names.
- Code (operational, test node only): set-aside copies removed by hand between services so the next could start; the harness was not changed.
- Code: a blocked row written for the cache proxy after its failing row, since the block is a missing step of the build, not of the image.

## For the rewrite

- A restore that rewrites a workload must carry what the system itself stored, not replay it as a person's write. Any field the system fills on write needs the same care in every command that puts an object back.
- A one-shot step before a server, on the server's own volume, is a common shape (database migrations) that the build cannot declare.

## For the ADRs and CONTEXT.md

No sentence changes a decision. Two may need one once the defect is fixed or decided: ADR 0006 might say that a restore holds a workload without rewriting what the system stored for it; and a step that runs before a server on the server's own volume is neither decided nor rejected anywhere.

## Invariants this run leans on

A refused restore writes nothing (seen: "nothing was written", and the workloads ran on). A restore of a set brings every member back to one backup (the game library's two volumes, one set). A restart by one changed setting keeps a volume's data (ten services).

## The feature-table sentence

Fourteen more of the home's public services were run through `scripts/shadow.sh` on a test node: eleven run with a named change, two fail only because `volume restore` refuses a workload with a declared file, and one is blocked on a step before the server; the notification server now runs by its Docker manifest list's digest.
