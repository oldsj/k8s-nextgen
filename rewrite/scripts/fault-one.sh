#!/usr/bin/env bash
# PLAN.md, slice S1: one member under load, killed with kill -9 again and again.
#
# Each round starts the load client for a few seconds of new writes, kills the member with
# kill -9 at a random moment, starts it again, and waits for the client, which retries every
# write under its request ID until the write has a definite answer. After the last round it
# takes the live digest, stops the member, rebuilds a state database from the log alone, and
# passes only when:
#   - the live digest equals the rebuild's, at the same index;
#   - every acknowledged write is in the rebuilt state at the index it was acknowledged at;
#   - no write landed twice, and the tenant's Applied entries are exactly the objects made.
# The last line says PASS or FAIL.
#
# Usage: fault-one.sh kill --data DIR [--rounds 20] [--clients 32] [--port 47800]
#                          [--seconds 3] [--ngstore PATH] [--loadgen PATH]
# NGSTORE and LOADGEN in the environment stand for the last two flags. DIR is removed first.
set -uo pipefail

usage() {
    echo "usage: fault-one.sh kill --data DIR [--rounds N] [--clients N] [--port P] [--seconds S] [--ngstore PATH] [--loadgen PATH]" >&2
    echo "FAIL"
    exit 2
}

[ "${1:-}" = kill ] || usage
shift
ROUNDS=20
CLIENTS=32
PORT=47800
EACH=3
DATA=""
NGSTORE=${NGSTORE:-}
LOADGEN=${LOADGEN:-}
while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || usage
    case "$1" in
        --rounds) ROUNDS=$2 ;;
        --clients) CLIENTS=$2 ;;
        --port) PORT=$2 ;;
        --seconds) EACH=$2 ;;
        --data) DATA=$2 ;;
        --ngstore) NGSTORE=$2 ;;
        --loadgen) LOADGEN=$2 ;;
        *) usage ;;
    esac
    shift 2
done
[ -n "$DATA" ] || usage
for tool in timeout od awk; do
    command -v "$tool" >/dev/null 2>&1 || { echo "fault-one: $tool not found"; echo "FAIL"; exit 2; }
done
[ -x "$NGSTORE" ] || { echo "fault-one: ngstore not found at '$NGSTORE' (--ngstore or NGSTORE)"; echo "FAIL"; exit 2; }
[ -x "$LOADGEN" ] || { echo "fault-one: loadgen not found at '$LOADGEN' (--loadgen or LOADGEN)"; echo "FAIL"; exit 2; }

rm -rf "$DATA"
mkdir -p "$DATA/acks" || { echo "fault-one: cannot make $DATA"; echo "FAIL"; exit 2; }
URL=http://127.0.0.1:$PORT
hex16() { od -An -tx1 -N16 /dev/urandom | tr -d ' \n'; }
ACTOR=$(hex16)
TENANT=$(hex16)
KIND=$(hex16)
PID=""
LPID=""
KILLS=0

cleanup() {
    [ -n "$LPID" ] && kill "$LPID" 2>/dev/null
    [ -n "$PID" ] && kill -9 "$PID" 2>/dev/null
    wait 2>/dev/null
}
trap cleanup EXIT

fail() {
    echo "fault-one: $*"
    echo "FAIL"
    exit 1
}

start_member() {
    "$NGSTORE" run --dir "$DATA/member" --listen "127.0.0.1:$PORT" >>"$DATA/ngstore.log" 2>&1 &
    PID=$!
    if ! timeout 60 "$LOADGEN" wait-ready --url "$URL" --timeout 30s >>"$DATA/ready.log" 2>&1; then
        tail -n 5 "$DATA/ngstore.log"
        fail "the member was not ready after a start; see $DATA/ngstore.log"
    fi
}

# Waits up to $2 seconds for process $1 to end and returns its exit status.
wait_for() {
    local pid=$1 limit=$2 waited=0
    while kill -0 "$pid" 2>/dev/null; do
        [ "$waited" -ge $((limit * 10)) ] && return 124
        sleep 0.1
        waited=$((waited + 1))
    done
    wait "$pid"
}

echo "fault-one: kill, $ROUNDS rounds, $CLIENTS clients, ${EACH}s of new writes a round, port $PORT"
start_member
grep -m1 'features:' "$DATA/ngstore.log" | sed 's/^/fault-one: /'

for r in $(seq 1 "$ROUNDS"); do
    "$LOADGEN" run --url "$URL" --clients "$CLIENTS" --duration "${EACH}s" --grace 40s \
        --out "$DATA/acks/round-$r.txt" --actor "$ACTOR" --tenant "$TENANT" --kind "$KIND" \
        >"$DATA/acks/round-$r.out" 2>&1 &
    LPID=$!
    pause=$(awk -v s="$RANDOM" 'BEGIN { srand(s); printf "%.2f", 0.3 + rand() * 2.2 }')
    sleep "$pause"
    kill -0 "$PID" 2>/dev/null || fail "round $r: the member had stopped before the kill; see $DATA/ngstore.log"
    kill -9 "$PID"
    wait "$PID" 2>/dev/null
    PID=""
    KILLS=$((KILLS + 1))
    start_member
    wait_for "$LPID" 120
    st=$?
    LPID=""
    [ "$st" -eq 0 ] || fail "round $r: the load client ended $st: $(tail -n 3 "$DATA/acks/round-$r.out")"
    kill -0 "$PID" 2>/dev/null || fail "round $r: the member stopped under load; see $DATA/ngstore.log"
    echo "fault-one: round $r: killed after ${pause}s; $(grep -o 'acknowledged=[0-9]* unknown=[0-9]* failed=[0-9]*' "$DATA/acks/round-$r.out")"
done

timeout 60 "$LOADGEN" wait-ready --url "$URL" --timeout 30s >>"$DATA/ready.log" 2>&1 || fail "the member was not ready after the last round"
LIVE=$(timeout 120 "$LOADGEN" digest --url "$URL") || fail "the live digest could not be read"
kill -9 "$PID"
wait "$PID" 2>/dev/null
PID=""

echo "fault-one: $("$NGSTORE" verify --dir "$DATA/member" 2>&1)"
REBUILD=$("$NGSTORE" rebuild --dir "$DATA/member" --out "$DATA/rebuilt.db" 2>&1) || fail "the rebuild failed: $REBUILD"
echo "fault-one: $REBUILD"
REBUILT=$("$NGSTORE" digest --db "$DATA/rebuilt.db" 2>&1) || fail "the rebuild's digest could not be read: $REBUILT"
echo "fault-one: live    $LIVE"
echo "fault-one: rebuilt $REBUILT"

"$NGSTORE" check --db "$DATA/rebuilt.db" --actor "$ACTOR" --tenant "$TENANT" "$DATA"/acks/round-*.txt >"$DATA/check.txt" 2>&1
checked=$?
grep -E '^(LOST|TWICE|WRONG|COUNT)' "$DATA/check.txt" | head -n 10 | sed 's/^/fault-one: /'
summary=$(grep '^check:' "$DATA/check.txt" || tail -n 1 "$DATA/check.txt")
echo "fault-one: $summary"

acked=$(cat "$DATA"/acks/round-*.out | grep -o 'acknowledged=[0-9]*' | awk -F= '{ s += $2 } END { print s + 0 }')
lost=$(printf '%s\n' "$summary" | grep -o 'lost=[0-9]*' | cut -d= -f2)
twice=$(printf '%s\n' "$summary" | grep -o 'twice=[0-9]*' | cut -d= -f2)
digests=equal
[ "$LIVE" = "$REBUILT" ] || digests=differ
line="rounds=$ROUNDS kills=$KILLS acknowledged=$acked lost=${lost:-?} twice=${twice:-?} digests=$digests"
if [ "$checked" -eq 0 ] && [ "$digests" = equal ]; then
    echo "PASS $line"
else
    echo "FAIL $line"
    exit 1
fi
