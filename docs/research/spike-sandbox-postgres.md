# Sandbox Postgres spike: Postgres under gVisor, with checkpoint, fork and wake

Spike run on the night of 2026-12-07 to 2026-12-08. It tests [ADR 0013](../adr/0013-isolation-classes.md) (the Sandbox class can snapshot, restore, clone and scale to zero, "with resume in seconds"), [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) (a Sandbox instance gets its Portable volume as a filesystem mounted on the host on top of dm-thin) and the design's planned demonstration, serverless Postgres with branches (design.md, end of Build order). Questions 1, 2 and 4 ran on one amd64 cluster node; question 3 ran in an arm64 VM on a laptop, because the cluster node has no dm-thin target and may not be changed. Code: `experiments/sandbox-postgres/`.

## Answers

(Filled in as results arrive.)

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

### Q2. Checkpoint and restore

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

Against the plan's thresholds: the dm-thin snapshot step (suspend, message, resume) took 37 to 50 ms, under 100 ms; the full fork took 371 to 565 ms, well under 5 s; there was no cross-talk.

### Q4. Wake on first connection

## What could not be verified

## What this means for the ADRs

## Objects left in place

## How to rerun
