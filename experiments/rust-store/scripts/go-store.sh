#!/usr/bin/env bash
# Makes a real store with the Go build and keeps it: the 20 conformance cases against a fresh
# `nextgen server`, through its HTTP API, then a clean stop. It is experiments/conformance/run.sh
# without the removal of its folder. Then the Go build's own reports of that log:
# `nextgen log verify` (chain(last)) and `nextgen log read` (every entry, as JSON).
#
#   experiments/rust-store/scripts/go-store.sh WORK
#
# WORK gets nextgen, kvmember, the conformance runner, cp/ (the member's folder), verify.txt and
# read.jsonl.
set -eu
HERE=$(cd "$(dirname "$0")/.." && pwd)
FIRST=$(cd "$HERE/../first-build" && pwd)
CONF=$(cd "$HERE/../conformance" && pwd)
WORK=${1:?usage: go-store.sh WORK}
mkdir -p "$WORK"
WORK=$(cd "$WORK" && pwd)

[ -x "$WORK/nextgen" ] || (cd "$FIRST" && go build -p 4 -o "$WORK/nextgen" ./cmd/nextgen)
[ -x "$WORK/kvmember" ] || (cd "$FIRST" && go build -p 4 -o "$WORK/kvmember" ./cmd/kvmember)
[ -x "$WORK/conformance" ] || (cd "$CONF" && go build -p 4 -o "$WORK/conformance" .)

rm -rf "$WORK/cp" "$WORK/tokens" "$WORK/token"
TOKEN=$("$WORK/nextgen" token add --file "$WORK/tokens" --person conformance --role admin | tail -1)
(umask 077 && printf '%s\n' "$TOKEN" >"$WORK/token")
mkdir -p "$WORK/cp"
"$WORK/nextgen" server --dir "$WORK/cp" --listen 127.0.0.1:0 --tokens "$WORK/tokens" \
	--secret-key "$WORK/secrets.key" >"$WORK/server.out" 2>"$WORK/server.err" &
PID=$!
trap 'kill -9 $PID 2>/dev/null || true' EXIT
for _ in $(seq 300); do [ -f "$WORK/cp/nextgen.addr" ] && break; sleep 0.1; done
ADDR=http://$(cat "$WORK/cp/nextgen.addr")
"$WORK/conformance" -addr "$ADDR" -token-file "$WORK/token" "$CONF"/cases/*.json | tail -1
kill -TERM "$PID"
wait "$PID" || true
trap - EXIT

"$WORK/nextgen" log verify --dir "$WORK/cp" | tee "$WORK/verify.txt"
"$WORK/nextgen" log read --dir "$WORK/cp" >"$WORK/read.jsonl"
echo "entries read by nextgen log read: $(wc -l <"$WORK/read.jsonl")"
