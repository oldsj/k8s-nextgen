#!/bin/bash
cd "$(dirname "$0")"
for p in PNoLag; do ./probe.sh lag-catch-halt $p; done
for p in PNoWork PNoWorkOneBehind PNoContract PNeverFinal PNoRollback POldOnNewLayout PAgentAhead PNoF1Row PNoDecide POldRunningAfterFinal PNoHalt; do ./probe.sh two-cluster $p 400; done
for p in PNoAwayAtFinal PNoQueuedTwoBehind PNoQueuedTwoBehindBack PNoWorkOneBehind PNoContract; do ./probe.sh away-recheck $p 600; done
