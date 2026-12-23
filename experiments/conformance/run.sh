#!/usr/bin/env bash
# The conformance cases against a fresh control plane of the first build.
#
#   experiments/conformance/run.sh                         # every case under cases/
#   experiments/conformance/run.sh cases/09-*.json         # only these cases
#   experiments/conformance/run.sh -tags core,tenants      # only the cases whose every tag is listed
#   NEXTGEN=/path/to/nextgen experiments/conformance/run.sh   # a prebuilt binary
#
# It builds the first build's nextgen and this folder's runner into a fresh temporary
# folder, makes one admin token with `nextgen token add`, starts `nextgen server` there on a
# free loopback port, runs the cases through the HTTP API only, and stops the server. A case
# that needs a second actor makes its token through tokens-first-build.sh, the runner's
# -token-cmd: the first build makes a token only in its token file. The last line is
# CONFORMANCE PASS n/n, or CONFORMANCE FAIL p/n (p cases passed), n counting the cases run.
# The temporary folder is removed on a pass and kept, with the server's output, on a failure.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
FIRST=$(cd "$HERE/../first-build" && pwd)
TMPROOT=${TMPDIR:-/tmp}
WORK=$(mktemp -d "${TMPROOT%/}/conformance.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
PID=""

say() { printf '%s\n' "$*"; }
fail() {
	say "$*" >&2
	say "work directory kept: $WORK" >&2
	say "CONFORMANCE FAIL"
	exit 1
}
cleanup() {
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

TAGS=()
if [ "${1:-}" = -tags ]; then
	[ $# -ge 2 ] || fail "usage: run.sh [-tags T,U] [CASE.json...]"
	TAGS=(-tags "$2")
	shift 2
fi

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$FIRST" && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go build of the first build"
fi
(cd "$HERE" && nice -n 19 go vet ./... && nice -n 19 go build -p 2 -o "$WORK/conformance" .) || fail "go vet or go build of the runner"

TOKEN=$("$BIN" token add --file "$WORK/tokens" --person conformance --role admin --expires never | tail -1) || fail "token add"
[ -n "$TOKEN" ] || fail "token add printed no token"
(umask 077 && printf '%s\n' "$TOKEN" >"$WORK/token")

D=$WORK/cp
mkdir -p "$D"
"$BIN" server --dir "$D" --listen 127.0.0.1:0 --tokens "$WORK/tokens" --secret-key "$WORK/secrets.key" >"$WORK/server.out" 2>"$WORK/server.err" &
PID=$!
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "the server exited while starting: $(tail -3 "$WORK/server.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "the server was not ready within 30 s"
	sleep 0.1
done
ADDR=http://$(cat "$D/nextgen.addr")

if [ $# -gt 0 ]; then
	CASES=("$@")
else
	CASES=("$HERE"/cases/*.json)
fi
NEXTGEN=$BIN NEXTGEN_TOKENS=$WORK/tokens "$WORK/conformance" -addr "$ADDR" -token-file "$WORK/token" \
	-token-cmd "$HERE/tokens-first-build.sh" -first-build ${TAGS[@]+"${TAGS[@]}"} "${CASES[@]}" | tee "$WORK/result"
code=${PIPESTATUS[0]}

kill -TERM "$PID"
wait "$PID" || say "the server did not stop cleanly: $(tail -3 "$WORK/server.err")" >&2
PID=""

p=$(sed -n 's/^conformance: \([0-9]*\) of [0-9]* cases pass$/\1/p' "$WORK/result")
n=$(sed -n 's/^conformance: [0-9]* of \([0-9]*\) cases pass$/\1/p' "$WORK/result")
if [ "$code" = 0 ] && [ -n "$n" ] && [ "${p:-x}" = "$n" ]; then
	rm -rf "$WORK"
	say "CONFORMANCE PASS $n/$n"
	exit 0
fi
say "work directory kept: $WORK" >&2
say "CONFORMANCE FAIL ${p:-0}/${n:-${#CASES[@]}}"
exit 1
