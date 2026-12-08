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

## Results

(Being written.)
