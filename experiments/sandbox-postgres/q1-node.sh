#!/bin/bash
# q1-node.sh : Q1 rows (b) and (d) read-only, then read-write for rows (a)-(d) interleaved in rounds (node pod)
cd /work
for h in 10.77.10.2 10.77.1.2 10.77.2.2 10.77.4.2; do psql -h $h -U postgres -qc checkpoint; done
./bench.sh 10.77.2.2 b-runsc-systrap-netstack 3 60 | grep ' ro '
./bench.sh 10.77.4.2 d-runsc-kvm-netstack 3 60 | grep ' ro '
for r in 1 2 3; do for x in 10.77.10.2:a-runc 10.77.2.2:b-runsc-systrap-netstack 10.77.1.2:c-runsc-systrap-host 10.77.4.2:d-runsc-kvm-netstack; do
  h=${x%%:*}; l=${x#*:}
  out=$(PGUSER=postgres pgbench -h $h -c 4 -j 2 -T 60 -n postgres 2>&1)
  echo "$l rw round$r tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$out" | head -1) lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$out")"
done; done
