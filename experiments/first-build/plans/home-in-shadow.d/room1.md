# Build log: room1, a restore with no room says so, and the copies set aside are listed and removed by one command

Built on `5eaa2d8` (release 13 closed). No seed, code, kind or protocol change.

Found in release 13's run on machines ("Build log: X, the demonstration's remaining lines, and M", found, not fixed): a restore that waits for room on the node said so only in the agent's journal, and each restore keeps the copy it set aside, so the third restore of the application's two volumes filled an 8 GiB disk and waited 455 s until two copies were removed by hand with `lvremove`.

## What was built

- **The wait says why** (`internal/cli/volumerestore.go`).
  - The node already reports a failed restore run with its words: the agent's room check before it makes a volume (`noRoomError` in `internal/agent/agent/volumes.go`: `no room to make it: the volume group G has F MiB free, and the volume needs N MiB; nothing was made, and this node tries again every 2s until there is room`), or lvcreate's `insufficient free space`. `controller:backups` already writes those words into the new volume's `volume_backup` record as `last_error`. Nothing new is sent or stored.
  - While the restore waits for each volume to be made, a `last_error` with those words is printed at once, and again only when the words change. Any other reason is printed every 30 s, as before.
  - The line names the node and the volume, gives the node's words, and gives the commands that free room: `node N has no room to make volume NAME (ID) from backup B. The node said: ... To free room, on node N as root: `nextgen volume aside list` lists the copies set aside there with the room each takes, and `nextgen volume aside remove NAME` removes one; this restore goes on by itself once there is room, the workloads held until then`.
  - The plan's room line and the restore's last lines name `nextgen volume aside list` and `nextgen volume aside remove` in place of `sudo vgs` and `lvremove`. The last line keeps the words `kept until a person removes it on its node`, which group R of `scripts/one-application.sh` checks.
- **`nextgen volume aside list | remove`** (a new `internal/cli/volumeaside.go`, dispatched from `cmd/nextgen/main.go`). It runs as root on the node, as `nextgen backup list` does, with the install's own credential. The volume group comes from `/etc/nextgen/agent.env` (`NEXTGEN_VOLUME_GROUP`), or `--volume-group`. It runs `lvs`, `vgs` and `lvremove` itself.
  - `list` prints each logical volume named `ngv-aside-...`, oldest first, then the group's free room and size. For each copy: its size; the volume, tenant and identity it was, read from the store by identity; its label; and when it was set aside, which is the commit time of the store's revision that retired the volume. A copy the rule below would refuse says why under its line.
  - `remove NAME...` removes the copies named. `remove --older-than D` removes those whose store time is older than D. A copy whose time this store does not know is kept and said. Each prints `removed G/NAME: ...` and `free room in volume group G now: F MiB of S MiB`. `--plan` prints `would remove ...`, the room it would free, and `nothing was removed: this is the plan (--plan)`.
  - Nothing expires by itself: no controller or timer removes a copy.
- **How it tells a copy set aside.** A name is removed only when all of these hold. Anything else is refused with its reason, and when any name given is refused nothing is removed and it exits 2.
  1. It is a logical volume in this node's volume group now, as `lvs` lists it. `NAME`, `VG/NAME` and `/dev/VG/NAME` are read; another group is refused.
  2. Its name is `ngv-aside-` followed by a volume's identity, in the form the identity prints.
  3. LVM says it is a plain logical volume: its first attribute is `-`, so it is not a snapshot or the origin of one. It is not open: its sixth attribute is not `o`, so no mount in any namespace and no process holds it.
  4. The store holds no volume of that identity that is live or being deleted. Either the store says the volume is retired (deleted, and set aside by its node), or the store holds nothing of that identity (a copy set aside under an earlier store). An identity that is another kind is refused, and so is a read of the store that fails for any reason other than not found.
  5. The credential reads the root tenant, so a volume of any tenant is seen, and an identity hidden from a narrower credential is not taken for one the store does not hold.

  What it removes is the logical volume `lvs` listed under the name given, by `lvremove -y` without `--force`. lvremove itself refuses an open logical volume.
- **`scripts/restore-room.sh`**, on one real node named by `ROOM_SSH`. Without it, the script prints SKIP for each line, naming the variable. The backup target is restic's rest-server, pinned by SHA-256, on the node's loopback with TLS and a generated password. It is declared by a changeset as `scripts/raise-rehearsal.sh` declares it, since `backup target set` refuses a target on the node itself. The volume `room-data` is a quarter of the group plus 64 MiB, so the group holds three copies of it and not four. The steps are in the script's header.

## Pins

No seed or protocol change. `nextgen debug seed --check`: `ok sha256:bf954081563a77c1fcd6487ee57117bc92a9666dca636816141fc1a57596ba2f`. `nextgen debug protocol --check`: `ok sha256:4c1663d1493556954652ad55d9dddde365725dcf2f7b8300affaf7262ef0c833`.

## Results

Laptop runs were on this computer, under the lock `laptop-timed`, one take for each, with `NEXTGEN` unset.

- `bash scripts/one-application.sh R`, first run: `FAIL in step "R.4 the restore: held, made again, lifted, with no backup ordered between": output lacks "kept until a person removes it on its node"`. The restore's last line had been reworded. The new line keeps those words, and the second run ended `PASS one application: groups R`: 8 PASS lines and 3 SKIP lines for machine steps (R.2, R.3, R.7).
- `bash scripts/release-13.sh L`: `PASS release 13: groups L`, with L.1 to L.5 and group R's lines.
- `bash scripts/precheck.sh scripts/restore-room.sh`: see "The precheck" below.
- `nextgen debug seed --check` and `nextgen debug protocol --check`: ok, with the pins above. `gofmt -l cmd internal` printed nothing. `go vet` of the two packages passed for darwin and for linux/amd64. `shellcheck scripts/restore-room.sh`: no findings.
- Without `ROOM_SSH` the script prints `SKIP room 1` to `SKIP room 5`, each naming the variable, and exits 0.

On one fresh test machine: Ubuntu 24.04 amd64, 2 CPUs, 2 GiB, a 20 GiB system disk and an empty 8 GiB data disk. The bundle was built from this tree; the binary's SHA-256 began `a2bc6481fe8d5852`. `bash scripts/restore-room.sh`, one run, exit 0, `room: the steps ran: 1 23 4 5`:

```text
PASS room 1 two restores left two copies set aside, and volume aside list names both, oldest first, each with its size (2112 MiB), the volume and tenant it was and when it was set aside, and the group's free room as vgs reads it (1852 MiB)
PASS room 2 a restore with no room printed the node's words, 1 s after declaring again (within 30 s), with the group's free room and the volume's size, and the commands that free room
PASS room 3 remove --plan, and --older-than 1s --plan, removed nothing; remove of the oldest copy removed it alone and printed the room now free; the waiting restore finished 4 s later with no other command
PASS room 4 volume aside remove refused the live volume's logical volume, a hand-made ngv-aside- logical volume of a live volume's identity, and a name not on the node: each exit 2, its reason and "nothing was removed", and lvs the same after each
PASS room 5 the restored file's SHA-256 is the backup's (27b83b965011959d), not that of the file it held before the third restore (d009c021310e3826); 2 copies are still set aside
```

The figures:

- `install` took 17.9 s, and `install --data` gave a group of 8188 MiB. room-data was 2112 MiB.
- The first two restores took 6 s and 5 s.
- `volume aside list` printed each copy as `nextgen/ngv-aside-ID: 2112 MiB; volume room-data of tenant root/home (ID), labelled home/room-data; set aside 2026-12-14T02:16:33Z (10s ago)`, then `free room in volume group nextgen: 1852 MiB of 8188 MiB`.
- The third restore printed its room line once: `waiting for each volume to be made from its backup: node node-1 has no room to make volume room-data (ID) from backup B. The node said: no room to make it: the volume group nextgen has 1852 MiB free, and the volume needs 2112 MiB; nothing was made, and this node tries again every 2s until there is room. To free room, on node node-1 as root: ...`.
- `remove --plan` of the oldest copy said the free room would be 3964 MiB, and `remove` then printed `free room in volume group nextgen now: 3964 MiB of 8188 MiB`.
- Just before the third restore, `vgs` read 1640 MiB free, while the node then said 1852. The 212 MiB is a tenth of the volume, the size the agent gives a backup's snapshot. A backup of the volume restored second was likely running. This is inference: the script did not list the snapshot.

### The precheck

`bash scripts/precheck.sh scripts/restore-room.sh` passed once, before the last-line rewording, the order of `lookup`'s parameters and the one-line script change. It was run again on the tree as handed back: build, vet, imports, `stage1`, `stage1-symlink` and `restore-room` each passed, then `PRECHECK PASS (logs removed)`. Its run of `restore-room` printed SKIP, since no node is named on this computer.

## The break

In `volume aside remove`'s loop over the names given, the call to `asideWhy` was taken out. The existence check, `named`, was kept. The SHA-256 of `internal/cli/volumeaside.go` was recorded first: `1d811aa3ee07e6cb62e0b786859e4db9f5b1157d7000b884e26e1676a4887034`. A bundle was built with the change (binary `ffc12ee72c2d7157...`), and the file was copied back. Its SHA-256 matched again, and no `THE BREAK` mark was left in it.

`ROOM_BUNDLE=<that bundle> bash scripts/restore-room.sh 4` on the same machine put that binary in place and ran step 4. Step 4 was run on the scratch volume room-scratch (64 MiB, with its own workload) and on an 8 MiB logical volume that the script made by hand. It failed:

```text
   the live volume's logical volume: exit 1: volume aside remove: ngv-ID was not removed: lvremove: Logical volume nextgen/ngv-ID contains a filesystem in use.
   a hand-made ngv-aside- logical volume of the live scratch volume's identity: exit 0: removed nextgen/ngv-aside-ID: 8 MiB; volume room-scratch of tenant root/home (ID); when set aside: not known to this store
   a name not on the node: exit 2: volume aside remove: refused: ngv-aside-...: there is no logical volume ngv-aside-... in volume group nextgen on this node
FAIL in step "4 volume aside remove refuses what is not a copy set aside, on scratch made for the test": the live volume's logical volume: exit 1: ...; a hand-made ngv-aside- logical volume of the live scratch volume's identity: exit 0: removed ...
```

Without the test, only LVM's own refusal of an open logical volume kept the live volume, and a copy with a live volume's identity was removed. The good bundle was then put back (binary `a2bc6481fe8d5852...`), and `bash scripts/restore-room.sh 4 5` passed both steps again.

## Limits

- **One machine, one run.** One machine size and one disk. The target was on the node's loopback, not on a second machine.
- **One volume, not the application's set of two.** By reading, the line follows the first volume not made, so a second volume's line prints when the first is made.
- **lvcreate's own refusal (`insufficient free space`)** was not seen: the agent's room check came first.
- **`--older-than` ran only with `--plan`.** Removal by name ran.
- **After the run, one line of the script changed.** The third restore's output file is now made empty before the restore starts. This silences one `grep: ... No such file or directory` printed at the start of step 2. Not run again on a machine.
- Step 2's "within 30 s" is measured by the script reading the output once a second.

## Not verified

- A copy whose identity this store does not hold, such as one set aside under an earlier store. By reading, it is removed when named and kept by `--older-than`.
- A credential that cannot read the root tenant, which is refused before anything is removed. By reading.
- A copy that is open, such as one mounted by hand. By reading, it is refused, and `list` says why under its line.
- The standing install, and the application's two volumes.
- What is left outside this slice's files: `scripts/oneapp/hints/9.md` still says `lvremove` and `agent volumes`, and the overlay copy under `verify/attack/setcheck/_overlay/` keeps the old last line, as a copy of an older commit should.

### Found, not fixed

- `view volume` does not show the room wait. `PrintVolume` in `internal/cli/backups.go` prints `last_error` only when `failures` is above 0, and a failed restore run does not count a failure. The words are in the record. The fix is one condition: also print `last_error` while `made_from` is not the volume's `from_backup`.
- `nextgen problems` cannot show the wait without a seed change, since R0113's facts come from the seed.
- A plan cannot say beforehand that the node has no room without a field in the node's report, which is a protocol change.

## Decisions, each new: for the owner to overturn

1. **A copy set aside is removable when the store holds no live or retiring volume of its identity** (design). The brief said "that no stored volume's identity names". A retired volume is still a stored object, readable by identity, and every copy a restore or a delete sets aside is one. So "names" is read as "names as a volume that is live or being deleted". A copy whose identity the store does not know at all, such as one set aside under an earlier store, is removable too. The alternative, refusing any identity the store does not know, would leave such copies to `lvremove` by hand.
2. **The command reads LVM and the store itself, and needs no agent** (code). It runs `lvs`, `vgs` and `lvremove` as root on the node and reads the store with the install's credential. Nothing is added to the node protocol, the agent or the store, so the group's free room is still not known to the control plane.
3. **All or nothing on refusal** (code). When any name given is refused, nothing is removed, including the names that would pass.
4. **`--older-than` goes by the store's time** (code), the commit time of the revision that retired the volume. The agent keeps no time of its own for a copy, and LVM's creation time is the volume's, not the copy's.
5. **The room words are recognised by two phrases in the node's words** (code): the agent's `no room to make it` and lvcreate's `insufficient free space`. A change to either in the agent would silently put the restore's wait back to every 30 s, without the commands.
6. **No plan-time check of room** (design). The control plane does not know a group's free room: no node report carries it (`internal/nodeproto/schema.go`). Saying in the plan that the node will have no room would need a field in the node's report, a protocol change, which is release 14.
7. **`view volume` and `problems` do not show the wait** (scope). `view volume` prints `last_error` only when `failures` is above 0, and a failed restore run does not count a failure. That line is in `internal/cli/backups.go`, outside this slice's files. `problems` lists diagnoses, and R0113's facts come from the seed.

8. **The script's target is restic's rest-server on the node's loopback, declared by a changeset** (script). The brief allowed the second machine or the smallest thing that gives real backups. This needs one machine, not two, and the backups are real restic snapshots that the restores read.

## For the rewrite

- A node's words for a wait reached the store but were printed only every 30 s, among other reasons, so a person saw nothing for half a minute and then a line that did not say what to do. A rewrite should have the node report a reason as a code with its figures, so a client can tell "no room" from any other failure without matching words, and the control plane can know a group's free room before it plans.
- A copy that is kept "until a person removes it" needs a command to remove it that knows what is safe, built with the feature that keeps it. Here `lvremove` by hand was the only way for three releases, and the person had to tell a copy from a live volume by its name alone.
- A safe removal needs two facts from two places: what LVM says (plain, not open) and what the store says (no live volume of that identity). Either alone is not enough. The name prefix alone would take a copy made by hand of a live volume's identity, and the store alone would take a logical volume a process still holds.
