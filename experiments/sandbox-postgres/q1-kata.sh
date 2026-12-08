#!/bin/bash
# q1-kata.sh : Q1 rows (e) PGDATA on virtiofs and (f) PGDATA on ext4 on an in-guest loop device (kata pod)
export PGUSER=postgres
psql -h 127.0.0.1 -qc checkpoint; psql -h 127.0.0.1 -p 5433 -qc checkpoint
for x in 5432:e-kata-virtiofs 5433:f-kata-loop-ext4; do p=${x%%:*}; l=${x#*:}
  for i in 1 2 3; do out=$(pgbench -h 127.0.0.1 -p $p -S -c 4 -j 2 -T 60 -n postgres 2>&1)
  echo "$l ro run$i tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$out" | head -1) lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$out")"; done; done
for r in 1 2 3; do for x in 5432:e-kata-virtiofs 5433:f-kata-loop-ext4; do p=${x%%:*}; l=${x#*:}
  out=$(pgbench -h 127.0.0.1 -p $p -c 4 -j 2 -T 60 -n postgres 2>&1)
  echo "$l rw round$r tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$out" | head -1) lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$out")"; done; done
