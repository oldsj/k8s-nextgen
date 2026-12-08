------------------------------- MODULE MCX -------------------------------
(* Verifier's extra scripts. *)
EXTENDS MC
Decide0       == Cr("-", 0, "none")   \* quota-charging fix: a decision allocates within its declared object's charge
EnvDecide0    == << Decide0 >>
EnvDeclared   == << Cr("s", 1, "none") >>   \* a machine-rate declared write (e.g. a scaled-up declared count)
\* G7 alternative design: a retiring object releases its name; uniqueness over live objects only
NameUniqueLive == \A i, j \in Ids : (i # j /\ db.obj[i].phase = "live" /\ db.obj[j].phase = "live"
                    /\ db.obj[i].name # "-") => db.obj[i].name # db.obj[j].name
=============================================================================
