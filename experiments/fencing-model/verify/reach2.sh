#!/bin/sh
cd "$(dirname "$0")"
. ./reachlib.sh
chk nowit "ADOPT=TRUE" R_NoFencedActive R_NoAcksByBoth
chk wit "WITMODE=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 MaxNetChanges=2 MaxCrashes=0" R_NoFencedActive R_NoAcksByBoth
chk degraded-wit "WITMODE=TRUE NETPAT=TRUE MaxEpoch=3 DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE MaxNetChanges=2 MaxCrashes=0" R_NoAcksByBoth R_NoFencedActive
chk witany-fix "WITMODE=TRUE PROPOSERS=any DEGRADED=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 VOTECHECK=TRUE ONEPENDING=TRUE MaxNetChanges=1 MaxCrashes=0" R_NoAcksByBoth R_NoFencedActive R_NoFailoverAfterSoloAck R_NoLiveFailoverAfterSoloAck
chk rejoin-fix "DEGRADED=TRUE ADOPT=TRUE REJOIN=fix ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0 MaxWrites=1" R_NoLiveFailoverAfterSoloAck R_AtMostOneAck
chk restart-resume "DEGRADED=TRUE ADOPT=TRUE RESTART=resume MaxEpoch=3 ONEPENDING=TRUE" R_NoLiveFailoverAfterSoloAck R_NoAcksByBoth
chk cwg-w2n0 "WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant MaxEpoch=3 MaxNetChanges=0 MaxCrashes=1 MaxWrites=2" R_NoLiveFailoverAfterSoloAck R_NoAcksByBoth R_NoFencedActive
chk cwg-n0 "WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant MaxEpoch=3 MaxNetChanges=0 MaxCrashes=1 MaxWrites=1" R_AtMostOneAck R_NoLiveFailoverAfterSoloAck
TO=600 chk cnwg-small "DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant RESTORE=fix MaxEpoch=3 MaxNetChanges=1 MaxWrites=1" R_NoLiveFailoverAfterSoloAck R_AtMostOneAck
echo REACH2-DONE >> out/quick.txt
