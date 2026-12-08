#!/bin/bash
# Q4: vertical resize with Postgres running. Untimed functional test (seconds-to-visible are wall-clock polls at 50 ms).
source /work/lib.sh
bg() { pgbench -n -S -h 10.78.0.2 -c 8 -j 4 -T $1 > /work/q4pgb.$2 2>&1 & BGP=$!; }
poll() { local t0=$1 cmd=$2 want=$3 v; for i in $(seq 600); do v=$(agent "$cmd" 2>/dev/null); [ "$v" = "$want" ] && { el $t0; return; }; sleep 0.05; done; echo "never($v)"; }
memt() { agent "awk '/MemTotal/{print int(\$2/1024)}' /proc/meminfo"; }
echo "== CH"
rm -f $I/A-root.ext4 $I/A-data.ext4; cp --reflink=always $I/A-root.gold $I/A-root.ext4; cp --reflink=always $I/A-data.gold $I/A-data.ext4
t0=$(now); ch_start hA A "1G,hotplug_method=virtio-mem,hotplug_size=2G" "2,max=4"; wait_pg $t0 >/dev/null
echo "boot: cpus $(agent 'cat /sys/devices/system/cpu/online') MemTotal $(memt) MiB"
bg 25 ch1; sleep 3
t0=$(now); $B/ch-remote --api-socket /tmp/A.sock resize --cpus 4; echo "rc=$?"
echo "cpu 2->4 present: $(poll $t0 'ls -d /sys/devices/system/cpu/cpu[0-9]* | wc -l' 4) s; online by itself after 3 s: $(sleep 3; agent 'cat /sys/devices/system/cpu/online')"
t0=$(now); agent 'echo 1 > /sys/devices/system/cpu/cpu2/online; echo 1 > /sys/devices/system/cpu/cpu3/online'; echo "online by hand: $(poll $t0 'cat /sys/devices/system/cpu/online' 0-3) s (after the add)"
psql -h 10.78.0.2 -Atc "select count(*) from pg_stat_activity" >/dev/null; agent 'nproc'
t0=$(now); $B/ch-remote --api-socket /tmp/A.sock resize --memory 3G; echo "rc=$?"
echo "mem 1G->3G visible: $(poll $t0 "awk '/MemTotal/{print (\$2>2900000)}' /proc/meminfo" 1) s, MemTotal $(memt) MiB"
wait $BGP; echo "pgbench during adds: $(grep -E '^tps|abort|error' /work/q4pgb.ch1 | head -3 | tr '\n' ' ')"
agent 'nohup memload -mode=fill -mib=2200 >/dev/null 2>&1 &'; sleep 4; echo "after 2.2 GiB fill: $(agent 'free -m | grep Mem')"; agent 'pkill memload'; sleep 1
psql -h 10.78.0.2 -Atc "show shared_buffers"; 
bg 25 ch2; sleep 3
t0=$(now); $B/ch-remote --api-socket /tmp/A.sock resize --cpus 2; echo "rc=$?"
echo "cpu 4->2: $(poll $t0 'cat /sys/devices/system/cpu/online' 0-1) s"
t0=$(now); $B/ch-remote --api-socket /tmp/A.sock resize --memory 1G; echo "rc=$?"
echo "mem 3G->1G: $(poll $t0 "awk '/MemTotal/{print (\$2<1100000)}' /proc/meminfo" 1) s, MemTotal $(memt) MiB"
wait $BGP; echo "pgbench during removes: $(grep -E '^tps|abort|error' /work/q4pgb.ch2 | head -3 | tr '\n' ' ')"
$B/ch-remote --api-socket /tmp/A.sock info | jq -c '{cpus:.config.cpus.boot_vcpus, mem:.config.memory, state}'
agent 'dmesg | grep -iE "virtio_mem|cpu[0-9]|hotplug|offline" | tail -12'
pgstop; ch_stop A
echo "== FC"
rm -f $I/F-root.ext4 $I/F-data.ext4; mv $I/A-root.ext4 $I/F-root.ext4; mv $I/A-data.ext4 $I/F-data.ext4   # verifier: reuse the CH disks (5 GiB volume)
t0=$(now); fc_start hA F 1024 2 ',"memory-hotplug":{"total_size_mib":2048}'; wait_pg $t0 >/dev/null || { echo FC-boot-failed; tail -5 /work/serF.log; }
fcapi F GET /hotplug/memory; echo; echo "MemTotal $(memt) MiB"
bg 25 fc1; sleep 3
t0=$(now); fcapi F PATCH /hotplug/memory '{"requested_size_mib":2048}'
for i in $(seq 600); do s=$(fcapi F GET /hotplug/memory); [ "$(echo $s | jq .plugged_size_mib)" = 2048 ] && break; sleep 0.05; done
echo "fc mem +2048 plugged: $(el $t0) s; $s; MemTotal $(memt) MiB"
wait $BGP; echo "pgbench during add: $(grep -E '^tps|abort|error' /work/q4pgb.fc1 | head -3 | tr '\n' ' ')"
bg 25 fc2; sleep 3
t0=$(now); fcapi F PATCH /hotplug/memory '{"requested_size_mib":0}'
for i in $(seq 600); do s=$(fcapi F GET /hotplug/memory); [ "$(echo $s | jq .plugged_size_mib)" = 0 ] && break; sleep 0.05; done
echo "fc mem -2048 unplugged: $(el $t0) s; $s; MemTotal $(memt) MiB"
wait $BGP; echo "pgbench during remove: $(grep -E '^tps|abort|error' /work/q4pgb.fc2 | head -3 | tr '\n' ' ')"
echo "fc vcpu change while running:"; fcapi F PUT /machine-config '{"vcpu_count":4,"mem_size_mib":1024}'; echo
fcapi F PATCH /machine-config '{"vcpu_count":4}'; echo
pgstop; fc_stop F
