---------------------------- MODULE Upgrade ----------------------------
(* A model of ADR 0020: expand, finalize, contract, with rollback,       *)
(* lagging members, node agents that can be away, and restores.          *)
(* Raft is treated as solved: the log is the committed log. Variants are *)
(* set by the constants; see mkcfg.sh, run.sh and PLAN.md.                *)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS Members, Agents, AwayAgents,
  MaxRel,       \* 1: releases 0 to 1. 2: releases 0 to 2.
  EXPANDGATE,   \* "none" (as written), "refuse", "generic", "atfinal"
  EXPANDBY,     \* "leader" (as written), "start" (rejected design a)
  START,        \* "lower" (as written), "window"
  REPORT,       \* "stale" (leader's last report), "actual" (true binary)
  APPLYUNKNOWN, \* "halt", "skip"
  FROZEN,       \* finalize entries decodable by every binary
  PRESERVE,     \* an old leader keeps row fields it cannot decode
  CATCHUP,      \* a leader acts only on a fully applied log
  LAG,          \* members may lag behind the log while others act
  GATE,         \* "cluster" (as written), "binary" (rejected design b)
  AGENTREF,     \* "cluster", "binary"
  AGENTWIN,     \* agents upgrade to at most cluster version + 1
  RECHECK,      \* an agent compares its version with the cluster version before work
  SKIP,         \* an upgrade may jump two releases
  RESTORE,      \* "off", "member", "store"
  RESTOREFIX,   \* the cluster version is a floor that a restore never lowers
  REINSTALL,    \* an operator can boot a halted member on the newest image
  ROLLOUTWIN,   \* the rollout offers a member at most cluster version + 1
  MaxRollbacks, MaxWrites, MaxDecides, MaxAssign, MaxAway, MaxRestore,
  MaxReinstall, MaxLog

VARIABLES log, bin, fb, halted, applied, lay, localCV, leader, reported,
          aver, away, got, seen, g, n

Max(S) == CHOOSE x \in S : \A y \in S : y <= x
Min(S) == CHOOSE x \in S : \A y \in S : x <= y
Rels == 0..MaxRel
Fields == {"f0", "f1", "f2"}
ExpF(v) == IF v = 1 THEN "f1" ELSE "f2"
Known(v) == {"f0"} \cup (IF v >= 1 THEN {"f1"} ELSE {}) \cup (IF v >= 2 THEN {"f2"} ELSE {})
Needs(v, cv) == CASE v = 0 -> {"f0"}
                  [] v = 1 -> (IF cv < 1 THEN {"f0"} ELSE {"f1"})
                  [] OTHER -> (IF cv < 2 THEN {"f1"} ELSE {"f1", "f2"})
\* atfinal with the expansion carried inside the finalize entry itself.
ATFINAL1 == EXPANDGATE = "atfinal1"
GenericFields == IF EXPANDGATE = "generic" THEN {"f1", "f2"} ELSE {}

Entry(t, v, w, f, a) == [t |-> t, v |-> v, w |-> w, f |-> f, a |-> a]
NoAgent == "none"

RECURSIVE LayoutOf(_)
LayoutOf(s) == IF s = <<>> THEN {"f0"} ELSE
  LET p == LayoutOf(SubSeq(s, 1, Len(s) - 1))
      e == s[Len(s)]
  IN CASE e.t = "expand"   -> p \cup {ExpF(e.v)}
       [] e.t = "final" /\ ATFINAL1 -> p \cup {ExpF(e.v)}
       [] e.t = "contract" -> p \ {"f0"}
       [] OTHER            -> p
Prefix(k) == SubSeq(log, 1, k)
CVOf(s) == Max({0} \cup {s[i].v : i \in {j \in DOMAIN s : s[j].t = "final"}})
HasT(s, t, v) == \E i \in DOMAIN s : s[i].t = t /\ s[i].v = v
RowOf(s) == LET ws == {i \in DOMAIN s : s[i].t = "write"}
            IN IF ws = {} THEN {"f0"} ELSE s[Max(ws)].f
NumAssign(s, a) == Cardinality({i \in DOMAIN s : s[i].t = "assign" /\ s[i].a = a})

vars == <<log, bin, fb, halted, applied, lay, localCV, leader, reported,
          aver, away, got, seen, g, n>>
mem == <<bin, fb, halted, applied, lay, localCV>>
agt == <<aver, away, got, seen>>

Init ==
  /\ log = <<>>
  /\ bin = [m \in Members |-> 0]
  /\ fb = [m \in Members |-> 0]
  /\ halted = [m \in Members |-> FALSE]
  /\ applied = [m \in Members |-> 0]
  /\ lay = [m \in Members |-> {"f0"}]
  /\ localCV = [m \in Members |-> 0]
  /\ leader \in Members
  /\ reported = [m \in Members |-> 0]
  /\ aver = [a \in Agents |-> 0]
  /\ away = [a \in Agents |-> FALSE]
  /\ got = [a \in Agents |-> 0]
  /\ seen = [a \in Agents |-> [ver |-> 0, reach |-> TRUE]]
  /\ g = [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE,
          bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE]
  /\ n = [rb |-> 0, w |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0]

\* Ghost bookkeeping for one appended entry.
G1(gg, e) ==
  [gg EXCEPT
     !.bad4  = @ \/ e.w < gg.hiCV,
     !.hiCV  = IF e.t = "final" THEN Max({@, e.v}) ELSE @,
     !.bad2  = @ \/ (e.t = "write" /\ gg.f1w /\ "f1" \notin e.f),
     !.f1w   = @ \/ (e.t = "write" /\ "f1" \in e.f),
     !.bad3  = @ \/ (e.t = "decide" /\ e.v < gg.hiBeh),
     !.hiBeh = IF e.t = "decide" THEN Max({@, e.v}) ELSE @]
GS(gg, es) == IF Len(es) = 1 THEN G1(gg, es[1]) ELSE G1(G1(gg, es[1]), es[2])
AppendE(es) == /\ Len(log) + Len(es) <= MaxLog
               /\ log' = log \o es
               /\ g' = GS(g, es)

Quiet == LAG \/ \A m \in Members : halted[m] \/ applied[m] = Len(log)

\* The start check a binary b runs on member m.
Refuse(m, b) ==
  \/ localCV[m] > b
  \/ (START = "window" /\ b > localCV[m] + 1)
  \/ (EXPANDGATE = "refuse" /\ HasT(Prefix(applied[m]), "expand", b + 1))

Decodable(e, b) ==
  CASE e.t = "expand"   -> e.v <= b \/ EXPANDGATE = "generic"
    [] e.t = "contract" -> e.v <= b
    [] e.t = "final"    -> e.v <= b \/ (FROZEN /\ ~ATFINAL1)
    [] OTHER            -> TRUE

------------------------------------------------------------------------
\* Members

Upgrade(m) ==
  \E step \in (IF SKIP THEN {1, 2} ELSE {1}) :
    LET nb == bin[m] + step IN
    /\ Quiet /\ ~halted[m] /\ nb <= MaxRel
    /\ ROLLOUTWIN => nb <= CVOf(log) + 1
    /\ fb' = [fb EXCEPT ![m] = bin[m]]
    /\ bin' = [bin EXCEPT ![m] = nb]
    /\ halted' = [halted EXCEPT ![m] = Refuse(m, nb)]
    /\ IF EXPANDBY = "start" /\ ~HasT(log, "expand", nb) /\ ~Refuse(m, nb)
         THEN AppendE(<<Entry("expand", nb, nb, {}, NoAgent)>>)
         ELSE UNCHANGED <<log, g>>
    /\ UNCHANGED <<applied, lay, localCV, leader, reported, agt, n>>

Rollback(m) ==
  /\ Quiet /\ fb[m] < bin[m] /\ n.rb < MaxRollbacks
  /\ bin' = [bin EXCEPT ![m] = fb[m]]
  /\ halted' = [halted EXCEPT ![m] = Refuse(m, fb[m])]
  /\ n' = [n EXCEPT !.rb = @ + 1]
  /\ UNCHANGED <<log, fb, applied, lay, localCV, leader, reported, agt, g>>

ApplyEntry(m) ==
  /\ ~halted[m] /\ applied[m] < Len(log)
  /\ LET e == log[applied[m] + 1] IN
     IF Decodable(e, bin[m]) THEN
       /\ applied' = [applied EXCEPT ![m] = @ + 1]
       /\ lay' = [lay EXCEPT ![m] = CASE e.t = "expand"   -> @ \cup {ExpF(e.v)}
                                      [] e.t = "final" /\ ATFINAL1 -> @ \cup {ExpF(e.v)}
                                      [] e.t = "contract" -> @ \ {"f0"}
                                      [] OTHER            -> @]
       /\ localCV' = [localCV EXCEPT ![m] = IF e.t = "final" THEN Max({@, e.v}) ELSE @]
       /\ UNCHANGED halted
     ELSE IF APPLYUNKNOWN = "halt" THEN
       /\ halted' = [halted EXCEPT ![m] = TRUE]
       /\ UNCHANGED <<applied, lay, localCV>>
     ELSE
       /\ applied' = [applied EXCEPT ![m] = @ + 1]
       /\ UNCHANGED <<halted, lay, localCV>>
  /\ UNCHANGED <<log, bin, fb, leader, reported, agt, g, n>>

Report(m) ==
  /\ Quiet /\ reported[m] /= bin[m]
  /\ reported' = [reported EXCEPT ![m] = bin[m]]
  /\ UNCHANGED <<log, mem, leader, agt, g, n>>

Lead(m) ==
  /\ Quiet /\ m /= leader /\ ~halted[m]
  /\ CATCHUP => applied[m] = Len(log)
  /\ leader' = m
  /\ UNCHANGED <<log, mem, reported, agt, g, n>>

Reinstall(m) ==
  LET nb == Max({bin[x] : x \in Members}) IN
  /\ REINSTALL /\ Quiet /\ halted[m] /\ n.re < MaxReinstall
  /\ bin' = [bin EXCEPT ![m] = nb]
  /\ fb' = [fb EXCEPT ![m] = nb]
  /\ halted' = [halted EXCEPT ![m] = Refuse(m, nb)]
  /\ n' = [n EXCEPT !.re = @ + 1]
  /\ UNCHANGED <<log, applied, lay, localCV, leader, reported, agt, g>>

------------------------------------------------------------------------
\* Leader actions. The leader acts on what it has applied.

L == leader
P == Prefix(applied[leader])
LeaderOK ==
  /\ Quiet /\ ~halted[L]
  /\ localCV[L] <= bin[L]              \* "checks the cluster version before writing"
  /\ CATCHUP => applied[L] = Len(log)
MemberAt(v) == \A m \in Members : IF REPORT = "actual" THEN bin[m] >= v ELSE reported[m] >= v

Expand ==
  LET v == bin[L] IN
  /\ EXPANDBY = "leader" /\ EXPANDGATE \notin {"atfinal", "atfinal1"}
  /\ LeaderOK /\ v >= 1 /\ localCV[L] = v - 1 /\ ~HasT(P, "expand", v)
  /\ MemberAt(v)
  /\ AppendE(<<Entry("expand", v, v, {}, NoAgent)>>)
  /\ UNCHANGED <<mem, leader, reported, agt, n>>

Finalize ==
  LET v == bin[L] IN
  /\ LeaderOK /\ v >= 1 /\ localCV[L] = v - 1
  /\ EXPANDGATE \in {"atfinal", "atfinal1"} \/ HasT(P, "expand", v)
  /\ MemberAt(v)
  /\ \A a \in Agents : ~(seen[a].reach /\ seen[a].ver < v - 1)
  /\ IF EXPANDGATE = "atfinal" /\ ~ATFINAL1 /\ ~HasT(P, "expand", v)
       THEN AppendE(<<Entry("expand", v, v, {}, NoAgent), Entry("final", v, v, {}, NoAgent)>>)
       ELSE AppendE(<<Entry("final", v, v, {}, NoAgent)>>)
  /\ UNCHANGED <<mem, leader, reported, agt, n>>

Contract ==
  /\ LeaderOK /\ MaxRel = 2 /\ localCV[L] = 2 /\ ~HasT(P, "contract", 2)
  /\ AppendE(<<Entry("contract", 2, bin[L], {}, NoAgent)>>)
  /\ UNCHANGED <<mem, leader, reported, agt, n>>

WriteRow ==
  LET b == bin[L]
      f == (Known(b) \cap lay[L]) \cup
           (IF PRESERVE THEN (RowOf(P) \ Known(b)) \cap lay[L] ELSE {})
  IN
  /\ LeaderOK /\ n.w < MaxWrites
  /\ AppendE(<<Entry("write", 0, b, f, NoAgent)>>)
  /\ n' = [n EXCEPT !.w = @ + 1]
  /\ UNCHANGED <<mem, leader, reported, agt>>

Decide ==
  /\ LeaderOK /\ n.d < MaxDecides
  /\ AppendE(<<Entry("decide", IF GATE = "binary" THEN bin[L] ELSE localCV[L], bin[L], {}, NoAgent)>>)
  /\ n' = [n EXCEPT !.d = @ + 1]
  /\ UNCHANGED <<mem, leader, reported, agt>>

------------------------------------------------------------------------
\* Node agents

ClusterCV == CVOf(log)
Ref == IF AGENTREF = "binary" THEN bin[L] ELSE localCV[L]

Assign(a) ==
  /\ LeaderOK /\ n.as < MaxAssign
  /\ seen[a].reach /\ seen[a].ver >= Ref - 1
  /\ AppendE(<<Entry("assign", 0, bin[L], {}, a)>>)
  /\ n' = [n EXCEPT !.as = @ + 1]
  /\ UNCHANGED <<mem, leader, reported, agt>>

Receive(a) ==
  /\ Quiet /\ ~away[a] /\ got[a] < NumAssign(log, a)
  /\ RECHECK => aver[a] >= ClusterCV - 1
  /\ got' = [got EXCEPT ![a] = @ + 1]
  /\ g' = [g EXCEPT !.bad5 = @ \/ aver[a] < ClusterCV - 1
                             \/ ~(Needs(aver[a], ClusterCV) \subseteq LayoutOf(log))]
  /\ UNCHANGED <<log, mem, leader, reported, aver, away, seen, n>>

AgentUpgrade(a) ==
  /\ Quiet /\ ~away[a]
  /\ aver[a] < Max({bin[m] : m \in Members})
  /\ AGENTWIN => aver[a] < ClusterCV + 1
  /\ aver' = [aver EXCEPT ![a] = @ + 1]
  /\ UNCHANGED <<log, mem, leader, reported, away, got, seen, g, n>>

GoAway(a) ==
  /\ Quiet /\ a \in AwayAgents /\ ~away[a] /\ n.aw < MaxAway
  /\ away' = [away EXCEPT ![a] = TRUE]
  /\ n' = [n EXCEPT !.aw = @ + 1]
  /\ UNCHANGED <<log, mem, leader, reported, aver, got, seen, g>>

Rejoin(a) ==
  /\ Quiet /\ away[a]
  /\ away' = [away EXCEPT ![a] = FALSE]
  /\ UNCHANGED <<log, mem, leader, reported, aver, got, seen, g, n>>

Observe(a) ==
  /\ Quiet /\ seen[a] /= [ver |-> aver[a], reach |-> ~away[a]]
  /\ seen' = [seen EXCEPT ![a] = [ver |-> aver[a], reach |-> ~away[a]]]
  /\ UNCHANGED <<log, mem, leader, reported, aver, away, got, g, n>>

------------------------------------------------------------------------
\* Restores

\* A member's disk and image come back from an old backup.
RestoreMember(m) ==
  /\ RESTORE = "member" /\ Quiet /\ n.rs < MaxRestore
  /\ \E k \in 0..applied[m], b \in 0..bin[m] :
       /\ k < applied[m] \/ b < bin[m]
       /\ RESTOREFIX => b >= ClusterCV       \* refuse an image below the cluster version
       /\ bin' = [bin EXCEPT ![m] = b]
       /\ fb' = [fb EXCEPT ![m] = b]
       /\ applied' = [applied EXCEPT ![m] = k]
       /\ lay' = [lay EXCEPT ![m] = LayoutOf(Prefix(k))]
       /\ localCV' = [localCV EXCEPT ![m] = IF RESTOREFIX THEN localCV[m] ELSE CVOf(Prefix(k))]
       /\ halted' = [halted EXCEPT ![m] =
            (IF RESTOREFIX THEN localCV[m] ELSE CVOf(Prefix(k))) > b
            \/ (START = "window" /\ b > (IF RESTOREFIX THEN localCV[m] ELSE CVOf(Prefix(k))) + 1)
            \/ (EXPANDGATE = "refuse" /\ HasT(Prefix(k), "expand", b + 1))]
  /\ n' = [n EXCEPT !.rs = @ + 1]
  /\ UNCHANGED <<log, leader, reported, agt, g>>

\* Entries a restore writes so the restored store is at the cluster
\* version it had reached (fix only).
Forward(s, hi) ==
  LET cv == CVOf(s)
      e1 == IF cv < 1 /\ hi >= 1 /\ ~HasT(s, "expand", 1) THEN <<Entry("expand", 1, hi, {}, NoAgent)>> ELSE <<>>
      f1 == IF cv < 1 /\ hi >= 1 THEN <<Entry("final", 1, hi, {}, NoAgent)>> ELSE <<>>
      e2 == IF cv < 2 /\ hi >= 2 /\ ~HasT(s, "expand", 2) THEN <<Entry("expand", 2, hi, {}, NoAgent)>> ELSE <<>>
      f2 == IF cv < 2 /\ hi >= 2 THEN <<Entry("final", 2, hi, {}, NoAgent)>> ELSE <<>>
  IN e1 \o f1 \o e2 \o f2

\* The store is restored to an earlier point for every member: a new
\* recovery generation. Binaries are unchanged.
RestoreStore ==
  /\ RESTORE = "store" /\ Quiet /\ n.rs < MaxRestore
  /\ \E k \in 0..(Len(log) - 1) :
       LET nl == IF RESTOREFIX THEN Prefix(k) \o Forward(Prefix(k), g.hiCV) ELSE Prefix(k)
       IN
       /\ log' = nl
       /\ applied' = [m \in Members |-> Len(nl)]
       /\ lay' = [m \in Members |-> LayoutOf(nl)]
       /\ localCV' = [m \in Members |-> CVOf(nl)]
       /\ halted' = [m \in Members |-> CVOf(nl) > bin[m]]
       /\ g' = [g EXCEPT !.f1w = FALSE]
  /\ n' = [n EXCEPT !.rs = @ + 1]
  /\ UNCHANGED <<bin, fb, leader, reported, agt>>

------------------------------------------------------------------------

Next ==
  \/ \E m \in Members : Upgrade(m) \/ Rollback(m) \/ ApplyEntry(m) \/ Report(m)
                        \/ Lead(m) \/ Reinstall(m) \/ RestoreMember(m)
  \/ Expand \/ Finalize \/ Contract \/ WriteRow \/ Decide \/ RestoreStore
  \/ \E a \in Agents : Assign(a) \/ Receive(a) \/ AgentUpgrade(a) \/ GoAway(a)
                       \/ Rejoin(a) \/ Observe(a)

Spec == Init /\ [][Next]_vars

\* Liveness (variant live): fairness on everything but the away agent,
\* rollbacks, restores and the bounded writes and decisions.
Fair ==
  /\ \A m \in Members : WF_vars(Upgrade(m)) /\ WF_vars(Report(m))
                        /\ WF_vars(ApplyEntry(m)) /\ WF_vars(Reinstall(m))
  /\ \A m \in Members : WF_vars(Lead(m))
  /\ WF_vars(Expand) /\ WF_vars(Finalize)
  /\ \A a \in Agents \ AwayAgents : WF_vars(AgentUpgrade(a)) /\ WF_vars(Observe(a))
  /\ \A a \in AwayAgents : WF_vars(Observe(a))
LiveSpec == Spec /\ Fair

------------------------------------------------------------------------
\* Invariants

TypeOK ==
  /\ bin \in [Members -> Rels] /\ fb \in [Members -> Rels]
  /\ localCV \in [Members -> Rels] /\ leader \in Members
  /\ \A m \in Members : lay[m] \subseteq Fields

\* U1: no member applies or reads a shape its binary does not know, and
\* every member's tables match the log it has applied.
KnownShape ==
  \A m \in Members : ~halted[m] =>
    /\ lay[m] \subseteq Known(bin[m]) \cup GenericFields
    /\ Needs(bin[m], localCV[m]) \subseteq lay[m]
NoDivergence ==
  \A m \in Members : (~halted[m] /\ applied[m] <= Len(log)) =>
    lay[m] = LayoutOf(Prefix(applied[m]))
U1 == KnownShape /\ NoDivergence
NoLostField == ~g.bad2          \* U2
NoFlipBack == ~g.bad3           \* U3
NoOldWrite == ~g.bad4           \* U4
AgentWindow == ~g.bad5          \* U5
\* G7 probe: a reachable agent the cluster version supports is refused.
SupportedAssignable ==
  (~halted[L] /\ applied[L] = Len(log)) =>
    \A a \in Agents : (seen[a].reach /\ seen[a].ver = aver[a] /\ aver[a] >= localCV[L] - 1)
                       => aver[a] >= Ref - 1
\* Q3 probe: finalize of 2 while the away agent is still on 0.
NoFinalizeWithAway == ~(ClusterCV = 2 /\ \E a \in AwayAgents : aver[a] = 0)
\* Probe: some member can still run (refuse: a rollback storm halts all).
SomeoneRuns == \E m \in Members : ~halted[m]
EventuallyFinal == <>(ClusterCV = MaxRel)
=============================================================================
