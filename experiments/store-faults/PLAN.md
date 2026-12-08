# Store faults: replaying a home control plane's incidents against the store

- **Status:** a plan for an implementer. Nothing here has run except the feasibility probe below.
- **Question:** Is the store (SQLite under an `etcd-io/raft` log, [ADR 0009](../../docs/adr/0009-sqlite-under-raft-in-process.md)) go, no-go, or "go with a stated minimum disk", on a disk like the owner's home control plane: one VM on a NAS, on a mirrored pair of consumer SATA SSDs shared with other volumes?
- **Method:** each incident from that control plane becomes a scripted scenario on an emulated disk. Every pass rule below is written before any run, and is not changed after.
- **Written output:** `docs/research/store-incident-replay.md` (outline at the end). Code and results stay in this folder.
- **Inferred, not verified,** is marked *(inference)*.

## The subject

**The first-build member is the subject.** That is `experiments/first-build/internal/store/member` at a pinned commit, one member, as stage 1a built it. Nothing in it is changed. This track adds a test applier and the tools around it, built against that pinned commit.

- **The test applier** (`cmd/sfmember`) writes decision-shaped transactions, the same shape as the sizing study's ([store-sizing.md](../../docs/research/store-sizing.md), "The setup"). Each decision upserts one instance row of about 1 KB (700 bytes of copied facts), with one secondary index (node), appends one history row, and writes one `requests` row keyed by the request ID ([ADR 0027](../../docs/adr/0027-admission-and-idempotent-requests.md)). A request ID already in `requests` applies as a no-op and returns the stored reply. That is what lets the checker see "applied once".
- It serves `POST /propose`, `GET /status` and `POST /snapshot` on 127.0.0.1, like `cmd/kvmember`. Its reply carries the applied index and the member's term. It also subscribes to its own member (`Member.Subscribe`) and writes every applied entry's index, term and request ID to an observer file **outside the emulated disk**. That file plays the part of the outside world, which remembers what it was told even when the disk forgets.
- **How it builds against first-build's internal packages.** `experiments/store-faults/go.mod` declares `module github.com/oldsj/k8s-nextgen/storefaults` and replaces `github.com/oldsj/k8s-nextgen` with an exported copy of `experiments/first-build` at the commit in `FIRSTBUILD_REV`. `scripts/build.sh` makes that copy with `git archive` into a build directory outside the repository, which changes nothing in the shared tree. Go allows a module whose path starts with `github.com/oldsj/k8s-nextgen/` to import that module's `internal/` packages; `golang.org/x/tools/gopls` does the same with `golang.org/x/tools/internal` *(inference that it works here; the first build step checks it)*. If it does not, the fallback is to copy `cmd/sfmember` into the exported tree and build there.
- **Seeds,** the sizing study's two smaller sizes, made through the log by `sfmember seed` in entries of 500 objects, then a log snapshot. The member directory is kept as a template and copied fresh for every run.

  | Seed | Nodes | Instances | Objects | Stands for |
  |---|---|---|---|---|
  | `homelab` | 100 | 3,000 | 20,000 | the owner's cluster by object count |
  | `1k` | 1,000 | 30,000 | 200,000 | the 1,000-node size, and the owner's database by size (about 180 MB here, 212 to 408 MB there) |

  The seeds carry no history rows, as in the sizing study. A database grown by months of history is not tested.

**Three members are not in the verdict.** No second member exists in first-build (there is no transport), and this track writes no replication code. What is lost without them:

- Whether members on separate disks hide one member's disk stall. With an election timeout of about 1 s *(inference)*, a 20 s stall on the leader's disk would cost one election, not 20 s of writes. On the owner's NAS, three VMs would most likely share one disk, so that would not help there *(inference)*.
- Leadership churn under CPU steal: missed heartbeats and elections while the leader is descheduled.
- A flush that lies on one of three members. Raft assumes a voter keeps what it acknowledged. A voter that forgets its log or its vote can, together with one more failure, lose committed entries *(theory, not tested)*.

One optional step at the end (O1) runs a stalled leader and a paused leader on the spike harness (`experiments/store-spike/verify/storespike`, three members with `--sendfirst --applyfirst` and the sizing checkpoint settings) on the emulated disk. It is cut first if the budget runs short. Its results are reported but do not enter the verdict.

## Assumed, for the owner to overturn

From `experiments/BUILD-RULES.md`:

- **SQLite driver: pure Go (`modernc.org/sqlite`),** as stage 1a. This matters here because the pure-Go driver offers no hook for SQLite's file layer, so a fault layer inside the process cannot reach SQLite's syncs. That is one reason the emulator is a file system.
- **The fair write queue stays, and must bound a runaway writer.** This track runs without it (stage 1 builds it), so scenario 4 measures the member alone and the queue's own rule is rerun in stage 1.
- **Recovery generation: revisions carry one.** The test applier does not model it; its revision is the log index. Scenario 5's findings are written against this choice: a flush that lies is a restore nobody announced.

Assumed by this plan:

- The etcd WAL fsync histogram from the owner's control plane stands for the disk's per-flush latency, for any small sync.
- That disk honours flushes, for scenarios 1 to 4 and 6. Nobody has tested it (below). Scenario 5 covers the case where it does not.

## The disk being emulated

From the owner's control plane, etcd's WAL fsync histogram over 16 days to 2026-12-08. Quantiles are interpolated inside power-of-two buckets.

| Window | p50 | p90 | p99 | p99.9 |
|---|---|---|---|---|
| Whole period | 1.5 ms | 5.1 ms | 18.1 ms | 60.8 ms |
| Last 7 days | 1.6 ms | 5.5 ms | 16.4 ms | 55.3 ms |
| Last 24 h | 1.8 ms | 6.4 ms | 15.9 ms | 32.0 ms |

- **Body:** 30% of syncs at or under 1 ms, 67% under 2 ms, 96.2% under 8 ms.
- **Tail:** over the whole period, 16,238 syncs over 64 ms, 3,216 over 128 ms, 97 over 512 ms and 9 over 1 s. About 21 million syncs in all *(inference from the rate: about 1 million a day, 3.1 million a day after the runaway writer began)*. That gives P(>64 ms) ≈ 7.6e-4, P(>128 ms) ≈ 1.5e-4, P(>512 ms) ≈ 4.6e-6 and P(>1 s) ≈ 4.2e-7. The last 24 h had 7 syncs over 512 ms.
- **For comparison:** etcd's backend commit had p50 3.0, p90 7.7, p99 28.7 and p99.9 99.9 ms. An older control-plane VM on the same NAS had p50 9.0, p99 31.5 and p99.9 104.8 ms.
- **Bandwidth is not measured.** The only clue is that one neighbour sustained 201 MiB/s of writes at queue depth 32 during an incident. The disk takes at least that much in large writes; small synced writes are slower *(inference)*.
- **Nobody knows whether the flush reaches the SSDs.** The iSCSI volumes on the same NAS returned from a flush while about 35 s of writes still sat in the NAS's RAM. The control plane's own disk was never tested. Its 1.5 ms median fits a flush that stops at a cache *(inference)*.

## The emulator

### What it must do

- Act on both the Raft log's syncs and SQLite's syncs.
- Reproduce the distribution above.
- Inject a stall of a chosen length.
- Add neighbour write load.
- Drop writes it has acknowledged as synced, for scenario 5.
- Sit on a memory-backed base: the cluster node's own disk syncs in about 2.3 ms at the median (BUILD-RULES), already as slow as the disk being emulated.

### Options considered

| Option | Verdict | What it cannot do |
|---|---|---|
| Device-mapper targets on the cluster node (`dm-delay`, `dm-flakey`, `dm-dust`, `dm-log-writes`) | Rejected | None of those four is in the node's kernel (probe below). Only `linear`, `snapshot`, `error` and the like are, which can stall a device (suspend) but not shape a distribution or lose a flush. `dm-delay` anywhere gives one constant delay per operation type, not a distribution (kernel documentation). Device-mapper and loop devices are node-wide names, so making them is a change to the node. |
| LazyFS (FUSE, C++) | Rejected as the main tool | No sync delay at all, and no dropping of data already synced; it drops only unsynced data (its README). Needs C++17, CMake, libfuse3 and libpcache built in the pod. Its README says the mount may be left in an undefined state after a crash. |
| An in-process shim | Fallback only | `modernc.org/sqlite` has no VFS hook for writes, so it reaches only the Raft log, and only by patching first-build's `raftlog` in the exported copy. It cannot touch SQLite's checkpoint syncs, which are the store's known tail. |
| **A Go FUSE passthrough, `faultfs`** | **Chosen** | Real device mechanics: queue depth, the drive's own write cache, the I/O scheduler, garbage collection, the effect of read load. FUSE adds about 0.2 ms per synced write (probe), and a round trip to the daemon for every write, which a real VM writing to its page cache does not pay. |
| A new Hyper-V VM, `nextgen-faults`, with a full kernel | Named fallback if FUSE fails on the node | With dm targets: a constant delay per operation (no distribution), a stall by suspend, and with `dm-log-writes` an exact replay to any point (good for scenario 5). Costs a VM build on the Hyper-V host, and its own virtual disk adds noise. |

### The feasibility probe on the cluster node

Run 2026-12-08, about 13:20 US Eastern. One short-lived privileged pod in the spike namespace (`golang:1.26-bookworm`, 2 CPUs, a 512 MiB memory-backed `emptyDir`), pinned to the one node, deleted afterwards. Not under the benchmark lock, so its timings are rough.

- **Kernel:** Linux 6.18.58 (Talos), x86_64, 24 vCPUs. `/proc/config.gz` is readable. Built in: `dm_mod`, `dm_snapshot`, `loop`, `fuse`. `/proc/misc` lists `device-mapper`, `loop-control` and `fuse`, and `/dev/fuse` is in the container.
- **Not in the kernel config at all:** `CONFIG_DM_DELAY`, `DM_DUST`, `DM_FLAKEY`, `DM_LOG_WRITES`, `BLK_DEV_RAM` (brd), `ZRAM`, `BLK_DEV_NULL_BLK`, `FAULT_INJECTION`. `dmsetup targets` lists zero, mirror, snapshot-merge, snapshot-origin, snapshot, crypt, striped, linear and error. No dm device was created.
- **A loop device over a tmpfs file worked:** 500 direct synced 4 KiB writes took about 157 µs each. It needed a new device node, and the loop device registry is node-wide, so it was detached at once; the first detach returned "Device or resource busy" and the retry succeeded. The node's loop devices are back as they were.
- **FUSE works.** A passthrough (`bindfs`) over tmpfs ran SQLite in WAL mode: the `-shm` memory map worked, a reader and a writer in separate processes worked, and `PRAGMA integrity_check` returned ok. Synced 4 KiB writes (write plus fsync) took about 4.7 µs each on tmpfs and about 209 µs each through FUSE.
- **The privileged container sees the node's root cgroup tree, writable.** There is no cgroup namespace. Writing there would change the node, so no step in this plan touches `/sys/fs/cgroup` except to read its own `cpu.stat`. That rules out CPU steal by cgroup quota.
- `CFS_BANDWIDTH=y`. `apt-get` works in the pod.

### `faultfs`: what it does

A FUSE passthrough written in Go with `github.com/hanwen/go-fuse/v2` (`fs.NewLoopbackRoot` and `fs.Mount`, with custom file handles that intercept `Write`, `Fsync`, `Setattr` for size, `Fallocate`, and the directory operations). The base directory is a memory-backed `emptyDir`. The member's whole directory (Raft log, log snapshots, `state.db` and its `-wal` and `-shm`) lives under the mount. Requirements:

- **Kernel passthrough (backing file descriptors) stays off.** With it on, reads and writes bypass the daemon. The kernel's writeback cache also stays off at first, so every write reaches the daemon before `write()` returns. An implementer who turns it on for speed must show the gate tests still pass.
- **Per-sync delay.** Each `fsync` or `fdatasync` sleeps for a delay drawn from an inverse distribution table (`dist/*.tsv`, quantile and milliseconds), interpolated log-linearly between points, minus the measured FUSE floor. The baseline table:

  | Quantile | 0 | 0.30 | 0.50 | 0.67 | 0.90 | 0.962 | 0.99 | 0.999 | 0.99924 | 0.99985 | 0.9999954 | 0.99999958 | 1 |
  |---|---|---|---|---|---|---|---|---|---|---|---|---|---|
  | ms | 0.5 | 1.0 | 1.5 | 2.0 | 5.1 | 8.0 | 18.1 | 60.8 | 64 | 128 | 512 | 1,000 | 2,000 |

  The 0.5 ms floor and the 2,000 ms cap are *(inference)*: the histogram's lowest bucket ends at 1 ms, and nothing says how far past 1 s the nine slowest went, except the 20 s stall, which scenario 1 injects on its own.
- **One device clock for bytes.** Writes enqueue their bytes on one shared queue that drains at `B` MiB/s, all files together, starting at once *(inference: as if the kernel writes back as soon as data is dirty)*. A sync waits until every byte its file wrote before the sync has drained, then for its sampled delay. So a big checkpoint step or a log snapshot's copy delays a Raft log sync queued behind it, as stage 1a's predecessors measured (SQLite's writes slowed the Raft log's sync from 4.2 to 10.8 ms, [ADR 0009](../../docs/adr/0009-sqlite-under-raft-in-process.md)). `-queue fifo` is the default and the pessimistic case. `-queue syncfirst` lets a syncing file's bytes go ahead of other files' unsynced bytes, the optimistic case. `B` defaults to 100 MiB/s, half the one measured large-write rate *(inference)*, and scenario 6 sweeps it.
- **Neighbour load.** `-neighbour <MiB/s>` adds bytes to the queue from no file.
- **Phases.** A neighbour incident is a replacement distribution: quantiles above p50 are multiplied by a factor that rises log-linearly from 1 at p50 to `m` at p99 and stays at `m` above, with `m` set so that p99 matches what the owner measured. Only p99 was measured in those incidents, so the shape is *(inference)*.

  | Phase | Measured WAL fsync p99 | `m` |
  |---|---|---|
  | `trim` (nightly TRIM) | 57 ms (35 to 57) | 3.1 |
  | `dumps` (seven database dumps at once) | 88 ms | 4.9 |
  | `qd32` (a neighbour writing 201 MiB/s at queue depth 32) | 197 ms | 10.9 |
  | `starved` (the hour of CPU steal) | 114 ms | 6.3 |

- **Stalls.** `stall <seconds> [on=<glob>] [ops=sync|all]`. With `on`, the stall begins at the next sync of a matching file, for example `state.db` for "inside a checkpoint". `ops=sync` (default) holds syncs and stops the byte queue draining; writes still return, as they would into a page cache. `ops=all` holds writes and directory operations too, as a kernel does once dirty pages pass its limit.
- **Durability.** `faultfs` keeps, per file, the pre-image of every range written since that file's last sync, and its size at that sync, so it can put the file back. Directory operations (create, rename, unlink) are durable at once in `-meta eager` mode (default). In `-meta strict` mode they are durable only once their directory is synced; an unlinked file is kept aside until then. Commands:
  - `cut` (an honest power cut): kill the member with SIGKILL, refuse every later operation, unmount, then roll every file and directory back to its last synced state.
  - `cut torn`: the same, but each unsynced 4 KiB page independently survives or not, at random. A kernel may write back any dirty page at any time, so a store must survive any such subset.
  - `freeze`: from now on a sync returns as usual but no longer makes anything durable. Followed by `cut`, this is **a flush that lied, in order** (everything after the freeze is lost).
  - `cut unordered` after `freeze`: each 4 KiB page written since the freeze independently reaches the disk or not, at random. This is **a flush that lied, out of order**: a cache that wrote some of its pages back.
  - Every random choice takes a seed that is recorded with the run.
- **A per-sync log** (time, file, bytes waited for, delay drawn, total time) so results can set the store's latency beside the emulated disk's.
- **A control socket** for the commands above, so one script drives a whole scenario.

### Calibration gate

Before any scenario, under the benchmark lock:

1. **G1:** first-build's own demonstration, `TMPDIR=<mount> KVMEMBER=<binary> scripts/stage1a.sh`, passes with delays off.
2. **G2:** SQLite in WAL mode on the mount with two processes: integrity ok, and the second writer waits on the first's lock.
3. **G3:** the store spike's `syncbench` (append mode: 4 KiB then `fdatasync`), 20,000 syncs per phase. Emulated p50, p90 and p99 within ±10% of the table, p99.9 within ±25%. The FUSE floor is measured with delays at zero and written down.
4. **G4:** a 1 MiB write then a sync takes the sampled delay plus 1 MiB / `B`, within ±10%, at `B` = 25 and 200 MiB/s.
5. **G5:** a 20 s stall measures 20.0 ± 0.1 s. `cut` then remount leaves exactly the synced content: a script writes, syncs, writes again, cuts, and compares bytes.

A failed gate is a blocker. Write it down and move to the fallbacks.

## The workload

- **The generator, `sfgen`,** sends decisions open loop: Poisson arrivals at a set rate, so bursts happen as they would. Latency runs from each decision's intended send time to its reply. Default mix: update a random existing instance. Scenario 4 adds a writer that creates objects with time-ordered (v7) identities and retires each one 5 s later.
- **It logs every request:** request ID (actor and sequence), intended, sent and reply times in ms, index, term, and outcome (applied, failed, or unknown).
- **Client timeout:** 60 s. On a timeout or a broken connection it retries with **the same request ID**, every 2 s, until it gets a reply or the scenario ends. `Propose` has no timeout of its own and kvmember's client gives up after 20 s, so a 20 s stall would otherwise turn into false failures.
- **Pinning.** The member runs with `GOMAXPROCS=4` (the owner's VM has 4 vCPUs), pinned with `taskset` to 4 of the pod's CPUs. `faultfs` and the generator are pinned to others. Each timed run records the pod's `cpu.stat` throttling counters, read-only, before and after.

## The checker, `sfcheck`

Run after every run, on the member's directory once the member is stopped, and on the generator's log and the observer file.

1. **No acknowledged decision lost.** Every request the generator saw applied has exactly one `requests` row, and the log entry at its acknowledged index still carries its request ID.
2. **Nothing applied twice.** Each request ID has exactly one history row and one `requests` row. A request ID that appears in two log entries (a retry) has a no-op as its second apply. Requests with an unknown outcome are applied at most once. The observer file shows no index applied twice with two different request IDs.
3. **The database matches the log,** in two ways:
   - Always: copy the member directory, delete the copy's `state.db` and its `-wal` and `-shm`, and open it. The member rebuilds from its newest log snapshot plus the log suffix (its own rebuild path). The two databases' table digests must be equal at the same applied index.
   - When the log since the seed's snapshot is complete (every run that takes no log snapshot): replay the seed plus every log entry through the test applier into a fresh database and compare digests.
4. `PRAGMA integrity_check` returns ok on `state.db`.
5. **For lost-flush runs:** whether what survived is a prefix of the acknowledged decisions (no acknowledged index survives while a lower one is lost), the count lost, and how many indexes were reused with a different request ID after the restart.

**"Recovered"** means all three of these hold, at a time T after the fault ends:

- a decision intended after T has applied;
- every decision intended before T has a reply (the backlog is drained);
- every 10-second window from T to T + 60 s has a p99 at or under the larger of 50 ms and twice the steady-state p99 for that seed (scenario 6a, the median of its runs).

**Recovery time** is T minus the fault's end, read from the generator's log at 1 s resolution. The fault's end is: the stall's end in the `faultfs` log, the last SIGCONT in scenario 2, the end of the runaway or neighbour phase, or the member's process start after a cut.

## Scenarios and pass rules

Numbered as in the brief. A rule marked **recorded** is measured and reported but does not score. Every scenario also has to pass the checker; that is rule C below and is not repeated. Unless a line says otherwise, a run is: the `homelab` seed, 12 decisions a second, the baseline distribution, `B` = 100 MiB/s, FIFO queue, `-meta eager`.

### 1. A long disk stall

**The incident:** formatting a volume with discard held one sync for 20.16 s. 218 applies were slow, 3 of 18 readiness probes failed, and the Kubernetes controller manager and scheduler restarted. Separately, syncs over 0.5 s happen several times a day.

**Runs** (600 s each, stall at 120 s):

- 1a: a 20 s stall at a random time, `homelab` and `1k`.
- 1b: a 20 s stall on the next sync of `state.db` (inside a checkpoint), `homelab` and `1k`.
- 1c: a 20 s stall on the next sync during a log snapshot (forced through `POST /snapshot`), `1k`.
- 1d: a 20 s stall with `ops=all`, `homelab`.
- 1e: a 20 s stall that begins 1 s after the member's process starts, `homelab`. The run script acts as a process supervisor: if the member exits, it restarts it after 1 s.
- 1f: slow syncs at a compressed rate: a 0.5 s sync every 100 s and a 1 s sync at 250 s and 500 s, `homelab`.

**Pass rules:**

- **1.1** In 1a to 1d, the member does not exit. An exit is a fail. If it exits on `SQLITE_BUSY` or `SQLITE_LOCKED` from a checkpoint, it is a code defect with a known fix (see Risks).
- **1.2** Every decision sent during the stall gets a reply with its retries, and none fails.
- **1.3** The slowest decision takes at most the stall plus 2 s (22 s).
- **1.4** Recovered within 10 s of the stall's end. *(Inference: 240 decisions queue at 12 a second, and the member admitted 193 durable commits a second one at a time on the laptop.)*
- **1.5** In 1e the member serves within 10 s of the stall's end, with at most one restart by the supervisor, and loses nothing.
- **1.6** In 1f each slow sync delays decisions by at most its length plus 100 ms, recovery after each is within 2 s, and the run's p99 without the 5 s after each slow sync is at or under 50 ms.
- **Recorded:** the write blackout (the longest gap between two replies), which bounds what any session renewal or lease would see in stage 2. Whether the member's own output names the slow sync, its file and its length, which is what a diagnosis would need ([ADR 0017](../../docs/adr/0017-diagnoses-are-declared.md)).

### 2. The hypervisor takes the CPU

**The incident:** for 40 minutes, 2.1 to 2.7 of the VM's 4 vCPUs were stolen by the hypervisor, with iowait under 0.05. The Kubernetes API's p99 was 7 to 13 s, and six controllers lost their Kubernetes leader-election leases (5 s timeout). In that hour, WAL fsync p99 was 114 ms, backend commit p99 185 ms, and 1,397 applies were slow.

**How steal is emulated:** `sfsteal` stops and continues the member's process with SIGSTOP and SIGCONT. It keeps it stopped 62% of the time (2.5 of 4 vCPUs), in stops of 2 to 20 ms drawn at random, with runs long enough to keep the ratio. This stops all four vCPUs together, which is harsher than real steal, where each vCPU is descheduled on its own *(inference)*. `faultfs` (the device) and the generator (the clients) are not stopped. In the real VM the clients were starved too, which lowered the load they offered.

**Runs:**

- 2a: 15 minutes of steal inside a 20-minute run, `homelab`, baseline disk. A log snapshot is forced at minutes 3, 8 and 13 of the steal.
- 2b *(if the budget allows)*: as 2a with the `starved` disk phase as well. The 114 ms fsync p99 that hour probably already contains CPU wait, so 2b counts it twice and is the upper bound *(inference)*.
- 2c *(if the budget allows)*: a milder emulation. Four busy loops at nice 0 pinned to the member's 4 CPUs, the member at nice +2 (CFS weights give about 61% to the loops when both want the CPU *(inference)*), plus a co-tenant load of 1.5 CPUs at the member's nice level, standing for the API server and controllers. The achieved steal is read from `/proc/<pid>/schedstat`. 2a and 2c bracket the real case.

**Pass rules (on 2a):**

- **2.1** The member does not exit.
- **2.2** p99 over the steal at or under 200 ms (ADR 0009's no-go line).
- **2.3** No decision over 2 s: well inside any lease or session renewal deadline of 5 s or more *(inference)*.
- **2.4** The member keeps up: in every 60 s window, replies are at least 99% of the decisions offered.
- **2.5** Recovered within 10 s after the last SIGCONT.
- **Recorded:** sync times as `faultfs` saw them against as the member saw them (the difference is CPU wait); the member's p99 against the incident's 185 ms commit p99; whether anything the member exposes would let a diagnosis say "starved".

### 3. An outage and return

**The incident:** the NAS was powered off for about 30 minutes. Separately, a reboot took 12.5 minutes and was followed by about 10 minutes unhealthy. ADR 0009 says the snapshot and truncation order "is tested by cutting power during a checkpoint and during compaction". Stage 1a tested process kills only, so every run here is new evidence.

**Runs** (load at 12 a second plus, in random cuts, a 5 s burst at 300 a second just before the cut, so checkpoints are in flight):

- 3a: an honest cut at each of first-build's seven crash points (`NEXTGEN_CRASH` kills at the point, then `faultfs` rolls back), in both `-meta eager` and `-meta strict`. 14 cuts.
- 3b: 50 honest cuts at random times, `homelab`.
- 3c: 20 torn cuts (`cut torn`) at random times, `homelab`.
- 3d: 10 honest cuts at random times, `1k`.
- 3e: one full 30-minute outage with nothing running, then a restart.
- 3f: return under load. A restart straight into the `qd32` phase for 5 minutes, as a mirror resync after a power loss would load the disk *(inference)*.
- After each restart, the generator first retries every request whose outcome the cut left unknown, with the same request ID. This is ADR 0028's "commit, lose the reply, restart the leader, then read the outcome".

**Pass rules:**

- **3.1** After every cut the member starts without help. A refusal to start after an honest cut is a fail: on a disk that honours its flushes, "a verified snapshot plus the log suffix can always rebuild the database" (ADR 0009).
- **3.2** The checker passes after every cut. Every retry of an unknown request either gets the stored reply or applies once.
- **3.3** Recovered within 10 s of process start on `homelab` and within 30 s on `1k`. The member waits up to 10 s to lead at start; that sets the first number *(inference)*.
- **3.4** In 3e, the same as 3.1 to 3.3. In 3f, the scenario 6c rule for `qd32`.

### 4. A runaway writer

**The incident:** each of six objects was recreated every 5 s, about 4,300 times an hour. Raft proposals went from about 11.5 to 33 to 38 a second (a 5-minute peak of 74), the database from 212 to 408 MB, the API's request rate from 53 to 100 a second, syncs from 1 million to 3.1 million a day, and the control plane's CPU from 38% to 75%.

**Runs:**

- 4a: 20 minutes. 3 minutes at 12 a second. Then 10 minutes with a runaway actor adding 24 a second, each a create of a new object, with its retirement 5 s later. In the middle 5 minutes of those 10 the runaway adds 62 a second, a total of 74. Then 2 minutes at 12 a second. `homelab`.
- 4b: a ramp to find the member's capacity on this disk. Open loop from 12 a second, times 1.5 every 60 s, until p99 passes 200 ms or replies fall under 95% of offered. `homelab` and `1k`.

**Pass rules.** Without the fair write queue no rule here can check that the writer was bounded; stage 1 reruns that.

- **4.1** The baseline actor's p99 during the runaway is at most the larger of 50 ms and 1.5 times its p99 in the first 3 minutes.
- **4.2** Tables and indexes other than history grow by at most 10% (measured with `dbstat`), and history grows by at most 2 KB per decision.
- **4.3** The write-ahead log peaks at or under 64 MiB plus one checkpoint step.
- **4.4** Recovered within 10 s after the runaway stops.
- **4.5** Capacity (4b) on `homelab` is at least 148 a second, twice the runaway's peak *(a margin chosen by this plan)*.
- **Recorded:** file growth in MB per hour of runaway, extrapolated, set beside the incident's 196 MB; syncs per decision; whether the member could name the writer (it cannot: actors are invisible to it before stage 1).

### 5. A flush acknowledged but lost

**The incident:** on the NAS's iSCSI volumes, a flush returned while about 35 s of writes sat in the NAS's RAM. A power cut then loses writes the store was told were durable. The control plane's own disk was not tested.

**Runs:**

- 5a (in order): `freeze`, then `cut` after W seconds, for W = 1, 5 and 35 s. Three trials each.
- 5b (out of order): `freeze`, then `cut unordered` after W, for W = 1, 5 and 35 s. Ten trials each, each with its own recorded seed.

**One member cannot pass "nothing lost" here, and no rule asks it to.** The member has nothing outside the disk to tell it the disk went back in time. The rules ask that it fail safe:

- **5.1** In 5a, the member starts. What it serves is a whole earlier state: a prefix of the acknowledged decisions, nothing applied twice, the database matching the log, integrity ok.
- **5.2** In 5b, the member either does that, or refuses to start with a message that names the damage, or rebuilds to a state that passes 5.1. It **fails** if it starts and serves anything else: a database ahead of its log, a decision in the database that is not in the log, a history row without its instance, or a failed integrity check.
- **Recorded,** and expected to show loss: acknowledged decisions lost (expected: those acknowledged in the W seconds); indexes reused with different request IDs, and terms reused, after the restart (the observer file sees them; the member does not); whether anything in the member noticed (expected: nothing).

### 6. The steady state, and neighbours

**The incident:** none. This is the everyday disk, plus the neighbour bursts the owner measured: TRIM nightly, seven database dumps at once, and a neighbour at queue depth 32.

**Runs:**

- 6a: 600 s, three runs each on `homelab` and `1k`. A 0.5 s sync is injected at 200 s and a 1 s sync at 400 s, so every run has the rare tail (see Scaling time).
- 6b: the minimum-disk sweep. `B` = 25, 50, 100 and 200 MiB/s, each with the baseline table and with every delay doubled, 300 s each on `homelab` (8 runs). On `1k`, `B` = 25 and 50 with the baseline table (2 runs).
- 6c: one 900 s run on `homelab` with the `trim` phase for 300 s, `dumps` for 60 s and `qd32` for 120 s, each after 120 s of baseline. One more 300 s run of `qd32` with neighbour load at half of `B`.
- 6d: one 6a run on `homelab` with `-queue syncfirst`.
- 6e: the "before" row. One 6a run on each seed with first-build's current checkpoints (`DefaultCheckpoints()`, background PASSIVE every 1 s and one on the apply loop above 4,096 frames).

**Pass rules (6a, after the checkpoint port):**

- **6.1** p99 over the run, without the 5 s after each injected slow sync, at or under 50 ms on both seeds: the median of three runs, with all three reported. Over 200 ms fails, as in ADR 0009. Between the two is marginal.
- **6.2** In 6c, decision p99 during each phase is at most twice that phase's sync p99 plus 10 ms, and recovery after each phase is within 10 s.
- **Recorded:** p99 with the injected syncs, p99.9, max, the emulated per-sync distribution as achieved, syncs and bytes per decision, and the write-ahead log's peak. From 6b, the smallest `B` and the slowest table at which 6.1 holds: that is the stated minimum disk.

### C. The checker, in every run

- **C.1** No acknowledged decision lost, except in scenario 5.
- **C.2** Nothing applied twice.
- **C.3** The database matches the log.
- **C.4** Integrity ok.

A single failure in any run is investigated before the next scenario. It is classed as a design failure or a code defect with a known fix.

## What no single member can pass

- **Losing nothing when its disk lies** (scenario 5). It needs a memory outside the disk: peers, or nodes that report the newest revision or session they hold.
- **Accepting writes while its only disk is stalled.** A one-member store's write blackout equals the stall (scenario 1). Three members on separate disks could hide it; three on one NAS could not *(inference)*.
- **Serving during an outage of its machine** (scenario 3). This is an availability question for three members, not a durability one.
- **Surviving the loss of its disk.** Not tested here. It is the backup and restore question.

## The verdict rule

Each failure is first classed as a **design failure** or a **code defect with a known fix**. A code defect does not change the verdict, but it must be fixed and its scenario rerun before a "go" is final.

- **Go** when every C rule holds in every run; the scored rules of scenarios 1 to 5 hold; and 6.1 passes on both seeds at the measured distribution with `B` = 100 MiB/s.
- **Go with a stated minimum disk** when every C rule and the scored rules of 1 to 5 hold, but 6.1 passes only on a faster disk than the one measured. The minimum is stated as a sync-latency table (the multiple of the baseline) and a bandwidth `B`, from 6b, with the owner's NAS placed on the same scale.
- **No-go** when any of these is a design failure:
  - an acknowledged decision is lost after an honest cut (3);
  - anything is applied twice;
  - the database and the log disagree;
  - after a flush that lied, the member serves a state that is not an earlier whole state (5.2);
  - 6.1 is over 200 ms at `homelab` size on the measured distribution, even with the checkpoint port at `B` = 200 MiB/s.
- **Folding in the sizing study.** The sizing study ([store-sizing.md](../../docs/research/store-sizing.md)) says how large a cluster and how small a machine the store fits on the laptop's NVMe drive. This track says what a slow shared disk does to that. The final sentence takes the stricter of the two. For example: "go up to the sizing study's limit on a drive at least as fast as X; on a disk like the owner's NAS, go up to `homelab` (or `1k`) size".

## Scaling time

- **The rare tail is compressed by injection.** At about 14 syncs a second (one Raft log sync per write batch, plus about two for each background checkpoint) a 600 s run has about 8,400 syncs. That gives about 6 over 64 ms and 1.3 over 128 ms, but a sync over 512 ms only once in 25 runs. Those slow syncs do not move a day's p99: about 5 a day, each holding about 6 decisions, out of a million decisions a day *(inference)*. So runs inject them on a schedule (6a, 1f) and report p99 both with and without the 5 s after each, plus each slow sync's own effect.
- **The 40-minute steal runs 15 minutes** (scenario 2). Nothing in the store builds up over time except the write-ahead log and log snapshots. The rule 2.4 check that the member keeps up in every window shows whether it holds steady, and the three forced log snapshots put every periodic job under steal at least once. A 40-minute run would also break the 25-minute limit on holding the benchmark lock. If 2.4 fails in any window, the result says so and does not extrapolate.
- **The 30-minute and 12.5-minute outages run as 60 s** in 3a to 3d. Nothing in the member depends on wall-clock time across a restart. The only clocks in `internal/store` are the 100 ms Raft tick, the checkpoint ticker and a 10 s wait to lead at start (checked by `grep` on the pinned commit). So the length of an outage cannot change the store's state on return *(inference from the code)*. 3e runs the full 30 minutes once to confirm it. The length does matter to node sessions and leases on return, which is stage 2's to test.
- **The stall is not scaled:** 20 s is 20 s.

## Before and after the checkpoint port

Stage 1 is porting the sizing study's checkpoint shape into first-build's `CheckpointPolicy`: 1 MiB background steps, the database file synced after each, the log restarted at 16 MiB, a 64 MiB backstop (`verify/sizing/best.env`). Latency rules need it. Correctness does not.

| Can start now, on the current pinned commit | Waits for the port |
|---|---|
| Building `faultfs`, `sfmember`, `sfgen`, `sfcheck` and `sfsteal`; the calibration gate | 6a, 6b, 6c, 6d (latency rules 6.1 and 6.2) |
| Seeds and templates | 1a to 1f as scored runs (1.3, 1.4, 1.6) |
| All of scenario 3 (cuts at crash points, random and torn cuts, the 30-minute outage) | 2a to 2c |
| All of scenario 5 | 4a, 4b |
| A first, unscored pass of 1a to 1e, to catch code defects early (rule 1.1) | |
| 6e, the "before" row | |

When the port is committed, `FIRSTBUILD_REV` moves to that commit, and scenarios 3 and 5 rerun on it in a shortened form: 3a plus 10 random cuts, and 5b at W = 5 s, as a regression check. Every result records the commit it ran on.

## Commands

All scripts start with `source "$(dirname "$0")/../../local.env"` and call `kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS"`. Pod specs carry `__NODE__`, replaced with `$SPIKE_NODE` when applied, and the label `track=store-faults`. No script holds a machine name, context or address.

```text
scripts/pods.sh up | down        create or delete sf-0 and sf-1
scripts/build.sh                 export first-build at FIRSTBUILD_REV, cross-compile (GOOS=linux GOARCH=amd64 CGO_ENABLED=0,
                                 nice -n 19 go build -p 2), copy binaries into the pods; binaries go to bin/ (ignored)
scripts/seed.sh homelab | 1k     make a seed template in the pod (no lock)
scripts/calibrate.sh             gates G1 to G5 (lock)
scripts/run.sh s1 [1a..1f]       scenario 1, all runs or one
scripts/run.sh s2 [2a..2c]
scripts/run.sh s3 [3a..3f]
scripts/run.sh s4 [4a|4b]
scripts/run.sh s5 [5a|5b]
scripts/run.sh s6 [6a..6e]
scripts/run.sh all               calibrate, then s3, s5, s1, s6, s2, s4, in that order
scripts/check.sh <run dir>       rerun the checker on a saved run
scripts/lock.sh acquire | release   owner store-faults
```

- **One `kubectl exec` per run** runs a whole in-pod script (`scripts/in-pod/*.sh`, copied into the pod). It mounts `faultfs`, copies the template, starts the member, generator and fault driver, runs the checker, unmounts, and writes a summary.
- **Polling:** the laptop side waits on that one exec. It polls nothing faster than every 10 s and never uses `--watch`.
- **`lock.sh`** is this track's own copy of the store spike's, with owner `store-faults`: retry every 10 s, hold at most 25 minutes, wait 120 s before taking it again, and break a lock older than 30 minutes.
- **Results** go to `results/<scenario>/<run>/`: `summary.json`, a per-second CSV, the `faultfs` per-sync log and the checker's report. The per-request log is gzipped, and kept outside the repository if it is still over 800 KB. Member directories and templates stay in the pod.

## Pods, budget and the lock

| Pod | CPUs (request = limit) | Memory | Memory-backed `emptyDir` | Use |
|---|---|---|---|---|
| `sf-0` | 8 | 10 GiB | 6 GiB | timed runs: the member on 4 pinned CPUs, `faultfs` on 2, the generator and `sfsteal` on the rest |
| `sf-1` | 4 | 8 GiB | 5 GiB | correctness runs (3, 5, the checker) in parallel, without the lock |
| Total | 12 of 14 | 18 of 28 GiB | inside the memory | disk: about 2 GiB of ephemeral storage each for binaries and logs, well under 30 GiB |

- **Memory:** a `1k` member directory is about 0.6 to 0.8 GB (database, log, two log snapshots), plus pre-images and the template *(inference)*. Scenario 4 can double the database.
- **FUSE needs a mount inside the pod.** First try `CAP_SYS_ADMIN` with `/dev/fuse` as a `hostPath` character device, which leaves `/sys/fs/cgroup` read-only. If the runtime refuses the mount, fall back to `privileged: true`, as the probe did, and touch nothing under `/sys/fs/cgroup`. Mount propagation stays private, so the mount dies with the pod.
- **2c needs 4 more CPUs** for its busy loops. It runs only while `sf-1` is down.
- **Quota.** The namespace has 26 CPUs. The spike's `store` StatefulSet holds 9 and stage 1 and 2's dev pod 4, so with this track's 12 the total is 25. That fits, with no room for 2c. Scaling `store` to zero replicas (keeping its claims) frees 9 CPUs and 18 GiB; this is a question for the supervisor below.
- **Needs the lock:** calibration; 6a to 6e; the scored runs of 1, 2 and 4; and the restart window of 3e (take the lock at minute 28 of the outage, release it 5 minutes after the restart).
- **No lock:** building, seeding, 3a to 3d, 3f's correctness check, 5a, 5b, the unscored first pass of 1, and the checker.
- **Lock time:** about 4 hours in all, in holds of at most 25 minutes: calibration 10 minutes, 6a about 70, 6b about 50, 6c and 6d about 30, 6e about 25, 1 about 70, 2 about 25 per variant, 4 about 40.

## Order of work

Highest-information first, within what can start before the port:

1. `faultfs`, the tools, the pods and the calibration gate. Everything depends on these.
2. **Scenario 5** (lost flush). The design question with the least evidence so far. No lock.
3. **Scenario 3** (power cuts). The first power-cut evidence for ADR 0009's rebuild claim. No lock.
4. **The unscored first pass of scenario 1,** for the checkpoint-error risk below. No lock.
5. **6e,** the "before" row (lock).
6. Once the port is committed, in this order: **6a** (sets the steady-state line that "recovered" uses), **1** scored, **6b**, **6c** and **6d**, **2a**, **4a** and **4b**, then 2b, 2c and 3e if the budget allows.
7. O1 (three members), last and cut first.

Write each run's result into `results/` as it finishes, and the note as the scenarios finish, so a stalled track still leaves evidence.

## Risks spotted in first-build, to watch

- **A checkpoint error can end the member.** `checkpointError` in `internal/store/member/apply.go` calls the fatal path when `sqlite.IsFault(err)`, and `IsFault` counts `SQLITE_BUSY` and `SQLITE_LOCKED` as faults. During a 20 s stall a checkpoint that collides with a lock held past `busy_timeout` (5 s) may exit the member. Scenario 1b and 1c aim at this. If it happens, it is a code defect with a known fix: treat BUSY and LOCKED from a PASSIVE checkpoint as "try later".
- **`Propose` waits only on its context.** A caller with no deadline waits as long as the disk stalls. That is fine for this test's generator, but stage 1's admission needs a stated deadline.
- **The member waits 10 s to lead at start, then gives up.** A stall during start (1e) may exit it.

## What must be rerun later

- **Stage 1:** scenario 4 with the fair write queue, where the rules are that the runaway writer gets no more than its share and the other actors' p99 does not move. Scenario 1 with ADR 0027's one-proposal-at-a-time admission, which has a ceiling of its own. Scenarios 3 and 6a with the real applier in place of the test applier.
- **Stage 2:** node sessions and leases across a long pause: scenario 1's 20 s stall, scenario 2's steal, and scenario 3's 12.5- and 30-minute outages. The rules are that no session lapses because the control plane fell behind, and that nothing is replaced under Replace after lease because of the control plane's own stall. Also the diagnoses for a slow sync, starvation and a runaway writer ([ADR 0017](../../docs/adr/0017-diagnoses-are-declared.md)).
- **Three members,** once a transport exists: a stall on the leader's disk, steal on the leader, and a flush that lies on one voter.
- **A backup while serving, and a restore.** The incident's hourly backup streamed the whole 401 MB database in about 30 s. The member's log snapshot (`VACUUM INTO`) is its nearest equivalent and runs in 1c and 2a. A restore and its recovery generation are not built.

## Outline of `docs/research/store-incident-replay.md`

1. **The question and the answer:** the verdict in one paragraph, with the minimum disk if there is one.
2. **The disk being emulated:** the measured distribution and incidents as above, described only as "the owner's home control plane: one VM on a NAS, on a mirrored pair of consumer SATA SSDs shared with other volumes". No machine names, addresses or dates beyond the measurement window.
3. **The setup:** the cluster node, the pods, the member's commit, the test applier, the seeds, the generator, `faultfs`, and what each fault does.
4. **The emulator's calibration:** target against achieved quantiles, the FUSE floor, and what it cannot emulate.
5. **One section per scenario:** the incident, the replay, the pass rules as written here, a results table, pass or fail per rule, and each failure classed as design or code.
6. **What no single member can pass.**
7. **The verdict,** with the sizing study folded in.
8. **What must be rerun,** and in which stage.
9. **What this means for the ADRs.** Each ADR named, and the exact sentence to change. Likely candidates, depending on results:
   - ADR 0009: the power-cut sentence ("It is tested by cutting power during a checkpoint and during compaction") becomes a result; where checkpoints run, and the minimum disk; a checkpoint's BUSY not ending the member.
   - ADR 0009 and ADR 0019: a flush that lies is a restore nobody announced. Whether "after a restore" rules need a way to detect one, such as nodes reporting the newest revision, session or placement generation they hold, and the member refusing to act when a node is ahead of it.
   - ADR 0027: what admission does while the disk stalls (deadlines, retries with the same request ID across a power cut).
   - ADR 0028: keeping each node's session order in the log means a disk stall blocks every session from opening.
   - ADR 0017: diagnoses for a slow sync, starvation and a runaway writer, and the facts each needs.
10. **What could not be verified:** real device mechanics, whether the NAS honours its flushes, its bandwidth, the shape of the tail in neighbour incidents, steal on separate vCPUs.
11. **Sources:** first-build's commit, go-fuse, the LazyFS README, the kernel's dm-delay documentation, the sizing study and the store spike. Regenerate `docs/research/sources.md` with `python3 -I experiments/tools/gen_sources.py` after adding links.

## Questions for the supervisor

1. **Free the spike's pods?** Scale the `store` StatefulSet to zero, keeping its volume claims. That frees 9 CPUs and 18 GiB, and is needed for 2c. Without it everything else fits, at 25 of 26 CPUs.
2. **The NAS's write bandwidth `B` is unmeasured.** Can the owner give the control-plane VM's disk write throughput, for example its written bytes per second during the format or the hourly backup? Without it the verdict states its minimum in `B` from the sweep and places the NAS at the 100 MiB/s guess.
3. **The three-member step (O1):** keep it as the last optional step, or drop it?
4. **The commit with the checkpoint port:** this track needs its hash when stage 1 commits it, to move `FIRSTBUILD_REV`.
5. **Privileged pods:** if `CAP_SYS_ADMIN` with `/dev/fuse` is refused, is `privileged: true` acceptable again, as for the probe?
