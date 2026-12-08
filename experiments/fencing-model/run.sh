#!/bin/sh
# Reruns every safety variant in the results note, one TLC run at a time.
# Each run is boxed at 10 minutes (tlc.sh). Usage: ./run.sh [name ...]
cd "$(dirname "$0")"
A='"TypeOK OneWriterPerEpoch SingleHistory"'
AL='"TypeOK OneWriterPerEpoch NoStaleAck"'
AB='"TypeOK OneWriterPerEpoch SingleHistory NoBadPromotion AckedSurvives"'
variant() {
  name=$1; shift
  if [ -n "$ONLY" ] && ! echo " $ONLY " | grep -q " $name "; then return; fi
  ./mkcfg.sh "$name" "$@"
  ./tlc.sh "$name"
  [ -f "out/$name.trace.json" ] && python3 -I trace.py "out/$name.trace.json" > "out/$name.trace.txt"
}
ONLY="$*"
rm -f out/*.trace.json
# nowit: as written (G7: epoch changes only by a vote), planted bug, and the G7 fix.
variant nowit-noadopt
variant nowit ADOPT=TRUE
variant nowit-bug ADOPT=TRUE BUG=TRUE
# twotie: the rejected design, under P+W | R+CP and with no partition.
variant twotie WITMODE=TRUE PROPOSERS=twotie DEGRADED=TRUE ADOPT=TRUE MaxEpoch=2 MaxCrashes=0 LIVECASE=6 INV="$A" CONS='"EpochConstraint CutFirst"'
variant twotie-race WITMODE=TRUE PROPOSERS=twotie DEGRADED=TRUE ADOPT=TRUE MaxEpoch=2 MaxCrashes=0 LIVECASE=1 INV="$A"
# wit: witness, CP the only proposer.
variant wit WITMODE=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 MaxNetChanges=2 MaxCrashes=0
# G6: two pending CP proposals built from the same store (no fix).
variant degraded-nowit-pending DEGRADED=TRUE FORCELOSS=FALSE ADOPT=TRUE MaxEpoch=3
# degraded: ForceLoss (A only, since B fails by design), its fix, and without ForceLoss.
variant degraded-nowit-fl DEGRADED=TRUE FORCELOSS=TRUE ADOPT=TRUE INV="$AL" MaxEpoch=3 ONEPENDING=TRUE
variant degraded-nowit-flfix DEGRADED=TRUE FORCELOSS=TRUE FLFIX=TRUE ADOPT=TRUE INV="$AL" MaxEpoch=3 ONEPENDING=TRUE
variant degraded-nowit DEGRADED=TRUE ADOPT=TRUE MaxEpoch=3 ONEPENDING=TRUE
variant degraded-wit-fl WITMODE=TRUE NETPAT=TRUE MaxEpoch=3 DEGRADED=TRUE FORCELOSS=TRUE ADOPT=TRUE INV="$AL" ONEPENDING=TRUE MaxNetChanges=2 MaxCrashes=0
variant degraded-wit WITMODE=TRUE NETPAT=TRUE MaxEpoch=3 DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE MaxNetChanges=2 MaxCrashes=0
# restart (G2): resume from the durable (accepted) conf; "grant" is degraded-nowit.
variant restart-resume DEGRADED=TRUE ADOPT=TRUE RESTART=resume MaxEpoch=3 ONEPENDING=TRUE
variant restart-resume-wit WITMODE=TRUE NETPAT=TRUE DEGRADED=TRUE ADOPT=TRUE RESTART=resume MaxEpoch=3 MaxNetChanges=1 ONEPENDING=TRUE
variant restart-resume-pending DEGRADED=TRUE ADOPT=TRUE RESTART=resume MaxEpoch=3
# restore (G5): CP's store rolled back to an older backup; then the fix.
variant restore-asis DEGRADED=TRUE ADOPT=TRUE RESTORE=asis MaxEpoch=3 ONEPENDING=TRUE
variant restore-fix DEGRADED=TRUE ADOPT=TRUE RESTORE=fix MaxEpoch=3 MaxNetChanges=2 ONEPENDING=TRUE
# witany (G4): any voter may propose degraded; then voters check the holder.
variant witany WITMODE=TRUE PROPOSERS=any DEGRADED=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 ONEPENDING=TRUE MaxNetChanges=2 MaxCrashes=0
variant witany-fix WITMODE=TRUE PROPOSERS=any DEGRADED=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 VOTECHECK=TRUE ONEPENDING=TRUE MaxNetChanges=1 MaxCrashes=0
# rejoin (G8): back to two copies after degraded.
variant rejoin-noepoch DEGRADED=TRUE ADOPT=TRUE REJOIN=noepoch ONEPENDING=TRUE MaxEpoch=3
variant rejoin-naive DEGRADED=TRUE ADOPT=TRUE REJOIN=naive ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0
variant rejoin-fix DEGRADED=TRUE ADOPT=TRUE REJOIN=fix ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0 MaxWrites=1
# Sanity checks: the unfixed rules fail at the reduced bounds of the fixed runs.
variant rejoin-naive-small DEGRADED=TRUE ADOPT=TRUE REJOIN=naive ONEPENDING=TRUE MaxEpoch=4 MaxNetChanges=1 MaxCrashes=0 MaxWrites=1
variant witany-small WITMODE=TRUE PROPOSERS=any DEGRADED=TRUE ADOPT=TRUE NETPAT=TRUE MaxEpoch=3 ONEPENDING=TRUE MaxNetChanges=1 MaxCrashes=0
# Every fix at once: the rule set section 9 proposes.
variant combined-nowit DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=resume RESTORE=fix MaxEpoch=3 MaxNetChanges=1
variant combined-wit WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=resume MaxEpoch=3 MaxNetChanges=1 MaxCrashes=1
variant combined-nowit-grant DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant RESTORE=fix MaxEpoch=3 MaxNetChanges=1
variant combined-wit-grant WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant MaxEpoch=3 MaxNetChanges=1 MaxCrashes=1
variant combined-nowit-grant-small DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant RESTORE=fix MaxEpoch=3 MaxNetChanges=1 MaxWrites=1
variant combined-nowit-small DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=resume RESTORE=fix MaxEpoch=3 MaxNetChanges=1 MaxWrites=1
variant combined-wit-grant-small WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant MaxEpoch=3 MaxNetChanges=1 MaxCrashes=1 MaxWrites=1
variant combined-wit-small WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=resume MaxEpoch=3 MaxNetChanges=1 MaxCrashes=1 MaxWrites=1
variant combined-wit-grant-n0 WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant MaxEpoch=3 MaxNetChanges=0 MaxCrashes=1 MaxWrites=1
variant combined-wit-n0 WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=resume MaxEpoch=3 MaxNetChanges=0 MaxCrashes=1 MaxWrites=1
variant combined-wit-grant-w2n0 WITMODE=TRUE NETPAT=TRUE PROPOSERS=any VOTECHECK=TRUE DEGRADED=TRUE ADOPT=TRUE ONEPENDING=TRUE REJOIN=fix RESTART=grant MaxEpoch=3 MaxNetChanges=0 MaxCrashes=1 MaxWrites=2
