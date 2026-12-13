#!/usr/bin/env bash
# Helpers for the verifier's attack scripts. Source it. Run on the test machine, in the work
# folder that holds this file. NGSTORE and LOADGEN name the binaries; PORT a free loopback port.
V=${V:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}
NGSTORE=${NGSTORE:?set NGSTORE}
LOADGEN=${LOADGEN:?set LOADGEN}
PORT=${PORT:-27731}
URL=http://127.0.0.1:$PORT
ACTOR=${ACTOR:-000102030405060708090a0b0c0d0e0f}
TENANT=${TENANT:-101112131415161718191a1b1c1d1e1f}
KIND=${KIND:-202122232425262728292a2b2c2d2e2f}
PID=""
# start DIR [LOGFILE]: starts a member, waits until ready (or until it exits). Returns 1 if it exited.
start() {
    local dir=$1 log=${2:-$1.log}
    "$NGSTORE" run --dir "$dir" --listen "127.0.0.1:$PORT" >>"$log" 2>&1 &
    PID=$!
    local i
    for i in $(seq 1 300); do
        kill -0 "$PID" 2>/dev/null || { wait "$PID"; echo "start: member exited $?"; PID=""; return 1; }
        curl -s -m 2 -o /dev/null "$URL/status" && { "$LOADGEN" wait-ready --url "$URL" --timeout 60s >/dev/null 2>&1 && return 0; }
        sleep 0.1
    done
    echo "start: not ready"; return 1
}
killm() { [ -n "$PID" ] && kill -9 "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
stopm() { "$LOADGEN" stop --url "$URL" >/dev/null 2>&1; local i; for i in $(seq 1 300); do kill -0 "$PID" 2>/dev/null || break; sleep 0.1; done; wait "$PID" 2>/dev/null; PID=""; }
# load SECONDS CLIENTS OUT [GRACE]
load() { "$LOADGEN" run --url "$URL" --clients "$2" --duration "${1}s" --grace "${4:-10s}" --out "$3" --actor "$ACTOR" --tenant "$TENANT" --kind "$KIND"; }
status() { curl -s -m 5 "$URL/status"; echo; }
snap() { curl -s -m 60 -X POST "$URL/snapshot"; echo; }
tree() { (cd "$1" && find . -type f -printf '%p %s\n' | sort); }
sums() { (cd "$1" && find . -type f -exec sha256sum {} + | sort -k2); }
trap 'killm' EXIT
