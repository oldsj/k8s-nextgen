---------------------------- MODULE UpgradeV ----------------------------
(* Reachability probes for Upgrade.tla. Each should be VIOLATED in a     *)
(* variant that claims to cover the matching risk; one that holds means  *)
(* the invariant it backs is vacuous there.                              *)
EXTENDS Upgrade
EntryIdx == DOMAIN log
\* R1 a member ever rolls back
PNoRollback == n.rb = 0
\* R2 a member's binary is older than the layout it applied (running or halted)
POldOnNewLayout == ~(\E m \in Members : lay[m] \ Known(bin[m]) /= {})
\* R3 leadership on an older binary than some member (leader not halted)
POldLeader == ~(\E m \in Members : ~halted[leader] /\ bin[m] > bin[leader])
\* R4 finalize of the top release is never reached
PNeverFinal == ClusterCV < MaxRel
\* R4b finalize of release 1 never reached
PNeverFinal1 == ClusterCV < 1
\* R5 an agent is away at the top cluster version
PNoAwayAtFinal == ~(\E a \in Agents : away[a] /\ ClusterCV = MaxRel)
\* R5b an agent two behind with queued work (G6 risk)
PNoQueuedTwoBehind == ~(\E a \in Agents : aver[a] < ClusterCV - 1 /\ got[a] < NumAssign(log, a))
\* R5c same, and back (the recheck guard is what stops Receive)
PNoQueuedTwoBehindBack == ~(\E a \in Agents : ~away[a] /\ aver[a] < ClusterCV - 1 /\ got[a] < NumAssign(log, a))
\* R6 a restore never happens
PNoRestore == n.rs = 0
\* R7 no row written by N+1 before finalize of N+1
PNoNewWriteBeforeFinal == ~(\E i \in EntryIdx : log[i].t = "write" /\ log[i].w >= 1 /\ CVOf(SubSeq(log, 1, i)) = 0)
\* R8 an N binary writes after a row holding f1 (the U2 risk)
POldWriteAfterF1 == ~(\E i, j \in EntryIdx : i < j /\ log[i].t = "write" /\ "f1" \in log[i].f
                                              /\ log[j].t = "write" /\ log[j].w = 0)
\* R8b any row with f1 ever written
PNoF1Row == ~g.f1w
\* R9 any row written
PNoWrite == ~(\E i \in EntryIdx : log[i].t = "write")
\* R10 U3 risk: behavior 1 decided, then a running release-0 leader
PNoOldLeaderAfterBeh1 == ~(g.hiBeh >= 1 /\ ~halted[leader] /\ bin[leader] < g.hiBeh)
\* R10b any decision at all
PNoDecide == ~(\E i \in EntryIdx : log[i].t = "decide")
\* R11 U4 risk: a running member on a binary below the cluster version
POldRunningAfterFinal == ~(\E m \in Members : ~halted[m] /\ bin[m] < ClusterCV)
\* R11b U4 risk sharper: such a member is leader
POldLeaderAfterFinal == ~(~halted[leader] /\ bin[leader] < ClusterCV)
\* R12 an agent receives work while one behind the cluster version
PNoWorkOneBehind == ~(\E a \in Agents : got[a] > 0 /\ aver[a] = ClusterCV - 1)
\* R12b any agent receives work
PNoWork == \A a \in Agents : got[a] = 0
\* R13 contraction happens
PNoContract == ~HasT(log, "contract", 2)
\* R14 a member holds release 2 at cluster version 0
PTwoAhead == ~(\E m \in Members : bin[m] = 2 /\ ClusterCV = 0)
\* R15 some member halted
PNoHalt == \A m \in Members : ~halted[m]
\* R16 a member lags (applied < log) while another acts
PNoLag == \A m \in Members : applied[m] = Len(log)
\* R17 an agent ahead of cluster version + 1
PAgentAhead == ~(\E a \in Agents : aver[a] > ClusterCV + 1)
\* R18 a store restore after behavior 1 was decided
PNoRestoreAfterBeh1 == ~(n.rs > 0 /\ g.hiBeh >= 1 /\ ClusterCV >= 0 /\ RESTORE /= "off" /\ \E i \in EntryIdx : log[i].t = "decide")
\* R19 behavior 1 decided and the running leader has recorded a lower cluster version
PLaggingLeaderAfterBeh1 == ~(g.hiBeh >= 1 /\ ~halted[leader] /\ localCV[leader] < g.hiBeh)
=============================================================================
