#!/usr/bin/env bash
# usage: [RAFTBASE=/shm] run.sh RUN MEMBERS SIZE member-args...   (MEMBERS = 1 or 3)
# Starts the members, waits for every summary, copies results here.
set -euo pipefail
cd "$(dirname "$0")/.."
source ../local.env
K() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
run=$1; members=$2; size=$3; shift 3
if [ "$members" = 1 ]; then peers=store-0.store:7000; else peers=store-0.store:7000,store-1.store:7000,store-2.store:7000; fi
for i in $(seq 0 $((members-1))); do
  K exec store-$i -- env RAFTBASE="${RAFTBASE:-/data/run}" BIN="${BIN:-/data/bin/storespike}" bash /data/bin/start-member.sh "$run" "$size" --id $((i+1)) --peers "$peers" "$@" &
done
wait
for i in $(seq 0 $((members-1))); do
  until K exec store-$i -- test -f /data/results/$run-m$((i+1))-summary.json 2>/dev/null; do
    if ! K exec store-$i -- pgrep -f "run $run" >/dev/null 2>&1; then echo "member $i exited without summary"; K exec store-$i -- tail -5 /data/log/$run.log; break; fi
    sleep 5
  done
done
sleep 2
mkdir -p results
for i in $(seq 0 $((members-1))); do
  K exec store-$i -- cat /data/results/$run-m$((i+1)).csv > results/$run-m$((i+1)).csv || true
  K exec store-$i -- cat /data/results/$run-m$((i+1))-summary.json > results/$run-m$((i+1))-summary.json || true
  K exec store-$i -- grep -E "leader now|deadline|apply failed|snapshot|panic|fatal" /data/log/$run.log > results/$run-m$((i+1)).log || true
done
python3 scripts/summarize.py results/$run-m*-summary.json
