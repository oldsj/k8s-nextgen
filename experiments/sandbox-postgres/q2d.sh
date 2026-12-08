#!/bin/bash
# q2d.sh : checkpoint --leave-running pause (rerun of the q2c step with a fresh image directory)
cd /work
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
echo "== warm checkpoint --leave-running: pause seen by a client committing in a loop"
export PGUSER=postgres
psql -h 10.77.1.2 -qc 'create table if not exists beat(ts timestamptz)' -c 'truncate beat'
( while :; do psql -h 10.77.1.2 -qAtc "insert into beat values (clock_timestamp())" >/dev/null 2>&1; done ) & WP=$!
pgbench -h 10.77.1.2 -n -c 2 -j 1 -T 30 postgres > /work/logs/pgb-lr.out 2>&1 & PP=$!
sleep 5; rm -rf /work/img/q2-lr; mkdir -p /work/img/q2-lr; t0=$EPOCHREALTIME
$R checkpoint --leave-running --image-path=/work/img/q2-lr a; echo "rc=$? checkpoint_leave_running_ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}') image_mb=$(du -sm /work/img/q2-lr | cut -f1)"
sleep 3; kill $WP; wait $PP; grep -E 'tps|failed' /work/logs/pgb-lr.out
psql -h 10.77.1.2 -Atc "select 'max_gap_ms='||round(max(g))||' median_gap_ms='||round((percentile_cont(0.5) within group (order by g))::numeric,1) from (select extract(epoch from ts - lag(ts) over (order by ts))*1000 g from beat) x"
