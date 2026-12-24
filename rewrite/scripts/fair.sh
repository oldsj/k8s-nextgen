#!/usr/bin/env bash
# What one tenant's load does to another tenant (ADR 0022), from outside, over TLS, on a disk store.
#
# Usage: NGD=path/to/ngd HARNESS=path/to/harness [NODE=path/to/ng-fakenode] scripts/fair.sh
#
# NGD is a release build; HARNESS is built from scripts/harness with go build. The table gives, for
# one small apply of the tenant `quiet` sent again and again, its median and longest time in
# milliseconds and the most entries the log gained from its sending to its own, that one counted:
# alone, then beside
#
#   1. 32 writers of 1,000-object changesets in one tenant: 3 entries at most;
#   2. a tenant that writes from 256 tenants below it in turn: 3 at most;
#   3. 32 clients listing 1,000 objects of another tenant: a list of a third tenant answers within
#      5 s every time (the apply's time is printed beside its time alone, and not judged);
#   4. 32 clients that ask without end why 1,000 workloads of another tenant do not run (explain,
#      problems, outcomes, a page): a third tenant's problems are told within 5 s every time;
#   5. 32 writers with a token of another tenant that name `quiet` and are refused: 3 at most;
#   6. with NODE, every load at once: a node keeps its session for a minute, and a new workload of
#      `quiet` is placed on it.
#
# It also has one actor hold five requests whose bodies never end: the sixth is refused, and
# nobody else. It takes about three minutes. Ends FAIR PASS or FAIR FAIL. The one break: every
# request put in one line of the queue, first come, first served (`join` in ng-authz's fair.rs).
set -u
die() {
	echo "fair.sh: $*" >&2
	echo "FAIR FAIL"
	exit 1
}
[ "$#" -eq 0 ] || die "unknown argument: $1 (it takes none)"
[ -n "${NGD:-}" ] && [ -x "$NGD" ] || die "NGD must name the built ngd"
[ -n "${HARNESS:-}" ] && [ -x "$HARNESS" ] || die "HARNESS must name the built harness"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngfair.XXXXXX")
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

od -An -v -tx1 -N32 /dev/urandom | tr -d ' \n' >"$WORK/root-key"
# people TENANT PATH ROLE COUNT
people() {
	for n in $(seq "$4"); do
		token=$("$NGD" token add "$WORK/tokens" "$1-$n" "$3" "$2" never | tail -1)
		[ -n "$token" ] || die "ngd token add"
		echo "$1-$n $token" >>"$WORK/people"
	done
}
people root root admin 1
people quiet root/quiet admin 1
people heavy root/heavy admin 8
people wide root/wide admin 8
people listed root/listed reader 4
people asker root/asker reader 4
people third root/third reader 1
people stranger root/stranger admin 8

"$NGD" --store "$WORK/store" --listen 127.0.0.1:0 --tokens "$WORK/tokens" --root-key "$WORK/root-key" >"$WORK/ngd.out" 2>"$WORK/ngd.err" &
PID=$!
for _ in $(seq 100); do
	grep -q listening "$WORK/ngd.out" && break
	sleep 0.1
done
line=$(head -1 "$WORK/ngd.out")
addr=$(sed -n 's/^ngd: listening on \([^,]*\),.*/\1/p' <<<"$line")
pin=$(grep -o 'sha384:[0-9a-f]*' <<<"$line")
[ -n "$addr" ] && [ -n "$pin" ] || die "ngd did not start: $(cat "$WORK/ngd.err")"
sed 's/.*\(features.*\)/\1/' <<<"$line"

if "$HARNESS" fair -addr "$addr" -pin "$pin" -people "$WORK/people" ${NODE:+-node "$NODE"}; then
	echo "FAIR PASS"
else
	tail -5 "$WORK/ngd.err" >&2
	echo "FAIR FAIL"
	exit 1
fi
