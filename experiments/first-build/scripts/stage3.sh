#!/usr/bin/env bash
# The stage 3 demonstration (plans/stage3.md, "Slices"), one step per slice as
# each is built. It needs bash 3.2 and no jq or curl, works in a fresh
# temporary directory, prints each step's result, and on any failure prints the
# step and exits 1.
#
#   scripts/stage3.sh
#   NEXTGEN=/path/to/nextgen scripts/stage3.sh       # a prebuilt binary
#   STEPS="R" scripts/stage3.sh                      # only these steps
#
# Step R needs a binary from before slice R to compare with. It builds one from
# the commit BASE_REF (default: the commit the stage 3 plan was written at, the
# last before slice R) by exporting experiments/first-build at that commit into
# the work directory, or takes NEXTGEN_BASE, a prebuilt one.
#
# What the script relies on from nextgen, beyond stage 1's list (scripts/stage1.sh):
#   - `history --id ID` prints "rev R at index I by WRITER, STATE" per revision,
#     then "  FIELD = VALUE" lines.
#   - `get --id ID --at I` prints the object as of log index I, as `get` does.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
EX=$ROOT/examples/stage1
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/stage3.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
BASE_REF=${BASE_REF:-6efc48e71826728d85a9c11ac8f4f21db9094771}
STEPS=${STEPS:-"R"}
STEP=""
PID=""
D=$WORK/main
TOK=$WORK/tokens

say() { printf '%s\n' "$*"; }
step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a nested read of the store was reported: $NEXTGEN_READ_CHECK" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM

# Every server runs with the test hooks. A read begun by a goroutine that holds
# a view fails at the call site and is written here; the script fails on it.
export NEXTGEN_READ_CHECK=$WORK/nested-reads
nested_reads() {
	[ -s "$NEXTGEN_READ_CHECK" ] || return 0
	say "FAIL: a nested read of the store, by call site (the view held, then the read begun):" >&2
	sed -E 's/^.*holds a view opened at (.*) opens another read at ([^;]*);.*$/    \1  then  \2/' "$NEXTGEN_READ_CHECK" | sort -u >&2
	say "work directory kept: $WORK" >&2
	exit 1
}
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup() {
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start BIN DIR [FLAGS...]: start a server with the test hooks on, and wait
# until it is ready. Its stdout goes to DIR.out, its stderr to DIR.err.
start() {
	local bin=$1 dir=$2 i=0
	shift 2
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
}
stop() {
	kill -TERM "$PID"
	wait "$PID" || fail "server did not stop cleanly"
	PID=""
}

# nx WANT BIN ARGS...: run a client command against $D as the owner. Its output
# is in $OUT. Fails unless it exits WANT ("any" takes every exit code; the code
# is in $CODE).
OUT=""
CODE=0
nx() {
	local want=$1 bin=$2
	shift 2
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$bin" "$@" --dir "$D" 2>&1)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT"
	fi
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
[ -n "$TOKEN_owner" ] || fail "token add printed no token"

if wants R; then
	step "R. One read at a time: history and as-of reads through one view"
	# History and AsOf left the Store interface for the View (plans/stage3.md,
	# slice R). On one store, a binary from before the slice and this one must
	# print the same history and the same as-of objects for a stage 1 object.
	BASE=${NEXTGEN_BASE:-}
	if [ -z "$BASE" ]; then
		TOP=$(cd "$ROOT" && git rev-parse --show-toplevel) || fail "not in a git checkout; give NEXTGEN_BASE"
		mkdir -p "$WORK/base"
		(cd "$TOP" && git archive "$BASE_REF" experiments/first-build) | tar -x -C "$WORK/base" || fail "git archive $BASE_REF"
		(cd "$WORK/base/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-base" ./cmd/nextgen) || fail "go build at $BASE_REF"
		rm -rf "$WORK/base"
		BASE=$WORK/nextgen-base
		say "the binary from before the slice: built at $BASE_REF"
	fi

	# The stage 1 objects, written by the older binary: a workload that calls
	# another, at two revisions, and the one it calls.
	start "$BASE" "$D"
	sed "s/NAME/demo/" "$EX/tenant.json" >"$WORK/demo.json"
	nx 0 "$BASE" apply -f "$WORK/demo.json" --tenant root
	nx 0 "$BASE" apply -f "$EX/front.json" --tenant demo
	nx 0 "$BASE" get workload front --tenant demo --field id
	ID=$OUT
	nx 0 "$BASE" get workload front --tenant demo --field index
	AT1=$OUT
	nx 0 "$BASE" apply -f "$EX/back.json" --tenant demo
	sed 's/busybox:1.37/busybox:1.36/' "$EX/front.json" >"$WORK/front2.json"
	nx 0 "$BASE" apply -f "$WORK/front2.json" --tenant demo
	need committed "front at its second revision"
	nx 0 "$BASE" get workload front --tenant demo --field index
	AT2=$OUT
	say "workload front $ID: revision 1 at index $AT1, revision 2 at index $AT2"

	# show BIN FILE: every read this step compares, with its exit code.
	show() {
		local bin=$1 f=$2 at
		: >"$f"
		nx any "$bin" history --id "$ID"
		printf '$ history --id ID: exit %s\n%s\n' "$CODE" "$OUT" >>"$f"
		for at in "$AT1" "$AT2" 1.1; do
			nx any "$bin" get --id "$ID" --at "$at"
			printf '$ get --id ID --at %s: exit %s\n%s\n' "$at" "$CODE" "$OUT" >>"$f"
		done
		nx any "$bin" get --id "$ID"
		printf '$ get --id ID: exit %s\n%s\n' "$CODE" "$OUT" >>"$f"
	}
	show "$BASE" "$WORK/before.txt"
	stop
	start "$BIN" "$D"
	show "$BIN" "$WORK/after.txt"
	stop
	cat "$WORK/after.txt"
	grep -q 'image = "docker.io/library/busybox:1.37"' "$WORK/after.txt" || fail "the history lacks revision 1's image"
	grep -q 'image = "docker.io/library/busybox:1.36"' "$WORK/after.txt" || fail "the history lacks revision 2's image"
	[ "$(grep -c '^rev ' "$WORK/after.txt")" = 2 ] || fail "the history does not hold two revisions"
	diff "$WORK/before.txt" "$WORK/after.txt" >"$WORK/diff.txt" || fail "the output changed across slice R: $(cat "$WORK/diff.txt")"
	say "history --id and get --at (at both revisions, and before the object existed): the same output before and after the slice"
fi

nested_reads
say ""
say "PASS"
rm -rf "$WORK"
