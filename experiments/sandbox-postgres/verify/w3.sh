#!/bin/bash
# w3.sh : timed checkpoint/restore under load (author's ckpt.sh, 3 cycles, warm scale-30 instance c) and wake times
cd /work; export PGUSER=postgres
psql -h 10.77.1.2 -qc 'create table if not exists w(id bigint primary key, ts timestamptz default now())'
for k in 1 2 3; do echo "== ckpt cycle $k"; ./ckpt.sh c 10.77.1.2 /work/img/v$k 1 2>&1 | grep -E 'checkpoint_rc|acked|restore_rc|maxid|invariant|amcheck|newwrite|checkpoint_ok|clean restart' | tr '\n' ' '; echo; rm -rf /work/img/v$k; done
pw() { psql -h $1 -qAtc "select pg_prewarm('pgbench_accounts'), pg_prewarm('pgbench_accounts_pkey')" >/dev/null 2>&1; }
pw 10.77.1.2; ./vwake.sh running c sb1 10.77.1.2 3
for m in proxy nfq; do pw 10.77.1.2; ./vwake.sh $m c sb1 10.77.1.2 5; rm -rf /work/img/wake-*; ./vwake.sh $m i sb5 10.77.5.2 5; done
for m in proxy nfq; do pw 10.77.1.2; ./vwake.sh $m c sb1 10.77.1.2 3 --direct-io=on; rm -rf /work/img/wake-*; done
./vwake.sh drop i sb5 10.77.5.2 3
rm -rf /work/img/wake-*
