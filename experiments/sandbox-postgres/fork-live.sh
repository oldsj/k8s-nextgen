#!/bin/bash
# fork-live.sh : (Lima VM, root) fork without stopping A: pause, dm-thin snapshot, checkpoint --leave-running, resume
cd /work
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
export PGUSER=postgres PGCONNECT_TIMEOUT=2 PATH=/usr/lib/postgresql/17/bin:$PATH
now() { echo $EPOCHREALTIME; }
ms() { awk -v a=$1 -v b=$2 'BEGIN{printf "%.0f", (b-a)*1000}'; }
psql -h 10.77.1.2 -qc 'create table if not exists beat(ts timestamptz)'
( while :; do psql -h 10.77.1.2 -qAtc "insert into beat values (clock_timestamp())" >/dev/null 2>&1; done ) & WP=$!
pgbench -h 10.77.1.2 -n -c 2 -j 1 -T 600 postgres > /work/logs/pgb.out 2>&1 & PP=$!
sleep 3
rm -rf /work/img/live
T0=$(now); $R pause A; t1=$(now)
dmsetup suspend v0; dmsetup message /dev/mapper/pool 0 "create_snap 1 0"; dmsetup resume v0; t2=$(now)
$R checkpoint --leave-running --image-path=/work/img/live A; rc=$?; t3=$(now)
$R resume A; t4=$(now)
echo "pause_ms=$(ms $T0 $t1) snap_ms=$(ms $t1 $t2) checkpoint_leave_running_rc=$rc checkpoint_ms=$(ms $t2 $t3) resume_ms=$(ms $t3 $t4) A_stopped_ms=$(ms $T0 $t4)"
$R list
sleep 3; kill $WP $PP; wait $WP $PP 2>/dev/null
psql -h 10.77.1.2 -Atc "select 'max_gap_between_A_commits_ms='||round(max(g)) from (select extract(epoch from ts - lag(ts) over (order by ts))*1000 g from beat) x"
dmsetup create v1 --table "0 $((3*1024*1024*2)) thin /dev/mapper/pool 1"; mount /dev/mapper/v1 /vols/v1
$R create -bundle /work/b/B B > /work/logs/B.out 2>&1 && $R restore -detach --image-path=/work/img/live -bundle /work/b/B B >> /work/logs/B.out 2>&1; echo "restore_B_rc=$?"
until psql -h 10.77.2.2 -Atc 'select 1' >/dev/null 2>&1; do sleep 0.01; [ $(ms $t4 $(now)) -gt 30000 ] && { echo B_no_answer; tail -5 /work/logs/B.out; break; }; done
for H in 10.77.1.2 10.77.2.2; do echo "[$H] invariant=$(psql -h $H -Atc "select (select sum(abalance) from pgbench_accounts)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history)") write=$(psql -h $H -Atc "insert into br values ('live-$H') returning tag") seen=$(psql -h $H -Atc "select string_agg(tag,',') from br where tag like 'live-%'")"; pg_amcheck -h $H -U postgres -d postgres --heapallindexed >/dev/null 2>&1; echo "[$H] amcheck_rc=$?"; done
