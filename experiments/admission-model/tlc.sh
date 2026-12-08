#!/bin/sh
# Usage: ./tlc.sh RUN MODULE   checks cfg/RUN.cfg against MODULE.tla.
# Default: a short run (1 worker, 2 GB, boxed at 2 minutes) that may go alongside two other TLC runs
# (the supervisor allowed this for short runs). LONG=1: wait until fewer than two TLC runs are going
# (experiments/OVERNIGHT.md), then 2 workers, 3 GB, boxed at 10 minutes.
name=$1; mod=$2
cd "$(dirname "$0")"
mkdir -p out states
if [ -n "$LONG" ]; then
  while [ "$(pgrep -fl tlc2.TLC | grep -vc " timeout ")" -ge 2 ]; do sleep 15; done
  box=600; w=2; heap=3g
else
  box=120; w=1; heap=2g
fi
rm -rf "states/$name"
start=$(date +%s)
timeout $box java -XX:+UseParallelGC -Xmx$heap -cp ../fencing-model/tools/tla2tools.jar tlc2.TLC -workers $w -deadlock \
  -config "cfg/$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" "$mod.tla" > "out/$name.log" 2>&1
rc=$?
echo "exit=$rc $name wall=$(( $(date +%s) - start ))s"
grep -E "Error:|violated|No error|distinct states|depth of the complete|Semantic err|Parse|Exception" "out/$name.log" | head -6
