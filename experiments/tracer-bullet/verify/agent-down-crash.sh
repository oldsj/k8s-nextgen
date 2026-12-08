#!/usr/bin/env bash
# A container that dies 1.5 s after it is reported running, while the agent is down:
# does the outcome converge on the one stale "running" report?
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap 'real_stop >/dev/null 2>&1; cleanup_all' EXIT
build >/dev/null || exit 1
T=$(mktemp -d)
fresh; start_server; real_agent start; sleep 1
"$TB" apply -f "$TBDIR/examples/hello.json" --request-id warm | tail -1   # warm the image
cat > $T/e.json <<'J'
{"changes":[{"op":"put","kind":"workload","name":"dies","fields":{"image":"docker.io/library/busybox:1.37",
 "command":["sh","-c","echo up; sleep 2.5; echo dying; exit 9"]}}]}
J
"$TB" apply -f $T/e.json --request-id ad-1 --no-wait
for i in $(seq 30); do sleep 0.1; grep -q 'dies.*running\|/g1=running' "$RUN/server.log" && break; done
until "$TB" view workload dies | grep -q 'observed   running'; do sleep 0.1; done
echo "running reported at $(date +%T.%N | cut -c1-12); killing the agent"; real_agent kill >/dev/null
sleep 4; echo "-- 4 s later, agent still down:"
outcome cs_3 | python3 -c 'import json,sys; d=json.load(sys.stdin); t=d["targets"][0]; print("  outcome:", t["state"], t.get("detail"))'
invm 'cat /var/lib/tbv/state/*.exit 2>/dev/null | sed "s/^/  exit file on the node: /"'
"$TB" view workload dies | grep observed
real_agent start >/dev/null; sleep 3; echo "-- agent back:"
"$TB" view workload dies | sed -n 4,12p
