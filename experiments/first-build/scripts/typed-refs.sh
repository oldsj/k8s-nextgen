#!/usr/bin/env bash
# The typed references demonstration (plans/typed-references.md, "Slices"), one
# step per slice as each is built. It needs bash 3.2 and no jq or curl, works in
# a fresh temporary directory, prints each step's result, and on any failure
# prints the step and exits 1.
#
#   scripts/typed-refs.sh
#   NEXTGEN=/path/to/nextgen scripts/typed-refs.sh   # a prebuilt binary
#   STEPS="1" scripts/typed-refs.sh                  # only these steps (default: 1)
#
# Step 1 (slice 1): references inside records, for any kind. In tenant
# root/demo a person declares kind backup with sources, a list of records
# {volume: ref volume, path: string} (examples/typed-refs). It needs no node.
#
# What the script relies on from nextgen, beyond stage 1's and stage 3's lists
# (scripts/stage1.sh, scripts/stage3.sh):
#   - `plan` and `apply` print, under "references", one line per reference:
#     "OBJ.FIELD[POS] -> NAME (unresolved)", "-> NAME (new in this changeset)" or
#     "-> NAME ID"; a reference inside a list of records reads
#     "OBJ.FIELD[POS].SUB".
#   - `get` prints "  references" then "    FIELD[POS].SUB -> NAME TARGET|unresolved"
#     for a reference inside a record, and `--field FIELD.SUB.resolved` prints its
#     targets.
#   - a refused delete prints "error[P0301] NAME: KIND OBJ ID depends on it
#     through FIELD[POS].SUB; ...".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
X=$ROOT/examples/typed-refs
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/typed-refs.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEPS=${STEPS:-"1"}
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

# start DIR: start a server with the test hooks on, and wait until it is ready.
start() {
	local dir=$1 i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" >>"$dir.out" 2>>"$dir.err" &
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

# nx WANT ARGS...: run a client command against $D as the owner. Its output is
# in $OUT. Fails unless it exits WANT ("any" takes every exit code).
OUT=""
CODE=0
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT"
	fi
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
# at FILE TENANT: apply FILE as the owner; prints the index it committed at.
at() {
	nx 0 apply -f "$1" --tenant "$2"
	need committed "$1"
	say "$OUT" | sed -n 's/^committed at index //p'
}
last() { nx 0 status --field last; say "$OUT"; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
[ -n "$TOKEN_owner" ] || fail "token add printed no token"

if wants 1; then
	step "1. References inside records, for any kind"
	start "$D"
	sed "s/NAME/demo/" "$ROOT/examples/stage3/tenant.json" >"$WORK/demo.json"
	at "$WORK/demo.json" root >/dev/null
	at "$X/kind-backup.json" demo >/dev/null
	vol() { printf '{"changes": [{"op": "put", "kind": "volume", "name": "%s", "fields": {"class": "pinned", "size": "64Mi"}}]}\n' "$1" >"$WORK/vol-$1.json"; }
	vol db
	vol db2

	# 1. A backup naming volumes db and db2, which do not exist yet: the plan
	# shows each reference unresolved, and apply succeeds (a person's reference
	# waits, decision 4).
	nx 0 plan -f "$X/nightly.json" --tenant demo
	need "nightly.sources[0].volume -> db (unresolved)" "plan of backup nightly"
	need "nightly.sources[1].volume -> db2 (unresolved)" "plan of backup nightly"
	P1=$(say "$OUT" | grep 'nightly.sources\[0\].volume')
	IN=$(at "$X/nightly.json" demo)
	nx 0 get backup nightly --tenant demo --field sources.volume.resolved
	[ "$OUT" = "unresolved unresolved" ] || fail "sources.volume.resolved after apply is \"$OUT\", want \"unresolved unresolved\""
	say "1. plan:$P1; apply committed at index $IN; sources.volume.resolved: unresolved unresolved"

	# 2. Volume db: the backup's reference resolves in the volume's own entry.
	ID=$(at "$WORK/vol-db.json" demo)
	nx 0 get volume db --tenant demo --field id
	DB=$OUT
	nx 0 get backup nightly --tenant demo
	need "sources[0].volume -> db $DB" "get backup nightly"
	need "sources[1].volume -> db2 unresolved" "get backup nightly"
	G2=$(say "$OUT" | grep 'sources\[0\].volume' | sed 's/^ *//')
	nx 0 get backup nightly --tenant demo --at "$ID" --field sources.volume.resolved
	[ "$OUT" = "$DB unresolved" ] || fail "at db's index $ID, sources.volume.resolved is \"$OUT\", want \"$DB unresolved\""
	nx 0 get backup nightly --tenant demo --at "$IN" --field sources.volume.resolved
	[ "$OUT" = "unresolved unresolved" ] || fail "at the backup's index $IN, sources.volume.resolved is \"$OUT\""
	say "2. volume db committed at index $ID; get backup nightly: $G2; at $IN unresolved, at $ID resolved to db"

	# 3. Deleting volume db is refused, naming the backup and the sub-field; the
	# store's last index does not move.
	L=$(last)
	nx 0 get backup nightly --tenant demo --field id
	NB=$OUT
	nx any delete volume db --tenant demo
	[ "$CODE" != 0 ] || fail "delete volume db was applied: $OUT"
	need "error[P0301] db: backup nightly $NB depends on it through sources[0].volume; change or delete nightly in the same changeset" "delete volume db"
	R3=$(say "$OUT" | grep 'error\[P0301\]')
	[ "$(last)" = "$L" ] || fail "the refused delete moved the last index from $L to $(last)"
	say "3. $R3 (last index still $L)"

	# 4. With db2 there too, nightly's two sources reordered: as of the index
	# before, get shows the old order's references and targets; diff --id shows
	# the change.
	I4a=$(at "$WORK/vol-db2.json" demo)
	nx 0 get volume db2 --tenant demo --field id
	DB2=$OUT
	nx 0 get backup nightly --tenant demo --field sources.volume.resolved
	[ "$OUT" = "$DB $DB2" ] || fail "before the reorder sources.volume.resolved is \"$OUT\", want \"$DB $DB2\""
	I4=$(at "$X/nightly-reordered.json" demo)
	nx 0 get backup nightly --tenant demo
	need "sources[0].volume -> db2 $DB2" "get backup nightly after the reorder"
	need "sources[1].volume -> db $DB" "get backup nightly after the reorder"
	nx 0 get backup nightly --tenant demo --at "$I4a"
	need "as of index $I4a" "get backup nightly --at $I4a"
	need "sources[0].volume -> db $DB" "get backup nightly --at $I4a"
	need "sources[1].volume -> db2 $DB2" "get backup nightly --at $I4a"
	nx 0 diff --from "$I4a" --to "$I4" --id "$NB"
	need "~ backup nightly $NB" "diff --id"
	need "sources (field" "diff --id"
	D4=$(say "$OUT" | grep 'sources (field' | sed 's/^ *//')
	say "4. reordered at $I4; get --at $I4a: sources[0].volume -> db, sources[1].volume -> db2; diff: $D4"

	# 5. One changeset deletes db and rewrites nightly without it.
	I5=$(at "$X/drop-db.json" demo)
	nx 0 get backup nightly --tenant demo --field sources.volume.resolved
	[ "$OUT" = "$DB2" ] || fail "after the delete of db sources.volume.resolved is \"$OUT\", want \"$DB2\""
	nx 0 get --id "$DB" --field state
	S5=$OUT
	say "5. delete volume db and put nightly without it: committed at $I5; volume db is $S5; nightly refers to db2 alone"

	# 7. A convert step on sources is refused P0518, naming references. (Before 6,
	# which drops the field.)
	L=$(last)
	nx any apply -f "$X/kind-backup-convert.json" --tenant demo
	[ "$CODE" != 0 ] || fail "the convert of sources was applied: $OUT"
	need "error[P0518]" "the convert of sources"
	need "sources holds references; converting references is not built in this stage" "the convert of sources"
	R7=$(say "$OUT" | grep 'error\[P0518\]' | head -1)
	[ "$(last)" = "$L" ] || fail "the refused convert moved the last index"

	# 6. A tenant migration drops sources; then volume db2, which sources named,
	# can be deleted: no reference set is left behind.
	I6=$(at "$X/kind-backup-drop.json" demo)
	nx 0 get backup nightly --tenant demo
	has "references" && fail "get backup nightly lists references after sources was dropped: $OUT"
	has "sources" && fail "get backup nightly still has sources: $OUT"
	nx 0 delete volume db2 --tenant demo
	need committed "delete volume db2"
	nx 0 get --id "$DB2" --field state
	S6=$OUT
	say "6. the migration dropping sources committed at $I6; get backup nightly lists no reference; delete volume db2 applied (db2 is $S6)"
	say "7. $R7"
	stop
	nested_reads

	# 8. The store's conformance check, with its case for a list of records
	# holding references.
	OUT=$(NEXTGEN_READ_CHECK="$WORK/conf.nested" "$BIN" debug conformance --dir "$WORK/conf" 2>"$WORK/conf.err") ||
		fail "debug conformance: $OUT $(grep -v '^raft' "$WORK/conf.err" | tail -3)"
	need "ok refhistory" "debug conformance"
	need "ok records" "debug conformance"
	[ "$(wc -l <"$WORK/conf.nested" | tr -d ' ')" = 1 ] || fail "the conformance run reported other nested reads than its own check's: $(cat "$WORK/conf.nested")"
	say "8. debug conformance: $(say "$OUT" | grep '^ok ' | tr '\n' ' ')"
	say "   stages 1 to 4 and stage3.sh: run on their own"
fi

say ""
say "PASS"
rm -rf "$WORK"
