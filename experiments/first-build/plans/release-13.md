# Release 13: a backup set at one instant, a backup now, a default period, and a removed call diagnosed

**Closed on 13 December 2026:** every slice below is built, the demonstration passed whole on two machines, and the standing install took the release with its store kept ("Build log: the demonstration whole, and the standing install's raise", at the end). The plan below is as it was written; the build logs say where the build differs.

Release 13 carries the parts of the owner's goal that change the seed, the node protocol or a code. The goal, in the owner's words: "Make recovery trustworthy for one application: only one restore of a volume set can be under way, an application's volumes are backed up at one instant, a backup can be taken now, and a restore says what it does not bring back. Check the data-safety claims independently." and "Make operating that application easier than the second walk found it: a change can be seen before it is made from the page's own commands, a removed dependency is diagnosed, and volumes get a sensible backup period by default." Release 12 is taken: an install with data took it with its store kept, so its seed and node protocol 16 no longer move. Release 13 does five things. Volumes whose workloads are joined by declared calls are backed up together, on one node at one instant. One command takes a backup now, of volumes or of the store. A volume's default period becomes one hour. A workload that fails after a changeset removed one of its declared calls gets a diagnosis that names the changeset. And the applier halts at a finalize entry above its release, as [ADR 0020](../../../docs/adr/0020-upgrades-expand-finalize-contract.md) says it does.

This plan was written at commit `1aea6b3`: release 12, node protocol 16. No code was written for it. Every "today" below was read from the code at that commit, and the place is named. Two pieces of the goal need no seed change and are release 12's: `nextgen apply -f FILE --plan`, which has merged, and one restore at a time with the plan's "not brought back" block, which is being built. This plan does not cover them. Slice L below starts after the second one merges, since both hold `internal/cli/volumerestore.go`. That `finalize` does not halt was found in [release-12.md](release-12.md), "Build log: the standing install's raise, and the start that refused", and was checked here against `internal/store/apply.go`. The supervisor gave out the codes: R0119 for the diagnosis and P0526 for a refused `backup now`. R0116, which the seed skips, is not used. Release 13 and protocol 17 are the next numbers.

## What release 13 is not

- **No removal of backups by the cluster.** The target stays append-only for the cluster's credential. Nothing in the cluster bounds the count of backups (below, "The default period, and what it costs").
- **No set across nodes at one instant.** Each node's part of a set is one instant. Two parts are two instants, and every listing says so.
- **No backup that the application itself makes consistent.** A backup is still what a power cut would leave. Postgres replays its log.
- **Nothing new is read on a node for a removed call.** No lookup and no packet. The new diagnosis reads the store alone, and no instance gains a path to the node's resolver.
- **No change to release 12's applier,** no new kind, no trust in placement, no fence, no backup target that outlives both machines.

## What is there today, checked against the code

| What | Where | Fact |
|---|---|---|
| A volume's backup fields | `internal/kinds/seed.go`, `volume` | `backup` (on), `backup_every` (default `24h`, 1 minute to 30 days), `backup_keep` (default 14), `from_backup` |
| A volume's step record | `seed.go`, `volume_backup`; `internal/controllers/backups.go` | One for each volume: `newest`, `newest_at`, `newest_bytes`, `listed`, `run`, `run_at`, `failures`, `last_error`, `due_ms`, `made_from...`. The next run is owed one period after the newest good backup. A volume with no record is ordered a run at once |
| One writer of a record | `internal/admission/decide.go`, `targetField` | A decision writes only records that belong to its own target. A decision for one volume cannot write another volume's `volume_backup` |
| No backup under a hold | `backups.go` | No run is ordered while every workload that mounts the volume is held. A run in flight is withdrawn. An order is made on condition that no workload that mounts the volume changed since the read (`admission.Unchanged`) |
| The node's run | `internal/agent/agent/backup.go`, `RunBackup` | One run at a time on a node (`backup.lock`). It reads the time, takes one LVM snapshot (`lvm.Snapshot`), mounts it read-only, runs restic with that time (`BackupAt`) and the tags `store`, `key`, `volume`, asks the target for the backup, and removes the snapshot |
| A snapshot's room | `internal/agent/volume/snapshot.go`, `SnapNeed` | A tenth of the volume, at least 64 MiB, in the group's free room, for the run's length. `Snapshot` also waits up to 5 s for the device to appear |
| What bounds the count | `plans/lose-the-machine.md`, decision 2; `cmd/nextgen/backup_offline.go` | Nothing in the cluster. `backup_keep` is declared and reported. A person prunes with `nextgen backup prune --keep N`, a second credential, and the target's server run without `--append-only` |
| `backup list` | `internal/cli/backuptarget.go`, `BackupList` | Reads the target with restic, with the install's own credential and keys |
| `volume restore` | `internal/cli/volumerestore.go` | Chooses, for each named volume, the newest backup at or before the time among those in the record's history. It prints the gap between the volumes' backups. It never lists the target |
| The store's own backup | `scripts/home-trial/nextgen-backup.service`, `.timer` | A systemd unit run hourly. It writes `backup.last` beside the store, which the server reads (`internal/evidence/backups.go`). Run now only by `systemctl start nextgen-backup.service` |
| A changed default | `internal/kinds/release.go:298` | A release whose seed changes a field's default is refused: "its default changes; not brought forward in this build" (P0516). A default is filled when an object is written, so stored objects hold their own value |
| A call's name | `internal/agent/agent/exe.go`, `hosts`, `rewriteHosts` | An instance's hosts file holds its own name and each callee's. When a call is removed the name leaves the file within the same second |
| An undeclared packet | `internal/agent/netns/rules.go`, chain `forward` | Dropped by the last rule, `iifname "ngh*" drop`. That rule has no counter and logs nothing. The agent sees none of it |
| The node's resolver | `internal/agent/agent/outside.go`; `netns/rules.go`, set `dns4` | Every instance's `resolv.conf` names it. Only an instance that declares an outside name may reach it. It answers an undeclared name with NXDOMAIN. Another instance's query is dropped at the node, so its lookup waits out its own timeout |
| What a removed call opens | `internal/controllers/diagnoses.go` | Nothing. No diagnosis reads the hosts file, the resolver, the dropped packet or the workload's history of `calls` |
| What the store keeps of readiness | `seed.go`, `instance`, `outcome`, `placement`; `diagnoses.go` | An `instance` has no ready state: readiness is the node's report, held in memory. An `outcome` says `converged` for a changeset and a workload. A `placement` holds each generation. One diagnosis is open on a workload at a time, and another code replaces it (`replaced_by`) |
| A finalize entry | `internal/store/apply.go`, `finalize` | It checks that the entry goes up and that the store is at `From`. It does not compare `To` with `release.Version`. A store above the release is refused only at the next start (`internal/store/stamp.go`, `refuseNewer`, P0506) |
| Read paths of a controller | `internal/kinds/controllers.go` | `self`, `field:NAME`, `referrers:KIND.FIELD`, `targets`, `fn:NAME`, `all`. None follows calls from workload to workload |

## Decisions

Each is **new: for the owner to overturn**. "For the owner", at the end, gives each in one line with its alternative.

1. **A backup set is the volumes of one tenant whose workloads are joined by declared calls, in either direction, through any number of workloads. Design.** A reader declares nothing new. For the application of the page, `tasks` calls `tasks-db`, so `tasks-files` and `tasks-db` are one set. A volume that no workload mounts is alone, and is not backed up, as today. Cost: a call removed by mistake splits a set, and the plan of that change says so in one line.
2. **One instant is made by a freeze. Design.** The node reads the time, freezes the filesystem of each member, takes each member's snapshot, and thaws them all. While all are frozen nothing is written to any of them, so the snapshots are the node's volumes as they were when the last freeze completed. The stated time is read before the first freeze, so it is never later than the data, as it is today. Cost: writes to every member wait for the length of the freeze, and a freeze that is never undone stops the application (decision 3).
3. **A freeze is always undone. Code.** The room for every snapshot is checked before the first freeze. The wait for a snapshot's device comes after the thaw. A thaw runs on every path out of the run, after 10 s at most whatever the run is doing, and at every start of the agent for every volume it holds.
4. **A set on two nodes is backed up in parts. Design.** Each node's part is one instant. The parts have different set identifiers. `view volume`, `backup list`, `backup now` and a restore's plan each say the set spans nodes and the parts are not one instant. Nothing is refused.
5. **A set is backed up at the shortest period among its members. Design.** A member with a longer period is backed up more often than it says, and its plan says so.
6. **One member, the lead, orders the set's run. Code.** The lead is the member on that node with the smallest identity that may be backed up now. Its decision orders one run, on condition that no workload that mounts any member changed since the read. The session sends every member's order in one assignment set with the lead's run as the set's identifier. A member that is not the lead orders nothing. It takes its own result from the lead's run, as its node reported it, into its own record. The lead's order stays until each member's record holds its result, or one period passes. This shape follows from the one-writer rule above.
7. **A set is recorded twice. Design.** At the target each backup carries the tag `set=IDENTIFIER` and the same time. In the store each record gains `newest_set`. `backup list` reads the first and `volume restore` the second.
8. **A node below protocol 17 gets no set. Code.** Each volume there is ordered alone, by release 12's rule and with release 12's frames. Its records name no set.
9. **`volume restore` takes a whole set or says it does not. Design.** Naming part of a set is refused, with the names of the rest, unless `--only` is given. For a time, it takes the newest backup of the whole set at or before it. When there is none, it takes each volume's newest, and the plan says `NOT one instant`, with each time and the gap. When a newer backup of one member alone exists, the plan names it.
10. **`backup now` is an ask, not a changeset. Design.** It changes no declared object. The control plane holds the ask in memory, and `controller:backups` reads it as an observation and orders the run. The decision's reason names who asked. This departs from the design's rule that a person changes the cluster by changesets. The alternative, a declared field that a changeset sets, would show as a change every time the declaration is applied again, which is the fault the first walk found with `from_backup`.
11. **Under a hold, `backup now` is refused at once. Design.** It is not queued. The words name the held workloads [backup-now].
12. **`backup now` of one member backs up its set.** The output lists every volume. **Design.**
13. **The store's own backup is asked for by a file. Code.** The server writes `backup.request` beside the store. A systemd path unit starts the backup unit. The command waits for `backup.last` to change and prints its time and identifier. The server gains no power to start a unit.
14. **A volume's default period is one hour, and `backup_keep` defaults to 336. Design.** One hour is the store's own period, so a restore of the store and of a volume lose about the same. 336 is two weeks of hourly backups, the reach in days that 14 gave at 24 hours.
15. **A release may change the default of a field that is not required, and stored objects keep their values. Design.** The release's plan prints "its default changes from A to B; objects keep their values". This widens what ADR 0020's first build brings forward.
16. **A volume made before release 13 keeps 24 hours and 14. Design.** It takes the new defaults when its declaration is applied again, and that plan shows both changes, marked as defaults.
17. **R0119 is opened from the store alone. Design. The supervisor's decision.** Nothing on a node is read for it: no instance gains a path to the node's resolver, the node reports no lookup, and [ADR 0023](../../../docs/adr/0023-networking.md) is not widened. A new path out of every sandbox to a parser on the node is a change to isolation, and such a change is not taken on a default. The alternative is kept, not built, under slice D.
18. **When R0119 opens and ends, and what it stands in place of. Code.** It opens on a workload when two things hold. The workload is not ready, or R0102, R0104 or R0105 is open on it. And a changeset removed a declared call from it to a workload that still exists in its tenant, after the start of the last generation that was ready. That generation is the one that ran when a changeset to the workload last converged, read from its outcomes and its placements. It ends `lifted` when the call is declared again or the other workload is gone, `ready` once a generation started since the removal has stayed ready for the settle time an outcome waits, and `retired` with the workload. It stands in place of R0102, R0104 and R0105, since one diagnosis is open on a workload at a time, and its fact `failing` keeps the code and first line of the one it replaced.
19. **The applier of release 13 halts at a finalize entry above 13. Design.** Release 12's applier is not changed: it is taken.
20. **Release 13 is shown carrying a release 12 store. Code.** No step carries a release 11 or release 10 store.
21. **S0 lands the whole seed and protocol 17. Code.** As release 12's decision 17. A field that nothing reads yet is refused or inert until its slice lands.

## The shapes, exactly

### The seed

- **`volume.backup_every`**: default `24h` becomes `1h`. **`volume.backup_keep`**: default 14 becomes 336. No other part of either field changes.
- **`volume_backup.newest_set`**, the last field, after `made_from_store`:
  `{"name":"newest_set","type":{"base":"string","max_len":36},"default":"","effect":"live"}`
  It is the set identifier of the newest good backup, or `""` for a backup made alone.
- **R0119**, new, on `workload`. Its title: "a declared call was removed, and the workload has failed since". Its facts are `workload`, `other`, `changeset`, `by`, `at` and `failing`, all required strings. Facts cannot change in a later release (P0514), so these six are the choice. Its message: "{workload} is failing ({failing}), and changeset {changeset}, written by {by} at {at}, removed its declared call to {other}; no generation of {workload} started since then has been ready\nwithout the call, {other}'s name is not given to {workload}'s instance and a connection to {other} is dropped". Its help: "if {workload} needs {other}, declare the call again: add {other} to its calls and apply; nextgen diff shows what changeset {changeset} changed. If it does not need it, the removal is not the cause: nextgen explain workload {workload} and nextgen logs show the failure itself". The words of `failing` are the code and first line of the diagnosis it stands in place of, or "not ready".
- **R0113**, facts unchanged. The help is reworded: "a hold is set while the workload's data is restored. If nextgen volume restore set it and was interrupted, run the same nextgen volume restore command again: it finishes the restore and lifts the hold. Otherwise lift it with a changeset that sets hold to none: its plan shows what starts".
- **`P0526` [backup-now]**, a refusal of the ask: "a backup of V cannot be taken now: WHY". The words of WHY: every workload that mounts it is held, with their names; its backup is off; there is no backup target; no node has made it yet; it is being made from a backup; R0308 is open on it.
- **The declarations.** `controller:backups` reads, for every volume of the tenant, its backup fields, its `volume_node` and its `volume_backup`, and for every workload its `calls`, `mounts` and `hold`. It observes `volume.asked` and `node.session` (for the node's protocol version). `controller:diagnoses` lists R0119 and reads the workload's outcomes (`state`, `changeset`, `target_rev`); it observes nothing new. `internal/kinds/reads.go` gains the readers. These reads take the path `all`, which exists and is meant for a read that rarely changes. It reaches every object the controller acts on, in every tenant. The builder of S0 confirms that `all` serves a read of a decision kind. A path function from a changed workload to the volumes of its set would be exact; it is a change to the controller runtime, and is not planned.
- **No new kind, placement reason, end reason or trigger kind.** An ask reaches the controller as a report trigger with the observation `volume.asked`, so the entry format does not change.

### Node protocol 17, message by message

- **BackupOrder.** One new field: `Set *string`, tagged `set,omitempty`: the set's identifier. Orders in one Assign with the same `Set` are one run at one instant. Each carries the lead's `Run`. It is nil for a volume alone.
- **BackupRun.** One new field: `Set *string`, tagged `set,omitempty`: the set the backup was taken in. A node's records and reports are keyed by run and volume, since one run now has several volumes.
- **Nothing else.** Hello, Welcome, Assign's other parts, RestoreOrder, the Report's other parts and the rest do not change. The removed call adds nothing to the protocol.
- **A node held to 16** is sent what release 12 sends it, byte for byte, and its report is read as release 12 reads it.
- **The constants.** `SetSince = 17`, `ProtocolMax = 17`, `Pinned[17]` new. `ProtocolMin` stays 10, and the pins of 10 to 16 do not move.

### A release 12 store carried forward

One finalize entry. It changes the two defaults on `volume`, adds `newest_set` (every record reads `""`), adds R0119, rewords R0113, and changes two controllers' declarations. It adds no kind and rewrites no object. Every volume reads the `backup_every` and `backup_keep` it read before. This is shown by `scripts/carry-forward.sh --expect carried`, run from release 12's last commit. A release 12 binary then refuses the carried store (P0506), as F.6 shows today.

## The build

| Slice | Its claim | Holds | Builder | A separate check? | Runs beside |
|---|---|---|---|---|---|
| **S0. The shapes** | A release 12 store is carried into release 13 with every object's values kept, and a node held to 16 is sent release 12's frames | `internal/kinds`, `internal/release`, `internal/nodeproto`; the fake node's decoding of 17; `scripts/release-13-shapes.sh` | xhigh | **Yes, with F:** data safety | nothing |
| **F. The applier halts** | A release's applier applies no finalize entry above its release | `internal/store/apply.go`, one new test file | xhigh | **With S0** | T1, T2 |
| **T1. A set, the control plane's half** | Volumes joined by declared calls on one node are ordered as one run, and never while a workload that mounts any of them is held | `internal/view` (a new file for the set, and the orders in `read.go`), `internal/controllers/backups.go`, `internal/evidence/backups.go`, `internal/admission/backups.go` (plan's lines), `internal/api/backups.go`, `internal/fakenode/backups.go`; group T of `scripts/release-13.sh` | xhigh | **With T2, L and N** | F, T2 |
| **T2. A set, the node's half** | The snapshots of a set are of one instant, and a freeze is always undone | `internal/agent/agent/backup.go`, `internal/agent/volume`; group Tn | xhigh | **Yes, one pass with T1, L and N,** on two machines: data safety | F, T1 |
| **L. Listed and restored as a set** | A restore takes a set from one instant, or says in its plan that it does not | `internal/cli/backuptarget.go` (the list), `internal/cli/volumerestore.go`; group L | high | **With T2** | N, D |
| **N. A backup now** | One command takes a backup now and prints its time and identifier, and takes none under a hold | a new API file and a new CLI file, the ask in `internal/evidence`, the order in `controllers/backups.go`, `scripts/home-trial` (one path unit, install's line for it); group N | xhigh | **With T2** | L, D |
| **D. A removed call** | A workload that fails after a changeset removed one of its declared calls gets R0119, which names the other workload, the changeset, who wrote it and when | `internal/controllers/diagnoses.go` and its lines in `explain.go`; group D of `scripts/release-13.sh` | xhigh | No: it reads the store and opens a diagnosis | L, N |
| **M. The period's cost** | figures only | none; `scripts/measure-app.sh` run once | high | No | X |
| **X. The demonstration** | the whole, on two machines, then the rehearsal | the machine steps of `scripts/release-13.sh`; `scripts/raise-rehearsal.sh` | high | No | M |

**The order.** S0 runs alone. Then F, T1 and T2 side by side: they share no file. N follows T1, since both hold `controllers/backups.go`. L follows T1 and the merge of release 12's restore slice. D holds one controller's file and no node code, so it runs beside L and N. At most three slices change `internal` at once. Two separate checks: S0 with F; and T1, T2, L and N together on machines. M and X are last. Each slice merges on its own script; a check that finds a defect sends it back to its slice.

### S0. The shapes

- **What changes.** The seed and protocol above. `release.Version` 13. `internal/kinds/release.go`: a changed default on a field that is not required is compatible (decision 15). `defaultBackupEvery` in `controllers/backups.go` follows the seed. Plan refuses nothing new: `newest_set` is inert until T1.
- `PASS pins: release 13's seed and protocol 17's schema are their pins; release 12's seed and protocol versions 10 to 16 are what they were`
- `PASS a release 13 server starts on a fresh store; a volume declared with no period reads every 1h, keep 336, and its plan marks both as defaults`
- `PASS a release 12 store is carried forward in one finalize entry: every volume reads the backup_every and backup_keep it read before, every volume_backup reads newest_set empty, and no instance is started again`
- `PASS on the carried store, the unchanged declaration planned again shows backup_every 24h to 1h and backup_keep 14 to 336, each marked a default, and nothing else`
- `PASS nextgen debug release-plan on a copy of the release 12 store prints the plan the server then prints, and writes no entry`
- `PASS a fake node held to version 16 is sent, byte for byte, the frames a release 12 control plane sends it`
- `PASS status reads undeclared_reads 0`
- **The break:** the new compatible case taken out of `release.go`. `carry-forward.sh --expect carried` fails: the store is refused with P0516, and nothing is written.
- **For the rewrite:** a default belongs to the write that used it. Keep "which fields were defaulted" with the object, so a later release can tell a declared 24 hours from a defaulted one. The first build cannot.

### F. The applier halts

- **What changes.** `finalize` gains one case: `To` above `release.Version` returns a halt (`member.ErrHalt`), with the words "a finalize entry to cluster version N, above this release, M: start release N or later". The member stops at the entry. The store stays at `From`, and a later start halts at the same index.
- **Its one test,** in `internal/store`: on a bootstrapped store, a finalize entry from 13 to 14 halts the member; the store reads cluster version 13; the entry is in neither `store_log` nor the failed entries; a second open halts at the same index.
- **The break:** the case taken out. The test fails: the entry is applied and the store reads 14.
- **Where it matters on one node:** a store restored with an older binary than the one that wrote the backup's newest entries. Today that binary applies the newer release's finalize and serves until its next start.
- **For the rewrite:** the applier knows its release, and every rule of ADR 0020's list has a test from its first day.

### T1. A set, the control plane's half

On fake nodes. The fake node answers a set's orders with one time and the tag for every member.

- `PASS T.1 two volumes whose workloads are joined by a call: one decision orders one run; the node is sent both orders with one set identifier; both records name that set and one time; the plan of the declaration said they are backed up together`
- `PASS T.2 a volume whose workload no call joins is ordered alone at its own period, and its record names no set`
- `PASS T.3 the set runs at the shortest period of its members, and the plan of the member with the longer period says so`
- `PASS T.4 a member whose every mounting workload is held is left out and the rest are still one set; with every member held nothing is ordered; a hold committed after the read refuses the order`
- `PASS T.5 the call removed: its plan says the two volumes are no longer backed up together, and the next runs are two; declared again, they are one`
- `PASS T.6 a fake node held to 16 is sent each order alone, and no record names a set`
- `PASS T.7 members on two fake nodes: each node's part is one set, and view volume says the set spans nodes`
- `PASS T.8 one member's run fails: the others' records name the set, and the failed one counts a failure`
- `PASS status reads undeclared_reads 0`
- **The break:** the lead's order sent with no set. T.1 fails: the node reports two times and no record names a set.
- **Lists as not built:** a real node; a set across nodes at one instant.
- **For the rewrite:** a set should be an object with one step record, one order and one report. Here it is derived in four places from one function, and a lead stands in for it because a decision writes only its target's records.

### T2. A set, the node's half

On one real node. **Its first step is an experiment,** before any code: on the documented machine, freeze two mounted volumes, take a snapshot of each with `lvcreate`, and thaw. If `lvcreate` refuses a frozen filesystem on that kernel, the slice stops and hands back, and decision 2's alternative stands.

**The experiment has run** ([experiments/x7-frozen-snapshot](../../x7-frozen-snapshot/README.md), 13 December 2026, one machine of the documented kind, kernel 6.8, LVM 2.03.16). The agent's own `lvcreate --snapshot` succeeds on a filesystem already frozen, and the freeze stays until its thaw. Frozen, two volumes' snapshots held the same last write in 30 runs of 30; with no freeze they were 2 to 8 writes apart in 25 of 25. A writer on any member waits for the whole freeze: about 0.26 s for two volumes, 0.5 s at worst, 0.6 to 0.7 s for four; the snapshots are about 70% of it. A freeze outlives a process killed while frozen, and only a thaw ends it. So decision 2 stands. What T2 takes from it, beyond the plan: check the room with the group's own figures, since `lvcreate -L` larger than the room is reduced without a refusal; refuse an existing snapshot's name before the freeze; do only the snapshots under the freeze, and the mounts and waits after the thaw; at the agent's start a thaw of a volume that was not frozen fails with `Invalid argument`, which is not an error; a snapshot that fails under the freeze thaws all, removes this run's snapshots and fails the whole set's run, naming the member (new: for the owner to overturn); and thaw every held volume when the agent's unit stops for any reason, not only at its start (new: for the owner to overturn). Not run: a kill during `lvcreate` itself, the watchdog firing, a database, a sandbox, ten volumes.

- `PASS Tn.1 a set of two volumes: both backups at the target carry one time and one set tag, and the agent's line prints the milliseconds the volumes were frozen`
- `PASS Tn.2 a writer that writes a counter to the first volume and then to the second, without pause, during the run: in the two backups, fetched into a scratch folder, the first counter equals the second or is one ahead`
- `PASS Tn.3 the agent killed between the freeze and the thaw: the writer goes on within the seconds printed, once the agent is started again; the run is reported failed; no snapshot is left; the next run is good`
- `PASS Tn.4 a group with no room for one member's snapshot: nothing is frozen, that member fails with the room's words, and the others are backed up`
- `PASS Tn.5 a set's run withdrawn by a hold: it stops as release 11's does, and every volume is thawed`
- **The break:** the freeze taken out. Tn.2 fails: the second counter is ahead of the first by more than the writer's one step.
- **Lists as not built:** more than one set at a time on a node; a volume class other than pinned.
- **For the rewrite:** one instant across volumes needs a freeze the node can always undo, or a volume layer that snapshots a group in one step. The time is read before the freeze, never after.

### L. Listed and restored as a set

- **What changes.** `backup list` groups a tenant's backups by their set tag: one line for each set, with its time, its volumes and each identifier, and a mark on a backup the store did not record, which `volume restore` cannot choose. `volume restore` follows decision 9. `--from IDENTIFIER` takes the set that backup is in.
- `PASS L.1 backup list prints one line for each set, with its time and each volume's identifier, and marks a backup this store did not record`
- `PASS L.2 volume restore --plan for both volumes and a time names one set and one time, and says one instant`
- `PASS L.3 naming one of the two is refused with the other's name and nothing is written; with --only the plan says the two will be from different instants`
- `PASS L.4 with no backup of both at one instant at or before the time, the plan says NOT one instant, with each time and the gap`
- `PASS L.5 the restore: both volumes are made from the set chosen, and R.4 and R.6 of one-application.sh pass as before`
- **The break:** sets ignored when backups are chosen. L.2 fails: the plan takes one volume's newer backup and does not say the instants differ.
- **For the rewrite:** the store and the target each hold a list of backups, and they can disagree. One of them should be the record, and the other checked against it.

### N. A backup now

- **What changes.** `nextgen backup now VOLUME... [--tenant T] [--timeout D]` and `nextgen backup now --store`. The API takes the ask from a credential that may apply in the tenant (`--store`: the admin role in the root), refuses by decision 11's rule, and holds it. `controller:backups` orders a run for an ask newer than its last order. A run already in flight was ordered before the ask, so a second follows it. The command prints the set, waits, and prints each volume's backup identifier and the one time. It exits 0 when done, 2 when refused, 6 at `--timeout` (10 minutes by default). It asks again when the control plane no longer knows the ask, as after a restart.
- `PASS N.1 backup now of one member prints both volumes of its set, one time and each identifier; the decision that ordered the run names who asked`
- `PASS N.2 asked while a run is in flight: a second run follows, and the time printed is after the ask`
- `PASS N.3 under a hold, and during a volume restore: refused [backup-now] with the held workloads named, exit 2, and no run is ordered`
- `PASS N.4 with no target, with backup off, and before a node has made the volume: refused in words, and nothing is ordered`
- `PASS N.5 a reader's credential is refused, and nothing is held`
- `PASS N.6 backup now --store writes the request, and prints the time and identifier that backup.last then holds; a run that fails prints its line and exits 1`
- `PASS N.7 the control plane restarted after the ask: the command asks again and ends 0`
- **The break:** the ask's test of the hold taken out. N.3 fails: a run is ordered while every workload that mounts the volume is held.
- **For the rewrite:** decide once how a person orders an action that changes no declared state. This build has three shapes: a counter a command raises (`replacements`), a field a command sets (`from_backup`), and now an ask in memory.

### D. A removed call

On fake nodes, with no node half. The fake node's script fails a start or keeps an instance ready, as group X of `one-application.sh` uses it.

- **What changes.** `controller:diagnoses`, for a workload that is failing, reads its history of `calls`, its outcomes and its placements, by decision 18's rule. The other workload is found by identity. Calls resolve inside the caller's tenant, so no other tenant's workload can be named. `problems` and `explain` print R0119 as they print any diagnosis.
- `PASS D.1 a changeset removes app's call to db and app's next start fails: R0119 opens in place of R0102, naming db, the changeset, who wrote it and when, and what is failing; problems exits 5 and explain prints it`
- `PASS D.2 the call removed and app left running and ready: nothing opens; app then started again and failing: R0119 opens, naming that changeset`
- `PASS D.3 the call declared again: R0119 ends lifted, and what the node reports next opens, or does not, by the rules of before`
- `PASS D.4 a later changeset to app converges with the call still removed: R0119 ends ready, and does not open for that removal when app fails again`
- `PASS D.5 a workload that fails with no call removed since it last converged, and one whose removed callee was deleted: R0102 as before, and no R0119`
- `PASS status reads undeclared_reads 0`
- **The break:** the test of "since the last ready generation" taken out. D.4 fails: R0119 opens for a removal the workload has converged since.
- **What it cannot see, said plainly:**
  - an application that stays ready while its requests fail: its port still answers, so nothing opens until it is started again and fails (D.2);
  - a call that was never declared: there is no changeset to name;
  - a lookup or a packet: nothing on the node is read, so it does not know that the instance tried to reach the other workload;
  - a callee deleted and declared again under its name: it is a new object, and the removed call named the old one;
  - a call removed from another workload on the way.
  It says what changed since the workload last converged. It does not say that this is why it fails, and it can name a removal that is not the cause.
- **The alternative, not built: the node reports a name asked for.** Every instance would be let through to the node's resolver, which today only an instance that declares an outside name may reach. The resolver would answer as it does now, NXDOMAIN for a name the asker does not declare, and keep each such name for the report, a few for each instance. The control plane would open the diagnosis when the name is a workload of the asker's own tenant that it declares no call to. It would see what the store cannot: that the instance did ask, a call that was never declared, and an application that stays ready while its lookups fail. It would not see an attempt by address. Its cost is the reason it is not built: a new path out of every sandbox to a DNS parser in the agent, which widens ADR 0023 and would need an independent check of isolation, and a field in the report, so a later protocol version.
- **For the rewrite:** "what changed since this last worked" is a question the store can answer for every object, and should be one read, not a controller's own walk of history. Readiness by generation should be in the store. And the node should report what it refuses, by a door that adds no path out of a sandbox.

### M and X

M runs the measurement's backup state once at the new default on X's machines: each run's seconds, the bytes it added at the target, restic's largest memory, the milliseconds frozen and the snapshot's room. The figures go on the application page. X is the demonstration below, then the rehearsal.

## The demonstration: `scripts/release-13.sh`

On two fresh test machines: a node with a data disk, and a second machine that holds the backup target and a browser, as `one-application.sh` uses them. The application is `examples/tasks`, installed by the page, with no period declared.

- `PASS 1.1 the application's two volumes read every 1h, keep 336, and the plan said both were defaults`
- `PASS 1.2 backup target set: the first backup of both volumes is one set, and backup list prints one line for it`
- `PASS 2.1 backup now tasks-db prints both volumes, one time and each identifier, in the seconds printed`
- `PASS 2.2 backup now --store prints the store's backup time and identifier, with no systemctl typed`
- `PASS 2.3 with the workloads held, backup now is refused [backup-now], and no backup is at the target after it`
- `PASS 3.1 the writer of Tn.2 across both volumes, a backup now, more writes, then volume restore of both to that backup: the counters are equal or one apart, and every pair at or before the stated time is back`
- `PASS 3.2 volume restore of tasks-db alone is refused, naming tasks-files`
- `PASS 4.1 a changeset removes the server's call to its database and changes one setting, so the server starts again; its plan says the two volumes are no longer backed up together: the server fails to start, and within the seconds printed problems lists R0119 naming the database, that changeset, who wrote it and when`
- `PASS 4.2 the call declared again: R0119 ends lifted, the application answers, and the next backup is one set`
- `PASS 4.3 the call removed with the server left running: it stays ready and nothing opens, and the script prints that this is what the diagnosis does not see`
- `PASS 5.1 the node rebooted: every instance is back, no volume is frozen, and the next backup is one set`
- `PASS 5.2 the cost of a backup at the new default, from slice M, printed for the page`
- `PASS 6.1 nothing is left on either machine that the script made`

**The break:** the freeze taken out of the node's binary in the bundle. 3.1 fails.

**Then the standing install.** In this order:

1. **The rehearsal,** `scripts/raise-rehearsal.sh` from release 12's last commit to this tree, on a fresh one-node test machine. It keeps the steps of the release 12 rehearsal and of the raise's fix (the store's backup just before, a stop straight after the first start, a kill). It adds:
   - the plan the server prints: two defaults changed with "objects keep their values", `newest_set`, R0119, R0113 reworded, two declarations changed, no new kind;
   - every volume reads the `backup_every` and `backup_keep` it read under release 12;
   - while the agent is still release 12's, a backup is ordered alone as before; after the agent's restart at 17 the next due run of the stand's joined volumes is one set, with one time;
   - no volume is frozen after the raise, after the reboot and after the agent's restart (a write to each succeeds);
   - no diagnosis is open after the raise that was not open before it;
   - every instance keeps its execution and start through the raise, and `status` reads `undeclared_reads` 0.
2. **Before the install takes it,** a store backup taken and listed at the target, and every volume's newest backup good. Release 12 refuses the carried store, so the way back is that backup.
3. **The install takes release 13,** the control plane first, then the agent. The same readings are taken on it. Its volumes stay at 24 hours until their declarations are applied again.

## What the standing install should expect

- **Nothing moves at the finalize.** No volume's period changes, no instance is started again, and no field is rewritten. (Corrected after the rehearsal: the stand's own script applies its example again at a raise, and that apply writes release 13's defaults, so the stand's two volumes go from 24 hours and 14 kept to one hour and 336 kept, about 24 times the runs to the target. A volume whose declaration is not applied again keeps what it read.)
- **Each backup now freezes the set's volumes** for the snapshots' length. The figure comes from Tn.1.
- **No instance gains a path it did not have.** R0119 opens there only on a workload that is already failing and whose declared call a changeset removed since it last converged. Nothing opens from a lookup, and a workload that works is not touched.
- **One new unit,** the path unit for the store's backup on ask. The store's backup service gains one line, which removes the request file before its other conditions.
- **A stale-backup problem for seconds, once.** The stale time is counted from the newest backup with the period read now. When a carried volume's declaration is next applied, its period becomes one hour, and a volume whose newest backup is over two hours old gets R0307 in the decision that orders its run. No run failed, and it ends when that backup is done. Found by the independent check of the carry, by the mechanism at a shorter period; not fixed.

## The default period, and what it costs

**Recommended: one hour, with `backup_keep` 336.** The second walk's reader set ten minutes because 24 hours left nothing to go back to. `backup now` answers that need: a backup before a risky change. The default answers another: how much a restore loses when nobody thought ahead. One hour matches the store's own backup.

**What the repository records about a run:**

- a snapshot takes a tenth of the volume, at least 64 MiB, from the group's free room while the run stands (`SnapNeed`);
- the volume's freeze came 0 to 125 ms after the stated time, in one run (one-application.md, "Build log: R, the check and its fix");
- restic began its own work 2.2 to 3.6 s after the snapshot, in five runs (the same log): the steps before it, which every run pays;
- a run took 10.5 s for 134 MiB added, and 16.4 s for 512 MiB added of 640 MiB read, on restic 0.16.4 (release-11.md, the withdrawn run's log);
- the application's two volumes had their first backups at the target within 12 s of `backup target set` (`docs/an-application.md`, section 4);
- one run at a time on a node.

**What it does not record:** what a backup of an idle or a used application adds at the target, restic's memory on a real machine, and the node's load during a run. The application page's "What it costs" is empty, and the measurement's tooling ran only on a made-up machine. Slice M takes these once.

**By inference, not measured:** at one hour a volume has 24 runs a day where it had one. Each pays the fixed steps, about 3 s, and its changed data. Ten volumes are then under a minute of runs an hour at rest. A set's later members keep their snapshots standing while the earlier ones are sent, so a busy volume late in a large set is likelier to fill its snapshot's room, which fails that member's run.

**What bounds the count: nothing.** The cluster's credential cannot delete, by decision 2 of lose-the-machine.md. A volume gains 8,760 backups a year at one hour. `backup_keep` is a wish that `view volume` reports. A person prunes with `nextgen backup prune --keep N --from-cluster`, a second credential and the target's server restarted without `--append-only`. That prune keeps the newest N and nothing older, so at 336 it keeps two weeks. Each run lists the target twice, and how a listing slows with thousands of backups is not measured.

## Costs and limits of each choice

- **Sets by calls.** Nothing to declare. A shared database joins every application that calls it into one set, which is right for consistency and makes the freeze and the set's run wider. The path `all` is not scoped to a tenant: a change to any workload's `calls`, `mounts` or `hold` invokes `controller:backups` for every volume in the store. That is small on a home cluster and would not be on a large one.
- **The freeze.** Writes to the set wait. The length is not known until Tn.1. A node that loses power while frozen is as after any power cut. An agent killed while frozen leaves the volumes frozen until its next start: systemd restarts it, and Tn.3 measures the wait.
- **The lead.** A member's result reaches its record one invocation after the lead's. When the lead changes, the new lead may order one extra run.
- **The ask in memory.** A restart of the control plane loses it, and the command asks again. Who asked is kept only in the decision's reason.
- **The new defaults.** New volumes only. An install's volumes change at the next apply of their declarations, and that plan says so.
- **The diagnosis from the store.** One more read of a workload's history, outcomes and placements, and only while it is failing. It knows what changed, not what the instance tried, so it misses an application that stays ready and can name a removal that is not the cause.
- **The halt.** A binary older than a store's log stops and says which release to start. It can no longer serve by accident.

## What could go wrong

1. **`lvcreate` refuses a frozen filesystem** on the documented kernel. T2's first step finds out before any code is written.
2. **A volume left frozen.** Guard: decision 3, Tn.3, and the readings of the rehearsal.
3. **The lead rule stalls a member.** A member that never records its result keeps the lead's order open for one period, and the set misses a run. R0307 then opens by its usual rule.
4. **A set grows past what a node can hold frozen and snapshotted at once.** The plan prints each set's members, so it is seen before it runs.
5. **R0119 names a removal that is not the cause.** A workload that failed for another reason, after a call it did not need was removed, gets R0119 in place of its own diagnosis. The fact `failing` keeps that diagnosis's code and first line, and the help says where to look.
6. **A raise with two agents' protocols.** While the agent is at 16, backups are alone. That ends at the agent's restart.

## What would change the documents

These are sentences for the supervisor's pass after slice X. This plan edits no other file.

- **[ADR 0006](../../../docs/adr/0006-volume-classes.md), consequences:** "Volumes of one tenant whose workloads are joined by declared calls are a backup set. On one node a set is backed up together: the node freezes each member, takes each snapshot and thaws them, so the backups are of one instant, stated as the time read before the first freeze. A set on two nodes is backed up in parts, and each listing says the parts are not one instant. A restore takes a whole set from one instant, or its plan says it does not. `nextgen backup now` takes a backup of a set, or of the store, on a person's ask, and takes none while every workload that mounts a volume is held. A volume is backed up every hour unless it says another period. Nothing in the cluster removes a backup."
- **[ADR 0017](../../../docs/adr/0017-diagnoses-are-declared.md):** "A workload that fails after a changeset removed one of its declared calls, with no generation ready since, gets R0119, which names the other workload and the changeset. It is opened from the store alone: it does not see an application that stays ready while its requests fail, a call that was never declared, or anything an instance tried on its node."
- **ADR 0020, first build:** "A release's applier halts at a finalize entry above its release. A release may change the default of a field that is not required: stored objects keep their values, and its plan says so."
- **ADR 0023:** no change. Who may reach the node's resolver stays as it is.
- **[ADR 0028](../../../docs/adr/0028-evidence-outcomes-and-watches.md):** protocol 17, which adds a set's identifier to a backup's order and to its report.
- **`CONTEXT.md`, a new term under Storage:** "**Backup set**: The volumes of one tenant whose workloads are joined by declared calls. On one node its members are backed up together, at one instant. _Avoid_: Consistency group, application backup, snapshot group."
- **`docs/an-application.md`:** section 4 loses "No command takes a backup now" and gains `backup now` and the default; section 9 gains R0119; section 10 says a restore takes the set.

## Faults found and not fixed: which ride with release 13

**Belong, because they are cheap beside these:**

- R0113's help says to lift the hold after an interrupted restore: reworded in S0, since the seed is open.
- `backup_every` printed in milliseconds in a plan: slice S0, which holds `internal/kinds`, where a plan's values are rendered, and whose own steps print the period.
- A backup the target lists and the store did not record: `backup list` marks it, in slice L.
- The store's backup started with `systemctl`: slice N.
- A refused start holds the server's unit starting for 60 s: one line of the unit, with the rehearsal in slice X, since the install's raise restarts the server.

**Wait:**

- After a restore the server exits once before its database answers: needs a start order between workloads.
- After a restore, `plan -f` of the unchanged declaration shows `from_backup` going to nothing: an admission rule for fields a command sets; see slice N's note for the rewrite.
- The store does not hold a volume group's free room, so a restore cannot refuse for lack of room: a report field and a place to keep it.
- A copy set aside is counted nowhere and removed by nobody.
- A change that changes nothing prints index 0.0.
- A workload a person held for another reason is lifted at a restore's end, and the run asks no question after its plan: with release 12's restore slice.
- `secret generate` under a hold prints "restarted" for held workloads.
- `explain workload` prints about ninety lines after a break.
- A tunnel cut with the node link up is not seen by the control plane: it needs a field in the report. If the owner wants it in protocol 17, it must be said before S0 lands.
- Trust in placement, `workload.nodes` or `tenant.nodes`: a seed field, the same condition.
- systemd's start limit can refuse a start during a raise with many restarts.
- Nothing nags when a volume's backups pass `backup_keep`. At one hour they pass it in two weeks.
- A prune that thins, keeping hourly, daily and weekly backups.
- The agent's lines about copies set aside that a person already removed; the harness scripts that do not check `mktemp`.

## Not settled

1. **Whether `lvcreate` takes a snapshot of a frozen filesystem** on the documented machine. By inference from the kernel's history it does on Ubuntu 24.04. Not run. T2's first step.
2. **How long the freeze lasts** for two volumes and for ten.
3. **Whether the controller's path `all` reads a decision kind** as decision 6 needs, and what it costs when a store holds many workloads and volumes.
4. **Whether an ask may be a report trigger** in the runtime as built, or needs a line there.
5. **The bounds** of 2.1, 4.1 and Tn.3, each set from its first run.
6. **Whether the store names a workload's last ready generation exactly.** Decision 18 reads it from the newest converged outcome and the placement that ran then. A workload that became ready after a restart no changeset caused has no outcome for it. The builder of D reads `controller:outcomes` first and says what the rule then misses.

## For the owner

Every decision above, in one line, with the default taken and the alternative.

| # | Decision | Default | The alternative |
|---|---|---|---|
| 1 | What makes a set | Volumes of one tenant whose workloads are joined by declared calls | A name declared on each volume (`backup_set`), explicit and one more line to write; or every volume of the tenant |
| 2 | How one instant is made | Freeze every member, snapshot each, thaw | Snapshots one after another, the span printed, never called one instant |
| 3 | A freeze is always undone | Room first, a thaw on every path, after 10 s, and at the agent's start | No bound, and a person thaws by hand |
| 4 | A set on two nodes | Backed up in parts, and said not to be one instant | Plan warns or refuses a call that joins volumes on two nodes |
| 5 | A set's period | The shortest of its members' | Each keeps its own, and only runs that coincide are sets |
| 6 | Who orders a set's run | One member, the lead; the others take their result from its run | A set kind with its own step record: one more kind in the seed |
| 7 | Where a set is recorded | A tag at the target and `newest_set` in the store | The store alone: `backup list` could not show sets after the machine is lost |
| 8 | A node below 17 | No set: each volume alone, as release 12 | Refuse to back up a set there until the agent is raised |
| 9 | A restore and a set | Part of a set is refused unless `--only`; the newest whole set is taken, else the plan says NOT one instant | Naming one member restores the whole set |
| 10 | What `backup now` is | An ask held in memory, not a changeset | A declared field set by a changeset: kept and planned, and shown as a change at each later apply |
| 11 | `backup now` under a hold | Refused at once | Queued until the lift |
| 12 | `backup now` of one member | Backs up its set | Backs up that volume alone, and names no set |
| 13 | The store's backup on ask | A request file and a systemd path unit | The server starts the unit itself |
| 14 | The default period | 1 hour, `backup_keep` 336 | 6 hours and 56; or 24 hours kept, with the page declaring a period |
| 15 | A changed default in a release | Carried; stored objects keep their values | Not carried: release 13 leaves the seed's default at 24 hours |
| 16 | Volumes made before release 13 | Keep 24 hours until their declaration is applied again | The finalize rewrites each volume that holds exactly the old defaults, declared or not |
| 17 | Where R0119 is opened from (the supervisor's decision) | The store alone: nothing on a node is read, and no instance gains a path to the resolver | The node reports a name an instance asked its resolver for: it would also see a call never declared and an application that stays ready, and it widens ADR 0023 with a path out of every sandbox |
| 18 | R0119's life and rank | Opens on a failing workload whose call was removed since its last ready generation; ends at the call declared again, a generation since ready for the settle time, or the workload's end; stands in place of R0102, R0104, R0105 | Stands beside them, which needs more than one open diagnosis on a workload; or opens on the removal alone, failing or not |
| 19 | The applier's halt | Release 13's applier halts; release 12's is left | Also change release 12's applier, which is taken |
| 20 | Which stores release 13 is shown to carry | Release 12's | Also release 11's and 10's, by `--also-from` |
| 21 | How the shapes land | Once, in S0, before every other slice | Each slice lands its own, and the pins move four times |
| 22 | In protocol 17 or the seed only if said before S0 | Neither: the cut tunnel's report field, and trust in placement | Either, added to S0 |

## Build log: S0

Release 13's whole seed and node protocol 17's schema, built on `a8bf889`, release 12's last commit, which the standing install took. Nothing new is served. Nothing writes `newest_set` or a set, nothing opens R0119, nothing raises P0526, and `controller:backups` decides as it did. "Release 12", for the carry-forward and step 5, is a binary built from `a8bf889`.

### What was built

- **Release 13 and its pin** (`internal/release/release.go`, `internal/kinds/release.go`). `SeedPins[12]` is not touched.
- **The seed** (`internal/kinds/seed.go`), as "The seed" above gives it:
  - `volume.backup_every` defaults to `1h`, where it was `24h`, and `backup_keep` to 336, where it was 14;
  - `volume_backup.newest_set`, last, after `made_from_store`;
  - R0119, last of the workload's diagnoses, with the plan's title, six facts, message and help;
  - R0113's help reworded, its facts unchanged.

  R0118's line differs only by the comma after it.
- **P0526 [backup-now]** is not a diagnosis, and it is not in the seed: an ask changes no object, so nothing is stored. Its code and words are Go constants in `seed.go` (`CodeBackupNow`, `BackupNowRefused` and six reasons), for slice N to raise.
- **The declarations** (`internal/kinds/controllers.go`):
  - `controller:backups` gains four reads by the path `all`: `volume` (its existence, `backup`, `backup_every`, `backup_keep`, `from_backup`); `volume_node` (its existence, `volume`, `node`, `state`, `contents`); `volume_backup` (every field, `newest_set` among them, as its own rows); and `workload` (its existence, `calls`, `mounts`, `hold`). Its read of its own records by `field:volume` gains `newest_set`. It observes `volume.asked` and `node.session`.
  - `volume.asked` joins the observations a declaration may name.
  - `controller:diagnoses` lists R0119 and reads no outcome: see the first difference below.
  - `internal/kinds/reads.go`: the reader text of `WorkloadCalls`, `WorkloadMounts`, `WorkloadHold` and `VolumeBackupKeep` names `controller:backups`, and `WorkloadCalls` names R0119.
- **The release compiler** (`internal/kinds/release.go`, `defaultChanges`). A field that is required in neither revision, with a default in both, may take a new default. The plan's line is `~ NAME (field N): its default changes from A to B; objects keep their values`, with a duration written in whole hours, minutes or seconds. A default added where there was none, or taken away, is still refused with P0516, and so is every other P0516 case.
- **`defaultBackupEvery`** is one hour (`internal/controllers/backups.go`), as the seed's default.
- **Node protocol 17** (`internal/nodeproto`): `BackupOrder.set` and `BackupRun.set`, each a pointer to a string left out when absent; `SetSince = 17`; `ProtocolMax = 17`; `Pinned[17]`. Nothing fills either field.
- **The fake node: no change.** It decodes 17 with the schema's own types and offers 10 to 17 by the constants. `--protocol 10-16` holds it to 16. It sends no set: slice T1 holds `internal/fakenode/backups.go`.
- **Scripts:** `scripts/release-13-shapes.sh`, new. `scripts/release-12-shapes.sh` is unchanged: on a tree that is not release 12 it already prints `SKIP` and exits 0.

### Differences from the plan, and why

- **`controller:diagnoses` does not read the workload's outcomes.** The plan has it read `state`, `changeset` and `target_rev`. Declared, `nextgen debug seed --check` refuses the seed with P0801: "diagnoses writes diagnosis, which outcomes reads (diagnosis); outcomes writes outcome, which diagnoses reads (outcome)". `controller:outcomes` already reads diagnosis, so the two cannot be ordered. This touches decision 18 and "Not settled" 6. Slice D must find the last ready generation from what the controller already reads, the workload's history and its placements. Otherwise the seed changes again, which is allowed while release 13 is open. There are two other ways: `controller:outcomes` stops reading diagnosis, which changes how an outcome copies an open diagnosis; or the order rule allows this one cycle.
- **A plan still prints `backup_every` in milliseconds.** "Faults found and not fixed" puts this fault in S0. The value is rendered by `kinds.Display`, which history, the API, migration and record conversion also use, and which this slice's brief did not give it. So a plan prints `3600000` and `86400000`. Only the release's own plan line writes `24h` and `1h`. The PASS lines give the milliseconds as printed. It is left for the supervisor to place.
- **Step 3 holds a third volume, `spool`, whose first run the fake node never answers.** Its order stays in the node's set through the stop, the raise and step 5. Release 12's step 5 had no backup or restore order in either session. Here the frames compared carry one, the message to which protocol 17 adds its field.
- **Step 4 plans two declarations,** the application's and `spool`'s, so both volumes that declared no period are shown.
- **The PASS lines carry the plan's words, each with a parenthetical of what was counted.**

### Shortcuts

- **The new reads only invoke.** `controller:backups` reads none of them until T1 and N. Each change they match invokes it for every volume and the target, and it decides what it decided before.
- **P0526's words are constants with no caller.** Slice N may move them.
- **`carry-forward.sh` prints no ADDED line for `newest_set`.** Its own store holds no `volume_backup`. `release-13-shapes.sh` reads each record itself, after the raise and after the fake node reconnects.

### Pins

- Release 13's seed: `sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0`.
- Node protocol 17's schema: `sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`.

Both are first pins. These are unmoved, as step 1 checks against the list in `release-13-shapes.sh`:

| Pin | Value |
|---|---|
| release 12 | `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b` |
| protocol 10 | `sha256:7fa0c5f344bac1ff2b8ddd29f4af9a09ddcd8c6cc9857400e3fd22438779ae28` |
| protocol 11 | `sha256:a9a7ea71bb130327123449407ffb1ba8ff99a2ba046e40fcd031a2fe58150679` |
| protocol 12 | `sha256:c565300c4a5806681360e905831c2f1e74be9c995d6782920291773ff79ff26b` |
| protocol 13 | `sha256:3094d3c3c78f65763ae3e1dd11fce168725a9627744c93ae94750d35ef6fa7e6` |
| protocol 14 | `sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a` |
| protocol 15 | `sha256:9d95bb373a5fc0877a71155c45610d7b56e34f99cbe53d6257641b92d37d881d` |
| protocol 16 | `sha256:eec61b8acdb57508a709c82e93941a20371145ffcebbafd04d91f396f0384c92` |

### Results

`scripts/release-13-shapes.sh`, on a laptop, with fake nodes, `NEXTGEN` unset, and `NEXTGEN_R12` naming a binary built from `a8bf889`:

```text
PASS pins: release 13's seed and protocol 17's schema are their pins; release 12's seed and protocol versions 10 to 16 are what they were
PASS a release 13 server starts on a fresh store; a volume declared with no period reads every 1h, keep 336, and its plan marks both as defaults (cluster version 13, seed sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0, no failed entry; backup_every 3600000 ms and backup_keep 336, each "(default)" in the plan and read back after the apply)
PASS a release 12 store is carried forward in one finalize entry: every volume reads the backup_every and backup_keep it read before, every volume_backup reads newest_set empty, and no instance is started again (volumes data and spool, which declared no period, 86400000 ms and 14; volume logs, which declared its own, 21600000 ms and 7; each volume_backup's newest, newest_at, listed, run, run_at, failures, last_error and made_from the same, data's and logs' of a run done and spool's of a run in flight, through the raise and after the fake node at 16 reconnected; the instance list and the fake node's instances, each with its identity, generation, start time and assignment, the same byte for byte; the 34 entries before it unchanged, cluster version 13, no failed entry; scripts/carry-forward.sh --expect carried with the same binaries: 24 checks passed, among them 5 that no instance is started again)
PASS on the carried store, the unchanged declaration planned again shows backup_every 24h to 1h and backup_keep 14 to 336, each marked a default, and nothing else (volumes data and spool, which declared no period: 86400000 -> 3600000 ms and 14 -> 336, each "(default)"; volume logs, which declared 6h and 7, and every workload and the route unchanged; the index staying 43, 5 entries after the finalize entry at 38, with the fake node at 16 connected and the controllers at rest)
PASS nextgen debug release-plan on a copy of the release 12 store prints the plan the server then prints, and writes no entry (15 lines, line for line; the copy's 34 entries unchanged, no finalize entry; the store's own directory untouched)
PASS a fake node held to version 16 is sent, byte for byte, the frames a release 12 control plane sends it (release 12 reopened on a copy of the same stopped store, with a fake node at 16 on a copy of the node's directory at the stop, against release 13 after the raise: every frame release 13 sent it is the same bytes as one release 12 sent, its session number, a set's version, an ack's sequence number, a ping's tick and the welcome's cluster version, 12 then 13, aside; release 13's sets are release 12's last set, which orders volume spool's run in flight; no set)
PASS status reads undeclared_reads 0 (the carried store, with a backup target, once the fake node at 16 had taken its set from release 13; the fresh store, after step 2)
PASS all steps
```

The raise's plan, as the server printed it and as `debug release-plan` printed it first:

```text
release 13 brings this store forward from cluster version 12, in one finalize entry that adds 0 schema objects. The plan:
  ~ kind workload revision 1 -> 2
    ~ diagnosis R0113: reworded
    + diagnosis R0119
  ~ kind volume revision 1 -> 2
    ~ backup_every (field 5): its default changes from 24h to 1h; objects keep their values
    ~ backup_keep (field 6): its default changes from 14 to 336; objects keep their values
  ~ kind volume_backup revision 1 -> 2
    + newest_set (field 14): string, default ""
  ~ controller diagnoses: its declaration changes in diagnoses
      diagnoses: + R0119
  ~ controller backups: its declaration changes in observes, reads
      observes: + volume.asked; + node.session
      reads: + volume_backup [newest_set] by field:volume (its own rows); + volume [(exists) backup backup_every backup_keep from_backup] by all; + volume_node [(exists) volume node state contents] by all; + volume_backup [(exists) volume newest newest_at newest_bytes listed run run_at failures last_error due_ms made_from made_from_at made_from_store newest_set] by all (its own rows); + workload [(exists) calls mounts hold] by all
  cluster version 12 -> 13
```

Step 4's plans of the unchanged declarations on the carried store, each object written and its fields:

```text
~ volume data
    backup_every (field 5): 86400000 -> 3600000    (default)
    backup_keep (field 6): 14 -> 336    (default)
~ volume spool
    backup_every (field 5): 86400000 -> 3600000    (default)
    backup_keep (field 6): 14 -> 336    (default)
```

Step 5 compared release 12's session of 8 frames (welcome, assign, ack, ping, file_content) with release 13's of 11 (welcome, assign, ack, ping). Both were at protocol 16. The last set was 4947 bytes and held `spool`'s backup order, with no `set`. Release 12's last set before its stop was the same bytes.

Also run on this tree, each with `NEXTGEN` unset:

- `scripts/carry-forward.sh --from a8bf889 --expect carried`: `PASS carry-forward: CARRIED, release 13 on a store of release 12, in 22 s`. Its 24 checks passed. Five F.5 checks say no instance was started again. F.4 says `controller:backups` orders a run of a volume release 12 made within 10 s of the target, and F.6 says release 12 refuses the carried store and writes no entry to it.
- `scripts/stage1.sh`, `stage2.sh`, `stage3.sh`, `typed-refs.sh` and `controllers.sh`: each `PASS`.
- `scripts/one-application.sh X B R`: `PASS one application: groups X B R`. The steps that need a machine skipped, as they say.
- `scripts/release-12-shapes.sh`: `SKIP release-12-shapes.sh: this tree is release 13, and the script tests release 12 itself; run it at release 12's last commit`, exit 0.
- `go test ./internal/kinds/ ./internal/nodeproto/ ./internal/controllers/ ./internal/release/ ./internal/fakenode/`: `ok` for `nodeproto` and `controllers`; the other three have no test files. `go vet` on the same packages was clean, and `gofmt -l cmd internal` printed nothing.
- `scripts/precheck.sh scripts/release-13-shapes.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `release-13-shapes` passed; `PRECHECK PASS (logs removed)`. Run that way, with no `NEXTGEN_R12`, the script built release 12 from this repository's HEAD, which is release 12.

**Scripts that fail only for the release's numbers or its default, not changed here:**

- `scripts/second-peers.sh`, run: C.1 to C.7 pass, then C.8 fails at line 667, `[ "$OUT" = "$p" ] || fail "solo's session is at protocol $OUT, want $p"`, with "solo's session is at protocol 17, want 16". Line 656 starts the session meant to be at 16 with no `--protocol`, and the fake node now offers 17. By reading, line 260's frame check, `'"protocol":16,' not in a[0][1]`, fails next. The fix is `--protocol 10-16` on line 656.
- `scripts/two-tenants.d/80-cpu.sh`, by reading, needs a real node: line 378 accepts a session at protocol 14, 15 or 16 only, and an agent of release 13 speaks 17. The fix is one more case, `*", protocol 17"`.
- `scripts/backup-plan.sh`, run, fails for the new default: L2.1 passes, then L2.6 fails at line 146, `need "backup    on, every 24h, keep 14; no backup target is declared, so its data is on one disk only (W0302)"`, since `view volume` of a volume declared with no period now says every 1h, keep 336. By reading, lines 176 (`every 24h; 14 good backups wanted`) and 249 (`backup    on, every 24h, keep 14, to ...`) fail next for the same reason.
- `scripts/release-12-shapes.sh` skips, as above.
- `internal/controllers/hold.go`, lines 122 to 126: the comment says the backups controller's test period is scaled "against the default 24 h". The code reads `defaultBackupEvery`, so the scale is now against one hour, and the comment is stale. The file is not this slice's.

**Sentences the new default makes stale.** `docs/getting-started.md` has none. In `docs/an-application.md`:

1. Section 4's box: "No command takes a backup now: after the first, a volume's next backup comes at its `backup_every`, 24 hours unless it declares one. To have backups sooner, declare a shorter period on the volume, as below." A volume made from release 13 on is backed up every hour unless it declares one. A volume made before keeps 24 hours until its declaration is applied again. Its first clause goes stale with slice N, not with S0.
2. Section 4, `backup target set`'s last lines: "and then at its own period, every 24 hours by default". The command's own line says "at its own period" and no figure.
3. Section 4, "**Sooner than a day.** Nothing takes a backup on demand. A volume declares its own period with `backup_every`, at least one minute. In `tasks/app.ts`, for a backup of the database every hour:", with the example `backup_every: "1h"`. The example now declares the default.

Section 10's "on an install younger than a day ... `--from 24h` asks for a time before the oldest backup and is refused" stays true: a span reaches back only as far as the backups do.

**The break,** as the plan gives it. `defaultChanges` was taken out of `fieldChanges`, so every changed default was refused again, and the binary was built. `OLD_BIN` (release 12) and `NEW_BIN` (the break) were given to `scripts/carry-forward.sh --expect carried`, which then failed:

```text
REFUSED: release 13 on a store of release 12
FAIL the outcome is REFUSED, --expect carried
    it said: release 13 refuses this store at cluster version 12, and writes no store entry. The plan:
      error[P0516] ~ backup_every (field 5): its default changes; not brought forward in this build
      error[P0516] ~ backup_keep (field 6): its default changes; not brought forward in this build
PASS refused by name: error[P0516]
PASS the store's entries are unchanged, byte for byte (34 entries)
PASS no finalize entry
FAIL carry-forward: REFUSED with 1 failed checks, in 8 s
```

`release-13-shapes.sh` with the same binary failed in step 3: `debug release-plan` on the copy exited 2 with the same refusal. The case was put back, and `release.go` read as before by checksum.

**One break of each new step.** Each was undone at once and checked by checksum. A break that changed the seed set release 13's pin to the broken seed for its run, since step 1 would fail first otherwise.

| Break | Where it failed |
|---|---|
| protocol 13's pin changed by one character in the source | step 1: "an earlier pin moved" |
| `backup_keep`'s default left at 14 | step 2: "the plan of a volume with no period does not show backup_keep 336 as a default" |
| `newest_set`'s default set to `x` | step 3: "volume_backup data reads newest_set "x" through the raise, want empty" |
| admission keeping a stored value for a field the declaration leaves out | step 4: "the unchanged declarations' plans on the carried store are not the two defaults of volumes data and spool and nothing else" |
| `BackupOrder.set` without `omitempty` | step 5: release 13's set holds `"set":null`, and its sets are not release 12's last set |

The last break did not move protocol 17's pin. The schema's hash covers each field's wire name and type, not `omitempty`, so only the frame comparison sees it.

**Not run here:** a real node, or the agent at 17. An agent at 17 meeting a release 12 control plane, and the real agent at 16 meeting release 13. `scripts/raise-rehearsal.sh`, the standing install's store, a release 11 store, and any script not named above. The path `all` with many volumes or workloads. Whether a report trigger for `volume.asked` reaches the controller.

### Limits

- Nothing new is served. No order or report carries a set, no record's `newest_set` is written, nothing opens R0119, and nothing raises P0526.
- **The path `all` is not scoped.** A change to any volume's backup fields, any `volume_node`, any `volume_backup` (its own writes included) or any workload's `calls`, `mounts` or `hold`, and the making or retiring of any of them, invokes `controller:backups` for every volume that is not retired and for the target, in every tenant. In step 4's run the index stood 5 entries after the finalize entry, with the fake node at 16 connected, a backup run in flight and the controllers at rest. With many volumes it was not measured.
- **"Not settled" 3, by reading, not by a run:** the path `all` serves a read of a decision kind. The feed matches a change by its kind's name (`match`, `internal/controllers/feed.go`), and `all` leads to every object `controller:backups` acts on (`backupObjects`). Whether one member's invocation takes another's record, as decision 6 needs, is T1's to show.
- **"Not settled" 4, by reading:** an observation invokes a controller under a key it read the observation by (`observed`, `internal/controllers/runtime.go`). The declaration accepts `volume.asked`. Slice N needs a key for the ask and a call to `observed` when the ask comes: one line in the runtime.
- Step 5 compares one scenario's frames: a set with secrets, declared files, mounts, a call, a job, a held workload, a gateway's route and one backup order. No restore order was in either session. Release 13's session sent no `file_content`, since the fake node already held the files.
- A volume carried from release 12 keeps 24 hours and 14. A plan of its unchanged declaration shows both changing, marked as defaults. Decision 16 accepts this. A person may read it as a change they did not make.

### Decisions, each new: for the owner to overturn

1. **`controller:diagnoses` lists R0119 and reads no outcome** (design). A read of outcome is a cycle (P0801). Slice D reads the last ready generation from the workload's history and placements, or the seed changes again while release 13 is open. The alternatives: `controller:outcomes` stops reading diagnosis, or the order rule allows the cycle.
2. **A changed default is carried only for a field that is required in neither revision and has a default in both** (code). A default added or removed stays P0516.
3. **The release plan writes a duration default in its largest whole unit of h, m and s,** else in ms, and any other default as `Display` gives it (code).
4. **A plan's field values still print a duration in ms** (code). Left from the Faults list, since `kinds.Display` is shared.
5. **P0526 is Go constants beside the seed, not seed text** (code).
6. **The four new reads trigger on each named field,** and the read of `volume_backup` by `all` is of its own rows (code). A read of a kind it writes that is not its own would be a cycle with itself.
7. **`controller:backups` observes `node.session`, and `volume.asked` joins the observations** (code). Neither invokes it until T1 and N read them.
8. **The fake node is unchanged** (code). It speaks 17 by the constants, and `--protocol 10-16` holds it to 16.
9. **`release-12-shapes.sh` is left to skip** (code), as release 11's and 10's do.
10. **Step 3 puts a backup order in flight,** so step 5 compares a frame protocol 17 changes (code).

### Sentences for the ADRs and CONTEXT.md

For the supervisor's pass after slice X:

- ADR 0020, first build: "A release may change the default of a field that is required in neither revision and has a default in both. A default is filled when an object is written, so stored objects keep their values, and the release's plan says `its default changes from A to B; objects keep their values`. A default added or taken away is still refused (P0516)."
- ADR 0028: "Protocol version 17 adds `set` to a backup's order and to a node's report of a run. Each is a pointer left out when absent, so a session below 17 is sent what release 12 sends it."
- ADR 0006: "A volume's `backup_every` defaults to one hour and its `backup_keep` to 336. A volume written before release 13 keeps 24 hours and 14 until its declaration is applied again."
- ADR 0017: "R0119 is declared on workload. `controller:diagnoses` cannot read a workload's outcomes, since `controller:outcomes` reads diagnoses."
- CONTEXT.md: nothing from S0. "Backup set" comes with T1.

### Invariants

- A release 12 store is carried forward in one finalize entry. Every volume reads the `backup_every` and `backup_keep` it read before, every `volume_backup` reads `newest_set` empty, and no instance is started again.
- A session at protocol 16 is sent what release 12 sends it, byte for byte, but for the session number, the set's version, the ack's sequence number, the ping's tick and the welcome's cluster version. No frame holds `set`.
- Release 12's seed pin and the pins of protocol 10 to 16 do not move.

### The feature-table sentence

Release 13 (node protocol 17) declares a volume's new default period, one hour kept 336, a backup set's identifier in the store and in protocol 17, and R0119. It carries a release 12 store forward in one finalize entry with every volume's period kept, and sends a node held to protocol 16 what release 12 sends it.

### For the rewrite

- A default belongs to the write that used it, as the plan says. Keep with the object which fields were defaulted, so a later release can tell a declared 24 hours from a defaulted one. The first build cannot, and a plan of an unchanged declaration on a carried store shows a change nobody made.
- The protocol's pin covers each field's name and type, not whether it is left out when absent. A field that would change the bytes an older node is sent is caught only by comparing frames. Pin the encoding too, or keep the frame comparison.
- A diagnosis that needs an outcome, and an outcome that copies a diagnosis, cannot both be declared reads under a rule that orders controllers by what they read. Decide which way the dependency runs before either is built.

## Build log: F

The applier of release 13 halts at a finalize entry above its release, as [ADR 0020](../../../docs/adr/0020-upgrades-expand-finalize-contract.md) says. Built on `9ca9946`, which changes only documents on top of S0's `73b65ac`. Laptop only. The seed and protocol 17 did not move.

### What was built

- **`finalize`** (`internal/store/apply.go`) gains one case. A finalize entry whose `To` is above `release.Version` returns an error that wraps `member.ErrHalt`, with the plan's words: "a finalize entry to cluster version N, above this release, M: start release N or later". The case comes once the entry is known to be a finalize entry with its cluster versions, and before its other checks. `Apply` already passes a halt through without a verdict. The member then rolls back the batch it is applying and ends the process with exit 1, as for every other halt (`member.fatal`). Nothing of the entry is applied: no row, no `store_log` row and no failed entry, and the cluster version stays at `From`. The function's comment says so. `apply.go` now imports `internal/release`.
- **Its one test**, `internal/store/finalize_halt_test.go`, new: `TestFinalizeAboveTheReleaseHalts`. A halt ends the process, so each open of the store runs in a child: the test's own binary, run again with two environment variables. The first child opens a fresh store, commits the bootstrap (`entry.FromSeed`), takes a log snapshot, and commits a finalize entry from 13 to 14. It must exit 1, with the member's halt line holding the words. The stopped store is then read through `store.ReadFile`. It is at cluster version 13. The entry's index is in neither `store_log` nor `store_failed_entries`, and `store_meta`'s applied index is below it. The second child opens the store and waits for its log to be applied. It must exit 1 at the same index, and the same reads hold after it.

### Differences from the plan, and why

- **The test takes a log snapshot after the bootstrap.** Without one, the checks after the second open failed: "after the second open: the cluster version: SQL logic error: no such table: store_info (1)". The halt was the same, at the same index. The cause: a halt leaves no clean-stop marker, so the next start rebuilds the database under the default check (`rebuild`). With no log snapshot, it replays from the log's start, and a halt rolls back the whole batch being applied. Here that batch held the bootstrap too, so the database at rest held nothing. A store that has run has a log snapshot, and a restore rebuilds from the backup's snapshot, so the test does as they do. The finding is under Limits.
- **Beyond the plan, `scripts/stage3.sh` was run.** Its step 10 starts this release's binary on a newer release's store, and restores that store's backup with it.

### Shortcuts

- The test's finalize entry carries only its cluster versions, with no kind revision or row. Admission never writes one like it. The applier takes it, as the break shows.
- The test reads `state.db` through `store.ReadFile`, which reads through the write-ahead log the halt left. It does not compare files.

### What an operator sees

On the laptop, a store halted by the test's first child, then `nextgen server --dir` of this tree started on it twice. Each start printed nothing on stdout, wrote no `nextgen.addr`, and exited 1 with these two lines on stderr (raft's own lines aside):

```text
member: rebuilding .../state.db: the last stop was not clean: no clean-stop marker
member: halt: entry 4: halt: a finalize entry to cluster version 14, above this release, 13: start release 14 or later
```

The words name the release to start, so nothing was changed for them. `nextgen debug release-plan --dir` on the same store printed the same two lines and exited 1, with no plan and no line saying nothing was written.

By reading, not run:

- **Under the install's unit** (`scripts/home-trial/nextgen-server.service`): `Restart=always`, starting 2 s after an exit and growing to 60 s over five restarts, and it never gives up. The server is started again and again, and each start halts at the same index with the same line in the journal. `systemctl status nextgen-server` shows the unit restarting after exit code 1, with that line among the last lines.
- **`sudo nextgen status` on the install:** the unit's `ExecStartPre` removes the address file, and a halted server never writes it. So the command says "/etc/nextgen/owner.token holds the owner's token, but /var/lib/nextgen/server/nextgen.addr names no server: is nextgen-server running? (systemctl status nextgen-server)". The release to start is named in the journal, not by `nextgen status`.
- **`nextgen restore` with this binary,** of a backup whose log holds such an entry after its newest log snapshot. The copy that restore opens to read the store halts the restore's own process, with the same line and exit 1, before anything is put in place. Its scratch directory is left behind. Restore's own words say the next restore removes it. Before F, the copy applied the entry and the release plan refused the store, with its own words and exit code. Step 10 of `stage3.sh` does not reach this case: its backup's log snapshot was taken after the newer release's finalize entry.

### Results

Each with `NEXTGEN` unset, under the laptop's timed lock:

- `go test -count=1 -v -run '^TestFinalizeAboveTheReleaseHalts$' ./internal/store/`: `halted twice at entry 4: member: halt: entry 4: halt: a finalize entry to cluster version 14, above this release, 13: start release 14 or later`, then `PASS`.
- `go test -count=1 ./internal/store/...`: `ok` for `internal/store` and `internal/store/member`. The other three packages have no test files.
- `scripts/stage1.sh`: `PASS`.
- `scripts/stage2.sh`: `PASS`.
- `scripts/carry-forward.sh --from a8bf889 --expect carried`: `PASS carry-forward: CARRIED, release 13 on a store of release 12, in 21 s`, with 24 checks passed. Among them: `PASS F.6 release 12 refuses the carried store: nextgen server: this store is at cluster version 13, above release 12: a release does not open a store that a newer release brought forward (P0506); start it with release 13 or later`.
- `scripts/release-13-shapes.sh`, with release 12 built from `9b2f223`, S0's parent: its seven PASS lines, each as in "Build log: S0", then `PASS all steps`.
- `scripts/stage3.sh`: `PASS`. Step 10 printed as before: `10. A on the store: exit 1: nextgen server: this store is at cluster version 14, above release 13: a release does not open a store that a newer release brought forward (P0506); start it with release 14 or later`, and for A's restore of the newer store's backup, `nextgen restore: the backup's store is not one this release opens: this store is at cluster version 14, above release 13: ... (P0506); start it with release 14 or later (nothing was changed)`.
- `nextgen debug seed --check`: `ok sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0`. `nextgen debug protocol --check`: `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`. Both are S0's pins.
- `scripts/precheck.sh scripts/release-13-shapes.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `release-13-shapes` passed; `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal` printed nothing.

**The break,** as the plan gives it. The case was taken out of `finalize`, with its import, and the test failed:

```text
the finalize entry from 13 to 14 did not halt the member: exit 0, the store reads cluster version 14 (<nil>), want 13
stdout:
bootstrap 3
the finalize entry returned: index 4, failed "", error <nil>
```

The entry was applied, and the store read 14. The case was put back, and `apply.go`'s SHA-256 was again `1d3373102e465f6a3b003bfeb14695b238111496aceb0ba6f2fd5f7f9991f75c`, as before the break.

**Not run:** a real machine; a store with data; a finalize entry in the middle of a replayed batch; a log snapshot older than an earlier finalize entry; `nextgen restore` of a backup whose log holds a newer finalize entry after its snapshot; the install's unit; an independent check, which comes with S0's.

### Limits

- **Release 13 only.** Release 12's applier is not changed, by decision 19. A release 12 binary still applies a finalize entry to 13 or above, and serves until its next start refuses the store (P0506).
- **A halted start leaves the database where its batch began, not just before the entry.** With the default check, every start after a halt rebuilds from the newest log snapshot. That is the snapshot's index, possibly well below the finalize entry, and with no snapshot an empty database. The log keeps every entry, nothing serves, and the next start halts at the same index. A log snapshot older than an earlier finalize entry leaves the database at that older cluster version at rest. Nothing serves it.
- **Restore and release-plan say the halt in the member's words,** with exit 1, and not in their own words with their own codes (above). Changing that is in `cmd/nextgen`, which F does not hold.

### Found, not fixed

- **A bootstrap entry above the release is not halted.** `bootstrap` sets the cluster version the entry gives. Suppose a store made by a newer release loses its database while its log still begins at the bootstrap. This release rebuilds it and serves it at the newer version, until its next start refuses it (P0506). (Corrected after the independent check ran it: the database is rebuilt by this release's applier, and the same start then refuses with P0506 before it listens, on every start, so nothing is served; the newer release then finds the stamp wrong, rebuilds, and its tables are its own.) The same test in `finalize`'s bootstrap branch would close the gap. It is not in the plan, so it was left.
- **The halt line says "halt" twice:** "member: halt: entry 4: halt: a finalize entry ...". `member.fatal`'s format prefixes "halt: entry N: ", and `ErrHalt`'s own text is "halt". The member's other halts read the same. The fix is in `internal/store/member`, which F does not hold.

### Decisions, each new: for the owner to overturn

1. **The halt comes before the finalize entry's other checks** (code). A finalize entry above the release halts whatever its `From`, or whether it goes up. A newer release wrote it, and that release's rules judge the rest. The alternative is to check `From` first, which would record a failed entry where the newer release might rule otherwise.
2. **No code for the halt** (design). The words are the plan's and carry no P-code. A halt is not a refusal of a request, and no diagnosis code may be given out here. P0506, "a store a newer release brought forward", is the nearest. Restore's and release-plan's own refusals carry it today, and a halt does not.
3. **The test takes a log snapshot before the finalize entry** (code), as above. The case without one was seen once, and it is not kept as a test.

### Sentences for the ADRs and CONTEXT.md

- ADR 0020, first build: "Release 13's applier halts at a finalize entry whose cluster version is above its release, before it applies anything of it. The store stays where it was, the server exits saying `start release N or later`, and every later start halts at the same index. Release 12's applier, which is taken, does not halt."
- CONTEXT.md: nothing.

### Invariants

- A release's applier applies nothing of a finalize entry above its release: no row, no `store_log` row and no failed entry, and the cluster version does not change.
- Every later start of the same binary halts at the same index.

### The feature-table sentence

Release 13's applier halts at a finalize entry above its release, as ADR 0020 says, so a binary older than its store's log stops and names the release to start, where before it served.

### For the rewrite

- A halt that ends the process can be tested only from a child process, and every caller says it in the member's words. The member should hand the halt back to whoever opened it, so that the server, a restore and a release plan can each say it in their own words, with their own exit codes, and clean up after themselves.
- A halt during a replay rolls back the whole batch. That is safe, but the database at rest then says less than the log. Apply entry by entry up to the halt, or record where it halted.
- As the plan says: the applier knows its release, and every rule in ADR 0020's list has a test from its first day. This one went untested from the ADR to release 13.

## Build log: T2

A backup set's run on the node, built on `9ca9946`. The run was shown on one real node: a test machine of the documented kind (2 CPUs, 2 GiB, kernel 6.8, LVM 2.03.16), installed with `install --data`. Slice T1, the control plane's half, is being built beside this one and is not in this tree, so no server sends a set yet. A stand-in for the control plane drives the real agent instead. It is a hidden `nextgen debug backup-set` and speaks protocol 17 to the agent on the same machine. The backups go to a real restic REST target on that machine.

### What was built

- **Freeze and thaw** (`internal/agent/volume/freeze.go`, new, Linux only).
  - `Freeze(dir, dev)` freezes the filesystem mounted at `dir` with `FIFREEZE`. It first checks that `dir` is the mount of `dev`. If it is not, it returns `ErrNotMounted` and freezes nothing.
  - `Thaw(dir)` treats `Invalid argument` (the filesystem was not frozen), a directory that is gone and a directory that is not a mount point as "nothing to thaw", not as errors.
  - `ThawUnder(base)` thaws every volume mounted under the agent's `volumes` folder.
- **The snapshot split in two** (`internal/agent/volume/snapshot.go`).
  - `Snapshot` is unchanged for a run alone. Its parts are now separate:
    - `snapCheck`: the volume's size, and no snapshot of that name already there;
    - `TakeSnapshot`: `lvcreate` and nothing else;
    - `SnapshotWait`: the wait for the device.
  - `SetRoom(ids)` is the set's room check, made before anything is frozen. It reads the group's free room once and adds up each volume's need in the order given. It refuses a volume that would not fit beside the ones before it, and a volume whose snapshot name already exists. `NoRoomError` gains the room the set's other snapshots take, and its words say so.
- **The set's run** (`internal/agent/agent/backup.go`). `BackupJob` gains `Set`. `RunBackup`, a run alone, is unchanged in what it does. It now uses a `part` type that holds one volume's report, record, snapshot and send, so a set's members share that code. `RunSet` runs a set in this order:
  1. the records and the node's backup lock, as a run alone takes them;
  2. the stated time, read once;
  3. the room check;
  4. a freeze of each member in identity order;
  5. each snapshot;
  6. a thaw of all;
  7. only then, one member after another: the wait for the device, the mount, restic and the list.

  Both backups carry the same `--time` and the tag `set=SET`. The agent's line prints the milliseconds frozen, split into freezes, snapshots and thaws, and the stated time, "read before the first freeze".
- **Every way out thaws:**
  - a `defer` on every return;
  - a watchdog `time.AfterFunc(10 s)` from the first freeze, which thaws all and fails the whole set;
  - `thawAtStart` in the agent's start, before the backup records are cleaned and before anything else touches a volume;
  - the unit's thaw at its stop (below).

  A freeze or snapshot that fails under the freeze thaws every volume, removes the snapshots this run made, and fails every member. Each member's line names the member that failed and the milliseconds it stayed frozen.
- **The agent's side of the session** (`backup.go`).
  - Orders in one Assign that carry one `set` and one run start one `RunSet`, once, keyed by that run. Every member's order carries the lead's run, as the stand-in sends them. Orders with one `set` and different runs would each start a run of their own.
  - Each member keeps its own report, record (`RUN-VOLUME.json`, where a run alone keeps `RUN.json`) and withdrawal: a member is withdrawn by its own order's absence.
  - A member's order that arrives after its set's run has begun is failed with "the set's run had begun without this volume, and its instant is past: it is backed up at the set's next run".
  - Reports are sent sorted by run, then volume.
  - At the start, the records of a cut run are grouped by `set` and marked failed, as a run alone's are.
  - An order with no set runs `RunBackup`, as release 12's does.
- **A test hook** (`backup.go`, `freezeHold`). It is used only when `NEXTGEN_TEST_HOOKS=1` and `NEXTGEN_TEST_FREEZE_HOLD` names a file. The file is read once and removed. Its milliseconds hold the freeze after the snapshots, so a script can kill the agent inside the freeze or let the watchdog fire.
- **The stand-in** (`cmd/nextgen/debug_backupset.go`, new): `nextgen debug backup-set serve|list|fetch`.
  - `serve` accepts one node session on loopback with protocol 13 to 17, verifies the node's proof, and sends an Assign built from `assign.json` in its folder each time that file changes. It writes the node's reports to `report.json` and `reports.jsonl`.
  - `list` and `fetch` read a volume's repository with the stand-in's keys. `fetch` restores one backup into a folder.
  - The set identifier is the lead's run, as decision 6 says.
- **The thaw at the agent's stop** (`scripts/home-trial/nextgen-agent.service`): one `ExecStopPost` line with its four-line comment, after `KillMode=process`:

  ```text
  ExecStopPost=-/bin/sh -c 'for m in /var/lib/nextgen/agent/volumes/*; do mountpoint -q "$$m" && fsfreeze -u "$$m" 2>/dev/null && echo "thawed $$m as the agent stopped"; done; exit 0'
  ```

  systemd runs it after every stop, a kill and a crash included.
- **Group Tn** (`scripts/release-13.d/node.sh`, new). It runs alone, as `bash scripts/release-13.d/node.sh [STEP]`, and takes its machine from `T2_SSH`, read from the environment or `experiments/local.env`. Unset, it prints a `SKIP` line naming the variable for each step. Set, it builds the bundle as `scripts/first/bundle.sh` does, copies it to the machine and runs itself there as root:
  1. the first time, the documented `install --data`; on a later run, the new binary and agent unit put in place;
  2. rest-server 0.15.0 by its pinned SHA-256, append-only, with private repositories;
  3. the stand-in;
  4. the agent pointed at the stand-in by a drop-in;
  5. three volumes made through the stand-in;
  6. a writer that adds one to a counter on the first volume, then on the second, without pause;
  7. Tn.1 to Tn.5.

  At its end it thaws anything a failed step left frozen, takes its drop-ins away and points the agent back at the cluster's own server.

### Differences from the plan, and why

- **The experiment was not run again.** It has run (`experiments/x7-frozen-snapshot`), and decision 2 stands. Each point the plan takes from it is built:
  - the room is checked with the group's own figures;
  - an existing snapshot's name is refused before the freeze;
  - only the snapshots happen under the freeze;
  - `Invalid argument` at a thaw is not an error;
  - a failure under the freeze fails the set;
  - the unit thaws at its stop.
- **The set is driven by a stand-in, not by the control plane.** T1 is not in this tree. The stand-in sends what decision 6 says the session sends: every member's order in one Assign, with the lead's run as the set.
- **With three or more members, a member with no room fails alone, and the rest are frozen together.** Tn.4 has two members, so one is left, and the plan's "nothing is frozen" holds.
- **One member left after the room check is snapshotted with no freeze.** The line says "nothing was frozen: one volume of the set ... one snapshot is one instant by itself".
- **Tn.3 covers the watchdog.** The plan's experiment listed "the watchdog firing" as not run. Here the hook holds the freeze 12 s, the watchdog thaws at 10 s, and both members fail.
- **The thaw at stop is a shell line in the unit,** not a Go command. The unit is the only thing that runs after a kill of the agent, and `fsfreeze` is in util-linux, which the documented machine has.

### Shortcuts

- **The stand-in is one session for one node.** It has no store, no admission, no controller and no hold. Its keys are made at random in its folder. It writes no store record, so no `newest_set` is written.
- **The test hook is in the agent's code,** behind two environment variables, as earlier hooks are.
- **A later run of `node.sh` on the same machine** puts the binary and unit in place directly, not by install's path. Install's path refuses an installation it finds.
- **restic 0.16.4 comes from the machine's packages,** as `install --data` installs it.

### Pins

No seed or protocol change. The seed is `sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0` and protocol 17 is `sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`, as S0 pinned them. See Results for the checks.

### Results

`T2_SSH=MACHINE bash scripts/release-13.d/node.sh`, from a laptop with `NEXTGEN` unset, on the test machine, the last of three whole runs:

```text
PASS Tn.1 a set of two volumes: both backups at the target carry one time and one set tag, and the agent's line prints the milliseconds the volumes were frozen
PASS Tn.2 a writer that writes a counter to the first volume and then to the second, without pause, during the run: in the two backups, fetched into a scratch folder, the first counter equals the second or is one ahead
PASS Tn.3 the agent killed between the freeze and the thaw: the writer goes on within the seconds printed, once the agent is started again; the run is reported failed; no snapshot is left; the next run is good
PASS Tn.4 a group with no room for one member's snapshot: nothing is frozen, that member fails with the room's words, and the others are backed up
PASS Tn.5 a set's run withdrawn by a hold: it stops as release 11's does, and every volume is thawed
```

What each step counted, in that run:

- **Tn.1.**
  - The agent's line: "2 volumes frozen for 262 ms, and their snapshots taken at one instant (freezes 40 ms, snapshots 212 ms, thaws 9 ms); the stated time ..., read before the first freeze".
  - Both backups have that time and one `set=` tag.
  - An order of the first volume alone, with no set: done, with no set in its report or its tags, and its record named `RUN.json`, where the set's were `RUN-VOLUME.json`.
- **Tn.2.**
  - The writer was at 365 when the run was ordered and at 1,291 when it ended.
  - The two backups, fetched, hold 398 and 398.
- **Tn.3,** three variants:
  - **The unit as installed:** the writer went on 0.0 s after the kill, by the unit's thaw at its stop, before the agent started again.
  - **The unit's thaw taken away by a drop-in:** the writer went on 4.2 s after the kill, 0.1 s after the agent started again, by its thaw at the start.
  - **The hook holding the freeze 12 s:** the watchdog thawed both volumes, and the writer's longest stall was 10.0 s.

  Each run was reported failed and left no snapshot, and the next run was done.
- **Tn.4.**
  - The group's free room was cut to 80 MiB by a filler volume. The 1 GiB volume's snapshot needs 104 MiB and the 256 MiB volume's 64.
  - The larger fails with "no room for a snapshot: the volume group nextgen has 16777216 bytes free beside the 67108864 its set's other snapshots take, and a snapshot of this volume needs 109051904 (a tenth of its 1073741824 bytes, at least 67108864); nothing was changed: free room in the group, or make it larger".
  - The other is backed up with "nothing was frozen".
- **Tn.5,** two withdrawals:
  - **Withdrawn while frozen** (the hook holding the freeze 3 s): both failed with "withdrawn: ... while it waited, its snapshot made, for its turn among the set's volumes". The writer went on 2.8 s after the withdrawal, when the hold ended.
  - **Withdrawn while restic waited on a stopped target:** the first volume stopped "while it opened the volume's repository at the target", and the second "while it waited, its snapshot made, for its turn".

  Afterwards no snapshot was left, the writer went on on both volumes, and the target listed the same backups as before.

The first whole run failed in Tn.1. The script looked for the set's records after its orders had left, and the agent removes them then, as it does a run alone's. The script now looks while the orders stand. The second and third runs passed all five.

**The break,** as the plan gives it. `volume.Freeze` was replaced by a call that freezes nothing:

```text
PASS Tn.1 a set of two volumes: ...
   the writer was at 385 when the run was ordered and at 1416 when it ended; the backups hold 421 (first) and 428 (second)
FAIL in step "Tn.2 the two backups fetched: the first counter equals the second or is one ahead": the second counter 428 is ahead of the first 421 by 7: the snapshots are not of one instant
```

The freeze was put back, and the four files read as before by checksum.

**One break of each new sub-step.** Each was run on the machine with the step it guards, then undone, and checked by checksum.

| Break | Where it failed |
|---|---|
| the unit's `ExecStopPost` line taken out | Tn.3: "with the unit as installed: no line of the unit's thaw at the agent's stop" |
| the thaw at the agent's start taken out (with the unit's thaw also away, as the variant has it) | Tn.3: "with no thaw at the unit's stop: the writer has not gone on 30 s after the kill" |
| the watchdog's bound made 1,000 times longer | Tn.3: "the watchdog: run ... is not failed: done" |
| the set's room check refusing nothing | Tn.4: "c fails with other words: the set's backup failed: the snapshot of volume t2/c could not be taken while the set was frozen (... lvcreate: Volume group "nextgen" has insufficient free space (4 extents): 26 required.); every volume was thawed after 158 ms; no snapshot of the set was kept" |
| a member's withdrawal not acted on | Tn.5: "withdrawn while frozen: ... is not failed: done" |
| the `set=` tag left off | Tn.1: "a's backup carries no tag set=...: ..." |

The room-check break also exercised, on the machine, a snapshot that fails under the freeze. Both members failed with the set's words, the agent thawed both volumes after 158 ms, and no snapshot was left. No PASS line shows this path.

With both thaws taken out, the volumes stayed frozen when the step failed. The script's end then waited on `systemctl stop` of the writer, whose process was blocked in the kernel, until the volumes were thawed by hand. The script now thaws every volume first at its end.

Also run on this tree, on a laptop, each with `NEXTGEN` unset:

- `go test ./internal/agent/... ./cmd/nextgen/`: `ok` for every package that has tests, `internal/agent/agent` and `internal/agent/volume` among them. `GOOS=linux go vet` and `go vet` of the same packages were clean, and `gofmt -l cmd internal` printed nothing.
- `nextgen debug seed --check`: `ok sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0`. `nextgen debug protocol --check`: `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`.
- `scripts/backup-restore.sh`: `PASS all steps`, with L6.6 not run, as it says.
- `scripts/stage4.sh` on the laptop's test machine: `PASS`.
- `scripts/precheck.sh scripts/release-13.d/node.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `node` passed; `PRECHECK PASS (logs removed)`. With no `T2_SSH`, `node.sh` prints `SKIP Tn.N: T2_SSH is not set: no machine` for each step and exits 0.

**Not run here:**

- a set driven by the real control plane (T1);
- a snapshot failing under the freeze, as a PASS line (only by the room break above);
- that the stated time comes before the first freeze, by any check but the code and the agent's words;
- a kill during `lvcreate` itself;
- a database or a sandbox on a member;
- more than two members frozen;
- an agent of release 13 meeting release 12's control plane;
- the standing install.

### Limits

- **More than one set at a time on a node: not built.** The node's backup lock lets one run go at a time, a set or alone. A second set waits for the lock.
- **A volume class other than pinned: not built.** A set's members are LVM volumes on the node's group.
- **A set driven by the real control plane: not built here.** It is T1's, and the demonstration's.
- **A writer on any member waits for the whole freeze:** 262 ms in the last run, about 0.2 to 0.3 s in each run, of which the snapshots were most.
- **A withdrawal under the freeze is acted on after the thaw,** at most 10 s later.
- **The watchdog fails the whole set when it fires,** and the hook is the only way the script can make it fire.
- **A frozen volume blocks more than writes.** With nothing to thaw it, `systemctl stop` of a writer on it waits.
- **The unit's thaw needs `fsfreeze` and `mountpoint`** (util-linux) on the node.

### Decisions, each new: for the owner to overturn

1. **A member with no room fails alone, and the rest go on at one instant** (design). They are frozen together if two or more remain, and with one left nothing is frozen. The alternative: fail the whole set when one member has no room.
2. **A failure under the freeze fails the whole set,** thaws all and removes this run's snapshots (design, as the plan's paragraph says). The alternative: keep the members whose snapshots were taken.
3. **When the watchdog fires, the whole set fails,** since the snapshots may not be of one instant (code).
4. **A volume not mounted on the node is not frozen,** and its snapshot is taken beside the frozen ones; the line names it (code).
5. **The thaw at the agent's stop is an `ExecStopPost` shell line in the unit** (code). The alternative is a small Go command, `nextgen agent thaw`. Slice N adds a path unit to the same folder later.
6. **A member's order that arrives after its set's run has begun is failed,** and is backed up at the next run (code).
7. **A set member's record is `RUN-VOLUME.json`** (code).
8. **A withdrawal is not acted on during the freeze.** The member is stopped after the thaw (code).
9. **Every member's order carries the lead's run as its run and as its `set`, and the node groups a set by that run** (code). This is how decision 6 reads, and the stand-in sends orders that way. If T1 gives each member its own run, the node groups by run alone and makes a one-volume run per member, with no freeze.
10. **A later run of `node.sh` on the same machine puts the binary and unit in place directly** (code).

### Sentences for the ADRs and CONTEXT.md

- ADR 0006, first build: "A backup set's run on a node reads the time, checks the room for every member's snapshot, freezes each member's filesystem, takes each snapshot, and thaws them all, before any device is waited for. Writes to every member wait for the freeze, about a quarter of a second for two volumes on the documented machine. The freeze is undone on every way out of the run, after 10 seconds at most, at every start of the agent, and by the agent's unit when it stops for any reason."
- ADR 0006: "A snapshot that fails while the set is frozen fails the whole set's run, and no snapshot of it is kept. A member without room for its snapshot fails alone, before anything is frozen."
- ADR 0028: "Orders in one assignment set that carry one `set` are one run on the node. Each member is withdrawn by its own order's absence. A member ordered after its set's run has begun fails and waits for the next run."
- CONTEXT.md, for T1's "Backup set": "A set's instant is made by a freeze on its node. A member alone on its node, or left alone by the room check, is one instant with no freeze."

### Invariants

- In a set's two backups, the first counter equals the second or is one ahead.
- No path out of a set's run leaves a member frozen: a return, the watchdog, a kill of the agent (the unit's stop, or the agent's next start).
- A failed set leaves no snapshot.
- An order with no set runs as release 12's does, and its record is `RUN.json`.

### The feature-table sentence

Release 13's node backs up a set's volumes at one instant: it freezes them for the snapshots only, about a quarter of a second for two, and always thaws them, at the run's end, after 10 s at most, at the agent's start and at its unit's stop. Shown on one real node with a stand-in for the control plane.

### For the rewrite

- A freeze outlives the process that took it, so the thaw belongs to something that outlives the process too: the service manager's stop hook and the next start. A watchdog inside the process covers only a process that is still running.
- Do only the snapshots under the freeze. The device wait, the mount and the send come after the thaw, or the freeze's length depends on the slowest disk and the network.
- Check a set's room from the group's figures, added up in the order the snapshots are taken. `lvcreate -L` larger than the room is reduced without a refusal.
- A frozen filesystem blocks a process's exit as well as its writes. A test that fails while something is frozen must thaw before it stops anything.
- A set needs one run with members, each with its own report and withdrawal. Keying the node's runs by run and volume, not by run alone, made that possible without a new message.

## Build log: D

Slice D, a removed call diagnosed (R0119), built on `d2c4fc4`, on a laptop with one fake node and with no node half. `controller:diagnoses` takes a workload that is failing and finds a declared call that a changeset removed since the workload's last ready generation. It then opens R0119 in place of R0102, R0104 or R0105. It works from the store alone. Nothing on the node is read, and no path out of a sandbox is added. The alternative, the node reporting a name asked for, is not built.

### What was built

- **The rule** (`internal/controllers/diagnoses.go`: `removedCall`, `lastReadyStart`, `execOf`, `openAt`, and two places in `reconcileDiagnosis`):
  - A **removal** is a revision of the workload whose `calls` lack a name that its previous revision had. Its changeset, writer and commit time are that revision's. Only the newest removal of each name is read.
  - The **other workload** is the one with that name in the caller's own tenant at the previous revision, found by identity. A removal **stands** while the name is still missing from `calls` and that object is live. A workload deleted and declared again under the same name is another object, so the removal does not stand.
  - The **last ready generation** is read without the workload's outcomes (P0801, "Build log: S0"). It is the newest generation of the workload's instance, placed after the oldest removal, that the instance's history shows ready for the settle time an outcome waits. The history shows a generation ready in one of three ways:
    1. **An end the instance recorded** says `ever_ready` is true and `max_ready_for_ms` is at least the settle time. The end is in `last_end`, which is written at an exit, a loss, a lift, a hold or a job done.
    2. **The current generation** has no recorded end yet, and a counted end or report in this run says so.
    3. **A generation replaced by a new revision while it ran** records no end. It stands in for the outcome its changeset converged when three things hold: its last row is `placed`, it ran for its `ready_within` and the settle time on the running clock, and no diagnosis of the workload was open when the next generation was placed.
  - **R0119 opens** when R0102, R0104 or R0105 is the candidate, the workload is not held, and a standing removal falls after the start of the last ready generation. It opens in place of that code, and names the newest such removal:
    - `other`, the workload the call named;
    - `changeset`;
    - `by`, the writer's name;
    - `at`, the commit time in UTC;
    - `failing`, the replaced code and its first line, as in `R0102: d1-app exits on start: code 1 after 0.1 s, before it was ever ready`.
  - **R0119 ends `lifted`** once a removal since the last ready generation exists and none stands: the call is declared again, or the other workload is gone. It ends whatever the damping bucket holds, as R0113's lift does, then spends one from the bucket. What the node reports next then opens, or does not, by the rules of before.
  - **R0119 ends `ready`** by the ready path of before, but only once the generation has reported ready for the settle time. Until then it waits for a report (`waitReport`) and stays open. A job that exits 0 ends it at once, as before.
  - **It ends `retired`** with the workload, by the path of before. While it is open, a different candidate code, such as R0101 or R0107, replaces it by the rules of before.
- **One new read** (`internal/kinds/controllers.go`). `controller:diagnoses`' read of the workload's instance by `field:workload` gains `last_end`, and the comment on R0119 says what it reads. Nothing else in the seed changes. R0119's six facts are as S0 wrote them, and each is filled.
- **The seed pin** (`internal/kinds/release.go`). `SeedPins[13]` is set anew, and its comment gains three lines.
- **Explain and problems: no change.** Both render a diagnosis from the seed's declaration (`internal/view/explain.go`, `internal/cli/explain.go`), so R0119 prints as any diagnosis does. `internal/controllers/explain.go` was not touched.
- **Group D** is in `scripts/release-13.d/removed.sh`, new, and runs alone. It does not create the driver `scripts/release-13.sh`. The driver's line for group D is for the supervisor at the merge.

### Differences from the plan, and why

- **The last ready generation comes from the instance's history, not from outcomes.** Decision 18 reads it "from its outcomes and its placements". S0 found that a read of `outcome` by `controller:diagnoses` is a cycle (P0801). The fewest new reads that find it are one field, `instance.last_end`. The controller already read the rest: the instance's generations and states, the workload's history of `calls`, its own diagnoses and the running clock. The cost is clause 3, a stand-in, and what it misses is listed below.
- **R0119 opens only in place of a candidate R0102, R0104 or R0105.** It never opens with `failing` "not ready". Decision 18 also opens it on a workload that "is not ready" with no such code. In this build, a workload that is not ready and has no such code has evidence that is not yet judged: it is still starting, within `ready_within`, or unknown. R0119 there would race R0105. So the words "not ready" are never written.
- **The ready end does not check that the generation started after the removal.** Decision 18 says "ready once a generation started since the removal has stayed ready". R0119 can stand in for R0105 on a generation placed before the removal, one that was ready and then stopped answering. If that generation is ready again, the plan's rule would keep R0119 open on a ready workload. Here it ends `ready` after the settle time.
- **The lifted end does not wait for the bucket.** The plan does not say. It is a person's change, as R0113's lift is.

### Shortcuts

- **The instance's history and the workload's are read whole.** This happens at each invocation for a workload that fails with R0102, R0104 or R0105, or that has R0119 open. A workload that fails in a loop has a generation for each start, so its history grows with each failure. Not measured.
- **The settle wait before the ready end is a report wait,** not a declared due time (`Due`), as `controller:outcomes`' own settle wait is.
- **`apply --wait` treats R0119 as a failure, not as something a later start may mend.** Its list of mendable codes (`internal/cli/applywait.go`, `mendable`) names only R0102. A wait on a changeset whose start fails with R0119 ends at once, where with R0102 it waits. That file is not this slice's; it is named for the supervisor.

### Pins

- Release 13's seed: `sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`. S0's pin was `sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0`, and no install took it.
- Node protocol 17's schema: `sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`, unmoved.
- Release 12's seed, `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`, and the pins of protocols 10 to 16 are unmoved. Step 1 of `release-13-shapes.sh` checks them.

`nextgen debug seed --check` prints `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`, and `nextgen debug protocol --check` prints `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`.

### Results

`bash scripts/release-13.d/removed.sh`, on a laptop with one fake node and `NEXTGEN` unset, at time scale 10, in 24 s:

```text
PASS D.1 a changeset removes app's call to db and app's next start fails: R0119 opens in place of R0102, naming db, the changeset, who wrote it and when, and what is failing; problems exits 5 and explain prints it
PASS D.2 the call removed and app left running and ready: nothing opens; app then started again and failing: R0119 opens, naming that changeset
PASS D.3 the call declared again: R0119 ends lifted, and what the node reports next opens, or does not, by the rules of before
PASS D.4 a later changeset to app converges with the call still removed: R0119 ends ready, and does not open for that removal when app fails again
PASS D.5 a workload that fails with no call removed since it last converged, and one whose removed callee was deleted: R0102 as before, and no R0119
PASS status reads undeclared_reads 0
PASS release 13 removed calls: groups D
```

D.1's line from `problems`:

```text
R0119 workload d1-app, open since 2026-12-13T17:51:27.500Z: d1-app is failing (R0102: d1-app exits on start: code 1 after 0.1 s, before it was ever ready), and changeset 01a27087-f24f-799d-98e5-9721d05dc98c, written by owner at 2026-12-13T17:51:27.311Z, removed its declared call to d1-db; no generation of d1-app started since then has been ready; help: if d1-app needs d1-db, declare the call again: add d1-db to its calls and apply; nextgen diff shows what changeset 01a27087-f24f-799d-98e5-9721d05dc98c changed. If it does not need it, the removal is not the cause: nextgen explain workload d1-app and nextgen logs show the failure itself
```

What each step checks, beyond its words:

- **D.1:** the changeset is the one `apply` printed. The time lies within the seconds of the apply. No decision opened R0102 first. `problems` prints one line and exits 5. `explain` prints the diagnosis line, open.
- **D.2:** `controller:diagnoses` made no decision on the app while it was ready, over 3 s after its outcome converged. R0119 names the changeset that removed the call, not the later one that broke the start.
- **D.3:** the end reason is `lifted`. The decision says "its call to d1-db, removed by changeset C, is declared again; R0119 ends". The next decision opens R0102.
- **D.4:** the end reason is `ready`. With the call still removed, the process then exits after ready (`fake exit`): R0104 opens, through clause 1 or 2. A changeset then makes the start fail: R0102 opens and stays for 2 s, through clause 2 or 3. No decision from the ready end on names R0119.
- **D.5:**
  - d4-app: its call was removed, a changeset to its env converged, and 1.5 s later a changeset made its start fail. R0102 opened, through clause 3.
  - d5-app: its call was removed, d5-db was deleted, and then its start failed. R0102 opened.
  - d2-app: R0119 was open from D.2 when d2-db was deleted. R0119 ended `lifted` ("workload d2-db (ID), whose call changeset C removed, is gone"), and R0102 opened.

**The break,** as the plan gives it. The test `e.cur.Index.Compare(ready) <= 0` in `removedCall` was made to fall through, so every standing removal counts. Group D then failed in D.4, at the exit after ready:

```text
FAIL in step "D.4 d3-app: the call removed with OK dropped; then OK set again with the call still removed": the decision on d3-app's exit after ready lacks "d3-app: opens error[R0104]": 1.61 controller:diagnoses workload d3-app: d3-app: opens error[R0119] d3-app is failing (R0104: d3-app exited with code 1 after it had been ready for 1.7 s), and changeset 01a2708a-40e7-7ebe-a2c8-a9c1c678c716, written by owner at 2026-12-13T17:53:58.503Z, removed its declared call to d3-db; no generation of d3-app started since then has been ready [insert diagnosis d3-app/0 R0119 open]
```

D.1 to D.3 passed first. The line R0119 wrote under the break is false: its own words say no generation since was ready, and one was ready for 1.7 s. The file was put back, and `diagnoses.go` read as before by checksum.

**A second break, of clause 3.** Clause 3 was made never to count a generation. D.1 to D.4 passed, and D.5 failed at d4-app: "opens error[R0119] d4-app is failing (R0102: ...)". So D.5's first case rests on clause 3, the stand-in for the outcome. The file was put back and checked by checksum.

Also run on this tree, under the lock, each with `NEXTGEN` unset:

- `scripts/release-13-shapes.sh`, with release 12 built by the script from `9b2f223`: its seven PASS lines and `PASS all steps`. The raise's plan now has one more line under `controller diagnoses`: `reads: + instance [last_end] by field:workload`, so `debug release-plan` printed 16 lines, where S0's printed 15.
- `scripts/carry-forward.sh --from a8bf889 --expect carried`: `PASS carry-forward: CARRIED, release 13 on a store of release 12, in 20 s`, after its 24 checks.
- `scripts/one-application.sh X`: `PASS one application: groups X`.
- `scripts/controllers.sh`: `PASS`.
- `scripts/stage2.sh`: `PASS`.
- `scripts/first-apply.sh`: `first-apply.sh: 8.1 to 8.8 passed`.
- `go test ./internal/controllers/ ./internal/kinds/`: `ok` for `controllers`; `kinds` has no test files. `go vet` on both was clean.
- `gofmt -l cmd internal` printed nothing.
- `scripts/precheck.sh scripts/release-13.d/removed.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `removed` passed; `PRECHECK PASS (logs removed)`.

**Not run here:**
- a real node, and any script not named above;
- a workload with many generations or a long history of `calls`;
- a store of three members;
- explain's view of R0119 while it waits out the settle time;
- R0119 in place of R0105;
- a removal and a failure in the same changeset as a callee's deletion;
- two removals in one changeset.

Breaks of D.1, D.2, D.3 and D.5's lift were not made, nor breaks of clause 1 or 2.

### What R0119 cannot see, said plainly

In the plan's words:

- an application that stays ready while its requests fail: its port still answers, so nothing opens until it is started again and fails (D.2);
- a call that was never declared: there is no changeset to name;
- a lookup or a packet: nothing on the node is read, so it does not know that the instance tried to reach the other workload;
- a callee deleted and declared again under its name: it is a new object, and the removed call named the old one;
- a call removed from another workload on the way.

It says what changed since the workload last converged. It does not say that this is why the workload fails, and it can name a removal that is not the cause.

What the missing outcome read costs, from this build's way of finding the last ready generation:

- **Clause 3 can be wrong both ways.**
  - A generation that was ready, and that a new revision replaced sooner than its `ready_within` and the settle time, is not counted ready. A removal before it still counts: R0119 where the plan has R0102.
  - A generation that ran that long and was never ready, with no diagnosis open when it was replaced, is counted ready. Its reports may have been unknown, or its pull slow. A removal before it no longer counts: R0102 where the plan has R0119.
  - Clause 3 reads the workload's `ready_within` as it is now, not as it was.
- **A loss records no readiness.** An execution lost from a full inventory, or lost with its node's reboot, records `last_end` without `ever_ready`. So that generation is not counted ready.
- **A deleted callee does not invoke the caller.** R0119 for a deleted callee ends `lifted` at the caller's next invocation. For a workload that fails in a loop, that is its next start or end, after its restart backoff (D.5).
- **Two ends alike read as one.** A recorded end is told from the one before by comparing the two `last_end` maps. If two generations in a row end with maps equal in every field, node, session and run time included, they read as one end.

### Limits

- Laptop and one fake node only, each script run once. No real agent reported the executions, so `ever_ready` and `max_ready_for_ms` come from the fake node's clock at time scale 10.
- `ready_within` is not scaled, and the settle time is. Group D declares `ready_within` 1 s, so clause 3 needs 2 s of running in the script. A workload left at the default, 10 s, needs its generation to run for 20 s at real timing before clause 3 counts it.
- A removal and the generation it is compared with are ordered by index in one store. Their order across a store's members was not looked at, since one member writes both.

### Decisions, each new: for the owner to overturn

1. **The last ready generation is read from the instance's history and its recorded ends, with one new read, `instance.last_end`** (design). The alternatives are: `controller:outcomes` stops reading diagnosis, so this controller may read outcomes; the order rule allows the one cycle; or readiness by generation is stored, as the plan's note for the rewrite asks.
2. **A generation replaced by a revision while it ran counts as ready when it ran for `ready_within` and the settle time with no diagnosis open** (code). It is the stand-in for the outcome its changeset converged.
3. **R0119 stands in only for a candidate R0102, R0104 or R0105, and "not ready" is never written** (code).
4. **R0119 ends `ready` once the current generation has been ready for the settle time, whichever generation it is** (code).
5. **R0119 ends `lifted` whatever the bucket holds, and spends one** (code), as R0113's lift does.
6. **The removal named is the newest one since the last ready generation that stands.** Two names removed by one revision go by the order of the previous revision's `calls` (code).
7. **`at` is the commit time in UTC, as `store.FormatTime` writes it, and `by` is the writer's name, as the hold's `by` is** (code).
8. **A different candidate code replaces an open R0119** (code), as it replaces any code.
9. **R0119's lift and ready end are checked before the ready path of before, and the settle wait keeps it open on a ready workload** (code). An outcome and R0119's end then agree on what counts as ready.

### Sentences for the ADRs and CONTEXT.md

- ADR 0017: "R0119 opens on a workload that fails with R0102, R0104 or R0105, in place of that code, when three things hold: a changeset removed a declared call after the start of the workload's last ready generation, the call is still removed, and the workload it named still exists. It names the other workload, the changeset, its writer and its time, and keeps the code and first line it stands for. It ends `lifted` when the call is declared again or the other workload is gone, `ready` once a generation has stayed ready for the settle time, and `retired` with the workload. It is read from the store alone, and it says what changed, not why the workload fails."
- ADR 0017, first build: "`controller:diagnoses` finds the last ready generation from its instance's history and recorded ends, not from outcomes, since `controller:outcomes` reads diagnoses. A generation replaced by a new revision records no end, and counts as ready when it ran for its `ready_within` and the settle time with no diagnosis open."
- CONTEXT.md: nothing new.

### Invariants

- R0119 opens only on a workload whose start or run failed with R0102, R0104 or R0105. It opens only for a removal after the start of the newest generation the store shows ready.
- No other tenant's workload is named, since the other workload is looked up in the caller's tenant.
- Nothing on the node is read, and no instance gains a path.
- Release 12's seed pin and the protocol pins do not move. A release 12 store is still carried forward in one finalize entry.

### The feature-table sentence

Release 13 diagnoses a removed call from the store alone. A workload that fails after a changeset removed one of its declared calls, since its last ready generation, gets R0119, which names the other workload, the changeset, who wrote it and when, and what is failing.

### For the rewrite

- The plan's note holds: "what changed since this last worked" should be one read of the store, and readiness by generation should be in it. This build walks two histories and keeps a stand-in for the generation an outcome converged, because the controller that knows convergence may not be read.
- A revision restart writes no end, so the store forgets whether the generation it replaced was ever ready. Record every generation's end, whatever ends it.
- A diagnosis that stands in for another should keep the other's code as a fact, as `failing` does, so `problems` still says what the node saw.

## Build log: T1

A backup set, the control plane's half, built on `9ca9946` (documents only; its parent `73b65ac` is S0). On this computer with fake nodes; no machine. The seed and protocol 17 are S0's and did not move.

### What was built

- **The set** (`internal/view/backupset.go`, new). `SetsOf` and `SetGroups` join each workload to the volumes it mounts and to the workloads it calls, in either direction, through any number of workloads, within one tenant (decision 1). One function, used by admission's plan, the controller, the session's orders and `view volume`. `FindBackupSet` gives a volume's set: its members, each with the workloads that mount it and whether each is held, and every workload the set joins. `FindSetPart` gives the set's part on one node: the members that may be backed up now, the lead, the lead's run in flight, and what that run backs up. A member may be backed up now when it is fixed on the node, the node reports it made, a workload that mounts it is not held, it is not being made from a backup, and R0308 does not hold its runs. The lead is the ready member with the smallest identity whose record names a run, or with none, the ready member with the smallest identity. A run's members are the lead and each ready member with no run of its own.
- **The orders** (`internal/view/backups.go`). `BackupOrderRef` gains `Set` and `Member`. After the orders are found, `setOrders` gives the lead's order the set identifier, which is the lead's run, and adds an order for every other member of the run with the same run and set (decision 6).
- **The session** (`internal/session/backups.go`, two guards; `internal/session/session.go`, one accessor). A member's order is not made below protocol 17, and `set` is sent only at 17 and above (decision 8). `Registry.Protocol(node)` reads a node's negotiated protocol under the registry's lock, with no store read.
- **`controller:backups`** (`internal/controllers/backups.go`). On a node at 17 or above (read through `node.session`, which S0 declared), a volume whose set has more than one member:
  - runs at the shortest period among the members (decision 5);
  - as the lead, orders one run for the part, on condition that no workload the set joins changed since the read; its reason is `orders set run R on node N, of volumes A, B`;
  - as the lead, keeps its run until it has its own result and every member the node reported has taken its own, or one period passes;
  - as a member, orders nothing and takes its own result from the lead's run, once, with the lead's order time;
  - writes `newest_set` from the node's report, and a failed run of a set as `set run R: LINE`, which also marks it taken.

  A volume that may not be backed up now, one with a run of its own in flight, and every volume on a node below 17 is decided alone, by release 12's code. The place where slice N's ask would make a run owed is marked in step 2's comment.
- **Reports by run and volume** (`internal/evidence/backups.go`; `internal/fakenode/restore.go`, one line). A set's members share one run, so a node's report is kept by the run and the volume.
- **The fake node** (`internal/fakenode/backups.go`). Orders in one Assign with the same run and a set are one run at one instant, and each member's report carries the set and that time. A run alone is answered at its own instant, so two runs alone in one Assign have two times. The first Assign that names a run fixes the volumes it backs up. `DIR/backup-script` takes a line `volume NAME ANSWER` for one volume. Each set run is written once to `DIR/sets`.
- **The plan's lines** (`internal/admission/backups.go`; `internal/admission/evaluate.go`, one condition so a changeset of workloads alone reaches them). Under each volume: `backed up together with B, as one set: ...` and, for a member with a longer period, `runs at the set's period, every P, which is N's: its own, every Q, is longer, so it is backed up more often than it says`. Under each workload written: `volumes A and B are no longer backed up together: ... so they are backed up as A alone and B alone, each part at its own instant`, or `volumes A and B are now backed up together, as one set: ...`. The record reader gains `newest_set`.
- **`view volume`** (`internal/api/backups.go`, `internal/cli/backups.go`, one block). A volume in a set prints `set       backed up together with the volumes of its set: A, B`. When the set spans nodes, it adds `the set spans nodes X and Y: each node's part is backed up at its own instant, not one` (decision 4).
- **Scripts.** `scripts/release-13.sh` is the driver, in the form of `one-application.sh`, with a commented line where Tn, L, N and D add their rows. Group T is `scripts/release-13.d/set.sh`.

### Lines outside the holds

Each was made with the supervisor's leave, in a file no other open slice holds, with as few lines as possible:

- `internal/session/session.go`: `Registry.Protocol(node)`, five lines with its comment, after `EnforcesSignIn`.
- `internal/session/backups.go`: in `backupOrder`, a member's order is not made below 17 (three lines at the top), and `set` is sent from 17 (three lines after the order is made).
- `internal/admission/evaluate.go`: one condition, so a changeset of workloads alone reaches the plan's backup lines.
- `internal/cli/backups.go`: the one block in `PrintVolume` (the `set` line and the spans-nodes sentence), and two imports.
- `internal/fakenode/restore.go`: one line, a restore's run kept by run and volume.
- `scripts/one-application.d/fake.sh`, R.4: the check that no backup is ordered between the hold and the lift also matches `orders set run`. The first backup after the lift may be a set's run that names the volume, and then the volume made again must take that run's result. A backup of the copy set aside may be neither kind of order. The check is as strict as before.

`internal/fakenode/shapes10.go`'s `noteOrders` notes each run once in `DIR/orders`, so a set's second member gets no line there. It was left unchanged, and group T reads `DIR/sets`.

### Differences from the plan, and why

- **The lead is the smallest identity among the ready members whose record names a run,** and only with none, the smallest ready member. Decision 6 says the smallest identity that may be backed up now. If a member with a smaller identity became ready while a run was in flight, the lead would change mid-run, and the old lead's run would be taken by nobody.
- **The order's condition covers every workload the set joins,** not only those that mount a member. A call dropped by a workload that mounts nothing would also split the set, so it refuses the order too.
- **The orders are found in `internal/view/backups.go`,** where `BackupOrders` already is, not in `read.go`.
- **The fake node writes no tag at a fake target.** "The tag for every member" is the `set` in each member's report. `restore.go`'s fake target records no tag. `backup list` reads tags, and that is slice L.
- **T.6 checks the records and `DIR/sets`, not the frames.** No step compares a session at 16 byte for byte with release 12's. S0's step 5 compares one scenario's frames.

### Shortcuts

- **A set is derived again in four places** from one function: the plan, the controller, the session's orders and `view volume`. Nothing stores a set.
- **The node's protocol is read from the session registry, in memory,** and observed, not read from the store.
- **The plan's lines do not know the node's protocol.** A plan says two volumes are backed up together on a node held to 16, which backs them up alone.

### Pins

No seed or protocol change. At the end, `nextgen debug seed --check` and `nextgen debug protocol --check` print ok. The pins are S0's:

- release 13's seed `sha256:2eee7aca4033e3c55d7308133313da23cfa6a92add8ed669fe2cafdd65329ec0`;
- protocol 17 `sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`.

### Results

Each run was on this computer, under the lock `laptop-timed`, with `NEXTGEN` unset.

`scripts/release-13.sh T`, the last run, ending `PASS release 13: groups T`. The steps run in this order: M, T.1, T.2, T.4, T.5, T.8, T.6, T.7, T.3. T.3 is last because it needs the server without the test period.

```text
PASS T.1 two volumes whose workloads are joined by a call: one decision orders one run; the node is sent both orders with one set identifier; both records name that set and one time; the plan of the declaration said they are backed up together (set 92bac0e1, taken 2026-12-13T18:04:32.841381Z; one decision orders it, two take it; the plan under each volume: "backed up together with ..., as one set")
PASS T.2 a volume whose workload no call joins is ordered alone at its own period, and its record names no set (logs: newest_set empty, ordered by "orders run", in no line of fake-a's sets)
PASS T.4 a member whose every mounting workload is held is left out and the rest are still one set; with every member held nothing is ordered; a hold committed after the read refuses the order (cache held: files and db in one set without it; all three held: no order in 7 s; 3 of the set's orders refused at commit for cache's hold, in 10 aimed holds)
PASS T.5 the call removed: its plan says the two volumes are no longer backed up together, and the next runs are two; declared again, they are one (the plan under web: "volumes cache, db and files are no longer backed up together ... as cache and files together and db alone"; then db alone and cache with files; declared again, set 0f00aebe of all three)
PASS T.8 one member's run fails: the others' records name the set, and the failed one counts a failure (files and cache in set 7efdc6fd; db's failures 0 to 1, its line "set run 7efdc6fd: the disk is full")
PASS T.6 a fake node held to 16 is sent each order alone, and no record names a set (files, db and cache each with a new backup alone and newest_set empty; fake-a began no set run at 16)
PASS T.7 members on two fake nodes: each node's part is one set, and view volume says the set spans nodes (fake-a: set aa139913 of pa1 and pa2; fake-b: set a80f6992 of pb1 and pb2; view volume pa1: "the set spans nodes fake-a and fake-b")
PASS T.3 the set runs at the shortest period of its members, and the plan of the member with the longer period says so (the plan under slow: "runs at the set's period, every 1m, which is fast's: its own, every 2m, is longer"; both records due one minute after the set's time)
PASS status reads undeclared_reads 0
```

The first run failed on two faults of the script, both fixed. A count read a fake node's log before the log existed. And T.4 took the index of the last decision line it read, not the greatest, so it counted an order made before the hold. The second run passed, with 1 refusal in 20 aimed holds. T.4 now aims at least ten holds and stops at the first refusal, with forty at most. Then T.3 was moved to the end, after a second restart, so that T.1 is the first step with a set.

**The break:** in `setOrders` (`internal/view/backups.go`), the set identifier was replaced by none, so the lead's order and each member's went with no set. `scripts/release-13.sh T` then failed at T.1, the first step with a set:

```text
FAIL in step "T.1 two volumes whose workloads are joined by a call: one set run": the records of files db in t1 do not name one new set with one time within 60 s: files: set  at 2026-12-13T18:07:05.403768Z failures 0
db: set  at 2026-12-13T18:07:05.40376Z failures 0
```

The node reported two times, 8 µs apart, and no record named a set. The fake node's `sets` file was never written. The break's first run, before T.3 moved, failed at T.3 the same way: two times 11 µs apart and no set. Restored from a copy, with the file's sha256 `28f1e815...05439` the same before the break and after.

The other scripts, each once on this tree:

- `scripts/backup-restore.sh`: `PASS all steps` (L6.6 NOT RUN by the script, as before: it needs a real node and target).
- `scripts/backup-plan.sh`: `PASS all steps`.
- `scripts/one-application.sh X B R`: `PASS one application: groups X B R`, 17 PASS lines and the 7 SKIP lines for machine steps. Its first run failed at R.4, "no backup of db ordered after the lift": the application's two volumes are now one set, and the lead's decision says `orders set run`. R.4 now takes a set's order as well, and checks that the volume made again took that run's result (see "Lines outside the holds").
- `scripts/stage2.sh`: `PASS`.
- `scripts/controllers.sh`: `PASS`.
- `scripts/release-13-shapes.sh`: `PASS all steps`, its seven PASS lines. Step 5 still finds the frames sent to a fake node at 16 the same, byte for byte, as release 12's.
- `go test` of the changed packages: `ok internal/controllers`. The others have no tests.
- `nextgen debug seed --check`: `ok sha256:2eee7aca...29ec0`. `nextgen debug protocol --check`: `ok sha256:4c1663d1...0c833`.
- `gofmt -l cmd internal` prints nothing.
- `scripts/precheck.sh scripts/release-13.sh`: build, vet, the import rule, `stage1.sh` twice and the driver each passed, and it ended `PRECHECK PASS (logs removed)`.

### The measurement

Measured once with `scripts/release-13.d/set.sh`'s step M, on the server without the test period. The setup was ten volumes in three tenants (four, three and three), each set mounted by one workload, and every first backup taken. The figure is `status`'s `invoked_backups`, read once it held still for 3 s.

- **One workload's `env` changed** (no field `controller:backups` reads): **0 invocations.**
- **The same workload's `calls` changed** (a field it reads by the path `all`): **11 invocations,** one for each of the ten volumes and one for the target.

So each change to a field read by `all` costs one invocation for each volume of every tenant, and one for the target. That is linear in the volumes, not a loop, so it was not optimised. By S0's reading, each of its own writes to a `volume_backup`, which `all` also reads, invokes it for every volume too. That was not counted here. Not measured at hundreds of volumes.

### Limits

- **A member the node never answers counts a failure only when it is invoked after one period while the lead still holds the run.** If the lead's run ends first, since the lead had its own result and the member was never reported, the member counts nothing and is ordered in the next run.
- **A member that becomes ready while a run is in flight is sent an order of that run,** and the fake node never answers it, since the run's volumes were fixed when it began. It waits for the next run, which is ordered at once. The real agent (T2) needs the same rule. T2's agent groups a set's orders by run. This sender gives every member's order the lead's run and the same `set`, and takes reports by run and volume, so the two agree. Whether T2's agent leaves a later order of a run it has already begun unanswered was not checked against its code.
- **The session can end or renegotiate between the decision and the send.** Not verified. By reading: a set run decided at 17 and sent at 16 goes out as the lead's order alone, with no set. The lead then takes it alone, and the members are decided alone at 16. A run decided alone at 16 and sent at 17 is given the set by `setOrders`, which reads the store and not the protocol. Then each member takes its result from it at 17.
- **The set's period applies only on a node at 17 or above.** On a node at 16, each member keeps its own.
- **The path `all`, measured once,** with the figure above. Not measured at hundreds of volumes.
- Group T passed twice and was broken once on this computer. The aimed holds of T.4 depend on timing, and a run that misses every aim fails and says so. Only the main claim was broken, at T.1. T.2 to T.8 were not each broken.

### Decisions, each new: for the owner to overturn

1. **A controller's choice rests on a session fact held in memory and observed,** not on a declared read of the store (design). Whether a node is at 17 decides whether a volume leads, follows or is decided alone, and the set's period. The supervisor's choice for this slice. The alternative is a node record that the session writes and the controller declares.
2. **The lead keeps its run until each reported member has taken its result** or one period passes (code).
3. **The lead is the smallest ready identity whose record names a run,** else the smallest ready identity (code).
4. **The order's condition is every workload the set joins** (code).
5. **A failed member's `last_error` begins `set run R: `,** and that prefix marks its result taken (code).
6. **A member's order is not made below protocol 17,** and the lead's goes alone there (code).
7. **The first Assign that names a run fixes its volumes** on the fake node (code). T2's agent must do the same, or a late member is backed up at a second instant under the same set.
8. **Reports are kept by run and volume** (code).
9. **The plan's lines describe sets as declared,** whatever the node's protocol (design).
10. **`view volume` names every member and the nodes they are fixed on,** by name (code).
11. **Runs alone in one Assign on the fake node have strictly increasing times** (code), so the break shows two times.

### Sentences for the ADRs and CONTEXT.md

- ADR 0006: "The volumes of one tenant whose workloads are joined by declared calls, in either direction, through any number of workloads, are one backup set. On a node at protocol 17 or above, the set's part on that node is backed up by one run at one instant, at the shortest period among its members. One member, the lead, orders it; each other member takes its own result from the lead's run. A member whose every mounting workload is held is left out. A set on two nodes is backed up in parts, one instant each."
- ADR 0028: "From protocol 17 a backup set's members are sent in one assignment set, each order with the lead's run as `set`. A node below 17 is sent each order alone."
- CONTEXT.md, **Backup set**: "The volumes of one tenant whose workloads are joined by declared calls. Backed up at one instant on each node. Avoid: consistency group, snapshot group."

### Invariants

- Every record taken from one set run names the same set and the same time.
- A node below protocol 17 is sent no member's order and no set.
- No set order commits after a hold is set on a member's workload (D0101, shown by T.4). By the same condition, no order commits after any other change to a workload the set joins, such as a call dropped. That was not run.

### The feature-table sentence

Release 13 backs up the volumes of an application whose workloads are joined by declared calls as one set: one run on their node at one instant, at the shortest period among them, with every record naming the set and one time. A plan says which volumes are backed up together and when a removed call splits them, and `view volume` says when a set spans nodes. Shown on fake nodes.

### For the rewrite

- A set should be an object with one step record, one order and one report. Here it is derived in four places from one function. A lead stands in for it, because a decision writes only its target's records.
- A fact a controller decides by belongs in the store, read and declared. The node's protocol is read from memory here, so the decision and the send can disagree when a session renegotiates in between.
- A node must fix a run's members when it begins. Otherwise an order added later is backed up at a second instant under the same set.

### Lists as not built

A real node. A set across nodes at one instant.

## Build log: L

Backups listed and restored as a set, built on `abd0b55` (T1). On this computer with fake nodes, the fake target and a stand-in restic; no machine. No seed or protocol change.

### What was built

- **The fake target records the tags** (`internal/fakenode/restore.go`). Each backup at the fake target now carries the tags the real agent gives restic (`RunSet` and `Run` in `internal/agent/agent/backup.go`): `store=STORE` (`none` when empty), `key=KEYID`, `volume=NAME`, and `set=SET` for a set's run. A set's members already shared one time (`internal/fakenode/backups.go`, T1), so a set's backups carry one `taken_at`. The field is added after `key_id`, so a script that reads `id` and `taken_at` by position reads them as before.
- **`backup list` by set** (`internal/cli/backuptarget.go`). Without `--volume`, after the one line for the store's own repository and one for each volume, it prints the tenant's backups by backup set, newest first: `  set SET, taken TIME: db ID, files ID` for each set tag, and `  alone, taken TIME: logs ID` for each backup with no set tag. Members of one tag whose times differ are printed `taken T1 to T2, NOT one instant`. It shows the newest 24 lines; `--all` shows every one. With `--volume`, each backup's line gains `  in set SET` when it has a tag.
- **The mark.** A backup the target holds and the store did not record, that is one no `volume_backup` record of a volume of that name names over its history, is marked `(not recorded by this store: volume restore cannot choose it)`. A backup the store recorded in another set than its tag says, or alone, is marked `(this store records it in set S)` or `(this store records it as taken alone)`.
- **`volume restore` takes a whole set or says it does not** (`internal/cli/volumerestore.go`, decision 9).
  - **For a time and more than one volume,** it takes the newest set that the store recorded (`newest_set`) holding a backup of every volume named at or before the time. The plan says `one instant: every volume comes back from backup set S, taken T (gap between the volumes' backups: 0s)`. A volume whose newest backup at or before the time is newer than the set's is named: `a newer backup of V, ID, taken T, is not of one instant with the other volumes' backups, and is not taken`.
  - **With no such set,** each volume takes its own newest, as before, and the plan says `NOT one instant: no backup set this store recorded holds a backup of each of A, B at or before the time, so each comes back from its own newest backup: A taken T1, B taken T2; gap between the volumes' backups: D, from T1 to T2`.
  - **`--from ID` with more than one volume** takes the set that backup is in. A backup taken alone, or a set that holds no recorded backup of a volume named, is refused in words.
  - **Naming part of a backup set,** as it is declared now (`view volume`'s set), is refused before anything is written, with the others' names: `volume db is backed up in one backup set with files, so restored alone it would come back from another instant than files, which stays as it is now: name every volume of the set (...), or give --only to restore db alone`. With `--only`, the plan says `--only: db restored alone; files, of the same backup set, stays as it is now, so the two will be from different instants`. When the set's members are fixed on more than one node, the plan says each node's part was backed up at its own instant. The check is made only on a first run: a run that resumes an earlier one does not ask again.
- **Group L** (`scripts/release-13.d/listed.sh`, new; one row `L:listed.sh` in `scripts/release-13.sh`'s table). One server with a backup every 3 s, one fake node at protocol 17, the fake target, and an install's folder of its own for `backup list` with a stand-in restic that lists the fake target's backups of the repository it is handed. Tenant `l` has volumes db, files and logs, and workloads pg (db), app (files) and lone (logs). The steps:
  - app calls nothing at first, so db and files are backed up alone, and T0 is a time then;
  - app then calls pg, and db and files are backed up as one set;
  - pg is held, so files is backed up alone after that set, at TA, and db's record stops at the last set S1;
  - during the hold, a backup of db that no record names is written to the fake target, as a run that ended after a hold, or a backup by hand, leaves one;
  - pg is lifted, and the sets go on.

### Lines outside the holds

- `scripts/one-application.d/fake.sh`, line 976 (R.11): `volume restore files --tenant home --from "$T11" --plan` gains `--only`. The application's two volumes are one backup set since T1, so naming files alone is now refused by design. R.11 checks the plan's lines for a volume named alone, and they are unchanged. L.5 needs `one-application.sh R` to pass, so the line was made without asking.

Named and not edited, since each names one volume of the application's set and is refused the same way without `--only`: `scripts/one-application.d/fake.sh` line 741 (R.7, which runs on a machine and restores `$DBV` alone with `--from ID`), and `verify/attack/rcheck2/count.sh` line 25 and line 29, and `verify/attack/rcheck2/two.sh` line 29 (verify files are not mine to edit). Each needs `--only` where its volume is in a set.

R.4 and R.6 needed no change: every backup of the application's two volumes is a set's run, so the set at or before a time is each volume's newest, as before.

### Differences from the plan, and why

- **The set a restore checks is the set as declared now** (`view volume`), not the set the backups were taken in. A restore puts the present volumes back. Naming one of two volumes whose workloads call each other now is the case that splits an application. Two volumes that were one set when backed up and are not now are not refused; their set is still taken for a time when both are named.
- **`backup list` keeps its lines of before** and adds the lines by set after them, with marks inline in `--volume` mode. B.3f of `one-application.sh` reads the first line and the first two words of each later line, and these are unchanged.
- **`--all`** was added so a tenant with many backups does not print hundreds of lines by set. The plan does not name it.

### Shortcuts

- **The stand-in restic reads the fake target's file** for the repository it is handed. No real restic or REST server was read, so the tags the real agent writes are taken from `internal/agent/agent/backup.go` by reading.
- **The list reads the store's records over every revision** of each `volume_backup` (`History`), once per volume name. A tenant with a long history pays one read of each record's history per `backup list`.

### Pins

No seed or protocol change. At the end, `nextgen debug seed --check` printed `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f` and `nextgen debug protocol --check` printed `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`. Release 12's seed pin did not move.

### Results

Each run was on this computer, under the lock `laptop-timed` held as r13l-build, with `NEXTGEN` unset. Group L passed alone, in the run of L and T, and inside the precheck. The PASS lines, from the run of `scripts/release-13.sh L T`:

- `PASS L.1 backup list prints one line for each set, with its time and each volume's identifier, and marks a backup this store did not record`. There were 2 lines by set. Set ac531231 held db a7ebd766 and files a5d5b26e, taken 2026-12-13T19:33:06.839071Z. Files' backup alone, 2db517f1, had a line of its own. Db's eeeeeeee was written to the target and never recorded. It was marked, and `volume restore --from` it was refused: "this store recorded no backup".
- `PASS L.2 volume restore --plan for both volumes and a time names one set and one time, and says one instant`. The restore was to 2026-12-13T19:33:09.855767Z, which is after files' newer backup alone. It took set ac531231, at 2026-12-13T19:33:06.839071Z, and named files' 2db517f1 without taking it. With `--from` db's a7ebd766, it took the same set and files a5d5b26e.
- `PASS L.3 naming one of the two is refused with the other's name and nothing is written; with --only the plan says the two will be from different instants`. It exited 2, wrote no changeset and held nothing, and both volumes stayed as they were.
- `PASS L.4 with no backup of both at one instant at or before the time, the plan says NOT one instant, with each time and the gap`. The restore was to 2026-12-13T19:33:04.873104Z, before app called pg. It took db at 2026-12-13T19:33:03.823367Z and files at 2026-12-13T19:33:03.848613Z, a gap of 25ms.
- `PASS L.5 the restore: both volumes are made from the set chosen, and R.4 and R.6 of one-application.sh pass as before`. On the fake node, db was made from a7ebd766 and files from a5d5b26e, both of set ac531231. `scripts/one-application.sh R` printed PASS R.4 and PASS R.6.

The other runs, each with its last line:

- `scripts/release-13.sh L T`: `PASS release 13: groups L T`. T.1 to T.8 and group T passed as before.
- `scripts/one-application.sh X B R`: `PASS one application: groups X B R`. B.1 to B.4, R.2, R.3 and R.7 skip, since they need machines.
- `scripts/backup-restore.sh`: `PASS all steps`.
- `scripts/backup-plan.sh`: `PASS all steps`.
- `scripts/stage2.sh`: `PASS`.
- `scripts/precheck.sh scripts/release-13.sh`: `PRECHECK PASS (logs removed)`. Stage 1 took 57 s, stage 1 through a symbolic link 58 s, and every group of release 13 189 s, with Tn skipped since it needs a machine.
- `go vet ./cmd/... ./internal/...` is clean, and `gofmt -l cmd internal` prints nothing. `go test ./internal/cli/ ./internal/fakenode/` runs, but neither package has test files.

**The break.** The call to `oneInstant` was taken out of `choose`, so sets are ignored when backups are chosen. L.1 passed and L.2 failed: `output lacks "  volume files: backup d097cd1d..., taken 2026-12-13T19:31:09.784297Z;"`. The plan took files' newer backup alone, taken 3.015 s after the set. It said `NOT one instant` where one set held both volumes. The code was restored from a copy, and its checksum matched the one taken before the break: `557ad8a9a68b0faec0b32f60d11e75cb4838fafd3898c33be520d9d38a535a7e`. Only the main claim was broken. The refusal of part of a set, the mark and `--from ID` were not broken.

### Limits

- Fake nodes, the fake target and a stand-in restic only. No real target was read, and the real agent's tags are not checked against what `backup list` groups.
- One set of two volumes on one node. A set across nodes, which `volume restore` would say spans nodes, was not run.
- A backup the target holds and the store did not record was made by writing it into the fake target's file, not by a run that ended after a hold.
- `backup list` was read with the store reachable. With the store down, it fails, since it reads the volumes from the cluster, as before.

### Decisions, each new: for the owner to overturn

1. **The store's record is what a restore chooses by; the target's tags group the list** (design). When they disagree, `volume restore` trusts `newest_set` and the backups the records name, and `backup list` groups by the target's tag and marks the backup. A backup the target holds and the store did not record cannot be chosen, by time or by identifier. The other way: a restore that reads the target's tags would bring back a backup the store never saw, from a run the store may have refused to count, such as one that ended after a hold.
2. **The set a restore insists on is the set as declared now** (design), read from `view volume`. Naming part of it is refused unless `--only`.
3. **The check of a whole set is made only on a first run** (code). A run that resumes an earlier restore has taken the volumes out of their mounts, and asking again would refuse the run that finishes it.
4. **For a time, the newest set holding every volume named wins over each volume's newest** (design), and the newer backup alone is named in the plan and not taken.
5. **`--from ID` names one backup and, with more than one volume, the set it is in** (design). A backup taken alone with more than one volume named is refused, not widened to each volume's newest.
6. **`backup list` shows the newest 24 lines by set** unless `--all` (code).
7. **A backup recorded in another set than its tag says is marked,** with the store's set (code). This was not seen in a run.

### Sentences for the ADRs and CONTEXT.md

- ADR 0006: "A restore of the volumes of a backup set, to a time, takes the newest set at or before it that holds a backup of each, so they come back from one instant. When no set holds them all, each volume comes back from its own newest backup, and the plan says they are not one instant, with each time and the gap. Naming part of a set, as declared now, is refused with the others' names unless `--only` is given. A restore chooses only among the backups the store recorded; a backup the target holds and the store did not record is listed and marked, and cannot be chosen."

### Invariants

- A restore of every volume of a set to a time, when a set at or before the time holds a backup of each, makes every volume from that one set's backups (L.5).
- A restore never chooses a backup no record names (L.1, by identifier; by time, by construction: candidates come only from the records).
- A refused restore writes nothing (L.1, L.3).

### The feature-table sentence

Release 13 lists a tenant's backups by backup set, marks a backup the store did not record, and restores the volumes of a set from one instant: for a time, the newest set at or before it; with `--from`, the set that backup is in. Naming part of a set is refused unless `--only`, and a plan with no set of all the volumes says NOT one instant, with each time and the gap. Shown on fake nodes and a fake target.

### For the rewrite

- The store and the target each hold a list of backups. Here the store is the record and the target is read to list and to mark. A rewrite should keep one record and check the other against it on a schedule, not only when a person lists.
- A set should be a record a restore can read whole. Here the restore finds it again from each volume's `newest_set` over the records' histories, and the set as declared now from `view volume`: two answers that can differ.
- A restore that names part of something should be refused by the server, at admission, not only by the command. Here a changeset written by hand can still restore one volume of a set.

## Build log: X, the two halves on machines

The early part of slice X: the control plane's half of a backup set (T1) and the node's half (T2) run together for the first time, on real machines. Built on `abd0b55` (slice T1's commit). Scripts only: no code under `internal/` or `cmd/` changed. The machines were two fresh test VMs of the documented kind, made for the run and deleted after it: a node (Ubuntu 24.04, 2 CPUs, 2 GiB, a 20 GiB system disk, an empty 8 GiB data disk, kernel 6.8, LVM, restic 0.16.4 from the archive) and a second machine for the backup target. The two halves agree: on the first run the real control plane ordered one set run and the real agent froze both volumes, with one time and one tag at the target.

### What was built

- **Group X** (`scripts/release-13.d/machines.sh`, new). It runs alone, as `bash scripts/release-13.d/machines.sh [1.1|1.2|t|w|5.1|h]...`, or as group X of the driver. Its machines come from `X_NODE_SSH` and `X_TARGET_SSH`, with `X_SSH_CONFIG`, `X_DISK`, `X_TARGET_NAME` and `X_BUNDLE` optional, read from the environment or `experiments/local.env`. With either machine unset, it prints a `SKIP` line for each of its seven lines, naming both variables, and exits 0. On the laptop it copies the bundle and itself to the node, then runs itself there as root, one phase at a time. Between phases the laptop does what the node cannot: it makes the target and reboots the node. The steps:
  - **setup**, by the pages: `install`, then `install --data /dev/sdb` (getting-started.md step 1, an-application.md section 1); the example copied as `tasks`; its two secrets generated. On a later run on the same machines it puts the bundle's binary and agent unit in place and restarts the server and the agent. That is not install's path, and the script says so.
  - **1.1**: `apply --plan`, then `apply --wait`, of `tasks/tasks.ts` with no period declared. Both volumes' plans show `backup_every (field 5) = 3600000    (default)` and `backup_keep (field 6) = 336    (default)`, and `view volume` reads `every 1h, keep 336`.
  - **1.2**: the target made on the second machine by `backup-target.sh target up`, then `nextgen backup target set` on the node. Both records name one set and one time (`newest_set`, `newest_at`). `view volume` names the set. At the target, read with the offline `nextgen backup list --repo ...` and the install's own credential, root key and authority, both newest backups carry one time and `set=SET`. `backup list` printing one line for the set waits for slice L. The script prints that as a `WAIT` line, followed by today's `backup list` output.
  - **X.t**: for the newest set, the agent's journal line `backup run SET of set SET: 2 volumes frozen for M ms`; both backups at the target with one time and the tag; and exactly one decision of `controller:backups` reading `orders set run SHORT on node node-1, of volumes tasks-db, tasks-files`.
  - **X.w**: `backup_every: "1m"` declared on `tasks-files` (`tasks-x1/app.ts`, made on the node by `sed`), so the set runs every minute. T2's writer, copied from Tn.2, writes a counter to `tasks-db`'s data folder and then to `tasks-files`'s, without pause. The step takes the first set stated after the writer's count was read, fetches both backups with the offline `nextgen backup fetch --repo ... --id ID`, and checks that the first counter equals the second or is one ahead, as Tn.2 does.
  - **5.1**: the node rebooted from the laptop, which waits for a new boot id. Both workloads ready, a write to each mounted volume ending within 10 s, and the next backup one set, with the tag at the target.
  - **X.h**: both workloads held by a changeset (`hold: "recovering"`, `tasks-x1-held`), as `volume restore` holds them. No decision after the hold's index orders a run of either volume, and over 150 s, more than two periods, the target's count and the records' `newest` do not change. The hold is lifted by a changeset that sets `hold: "none"` (`tasks-x1-lift`). Both are ready, and the next backup is one set. A hold left by a failed run is lifted at the step's start.
  - **6.1** is printed as `SKIP`. The script does not take the install, the application or the target away. The machines were made for the run, and were deleted.
  - The plan's 2.x (slice N), 3.x (slice L), 4.x (a later builder) and 5.2 (slice M) are named in a comment where they will go.
- **The driver** (`scripts/release-13.sh`): the row `X:machines.sh` and one header line. The driver passes `X`, and `machines.sh` takes it as every step.

### Differences from the brief and the plan, and why

- **No `nextgen hold` command exists.** The hold is the workload field `hold`, set by a changeset, which is how `volume restore` sets it. X.h declares it in a copy of the example.
- **A hold is lifted only by a put that sets `hold: "none"`.** The first X.h run applied `tasks-x1/tasks.ts`, which leaves `hold` out, and admission refused it as designed (P0523: "This put leaves "hold" out, and its default "none" would lift the hold, so it is refused and nothing is written"). The script now lifts with `tasks-x1-lift`.
- **X.w waits for a set stated after the writer's count was read.** Tn.2's bound "the second counter is above the count when the run was ordered" assumes the script orders the run. At a declared period it does not. The first X.w run took a set whose run began the moment the wait began, so both counters equalled the count read (351 and 351, against a bound of more than 351), and the step failed. The script now passes over a set stated before that read.
- **The plan's line that a member runs at the set's period is not checked in X.w** (see "Found" below). The step checks the line the plan does print, `backed up together with tasks-db, as one set`, and notes the other.
- **The target's tags are read with the offline `nextgen backup list --repo`,** not with restic or `debug backup-set list`. The stand-in's keys are not the install's, and the offline command derives each repository's key from the install's root key, as a person with no cluster would. It prints times to the second. One time to the nanosecond comes from the store's two records.
- **No release 12 bundle was built.** None of the lines given here needs one. The rehearsal is a later builder's.

### Shortcuts

- **The writer runs on the node,** outside every sandbox, as root. It writes `x1-counter` into each volume's `data` folder: Postgres's data folder for `tasks-db`, and Vikunja's files for `tasks-files`. Postgres served on throughout. The file stays in both volumes and in their backups.
- **6.1 is not a check.** The VMs were deleted instead.
- **Steps 1.1 and 1.2 need fresh machines.** A run of `w`, `5.1` or `h` alone needs them run before.

### Pins

No seed or protocol change. `nextgen debug seed --check`: `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`. `nextgen debug protocol --check`: `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`. These are release 13's seed as slice D pinned it and protocol 17's first pin. Release 12's seed pin and protocols 10 to 16 are untouched, since no code changed.

### Results

All on the final script, on two fresh VMs, by `bash scripts/release-13.sh X` (the driver), one run, 49 lines, exit 0, last line `PASS release 13: groups X`:

```text
PASS X 1.1 the application's two volumes read every 1h, keep 336, and the plan said both were defaults
PASS X 1.2 backup target set: the first backup of both volumes is one set (records, view volume and the tags at the target)
WAIT X 1.2 and backup list prints one line for it: waits for slice L; backup list today prints:
PASS X X.t the real control plane ordered it and the real agent froze it: the agent's journal prints the milliseconds frozen for that run (272 ms), both backups at the target carry one time and one set= tag, and the control plane's decision reads "orders set run"
PASS X X.w the writer of Tn.2 across the application's two volumes during a set's run, at backup_every 1m declared on tasks-files: in the two backups the first counter equals the second or is one ahead (7541 and 7540)
PASS X 5.1 the node rebooted: every instance is back, no volume is frozen, and the next backup is one set
PASS X X.h with the application's workloads held no run is ordered and nothing new is at the target; lifted, the next run is one set
SKIP X 6.1 nothing is left on either machine that the script made: ...
```

- **Setup:** `install` took 15.0 s, and `install --data` found the 8 GiB disk empty, reading it whole in 2.7 s. `apply --wait` converged in 42 s.
- **1.2:** both records named one set 13 s after `backup target set`. The time agreed to the nanosecond in the records and to the second at the target.
- **X.t:** 272 ms frozen (freezes 47, snapshots 215, thaws 9). There was one decision, `orders set run 9b2febb3 on node node-1, of volumes tasks-files, tasks-db`. On the first pair of machines the lead was `tasks-db` (290 ms frozen). On the first run neither record names a run, so the lead is whichever the controller met first.
- **X.w:** the set came 46 s after the wait began. The writer stalled 0.00 s, since 243 ms is under its 0.3 s threshold, and the counters were 7541 and 7540. On the first pair of machines, the counters across three runs were 4309 and 4309, then 5132 and 5132, at 245 to 247 ms.
- **5.1:** both workloads were ready 25 s after the server answered. A write to each mounted volume ended at once. The agent printed no thaw line at its start, since nothing was frozen. The next set came 26 s after the check.
- **X.h:** the hold was at index 1.56. In 150 s no decision ordered a run, and the target held 3 and 3 backups before and after. Once lifted, the next set came 16 s later.
- **Before the final script,** on the first pair of machines, 1.1, 1.2 and X.t passed in one run, then 5.1 and X.w, then X.h, each after a fix to the script (see "Differences"). Those fixes changed no check's bound.

**The break.** The freeze was taken out of the node's binary only, in a scratch copy of the tree. In `internal/agent/agent/backup.go`, `volume.Freeze(v.dir, v.dev)` was replaced by a nil error. The binary was built from that copy with bundle.sh's own `go build` line, and put in a copy of the good bundle with its `SHA256SUMS` remade. bundle.sh itself was not used on the copy: it reads the commit from git, and the copy is not a repository. `machines.sh w` on the first pair of machines then printed:

```text
   agent: 2 volumes frozen for 206 ms, and their snapshots taken at one instant (freezes 0 ms, snapshots 206 ms, thaws 0 ms); ...
   the two backups, fetched: tasks-db holds 11103 (written first), tasks-files holds 11111 (written second)
FAIL in step "X.w T2's writer across the application's two volumes, at a period shortened for the test": the second counter 11111 is ahead of the first 11103 by 8: the snapshots are not of one instant
```

With the good bundle, the same step passed at once (5132 and 5132, 237 ms). The tracked files' sha256 were the same before and after: `machines.sh`, `release-13.sh` and `backup.go`. The agent's line still says "frozen" with nothing frozen, because it reports the run's phases, not the filesystem. The counters are the evidence.

### Found, not fixed

- **The plan of a change that shortens a set's period says nothing under the other members.** With `backup_every: "1m"` added to `tasks-files`, the plan printed under `tasks-files` `backed up together with tasks-db, as one set: ...` and `backup_every (field 5): 3600000 -> 60000`. Under `tasks-db`, which is unchanged (`= volume tasks-db ... (unchanged)`), it printed nothing. Yet `tasks-db`'s runs went from every hour to every minute: the X.w run's sets came a minute apart. T1 prints "runs at the set's period, every P, which is N's" only under a volume the changeset writes, and T.3 checks it on the slow member's own plan. Decision 5 says "its plan says so". A person who shortens one member's period is not told that the set's other volumes are now backed up that often too, with the target's growth that follows. Command: `sudo nextgen apply -f tasks-x1/tasks.ts --tenant root/home --plan` on the node. The fix is in `internal/admission/backups.go` (T1's), and is not this slice's.
- **`backup list` prints the store's own as "no backups yet".** In 1.2, with no store backup taken, it printed `the store's own: no backups yet: the target holds no repository for it`. That is as the page says (the store's backup runs at its next hourly run). It is noted only because 1.2 has the list half waiting for L.

### Limits

- Two VMs at a time, one machine size, one network. One whole run of the final script on fresh machines, and runs of single steps on an earlier pair. Each X.w figure comes from one set run.
- The writer is outside the sandboxes, so it shows the node's freeze, not what Postgres itself would see. No database was checked after a set's restore: that is 3.1, with slice L.
- The freeze was under the writer's 0.3 s stall threshold in every run (237 to 290 ms), so the writer logged no stall. The counters are the evidence, not the stalls.
- The X.h wait is 150 s at a period of 1 m. A run withdrawn in flight at the hold was not seen in any run: none was in flight.
- 5.1 checks for a freeze by writing to each mounted volume. It does not check a volume that is not mounted.
- Node protocol 17 on both halves. A node held to 16 meeting this control plane was not run on a machine (T.6 ran it on a fake node).

### Not verified

- A kill of the agent, or a failed member, under the real control plane (Tn.3 to Tn.5 and T.8 each ran with only one half real).
- A set on two nodes on machines.
- The rehearsal and the standing install.
- `backup list` one line per set (L), `backup now` (N), a restore of a set (L), R0119 on a machine.
- The writer inside a sandbox; a set while Postgres is under load.
- The second half of 1.2, waiting for L.
- An independent check: it comes with N and L, on two machines.

### Decisions, each new: for the owner to overturn

1. **The target's tags are read by the offline `backup list --repo`, with the install's own credential, root key and authority** (code). The alternative is restic run by hand with the derived key, which the build has no command to print.
2. **X.w takes the first set stated after the writer's count was read** (code), since the run comes at the period, not on the script's order.
3. **The plan's missing line under an unchanged member is a finding, not a failed step** (code). X.w still passes when the plan says nothing under `tasks-db`.
4. **6.1 is a SKIP line, and the machines are deleted by the person** (code). The script never removes the install or the target.
5. **A later run on the same machines puts the bundle's binary and agent unit in place and restarts the server and the agent** (code), as node.sh does for the agent. That is how the break's bundle was tried on the same application.
7. **The break's bundle is the good bundle with its binary replaced** (code), built from a scratch copy by bundle.sh's own build line. bundle.sh exits 128 with no word in a folder that is not a git repository, since its `git status` pipe fails under `pipefail`. That is noted here, not fixed: the script is not this slice's.
6. **X.h holds by a changeset in a copy of the example and lifts with `hold: "none"`** (code), since there is no `nextgen hold`.

### Sentences for the ADRs and CONTEXT.md

- ADR 0006, first build: "On two real machines, with the application of the page installed by the pages, the control plane ordered the application's two volumes as one set, and the node froze both and took their snapshots at one instant: about a quarter of a second frozen, one time and one set tag on both backups at the target, and a writer's counters equal in the two backups. After a reboot no volume was frozen and the next backup was one set. With both workloads held no run was ordered."
- CONTEXT.md: nothing new.

### Invariants

- A set's backups at the target carry the same time and the same `set=` tag, and the store's records name that set and that time to the nanosecond.
- In a set's two backups, the counter written first equals the one written second or is one ahead.
- No run of a volume is ordered after a hold on every workload that mounts it, and the target gains nothing while it lasts.

### The feature-table sentence

Release 13's backup set ran end to end on two real machines: the control plane ordered the application's two volumes as one set, at the shortest period among them, and the node froze both for about a quarter of a second. The two backups had one time, one tag and equal counters from a writer across both volumes. After a reboot no volume was frozen and the next backup was one set, and a hold stopped every run until it was lifted.

### For the rewrite

- A set should be shown to a person as one thing. Here the plan of a change to one member describes that member only, so a change that makes the set run sixty times as often says so under one volume and not under the others.
- A test that waits for a run at a period must judge the run by its stated time, not by when it began to wait.
- A hold that only a put naming `hold: "none"` lifts is safe. The example's own declaration then cannot lift it, so a person needs either a command or a page line that says how.

## Build log: N

A backup now, built on `abd0b55` (slice T1). On this computer with one fake node and a fake target; no machine.

### What was built

- **The ask** (`internal/evidence/asks.go`, new). An ask is held in the control plane's memory and changes no declared object (decision 10). It names its tenant, every volume it backs up, which of them the person named, who asked, when, and when it lapses: at the command's `--timeout`, 10 minutes by default, kept between 1 s and 24 h. At most 256 asks are held; one more is refused with words that say so. Taking an ask invokes `controller:backups` for each of its volumes, through the observation `volume.asked`, which S0 declared.
- **The API** (`internal/api/backupnow.go`, new; four routes in `internal/api/server.go`). `POST /v1/backup/now?tenant=T` takes an ask from a credential that may apply in the tenant. Each volume named stands for its backup set (decision 12), so the ask holds every member. `GET /v1/backup/now?tenant=T&ask=ID` gives each volume's state, read from its `volume_backup` record against the ask's time: waiting, done, or failed with its run's line. It answers 404 when the ask is not held, as after a restart. `POST /v1/backup/now/store`, for the admin role in the root, writes `backup.request` beside the store, and `GET` gives `backup.last` as the server last read it (decision 13).
- **The refusal, P0526** (`view.WhyNotNow`, in `internal/view/backupset.go`). An ask is refused at once, and nothing is held, when any member of the set may not be backed up now (decision 11). The reasons, in this order: every workload that mounts it is held, with their names; it is being made from a backup; its backup is off; there is no target; no node has made it; R0308 is open on it; no workload mounts it. A volume restore holds every workload that mounts its volumes from its first step to its last, so an ask during one is refused as held. A control plane restored from a backup and not yet declared live refuses an ask in the hold's own words. The rules are read from the same records as `FindSetPart` and the controller read them.
- **The order** (`internal/controllers/backups.go`, where T1 marked the place). An ask newer than the volume's last order (`run_at`) makes a run owed now. The lead of a set takes its members' asks as its own, so an ask for one member orders the set's run. A run in flight was ordered before the ask, so the ask waits for it to end and then orders a second. The order's reason gains `for a backup now asked by PERSON`. Release 11's gate is unchanged: nothing is ordered while the volume is being made, not made, held, blocked by R0308 or mounted by none, whatever is asked.
- **The runtime** (`internal/controllers/runtime.go`, one case). A change of `volume.asked` is keyed by the volume.
- **The command** (`internal/cli/backupnow.go`, new; its usage and dispatch in `cmd/nextgen/main.go`). `nextgen backup now VOLUME... [--tenant T] [--timeout D]` prints who asked, when, the set and its nodes. It waits, then prints each volume's backup identifier and the time it was taken, and `one time: T, for every volume` when they are one instant, or the times when they are not. It exits 0 when every volume is done, 1 when a run failed, 2 when refused, and 6 at `--timeout`. When the control plane does not answer, it tries again until the timeout. When the control plane no longer holds the ask, it asks again and says so. `nextgen backup now --store [--timeout D]` asks for the store's own backup and waits for `backup.last` to name a run that ended after the ask. It prints that run's identifier and time and exits 0, or, for a failed run, prints its line and exits 1.
- **The store's request on a machine** (`scripts/home-trial/nextgen-backup-request.path`, new). `PathExists=/var/lib/nextgen/server/backup.request` starts `nextgen-backup.service`. The service's new first line, `ExecCondition=/bin/rm -f /var/lib/nextgen/server/backup.request`, takes the request before anything else. `install.sh` installs, enables and starts the path unit beside the timer, stops it first in a raise, and removes it first. `bundle.sh` carries it, and the first install's same-files check compares it.
- **Group N** (`scripts/release-13.d/now.sh`, new), and its row in `scripts/release-13.sh`.

### Lines outside the holds

Each is the fewest lines a PASS line needed, in a file slice L does not hold:

- `internal/evidence/evidence.go`, line 140: the `asks` field in `Store`.
- `internal/controllers/runtime.go`, lines 999 and 1000: the case for `volume.asked` in `EvidenceChanged`.
- `internal/api/server.go`, lines 119 to 122: the four routes.
- `scripts/first/bundle.sh`, line 68, and `scripts/first/install`, line 1005: the path unit in the bundle's list and in the same-files check.

### Differences from the plan, and why

- **The break fails N.3 at the exit code, not at an order.** With the ask's test of the hold taken out, the ask is taken and the command waits to its timeout. No run is ordered, since release 11's gate in `controller:backups` still holds. A second break also took that gate out, and then a run was ordered under the hold. See "The break".
- **N.2's second run is shown from the node's side.** The first ask may print either run, since both were ordered after it: the first run ended and the second was taken within one of the command's half-second reads. So N.2 reads the fake node's `DIR/sets`. The first run was ordered before the second ask, the second after it, and the second ask printed the second.
- **A seventh reason** beside S0's six: "no workload mounts it, so it is not backed up". Release 11 orders no run for such a volume, so without it the ask would wait for nothing. Its words are a constant in `internal/view/backupset.go`, beside `WhyNotNow`, since `internal/kinds` is outside this slice's holds. They belong beside the six in `internal/kinds/seed.go`, whose comment there still says slice N raises P0526 and until then nothing does.
- **A control plane held after a restore refuses an ask** in the hold's own words. It orders nothing until a person lifts the hold, so an ask would only wait.
- **Each ask that should be refused waits at most 20 s in group N,** so that a break of a refusal ends there and not after the default 10 minutes.

### Shortcuts

- **N.6 runs no systemd.** A loop in `now.sh` stands in for the path unit and the store's backup unit. It runs the service's first `ExecCondition` line, with `/var/lib/nextgen/server` read as the store's directory, and writes `backup.last` as `backup push` does. The path unit and the real service were not run.
- **The ask is held in one server's memory,** not in the store (decision 10).
- **The done rule compares times,** since nothing records which ask a run answered.

### "Not settled" 4

**An ask may be a report trigger in the runtime as built, with one line.** The entry's trigger needs only its observation, and `volume.asked` was already one a declaration may name. `EvidenceChanged` keys a change by instance, or by node and volume. An ask has no node, so without the new case its change went to a key nothing registers, and no controller was invoked.

### Pins

No seed or protocol change. At the end, `nextgen debug seed --check` and `nextgen debug protocol --check` print ok. The pins are the ones slice D left:

- release 13's seed `sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`;
- protocol 17 `sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`.

### Results

Each run was on this computer, under the lock `laptop-timed`, one take for each, with `NEXTGEN` unset.

`scripts/release-13.sh N T`, its group N:

```text
PASS N.1 backup now of one member prints both volumes of its set, one time and each identifier; the decision that ordered the run names who asked (db and files, one time 2026-12-13T20:36:07.261999Z; decision 1.23: "... for a backup now asked by owner")
PASS N.2 asked while a run is in flight: a second run follows, and the time printed is after the ask (run 230df6cf ordered at 2026-12-13T20:36:08.005Z with fake-a away; the second ask at 2026-12-13T20:36:08.344Z; run e6726a11 ordered at 2026-12-13T20:36:10.689Z, once 230df6cf ended; two runs ordered in all; the second ask printed set e6726a11, taken 2026-12-13T20:36:10.703392Z)
PASS N.3 under a hold, and during a volume restore: refused [backup-now] with the held workloads named, exit 2, and no run is ordered (under the hold: db's "held (db)", files's "held (web)"; stopped by the test hook after the volumes were declared again: "error[P0526] a backup of t1/files cannot be taken now: every workload that mounts it is held (web)"; no run ordered in either, and the restore then finished)
PASS N.4 with no target, with backup off, and before a node has made the volume: refused in words, and nothing is ordered ("there is no backup target", "its backup is off", "no node has made it yet"; no run ordered in t1 before the target, nor in t4)
PASS N.5 a reader's credential is refused, and nothing is held (exit 2: "error[A0101] reader may not apply in tenant root/t1: it has no grant of the role admin on the root tenant"; no run ordered in the 3 s after, where an ask held orders one at once; --store refused too, and no request written)
PASS N.6 backup now --store writes the request, and prints the time and identifier that backup.last then holds; a run that fails prints its line and exits 1 (backup 26e942ac4331... taken 2026-12-13T20:36:25.593565Z; the request taken by the service's first line; the failed run's line printed, exit 1)
PASS N.7 the control plane restarted after the ask: the command asks again and ends 0 (asked, the server stopped and started on the same store, "no longer holds ask ...: asking again", db backed up 2026-12-13T20:36:29.099503Z, exit 0)
PASS status reads undeclared_reads 0
PASS group N
PASS release 13: groups N T
```

- Group T in the same run: `PASS T.1` to `PASS T.8`, `PASS status reads undeclared_reads 0` and `PASS group T`. The last line is `PASS release 13: groups N T`.
- `scripts/precheck.sh scripts/release-13.d/now.sh`: build, vet, the import rule, `stage1.sh` twice and group N each passed, and it ended `PRECHECK PASS (logs removed)`.
- `scripts/backup-restore.sh`: `PASS all steps`, with L6.6 not run, as before, since it needs a real node and target.
- `scripts/backup-plan.sh`: `PASS all steps`.
- `scripts/one-application.sh X B R`: `PASS one application: groups X B R`, with 7 SKIP lines for machine steps. B.2f runs the service's `ExecCondition` lines, the new first one among them.
- `scripts/controllers.sh`: `PASS`.
- `scripts/stage2.sh`: `PASS`.
- `scripts/release-13-shapes.sh`: `PASS all steps`, its seven PASS lines.
- `go test` of the changed packages: `ok internal/controllers`. `internal/api`, `internal/cli`, `internal/evidence`, `internal/view` and `cmd/nextgen` have no tests.
- `nextgen debug seed --check`: `ok sha256:bf954081...6ba2f`. `nextgen debug protocol --check`: `ok sha256:4c1663d1...0c833`.
- `gofmt -l cmd internal` prints nothing.

### The break

The plan's break, the ask's test of the hold taken out (`WhyNotNow`'s first case), fails N.3, but not as the plan says. The ask is taken, and the command waits to its 20 s timeout and exits 6, where 2 is wanted:

```text
FAIL in step "N.3 under a hold, and during a volume restore": backup now under the hold exited 6, want 2: asked for a backup now of t1/db, by owner at ... (ask ...; held until ...)
```

No run is ordered: release 11's gate in `controller:backups` still orders nothing while every workload that mounts the volume is held. With that gate also taken out, N.3 fails at its first check:

```text
FAIL in step "N.3 under a hold, and during a volume restore": a run was ordered in t1 under the hold: 1.41 controller:backups volume db: volume t1/db: orders run b15111a5 on node fake-a; for a backup now asked by owner [update volume_backup db]
```

So the ask's refusal and the gate each stop a run under a hold. N.3 checks for an order before it reads the exit code. The first run of the break, before that order of checks, failed at the exit code with both taken out too. Each file was restored and its checksum compared.

Each step's own claim was then broken once, and the step failed:

- N.1, the reason's clause taken out: `no decision since the ask orders a set run for a backup now asked by owner`.
- The done rule's "at or after the ask" taken out: N.1 fails first, `db's printed backup ... is not its record's newest`, since the ask was answered at once by the backup taken before it.
- N.4, the refusal for no target taken out: the ask is taken and the command exits 6, where 2 is wanted.
- N.5, the ask's route given the read role: `a run was ordered in t1 after a reader's ask: ... orders set run ... for a backup now asked by reader`.
- N.6, the request not written: `backup now --store` exits 6, where 0 is wanted.
- N.7, the command's ask again on a 404 taken out: `"asking again" is not in n7.out after 30 s`.

### Limits

- **The ask's done rule reads the node's clock for a volume backed up alone.** A run alone is done when its order time is at or after the ask, and the node's stated backup time is at or after that order time. A set's run is known by its identity, which carries the control plane's time. A node whose clock runs behind the control plane's, by more than the time between the order and the backup, leaves the command waiting to its timeout. Not run.
- **`--store` is answered by a store backup already under way at the ask,** since `backup.last` names when a run ended, not when it began. The request then starts one more run once that one ends, which nothing waits for.
- **`--store` with no target set** is skipped by the unit's condition, and the command waits to its timeout. The skip is in the journal, not in what the command prints.
- **A store held after a restore** is not refused by `--store`. Its backup unit runs as it would on its timer.
- **An ask lives in one server's memory.** A store of three members was not run. An ask taken by one member and read from another is not known there, and the command asks again.
- **A hold set after the ask is caught twice:** by the controller's gate, and by the command's next read, which checks again and lets the ask go with P0526. A hold that comes and goes between two reads, half a second apart, is seen by the gate alone.
- **That an ask writes no entry** is by reading the code. No step compares the store's index before and after an ask; the orders it causes write records as any order does.
- **The new `ExecCondition` line runs on this computer too,** in `scripts/store-backup.sh` and group B of `one-application.sh`, which run each `ExecCondition` line of the service: it removes a file that is not there.

### Decisions, each new: for the owner to overturn

1. **An ask lapses at the command's timeout,** at most a day, and at most 256 are held (code).
2. **One member that may not be backed up now refuses the whole ask** (design). T1 leaves a held member out of a set's run, and the rest are backed up. An ask is refused instead, by decision 11's words, so that the person learns of the hold.
3. **A seventh reason, no workload mounts it,** with its words in `internal/view` until they move beside the six (code).
4. **A control plane held after a restore refuses an ask** (code).
5. **The command's read checks the refusal again** (design). A member that may not be backed up now refuses the ask at the next read, and the server lets the ask go. It does not wait for the hold to lift.
6. **The done rule** (code): a set's run by its identity's time and `run_at`; a run alone by `run_at` and the node's stated time; a failed run by `failures` and its line.
7. **`--store` is done when `backup.last` names a run that ended after the ask** (code), decision 13 read literally.
8. **The path unit watches with `PathExists`, and the service takes the request by its first `ExecCondition`** (code). With `PathChanged`, a request made while a run is under way is lost. With `PathExists` and the removal anywhere later, a run skipped for want of a target would start again at once, until systemd's trigger limit.
9. **The API's routes take the apply role for an ask and its reads,** and the admin role in the root for the store's (code).
10. **An ask during a run in flight waits for that run and orders a second** (code), as the plan says. It does not withdraw the run in flight.

### Sentences for the ADRs and CONTEXT.md

- ADR 0003: "A person changes the cluster by changesets, with one exception: an ask, an action that changes no declared state, such as a backup now. The control plane holds it in memory as an observation, a controller reads it as it reads a node's report, and a restart loses it."
- ADR 0006: "`nextgen backup now` asks for a backup of a volume's set now. The ask changes no declared object: the control plane holds it in memory until the command's timeout, and `controller:backups` orders a run for an ask newer than the volume's last order. Under a hold, during a volume restore, with no target, with backup off, before a node has made the volume, or while no workload mounts it, the ask is refused at once with P0526 and nothing is held. `backup now --store` writes `backup.request` beside the store, and a systemd path unit starts the store's backup unit."
- CONTEXT.md, **Ask**: "A person's request for an action that changes no declared state, held in the control plane's memory and lost at a restart. Avoid: job, request object."

### Invariants

- No run is ordered for a volume while every workload that mounts it is held, or while a volume restore is under way, whatever is asked: the ask is refused, and the controller's gate holds without it.
- An ask that is refused holds nothing and orders nothing.

### The feature-table sentence

`nextgen backup now` backs up a volume's set now, prints each backup's identifier and the one time, and is refused at once under a hold or during a restore. `backup now --store` asks for the store's own backup through a file the store's backup unit watches. Shown on a fake node; the path unit not run on a machine.

### For the rewrite

- **The build now has three shapes for an action that changes no declared state:** a counter a command raises (`replacements`), a field a command sets (`from_backup`), and an ask held in memory. Decide once how a person orders such an action, and give it one shape, one record and one way to read its outcome.
- **What the ask in memory cost.** A restart loses it, so the command must notice and ask again (N.7). A second member of the store does not know it. The controller cannot tell an answered ask from a pending one, except by comparing times, which brings the node's clock into the done rule. Nothing in the store says who asked for a backup, beyond the reason of the decision that ordered it. The command needs its own refusal path, since admission never sees an ask. It needed a new runtime key, a 404 the command acts on, and a second check of the hold at each read.
- **A request to a host unit through a file is a fourth shape,** for the store's own backup. The server gains no power to start a unit. The cost is a path unit, a removal line that must come first, and a done rule that cannot tell a run that began before the request.

### Lists as not built

The path unit on a real machine. A real node. A store of three members.

## Build log: the set's period in the plan, and the bundle outside a repository

Two fixes for faults that "Build log: X, the two halves on machines" found, built on `6de154c` (slice N, then the machine script's line). On this computer with fake nodes; no machine. No seed or protocol change.

### What was built

- **The plan of a change that moves a set's period says so** (`internal/admission/backups.go`, `setLines`). Under each volume a changeset writes, one line names every other volume of its set whose runs change with it, and the period each runs at from now and before. A volume the changeset retires or turns off is included. A volume's period is the shortest among the members of its set, or its own when it is alone, as decision 5 and `controller:backups` have it. The set is taken before the changeset and after it, so a volume that leaves names the volumes it was backed up with. The line has two forms:
  - the volume is in a set after the changeset: `the set runs at the shortest period among its volumes, so the runs of its other volumes change with this one: b9 is backed up every 1m from now, where it was every 1h`. The same words, with the periods the other way round, when the change lengthens the shortest period or takes it out, so the set slows;
  - the volume leaves the set (backup off, retired, or no longer joined to them): `the set it leaves runs at the shortest period among its volumes, so the runs of the volumes it was backed up with change: b9 is backed up every 1h from now, where it was every 1m`.

  Volumes that go from one period to the same other are named together (`b9 and c9 are backed up ...`). A volume the changeset also writes is not named: its own lines say its period. T1's two lines are not changed. The new line comes after them, from a second loop over the volumes written. `evaluate.go`, which attaches the lines, is not changed.
- **T.9** (`scripts/release-13.d/set.sh`), after T.3, on the server without the test period. Tenant `t9` holds two volumes at the default period, `a9` and `b9`, whose workloads are joined by a call. The step plans the whole declaration with `backup_every: "1m"` on `a9`, as X.w did on `tasks-files`, so `b9` prints `(unchanged)` and no line of its own. It applies it, plans the same declaration again, plans it with `a9`'s period taken out, and plans it with `a9`'s backup off. Each line is checked under `~ volume a9` by a new helper, `under`, in the script's Python. `vol:NAME:EVERY:off` declares backup off.
- **`scripts/first/bundle.sh` outside a repository.** Chosen: it builds there and marks the bundle, rather than refusing. When no git repository tracks the tree's `internal/release/release.go`, the bundle is built from the files as they are. Its `RELEASE` reads `commit none, built outside a git repository`, and the script says so in one line on stderr. A copy placed inside another repository counts as outside, since that repository does not track it. Inside a repository the commit reads as before, with `+changes` when `cmd`, `internal`, `go.mod` or `go.sum` differ from it. The test for changes is now `[ -z "$(git status ...)" ]`, with no pipe to `head`. That pipe was what failed under `pipefail`, and it could also have failed by SIGPIPE on a long list.

### Why the bundle builds rather than refuses

The refusal would have been one line, and building takes seven in place of three. But the script already meant to build there: its commit line fell back to `unknown` when `git rev-parse` failed, and only the next line's pipe stopped it. Slice X needed a bundle built from a scratch copy for its break, and built one by hand with the script's own `go build` line. Nothing compares the commit. By reading: `scripts/first/install` prints it in one line, which would read `install: release 13 (commit none, built outside a git repository), linux/amd64`; `scripts/first/measure.sh` copies it into its table's Commit cell; `scripts/release-13.d/machines.sh` prints its first 12 characters in a note. Install's sums check covers `RELEASE` as it covers every file.

### Differences from the brief, and why

- **The line is under the volume written, not under every member.** The brief's heading says "under every member". Its body says under the volume written, naming the others. A volume that a declaration puts unchanged is not a pending object in admission: `evaluate.go` prints it as `= volume b9 ... (unchanged)` with no derived lines, and that file is not held here. So the line under the volume written names `b9`, and `b9`'s own entry stays one line.
- **T.9 also plans the volume's backup off,** a third case beside the two directions, since the new line has a second form for a volume that leaves its set.

### Shortcuts

- **A member the changeset also writes is not named** under another written volume. If it is written only for another field, its own lines may not say that its period changes. `runs at the set's period, every P, which is N's` is printed only when its own period is longer than the set's.
- **The line follows the plan's existing rule for sets:** sets as declared, whatever the node's protocol (T1's decision 9). On a node held to 16 each volume keeps its own period, and the line says otherwise.

### Pins

No seed or protocol change. `nextgen debug seed --check`: `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`. `nextgen debug protocol --check`: `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`. These are release 13's seed as slice D pinned it and protocol 17's first pin. Release 12's seed pin and protocols 10 to 16 are untouched: no file under `internal/kinds`, `internal/release` or `internal/nodeproto` changed.

### Results

Each run was on this computer, under the lock `laptop-timed`, one take for each, with `NEXTGEN` unset.

`bash scripts/release-13.sh T`, one run, last line `PASS release 13: groups T`. T.1 to T.8 and T.3 each passed, as in "Build log: T1"; T.4 found 1 refusal in 13 aimed holds. Then:

```text
PASS T.9 a change that moves a set's period says so in its plan, under the volume written: the set's other volumes whose runs change with it, and the period they now run at, when it shortens the set's period and when it lengthens it (under a9, given 1m: "b9 is backed up every 1m from now, where it was every 1h"; its 1m taken out: "b9 is backed up every 1h from now, where it was every 1m"; its backup off: "the set it leaves ... b9 is backed up every 1h"; b9 unchanged; the declaration planned again unchanged: no such line)
PASS status reads undeclared_reads 0
PASS group T
PASS release 13: groups T
```

T.9's three plans, under `~ volume a9`, printed again afterwards by the fixed binary on the store the break's run kept, where the plan also prints `= volume b9 ... (unchanged)` and both workloads unchanged:

```text
~ volume a9 ...
    backed up to https://backup.example.com/nextgen, in repository https://backup.example.com/nextgen/root.t9.a9, every 1m; 336 good backups wanted, and the cluster removes none
    backed up together with b9, as one set: their workloads are joined by declared calls, and one run on their node backs them up at one instant (a set whose volumes are on two nodes is backed up in parts, one instant each)
    the set runs at the shortest period among its volumes, so the runs of its other volumes change with this one: b9 is backed up every 1m from now, where it was every 1h
    backup_every (field 5): 3600000 -> 60000

~ volume a9 ...    (applied, then its 1m taken out)
    backed up to ..., every 1h; 336 good backups wanted, and the cluster removes none
    backed up together with b9, as one set: ...
    the set runs at the shortest period among its volumes, so the runs of its other volumes change with this one: b9 is backed up every 1h from now, where it was every 1m
    backup_every (field 5): 60000 -> 3600000    (default)

~ volume a9 ...    (its backup off)
    backup turned off: the target holds 0 backups of it in repository https://backup.example.com/nextgen/root.t9.a9 (as last listed); they stay there, and no new one is made
    the set it leaves runs at the shortest period among its volumes, so the runs of the volumes it was backed up with change: b9 is backed up every 1h from now, where it was every 1m
    backup (field 4): "on" -> "off"
```

The other runs:

- `bash scripts/backup-plan.sh`: `PASS all steps`.
- `bash scripts/one-application.sh X R`: `PASS one application: groups X R`, 13 PASS lines and 3 SKIP lines for machine steps (R.2, R.3, R.7).
- `bash scripts/precheck.sh scripts/release-13.d/set.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `set` each passed, then `PRECHECK PASS (logs removed)`.
- `nextgen debug seed --check` and `nextgen debug protocol --check`: ok, with the pins above.
- `gofmt -l cmd internal` printed nothing.

**The bundle, outside a repository.** A copy of `experiments/first-build` with no `.git` in it or above it, made under a scratch folder, with the gVisor archive this release pins copied into its `bin/gvisor`. `nice -n 19 bash scripts/first/bundle.sh --out DIR` there exited 0:

```text
bundle.sh: no git repository tracks .../first-build: the bundle is built from its files as they are, and its RELEASE reads "commit none, built outside a git repository"
building nextgen for linux/amd64 (release 13, commit none, built outside a git repository)
runsc and gvisor-bin from gVisor release 20261130.0 (x86_64), sha512 checked
bundle: 33 entries, 101758515 bytes (97 MiB); the binary 53508531 bytes
```

Its `RELEASE` read `release 13`, `commit none, built outside a git repository`, `arch amd64`, `gvisor 20261130.0`. Unpacked, its `SHA256SUMS` checked 25 files of 25. The script before the fix, run in the same copy, exited 128 and printed nothing. In this worktree, a repository, the fixed script printed `building nextgen for linux/amd64 (release 13, commit 6de154cccb1b+changes)` and its `RELEASE` read the same commit, as before the fix.

**The break,** as the brief gives it. The new line was taken out where it is added to the plan (`if l := moved(pd.row.Name); false && l != ""`). `bash scripts/release-13.sh T` then passed T.1 to T.8 and T.3, and failed at T.9's first check:

```text
FAIL in step "T.9 a change that moves a set's period: the plan says so under the volume written": the plan of a9 at 1m does not say under a9: "the set runs at the shortest period among its volumes, so the runs of its other volumes change with this one: b9 is backed up every 1m from now, where it was every 1h": plan for root/t9, read at index 1.1682
```

The plan it printed under `~ volume a9` held the target's line, `backed up together with b9` and `backup_every (field 5): 3600000 -> 60000`, and nothing about `b9`'s runs: X's finding, on a fake node. The file was restored from a copy, and its SHA-256 was again `725298d5392b661e00c7ff15a4e9042f04120e5f52727d383633e00a9e6a4eaf`, as before the break.

### Limits

- **A changeset of workloads alone that joins or splits a set** says which volumes are now, or no longer, backed up together, under the workload. It does not say the period each then runs at. That plan writes no volume, and the brief asked for the line under the volume written. When a call joins a volume at 1m to one at 1h, the second's runs go to every minute, and nothing in the plan says so.
- **T.9 reads plans only.** That a set runs at the shortest period of its members is T.3's claim, shown on a fake node. T.9 does not wait for runs at the new period.
- **The bundle run outside a repository was on this computer, with the gVisor archive copied into the copy's `bin/gvisor`.** No install ran from that bundle. That install prints the mark is by reading.
- One run of each script, and one break, of T.9's first check. T.9's checks of the slower line and of backup off were not each broken.

### Not verified

- An install from a bundle built outside a repository, and the line it prints.
- The line under a volume the changeset retires. Admission may refuse the delete of a volume a workload still mounts; it was not tried.
- Several other volumes named at once, and two groups with different periods in one line.
- A member the changeset also writes, and a changeset of workloads alone that moves a period.
- The plan on a node held to protocol 16, where the line says what that node does not do.

### Decisions, each new: for the owner to overturn

1. **The line goes under the volume written, naming the other members whose period changes** (design). The alternative, a line under each unchanged member, needs admission to give a derived line to an object it prints as unchanged, in `evaluate.go`.
2. **A member that the changeset also writes is not named** (code). Its own lines say its period.
3. **A volume's period in the plan is the shortest among its set as declared, or its own alone** (code), as T1's existing line takes it, and whatever the node's protocol.
4. **The bundle builds outside a repository and marks it** (code): `commit none, built outside a git repository` in `RELEASE`, one line on stderr. The alternative was to refuse in words.
5. **"Outside a repository" means that no repository tracks the tree's `internal/release/release.go`** (code), so a copy inside another repository is not given that repository's commit.

### Sentences for the ADRs and CONTEXT.md

- ADR 0006, first build: "A set runs at the shortest period among its members, and the plan of a change says so: under a volume whose period, backup or presence changes, it names each other volume of its set whose runs change with it, and the period it runs at from now, faster or slower."
- CONTEXT.md: nothing.

### Invariants

- A change that moves a set's period, faster or slower, names in its plan every other member whose runs change, with the period each runs at from now and before, unless the changeset writes that member itself.
- A plan that moves no period prints no such line: the declaration planned again unchanged prints none.
- A bundle names the commit it was built from, or says it was built outside a repository.

### The feature-table sentence

The plan of a change that moves a backup set's period, by shortening one member's period, lengthening it or turning its backup off, says under that volume which other volumes now run at another period, and at which. Shown on fake nodes.

### For the rewrite

- A plan should show every object a change moves, not only the objects it writes. Here a volume whose runs go from every hour to every minute prints `(unchanged)`, and the line that says so is written under another object. The same holds for anything derived across objects: a set, a quota, a route's backend.
- A build script should say where its version came from, and build from whatever tree it is given. A failure in a line that only records the version stopped the whole build, with no message.

## Build log: X, the raise rehearsed

A release 12 install with data, raised to release 13 on a fresh test machine with one node, and the stand script's start order mended. Scripts only, apart from one fix to the recovery drill: no code under `internal/` or `cmd/` changed. Built on `abd0b55` and brought level with `6de154c` before the final run. The machine was a fresh test VM, made for the runs and deleted:

- 4 GiB of memory and 2 CPUs;
- a 30 GiB disk, and an 8 GiB second disk for the volume group `nextgen`;
- prepared with `scripts/stage4-vm.sh install` and restic from the distribution.

### What was built

- **`scripts/home-stand.sh`: the start order mended.**
  - The old order: `up` ran install, which writes `/etc/nextgen/server.env` afresh and starts the server. Only then did it append the stand's two test lines (`NEXTGEN_TEST_HOOKS=1`, `NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1`) and restart.
  - The new order: `up` writes the two lines first, before the raise and the install. They go into systemd drop-ins of the stand's own, `stand-test-hooks.conf`, under `nextgen-server.service.d` and `nextgen-agent.service.d`.
  - install.sh's `daemon-reload` reads the drop-ins before its first start. So every start of the server and the agent has the settings, including the first start under a new build.
  - Install never writes a drop-in, so they hold across every later install and across `home-stand.sh raise`.
  - `up` removes them when the stand has no test provider. `down` removes them and their empty folders.
  - The appends and the restart after install are gone.
- **`scripts/raise-rehearsal.sh`: the plan's six, and what they needed.** Every step it had is kept. Added:
  - **H.1**: no R0601 is open, and the diagnosis history holds none (`decisions --from 1.0 --kind diagnosis`).
  - **H.1d** also declares `rehearsal-idle`, a volume that nothing mounts and that declares no period. `up` never applies its declaration again, as with a household app's volume.
  - **H.1b**: a backup target on the machine's loopback. `nextgen backup target set` refuses a target on the same machine, so the script declares it directly:
    - restic's REST server 0.15.0, checked against its pinned SHA-256;
    - https, under a certificate made for 127.0.0.1;
    - append-only, with private repositories;
    - run as a unit that outlives the reboot;
    - the secret `backup-target` and `backup_target default` declared as `scripts/backup-node.sh` declares them.

    pg-data and pg-dumps each get a first backup under release 12; `pg-backup`'s declared call to `pg` joins their workloads. The machine needs restic, curl and openssl, and the script checks for them first.
  - **H.2, before `up`**: the agent is held at release 12 through the raise, as the standing install takes the control plane first and its agent after.
    - Release 12's binary is kept beside the new one.
    - A drop-in of the script's own (`rehearsal-old-agent.conf`) starts it with this tree's unit's flags.
    - So install's restart of the agent starts release 12's agent under this tree's unit.
  - **H.2, after `up`**:
    - The plan, from 12 to 13 only, as "Build log: D" counts it: the two defaults changed with "objects keep their values"; `+ newest_set`; `+ diagnosis R0119`; `~ diagnosis R0113: reworded`; the declarations of controllers backups and diagnoses changed; no kind or controller added; 16 lines from the first line to `cluster version 12 -> 13`.
    - Every volume reads, at the finalize entry's index (`get volume --at`), the `backup_every` and `backup_keep` it read under release 12. `rehearsal-idle` still reads them after `up`. What `up`'s own apply did to the stand's two volumes is printed.
    - No diagnosis (code and object, from `problems` in root and home) is open after the raise that was not open before it.
    - The first start under release 13 had `NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1` in its environment. The H.2s watcher reads it from `/proc/PID/environ` before it stops that start.
    - No R0601 is open, and the history holds none.
    - The agent's process runs release 12's binary, and its session is at protocol 16.
    - No volume is frozen.
  - **No volume frozen** (H.2, H.2a, H.3, H.4): in each mounted folder under `/var/lib/nextgen/agent/volumes`, a file is written, removed and synced in the background. The step waits up to 10 s for each write to end. A write to a frozen filesystem waits for the thaw.
  - **H.2b**, after H.2k, whose step needs release 12's log snapshot still the newest:
    - The stand's two volumes are declared with `backup_every: "1m"`: postgres.json's fields, plus that one.
    - Release 12's agent backs up each volume alone: a new `newest_at` on each, one decision `orders run` for each, none `orders set run`, and no record names a set.
  - **H.2a**: between two runs, the agent's drop-in is taken away, systemd reloaded, and the agent restarted.
    - It is now release 13's binary under release 13's unit, whose `ExecStopPost` carries T2's thaw. Its session is at protocol 17, and every sandbox kept its execution and start.
    - The next due run is one set: both records name one `newest_set` at one `newest_at`, and one decision reads `orders set run`.
    - The agent's line giving the milliseconds frozen is printed.
    - Then postgres.json is applied again, and both volumes read what they read after `up`.
  - **At the end**: after `down`, the target, the kept binary and the drop-in are removed. The clean check covers them and any `ngsnap-` volume.
- **`scripts/home-trial/restore-drill.sh`: a secret of more than one field.** Step 4 revealed each secret version without naming a field, and a version of two fields is refused that way (S0406). Now, on that refusal, the drill reveals by name each field the refusal lists. The version counts as opened only when every field opens. No value is printed.

### Differences from the plan, and why

- **The R0601 line rests on the first start's environment, not on the diagnosis alone.** The old order does not open R0601 on a short rehearsal:
  - After a read that passed, the sign-in controller reads the provider again only at check boundaries. They are 10 min apart, counted from its record's last entry.
  - After a restart nothing is registered, so the first read comes at the next boundary (`internal/controllers/signin.go`, the due time; `internal/controllers/explain.go`, `period`).
  - So a start without the setting does harm only if it runs across a boundary. On the standing install it did, because `up` ended at install and left the server that way (the supervisor's log, 12 December).
  - The rehearsal ran twice with the old order put back, once plain and once with the window held 30 s. It saw no R0601 either time.
  - The line that tells the two orders apart is the environment of the first start under the new release. Under the old order that start is install's, and it lacks the setting.
- **The script holds the agent at release 12.** `up` installs both halves at once, so a raise "while the agent is still release 12's" does not happen by itself. A drop-in makes it happen.
- **The volumes' values are read at the finalize entry's index.** `up` applies examples/postgres/postgres.json again at every raise, which writes release 13's defaults into the stand's two volumes (finding 2). The claim "objects keep their values" is about the raise. `rehearsal-idle` shows that it holds after `up` as well.
- **Backups run at a period of one minute** for H.2b and H.2a, the least `backup_every` takes, and go back to the declared period afterwards.

### Shortcuts

- The target is on the node itself, on loopback. `backup target set` refuses such a target on purpose, because it dies with the machine.
- The frozen check writes from the host into the volume's mounted folder, beside Postgres's own files, not from inside a sandbox. Its file, `.rehearsal-write`, is removed at once.

### Pins

No seed or protocol change. On `6de154c` with these files:

- `nextgen debug seed --check` prints `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`;
- `nextgen debug protocol --check` prints `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`;
- `gofmt -l cmd internal` prints nothing.

### Results

Run from `experiments/first-build` with NEXTGEN unset:

```
REHEARSAL_SSH="ssh -F CONFIG HOST" REHEARSAL_OLD_TREE=DIR bash scripts/raise-rehearsal.sh
```

DIR is a copy of release 12's `experiments/first-build` (`9b2f223`).

Run 1 was on `abd0b55`, before the first-start line and the drill's fix. It took about 3 min 40 s in all: 36 PASS and one FAIL.

```
PASS H.1 release 12's stand is up and its check passes: count 2, cluster version 12, 5 of 5 instances running
PASS H.1 no R0601 is open, and the diagnosis history holds 0 decisions that name R0601: the sign-in controller read the test provider at every start
PASS H.1d release 12 runs the workload digest, declared by index digest, as execution ID; release 12's image cache holds the index blob
PASS H.1b release 12 backed up the stand's two volumes to a target on the machine's loopback: pg-data at 2026-12-13T19:41:29.933585134Z; pg-dumps at 2026-12-13T19:41:24.612915411Z;
PASS H.1s the store's backup ran under release 12 just before the raise: its log snapshot at index 45 is the newest on disk (the applied index was 45)
PASS H.2 up from release 13 brought the store forward in 1 finalize entry, and check passes with the count gone on: 2 -> 4
PASS H.2 the cluster version is 13 (got 13); controllers lists 10; undeclared reads 0; every instance runs (5 kept, 0 started again)
PASS H.2s the server was stopped 61 ms after its first start under release 13 (systemd's Started to its Stopping), and its next start read "last stop: clean"
PASS H.2s after five more restarts each straight after a start, since the raise no start refused the store, no stop said the store did not stop cleanly, and the 11 starts after the first under release 13 read "last stop: clean"
PASS H.2 reading 1: ip link show nextgen-wg fails (exit 1): the machine has no device nextgen-wg
PASS H.2 reading 2: nft list table inet nextgen-path fails (exit 1): the machine has no table nextgen-path
PASS H.2 reading 3: no UDP socket on port 51820 (ss -uan lists 0)
PASS H.2 reading 4: every instance kept its execution and start through the raise: 5 of 5 kept
PASS H.2 reading 5: status reads undeclared_reads 0
PASS H.2 the server's plan from 12 to 13: backup_every 24h to 1h and backup_keep 14 to 336, each with "objects keep their values"; + newest_set; + R0119; R0113 reworded; the declarations of controllers changed: backups diagnoses ; no kind or controller added; 16 lines (16 wanted)
PASS H.2 every volume reads at the finalize entry's index 1.48 the backup_every and backup_keep it read under release 12 (pg-data 86400000 14;pg-dumps 86400000 14;rehearsal-idle 86400000 14;), and rehearsal-idle, which up does not declare again, reads them after up too (rehearsal-idle 86400000 14)
PASS H.2 no diagnosis is open after the raise that was not open before it (0 before, 0 after)
PASS H.2 no R0601 is open, and the diagnosis history holds 0 decisions that name R0601: the sign-in controller read the test provider at every start
PASS H.2 the agent is still release 12's through the raise: its process runs /var/tmp/rehearsal-agent-old, and its session is at protocol 16
PASS H.2 no volume is frozen: a write to each of the 2 volumes the node mounts ended within 10 s
PASS H.2k the server killed while release 12's log snapshot at 45 was the newest: its next start rebuilt from that snapshot and the log after it, the finalize entry included; check passes, the count goes on: 4 -> 6, 5 of 5 instances kept their execution and start
PASS H.2b release 12's agent, at protocol 16, backs up each volume alone, as before: pg-data at 2026-12-13T19:42:30.022653444Z, set -; pg-dumps at 2026-12-13T19:42:24.71337613Z, set -; 2 decisions "orders run", 0 "orders set run"
PASS H.2a the agent restarted as release 13's (/usr/local/bin/nextgen) under release 13's unit, whose ExecStopPost thaws (1 line): its session at protocol 17 (it was 16), and every sandbox kept: 5 of 5 kept their execution and start
PASS H.2a release 13's agent backs up the joined volumes as one set: pg-data and pg-dumps name set ID and ID, at 2026-12-13T19:43:24.833093844Z and 2026-12-13T19:43:24.833093844Z; 1 decision "orders set run"
PASS H.2a no volume is frozen: a write to each of the 2 volumes the node mounts ended within 10 s
PASS H.2a examples/postgres/postgres.json applied again, as up applies it: every volume reads what it read after up (pg-data 3600000 336;pg-dumps 3600000 336;rehearsal-idle 86400000 14;)
PASS H.3 reading 1: ip link show nextgen-wg fails (exit 1): the machine has no device nextgen-wg
PASS H.3 reading 2: nft list table inet nextgen-path fails (exit 1): the machine has no table nextgen-path
PASS H.3 reading 3: no UDP socket on port 51820 (ss -uan lists 0)
PASS H.3 reading 4: no sandbox outlives a reboot: each instance was started again once, at the next generation, for the node's restart: 5 of 5
PASS H.3 reading 5: status reads undeclared_reads 0
PASS H.3 no volume is frozen: a write to each of the 2 volumes the node mounts ended within 10 s
PASS H.3d after the reboot the workload digest runs again as ID (it was ID), from the cache release 12's agent filled; pulled again: 0
PASS H.3 after the reboot every instance runs with no command but reads, check passes and the count goes on: 6 -> 8; the page answered 8 s after the kernel's start; images pulled again: 0
PASS H.4 after the agent's restart every instance runs (5 kept their execution and start, 0 started again), check passes and the count goes on: 8 -> 10
PASS H.4 no volume is frozen: a write to each of the 2 volumes the node mounts ended within 10 s
FAIL H.5 the recovery drill: backup.sh, then restore-drill.sh on it, rc 1
FAIL raise-rehearsal: 1 failed; the machine is left as it is
```

In these lines, ID stands for an instance or set identifier.

The agent's line at H.2a: `backup run SET of set SET: 2 volumes frozen for 234 ms, and their snapshots taken at one instant (freezes 29 ms, snapshots 198 ms, thaws 7 ms)`.

H.5 failed in the drill's step 4, with `FAIL: secret backup-target version 1 in root does not open: error[S0406] secret backup-target has 2 fields; name one: password, username`. This is finding 1, fixed since.

The rehearsal ran twice more with the old order put back in `home-stand.sh`, on the script before the first-start line: once plain, and once with the window between install's start and the stand's restart held 30 s.

- Both runs passed every R0601 line.
- In the second, H.2s read 112 ms, over its bound of 100 ms, with the stop clean.

That is why the line moved onto the first start's environment.

The final run was on `6de154c` with these files, on a fresh machine of the same size, made after the host restarted. It took 251 s: 38 PASS and no FAIL, and the machine was clean again after it. It differs from run 1 in these lines:

```
PASS H.2s the server was stopped 8 ms after its first start under release 13 (systemd's Started to its Stopping), and its next start read "last stop: clean"
PASS H.2 the first start under release 13 had the stand's test settings in its environment (NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1: 1), so no start ran without them
PASS H.2a release 13's agent backs up the joined volumes as one set: pg-data and pg-dumps name set ID and ID, at 2026-12-13T21:45:28.00475218Z and 2026-12-13T21:45:28.00475218Z; 1 decision "orders set run"
PASS H.3 after the reboot every instance runs with no command but reads, check passes and the count goes on: 6 -> 8; the page answered 15 s after the kernel's start; images pulled again: 0
PASS H.5 the recovery drill: backup.sh, then restore-drill.sh on it, rc 0
PASS raise-rehearsal: release 12 to 13 under data, after the store's backup, with the server stopped straight after its first start under release 13 and killed while release 12's log snapshot was the newest, then a reboot, an agent restart and a drill, with no manual step, in 251 s
```

The rest of the lines read as in run 1, with these figures:

- the store's newest log snapshot at index 48;
- the finalize entry at index 1.51;
- each volume backed up alone under release 12's agent;
- a count of 2 -> 4 -> 6 -> 8 -> 10.

The agent's line at H.2a: `2 volumes frozen for 453 ms, and their snapshots taken at one instant (freezes 62 ms, snapshots 357 ms, thaws 34 ms)`.

The drill's step 4 read `0 secret versions open; 7 not shown to this token by rule`. With each field named, `backup-target`'s version was refused by rule, as every other secret version was. No version of several fields was opened in this run.

The break was run on the same machine, after the final run: `home-stand.sh` put back to the old order (`6de154c`'s file) in a copy of the tree, with the final scripts. It took about 4 min: 36 PASS and 2 FAIL.

```
FAIL H.2s the server was stopped 140 ms after its first start under release 13 (systemd's Started to its Stopping), and its next start read "last stop: clean"
FAIL H.2 the first start under release 13 had the stand's test settings in its environment (NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1: 1
FAIL raise-rehearsal: 2 failed; the machine is left as it is
```

- The watcher of this run read `first start: loopback 0`: install's first start under the old order did not have the settings.
- The line is cut short because the watcher's read of its journal also held the final run's `loopback 1` (finding 4, fixed since). On a fresh machine the line would read `: 0`, and it would still fail.
- H.2s read 140 ms, over its bound of 100 ms. In the old order the stand's own restart follows install's start, so the gap measured is not the watcher's alone.
- No R0601 opened, as finding 3 says.

The worktree's mended `home-stand.sh` was never touched by the break, and it reads the same checksum after.

### Findings

1. **The recovery drill failed on any install with a backup target.** Fixed here.
   - `restore-drill.sh` revealed each secret version without naming a field. The secret `backup-target`, which a target needs, has two fields, so the reveal was refused with S0406 and the drill said "NOT RESTORED WHOLE".
   - The file was the same in release 12. The standing install has had a way to set a target since release 10's work, and its drill would have failed once one was set.
2. **The stand's own volumes change at the raise.** "What the standing install should expect" says nothing changes.
   - The raise itself keeps every value. But `home-stand.sh up` applies examples/postgres/postgres.json again at every raise, and a put fills in the defaults it leaves out.
   - Under release 13, the stand's pg-data and pg-dumps go from a backup every 24 hours, keeping 14, to one every hour, keeping 336: about 24 times the runs to the target.
   - A volume declared by hand and not applied again keeps its values (`rehearsal-idle`).
   - Not changed here: the stand's declarations, or that section, are for the owner.
3. **R0601 after a raise needs a start without the setting that runs across a check boundary.** It is not a race of seconds: the provider is read at boundaries 10 min apart, and never at a restart's first pass. With the drop-ins, no start runs without the setting.
4. **The rehearsal read an earlier run's watcher on a machine run twice.** Fixed here, after the final run.
   - The H.2s watcher runs as the transient unit `rehearsal-stopper`, and its lines were read with `journalctl -u`. The journal persists, so a second run on the same machine read both runs' lines.
   - The check `restarted, rc 0` could then pass on the earlier run's line.
   - The read now takes this boot only (`-b`). The watcher runs before H.3's reboot, and an earlier run rebooted after its own watcher.
   - The final run was on a fresh machine, so its lines were its own.

### Limits

- One machine size, one network, one run of each step. The target is on the node itself.
- The backup set is two volumes of one tenant, joined by one call, with Postgres writing to one of them.
- Not run: a raise whose finalize rewrites the identity provider, which would make a read due at the first start. The first-start line covers it by reading the environment.
- Not run: `home-stand.sh raise`, the raise without `up`. It relies on drop-ins that an earlier `up` wrote.
- The drill's reveal field by field was run once, and the rule refused it there. A version of several fields that the drill's token may open was not run.

### Decisions, each new: for the owner to overturn

- **The stand's test settings live in systemd drop-ins of the stand's own,** not in `server.env`, which install writes afresh. Code.
- **The rehearsal holds the agent at the old release through the raise.** A drop-in starts the old binary under the new unit's flags. This shows the old agent under a new control plane, and then the new unit's restart after it. Code.
- **The rehearsal's target is on the node's loopback, declared directly,** since `backup target set` refuses it. Code.
- **"No volume frozen" means a write from the host that ends within 10 s.** Code.
- **The drill reveals a version of several fields one field at a time,** and counts it opened only when every field opens. Code.

### Sentences for the ADRs and CONTEXT.md

None: no decision of the design moved. For ADR 0020's first build, as a fact shown: "A release 12 install with data was raised to release 13 with its store kept: every stored value kept, one finalize entry, its agent at protocol 16 under the new control plane, then at 17 with one backup set."

### Invariants

- No start of the stand's server runs without its test settings.
- A raise changes no stored `backup_every` or `backup_keep`. A later apply that leaves them out writes the release's defaults.
- After the agent's restart under release 13's unit, no volume stays frozen.

### The feature-table sentence

The standing install's raise to release 13, rehearsed on a fresh machine: a release 12 install with data raised with its store kept, its agent then moved to protocol 17, and its two joined volumes backed up as one set at one time.

### For the rewrite

- A test setting that a unit needs belongs in a place install does not rewrite. A setting added after the first start is one start late, and a controller with a backoff remembers that start for an hour.
- A periodic check that a restart does not repeat hides a missing setting until its next boundary. Test the setting at the start, not the check's outcome.
- A new declaration of a stored object should not silently take a release's new default. The plan of such an apply should say "default changes: 24h to 1h".

## Build log: X, the demonstration's remaining lines, and M

The rest of the demonstration on real machines: the `backup list` half of 1.2, and 2.1 to 2.3, 3.1, 3.2, 4.1 to 4.3 and 5.2, which is slice M taken once. Built on `6de154c`. Scripts only: no code under `internal/` or `cmd/` changed. The machines were two fresh test VMs of the kind "Build log: X, the two halves on machines" names, made for these runs and deleted after them: a node (2 CPUs, 2 GiB, a 20 GiB system disk and an 8 GiB disk for volumes) and the target and second machine (2 CPUs, 2 GiB, 20 GiB). Every command ran on the node as root, by the pages.

### What was built

- **`scripts/release-13.d/machines.sh`**, the only file changed. It takes `1.1 1.2 t 2 3 4 5.2 w 5.1 h`, in that order with no step named. The steps already there are unchanged except 1.2's last line and the record's read (below).
  - **1.2**, its list half: `backup list --tenant root/home` prints exactly one line `  set S, taken T:` for the set the records name, with each volume's backup, its first eight characters, and no `NOT one instant` and no `(not recorded` on it.
  - **2.1**: `backup now tasks-db --timeout 5m` exits 0 and prints both volumes as `home/V: backup ID taken T in set S` and `one time: T, for every volume`. Each identifier is the volume's record's `newest`, the set is the record's `newest_set`, the time is at or after the ask, and both backups are at the target. Exactly one decision reads `orders set run SHORT` with `for a backup now asked by`.
  - **2.2**: `backup now --store --timeout 10m` exits 0 and prints the store's backup identifier and a time at or after the ask. Then `backup.request` is gone, `nextgen-backup.service` has journal lines since the ask, and `backup list`'s `the store's own:` line names that backup. No `systemctl` is typed.
  - **2.3**: both workloads held by a changeset, `hold: "recovering"`, as in X.h. `backup now tasks-db` exits 2 and prints P0526 for both volumes, each naming its held workload. 20 s later no decision since the hold orders a run, and the target's counts and the records' `newest` are the same. The hold is then lifted.
  - **3.1**: T2's writer, extended: it appends a counter, one line at a time and each line synced, to a log in `tasks-db`'s data folder and then in `tasks-files`'s, and logs each pair's number with its wall time. During the writes, `backup now`; after it, more writes; then the writer stops. `volume restore tasks-db tasks-files --from TIME --plan`, with the time `backup now` printed, must say `one instant: every volume comes back from backup set S`. The restore then runs and waits for ready. Each restored log must run from 1 without a gap, the first volume's last number must equal the second's or be one ahead, every pair the writer logged at or before the stated time must be back, and the last pair written must not be.
  - **3.2**: `volume restore tasks-db --from TIME` exits 2 with `refused, and nothing was written`, `tasks-files` and `--only`. The volume's identity is the same after it and nothing is held.
  - **4.1**: a copy of the declaration with the server's call to its database removed and one setting changed (`MAXIDLECONNECTIONS` 4 to 3), so the server starts again. Its plan must say the two volumes `are no longer backed up together`. It is applied with `--no-wait`, since `apply --wait` counts R0119 as a failure. Within 300 s `problems` lists R0119 on `tasks`, naming `tasks-db`, the changeset, its writer and its time, which is within the apply's seconds. The server's generation must have changed.
  - **4.2**: `tasks/tasks.ts` applied again. The decision `its call to tasks-db, removed by changeset C, is declared again; R0119 ends` comes, both workloads are ready with nothing open on them, an account is registered and signed in through the application's API, and the next backup, taken by `backup now`, is one set.
  - **4.3**: the call removed with no other change, so the server is not started again. For 90 s it stays ready, nothing opens on it, its generation stays the same, and no decision of `controller:diagnoses` opens anything. The step then prints, from the plan, the line `NOT SEEN by R0119` and what the diagnosis does not see. The call is declared again.
  - **5.2**: both volumes read `every 1h, keep 336`. One set's run by `backup now`, at rest, and one after 200 tasks of 800 bytes each written through the API. A sampler on the node every 0.1 s records restic's largest resident memory (`VmHWM`) and each snapshot's size and use (`lvs`). The agent's journal gives the milliseconds frozen and, for each volume, the bytes added at the target, the bytes read and the seconds. The PASS line prints both runs.
  - **The record's read** (`rec`): after a restore, `nextgen get volume_backup NAME` gives the first volume's record of that name, not the record of the volume now under that name; both stay live. `rec` now finds the record whose `volume` is the identity of the volume now named. See "Found, not fixed" 1.

### Differences from the brief and the plan, and why

- **The new steps run before w and h, not after.** X.w declares a period of a minute on `tasks-files` and X.h holds the workloads. 2.x, 3.x, 4.x and 5.2 read one set at the default, so they come first. 5.1 stays after w, as it was.
- **4.2's "next backup" is taken by `backup now`,** not waited for. At the default it would come in an hour.
- **5.2 uses a sampler in the script,** not `scripts/measure-app.sh`'s ten-minute states. A run lasts about 8 s.
- **4.3's check of the application's answer is a note, not a gate.** With the call removed and the server not started again, whether its requests fail depends on connections it already holds. The step's claim is that nothing opens.

### Shortcuts

- The `backup list` half of 1.2 checks the newest set's line only. It does not check older lines or `--all`.
- 2.2 notes the path unit's state and does not check it. It checks only that the store's backup service ran after the ask.

### Pins

Unmoved: release 13's seed `sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`, node protocol 17 `sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`, release 12's seed `sha256:17699fc7d2f26809aa8d2bc133a4fb8a1d4d1293550d5506916944d7d49d710b`.

### Results

The whole group did not pass in one invocation. Three runs on the same two machines, with `NEXTGEN` unset and the bundle built from `6de154c`:

1. Every step: 1.1 to 4.1 passed, and 4.2 failed at the record's read ("Found, not fixed" 1): `tasks-db's printed backup 8600ddb4... is not its record's newest 8bf62d7d...`, where the record read was the first volume's, from before 3.1's restore.
2. With `rec` fixed, `4 5.2 w 5.1 h` on the same machines: exit 0.
3. After the break, `3` with the good bundle: exit 0.

The lines, from runs 1 and 2:

```text
PASS X 1.1 the application's two volumes read every 1h, keep 336, and the plan said both were defaults
PASS X 1.2 backup target set: the first backup of both volumes is one set (records, view volume and the tags at the target)
PASS X 1.2 and backup list prints one line for it: set 01a2717a-0f81-7f12-ba85-cf5b54e34272, with each volume's backup and no mark
PASS X X.t the real control plane ordered it and the real agent froze it: the agent's journal prints the milliseconds frozen for that run (330 ms), both backups at the target carry one time and one set= tag, and the control plane's decision reads "orders set run"
PASS X 2.1 backup now tasks-db prints both volumes, one time and each identifier, in the seconds printed (8 s, from the ask at 2026-12-13T22:16:15.804Z to one time 2026-12-13T22:16:15.946314488Z, set 01a2717a-62be-7d03-968b-e01757dfb80f)
PASS X 2.2 backup now --store prints the store's backup time and identifier, with no systemctl typed (ce1f4c875a09 taken 2026-12-13T22:16:32.816358087Z, 5 s; the path unit started the store's backup unit, which took the request)
PASS X 2.3 with the workloads held, backup now is refused [backup-now], and no backup is at the target after it (exit 2, P0526 naming tasks-db and tasks; the hold then lifted)
PASS X 3.1 the writer of Tn.2 across both volumes, a backup now, more writes, then volume restore of both to that backup: the counters are equal or one apart, and every pair at or before the stated time is back (198 and 198; 191 pairs by the time stated, 1191 written; the restore in 6 s)
PASS X 3.2 volume restore of tasks-db alone is refused, naming tasks-files (exit 2; the volume the same and nothing held)
PASS X 4.1 a changeset removes the server's call to its database and changes one setting, so the server starts again; its plan says the two volumes are no longer backed up together: the server fails to start, and within the seconds printed problems lists R0119 naming the database, that changeset, who wrote it and when (13 s; in place of R0102; written by owner at 2026-12-13T22:21:24.780Z)
PASS X 4.2 the call declared again: R0119 ends lifted, the application answers, and the next backup is one set (3 s to ready with nothing open; set 01a2717f-65f8-7808-981a-5a30139153cc by backup now)
PASS X 4.3 the call removed with the server left running: it stays ready and nothing opens, and the script prints that this is what the diagnosis does not see
NOT SEEN by R0119, in the plan's words: an application that stays ready while its requests fail: its port still answers, so nothing opens until it is started again and fails. The diagnosis reads the store alone: no lookup and no dropped connection on the node is read.
PASS X 5.2 the cost of a backup at the new default, from slice M, printed for the page (at rest: backup now 8 s; tasks-db 1576.5 KiB added of 48.6 MiB read in 4.0 s; tasks-files 0.7 KiB added of 0.0 MiB read in 7.9 s; added at the target 1577.2 KiB in all; frozen 281 ms; restic's largest resident memory 55.6 MiB; snapshots: tasks-db 104 MiB given, 0.0 MiB most used; tasks-files 104 MiB given, 0.0 MiB most used. After writes: backup now 8 s; tasks-db 4888.6 KiB added of 49.6 MiB read in 4.4 s; tasks-files 0.0 KiB added of 0.0 MiB read in 8.2 s; added at the target 4888.6 KiB in all; frozen 289 ms; restic's largest resident memory 70.9 MiB; snapshots: tasks-db 104 MiB given, 0.0 MiB most used; tasks-files 104 MiB given, 0.0 MiB most used)
PASS X X.w the writer of Tn.2 across the application's two volumes during a set's run, at backup_every 1m declared on tasks-files: in the two backups the first counter equals the second or is one ahead (6220 and 6220)
PASS X 5.1 the node rebooted: every instance is back, no volume is frozen, and the next backup is one set
PASS X X.h with the application's workloads held no run is ordered and nothing new is at the target; lifted, the next run is one set
SKIP X 6.1 nothing is left on either machine that the script made: the script does not take the install, the application or the target away; the machines were made for this run, so give them back by deleting them
```

4.1 also passed in run 1, in 12 s. Run 3's 3.1: `(511 and 510; 494 pairs by the time stated, 6411 written; the restore in 461 s)`. The restore waited 455 s for room on the node: see "Found, not fixed" 2.

On the laptop, with `NEXTGEN` unset: `scripts/precheck.sh scripts/release-13.d/machines.sh` printed `PRECHECK PASS`, and `gofmt -l cmd internal` printed nothing.

### The break

The freeze taken out of the node's binary: in a scratch copy of the tree, `internal/agent/agent/backup.go` line 728, `if err := volume.Freeze(v.dir, v.dev); err != nil {`, became `if err := error(nil); err != nil {`. The bundle's `bin/nextgen` was replaced by a binary built from that copy and `SHA256SUMS` was made again. Step 3 with that bundle, on the same machines:

```text
   restored in 6 s, ready 18 s after the command began; tasks-db holds 1 to 2389 (written first), tasks-files 1 to 2396 (written second)
FAIL in step "3.1 the writer across both volumes, a backup now, more writes, then volume restore of both to that backup": the second counter 2396 is ahead of the first 2389 by 7: the volumes did not come back from one instant
```

Restored: step 3 again with the good bundle passed (run 3 above). The tree's `backup.go` reads `sha256:9e348a8c6daa6104ea7a7881ed099e80e7bf38eaba18d109a781d86e05b1a000`, as before the break. The scratch tree was removed.

### Slice M: sentences for the application page's "What it costs"

On the documented machine (2 CPUs, 2 GiB), with the application's two volumes backed up together every hour, measured once at rest and once after writes:

- A run of the set took 8 s from the ask to both backups at the target. The database's volume took 4.0 to 4.4 s and the files volume, which holds almost nothing, 7.9 to 8.2 s: by the order of the agent's lines it is read after the database's, and its seconds count from the run's start (inference).
- Both volumes were frozen for 281 ms and 289 ms. A write to either waits that long once an hour.
- restic's largest resident memory was 56 MiB at rest and 71 MiB after writes, beside what the install already uses.
- The run reads the database's whole volume, 49 to 50 MiB here, and adds only what changed. With no request made in the minutes since the run before, it added 1.5 MiB. After 200 new tasks of 800 bytes each, it added 4.8 MiB. The files volume added under 1 KiB. An hour of real use adds what that hour changed: at 336 backups kept, the target holds two weeks of them.
- Each volume is given a snapshot of a tenth of its size, at least 64 MiB, 104 MiB for a 1 GiB volume, taken from the volume group while the run reads. Its use stayed near 0 MiB, read every 0.1 s, since nothing was written during the reads.

### Found, not fixed

1. **`nextgen get volume_backup NAME` gives the old record after a restore.** A restored volume is a new volume with the same name, and both volumes' `volume_backup` records stay live with that name. On the node, after 3.1's restore, `nextgen get volume_backup tasks-db --tenant home --field newest` printed `8bf62d7d4465f085d062d982adcd5868812a88a4ce658988acc75bfbfbc1a7bf` from before the restore, while `nextgen view volume tasks-db --tenant root/home` printed the new volume's `newest 8600ddb44dc7...`. `nextgen list volume_backup --tenant home` listed two live records named `tasks-db` and two named `tasks-files`. The script now reads the record by the volume's identity.
2. **A restore that waits for room says so only in the agent's journal.** Each restore sets aside the copies it replaces, and nothing removes them. The node's volume group is the 8 GiB disk `install --data` was given. With the application's two 1 GiB volumes, the third restore left no room. `volume restore` waited with no line, and `nextgen problems --tenant root/home` listed only R0113 on both held workloads. The agent's journal said: `volume home/tasks-files (01a2718b-e7bd-7e51-a957-d0d51995e484): waiting: no room to make it: the volume group nextgen has 1020 MiB free, and the volume needs 1024 MiB; nothing was made, and this node tries again every 2s until there is room`. I removed the two oldest copies with `lvremove`, as the page says ("It is kept until you remove it"), and the restore finished 461 s after it began. With its 10-minute timeout it would otherwise have exited 6. The page could say that each restore of the application keeps 2 GiB on the node.
3. **`backup target set` still says to run `systemctl start nextgen-backup.service` to back the store up now** (`internal/cli/backuptarget.go:205`), though `backup now --store` does that.

### Limits

- One machine size, one network, one run of each step; three runs in all, on the same two machines, and never one whole invocation that passed (see "Results").
- 3.1's writer writes plain files, not Postgres. The database is checked after the restore only by the workloads becoming ready.
- 5.2's snapshot use and memory are read every 0.1 s, so a peak shorter than that is missed. The at-rest run came minutes after the run before it, not an hour.

### Not verified

- One whole invocation of the group on fresh machines with the final script. It would take about 25 minutes on two new VMs.
- `backup list`'s marks and `--all` on a machine; a restore by `--from ID` or `--only` on a machine.
- The path unit under a request made while a store backup is under way.
- R0119 on a server that is not started again (4.3 shows only that nothing opens).
- An independent check: it comes with the set check on two machines.

### Decisions, each new: for the owner to overturn

1. **2.x, 3.x, 4.x and 5.2 run before w and h** (script), since those change the period and the hold.
2. **4.2's next backup is taken by `backup now`** (script), not waited for at the hourly default.
3. **5.2's figures come from a 0.1 s sampler in the script** (script), not from `measure-app.sh`'s states.
4. **4.1 changes `MAXIDLECONNECTIONS` from 4 to 3** (script) so that the server starts again with the call removed.
5. **`rec` reads the record whose `volume` is the volume now named** (script), where the CLI gives the first.
6. **On a rerun of 3 on the same node, the oldest set-aside copies may be removed by hand** (operator action, run 3), as the page allows.

## Build log: a set after a restart

A fix from the independent check of a backup set on two machines, built on `adb9e3a` (the set's period in the plan, the bundle outside a repository, the third walk). On this computer with fake nodes; no machine. No seed or protocol change.

### The defect

`controller:backups` formed a set only when the node's protocol was known and at 17 or above. It reads the protocol from the node's session in memory (`Registry.Protocol`, slice T1), and the registry is empty when the server starts. So a run decided between the server's start and the node's session coming back was ordered for each member alone. On real machines the check saw this twice. A `backup now` asked as soon as the restarted server answered gave two backups 4.3 s apart, a writer's counters 153 apart, and the command printed "not one instant". A run that fell due while the server was down gave two backups 20 s apart. The next run was a set again. A raise restarts the server, so each raise could break the one-instant claim for one run.

A second finding, D1, in words: when one member's run failed, `nextgen backup now` printed that member's failure and then `one time: ..., for every volume`.

### What was built

- **No run while the node is unheard** (`internal/controllers/backups.go`, `backupVolume`). A node is unheard when it has had no session since this control plane started, so its protocol is not known. The set is now found when the protocol is not known, as well as when it is 17 or above. When the set has more than one member and the node is unheard:
  - the volume is taken at the set's period, the shortest among its members, as before the restart;
  - the lead and member roles (`FindSetPart`) are not worked out, since they depend on the protocol;
  - a run that falls owed, by its period or by an ask, is not ordered, alone or as a set. Explain says why: `waiting volume t3/fast: a run is owed, and node fake-a has had no session since this control plane started: no run is ordered, alone or as a set, until it opens one, since its protocol decides whether the set fast, slow is backed up as one run`. The wait ends with a change to `node.session`. Its due time stays as a second wait, for R0307.

  Everything else goes on as before while the node is unheard: a run in flight is taken or fails, a hold withdraws it, and R0307 opens by its rule. Once the session opens, the controller decides as it did before the fix: one set run at 17 and above, each member alone at 16 and below. A volume in no set, or alone in its set, is not changed.
- **The controller is invoked again when the session opens, by what already exists.** `nodeProtocol` declares the observation `node.session` (`sessions`) on each call. A session that opens calls `placeableChanged` in `internal/session`, and that calls `SessionsChanged`, which invokes every pair that observed `sessions`. Observations are cleared at the start of each invocation and declared again while it runs, so a wakeup is not missed. No line was added for this, and no due time.
- **D1** (`internal/cli/backupnow.go`, `printAskResult`). `one time: T, for every volume` is printed only when every volume named has a backup of that time. When one or more runs failed and the rest share one time, the line is `one time: T, for t1/files only; t1/db has no backup of that time` (`have` for more than one). `not one instant` is not changed.
- **T.10** (`scripts/release-13.d/set.sh`), after T.9 and before `T status`, on the server without the test period. Two sets on fake-a are used: t3's `fast` and `slow` (1m and 2m, from T.3) and t1's `files`, `db` and `cache` (default hour). The step:
  1. waits until no run is in flight on either set, and for t3's next set when fewer than 15 s are left before its due time;
  2. stops fake-a, then the server, and starts the server again on the same store;
  3. asks `backup now db --tenant t1 --timeout 180s` as soon as the server answers;
  4. waits until 3 s past t3's due time, so a run of t3's set is owed by its period and one of t1's by the ask;
  5. checks that no `orders run` and no `orders set run` was decided for any of the five volumes since the restart, that the ask is still waiting and was not refused, and that explain of `fast` gives the wait above;
  6. starts fake-a again and waits for the ask. It must end 0 with `one time: ..., for every volume` and no `not one instant`;
  7. checks that each set has exactly one `orders set run` and no `orders run` since the restart, and that both records of t3 and all three of t1 name one set.

  The PASS line also says whether a decision of `controller:backups` was held by its decision budget (C0103) in the wait, which explains how long the ask took (see "The ask's 30 s" below). A new Python helper in the script, `left T PERIOD-S`, gives the seconds left before T plus the period.
- **N.8** (`scripts/release-13.d/now.sh`), after N.7. The fake node's `DIR/backup-script` fails db (`volume t1/db failed:the disk is full`), and `backup now db --tenant t1` must exit 1. It must print db's failed line and `one time: T, for t1/files only; t1/db has no backup of that time` with files's time, and must not print `for every volume`.

### Differences from the brief, and why

- **No delay was added to the fake node.** The fake node's process is stopped before the server and started again after the due time (`fake_down`, `fake_up` in the script), so the server knows no session of it until then. `internal/fakenode` is not changed.
- **No due time while unheard.** The brief allowed a short one if nothing invoked the controller when the session opens. The session's opening already invokes it, through the observation that `nodeProtocol` declares. The cost at rest is nothing: an unheard node adds no wakeups.
- **T.10 shows both causes in one step,** a run owed by its period (t3) and a run asked (t1), where the brief named either.

### Shortcuts

- **While the node is unheard, the volume takes the set's period** even if the node will turn out to be at 16, where each volume takes its own. No run is ordered meanwhile, so this changes only the due time that R0307 and explain read. On an unheard node held to 16, R0307 can open a period early for the member with the longer period.
- **A node that never comes back** keeps every member of a set unordered. R0307 opens by its rule, and R0117 is open on the node's workloads. Before the fix, each member was ordered alone to a node that could not take the order.

### Pins

No seed or protocol change. `nextgen debug seed --check`: `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`. `nextgen debug protocol --check`: `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`. These are the pins given in "Build log: the set's period in the plan, and the bundle outside a repository". No file under `internal/kinds`, `internal/release` or `internal/nodeproto` changed.

### Results

Each run was on this computer, under the lock `laptop-timed`, one take for each, with `NEXTGEN` unset.

`bash scripts/release-13.sh T N`, three runs: one after the fix, the break's (below), and one after the budget note was added to T.10. The first and the last ended `PASS release 13: groups T N`, exit 0. T.1 to T.9 and N.1 to N.7 passed in both, with the same lines as in their build logs; T.4 found 3 refusals in 10 aimed holds, then 1 in 10. The last run's new lines:

```text
PASS T.10 the control plane started again with fake-a away, a set's run due and a backup now asked at once: no member is ordered alone before fake-a's session is back; then exactly one set run for each set, and both records name one set (no order in the 62 s from the restart to fake-a's return, which passed t3's due time by 3 s; the ask held and not refused, explain: "... has had no session since this control plane started: no run is ordered, alone or as a set, until it opens one"; fake-a back: t1 in set 993b8367, t3 in set 270089d7, each ordered by one decision and none alone; backup now ended 0 30 s after fake-a was started, one time 2026-12-13T22:49:06.283705Z; a decision of controller:backups about db for 29965 ms held by its decision budget, C0103)
PASS N.8 one member's run fails: the command prints its line, and the one time only for the volumes that have a backup of it ("one time: 2026-12-13T22:50:04.756271Z, for t1/files only; t1/db has no backup of that time", exit 1)
PASS status reads undeclared_reads 0
PASS group N
PASS release 13: groups T N
```

In the first run T.10 printed `no order in the 61 s from the restart ...` and `backup now ended 0 31 s after fake-a was started`, with no note on the budget, and N.8 printed the same words with its own time. After the last run, only the words of the note changed, to `controller:backups's decision about db held 29965 ms by its decision budget (C0103)`. The precheck's run of `set.sh` ran the changed script (below).

The other runs:

- `bash scripts/backup-restore.sh`: `PASS all steps`, 11 PASS lines.
- `bash scripts/one-application.sh X R`: `PASS one application: groups X R`, 13 PASS lines and 3 SKIP lines for machine steps (R.2, R.3, R.7).
- `bash scripts/controllers.sh`: 47 PASS lines, last line `PASS`.
- `go test ./internal/controllers/`: `ok`.
- `bash scripts/precheck.sh scripts/release-13.d/set.sh`: build, vet, imports, `stage1`, `stage1-symlink` and `set` each passed, then `PRECHECK PASS (logs removed)`. Its run of `set.sh`, of the script as handed back, printed T.10 with the note's last words:

  ```text
  PASS T.10 ... (no order in the 62 s from the restart to fake-a's return, which passed t3's due time by 3 s; ...; fake-a back: t1 in set e09575d9, t3 in set 8b6e3b82, each ordered by one decision and none alone; backup now ended 0 30 s after fake-a was started, one time 2026-12-13T23:01:43.389272Z; controller:backups's decision about files held 29947 ms by its decision budget (C0103))
  ```
- `nextgen debug seed --check` and `nextgen debug protocol --check`: ok, with the pins above. `gofmt -l cmd internal` printed nothing; `go vet` of the two packages changed passed.
- `shellcheck`: `set.sh` gave 11 findings before the change and 11 after, `now.sh` none before or after.

### The ask's 30 s

In the first run of T.10, the ask ended 31 s after fake-a was started, though the set run was ordered at fake-a's welcome and its backups were taken 30 ms later. A scratch reproduction with one set on a fresh server ended 0.4 s after fake-a's welcome, with fake-a away 5 s and again with it away 62 s. A second run of group T, with T.10 copying the server's log, gave the cause. At fake-a's welcome:

```text
controller:backups: volume t1/files: orders set run 4ecc08da on node fake-a, of volumes files, db, cache; for a backup now asked by owner
warning[C0103] controller:backups: a decision about files (...) is held by its decision budget until 166989 ms on the running clock, in 29958 ms: its 20 newest decisions about the object were made from 54824 ms
controller:backups: volume t1/cache: run 4ecc08da made backup ... in set 4ecc08da, which the target lists
controller:backups: volume t1/db: run 4ecc08da made backup ... in set 4ecc08da, which the target lists
... 30 s ...
controller:backups: volume t1/files: run 4ecc08da made backup ... in set 4ecc08da, which the target lists; set run 4ecc08da ends
```

T.1 to T.9 make many decisions about t1's volumes at test periods of seconds, so the write budget held the next decision about one of them: in this run the lead's, which takes its result and ends the set run, and in the last run of T and N db's, which takes db's result. The ask waits for every member's record. This is the budget working as built, from the test's own history, and not the fix: the fix orders at the welcome. T.10's PASS line now names the hold when there is one. The script was restored by copy after that run.

### Fix round

- **A1, a set's members ordered alone after a restart (medium).** Changed: `internal/controllers/backups.go`, as above. Shown by `bash scripts/release-13.sh T N`, T.10. Before the fix, as the break gives it (the wait taken out): `FAIL ... a run was ordered while fake-a was away: ... volume t1/files: orders run adb3bf56 on node fake-a; for a backup now asked by owner`. After: `PASS T.10 ...`, above.
- **D1, "for every volume" with a member failed (words).** Changed: `internal/cli/backupnow.go`, as above. Shown by the same command, N.8. Before the fix, with the original file: `FAIL in step "N.8 ...": the one time is said for every volume, with db's run failed`. After: `PASS N.8 ...`, above.

### The break

The brief's break, and D1's in the same run. In `backups.go` the wait was taken out with `unheard = false && !known`. In `backupnow.go` the file before the fix was copied back. The SHA-256 of the fixed files was recorded first. `bash scripts/release-13.sh T N` then passed T.1 to T.9 and N.1 to N.7, and failed at T.10 and N.8:

```text
FAIL in step "T.10 the control plane started again with fake-a away: no member is ordered alone": a run was ordered while fake-a was away: 1.816 controller:backups volume files: volume t1/files: orders run adb3bf56 on node fake-a; for a backup now asked by owner [update volume_backup files]
FAIL in step "N.8 one member's run fails: the one time is not said for every volume": the one time is said for every volume, with db's run failed: asked for a backup now of t1/db, ...
FAIL release 13: a group failed, above
```

Without the wait, `files` was ordered alone for the ask while fake-a was away, as the check saw on machines. Both files were restored from copies. Their SHA-256 matched again: `backups.go` `19bb6f5fbfc023109db45d5d1e5796d0b06e72e43747dcd4b7f0d04bd3b37730`, `backupnow.go` `820d69ba92f18a268cf3cb5f478a8bedd126ca4909dde81f96fd60955ff5dee8`.

### Limits

- **Fake nodes only.** No real node and no real restic: the check's run on two machines is not repeated.
- **A node at 16 after a restart** is not shown. By reading, it orders nothing until its session opens, then decides each member alone, as before the fix.
- **A set run in flight across a restart** is taken by the lead once the session opens, or counted failed after a period, as before the fix. By reading; not shown.
- One run of each script, and one break of T.10 (with N.8 broken in the same run).
- **The driver's table** in `scripts/release-13.sh` still says `T.1 to T.8` and `N.1 to N.7`. That file is outside this fix's files; its two lines should say `T.1 to T.10` and `N.1 to N.8`.

### Not verified

- A raise of the standing install, the case that matters. The fix is for that raise, and it has run only on this computer.
- A node whose session never comes back after a restart: R0307 opening on a set's members while no run is ordered.
- An ask that lapses while the node is unheard. It should end at its timeout with exit 6, as an ask to any node that does not answer does.
- A set on two nodes with only one of them back: by reading, the part on the node that is back is ordered, and the other part waits.
- D1's line with two members failed (`have`) and with every member failed. With every member failed, no one-time line is printed.

### Decisions, each new: for the owner to overturn

1. **While a node is unheard, a volume in a set of two or more orders no run, alone or as a set** (design). Only the order waits: its due time, R0307, a run in flight and a hold go on. The alternative was to treat an unheard node as 17. That is wrong for a node held to 16, which would be sent a set order its protocol does not have.
2. **No due time while unheard: the session's opening invokes the controller through its observation of `node.session`** (code). Nothing wakes at rest.
3. **While unheard, the volume takes the set's period** (code), as before the restart, though a node at 16 would take each member's own.
4. **Explain gives the wait in words, with `node.session` as the observation it ends on** (code). No decision is written for the wait.
5. **D1's words** (code): `one time: T, for A only; B has no backup of that time`, and no one-time line when no volume has a backup.

### Sentences for the ADRs and CONTEXT.md

- ADR 0006, first build: "A run of a backup set is ordered only once the node's protocol is known: after a control plane starts, the members of a set wait for their node's session to open, then are backed up as one run, and none is backed up alone in the meantime."
- CONTEXT.md: nothing.

### Invariants

- After a control plane starts, no member of a set of two or more is ordered a run, alone or as a set, before its node's session opens.
- Once the session opens at 17 or above, a run owed by the period or by an ask is one set run, ordered by one decision.
- `backup now` prints `for every volume` only when every volume named has a backup of that one time.

### The feature-table sentence

After the control plane restarts, a backup set's volumes wait for their node's session and are then backed up as one set, not one at a time; a backup asked in that window waits and gets one set. Shown on fake nodes.

### For the rewrite

- A decision that depends on what a node can do must wait until the node has said what it can do. Here the protocol lived only in memory, and "not known" was read as "below 17" after every restart. A rewrite should keep "not known" as its own state wherever a capability is read, and decide nothing that depends on it.
- A write budget can hold one member of a set and so delay the whole set's end. The set run here waited 30 s on one member's budget. The budget and the set were each built alone: a rewrite should count a set run's decisions once, or exempt the decision that takes a run's result.

## Build log: the demonstration whole, and the standing install's raise

Written by the supervisor, who ran both. Commit `2aeb8f1`: the tree with every slice, the fix of a set after a restart, and both pins unmoved.

### The demonstration, whole, in one run

`bash scripts/release-13.sh X` on two fresh test machines of the documented size, made for the run and deleted after it, with a bundle built from `2aeb8f1`: `PASS release 13: groups X`, 18 PASS, no FAIL, in 15 minutes from the machines' creation to their deletion. The lines, in the script's order: 1.1; the target made; 1.2, both halves; X.t, the volumes frozen 331 ms; 2.1, a backup now in 8 s; 2.2, the store's in 6 s with no `systemctl` typed; 2.3, P0526 under a hold; 3.1, a set restored with the writer's counters 588 and 588; 3.2; 4.1 and 4.2, R0119 opened and ended; 4.3, the call removed alone, which nothing sees; 5.2, slice M's figures; X.w, 6916 and 6916; 5.1, a reboot; X.h. 6.1 is a SKIP: the machines are given back by deleting them. Before this run the group had passed only in two parts.

The fix of a set after a restart, on a machine: after the group, the server was restarted and `nextgen backup now tasks-db` asked as soon as it answered. Both volumes were backed up in one set at one time, the command printed the one time "for every volume" and exited 0, and no decision since the restart ordered a run of one volume alone. One run. The backup's time was 30 s after the ask; why was not looked into here, and "Build log: a set after a restart" gives one cause it saw on fake nodes, the decision budget.

### The standing install's raise

The install ran release 12 with two applications' test data, six volumes, fourteen sandboxes and a backup target on a second machine. What was done, in order, with no manual step between:

1. Read before: its check passed, no diagnosis open, six volumes at "every 24h, keep 14", none frozen (a file made and removed in each within 10 s).
2. The store's own backup started and listed at the target, and a cold copy of the store's folder kept on the machine.
3. The stand's script run from this tree. The new build opened the release 12 store and carried it forward: one finalize entry, cluster version 13, no schema object added. Last stop clean, no failed entry, no undeclared read.
4. The applications' declarations applied again.

What was read after: fourteen of fourteen sandboxes kept, none new; the check passed, its visit count going on; no diagnosis open in any tenant; the agent welcomed at protocol 16 and then, restarted under its new unit, at 17; the request path unit active. The six volumes read "every 1h, keep 336": the apply wrote the new default, as "What the standing install should expect" says of a declaration applied again. Within a minute each application's two volumes were backed up as one set, the first frozen 278 ms, and none alone. The stale-backup diagnosis that an independent check saw open for seconds on a shortened period was not seen. A backup now of one application's set, and of the store through the path unit, each ended 0 on the install, and `backup list` shows the new sets above the earlier backups, marked alone. No volume was frozen after.

### Not done, and what stays open

- No restore was run on the standing install, of a set or of one volume.
- The three narrowings of the independent check stand as the build logs and the application page give them; one is fixed.
- A restore that waits for room on the node says so only in the agent's journal; `backup target set` still ends by naming `systemctl`; after a restore `get volume_backup NAME` gives the old volume's record.
- One raise, one machine, one run of each line.
