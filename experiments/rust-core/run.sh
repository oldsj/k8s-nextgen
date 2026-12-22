#!/usr/bin/env bash
# The conformance cases against the Rust control plane.
#
#   experiments/rust-core/run.sh                      # every case
#   experiments/rust-core/run.sh ../conformance/cases/09-*.json
#   FEATURES=break-refcheck experiments/rust-core/run.sh   # the one break
#
# Builds the server (debug) and the runner, makes a token, starts the server on a free
# loopback port, runs the cases through the HTTP API, and stops the server by its process ID.
# CARGO_TARGET_DIR is honoured; WORK is a scratch folder (default: a new temporary one).
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
CONF=$(cd "$HERE/../conformance" && pwd)
WORK=${WORK:-$(mktemp -d "${TMPDIR:-/tmp}/rust-core.XXXXXX")}
mkdir -p "$WORK"
PID=""
cleanup() {
	if [ -n "$PID" ]; then
		kill -TERM "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

FEAT=()
[ -n "${FEATURES:-}" ] && FEAT=(--features "$FEATURES")
(cd "$HERE" && cargo build -q -p rust-core ${FEAT[@]+"${FEAT[@]}"}) || { echo "cargo build failed"; exit 1; }
BIN=${CARGO_TARGET_DIR:-$HERE/target}/debug/rust-core
(cd "$CONF" && go build -o "$WORK/conformance" .) || { echo "go build of the runner failed"; exit 1; }

(umask 077 && head -c 24 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$WORK/token")
PORT=""
for p in $(seq 47820 47860); do
	if ! lsof -nP -iTCP:"$p" -sTCP:LISTEN >/dev/null 2>&1; then PORT=$p; break; fi
done
[ -n "$PORT" ] || { echo "no free port in 47820-47860"; exit 1; }

"$BIN" --listen "127.0.0.1:$PORT" --token-file "$WORK/token" 2>"$WORK/server.err" &
PID=$!
for _ in $(seq 1 50); do
	curl -s -o /dev/null "http://127.0.0.1:$PORT/v1/status" && break
	sleep 0.1
done

if [ $# -gt 0 ]; then CASES=("$@"); else CASES=("$CONF"/cases/*.json); fi
"$WORK/conformance" -addr "http://127.0.0.1:$PORT" -token-file "$WORK/token" "${CASES[@]}"
code=$?
echo "server pid $PID, port $PORT, work $WORK"
exit $code
