#!/usr/bin/env bash
# Real-node checks (gVisor in the OrbStack machine), run one at a time:
# a diagnosis from a crash the demo does not use; agent restart while a container runs
# and while one exits; update to generation 2; delete and recreate under the same name.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap 'real_stop >/dev/null 2>&1; cleanup_all' EXIT
build >/dev/null || exit 1
T=$(mktemp -d)
fresh; start_server; real_agent start; sleep 1
echo "== 1. a crash unlike the example: prints two custom lines, sleeps 2 s, exits 7"
cat > $T/c.json <<'J'
{"changes":[{"op":"put","kind":"workload","name":"oddcrash","fields":{"image":"docker.io/library/busybox:1.37",
 "command":["sh","-c","echo pid=$$ host=$(hostname) kernel=$(uname -r); echo zebra-42 >&2; sleep 2; exit 7"]}}]}
J
"$TB" apply -f $T/c.json --request-id rn-1
echo "== 2. hello, then restart the agent while it runs"
"$TB" apply -f "$TBDIR/examples/hello.json" --request-id rn-2 | tail -1
invm 'runsc --root /run/tbv-runsc list -quiet'; P1=$(invm 'runsc --root /run/tbv-runsc list | awk "/hello|tb-/ {print \$2}" | head -1')
real_agent kill; sleep 1; real_agent start; sleep 3
echo "-- after agent restart: containers"; invm 'runsc --root /run/tbv-runsc list'
"$TB" view workload hello | sed -n 4,7p
grep -c 'registered' "$RUN/server.log" | sed 's/^/registrations: /'
echo "== 3. a container that exits while the agent is down"
cat > $T/e.json <<'J'
{"changes":[{"op":"put","kind":"workload","name":"shortlived","fields":{"image":"docker.io/library/busybox:1.37",
 "command":["sh","-c","echo up; sleep 5; echo bye; exit 4"]}}]}
J
"$TB" apply -f $T/e.json --request-id rn-3 --no-wait; sleep 2.5
real_agent kill; echo "agent down; waiting 5 s"; sleep 5; real_agent start; sleep 3
outcome cs_4 10 | python3 -c 'import json,sys; d=json.load(sys.stdin); t=d["targets"][0]; print(" ", t["state"], (t.get("diagnosis") or {}).get("code"), (t.get("diagnosis") or {}).get("facts"))'
echo "== 4. update hello to revision 2 (new generation)"
"$TB" apply -f "$TBDIR/examples/hello-v2.json" --request-id rn-4 | tail -1
invm 'runsc --root /run/tbv-runsc list'
"$TB" view workload hello | sed -n 3,9p
echo "== 5. delete hello and put it again under the same name"
"$TB" delete workload hello --request-id rn-5
"$TB" apply -f "$TBDIR/examples/hello.json" --request-id rn-6 | tail -1
"$TB" view workload hello | sed -n 1,6p
"$TB" explain workload hello
invm 'runsc --root /run/tbv-runsc list'
echo "== 6. kill -9 the server while hello2 is converging, restart"
sed 's/"hello"/"hello2"/' "$TBDIR/examples/hello.json" > $T/h2.json
"$TB" apply -f $T/h2.json --request-id rn-7 --no-wait; sleep 1.5; kill9_server; sleep 1; start_server
"$TB" apply -f $T/h2.json --request-id rn-7
CS=$(q "select id from changesets where request_id='rn-7'"); outcome $CS 15 | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ", [(t["name"], t["state"], t.get("detail")) for t in d["targets"]])'
invm 'runsc --root /run/tbv-runsc list -quiet | wc -l' | sed 's/^/containers: /'
