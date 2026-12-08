#!/bin/sh
# Usage: ./v.sh NAME [TIMEOUT_S] [extra TLC args...]  (runs MC_NAME.cfg against $SPEC or Fencing.tla)
# Waits for a TLC slot (fewer than 2 TLC processes), 2 workers, deletes states/NAME after.
cd "$(dirname "$0")"
name=$1; to=${2:-600}; shift; [ $# -gt 0 ] && shift
spec=${SPEC:-Fencing.tla}
JAR=../../fencing-model/tools/tla2tools.jar
while [ "$(pgrep -f "workers 2" | xargs -n1 ps -o comm= -p 2>/dev/null | grep -c java)" -ge 2 ]; do sleep 20; done
mkdir -p out states; rm -rf "states/$name"
start=$(date +%s)
timeout "$to" java -XX:+UseParallelGC -Xmx5g -cp "$JAR" tlc2.TLC -workers 2 -deadlock \
  -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" "$@" \
  "$spec" > "out/$name.log" 2>&1
rc=$?
rm -rf "states/$name"
el=$(( $(date +%s) - start ))
line="$name | $(python3 -I parse.py out/$name.log) | ${el}s | $*"
echo "$line" | tee -a out/summary.txt
[ -f "out/$name.trace.json" ] && python3 -I trace.py "out/$name.trace.json" > "out/$name.trace.txt" 2>/dev/null
exit 0
