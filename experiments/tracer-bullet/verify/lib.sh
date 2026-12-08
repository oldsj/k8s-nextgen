# Shared helpers for the independent verification of the tracer bullet.
# Works on the verifier's copy in experiments/.verify/tracer-bullet (port 7490,
# node state in /var/lib/tbv and runsc root /run/tbv-runsc, apart from the original's).
TBDIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/../tracer-bullet" && pwd)
TB="$TBDIR/bin/tb"
PORT=${TB_PORT:-7490}
export TB_SERVER=http://127.0.0.1:$PORT
RUN=${RUN:-$TBDIR/run-verify}
SERVER_PID=""; NODE_PID=""
build() { (cd "$TBDIR" && go build -o bin/tb ./cmd/tb && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-linux-arm64 ./cmd/tb); }
fresh() { rm -rf "$RUN"; mkdir -p "$RUN"; }
start_server() { # env TB_CRASH may be set by the caller
  "$TB" server --dir "$RUN" --listen 127.0.0.1:$PORT >> "$RUN/server.log" 2>&1 &
  SERVER_PID=$!
  for i in $(seq 80); do curl -sf -o /dev/null -X POST -d '{"changes":[]}' $TB_SERVER/v1/plan && return 0; kill -0 $SERVER_PID 2>/dev/null || return 1; sleep 0.1; done
  return 1
}
kill9_server() { kill -9 $SERVER_PID 2>/dev/null; wait $SERVER_PID 2>/dev/null; SERVER_PID=""; }
start_fake() { "$TB" fakenode --server $TB_SERVER --node "${1:-fake-node}" --script "${2:-}" >> "$RUN/node-${1:-fake-node}.log" 2>&1 & NODE_PID=$!; }
real_agent() { (cd "$TBDIR" && vm/run-agent.sh "$@" "$TBDIR/bin/tb-linux-arm64" "http://host.orb.internal:$PORT"); }
real_stop() { (cd "$TBDIR" && vm/run-agent.sh stop); }
invm() { orb -m nextgen-node -u root bash -c "$1"; }
q() { sqlite3 "$RUN/state.db" "$1"; }
qr() { sqlite3 "$RUN/raft.db" "$1"; }
apply_raw() { # request_id file [actor] -> prints status and body
  curl -s -w ' HTTP%{http_code}\n' -X POST -H "X-Actor: ${3:-owner}" -H 'X-Tenant: root/demo' \
    -d "{\"request_id\":\"$1\",\"changeset\":$(cat "$2")}" $TB_SERVER/v1/apply
}
outcome() { curl -s "$TB_SERVER/v1/changesets/$1/outcome?wait_s=${2:-0}"; }
cleanup_all() { [ -n "$NODE_PID" ] && kill $NODE_PID 2>/dev/null; [ -n "$SERVER_PID" ] && kill $SERVER_PID 2>/dev/null; wait 2>/dev/null; }
