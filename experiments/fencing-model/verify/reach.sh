#!/bin/sh
# Reachability checks: each R_/P_ check must be VIOLATED in the variants that claim to cover it.
cd "$(dirname "$0")"
chk() { # chk VARIANT "settings" check...
  v=$1; set_=$2; shift 2
  for c in "$@"; do
    n="r-$v-$c"
    grep -q "^$n |" out/quick.txt && continue
    case $c in P_*) ./mkcfgx.sh "$n" $set_ INV=TypeOK PROP=$c ;; *) ./mkcfgx.sh "$n" $set_ INV="'TypeOK $c'" ;; esac
    ./q.sh "$n" ${TO:-150}
  done
}
COMMON="R_ReplicaNeverPromoted R_NoFailoverAfterAck R_NoStaleActive R_NoTwoActive P_NoLateWrite"
DEG="R_NoSoloAck R_NoFailoverAfterSoloAck"
chk nowit "ADOPT=TRUE" R_HolderNeverIsolated $COMMON R_NoRestart P_NoRestartThenHolder
chk wit "WITMODE=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 MaxNetChanges=2 MaxCrashes=0" R_HolderNeverIsolated $COMMON R_NoWitnessCommit
chk degraded-nowit "DEGRADED=TRUE ADOPT=TRUE MaxEpoch=3 ONEPENDING=TRUE" R_HolderNeverIsolated $COMMON $DEG R_NoRestart P_NoRestartThenHolder
chk degraded-nowit-flfix "DEGRADED=TRUE FORCELOSS=TRUE FLFIX=TRUE ADOPT=TRUE MaxEpoch=3 ONEPENDING=TRUE" $DEG R_NoForcedCommit R_NoStaleActive
chk degraded-wit "WITMODE=TRUE NETPAT=TRUE MaxEpoch=3 DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE MaxNetChanges=2 MaxCrashes=0" R_HolderNeverIsolated $COMMON $DEG R_NoWitnessCommit
chk restart-resume "DEGRADED=TRUE ADOPT=TRUE RESTART=resume MaxEpoch=3 ONEPENDING=TRUE" R_NoRestart P_NoRestartToHolder R_NoFailoverAfterSoloAck
chk restart-resume-wit "WITMODE=TRUE NETPAT=TRUE DEGRADED=TRUE ADOPT=TRUE RESTART=resume MaxEpoch=3 MaxNetChanges=1 ONEPENDING=TRUE" R_NoRestart P_NoRestartToHolder R_NoFailoverAfterSoloAck R_NoWitnessCommit
chk restore-fix "DEGRADED=TRUE ADOPT=TRUE RESTORE=fix MaxEpoch=3 MaxNetChanges=2 ONEPENDING=TRUE" R_NoRestore P_NoCommitAfterRestore R_NoRestoredCommit R_NoSoloAck R_NoFailoverAfterAck
chk witany-fix "WITMODE=TRUE PROPOSERS=any DEGRADED=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 VOTECHECK=TRUE ONEPENDING=TRUE MaxNetChanges=1 MaxCrashes=0" R_HolderNeverIsolated R_NoOtherProposerCommit R_NoSoloAck R_NoFailoverAfterAck R_NoStaleActive R_NoWitnessCommit
chk rejoin-fix "DEGRADED=TRUE ADOPT=TRUE REJOIN=fix ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0 MaxWrites=1" R_NoRejoinCurrent R_NoFailoverAfterSoloAck R_NoSoloAck
chk cnwg-small "DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant RESTORE=fix MaxEpoch=3 MaxNetChanges=1 MaxWrites=1" R_HolderNeverIsolated R_NoSoloAck R_NoFailoverAfterAck R_NoFailoverAfterSoloAck R_NoRestart P_NoRestartThenHolder R_NoRestore P_NoCommitAfterRestore R_NoRejoinCurrent R_NoStaleActive P_NoLateWrite
chk cwg-w2n0 "WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant MaxEpoch=3 MaxNetChanges=0 MaxCrashes=1 MaxWrites=2" R_NoSoloAck R_NoOtherProposerCommit R_NoFailoverAfterAck R_NoFailoverAfterSoloAck R_NoRestart P_NoRestartThenHolder R_NoRejoinCurrent R_NoStaleActive R_NoWitnessCommit
echo REACH-DONE >> out/quick.txt
