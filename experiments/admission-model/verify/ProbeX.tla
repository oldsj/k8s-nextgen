------------------------------- MODULE ProbeX -------------------------------
(* Verifier's probes for combined and the MCX extras. Like Probe.tla, plus a tag for
   "a write by someone else was accepted while an approval waited to apply". *)
EXTENDS MCX
VARIABLES ev, inh

Waiting == {r \in Rids : approvals[r] # NoAppr /\ ~(\E j \in 1..Len(log) : log[j].rid = r)
                         /\ ~(\E j \in 1..Len(pending) : pending[j].rid = r)}
Tags ==
  (IF lcCount' = lcCount /\ Len(pending') > Len(pending) /\ inh > 0 THEN {"aoi"} ELSE {}) \cup
  (IF lcCount' = lcCount /\ Len(pending') > Len(pending) /\ pending'[Len(pending')].kind # "reject"
      /\ ~pending'[Len(pending')].appr /\ Waiting # {} THEN {"uw"} ELSE {})
InhNext == IF lcCount' > lcCount THEN Len(pending')
           ELSE IF Len(log') > Len(log) /\ inh > 0 THEN inh - 1 ELSE inh
Init2 == Init /\ ev = {} /\ inh = 0
Next2 == Next /\ ev' = ev \cup Tags /\ inh' = InhNext
Spec2 == Init2 /\ [][Next2]_<<vars, ev, inh>>

Rep(t) == {m \in msgs : m.type = "rep" /\ m.res[1] = t}
ApprApplied == \E j \in 1..Len(log) : log[j].appr /\ log[j].kind = "apply"
DecisionHeld == \E i \in Ids : Holds(db, i) /\ db.obj[i].name = "-"

P_apprApplied     == ~ApprApplied
P_unrelWhileWait  == ~("uw" \in ev /\ ApprApplied)
P_apprAfterPol    == ~\E i, j \in 1..Len(log) : i < j /\ log[i].dver = 1 /\ log[j].appr /\ log[j].kind = "apply"
P_apprAndDecision == ~(ApprApplied /\ DecisionHeld)
P_apprAndRetiring == ~(ApprApplied /\ \E i \in Ids : db.obj[i].phase = "retiring")
P_policyChanged   == db.pol.ver = 0
P_decision        == ~DecisionHeld
P_expired         == Rep("expired") = {}
P_admitOverInh    == "aoi" \notin ev
P_replan          == Rep("replan") = {}
P_rejected        == Rep("rejected") = {}
P_envDone         == envPc <= Len(EnvScript)
=============================================================================
