# The rewrite beside the first build, measured

Date: 2026-12-12. The first build is Go and will be rewritten. A branch starts that rewrite in Rust under `rewrite/`: a store ([its note](rewrite-store.md)) and a typed core on it ([its note](rewrite-core.md)). This note gives both builds the same work on one machine and reports what came out. It decides nothing.

**The machine:** one Linux virtual machine, 2 CPUs, 2 GiB, kernel 6.8, on a host that other work shared. Its disk took about 6 ms for a synced write (300 writes of 128 bytes, each synced: 1.65 s before the second run and 1.83 s after). **The runs:** `rewrite/scripts/measure.sh` twice, the first from clean and the second with warm build folders, then two short probes. Each figure is one run. No tuning on either side.

**What is compared.** "Go" is the first build's `nextgen server` as it stood at this branch's base. "Rust" is `ngd --store DIR`. One client drives both through the HTTP API: the conformance runner and a small harness (`rewrite/scripts/harness/`). The jobs are not equal, and that favours Rust in every row about size and memory: the Go process also runs its controllers, the node session registry, sign-in, secrets and the rest, and its binary is the whole first build. The Rust build is a store and a typed core with no node side and one controller's function that nothing invokes.

## The finding that matters most

**The figures that hold across both runs are the ones about the process, not about throughput.** The Rust server starts in a tenth of the time, after a kill and on an empty store. It holds a third of the memory after a write load. Its binary is a quarter of the size. One apply in sequence takes about one synced write on the Rust build and about two on the Go build.

**Throughput does not give a winner, and it found a defect in the Rust core.** The Go build's figures moved by a factor of two between the two runs, so this machine cannot rank the two. And the Rust core's apply slows as its store grows: about 185 applies a second on a small store at 1, 8 or 32 clients, and 98 at one client once the store held about 6,600 entries. The store alone does not slow. The cause was found by reading and then confirmed by a run, and the change is on the branch (see "A cause by reading" below). The table's figures were taken before it.

## The table

Run 1 is from clean. Run 2 is warm. Go, then Rust.

| Figure | Run 1 | Run 2 |
|---|---|---|
| Conformance cases passing, of 89 | 88, 88 | 88, 88 |
| One small apply, 200 in sequence, median | 15.9 ms, 6.9 ms | 11.4 ms, 7.2 ms |
| The same, 90th percentile | 35.2 ms, 9.8 ms | 16.4 ms, 11.8 ms |
| Applies a second, 1 client, 10 s | 45, 156 | 89, 190 |
| Applies a second, 8 clients, 10 s | 62, 151 | 138, 147 |
| Applies a second, 32 clients, 10 s | 84, 77 | 129, 91 |
| 99th percentile at 1 client | 106 ms, 14.5 ms | 18.1 ms, 11.4 ms |
| 99th percentile at 32 clients | 494 ms, 516 ms | 321 ms, 385 ms |
| One object read by name, 1,000 reads, median | 0.74 ms, 0.48 ms | 0.71 ms, 0.48 ms |
| A list of 1,000 objects, 20 lists, median | 44.5 ms, 30.7 ms | 43.4 ms, 29.0 ms |
| First good answer on an empty store | 752 ms, 91 ms | 664 ms, 98 ms |
| First good answer after `kill -9`, about 5,000 entries | 3,250 ms, 345 ms | 3,042 ms, 311 ms |
| Resident 1 s after start | 40.1 MiB, 12.2 MiB | 39.9 MiB, 12.1 MiB |
| Resident after the write load | 74.4 MiB, 25.5 MiB | 94.0 MiB, 26.5 MiB |
| Resident after the lists | 93.2 MiB, 103.6 MiB | 120.1 MiB, 85.5 MiB |
| Binary, as built and stripped | 49.5 and 35.8 MiB, 11.5 and 8.6 MiB | |
| Build from clean, dependencies already downloaded | 41.5 s, 74.0 s | |
| Lines of code for the same job | 27,854, 10,098 | |

Notes on the rows:

- **The case that fails on both** is case 86, written to an ADR line neither build meets ([the core's note](rewrite-core.md)).
- **The three load rows run in that order on one store**, each client with its own token and tenant. So the 32-client row is also the row on the largest store. See the next section.
- **Lines of code** count, for Go, the store, admission, authorization, kinds, the entry, revisions, identities, the API and the server's command; 22,705 without the files for what the Rust build has no part of (the store's own conformance tests, and the API's and admission's files for backups, logs, nodes, sign-in, volumes, what-if, routes and declared files). For Rust, the ten crates that do that job; the whole workspace is 12,268. The Go packages do more than the Rust crates do, so the ratio overstates the gain.
- **Build from clean** is with an empty build cache on each side. The warm figures were 32.2 s for Go, which links the whole first build, and 0.4 s for Rust with nothing changed.

## The Rust core slows as its store grows

Three observations, all on the merged tree.

1. **The store alone scales with clients.** `ngstore` with its load client, a fresh store for each run, 15 s each: 209, 399, 1,156 and 2,150 commits a second at 1, 8, 32 and 64 clients. One sync covers a group of entries, as built. The last run ended holding 32,318 entries.
2. **Through the core, client count does not matter and store size does.** One fresh `ngd`, the harness for 8 s at each step, in the order 32, 8, 1, 32, 1 clients: 187, 183, 182, 167 and 98 applies a second. One apply took a median of 5.1 ms at the third step and 9.9 ms at the last, on a store of about 6,600 entries.
3. **It was not there one day earlier.** A trial run of the same script, before the store's fix slice and before the contract's second round, was flat at 260 to 295 applies a second through the same sequence. That run was on the same class of machine and is not comparable in level, only in shape.

*Inference:* a read in the core's turn grows with the number of objects, entries, tenants or actors, and it came in with one of the last two merges: the second round's passes over a changeset and its agents, or a read that walks a longer write-ahead log now that checkpoints follow the first build's rules. Neither was tested. It is a defect, not a property of the language or of the design.

**A cause by reading, since confirmed by a run.** One apply makes about 25 calls to the store, each on an index; none scans. The second round adds nothing to this path. What grows is the write-ahead log: the core's admission turn keeps its read of the store open across the commit (`rewrite/crates/ng-admission/src/lib.rs`), SQLite cannot restart its log while a reader is open, and under load some turn's reader always is. Since the store's fix slice, the applier copies the log after every commit once it passes 16 MiB, and each copy syncs. That is one more sync an apply, about 6 ms on this disk, which fits 5.1 ms becoming 9.9 ms. The store's own load client holds no reader across a commit, so its log restarts and it does not slow. The trial was flat because the applier never copied then. So the slowing came from the store's fix meeting a habit the core has had since it first ran on disk, not from the second round. The change is to end the read before the commit; the store tests the read point when it applies, so nothing rests on holding it. The run that confirms it, on 13 December, on a second machine of the same size whose disk was faster: one fresh server, five steps of 8 s at 32, 8, 1, 32 and 1 clients against the same store, the log's size read each second. Without the change: 146, 83, 77, 77 and 78 applies a second, and the log grew every second, to 198 MiB after 40 s. With it: 268, 272, 259, 276 and 252, and the log stopped at 16.1 MiB. One run each. The change is on the branch, and every case in the default run passes on it on disk with a kill before every write, 88 of 88. The table above shows the Rust core before the change.

**A third run of `measure.sh`, after the change,** on that second machine, warm, with three store members' code merged. Its disk by then took 6.5 ms for a synced write (300 in 1.94 s), twice what the probe an hour earlier implies, so the host was busier and the figures below are not to be held against the probe's. Go, then Rust:

| Figure | Run 3 |
|---|---|
| Conformance cases passing, of 89 | 88, 88 |
| One small apply, 200 in sequence, median | 8.3 ms, 12.9 ms |
| Applies a second, 1 client, 10 s | 75, 104 |
| Applies a second, 8 clients, 10 s | 84, 106 |
| Applies a second, 32 clients, 10 s | 79, 91 |
| 5,000 applies at 8 clients, on the store the steps above left | 69 a second, 111 a second |
| One object read by name, 1,000 reads, median | 0.70 ms, 0.50 ms |
| A list of 1,000 objects, 20 lists, median | 46.6 ms, 31.6 ms |
| First good answer on an empty store | 507 ms, 110 ms |
| First good answer after `kill -9`, about 5,000 entries | 3,126 ms, 314 ms |
| Resident 1 s after start | 39.6 MiB, 12.1 MiB |
| Resident after the write load | 79.4 MiB, 24.0 MiB |
| Resident after the lists | 104.5 MiB, 109.6 MiB |
| Binary, as built and stripped | 49.5 and 35.8 MiB, 11.8 and 8.9 MiB |

What it adds: the Rust core no longer falls as its store grows (104, 106 and 91 a second across the three steps, then 111 a second over the next 5,000 applies, where run 1 fell from 156 to 77). The process figures repeat. The sequential apply went the other way from runs 1 and 2, Go ahead this time, which is the machine's noise again: throughput still gives no winner.

**Found by this run, and since changed:** `measure.sh` failed twice at a server's start with "address already in use" on a port nothing listened on. The scripts pick their ports from 47700 to 47999, inside the range Linux gives to outgoing connections, and a probe of a port with no listener can be handed that port as its own. That reading is not proved. The third start ran with those ports reserved on the machine (`net.ipv4.ip_local_reserved_ports`). The scripts now pick ports from 27700 to 27999, below that range, and each ran once so with nothing reserved. Run again for the Rust build alone on a quieter hour of the same machine, `measure.sh` gave 259, 274 and 282 applies a second at 1, 8 and 32 clients on a store that grew from 204 to 8,429 entries: flat, and two and a half times the third run's figures an hour before, which is the host's disk and nothing in the build.

**Both builds are flat in clients for the same reason.** Each holds one admission turn across the commit, so one sync carries one apply and more clients wait in line. At about 6 ms a sync that is a ceiling near 165 applies a second on this disk, which the Rust build meets on a small store. The store underneath could carry thirteen times that at 64 clients. Admission against proposals not yet applied is what would use it, and it is not built in either.

## Memory after large lists

After 20 lists of 1,000 objects, the Rust server held 103.6 and 85.5 MiB, against 25.5 and 26.5 MiB after the write load. The Go server held 93.2 and 120.1 MiB. So the one memory row where Rust does not lead is the one where a route builds a large answer. Whether the Rust route builds the whole answer in memory, or the allocator keeps what the lists used, was not examined.

## What these runs do not show

- **Rank in throughput.** The Go build's applies a second were 45, 62 and 84 in one run and 89, 138 and 129 in the next, on a quiet virtual machine whose host was not. A comparison needs a machine of its own and several runs.
- **Three members.** The plan's table asks for commits a second with three members on three machines. Three members now run on one machine ([the store's note](rewrite-store.md)); three machines are not built, and no figure was taken with three.
- **The Go store alone.** The plan asks for `ngstore` beside the first build's store member under the same load client. Only the Rust side was run.
- **Start at 100,000 entries.** The start row is at about 5,000. The store's own fault runs give the Rust store's start after a kill at about 132,000 entries: 1.8 s with snapshots, 19.4 s from the log alone ([the store's note](rewrite-store.md)). No Go figure stands beside it.
- **Idle memory over time, and anything under real workloads.** Neither build ran a node.
- **A person's build times.** A rebuild after one changed line was not timed on either side.

## Held against the build plan's direction: a proposal

The build plan says when a rewrite starts: "When several real services have been run and recovered through releases that needed a fresh store; when more than one machine has shown what the abstractions get wrong; when the interfaces that matter have survived change; and when a replacement can be checked without the Go build."

This branch started the rewrite's foundation before those conditions were met, on the author's word, beside the Go build and not in its place. What it shows about the last condition: 88 of 89 cases pass on both builds through the API alone, the first build one release later still passes the first 80 unchanged, and no case was changed to pass the rewrite. What it does not show: anything about a node, and anything about the first three conditions.

**Proposed text**, for the author to accept or not, added after the sentence quoted:

> A foundation for the rewrite was started early, in Rust, on a branch: a store with one member and a typed core, checked against the conformance cases and against one controller's function run beside the Go one. It does not replace the Go build and takes nothing from the conditions above. It is kept honest by one count: the cases the Go build's progress forces it to change. While that count stays near none, the foundation follows the contract. If it grows, the foundation stops at the contract until the Go build settles.

## What could not be verified

- Why the Go build's throughput halved in the first run. Nothing of this track's ran beside it; the host was shared.
- That the write-ahead log holds its bound under 64 clients: the store-alone run at 64 clients ended with a log of 69 MiB, above the 64 MiB at which the applier waits and copies. One reading, not followed up. The run above adds a second: with a reader held across every commit the log passed 198 MiB, so the 64 MiB wait does not hold the log against a reader that never lets go. Whether the 69 MiB had the same cause is not known.
