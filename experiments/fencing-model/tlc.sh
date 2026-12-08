#!/bin/sh
# Usage: ./tlc.sh NAME   (runs MC_NAME.cfg, 10-minute box, 2 workers)
name=$1
# Leave a 60-second gap before each run so other tracks can take a TLC slot.
sleep 60
mkdir -p out states
rm -rf "states/$name"
timeout 600 java -XX:+UseParallelGC -Xmx6g -cp tools/tla2tools.jar tlc2.TLC -workers 2 -deadlock \
  -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" \
  Fencing.tla > "out/$name.log" 2>&1
rc=$?
# The state directory is only scratch space; the log keeps the result. Free the disk.
rm -rf "states/$name"
echo "exit=$rc $name"
grep -E "Error:|violated|No error|distinct states|depth of the complete|Finished in|Semantic|Parse" "out/$name.log" | head -12
