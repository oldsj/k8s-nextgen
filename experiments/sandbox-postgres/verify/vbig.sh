#!/bin/bash
# vbig.sh : checkpoint while a large transaction (one INSERT of 1.5M rows, autocommit) is finishing.
# For several offsets around its commit: is it all-or-nothing after restore, and does the client's ack match?
source /work/_v/vlib.sh; H=$(ip_of 21)
psql -h $H -qc 'drop table if exists big' -c 'create table big(g int, pad text)'
t0=$(now); psql -h $H -qc "insert into big select g, repeat('x',200) from generate_series(1,1500000) g"; D=$(ms $t0 $(now)); echo "insert alone takes ${D} ms"
for f in 0.80 0.90 0.95 0.98 1.00 1.02 1.05; do
  psql -h $H -qc 'truncate big' -c checkpoint
  off=$(awk -v d=$D -v f=$f 'BEGIN{printf "%.3f", d*f/1000}')
  ( psql -h $H -c "insert into big select g, repeat('x',200) from generate_series(1,1500000) g" > /work/logs/big.out 2>&1; echo "client_rc=$?" >> /work/logs/big.out ) & BP=$!
  sleep $off; I=/work/vimg/big; rm -rf $I; mkdir -p $I; $R checkpoint --image-path=$I c1; ck=$?; wait $BP
  ack=$(grep -c 'INSERT 0 1500000' /work/logs/big.out)
  restore c1 /work/vb/c1 $I >/dev/null; waitup $H
  # the restored backend's connection was reset; a statement still running in it is aborted with the connection
  sleep 0.5; c=$(psql -h $H -Atc 'select count(*) from big')
  pg_amcheck -h $H -a --heapallindexed >/dev/null 2>&1; am=$?
  $R kill c1 KILL; sleep 0.5; $R delete -force c1; $R run -detach -bundle /work/vb/c1 c1 > /work/logs/v-c1.out 2>&1; waitup $H
  c2=$(psql -h $H -Atc 'select count(*) from big')
  echo "offset=${f}x checkpoint_rc=$ck client_acked=$ack client='$(grep -vE '^$' /work/logs/big.out | tr '\n' ' ' | head -c 120)' rows_after_restore=$c amcheck_rc=$am rows_after_crash_restart=$c2"
done
rm -rf /work/vimg/big
