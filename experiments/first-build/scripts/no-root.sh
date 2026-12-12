#!/usr/bin/env bash
# no-root.sh: no instance starts as uid 0 (ADR 0013, "An image that must start as root ... does
# not run. It runs only if it also works as a fixed user set by number"; plans/home-cluster.md,
# "Build log: no instance starts as uid 0"). The node agent reads the user the process would run
# as, the workload's `user` or else the image's own as umoci resolved it, after the unpack and
# before anything of the instance runs, and refuses uid 0: the execution fails, nothing runs,
# and the diagnosis is R0109 with the node's words, which name the workload's `user` field as the
# fix and say what the image declared. Shown on a real node:
#   NR.1  an image that declares no user, with no workload user: refused, R0109, the words name
#         `user` and say the image declares none; no supervisor, no sandbox, no namespace.
#   NR.2  the same workload with user "1000": runs as uid 1000. Its capabilities are printed,
#         and must be umoci's three (0x20000420), held through the ambient set.
#   NR.3  an image that declares USER 0, one that declares USER root, and workload users "0"
#         and "0:0": each refused the same way, the words saying which.
#   NR.4  an image whose USER is a name (busybox's "nobody"): runs as the number umoci reads
#         from the image's own /etc/passwd, 65534; and user "1000:0", group 0: runs.
#
#   . ../local.env; scripts/no-root.sh       # on the laptop: build, then run inside STAGE4_VM
#   NOROOT_REQUIRE=1 scripts/no-root.sh      # a missing machine is a failure, not a SKIP
#
# On the laptop it builds the Linux binary for the machine's architecture and runs itself
# inside the test VM named by STAGE4_VM, as root, as scripts/stage4.sh does. With no
# `orb`, no STAGE4_VM, or a missing or stopped machine, it prints SKIP and exits 0 (1 with
# NOROOT_REQUIRE=1). It never creates, starts or stops a machine. Inside, the images go into
# the run's own cache: busybox 1.37 from the machine's shared cache when it is there (read
# only), else from Docker Hub or mirror.gcr.io; three more are made from it with `umoci config
# --config.user` under nextgen.invalid names, which the agent finds in its cache and never
# pulls. The work folder is removed after a pass and kept after a failure. It refuses where a
# nextgen server or agent already runs, or on a machine marked live (/etc/nextgen/live).
#
# What it relies on from nextgen: `view workload NAME --field` outcome.state, ready,
# diagnosis.code, instance.id, instance.generation; `logs workload`; runsc's root
# /run/nextgen/runsc; a supervisor's command line `nextgen supervise DIR/exec/ID`; namespaces
# `ng-...`.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
BUSYBOX=docker.io/library/busybox:1.37
SHARED_CACHE=/var/tmp/nextgen-images
say() { printf '%s\n' "$*"; }
skip() {
	say "SKIP no-root: $*"
	[ "${NOROOT_REQUIRE:-0}" = 1 ] && exit 1
	exit 0
}

if [ "${NOROOT_INSIDE:-0}" != 1 ]; then
	command -v orb >/dev/null 2>&1 || skip "no orb"
	VM=${STAGE4_VM:-}
	[ -n "$VM" ] || skip "STAGE4_VM is not set (export it from experiments/local.env)"
	case $VM in nextgen-*) ;; *)
		say "FAIL: STAGE4_VM must start with nextgen-" >&2
		exit 1
		;;
	esac
	st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
	[ -n "$st" ] || skip "no machine named $VM"
	[ "$st" = running ] || skip "the machine $VM is $st; this script does not start it"
	case $(timeout 30 orb -m "$VM" uname -m) in
	aarch64 | arm64) ARCH=arm64 ;;
	x86_64 | amd64) ARCH=amd64 ;;
	*) skip "the machine $VM is neither arm64 nor amd64" ;;
	esac
	BINL=${NEXTGEN_LINUX_BIN:-}
	if [ -z "$BINL" ]; then
		BINL=$ROOT/bin/nextgen-noroot-linux-$ARCH
		(cd "$ROOT" && GOOS=linux go vet ./internal/agent/... &&
			GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go vet or go build" >&2; exit 1; }
	fi
	say "running inside $VM ($ARCH)"
	# The VM manager shows the laptop's /Users at the same path inside the machine.
	timeout 900 orb -m "$VM" -u root env NOROOT_INSIDE=1 NEXTGEN="$BINL" TMPDIR=/var/tmp bash "$ROOT/scripts/no-root.sh"
	rc=$?
	[ -z "${NEXTGEN_LINUX_BIN:-}" ] && rm -f "$BINL"
	exit $rc
fi

# ---- inside the machine, as root ----
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
for t in runsc skopeo umoci sha256sum python3; do
	command -v $t >/dev/null 2>&1 || { say "FAIL: needs $t" >&2; exit 1; }
done
pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/noroot.XXXXXX")
BIN=$NEXTGEN
CACHE=$WORK/images
NODE=node-a T=noroot
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 NPASS=0
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
cleanup() {
	local p
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	umount /run/nextgen/secrets 2>/dev/null
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
need() { case $OUT in *"$1"*) ;; *) fail "${2:-output} lacks \"$1\": $OUT" ;; esac; }
vf() { nx 0 view workload "$1" --tenant $T --field "$2"; say "$OUT"; }
waitv() { # waitv SECS NAME FIELD WANT
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && { nx any view workload "$2" --tenant $T; fail "$2: $3 is \"$got\" after $1 s, want \"$4\": $(say "$OUT" | tail -12)"; }
		sleep 0.5
	done
}
js() { python3 -I -c 'import json, sys; print(json.dumps(sys.argv[1]))' "$1"; }
# put NAME IMAGE USER: a service that prints who it is and its capabilities, then sleeps. USER
# "-" leaves the field out.
put() {
	local u=""
	[ "$3" = - ] || u=",\"user\":$(js "$3")"
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s"%s,"lifecycle":"service","env":{},"stop_grace":"2s","command":["sh","-c",%s]}}]}' \
		"$1" "$2" "$u" "$(js 'echo "ran as $(id)"; grep -E "^Cap(Inh|Prm|Eff|Bnd|Amb)" /proc/self/status; exec sleep 100000')" >"$WORK/$1.json"
	nx 0 apply -f "$WORK/$1.json" --tenant $T
	need committed "apply $1"
}
del() {
	printf '{"changes":[{"op":"delete","kind":"workload","name":"%s"}]}' "$1" >"$WORK/del-$1.json"
	nx 0 apply -f "$WORK/del-$1.json" --tenant $T
	need committed "delete $1"
}
ltag() { printf %s "$1" | sha256sum | cut -c1-32; }
# nothing_runs WHY: no supervisor, no sandbox and no instance namespace on the node.
nothing_runs() {
	local s r n
	s=$(pgrep -fc 'nextgen supervise ')
	r=$(runsc --root /run/nextgen/runsc list 2>/dev/null | awk 'NR > 1' | wc -l | tr -d ' ')
	n=$(ip netns list 2>/dev/null | grep -c '^ng-')
	[ "$s" = 0 ] && [ "$r" = 0 ] && [ "$n" = 0 ] || fail "$1: $s supervisors, $r sandboxes, $n instance namespaces on the node, want none: $(runsc --root /run/nextgen/runsc list 2>&1 | tail -3)"
}
# refused NAME WORDS...: R0109, with each of WORDS in the view, and nothing running, watched
# for 3 s across the agent's restarts.
refused() {
	local n=$1 w i
	shift
	waitv 90 "$n" diagnosis.code R0109
	nx 0 view workload "$n" --tenant $T
	local view=$OUT
	for w in "the sandbox did not start" "no instance runs as root" "set the workload's user to a number other than 0" "$@"; do
		need "$w" "the view of $n"
	done
	case $view in *"ran as uid="*) fail "$n's output says its process ran: $view" ;; esac
	[ "$(vf "$n" ready)" != ready ] || fail "$n is ready"
	for i in 1 2 3 4 5 6; do
		nothing_runs "$n"
		sleep 0.5
	done
	say "$view" | grep -E 'R0109|did not start|node said' | head -3 | sed 's/^/  /'
}
# gone: wait up to 30 s until nothing runs (after a delete).
gone() {
	local end=$((SECONDS + 30))
	until [ "$(pgrep -fc 'nextgen supervise ')" = 0 ] && [ "$(ip netns list 2>/dev/null | grep -c '^ng-')" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the deleted workloads still run after 30 s"
		sleep 0.5
	done
}
seed_images() {
	local t m
	t=$(ltag "$BUSYBOX")
	mkdir -p "$CACHE"
	if grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$SHARED_CACHE/index.json" 2>/dev/null &&
		skopeo copy "oci:$SHARED_CACHE:$t" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
		say "image $BUSYBOX copied from the machine's shared cache into the run's cache"
	elif skopeo copy "docker://$BUSYBOX" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
		say "image $BUSYBOX pulled from Docker Hub into the run's cache"
	else
		m=mirror.gcr.io/library/${BUSYBOX#docker.io/library/}
		skopeo copy "docker://$m" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "copying $m: $(tail -2 "$WORK/pull.out")"
		say "image $BUSYBOX taken from $m into the run's cache, under Docker Hub's name"
	fi
	# Three images made from it, differing only in their config's User.
	for p in "user0 0" "root root" "name nobody"; do
		set -- $p
		umoci config --image "$CACHE:$t" --tag "$(ltag "nextgen.invalid/noroot-$1:1")" --config.user "$2" >"$WORK/umoci.out" 2>&1 ||
			fail "umoci config --config.user $2: $(tail -2 "$WORK/umoci.out")"
		say "image nextgen.invalid/noroot-$1:1 made in the run's cache: busybox 1.37 with USER $2"
	done
}

say "running on $(uname -s) $(uname -m); $(umoci --version); $(runsc --version 2>/dev/null | head -1)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"

step setup
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
seed_images
"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 120s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
URL="https://$(cat "$D/nextgen.tls-addr")"
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" >>"$A.out" 2>&1 &
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/no-root.sh"}}]}' $T >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root

step "NR.1 An image that declares no user, with no workload user"
put w "$BUSYBOX" -
refused w "the image declares no user, so its process would run as uid 0"
grep -q "^failed .*the image declares no user" "$A/log" || fail "the agent's log has no failed line for w with the node's words: $(tail -3 "$A/log")"
say "  the agent's log: $(grep '^failed .*the image declares no user' "$A/log" | tail -1 | cut -c1-170)"
nx any logs workload w --tenant $T
say "  logs workload w (exit $CODE): $(say "$OUT" | head -2 | tr '\n' ' ' | cut -c1-200)"
case $OUT in *"ran as uid="*) fail "w's output says its process ran: $OUT" ;; esac
say "PASS NR.1 an image that declares no user, with no workload user, is refused (R0109, the words name user and say the image declares none); nothing ran"
NPASS=$((NPASS + 1))

step "NR.2 The same workload with user \"1000\""
put w "$BUSYBOX" 1000
waitv 90 w outcome.state converged
waitv 30 w ready ready
nx 0 logs workload w --tenant $T
need "ran as uid=1000 gid=1000" "logs workload w"
say "$OUT" | sed 's/^/  /'
EFF=$(say "$OUT" | awk '$1 == "CapEff:" { print $2 }')
AMB=$(say "$OUT" | awk '$1 == "CapAmb:" { print $2 }')
# Measured, not chosen: umoci's three capabilities in every set, ambient included, so a
# process that is not root keeps them (plans/home-cluster.md, the build log's answer 4).
[ "$EFF" = 0000000020000420 ] && [ "$AMB" = 0000000020000420 ] || fail "w as uid 1000 holds CapEff $EFF, CapAmb $AMB, not umoci's three (0000000020000420): the build log's answer 4 is out of date"
say "PASS NR.2 the same workload with user \"1000\" runs as uid 1000; it holds CapEff $EFF (CAP_AUDIT_WRITE, CAP_KILL, CAP_NET_BIND_SERVICE)"
NPASS=$((NPASS + 1))
del w
gone

step "NR.3 USER 0, USER root, and workload users \"0\" and \"0:0\""
put u0 nextgen.invalid/noroot-user0:1 -
put uroot nextgen.invalid/noroot-root:1 -
put w0 "$BUSYBOX" 0
put w00 "$BUSYBOX" 0:0
refused u0 'the image declares user "0", which is uid 0'
refused uroot 'the image declares user "root", which is uid 0'
refused w0 "the workload's user \"0\" is uid 0"
refused w00 "the workload's user \"0:0\" is uid 0"
for n in u0 uroot w0 w00; do del $n; done
say "PASS NR.3 an image with USER 0 or USER root, and a workload with user \"0\" or \"0:0\", are refused the same way (R0109), each saying which; nothing ran"
NPASS=$((NPASS + 1))

step "NR.4 An image whose USER is a name; a workload with group 0"
put uname nextgen.invalid/noroot-name:1 -
put g0 "$BUSYBOX" 1000:0
waitv 90 uname ready ready
waitv 90 g0 ready ready
nx 0 logs workload uname --tenant $T
need "ran as uid=65534(nobody)" "logs workload uname"
say "  uname: $(say "$OUT" | grep 'ran as')"
nx 0 logs workload g0 --tenant $T
need "ran as uid=1000 gid=0(root)" "logs workload g0"
say "  g0: $(say "$OUT" | grep 'ran as')"
say "PASS NR.4 an image whose USER is the name nobody runs as 65534, read by umoci from the image's own /etc/passwd; user \"1000:0\" runs, group 0 allowed"
NPASS=$((NPASS + 1))

STEP=end
PASSED=1
say ""
say "no-root.sh: $NPASS of 4 passed"
