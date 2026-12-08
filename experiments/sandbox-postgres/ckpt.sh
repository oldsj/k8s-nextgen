#!/bin/bash
# ckpt.sh <id> <ip> <img> [load=1|0] [extra checkpoint flags] [extra restore flags]
# One checkpoint/restore cycle of a running Postgres under runsc, with consistency checks.
# Needs table w(id bigint primary key) and pgbench tables. Prints key=value lines.
# Env PRE: a command run before every create (netstack: re-add the netns address that runsc took).
ID=$1; IP=$2; IMG=$3; LOAD=${4:-1}; CF=${5:-}; RF=${6:-}
R=${R:-"/work/gv/runsc --root=/work/rs --network=host --platform=systrap"}
B=$($R state $ID | jq -r .bundle)
export PGUSER=postgres PGHOST=$IP PGCONNECT_TIMEOUT=2
now() { echo $EPOCHREALTIME; }
ms() { awk -v a=$1 -v b=$2 'BEGIN{printf "%.0f", (b-a)*1000}'; }
psql -qc 'create table if not exists w(id bigint primary key, ts timestamptz default now())'
start=$(psql -Atc 'select coalesce(max(id),0) from w')
rm -f /work/logs/acked; WP=""; PP=""
if [ $LOAD = 1 ]; then
  psql -qAtc "create extension if not exists pg_prewarm; select pg_prewarm('pgbench_accounts'), pg_prewarm('pgbench_accounts_pkey')" >/dev/null
  ( i=$start; while :; do i=$((i+1)); psql -qAtc "insert into w(id) values ($i)" >/dev/null 2>&1 && echo $i > /work/logs/acked || break; done ) &
  WP=$!
  pgbench -n -c 2 -j 1 -T 600 postgres > /work/logs/pgb.out 2>&1 & PP=$!
  sleep 5
fi
rm -rf $IMG; mkdir -p $IMG
t0=$(now); $R checkpoint --image-path=$IMG $CF $ID; rc=$?; t1=$(now)
echo "checkpoint_rc=$rc checkpoint_ms=$(ms $t0 $t1)"
[ -n "$WP" ] && { wait $WP 2>/dev/null; kill $PP 2>/dev/null; wait $PP 2>/dev/null; }
acked=$(cat /work/logs/acked 2>/dev/null || echo $start)
echo "acked=$acked image_mb=$(du -sm $IMG | cut -f1)"; ls -la $IMG | awk 'NR>1{print "  file", $5, $9}'
$R list | grep "^$ID "
[ -n "${BETWEEN:-}" ] && eval "$BETWEEN"
$R delete $ID 2>/dev/null
[ -n "${PRE:-}" ] && eval "$PRE"
t2=$(now); { $R create -bundle $B $ID && $R restore -detach --image-path=$IMG $RF -bundle $B $ID; } > /work/logs/$ID.restore.out 2>&1; rc=$?; t3=$(now)
until psql -Atc 'select 1' >/dev/null 2>&1; do sleep 0.005; [ $(ms $t3 $(now)) -gt 60000 ] && break; done; t4=$(now)
timeout 120 $R wait --restore $ID >/dev/null 2>&1; t5=$(now)
echo "restore_rc=$rc create_restore_ms=$(ms $t2 $t3) first_answer_ms=$(ms $t2 $t4) full_restore_ms=$(ms $t2 $t5)"
check() {
  psql -Atc "select 'maxid='||coalesce(max(id),0) from w"
  psql -Atc "select 'invariant='||((select sum(abalance) from pgbench_accounts)=(select sum(bbalance) from pgbench_branches) and (select sum(bbalance) from pgbench_branches)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history))"
  psql -qc 'create extension if not exists amcheck' >/dev/null
  pg_amcheck -h $IP -U postgres -a --heapallindexed >/tmp/amc.out 2>&1; echo "amcheck_rc=$? $(head -c 300 /tmp/amc.out)"
  psql -Atc "insert into w(id) select coalesce(max(id),0)+1 from w returning 'newwrite='||id" | head -1
  psql -Atc "checkpoint" >/dev/null && psql -Atc "select 'walswitch='||pg_switch_wal()" && psql -Atc "checkpoint" >/dev/null && echo checkpoint_ok
}
check
psql -Atc "select 'clock_skew_s='||round(extract(epoch from now())::numeric - $(date +%s.%N),3)"
# clean stop and restart, checks again
$R kill $ID INT; for i in $(seq 100); do $R state $ID 2>/dev/null | jq -e '.status=="stopped"' >/dev/null && break; sleep 0.1; done
$R delete $ID; [ -n "${PRE:-}" ] && eval "$PRE"; $R run -detach -bundle $B $ID > /work/logs/$ID.out 2>&1
t6=$(now); until psql -Atc 'select 1' >/dev/null 2>&1; do sleep 0.05; [ $(ms $t6 $(now)) -gt 60000 ] && { echo restart_timeout; break; }; done
echo "after clean restart:"; check
grep -E 'redo|recover|shut down|ERROR|FATAL|PANIC' /work/logs/$ID.out | tail -5
