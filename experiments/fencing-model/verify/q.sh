#!/bin/sh
# Quick check: ./q.sh NAME [TIMEOUT_S]  -- FencingX.tla, 1 worker, no slot wait (runs expected under 2 min).
cd "$(dirname "$0")"
name=$1; to=${2:-150}
JAR=../../fencing-model/tools/tla2tools.jar
mkdir -p out/q states; rm -rf "states/$name"
start=$(date +%s)
timeout "$to" java -XX:+UseParallelGC -Xmx2g -cp "$JAR" tlc2.TLC -workers 1 -deadlock \
  -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/q/$name.trace.json" FencingX.tla > "out/q/$name.log" 2>&1
rm -rf "states/$name"
el=$(( $(date +%s) - start ))
r=$(python3 -I parse.py out/q/$name.log)
grep -q "Temporal properties were violated\|Action property .* is violated\|is violated" out/q/$name.log && \
  p=$(grep -oE "(Action property|Temporal properties|Invariant) [A-Za-z_]* ?(is|were) violated" out/q/$name.log | head -1)
echo "$name | $r | $p | ${el}s" | tee -a out/quick.txt
[ -f "out/q/$name.trace.json" ] && python3 -I trace.py "out/q/$name.trace.json" > "out/q/$name.trace.txt" 2>/dev/null
exit 0
