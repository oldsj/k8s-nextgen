# Store sizing: the largest cluster and the smallest machine, as far as the store decides them

Status: in progress. Results are added as each run finishes.

## The questions

1. Which changes keep SQLite's checkpoints from stalling the apply loop on a large database: the shape of the checkpoint, the identity format, the secondary indexes, a separate file for decisions, the page size and the apply batch?
2. With the best of them, what commit p99 does one store member reach across database sizes and decision rates, and at three sync costs?
3. From that: the largest node count one cluster's store can carry, and the smallest machine for a homelab cluster of 5, 20 and 100 nodes.

## The setup

- **The machine is the laptop of the cheap case** ([spike-store.md](spike-store.md), "The cheap case"): Apple M2 (8 cores), 24 GB, the internal NVMe drive, APFS, macOS 27.2, on mains power. All runs were native darwin/arm64 builds with Go 1.26.5 and the pure-Go driver (`modernc.org/sqlite` v1.64.0). The laptop ran other light work throughout; each run's load average at start and end is in its `results/*.txt`. No cluster and no virtual machine was used.
- **The harness** is the cheap case's: the investigator's instrumented copy of the spike's member (`verify/storespike`) with `verify/cheap/harness.patch`, plus this study's `verify/sizing/sizing.patch`. One member, one Raft log, open-loop decisions on a 1 ms ticker, latency from each decision's intended send time to its apply on the member. The Raft loop uses etcd's ordering (`--sendfirst --applyfirst`). Every decision upserts one instance row (about 1 KB, with 700 bytes of copied facts), appends one history row and one `requests` row, and the apply loop writes whatever has queued as one transaction.
- **Every sync is a full cache flush unless a row says otherwise.** The Raft log syncs with `F_FULLFSYNC` (what Go's `File.Sync` does on macOS), and SQLite runs with `PRAGMA fullfsync` and `checkpoint_fullfsync` on, so its checkpoints flush too. `synchronous=NORMAL`, WAL mode, a 1 GiB writer page cache, `GOMAXPROCS=4`.
- **Seeds.** The spike's two envelope seeds and two new ones made by the same generator, each with 30 instances and 2 workloads per node and filler objects up to the envelope's object count:

  | Seed | Nodes | Instances (the decision table) | Objects | File |
  |---|---|---|---|---|
  | `homelab` | 100 | 3,000 | 20,000 | 18 MB |
  | `1k` | 1,000 | 30,000 | 200,000 | 181 MB |
  | `5k` | 5,000 | 150,000 | 1,000,000 | 907 MB |
  | `15k` | 15,000 | 450,000 | 3,000,000 | see Part 2 |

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
- **It costs drive writes.** With the sync, each decision cost 143 to 179 KB of process writes, against 92 to 129 KB without it: pages that several checkpoints rewrite are now written each time instead of once from the cache. At 300 a second that is about 54 MB/s, or 4.6 TB a day (below, under "What this costs a consumer drive").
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
