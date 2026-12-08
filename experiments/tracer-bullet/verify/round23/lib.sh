# Shared helpers (kept copy: binaries, state and output stay in experiments/.verify)
# Make the copies first:
#   git archive HEAD experiments/tracer-bullet | tar -x -C experiments/.verify/tracer-bullet-r23 --strip-components=2
#   the same into experiments/.verify/tracer-bullet-r23-hook, then: patch -p0 -d experiments/.verify < hook.patch, and build bin/tb and bin/tb-linux-arm64 there.
# Shared helpers for the independent verification of tracer-bullet rounds 2 and 3.
# Binary: the fault-injection copy in experiments/.verify/tracer-bullet-r23-hook
# (TB_CRASH=before-commit|after-commit|before-reply|mid-apply). Port 7493 by default.
V=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.verify" && pwd)   # the copies live in experiments/.verify
TBDIR=${TBDIR:-$V/tracer-bullet-r23-hook}
TB="$TBDIR/bin/tb"
PORT=${TB_PORT:-7493}
export TB_SERVER=http://127.0.0.1:$PORT
RUN=${RUN:-$V/tracer-bullet-r23-checks/run-$PORT}
SERVER_PID=""; NODE_PID=""
SERVER_FLAGS=${SERVER_FLAGS:-}
fresh() { rm -rf "$RUN"; mkdir -p "$RUN"; }
start_server() {
  "$TB" server --dir "$RUN" --listen 127.0.0.1:$PORT $SERVER_FLAGS >> "$RUN/server.log" 2>&1 &
  SERVER_PID=$!
  for i in $(seq 80); do curl -sf -o /dev/null -X POST -d '{"changes":[]}' $TB_SERVER/v1/plan && return 0; kill -0 $SERVER_PID 2>/dev/null || return 1; sleep 0.1; done
  return 1
}
kill9_server() { kill -9 $SERVER_PID 2>/dev/null; wait $SERVER_PID 2>/dev/null; SERVER_PID=""; }
start_fake() { "$TB" fakenode --server $TB_SERVER --node "${1:-fake-node}" --script "${2:-}" >> "$RUN/node-${1:-fake-node}.log" 2>&1 & NODE_PID=$!; }
real_agent() { (cd "$TBDIR" && vm/run-agent.sh "$@" "$TBDIR/bin/tb-linux-arm64" "http://host.orb.internal:$PORT"); }
real_stop() { (cd "$TBDIR" && vm/run-agent.sh stop); }
M=${TB_MACHINE:-$(sed -n 's/^M=\${TB_MACHINE:-\(.*\)}$/\1/p' "$TBDIR/vm/run-agent.sh")}
invm() { orb -m "$M" -u root bash -c "$1"; }
q() { sqlite3 "$RUN/state.db" "$1"; }
qr() { sqlite3 "$RUN/raft.db" "$1"; }
apply_raw() { # request_id file [actor] [tenant]
  curl -s -w ' HTTP%{http_code}\n' -X POST -H "X-Actor: ${3:-owner}" -H "X-Tenant: ${4:-root/demo}" \
    -d "{\"request_id\":\"$1\",\"changeset\":$(cat "$2")}" $TB_SERVER/v1/apply
}
plan_raw() { curl -s -X POST -H "X-Actor: ${2:-owner}" -H "X-Tenant: ${3:-root/demo}" -d @"$1" $TB_SERVER/v1/plan; }
outcome() { curl -s "$TB_SERVER/v1/changesets/$1/outcome?wait_s=${2:-0}"; }
cleanup_all() { [ -n "$NODE_PID" ] && kill $NODE_PID 2>/dev/null; [ -n "$SERVER_PID" ] && kill $SERVER_PID 2>/dev/null; pkill -f "fakenode --server $TB_SERVER" 2>/dev/null; pkill -f "listen 127.0.0.1:$PORT" 2>/dev/null; for i in $(seq 50); do pgrep -f "127.0.0.1:$PORT" >/dev/null || break; sleep 0.1; done; pkill -9 -f "127.0.0.1:$PORT" 2>/dev/null; NODE_PID=""; SERVER_PID=""; }
T=${T:-$(mktemp -d)}
cs() { echo "$1" > "$T/c${2:-}.json"; echo "$T/c${2:-}.json"; }
oc() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(" done:", d["done"], [(t["name"], t["state"], t.get("detail") or t.get("superseded_by")) for t in d["targets"]])'; }
