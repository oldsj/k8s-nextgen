#!/bin/bash
# Q3: the cost of nested virtualization. Settings as experiments/sandbox-postgres/PLAN.md: shared_buffers=512MB,
# max_connections=50, scale 30, 3 x pgbench -c 4 -j 2 -T 60 read-write and 3 x -S read-only, over TCP, client in the same box.
# q3.sh runc            : Postgres and pgbench in the pod, both pinned to host CPUs 2,3 (taskset), PGDATA on /work
# q3.sh guest ch|fc in|out [RUNS] : 2 vCPU / 2 GiB guest on a fresh copy of the scale-30 disk; pgbench inside the guest
#                          (through the agent, to 127.0.0.1) or outside (from the pod, over the tap)
# q3.sh touch           : memload -mode=touch (random 8-byte reads over 1 GiB, 10 s) x3 in the pod, in CH and in FC
source /work/lib.sh
R=${3:-3}; T=${T:-60}
summ() { awk '/^tps/{t=$3} /latency average/{l=$4} END{printf "tps=%.0f lat_ms=%.3f", t, l}'; }
agentlong() { echo "$1" | socat -t 200 -T 200 - TCP:10.78.0.2:7000; }
case $1 in
runc)
  P=/work/pg/runc; rm -rf $P; mkdir -p $P; chown postgres /work/pg $P
  su postgres -c "/usr/lib/postgresql/17/bin/initdb -D $P --auth=trust >/dev/null"
  # the server log goes to a file postgres can write (/work/out is root's; that made the first attempt fail silently)
  su postgres -c "taskset -c 2,3 /usr/lib/postgresql/17/bin/postgres -D $P -c listen_addresses=127.0.0.1 -p 5433 -c shared_buffers=512MB -c max_connections=50 -k /tmp > $P/../runc-pg.log 2>&1 &"
  export PGPORT=5433 PGHOST=127.0.0.1
  for i in $(seq 100); do pg_isready -q -h 127.0.0.1 -p 5433 && break; sleep 0.1; done
  pg_isready -h 127.0.0.1 -p 5433 || { echo "runc postgres did not start"; cat $P/../runc-pg.log; exit 1; }
  taskset -c 2,3 pgbench -i -q -s 30 2>&1 | tail -1
  echo "runc warmup(discarded) $(taskset -c 2,3 pgbench -n -S -c 4 -j 2 -T 20 2>&1 | summ)"
  for r in $(seq $R); do echo "runc rw $r $(taskset -c 2,3 pgbench -n -c 4 -j 2 -T $T 2>&1 | summ)"; done
  for r in $(seq $R); do echo "runc ro $r $(taskset -c 2,3 pgbench -n -S -c 4 -j 2 -T $T 2>&1 | summ)"; done
  su postgres -c "/usr/lib/postgresql/17/bin/pg_ctl -D $P stop -m fast" >/dev/null; rm -rf $P ;;
guest)
  hv=$2; where=$3; R=${4:-3}; n=$([ $hv = ch ] && echo A || echo F)
  cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4
  t0=$(now); if [ $hv = ch ]; then ch_start hA A 2048M 2; else fc_start hA F 2048 2; fi; wait_pg $t0 >/dev/null
  agent 'cat /sys/block/vdb/queue/write_cache' | sed "s/^/$hv vdb write_cache: /"
  # inside: the agent drops long-running output, so run pgbench detached into a file and poll for its summary
  pb() { if [ $where = in ]; then agent "rm -f /tmp/pgb.out; nohup su postgres -c '/usr/lib/postgresql/17/bin/pgbench -h 127.0.0.1 -n $*' > /tmp/pgb.out 2>&1 &" >/dev/null
           sleep $T; for i in $(seq 120); do agent "cat /tmp/pgb.out" > /tmp/pgb.host 2>/dev/null; grep -q '^tps' /tmp/pgb.host && break; sleep 1; done; cat /tmp/pgb.host
         else pgbench -h 10.78.0.2 -n "$@" 2>&1; fi; }
  echo "$hv-$where warmup(discarded) $(pb -S -c 4 -j 2 -T 20 | summ)"
  for r in $(seq $R); do echo "$hv-$where rw $r $(pb -c 4 -j 2 -T $T | summ)"; done
  [ "${RWONLY:-0}" = 1 ] || for r in $(seq $R); do echo "$hv-$where ro $r $(pb -S -c 4 -j 2 -T $T | summ)"; done
  pgstop; if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi ;;
touch)
  for r in 1 2 3; do echo "pod touch $r $(taskset -c 2 memload -mode=touch -mib=1024 -s=10)"; done
  for hv in ch fc; do n=$([ $hv = ch ] && echo A || echo F)
    cp --reflink=always $I/$n-root.gold $I/$n-root.ext4; cp --reflink=always $I/$n-data.gold $I/$n-data.ext4
    t0=$(now); if [ $hv = ch ]; then ch_start hA A 2048M 2; else fc_start hA F 2048 2; fi; wait_pg $t0 >/dev/null
    for r in 1 2 3; do agent "nohup /usr/local/bin/memload -mode=touch -mib=1024 -s=10 > /tmp/touch.out 2>&1 &" >/dev/null; sleep 11
      for i in $(seq 60); do agent "cat /tmp/touch.out" > /tmp/touch.host 2>/dev/null; grep -q reads /tmp/touch.host && break; sleep 1; done; echo "$hv touch $r $(cat /tmp/touch.host)"; done
    pgstop; if [ $hv = ch ]; then ch_stop A; else fc_stop F; fi; done ;;
esac
