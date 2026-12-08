----------------------------- MODULE Admission -----------------------------
(* ADR 0027 admission, approvals and request IDs, for one tenant.
   Raft is treated as solved: the committed log is a sequence, and a leader
   change keeps a prefix of the uncommitted entries and drops the rest.
   The leader evaluates each proposal once and the entry carries its row
   results (ADR 0009), so committing an entry applies its rows.
   Variants are chosen by the switch constants; scripts live in MC_*.tla. *)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Clients, Nodes, MaxIds, Quota, Script, EnvScript, InitObjs,
          MaxPending, MaxLC, MaxExpire,
          SERIAL,        \* TRUE: admit only when nothing is pending (first build)
          AGAINST,       \* "overlay" (as written) | "applied" (rejected design)
          NEWLEADER,     \* "rebuild" | "committed" | "stale" | "wait"
          DEDUPE,        \* "overlay": an ID in flight is not taken again | "committed"
          EARLYREPLY,    \* TRUE: reply at accept instead of at commit
          REJECTSTORED,  \* TRUE: a rejection is committed as a stored result
          EXPIRE,        \* "none" | "forget" | "hwm"
          DIFF,          \* "name" | "identity": how the canonical diff names references
          POLICYCHECK,   \* "strict" | "results" | "nocount"
          DECISIONS,     \* "admitted" | "bypass"
          RETIRINGREF,   \* "refuse" | "allow": may a new reference resolve to a retiring object
          RETIRINGNAME,  \* "refuse" | "allow": may a retiring object's name be reused
          RESINDIFF,     \* TRUE: a name-based diff still records whether each reference resolved
          STORERESULT    \* FALSE plants a bug: commit without storing the result

VARIABLES db, log, pending, leader, ov, msgs, approvals, nextId,
          sent, envPc, lcCount, expCount, hwm, inherited, probe

vars == <<db, log, pending, leader, ov, msgs, approvals, nextId,
          sent, envPc, lcCount, expCount, hwm, inherited, probe>>

Ids == 1..MaxIds
Rids == UNION {{<<c, k>> : k \in 1..Len(Script[c])} : c \in Clients}
EnvRid == <<"env", 0>>
NoRes == <<"none", 0>>
Absent == [name |-> "-", uses |-> 0, refName |-> "none", refId |-> 0, rsv |-> FALSE, phase |-> "none"]
NoBody == [op |-> "none", name |-> "-", uses |-> 0, ref |-> "none", kind |-> "none"]
NoDiff == [op |-> "none", name |-> "-", uses |-> 0, refName |-> "none", refId |-> 0, rsv |-> FALSE, tgt |-> 0]
NoAppr == [idd |-> NoDiff, ver |-> 0, approvers |-> 0]
InitPol == [ver |-> 0, need |-> 1]

\* Request bodies and script items (used by the MC_*.tla files)
Cr(nm, u, rf) == [op |-> "create", name |-> nm, uses |-> u, ref |-> rf, kind |-> "none"]
Del(nm)  == [op |-> "delete", name |-> nm, uses |-> 0, ref |-> "none", kind |-> "none"]
Gone(nm) == [op |-> "gone",   name |-> nm, uses |-> 0, ref |-> "none", kind |-> "none"]
Upd(nm)  == [op |-> "update", name |-> nm, uses |-> 0, ref |-> "none", kind |-> "none"]
Pol(k)   == [op |-> "policy", name |-> "-", uses |-> 0, ref |-> "none", kind |-> k]
Decide   == Cr("-", 1, "none")       \* a controller decision taking one unit of quota
Item(b, a) == [body |-> b, appr |-> a]
Obj(nm, u) == [name |-> nm, uses |-> u, refName |-> "none", refId |-> 0, rsv |-> FALSE, phase |-> "live"]

-----------------------------------------------------------------------------
Holds(S, i) == S.obj[i].phase \in {"live", "retiring"}
RECURSIVE SumTo(_, _)
SumTo(f, n) == IF n = 0 THEN 0 ELSE f[n] + SumTo(f, n - 1)
Used(S) == SumTo([i \in Ids |-> IF Holds(S, i) THEN S.obj[i].uses ELSE 0], MaxIds)
NameBlocks(S, i) == S.obj[i].phase = "live" \/
                    (RETIRINGNAME = "refuse" /\ S.obj[i].phase = "retiring")
NameHeld(S, nm) == \E i \in Ids : S.obj[i].name = nm /\ NameBlocks(S, i)
CanTarget(S, i) == S.obj[i].phase = "live" \/ (RETIRINGREF = "allow" /\ S.obj[i].phase = "retiring")
Targets(S, nm) == {i \in Ids : S.obj[i].name = nm /\ CanTarget(S, i)}
Named(S, nm, ph) == {i \in Ids : S.obj[i].name = nm /\ S.obj[i].phase = ph}
Referrers(S, i) == {j \in Ids : Holds(S, j) /\ S.obj[j].rsv /\ S.obj[j].refId = i}
Min(s) == CHOOSE x \in s : \A y \in s : x <= y

Fail(why) == [ok |-> FALSE, rows |-> {}, dver |-> 0, dneed |-> 0, idd |-> NoDiff, why |-> why, newid |-> FALSE]
Ok(rows, d) == [ok |-> TRUE, rows |-> rows, dver |-> 0, dneed |-> 0, idd |-> d, why |-> "none", newid |-> FALSE]

EvalCreate(S, b) ==
  LET T   == Targets(S, b.ref)
      rsv == b.ref # "none" /\ T # {}
      tid == IF rsv THEN Min(T) ELSE 0
      rec == [name |-> b.name, uses |-> b.uses, refName |-> b.ref, refId |-> tid, rsv |-> rsv, phase |-> "live"]
      d   == [op |-> "create", name |-> b.name, uses |-> b.uses, refName |-> b.ref, refId |-> tid, rsv |-> rsv, tgt |-> 0]
  IN IF b.name # "-" /\ NameHeld(S, b.name) THEN Fail("name")
     ELSE IF Used(S) + b.uses > Quota THEN Fail("quota")
     ELSE IF nextId > MaxIds THEN Fail("ids")
     ELSE [Ok({[id |-> nextId, rec |-> rec]}, d) EXCEPT !.newid = TRUE]

Diff1(op, nm, i) == [NoDiff EXCEPT !.op = op, !.name = nm, !.tgt = i]

EvalDelete(S, b) ==
  LET T == Named(S, b.name, "live")  i == Min(T) IN
  IF T = {} THEN Fail("missing")
  ELSE IF Referrers(S, i) # {} THEN Fail("referenced")
  ELSE Ok({[id |-> i, rec |-> [S.obj[i] EXCEPT !.phase = "retiring"]]}, Diff1("delete", b.name, i))

EvalGone(S, b) ==
  LET T == Named(S, b.name, "retiring")  i == Min(T) IN
  IF T = {} THEN Fail("missing")
  ELSE IF Referrers(S, i) # {} THEN Fail("referenced")
  ELSE Ok({[id |-> i, rec |-> [S.obj[i] EXCEPT !.phase = "gone"]]}, Diff1("gone", b.name, i))

EvalUpdate(S, b) ==
  LET T == Named(S, b.name, "live")  i == Min(T) IN
  IF T = {} THEN Fail("missing")
  ELSE Ok({[id |-> i, rec |-> S.obj[i]]}, Diff1("update", b.name, i))

EvalPolicy(S, b) ==
  [Ok({}, Diff1("policy", "-", 0)) EXCEPT !.dver = 1, !.dneed = IF b.kind = "relevant" THEN 1 ELSE 0]

Eval(S, b) == CASE b.op = "create" -> EvalCreate(S, b)
                [] b.op = "delete" -> EvalDelete(S, b)
                [] b.op = "gone"   -> EvalGone(S, b)
                [] b.op = "update" -> EvalUpdate(S, b)
                [] b.op = "policy" -> EvalPolicy(S, b)

RowFor(e, i) == CHOOSE r \in e.rows : r.id = i
ApplyE(S, e) == [S EXCEPT !.obj = [i \in Ids |-> IF \E r \in e.rows : r.id = i
                                                  THEN RowFor(e, i).rec ELSE S.obj[i]],
                          !.pol = [ver |-> S.pol.ver + e.dver, need |-> S.pol.need + e.dneed]]
RECURSIVE ApplyAll(_, _)
ApplyAll(S, s) == IF s = <<>> THEN S ELSE ApplyAll(ApplyE(S, Head(s)), Tail(s))

MkEntry(kind, r, e, appr, res) ==
  [kind |-> kind, rid |-> r, rows |-> e.rows, dver |-> e.dver, dneed |-> e.dneed,
   appr |-> appr, idd |-> e.idd, res |-> res, need |-> 0]
Proj(S) == [obj |-> S.obj, pol |-> S.pol]
\* The state a proposal is checked against.
AdmitState(isCtl) == IF AGAINST = "applied" \/ (isCtl /\ DECISIONS = "bypass")
                     THEN Proj(db) ELSE ov[leader]
CanAdmit == /\ SERIAL => pending = <<>>
            /\ NEWLEADER = "wait" => inherited = 0
            /\ Len(pending) < MaxPending
InPending(r) == \E j \in 1..Len(pending) : pending[j].rid = r
Reply(r, res) == [type |-> "rep", rid |-> r, body |-> NoBody, appr |-> FALSE, res |-> res]

\* Re-plan at apply: does the approval still stand?
DiffSame(e, a) == IF DIFF = "identity" THEN e.idd = a.idd
                  ELSE RESINDIFF => e.idd.rsv = a.idd.rsv
ApprCheck(S, r, e) ==
  LET a == approvals[r] IN
  /\ DiffSame(e, a)
  /\ CASE POLICYCHECK = "strict"  -> S.pol.ver = a.ver
       [] POLICYCHECK = "results" -> a.approvers >= S.pol.need
       [] POLICYCHECK = "nocount" -> TRUE

-----------------------------------------------------------------------------
Init ==
  /\ db = [obj |-> InitObjs, pol |-> InitPol, res |-> [r \in Rids |-> NoRes]]
  /\ log = <<>>
  /\ pending = <<>>
  /\ leader = CHOOSE n \in Nodes : TRUE
  /\ ov = [n \in Nodes |-> [obj |-> InitObjs, pol |-> InitPol]]
  /\ msgs = {}
  /\ approvals = [r \in Rids |-> NoAppr]
  /\ nextId = Cardinality({i \in Ids : InitObjs[i].phase # "none"}) + 1
  /\ sent = [c \in Clients |-> 0]
  /\ envPc = 1
  /\ lcCount = 0
  /\ expCount = 0
  /\ hwm = [c \in Clients |-> 0]
  /\ inherited = 0
  /\ probe = {}

\* A client sends its next request once the previous one has a reply.
\* An approved item is planned against the leader's view and approved first.
Send(c) ==
  /\ sent[c] < Len(Script[c])
  /\ sent[c] = 0 \/ \E m \in msgs : m.type = "rep" /\ m.rid = <<c, sent[c]>>
  /\ LET k == sent[c] + 1  it == Script[c][k]  r == <<c, k>>
         S == AdmitState(FALSE)  e == Eval(S, it.body) IN
     /\ sent' = [sent EXCEPT ![c] = k]
     /\ msgs' = msgs \cup {[type |-> "req", rid |-> r, body |-> it.body, appr |-> it.appr, res |-> NoRes]}
     /\ IF it.appr
        THEN /\ e.ok
             /\ approvals' = [approvals EXCEPT ![r] = [idd |-> e.idd, ver |-> S.pol.ver, approvers |-> S.pol.need]]
        ELSE approvals' = approvals
  /\ UNCHANGED <<db, log, pending, leader, ov, nextId, envPc, lcCount, expCount, hwm, inherited, probe>>

\* The leader takes a request (first time or a retry: msgs never shrinks).
Admit(m) ==
  /\ m.type = "req"
  /\ CanAdmit
  /\ LET r == m.rid  c == r[1]  k == r[2] IN
     IF db.res[r] # NoRes THEN
        /\ msgs' = msgs \cup {Reply(r, db.res[r])}
        /\ UNCHANGED <<db, log, pending, leader, ov, approvals, nextId, sent, envPc, lcCount, expCount, hwm, inherited, probe>>
     ELSE IF DEDUPE = "overlay" /\ InPending(r) THEN FALSE
     ELSE IF EXPIRE = "hwm" /\ k <= hwm[c] THEN
        /\ msgs' = msgs \cup {Reply(r, <<"expired", 0>>)}
        /\ UNCHANGED <<db, log, pending, leader, ov, approvals, nextId, sent, envPc, lcCount, expCount, hwm, inherited, probe>>
     ELSE
       LET S   == AdmitState(FALSE)
           e   == Eval(S, m.body)
           a   == approvals[r]
           aok == ~m.appr \/ ApprCheck(S, r, e)
           ent == MkEntry("apply", r, e, m.appr, NoRes)
           unrel == m.appr /\ e.ok /\ ~aok /\ DiffSame(e, a) /\ a.approvers >= S.pol.need
           dec   == m.appr /\ e.why = "quota" /\ \E i \in Ids : Holds(S, i) /\ S.obj[i].name = "-"
           res == IF e.ok THEN <<"replan", 0>> ELSE <<"rejected", 0>>
       IN IF e.ok /\ aok THEN
            /\ pending' = Append(pending, ent)
            /\ ov' = [ov EXCEPT ![leader] = ApplyE(ov[leader], ent)]
            /\ nextId' = IF e.newid THEN nextId + 1 ELSE nextId
            /\ msgs' = IF EARLYREPLY THEN msgs \cup {Reply(r, <<"ok", 0>>)} ELSE msgs
            /\ UNCHANGED <<db, log, leader, approvals, sent, envPc, lcCount, expCount, hwm, inherited, probe>>
          ELSE
            /\ probe' = probe \cup (IF unrel THEN {"unrel"} ELSE {}) \cup (IF dec THEN {"dec"} ELSE {})
            /\ IF REJECTSTORED
               THEN /\ pending' = Append(pending, MkEntry("reject", r, Fail("x"), m.appr, res))
                    /\ msgs' = msgs
               ELSE /\ pending' = pending
                    /\ msgs' = msgs \cup {Reply(r, res)}
            /\ UNCHANGED <<db, log, leader, ov, approvals, nextId, sent, envPc, lcCount, expCount, hwm, inherited>>

\* Writes by other actors: deletes, retirement completions, recreates, policy
\* changes and controller decisions, in script order. A rejected one waits.
EnvStep ==
  /\ envPc <= Len(EnvScript)
  /\ CanAdmit
  /\ LET b == EnvScript[envPc]  S == AdmitState(b.name = "-" /\ b.op = "create")
         e == Eval(S, b)  ent == MkEntry("env", EnvRid, e, FALSE, NoRes) IN
     /\ e.ok
     /\ pending' = Append(pending, ent)
     /\ ov' = [ov EXCEPT ![leader] = ApplyE(ov[leader], ent)]
     /\ nextId' = IF e.newid THEN nextId + 1 ELSE nextId
     /\ envPc' = envPc + 1
  /\ UNCHANGED <<db, log, leader, msgs, approvals, sent, lcCount, expCount, hwm, inherited, probe>>

\* The head of pending commits: its rows and its result land in one step.
Commit ==
  /\ pending # <<>>
  /\ LET e   == Head(pending)
         rev == Len(log) + 1
         res == IF e.kind = "apply" THEN (IF EARLYREPLY THEN <<"ok", 0>> ELSE <<"ok", rev>>) ELSE e.res
         isReq == e.rid \in Rids IN
     /\ log' = Append(log, [e EXCEPT !.need = db.pol.need, !.res = res])
     /\ db' = [ApplyE(db, e) EXCEPT !.res = IF isReq /\ STORERESULT
                                            THEN [db.res EXCEPT ![e.rid] = res] ELSE db.res]
     /\ pending' = Tail(pending)
     /\ msgs' = IF isReq /\ ~(EARLYREPLY /\ e.kind = "apply") THEN msgs \cup {Reply(e.rid, res)} ELSE msgs
     /\ IF NEWLEADER = "wait" /\ inherited > 0
        THEN /\ inherited' = inherited - 1
             /\ ov' = [ov EXCEPT ![leader] = ApplyE(ov[leader], e)]
        ELSE UNCHANGED <<inherited, ov>>
  /\ UNCHANGED <<leader, approvals, nextId, sent, envPc, lcCount, expCount, hwm, probe>>

\* Node n becomes leader; its log holds the first k uncommitted entries.
LeaderChange(n, k) ==
  /\ lcCount < MaxLC
  /\ n # leader
  /\ k \in 0..Len(pending)
  /\ LET kept == SubSeq(pending, 1, k) IN
     /\ pending' = kept
     /\ ov' = [ov EXCEPT ![n] = CASE NEWLEADER = "rebuild"   -> ApplyAll(Proj(db), kept)
                                  [] NEWLEADER = "committed" -> Proj(db)
                                  [] NEWLEADER = "stale"     -> ov[n]
                                  [] NEWLEADER = "wait"      -> Proj(db)]
     /\ inherited' = IF NEWLEADER = "wait" THEN k ELSE 0
  /\ leader' = n
  /\ lcCount' = lcCount + 1
  /\ UNCHANGED <<db, log, msgs, approvals, nextId, sent, envPc, expCount, hwm, probe>>

\* The server forgets a stored request ID.
Expire(r) ==
  /\ EXPIRE # "none"
  /\ expCount < MaxExpire
  /\ db.res[r] # NoRes
  /\ db' = [db EXCEPT !.res[r] = NoRes]
  /\ hwm' = IF EXPIRE = "hwm" THEN [hwm EXCEPT ![r[1]] = IF r[2] > @ THEN r[2] ELSE @] ELSE hwm
  /\ expCount' = expCount + 1
  /\ UNCHANGED <<log, pending, leader, ov, msgs, approvals, nextId, sent, envPc, lcCount, inherited, probe>>

Next ==
  \/ \E c \in Clients : Send(c)
  \/ \E m \in msgs : Admit(m)
  \/ EnvStep
  \/ Commit
  \/ \E n \in Nodes, k \in 0..MaxPending : LeaderChange(n, k)
  \/ \E r \in Rids : Expire(r)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK == /\ leader \in Nodes
          /\ Len(pending) <= MaxPending
          /\ nextId \in 1..(MaxIds + 1)

QuotaOK == Used(db) <= Quota                                               \* Q1
NoDangling == \A j \in Ids : Holds(db, j) /\ db.obj[j].rsv =>               \* Q2
                 db.obj[db.obj[j].refId].phase = "live"
NameUnique == \A i, j \in Ids : (i # j /\ Holds(db, i) /\ Holds(db, j)      \* Q3
                 /\ db.obj[i].name # "-") => db.obj[i].name # db.obj[j].name
ApplyIsApproved == \A j \in 1..Len(log) :                                   \* Q4
                 (log[j].kind = "apply" /\ log[j].appr) =>
                    /\ log[j].idd = approvals[log[j].rid].idd
                    /\ approvals[log[j].rid].approvers >= log[j].need
AtMostOnce == \A r \in Rids :                                               \* Q5
                 Cardinality({j \in 1..Len(log) : log[j].rid = r /\ log[j].kind = "apply"}) <= 1
OneResult == \A m1, m2 \in msgs :                                           \* Q5
                 (m1.type = "rep" /\ m2.type = "rep" /\ m1.rid = m2.rid
                  /\ m1.res[1] # "expired" /\ m2.res[1] # "expired") => m1.res = m2.res

\* G3 alternative: promise one result only for applied requests (a rejection is
\* "not applied"; a retry is a new attempt).
OneAppliedResult == \A m1, m2 \in msgs :
                 (m1.type = "rep" /\ m2.type = "rep" /\ m1.rid = m2.rid
                  /\ m1.res[1] = "ok" /\ m2.res[1] = "ok") => m1.res = m2.res

\* Probes, expected to fail so that TLC prints a trace.
NoUnrelatedInvalidation == "unrel" \notin probe
NoDecisionInvalidation  == "dec" \notin probe
=============================================================================
