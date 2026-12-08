#!/bin/bash
# vlib.sh : helpers for the verifier's scripts in the node pod (own runsc root /work/vrs, data /work/vpg, images /work/vimg)
export PGUSER=postgres PGCONNECT_TIMEOUT=3
RS=${RS:-/work/gv/runsc}; NET=${NET:-host}
R="$RS --root=/work/vrs$([ $NET = sandbox ] && echo -ns) --network=$NET --platform=systrap"
mkdir -p /work/vrs /work/vrs-ns /work/vpg /work/vb /work/vimg /work/logs
now() { echo $EPOCHREALTIME; }
ms() { awk -v a=$1 -v b=$2 'BEGIN{printf "%.0f", (b-a)*1000}'; }
net() { [ -e /var/run/netns/$1 ] || /work/mknet.sh $1 $2; }             # net <ns> <n> -> 10.77.<n>.2
ip_of() { echo 10.77.$1.2; }
newdb() { rm -rf $1; /work/initdb.sh $1; }                               # newdb <pgdata>
bundle() { /work/bundle.sh $1 $2 $3 >/dev/null; }                        # bundle <dir> <pgdata> <netns>
waitup() { local t=$(now); until psql -h $1 -Atc 'select 1' >/dev/null 2>&1; do sleep 0.01; [ $(ms $t $(now)) -gt ${2:-60000} ] && { echo "TIMEOUT waiting for $1"; return 1; }; done; return 0; }
stopc() { $R kill $1 ${2:-INT} 2>/dev/null; for i in $(seq 200); do $R state $1 2>/dev/null | jq -e '.status=="stopped"' >/dev/null 2>&1 && break; sleep 0.1; done; $R delete -force $1 2>/dev/null; }
restore() { $R delete -force $1 2>/dev/null; $R create -bundle $2 $1 > /work/logs/v-$1.restore 2>&1 && $R restore -detach --image-path=$3 -bundle $2 $1 >> /work/logs/v-$1.restore 2>&1; echo "restore_rc=$?"; }
# copy a stopped or paused instance's data dir: the stand-in for a volume snapshot (reflink if XFS allows it)
snap() { rm -rf $2; cp -a --reflink=auto $1 $2; }
# checks <ip> <acked> : writer ids 1..acked all present and contiguous, static table checksum, pgbench invariant, amcheck, new write
checks() { local h=$1 a=$2
  psql -h $h -Atc "select 'w: count='||count(*)||' max='||coalesce(max(id),0)||' missing_upto_acked='||($a - count(*) filter (where id<=$a))||' contiguous='||(count(*)=coalesce(max(id),0)) from w" 2>&1 | head -2
  psql -h $h -Atc "select 's_md5='||md5(string_agg(id::text||v,',' order by id)) from s" 2>&1 | head -1
  psql -h $h -Atc "select 'invariant='||((select sum(abalance) from pgbench_accounts)=(select sum(bbalance) from pgbench_branches) and (select sum(bbalance) from pgbench_branches)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history))" 2>&1 | head -1
  pg_amcheck -h $h -a --heapallindexed > /tmp/amc.$h 2>&1; echo "amcheck_rc=$? $(head -c 200 /tmp/amc.$h | tr '\n' ' ')"
  psql -h $h -Atc "insert into w(id) select coalesce(max(id),0)+1 from w returning 'newwrite='||id" 2>&1 | head -1
  psql -h $h -Atc "checkpoint" 2>&1 | head -1; psql -h $h -Atc "select 'walswitch='||pg_switch_wal()" 2>&1 | head -1
}
# setup <id> <pgdata> <ns> <n> [scale] : fresh instance with pgbench tables, writer table w, static table s (100k rows)
setup() { newdb $2; net $3 $4; bundle /work/vb/$1 $2 $3; $R delete -force $1 2>/dev/null
  $R run -detach -bundle /work/vb/$1 $1 > /work/logs/v-$1.out 2>&1; local h=$(ip_of $4); waitup $h || return 1
  pgbench -h $h -i -s ${5:-5} -q postgres >/dev/null 2>&1
  psql -h $h -qc 'create table w(id bigint primary key, ts timestamptz default now())' -c "create table s as select g id, md5(g::text) v from generate_series(1,100000) g" -c 'create extension amcheck' -c 'create extension pg_prewarm'
  psql -h $h -Atc "select 's_md5_before='||md5(string_agg(id::text||v,',' order by id)) from s"; }
# load <ip> : writer (one id per commit, logs last acked to /work/logs/acked.<ip>) plus pgbench -c 2; sets WP PP
load() { local h=$1; local st=$(psql -h $h -Atc 'select coalesce(max(id),0) from w'); echo $st > /work/logs/acked.$h
  ( i=$st; while :; do i=$((i+1)); psql -h $h -qAtc "insert into w(id) values ($i)" >/dev/null 2>&1 && echo $i > /work/logs/acked.$h || break; done ) & WP=$!
  pgbench -h $h -n -c 2 -j 1 -T 600 postgres > /work/logs/pgb.$h 2>&1 & PP=$!; }
unload() { kill $WP 2>/dev/null; wait $WP 2>/dev/null; kill $PP 2>/dev/null; wait $PP 2>/dev/null; }
