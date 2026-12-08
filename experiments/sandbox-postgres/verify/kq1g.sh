#!/bin/bash
# kq1g.sh : gVisor rows against runc, the author's method (client in the pod netns over each server's veth), with
# prewarm and a 15 s warm-up per row, 3 x 30 s read-only, then 3 interleaved rounds of 15 s read-write.
export PGUSER=postgres; cd /work
for p in $(pgrep -f 'runsc-sandbox|gvisor_sentry' | head -0); do :; done
echo "cgroups: runc pg $(cut -d: -f3 /proc/$(pgrep -of 'pg/runc')/cgroup | cut -c1-60) | sandboxes: $(for id in b c; do r=/work/rs; [ $id = b ] && r=/work/rs-ns; p=$(/work/gv/runsc --root=$r state $id | jq -r .pid); cut -d: -f3 /proc/$p/cgroup | cut -c1-60; done | sort | uniq -c | tr '\n' ' ')"
ROWS="10.77.10.2:a-runc 10.77.2.2:b-runsc-systrap-netstack 10.77.1.2:c-runsc-systrap-host"
for x in $ROWS; do h=${x%%:*}; l=${x#*:}
  psql -h $h -qAtc "select pg_prewarm('pgbench_accounts'), pg_prewarm('pgbench_accounts_pkey')" >/dev/null; psql -h $h -qc checkpoint
  pgbench -h $h -n -S -c 4 -j 2 -T 15 postgres >/dev/null 2>&1
  for i in 1 2 3; do o=$(pgbench -h $h -n -S -c 4 -j 2 -T 30 postgres 2>&1); echo "$l ro run$i tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$o") lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$o")"; done
done
for r in 1 2 3; do for x in $ROWS; do h=${x%%:*}; l=${x#*:}
  o=$(pgbench -h $h -n -c 4 -j 2 -T 15 postgres 2>&1); echo "$l rw round$r tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$o") lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$o")"; done; done
