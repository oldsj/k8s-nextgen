# Upgrade model: plan

Track `upgrade-model`. Results note: `docs/research/spike-upgrade-model.md`. Follow `experiments/OVERNIGHT.md` (where you may write, privacy, one TLC run at a time). The laptop only; no cluster. Before you start, read ADR 0020, ADR 0002 (the first Consequence: expanding first, contracting later), ADR 0009 (replicating row results; a restore starts a new recovery generation), the section "The control plane itself" in `docs/design.md`, and the CONTEXT.md entries Cluster version, Finalize, Migration, Node, Lifecycle (away), Managed node, Self-managed node.

## Questions

1. With three control-plane members upgrading one at a time and leadership moving, automatic rollback of any member to its previous image at any point, two node agents of which one can be away, and two consecutive releases (N to N+1 to N+2), do these hold? U1 no member applies or reads a shape its binary does not know. U2 no field written by N+1 is lost by an N leader. U3 controller behavior never flips back after it has switched. U4 after finalize, no N binary writes. U5 an agent more than one version behind never receives work.
2. The rejected designs: (a) each binary migrates the seed on start (ADR 0020, Considered Options); (b) behavior gated on the binary rather than on the cluster version. Print a counterexample for each.
3. Informally: once every reachable member and agent is upgraded, is finalize eventually possible with an away node present?
4. What does ADR 0020 leave unspecified? Each choice the model forces is a finding. Where the rule as written breaks an invariant, find the smallest change that restores it.

## Tool: TLA+ with TLC (verified for this track, 2026-12-08)

Use the jar the fencing track installed; do not reinstall it. TLC 2026.12.06 on Temurin Java 25.0.4. A smoke spec run from `experiments/admission-model` (same relative jar path as here) with `-workers 3` printed a planted violation as a 3-state trace in 0.4 s, and its passing twin printed `Model checking completed. No error has been found.`

Write `tlc.sh` here. It waits until no other TLC run is going, as OVERNIGHT.md requires:

    #!/bin/sh
    # Usage: ./tlc.sh NAME [MODULE] [EXTRA TLC FLAGS]   checks MC_NAME.cfg against MODULE.tla (default Upgrade), boxed at 10 minutes
    name=$1; mod=${2:-Upgrade}; shift; [ $# -gt 0 ] && shift
    mkdir -p out states
    while pgrep -f tla2tools >/dev/null; do sleep 15; done
    rm -rf "states/$name"
    timeout 600 java -XX:+UseParallelGC -Xmx6g -cp ../fencing-model/tools/tla2tools.jar tlc2.TLC -workers 3 -deadlock "$@" \
      -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" "$mod.tla" > "out/$name.log" 2>&1
    echo "exit=$? $name"
    grep -E "Error:|violated|No error|distinct states|depth of the complete|Finished in|Semantic|Parse|Temporal" "out/$name.log" | head -12

- `-deadlock` turns deadlock checking off. Exit 0 is a pass, 12 an invariant violation, 13 a liveness violation; anything else is a spec or config error, so read the log. Liveness runs need a `PROPERTY` in the cfg and a `SPECIFICATION` with fairness, and no `SYMMETRY`.
- A `CONSTRAINT` or `INVARIANT` in a cfg must name an operator defined in the module. TLC checks invariants on a successor before a `CONSTRAINT` prunes it, so put every bound in the action's guard; the smoke test reported a false violation in a state its constraint had excluded.
- Put `states/` in a `.gitignore` here. `-simulate num=200000` is a last resort and must be labelled as simulation in the note.
- Docs: TLC options at https://github.com/tlaplus/tlaplus/blob/master/general/docs/current-tools.md; syntax and fairness at https://learntla.com. Reading `../fencing-model/Fencing.tla` and `../admission-model/` for idioms is fine; do not edit them.

## Model sketch (one module `Upgrade.tla`, variants by constants)

Level: the committed log is a sequence, and Raft is treated as solved: any up member can lead, and its log is the committed log. Members apply that log in order; `applied[m]` lags only where the variant needs it (`LAG`), otherwise an up member has applied everything. Replicas apply the leader's row results and never re-run a changeset. Releases are 0, 1, 2 (N = 0). Shapes are fields: f0 is what release 0 needs; release 1's expansion adds f1; release 2's adds f2; release 2's contraction removes f0. `Known(v)`: the fields binary v can decode ({f0}, {f0, f1}, {f0, f1, f2}). `Needs(v, cv)`: the fields binary v reads at cluster version cv (v0: f0; v1: f0 below cv 1, f1 from cv 1; v2: f1 below cv 2, f1 and f2 from cv 2). Agents read work in the same way: an agent on 0 needs f0. A binary v carries only release v's expansion and contraction.

Log entries, each recording the binary `wbin` that wrote it: `expand(v)`, `finalize(v)`, `contract(v)`, `write(fields)` (one object's row result), `decide(beh)` (a controller decision and the behavior version it used), `assign(a)` (work for agent a), `admit(a, ver)` (only in the `logged` fix). From any prefix p: `CV(p)` (the highest finalize), `Layout(p)` (fields after the expand and contract entries), `Row(p)` (the fields of the last write).

Variables:
- `log`. Per member: `bin[m]`, `fb[m]` (the fallback image, its previous binary), `up[m]`, `halted[m]` (refused to start, or stopped at an entry), `applied[m]`, `localCV[m]` (the cluster version m recorded durably from what it applied). `leader`.
- `reported[m]`: the leader's view of each member's binary, updated by `Report(m)` and stale in between.
- Per agent: `aver[a]`, `away[a]`, `got[a]` (assignments received). `seen[a]`: the leader's last observation of the agent's version and reachability. Observations are not in the log (ADR 0028).
- Ghosts: counters for the bounds; `f1Written`; `badReceive` (set when an agent receives work against U5).

Actions:
- `Upgrade(m)`: restart m on the next image: `fb[m] := bin[m]`, `bin[m] := bin[m] + 1` (`SKIP`: + 2). One at a time: enabled only when every other member is up. Then the start check.
- `Rollback(m)`: back to `fb[m]` at any point, bounded by `MaxRollbacks`. Then the start check.
- Start check, `START`: `lower` (as written: refuse when `localCV[m] > bin[m]`); `window` (also refuse when `bin[m] > CV + 1`). With `EXPANDGATE = refuse`, also refuse when the applied log holds `expand(bin[m] + 1)`.
- `ApplyEntry(m)`: apply the next entry. An entry m cannot decode (an `expand(v)` with v above its binary, unless `EXPANDGATE = generic`, where an N binary applies a restricted expansion as opaque columns) is handled by `APPLYUNKNOWN`: `halt` or `skip`. Applying a `finalize(v)` sets `localCV[m]`.
- `Report(m)`. `Lead(m)`: m up and not halted; with `CATCHUP`, only once `applied[m] = Len(log)`.
- `Expand(v)`, by the leader: `bin[leader] = v`, `CV(log) = v - 1`, no `expand(v)` yet, and every member's `reported` (or, with `REPORT = actual`, its `bin`) is at least v. `EXPANDBY = start` (rejected design a): each binary appends its own expansion when it starts, with no check.
- `Finalize(v)`, by the leader: `expand(v)` in the log, every member reported at least v, and no reachable agent on v - 2 by `seen` (`FINALCHECK = logged`: by the `admit` entries, so the check is ordered with the `assign` entries).
- `Contract(2)`, by the leader, at or after `finalize(2)`.
- `Write`: the leader writes the row from its applied state: the fields it needs and maintains at that cluster version, plus, with `PRESERVE`, the fields of the current row it cannot decode.
- `Decide`: the leader appends `decide(CV(its applied prefix))`; `GATE = binary` (rejected design b) appends `decide(bin[leader])` instead, and new behavior turns on with the leader's binary.
- Agents: `AgentUpgrade(a)` (to at most the newest member binary), `GoAway(a2)`, `Rejoin(a2)` (as written: an agent more than one behind upgrades before it receives work), `Observe(a)` (refreshes `seen[a]`), `Assign(a)` (the leader appends `assign(a)` if `seen[a]` is reachable and its version is at least `REF - 1`, where `REF` is the cluster version under `AGENTREF = cluster` or the leader's binary under `binary`), `Receive(a)` (an agent that is not away takes its next assignment; `RECHECK` makes it compare its version with the cluster version first).
- Variant actions: `RestoreMember(m)` (its disk and image come back from an old backup: `applied`, `localCV` and `bin` from an earlier point); `RestoreStore` (the log is cut back to a prefix, a new recovery generation, binaries unchanged); `Reinstall(m)` (an operator boots a halted member on the newest image).

Invariants:
- `KnownShape` (U1): every up, unhalted member has `Layout(applied prefix) ⊆ Known(bin)` (opaque columns allowed under `generic`) and `Needs(bin, CV(applied prefix)) ⊆ Layout(applied prefix)`.
- `NoLostField` (U2): once a write carried f1, every later write carries f1.
- `NoFlipBack` (U3): the behavior versions in `decide` entries never decrease along the log.
- `NoOldWrite` (U4): no entry after `finalize(v)` has `wbin < v`.
- `AgentWindow` (U5): `badReceive = FALSE`; it is set when an agent receives work while `aver[a] < CV(log) - 1` or while it needs a field the layout lacks.
- `TypeOK`. Bounds live in the action guards.
- Liveness: the probe `NoFinalizeWithAway` == no state where `CV(log) = 2` while the away agent is on 0; it is expected to fail, and its trace answers question 3. Then the property `<>(CV(log) = 2)` under weak fairness on `Upgrade`, `AgentUpgrade` of reachable agents, `Report`, `Observe`, `Expand`, `Finalize`, `Lead`, `ApplyEntry` and `Reinstall`; rollbacks are bounded; the away agent has no fairness and may stay away forever.

## Variants (one `MC_<name>.cfg` each)

| Name | Setting | Expect |
|---|---|---|
| `asis1` | as written, releases 0 to 1, no agents: rollback allowed until finalize, `EXPANDGATE = none`, `START = lower`, `REPORT = stale`, `APPLYUNKNOWN = halt`, `PRESERVE`, `CATCHUP` | U1 fails: a member rolls back after the expand entry (G2) |
| `refuse1`, `generic1` | `asis1` with each fix for G2 | hold. Then each without `PRESERVE`: U2 fails only under `generic` |
| `migrate` | rejected design a: `EXPANDBY = start` | U1 fails at once |
| `bingate` | rejected design b: `GATE = binary`, leadership moving | U3 fails |
| `report` | `REPORT` = `stale` and `actual`, with `APPLYUNKNOWN` = `skip` and `halt` | both readings let a rollback land after the check; only `halt` keeps U1 (G1) |
| `lag` | `LAG`, without and with `CATCHUP`; `APPLYUNKNOWN` = `skip`, then `halt` | U3 and U4 fail without catch-up or with `skip` (G3) |
| `two` | releases 0 to 2 with agents, the chosen G2 fix, `AGENTREF` = `binary`, then `cluster` | `binary` refuses supported agents or admits a two-behind one (G7) |
| `away` | `two` with a2 away on 0 through finalize and contraction of release 2; `FINALCHECK` and `RECHECK` off, then on | U5 fails as written (G6) |
| `skip` | `SKIP` with `START = lower`, then `window` | U1 fails, then holds (G5) |
| `restore` | `RestoreMember`, then `RestoreStore` | U1, U3 or U4 fail as written (G4) |
| `live` | releases 0 to 2, one rollback, no writes or decisions, a2 away; `Reinstall` off, then on | probe trace; the property fails while a halted member cannot come back (G8) |

## Gaps to settle (the as-written reading first, then the alternative to test)

- G1 Who decides "every member runs N+1". As written, the expand entry is "written once every control-plane member runs N+1". Unsaid: who checks, on what evidence, and what happens if a member rolls back between the check and the commit. Test `stale` and `actual` reports; candidate fix: every member checks each version entry as it applies it and halts at one above its binary.
- G2 Rollback between expand and finalize. As written, rollback is automatic "until finalize", and expansions are written before finalize "so no member ever reads a shape its binary does not know". Together these put an N binary on an expanded layout. Test `refuse` (an N binary refuses to start once its log holds `expand(N+1)`, so the point of no return for binaries moves to the expand entry, as in CockroachDB, where format changes are gated on version steps) against `generic` (expansions are limited to forms an N binary applies without understanding them, such as a new table or a new nullable column, and N preserves them). Record that the clause "an N leader preserves fields it does not understand" is needed only under `generic`.
- G3 How the fallback image learns that finalize has passed. As written: "the previous binary checks the cluster version before writing anything". Unsaid: where it reads the version when the finalize entry is beyond what it has applied or in a format it cannot decode. Test `localCV` with `LAG`; candidate fix: version entries use a frozen encoding every binary can decode, each member records the cluster version durably as it applies one, a binary halts at any entry it cannot decode, and a leader acts only on a fully applied log (this also keeps U3 with a lagging new leader).
- G4 A member restored from an old backup or snapshot, and a store restored to before finalize. ADR 0009: a restore starts a new recovery generation; ADR 0020 says nothing. Test both restores. Candidate fix: the cluster version is a floor that a restore never lowers, and a restore refuses a backup below the running binaries' oldest supported version.
- G5 Skipping a release. As written: "A release that needs a contraction cannot skip the release before it"; nothing enforces it. Test `lower` against `window` (a binary also refuses to start more than one release above the cluster version).
- G6 A contraction in N+2 while an away agent is on N. As written, the away node "upgrades before it receives work". Unsaid: how an N agent is told to upgrade once N+2 removed shapes it reads (the handshake must be a surface that is never contracted); whether work assigned before it left is still delivered; and that the finalize check reads observed reachability, which is not in the log, so an agent that rejoins between the check and the entry slips through. Test `observed` against `logged`, and `RECHECK`.
- G7 "One version behind" what? As written: "the control plane supports agents one version behind". Before finalize of N+2, binaries are N+2, the cluster version is N+1, and agents on N are allowed: two behind the leader's binary. Test `AGENTREF` = `binary` against `cluster`. Expected: the rule is relative to the cluster version, and a binary supports agents two below itself until finalize.
- G8 Members that are down. As written: "every control-plane member runs N+1". A member halted on its fallback blocks expand and finalize for ever, unlike an away node. Test in `live`; candidate fix: an operator reinstalls it or removes it from the configuration, and the ADR says which.

## Bounds

Start: 3 members, 2 agents, releases 0 to 2, 1 rollback (2 if it fits), 2 writes, 2 decisions, 2 assignments, 1 away and rejoin, 1 restore, log length at most 14. Run releases 0 to 1 without agents first. If a run passes 10 minutes or 6 GB: drop writes in variants that do not check U2 and decisions in those that do not check U3; then turn `LAG` off outside `lag`, `restore` and `live`; then `SYMMETRY` over members (safety runs only; pick the first leader nondeterministically so members start symmetric); then 1 write and 1 decision. State each reduction in the note.

## Steps (start to 05:30; then write up)

1. 10 min. Create the results note with the structure below; `tlc.sh`, `.gitignore`, `out/`.
2. 60 min. `Upgrade.tla` for releases 0 to 1 without agents; `asis1`, `refuse1`, `generic1`. Done when `asis1` prints the G2 trace, both fixes pass inside 10 minutes, and the planted bug (`generic1` without `PRESERVE`) is caught. Record distinct states, depth and run time.
3. 20 min. `migrate` and `bingate`. Write each trace in the note as numbered steps.
4. 30 min. `report` and `lag`.
5. 50 min. Releases 0 to 2 with agents: `two`, `away`, `skip`.
6. 30 min. `restore`.
7. 30 min. `live`: the probe first, then the property.
8. 15 min. `run.sh`: reruns every variant and prints one line each.
9. From 05:30. Finish the note: findings, ADR changes, rerun commands.

For each failure: write the trace and the smallest fix in the note, rerun with the fix, and record both runs. Add each result to the note as it lands.

## What to cut first

The `RestoreStore` half of `restore`; then the `live` property (keep the probe, and reason about G8 from it, marked "reasoned"); then `skip` (reason from `asis1`). Never cut `asis1`, the two G2 fixes, `bingate`, or the U1 to U5 invariants.

## Results note structure (`docs/research/spike-upgrade-model.md`)

1. Questions (the four above).
2. Setup: TLC and Java versions, the laptop described generically, the bounds, the exact commands.
3. Model: one paragraph per abstraction (Raft solved; shapes as fields with `Known` and `Needs`; row results never re-run; observations outside the log) and what each leaves out.
4. Results table: Variant | Invariants checked | Result (holds / violated) | Distinct states | Depth | Run time | Trace file.
5. The rejected designs: each counterexample as numbered steps.
6. Findings table: Gap | What the ADR says (0020, or 0002, 0009) | What the model forced | Smallest fix | Variant and trace.
7. Upgrade timeline: one row per log point (before expand, after expand, after finalize, after contraction) with the columns Binaries that may run | May roll back to | Agent versions that may receive work | What a fallback image does there.
8. What could not be verified: Raft membership changes, large chunked migrations (benchmark B3), several kinds changing in one release, timing, real binaries, the self-managed agent upgrade path.
9. What this means for the ADRs: per ADR (0020 first, then 0002, 0009, 0028 as touched), the sentence to change and the new sentence.
10. How to rerun: `./run.sh`.
