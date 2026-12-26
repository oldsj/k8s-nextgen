#!/usr/bin/env bash
# The gateway from outside: `ng-edge gateway`, given its state and its sockets by a stand-in for
# the agent, in a network of its own.
#
# Usage: EDGE=path/to/ng-edge [JUDGE=path] scripts/edge.sh   (no arguments; Linux, as root;
#        needs go, setpriv, prlimit, unshare and ip; about six minutes)
#
# JUDGE is scripts/edge as `CGO_ENABLED=0 go build` makes it, for a machine that has no Go.
#
# EDGE is ng-edge as it ships. The judge is scripts/edge, in Go's standard library: the agent,
# the applications and the clients. Two edges serve one gateway, as on two nodes. It tries:
#
#   1. what the program refuses to be, and what the kernel says it holds;
#   2. the public's TLS offer: versions, key exchanges, suites, names it has nothing for;
#   3. routes over HTTP/1.1, HTTP/2 and WebSocket, and each request that is refused: with two
#      readings, out of bounds, too slow, too many;
#   4. that no header by which an app would trust a sign-in gets through from the sender;
#   5. sign-in by a code, as browsers with a cookie jar, and what a thief, another site or a
#      neighbor under the same domain tries;
#   6. changes under load, an agent that goes and comes back, a stop, a kill;
#   7. row m5 (memory) of PLAN.md, section 5, and the gateway's part of row s3 (a removed route):
#      printed, and not judged here. scripts/budget.sh judges row m5.
#
# Ends EDGE PASS or EDGE FAIL. The one break: the sender's own sign-in headers let
# through (`take_out_trusted` in ng-edge made to take nothing out).
set -u
die() {
	echo "edge.sh: $*" >&2
	echo "EDGE FAIL"
	exit 1
}
[ "$#" -eq 0 ] || die "unknown argument: $1 (it takes none)"
[ -n "${EDGE:-}" ] && [ -x "$EDGE" ] || die "EDGE must name the built ng-edge"
[ "$(id -u)" -eq 0 ] || die "it runs as root: it makes a network of its own, and starts the edge as another user"
for tool in setpriv unshare ip prlimit; do
	command -v "$tool" >/dev/null || die "$tool is needed"
done
HERE=$(cd "$(dirname "$0")" && pwd)

# A user that owns nothing here.
USER_ID=61234
WORK=$(mktemp -d "${TMPDIR:-/tmp}/ngedge.XXXXXX")
trap 'rm -rf "$WORK"' EXIT
chmod 755 "$WORK"
if [ -n "${JUDGE:-}" ]; then
	install -m 755 "$JUDGE" "$WORK/judge" || die "JUDGE must name the built scripts/edge"
else
	(cd "$HERE/edge" && go build -o "$WORK/judge" .) || die "building the judge"
fi
install -m 755 "$EDGE" "$WORK/ng-edge"

# In a network with nothing but itself: ports 443 and 80 are free there, and addresses at will.
# shellcheck disable=SC2016
if unshare --net bash -c '
	ulimit -n 100000
	ip link set lo up &&
	echo 1 >/proc/sys/net/ipv6/ip_nonlocal_bind &&
	ip -6 route add local 2001:db8::/32 dev lo &&
	ip -6 route add local fd00::/16 dev lo &&
	exec "$1/judge" -edge "$1/ng-edge" -uid "$2" -work "$1"
' edge "$WORK" "$USER_ID"; then
	echo "EDGE PASS"
	exit 0
fi
echo "EDGE FAIL"
exit 1
