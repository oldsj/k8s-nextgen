#!/bin/bash
# bench.sh <host> <label> [runs] [secs] : runs read-only and read-write pgbench, prints one line per run
H=$1; L=$2; N=${3:-3}; T=${4:-60}
export PGUSER=postgres
for mode in ro rw; do for i in $(seq $N); do
  f=""; [ $mode = ro ] && f="-S"
  out=$(pgbench -h $H $f -c 4 -j 2 -T $T -n postgres 2>&1)
  tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$out" | head -1); lat=$(grep -oP 'latency average = \K[0-9.]+' <<<"$out")
  echo "$L $mode run$i tps=$tps lat_ms=$lat"
done; done
