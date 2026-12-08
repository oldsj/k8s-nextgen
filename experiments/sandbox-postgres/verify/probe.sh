#!/bin/bash
# probe.sh : what each pod's Postgres and pgbench actually run with (CPU, cgroup, kernel, settings, data size)
echo "== $(hostname) kernel $(uname -r) nproc=$(nproc)"; cat /proc/cmdline
grep -m1 'model name' /proc/cpuinfo; grep -c ^processor /proc/cpuinfo
for f in /sys/devices/system/cpu/vulnerabilities/*; do echo "$(basename $f): $(cat $f)"; done 2>/dev/null | head -20
echo "cgroup self: $(cat /proc/self/cgroup)"
cg=/sys/fs/cgroup; echo "cpu.max $(cat $cg/cpu.max 2>/dev/null)"; cat $cg/cpu.stat 2>/dev/null
grep -E 'HugePages_Total|Hugepagesize|MemTotal' /proc/meminfo
cat /sys/kernel/mm/transparent_hugepage/enabled
pp=$(pgrep -o -x postgres); for p in $(pgrep -x postgres | head -3); do echo "pg pid $p cgroup $(cat /proc/$p/cgroup) cmd $(tr '\0' ' ' </proc/$p/cmdline)"; done
for port in 5432 5433; do for h in 127.0.0.1 10.77.10.2; do export PGCONNECT_TIMEOUT=2;
 psql -h $h -p $port -U postgres -Atc "select '$h:$port', current_setting('shared_buffers'),current_setting('fsync'),current_setting('synchronous_commit'),current_setting('huge_pages'),current_setting('wal_sync_method'),current_setting('max_wal_size'),(select count(*) from pgbench_branches),pg_size_pretty(pg_database_size('postgres')), current_setting('data_directory')" 2>/dev/null; done; done
mount | grep -E 'postgresql|/work|scratch' | head
