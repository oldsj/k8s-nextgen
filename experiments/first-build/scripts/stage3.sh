#!/usr/bin/env bash
# The stage 3 demonstration (plans/stage3.md, "Slices"), one step per slice as
# each is built. It needs bash 3.2 and no jq or curl, works in a fresh
# temporary directory, prints each step's result, and on any failure prints the
# step and exits 1.
#
#   scripts/stage3.sh
#   NEXTGEN=/path/to/nextgen scripts/stage3.sh       # a prebuilt binary
#   STEPS="R 1" scripts/stage3.sh                    # only these steps
#
# Step R needs a binary from before slice R to compare with. It builds one from
# the commit BASE_REF (default: the commit the stage 3 plan was written at, the
# last before slice R) by exporting experiments/first-build at that commit into
# the work directory, or takes NEXTGEN_BASE, a prebuilt one.
#
# Step 1 builds three more binaries from this tree with `go build -overlay`, as
# stage 2 does, into the work directory: B and C as release 2, B1 as release 1
# with B's seed. It needs the source tree even when NEXTGEN is given.
#
# What the script relies on from nextgen, beyond stage 1's list (scripts/stage1.sh):
#   - `history --id ID` prints "rev R at index I by WRITER, STATE" per revision,
#     then "  FIELD = VALUE" lines.
#   - `get --id ID --at I` prints the object as of log index I, as `get` does.
#   - `server` prints a store's plan for this release before "running time
#     continues": a header line, then lines starting "  + kind", "  ~ kind",
#     "    + NAME (field ID)", "    + index on", "error[CODE]" for a refused
#     change, and "  cluster version F -> T"; then "finalize written at index".
#   - `status --field cluster_version`, and `log read --dir D --from 1` prints
#     one JSON line per log entry, a store entry under "entry".
#   - `debug seed --check` prints "ok sha256:..." or fails.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
EX=$ROOT/examples/stage1
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/stage3.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
BASE_REF=${BASE_REF:-6efc48e71826728d85a9c11ac8f4f21db9094771}
STEPS=${STEPS:-"R 1"}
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

if wants 1; then
	step "1. A store survives a newer release"
	# Binary A is this tree: release 1. B is release 2 with three compatible seed
	# changes: a new declared kind no code reads, a defaulted list field inserted
	# mid-list in domain, and an index on workload.image. C is B plus three
	# refused ones: a field's type changed (tenant.description), a field removed
	# (secret.provider) and a required field without a default (volume.owner).
	# B1 is B's seed under release 1. Each is an overlay build (plans/stage3.md,
	# slice 1, "The check's binaries"); the added files sort first in
	# internal/kinds, so their init runs before reads.go's.
	A=$BIN
	OV=$WORK/overlay
	KD=$ROOT/internal/kinds
	REL=$ROOT/internal/release/release.go
	mkdir -p "$OV"
	sed 's/^const Version = 1$/const Version = 2/' "$REL" >"$OV/release2.go"
	cmp -s "$REL" "$OV/release2.go" && fail "the release overlay changed nothing: release.go is not as expected"
	cat >"$OV/seed_b.go" <<'EOF'
package kinds

import (
	"bytes"
	"encoding/json"
)

// Release 2's seed changes for scripts/stage3.sh step 1. An overlay; never in the tree.
func init() {
	stage3Edit("domain", func(fs []any) []any {
		return stage3Insert(fs, "records_credential",
			`{"name":"keep_records","type":{"base":"list","elem":{"base":"string","max_len":300}},"default":[],"effect":"live"}`)
	})
	stage3Edit("workload", func(fs []any) []any {
		stage3Field(fs, "image")["indexed"] = true
		return fs
	})
	seedKinds = append(seedKinds, struct{ name, def string }{"release_note",
		`{"class":"declared","converges":"commit","fields":[{"name":"note","type":{"base":"string","max_len":200},"default":"","effect":"live"}]}`})
}

func stage3Edit(kind string, edit func([]any) []any) {
	for i := range seedKinds {
		if seedKinds[i].name != kind {
			continue
		}
		d := json.NewDecoder(bytes.NewReader([]byte(seedKinds[i].def)))
		d.UseNumber()
		var def map[string]any
		if err := d.Decode(&def); err != nil {
			panic(err)
		}
		def["fields"] = edit(def["fields"].([]any))
		b, err := json.Marshal(def)
		if err != nil {
			panic(err)
		}
		seedKinds[i].def = string(b)
		return
	}
	panic("stage 3 overlay: no seed kind " + kind)
}

func stage3Field(fs []any, name string) map[string]any {
	for _, f := range fs {
		if m := f.(map[string]any); m["name"] == name {
			return m
		}
	}
	panic("stage 3 overlay: no field " + name)
}

func stage3Insert(fs []any, after, field string) []any {
	var f any
	if err := json.Unmarshal([]byte(field), &f); err != nil {
		panic(err)
	}
	for i, x := range fs {
		if x.(map[string]any)["name"] == after {
			return append(fs[:i+1:i+1], append([]any{f}, fs[i+1:]...)...)
		}
	}
	panic("stage 3 overlay: no field " + after)
}

func stage3Remove(fs []any, name string) []any {
	for i, x := range fs {
		if x.(map[string]any)["name"] == name {
			return append(fs[:i:i], fs[i+1:]...)
		}
	}
	panic("stage 3 overlay: no field " + name)
}
EOF
	cat >"$OV/seed_c.go" <<'EOF'
package kinds

// Binary C's refused changes for scripts/stage3.sh step 1. An overlay; never in the tree.
func init() {
	stage3Edit("tenant", func(fs []any) []any {
		stage3Field(fs, "description")["type"] = map[string]any{"base": "int"}
		return fs
	})
	stage3Edit("secret", func(fs []any) []any { return stage3Remove(fs, "provider") })
	stage3Edit("volume", func(fs []any) []any {
		return stage3Insert(fs, "replacements", `{"name":"owner","type":{"base":"string","max_len":63},"required":true,"effect":"live"}`)
	})
}
EOF
	printf '{"Replace": {"%s": "%s", "%s": "%s"}}\n' "$REL" "$OV/release2.go" "$KD/aaa_stage3_b.go" "$OV/seed_b.go" >"$OV/b.json"
	printf '{"Replace": {"%s": "%s", "%s": "%s", "%s": "%s"}}\n' "$REL" "$OV/release2.go" "$KD/aaa_stage3_b.go" "$OV/seed_b.go" \
		"$KD/aab_stage3_c.go" "$OV/seed_c.go" >"$OV/c.json"
	printf '{"Replace": {"%s": "%s"}}\n' "$KD/aaa_stage3_b.go" "$OV/seed_b.go" >"$OV/b1.json"
	for x in b c b1; do
		(cd "$ROOT" && nice -n 19 go build -p 2 -overlay "$OV/$x.json" -o "$WORK/nextgen-$x" ./cmd/nextgen) >"$OV/build-$x.txt" 2>&1 ||
			fail "the $x build failed: $(cat "$OV/build-$x.txt")"
	done
	B=$WORK/nextgen-b
	C=$WORK/nextgen-c
	B1=$WORK/nextgen-b1
	say "built B and C (release 2) and B1 (B's seed at release 1) with go build -overlay"

	# entries DIR: the store entries in DIR's log (raft's own empty entries, one
	# per election, are not counted). finalizes DIR: the finalize entries.
	entries() { "$A" log read --dir "$1" --from 1 | grep -c '"entry":'; }
	finalizes() { "$A" log read --dir "$1" --from 1 | grep -c '"type":"finalize"'; }
	# copy NAME: a copy of S as A left it, with its secrets key.
	copy() {
		cp -R "$WORK/s0" "$WORK/$1" && cp "$WORK/s0.secrets.key" "$WORK/$1.secrets.key" || fail "copy $1"
		say "$WORK/$1"
	}
	# refused BIN DIR NAME: a server that must refuse the store: it exits non-zero
	# within 30 s and never serves. Its output is in $WORK/NAME.out and .err.
	refused() {
		local bin=$1 dir=$2 name=$3 i=0
		rm -f "$dir/nextgen.addr"
		NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" >"$WORK/$name.out" 2>"$WORK/$name.err" &
		PID=$!
		while kill -0 "$PID" 2>/dev/null; do
			[ -f "$dir/nextgen.addr" ] && fail "$name: the server served: $(cat "$WORK/$name.out")"
			i=$((i + 1))
			[ $i -gt 300 ] && fail "$name: the server still runs after 30 s"
			sleep 0.1
		done
		wait "$PID"
		CODE=$?
		PID=""
		[ "$CODE" != 0 ] || fail "$name: the server exited 0: $(cat "$WORK/$name.out")"
		[ ! -f "$dir/nextgen.addr" ] || fail "$name: the server wrote its address"
	}
	# objects BIN OUTDIR: each object A wrote, as `get` prints it without its kind
	# line, and the length of its history.
	objects() {
		local bin=$1 out=$2 k n t
		mkdir -p "$out"
		while read -r k n t; do
			nx 0 "$bin" get "$k" "$n" --tenant "$t"
			say "$OUT" | grep -v '^  kind ' >"$out/$k.$n"
			nx 0 "$bin" get "$k" "$n" --tenant "$t" --field id
			nx 0 "$bin" history --id "$OUT"
			say "$OUT" | grep -c '^rev ' >"$out/$k.$n.history"
		done <<EOF
tenant demo root
workload front demo
workload back demo
domain s root
EOF
	}
	# kindids BIN KIND: the kind's fields, "NAME ID" per line, as `get kind` shows them.
	kindids() {
		nx 0 "$1" get kind "$2" --tenant root
		say "$OUT" | sed -n 's/^       *\([0-9][0-9]*\) \([a-z_][a-z_]*\) .*/\2 \1/p'
	}
	# state BIN NAME [OBJECTS]: what assertions 3 to 6 check, for the server at
	# $D; it fails on any difference. With OBJECTS, the objects must read as
	# they did there instead of as A wrote them.
	state() {
		local bin=$1 name=$2 want=${3:-}
		[ "$(field cluster_version "$bin")" = 2 ] || fail "$name: cluster_version is $(field cluster_version "$bin")"
		[ "$(field failed_entries "$bin")" = 0 ] || fail "$name: failed_entries is $(field failed_entries "$bin")"
		# 3. The two changed kinds at revision 2, the new kind and every other at 1.
		nx 0 "$bin" list kind --tenant root
		LIST=$OUT
		[ "$(say "$LIST" | wc -l | tr -d ' ')" = 21 ] || fail "$name: list kind shows: $LIST"
		[ "$(say "$LIST" | grep -c 'kind revision 1$')" = 19 ] || fail "$name: not 19 kinds at revision 1: $LIST"
		[ "$(say "$LIST" | grep -c 'kind revision 2$')" = 2 ] || fail "$name: not 2 kinds at revision 2: $LIST"
		for k in domain workload; do
			say "$LIST" | grep -q "^$k .*kind revision 2\$" || fail "$name: $k is not at kind revision 2: $LIST"
		done
		say "$LIST" | grep -q '^release_note .*kind revision 1$' || fail "$name: release_note is not at kind revision 1: $LIST"
		# 4. Every object A wrote reads the same, the new field as [], with the same
		# identity, revision and history length.
		rm -rf "$WORK/$name.objects"
		objects "$bin" "$WORK/$name.objects"
		if [ -n "$want" ]; then
			diff -r "$want" "$WORK/$name.objects" >"$WORK/$name.diff" || fail "$name: an object reads differently: $(cat "$WORK/$name.diff")"
		else
			grep -q '^ *[0-9][0-9]* keep_records  *\[\]$' "$WORK/$name.objects/domain.s" || fail "$name: domain s's keep_records is not []: $(cat "$WORK/$name.objects/domain.s")"
			grep -v ' keep_records ' "$WORK/$name.objects/domain.s" >"$WORK/$name.objects/domain.s.old"
			mv "$WORK/$name.objects/domain.s.old" "$WORK/$name.objects/domain.s"
			diff -r "$WORK/a.objects" "$WORK/$name.objects" >"$WORK/$name.diff" || fail "$name: an object reads differently: $(cat "$WORK/$name.diff")"
		fi
		# 5. S's identities kept by name; the new field takes S's next_field.
		kindids "$bin" domain >"$WORK/$name.domain-ids"
		grep -v '^keep_records ' "$WORK/$name.domain-ids" | diff "$WORK/a.domain-ids" - >"$WORK/$name.diff" || fail "$name: domain's identities moved: $(cat "$WORK/$name.diff")"
		[ "$(grep '^keep_records ' "$WORK/$name.domain-ids")" = "keep_records $NEXT" ] || fail "$name: keep_records is not field $NEXT: $(cat "$WORK/$name.domain-ids")"
		kindids "$bin" workload >"$WORK/$name.workload-ids"
		diff "$WORK/a.workload-ids" "$WORK/$name.workload-ids" >"$WORK/$name.diff" || fail "$name: workload's identities moved: $(cat "$WORK/$name.diff")"
		say "$OUT" | grep -q '^ *1 image .*indexed' || fail "$name: workload.image is not indexed: $OUT"
		# An object in a shared table reports its kind's current revision.
		nx 0 "$bin" get kind domain --tenant root
		KR2=$(say "$OUT" | sed -n 's/^  describes  kind revision 2 (\(.*\))$/\1/p')
		[ -n "$KR2" ] || fail "$name: get kind domain does not describe kind revision 2: $OUT"
		nx 0 "$bin" get domain s --tenant root
		need "(kind revision $KR2)" "$name: domain s"
		# 6. The new kind's tables and indexes, and the one new index.
		[ "$(field schema_objects "$bin")" = $((SO + 6)) ] || fail "$name: schema_objects is $(field schema_objects "$bin"), want $SO + 6"
	}
	field() { nx 0 "${2:-$A}" status --field "$1"; say "$OUT"; }

	# 1. A makes S: stage 1's examples and one domain.
	D=$WORK/s
	start "$A" "$D"
	sed "s/NAME/demo/" "$EX/tenant.json" >"$WORK/demo.json"
	nx 0 "$A" apply -f "$WORK/demo.json" --tenant root
	nx 0 "$A" apply -f "$EX/front.json" --tenant demo
	nx 0 "$A" apply -f "$EX/back.json" --tenant demo
	sed 's/busybox:1.37/busybox:1.36/' "$EX/front.json" >"$WORK/front2.json"
	nx 0 "$A" apply -f "$WORK/front2.json" --tenant demo
	printf '{"changes": [{"op": "put", "kind": "domain", "name": "s", "fields": {"domain": "s.example.test", "certificates": "none"}}]}\n' >"$WORK/domain.json"
	nx 0 "$A" apply -f "$WORK/domain.json" --tenant root
	need committed "the domain"
	objects "$A" "$WORK/a.objects"
	kindids "$A" domain >"$WORK/a.domain-ids"
	kindids "$A" workload >"$WORK/a.workload-ids"
	nx 0 "$A" get kind domain --tenant root --field next_field
	NEXT=$OUT
	SO=$(field schema_objects)
	stop
	L0=$(entries "$D")
	[ "$(finalizes "$D")" = 0 ] || fail "A wrote a finalize entry"
	cp -R "$D" "$WORK/s0" && cp "$D.secrets.key" "$WORK/s0.secrets.key" || fail "copy S"
	say "1. S, made by A: a tenant, two workloads (front at two revisions), a domain; $L0 store entries, domain's next_field $NEXT, $SO schema objects"

	# 2. B starts on S: the plan, one finalize entry, then it serves.
	n0=$(wc -l <"$D.out")
	start "$B" "$D"
	tail -n +$((n0 + 1)) "$D.out" >"$WORK/b.out"
	OUT=$(cat "$WORK/b.out")
	need "release 2 brings this store forward from cluster version 1, in one finalize entry" "B's start"
	need "  + kind release_note: declared, 1 fields" "B's plan"
	need "  ~ kind domain revision 1 -> 2" "B's plan"
	need "    + keep_records (field $NEXT): list of string, default []" "B's plan"
	need "  ~ kind workload revision 1 -> 2" "B's plan"
	need "    + index on image (field 1)" "B's plan"
	need "  cluster version 1 -> 2" "B's plan"
	need "finalize written at index" "B's start"
	p=$(grep -n 'brings this store forward' "$WORK/b.out" | cut -d: -f1)
	r=$(grep -n '^running time continues' "$WORK/b.out" | cut -d: -f1)
	[ -n "$r" ] && [ "$p" -lt "$r" ] || fail "B's plan does not come before it serves: $OUT"
	sed -n "${p},/^finalize written/p" "$WORK/b.out" >"$WORK/b.plan"
	cat "$WORK/b.plan"
	[ "$(grep -c '^  [-+~] kind ' "$WORK/b.plan")" = 3 ] || fail "B's plan names other kinds: $OUT"
	[ "$(grep -c '^    ' "$WORK/b.plan")" = 2 ] || fail "B's plan names other changes: $OUT"
	[ "$(wc -l <"$WORK/b.plan" | tr -d ' ')" = 8 ] || fail "B's plan has other lines: $OUT"
	grep -q 'error\[' "$WORK/b.plan" && fail "B's plan refuses a change: $OUT"
	[ "$(field cluster_version "$B")" = 2 ] || fail "cluster_version is $(field cluster_version "$B")"
	[ "$(field failed_entries "$B")" = 0 ] || fail "failed_entries is $(field failed_entries "$B")"
	say "2. B printed the plan and wrote one finalize entry before serving; cluster_version 2, failed_entries 0"

	# 3 to 6.
	state "$B" b
	say "3. list kind: domain and workload at kind revision 2, release_note and the other 18 at 1"
	say "4. tenant demo, workloads front and back, domain s: the same through B, field by field, with the same identity, revision and history length; keep_records reads []"
	say "5. get kind domain: every field at S's identity; keep_records is field $NEXT, S's next_field"
	say "6. schema_objects $SO -> $((SO + 6)): the new kind's 5 and the index on workload.image"

	# 7. A put that sets the new field applies.
	printf '{"changes": [{"op": "put", "kind": "domain", "name": "s", "fields": {"domain": "s.example.test", "certificates": "none", "keep_records": ["old.s.example.test"]}}]}\n' >"$WORK/domain2.json"
	nx 0 "$B" apply -f "$WORK/domain2.json" --tenant root
	need committed "the put that sets keep_records"
	nx 0 "$B" get domain s --tenant root --field keep_records
	need "old.s.example.test" "keep_records after the put"
	[ "$(field failed_entries "$B")" = 0 ] || fail "the put failed an entry"
	nx 0 "$B" get domain s --tenant root
	need "(kind revision $KR2)" "domain s after the put"
	say "7. a put setting keep_records on domain s applied, under domain's kind revision 2: $(say "$OUT" | grep ' keep_records ')"
	objects "$B" "$WORK/b7.objects"

	# A backup of the brought-forward store, for assertion 10, in the form
	# backup.sh gives one (backup.sh needs GNU tools; this runs on macOS too): the
	# stopped server's newest snapshot and log, the token file, a MANIFEST with
	# each file's SHA-256, and the MAC that `nextgen backup mac` appends.
	nx 0 "$B" snapshot
	stop
	BK=$WORK/backup
	mkdir -p "$BK/server/snap" "$BK/server/raft/history"
	SNAP=$(cd "$D/snap" && ls -- *.snap | sort | tail -1)
	SNAP=${SNAP%.snap}
	cp -p "$D/snap/$SNAP.snap" "$D/snap/$SNAP.data" "$BK/server/snap/" || fail "copy the snapshot"
	cp -p "$D"/raft/*.seg "$BK/server/raft/" || fail "copy the log"
	for f in "$D"/raft/history/*.seg "$D/raft/retained" "$D/secrets.sealed"; do
		case $f in
		*/history/*) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/history/" ;;
		*/retained) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/" ;;
		*) [ -f "$f" ] && cp -p "$f" "$BK/server/" ;;
		esac
	done
	cp -p "$TOK" "$BK/tokens"
	OUT=$("$B" log verify --dir "$BK/server") || fail "log verify on the backup: $OUT"
	LAST=$(say "$OUT" | sed -n 's/^log ok: indexes [0-9]*\.\.\([0-9]*\) .*/\1/p')
	sum256() { if command -v shasum >/dev/null; then shasum -a 256 "$@"; else sha256sum "$@"; fi; }
	{
		say "snapshot_index $((16#$SNAP))"
		say "log_last $LAST"
		say "made $(date -u +%Y%m%dT%H%M%SZ)"
		(cd "$BK" && find . -type f ! -name MANIFEST | sort | while read -r f; do sum256 "$f"; done)
	} >"$BK/MANIFEST"
	OUT=$("$B" backup mac --dir "$BK" --secret-key "$D.secrets.key" 2>&1) || fail "backup mac: $OUT"

	# 8. A restart of B adds no entry.
	L1=$(entries "$D")
	[ "$L1" = $((L0 + 2)) ] || fail "the store went from $L0 to $L1 entries across the finalize and one put, want $((L0 + 2))"
	[ "$(finalizes "$D")" = 1 ] || fail "the log holds $(finalizes "$D") finalize entries"
	n0=$(wc -l <"$D.out")
	start "$B" "$D"
	tail -n +$((n0 + 1)) "$D.out" >"$WORK/b2.out"
	grep -q 'brings this store forward\|finalize written' "$WORK/b2.out" && fail "B's restart planned again: $(cat "$WORK/b2.out")"
	state "$B" b2 "$WORK/b7.objects"
	stop
	[ "$(entries "$D")" = "$L1" ] || fail "B's restart added $(($(entries "$D") - L1)) entries"
	say "8. B restarted: no plan, no entry ($L1 store entries, one of them the finalize), and the state of 3 to 6 again"

	# 9. The finalize entry's apply dies at the crash point; the restart applies it, all or nothing.
	CR=$(copy crash)
	NEXTGEN_CRASH=apply-rows@1 NEXTGEN_TEST_HOOKS=1 "$B" server --dir "$CR" --tokens "$TOK" --secret-key "$CR.secrets.key" >"$CR.out" 2>"$CR.err" &
	PID=$!
	wait "$PID" 2>/dev/null
	PID=""
	tail -1 "$CR.err" | grep -q "^crash point apply-rows\$" || fail "the crashed start's stderr does not name apply-rows: $(tail -3 "$CR.err")"
	[ ! -f "$CR/nextgen.addr" ] || fail "the crashed server wrote its address"
	grep -q 'brings this store forward' "$CR.out" || fail "B did not plan before the crash: $(cat "$CR.out")"
	n0=$(wc -l <"$CR.out")
	D=$CR
	start "$B" "$D"
	if [ "$(field cluster_version "$B")" = 1 ]; then
		nx 0 "$B" list kind --tenant root
		has "kind revision 2" && fail "cluster_version 1 with a kind at revision 2: $OUT"
		fail "the store is still at cluster version 1 after B's restart"
	fi
	state "$B" crash
	stop
	[ "$(finalizes "$D")" = 1 ] || fail "after the crash the log holds $(finalizes "$D") finalize entries"
	if tail -n +$((n0 + 1)) "$CR.out" | grep -q 'brings this store forward'; then
		how="the restart found the store at cluster version 1 and planned again"
	else
		how="the restart applied the logged finalize entry whole"
	fi
	say "9. a crash in the finalize entry's apply, then a restart ($how): cluster_version 2, failed_entries 0, the state of 3 to 6, and one finalize entry in the log"
	D=$WORK/s

	# 10. A refuses the brought-forward store, and its backup.
	refused "$A" "$D" a-on-b
	OUT=$(cat "$WORK/a-on-b.out" "$WORK/a-on-b.err")
	need "cluster version 2" "A on the brought-forward store"
	need "release 1" "A on the brought-forward store"
	need "P0506" "A on the brought-forward store"
	has "running time continues" && fail "A went on to serve: $OUT"
	say "10. A on the store: exit $CODE: $(tail -1 "$WORK/a-on-b.err")"
	"$A" restore --from "$BK" --secret-key "$D.secrets.key" --secret-key-to "$WORK/r10.secrets.key" --dir "$WORK/r10" \
		--tokens "$WORK/r10.tokens" >"$WORK/r10.out" 2>&1 && fail "A restored the brought-forward store's backup: $(tail -5 "$WORK/r10.out")"
	OUT=$(cat "$WORK/r10.out")
	need "cluster version 2" "A's restore"
	need "release 1" "A's restore"
	need "P0506" "A's restore"
	say "    A's restore of its backup: $(grep 'cluster version 2' "$WORK/r10.out" | tail -1)"

	# 11. C refuses a fresh copy of S, naming each refused change, and writes nothing.
	CC=$(copy c)
	L=$(entries "$CC")
	refused "$C" "$CC" c-on-s
	OUT=$(cat "$WORK/c-on-s.out" "$WORK/c-on-s.err")
	cat "$WORK/c-on-s.out"
	tail -1 "$WORK/c-on-s.err"
	need "error[P0508] ~ description (field 1): its type changes from string to int" "C's plan"
	need "error[P0509] - provider (field" "C's plan"
	need "error[P0510] + owner (field" "C's plan"
	need "3 changes are refused (P0508, P0509, P0510)" "C's refusal"
	[ "$(entries "$CC")" = "$L" ] || fail "C wrote $(($(entries "$CC") - L)) entries"
	[ "$(finalizes "$CC")" = 0 ] || fail "C wrote a finalize entry"
	D=$CC
	start "$A" "$D"
	[ "$(field cluster_version)" = 1 ] || fail "C's copy is at cluster version $(field cluster_version)"
	stop
	D=$WORK/s
	say "11. C refused the store with P0508, P0509 and P0510 and wrote nothing: $L store entries, cluster_version 1, and A opens it"

	# 12. The seed's pin.
	OUT=$("$A" debug seed --check 2>&1) || fail "debug seed --check on the tree: $OUT"
	need "ok sha256:" "debug seed --check"
	OUT=$("$B1" debug seed --check 2>&1) && fail "debug seed --check passed B's seed under release 1: $OUT"
	need "release 1's pin is" "B1's debug seed --check"
	say "12. debug seed --check: the tree $(say "$("$A" debug seed --check)"); B's seed under release 1 fails: $OUT"
	B1D=$(copy b1)
	refused "$B1" "$B1D" b1-on-s
	OUT=$(cat "$WORK/b1-on-s.out" "$WORK/b1-on-s.err")
	need "P0507" "B1 on S"
	say "    B1 on a copy of S, at its own release: $(tail -1 "$WORK/b1-on-s.err")"
	rm -rf "$OV" "$WORK/s0" "$WORK/crash" "$WORK/c" "$WORK/b1" "$WORK/r10" "$WORK/backups" "$B" "$C" "$B1"
	say "13. stages 1, 2 and 4: run on their own (scripts/stage1.sh, stage2.sh, stage4.sh)"
fi

nested_reads
say ""
say "PASS"
rm -rf "$WORK"
