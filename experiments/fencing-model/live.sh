#!/bin/sh
# Liveness probe: for each partition case, does any write get acked after
# the cut? "violated" = the volume stays writable; "holds" = it must stop.
# Rules: the safe rule set found by the safety runs (see the results note).
# Usage: ./live.sh [cases...]   (default 1..12), for nowit, wit, and Stay.
cases=${*:-"1 2 3 4 5 6 7 8 9 10 11 12"}
common='ADOPT=TRUE DEGRADED=TRUE MaxWrites=1 MaxNetChanges=0 MaxCrashes=0 MaxEpoch=3 INV=NoAckAfterCut'
for mode in nowit wit witany; do
  for stay in FALSE TRUE; do
    for c in $cases; do
      extra=""
      case $mode in
        nowit) extra="WITMODE=FALSE" ;;
        wit) extra="WITMODE=TRUE" ;;
        witany) extra="WITMODE=TRUE PROPOSERS=any VOTECHECK=TRUE" ;;
      esac
      name="live-$mode-stay$stay-$c"
      eval ./mkcfg.sh "$name" $common $extra STAY=$stay LIVECASE=$c
      ./tlc.sh "$name" | grep -E "violated|No error|exit=1[0-9]|Error" | head -2 | sed "s/^/$name: /"
    done
  done
done
