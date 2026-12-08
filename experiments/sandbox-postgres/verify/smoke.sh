cd /work; export PGUSER=postgres; psql -h 10.77.1.2 -qc 'create table if not exists w(id bigint primary key, ts timestamptz default now())'
time ./ckpt.sh c 10.77.1.2 /work/img/smoke 1 2>&1 | grep -E 'checkpoint_rc|acked|restore_rc|maxid|invariant|amcheck|newwrite|checkpoint_ok' | tr '\n' ' '; rm -rf /work/img/smoke
