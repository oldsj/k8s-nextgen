#!/bin/bash
cd "$(dirname "$0")"
G2="PNoRollback POldOnNewLayout POldLeader PNeverFinal1 PNoNewWriteBeforeFinal POldWriteAfterF1 PNoF1Row PNoWrite PNoDecide POldRunningAfterFinal POldLeaderAfterFinal PNoHalt PNoLag"
for v in refuse1 refuse1np generic1 atfinal1 atfinal1np refuse1lag generic1lag onefinal1lag onefinal1lagnp; do for p in $G2; do ./probe.sh $v $p 240; done; done
for p in PNoDecide PNoOldLeaderAfterBeh1 POldLeader PNoRollback PNeverFinal1; do ./probe.sh clustergate $p; done
for v in report-stale-halt report-actual-halt; do for p in POldOnNewLayout PNoRollback PNeverFinal1 POldLeader PNoHalt PNoF1Row POldWriteAfterF1; do ./probe.sh $v $p; done; done
for p in POldRunningAfterFinal POldLeaderAfterFinal PNoOldLeaderAfterBeh1 PNoDecide PNeverFinal1 PNoHalt PNoWrite; do ./probe.sh lag-catch-halt $p; done
for p in PTwoAhead PNeverFinal PNoContract POldOnNewLayout PNoRollback POldRunningAfterFinal; do ./probe.sh skip-window $p; done
for p in PNoRestore POldRunningAfterFinal POldLeaderAfterFinal PNoOldLeaderAfterBeh1 PNeverFinal1 PNoDecide; do ./probe.sh restore-member $p; done
for p in PNoRestore PNoOldLeaderAfterBeh1 PNeverFinal1 PNoDecide PNoRestoreAfterBeh1; do ./probe.sh restore-store-fix $p; done
