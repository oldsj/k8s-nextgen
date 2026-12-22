# Spike: one store member in Rust, beside the Go one

Date: 2026-12-12. The prototype is written in Go and will be rewritten, and Rust is a candidate. The proxy spike (`spike-rust-proxy.md`) asked whether Rust can serve HTTP. This one asks about the store. Can one store member, a Raft log with SQLite under it, be built in Rust on maintained crates? Can it read and write the Go build's log format byte for byte, and survive `kill -9`? And what does it cost and save against the Go member?

Everything ran on **the laptop (Apple M2, 8 cores, 24 GB, macOS)**. Another long build run was using it at the same time, so every timing has neighbours. Every figure is from one run unless it says otherwise. Nothing was measured on Linux. Code: `experiments/rust-store/`.

An AI coding agent that knows both languages wrote the Rust member in one sitting. "Easy" and "hard" below describe the libraries and the language, not how long a person new to Rust would take.

## The finding that matters most

**The store is not a reason to stay with Go, and the Go log format carries over to Rust as it is.** A Rust reader decoded every record of a store made by the Go build. It recomputed every checksum, payload hash, chain link, protobuf encoding and canonical changeset diff, and each one equals what the Go build wrote. Going the other way, the Go build's own `nextgen log verify` accepts every log the Rust member wrote, up to 236,908 entries. A one-member store on `openraft` and `rusqlite` (1,334 lines) survived 20 rounds of `kill -9` under load. It lost no acknowledged write, applied none twice, and a rebuild from the log alone reached the same digest. Removing the safety (answering before the entry is logged and applied) lost 1,070 acknowledged writes in 10 kills. Against the Go member, the Rust one used about a third of the memory idle (6 MB against 18 MB) and half under load. It ran 40% more commits a second with 64 clients, a gap not traced to its cause. With one client it ran the same, because both wait on the disk's `F_FULLFSYNC`. **The case against is the crate, not the language.** `openraft` is maintained but still 0.x, its storage API changed in its last minor version, and it differs from etcd raft enough that carrying the Go log needs a shift of one at every index and term. The one Rust port of etcd raft's design (`raft`, from TiKV) has not been released since March 2023. Four defects of the kind a rewrite would meet turned up in two hours, three in the Rust member and one in the test script; all are fixed and listed below. A `kill -9` loop cannot show a missing disk sync at all.

## Answers

| Question | Answer | Runs |
|---|---|---|
| Can it be built on maintained crates? | Yes: `openraft` 0.10.2 for Raft and `rusqlite` 0.44.0 with C SQLite 3.55.0 compiled in. The segment format, the CRC, the hash chain and the protobuf were written by hand: 369 lines. | One build |
| Does the log format carry over? | Yes, both ways. Every record of a Go store decodes and re-encodes byte for byte, and chain(48) equals what `nextgen log verify` prints. `nextgen log verify` accepts every log Rust wrote. | One Go store; every Rust log made in the spike |
| Does it survive a kill? | Yes. 20 rounds in group mode and 10 in each other mode: 0 acknowledged writes lost, 0 applied twice, the live digest equal to a rebuild from the log. | One run per mode |
| Does the kill loop catch a broken member? | It catches an answer sent before the apply: 1,070 lost in 10 rounds. It cannot catch a missing sync: with no sync at all it passes, because `kill -9` leaves the page cache. | One run each |
| One client, one sync per entry | Go 231 commits/s, p50 4.0 ms. Rust 200 to 212, p50 4.5 to 5.0 ms. Both are bound by `F_FULLFSYNC` (4.7 ms median alone). No difference to read. | One 5 s run each |
| 64 clients, grouped | Go 5,004 commits/s, p50 12.2 ms, p99 30.9 ms. Rust 6,993, p50 8.2 ms, p99 24.2 ms. Rust's strict one sync per entry: 232. | One 5 s run each |
| Resident memory | Go 18 MB idle, 32 MB at 64 clients. Rust 6 MB idle, 15 MB at 64 clients. | One run |
| Binary | Rust 5.6 MB stripped. Go 21.1 MB as built, 14.2 MB stripped. | |
| Build | Rust (4 jobs): 34 s cold, 9 s release rebuild after one line, 0.23 s `cargo check` after one line. Go: 8 s cold, 0.56 s rebuild after one line. | One run each |
| Dependencies | 100 crates in the Rust member's tree. 12 modules outside the repository for the Go member. | |

## Setup

- The laptop: Apple M2, 8 cores, 24 GB, macOS. Go 1.26.5. Rust 1.96.1. The first build at release 10, commit `96bea02`.
- **The Go member** is `experiments/first-build/cmd/kvmember run`: the build's store member (`internal/store/member`, `internal/store/raftlog`) with a key-value applier, served on 127.0.0.1. It runs the etcd raft Ready loop and makes one `File.Sync` per Ready that must sync. On darwin, Go's `File.Sync` is `fcntl(F_FULLFSYNC)` (`internal/poll/fd_fsync_darwin.go`), and the member reports its log sync as `F_FULLFSYNC`. Its SQLite is `modernc.org/sqlite` v1.64.0, SQLite 3.54.1 translated from C to Go, with no cgo. Pragmas: WAL, `synchronous=NORMAL`, `fullfsync=1`, `checkpoint_fullfsync=1`, automatic checkpoints off, and a background goroutine that copies the WAL from 1 MiB and restarts it at 16 MiB. It writes a log snapshot every 10,000 entries.
- **The Rust member** is `rstore run`. Its log syncs call `fcntl(F_FULLFSYNC)` directly, so both sides make the same call. Its SQLite is C SQLite 3.55.0, bundled by `rusqlite`, with the same pragmas except one: it has no checkpointer of its own, so SQLite checkpoints inline on commit at 16 MiB (4,096 pages). It takes no snapshots.
- **The client** is `experiments/rust-store/loadgen`, in Go. It drives both members through kvmember's HTTP contract (POST `/propose` with `put KEY VALUE`, the address in `kvmember.addr`). Each of C workers keeps one request in flight with a fresh key and writes each outcome to a file: acknowledged at an index, or unknown because the request failed. The same client and the same 16-byte values were used on both sides.
- **Sync modes.** The Go member has one mode: one sync per Ready, which groups whatever entries are waiting. The Rust member has three. `group` makes one sync for every write waiting when the last sync ended, the same policy. `each` makes one sync per entry record, whatever the load. `none` makes no sync, and exists for the break. With one client, Go and both Rust modes all make one sync per entry, so "one sync per entry" is compared at one client.

## What was built

All of it is in `experiments/rust-store/`. Nothing in the first build was changed.

- **`src/pb.rs`, `src/seg.rs`: the Go log format.** Segment format 2: the 24-byte header, records of length, CRC-32C, type and body, and an entry body of the payload's SHA-256, the chain value and the protobuf `raftpb.Entry`. The torn-tail rule, and the rule that a later record at an index replaces every earlier one at or above it. A hand-written proto2 encoder keeps field presence as Go writes it: a normal entry carries no Type field, the leader's empty entry carries neither Type nor Data, and a hard state carries all three fields even when they are zero. 369 lines.
- **`src/golog.rs`: the check against the Go build.** It reads a store's segments, checks every checksum, payload hash and chain link from chain(0), re-encodes every protobuf, re-encodes every payload's JSON the way Go's `encoding/json` writes it, and recomputes every changeset's canonical diff (a port of `internal/entry/canonical.go`). It then compares chain(last) with `nextgen log verify` and every entry's index, term, type and payload with `nextgen log read`. 421 lines.
- **`src/store.rs`, `src/server.rs`: the member.** An `openraft` log store that loads the Go segments at open, cuts a torn tail, and hands each append to a writer thread. The thread writes the records and syncs as the mode says, and only then tells `openraft` the entries are durable. A vote is synced before it is answered; a commit index alone is not, as in etcd raft. A state machine on SQLite applies each batch `openraft` hands it in one `BEGIN IMMEDIATE` transaction, with a savepoint per entry and the applied index and term in the same transaction, and answers after `COMMIT`. A failed entry rolls back to its savepoint and is recorded in `store_failed_entries`. The member refuses to start if the database has applied past the log's end. The applier is kvmember's: `put`, `check`, and anything else fails. There are no peers and no snapshots. 965 lines with `main.rs`.
- **`scripts/kill-loop.sh`.** It starts a fresh member and 32 clients, kills the member with SIGKILL 0.1 to 1.9 s after each start, and starts it again. At the end it checks every acknowledged key: present once, at the index it was acknowledged with. It also compares the live database's digest with a rebuild from the log alone, and runs the Go build's `nextgen log verify` on the log Rust wrote.
- **`scripts/bench.sh`, `scripts/go-store.sh`, `loadgen/`.** The side-by-side runs, the Go store made by the conformance cases, and the client.

## Results

### The log format, Go to Rust and back

`scripts/go-store.sh` made a store with the Go build by running the 20 conformance cases against `nextgen server` (all passed). The store had one segment of 245,777 bytes: 48 entries and 49 hard states. `rstore golog` on it, one run:

- Checksums, payload hashes and the chain from chain(0): 48 of 48.
- Protobuf re-encoded byte for byte: 48 of 48 entries, 49 of 49 hard states.
- Payload JSON re-encoded the way Go writes it: 46 of 46 (two entries carry no payload).
- Changeset canonical diffs recomputed and hashed to the entry's diff: 45 of 45.
- chain(48) `70f72332…6d9098` equals the line `nextgen log verify` printed.
- Index, term, type and payload bytes equal to `nextgen log read`: 48 of 48.

The Go command that prints the chain is `nextgen log verify --dir D`, which prints chain(last). Each record also stores its own chain value, which the check compares at every index. `Store.Chain(i)` returns any one, but no command calls it.

Going the other way, `nextgen log verify` accepted every log the Rust member wrote in this spike: 7 entries in the first test, 3,642 after a restart, and each kill loop's log, the largest 236,908 entries in 30 MB.

One mapping made this work. `openraft` starts its log at index 0 and term 0 with the first membership, while etcd raft starts at index 1 and term 1 with a voter change. So every index and term crosses between `openraft` and the disk shifted by one. `openraft`'s membership at (0, 0) is written as Go's voter change at (1, 1), and its first blank entry at (1, 1) as Go's empty entry at (2, 2). With the `leader_id_std` setting, a committed leader in `openraft` is a term alone, as in etcd raft. With its default setting it is a term and a node, which a Go hard state cannot hold.

### The kill loop and the break

32 clients throughout. Each row is one run. "Unknown" means the request failed because the member was killed. Such a write may or may not be applied, and the check counts both.

| Mode | Rounds | Acknowledged | Lost | Applied twice | Unknown (of them applied) | Live digest = rebuild | Go verify | Result |
|---|---|---|---|---|---|---|---|---|
| group | 20 | 103,184 | 0 | 0 | 2,976 (338) | yes | ok, 103,544 entries | pass |
| group, with the checkpoint fix | 10 | 79,704 | 0 | 0 | 832 (173) | yes | ok | pass |
| each | 10 | 5,442 | 0 | 0 | 480 (11) | yes | ok | pass |
| none (no sync) | 10 | 175,360 | 0 | 0 | 11,328 (141) | yes | ok | **pass** |
| ack-early (the break) | 10 | 237,966 | **1,070** | 0 | 13,120 (0) | yes | ok | **fail** |

The break answers each request as soon as it arrives, before the entry is in the log or applied. The loop caught it, and only through the client's record: the log and the database agree with each other, and the Go verifier passes the log. The restore is the same binary without `--break`, and the group rows above are the restored member.

Turning the sync off was not caught, and could not be. `kill -9` ends the process, but what it wrote stays in the kernel's page cache and reaches the disk later. Only a power cut or a kernel crash loses unsynced writes. So a kill loop shows that the order of write, apply and answer is right, not that the sync is there. To show the sync, a test has to cut the power or simulate it, for example with a file system that drops unsynced writes. That was not built.

No run cut a torn tail. Each append reaches the file in one `write` call, and no kill landed inside one, so the torn-tail path ran only on the Go store, which had none either.

### Throughput and latency

`scripts/bench.sh`, one 5 s run per row after a 1 s warm-up, a fresh store each time, the same client.

| Member | Clients | Commits/s | p50 | p99 | Resident memory, idle / under load |
|---|---|---|---|---|---|
| Go kvmember | 1 | 231 | 4.0 ms | 8.8 ms | 18.0 / 23.6 MB |
| Rust group | 1 | 200 | 5.0 ms | 7.8 ms | 6.3 / 7.4 MB |
| Rust each | 1 | 212 | 4.5 ms | 8.3 ms | 6.3 / 7.3 MB |
| Go kvmember | 64 | 5,004 | 12.2 ms | 30.9 ms | 18.3 / 32.4 MB |
| Rust group | 64 | 6,993 | 8.2 ms | 24.2 ms | 6.3 / 15.4 MB |
| Rust each | 64 | 232 | 270 ms | 318 ms | 6.3 / 9.7 MB |

The disk alone: 300 appends of 128 bytes, each followed by `F_FULLFSYNC`, had a median of 4.7 ms and a 99th percentile of 11.9 ms. Each followed by `fsync`, 0.027 ms, because on macOS `fsync` does not flush the drive's cache. The Rust member with no sync and one client ran 9,215 commits/s with a median of 93 µs. That is the cost of the software path: HTTP, `openraft`, SQLite and the answer.

Looking for a mistuned baseline before reading a language into these:

- **One client.** Both members make one `F_FULLFSYNC` per entry, and that call takes most of each request. The 13% gap between 231 and 200 is inside the call's own spread, from one run each on a shared laptop. There is nothing to read here.
- **64 clients.** Rust ran 40% more. Four differences favour it, and none of them is the language. (1) Its SQLite is C. Go's is C translated to Go, which is a library choice; a Go member on cgo SQLite was not measured. (2) It checkpoints inline only at 16 MiB. Go copies in the background from 1 MiB and syncs the database file after each step, which is more `F_FULLFSYNC` calls competing with the log's (inference: the Go member's sync count was not recorded). (3) It takes no log snapshots, where Go took two in this run. (4) The number of entries per sync was not recorded on either side, so it is not known whether the gap comes from the size of the groups or from the cost of each entry. **The 40% is a lead, not a finding.**
- **Three mistunings were found on the Rust side and fixed before these runs.** Group mode synced twice per entry: once for the entry, and once for a record that only moved the commit index. It now syncs as etcd raft's `MustSync` does. The WAL grew without limit to 718 MB with no checkpointer, and a start after a kill then took seconds; that was fixed with the inline checkpoint. And the first three kill loops in other modes ran in group mode without anyone knowing. The test loop ran under zsh, which does not split an unquoted `$m`, so `--sync each` arrived as one word and the member used its default. The member now refuses a flag it does not know, and those runs were discarded.

### Memory

Idle, Rust's resident memory was 6.3 MB and Go's 18 MB. Under 64 clients, 15 MB against 32 MB. Go's figure includes its runtime and the garbage collector's headroom at the default `GOGC=100`. It also holds etcd raft's in-memory log, compacted every 10,000 entries. The Rust member keeps 10,000 to 20,000 entries in a cache and reads older ones back from the disk. That the gap is mostly the runtime is inference: neither heap was profiled.

### Binary, lines, dependencies and build

| | Rust member | Go member |
|---|---|---|
| Binary | 5.6 MB (`opt-level 3`, stripped) | 21.1 MB as built, 14.2 MB with `-ldflags "-s -w"` |
| Lines | 1,334 for the member (pb 161, seg 208, store 744, server 158, main 63); 421 for the format check | 4,378 for `internal/store/member`, `raftlog`, `internal/sqlite` and `cmd/kvmember`, without tests |
| Dependencies | 100 crates in the normal tree, 107 with build crates | 12 modules outside the repository |
| Cold build | 34.0 s, release, 4 jobs | 8.8 s at the default 8 jobs, 7.7 s at `-p 4` (an empty `GOCACHE`, the standard library included) |
| Rebuild after one changed line | 9.0 s, release (two runs: 9.0 and 8.97) | 0.56 s (a line in `member.go`, through `-overlay`, so no file was edited) |
| Check after one changed line | 0.23 s, `cargo check`, incremental; 14.2 s cold | 2.3 s, `go vet` |
| Build folder | 400 MB (release and check) | 186 MB of build cache |

The line counts do not compare like for like. The Go member has log snapshots, compaction and history segments, a background checkpointer, subscriptions, several members, crash points and the evidence checks of a real store. The spike has none of them. Each crate is small, but 100 of them is 100 sources to follow for releases and advisories, against Go's 12 modules on top of a standard library.

## The crates: a survey

Facts are from crates.io and the projects' repositories on 2026-12-12: the newest stable version and its date, its licence, and the count of crates on crates.io that depend on it.

| Job | Go build today | Rust crate | Facts | Tried or read | What it lacks against the Go build's use |
|---|---|---|---|---|---|
| Raft | `go.etcd.io/raft/v3` v3.7.0 | [`openraft`](https://crates.io/crates/openraft) 0.10.2 | MIT OR Apache-2.0. Released 2026-11-30, 80 releases since 2022-01-03, 120 dependents, about 1.26 million downloads in the last 90 days. A commit on 2026-12-12. 22 open issues. Still 0.x. | **Tried: the member is built on it.** | Its log starts at index 0 and term 0 and etcd's at 1 and 1, so every boundary shifts by one, and its first membership is an entry etcd does not have. It has its own membership type, so an etcd `ConfChangeV2` (joint consensus) is refused here; only adding one voter is mapped. There is no Ready loop: storage is called through async traits, and grouping syncs is the log store's job (a writer thread here). 0.10's upgrade notes list breaking changes to the storage and apply traits: apply now answers through a responder per entry, and the log store no longer extends the reader. Its storage example syncs on append and on a vote, not on a commit index or a truncation, which matches the Go member. |
| Raft | as above | [`raft`](https://crates.io/crates/raft) 0.7.0 (TiKV's `raft-rs`) | Apache-2.0. Released 2023-03-07, with no release since. 21 dependents. The repository is alive: a commit on 2026-12-08 ("Upgrade the Prost codec to 0.14"), 88 open issues. | Read, not tried. | Nothing in design: it is a port of etcd raft, with a `RawNode`, a Ready loop and the same message types (`raft-proto` 0.7.0), so the Go log would map with no shift (inference from its documentation, not checked). The released version is almost four years behind its own main branch. Using that branch means a git dependency on a crate whose owner does not release it. |
| Raft and SQLite together | none | [`hiqlite`](https://crates.io/crates/hiqlite) 0.17.0 | Apache-2.0. Released 2026-11-30, 38 releases since 2024-07, 3 dependents. | Read, not tried. | It is prior art that `openraft` with SQLite works as a product. It has its own log format and API, so it is not a base for the Go log format. |
| Raft log storage | `internal/store/raftlog` | [`raft-engine`](https://crates.io/crates/raft-engine) 0.4.2 | Apache-2.0. Released 2024-04-26, 5 dependents. | Read, not tried. | TiKV's log engine, with its own format. The Go format would be lost. |
| Others | | `async-raft` 0.6.1 (2021), `little_raft` 0.2.0 (2022), `riteraft` 0.1.0 (2023), `omnipaxos` 0.2.4 (2026-10) | `async-raft` is abandoned and `openraft` is its fork. `little_raft` and `riteraft` have 0 dependents. `omnipaxos` is Paxos, not Raft. | Read. | Not candidates. |
| SQLite | `modernc.org/sqlite` v1.64.0 (SQLite 3.54.1 in Go, no cgo) | [`rusqlite`](https://crates.io/crates/rusqlite) 0.44.0, feature `bundled` | MIT. Released 2026-12-10, 90 releases since 2014, 6,867 dependents. Bundles C SQLite 3.55.0 through `libsqlite3-sys` 0.41.0. | **Tried.** Every pragma the Go build sets is accepted, and savepoints and `BEGIN IMMEDIATE` work as in Go. | Nothing for this job. A `Connection` is `Send` but not `Sync`, and `openraft`'s state machine must be `Sync`, so it sits behind a mutex that nothing contends. Building in the C library adds C to the build, where Go's driver adds none. |
| Protobuf | `google.golang.org/protobuf` | [`prost`](https://crates.io/crates/prost) 0.14.6 | Apache-2.0. Released 2026-11-12, 5,676 dependents. | Not used. | Three messages were written by hand in 161 lines instead, to control field presence exactly. Whether `prost`'s proto2 output keeps Go's presence byte for byte was not checked. |

**The choice is `openraft`.** It is the only Rust Raft crate released this year, it is widely used, and `hiqlite` shows it running over SQLite. What counts against it is real. It is 0.x, and its last minor version broke the storage traits. A rewrite pinned to it will pay for each upgrade. Its model is not etcd's either, so carrying the Go log needs the shift of one and a mapping of memberships, done here for one voter only. `raft-rs` would map more directly, but it is not released.

## What was easy

- **The log format.** Records, CRC-32C, the chain and the torn-tail rule took about 200 lines with `sha2` and `crc32c`, and matched on the first comparison.
- **Making the database agree with the log.** `rusqlite` exposes SQLite as it is: one immediate transaction, a savepoint per entry, and the applied index in the same transaction, as in Go. The pragmas carried over unchanged.
- **One member on `openraft`.** No network was needed: a stub that answers "unreachable", and `initialize` with one voter. It elected itself and served writes once the storage traits compiled.

## What was hard

- **`openraft`'s types.** The configuration is a type built by a macro, and every storage method is generic over it. The type aliases sit behind a feature (`type-alias`) that is off by default. The application data must implement `Display`, so a `Vec<u8>` needs a wrapper. `Raft<C>` has a second parameter for the state machine, defaulting to `()`, and the error only says that `()` is not a state machine. Each was a short fix once found, and none was in the getting-started text read for this spike.
- **What `openraft` reads, and when.** The log store first dropped old entries from memory without telling `openraft`. At 2 of 21 starts it then read an entry that was gone and stopped with "log entry not found". The fix reads entries below the cache back from the disk. Which call needed the old entry was not found: the binary has no symbols and the time ran out. A Go programmer on etcd raft meets the same question through `Storage.Entries`, but etcd's MemoryStorage makes the contract visible.
- **Starting a large log.** With no snapshots, a start reads and checks the whole log. A clean start on 236,908 entries took 3.2 s. The slowest start after a kill in the no-sync loop took 8.0 s at about 175,000 entries, against 161 ms at 80,000 in group mode. The cause was not measured. The disk fallback above may make it worse than linear (inference). A member with snapshots, as the Go one has, would not read the whole log.
- **Async and blocking together.** The log's syncs and SQLite are blocking calls inside an async runtime. Here they run on a thread of their own and through `block_in_place`. It worked, but it is a choice made in every storage method, where Go needs none.

## What could not be verified

- **A missing sync.** No power was cut and no file system that drops unsynced writes was used, so the spike shows the order of write, apply and answer, not durability across a power loss. This holds for both members.
- **The cause of Rust's 40% at 64 clients**: entries per sync were not recorded, and no Go member on cgo SQLite was measured.
- **Which `openraft` call read below the cache**, and why the slowest start was 8 s.
- **Repeat runs.** Every timing is one run on a laptop shared with another build.
- **Not run, as the brief set out:** the real applier with typed tables, more than one member, snapshots and log compaction (the Rust member writes only live segments and takes no snapshots), and any figure on Linux. Also not done: the log's history segments, a segment roll, a torn tail made by a kill, and `prost` in place of the hand-written protobuf.

## What this means for a rewrite

- **The log format can be kept.** It is specified well enough by the Go code that a second implementation matched it byte for byte without changing it. A rewrite can read a store the prototype wrote and write one the prototype can verify, so a store can be carried across the rewrite (inference: tried for a key-value applier and conformance-case changesets, not for every entry the build writes).
- **The Raft library is the decision, not the language.** `openraft` works, but a rewrite on it inherits a 0.x API, a different index base and its own membership model. If the rewrite wants etcd raft's semantics, the choice is a fork of `raft-rs`, or keeping that part in Go. That choice deserves its own spike, with three members and snapshots.
- **The tests carry over, and one of them needs more.** The kill loop, the digest of a rebuild from the log, and `nextgen log verify` worked on both members unchanged. But a kill loop cannot see a missing sync. Durability across a power cut needs a test of its own in either language.
- **Memory and binary size are where Rust saves today**: a third of the memory idle, half under load, and a quarter of the binary as built. Throughput is not settled: equal at one client, and a 40% lead at 64 that may belong to the SQLite library.
- **Build time is where Rust costs**: 34 s against 8 s cold, and 9 s against 0.6 s to rebuild after one line, with 100 crates against 12 modules. An incremental check (0.23 s) keeps editing fast.

## How to rerun

`experiments/rust-store/README.md` gives each command. The test stores were deleted at the end.
