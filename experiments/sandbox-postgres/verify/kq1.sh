#!/bin/bash
# kq1.sh <kata|runc> : like-for-like Q1 run. Client on loopback beside the server in both (kata: guest loopback;
# runc: loopback inside the server's netns), same 2-CPU cgroup as the server, buffers prewarmed, a 20 s warm-up,
# then 3 x 35 s read-only, 15 s read-only with a new connection per transaction (-C) and 3 x 15 s read-write. Also: idle CPU of the cgroup, syscall cost, one-client latency, fsync rate.
M=$1; export PGUSER=postgres
if [ $M = kata ]; then X=""; PGD=/var/lib/postgresql/data; CG=/sys/fs/cgroup
else X="ip netns exec sbr"; PGD=/work/pg/runc; CG=/sys/fs/cgroup$(dirname $(cut -d: -f3 /proc/self/cgroup)); fi
P="$X pgbench -h 127.0.0.1 -n"
st() { awk '/^usage_usec|^nr_throttled|^throttled_usec/{printf "%s=%s ", $1, $2}' $CG/cpu.stat; }
u0=$(awk '/^usage_usec/{print $2}' $CG/cpu.stat); sleep 5; u1=$(awk '/^usage_usec/{print $2}' $CG/cpu.stat)
echo "$M idle_cpu_of_cgroup=$(( (u1-u0)/50000 ))% cpu.max=$(cat $CG/cpu.max) nproc=$(nproc) kernel=$(uname -r)"
t0=$EPOCHREALTIME; dd if=/dev/zero of=/dev/null bs=1 count=2000000 2>/dev/null; echo "$M dd_1byte_x2M_ms=$(awk -v a=$t0 -v b=$EPOCHREALTIME 'BEGIN{printf "%.0f",(b-a)*1000}') (4M read/write syscalls)"
$X psql -h 127.0.0.1 -qAtc "create extension if not exists pg_prewarm; select pg_prewarm('pgbench_accounts'), pg_prewarm('pgbench_accounts_pkey')" >/dev/null
$X psql -h 127.0.0.1 -Atc "select '$M settings: '||string_agg(name||'='||setting,' ') from pg_settings where name in ('shared_buffers','fsync','synchronous_commit','wal_sync_method','huge_pages','max_connections','full_page_writes','jit')"
echo "$M fsync: $(pg_test_fsync -s 2 -f $PGD/v_pgtf 2>&1 | grep -E 'fdatasync  ' | head -1 | tr -s ' ')"; rm -f $PGD/v_pgtf
o=$($P -S -c 1 -j 1 -T 10 postgres 2>&1); echo "$M ro_1client tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$o") lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$o")"
$P -S -c 4 -j 2 -T 20 postgres >/dev/null 2>&1; echo "$M warm-up done"
for i in 1 2 3; do s0=$(st); o=$($P -S -c 4 -j 2 -T 35 postgres 2>&1)
  echo "$M ro run$i tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$o") lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$o") | before: $s0| after: $(st)"; done
o=$($P -S -C -c 4 -j 2 -T 15 postgres 2>&1); echo "$M ro_new_connection_per_txn tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$o") lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$o")"
$X psql -h 127.0.0.1 -qc checkpoint
for i in 1 2 3; do o=$($P -c 4 -j 2 -T 15 postgres 2>&1)
  echo "$M rw run$i tps=$(grep -oP 'tps = \K[0-9.]+' <<<"$o") lat_ms=$(grep -oP 'latency average = \K[0-9.]+' <<<"$o")"; done
