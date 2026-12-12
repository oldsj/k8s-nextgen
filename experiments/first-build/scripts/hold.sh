#!/usr/bin/env bash
# hold.sh: the hold, and a job's exit 0 (plans/recoverable.md, B1 and "Build log: B1"; release
# 7). A workload and a writer are held by one changeset: each is stopped, says held, and is
# neither failing nor in backoff; nothing is written while held; the plan of the lift names
# both and what starts, and writes nothing; the original declaration, which leaves hold out,
# applied again while held is refused (P0523) and starts nothing; after the lift, a changeset
# that names "hold": "none", the writer goes on. A job that exits
# 0 is done and is not started again; one that exits 1 is a failure in backoff; a changed
# declaration runs the finished job once more.
#
#   scripts/hold.sh                                                  # a fake node, no machine
#   . ../local.env; HOLD_SSH=$MICROVM_SSH scripts/hold.sh node       # a machine reached by ssh
#   . ../local.env; export STAGE4_VM; scripts/hold.sh node           # the laptop's test VM
#
# With no argument it runs on this machine with the fake node (nextgen fake run), which keeps a
# volume as an empty file and runs no process: step 2 then shows that no execution ran and
# that the volume stayed, and says that the rows are counted on a real node only.
#
# With "node", on the laptop, it builds the Linux binary for the machine's architecture and
# runs itself there as root: over ssh when HOLD_SSH names a machine (root or passwordless sudo;
# it copies the binary and this script to /var/tmp/nextgen-hold and removes that folder after a
# pass), or else inside the laptop's test VM named by STAGE4_VM, as scripts/secrets-node.sh
# does. On a Linux machine with runsc, run as root, it runs in place. There the writer appends
# one row every WP seconds to a file on a Pinned volume, which the script counts from the node,
# and the stop grace is shown: the writer stops on TERM and says so on its volume, and web,
# which ignores TERM, is killed when its stop grace ends. It makes a volume group, nghold, on a
# loop device over a sparse file in its work directory (it needs lvm2) and removes it after.
# Its image goes into its own cache; when Docker Hub refuses the pull, or HOLD_IMAGE_MIRROR=1,
# the same image is copied from mirror.gcr.io under Docker Hub's name. It refuses on a machine
# marked live (/etc/nextgen/live), and it never creates, starts or stops a machine.
#
# It needs bash 3.2 and no jq or curl, prints each step's result, and on any failure prints the
# step and exits 1. Every server runs with the test hooks, and an undeclared read by a
# controller (C0101) fails the script.
#
# What it relies on from nextgen, beyond scripts/referrers.sh's list:
#   - `view workload NAME --field F` for hold (none or recovering), hold.by, hold.since,
#     instance.state (held, done, backoff, placed), instance.generation, instance.failures,
#     instance.backoff_ms, instance.finished, diagnosis.code, outcome.state, outcome.changeset,
#     now; the text view's "  hold      recovering since ..." and "  finished  exit 0 ..." lines;
#   - `status --field workloads_on_hold` and `--field on_hold` ("root/hold/web, ...");
#   - `plan` prints `    hold (field N): "recovering" -> "none"` and `    starts: instance NAME/0`;
#   - `explain --id ID` prints controller:instances' line "is held (recovering since ...";
#   - `plan` and `apply` of a put that leaves hold out while the workload is held exit 2 with
#     `error[P0523] NAME.hold: NAME is held: recovering since ...`.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-fake}
case $MODE in fake | node) ;; *)
	echo "usage: scripts/hold.sh [node]" >&2
	exit 2
	;;
esac
CACHE=${STAGE4_IMAGE_CACHE:-/var/tmp/nextgen-images}
IMAGE=docker.io/library/busybox:1.37
WP=2 # the writer's period, in seconds
say() { printf '%s\n' "$*"; }

if [ "$MODE" = node ] && [ "${HOLD_INSIDE:-0}" != 1 ] && [ -n "${HOLD_SSH:-}" ]; then
	H=$HOLD_SSH
	RD=/var/tmp/nextgen-hold
	SSHO="-o BatchMode=yes -o ConnectTimeout=5 -o ServerAliveInterval=5 -o ServerAliveCountMax=6"
	SU="S=''; [ \"\$(id -u)\" = 0 ] || S='sudo -n';"
	case $(ssh $SSHO "$H" uname -m) in
	x86_64 | amd64) ARCH=amd64 ;;
	aarch64 | arm64) ARCH=arm64 ;;
	*) say "FAIL: the machine does not answer ssh, or is neither amd64 nor arm64" >&2; exit 1 ;;
	esac
	BINL=$ROOT/bin/nextgen-hold-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH CGO_ENABLED=0 nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	ssh $SSHO "$H" "$SU [ -e $RD ] && { echo '$RD exists on the machine: another run is in progress, or a failed one left it' >&2; exit 1; }; \$S mkdir -p $RD/bin && \$S chown -R \$(id -u) $RD" &&
		ssh $SSHO "$H" "cat > $RD/bin/nextgen && chmod 755 $RD/bin/nextgen" <"$BINL" &&
		ssh $SSHO "$H" "cat > $RD/hold.sh" <"$ROOT/scripts/hold.sh" || { say "FAIL: copying to the machine" >&2; exit 1; }
	ssh $SSHO "$H" "$SU \$S env HOLD_INSIDE=1 NEXTGEN=$RD/bin/nextgen TMPDIR=$RD STAGE4_IMAGE_CACHE=$RD/images HOLD_IMAGE_MIRROR=${HOLD_IMAGE_MIRROR:-0} bash $RD/hold.sh node"
	rc=$?
	if [ $rc = 0 ]; then
		ssh $SSHO "$H" "$SU \$S rm -rf $RD" && say "removed $RD on the machine"
	else
		say "kept $RD on the machine, with the run's work directory; remove it with: sudo rm -rf $RD" >&2
	fi
	exit $rc
fi

if [ "$MODE" = node ] && [ "${HOLD_INSIDE:-0}" != 1 ] && [ "$(uname -s)" != Linux ]; then
	command -v orb >/dev/null 2>&1 || { say "SKIP: no orb, and not inside the machine"; exit 0; }
	VM=${STAGE4_VM:-}
	case $VM in nextgen-*) ;; *) say "SKIP: STAGE4_VM is not set to a nextgen- machine"; exit 0 ;; esac
	[ "$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')" = running ] || { say "SKIP: the machine is not running"; exit 0; }
	case $(orb -m "$VM" uname -m) in aarch64 | arm64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
	BINL=$ROOT/bin/nextgen-hold-linux-$ARCH
	(cd "$ROOT" && GOOS=linux GOARCH=$ARCH nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen) || { say "FAIL: go build" >&2; exit 1; }
	exec orb -m "$VM" -u root env HOLD_INSIDE=1 NEXTGEN="$BINL" TMPDIR=/var/tmp STAGE4_IMAGE_CACHE="$CACHE" bash "$ROOT/scripts/hold.sh" node
fi

if [ "$MODE" = node ]; then
	[ -e /etc/nextgen/live ] && { say "FAIL: /etc/nextgen/live marks this machine live" >&2; exit 1; }
	[ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && command -v runsc >/dev/null 2>&1 || { say "FAIL: needs Linux, root and runsc" >&2; exit 1; }
	command -v vgcreate >/dev/null 2>&1 || { say "FAIL: needs lvm2 (vgcreate), for the writer's Pinned volume" >&2; exit 1; }
	pgrep -f 'nextgen.* (agent|server) ' >/dev/null 2>&1 && { say "FAIL: a nextgen server or agent is running on this machine; another run is in progress" >&2; exit 1; }
	vgs nghold >/dev/null 2>&1 && { say "FAIL: volume group nghold exists; another run is in progress, or one left it" >&2; exit 1; }
	LINK0=present RUN0=present CG0=present
	ip link show nextgen0 >/dev/null 2>&1 || LINK0=absent
	[ -e /run/nextgen ] || RUN0=absent
	[ -e /sys/fs/cgroup/nextgen ] || CG0=absent
fi

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/hold.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
SCALE=10
NODE=fake-a
[ "$MODE" = node ] && NODE=node-a SCALE=1
D=$WORK/main A=$WORK/agent TOK=$WORK/tokens
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 LOOP=""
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
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	if [ "$MODE" = node ]; then
		"$BIN" agent clean 2>&1 | tail -1
		for p in $(lvs --noheadings -o lv_path nghold 2>/dev/null); do umount -q "$p" 2>/dev/null; done
		vgremove -qq -f nghold >/dev/null 2>&1
		[ -n "$LOOP" ] && losetup -d "$LOOP" 2>/dev/null
		rm -f /etc/lvm/backup/nghold /etc/lvm/archive/nghold_*.vg 2>/dev/null
		umount /run/nextgen/secrets 2>/dev/null # the agent's ramfs: leave the machine as it was found
		# What agent clean leaves and the agent makes again at its next start, removed as
		# scripts/node-link.sh removes it, and only when this run made it: the node's address
		# device, runsc's bind-mounted null-netns and its state directory.
		[ "$LINK0" = absent ] && ip link del nextgen0 2>/dev/null
		[ "$CG0" = absent ] && rmdir /sys/fs/cgroup/nextgen 2>/dev/null # the sandboxes' parent cgroup, empty by now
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
vf() { nx 0 view workload "$1" --tenant hold --field "$2"; say "$OUT"; }
# is NAME FIELD WANT [WHO]: the view's field reads WANT now.
is() {
	local got
	got=$(vf "$1" "$2")
	[ "$got" = "$3" ] || fail "${4:-$1}: $2 is \"$got\", want \"$3\""
}
# waitv SECS NAME FIELD WANT: until the view's field reads WANT.
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\""
		sleep 0.1
	done
}
at() {
	nx 0 apply -f "$1" --tenant hold
	need committed "$1"
}
# wl NAME HOLD LIFECYCLE ENV-JSON: the declaration of one workload, with its hold, in
# $WORK/NAME.part; HOLD "-" leaves the field out, as a declaration written before release 7
# does. Commands are JSON strings.
js() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g; s/^/"/; s/$/"/'; }
# On a real node web ignores TERM, so its stop takes its whole stop grace (3 s) and ends with
# KILL; the writer stops on TERM within its grace (10 s) and appends "TERM after row N" to
# /data/stops. Each row is "row N", N one more than the rows already in the file.
WEB_GRACE=3 WRITER_GRACE=10
WCMD='trap '\''echo "TERM after row $n" >> /data/stops; sync; exit 0'\'' TERM; n=$(cat /data/rows 2>/dev/null | wc -l); while :; do n=$((n + 1)); echo "row $n" >> /data/rows; sync; sleep WP_ & wait $!; done'
WCMD=${WCMD/WP_/$WP}
wl() {
	local name=$1 hold="\"hold\":\"$2\"," lc=$3 env=$4 extra="" cmd="" grace=2
	[ "$2" = - ] && hold=""
	case $name in web) grace=$WEB_GRACE ;; writer) grace=$WRITER_GRACE ;; esac
	case $MODE:$name in
	node:web) cmd="$(js "trap '' TERM; echo serving; while :; do sleep 1; done")" ;;
	node:writer) cmd="$(js "$WCMD")" ;;
	node:job0) cmd="$(js 'echo the job ran; exit 0')" ;;
	node:job1) cmd="$(js 'echo the job failed; exit 1')" ;;
	esac
	[ -n "$cmd" ] && extra=",\"command\":[\"sh\",\"-c\",$cmd]"
	[ "$name" = writer ] && extra="$extra,\"mounts\":[{\"volume\":\"wdata\",\"path\":\"/data\"}]"
	printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","user":"1000","lifecycle":"%s",%s"env":%s,"stop_grace":"%ss"%s}}' \
		"$name" "$IMAGE" "$lc" "$hold" "$env" "$grace" "$extra" >"$WORK/$name.part"
}
# cs FILE PART...: a changeset of the parts.
cs() {
	local f=$1 sep="" p
	shift
	{
		printf '{"changes":['
		for p in "$@"; do
			printf '%s' "$sep"
			cat "$WORK/$p.part"
			sep=,
		done
		printf ']}'
	} >"$WORK/$f"
}
# rows: how many rows the writer has written, read on the node (real node only). The volume
# stays mounted while the workload is held, so a missing file is a failure, not 0.
rows() {
	local f
	f=$A/volumes/$VOL/data/rows
	[ -f "$f" ] || fail "no $f on the node: is the volume still mounted?"
	wc -l <"$f" | tr -d ' '
}
# gapless: the rows are "row 1" to "row N", in order, none missing or repeated.
gapless() { awk '$0 != "row " NR { bad = 1 } END { exit bad }' "$A/volumes/$VOL/data/rows"; }
# now_ms: the time in milliseconds (GNU date, on the node).
now_ms() { date +%s%3N; }
# seed_image: the image into this run's cache under Docker Hub's name, from Docker Hub once,
# or from mirror.gcr.io when Docker Hub refuses or HOLD_IMAGE_MIRROR=1.
seed_image() {
	local t m
	t=$(printf %s "$IMAGE" | sha256sum | cut -c1-32)
	grep -q "\"org.opencontainers.image.ref.name\":\"$t\"" "$CACHE/index.json" 2>/dev/null && { say "image $IMAGE is in the cache"; return 0; }
	mkdir -p "$CACHE"
	if [ "${HOLD_IMAGE_MIRROR:-0}" != 1 ]; then
		if skopeo copy "docker://$IMAGE" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1; then
			say "image $IMAGE pulled from Docker Hub into the run's cache"
			return 0
		fi
		say "Docker Hub refused $IMAGE: $(grep -o 'toomanyrequests[^"]*' "$WORK/pull.out" | head -1 | cut -c1-120)$(grep -q toomanyrequests "$WORK/pull.out" || tail -1 "$WORK/pull.out" | cut -c1-160)"
	fi
	m=mirror.gcr.io/library/${IMAGE#docker.io/library/}
	skopeo copy "docker://$m" "oci:$CACHE:$t" >"$WORK/pull.out" 2>&1 || fail "copying $m: $(tail -2 "$WORK/pull.out")"
	say "image $IMAGE taken from $m into the run's cache, under Docker Hub's name"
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
	truncate -s 1G "$WORK/vg.img" && LOOP=$(losetup -f --show "$WORK/vg.img") && pvcreate -qq "$LOOP" >/dev/null && vgcreate -qq nghold "$LOOP" >/dev/null ||
		fail "making volume group nghold on a loop device"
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
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" agent --server "$URL" --authority "$PIN" --node "$NODE" --dir "$A" --image-cache "$CACHE" --volume-group nghold >>"$A.out" 2>&1 &
else
	NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
		--script "web=ok,writer=ok,job0=exit:0,job1=exit:1" --time-scale "$SCALE" >>"$A.out" 2>&1 &
fi
NPID=$!
printf '{"changes":[{"op":"put","kind":"tenant","name":"hold","fields":{"description":"made by scripts/hold.sh"}}]}' >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
printf '{"op":"put","kind":"volume","name":"wdata","fields":{"class":"pinned","size":"64Mi"}}' >"$WORK/wdata.part"
# The original declaration names no hold: step 4 applies it again while held.
wl web - service '{}'
wl writer - service '{}'
cs up.json wdata web writer
at "$WORK/up.json"
waitv 120 web outcome.state converged
waitv 120 writer outcome.state converged
VOL=$(nx 0 get volume wdata --tenant hold --field id && say "$OUT")
GW=$(vf web instance.generation)
GR=$(vf writer instance.generation)
if [ "$MODE" = node ]; then
	R0=$(rows)
	sleep $((WP * 2))
	R1=$(rows)
	[ "$R1" -gt "$R0" ] || fail "the writer wrote nothing before the hold: rows $R0, then $R1"
	say "web and writer converged; the writer writes: rows $R0, then $R1 after $((WP * 2)) s"
else
	say "web and writer converged on the fake node"
fi

step "1. A workload and a writer are held by one changeset"
wl web recovering service '{}'
wl writer recovering service '{}'
cs hold.json web writer
[ "$MODE" = node ] && T0=$(now_ms)
at "$WORK/hold.json"
HOLDCS=$(say "$OUT" | sed -n 's/^changeset \([0-9a-f-]*\),.*/\1/p')
[ -n "$HOLDCS" ] || fail "apply printed no changeset: $OUT"
waitv 60 writer instance.state held
[ "$MODE" = node ] && TW=$(($(now_ms) - T0))
waitv 60 web instance.state held
if [ "$MODE" = node ]; then
	TWEB=$(($(now_ms) - T0))
	# The writer stops on TERM, well inside its grace; web ignores TERM, so its execution ends
	# only with the KILL at the end of its grace, and is reported held after that.
	[ "$TW" -lt $((WRITER_GRACE * 1000)) ] || fail "the writer was held $TW ms after the hold's apply: not stopped by TERM within its stop grace of ${WRITER_GRACE} s"
	[ "$TWEB" -ge $((WEB_GRACE * 1000)) ] || fail "web was held $TWEB ms after the hold's apply, before its stop grace of ${WEB_GRACE} s ended: it ignores TERM"
	[ "$TWEB" -lt $((WEB_GRACE * 1000 + 15000)) ] || fail "web was held $TWEB ms after the hold's apply: more than its stop grace of ${WEB_GRACE} s and 15 s"
	SROWS=$(rows)
	STOPS=$A/volumes/$VOL/data/stops
	[ -f "$STOPS" ] && [ "$(tail -1 "$STOPS")" = "TERM after row $SROWS" ] || fail "the writer's last word on its volume is \"$(tail -1 "$STOPS" 2>/dev/null)\", want \"TERM after row $SROWS\""
	say "   the stop: the writer took TERM after row $SROWS and was held $TW ms after the apply (grace ${WRITER_GRACE} s); web ignores TERM and was held $TWEB ms after it (grace ${WEB_GRACE} s, then KILL)"
fi
for w in web writer; do
	waitv 60 "$w" instance.state held
	is "$w" hold recovering
	is "$w" hold.by owner
	is "$w" instance.failures 0
	is "$w" instance.backoff_ms 0
	waitv 60 "$w" diagnosis.code R0113
	waitv 60 "$w" outcome.state converged
	is "$w" outcome.changeset "$HOLDCS" "$w (the hold's changeset)"
	nx 0 view workload "$w" --tenant hold
	need "  hold      recovering since " "view workload $w"
	need ", set by owner" "view workload $w"
	need "  now       held: generation " "view workload $w"
	need "error[R0113] $w is held (recovering) since " "view workload $w"
	need "not failing, not in backoff" "view workload $w"
	has "next retry" && fail "view workload $w shows a retry: $OUT"
	ID=$(nx 0 get workload "$w" --tenant hold --field id && say "$OUT")
	nx 0 explain --id "$ID"
	need "is held (recovering since " "explain --id $ID ($w)"
	need ", set by owner)" "explain --id $ID ($w)"
done
[ "$(vf web instance.generation)" = "$GW" ] && [ "$(vf writer instance.generation)" = "$GR" ] || fail "a new generation was placed while held"
nx 0 status --field workloads_on_hold
[ "$OUT" = 2 ] || fail "status workloads_on_hold is $OUT, want 2"
nx 0 status --field on_hold
[ "$OUT" = "root/hold/web, root/hold/writer" ] || fail "status on_hold is \"$OUT\""
nx 0 view workload writer --tenant hold
say "$OUT" | sed -n '/^  hold /p; /^  instance /p; /^  outcome /p; /^  now /p; /^  error\[R0113\]/p' | sed 's/^/   /'
say "1. one changeset ($HOLDCS) holds web and writer: each instance held at its generation, failures 0, no backoff, R0113 open, the outcome converged; status counts 2"
say "PASS 1 a workload and a writer held by one changeset, each stopped and each saying held (not failing, not in backoff)"

step "2. Held for two of the writer's periods, and nothing written"
if [ "$MODE" = node ]; then
	H0=$(rows)
	sleep $((WP * 2 + 1))
	H1=$(rows)
	[ "$H1" = "$H0" ] || fail "rows went from $H0 to $H1 while held"
	what="no row written (rows $H0, then $H1 after $((WP * 2 + 1)) s)"
else
	sleep $((WP * 2 + 1))
	what="no execution ran (the fake node counts no rows; a real node does: scripts/hold.sh node)"
fi
for w in web writer; do
	is "$w" instance.state held "$w, after $((WP * 2 + 1)) s held"
done
[ "$(vf web instance.generation)" = "$GW" ] && [ "$(vf writer instance.generation)" = "$GR" ] || fail "a new generation was placed while held"
nx 0 view workload writer --tenant hold
need "  volume    wdata at /data, pinned 64 MiB, on node $NODE" "view workload writer"
[ "$MODE" = node ] || [ -f "$A/volumes/$VOL" ] || fail "the fake node's volume file is gone"
say "2. $((WP * 2 + 1)) s held: $what; generations $GW and $GR unchanged; volume wdata still on node $NODE"
say "PASS 2 held for two of the writer's periods, and nothing written"

step "3. The plan of the lift names both workloads and what starts, and writes nothing"
wl web none service '{}'
wl writer none service '{}'
cs lift.json web writer
nx 0 status --field applied
A1=$OUT
nx 0 plan -f "$WORK/lift.json" --tenant hold
PLAN=$OUT
for w in web writer; do
	need "~ workload $w " "plan"
	need "starts: instance $w/0, placed again as a new generation now that the hold (recovering) is lifted" "plan"
done
[ "$(say "$PLAN" | grep -c 'hold (field [0-9]*): "recovering" -> "none"')" = 2 ] || fail "the plan does not show the hold's change for both: $PLAN"
nx 0 status --field applied
[ "$OUT" = "$A1" ] || fail "the plan wrote: applied $A1, then $OUT"
for w in web writer; do
	[ "$(vf "$w" instance.state)" = held ] || fail "$w is no longer held after the plan"
done
say "$PLAN" | grep -E '^~ workload|hold \(field|starts:' | sed 's/^/   /'
say "3. the plan shows hold \"recovering\" -> \"none\" and \"starts: instance NAME/0\" for web and writer; applied stays $A1"
say "PASS 3 the plan of the lift names the workloads and what starts, and the plan writes nothing"

step "4. The original declaration applied again while held is refused, and nothing starts"
# up.json leaves hold out, as a declaration written before release 7 does, and is applied by a
# script that is safe to run twice. Its default would lift the hold: plan and apply refuse it.
nx 0 status --field applied
A2=$OUT
for verb in plan apply; do
	nx 2 "$verb" -f "$WORK/up.json" --tenant hold
	for w in web writer; do
		need "error[P0523] $w.hold: $w is held: recovering since " "$verb of the original declaration"
		need ", set by owner. This put leaves \"hold\" out, and its default \"none\" would lift the hold, so it is refused and nothing is written. Lifting the hold takes a changeset that sets \"hold\": \"none\"; to change $w and keep it held, set \"hold\": \"recovering\"" "$verb of the original declaration"
	done
	has committed && fail "$verb of the original declaration committed: $OUT"
done
REFUSED=$(say "$OUT" | grep -m1 'error\[P0523\] web')
nx 0 status --field applied
[ "$OUT" = "$A2" ] || fail "the refused apply wrote: applied $A2, then $OUT"
sleep 2
for w in web writer; do
	is "$w" instance.state held "$w, 2 s after the refused apply"
	is "$w" hold recovering "$w, after the refused apply"
done
[ "$(vf web instance.generation)" = "$GW" ] && [ "$(vf writer instance.generation)" = "$GR" ] || fail "a new generation was placed after the refused apply"
if [ "$MODE" = node ]; then
	H3=$(rows)
	[ "$H3" = "$H1" ] || fail "rows went from $H1 to $H3 after the refused apply"
	what="; rows still $H3"
else
	what=""
fi
say "   $REFUSED" | cut -c1-260
say "4. the original declaration, which leaves hold out, applied again while held: plan and apply exit 2 with P0523 for web and writer; applied stays $A2; both held at generations $GW and $GR 2 s later$what"
say "PASS 4 the original declaration applied again while held is refused, and nothing starts"

step "5. A changeset that names \"hold\": \"none\" lifts the hold, and the writer goes on"
if [ "$MODE" = node ]; then
	H2=$(rows)
	[ "$H2" = "$H1" ] || fail "rows went from $H1 to $H2 while held, before the lift"
fi
at "$WORK/lift.json"
waitv 60 writer instance.generation $((GR + 1))
waitv 60 web instance.generation $((GW + 1))
waitv 120 writer outcome.state converged
waitv 120 web outcome.state converged
for w in web writer; do
	[ "$(vf "$w" hold)" = none ] || fail "$w: hold is not none after the lift"
	waitv 30 "$w" diagnosis.code ""
done
nx 0 status --field workloads_on_hold
[ "$OUT" = 0 ] || fail "status workloads_on_hold is $OUT after the lift"
if [ "$MODE" = node ]; then
	i=0
	while [ "$(rows)" -le "$H1" ]; do
		i=$((i + 1))
		[ $i -gt $((WP * 30)) ] && fail "the writer wrote nothing after the lift: rows $(rows)"
		sleep 0.2
	done
	next=$(sed -n "$((H1 + 1))p" "$A/volumes/$VOL/data/rows")
	[ "$next" = "row $((H1 + 1))" ] || fail "the first row after the lift is \"$next\", want \"row $((H1 + 1))\""
	gapless || fail "the rows are not row 1 to row $(rows) in order: $(awk '$0 != "row " NR { print NR ": " $0; exit }' "$A/volumes/$VOL/data/rows")"
	what="rows $H1 through the hold, then $(rows); the first row after the lift is \"$next\", and rows 1 to $(rows) have no gap"
else
	what="generation $((GR + 1)) converged on the fake node"
fi
say "5. lifted: writer at generation $((GR + 1)), web at $((GW + 1)), R0113 ended, status counts 0; $what"
say "PASS 5 a changeset that names hold none lifts the hold, and the writer goes on"

step "6. A job that exits 0 is done, and is not started again for 30 s"
wl job0 none job '{}'
cs job0.json job0
at "$WORK/job0.json"
waitv 120 job0 instance.state done
G0=$(vf job0 instance.generation)
[ "$G0" = 1 ] || fail "job0 is done at generation $G0, want 1"
F=$(vf job0 instance.finished)
case $F in "exit 0 after "*", at "*) ;; *) fail "job0: instance.finished is \"$F\"" ;; esac
waitv 60 job0 outcome.state converged
sleep 30
is job0 instance.state done "job0, after 30 s"
is job0 instance.generation 1 "job0, after 30 s (started again?)"
is job0 instance.failures 0
is job0 diagnosis.code ""
nx 0 view workload job0 --tenant hold
need "  finished  exit 0 after " "view workload job0"
need "  now       finished: exit 0" "view workload job0"
say "$OUT" | sed -n '/^  instance /p; /^  finished /p; /^  outcome /p; /^  output /,/^  [a-z]/p' | sed 's/^/   /'
say "6. job0 exited 0: done at generation 1 ($F), no failure, no diagnosis, the outcome converged; still generation 1 after 30 s"
say "PASS 6 a job that exits 0 is done and is not started again for 30 s"

step "7. A job that exits 1 is a failure in backoff"
wl job1 none job '{}'
cs job1.json job1
at "$WORK/job1.json"
waitv 120 job1 instance.state backoff
n=$(vf job1 instance.failures)
[ "$n" -ge 1 ] || fail "job1 in backoff counts no failure: failures $n"
n=$(vf job1 instance.backoff_ms)
[ "$n" -gt 0 ] || fail "job1 in backoff has no backoff: backoff_ms $n"
waitv 120 job1 diagnosis.code R0103
say "7. job1 exited 1: backoff, failures $(vf job1 instance.failures), backoff $(vf job1 instance.backoff_ms) ms, R0103 open"
say "PASS 7 a job that exits 1 is a failure in backoff"

step "8. A changed declaration runs the finished job once more"
wl job0 none job '{"RUN":"2"}'
cs job0b.json job0
at "$WORK/job0b.json"
waitv 60 job0 instance.generation 2
waitv 120 job0 instance.state done
sleep 5
is job0 instance.generation 2 "job0, 5 s after it was done again (ran more than once?)"
is job0 instance.state done
say "8. env RUN=2: job0 ran as generation 2 and is done again; still generation 2 after 5 s"
say "PASS 8 a changed declaration runs the finished job once more"

STEP=end
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
PASSED=1
say ""
say "hold.sh ($MODE): 8 of 8 passed"
