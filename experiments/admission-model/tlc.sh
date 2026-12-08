#!/bin/sh
# Usage: ./tlc.sh RUN MODULE   checks cfg/RUN.cfg against MODULE.tla, boxed at 10 minutes, 2 workers.
# Waits while two TLC runs are already going on the laptop (experiments/OVERNIGHT.md).
name=$1; mod=$2
cd "$(dirname "$0")"
mkdir -p out states
while [ "$(pgrep -fl tlc2.TLC | grep -vc " timeout ")" -ge 2 ]; do sleep 15; done
rm -rf "states/$name"
start=$(date +%s)
timeout 600 java -XX:+UseParallelGC -Xmx3g -cp ../fencing-model/tools/tla2tools.jar tlc2.TLC -workers 2 -deadlock \
  -config "cfg/$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" "$mod.tla" > "out/$name.log" 2>&1
rc=$?
echo "exit=$rc $name wall=$(( $(date +%s) - start ))s"
grep -E "Error:|violated|No error|distinct states|depth of the complete|Finished in|Semantic|Parse|Exception" "out/$name.log" | head -8
