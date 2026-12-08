# Sandbox Postgres spike: Postgres under gVisor, with checkpoint, fork and wake

Spike run on the night of 2026-12-07 to 2026-12-08. It tests [ADR 0013](../adr/0013-isolation-classes.md) (the Sandbox class can snapshot, restore, clone and scale to zero, "with resume in seconds"), [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) (a Sandbox instance gets its Portable volume as a filesystem mounted on the host on top of dm-thin) and the design's planned demonstration, serverless Postgres with branches (design.md, end of Build order). Questions 1, 2 and 4 ran on one amd64 cluster node; question 3 ran in an arm64 VM on a laptop, because the cluster node has no dm-thin target and may not be changed. Code: `experiments/sandbox-postgres/`.

## Answers

| Question | Measured | Verdict |
|---|---|---|
| 1. Postgres under runsc, and its cost | Runs (needs a `/dev/shm` tmpfs). Read-only TPS 44% of runc (systrap, netstack), 56% (systrap, host network), 58% (KVM, nested). Read-write 93–98%, fsync-bound. Nested kata (Cloud Hypervisor) read-only 142% of runc. | Viable: above the 30% floor everywhere, near or above the 50% line except netstack read-only (44%). |
| 2. Checkpoint and restore consistency and time | Warm 500 MB Postgres under load: checkpoint 235 ms, first answer 148 ms after `runsc create`, all checks pass in every run (no acknowledged commit lost, pgbench invariant, `pg_amcheck --heapallindexed`, writes, checkpoint, WAL switch). Open connections are reset. A stale image restored onto a changed directory serves old data and loses writes. Netstack loses its address across restore unless re-added. | Pass, if the image is always paired with the volume snapshot taken with it. |
| 3. Fork on dm-thin; disk-only branch (arm64 VM, indicative) | Full fork with memory 447 ms median, origin frozen 47 ms, both copies consistent and independent. Disk-only branch 3.6 s to first answer (crash recovery). Copy-on-write penalty not measurable in this VM (4 KiB random writes at 70% and 84% of baseline in the first 5 s, then back). | Pass; the penalty needs real NVMe. |
| 4. Wake on first connection | Proxy or NFQUEUE hold: 62–131 ms from cache, 0.4–0.5 s past the cache, no client error, no SYN retransmit. Drop (all eBPF can do): +1 s per wake. | Pass with a userspace hold or proxy; eBPF alone does not meet a sub-second wake. |

The demonstration (serverless Postgres with branches) can run on the Sandbox class. "Resume in seconds" in ADR 0013 undersells it: resume measured in the low hundreds of milliseconds.

## The questions

1. Does Postgres run under `runsc`, and what does it cost? pgbench read-only and read-write under runc, runsc systrap, runsc KVM, and in a kata pod.
2. Does `runsc checkpoint` and `restore` of a running Postgres with a bind-mounted data directory give a consistent database? How long does each step take, and how big is the image?
3. Fork: checkpoint plus a dm-thin snapshot, restored as a second instance at a new address, both taking divergent writes. And the disk-only branch: snapshot a running instance's volume and cold-start Postgres on it.
4. Wake on first connection: with the instance checkpointed and stopped, a client connects and the host holds the connection while restore runs. A userspace proxy against an nftables NFQUEUE hold of the SYN.

The thresholds used to judge the results are this spike plan's, not the design's: runsc at or above 50% of runc TPS on both modes means the Sandbox class is a viable home for the demonstration, below 30% on read-write means it waits for MicroVM; connect to first answer at or under 2 s meets "resume in seconds" well, up to 5 s meets it, over 5 s fails; checkpoint under 5 s; dm-thin snapshot under 100 ms; full fork under 5 s; any lost acknowledged commit or failed invariant is a hard failure.

## The setup

**The cluster node** is a 24-vCPU amd64 VM on a Ryzen 9 5900XT with NVMe, itself running under Hyper-V with nested virtualization, on Talos Linux with kernel 6.18.58. Everything ran in two pods, both limited to 2 CPUs:

- `sbpg-node`: a privileged runc pod from `postgres:17-bookworm` (Postgres 17.12), 2 CPU and 5 GiB, with a 12 GiB emptyDir at `/work` (XFS on the node's NVMe-backed virtual disk). gVisor runs inside it. Spec: `node-pod.yaml`.
- `sbpg-kata`: the same image under the `kata` RuntimeClass, 2 CPU and 4 GiB of limits, privileged, PGDATA on an emptyDir. Spec: `kata-pod.yaml`. Kata runs **Cloud Hypervisor** here (the guest's DMI string is `Cloud Hypervisor cloud-hypervisor`, and it reports `Hypervisor detected: KVM`), so this is Postgres in a microVM under nested virtualization: a KVM guest inside the Hyper-V guest. The guest kernel is 6.18.35; it sees 3 vCPUs and 6 GiB, and its root filesystem and emptyDirs are virtiofs.

**gVisor** `runsc` release-20261130.0 (spec 1.2.1), downloaded as the release tarball. Every call uses the same top-level flags, which checkpoint and restore require: `runsc --root=/work/rs --network=host --platform=systrap` unless a row says otherwise.

**The OCI bundle** (`bundle.sh`): the rootfs is a copy of the pod's own root (486 MB), read-only, shared by every bundle. Postgres runs as uid 999 with `-c listen_addresses=* -c shared_buffers=512MB -c max_connections=50`. PGDATA is a bind mount of a host directory (`rbind,rw`), `initdb --auth=trust` run outside the sandbox. `/var/run/postgresql`, `/tmp` and `/dev/shm` are tmpfs.

**Networking** (`mknet.sh`): each instance gets its own network namespace with a veth pair, `10.77.<n>.2` inside, `10.77.<n>.1` outside in the pod. With `--network=host`, gVisor uses the host network stack of that namespace. Clients run in the pod and connect over TCP.

**Gate.** Postgres started under runsc systrap with host networking and answered `select version()` over TCP, and a table written from inside landed as `base/5/16384` in the host directory. The first attempt failed: the default `runsc spec` has no `/dev/shm` mount, and Postgres stopped with `FATAL:  could not open shared memory segment "/PostgreSQL.410123206": Permission denied`. Adding a tmpfs at `/dev/shm` with `mode=1777` fixed it.

## Results

### Q1. Throughput

pgbench scale 30 (about 450 MB, fits in `shared_buffers=512MB`), `-c 4 -j 2`, 60 s per run, over TCP, client in the same pod (so client and server share the pod's 2 CPUs). Read-only is `-S`. Every server in the node pod sits behind its own veth in its own network namespace, runc included. Taken under the shared benchmark lock. Raw output: `results/q1-*.txt`.

| Row | Runtime | Platform | Network | PGDATA on | RO TPS (median of 3) | RW TPS (mean of 2 interleaved rounds) | RO % of runc | RW % of runc | RO latency ms | RW latency ms |
|---|---|---|---|---|---|---|---|---|---|---|
| a | runc | – | pod netns via veth | XFS emptyDir | 22,100 | 636 | 100% | 100% | 0.18 | 6.29 |
| b | runsc | systrap | netstack (`--network=sandbox`) | XFS, bind mount | 9,811 | 599 | 44% | 94% | 0.41 | 6.68 |
| c | runsc | systrap | host (`--network=host`) | XFS, bind mount | 12,386 | 590 | 56% | 93% | 0.32 | 6.78 |
| d | runsc | KVM (nested) | netstack | XFS, bind mount | 12,910 | 623 | 58% | 98% | 0.31 | 6.42 |
| e | kata (Cloud Hypervisor, nested) | – | guest loopback | virtiofs emptyDir | 31,309 (mean of 2) | 840 (1,166 and 513) | 142% | 132% | 0.13 | 5.6 |
| f | kata (Cloud Hypervisor, nested) | – | guest loopback | ext4 on an in-guest loop device, file on virtiofs | 31,545 (mean of 2) | 383 (467 and 298) | 143% | 60% | 0.13 | 11.0 |

**The kata rows are not like-for-like on the network.** In kata, pgbench and Postgres share the guest and talk over the guest's loopback; in rows a to d the client crosses a veth into another network namespace. The kata container is held to 2 CPUs by its cgroup inside a 3-vCPU guest, so CPU is comparable. A runc read-only run over loopback inside its own netns gave 22,315 TPS (0.18 ms), the same as over the veth, so the network path does not explain kata's lead: nested kata (Cloud Hypervisor) served read-only queries about 1.4 times as fast as runc in a pod on the same node. Why was not investigated. Kata's runs took 2 instead of 3 repeats per mode to fit a 10-minute lock slot. Row e's read-write fell from 1,166 to 513 TPS between rounds; with virtiofs in between, whether every fsync reached the disk was not verified.

Read-only runs were steady (each row's three runs within 8% of each other). Read-write is bound by fsync on the node's shared virtual disk: every row lands near 600 TPS at about 6.5 ms per transaction, so gVisor's CPU cost disappears behind commit latency. The read-write rounds above ran a, b, c, d back to back, twice, so drift hits every row alike. Earlier back-to-back read-write runs of a single row varied far more (runc: 1,581, 755 and 557 TPS; runsc host network: 420, 492 and 377 TPS) as other tracks' load on the same disk came and went, so read-write figures here are rough. A third interleaved round was cut when the benchmark lock was time-sliced.

Read: gVisor costs read-only throughput most, where each query is a few syscalls and network round trips: systrap with netstack keeps 44% of runc, host networking 56%, and the KVM platform (nested) 58% even with netstack. Under write load that waits on the disk, the cost was within noise of runc on this machine.

### Q2. Checkpoint and restore

Instance on runsc systrap with host networking in its own netns, PGDATA a bind mount of a host directory. One cycle (`ckpt.sh`): warm the buffers with `pg_prewarm` on `pgbench_accounts` and its index; start a writer that inserts one id per commit and logs the last acknowledged id, and `pgbench -c 2` read-write; after 5 s, `runsc checkpoint` (the sandbox stops); `runsc delete`, `create`, `restore -detach` from the image in the same netns; poll a fresh `select 1` connection every 5 ms; `runsc wait --restore`. Then the checks, then a clean stop (SIGINT to Postgres), a cold `runsc run` on the same directory, and the checks again. All restore timings start at `runsc create`. Under the benchmark lock. Raw output: `results/q2a.txt`, `results/q2b.txt`.

| Image | checkpoint ms | image MB (`pages.img` / kernel state `checkpoint.img`) | create + restore ms | first answer ms | `wait --restore` returns ms | checks |
|---|---|---|---|---|---|---|
| warm, scale 30, under load, run 1 | 234 | 505 (529,170,432 B / 240,526 B) | 66 | 151 | 158 | all pass |
| warm, run 2 | 235 | 502 | 61 | 133 | 140 | all pass |
| warm, run 3 | 249 | 503 | 64 | 148 | 155 | all pass |
| **warm, median** | **235** | **503** | **64** | **148** | **155** | |
| idle, fresh, scale 1 | 135 | 53 | 57 | 97 | 104 | all pass |
| idle, `restore --background=false` | 53 | 43 | 57 | 98 | 105 | all pass |
| warm, `checkpoint --compression=flate-best-speed`, `restore --background=false` | 298 | 46 (one 47,531,411 B `checkpoint.img`) | 277 | 319 | 326 | all pass |
| warm, `restore --background=false` | 229 | 504 | 103 | 146 | 153 | all pass |
| warm, `restore --direct-io=on` | 235 | 505 | 70 | 368 | 386 | all pass |
| warm, netstack (`--network=sandbox`), first try | 243 | 510 | 63 | never (gave up at 60 s) | 60,400 | failed: `No route to host` |
| warm, netstack, address re-added before `create` | 229 | 489 | 66 | 145 | 152 | all pass |

Background loading (`restore --background`, on by default, needs an uncompressed image) made no difference to the first answer here: 148 ms with it, 146 ms without. The image was in the page cache in both cases; `--background=false` only moved about 40 ms from after `restore` returns to before. Compression cut the image elevenfold (505 MB to 46 MB, pgbench rows are mostly blank padding, so real data will compress less) and cost about 170 ms on restore. `--direct-io=on`, which bypasses the page cache and so stands in for an image not cached on the node, more than doubled the time to the first answer (368 ms). An image fetched from another node or from object storage would be slower again; not measured.

**Netstack restore loses the network unless the runner puts the address back.** With `--network=sandbox`, `runsc create` takes the IP address off the interface in the network namespace and gives it to gVisor's own stack; when the sandbox stops (at checkpoint), the address is not returned. A restore into the same namespace then starts with no address, the restored Postgres is unreachable, and clients see `psql: error: connection to server at "10.77.2.2", port 5432 failed: No route to host` (no error from `runsc restore` itself, which returned 0). The interface in the namespace showed `esb2@if10 UP` with no address after the checkpoint, the address back after `ip addr add`, and none again after `runsc run`. Re-adding the address before every `create` fixed it, and the netstack cycle then matched host networking (145 ms to first answer, all checks pass). A node agent using netstack must hold the instance's addresses itself and re-apply them before each create or restore. With `--network=host` the namespace keeps its addresses and nothing is needed.

"All pass" means, after the restore and again after the clean stop and cold restart: `max(id)` in the writer's table at least the last acknowledged id (no acknowledged commit lost); the pgbench invariant `sum(abalance) = sum(bbalance) = sum(tbalance) = sum(delta)`; `pg_amcheck -a --heapallindexed` exit 0; a new insert succeeds; `CHECKPOINT`, `pg_switch_wal()` and a second `CHECKPOINT` succeed. These last three answer the kagent lead (SQLite returned `SQLITE_READONLY_DBMOVED` after a memory restore): Postgres's open data files, its WAL and checkpointer all worked after restore, and a fresh WAL segment could be created. A cold restart after the restored instance's clean shutdown logged `database system was shut down` and needed no recovery.

**Open connections.** Checkpoint succeeded while pgbench's connections were open; `-allow-connected-on-save` was not needed with `--network=host`. After restore those connections were dead: the server logged `LOG:  could not send data to client: Broken pipe` and `FATAL:  connection to client lost`, and pgbench reported `client 1 aborted in command 8 (SQL) of script 0; perhaps the backend died while processing`. Clients must reconnect after a restore, as the docs say.

**Checkpoint without stopping** (`checkpoint --leave-running`, `q2d.sh`): with pgbench (2 clients, read-write) and a loop of single-row inserts running against the warm instance, the checkpoint took 108 ms and wrote a 345 MB image. The insert loop's largest gap between commits was 147 ms against a median of 44.5 ms, so the sandbox paused for roughly 100 ms; pgbench reported `number of failed transactions: 0` and its connections survived. The first attempt failed because the image directory already held an image: `checkpoint failed: creating checkpoint state file "/work/img/q2-lr/checkpoint.img": open /work/img/q2-lr/checkpoint.img: file exists`. runsc never overwrites an image; the runner must give each checkpoint a fresh directory. No disk snapshot was taken with this image, so it was not restored (see the stale-image test below for why it must not be on its own).

**Clock.** `CLOCK_REALTIME` in the sandbox follows the host after restore: with 20 s spent checkpointed (`results/q2-clock.txt`), `now()` inside Postgres matched the host clock to within 0.04 s right after restore, and Postgres logged nothing about the jump. Timers inside Postgres simply see 20 s pass at once.

Checkpoint of a 500 MB warm image takes about a quarter of a second, and a restored Postgres answers a fresh connection about 150 ms after `runsc create` starts, with the image in the page cache. Against the plan's thresholds (checkpoint under 5 s; resume "in seconds"), both pass by an order of magnitude.

**Restoring an image after the data directory changed underneath it** (`underneath.sh`, correctness only, one run). This is the case Agent Substrate avoids by never checkpointing a host bind mount, and the one our design must rule out. Steps: instance U with 100 rows in table `w`; `runsc checkpoint` U; a second, cold Postgres under runsc starts on the same directory, inserts rows 101 to 200, runs pgbench for 5 s and stops cleanly; then U is restored from its old image onto the changed directory.

- The restore succeeded and U answered at once, showing the old state: 100 rows, not the 200 on disk.
- U accepted a new insert of id 101 and acknowledged it. That id already existed on disk from the other instance.
- About a minute later U stopped on its own: `LOG:  could not open file "postmaster.pid": No such file or directory`, then `LOG:  performing immediate shutdown because data directory lock file is invalid`. Postgres rechecks its lock file every minute; the other instance's clean shutdown had removed it.
- A cold start afterwards came up from the other instance's clean shutdown with 200 rows. U's acknowledged insert was gone. `pg_amcheck` and the pgbench invariant passed, but only by luck: U's WAL went to positions already behind the newer checkpoint.

So a memory image is only valid with the exact disk state it was taken against. A restore onto a volume that moved on loses acknowledged commits silently; Postgres's own lock-file check is the only thing that stopped it, and only after up to a minute. The platform must tie each image to a volume snapshot taken while the sandbox was stopped (or paused) and restore only onto that snapshot or a clone of it. This is how Q3's fork does it.

### Q3. Fork on dm-thin

Run in the Lima VM on the laptop (Ubuntu 24.04 arm64, kernel 6.8, 2 vCPU, 3 GiB, runsc release-20261130.0 arm64, systrap platform, host network per netns). **These numbers are indicative: arm64, in a VM, on a laptop.** Thin pool on two loop files on the VM's disk (data 4 GiB, metadata 64 MiB, 128-sector = 64 KiB blocks), thin volume id 0 of 3 GiB, ext4, PGDATA on it, pgbench scale 10. Scripts: `fork-setup.sh`, `fork.sh`, `fork-reset.sh`.

**Full fork.** With instance A under load (a writer inserting one row per commit and logging the last acknowledged id, plus `pgbench -c 2`):

1. `runsc checkpoint A`. The sandbox stops when the image is written.
2. `dmsetup suspend v0` (this freezes ext4), `dmsetup message pool 0 "create_snap 1 0"`, `dmsetup resume v0`.
3. `dmsetup create v1` on thin id 1, mount it.
4. Restore A on v0 in netns `i1`, and B from the same image on v1 in netns `i2` (a different bind-mount source and a different address), in parallel.
5. Both answer a fresh `select 1` connection.

**When each copy was taken:** the memory image is taken first, and the sandbox is stopped when `checkpoint` returns. The disk snapshot is taken after that, while nothing runs on the volume, so the image and the disk describe the same instant. Postgres's dirty shared buffers are in the image and not on disk; that is fine, because the restored process still holds them and its WAL on disk is consistent with them.

| Step (ms) | run 1 | run 2 | run 3 | median |
|---|---|---|---|---|
| `runsc checkpoint` | 127 | 210 | 117 | 127 |
| `dmsetup suspend` v0 | 30 | 26 | 22 | 26 |
| `create_snap` message | 4 | 3 | 3 | 3 |
| `dmsetup resume` v0 | 14 | 20 | 13 | 14 |
| v0 frozen (suspend to resume) | 47 | 50 | 37 | 47 |
| activate and mount v1 | 26 | 41 | 28 | 28 |
| `create` + `restore` of A and B in parallel | 91 | 114 | 79 | 91 |
| **total fork, checkpoint start to both answering** | **447** | **565** | **371** | **447** |
| image size (MB) | 71 | 120 | 159 | |

The image grows from run to run because Postgres's shared buffers fill up as the instance keeps running; it is mostly guest memory pages.

Checks after each fork, on both A and B: every acknowledged id is present (`max(id) >= last acknowledged`); the pgbench invariant `sum(abalance) = sum(bbalance) = sum(tbalance) = sum(delta)` holds; `pg_amcheck -a --heapallindexed` exits 0; `CHECKPOINT` and `pg_switch_wal()` succeed; a 10 s pgbench read-write run on each has no failed transactions (about 400 TPS each). Each branch wrote a distinct tagged row and saw only its own (zero cross-talk). Both report the same `system_identifier` (7716795043928570083): the fork keeps Postgres's identity, only the container and the address differ. Results: `experiments/sandbox-postgres/results/q3-fork-run*.txt`.

**Disk-only branch.** With A running under load, snapshot v0 to thin id 2 (suspend, `create_snap 2 0`, resume), mount it and cold-start Postgres under runsc on it in netns `i3`.

| Step (ms) | run 1 | run 2 | run 3 | median |
|---|---|---|---|---|
| A's volume frozen (suspend to resume) | 76 | 41 | 34 | 41 |
| activate and mount v2 | 58 | 31 | 20 | 31 |
| `runsc run` to first answer (includes crash recovery) | 3,289 | 3,756 | 3,562 | 3,562 |
| **snapshot start to first answer** | **3,423** | **3,828** | **3,617** | **3,617** |
| WAL redo time reported by Postgres | 410 | 1,010 | 900 | 900 |

Every run logged `database system was not properly shut down; automatic recovery in progress`, then `redo done`, and came up consistent: the last id acknowledged before the snapshot started was present, the invariant held, `pg_amcheck` exited 0, and new writes succeeded. A crash-consistent snapshot of a live Postgres on dm-thin under ext4 is a valid branch, at the cost of crash recovery and a cold start.

**Fork without stopping A** (`fork-live.sh`, one run): `runsc pause A`; dm-thin snapshot to id 1; `runsc checkpoint --leave-running A`; `runsc resume A`; then restore B from that image on the snapshot. The memory image and the disk snapshot are both taken while A is paused, so they match.

| Step | ms |
|---|---|
| `runsc pause` | 3 |
| suspend, `create_snap`, resume | 38 |
| `checkpoint --leave-running` | 94 |
| `runsc resume` | 3 |
| A paused in total | 138 |
| longest gap between A's commits seen by a client committing in a loop | 156 |

A kept running and its pgbench connections stayed open (no errors from the client). B restored and answered; both passed the invariant and `pg_amcheck`, and each saw only its own new row. So the source of a branch need not stop: it pauses for about 150 ms on this VM.

**Write cost after a snapshot (copy-on-write).** One published test found 4 KiB random writes to a thin volume ran at about 8% of a thick volume's rate after a snapshot, until the blocks were copied. `cow.sh` measures this in the same VM, on a fresh pool per chunk size, with Postgres run directly in the VM (no gVisor) so that only the block layer differs: fio 4 KiB random direct writes (iodepth 16) to a 512 MiB file, 20 s before a snapshot and in 5 s windows after it; then pgbench read-write (`-c 4`, scale 10, `shared_buffers=16MB` and `checkpoint_timeout=30s` so that data pages reach the disk) for 60 s before, 90 s on the origin after a snapshot, and 90 s on a branch after a second snapshot. A first run with `shared_buffers=128MB` and a 30-minute checkpoint interval showed nothing, because almost no data pages were written back during the run.

| Chunk | fio IOPS before | fio IOPS after, 5 s windows |
|---|---|---|
| 64 KiB | 63,843 | 44,887 / 72,936 / 74,824 / 80,112 / 90,374 / 78,560 |
| 512 KiB | 119,099 | 99,559 / 102,503 / 126,195 / 152,451 / 113,756 / 18,355 |

The first 5 s after the snapshot ran at 70% (64 KiB) and 84% (512 KiB) of the rate before it, and the next window was back at or above it. pgbench is too noisy here to show anything: at 64 KiB the origin ran 675 to 1,654 TPS per 5 s before the snapshot, 935 to 2,850 after it, and the branch 922 to 4,632; at 512 KiB the "before" window alone ranged from 170 to 3,446 TPS. **This environment cannot measure the penalty.** The VM's disk is a file on the laptop's SSD, cached in the laptop's memory, so `O_DIRECT` inside the VM still lands in a host cache, and an extra 64 KiB read and write per first touch costs little. The 8% figure is not confirmed and not refuted. It needs a run on real NVMe with dm-thin, which the cluster node cannot do without loading `dm_thin_pool`. Two earlier attempts in this VM failed when the loop files filled the VM's root filesystem (the pool's data device returned I/O errors, ext4 went read-only); those results are kept as `results/q3-cow-b-INVALID-teardown-bug.txt` and are not used.

Against the plan's thresholds: the dm-thin snapshot step (suspend, message, resume) took 37 to 50 ms, under 100 ms; the full fork took 371 to 565 ms, well under 5 s; there was no cross-talk.

### Q4. Wake on first connection

Programs in `wake/` (Go, built for linux/amd64), driver `wake.sh`, all cells `q4.sh`. Each cycle: `runsc checkpoint` the instance (it stops), mark it asleep, wait 1 s, then a client running as uid 999 opens a new pgx connection and runs `select 1`; it prints milliseconds from dial to answer. The time therefore includes the whole restore. Between cycles the instance is checkpointed again into a fresh image, so every restore matches its disk.

- **proxy** (`wake-proxy`): the client connects to a userspace proxy at `127.0.0.1:6432`. On the first connection while asleep, the proxy runs the restore, dials the backend every 10 ms until it connects, then splices. The client's TCP handshake completes at once with the proxy; only its first read waits.
- **nfq** (`wake-nfq`): an nftables rule in table `sbpg` (output hook, `ip daddr <instance> tcp dport 5432 tcp flags syn meta skuid 999 queue num 0`) sends the client's SYN to NFQUEUE. While asleep, the program holds the SYN, runs the restore, waits until `ss` shows the listener, then accepts the held packets. The SYN itself is held, not dropped.
- **drop**: the same rule with `drop` in place of `queue`, and the restore started at the moment the client starts. This is what a hook that can only drop a packet and signal a waker (as an eBPF program at the socket or TC layer can) would give.
- **none**: no hold at all; the client hits a closed port.
- **running**: the instance is awake; the baseline cost of a connection and a query.
- **precreated**: as proxy, but the sandbox was created (`runsc create`) while asleep, so waking runs only `runsc restore`: the warm-pool idea from Agent Substrate.
- **DELAY**: a `sleep` added before the restore, to see what a client sees when a restore takes longer than the 1 s Linux initial SYN retransmission timeout.

Every cell also records the client netns's `TcpExtTCPSynRetrans` counter delta, so a SYN retransmit shows up.

"Warm" is instance `a` (scale 30, buffers prewarmed, 502 MB image); "idle" is a fresh scale-1 instance `i` (48 MB image). "cache" restores from the page cache; "direct-io" passes `restore --direct-io=on`, which bypasses the page cache and stands in for an image that is not in the node's memory. Five cycles per cell unless noted; times are from the client's dial to the answer of `select 1`. Raw output: `results/q4a.txt`, `results/q4b.txt`.

| Method | Image | Median ms | Range ms | Client errors | SYN retransmits |
|---|---|---|---|---|---|
| running (baseline, no restore) | warm | 14.9 | 13.3–16.0 | 0 | 0 |
| none (asleep, no hold), 2 cycles | idle | 0.6 | 0.6–0.7 | 2 of 2: `dial tcp 10.77.5.2:5432: connect: connection refused` | 0 |
| proxy | warm, cache | 128.3 | 121–129 | 0 | 0 |
| proxy | warm, direct-io | 401.0 | 395–471 | 0 | 0 |
| proxy | idle, cache | 83.8 | 79–85 | 0 | 0 |
| proxy | idle, direct-io | 110.5 | 108–117 | 0 | 0 |
| proxy, sandbox pre-created | warm, cache | 105.7 | 99–112 | 0 | 0 |
| proxy, sandbox pre-created | idle, cache | 61.7 | 61–63 | 0 | 0 |
| nfq (SYN held in NFQUEUE) | warm, cache | 131.3 | 124–137 | 0 | 0 |
| nfq | warm, direct-io | 494.5 | 387–618 | 0 | 0 |
| nfq | idle, cache | 89.0 | 88–91 | 0 | 0 |
| nfq | idle, direct-io | 113.0 | 103–116 | 0 | 0 |

**Against the 1-second SYN retransmit line.** Three cycles per cell on the idle image, with no added delay and with 1.5 s slept before the restore to stand for a slow restore:

| Method | Added delay | Median ms | Range ms | SYN retransmits per connection | What the client saw |
|---|---|---|---|---|---|
| proxy | 0 | 82.6 | 80–83 | 0 | handshake done at once with the proxy; first read waits |
| nfq hold | 0 | 87.3 | 85–90 | 0 | one SYN, answered once the listener is up |
| drop (what an eBPF hook can do) | 0 | 1,041.3 | 1,031–1,049 | 1 | first SYN dropped; the 1 s retransmit connects |
| proxy | 1.5 s | 1,585.4 | 1,584–1,587 | 0 | waits the full restore, no retransmit |
| nfq hold | 1.5 s | 1,589.4 | 1,586–1,592 | 0 | one held SYN, no retransmit |
| drop | 1.5 s | 2,054.4 | 2,044–2,067 | 2 | two SYNs lost; the third, about 2 s in, connects |

No client error in any cell. Holding the SYN (NFQUEUE) costs the same as the proxy, about 5 ms more, and both deliver the answer as soon as the restore ends however long it takes. Dropping adds up to a second on every wake, because the restore (about 70 ms) finishes long before the client's first retransmit at 1 s. With the 1.5 s delay the retransmits came about 1 s apart (connect at about 2.05 s after two retransmits), which fits the kernel's linear SYN timeouts for the first retries (`net.ipv4.tcp_syn_linear_timeouts`, kernel 6.7 and later); older kernels back off to 1 s, 3 s, 7 s. The nfq program's own timer (`restore+listen took`) was 69–89 ms with the cache, about 1.57 s with the delay.

**Pre-created sandbox (warm pool).** Creating the sandbox while asleep, so the wake runs only `runsc restore`, took about 22 ms off every wake: 61.7 against 83.8 ms idle and 105.7 against 128.3 ms warm. `runsc restore` itself took 40–42 ms against 62–68 ms for create plus restore. Agent Substrate's "under 500 ms with a warm pool" holds here even without the pool.

**Verdict.** Wake on first connection works with a hold or a proxy at 60–130 ms from the page cache and about 0.4–0.5 s when the image must be read from disk, all well inside the plan's 2 s line. An eBPF program can only drop the SYN and wake something, so it adds the client's retransmit timeout, about 1 s, to every wake; a userspace hold (NFQUEUE) or the per-tenant proxy is needed for a sub-second wake.

## What could not be verified

- **dm-thin under gVisor on amd64.** The cluster node has no `thin-pool` target and loading the module would change the node, so the fork ran only in an arm64 VM on a laptop. The fork's logic (checkpoint, block snapshot, restore onto a clone) does not depend on the architecture, but its timings are indicative only.
- **DRBD under the thin volume**, as ADR 0019 stacks it. Not tested here.
- **Restore on another node.** Every restore ran on the machine that took the checkpoint. The docs say restore needs the same runsc build, the same top-level flags and a host with at least the source's CPU features; not tested.
- **The KVM platform on bare metal.** Row (d) ran with `/dev/kvm` nested under Hyper-V; bare-metal numbers will differ.
- **An eBPF SYN hold**, which ADR 0023 names. The spike tested an nftables NFQUEUE hold and a userspace proxy instead; the eBPF program was not built.
- **One machine, one night.** The cluster node is a VM on a shared virtual disk that other tracks used between this spike's timed runs. Read-write TPS on it varied by up to 3x between back-to-back runs of the same row (see Q1), so read-write ratios are rough.

## What this means for the ADRs

Proposed wording only; no ADR was edited.

- **ADR 0013, line 24**: "The Sandbox class can snapshot, restore on another node with matching CPU features, clone and scale to zero, with resume in seconds." Measured on one node, resume is about 0.15 s from `runsc create` to a query answered for a warm 500 MB Postgres, and a wake through a proxy or an NFQUEUE hold answered the first connection in 60–130 ms (0.4–0.5 s with the image read past the page cache). Proposed: "...clone and scale to zero, with resume in a fraction of a second when the image is on the node (measured: 0.15 s for a 500 MB Postgres image in the page cache). Restore on another node is untested." The same change applies to **design.md line 224**, "with resume in seconds rather than the microVM's sub-second resume": the Sandbox class's resume was sub-second too, so the contrast should go.
- **ADR 0013, same bullet**: add "A restore resets every open connection; clients must reconnect." (Q2: pgbench's connections died with `connection to client lost`.)
- **ADR 0019, line 23** (a Sandbox instance gets its Portable volume as a host-mounted filesystem): add "A Sandbox checkpoint holds only memory. Its image is valid only with the volume snapshot taken while the sandbox was stopped or paused for that checkpoint; the node agent must store and restore the two as one unit, and must refuse to restore an image onto any other state of the volume." Q2's restore-after-change test shows why: the stale image served old data, acknowledged a write that was later lost, and Postgres then shut itself down after about 60 s, all without an error at restore time.
- **ADR 0023, line 10**: L4 in eBPF includes "holding the first connection to wake a scaled-to-zero workload". eBPF cannot hold a packet; it can drop it and signal a waker, and Q4 measured what that costs: every wake waits for the client's SYN retransmit, about 1 s, though the restore takes about 70 ms. Proposed: "...connection metrics, signalling the first connection to a scaled-to-zero workload, which the node agent holds in userspace (an NFQUEUE hold or the tenant's proxy) until the instance is restored, and concurrency signals." A hold and a proxy measured the same (within 5 ms).
- **design.md, line 389 area (scale to zero for the Sandbox class) and line 617** need no change in substance: wake on connection works for the Sandbox class. The wake path needs the volume snapshot rule above, and with gVisor's netstack the node agent must re-apply the instance's addresses before each restore.
- **design.md line 704** (the spike decides whether the demonstration runs on the Sandbox class or waits for MicroVM): the demonstration can run on the Sandbox class. Postgres runs under runsc with every consistency check passing after restore, fork and branch; a full fork with memory took 0.45 s and a disk-only branch 3.6 s in the test VM.

## Objects left in place

In namespace `nextgen-spike` on the cluster node, labelled `track=sandbox-postgres`:

- Pod `sbpg-node` (privileged, runc): runsc sandboxes inside it, their network namespaces `sb1`, `sb2`, `sb4`, `sb5`, `sb6`, `sbr`, the nft table `sbpg` (removed after each wake run), data directories and checkpoint images under its emptyDir `/work`. All of it goes away with the pod.
- Pod `sbpg-kata` (kata): two Postgres instances, one on virtiofs, one on ext4 on a loop device inside the guest.

On the laptop: the Lima VM `nextgen-sbpg`, **stopped**. It holds runsc, Postgres 17, `crane` and the exported rootfs under `/work`. The thin pools' loop files were deleted to free the VM's disk; `fork-setup.sh` and `cow.sh` recreate them from scratch after a VM start.

## How to rerun

Everything is in `experiments/sandbox-postgres/`; results land in `results/`.

- **Key result (Q1 rows a and b, and one checkpoint/restore cycle with every check):** `./rerun.sh`. It reads the context, node and namespace from `experiments/local.env`, applies `node-pod.yaml` if the pod is missing, installs runsc and the tools in the pod, creates the network namespaces, data directories and instances, then takes the shared benchmark lock, runs `bench.sh` on rows a and b and `ckpt.sh a 10.77.1.2 /work/img/rerun load`, and releases the lock. Look for `restore_rc=0`, `first_answer_ms`, `invariant=true`, `amcheck_rc=0` and `checkpoint_ok`.
- **Q1 other rows:** `q1-node.sh` (rows c and d) and, in the kata pod from `kata-pod.yaml`, `q1-kata.sh`, each run through `./hold.sh <pod> <script>`.
- **Q2:** `./hold.sh sbpg-node q2a.sh`, `q2b.sh`, `q2c.sh` (netstack with the address fix) and `q2d.sh` (leave-running); `underneath.sh` for the restore after the files changed underneath.
- **Q3 (laptop VM):** `limactl start nextgen-sbpg`, then in the VM `fork-setup.sh` once, `fork.sh` (full fork and disk-only branch), `fork-live.sh` (fork from a running origin), `cow.sh 128` and `cow.sh 1024` (copy-on-write penalty at 64 KiB and 512 KiB chunks). `limactl stop nextgen-sbpg` afterwards.
- **Q4:** build `wake/` with `GOOS=linux GOARCH=amd64 go build -o bin/ ./...`, copy the binaries to `/work` in `sbpg-node`, then `./hold.sh sbpg-node q4all.sh`.

## Independent verification

Run by a second agent on 2026-12-08, from about 04:50 US Eastern, who did not run the spike. Scripts and raw output: `experiments/sandbox-postgres/verify/` and `verify/results/`. Timed reruns took three holds of the benchmark lock (05:39 to 05:47, 06:30 to 06:38, 06:42 to 06:45). All node work ended at 06:45.

**An incident first.** At 05:06 the verifier's volume copies pushed the node pod's 12 GiB emptyDir over its limit and the kubelet evicted `sbpg-node`. The author's runsc state, data directories and checkpoint images were lost. The pod was recreated from the author's `node-pod.yaml` (`verify/vsetup.sh`: runsc release-20261130.0, the same build; runc Postgres in netns `sbr`, runsc netstack `b` in `sb2`, runsc host network `c` in `sb1`, each scale 30, `shared_buffers=512MB`). Every timed rerun below therefore starts from a clean setup. The correctness tests before 05:06 ran on the author's pod beside the author's instances, in their own runsc root.

### Breaking the snapshot story (correctness, no lock)

All on the cluster node under runsc systrap with host networking, pgbench scale 5 or 10, a writer committing one id per transaction and logging the last acknowledged id, `pgbench -c 2` read-write alongside. A "volume copy" here is `cp -a` of the data directory made while the sandbox was paused or stopped, the stand-in for a dm-thin snapshot (the node has no dm-thin). Checks: every acknowledged id present and the ids contiguous; the md5 of a static 100,000-row table taken before; the pgbench invariant; `pg_amcheck -a --heapallindexed`; a new write, `CHECKPOINT`, `pg_switch_wal()`. Where a row says "crash", the sandbox was then killed with SIGKILL and Postgres cold-started on the same directory (crash recovery), and the checks ran again. That is stronger than the author's clean stop.

| Case | Script, runs | Result | Verdict |
|---|---|---|---|
| Image and volume paired (stop, restore onto the same directory), under load | `vcons.sh`, 3 | Every check passed after restore and again after SIGKILL and crash recovery; the static table's md5 unchanged | consistent |
| Checkpoint while one large INSERT (1.5 M rows, about 5 s) runs, at 80% to 105% of its duration | `vbig.sh`, 7 offsets | All or nothing every time: 0 or 1,500,000 rows, `pg_amcheck` clean | consistent, but see the next row |
| The same, looking at what happens after restore | `vinflight.sh`, 2 | The client got `server closed the connection unexpectedly` (no acknowledgement). Right after restore its backend was still `active` running the INSERT, with 0 rows visible; 8 s later the rows were there: **the statement committed after its client had been told the connection failed.** Postgres only notices a dead client when it next writes to it | silently surprising: a client that retries a failed non-idempotent transaction after a restore applies it twice |
| Image restored over a volume copy taken about 2 s **earlier** than the image | `vpair.sh` 1 run, `vearly.sh` 3 runs | Restore succeeded and answered. Live, the pgbench invariant was **false** in all 4 runs while `pg_amcheck` passed. After 20 more acknowledged writes and a crash, recovery stopped at a hole in the WAL (`invalid record length at ...: expected at least 24, got 0`) and came up "consistent" with 63, 44 and 64 acknowledged ids **gone** (for example 126 acknowledged, 63 present). In one run the live instance already lacked 28 acknowledged ids and its new writes failed, the invariant true and `pg_amcheck` clean | **silently wrong**: wrong answers while running, acknowledged commits lost after a crash, nothing in any check or log at restore |
| Image restored over a volume copy taken about 2 s **later** than the image (`checkpoint --leave-running`, then pause and copy) | `vpair.sh`, 1 | Restore succeeded; the instance showed the image's 190 rows, not the 215 acknowledged on the volume; after a crash it came up with 191 rows, invariant and `pg_amcheck` clean. The 25 commits acknowledged between image and copy were lost with no error. `postmaster.pid` on the copy was identical to the image's (same pid 1, path and start time), so Postgres's minute-by-minute lock-file check, which caught the author's case, cannot catch this one | **silently wrong** |
| Control for the two above: pause, copy, `checkpoint --leave-running`, resume | `vpair.sh`, 1 | all checks pass live and after a crash | consistent |
| One image restored onto two copies of its paired volume at two new addresses (the fork), both written | `vfork.sh`, 1; inode check `vfd.sh` | Both answer at their new addresses, all checks pass on both, each sees only its own row, and the origin directory's files (md5 of every file) were unchanged. The forked sandbox's open files were 33 inodes on its own copy and 0 on the origin. But both forks have the **same** `system_identifier`, the same timeline, and reached the same WAL position (`0/5C355A0`) after the same switch, so their WAL segment names collide; both carry the origin's physical replication slot `standby1`, which pins WAL in each; both `postmaster.pid` files are byte-identical | consistent per copy; **shared identity** that a WAL archive, a backup store or a replica would confuse |
| Restore after the address changed, host network | `vfork.sh` | works: the restored listener binds in the new namespace and answers at the new address | consistent |
| Restore after the address changed, netstack | `vaddr.sh`, 1 | works when the new address is on the interface at `create`: gVisor took `10.77.28.2` and answered there; the old address did not answer | consistent |
| Restore with a different runsc build (image by release-20261130.0, restored by release-20261207.0, and the reverse) | `vbuild.sh`, 1 each way | refused both ways: `runsc version does not match across checkpoint restore, checkpoint: release-20261130.0 current: release-20261207.0`, exit 128; the same build restores its own image | **detected and refused**: but every image on a node is void once runsc is upgraded there |

So the author's condition ("pass, provided each image is paired with its volume snapshot") holds, and it is necessary: with a copy only two seconds off in either direction the restore succeeds, answers queries and passes `pg_amcheck`, and is wrong. Nothing in runsc or Postgres detects a mismatch in the earlier or later direction; the pairing must be enforced by the platform. The microVM track found the same for Cloud Hypervisor and Firecracker.

### Fork numbers (Lima VM on the laptop, indicative)

Rerun by a helper agent of the verifier with the author's method (`verify/vfork-all.sh`, `verify/vident.sh`; output `verify/results/vfork-runs.txt`, `vfork-run3.txt`). Three other VMs belonging to another track were running on the laptop the whole time, so these timings are noisier than the author's.

| Step (ms) | run 1 | run 2 | run 3 | verifier median | author median |
|---|---|---|---|---|---|
| `runsc checkpoint` | 335 | 273 | 550 | 335 | 127 |
| v0 frozen (suspend to resume) | 139 | 105 | 77 | 105 | 47 |
| activate and mount v1 | 49 | 55 | 51 | 51 | 28 |
| restore A and B in parallel | 391 | 125 | 292 | 292 | 91 |
| **total fork** | 1,200 | 836 | 1,450 | **1,200** | 447 |
| disk-only branch: v0 frozen | 81 | 73 | 144 | 81 | 41 |
| disk-only branch: cold start to first answer | 5,887 | 7,050 | 9,302 | 7,050 | 3,562 |
| **disk-only branch total** | 6,037 | 7,282 | 9,666 | **7,282** | 3,617 |

Every check passed on A, B and the branch in every run. The shape holds (a fork is about a second, a branch several seconds, both far inside the plan's 5 s line for the fork), but the absolute numbers moved by a factor of 2 to 2.7 with the laptop's load, and the volume freeze exceeded the plan's 100 ms line in two of six snapshots (139 and 144 ms). Treat 447 ms and 3.6 s as best cases on an idle laptop, not as typical. The VM confirmed what the node showed: A, B and the branch share `system_identifier` and timeline 1, and B's `postmaster.pid` is A's; no open file crosses volumes (B's sandbox held 680 files on v1, none on v0).

**Copy-on-write penalty: measurable after all.** The author's test hid it twice: its loop devices were buffered, so even `O_DIRECT` writes landed in the VM's page cache, and its 5 s windows averaged over the short dip. With `losetup --direct-io=on`, caches dropped between phases, fio 4 KiB random direct writes over 512 MiB logged every 250 ms (`verify/vcow.sh`, `results/vcow*.txt`):

| Chunk | Queue depth | First second after the snapshot, share of the rate before | Recovery |
|---|---|---|---|
| 64 KiB | 16 | 40% and 34% (two runs) | back by about 3 s |
| 64 KiB | 1 | 39% and 31% | still 25 to 45% at 10 s |
| 512 KiB | 1 | 10% | about 15% over the first 3 s |
| 64 KiB, the author's buffered loop | 16 | 4.6% | back by 4 s |

The cost is per first write to each chunk (about 0.2 to 1.5 ms extra at 64 KiB, 3.9 ms at 512 KiB), so it lasts as long as it takes to touch the hot chunks, not a fixed time. The published "about 8% of thick" is plausible for the first second of small writes. Still indicative: the laptop's own cache sits under the VM, and the baseline drifted 2.5-fold between runs.

### The kata number (Q1 row e): real, but not about virtualization

Compared line by line (`verify/probe.sh`, `verify/kq1.sh`, output `verify/results/window1.txt`, under the lock 05:39 to 05:47):

| | runc pod (`sbpg-node`) | kata pod (`sbpg-kata`) | Same? |
|---|---|---|---|
| CPU limit | cgroup `cpu.max 200000 100000` (2 CPUs) over 24 vCPUs; throttled during runs | cgroup `cpu.max 200000 100000` (2 CPUs) inside a 3-vCPU guest; throttled during runs | yes |
| pgbench placement | same cgroup as Postgres | same cgroup as Postgres (`kubectl exec` lands in the container's cgroup in the guest) | yes |
| Postgres settings | `shared_buffers=512MB`, fsync on, synchronous_commit on, fdatasync, huge_pages try (none configured), jit on | identical | yes |
| Data | scale 30, 477 MB | scale 30, 467 MB | yes |
| Network path (author's runs) | client in the pod netns, over a veth | guest loopback | no; fixed below by using loopback in both |
| Warm or cold | buffers not prewarmed by the author | not prewarmed | fixed below: `pg_prewarm` plus a 20 s warm-up in both |
| Storage | XFS emptyDir on the node's virtual disk | virtiofs emptyDir on the same disk; `pg_test_fsync` fdatasync 730/s against runc's 909/s, so fsync does reach the disk | close |
| **Kernel** | node kernel 6.18.58 with full mitigations: retpolines, IBPB, STIBP always-on, SSBD, TSA "clear CPU buffers", SRSO "Safe RET" | guest kernel 6.18.35 with **none**: `spectre_v2: Vulnerable; IBPB: disabled; STIBP: disabled`, `spec_rstack_overflow: Vulnerable`, `spec_store_bypass: Vulnerable` | **no** |
| Cost of a system call (4 M one-byte `read`+`write` by `dd`) | 3,449 ms (about 0.86 µs each) | 265 ms (about 0.07 µs each) | **13 times dearer on the node** |
| Cost of fork+exec (20,000 × `/bin/true`, no lock) | 15.1 s | 105.1 s | **7 times dearer in the nested VM** |

Like-for-like rerun (both on loopback, prewarmed, 20 s warm-up, 3 × 35 s read-only, then 3 × 15 s read-write):

| | runc | kata | kata / runc | author |
|---|---|---|---|---|
| read-only TPS, `-c 4` (median of 3) | 21,714 (21,569 to 21,751) | 31,584 (31,496 to 32,023) | **145%** | 142% |
| read-only latency, one client | 0.138 ms | 0.064 ms | 216% (TPS) | |
| read-only with a new connection per transaction (`-C`, 15 s) | 412 TPS | 365 TPS | **89%** | |
| read-write TPS, `-c 4` (median of 3) | 1,520 | 1,180 | **78%** | 132% |

**Cause.** Nothing in the setup was unequal except the kernel. `pgbench -S` is almost all system calls (send, receive, poll) with the data in memory; a system call never leaves an L2 guest, so it costs what the guest kernel makes it cost, and the kata guest kernel skips the speculative-execution mitigations that make each system call on the node kernel about 13 times dearer. Where nesting does cost (page-table work: fork, exec, first touch of memory; and I/O exits) the kata guest is slower: a new Postgres backend per connection runs at 89% of runc, fork+exec at one seventh, and read-write at 78%. The author's read-write 132% was disk drift between rounds; with the same minutes for both it is 78%.

**Corrected statement:** read-only 145% of runc is reproducible, and it measures a guest kernel without mitigations against a node kernel with them, not the speed of nested virtualization. The like-for-like numbers that bear on nesting are read-write at 78% and connection setup at 89%. The same gap probably colours the gVisor ratios on this node. In the sandbox the `dd` test cost about 3.2 µs per system call (400,000 in 1.3 s, `results/vsys.txt`), against 0.86 µs for runc. On a host whose kernel makes system calls cheaper, gVisor's relative cost could differ. That was not tested.

### Reruns of the key results (cluster node, clean setup, under the lock)

gVisor rows (`verify/kq1g.sh`, `verify/krw.sh`; `results/window2.txt`, `window3.txt`). This used the author's method: the client in the pod netns over each server's veth. Each row was prewarmed and had a 10 s warm-up, then 3 × 25 s read-only. Read-write ran as five interleaved rounds (2 × 12 s, then 3 × 20 s). The runc Postgres and both sandboxes sit in the same 2-CPU pod cgroup: the sandboxes have no cgroup of their own (`cgroups:` line in `window2.txt`), so runc and runsc had identical resources.

| Result | Author | Verifier (median of 3 unless noted) | Holds? |
|---|---|---|---|
| runc read-only TPS | 22,100 | 21,998 (21,691 to 22,026) | yes |
| runsc systrap netstack, read-only, % of runc | 44% | 46% (10,163) | yes |
| runsc systrap host network, read-only, % of runc | 56% | 61% (13,341) | yes |
| runsc KVM read-only | 58% | not rerun | |
| runsc read-write, % of runc | 93 to 98% | **netstack 58, 59, 62, 60, 89%; host network 68, 54, 72, 66, 98%** across the five rounds. Median 60% and 66%. Runc ran 1,474 to 1,554 TPS in the first four rounds and 615 in the last | **no** |
| kata read-only, % of runc | 142% | 145%, cause above | the number holds; the reading does not |
| kata read-write, % of runc | 132% | 78% | **no** |
| checkpoint, warm scale 30 under load (`ckpt.sh`, 3 cycles) | 235 ms | 226 ms (225, 226, 252) | yes |
| first answer after `runsc create` | 148 ms | 142 ms (135, 142, 147) | yes |
| checks after restore and after clean restart | all pass | all pass in 3 of 3 cycles. With the verifier's own checks (`vcons.sh`: contiguous acknowledged ids, the md5 of a static table taken before, invariant, `pg_amcheck --heapallindexed`, new writes, then SIGKILL and crash recovery, checks again) also 3 of 3 | yes |
| open connections after restore | reset | reset (pgbench `aborted ... perhaps the backend died`); but a statement in flight still commits after its client sees the error (`vinflight.sh`) | yes, with an addition |
| wake, proxy, warm 480 MB image, page cache | 128 ms | 127.7 (125 to 133), 5 cycles | yes |
| wake, NFQUEUE, warm, page cache | 131 ms | 125.9 (123 to 143) | yes |
| wake, proxy / NFQUEUE, idle 45 MB image | 84 / 89 ms | 82.9 (80 to 85) / 90.3 (89 to 93) | yes |
| wake, warm, `--direct-io=on` (past the cache), 3 cycles | proxy 401, NFQUEUE 495 ms | proxy 385 (379 to 429), NFQUEUE 380 (374 to 469) | yes |
| SYN retransmits with a hold | 0 | 0 by the kernel counter. A packet capture (`verify/vwake.sh`, tcpdump on the pod's interfaces) showed exactly one SYN per client connection in every proxy and NFQUEUE cycle (26 connections) | yes |
| drop (what an eBPF hook can do), idle | 1,041 ms, 1 retransmit | 1,038 (1,032 to 1,040), 1 retransmit each by the kernel counter. The capture shows only the accepted SYN, because a SYN dropped in the output hook never reaches the capture point | yes |

Times are from the wake client's dial to the answer of `select 1`. The client is the author's `wake-client`, unchanged.

**Read-write is not "within noise of runc".** In the four rounds where the disk was quick (runc about 1,500 TPS at 2.6 ms), gVisor ran at 54 to 72% of runc. Only in the round where the shared disk was slow (runc 615 TPS at 6.5 ms) did it reach 89 to 98%. That round matches the author's own conditions: runc 636 TPS at 6.3 ms. Gvisor's write-path cost is hidden only when fsync latency dominates. On a quiet NVMe it is about a third of throughput.

### Claims that are overstated or wrong

1. **"Nested kata (Cloud Hypervisor) read-only 142% of runc."** Reproducible (145% like for like) but misread. It reflects a guest kernel running without Spectre, SRSO and TSA mitigations against a node kernel that runs with them: a system call costs 13 times more on the node. Nesting's own costs show elsewhere: read-write 78%, a new connection per transaction 89%, fork+exec at one seventh the speed. Nothing here contradicts the design's caution about nested virtualization for Postgres. The author's "kata read-write 132%" (and row f's 60%) were disk drift.
2. **"Read-write 93–98%, fsync-bound … the cost was within noise of runc."** Wrong as a general statement: 54 to 72% when the disk is quick, 89 to 98% only when it is slow. Use about 60% for netstack and about 65% for host networking.
3. **"Open connections are reset"** is true but incomplete. A statement running at checkpoint time keeps running after restore and commits, though its client was told the connection failed. Clients must treat a reset across a wake as "outcome unknown", not "rolled back".
4. **"Pass, if the image is always paired with the volume snapshot taken with it"** is right, and the condition is the whole story. A volume copy two seconds older or newer than the image restores, answers and passes `pg_amcheck`, while serving inconsistent data and losing acknowledged commits. Neither runsc nor Postgres notices. The author's own stale-image test was caught only because the other instance's clean shutdown deleted `postmaster.pid`; in the later-copy case the lock file is identical and nothing fires.
5. **The fork "keeps Postgres's identity"** is stated as neutral. It is a hazard: two forks share `system_identifier`, timeline and WAL segment names, and both carry the origin's replication slots. A shared WAL archive or backup store would mix them silently. A branch needs a new timeline or identity, and its slots dropped, before it archives or replicates.
6. **"Full fork 447 ms, disk-only branch 3.6 s"** are best cases on an idle laptop. With other VMs running, the rerun gave 1.2 s and 7.3 s, and the volume froze for more than 100 ms in two of six snapshots.
7. **"Copy-on-write penalty not measurable in this VM"** was a method problem. With direct I/O on the loop devices and 250 ms sampling, the first second after a snapshot ran at 31 to 40% of the earlier rate (64 KiB chunks) and 10% (512 KiB chunks).
8. **Images and runsc upgrades.** Not wrong in the note, but missing from its ADR proposals. An image restores only under the exact runsc build that wrote it (refused both ways between release-20261130.0 and release-20261207.0). Upgrading runsc on a node turns every sleeping instance there into a cold start.

### The proposed ADR sentences, checked

- **ADR 0013, resume "in a fraction of a second when the image is on the node".** Supported as worded: 142 ms to the first answer after create, 83 to 128 ms to wake through a hold, about 0.4 s past the page cache. Add two conditions the numbers impose. Proposed: "...clone and scale to zero, with resume in a fraction of a second when the image is on the node and was written by the node's current runsc build (measured: 0.15 s for a 500 MB Postgres image in the page cache, 0.4 s read past it). An image from another runsc build is refused, so upgrading runsc turns sleeping instances into cold starts. Restore on another node is untested."
- **ADR 0013, "A restore resets every open connection; clients must reconnect."** Proposed: "A restore resets every open connection, and a statement that was running may still commit after its client sees the reset; clients must reconnect and treat the outcome of an interrupted transaction as unknown."
- **ADR 0019, an image valid only with its volume snapshot.** Supported, and it must be enforced, because nothing detects a mismatch. Proposed: "A Sandbox checkpoint holds only memory. Its image is valid only with the volume snapshot taken in the same pause or stop. The node agent stores the two as one unit, records the snapshot's identity with the image, and refuses to restore an image onto any other state of the volume, older or newer. A mismatch of two seconds either way restores without error, serves inconsistent data and loses acknowledged commits. A fork restored from one image onto clones gets a new Postgres timeline or identity, with the origin's replication slots dropped, before it archives WAL or replicates."
- **ADR 0023, the hold is NFQUEUE or the proxy, eBPF only signals.** Supported as worded: holds measured 83 to 128 ms with one SYN per connection in the capture, and drop-and-signal measured 1.04 s with one retransmit every time.
- **design.md, "the demonstration can run on the Sandbox class".** Supported, with corrected costs. Postgres under runsc passed every consistency check after restore, crash and fork, above the plan's 30% floor. But read-write is about 60 to 65% of runc on a quick disk, not near parity, and read-only is 46 to 61%. Proposed: "...can run on the Sandbox class, at about half of runc's read-only throughput and about 60% of its read-write throughput on the test node."
- **design.md line 224**, dropping the contrast with the microVM's sub-second resume: supported. The Sandbox class resumed in 0.1 to 0.4 s here.

### Rerunning the verification

In the node pod: `verify/vsetup.sh` (fresh setup), then `verify/kr.sh sbpg-node <script>` for `vcons.sh`, `vbig.sh`, `vinflight.sh`, `vpair.sh`, `vearly.sh`, `vfork.sh`, `vfd.sh`, `vaddr.sh`, `vbuild.sh` (correctness, no lock). Timed: `verify/window1.sh` (kata against runc), `verify/window2.sh sbpg-node w23.sh` and `verify/window2.sh sbpg-node krw.sh`. Keep the pod's emptyDir under its 12 GiB limit: volume copies count at full size even when reflinked. The Lima scripts are `verify/vfork-all.sh`, `verify/vident.sh` and `verify/vcow.sh`. Left in place: pods `sbpg-node` (recreated; instances `c`, `i`, `b` and the runc Postgres) and `sbpg-kata`. The Lima VM `nextgen-sbpg` is stopped.
