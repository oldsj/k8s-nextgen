#!/bin/bash
# Item 2: FC cache_type. Usage: v2cache.sh Unsafe|Writeback . Counts host fsync/fdatasync on the data file for 200
# single-row commits, then kill -9 the FC process right after 50 acked commits and cold boot to check they survived.
mode=$1; source /work/lib.sh; n=F
q() { psql -qAt -h 10.78.0.2 -c "$1" 2>&1; }
ins() { for i in $(seq $1); do echo "insert into t(v) values('$2') returning id;"; done | psql -qAt -h 10.78.0.2 -v ON_ERROR_STOP=1 2>&1 | tail -1; }
cp --sparse=always $I/data.gold $I/$n-data.ext4
t0=$(now); FCCACHE=$mode fc_start hA $n 1024 2; wait_q $t0 90 >/dev/null || { echo BOOT FAIL; exit 1; }
echo "guest write_cache: $(agent 'cat /sys/block/vdb/queue/write_cache')"
q "create table t(id serial primary key, v text)"; q checkpoint >/dev/null; agent sync >/dev/null; sleep 2  # sync: pg_hba.conf is appended unsynced at first boot
pid=$(cat /work/$n.pid); strace -f -tt -y -e trace=fsync,fdatasync,sync_file_range -o /work/v2-$mode.st -p $pid & sp=$!; sleep 1
echo "200 commits: last id $(ins 200 c)"; sleep 1; kill $sp; sleep 0.5
echo "host fsync-family calls total: $(grep -c -E 'fsync|fdatasync|sync_file_range' /work/v2-$mode.st); on data file: $(grep -E 'fsync|fdatasync|sync_file_range' /work/v2-$mode.st | grep -c F-data); on root: $(grep -E 'fsync|fdatasync' /work/v2-$mode.st | grep -c rootfs)"
echo "acked before kill: last id $(ins 50 beforekill)"
kill -9 $pid; sleep 0.5; echo "killed -9 FC"
t0=$(now); FCCACHE=$mode fc_start hA $n 1024 2; wait_q $t0 90 >/dev/null
echo "after restart: count=$(q 'select count(*) from t') max=$(q 'select max(id) from t') beforekill=$(q "select count(*) from t where v='beforekill'")"
pgstop; fc_stop $n
