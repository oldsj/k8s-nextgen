#!/bin/bash
# krw.sh : read-write only, runc vs runsc netstack vs runsc host network, 3 interleaved rounds of 20 s (client over each veth)
export PGUSER=postgres; ROWS="10.77.10.2:a-runc 10.77.2.2:b-runsc-systrap-netstack 10.77.1.2:c-runsc-systrap-host"
for x in $ROWS; do psql -h ${x%%:*} -qc checkpoint; done
for r in 1 2 3; do for x in $ROWS; do h=${x%%:*}; l=${x#*:}
  o=$(pgbench -h $h -n -c 4 -j 2 -T 20 postgres 2>&1); echo "$l rw round$r tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$o") lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$o")"; done; done
