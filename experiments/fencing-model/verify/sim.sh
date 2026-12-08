#!/bin/sh
# Random simulation (NOT exhaustive): ./sim.sh NAME SECONDS DEPTH
cd "$(dirname "$0")"
name=$1; to=${2:-3600}; depth=${3:-60}
JAR=../../fencing-model/tools/tla2tools.jar
mkdir -p out/sim states; rm -rf "states/$name"
start=$(date +%s)
timeout "$to" java -XX:+UseParallelGC -Xmx2g -cp "$JAR" tlc2.TLC -simulate -depth "$depth" -workers 1 -deadlock \
  -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/sim/$name.trace.json" FencingX.tla > "out/sim/$name.log" 2>&1
rm -rf "states/$name"
el=$(( $(date +%s) - start ))
v=$(grep -oE "Invariant [A-Za-z_]* is violated" out/sim/$name.log | head -1)
n=$(grep -oE "[0-9,]+ states generated" out/sim/$name.log | tail -1)
tr=$(grep -oE "[0-9,]+ traces" out/sim/$name.log | tail -1)
echo "$name | SIMULATION | ${v:-no violation} | $n | $tr | depth<=$depth | ${el}s" | tee -a out/sim.txt
[ -f "out/sim/$name.trace.json" ] && python3 -I trace.py "out/sim/$name.trace.json" > "out/sim/$name.trace.txt" 2>/dev/null
exit 0
