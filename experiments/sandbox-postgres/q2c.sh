#!/bin/bash
# q2c.sh : netstack restore with the netns address re-added; checkpoint --leave-running pause (node pod, under the bench lock)
cd /work
RN="/work/gv/runsc --root=/work/rs-ns --network=sandbox --platform=systrap"
ADD="ip -n sb2 addr add 10.77.2.2/24 dev esb2 2>/dev/null; true"
echo "== netstack: addresses on esb2 in netns sb2 (runsc --network=sandbox takes them at create)"
echo "now: $(ip -n sb2 -br addr show esb2)"
$RN kill b KILL 2>/dev/null; sleep 1; $RN delete -force b 2>/dev/null
eval "$ADD"; echo "before run: $(ip -n sb2 -br addr show esb2)"
$RN run -detach -bundle /work/b/b b > /work/logs/b.out 2>&1
for i in $(seq 600); do psql -h 10.77.2.2 -U postgres -Atc 'select 1' >/dev/null 2>&1 && break; sleep 0.1; done
echo "after run: $(ip -n sb2 -br addr show esb2) answer=$(psql -h 10.77.2.2 -U postgres -Atc 'select 1' 2>&1 | head -1)"
echo "== warm netstack, address re-added before each create"
R="$RN" PRE="$ADD" ./ckpt.sh b 10.77.2.2 /work/img/q2-ns 1
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
echo "== warm checkpoint --leave-running: pause seen by a client committing in a loop"
export PGUSER=postgres
psql -h 10.77.1.2 -qc 'create table if not exists beat(ts timestamptz)' -c 'truncate beat'
( while :; do psql -h 10.77.1.2 -qAtc "insert into beat values (clock_timestamp())" >/dev/null 2>&1; done ) & WP=$!
pgbench -h 10.77.1.2 -n -c 2 -j 1 -T 30 postgres > /work/logs/pgb-lr.out 2>&1 & PP=$!
sleep 5; mkdir -p /work/img/q2-lr; t0=$EPOCHREALTIME
$R checkpoint --leave-running --image-path=/work/img/q2-lr a; echo "rc=$? checkpoint_leave_running_ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}') image_mb=$(du -sm /work/img/q2-lr | cut -f1)"
sleep 3; kill $WP; wait $PP; grep -E 'tps|failed' /work/logs/pgb-lr.out
psql -h 10.77.1.2 -Atc "select 'max_gap_ms='||round(max(g))||' median_gap_ms='||round((percentile_cont(0.5) within group (order by g))::numeric,1) from (select extract(epoch from ts - lag(ts) over (order by ts))*1000 g from beat) x"
