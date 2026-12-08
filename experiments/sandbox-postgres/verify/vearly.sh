#!/bin/bash
# vearly.sh : 3 more runs of "image restored over a volume copy ~2 s OLDER than the image": live checks, then
# 20 acknowledged writes and a crash WITHOUT a manual CHECKPOINT, then crash recovery and checks.
source /work/_v/vlib.sh; H=$(ip_of 22)
setup c2 /work/vpg/c2 v2 22 5 >/dev/null
for k in 1 2 3; do
  $R delete -force c2 2>/dev/null; bundle /work/vb/c2 /work/vpg/c2 v2; $R run -detach -bundle /work/vb/c2 c2 > /work/logs/v-c2.out 2>&1; waitup $H 30000
  load $H; sleep 3; $R pause c2; snap /work/vpg/c2 /work/vpg/c2-e$k; $R resume c2; sleep 2
  I=/work/vimg/c2-e; rm -rf $I; mkdir -p $I; $R checkpoint --image-path=$I c2; unload; A=$(cat /work/logs/acked.$H)
  $R delete -force c2; bundle /work/vb/c2-e$k /work/vpg/c2-e$k v2; restore c2 /work/vb/c2-e$k $I >/dev/null; waitup $H 10000
  inv=$(psql -h $H -Atc "select (select sum(abalance) from pgbench_accounts)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history)")
  pg_amcheck -h $H -a --heapallindexed >/dev/null 2>&1; am=$?
  live=$(psql -h $H -Atc "select count(*)||'/'||max(id) from w")
  for j in $(seq 20); do psql -h $H -qAtc "insert into w(id) select max(id)+1 from w" >/dev/null 2>&1 && last=$(psql -h $H -Atc 'select max(id) from w'); done
  $R kill c2 KILL; sleep 0.5; $R delete -force c2; $R run -detach -bundle /work/vb/c2-e$k c2 > /work/logs/v-c2e.out 2>&1; waitup $H 30000 || { echo "run $k: did not come back: $(grep -E 'PANIC|FATAL|LOG' /work/logs/v-c2e.out | tail -3)"; continue; }
  inv2=$(psql -h $H -Atc "select (select sum(abalance) from pgbench_accounts)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history)" 2>&1)
  pg_amcheck -h $H -a --heapallindexed > /tmp/am2 2>&1; am2=$?
  echo "run $k: acked_before_image=$A live: invariant=$inv amcheck_rc=$am w=$live | 20 acked writes up to id $last | after crash: w=$(psql -h $H -Atc "select count(*)||'/'||max(id)||' contiguous='||(count(*)=max(id)) from w") invariant=$inv2 amcheck_rc=$am2 $(head -c 200 /tmp/am2 | grep -v template1 | tr '\n' ' ') log: $(grep -E 'redo (done|starts)|invalid record|PANIC' /work/logs/v-c2e.out | sed 's/.*UTC \[[0-9]*\] //' | tr '\n' ';' | head -c 250)"
  $R kill c2 KILL; sleep 0.3; $R delete -force c2; rm -rf /work/vpg/c2-e$k
done
$R kill c2 KILL; $R delete -force c2; rm -rf /work/vpg/c2 /work/vimg/c2-e
