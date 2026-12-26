# Store sizing: the largest cluster and the smallest machine, as far as the store decides them

## The questions

1. Which changes keep SQLite's checkpoints from stalling the apply loop on a large database: the shape of the checkpoint, the identity format, the secondary indexes, a separate file for decisions, the page size and the apply batch?
2. With the best of them, what commit p99 does one store member reach across database sizes and decision rates, and at three sync costs?
3. From that: the largest node count one cluster's store can carry, and the smallest machine for a homelab cluster of 5, 20 and 100 nodes.

## The setup

- **The machine is the laptop of the cheap case** ([spike-store.md](spike-store.md), "The cheap case"): arm64 (8 cores), 24 GB, the internal NVMe drive, APFS, macOS 27.2, on mains power. All runs were native darwin/arm64 builds with Go 1.26.5 and the pure-Go driver (`modernc.org/sqlite` v1.64.0). The laptop ran other light work throughout; each run's load average at start and end is in its `results/*.txt`. No cluster and no virtual machine was used.
- **The harness** is the cheap case's: the investigator's instrumented copy of the spike's member (`verify/storespike`) with `verify/cheap/harness.patch`, plus this study's `verify/sizing/sizing.patch`. One member, one Raft log, open-loop decisions on a 1 ms ticker, latency from each decision's intended send time to its apply on the member. The Raft loop uses etcd's ordering (`--sendfirst --applyfirst`). Every decision upserts one instance row (about 1 KB, with 700 bytes of copied facts), appends one history row and one `requests` row, and the apply loop writes whatever has queued as one transaction.
- **Every sync is a full cache flush unless a row says otherwise.** The Raft log syncs with `F_FULLFSYNC` (what Go's `File.Sync` does on macOS), and SQLite runs with `PRAGMA fullfsync` and `checkpoint_fullfsync` on, so its checkpoints flush too. `synchronous=NORMAL`, WAL mode, a 1 GiB writer page cache, `GOMAXPROCS=4`.
- **Seeds.** The spike's two envelope seeds and two new ones made by the same generator, each with 30 instances and 2 workloads per node and filler objects up to the envelope's object count:

  | Seed | Nodes | Instances (the decision table) | Objects | File |
  |---|---|---|---|---|
  | `homelab` | 100 | 3,000 | 20,000 | 18 MB |
  | `1k` | 1,000 | 30,000 | 200,000 | 181 MB |
  | `5k` | 5,000 | 150,000 | 1,000,000 | 907 MB |
  | `15k` | 15,000 | 450,000 | 3,000,000 | 2.7 GB |

- **What this study added to the harness** (`sizing.patch`, all of it switched by environment variables so the cheap case's settings stay the default):
  - `--ckpt inc`: SQLite's automatic checkpoint off. A background goroutine on its own connection runs a `PASSIVE` checkpoint whenever `CK_STEP` bytes of the write-ahead log are not yet copied. The apply loop does two things after a `COMMIT`: once the log has passed `CK_RESTART` and the background has left at most `CK_STEP` to copy, it copies the rest itself, so that its next transaction restarts the log from the beginning; and as a backstop, once the log or its uncopied part passes `CK_CAP`, it waits for the background and checkpoints itself.
  - Accounting: frames appended to the log, log restarts, the log's peak, each checkpoint's length, and the distinct database pages each background checkpoint writes (read from the log's frame headers before it runs), attributed at the end to tables and indexes with SQLite's `dbstat`. Bytes written by the process come from macOS's `proc_pid_rusage` (`ri_diskio_byteswritten`), resident memory and footprint from the same call.
  - `IDFMT=seq|rand|v7` (the harness's `i-000123`, a random 128-bit identity, or a 48-bit millisecond time prefix followed by random bits), `DMIX=update|create` (a decision updates a random existing instance, or each decision is a new object with a new identity), `IDX=three|one|none` (secondary indexes on the decision table: tenant, node and workload; node only; none), `HIST=idrev|rev` (history keyed by identity then revision, or by revision then identity), `SPLIT=1` (the decision table in its own file, below), `SQLITE_PAGESIZE`, `MAXBATCH` and `LINGER_US` (the apply batch's cap, and how long the apply loop waits to fill it).
- **Runs.** One timed run at a time, each on a fresh copy of its seed (a real copy, not an APFS clone), deleted after the run. Part 1's runs last 120 s, Part 2's 180 s unless stated, and the rows the answers rest on 600 s, three times. "p99" is over every decision of the run, from the member's histogram; the trace's per-part figures drop the first 5 s.

## Part 1: the fixes on the 1,000,000-object database

### Baselines and the checkpoint's shape (item 1)

One member, every sync a full flush, 120 s per run. `base-in` is the cheap case's setting (a 16 MiB automatic checkpoint inside `COMMIT`, with a background pass every second). `base-app` runs the same 16 MiB checkpoint on the apply goroutine right after `COMMIT`, so each one is timed. `base-auto` is SQLite's default, a 4 MiB checkpoint inside `COMMIT`. `incN` is the incremental checkpointer with a background step of N, the log restarted at 16 MiB and capped at 64 MiB. "Disk bytes per decision" is everything the member's process wrote (Raft log, write-ahead log, checkpoints), from `proc_pid_rusage`.

| Run | Applied/s | p50 ms | p99 ms, whole run | p99 ms after 5 s | max ms | Checkpoints: n, p50 / p99 / max ms | Log peak MB | Disk bytes per decision | Load start / end |
|---|---|---|---|---|---|---|---|---|---|
| `p1-base-in-300` | 300 | 8.2 | 89.9 | **87.8** | 163 | in COMMIT: 103 log restarts | 17 | 128070 | 2.54 / 4.31 |
| `p1-base-app-300` | 300 | 7.9 | 105.3 | **104.3** | 220 | apply loop 103, 94 / 173 / 201 | 16 | 129280 | 4.05 / 3.54 |
| `p1-base-auto-300` | 300 | 8.2 | 133.6 | **129.7** | 581 | in COMMIT: 400 log restarts | 5 | 154247 | 3.54 / 15.33 |
| `p1-base-auto-300-rerun` | 300 | 9.2 | 75.2 | **74.0** | 125 | in COMMIT: 397 log restarts | 4 | 153377 | 3.23 / 2.84 |
| `p1-inc256k-300` | 300 | 10.4 | 84.7 | **82.3** | 137 | bg 5547, 11 / 19 / 69; restart 96, 72 / 89 | 18 | 125778 | 14.26 / 5.30 |
| `p1-inc1024k-300` | 300 | 8.0 | 75.2 | **74.3** | 99 | bg 1527, 11 / 28 / 52; restart 101, 68 / 81 | 16 | 127536 | 5.30 / 3.72 |
| `p1-inc4096k-300` | 300 | 8.0 | 89.9 | **89.0** | 183 | bg 313, 27 / 53 / 69; restart 103, 80 / 165 | 17 | 128945 | 3.58 / 2.14 |
| `p1-inc1024k-syncfsync-300` | 300 | 7.7 | 32.7 | **29.6** | 86 | bg 1557, 20 / 38 / 63; restart 103, 23 / 38 | 17 | 179382 | 2.25 / 2.55 |
| `p1-inc4096k-syncfsync-300` | 300 | 7.9 | 54.8 | **54.8** | 79 | bg 319, 46 / 63 / 128; restart 104, 48 / 62 | 17 | 158334 | 2.50 / 2.73 |
| `p1-inc1024k-syncfull-300` | 300 | 8.7 | 37.6 | **30.6** | 78 | bg 1527, 25 / 43 / 77; restart 101, 23 / 32 | 17 | 177538 | 2.73 / 3.16 |
| `p1-inc4096k-syncfull-300` | 300 | 8.2 | 59.3 | **58.3** | 134 | bg 316, 51 / 112 / 146; restart 103, 49 / 65 | 17 | 158049 | 3.16 / 4.27 |
| `p1-base-in-2000` | 2000 | 9.4 | 300.8 | **151.4** | 965 | in COMMIT: 427 log restarts | 34 | 91235 | 2.14 / 2.92 |
| `p1-base-app-2000` | 2000 | 9.0 | 136.2 | **135.5** | 265 | apply loop 432, 81 / 180 / 207 | 17 | 91810 | 3.01 / 2.29 |
| `p1-base-auto-2000` | 2000 | 25.8 | 374.0 | **375.5** | 729 | in COMMIT: 1642 log restarts | 10 | 120851 | 2.35 / 2.92 |
| `p1-inc256k-2000` | 2000 | 13.2 | 232.5 | **213.0** | 468 | bg 7911, 11 / 63 / 186; apply loop 107, 95 / 257 / 267 | 66 | 64634 | 2.84 / 2.62 |
| `p1-inc1024k-2000` | 2000 | 11.9 | 202.4 | **97.1** | 943 | bg 4982, 11 / 21 / 1137; restart 414, 67 / 108; apply loop 2, 53 / 211 / 211 | 66 | 91559 | 2.73 / 3.46 |
| `p1-inc4096k-2000` | 2000 | 9.8 | 313.0 | **147.3** | 517 | bg 1330, 12 / 49 / 243; restart 433, 68 / 186; apply loop 1, 80 / 80 / 80 | 66 | 92828 | 3.42 / 2.50 |
| `p1-inc1024k-syncfsync-2000` | 2000 | 11.0 | 202.4 | **51.6** | 513 | bg 4647, 20 / 58 / 188; restart 422, 21 / 48; apply loop 3, 126 / 145 / 145 | 65 | 142594 | 4.25 / 3.56 |
| `p1-inc4096k-syncfsync-2000` | 2000 | 9.6 | 544.9 | **72.3** | 1259 | bg 1371, 33 / 119 / 376; restart 446, 35 / 140; apply loop 2, 56 / 376 / 376 | 65 | 124960 | 3.75 / 3.00 |
| `p1-inc1024k-syncfull-2000` | 2000 | 13.2 | 241.9 | **214.5** | 711 | bg 3299, 29 / 114 / 711; restart 333, 26 / 84; apply loop 16, 58 / 393 / 393 | 66 | 134125 | 3.00 / 8.42 |
| `p1-inc4096k-syncfull-2000` | 2000 | 11.9 | 256.7 | **95.7** | 514 | bg 1358, 41 / 139 / 203; restart 441, 39 / 176; apply loop 1, 71 / 71 / 71 | 68 | 124155 | 8.14 / 3.07 |

- **The baselines repeat the cheap case at 300 a second** (90 to 105 ms, against 104 to 116 ms there) **and are worse at 2,000 a second on the large database**: 136 ms with the timed 16 MiB checkpoint, 301 ms with it inside `COMMIT`, 374 ms with SQLite's default. A 16 MiB checkpoint on this database took 81 to 94 ms at the median and up to 207 ms.
- **The load average reached 15 during `base-auto-300`**, from other work on the laptop. That row is rerun below.
- **Small background checkpoints are cheap, but the log's restart is not.** Background checkpoints of 256 KiB to 4 MiB took 11 to 27 ms at the median and ran beside the apply loop. But every time the log restarted, the apply loop's final copy of at most one step's frames took 67 to 80 ms at the median, and those copies set the p99 (75 to 90 ms at 300 a second, 202 to 313 ms at 2,000).
- **The cause is in SQLite's checkpoint.** In SQLite 3.54 (`walCheckpoint`), a checkpoint syncs the database file only when it has copied the whole log (`mxSafeFrame == mxFrame`). A partial checkpoint syncs the log and writes pages, but leaves them in the operating system's cache. So the background's partial checkpoints were cheap because nothing forced their pages to the drive, and the one checkpoint that finished the log, on the apply path, flushed all of them at once. Bounded steps alone move the cost, they do not remove it.
- **The fix: sync the database file after each background step.** The background goroutine calls `fsync` on the database file after each partial checkpoint (`CK_BGSYNC=fsync`), so the pages reach the drive while the apply loop keeps writing, and the final copy before a restart has little left to flush. The restart copy fell from 67 to 80 ms to 21 to 23 ms at the median. With a 1 MiB step, p99 after the first 5 s fell to **30 ms at 300 a second and 52 ms at 2,000**, from 104 and 136 ms with the cheap case's timed checkpoint. A plain `fsync` is enough because SQLite's own sync at the end of the log is still a full flush (`F_FULLFSYNC`); using a full flush for the extra sync as well (`syncfull`) was no better at 300 a second and worse at 2,000. This adds syncs and removes none, so durability is unchanged.
- **The 1 MiB step beat 4 MiB with the sync** (30 against 55 ms at 300 a second, 52 against 72 ms at 2,000): a background step's pages are written while the apply loop waits on nothing, but the restart copy waits for whatever the last step left.
- **It costs drive writes.** With the sync, each decision cost 143 to 179 KB of process writes, against 92 to 129 KB without it: pages that several checkpoints rewrite are now written each time instead of once from the cache. At 300 a second that is about 54 MB/s, or 4.6 TB a day (see "Memory, processor and disk" below; the best combination brings it to about 130 KB a decision).
- **The first seconds of a run are slower.** At 2,000 a second the whole-run p99 stayed at 202 ms while every second after the third had a p99 of 37 to 47 ms: the first 2 to 3 s, while the log filled for the first time and the indexes' pages were read from the drive, reached 513 ms. A member that restarts pays this once. The tables below give both figures, and the decisions in this note use the one after the first 5 s.
- **The log stayed bounded** (16 to 18 MB at 300 a second, 66 MB at 2,000, where the 64 MiB cap was reached), and nothing grew without bound in any run.


### Why checkpoints are long on a big database (item 2)

The same workload at 300 decisions a second on three database sizes, with 16 MiB background checkpoints (and the database file synced after each), so that each checkpoint copies the same amount of log. "Distinct pages" is what a checkpoint actually writes: each page once, however many frames hold it.

| Seed | Objects | Instances | Distinct pages per 16 MiB checkpoint (median) | Checkpoint length p50 / max ms | p99 after 5 s | Where the pages were |
|---|---|---|---|---|---|---|
| `homelab` | 20,000 | 3,000 | 522 | 42 / 138 | 54 ms | instance table 54%, history's primary-key index 18%, history table 15%, the three secondary indexes 8% |
| `1k` | 200,000 | 30,000 | 909 | 63 / 222 | 80 ms | instance table 38%, secondary indexes 39%, history 21% |
| `5k` | 1,000,000 | 150,000 | 1,551 | 94 / 541 | 107 ms | secondary indexes 62% (node 28%, workload 17%, tenant 17%), instance table 22%, history 15% |

- **The answer: the same 16 MiB of log holds about the same number of decisions on every database (about 350), but on a big database they touch more distinct pages, and a checkpoint writes each distinct page once, at random.** On the small database, 3,000 instances fit in about 750 table pages, so 350 updates land on the same pages again and again. On the large one, 150,000 instances and their index entries spread over tens of thousands of pages, so almost every update dirties pages no other update in that checkpoint touched. Distinct pages per checkpoint rose 3 times from 20,000 to 1,000,000 objects, and checkpoint length rose 2.2 times.
- **The secondary indexes are most of it on the large database.** Each decision moves an instance to a random node, so its `node` index entry is deleted from one random leaf and inserted into another, and the `workload` and `tenant` entries are rewritten because the harness's upsert sets those columns too. The three indexes wrote 62% of the pages; the row itself 22%.
- **History keyed by identity spreads too.** History's primary key is `(id, rev)`, so with random instances every history row is inserted at a random place in that index: 6 to 18% of the pages.

**Identities (item 2, continued).** The harness's decisions update existing instances, so the identity format cannot change where they land: an update goes where the object already is. Identity matters where a decision creates an object (an instance being placed for the first time, an outcome, the start and end of a diagnosis, all decisions in the glossary). Two runs where every decision was a new object with a new identity, on the 1,000,000-object seed built with each format:

| Run | Applied/s | p50 ms | p99 ms, whole run | p99 ms after 5 s | max ms | Checkpoints: n, p50 / p99 / max ms | Log peak MB | Disk bytes per decision | Load start / end |
|---|---|---|---|---|---|---|---|---|---|
| `p1-id-rand-create-300` | 300 | 8.9 | 39.9 | **33.5** | 117 | bg 1619, 20 / 50 / 137; restart 108, 22 / 99 | 17 | 180763 | 6.87 / 4.93 |
| `p1-id-v7-create-300` | 300 | 8.2 | 75.2 | **76.0** | 346 | bg 1484, 16 / 121 / 388; restart 99, 20 / 57 | 30 | 138972 | 4.63 / 5.59 |
| `p1-id-rand-create-2000` | 2000 | 11.2 | 306.8 | **144.3** | 605 | bg 4137, 22 / 114 / 215; restart 406, 22 / 38; apply loop 9, 128 / 156 / 156 | 66 | 136666 | 2.90 / 3.68 |
| `p1-id-v7-create-2000` | 2000 | 11.5 | 133.6 | **62.8** | 323 | bg 4462, 20 / 83 / 198; restart 322, 22 / 37; apply loop 5, 88 / 122 / 122 | 65 | 96248 | 3.94 / 3.00 |
| `p1c-id-v7-create-300` | 300 | 8.9 | 39.1 | **38.0** | 173 | bg 1557, 19 / 60 / 87; restart 103, 24 / 90 | 16 | 142216 | 3.54 / 3.47 |
| `p1c-id-rand-create-300` | 300 | 8.7 | 40.7 | **38.7** | 137 | bg 1666, 20 / 60 / 94; restart 111, 24 / 63 | 16 | 182397 | 3.19 / 2.29 |

| Run | Distinct pages written by background checkpoints | Of which the primary-key index of the instance table |
|---|---|---|
| `p1-id-rand-create-300` / `p1c-` repeat | 265,232 / 266,454 | 17% |
| `p1-id-v7-create-300` / `p1c-` repeat | 185,517 / 187,818 | 3% |
| `p1-id-rand-create-2000` | 1,515,341 | 20% |
| `p1-id-v7-create-2000` | 1,052,459 | under 3% |

- **Time-ordered identities cut the pages a checkpoint writes by 30% when decisions create objects** (and the bytes the process wrote per decision from 181 to 139 KB at 300 a second, 137 to 96 KB at 2,000). With random identities, each new object's identity lands at a random leaf of the primary-key index and of history's `(id, rev)` index; with a millisecond prefix, new identities go to the right-hand edge of both, where the same few pages take them all. The table itself is already appended in insertion order (it is a rowid table), so it did not change.
- **Latency at 300 a second did not change** (38.0 against 38.7 ms in the repeat; the first `v7` run at 300 a second had a slow background stall and 76 ms, the repeat did not). At 2,000 a second `v7` gave 63 ms against 144 ms in one run each, but the runs at that rate vary by more than that (below).
- **What remains random is the secondary indexes**, which no identity format changes: an instance's node, workload and tenant are not ordered by time.
- So the first build should assign time-ordered identities (a 48-bit millisecond prefix and random bits, as UUIDv7 does). It costs nothing measured here, it halves the identity's share of checkpoint writes, and an identity then reveals roughly when its object was created, which is already visible in history.


### Fewer indexes, history order, a separate file, page size and batching (items 3 to 6), alone on the cheap case's checkpoint

These ran on the cheap case's timed 16 MiB checkpoint (`base-app`). The variants with fewer indexes dropped them from the run's copy without a vacuum, which left their pages free all over the file for history to reuse; at 300 a second that gave stalls of several seconds, so those two rows are not used, and the variants were rerun on item 1's winner with a vacuum (Part 1c).

| Run | Applied/s | p50 ms | p99 ms, whole run | p99 ms after 5 s | max ms | Checkpoints: n, p50 / p99 / max ms | Log peak MB | Disk bytes per decision | Load start / end |
|---|---|---|---|---|---|---|---|---|---|
| `p2-pages16m-homelab` | 300 | 8.2 | 53.7 | **54.3** | 124 | bg 75, 42 / 138 / 138; restart 25, 59 / 77 | 65 | 76106 | 2.84 / 3.30 |
| `p2-pages16m-1k` | 300 | 10.4 | 81.4 | **79.8** | 133 | bg 78, 63 / 222 / 222; restart 25, 83 / 100 | 65 | 97801 | 3.27 / 3.44 |
| `p2-pages16m-5k` | 300 | 8.0 | 105.3 | **106.8** | 192 | bg 78, 94 / 541 / 541; restart 25, 110 / 148 | 65 | 129085 | 3.44 / 7.47 |
| `p1-id-rand-create-300` | 300 | 8.9 | 39.9 | **33.5** | 117 | bg 1619, 20 / 50 / 137; restart 108, 22 / 99 | 17 | 180763 | 6.87 / 4.93 |
| `p1-id-v7-create-300` | 300 | 8.2 | 75.2 | **76.0** | 346 | bg 1484, 16 / 121 / 388; restart 99, 20 / 57 | 30 | 138972 | 4.63 / 5.59 |
| `p1-id-rand-create-2000` | 2000 | 11.2 | 306.8 | **144.3** | 605 | bg 4137, 22 / 114 / 215; restart 406, 22 / 38; apply loop 9, 128 / 156 / 156 | 66 | 136666 | 2.90 / 3.68 |
| `p1-id-v7-create-2000` | 2000 | 11.5 | 133.6 | **62.8** | 323 | bg 4462, 20 / 83 / 198; restart 322, 22 / 37; apply loop 5, 88 / 122 / 122 | 65 | 96248 | 3.94 / 3.00 |
| `p1-idx1-300` | 300 | 9.4 | 3174.9 | **3170.9** | 4264 | apply loop 68, 166 / 4185 / 4185 | 18 | 79484 | 5.70 / 4.15 |
| `p1-idx0-300` | 299 | 11.0 | 4445.6 | **4419.8** | 5556 | apply loop 50, 160 / 5464 / 5464 | 16 | 52941 | 4.06 / 3.50 |
| `p1-idx1-2000` | 2000 | 8.9 | 159.6 | **152.9** | 295 | apply loop 331, 85 / 198 / 240 | 17 | 60754 | 3.16 / 3.25 |
| `p1-idx0-2000` | 2000 | 9.2 | 139.0 | **137.9** | 326 | apply loop 231, 90 / 211 / 265 | 17 | 39816 | 3.05 / 3.28 |
| `p1-histrev-300` | 300 | 8.2 | 153.4 | **138.3** | 495 | apply loop 96, 101 / 436 / 436 | 16 | 119805 | 3.50 / 3.96 |
| `p1-histrev-2000` | 1999 | 9.6 | 241.9 | **215.5** | 656 | apply loop 382, 90 / 233 / 267 | 17 | 82325 | 3.18 / 3.09 |
| `p1-split-300` | 300 | 8.3 | 41.5 | **39.3** | 121 | dec: bg 851, 16 / 46 / 73; restart 55, 21 / 67 / main: bg 896, 11 / 58 / 80; restart 58, 20 / 70 | 32 | 171566 | 3.96 / 3.83 |
| `p1-split-2000` | 2000 | 12.4 | 237.2 | **206.2** | 515 | dec: bg 3872, 15 / 72 / 136; restart 269, 19 / 60; apply loop 4, 45 / 132 / 132 / main: bg 2606, 15 / 69 / 608; restart 163, 19 / 94 | 114 | 123378 | 3.08 / 4.65 |
| `p1-batch32-300` | 300 | 7.4 | 114.0 | **116.3** | 597 | apply loop 103, 77 / 503 / 543 | 16 | 129082 | 3.68 / 3.86 |
| `p1-batch32-2000` | 2000 | 10.0 | 210.6 | **173.5** | 611 | apply loop 459, 81 / 183 / 212 | 17 | 95248 | 4.52 / 3.36 |
| `p1-linger5-300` | 300 | 11.0 | 179.8 | **187.2** | 554 | apply loop 87, 94 / 512 / 512 | 16 | 117816 | 3.86 / 4.46 |
| `p1-linger5-2000` | 2001 | 14.8 | 763.0 | **801.7** | 1845 | apply loop 395, 86 / 198 / 1404 | 19 | 87051 | 3.33 / 3.20 |
| `p1-page8k-300` | 300 | 8.0 | 153.4 | **157.5** | 357 | apply loop 190, 72 / 301 / 312 | 16 | 169708 | 4.33 / 5.10 |
| `p1-page16k-300` | 300 | 8.9 | 66.8 | **66.3** | 177 | apply loop 364, 46 / 105 / 127 | 17 | 252583 | 4.70 / 3.16 |
| `p1-page8k-2000` | 2000 | 13.7 | 251.7 | **198.4** | 533 | apply loop 765, 55 / 156 / 382 | 22 | 114874 | 3.19 / 2.84 |
| `p1-page16k-2000` | 2000 | 22.0 | 187.0 | **183.7** | 308 | apply loop 1364, 37 / 128 / 170 | 23 | 158407 | 2.77 / 3.33 |

- **Single runs on the cheap case's checkpoint vary by up to 60 ms** (`base-auto-300` gave 130 ms and, rerun, 74 ms), so these rows rank nothing finer than that. Clearly worse at both rates: batches capped at 32 entries, a 5 ms linger to fill batches, 8 KiB pages. 16 KiB pages helped at 300 a second (66 ms) and hurt at 2,000 (184 ms), and wrote 1.6 to 2 times the bytes per decision.
- **A separate file for decisions** (with item 1's checkpointer on both files) did not help: 39 ms at 300 a second against 30 ms for the same checkpointer on one file, and 206 ms at 2,000 against 52 ms. Each file then has its own restart copy and its own syncs, and the decision file's pages are the same random pages as before. What it costs: a batch is then two transactions, one per file, committed one after the other, each with its own applied index. A crash between them leaves the decision file one batch ahead; the member replays that batch from the Raft log into the other file only, which needs the apply loop to check each file's own index. It buys nothing here, so it is not worth that rule.

### Items 3, 5 and 6 again, on item 1's winner (Part 1c)

All with the 1 MiB background step and the database file synced after each. The variants with fewer indexes were dropped on the run's copy and then vacuumed.

| Run | Applied/s | p50 ms | p99 ms, whole run | p99 ms after 5 s | max ms | Checkpoints: n, p50 / p99 / max ms | Log peak MB | Disk bytes per decision | Load start / end |
|---|---|---|---|---|---|---|---|---|---|
| `p1c-win-300` | 300 | 8.3 | 35.4 | **35.3** | 107 | bg 1545, 21 / 36 / 471; restart 102, 24 / 32 | 28 | 178294 | 3.02 / 2.76 |
| `p1c-idx1-300` | 300 | 8.7 | 39.9 | **38.6** | 144 | bg 1274, 19 / 62 / 104; restart 85, 24 / 77 | 16 | 131505 | 2.78 / 4.30 |
| `p1c-idx0-300` | 300 | 8.7 | 34.7 | **34.4** | 114 | bg 1018, 19 / 47 / 74; restart 67, 24 / 53 | 16 | 92168 | 3.96 / 3.41 |
| `p1c-histrev-300` | 300 | 8.5 | 39.1 | **36.7** | 128 | bg 1499, 20 / 62 / 87; restart 100, 24 / 95 | 16 | 163524 | 3.41 / 4.48 |
| `p1c-page16k-300` | 300 | 10.8 | 691.1 | **704.2** | 1285 | bg 4770, 13 / 24 / 403; restart 340, 19 / 28; apply loop 1, 66 / 66 / 66 | 65 | 298100 | 4.48 / 3.67 |
| `p1c-page8k-300` | 300 | 10.2 | 41.5 | **39.8** | 136 | bg 2853, 18 / 33 / 100; restart 190, 19 / 63 | 17 | 223069 | 3.62 / 2.80 |
| `p1c-win-2000` | 2000 | 11.2 | 223.5 | **202.7** | 478 | bg 4350, 21 / 94 / 434; restart 399, 21 / 43; apply loop 8, 112 / 342 / 342 | 68 | 139525 | 2.80 / 2.38 |
| `p1c-idx1-2000` | 2000 | 10.6 | 114.0 | **54.3** | 279 | bg 4535, 19 / 67 / 197; restart 326, 21 / 198; apply loop 3, 90 / 141 / 141 | 65 | 97067 | 2.19 / 2.95 |
| `p1c-idx0-2000` | 2000 | 9.4 | 251.7 | **260.8** | 610 | bg 3437, 19 / 42 / 371; restart 237, 22 / 77 | 44 | 62059 | 2.87 / 3.17 |
| `p1c-histrev-2000` | 2000 | 11.2 | 313.0 | **201.4** | 732 | bg 4303, 20 / 77 / 636; restart 355, 23 / 52; apply loop 8, 112 / 376 / 376 | 67 | 123737 | 3.16 / 3.77 |
| `p1c-page16k-2000` | 2000 | 12.4 | 214.8 | **215.7** | 489 | bg 4498, 22 / 71 / 183; restart 1, 17 / 17; apply loop 376, 27 / 139 / 172 | 71 | 193866 | 3.35 / 2.96 |
| `p1c-page8k-2000` | 1998 | 11.2 | 251.7 | **188.0** | 466 | bg 4557, 21 / 95 / 425; restart 314, 20 / 31; apply loop 74, 27 / 357 / 357 | 66 | 158573 | 2.88 / 3.58 |
| `p1c-id-v7-create-300` | 300 | 8.9 | 39.1 | **38.0** | 173 | bg 1557, 19 / 60 / 87; restart 103, 24 / 90 | 16 | 142216 | 3.54 / 3.47 |
| `p1c-id-rand-create-300` | 300 | 8.7 | 40.7 | **38.7** | 137 | bg 1666, 20 / 60 / 94; restart 111, 24 / 63 | 16 | 182397 | 3.19 / 2.29 |

- **At 300 a second everything passes and nothing separates** (34 to 40 ms), except 16 KiB pages, which failed badly in this run (704 ms: the restart copy ran 340 times and the background wrote 298 KB per decision) after doing well on the old checkpoint. Page size stays 4 KiB.
- **At 2,000 a second on this database, nothing passes reliably.** The winner itself gave 52 ms in one run and 203 ms in its repeat. Counting the seconds after warm-up whose own p99 passed 50 ms: 10 to 27 of about 115 in every 2,000-a-second run, with single stalls of 200 to 730 ms, against 1 to 3 seconds at 300 a second. Which of them a run's p99 catches decides whether the run passes. The stalls fall inside background checkpoints (their max was 370 to 640 ms), at 60 to 140 KB of process writes per decision, that is 120 to 280 MB/s of small random writes with syncs. The drive does not sustain that evenly. Inference: this consumer drive's own write behavior under sustained random writes (its write cache filling) is the limit at this rate, not SQLite's code path.
- **Fewer indexes halve the writes.** Per decision: 140 to 178 KB with three secondary indexes, 97 to 132 KB with one, 62 to 92 KB with none. One index (on node, the one the scheduler and the node agents' lookups need) is the best combination below; each index added costs about 20 to 40 KB of drive writes per decision.
- **History keyed by revision did not help**: history was 15% of the pages, and the restart copy and the indexes dominate.

### The best combination, 10 minutes, three times (Part 1d)

The combination: incremental passive checkpoints of 1 MiB from a background goroutine, the database file fsynced after each, the log restarted by the apply loop's own copy once it passes 16 MiB, a 64 MiB backstop in the apply loop, and one secondary index (on node). Identities stay as the seed made them. Page size stays 4 KiB and a batch takes whatever has committed, up to 2,000 entries. On the 1,000,000-object database, every sync a full flush:

| Run | Applied/s | p50 ms | p99 ms, whole run | p99 ms after 5 s | max ms | Checkpoints: n, p50 / p99 / max ms | Log peak MB | Disk bytes per decision | Load start / end |
|---|---|---|---|---|---|---|---|---|---|
| `p1d-best-300-1` | 300 | 10.0 | 52.7 | **50.9** | 516 | bg 6309, 19 / 60 / 474; restart 421, 22 / 120 | 17 | 131751 | 2.17 / 8.27 |
| `p1d-best-300-2` | 300 | 10.4 | 36.9 | **36.7** | 133 | bg 6435, 19 / 51 / 109; restart 429, 21 / 82 | 16 | 133382 | 3.74 / 6.01 |
| `p1d-best-300-3` | 300 | 10.0 | 35.4 | **35.2** | 143 | bg 6451, 19 / 49 / 93; restart 430, 21 / 80 | 16 | 133696 | 5.09 / 3.40 |
| `p1d-best-2000-1` | 2000 | 12.9 | 91.7 | **90.4** | 408 | bg 22318, 20 / 74 / 251; restart 1608, 22 / 102; apply loop 16, 92 / 156 / 156 | 66 | 96858 | 7.68 / 3.19 |
| `p1d-best-2000-2` | 2000 | 12.7 | 139.0 | **70.9** | 1408 | bg 22397, 20 / 72 / 178; restart 1627, 22 / 109; apply loop 12, 103 / 148 / 148 | 66 | 97102 | 5.53 / 5.78 |
| `p1d-best-2000-3` | 1997 | 12.4 | 638.4 | **632.3** | 2343 | bg 22187, 20 / 68 / 1716; restart 1620, 21 / 1186; apply loop 13, 114 / 205 / 205 | 72 | 96278 | 3.53 / 10.27 |

- **300 a second passes: 35 and 37 ms in two runs, 51 ms in the first**, against 74 to 130 ms for the cheap case's checkpoint. The first run's load average rose to 8 during it from other work on the laptop; its seconds over 50 ms were 52 of 600, against 22 and 17 in the other two.
- **2,000 a second fails: 71, 90 and 632 ms.** About 110 of 600 seconds in each run had their own p99 over 50 ms. The third run's load average ended at 10, so the 632 ms is partly the laptop's other work; the other two still miss by 20 to 40 ms.
- **Writes per decision fell by a quarter**, from 178 KB to 132 KB at 300 a second, all of it from the dropped indexes.
- **The log stays small**: 16 MiB at 300 a second, 66 to 72 MiB at 2,000, where the backstop ran 12 to 16 times in 10 minutes for 90 to 200 ms each.

## Part 2: the sizing grid

Every cell uses the best combination from Part 1d, one member, 180 seconds, open loop, with updates to existing instances. The number is the p99 commit latency in milliseconds after the first 5 seconds. The last column is the one-proposal-at-a-time ceiling: a closed loop that sends the next proposal only after the last one applied, for 60 seconds. Cells far over the line (5,000 a second at 1,000,000 objects and above, on a full flush) were skipped. Each cell is one run; the rows the answers rest on are repeated below at 10 minutes.

| Objects | 10/s | 100/s | 300/s | 1000/s | 2000/s | 5000/s | One at a time: decisions/s, p99 ms |
|---|---|---|---|---|---|---|---|
| 20,000 full flush | 12.2 | 23.9 | 39.8 | 36.3 | 347.5 | 57.8 | 191, 10.0 |
| 200,000 full flush | 13.5 | 14.4 | 32.7 | 41.2 | 78.6 | 104.0 | 195, 9.8 |
| 1,000,000 full flush | 13.9 | 13.3 | 30.4 | 63.4 | 70.9 | skipped | 202, 9.3 |
| 3,000,000 full flush | 13.1 | 13.9 | 37.2 | 837.8 | 64.5 | skipped | 196, 10.7 |
| 1,000,000 barrier | skipped | skipped | 6.7 | 4.7 | 8.3 | 48.6 | 2991, 0.8 |
| 1,000,000 plain fsync | skipped | skipped | 5.2 | 3.9 | 10.9 | 81.8 | 4671, 0.6 |

"Barrier" and "plain fsync" set the Raft log's sync to `F_BARRIERFSYNC` or plain `fsync` and turn off SQLite's `fullfsync`. On macOS neither waits for the drive to put data on stable media. They emulate the cost of a cheaper durable sync (about 0.3 ms and 0.05 ms here) and nothing else: these rows say what the store does on a drive whose durable sync costs that much, such as a server drive with power-loss protection, not that these calls are durable on the laptop.

- **The 3,000,000-object, 10-a-second cell was run twice.** Another task's minute of full-flush syncs on the laptop's drive overlapped the first run (`p2-15k-10`) or the 15k seed's creation. The rerun (`p2-15k-10-rerun`), with no other syncing task, gave 13.1 ms against 13.0 ms; the table uses the rerun, since it is the clean one, and the agreement says the overlap did not change this cell. A short `go build` of this harness ran on the laptop during the rerun's third minute.
- **On a full flush, 300 a second passes at every size**, 30 to 40 ms, with 4 to 7 seconds in 180 over 50 ms.
- **1,000 a second passes at 20,000 and 200,000 objects** (36 and 41 ms) and fails at 1,000,000 (63 ms). At 3,000,000 the one run gave 838 ms, with 14 bad seconds; its 2,000-a-second run gave 65 ms. Single runs at these rates are dominated by when the drive stalls, so the repeats below decide them.
- **2,000 a second fails on a full flush at every size** (65 to 348 ms), and 5,000 a second fails where it was run.
- **Everything is applied.** At every rate up to 5,000 a second the store applied the whole offered rate. What fails is latency, not throughput: the drive's stalls under full flushes push single seconds to 200 to 800 ms.
- **The cheaper syncs remove the stalls.** At 1,000,000 objects, barrier passes up to 2,000 a second (8 ms) and is at the line at 5,000 (49 ms); plain fsync passes up to 2,000 (11 ms) and fails at 5,000 (82 ms). With either, the stalls fall from 8 to 17 bad seconds in 180 to 0 to 4.
- **One proposal at a time is bounded by the sync**: about 200 decisions a second on a full flush at every size (each decision waits for one full flush of the Raft log, about 4 ms, then its apply and reply, about 1 ms), 3,000 with barrier and 4,700 with plain fsync. A scheduler that waits for each decision before proposing the next is held to these rates; one that keeps several in flight is not.
- **Database size matters less than expected once checkpoints are short.** At 100 and 300 a second the four sizes give the same latency within noise. The size shows up in checkpoint length (p50 15 ms at 20,000 objects, 22 ms at 3,000,000) and in how often the drive stalls at 1,000 a second and above.

### Memory, processor and disk

From the same runs, full flush. Processor time is the member's whole process, which also runs the load generator and the client side of each proposal, so it is an upper bound for the store. Resident memory is sampled every 10 seconds; "steady" is the median after the first minute.

| Objects | Database file | Steady resident memory (10 to 5,000 a second) | Peak resident | Cores used at 10 / 300 / 2,000 / 5,000 a second |
|---|---|---|---|---|
| 20,000 | 18 MB | 170 MB to 1.6 GB | 2.2 GB | 0.11 / 0.26 / 0.48 / 0.60 |
| 200,000 | 181 MB | 880 MB to 1.7 GB | 2.0 GB | 0.10 / 0.28 / 0.45 / 0.59 |
| 1,000,000 | 907 MB | 0.8 to 2.0 GB | 4.1 GB | 0.09 / 0.23 / 0.41 / not run |
| 3,000,000 | 2.7 GB | 1.7 to 2.2 GB | 4.4 GB | 0.10 / 0.24 / 0.41 / not run |

- **Memory follows the page cache and the rate.** The harness gives the writer a 1 GiB SQLite page cache and reads every table into it before the run. At 1,000,000 objects and above, that warm-up is when resident memory peaks at about 4 GB; it then falls to 1 to 2 GB as macOS reclaims pages. At high rates memory grows with the rate, by up to 1.5 GB at 5,000 a second; inference: the Raft log's in-memory tail (50,000 entries) and the queued proposals. Inference: a member needs its working set (the current tables and their one index) in memory plus about 0.5 GB; at 20,000 objects that is well under 1 GB.
- **Processor time is small**: under half an M2 core at 2,000 a second. The processor is not what limits one member on this machine.
- **Stored bytes per decision**: 925 to 935 bytes for an update decision with one index, 1,870 bytes for a create decision with three indexes (a new row in the current table, its index entries and its history row). The Raft log adds 1,150 bytes per decision until a snapshot lets it be truncated.
- **Disk growth per day.** At 300 decisions a second, 930 bytes each is 24 GB a day of history per member; creates at 1,870 bytes would be 48 GB. The design's 39 GB a day, at 1.5 KB a decision, sits between them and holds as an estimate for a mix. At 10 decisions a second (100 nodes at 0.1 a second each) it is 0.8 GB a day.
- **Drive writes are the larger cost.** Each decision caused 90 to 140 KB of writes from the process (log frames, checkpoints and the Raft log), about 100 times its stored size, because each small batch rewrites whole 4 KiB pages in the log and again in the database file. At 300 a second that is about 39 MB/s, or 3.4 TB a day. A consumer drive rated for 600 TB written would reach its rating in about six months. At 10 a second, about 1.3 MB/s, or 110 GB a day.

### The ten-minute repeats

The study was stopped before all repeats ran. Finished: three runs at 1,000,000 objects and 300 a second (Part 1d), two at 3,000,000 and 300, three at 20,000 and 1,000, two at 200,000 and 1,000 (the third was stopped part-way and is not counted), two at 1,000,000 and 1,000, and two each at 1,000,000 and 2,000 for the two cheaper sync costs.

| Run | Applied/s | p50 ms | p99 ms, whole run | p99 ms after 5 s | max ms | Checkpoints: n, p50 / p99 / max ms | Log peak MB | Disk bytes per decision | Load start / end |
|---|---|---|---|---|---|---|---|---|---|
| `p1d-best-300-1` | 300 | 10.0 | 52.7 | **50.9** | 516 | bg 6309, 19 / 60 / 474; restart 421, 22 / 120 | 17 | 131751 | 2.17 / 8.27 |
| `p1d-best-300-2` | 300 | 10.4 | 36.9 | **36.7** | 133 | bg 6435, 19 / 51 / 109; restart 429, 21 / 82 | 16 | 133382 | 3.74 / 6.01 |
| `p1d-best-300-3` | 300 | 10.0 | 35.4 | **35.2** | 143 | bg 6451, 19 / 49 / 93; restart 430, 21 / 80 | 16 | 133696 | 5.09 / 3.40 |
| `p3-15k-300-1` | 300 | 9.8 | 37.6 | **37.3** | 298 | bg 6377, 19 / 59 / 216; restart 425, 21 / 188 | 16 | 131816 | 8.80 / 4.53 |
| `p3-15k-300-2` | 300 | 10.2 | 36.9 | **36.6** | 596 | bg 6420, 19 / 50 / 437; restart 428, 21 / 82 | 27 | 136929 | 3.10 / 3.92 |
| `p3-homelab-1000-1` | 1000 | 11.2 | 42.4 | **42.1** | 163 | bg 13394, 15 / 48 / 155; restart 892, 19 / 98 | 17 | 69002 | 4.37 / 5.34 |
| `p3-homelab-1000-2` | 1000 | 11.0 | 42.4 | **41.3** | 396 | bg 13408, 15 / 44 / 168; restart 893, 19 / 83 | 18 | 68295 | 5.40 / 3.37 |
| `p3-homelab-1000-3` | 1000 | 10.8 | 44.9 | **44.6** | 591 | bg 13363, 15 / 49 / 550; restart 890, 20 / 104 | 17 | 68856 | 9.45 / 10.00 |
| `p3-1k-1000-1` | 1000 | 10.0 | 50.6 | **50.7** | 359 | bg 14703, 15 / 50 / 158; restart 981, 18 / 78 | 56 | 87666 | 5.21 / 8.44 |
| `p3-1k-1000-2` | 1000 | 11.7 | 61.7 | **57.7** | 463 | bg 14693, 18 / 54 / 408; restart 980, 20 / 88 | 30 | 87530 | 3.16 / 6.38 |
| `p3-5k-1000-1` | 1000 | 11.0 | 91.7 | **91.7** | 611 | bg 14553, 20 / 67 / 304; restart 984, 20 / 137; apply loop 1, 38 / 38 / 38 | 65 | 106765 | 9.73 / 9.63 |
| `p3-5k-1000-2` | 1000 | 10.6 | 51.6 | **50.0** | 906 | bg 15041, 19 / 52 / 338; restart 1011, 20 / 89 | 35 | 108879 | 5.18 / 3.13 |
| `p3-5k-2000-barrier-1` | 2000 | 3.7 | 30.2 | **29.6** | 494 | bg 43372, 5 / 15 / 178; restart 2919, 4 / 84 | 43 | 132051 | 5.15 / 4.33 |
| `p3-5k-2000-barrier-2` | 1988 | 12.2 | 27488.3 | **27256.8** | 28070 | bg 23119, 5 / 71 / 664; restart 1595, 4 / 102; apply loop 30, 145 / 499 / 499 | 77 | 92757 | 3.92 / 198.51 |
| `p3-5k-2000-fsync-1` | 2000 | 3.1 | 24.3 | **24.6** | 848 | bg 44582, 5 / 11 / 302; restart 3117, 4 / 51 | 62 | 138137 | 6.66 / 5.67 |
| `p3-5k-2000-fsync-2` | 2000 | 5.1 | 2709.7 | **2675.7** | 4559 | bg 30565, 9 / 42 / 2244; restart 2193, 7 / 306; apply loop 9, 128 / 215 / 215 | 74 | 117137 | 82.13 / 12.02 |

- **Settled on a full flush: 300 a second at 1,000,000 and 3,000,000 objects** (35, 37 and 51 ms; 37 and 37 ms; plus the 180-second grid run at 37 ms), **and 1,000 a second at 20,000 objects** (41, 42 and 45 ms).
- **1,000 a second at 200,000 and 1,000,000 objects fails**: 51 and 58 ms, and 50 and 92 ms. In every ten-minute run at 1,000 a second, 22 to 53 of about 600 seconds had their own p99 over 50 ms.
- **The cheaper sync costs at 2,000 a second are not settled.** One clean run each passed (barrier 30 ms, plain fsync 25 ms), against 8 and 11 ms in the 180-second grid. Each second run overlapped heavy other work on the laptop (load average 198 at the end of one, 82 at the start of the other) and gave 27 s and 2.7 s; those two runs measure the laptop, not the store, and are not used.
- **Rows that rest on one 180-second run**: every grid cell not named above, including all of 10 and 100 a second, 300 a second at 20,000 and 200,000 objects, 2,000 and 5,000 a second on a full flush, all one-at-a-time ceilings, and the cheaper sync costs at 300, 1,000 and 5,000 a second.

## The answers

The envelope: about 200 objects a node, 0.02 to 0.1 sustained decisions a second a node, bursts of 0.4 to 3 a second a node. All of this is one store member on one laptop with a consumer NVMe drive; it is an upper bound for the store on this machine class, not for a cluster.

**The largest node count at 50 ms p99.**

- **Full flush (about 4 ms, durable): 3,000 to 15,000 nodes, at 300 sustained decisions a second.** 300 a second held 50 ms on 3,000,000 objects (15,000 nodes' worth) in five ten-minute runs over two sizes; 300 a second is 3,000 nodes at 0.1 a second each or 15,000 at 0.02. The binding constraint is the drive's stalls under full flushes at 1,000 a second and above, not the database size, the processor or memory. Bursts are the tighter limit: holding 50 ms through a burst of 0.4 to 3 a second a node at 300 a second is 100 to 750 nodes. Above that, bursts of 2,000 to 5,000 a second were all applied, at p99 of 58 to 350 ms (single runs). Confidence: medium for the sustained line, low for bursts.
- **Barrier or plain fsync (about 0.3 and 0.05 ms, emulated): about 5,000 nodes measured, at 2,000 decisions a second.** Only the 1,000,000-object database was run at these costs. 2,000 a second passed in the grid and in one clean ten-minute run each; that rate is 20,000 to 100,000 nodes by the sustained ratios, and 670 to 5,000 by the burst ratios. Objects past 1,000,000 were not run at these costs, so the measured bound is 5,000 nodes and the rate allows more. Confidence: low.
- **One proposal at a time** is about 200 decisions a second on a full flush (single runs at each size). A scheduler that waits for each decision before the next caps a full-flush cluster at 2,000 to 10,000 nodes sustained, whatever the store could otherwise do.

**The smallest machine.** Clusters of 5, 20 and 100 nodes hold about 1,000, 4,000 and 20,000 objects and make 0.1 to 0.5, 0.4 to 2, and 2 to 10 sustained decisions a second, with bursts to about 15, 60 and 300 a second. The 20,000-object database covers all three.

| Nodes | Cores | Memory | Disk | Sync class |
|---|---|---|---|---|
| 5 | 1 | 512 MB for the store | an SSD; history about 40 MB a day at 0.1 a second a node | full flush, measured |
| 20 | 1 | 512 MB for the store | an SSD; about 160 MB a day | full flush, measured |
| 100 | 1 | 1 GB for the store | an SSD; about 0.8 GB a day, and about 110 GB a day of drive writes at 10 a second | full flush, measured |

- **Evidence.** On 20,000 objects and a full flush: 12 ms at 10 a second, 24 ms at 100, 40 ms at 300 (single runs) and 41 to 45 ms at 1,000 (three ten-minute runs). The process used 0.1 to 0.26 of one M2 core up to 300 a second, including the load generator, and held 170 to 350 MB resident. The full flush was the slowest sync tested and it met 50 ms with room at these rates. Confidence: medium for latency, which was measured; the memory and core rows are measured upper bounds rounded up to a machine size.
- **Not measured**: a sync slower than the laptop's full flush (an SD card, a hard disk, a network volume), a slower processor, and less memory than the laptop has. Inference: the drive's write volume, about 100 KB per decision, rules out SD cards for 100 nodes.
- **Three members (reasoned, not measured).** Each member needs the same memory and disk. Each commit adds one network round trip and waits for one follower's sync in parallel with the leader's, so on a LAN p99 rises by about one sync and one round trip. Three members triple the drive writes across the cluster.

**Go or no-go.** Go for the store as designed, one SQLite file a member under the Raft log, for clusters up to a few thousand nodes at up to 300 sustained decisions a second on a full-flush NVMe drive, and for any homelab size on one core and 1 GB. The conditions: the checkpoint rule below replaces SQLite's automatic checkpoint; the decision table keeps one secondary index; the drive's write budget is planned for, about 100 KB of writes per decision (3.4 TB a day at 300 a second, which wears a consumer drive out in months); and the numbers are confirmed on Linux with three members before they are quoted as the cluster's. No-go, on what was measured, for 1,000 or more sustained decisions a second on a database of 200,000 objects or more with a consumer drive's full flush. That needs a drive whose durable sync is cheap, such as one with power-loss protection, which was emulated here and not measured.

## What this means for the ADRs

Sentences for [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)'s maintainers to place; this study did not edit the ADRs.

- "The store turns off SQLite's automatic checkpoint. A background connection runs a passive checkpoint each time 1 MiB of the log is uncopied and then syncs the database file. Once the log passes 16 MiB, the apply loop copies the remainder itself so its next transaction restarts the log; at 64 MiB it waits for the checkpoint."
- "The decision table carries one secondary index, on node. Each further index costs about 20 to 40 KB of drive writes a decision."
- "Identities are time-ordered: a 48-bit millisecond prefix and random bits. On the measured database this cut the pages each checkpoint writes for new objects by 30%; it did not change latency."
- "Decisions stay in the same file as the current state. A separate file made two transactions a batch and did not lower latency."
- "Pages stay at 4 KiB."
- "One member on a consumer NVMe drive with a durable full flush holds 50 ms p99 at 300 decisions a second on 3,000,000 objects, and at 1,000 a second only up to about 20,000 objects. A decision stores about 930 bytes and causes about 100 KB of drive writes."

## What could not be verified

- **macOS, not Linux.** The sync calls, the page cache and the drive's controller are the laptop's. Linux's `fdatasync` on a server drive, and its writeback, may stall differently. The full-flush rows are this consumer drive's numbers.
- **One machine.** Every number is from one laptop and one drive, with other light work running. Single 180-second runs at 1,000 a second and above varied by a factor of ten between repeats; only the repeated rows should be quoted.
- **The sync classes are emulated.** The barrier and plain-fsync rows change only what a sync costs. They are not durable on the laptop, and no server drive with power-loss protection was measured.
- **One member.** Three members were not run. What they add is reasoned, not measured.
- **Synthetic decisions.** Each decision is one instance update of about 1 KB on a uniform random row, with its history and `requests` rows. Real decisions vary in size and in which rows they touch, and creates write twice the bytes.
- **No real scheduler, readers or watchers.** Nothing read from the store during these runs except the checkpointer. Watches, lists and the scheduler's own queries would compete for the same drive and page cache.
- **Planned runs not done**, because the study was stopped: the third ten-minute run at 200,000 and 1,000,000 objects and 1,000 a second, all repeats at 3,000,000 objects beyond two, clean repeats of the cheaper sync costs, three members as three processes on 200,000 objects, and every repeat of the one-at-a-time ceilings.
- **Databases above 3,000,000 objects** were not seeded, so the node count is not measured past 15,000 nodes' worth of objects.

## How to rerun

On a Mac with Go and about 12 GB free:

```sh
# Build the harness: the spike's member, the cheap case's patch, then this study's patch.
D=experiments/.verify/store-sizing; mkdir -p $D
git archive HEAD experiments/store-spike | tar -x -C $D --strip-components=2
(cd $D/verify && patch -p0 < cheap/harness.patch && patch -p0 < sizing/sizing.patch &&
  cd storespike && go build -o ../bin/storespike-darwin .)

# Each run: name, seed size (homelab, 1k, 5k, 15k), rate a second (or b2 for one at a time), seconds.
export W=$PWD/$D/w BIN=$PWD/$D/verify/bin/storespike-darwin
cd experiments/store-spike/verify/sizing
. ./best.env && ./run.sh mine-5k-300 5k 300 600 --ckpt inc
python3 tab.py mine-5k-300
```

`run.sh` seeds on first use and keeps seeds in `$W/seed`; it copies the seed for each run and deletes the copy after. `p1a.sh` to `p3.sh` are the chains behind each table. `RAFT_SYNC=barrier|fsync SQLITE_FULLFSYNC=0` gives the cheaper sync rows.

## Part 4: the database on a RAM disk

The question: how much of the latency and the drive writes comes from the SQLite database file, and how much from the Raft log's own sync? The database and its write-ahead log were put on a 4 GiB RAM disk (`hdiutil attach -nomount ram://8388608`, APFS); the Raft log stayed on the internal drive with full flushes, as in the grid. Same binary and `best.env`. `run.sh` takes `DBDIR` for this and reads every block device's cumulative "Bytes (Write)" from `ioreg` before and after each run. The counters confirm where the writes went: the RAM disk took 6 to 39 GB per run, all the database's checkpoints and syncs; the database directory on the drive held only the Raft log. Every row is **one 180-second run** (`results/p4-*-ram.txt`); the on-drive figures are from the grid (single 180-second runs) with the ten-minute repeats in brackets.

| Objects, rate | p99 after 5 s, RAM disk | on the drive | p50 / max, RAM disk | Raft log sync p50 / p99, RAM disk (drive) | Process writes per decision, RAM disk run |
|---|---|---|---|---|---|
| 200,000, 300/s | **23.5** | 32.7 | 8.0 / 60 | 4.0 / 8.9 (4.1 / 9.8) | 117 KB |
| 200,000, 1,000/s | **24.2** | 41.2 (51, 58) | 7.7 / 48 | 4.0 / 10.0 (4.1 / 10.0) | 90 KB |
| 200,000, 2,000/s | **14.1** | 78.6 | 8.3 / 65 | 4.0 / 6.2 (4.2 / 11.7) | 80 KB |
| 1,000,000, 300/s | **24.5** | 30.4 (35, 37, 51) | 7.6 / 61 | 4.1 / 9.6 (4.1 / 9.2) | 135 KB |
| 1,000,000, 1,000/s | **17.0** | 63.4 (50, 92) | 7.4 / 47 | 4.1 / 7.7 (4.1 / 10.8) | 111 KB |
| 1,000,000, 2,000/s | **43.6** | 70.9 (71, 90, 632) | 8.0 / 1,362 | 4.1 / 8.7 (4.3 / 13.2) | 102 KB |

- **The case: the database file is the cost of the tail.** With the database in memory, 1,000 a second on 200,000 objects passes at 24 ms against 51 and 58 ms on the drive, and every row passes, 14 to 44 ms. The Raft log's own sync is unchanged by the move (p50 about 4 ms, p99 6 to 10 ms) and is not the limit at these rates. Keeping state in memory and only the log on the drive would fix the tail on this drive.
- **The 2,000-a-second row on 1,000,000 objects had one stall** of 1.36 s (the Raft log's sync max was 1.0 s in that run), so even the log alone on this drive is not free of stalls; one run cannot say how often.
- **Drive writes per decision could not be isolated cleanly.** The process counter counts writes to any device, so it still shows 80 to 135 KB, now landing on the RAM disk. The internal drive's own counter grew by 4.9 to 7.4 GB per run whatever the rate, because other work on the laptop wrote to the same drive throughout. Its growth with the rate, from 300 to 2,000 a second, is 2.5 KB a decision on 200,000 objects and 4.9 KB on 1,000,000. Inference: the Raft log alone costs a few KB of drive writes a decision (1.15 KB appended, plus a page and metadata on each of about 230 syncs a second), under the 10 KB line and against about 100 KB with the database on the drive.
- **Not run:** repeats of any row; the emulated slow-disk run (a slow shared disk's sync distribution), because the harness has no flag to inject a sync distribution and adding one is new code; a clean measure of the drive's bytes with nothing else writing.
