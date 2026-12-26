# Spike: a model of upgrades (expand, finalize, contract)

Overnight spike, 2026-12-08. Track `upgrade-model`. Throwaway TLA+ model of [ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md), checked with TLC on the laptop. Code in `experiments/upgrade-model/`.

## Questions

1. With three control-plane members upgrading one at a time and leadership moving, automatic rollback of any member to its previous image at any point, two node agents of which one can be away, and two consecutive releases (N to N+1 to N+2), do these hold?
   - U1: no member applies or reads a shape its binary does not know.
   - U2: no field written by N+1 is lost by an N leader.
   - U3: controller behavior never flips back after it has switched.
   - U4: after finalize, no N binary writes.
   - U5: an agent more than one version behind never receives work.
2. The rejected designs: (a) each binary migrates the seed on start; (b) behavior gated on the binary rather than on the cluster version. Print a counterexample for each.
3. Informally: once every reachable member and agent is upgraded, is finalize eventually possible with an away node present?
4. What does ADR 0020 leave unspecified? Each choice the model forces is a finding. Where the rule as written breaks an invariant, find the smallest change that restores it.

## In short

- As written, ADR 0020 breaks U1: automatic rollback "until finalize" and expansions written "before finalize" put an N binary on a layout it cannot read (`asis1`). The fix recommended here is to apply the expansion in the finalize entry itself; it keeps rollback until finalize and needs no "preserve unknown fields" rule.
- Both rejected designs fail as the ADR says: migrate-on-start breaks U1 in 4 steps, gating behavior on the binary breaks U3 in 8.
- Eight more gaps, each with a counterexample and a fix that the model then passes: the leader's "every member runs N+1" check is advisory (G1); a fallback image must record the cluster version as it applies, halt at entries it cannot decode, and lead only when caught up (G3); restores must not lower the cluster version (G4); "cannot skip a release" needs a start window (G5); queued work reaches an agent that was away through a finalize (G6); "one version behind" must mean the cluster version (G7); a halted member blocks finalize for ever (G8); agents can run ahead of the cluster version (G9).
- With an away agent, finalize is still reached (question 3), as long as halted members are reinstalled.

## Setup

- The laptop: an 8-core arm64 machine with 24 GB, macOS, on a light load. TLC 2026.12.06 (`tla2tools.jar`, installed by the fencing-model track) on Temurin Java 25.0.4. Every run uses `-workers 2 -deadlock`, a 6 GB heap, and a 10-minute box. At most two TLC runs on the laptop at a time.
- Bounds (unless a row says otherwise): 3 members, releases 0 to 1 without agents or 0 to 2 with 2 agents, 1 or 2 rollbacks, 2 row writes, 0 or 2 controller decisions, 2 assignments, 1 away-and-rejoin, 1 restore, log length at most 14. All bounds are in action guards, none in a `CONSTRAINT`. Reductions, all stated in the results table: the agent variants (`two-*`, `away-*`) have no row writes and use symmetry over members; the restore variants have no rollbacks, so their traces show the restore and not a rollback; the liveness runs have no writes, assignments or symmetry.
- Commands: `./mkcfg.sh NAME "INVARIANTS" KEY=VALUE...` writes `MC_NAME.cfg`; `./tlc.sh NAME` runs it; `python3 trace.py out/NAME.trace.json` prints a counterexample as numbered steps; `./run.sh` reruns every variant.

## Model

- **Raft is solved.** The log is the committed log. Any member that has not halted can lead. Members apply the log in order; with `LAG` a member's applied index trails the log while others act, without it every member applies each entry before anything else happens. Membership changes are not modelled.
- **Shapes are fields.** f0 is what release 0 needs, release 1's expansion adds f1, release 2's adds f2, and release 2's contraction removes f0. `Known(v)` is what binary v can decode (f0..fv). `Needs(v, cv)` is what binary v reads at cluster version cv: v0 reads f0; v1 reads f0 below cluster version 1 and f1 from it; v2 reads f1 below 2 and f1 and f2 from it. Agents read work the same way. This leaves out the content of migrations and backfills.
- **Row results, never re-run.** A row write records the fields the leader wrote. The leader writes every field it knows that the layout has, plus, with `PRESERVE`, the current row's fields it cannot decode. Replicas apply entries; they never recompute.
- **Version entries.** Each entry records the binary that wrote it. Each member keeps `localCV`, the cluster version it recorded as it applied finalize entries. An entry a binary cannot decode either halts it (`halt`) or is skipped (`skip`). `FROZEN` makes finalize entries decodable by every binary.
- **Restarts are atomic.** An upgrade or an automatic rollback (to the previous image, at any moment, bounded in number) is one step followed by the start check; a member that fails it is halted until an operator reinstalls it. The leader appends the expand and finalize entries when every member reports the new release; it checks agents only by its observations.
- **Observations are outside the log** ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)): the leader's view of each member's binary (`reported`) and of each agent's version and reachability (`seen`) are refreshed by their own actions and are stale in between.
- **The invariants are checked by ghosts** set when an entry is appended: U2 a write without f1 after one with f1; U3 a decision with a lower behavior version than one before it; U4 an entry by a binary below the highest cluster version ever finalized; U5 an agent receiving work while more than one version behind the cluster version or needing a field the layout lacks. The "ever" ghosts survive a store restore on purpose: they are what nodes and users outside the store have already seen.

## Results

Every run used `-workers 2`. "U1" below is `KnownShape` plus `NoDivergence` (a member's tables match the log prefix it has applied). `L` marks runs with lagging members (`LAG`), 2 rollbacks and 1 operator reinstall; the others apply each entry on every member before anything else happens and allow 1 rollback. For a violation, the state count is how far TLC got before it stopped and varies by a few per cent between runs with two workers; the depth and trace length do not.

| Variant | Setting | Invariants checked | Result | Distinct states | Depth | Run time | Trace |
|---|---|---|---|---|---|---|---|
| `asis1` | as written, releases 0 to 1 | TypeOK, U1-U4 | **U1 violated** (G2) | 4,056 | 12 | 1 s | `out/asis1.trace.json` |
| `refuse1` | G2 fix A: N refuses to start once its log holds expand(N+1) | TypeOK, U1-U4 | holds | 10,989 | 26 | 1 s | |
| `refuse1np` | fix A without `PRESERVE` | TypeOK, U1-U4 | holds | 10,989 | 26 | 1 s | |
| `refuse1lag` | fix A, L | TypeOK, U1-U4 | holds | 323,118 | 31 | 11 s | |
| `refuse1storm` | fix A, L, 3 rollbacks; probe "some member can run" | SomeoneRuns | **violated**: all three members refuse (cost of fix A) | 2,347 | 14 | 1 s | `out/refuse1storm.trace.json` |
| `generic1` | G2 fix B: expansions limited to forms N applies as opaque columns | TypeOK, U1-U4 | holds | 11,754 | 26 | 1 s | |
| `generic1np` | fix B without `PRESERVE` (planted bug) | TypeOK, U1-U4 | **U2 violated**, as planted | 7,555 | 17 | 1 s | `out/generic1np.trace.json` |
| `generic1lag` | fix B, L | TypeOK, U1-U4 | holds | 372,090 | 31 | 19 s | |
| `generic1lagnp` | fix B, L, without `PRESERVE` (planted bug) | TypeOK, U1-U4 | **U2 violated**, as planted | 25,364 | 13 | 1 s | |
| `atfinal1` | fix C, first form: finalize writes expand(N+1) and finalize(N+1) as two entries | TypeOK, U1-U4 | holds | 9,525 | 25 | 1 s | |
| `atfinal1np` | same without `PRESERVE` | TypeOK, U1-U4 | holds | 9,525 | 25 | 1 s | |
| `atfinal1lag` | fix C first form, L | TypeOK, U1-U4 | **U1 violated**: a member applies the expansion, not yet the finalize, and rolls back | 8,013 | 10 | 1 s | `out/atfinal1lag.trace.json` |
| `onefinal1lag` | fix C: the finalize entry itself carries the expansion, L | TypeOK, U1-U4 | holds | 127,362 | 26 | 5 s | |
| `onefinal1lagnp` | fix C, L, without `PRESERVE` | TypeOK, U1-U4 | holds | 127,362 | 26 | 4 s | |
| `migrate` | rejected design a: each binary appends its expansion on start, L | TypeOK, U1-U4 | **U1 violated** | 101 | 4 | 1 s | `out/migrate.trace.json` |
| `bingate` | rejected design b: behavior gated on the leader's binary, 2 decisions, no rollbacks | TypeOK, U1-U4 | **U3 violated** | 679 | 8 | 1 s | `out/bingate.trace.json` |
| `clustergate` | behavior gated on the cluster version (as written), 2 decisions | TypeOK, U1-U4 | holds | 8,307 | 22 | 2 s | |
| `report-stale-skip` | fix A, L, expand checked against the leader's last reports; an undecodable entry is skipped | TypeOK, U1-U4 | **U1 violated** (G1) | 7,808 | 10 | 2 s | `out/report-stale-skip.trace.json` |
| `report-actual-skip` | same, checked against true binaries | TypeOK, U1-U4 | **U1 violated** (G1) | 1,310 | 7 | 1 s | `out/report-actual-skip.trace.json` |
| `report-stale-halt` | stale reports; a member halts at an entry it cannot decode | TypeOK, U1-U4 | holds | 323,118 | 31 | 11 s | |
| `report-actual-halt` | true binaries; halt | TypeOK, U1-U4 | holds | 634,506 | 27 | 22 s | |
| `lag-nocatch-halt` | fix C, L, 2 decisions; a lagging member may lead | TypeOK, U1-U4 | **U4 violated** (G3) | 56,053 | 10 | 3 s | `out/lag-nocatch-halt.trace.json` |
| `lag-catch-skip` | fix C, L, leader fully applied; undecodable entries skipped | TypeOK, U1-U4 | **U1 violated** (G3) | 20,379 | 10 | 2 s | `out/lag-catch-skip.trace.json` |
| `lag-catch-halt` | fix C, L, leader fully applied; halt at undecodable entries | TypeOK, U1-U4 | holds | 1,309,998 | 30 | 37 s | |
| `lag-catch-skip-u34` | as `lag-catch-skip`, checking only U3 and U4 | TypeOK, U3, U4 | **U4 violated** (G3) | 39,744 | 11 | 3 s | `out/lag-catch-skip-u34.trace.json` |
| `steps-lower` | releases 0 to 2, fix C, start check as written | TypeOK, U1-U4 | **U1 violated** (G5): 0 to 1 to 2 before finalize of 1 | 17 | 3 | 1 s | `out/steps-lower.trace.json` |
| `skip-lower` | same, an upgrade may jump two releases | TypeOK, U1-U4 | **U1 violated** (G5) | 7 | 2 | 0 s | |
| `skip-window` | jumps allowed; a binary refuses to start above cluster version + 1 | TypeOK, U1-U4 | holds | 428,619 | 36 | 13 s | |
| `agent-ahead` | releases 0 to 2, 2 agents, fix C, window; agents upgrade to the newest member image | TypeOK, U1-U5 | **U5 violated** (G9) | 13,349 | 10 | 1 s | `out/agent-ahead.trace.json` |
| `two-binary` | as `two-cluster`, agents checked against the leader's binary | + SupportedAssignable | **SupportedAssignable violated** (G7) | 12,783 | 12 | 1 s | `out/two-binary.trace.json` |
| `two-cluster` | releases 0 to 2, 2 agents, 2 assignments, fix C, window for members and agents, agents checked against the cluster version; member symmetry, no row writes | TypeOK, U1-U5, SupportedAssignable | holds | 1,712,805 | 44 | 138 s | |
| `away-asis` | `two-cluster` with a2 able to go away and rejoin once | TypeOK, U1-U5 | **U5 violated** (G6) | 5,609,087 | 31 | 283 s | `out/away-asis.trace.json` |
| `away-recheck` | same; the agent checks its version against the cluster version before taking work | TypeOK, U1-U5 | holds | 7,466,779 | 47 | 363 s | |
| `restore-member-nocatch` | releases 0 to 1, fix C, L but no rollbacks, 2 decisions, 1 write; a member restored from an old backup and image; leader need not be caught up | TypeOK, U1-U4 | **U4 violated** (G4, via G3) | 56,957 | 10 | 5 s | `out/restore-member-nocatch.trace.json` |
| `restore-member` | same, leader caught up and halt at undecodable entries | TypeOK, U1-U4 | holds | 726,279 | 27 | 27 s | |
| `restore-store` | same bounds, no lag; the store restored to an earlier log prefix | TypeOK, U1-U4 | **U3 violated** (G4) | 18,619 | 17 | 2 s | `out/restore-store.trace.json` |
| `restore-store-fix` | same; the restore re-applies finalize entries up to the highest cluster version reached | TypeOK, U1-U4 | holds | 27,027 | 25 | 2 s | |
| `live-probe` | releases 0 to 2, 2 agents, a2 may go away; 1 rollback, no writes or assignments; probe | NoFinalizeWithAway | **violated**, as expected: finalize of 2 with a2 away on 0 (Q3) | 83,316 | 22 | 3 s | `out/live-probe.trace.json` |
| `live-noreinstall` | same, `LiveSpec`, property `<>(cluster version = 2)` | EventuallyFinal | **violated** (G8) | 122,541 | 36 | 23 s | `out/live-noreinstall.trace.json` |
| `live-reinstall` | same, an operator may reinstall a halted member (fair) | EventuallyFinal | holds | 277,890 | 37 | 93 s | |

## The rejected designs

**(a) Each binary migrates the seed on start** (`migrate`, 4 states deep). The ADR's reason holds, and the model needs no second member to show it:

1. All three members run release 0. m1 is the leader.
2. m1 restarts on release 1. On start it appends `expand(1)`: the layout gains f1.
3. m1 applies it. Its tables now have f1.
4. m1's health check fails and it rolls back automatically to release 0, which starts on a layout holding f1, a field it does not know. U1 is violated. Had the change been a contraction, the other members on release 0 would also have lost f0 at step 3.

**(b) Behavior gated on the binary** (`bingate`, 8 states deep, no rollback needed):

1. All members on release 0. m1 leads.
2. m1 restarts on release 1 (the rollout's first member).
3. m1 decides with release 1's behavior: `decide(1)`.
4. to 6. Every member applies it.
7. Leadership moves to m2, still on release 0.
8. m2 decides with release 0's behavior: `decide(0)`. The controllers' behavior has flipped back. U3 is violated.

With the gate on the cluster version as written (`clustergate`), U3 holds.

## The rollback-before-finalize problem (G2)

The ADR says rollback is automatic "until finalize", and that expansions are written "once every control-plane member runs N+1 and before finalize". Together these put a release-0 binary on an expanded layout. `asis1`, 12 states deep:

1. All members on release 0; m2 leads.
2. to 7. Each member restarts on release 1 and reports it.
8. The leader sees every member on release 1 and appends `expand(1)`.
9. to 11. Every member applies it: their tables have f1.
12. m1's health check fails and it rolls back to release 0. Its start check compares the cluster version it recorded (0) with its binary (0) and passes. Release 0 now runs on tables with f1, a field it cannot decode. U1 is violated.

Three fixes were tested, each with and without the clause "an N leader preserves fields it does not understand" (`PRESERVE`), and each with lagging members.

| Fix | Holds? | Rollbacks that become impossible | What an operator sees | Is `PRESERVE` needed? |
|---|---|---|---|---|
| A. `refuse`: an N binary refuses to start once its log holds expand(N+1), and halts at that entry if it reaches it later | yes (`refuse1`, `refuse1lag`) | every rollback after the expand entry. The point of no return for binaries moves from finalize to expand. | A member whose new image fails after the expand entry comes back on its fallback and stops: "refuses to start: the store holds release N+1's expansion; boot release N+1". If all three fail health checks (a bad N+1), the whole control plane is down until an operator boots a fixed N+1 (`refuse1storm`: 14 steps, all three members halted). Finalize is then a step with no rollback meaning of its own. | no (`refuse1np` holds) |
| B. `generic`: expansions are limited to forms an N binary applies without understanding them (a new table, a new nullable column), and N keeps them as opaque columns | yes (`generic1`, `generic1lag`) | none; rollback works until finalize, as the ADR wants | Nothing during the upgrade. The price is in what a release may change: renames, type changes, new constraints and backfilled columns cannot be expansions. | **yes**: without it an N leader drops f1 (`generic1np`, planted bug caught: U2 violated in 17 steps; `generic1lagnp` in 13) |
| C. `atfinal`: there is no separate expand entry; the finalize entry itself applies the expansion | yes (`onefinal1lag`), but only as one entry: written as two adjacent entries, expand then finalize, it fails (`atfinal1lag`: a lagging member applies the expansion, not yet the finalize, rolls back and starts on f1) | none before finalize; all after, exactly as the ADR says | Nothing new. Rollback works until finalize and is refused after it. The N+1 binary must run on N's layout until finalize, which the ADR already requires ("must work at both the previous and the current cluster version until finalize"). | no (`onefinal1lagnp` holds) |

Fix C's further costs, reasoned rather than modelled: N+1 cannot dual-write its new fields before finalize, so any backfill of a new field happens at or after the finalize entry, in the one transaction or in chunks after it (the B3 question of [ADR 0002](../adr/0002-one-revision-per-kind.md) moves there). An expansion that fails to apply is found only at finalize, after which there is no binary rollback; it can be rehearsed in a nested cluster first, as the ADR already proposes. Fix B has a cost the model does not show: when an N leader rewrites f0 and keeps f1 opaque, f1 may now be stale against f0, so N+1 must recompute derived fields at finalize anyway.

**Recommendation: fix C.** It keeps the ADR's promise (automatic rollback until finalize), drops the need for `PRESERVE`, and puts the only layout change before contraction at the single point of no return. The expansion and the finalize must be one log entry.

## Question 3: finalize with an away node

Yes, in the model. `live-probe` reaches cluster version 2 with a2 still on release 0 and away (22 steps: members go to 1, finalize, members go to 2, a2 goes away and is observed unreachable, finalize). Under weak fairness for upgrades, reports, observations, applying entries, finalize and operator reinstall, with the away agent free to stay away for ever, `<>(cluster version = 2)` holds (`live-reinstall`, 277,890 states). It fails only while a member is halted on an older release and nobody reinstalls it (G8). The away agent then gets no work until it upgrades (G6's fix).

## Findings

| Gap | What the ADR says | What the model forced | Smallest fix | Variant and trace |
|---|---|---|---|---|
| G1. Who decides "every member runs N+1" | 0020: the expand entry is "written once every control-plane member runs N+1". | Whatever the leader checks, a member can roll back after the check: with the leader's last reports the rollback lands before the check and is not seen (`report-stale-skip`, 10 steps: m3 reports 1, rolls back to 0, the leader expands on the stale report, m3 applies the entry); with the true binaries it lands just after (`report-actual-skip`, 7 steps). A member that skips an entry it cannot decode then diverges from the log. Both readings hold once a member halts at such an entry (`report-*-halt`). | The leader's check is advisory. Every member checks each version entry as it applies it, and halts at one above its binary. | `report-*`, traces in `out/` |
| G2. Rollback between expand and finalize | 0020: rollback is automatic "until finalize"; expansions are written "before finalize, so no member ever reads a shape its binary does not know". | Both cannot hold. A member rolls back after applying the expansion and release 0 starts on f1 (`asis1`, 12 steps, above). | The finalize entry itself applies the expansion (fix C). Separate entries are not enough when members lag (`atfinal1lag`). | `asis1`, `onefinal1lag` |
| G3. How the fallback image learns finalize has passed | 0020: "The previous binary checks the cluster version before writing anything." | It can only check the version it has applied. A lagging member that rolls back before applying the finalize entry checks 0, leads, and writes as release 0 after finalize (`lag-nocatch-halt`, 10 steps). If it can lead only once fully applied but skips the finalize entry it cannot decode, it still writes as release 0 (`lag-catch-skip-u34`, 11 steps) or diverges (`lag-catch-skip`). Holds with both rules (`lag-catch-halt`, 1.3 M states). | A member records the cluster version durably as it applies a finalize entry; a binary halts at any entry it cannot decode (in particular a finalize above its own release); a member leads only once it has applied the whole log. Version entries use an encoding every release decodes, so "halt" is a decision, not a parse failure. | `lag-*` |
| G4. Restores | 0009: "A store restore starts a new recovery generation." 0020 says nothing about restores. | A member restored from an old backup with an old image is G3 again: it starts on release 0 with cluster version 0 recorded and, if it may lead before catching up, writes after finalize (`restore-member-nocatch`, 10 steps). With G3's rules it halts as it catches up (`restore-member` holds, 726,279 states). A store restored to before finalize lowers the cluster version under binaries that have already switched: `restore-store`, 17 steps: finalize(1), a decision with release 1's behavior, the store is restored to the empty log, every member's recorded cluster version drops to 0, and the next decision uses release 0's behavior again. Release 0 binaries would also be allowed back. | The cluster version is a floor a restore never lowers: restoring to before a finalize re-applies that finalize (with its expansion) on top of the backup as part of the restore (`restore-store-fix` holds). A restore also refuses a member image below the cluster version. | `restore-*` |
| G5. Skipping a release | 0020: "A release that needs a contraction cannot skip the release before it." Nothing enforces it. | Nothing stops a member reaching release 2 before release 1 is finalized, by skipping or simply by two upgrades in a row (`steps-lower`, 3 steps: m1 goes 0 to 1 to 2, and release 2 reads f1, which cluster version 0 lacks). | A binary refuses to start more than one release above the cluster version it has recorded (`skip-window` holds, 428,619 states). The rollout also offers a member only release CV+1. | `steps-lower`, `skip-lower`, `skip-window` |
| G6. An agent away on N through finalize of N+2 | 0020: an away node "does not block finalize ... when it rejoins its agent upgrades before it receives work". | Work assigned before the agent left is still queued for it. `away-asis`, 31 steps: at cluster version 1 the leader assigns work to a2 (on release 0, one behind, allowed); a2 goes away; the leader observes it unreachable and finalizes release 2; a2 rejoins and takes the old assignment while two behind. The finalize check reads observed reachability, which is not in the log, so it cannot be ordered with the assignments. | The agent compares its version with the cluster version, read from a handshake surface that is never contracted, before it takes any work; if it is more than one behind it upgrades first, and its queued work is requeued. | `away-asis`, `away-recheck` |
| G7. "One version behind" what | 0020: "the control plane supports agents one version behind", and finalizing N+2 is refused "while any reachable node" is on N. | Measured against the leader's binary, a leader on release 2 at cluster version 1 refuses agents on 0, which the cluster still supports (`two-binary`, 12 steps). Measured against the cluster version, it holds (`two-cluster`, 1.7 M states, member symmetry). Before finalize of N+2, a binary must therefore serve agents two releases below itself. | "One version behind the cluster version", and say that a binary serves agents down to cluster version minus one, which is two below itself until finalize. | `two-binary`, `two-cluster` |
| G8. Members that are down | 0020: finalize needs "every control-plane member" on N+1; an away node "does not block finalize". | A member can be left halted on its fallback: in `live-noreinstall` m3 reports release 1, rolls back to 0, the leader finalizes release 1 on the stale report, and m3 halts at the finalize entry (safe, by G3's rule). It reports 0 for ever, so finalize of release 2 never happens, though every reachable agent and the other members have upgraded. With a fair operator reinstall it holds (`live-reinstall`). | Say that a member halted on an older release blocks finalize until an operator reinstalls it on the current release or removes it from the control plane, and that the plan for finalize names it. Unlike an away node, it is not skipped, because it holds a copy of the store. | `live-noreinstall`, `live-reinstall` |
| G9 (new). Agents ahead of the cluster version | 0020 says nothing about an agent newer than the cluster version. | An agent upgraded to the newest image any member holds can be two releases ahead of the cluster version, for example when a member was handed release 2 and refused to start; it then reads f1 at cluster version 0 (`agent-ahead`, 10 steps). | An agent, like a member, runs at most cluster version + 1; the agent rollout offers only that. | `agent-ahead` |

## Upgrade timeline

With the recommended rules (fix C, the start window, halt at undecodable entries, agents checked against the cluster version). Under fix C the expand point and the finalize point are one entry, so the plan's "after expand" row merges with "after finalize".

| Log point | Binaries that may run | May roll back to | Agent versions that may receive work | What a fallback image does there |
|---|---|---|---|---|
| Before finalize of N+1 (cluster version N; layout of N) | N, N+1 | N+1 to N, automatically | N-1, N, N+1 | N starts and runs normally |
| After finalize of N+1 (cluster version N+1; the same entry added N+1's fields) | N+1, N+2 | N+2 to N+1 only | N, N+1, N+2 | N refuses to start (recorded cluster version above its release), or halts at the finalize entry if it had not applied it |
| After finalize of N+2 (cluster version N+2; N+2's fields added) | N+2, N+3 | N+3 to N+2 only | N+1, N+2, N+3 | N+1 refuses to start or halts at the entry |
| After N+2's contraction (N's fields removed) | N+2, N+3 | N+3 to N+2 only | N+1, N+2, N+3 | as above; an agent still on N cannot read work and must upgrade before it takes any |

## What could not be verified

- **Raft itself.** Leadership is a variable and the log is the committed log. Membership changes (adding or removing a member, which G8's fix needs) are not modelled.
- **Large chunked migrations** (benchmark B3). An expansion is one entry. Under fix C a long backfill happens at or after finalize; whether it is one transaction or chunks behind one switch is still B3's question.
- **Several kinds changing in one release**, and field contents. Fields are present or absent; a value made stale by an N leader under fix B is reasoned, not modelled.
- **Timing.** No clocks, timeouts or health-check delays; rollback is a nondeterministic step.
- **Real binaries.** No code ran; "halt", "refuse to start" and "record the cluster version" are assumptions about code not yet written.
- **The self-managed agent upgrade path.** Agents upgrade in one step with no rollback of their own.
- **Bounds.** Small: 3 members, at most 2 rollbacks, 1 or 2 writes and decisions, 2 assignments, 1 away period, 1 restore, 14 log entries. The agent variants use member symmetry and no row writes; see the table.

## What this means for the ADRs

### ADR 0020

1. Replace "Expanding changes are applied by one log entry, written once every control-plane member runs N+1 and before finalize, so no member ever reads a shape its binary does not know." with: "Expanding changes are applied by the finalize entry itself, in the same log entry, so no member ever runs a binary older than a layout it has applied. Until finalize, N+1 runs on N's layout. Contracting changes are applied at or after the finalize entry of the next release." (G2, fix C. Fix A, refusing N once the expansion is in the log, moves the point of no return to the expand entry and lets a bad N+1 take the whole control plane down. Fix B, expansions N can apply blindly, keeps rollback but forbids renames, type changes and backfills as expansions and makes the preserve clause load-bearing.)
2. In "Code that reads a core kind must work at both the previous and the current cluster version until finalize, and an N leader preserves fields it does not understand when it writes results", drop the clause after the comma. Under fix C no N binary ever sees an N+1 field (`onefinal1lagnp` holds). Keep the mixed-version test.
3. Replace "The previous binary checks the cluster version before writing anything. If finalize has passed it refuses to start, so a node that boots its fallback image after finalize stops instead of corrupting the store." with: "Every member records the cluster version durably as it applies a finalize entry. A binary refuses to start if that version is above its release or more than one release below it; it halts at any log entry it cannot decode or whose version is above its release; and it becomes leader only once it has applied the whole log. Version entries use an encoding every release can decode. So a node that boots its fallback image after finalize stops, even if it had not yet applied the finalize entry." (G3, G5)
4. After "written once every control-plane member runs N+1" (as reworded), add: "The leader's check of members' releases is advisory, since a member can roll back just after it; each member enforces the rule as it applies the entry." (G1)
5. After "A release that needs a contraction cannot skip the release before it", add: "The start check above enforces it, and the rollout offers a member only the release after the cluster version." (G5)
6. Replace "the control plane supports agents one version behind" with "the control plane supports agents one version behind the cluster version, so until finalize a binary serves agents two releases below itself; an agent, like a member, runs at most one release above the cluster version." (G7, G9)
7. Replace "when it rejoins its agent upgrades before it receives work" with "before an agent takes any work, including work queued before it left, it compares its release with the cluster version through a handshake that is never contracted; if it is more than one release behind, it upgrades first and its queued work is requeued. The finalize check reads observed reachability, so it cannot by itself keep work from a node that returns." (G6)
8. Add: "A control-plane member halted on an older release is not away: it blocks finalize until an operator reinstalls it on the current release or removes it from the control plane, and the finalize plan names it." (G8)
9. Add: "A restore never lowers the cluster version. Restoring the store to before a finalize re-applies that finalize, with its expansion, as part of the restore; a member is never restored onto an image older than the cluster version." (G4)

### ADR 0009

- After "A store restore starts a new recovery generation.", add: "It keeps the cluster version: finalize entries after the backup point are re-applied by the restore ([ADR 0020](../adr/0020-upgrades-expand-finalize-contract.md))." (G4, `restore-store`)
- In "The log entry format is part of the design", add: "Version entries (finalize, contraction) use an encoding frozen from the first release, so every binary can read them and halt." (G3)

### ADR 0002

- No sentence is wrong. For core kinds, "expanding first" now means "at the finalize of the release that needs it"; the first Consequence could say so in a parenthesis.

### ADR 0028

- No change. The model confirms that observations outside the log cannot order the finalize check against assignments; G6's fix puts the check on the agent instead.

### docs/design.md

- "The control plane itself", bullets "Expand, finalize, contract" and "Versions overlap by one" repeat ADR 0020's wording and need the same changes (1, 6 and 7 above).

## How to rerun

```sh
cd experiments/upgrade-model
./run.sh                    # every variant, one line each; about 15 minutes on the laptop
./run.sh asis1 onefinal1lag # only the named variants
python3 trace.py out/asis1.trace.json   # a counterexample as numbered steps
```

The last full rerun (40 variants, about 13 minutes) is in `out/runall.txt`; every variant gave its expected result. `run.sh` holds every variant's settings; `mkcfg.sh` writes the `MC_*.cfg` files from them; `tlc.sh` runs one, waiting while two TLC runs are already going on the laptop.

## Independent verification

Done on 2026-12-08 by a verifier who did not write the model. Everything ran in a copy (`experiments/.verify/upgrade-model/`, jar path fixed there only) on the laptop, TLC as above, `-workers 2` for the rerun and `-workers 1` for probes and mutants. The scripts worth keeping are in `experiments/upgrade-model/verify/`: `UpgradeV.tla` (reachability probes, a module that extends `Upgrade`), `probe.sh`, `mutate.py`, `muts.sh` and `extra.sh`. The original model was not changed. The kept scripts expect the layout of the copy (`probe.sh` and `mutate.py` read `../Upgrade.tla` and `../MC_*.cfg`, and the jar three levels up), so run them from a copy laid out as `experiments/.verify/upgrade-model/{vac,mut}/`. Their outputs are kept beside them (`rerun.txt`, `batch1.txt`, `batch2.txt`, `muts.txt`, `extra.txt`).

### 1. Rerun

`./run.sh` in the copy, all 40 variants, about 14 minutes. **Every variant gave the result and depth the table above states.** Distinct-state counts match exactly for every passing run and for every violation within the few per cent the note allows (violations stop part-way through a level with two workers).

| Variant | Note | Rerun | Match |
|---|---|---|---|
| `asis1` | U1 violated, 4,056, depth 12 | U1 violated, 4,291, 12 | yes |
| `refuse1`, `refuse1np` | holds, 10,989, 26 | holds, 10,989, 26 | yes |
| `generic1` | holds, 11,754, 26 | holds, 11,754, 26 | yes |
| `generic1np` | U2 violated, 7,555, 17 | U2 violated, 7,572, 17 | yes |
| `atfinal1`, `atfinal1np` | holds, 9,525, 25 | holds, 9,525, 25 | yes |
| `refuse1lag` | holds, 323,118, 31 | holds, 323,118, 31 | yes |
| `generic1lag` | holds, 372,090, 31 | holds, 372,090, 31 | yes |
| `generic1lagnp` | U2 violated, 25,364, 13 | U2 violated, 25,333, 13 | yes |
| `atfinal1lag` | U1 violated, 8,013, 10 | U1 violated, 8,016, 10 | yes |
| `onefinal1lag`, `onefinal1lagnp` | holds, 127,362, 26 | holds, 127,362, 26 | yes |
| `refuse1storm` | SomeoneRuns violated, 2,347, 14 | violated, 2,356, 14 | yes |
| `migrate` | U1 violated, 101, 4 | U1 violated, 115, 4 | yes |
| `bingate` | U3 violated, 679, 8 | U3 violated, 682, 8 | yes |
| `clustergate` | holds, 8,307, 22 | holds, 8,307, 22 | yes |
| `report-stale-skip` / `report-actual-skip` | U1 violated, depth 10 / 7 | U1 violated, 10 / 7 | yes |
| `report-stale-halt` / `report-actual-halt` | holds, 323,118 / 634,506 | holds, 323,118 / 634,506 | yes |
| `lag-nocatch-halt` | U4 violated, 10 | U4 violated, 54,992, 10 | yes |
| `lag-catch-skip` | U1 violated, 10 | U1 violated, 21,540, 10 | yes |
| `lag-catch-halt` | holds, 1,309,998, 30 | holds, 1,309,998, 30 | yes |
| `lag-catch-skip-u34` | U4 violated, 11 | U4 violated, 41,499, 11 | yes |
| `steps-lower` / `skip-lower` | U1 violated, 3 / 2 | U1 violated, 3 / 2 | yes |
| `skip-window` | holds, 428,619, 36 | holds, 428,619, 36 | yes |
| `agent-ahead` | U5 violated, 13,349, 10 | U5 violated, 12,406, 10 | yes (the author's own `out/runall.txt` says depth 9; the rerun gives 10) |
| `two-binary` | SupportedAssignable violated, 12 | violated, 12,947, 12 | yes |
| `two-cluster` | holds, 1,712,805, 44 | holds, 1,712,805, 44 (83 s) | yes |
| `away-asis` | U5 violated, 5,609,087, 31 | U5 violated, 5,607,288, 31 | yes |
| `away-recheck` | holds, 7,466,779, 47 | holds, 7,466,779, 47 (308 s) | yes |
| `restore-member-nocatch` | U4 violated, 10 | U4 violated, 62,482, 10 | yes |
| `restore-member` | holds, 726,279, 27 | holds, 726,279, 27 | yes |
| `restore-store` | U3 violated, 17 | U3 violated, 19,226, 17 | yes |
| `restore-store-fix` | holds, 27,027, 25 | holds, 27,027, 25 | yes |
| `live-probe` | probe violated, 22 | violated, 83,990, 22 | yes |
| `live-noreinstall` | EventuallyFinal violated, 122,541, 36 | violated, 122,541, 36 | yes |
| `live-reinstall` | holds, 277,890, 37 | holds, 277,890, 37 | yes |

### 2. Is the model vacuous?

Each probe in `UpgradeV.tla` is a state invariant that should be violated if the risky situation is reachable. "Reached" means TLC violated it; "never" means the full state space was explored and it never happened, so the invariant guarding that risk is vacuous in that variant. All runs use the variant's own configuration.

| Probe (risky situation) | Reached in | Never reached in |
|---|---|---|
| a member rolls back | every variant probed | |
| a member's binary is older than the layout it applied (running or halted) | all G2 variants, `report-*-halt`, `skip-window`, `two-cluster` | |
| the leader's binary is older than another member's | all probed | |
| finalize is reached (of 1; of 2 in `skip-window`, `two-cluster`) | all probed | |
| N+1 writes a row before finalize | all G2 variants | |
| **an N binary writes a row after a row holding f1 (the U2 risk)** | `generic1`, `generic1lag` | `refuse1`, `refuse1np`, `refuse1lag`, `atfinal1`, `atfinal1np`, `onefinal1lag`, `onefinal1lagnp`, `report-*-halt` |
| **any controller decision** | `clustergate`, `lag-*`, `restore-*` | every G2 variant, `report-*`, `two-cluster` (MaxDecides = 0) |
| **a running leader on a binary below a behavior already decided, or with a recorded cluster version below it (the U3 risk)** | `restore-member` (binary below, but it cannot act until caught up) | `clustergate`, `lag-catch-halt`, `restore-store-fix` |
| a running member below the cluster version (U4 risk) | `generic1`, `atfinal1`, all lag variants, `skip-window`, `restore-member`, `two-cluster` (each only transiently, before it applies the finalize and halts) | `refuse1`, `refuse1np` |
| such a member is the leader | `generic1lag`, `onefinal1lag`, `lag-catch-halt`, `restore-member` (blocked by catch-up) | `refuse1`, `generic1`, `atfinal1` |
| a store restore; a restore after behavior 1 | `restore-member`, `restore-store-fix` | |
| an agent receives work; while one behind | `two-cluster`, `away-recheck` | |
| contraction | `skip-window`, `two-cluster`, `away-recheck` | |
| an agent is away at cluster version 2; an agent two behind with work queued; the same agent back and reachable | `away-recheck` | |
| **any row with f1** | G2 variants | `two-cluster` (MaxWrites = 0) |
| an agent above cluster version + 1 | | `two-cluster` (AGENTWIN on, as intended) |

What this means:

- **U3 (`NoFlipBack`) is vacuous in every variant whose table row says "U1-U4" except `clustergate`, `lag-*` and `restore-*`.** `MaxDecides` defaults to 0, so the G2 variants, the `report-*` variants, `skip-window` and all agent variants append no decision at all. Even where decisions exist, in the passing runs the dangerous state (a leader that can act with a cluster version below a behavior already used) is never reached: catch-up makes U3 hold by construction. U3 is a real test only in the failing runs. I confirmed it bites there: `lag-nocatch-halt` checked for U3 alone is violated in 12 steps (a lagging N+1 member becomes leader and decides at behavior 0 after `decide(1)`), and `clustergate` with lag and no catch-up is violated in 12 steps. The note should say U3 was checked in `bingate`, `clustergate`, `lag-*` and `restore-*` only.
- **U2 (`NoLostField`) is vacuous under fixes A and C** (no N binary ever writes after an f1 row). `refuse1np`, `atfinal1np` and `onefinal1lagnp` holding therefore shows nothing that is not true by construction. The conclusion "PRESERVE is not needed under A and C" is right, but its evidence is the probe, not the passing run. U2 is a real test only under fix B.
- **U4 (`NoOldWrite`) is vacuous without `LAG`**: old binaries exist after finalize only until they apply the entry and halt, and `Quiet` stops anyone else acting meanwhile. It is real in the lag and restore variants.
- **The agent variants (`two-*`, `away-*`) leave U2 and U3 untested** (no writes, no decisions), and U4 is effectively untested too (no lag, so no old member can act after finalize). What they do test: U1 with rollbacks across two releases and the contraction, and U5. Member symmetry is sound here (the model and every invariant treat members alike).

### 3. Mutation

One planted bug at a time, in a copy of `Upgrade.tla`, on the variant named (`mut/muts.sh`).

| # | Planted bug | Base variant | Result | Verdict |
|---|---|---|---|---|
| M1 | rollback after fix C's point of no return (start check skipped on rollback) | `onefinal1lag` | U1 violated, depth 10 | caught |
| M1b | fix A: rollback ignores the "log holds expand(N+1)" check | `refuse1lag` | U1 violated, 10 | caught |
| M2 | the start check drops "recorded cluster version above my release" | `onefinal1lag` | U1 violated, 10 | caught |
| M2b | the start check drops the window | `skip-window` | U1 violated, 2 | caught |
| M3 | finalize proceeds with a member not on N+1 | `onefinal1lag` | **holds** (455,190 states) | not caught by any safety invariant: halting at the finalize entry makes the members check irrelevant to safety. Only liveness (G8) sees it |
| M3b | finalize ignores reachable agents two behind | `two-cluster` | U5 violated, 26 | caught |
| M4 | fix C split as finalize then expand (two entries) | `atfinal1lag` | U1 violated, 9 | caught |
| M4b | same, no lag | `atfinal1` | U1 violated, 9 | caught (fails even without lag, unlike expand-then-finalize) |
| M5 | fix B: N preserves unknown fields from a one-entry-stale copy of the row | `generic1lag` | U2 violated, 13 | caught |
| M5b | fix B: N drops unknown fields | `generic1` | U2 violated, 17 | caught |
| M5c | fix C: N drops unknown fields | `onefinal1lag` | holds | correct, nothing to drop (see U2 above) |
| M6 | the leader assigns work to an agent two behind the cluster version | `two-cluster` | **holds** (1,712,805) | not caught: the finalize check already keeps every reachable agent within one, so the assign check is never load-bearing |
| M6b | same | `away-recheck` | **holds** (7,500,487) | not caught: the agent's own recheck makes the assign check redundant here too |
| M7 | contraction at cluster version 1 instead of 2 | `two-cluster` | U5 violated, 19 | caught, through an agent on release 0 |
| M7b | same, no agents | `skip-window` | **holds** (800,985) | not caught: by `Needs`, members never read f0 at cluster version 1, so U1 cannot see a premature contraction |
| M8 | restore fix re-applies expansions but not finalize entries | `restore-store-fix` | U3 violated, 17 | caught |
| M9 | drop "the leader checks the cluster version before writing" | `lag-catch-halt` | **holds** | not caught: halting plus catch-up already make it redundant |
| M12 | fix B at releases 0 to 2: a release-1 leader drops f2 | `x-generic2-window` | **holds** (951,126) | not caught: U2 tracks only f1 |

Too weak, therefore: **U2** watches only f1, so it says nothing about N+1 dropping N+2's field; **U1** cannot see a contraction that comes too early unless agents are modelled; no safety invariant states "finalize does not strand a member" (M3), so the leader's member check is unconstrained; the assign-time agent check (M6) and the ADR's own "checks the cluster version before writing" (M9) are redundant in the model, which means the note's fixes rest entirely on halting and catch-up.

### 4. Faithfulness to ADR 0020

The headline sentences are both there, word for word: "Until finalize, an upgrade can be rolled back automatically" and "Expanding changes are applied by one log entry, written once every control-plane member runs N+1 and before finalize, so no member ever reads a shape its binary does not know". Together they do let an N binary start on a layout holding N+1's expansion, and no sentence forbids the rollback. The claim in the second sentence, "no member ever reads a shape its binary does not know", is false as written. That part of G2 is confirmed.

But `asis1` is not a fair reading of the whole ADR. Two sentences show the ADR expects N to run beside N+1's fields: "Release N+1 makes only compatible, expanding changes" and "an N leader preserves fields it does not understand when it writes results". Fields that only an N+1 binary could have written can reach an N leader only through rollback or leadership moving to an N member after the expansion, so the preserve clause exists precisely for the case `asis1` reports. `asis1` models "compatible" as nothing (`Decodable(expand(1), 0)` is false and `KnownShape` forbids any unknown field), which makes it a strawman of the ADR's intent. The fair reading of the ADR is fix B, and fix B holds (`generic1`, `generic1lag`, and at releases 0 to 2 `x-generic2-window`, 951,126 states, which the author did not run). The finding should read: the ADR's justification is wrong, and "compatible" is undefined; once it is defined as "an N binary applies and keeps it without understanding it", the ADR as intended holds. It is not "As written, ADR 0020 breaks U1" without qualification.

The gaps one by one:

| Gap | Real consequence of the ADR as written? | Smallest fix sufficient in the model? |
|---|---|---|
| G1 | Partly. The violations need `APPLYUNKNOWN = skip`, which no sentence implies; with halt (the natural reading) the leader's check is irrelevant to safety, as M3 shows. "Advisory" is right. | yes (`report-*-halt`) |
| G2 | The contradiction is real; "breaks U1 as written" is overstated (above). | A, B and C all hold at releases 0 to 1; A and B also hold at 0 to 2 (`x-refuse2-window` 782,049 states, `x-generic2-window` 951,126). Fix C at 0 to 2 with lagging members, and B likewise, ran 10 minutes without a violation (about 19 M and 23 M distinct states, depth 29 and 23) and did not finish |
| G3 | Yes. A leader acting on a log it has not applied is a real implementation choice; the rule "lead only when caught up" is standard Raft practice (a new leader applies through its commit index before serving), so it is a clarification more than a design gap. The catch-up rule also protects U3, not only U4 (shown above). | yes (`lag-catch-halt`) |
| G4 (member) | Yes, it is G3 again. | yes |
| G4 (store) | The counterexample is real, but U3 "never flips back, even across a restore" is a requirement the ADRs do not state. Restoring to before finalize is going back in time on purpose; re-applying finalize on top of the backup makes the restore not a restore. Keeping the cluster version as a floor is one defensible policy; the other is "a restore to before finalize requires booting binaries that support that cluster version, and the recovery generation tells nodes". The note should present it as a policy choice. | yes (`restore-store-fix`; M8 confirms the finalize re-application is what matters) |
| G5 | Yes. Nothing enforces "cannot skip a release". | yes (`skip-window`) |
| G6 | **Overstated.** The ADR says "when it rejoins its agent upgrades before it receives work". `away-asis` lets the agent take queued work without upgrading, which breaks that sentence, so it models less than the ADR. The useful content is that the check must sit on the agent's side (or be ordered in the log), because the leader's finalize check reads observations. The fix is the ADR's own sentence made mechanical. | yes (`away-recheck`) |
| G7 | Mostly a clarification. The ADR's own "the plan for finalizing N+2 lists every node whose agent is still on N" already implies agents two below the newest binary. `SupportedAssignable` is a probe, not a safety property. | yes |
| G8 | Yes (liveness). | yes (`live-reinstall`) |
| G9 | Real but depends on a modelling choice (agents upgrade to the newest member image, and the rollout may hand a member release 2 at cluster version 0). | yes |

### 5. The recommendation

What each fix forbids an operator:

- **A (refuse)**: any rollback after the expand entry. A bad N+1 that fails health checks after expanding takes the whole control plane down (`refuse1storm`). The worst of the three.
- **B (generic)**: expansions that N cannot carry blindly (renames, type changes, new constraints). Under ADR 0002's own discipline these are already split into "add new" (an expansion) and "drop old" (a contraction), so the restriction costs little. B makes PRESERVE load-bearing (M5 and M5b are caught only because U2 exists, and U2 is too weak beyond f1, M12), and values N rewrites can leave N+1's derived fields stale, so finalize must recompute rows written by N after the expansion.
- **C (expansion in the finalize entry)**: any use of the new layout before the point of no return. No dual-write, no backfill before finalize.

Variants where C fails, not run by the author:

- **A backfill too large for one entry.** C has two choices. Put the whole backfill in the finalize entry, which moves B3's large-transaction problem into the one entry that cannot be rolled back. Or split it after finalize, which is M4: as soon as finalize is applied, N+1 at the new cluster version reads a field the layout or rows do not yet have. M4b shows that this fails even without lagging members (U1 violated in 9 steps). A chunked backfill under C needs a second switch after finalize, which is the expand/finalize split again. Under B the backfill runs in chunks before finalize, while rollback still works. This is the strongest argument against C as the general rule.
- **A member that has applied finalize boots its fallback image.** Safe under C: it refuses to start (the probe "binary older than its layout" is reached in `onefinal1lag` only with the member halted, and M1 and M2 show the start check is what makes this safe).
- **N+1 on N's layout for the whole window.** Safe in the model; the cost is only the backfill problem above.
- **An expansion that fails to apply.** The note says C finds this "only at finalize, after which there is no binary rollback". That overstates it. Under ADR 0009 the leader evaluates a changeset before proposing it, so a failing expansion is a refused finalize and rollback still works. What C cannot catch before the point of no return is N+1 misbehaving on the new layout.

My pick: **B, defined precisely, with C's rule for the switch.** It is what the ADR already intends ("compatible, expanding changes"; the preserve clause). It is the only fix that lets a large backfill run before the point of no return. And at two releases it holds where the author tested only C. The precise version: an expansion is limited to forms every N binary applies as opaque columns or tables, through a layout-entry encoding frozen from the first release; N preserves them; reads of the new fields are gated on the cluster version; finalize recomputes any N+1-derived field on rows an N binary wrote after the expansion. C is acceptable, and simpler, if benchmark B3 shows a realistic backfill fits in one entry. Choose C over B only on that evidence. Either way, drop A.

### Claims that are overstated, unfaithful or wrong

1. "As written, ADR 0020 breaks U1" (In short, G2). Overstated: `asis1` ignores "compatible" and the preserve clause; the ADR's intended design is fix B, which holds. The real defect is the false justification "so no member ever reads a shape its binary does not know" and the undefined word "compatible".
2. Results table: "Invariants checked TypeOK, U1-U4" for the G2, `report-*` and `skip-*` variants. U3 is vacuous there (no decisions), U2 is vacuous under A and C, and U4 is vacuous without lag. See section 2.
3. "Is PRESERVE needed? no (`refuse1np` holds)", and the same for C. The conclusion is right but the evidence is vacuous: no N binary ever writes after an f1 row under A or C.
4. G6 "as written" (`away-asis`) models less than the ADR's own sentence, which already requires the agent to upgrade before receiving work.
5. G1's violations rely on `skip`, a reading no sentence suggests. With halt, the leader's check is not needed for safety at all (M3).
6. G4's store-restore fix is presented as forced. It is one policy among at least two, and U3 across a restore is a new requirement.
7. Fix C's cost "an expansion that fails to apply is found only at finalize". The leader evaluates before proposing, so a failure to apply is a refused finalize, not a stuck cluster.
8. Fix C is recommended without a run at two releases with lagging members (mine did not finish in 10 minutes) and without considering that a chunked backfill splits the entry again (M4b).
9. Minor: the author's own `out/runall.txt` gives `agent-ahead` depth 9; the note says 10, and the rerun gives 10.

### Corrected ADR 0020 sentences (differences from the note's list)

- Instead of the note's item 1 (fix C): "Expanding changes are limited to forms every N binary applies and keeps without understanding them, such as a new table or a new nullable column, encoded so that every release can apply them. They are applied by one log entry, written once every control-plane member runs N+1 and before finalize. An N binary that rolls back after that entry runs on a layout with columns it does not know, which it keeps. Reads of the new fields turn on only at the finalized cluster version, and finalize recomputes N+1's derived fields on any row an N binary wrote after the expansion." (If B3 shows backfills fit in one entry, the note's fix C sentence is an acceptable alternative.)
- Keep the preserve clause the note's item 2 drops: under B it is load-bearing.
- Item 7 (G6): keep the ADR's sentence and add only the mechanism: "the agent itself checks its release against the cluster version, through a handshake that is never contracted, before it takes any work, including work queued before it left."
- Item 9 and the ADR 0009 change (G4): state the floor as a choice: "A restore to before a finalize either re-applies that finalize or requires every member to boot a binary that supports the restored cluster version; the restore's plan says which."
- Items 3, 4, 5, 6 and 8 stand as written.
