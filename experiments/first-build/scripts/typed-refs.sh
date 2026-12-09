#!/usr/bin/env bash
# The typed references demonstration (plans/typed-references.md, "Slices"), one
# step per slice as each is built. It needs bash 3.2 and no jq or curl, works in
# a fresh temporary directory, prints each step's result, and on any failure
# prints the step and exits 1.
#
#   scripts/typed-refs.sh
#   NEXTGEN=/path/to/nextgen scripts/typed-refs.sh   # a prebuilt binary
#   STEPS="1" scripts/typed-refs.sh                  # only these steps (default: 1 2)
#
# Step 1 (slice 1): references inside records, for any kind. In tenant
# root/demo a person declares kind backup with sources, a list of records
# {volume: ref volume, path: string} (examples/typed-refs). It needs no node.
#
# Step 2 (slice 2): a workload's secrets and volumes are references (release
# 3). It runs a fake node, and needs a release 2 binary for its older store:
# NEXTGEN_R2, a prebuilt one, or one built from R2_REF (default: commit
# 1f7aa12, the tree the plan was written at) by exporting experiments/first-build
# at that commit into the work directory.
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
STEPS=${STEPS:-"1 2"}
R2_REF=${R2_REF:-1f7aa12}
FPID=""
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
	if [ -n "$FPID" ]; then
		kill -9 "$FPID" 2>/dev/null
		wait "$FPID" 2>/dev/null
	fi
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start DIR [BINARY]: start a server with the test hooks on, and wait until it is ready.
start() {
	local dir=$1 bin=${2:-$BIN} i=0
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" >>"$dir.out" 2>>"$dir.err" &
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
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "${NXBIN:-$BIN}" "$@" --dir "$D" 2>&1)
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

# fake DIR SERVER-DIR: run the fake node n1 against the server in SERVER-DIR, its
# workload pg running; its output is DIR/log.
fake() {
	mkdir -p "$1"
	"$BIN" fake run --server "http://$(cat "$2/nextgen.addr")" --node n1 --token "$TOKEN_n1" --dir "$1" --script "pg=ok" >>"$1/log" 2>&1 &
	FPID=$!
}
stopfake() {
	kill -TERM "$FPID" 2>/dev/null
	wait "$FPID" 2>/dev/null
	FPID=""
}
# waitlog FILE PATTERN: wait up to 30 s for a line matching PATTERN in FILE.
waitlog() {
	local i=0
	until grep -Eq "$2" "$1" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "no line /$2/ in $1 within 30 s: $(tail -5 "$1" 2>/dev/null)"
		sleep 0.1
	done
}
# what the fake node is given for pg: its volume and its secret, as it prints them.
given() { grep -E '^(volume demo/db |secret pg/0 )' "$1" | sort -u; }
# pgsetup: tenant demo, secret pgpass, volume db and workload pg, run on the fake node.
pgsetup() {
	at "$WORK/demo.json" root >/dev/null
	nx 0 secret set pgpass --tenant demo < <(printf '%s' "pg-password")
	need "secret root/demo/pgpass: version 1" "secret set pgpass"
}

if wants 2; then
	step "2. A workload's secrets and volumes"
	TOKEN_n1=$("$BIN" token add --file "$TOK" --node n1 | tail -1)
	[ -n "$TOKEN_n1" ] || fail "token add --node n1 printed no token"
	sed "s/NAME/demo/" "$ROOT/examples/stage3/tenant.json" >"$WORK/demo.json"
	D=$WORK/s2
	start "$D"
	pgsetup

	# 1. Workload pg with volume db and secret pgpass: plan lists both references,
	# the volume new in the changeset and the secret resolved; get shows both with
	# their targets; the fake node runs pg.
	nx 0 get secret pgpass --tenant demo --field id
	SP=$OUT
	nx 0 plan -f "$X/pg.json" --tenant demo
	need "pg.mounts[0].volume -> db (new in this changeset)" "plan of pg"
	need "pg.secrets[0].secret -> pgpass $SP" "plan of pg"
	P1=$(say "$OUT" | grep -E 'pg\.(mounts|secrets)\[0\]' | sed 's/^ *//' | tr '\n' ';')
	at "$X/pg.json" demo >/dev/null
	nx 0 get volume db --tenant demo --field id
	DB=$OUT
	nx 0 get workload pg --tenant demo --field id
	PG=$OUT
	nx 0 get workload pg --tenant demo
	need "mounts[0].volume -> db $DB" "get workload pg"
	need "secrets[0].secret -> pgpass $SP" "get workload pg"
	fake "$WORK/f2" "$D"
	waitlog "$WORK/f2/log" '^volume demo/db attached$'
	waitlog "$WORK/f2/log" '^secret pg/0 generation 1: pgpass version 1 '
	stopfake
	given "$WORK/f2/log" >"$WORK/given3"
	say "1. plan: $P1 get workload pg: mounts[0].volume -> db $DB, secrets[0].secret -> pgpass $SP; the fake node:"
	sed 's/^/     /' "$WORK/given3"

	# 2. Missing: a volume nope is refused R0304 at mounts[0].volume, a secret
	# nope with the secret-reference refusal (P0501) at secrets[0].secret.
	wl() { printf '{"changes": [{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37", %s}}]}\n' "$1" "$2" >"$WORK/wl-$1.json"; }
	wl w2 '"mounts": [{"volume": "nope", "path": "/data"}]'
	nx 2 plan -f "$WORK/wl-w2.json" --tenant demo
	need "error[R0304] w2.mounts[0].volume: w2 attaches volume nope, which tenant root/demo does not have" "a volume that does not exist"
	R2a=$(say "$OUT" | grep 'error\[R0304\]')
	wl w3 '"secrets": [{"secret": "nope", "field": "value", "path": "/run/secrets/x"}]'
	nx 2 plan -f "$WORK/wl-w3.json" --tenant demo
	need "error[P0501] w3.secrets[0].secret: there is no secret nope in tenant root/demo" "a secret that does not exist"
	R2b=$(say "$OUT" | grep 'error\[P0501\]')
	say "2. $R2a"
	say "   $R2b"

	# 3. Wrong kind: a secret reference naming volume db.
	wl w4 '"secrets": [{"secret": "db", "field": "value", "path": "/run/secrets/x"}]'
	nx 2 plan -f "$WORK/wl-w4.json" --tenant demo
	need "error[P0501] w4.secrets[0].secret: there is no secret db in tenant root/demo" "a secret reference naming a volume"
	need "  db is a volume, not a secret" "a secret reference naming a volume"
	say "3. $(say "$OUT" | grep -A1 'error\[P0501\]' | tr '\n' '|')"

	# 4. Across tenants: secret rootonly is in root; a workload in root/demo
	# naming it is refused, with the tenant it is in.
	nx 0 secret set rootonly --tenant root < <(printf '%s' "root-only")
	need "secret root/rootonly: version 1" "secret set rootonly"
	wl w5 '"secrets": [{"secret": "rootonly", "field": "value", "path": "/run/secrets/x"}]'
	nx 2 plan -f "$WORK/wl-w5.json" --tenant demo
	need "error[P0501] w5.secrets[0].secret: there is no secret rootonly in tenant root/demo" "a secret in another tenant"
	need "  secret rootonly is in root; a reference does not reach another tenant (offers are not built)" "a secret in another tenant"
	say "4. $(say "$OUT" | grep -A1 'error\[P0501\]' | tr '\n' '|')"

	# 5. Deleting what pg refers to is refused by the one rule, naming pg and the
	# sub-field; the last index does not move.
	L=$(last)
	nx 2 delete secret pgpass --tenant demo
	need "error[P0301] pgpass: workload pg $PG depends on it through secrets[0].secret; change or delete pg in the same changeset" "delete secret pgpass"
	R5a=$(say "$OUT" | grep 'error\[P0301\]')
	nx 2 delete volume db --tenant demo
	need "error[P0301] db: workload pg $PG depends on it through mounts[0].volume; change or delete pg in the same changeset" "delete volume db"
	R5b=$(say "$OUT" | grep 'error\[P0301\]')
	[ "$(last)" = "$L" ] || fail "a refused delete moved the last index from $L to $(last)"
	say "5. $R5a"
	say "   $R5b (last index still $L)"

	# 6. One changeset deletes pg and db.
	I6=$(at "$X/drop-pg.json" demo)
	nx 0 get --id "$DB" --field state
	S6=$OUT
	# With nothing referring to it, a secret's delete is still refused: its
	# values would stay in the provider (a shortcut of this slice).
	nx 2 delete secret pgpass --tenant demo
	need "error[P0403] pgpass: a secret object is not deleted by apply or delete in this stage" "delete secret pgpass once pg is gone"
	say "6. delete workload pg and volume db in one changeset: committed at $I6; db is $S6"
	say "   then $(say "$OUT" | grep 'error\[P0403\]' | cut -c1-110)..."

	# 7. As of the index before, pg's references and their targets.
	nx 0 get workload pg --tenant demo --at "$L"
	say "$OUT" | grep -Eq "^as of index ([0-9]+\.)?$L," || fail "get workload pg --at $L is not as of index $L: $(say "$OUT" | head -1)"
	need "mounts[0].volume -> db $DB" "get workload pg --at $L"
	need "secrets[0].secret -> pgpass $SP" "get workload pg --at $L"
	say "7. get workload pg --at $L: $(say "$OUT" | grep -E '(mounts|secrets)\[0\]' | sed 's/^ *//' | tr '\n' ';')"
	stop
	nested_reads

	# 8. An older store: one made by the release 2 binary, with the same workload
	# run on the same fake node, is refused at start by this build, before
	# admission opens, and its store entries are unchanged. What the fake node was
	# given under release 2 is what it was given under this build (point 1).
	R2=${NEXTGEN_R2:-}
	if [ -z "$R2" ]; then
		TOP=$(cd "$ROOT" && git rev-parse --show-toplevel) || fail "not in a git checkout; give NEXTGEN_R2"
		mkdir -p "$WORK/r2src"
		(cd "$TOP" && git archive "$R2_REF" experiments/first-build) | tar -x -C "$WORK/r2src" || fail "git archive $R2_REF"
		(cd "$WORK/r2src/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-r2" ./cmd/nextgen) || fail "go build at $R2_REF"
		rm -rf "$WORK/r2src"
		R2=$WORK/nextgen-r2
	fi
	"$R2" debug seed --check | grep -q '^ok ' || fail "the release 2 binary's seed check: $("$R2" debug seed --check 2>&1)"
	D=$WORK/r2
	NXBIN=$R2
	start "$D" "$R2"
	pgsetup
	at "$X/pg.json" demo >/dev/null
	fake "$WORK/f2r" "$D"
	waitlog "$WORK/f2r/log" '^volume demo/db attached$'
	waitlog "$WORK/f2r/log" '^secret pg/0 generation 1: pgpass version 1 '
	stopfake
	nx 0 status --field cluster_version
	[ "$OUT" = 2 ] || fail "the release 2 binary's store is at cluster version $OUT"
	stop
	NXBIN=""
	given "$WORK/f2r/log" >"$WORK/given2"
	diff "$WORK/given2" "$WORK/given3" >"$WORK/given.diff" || fail "the fake node was given pg differently under release 2: $(cat "$WORK/given.diff")"
	entries() { "$BIN" log read --dir "$1" --from 1 | grep -c '"entry":'; }
	E0=$(entries "$D")
	n0=$(wc -l <"$D.out")
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >>"$D.out" 2>>"$D.err"
	C8=$?
	[ "$C8" != 0 ] || fail "this build served the release 2 store"
	[ -f "$D/nextgen.addr" ] && fail "this build opened the API on the release 2 store"
	OUT=$(tail -n +$((n0 + 1)) "$D.out")
	need "release 3 refuses this store at cluster version 2, and writes nothing. The plan:" "the start on the release 2 store"
	need "error[P0508] ~ mounts (field 11): its sub-field volume (field 18) changes type from string to ref to volume" "the start on the release 2 store"
	need "error[P0508] ~ secrets (field 12): its sub-field secret (field 20) changes type from string to ref to secret" "the start on the release 2 store"
	need "error[P0514] - diagnosis R0303" "the start on the release 2 store"
	ERR=$(grep 'does not bring this store forward' "$D.err" | tail -1)
	[ -n "$ERR" ] || fail "the refusal's reason is not in the server's errors: $(tail -3 "$D.err")"
	E1=$(entries "$D")
	[ "$E1" = "$E0" ] || fail "the refused start changed the store's entries from $E0 to $E1"
	NXBIN=$R2
	start "$D" "$R2"
	nx 0 get workload pg --tenant demo --field image
	[ "$OUT" = "docker.io/library/postgres:17" ] || fail "the release 2 binary no longer reads its store: $OUT"
	stop
	NXBIN=""
	say "8. the fake node was given the same volume and secret lines under release 2; this build on the release 2 store exits $C8 before serving:"
	say "$(tail -n +$((n0 + 1)) "$D.out" | grep -E 'refuses|error\[')" | sed 's/^/     /'
	say "   ${ERR#nextgen server: }"
	say "   store entries $E0 before and $E1 after; the release 2 binary still serves it"

	# 9. The seed's pin.
	OUT=$("$BIN" debug seed --check 2>&1) || fail "debug seed --check: $OUT"
	need "ok sha256:" "debug seed --check"
	say "9. debug seed --check: $OUT; stages 1 to 4: run on their own"
fi

say ""
say "PASS"
rm -rf "$WORK"
