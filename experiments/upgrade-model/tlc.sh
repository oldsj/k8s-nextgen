#!/bin/sh
# Usage: ./tlc.sh NAME [MODULE] [EXTRA TLC FLAGS]   checks MC_NAME.cfg against MODULE.tla (default Upgrade), boxed at 10 minutes
cd "$(dirname "$0")"
name=$1; mod=${2:-Upgrade}; shift; [ $# -gt 0 ] && shift
mkdir -p out states
while [ "$(pgrep -f '^[^ ]*java .*tla2tools' | wc -l)" -ge 2 ]; do sleep 15; done
rm -rf "states/$name"
start=$(date +%s)
timeout 600 java -XX:+UseParallelGC -Xmx6g -cp ../fencing-model/tools/tla2tools.jar tlc2.TLC -workers 2 -deadlock "$@" \
  -config "MC_$name.cfg" -metadir "states/$name" -dumpTrace json "out/$name.trace.json" "$mod.tla" > "out/$name.log" 2>&1
rc=$?
echo "exit=$rc $name wall=$(( $(date +%s) - start ))s"
grep -E "Error:|violated|No error|distinct states|depth of the complete|Finished in|Semantic error|Parse|Temporal" "out/$name.log" | grep -v "fingerprint" | head -12
