#!/bin/bash
# Q2: one CH live migration from hA to hB with pgbench running.
# Usage: q2mig.sh TAG MEM_MIB FILL_MIB DIRTY_MIB_S SHAPE(0|1) DOWNTIME_MS
# Load: pgbench -n -c 4 -j 2 -T 60 read-write; probe: one connection running "select 1" in a loop, logged per transaction.
# Migration starts at second 20. Prints a RESULT line and leaves logs in /work/mig/TAG.
source /work/lib.sh
tag=$1 mem=$2 fill=$3 dirty=$4 shape=$5 dt=${6:-300}
O=/work/mig/$tag; rm -rf $O; mkdir -p $O; echo 'select 1;' > /work/sel1.sql
pkill -f "^/work/[b]in/cloud-hypervisor"; sleep 0.5
cp --reflink=always $I/A-root.gold $I/A-root.ext4; cp --reflink=always $I/A-data.gold $I/A-data.ext4
ip netns exec hB tc qdisc del dev inhB root 2>/dev/null; tc qdisc del dev vhB root 2>/dev/null
t0=$(now); ch_start hA A ${mem}M 2 -v; wait_pg $t0 >/dev/null || { echo "RESULT,$tag,boot-failed"; exit 1; }
psql -h 10.78.0.2 -U postgres -Atc "select count(*) from pgbench_branches" >/dev/null 2>&1 || pgbench -i -q -s 30 -h 10.78.0.2 -U postgres >/dev/null 2>&1
[ $fill -gt 0 ] && { agent "nohup /usr/local/bin/memload -mode=fill -mib=$fill >/dev/null 2>&1 &"; sleep 4; }
[ $dirty -gt 0 ] && { agent "nohup /usr/local/bin/memload -mode=dirty -mib=512 -rate=$dirty >/dev/null 2>&1 &"; sleep 2; }
agent 'free -m' > $O/free.txt
echo "memcur_before $(memcur)" > $O/mem.txt
# shaping: egress of the outer veth toward hB, i.e. the path the migration stream takes into the destination
[ $shape = 1 ] && tc qdisc add dev vhB root tbf rate 1gbit burst 1mb latency 50ms
rm -f /tmp/B.sock /work/evB.log
ip netns exec hB $B/cloud-hypervisor --api-socket /tmp/B.sock --event-monitor path=/work/evB.log -v >/work/chB.out 2>&1 & echo $! >/work/B.pid
for i in $(seq 100); do [ -S /tmp/B.sock ] && break; sleep 0.02; done
$B/ch-remote --api-socket /tmp/B.sock receive-migration receiver_url=tcp:0.0.0.0:6000,serial_file=/work/serB.log > $O/recv.out 2>&1 &
sleep 0.5
pgbench -n -h 10.78.0.2 -U postgres -c 4 -j 2 -T 60 -P 1 > $O/load.out 2> $O/load.err &
LP=$!
pgbench -n -h 10.78.0.2 -U postgres -c 1 -j 1 -T 60 -f /work/sel1.sql -l --log-prefix=$O/plog > $O/probe.out 2>&1 &
PP=$!
sleep 20
ts=$(now); echo "send $ts" > $O/times.txt
$B/ch-remote --api-socket /tmp/A.sock send-migration destination_url=tcp:10.78.0.12:6000,downtime_ms=$dt,timeout_s=60,timeout_strategy=ignore > $O/send.out 2>&1 &
# total time: until the destination reports the VM running
fin=""; for i in $(seq 9000); do
  if grep -q '"migration-finished\|"vm","event":"resumed\|migration_finished' /work/evB.log 2>/dev/null; then fin=$(el $ts); break; fi
  if ! kill -0 $(cat /work/A.pid) 2>/dev/null && [ -z "$fin" ]; then fin=$(el $ts); echo srcexit >> $O/times.txt; break; fi
  sleep 0.01; done
echo "finished_after $fin" >> $O/times.txt
echo "memcur_peak $(cat $PODCG/memory.peak 2>/dev/null)" >> $O/mem.txt
wait $LP $PP
cp /work/evA.log /work/evB.log /work/chA.out /work/chB.out $O/ 2>/dev/null
iters=$(grep -c 'migration-memory-iteration' $O/evA.log)
pc=$(grep -o 'Precopy complete.*' $O/chA.out | sed 's/ /;/g'); chdt=$(grep -o 'after [0-9.]*s with a downtime of [0-9]*ms' $O/chA.out | sed 's/ /_/g')
gap=$(cat $O/plog.* 2>/dev/null | awk '{printf "%.3f\n", ($5-1700000000)*1000+$6/1000}' | sort -n | awk 'NR>1{g=$1-p; if(g>m)m=g} {p=$1} END{printf "%.0f", m}')
tps=$(grep -E '^tps' $O/load.out | head -1 | awk '{print $3}')
dip=$(grep -E '^progress' $O/load.err | awk '{print $4}' | sort -n | head -1)
aborted=$(grep -Ei 'abort|error|fatal|terminat' $O/load.out $O/load.err $O/probe.out | wc -l)
inv=$(psql -h 10.78.0.2 -U postgres -Atc "select (select sum(abalance) from pgbench_accounts)=(select sum(bbalance) from pgbench_branches) and (select sum(bbalance) from pgbench_branches)=(select sum(tbalance) from pgbench_tellers) and (select sum(tbalance) from pgbench_tellers)=(select coalesce(sum(delta),0) from pgbench_history)")
amc=$(pg_amcheck -a --install-missing -h 10.78.0.2 -U postgres >$O/amcheck.out 2>&1 && echo clean || echo "FAIL")
echo "RESULT,$tag,mem=$mem,fill=$fill,dirty=$dirty,shape=$shape,dt=$dt,total_s=$fin,iters=$iters,probe_gap_ms=$gap,load_tps=$tps,min_1s_tps=$dip,errlines=$aborted,invariants=$inv,amcheck=$amc,ch=$chdt,$pc"
tc qdisc del dev vhB root 2>/dev/null; rm -f $O/plog.*
# clean shutdown on the destination
agent 'pkill memload; su postgres -c "/usr/lib/postgresql/17/bin/pg_ctl -D /pg/data stop -m fast" >/dev/null; sync; umount /pg' >/dev/null 2>&1
timeout 5 $B/ch-remote --api-socket /tmp/B.sock shutdown-vmm >/dev/null 2>&1; pkill -9 -f "^/work/[b]in/(cloud-hypervisor|ch-remote)"; sleep 0.5
