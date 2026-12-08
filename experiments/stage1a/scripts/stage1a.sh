#!/usr/bin/env bash
# The stage 1a demonstration, and the stage's only test: the log and the
# apply loop (docs/stage1a-plan.md). It needs bash 3.2 and Go, works in a
# fresh temporary directory, prints each step's result, and on any failure
# prints the step and exits 1.
#
#   scripts/stage1a.sh
#   KVMEMBER=/path/to/kvmember scripts/stage1a.sh   # a prebuilt binary; no Go needed
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/stage1a.XXXXXX")
BIN=${KVMEMBER:-$WORK/kvmember}
STEP=""
PID=""

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
cleanup() {
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start DIR [CRASH] [FLAGS...]: start a member, with NEXTGEN_CRASH=CRASH
# when CRASH is not "-", and wait until it leads. Its stdout goes to
# DIR.out, its stderr to DIR.err.
start() {
	local dir=$1 crash=$2 i=0
	shift 2
	rm -f "$dir/kvmember.addr"
	if [ "$crash" = "-" ]; then
		"$BIN" run --dir "$dir" "$@" >"$dir.out" 2>>"$dir.err" &
	else
		NEXTGEN_CRASH=$crash "$BIN" run --dir "$dir" "$@" >"$dir.out" 2>>"$dir.err" &
		# It will kill itself; disowned, bash 5 does not report it.
		disown $!
	fi
	PID=$!
	while [ ! -f "$dir/kvmember.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "member exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "member did not lead within 30 s"
		sleep 0.1
	done
}
alive() { kill -0 "$PID" 2>/dev/null; }
kill9() {
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
stop() {
	kill -TERM "$PID"
	wait "$PID" || fail "member did not stop cleanly"
	PID=""
}
# field DIR NAME: one value from the member's status.
field() { "$BIN" status --dir "$1" | sed -n "s/^$2=//p"; }
# run CMD...: run a kvmember client command; its output, or fail with it.
run() {
	local out
	out=$("$BIN" "$@" 2>&1) || fail "kvmember $1: $out"
	say "$out"
}

step "1. Build"
if [ -z "${KVMEMBER:-}" ]; then
	(cd "$ROOT" && go vet ./... && go build -o "$BIN" ./cmd/kvmember) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"

step "2. Start empty"
A=$WORK/a
mkdir "$A"
start "$A" -
cat "$A.out"
grep -q "^member 1 leads at term [0-9]*; voters \[1\]; log 1\.\." "$A.out" || fail "no leader line"
grep -q "journal_mode=wal synchronous=1 wal_autocheckpoint=0" "$A.out" || fail "pragmas not as set"

step "3. Propose and read back"
run propose --dir "$A" --n 200 --rate 100 --prefix s3 --out "$WORK/s3.rec"
out=$(run check --dir "$A" "$WORK/s3.rec") || exit 1
say "$out"
case $out in *"acknowledged 200, each applied once"*) ;; *) fail "not all 200 acknowledged" ;; esac
run subscribe --dir "$A" --from 1

step "4. A failed entry"
r1=$(run send --dir "$A" reject s4-reject x) || exit 1
r2=$(run send --dir "$A" panic) || exit 1
r3=$(run send --dir "$A" put s4-after v) || exit 1
r4=$(run send --dir "$A" check s4-reject) || exit 1
say "$r1"; say "$r2"; say "$r3"
case $r1 in *'failed: "constraint failed: UNIQUE constraint failed: kv.key'*) ;; *) fail "reject was not failed: $r1" ;; esac
case $r2 in *'failed: "panic: on request"'*) ;; *) fail "panic was not failed: $r2" ;; esac
case $r3 in *"applied: ok"*) ;; *) fail "the put after them did not apply: $r3" ;; esac
case $r4 in *"s4-reject 0 0"*) say "the failed entry's row rolled back" ;; *) fail "the failed entry's row is there: $r4" ;; esac
i1=$(say "$r1" | sed 's/^entry \([0-9]*\).*/\1/')
i3=$(say "$r3" | sed 's/^entry \([0-9]*\).*/\1/')
printf 's4-reject failed 0\ns4-after ack %s\n' "$i3" >"$WORK/s4.rec"
before=$("$BIN" subscribe --dir "$A" | grep failed)
kill9
start "$A" -
after=$("$BIN" subscribe --dir "$A" | grep failed)
[ "$before" = "$after" ] || fail "failed entries before restart: [$before], after: [$after]"
[ "$(say "$after" | wc -l | tr -d ' ')" = 2 ] || fail "expected two failed entries, got: $after"
out=$(run check --dir "$A" "$WORK/s3.rec" "$WORK/s4.rec") || exit 1
[ "$(field "$A" leader)" = 1 ] || fail "member does not lead after restart"
say "after kill -9 and restart: the same two failed (entries $i1 and $((i1 + 1))), nothing applied twice, member leads at term $(field "$A" term)"
stop

step "5. Crash points"
B=$WORK/b
mkdir "$B"
FLAGS="--snapshot-every 100 --checkpoint-every 20ms"
for spec in log-synced@50 apply-before@50 apply-mid@50 apply-after@50 checkpoint-mid@25 snapshot-copied snapshot-published; do
	point=${spec%@*}
	start "$B" "$spec" $FLAGS
	n=0
	while alive && [ $n -lt 5 ]; do
		"$BIN" propose --dir "$B" --n 400 --rate 200 --prefix "s5-$point-$n" --out "$WORK/s5-$point-$n.rec" >/dev/null ||
			fail "propose for $point"
		n=$((n + 1))
		sleep 0.2
	done
	alive && fail "$point did not fire in $n rounds of load"
	PID=""
	tail -1 "$B.err" | grep -q "^crash point $point\$" || fail "stderr does not name $point: $(tail -2 "$B.err")"
	start "$B" - $FLAGS
	out=$(run check --dir "$B" "$WORK"/s5-*.rec) || exit 1
	say "crash $point: $(say "$out" | tr '\n' '|' | sed 's/|$//; s/|/; /g')"
	stop
done

step "6. Restart from a log snapshot"
start "$A" -
out=$(run snapshot --dir "$A") || exit 1
say "$out"
S=$(say "$out" | sed -n 's/^snapshot at \([0-9]*\);.*/\1/p')
F=$(field "$A" first)
[ -n "$S" ] && [ "$F" = $((S + 1)) ] && [ "$F" -gt 1 ] || fail "log begins at $F after a snapshot at $S"
run propose --dir "$A" --n 20 --rate 100 --prefix s6 --out "$WORK/s6.rec" >/dev/null
say "log now $F..$(field "$A" last) after 20 more puts; entry 1, the voter entry, is gone"
kill9
start "$A" -
[ "$(field "$A" voters)" = "[1]" ] && [ "$(field "$A" leader)" = 1 ] || fail "no voter or no leader after restart"
say "after kill -9 and restart: voters $(field "$A" voters); leads at term $(field "$A" term)"
stop
rm -f "$A"/state.db*
start "$A" -
grep "^database rebuilt from snapshot $S and entries $((S + 1))\.\." "$A.out" || fail "database not rebuilt from snapshot $S"
run check --dir "$A" "$WORK/s3.rec" "$WORK/s4.rec" "$WORK/s6.rec"
stop

step "7. Smoke load (a smoke figure, not a benchmark)"
C=$WORK/c
mkdir "$C"
start "$C" -
out=$(run propose --dir "$C" --n 3000 --rate 300 --prefix s7 --out "$WORK/s7.rec") || exit 1
say "$out"
run check --dir "$C" "$WORK/s7.rec" >/dev/null
say "checkpoints: $(field "$C" checkpoints_background) background, $(field "$C" checkpoints_apply_loop) on the apply loop, 0 inside a commit (wal_autocheckpoint=0)"
say "WAL peak $(field "$C" wal_peak) frames; log sync: $(field "$C" log_sync)"
stop

say ""
say "PASS"
rm -rf "$WORK"
