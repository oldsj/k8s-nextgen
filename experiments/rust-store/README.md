# rust-store: the store in Rust, one member and then three

Two time-boxed spikes. The first asked whether the store (a Raft log with SQLite under it, one member) can be built in Rust on maintained crates, carry the first build's log format over byte for byte, and survive `kill -9`, and what it costs and saves against the Go member: `docs/research/spike-rust-store.md`. The second asked whether `openraft` holds with three members: replication, a leader killed, a member cut off, snapshots with log compaction, a member brought current from a snapshot, and a membership change: `docs/research/spike-rust-raft.md`. This folder is the code and the commands to rerun each result. Nothing here is used by the first build.

## What is here

| Path | What it is |
|---|---|
| `src/pb.rs` | The three `raftpb` messages (Entry, HardState, ConfChange), encoded and decoded by hand with Go's field presence. |
| `src/seg.rs` | The first build's segment format 2: header, records, CRC-32C, the hash chain, the torn-tail rule, and `F_FULLFSYNC` on macOS. A writer that rolls segments at a size, truncates across segments, and compacts behind a mark in `raft/purged.json` (the mark is this spike's own, not the Go layout). |
| `src/golog.rs` | `rstore golog`: reads a store the Go build made, checks every record, and compares it with `nextgen log verify` and `nextgen log read`. |
| `src/store.rs` | The member: an `openraft` log store writing the Go format through a writer thread, a SQLite state machine (one transaction per batch with the applied index), snapshots made with `VACUUM INTO` and installed by replacing the database file, and the offline `rebuild`, `digest` and `check`. |
| `src/net.rs` | Raft messages between members: length-prefixed frames over TCP, a snapshot sent whole as raw bytes after a JSON header. |
| `src/server.rs` | `rstore run`: a member with kvmember's HTTP contract (POST `/propose`, GET `/status`). A member that does not lead answers 421 with the leader's id. `/admin/add-learner`, `/admin/change-membership`, `/admin/snapshot`. Without `--peers` it is one member on 127.0.0.1 with its address in `DIR/kvmember.addr`, as in the first spike. |
| `loadgen/` | A Go client for both members: C workers, fresh keys, each outcome written to an acks file, commits a second, p50 and p99. It keeps going across restarts. With `--addrs` it follows the leader of a cluster, never retries a key whose outcome is unknown, and prints every gap in acknowledgements over 200 ms. |
| `scripts/go-store.sh` | Makes a real store with the Go build (the 20 conformance cases), then saves `nextgen log verify` and `nextgen log read` of it. |
| `scripts/kill-loop.sh` | Kills `rstore run` with SIGKILL under 32 clients for N rounds, then checks the acks, a rebuild's digest against the live one, and `nextgen log verify` on the log Rust wrote. |
| `scripts/bench.sh` | One short run per row, Go kvmember beside `rstore`, at 1 and 64 clients, with resident memory. |
| `scripts/raft/lib.sh` | Second spike: network namespaces `rs1` to `rs4` on a bridge `rsbr0`, start and kill a member, read its status, cut a member off with an nftables drop inside its namespace, digests. |
| `scripts/raft/*.sh` | Second spike: `replicate.sh`, `leader-kill.sh`, `cut.sh`, `start-time.sh`, `catchup.sh`. Each says at its top what it does. |
| `results/raft/` | Second spike: the output of each run the note quotes. |

## Build

macOS. Go 1.26 and Rust 1.96 were used. Use one build folder outside the repository.

```sh
WORK=/path/to/scratch/rust-store-work        # test stores and binaries
export CARGO_TARGET_DIR=/path/to/scratch/rust-store-target CARGO_BUILD_JOBS=4
cd experiments/rust-store
cargo build --release && cp "$CARGO_TARGET_DIR/release/rstore" "$WORK/"
(cd loadgen && go build -o "$WORK/loadgen" .)
(cd ../first-build && go build -o "$WORK/nextgen" ./cmd/nextgen && go build -o "$WORK/kvmember" ./cmd/kvmember)
```

## Rerun each result

**The log format, Go to Rust.** Make a store with the Go build, then check it from Rust:

```sh
scripts/go-store.sh "$WORK/go"
"$WORK/rstore" golog --dir "$WORK/go/cp" --verify "$WORK/go/verify.txt" --read "$WORK/go/read.jsonl" --out "$WORK/go/entries.tsv"
```

It prints each check with its count, and ends with chain(last) compared with the line `nextgen log verify` printed.

**The log format, Rust to Go.** Every kill loop below ends by running `nextgen log verify` on the log `rstore` wrote.

**A member, by hand.**

```sh
"$WORK/rstore" run --dir "$WORK/m" --sync group &      # or --sync each
curl -s -X POST --data 'put a 1' "http://$(cat "$WORK/m/kvmember.addr")/propose"
kill %1
"$WORK/rstore" rebuild --dir "$WORK/m" --out "$WORK/m.rebuilt.db"
"$WORK/rstore" digest --db "$WORK/m/state.db"; "$WORK/rstore" digest --db "$WORK/m.rebuilt.db"
```

**The kill loop.** Run it from bash, not zsh: zsh does not split an unquoted variable, which once passed `--sync each` as one word. `rstore run` now refuses such a flag.

```sh
bash scripts/kill-loop.sh "$WORK" 20 --sync group      # expect KILL LOOP PASS
bash scripts/kill-loop.sh "$WORK" 10 --sync each       # expect KILL LOOP PASS
```

**The break.** Acknowledging before the entry is logged and applied:

```sh
bash scripts/kill-loop.sh "$WORK" 10 --sync group --break ack-early   # expect LOST lines and KILL LOOP FAIL
```

The restore is the same command without `--break`. `--sync none` (no disk sync) passes the loop, because `kill -9` leaves the page cache. That is a limit of a kill loop, not a pass for the member.

**Side by side with the Go member.**

```sh
bash scripts/bench.sh "$WORK" 5
```

**Build times.** In `experiments/rust-store`: `cargo clean`, then time `cargo build --release`. Change one line in `src/server.rs` and time it again, then do the same with `cargo check`. For Go, time `go build ./cmd/kvmember` in `experiments/first-build` with `GOCACHE` set to an empty folder. For one changed line, pass `-overlay` with a changed copy of `internal/store/member/member.go`, so that no file in the first build is edited.

## Three members, on Linux (the second spike)

One Linux machine with passwordless sudo, `nft` and `ip`. Rust from rustup; no apt package was needed beyond what Ubuntu 24.04 has. Build there, and cross-compile the client wherever Go is:

```sh
cargo build --release                                   # in a copy of experiments/rust-store on the Linux machine
(cd loadgen && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -o loadgen .)   # copy it to ~/rust-raft-spike/bin/loadgen
```

The scripts expect the binary at `~/rust-raft-spike/src/target/release/rstore` and the client at `~/rust-raft-spike/bin/loadgen` (or set `BIN` and `LG`). Each writes its output to `$D/out.txt`. They create the namespaces and the bridge and leave them; remove them with `bash -c 'source scripts/raft/lib.sh; net_down'`.

```sh
bash scripts/raft/replicate.sh                          # expect DIGESTS EQUAL and lost 0 on each member
bash scripts/raft/leader-kill.sh                        # 5 rounds of kill -9 on the leader
MEMBER_FLAGS="--snapshot-every 5000 --keep 500" ROUNDS=6 D=~/rust-raft-spike/data/kill-snap bash scripts/raft/leader-kill.sh
bash scripts/raft/cut.sh                                # leader cut 8 s, then a follower cut 8 s
MEMBER_FLAGS=--pre-vote D=~/rust-raft-spike/data/cut-prevote bash scripts/raft/cut.sh
bash scripts/raft/start-time.sh                         # one member, about 300,000 entries, snapshots off and on
bash scripts/raft/catchup.sh                            # down past compaction, empty folder, member 4 replaces one
```

**The break.** The leader answers once its own log holds the entry, without waiting for a second member:

```sh
MEMBER_FLAGS="--break ack-local" D=~/rust-raft-spike/data/cut-break bash scripts/raft/cut.sh   # expect LOST lines and CHECK FAILED
```

The restore is the same command without `MEMBER_FLAGS`.

## Limits

kvmember's test applier, no history segments, no data reads, no power cut, one machine for all members. Membership other than one voter is written as JSON in an entry of type 1, and the compaction mark and snapshot files are this spike's own, so a compacted or multi-member log is not the Go layout. The first spike's kill loop and `nextgen log verify` were not rerun against the second spike's code.
