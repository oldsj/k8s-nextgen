**A freeze can be undone, without a reboot, after the agent or the small process that freezes is killed or stopped, and after `lvcreate` is killed at any of its calls. But not by a resume and a thaw alone: that order gave the application I/O errors. What a killed `lvcreate` had loaded into the kernel has to be dropped first (`dmsetup clear`), then the devices are resumed, then the file systems are thawed. So a small process may do the whole frozen part and kill an `lvcreate` at its deadline, with the agent watching it.**

Two members were frozen for 0.21 to 0.43 s, ten for 0.9 and 1.5 s. When the small process was stopped, writes were blocked for 10.01 to 10.18 s. When it is stopped and the agent is killed too, nothing ends the freeze until an agent starts again, and that agent has to kill whoever holds the lock. A timer of systemd closes that: with both of them stopped, or killed, writes were blocked for 9.52 to 9.60 s.

# X9: what undoes a freeze?

The claim to carry: a backup never blocks an application's writes for longer than 10 s, whoever is killed or stopped, and a set is called one instant only if every member was still frozen after the last snapshot was made. [x7](../x7-frozen-snapshot/README.md) showed that a freeze gives one instant, and that it outlives the process that took it.

## Why a freeze, and not one transaction

Read at the source, not run. LVM has no command that takes snapshots of several volumes: [`lvcreate --snapshot`](https://github.com/lvmteam/lvm2/blob/0b58c33cdc51d26087a6e69c2f19ed660a43e989/tools/command-lines.in#L1015-L1021) names one origin, and 2.03.16 [suspends, commits and resumes that one](https://github.com/lvmteam/lvm2/blob/v2_03_16/lib/metadata/lv_manip.c#L7025-L7063). The kernel's suspend is for one device. Holding several suspended by hand with `dmsetup` would block all I/O, which no thaw ends.

## The shape that was tried

`run.py` plays all of it. The agent's stand-in starts the **freezer** in a session of its own. The freezer's input is the lock file that every volume tool holds, and the stand-in then gives up its own hold, so the lock can be waited for. The freezer flushes each member (`sync -f`), then freezes, snapshots and thaws each, and writes one line into a file. Its deadline is 8 s after the first freeze began. The stand-in waits until 10 s, then kills the freezer's session and repairs. A stand-in that starts does the same repair first.

**The repair**, as it is after case 4:

1. `dmsetup clear` each device of the group that has a table loaded and not yet live.
2. `dmsetup resume` each suspended device, the ones underneath first. One that has no table yet refuses with "Invalid argument", which does no harm.
3. `fsfreeze -u` each mounted member until it says "Invalid argument".
4. `lvremove` each `ngsnap-` volume, `dmsetup remove` each device left of one, and both once more if something is left.

## The cases

Run on 25 December 2026 on GitHub's hosted runners, on a loop device: `ubuntu-22.04` (kernel 6.8.0-1077-azure, LVM 2.03.11) and `ubuntu-24.04` (kernel 7.0.0-1020-azure, LVM 2.03.16). In both, `dm_snapshot` is in the kernel's `linux-modules` package. A writer appends a counter to `a`, then to `b`, each with `fsync`, through bind mounts. "Gap" is its longest time between two acknowledged writes. After each case: no device suspended, nothing frozen, a new process can write, no `ngsnap-` left, `e2fsck -fn` clean, each acknowledged line on the disk. That held in every run of this table but one, which case 3 names.

| # | case | runs each | seen on 22.04 | seen on 24.04 |
|---|---|---|---|---|
| 1 | nothing goes wrong | 5 | counters equal in 5 of 5, each thaw exit 0; frozen 317 to 430 ms, median 363 | the same; 213 to 262 ms, median 230 |
| 2 | stand-in killed, and stopped, at three points | 1 | the freezer ended by itself, one instant; gap 311 to 539 ms | the same; 171 to 357 ms |
| 3 | freezer killed at three points | 1 | run failed, repaired; gap 24, 151, 339 ms. **With the first repair: I/O errors, see below** | run failed, repaired; gap 19, 98, 226 ms |
| 3 | freezer stopped at three points | 1 | run failed, repaired; gap 10,010 to 10,014 ms (10,176 at most with the first repair) | the same; 10,011 to 10,013 ms |
| 4 | `lvcreate` killed at each `ioctl` | 1 a call | 118 calls: as before the `lvcreate` after each | 117 calls: the same |
| 5 | both killed after the first freeze, stand-in started 1.5 s later | 1 | its start repaired, thawed after 10 ms; gap 1,538 ms | the same, 11 ms; 1,570 ms |
| 6 | another holds the group's LVM lock | 1 | refused after 24 ms, all thawed, run failed; gap 61 ms | 29 ms; gap 77 ms |
| 7 | 1 GiB written just before, with `sync -f` | 1 | frozen 311 ms, after a flush of 1.4 s; gap 3,551 ms | frozen 403 ms, after 4.2 s; gap 3,783 ms |
| 7 | the same, without | 1 | **frozen 3,823 ms** | **frozen 3,777 ms** |
| 8 | ten members | 1 | frozen 1,505 ms, counters equal | frozen 911 ms, counters equal |
| 9 | freezer stopped and stand-in killed after the first freeze, stand-in started 3 s later, as first drawn | 1 | **blocked for good**: no write in the 15 s that it was watched, and the new stand-in still waits for the lock | the same |
| 9 | the same, and the new stand-in kills who holds the lock | 1 | repaired; gap 10,010 ms | repaired; gap 10,013 ms |

Cases 10 to 12 were run on 26 December 2026 on a virtual machine of our own with the pair that Ubuntu 24.04 has: kernel 6.8.0-155-generic, LVM 2.03.16. Case 1 passed there too, 5 of 5.

| # | case | runs | seen |
|---|---|---|---|
| 10 | `lvremove` of a snapshot killed at each `ioctl`, and at each write of the metadata after the first suspend | 1 a call | 112 calls: undone after each, but some need a step more, see below |
| 11 | `lvextend` of a snapshot killed at each `ioctl`, and at the write of the metadata | 1 a call | 102 calls and the commit: undone after each; gaps under 0.6 s |
| 12 | the freezer and all of its tools, and the stand-in, stopped or killed; systemd's timer undoes it 9.5 s after it was armed | 1 each | stopped and stopped, at the first freeze, in an `lvcreate`, before the thaw: gap 9,539, 9,585, 9,576 ms. Killed and killed: 9,577. Killed and stopped: 9,594 and 9,524. The undoing itself took 38 to 76 ms |

**Case 7 is weaker than asked.** The script wants more than 900 MiB dirty when the freezer starts, and saw 228 and 882 MiB on 22.04, 889 and 742 MiB on 24.04, so its check failed four times. The writer's gap with `sync -f` is not the freeze: its own `fsync` waits behind the flush.

## Case 4, call by call

`strace -e inject=ioctl:signal=KILL:when=N` kills before the N-th call is made. The numbers are those of 24.04; on 22.04 each group is as long and starts one later. Also killed: the one write of LVM's metadata between the suspend and the resume, which is the commit.

| killed at | what is there | what the repair needed |
|---|---|---|
| 1 to 64 | at most the new volume, as a plain one | a thaw, `lvremove` |
| 65 to 82 | devices for the snapshot, some with no table; from 69 on, a table loaded for the origin; nothing suspended | also `clear`, and `dmsetup remove` of what is left |
| 83, 84, the commit | the origin suspended, the metadata without a snapshot | also `resume` |
| 85 to 97 | the origin and its `-real` suspended, **the metadata has the snapshot and the kernel has not** | the same, and `lvremove` a second time: the first exits 5 until the device with no table is gone |
| 98, 99 | the same, with `-real` live | `clear`, `resume`, `lvremove` |
| 100 to 117 | the snapshot, whole, in both | a thaw, `lvremove` |

So 35 calls, and the commit, need more than a resume, a thaw and `lvremove`. No call needs a reboot.

**What went wrong without `clear`.** A resume [switches to a loaded table](https://github.com/torvalds/linux/blob/v6.8/drivers/md/dm-ioctl.c#L1169-L1190). The one loaded for the origin points to `-real`, which has no table yet. In the first round, on 22.04, the freezer was killed while the origin was suspended, and the resume of the origin gave the writer "Input/output error". The volume could be neither written nor read until it was unmounted and its logical volume was deactivated and activated. Its acknowledged lines were still there. `lvchange --refresh`, tried as the one command that joins the two, did the same harm at call 69, and at call 65 it failed and left a device suspended. It is not part of the repair.

**A device with no table is not under `/sys/block`.** The second round missed such leftovers and stopped there. `dmsetup info` shows them.

## Cases 10 and 11: a snapshot's removal and its growth suspend the volume too

Both suspend the origin, so both can leave the application's writes blocked, and both have to be watched as the freeze is. The numbers are of the `ioctl` that the tool was killed before.

| `lvremove` killed at | what is there | what the repair needed |
|---|---|---|
| 1 to 43 | as before it | `lvremove` again |
| 44 to 63 | tables loaded and not live | also `clear` |
| 64 to 70, the commit | the origin suspended | also `resume` |
| 71 to 93 | **the metadata has no snapshot, and the kernel still has the origin over `-real`**; `ngsnap-` is a plain volume | also, once the rest is gone, `lvchange --refresh` of the origin |
| 94 to 112 | leftovers of the snapshot's devices | `lvremove`, `dmsetup remove` |

So `lvchange --refresh`, which did harm in case 4, is needed here, where the snapshot is gone from the metadata: it takes `-real` out from under the origin. Until then the application writes and reads as before, and `lvs` shows the origin's state as `X`. It suspends the origin too.

`lvextend` has the origin suspended from call 66 to 91. `clear`, `resume` with the lower device first, and `lvremove` undo it at every call, and LVM and the kernel agreed after each.

## What C1 takes from this

- **The repair, in the order above.** The freezer does steps 1 to 3 itself when a tool fails or its deadline comes.
- **The freezer may kill an `lvcreate`**, since every call can be repaired.
- **`sync -f` before the first freeze, always.** A freeze flushes too, with the writers blocked. With more to write or a slower disk that alone passes 10 s, and a freeze that is in the kernel does not end when its process is killed (inference).
- **The agent gives up before 10 s, not at 10 s.** The thaw came 10 to 180 ms after that. The platform's agent does so at 9 s, and systemd's timer at 9.5 s.
- **One instant** is each thaw's exit 0, after the last `lvcreate` ended with exit 0.
- **The freezer writes into a file, not a pipe.** A write to a pipe whose agent is gone would end it before the thaw (inference).
- **A starting agent kills who has the lock as its input**, 10 s after the freeze began, or at once if that is past. The freezer writes that time down, on the clock that all processes share. The cost: a look at the input of every process, and an agent that must start. The bound is then 10 s or the agent's start, whichever is later. The agent's unit waits 1 s before a restart, and up to 30 s when it keeps failing. An agent that is stopped and not killed is not started again. Something that only undoes, at the deadline, closes both: case 12, with a transient timer of systemd that is armed before the first freeze. Its cost is that systemd is process 1.
- **`--config 'global{wait_for_locks=0}'`** works on both versions.
- **Time for each member:** about 90 ms on 24.04 and 150 ms on 22.04. Ten stay under 3 s, so nothing shorter was looked for.
- **Each killed `lvcreate` can leave one semaphore of udev** (`dmsetup udevcookies`). They are gone after a boot.

## How the kernel counts a freeze: x7's inference is wrong

x7 supposed that user space and the device mapper hold a freeze apart. By the source they share one count. The suspend inside `lvcreate` [freezes as user space, nested](https://github.com/torvalds/linux/blob/v6.8/fs/super.c#L1457-L1480), so it makes a count of two. A thaw takes one off, and [answers `EINVAL` if one is left](https://github.com/torvalds/linux/blob/v6.8/fs/super.c#L2116-L2128), as in [7.0](https://github.com/torvalds/linux/blob/v7.0/fs/super.c#L2167-L2183). So during an `lvcreate`, "Invalid argument" does not mean "was not frozen". After the resume it does, and that is why the resume comes first. Read, not run: what was seen fits it, and no case tells the two apart.

**So a snapshot of one volume needs no freeze of ours, and its mount proves nothing about a set.** The suspend inside `lvcreate` freezes ext4 itself. A snapshot of a volume under writes that nobody else had frozen, on kernel 6.8 with LVM 2.03.16, had a clean journal and was mounted read-only, while the volume itself had `needs_recovery`. What tells one instant is each thaw's exit 0, and nothing else here.

**Found later, on 26 December 2026: such a volume cannot be mounted a second time.** The block device has a count of its own. When LVM's nested freeze ends, the file system answers `EINVAL`, since ours is left, and `bdev_thaw` takes that for a thaw that failed and [puts its count back to one](https://github.com/torvalds/linux/blob/v6.8/block/bdev.c#L288-L289), as in [7.0](https://github.com/torvalds/linux/blob/v7.0/block/bdev.c#L363-L364). Our thaw does not go through there, so the count stays. Whoever has the volume mounted reads and writes as before. After an unmount [the next mount is refused](https://github.com/torvalds/linux/blob/v6.8/fs/super.c#L1555-L1557): "already mounted or mount point busy", and in the kernel's log "Can't mount, blockdev is frozen". Run on kernel 6.8 generic: a volume with a snapshot and no freeze of ours mounts again; one with both does not, until its logical volume is deactivated and activated, which makes the device anew. No case here unmounted a volume after its freeze.

## Not run

- **The freezer's own deadline.** No tool hung here. The platform's script has that case ([backups.sh](../../rewrite/scripts/node/backups.sh)).
- **`lvcreate` killed for the second member or a later one**, and between two calls, but for the commit.
- **Cases 2 to 9 on the documented pair**, kernel 6.8 generic with LVM 2.03.16, and cases 10 to 12 on kernel 7.0 and on LVM 2.03.11.
- **A power cut in the middle, and a writer inside the sandbox**: C1's own script. Thin volumes, another file system than ext4.
- **The whole script once more as it is now.** The repair changed between the rounds. Cases 1, 5 and 8 and the first half of case 2 ran before `clear` was added, and all but case 9 before the kill of who holds the lock.

## Run it

As root, on a machine of its own with `lvm2` and `strace`: `run.py setup`, `run.py case 1 2 3 4 5 6 7 8 9 10 11 12`, `run.py clean`. Case 12 needs systemd as process 1. The rounds: [first](https://github.com/oldsj/k8s-nextgen/actions/runs/51874490866) (1, 2 on 22.04, 5, 8), [second](https://github.com/oldsj/k8s-nextgen/actions/runs/51875058375) (2 on 24.04, 3, 6, 7, and 4 up to where leftovers stopped it), [third](https://github.com/oldsj/k8s-nextgen/actions/runs/51875309512) (the rest of 4), [fourth](https://github.com/oldsj/k8s-nextgen/actions/runs/51875606750) (9). Cases 4, 6 and 7 of the first round are not in the table: a leftover device spoiled the later calls of 4, and the harness had the wrong lock file in 6 and little left to flush in 7.
