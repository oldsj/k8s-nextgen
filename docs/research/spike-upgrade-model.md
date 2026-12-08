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

## Setup

- The laptop: an 8-core Apple M2 with 24 GB, macOS, on a light load. TLC 2026.12.06 (`tla2tools.jar`, installed by the fencing-model track) on Temurin Java 25.0.4. Every run uses `-workers 2 -deadlock`, a 6 GB heap, and a 10-minute box. At most two TLC runs on the laptop at a time.
- Bounds (unless a row says otherwise): 3 members, releases 0 to 1 without agents or 0 to 2 with 2 agents, 1 or 2 rollbacks, 2 row writes, 0 or 2 controller decisions, 2 assignments, 1 away-and-rejoin, 1 restore, log length at most 14. All bounds are in action guards, none in a `CONSTRAINT`.
- Commands: `./mkcfg.sh NAME "INVARIANTS" KEY=VALUE...` writes `MC_NAME.cfg`; `./tlc.sh NAME` runs it; `python3 trace.py out/NAME.trace.json` prints a counterexample as numbered steps; `./run.sh` reruns every variant.

## Model

- **Raft is solved.** The log is the committed log. Any member that has not halted can lead. Members apply the log in order; with `LAG` a member's applied index trails the log while others act, without it every member applies each entry before anything else happens. Membership changes are not modelled.
- **Shapes are fields.** f0 is what release 0 needs, release 1's expansion adds f1, release 2's adds f2, and release 2's contraction removes f0. `Known(v)` is what binary v can decode (f0..fv). `Needs(v, cv)` is what binary v reads at cluster version cv: v0 reads f0; v1 reads f0 below cluster version 1 and f1 from it; v2 reads f1 below 2 and f1 and f2 from it. Agents read work the same way. This leaves out the content of migrations and backfills.
- **Row results, never re-run.** A row write records the fields the leader wrote. The leader writes every field it knows that the layout has, plus, with `PRESERVE`, the current row's fields it cannot decode. Replicas apply entries; they never recompute.
- **Version entries.** Each entry records the binary that wrote it. Each member keeps `localCV`, the cluster version it recorded as it applied finalize entries. An entry a binary cannot decode either halts it (`halt`) or is skipped (`skip`). `FROZEN` makes finalize entries decodable by every binary.
- **Observations are outside the log** ([ADR 0028](../adr/0028-evidence-outcomes-and-watches.md)): the leader's view of each member's binary (`reported`) and of each agent's version and reachability (`seen`) are refreshed by their own actions and are stale in between.
- **The invariants are checked by ghosts** set when an entry is appended: U2 a write without f1 after one with f1; U3 a decision with a lower behavior version than one before it; U4 an entry by a binary below the highest cluster version ever finalized; U5 an agent receiving work while more than one version behind the cluster version or needing a field the layout lacks. The "ever" ghosts survive a store restore on purpose: they are what nodes and users outside the store have already seen.

## Results

Every run used `-workers 2`. "U1" below is `KnownShape` plus `NoDivergence` (a member's tables match the log prefix it has applied). `L` marks runs with lagging members (`LAG`), 2 rollbacks and 1 operator reinstall; the others apply each entry on every member before anything else happens and allow 1 rollback.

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
| `bingate` | rejected design b: behavior gated on the leader's binary, 2 decisions | TypeOK, U1-U4 | **U3 violated** | 1,250 | 8 | 1 s | `out/bingate.trace.json` |
| `clustergate` | behavior gated on the cluster version (as written), 2 decisions | TypeOK, U1-U4 | holds | 8,307 | 22 | 2 s | |
| `report-stale-skip` | fix A, L, expand checked against the leader's last reports; an undecodable entry is skipped | TypeOK, U1-U4 | **U1 violated** (G1) | 7,808 | 10 | 2 s | `out/report-stale-skip.trace.json` |
| `report-actual-skip` | same, checked against true binaries | TypeOK, U1-U4 | **U1 violated** (G1) | 1,310 | 7 | 1 s | `out/report-actual-skip.trace.json` |
| `report-stale-halt` | stale reports; a member halts at an entry it cannot decode | TypeOK, U1-U4 | holds | 323,118 | 31 | 11 s | |
| `report-actual-halt` | true binaries; halt | TypeOK, U1-U4 | holds | 634,506 | 27 | 22 s | |
| `lag-nocatch-halt` | fix C, L, 2 decisions; a lagging member may lead | TypeOK, U1-U4 | **U4 violated** (G3) | 56,053 | 10 | 3 s | `out/lag-nocatch-halt.trace.json` |
| `lag-catch-skip` | fix C, L, leader fully applied; undecodable entries skipped | TypeOK, U1-U4 | **U1 violated** (G3) | 20,379 | 10 | 2 s | `out/lag-catch-skip.trace.json` |
| `lag-catch-halt` | fix C, L, leader fully applied; halt at undecodable entries | TypeOK, U1-U4 | holds | 1,309,998 | 30 | 37 s | |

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

## Findings

| Gap | What the ADR says | What the model forced | Smallest fix | Variant and trace |
|---|---|---|---|---|
| G1. Who decides "every member runs N+1" | 0020: the expand entry is "written once every control-plane member runs N+1". | Whatever the leader checks, a member can roll back after the check: with the leader's last reports the rollback lands before the check and is not seen (`report-stale-skip`, 10 steps: m3 reports 1, rolls back to 0, the leader expands on the stale report, m3 applies the entry); with the true binaries it lands just after (`report-actual-skip`, 7 steps). A member that skips an entry it cannot decode then diverges from the log. Both readings hold once a member halts at such an entry (`report-*-halt`). | The leader's check is advisory. Every member checks each version entry as it applies it, and halts at one above its binary. | `report-*`, traces in `out/` |
| G2. Rollback between expand and finalize | 0020: rollback is automatic "until finalize"; expansions are written "before finalize, so no member ever reads a shape its binary does not know". | Both cannot hold. A member rolls back after applying the expansion and release 0 starts on f1 (`asis1`, 12 steps, above). | The finalize entry itself applies the expansion (fix C). Separate entries are not enough when members lag (`atfinal1lag`). | `asis1`, `onefinal1lag` |
| G3. How the fallback image learns finalize has passed | 0020: "The previous binary checks the cluster version before writing anything." | It can only check the version it has applied. A lagging member that rolls back before applying the finalize entry checks 0, leads, and writes as release 0 after finalize (`lag-nocatch-halt`, 10 steps). If it can lead only once fully applied but skips the finalize entry it cannot decode, it still writes as release 0 (`lag-catch-skip-u34`, 11 steps) or diverges (`lag-catch-skip`). Holds with both rules (`lag-catch-halt`, 1.3 M states). | A member records the cluster version durably as it applies a finalize entry; a binary halts at any entry it cannot decode (in particular a finalize above its own release); a member leads only once it has applied the whole log. Version entries use an encoding every release decodes, so "halt" is a decision, not a parse failure. | `lag-*` |
| G7. "One version behind" what | 0020: "the control plane supports agents one version behind", and finalizing N+2 is refused "while any reachable node" is on N. | Measured against the leader's binary, a leader on release 2 at cluster version 1 refuses agents on 0, which the cluster still supports (`two-binary`, 12 steps). Measured against the cluster version, it holds (`two-cluster`, 1.7 M states, member symmetry). Before finalize of N+2, a binary must therefore serve agents two releases below itself. | "One version behind the cluster version", and say that a binary serves agents down to cluster version minus one, which is two below itself until finalize. | `two-binary`, `two-cluster` |
| G9 (new). Agents ahead of the cluster version | 0020 says nothing about an agent newer than the cluster version. | An agent upgraded to the newest image any member holds can be two releases ahead of the cluster version, for example when a member was handed release 2 and refused to start; it then reads f1 at cluster version 0 (`agent-ahead`, 10 steps). | An agent, like a member, runs at most cluster version + 1; the agent rollout offers only that. | `agent-ahead` |
| G5. Skipping a release | 0020: "A release that needs a contraction cannot skip the release before it." Nothing enforces it. | Nothing stops a member reaching release 2 before release 1 is finalized, by skipping or simply by two upgrades in a row (`steps-lower`, 3 steps: m1 goes 0 to 1 to 2, and release 2 reads f1, which cluster version 0 lacks). | A binary refuses to start more than one release above the cluster version it has recorded (`skip-window` holds, 428,619 states). The rollout also offers a member only release CV+1. | `steps-lower`, `skip-lower`, `skip-window` |

## Upgrade timeline

## What could not be verified

## What this means for the ADRs

## How to rerun

```sh
cd experiments/upgrade-model
./run.sh
```
