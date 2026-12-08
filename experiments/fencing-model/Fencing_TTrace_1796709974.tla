---- MODULE Fencing_TTrace_1796709974 ----
EXTENDS Sequences, TLCExt, Fencing, Toolbox, Naturals, TLC

_expression ==
    LET Fencing_TEExpression == INSTANCE Fencing_TEExpression
    IN Fencing_TEExpression!expression
----

_trace ==
    LET Fencing_TETrace == INSTANCE Fencing_TETrace
    IN Fencing_TETrace!trace
----

_inv ==
    ~(
        TLCGet("level") = Len(_TETrace)
        /\
        msgs = ({[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "grant", conf |-> [h |-> b, cs |-> {b}], e |-> 3, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> b, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]})
        /\
        backup = ([st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1])
        /\
        nCrash = (0)
        /\
        nRestore = (0)
        /\
        log = ((a :> <<1>> @@ b :> <<2>>))
        /\
        acks = ({[w |-> 1, n |-> 2, e |-> 2, by |-> a, hist |-> <<1>>, solo |-> TRUE], [w |-> 2, n |-> 1, e |-> 3, by |-> b, hist |-> <<2>>, solo |-> TRUE]})
        /\
        cutK = (0)
        /\
        active = ((a :> TRUE @@ b :> TRUE))
        /\
        nW = (2)
        /\
        epoch = ((a :> 2 @@ b :> 3 @@ CP :> 3))
        /\
        conf = ((a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> b, cs |-> {b}] @@ CP :> [h |-> b, cs |-> {b}]))
        /\
        store = ([conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}])
        /\
        restored = (FALSE)
        /\
        links = ({{a, b}, {a, CP}, {b, CP}})
        /\
        badPromo = (FALSE)
        /\
        cutW = (-1)
        /\
        up = ({a, b, CP})
        /\
        nNet = (0)
        /\
        rep = ((a :> 1 @@ b :> 1))
    )
----

_init ==
    /\ epoch = _TETrace[1].epoch
    /\ nRestore = _TETrace[1].nRestore
    /\ active = _TETrace[1].active
    /\ nW = _TETrace[1].nW
    /\ conf = _TETrace[1].conf
    /\ log = _TETrace[1].log
    /\ store = _TETrace[1].store
    /\ acks = _TETrace[1].acks
    /\ nNet = _TETrace[1].nNet
    /\ badPromo = _TETrace[1].badPromo
    /\ restored = _TETrace[1].restored
    /\ rep = _TETrace[1].rep
    /\ msgs = _TETrace[1].msgs
    /\ links = _TETrace[1].links
    /\ cutK = _TETrace[1].cutK
    /\ cutW = _TETrace[1].cutW
    /\ up = _TETrace[1].up
    /\ nCrash = _TETrace[1].nCrash
    /\ backup = _TETrace[1].backup
----

_next ==
    /\ \E i,j \in DOMAIN _TETrace:
        /\ \/ /\ j = i + 1
              /\ i = TLCGet("level")
        /\ epoch  = _TETrace[i].epoch
        /\ epoch' = _TETrace[j].epoch
        /\ nRestore  = _TETrace[i].nRestore
        /\ nRestore' = _TETrace[j].nRestore
        /\ active  = _TETrace[i].active
        /\ active' = _TETrace[j].active
        /\ nW  = _TETrace[i].nW
        /\ nW' = _TETrace[j].nW
        /\ conf  = _TETrace[i].conf
        /\ conf' = _TETrace[j].conf
        /\ log  = _TETrace[i].log
        /\ log' = _TETrace[j].log
        /\ store  = _TETrace[i].store
        /\ store' = _TETrace[j].store
        /\ acks  = _TETrace[i].acks
        /\ acks' = _TETrace[j].acks
        /\ nNet  = _TETrace[i].nNet
        /\ nNet' = _TETrace[j].nNet
        /\ badPromo  = _TETrace[i].badPromo
        /\ badPromo' = _TETrace[j].badPromo
        /\ restored  = _TETrace[i].restored
        /\ restored' = _TETrace[j].restored
        /\ rep  = _TETrace[i].rep
        /\ rep' = _TETrace[j].rep
        /\ msgs  = _TETrace[i].msgs
        /\ msgs' = _TETrace[j].msgs
        /\ links  = _TETrace[i].links
        /\ links' = _TETrace[j].links
        /\ cutK  = _TETrace[i].cutK
        /\ cutK' = _TETrace[j].cutK
        /\ cutW  = _TETrace[i].cutW
        /\ cutW' = _TETrace[j].cutW
        /\ up  = _TETrace[i].up
        /\ up' = _TETrace[j].up
        /\ nCrash  = _TETrace[i].nCrash
        /\ nCrash' = _TETrace[j].nCrash
        /\ backup  = _TETrace[i].backup
        /\ backup' = _TETrace[j].backup

\* Uncomment the ASSUME below to write the states of the error trace
\* to the given file in Json format. Note that you can pass any tuple
\* to `JsonSerialize`. For example, a sub-sequence of _TETrace.
    \* ASSUME
    \*     LET J == INSTANCE Json
    \*         IN J!JsonSerialize("Fencing_TTrace_1796709974.json", _TETrace)

=============================================================================

 Note that you can extract this module `Fencing_TEExpression`
  to a dedicated file to reuse `expression` (the module in the 
  dedicated `Fencing_TEExpression.tla` file takes precedence 
  over the module `Fencing_TEExpression` below).

---- MODULE Fencing_TEExpression ----
EXTENDS Sequences, TLCExt, Fencing, Toolbox, Naturals, TLC

expression == 
    [
        \* To hide variables of the `Fencing` spec from the error trace,
        \* remove the variables below.  The trace will be written in the order
        \* of the fields of this record.
        epoch |-> epoch
        ,nRestore |-> nRestore
        ,active |-> active
        ,nW |-> nW
        ,conf |-> conf
        ,log |-> log
        ,store |-> store
        ,acks |-> acks
        ,nNet |-> nNet
        ,badPromo |-> badPromo
        ,restored |-> restored
        ,rep |-> rep
        ,msgs |-> msgs
        ,links |-> links
        ,cutK |-> cutK
        ,cutW |-> cutW
        ,up |-> up
        ,nCrash |-> nCrash
        ,backup |-> backup
        
        \* Put additional constant-, state-, and action-level expressions here:
        \* ,_stateNumber |-> _TEPosition
        \* ,_epochUnchanged |-> epoch = epoch'
        
        \* Format the `epoch` variable as Json value.
        \* ,_epochJson |->
        \*     LET J == INSTANCE Json
        \*     IN J!ToJson(epoch)
        
        \* Lastly, you may build expressions over arbitrary sets of states by
        \* leveraging the _TETrace operator.  For example, this is how to
        \* count the number of times a spec variable changed up to the current
        \* state in the trace.
        \* ,_epochModCount |->
        \*     LET F[s \in DOMAIN _TETrace] ==
        \*         IF s = 1 THEN 0
        \*         ELSE IF _TETrace[s].epoch # _TETrace[s-1].epoch
        \*             THEN 1 + F[s-1] ELSE F[s-1]
        \*     IN F[_TEPosition - 1]
    ]

=============================================================================



Parsing and semantic processing can take forever if the trace below is long.
 In this case, it is advised to uncomment the module below to deserialize the
 trace from a generated binary file.

\*
\*---- MODULE Fencing_TETrace ----
\*EXTENDS IOUtils, Fencing, TLC
\*
\*trace == IODeserialize("Fencing_TTrace_1796709974.bin", TRUE)
\*
\*=============================================================================
\*

---- MODULE Fencing_TETrace ----
EXTENDS Fencing, TLC

trace == 
    <<
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> FALSE),nW |-> 0,epoch |-> (a :> 1 @@ b :> 1 @@ CP :> 1),conf |-> (a :> [h |-> a, cs |-> {a, b}] @@ b :> [h |-> a, cs |-> {a, b}] @@ CP :> [h |-> a, cs |-> {a, b}]),store |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 1 @@ b :> 1 @@ CP :> 1),conf |-> (a :> [h |-> a, cs |-> {a, b}] @@ b :> [h |-> a, cs |-> {a, b}] @@ CP :> [h |-> a, cs |-> {a, b}]),store |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 1 @@ b :> 1 @@ CP :> 2),conf |-> (a :> [h |-> a, cs |-> {a, b}] @@ b :> [h |-> a, cs |-> {a, b}] @@ CP :> [h |-> a, cs |-> {a}]),store |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> FALSE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 2 @@ b :> 1 @@ CP :> 2),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> a, cs |-> {a, b}] @@ CP :> [h |-> a, cs |-> {a}]),store |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> FALSE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 2 @@ b :> 1 @@ CP :> 2),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> a, cs |-> {a, b}] @@ CP :> [h |-> a, cs |-> {a}]),store |-> [conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> FALSE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 2 @@ b :> 1 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> a, cs |-> {a, b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 2 @@ b :> 1 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> a, cs |-> {a, b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> b, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 2 @@ b :> 3 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> b, cs |-> {b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "grant", conf |-> [h |-> b, cs |-> {b}], e |-> 3, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> b, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> FALSE),nW |-> 1,epoch |-> (a :> 2 @@ b :> 3 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> b, cs |-> {b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "grant", conf |-> [h |-> b, cs |-> {b}], e |-> 3, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> b, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> TRUE),nW |-> 1,epoch |-> (a :> 2 @@ b :> 3 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> b, cs |-> {b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "grant", conf |-> [h |-> b, cs |-> {b}], e |-> 3, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> b, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<2>>),acks |-> {},cutK |-> 0,active |-> (a :> TRUE @@ b :> TRUE),nW |-> 2,epoch |-> (a :> 2 @@ b :> 3 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> b, cs |-> {b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "grant", conf |-> [h |-> b, cs |-> {b}], e |-> 3, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> b, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<2>>),acks |-> {[w |-> 2, n |-> 1, e |-> 3, by |-> b, hist |-> <<2>>, solo |-> TRUE]},cutK |-> 0,active |-> (a :> TRUE @@ b :> TRUE),nW |-> 2,epoch |-> (a :> 2 @@ b :> 3 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> b, cs |-> {b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)]),
    ([msgs |-> {[t |-> "grant", conf |-> [h |-> a, cs |-> {a}], e |-> 2, from |-> CP], [t |-> "grant", conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, from |-> CP], [t |-> "grant", conf |-> [h |-> b, cs |-> {b}], e |-> 3, from |-> CP], [t |-> "acc", e |-> 2, from |-> a, to |-> CP], [t |-> "acc", e |-> 2, from |-> CP, to |-> CP], [t |-> "acc", e |-> 3, from |-> b, to |-> CP], [t |-> "acc", e |-> 3, from |-> CP, to |-> CP], [t |-> "repl", log |-> <<1>>, e |-> 1, from |-> a, to |-> b], [t |-> "prop", conf |-> [h |-> a, cs |-> {a}], e |-> 2, cur |-> {a}, from |-> CP, oldh |-> CP], [t |-> "prop", conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}, from |-> CP, oldh |-> a]},backup |-> [st |-> [conf |-> [h |-> a, cs |-> {a, b}], e |-> 1, cur |-> {a, b}], cpe |-> 1],nCrash |-> 0,nRestore |-> 0,log |-> (a :> <<1>> @@ b :> <<2>>),acks |-> {[w |-> 1, n |-> 2, e |-> 2, by |-> a, hist |-> <<1>>, solo |-> TRUE], [w |-> 2, n |-> 1, e |-> 3, by |-> b, hist |-> <<2>>, solo |-> TRUE]},cutK |-> 0,active |-> (a :> TRUE @@ b :> TRUE),nW |-> 2,epoch |-> (a :> 2 @@ b :> 3 @@ CP :> 3),conf |-> (a :> [h |-> a, cs |-> {a}] @@ b :> [h |-> b, cs |-> {b}] @@ CP :> [h |-> b, cs |-> {b}]),store |-> [conf |-> [h |-> b, cs |-> {b}], e |-> 3, cur |-> {b}],restored |-> FALSE,links |-> {{a, b}, {a, CP}, {b, CP}},badPromo |-> FALSE,cutW |-> -1,up |-> {a, b, CP},nNet |-> 0,rep |-> (a :> 1 @@ b :> 1)])
    >>
----


=============================================================================

---- CONFIG Fencing_TTrace_1796709974 ----
CONSTANTS
    a = a
    b = b
    W = W
    CP = CP
    WITMODE = FALSE
    PROPOSERS = "cp"
    DEGRADED = TRUE
    FORCELOSS = TRUE
    FLFIX = FALSE
    REJOIN = "off"
    RESTART = "grant"
    RESTORE = "off"
    ADOPT = TRUE
    VOTECHECK = FALSE
    ONEPENDING = TRUE
    STAY = FALSE
    BUG = FALSE
    NETPAT = FALSE
    MaxEpoch = 3
    MaxWrites = 2
    MaxNetChanges = 3
    MaxCrashes = 1
    LIVECASE = 0
    W = W
    b = b
    CP = CP
    a = a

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
\* Generated on Tue Dec 08 01:06:30 EST 2026