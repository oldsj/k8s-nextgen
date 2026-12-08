#!/usr/bin/env bash
# Cluster run of the instrumented copy (independent investigation). Take the benchmark lock first (lockc.sh).
# usage: [DBLOC=disk|shm] runc.sh RUN MEMBERS member-args...
#   raft log always on /data (the real virtual disk, real fsync); database on /data or the pod's memory-backed /shm.
set -uo pipefail
cd "$(dirname "$0")/.."
source ../../local.env
K() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
run=$1; members=$2; shift 2
DBLOC=${DBLOC:-disk}
if [ "$members" = 1 ]; then peers=store-0.store:7000; else peers=store-0.store:7000,store-1.store:7000,store-2.store:7000; fi
for i in $(seq 0 $((members-1))); do
  dd=/data/v/run/$run; [ "$DBLOC" = shm ] && dd=/shm/v/$run
  K exec store-$i -- bash -c "mkdir -p $dd /data/v/run/$run /data/v/results /data/v/log && cp /data/v/seed/5knf.db $dd/store.db && \
    STORE_RESULTS=/data/v/results setsid nohup /data/v/bin/storespike member --run $run --size 5k --db $dd/store.db \
    --raft /data/v/run/$run/raft --id $((i+1)) --peers $peers --trace /data/v/results/$run-m$((i+1))-trace.csv $* \
    > /data/v/log/$run-m$((i+1)).log 2>&1 < /dev/null & echo started $i" &
done
wait
for i in $(seq 0 $((members-1))); do
  until K exec store-$i -- test -f /data/v/results/$run-m$((i+1))-summary.json 2>/dev/null; do
    if ! K exec store-$i -- pgrep -f "run $run" >/dev/null 2>&1; then echo "member $i exited without summary"; K exec store-$i -- tail -5 /data/v/log/$run-m$((i+1)).log; break; fi
    sleep 5
  done
done
sleep 3
mkdir -p results
for i in $(seq 0 $((members-1))); do
  m=$((i+1))
  for f in $run-m$m.csv $run-m$m-summary.json $run-m$m-trace.csv; do K exec store-$i -- cat /data/v/results/$f > results/c-$f 2>/dev/null; done
  K exec store-$i -- grep -E "leader now|WAL in|apply failed|fatal|panic" /data/v/log/$run-m$m.log > results/c-$run-m$m.log
  K exec store-$i -- rm -r /data/v/run/$run /shm/v 2>/dev/null
done
echo done $run
