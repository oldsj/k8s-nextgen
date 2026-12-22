# Spike: three store members in Rust on openraft

Date: 2026-12-12. The first Rust store spike (`spike-rust-store.md`) built one store member on [`openraft`](https://crates.io/crates/openraft) and `rusqlite` and found that the Raft library, not the language, was the open question. This spike asks it. Does `openraft` hold as the store's Raft library with three members: replication, a leader killed, a member cut off, snapshots with log compaction, and a member brought current from a snapshot? If it holds, the language is settled for the store. If not, the choice is a fork of TiKV's `raft` crate or keeping the store in Go.

Everything ran on **a 4-vCPU amd64 virtual machine with 8 GiB under nested virtualisation, Ubuntu 24.04, kernel 6.8, three members on one virtual disk**. Each member ran in its own network namespace with its own data folder. Every figure is from one run unless it says otherwise. The Go figures quoted for comparison come from the Go store spike (`spike-store.md`) and were not rerun. Code: `experiments/rust-store/`, the output of each run in `experiments/rust-store/results/raft/`.

An AI coding agent wrote the code in one sitting, building on the first spike's member. "Easy" and "hard" below describe the library, not how long a person new to Rust would take.

## The finding that matters most

**`openraft` 0.10.2 holds.** Three members replicated over a real network and reached the same digest. Eleven leaders were killed with `kill -9` under load, in two runs. No acknowledged write was lost, none was applied twice, and writes stopped for 1.04 to 1.82 s each time (the Go store's line was 5 s, and it measured 1.62 s). A leader cut off by an nftables drop stopped acknowledging writes; the other two elected a leader and went on; after the heal the old leader's unacknowledged tail was replaced and the digests agreed. Snapshots made with `VACUUM INTO`, log compaction, a member down past the compaction point, a member started with an empty folder, and a member added and swapped in for a voter all worked under load. Writes never stopped for more than 225 ms while snapshots were made, sent or installed. Breaking the safety (the leader answers once its own log holds the entry) lost 1,087 acknowledged writes in one cut. **What counts against it is its defaults and its pace, not its correctness.** With pre-vote off, which is the default, a follower that comes back from a cut forces a new election: 507 to 650 ms with no writes, in each of the three runs that cut a follower without pre-vote. A cut-off leader keeps reporting itself as leader for the whole cut, and a write proposed just before the cut gets no answer until the heal. Fixes for follower catch-up and append timeouts were merged after 0.10.2 and are not released; 203 commits have landed since that release twelve days ago. No issue in its tracker names a lost or duplicated write in 0.10.

## Answers

| Question | Answer | Runs |
|---|---|---|
| Do three members replicate? | Yes. 18,305 acknowledged writes, all on each member at the index acknowledged, the three digests equal. | One 20 s run |
| A leader killed under load? | 11 kills in two runs: 0 acknowledged writes lost of 62,767, 0 applied twice, digests equal. A new leader after 1.07 to 1.82 s; the longest stop in acknowledgements 1.82 s. Go's reference: 1.62 s, nothing lost of 239,998. | 5 rounds; 6 rounds with snapshots every 5,000 entries |
| The leader cut off? | It stopped acknowledging. Writes in flight at the cut got no answer; new writes got an immediate 503 "no leader" once its lease ran out. The other two had a leader after 1.24 to 1.81 s. It reported itself leader until 121 to 203 ms after the heal, then its unacknowledged tail was replaced. 0 lost, digests equal. | 3 runs, and the break |
| A follower cut off? | Nothing lost. With pre-vote off (the default) its term climbed to 20 to 22, and at the heal the leader was deposed and re-elected: 507 to 650 ms with no writes. With pre-vote on: no term change and no stop. | 4 runs, one with pre-vote |
| Start time on about 300,000 entries | No snapshot: 329,364 entries read in 410 to 441 ms, serving after 429 to 463 ms. A snapshot every 50,000 entries: 52,784 kept, read in 116 to 155 ms. | Two starts each, one member |
| A member down past compaction | Current 1.0 s after its start, by one snapshot of 0.5 MB installed in 212 to 304 ms. | Two runs |
| A member with an empty folder | Current 1.5 to 3.1 s after its start, by one snapshot of 1 MB installed in 193 to 261 ms. | Two runs |
| Did writes stall for snapshots? | No. The longest stop in acknowledgements over 90 s with snapshots, sends, installs and a membership change: 225 ms, before any of them. | Two runs |
| A membership change under load | Member 4 added as a learner and current in 437 to 474 ms; voters replaced in 70 to 75 ms; no stop in writes; digests equal. | Two runs |
| Does the cut test catch a broken leader? | Yes. Answering from the leader's own log lost 1,087 acknowledged writes in one 8 s cut. The same test without the break lost none. | One run each |
| Throughput, three members, one sync per group | 915 commits/s at 32 clients, p50 30 ms, p99 96 ms, about 16 entries per sync. | One 20 s run, not tuned |
| What did `openraft` cost? | 542 lines net over the first spike's member (the network 193). Easy: the network and snapshot traits. Hard: defaults, a non-serde reply type, a cut-off leader's state. | |

## Setup

- The machine as above. Rust 1.100.1 from rustup, no apt package needed. The client is the first spike's Go client, cross-compiled. The first build at release 10, commit `96bea02`, is the base; no first-build code was used.
- **The network.** Each member runs in a namespace `rsN` with the address 10.77.0.N on a veth joined to a bridge in the root namespace, where the client runs. Raft messages are length-prefixed frames over TCP, one request at a time per connection, one connection per peer kept open and dropped on any error.
- **A cut** is an nftables table inside the member's namespace that drops every packet to and from the other members' addresses. Packets vanish; nothing is refused. The client can still reach the cut-off member, so what it answers can be seen.
- **The client** sends `put KEY VALUE` with a fresh key from 32 workers. It sends to the member it believes leads and follows a 421 "leader N" answer. On any other failure it tries the next member. A request that times out (3 s) or fails is written as outcome unknown, and that key is never sent again, so a key applied twice would be the store's doing. It records when each acknowledgement arrived and prints every gap over 200 ms.
- **The check** holds each member's database to the client's record: every acknowledged key present once, at the index it was acknowledged with, and no key applied twice. The digest is SHA-256 over the key-value table in key order.
- **Configuration.** Heartbeat 100 ms, election timeout 300 to 600 ms, so the leader lease (`election_timeout_max`) is 600 ms. Group sync: one `fsync` for every write waiting when the last one finished. Pre-vote off unless stated, as `openraft` defaults.
- **The Go log format.** Kept: segments, records, entries, hard states and the hash chain. Dropped where compaction and membership needed it: a membership other than one voter is JSON in an entry of type 1, the compaction mark is a file of this spike's own (`raft/purged.json`), the chain restarts at zero on a member whose log a snapshot replaced, and the snapshot files are the spike's own. So a compacted or multi-member log is not the Go layout.

## What was built

- **`src/net.rs`: the network.** `openraft`'s `RaftNetworkV2`: append entries, vote, pre-vote and a full snapshot, each a frame of a kind byte, a JSON header and raw bytes; the reply is JSON. The receiving side hands each frame to `Raft::append_entries`, `vote`, `pre_vote` or `install_full_snapshot`. A connect error is reported to `openraft` as unreachable, anything else as a network error. 193 lines.
- **`src/seg.rs`: segments.** A segment rolls at 8 MiB and starts with the newest hard state. A truncation removes the segments that start at or after the cut and opens a new one. Compaction writes the mark durably, then removes segments wholly behind it.
- **`src/store.rs`: the member.** The first spike's log store and SQLite state machine, with truncation and purge sent to the writer thread in order with appends. **Snapshots:** a second SQLite connection runs `VACUUM INTO` a new file, which applies go on beside; the snapshot's index is read from the copy's own `store_meta` row, so the copy and its index cannot disagree. **Install:** the received file is written and synced, its index checked against the metadata, the live WAL checkpointed and removed, the file renamed over `state.db`, the directory synced, and the database opened again.
- **`src/server.rs`: the HTTP side.** As in the first spike, with a 421 answer naming the leader, admin calls to add a learner, change the voters and ask for a snapshot, and `--break ack-local`.
- **`scripts/raft/`**: namespaces, start and kill, cut and heal, and one script per test.

## Results

### Replication

32 clients for 20 s: 18,305 acknowledged, each present once on all three members at its acknowledged index, the three digests equal. 32 requests were refused with a 421 before the client found the leader. 915 commits/s, p50 30 ms, p99 96 ms. Each member made about 1,151 log syncs, about 16 entries per sync. One untuned run: the virtual disk's sync cost was not measured, and one member with no sync filled at 21,000 commits/s.

### A leader killed

Every 5 s the script killed the leader with `kill -9` and started it again 2 s later.

| Run | Kills | Acknowledged | Lost | Applied twice | New leader after | Longest stop | Digests |
|---|---|---|---|---|---|---|---|
| Snapshots off | 5 | 30,389 | 0 | 0 | 1.07 to 1.82 s | 1.82 s | equal |
| A snapshot every 5,000, 500 kept | 6 | 32,378 | 0 | 0 | 1.08 to 1.78 s | 1.77 s | equal |

Of the writes whose outcome was unknown, 127 and 158 were applied: they were in flight at the kill and the new leader committed them. That is correct Raft; the client did not count them as acknowledged. Three restarted leaders had an unacknowledged tail replaced by the new leader (`truncating from index ...` in their logs). A killed member was serving again 47 to 71 ms after its start. Against Go: its spike measured a 1.62 s gap with nothing lost of 239,998; this one 1.04 to 1.82 s with nothing lost of 62,767. The gap is mostly the election timeout and is not tuned.

### A member cut off

The script cut the leader for 8 s, healed it, waited 3 s, then cut a follower for 8 s. A probe wrote to the cut-off leader every 0.5 s.

**The cut-off leader.** In the first run, the other two had a leader 1.81 s after the cut (1.24, 1.30 and 1.68 s in the other three). The cut-off leader reported `Leader` for the whole cut, and followed the new leader 121 to 203 ms after the heal. What it answered:

- A write in flight at the cut got no answer. The probe sent at the cut timed out at 3 s, and so did each client worker's request; the client's 3 s gap is its own timeout.
- From the next probe, 3.5 s after the cut, every write got 503 "no leader" in under 1 ms. That is `openraft`'s CheckQuorum lease: "a leader accepts a new proposal only while `now < last_quorum_acked + leader_lease`", after which "the proposal is rejected with an empty `ForwardToLeader`". The docs also say: "By default, lease expiry does not change the leader's committed vote or ServerState." That is why it kept saying `Leader`.
- In the break run, the probes 38 ms and 566 ms after the cut were accepted into its log, inside the lease. Its log reached 4,321 against a committed 3,263: about 1,000 entries taken in the 600 ms lease, none of which could commit.

After each heal the old leader's unacknowledged tail was replaced (`truncating from index 2885`, where its log ended at 2,915 and its commit at 2,882). Lost: 0 of 30,954, 32,278 and 30,866 acknowledged in the three runs without the break; digests equal each time.

**The cut-off follower.** Nothing was lost. With pre-vote off it campaigned alone: its term reached 20 to 22. At the heal the leader's term jumped to 21 to 23 and writes stopped for 593, 507 and 650 ms (the second is the break run), though the same member won again. With `enable_pre_vote: Some(true)` its term did not move (4 before and after), and writes did not stop. `openraft`'s docs say "`None` (the default) leaves the choice to Openraft, which currently treats it as disabled", and that "the leader-lease already rejects such a candidate's vote requests, so Pre-Vote is an optional refinement". Here the lease did not prevent the stop. How the higher term reached the leader was not traced (inference: in the follower's reply to the leader's first append after the heal).

**Reads.** The member serves no data reads, only `/status`. A read served from the cut-off leader's own database with no check would have been stale for the whole cut, because it kept reporting `Leader` (inference: no such read was built). `openraft` offers `ensure_linearizable()` and `get_read_linearizer()` with two policies: `ReadIndex` "confirms leadership with a fresh quorum acknowledgement before serving reads", which a cut-off leader cannot get, and `LeaseRead`, which skips the round trip and "assumes that clock drift between nodes is bounded". Not built.

### Snapshots and log compaction

**How the snapshot is taken.** `VACUUM INTO` on a second connection, while applies go on through the first. It took 84 to 201 ms for databases of 0.5 to 4.4 MB under load, and 267 ms for 19 MB. Each member makes its own snapshots on the same policy. The snapshot is sent whole in one frame; `openraft`'s `full_snapshot` hands it over as one value, and this spike did not need chunks at these sizes.

**Start time.** One member, filled with no sync so the fill was quick (21,000 commits/s), then stopped and started:

| | Entries in the log | Log read | Serving | After `kill -9` under load |
|---|---|---|---|---|
| Snapshots off | 329,364 | 410 to 441 ms | 429 to 463 ms | 383,573 entries, 494 ms read |
| A snapshot every 50,000, 1,000 kept | 52,784 | 116 to 155 ms | 157 to 202 ms | 100,375 entries, 164 ms read |

A start does not load a snapshot here. The SQLite database is the state, so a start opens it and reads the log kept after the compaction mark; it replays only entries past the applied index (47 after the kill). The kept log runs between about 1,000 and 51,000 entries, so a start with snapshots costs between nearly nothing and about 150 ms on this machine. The coordinator saw 13 s on 305,212 entries with the first spike's member on the laptop, and the first spike's note gives 3.2 s on 236,908. This member reads 329,364 in 0.4 s here. The difference was not traced: the machine differs, and the first spike's fallback that re-read the log from disk is gone (inference).

**A member brought current by a snapshot.** Three members, a snapshot every 10,000 entries with 500 kept, 32 clients for 90 s:

| | Run 1 | Run 2 |
|---|---|---|
| A follower killed at its entry, the leader compacted past it after | 4,359; 7.4 s | 5,250; 6.5 s |
| Restarted: current with the leader's last entry at its start | 1,039 ms | 1,005 ms |
| Snapshot installed | 0.5 MB in 304 ms | 0.5 MB in 212 ms |
| A follower's folder emptied, then started | current in 3,129 ms | current in 1,460 ms |
| Snapshot installed | 1.0 MB in 261 ms | 1.0 MB in 193 ms |
| Longest stop in acknowledgements over the 90 s | 225 ms (at 2.8 s, before any snapshot) | 182 ms |
| p99, max | 82 ms, 337 ms | 110 ms, 231 ms |
| Acknowledged, lost, applied twice | 84,165, 0, 0 | 78,729, 0, 0 |

In run 2 the three voters were then stopped and started again. The two whose logs a snapshot had replaced read back 9,141 to 9,143 entries above the mark, took 10 s more load, and the digests agreed on 88,907 acknowledged writes with none lost. Why an empty member took up to three times as long as a member that was behind was not traced; `openraft` issue [#2558](https://github.com/databendlabs/openraft/issues/2558) reports that "a reconnected follower waits three backoff intervals before its log catches up", fixed after 0.10.2 (inference that it applies).

### A membership change

Under the same load, member 4 started empty in its own namespace. `add_learner(4, blocking)` returned once it was current, after one snapshot: 437 and 474 ms. `change_membership(ReplaceAllVoters {1, 2, 4})` committed in 70 and 75 ms, and the removed voter was stopped. Writes did not stop. The digests of the three new voters agreed. Both runs; no other membership change was tried.

### The break

`--break ack-local`: the leader answers a write once its own log has synced the entry, without waiting for a second member. In the cut test, the client's workers were writing to the leader when it was cut, and it acknowledged everything it took in its 600 ms lease. After the heal, 1,087 acknowledged writes were missing on every member, and the check failed. The three digests still agreed: the members were consistent, the answers were false. The same test without the flag, after the break, lost none of 30,866.

### Lines, build and dependencies

| | |
|---|---|
| Member | 1,436 lines (store 881, server 276, network 193, main 86), up from 965 |
| Log format | 440 lines (seg 279, pb 161), up from 369 |
| Net Rust added | 542 lines; the first spike's in-memory trim and its read-from-disk fallback were removed |
| Scripts | 337 lines of bash; the Go client grew a cluster mode |
| Dependencies | unchanged, but for tokio's `io-util` feature |
| Release rebuild of the crate | 28 s on this machine, after a source change |

## openraft: what it cost, and its tracker

`openraft` 0.10.2, released 2026-11-30, features `serde` and `type-alias`, `leader_id_std`. The current trait documentation was read from the crate's source and its `network-v2-http` example before the network was written.

**Its tracker on 2026-12-12.** 22 open issues, none labelled as a bug. No open or closed issue found names a lost or duplicated write, or a broken commit rule, in 0.10. Those that bear on what was built:

- [#2706](https://github.com/databendlabs/openraft/issues/2706) (open, filed today): "with the default `stream_append()`, a lone write waits for the commit-only AppendEntries", about two round trips instead of one. This member uses the default. A latency cost, not a safety one.
- [#2608](https://github.com/databendlabs/openraft/issues/2608) (open): while a snapshot is in flight, `Inflight::Snapshot` "holds no log boundary against `PurgeLog`", so under heavy writes the leader can purge past it and send another snapshot, "snapshot thrashing". Liveness, and not seen at these sizes.
- [#2560](https://github.com/databendlabs/openraft/issues/2560) (closed): append entries time out at 3/4 of `heartbeat_interval`, "which a slow disk can exceed". The fix, `Config::append_entries_timeout` ([#2578](https://github.com/databendlabs/openraft/pull/2578)), was merged eight hours after the 0.10.2 tag. This member floors the timeout at 200 ms instead.
- [#2558](https://github.com/databendlabs/openraft/issues/2558) (closed): catch-up after a reconnect waits backoff intervals; its fix ([#2581](https://github.com/databendlabs/openraft/pull/2581)) was merged 13 hours after the tag.
- [#2559](https://github.com/databendlabs/openraft/issues/2559) and [#2670](https://github.com/databendlabs/openraft/issues/2670), the two bugs closed since 0.10.0: a transport's own `stream_append()` reopened with no backoff. This member uses the default.
- [#2311](https://github.com/databendlabs/openraft/issues/2311) (open): "Serde alone cannot guarantee rolling-upgrade compatibility", wire and storage compatibility between versions is not yet defined.

**The 0.x churn touched what was written.** `SnapshotMeta` lost its `snapshot_id` field in 0.10, and the compiler said so. Three names used were deprecated within 0.10: `Membership::learner_ids` (now `non_write_voter_ids`), `RaftMetrics::committed` (now `local_committed`, or `cluster_committed`), and `millis_since_quorum_ack`. main is 203 commits past 0.10.2 after twelve days.

## What was easy

- **The network.** Four methods to send, and on the receiving side one `Raft` method for each. The whole transport, framing included, is 193 lines. `full_snapshot` receives the snapshot as one value and the receiver hands it to `install_full_snapshot`, so there is no chunk protocol to write at these sizes.
- **Snapshots.** `openraft` asks for a builder, and runs the build away from the apply path; with SQLite, `VACUUM INTO` on a second connection is the whole builder. The policy (a snapshot every N entries, keep M behind it) and the purge are configuration, and the log store only has to delete what it is told.
- **Membership.** `add_learner` with `blocking` waits until the learner is current, by snapshot if needed. `change_membership` with `ReplaceAllVoters` did the joint change in one call. Both worked the first time.
- **The behaviour under faults** was right the first time in every run: no lost write, no write applied twice, tails replaced, digests equal.

## What was hard

- **Defaults that a store must change.** Pre-vote is off, and a healed follower then costs a re-election. A cut-off leader keeps reporting `Leader`, so a server cannot use the metrics to tell a client it is cut off; it learns only by trying. `client_write` has no timeout, so a write proposed just before a cut waits until the heal; the server needs its own. The append timeout is tied to the heartbeat, and its own setting is not released yet.
- **A reply type with no serde.** `AppendResult`, what `append_entries` returns, does not implement serde, so it cannot go on the wire as is. Its example defines its own reply type; this spike sent `StreamAppendError`, which converts back. Small, but not in the trait's documentation.
- **The install contract is strict and long.** `install_snapshot` "must durably publish the replacement state", keep `applied_state` and `get_current_snapshot` consistent, and is also called at start for state machines held in memory. SQLite on disk makes most of it simple, but replacing an open database file under WAL needed care: checkpoint, close, remove the WAL, rename, sync the directory, open.
- **Three script mistakes**, not `openraft`'s: the probe in the first cut run started before its flag file existed and sent nothing; a shell function named `cut` hid the coreutils `cut` in one script; and a bare `wait` in bash waited on the output tee and hung one run. Each was found from the output and fixed, and those runs were discarded. The discarded cut run lost nothing either.

## What could not be verified

- **A kill during a snapshot install.** If the member dies after replacing the database and before its snapshot files and log purge are written, the database's applied index is ahead of the log. This member then refuses to start, by its own check that the database has not applied past the log (inference from the code; not run).
- **A power cut.** No power was cut, as before. The kill tests show order, not durability across a power loss.
- **Data reads**: none served, so a stale read was not shown, only reasoned about.
- **Repeat runs.** Every figure is one run, two at most. The election gaps depend on randomised timeouts and would spread over more runs.
- **More than one machine.** All three members shared one virtual disk and four vCPUs, so a member's sync competed with the others'.
- **Not run, as the brief set out:** the real applier, more than four members, throughput tuning. Also not done: the first spike's kill loop and `nextgen log verify` against this code, a snapshot larger than 19 MB, a chunked snapshot, a membership change while a leader was killed, and a removed voter's own view of its removal.

## What this means for a rewrite

- **The Raft library is settled enough to build on.** `openraft` passed every behaviour asked of it with three members, and the one break tried was caught. The choice between a fork of TiKV's crate and keeping the store in Go does not arise for correctness reasons (inference from single runs on one machine; a model checker or a fault-injection suite is the stronger test, later).
- **Pin it, and set its defaults.** Pin an exact version, read the changes before each upgrade, and set pre-vote on, the append timeout, and a timeout around each client write. A rewrite should also carry its own test that a cut-off leader's writes do not return, as here, because the library's state does not show it.
- **Snapshots are cheap with SQLite.** `VACUUM INTO` on a second connection costs tenths of a second at these sizes and did not stall writes. A start then reads only the log behind the last compaction. The Go log format can be kept for entries, but a compacted, multi-member log needs format decisions of its own: the compaction mark, membership entries, and the chain after a snapshot.
- **The tests carry over.** The client that never retries a key, the check against each member's database, the digests, the namespace cuts, and the break all test from outside and would run against any implementation of the store.

## How to rerun

`experiments/rust-store/README.md` gives each command, under "Three members, on Linux". The machine was left as it was found: the build folder, the Rust toolchain, the namespaces, the bridge and every process were removed at the end.
