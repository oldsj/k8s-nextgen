#!/usr/bin/env bash
# Reruns of B3 and B8 with the committed (uninstrumented) binary, /data/v/bin/storespike-c, author's 5k seed.
# usage: runb.sh RUN [KILL_AFTER_S] -- member-args...   (KILL_AFTER_S > 0: SIGKILL the leader then, as scripts/b8.sh)
set -uo pipefail
cd "$(dirname "$0")/.."
source ../../local.env
K() { kubectl --context "$SPIKE_KCTX" -n "$SPIKE_NS" "$@"; }
run=$1; after=$2; shift 3
peers=store-0.store:7000,store-1.store:7000,store-2.store:7000
for i in 0 1 2; do
  K exec store-$i -- bash -c "mkdir -p /data/v/run/$run /data/v/log && cp /data/seed/5k.db /data/v/run/$run/store.db && \
    setsid nohup /data/v/bin/storespike-c member --run $run --size 5k --db /data/v/run/$run/store.db --raft /data/v/run/$run/raft \
    --id $((i+1)) --peers $peers $* > /data/v/log/$run-m$((i+1)).log 2>&1 < /dev/null & echo started $i" &
done
wait
if [ "$after" -gt 0 ]; then
  sleep "$after"
  lead=$(K exec store-0 -- curl -s localhost:8080/status | python3 -c 'import json,sys;print(json.load(sys.stdin)["leader"])')
  echo "leader is member $lead; killing it at $(date +%T)"
  K exec "store-$((lead-1))" -- pkill -9 -f "storespike-c member"
  echo "killed member $lead" > "results/c-$run-killed.txt"
fi
for i in 0 1 2; do
  until K exec store-$i -- test -f /data/results/$run-m$((i+1))-summary.json 2>/dev/null; do
    if ! K exec store-$i -- pgrep -f "run $run" >/dev/null 2>&1; then echo "member $((i+1)) exited without summary"; break; fi
    sleep 5
  done
done
sleep 2
for i in 0 1 2; do m=$((i+1))
  K exec store-$i -- cat /data/results/$run-m$m.csv > results/c-$run-m$m.csv 2>/dev/null
  K exec store-$i -- cat /data/results/$run-m$m-summary.json > results/c-$run-m$m-summary.json 2>/dev/null
  K exec store-$i -- grep -E "leader now|deadline|apply failed|snapshot|panic|fatal" /data/v/log/$run-m$m.log > results/c-$run-m$m.log
  K exec store-$i -- rm -r /data/v/run/$run
  K exec store-$i -- sh -c "rm -f /data/results/$run-m$m*"
done
python3 scripts/summarize.py results/c-$run-m*-summary.json
echo done $run
