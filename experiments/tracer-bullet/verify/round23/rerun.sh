#!/usr/bin/env bash
# Rerun every demo from clean, N times each, in the verification copy. Records exit code and duration.
set -u
C=$(cd "$(dirname "$0")/../../../.verify/tracer-bullet-r23" && pwd)
OUT=$(cd "$(dirname "$0")/../../../.verify/tracer-bullet-r23-checks" && pwd)/out
N=${N:-3}
cd "$C"
for i in $(seq $N); do
  for d in "demo.sh" "demo.sh --fake" "demo2.sh" "demo3.sh" "demo3.sh --fake" "stretch.sh"; do
    name=$(echo "$d" | tr -d ' -' | sed 's/\.sh//')
    t0=$(python3 -c 'import time;print(time.time())')
    ./$d > "$OUT/rerun-$name-$i.log" 2>&1; rc=$?
    t1=$(python3 -c 'import time;print(time.time())')
    printf "%s run %d rc=%d %.1fs\n" "$d" "$i" "$rc" "$(python3 -c "print($t1-$t0)")" | tee -a "$OUT/rerun-summary.txt"
  done
done
