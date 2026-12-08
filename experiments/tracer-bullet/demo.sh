#!/usr/bin/env bash
# Tracer bullet: declare a workload, plan, apply, wait for the outcome, view it.
#   ./demo.sh          real node: the agent runs gVisor in the OrbStack machine nextgen-node
#   ./demo.sh --fake   fake node on the laptop (no machine needed)
# Every run starts from a fresh run/ directory and a clean node.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE"
MODE=real
[ "${1:-}" = "--fake" ] && MODE=fake
MACHINE=${TB_MACHINE:-nextgen-node}
PORT=7480
TB="$HERE/bin/tb"

die() { echo "demo: $*" >&2; exit 1; }

if [ "$MODE" = real ]; then
  command -v orb >/dev/null || die "OrbStack's 'orb' command is not installed; run './demo.sh --fake' for the fake node"
  state=$(orb list 2>/dev/null | awk -v m="$MACHINE" '$1==m {print $2}')
  [ -n "$state" ] || die "the OrbStack machine '$MACHINE' does not exist; create it with vm/setup.sh"
  [ "$state" = running ] || die "the OrbStack machine '$MACHINE' is $state, not running; start it with 'orb start $MACHINE'"
  orb -m "$MACHINE" -u root bash -c 'command -v runsc skopeo umoci >/dev/null' \
    || die "runsc, skopeo or umoci is missing in '$MACHINE'; run vm/setup.sh"
fi

# Leftovers from an earlier run.
pkill -f "$TB server" 2>/dev/null
pkill -f "$TB fakenode" 2>/dev/null
sleep 0.2
if lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1; then
  die "something else is listening on 127.0.0.1:$PORT; stop it first"
fi

echo "== build"
go build -o bin/tb ./cmd/tb || die "build failed"
if [ "$MODE" = real ]; then
  CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-linux-arm64 ./cmd/tb || die "linux build failed"
fi

rm -rf run && mkdir -p run
SERVER_PID=""; NODE_PID=""
cleanup() {
  [ -n "$NODE_PID" ] && kill "$NODE_PID" 2>/dev/null
  [ "$MODE" = real ] && vm/run-agent.sh stop >/dev/null 2>&1
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  wait 2>/dev/null
}
trap cleanup EXIT

"$TB" server --dir run --listen 127.0.0.1:$PORT > run/server.log 2>&1 &
SERVER_PID=$!
for i in $(seq 50); do
  curl -sf -o /dev/null -X POST -d '{"changes":[]}' http://127.0.0.1:$PORT/v1/plan && break
  sleep 0.1
done
curl -sf -o /dev/null -X POST -d '{"changes":[]}' http://127.0.0.1:$PORT/v1/plan || die "server did not start; see run/server.log"

if [ "$MODE" = fake ]; then
  echo "== node: fake node on the laptop"
  "$TB" fakenode --node fake-node --script crash=exit:1,badimage=fail,hello-job=exit:0 > run/node.log 2>&1 &
  NODE_PID=$!
else
  echo "== node: agent in $MACHINE (gVisor)"
  vm/run-agent.sh stop >/dev/null 2>&1
  vm/run-agent.sh start "$HERE/bin/tb-linux-arm64" "http://host.orb.internal:$PORT" || die "agent did not start; see 'vm/run-agent.sh log'"
fi

step() { echo; echo "== $*"; }
run() { "$TB" "$@"; }

step "plan: tb plan -f examples/hello.json"
run plan -f examples/hello.json

step "plan a broken changeset: tb plan -f examples/missing-image.json"
run plan -f examples/missing-image.json

step "apply it anyway: rejected, nothing committed"
run apply -f examples/missing-image.json --request-id demo-0

step "apply: tb apply -f examples/hello.json --request-id demo-1"
T0=$(date +%s)
run apply -f examples/hello.json --request-id demo-1 || die "hello did not converge; see run/server.log"
echo "  (apply to converged: $(( $(date +%s) - T0 )) s wall clock)"

step "retry with the same request ID"
run apply -f examples/hello.json --request-id demo-1

step "view: tb view workload hello"
run view workload hello

step "a workload that crashes: tb apply -f examples/crash.json --request-id demo-2"
run apply -f examples/crash.json --request-id demo-2
rc=$?
[ $rc -eq 3 ] || die "expected the crash outcome to be failed (exit 3), got exit $rc"

step "explain: tb explain workload crash"
run explain workload crash

step "an image that does not exist: tb apply -f examples/badimage.json --request-id demo-3"
run apply -f examples/badimage.json --request-id demo-3
rc=$?
[ $rc -eq 3 ] || die "expected the badimage outcome to be failed (exit 3), got exit $rc"

step "a job: hello-world with lifecycle job converges when it exits 0"
run apply -f examples/job.json --request-id demo-4 || die "the job did not converge"
run view workload hello-job

echo
echo "== done ($MODE node). Logs: run/server.log$([ "$MODE" = fake ] && echo ', run/node.log' || echo ", and 'vm/run-agent.sh log' for the agent")"
