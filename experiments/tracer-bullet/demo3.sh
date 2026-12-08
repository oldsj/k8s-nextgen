#!/usr/bin/env bash
# Round 3 of the tracer bullet: the design's demonstration step 4, all five
# diagnoses, then fixes and diagnoses clearing.
#   ./demo3.sh          real node: the agent runs gVisor in the OrbStack machine nextgen-node
#   ./demo3.sh --fake   fake node on the laptop
# Port 7482, state in run3/. Restarts use the default backoff (5 s, doubling).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE"
MODE=real
[ "${1:-}" = "--fake" ] && MODE=fake
MACHINE=${TB_MACHINE:-nextgen-node}
PORT=7482
export TB_SERVER=http://127.0.0.1:$PORT
TB="$HERE/bin/tb"
E=examples/round3

die() { echo "demo3: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }
note() { echo "   ($*)"; }

if [ "$MODE" = real ]; then
  command -v orb >/dev/null || die "OrbStack's 'orb' command is not installed; run './demo3.sh --fake'"
  state=$(orb list 2>/dev/null | awk -v m="$MACHINE" '$1==m {print $2}')
  [ "$state" = running ] || die "the OrbStack machine '$MACHINE' is '${state:-missing}', not running"
fi
pkill -f "$TB server --dir run3" 2>/dev/null
pkill -f "$TB fakenode --server $TB_SERVER" 2>/dev/null
sleep 0.2
lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 && die "something else is listening on 127.0.0.1:$PORT"

echo "== build"
go build -o bin/tb ./cmd/tb || die "build failed"
[ "$MODE" = real ] && { CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-linux-arm64 ./cmd/tb || die "linux build failed"; }

rm -rf run3 && mkdir -p run3
SERVER_PID=""; NODE_PID=""
cleanup() {
  [ -n "$NODE_PID" ] && kill "$NODE_PID" 2>/dev/null
  [ "$MODE" = real ] && vm/run-agent.sh stop >/dev/null 2>&1
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  wait 2>/dev/null
}
trap cleanup EXIT
"$TB" server --dir run3 --listen 127.0.0.1:$PORT > run3/server.log 2>&1 &
SERVER_PID=$!
for i in $(seq 50); do curl -sf -o /dev/null -X POST -d '{"changes":[]}' $TB_SERVER/v1/plan && break; sleep 0.1; done
if [ "$MODE" = fake ]; then
  "$TB" fakenode --server $TB_SERVER --node fake-node \
    --script badimage=fail,crash=exit:1,listener=listen:9090,hog=oom:200,api=needenv:DB_HOST,web=waitfor:api > run3/node.log 2>&1 &
  NODE_PID=$!
else
  vm/run-agent.sh stop >/dev/null 2>&1
  vm/run-agent.sh start "$HERE/bin/tb-linux-arm64" "http://host.orb.internal:$PORT" || die "agent did not start"
fi
T0=$(date +%s)
apply() { local f=$1 id=$2; "$TB" apply -f "$f" --request-id "$id"; echo "   (exit $?: 0 converged, 3 failed)"; }
wait_ready() { # wait until a workload's view says ready, up to $2 s
  for i in $(seq $(( $2 * 2 ))); do "$TB" view workload "$1" | grep -q '^  now        ready' && return 0; sleep 0.5; done; return 1; }

step "1/5 an image that does not exist (R0101)"
apply examples/badimage.json d1
step "2/5 a process that exits on start (R0102)"
apply examples/crash.json d2

step "3/5 a declared port the process never listens on (R0105): listener declares 8080, serves 9090"
apply $E/listener.json d3

step "4/5 running out of memory (R0106): hog allocates 200 MiB under memory_mib 64"
apply $E/hog.json d4

step "5/5 a dependency that is not ready (R0107): web calls api; api exits on start (no DB_HOST)"
"$TB" plan -f $E/deps.json | grep -E '^\s+(\+|references|warning)'
apply $E/deps.json d5
step "view web: its diagnosis follows the reference to api's"
"$TB" view workload web | sed -n '/^  now/,$p'
step "explain web"
"$TB" explain workload web | tail -12

step "the plan for a new change to web now warns that api is not ready"
"$TB" plan -f <(python3 -c "import json; d=json.load(open('$E/deps.json')); d['changes']=d['changes'][1:]; d['changes'][0]['fields']['ready_within_s']=9; print(json.dumps(d))") | grep -E 'warning|~'

step "restarts: crash has been restarted with backoff since step 2"
"$TB" view workload crash | grep -E 'decision   instance|^  now|times in a row|next retry|restarted'

step "FIX api: give it DB_HOST. api converges; web becomes ready by itself, with no change to web"
apply $E/api-fixed.json f1
if wait_ready web 30; then echo "   web is ready"; else echo "   web did NOT become ready within 30 s"; fi
"$TB" view workload web | grep -E 'decision   (placement|instance)|^  now|diagnosis'
"$TB" view workload api | grep -E '^  now|diagnosis'

step "FIX listener: declare the port it really listens on"
apply $E/listener-fixed.json f2
"$TB" view workload listener | grep -E '^  now|diagnosis'

step "FIX hog: memory_mib 512"
apply $E/hog-fixed.json f3
"$TB" view workload hog | grep -E 'observed   address|^  now|diagnosis'

step "every diagnosis, when it opened and when it ended (a query over the diagnosis decisions)"
"$TB" query "SELECT w.name, d.code, d.generation, d.workload_revision, substr(d.started_at, 12, 8) AS opened, substr(d.ended_at, 12, 8) AS ended, d.end_reason FROM diagnosis d JOIN workload w ON w.id = d.belongs_to ORDER BY d.log_index"

echo
echo "== done ($MODE node) in $(( $(date +%s) - T0 )) s. Logs: run3/server.log$([ "$MODE" = fake ] && echo ', run3/node.log' || echo ", and 'vm/run-agent.sh log' for the agent")"
