#!/usr/bin/env bash
# ADR 0018 from outside: what `ngd` offers on its one listener, and what our client offers.
#
# Usage: NGD=path/to/ngd CLIENT=path/to/tls-client scripts/tls.sh   (no arguments; needs go)
#
# NGD is `ngd` as it ships, built with no feature. CLIENT is ng-crypto's example `tls-client`,
# the client code every program of ours uses. The judge is scripts/tls, in Go's standard library.
#
#   1. ngd refuses `--plain`, no root key, and a root key others can read: before it listens;
#   2. on loopback, every other version, key exchange, suite and signature there is a number for
#      is refused with an alert, and of everything offered at once ngd takes the one of each;
#   3. its certificate, checked by Go: the authority is the one Go derives from the same root key,
#      vouches for one name and no address, and the pin is the one printed; no ticket is given;
#   4. no HTTP without TLS, a peer that says nothing is let go, and 600 such peers at one address
#      do not keep another address out;
#   5. our client offers one of each, and refuses another authority, another name, the common key
#      exchanges and TLS 1.2.
#
# Ends TLS PASS or TLS FAIL. The one break: a second key exchange, SECP384R1, offered beside
# the one in ng-crypto's tls.rs.
set -u
die() {
	echo "tls.sh: $*" >&2
	echo "TLS FAIL"
	exit 1
}
[ "$#" -eq 0 ] || die "unknown argument: $1 (it takes none)"
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
[ -n "${CLIENT:-}" ] && [ -x "$CLIENT" ] || die "CLIENT must name the built tls-client"
command -v go >/dev/null || die "go is needed"
HERE=$(cd "$(dirname "$0")" && pwd)

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngtls.XXXXXX")
PID=""
cleanup() {
	if [ -n "$PID" ]; then
		kill "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
	rm -rf "$WORK"
}
trap cleanup EXIT
umask 077
(cd "$HERE/tls" && go build -o "$WORK/judge" .) || die "building the judge"

od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$WORK/root-key"
"$NGD" token add "$WORK/tokens" tls admin root never | tail -1 >"$WORK/token" || die "ngd token add"

failed=0
# refuses NAME WORDS ARGS...: ngd with ARGS exits 2 with WORDS, and does not listen.
refuses() {
	local name=$1 words=$2 code
	shift 2
	timeout 10 "$NGD" --store memory --listen 127.0.0.1:0 --tokens "$WORK/tokens" "$@" >"$WORK/refused" 2>&1
	code=$?
	if [ "$code" -eq 2 ] && grep -q -- "$words" "$WORK/refused" && ! grep -q listening "$WORK/refused"; then
		echo "ok    $name"
	else
		echo "FAIL  $name: exit $code: $(head -1 "$WORK/refused")"
		failed=1
	fi
}
refuses "ngd has no --plain" 'unknown argument "--plain"' --plain
refuses "ngd needs a root key" '--root-key is required'
cp "$WORK/root-key" "$WORK/open-key"
chmod 640 "$WORK/open-key"
refuses "ngd refuses a root key others can read" 'only its owner may read it' --root-key "$WORK/open-key"

"$NGD" --store memory --listen 127.0.0.1:0 --tokens "$WORK/tokens" --root-key "$WORK/root-key" >"$WORK/out" 2>"$WORK/err" &
PID=$!
for _ in $(seq 1 100); do
	grep -q 'listening' "$WORK/out" 2>/dev/null && break
	kill -0 "$PID" 2>/dev/null || die "ngd exited: $(cat "$WORK/err")"
	sleep 0.1
done
line=$(head -1 "$WORK/out")
echo "$line"
addr=$(sed -n 's/^ngd: listening on \([^,]*\),.*/\1/p' <<<"$line")
pin=$(grep -o 'sha384:[0-9a-f]*' <<<"$line")
[ -n "$addr" ] && [ -n "$pin" ] || die "no address or no pin in ngd's line"

"$WORK/judge" server -addr "$addr" -pin "$pin" -root-key "$WORK/root-key" -token-file "$WORK/token" || failed=1
"$WORK/judge" client -- "$CLIENT" || failed=1
if [ -s "$WORK/err" ]; then
	echo "ngd's errors:"
	tail -5 "$WORK/err"
fi
if [ "$failed" -eq 0 ]; then
	echo "TLS PASS"
	exit 0
fi
echo "TLS FAIL"
exit 1
