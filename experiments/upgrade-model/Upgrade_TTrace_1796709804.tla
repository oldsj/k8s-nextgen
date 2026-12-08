---- MODULE Upgrade_TTrace_1796709804 ----
EXTENDS Sequences, TLCExt, Toolbox, Upgrade_TEConstants, Naturals, TLC, Upgrade

_expression ==
    LET Upgrade_TEExpression == INSTANCE Upgrade_TEExpression
    IN Upgrade_TEExpression!expression
----

_trace ==
    LET Upgrade_TETrace == INSTANCE Upgrade_TETrace
    IN Upgrade_TETrace!trace
----

_inv ==
    ~(
        TLCGet("level") = Len(_TETrace)
        /\
        leader = (m1)
        /\
        halted = ((m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE))
        /\
        away = ((a1 :> FALSE @@ a2 :> FALSE))
        /\
        lay = ((m1 :> {"f1", "f2", "f0"} @@ m2 :> {"f1", "f2", "f0"} @@ m3 :> {"f1", "f2", "f0"}))
        /\
        log = (<<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2], [v |-> 2, t |-> "final", w |-> 2, f |-> {}, a |-> "none"]>>)
        /\
        applied = ((m1 :> 3 @@ m2 :> 3 @@ m3 :> 3))
        /\
        bin = ((m1 :> 2 @@ m2 :> 2 @@ m3 :> 2))
        /\
        g = ([hiCV |-> 2, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> TRUE])
        /\
        got = ((a1 :> 0 @@ a2 :> 1))
        /\
        n = ([w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0])
        /\
        seen = ((a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]))
        /\
        aver = ((a1 :> 1 @@ a2 :> 0))
        /\
        localCV = ((m1 :> 2 @@ m2 :> 2 @@ m3 :> 2))
        /\
        reported = ((m1 :> 2 @@ m2 :> 2 @@ m3 :> 2))
        /\
        fb = ((m1 :> 1 @@ m2 :> 1 @@ m3 :> 1))
    )
----

_init ==
    /\ leader = _TETrace[1].leader
    /\ lay = _TETrace[1].lay
    /\ reported = _TETrace[1].reported
    /\ log = _TETrace[1].log
    /\ g = _TETrace[1].g
    /\ n = _TETrace[1].n
    /\ applied = _TETrace[1].applied
    /\ localCV = _TETrace[1].localCV
    /\ fb = _TETrace[1].fb
    /\ aver = _TETrace[1].aver
    /\ halted = _TETrace[1].halted
    /\ bin = _TETrace[1].bin
    /\ got = _TETrace[1].got
    /\ away = _TETrace[1].away
    /\ seen = _TETrace[1].seen
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ leader  = _TETrace[i].leader
        /\ leader' = _TETrace[j].leader
        /\ lay  = _TETrace[i].lay
        /\ lay' = _TETrace[j].lay
        /\ reported  = _TETrace[i].reported
        /\ reported' = _TETrace[j].reported
        /\ log  = _TETrace[i].log
        /\ log' = _TETrace[j].log
        /\ g  = _TETrace[i].g
        /\ g' = _TETrace[j].g
        /\ n  = _TETrace[i].n
        /\ n' = _TETrace[j].n
        /\ applied  = _TETrace[i].applied
        /\ applied' = _TETrace[j].applied
        /\ localCV  = _TETrace[i].localCV
        /\ localCV' = _TETrace[j].localCV
        /\ fb  = _TETrace[i].fb
        /\ fb' = _TETrace[j].fb
        /\ aver  = _TETrace[i].aver
        /\ aver' = _TETrace[j].aver
        /\ halted  = _TETrace[i].halted
        /\ halted' = _TETrace[j].halted
        /\ bin  = _TETrace[i].bin
        /\ bin' = _TETrace[j].bin
        /\ got  = _TETrace[i].got
        /\ got' = _TETrace[j].got
        /\ away  = _TETrace[i].away
        /\ away' = _TETrace[j].away
        /\ seen  = _TETrace[i].seen
        /\ seen' = _TETrace[j].seen

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("Upgrade_TTrace_1796709804.json", _TETrace)

=============================================================================

 Note that you can extract this module `Upgrade_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `Upgrade_TEExpression.tla` file takes precedence 
  over the module `Upgrade_TEExpression` below).

---- MODULE Upgrade_TEExpression ----
EXTENDS Sequences, TLCExt, Toolbox, Upgrade_TEConstants, Naturals, TLC, Upgrade

expression == 
    [
        \* To hide variables of the `Upgrade` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        leader |-> leader
        ,lay |-> lay
        ,reported |-> reported
        ,log |-> log
        ,g |-> g
        ,n |-> n
        ,applied |-> applied
        ,localCV |-> localCV
        ,fb |-> fb
        ,aver |-> aver
        ,halted |-> halted
        ,bin |-> bin
        ,got |-> got
        ,away |-> away
        ,seen |-> seen
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_leaderUnchanged |-> leader = leader'
        
        \* Format the `leader` variable as Json value.
        \* ,_leaderJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(leader)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_leaderModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].leader # _TETrace[s-1].leader
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE Upgrade_TETrace ----
\*EXTENDS IOUtils, Upgrade_TEConstants, TLC, Upgrade
\*
\*trace == IODeserialize("Upgrade_TTrace_1796709804.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE Upgrade_TETrace ----
EXTENDS Upgrade_TEConstants, TLC, Upgrade

trace == 
    <<
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),g |-> [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0),g |-> [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0),g |-> [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0),g |-> [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0),g |-> [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 0, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f0"} @@ m3 :> {"f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 0 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 1 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 1 @@ m2 :> 0 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 1 @@ m3 :> 1),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 1),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 1),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 0)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 1),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 0 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 0, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 0, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2]>>,applied |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2]>>,applied |-> (m1 :> 2 @@ m2 :> 1 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2]>>,applied |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 1),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2]>>,applied |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 0, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> TRUE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2]>>,applied |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> TRUE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> TRUE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2]>>,applied |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2]>>,applied |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 1, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2], [v |-> 2, t |-> "final", w |-> 2, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 2, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f2", "f0"} @@ m2 :> {"f1", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2], [v |-> 2, t |-> "final", w |-> 2, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 3 @@ m2 :> 2 @@ m3 :> 2),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 2, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 2 @@ m2 :> 1 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f2", "f0"} @@ m2 :> {"f1", "f2", "f0"} @@ m3 :> {"f1", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2], [v |-> 2, t |-> "final", w |-> 2, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 3 @@ m2 :> 3 @@ m3 :> 2),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 2, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 1),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f2", "f0"} @@ m2 :> {"f1", "f2", "f0"} @@ m3 :> {"f1", "f2", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2], [v |-> 2, t |-> "final", w |-> 2, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 3 @@ m2 :> 3 @@ m3 :> 3),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 2, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> FALSE],got |-> (a1 :> 0 @@ a2 :> 0),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)]),
    ([leader |-> m1,halted |-> (m1 :> FALSE @@ m2 :> FALSE @@ m3 :> FALSE),away |-> (a1 :> FALSE @@ a2 :> FALSE),lay |-> (m1 :> {"f1", "f2", "f0"} @@ m2 :> {"f1", "f2", "f0"} @@ m3 :> {"f1", "f2", "f0"}),log |-> <<[v |-> 1, t |-> "final", w |-> 1, f |-> {}, a |-> "none"], [v |-> 0, t |-> "assign", w |-> 2, f |-> {}, a |-> a2], [v |-> 2, t |-> "final", w |-> 2, f |-> {}, a |-> "none"]>>,applied |-> (m1 :> 3 @@ m2 :> 3 @@ m3 :> 3),bin |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),g |-> [hiCV |-> 2, hiBeh |-> 0, f1w |-> FALSE, bad2 |-> FALSE, bad3 |-> FALSE, bad4 |-> FALSE, bad5 |-> TRUE],got |-> (a1 :> 0 @@ a2 :> 1),n |-> [w |-> 0, rb |-> 0, d |-> 0, as |-> 1, aw |-> 1, rs |-> 0, re |-> 0],seen |-> (a1 :> [ver |-> 1, reach |-> TRUE] @@ a2 :> [ver |-> 0, reach |-> FALSE]),aver |-> (a1 :> 1 @@ a2 :> 0),localCV |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),reported |-> (m1 :> 2 @@ m2 :> 2 @@ m3 :> 2),fb |-> (m1 :> 1 @@ m2 :> 1 @@ m3 :> 1)])
    >>
----


=============================================================================

---- MODULE Upgrade_TEConstants ----
EXTENDS Upgrade

CONSTANTS m1, m2, m3, a1, a2

=============================================================================

---- CONFIG Upgrade_TTrace_1796709804 ----
CONSTANTS
    MaxRel = 2
    EXPANDGATE = "atfinal1"
    EXPANDBY = "leader"
    START = "window"
    REPORT = "stale"
    APPLYUNKNOWN = "halt"
    FROZEN = FALSE
    PRESERVE = TRUE
    CATCHUP = TRUE
    LAG = FALSE
    GATE = "cluster"
    AGENTREF = "cluster"
    AGENTWIN = TRUE
    RECHECK = FALSE
    SKIP = FALSE
    RESTORE = "off"
    RESTOREFIX = FALSE
    REINSTALL = FALSE
    ROLLOUTWIN = TRUE
    MaxRollbacks = 1
    MaxWrites = 0
    MaxDecides = 0
    MaxAssign = 2
    MaxAway = 1
    MaxRestore = 0
    MaxReinstall = 0
    MaxLog = 14
    Members = { m1 , m2 , m3 }
    Agents = { a1 , a2 }
    AwayAgents = { a2 }
    a2 = a2
    m1 = m1
    m2 = m2
    m3 = m3
    a1 = a1

INVARIANT
    _inv

CHECK_DEADLOCK
    \* CHECK_DEADLOCK off because of PROPERTY or INVARIANT above.
    FALSE

INIT
    _init

NEXT
    _next

CONSTANT
    _TETrace <- _trace

ALIAS
    _expression
=============================================================================
\* Generated on Tue Dec 08 01:07:03 EST 2026