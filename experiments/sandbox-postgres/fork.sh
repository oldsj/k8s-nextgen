#!/bin/bash
# fork.sh : (Lima VM, root) full fork (checkpoint + dm-thin snapshot, two restores) then disk-only branch
cd /work
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
export PGUSER=postgres PGCONNECT_TIMEOUT=2 PATH=/usr/lib/postgresql/17/bin:$PATH
now() { echo $EPOCHREALTIME; }
ms() { awk -v a=$1 -v b=$2 'BEGIN{printf "%.0f", (b-a)*1000}'; }
check() { # host
  local H=$1
  echo "  [$H] maxid=$(psql -h $H -Atc 'select max(id) from w') rows_w=$(psql -h $H -Atc 'select count(*) from w')"
  echo "  [$H] invariant=$(psql -h $H -Atc "select (select sum(abalance) from pgbench_accounts)=(select sum(bbalance) from pgbench_branches) and (select sum(bbalance) from pgbench_branches)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history)")"
  pg_amcheck -h $H -U postgres -a --heapallindexed >/tmp/amc.$H 2>&1; echo "  [$H] amcheck_rc=$? $(head -c 200 /tmp/amc.$H)"
  echo "  [$H] sysid=$(psql -h $H -Atc 'select system_identifier from pg_control_system()') checkpoint=$(psql -h $H -Atc 'checkpoint' 2>&1) walswitch=$(psql -h $H -Atc 'select pg_switch_wal()' 2>&1)"
}
load() { # host -> starts writer + pgbench
  local H=$1; rm -f /work/logs/acked
  ( i=$(psql -h $H -Atc 'select coalesce(max(id),0) from w'); while :; do i=$((i+1)); psql -h $H -qAtc "insert into w(id) values ($i)" >/dev/null 2>&1 && echo $i > /work/logs/acked || break; done ) & WP=$!
  pgbench -h $H -n -c 2 -j 1 -T 600 postgres > /work/logs/pgb.out 2>&1 & PP=$!
  sleep 5
}
echo "== full fork"
load 10.77.1.2
rm -rf /work/img/fork; mkdir -p /work/img
T0=$(now); $R checkpoint --image-path=/work/img/fork A; t1=$(now)
dmsetup suspend v0; t2=$(now); dmsetup message /dev/mapper/pool 0 "create_snap 1 0"; t3=$(now); dmsetup resume v0; t4=$(now)
dmsetup create v1 --table "0 $((3*1024*1024*2)) thin /dev/mapper/pool 1"; mkdir -p /vols/v1; mount /dev/mapper/v1 /vols/v1; t5=$(now)
wait $WP 2>/dev/null; kill $PP 2>/dev/null; wait $PP 2>/dev/null; acked=$(cat /work/logs/acked)
[ -e /var/run/netns/i2 ] || /work/sp/mknet.sh i2 2
[ -f /work/b/B/config.json ] || /work/sp/bundle.sh /work/b/B /vols/v1/pg i2
$R delete A; t6=$(now)
( $R create -bundle /work/b/A A && $R restore -detach --image-path=/work/img/fork -bundle /work/b/A A ) > /work/logs/A.out 2>&1 & PA=$!
( $R create -bundle /work/b/B B && $R restore -detach --image-path=/work/img/fork -bundle /work/b/B B ) > /work/logs/B.out 2>&1 & PB=$!
wait $PA $PB; t7=$(now)
until psql -h 10.77.1.2 -Atc 'select 1' >/dev/null 2>&1 && psql -h 10.77.2.2 -Atc 'select 1' >/dev/null 2>&1; do sleep 0.01; done; T1=$(now)
echo "checkpoint_ms=$(ms $T0 $t1) suspend_ms=$(ms $t1 $t2) create_snap_ms=$(ms $t2 $t3) resume_ms=$(ms $t3 $t4) v0_frozen_ms=$(ms $t1 $t4) activate_mount_v1_ms=$(ms $t4 $t5) restore_both_ms=$(ms $t6 $t7) total_fork_ms=$(ms $T0 $T1) image_mb=$(du -sm /work/img/fork|cut -f1)"
echo "acked_before_fork=$acked"
tag=${T0%.*}
for H in 10.77.1.2 10.77.2.2; do psql -h $H -qc 'create table if not exists br(tag text)'; done
psql -h 10.77.1.2 -Atc "insert into br values ('A-$tag') returning 'A wrote '||tag"
psql -h 10.77.2.2 -Atc "insert into br values ('B-$tag') returning 'B wrote '||tag"
echo "A sees: $(psql -h 10.77.1.2 -Atc "select string_agg(tag, ',') from br where tag like '%-$tag'")  B sees: $(psql -h 10.77.2.2 -Atc "select string_agg(tag, ',') from br where tag like '%-$tag'")"
for H in 10.77.1.2 10.77.2.2; do pgbench -h $H -n -c 2 -T 10 postgres 2>&1 | grep -E 'tps|failed|aborted' | head -2 | sed "s/^/  [$H] /"; done
check 10.77.1.2; check 10.77.2.2
echo "  [A] acked_ok=$( [ $(psql -h 10.77.1.2 -Atc "select max(id) from w") -ge $acked ] && echo yes || echo NO)  [B] acked_ok=$( [ $(psql -h 10.77.2.2 -Atc "select max(id) from w") -ge $acked ] && echo yes || echo NO)"
echo "== disk-only branch"
load 10.77.1.2
acked=$(cat /work/logs/acked)   # acknowledged before the snapshot starts, so it must be in the snapshot
s0=$(now); dmsetup suspend v0; s1=$(now); dmsetup message /dev/mapper/pool 0 "create_snap 2 0"; dmsetup resume v0; s2=$(now)
dmsetup create v2 --table "0 $((3*1024*1024*2)) thin /dev/mapper/pool 2"; mkdir -p /vols/v2; mount /dev/mapper/v2 /vols/v2; s3=$(now)
[ -e /var/run/netns/i3 ] || /work/sp/mknet.sh i3 3
[ -f /work/b/C/config.json ] || /work/sp/bundle.sh /work/b/C /vols/v2/pg i3
$R run -detach -bundle /work/b/C C > /work/logs/C.out 2>&1; 
until psql -h 10.77.3.2 -Atc 'select 1' >/dev/null 2>&1; do sleep 0.01; done; s4=$(now)
kill $WP $PP 2>/dev/null; wait $WP $PP 2>/dev/null
echo "suspend_call_ms=$(ms $s0 $s1) v0_frozen_ms=$(ms $s0 $s2) activate_mount_ms=$(ms $s2 $s3) cold_start_to_answer_ms=$(ms $s3 $s4) snapshot_to_first_answer_ms=$(ms $s0 $s4)"
echo "acked_at_snapshot=$acked C_maxid=$(psql -h 10.77.3.2 -Atc 'select max(id) from w')"
grep -E 'not properly shut down|redo starts|redo done|ready to accept' /work/logs/C.out
check 10.77.3.2
psql -h 10.77.3.2 -Atc "insert into w(id) select max(id)+1 from w returning 'C wrote '||id"
