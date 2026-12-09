# Stage 2 verification, at b74e4da

An independent pass over stage 2 of the first build, and over the two stage 1 fixes made after [REPORT.md](REPORT.md)'s second pass (the fair queue that follows the tenant tree, and rebuilding the database after an unclean stop). The verifier did not build the code. The pass was limited to 45 minutes, so the list of what was not tested is long.

Everything ran in the dev pod at time scale 10 with an 8 s progress deadline. Rerun any attack with `COMMIT=b74e4da DEST=/work/verify2 experiments/first-build/verify/run.sh <attack>`; for a shell attack, put `STAGE2_CASES="..."` before it.

**Two High findings.** The damping bound is false: a caller swinging between R0105 and R0107 wrote 106 decisions where the limit is 14. A rebuild after a kill can serve state that has lost committed entries.

## Script reruns

- **`stage2.sh`** passed 3 times (153, 152 and 151 s), with the source tree present so step 8 built. Numbers were identical across runs: flappy made 11 transitions and 13 decisions; crashy 24 decisions; the second agent took over in 3.0 to 3.2 s; the pause was 11.9 s.
- **`stage1.sh`** passed once in 31 s.
- **Weak checks in the script:**
  - Step 7's `missing:` check always passes, because explain adds a "reports from before this control plane started" line to every story.
  - Step 7's late report only exercises E0105 (retiring). The E0103 and E0101 cases held in the `proto` attack instead.
  - Step 2 flaps a single workload with no caller, so it cannot catch finding 1.

## Findings

1. **High: the damping bound does not hold when the diagnosis code alternates.** A caller of a flapping callee swings between R0105 and R0107. It wrote 106 then 90 decisions per ten scaled minutes, against the table's 14 and 6, and 194 diagnosis transitions in twenty minutes against a bound of 18. Cause: in `diag/bucket.go` only an end checks the bucket. A replacement spends 2 and is never refused, and `diagnoses.go` follows every flip of the callee. Rerun: `STAGE2_CASES=alt run.sh rate`.
2. **High: a rebuild after a kill silently loses committed entries.** If the last log segment is damaged mid-file after a kill, the member treats it as a torn tail, cuts it, rebuilds, and serves state with 100 of 251 lines. The same damage after a clean stop is refused. In a cluster, a member forgetting entries it acknowledged would be a quorum hazard (inference; only one member was run). Rerun: `run.sh dbdamage2` (L1, L2).
3. **Medium: lost executions restart at once, with no backoff and no failure count.** An agent that acknowledges its set but leaves an execution out of its reports causes 60 to 80 decisions for one workload in one scaled minute (generation 6 to 86). Rerun: `run.sh proto` (T11).
4. **Medium: a second agent using the node's recorded incarnation is welcomed while the first is still live.** The two agents keep replacing each other's session: 20 lost restarts in about 2 s, with no S0101 refusal. This needs the node token, so the realistic cause is a cloned VM or a copied state directory, not an attacker. Rerun: `run.sh proto` (T8).
5. **Medium: a writer to a tenant that does not exist takes half of all turns.** Every request was refused with P0204, yet the writer got 50% of turns and cut 8 honest tenants to 6.2% each. It is keyed to the zero tenant at the top of the queue. By reading, a failed ancestry read flattens the tree the same way. Rerun: `run.sh fairtree` (R3) and `fairtreesim` (T6d). `fairtree` prints "held" overall because R3 is not checked automatically.
6. **Low, by reading only.** Backoff (`backoff_until`) and the progress deadline (the identity's wall time) depend on the wall clock. Stepping the clock back an hour would hold a backoff for an hour; stepping it forward more than the deadline would fail every progressing outcome. Pause detection uses the monotonic clock, so it would see neither. A report is acknowledged but not counted when its store read fails.
7. **Low, the stage 1 fixes.**
   - A damaged or deleted newest snapshot refuses the start, with no fallback to the older snapshot (`dbdamage2` S2, S3).
   - A forged clean-stop marker, or a fork's database carrying its own marker, is trusted (M6, M7). Both are outside the lying-disk model.
   - Under 32 clients listing 2,000 workloads there were 24 read errors, and the victim's apply took 1.3 s at p50 (`fairtree` R4).
   - `fair2` G3: a small apply beside 1,000-object changesets took 1.4 s at p50, against 597 ms in stage 1.
8. **Low:** after a restart, explain printed both "converged ... session S, report N" and "missing: no counted report about generation 1" for the same generation.

## Per claim

| Claim | Result | Evidence |
|---|---|---|
| The long pause | Held | `run.sh pause`: stops of 1.4 to 30 s around every timer; kill -9 and restart after 3.1, 6.6 and 12 s; 25 repeated pauses; a dead agent plus a 12 s pause (takeover 6.6 s after resume, after Grace); the agent paused for 2, 4 and 10 s. Healthy instances never changed. The script printed `BROKE` for four cases; that was the verifier's own filter, not a fault. |
| Write rate, regular flaps and crash loops | Held | `many`: 20 flaps and 20 crash loops together, worst 13 then 6 and 24 then 8, within the table. `agent`: 117 restarts of one incarnation wrote 0 decisions; 20 new incarnations wrote one decision per expiry. |
| Write rate, code swings and lost restarts | False | Findings 1 and 3. |
| Revisions | Bounded by the writer, as designed | `rev`: a writer applying every 50 scaled s keeps a crash loop at 0.5 s restarts (135 decisions per ten minutes). |
| Evidence and sessions | Held, except finding 4 | `proto` T1 to T7, T9, T10: bad echoes, another node's reports, old and future generations, replayed and out-of-order sequence numbers, an old session, frames that are oversized, of the wrong format or doubled, a half-open connection, a session from before a restart, a retired instance. |
| Step 7 under crash points | Held | `step7crash`: 5 crash points, each hit by the client and by a controller. Every retry was replayed, with one changeset each, converged at generation 1, and explain was correct. |
| A read flood against sessions and controllers | Held | `readflood`: up to 32 readers on decisions. |
| The stage 1 leftovers (P0603, P0208, P0107, controller actor scope) | Held | `limits` and `reqid`; the actor scope by reading. |
| The tree queue's bound and fairness across depths | Held | `fairtreesim`; `fairtree` R1 and R2. |
| Fairness with a missing tenant | False | Finding 5. |
| `fair2`, `fairsim2` | Match the builder's account | The new bound covers them. |
| Rebuild by default; a stale or copied marker; kills during the rebuild | Held | `dbdamage`; `dbdamage2` D1 to D4, M1 to M5, M10, 15 kills. |
| A damaged log after a kill | False | Finding 2. |

## Not tested

- A real wall-clock jump: the node's clock cannot be changed from the pod.
- A store read actually failing under a report.
- Pausing a fake agent separately in mid start, mid backoff and mid retirement.
- Anything at scale 1.
- Log damage with three members; a real full disk.
- A tenant deletion racing the ancestry read; controller workers crowded by one tenant.
- Why `fairtree` R3b refused 12 of 50 writes.
- Retirement and name reuse beyond the script's step 7.
- Irregular flaps timed to the bucket's refill, a workload alternating between two revisions, oversized frames under a slow reader, and the rest of the original brief that the time limit cut.

## Files

All under `experiments/first-build/verify/`: `attack/stage2.go`, `attack/proto.go`, `attack/readflood.go`, `attack/fairtree.go`, `attack/dbdamage2.go`, `stage2/lib.sh`, `stage2/rate.sh`, `stage2/pause.sh`, `stage2/step7crash.sh`; `attack/common.go` and `run.sh` changed to register them (`STAGE2=n`, `STAGE2_CASES`, and `stage2` to run all of them).
