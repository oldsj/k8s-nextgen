# Spike: microVMs under nested virtualization (Cloud Hypervisor and Firecracker)

Date: 2026-12-08, overnight. This spike tested ADR 0013 (MicroVM is the default where a node provides it, and is what makes live moves possible), ADR 0019 (a Portable volume reaches a microVM as virtio-blk; a live move switches disk and memory together) and four open questions in `docs/design.md`: Hypervisor, MicroVM default on cloud VMs, Live move cutover and Vertical resize. Everything ran inside one privileged pod on the cluster node, which is itself a Hyper-V VM. Every number here is therefore **a microVM under nested virtualization** (on AMD), which is what a cloud VM node gives. Nothing was measured on bare metal.

## The finding that matters most

**An old memory snapshot restored over a disk that has changed since silently loses acknowledged commits, with no error anywhere.** In Q1(d) a Firecracker snapshot taken with 100 rows was restored over a disk on which 100 more rows had since been committed and acknowledged. The restore succeeded in 0.12 s, Postgres answered at once and showed the snapshot's 100 rows, accepted new writes and a checkpoint, and `pg_amcheck` and the guest kernel reported nothing. After a clean restart 100 acknowledged rows were gone. The sandbox-postgres track saw the same under gVisor, so this is a property of memory snapshots, not of one hypervisor.

The platform must make this impossible, not merely unlikely: **every memory snapshot is tied to the disk snapshot or volume epoch it was taken with, and a restore is refused onto anything else.** Concretely: take the memory image only while the instance is paused or stopped; record with it the volume's identity and epoch (or the dm-thin snapshot id taken in the same pause); and at restore, check that the volume presented to the VMM is that exact snapshot or a clone of it, at that epoch, and fail the restore otherwise. A scaled-to-zero instance whose volume was written in the meantime (for example by a cold start, a fork that reused the original, or an operator) must cold-boot, never resume.

## Answers

Measured on the cluster node under nested virtualization unless a line says "computed". Medians with ranges; run counts in the result sections.

- **Q1, boot:** VMM start to Postgres accepting connections: CH 1.69 s (0.85 to 1.71, bimodal from the client's path; the guest reached init at 0.37 s), FC 1.34 s (1.31 to 1.35; init at 0.78 s).
- **Q1, snapshot and restore** (1 GiB idle, 5 runs, all under the lock): restore to first answer FC `File` 0.106 s (0.097 to 0.133), CH `copy` 0.350 s (0.349 to 0.355), CH `ondemand` 0.200 s (0.195 to 0.221). The planner's single probes (0.16, 1.08, 0.25 s) were slower. Pause plus snapshot: CH 0.12 s, FC 0.64 s. Images are the size of guest RAM. Lazy restores pay later: 2,000 read-only transactions took 0.7 to 1.2 s after them against 0.26 s after CH `copy`.
- **Q1, consistency:** a snapshot under write load restores with every acknowledged commit, on both. **Restoring an old snapshot over a disk that moved on silently lost 100 acknowledged rows** (top of this note).
- **Q1, FC with a host block device as the drive:** works (one loop device, detached and removed).
- **FC cache mode:** the default `Unsafe` turned 200 commits into 0 host `fsync` calls; `Writeback` into 204. Every Postgres run here used `Writeback`.
- **Q2, live migration (CH only; FC has none):** 2 GiB guest with Postgres under pgbench read-write, virtual link: total 0.77 s, client-seen gap 21 ms (19 to 28), CH downtime 17 ms, 5 runs; 1.4 GiB filled 0.98 s and 21 ms; 3 GiB filled 1.31 s and 22 ms. Zero client errors and clean checks in every run. Dirty-rate and slow-link rows, CH's optimistic downtime estimate and the computed large-guest table are in the Q2 sections.
- **Q2, disk handover:** the destination opens the disk only after the source has paused and released its lock; no write comes from both sides; both hold it open for about 93 ms.
- **Q3, cost of nested virtualization:** read-only pgbench in the guest 123% (CH) and 115% (FC) of runc; read-write 63% of runc (rough: runc itself drifted 652 to 1,548); random memory reads 86% (CH) and 80% (FC) of the pod (untimed).
- **Q4, resize:** CH hot-adds vCPUs (online by hand in the guest) and memory (virtio-mem, 0.08 s); FC adds memory only (0.47 s) and cannot change vCPUs after boot; removing memory is slow or partial in both.
- **Q5, scale to zero:** a sleeping 1 GiB Postgres answers its first connection through a holder in 0.23 s with FC (0.227 to 0.282) and 0.36 s with CH `ondemand` (0.344 to 1.129), 5 cycles each; awake, 0.05 s.
- **FC `Unsafe` against `Writeback`:** read-write 3,816 against 526 TPS; the default is fast because commits never reach the disk.

## Setup

**Hardware.** The cluster node: a 24-vCPU amd64 VM on a Ryzen 9 5900XT with NVMe, itself a guest of Hyper-V with nested virtualization (`kvm_amd`, nested paging on). Talos Linux, host kernel 6.18.58. The spike pod saw `/dev/kvm`, `/dev/net/tun` and `/dev/vhost-net` because it is privileged; no hostPath.

**Versions.** Cloud Hypervisor (CH) v55.0 (static release binary, `ch-remote` v55.0). Firecracker (FC) v1.18.0. One guest kernel for both: Firecracker CI `vmlinux-6.18.62` (has `CONFIG_VIRTIO_MEM=y`, `HOTPLUG_CPU=y`, `ACPI_HOTPLUG_CPU=y`; not `ACPI_HOTPLUG_MEMORY`). Postgres 17.12 (Debian `postgres:17-bookworm`).

**Pod** `mvm-node` (`experiments/microvm-spike/node-pod.yaml`): privileged, requests 500m CPU / 1 GiB, limits 3 CPU / 7 GiB, emptyDir `/work` (9 GiB, XFS on the node's NVMe). **Guest RAM is charged to the pod's memory cgroup**, and so is the page cache of the disk image files on `/work`. With no guest running the pod already sat at 0.8 to 1.0 GiB (page cache), so a guest of about 3 GiB is the most that fits, and a migration inside one pod holds the guest's memory twice.

**Guest image** (`mkimg.sh`): the pod's own root filesystem (postgres:17-bookworm plus `socat`, `iproute2`, `memload`) as an ext4 root disk, `/sbin/mvm-init` as PID 1 (mounts, sets `10.78.0.2/24` on `eth0`, starts a root command agent on TCP 7000 and Postgres with `shared_buffers=512MB max_connections=50`), and a separate 4 GiB ext4 data disk for PGDATA. Both disks are raw files on `/work`, each guest gets its own sparse copies. Both disks reach the guest as virtio-blk. Build time: 4.6 s.

**Network: two hosts in miniature** (`net.sh`). Bridge `sw0` (10.78.0.1/24) in the pod's network namespace stands for the node network, where clients run. Named netns `hA` and `hB` each have a veth into `sw0`, an inner bridge `br0` (10.78.0.11, 10.78.0.12) and a pre-created `tap0`. The guest is always 10.78.0.2 with one MAC. Each VMM runs with `ip netns exec hA|hB`.

**Launch commands** (in `lib.sh`):

- CH: `cloud-hypervisor --api-socket /tmp/A.sock --event-monitor path=/work/evA.log --kernel /work/img/vmlinux-6.18.62 --cmdline "console=ttyS0 reboot=k panic=1 root=/dev/vda rw init=/sbin/mvm-init mvm_ip=10.78.0.2 memhp_default_state=online" --cpus boot=2 --memory size=1G --disk path=/work/img/A-root.ext4,image_type=raw path=/work/img/A-data.ext4,image_type=raw --net tap=tap0,mac=06:00:0a:4e:00:02 --serial file=/work/serA.log --console off`
- FC: `firecracker --api-sock /tmp/F.sock --config-file F.json` with `boot-source`, two `drives` (root with `is_root_device: true`), `machine-config {vcpu_count: 2, mem_size_mib: 1024}`, one `network-interfaces` entry on `tap0`.

**Gate result.** Both hypervisors booted the same kernel and image in `hA`; Postgres answered `select version()` from the pod's namespace and the agent answered `uname -r` (`6.18.62+`).

**Measurement notes.** `pg_isready` and `psql` use libpq's `connect_timeout`, which cannot go below 2 s, so a poll against a guest that is not up yet can stall for 2 s. All waits here wrap each probe in `timeout 0.2` and poll every 10 ms. Timed runs held the shared benchmark lock.

## Results

Results are added below as each measurement ends. Scripts are in `experiments/microvm-spike/`.

### Q4. Vertical resize (hot-plug) with Postgres running

Script `q4hotplug.sh`, untimed: "seconds to visible" is a wall-clock poll through the guest agent every 50 ms, so it includes up to about 80 ms of polling overhead. A read-only pgbench (`-S -c 8 -j 4`) ran from outside the guest across every step.

CH launched with `--cpus boot=2,max=4 --memory size=1G,hotplug_method=virtio-mem,hotplug_size=2G`; FC with `"memory-hotplug": {"total_size_mib": 2048}` in the config file.

| Hypervisor | CPU add (2 to 4) | CPU remove (4 to 2) | Memory add (+2 GiB) | Memory remove (-2 GiB) | Postgres and the client |
|---|---|---|---|---|---|
| CH v55 | `ch-remote resize --cpus 4`: CPUs 2 and 3 present in the guest within 0.09 s but **stay offline**; online by hand (`echo 1 > .../cpuN/online`) took 0.08 s. Then `nproc` = 4 | `resize --cpus 2`: guest offlines them by itself, 0.08 s | `resize --memory 3G` (virtio-mem): MemTotal 984 to 3,032 MiB in 0.08 s, usable at once | `resize --memory 1G`: MemTotal back to 1,040 MiB in 1.15 s (56 MiB above the boot size) | No client errors. `shared_buffers` stays 512 MB (needs a restart); the page cache and new backends use the added memory |
| FC v1.18 | Not possible: `PUT` and `PATCH /machine-config` after boot return "The requested operation is not supported after starting the microVM." | Not possible | `PATCH /hotplug/memory {"requested_size_mib":2048}`: plugged 2,048 MiB in 0.47 s; MemTotal 3,032 MiB | `requested_size_mib: 0`: after 51 s still 8 MiB plugged (MemTotal 992 MiB); unplug is cooperative and the guest could not free the last blocks | No client errors |

So both can add memory to a running Postgres in well under a second; only CH can change vCPUs, and its added vCPUs need onlining inside the guest (a udev rule or the guest agent would do it). Removing memory is best-effort in both and slow in FC. None of this grows `shared_buffers`, which only a restart changes: a vertical resize of a database is "more page cache and more CPUs now, bigger `shared_buffers` at the next restart".

An incidental observation, not a measurement (no lock): during the add step the read-only pgbench reached about 6,100 TPS against CH and about 230 TPS against FC. This turned out to be a guest with a cold page cache, not a property of FC; see "The Q4 aside" below.

### Q2 lead: when the migration destination opens the disk (observed, one run)

The evidence audit said the destination opens the disk while the source still holds it, so a replicated volume would need both sides writable for a moment. Script `q2disk.sh` settles it by observation: one CH migration of a 2 GiB guest with pgbench read-write running, both VMMs under `strace -f -tt` (`open` was not in the traced set, so opens come from a 5 ms poll of `/proc/<pid>/fd`; locks, closes, event-monitor writes and `io_uring_enter` were traced). CH v55 has no switch to turn io_uring off, so disk I/O shows as `io_uring_enter` on each disk's ring. strace slowed both VMMs (the migration took 0.9 s with 244 ms downtime here, more than without strace). All times are one wall clock, one host.

| Time (s) | Side | What happened |
|---|---|---|
| 42.443 | source | `send-migration` |
| 42.456 | dest | `migration-receive-started` (no disk open yet) |
| 43.117 | source | **last disk I/O submission** (`io_uring_enter` on the data disk's ring) |
| 43.119 | source | `migration-memory-iteration 0` ends; `pausing` 43.121 |
| 43.128 | source | `paused` (vCPUs and virtio-block paused) |
| 43.255 | source | **releases both disk locks** (`fcntl F_OFD_SETLK F_UNLCK`), then `snapshotting` 43.256 |
| 43.295 | dest | **opens the data disk** (first fd seen), `io_uring_setup` 43.298 |
| 43.315 | dest | disks `activated` |
| 43.348 | dest | **takes both write locks** (`F_OFD_SETLK F_WRLCK`, whole file); `restoring` 43.347 |
| 43.365 | dest | `resumed`; **first disk I/O** (`io_uring_enter`) 43.365 |
| 43.368 | source | `migration-finished` |
| 43.388 | source | **closes its disk fds** (fd count 0) |

So:

- The destination opens the disk only at the end, after the source has paused, stopped issuing I/O and dropped its lock. It does not open it at the start of the migration.
- **No write can come from both sides.** The source's last submission (43.117) is before its pause; the destination's first (43.365) is after it took the lock. Between those, nobody writes.
- **But both processes hold the file open at once for about 93 ms** (43.295 to 43.388): the source closes its fds only after `migration-finished`. On a plain file that is harmless. On a DRBD device in single-primary mode with auto-promote, the open for writing by the destination would fail while the source is still Primary with the device open. So with stock CH v55 an exclusive-writer volume needs either a short dual-primary window (no writes happen in it, as shown) or a small CH change: close (not just unlock) the disk fds at the snapshot step, where it already releases the lock. A third option, outside CH: the node agent demotes the source after `paused`; that fails while CH still holds the device open.
- The natural place for ADR 0019's epoch advance is between the source's `paused` event and the destination's open: the source has already stopped writing, and the destination writes nothing until `resumed`.

### Q1(c). Consistency of a snapshot taken under write load (correctness, untimed)

Script `q1cons.sh load ch|fc`. A 1 GiB guest; a writer commits one row per transaction (`insert ... returning id`, each in its own `psql` call) and logs every acknowledged id; pgbench read-write (`-c 4 -j 2`) runs alongside. After 10 s: pause, snapshot, kill the VMM, restore (CH `copy`, FC `File`), run the checks; then a clean stop, a cold boot on the same disk, and the checks again. FC drives used `cache_type: Writeback`.

| Hypervisor | Acks before snapshot | After restore: max(id) / last ack | pgbench invariant | `pg_amcheck -a` | After cold boot on the same disk |
|---|---|---|---|---|---|
| CH | 248 | 249 / 248 (one in-flight commit was in the image) | holds | clean | 249 / 248, invariant holds, amcheck clean |
| FC | 105 | 105 / 105 | holds | clean | 105 / 105, invariant holds, amcheck clean |

No acknowledged commit was lost, and nothing was corrupted, in either. A snapshot leaves the disk in place and the image matches it, because the guest is paused while the image is written and the disk is not touched until the restore. (FC took fewer acks in the same 10 s because every commit's flush became a host `fsync` under Writeback; see the cache-mode section.)

### Q1(d). Restoring a snapshot over a disk that moved on (negative case, FC, untimed)

Script `q1cons.sh stale`. Snapshot S taken with table `w` holding ids 1 to 100 (checkpointed). The VMM was killed, a fresh boot on the same disk inserted ids 101 to 200 and ran pgbench for 5 s, then stopped cleanly. Then S was restored over that disk.

- The restore succeeded in 0.12 s and Postgres answered at once, showing **100 rows**: the memory image's view, not the disk's 200.
- It accepted `insert` of ids 201 to 300, a `CHECKPOINT` and 10 s of pgbench, with no error from Postgres, and the guest kernel logged no ext4 error. `pg_amcheck` reported nothing.
- After a clean stop and a cold boot: **200 rows, max id 300**. The 100 rows committed and acknowledged on the disk in between were silently lost, while the database looked healthy throughout.

This is the same result the sandbox-postgres track found for gVisor. A memory image is valid only with the exact disk state it was taken with. So a live move or a restore must switch the disk and the memory together, and the platform must never restore an image onto a volume that has been written since: tie each image to the volume snapshot (or epoch) it was taken at, and refuse otherwise.

### Q1, FC snapshot with the data disk on a host block device (one loop device)

Script `q1cons.sh loop`, correctness only. With the supervisor's permission, one loop device backed by a 4 GiB copy of the data disk in the pod's own emptyDir. The node's Talos already uses `loop0` to `loop7`, so `losetup --find` allocated **`/dev/loop8`** in the kernel; its device node did not exist in the pod's `/dev` (created after the pod started), so the node was made in the pod's own `/dev` with `mknod` and the file bound with `losetup --show /dev/loop8 <file>`. util-linux `losetup` has no option to set autoclear on a plain setup, so the device was detached explicitly, with a `trap` as backup.

The FC drive pointed at `/dev/loop8` (`cache_type: Writeback`). The guest saw it as `vdb` and mounted PGDATA from it. A table of 50 rows, pgbench read-write running, pause, full snapshot (memory file 1.0 GiB, state file 25 KB), kill, restore: first answer after 0.115 s; 50 rows, invariant holds, `pg_amcheck` clean. **So an FC snapshot works with a host block device as the drive**, which is how a DRBD or dm-thin volume would reach it.

Cleanup, recorded: `losetup -d /dev/loop8` at 05:43 UTC (`losetup -l` then showed no binding to the file); the kernel's empty `loop8` index, which `--find` had created, was then removed with `LOOP_CTL_REMOVE` on `/dev/loop-control`, and `/sys/block` again lists only `loop0` to `loop7`. The pod's `/dev/loop8` node and the backing file were deleted. Nothing else was created on the node.

### Q1(a). Boot to Postgres accepting connections (timed, under the lock)

Script `q1boot.sh`: 5 boots per hypervisor, 2 vCPU, 1 GiB, existing PGDATA (clean shutdown before each), from the VMM process start to the first successful `pg_isready` from the pod (each probe capped at 0.2 s, 10 ms between probes). The guest's own uptimes come from its serial log.

| Hypervisor | Boot to ready, median (range), s | Guest uptime at `mvm-init` start, s | Guest uptime when Postgres was launched, s |
|---|---|---|---|
| CH v55 | 1.690 (0.854 to 1.713) | 0.36 to 0.40 | 0.40 to 0.49 |
| FC v1.18 | 1.335 (1.310 to 1.351) | 0.77 to 0.80 | 0.82 to 0.84 |

CH's kernel reaches init in half FC's time (0.37 s against 0.78 s), but its boot-to-ready is bimodal: two runs about 0.9 s, three about 1.7 s. The guest side is the same in all five, so the extra 0.8 s is on the client's path to the guest (most likely the first probes reaching the guest before its interface is up, then neighbour or SYN retry), not in the VM. Read CH's true boot-to-ready as about 0.9 s, and FC's as about 1.3 s. Both are well under the 2 s an instance start would need.

### Q1(b). Snapshot and restore (timed, under the lock)

Script `q1snap.sh`. 2 vCPU. "Idle" is 5 s after boot. "Warm" is after 60 s of pgbench read-write (`-c 4 -j 2`, scale 30; between snapshots 10 s more). Snapshot = pause plus snapshot API call. Restore = new VMM process start to the first answered `select 1` from the pod. "2,000 RO after" is the time for 2,000 read-only pgbench transactions (`-S -c 4 -j 2 -t 500`) right after the restore, which shows the cost of faulting memory in later. Each restore ran on a reflink copy of the disks taken while the VM was paused. Medians, with ranges; runs per row in the last column. The snapshot files were just written, so the restores read them from the host's page cache: a cold restore from disk or over the network would be slower.

| Hypervisor | Guest RAM | State | Pause + snapshot, s | Image MiB (apparent / allocated) | Restore mode | Restore to first answer, s | 2,000 RO after, s | Runs |
|---|---|---|---|---|---|---|---|---|
| FC | 1 GiB | idle | 0.640 (0.478 to 0.746) | 1,025 / 1,025 | `File` | **0.106 (0.097 to 0.133)** | - | 5 |
| CH | 1 GiB | idle | 0.116 (0.104 to 0.120) | 1,025 / 1,025 | `copy` | **0.350 (0.349 to 0.355)** | - | 5 |
| CH | 1 GiB | idle | | | `ondemand` | **0.200 (0.195 to 0.221)** | - | 5 |
| CH | 1 GiB | idle | | | `copyonwrite` | 0.110 (0.102 to 0.131) | - | 5 |
| FC | 1 GiB | warm | 0.998 (0.950 to 1.022) | 1,025 / 1,025 | `File` | 0.106 (0.102 to 0.109) | 1.24 (1.16 to 1.29) | 3 |
| CH | 1 GiB | warm | 0.118 (0.117 to 0.129) | 1,025 / 1,025 | `copy` | 0.352 (0.350 to 0.353) | 0.26 (0.26 to 0.29) | 3 |
| CH | 1 GiB | warm | | | `ondemand` | 0.301 (0.212 to 0.358) | 0.73 (0.66 to 0.75) | 3 |
| CH | 1 GiB | warm | | | `copyonwrite` | 0.298 (0.165 to 0.378) | 1.17 (1.06 to 1.24) | 3 |
| FC | 2 GiB | idle | 1.157 (1.041 to 2.245) | 2,049 / 2,049 | `File` | 0.106 (0.093 to 0.135) | - | 3 |
| CH | 2 GiB | idle | 0.231 (0.198 to 0.233) | 2,049 / 2,049 | `copy` | 0.350 (0.349 to 0.363) | - | 3 |
| CH | 2 GiB | idle | | | `ondemand` | 0.196 (0.193 to 0.207) | - | 3 |
| CH | 2 GiB | idle | | | `copyonwrite` | 0.128 (0.100 to 0.131) | - | 3 |
| FC | 2 GiB | warm | 1.574 (1.069 to 1.962) | 2,049 / 2,049 | `File` | 0.106 (0.098 to 0.119) | 1.19 (1.16 to 1.22) | 3 (run 1 before the second eviction, runs 2 and 3 rerun in hold H3, 06:37 US Eastern) |
| CH | 2 GiB | warm | 1.033 (0.224 to 1.227) | 2,049 / 2,049 | `copy` | 0.350 (0.349 to 0.354) | 0.26 (0.19 to 0.27) | 3 |
| CH | 2 GiB | warm | | | `ondemand` | 0.238 (0.192 to 0.352) | 0.79 (0.72 to 0.87) | 3 |
| CH | 2 GiB | warm | | | `copyonwrite` | 0.241 (0.111 to 0.290) | 1.15 (1.07 to 1.25) | 3 |

What this says:

- **Restore to first answer is well under the 1 s threshold everywhere**: FC about 0.1 s whatever the size; CH 0.1 to 0.35 s depending on the mode. The planner's single unlocked probes (FC 0.16 s, CH `copy` 1.08 s, `ondemand` 0.25 s) were slower; the repeated runs under the lock give FC 0.106 s, CH `copy` 0.350 s and `ondemand` 0.200 s for a 1 GiB idle guest.
- **The lazy modes move the cost to later.** FC's `File` backend and CH's `ondemand` and `copyonwrite` answer the first query sooner but then fault pages in: 2,000 read-only transactions took 0.7 to 1.2 s after a lazy restore against 0.26 s after CH's eager `copy`. For a database the first query is not the whole story; total time to a warm working set is similar.
- **CH's snapshot is faster to write** (0.12 s for 1 GiB against FC's 0.6 to 1.0 s here). Both images are the size of guest RAM; neither skipped untouched pages in this setup (apparent equals allocated).
- The images are the full RAM size, so a scaled-to-zero instance costs its RAM in disk.

### An incident: the pod was evicted for disk use

The pod was evicted twice. The first time, at about 05:44 UTC (00:41 US Eastern), the kubelet evicted `mvm-node`: "Usage of EmptyDir volume "work" exceeds the limit "9Gi"." The kubelet counts every reflinked copy at its full size, and gold copies, snapshot files and per-guest disk copies added up. Everything in `/work` was lost; the results above had already been copied into this note. The pod was recreated and rebuilt with `setup.sh`, which keeps one set of guest disks (CH and FC never run at once) and one gold data disk, about 2.9 GiB in all, and the snapshot script now deletes each snapshot after its restores.

The second eviction, at about 06:11 UTC (01:08 US Eastern), was the same cause in a different place: `q1snap.sh` deleted CH snapshots after use but kept FC's, and three 2 GiB FC snapshots with their disk copies passed the limit. It killed the timed batch during "FC 2 GiB warm", whose runs 2 and 3 were lost (run 1 had already been read out; runs 2 and 3 were rerun in hold H3 and are in the table); all other Q1(a) and Q1(b) rows had been read out before. The benchmark lock, held by this track since 06:00:57 UTC, was released at 06:12:27 UTC once the eviction was noticed. The scripts now delete every snapshot as soon as its numbers are recorded, and `batch.sh` and `q1snap.sh` check `du` of `/work` before each step and stop at 6 GiB. After the second rebuild, `losetup -a` in the new pod listed only the node's own `loop0` to `loop7` (Talos squashfs images): nothing from this track's block-device test is attached.

Two later holds were wasted by script bugs, both fixed and the runs requeued. Hold q3a (03:44 US Eastern, 10 s): the runc Postgres for the Q3 baseline never started, because its log was redirected, as the `postgres` user, into a root-owned directory; every pgbench run then reported 0 TPS. No baseline came from it. And the `memload` fill and dirty load never ran in the guest (see the Q2 correction).

### FC drive cache mode: the default ignores guest flushes (observed)

The evidence audit read in FC's docs that the default `cache_type: Unsafe` "does not advertise `VIRTIO_BLK_F_FLUSH`. Guest flushes are ignored", while `Writeback` turns each guest flush into an `fsync` on the backing file. Observed with FC v1.18 and a Postgres guest: 200 single-row commits (`psql -c insert`, each its own transaction with `fsync=on`), with `strace -c -e fsync,fdatasync` on the FC process.

| `cache_type` | What the guest sees (`/sys/block/vdb/queue/write_cache`) | Host `fsync` calls for 200 commits |
|---|---|---|
| `Unsafe` (default) | `write through` (so the guest sends no flushes) | **0** |
| `Writeback` | `write back` | 204 |

So under the default a committed transaction reaches only the host's page cache. Killing the FC process loses nothing (the page cache survives the process), which is why a VMM kill test cannot show the gap; a host crash or power loss would lose acknowledged commits, and that could not be tested here. **Every FC run in this note after the gate uses `Writeback` on both drives** (`lib.sh`), and every Portable or Pinned volume attached to FC must too. CH v55 advertises flush and logged "Changing cache mode to writeback" on every boot, so CH needs no setting. The throughput cost, timed (hold H3, one 60 s read-write run, same 2 vCPU / 2 GiB guest and settings as Q3): **`Unsafe` 3,816 TPS (1.05 ms per transaction) against `Writeback` 526 TPS (6.3 to 9.7 ms)**. The default is 7 times faster because no commit reaches the disk; that is the speed of losing acknowledged commits on a host crash, not a tuning option.

### The Q4 aside (6,100 against 230 TPS) is a cold guest, not the hypervisor (untimed, indicative)

Script `fcnet.sh`, run without the lock (other tracks may have been running, so read the pattern, not the values). Each configuration is a fresh boot (2 vCPU, 1 GiB, `Writeback` on FC), then four 10 s read-only pgbench runs in this order: from the pod over the tap with `-c 4`, then `-c 8`, then inside the guest to 127.0.0.1 with `-c 4`, then `-c 8`. The "vmem" variants add a virtio-mem device (2 GiB hot-pluggable), as Q4 had; then 2 GiB is plugged and the last two runs repeat.

| Configuration | Out c4 | Out c8 | In c4 | In c8 | After plugging 2 GiB: out c8 / in c8 |
|---|---|---|---|---|---|
| FC | 297 | 523 | 770 | 12,233 | |
| CH | 10,211 | 19,397 | 31,818 | 30,889 | |
| FC + virtio-mem | 362 | 834 | 16,091 | 28,869 | 17,235 / 28,482 |
| CH + virtio-mem | 607 | 2,428 | 25,178 | 28,179 | 17,702 / 30,098 |

The first runs after a boot are slow in three of four configurations, **CH with virtio-mem included**, and then all four converge: about 17,000 to 19,000 TPS from outside with `-c 8` and 28,000 to 31,000 inside. The scale-30 database is read from the virtual disk into a guest page cache that is empty after boot, and a read-only run over cold data is bound by virtio-blk reads under nested virtualization. One plain CH boot was fast from the start, so this is not fully explained, but it is not an FC-only effect, not the network path (the slow runs are slow inside the guest too), not the vCPU count (2 in all) and not the cache mode (`Writeback` changes writes, and these are reads). The Q4 aside compared a CH guest that had run for minutes with an FC guest seconds after boot and during a hot-plug. The Q3 guest runs therefore start with a 20 s read-only warm-up that is discarded.

### Q2. CH live migration, timed (under the lock, hold h1b, 02:33 to 02:38 US Eastern)

**Correction, found at 04:00 US Eastern: in the runs below, `memload` never started in the guest.** The guest agent's shell has no `/usr/local/bin` in its `PATH`, so `nohup memload ...` failed and nothing was filled or dirtied (the guest's `free -m` after the 2 GiB runs showed about 180 MiB used). The same applies to the Q2 disk-handover run, the 3 GiB fit test and the Q4 fill check, whose fill claims have been removed. The runs are kept as what they are: **near-idle guests with Postgres and pgbench read-write running**. CH sends every guest page in the first pass whether touched or not (total = guest RAM in every run), so total time and bytes do not depend on the fill, but the dirty-rate rows did not dirty anything. The scripts now call `/usr/local/bin/memload` (checked: a 1.4 GiB fill shows 1,657 MiB used; a 1,024 MiB/s dirty runs at 12% CPU), and the fill and dirty runs are being repeated under the lock; see "Q2, repeated with real fill and dirtying" below.

Script `q2mig.sh`: CH guest in `hA`, meant to be filled with `memload` (or dirtying at a set rate; see the correction), pgbench read-write `-c 4 -j 2` from the pod plus a 10 ms `select 1` probe, `send-migration` to a CH in `hB` with `downtime_ms=300`, unshaped virtual link. Client gap = longest gap between answered probes. Checks after: no pgbench errors, invariant holds, `pg_amcheck` clean, in every run.

| Run | Guest / fill asked (not applied) | Dirty MiB/s asked (not applied) | Total, s | Client gap, ms | CH downtime, ms | Left at cutover (curr) | Link bw, MiB/s | pgbench TPS (lowest 1 s) |
|---|---|---|---|---|---|---|---|---|
| i1g | 1 GiB / 0.7 | 0 | 0.42 | 20 | 16 | 12 MiB | 2,395 | 512 (305) |
| i2g-1 | 2 GiB / 1.4 | 0 | 0.72 | 21 | 17 | 14 MiB | 2,533 | 249 (205) |
| i3g | 3 GiB / 2.1 | 0 | 1.06 | 24 | 21 | 16 MiB | 2,610 | 249 (164) |
| ii64 | 2 GiB / 0 | 64 | 0.73 | 17 | 17 | 18 MiB | 2,633 | 251 (207) |

| ii256 | 2 GiB / 0 | 256 | 0.83 | 21 | 17 | 18 MiB | 2,561 | 494 (219) |
| ii1024 | 2 GiB / 0 | 1,024 | 0.78 | 34 | 33 | 18 MiB | 2,267 | 517 (366) |
| iii0 (link shaped to 1 Gbit/s) | 2 GiB / 1.4 | 0 | 20.99 | 154 | 153 | 17 MiB | 116 | 508 (436) |
| i2g-2 to i2g-5 | 2 GiB / 1.4 | 0 | 0.85, 0.79, 0.77, 0.75 | 28, 19, 22, 19 | 26, 17, 21, 16 | 16 to 18 MiB | 2,030 to 2,809 | 515 to 519 |

Runs ii256 to i2g-5 were hold h2, 03:30 to 03:38 US Eastern. **2 GiB near-idle guest, 5 runs: total 0.77 s median (0.72 to 0.85), client-seen gap 21 ms (19 to 28), CH-reported downtime 17 ms (16 to 26).**

Every unshaped run converged after one full pass plus one small pass (CH's log: `iter=2`). Total time grows with guest size at about 2.5 GiB/s on this link; the downtime stays at 16 to 34 ms whatever the size. About 18 MiB was dirtied by Postgres and the kernel during the first pass and went in the final pass. On the 1 Gbit/s-shaped link (116 MiB/s achieved) the same 2 GiB guest took 21 s and four passes, and the downtime rose to 153 ms. All 11 runs: zero pgbench errors, invariant holds, `pg_amcheck` clean.

### Q3. The cost of nested virtualization for Postgres (timed, under the lock)

Settings from `experiments/sandbox-postgres/PLAN.md`: `shared_buffers=512MB`, `max_connections=50`, scale 30, pgbench `-c 4 -j 2 -T 60`, read-write then read-only (`-S`), over TCP with the client in the same box. Each row starts with a 20 s read-only warm-up that is discarded (see "The Q4 aside"). Script `q3.sh`.

- **runc** (hold q3r, 04:30 to 04:36 US Eastern): Postgres and pgbench in the spike pod, both pinned to the same 2 host CPUs (`taskset -c 2,3`), PGDATA on the XFS emptyDir, client over loopback (127.0.0.1).
- **CH and FC guests**: 2 vCPU, 2 GiB, PGDATA on ext4 on virtio-blk (a raw file on the same emptyDir; FC with `cache_type: Writeback`), pgbench inside the guest over its loopback, so client and server share the guest's 2 vCPUs as in the runc row.

| Row | RO TPS, median (range) | RW TPS, median (range) | RO latency ms | RW latency ms | RO % of runc | RW % of runc | Runs |
|---|---|---|---|---|---|---|---|
| runc, this pod | 29,196 (29,065 to 29,270) | 836 (652 to 1,548) | 0.137 | 4.79 | 100% | 100% | 3 + 3 |
| CH v55 guest (hold q3g, 04:40 to 04:45) | 35,838 (35,814 to 35,862) | 527 (410 to 643) | 0.112 | 6.2 to 9.7 | 123% | 63% | 2 + 2 |
| FC v1.18 guest, `Writeback` (hold H1, 05:30 to 05:35) | 33,457 (33,443 to 33,470) | 526 (412 to 639) | 0.120 | 6.3 to 9.7 | 115% | 63% | 2 + 2 |

The FC guest run was skipped in hold q3g when the CH guest used the hold's time and ran in the next window (hold H1). The guests got 2 runs per mode, as the sandbox-postgres track's kata rows did, to fit a 10-minute hold.

Read-write is bound by `fsync` on the node's shared virtual disk and drifted from 1,548 to 652 over three runs, as the sandbox-postgres track also saw; treat read-write ratios as rough.

What it says:

- **Read-only, in memory: no measurable cost from nested virtualization.** Both guests did more than runc (CH 123%, FC 115%). Read-only pgbench over loopback on a database that fits in `shared_buffers` causes almost no exits to the hypervisor; with nested paging the guest runs at native speed, and the guest's small kernel and loopback are a little cheaper than the pod's. The rows are like-for-like on CPU (2 CPUs or 2 vCPUs for client and server together) and on the network path (loopback in all three).
- **Read-write, commit-bound: the guests did 63% of runc**, with each commit 6 to 10 ms against runc's 2.6 to 6.1 ms. Every commit's flush leaves the guest (virtio-blk), goes through the nested hypervisor to the VMM and becomes an `fsync` on the image file. runc's own read-write drifted from 1,548 to 652 TPS within the hold, so the ratio is rough: somewhere between 40% and 100%.
- **FC and CH are the same on read-write and within 7% on read-only.** FC's warm-up run was slower (17,954 against 30,058 TPS): it reads the cold database in more slowly, the same pattern as the Q4 aside.

Beside the sandbox-postgres track's rows (same Postgres settings, same node, same night, `docs/research/spike-sandbox-postgres.md`; its runc and gVisor clients crossed a veth, its kata client used the guest's loopback like these guests):

| Row | RO TPS | RW TPS | Where |
|---|---|---|---|
| runc, client over veth | 22,100 | 636 | sandbox-postgres a |
| runsc systrap, netstack | 9,811 (44%) | 599 (94%) | sandbox-postgres b |
| runsc KVM (nested), netstack | 12,910 (58%) | 623 (98%) | sandbox-postgres d |
| kata (Cloud Hypervisor, nested), virtiofs | 31,309 | 840 | sandbox-postgres e |
| kata, ext4 on an in-guest loop device | 31,545 | 383 | sandbox-postgres f |
| runc, client over loopback | 29,196 | 836 | this note |
| CH guest, virtio-blk | 35,838 | 527 | this note |
| FC guest, virtio-blk `Writeback` | 33,457 | 526 | this note |

**Memory-access cost, untimed (06:00 US Eastern, no lock).** `memload -mode=touch`: random 8-byte reads over 1 GiB for 10 s, one thread, 3 runs each, in the pod pinned to one CPU and in a 2 vCPU / 2 GiB guest. Medians: pod 27.7 M reads/s (25.7 to 27.9), CH guest 23.9 M (23.7 to 24.2, **86%**), FC guest 22.3 M (21.8 to 23.6, **80%**). Random access over a large range misses the TLB, and under nested paging each miss walks two sets of page tables. This is the "memory-heavy workloads" cost the design's open question names: about 15 to 20% on a pure random-access microbenchmark, invisible in pgbench at scale 30 because its working set is small.

So a microVM under nested virtualization keeps Postgres's read-only speed (kata's microVM did the same) and pays on commits, while gVisor loses about half of read-only and keeps commits. Read-write on this shared disk is too noisy to rank anything finer than that.

### Q2, repeated with real fill and dirtying (timed, under the lock)

Same script and settings, now with `memload` running in the guest (checked by the guest's `free -m` saved with each run).

| Run | Guest / filled | Dirty MiB/s | Link | Total, s | Client gap, ms | CH downtime, ms | Left at cutover | CH's own estimate, ms | Pass bw, MiB/s | Checks |
|---|---|---|---|---|---|---|---|---|---|---|
| f2g-1 (H1) | 2 GiB / 1.4 | 0 | unshaped | 0.98 | 21 | 19 | 21 MiB | 8 | 2,923 | clean |
| f3g (H1) | 3 GiB / 2.1 | 0 | unshaped | 1.31 | 22 | 20 | 24 MiB | 9 | 2,733 | clean |
| d64 (H2) | 2 GiB / 0 | 64 | unshaped | 0.82 | 47 | 30 | 60 MiB | 20 | 3,035 | clean |
| d256 (H2) | 2 GiB / 0 | 256 | unshaped | 0.86 | 65 | 61 | 189 MiB | 64 | 3,759 | clean |
| d1024 (H2) | 2 GiB / 0 | 1,024 | unshaped | 0.88 | 86 | 84 | 322 MiB | 111 | 4,348 | clean |
| fsh (H2) | 2 GiB / 1.4 | 0 | 1 Gbit/s | 21.03 (4 passes) | 164 | 164 | 18 MiB | 153 | 115 | clean |
| d1024s (H2) | 2 GiB / 0 | 1,024 | 1 Gbit/s | 67.1 (11 passes, never converged; forced at the 60 s timeout) | not seen (the probe had stopped) | **4,517** | 515 MiB | 4,508 | 114 | clean |

Hold H2 ran 05:47 to 05:53 US Eastern; the filled 1 GiB repeat was skipped for time (the near-idle 1 GiB run above stands). "Checks" = no pgbench errors, invariant holds, `pg_amcheck` clean. A filled 3 GiB guest migrates in 1.3 s inside the 7 GiB pod. In d1024s the client probe (60 s of pgbench started 20 s before the migration) had ended before the forced cutover, so only CH's figure exists for that pause.

What the dirty-rate rows show: **the pause is the data dirtied during the last pass, sent at link speed, plus about 10 ms** (CH downtime minus `curr`/bw: 10, 11 and 10 ms in d64, d256 and d1024). On the fast link one pass of a 2 GiB guest takes 0.7 s, so even 1 GiB/s of dirtying leaves at most a few hundred MiB and under 100 ms. On the 1 Gbit/s link a write rate above the link rate never converges: CH kept copying for 60 s, then (with `timeout_strategy=ignore`) paused the guest with 515 MiB left, a 4.5 s outage. With the default strategy it would have cancelled instead. CH's own estimate was within 30 ms of the measured downtime in every timed run; in one untimed run (next paragraph) it was a third of it.

An untimed check (05:00 US Eastern, no lock) before these holds, 2 GiB dirtying 1,024 MiB/s over 512 MiB: 1.68 s total, **413 MiB left at cutover, CH estimated 201 ms of downtime and reported 601 ms**, and the client saw a 604 ms gap. CH stops pre-copy when its estimate is under `downtime_ms` (300 here), and its estimate was a third of the real pause.

### Q2, computed: cutover for larger guests (COMPUTED, not measured)

A model of CH's pre-copy, fitted to the runs above: pass 1 sends all guest RAM `M` at link rate `B`; each later pass sends what was dirtied during the previous one, `min(D x t_prev, W)`; CH stops when the next pass would take under `downtime_ms` (300 ms here) or, with `timeout_strategy=ignore`, after 60 s; the pause is the last pass plus 10 ms. Check against measurement (2 GiB, W = 512 MiB): d256 computed 0.78 s / 72 ms against measured 0.86 s / 61 ms; d64 0.73 s / 26 ms against 0.82 s / 30 ms; d1024 on 1 Gbit/s 66.2 s / 4.4 s against 67.1 s / 4.5 s. The model assumes the dirtied set `W` is a quarter of guest RAM (a Postgres whose hot set is about `shared_buffers`), 10 GbE delivers 1,150 MiB/s and 25 GbE 2,900 MiB/s (the virtual link here gave 2,300 to 4,300), and nothing else shares the link. `D` = 25 MiB/s is what pgbench read-write at about 500 TPS dirtied here (about 20 MiB per 0.8 s pass); 256 and 1,024 MiB/s are heavy writers.

| Guest | Dirty MiB/s | 10 GbE: total / pause / left at cutover | 25 GbE: total / pause / left at cutover |
|---|---|---|---|
| 8 GiB | 25 | 7.3 s / 165 ms / 178 MiB | 2.9 s / 34 ms / 71 MiB |
| 8 GiB | 256 | 9.2 s / 89 ms / 90 MiB | 3.1 s / 259 ms / 723 MiB |
| 8 GiB | 1,024 | 21.1 s / 288 ms / 320 MiB | 3.8 s / 259 ms / 723 MiB |
| 32 GiB | 25 | 29.1 s / 23 ms / 15 MiB | 11.4 s / 107 ms / 282 MiB |
| 32 GiB | 256 | 36.6 s / 80 ms / 80 MiB | 12.4 s / 98 ms / 255 MiB |
| 32 GiB | 1,024 | 64.7 s / **3.6 s** / 4.0 GiB (forced) | 15.6 s / 134 ms / 361 MiB |
| 64 GiB | 25 | 58.3 s / 37 ms / 31 MiB | 22.8 s / 205 ms / 565 MiB |
| 64 GiB | 256 | 72.5 s / **2.8 s** / 3.2 GiB (forced) | 24.8 s / 186 ms / 511 MiB |
| 64 GiB | 1,024 | 83.9 s / **12.7 s** / 14.2 GiB (forced) | 31.2 s / 259 ms / 721 MiB |

Read it as: **the pause stays under `downtime_ms` as long as one pass of the guest's RAM finishes before the 60 s timeout and the write rate is below the link rate.** Total time is set by RAM size over link speed (about 7 s per 8 GiB on 10 GbE). A pause up to `downtime_ms` is the normal result, not a worst case: CH stops pre-copy as soon as the remainder fits the target, so a lower `downtime_ms` buys a shorter pause with more passes (some 25 GbE rows pause longer than 10 GbE ones for this reason). The failures are large guests with heavy writers on 10 GbE, where the timeout forces a pause of seconds; the platform should cancel such a move rather than force it, or throttle the guest's vCPUs (auto-converge, which CH v55 does not document) or switch to post-copy (not in CH).


### Q5. Scale to zero and wake on first connection (timed, under the lock, hold H3)

Script `q5wake.sh`. A warm 1 GiB guest (10 s of read-only pgbench) is paused, snapshotted (FC `File`, CH restored with `ondemand`) and stopped. A holder (`socat`) listens on the node-side address; on a connection it runs a wake script that, under a lock and only if no VMM is running, puts the snapshot's disks back (reflink copies taken at the snapshot) and restores, waits for the guest's port 5432, then splices the connection to the guest. The client times `psql -c 'select 1'` through the holder, from start to answer; then a second connection with the guest awake; then the guest is stopped and the cycle repeats from the same snapshot. 5 cycles per hypervisor.

| Hypervisor | Wake: first connection to answer, median (range), s | Awake: connection to answer, median (range), s |
|---|---|---|
| FC v1.18 (`File`) | **0.232 (0.227 to 0.282)** | 0.047 (0.046 to 0.053) |
| CH v55 (`ondemand`) | **0.362 (0.344 to 1.129)** | 0.047 (0.045 to 0.049) |

A sleeping Postgres answers its first query in about a quarter to a third of a second, well under the 2 s the sandbox-postgres plan counts as "meets resume in seconds well". The wake is restore plus psql's connection setup and authentication through the holder (about 0.05 s, the "awake" column); CH's first cycle (1.13 s) is likely the image being read from disk into the page cache for the first time. The snapshot was in the host's page cache in the other cycles: a wake from cold storage would add the image read. Restores always matched their disks (each cycle restored the snapshot's own disk copies), as the platform rule at the top requires.

### A 3 GiB migration fits in the pod (untimed)

The largest guest that a migration inside one 7 GiB pod can hold twice: a 3 GiB CH guest (the fill did not apply; see the Q2 correction), pgbench read-write running, migrated from `hA` to `hB` (`q2mig.sh fit3g`). It completed in 2.5 s with 24 ms CH-reported downtime and a 27 ms client-seen gap; no errors, invariant holds, `pg_amcheck` clean. The pod's memory peaked at 4.2 GiB with no OOM event; with a real 2.1 GiB fill the source holds about 2 GiB more of touched memory, which the filled 3 GiB run in hold q2a tests; a 5 GiB guest would need the pod's limit raised.

## What was cut

- The 5 GiB migration (no window left for a budget raise) and filled 2 GiB repeats 4 and 5 and the filled 1 GiB repeat (three filled 2 GiB runs plus five near-idle ones stand).
- The memory-touch comparison ran untimed instead of under the lock.
- FC `Unsafe` against `Writeback`: one read-write run, not three.

## Stand-ins, and which way each one bends the numbers

- **The migration link is a virtual network inside one pod** (veths and a Linux bridge, all in one kernel, sharing the pod's 3 CPUs). Optimistic on bandwidth and latency: unshaped it carried 1.3 to 2.7 GiB/s with sub-millisecond round trips and no loss, more than a 10 GbE link (about 1.1 GiB/s) and far more than a busy one. Pessimistic in one way: source and destination VMMs, Postgres and pgbench all share the same 3 CPUs, so the copy competes with the workload. The `iii` run shapes the destination's link with `tbf` to 1 Gbit/s, to see a slow link; the computed table carries the measured rates to larger guests and real link speeds.
- **The disk is one shared file on one host, not a replicated volume.** Optimistic: a migration moves no disk data and needs no device handover, promotion or resync; the destination opens the same file. A real Portable volume (DRBD under dm-thin, ADR 0019) adds the demote/promote and epoch step to the pause, and every write in the guest pays the replication round trip. The disk handover timeline above shows where that step fits, not what it costs.
- **Nested virtualization on AMD** (KVM inside a Hyper-V guest). Pessimistic for everything that exits to the hypervisor (virtio-blk and virtio-net I/O, timers, interrupts, page faults on lazy restore), which is exactly what a cloud VM node gives, so it is representative of "MicroVM on cloud VMs" and pessimistic for bare metal. Intel nested virtualization or another outer hypervisor may differ.
- **Snapshot images and disks were in the host's page cache** (just written, on local NVMe). Optimistic for restore: a restore from cold storage or across the network reads the full RAM-sized image first (FC `File` and CH `ondemand` fault it in as touched, so their first answer stays fast but the warm-up after is slower).
- **Small guests** (1 to 3 GiB) because of the pod's 7 GiB. Larger guests appear only in the computed table, labelled as computed.

## What could not be verified

- **Bare metal, Intel, or another outer hypervisor.** Every number is KVM nested inside Hyper-V on one AMD host.
- **A real network between two hosts**, and so a real migration bandwidth: the link was a bridge inside one pod; larger guests and real links appear only in the computed table.
- **A replicated volume under a live move**: no DRBD, dm-thin or epoch step was in the path. The disk-handover timeline shows where the step fits, not what it costs or whether DRBD's auto-promote accepts the 93 ms overlap.
- **Guests larger than 3 GiB**: the pod's memory limit holds two copies of the guest during a migration.
- **FC live migration**: Firecracker has none, so Q2 is CH only.
- **Durability against a host crash with FC's default cache mode**: shown by syscall count (0 `fsync`), not by losing power.
- **Restores from a cold image** (from disk not in page cache, or from another node): every restore read a just-written image.
- **Removing memory reliably**: FC never finished an unplug; CH's left 56 MiB.
- **Guest kernel variants**: one FC CI kernel for both hypervisors; CH's own recommended kernel config was not tried.

## What this means for the ADRs and open questions

Sentences to change (this note does not edit the ADRs):

- **ADR 0019**, after "A MicroVM instance gets it as virtio-blk, with ext4 or XFS inside the guest.": add "Under Firecracker the drive uses `cache_type: Writeback`; the default ignores guest flushes (observed: 0 host `fsync` calls for 200 commits)."
- **ADR 0019**, live moves: add "Cloud Hypervisor's destination opens the disk after the source has paused and released its lock, so no write comes from both sides, but the source keeps the device open until the move completes (about 0.1 s observed). A single-primary DRBD volume therefore needs either a short dual-primary window in which no writes occur, or a Cloud Hypervisor change that closes the source's disks where it already releases their locks. The epoch advances between the source's pause and the destination's open."
- **ADR 0019** (or ADR 0013), snapshots: add "A memory snapshot records the volume and epoch it was taken with, and a restore onto any other volume state is refused; restoring over a changed disk silently loses acknowledged commits (observed)."
- **ADR 0013**, Consequences: "with resume in seconds" becomes "with resume in about 0.1 to 0.35 s from a local snapshot for a MicroVM instance (measured under nested virtualization)"; add "Firecracker cannot change vCPUs after boot or migrate; Cloud Hypervisor can hot-add vCPUs and memory and migrates live."
- **design.md, Hypervisor:** answer: "Cloud Hypervisor. It migrates live (about 20 ms pause for a 1 to 3 GiB Postgres guest under write load, measured), hot-adds vCPUs and memory, and writes snapshots 5x faster than Firecracker; Firecracker restores faster (0.1 s against 0.2 to 0.35 s) but has no live migration."
- **design.md, MicroVM default on cloud VMs:** answer: "Yes. Under nested virtualization (AMD, Hyper-V) Postgres kept its read-only throughput (115 to 123% of runc), lost about a third of commit-bound throughput on a shared virtual disk (rough), and random memory access ran at 80 to 86%; gVisor lost about half of read-only throughput on the same node."
- **design.md, Live move cutover:** answer: "Pre-copy is enough: the pause is the memory dirtied during the last pass at link speed plus about 10 ms (measured 17 to 84 ms for 1 to 3 GiB at up to 1 GiB/s of dirtying). Total time is guest RAM over link speed. A writer faster than the link never converges; the move must then be cancelled, not forced (a forced cutover paused for 4.5 s). Set `downtime_ms` to the pause budget; computed figures for 8 to 64 GiB are in the spike note."
- **design.md, Vertical resize:** answer: "Memory grows live in both hypervisors (under 0.5 s), vCPUs only in Cloud Hypervisor (onlined by the guest agent); removing memory is slow or partial; `shared_buffers` needs a restart, so a move or restart is the only way to shrink."

## Objects left in place

In namespace `nextgen-spike`, labelled `track=microvm`: pod `mvm-node` (privileged, 3 CPU / 7 GiB limits, emptyDir `/work` with the guest image, about 2.9 GiB). Inside it only: named netns `hA` and `hB`, bridge `sw0`, veths and taps. No loop device, no other host object. The benchmark lock is not held.

## How to rerun

`experiments/microvm-spike/rerun.sh` (creates the pod if missing, runs `setup.sh`, then one boot, one snapshot/restore per hypervisor and one migration under the benchmark lock).

Scripts used for the timed runs: `q1boot.sh`, `q1snap.sh`, `q1cons.sh`, `q2mig.sh`, `q2disk.sh`, `q3.sh`, `q4hotplug.sh`, `q5wake.sh`, `fcnet.sh`, with `batch.sh` running each hold's steps. The guest agent's shell has a short `PATH`: call guest binaries by full path (the `memload` correction).

## Recommendation

**Use Cloud Hypervisor for MicroVM instances, and keep MicroVM the default on cloud VMs.**

- Cloud Hypervisor is the only one of the two that does what ADR 0013 builds on. It migrates live: about 20 ms client-seen pause for 1 to 3 GiB Postgres guests under write load, with zero client errors and clean checks in every run. It hot-adds vCPUs and memory. It snapshots in 0.12 s against Firecracker's 0.6 to 1.0 s. Its restores (0.2 s `ondemand`, 0.35 s `copy`) are slower than Firecracker's 0.1 s but well inside "resume in seconds". The two are within 7% of each other for Postgres.
- Firecracker's default drive cache mode drops guest flushes. Firecracker cannot change vCPUs after boot, and it has no migration. Its advantages here were a faster restore and a slightly faster boot to init.
- Nested virtualization costs commit-bound and memory-random work, not in-memory reads. The cost is small enough for MicroVM to stay the default on cloud VMs: about a third of read-write TPS (rough) and 15 to 20% on random memory access. gVisor, the alternative isolation, gave up half of read-only throughput on the same node.

Whatever the hypervisor, the platform must:

- tie every memory snapshot to its volume epoch and refuse anything else (top of this note);
- cancel, not force, a migration that does not converge;
- set `downtime_ms` to the pause budget;
- online hot-added vCPUs from the guest agent;
- for DRBD, either allow a brief dual-primary window or change CH to close the source's disk fds when it releases their locks.

**What would change this recommendation:**

- **Dropping live moves.** Firecracker's smaller restore time and simpler device model would then weigh more; the choice would come down to Q5 wake times and operational maturity.
- **Real hosts.** If CH migration on real hosts with a replicated volume adds more than the budget to the pause: the volume handover was observed, not measured with DRBD.
- **Bare metal, or another outer hypervisor.** A measured nested-virtualization cost much larger than here, especially on commits, would argue for MicroVM only on bare metal and the Sandbox class on cloud VMs.
- **Large guests with heavy writers.** If production databases are large writers on 10 GbE, the computed table says pre-copy alone fails. That would need throttling or post-copy, which CH does not offer, or a restart-based move.

## Independent verification

By a separate verifier, 2026-12-08 from 06:40 US Eastern, in its own pod `mvm-verify` (label `track=microvm`, privileged, 3 CPU / 7 GiB limits, 100m / 256 MiB requests because the node had no room for larger requests, emptyDir `/work` capped at 5 GiB). The guest image was built fresh in that pod with the author's `mkimg.sh` (same base image, same CH v55, FC v1.18 and kernel 6.18.62). Scripts: `experiments/microvm-spike/verify/` (`vsetup.sh`, `v1stale.sh`, `v2cache.sh`, `v3hand.sh`, `v4prep.sh`, `v4snap.sh`, `v5hotplug.sh`, `pod.yaml`), with the author's `lib.sh` and, for timed runs, `q1snap.sh` and `q2mig.sh`. Raw output is in `verify/results-*.txt`. Each snapshot image was deleted as soon as its result was recorded. The pod is left in place.

### 1. Old memory snapshot restored over a changed disk

**Claim:** restoring an old memory snapshot over a disk that has changed since silently loses acknowledged commits, with no error.

**Firecracker v1.18** (`v1stale.sh fc`, 1 GiB guest, `Writeback`): 100 rows committed one per transaction and acknowledged (ids 1 to 100), checkpoint, pause, full snapshot, resume; 100 more rows committed and acknowledged (ids 101 to 200, `count(*)` = 200); clean Postgres stop, unmount, VMM stop. The disk's SHA-256 changed between snapshot and stop. Then the old snapshot was loaded over that disk:

| When | What Postgres reported |
|---|---|
| Snapshot load | HTTP 204, no error; VMM log and serial console silent; first answer after 0.120 s |
| Immediately | `count(*)` = 100, max id 100 |
| New writes | 5 inserts acknowledged as ids 101 to 105 (ids reused); `checkpoint` succeeded |
| After 1, 2, 3 min | one more insert each, all acknowledged; counts 105, 106, 107; no error |
| Guest `pg.log`, guest `dmesg` | nothing beyond the normal boot lines (no ext4 error, no Postgres error) |
| Host `e2fsck -fn` after a clean stop | clean |
| Cold boot on the same disk | **108 rows: the 100 "before" rows plus the 8 written after the restore. The 100 acknowledged rows with ids 101 to 200 are gone**, and ids 101 to 108 now name different rows. |

**Held, on Firecracker**, and worse than the note says in one respect: the restored guest hands out the lost rows' primary keys again, so anything outside the database that recorded an id from the lost commits now points at a different row.

What identifies the disk in a Firecracker snapshot: the `state` file (25 KB) contains the drive ids and host paths (`rootfs`, `data`, `/work/img/F-root.ext4`, `/work/img/F-data.ext4`), the kernel path, the command line and the MAC. The format is binary and I read only its printable strings, so a numeric field cannot be ruled out, but Firecracker loaded it over a changed disk without a word, so whatever it records, it does not check the disk contents. The path is the same before and after the change.

**Cloud Hypervisor v55** (`v1stale.sh ch`, same steps): the restore succeeded with no error in the VMM log, first answer after 0.348 s, `count(*)` = 100, new inserts acknowledged as ids 101 to 105, checkpoints fine, one insert a minute for 3 minutes all acknowledged, no error in `pg.log` or `dmesg` (only the root disk's ext4 journal replay, "recovery complete"), host `e2fsck -fn` clean. Cold boot: **108 rows, the same pattern as Firecracker: 100 acknowledged rows lost, their ids reused.** **Held, on Cloud Hypervisor.**

What identifies the disk in a Cloud Hypervisor snapshot: `config.json` lists each disk by id and host path with its options (`path`, `readonly`, `direct`, `image_type`, `sparse`, `lock_granularity` and so on). There is no size, generation, modification time or content hash. `state.json` holds serialized device state; a text search found no disk key in it, though I did not decode it. CH took its disk lock and opened the file without complaint.

**So neither hypervisor can detect this; the platform must record the disk state itself.** A path is not enough, because the path does not change. The platform has to store, with every memory snapshot, an identifier of the exact disk state the snapshot belongs to (the volume's epoch or generation, or a dm-thin/DRBD snapshot id taken in the same pause) and refuse a restore whose volume has moved on. Restoring an old memory image safely means restoring the matching disk snapshot with it, never the current disk.

### 2. Firecracker drive cache mode

**Claim:** with the default `Unsafe`, 200 guest commits cause 0 host `fsync`; with `Writeback`, 204.

`v2cache.sh Unsafe|Writeback`: FC v1.18, 1 GiB guest, fresh data disk, 200 single-row autocommit inserts, `strace -f -y -e trace=fsync,fdatasync,sync_file_range` attached to the FC process for exactly those commits.

| `cache_type` | Guest `write_cache` | Host fsync-family calls for 200 commits | After 50 more acked commits, `kill -9` of FC, cold boot |
|---|---|---|---|
| `Unsafe` (default) | `write through` | **0** (two runs) | all 250 rows present |
| `Writeback` | `write back` | **200 on the data file** (first run 202: 200 on data, 2 on root) | all 250 rows present |

**Held.** The count is exact for the commits alone (the author's 204 included a few root-disk or background flushes). A hard kill of the VMM loses nothing in either mode, as the author predicted: the writes are already in the host page cache, which outlives the process. So the cost of `Unsafe` is not visible to a process-kill test; it is a host crash or power loss, which could not be tested here. Under `Unsafe` the guest never sends a flush, so nothing forces those pages to the NVMe before the commit is acknowledged.

A trap for anyone repeating the kill test: my first attempt lost the guest's `pg_hba.conf` line in both modes (Postgres then refused connections) because the init script appends it without `fsync` and the guest died within its dirty-writeback window. That is ordinary guest crash behaviour for unsynced files, not a cache-mode effect; the script now runs `sync` in the guest before the test (`results-v2-nosync.txt` keeps the failed attempt).

### 3. Cloud Hypervisor disk handover during live migration

**Claim:** the destination opens the disk only after the source has paused, stopped I/O and unlocked; no write comes from both sides; both hold the file open for about 93 ms.

`v3hand.sh normal` (adapted from the author's `q2disk.sh`): 1 GiB guest, pgbench scale 5, pgbench read-write `-c 4` plus four loops of single-row inserts (1,600 acknowledged ids logged) running through the move; `strace -f -tt -y` on both VMMs for `openat`, `close`, `fcntl`, `flock`, `pwrite*`, `write`, `fsync`, `fdatasync`, `io_uring_enter`; a 2 ms poll of both processes' fds on the data file. CH v55 does its disk I/O through io_uring, so data writes appear as `io_uring_enter` on a ring fd, not as `pwrite`; the timeline below uses those. One run, under strace, so its times are stretched (CH reported a 491 ms downtime against the author's 17 ms unstraced).

| Time (s, one clock) | Event |
|---|---|
| 58.98 | source's last `io_uring_enter` (any disk) |
| ~59.28 | source `paused`, then `snapshotting` |
| 59.384 | source releases its OFD write lock on the data file (`F_UNLCK`) |
| 59.414 | destination has the data file open (poll) |
| 59.464 | destination takes the OFD write lock (`F_WRLCK`) |
| 59.497 | source closes its last data-file fd |
| 59.507 | destination's first `io_uring_enter` |

Both had the file open for about 83 ms (author: 93 ms). The source's last disk submission was 0.5 s before the destination's first, and the lock passed cleanly. 1,600 of 1,600 inserts acknowledged, zero errors. **Held as stated** for a successful move: no instant in which both were writing.

**What the source does if the destination fails right after taking the disk** (`v3hand.sh killdst`: the poll `kill -9`s the destination the moment it has the data file open, 35 ms after the source released its lock, before the destination locked it): the source logged `Migration failed: Socket error`, **resumed the VM by itself** ("Resumed VM successfully after failed migration"), Postgres carried on (1,600 of 1,600 inserts acknowledged, pgbench without errors), and `ch-remote send-migration` **exited 0 with no output**. The source's strace shows **no new `F_WRLCK` after its `F_UNLCK`**: it went on writing the disk (io_uring submissions 14 s later) without holding its lock. A second run (`results-v3-killdst2.txt`) confirmed it from the kernel's lock table: one lock on the data file's inode before the move, none on the data or root disk afterwards while the resumed source was running and taking writes. A third run (`v3hand.sh killlock`, `results-v3-killlock.txt`) killed the destination 2 ms after it had taken its `F_WRLCK` on the data file, that is, after it had fully taken the disk: same outcome, the source resumed, wrote on, held no lock, and no client saw an error. So:

- After any failed migration CH v55's source writes on without its disk lock, and the lock no longer protects the disk against a second opener.
- If the destination is not dead but cut off (partition, hung control plane, a stalled receive that later completes), the source auto-resumes while the destination may still resume the same guest: two writers on one disk. On one host file nothing stops that; with DRBD only the single-primary rule would.
- The caller cannot tell success from failure by `ch-remote`'s exit code; it must read the event monitor (`migration-finished` against `migration-failed`) or `info`.

**Not in the author's note, and the most important finding in this section.** The platform must fence the old side itself (the volume epoch, or DRBD demote), not rely on CH's lock, and must treat a migration as failed or succeeded only from CH's events.

### 4. Timed reruns (NOT under the lock: taken under contention)

Items 1 to 3 ran until about 07:01, after the last window in which this track may start a hold (minutes 30 to 59, before 07:00), so these ran without the benchmark lock, while other tracks may have been using the disk. No lock was taken in the store track's half hour. Read them as a check of the pattern, not as replacement numbers. Three runs each.

Restore to first answer, 1 GiB idle guest (`v4snap.sh`, like the author's `q1snap.sh` but restoring over the snapshot's own disk instead of reflinked copies, to stay under 5 GiB):

| | Author (under lock, 5 runs) | Verifier (no lock, 3 runs) |
|---|---|---|
| FC `File` | 0.106 s (0.097 to 0.133) | 0.107 s (0.102, 0.107, 0.121) |
| CH `copy` | 0.350 s (0.349 to 0.355) | 0.349 s (0.349, 0.349, 0.352) |
| CH `ondemand` | 0.200 s (0.195 to 0.221) | 0.194 s (0.187, 0.194, 0.208) |
| Pause + snapshot, FC / CH | 0.64 s / 0.12 s | 0.57 s (0.56 to 1.01) / 0.11 s |

Live migration, 2 GiB guest, pgbench read-write `-c 4` scale 30, no memory fill (the author's near-idle case), the author's `q2mig.sh` unchanged (`q2mig.sh vN 2048 0 0 0 300`):

| | Author (under lock, 5 runs) | Verifier (no lock, 3 runs) |
|---|---|---|
| Total | 0.77 s (0.72 to 0.85) | 0.756 s (0.655, 0.756, 0.792) |
| Client-seen gap (`select 1` probe) | 21 ms (19 to 28) | 25 ms (23, 25, 26) |
| CH-reported downtime | 17 ms (16 to 26) | 24 ms (23, 24, 26) |
| Client errors; invariants; `pg_amcheck` | 0; hold; clean | 0; hold; clean in all 3 |

**Held.** Restores match to within a few milliseconds. The migration pause came out a few milliseconds longer without the lock, within the author's range at the top end. As the author's own correction says, these are near-idle guests: CH sent 2 GiB in one pass at about 3 GiB/s and the last pass carried only 13 to 15 MiB. I did not rerun the filled or dirtied cases.

### 5. Hot-plug (untimed, no lock)

`v5hotplug.sh` is the author's `q4hotplug.sh` with one change to fit the 5 GiB volume (FC reuses CH's disk copies). Read-only pgbench `-c 8` ran across every step; all completed without errors (17,700 to 20,500 TPS).

| | Author | Verifier |
|---|---|---|
| CH vCPU 2 to 4 | present in 0.09 s, stay offline, online by hand 0.08 s | present in 0.08 s, still offline after 3 s, online by hand 0.09 s |
| CH vCPU 4 to 2 | guest offlines them itself, 0.08 s | same, 0.08 s |
| CH memory +2 GiB (virtio-mem) | MemTotal 984 to 3,032 MiB | same, visible in 0.07 s |
| CH memory -2 GiB | best-effort | full, MemTotal 1,058 MiB in 0.20 s (the guest was not using it) |
| FC vCPU change | refused: "not supported after starting the microVM" | same message for `PUT` and `PATCH /machine-config` |
| FC memory +2 GiB | 0.47 s | 0.19 s, MemTotal 3,032 MiB |
| FC memory -2 GiB | slow, partial | after 45.6 s still 16 MiB plugged, MemTotal 1,000 MiB |

**Held.** CH adds vCPUs (onlining is the guest's job) and memory; FC adds memory only and cannot change vCPUs. The author's 2.2 GiB fill step did nothing here either: `memload` was not installed in this pod, so "used" stayed at 784 MiB.

### CPU vulnerability mitigations: guest against node

Read from `/sys/devices/system/cpu/vulnerabilities/` in a CH guest (kernel 6.18.62) and on the node, at the same moment. They differ in two lines: `tsa` (node "Mitigation: Clear CPU buffers", guest "Not affected") and `spectre_v2` STIBP (node "always-on", guest "disabled"). `spec_rstack_overflow` is "Vulnerable: Safe RET, no microcode" in both. Clearing CPU buffers on every return from the kernel makes system calls dearer on the node than in the guest, which is the likely reason the note's read-only pgbench in the guests came out at 115 to 123% of the plain container: the comparison is not like for like, and those ratios should not be read as "nesting costs nothing". The read-write 63% stands as the closer measure of nesting cost, roughly.

### What was overstated or missing

- **Item 3 missed the failure path, and it matters most.** On a failed migration CH v55 resumes the source by itself, keeps writing without re-taking its disk lock, and `ch-remote send-migration` exits 0. The note's "no write comes from both sides" is true only for a migration that succeeds.
- Item 1 is understated: the restored database reuses the lost rows' ids, so external references to them silently point at new rows.
- "A snapshot records the volume and epoch it was taken with": neither hypervisor can do this; both record only the path. It must be platform metadata.
- Item 2: 200 `fsync` calls for 200 commits, not 204 (the extra 4 are other flushes). Unchanged in substance.
- Read-only ratios above 100% come from different kernel mitigations on node and guest, not from the guests being faster.

### Corrected sentences for ADRs 0013 and 0019 (where they differ from the author's)

- **ADR 0019**, snapshots: "A memory snapshot is valid only with the exact volume state it was taken with. Neither Cloud Hypervisor nor Firecracker records or checks that state (both store only the disk path), so the platform stores the volume's epoch, or a volume snapshot taken in the same pause, with each memory snapshot and refuses any restore whose volume has moved on. Restoring over a changed disk loses acknowledged commits with no error and reuses their ids (observed on both)."
- **ADR 0019**, live moves (replace the author's sentence's last part): "... the source keeps the device open until the move completes (about 0.1 s observed). If the move fails, Cloud Hypervisor resumes the source on its own and writes on without its disk lock, and `ch-remote` reports success; the platform therefore decides the outcome from CH's events and fences the losing side through the volume (epoch or DRBD role), never through CH's lock."
- **ADR 0013**, Consequences: keep the author's "resume in about 0.1 to 0.35 s from a local snapshot" (reproduced); add "a failed live move resumes the source automatically, so the move protocol must fence the destination before it may resume."

### Objects left in place (verifier)

Pod `mvm-verify` in `nextgen-spike`, labelled `track=microvm` (privileged, 3 CPU / 7 GiB limits, emptyDir `/work` under 5 GiB holding the guest image, a scale-30 data disk and the run directories; every snapshot image deleted). Inside it only: netns `hA`, `hB`, bridges, veths and taps from the author's `net.sh`. No loop device, no module loaded. The benchmark lock was never taken by the verifier.
