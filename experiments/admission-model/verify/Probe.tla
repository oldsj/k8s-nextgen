------------------------------- MODULE Probe -------------------------------
(* Verifier's reachability probes. Each P_* should be VIOLATED in a variant
   that claims to exercise the matching scenario; a P_* that holds means the
   scenario is unreachable there. Ghosts: ev (event tags), inh (inherited
   entries still pending after the last leader change). Admission.tla is unchanged. *)
EXTENDS MC
VARIABLES ev, inh

Tags ==
  (IF lcCount' > lcCount /\ Len(pending') > 0 THEN {"lcinh"} ELSE {}) \cup
  (IF lcCount' > lcCount /\ Len(pending') < Len(pending) THEN {"lcdrop"} ELSE {}) \cup
  (IF lcCount' = lcCount /\ Len(pending') > Len(pending) /\ inh > 0 THEN {"aoi"} ELSE {}) \cup
  (IF lcCount' = lcCount /\ Len(pending') > Len(pending) /\ Len(pending) > 0 THEN {"accpend"} ELSE {})
InhNext == IF lcCount' > lcCount THEN Len(pending')
           ELSE IF Len(log') > Len(log) /\ inh > 0 THEN inh - 1 ELSE inh

Init2 == Init /\ ev = {} /\ inh = 0
Next2 == Next /\ ev' = ev \cup Tags /\ inh' = InhNext
Spec2 == Init2 /\ [][Next2]_<<vars, ev, inh>>

Rep(t) == {m \in msgs : m.type = "rep" /\ m.res[1] = t}
ApprApplied == \E j \in 1..Len(log) : log[j].appr /\ log[j].kind = "apply"
DecisionHeld == \E i \in Ids : Holds(db, i) /\ db.obj[i].name = "-"

P_pipelined      == Len(pending) < 2
P_acceptOnPending== "accpend" \notin ev
P_quotaFull      == Used(db) < Quota
P_leaderChange   == lcCount = 0
P_lcInherit      == "lcinh" \notin ev
P_lcDrop         == "lcdrop" \notin ev
P_admitOverInh   == "aoi" \notin ev
P_retryInFlight  == ~(CanAdmit /\ \E j \in 1..Len(pending) : pending[j].rid \in Rids)
P_rejected       == Rep("rejected") = {}
P_rejectedThenOk == ~\E m1 \in Rep("rejected"), m2 \in Rep("ok") : m1.rid = m2.rid
P_rejThenApplied == ~\E m1 \in Rep("rejected") : \E j \in 1..Len(log) : log[j].rid = m1.rid /\ log[j].kind = "apply"
P_replan         == Rep("replan") = {}
P_apprApplied    == ~ApprApplied
P_resolvedRef    == ~\E i \in Ids : Holds(db, i) /\ db.obj[i].rsv
P_retiring       == ~\E i \in Ids : db.obj[i].phase = "retiring"
P_gone           == ~\E i \in Ids : db.obj[i].phase = "gone"
P_expired        == Rep("expired") = {}
P_expireAction   == expCount = 0
P_policyChanged  == db.pol.ver = 0
P_apprAfterPol   == ~\E i, j \in 1..Len(log) : i < j /\ log[i].dver = 1 /\ log[j].appr /\ log[j].kind = "apply"
P_decision       == ~DecisionHeld
P_apprAndDecision== ~(ApprApplied /\ DecisionHeld)
P_envDone        == envPc <= Len(EnvScript)
\* consistency: the leader's overlay equals applied state plus pending (rebuild/wait variants)
OverlayOK        == NEWLEADER = "wait" \/ ov[leader] = ApplyAll(Proj(db), pending)
=============================================================================
