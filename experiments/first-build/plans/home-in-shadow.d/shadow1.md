# Build log: shadow1, the harness's next form, and three of its limits

The aim: run the home's services together on one machine and measure the whole, find how many one machine holds, and close three limits shadowb met in `scripts/shadow.sh`. Setup could not make the node its own backup target. The clean-up kept the copies set aside for a service's volumes, where its header said their data was deleted. `table` printed every row of a folder run more than once. The service folders, the rows and the summaries stay outside the repository; this log names no service.

Base commit `38a33a2`. No Go code, seed, kind or node protocol change. Changed: `scripts/shadow.sh` and this file, and one sentence each in `docs/an-application.md` and `AGENTS.md`.

## What was built

- **`together DIR...`.** Each folder is applied in its own tenant `root/sh-NAME`, as a service run does, with its secrets generated, one after another. For each, (a) starts and (b) answers run once. A service that does not start is recorded, its tenant emptied, and the rest go on. One that starts and does not answer is recorded and stays up. Then, after `SHADOW_IDLE` s at rest and over one more minute, the whole is measured:
  - the node's memory: total, used and available, from `free -m` and `MemAvailable`;
  - `memory.current` of the sandboxes' cgroup (`/sys/fs/cgroup/nextgen`) and of the server's, the agent's and the gateway's units, each with its `anon` part from `memory.stat`;
  - the RSS of the `runsc` processes, which sit in the agent's unit;
  - each workload's memory, as step (e) reads it;
  - the load average;
  - CPU busy over the minute: the node's from `/proc/stat`, and the units' and the sandboxes' from their `cpu.stat`;
  - the volume group's room used.

  One summary is printed, and one line is appended to the file `SHADOW_TOGETHER` names, kept outside the repository like `SHADOW_ROWS`. The services stay up.
- **`together --fill DIR...`.** The folders are added one at a time, in the order given. `SHADOW_SETTLE` s (default 30) after each starts, the node's `MemAvailable` is read. The run stops at the first service that leaves less than `SHADOW_FLOOR` MiB (default 300) available, and takes that service down again. It also stops at the first service that fails to start for room: R0106, R0108, or the node's words "no room to make it". A service that fails for another reason is recorded, and the rest go on. Then it prints `as many as one machine holds: N of the M folders given (...)` and the reason it stopped, measures the whole as above, and appends the summary. It fails when the whole has less than the floor available with the services it counted.
- **`together-down DIR...`.** Empties each folder's tenant with the service run's clean-up, below.
- **setup, the node as its own backup target.** This form is used when `SHADOW_TARGET_SSH` is the node's alias, or an alias with the same HostName. It does what `scripts/restore-room.sh` does:
  - restic's rest-server 0.15.0, its tarball checked against the pinned SHA-256, runs on `127.0.0.1:18444` with TLS (a certificate for IP 127.0.0.1, 30 days), `--append-only --private-repos` and a generated password, as the systemd unit `shadow-target`, enabled;
  - the secret `backup-target` is set in root;
  - `backup_target default` is applied as a changeset with the fields `backup target set` writes (protocol, address, credential, ca).

  `backup target set` refuses a target on the cluster's own machine by design, and that refusal was not worked round: the changeset is the way restore-room.sh and shadowb took. The store's own backup settings (`backup.env`) are not written.
- **The clean-up removes the copies set aside.** After the routes, workloads and volumes are deleted, it waits until `list volume` shows none of the tenant's volumes as anything but retired: by then the node has set each one aside. Then it removes the copies:
  1. it reads `volume aside list`;
  2. for each logical volume `ngv-aside-ID` on the node, it asks the store, with `nextgen get --id ID`, whether the identity is a volume of this tenant;
  3. it names only those to one `nextgen volume aside remove NAME...`.

  It then checks two things: `volume aside list` names no copy of the tenant, and every copy the list named before as another tenant's, or as no tenant's, is still in `lvs`. The second check reads the list's words and not the filter it checks. A clean-up that does not hold makes the node's half exit 3. The laptop counts it, says `N clean-ups that did not hold`, and exits 1. The clean-up before a run now stops the run when it does not hold; before, its output was thrown away. The header now says the volumes' data is gone from the node, and that the backups (d) took stay on the target, which nothing prunes.
- **`table`** prints the header and then the last row of each service folder, in the order of those rows. The row format is unchanged.
- Without `SHADOW_NODE_SSH`, every form prints SKIP and exits 0, the bare script included, so `scripts/precheck.sh scripts/shadow.sh` runs it.

## Results

One test machine, made fresh for this slice: Ubuntu 24.04, 2 GiB, 2 CPUs, a 30 GiB disk and an empty 16 GiB data disk. The bundle was built from this tree by `scripts/first/bundle.sh` (release 13, commit `38a33a2` plus the uncommitted script). The node was its own backup target. Every command ran with `NEXTGEN` unset, `SHADOW_NODE_SSH` naming the node and `SHADOW_SSH_CONFIG` the ssh configuration.

- `SHADOW_TARGET_SSH=<the node> SHADOW_BUNDLE=<bundle> bash scripts/shadow.sh setup`:

  ```text
     install: done in 0:17 (17.3 s: ...)
     the node is its own backup target, on its loopback: rest-server 0.15.0 (its SHA-256 pinned), append-only, TLS, a generated password, as the unit shadow-target; committed at index 1.12
  PASS shadow setup: the node is installed by the pages, with a place for volumes and a backup target
  ```

  Every `backup now` and `volume restore` below went to that target.
- `SHADOW_TOGETHER=<file> bash scripts/shadow.sh together A B C`, three of the home's services whose rows say "runs with a named change", each under 120 MiB at rest: an identity provider and a budget application, each with one volume, and a page server with no data. Exit 0. Each started (a 22, 29 and 19 s) and answered. The whole after 60 s at rest:

  ```text
     memory: 1902 MiB, 656 used, 1245 available (MemAvailable; free -m says 1245)
     the sandboxes' cgroup 145 MiB in all; the control plane's unit 21 MiB; the agent's unit 799 MiB; the gateway's unit 5 MiB
     each workload: ... 62 MiB of 128 MiB declared; ... 62 MiB of 256 MiB declared; ... 20 MiB of 64 MiB declared
     load 0.55 0.39 0.17; CPU busy over one minute at rest: the node 2.2% of its CPUs; of one core, the server 0.6%, the agent 2.4%, the gateway 0.0%, the sandboxes 1.2%
     volume group nextgen: 512 MiB used of 16380 MiB
  shadow together: 3 of 3 held; one summary appended; they stay up until: bash scripts/shadow.sh together-down DIR...
  ```

  This run came before the anon and runsc figures were added. The summary's two new columns hold `-` for it, and the header was rewritten by hand. The same three together in the break run below, with them: anon of the server, the agent, the gateway and the sandboxes 19, 35, 5 and 34 MiB, and `runsc` 37 MiB of RSS.
- `bash scripts/shadow.sh together-down A B C`: `shadow together-down: 3 tenants emptied, 0 clean-ups that did not hold`. The first tenant's line said `copies of others kept: 1`: the second tenant's copy, left by an earlier stopped run, was kept, then removed by its own tenant's clean-up. `volume aside list` after: `no copy set aside on node node-1`. The first try of this run hung for 180 s on the first tenant: `list volume` shows retired volumes, which the wait took for retiring. The wait was fixed and the run made again.
- `SHADOW_IDLE=30 SHADOW_FLOOR=1385 bash scripts/shadow.sh together --fill A B C`, exit 0:

  ```text
     A started; 30 s later the node has 1374 MiB available (the floor: 1385 MiB)
  as many as one machine holds: 0 of the 3 folders given (none), with 1431 MiB available at rest and a floor of 1385 MiB; it stopped because A left the node 1374 MiB available, below the floor of 1385 MiB, and was taken down again
  ```

  The floor was set high so that the stop would show on one 2 GiB machine. At the default of 300 MiB, the three would all have been held (the whole had 1245 MiB available with them).
- `SHADOW_IDLE=10 bash scripts/shadow.sh A`, one service run with a volume, while another tenant's copy was set aside on the node by a delete by hand. Exit 0, `shadow: 1 rows written, 0 of them fails`; (a) to (e) passed, then:

  ```text
     its copies set aside removed by volume aside remove: 2; copies of others kept: 1; free room in volume group nextgen: 16124 MiB of 16380 MiB
  ```

  `nextgen volume aside list` on the node then named one copy, the other tenant's, and none of the run's tenant. The two copies were the volume (d)'s restore replaced and the volume the clean-up deleted.
- `SHADOW_ROWS=<the rows> bash scripts/shadow.sh table`: 52 folders, one line each, from 65 rows. The folder run twice in this slice has three rows in the file and one line in the table, its last.
- `scripts/precheck.sh scripts/shadow.sh`: build, vet, imports, stage1, stage1-symlink and shadow each passed, then `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` printed nothing. `shellcheck scripts/shadow.sh`: no findings.

## The breaks

Each break ran from a copy of the script in a scratch folder with one change. The script in the tree was not edited for a break.

- **The room check taken out of `--fill`.** The `if [ "$av" -lt "$FLOOR" ]` block was replaced by a no-op. The same three folders with the same floor, 1385, and exit 1:

  ```text
  as many as one machine holds: 3 of the 3 folders given (...), with 1246 MiB available at rest and a floor of 1385 MiB; it stopped because every folder given was added, and the node stayed at or above the floor
  FAIL shadow together --fill: the node holds the 3 services it counted with 1246 MiB available, below the floor of 1385 MiB
  ```

- **The identity filter taken out of the clean-up.** The store test was replaced by `true`, so every copy on the node was named. First run, with the first form of the check, exit 0: the break was **not** noticed. That check took "the other tenants' copies" from the same filter, so with the filter gone it checked nothing. Also, the silenced clean-up before the run had removed the other tenant's copy. The check now reads the copies to keep from `volume aside list`'s words, and the clean-up before a run stops the run when it does not hold. Second run, with another tenant's copy set aside again, exit 1:

  ```text
  FAIL shadow A: the clean-up before the run did not hold:  the clean-up removed ngv-aside-..., a copy set aside that was not of root/sh-A
  shadow: 1 rows written, 1 of them fails, and 1 clean-ups that did not hold
  ```

  The good run above was then made with the fixed script.
- **The last-row test taken out of `table`.** Run on this computer against the rows file: 66 lines with the folder's two rows, where the script prints 54 lines with one.
- Setup's own target was not broken. Its proof is that `backup now` and the restores in the service runs went to it.

## Limits

- One machine, one size, one network, one run of each form. Memory is one reading after a short rest.
- `memory.current` of the agent's unit was 799 MiB with three services up. 707 MiB of it was file cache and 37 MiB anon: the image layers the agent pulled and unpacked are charged to its unit. `MemAvailable` counts that cache as reclaimable. The anon figures are what the processes hold.
- Each sandbox has a `runsc` parent of about 13 MiB of RSS, plus a small fd-parking process, in the agent's unit and outside the sandbox's cgroup. The sandboxes' figure leaves them out, and the summary gives their RSS apart. RSS counts shared pages in each process.
- "For room" is read from diagnoses R0106 and R0108 and from two phrases in the node's words and the apply's output. No start failed for room here, so that stop was not seen.
- The take-down in `--fill` and the clean-ups of `together` ran on the first form of the aside check. Only the service run and the last `together-down` ran on the final form.
- The node's own target holds its backups on the node and on the system disk, which only a test node may do. The store's own backup is not set (no `backup.env`).
- Not run: a `together` where a service fails to start, or starts and does not answer; `--fill` reaching the default floor; a folder run under `together` and then by a service run; setup run twice with the node as its target. By reading, the last prints "a backup target is declared already: kept".

## Found, not fixed

- `nextgen list KIND` shows retired objects: their state column says `retired`. The harness's wait first took them for retiring.
- A tenant's volume never placed on a node, deleted, may stay retiring. The clean-up then waits 180 s and does not hold. Not seen.

## Decisions, each new: for the owner to overturn

- Code: the copies of a tenant are those whose identity `nextgen get --id` says is a volume of that tenant, as the store has it. A copy whose identity the store does not hold is never named by the clean-up.
- Code: the clean-up's check of the copies it keeps reads `volume aside list`'s words: "of tenant T (" marks the tenant's own.
- Code: a clean-up that does not hold exits 3 on the node, and the run exits 1. The row is written first and unchanged.
- Code: the clean-up before a run stops the run when it does not hold. Before, it was silenced.
- Code: `--fill` takes down again the service that crossed the floor, so the whole measured is what the machine held with the floor kept.
- Code: the node's own target is the unit `shadow-target` on port 18444, enabled so that it survives a reboot of the test node, with a certificate of 30 days. restore-room.sh uses 18443 and 2 days.
- Design: the summary's units' memory is `memory.current`, with `anon` beside it, rather than `anon` alone.

## For the rewrite

- A check that reads its answer from the code it checks proves nothing when that code is removed. The first form of the clean-up's check passed with the filter taken out. A break run is what found it.
- The page cache of image layers is charged to the agent's unit. A measure of a node's agent needs `anon`, or it reads the cache of every image pulled as the agent's own memory.

## Sentences for the ADRs and CONTEXT.md

None needed.

## Invariants the step shows

- The clean-up removes only copies set aside whose identity the store holds as a volume of the tenant, and leaves every other copy on the node.
- `together --fill` never counts a set of services that leaves the node below the floor.

## The feature-table sentence

The harness runs services together on a test node and measures the whole, adds them one at a time until the machine's memory runs out, makes a test node its own backup target, and removes in its clean-up the copies set aside for a service's volumes; three small services together on 2 GiB left 1245 MiB available at rest.
