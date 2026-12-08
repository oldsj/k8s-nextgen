#!/bin/sh
# Planted bugs (MUT in FencingX.tla). For each: all A and B invariants on each base,
# then each invariant alone on the first base, to see which invariants catch it.
cd "$(dirname "$0")"
NW3="ADOPT=TRUE MaxEpoch=3 MaxNetChanges=2"
DN="DEGRADED=TRUE ADOPT=TRUE MaxEpoch=3 ONEPENDING=TRUE"
WIT1="WITMODE=TRUE ADOPT=TRUE MaxEpoch=3 MaxNetChanges=1 MaxCrashes=0"
DW1="WITMODE=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE MaxEpoch=3 MaxNetChanges=1 MaxCrashes=0"
DW1C="WITMODE=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE MaxEpoch=3 MaxNetChanges=1 MaxCrashes=1"
WAF="WITMODE=TRUE PROPOSERS=any DEGRADED=TRUE ADOPT=TRUE MaxEpoch=3 VOTECHECK=TRUE ONEPENDING=TRUE MaxNetChanges=1 MaxCrashes=0"
RJ="DEGRADED=TRUE ADOPT=TRUE REJOIN=fix ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0 MaxWrites=1"
RF1="DEGRADED=TRUE ADOPT=TRUE RESTORE=fix MaxEpoch=3 MaxNetChanges=1 ONEPENDING=TRUE"
AB="TypeOK OneWriterPerEpoch SingleHistory NoBadPromotion AckedSurvives"
m() { # m MUT BASENAME "settings" [extra]
  mu=$1; bn=$2; st=$3; ex=$4
  n="m-$mu-$bn"; ./mkcfgx.sh "$n" $st $ex MUT=$mu INV="'$AB'"; ./q.sh "$n" ${TO:-300}
}
each() { # each MUT BASENAME "settings" [extra]
  mu=$1; bn=$2; st=$3; ex=$4
  for i in OneWriterPerEpoch SingleHistory NoBadPromotion AckedSurvives; do
    n="m1-$mu-$bn-$i"; ./mkcfgx.sh "$n" $st $ex MUT=$mu INV="'TypeOK $i'"; ./q.sh "$n" ${TO:-300}
  done
}
m earlyack nw3 "$NW3"; m earlyack dn "$DN"
m votetwice nw3 "$NW3"; m votetwice wit1 "$WIT1"
m stalegrant nw3 "$NW3"; m stalegrant dn "$DN"
m rejoinany rj "$RJ"
m holderonly rf1 "$RF1"
m novotefence nw3 "$NW3"; m novotefence dn "$DN"
echo MUT-DONE >> out/quick.txt
