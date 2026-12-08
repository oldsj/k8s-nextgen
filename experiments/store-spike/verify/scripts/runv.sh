#!/usr/bin/env bash
# Runs inside the OrbStack test machine (as root). Independent investigation of B1 latency.
# usage: runv.sh RUN MEMBERS LOC member-args...
#   LOC: disk (database and raft log on the machine's disk), rshm (raft log in /dev/shm, database on disk),
#        shm (both in /dev/shm)
# Results: /data/results/RUN-m*.csv, -summary.json, -trace.csv. Run data deleted afterwards.
set -uo pipefail
BIN=${BIN:-$(dirname "$0")/../bin/storespike-arm64}
run=$1; members=$2; loc=$3; shift 3
peers=$(seq -s, -f "127.0.0.1:%g" 7001 $((7000+members)))
mkdir -p /data/results /data/log
pids=()
for i in $(seq 1 $members); do
  dd=/data/run/$run-m$i; rd=/data/run/$run-m$i
  [ "$loc" = shm ] && dd=/dev/shm/sv/$run-m$i
  [ "$loc" != disk ] && rd=/dev/shm/sv/$run-m$i
  mkdir -p $dd $rd
  if [ "$loc" = shm ]; then cp /data/seed/${SEED:-5k}.db $dd/store.db; else cp --reflink=always /data/seed/${SEED:-5k}.db $dd/store.db; fi
  if [ -n "${WALBIND:-}" ]; then  # WAL file on another filesystem: bind-mount a file from WALBIND over DB-wal
    mkdir -p $WALBIND; : > $WALBIND/wal-$i; : > $dd/store.db-wal; mount --bind $WALBIND/wal-$i $dd/store.db-wal
  fi
  GOMAXPROCS=${GOMAXPROCS:-7} GOGC=${GOGC:-100} $BIN member --run $run --size 5k --db $dd/store.db --raft $rd/raft --id $i --peers $peers \
     --trace /data/results/$run-m$i-trace.csv "$@" > /data/log/$run-m$i.log 2>&1 &
  pids+=($!)
done
free -m | head -2
( sleep 45; free -m | sed -n 2p; ps -o rss=,comm= -C storespike-arm64 | head -3 ) &
wait "${pids[@]}"
for i in $(seq 1 $members); do [ -n "${WALBIND:-}" ] && umount /data/run/$run-m$i/store.db-wal /dev/shm/sv/$run-m$i/store.db-wal 2>/dev/null; rm -rf /data/run/$run-m$i /dev/shm/sv/$run-m$i; done
for i in $(seq 1 $members); do grep -E "leader now|apply failed|panic|fatal|warmed" /data/log/$run-m$i.log | head -5; done
ls /data/results/ | grep "^$run-" | head
