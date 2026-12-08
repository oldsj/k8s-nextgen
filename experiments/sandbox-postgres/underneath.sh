#!/bin/bash
# underneath.sh : restore a memory image after the data directory changed underneath it (what must never happen)
cd /work; export PGUSER=postgres
R="/work/gv/runsc --root=/work/rs --network=host --platform=systrap"
[ -e /var/run/netns/sb6 ] || ./mknet.sh sb6 6
T=$(date +%s); U=u$T; D=/work/pg/u$T; I=/work/img/u$T   # fresh names each run, nothing is deleted
./initdb.sh $D; ./bundle.sh /work/b/$U $D sb6
$R run -detach -bundle /work/b/$U $U > /work/logs/u.out 2>&1
until psql -h 10.77.6.2 -Atc 'select 1' >/dev/null 2>&1; do sleep 0.1; done
pgbench -h 10.77.6.2 -i -s 1 -q postgres >/dev/null 2>&1
psql -h 10.77.6.2 -qc 'create table w(id bigint primary key)' -c 'insert into w select generate_series(1,100)' -c 'create extension amcheck'
echo "before checkpoint: $(psql -h 10.77.6.2 -Atc 'select count(*), max(id) from w')"
mkdir -p $I; $R checkpoint --image-path=$I $U; echo "checkpoint rc=$?"
# the data directory moves on without the image: a plain Postgres writes to it and stops cleanly
$R run -detach -bundle /work/b/$U ${U}x > /work/logs/u-x.out 2>&1   # a second, cold instance on the same directory
until psql -h 10.77.6.2 -Atc 'select 1' >/dev/null 2>&1; do sleep 0.1; done
psql -h 10.77.6.2 -qc 'insert into w select generate_series(101,200)'; pgbench -h 10.77.6.2 -n -T 5 postgres >/dev/null 2>&1
echo "on disk after the change: $(psql -h 10.77.6.2 -Atc 'select count(*), max(id) from w')"
$R kill ${U}x INT; until $R state ${U}x | jq -e '.status=="stopped"' >/dev/null; do sleep 0.1; done; $R delete ${U}x
grep -E 'shut down|redo' /work/logs/u-x.out | tail -2
$R delete $U
$R create -bundle /work/b/$U $U > /work/logs/u.restore.out 2>&1 && $R restore -detach --image-path=$I -bundle /work/b/$U $U >> /work/logs/u.restore.out 2>&1; echo "restore rc=$?"
sleep 1
echo "after restore: count,max=$(psql -h 10.77.6.2 -Atc 'select count(*), max(id) from w' 2>&1)"
echo "new write: $(psql -h 10.77.6.2 -Atc 'insert into w select max(id)+1 from w returning id' 2>&1 | head -2)"
echo "pgbench: $(pgbench -h 10.77.6.2 -n -T 5 postgres 2>&1 | grep -E 'tps|failed|ERROR|FATAL|PANIC' | head -3)"
echo "checkpoint: $(psql -h 10.77.6.2 -Atc 'checkpoint' 2>&1)"
echo "amcheck: $(pg_amcheck -h 10.77.6.2 -U postgres -d postgres --heapallindexed 2>&1 | head -5)"
$R kill $U INT; sleep 3; $R delete $U 2>/dev/null
echo "cold restart on that directory:"
$R run -detach -bundle /work/b/$U ${U}y > /work/logs/u-y.out 2>&1
for i in $(seq 100); do psql -h 10.77.6.2 -Atc 'select 1' >/dev/null 2>&1 && break; sleep 0.1; done
grep -E 'redo|recover|PANIC|FATAL|ERROR|invalid|checksum|shut down' /work/logs/u-y.out | head -8
echo "after cold restart: $(psql -h 10.77.6.2 -Atc 'select count(*), max(id) from w' 2>&1)"
echo "amcheck: $(pg_amcheck -h 10.77.6.2 -U postgres -d postgres --heapallindexed 2>&1 | head -5)"
echo "invariant: $(psql -h 10.77.6.2 -Atc "select (select sum(abalance) from pgbench_accounts)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history)" 2>&1)"
$R kill ${U}y INT
