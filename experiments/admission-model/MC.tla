------------------------------- MODULE MC -------------------------------
(* Scripts and starting states for the variants. Bound in cfg/*.cfg with <-. *)
EXTENDS Admission

C1 == {"c1"}
C2 == {"c1", "c2"}
N2 == {"n1", "n2"}
NoEnv == << >>
Two(a, b) == [c \in C2 |-> IF c = "c1" THEN a ELSE b]

InitEmpty == [i \in 1..MaxIds |-> Absent]
InitT     == [i \in 1..MaxIds |-> IF i = 1 THEN Obj("t", 0) ELSE Absent]   \* t exists, holds no quota
InitTFull == [i \in 1..MaxIds |-> IF i = 1 THEN Obj("t", 1) ELSE Absent]   \* t holds the only unit

\* serial, pipe: quota, name and reference races together, plus an update to re-apply
ScriptBasic == Two(<< Item(Cr("x", 1, "t"), FALSE), Item(Upd("x"), FALSE) >>,
                   << Item(Del("t"), FALSE), Item(Cr("x", 1, "none"), FALSE) >>)
\* two plans for the last unit of quota
ScriptQuota == Two(<< Item(Cr("x", 1, "none"), FALSE) >>, << Item(Cr("y", 1, "none"), FALSE) >>)
\* a new referrer races a delete of its target
ScriptRef   == Two(<< Item(Cr("x", 0, "t"), FALSE) >>, << Item(Del("t"), FALSE) >>)
\* two creates under one name
ScriptName  == Two(<< Item(Cr("x", 0, "none"), FALSE) >>, << Item(Cr("x", 0, "none"), FALSE) >>)
\* one re-appliable request (dedupe, expire)
ScriptUpd   == [c \in C1 |-> << Item(Upd("t"), FALSE) >>]
\* a request rejected by quota, then the quota freed (reject)
ScriptRej   == [c \in C1 |-> << Item(Cr("x", 1, "none"), FALSE) >>]
EnvFree     == << Del("t"), Gone("t") >>
\* an approved plan that refers to t (identity, retire G6)
ScriptApprRef == [c \in C1 |-> << Item(Cr("x", 0, "t"), TRUE) >>]
EnvRecreate == << Del("t"), Gone("t"), Cr("t", 0, "none") >>
EnvRetire   == << Del("t") >>
\* new referrer to, and name reuse of, a retiring t (retire G7)
ScriptG7    == Two(<< Item(Cr("x", 0, "t"), FALSE) >>, << Item(Cr("t", 0, "none"), FALSE) >>)
\* an approved plan taking the last unit (policy, decisions)
ScriptApprQ == [c \in C1 |-> << Item(Cr("x", 1, "none"), TRUE) >>]
EnvPolU     == << Pol("unrelated") >>
EnvPolR     == << Pol("relevant") >>
EnvDecide   == << Decide >>
\* all the fixes together: approved plan with a reference, a rival, a retirement, a relevant policy change, a decision
ScriptAll   == Two(<< Item(Cr("x", 1, "t"), TRUE), Item(Upd("x"), FALSE) >>, << Item(Cr("y", 1, "none"), FALSE) >>)
EnvAll      == << Del("t"), Pol("relevant"), Decide >>
=============================================================================
