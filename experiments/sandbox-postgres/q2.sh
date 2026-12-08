#!/bin/bash
# q2.sh : all checkpoint/restore cycles of Q2 (run in the node pod, under the bench lock)
cd /work
export R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
for i in 1 2 3; do echo "== warm $i"; ./ckpt.sh a 10.77.1.2 /work/img/q2-warm$i 1; done
echo "== idle"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle 0
echo "== idle background=false"; ./ckpt.sh i 10.77.5.2 /work/img/q2-idle-nobg 0 "" "--background=false"
echo "== warm compression=flate-best-speed, restore background=false"; ./ckpt.sh a 10.77.1.2 /work/img/q2-flate 1 "--compression=flate-best-speed" "--background=false"
echo "== warm restore background=false"; ./ckpt.sh a 10.77.1.2 /work/img/q2-nobg 1 "" "--background=false"
echo "== warm restore direct-io=on"; ./ckpt.sh a 10.77.1.2 /work/img/q2-dio 1 "" "--direct-io=on"
echo "== warm netstack"; R="/work/gv/runsc --root=/work/rs-ns --network=sandbox --platform=systrap" ./ckpt.sh b 10.77.2.2 /work/img/q2-ns 1
echo "== warm checkpoint --leave-running: pause seen by a client committing in a loop"
export PGUSER=postgres
psql -h 10.77.1.2 -qc 'create table if not exists beat(ts timestamptz)' -c 'truncate beat'
( while :; do psql -h 10.77.1.2 -qAtc "insert into beat values (clock_timestamp())" >/dev/null 2>&1; done ) & WP=$!
pgbench -h 10.77.1.2 -n -c 2 -j 1 -T 30 postgres > /work/logs/pgb-lr.out 2>&1 & PP=$!
sleep 5; mkdir -p /work/img/q2-lr; t0=$EPOCHREALTIME
$R checkpoint --leave-running --image-path=/work/img/q2-lr a; echo "rc=$? checkpoint_leave_running_ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}') image_mb=$(du -sm /work/img/q2-lr | cut -f1)"
sleep 3; kill $WP; wait $PP; grep -E 'tps|failed' /work/logs/pgb-lr.out
psql -h 10.77.1.2 -Atc "select 'max_gap_ms='||round(max(g))||' median_gap_ms='||round((percentile_cont(0.5) within group (order by g))::numeric,1) from (select extract(epoch from ts - lag(ts) over (order by ts))*1000 g from beat) x"
