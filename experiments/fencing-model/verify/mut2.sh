#!/bin/sh
cd "$(dirname "$0")"
WAF="WITMODE=TRUE PROPOSERS=any DEGRADED=TRUE ADOPT=TRUE MaxEpoch=3 VOTECHECK=TRUE ONEPENDING=TRUE MaxNetChanges=1 MaxCrashes=0"
RJ="DEGRADED=TRUE ADOPT=TRUE REJOIN=fix ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0 MaxWrites=1"
RJ2="DEGRADED=TRUE ADOPT=TRUE REJOIN=fix ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0 MaxWrites=2"
each() { mu=$1; bn=$2; st=$3
  for i in OneWriterPerEpoch SingleHistory NoBadPromotion AckedSurvives; do
    n="m1-$mu-$bn-$i"; ./mkcfgx.sh "$n" $st MUT=$mu INV="'TypeOK $i'"; ./q.sh "$n" ${TO:-300}
  done; }
n=m-votetwice-waf; ./mkcfgx.sh $n $WAF MUT=votetwice; ./q.sh $n 600
n=m-votetwice-dnpend; ./mkcfgx.sh $n DEGRADED=TRUE ADOPT=TRUE MaxEpoch=3 MaxWrites=2 MaxNetChanges=3 MaxCrashes=1 ONEPENDING=FALSE MUT=votetwice; ./q.sh $n 300
each cpvoter waf "$WAF"
each noncurrent rj2 "$RJ2"
each rejoinany rj2 "$RJ2"
echo MUT2-DONE >> out/quick.txt
