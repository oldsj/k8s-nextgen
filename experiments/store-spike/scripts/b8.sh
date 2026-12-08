#!/usr/bin/env bash
# b8.sh RUN [KILL_AFTER_S]: three members at 2,000 decisions/s with the generator on member 1 (store-0,
# never the leader); after KILL_AFTER_S seconds, SIGKILL the leader's process. Run inside a lock hold.
cd "$(dirname "$0")/.."
run=$1; after=${2:-60}
./scripts/run.sh "$run" 3 "${SIZE:-5k}" --scenario b8 --gen 1 --rate "${RATE:-2000}" --dur 120s --subs "${SUBS:-5000}" --deadline 5m &
rp=$!
sleep "$after"
lead=$(./scripts/kx.sh exec store-0 -- curl -s localhost:8080/status | python3 -c 'import json,sys;print(json.load(sys.stdin)["leader"])')
echo "leader is member $lead (pod store-$((lead-1))); killing it at $(date +%T)"
./scripts/kx.sh exec "store-$((lead-1))" -- pkill -9 -f "storespike member"
echo "killed member $lead" > "results/$run-killed.txt"
wait $rp
