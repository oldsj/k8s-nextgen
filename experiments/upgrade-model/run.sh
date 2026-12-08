#!/bin/bash
# Reruns every variant (or those named as arguments) and prints one line each:
#   name  expected  exit  result  distinct-states  depth  wall-time
# Exit 0 = holds, 12 = invariant violated, 13 = liveness violated.
cd "$(dirname "$0")"
I="TypeOK U1 NoLostField NoFlipBack NoOldWrite"
IA="$I AgentWindow"
L="LAG=TRUE MaxRollbacks=2 REINSTALL=TRUE MaxReinstall=1"
TWO="MaxRel=2 Agents={a1,a2} START=\"window\" EXPANDGATE=\"atfinal1\" MaxAssign=2 MaxWrites=0 AGENTWIN=TRUE ROLLOUTWIN=TRUE SYM=Sym"
want=" $* "
v() { # name expect invariants overrides...
  name=$1; expect=$2; inv=$3; shift 3
  [ -n "$(echo $want | tr -d ' ')" ] && [[ "$want" != *" $name "* ]] && return
  ./mkcfg.sh "$name" "$inv" "$@"
  out=$(./tlc.sh "$name")
  rc=$(echo "$out" | sed -n 's/^exit=\([0-9]*\).*/\1/p')
  wall=$(echo "$out" | sed -n 's/.*wall=\([0-9]*s\).*/\1/p')
  res=$(grep -oE "Invariant [A-Za-z0-9]+ is violated|Temporal property [A-Za-z]+ was violated|No error has been found" "out/$name.log" | head -1)
  ds=$(grep -oE "[0-9]+ distinct states found" "out/$name.log" | tail -1 | cut -d' ' -f1)
  dp=$(grep -oE "depth of the complete state graph search is [0-9]+" "out/$name.log" | grep -oE "[0-9]+$")
  printf "%-16s expect=%-28s exit=%-3s %-40s states=%-9s depth=%-3s %s\n" "$name" "$expect" "$rc" "$res" "$ds" "$dp" "$wall"
}

# G2: rollback between expand and finalize (releases 0 to 1, no agents)
v asis1        "U1 violated"  "$I"
v refuse1      "holds"        "$I" EXPANDGATE='"refuse"'
v generic1     "holds"        "$I" EXPANDGATE='"generic"'
v atfinal1     "holds"        "$I" EXPANDGATE='"atfinal"'
v refuse1np    "holds"        "$I" EXPANDGATE='"refuse"' PRESERVE=FALSE
v generic1np   "U2 violated (planted)" "$I" EXPANDGATE='"generic"' PRESERVE=FALSE
v atfinal1np   "holds"        "$I" EXPANDGATE='"atfinal"' PRESERVE=FALSE
v refuse1lag   "holds"        "$I" EXPANDGATE='"refuse"' $L
v generic1lag  "holds"        "$I" EXPANDGATE='"generic"' $L
v generic1lagnp "U2 violated (planted)" "$I" EXPANDGATE='"generic"' PRESERVE=FALSE $L
v atfinal1lag  "U1 violated"  "$I" EXPANDGATE='"atfinal"' $L
v onefinal1lag "holds"        "$I" EXPANDGATE='"atfinal1"' $L
v onefinal1lagnp "holds"      "$I" EXPANDGATE='"atfinal1"' PRESERVE=FALSE $L
v refuse1storm "SomeoneRuns violated" "SomeoneRuns" EXPANDGATE='"refuse"' LAG=TRUE MaxRollbacks=3 MaxWrites=0

# Rejected designs
v migrate      "U1 violated"  "$I" EXPANDBY='"start"' $L
v bingate      "U3 violated"  "$I" GATE='"binary"' EXPANDGATE='"atfinal1"' MaxDecides=2 MaxWrites=0 MaxRollbacks=0
v clustergate  "holds"        "$I" EXPANDGATE='"atfinal1"' MaxDecides=2 MaxWrites=0

# G1: who checks "every member runs N+1" (a rollback lands after the check)
v report-stale-skip  "U1 violated" "$I" EXPANDGATE='"refuse"' REPORT='"stale"'  APPLYUNKNOWN='"skip"' $L
v report-actual-skip "U1 violated" "$I" EXPANDGATE='"refuse"' REPORT='"actual"' APPLYUNKNOWN='"skip"' $L
v report-stale-halt  "holds"       "$I" EXPANDGATE='"refuse"' REPORT='"stale"'  APPLYUNKNOWN='"halt"' $L
v report-actual-halt "holds"       "$I" EXPANDGATE='"refuse"' REPORT='"actual"' APPLYUNKNOWN='"halt"' $L

# G3: how a fallback image learns finalize has passed (lagging members)
v lag-nocatch-halt   "U3/U4 violated" "$I" EXPANDGATE='"atfinal1"' CATCHUP=FALSE MaxDecides=2 MaxWrites=1 $L
v lag-catch-skip     "U3/U4 violated" "$I" EXPANDGATE='"atfinal1"' APPLYUNKNOWN='"skip"' MaxDecides=2 MaxWrites=1 $L
v lag-catch-halt     "holds"          "$I" EXPANDGATE='"atfinal1"' MaxDecides=2 MaxWrites=1 $L
v lag-catch-skip-u34 "U3/U4 violated" "TypeOK NoFlipBack NoOldWrite" EXPANDGATE='"atfinal1"' APPLYUNKNOWN='"skip"' MaxDecides=2 MaxWrites=1 $L

# G5: skipping a release (releases 0 to 2)
v steps-lower  "U1 violated" "$I" MaxRel=2 EXPANDGATE='"atfinal1"' START='"lower"'
v skip-lower   "U1 violated" "$I" MaxRel=2 EXPANDGATE='"atfinal1"' START='"lower"' SKIP=TRUE
v skip-window  "holds"       "$I" MaxRel=2 EXPANDGATE='"atfinal1"' START='"window"' SKIP=TRUE

# G7: one version behind what (releases 0 to 2, two agents)
v agent-ahead  "U5 violated" "$IA" $TWO AGENTWIN=FALSE ROLLOUTWIN=FALSE
v two-binary   "SupportedAssignable violated" "$IA SupportedAssignable" $TWO AGENTREF='"binary"'
v two-cluster  "holds"       "$IA SupportedAssignable" $TWO AGENTREF='"cluster"'

# G6: an agent away on N through finalize and contraction of N+2
v away-asis    "U5 violated" "$IA" $TWO AwayAgents={a2} MaxAway=1 RECHECK=FALSE
v away-recheck "holds"       "$IA" $TWO AwayAgents={a2} MaxAway=1 RECHECK=TRUE

# G4: restores
R="EXPANDGATE=\"atfinal1\" MaxDecides=2 MaxWrites=1 MaxRestore=1 MaxRollbacks=0"
v restore-member-nocatch "U3/U4 violated" "$I" $R RESTORE='"member"' CATCHUP=FALSE LAG=TRUE
v restore-member         "holds"          "$I" $R RESTORE='"member"' LAG=TRUE
v restore-store          "U3/U4 violated" "$I" $R RESTORE='"store"'
v restore-store-fix      "holds"          "$I" $R RESTORE='"store"' RESTOREFIX=TRUE

# Q3 and G8: liveness with an away agent (releases 0 to 2)
LV="MaxRel=2 Agents={a1,a2} AwayAgents={a2} MaxAway=1 START=\"window\" ROLLOUTWIN=TRUE EXPANDGATE=\"atfinal1\" MaxWrites=0 MaxAssign=0 MaxRollbacks=1 AGENTWIN=TRUE"
v live-probe       "NoFinalizeWithAway violated" "NoFinalizeWithAway" $LV
v live-noreinstall "temporal violated" "" $LV SPEC=LiveSpec PROPERTY=EventuallyFinal
v live-reinstall   "holds"             "" $LV SPEC=LiveSpec PROPERTY=EventuallyFinal REINSTALL=TRUE MaxReinstall=2
