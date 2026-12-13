# The rewrite's store: one member, built, checked and fixed

Date: 2026-12-12. A branch holds the start of the first build's rewrite, in Rust under `rewrite/`. This note covers its store: one member on `openraft` 0.10.2 and C SQLite bundled by `rusqlite` 0.44.0, with a segmented log of its own. It was built in slices S1 to S3, checked once independently, and fixed in slice S3b (`rewrite/PLAN.md`, "Track S"). Three members on one machine, slice S4, came a day later and have a section of their own, "Three members, on one machine". The note holds it against [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md). It decides nothing.

Runs were on Linux virtual machines: 2 CPUs and 2 GiB for the merge's runs of S3 and S3b, 4 cores for the builder's S3 runs. The S1 and S2 commits name no machine. Each figure is one run, from a commit message on the branch, the plan or the code. Nothing was run for this note. The comparison with the first build is in [the measurements](rewrite-measured.md), and the typed core that runs on this store in [its own note](rewrite-core.md).

Three parties are kept apart: **the builder** of a slice; **the merge**, the same script run again on the merged tree before the commit, by someone other than the builder; and **the independent check**, one pass at commit `52c8a36` by a verifier who did not build the store, with fourteen scripts in `rewrite/verify/store/`.

## The finding that matters most

**No run lost an acknowledged write to a process kill alone. Damage got through until the independent check.** The check moved the last segment away after `kill -9`, before any snapshot: the member served, and 1,816 acknowledged writes were gone. So much rested on one segment because the checkpointer had never copied a frame. The state database's main file stayed at 4,096 bytes beside a write-ahead log of 296 MB at 6,918 entries. Every kill then deleted that log, so no kill run could see it. Both are fixed, each shown by the verifier's own script, by the builder and again at the merge. No commit records an independent pass on the fixed store, and no power cut has been run.

## What is built

The crates are `ng-seglog`, `ng-sqlstate`, `ng-member` and `ng-storebin` under `rewrite/crates/`.

- **The log, format 1.** Segments roll at 8 MiB. Each starts with a base record, so any suffix of segments verifies without the ones before. A group of records has one CRC-32C. An entry carries its payload's SHA-256 and a chain hash.
- **Group sync.** One group is one `write` and one `fdatasync`, and no write starts before the last sync returned, so only the last group can be torn, and a start cuts it.
- **The applier.** One transaction for the entries handed over, a savepoint for each, the applied index in it, the answer after the commit. The verdicts in order: a stored request ID with the same content (`Replayed`) or other content (`FailedRequest`); a stale read point (`FailedStale`); then the row checks. Any other error halts the member.
- **Snapshots and the cut.** `VACUUM INTO` off the applier every 10,000 entries, synced and renamed, with its size and SHA-256 beside it. Two are kept. The cut syncs a floor record, then the head, then moves segments to `log/history/`, capped at 1 GiB.
- **The start.** The database is trusted only under a matching clean-stop marker. After any other stop it is rebuilt from the newest snapshot that passes its test, plus the log; one that fails is set aside and the older used. The log must reach five marks: the marker's applied index, the applied index in the database's main file read without its write-ahead log, the log's own commit record, the newest tested snapshot's index, and the head, a file (`log/head`) that names the first and last segment the folder must hold. Everything that can refuse runs before the first write, and a refusal exits 3. A later failure exits 1 when the applier halted and 4 otherwise, and lists what the start changed.
- **Checkpoints.** SQLite's automatic checkpoint is off. A thread on its own connection copies at each MiB and at least once a second. Past 16 MiB of write-ahead log with at most 1 MiB left, the applier copies the rest so its next write restarts the log; past 64 MiB it waits for the thread.

## What was shown

"Digests equal": the live digest equals a rebuild from the log alone.

| Claim, fault | Script | Figures | Run by | The break, and who showed it |
|---|---|---|---|---|
| The answer follows the apply: `kill -9`, 32 clients | `rewrite/scripts/fault-one.sh kill` | Builder, 20 rounds, twice: 67,073 and 67,486 acknowledged, 0 lost, 0 twice, digests equal. Merge, 8 rounds: 27,038, 0 lost, digests equal | Builder; merge | `break-ack-early`: 6,049 lost. Builder |
| The start rules: a byte flipped mid-log, a torn tail, the last segment moved after a clean stop, old pages under a later meta page | `fault-one.sh damage` | Refused; cut; refused; rebuilt, digest equal. 39,740 acknowledged, 18 kills, 0 lost | Builder and merge; one set of figures for both | The marker test removed: old pages served. Builder; at the merge the script fails on that build, the digest differing |
| Snapshots and the cut: kills at five pause points, a damaged newest snapshot | `fault-one.sh snapshot` | 24 rounds, 33 kills, 191,697 acknowledged, 0 lost, 0 twice, digests equal | Builder and merge; one set of figures for both | `break-snapshot-sum`: the damaged snapshot is served. Builder and merge |
| A full disk under the database or the log loses nothing acknowledged | `t1-fulldisk.sh`, `t1b-logfull.sh` | A halt; no counts given | Independent check | |
| One request ID, sent five times across kills, a snapshot and a fall back | `t3-twice.sh` | Applied once | Independent check | |
| Both snapshots damaged, another store's files, swapped snapshots; a forged entry of a higher release | `t2-stale.sh`, `t7-halt.sh` | Refused or set aside, folder unchanged; stays halted | Independent check | |
| After the fixes: `kill -9`, 16 clients | `fault-one.sh kill`, then `snapshot` | 6 rounds: 18,252 acknowledged. 34 rounds, 44 kills: 131,980. Each 0 lost, 0 twice, digests equal | Merge | `break-checkpointer-read`: the log reaches 64.7 MiB and the script fails. Builder; at the merge the script fails on that build |
| The core's 80 cases, a kill before every write | `rewrite/scripts/conformance.sh` | 80 of 80 after S3 and after S3b; 88 of 88 once the contract grew | Merge | |

## Three members, on one machine

Slice S4, added on 13 December after the rest of this note. Three members of one store, each in its own network namespace on one virtual machine (2 CPUs, 2 GiB), one disk under all three. It is not three machines: a member's sync shares the disk with the others', and nothing here cut a machine's power. No independent check has looked at it.

**Built:** a transport between members over TCP that names the store in every message; a store made with its voters named; a learner added and the voters replaced; a snapshot sent by the leader and installed in three steps (the file written, synced and tested; the log's floor; every table replaced in one transaction); a read that answers only once the member has confirmed it leads; the 421 answer naming the leader. The rules are in `rewrite/PLAN.md`, "The store's rules with three members".

**Shown,** by `rewrite/scripts/fault-three.sh`, 16 clients spread over the members, a write with no definite answer sent to the next member under the same request ID. The builder ran it, and the merge ran it again on the merged tree: 17 rounds, 14 kills, 28,659 acknowledged, 0 lost, 0 applied twice, every voter's digest equal at the same index (the builder's run: 33,954 acknowledged, the same result).

| Step | What it showed, at the merge |
|---|---|
| The leader killed five times | Another member led each time; nothing acknowledged was lost |
| A member that started while another led comes to lead | No stamp went back; no member halted |
| The leader cut off from the other two | Another led; the cut leader's read through the check answered 421; at the heal it followed |
| A follower cut off for 4 s, then healed | The leader and the term were the same after: the cut follower raised no election |
| A follower down until the leader's log floor passed its last entry | It caught up through one installed snapshot |
| A follower killed during a snapshot install, at each of three points: after the received file, after the floor, after the database is replaced | At each kill the step reads what the folder held, so the kill is known to have landed there; each start came to the leader's digest. Added after the first runs, with its own figures below |
| A follower started with an empty folder under its old id | It applied nothing while the other two took 2,835 writes: refused, see below |
| A voter replaced | A fourth member started empty, was added as a learner, and took the refused member's place |
| Every voter killed and started again | They started from the logs the installs left, and took more writes |

**The break,** `break-ack-local`, the leader answering once its own log holds the write: the script fails, 649 acknowledged writes lost at the merge (778 in the builder's run), most of them from the leader that was cut off.

**A kill during a snapshot install,** added to the same script as step 4b and run by the builder and by the merge: 26 rounds, 20 kills, 69,649 acknowledged at the merge (47,238 in the builder's run), 0 lost, 0 applied twice, digests equal. Its break, `break-install-order`, writes the floor after the database is replaced: a member killed between the two is refused at its start ("the log ends at 41680, below the state database's applied index 44384") and the script fails. A file not synced or not tested cannot be shown with a process kill, since the page cache outlives the process; that needs the power cut.

**What the runs found, each fixed in the slice:**

- **A stamp that went back halted every member.** A member's clock began from its own log at its start. One that started while another led stamped behind it once it led, the members halted at that entry, and a halted member halts again at the same committed entry: a store that could not start without repair. A leader now raises its clock to the newest stamp its log has taken before it stamps. The script without the new step passed three runs of three with the defect in; the step that makes a lagging member lead fails without the fix.
- **A membership change answered "raft stopped".** The applier dropped the answer of an entry that is not a write, and the library takes that for a stopped member. One member never showed it, since a store of one is made without such an entry.
- **A follower killed between receiving a snapshot and writing its floor could never start again.** The start counted the received file as evidence of how far the log had reached, and refused. Found by reading before the step's first run, then shown with the fix off. A received snapshot now carries a mark until its install is whole, and a start removes a marked snapshot that lies above the log's reach.
- **A voter that lost its log is not caught up under its old id.** `openraft` 0.10.2 refuses a log that went back unless a setting is turned on that, in its own words, "adds no safety check": with three voters, a voter that lost its log and votes again can lose a committed entry. The setting stays off. The plan's row had assumed the member would be sent a snapshot again. The member says nothing of why it is stuck; the way back is the replace under a new id, which the script shows.

**Not shown with three members:** three machines (the script's address mode is written and has never run); a power cut; a kill inside the receive or inside the snapshot count, which are not pause points; a snapshot of the member's own made between a receive and its install, which by reading would halt the install; the offline rebuild and verify on a log that an install started again above index 0; a commit record pending when an install resets the log. Seen once and not explained: a follower's write-ahead log passed 64 MiB in one of the builder's runs.

## What the independent check found

The fixes are S3b's. Each script named was run by the builder and again at the merge.

1. **A lost last segment was served after a kill.** Fixed by the head, written at each roll before the new segment takes a write. `t4-lostsegment.sh`: refused, "segment 2 is named by the head as the log's last and is absent".
2. **The checkpointer never copied a frame.** Its connection had never read the database, SQLite answered each checkpoint with nothing to do, and the code took that for done. The check saw 296 MB at 6,918 entries; the S3b commit gives 133 MB, from another run. The connection now reads once at start, and an answer of -1 is an error. **That alone was not enough**: under steady writes the log still never restarted, 264 MB at 6,594 entries, so the applier took the first build's rules. `t1c-walwatch.sh`: the main file grows, 7.9 MB beside a 17 MB log. `t6-shm.sh`: when idle every frame is copied. `fault-one.sh kill` now samples both files and fails past the bound.
3. **A start printed as refused had removed the marker**, then the trusted database. Fixed: a refusal now comes before any write. `t7-halt.sh`, a garbage entry after a clean stop: refused twice, folder unchanged. An older database under a longer log with a snapshot above it now starts: `t3b-olddb.sh` case (b), digest equal to the log's.
4. **A first live segment removed after a cut was not seen.** The head refuses it. `t2-stale.sh`: both cases refused.
5. **An untested snapshot file decided which snapshots were kept**, and both good ones were removed for a stray. A snapshot now counts only once it passes. `t2-stale.sh`: the stray is set aside, both good ones kept.
6. **A marker rewritten to match a damaged database is believed.** Left on purpose: the marker has no key. So is a whole log folder, head included, put back from an older copy. The claim now reads: damage is found, forgery is not.
7. **The digest does not cover the entries table** (by reading). Left: the shared contract requires a failed entry to leave the digest unchanged. A store-only figure is proposed, not built.
8. **The member folder's entry in its parent was never synced** (by reading). Fixed at create; no script shows it.

The lesson: recovery deleted the evidence. A fault script must also test the steady state.

## Costs and limits

- **A rebuild after every unclean stop.** After the fixes, at the merge, at about 132,000 entries: 1.8 s with snapshots, 19.4 s from the log alone. Before them (S3), over two machines: 2.0 to 4.7 s with snapshots at 100,000 to 320,000 entries, 14.8 to 106 s from the log alone.
- **Entries a second after the fix:** on a fresh store each time, 15 s, on a disk of about 6 ms a sync, at the merge: 209, 399, 1,156 and 2,150 commits a second at 1, 8, 32 and 64 clients. One run each. Against the store before the fix it is not settled: the builder's paired runs were on a shared machine and noisy, the base faster in four of five. The run at 64 clients ended with a write-ahead log of 69 MiB, above the 64 MiB bound; one reading, not followed up. S1's untuned run, with SQLite's own checkpoint still on: 113 commits a second with one client, 920 with 32.
- **Two syncs at each roll**, every 8 MiB of log, and at each cut.
- **A snapshot is a full copy each time.** An entry with a request is about 1,111 bytes.
- A store made before S3b has no head and is refused.

## Not built, not shown

- Three machines. Three members on one machine, with a kill during a snapshot install, came later: see "Three members, on one machine".
- A power cut. The power mode ran with a process kill only.
- `--accept-log-loss`, and the rule for a member that lost entries.
- Run by no script: the failures after acceptance (exits 1 and 4), a snapshot's chain and reach-back tests, the history prune, a reader past its budget.
- `t7-halt.sh` with a higher release after a clean stop was run by the builder only. A payload of unknown format at the log's end is refused as damage.
- The log sampler runs in mode kill only. A long reader can keep the write-ahead log from restarting. The floor can lag one snapshot behind after a kill.
- The gate does not run the verifier's scripts.

## Held against ADR 0009

**Kept:** the leader evaluates once and members apply rows; the database is trusted only after a clean stop it can verify; the stamp; only a torn tail is cut; the log is kept and chained; checkpoints stay off the commit.

**Departs on purpose:** `openraft` and C SQLite, where the ADR names `etcd-io/raft` and a pure-Go driver. Two snapshots with a fall back, and a halt on an entry no verdict names, both open in the ADR. `FailedStale` is new. History is capped by size alone, where the ADR gives 7 days and 8 GB.

**Proposed text**, each a proposal for the owner, added after the sentence quoted.

1. Current: "or the highest commit index in the log's own hard-state records." Proposed: "After a kill none of the three need reach the last segment. So a synced file beside the log names the first and last segment the folder must hold, and a start is refused when one is absent."
2. Current: "At start it removes the marker, synced, before it opens the database for writing." Proposed: "Everything that can refuse a start runs before its first write. A later failure is not called a refusal, and says what the start changed."
3. Current: "and syncs the database file after each step." Proposed: "An answer from SQLite that it copied nothing is an error, and a fault test fails when the write-ahead log passes its bound beside a main file that has not grown."
4. Current, under Open: "The first build refuses to start, though an older snapshot and the log may still be whole". Proposed: "The rewrite keeps two and falls back, shown on one member. A snapshot counts only once it has passed its test."

## What could not be verified

- The S3 commit says five pause points. `fault-one.sh` now has six.
- The plan named a flag, `--accept-log-loss`, that no code has. The plan now says it is not built.
- The order of every sync is known by reading only.
