#!/bin/bash
# vinflight.sh : a statement running when the checkpoint is taken. After restore its client is gone, but does the backend still commit?
source /work/_v/vlib.sh; H=$(ip_of 21)
for k in 1 2; do
psql -h $H -qc 'drop table if exists big' -c 'create table big(g int, pad text)' -c checkpoint
( psql -h $H -c "insert into big select g, repeat('x',200) from generate_series(1,1500000) g" > /work/logs/inf.out 2>&1 ) & BP=$!
sleep 1.5; I=/work/vimg/inf; rm -rf $I; mkdir -p $I; $R checkpoint --image-path=$I c1; wait $BP
restore c1 /work/vb/c1 $I >/dev/null; waitup $H
echo "run $k client saw: $(head -1 /work/logs/inf.out)"
echo "  right after restore: rows=$(psql -h $H -Atc 'select count(*) from big') active: $(psql -h $H -Atc "select state||' '||left(query,30)||' wait='||coalesce(wait_event,'-') from pg_stat_activity where query like 'insert into big%' and pid<>pg_backend_pid()")"
sleep 8
echo "  8 s later: rows=$(psql -h $H -Atc 'select count(*) from big') active: $(psql -h $H -Atc "select count(*) from pg_stat_activity where query like 'insert into big%' and pid<>pg_backend_pid()")"
done
grep -E 'could not send|connection to client lost|Broken pipe' /work/logs/v-c1.out | tail -3 | sed 's/.*UTC //'
rm -rf /work/vimg/inf
