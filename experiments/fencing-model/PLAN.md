# Fencing model: plan

Track `fencing-model`. Results note: `docs/research/spike-fencing-model.md`. Follow `experiments/OVERNIGHT.md` (deadlines, where you may write, privacy). The laptop only; no cluster. Read ADR 0019, section 3 of `docs/research/volume-storage.md` and the CONTEXT.md entries Epoch, Witness, Cut-off behavior, Lease before you start. Use "holder" for the copy that takes writes and "replica" for the other.

## Questions

1. Invariant A, no two writers: is there ever a pair of copies that both acknowledge writes under the same or overlapping authority?
2. Invariant B, no lost write: does every promoted copy hold every acknowledged write, and does every acknowledged write survive resyncs?
3. The rejected design (the control plane and the witness each authorize alone): show the counterexample trace for P+W | R+CP.
4. What does ADR 0019 leave unspecified? Each choice the model forces is a finding. Where the rule as written fails A or B, find the smallest change that restores it.
5. Liveness, informally: for each partition, does the volume stay writable or must it stop?

## Tool: TLA+ with TLC (verified on the laptop, 2026-12-07)

TLC does an exhaustive breadth-first check with no translation layer, and it runs here. Quint would reach TLC or Apalache through a translation step; Apalache is bounded symbolic search, not a full state-space check.

- Installed: `tools/tla2tools.jar`, TLC version 2026.12.06, run on Temurin Java 25. `tools/` and `states/` are in `.gitignore`. To reinstall: `curl -sSL -o tools/tla2tools.jar https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar`.
- Smoke test passed: a 2-variable spec with a planted violation printed a 7-state trace in 0.4 s; the passing run printed `Model checking completed. No error has been found.`
- Run one variant (from this folder):
  `java -XX:+UseParallelGC -Xmx6g -cp tools/tla2tools.jar tlc2.TLC -workers 4 -deadlock -config MC_<name>.cfg -metadir states/<name> -dumpTrace json out/<name>.trace.json Fencing.tla 2>&1 | tee out/<name>.log`
- Flags: `-deadlock` turns deadlock checking off (a bounded model stops when bounds are hit). `-dumpTrace json` needs no extra modules. `-simulate num=200000` is a last resort and must be labelled as simulation in the note. Keep `-workers 4` (the laptop may be on battery); box each run at 10 minutes.
- Fallback only if TLA+ blocks you: Quint 0.35.0 is in `tools/quint`; `tools/quint/node_modules/.bin/quint verify --backend tlc --invariant inv spec.qnt` passed a smoke spec.
- Docs: TLC options at https://github.com/tlaplus/tlaplus/blob/master/general/docs/current-tools.md; syntax at https://learntla.com. Paxos-style message sets: Lamport's `Paxos.tla` in https://github.com/tlaplus/Examples.

## Model sketch (one module `Fencing.tla`, variants by constants)

Nodes: `Copies = {a, b}` (a starts as holder at epoch 1 with copies {a, b}), `W` (present only if `WITNESS`), `CP`. `Voters == IF WITNESS THEN Copies \cup {W} ELSE Copies \cup {CP}`.

Initial state: every voter at epoch 1 with `[holder |-> a, copies |-> {a, b}]`, `store.current = {a, b}`, `active[a]`, empty logs, all nodes up and connected.

Variables:
- `epoch[n]`, `conf[n]` for each copy and W: highest accepted epoch and its configuration `[holder |-> c, copies |-> S]` (`S = {holder}` means degraded). Durable.
- `log[c]`: sequence of write ids. Durable (protocol C acks after the disk write).
- `active[c]`: volatile; TRUE once c has learned a committed grant naming it holder. Cleared by `Crash`.
- `store`: the control plane's record `[epoch, conf, current]`, durable. In no-witness mode its vote is this record. `backup`: an older value of `store`, for the restore variant.
- `up` (running nodes), `links` (connected unordered pairs), `msgs` (a set that only grows, as in `Paxos.tla`: this models loss, delay, reordering and duplication at once; a message is received only while its link is up).
- Ghosts: `acked` (ids acknowledged to the client), `ackBy[w]`, `ackEpoch[w]`, `ackHist[w]` (the acking copy's log at that moment), `badPromo` (set TRUE if a copy becomes active while missing an acked write).

Actions:
- `Write(c)`: c active, new id below `MaxWrites`; append to `log[c]`; send `Repl(epoch[c], log[c])` to the other copy if it is in `conf[c].copies`.
- `RecvRepl(r, m)`: if `m.e >= epoch[r]` mirror the log and send `ReplAck(m.e, Len)`; else send `Reject(epoch[r])`, which makes the sender inactive. (Whether `m.e > epoch[r]` lets r adopt m.e is gap G7.)
- `Ack(c, w)`: every other copy in `conf[c].copies` has a `ReplAck` at `epoch[c]` covering w. Adds w to `acked`, sets the ghosts.
- `Propose(e, newConf)` by the control plane (as written; by any voter in variant `PROPOSERS = "any"`). Kinds: replace or move (new holder, both copies), degraded (copies = {holder}), rejoin (both copies again). A promotion requires the new holder to be in `store.current`. No timer: the control plane may propose whenever enabled, which covers Replace now and hence Replace after lease. Stay is the flag `STAY`: no replacement while the holder is unreachable.
- `Vote(v, m)`: v up, link up, `m.e > epoch[v]` (accept each epoch number once); set `epoch[v]`, `conf[v]`; a copy that is no longer holder goes inactive; send `Accepted`.
- `Commit`: the proposer holds `Accepted` from a majority of `Voters` for e; update `store`; send `Grant(e, conf)`. `RecvGrant(c)`: c is the holder named and `m.e >= epoch[c]` gives `active[c]`.
- `Crash(n)`, `Restart(n)` (bounded by `MaxCrashes`), `Net(L)`: `links' = L` for any L (bounded by `MaxNetChanges`).
- Variant actions: `RestoreCP` (`store' = backup`), `ForceLoss` (a person accepts data loss: promote a copy not in `store.current`).

Invariants:
- `OneWriterPerEpoch`: two acked writes with the same `ackEpoch` have the same `ackBy`.
- `SingleHistory` (the real invariant A): for any two acked writes, one's `ackHist` is a prefix of the other's. Overlapping authority across epochs shows up here.
- `NoBadPromotion` (invariant B): `badPromo = FALSE`. `AckedSurvives`: every acked write is in the log of the copy with the highest epoch.
- `TypeOK`; a `CONSTRAINT` caps epochs at `MaxEpoch`. Bounds to start: `MaxEpoch = 4`, `MaxWrites = 2`, `MaxNetChanges = 3`, `MaxCrashes = 1`.

## Variants (one `MC_<name>.cfg` each)

| Name | Setting | Expect |
|---|---|---|
| `nowit` | as written, no witness | A and B hold |
| `wit` | as written, witness, control plane the only proposer | A and B hold |
| `twotie` | rejected design: control-plane proposals count {a, b, CP}, holder or witness proposals count {a, b, W} | A fails via P+W, R+CP |
| `degraded` | `nowit` and `wit` with degraded proposals on, `ForceLoss` on | A fails if the degraded holder is alive (G3). B fails by design under `ForceLoss`, so check A only there; run once more with `ForceLoss` off and check both |
| `restart` | copy resumes as holder from durable `epoch`/`conf` on restart, versus re-confirming with a majority | find which is safe (G2) |
| `restore` | `nowit` plus `RestoreCP`; then with the fix | A or B fails as written (G5) |
| `witany` | witness, any voter may propose degraded | safe, and more partitions writable (G4) |
| `rejoin` | replica returns to `copies` without an epoch advance | B fails or "current" is wrong (G8) |

## Gaps to settle (the as-written reading first, then the alternative to test)

- G1 Known to be current: nothing says where it is recorded. Test: current = the copies in the configuration of the highest committed epoch, read from a majority of voters, not from the store alone.
- G2 A copy on restart: resume from its durable epoch, or wait for a fresh grant?
- G3 A degraded holder cannot be fenced: no peer checks its epoch, so any later advance that excludes it (accepting data loss, a restore) gives two writers unless the holder is known dead.
- G4 With a witness, if only the control plane proposes, P+W cut off from CP cannot go degraded, so the witness adds nothing there.
- G5 Restore of the store from an older backup (no witness): the control plane's vote goes back in time. Candidate fix: after a restore it does not vote until it has read both copies' epochs.
- G6 Each voter accepts each epoch number once, and a proposal names the epoch it replaces (compare-and-set). The ADR says only "majority".
- G7 May a replica adopt a higher epoch from a replicated write, or only from a vote?
- G8 Returning to two copies after degraded mode is an authority change: does it need an epoch advance? The ADR lists only replacement, move and degraded.
- G9 What the witness stores: epoch only (the glossary) or the configuration too, which G1's majority read needs.

## Liveness table method

Add constants `CUT` (the final link set) and `DEAD` (crashed nodes). After a healthy prefix, one `Net` step jumps to `CUT` and nothing heals. Check the invariant `NoAckAfterCut`. A violation means the volume stays writable (the trace shows how); a pass means it must stop. Run each case for `nowit` and `wit`, and with `STAY`. `live.sh` loops over cases. Cases (P holder, R replica): 1 all connected; 2 P alone; 3 R alone; 4 CP alone or down; 5 W alone; 6 P+W | R+CP; 7 P+CP | R+W; 8 P+R | CP+W; 9 only the P–R link cut; 10 all apart; 11 CP down and R dead; 12 P dead.

## Steps (start to 05:15; then write up)

1. 10 min. Create the results note with the structure below. Make `out/`.
2. 50 min. `Fencing.tla` and `MC_nowit.cfg`. Done when TLC completes with no error inside 10 minutes, and a planted bug (`RecvRepl` accepts a lower epoch) is caught. Record distinct states, depth and run time.
3. 20 min. `twotie`: done when TLC prints the trace. Put a short step list (who is cut off, who votes, the two acks) in the note.
4. 20 min. `wit`.
5. 50 min. `degraded`, `restart`, `restore`, `witany`, `rejoin`, in that order. For each failure, write the trace and the smallest fix, rerun with the fix, record both runs.
6. 30 min. Liveness cases through `live.sh`.
7. From 05:15. Finish the note: findings, ADR changes, rerun commands.

If a run passes 10 minutes or 6 GB: cut `MaxEpoch` to 3, then `MaxWrites` to 1 plus a single failover, then restrict `Net` to the twelve named patterns, then remove delivered messages. State each reduction in the note.

## What to cut first

`rejoin`; then `witany`; then the liveness runs (fill the table by reasoning from the traces and mark each row "reasoned"). Never cut `nowit`, `twotie` or the A and B invariants.

## Results note structure (`docs/research/spike-fencing-model.md`)

1. Questions (the five above).
2. Setup: TLC version, Java version, the laptop described generically, the bounds, the exact commands.
3. Model: one paragraph per abstraction (message set, untimed proposals, the log as a mirror) and what each leaves out.
4. Results table: Variant | Invariants checked | Result (holds / violated) | Distinct states | Depth | Run time | Trace file.
5. The rejected design: the counterexample as numbered steps.
6. Findings table: Gap | What ADR 0019 says | What the model forced | Smallest fix | Variant and trace.
7. Partition table, for the drbd-fencing track and the ADR. Columns: # | Partition | No witness: safe outcome | Writable? | Witness: safe outcome | Writable? | Stay differs? | Checked or reasoned. Rows are the twelve cases above.
8. What could not be verified (time, clocks, stale reads, three copies, DRBD's own behavior).
9. What this means for the ADRs: per ADR (0019, and any other touched), the sentence to change and the new sentence.
10. How to rerun: `./run.sh` (all safety variants) and `./live.sh`.
