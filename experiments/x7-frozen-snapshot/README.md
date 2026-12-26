**Yes. On the documented machine (Ubuntu 24.04, kernel 6.8), the agent's own `lvcreate --snapshot` succeeds on a filesystem that `fsfreeze -f` has already frozen, and the filesystem stays frozen until `fsfreeze -u`. In 30 frozen runs over two volumes, the two snapshots held the same last counter every time; with no freeze, they differed by 2 to 8 lines, 94 to 231 ms, in 25 runs of 25.**

The cost is a stall for every writer on every member while the volumes are frozen. Two volumes stalled the writer for about a quarter of a second, four for about 0.6 s. A freeze is not undone by anything but `fsfreeze -u`. A run killed with `kill -9` after the freeze left both volumes frozen until the next thaw.

# X7: snapshots of two volumes at one instant, by a freeze

The question comes from [plans/release-13.md](../first-build/plans/release-13.md): decision 2 (one instant is made by a freeze), decision 3 (a freeze is always undone), slice T2's first step, and item 1 of "Not settled". Can the node freeze two mounted volumes, take an LVM snapshot of each with `lvcreate`, and thaw them? What does that cost a writer?

## What was run

**Machine.** One fresh VM: 2 vCPUs, 2 GiB of memory, a 20 GiB system disk and an empty 8 GiB data disk. Ubuntu 24.04.5 LTS, kernel 6.8.0-147-generic. LVM 2.03.16(2), library 1.02.185, device-mapper driver 4.48.0. `fsfreeze` from util-linux 2.39.3. Nothing of the build was installed.

**The group and the volumes, made with the build's own commands.**

- The group, as `install --data` makes it (`scripts/first/install`): `pvcreate -qq DEV`, then `vgcreate -qq --addtag nextgen.install nextgen DEV`.
- Four volumes, `a` to `d`, as the agent makes them (`internal/agent/volume/volume.go`): `lvcreate -q -y --type linear -L 1073741824b -n ngv-<id> nextgen`, then `mkfs.ext4 -q -m 0`, then `mount -t ext4 -o rw,nodev,nosuid,noatime,data=ordered,barrier=1,errors=remount-ro`, and a `data` folder in each.
- The snapshot, as the agent takes it (`internal/agent/volume/snapshot.go`): `lvcreate -q -y --snapshot -L 109051904b -n ngsnap-<id> nextgen/ngv-<id>`. That is the agent's room for a 1 GiB volume: a tenth of it, rounded up to 4 MiB.
- A snapshot is mounted as the agent mounts it: `mount -t ext4 -o ro,nodev,nosuid,noexec,noatime`.

**The writer.** A Python loop. It appends the line `<counter> <wall-clock ns>` to a file on volume `a`, `fsync`s, appends the same counter to a file on `b`, `fsync`s, and goes on as fast as the disk lets it. The four-volume run writes to `a`, `b`, `c`, `d` in turn.

**One frozen run.** Start the writer and wait 1 s. Start a watchdog that thaws every volume after 10 s. Then `fsfreeze -f` each volume, the agent's snapshot of each, and `fsfreeze -u` each, in that order. Stop the watchdog. Wait 1 s and stop the writer. Mount each snapshot read-only and read the last whole line of its file. The writer's longest gap comes from the live files: the longest time between two lines, over all files.

**The control.** The same, with no freeze: the snapshot of `a`, then the snapshot of `b`.

**Commands.** `run.sh` runs on the machine as root. Its arguments are the group's name and the data disk: here `nextgen` and `/dev/sdb`.

| run | command |
|---|---|
| setup | `run.sh setup nextgen /dev/sdb` |
| 1 | `run.sh frozen nextgen /dev/sdb` |
| 2 | `run.sh instant nextgen /dev/sdb 20`, then `run.sh control nextgen /dev/sdb 20`; later `control ... 5` and `instant ... 5` back to back |
| 3 | `run.sh four nextgen /dev/sdb 1`, twice |
| 4 | `run.sh kill nextgen /dev/sdb` |
| 4b | `run.sh fail nextgen /dev/sdb` (a snapshot that fails during the freeze) |
| 5 | `run.sh bind nextgen /dev/sdb 5`, then `bind ... 1` |
| last | `run.sh clean nextgen /dev/sdb` |

## Results

### Run 1: `lvcreate` on a frozen filesystem, nothing writing

| step | exit | ms | output |
|---|---|---|---|
| `fsfreeze -f` a | 0 | 32.5 | none |
| `fsfreeze -f` b | 0 | 40.1 | none |
| `lvcreate --snapshot` a | 0 | 131.1 | `Logical volume "ngsnap-a" created.` |
| `lvcreate --snapshot` b | 0 | 113.1 | `Logical volume "ngsnap-b" created.` |
| `fsfreeze -u` a | 0 | 9.2 | none |
| `fsfreeze -u` b | 0 | 6.8 | none |
| first freeze begun to last thaw done | | 341.9 | |

Neither `lvcreate` hung or refused. The watchdog never fired. Each `fsfreeze -u` returned 0, so each filesystem was still frozen after `lvcreate` had suspended and resumed its device. The `lvcreate` did not thaw it. Each snapshot mounted read-only with no journal recovery in the kernel log.

### Run 2: one instant

`first − last` is the last counter on `a`'s snapshot minus the last on `b`'s. "Apart" is the time between the two last lines' stamps.

| | runs | first − last | apart, ms | freeze, ms (median, worst) | writer's longest gap, ms (median, worst) | writes a second (median) |
|---|---|---|---|---|---|---|
| frozen | 20 | **0 in all 20** | 2.3 to 9.0 | 264, 404 | 262, 496 | 227 |
| control, no freeze | 20 | **−2 to −5 in all 20** | 94 to 231 | none | 53, 86 | 85 |
| control, at the full write rate | 5 | **−7 or −8 in all 5** | 100 to 115 | none | 20, 27 | 236 |
| frozen, straight after that control | 5 | **0 in all 5** | 2.4 to 3.1 | 272, 285 | 275, 284 | 221 |

With the freeze, the two counters were equal every time. The other allowed outcome, `a` one ahead because the write to `b` was the one held, was never seen. Without it, `b` was always more than one line ahead, since its snapshot came about one `lvcreate` later.

**The disk's rate moved.** The writer managed about 230 writes a second for most runs. For frozen runs 16 to 20 and all 20 of the first controls, it managed 57 to 103. That is why a second pair was run back to back at the full rate. In the slow stretch the freezes ran longer, 317 to 404 ms. Inference: other VMs on the same host were loading its disks.

**Where the freeze's time goes** (the 20 frozen runs, median): the two freezes 61 ms, the two snapshots 189 ms, the two thaws 15 ms. A snapshot under the freeze took 77 to 114 ms (median 95). A snapshot with no freeze took 128 to 236 ms (median 147), but most of those ran in the slow stretch.

### Run 3: the cost, with four volumes

| run | freezes, ms | snapshots, ms | thaws, ms | freeze in all, ms | writer's longest gap, ms | last counters |
|---|---|---|---|---|---|---|
| first (slow stretch, 80 writes a second) | 173 | 453 | 54 | 680 | 660 | 39, 39, 39, 39 |
| second (144 writes a second) | 165 | 394 | 52 | 611 | 587 | 76, 76, 76, 76 |

With two volumes the freeze was 244 to 404 ms. With four it was 611 to 680 ms. Each member adds a freeze of about 30 to 40 ms and a snapshot of about 100 ms. Inference: ten volumes would hold every writer for about 1.5 s on this machine.

### Run 4: a freeze that is never undone

The frozen run's first half ran in a process group of its own: the freezes, the snapshots, then a wait where the thaw would come. Its watchdog was a child in the same group, as a timer inside the agent dies with the agent. The whole group was killed with `kill -9` (the shell, the watchdog shell and two `sleep`s).

| what | seen |
|---|---|
| the writer, in the 15 s after the kill (past the watchdog's 10 s) | 0 bytes written |
| a `touch` on `a` from a new process | still blocked after 2 s |
| the next run's first step, `fsfreeze -u` of every mounted volume | `a` and `b`: exit 0, no output. `c` and `d`, never frozen: `fsfreeze: <mount>: unfreeze failed: Invalid argument`, exit 1 |
| after that thaw | the writer wrote 1256 bytes in 2 s; the blocked `touch` finished |
| how long the volumes stayed frozen after the kill | 17.1 s, which is when the thaw ran |
| the writer's longest gap | 20.1 s |
| snapshots left by the killed run | `ngsnap-a`, `ngsnap-b`; the script's next step removes them, as the agent's `CleanSnapshots` does at start |
| `fsfreeze -u` on a volume that is not frozen | `fsfreeze: <mount>: unfreeze failed: Invalid argument`, exit 1, every time |

A blocked writer is not lost. It goes on from where it was, once the thaw comes.

### Run 4b: a snapshot that fails during the freeze

Both volumes frozen, under the watchdog:

| snapshot | exit | ms | output |
|---|---|---|---|
| of `a`, with `ngsnap-a` already there | 5 | 26.6 | `Logical Volume "ngsnap-a" already exists in volume group "nextgen"` |
| of `b`, with no free extents in the group | 5 | 22.5 | `Volume group "nextgen" has insufficient free space (0 extents): 26 required.` |

Both refused at once, before suspending anything. The thaws then ran, and the whole freeze was 118 ms.

A first try at the no-room case asked for `-L 64g` in a group with about 4 GiB free. It succeeded: `lvcreate` printed `Reducing COW size 64.00 GiB down to maximum usable size <1.01 GiB.` and made the snapshot. A snapshot is cut down to its origin's size, so a larger `-L` is no way to run out of room. The case was run again with a filler volume taking every free extent.

That stray `ngsnap-b` was still there for the first run of run 5. The run's `lvcreate` for `b` refused with "already exists", and the reader then read the stale snapshot: `b` was 59 lines ahead, from a file 16.6 s older. That run is left out of the table below. It shows why the agent refuses a snapshot that is already there (`CleanSnapshots`, and the check in `Snapshot`).

### Run 5: a writer through a bind mount

Each volume's `data` folder was bind-mounted at a second path, and the writer wrote through those paths, as a sandbox's bind of a volume does. The freezes were taken on the volumes' own mount points.

| runs | first − last | freeze, ms | writer's longest gap, ms |
|---|---|---|---|
| 5 | 0 in all 5 | 253 to 283 | 253 to 281 |

A freeze of the volume stops writes through a bind of it, because both paths are one filesystem.

## The answer

On Ubuntu 24.04 with kernel 6.8.0-147, `lvcreate --snapshot` does not refuse or hang on a filesystem already frozen with `fsfreeze -f`. Its own suspend leaves the filesystem frozen, and `fsfreeze -u` thaws it afterwards. Freeze every member, snapshot every member, then thaw every member. That gave two snapshots holding the same counter in 30 frozen runs of 30, and four in 2 of 2. The control with no freeze was off by more than one line in 25 of 25. The cost is that every writer on every member waits for the whole freeze: median 264 ms for two volumes, worst 496 ms; 611 to 680 ms for four. That is against 15 to 86 ms for the plain snapshots' own suspend. A freeze outlives the process that took it. Only a thaw ends it.

## What T2 should take from this

- **The order, as decision 2 has it, works.** Read the time. Check the room for every member. Arm the watchdog. Freeze each. Snapshot each. Thaw each. Disarm. Only then wait for the snapshots' devices and mount them. The snapshots are about 70% of the freeze, so nothing else belongs between the first freeze and the last thaw. Leave udev, mounting and the `lvs` reads until after the thaw.
- **Check the room before the first freeze.** `lvcreate` refuses fast under a freeze (about 25 ms), so a refusal is safe. But a check first keeps the freeze out of the failure. Check with `vgs` figures, as the agent does now: `lvcreate` silently cuts a too-large `-L` down to the origin's size rather than refusing it.
- **The watchdog in the agent is not enough.** It dies with the agent, and a killed agent leaves the volumes frozen indefinitely. Every writer then stalls, here for 17 s until the thaw. The thaw at every start of the agent is the guard that ends it. *New: for the owner to overturn, design:* the agent's unit could also thaw every held volume when the agent stops for any reason (`ExecStopPost`), so a crash loop or a start limit does not leave the application frozen. The plan has a thaw only at the agent's start.
- **A thaw of a volume that is not frozen fails with `EINVAL`.** `fsfreeze -u` prints `unfreeze failed: Invalid argument` and exits 1. The thaw at start meets this for every volume on every start. It should count `EINVAL` as "was not frozen" and say nothing. Any other error should be reported.
- **The 10 s bound has room.** The freeze was 0.25 to 0.4 s for two volumes and 0.6 to 0.7 s for four. By inference, about 1.5 s for ten. Tn.1's printed milliseconds should be compared with these figures.
- **When a snapshot fails under the freeze:** thaw every member first, remove the snapshots this run made, and fail the whole set's run, since the instant is gone. Name the member and give LVM's words. For example: "the set's backup failed: the snapshot of volume X could not be taken while the set was frozen (LVM: Volume group "nextgen" has insufficient free space (0 extents): 26 required.); every volume was thawed after 118 ms; no snapshot of the set was kept". *New: for the owner to overturn, design:* the plan says what happens when there is no room before the freeze (Tn.4: nothing frozen, the others backed up). It does not say what happens when a snapshot fails during the freeze. This proposes the whole set fails.
- **Tn.2's check should accept "equal or the first one ahead",** as written, although only "equal" was seen. Its break, the freeze taken out, showed the second volume ahead by 2 to 8 lines here, so it will fail as the plan expects.
- **A stale `ngsnap-` snapshot must never be read as this run's.** Run 5's discarded first run read a 16 s old one. The agent's existing refusal of a snapshot already there must stay ahead of the freeze.

## Not run

- **A kill during `lvcreate` itself**, which could leave the device-mapper device suspended rather than the filesystem frozen. `fsfreeze -u` would not end that; `dmsetup resume` would. A kill between the freezes and the first snapshot was not run either. Inference: it leaves the volumes frozen and no snapshot.
- **The watchdog firing.** No step hung, so the 10 s thaw was never needed. Only its absence, in run 4, was seen.
- **A real application** (Postgres) under the freeze, its own timeouts, or a writer inside a runsc sandbox. The bind-mount run stands in for the sandbox's path.
- **Ten volumes.** The figure above is extrapolated.
- **Another kernel or LVM**, thin volumes, a busy disk under a heavy writer, or a group near full of copy-on-write.
- **Reads during the freeze.** Only `stat` was used on frozen files.
- **Each case once or a few times**, on one machine size, whose disk rate moved during the runs.

## Inference, marked as such

- **Why `lvcreate` works on a frozen filesystem.** In recent kernels (by my reading, from 6.6; not checked against the source), a filesystem's freeze can have two holders: user space (`FIFREEZE`) and the kernel (a device-mapper suspend). Each thaws only its own hold. Inference: `lvcreate`'s suspend added the kernel's hold and its resume dropped it again, leaving user space's. That fits what was seen: `fsfreeze -u` still had a freeze to undo after each `lvcreate`. On a kernel without freeze holders the outcome could differ. Not run. **Corrected on 25 December 2026:** the two share one count, by the source ([x9](../x9-frozen-set/README.md)).
- **Why "first one ahead" never appeared.** The writer spends most of its time in `fsync`. Inference: when `a`'s freeze starts, the writer finishes its write to `b` and then blocks on its next write to `a`. So `b` already holds the same counter when it is frozen about 30 ms later.
