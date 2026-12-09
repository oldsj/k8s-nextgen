#!/bin/sh
# The fence check for the home trial (plans/home-trial.md, level 0 and slice 2): what the trial
# machine can reach, and how fast the store's disk syncs.
#
#   scripts/home-fence.sh                    # on the trial machine, as root
#   scripts/home-fence.sh --netns ng-...     # the probes from inside an instance's namespace
#   scripts/home-fence.sh --env FILE         # read the lists from FILE, not experiments/local.env
#
# It probes every target in two lists and prints each as REFUSED or OPEN. Then it times
# small writes with fsync in the store's directory and prints fsync p50 and p99. It exits 0
# only when every must-refuse target is REFUSED and every must-answer target is OPEN; 1 when
# any is not; 2 when it cannot run (not root, not Linux, a missing tool, an empty list, a bad
# target). The fsync numbers are printed, not judged.
#
# The lists come from the git-ignored experiments/local.env, sourced as sh. Its keys:
#   HOME_FENCE_REFUSE   targets that must be refused, separated by spaces. Required.
#   HOME_FENCE_ANSWER   targets that must answer, separated by spaces. Required.
#   HOME_FENCE_STORE    a directory on the store's disk, for the fsync timing.
#                       Default /var/lib/nextgen.
#   HOME_FENCE_TIMEOUT  seconds to wait for one probe. Default 3.
#   HOME_FENCE_SYNCS    how many fsync writes to time. Default 200.
# A target is one of:
#   host:port           TCP. The host is a name, an IPv4 address or [an IPv6 address].
#   icmp:host           one ICMP echo, by ping.
# For example (placeholders, never the real addresses: the repository is public):
#   HOME_FENCE_REFUSE="192.0.2.10:6443 192.0.2.20:443 [2001:db8::1]:22 icmp:192.0.2.30"
#   HOME_FENCE_ANSWER="example.com:443 192.0.2.53:53"
#
# What counts. A TCP target is OPEN when a connection completes within the timeout, and
# REFUSED otherwise: a reset, an unreachable network, a name that does not resolve, or no
# answer. The note after REFUSED says which. An ICMP target is OPEN when one echo comes back.
# A REFUSED must-answer target is as much a failure as an OPEN must-refuse one: a fence that
# lets nothing out passes the first list for the wrong reason.
#
# The fsync timing. Each of HOME_FENCE_SYNCS writes is one `dd` of 4 KiB with conv=fsync,
# timed by `date +%s%N` around it. That time includes starting dd, so the same loop without
# fsync runs first and its p50 is printed as the overhead; subtract it to read the sync
# alone. Single short run: about HOME_FENCE_SYNCS times the p50.
#
# With --netns NAME every probe runs under `ip netns exec NAME`, so it sees what an instance
# sees. The fsync timing does not change with the namespace. Names resolve with the
# machine's /etc/resolv.conf, which the namespace may not reach: give addresses there.
#
# Needs: POSIX sh, bash (its /dev/tcp opens the TCP probes), coreutils' timeout, date with
# %N, dd, sort and awk; ping for icmp: targets; ip (iproute2) for --netns. Stock Debian,
# Ubuntu and Fedora have all of them.

set -u

usage() {
	echo "usage: home-fence.sh [--netns NAME] [--env FILE]" >&2
	exit 2
}
die() {
	echo "home-fence: $*" >&2
	exit 2
}

NETNS=""
ENVFILE=$(cd "$(dirname "$0")/../.." && pwd)/local.env
while [ $# -gt 0 ]; do
	case $1 in
	--netns)
		[ $# -ge 2 ] || usage
		NETNS=$2
		shift 2
		;;
	--env)
		[ $# -ge 2 ] || usage
		ENVFILE=$2
		shift 2
		;;
	*) usage ;;
	esac
done

[ "$(uname -s)" = Linux ] || die "runs on Linux only, not $(uname -s)"
[ "$(id -u)" = 0 ] || die "runs as root"
case $ENVFILE in /*) ;; *) ENVFILE=$PWD/$ENVFILE ;; esac # `.` searches PATH for a bare name
[ -f "$ENVFILE" ] || die "no $ENVFILE: it holds HOME_FENCE_REFUSE and HOME_FENCE_ANSWER"
# shellcheck disable=SC1090
. "$ENVFILE"
REFUSE=${HOME_FENCE_REFUSE:-}
ANSWER=${HOME_FENCE_ANSWER:-}
STORE=${HOME_FENCE_STORE:-/var/lib/nextgen}
TMO=${HOME_FENCE_TIMEOUT:-3}
SYNCS=${HOME_FENCE_SYNCS:-200}
[ -n "$REFUSE" ] || die "HOME_FENCE_REFUSE is empty in $ENVFILE: a fence with nothing to refuse checks nothing"
[ -n "$ANSWER" ] || die "HOME_FENCE_ANSWER is empty in $ENVFILE: with nothing that must answer, a dead network passes"
for t in bash timeout date dd sort awk; do
	command -v "$t" >/dev/null 2>&1 || die "needs $t"
done
case $(date +%N) in *N* | "") die "needs date with %N (GNU coreutils)" ;; esac
case "$REFUSE $ANSWER" in *icmp:*) command -v ping >/dev/null 2>&1 || die "needs ping for icmp: targets" ;; esac
if [ -n "$NETNS" ]; then
	command -v ip >/dev/null 2>&1 || die "needs ip for --netns"
	ip netns list 2>/dev/null | awk '{ print $1 }' | grep -qx "$NETNS" || die "no network namespace $NETNS in ip netns list"
fi
[ -d "$STORE" ] || die "HOME_FENCE_STORE $STORE is not a directory"

# inns: run a probe inside the namespace when one is named.
inns() {
	if [ -n "$NETNS" ]; then
		ip netns exec "$NETNS" "$@"
	else
		"$@"
	fi
}

# probe TARGET: prints "OPEN" or "REFUSED (why)".
probe() {
	case $1 in
	icmp:*)
		h=${1#icmp:}
		if inns ping -c 1 -W "$TMO" "$h" >/dev/null 2>&1; then echo OPEN; else echo "REFUSED (no echo in $TMO s)"; fi
		return
		;;
	\[*\]:*)
		h=${1%\]:*}
		h=${h#\[}
		p=${1##*\]:}
		;;
	*:*)
		h=${1%:*}
		p=${1##*:}
		case $h in *:*) die "target $1: write an IPv6 address as [address]:port" ;; esac
		;;
	*) die "target $1 is not host:port or icmp:host" ;;
	esac
	case $p in '' | *[!0-9]*) die "target $1 has no port number" ;; esac
	# shellcheck disable=SC2016 # $0 and $1 expand in the inner bash
	err=$(inns timeout "$TMO" bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$h" "$p" 2>&1)
	code=$?
	if [ $code = 0 ]; then
		echo OPEN
	elif [ $code = 124 ]; then
		echo "REFUSED (no answer in $TMO s)"
	else
		# bash says: "bash: connect: Connection refused" and the like; keep the reason.
		why=$(printf '%s\n' "$err" | sed -n 's/.*: \([^:]*\)$/\1/p' | head -1)
		echo "REFUSED (${why:-error})"
	fi
}

bad=0
check() { # check WANT TARGET...
	want=$1
	shift
	for t in "$@"; do
		r=$(probe "$t") || exit 2
		case $r in OPEN) got=OPEN ;; *) got=REFUSED ;; esac
		if [ "$got" = "$want" ]; then
			mark=ok
		else
			mark=FAIL
			bad=$((bad + 1))
		fi
		printf '%-4s %-40s %s (must be %s)\n' "$mark" "$t" "$r" "$want"
	done
}

echo "home-fence on Linux $(uname -r), ${NETNS:+in namespace $NETNS, }timeout $TMO s"
# shellcheck disable=SC2086
check REFUSED $REFUSE
# shellcheck disable=SC2086
check OPEN $ANSWER

# timed N FLAGS: N timed dd writes of 4 KiB into the store's directory, in microseconds,
# sorted; FLAGS are dd's conv flags.
F=$STORE/.home-fence.$$
trap 'rm -f "$F"' EXIT
timed() {
	i=0
	while [ $i -lt "$1" ]; do
		a=$(date +%s%N)
		dd if=/dev/zero of="$F" bs=4096 count=1 conv="$2" 2>/dev/null || die "cannot write $F"
		b=$(date +%s%N)
		echo $(((b - a) / 1000))
		i=$((i + 1))
	done | sort -n
}
pct() { # pct P: the P-th percentile of sorted numbers on stdin, nearest rank
	awk -v p="$1" '{ v[NR] = $1 } END { r = int(p * NR / 100 + 0.999999); if (r < 1) r = 1; printf "%.2f", v[r] / 1000 }'
}
base=$(timed "$SYNCS" notrunc)
sync=$(timed "$SYNCS" notrunc,fsync)
fs=$(df -P "$STORE" | awk 'NR == 2 { print $1 }')
echo "fsync on $STORE ($fs), $SYNCS writes of 4 KiB: p50 $(echo "$sync" | pct 50) ms, p99 $(echo "$sync" | pct 99) ms; dd without fsync p50 $(echo "$base" | pct 50) ms"

if [ $bad -gt 0 ]; then
	echo "FAIL: $bad target(s) not as they must be"
	exit 1
fi
echo "PASS"
