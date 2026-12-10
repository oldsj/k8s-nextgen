# Spike: memory image identity, built in miniature (Cloud Hypervisor on dm-thin)

Date: 2026-12-09. [ADR 0019](../adr/0019-portable-volumes-fencing-and-replication.md) says every memory image is stored with a volume snapshot taken in the same pause, and a restore onto any other volume state is refused. An earlier spike showed why: an old memory image restored over a volume that had moved on lost acknowledged commits with no error ([spike-microvm.md](spike-microvm.md)). Nobody had built the rule. This spike builds it: a small supervisor drives one hypervisor the way the node agent drives a sandbox, takes the memory image and a dm-thin snapshot in one pause, records one identity for the pair, restores only a matching pair, and refuses everything else.

Everything ran on **a 4-CPU amd64 VM under nested virtualisation on one AMD machine, with a virtual disk**. Every number in this note is from that one machine. Nothing was measured on bare metal, on NVMe, on Intel, or on a second node. Code: `experiments/microvm-node/`.

## The finding that matters most

**The rule holds, but not as the ADR words it. "The volume is that snapshot" cannot be decided by the snapshot's name, and a restore onto the snapshot itself uses it up. What works is: the identity records the snapshot's block map, a restore runs on a new copy-on-write child of the snapshot or on the instance's own volume, and the test is that the volume's block map equals the recorded one.** The independent check (see "Verification") found where that test stops holding: past a pool's snapshot counter limit, and in the gap between the check and the hypervisor's open.

- **Every mismatched pair the demonstration tried was refused, with nothing started.** An old image over the volume that moved on; an image over another instance's volume; an image over its own snapshot after that snapshot was mounted once; a manifest edited by hand, with and without its identity recomputed; a snapshot deleted; a checkpoint a kill left half made. Each refusal names the part that does not match, exits with code 3, and leaves the VMM processes and the volumes exactly as they were. A matching pair, taken under write load, restored with every acknowledged commit. **Limits, from the independent check:** mismatched pairs got through in six ways. A pool whose snapshot counter was set past 2^24 wrote wrong mappings, and a written snapshot kept its block map. A write made after the check, or held in a device stacked on the volume, got under the restored guest. A replaced `volume.map` file, a block map that could not be read, and the snapshot itself given as the volume were each accepted by the script; the first two lose data, and `mvn.sh` is not fixed.
- **The control shows the check is what prevents the loss.** With the volume check switched off, the same old image started over a copy of the moved-on volume, answered at once, showed none of the 100 rows committed since, and after a clean stop and a cold boot those 100 rows were gone. In one run of four Postgres raised no error at all; in the other three its next `CHECKPOINT` failed (`ERROR: checkpoint request failed`) and the rows written after the bad restore were lost as well. So the earlier spike's loss reproduces on dm-thin under Cloud Hypervisor, and what a stale restore does afterwards is not even stable.
- **A thin snapshot is what makes a later write visible.** After a snapshot, dm-thin gives every first write to a block a new place in the pool, on the snapshot and on its origin alike, so the device's block map changes. With no snapshot it overwrites in place and nothing records it. The snapshot taken in the pause therefore does two jobs: it keeps the state, and it lets the node tell, later and cheaply, whether a volume is still in that state. Reading the block map took about 0.1 s; reading the 4 GiB volume to hash it took 5.5 s.
- **The checks cost more than the restore.** The hypervisor went from process start to Postgres's first answer in 0.2 to 0.4 s. Around it, hashing the 1 GiB memory image took 0.6 s, checking the snapshot's block map 0.2 s, and making the child volume through LVM 0.3 s: 1.3 to 1.6 s in all. Sealing the image with fs-verity when it is written cut the image check to 0.05 s and the whole restore to about 0.8 s.

## Answers

Medians with ranges, from the last of four full runs unless a line says otherwise. A 1 GiB guest with 2 vCPUs, Postgres 16 with pgbench at scale 10.

- **A checkpoint under write load restores with every acknowledged commit:** 143 commits acknowledged before the pause, all present after the restore and after a cold boot on the restored volume; pgbench's balance invariant holds; `pg_amcheck` clean. The same in all four runs (143 to 157 commits).
- **The pause of a checkpoint at 1 GiB:** 1,055 ms (992 to 1,100), of which the memory image is 649 ms and the thin snapshot through `lvcreate` 434 ms. Across the four runs the median pause was 0.79 to 1.11 s; the image write was steady (0.64 to 0.69 s) and the LVM snapshot was not (medians 127 to 456 ms). With the image and the snapshot started together inside the pause: 736 ms (671 to 836).
- **Restore to first answer:** 1,598 ms (1,433 to 2,183) on demand, 1,517 ms eager copy, 1,423 ms copy-on-write mapping; 798 ms (770 to 1,068) on demand from an image sealed with fs-verity. A wake on the instance's own unchanged volume, with no child made: 1,268 ms (1,216 to 1,282).
- **The thin snapshot:** 106 to 116 ms through `lvcreate` with the guest idle, 111 to 512 ms inside a pause under load, 32 to 72 ms with dm-thin driven directly (`dmsetup suspend`, `create_snap`, `resume`). It takes no pool space until blocks are written.
- **Small writes after a snapshot:** at the block layer, 4 KiB random direct writes fell from about 5,300 a second to 360 to 850 a second for the six seconds measured after the snapshot, because each first write copies a 64 KiB chunk. Writes that flush each time did 44 to 58 a second before and 37 to 48 after: on this virtual disk a flush costs so much that the copy hides behind it. pgbench could not show the effect: its throughput after a checkpoint was 69 to 99% of before in three runs, and after a pause with no snapshot it was 74 to 110%.
- **A fork:** a second instance on a copy-on-write child of the snapshot, with a manifest and identity of its own that names its parent. Both wrote, neither saw the other's rows, and the parent's checkpoint restored again afterwards. The two Postgres servers share a system identifier and a timeline until the fork restarts into recovery and is promoted, which took 1.1 to 2.2 s.
- **A kill inside the pause** leaves the guest paused, a memory image with no manifest, and, at the second point, a snapshot nothing names. A restore of it is refused. The next start resumes the guest and removes the rest.

## Setup

**Machine.** A 4-CPU amd64 VM with 8 GiB of memory, `/dev/kvm` under nested virtualisation, Ubuntu 24.04 with kernel 6.8.0, an ext4 root filesystem on a virtual disk, and a second, empty 40 GiB virtual disk for the thin pool. LVM 2.03.16 with `thin-provisioning-tools` 0.9.0.

**Hypervisor.** Cloud Hypervisor v55.0, the static release binary. SHA-256 `ce7133bf535ed5a4e2a63ea1f26025445a5b1241f73ddfb81ff2fbcb2e803a59`; `ch-remote` `2a77651c6a628a5a0edf9ec07b79a2996104577662489ec670ae65511f17ba69`. It is the newest release, and the one the earlier spike used. Cloud Hypervisor was kept over Firecracker for this question for one reason: its memory image keeps the VM's configuration in a JSON file that its documentation says may be changed before a restore, which a restore onto a child volume needs. Nothing else in the rule depends on the hypervisor. The interfaces were read from the project's current documentation before use ([snapshot and restore](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/snapshot_restore.md)) and checked against the v55.0 binary's own `--help`.

**Guest.** Kernel: the Firecracker CI build `vmlinux-6.18.62` (SHA-256 `2e818477d7d6a7af007af7c3617c18da3ba23d146cfe08aee1c2ee604ec02aa7`), as in the earlier spike. Root: Ubuntu 24.04 minbase with Postgres 16.16, built by `mmdebstrap`, a 1.5 GiB raw ext4 file attached **read-only** and shared by every guest; the file is named by its SHA-256. PID 1 is a shell script that mounts the volume, starts Postgres (`shared_buffers=256MB`) and a root command agent. 1 GiB of memory, 2 vCPUs.

**Volume.** A volume group on the empty virtual disk, one thin pool of 30 GiB with 64 KiB chunks (`lvcreate -L 30G -c 64k -T mvn/pool`), one 4 GiB thin volume per instance with ext4 inside the guest. It reaches the guest as a block device with `direct=on`, so the guest's writes do not wait in the machine's page cache. A prepared "gold" volume holds an initialised Postgres with pgbench at scale 10; each instance starts as a thin child of it.

**Network.** Each instance has its own network namespace with one tap device. Every guest has the same address, as a fork must, and clients run inside the instance's namespace.

**Commands the supervisor runs** (`mvn.sh`):

- Cold start: `cloud-hypervisor --api-socket … --event-monitor path=… --kernel vmlinux --cmdline "console=ttyS0 reboot=k panic=1 root=/dev/vda ro init=/sbin/mvm-init" --cpus boot=2 --memory size=1024M --disk path=rootfs-<sha256>.ext4,readonly=on,image_type=raw path=/dev/mvn/v-<name>,image_type=raw,direct=on --net tap=tap0,mac=… --serial file=… --console off`
- Checkpoint: `ch-remote pause`; `ch-remote snapshot file://<dir>`; `lvcreate -s mvn/v-<name> -n ck-<name>-<nonce>`; `ch-remote resume`.
- Block map: `dmsetup message mvn-pool-tpool 0 reserve_metadata_snap`; `thin_dump -m --dev-id <id> /dev/mapper/mvn-pool_tmeta`; `release_metadata_snap`.
- Restore: `lvcreate -s -kn mvn/ck-… -n v-<name>`; `cloud-hypervisor --api-socket … --restore source_url=file://<dir>,resume=true,memory_restore_mode=ondemand|copy|copyonwrite`.

## What was built

`experiments/microvm-node/mvn.sh` is 280 lines of shell. It stands in for the node agent and its supervisor, and copies their shape: one directory per instance with a record of the VMM it started (PID and start time, so a reused PID is not mistaken for it); a VMM that outlives the command that started it; every state change a rename; a `recover` command for what a kill leaves. One command runs at a time, under a lock.

**Do not reuse `mvn.sh` as it stands.** The independent check found two code defects that accept a restore that loses data, and neither is fixed: the restore compares the volume's block map with a side file, `volume.map`, not with the digest in the manifest, so a replaced file passes a written snapshot; and a block map that cannot be read reads as empty, is recorded as empty, and then matches any volume ("Verification", findings 3 and 4).

**A checkpoint, in order:**

1. Write an intent file that names the snapshot this checkpoint will make.
2. Pause the guest.
3. Have the hypervisor write the memory image: `config.json`, `state.json` and `memory-ranges`, which is as large as the guest's memory.
4. Take a thin snapshot of the volume. It is never activated.
5. Resume the guest, or stop it for a sleep. The pause ends here.
6. Hash the image files, read the snapshot's block map, build the manifest, and stamp the snapshot with the identity as an LVM tag.
7. Sync the files and rename the manifest into place. **The rename is the moment the memory image exists.**

**A restore checks, in order, and refuses at the first failure:** the manifest hashes to the identity asked for; the hypervisor binary is the build that wrote the image; the root image the manifest names is on the node; each image file has the recorded size and SHA-256; the snapshot the manifest names exists, carries the identity, and has the recorded block map. Then one of two things. With no volume presented, it makes a new child of the snapshot and starts on that. With a volume presented, it starts on that volume only if the volume's block map equals the recorded one. The image holds the volume's device path, so the supervisor writes a copy of `config.json` with the new path; the hypervisor checks nothing about the device.

**A fork** runs the same checks, makes a frozen child of the parent's snapshot, writes a second manifest over hard links to the same image files, with a new identity that names the parent, and restores from that.

"Manifest" here means a file on the node beside the memory image. It is not an object in the store.

## What the identity is made of, and why

The identity of a memory image, as built, is the SHA-256 of its manifest, with keys sorted and the identity field left out. The manifest holds:

| Field | What it pins | Why it is there |
|---|---|---|
| `runtime`: name, version, SHA-256 of the binary | The build that wrote the image | An image restores only under that build ([ADR 0013](../adr/0013-isolation-classes.md)) |
| `memory`: SHA-256 and size of each of the three files | The image's bytes | A swapped, cut or damaged file |
| `root`: the root image's SHA-256 | The read-only root | The guest's memory holds cached blocks of every device it has open, not only the volume |
| `volume.pool_uuid`, `snapshot`, `snapshot_uuid` | Which snapshot, in which pool | To find it, and to tell "deleted" from "changed" |
| `volume.map_sha256`, `mapped_ranges` | The snapshot's block map | The volume state itself |
| `instance`, `parent`, `nonce`, `taken_at` | Whose it is, what it was forked from | Two checkpoints of one state still get two identities; a fork names its parent |

Three places hold the identity: whoever asks for the restore (the demonstration script here, the store in the design), the manifest, which must hash to it, and the snapshot, which is stamped with it. An edit to the manifest breaks the first. An edit that also recomputes the identity, asked for under the new one, breaks the third (step 10 below). The independent check showed the third is bookkeeping, not a defence: anyone who can run `lvchange` can stamp a snapshot, and a consistent forgery, asked for under its own identity, was accepted. Only the identity the asker holds defends, so in the design it lives in the store.

**The block map** is the list of mapped ranges of one thin device: which blocks of the device are mapped, to which blocks of the pool, each with the pool's time counter at the moment it was mapped. `thin_dump` prints it from a metadata snapshot of the pool, which the kernel documents as "a copy of the data mapping btree for use by userland" that "allows userland to inspect the mappings as they were when this message was executed" ([thin-provisioning](https://docs.kernel.org/admin-guide/device-mapper/thin-provisioning.html)). The kernel commits the pool's metadata before it reserves that copy (`__reserve_metadata_snap`: "We commit to ensure the btree roots which we increment in a moment are up to date").

**Why an equal block map means an unchanged volume.** Taking a snapshot raises the pool's time counter and sets `snapshotted_time` on both the snapshot and its origin. A write looks up its block, and the block counts as shared when `td->snapshotted_time > time`, where `time` is when that block was mapped ([dm-thin-metadata.c, v6.8](https://github.com/torvalds/linux/blob/v6.8/drivers/md/dm-thin-metadata.c), `__snapshotted_since`, `__create_snap`, `__set_snapshot_details`). A write to a shared block is given a new pool block. So after a snapshot, the first write to any block that existed at the snapshot, on either device, changes that device's block map. A write to an unmapped block adds a mapping and a discard removes one. Two devices in one pool with the same block map read the same pool blocks. This is inference from the source, and `thinprobe.sh` checked each case on the machine's kernel:

| Case (64 KiB chunks, 4 KiB writes) | Block map |
|---|---|
| No snapshot exists; a mapped block is overwritten | **unchanged** |
| A new snapshot against its origin | equal |
| After the snapshot, first overwrite of a block on the origin | changed |
| Second overwrite of that same block | unchanged (it already differs from the snapshot's) |
| First overwrite of a block on the snapshot | changed |
| The same bytes written back to a block on the snapshot | changed |
| A write to an unmapped block; a discard of a mapped chunk | changed |
| A buffered write the writer did not sync, to a new block | changed (the check flushes the device's buffers first; but `dd` closes the device, which writes its buffers out, so this row does not test the flush: see "Verification", attack 1) |
| After the snapshot is deleted, first overwrite of an old block on the origin | changed |

The first row is why a snapshot is needed at all, even for an instance that only sleeps: without one, a write leaves no trace. The sixth row is the direction of the error: the check can refuse a volume whose content is in fact the same, and it cannot accept one whose content differs. The demonstration compared it with a full read once in each direction: equal block maps with equal SHA-256 of the whole volume (step 3), and different block maps with different SHA-256 (step 4).

**Why not something else.**

- **The epoch.** It moves only when the authority to write moves; the loss needs no change of holder (ADR 0019).
- **The snapshot's name or UUID.** Step 8: the snapshot was mounted once on the machine. Same name, same UUID, 11 mapped ranges changed.
- **A counter the supervisor keeps.** It counts only the writes the supervisor knows about. A cold start, an operator's mount and another tool are exactly the writes it misses.
- **A hash of the volume's content.** Sound, and the only choice that would travel between pools, but it reads the whole volume: 5.5 s for this 4 GiB volume with a tenth of it mapped, in the pause or before every restore.
- **The block map.** About 0.09 s here for 1,100 ranges and 0.11 to 0.17 s for 32,768 single-chunk ranges. The cost follows the number of mapped ranges, not the size of the data.

**Its limits.** A block map means something only inside the pool it was read from. The manifest as built is therefore tied to one node's pool; see "What could not be verified". The pool's time counter is 24 bits wide in each mapping (`pack_block_time`), so a pool has about 16.7 million snapshots in it before the counter wraps. This spike did not look at what happens then; the independent check did, with the counter set by rewriting the pool's metadata: on kernel 6.8 dm-thin wrote mappings to the wrong pool blocks, live volumes read wrong data, and a snapshot changed content while its block map stayed equal ("Verification", finding 1). The check and the use are two steps with nothing holding the volume between them: the block map is read, then the hypervisor opens the device, and a write in that gap, or one held in the cache of a device stacked on the volume, is not seen. The independent check got both under a restored guest. And the rule assumes only the guest writes the volume while it runs: a write from the node between the memory image and the snapshot, inside the pause, would be captured in the snapshot and never noticed.

## Results

### The demonstration

`experiments/microvm-node/demo.sh` prints one line per step. All four full runs printed PASS on every line. The text is from the last run.

| Step | What it shows | Result |
|---|---|---|
| 1 | An instance boots cold on a thin volume passed in as a block device | PASS, Postgres answers after 0.9 to 1.1 s |
| 2 | A checkpoint under write load (one row per transaction from a writer that logs each acknowledged id, with pgbench read-write beside it) restores on a child of its snapshot with every acknowledged commit | PASS: 143 of 143 commits acknowledged before the pause present; the same after a clean stop and a cold boot on that volume; pgbench invariant holds; `pg_amcheck -a` clean; the instance that kept running holds all of its own |
| 3 | A sleeping instance wakes on its own volume, which nothing wrote | PASS: block map equal to the manifest's, and a full read of volume and snapshot gives the same SHA-256 |
| 4 | **The earlier spike's failure.** The woken instance commits 100 more rows and stops cleanly; the old image is restored over the volume | PASS: `REFUSED: volume: v-A has been written since the image was taken (… mapped ranges differ); start it cold, or restore onto a child of the snapshot` |
| 5 | The refused instance starts cold instead | PASS: it holds the 100 rows |
| 6 | Control: the same restore with the volume check switched off, on a copy of the moved-on volume | PASS (the loss reproduces): it starts and answers, shows 0 of the 100 rows, and after a clean stop and a cold boot holds 0 of the 100. In run 1, 5 inserts and a `CHECKPOINT` after the bad restore raised no error and the 5 rows survived. In runs 2, 3 and 4 the `CHECKPOINT` failed and the 5 rows were lost too |
| 7 | An image over another instance's volume | PASS: `REFUSED: volume: v-B is the volume of instance B, and the image is of instance A` |
| 8 | An image over its own snapshot, after the snapshot was mounted read-write once and unmounted | PASS: `REFUSED: volume snapshot: ck-A-… was written after it was taken (11 mapped ranges differ from the manifest's block map)` |
| 9 | A manifest edited by hand: its block map digest replaced with the current volume's | PASS: `REFUSED: manifest: its content hashes to …, not to the identity asked for (…); it was edited, or is another checkpoint's` |
| 10 | The same edit with the identity recomputed, asked for under the new identity | PASS: `REFUSED: volume snapshot: ck-A-… is not stamped with this identity` |
| 11 | The snapshot deleted | PASS: `REFUSED: volume snapshot: ck-A-… (LV …), which the manifest names, no longer exists` |
| 12 | A fork of step 2's checkpoint | PASS: both sides write, neither sees the other's rows, the fork holds the checkpoint's commits and none of the parent's later rows, and the parent's checkpoint restores again |
| 13, 16 | The supervisor is killed between the memory image and the snapshot, then between the snapshot and the manifest | PASS: a paused guest, the image files and an intent file, no manifest; at the second point also one snapshot |
| 14, 17 | A restore of what the kill left | PASS: `REFUSED: manifest: … holds config.json intent.json memory-ranges state.json but no manifest; that checkpoint was never completed` |
| 15, 18 | The next start (`recover`) | PASS: the guest is resumed, the partial image and the snapshot are removed, and the guest takes a write |
| 19 | A checkpoint after both kills | PASS: it completes and restores |

For every refusal the script compares the list of VMM processes and the names and UUIDs of all logical volumes before and after: they were identical each time.

### The pause

Five checkpoints, three seconds apart, of a 1 GiB guest under pgbench read-write with 4 clients. Milliseconds.

| | Median (range), last run | Medians of the four runs |
|---|---|---|
| Pause, image then snapshot | 1,055 (992 to 1,100) | 792, 1,080, 1,107, 1,055 |
| of which the memory image | 649 (606 to 680) | 639, 682, 692, 649 |
| of which the thin snapshot through `lvcreate` | 434 (268 to 449) | 127, 338, 456, 434 |
| of which the pause and resume calls | 5 to 34 each | |
| Pause, image and snapshot started together | 736 (671 to 836) | not run, 730, 722, 736 |
| After the resume: hashing 1 GiB, block map, stamp, sync, manifest | 1,439 (1,296 to 1,460) | 1,323, 1,394, 1,434, 1,439 |

- **The memory image dominates and is as large as the guest's memory.** Writing 1 GiB took 0.64 to 0.69 s, which is this machine's speed for writing a file: `dd` of 1 GiB of zeros to the same filesystem took 0.64 s. The earlier spike measured 0.12 s for the same call on another machine. The pause is therefore mostly a function of where the image is written and how much memory the guest has.
- **`lvcreate` inside the pause is slow and uneven:** 111 to 512 ms, against 106 to 116 ms with the guest idle and 32 to 72 ms for the three `dmsetup` calls that do the same on a pool without LVM. Why it varies under load was not investigated.
- **The two do not depend on each other**, only on the pause. Started together, the pause was the image's time.
- A checkpoint is not usable until the manifest is renamed, 1.2 to 1.8 s after the guest is already running again.

### Restore to first answer

From the request to Postgres's first answered `select 1`, three runs each. Milliseconds, medians, last run. The image had just been written, so it was read from the page cache.

| Path | Total | Check image | Check block maps | Make the child volume | VMM start to first answer |
|---|---|---|---|---|---|
| On a new child, `ondemand` | 1,598 | 620 | 197 | 289 | 401 |
| On a new child, `copy` | 1,517 | 664 | 200 | 289 | 363 |
| On a new child, `copyonwrite` | 1,423 | 656 | 198 | 326 | 245 |
| On a new child, `ondemand`, image sealed with fs-verity | 798 | 56 | 204 | 303 | 237 |
| Wake on the instance's own volume, `ondemand` | 1,268 | 608 | 349 (two maps) | 46 (none made) | 245 |

- **The hypervisor's part matches the earlier spike** (0.2 to 0.35 s there). The rule's part is larger than it.
- **Hashing the image on every restore costs 0.6 s per GiB here** and reads the whole file, which defeats a restore that is meant to fault memory in as it is touched. [fs-verity](https://docs.kernel.org/filesystems/fsverity.html) fits: sealing the 1 GiB file once, after the resume, took 0.68 s; after that the file refuses writes (`Operation not permitted`), its digest is read in 10 ms, and the kernel checks each page as it is read. The manifest then records the digest. Both `ondemand` and `copyonwrite` restored from a sealed file.
- **Each LVM call costs about 30 ms** (`lvs`), and a restore as built makes eight to ten. Checking one block map is one `thin_dump` run and three or four `lvs` calls. Making and activating the child is three LVM commands.
- **A wake on the instance's own volume** makes no child (45 ms against about 300) and checks two block maps instead of one (0.35 s against 0.2 s).
- **A guest restored `ondemand` refuses a new memory image for a while.** A checkpoint asked for right after such a wake failed with `VM on-demand memory restore is still in progress` until 1.0 to 1.1 s after the wake, for a 1 GiB guest. The supervisor resumed the guest and reported the failure.

### The thin snapshot, and small writes after it

- **Time:** above. **Space:** five snapshots of a volume with 10% mapped left the pool's data use unchanged to two decimal places.
- **Block layer** (`thinprobe.sh`, a 1 GiB thin volume fully written, 4 KiB random writes, a snapshot taken after second 4):

| Writes | Each second before | Each second after |
|---|---|---|
| `O_DIRECT` | 5,405 5,335 5,327 5,104 | 784 849 697 503 360 519 |
| `O_DIRECT` and `O_DSYNC` | 46 58 51 44 | 37 38 47 43 45 48 |

  The first write to each 64 KiB chunk after a snapshot copies the chunk, so plain small writes fell to roughly a tenth and had not recovered six seconds later. Writes that flush each time were already bound by the flush, about 20 ms on this virtual disk, and barely moved.
- **pgbench** (read-write, 4 clients, `-P 1`): one checkpoint in the middle of a run, and as a control a pause of the same length with no image and no snapshot.

| Run | Before (8 s) | After (whole seconds) | Ratio |
|---|---|---|---|
| Checkpoint, run 2 | 286 | 286 210 259 265 232 212 | 85% |
| Checkpoint, run 3 | 293 | 241 322 285 246 240 339 318 332 300 285 | 99% |
| Checkpoint, run 4 | 304 | 197 215 178 191 214 233 222 220 208 222 | 69% |
| Pause only, run 2 | 353 | 375 400 433 368 376 372 | 110% |
| Pause only, run 3 | 351 | 275 251 238 240 272 275 290 260 272 252 | 74% |
| Pause only, run 4 | 344 | 368 392 367 349 344 315 373 359 442 383 | 107% |

  The pause-only runs moved almost as much as the checkpoint runs, so pgbench on this machine does not settle the snapshot's cost: run 4 lost 31% for all ten seconds after a checkpoint, and run 3 lost 26% after a pause with no snapshot. The control is also not clean, because it ran on a volume whose last snapshot was 30 seconds old and still being paid for. pgbench is commit-bound, and the block-layer rows say a commit-bound load mostly hides the copy behind a slow flush. On NVMe, where a flush is fast, the first block-layer row is the one to expect.

### Fork, and what Postgres needs

After the fork both servers answered with the same system identifier and wrote WAL on timeline 1, under the same segment names. That is what ADR 0019 already says of a fork under gVisor, now seen under Cloud Hypervisor.

Postgres takes a new timeline in one way: "Whenever an archive recovery completes, a new timeline is created to identify the series of WAL records generated after that recovery" ([PostgreSQL 16, continuous archiving](https://www.postgresql.org/docs/16/continuous-archiving.html)). A server resumed from a memory image is not in recovery, so it cannot take one while running. The demonstration gave the fork a new timeline by creating `standby.signal`, restarting Postgres inside the guest, and promoting it: timeline 2 after 1.1 to 2.2 s. That restart empties `shared_buffers`, which is part of what the memory image was for. The system identifier stayed the same; this spike did not try to change it, and we know of no supported way (inference from the options of `pg_resetwal`, not tested).

So a forked Postgres needs, in this order: its archiving and replication pointed away from the origin's or switched off before it runs (`archive_command` can be changed with a reload; not tested here); the origin's replication slots dropped; then a restart into recovery and a promotion before it archives anything. The platform can give the fork a new identity and its own credentials. It cannot give Postgres a new timeline without that restart.

From the fork request to the fork's first answer took 2.7 to 3.0 s, most of it hashing the image twice and LVM calls; nothing in it was tuned.

Cloud Hypervisor gives each restored guest a new VM Generation ID, so that the guest kernel reseeds its random number generator ([snapshot and restore](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/snapshot_restore.md), "VM Generation ID"). The device was present in the guest (`VMGENCTR:00`), but this guest kernel logged nothing about it, and whether it reseeded was not checked. The documentation adds that "a program that seeded a generator of its own at startup carries that seed into every clone".

### Kills inside the pause

| Killed | What is left | The next start |
|---|---|---|
| Between the memory image and the snapshot | Guest **paused**; `config.json`, `state.json`, `memory-ranges`, `intent.json`; no snapshot; no manifest | Restore refused. `recover` resumes the guest and removes the directory |
| Between the snapshot and the manifest | The same, and one snapshot with no stamp | Restore refused. `recover` resumes the guest, removes the snapshot the intent names, and removes the directory |
| After the stamp, before the manifest (run once by hand, not in the script) | Guest running; image files, block map, a stamped snapshot; no manifest | `recover` removed the snapshot and the directory |

A guest left paused answers nothing and nothing in the hypervisor resumes it. An agent that takes its instances back after a restart must therefore treat "paused, with an intent and no manifest" as "resume, then discard". `recover` also removes any snapshot no manifest names.

## Stand-ins, and which way each one bends the numbers

- **Nested virtualisation and a virtual disk.** Pessimistic for the image write and for anything that flushes. It hides the copy-on-write cost for commit-bound work, which NVMe would show.
- **LVM commands for every dm-thin step.** Pessimistic by 80 to 400 ms inside the pause and about 0.3 s in a restore. The node agent can drive dm-thin directly.
- **The image is read back from the page cache.** Optimistic for restores, as in the earlier spike.
- **A shell supervisor.** Each `ch-remote`, `jq` and `lvs` call is a new process. Pessimistic by tens of milliseconds a step.
- **One node.** The identity never left the pool it was made in.
- **The identity asked for comes from the script.** It stands in for the store.

## What could not be verified

- **A second copy of the volume.** A block map is valid in one pool. A replica on another node, or a memory image moved to another node, needs its own record of the same state: a snapshot taken there in the same pause, with that pool's block map. Whether DRBD can take the two snapshots at one point, and what proves they are the same content, was not built. A content hash would travel, at the cost above.
- **The Sandbox class.** There the node mounts the volume and passes a directory in. Inference, not run: the same check works if it is made before the node mounts the volume, and a mount changes the block map (step 8), so an instance whose volume was unmounted and mounted again while it slept would be refused on its own volume and must wake on a child of the snapshot.
- **A Pinned volume.** A thick volume has no block map and no snapshot. Nothing here can pair a memory image with one.
- **Firecracker.** Not run. Its image keeps device paths in a binary file ([spike-microvm.md](spike-microvm.md), independent verification), so how a child volume is presented to it is a separate question.
- **Guests larger than 1 GiB, and partial images.** The pause as built grows with the guest's memory. Cloud Hypervisor's delta mode, which applies only to guests restored `copyonwrite`, was not tried.
- **Restores from a cold image**, from another node, or under another CPU model.
- **Encrypted images.** The design leans towards encrypting each image under the tenant's key. How that sits with fs-verity and with on-demand restore was not tried.
- **Deleting a checkpoint while a guest restored from it is still fetching memory.** The documentation says a `copyonwrite` guest needs the file "on disk **and unchanged** for the entire lifetime of the VM". Nothing here tracks that.
- **A crash of the machine**, as against a kill of the supervisor. The manifest and image are synced before the rename; that was not tested by cutting power.
- **A kill during a restore or a fork**, which leaves a child volume or a frozen snapshot with a manifest and no instance. `recover` does not handle these. The independent check ran them, and found one worse case: a kill after the hypervisor starts and before its record leaves a hypervisor running that nothing finds or stops.
- **The pool's time counter wrapping by real snapshots**, through LVM or through `mvn.sh`; the independent check reached it only by setting the counter. And a pool that runs out of space during the copy a first write makes.
- **The copy-on-write cost for a database on fast storage.**

## What this means for the ADRs

This note does not edit them. Sentences to add or change, as the spike proposed them; the independent check below amends them, and the ADRs took both:

- **ADR 0019**, "A memory image belongs to one volume state", replace "so the platform stores a volume snapshot taken in the same pause with each memory image, and refuses any restore onto a volume that is not that snapshot, older or newer" with: "so the platform stores a volume snapshot taken in the same pause with each memory image, records one identity for the pair, and never writes that snapshot. A restore runs on a new copy-on-write child of the snapshot, or on the instance's own volume when its block map still equals the snapshot's, and is refused on anything else, older or newer."
- **ADR 0019**, same item, add: "The identity is the digest of a manifest that names the runtime build, the image's files by content, the instance's read-only root by content, and the snapshot by its block map: which pool blocks the thin device maps. After a snapshot dm-thin gives every first write to a block a new pool block, on the snapshot and on its origin, so an equal block map means unchanged content, and the check can refuse a volume that is in fact the same but cannot accept one that differs. With no snapshot dm-thin overwrites in place and records nothing, so the snapshot is also what makes a later write detectable. Reading a block map took about 0.1 s on one VM, against 5.5 s to read a 4 GiB volume ([research/spike-memory-image-identity.md](../research/spike-memory-image-identity.md))."
- **ADR 0019**, same item, add: "A block map is valid in one thin pool. Each copy of a volume on another node needs its own snapshot of the same state and its own record of it; that is not built."
- **ADR 0019**, same item, add: "A memory image exists from the moment its manifest is renamed into place. The agent writes an intent before it pauses the instance; an instance it finds paused with an intent and no manifest is resumed, and what the intent names is removed."
- **ADR 0019**, "A fork gets its own identity", add: "A fork's volume is a child of the parent's snapshot and its manifest is new and names the parent, so the parent's image can be restored again. Postgres takes a new timeline only by a restart into recovery and a promotion, which took 1 to 2 s in a 1 GiB guest and empties its shared buffers; its system identifier does not change. Until then the fork must not archive to the origin's archive."
- **ADR 0019**, Open, add an item: "**How a memory image is checked at restore.** Forced: hashing a 1 GiB image took 0.6 s, more than the restore it guards, and reads a file that an on-demand restore is meant to read lazily. Option A: hash on every restore. Cost: 0.6 s per GiB on one VM. Option B: seal the image with fs-verity when it is written and record the file's digest; the kernel then refuses writes and checks each page as it is read. Cost: a filesystem with fs-verity on every node that keeps images, and an encrypted image must be sealed as stored. Research recommends Option B (restore 0.8 s against 1.5 s on one VM)."
- **ADR 0019**, Consequences, add: "A thin snapshot costs later writes: on one VM, 4 KiB direct writes fell to about a tenth for at least six seconds after a snapshot, because each first write copies a 64 KiB chunk. A workload that sleeps often pays this after every wake."
- **ADR 0013**, Consequences, after "Neither runsc nor the hypervisors check this, so the platform does", add: "The check was built for Cloud Hypervisor on dm-thin and refused every mismatched pair tried; with it switched off the same restore lost 100 acknowledged rows."
- **ADR 0013**, Open, "Which hypervisor runs the MicroVM class", add to Option A's costs: "a guest restored on demand refuses a new memory image until all its memory has been fetched (about 1 s at 1 GiB on one VM), so a just-woken instance cannot sleep or fork for that time; a memory image is as large as the guest's memory and writing it was most of a 0.8 to 1.1 s pause at 1 GiB".
- **ADR 0006**, Consequences, add: "A memory image can be paired only with volumes that can be snapshotted in the pause. An instance with a Pinned volume that has no snapshot has nothing to pair an image with, so it sleeps by stopping and wakes cold."
- **CONTEXT.md**, Memory image: "It is valid only with the volume snapshot taken in the same pause" could become "It is valid only on a child of the volume snapshot taken in the same pause, or on a volume still in that state". The glossary's **Identity** is store-assigned; what this note calls the identity of a memory image is a digest of content. If a memory image becomes an object in the store, its identity is the store's and this digest is a field of it. The documents should pick one name for the digest.
- **build-plan.md**, "What comes after", item 1, memory image identity: add "A spike built the rule for Cloud Hypervisor on dm-thin; what carries over is the manifest, the block map check and the order of a checkpoint. For the Sandbox class the check runs before the node mounts the volume (not yet run)."

## What this means for the hypervisor choice

**It does not move the choice.** The identity lives outside the hypervisor. The rule needs four things from one: pause, write a memory image, resume, and restore from an image onto a device the platform chooses. Cloud Hypervisor has all four, and its restore accepted the wrong volume without a word, as expected. The research note on the choice can take these as facts:

- **For Cloud Hypervisor.** The device path in the image can be rewritten, by documented design, so a fork or a restore onto a child volume needs no trick. `copyonwrite` restore answered first (about 0.2 s) and lets forks of one image share its pages.
- **Against, or to be designed around.** No memory image can be taken for about a second after an on-demand restore. The image is the full size of the guest's memory and its write is most of the pause. A guest paused by a supervisor that then dies stays paused.
- **Its own documentation states the hazard and leaves it to the user:** when the source keeps running, "its live disk content diverges from the memory captured in the snapshot", and "you should copy the disk images while the VM is still paused … Otherwise, you might end up in an undefined state".

**Not measured, and the choice still needs it:**

- Firecracker under the same supervisor: its pause for an image and a snapshot, and how a child volume is presented to it.
- The pause on bare metal with NVMe, and for guests of 4 GiB and more. The earlier spike's 0.12 s and this spike's 0.64 s for the same 1 GiB image say the machine matters more than the hypervisor.
- An image that holds only changed memory, on either hypervisor.
- How long after a restore each hypervisor refuses a new image, a live move or a fork, as the guest grows.
- A memory image paired with a replicated volume, on two nodes.

## What remains on the machine

After `demo.sh wipe`: no VMM process, no device-mapper device, no network namespace named `mvn-*`, no volume group, no mount, and no file under `/var/lib/mvn` or `/var/tmp/microvm-node`. What stays: the packages `setup.sh` installed (`lvm2`, `thin-provisioning-tools`, `mmdebstrap`, `jq`, `socat`, `bc`, `fsverity`, `postgresql-16` with its service disabled), and the `verity` feature flag on the root filesystem. `wipe` also left LVM's archive of every metadata change, 2,001 files (18 MiB) in `/etc/lvm/archive` and one in `/etc/lvm/backup`, which this list first missed; they have since been removed by hand, and `wipe` still does not remove them.

## How to rerun

```sh
export MICROVM_SSH=<ssh target of an amd64 Ubuntu 24.04 machine with /dev/kvm, root by sudo, and an empty /dev/sdb>
experiments/microvm-node/demo.sh setup     # once: packages, the pinned hypervisor and kernel, the guest image, the thin pool
experiments/microvm-node/demo.sh           # steps 1 to 19, then the numbers; about five minutes
experiments/microvm-node/demo.sh steps     # steps 1 to 19 only; about a minute
ssh "$MICROVM_SSH" sudo bash /var/tmp/microvm-node/thinprobe.sh    # the dm-thin facts and the block-layer write test
experiments/microvm-node/demo.sh wipe      # remove everything and list what is left
```

Run by hand on the machine, `setup.sh` takes another empty disk in `MVN_DISK`. `mvn.sh` prints its commands when run with none. Downloads stay on the machine; the folder holds the spike's four shell scripts and, in `verify/`, the verifier's three (below).

## Verification

By a verifier that did not build the spike, on 2026-12-09 from 23:01 to 23:29, on the spike's own VM (4 CPUs, 8 GiB, amd64, kernel 6.8.0, KVM under nested virtualisation). It read this note and the four scripts, reran the note's instructions, then attacked the rule for about 15 minutes of machine time. Its scripts are in `experiments/microvm-node/verify/`: `attack.sh` runs the attacks by name, `fuzz.sh` drives random dm-thin operations, and `wrap.sh` takes a pool past its snapshot counter limit. No script of the spike was changed. Every number here is from that one VM.

### The result in five lines

1. **The rerun passes.** The note's five commands ran as written: 29 of 29 lines PASS in the full run, 19 of 19 in the short run, and the dm-thin table reproduces row for row.
2. **"An equal block map means unchanged content" held in every test below the pool's snapshot counter limit, and broke above it.** dm-thin keeps 24 bits of the pool's snapshot counter in each mapping. With the counter set past 2^24, kernel 6.8 wrote new mappings that point at the wrong pool block. The live volume read wrong data, and a snapshot nobody wrote changed content while its block map stayed equal. Every snapshot costs one count.
3. **The spike's restore does not compare with the digest the identity covers.** It compares with a side file. Replacing that file made it accept a snapshot it had just refused, under the unchanged identity.
4. **The map reader fails open.** When `thin_dump` fails, the map reads as empty, and an empty map equals an empty map. A restore onto a moved-on volume was accepted and showed 0 of 100 later rows.
5. **Nothing holds the volume around the check.** A write fired after the check, and a write that had returned one second before the request but sat in the cache of a device stacked on the volume, both got under a restored guest.

### The rerun

The commands under "How to rerun", exactly, with `MICROVM_SSH` set and nothing else.

| Step | Result | Time |
|---|---|---|
| `demo.sh setup` | exit 0; the same three SHA-256 values as the note (hypervisor, `ch-remote`, guest kernel) | 55 s |
| `demo.sh` | exit 0, 29 PASS, `0 failed` | 4 min 13 s |
| `demo.sh steps` | exit 0, 19 PASS, `0 failed` | 1 min 8 s |
| `thinprobe.sh` over ssh | exit 0, four sections printed | 32 s |
| `demo.sh wipe` (run last, after the attacks) | `left: processes: 0; device-mapper: No devices found; namespaces: ; volume groups: ; mounts: 0` | 4 s |

**Were the instructions enough?** Yes, with three remarks. The packages were already on the VM, so the package install in `setup.sh` was not exercised from nothing. The `thinprobe.sh` line works only after some `demo.sh` call has copied the scripts over; in the order given it does. And `wipe` leaves 2,001 LVM archive files (18 MiB) in `/etc/lvm/archive` and one file in `/etc/lvm/backup`, which "What remains on the machine" did not list.

**The numbers against the note's.** Milliseconds, median (range).

| Quantity | The note | The rerun | Holds? |
|---|---|---|---|
| Commits acknowledged before the pause, all restored | 143 to 157 | 145 of 145, 156 of 156 | yes |
| Pause, image then snapshot | 1,055 (992 to 1,100); medians 792 to 1,107 | 1,181 (911 to 1,286) | no, 7% above the highest median |
| of which memory image | 649 (606 to 680); "steady 0.64 to 0.69 s" | 684 (662 to 742) | median yes, top no |
| of which `lvcreate` snapshot | 434; 111 to 512 | 418 (197 to 545) | median yes, top 6% over |
| Pause, both started together | 736 (671 to 836) | 699 (641 to 736) | yes |
| Manifest work after the resume | 1,439 (1,296 to 1,460) | 1,441 (1,387 to 1,703) | median yes, top no |
| Restore, on demand | 1,598 (1,433 to 2,183) | 1,569 (1,490 to 2,228) | yes |
| Restore, eager copy | 1,517 | 1,854 (1,549 to 1,902) | no, 22% above |
| Restore, copy-on-write | 1,423 | 1,391 (1,366 to 1,446) | yes |
| Restore, sealed with fs-verity | 798 (770 to 1,068) | 904 (887 to 1,996) | median yes, one run of three no |
| Wake on its own volume | 1,268 (1,216 to 1,282) | 1,268 (1,267 to 1,397) | median yes, top no |
| Snapshot through `lvcreate`, guest idle | 106 to 116 | 100 | yes, just under |
| Snapshot with dm-thin driven directly | 32 to 72 | 31 to 51 | yes |
| Block map digest, about 1,100 ranges | about 90 | 90 | yes |
| Block map digest, 32,768 ranges | 110 to 170 | 119 to 142 | yes |
| 4 KiB direct writes a second, before and after a snapshot | about 5,300, then 360 to 850 ("about a tenth") | 1,868 to 3,839, then 642 to 1,202 (about a third) | direction yes, size no |
| The same with a flush each | 44 to 58, then 37 to 48 | 71 to 92, then 57 to 71 | direction yes |
| pgbench after a checkpoint; after a pause alone | 69 to 99%; 74 to 110% | 104%; 92% | yes: it settles nothing, as the note says |
| Fork to first answer; new timeline | 2.7 to 3.0 s; 1.1 to 2.2 s | 2.7 s and 2.6 s; 1.1 s | yes |

The control (step 6) lost the 100 rows in both runs. In the full run Postgres raised no error and kept the 5 later rows; in the short run its `CHECKPOINT` failed. The note reports both behaviours.

**One row of the dm-thin table does not test what it says.** "A buffered write the writer did not sync ... changed (the check flushes the device's buffers first)" uses `dd`, which closes the device, and the last close of a block device writes its buffers out. A map read with no flush right after that `dd` had already changed. The flush is real and needed: attack 1 shows a writer that keeps the device open.

### The attacks

Run as `MICROVM_SSH=... verify/attack.sh NAME`, which copies itself to the machine and runs as root there. Below, C is a checkpoint of instance A taken with `--stop`, and S is its snapshot. Exit 3 is a refusal and exit 0 an accepted restore.

**1. Is the block map read from current metadata? HELD for the thin device; BROKEN through a device stacked on it.** `attack.sh stale`. `mvn.sh` runs `blockdev --flushbufs` on the thin device, then `reserve_metadata_snap`, which commits, then `thin_dump -m`. Nothing stops a write between the flush and the read.

| A write to v-A, then at once `restore C --name A --volume v-A` | Result |
|---|---|
| Buffered 4 KiB to a mapped chunk, no sync (`dd`) | exit 3, 3 ranges differ |
| Direct 4 KiB | exit 3 |
| The same bytes written back | exit 3 (the safe direction) |
| Buffered, through `/dev/mapper/mvn-v--A` | exit 3 |
| Buffered, to a chunk nothing maps | exit 3, 1 range differs |
| A writer that keeps the device open with one unsynced page (Python, no `fsync`, no close) | a map read with no flush: equal to the manifest's. Through `mvn.sh`: exit 3 |
| A writer that keeps the device open and dirties a new mapped chunk every 2 ms across the restore | exit 3, 329 ranges differ |

So the flush is load-bearing, and it works for the thin device's own buffers. `attack.sh stacked`: **BROKEN.** A linear device-mapper device was put on top of v-A; the spike stacks none, and an encrypted volume would. A writer wrote 4 KiB to a mapped chunk through it and kept it open. One second later `restore C --name A --volume v-A` exited 0. When the writer closed, its 4 KiB was on v-A under the running guest. The flush reaches only the device it is called on.

**2. A write that does not change the map. HELD below the counter limit; BROKEN above it.** `fuzz.sh`, two runs (seeds 1 and 7, 270 steps in all) in a pool of its own with the spike's chunk size: random snapshots of origins and of snapshots, direct and buffered 4 KiB writes, same-bytes writes, whole-chunk and partial discards, deletions and pool reloads, on up to six 16 MiB devices. At each snapshot it records what a manifest would, the block map and a full-read hash. After every step it reads every device's map; any device whose map equals a recorded map, or another device's, must read the same. 45 snapshots, 124 writes, 45 discards, 17 pool reloads, 1,223 map reads, 463 of them compared by a full read: no device had an equal map and other content. Through the supervisor, the instance's own volume after a wake and 100 rows was refused every time (44 ranges differ in one run, 1,159 in the demonstration's step 4). `wrap.sh`: **BROKEN**, finding 1 below. Smallest reproduction: `MICROVM_SSH=... verify/wrap.sh`.

**3. Discard then rewrite, and block reuse. HELD below the counter limit.** Covered by the fuzz: a pool reload resets the allocator, so freed blocks are handed out again, and no recorded map was ever reproduced with other content. The reason, from the source: a recorded map holds only mappings older than its snapshot, and every later mapping carries a later time. That reasoning is exactly what stops holding when the time wraps.

**4. Time of check against time of use. BROKEN (the note lists it as a limit).** `attack.sh toctou`. A background loop waits for `inst/A/restore/config.json`, which `mvn.sh` writes after its last check, then writes 4 KiB direct to a mapped chunk of v-A. The write finished 1,055 ms after the request; the restore exited 0 with `total_ms=1248`. After a stop, v-A held the node's 4 KiB at that chunk and S did not. `attack.sh attach`: with A running on v-A, `restore C --name X --volume v-A` passed every check of the supervisor, because the woken guest had not written yet. Only the hypervisor's own advisory lock stopped it (`Failed to get Write lock for disk image: /dev/mvn/v-A`); `mvn.sh` then waits 60 s for an answer and leaves a record that names a dead process. HELD by the hypervisor, not by the rule.

**5. The manifest. Hand edits HELD; the side file BROKEN; a full forgery passes, as it must.** A hand edit is refused because the identity is the SHA-256 of the manifest, the caller passes the identity, and the snapshot carries it as an LVM tag; the demonstration's steps 9 and 10 passed in both runs.

`attack.sh sidecar`: **BROKEN.** `check_snapshot` and `check_volume` compare the live map with the file `volume.map` in the checkpoint's directory. The manifest's `volume.map_sha256` is written at checkpoint and never read at restore.

```sh
mvn.sh checkpoint A --stop                 # identity C, snapshot S
lvchange -ay -K mvn/S; mount /dev/mvn/S /mnt/x; umount /mnt/x; lvchange -an mvn/S
mvn.sh restore C --name X                  # exit 3: "was written after it was taken (10 mapped ranges differ)"
# overwrite /var/lib/mvn/id/C/volume.map with S's present map; manifest, identity and tag untouched
mvn.sh restore C --name X                  # exit 0
```

The full read of S changed across the mount (`60bf59…` to `be8f81…`), the manifest still hashed to C, and its `map_sha256` (`c6a3a8…`) no longer matched the file (`dcdfa3…`).

`attack.sh forge`: a consistent forgery. After A moved on by 100 rows: delete S, take a new snapshot of v-A under S's name, rewrite `volume.map`, put the new UUID, thin id and map digest in the manifest, recompute the identity, tag the snapshot and link the new identity. Under the old identity: exit 3 ("content hashes to …, not to the identity asked for"). Under the forged identity: exit 0, and A answered with 0 of the 100 later rows. So the identity the caller holds is the whole defence. A confused supervisor that edits or mixes up a manifest is refused as long as the store asks under the identity it recorded. The tag on the snapshot adds nothing against anyone who can run `lvchange`; it is bookkeeping for `recover`. Root on the node can forge everything on the node, and the rule does not claim otherwise. The store, not the node, must be where the identity lives.

`attack.sh failopen`: **BROKEN.** A `thin_dump` that exits 1 was put first in `PATH`; the failure was injected, not found in the wild. `mapdump`'s exit status is that of `release_metadata_snap`, so the failure is not seen.

| Case | Result |
|---|---|
| `thin_dump` fails only at the restore | exit 3, with a wrong reason: "was written after it was taken (130 mapped ranges differ)" |
| `thin_dump` fails at the checkpoint | the checkpoint completes: a valid identity, `mapped_ranges: 0`, `volume.map` 0 bytes |
| That checkpoint; `thin_dump` working again; the volume moved on | exit 3 |
| That checkpoint; `thin_dump` still failing; the volume moved on by 100 rows | **exit 0; 0 of the 100 rows** |
| That checkpoint; `thin_dump` still failing; another instance's volume | **exit 0** |

`attack.sh onsnap`: **BROKEN.** `restore C --name X --volume S` exited 0: the snapshot's map equals itself, and nothing refuses a snapshot as a volume. X ran on the snapshot. Afterwards a restore of C on a new child and the wake of A on its own unchanged volume were both refused (42 ranges differ). One wrong argument uses the checkpoint up. Not run: a fork's frozen snapshot presented the same way; by the code it is accepted too.

**6. The image files. HELD.** `attack.sh image`, on the hashed path: another instance's `memory-ranges` of the same 1 GiB size; the file cut by 4 KiB; cut and padded back; one byte changed 100 bytes before the end; one digit in `state.json`; `config.json` edited. Each exit 3 with the file named; put back, exit 0. `attack.sh verity`, on the sealed path: a write and a truncate of the sealed file both fail with `Operation not permitted`. Replaced by an unsealed copy with one byte changed: exit 3. That copy sealed too: exit 3. Replaced by an unsealed byte-identical copy: exit 3 (the safe direction). One digit in `state.json`, which is not sealed: exit 3. Only `memory-ranges` is sealed, and fs-verity's digest covers every byte of it; `config.json` and `state.json` are hashed on every restore. Two limits. With fs-verity a damaged block is found when the guest touches that page, after the restore was accepted and the instance is running; with hashing it is found before anything starts. And the files are checked by path and opened by path later, so a swap in between is attack 4 again. Neither was run.

`attack.sh root`: the root image is checked by file name only. One byte of its last block changed: exit 0. `MVN_SKIP_IMAGE_HASH=1` in the caller's environment skips the hash of `memory-ranges` for any restore: another instance's memory over A's state, on a child of A's snapshot, started and answered.

**7. Kills during a restore and a fork. Mixed.** `attack.sh crash` runs a copy of `mvn.sh`, made on the machine by `sed`, with four more kill points.

| Killed | What is left | `recover` | The next command |
|---|---|---|---|
| Restore, after the child volume is made | `v-R`, tagged, no directory | does nothing | the same restore: exit 1, "v-R exists". `--volume v-R`: exit 0, correctly. `rm R` clears it |
| Restore, after the hypervisor starts, before its record | **a running hypervisor on `v-R` that no record names** | does nothing | the same restore: exit 1. `--volume v-R`: every check passed (the orphan had not written in 3 s), a second hypervisor started and exited on "API socket … already in use", and the command still printed `restored=R`, because the orphan answered; the record then names the dead process. `rm R`: "Logical volume mvn/v-R in use", directory removed, **hypervisor still running** |
| Fork, after the frozen snapshot | a directory with an intent, one untagged snapshot | removes both | a fork again works |
| Fork, after the fork's manifest | a complete checkpoint and a tagged snapshot whose identity nobody was given | keeps both | a fork again makes another; the first stays for good |

`cmd_start` has the same order as the restore: the process first, its record second.

**8. Fork and the Postgres timeline. HELD on the volumes; the archive is the hazard.** `attack.sh fork`. Parent and fork both had system identifier `7717520908775035532`, timeline 1 and `archive_mode off`. Each side took 200 or 300 inserts and `pg_switch_wal()`. Both closed a segment named `000000010000000000000009`, and the two files' SHA-256 differ. Pool blocks mapped since the checkpoint: 256 on each side, 0 in common. So they never write the same place on disk, and they do write the same timeline under the same names. After `standby.signal`, a restart and a promotion, the fork was on timeline 2 with `00000002.history`, and its system identifier was unchanged. What that means for WAL archiving, as inference with no archive run: before the promotion one archive would be offered two different files under one name, and either a point-in-time restore of the parent breaks or one side stops archiving and fills its volume. After the promotion the names differ only until the parent is itself promoted, when it too takes timeline 2 and writes its own `00000002.history`. Backup tools and standbys tell clusters apart by system identifier, so they cannot tell the fork from the parent, and a standby of one can attach to the other. Postgres cannot be relied on to keep them apart. The platform has to: a fork must be unable to reach its parent's archive and replication peers at all, by credentials and network, before its guest runs a single instruction.

**9. Writes in flight in the pause. HELD in 12 samples.** `attack.sh inflight`. Under pgbench with 8 clients, six sleeps with image and snapshot started together and six one after the other. After each, the stopped volume's map was compared with its snapshot's, so any write that reached the volume after the snapshot would show: 12 of 12 equal.

### Findings

| # | Finding | Label | Weight |
|---|---|---|---|
| 1 | The block map stops being an identity, and dm-thin corrupts live volumes, once a pool's snapshot counter passes 2^24 | design | high |
| 2 | Nothing holds the volume across the check, and the check flushes only the thin device itself | design | medium |
| 3 | The restore compares with `volume.map`, not with the manifest's `map_sha256` | code | medium |
| 4 | An unreadable block map reads as empty, is recorded, and then matches anything | code | medium |
| 5 | The snapshot itself is accepted as the volume, and used up | code | medium |
| 6 | A hypervisor is started before it is recorded; a kill in between leaves one that nothing finds or stops | code | medium |
| 7 | A fork shares its parent's system identifier and, until promoted, its WAL segment names | design | medium |
| 8 | A volume a running instance has open is accepted; only the hypervisor's advisory lock refuses it | code | low |
| 9 | A kill after a fork's manifest leaves a checkpoint nobody knows; a kill after a restore's child volume leaves a volume `recover` ignores | code | low |
| 10 | The root image is pinned by file name, and an environment variable switches the image hash off | code | low |
| 11 | With fs-verity a damaged image fails a running instance instead of refusing a restore | design | low |

**Finding 1 in full.**

- **Source.** `drivers/md/dm-thin-metadata.c`, v6.8: `pack_block_time` returns `(b << 24) | t` with no mask on `t`; `unpack_block_time` reads 24 bits of time; `__create_snap` does `pmd->time++` with no limit; `time` is 32 bits in the superblock.
- **Run.** `wrap.sh` builds a small pool with `dmsetup` from metadata whose counter `thin_restore` set to 2^24 − 3, then takes snapshots of one volume and writes 4 KiB chunks. It keeps a shadow file of what the volume should hold, and a full-read hash of each snapshot when taken. Up to counter 16,777,215 every read was correct. At 16,777,216 the first write after the snapshot read back wrong. `thin_dump` shows the new mappings with `time="0"`, `"1"`, `"2"`, `"3"`, and every one names an odd pool block (7, 9, 11, 13), where the control run's mappings used 6, 7, 8, 9, 10 in order: bit 24 of the time has landed in bit 0 of the block number. Two chunks of one device ended on one pool block (in the fifth snapshot `origin_block="0" data_block="9"` and `origin_block="3" data_block="9"`; in the volume, chunks 0 and 3 on block 13). A snapshot taken after the limit and never written had block map `aebb7df1c2f1` when taken and after one write to its origin, and content `60ff8d7c8223` when taken and `1c11c232848a` after: the supervisor's check would pass it. 12 wrong reads in the run, the same after a pool reload. The control, with the counter starting at 1,000: 0 wrong reads, and the snapshot unchanged.
- **What was not shown.** The counter was set with `thin_restore`, not reached by 16.7 million snapshots, which would take about 6 days at 30 ms each. LVM was not in the path; it does not look at the counter. Only kernel 6.8.0 was run.
- **Why it matters for this design.** Each checkpoint takes one snapshot, each restore on a child one more, each fork two, each cold start from a prepared volume one. Scale to zero is on by default, so a node's pool counts one for every sleep. At one snapshot a second a pool reaches the limit in 194 days; at ten a second, in 19. Past it the loss is not confined to memory images: every volume in the pool is at risk on its next first write.
- **What an agent can do** (inference, none tried): read the counter from the pool's superblock and stop taking snapshots in that pool at a margin below 2^24; retire the pool by moving its volumes to a new one; or rewrite the metadata offline with every mapping's time reset. Driving dm-thin without a snapshot for sleeps that wake on the same volume would spend fewer counts, but the first row of the dm-thin table says a write then leaves no trace.

**The scripts are not fixed.** Findings 3 and 4 each accept a restore that loses data: a replaced `volume.map` passes a snapshot that was written, and a block map that could not be read at checkpoint matches any volume. Findings 5 and 6 can use up a checkpoint or leave running a hypervisor that nothing stops. None was fixed, so `mvn.sh` is not to be reused as it stands; it shows the rule's shape, not a safe implementation of it.

**What the ADRs take from this,** beyond "What this means for the ADRs" above. A restore is accepted only when the agent, holding the volume with no other opener, reads a block map whose digest equals the one in the manifest that the store's record covers. A block map that cannot be read is a refusal. Because dm-thin keeps only 24 bits of the pool's snapshot counter in each mapping and writes wrong mappings past it (shown on kernel 6.8), the agent takes no snapshot in a pool within a margin of 2^24 snapshots, and the block map is an identity only below that. A hypervisor is recorded before it is started. A fork is cut off from its parent's WAL archive and replication peers before it runs. The design documents call what this note names the identity of a memory image its **memory image digest**, to keep it apart from the store-assigned identity of an object.

### Not run

- The counter limit reached by real snapshots, through LVM, or through `mvn.sh` end to end.
- A swap of an image file between its check and the hypervisor's open.
- Damage to a sealed image under the filesystem.
- A fork's snapshot presented as a volume.
- A real `archive_command` on parent and fork.
- A power cut or a crash of the VM; guests above 1 GiB.
- More than 12 samples of writes in flight, and more than 270 fuzz steps.

### The VM afterwards

`demo.sh wipe`, then checked by hand: no hypervisor, Postgres, pgbench, socat or script process; `dmsetup ls`: no devices; `vgs`, `pvs`, `lvs`: empty; `/dev/sdb` has no signature; no mount; no network namespace or tap device; `/var/lib/mvn`, `/var/tmp/microvm-node`, `/var/tmp/microvm-node-out`, `/mnt/mvn-x` and `/dev/mvn` gone. What remained: the eight packages this note lists (the Postgres service disabled and inactive), the `verity` flag on the root filesystem, and the LVM archive files, since removed.

One slip of the verifier's own: the first run of `fuzz.sh` had a bug, and `dd` made a plain file at `/dev/mvn/f1`, which then read differently from the volume beside it and looked like a break. It was found, the file removed, the script given `conv=nocreat`, and the run repeated.
