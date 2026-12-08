#!/bin/sh
# Liveness probe. One TLC run per rule set covers all twelve partition cases:
# after a healthy prefix, one step jumps to a case's final partition and
# nothing heals. TLC runs with -continue; every case that reaches a state
# where a write was acked after the cut is "writable", the others "stop".
# Usage: ./live.sh [mode ...]   modes: nowit wit witany (each with and without Stay)
cd "$(dirname "$0")"
modes=${*:-"nowit wit witany"}
common='ADOPT=TRUE DEGRADED=TRUE MaxWrites=1 MaxNetChanges=0 MaxCrashes=0 MaxEpoch=3 LIVECASE=99 INV=NoAckAfterCut CUTFIRST=TRUE ONEPENDING=TRUE'
for mode in $modes; do
  case $mode in
    nowit) extra="WITMODE=FALSE" ;;
    wit) extra="WITMODE=TRUE" ;;
    witany) extra="WITMODE=TRUE PROPOSERS=any VOTECHECK=TRUE" ;;
  esac
  for stay in FALSE TRUE; do
    name="live-$mode-stay$stay"
    ./mkcfg.sh "$name" $common $extra STAY=$stay
    sleep 60   # leave a gap so other tracks can take a TLC slot
    rm -rf "states/$name"
    timeout 600 java -XX:+UseParallelGC -Xmx6g -cp tools/tla2tools.jar tlc2.TLC -workers 2 -deadlock -continue \
      -config "MC_$name.cfg" -metadir "states/$name" Fencing.tla > "out/$name.log" 2>&1
    python3 -I - "out/$name.log" "$name" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
writable = set()
for block in text.split("Error: Invariant NoAckAfterCut is violated")[1:]:
    ks = re.findall(r"cutK = (\d+)", block.split("Error: Invariant")[0])
    if ks:
        writable.add(int(ks[-1]))
done = "Model checking completed" in text or "states left on queue" in text
stats = re.findall(r"(\d+) distinct states found", text)
print(f"{sys.argv[2]}: writable={sorted(writable)} stops={sorted(set(range(1,13))-writable)} "
      f"distinct={stats[-1] if stats else '?'} finished={'Finished in' in text}")
PY
  done
done
