#!/usr/bin/env bash
# The conformance cases against a fresh ngd.
#
#   RUNNER=/path/to/conformance NGD=/path/to/ngd scripts/conformance.sh [--disk | --kill] [TAGS] [CASES_DIR]
#
# RUNNER is the runner built from experiments/conformance (go build there); NGD is a test build
# of `ngd` (`--features plain-listener`), since the runner speaks plain HTTP: scripts/tls.sh is
# for the TLS every other build speaks. TAGS is the runner's -tags list, passed through: the default is C1's target,
# core,kinds,history,plan,requests. CASES_DIR defaults to experiments/conformance/cases beside
# this tree, or $CASES. It makes the root token with `ngd token add`, starts ngd on a free
# loopback port from 27900 to 27999, runs the cases through the HTTP API only, and stops the
# ngd it started, by its process id. A case's own tokens go through `ngd token` too, by the
# runner's -token-cmd. The last line is CONFORMANCE PASS n/n or CONFORMANCE FAIL p/n.
#
# The store is `--store memory` unless a flag says otherwise:
#   --disk   `--store DIR`, a new folder for the run. After the cases ngd is stopped with
#            SIGTERM, a clean stop, and started again on the folder: the run passes only when
#            that start says "the database was trusted".
#   --kill   `--store DIR`, with ngd behind `harness kill-proxy` (HARNESS=/path/to/harness, built
#            from scripts/harness with go build; NGSTORE=/path/to/ngstore, which reads the log). Before every request that is not a GET, the
#            first of each case included, ngd is killed with SIGKILL and started again, and the
#            root's status figures `last` and `digest` are read before the kill and after the
#            start: they must be equal. When a controller wrote in between, ngd is killed again
#            until one kill compares equal. After every kill the log up to the `last` that was
#            shown must be there, and the same at the next. The run passes only when every case
#            passes, every such request had its equal kill and none differed; those that did are
#            listed.
set -u

say() { printf '%s\n' "$*"; }
die() {
	say "conformance.sh: $*" >&2
	say "CONFORMANCE FAIL"
	exit 1
}

MODE=memory
case "${1:-}" in
--disk) MODE=disk; shift ;;
--kill) MODE=kill; shift ;;
--*) die "unknown flag $1" ;;
esac
[ -n "${RUNNER:-}" ] && [ -x "$RUNNER" ] || die "RUNNER must name the built runner"
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
if [ "$MODE" = kill ]; then
	[ -n "${HARNESS:-}" ] && [ -x "$HARNESS" ] || die "--kill needs HARNESS, the harness built from scripts/harness"
	[ -n "${NGSTORE:-}" ] && [ -x "$NGSTORE" ] || die "--kill needs NGSTORE, the built ngstore"
fi
TAGS=${1:-core,kinds,history,plan,requests}
HERE=$(cd "$(dirname "$0")" && pwd)
CASES=${2:-${CASES:-$HERE/../../experiments/conformance/cases}}
[ -d "$CASES" ] || die "no cases folder at $CASES"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngconf.XXXXXX")
PID=""
cleanup() {
	if [ -n "$PID" ]; then
		kill "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

TOKENS=$WORK/tokens
: >"$TOKENS"
chmod 600 "$TOKENS"
TOKEN=$("$NGD" token add "$TOKENS" conformance admin root never | tail -1) || die "ngd token add"
[ -n "$TOKEN" ] || die "ngd token add printed no token"
(umask 077 && printf '%s\n' "$TOKEN" >"$WORK/token")
cat >"$WORK/tokens.sh" <<TOK
#!/usr/bin/env bash
# The runner's -token-cmd: CMD add PERSON ROLE TENANT EXPIRES [AGENT], CMD remove TOKEN.
op=\$1; shift
exec "$NGD" token "\$op" "$TOKENS" "\$@"
TOK
chmod +x "$WORK/tokens.sh"

# Two runs at once need another FIRST_PORT each: a killed ngd lets go of its port for a moment.
# Free loopback ports from 27900 to 27999: the first for the runner, the second for ngd behind
# the kill proxy.
free_port() {
	for p in $(seq "${FIRST_PORT:-27900}" 27999); do
		[ "$p" = "${1:-}" ] && continue
		if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
			echo "$p"
			return
		fi
	done
}
PORT=$(free_port)
[ -n "$PORT" ] || die "no free port from 27900 to 27999"
STORE=(memory)
if [ "$MODE" != memory ]; then
	# The values of secrets beside a folder are sealed under a root key, which must be the same at
	# the next start.
	(umask 077 && od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$WORK/root-key")
	STORE=("$WORK/store" --root-key "$WORK/root-key")
fi
started=$SECONDS

if [ "$MODE" = kill ]; then
	INNER=$(free_port "$PORT")
	[ -n "$INNER" ] || die "no second free port from 27900 to 27999"
	"$HARNESS" kill-proxy -listen "127.0.0.1:$PORT" -upstream "127.0.0.1:$INNER" -token-file "$WORK/token" \
		-out "$WORK/ngd.out" -err "$WORK/ngd.err" -store "${STORE[0]}" -ngstore "$NGSTORE" -- \
		"$NGD" --store "${STORE[@]}" --listen "127.0.0.1:$INNER" --tokens "$TOKENS" --plain >"$WORK/proxy.out" 2>"$WORK/kills.log" &
	PID=$!
	for _ in $(seq 1 600); do
		grep -q 'listening' "$WORK/proxy.out" 2>/dev/null && break
		kill -0 "$PID" 2>/dev/null || die "the kill proxy exited: $(cat "$WORK/kills.log" "$WORK/ngd.err")"
		sleep 0.1
	done
	grep -q 'listening' "$WORK/proxy.out" || die "the kill proxy did not start"
else
	"$NGD" --store "${STORE[@]}" --listen "127.0.0.1:$PORT" --tokens "$TOKENS" --plain >"$WORK/ngd.out" 2>"$WORK/ngd.err" &
	PID=$!
	for _ in $(seq 1 600); do
		grep -q 'listening' "$WORK/ngd.out" 2>/dev/null && break
		kill -0 "$PID" 2>/dev/null || die "ngd exited: $(cat "$WORK/ngd.err")"
		sleep 0.1
	done
	grep -q 'listening' "$WORK/ngd.out" || die "ngd did not start"
fi
head -1 "$WORK/ngd.out"

"$RUNNER" -addr "http://127.0.0.1:$PORT" -token-file "$WORK/token" -token-cmd "$WORK/tokens.sh" -tags "$TAGS" "$CASES"/*.json | tee "$WORK/run.out"
rc=${PIPESTATUS[0]}
line=$(grep -E '^conformance: [0-9]+ of [0-9]+ cases pass' "$WORK/run.out" | tail -1)
pass=$(say "$line" | awk '{print $2}')
total=$(say "$line" | awk '{print $4}')
cleanup
PID=""
trusted=0
if [ "$MODE" = disk ]; then
	say "the stop: $(grep 'on SIGTERM' "$WORK/ngd.err" | tail -1)"
	"$NGD" --store "${STORE[@]}" --listen "127.0.0.1:$PORT" --tokens "$TOKENS" --plain >"$WORK/again.out" 2>"$WORK/again.err" &
	PID=$!
	for _ in $(seq 1 600); do
		grep -q 'listening' "$WORK/again.out" 2>/dev/null && break
		kill -0 "$PID" 2>/dev/null || break
		sleep 0.1
	done
	say "the start after it: $(grep 'listening' "$WORK/again.out" || cat "$WORK/again.err")"
	grep -q 'the database was trusted' "$WORK/again.out" && trusted=1
	cleanup
	PID=""
fi
killed=0
if [ "$MODE" = kill ]; then
	grep '^kill-proxy: [0-9]' "$WORK/proxy.out" || say "the kill proxy printed no summary"
	say "the last start: $(grep 'listening' "$WORK/ngd.out" | tail -1)"
	if grep -q '^kill-proxy: [0-9]* kills, [0-9]* equal, [0-9]* moved, 0 differ, 0 faults' "$WORK/proxy.out"; then
		killed=1
	else
		say "the kills that did not compare equal:"
		grep -E 'DIFFER|FAULT' "$WORK/kills.log" | head -20
	fi
fi
if [ -s "$WORK/ngd.err" ]; then
	say "ngd's errors:"
	tail -20 "$WORK/ngd.err"
fi
say "conformance.sh: store $MODE, $((SECONDS - started)) s from the start of ngd to the end of the cases"
rm -rf "$WORK"
if [ "$rc" -eq 0 ] && [ -n "$total" ] && [ "$pass" = "$total" ] && [ "$total" -gt 0 ] && { [ "$MODE" != kill ] || [ "$killed" = 1 ]; } &&
	{ [ "$MODE" != disk ] || [ "$trusted" = 1 ]; }; then
	say "CONFORMANCE PASS $pass/$total"
	exit 0
fi
say "CONFORMANCE FAIL ${pass:-0}/${total:-0}"
exit 1
