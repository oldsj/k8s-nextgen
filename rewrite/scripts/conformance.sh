#!/usr/bin/env bash
# The conformance cases against a fresh `ngd --store memory`.
#
#   RUNNER=/path/to/conformance NGD=/path/to/ngd scripts/conformance.sh [TAGS] [CASES_DIR]
#
# RUNNER is the runner built from experiments/conformance (go build there); NGD is the binary
# `ngd`. TAGS is the runner's -tags list, passed through: the default is C1's target,
# core,kinds,history,plan,requests. CASES_DIR defaults to experiments/conformance/cases beside
# this tree, or $CASES. It makes the root token with `ngd token add`, starts ngd on a free
# loopback port from 47900 to 47999, runs the cases through the HTTP API only, and stops the
# ngd it started, by its process id. A case's own tokens go through `ngd token` too, by the
# runner's -token-cmd. The last line is CONFORMANCE PASS n/n or CONFORMANCE FAIL p/n.
set -u

say() { printf '%s\n' "$*"; }
die() {
	say "conformance.sh: $*" >&2
	say "CONFORMANCE FAIL"
	exit 1
}

[ -n "${RUNNER:-}" ] && [ -x "$RUNNER" ] || die "RUNNER must name the built runner"
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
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
# The runner's -token-cmd: CMD add PERSON ROLE TENANT EXPIRES, CMD remove TOKEN.
op=\$1; shift
exec "$NGD" token "\$op" "$TOKENS" "\$@"
TOK
chmod +x "$WORK/tokens.sh"

PORT=""
for p in $(seq 47900 47999); do
	if ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null; then
		PORT=$p
		break
	fi
done
[ -n "$PORT" ] || die "no free port from 47900 to 47999"

"$NGD" --store memory --listen "127.0.0.1:$PORT" --tokens "$TOKENS" >"$WORK/ngd.out" 2>"$WORK/ngd.err" &
PID=$!
for _ in $(seq 1 100); do
	grep -q 'listening' "$WORK/ngd.out" 2>/dev/null && break
	kill -0 "$PID" 2>/dev/null || die "ngd exited: $(cat "$WORK/ngd.err")"
	sleep 0.1
done
grep -q 'listening' "$WORK/ngd.out" || die "ngd did not start"
head -1 "$WORK/ngd.out"

"$RUNNER" -addr "http://127.0.0.1:$PORT" -token-file "$WORK/token" -token-cmd "$WORK/tokens.sh" -tags "$TAGS" "$CASES"/*.json | tee "$WORK/run.out"
rc=${PIPESTATUS[0]}
line=$(grep -E '^conformance: [0-9]+ of [0-9]+ cases pass' "$WORK/run.out" | tail -1)
pass=$(say "$line" | awk '{print $2}')
total=$(say "$line" | awk '{print $4}')
cleanup
PID=""
if [ -s "$WORK/ngd.err" ]; then
	say "ngd's errors:"
	tail -20 "$WORK/ngd.err"
fi
rm -rf "$WORK"
if [ "$rc" -eq 0 ] && [ -n "$total" ] && [ "$pass" = "$total" ] && [ "$total" -gt 0 ]; then
	say "CONFORMANCE PASS $pass/$total"
	exit 0
fi
say "CONFORMANCE FAIL ${pass:-0}/${total:-0}"
exit 1
