# Slice N2 of plans/two-tenants.md: tenants directly under the root share a node's CPU equally
# (decision 13). Sourced by scripts/two-tenants.sh after its setup (see its header).
#
# rows: res.cpu=N2.1
#
#   scripts/two-tenants.sh                                   # the fake node part only
#   . ../local.env; TWO_TENANTS_SSH="ssh -F CONFIG HOST" TWO_TENANTS_FILES=80 scripts/two-tenants.sh
#   TWO_TENANTS_LINUX_BIN=PATH ...   run this Linux binary on the machine instead of building one
#
# Two parts.
#
# On the frame's fake node, always (N2.0): the control plane sends each instance its tenant path
# below the root at node protocol 14: ["a"] for a workload of tenant a, ["a","n2-x"] for one of
# a's tenant n2-x, ["b"] for b's, and none for the root's. That a session below 14 is sent no
# tenant is scripts/release-10-shapes.sh's step 6, with a fake node held to 13.
#
# On a test machine named in TWO_TENANTS_SSH (N2.1 to N2.3); without one the file says so and
# exits 2 ("not run here"), so the row stays a gap. TWO_TENANTS_SSH is the command that runs a
# shell on the machine (root or passwordless sudo, Linux with cgroup v2, runsc, skopeo and umoci,
# as scripts/stage4-vm.sh install leaves it). It is never the standing install: the inside part
# refuses on a machine marked live (/etc/nextgen/live) or where a nextgen server or agent runs.
# On the laptop the file builds the Linux binary, copies it and itself to
# /var/tmp/nextgen-two-tenants-cpu on the machine, and runs itself there as root with
# TWO_TENANTS_INSIDE=1: a server and an agent on that machine. Its PASS lines are printed here
# through the frame's helpers; every other line is indented. The folder is removed after a pass
# and kept after a failure; the machine's link, cgroup and /run/nextgen are put back as they
# were found.
#
# What it runs, all written by the owner: in tenant a one workload n2-a that keeps every CPU of
# the machine busy (one shell loop for each CPU); in tenant b eight workloads n2-b1 to n2-b8,
# idle (sleep) or busy as a. A share is measured from the cgroups: each execution's cgroup's
# cpu.stat usage_usec over the window, divided by the machine's CPUs times the window. The node's
# own busy time over the same window, from /proc/stat, is printed beside it, with the part of it
# that the executions' cgroups account for, so a sandbox process outside its cgroup would show.
#
#   N2.2  b's eight idle: a's instance alone, over 10 s.
#   N2.1  b's eight busy: a's instance over 30 s, between 40% and 60% of the node's CPU.
#         Then, measured once and printed: b with four busy and four idle, over 30 s.
#   N2.3  every workload removed, the agent restarted offering protocol versions up to 12 only
#         (the test hook NEXTGEN_TEST_PROTOCOL_MAX), a's one and b's eight busy again: each
#         execution's cgroup is directly under the node's, as before protocol 14, with no
#         tenant's group, and both tenants' instances run; a's share is printed. (runsc turns
#         on every controller in each cgroup above an execution's, so before protocol 14 too
#         the cpu controller is on and each execution has an equal weight: the node's CPU is
#         shared by execution.)

N2IMAGE=docker.io/library/busybox:1.37

if [ "${TWO_TENANTS_INSIDE:-0}" != 1 ]; then
	# ---- on the laptop, sourced by the frame ----
	step "N2.0 Each instance's tenant path, as the frame's fake node is sent it (protocol 14)"
	n2wl() { printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s"}}]}' "$1" "$N2IMAGE"; }
	put_json n2-tenant '{"changes":[{"op":"put","kind":"tenant","name":"n2-x","fields":{"description":"made by 80-cpu.sh"}}]}' >/dev/null
	nx 0 apply -f "$WORK/n2-tenant.json" --tenant a
	need committed "tenant a/n2-x"
	put_json n2-root "$(n2wl n2-root)" >/dev/null
	nx 0 apply -f "$WORK/n2-root.json" --tenant root
	need committed "n2-root in the root"
	put_json n2-a "$(n2wl n2-a)" >/dev/null
	as "$WRITER_a" 0 apply -f "$WORK/n2-a.json" --tenant a
	need committed "n2-a in a"
	put_json n2-b "$(n2wl n2-b)" >/dev/null
	as "$WRITER_b" 0 apply -f "$WORK/n2-b.json" --tenant b
	need committed "n2-b in b"
	put_json n2-ax "$(n2wl n2-ax)" >/dev/null
	nx 0 apply -f "$WORK/n2-ax.json" --tenant a/n2-x
	need committed "n2-ax in a/n2-x"
	# tenants_sent: each n2-* instance the fake node holds, with the tenant it was sent, one line
	# each: "n2-a/0 a", "n2-root/0 -".
	tenants_sent() {
		python3 -I -c 'import json, sys
for r in json.load(open(sys.argv[1]))["instances"]:
    a = r["assignment"]
    if a["workload_name"].startswith("n2-"):
        print(a["name"], "/".join(a.get("tenant") or []) or "-")' "$WORK/node/instances.json" 2>/dev/null | sort
	}
	want="n2-a/0 a
n2-ax/0 a/n2-x
n2-b/0 b
n2-root/0 -"
	end=$((SECONDS + 30))
	until [ "$(tenants_sent)" = "$want" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "after 30 s the fake node holds these n2 instances with these tenants: \"$(tenants_sent | tr '\n' ';')\", want \"$(say "$want" | tr '\n' ';')\""
		sleep 0.5
	done
	say "the fake node holds: $(tenants_sent | tr '\n' ';' | sed 's/;$//; s/;/; /g')"
	pass N2.0 "the control plane sends each instance its tenant path below the root at node protocol 14, as the frame's fake node holds it: [\"a\"] for a's n2-a, [\"a\",\"n2-x\"] for a's tenant n2-x's n2-ax, [\"b\"] for b's n2-b, and none for the root's n2-root"

	if [ -z "${TWO_TENANTS_SSH:-}" ]; then
		say "80-cpu.sh: TWO_TENANTS_SSH is not set: no test machine, so the node steps (N2.1 to N2.3) are not run here"
		exit 2
	fi
	H=$TWO_TENANTS_SSH
	RD=/var/tmp/nextgen-two-tenants-cpu
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $($H uname -m 2>/dev/null) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) fail "the machine named by TWO_TENANTS_SSH does not answer, or is neither amd64 nor arm64" ;;
	esac
	BINL=${TWO_TENANTS_LINUX_BIN:-$WORK/nextgen-linux-$ARCH}
	if [ -z "${TWO_TENANTS_LINUX_BIN:-}" ]; then
		(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || fail "go build for linux/$ARCH"
	fi
	$H "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chmod 755 $RD $RD/bin && \$S chown -R \$(id -u) $RD" &&
		$H "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		$H "cat > $RD/80-cpu.sh" <"$DDIR/80-cpu.sh" || fail "copying to the machine"
	say "running the node steps on the machine named by TWO_TENANTS_SSH ($ARCH), in $RD"
	$H "$SU \$S env TWO_TENANTS_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD bash $RD/80-cpu.sh" 2>&1 |
		while IFS= read -r l; do
			case $l in
			"PASS N2."*)
				id=${l#PASS }
				id=${id%% *}
				pass "$id" "${l#PASS "$id" }"
				;;
			*) say "  | $l" ;;
			esac
		done
	rc=${PIPESTATUS[0]}
	if [ "$rc" = 0 ]; then
		$H "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
	else
		say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
		exit 1
	fi
	exit 0
fi

# ---- inside the machine, as root ----
set -u
say() { printf '%s\n' "$*"; }
pass() {
	local id=$1
	shift
	say "PASS $id $*"
}
[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] || { say "FAIL: needs Linux and root" >&2; exit 1; }
for t in runsc skopeo umoci nproc getconf; do
	command -v $t >/dev/null 2>&1 || { say "FAIL: needs $t (scripts/stage4-vm.sh install)" >&2; exit 1; }
done
[ -f /sys/fs/cgroup/cgroup.subtree_control ] || { say "FAIL: needs cgroup v2 at /sys/fs/cgroup" >&2; exit 1; }
pgrep -f 'nextgen.* (agent|server|gateway)' >/dev/null 2>&1 && { say "FAIL: a nextgen server, agent or gateway is running on this machine" >&2; exit 1; }
LINK0=present RUN0=present CG0=present
ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
[ -e /run/nextgen ] || RUN0=absent
[ -e /sys/fs/cgroup/nextgen ] || CG0=absent

IMAGE=$N2IMAGE
SHARED_CACHE=/var/tmp/nextgen-images
CGN=/sys/fs/cgroup/nextgen
NCPU=$(nproc)
HZ=$(getconf CLK_TCK)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/cpu.XXXXXX")
chmod 755 "$WORK"
BIN=$NEXTGEN CACHE=$WORK/images NODE=node-a
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP=setup PID="" NPID="" PASSED=0 OUT="" CODE=0
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	[ -f "$A/log" ] && say "the agent's last lines: $(tail -5 "$A/log" | tr '\n' '|')" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p g
	for p in $NPID $PID; do kill -TERM "$p" 2>/dev/null; done
	sleep 0.5
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	"$BIN" agent clean 2>&1 | tail -1
	for g in "$CGN"/root "$CGN"/tenant-*; do [ -d "$g" ] && rmdir "$g" 2>/dev/null; done
	[ "$CG0" = absent ] && rmdir "$CGN" 2>/dev/null
	[ "$CG0" = present ] && mkdir -p "$CGN"
	[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
	if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
		umount /run/nextgen/secrets 2>/dev/null
		umount /run/nextgen/runsc/null-netns 2>/dev/null
		rm -rf --one-file-system /run/nextgen/runsc /run/nextgen/gateway.sock
		find /run/nextgen -depth -type d -empty -delete 2>/dev/null
		[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
	fi
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_root "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
need() { case $OUT in *"$1"*) return 0 ;; esac; fail "${2:-output} lacks \"$1\": $OUT"; }
vf() { nx 0 view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
eid() { printf '%s-%010d' "$(vf "$1" "$2" instance.id)" "$(vf "$1" "$2" instance.generation)"; }

say "running on $(uname -s) $(uname -m), $NCPU CPUs, $(runsc --version 2>&1 | head -1); the root cgroup hands down: $(cat /sys/fs/cgroup/cgroup.subtree_control)"
say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"

# The image: busybox 1.37, from the machine's shared cache when it is there, else pulled.
T=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
mkdir -p "$CACHE"
if grep -q "\"org.opencontainers.image.ref.name\":\"$T\"" "$SHARED_CACHE/index.json" 2>/dev/null &&
	skopeo copy "oci:$SHARED_CACHE:$T" "oci:$CACHE:$T" >"$WORK/pull.out" 2>&1; then
	say "image $IMAGE copied from the machine's shared cache"
elif skopeo copy "docker://$IMAGE" "oci:$CACHE:$T" >"$WORK/pull.out" 2>&1; then
	say "image $IMAGE pulled from Docker Hub"
else
	skopeo copy "docker://mirror.gcr.io/library/busybox:1.37" "oci:$CACHE:$T" >"$WORK/pull.out" 2>&1 || fail "copying busybox: $(tail -2 "$WORK/pull.out")"
	say "image $IMAGE taken from mirror.gcr.io"
fi

tok() {
	local o
	o=$("$BIN" token add --file "$TOK" "$@") || fail "token add $*: $o"
	o=$(printf '%s\n' "$o" | tail -1)
	[ -n "$o" ] || fail "token add $* printed no token"
	say "$o"
}
TOKEN_root=$(tok --person owner --role admin)
TOKEN_node=$(tok --node "$NODE")
mkdir -p "$D" "$A"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 120s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ] && [ -f "$D/nextgen.tls-addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
URL="https://$(cat "$D/nextgen.tls-addr")"
PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
# agent_up PROTOCOL: the agent, offering versions up to PROTOCOL ("" for its newest), and the
# version its session speaks, read from its log's "welcomed SESSION, protocol N".
welcomes() { if [ -f "$A/log" ]; then grep -c '^welcomed ' "$A/log"; else say 0; fi; }
agent_up() {
	local n0
	n0=$(welcomes)
	NEXTGEN_TOKEN=$TOKEN_node NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_PROTOCOL_MAX=$1 "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" \
		--image-cache "$CACHE" >>"$A.out" 2>&1 &
	NPID=$!
	i=0
	until [ "$(welcomes)" -gt "$n0" ]; do
		kill -0 "$NPID" 2>/dev/null || fail "the agent exited: $(tail -3 "$A.out")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the agent was not welcomed in 30 s: $(tail -3 "$A.out")"
		sleep 0.1
	done
	SESSION=$(grep '^welcomed ' "$A/log" | tail -1)
}
agent_down() {
	kill -TERM "$NPID" 2>/dev/null
	wait "$NPID" 2>/dev/null
	NPID=""
}

printf '{"changes":[{"op":"put","kind":"tenant","name":"a","fields":{"description":"made by 80-cpu.sh"}},{"op":"put","kind":"tenant","name":"b","fields":{"description":"made by 80-cpu.sh"}}]}' >"$WORK/tenants.json"
nx 0 apply -f "$WORK/tenants.json" --tenant root
need committed "the tenants"

# The workloads. busy keeps every CPU of the machine busy: one shell loop for each, as many as
# nproc says here (gVisor shows the sandbox the same CPUs). idle sleeps.
BUSY="i=0; while [ \$i -lt $NCPU ]; do (while :; do :; done) & i=\$((i + 1)); done; wait"
IDLE="exec sleep 100000"
wl() { # wl NAME COMMAND: one workload's change
	printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","user":"1000","memory":"128Mi","stop_grace":"1s","command":["sh","-c","%s"]}}' "$1" "$IMAGE" "$2"
}
# apply_b HOW...: b's eight workloads, n2-bK running the K-th word (busy or idle; the last word
# repeats).
apply_b() {
	local k=1 how ch="" w
	for k in 1 2 3 4 5 6 7 8; do
		[ $# -gt 1 ] && { how=$1; shift; } || how=$1
		if [ "$how" = busy ]; then w=$BUSY; else w=$IDLE; fi
		ch="$ch${ch:+,}$(wl "n2-b$k" "$w")"
	done
	printf '{"changes":[%s]}' "$ch" >"$WORK/b.json"
	nx 0 apply -f "$WORK/b.json" --tenant b
	case $OUT in *committed* | *"nothing to change"* | *"no change"*) ;; *) fail "apply b's workloads: $OUT" ;; esac
}
apply_a() {
	printf '{"changes":[%s]}' "$(wl n2-a "$BUSY")" >"$WORK/a.json"
	nx 0 apply -f "$WORK/a.json" --tenant a
	need committed "apply a's n2-a"
}
# ready TENANT NAME GENERATION: the workload's instance is ready at that generation or a later one.
ready() {
	local end=$((SECONDS + 180)) r g
	while :; do
		r=$(vf "$1" "$2" ready)
		g=$(vf "$1" "$2" instance.generation)
		[ "$r" = ready ] && [ "${g:-0}" -ge "$3" ] && return 0
		[ "$SECONDS" -ge "$end" ] && { nx any view workload "$2" --tenant "$1"; fail "$1's $2 is not ready at generation $3 after 180 s (ready \"$r\", generation \"$g\"): $(say "$OUT" | head -14)"; }
		sleep 0.5
	done
}
gen() { vf "$1" "$2" instance.generation; }
# cgof TENANT NAME: the cgroup directory of the workload's current execution, under a group or not.
cgof() {
	local e g
	e=$(eid "$1" "$2")
	[ -d "$CGN/$e" ] && { say "$CGN/$e"; return 0; }
	for g in "$CGN"/*/; do
		[ -d "$g$e" ] && { say "${g%/}/$e"; return 0; }
	done
	fail "no cgroup for $1's $2 ($e) under $CGN: $(find "$CGN" -maxdepth 2 -type d | tr '\n' ' ')"
}
usec() { awk '$1 == "usage_usec" { print $2 }' "$1/cpu.stat"; }
sumusec() { local d s=0; for d in "$@"; do s=$((s + $(usec "$d"))); done; say "$s"; }
pct() { awk -v u="$1" -v t="$2" -v n="$NCPU" 'BEGIN { printf "%.1f", 100 * u / (t * 1000000 * n) }'; }
# measure SECS BWORKLOADS...: each tenant's share of the node's CPU over SECS seconds, from the
# cgroups of a's n2-a and of the b workloads named: SHARE_a, SHARE_b, BUSY_node (the node's busy
# time from /proc/stat) and OURS (the part of the node's busy time the nextgen cgroup accounts
# for), each a percentage.
measure() {
	local s=$1 w da db="" t0 t1 a0 a1 b0 b1 n0 n1 p0 p1
	shift
	da=$(cgof a n2-a)
	for w in "$@"; do db="$db $(cgof b "$w")"; done
	t0=$(awk '{ print $1 }' /proc/uptime)
	p0=$(awk '/^cpu / { print $2 + $3 + $4 + $7 + $8 + $9 }' /proc/stat)
	a0=$(usec "$da") b0=$(sumusec $db) n0=$(usec "$CGN")
	sleep "$s"
	t1=$(awk '{ print $1 }' /proc/uptime)
	p1=$(awk '/^cpu / { print $2 + $3 + $4 + $7 + $8 + $9 }' /proc/stat)
	a1=$(usec "$da") b1=$(sumusec $db) n1=$(usec "$CGN")
	T=$(awk -v a="$t0" -v b="$t1" 'BEGIN { printf "%.2f", b - a }')
	SHARE_a=$(pct $((a1 - a0)) "$T")
	SHARE_b=$(pct $((b1 - b0)) "$T")
	BUSY_node=$(awk -v j=$((p1 - p0)) -v hz="$HZ" -v t="$T" -v n="$NCPU" 'BEGIN { printf "%.1f", 100 * j / hz / (t * n) }')
	OURS=$(awk -v u=$((n1 - n0)) -v j=$((p1 - p0)) -v hz="$HZ" 'BEGIN { if (j == 0) print "0"; else printf "%.1f", 100 * (u / 1000000) / (j / hz) }')
	say "over $T s on $NCPU CPUs: a's n2-a ${SHARE_a}%, b's $# workloads ${SHARE_b}% of the node's CPU; the node busy ${BUSY_node}%, of which the nextgen cgroup accounts for ${OURS}%"
}
# layout: where each execution's cgroup is, the controllers each level hands down, and the cpu
# weights.
layout() {
	local g e w=""
	say "cgroups under $CGN: $(cd "$CGN" && find . -mindepth 1 -maxdepth 2 -type d | sed 's|^\./||' | sed -E 's/[0-9a-f]{8}-[0-9a-f-]{27}-[0-9]{10}/<execution>/' | sort | uniq -c | awk '{ printf "%s%s x%s", (NR > 1 ? ", " : ""), $2, $1 }')"
	say "  $CGN hands down \"$(cat "$CGN/cgroup.subtree_control")\""
	for g in "$CGN"/root "$CGN"/tenant-*; do
		[ -d "$g" ] || continue
		say "  $(basename "$g"): cpu.weight $(cat "$g/cpu.weight" 2>/dev/null || say none), hands down \"$(cat "$g/cgroup.subtree_control")\""
	done
	for e in $(find "$CGN" -mindepth 1 -maxdepth 2 -type d | grep -E '/[0-9a-f]{8}-[0-9a-f-]{27}-[0-9]{10}$'); do
		w="$w $(cat "$e/cpu.weight" 2>/dev/null || say none)"
	done
	say "  each execution's cpu.weight:$(printf '%s\n' $w | sort | uniq -c | awk '{ printf " %s x%s", $2, $1 }')"
}
# outside TENANT NAME: the processes on the machine whose command line names the execution and
# which are not in its cgroup, and the number in it.
outside() {
	local d e p cg rel n out=""
	d=$(cgof "$1" "$2")
	e=$(basename "$d")
	rel=${d#/sys/fs/cgroup}
	n=$(cat "$d/cgroup.procs" | wc -l)
	for p in $(pgrep -f -- "$e"); do
		cg=$(sed -n 's/^0:://p' "/proc/$p/cgroup" 2>/dev/null)
		[ "$cg" = "$rel" ] && continue
		out="$out $(cat "/proc/$p/comm" 2>/dev/null)@${cg:-gone}"
	done
	say "$1's $2: $n processes in its cgroup $rel$(find "$d" -mindepth 1 -type d | head -1 | sed 's/^/, a cgroup below it: /'); processes naming it outside that cgroup:${out:- none}"
}

# ======================================================================================
step "Protocol 14 or above: the agent at its newest version"
agent_up ""
say "the agent: $SESSION"
case $SESSION in *", protocol 14" | *", protocol 15" | *", protocol 16" | *", protocol 17") ;; *) fail "the agent's session does not speak protocol 14 or above: $SESSION" ;; esac

step "N2.2 With b idle, a's instance uses every CPU"
apply_b idle
apply_a
for k in 1 2 3 4 5 6 7 8; do ready b "n2-b$k" 1; done
ready a n2-a 1
layout
grep -q '^tenants do not share' "$A/log" && say "the agent logged: $(grep '^tenants do not share' "$A/log" | head -1)"
sleep 2
measure 10 n2-b1 n2-b2 n2-b3 n2-b4 n2-b5 n2-b6 n2-b7 n2-b8
IDLE_a=$SHARE_a IDLE_b=$SHARE_b IDLE_T=$T
outside a n2-a
awk -v s="$SHARE_a" 'BEGIN { exit !(s >= 90) }' ||
	fail "with b's eight instances idle, a's instance got ${SHARE_a}% of the node's CPU over $T s, want at least 90% (every CPU)"
pass N2.2 "with b idle, a's instance uses every CPU (${SHARE_a}% of the node's $NCPU CPUs over $T s, b's eight idle instances ${SHARE_b}%)"

step "N2.1 b runs eight busy instances and a runs one"
G1=$(gen b n2-b1)
apply_b busy
for k in 1 2 3 4 5 6 7 8; do ready b "n2-b$k" $((G1 + 1)); done
layout
sleep 3
measure 30 n2-b1 n2-b2 n2-b3 n2-b4 n2-b5 n2-b6 n2-b7 n2-b8
outside a n2-a
outside b n2-b1
S81_a=$SHARE_a S81_b=$SHARE_b S81_T=$T S81_busy=$BUSY_node S81_ours=$OURS
awk -v s="$SHARE_a" 'BEGIN { exit !(s >= 40 && s <= 60) }' ||
	fail "b runs eight busy instances and a one: a's instance got ${SHARE_a}% of the node's CPU over $T s, want between 40% and 60% (b's ${SHARE_b}%)"
# The share is the groups' (the layout is checked after the share, so that a node without them
# fails on the figure).
case $(cgof a n2-a) in "$CGN/tenant-a/"*) ;; *) fail "a's execution is not under the group tenant-a: $(cgof a n2-a)" ;; esac
for k in 1 2 3 4 5 6 7 8; do
	case $(cgof b "n2-b$k") in "$CGN/tenant-b/"*) ;; *) fail "b's n2-b$k is not under the group tenant-b: $(cgof b "n2-b$k")" ;; esac
done
pass N2.1 "b runs eight busy instances and a runs one: over 30 s a's instance gets between 40% and 60% of the node's CPU (${SHARE_a}% over $T s; b's eight ${SHARE_b}%; the node busy ${BUSY_node}%, of which the nextgen cgroup accounts for ${OURS}%)"

step "Measured once: b runs four busy instances and four idle, a runs one"
G5=$(gen b n2-b5)
apply_b busy busy busy busy idle
for k in 5 6 7 8; do ready b "n2-b$k" $((G5 + 1)); done
sleep 3
measure 30 n2-b1 n2-b2 n2-b3 n2-b4
S41_a=$SHARE_a S41_b=$SHARE_b S41_T=$T
say "MEASURED a with one busy instance, b with four busy (and four idle): over $T s a's ${SHARE_a}%, b's four ${SHARE_b}% of the node's $NCPU CPUs; the node busy ${BUSY_node}%, the nextgen cgroup ${OURS}% of that"

# ======================================================================================
step "N2.3 An agent at protocol 12 runs both tenants as before"
ch=""
for k in 1 2 3 4 5 6 7 8; do ch="$ch,{\"op\":\"delete\",\"kind\":\"workload\",\"name\":\"n2-b$k\"}"; done
printf '{"changes":[%s]}' "${ch#,}" >"$WORK/del-b.json"
printf '{"changes":[{"op":"delete","kind":"workload","name":"n2-a"}]}' >"$WORK/del-a.json"
nx 0 apply -f "$WORK/del-b.json" --tenant b
need committed "delete b's workloads"
nx 0 apply -f "$WORK/del-a.json" --tenant a
need committed "delete a's n2-a"
end=$((SECONDS + 60))
until [ -z "$(find "$CGN" -mindepth 1 -type d 2>/dev/null)" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "60 s after every workload was deleted, cgroups remain under $CGN: $(find "$CGN" -mindepth 1 -type d | tr '\n' ' ')"
	sleep 0.5
done
say "every workload deleted: no cgroup is left under $CGN, the tenants' groups gone with their last execution"
agent_down
# The node as a release before protocol 14 finds it: no nextgen cgroup, so none of what the
# groups turned on is left. The agent makes it again at its first execution.
rmdir "$CGN" || fail "rmdir $CGN"
agent_up 12
say "the agent, restarted on its directory with NEXTGEN_TEST_PROTOCOL_MAX=12: $SESSION"
case $SESSION in *", protocol 12") ;; *) fail "the agent's session does not speak protocol 12: $SESSION" ;; esac
apply_b busy
apply_a
for k in 1 2 3 4 5 6 7 8; do ready b "n2-b$k" 1; done
ready a n2-a 1
layout
ok=1
for w in a:n2-a b:n2-b1 b:n2-b8; do
	d=$(cgof "${w%%:*}" "${w#*:}")
	[ "$(dirname "$d")" = "$CGN" ] || { say "${w%%:*}'s ${w#*:} is in $d, not directly under $CGN"; ok=0; }
done
ls -d "$CGN"/root "$CGN"/tenant-* >/dev/null 2>&1 && { say "a tenant's group exists at protocol 12: $(ls -d "$CGN"/root "$CGN"/tenant-* 2>/dev/null | tr '\n' ' ')"; ok=0; }
# The agent turns no cpu controller on below 14; runsc turns on every controller in each cgroup
# above an execution's, as the layout line shows, so each execution has its own equal weight.
[ $ok = 1 ] || fail "at protocol 12 the layout is not the one before protocol 14"
sleep 3
measure 30 n2-b1 n2-b2 n2-b3 n2-b4 n2-b5 n2-b6 n2-b7 n2-b8
outside a n2-a
pass N2.3 "an agent at protocol 12 runs both tenants as before (a's one and b's eight instances ready, each execution's cgroup directly under the node's, no tenant's group; with b's eight busy, a's instance got ${SHARE_a}% of the node's CPU over $T s and b's ${SHARE_b}%, against ${S81_a}% with the groups: before protocol 14 the node's CPU is shared by execution)"

STEP=end
say ""
say "80-cpu.sh: the figures: b idle: a ${IDLE_a}% over ${IDLE_T} s; eight busy: a ${S81_a}%, b ${S81_b}% over ${S81_T} s; four busy: a ${S41_a}%, b ${S41_b}% over ${S41_T} s; at protocol 12, eight busy: a ${SHARE_a}%, b ${SHARE_b}% over ${T} s"
PASSED=1
say "80-cpu.sh: the node steps passed"
