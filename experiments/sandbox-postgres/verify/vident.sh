#!/bin/bash
# vident.sh : (Lima VM, root, after fork.sh) independent checks on A (v0), B (v1, fork) and C (v2, disk branch):
#   consistency, and anything shared between the copies that should not be
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
export PGUSER=postgres PGCONNECT_TIMEOUT=3 PATH=/usr/lib/postgresql/17/bin:$PATH
for x in A:10.77.1.2:v0 B:10.77.2.2:v1 C:10.77.3.2:v2; do n=${x%%:*}; r=${x#*:}; H=${r%%:*}; v=${r#*:}
  echo "-- $n ($H on /vols/$v)"
  psql -h $H -Atc "select 'sysid='||system_identifier from pg_control_system()"
  psql -h $H -Atc "select 'timeline='||timeline_id||' redo_lsn='||redo_lsn from pg_control_checkpoint()"
  psql -h $H -Atc "select 'slots='||count(*) from pg_replication_slots"
  psql -h $H -Atc "select 'inv='||((select sum(abalance) from pgbench_accounts)=(select sum(bbalance) from pgbench_branches) and (select sum(bbalance) from pgbench_branches)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history))||' w_rows='||count(*)||' w_max='||max(id)||' w_md5='||md5(string_agg(id::text,',' order by id)) from w"
  pg_amcheck -h $H -a --heapallindexed >/dev/null 2>&1; echo "amcheck_rc=$?"
  echo "write=$(psql -h $H -Atc "insert into w(id) select max(id)+1000000 from w returning id" 2>&1 | head -1) ckpt=$(psql -h $H -Atc checkpoint 2>&1) wal=$(psql -h $H -Atc 'select pg_switch_wal()' 2>&1)"
  echo "postmaster.pid: $(head -3 /vols/$v/pg/postmaster.pid 2>&1 | tr '\n' ' ')"
  echo "pid inside sandbox: $(psql -h $H -Atc 'select pg_backend_pid()') backend start: $(psql -h $H -Atc 'select pg_postmaster_start_time()')"
done
echo "-- open files of each sandbox's host processes, by volume"
for c in A B C; do
  pids=$($R list -format=json 2>/dev/null | jq -r ".[]|select(.id==\"$c\")|.pid")
  # sandbox + gofer processes: those whose cmdline names this container id
  all=$(pgrep -f "runsc.*(boot|gofer).*$c\$" ; pgrep -f "runsc-gofer.*$c" ; pgrep -f "runsc-sandbox.*$c"; echo $pids)
  for p in $(echo $all | tr ' ' '\n' | sort -u); do
    for v in v0 v1 v2; do n=$(ls -l /proc/$p/fd 2>/dev/null | grep -c "/vols/$v/"); [ $n -gt 0 ] && echo "$c host pid $p ($(tr '\0' ' ' </proc/$p/cmdline | cut -c1-60)) fds into /vols/$v: $n"; done
  done
done
echo "-- mount sources seen by each runsc process (any pointing at another volume?)"
for p in $(pgrep -f 'runsc'); do echo "$p $(tr '\0' ' ' </proc/$p/cmdline | grep -oE '(gofer|boot)[^ ]*' | head -1) $(grep -oE '/vols/v[0-9]' /proc/$p/mountinfo 2>/dev/null | sort | uniq -c | tr '\n' ' ')"; done | sort -u | head -20
