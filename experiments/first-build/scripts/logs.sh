#!/usr/bin/env bash
# logs.sh: a workload's output through the API (plans/home-cluster.md, 1.1, and "Build log:
# 1.1"). `nextgen logs workload NAME` asks the workload's node over its open session for part
# of one execution's output (node protocol version 11) and prints it; nothing is stored. It
# shows the tail of a running workload, a follow that ends when the workload is deleted, the
# output of a generation that failed after the next one started, the refusal of another
# tenant's token, the answer while the node is away, the 1 MiB bound and the server's memory
# with 10 MiB of output, and that a thousand reads leave the store's index where it was. On a
# real node, a follow slower than the output: every line it gets in order, and "lost: N bytes"
# at each gap. Then the bounds (a request over the cap, one follow per person and workload, a
# reader that stops reading), a held workload, and an agent of the earlier protocol version.
#
#   scripts/logs.sh                                   # fake node steps; real steps if LOGS_SSH is set
#   . ../local.env; LOGS_SSH=$MICROVM_SSH scripts/logs.sh
#   LOGS_OLD_NEXTGEN=PATH scripts/logs.sh             # also a binary of node protocol version 10
#
# The fake node steps run on this machine with `nextgen fake run`, whose output is computed from
# each execution's behaviour (print:D, bulk:M, exit:N). With LOGS_SSH naming a machine (root
# or passwordless sudo, Linux with runsc), the script builds the Linux binary, copies it and
# itself to /var/tmp/nextgen-logs there, and runs the real steps as root with a server and an
# agent on that machine and busybox processes in sandboxes; it removes that folder after a
# pass. Without LOGS_SSH it prints SKIP for the real steps. No volume is used. It refuses on a
# machine marked live (/etc/nextgen/live) or where a nextgen server or agent runs, and it never
# creates, starts or stops a machine. Its image goes into its own cache; when Docker Hub refuses
# the pull, or LOGS_IMAGE_MIRROR=1, the same image is copied from mirror.gcr.io.
#
# LOGS_OLD_NEXTGEN, when set, is a nextgen binary built from a tree of node protocol version 10
# (release 7 before this slice): its fake node against this server gets the degraded answer,
# and this fake node against its server is refused S0105. Without it, the earlier agent is
# played by this fake node offering only version 10 with version 10's pinned schema.
#
# It needs bash 3.2, perl or GNU date for millisecond times, and no jq or curl; it prints each
# step's result and on any failure prints the step and exits 1. Every server runs with the test
# hooks, and an undeclared read by a controller (C0101) fails the script.
#
# What it relies on from nextgen:
#   - `logs workload NAME --tenant T [--generation G] [--tail N] [--follow] [--bytes B]`: the
#     output on stdout; on stderr the head ("workload W in T: instance I on node N, generation
#     G, STATE"), "B bytes of H held by node N for generation G[, which has ended]", "end: WHY"
#     and "lost: N bytes ..." for a follow, "the workload is held: ...", and for a node that
#     cannot be asked "node N is away: ..." or "... carries no output ...", "now: ...",
#     "diagnosis: ..." or "no diagnosis is open", and "the last lines the node reported:"; a
#     hidden --repeat N prints "N reads, B bytes in all";
#   - `status --field last`, `--field output_requests`, `--field output_bytes_peak`,
#     `--field sessions_open`, `--field undeclared_reads`;
#   - `view workload NAME --field` instance.generation, instance.state, outcome.state,
#     diagnosis.code;
#   - the fake node's behaviours print:D ("line N", ten digits, every D) and bulk:M (M MiB of
#     64-byte lines), and its first line "fake node: instance NAME generation G".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-all}
case $MODE in all | fake | node) ;; *)
	echo "usage: scripts/logs.sh [fake | node]" >&2
	exit 2
	;;
esac
CACHE=${STAGE4_IMAGE_CACHE:-/var/tmp/nextgen-images}
IMAGE=docker.io/library/busybox:1.37
say() { printf '%s\n' "$*"; }

if [ "$MODE" = all ]; then
	bash "$0" fake || exit 1
	if [ -z "${LOGS_SSH:-}" ]; then
		say ""
		say "SKIP the real steps (1.1.1 to 1.1.7, held, drain on a node): LOGS_SSH is not set"
		exit 0
	fi
	H=$LOGS_SSH
	RD=/var/tmp/nextgen-logs
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6"
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $(ssh $SSHO "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) say "FAIL: the machine does not answer ssh, or is neither amd64 nor arm64" >&2; exit 1 ;;
	esac
	BINL=$ROOT/bin/nextgen-logs-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	ssh $SSHO "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chown -R \$(id -u) $RD" &&
		ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		ssh $SSHO "$H" "cat > $RD/logs.sh" <"$ROOT/scripts/logs.sh" || { say "FAIL: copying to the machine" >&2; exit 1; }
	ssh $SSHO "$H" "$SU \$S env LOGS_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD STAGE4_IMAGE_CACHE=$RD/images LOGS_IMAGE_MIRROR=${LOGS_IMAGE_MIRROR:-0} bash $RD/logs.sh node"
	rc=$?
	if [ $rc = 0 ]; then
		ssh $SSHO "$H" "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
	else
		say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
	fi
	exit $rc
fi

if [ "$MODE" = node ]; then
	[ "${LOGS_INSIDE:-0}" = 1 ] || { say "FAIL: node mode runs on the machine; run scripts/logs.sh with LOGS_SSH set" >&2; exit 1; }
	[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
	[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc >/dev/null 2>&1 || { say "FAIL: needs Linux, root and runsc" >&2; exit 1; }
	pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }
	LINK0=present RUN0=present CG0=present
	ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
	[ -e /run/nextgen ] || RUN0=absent
	[ -e /sys/fs/cgroup/nextgen ] || CG0=absent
fi

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/logs.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
NODE=fake-a SCALE=10
[ "$MODE" = node ] && NODE=node-a SCALE=1
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP="" PID="" NPID="" FPIDS="" PASSED=0 OUT="" CODE=0 N=0 TOTAL=0
step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p
	for p in $FPIDS; do kill -CONT "$p" 2>/dev/null; kill -9 "$p" 2>/dev/null; done
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	if [ "$MODE" = node ]; then
		"$BIN" agent clean 2>&1 | tail -1
		umount /run/nextgen/secrets 2>/dev/null # the agent's ramfs: leave the machine as it was found
		[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
		[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null
		if [ "$RUN0" = absent ] && [ -d /run/nextgen ]; then
			umount /run/nextgen/runsc/null-netns 2>/dev/null
			rm -rf --one-file-system /run/nextgen/runsc
			find /run/nextgen -depth -type d -empty -delete 2>/dev/null
			[ -e /run/nextgen ] && say "left under /run/nextgen: $(find /run/nextgen | head -5 | tr '\n' ' ')"
		fi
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
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
vf() { nx 0 view workload "$1" --tenant logs --field "$2"; say "$OUT"; }
fig() { nx 0 status --field "$1"; say "$OUT"; }
# waitv SECS NAME FIELD WANT: until the view's field reads WANT.
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\""
		sleep 0.2
	done
}
# lg WANT NAME ARGS...: nextgen logs workload NAME with $LTOKEN (the owner's by default): stdout
# in $WORK/lg.out, stderr in $WORK/lg.err and in OUT.
lg() {
	local want=$1
	shift
	NEXTGEN_TOKEN=${LTOKEN:-$TOKEN_owner} "$BIN" logs workload "$@" --dir "$D" >"$WORK/lg.out" 2>"$WORK/lg.err"
	CODE=$?
	OUT=$(cat "$WORK/lg.err")
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen logs workload $* exited $CODE, want $want: $OUT $(head -c 300 "$WORK/lg.out")"
}
# lines: the numbers of the "line N" lines of a file, one a line, without leading zeros.
lines() { sed -n 's/^line 0*\([0-9][0-9]*\)$/\1/p' "$1"; }
# summary: "B H" from the stderr line "B bytes of H held by node ...".
summary() { sed -n 's/^\([0-9][0-9]*\) bytes of \([0-9][0-9]*\) held by node .*/\1 \2/p' "$WORK/lg.err" | tail -1; }
now_ms() {
	local t
	t=$(date +%s%3N 2>/dev/null)
	case $t in *[!0-9]* | "") perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000' ;; *) say "$t" ;; esac
}
rss_kb() { ps -o rss= -p "$1" | tr -d ' '; }
js() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/^/"/; s/$/"/'; }
# put NAME HOLD: apply the declaration of one workload of tenant logs; on a real node, with its
# busybox command. HOLD is none or recovering.
put() {
	local name=$1 hold=$2 cmd="" extra=""
	if [ "$MODE" = node ]; then
		case $name in
		tick | paused) cmd='i=0; while :; do i=$((i + 1)); echo "line $i"; sleep 1; done' ;;
		marker) cmd='echo "marker $(date +%s)-$RANDOM$RANDOM"; exit 1' ;; # busybox date has no %N
		big) cmd='yes 0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789 | head -c 10485760; sleep 100000' ;;
		# lag: after a pause, 300,000 lines (about 33 MB, far past the 8 MiB the node holds) as
		# fast as it can, then THE END. A line, "line N PAD N", is 96 bytes and twice the digits
		# of N: the number at both ends, so two pieces of lines joined at a gap never read whole.
		lag) cmd="sleep $LAG_PAUSE; awk 'BEGIN { for (i = 1; i <= 300000; i++) print \"line \" i \" $PAD \" i; print \"THE END\"; fflush() }'; sleep 100000" ;;
		esac
		extra=",\"command\":[\"sh\",\"-c\",$(js "$cmd")]"
	fi
	printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","user":"1000","lifecycle":"service","hold":"%s","env":{},"stop_grace":"2s"%s}}]}' \
		"$name" "$IMAGE" "$hold" "$extra" >"$WORK/$name.json"
	nx 0 apply -f "$WORK/$name.json" --tenant logs
	need committed "apply $name"
}
del() {
	printf '{"changes":[{"op":"delete","kind":"workload","name":"%s"}]}' "$1" >"$WORK/del-$1.json"
	nx 0 apply -f "$WORK/del-$1.json" --tenant logs
	need committed "delete $1"
}
seed_image() {
	local t m
	t=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
	grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$CACHE/index.json" 2>/dev/null && { say "image $IMAGE is in the cache"; return 0; }
	mkdir -p "$CACHE"
	if [ "${LOGS_IMAGE_MIRROR:-0}" != 1 ]; then
		if skopeo copy "docker://$IMAGE" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
			say "image $IMAGE pulled from Docker Hub into the run's cache"
			return 0
		fi
		say "Docker Hub refused $IMAGE: $(tail -1 "$WORK/pull.out" | cut -c1-160)"
	fi
	m=mirror.gcr.io/library/${IMAGE#docker.io/library/}
	skopeo copy "docker://$m" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "copying $m: $(tail -2 "$WORK/pull.out")"
	say "image $IMAGE taken from $m into the run's cache, under Docker Hub's name"
}
# node_up [BIN] [FLAGS]: start the node: the agent on a real node, else the fake node, with BIN
# (this binary by default) and extra flags.
SCRIPT="tick=print:1s,paused=print:1s,flood=print:10us,marker=exit:1,big=bulk:10"
node_up() {
	local b=${1:-$BIN}
	shift
	if [ "$MODE" = node ]; then
		NEXTGEN_TOKEN="$TOKEN_node" "$b" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" >>"$A.out" 2>&1 &
	else
		NEXTGEN_TOKEN="$TOKEN_node" "$b" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
			--script "$SCRIPT" --time-scale "$SCALE" "$@" >>"$A.out" 2>&1 &
	fi
	NPID=$!
}
node_down() {
	kill -TERM "$NPID" 2>/dev/null
	wait "$NPID" 2>/dev/null
	NPID=""
	sessions 0
}
# lost FILE FROM: the last line of the node's log after its first FROM lines that says a
# session was lost, or nothing.
lost() { tail -n +$(($2 + 1)) "$1" | grep 'connection lost' | tail -1; }
# sessions WANT: until the server counts WANT open sessions.
sessions() {
	local end=$((SECONDS + 30))
	until [ "$(fig sessions_open)" = "$1" ]; do
		[ "$SECONDS" -ge "$end" ] && fail "sessions_open is $(fig sessions_open) after 30 s, want $1: $(tail -3 "$A.out")"
		sleep 0.2
	done
}
# follow NAME OUTFILE: a follow in the background; its pid in FPID.
follow() {
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" logs workload "$1" --tenant logs --follow --dir "$D" >"$2.out" 2>"$2.err" &
	FPID=$!
	FPIDS="$FPIDS $FPID"
}
# slow FILE: append stdin to FILE one read of at most 64 KiB at a time, ten reads a second at
# most: a reader that falls behind a workload that prints without pause. It waits for no full
# block, so the last bytes reach FILE when they come.
PAD=0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567
LAG_PAUSE=8
slow() {
	local n
	while :; do
		n=$(dd bs=65536 count=1 2>/dev/null | tee -a "$1" | wc -c)
		[ "$n" -gt 0 ] || return 0
		sleep 0.1
	done
}
# first_read FILE: until the follow has printed its first read's summary.
first_read() {
	local end=$((SECONDS + 20))
	until grep -q ' bytes of .* held by node ' "$1.err"; do
		[ "$SECONDS" -ge "$end" ] && fail "the follow printed no first read: $(cat "$1.err")"
		sleep 0.1
	done
}

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), mode $MODE"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"

STEP=setup
if [ "$MODE" = node ]; then
	say "agent clean: $("$BIN" agent clean 2>&1 | tail -1)"
	seed_image
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen-tls 127.0.0.1:0 --progress-deadline 60s >>"$D.out" 2>>"$D.err" &
else
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
fi
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
if [ "$MODE" = node ]; then
	URL="https://$(cat "$D/nextgen.tls-addr")"
	PIN=$("$BIN" authority --dir "$D" --secret-key "$D.secrets.key") || fail "nextgen authority: $PIN"
fi
node_up
printf '{"changes":[{"op":"put","kind":"tenant","name":"logs","fields":{"description":"made by scripts/logs.sh"}},{"op":"put","kind":"tenant","name":"other","fields":{"description":"made by scripts/logs.sh"}}]}' >"$WORK/tenants.json"
nx 0 apply -f "$WORK/tenants.json" --tenant root
# A person whose token holds in tenant other only.
TOKEN_other=$("$BIN" token add --file "$TOK" --person stranger --role admin --tenant other | tail -1)
[ -n "$TOKEN_other" ] || fail "token add --tenant other printed no token"
put tick none
put big none
waitv 120 tick outcome.state converged
waitv 120 big outcome.state converged
say "tick and big converged on $NODE"

step "1.1.1 The tail of a workload that prints a line a second"
end=$((SECONDS + 60))
until lg 0 tick --tenant logs --tail 10 && [ "$(lines "$WORK/lg.out" | wc -l)" -ge 7 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "tick printed fewer than 7 lines in 60 s: $(cat "$WORK/lg.out")"
	sleep 0.5
done
lg 0 tick --tenant logs --tail 5
say "$ nextgen logs workload tick --tenant logs --tail 5"
sed 's/^/   /' "$WORK/lg.out"
sed 's/^/   (stderr) /' "$WORK/lg.err"
[ "$(wc -l <"$WORK/lg.out" | tr -d ' ')" = 5 ] || fail "--tail 5 printed $(wc -l <"$WORK/lg.out" | tr -d ' ') lines"
[ "$(lines "$WORK/lg.out" | wc -l | tr -d ' ')" = 5 ] || fail "--tail 5 printed lines that are not \"line N\": $(cat "$WORK/lg.out")"
prev=""
for n in $(lines "$WORK/lg.out"); do
	[ -z "$prev" ] || [ "$n" = $((prev + 1)) ] || fail "the five lines are not in order, one after another: $(lines "$WORK/lg.out" | tr '\n' ' ')"
	prev=$n
done
LAST=$prev
need "held by node $NODE for generation 1" "the summary"
lg 0 tick --tenant logs --tail 1
NOW1=$(lines "$WORK/lg.out")
[ "$NOW1" -ge "$LAST" ] || fail "a read after the tail ends at line $NOW1, before the tail's last line $LAST"
say "1.1.1 five lines in order, the last line $LAST; a read right after ends at line $NOW1"
say "PASS 1.1.1 a workload that prints a line a second: logs --tail 5 prints five lines, the newest last"

step "1.1.4 A token of another tenant"
R0=$(fig output_requests)
LTOKEN=$TOKEN_other lg any tick --tenant logs
A1=$OUT C1=$CODE
[ "$C1" != 0 ] || fail "the token of tenant other read tick's output: $(head -c 200 "$WORK/lg.out")"
[ -s "$WORK/lg.out" ] && fail "the refusal printed output: $(head -c 200 "$WORK/lg.out")"
case $A1 in *"error[H0101]"*) ;; *) fail "the refusal is not H0101: $A1" ;; esac
case $A1 in *"line "* | *"fake node"* | *"bytes of"*) fail "the refusal names output: $A1" ;; esac
LTOKEN=$TOKEN_other lg any nosuch --tenant logs
[ "$OUT" = "$A1" ] || fail "the refusal differs from the answer for a workload that does not exist: \"$A1\" and \"$OUT\""
R1=$(fig output_requests)
[ "$R1" = "$R0" ] || fail "the refused requests reached the node: output_requests $R0, then $R1"
say "1.1.4 exit $C1: $A1"
say "     the same answer for a workload that does not exist; output_requests $R0 before and after: the node was not asked"
say "PASS 1.1.4 a token of another tenant is refused, and the refusal names no line of output"

step "1.1.6 A workload that prints 10 MiB"
lg 0 big --tenant logs
set -- $(summary)
B=$1 HB=$2
SZ=$(wc -c <"$WORK/lg.out" | tr -d ' ')
[ "$SZ" = "$B" ] || fail "stdout holds $SZ bytes, the summary says $B"
[ "$B" -le 1048576 ] || fail "one request returned $B bytes, over 1 MiB"
[ "$HB" -gt "$B" ] || fail "the node holds $HB bytes, not more than the $B read"
say "1.1.6 one request: $(tail -1 "$WORK/lg.err")"
lg any big --tenant logs --bytes 2097152
[ "$CODE" != 0 ] || fail "a request of 2 MiB was answered"
need "size is 1 to 1048576 bytes" "a request of 2 MiB"
say "     a request of 2 MiB: exit $CODE, $OUT"
M0=$(rss_kb "$PID")
lg 0 big --tenant logs --repeat 30
say "     $OUT"
M1=$(rss_kb "$PID")
GROW=$(((M1 - M0) * 1024))
PEAK=$(fig output_bytes_peak)
say "     the server's resident memory: $M0 KiB before 30 reads of 1 MiB, $M1 KiB after; output_bytes_peak $PEAK"
[ "$GROW" -lt 10485760 ] || fail "the server's memory grew by $GROW bytes, the output's size or more"
[ "$PEAK" -le $((1048576 + 65536)) ] || fail "output_bytes_peak is $PEAK, over one request and one part"
say "PASS 1.1.6 a workload that prints 10 MiB: one request returns at most 1 MiB, and the server's memory does not grow by the output's size"

step "1.1.7 A thousand reads write nothing"
I0=$(fig last)
R0=$(fig output_requests)
lg 0 big --tenant logs --repeat 1000 --bytes 65536
say "     $OUT"
I1=$(fig last)
R1=$(fig output_requests)
[ "$((R1 - R0))" = 1000 ] || fail "output_requests went from $R0 to $R1, not by 1000"
[ "$I1" = "$I0" ] || fail "the store's index moved from $I0 to $I1 over the reads"
say "1.1.7 the store's last index $I0 before and $I1 after; output_requests $R0, then $R1"
say "PASS 1.1.7 the store's index is the same before and after a thousand log requests"

step "1.1.3 The output of a generation that failed, after the next start"
put marker none
end=$((SECONDS + 120))
while :; do
	G=$(vf marker instance.generation)
	[ "$G" -ge 2 ] && break
	[ "$SECONDS" -ge "$end" ] && fail "marker did not start a second time in 120 s: generation $G"
	sleep 0.2
done
F=$((G - 1))
lg 0 marker --tenant logs --generation "$F"
say "$ nextgen logs workload marker --tenant logs --generation $F"
sed 's/^/   /' "$WORK/lg.out"
sed 's/^/   (stderr) /' "$WORK/lg.err"
need "generation $F" "the head"
need "which has ended" "the summary"
if [ "$MODE" = node ]; then
	M1=$(sed -n 's/^marker \([0-9][0-9-]*\)$/\1/p' "$WORK/lg.out")
	[ -n "$M1" ] || fail "generation $F's output has no marker: $(cat "$WORK/lg.out")"
	end=$((SECONDS + 60))
	until lg any marker --tenant logs --generation "$G" && [ "$CODE" = 0 ] && grep -q '^marker ' "$WORK/lg.out"; do
		[ "$SECONDS" -ge "$end" ] && fail "generation $G printed no marker in 60 s: $OUT"
		sleep 0.5
	done
	M2=$(sed -n 's/^marker \([0-9][0-9-]*\)$/\1/p' "$WORK/lg.out")
	[ "$M1" != "$M2" ] || fail "generations $F and $G print the same marker $M1"
	say "1.1.3 generation $F printed marker $M1, generation $G marker $M2"
else
	grep -q "^fake node: instance marker/0 generation $F\$" "$WORK/lg.out" || fail "the output is not generation $F's: $(head -1 "$WORK/lg.out")"
	grep -q '^fatal: exiting with code 1$' "$WORK/lg.out" || fail "generation $F's output has no marker: $(cat "$WORK/lg.out")"
	say "1.1.3 generation $F's output, read while the instance is at generation $G, has its marker"
fi
lg 1 marker --tenant logs --generation 999
need "holds no output of instance" "a generation that never ran"
say "     generation 999: $(tail -1 "$WORK/lg.err")"
say "PASS 1.1.3 a workload that prints a marker and exits 1: after its next start, logs --generation of the failed one prints the marker"

step "1.1.2 A follow, ended by the workload's deletion"
follow tick "$WORK/f"
F1=$FPID
first_read "$WORK/f"
WORST=0
for k in 1 2 3 4 5; do
	sleep 1
	lg 0 tick --tenant logs --tail 1
	T=$(lines "$WORK/lg.out")
	S=$(lines "$WORK/f.out" | tail -1)
	[ -n "$S" ] || fail "the follow printed no line: $(cat "$WORK/f.err")"
	[ $((T - S)) -gt "$WORST" ] && WORST=$((T - S))
	say "     the node's newest line $T, the follow's $S"
done
[ "$WORST" -le 2 ] || fail "the follow was $WORST lines behind the node, more than two seconds at a line a second"
FOLLOWED=$(lines "$WORK/f.out" | wc -l | tr -d ' ')
T0=$(now_ms)
del tick
end=$((SECONDS + 30))
while kill -0 "$F1" 2>/dev/null; do
	[ "$SECONDS" -ge "$end" ] && fail "the follow did not end 30 s after tick was deleted: $(cat "$WORK/f.err")"
	sleep 0.1
done
wait "$F1"
FC=$?
T1=$(now_ms)
[ "$FC" = 0 ] || fail "the follow exited $FC: $(cat "$WORK/f.err")"
ENDL=$(tail -1 "$WORK/f.err")
case $ENDL in "end: "*"the workload was deleted"*) ;; *) fail "the follow's last line does not say the workload was deleted: $ENDL" ;; esac
say "1.1.2 the follow printed $FOLLOWED lines, at most $WORST behind the node; $((T1 - T0)) ms after the delete's apply it ended with:"
say "     $ENDL"
say "PASS 1.1.2 --follow prints new lines within two seconds and ends, with a line that says why, when the workload is deleted"

if [ "$MODE" = node ]; then
	step "Lag: a follow slower than the output gets every line in order, or is told how much it lost"
	# The node holds at most 8 MiB of a running execution, in log and log.1; this follow reads
	# at most 640 KB a second while lag prints 32 MB at once. Its cursor is a position in the
	# whole output, so a rotation that reuses a file's number cannot move it: what the node no
	# longer holds comes as "lost: N bytes", before the data that follows the gap.
	put lag none
	# The follow starts once the node answers for lag, before its pause ends: converged comes
	# only after ten seconds ready.
	end=$((SECONDS + 60))
	while :; do
		lg any lag --tenant logs
		if [ "$CODE" = 0 ]; then
			[ "$(summary)" = "0 0" ] && break
			fail "lag printed before the follow began (raise LAG_PAUSE): $(summary)"
		fi
		[ "$SECONDS" -ge "$end" ] && fail "the node did not answer for lag in 60 s: $OUT"
		sleep 0.2
	done
	mkfifo "$WORK/lag.fifo"
	slow "$WORK/lag.out" <"$WORK/lag.fifo" &
	FPIDS="$FPIDS $!"
	NEXTGEN_TOKEN=$TOKEN_owner "$BIN" logs workload lag --tenant logs --follow --dir "$D" >"$WORK/lag.fifo" 2>"$WORK/lag.err" &
	FL=$!
	FPIDS="$FPIDS $FL"
	first_read "$WORK/lag"
	T0=$SECONDS
	grep -q '^0 bytes of 0 held' "$WORK/lag.err" || fail "lag printed before the follow's first read (raise LAG_PAUSE): $(head -3 "$WORK/lag.err")"
	end=$((SECONDS + 120))
	until grep -q '^THE END$' "$WORK/lag.out" 2>/dev/null; do
		kill -0 "$FL" 2>/dev/null || fail "the follow ended before THE END: $(tail -3 "$WORK/lag.err")"
		[ "$SECONDS" -ge "$end" ] && fail "the follow did not reach THE END in 120 s: $(wc -c <"$WORK/lag.out") bytes; $(tail -3 "$WORK/lag.err")"
		sleep 0.5
	done
	kill "$FL" 2>/dev/null
	T1=$SECONDS
	wait "$FL" 2>/dev/null
	NOTICES=$(grep -c '^lost: [0-9]* bytes' "$WORK/lag.err")
	LOSTB=$(sed -n 's/^lost: \([0-9]*\) bytes.*/\1/p' "$WORK/lag.err" | awk '{ s += $1 } END { print s + 0 }')
	# whole lines, places where the next whole line is not the one after, of them backwards, the
	# bytes of the lines skipped there (each counts the two lines a gap cuts), lines not whole
	set -- $(awk -v pad="$PAD" '
		$0 == "THE END" { next }
		NF == 4 && $1 == "line" && $2 ~ /^[0-9]+$/ && $3 == pad && $4 == $2 {
			n = $2 + 0; whole++
			if (n != prev + 1) { gaps++; if (n <= prev) back++; for (k = prev + 1; k < n; k++) est += 96 + 2 * length(k "") }
			prev = n; next
		}
		{ broken++ }
		END { print whole + 0, gaps + 0, back + 0, est + 0, broken + 0, prev + 0 }' "$WORK/lag.out")
	say "     the follow: $(wc -c <"$WORK/lag.out" | tr -d ' ') bytes in $((T1 - T0)) s, $1 whole lines, the last line $6; $NOTICES notices of lost output, $LOSTB bytes in all"
	say "     places where the next line is not the one after: $2 (backwards: $3); the lines skipped there: $4 bytes; lines not whole: $5"
	[ "$6" = 300000 ] || fail "the follow's last whole line is $6, not 300000"
	[ "$3" = 0 ] || fail "the follow went backwards $3 times"
	[ "$NOTICES" -ge 1 ] || fail "no lost notice: the follow kept up with 32 MB, or a gap was silent ($2 gaps)"
	[ "$2" = "$NOTICES" ] || fail "$2 gaps in the line numbers but $NOTICES lost notices: a gap was silent, or a notice had no gap"
	[ "$4" -ge "$LOSTB" ] && [ "$4" -le $((LOSTB + 220 * NOTICES)) ] ||
		fail "the lines skipped come to $4 bytes, but the notices say $LOSTB were lost (at most two cut lines, 220 bytes, apart at each gap)"
	say "PASS lag a follow that falls behind the output prints every line it gets in order and says \"lost: N bytes\" at each gap, and N is what is missing"
	del lag
fi

step "Bounds: one follow per person and workload; a reader that stops reading loses the follow"
follow big "$WORK/g1"
G1=$FPID
first_read "$WORK/g1"
# The second follow runs in the background: answered, it would never end.
follow big "$WORK/g3"
G3=$FPID
end=$((SECONDS + 10))
while kill -0 "$G3" 2>/dev/null; do
	if [ "$SECONDS" -ge "$end" ]; then
		kill "$G3" 2>/dev/null
		wait "$G3" 2>/dev/null
		fail "a second follow of big by the same person was answered: $(head -c 300 "$WORK/g3.err")"
	fi
	sleep 0.1
done
wait "$G3"
CODE=$?
OUT=$(cat "$WORK/g3.err")
[ "$CODE" != 0 ] || fail "a second follow of big by the same person exited 0: $OUT"
need "one follow per person and workload" "a second follow"
say "     a second follow: exit $CODE, $OUT"
kill "$G1" 2>/dev/null
wait "$G1" 2>/dev/null
end=$((SECONDS + 10))
while :; do
	follow big "$WORK/g2"
	G2=$FPID
	sleep 1
	kill -0 "$G2" 2>/dev/null && break
	[ "$SECONDS" -ge "$end" ] && fail "a follow after the first was stopped is still refused: $(cat "$WORK/g2.err")"
done
kill "$G2" 2>/dev/null
wait "$G2" 2>/dev/null
say "     after the first follow stopped, a new one is answered"
if [ "$MODE" = fake ]; then
	# flood prints 1.6 MB a second. Its follow's reader stops (SIGSTOP); the server's writes to
	# it block, and after 10 s the server ends the follow. The node's session stays open.
	put flood none
	waitv 60 flood outcome.state converged
	follow flood "$WORK/h"
	H1=$FPID
	first_read "$WORK/h"
	kill -STOP "$H1"
	sleep 12
	sessions 1
	end=$((SECONDS + 20))
	while :; do
		follow flood "$WORK/h2"
		H2=$FPID
		sleep 1
		kill -0 "$H2" 2>/dev/null && break
		[ "$SECONDS" -ge "$end" ] && fail "the stopped reader's follow still holds flood: $(cat "$WORK/h2.err")"
	done
	kill "$H2" 2>/dev/null
	wait "$H2" 2>/dev/null
	kill -CONT "$H1"
	end=$((SECONDS + 20))
	while kill -0 "$H1" 2>/dev/null; do
		[ "$SECONDS" -ge "$end" ] && fail "the stopped reader did not end after it was continued"
		sleep 0.1
	done
	wait "$H1"
	HC=$?
	[ -z "$(lost "$A.out" 0)" ] || fail "the fake node's session was lost: $(lost "$A.out" 0)"
	lg 0 big --tenant logs --bytes 100
	say "     a reader stopped for 12 s: the server ended its follow (a new follow of flood is answered), the reader exited $HC once continued; the node's session stayed open (sessions_open 1, no lost connection) and a read of big answers"
	del flood
	say "PASS bounds a second follow is refused, and a stopped reader loses its follow, not the session"
else
	say "PASS bounds a second follow is refused (a stopped reader: the fake node steps)"
fi

step "Held: logs prints the last generation's output and says the workload is held"
put paused none
waitv 120 paused outcome.state converged
end=$((SECONDS + 30))
until lg 0 paused --tenant logs && [ "$(lines "$WORK/lg.out" | wc -l)" -ge 3 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "paused printed fewer than 3 lines in 30 s"
	sleep 0.5
done
put paused recovering
waitv 60 paused instance.state held
lg 0 paused --tenant logs
say "$ nextgen logs workload paused --tenant logs   (held; its last three lines shown)"
lines "$WORK/lg.out" | tail -3 | sed 's/^/   line /'
sed 's/^/   (stderr) /' "$WORK/lg.err"
need "the workload is held: recovering since" "logs of a held workload"
need "which has ended" "logs of a held workload"
[ "$(lines "$WORK/lg.out" | wc -l)" -ge 3 ] || fail "the held workload's output has fewer than 3 lines: $(cat "$WORK/lg.out")"
lg 0 paused --tenant logs --follow
need "end: generation 1 ended; the workload is held: recovering since" "a follow of a held workload"
say "     a follow: $(tail -1 "$WORK/lg.err")"
say "PASS held a held workload: logs prints the last ended generation's output and says the workload is held"

if [ "$MODE" = fake ]; then
	step "Mixed versions: an agent of node protocol version 10"
	node_down
	L0=$(wc -l <"$A.out")
	node_up "$BIN" --protocol 10-10
	sessions 1
	lg 1 big --tenant logs
	need "speaks node protocol version 10, which carries no output" "logs against a version-10 agent"
	need "the last lines the node reported:" "logs against a version-10 agent"
	sed 's/^/   /' "$WORK/lg.err"
	[ -z "$(lost "$A.out" "$L0")" ] || fail "the version-10 session was lost: $(lost "$A.out" "$L0")"
	sessions 1
	say "     the session stays open: it was sent no output request"
	node_down
	if [ -n "${LOGS_OLD_NEXTGEN:-}" ] && [ -x "${LOGS_OLD_NEXTGEN:-}" ]; then
		say "     LOGS_OLD_NEXTGEN's newest node protocol version: $("$LOGS_OLD_NEXTGEN" debug protocol --newest 2>&1 | head -1)"
		# (a) The earlier binary's fake node against this server, each on a store and a node of
		# its own: the earlier fake node knows none of print:D and bulk:M.
		SD=$D ST=$TOKEN_owner
		D=$WORK/new2
		A3=$WORK/agent-old TOK3=$WORK/tokens-new2
		mkdir -p "$D" "$A3"
		TOKEN_owner=$("$BIN" token add --file "$TOK3" --person owner --role admin | tail -1)
		TN3=$("$BIN" token add --file "$TOK3" --node fake-c | tail -1)
		NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK3" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
		P3=$!
		FPIDS="$FPIDS $P3"
		until [ -f "$D/nextgen.addr" ]; do sleep 0.1; done
		"$LOGS_OLD_NEXTGEN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-c --token "$TN3" --dir "$A3" --script big=ok --time-scale "$SCALE" >>"$A3.out" 2>&1 &
		P4=$!
		FPIDS="$FPIDS $P4"
		nx 0 apply -f "$WORK/tenants.json" --tenant root
		put big none
		waitv 120 big outcome.state converged
		lg 1 big --tenant logs
		need "speaks node protocol version 10, which carries no output" "logs against the earlier binary's fake node"
		grep -q 'connection lost' "$A3.out" && fail "the earlier fake node's session was lost: $(grep 'connection lost' "$A3.out" | tail -1)"
		say "     (a) the earlier binary's fake node, served by this server: big converged, and logs says"
		grep -v '^  ' "$WORK/lg.err" | sed 's/^/         /'
		kill -TERM "$P4" "$P3" 2>/dev/null
		wait "$P4" "$P3" 2>/dev/null
		D=$SD TOKEN_owner=$ST
		# (b) This fake node against the earlier binary's server.
		D2=$WORK/old A2=$WORK/agent-new TOK2=$WORK/tokens-old
		mkdir -p "$D2" "$A2"
		"$LOGS_OLD_NEXTGEN" token add --file "$TOK2" --person owner --role admin >/dev/null
		TN2=$("$LOGS_OLD_NEXTGEN" token add --file "$TOK2" --node fake-b | tail -1)
		NEXTGEN_TEST_HOOKS=1 "$LOGS_OLD_NEXTGEN" server --dir "$D2" --tokens "$TOK2" --secret-key "$D2.secrets.key" --time-scale "$SCALE" >>"$D2.out" 2>>"$D2.err" &
		P2=$!
		FPIDS="$FPIDS $P2"
		until [ -f "$D2/nextgen.addr" ]; do sleep 0.1; done
		NEXTGEN_TOKEN="$TN2" "$BIN" fake run --server "http://$(cat "$D2/nextgen.addr")" --node fake-b --dir "$A2" --script big=ok --time-scale "$SCALE" >>"$A2.out" 2>&1 &
		P5=$!
		FPIDS="$FPIDS $P5"
		end=$((SECONDS + 20))
		until grep -q '^refused S0105' "$A2.out" 2>/dev/null; do
			[ "$SECONDS" -ge "$end" ] && fail "this fake node was not refused by the earlier server: $(tail -3 "$A2.out")"
			sleep 0.1
		done
		say "     (b) this fake node against the earlier server: $(grep '^refused S0105' "$A2.out" | head -1)"
		kill -TERM "$P5" "$P2" 2>/dev/null
		wait "$P5" "$P2" 2>/dev/null
	else
		say "SKIP the earlier binary's fake node and server: LOGS_OLD_NEXTGEN is not set"
	fi
	node_up
	sessions 1
	say "PASS mixed an agent of version 10 is served and sent no output request: logs says so and prints what the control plane knows"
fi

step "1.1.5 The node's agent is stopped"
end=$((SECONDS + 60))
until [ -n "$(vf marker diagnosis.code)" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "marker has no diagnosis after 60 s"
	sleep 0.2
done
node_down
lg 1 marker --tenant logs
say "$ nextgen logs workload marker --tenant logs   (the agent stopped)"
sed 's/^/   /' "$WORK/lg.err"
need "node $NODE is away" "logs with the agent stopped"
need "diagnosis: error[R01" "logs with the agent stopped"
[ -s "$WORK/lg.out" ] && fail "logs printed output while the node is away: $(head -c 200 "$WORK/lg.out")"
say "PASS 1.1.5 with the node's agent stopped, the command says the node is away and prints what the diagnosis holds"

if [ "$MODE" = node ]; then
	step "Drain: the kept ended folders do not count as running"
	ENDED=$(grep -lE '"phase": *"ended"' "$A"/exec/*/record.json 2>/dev/null | wc -l | tr -d ' ')
	RUNNING=0
	for r in $(grep -lE '"phase": *"started"' "$A"/exec/*/record.json 2>/dev/null); do
		[ -f "$(dirname "$r")/exit.json" ] || RUNNING=$((RUNNING + 1))
	done
	[ "$ENDED" -ge 2 ] || fail "the node keeps $ENDED ended folders, want at least 2 (marker's and tick's)"
	OUT=$("$BIN" agent drain --dir "$A" 2>&1)
	say "$OUT" | tail -3 | sed 's/^/   /'
	set -- $(say "$OUT" | sed -n 's/.*: \([0-9]*\) stopped, \([0-9]*\) killed after their grace, \([0-9]*\) already gone, \([0-9]*\) did not end.*/\1 \2 \3 \4/p')
	[ $# = 4 ] || fail "agent drain printed no summary: $OUT"
	[ $(($1 + $2 + $3)) = "$RUNNING" ] && [ "$4" = 0 ] || fail "agent drain handled $(($1 + $2 + $3)) executions ($4 did not end), the node runs $RUNNING"
	say "     $ENDED ended folders kept, $RUNNING running: the drain stopped the $RUNNING"
	say "PASS drain the kept ended folders do not confuse agent drain"
fi

STEP=end
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
PASSED=1
say ""
[ "$MODE" = node ] && say "logs.sh (node): 11 of 11 passed" || say "logs.sh (fake): 10 of 10 passed"
