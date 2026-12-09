# Store incident replay: a home control plane's incidents against the store, on an emulated disk

Status: done at reduced scope. The plan, its pass rules and its commands are in [`experiments/store-faults/PLAN.md`](../../experiments/store-faults/PLAN.md); how to rerun one scenario is in [`experiments/store-faults/README.md`](../../experiments/store-faults/README.md). The plan asked for a full matrix of seeds, repeats and settings. The owner stopped testing and asked for a verdict from the data in hand. This note reports what had finished; the rest is written as "not run". Single runs are marked as single runs.

## 1. The question and the answer

**The question.** Is the store (SQLite under an `etcd-io/raft` log, [ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)) go, no-go, or "go with a stated minimum disk" on a disk like the owner's home control plane: one VM on a NAS, on a mirrored pair of consumer SATA SSDs shared with other volumes?

**The answer by the plan's rule.** Not a no-go, and not yet a go. None of the plan's no-go conditions occurred: no acknowledged decision was lost after an honest cut, nothing applied twice, the database and the log always agreed, and the steady p99 was 34 ms on `homelab` at `B` = 100 MiB/s (6.1 passes, so no minimum disk is needed at that bandwidth). But scenarios 2 (CPU steal) and 4 (a runaway writer) were not run, and scenario 3's cuts were not run with the `rebuild` setting the member now uses, so the plan's "go" cannot be given. Three recovery-time rules fail as written (1.4, 1.6b, 3.3), because each one measures the disk's own tail rather than the store; with the replacement reading kept beside them, they pass. On a NAS that loses acknowledged flushes, one member keeps a whole earlier state but loses every decision in the lost window.

**The verdict on the data in hand.** Go: the first build keeps this store. The plan's rule asks for scenarios that were not run, and testing stopped there on the owner's instruction, to decide on the results in hand. Nothing measured argues for a different store. Every failure found was a defect in how the member starts, now fixed, or a rule that measured the disk's own tail. The go covers one member, databases up to the `1k` seed, about 12 decisions a second, and a disk that honours flushes and writes about 100 MiB/s. It says nothing about CPU steal or a runaway writer on this disk, which were not run; [store-sizing.md](store-sizing.md) covers write rate on a faster disk. Sections 6 and 7 list what the plan's rule still wants.

## 2. What was emulated and what was not

The disk is emulated by `faultfs`, a Go FUSE passthrough (`github.com/hanwen/go-fuse/v2` v2.12.1) over a memory-backed directory, on the cluster node. Each sync waits for its file's bytes to drain through one byte queue at `B` MiB/s, then sleeps for a delay drawn from the control plane's own etcd WAL fsync histogram over 16 days (p50 1.5 ms, p90 5.1, p99 18.1, p99.9 60.8 ms). A `cut` puts every file back to its last synced state (honest), tears the last unsynced pages (torn), or, for scenario 5, throws away writes the disk already acknowledged as synced, in order or out of order.

- **Assumed, not measured:** the NAS's write bandwidth. `B` is the plan's guess of 100 MiB/s throughout.
- **Untested:** whether the NAS's flushes reach the SSDs. iSCSI volumes on the same NAS returned from a flush with about 35 s of writes in the NAS's RAM. Scenario 5 shows what follows if the control plane's disk does the same.
- **Not emulated:** queue depth, the drives' own caches, the I/O scheduler, read load, and `EIO` (a sync in `faultfs` never fails). Steal is `SIGSTOP` of all the member's threads at once, harsher than a hypervisor descheduling one vCPU.
- **Calibration** passed all five gates (`experiments/store-faults/results/calibration/`): first-build's stage 1a script on the mount; two SQLite writers in WAL mode; the drawn delays within 10% at p50 to p99 and 2% at p99.9 in every phase; 1 MiB writes within 3% of `B` at 25 and 200 MiB/s; a 20 s stall measured 19.98 s, and cuts kept exactly the synced bytes. Two gates failed first and the emulator was fixed: Go's sleep overshot short delays (now it spins the last 1.5 ms), and FUSE costs 1.6 ms per MiB written, which is now credited against the byte queue.

**The setup.** The member is first-build's `internal/store/member`, unchanged, driven by a test applier that writes the sizing study's decision shape (about 1 KB per instance row with one index, a `history` row and a `requests` row). Seeds: `homelab` (20,000 objects, 33 MB) and `1k` (200,000 objects, 321 MB). Load is open-loop Poisson at 12 decisions a second; latency is from each decision's intended send time to its reply. Timed runs ran one at a time under the shared benchmark lock in one pod (8 CPUs, the member on 4); correctness runs ran two at a time in another (4 CPUs). The pods ran privileged, because `CAP_SYS_ADMIN` with `/dev/fuse` alone could not mount; nothing was written under `/sys/fs/cgroup`.

**Recovery** is the plan's: the first second after the fault from which every earlier request has its reply and every 10 s window's p99 is at most twice the steady p99 (68 ms on `homelab`) for 60 s. At 12 decisions a second a window holds about 120 decisions, so its p99 is nearly its maximum, and one sync from the disk's own tail (p99.9 is 61 ms) decides it: about half of all 60 s spans hold one. The rule as written therefore measures the disk's tail, not the store's recovery. The table gives both readings: the original, and a replacement that does not count a window holding a drawn sync over 34 ms (half the threshold). Where a run holds several faults, each recovery is judged only up to the next fault.

## 3. Results

Commits: `9aa4194` (the checkpoint port), `f285bcb` (adds `integrity_check` at every start), `4e7f572` (adds `rebuild`: after any stop that was not clean, the database is rebuilt from the newest verified log snapshot plus the log, without reading the old file). "Setting" is the member's start-up check. All `homelab` unless marked.

| Scenario | Result | Numbers | Commit, setting | Runs |
|---|---|---|---|---|
| 1a to 1d: a 20 s stall (also with a backup and a forced log snapshot; 1c on `1k`) | 1.1 to 1.3 pass; 1.4 fails as written in 3 of 6, passes with the replacement | No exits, no failed or unknown decisions; slowest decision 19.9 to 20.5 s (limit 22 s); write blackout 20.0 to 20.5 s; recovery 16 to 23 s as written, 0 to 2 s with the replacement | `f285bcb`, full | 6 runs, one per case and seed |
| 1e: the member restarts during the stall | pass | Replies resumed at the stall's end (the first second after it: p99 40 ms); no supervisor restart; nothing lost | `f285bcb`, full | single run |
| 1f: six slow syncs of 0.5 to 1 s | 1.6a and 1.6c pass; 1.6b fails as written, passes with the replacement | Each slow sync delayed decisions by at most its length (504 to 941 ms); p99 outside the 5 s after each 38.9 ms; recovery after two of them 55 and 57 s as written, under 2 s with the replacement | `f285bcb`, full | single run |
| 2: 15 minutes of CPU steal | not run | | | |
| 3a: a crash at each of 7 points, then a cut | 3.1 and 3.2 pass in all; 3.3 passes in 19 of 28 as written, 28 of 28 with the replacement | Recovery 3 to 6 s with the replacement; opening to leading 0.13 s without a check, 1.1 s with the full check | `9aa4194`, none; `f285bcb`, full | 28 runs |
| 3b, 3c: random honest and torn cuts | 3.1 and 3.2 pass in all; 3.3 passes in 17 of 24 runs as written, 24 of 24 with the replacement | 51 honest and 21 torn cuts; no acknowledged decision lost; every unknown request resolved; recovery 3 to 6 s with the replacement | `f285bcb`, full | 24 runs |
| 3d: honest cuts on `1k` | pass | 10 cuts; recovery 14 to 15 s (limit 30 s); the full check alone took 10.4 s of it | `f285bcb`, full | 5 runs |
| 3, with `rebuild` | not run | | | |
| 3e (a 30-minute outage), 3f (a cut while a neighbour loads the disk) | not run | | | |
| 4: a runaway writer, and the capacity ramp | not run | | | |
| 5a: lost flushes, in order (windows 1, 5 and 35 s) | 5.1 passes in all | A whole earlier state every time; acknowledged decisions lost: 10 to 13 at 1 s, 56 to 62 at 5 s, 423 to 448 at 35 s; Raft indexes reused, no terms reused | `9aa4194` and `f285bcb`, 9 runs each; `4e7f572`, `rebuild`, 1 run | 19 runs |
| 5b: lost flushes, out of order | 5.2 fails in 2 of 30 at `9aa4194`; passes in 30 of 30 at `f285bcb`; passes at `4e7f572` | `9aa4194`: 20 refused, naming the damage; 8 rebuilt from the log snapshot and served a whole earlier state; 2 served a damaged database. `f285bcb`: the start check found damage in all 30 and rebuilt. `4e7f572`: rebuilt without reading the database; nothing lost in that run | `9aa4194`, none; `f285bcb`, full; `4e7f572`, `rebuild` | 30, 30 and a single run (the seed that failed at `9aa4194`) |
| 6a: steady state on the measured distribution | 6.1 passes | Median p99 without the injected slow syncs 34.2 ms on `homelab` (runs 30.9, 34.2, 34.5), 37.1 ms on `1k` (limit 50 ms) | `f285bcb`, full | 3 runs per seed |
| 6e: the same before the checkpoint port | recorded | p99 36.3 ms on `homelab`, 33.9 ms on `1k` | `d03e141` | single run per seed |
| 6b (the `B` sweep), 6c (neighbour phases), 6d | not run | | | |

The C rules (nothing lost after an honest cut, nothing applied twice, the database matches the log, a rebuild and a replay give the same state) held in every run except the 22 `9aa4194` runs of 5b, where the database left on disk was damaged; those are judged by 5.2 above.

**Which commit stands for which scenario.** Scenarios 3 and 5 restart the member after a cut, so the start-up setting decides them; they were run at `4e7f572` with `rebuild`. Scenarios 1 (except 1e), 4 and 6 never restart the member, and the later commits changed only what happens at start and parts of `internal/store` the test applier does not use (the fair queue, admission limits, the API), so their `f285bcb` results stand *(inference from the diffs of `internal/store/member` between the commits)*.

## 4. Defects found and fixed along the way

- **The member trusted a damaged `state.db` (first-build, `9aa4194`).** `member.openDatabase` checked the database's applied index against the log, but never its pages. After an out-of-order lost flush (5b), 2 of 30 runs started on a database whose `integrity_check` failed; one acknowledged 48 decisions on it, then stopped with "database disk image is malformed" at the next entry. Fixed in `f285bcb`: `integrity_check` (or `quick_check`) at every start, rebuilding from the log snapshot when it fails. At `f285bcb` all 30 5b runs found the damage at start and rebuilt (5.2 passed 30 of 30). The full check cost about 0.9 s per start on `homelab` and 10.4 s on `1k`.
- **The check at start cannot see a page that reverted to an older valid copy.** Not seen in these 30 runs, where every out-of-order loss also broke the B-tree, but a stage 1 verifier produced it: 35 reverted table pages, `integrity_check` passed, and the member served old values. Fixed in `4e7f572` by `rebuild`. The older checks are kept as options and are not relied on.
- **Emulator and harness defects** (`experiments/store-faults`), fixed before the results above: the sleep overshoot and FUSE byte cost (section 2); the checker died with the member's `os.Exit` on a malformed database (it now opens the member in a child process); the prefix check compared indexes across terms; a `cut` sometimes got no reply on the control socket because `faultfs` exits as it answers. The cut itself happened in every case (it is in `faultfs`'s own log).

## 5. What one member can and cannot promise on a disk that loses acknowledged flushes

- **It can promise a whole earlier state, or a refusal.** With `rebuild`, after any unclean stop the member does not read `state.db`; it rebuilds from the newest log snapshot whose SHA-256 checks, plus the log entries whose CRCs check. Whatever the disk kept of those, the result is a state the log once had.
- **It cannot promise to keep what it acknowledged.** The lost acknowledgements equal the decisions in the lie window: 10 to 13 at 1 s, 56 to 62 at 5 s, 423 to 448 at 35 s (5a, 9 runs). Raft indexes were then reused for different decisions. Clients that saw a reply for a lost decision were told something false, and nothing on the one machine can know.
- **It cannot catch a disk that reverts the log or the snapshot themselves** to an older, internally valid copy. Their checksums still match, so the member starts from that older state. This is the same loss as above, not a new kind of damage: by the plan's rule it is a property of one member on a lying disk, which only memory outside the disk (peers, or nodes reporting the newest revision they hold) can detect.
- **It cannot serve while its only disk stalls.** The write blackout equals the stall (scenario 1).

## 6. The verdict

By the plan's rule:

- **Go** needs every C rule, the scored rules of scenarios 1 to 5, and 6.1. It is not reached: scenarios 2 and 4 have no result, and 3 has none with `rebuild`.
- **Go with a stated minimum disk** does not apply: 6.1 passes at the measured distribution with `B` = 100 MiB/s, so no faster disk is needed. The sweep that would give the minimum `B` (6b) was not run, so how much slower than 100 MiB/s the NAS can be is unknown.
- **No-go** is not reached: no condition in its list occurred. The one 5.2 failure was a code defect with a known fix, fixed and passed at `f285bcb` and `4e7f572`.
- **The failing recovery rules** (1.4, 1.6b, 3.3) are classed as a rule that cannot be measured as written at 12 decisions a second, not a design failure. The original and the replacement are both in `results/evaluation.md`.

**Conditions it rests on.** The NAS writes at least about 100 MiB/s (assumed, not measured). Its flushes are honoured; if they are not, the single member loses the decisions in the lost window, as in section 5. The test applier stands in for the real one. Sizes up to `1k` only; the sizing study's limits apply on top.

**What would make it a go:** scenario 2 (the 5-minute form is in the scripts as `2a5`), scenario 4 (`4a5`), and one cut per crash point plus one 3b run with `rebuild`, each with the plan's rules. The commands are in the README.

## 7. What was not run

- **Scenario 2** (CPU steal) and **scenario 4** (the runaway writer and the capacity ramp): no result at any commit. Both were next in line when testing stopped; the short forms had started and were stopped unfinished.
- **Scenario 3 with `rebuild`**, and **1e with `rebuild`**: started at `4e7f572` and stopped unfinished. Every restart after a cut now rebuilds; the stage 1 measurement of that is 2.3 to 4.9 s at 18 to 907 MB, inside 3.3's 10 s and 30 s limits, but not measured here.
- **3e** (the full 30-minute outage) and **3f**: not run. The 60 s outage stands in for it; nothing in the member reads wall-clock time across a restart *(inference from the code)*.
- **6b** (the `B` sweep and the doubled distribution), **6c** (TRIM, dumps and queue-depth phases) and **6d**: not run, so there is no minimum `B` and no result for the neighbour incidents.
- **2b, 2c** and **O1** (three members): not run, as the plan allowed.
- **The full matrix** of seeds and repeats, and the comparison of the quick and full checks with `rebuild` on every scenario.

## 8. What this means for the ADRs

- **[ADR 0009](../adr/0009-sqlite-under-raft-in-process.md)** should say the member rebuilds `state.db` from the log snapshot and the log after any stop that was not clean, and why: a disk can lose acknowledged writes, and neither a page check nor the applied index can see a stale but valid page. Its cost: about 0.45 s per 1,000 log entries replayed plus a copy of the snapshot, on every unclean start. It should also say that the log snapshot is now the recovery point after every crash, not only for a follower that fell behind, so the snapshot interval bounds the restart time.
- **[ADR 0027](../adr/0027-admission-and-idempotent-requests.md)** holds: the request IDs in `requests` made every retried decision apply once across every cut.
- **The single-member deployment** should state its promise in section 5's words: an earlier whole state after a lying flush, not the acknowledged one.

## 9. Sources

- First-build's member at commits `d03e141`, `9aa4194`, `f285bcb` and `4e7f572`: `experiments/first-build/internal/store/member`.
- The plan: [`experiments/store-faults/PLAN.md`](../../experiments/store-faults/PLAN.md); the code, raw results and `results/evaluation.md`: `experiments/store-faults/`.
- go-fuse: <https://github.com/hanwen/go-fuse> (v2.12.1, `fs.LoopbackRoot` and `fs.Mount`).
- SQLite's `integrity_check` and `quick_check`: <https://www.sqlite.org/pragma.html#pragma_integrity_check>.
- The sizing study: [store-sizing.md](store-sizing.md). The store spike: [spike-store.md](spike-store.md).
