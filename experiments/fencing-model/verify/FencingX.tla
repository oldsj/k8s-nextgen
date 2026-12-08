---------------------------- MODULE FencingX ----------------------------
(* Verifier's copy of Fencing.tla: adds MUT (planted bugs) and reachability checks. *)
(* A model of ADR 0019's fencing rules for a two-copy Portable volume.   *)
(* Copies a and b; a starts as the holder at epoch 1. Variants are set   *)
(* by the constants below; see the MC_*.cfg files and PLAN.md.            *)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS a, b, W, CP,
          WITMODE,    \* TRUE: voters are a, b, W. FALSE: voters are a, b, CP.
          PROPOSERS,  \* "cp": only CP proposes. "any": any voter may propose degraded.
                      \* "twotie": the rejected design (CP counts {a,b,CP}, others {a,b,W}).
          DEGRADED,   \* CP may propose running degraded on one copy
          FORCELOSS,  \* a person may promote a copy that is not current
          FLFIX,      \* ...but only once the old holder has accepted the new epoch
          REJOIN,     \* "off", "naive" (epoch advance, both copies current at commit),
                      \* "fix" (epoch advance, current only after resync), "noepoch"
          RESTART,    \* "resume": a copy resumes as holder from its durable conf.
                      \* "grant": it waits for a grant (an old grant may be redelivered).
          RESTORE,    \* "off", "asis", "fix"
          ADOPT,      \* G7: a replica adopts a higher epoch from a replicated write
          ONEPENDING, \* CP proposes only when it has no uncommitted proposal
          VOTECHECK,  \* a voter refuses a holder outside its own conf's copies
          STAY,       \* no replacement while CP cannot reach the holder
          BUG,        \* planted bug: a copy accepts writes from a lower epoch
          NETPAT,     \* restrict the network to the named partition patterns
          MaxEpoch, MaxWrites, MaxNetChanges, MaxCrashes,
          NETK,       \* verifier: 99 any link set; k in 0..63 the one link set Net may switch to
          MUT,        \* verifier: name of a planted bug, or "none"
          LIVECASE    \* 0: safety run. 1..12: the partition cases of the liveness table

Copies == {a, b}
Other(c) == IF c = a THEN b ELSE a
Nodes  == IF WITMODE THEN {a, b, W, CP} ELSE {a, b, CP}
Pairs  == {{x, y} : x \in Nodes, y \in Nodes} \ {{x} : x \in Nodes}
Voters == IF WITMODE THEN {a, b, W} ELSE {a, b, CP}
VoterSet(p) == IF PROPOSERS = "twotie"
                 THEN (IF p = CP THEN {a, b, CP} ELSE {a, b, W})
                 ELSE Voters
Proposers == CASE PROPOSERS = "cp"     -> {CP}
               [] PROPOSERS = "any"    -> {CP} \cup Voters
               [] PROPOSERS = "twotie" -> {CP} \cup Nodes
VoterSetM(p) == VoterSet(p) \cup (IF MUT = "cpvoter" /\ p = CP THEN {CP} ELSE {})
Majority(S, p) == 2 * Cardinality(S \cap VoterSetM(p)) > Cardinality(VoterSet(p))

Range(s) == {s[i] : i \in DOMAIN s}
IsPrefix(s, t) == Len(s) <= Len(t) /\ SubSeq(t, 1, Len(s)) = s
Upto(s, w) == SubSeq(s, 1, CHOOSE i \in DOMAIN s : s[i] = w)
Max(S) == CHOOSE x \in S : \A y \in S : y <= x

C1 == [h |-> a, cs |-> Copies]

\* Liveness cases. P = a (holder), R = b (replica).
CutFor(k) == CASE k = 2  -> {p \in Pairs : a \notin p}
               [] k = 3  -> {p \in Pairs : b \notin p}
               [] k = 4  -> {p \in Pairs : CP \notin p}
               [] k = 5  -> {p \in Pairs : W \notin p}
               [] k = 6  -> {{a, W}, {b, CP}} \cap Pairs
               [] k = 7  -> {{a, CP}, {b, W}} \cap Pairs
               [] k = 8  -> {{a, b}, {CP, W}} \cap Pairs
               [] k = 9  -> Pairs \ {{a, b}}
               [] k = 10 -> {}
               [] OTHER  -> Pairs
\* NETPAT: the network only takes the named partition patterns (a reduction).
PairSeq == <<{a, b}, {a, W}, {a, CP}, {b, W}, {b, CP}, {W, CP}>>
LK(k) == {PairSeq[i] : i \in {j \in 1..6 : (k \div (2^(j-1))) % 2 = 1}} \cap Pairs
LinkChoices == IF NETPAT THEN {CutFor(k) : k \in 1..10} ELSE SUBSET Pairs
DeadFor(k) == CASE k = 11 -> {CP, b}
                [] k = 12 -> {a}
                [] OTHER  -> {}
\* LIVECASE = 99: the cut picks any of the twelve cases (run with -continue).
LiveCases == IF LIVECASE = 99 THEN 1..12 ELSE {LIVECASE}

VARIABLES epoch, conf, log, rep, active, store, backup, restored,
          up, links, msgs, nW, nNet, nCrash, nRestore, acks, badPromo, cutW, cutK

vars == <<epoch, conf, log, rep, active, store, backup, restored,
          up, links, msgs, nW, nNet, nCrash, nRestore, acks, badPromo, cutW, cutK>>

Dead == IF cutK > 0 THEN DeadFor(cutK) ELSE {}
Link(x, y)  == x = y \/ {x, y} \in links
Reach(x, y) == x \in up /\ y \in up /\ Link(x, y)
Acked == {r.w : r \in acks}

Init ==
  /\ epoch = [n \in Nodes |-> 1]
  /\ conf = [n \in Nodes |-> C1]
  /\ log = [c \in Copies |-> <<>>]
  /\ rep = [c \in Copies |-> 1]
  /\ active = [c \in Copies |-> c = a]
  /\ store = [e |-> 1, conf |-> C1, cur |-> Copies]
  /\ backup = [st |-> [e |-> 1, conf |-> C1, cur |-> Copies], cpe |-> 1]
  /\ restored = FALSE
  /\ up = Nodes
  /\ links = Pairs
  /\ msgs = {[t |-> "grant", from |-> CP, e |-> 1, conf |-> C1]}
  /\ nW = 0 /\ nNet = 0 /\ nCrash = 0 /\ nRestore = 0
  /\ acks = {}
  /\ badPromo = FALSE
  /\ cutW = -1
  /\ cutK = 0

----------------------------------------------------------------------------
(* The data path: protocol C, the replica mirrors the holder's log.       *)

ReplMsgs(c, l) ==
  {[t |-> "repl", from |-> c, to |-> r, e |-> epoch[c], log |-> l]
     : r \in conf[c].cs \ {c}}

Write(c) ==
  /\ c \in up /\ active[c] /\ nW < MaxWrites
  /\ LET l == Append(log[c], nW + 1) IN
       /\ log' = [log EXCEPT ![c] = l]
       /\ msgs' = msgs \cup ReplMsgs(c, l)
  /\ nW' = nW + 1
  /\ UNCHANGED <<epoch, conf, rep, active, store, backup, restored, up, links,
                 nNet, nCrash, nRestore, acks, badPromo, cutW, cutK>>

\* Resend the whole log (resync after a rejoin or a reconnect).
Sync(c) ==
  /\ REJOIN # "off"
  /\ c \in up /\ active[c]
  /\ ~(ReplMsgs(c, log[c]) \subseteq msgs)
  /\ msgs' = msgs \cup ReplMsgs(c, log[c])
  /\ UNCHANGED <<epoch, conf, log, rep, active, store, backup, restored, up, links,
                 nW, nNet, nCrash, nRestore, acks, badPromo, cutW, cutK>>

RecvRepl(r) ==
  \E m \in msgs :
    /\ m.t = "repl" /\ m.to = r /\ Reach(m.from, r)
    /\ (BUG \/ m.e >= epoch[r] \/ (MUT = "oldwrite" /\ Len(m.log) > Len(log[r])))                         \* reject an older epoch
    /\ (m.e # rep[r] \/ Len(m.log) >= Len(log[r]))      \* in-order within an epoch
    /\ LET rack == [t |-> "rack", from |-> r, to |-> m.from, e |-> m.e, log |-> m.log] IN
       /\ ~(log[r] = m.log /\ rep[r] = m.e /\ rack \in msgs)
       /\ msgs' = msgs \cup {rack}
    /\ log' = [log EXCEPT ![r] = m.log]
    /\ rep' = [rep EXCEPT ![r] = m.e]
    /\ IF m.e > epoch[r]
         THEN /\ active' = [active EXCEPT ![r] = FALSE]
              /\ IF ADOPT THEN /\ epoch' = [epoch EXCEPT ![r] = m.e]
                               /\ conf' = [conf EXCEPT ![r] = [h |-> m.from, cs |-> Copies]]
                          ELSE UNCHANGED <<epoch, conf>>
         ELSE UNCHANGED <<active, epoch, conf>>
    /\ UNCHANGED <<store, backup, restored, up, links, nW, nNet, nCrash, nRestore,
                   acks, badPromo, cutW, cutK>>

\* The holder acknowledges w once every other copy in its conf has acked a
\* replicated log containing w at the holder's epoch.
Ack(c) ==
  /\ c \in up /\ active[c]
  /\ \E w \in Range(log[c]) :
       /\ w \notin Acked
       /\ \A r \in conf[c].cs \ {c} :
            \E m \in msgs : /\ m.t = "rack" /\ m.from = r /\ m.to = c
                            /\ m.e = epoch[c] /\ (MUT = "earlyack" \/ w \in Range(m.log))
       /\ acks' = acks \cup {[w |-> w, by |-> c, e |-> epoch[c], hist |-> Upto(log[c], w),
                                n |-> Cardinality(acks) + 1, solo |-> conf[c].cs = {c}]}
  /\ UNCHANGED <<epoch, conf, log, rep, active, store, backup, restored, up, links,
                 msgs, nW, nNet, nCrash, nRestore, badPromo, cutW, cutK>>

----------------------------------------------------------------------------
(* Authority: proposals, votes, commits, grants.                          *)

\* What proposer p may propose: a set of [conf, cur, force].
CPKinds ==
  LET H == store.conf.h  S == store.conf.cs  cur == store.cur
      stayOK(h) == ~STAY \/ h = H \/ Reach(CP, H)
  IN  (IF S = Copies
         THEN {[conf |-> [h |-> h, cs |-> Copies], cur |-> cur, oldh |-> CP] : h \in {x \in (IF MUT = "noncurrent" THEN Copies ELSE cur) \ {H} : stayOK(x)}}
         ELSE {})
      \cup (IF DEGRADED /\ S = Copies
              THEN {[conf |-> [h |-> h, cs |-> {h}], cur |-> {h}, oldh |-> CP] : h \in {x \in cur : stayOK(x)}}
              ELSE {})
      \cup (IF REJOIN \in {"naive", "fix"} /\ S # Copies
              THEN {[conf |-> [h |-> H, cs |-> Copies],
                     cur |-> IF REJOIN = "naive" THEN Copies ELSE cur, oldh |-> CP]}
              ELSE {})
      \cup (IF FORCELOSS
              THEN {[conf |-> [h |-> h, cs |-> {h}], cur |-> {h}, oldh |-> H] : h \in Copies \ cur}
              ELSE {})

\* A voter other than CP may propose degraded for the holder it knows.
OtherKinds(p) ==
  IF conf[p].cs = Copies /\ (p \in Copies => conf[p].h = p) /\ ~(MUT \in {"holderprop", "activeprop"} /\ p = W)
     /\ ~(MUT = "activeprop" /\ p \in Copies /\ ~active[p])
    THEN {[conf |-> [h |-> conf[p].h, cs |-> {conf[p].h}], cur |-> {conf[p].h}, oldh |-> CP]}
    ELSE {}

Propose(p) ==
  /\ p \in up /\ p \in Proposers
  /\ (p = CP \/ DEGRADED)
  /\ ~(p = CP /\ restored)
  /\ (ONEPENDING /\ p = CP => epoch[CP] = store.e)   \* G6 fix: no new proposal while one is pending
  /\ epoch[p] + 1 <= MaxEpoch
  /\ \E k \in (IF p = CP THEN CPKinds ELSE OtherKinds(p)) :
       LET e == epoch[p] + 1
           pm == [t |-> "prop", from |-> p, e |-> e, conf |-> k.conf, cur |-> k.cur, oldh |-> k.oldh]
           self == IF p \in VoterSetM(p) THEN {[t |-> "acc", from |-> p, to |-> p, e |-> e, conf |-> k.conf]} ELSE {}
       IN /\ msgs' = msgs \cup {pm} \cup self
          /\ epoch' = [epoch EXCEPT ![p] = e]
          /\ conf' = IF p \in VoterSet(p) THEN [conf EXCEPT ![p] = k.conf] ELSE conf
          /\ active' = IF p \in Copies THEN [active EXCEPT ![p] = FALSE] ELSE active
  /\ UNCHANGED <<log, rep, store, backup, restored, up, links, nW, nNet, nCrash,
                 nRestore, acks, badPromo, cutW, cutK>>

Vote(v) ==
  \E m \in msgs :
    /\ m.t = "prop" /\ v # m.from /\ v \in VoterSet(m.from)
    /\ Reach(m.from, v)
    /\ (m.e > epoch[v] \/ (MUT = "votetwice" /\ m.e = epoch[v] /\ m.conf # conf[v]))
    /\ ~(v = CP /\ restored)
    /\ (VOTECHECK => m.conf.h \in conf[v].cs)
    /\ epoch' = [epoch EXCEPT ![v] = m.e]
    /\ conf' = [conf EXCEPT ![v] = m.conf]
    /\ active' = IF v \in Copies /\ MUT # "novotefence" THEN [active EXCEPT ![v] = FALSE] ELSE active
    /\ msgs' = msgs \cup {[t |-> "acc", from |-> v, to |-> m.from, e |-> m.e, conf |-> m.conf]}
    /\ UNCHANGED <<log, rep, store, backup, restored, up, links, nW, nNet, nCrash,
                   nRestore, acks, badPromo, cutW, cutK>>

Commit(p) ==
  \E m \in msgs :
    /\ m.t = "prop" /\ m.from = p /\ p \in up
    /\ Majority({v \in Nodes : [t |-> "acc", from |-> v, to |-> p, e |-> m.e, conf |-> m.conf] \in msgs}, p)
    /\ (p = CP => m.e > store.e)
    \* FLFIX: accepting data loss commits only once the old holder has accepted it.
    /\ (FLFIX /\ m.oldh # CP => [t |-> "acc", from |-> m.oldh, to |-> p, e |-> m.e, conf |-> m.conf] \in msgs)
    /\ LET g == [t |-> "grant", from |-> p, e |-> m.e, conf |-> m.conf] IN
       /\ g \notin msgs
       /\ msgs' = msgs \cup {g}
    /\ store' = IF p = CP THEN [e |-> m.e, conf |-> m.conf, cur |-> m.cur] ELSE store
    /\ UNCHANGED <<epoch, conf, log, rep, active, backup, restored, up, links, nW,
                   nNet, nCrash, nRestore, acks, badPromo, cutW, cutK>>

RecvGrant(c) ==
  \E m \in msgs :
    /\ m.t = "grant" /\ m.conf.h = c /\ Reach(m.from, c)
    /\ (m.e >= epoch[c] \/ MUT = "stalegrant")
    /\ ~(active[c] /\ epoch[c] = m.e /\ conf[c] = m.conf)
    /\ epoch' = [epoch EXCEPT ![c] = m.e]
    /\ conf' = [conf EXCEPT ![c] = m.conf]
    /\ active' = [active EXCEPT ![c] = TRUE]
    \* A promotion is bad if the copy misses an acked write and no copy holds a
    \* newer epoch (a stale holder that is already fenced is not a promotion).
    /\ badPromo' = (badPromo \/ (~(Acked \subseteq Range(log[c])) /\ m.e >= epoch[Other(c)]))
    /\ UNCHANGED <<log, rep, store, backup, restored, up, links, msgs, nW, nNet,
                   nCrash, nRestore, acks, cutW, cutK>>

\* Rejoin without an epoch advance: CP tells the holder to replicate again.
RejoinNoEpoch ==
  /\ REJOIN = "noepoch" /\ store.conf.cs # Copies
  /\ Reach(CP, store.conf.h)
  /\ LET H == store.conf.h IN
     /\ store' = [store EXCEPT !.conf = [h |-> H, cs |-> Copies], !.cur = Copies]
     /\ conf' = IF conf[H] = store.conf THEN [conf EXCEPT ![H] = [h |-> H, cs |-> Copies]] ELSE conf
  /\ UNCHANGED <<epoch, log, rep, active, backup, restored, up, links, msgs, nW,
                 nNet, nCrash, nRestore, acks, badPromo, cutW, cutK>>

\* REJOIN = "fix": a copy becomes current once it has acked the holder's
\* resync at the store's epoch, and the holder reports it.
MarkCurrent(c) ==
  /\ REJOIN = "fix" /\ c \in store.conf.cs \ store.cur
  /\ Reach(CP, store.conf.h)
  /\ \E m \in msgs : m.t = "rack" /\ m.from = c /\ m.to = store.conf.h /\ (MUT = "rejoinany" \/ m.e = store.e)
  /\ store' = [store EXCEPT !.cur = @ \cup {c}]
  /\ UNCHANGED <<epoch, conf, log, rep, active, backup, restored, up, links, msgs,
                 nW, nNet, nCrash, nRestore, acks, badPromo, cutW, cutK>>

----------------------------------------------------------------------------
(* Failures and the store restore.                                        *)

Crash(n) ==
  /\ LIVECASE = 0
  /\ n \in up /\ nCrash < MaxCrashes
  /\ up' = up \ {n}
  /\ nCrash' = nCrash + 1
  /\ active' = IF n \in Copies THEN [active EXCEPT ![n] = FALSE] ELSE active
  /\ UNCHANGED <<epoch, conf, log, rep, store, backup, restored, links, msgs, nW,
                 nNet, nRestore, acks, badPromo, cutW, cutK>>

Restart(n) ==
  /\ n \notin up /\ n \notin Dead
  /\ up' = up \cup {n}
  /\ active' = IF n \in Copies /\ RESTART = "resume"
                 THEN [active EXCEPT ![n] = (conf[n].h = n)]
                 ELSE active
  /\ badPromo' = IF n \in Copies /\ RESTART = "resume" /\ conf[n].h = n
                   THEN badPromo \/ (~(Acked \subseteq Range(log[n])) /\ epoch[n] >= epoch[Other(n)])
                   ELSE badPromo
  /\ IF MUT = "nopersist"
       THEN /\ epoch' = [epoch EXCEPT ![n] = IF n \in Copies THEN rep[n] ELSE IF n = CP THEN @ ELSE 1]
            /\ conf' = [conf EXCEPT ![n] = IF n = W THEN C1 ELSE @]
       ELSE UNCHANGED <<epoch, conf>>
  /\ UNCHANGED <<log, rep, store, backup, restored, links, msgs, nW,
                 nNet, nCrash, nRestore, acks, cutW, cutK>>

Net ==
  /\ LIVECASE = 0
  /\ nNet < MaxNetChanges
  /\ \E L \in (IF NETK < 64 THEN {LK(NETK)} ELSE SUBSET Pairs) :
       /\ L # links
       /\ links' = L
  /\ nNet' = nNet + 1
  /\ UNCHANGED <<epoch, conf, log, rep, active, store, backup, restored, up, msgs,
                 nW, nCrash, nRestore, acks, badPromo, cutW, cutK>>

\* Liveness: one step from a healthy state to the final partition.
Cut ==
  /\ LIVECASE > 0 /\ cutW < 0
  /\ \E k \in LiveCases :
       /\ cutK' = k
       /\ links' = CutFor(k)
       /\ up' = up \ DeadFor(k)
       /\ active' = [c \in Copies |-> active[c] /\ c \notin DeadFor(k)]
  /\ cutW' = nW
  /\ UNCHANGED <<epoch, conf, log, rep, store, backup, restored, msgs, nW, nNet,
                 nCrash, nRestore, acks, badPromo>>

TakeBackup ==
  /\ RESTORE # "off" /\ nRestore = 0
  /\ backup # [st |-> store, cpe |-> epoch[CP]]
  /\ backup' = [st |-> store, cpe |-> epoch[CP]]
  /\ UNCHANGED <<epoch, conf, log, rep, active, store, restored, up, links, msgs,
                 nW, nNet, nCrash, nRestore, acks, badPromo, cutW, cutK>>

RestoreCP ==
  /\ RESTORE # "off" /\ nRestore = 0
  /\ backup.st # store
  /\ store' = backup.st
  /\ epoch' = [epoch EXCEPT ![CP] = backup.cpe]
  /\ conf' = [conf EXCEPT ![CP] = backup.st.conf]
  /\ restored' = (RESTORE = "fix")
  /\ nRestore' = 1
  /\ UNCHANGED <<log, rep, active, backup, up, links, msgs, nW, nNet, nCrash,
                 acks, badPromo, cutW, cutK>>

\* The fix: after a restore, CP neither proposes nor votes until it has
\* read both copies' epochs and configurations.
RC == IF MUT = "holderonly" THEN {store.conf.h} ELSE Copies
Reconcile ==
  /\ restored /\ \A c \in RC : Reach(CP, c)
  /\ LET top == Max({epoch[c] : c \in RC} \cup {epoch[CP]})
         x   == CHOOSE c \in RC : epoch[c] = Max({epoch[d] : d \in RC})
     IN /\ epoch' = [epoch EXCEPT ![CP] = top]
        /\ store' = [e |-> epoch[x], conf |-> conf[x], cur |-> {conf[x].h}]
        /\ conf' = [conf EXCEPT ![CP] = conf[x]]
  /\ restored' = FALSE
  /\ UNCHANGED <<log, rep, active, backup, up, links, msgs, nW, nNet, nCrash,
                 nRestore, acks, badPromo, cutW, cutK>>

----------------------------------------------------------------------------

Next ==
  \/ \E c \in Copies : Write(c) \/ Sync(c) \/ RecvRepl(c) \/ Ack(c) \/ RecvGrant(c)
                       \/ MarkCurrent(c)
  \/ \E n \in Nodes : Propose(n) \/ Vote(n) \/ Commit(n) \/ Crash(n) \/ Restart(n)
  \/ Net \/ Cut \/ RejoinNoEpoch \/ TakeBackup \/ RestoreCP \/ Reconcile

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
(* Invariants.                                                            *)

TypeOK ==
  /\ \A n \in Nodes : epoch[n] \in 1..MaxEpoch
  /\ nW \in 0..MaxWrites
  /\ Acked \subseteq 1..MaxWrites

\* A: one writer per epoch, and one history overall.
OneWriterPerEpoch == \A r1, r2 \in acks : r1.e = r2.e => r1.by = r2.by
SingleHistory == \A r1, r2 \in acks : IsPrefix(r1.hist, r2.hist) \/ IsPrefix(r2.hist, r1.hist)
\* A, in time: no copy acks alone (degraded, so no replica can fence it) at an
\* older epoch after another copy acked at a newer one. Used where data loss is
\* accepted, since SingleHistory fails by design there. A late ack that needed
\* the replica is not counted: the replica held the write before it moved on.
NoStaleAck == \A r1, r2 \in acks :
                (r2.n < r1.n /\ r1.e < r2.e /\ r1.by # r2.by) => ~r1.solo
\* B: no promotion of a copy that misses an acked write; acked writes survive.
NoBadPromotion == ~badPromo
AckedSurvives == \A w \in Acked : \E c \in Copies : w \in Range(log[c])

\* Liveness probe: a violation means a write was acked after the cut.
NoAckAfterCut == cutW < 0 \/ \A r \in acks : r.w <= cutW

EpochConstraint == \A n \in Nodes : epoch[n] <= MaxEpoch
\* Optional: no epoch advance before the cut (to show a partition's own trace).
CutFirst == cutW >= 0 \/ \A n \in Nodes : epoch[n] = 1

----------------------------------------------------------------------------
(* Verifier: reachability checks. Each states that a dangerous situation  *)
(* never happens; TLC must violate it for the safety result to mean much.  *)
MaxEp == Max({epoch[n] : n \in Nodes})
R_HolderNeverIsolated == ~\E c \in Copies : active[c] /\ \A n \in Nodes \ {c} : ~Link(c, n)
R_NoSoloAck == \A r \in acks : ~r.solo
R_ReplicaNeverPromoted == ~active[b]
R_ReplicaNeverAcks == \A r \in acks : r.by = a
R_NoFailoverAfterAck == ~(active[b] /\ \E r \in acks : r.by = a)
R_NoFailoverAfterSoloAck == ~(active[b] /\ \E r \in acks : r.by = a /\ r.solo)
R_NoRestart == ~(nCrash > 0 /\ up = Nodes)
R_NoRestore == nRestore = 0
R_NoNet == nNet = 0
R_LinksNot(k) == links # LK(k)
R_NoStaleActive == \A c \in Copies : active[c] => epoch[c] = MaxEp
R_NoFencedActive == \A c \in Copies : active[c] => ~\E g \in msgs : g.t = "grant" /\ g.e > epoch[c]
R_AtMostOneAck == Cardinality(acks) <= 1
R_NoLiveFailoverAfterSoloAck == ~(active[b] /\ epoch[b] = MaxEp /\ \E r \in acks : r.by = a /\ r.solo)
R_NoAcksByBoth == ~(\E r1, r2 \in acks : r1.by # r2.by)
R_NoForcedAfterSoloAck == ~\E m \in msgs : m.t = "prop" /\ m.oldh # CP /\
                       [t |-> "grant", from |-> m.from, e |-> m.e, conf |-> m.conf] \in msgs /\
                       \E r \in acks : r.solo /\ r.by = m.oldh /\ r.e < m.e
R_NoTwoActive == ~(active[a] /\ active[b])
R_NoWitnessCommit == ~\E m \in msgs : m.t = "acc" /\ m.from = W /\
                        [t |-> "grant", from |-> m.to, e |-> m.e, conf |-> m.conf] \in msgs
R_NoOtherProposerCommit == ~\E m \in msgs : m.t = "grant" /\ m.from # CP
R_NoRejoinCurrent == ~((\E r \in acks : r.solo) /\ store.cur = Copies)
R_NoForcedCommit == ~\E m \in msgs : m.t = "prop" /\ m.oldh # CP /\
                       [t |-> "grant", from |-> m.from, e |-> m.e, conf |-> m.conf] \in msgs
R_NoRestoredCommit == ~(nRestore = 1 /\ ~restored /\ store.e > 1 /\ store # backup.st)
\* action checks (PROPERTY): a copy restarts and is holder again; a write lands at a stale epoch
P_NoRestartToHolder == [][~\E c \in Copies : c \notin up /\ c \in up' /\ active'[c]]_vars
P_NoRestartThenHolder == [][~\E c \in Copies : ~active[c] /\ active'[c] /\ nCrash > 0 /\ up = Nodes]_vars
P_NoLateWrite == [][\A r \in Copies : log'[r] # log[r] => ~\E g \in msgs : g.t = "grant" /\ g.e > rep'[r]]_vars
P_NoCommitAfterRestore == [][~(nRestore = 1 /\ store' # store /\ store'.e > store.e)]_vars
=============================================================================
