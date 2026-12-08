#!/bin/bash
# Planted bugs, one at a time. Each line: name, base variant, exact replacement(s).
cd "$(dirname "$0")"
M=./mutate.py
# M1 rollback allowed after fix C's point of no return (start check skipped on rollback)
$M m1-rollback-after-final onefinal1lag "halted' = [halted EXCEPT ![m] = Refuse(m, fb[m])]" "halted' = [halted EXCEPT ![m] = FALSE]"
# M1b fix A: rollback ignores the expand check
$M m1b-refuse-rollback refuse1lag "halted' = [halted EXCEPT ![m] = Refuse(m, fb[m])]" "halted' = [halted EXCEPT ![m] = localCV[m] > fb[m]]"
# M2 start check drops the cluster-version comparison
$M m2-no-cv-check onefinal1lag "  \/ localCV[m] > b
" "  \/ FALSE
"
# M2b start check drops the window
$M m2b-no-window skip-window '  \/ (START = "window" /\ b > localCV[m] + 1)' '  \/ FALSE'
# M3 finalize without every member on N+1
$M m3-final-member-behind onefinal1lag "  /\ MemberAt(v)
  /\ \A a" "  /\ TRUE
  /\ \A a"
# M3b finalize without the agent check
$M m3b-final-agent-behind two-cluster "  /\ \A a \in Agents : ~(seen[a].reach /\ seen[a].ver < v - 1)" "  /\ TRUE"
# M4 expansion as two entries, finalize first then expand
$M m4-final-then-expand atfinal1lag 'THEN AppendE(<<Entry("expand", v, v, {}, NoAgent), Entry("final", v, v, {}, NoAgent)>>)' 'THEN AppendE(<<Entry("final", v, v, {}, NoAgent), Entry("expand", v, v, {}, NoAgent)>>)'
$M m4b-final-then-expand-nolag atfinal1 'THEN AppendE(<<Entry("expand", v, v, {}, NoAgent), Entry("final", v, v, {}, NoAgent)>>)' 'THEN AppendE(<<Entry("final", v, v, {}, NoAgent), Entry("expand", v, v, {}, NoAgent)>>)'
# M5 fix B: N leader preserves unknown fields from a stale copy of the row
$M m5-preserve-stale generic1lag "(RowOf(P) \ Known(b))" "(RowOf(Prefix(Max({0, applied[L] - 1}))) \ Known(b))"
# M5b fix B: N leader drops unknown fields only when it is not the first write after a rollback (drop entirely)
$M m5b-drop-unknown generic1 "(IF PRESERVE THEN (RowOf(P) \ Known(b)) \cap lay[L] ELSE {})" "{}"
# M5c fix C: N leader drops unknown fields (claim: harmless under C)
$M m5c-drop-unknown-C onefinal1lag "(IF PRESERVE THEN (RowOf(P) \ Known(b)) \cap lay[L] ELSE {})" "{}"
# M6 an agent two versions behind may be assigned work
$M m6-assign-two-behind two-cluster "seen[a].reach /\ seen[a].ver >= Ref - 1" "seen[a].reach /\ seen[a].ver >= Ref - 2"
# M7 contraction at cluster version 1 instead of 2
$M m7-early-contract-agents two-cluster '/\ localCV[L] = 2 /\ ~HasT(P, "contract", 2)' '/\ localCV[L] >= 1 /\ ~HasT(P, "contract", 2)'
$M m7b-early-contract-members skip-window '/\ localCV[L] = 2 /\ ~HasT(P, "contract", 2)' '/\ localCV[L] >= 1 /\ ~HasT(P, "contract", 2)'
# M8 restore fix re-applies expansions but not finalize entries
$M m8-restore-no-final restore-store-fix 'f1 == IF cv < 1 /\ hi >= 1 THEN <<Entry("final", 1, hi, {}, NoAgent)>> ELSE <<>>' 'f1 == <<>>'
# M9 drop "checks the cluster version before writing" from LeaderOK (redundant?)
$M m9-no-leader-cv-check lag-catch-halt "  /\ localCV[L] <= bin[L]              \* \"checks the cluster version before writing\"" "  /\ TRUE"
# M10 agent rollout may run ahead (agents to the newest member image) under fix C two-cluster
$M m10-agent-ahead two-cluster "  /\ AGENTWIN => aver[a] < ClusterCV + 1" "  /\ TRUE"
# M12 fix B at releases 0 to 2 (MC_xg2w.cfg = extra.sh's x-generic2-window): a release-1 leader drops f2
$M m12-release1-drops-f2 xg2w "(IF PRESERVE THEN (RowOf(P) \ Known(b)) \cap lay[L] ELSE {})" "(IF PRESERVE /\ b = 0 THEN (RowOf(P) \ Known(b)) \cap lay[L] ELSE {})"
# M6b assign check loosened, with the agent recheck
$M m6b-assign-two-behind-away away-recheck "seen[a].reach /\ seen[a].ver >= Ref - 1" "seen[a].reach /\ seen[a].ver >= Ref - 2" --to 600
