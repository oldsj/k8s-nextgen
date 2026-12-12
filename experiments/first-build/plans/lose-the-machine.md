# Lose the machine: backups that leave, a diagnosis when they stop, a restore onto a fresh machine

The outcome, in the owner's words: "Survive losing the machine. Before any app gets real data: an encrypted backup that leaves the machine on a schedule, a diagnosis when the newest good one is too old, and a Postgres app restored onto a fresh VM from the backup, the saved declarations and the recovery key alone."

Both research notes report the same failure: a backup that stopped, and nobody was told for weeks ([operating-a-shared-platform.md](../../../docs/research/operating-a-shared-platform.md), section 2 and requirement 1; [cluster-needs.md](../../../docs/research/cluster-needs.md), "A backup of a volume or database", marked Absent). This plan is the smallest work that closes it for a Pinned volume on one node, and for the store itself.

It is planned at commit `9be6143`, release 8, node protocol version 12. No code was written or run for it. Every "exists" below was read from the code at that commit. Sizes are **S** (one build and one check) and **M** (two of those), as in [home-cluster.md](home-cluster.md). Every size is a guess. Diagnosis and refusal codes are placeholders in square brackets: the supervisor allots them.

**Numbers given out after the plan was written.** Release 9 and node protocol version 13 went to a route narrowed to groups ([home-cluster.md](home-cluster.md), slice 1.3), which carries a release 8 store forward. The seed changes of this plan, of [two-tenants.md](two-tenants.md) and of [first-fifteen-minutes.md](first-fifteen-minutes.md) are built together by one builder as **release 10**, and their node protocol changes as **version 14**, in one slice that lands first ("the shapes of release 10"); it allocates every placeholder code of the three plans and writes them here. Where this plan says a release 8 store is refused, read: the store of the release before.

Built as [release-10-shapes.md](release-10-shapes.md): release 10 carries a release 9 store forward in one finalize entry, since the two controller declarations the plans ask for are left to the slices that build their controllers (its section 3). The codes given out:

- [stale] is **R0307**, [other-writer] **R0308** and [made] **R0309**, declared on `volume`; [store-stale] is **R0901**, declared on `backup_target` (R08 is `scheduler.md`'s).
- The refusals of L0.3: outside the root is **P0209** (as a gateway), a second target **R0902**, an address that is not https **R0903**; a period under a minute is the type's **P0104**. A target that passes them is refused **P0525** until L1. L2.4's refused delete is **R0904**, declared now so L2 changes no seed.
- [no-backup] is **W0302** (W0301 is used in a research note).
- The decision kind is named **`volume_backup`**, not `backup`: a tenant may already hold a kind named `backup` (`examples/typed-refs` declares one), and a seed kind whose name a tenant holds refuses the store at the raise.
- `controller:backups`'s declaration is written as `kinds.BackupsDeclaration()` and checked against the seed, not seeded: L1 seeds it, and that release refuses an older store (P0522).

## The six answers, in short

1. **A backup is a property of the volume, with one object for where backups go and one decision for each volume's backups.** A volume is backed up unless it says `backup: off`. The cluster has one `backup_target`. `controller:backups` keeps one step record for each volume and opens a diagnosis when the newest good backup is older than the schedule allows. The first source is a Pinned volume; the store itself is the second, by its existing timer.
2. **The first target is a restic repository behind restic's REST server, written by a credential that cannot delete.** The node shells out to `restic`. Each volume has its own repository and its own key, derived from the secrets root key. **The recovery key is the root key.** A person keeps three things: the root key, the declarations, and the target's address with a credential.
3. **The restore is a fresh store with the saved declarations, not a restored store.** Secrets come from the backed-up sealed file under the root key, as a raise already adopts them. Each volume is made from its newest backup by the node, before its workload starts. The app's other workloads are held, and a person lifts the hold after the checks.
4. **The bytes stay on the node.** The agent snapshots the volume and sends it to the target itself. Nothing passes through the control plane. Volume put and get (home-cluster.md, 3.3) are still wanted for a person's own files, and are not on this plan's path.
5. **The demonstration is `scripts/lose-the-machine.sh`** on two fresh machines, with fake-node steps for the schedule and the diagnosis.
6. **It supersedes home-cluster.md's slice 3.1 and the whole-machine drill as the way back from a lost machine.** Nothing of recoverable.md's A1 to A4 or B1 is replaced: this plan stands on them.

## What exists today, checked against the code

Paths are under `experiments/first-build`.

**The store's own backup**

1. **It is a timer that runs a script, to a directory.** `scripts/home-trial/nextgen-backup.timer` runs `backup.sh` hourly. The script copies the newest snapshot, the log segments, `secrets.sealed`, the token file and the node key to `TARGET/nextgen-<time>/`, with a MANIFEST that carries a MAC under a key derived from the root key (`scripts/home-trial/backup.sh:1-55`; `internal/secrets/restore.go:106-111`). It never copies the root key.
2. **The target is a path on the machine. Nothing sends it anywhere.** `--target DIR` is the only form (`backup.sh:5`). The unit's comment says "best on another device" (`nextgen-backup.service:10`).
3. **With no target set, the run is skipped and nothing says so.** `install.sh` writes an empty `NEXTGEN_BACKUP_TARGET` (`scripts/home-trial/install.sh:494-499`), and the unit's condition makes an unconfigured backup "quiet: with no target, the run is skipped, not failed" (`nextgen-backup.service:15-17`). `docs/design.md` says "the plan warns when no external target is set". **No such warning is in the code**: no Go file outside the restore command and the server's restore notice mentions a backup (searched `internal` and `cmd` for "backup"). The brief for this plan says the timer has "a warning when it has no outside target"; the code has none.
4. **A run that fails marks a systemd unit failed.** Nothing in the store, in `nextgen status` or in a diagnosis records a backup's time, so a backup that stops is seen only by someone who looks at the unit.
5. **A backup is not encrypted** (`docs/design.md`, "Backup is a timer": "Costs: the backup is not encrypted, and it holds the node key"). The secret values in it are sealed; the store's contents are plain.

**A workload's data**

6. **A database's backup is a second workload.** `examples/postgres/backup.sh` loops, dumps the database to a second Pinned volume on the same disk, keeps the newest seven, and now and then restores the newest into a scratch server and checks the tables. With `UPLOAD_URL` set it POSTs each dump with a bearer token; nothing in the build receives it, and no example sets it.
7. **A stalled dump loop shows only as an old report file inside the volume** (`examples/postgres/backup.sh`, its header: "A stalled loop shows only as an old /dumps/report"). A failed dump exits 1 and opens the ordinary restart diagnosis.
8. **Only one live workload may attach a volume** (R0302, `internal/kinds/seed.go:518`). So a backup workload cannot mount the volume it backs up; it can only reach the database over the network.
9. **Nothing copies a file into or out of a volume from outside.** home-cluster.md's slice 3.3 (`volume put` and `get`) is not built. A dump reaches a volume by root's copy on the node (home-cluster.md, decision 18).
10. **A volume has three fields:** `class`, `size` and `replacements` (`seed.go:136-140`). Pinned is the one class built: a thick logical volume, `lvcreate --type linear`, formatted ext4 and mounted on the node (`internal/agent/volume/volume.go:1-22`, `:143`). The sandbox sees its `data` directory.
11. **The node reports a volume's state and nothing else about it** (`internal/nodeproto/schema.go:351-355`). The control plane tells the node each volume's identity, name, class, size and whether it exists (`schema.go:156-168`).

**Restore and recovery**

12. **A restore from a dump runs with the writers held** (`scripts/restore-hold.sh`; recoverable.md, "Build log: C1b"). `pg_restore` runs in the database's own instance, started by root on the node, as one transaction.
13. **A workload held from its first apply is never placed** (`internal/controllers/instances.go:76-78`: "to place it for the first time: it is held"). A Pinned volume's node is fixed at the first placement of a workload that attaches it (`seed.go:134-135`). So a volume whose only workload is held does not exist on any node, and nothing can be restored into it. This shapes decision 3.
14. **A release raised on the same machine adopts what is there** (`scripts/recoverable.sh`; `install.sh fresh`): volumes by the node's label, people's secrets from the kept sealed file placed beside the new store as `secrets.adopt` (`install.sh:338-342`), a controller's own secrets by their mark, DNS records by their ownership token. `install.sh install` takes `--secret-key FILE` (`install.sh:6`, `:464`).
15. **The whole-machine drill was changed and never run.** recoverable.md's C1b log: "`home-restore-drill.sh` was not run", only `bash -n` and a read. It restores the store with `nextgen restore`, replaces each volume empty and restores a dump.
16. **`nextgen restore` opens only a store of its own release** (`cmd/nextgen/restore.go:429`: "the backup's store is not one this release opens"). With no freeze, a release may refuse the earlier store, and releases 3 to 8 each did.

**The root key**

17. One file outside the store's directory. Its identifier is a hash under a fixed label (`internal/secrets/file.go:356-358`). Three other keys are derived from it by HKDF, each under its own label: the cluster authority's seed, the mark key and the DNS ownership key (`file.go:311-340`), and a fourth for the backup MANIFEST's MAC. The owner keeps one copy by hand. **No command checks the hand copy against the running key** (`docs/design.md`, Still open).

**The controller model**

18. A controller declares what it reads, observes, writes and waits for (`internal/kinds/controllers.go`). A due time's clock is `running` or `wall` (`controllers.go:86`, `:463`). **Every declared due time today is `running`** (`controllers.go:577-660`): running time does not count while the control plane is stopped. A backup's age must count that time, so this plan's controller is the first to use `wall`.
19. The observations a controller may read are five (`controllers.go:41`): none is about a backup.
20. A new controller, a new kind or a new field a controller reads changes the seed, and release 8 then refuses the store (P0512, P0522): a release, raised with a fresh store.

## The shape

One declared kind is new, one decision kind is new, the volume gains four fields, and the node gains two orders.

**`backup_target`**, declared, in the root tenant only, one for a cluster in the first version, named `default`:

| Field | What |
|---|---|
| `protocol` | `restic-rest`, the one value |
| `address` | An `https` address of the server |
| `credential` | A reference to a secret with `username` and `password`. It may write and read, and not delete (decision 2) |
| `ca` | Optional: the certificate authority that signed the target's certificate, for a target with a private one |
| `continues` | The identity of an earlier store whose backups this store carries on from. Empty by default (decision 1, "One writer") |

**`volume`** gains:

| Field | Default | What |
|---|---|---|
| `backup` | `on` | `on` or `off`. `off` is a person saying this data needs no backup |
| `backup_every` | `24h` | The period. At least one minute |
| `backup_keep` | `14` | How many good backups are wanted. The cluster does not remove any (decision 2) |
| `from_backup` | empty | A backup's identifier, or `newest`. Read once, when a node first makes the volume for this store |

**`backup`**, a decision, one for each volume that is backed up, written only by `controller:backups`. It is a step record ([ADR 0030](../../../docs/adr/0030-controllers-run-on-declared-reads-and-due-times.md)): the newest good backup's identifier, time and size; how many backups the target lists; the run that is ordered and when; failures in a row and the last error; the next due time, on the wall clock; and, for a volume made from a backup, which backup and which store wrote it.

**The node** is sent, with a volume, an order to back it up (a run's identifier, the repository's address, the credential and the volume's key, all held in memory only) or an order to make it from a backup. It reports each run: running, done with the backup's identifier, time, size and the count the target lists, or failed with one line that holds nothing of the volume's contents.

## Slices

Three waves. Inside a wave no two slices share a package, so each wave's slices are built side by side, each by one builder in its own worktree. Each slice owns one script file of its own; `scripts/lose-the-machine.sh` belongs to L8 and runs the others' fake steps first.

**The seed changes of the whole plan are in one release, release 10, carried by L0.** The node protocol changes of the whole plan are in one version, 14, also carried by L0. L0 lands alone and first, as the run's rule asks. The plan allows for one more release at the end (L8) for what the slices find wrong in L0's shapes; if they find nothing, there is none.

| # | Slice | Size | Seed | Release | Node protocol | Packages | Can run beside |
|---|---|---|---|---|---|---|---|
| L0 | The shapes: kinds, fields, diagnoses, the controller's declaration, the two orders and the report | S | **yes** | **9** | **13** | `internal/kinds`, `internal/nodeproto`, `internal/release`, pins | L0b |
| L0b | The restic wrapper, the key for a repository, and a check of the key's hand copy | S | no | no | no | `internal/restic` (new), `internal/secrets`, `cmd/nextgen` (one new file) | L0 |
| L1 | The schedule and the diagnosis, on fake nodes | M | no | no | no | `internal/controllers`, `internal/view`, `internal/evidence`, `internal/session`, `internal/fakenode`, `cmd/nextgen/server.go` | L2, L3, L4 |
| L2 | Plan and view say what is backed up and what is not | S | no | no | no | `internal/admission`, `internal/cli`, `internal/api` | L1, L3, L4 |
| L3 | The node takes a backup: snapshot, send, report | M | no | no | no | `internal/agent/volume`, `internal/agent/agent`, `cmd/nextgen` (agent files), `install.sh` | L1, L2, L4 |
| L4 | The store's own backup leaves the machine | S | no | no | no | `scripts/home-trial/backup.sh` and its unit, `cmd/nextgen/restore.go`, `internal/restore` | L1, L2, L3 |
| L5 | The node makes a volume from a backup | M | no | no | no | `internal/agent/volume`, `internal/agent/agent` | L6, L7 |
| L6 | The control plane's half of a restore, and one writer for a repository | M | no | no | no | `internal/controllers`, `internal/view`, `internal/admission`, `internal/cli` | L5, L7 |
| L7 | What a person runs with no cluster: list, fetch, age, prune | S | no | no | no | `cmd/nextgen` (one new file), `internal/restic` | L5, L6 |
| L8 | The demonstration on two machines, and the restore script | M | only if L0 was wrong | at most one | no | scripts only | nothing: it is last |
| L9 | The standing install's two apps under it | S | no | no | no | scripts, the home's private folder | after L8; needs the owner's target |

Wave 0 is L0 and L0b. Wave 1 is L1 to L4. Wave 2 is L5 to L7. Then L8, then L9.

Two interfaces are fixed here so that wave 1's builders need not wait for each other:

- **Between L1 and L4:** a file beside the store, `backup.last`, one JSON object: the time, the store's log index, the backup's identifier at the target, `ok`, and one line of error. The timer writes it by rename after each run. The server reads it as an observation.
- **Between L1 and L3:** the order and the report in `internal/nodeproto`, from L0. L3 shows its steps with a root command on the node, `nextgen agent backup`, which runs one backup with the same code and needs no control plane. The step through the control plane is added when both have merged.

### L0. The shapes

- **Built.** The kinds, fields and decision of "The shape". The diagnoses, each declared on its kind ([ADR 0017](../../../docs/adr/0017-diagnoses-are-declared.md)). `controller:backups`'s declaration: it acts on a volume and on the backup target; reads the volume's four fields, the target, the volume's node and its own `backup` rows; observes `volume.backup` and `store.backup`, both new; writes `backup` and `diagnosis`; and waits on `backup.due_ms` on the **wall** clock. In `internal/nodeproto`: a volume's backup order and restore order, and the report. Versions 10 to 12 are still spoken and their pins do not move. An agent below 13 is sent no order.
- **Done when** (`scripts/backup-shapes.sh`, fake nodes):
  - `PASS L0.1 release 10 refuses a release 8 store, with words`
  - `PASS L0.2 a volume put with nothing set reads backup on, every 24h, keep 14, and nothing more had to be written`
  - `PASS L0.3 a backup_target outside the root tenant, a second one, an address that is not https and a period under one minute are each refused at plan with nothing written`
  - `PASS L0.4 the pins of node protocol versions 10, 11 and 12 are what they were, and a fake node held to 12 is sent no order`
  - `PASS L0.5 stage2.sh, typed-refs.sh, hold.sh, logs.sh fake and files.sh fake pass against this build`
- **Needs from the supervisor.** Release 10 and its pin; node protocol version 14; four diagnosis codes, one warning code and three refusal codes.

### L0b. The restic wrapper and the key

- **Built.**
  - `internal/restic`: runs the `restic` binary with its settings in the environment and never in arguments, reads its JSON, and offers: make a repository if it is not there, back up one directory with tags, list backups, restore one into a directory, remove stale locks, and forget and prune. It turns restic's failures into one line with no file name and no contents.
  - `internal/secrets`: `BackupRepoKey`, HKDF from the root key under a new label of its own, over the tenant's path and the volume's name; and one for the store's own repository. The label uses the path, not the tenant's identity, because a fresh store gives every tenant a new identity (recoverable.md, fact 9).
  - `nextgen backup key check --secret-key FILE`: prints the identifier of the key in a file. `nextgen status` already runs on the server; it gains the running key's identifier. A hand copy is right when the two are equal. This closes the design's "none checks the hand copy".
- **Done when** (`scripts/backup-restic.sh`, on a Linux test machine, against a REST server the script starts on the same machine):
  - `PASS L0b.1 a directory is backed up twice; the second run sends less than a tenth of the first's bytes`
  - `PASS L0b.2 a restore of the first backup has the same SHA-256 for every file, and the same owner and mode`
  - `PASS L0b.3 the repository's files hold no byte string of a marker written in the directory`
  - `PASS L0b.4 a wrong key opens nothing and the line says the key is wrong; no setting appears in the process list or in the line`
  - `PASS L0b.5 two volumes' keys differ; the same path and name under the same root key give the same key on another machine`
  - `PASS L0b.6 key check prints the same identifier for the key file and for a copy of it, and another for another key`

### L1. The schedule and the diagnosis, on fake nodes

- **Built.** `controller:backups`, a function of one volume.
  - **Due.** A volume that is `on`, has a target and has been reported made is due a run when its newest good backup is one period old, or at once if it has none. The controller writes the run's identifier into the `backup` row, and the next Assign carries the order. One run at a time for a volume.
  - **Good.** A backup is good when the node reports it done and listed: after the run the node asks the target, on a new connection, for the backup by its identifier, and the target has it (decision 1, "Good").
  - **The diagnosis.** [stale] opens on the volume when a run was due and one whole period later there is no good backup newer than that due time. It says the target, when the newest good one was made or "never", how old that is against the period, how many runs failed in a row, and the node's last line. It closes at the next good backup. It opens the same way whether the run failed, the node is silent, the node's agent is too old to be sent the order, or the target refuses.
  - **The store's own.** The server reads `backup.last` on a period and gives it to the controller as `store.backup`. [store-stale] opens on the backup target by the same rule against the timer's hour.
  - **No run** is ordered while a volume is being made from a backup, while every workload that mounts it is held, or while the control plane is held after `nextgen restore`; the volume's line in `view` says which, and [stale] does not open for that time.
  - The fake node answers an order from its script: done, failed with a line, or nothing.
- **Done when** (`scripts/backup-fake.sh`, fake nodes, a period of a few seconds):
  - `PASS L1.1 a volume with a target is ordered a run within one period of being made, and get backup shows the newest good one's identifier, time and size`
  - `PASS L1.2 over five periods there are five runs, one at a time, none earlier than a period after the last`
  - `PASS L1.3 the node fails every run from now: [stale] opens within two periods of the last good backup, and names the target, the newest good time and the node's line`
  - `PASS L1.4 the node answers nothing: [stale] opens within the same bound`
  - `PASS L1.5 the next good run closes it, and history shows when it was open`
  - `PASS L1.6 the control plane is stopped for three periods: at its start [stale] is open before any new run reports` (the wall clock)
  - `PASS L1.7 backup.last older than its hour opens [store-stale] on the target; a newer one closes it`
  - `PASS L1.8 a volume with backup off, and a volume with no target, are ordered nothing and have no diagnosis`
  - `PASS L1.9 what-if with the node silent names the volumes whose backups would stop` (only if what-if.md's first slice carries a new controller without work; else the line is dropped and said so)
- **Each sub-step is broken once** and the break named, as the other plans' logs do.

### L2. Plan and view say it

- **Built.** In admission, lines and warnings on any changeset that touches a volume or the target; in `view volume` and `status`, the facts.
- **Done when** (`scripts/backup-plan.sh`, fake nodes):
  - `PASS L2.1 with no target declared, the plan of a new volume warns [no-backup]: the data will be on one disk only, and names the two ways on (declare a target; say backup off)`
  - `PASS L2.2 with a target, the plan of a new volume says where it is backed up, how often and how many are wanted; a volume declared off is listed as off, by its own words`
  - `PASS L2.3 a change that turns backup off on a backed-up volume says how many backups the target holds, that they stay, and that no new one is made`
  - `PASS L2.4 deleting the target while volumes are backed up to it is refused and names them; deleting a volume says its backups stay at the target and names the repository`
  - `PASS L2.5 a change of a volume's class keeps its backup fields; the plan says the new class has no way to be backed up yet` (shown at plan only: Pinned is the one class a node makes)
  - `PASS L2.6 status says how many volumes are backed up, how many are off and how many have no target; view volume says the newest good backup and the next due time`
  - `PASS L2.7 nothing of a credential or a key is in any plan, view, status, history or log line`

### L3. The node takes a backup

- **Built.** For an order: the agent makes an LVM snapshot of the volume's logical volume, mounts it read-only at a path fixed by the volume's label, runs restic over its `data` directory with the store's identity and the root key's identifier as tags, asks the target for the new backup by identifier, unmounts and removes the snapshot, and reports. `install.sh` installs restic, checks its version, and refuses a node without it only when a target is declared. The credential and the key are in the agent's memory and the child's environment, never on disk.
  - **A crash-consistent copy.** The snapshot is the volume as a power cut at that instant would leave it. The filesystem's journal and Postgres's own log recover it, as `home2-powercut.sh` shows for a real power cut. It is not a dump.
  - **Room.** The snapshot needs free space in the volume group while the run lasts: a tenth of the volume's size, at least 64 MiB. With no room the run fails with the two figures. A snapshot that fills during the run fails the run.
  - **After a kill.** At its start the agent removes any snapshot it finds mounted or left, and reports the run failed. A run's result is kept in the agent's state directory until the control plane has taken it.
- **Done when** (`scripts/backup-node.sh`, a real node from `STAGE4_VM`, a REST server the script starts on that machine):
  - `PASS L3.1 Postgres takes writes; a backup is taken; the snapshot is gone afterwards and the writer never stopped`
  - `PASS L3.2 the backup restored into a scratch directory starts a scratch Postgres that replays its log and shows rows 1 to K with no gap, K between the last row acknowledged before the run and the first after it`
  - `PASS L3.3 the agent is killed during a run: at its restart the snapshot is removed, the run is reported failed, and the next run is good`
  - `PASS L3.4 a volume group with no room: the run fails with the two figures and the volume is untouched`
  - `PASS L3.5 a wrong credential: the run fails with one line, and neither the credential, the key nor a file's name is in the line, the agent's log or a file on disk`
  - `PASS L3.6 a second backup of a 256 MiB volume with a few changed rows sends under 16 MiB` (measured once; the figure is written down)
  - `PASS L3.7 after L1 merges: the same through the control plane, and get backup shows it`

### L4. The store's own backup leaves the machine

- **Built.** `backup.sh` gains a last stage: after the sealed backup is checked in its directory target, `nextgen backup push` sends that directory to the store's own repository at the declared target, under the store's own key, and writes `backup.last`. With no directory target set, the staging copy is pushed and removed. The store's contents, plain on disk today, are encrypted at the target. `nextgen backup fetch --target ... --secret-key FILE --to DIR` brings the newest one back on any machine, and a wrong key brings nothing. The push refuses on a held control plane, as the script does today.
- **Done when** (`scripts/backup-store.sh`, the laptop's test machine):
  - `PASS L4.1 one run of the timer's unit: the target lists the store's backup, and backup.last names it`
  - `PASS L4.2 fetch on another directory with the key: the files match the MANIFEST and its MAC verifies`
  - `PASS L4.3 fetch with another key: nothing is written, and the line names the key's identifier and says it is not the one`
  - `PASS L4.4 the target unreachable: the unit fails, backup.last says not ok with one line, and the local backup is still made`
  - `PASS L4.5 with no target declared the run makes its local backup as today and says the backup has not left the machine`

### L5. The node makes a volume from a backup

- **Built.** Told to make a new volume with a restore order, the agent makes the logical volume and the filesystem, restores the named backup (or the newest) into `data`, checks restic's own verification of every file, writes the label, and only then reports the volume made, with the backup's identifier, its time, its size and the store that wrote it. Until then the volume is not ready and no instance starts on it.
  - **Half way.** A logical volume without its label is not a volume. After a kill, the agent finds it, removes the filesystem's contents and starts the restore again.
  - **Never beside labelled data.** If a labelled volume of that name is on the node, the agent makes nothing and reports the volume missing with the existing sentence (recoverable.md, decision 4): adopt it or set it aside first.
  - **No backup, or a wrong key.** The volume is not made. The report's line says which: "the target holds no backup of home/pg-data", or "the backups of home/pg-data do not open under this cluster's key (identifier ...)". R0112 carries it, as it carries the node's words today. Nothing starts empty.
- **Done when** (`scripts/backup-node.sh restore`, a real node):
  - `PASS L5.1 a volume made from a backup: every file has the SHA-256, owner and mode it had in the snapshot, and Postgres starts on it`
  - `PASS L5.2 the agent is killed half way: the instance never started, and after the restart the volume is whole`
  - `PASS L5.3 a wrong key: no volume is ready, no instance started, and R0112 says the key is not the one`
  - `PASS L5.4 no backup at the target: the same, and the line says so`
  - `PASS L5.5 a labelled volume of the same name on the node: nothing is made, and the sentence names it`
  - `PASS L5.6 the restore's rate is written down: bytes, seconds`

### L6. The control plane's half of a restore, and one writer

- **Built.**
  - **`from_backup`.** A volume that names a backup is fixed to a node at its first placement as today, and the Assign carries the restore order. The controller records what the node reports in the `backup` row. `view volume` says "made from backup ... taken ...". A plan that sets `from_backup` says the volume will be made from a backup, that writes after that backup are not in it, and which workloads start on it. Setting it on a volume the node already made is refused [made]. `volume replace --empty` clears it in the same changeset.
  - **`nextgen apply --recover [--run NAME]...`** rewrites a file of saved declarations before it plans it: `from_backup: newest` on every volume whose `backup` is on, and `hold: recovering` on every workload not named by `--run`. The plan shows each rewrite. The saved file is not changed.
  - **One writer.** Each backup is tagged with the identity of the store that ordered it. Before a run the node reads the newest backup's tag. If it is another store's and the target's `continues` does not name that store, the node sends nothing, and [other-writer] opens on the volume: it names the other store and its newest backup's time, and says the two ways on. `nextgen backup continue` is a changeset that sets `continues`; its plan names every volume it lets write. A volume made from another store's backup opens [other-writer] at once, so a drill's cluster cannot write into the live cluster's repositories by itself. `install.sh fresh` runs `backup continue` for the store it sets aside, and records it in the raise's record.
- **Done when** (`scripts/backup-fake.sh restore`, fake nodes, then one real step):
  - `PASS L6.1 apply --recover: the plan names each volume made from a backup and each workload held; pg is placed, the app is not`
  - `PASS L6.2 the volume's row says which backup it was made from, when that was taken and which store wrote it`
  - `PASS L6.3 before backup continue: no run is ordered, [other-writer] is open on each restored volume, and the fake target saw no write`
  - `PASS L6.4 after backup continue: the next run is good and the diagnosis closes`
  - `PASS L6.5 another tenant's token cannot set from_backup on this tenant's volume, and cannot run backup continue; nothing is written`
  - `PASS L6.6 a raise on a real machine: the fresh store adopts the volume, carries on its backups, and no backup is lost from the target`

### L7. What a person runs with no cluster

- **Built.** `nextgen backup list`, `status` and `prune`, each given the target, a credential and the key file, and needing no server. `list` prints each volume's backups by tenant path and name, with times and sizes, and the store's own. `status --max-age` exits 1 when any newest backup is older, for a check that runs on another machine. `prune --keep N` forgets and prunes with a credential that may delete; with the cluster reachable it reads each volume's `backup_keep`.
- **Done when** (`scripts/backup-offline.sh`):
  - `PASS L7.1 list on a machine that has only the three things names every volume's backups and the store's own`
  - `PASS L7.2 status --max-age exits 0 while backups arrive and 1 once they stop, with the volume named`
  - `PASS L7.3 prune with the cluster's own credential is refused by the target; with the second credential it leaves keep backups, and the newest still restores`

### L8. The demonstration

`scripts/lose-the-machine.sh`, on two fresh machines given in `LOSE_A_SSH` and `LOSE_B_SSH` (their values come from `local.env` and are never printed). `scripts/lose-the-machine.sh fake` runs only the fake-node steps and needs no machine. The script refuses a machine that is marked live or has an installation. It never creates, starts or stops a machine. It uses test names, the test bed's authority and no real DNS credential.

- **The restore script.** `scripts/home-trial/restore-fresh.sh`, the steps of decision 3 as one command that prints each step as the person would type it, and stops before the lift.
- **Done when:**
  - `PASS D.0 the fake-node steps: backup-shapes, backup-fake, backup-plan`
  - `PASS D.1 the target runs on B and refuses a delete from the cluster's credential`
  - `PASS D.2 A is installed fresh; pg and its writer run; the plan of the app warned of nothing, because a target is declared`
  - `PASS D.3 on a period of one minute, three backups of home/pg-data and one of the store are at the target; get backup names the newest`
  - `PASS D.4 the target's files hold no row of the writer's and no secret's value; restic with a wrong key opens nothing`
  - `PASS D.5 the laptop holds the three things and nothing else: the key (its identifier equals the running one), the declarations, the target's address and credential`
  - `PASS D.6 the target stops answering: [stale] opens on home/pg-data and [store-stale] on the target within two periods of the last good backup; S seconds, measured`
  - `PASS D.7 the target answers again: the next run is good and both close; the writer's last acknowledged row before this backup began is N1, the first after it ended is N2`
  - `PASS D.8 the writer goes on to row N3; then A is destroyed: the installation purged, the volume group and its signatures removed, and A is not contacted again`
  - `PASS D.9 on B, with a wrong key: fetch brings nothing and says the key is not the one; an install under that key makes no volume and starts nothing, and R0112 says why`
  - `PASS D.10 on B, with the right key: install, fetch, secrets adopted (no value typed or printed), apply --recover with pg named to run`
  - `PASS D.11 pg-data is made from the newest backup; pg starts and replays; the writer is held and has written nothing`
  - `PASS D.12 the rows are 1 to K with no gap and N1 <= K < N2; rows K+1 to N3 are not there: the gap is stated as a count of rows and as seconds between the backup and the loss`
  - `PASS D.13 the plan of the lift names the writer; after the lift it signs in with the adopted password and goes on from K+1`
  - `PASS D.14 backup continue: B's first backup is good; before it, [other-writer] was open and nothing was sent`
  - `PASS D.15 the time to recover, from the install's first line to the writer's first acknowledged row, with each part's seconds`
- **If L0's shapes were wrong,** the corrections go into one release here, and the script is run again from clean.

### L9. The standing install's two apps

After L8, and only with a target and a credential from the owner. Decision 6 says what each app needs. `PASS L9.1` to `L9.3`: the raise to the release kept both apps' data; each app's volumes have a good backup at the owner's target; `backup status --max-age` runs from a second machine.

## Decisions

Each is new and the owner's to overturn. None waits for the owner: the recommendation is what is built.

### 1. A backup belongs to the volume. **New: for the owner to overturn. Design.**

- **What it names.** A volume. A database is backed up as its data volume, crash-consistent, and its dump volume is backed up the same way where there is one. The store itself is the second source, by its own timer. **Not built:** a database through a declared dump command.
  - *Why not the dump command.* It needs a process run for the platform inside a tenant's sandbox, with the database's credential and a network path. home-cluster.md's decision 18 says no process is run in an instance. The dump workload already does this as an ordinary workload, and its volume is now backed up like any other.
  - *Cost.* A crash-consistent copy of a database restores only under the same major version and architecture. The declarations pin the image, so the fresh machine runs the same one. Going back across a version, or before a bad migration, stays the dump's job (`scripts/restore-hold.sh`).
- **Where the policy lives.** Options: (a) fields of the volume, on by default; (b) a `backup` object that names a volume or selects volumes. **Recommended: (a).** The notes' second failure was data that moved out of a selection and lost its backup with no sign. A policy on the volume cannot be left behind by a selection, and a volume with nothing written is backed up. It is also one object fewer. *Cost:* a schedule shared by many volumes is written on each, or as a constant in the source.
- **With nothing set.** A volume is `on`. With no target declared the plan warns at every change that touches the volume, `status` counts it, and **no diagnosis opens.** A diagnosis is for a promise that broke; with no target, nothing was promised, and a first cluster does not start with a standing diagnosis. *To overturn:* open a diagnosis on every volume with no target. Cost: every one-machine trial shows it for ever.
- **The schedule.** A period, `backup_every`, from the newest good backup. Not a calendar. *Cost:* backups drift through the day.
- **The target.** One `backup_target` for the cluster, in the root tenant. *Cost:* a tenant cannot name its own. It can be added as a reference on the volume without changing what exists.
- **The retention.** `backup_keep` is declared and reported; the cluster does not delete (decision 2).
- **One writer.** For the decision row: `controller:backups` ([ADR 0004](../../../docs/adr/0004-one-writer-per-object.md)). For a repository: the node that holds the volume, one run at a time, ordered by the controller; and one store, checked at the target before each run (L6). *Cost:* one more command after a restore or a raise before backups go on; the raise script runs it.
- **What runs it.** The controller decides when and records what is known; the agent does the work. Rejected: a job workload (it cannot attach the volume, fact 8, and its failure is a restart diagnosis that says nothing of a backup's age); the agent on its own timer (nothing would notice a silent node, and a fake node could not show the schedule).
- **Good.** Finished, and held by the target: the node's run ended well, and the target then listed the backup by its identifier on a new connection. *Not checked:* that an application can use it. **Cost, stated plainly: a good backup here is one the target has, not one that was restored.** The demonstration restores one. A restore test on a schedule is the first thing left out ("What this plan does not cover").
- **The diagnosis.** Within one missed run: a run was due, and a whole period later no good backup is newer than that due time. On the wall clock, so a stopped control plane does not hide it.
- **What plan says.** L2's lines: no backup, declared off, turned off, the target deleted, the volume deleted, the class changed.
- **Departs from** nothing in the origin, which does not mention backups. It adds to [ADR 0006](../../../docs/adr/0006-volume-classes.md): Pinned's abilities are "None", and this uses a snapshot on the node for the length of a run. The snapshot is the provider's own means and is not offered to the workload.

### 2. The target is a restic repository, the cluster cannot delete from it, and the recovery key is the root key. **New: for the owner to overturn. Design.**

- **The tool.** Options: (a) the agent shells out to `restic`; (b) the build's own format, a sealed archive in pieces, with its own client for a bucket.
  - **Recommended: (a).** It sends only what changed, so a short schedule on a large volume is possible; (b)'s first version is a whole copy each run. Its repositories are read by a stock tool that will outlive this prototype: the owner means to rewrite the build, and real data should not sit in a format that dies with it. The node already shells out to `runsc`, `umoci`, `skopeo` and LVM.
  - *Cost.* One more binary on every node, at a version the install checks. Its cipher is not the baseline of [ADR 0018](../../../docs/adr/0018-p384-and-ml-kem-1024-crypto-baseline.md): that ADR is about key exchange and signatures between the system's parts, and this is data at rest under a symmetric key, but it is a second set of algorithms and the ADR should say so. Its key is symmetric, so the node that writes a volume's backups can also read them. Its cache takes disk on the node.
- **The protocol.** Options: (a) restic's REST server; (b) an S3-compatible bucket; (c) SSH to another machine.
  - **Recommended: (a) first.** It is the one common target that can refuse deletes (only locks may be removed), so root on a node, or a mistaken drill, cannot destroy the backups. It is one binary on the second machine. *Cost:* the owner runs a service; nothing rents one. (b) is the same code with another address and credential, and one more value of `protocol`; a bucket refuses deletes only where its provider has object lock.
- **The cluster's credential may not delete.** Options: (a) append-only, and a person prunes with a second credential from outside the cluster (L7); (b) the node forgets and prunes after each good backup.
  - **Recommended: (a).** The research notes' failure was silence; the next one is a compromised or mistaken cluster removing its own backups. *Cost:* the target grows until someone prunes; `view volume` says how many backups are beyond `backup_keep`, and nothing nags. Two credentials to keep.
- **What is encrypted with which key.** Every byte at the target, by restic, under a key for each repository. A volume's key is derived from the root key by HKDF over the tenant's path and the volume's name; the store's own repository has its own. The control plane derives them and sends a node only the keys of the volumes it holds, in memory, as it sends a workload's secrets. *Cost:* the root key now derives a fifth thing, and a node holds a derived key ([ADR 0029](../../../docs/adr/0029-secrets.md) gains text).
- **The recovery key is the secrets root key.** Options: (a) the root key; (b) a second key made for backups.
  - **Recommended: (a).** The design already has the owner keep one copy of it by hand, and a restore already asks for it. One key to keep, not two. L0b's check closes "nobody checks the hand copy". *Cost:* whoever holds the copy can read every secret as well as every backup. With (b), a lost root key would still lose every secret, so the owner would keep both.
- **What a person keeps.** Three things, and nothing else restores:
  1. **The recovery key**: the root key's file, one copy by hand, its identifier noted.
  2. **The declarations**: the home's folder (home-cluster.md, decision 12), which includes the `backup_target`.
  3. **The target**: its address, and a credential that may read. This is the "backup" of the owner's sentence: the volumes' repositories and the store's own, which holds the sealed secrets file.
- **A real target off the premises changes** the address and the credential, the time (a restore is bounded by the link, not the disk), money, and who can refuse a delete. It changes no code if it speaks the REST protocol, and one enum value if it is a bucket. The demonstration's target is on the second machine, which then also becomes the restored cluster: after the restore its backups go to its own disk, and the script says so.

### 3. A lost machine is restored as a fresh store with the saved declarations. **New: for the owner to overturn. Design.**

- **Options.** (a) A fresh store, the declarations applied again, secrets adopted from the backed-up sealed file, volumes made from their backups. (b) `nextgen restore` of the store's backup, then volumes replaced empty and filled.
- **Recommended: (a).** It is the owner's sentence ("the saved declarations"). It is the path every raise already takes and every release exercises, so it is tested weekly and not once a year. It works when the release has moved on since the backup; (b) opens only a store of its own release (fact 16). (b) stays, for getting history back on the same release.
- **The steps a person runs, in order** (`restore-fresh.sh` prints them):
  1. Put the recovery key on the fresh machine. `nextgen backup fetch` brings the store's newest backup. A wrong key stops here.
  2. Install, with `--secret-key` and the fetched `secrets.sealed` beside the new store as `secrets.adopt`. The node enrols, new.
  3. `secret adopt` for each tenant, as a raise does.
  4. `nextgen apply --recover --run <each database>` on the declarations: its plan names every volume made from a backup and every workload held. Apply.
  5. Wait: each volume is made from its newest backup; each database starts on its own.
  6. **Check, before the lift:** every restored volume names its backup and that backup's time; the gap from then to the loss is printed for each; each database answers; the app's own check passes where it has one (row counts, as home-cluster.md's 2.4 does). Nothing is lifted by a script.
  7. Lift: a changeset that names `hold: none`, whose plan says what starts.
  8. `nextgen backup continue`, once the lost machine is known to be gone.
- **Why the database is not held.** A held workload is never placed, so its volume is never made (fact 13). The volume is safe without a hold: it is not ready until the restore has finished, so nothing starts on half of it. The hold is for everything else: the app, its writers and its timed work, which must not run until a person has looked.
- **What happens to each thing.**
  - *People's secrets:* adopted by tenant path and name from the sealed file, at the highest version it holds. A value staged and never rolled cannot be told from the one that ran (recoverable.md, "What could go wrong", 3).
  - *The certificate and the ACME account:* adopted by the certificates controller by their mark, so nothing is ordered again, if the certificate was issued since A3.
  - *DNS records:* recognised by their ownership token and rewritten under the new store. The new machine's address differs, so each record changes. **In a drill beside a live cluster this must not happen:** the drill leaves the DNS credential unadopted and uses test names. A fresh store is not a held control plane; only `nextgen restore` holds.
  - *Identities:* all new. Tokens are made again. People sign in again. History stays in the store's backup and is not put back.
  - *The node:* a new enrolment. Nothing of the old node's key is used.
- **The time to recover is made of:** finding the three things; the install; the fetch and the adoption; the apply; each volume's restore, which is its size over the slower of the link and the disk; each database's replay of its log; the checks; the lift; and the first start of each app with its image pulled again. L8 prints each part. Only the restore grows with the data.
- **Cost.** History and identities are lost. A person must hold the declarations: they are not in the backup. Every sign-in session ends.

### 4. The bytes stay on the node; put and get are a separate slice. **New: for the owner to overturn. Design.**

- **Options.** (a) The agent reads the volume and writes to the target itself. (b) Volume put and get over the node's session, with the control plane sending to the target.
- **Recommended: (a).** A backup is as large as the volume and runs on a schedule. Through the session it would pass in 4 MiB frames through the process that holds the store, and the control plane would need the tool, the room and the time. With (a) the control plane carries an order and a report.
- *Cost.* A node holds the target's credential and its volumes' keys, and needs a path to the target. On a cluster with nodes in a lower trust tier that is a reason for a target for each tenant, later.
- **Put and get are still wanted,** for a person's own files: an owner's existing dump into a fresh dump volume, and the second app's few files. They are home-cluster.md's 3.3 and its task note, unchanged, with one correction: **they are no longer how a backup leaves or how a restore arrives**, so they wait for nothing here and nothing here waits for them. They take a node protocol version of their own after 13. They should be built after wave 2, because they touch `internal/session` and `internal/agent/agent`, which L1, L3 and L5 hold.

### 5. The demonstration. **New: for the owner to overturn. Code.**

As L8. Three choices in it:

- **Both the target and the restored cluster are on the second machine.** The brief gives two machines. *Cost:* the demonstration does not show a target that outlives both.
- **"Destroyed" is what a script may do:** the installation purged, the volume group and its signatures removed, the machine not contacted again. Deleting the machine itself is the supervisor's.
- **The wrong key comes first on the second machine,** so that a wrong key is shown to make nothing before the right key makes anything.

### 6. What this supersedes, and what the standing install's two apps need. **New: for the owner to overturn. Code.**

- **Superseded.**
  - home-cluster.md, slice 3.1: "the sealed control-plane backup and each app's dumps are copied to a target off the machine" by the dump workload's POST, with an age file for production's monitoring. L1 to L4 and L7 take its place. Its PASS lines 3.1.1 to 3.1.4 are met by D.3, D.4, D.6 and D.10 to D.13.
  - `scripts/home-restore-drill.sh` as the drill for a lost machine. It was changed and never run. It stays as the only drill of `nextgen restore`, and this plan does not run it. `lose-the-machine.sh` is the drill for a lost machine, and home-cluster.md's 3.5.4 means it.
  - recoverable.md's "Not in this plan": "adoption … of a volume from another machine". A volume made from a backup is that.
- **Not superseded.** recoverable.md's A1 to A4, B1 and C1: each is used. home-cluster.md's decision 7 (nightly dumps) and decision 18 (no process run in an instance). `scripts/restore-hold.sh`: a restore from a dump under the hold is still the way back across a version or a migration.
- **The first app** (a web app, its Postgres and its dump workload). Nothing in its declarations: both volumes are on by default. It needs: release 10 raised under it; restic on the node; room in the volume group for a snapshot; the owner's target; the key's hand copy checked. A shorter period on the data volume is one field.
- **The second app** (its data is files on a Pinned volume, with a backup loop and a one-shot restore job inside its own workload). Its volume is backed up by snapshot like any other. Its restore job goes: it lifts the hold by becoming the job, so a plain apply during it could start the app on half-restored files; a volume made from a backup has no such window. Its loop stays until one restore of that app from a snapshot has been shown, then goes.

## What could go wrong

1. **The diagnosis opens and nobody reads it.** The build has no way to tell a person anything; a diagnosis is seen by whoever runs `status` or `view`. This is the notes' failure with one step removed. **Guard:** L7's `backup status --max-age`, run from a second machine by whatever already watches the home. It also covers a control plane that is down, which opens no diagnosis at all.
2. **A crash-consistent snapshot is not what the application expects.** Postgres is built for it. An application that keeps state in memory and writes it without syncing is not. The sandbox's file cache is between the application and the disk; `home2-powercut.sh` showed acknowledged rows survive a real power cut, and L3.2 shows the same for a snapshot. Other applications are shown one by one (L9).
3. **No room for a snapshot.** A volume group filled by thick volumes cannot snapshot any of them. Every run fails, and [stale] says so with the figures. The standing install's free space was not looked at.
4. **A snapshot slows the writer.** While it stands, the first write to each region of the volume is copied. The run's length bounds it. Not measured.
5. **A drill writes into the live cluster's repositories.** Same tenant path, same name, same root key: the same repository and key. L6's one-writer check is the guard, and the append-only credential is the second. Both are new code; the independent check should attack this first.
6. **`newest` is not the backup wanted.** After a bad migration the newest backup holds the damage. `from_backup` takes an identifier, and `backup list` shows the times. The append-only target keeps the older ones.
7. **A restic version on a node that differs from the one that wrote the repository.** The install checks a floor. A fresh machine a year later installs a newer restic; restic reads older repositories, by its own promise, which was not tested here.
8. **The root key's hand copy is wrong or lost.** Then nothing restores. L0b's check and D.5 are the guard; they must be run on the standing install before real data, not only in the demonstration.
9. **Stale locks.** A killed run leaves a lock in the repository. The agent removes stale locks before a run; the REST server allows that under append-only. Shown by L3.3.
10. **A tenant renamed or moved.** The repository is named by tenant path and volume name, so the volume starts a new repository and the old backups are left under the old name. Rename is not built; the plan line for it is not written.
11. **A held workload's volume is backed up while a person restores a dump into it.** A good backup of half-restored data, which then counts as the newest. The controller orders no run for a volume while every workload that mounts it is held; a database that runs while its writers are held is still backed up. `from_backup` with an identifier is the way round a bad newest.
12. **L0's shapes are wrong.** They are written before the code that uses them. The plan allows one more release for it, at L8.
13. **Wall-clock due times are declared and unused today.** The runtime may not carry them yet; L1 finds out first, and says so before building on it.
14. **The store's backup holds the node key and the token hashes** and is now at a target. It is encrypted there; the cost is that the target's reader, with the recovery key, holds a node's key. That was already true of the directory target.

## What this plan does not cover

- **A restore test on a schedule:** a backup restored into a scratch volume and checked, so that "good" means "restores". The first thing to add.
- **A database through a declared dump command,** and continuous archiving of a database's log. The gap is one period.
- **A backup taken before a rollout,** and a rollout tied to it (the notes' forward-only migrations).
- **A target for a tenant,** a tenant's quota at the target, and who pays for the room.
- **Portable and Shared volumes.** Neither is made by a node today.
- **Telling a person:** any notice that leaves the cluster.
- **Pruning by the cluster,** a calendar schedule, a limit on a run's rate, and a pause for a metered link.
- **Restoring over data that is there.** A volume is made from a backup only where the node holds none of that name. Before a restore over live data, the volume is set aside first; the command for that with the app running is not designed.
- **Volume put and get** (decision 4).
- **A second node.** The volume's node is the one that runs its backups; nothing here moves a volume.
- **The declarations in the backup.** A person keeps them. The export bundle is left to a rewrite.

## What would change the documents

- **`docs/design.md`.** Volumes: a volume is backed up unless it says not, and each class says how. The control plane itself: "Backup is a timer" gains the push, the age diagnosis, and that the store's contents are encrypted at the target; "the plan warns when no external target is set" becomes true. Secrets: the root key derives the repositories' keys, and its hand copy can be checked. Still open: "Nothing moves a backup off the machine" and "A dump is put back by hand" close in part.
- **ADR 0006.** Backup as something every class answers; Pinned's snapshot for the length of a run.
- **ADR 0018.** A second set of algorithms, for data at rest at a backup target.
- **ADR 0029.** A fifth derived key; a node holds a derived key for each volume it holds.
- **ADR 0030.** The first wall-clock due time; a backup's step record.
- **`CONTEXT.md`.** Backup, Backup target, Recovery key (the root key, by another name: one term should be chosen), Good backup. "Restore" is on Adopt's Avoid list as "that brings back a whole store"; a volume "made from a backup" is the wording used here for that reason.
- The design's Bucket is "reached over the network with credentials", with an outside service as a provider. A backup target may be a bucket with an outside provider, not a kind of its own. This plan makes it a kind because the bucket kind is not built. For the rewrite.

## Not verified

- No code was run. Every fact under "What exists today" is from reading at `9be6143`.
- **restic and its REST server were read about, not run.** From their documentation: `restic backup --json` ends with a summary that carries the backup's identifier; settings can be given in the environment; in append-only mode the REST server refuses every delete but a lock's; `forget` and `prune` need a credential that may delete. Not checked: which restic version the nodes' distribution ships and whether it is new enough; how the REST server reaches the second machine (a package, a release file checked by its hash, or built from source on the laptop); restic's memory and cache on a 4 GiB machine; its speed.
- **That an LVM snapshot of a mounted thick volume works on the test machines:** the kernel module, the free space in each volume group, and that the node's labelling and adoption code (recoverable.md, A1) ignores a snapshot. The adoption code was not read for how it lists candidates.
- **What the sandbox's file cache holds at the instant of a snapshot.** The claim rests on `home2-powercut.sh`'s result for a power cut, not on reading runsc's settings: none are set for file access in `internal/agent/sandbox`.
- That `install.sh install` on a machine with no earlier store starts under a given key with `secrets.adopt` beside the new store. `install.sh fresh` does this on the same machine; the plain install path was read for its flags only.
- That the controller runtime carries a `wall` due time. The declaration's check accepts the word; no controller uses it.
- That what-if carries a new controller without work (L1.9).
- Whether `volume replace --empty` can be run on a volume that is present, and so whether "set aside first" has a command today.
- The brief's statement that the store's backup has "a warning when it has no outside target" was checked and **not found** in the code (fact 3).
- The standing install: its volume group's free space, its two apps' declarations and the second app's file format were not read. They are private and on a machine this plan did not touch.
- The next free codes. At this commit the highest declared are R0115, P0523 and Q0104.
- `docs/design.md` and the ADRs were searched for backup, restore and the root key and read in those places, not read through.

## Build log: L0b

Built on `46bfec0`, release 8. One builder, in its own worktree, on the laptop only; nothing committed. No seed, release or node protocol change. Kept short on the owner's word ("dont over test, we are going to rewrite this anyways").

### What was built

- `internal/restic` (new): `Find` (restic on PATH or a given path, refused below 0.16.4), and a `Client` with `Ensure` (make the repository if it is not there; a repository that does not open under the key is a wrong key, and nothing is made), `Backup` (one directory, with tags, run in the directory over "."), `Snapshots`, `Restore` (into an empty directory, with restic's `--verify`), `Unlock` (stale locks) and `Forget` (`--keep-last N --prune`). A failure is an `*Error`: one line of fixed words by kind, with no file name, contents, address or credential. `errors_test.go` tells real stderr of restic 0.16.4 and 0.19.1 apart.
- `internal/secrets/backupkey.go` (new): `BackupRepoKey(root, tenantPath, name)`, `BackupStoreKey(root)` and `BackupKeyID`, with a fixed test vector computed by a second implementation (`backupkey_test.go`). No existing file was edited.
- `cmd/nextgen/backup_restic.go` (new): `nextgen backup key check --secret-key FILE [--dir D] [--tenant P --volume N | --store]`, and `nextgen backup try init|push|list|restore|unlock|prune`, the slice's test bed, which L3's `agent backup` and L7's commands replace. Both are put in front of the existing `backup` mode by an `init` in the new file, since `restore.go` is held by another slice.
- `scripts/restic-wrapper.sh` (new; the brief's name for the plan's `backup-restic.sh`): on this machine, against rest-server on loopback in append-only mode with `--private-repos`. Without restic or rest-server it prints SKIP and exits 0.

### Facts the diagnosis rests on (run, not read)

- **Version.** Ubuntu 24.04 ships restic 0.16.4 (Launchpad: `0.16.4-2ubuntu0.24.04.3`, noble-updates). It has `backup --json` with a summary that carries `snapshot_id` and `data_added`, `snapshots --json`, `restore --target --verify`, `unlock`, `forget --keep-last --prune --group-by`, `--tag`, `--host`, and `RESTIC_REPOSITORY_FILE`, `RESTIC_PASSWORD_FILE`, `RESTIC_CACERT`, `RESTIC_CACHE_DIR`. It has no `RESTIC_REST_USERNAME`: the credential goes in the repository's URL. 0.16.4 exits 1 for every failure; 0.17 and later give 10 (no repository), 11 (locked) and 12 (wrong key). The wrapper reads both. Binaries used: restic 0.16.4 and rest-server 0.15.0 from their GitHub releases, each checked against its release's SHA256SUMS (the signature on SHA256SUMS was not checked), and Homebrew's restic 0.19.1.
- **The REST server** is not packaged for Ubuntu 24.04 (no `rest-server` or `restic-rest-server` source on Launchpad); a test or a node gets the release binary checked by hash. Its htpasswd takes bcrypt and `{SHA}` only; `openssl passwd -5` and `-apr1` lines are refused (401).
- **Append-only refuses a delete under the cluster's credential.** A plain HTTP DELETE of a snapshot file: 403. `forget --prune` through the wrapper: "the target refused the request (HTTP 403)", both backups still listed (L0b.7). restic 0.16.4 retries the 403 for about 60 s first; 0.19.1 gives up in 2 s. Removing a stale lock is allowed (0.16.4 `unlock` removed one left by a cut run).
- **How the key reaches restic.** The repository's URL with the credential, and the key as 64 hex digits, each go down a pipe the child inherits as fd 3 and fd 4; restic is pointed at them by `RESTIC_REPOSITORY_FILE=/dev/fd/3` and `RESTIC_PASSWORD_FILE=/dev/fd/4`. The child's environment is built, not inherited. So nothing secret is in its arguments, its environment, a file or a log. L0b.4 samples `ps -axwwE` every 50 ms: 70 to 160 samples caught restic with its environment and none held a secret; restic's temporary folder was empty afterwards; no file at the target, in the cache or in the server's log held the credential, the root key or a repository key.
- **Failures told apart, through the wrapper** (exit, words):
  - wrong key: exit 1 (12 on 0.17+), "Fatal: wrong password or no key found" -> "a wrong key";
  - no repository: exit 1 (10), "<config/> does not exist" -> "holds no repository at this address";
  - wrong credential: 401 -> "refused the credential (HTTP 401)";
  - target refuses or no route: the wrapper dials the target before restic runs, because 0.19.1 retries a refused connection for minutes -> "could not be reached";
  - cut mid-run: 0.16.4 retries for about 100 s, then "connection refused" -> "could not be reached";
  - full target (`rest-server --max-size`): 507 after about 50 s of retries -> "the target is full (HTTP 507)";
  - silent target (server stopped with SIGSTOP): restic waits forever -> the wrapper's deadline stops it, "did not finish in the time given ... may be silent".
  The full, cut and silent cases were run once by hand on 0.16.4, not in the script, because each takes a minute or more. On 0.19.1 the full target failed in 1 s with the same words. A cut mid-run was still retrying after 4 minutes when it was stopped, so on 0.17 and later a cut mid-run ends at the wrapper's deadline, as a silent target does.

### The derivation

`base = HKDF-SHA-256(root, info "nextgen backup repositories v1")`; a volume's key = `HKDF-SHA-256(base, info "volume" 0x00 len16(path) path len16(name) name)`; the store's = `HKDF-SHA-256(base, info "store")`; no salt, 32 bytes each. len16 is a two-byte big-endian length, so no two pairs share an info. Inputs are the tenant's path and the volume's name, not identities (recoverable.md, fact 9). Each output is a PRF output under its parent: a leaked volume key gives neither the base nor the root key (that means inverting HMAC-SHA-256), so it gives no other volume's key and no secret. The base is a separate step so that a control plane can keep it in place of the root key, as it keeps its other derived keys. Not built: a `(*File)` method that holds the base. L1 or L3 adds it to `derived` in `file.go` when the control plane first needs it.

### For the owner: a separate recovery key, or the build's own format

**A separate recovery key.** With the root key as the recovery key, one hand copy restores everything, and whoever holds that copy can read every secret and every backup. A separate key for backups (b in decision 2) would let the owner hand backup access to someone, or to a second machine running `backup status`, without giving them the cluster's secrets. It would not lighten what the owner keeps: the store's own backup holds the sealed secrets file, so a restore still needs the root key, and losing either key loses something. So (b) means two keys to keep and check, against (a)'s one. The check built here (`backup key check`) would check both the same way. Changing later is cheap while there are few backups: the derivation's IKM becomes the second key, and every repository starts anew under it.

**The build's own format.** restic's cipher (AES-256 in counter mode with Poly1305-AES, keys wrapped under scrypt) is outside ADR 0018's baseline, which covers key exchange and signatures between parts. A format of the build's own could use the baseline's choices and the same AEAD the secrets file uses, with one set of algorithms to review. It would cost a client for chunking and deduplication (without it every run is a whole copy: L0b.1's second run sent 4 KB of 16 MB with restic), a pruning tool, and a format that a stock tool cannot read once this prototype is gone. The plan's recommendation stands and is what was built: restic, under a key derived from the root key. ADR 0018 should say that data at rest at a backup target uses restic's algorithms.

### Results

From `experiments/first-build`:

- `RESTIC=<restic 0.16.4> REST_SERVER=<rest-server 0.15.0> bash scripts/restic-wrapper.sh`: `PASS all steps`, with L0b.1 at 4183 bytes against 16912062, L0b.4 89 samples, L0b.7 refused after 57 s.
- `REST_SERVER=<rest-server 0.15.0> bash scripts/restic-wrapper.sh` (restic 0.19.1): `PASS all steps`, L0b.7 refused after 2 s.
- `go test ./internal/restic ./internal/secrets`: ok. `gofmt -l cmd internal`: nothing.
- `RESTIC=<restic 0.16.4> REST_SERVER=<rest-server 0.15.0> scripts/precheck.sh scripts/restic-wrapper.sh`, NEXTGEN unset: build 2 s, vet 1 s, imports, stage1 64 s, stage1-symlink 65 s, restic-wrapper 89 s, `PRECHECK PASS`.

### Breaks

All were run through the script and each failed at its own step. The one the owner asked for: **the derivation ignores the volume name** (the name dropped from the info). L0b.5 fails with "pg-data and pg-dump have one key", and the unit test fails. Also tried, each failing where it should: the wrong summary field (L0b.1); backing up the absolute path (L0b.2); a plain copy staged in the cache (L0b.3); a wrong-key failure returned as success (L0b.4, "restic ended well and did not say what it made"); the key in the child's environment (L0b.4, "a secret is in the process list"); key check naming the file's path (L0b.6); key check that skips the comparison (L0b.6); a refused prune returned as success (L0b.7).

### Differs from the plan

- **`nextgen status` does not print the running key's identifier.** That means editing `internal/api/server.go` or `cmd/nextgen/server.go`, which other slices hold. In its place, `backup key check --dir D` reads the store's `secrets.sealed`, compares the key it names and opens its check value with the key given. That needs read access to the store's directory, so on the server, not from the laptop. Adding the identifier to status is left to whoever holds the server's files.
- The script runs on the laptop, not a Linux machine, as the brief says. It is `restic-wrapper.sh`, not `backup-restic.sh`.
- L0b.7 (append-only refuses a prune) is added beside the plan's six lines. `RESTIC_WRAPPER_PRUNE=0` leaves it out.
- The wrapper refuses `http://` except to a loopback host.

### Not verified

- Linux: the fd-3/fd-4 pipes as `/dev/fd/N` (Linux reopens a pipe through `/proc`, which is expected to work and was not run), `ps e` sampling, and restoring owners as root.
- The REST server over TLS with a private CA (`RESTIC_CACERT`).
- The signature on the release SHA256SUMS files.
- restic's memory and cache on a 4 GiB machine, and its speed.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** Secrets reach restic down inherited pipes named in the environment (`RESTIC_*_FILE=/dev/fd/N`), not as values in the environment.
2. **New: for the owner to overturn (design).** The key derivation in two HKDF steps through a base, with length-prefixed path and name, and the labels above. Once backups exist, changing it means new repositories.
3. **New: for the owner to overturn (code).** A fixed restic host name, "nextgen", so that a fresh machine finds earlier backups as parents.
4. **New: for the owner to overturn (code).** The wrapper dials the target before each run, so a refused or routeless target is told at once.
5. **New: for the owner to overturn (code).** The commands are put into the `backup` mode by `init` in the new file, not by editing `restore.go`. Fold them in when that file is free.
6. **New: for the owner to overturn (design).** A repository's address is the caller's to give. How it is named per tenant path and volume is left to L3 and L6.

### For the ADRs and `CONTEXT.md`

ADR 0029: "The root key derives, through a base under its own label, one key for each volume's backup repository (by tenant path and volume name) and one for the store's own; a node is given only the keys of the volumes it holds." ADR 0018: "Data at rest at a backup target is encrypted by restic, with its own algorithms, outside this baseline." `CONTEXT.md`: no new term from this slice.

### Invariants the steps prove

1. A repository opens only under the key derived from the same root key, path and name. Another key opens nothing and writes nothing (L0b.4, L0b.5).
2. No secret reaches the process list, a file or a line (L0b.4).
3. The cluster's credential cannot delete a backup (L0b.7).

### The feature-table sentence

"Each volume's backups have their own restic repository under a key derived from the root key by tenant path and volume name; the wrapper keeps every secret out of the process list and tells a wrong key, a missing repository, a refused credential, an unreachable, full or silent target apart."

## Build log: L4

Built on `964d386`, release 10. One builder, in its own worktree, on the laptop only; nothing committed. No seed, release or node protocol change. Kept short on the owner's word: the plan's five lines, one break, and the rest listed.

### What was built

- `nextgen backup push --from BACKUP --dir STORE --target URL --credential FILE --secret-key FILE [--cacert F] [--restic P] [--cache D] [--timeout D]` (`cmd/nextgen/backup_store.go`, new). It refuses on a held control plane (the store's `restored` marker says held, or does not parse) and then writes nothing. Otherwise it checks the backup whole under the root key (the MANIFEST names this key, its MAC verifies, every file matches it and nothing else is beside it), makes the store's repository if it is not there, sends the directory through `internal/restic` under `secrets.BackupStoreKey`, asks the target for the list again and finds the backup by its identifier, and writes `backup.last`. Every failure after its flags are read is written to `backup.last` as not ok, with one line, and exits 1.
- `nextgen backup fetch --target URL --credential FILE --secret-key FILE --to DIR [--id ID] [--cacert F] [--restic P] [--timeout D]`, same file. It needs no server and no store. A wrong key stops at the target's first answer, before anything is made; the line names the root key's identifier and the store key's and says it is not the key that made the backups. With the right key it restores the newest backup tagged `nextgen-store` into a scratch directory beside `--to`, checks it as push does, and only then renames it to `--to`. restic's cache is a temporary directory, removed. `--to` must not exist.
- `internal/restore/backuplast.go` (new): `BackupLast`, `ReadBackupLast` and `WriteBackupLast` (the interface with L1, written by rename and synced, mode 0644), and `(*Backup).VerifyAll`.
- `cmd/nextgen/restore.go`: `runBackup` dispatches `push` and `fetch`; the usage lists them.
- `scripts/home-trial/backup.sh`: a second target, `--repo URL` with `--credential` (defaults `NEXTGEN_BACKUP_REPO`, `NEXTGEN_BACKUP_CREDENTIAL`, `NEXTGEN_BACKUP_CA`, `NEXTGEN_RESTIC`), and `--target` now defaults to `NEXTGEN_BACKUP_TARGET`. Either or both may be set. The last stage runs `nextgen backup push` on the sealed staging copy, after the directory copy is checked and named. With no `--repo` the run says "the backup has not left the machine" and exits 0, as before. With neither it makes nothing and says so. A failed push fails the run after the directory's backup is made and pruned. `stat`, `head -n -N` and `mv -T` have BSD fallbacks so the script runs on the laptop; on Linux the GNU commands run as before.
- `scripts/home-trial/nextgen-backup.service`: the condition passes when either target is set; with neither, the run is skipped, as today, and prints one line: "no backup made: no backup target is set ... The store is on this machine only." `ExecStart` no longer passes `--target`; backup.sh reads both targets from the environment, so a line left out of `backup.env` is the same as an empty one.
- `scripts/store-backup.sh` (new; the brief's name for the plan's `backup-store.sh`).

### backup.last

One JSON line in the store's directory: `time` (the run's end), `index` (the MANIFEST's `log_last`), `id` (the backup's identifier at the target, empty when not ok), `ok`, `error` (one line, empty when ok), and `good_time` and `good_id`, the newest good run's, carried over a failed run so that a failure does not hide how old the newest good backup is. The `error` is the wrapper's fixed words or a refusal of push's own; it holds no address, credential or key. It is written only by a run that tried the target: not with no target off the machine, and not on a held control plane.

### Results

From `experiments/first-build`, with `RESTIC` and `REST_SERVER` set to the binaries L0b checked (restic 0.16.4 and rest-server 0.15.0, from their releases, each checked against the release's SHA256SUMS):

- `RESTIC=<restic 0.16.4> REST_SERVER=<rest-server 0.15.0> bash scripts/store-backup.sh`: `PASS all steps`, about 20 s:
  - `PASS L4.1 one run of the timer's unit: the target lists the store's backup, and backup.last names it`
  - `PASS L4.2 fetch on another directory with the key: the files match the MANIFEST and its MAC verifies`
  - `PASS L4.3 fetch with another key: nothing is written, and the line names the key's identifier and says it is not the one`
  - `PASS L4.4 the target unreachable: the unit fails, backup.last says not ok with one line, and the local backup is still made`
  - `PASS L4.5 with no target declared the run makes its local backup as today and says the backup has not left the machine`
  - and three lines beside them, each checked: with no directory target the staging copy is pushed and removed; the push refuses on a held control plane (the marker the restore of L4.2 wrote), and `backup.last` and the target do not change; no output of the unit, `backup.last`, the target's log or its files hold the credential or the root key. L4.1 also shows a marker in a volume's name and a secret's value, plain in the local backup, in no file at the target. L4.2 also restores the fetched backup with `nextgen restore`, which checks the MAC first.
- The same with Homebrew's restic 0.19.1: `PASS all steps`.
- The first push of a 1.2 MB store sent 1196107 bytes; the second, seconds later and with no parent (each run backs up a new staging path), 6933.
- `RESTIC=<restic 0.16.4> REST_SERVER=<rest-server 0.15.0> scripts/precheck.sh scripts/store-backup.sh`, NEXTGEN unset: build 3 s, vet 0 s, imports, stage1 69 s, stage1-symlink 74 s, store-backup 20 s, `PRECHECK PASS`.
- `gofmt -l cmd internal`: nothing. `go test ./internal/restic ./internal/secrets`: ok.

### The break

The push stage removed from backup.sh (its `"$bin" "${pa[@]}"` line made a no-op). The script failed at its first step: `no backup.last in the store's directory`. Restored, it passed.

### Differs from the plan

- **The target is not the declared `backup_target`.** Release 10 refuses a valid one at plan (P0525) until L1. The timer reads the target from `/etc/nextgen/backup.env`: the store's repository's whole address, a credential file and a CA file.
- **Push sends the staging copy, not the directory target's.** They are the same bytes, since the directory copy was checked against the sealed MANIFEST, but only this user can write the staging copy, and a directory target may be another device that others write.
- **Runs on macOS, not a Linux machine**, as the brief says: the unit's lines are run by the script, not by systemd, with the test install's paths added to the command (on a machine set up by `install.sh` they are backup.sh's defaults).
- Go commands take the target as `--target URL`, the plan's word; backup.sh takes it as `--repo URL`, since its `--target` already means the directory.

### Not verified

- **Linux.** backup.sh's edits were not run on Linux; the GNU commands are the ones that ran before, by construction. Not run: systemd's own reading of the new `ExecCondition`, a run as root with no `HOME` (restic's cache is given as `/var/lib/nextgen/backup-cache` for that reason), `backup-drill.sh`, `cp-shown.sh` and `home-restore-drill.sh`, which call backup.sh with `--target`.
- A target over TLS with a private CA (`--cacert`); a silent target (push stops restic after 30 minutes, past the timer's period); a full target; a push killed half way (no `unlock` is run before a push).
- L1's reading of `backup.last`.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design).** Until L1 accepts a `backup_target`, the store's own target is set on the machine in `backup.env`, not declared in the store. Once one is declared, push could read it from the store; the credential would then come from a secret the timer opens with the root key.
2. **New: for the owner to overturn (design).** `backup.last`'s fields as above, with `good_time` and `good_id` carried over a failure, written only by a run that tried the target. L1 reads it; the fields are its to change while neither has merged.
3. **New: for the owner to overturn (code).** `NEXTGEN_BACKUP_REPO` is the store's repository's whole address (for a REST server with private repositories, `https://host/USER/store`). How volumes' repositories are named beside it is L3's and L6's.
4. **New: for the owner to overturn (code).** Push sends the staging copy (above), and checks the MAC and every file again before it sends.
5. **New: for the owner to overturn (code).** Tags on each store backup: `nextgen-store`, `made-<time>`, `log-<index>`, `key-<root key id>`. No store identity: L6's one-writer check will want one.
6. **New: for the owner to overturn (code).** With no target at all, each hourly run is skipped and says so in the journal, one line a run.
7. **New: for the owner to overturn (code).** `ExecStart` passes only `--secret-key`; backup.sh takes both targets from the environment.
8. **New: for the owner to overturn (code).** backup.sh has BSD fallbacks for three commands, so it runs on the laptop.

### For others' files

- `scripts/home-trial/install.sh:499` (L3 holds it) writes only `NEXTGEN_BACKUP_TARGET=` into a new `backup.env`. It could write the three new names, empty, with a line on each, and check restic when `NEXTGEN_BACKUP_REPO` is set. Until then the owner adds them by hand.
- `docs/design.md`, "Backup is a timer": the store's backup can now leave the machine, encrypted at the target; "the backup is not encrypted" holds only for the directory target; with no target the timer says so (a volume's warning at plan is L2's W0302).

### For the ADRs and `CONTEXT.md`

ADR 0029: "The store's own repository at the backup target is opened by a key derived from the root key; `nextgen backup fetch` brings the newest store backup back with the target, a credential that may read, and the root key alone." `CONTEXT.md`: no new term (`backup.last` is a file).

### Invariants the steps prove

1. The store's backup at the target opens only under the key derived from the root key that made it; another key writes nothing (L4.3).
2. A held control plane sends nothing off the machine (the push's refusal).
3. A backup that does not reach the target fails the unit and says so in `backup.last`, and the local copy is still made (L4.4).
4. Nothing of the store's contents is readable at the target (L4.1's marker).

### The feature-table sentence

"The store's own backup leaves the machine each hour: backup.sh sends the sealed backup through restic to an append-only REST target under a key derived from the root key and writes backup.last; `nextgen backup fetch` brings the newest back on any machine with the root key; with no target the timer says the backup has not left the machine."
## Build log: L7

Built on `964d386`, release 10. One builder, in its own worktree, on the laptop only; nothing committed. No seed, release or node protocol change. Kept short, as the owner asked: the PASS lines, one break, and what was not run.

### What was built

- `cmd/nextgen/backup_offline.go` (new): `nextgen backup list`, `status`, `prune` and `fetch`, each given the repositories' addresses, a credential file and the root key's file, and needing no server. Put in front of the `backup` mode by an `init`, as L0b's commands are, since `restore.go` is L4's.
  - `list` prints each repository's backups, oldest first, by tenant path and volume name (`volume root/home/pg-data: 3 backups, the newest ID taken TIME, AGE old`), and the store's own (`the store's own: ...`); under each, one line per backup with its identifier, time, size and tags. A repository the target does not hold is listed as having no backups. It exits 1 if any repository could not be read.
  - `status --max-age D` prints `ok` or `STALE` for each, and exits 1 when any newest backup is older than D, when any has none, or when any could not be read; its last line names each stale one.
  - `prune --keep N` forgets every backup but the newest N of each repository and prunes. It stops at the first refused delete or refused credential, saying so, and leaves the rest untried. After each prune it lists the repository again and fails unless exactly N are left and the newest is the one that was newest. `--from-cluster` (with `--dir`, or `--server` and `--authority`) reads each volume's `backup_keep` from the cluster first, by the same read as `nextgen get volume NAME --tenant T --field backup_keep`, before anything is deleted; a volume the cluster does not hold, and the store's own, take `--keep`.
  - `fetch --repo ... --id ID|newest --to D` restores one backup into an empty directory with restic's check of every file. With no `--repo` the words go on to the `backup` mode behind it, where L4's store fetch will be.
- `internal/restic`: one field added to `Snapshot`, `Summary` (restic 0.17 and later keep it in each backup); no existing function changed. New file `sizes.go`: `Size` (`stats --json --mode restore-size ID`, for restic 0.16, which keeps no summary), `SnapshotSize` (the summary where there is one, else `Size`) and `Newest`.
- `scripts/backup-offline.sh` (new): on this machine, against two rest-server processes over one directory on loopback, each with `--private-repos`: A in append-only mode with the cluster's credential, B without it and with a second credential. Backups are written through A by L0b's `backup try push`, standing in for the node's run (L3) and the store's push (L4). Without restic or rest-server it prints SKIP and exits 0.

### Results

From `experiments/first-build`, with `REST_SERVER=<rest-server 0.15.0>`:

- `bash scripts/backup-offline.sh` (restic 0.19.1): `PASS all steps`. L7.2 with `--max-age 20s`: exit 0 in 5 rounds; exit 1 naming `root/home/pg-data` alone 26 s after its last backup. L7.3: the refused prune ended in 4 s.
- `RESTIC=<restic 0.16.4> bash scripts/backup-offline.sh`: `PASS all steps`; the sizes came from `stats` and matched; the refused prune ended after 62 s of restic's retries.
- `go test ./internal/restic`: ok. `gofmt -l cmd internal`: nothing.
- `scripts/precheck.sh scripts/backup-offline.sh`, `NEXTGEN` unset: build 3 s, vet 0 s, imports, stage1 55 s, stage1-symlink 65 s, backup-offline 95 s, `PRECHECK PASS`.

The PASS lines, as printed:

- `PASS L7.1 list on a machine that has only the three things names every volume's backups and the store's own (3 volumes and the store, 3 backups each, each with its time and the size of its files; a declared volume never backed up is listed as having none; a clean environment, no server or token given)`
- `PASS L7.2 status --max-age exits 0 while backups arrive and 1 once they stop, with the volume named (--max-age 20s: 0 in 5 rounds; exit 1 naming root/home/pg-data alone 26 s after its backups stopped, the others still arriving)`
- `PASS L7.3 prune with the cluster's own credential is refused by the target; with the second credential it leaves keep backups, and the newest still restores (refused, nothing removed; then pg-data kept 3 and pg-dumps 2 by their backup_keep read from the cluster, files and the store 2 by --keep; each newest stayed; pg-data's newest restored, 9 files with the SHA-256 they had)`

### The break

**`status` that does not compare the age** (the `maxAge` case made false): L7.1 passes, and L7.2 fails with "pg-data's backups stopped 70 s ago and status still exits 0: ok volume root/home/pg-data: the newest backup ... 1m8s old". Restored, and the script passes again.

### Differs from the plan

- **The person gives each repository's address**: `--repo PATH/NAME=URL`, `--repo store=URL`, or a file of such lines (`--repos`). How a repository is named by tenant path and volume is L3's and L6's; when it is fixed, `list` can take one target address and the declarations' volumes. Until then, "the target's address" of the three things is that list.
- **`fetch`** was in the slice's task and not in the plan's line; it is built for a volume's repository, and is how L7.3 shows the newest still restores.
- The script runs on the laptop, not on a test machine.

### Not verified

- Linux; a target over TLS with a private authority (`--cacert`); `--from-cluster` over `https` with `--server` and `--authority` (only `--dir` on loopback was run).
- `list` on restic 0.16 runs `stats` once for each backup: not timed on a repository with many backups.
- A prune while the node writes the same repository (restic's exclusive lock), and a silent target under `status` (the wrapper's deadline, `--timeout`, 5 minutes by default).
- Clocks that differ: an age is the checking machine's time less the time restic wrote on the node.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design).** Until L3 and L6 name repositories, a person gives each repository's address.
2. **New: for the owner to overturn (design).** The second credential is a second rest-server process over the same directory, without `--append-only`: rest-server's append-only mode is for the whole server, so one process cannot give one credential the right to delete and refuse it to another. In a home, the owner runs it on the target's machine and reaches it alone.
3. **New: for the owner to overturn (design).** `status` exits 1 for a repository with no backup and for one it could not read, not only for an old one: each is a backup that may have stopped, and a check run by cron treats them the same.
4. **New: for the owner to overturn (design).** With `--from-cluster`, a volume the cluster does not hold, and the store's own (which has no `backup_keep`), take `--keep`; with no `--keep` they are left as they are.
5. **New: for the owner to overturn (code).** `prune` stops at the first refused delete, and checks after each prune that the newest backup stays and exactly N are left.
6. **New: for the owner to overturn (code).** A backup's size in `list` is the size of its files (restic's `total_bytes_processed`, or `stats --mode restore-size` on 0.16), not what it added at the target.
7. **New: for the owner to overturn (code).** A tenant path not starting at `root` is read under it, so `home/pg-data` and `root/home/pg-data` derive one key.
8. **New: for the owner to overturn (code).** `fetch` with `--repo` is this file's, and without it goes to the `backup` mode behind it (L4's store fetch). The two should become one command when both have merged.
9. **New: for the owner to overturn (code).** `--from-cluster` reads through `cli.Get` in the same process. The CLI takes `NEXTGEN_TOKEN` out of the environment at its first read, so it is put back for each volume's read and taken out after. A read of several objects with one resolved connection, in `internal/cli`, would be cleaner.

### For the ADRs and `CONTEXT.md`

`docs/design.md` ("Backup"): "With no cluster, a person lists every volume's backups and the store's own, checks from another machine that none is older than an age (`nextgen backup status --max-age`, exit 1 naming each one), and prunes with a credential the cluster does not hold." ADR 0029: nothing new. `CONTEXT.md`: no new term from this slice.

### Invariants the steps prove

1. The cluster's credential removes no backup: a prune under it is refused and every backup stays (L7.3).
2. A prune leaves exactly the number kept, and the newest backup of each repository stays and restores (L7.3).
3. `status` exits 0 only while every named repository has a backup newer than the age (L7.2).

### The feature-table sentence

"With only the recovery key, the target's addresses and a credential, a person lists every volume's backups and the store's own, has a check on another machine exit 1 naming any volume whose newest backup is too old, and prunes with a second credential, which the cluster does not hold; the cluster's own is refused."
## Build log: L2

Built on `964d386`, release 10, node protocol 14. One builder, in its own worktree, on the laptop only, with no node: nothing here takes a backup, it only reads what plan, view and status say. Nothing committed. No seed, release, pin or node protocol change, and no new controller. Kept short on the owner's word of 12 December.

### What was built

- **Plan** (`internal/admission/backups.go`, new). On any changeset that touches a volume or the target:
  - a volume backed up to the target: a line under it with the target's address, its repository, the period and how many good backups are wanted, and that the cluster removes none;
  - a volume with `backup: on` and no target: `warning[W0302]`, at every put of it. The data will be on one disk only, and the store's own backup does not leave the machine either. The warning names the two ways on;
  - a volume declared off: "not backed up: the volume says backup: off";
  - backup turned off on a backed-up volume: how many backups the target holds (the `volume_backup` row's `listed`, or 0 when none is recorded), in which repository, that they stay and that no new one is made;
  - a volume deleted: its backups stay at the target, and the repository is named; with no target, that no backup of it is kept anywhere;
  - a class other than pinned: a warning that the class has no way to be backed up yet, with the backup fields as declared. A change of class is refused anyway (R0301, R0305), and plan prints warnings with refusals;
  - the target put: how many volumes it backs up, in every tenant, and how many say off; an address change says where the old backups stay;
  - the target deleted while a volume of any tenant is backed up to it: refused, R0904, naming each volume by tenant path. With none, the delete is accepted and the line says the backups stay;
  - while `controller:backups` is not declared in the store, each backed-up line is followed by "nothing takes a backup yet". This closes the shapes slice's shortcut, "plan prints nothing for what is accepted and inert", for a volume's backup fields. The line goes away by itself once L1 seeds the controller.
- **Hooks in files of packages this slice holds:** `evaluate.go` calls `checkBackups` beside `checkVolumes`, appends its lines under volumes and the target, and lets a `backup_target` be deleted (it was not in the delete list). `api/server.go` registers `GET /v1/view/volume` and adds the figures to `status`. `cli/nodes.go` sends `view volume` to the new file.
- **`view volume NAME --tenant T`** (`internal/api/backups.go`, `internal/cli/backups.go`, new): class, size and node; backup on or off, period, keep, target and repository, or why nothing backs it up; the newest good backup from the `volume_backup` row, or none; the next due time (wall clock, from `due_ms`) or why none is due; failures in a row and the node's last line; "made from backup" when set.
- **`status`** gains `backup_target` (the address, or none), `volumes_backed_up`, `volumes_backup_off` and `volumes_no_target`, over every tenant's live volumes.
- **`scripts/backup-plan.sh`** (new).

### Differs from the plan, and why

- **L2.2, L2.3, L2.4 and the backed-up count of L2.6 need a target in the store, and release 10 refuses a valid one (P0525)** until L1 lifts it in `admission/shapes10.go`, a file another builder holds. On this tree those rows print `GAP` with that reason and the script passes. Every row was run in full against a binary built from a scratch copy of this tree with that one refusal turned off (`if !refused && false`), outside the worktree. The copy is gone. Once L1 merges, the script runs every row on its own.
- **"How many backups the target holds"** is the controller's last count (`volume_backup.listed`). Nothing writes that row before L1, so plan says 0 and "none has been listed yet". Plan does not ask the target itself.
- **"View volume says the newest good backup and the next due time"** is shown through the server only in its "none" form, since no row can be written yet. The form with a row was printed once by a throwaway test in the scratch copy: the newest identifier, when it was taken and how long ago, its size, the count listed, the next due time and the time left, and failures in a row with the node's line.
- **The class warning's code is W0303**, given out at the merge.
- **`cmd/nextgen/main.go`'s usage line for `view`** still says only `view workload`. The file is outside this slice's packages; it should gain `| view volume NAME --tenant T`.

### Results

From `experiments/first-build`:

- `scripts/backup-plan.sh` on this tree: `PASS L2.1`, `L2.5`, `L2.7`, and `L2.2` and `L2.6` in part; `GAP` for L2.2, L2.3, L2.4 and the backed-up count of L2.6; `PASS all steps (4 rows shown, 4 gaps: ...)`.
- `NEXTGEN=<the scratch build with P0525 lifted> scripts/backup-plan.sh`: `PASS L2.1` to `PASS L2.7`, `PASS all steps`. Status read `https://backup.test:8000/cluster 3 2 0`. The R0904 line read "3 volumes are backed up to the target, which this change deletes / the volumes: root/home/media, root/home/pg-data, root/home/pg-dump". L2.7 searched 315 lines of plans, applies, views, status, history and `log read`, and the server's own output: no credential user or password, and no root key.
- `scripts/precheck.sh scripts/backup-plan.sh`, NEXTGEN unset: the first run failed at `stage1-symlink`, step 6 ("the old second was not retired"), at a load average near 11 with other builders running. Run again alone, it passed: build, vet, imports, stage1 67 s, stage1-symlink 71 s, backup-plan 8 s, `PRECHECK PASS`.
- `gofmt -l cmd internal`: nothing.

**The break.** The W0302 warning was dropped (`_ = append(warns, ...)` in `checkBackups`). The script failed at L2.1: "the plan of a new volume with no target lacks "warning[W0302]: volume pg-data in root/home: no backup target is declared, so its data will be on one disk only"". The line was restored and the script passed.

### Not verified

- A `volume_backup` row through the server and `view volume`. Only the throwaway formatting test saw one.
- R0904 with volumes in two tenants, and with a volume turned off in the same changeset as the delete. The code counts both; only one tenant was run.
- `view volume` for a token held below the root. It uses the same authorization as `view workload`, and was not tried.
- The node line of `view volume` with a fake node.
- What `status` costs with many volumes: it now reads every tenant's volumes on each call.
- The other scripts. The gate runs them. `release-10-shapes.sh` deletes no target, so the widened delete list should not touch it; this was not run.

### Assumed, each new: for the owner to overturn

1. **A volume's repository is `ADDRESS/TENANT-PATH/VOLUME`**, such as `https://backup.example:8000/cluster/root/home/pg-data`. L0b left the name to L3 and L6, and plan has to name it now. `admission.BackupRepository` is the one place, and L3 and L6 should call it (design).
2. **W0302 also says the store's own backup does not leave the machine.** With no target, neither leaves. It is said only on changesets that touch a volume, so `docs/design.md`'s "the plan warns when no external target is set" is true for those changesets and no others (design).
3. **"Backed up" in `status` means on, with a target declared**, not "has a good backup". The diagnosis (L1) tells a backup that stopped (design).
4. **The target's delete is accepted when no volume is backed up to it,** and it retires at once; its backups stay at the target (design).
5. **Plan says "nothing takes a backup yet" while `controller:backups` is not declared** in the store (code).
6. **The reads behind view and status** (`FindBackupTarget`, `ReadVolumeBackup`, `CountBackups`, `BackupsRun`) are exported from `internal/admission` for `internal/api`, not put in `internal/view`, which L1 holds. Move them there when it is free (code).
7. **A class other than pinned warns W0303**, and does not use W0302 (code).

### For the ADRs and `CONTEXT.md`

- ADR 0006: "A volume of a class with no way to be backed up says so at plan; Pinned is backed up by a snapshot on its node."
- ADR 0017: "W0302 warns, at every put of a volume that is backed up to nothing, that its data is on one disk only. R0904 refuses a delete of the backup target while a volume of any tenant is backed up to it."
- `docs/design.md`, Volumes: "Plan says where each volume is backed up, how often and how many are wanted, or why it is not; `status` counts the volumes backed up, declared off and with no target."
- `CONTEXT.md`: no new term.

### Invariants the steps prove

1. A put of a volume with `backup: on` and no target always carries W0302, at plan and at apply (L2.1).
2. The target cannot be deleted while any volume is backed up to it, and the refused delete writes nothing (L2.4).
3. No plan, view, status, history or log line holds a credential's user or password, or the root key (L2.7).

### The feature-table sentence

"Plan, `view volume` and `status` say what is backed up and what is not: each volume's target, repository, period and count wanted, or why it has none. A volume backed up to nothing warns W0302 at every change, and the target cannot be deleted while volumes are backed up to it."

At the merge of L2, two lines changed by the supervisor. A volume's repository is named flat, `ADDRESS/root.home.pg-data` (the tenant's full path with a dot for each "/", a dot and the volume), not `ADDRESS/TENANT-PATH/VOLUME`: slice L3 measured that the backup server makes no repository deeper than two path segments. New: for the owner to overturn. The class warning's code is W0303.
## Build log: L3

Built on `964d386`, release 10, node protocol 14. One builder, in its own worktree, on one fresh test machine (Ubuntu 24.04, amd64, 2 CPUs, 2 GiB, a 20 GiB data disk); nothing committed. No seed, release or protocol change; no new seeded controller. Protocol 14's `Volume.Backup` (a `BackupOrder`) and `Report.Backups` (`BackupRun`) are used as declared.

### What was built

- `internal/agent/volume/snapshot.go` (new): a snapshot of a volume's logical volume, `ngsnap-ID` beside `ngv-ID`, so the volume list, the inventory and the candidate rule do not see it. Its size is a tenth of the volume's, at least 64 MiB, rounded up to 4 MiB; with less free room in the group the call refuses with both figures and makes nothing. Also: whether a snapshot filled, its removal, the list of snapshots left, and a read-only mount (`ro,nodev,nosuid,noexec,noatime`).
- `internal/agent/agent/backup.go` (new): one run, in order: take the node's backup lock, clean what a cut run left, write a record "running", find restic, snapshot, mount it at `/run/nextgen/backup/<label>`, make or open the volume's repository, remove stale locks, run restic over `data` with the tags `store=<store's identity>`, `key=<root key's identifier>` and `volume=<label>`, unmount and remove the snapshot (a snapshot that filled fails the run), ask the target for its list on a new restic process and find the backup in it, write the record "done" with the backup's identifier, time, bytes added and the number listed. Each failure is one line in the record and the log. For an order, the agent starts a run for each order it has not seen on a volume it holds, keeps the record in its state directory, reports it in `Report.Backups` (to a server at protocol 14 or later), and forgets it once it has been sent and the order is gone. At start, before the first report, it marks a record left "running" failed, kills a restic still working under `/run/nextgen/backup`, unmounts and removes what is left there, and says each in its log.
- `internal/agent/agent/agent.go`: four lines: the cleanup before the first report, the runs in each report, a new report when they change, the orders read from each assignment.
- `cmd/nextgen/agent_backup.go` (new), and one line each in `agent.go` and `agent_usage.go`: `nextgen agent backup --volume-group VG --volume LABEL|ID --repo URL --credential FILE --secret-key FILE [--store ID] [--dir DIR] [--restic PATH] [--cacert FILE] [--timeout D]`, run as root. It runs the same code an order runs, derives the volume's repository key from the root key's file in memory (tenant path `root/<label's directory>`, as the assignment names volumes), keeps its record apart, in `DIR/backup-runs-by-hand`, which is never reported, and logs to the agent's log.
- `scripts/home-trial/install.sh`: `install --backup` (passed on by `fresh`) installs restic from the distribution when it is missing, and refuses before anything changes when it cannot or when restic is older than 0.16.4. Without `--backup`, install installs nothing and prints one line: restic's version, or that no volume can be backed up from this node. On a machine already installed nothing changes: without `--backup` the new lines only run `restic version`. The line that writes a new `/etc/nextgen/backup.env` is not touched.
- `scripts/backup-node.sh` (new): the slice's script. `BACKUP_SSH` names the command that reaches a test machine; without it, SKIP. It starts a server and an agent by hand, `examples/postgres`'s pg on a 256 MiB volume with its writer, and rest-server 0.15.0 (the release binary, checked against a pinned SHA-256) on loopback with `--append-only --private-repos`.

### Thin pool, and what a snapshot is here

The build has no thin pool: every volume is a thick linear logical volume (`lvcreate --type linear`). A snapshot is a classic LVM copy-on-write snapshot, made for one run in the group's free room and removed when the run ends. While it exists, the first write to each block of the volume copies the old block into it, so the running app pays a write cost for the run's length and the snapshot fills with what the app writes. It is the volume as a power cut at that instant would leave it: `lvcreate` suspends the device, which freezes the filesystem, and Postgres replays its own log (L3.2).

### Results

From `experiments/first-build`, `BACKUP_SSH=<the machine> BACKUP_VG=<a group on its data disk> scripts/backup-node.sh`, twice, both passing L3.1 to L3.6 (figures from the second, with `BACKUP_MEASURE_MIB=1024`):

- `PASS L3.1 Postgres takes writes; a backup is taken; the snapshot is gone afterwards and the writer never stopped`. The run took 6.8 s and sent 27 550 828 bytes; the writer went from row 62 to 126 during it, its longest gap between acknowledgements 242 ms (224 ms in the first run). The target lists the backup with the three tags.
- `PASS L3.2 the backup restored into a scratch directory starts a scratch Postgres that replays its log and shows rows 1 to K with no gap, K between the last row acknowledged before the run and the first after it`. "database system was not properly shut down; automatic recovery in progress", "redo starts at ..."; rows 1 to 65, with 62 acknowledged before and 127 the first after.
- `PASS L3.3 the agent is killed during a run: at its restart the snapshot is removed, the run is reported failed, and the next run is good`. The process running the backup gets SIGKILL while restic works in the mounted snapshot (the target held with SIGSTOP so the run cannot end first). The snapshot, its mount and the orphaned restic are left; at the agent's restart all three are gone, the log says "failed: the run was cut: ...", the record says failed, and the next run is the third backup listed.
- `PASS L3.4 a volume group with no room: the run fails with the two figures and the volume is untouched`. "no room for a snapshot: the volume group ... has 0 bytes free, and a snapshot of this volume needs 67108864 (a tenth of its 268435456 bytes, at least 67108864); nothing was changed".
- `PASS L3.5 a wrong credential: the run fails with one line, and neither the credential, the key nor a file's name is in the line, the agent's log or a file on disk`. "restic open: the target refused the credential (HTTP 401)". The credential, the wrong one, the root key and the volume's repository key were searched for in every file from `/` but `/proc`, `/sys` and `/dev`, the script's own inputs and the scratch restore excepted. File names were searched for in the line and the log only.
- `PASS L3.6 a second backup of a 256 MiB volume with a few changed rows sends under 16 MiB`. 534 522 bytes (534 747 in the first run), against 27 550 828 for the first backup.
- L3.7 not run: it waits for L1 to order a run. The agent's half of an order is built and compiles, and was not run against a server.
- **Measured once, 1 GiB.** A volume holding 1 073 741 824 bytes of random data: the first backup sent 1 073 793 249 bytes in 17.6 s; the second, after 1 MiB of one file was rewritten, sent 3 941 042 bytes in 3.7 s. The target was on the same machine, over loopback; across a network the link bounds it.
- `scripts/precheck.sh scripts/backup-node.sh`, NEXTGEN unset: `PRECHECK PASS`. `gofmt -l cmd internal`: nothing.

### Break

The run left its snapshot in place (the removal replaced by no error, the unmount kept). The script with that binary: "FAIL in step "L3.1 a backup while Postgres takes writes": a snapshot is still in ngbackup after the run". Restored; the passing runs are of the restored code.

### Facts found

- **rest-server 0.15.0 makes no repository deeper than two path segments.** With restic 0.16.4, `init` at `/USER/NAME` works; at `/USER/root/home/pg-data` or `/USER/home/pg-data` the server answers 404, with or without `--private-repos`. So a repository address of the form `ADDRESS/TENANT-PATH/VOLUME` fails on this server whenever the tenant path has a `/`, and under `--private-repos` always. The script names its repositories `/USER/root-home-pg-data`, as L0b's did. Run once; later rest-server versions not tried.
- A SIGKILL of the process running restic leaves restic running, orphaned, in the snapshot's mount: `internal/restic` sets no parent-death signal. The cleanup at start kills it.

### Differs from the plan

- The node takes the repository's whole address from the order (`Repository.Address`) and builds none itself, so it follows whatever form the control plane gives. See the fact above about that form.
- install cannot know whether a target is declared (that is in the store), so it refuses a node without restic only when given `--backup`, not "when a target is declared".
- The script's variable is `BACKUP_SSH`, not `STAGE4_VM`.
- The plan says the credential and the key are "in the agent's memory and the child's environment". They go down inherited pipes, as L0b built, not in the environment. The root command reads the credential from a file the person gives. For an order with a private certificate authority, the agent writes the authority (public) to `DIR/backup-ca/<run>.pem` and removes it after the run.

### Not verified

- A snapshot that fills during a run (the check is built: the run fails, and nothing is counted).
- An order through a server and a report back (L3.7, after L1), including the agent forgetting a record once sent.
- A target with a private certificate authority (`--cacert`, `CAPEM`).
- restic 0.17 or later on the node; an arm64 node; a target across a network.
- Two volumes' runs at once (the node runs one at a time; the others wait on the lock).
- File names in files on disk (searched for in the line and the log only).

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** `install --backup` installs and checks restic; without it, install says and does nothing.
2. **New: for the owner to overturn (code).** `agent backup` names a volume's tenant `root/<label's directory>`, the inverse of the assignment's naming, to derive the key.
3. **New: for the owner to overturn (code).** The order's `Repository.Key` is the volume's repository key as 64 hex digits; anything else fails the run.
4. **New: for the owner to overturn (design).** A node runs one backup at a time; the others wait. Snapshots of several volumes at once would need the room of all of them.
5. **New: for the owner to overturn (code).** An empty store identity is tagged `store=none`.
6. **New: for the owner to overturn (code).** A run by hand is recorded apart and never reported to the control plane.
7. **New: for the owner to overturn (code).** The tags `store=`, `key=` and `volume=<label>`, and the mount at `/run/nextgen/backup/<label>`, fixed by the label so that restic finds the previous backup as its parent.
8. **New: for the owner to overturn (code).** The cleanup at start kills any process whose working directory is under `/run/nextgen/backup`.
9. **New: for the owner to overturn (code).** `BackupRun.SizeBytes` carries the bytes the run added at the target, not the volume's size.

A line outside this slice's files: in `internal/restic/restic.go`, set a parent-death signal on the child (Linux: `cmd.SysProcAttr = &syscall.SysProcAttr{Pdeathsig: syscall.SIGKILL}`), so that a killed agent takes restic with it; the cleanup at start would then be the second guard.

### For the ADRs and `CONTEXT.md`

The ADR on volumes: "A backup reads a copy-on-write snapshot of the volume, made in the volume group's free room for the run's length (a tenth of the volume, at least 64 MiB) and removed after; the copy is crash-consistent, as a power cut leaves it. With no room the run fails and the volume is untouched." `CONTEXT.md`: no new term; a snapshot is only the run's temporary copy, never a kept backup.

### Invariants the steps prove

1. A run leaves no snapshot and no mount, whether it ends well, fails, or is killed (the last at the agent's next start) (L3.1, L3.3, L3.4).
2. A backup is the volume at one instant: restored, the app recovers it as after a power cut and holds every acknowledged row up to that instant, with no gap (L3.2).
3. A run does not stop or restart the running app (L3.1).
4. No secret reaches the line, the agent's log or a file (L3.5).

### The feature-table sentence

"A node backs up a volume from a copy-on-write snapshot with restic to a target that cannot delete, without stopping the app; a second backup sends only what changed, and a killed run leaves nothing behind once the agent restarts."
## Build log: L1

Built on `964d386`, release 10, node protocol 14. One builder, in its own worktree, on the laptop only, with fake nodes; nothing committed.

**`controller:backups` is seeded, so release 10 now refuses a store of release 8 or 9 (P0522) and does not carry it forward.** A new controller declaration refuses every older store (`admission/declarations.go`). Release 10 is open and no install that keeps its store has taken it, so the declaration is amended into release 10 in place, not given a release 11. That was the supervisor's decision, and `controller:sign-in` is amended the same way. The seed pin moves. The protocol 14 pin and every earlier pin do not.

### What was built

- **`controller:backups`** (`internal/controllers/backups.go`, new) runs on the runtime for one volume, or for the backup target, at a time. Its step record is the `volume_backup` decision row that release 10 declares. The row holds the newest good backup (its identifier, when it was taken, the bytes the run added at the target), how many backups the target lists, the run ordered and when, the failures in a row with the last line, and `due_ms`.
  - **Due.** Three things must hold: the volume is `on`, a target is declared, and the volume's `volume_node` record is fixed on a node. Then a run is ordered at `due_ms`, or at once if the volume has no record. `due_ms` is one period after the newest good backup. For a volume with none, it is the time the volume was first found due. The run's identifier goes into the row. While the row names it, the session puts the order into the node's next Assign. One run at a time.
  - **Good.** The node reports the run done, with a backup identifier, and with `listed` above 0. The row takes the backup, the run ends, and `due_ms` moves to one period after it was taken.
  - **Failed.** The run fails in any of three ways: it is reported failed; it is reported done with nothing listed; or it does not end within one period of its order. The third covers a silent node, an agent too old to be sent the order, and a withheld order. The run ends with one failure more and the line. The next run is ordered a quarter of a period after the failed one's order, at most an hour later, and never before `due_ms`.
  - **[stale] R0307** opens on the volume when the wall time reaches `due_ms` plus one period. Its facts are the volume, the target, the newest good time or "never", the age, the period, the failures in a row and the last line. It ends with `ready` at the next good backup.
  - **Stops.** A deleted volume ends its run, and R0307 ends with `retired`. A volume with backup `off`, or with no target, has its run ended, its R0307 ended with `lifted`, and no row made. While the control plane is held after `nextgen restore`, the controller waits until a person lifts the hold (`waitLive`, logged once). Nothing is decided during the hold.
  - **[store-stale] R0901** opens on the backup target by the same rule, against the store's own backup timer. The newest good run that `backup.last` names, plus the timer's hour, is when the next run is due. R0901 opens one hour after that. With no file, the hour is counted from the control plane's start. It ends with `ready` when a newer good run is read.
- **The runtime** (`runtime.go`). A wait on the wall clock now sits beside waits on the running clock (`waitWall`, `wallNow`). A wall due time passes at that wall time whatever the running clock did, and its trigger and `waits` carry the clock `wall`, as the declaration's `Due` says. There are two observations, `volume.backup` (one key per volume) and `store.backup`. The start, a reset of the feed and the lift of a hold now invoke `controller:backups` for every volume and for the target (`ownObjects`). The feed's "all" read lists the same set (`feed.go`).
- **Evidence** (`internal/evidence/backups.go`, new) keeps the runs each node reports in `Report.Backups`. It also reads `backup.last` in the server's `--dir` every second, through a local `BackupLast` struct with L4's field names (`time`, `index`, `id`, `ok`, `error`, `good_time`, `good_id`). It joins `restore.BackupLast` when L4 merges. A change is a new run, a changed state or backup, or a change to the file's bytes.
- **The order** (`internal/session/backups.go` and `internal/view/backups.go`, new). A session at protocol 14 or later is sent `Volume.Backup` while the row names a run. The order holds:
  - the repository address, flat: the target's address, a "/", the tenant's full path with each "/" made ".", a ".", and the volume's name, for example `.../root.a.data`;
  - the latest version of the target's credential, as `username` and `password`;
  - the target's CA and `continues`;
  - `Store`, which is the root tenant's identifier.

  A session below protocol 14 is sent no order. An order whose credential cannot be read is withheld and said once in the log; its run fails after a period, like a silent node's.
- **The fake node** (`internal/fakenode/backups.go`, new) answers an order from the file `backup-script` in its directory: `done`, `done-unlisted`, `failed:LINE` or `nothing`. A run that is done gets a 64-hex identifier, `listed` 1 and 4096 bytes. It reports its runs in `Report.Backups` (one line added to `cmd/nextgen/fake_run.go`), and notes each order once.
- **Admission** (`internal/admission/shapes10.go`). A `backup_target` that passes every check is accepted. P0525 is lifted for it. P0209, R0902 and R0903 stand.
- **The seed** (`internal/kinds`):
  - `Controllers` gains `backups`, and `SeedDeclarations` gains `BackupsDeclaration()`, unchanged from L0;
  - `CheckSeedDeclarations` drops its check of the declaration written ahead;
  - `SeedPins[10]` moves.
- **The server** reads `NEXTGEN_BACKUP_PERIOD` (every volume's period) and `NEXTGEN_STORE_BACKUP_PERIOD` (the store timer's hour), with the test hooks only. The decision budget's refill for `controller:backups` is scaled by the same test period (`hold.go`).
- **`scripts/backup-schedule.sh`** (new) is the brief's name for the plan's `backup-fake.sh`. It uses one server, one fake node and a period of 3 s.

### Pins

- Seed, release 10: `sha256:d6741cce7292f0689de1dd99af2900189fd41528330b0312bcaf274d3cc5946a` (was `sha256:53280be2...f5`). `nextgen debug seed --check` prints it. The supervisor computes the final pin when the slices that seed controllers in release 10 are merged.
- Node protocol 14: unmoved, `sha256:6bba94f7c0bf0003d6877cad522bb487ffc1a509331b886cd459e59c45f508aa`. No message shape changed.

### Results

From `experiments/first-build`, with a binary of this tree:

- `NEXTGEN=<binary> bash scripts/backup-schedule.sh`: `PASS all steps`, with a 3 s period:
  - L1.1 ordered 0.07 to 0.09 s after the apply;
  - L1.2 runs ordered 3.000 to 3.001 s after each good backup, the fifth at 15.04 to 15.12 s;
  - L1.3, L1.3a and L1.4 opened 6 s after the last good backup;
  - L1.6 open 0.08 to 0.09 s after the server was up, with the fake node still down;
  - L1.7 opened on a good run 3 h old and ended on one 5 s old.
- `gofmt -l cmd internal`: nothing. `go vet` on the changed packages: ok.
- `nextgen debug seed --check`: `ok sha256:d6741cce...946a`.
- `scripts/carry-forward.sh --expect refused` (from `ad90aba`, release 9): `REFUSED`, "error[P0522] controller backups: the store holds no declaration for it"; the store's 34 entries are unchanged byte for byte; no finalize entry; 14 s.
- `scripts/precheck.sh scripts/backup-schedule.sh`, NEXTGEN unset: build 2 s, vet 1 s, imports 0 s, stage1 55 s, stage1-symlink 56 s, backup-schedule 61 s, `PRECHECK PASS`.
- Scripts outside this slice now expect what this slice changed, and are left to the supervisor and the slices that hold them:
  - `release-10-shapes.sh` expects a release 9 store carried forward (step 2.2), a valid target refused with P0525 (step 2.3), and no version 14 field filled in `internal/session` or `internal/view` (step 2.4);
  - `carry-forward.sh` from a release 8 or 9 commit now meets the refusal;
  - `groups.sh` expects a release 8 store carried forward by the tree's release;
  - `controllers.sh` line 618 expects nine controllers in `controllers --order`.

  They were read, not run.

### Breaks

Each break is one edit to the code, run through the whole script and then undone. Each failed at its own step.

- **The main claim: R0307 never opens** (its case in `backupVolume` made false). L1.3 fails: "no decision about the volume ... has `opens error[R0307]` within 18 s". The runs before it pass.
- **Due: no wait for the period** (a run ordered as soon as none is in flight). L1.2 fails: "a run was ordered 0.006 s after the newest good backup, earlier than a period (3 s)".
- **Good: `listed` not checked.** L1.3a fails: a run done and unlisted is taken as good, so R0307 does not open.
- **The wall clock: R0307 held off until one period after the control plane starts**, as a running clock would. L1.6 fails: "R0307 was open 3.15 s after the server started, past one period".
- **The store's own: a change to `backup.last` not passed to the controller.** L1.7 fails: R0901 does not open within 10 s.
- **Backup off not read.** L1.8 fails: "volume cold has a volume_backup record".
- **No target not read.** The setup fails before L1.1: "volume early has a volume_backup record with no target".
- **The order not sent** (the session withholds every order). L1.1 fails: no good backup 33 s after the apply, and each run fails as "did not end run R within one period".

### Differs from the plan

- The script is `backup-schedule.sh`, not `backup-fake.sh`: the brief's name.
- **L1.9 is dropped.** What-if evaluates `controller:instances`, diagnoses and outcomes only (`internal/controllers/whatif.go`), so a new controller is not carried without work. The script prints `SKIP L1.9` and the reason.
- **L1.3a is added.** A run the node reports done, whose backup the target does not list, counts as failed.
- "get backup" is `nextgen get volume_backup NAME`. Release 10 declares the record as the decision kind `volume_backup`, and no `get backup` command was added.
- "Has been reported made" is read as: the volume's `volume_node` record is fixed on a node.
- **Not built:** no run while a volume is being made from a backup, and no run while every workload that mounts the volume is held. `from_backup` is refused at plan in release 10 (P0525), so no volume is made from a backup yet. The held-workloads case is left out. The volume's line in `view` is L2's.
- "[stale] does not open for that time" holds only during the control plane's hold. `due_ms` is on the wall clock, so after a hold longer than a period, R0307 opens as soon as the hold is lifted.
- L1.8 shows a volume with no target *before* the target is declared. In this tree a `backup_target` cannot be deleted (P0504), so the script cannot take the target away. L2 lets a target be deleted. The controller's handling of a deleted target is the same code path as for no target, and the script does not run it.
- **The order carries no repository key.** `secrets.File` does not give out the root key, and the method that holds the base (L0b, "The derivation") is not added here. `session.Options.BackupKey` is the hook, and it is nil in `server.go`. L3 sets it.
- **The repository address is flat** (`ADDRESS/root.a.data`), not `ADDRESS/TENANT-PATH/VOLUME`. rest-server makes no repository deeper than two path segments, so the supervisor gave the flat form. `view.BackupRepository` duplicates `admission.BackupRepository` (L2) until they merge.
- `newest_bytes` is the bytes the run added at the target, as the node reports `SizeBytes`. Nothing here needed the volume's size.

### Shapes of release 10 that this slice would change, left as they are

- The declaration reads `volume_node`'s `volume`, `node` and `state`. "Reported made" would read its `contents`.
- "No run while every workload that mounts it is held" needs `workload.hold` through the workloads that mount the volume. The declaration does not read it, so the case is not built.
- The declaration's `Due` names only `volume_backup.due_ms`. R0901's wall due time on the target is registered as well, and is not declared. It should be `{Kind: backup_target, Field: state, Form: period, Clock: wall}`. The runtime does not check a wait against the declaration's `Due`.
- R0307's line for a volume with no good backup reads "made never, N ago". It wants a form of its own for "never".
- The order has no field that says why it was withheld.

### Not verified

- The restore hold (`waitLive`). It was not run.
- A real agent, the order on a real node, and the key.
- That a node below protocol 14 is sent no order. The code checks `BackupSince`; it was not run.
- Two volumes on two nodes, many volumes, and a tenant below another (a path with dots).
- A real period (24 h), where the refill is not scaled, and the `backup_every` field itself: the script sets every period by the test hook.
- A deleted target with volumes and an open R0901 (see above).
- `explain` on a volume or on the target.
- `backup.last` written by L4's code. The struct is a local copy.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** A run that has not ended one period after its order is failed. That one rule covers a silent node, an agent below protocol 14 and a withheld order, and so R0307's line for them says only "did not end run R within one period".
2. **New: for the owner to overturn (code).** After a failure, the next run is ordered a quarter of a period after the failed one's order, at most an hour later, and never before it is due.
3. **New: for the owner to overturn (code).** A volume with no good backup is due from the time it was first found due (`due_ms`), so R0307 opens one period after that if none comes.
4. **New: for the owner to overturn (design).** A deleted volume ends R0307 with `retired`. Backup `off`, or no target, ends it with `lifted`.
5. **New: for the owner to overturn (code).** The order's `Store` is the root tenant's identifier.
6. **New: for the owner to overturn (code).** `backup.last` is read from the server's `--dir` every second, and a change to its bytes is a change. With no file, R0901 is measured from the control plane's start.
7. **New: for the owner to overturn (code).** An order whose credential cannot be read, or lacks `username` or `password`, is withheld and logged once. Nothing carries the reason to the node or to R0307.
8. **New: for the owner to overturn (code).** With the test period set, the decision budget's refill for `controller:backups` is scaled by period/24 h, so that a 3 s period is not throttled.
9. **New: for the owner to overturn (code).** R0307's `newest` fact is cut to the second, so that a fact compares equal across reads. The row keeps nanoseconds.

### For the ADRs and `CONTEXT.md`

- ADR 0030: "A controller may wait on the wall clock as well as on the running clock. `controller:backups` does, so a control plane that was stopped does not hide a missed backup: at its start, R0307 opens for every period that passed." It should also say: "`volume_backup` is `controller:backups`'s step record: the newest good backup, the run in flight, and the time the next run is owed."
- `CONTEXT.md`: "Good backup: one the target lists by its identifier after the run, not one that was restored." That term was already named in "What would change the documents".

### Invariants the steps prove

1. A volume has one run at a time, and no run is ordered earlier than one period after its newest good backup (L1.2).
2. Whatever stopped the backups (a failing target, a silent node, an unlisted backup, a stopped control plane), R0307 opens no later than two periods after the last good backup (L1.3, L1.3a, L1.4, L1.6).
3. A backup counts as good only when the target lists it (L1.3a).
4. A volume with backup off, or with no target, is never ordered a run and has no diagnosis (L1.8).

### The feature-table sentence

"`controller:backups` orders each volume's backup once a period on the wall clock and counts a backup as good only when the target lists it. When two periods pass without one, it opens [stale] on the volume, and [store-stale] on the target for the store's own backup."

## Build log: L5

Built on `abb6b86`, release 10, node protocol 14. One builder, in its own worktree, on the test machine L3 used (Ubuntu 24.04, amd64, 2 CPUs, 2 GiB, a 20 GiB data disk); nothing committed. No seed, release or protocol change; no new seeded controller; no diagnosis code allocated. Protocol 14's `Volume.Restore` (a `RestoreOrder`) and `Report.Backups` (a `BackupRun` with `order: restore`) are used as declared; no shape had to change.

### What was built

- `internal/agent/volume/restore.go` (new): two tags on a logical volume. `nextgen.restoring=RUN` is put on by `lvcreate --addtag`, so a volume being made from a backup carries it from its first instant; `nextgen.from=BACKUP` names the backup it was made from. Also: reading a volume's marks (exists, restoring, from, label), making the marked volume, making its filesystem again (refused unless it is marked and has no label), mounting it, and the finish: one `lvchange` that adds the label and the `from` tag and takes the mark off.
- `internal/agent/agent/restore.go` (new): one restore, in order: take the node's backup lock, write a record "running", read the marks. A volume of that identity that is there without the mark is refused. With none, the candidate rule runs as for any new volume (recoverable.md, decision 4) and adopts nothing. Then find restic and list the backups at the target: none, a key that does not open them, or no backup of the named identifier each fails with one line and makes nothing. Then make the marked volume (or, if a cut run left one, say so and make its filesystem again), mount it, `restic restore --verify` the named backup (or the newest) into `data`, give `data` the owner and mode the backup's `top=` tag names, sum the bytes restored, `syncfs`, and only then label it. The record "done" carries the backup's identifier, its time, the bytes restored, the number listed and the store from its `store=` tag; the log line gives bytes, files, seconds and MiB/s. The agent's side: `vols.ready` calls it for a volume it is told to make with a restore order, under `v.op`, and returns the data path only when it is done, so no instance starts before. A volume marked half made with no order is missing, with the `lvrename` that sets it aside. The run is reported in `Report.Backups` with the backup runs.
- `internal/agent/agent/backup.go`: a backup's tags gain `top=UID:GID:MODE`, the owner and mode of `data` itself, which restic does not keep (seen on the machine: restored, the directory restic was run in is `root 0700`). A restore order counts as an order seen, so its record is kept until reported; a cut restore's record says why.
- `internal/agent/agent/agent.go`: one marked line: the volumes of each assignment pass through `testRestoreOrders` (the test hook below) before they are kept.
- `internal/restic/procattr_linux.go`, `procattr_other.go` (new), and one line in `restic.go`: the restic child gets SIGKILL when the process that started it dies (Linux). The line L3 named and did not hold.
- `cmd/nextgen/agent_restore.go` (new), and one line each in `agent.go` and `agent_usage.go`: `nextgen agent restore --volume-group VG --volume LABEL --size N --repo URL --credential FILE --secret-key FILE [--backup ID|newest] [--id ID] [--owner UID:GID] [--dir DIR] [--restic PATH] [--cacert FILE] [--timeout D]`, run as root, needs no control plane. It runs the same code, derives the key as `agent backup` does, makes a volume of a new identity unless given one, and leaves it labelled and unmounted.
- `scripts/backup-node.sh`: a `restore` mode, L5.1 to L5.6; with no argument it runs L3's steps as before.
- **Test hook until L6.** The control plane sends no restore order yet. With `NEXTGEN_TEST_HOOKS=1` and `NEXTGEN_TEST_RESTORE_ORDERS=FILE` (a JSON map from a volume's label to a `RestoreOrder`, read at each assignment), the agent adds the order to an active volume it is told to make that has none; its run is the volume's identity. Everything after is the real path: the server's assignment, the agent's restore, and the instance's start or its R0112. L6 fills `Volume.restore` and the hook and its one line in `agent.go` go.

### Results

From `experiments/first-build`, `BACKUP_SSH=<the machine> BACKUP_VG=<a group on its data disk> scripts/backup-node.sh restore`, passing L5.1 to L5.6 twice (figures from the first passing run):

- `PASS L5.1 a volume made from a backup: every file has the SHA-256, owner and mode it had in the snapshot, and Postgres starts on it`. pg and its writer are stopped, so the volume holds still; a manifest of `data` (1 299 entries, 48 176 960 bytes: path, owner, mode, type and each regular file's SHA-256, the directory's own entry included) is taken, then a backup, then the volume is deleted (set aside as `ngv-aside-ID`). A new `pg-data` with a holding workload is made from the backup: labelled, `nextgen.from=` the backup, no mark left, the manifest equal. pg then starts on it: "database system was shut down at ..." and no initdb; its writer goes on from row 62, the last acknowledged before the backup 62.
- `PASS L5.6 the restore's rate is written down: bytes, seconds`: "48176960 bytes in 1271 files restored and checked in 1.1 s (40.9 MiB/s), 2.8 s in all", a 256 MiB volume, the target on the same machine.
- `PASS L5.2 the agent is killed half way: the instance never started, and after the restart the volume is whole`. Once the marked volume is there, the target is stopped with SIGSTOP and the agent killed with SIGKILL while restic restores. restic went with it; the volume carried `nextgen.restoring=RUN` and no label; the holding workload had no supervisor or sandbox and was not ready. After the target is let go and the agent restarted: "the logical volume ... was left half made by run ...: its filesystem is made again and the restore starts over"; the volume then labelled, from the backup, its manifest the snapshot's.
- `PASS L5.3 a wrong key: no volume is ready, no instance started, and R0112 says the key is not the one`. `view workload pg`: "the node said: the backups of home/pg-data do not open under this cluster's key (identifier db60077e59823460); nothing was made, and nothing starts empty". No logical volume for the new identity; pg has no process.
- `PASS L5.4 no backup at the target: the same, and the line says so`: "the target holds no backup of home/pg-data; nothing was made, and nothing starts empty".
- `PASS L5.5 a labelled volume of the same name on the node: nothing is made, and the sentence names it`. `nextgen agent restore`, by hand, makes a labelled `home/pg-data` from the backup; a new `pg-data` ordered from the same backup then gets R0112 with "not made from a backup: the logical volume ngbackup/ngv-... is labelled home/pg-data and holds that volume's data from an earlier store; no empty volume is made beside it: ..."; no logical volume is made and the labelled one is unchanged. A second restore by hand is refused with the same sentence.
- `scripts/backup-node.sh` with no argument: L3.1 to L3.6 pass. L3.3 now checks that restic is gone at the kill, where it checked that restic was left orphaned (see "Differs from the plan").
- `scripts/precheck.sh scripts/backup-node.sh restore` and `scripts/precheck.sh scripts/backup-node.sh`, NEXTGEN unset: `PRECHECK PASS`. `gofmt -l cmd internal`: nothing.

### Break

The label put on before the restore (the finish called just after the mount). The script with that binary: L5.1 and L5.6 pass, then "FAIL in step "L5.2 the agent is killed half way": after the kill ngv-... does not carry the mark: nextgen.from=...,nextgen.fs=...,nextgen.name=home/pg-data": a volume cut half way would read as whole, and an instance would start on it. Restored; the passing runs are of the restored code.

### Differs from the plan

- **Half way.** The plan says the agent "removes the filesystem's contents"; it makes the filesystem again (`mkfs.ext4` on the marked volume), which leaves nothing of the cut run, hidden files and `lost+found` included. Half made is read from the `restoring` mark, not from the label's absence alone: a volume with neither is refused, so the agent never formats a volume it did not mark.
- **Owner and mode.** restic restores each file's owner and mode but not those of the directory it ran in. A backup now tags `top=UID:GID:MODE`, and the restore applies it; a backup without the tag (all of L3's) gets the volume's owner and mode 0755.
- **"Reports the volume made".** As release-10-shapes.md says, this is the `BackupRun` with `order: restore`, not a field of the volume's report. The volume's own report is as for any volume made.
- **L3.3's check.** With the parent-death signal, a killed run leaves no restic, so L3.3 checks that, where it checked the orphan L3 found. The cleanup at start is the second guard and is unchanged.
- **The script's repository** keeps L3's name, `USER/root-home-pg-data`. The node takes the order's whole address, so the dotted name (`USER/root.home.pg-data`) is L6's to choose; nothing here builds one.
- **Postgres is stopped for L5.1's backup**, so the manifest and the snapshot are the same files. L3.2 already shows a backup taken under writes recovering.

### Not verified

- An order from the control plane (L6): the test hook stands in. The run's report through the server is not checked; the run's line in the agent's log is.
- A target with a private certificate authority; a target across a network; restic 0.17 or later; an arm64 node.
- How often a failed restore is tried again: it runs at each attempt to make the volume, each listing the target once. A wrong key is retried as often.
- A volume larger than 256 MiB; a restore into a volume smaller than the backup (by the code: restic fails part way, the volume stays marked, and the next try makes it again; not run).
- Two restores at once (the node runs one at a time under the backup lock; other volume operations wait on `v.op`).

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design).** A volume being made from a backup carries `nextgen.restoring=RUN` from `lvcreate` until the label goes on; one with the mark and no label is half made, and its filesystem is made again. One made carries `nextgen.from=BACKUP`.
2. **New: for the owner to overturn (design).** A volume ordered made from a backup adopts nothing, even with leave to adopt: beside a labelled volume of that name it is missing, with the candidate rule's sentence as it is (which still names `--adopt-volume`) and a clause that says to declare the volume without `from_backup` to keep that data.
3. **New: for the owner to overturn (code).** A volume of the order's identity that is there without the mark and without a `from` tag is refused, not restored over.
4. **New: for the owner to overturn (code).** A backup tags `top=UID:GID:MODE`; the restore applies it.
5. **New: for the owner to overturn (code).** A restore takes the node's backup lock and holds `v.op` for its length: backups and other volumes' changes on the node wait.
6. **New: for the owner to overturn (code).** The wrong-key line names the identifier of the key the order gave (`RestoreOrder` carries no key identifier).
7. **New: for the owner to overturn (code).** A restore's `BackupRun.SizeBytes` is the bytes restored.
8. **New: for the owner to overturn (code).** `agent restore` by hand makes a volume of a new identity unless given `--id`, records apart, and leaves it unmounted.
9. **New: for the owner to overturn (code).** The test hook for restore orders, under `NEXTGEN_TEST_HOOKS`, until L6.

### For the ADRs and `CONTEXT.md`

The ADR on volumes: "A volume made from a backup is marked from its creation until the backup is restored, checked and synced; only then is it labelled and reported made, so no instance starts on a half-made or empty volume. A volume ordered from a backup is never made beside a labelled volume of that name and adopts nothing." `CONTEXT.md`: no new term.

### Invariants the steps prove

1. Nothing starts empty: a volume ordered from a backup is either the backup, file for file, or not made, and no instance starts on it until it is (L5.1, L5.3, L5.4).
2. A cut restore never reads as whole: the volume stays marked and unlabelled, and the next try makes it again (L5.2).
3. Never beside labelled data (L5.5).
4. A killed agent leaves no restic (L5.2, L3.3).

### The feature-table sentence

"A node makes a volume from a backup: the volume is labelled and its instances start only once every file is restored and checked; a wrong key, no backup, or a labelled volume of that name makes nothing and says which, and a restore cut half way starts over."

## Build log: L6

Built on `382d8f2`, release 10, node protocol 14. One builder, in its own worktree, on the laptop only, with fake nodes; nothing committed. No seed, release, controller declaration or node protocol change: the seed pin and protocol 14's pin are unmoved (`release-10-shapes.sh`'s pins step passes). Kept short on the owner's word: the plan's lines, one break, and the rest listed. L6.6, the raise on a real machine, is not this slice's.

### What was built

- **The key (L1's open join).** `cmd/nextgen/backup_keyhook.go` (new) gives `session.Options.BackupKey` a function: on a volume's first order it reads the root key's file the server was given (`--secret-key`), derives the volume's repository key with L0b's `secrets.BackupRepoKey` over the tenant's path and the volume's name, clears the root key, and keeps the volume's key and the root key's identifier in memory. `server.go` gains that one line. An order to a node at protocol 14 now carries `Repository.Key` (64 hex digits) and `key_id`. A restore order with no key is withheld with a line saying so.
- **`from_backup`.**
  - Admission (`admission/frombackup.go`, new; `shapes10.go`; `backups.go`). P0525 is lifted for a volume whose backup is on. Setting `from_backup` on a volume already fixed on a node is refused with R0309 [made], unless `replacements` rises in the same changeset. With no backup target after the changeset it is refused (R0904, new words). The plan says, on the volume: "made from the newest backup the target lists then (or backup ID), in repository URL, when a node first makes it; until the node has made it whole, no instance that attaches it starts", "writes after that backup are not in it", and which workloads start on it or are held and start only when the hold is lifted.
  - The order (`view/backups.go`, `session/backups.go`). While a volume names a backup and the controller has not recorded what it was made from, the Assign carries `Volume.Restore` (release 10's `RestoreOrder`: the run, which is the volume's identity, the repository with its key, and the backup).
  - The controller (`controllers/backups.go`). It reads the node's restore report (order `restore`) and writes `made_from`, `made_from_at` and `made_from_store` into the volume's `volume_backup` row; a failed restore's line goes to `last_error`. While the volume is being made, no run is ordered and R0307 does not open (one of L1's two listed gaps, closed).
  - `volume replace --empty` clears `from_backup`, as the put it makes carries the whole object.
- **`nextgen apply --recover [--run NAME]... -f FILE`** (`cli/recover.go`, new; `cli/write.go`). Before the plan it rewrites the changeset in memory: `from_backup: newest` on each volume put whose backup is not `off` and that names no backup, and `hold: recovering` on each workload put that `--run` does not name. It prints one line for each rewrite, and one saying the file is not changed, then plans (printed) and applies. A `--run` that names no workload in the file is refused; a `.ts` source is refused, with the pointer to `nextgen evaluate`.
- **One writer.**
  - Each backup order carries the store's identity (the root tenant's, as L1 sent) and the target's `continues`.
  - The controller opens R0308 [other-writer] on a volume, with facts `volume`, `store` and `newest`, in two cases: the volume was made from a backup another store wrote, and this store has no good backup of its own yet; or the node reports a run failed and names another store as the writer of the newest backup. "Another" means not this store, not `continues`, and not none. While R0308 is open and the target has not changed since it opened, no run is ordered. The controller waits on the target's `continues`. A good run ends R0308 with `ready`.
  - `nextgen backup continue --store ID [--plan]` (`cli/backupcontinue.go`, `cmd/nextgen/backup_continue.go`, new) reads the backup target, puts it again in the root tenant with `continues` set and every other field as it was, and prints the plan before it applies. The plan says "carries on from store ID: ..." and "it lets N volumes write: PATH/NAME (made from its backup taken T | its node found its backup newest, taken T); ...".
  - The node's half is in the fake node only (`fakenode/restore.go`, new). With a file `DIR/backup-target` naming a folder, the fake node keeps each repository's backups there, each tagged with the store and key identifier that wrote it. Before a run it reads the newest backup's tag; another store's tag, not named by `continues`, fails the run with nothing written, and the report names that store, its backup and its time. A restore order is answered from that folder, or fails ("the target holds no backup ...") and the volume is not made.
- **`fakenode/shapes10.go`.** The orders file notes each run once, with `continues`, and the key's identifier instead of the key ("none" or "malformed" when it is not one).
- **`scripts/backup-restore.sh`** (new; the plan's `backup-fake.sh restore`). Store A backs up to the fake target and is stopped. Store B starts fresh with A's root key file and A's sealed file beside it as `secrets.adopt`, adopts the target's credential, and recovers. Two servers and two fake nodes share one target folder.
- **The agent's test hook for restore orders is kept** (`internal/agent/agent/agent.go`). It applies only when an Assign carries no restore order, so real orders win. `scripts/backup-node.sh restore` relies on it, since its volume names no backup. It can go when that script declares `from_backup`.

### Results

From `experiments/first-build`:

- `NEXTGEN=<this tree's binary> bash scripts/backup-restore.sh` (period 3 s): `PASS all steps`, in 33 s:
  - `PASS L6.0 (added) a backup order to a node at protocol 14 carries the volume's repository key and the root key's identifier: ...`: the identifier of the key the fake node was sent equals `backup key check --tenant root/home --volume pg-data`'s; app-files's key differs; `key_id` is the root key's.
  - `PASS L6.1 apply --recover: the plan names each volume made from a backup and each workload held; pg is placed, the app is not`: pg is ready on fake-b; app is held (recovering) with no node; the saved file's SHA-256 is unchanged.
  - `PASS L6.2 the volume's row says which backup it was made from, when that was taken and which store wrote it`: the values equal the newest backup in A's repository and A's identity, and `view volume` prints "made from backup ID, taken T".
  - `PASS L6.3 before backup continue: no run is ordered, [other-writer] is open on each restored volume, and the fake target saw no write`: R0308 names store A and that backup's time; in two periods and 2 s, no backup order reached fake-b and the target held the same 4 backups.
  - `PASS L6.4 after backup continue: the next run is good and the diagnosis closes`: the plan named root/home/pg-data, made from A's backup; the next order carried `continues` A; the backup is tagged store B; R0308 ended `ready`.
  - `PASS L6.5 another tenant's token cannot set from_backup on this tenant's volume, and cannot run backup continue; nothing is written`: A0101 for the apply; H0101 for the target's read; no changeset in home or root; the owner's plan of the same file is accepted.
  - `PASS L6.3a (added)`: store A started again is ordered one run. Its node finds the newest backup tagged by B and sends nothing. R0308 opens on A naming B, and no second run is ordered.
  - `PASS L6.7 (added)`: a volume ordered from a backup the target lacks is not made, and its workload is not ready. `volume replace --empty` clears `from_backup`, and the volume starts empty. `from_backup` on a volume its node made is refused with R0309.
- `scripts/backup-schedule.sh` (L1's), on the same binary: `PASS all steps`.
- `scripts/release-10-shapes.sh` **fails at step 2.3, line 326.** It expects `{"from_backup":"newest"}` on a volume to be refused as not built (P0525). It is now built; with no target in that store it is refused with R0904. The file is not this slice's. Changed to `{"from_backup":"newest","backup":"off"}` (still P0525) in a scratch copy, the whole script passed, `PASS all steps`, stage1.sh and groups.sh's fake steps included. Its PASS 2.3 sentence should then say "volume from_backup with backup off (P0525)".
- `gofmt -l cmd internal`: nothing. `scripts/precheck.sh scripts/backup-restore.sh`, NEXTGEN unset: build 1 s, vet 1 s, imports, stage1 62 s, stage1-symlink 61 s, backup-restore 35 s, `PRECHECK PASS`.

### The break

The controller's case that opens R0308 for a volume made from another store's backup was made unreachable (`case false && ...`). L6.3 failed: "store B ordered a backup run: backup home/pg-data run ... store B ... continues none repository .../root.home.pg-data ...". The fake node's own tag check still refused the run, so the target saw no write. Restored, the script passed.

### Differs from the plan

- **The node's tag check is in the fake node, not the agent** (`internal/agent` is not this slice's). The agent needs it in `internal/agent/agent/backup.go`, `RunBackup`, after the repository is unlocked and before `c.Backup`. It should list the repository's snapshots, read the newest one's `store=` tag, and return a failed run with `Store`, `Backup` and `TakenAt` set to that snapshot's when the tag is not the order's store, `o.Continues`, none, or empty. `BackupJob` needs `Continues`, filled from `o.Continues`. Until then a real node writes after another store's backup, and only the controller's case for a volume made from a backup holds.
- **`view volume` does not name the store.** `get volume_backup NAME` does. `internal/cli/backups.go:91` (L2's) could add ", written by store S".
- **Only one of L1's two gaps is closed.** No run while every workload that mounts the volume is held needs `workload.hold` and `workload.mounts` among `controller:backups`'s declared reads (`kinds.BackupsDeclaration()`), a changed declaration (P0522). Not built.
- **A session below protocol 14 is sent the volume with no restore order**, so an agent of release 9 would make it empty. Release-10-shapes section 4 asks that such a volume and its instances be withheld. That is a line in `internal/session/serve.go` near the protocol check in `assign()`, which this slice does not hold.
- `install.sh fresh` running `backup continue` is not built (install is not this slice's).
- The plan says the restore report goes into "the `backup` row". It goes into the `volume_backup` row, which release 10 declares.

### Not verified

- A real agent sent a restore order by a control plane; a real target (restic); the derived key opening a real repository written by L3's agent.
- A volume ordered from a backup on a node below 14 (above).
- `replace --empty` and `from_backup` in one changeset: the old `made_from` stays until the new restore reports, and both restores share the run identity (the volume's).
- Backup turned off before `made_from` is recorded: the restore order is sent with each Assign as long as `from_backup` stays, and the node ignores it once the volume exists.
- A fake node restarted after a restore forgets its report.
- Two stores alive at once beyond the one run of L6.3a; a volume restored after `backup continue` (app-files, held, is never placed in the script).

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design).** R0309 refuses `from_backup` once the volume is fixed on a node, not only once its node reports it made, unless `replacements` rises in the same changeset.
2. **New: for the owner to overturn (design).** `from_backup` with no backup target after the changeset is refused with R0904 and new words. Release 10 gave this case no code. R0904 is the target's "deleted while volumes are backed up to it"; a code of its own is the supervisor's to give.
3. **New: for the owner to overturn (design).** `from_backup` with `backup: off` stays refused (P0525, new words). The record of what a volume was made from lives in `volume_backup`, which only a backed-up volume has.
4. **New: for the owner to overturn (design).** R0307 does not open while a volume is being made from a backup, or while R0308 holds its runs. Its period starts again when that ends.
5. **New: for the owner to overturn (design).** A backup tagged with no store, or `none` (as `agent backup` by hand may be), is not another store's.
6. **New: for the owner to overturn (design).** A change to the backup target after R0308 opened lets one run through to the node's own check. So "give this store another target", the second way on, is decided by what the node finds there.
7. **New: for the owner to overturn (design).** A volume made from another store's backup counts as that store's only until this store has a good backup of its own.
8. **New: for the owner to overturn (design).** `backup continue`'s plan names the volumes made from that store's backup and not yet backed up here, and those whose node found that store's backup newest. It does not name repositories nobody has tried, since the control plane does not list the target.
9. **New: for the owner to overturn (code).** `apply --recover` leaves a volume with backup off to be made empty, and says so. A volume that already names a backup keeps it. A workload already held `recovering` is left. It reads JSON only.
10. **New: for the owner to overturn (code).** `backup continue` takes the earlier store's identity as `--store ID`, the identity R0308 names, rather than finding it.
11. **New: for the owner to overturn (code).** The server reads the root key's file once per volume and keeps each derived key in memory while it runs. The secret provider keeps no root key and has no method that derives a repository key, so `internal/secrets/file.go` could gain one and the hook go.
12. **New: for the owner to overturn (code).** A restore's run is the volume's identity, and its order is sent, with the key, in each Assign until `made_from` is recorded.
13. **New: for the owner to overturn (code).** The agent's restore test hook is kept, for `backup-node.sh restore`.

### Shapes

- `RestoreOrder` has no `key_id`. The node cannot name the root key in a wrong-key line (L5 noted the same). It should gain `KeyID string \`json:"key_id,omitempty"\``, as `BackupOrder` has.
- `controller:backups` reads neither `workload.hold` nor `workload.mounts` (above).

### For others' files

- `scripts/release-10-shapes.sh:326` and its PASS 2.3 sentence (above).
- `internal/api/volumes.go`, `volumeReplace`: the put it makes carries only class, size and replacements. So it also puts `backup`, `backup_every` and `backup_keep` back to their defaults: a volume with backup off is backed up after a replace. This was there before this slice.
- `internal/session/serve.go`, `internal/cli/backups.go:91`, `internal/agent/agent/backup.go` (above).

### For the ADRs and `CONTEXT.md`

The ADR on volumes: "A volume that names a backup is made from it by the node that first holds it; the plan says which backup, that later writes are not in it, and which workloads start on it; once made, its row names the backup, when it was taken and which store wrote it, and the field cannot be set again without replacing the volume." The ADR on backups: "Each backup is tagged with the store that ordered it. A store writes a volume's repository only when the newest backup there is its own, none, or the store its target says it carries on from (`continues`); otherwise nothing is sent and [other-writer] is open on the volume until a person runs `backup continue` or gives the store another target." `CONTEXT.md`: **carries on from** (a store's target names the earlier store whose backups it now writes after); avoid "takeover", "owner".

### Invariants the steps prove

1. A fresh store made from another store's backups writes nothing into that store's repositories until a person says it carries on (L6.3; the break).
2. The old store, back, writes nothing after the new one carried on: the node's check refuses it (L6.3a, fake node).
3. Nothing starts empty in place of a backup: a volume whose backup is missing is not made, and its workload does not start (L6.7).
4. A tenant's admin cannot point another tenant's volume at a backup or let a store write (L6.5).
5. A volume's key goes only with its own volume's orders, and is never written by the fake node (L6.0).

### The feature-table sentence

"A lost machine's tenant comes back on a fresh store: `apply --recover` makes each backed-up volume from its newest backup and holds every workload but those named; the row names the backup, its time and the store that wrote it; the fresh store writes into the old repositories only after `backup continue`, and the old store, back, is refused by its node."

## Build log: bakL6b

Built on `49739dd`, release 10, node protocol 14. One builder, in its own worktree, on the laptop and on the test machine L3 and L5 used (Ubuntu 24.04, amd64, restic 0.16.4, rest-server 0.15.0); nothing committed. No seed, release, controller declaration or node protocol change, and no diagnosis code allocated: `debug seed --check` prints `ok sha256:8b24b768...` and `debug protocol --check` prints `ok sha256:86e44a6b...` at protocol 14. The real node's half of what L6 built with fake nodes, the lines L6 named outside its files, and one addition asked for during the slice: the backup of an empty volume.

### What was built

- **The real agent takes a restore order from the control plane.** Nothing in the agent had to change for it: L5's restore runs from `Volume.Restore` as before. What changed is that the order now comes from the server. `scripts/backup-node.sh restore` declares the backup target to the control plane (https, its credential a secret, its authority `ca`), and each volume of L5's steps is declared with `from_backup` (`newest` or an identifier); the Assign's restore order carries the volume's repository key, derived from the root key. The test hook is gone: `testRestoreOrders` and its import in `internal/agent/agent/restore.go`, and its marked line in `agent.go`. The script's hook files and `NEXTGEN_TEST_RESTORE_ORDERS` went with it.
- **The real agent's one-writer check** (`internal/agent/agent/backup.go`). `BackupJob` gains `Continues`, filled from the order's `continues`. In `RunBackup`, after the repository is unlocked and before anything is sent, and only when the repository was already there, the agent lists its backups and reads the newest one's `store=` tag (`otherWriter`). When the tag names a store that is not this one, not `continues`, and not `none` or nothing, the run fails with nothing sent, and the report's `Store`, `Backup` and `TakenAt` are that backup's: "the newest backup of home/files at the target was written by store S at T, and this store does not carry on from it; nothing was sent". The controller then opens R0308 from the report, as it does for the fake node.
- **A node below protocol 14 is not sent a volume to be made from a backup** (`internal/session/serve.go`, `assign()`). The backup orders are now read for every session, and `withholdRestores` leaves out of the set each volume that names a backup and goes without a restore order, and every instance that attaches it. That is any such volume sent to an agent below 14, and one sent to an agent at 14 whose order could not be made (the target's credential or the key could not be read). Each volume is one line through the existing path for a withheld assignment: the server's log ("node N: ...") and `nextgen node NAME` ("not served"): "volume home/late, to be made from backup newest, is not sent to node fake-b, nor the instances that attach it (late/0): its agent speaks protocol version 13, below 14, takes no restore order, and would make the volume empty; it is sent once the agent is upgraded". At 14 with no order the reason reads "its restore order could not be made (the line before says why) ...". `backupOrders` moved up, before the secrets are read, so no secret of a withheld instance is read for the set.
- **`view volume` names the store** (`internal/cli/backups.go`): "made from backup B, taken T, written by store S", or "which names no store that wrote it" when the backup has no store tag or `none`.
- **`volume replace` keeps the volume's backup** (`internal/api/volumes.go`, `volumeReplace`): the put it makes now carries `backup`, `backup_every` and `backup_keep` as stored. `from_backup` is still cleared, so the volume starts empty. Before, they went back to their defaults: a volume with backup off was backed up after a replace.
- **The backup of an empty volume** (added during the slice; `backup.go`, `restore.go`). restic 0.16.4 saves no backup of an empty directory ("Fatal: unable to save snapshot: snapshot is empty", exit 1), and its `backup --help` has no flag for one (none of `--force`, `--stdin`, `--files-from` makes one of an empty folder). So every run of a new volume failed until its app wrote, and after one period with no good backup R0307 opened on a volume that had lost nothing. Now, when the volume's `data` is empty, the agent backs up a folder of its own (`DIR/backup-empty/RUN`) holding one empty file, `.nextgen-empty-volume`, with the usual tags plus `empty=1`, and removes the folder after. The run is good and its log line says so: "backup run R of home/blank: done: backup B records the volume empty: its data directory held nothing, and one empty marker file was sent in its place; ...". A restore of a backup tagged `empty=1` restores nothing and makes `data` empty, with the owner and mode the `top=` tag keeps. Chosen over reporting a good run that sends nothing because the target then lists a backup: the controller's "the target lists it" check holds, `backup try list` shows it, the retention count is right, and a volume made from it is made rather than refused with "the target holds no backup".
- **The agent no longer imports `internal/secrets`** (asked for during the slice: `scripts/stage4.sh`'s import rule failed on main). `restore.go` (L5's) called `secrets.BackupKeyID` for the wrong-key line, which brought the store, admission and view into the agent. The identifier is now written out in the agent (`backupKeyID`: 16 hex digits of SHA-256 over "nextgen backup repository key id\x00" and the key), with a comment that it must equal `secrets.BackupKeyID` and that L5.3 fails if it does not. `GOOS=linux go list -deps ./internal/agent/... | grep 'k8s-nextgen/internal/' | grep -Ev '/internal/(agent|nodeproto|timing|ident|rev|authority/trust|restic)(/|$)'` prints nothing.
- **`scripts/backup-node.sh restore`**: L6.8 (the ordered run with the order's key and authority), L5.1 to L5.6 through the control plane, L6.9 and L6.10 (the one-writer check), L6.12 (an empty volume). With no argument it runs L3's steps as before; its http path is unchanged.
- **`scripts/backup-restore.sh`**: L6.7 now also checks that `volume replace --empty` keeps backup, backup_every and backup_keep (the volume notes declares them); a new step L6.11 with fake-b at protocol 13.

### Results

From `experiments/first-build`:

- `BACKUP_SSH="ssh -F <config> <the machine>" BACKUP_VG=ngbackup NEXTGEN_LINUX=<this tree's Linux binary> bash scripts/backup-node.sh restore`, ending `backup-node.sh restore: L6.8, L5.1 to L5.6, L6.9, L6.10 and L6.12 passed` (L6.8 to L6.10's figures from the run before L6.12 was added, L6.12's from the first run with it; the last run passed every step):
  - `PASS L6.8 a backup the control plane orders is taken by the real agent with the key and authority the order carries: the target lists it, tagged with this store, and volume_backup names it`: "backup run ... of home/pg-data: done: backup eeab1f21, 27026697 bytes added of 48089835 read, 1 backups listed at the target, 4.9 s"; tagged `store=` the root tenant's identity, `key=697939b911e40d1f`, `volume=home/pg-data`.
  - `PASS L5.1 a volume made from a backup: every file has the SHA-256, owner and mode it had in the snapshot, and Postgres starts on it (the order from the control plane, with the key it carries)`: the volume declared with `from_backup: newest`; 1 299 entries equal the snapshot's; `view volume`: "made from backup 06c4eaf0..., taken 2026-12-12T18:31:36.88578549Z, written by store 01a26b85-..."; pg started with no initdb and its writer went on from row 106 (the last acknowledged before the backup, 105).
  - `PASS L5.6`: 48 176 960 bytes in 1 271 files restored and checked in 1.1 s (40.2 MiB/s), 3.5 s in all, the target on loopback over https.
  - `PASS L5.2 the agent is killed half way: the instance never started, and after the restart the volume is whole` (the volume declared with `from_backup` naming the backup).
  - `PASS L5.3 a wrong key: no volume is ready, no instance started, and R0112 says the key is not the one`: a repository written under another root key; "the backups of home/wrongkey do not open under this cluster's key (identifier 0de0eebc487ff048); nothing was made, and nothing starts empty".
  - `PASS L5.4 no backup at the target: the same, and the line says so`.
  - `PASS L5.5 a labelled volume of the same name on the node: nothing is made, and the sentence names it`.
  - `PASS L6.9 the real agent's one-writer check: a run this store orders on a repository whose newest backup another store wrote sends nothing, the target's count is unchanged, and [other-writer] opens naming that store`: a first store's backup of home/files written by hand with `--store`; this store's ordered run: "failed: the newest backup of home/files at the target was written by store 1caa421a-... at ..., and this store does not carry ..."; R0308 open with those facts; 20 s later the repository still lists 1.
  - `PASS L6.10 after backup continue names the first store, the next run writes, tagged with this store, and [other-writer] ends`: "it lets 1 volumes write: root/home/files (its node found its backup newest, taken ...)"; the next run's backup tagged this store; the repository lists 2.
  - `PASS L6.12 a new, empty volume's ordered run ends good: the target lists a backup that records it empty, the row has no failure, and a volume made from that backup is empty, with its owner and mode`: "backup run ... of home/blank: done: backup 65a3c533 records the volume empty: its data directory held nothing, and one empty marker file was sent in its place; 1 backups listed at the target, 4.8 s"; tagged `empty=1` and `top=70:70:0755`; one run ordered before the node had made the volume (below); the volume made from 65a3c533 has an empty `data`, 70:70 0755, and its own first run made backup b67d488a with no failure.
- `NEXTGEN=<this tree's binary> bash scripts/backup-restore.sh`: `PASS all steps`, with:
  - `PASS L6.7 (added) a volume ordered from a backup the target lacks is not made, and its workload does not start; volume replace --empty clears from_backup, keeps backup, backup_every and backup_keep, and it starts empty; from_backup on a volume its node made is refused [made]`: after the replace, `backup=on backup_every=7200000 backup_keep=3`, as declared.
  - `PASS L6.11 (added) a node below protocol 14 is sent neither a volume to be made from a backup nor the instances that attach it, and the server and node fake-b say why; at 14 the volume goes with its restore order and is made from the backup`: at 13, the line above in the server's log and under `node fake-b`; 3 s later fake-b has no volume late, noted no restore order and was sent no instance of late; started again at 14, the restore order reached it, late was made from the newest backup and is ready, and `node fake-b` withholds nothing.
- `BACKUP_SSH=... BACKUP_VG=ngbackup bash scripts/backup-node.sh` (no argument, L3's steps, on the new agent): `backup-node.sh: L3.1 to L3.6 passed; L3.7 not run`.
- Pins: `nextgen debug seed --check`: `ok sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20`; `debug protocol --newest`: 14; `debug protocol --check`: `ok sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a`. Nothing under `internal/kinds`, `internal/release`, `internal/nodeproto`, `internal/controllers` or `internal/admission` changed.
- `gofmt -l cmd internal`: nothing. The import check above: nothing.
- `scripts/precheck.sh scripts/backup-restore.sh`, NEXTGEN unset: build 2 s, vet 0 s, imports, stage1 53 s, stage1-symlink 53 s, backup-restore 40 s, `PRECHECK PASS`.
- `BACKUP_SSH=... BACKUP_VG=ngbackup scripts/precheck.sh scripts/backup-node.sh restore`, NEXTGEN and NEXTGEN_LINUX unset (the script built its own Linux binary from the tree): build 2 s, vet 0 s, imports, stage1 55 s, stage1-symlink 53 s, backup-node 184 s, `PRECHECK PASS`. Both prechecks ran on the final tree, the agent's import change included.

### Breaks

Each on a binary built with the one change, the source restored after:

- **The one break the brief asked for: the agent's tag check removed** (`if false && !made` before the snapshot listing). `scripts/backup-node.sh restore` on the machine passed L6.8 and L5.1 to L5.5, then failed at L6.9: "volume_backup files's last_error is \"\" after 120 s, want \"written by store dec3f170-...\"", and the row showed `newest f809cd57...`, `listed 3`, `failures 0`: this store wrote over the first store's backup, twice. Restored, L6.9 passes.
- **`withholdRestores` not called** (`assign()`). `backup-restore.sh` failed at L6.11: "... is not in b.out after 20". In its kept work folder fake-b at protocol 13 had made volume home/late empty, attached it, and been sent late/0: the data loss the step guards.
- **`volumeReplace`'s three copies off** (`if false && view.FHas(...)`). `backup-restore.sh` failed at L6.7: "replace --empty did not keep the volume's backup as declared (backup on, every 2h, keep 3): backup=on backup_every=86400000 backup_keep=14", the defaults.
- **`view volume`'s store**: the step was written first; run against the old line, L5.1 failed at the made-from line, which had no store.
- **The empty volume's branch off** (`false && err == nil && len(ents) == 0`). `scripts/backup-node.sh restore` passed up to L6.10, then failed at L6.12: "volume_backup blank's newest is \"\" after 120 s", with `failures 8` and `last_error "restic backup: restic failed (exit 1)"`. Restored, L6.12 passes.

### Differs from the plan and the brief

- **No `RestoreOrder.KeyID`** (`internal/nodeproto` is not this slice's). What it costs: a restore order carries the repository key but not the root key's identifier, so the agent cannot name the cluster's key in a wrong-key line. It names the identifier of the repository key the order gave (L5.3: "do not open under this cluster's key (identifier 0de0eebc487ff048)"), which `backup key check --tenant ... --volume ...` prints too, but which differs per volume and does not match the `key=` tag a backup carries (the root key's). A person reading R0112 has to run `backup key check` for that volume to compare, and cannot tell from the line alone whether the cluster's root key changed or the backup was written by another cluster. The script reads the expected identifier from `backup key check` for that reason. `KeyID string \`json:"key_id,omitempty"\`` on `RestoreOrder`, filled as `BackupOrder`'s is, would close it.
- **The tag check runs only when the repository was there before the run.** A repository the run itself made holds no backup to check.
- **The withheld line is the existing one, not a diagnosis.** The brief allowed either; a diagnosis needs a code.
- **Withholding also at 14 when the order could not be made.** The brief named only protocols below 14; the same empty volume follows at 14 when `backupOrders` drops the order (a missing credential or key), so the same rule covers it.
- **L6.12 is new** (the empty volume), asked for during the slice.

### Shortcuts

- The first store in L6.9 is a backup written by hand with `agent backup --store FIRST`, not a second control plane. The agent reads only the tag.
- L6.9 waits 20 s after the refused run to show no second write (the volume's `backup_every` is 1m); it does not wait out a period.
- L6.11 uses the fake node at 13, not an agent of release 9.

### Not verified

- An agent of release 9 (protocol 13) against this server: the fake node at 13 stands in.
- The case at 14 where the order could not be made (a target whose credential cannot be read): read in the code, not run.
- A volume with `from_backup` whose backup target was then deleted: `view.BackupOrders` returns no orders without a target, so no ref names the restore, and the volume would be sent to a node at 14 without an order and made empty. Admission refuses deleting a target while volumes back up to it (R0904); a volume with `from_backup` and backup on is such a volume, so the path should be closed there. Not run.
- `nextgen backup restore` with no cluster (`cmd/nextgen/backup_offline.go`, not this slice's) of an empty volume's backup restores the one marker file into the folder it is given; the agent's restore is the one that knows the tag.
- An empty volume that later gets data: by the code its next run is an ordinary backup. L6.12's second run is of the volume made from the empty backup, which is empty too.
- **The first order of a new volume can reach the node before the node has made it** (seen in L6.12's first try): the run fails "the volume is not made on this node: nothing to back up", `failures` is 1, and the next order comes `min(period/4, 1h)` later, so an hour for the default period of a day. R0307 does not open for it. Not fixed: the order is the controller's and the refusal is the agent's; holding a volume's run until its node reports it made would close it. L6.12 sets `backup_every: 1m` so the retry comes in 15 s, and allows that one failure and no other.
- By the code, a `data` directory that holds only a hidden file is not empty and is backed up as before. Not run.
- Two stores alive at once on a real node beyond L6.9's one ordered run and its retry.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** `agent backup` by hand runs the same check. Without `--store` it names no store, so it is refused on a repository whose newest backup a store wrote, and its own backup is tagged `store=none`, which stops no one. With `--store S` it writes as S.
2. **New: for the owner to overturn (code).** A volume to be made from a backup is withheld at protocol 14 too when its restore order could not be made.
3. **New: for the owner to overturn (design).** A volume withheld for its restore is said through the existing withheld-assignment line (log and `node NAME`), with no diagnosis code. Nothing opens on the volume or the workload; the workload is placed and not ready. A code of its own is the supervisor's to give.
4. **New: for the owner to overturn (design).** The backup of an empty volume is a backup the target lists, of one empty marker file tagged `empty=1`, and a restore of it makes the volume empty. The alternative, a good run that sends nothing, leaves the volume with no backup at the target.
5. **New: for the owner to overturn (code).** The marker's name, `.nextgen-empty-volume`, and the tag `empty=1`.
6. **New: for the owner to overturn (code).** `volume replace` keeps backup, backup_every and backup_keep, and clears from_backup.
7. **New: for the owner to overturn (code).** `view volume` says "which names no store that wrote it" for a backup tagged with no store or `none`.

### For others' files

- `internal/nodeproto`: `RestoreOrder.KeyID` (above).
- `cmd/nextgen/backup_offline.go`: a backup tagged `empty=1` could restore as an empty folder there too.
- `scripts/release-10-shapes.sh` section 4 asks that a volume with a pending restore be withheld from a session below 14: built here.

### For the ADRs and `CONTEXT.md`

The ADR on backups: "Before each run the node reads the store tag of the newest backup in the volume's repository, and sends nothing when another store wrote it, one its target does not carry on from; the control plane checks the same, and either refuses. A node too old to take a restore order is not sent a volume to be made from a backup, nor the instances that attach it. An empty volume's backup is one marker, tagged empty, and restores as an empty volume." The ADR on volumes: "Replacing a volume keeps its backup settings and drops what it was made from." `CONTEXT.md`: no new term.

### Invariants the steps prove

1. Two stores never write one repository on a real node: the second store's ordered run sends nothing until `backup continue` names the first (L6.9, L6.10; the break).
2. Nothing starts empty in place of a backup on an old node: a node that cannot take a restore order gets neither the volume nor its instances (L6.11; the break shows the volume made empty).
3. A volume made through the control plane is the backup file for file (L5.1), with the key the order carries; a wrong key or no backup makes nothing (L5.3, L5.4).
4. A new, empty volume's first run is good, and a volume made from that backup is empty (L6.12).
5. A replace keeps the volume's backup settings (L6.7).

### The feature-table sentence

"A real node makes a volume from the backup its control plane names, with the key the order carries; it refuses to write a repository another store wrote last until `backup continue`; a node too old for restore orders is not sent such a volume; and a new, empty volume backs up as empty."

## Build log: L8

Built on `49739dd`, release 10, node protocol 14. One builder, in its own worktree, on the laptop and two fresh virtual machines (2 GiB, 2 CPUs, Ubuntu 24.04, an empty second disk each); nothing committed. No seed, release, controller declaration or node protocol change: `debug seed --check` prints `ok sha256:8b24b768...` and `debug protocol --check` prints `ok sha256:86e44a6b...`. The machine runs that reached the restore used the other builder's first part of the real agent's restore (bakL6b), applied with `git apply` to `internal/agent/agent`, `internal/session/serve.go`, `internal/cli/backups.go` and `internal/api/volumes.go`. Those files are not this slice's and are not changed here.

### What was built

- **`scripts/lose-the-machine.sh`.** Four modes:
  - `fake`: D.0. It builds the binary and runs today's fake-node scripts with `NEXTGEN` set to it. The plan's names map to them: backup-shapes is `release-10-shapes.sh`; backup-fake is `backup-schedule.sh` and `backup-restore.sh`; backup-plan is `backup-plan.sh`. `store-backup.sh` and `backup-offline.sh` run beside them and print SKIP where no rest-server binary is installed (the laptop has none).
  - No argument: D.0, then D.1 to D.15 on the machines named by `LOSE_A_SSH` and `LOSE_B_SSH` (`LOSE_SSH_CONFIG` names the ssh configuration file). Their values come from the environment or `experiments/local.env` and are never printed. Without them, D.1 to D.15 print SKIP.
  - `machines`: D.1 to D.15 only.
  - `clean`: after a failed run, `h destroy` on each machine that holds this script's helper. A machine without it is not touched.
  - It refuses a machine marked live, one with an installation (`/etc/nextgen`, `/var/lib/nextgen`, `/usr/local/bin/nextgen`) or with this script's work folder, one that is not amd64, and one with no empty second disk. It never creates, starts or stops a machine. The target's name is `backup.lose.test`, in each machine's `/etc/hosts`, with a certificate from an authority made for the run. No DNS record or real credential is touched.
  - On the laptop: a work folder under `TMPDIR`, kept after a failure and removed after a pass. In it, `kept/` holds the three things (D.5).
  - On each machine: `/var/tmp/nextgen-lose` holds the bundle, a helper `h` (field, diag, acked, sampler, list, count, journal, destroy), and `restore-fresh.sh` beside the bundle's `install.sh`.
  - `LOSE_TEST_BREAK=nohold` names the writer to `--run` as well, so it is not held.
- **`scripts/home-trial/restore-fresh.sh`.** Decision 3's steps 1 to 6 as one command, run as root on the fresh machine.
  - It takes `--key`, `--declarations DIR` (one file per tenant: `root.json` and `root.NAME.json`), `--credential` and `--run NAME...`. Optional: `--bin`, `--node`, `--volume-group`, `--store-repo`, `--server-env` and `--wait`.
  - It prints each command as a person would type it (`$ ...`) and each step's seconds.
  - It stops before the lift. It writes the lift's changeset for each tenant, each held workload put again with `hold: none`. It prints the `plan`, `apply` and `backup continue --store ID` commands and runs none of them.
  - It refuses a machine marked live or one with an installation. A wrong key stops it at step 1: its own folder is removed and nothing else is changed.

### Results

From `experiments/first-build`:

- `env -u NEXTGEN bash scripts/lose-the-machine.sh fake` (with the bakL6b patch applied): `PASS D.0 the fake-node steps: backup-shapes, backup-fake, backup-plan (today's scripts: release-10-shapes (pass) backup-schedule (pass) backup-plan (pass) backup-restore (pass) store-backup (SKIP L4.1 to L4.5, no rest-server here) backup-offline (SKIP L7.1 to L7.3, no rest-server here))`.
- `LOSE_SSH_CONFIG=... LOSE_A_SSH=... LOSE_B_SSH=... bash scripts/lose-the-machine.sh machines`, period one minute:
  - `PASS D.1 the target runs on B and refuses a delete from the cluster's credential (rest-server 0.15.0, its release's SHA-256, append-only with private repositories, over TLS from the run's authority as backup.lose.test; a DELETE of a repository's config with the cluster's credential: HTTP 403, and the repository still opens)`
  - `PASS D.2 A is installed fresh; pg and its writer run; the plan of the app warned of nothing, because a target is declared (install.sh install --backup from the bundle; the writer at row 28)`
  - `PASS D.3 on a period of one minute, three backups of home/pg-data and one of the store are at the target; get backup names the newest (3 of pg-data; get volume_backup pg-data's newest is ce6fa59ae5c7..., the target's newest)`
  - `PASS D.4 the target's files hold no row of the writer's and no secret's value; restic with a wrong key opens nothing (30 files at the target hold neither a line of pg_hba.conf, plain in the volume, nor the tenant's marker, plain in the store's files, nor the pg password's value; the writer's rows are integers and times in Postgres's own format, so the volume's text stands for them; backup list under a wrong key reads no backup)`
  - `PASS D.5 the laptop holds the three things and nothing else: the key (its identifier equals the running one), the declarations, the target's address and credential (./credential ./declarations/root.home.json ./declarations/root.json ./recovery.key ; the address and the target's authority are in root.json's backup_target; key 1efc2699977f4813)`
  - `PASS D.6 the target stops answering: [stale] opens on home/pg-data and [store-stale] on the target within two periods of the last good backup; S seconds, measured (R0307 S = 121.5 s after pg-data's last good backup, R0901 S = 120.5 s after the store's, the period 60 s; the target stopped 17.6 s after pg-data's last good backup)`
  - `PASS D.7 the target answers again: the next run is good and both close; the writer's last acknowledged row before this backup began is N1, the first after it ended is N2 (N1 = 2314, N2 = 2354)`
  - `PASS D.8 the writer goes on to row N3; then A is destroyed: the installation purged, the volume group and its signatures removed, and A is not contacted again (N3 = 2772; 0 backups of pg-data were made after 23a107f67ed2... before the agent stopped)`
  - `PASS D.9 on B, with a wrong key: fetch brings nothing and says the key is not the one; an install under that key makes no volume and starts nothing, and R0112 says why (the wrong key a13b5a40b0ad8258: fetch wrote nothing, restore-fresh.sh stopped at its first step with the machine unchanged; an install that runs under a key not the one, the server's own new key 71ddf86f2f6bbffc: no logical volume, pg not started; then removed with --purge)`
  - `PASS D.10 on B, with the right key: install, fetch, secrets adopted (no value typed or printed), apply --recover with pg named to run (restore-fresh.sh, 7 adoption lines, the credential's value in none of its output)`
  - `PASS D.11 pg-data is made from the newest backup; pg starts and replays; the writer is held and has written nothing (made from 23a107f67ed2..., the newest the target lists; the writer held (recovering), never placed)`
  - `PASS D.12 the rows are 1 to K with no gap and N1 <= K < N2; rows K+1 to N3 are not there: the gap is stated as a count of rows and as seconds between the backup and the loss (rows 1 to 2316, 2314 <= 2316 < 2354; rows 2317 to 2772 lost: 456 rows, 44.0 s from the backup's time to the writer's last acknowledged row on A)`
  - `PASS D.13 the plan of the lift names the writer; after the lift it signs in with the adopted password and goes on from K+1 ("writer: from 2316", then ack 2317)`
  - `PASS D.14 backup continue: B's first backup is good; before it, [other-writer] was open and nothing was sent (B's backup a26e1438c7d6...; R0308 ended; the target now holds 5)`
  - `PASS D.15 the time to recover, from the install's first line to the writer's first acknowledged row, with each part's seconds (28.8 s from restore-fresh.sh's first line: fetch 1.3 s, install 2.4 s, tenants and adoption 0.2 s, apply --recover 0.1 s, the volume made and pg ready 7.5 s, the checks 0.1 s, the row check and the lift's plan 12.6 s, the lift to the first row 4.1 s)`
  - `lose-the-machine.sh: D.1 to D.15 passed. A was destroyed; B holds the restored cluster, the target and the volume group nglose: give it back fresh`
- `scripts/precheck.sh scripts/lose-the-machine.sh fake`, `NEXTGEN` unset: `stage1 passed`, `stage1-symlink passed`, `lose-the-machine passed`, `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal`: nothing.

### The break

The hold on the writer was skipped: with `LOSE_TEST_BREAK=nohold`, `restore-fresh.sh` is given `--run pg --run pg-writer`, so `apply --recover` starts the writer as well as pg. Run on the same two machines after `clean`:

- `LOSE_TEST_BREAK=nohold LOSE_SSH_CONFIG=... LOSE_A_SSH=... LOSE_B_SSH=... bash scripts/lose-the-machine.sh machines`: D.1 to D.10 pass, then `FAIL in step "D.11 pg-data is made from the newest backup; pg starts and replays; the writer is held": the writer is not held: hold "none", placed on "node-b"`.
- The hook is off unless the variable is set, so the code is unchanged. The passing run above (m8) is a run without it.

The break is in what the demonstration asks of `apply --recover`, not in the code of `apply --recover`. That `apply --recover` holds every workload `--run` does not name is L6's, shown by `backup-restore.sh`.

### Defects found by running, and fixed in the two new files

- `apply` does not print the plan, so D.2 runs `nextgen plan` before it applies.
- A transient unit (`systemd-run`) is gone once it is stopped, so D.7 could not start the target again. The target is now a unit file.
- The writer is OOM-killed about every two minutes at its 64Mi under gVisor, and starts again as a new generation. The sampler read only the first generation's log, so N3 stayed at the row where that generation died and D.8 failed. It now reads the newest generation's log each time.
- The store's backup holds the sealed file at `server/secrets.sealed`, not at its top.
- A check by command line (`pgrep -f runsc`) matched its own shell. It now matches the process name.
- awk printed the loss time as `1.7971e+09`, so the gap in seconds came out as -2031 s. It is now printed with three decimals.
- B's journal outlives `remove --purge`, so lines from an earlier run on the same machine were read as this run's. B's journal reads now start at the time of D.10.

### Differs from the plan

- **D.9's install under a wrong key is an install with the server's own new key.** The server refuses a root key file that has no `secrets.sealed` and no `secrets.adopt` beside it (`internal/secrets/file.go`). So no server starts under a wrong key file alone. The install that does run under a key that is not the one is a fresh install that makes its own key. Its node is ordered to make pg-data from the backup and makes nothing (R0112, in the node's words). The wrong key file itself is shown twice: `backup fetch` writes nothing and names the key's identifier, and `restore-fresh.sh` stops at step 1 with the machine unchanged.
- **D.15 starts at `restore-fresh.sh`'s first line**, which fetches the store's backup before the install. The parts are restore-fresh's six steps, then the row check and the lift's plan, then the lift to the writer's first acknowledged row. Two things are not in it: finding the three things, and the first image pull on B, which happened during D.9.
- **Decision 3, step 3, needs the tenants first.** `secret adopt --tenant root/home` needs the tenant to exist. So restore-fresh applies `root.json`'s tenants alone and adopts the secrets of the root and of each tenant. Then it applies `root.json` whole, whose backup target names the adopted credential.
- **The row check is a job.** `pg-check` (lifecycle job, the postgres image) calls pg, reads the adopted pg password, and runs `select count(*), min(n), max(n) from acks`. Its output is read with `nextgen logs`. It is applied on its own, not under `--recover`.
- **D.4's markers stand for the rows.** The writer's rows are integers and times inside Postgres's own pages. The script greps the target's files for three markers, each first shown plain where it was made:
  - a line of `pg_hba.conf` in the volume;
  - the tenant's description in the store's files;
  - the pg password's value, read from the node's secrets ramfs, sent to B on stdin and never printed.
- **N1 and N2 come from two sources on one machine.** The agent's journal gives the run's start and end. A sampler on A reads the writer's last acknowledged row every 100 ms. Both use A's clock. If a run ended after D.7's and before A's agent stopped, D.12 takes N1 and N2 from the run that made the backup B was restored from.
- **"Get backup" is `get volume_backup pg-data --field newest`.** The target's count is read with `nextgen backup list` on A, which needs no server.
- **The store's repository is the target's address with `/store`**, set in A's `backup.env`. B's store backup is not turned on, so B writes nothing into A's store repository.
- **Both the target and the restored cluster are on B**, as decision 5 says.

### Shortcuts

- The period is one minute. The server's test hooks set it (`NEXTGEN_BACKUP_PERIOD`, `NEXTGEN_STORE_BACKUP_PERIOD`), and a timer drop-in runs the store's backup every minute.
- The sampler and the target are systemd units the script makes. `h destroy` removes them.

### Not verified

- Whether main without the bakL6b patch makes a volume from the control plane's restore order on a real agent. The one run on the unpatched build stopped at D.8, before the restore.
- The real agent's one-writer tag check (bakL6b's). B carried on after `backup continue`, and A never came back.
- A target that outlives both machines (decision 5).
- A larger volume. pg-data held about 48 MB, and the restore's time grows with the data.
- The empty-volume refusal bakL6b noted (restic 0.16 refuses an empty snapshot). pg-data is never empty once Postgres starts, and no D step backed up an empty volume.
- Only the writer's hold was broken on purpose. The other sub-steps each failed once on a real defect while being built (above), not on a planned break.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** D.9's "install under that key" is an install with the server's own new key, since a key file with no sealed file is refused when the server starts.
2. **New: for the owner to overturn (code).** The store's repository is the target's address with `/store`. `restore-fresh.sh` reads it there unless `--store-repo` says otherwise.
3. **New: for the owner to overturn (code).** `restore-fresh.sh` takes the declarations as one file per tenant, named by its path (`root.json`, `root.home.json`). It reads only tenants directly under the root, and takes the target's address and authority from `root.json`'s backup target.
4. **New: for the owner to overturn (code).** `restore-fresh.sh` applies the root's tenants before `secret adopt`, then the root's file whole.
5. **New: for the owner to overturn (code).** The demonstration's destroy of A leaves the distribution's packages installed (skopeo, umoci, nftables, lvm2, restic).
6. **New: for the owner to overturn (code).** `lose-the-machine.sh clean` touches only a machine that holds its helper.

### For the ADRs and `CONTEXT.md`

The ADR on backups: "A lost machine is brought back on a fresh one from three things a person keeps: the recovery key, the saved declarations, and the target's credential. The store's newest backup gives the sealed secrets, which the fresh store adopts. Each backed-up volume is made from its newest backup. Every workload but the databases named is held until a person lifts it. The fresh store writes into the old repositories only after `backup continue`." No new term.

### Invariants the steps prove

1. A volume comes back from the newest good backup, whole. Its rows run from 1 to K with no gap, and K lies between the last row acknowledged before that backup began and the first acknowledged after it ended (D.12).
2. A wrong key makes nothing: no file fetched, no volume, no instance (D.9).
3. The writer writes nothing until a person lifts its hold. Then it goes on from K+1 with the adopted password (D.11, D.13; the break).
4. The target holds nothing plain and refuses a delete from the cluster's credential (D.1, D.4).
5. The fresh store sends nothing to the old repositories until `backup continue` (D.14).

### The feature-table sentence

"A lost machine comes back: on a fresh machine, `restore-fresh.sh` takes the recovery key, the saved declarations and the target's credential. It fetches the store's newest backup, adopts its secrets, makes each volume from its newest backup and starts the databases named. It holds everything else until a person lifts it, and prints how old each backup is."

## Build log: bak1st

Built on `ea159f2`, release 10, node protocol 14. One builder, in its own worktree, on the laptop and on the test machine bakL6b used (Ubuntu 24.04, amd64, restic 0.16.4, rest-server 0.15.0); nothing committed. No seed, release, controller declaration or node protocol change, and no diagnosis code allocated. The gap bakL6b listed: a new volume's first backup order reaches the node before the node has made the volume, the run fails, and at the default period the next order comes an hour later.

### What was built

- **The agent holds an order for a volume it is still making** (`internal/agent/agent/backup.go`, `volMade`, called from `backupRun`). Before, `backupRun` read the volume's state once, as the order came, and a volume not yet made failed at once: "the volume is not made on this node: nothing to back up". The volume and its first order often come in one Assign, and `backupAssign` starts the run while the volumes loop is still making it (lvcreate, mkfs, the mount). Now the run waits, reported `running`, while all of these hold: the volume is in the node's last Assign and active; this agent has not recorded it made, missing or aside; the run is still in the last Assign; and less than `backupHold`, five minutes, has passed. It then runs if the volume is made, and fails with today's line if it is not. The agent's log says how long it held: "backup run R of home/blank: held 0.8 s until the volume was made on this node", or "... held 300.0 s for the volume to be made on this node, and it is not" before the failure line. `backups` keeps the runs the last Assign orders (`ordered`), set at the end of `backupAssign`.
- **What a real failure looks like is unchanged.** A volume the agent tried to make and could not (recorded missing, for example a labelled volume beside it, or no room), one set aside, one no longer in the Assign, or one whose run is no longer ordered fails at once with the same line. One never made fails after five minutes with the same line. The controller is unchanged, so its failures, its retries and R0307 are as before.
- **Why the agent and not the controller.** The controller cannot read that the node has made the volume under its present declaration: `kinds.BackupsDeclaration()` reads `volume_node`'s `volume`, `node` and `state`, and "reported made" is `volume_node.contents` = `existing`, which it does not read. Reading it changes the declaration and moves the seed pin, so (b) was not built. The agent is where the race is, needs no message or declaration change, and its hold also covers a second window found while reading: after a restore, `restoreSet` reports the restore done before `vols.ready` records the volume made, so the backup the controller orders at once can meet the same refusal.
- **`scripts/backup-node.sh restore`, step L6.12, tightened.** Volume blank is declared at the default period (no `backup_every`, so a day), and so is the volume made from its backup. The step now fails on any failed run of blank in the agent's log (before, it let "the volume is not made on this node" through), requires the first good backup to be the first run, and requires that backup to be taken within 30 s of the volume being made, by the agent's own record of making it (`DIR/volume-records/ID.json`, `at`) against `volume_backup.newest_at`. It prints when the run was ordered against when the volume was made, how long the agent held it, and how long after the apply the row was good. The volume made from the empty backup must have no failed run either.
- **No step on fake nodes.** The fake node makes a volume and answers its backup order in the same call (`fakenode.SyncVolumes`, `syncBackups`), so the race does not arise there: a step in `backup-schedule.sh` or `backup-restore.sh` would pass with or without the change. Making the fake node race would test a copy of the agent's rule in the fake node, not the agent's.

### Results

From `experiments/first-build`:

- `BACKUP_SSH="ssh -F <config> <the machine>" BACKUP_VG=ngbackup NEXTGEN_LINUX=<this tree's Linux binary> bash scripts/backup-node.sh restore`, ending `backup-node.sh restore: L6.8, L5.1 to L5.6, L6.9, L6.10 and L6.12 passed`, rc 0, the machine left as it was found. Every step before L6.12 passed unchanged. L6.12:
  - "backup run ... of home/blank: done: backup 3dc5a108 records the volume empty: its data directory held nothing, and one empty marker file was sent in its place; 1 backups listed at the target, 5.4 s".
  - "at the default period: the run ordered -0.7 s after the volume was made (negative: before), held 0.8 s by the agent until it was made; the backup taken 4.1 s after it was made; the row good 7 s after the apply". The race bakL6b saw happened, and the hold took it.
  - "volume_backup blank: newest 3dc5a108, failures 0, no failed run in the agent's log; the target lists it, tagged empty=1 and top=70:70:0755".
  - "made from backup 3dc5a108: ...'s data directory is empty, 70:70:0755 as the top tag keeps; its own first run made backup 82d1fdd7, failures 0, no failed run".
  - `PASS L6.12 a new, empty volume's first ordered run ends good at the default period, 4.1 s after the volume was made, with no failed run: the target lists a backup that records it empty, and a volume made from that backup is empty, with its owner and mode`.
- `BACKUP_SSH=... BACKUP_VG=ngbackup scripts/precheck.sh scripts/backup-node.sh restore`, NEXTGEN and NEXTGEN_LINUX unset (the script built its own Linux binary from the final tree): build 2 s, vet 1 s, imports 0 s, stage1 54 s, stage1-symlink 53 s, backup-node 156 s, `PRECHECK PASS`. Its L6.12 passed with the same bound; the precheck removes its logs on a pass, so its figures are not kept.
- Pins: `nextgen debug seed --check`: `ok sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20`; `debug protocol --newest`: 14; `debug protocol --check`: `ok sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a`. Nothing under `internal/kinds`, `internal/release`, `internal/nodeproto`, `internal/controllers`, `internal/session` or `internal/fakenode` changed.
- `gofmt -l cmd internal`: nothing. `GOOS=linux go list -deps ./internal/agent/... | grep 'k8s-nextgen/internal/' | grep -Ev '/internal/(agent|nodeproto|timing|ident|rev|authority/trust|restic)(/|$)'`: nothing. No import was added.

### The break

The hold taken out: in `backupRun`, `volMade` replaced by the one read of the volume's state that was there before, on a binary built with that one change, the source restored after (`cmp` against a copy). `scripts/backup-node.sh restore` on the machine passed L6.8 to L6.10, then failed at L6.12: "volume_backup blank's newest is \"\" after 60 s", with the row at `failures 1`, `last_error "the volume is not made on this node: nothing to back up"`, `run ""` and `due_ms` one day ahead; the agent's log: "backup run ... of home/blank: failed: the volume is not made on this node: nothing to back up". At the default period the next order would have come an hour later. Restored, L6.12 passes (the precheck's run above).

### Differs from the plan and the brief

- No step on fake nodes (above).
- L6.12 bounds the time from the volume being made to the backup being taken, not to the row being good; the row's figure is printed. The bound is 30 s.
- The line of a run that waited five minutes and failed is today's line, unchanged, as the brief asks; the five minutes are said in the agent's log only.

### Shortcuts

- The hold polls the volume's state every 200 ms rather than being woken when the volume is made.

### Not verified

- A volume not made within five minutes (the timeout), and a run withdrawn from the Assign while held: read in the code, not run.
- A volume the agent fails to make while a run is held (it fails at once by the code); a truly absent volume's runs and R0307 on a real node: the controller and the line are unchanged, not run again here.
- The volumes loop makes volumes one at a time: a long restore ahead of a new volume in the same loop could hold the new volume's run past five minutes, and it then fails as before. Not run.
- A period of one minute with a hold longer than a period: the controller fails the run at one period ("reported run R running for a whole period") while the agent still holds it; the held run then ends when its order leaves the Assign. Not run.
- An agent restarted during a hold: by the code the held run has no record on disk, and the order still in the Assign starts it again. Not run.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** The agent holds an ordered run up to five minutes for a volume it is still making, reported running, and fails it with today's line after that.
2. **New: for the owner to overturn (code).** "Still making" is: in the last Assign and active, and neither made, missing nor aside in this agent's record. A volume recorded missing fails at once, even if a later try would make it.
3. **New: for the owner to overturn (design).** The fix is on the node, not in the control plane. A control plane that orders the first run only after the node reports the volume made (`volume_node.contents` = `existing`) would serve every node, an older agent and the fake node included, but needs `contents` among `controller:backups`'s reads, a declaration change and a seed pin that moves; or the session could withhold the order until then, outside this slice's files.

### For others' files

- None needed. If the control plane's form is wanted later: `kinds.BackupsDeclaration()` reads `volume_node.contents`, and `backupVolume` treats a volume whose record is not `existing` like one not fixed on a node.

### For the ADRs and `CONTEXT.md`

The ADR on backups: "A node holds a backup order for a volume it is still making, up to five minutes, and runs it once the volume is made; a volume it could not make fails at once." `CONTEXT.md`: no new term.

### Invariants the steps prove

1. A new volume's first ordered backup is good and is its first run, at the default period, with no failed run on its record (L6.12; the break).
2. The order may come before the volume is made, and the backup is taken within 30 s of it being made (L6.12).

### The feature-table sentence

"A new volume's first backup is taken within seconds of its node making it, with no failed run, though the order comes while the node is still making it."

## Build log: losefix

Built on `a79cbf9`, release 10, node protocol 14. One builder, in its own worktree, on the laptop and on two machines made for the run and deleted after it (Ubuntu 24.04, amd64, 2 GiB, a data disk each); nothing committed. No change to a kind, the release, the node protocol or a controller's declaration, and no diagnosis code allocated: the seed and protocol pins are unmoved.

### Fix round

An independent check of the demonstration found two defects; both are fixed here.

- **F1. The store's own backup had no one-writer rule.** `nextgen backup push` tagged no store and read no tag. A fresh store pushed into the lost machine's store repository before `backup continue` (four backups to five), and `backup fetch` then took the fresh store's. Nothing was deleted, as the target is append-only.
- **F2. A put that cleared `from_backup` during the restore was accepted.** Admission skipped a volume whose `from_backup` was empty after the changeset, so clearing it was never checked. The node was left with a volume it had started to make and no order to finish it. No command got out: R0309 said "already made", which was not true, and `volume replace --empty` did not move it.

### What was built

- **The store's backup carries its store** (`cmd/nextgen/backup_store.go`). Each push tags its backup `store=ID`, the store's identity (the root tenant's), as a volume's backup is tagged. Before it sends to a repository it did not make in this run, push lists the backups and reads the newest one tagged `nextgen-store`. It sends nothing when that backup names another store and this store does not carry on from it. The line names both stores and gives the command: "the newest backup in the store's repository at the target, 25047c73 taken ..., was written by store A, and this store, B, does not carry on from it; nothing was sent. If this store replaces store A: nextgen backup continue --store A". The rule is the node's for a volume (`otherWriter`): a backup tagged with no store or `store=none`, as every backup made before this was, stops nobody.
- **What the store carries on from is L6's record.** Push reads the backup target's `continues` and the store's identity from its own server (`internal/cli/backupself.go`, `cli.StoreSelf`, with the install's credential or `NEXTGEN_TOKEN`). So `nextgen backup continue --store ID` now covers the store's repository too, and its plan says so in one more line: "the store's own backup carries on too: nextgen backup push sends to the store's repository when its newest backup is this store's or store ID's". `scripts/home-trial/backup.sh` passes the owner's token to push through the environment, as it does for `nextgen snapshot`. A push whose server does not answer sends nothing, and backup.last says why. The local backup is still made.
- **Fetch says who wrote what it took.** `backup fetch` prints "fetched backup ID, taken T, written by store S (made ...)", or "which names no store that wrote it". The offline `backup fetch --repo` says the same. `scripts/home-trial/restore-fresh.sh` step 1 prints the writer, and step 8 lists that store first among the `backup continue --store` lines (once, when the volumes name the same store).
- **A restore under way cannot be cleared** (`internal/admission/frombackup.go`). Take a put on a volume fixed on a node that does not raise `replacements`, while the volume is not made there. Not made means its `volume_node` record is not `existing` and `volume_backup` records no `made_from`. Such a put is refused, R0309, when it changes or clears `from_backup`: "notes is fixed on node fake-b and is being made there from backup ab..ab; the restore has not finished, and from_backup cannot be cleared until it has: the node would be left with a half-made volume that nothing finishes". The help says to wait for `get volume_backup NAME --field made_from`, or to run `nextgen volume replace NAME --empty`, which acknowledges the data lost. Clearing `from_backup` on a made volume, or on one no node holds, is accepted as before, and so is `volume replace --empty`.
- **R0309's words for a volume not made.** A made volume gets the seed's words, "already made", unchanged. One fixed on a node and not made gets words built in admission: "fixed on node N and not made there yet", or the restore words above when it is being made from a backup. The seed holds R0309's declared words, so they could not change in this release. These words are built in admission with the same code, as R0904's are for a target that is missing.
- **Steps.** `scripts/backup-restore.sh` gains L6.7a, inside L6.7, with fake nodes. Volume notes is waiting on a backup the target lacks, so its restore has not finished. A put that clears `from_backup` is refused with R0309's restore words. Its revision and `from_backup` are unchanged. A put that sets it to newest is refused too, without "already made". `scripts/lose-the-machine.sh` gains D.14a and D.14b. D.14a runs before `backup continue`: B's store backup is turned on as A's was, the timer stopped, and the unit started by hand. It must fail with the line above in its journal and in backup.last, with the store repository's count and newest unchanged and the newest tagged A's store. D.14b runs after D.14: the unit must succeed, the count goes up by one, and the newest is tagged B's store.

### Results

From `experiments/first-build`:

- `LOSE_SSH_CONFIG=<config> LOSE_A_SSH=<A> LOSE_B_SSH=<B> bash scripts/lose-the-machine.sh machines`, on two fresh machines, rc 0, ending "D.1 to D.15 passed". Every earlier step passed unchanged. D.3's backup of the store is tagged A's store. The new steps:
  - `PASS D.14a before backup continue: the store's own backup, pushed by its unit, is refused, and the store's repository keeps its count (4 backups, the newest 25047c73 tagged A's store ..., before and after; backup.last on B says not ok, with the line)`.
  - `PASS D.14b after backup continue: the store's own backup is good, tagged with B's store, and the count goes up by one (4 to 5; the newest 20bbebee tagged store <B's>, A's was <A's>; backup.last on B says ok)`.
  - restore-fresh.sh's step 1 said: "the store's newest backup was written by store <A's>"; its step 8 listed `nextgen backup continue --store <A's>` once.
  - D.12: rows 1 to 2297 back; 531 rows and 51.2 s lost, inside the 60 s period. D.15: 26.6 s from restore-fresh.sh's first line to the writer's first row.
- `NEXTGEN=<binary> bash scripts/backup-restore.sh`: `PASS all steps`, with `PASS L6.7a (added) with the restore not finished, a put that clears from_backup is refused [made] and nothing is written (R0309 says notes is fixed on node fake-b and being made there, not that it is made; notes's revision 1.1 and from_backup unchanged; ...)`. L6.7 then passes as before: `volume replace --empty` makes the volume empty, and `from_backup` on the made volume is refused with "already made".
- `scripts/store-backup.sh` (L4.1 to L4.5) and `scripts/backup-offline.sh` (L7.1 to L7.3), with rest-server 0.15.0 and restic on the laptop: `PASS all steps` each. A push now prints "tagged store ID". Its second push into the same repository passes the check, since the same store wrote the first. The offline fetch prints "restored backup 1cec4434, written by store s1".
- `scripts/precheck.sh scripts/backup-restore.sh` and `scripts/precheck.sh scripts/lose-the-machine.sh`, NEXTGEN unset: `PRECHECK PASS` each (build, vet, the import rule, stage 1 twice, then the script). The second ran D.0, the fake-node steps; with no machines named, the script skips D.1 to D.15.
- The import rules (stage 4's three: the store's member and the driver, the fake node, the agent): nothing printed. `gofmt -l cmd internal`: nothing. `go vet` on the changed packages: clean.
- Pins: `nextgen debug seed --check`: `ok sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20`; `nextgen debug protocol --check`: `ok sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a`.

### The breaks

- **F2.** In admission the refusal of a clear was taken out: the put was refused only when `from_backup` was set, on a binary built with that one change, and the source was restored after (`cmp` against a copy). `scripts/backup-restore.sh` passed L6.0 to L6.3a, then failed at L6.7a: "nextgen apply -f .../notes-cleared.json --tenant root/home exited 0, want 2: committed at index 1.32".
- **F1.** In push, the check of the newest backup's store was taken out (its condition made false), and the source was kept that way until the run's bundle was built from it, then restored (`cmp` against a copy). `scripts/lose-the-machine.sh machines` ran on two fresh machines. It passed D.1 to D.13, then failed at D.14a: "B's store backup unit ended well before backup continue". After it, the store's repository held 5 backups, the newest tagged B's store. That is the defect the check found: a restored store wrote into the lost one's repository before anyone said it carries on.

### Differs from the brief

- `scripts/home-trial/backup.sh`, not among the files named, gains one line. It passes the owner's token to push through the environment, so a run with `--owner-token` (store-backup.sh's) reaches the server. On an install the credential lookup's fallback to the install's owner token would also serve.
- `scripts/stage4.sh` has no `importcheck` mode. Its function's three checks were run as plain commands.

### Other ways a volume could be stranded, seen in the code and not chased

- `volume replace --empty` while a restore is running on a real node: the check saw it change nothing after the strand. It is now the help's way out, and it was not run on a real node mid-restore.
- A volume made from a backup, then `volume replace --empty`, then `from_backup` set again with `replacements` raised. If `volume_backup.made_from` from the first restore is still there, admission takes the volume as made, and a clear during the second restore is let through.
- `nextgen backup try push --store`, a tool for tests by hand, writes into the store's repository with any tags and no check. `nextgen backup prune` and `agent backup --store S` by hand are the check's F3 and are not touched.

### Not verified

- A push whose server is stopped: by the code it sends nothing and backup.last says why. Not run.
- A third store, neither A nor the one carried on from, pushing after `backup continue`: by the rule it is refused. Not run.
- Fetch of a backup with no store tag, on a real target: the words were read, and only the offline fetch on tagged backups was run.
- The words for `from_backup` set on a volume fixed and not made that had none before ("not made there yet"): read, not run. L6.7a's second put changes one already set.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code).** `nextgen backup push` needs the store's server to answer. Before, it sent with the server stopped. A store whose server is down now makes its local backup and sends nothing, and backup.last says why.
2. **New: for the owner to overturn (code).** The store's tag is `store=ID` with the root tenant's identity, the form a volume's backups use.
3. **New: for the owner to overturn (design).** The store's repository follows the volumes' one-writer rule and the same record, `backup_target.continues`. There is no separate record for the store, and no diagnosis: the refusal is in the unit's journal and backup.last, and [store-stale] opens if it goes on.
4. **New: for the owner to overturn (code).** "Made" is the node's record `existing`, or a `made_from` recorded by the backups controller. Clearing `from_backup` on a volume fixed on a node and not made is refused, even where the node never started a restore.

### For the ADRs and `CONTEXT.md`

The ADR on backups: "The store's own backup is tagged with its store, and push sends nothing to a repository whose newest backup another store wrote, unless the store carries on from it (backup continue)." The ADR on a volume made from a backup: "from_backup cannot be cleared or changed while its restore has not finished; volume replace --empty is the way out." `CONTEXT.md`: no new term.

### Invariants the steps prove

1. Before `backup continue`, a restored store sends nothing to the store repository another store wrote last, and the repository is unchanged (D.14a; the F1 break).
2. After it, the restored store's backup is good and is tagged with its own store (D.14b).
3. A restore that has not finished cannot be cleared, and nothing is written (L6.7a; the F2 break).

### The feature-table sentence

"One store writes the store's own repository, as one writes each volume's: a restored store sends nothing there until a person says it carries on from the lost one."

## Build log: standbak

A backup target for a running install. Built on `ba6b56f`, release 10, node protocol 14. One builder, in its own worktree, on the laptop and on two machines made for the run and deleted after it (Ubuntu 24.04, amd64, 2 GiB; the install's with a data disk for its volume group); nothing committed. No Go change, no change to a kind, the release, the node protocol or a controller's declaration, and no diagnosis code allocated: the seed and protocol pins are unmoved. The demonstration above makes a target for two machines it builds itself. This gives one to an install that is already running and holds data, by hand, without restarting what runs on it.

### What was built

- **`scripts/home-trial/backup-target.sh`**, one script with five forms and two helpers. Each form reads first, prints what it will change as `same`, `new` or `changed` lines, and changes nothing until the person types yes or gives `--yes`. A failed check stops it before any change, with "nothing was changed". A second run finds nothing to change and says so. No form restarts a workload, the server or the agent. The machines are ssh aliases in `BAK_TARGET_SSH` and `BAK_INSTALL_SSH` (and an optional `BAK_SSH_CONFIG`), never `experiments/local.env`. The script refuses when both reach the same machine, and prints neither name nor address. No secret is printed or put on a command line: values go through files and stdin.
- **`target up --dir DIR [--name NAME] [--port PORT]`**, on the laptop and the target machine. On the laptop, in DIR (0700), made once: a certificate authority (P-256, ten years), the server's certificate for NAME (a DNS name or an IPv4 address, ten years), a credential `cluster:<random>` and its `{SHA}` htpasswd line, and `target.env`. On the target machine: rest-server 0.15.0 from its release tarball, checked against the pinned SHA-256 that `scripts/lose-the-machine.sh` uses, in `/opt/nextgen-backup-target`; a system user `nextgen-target`; the repositories under `/var/lib/nextgen-backup-target/data`; the unit `nextgen-backup-target.service` (`--append-only --private-repos --tls`, `Restart=on-failure`, `ProtectSystem=strict`), enabled and started. Files go to a staging folder first and are moved into place only when all have arrived. It refuses a machine that is not amd64, one that holds an install of nextgen (`/etc/nextgen`), and a port another program holds. Its proof, over https under the new authority: without the credential 401, a delete with it 403, another user's path with it 401, the unit enabled and running.
- **`enable --dir DIR`**, on the install's machine. It checks that the target answers https from there under its authority, and reads restic's version, or apt's candidate, which must be 0.16.4 or newer, as `install.sh --backup` asks. It reads backup.env, the timer, the secret, the backup_target, backup.last and every volume in every tenant. It refuses an install whose secret `backup-target` this script did not set, and one whose backup_target is at another address. Then, in order: `/etc/nextgen/backup.cred` (0600) and `/etc/nextgen/backup-ca.pem`; restic from the distribution if missing; in `/etc/nextgen/backup.env` the three lines `NEXTGEN_BACKUP_REPO` (the address with `/store`), `NEXTGEN_BACKUP_CREDENTIAL` and `NEXTGEN_BACKUP_CA`, every other line kept and the file before saved as `backup.env.before-backup-target`; the secret `backup-target` in root, from files under `/run`, its version and the credential's hash recorded in `/etc/nextgen/backup-target.state`; one run of `nextgen-backup.service` at once, which must end with backup.last `ok`; then the backup_target default in root, through `plan` and `apply --no-wait`, its declaration saved in DIR as `root.backup-target.json`. The token is the install's owner token, found by `nextgen` as root.
- **What declaring the target does, said before it is done.** In this build a volume is backed up unless it says `backup: off`, at its `backup_every`, a day by default, and the first backup is due at once. So declaring the target starts backups of every such volume, in every tenant. `enable` lists them with their periods before it asks. After, it prints for each the one command that sets its period.
- **`enable --dir DIR --volume TENANT/NAME --every DURATION`**, on the install's machine. It puts the volume with every field as `get` reads it but `backup_every`. It applies only when `plan` shows one object, `~ volume NAME`, with one field line, `backup_every (field 5): OLD -> NEW`, and none of restart, replace, derives, stops, starts, holds, a warning or an error. The volume's revision is read again just before the apply. It refuses a volume that says `backup: off`, and one with no target declared. It records each workload that mounts the volume (`referrers volume`), with its instance and generation, before the apply and 15 s after, and says whether each kept its instance.
- **`check --dir DIR --volume TENANT/NAME`**, on the install's machine; it reads only. The newest backup of the store (`ADDRESS/store`) and of the volume (`ADDRESS/<tenant with dots>.<name>`) are listed at the target, each tagged `store=` this store. `get volume_backup` names the same newest, or another the target lists when the run that just ended is not yet recorded. R0307 and R0308 are not open on the volume, nor R0901 on the target, and backup.last says `ok`. Then it checks free space, fetches the volume's newest backup into a folder of its own under `/var/tmp` (removed after), and compares it with the live volume file by file. Each file not written since the backup was taken (by its mtime, with 30 s of margin) must be in the backup with the same SHA-256. Files written since are counted and compared by presence only. A backup of an empty volume (its marker file) matches an empty volume. It says which files it compared which way. It takes no snapshot.
- **`kept --dir DIR --declarations FOLDER --out FOLDER`**, on the laptop, from the install's machine. Into `--out`, which must be empty or hold only what kept writes: `recovery.key`, the install's root key file, its SHA-256 checked against the original and the original checked with `nextgen backup key check` against the running store's sealed file; `declarations/`, the folder given, with `root.backup-target.json` added when no file there declares a backup_target; `target.address`, `target.ca.pem`, `target.credential`. Files 0600, folders 0700. No value is printed.
- **`offline --kept FOLDER --volume TENANT/NAME`**, added: on the laptop with only the kept folder, nextgen built from this tree (or `NEXTGEN`) and restic from `PATH` (or `RESTIC`). It fetches the store's newest backup with `nextgen backup fetch --target ADDRESS/store` and requires its MANIFEST. It fetches the volume's newest with the offline `backup fetch --repo`, then compares the volume's files with the live volume on the install's machine, as check does. The fetched files are removed after.
- **`selftest`**, added: the file comparison on the laptop alone, with its break (S.1 to S.3). The precheck runs it.

### The commands for a live install, in order

From `experiments/first-build` on the laptop. `<target>` and `<install>` are ssh aliases. `<name>` is how the install reaches the target: a DNS name, or an IPv4 address it will keep. `DIR` is a folder outside the tree, kept as long as the target is in use: `ca.key` signs the server's certificate, and `credential` is the only copy of the password outside the install. Each command prints what it will change and asks; answer yes only after reading it.

1. `export BAK_TARGET_SSH=<target> BAK_INSTALL_SSH=<install>`, and `BAK_SSH_CONFIG=<file>` if the aliases live in another ssh configuration.
2. `scripts/home-trial/backup-target.sh target up --dir DIR --name <name>`. Changes: DIR on the laptop is made; on the target, rest-server, the user, the data folder, three files under `/opt/nextgen-backup-target` and one unit, enabled and started. Nothing on the install. The target machine must reach github.com for the tarball.
3. `scripts/home-trial/backup-target.sh target up --dir DIR`. Must print `same` on every line and "nothing to change on the target machine".
4. `scripts/home-trial/backup-target.sh enable --dir DIR`. Read the list of volumes first: each will be backed up at once and then at the period shown, and the first backup of a large volume takes time and the target's disk. Changes, on the install only: restic (apt), `backup.cred`, `backup-ca.pem`, three lines in `backup.env` (the file before saved as `backup.env.before-backup-target`), `backup-target.state`, the secret `backup-target` and the backup_target `default` in root, and one run of the store's backup. The server, the agent and every workload keep running.
5. `scripts/home-trial/backup-target.sh enable --dir DIR`. Must print `same` on every line and "the plan says unchanged".
6. For each volume whose period should not be a day, as step 4 printed: `scripts/home-trial/backup-target.sh enable --dir DIR --volume TENANT/NAME --every DURATION`. Changes `backup_every` of that volume and nothing else, shown by plan first.
7. After the volume's first backup and one run of the store's hourly timer: `scripts/home-trial/backup-target.sh check --dir DIR --volume TENANT/NAME`, for each volume that matters. Changes nothing. A folder under `/var/tmp` on the install holds the fetch while it runs, and needs the volume's size free.
8. `scripts/home-trial/backup-target.sh kept --dir DIR --declarations <the folder of the install's declarations> --out <a folder not on the install>`. Changes nothing on either machine.
9. `scripts/home-trial/backup-target.sh offline --kept <that folder> --volume TENANT/NAME`. Changes nothing; the laptop must reach the target.

To undo, by hand: `nextgen delete backup_target default --tenant root` (refused, R0904, while a volume is backed up there or one is being made from it); `nextgen delete secret backup-target --tenant root`; `backup.env.before-backup-target` back over `backup.env`; on the target, `systemctl disable --now nextgen-backup-target`. The repositories stay on the target: the script never deletes one. The undo was not run.

### Results

From `experiments/first-build`. The install's machine ran the stand of `scripts/home-stand.sh up`, made as `scripts/raise-rehearsal.sh` makes it: skopeo, umoci, nftables, lvm2, runsc from the bundle, the volume group `nextgen`, no restic, and `TRIAL_SSH` set to that machine through an ssh that reads the machines' configuration. `home-stand.sh check --wait 300` passed 3 of 3 before the forms (visit 1, then 2) and again after the reboots (visit 3, then 4).

- `target up --dir DIR --name <IPv4>` with no terminal and no `--yes`: "FAIL target up: nothing was changed", and DIR not made. With `--yes`: eight `new` lines, then `PASS target up: rest-server 0.15.0 answers https on port 8000 under the target's authority as <IPv4>; without the credential 401, a delete with the credential 403 (append-only), another user's path 401 (private repositories); the unit is enabled and running`. Run again: ten `same` lines, "nothing to change on the target machine", the same PASS.
- `enable --dir DIR` without `--yes`: the `new` lines, the volumes ("home/pg-data: every 24h", "home/pg-dumps: every 24h", "2 backed up, 0 say backup: off"), then "FAIL enable: nothing was changed". With `--yes`: restic 0.16.4 from the distribution; the secret at version 1; "one run of the store's own backup: at the target (tagged store <id>)"; the plan "+ backup_target default (new)", "backs up 2 volumes, in every tenant; 0 say backup: off and are not"; applied; the two per-volume lines; `PASS enable: the store's own backup goes to https://<IPv4>:8000/cluster/store and the backup_target default is declared at https://<IPv4>:8000/cluster; 2 volumes backed up, 0 say backup: off`. Run again: every line `same`, "= backup_target default ... (unchanged)", the secret still at version 1, the same PASS.
- `enable --dir DIR --volume root/home/pg-data --every 1m --yes`: the plan "~ volume pg-data", "backup_every (field 5): 86400000 -> 60000", "mounted by pg"; applied at revision 1.2; `PASS enable --volume: root/home/pg-data is backed up every 1m; the plan changed backup_every alone, and every workload that mounts it kept its instance`.
- **Whether turning backups on restarts a workload, shown.** Each workload's instance, generation, sandbox process and sandbox creation time (`runsc list`) were recorded before `target up`, then after the second run of `enable` and after `enable --volume`. Page, pg, pg-backup and app were the same each time, with the same process identifiers and creation times. Neither declaring the target nor changing `backup_every` restarted anything.
- `check --dir DIR --volume root/home/pg-data`: the store's 2 backups and the volume's first, each "at the target, tagged this store"; the row names the same; no diagnosis open; backup.last ok; the fetch "every file checked by restic"; `PASS check root/home/pg-data: ... (1270 files not written since the backup was taken match it by SHA-256 (31461211 bytes); 3 written since, compared by presence only)`.
- `kept --dir DIR --declarations <the stand's declarations, copied> --out <folder> --yes`: `PASS kept: <folder> holds the root key (identifier 8d8ad062c5533198, the same bytes as the install's, which open its running sealed file), the declarations, and the target's address, authority and credential, each 0600`, then the file list. Run again: the same.
- `offline --kept <folder> --volume root/home/pg-data` on the laptop (restic 0.19.1): the store's backup "9 files, each matching the MANIFEST, and its MAC verifies under root key 8d8ad062c5533198"; `PASS offline: with only the kept folder, this laptop fetched the store's newest backup (its MANIFEST there) and root/home/pg-data's newest, ... and it matches the live volume (1273 files not written since the backup was taken match it by SHA-256 (48428083 bytes); 0 written since ...)`.
- **Both machines rebooted** in the same second. Nothing was run on either after; the target's unit came back by itself. Three minutes later `check` passed: the store's 4 backups, the newest taken 2 minutes after the boot; the volume's 5, the newest 2 minutes after the boot; the fetch matched, 1273 files by SHA-256.
- `selftest`: `PASS selftest S.1`, `S.2`, and `S.3 (the break) a file not written since the backup whose bytes differ fails the comparison, named`.
- `scripts/precheck.sh scripts/home-trial/backup-target.sh selftest`, NEXTGEN unset: build 2 s, vet 0 s, imports 1 s, stage1 53 s, stage1-symlink 52 s, backup-target 1 s, `PRECHECK PASS`. `bash -n` and `shellcheck` on the script: clean.
- Pins: no file under `cmd` or `internal` changed. `gofmt -l cmd internal`: nothing.

### The break

The target's unit was stopped on the target machine (`systemctl stop nextgen-backup-target`), 13 s after the volume's last good backup. The node's runs failed: "restic open: the target could not be reached ...". R0307 opened on pg-data 2 min 15 s after its newest backup: one missed run at its period of a minute. R0901 opened 4 min after the store's newest, two periods of the store's timer. `check` then failed, naming both: `FAIL check: the target listed no backup of the store; the target listed no backup of root/home/pg-data; R0307 is open on volume pg-data: open <id> {"age": "2m15s", "failures": "4", ...}; R0901 is open on the backup target: ...; the store's backup.last says not ok: ...`. Started again, the volume's next run was good 5 s later and R0307 closed. R0901 stayed open until the store's next timer run, and `check` failed on it alone until then, then passed.

### Defects found by running, and fixed in the script

- `check` failed when the volume's run ended between the target's listing and the row's read. It now accepts a row naming another backup the target lists, and says so.
- The failure line joined its reasons without spaces, and called an unreachable target "none, tagged nothing". Both reworded.

### Differs from the brief

- `enable` does not turn backups on volume by volume: in this build, declaring the target turns them on for every volume that does not say `backup: off`. So `enable` lists them and says so before it changes anything, and `enable --volume` sets the period only. Turning a volume off or on is a change to its own declarations, which the script does not make.
- `offline` and `selftest` are added. The restore on the laptop is a form, so a person runs it the same way, and the precheck has a part that needs no machine.
- `check` compares with the live volume, not a snapshot or a quiet copy: files written since the backup are counted, not compared.

### Shortcuts

- The rehearsal only, made by hand on its install machine and not by the script: the store's timer every 2 minutes (a drop-in), with `NEXTGEN_STORE_BACKUP_PERIOD=120s` in server.env, the stand's server already running with `NEXTGEN_TEST_HOOKS=1`. The server was restarted once for it, before the forms, and every instance was unchanged. pg-data's period was 1m. Both were to see a missed run in minutes rather than hours.
- The credential is one user, `cluster`, for the store and every volume.

### Pins

rest-server 0.15.0, `822e3d7211077305ec358a8c6548ef46307ae53f71bc6a4a6da72ac53e35e007`, as in `scripts/lose-the-machine.sh`. restic from the distribution, 0.16.4 or newer (0.16.4 on Ubuntu 24.04). Seed and protocol unmoved.

### Not verified

- That the credential cannot remove a backup with `restic forget`. The 403 was to a delete of a probe path, the server's append-only answer to every delete.
- The refusals of `enable --volume` (a plan with more than the one field, a volume with `backup: off`, a revision changed under it), `target up` on a machine with an install or a taken port, and `enable` with a foreign secret or a target at another address: read, not run.
- A target named by DNS, IPv6, a renewed certificate, DIR lost. Rotating the credential is not built.
- A large volume's first backup, and several first backups at once on a live install: the stand's volumes hold 48 MB and less.
- The standing install itself: its volumes, its backup.env (which may name a local backup folder, kept by `enable`) and its declarations folder for `kept` were not seen.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design).** Declaring the target starts backups of every volume that does not say `backup: off`, at once, as the build already does. The script lists them and asks; it does not opt volumes in one by one.
2. **New: for the owner to overturn (code).** One credential for the whole cluster, and append-only for the whole server. A prune needs the target's server run without `--append-only`, by hand on the target.
3. **New: for the owner to overturn (code).** The script makes the target's certificate authority and keeps its key on the laptop in DIR, for ten years. The install trusts only that authority for the target.
4. **New: for the owner to overturn (code).** Whether the secret is this script's is read from `/etc/nextgen/backup-target.state` (its version and the credential's hash), not by revealing it: a reveal is recorded, and `secret set` makes a new version each time.
5. **New: for the owner to overturn (code).** `enable` runs one store backup before it declares the target. R0901 opens two timer periods after the last good backup, so it does not open on a store whose first backup is an hour away.
6. **New: for the owner to overturn (code).** `check` compares against the live volume by mtime, with a 30 s margin, and takes no LVM snapshot. A file rewritten in place with its mtime kept would be compared wrongly.
7. **New: for the owner to overturn (design).** `kept` holds the target's credential and the root key in one folder, in plain files at 0600. Where that folder lives (off the install, off the laptop) is the person's choice.

### For the ADRs and `CONTEXT.md`

None needed: the script uses the backup target, the secret, the store's backup and the volumes' fields as they are. The ADR on backups could say: "Declaring a backup target starts backups of every volume that does not say backup: off; the tool that declares it lists them first." `CONTEXT.md`: no new term.

### Invariants the steps prove

1. Giving a running install a target restarts no workload, nor the server or the agent: instances, processes and sandbox times compared before and after the forms.
2. Each form run twice changes nothing the second time (target up, enable, kept).
3. After both machines reboot, new backups of the store and the volume arrive with nothing run by hand.
4. A stopped target opens R0307 within one missed run, and check fails naming it (the break).
5. The kept folder alone recovers the store's newest backup and the volume's, and the volume's matches the live one (offline).

### The feature-table sentence

"A running install gets a backup target on another machine by hand, in commands that say what they change before they change it, with no restart; a stopped target is named within one missed run."
