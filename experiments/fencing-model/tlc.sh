#!/bin/sh
# Usage: ./tlc.sh NAME   (runs MC_NAME.cfg, 10-minute box, 4 workers)
name=$1
mkdir -p out states
rm -rf "states/$name"
timeout 600 java -XX:+UseParallelGC -Xmx6g -cp tools/tla2tools.jar tlc2.TLC -workers 4 -deadlock \
  -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" \
  Fencing.tla > "out/$name.log" 2>&1
echo "exit=$? $name"
grep -E "Error:|violated|No error|distinct states|depth of the complete|Finished in|Semantic|Parse" "out/$name.log" | head -12
