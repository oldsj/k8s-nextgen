#!/usr/bin/env bash
# The stage 3 demonstration (plans/stage3.md, "Slices"), one step per slice as
# each is built. It needs bash 3.2 and no jq or curl, works in a fresh
# temporary directory, prints each step's result, and on any failure prints the
# step and exits 1.
#
#   scripts/stage3.sh
#   NEXTGEN=/path/to/nextgen scripts/stage3.sh       # a prebuilt binary
#   STEPS="R 1" scripts/stage3.sh                    # only these steps (default: R 1 2 3 4)
#
# Step R needs a binary from before slice R to compare with. It builds one from
# the commit BASE_REF (default: the commit the stage 3 plan was written at, the
# last before slice R) by exporting experiments/first-build at that commit into
# the work directory, or takes NEXTGEN_BASE, a prebuilt one. Since release 3
# starts only on a fresh store (plans/typed-references.md, decision 12), this
# build refuses that binary's store, and the reads are compared with those of a
# store this build writes with the same changesets.
#
# Step 1 builds three more binaries from this tree with `go build -overlay`, as
# stage 2 does, into the work directory: B and C as the release one above this
# tree's, B1 as this tree's release with B's seed. It needs the source tree
# even when NEXTGEN is given. Step 2 builds B too, unless step 1 left it.
#
# Step 1's sub-step 14 needs a binary of an earlier release whose seed is not
# this tree's. It builds one from PREV_REF (default: the last commit of release
# 5) as step R does, or takes NEXTGEN_PREV, a prebuilt one. This build refuses
# its store before it writes anything (P0512 since release 8, P0522 before).
# Sub-step 15 builds one more overlay of this tree, its release with one
# controller declaration changed and every kind as it is, whose store this build
# refuses for the declarations alone (P0522).
#
# Step 3 needs a binary from before slice 3 (release 1). It builds one from
# SLICE2_REF (default: the commit slice 3 was built on) as step R does, or takes
# NEXTGEN_SLICE2, a prebuilt one. This build refuses its store (decision 12).
#
# Step 4, the first demonstration's steps 5 and 6 in both orders, reuses step
# 2's history (h_setup, h_step5) on a fresh store per order, and needs only A.
#
# What the script relies on from nextgen, beyond stage 1's list (scripts/stage1.sh):
#   - `history --id ID` prints "rev R at index I by WRITER, STATE" per revision,
#     then "  FIELD = VALUE" lines.
#   - `get --id ID --at I` prints the object as of log index I, as `get` does.
#   - `get KIND NAME --at I|TIME` and `list KIND --at I|TIME` print "as of index
#     G.I, commit time T" first; `list --at` prints "    FIELD = VALUE" under
#     each object. `get` prints "  references" then "    FIELD[POS] -> NAME
#     TARGET|unresolved".
#   - `diff --from A --to B (--id ID | --tenant T)` prints a header line, then
#     "+ KIND NAME ID (new)", "~ KIND NAME ID" with "    FIELD (field N): OLD ->
#     NEW" lines, and "- KIND NAME ID (retired)".
#   - `apply` prints "committed at index G.I".
#   - `server` prints a store's plan for this release before "running time
#     continues": a header line, then lines starting "  + kind", "  ~ kind",
#     "    + NAME (field ID)", "    + index on", "error[CODE]" for a refused
#     change, and "  cluster version F -> T"; then "finalize written at index".
#   - `status --field cluster_version`, and `log read --dir D --from 1` prints
#     one JSON line per log entry, a store entry under "entry".
#   - `debug seed --check` prints "ok sha256:..." or fails.
#   - `debug store --dir D --kind K` prints "K revision N: C live (...)" per
#     revision of the kind; `decisions --from I --target ID --count` prints a count.
#   - `plan` prints, for a change to a kind, "migration of kind K: revision F ->
#     T, ..." then its lines, "  tenant T: N objects rewritten" with one
#     "    K NAME ID (writer W): CHANGES" line per object, "  warning[W0801]: ..."
#     per other tenant, "  N objects rewritten", and "  entry size N bytes, of a
#     migration limit of M". `apply` adds "N objects rewritten ..." and warnings.
#   - `list KIND` prints "NAME  ID  rev R  WRITER  STATE" per object.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
EX=$ROOT/examples/stage1
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/stage3.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
BASE_REF=${BASE_REF:-6efc48e71826728d85a9c11ac8f4f21db9094771}
SLICE2_REF=${SLICE2_REF:-5b75c17c804a802e08f5db5ed4d90ff1333711c2}
PREV_REF=${PREV_REF:-fc3d7a7786254e162d6dae188065d6ebf6a72708}
STEPS=${STEPS:-"R 1 2 3 4"}
# RA: this tree's release. RB: one above it, for step 1's overlays.
RA=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$ROOT/internal/release/release.go")
RB=$((RA + 1))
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

# Binary A is this tree: release RA, read from release.go (3 since typed
# references, slice 2). B is release RB, one above, with three compatible seed
# changes: a new declared kind no code reads, a defaulted list field inserted
# mid-list in domain, and an index on workload.image. C is B plus three
# refused ones: a field's type changed (tenant.description), a field removed
# (secret.provider) and a required field without a default (volume.owner).
# B1 is B's seed under release RA. Each is an overlay build (plans/stage3.md,
# slice 1, "The check's binaries"); the added files sort first in
# internal/kinds, so their init runs before reads.go's.
#
# overlays NAME...: build the named ones of them (b, c, b1) into $WORK/nextgen-NAME,
# unless built already. Steps 1 and 2 use them.
overlays() {
	local OV=$WORK/overlay KD=$ROOT/internal/kinds REL=$ROOT/internal/release/release.go
	mkdir -p "$OV"
	sed "s/^const Version = $RA\$/const Version = $RB/" "$REL" >"$OV/release-b.go"
	cmp -s "$REL" "$OV/release-b.go" && fail "the release overlay changed nothing: release.go is not as expected"
	cat >"$OV/seed_b.go" <<'EOF'
package kinds

import (
	"bytes"
	"encoding/json"
)

// Release 3's seed changes for scripts/stage3.sh step 1. An overlay; never in the tree.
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
	printf '{"Replace": {"%s": "%s", "%s": "%s"}}\n' "$REL" "$OV/release-b.go" "$KD/aaa_stage3_b.go" "$OV/seed_b.go" >"$OV/b.json"
	printf '{"Replace": {"%s": "%s", "%s": "%s", "%s": "%s"}}\n' "$REL" "$OV/release-b.go" "$KD/aaa_stage3_b.go" "$OV/seed_b.go" \
		"$KD/aab_stage3_c.go" "$OV/seed_c.go" >"$OV/c.json"
	printf '{"Replace": {"%s": "%s"}}\n' "$KD/aaa_stage3_b.go" "$OV/seed_b.go" >"$OV/b1.json"
	for x in "$@"; do
		[ -x "$WORK/nextgen-$x" ] && continue
		(cd "$ROOT" && nice -n 19 go build -p 2 -overlay "$OV/$x.json" -o "$WORK/nextgen-$x" ./cmd/nextgen) >"$OV/build-$x.txt" 2>&1 ||
			fail "the $x build failed: $(cat "$OV/build-$x.txt")"
	done
}

# The history of step 2 (plans/stage3.md, slice 2), which step 4 runs again.
# Tenant demo with child demo/sub, kinds team and ticket (ticket.team is a
# reference) and roster (a list of references), all declared in demo. The
# owner writes at I0: team t1 (X), ticket a pointing at t2, which does not
# exist yet, and ticket b pointing at t1. At I1: team t2 (a's reference
# resolves), a's size 3 -> 5, b points at t2. Then a write in demo/sub. At I2:
# t1 is deleted. At I3: a new t1 (Y). The plan has a point at t1 at I0; a
# dependency on t1 would refuse its delete at I2 (plans/stage3.md, build log).
#
# h_setup DIR: start a server on a fresh store in DIR and write that history.
# It sets D, X3, I0 to I3, X, Y, T2 (team identities), TA and TB (tickets a
# and b) and TOKEN_p2, and leaves the server running.
h_setup() {
	X3=$ROOT/examples/stage3
	D=$1
	start "$BIN" "$D"
	sed "s/NAME/demo/" "$X3/tenant.json" >"$D-demo.json"
	nx 0 "$BIN" apply -f "$D-demo.json" --tenant root
	sed "s/NAME/sub/" "$X3/tenant.json" >"$D-sub.json"
	nx 0 "$BIN" apply -f "$D-sub.json" --tenant demo
	for k in team ticket roster; do
		nx 0 "$BIN" apply -f "$X3/kind-$k.json" --tenant demo
		need committed "kind $k"
	done
	sed "s/SIZE/1/" "$X3/sub-ticket.json" >"$D-s1.json"
	nx 0 "$BIN" apply -f "$D-s1.json" --tenant demo/sub
	need committed "ticket s in demo/sub"
	# p2 is admin on demo/sub alone; enrolment writes its grant at the next start.
	TOKEN_p2=$("$BIN" token add --file "$TOK" --person p2 --role admin --tenant demo/sub | tail -1) || fail "token add p2"
	stop
	start "$BIN" "$D"
	# at FILE TENANT: apply FILE as the owner; prints the index it committed at.
	at() {
		nx 0 "$BIN" apply -f "$1" --tenant "$2"
		need committed "$1"
		say "$OUT" | sed -n 's/^committed at index //p'
	}
	I0=$(at "$X3/i0.json" demo)
	nx 0 "$BIN" get team t1 --tenant demo --field id
	X=$OUT
	I1=$(at "$X3/i1.json" demo)
	sed "s/SIZE/2/" "$X3/sub-ticket.json" >"$D-s2.json"
	at "$D-s2.json" demo/sub >/dev/null
	I2=$(at "$X3/i2.json" demo)
	I3=$(at "$X3/i3.json" demo)
	nx 0 "$BIN" get team t1 --tenant demo --field id
	Y=$OUT
	nx 0 "$BIN" get team t2 --tenant demo --field id
	T2=$OUT
	nx 0 "$BIN" get ticket a --tenant demo --field id
	TA=$OUT
	nx 0 "$BIN" get ticket b --tenant demo --field id
	TB=$OUT
	[ -n "$I0" ] && [ -n "$I3" ] && [ "$X" != "$Y" ] || fail "the writes: I0 $I0, I3 $I3, t1 $X then $Y"
	say "indexes: I0 $I0, I1 $I1, I2 $I2, I3 $I3; team t1 X $X, Y $Y; team t2 $T2"
}

# h_step5 PREFIX: slice 2's assertions 1 to 6 on h_setup's history: the first
# demonstration's step 5. Each assertion's line starts with PREFIX.
h_step5() {
	H5=$1
	# 1. b's team as each index saw it.
	for p in "$I0 $X" "$I1 $T2" "$I3 $T2"; do
		set -- $p
		nx 0 "$BIN" get ticket b --tenant demo --at "$1" --field team.resolved
		[ "$OUT" = "$2" ] || fail "get ticket b --at $1 --field team.resolved printed $OUT, want $2"
	done
	nx 0 "$BIN" get ticket b --tenant demo --at "$I0"
	need "team[0] -> t1 $X" "get ticket b --at I0"
	nx 0 "$BIN" get ticket a --tenant demo --at "$I0"
	need "team[0] -> t2 unresolved" "get ticket a --at I0"
	say "${H5}1. get ticket b --at I0 --field team.resolved: X; at I1 and I3: t2's identity. At I0 ticket a's reference to t2 is unresolved"

	# 2. A read by commit time.
	nx 0 "$BIN" get ticket a --tenant demo --at "$I0"
	T0=$(say "$OUT" | sed -n "s/^as of index $I0, commit time \(.*\)\$/\1/p")
	[ -n "$T0" ] || fail "get ticket a --at I0 does not name its read point: $OUT"
	nx 0 "$BIN" get ticket a --tenant demo --at "$T0"
	need "as of index $I0, commit time $T0" "get ticket a --at T0"
	say "$OUT" | grep -Eq '^ +[0-9]+ size +"3"$' || fail "get ticket a --at T0 does not show size 3: $OUT"
	nx any "$BIN" get ticket a --tenant demo --at 1970-01-01T00:00:00Z
	[ "$CODE" != 0 ] || fail "a time before the bootstrap was not refused: $OUT"
	need "before the store's first entry" "a time before the bootstrap"
	say "${H5}2. get ticket a --at $T0: as of index $I0, size \"3\"; a time before the bootstrap: exit $CODE, $OUT"

	# 3. A list as of I0.
	nx 0 "$BIN" list ticket --tenant demo --at "$I0"
	L=$OUT
	[ "$(say "$L" | head -1)" = "as of index $I0, commit time $T0" ] || fail "list --at I0 does not name its read point first: $L"
	[ "$(say "$L" | sed 1d | grep -v '^ ' | cut -d' ' -f1 | tr '\n' ' ')" = "a b " ] || fail "list --at I0 shows other tickets: $L"
	[ "$(say "$L" | grep '^ ' | tr -d ' ' | tr '\n' ' ')" = 'size="3" team="t2" size="1" team="t1" ' ] || fail "list --at I0 shows other values: $L"
	say "${H5}3. list ticket --at I0: exactly a (size 3, team t2) and b (size 1, team t1)"

	# 4. One object's diff.
	nx 0 "$BIN" diff --id "$TA" --from "$I0" --to "$I3"
	say "$OUT"
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 3 ] || fail "diff --id a shows more than the size change: $OUT"
	[ "$(say "$OUT" | sed -n 2p)" = "~ ticket a $TA" ] || fail "diff --id a: $OUT"
	say "$OUT" | sed -n 3p | grep -Eq '^    size \(field [0-9]+\): "3" -> "5"$' || fail "diff --id a does not show size 3 -> 5: $OUT"
	say "${H5}4. diff --id a --from I0 --to I3: the size change 3 to 5 and nothing else"

	# 5. A tenant's diff.
	nx 0 "$BIN" diff --tenant demo --from "$I0" --to "$I3"
	say "$OUT"
	say "$OUT" | grep '^[-+~] ' | sort >"$D-diff.got"
	{
		say "~ ticket a $TA"
		say "~ ticket b $TB"
		say "- team t1 $X (retired)"
		say "+ team t1 $Y (new)"
		say "+ team t2 $T2 (new)"
	} | sort >"$D-diff.want"
	diff "$D-diff.want" "$D-diff.got" >"$D-diff.txt" || fail "diff --tenant demo: $(cat "$D-diff.txt")"
	has "ticket s" && fail "diff --tenant demo shows demo/sub's ticket s: $OUT"
	nx 0 "$BIN" diff --tenant demo/sub --from "$I0" --to "$I3"
	need "~ ticket s" "diff --tenant demo/sub"
	say "${H5}5. diff --tenant demo --from I0 --to I3: exactly a and b changed, t1 (X) retired, t1 (Y) and t2 new; nothing from demo/sub, whose own diff shows ticket s"

	# 6. One message for another tenant's object and a missing one.
	# as TOKEN WANT ARGS...: nx with another token.
	as() {
		local tok=$1 want=$2
		shift 2
		OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
		CODE=$?
		if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
			fail "nextgen $* exited $CODE, want $want: $OUT"
		fi
	}
	as "$TOKEN_p2" 0 get ticket s --tenant demo/sub --at "$I3"
	need '"2"' "p2's get ticket s in demo/sub"
	as "$TOKEN_p2" any get ticket a --tenant demo --at "$I0"
	M1="$CODE $OUT"
	as "$TOKEN_p2" any get ticket nope --tenant demo/sub --at "$I0"
	M2="$CODE $OUT"
	nx any "$BIN" get ticket nope --tenant demo --at "$I0"
	M3="$CODE $OUT"
	[ "${M1%% *}" != 0 ] && [ "$M1" = "$M2" ] && [ "$M1" = "$M3" ] ||
		fail "another tenant's ticket and a missing one differ: [$M1] [$M2] [$M3]"
	as "$TOKEN_p2" any get ticket a --tenant demo
	[ "$CODE $OUT" = "$M1" ] || fail "p2's current read of ticket a differs from a missing one: [$CODE $OUT] [$M1]"
	as "$TOKEN_p2" any get --id "$TA" --at "$I0"
	[ "$CODE $OUT" = "$M1" ] || fail "p2's read of ticket a by identity differs from a missing one: [$CODE $OUT] [$M1]"
	as "$TOKEN_p2" any diff --tenant demo --from "$I0" --to "$I3"
	D1="$CODE $OUT"
	as "$TOKEN_p2" any diff --tenant demo/nope --from "$I0" --to "$I3"
	D2="$CODE $OUT"
	[ "${D1%% *}" != 0 ] && [ "$D1" = "$D2" ] || fail "p2's diff of demo and of a missing tenant differ: [$D1] [$D2]"
	as "$TOKEN_p2" 0 diff --tenant demo/sub --from "$I0" --to "$I3"
	need "~ ticket s" "p2's diff of demo/sub"
	as "$TOKEN_p2" any status
	[ "$CODE" != 0 ] || fail "p2, granted only demo/sub, read the status: $OUT"
	say "${H5}6. p2, admin on demo/sub only: ticket a in demo and a missing ticket give the same answer (exit ${M1%% *}: ${M1#* }), and so do diff --tenant demo and a missing tenant; p2 reads demo/sub, and is refused the status"
}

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

	# show BIN FILE: every read this step compares, with its exit code. Slice 2
	# changed three things in an as-of read on purpose: it names its read point,
	# it shows the references of the read point, not today's, and a missing
	# object gets the one not-found answer. asof leaves them out; they are
	# checked after the comparison.
	asof() { say "$1" | sed -e '/^as of index /d' -e '/^  references/d' -e '/^    [a-z_]*\[[0-9]*\] -> /d' -e 's/^.*not found.*$/(not found)/'; }
	show() {
		local bin=$1 f=$2 at
		: >"$f"
		nx any "$bin" history --id "$ID"
		printf '$ history --id ID: exit %s\n%s\n' "$CODE" "$OUT" >>"$f"
		for at in "$AT1" "$AT2" 1.1; do
			nx any "$bin" get --id "$ID" --at "$at"
			printf '$ get --id ID --at %s: exit %s\n%s\n' "$at" "$CODE" "$(asof "$OUT")" >>"$f"
		done
		nx any "$bin" get --id "$ID"
		printf '$ get --id ID: exit %s\n%s\n' "$CODE" "$OUT" >>"$f"
	}
	show "$BASE" "$WORK/before.txt"
	stop
	# Release 3 (plans/typed-references.md, slice 2) starts only on a fresh
	# store (decision 12): this build refuses the older binary's store before it
	# serves, and writes nothing. So the reads are no longer compared on one
	# store. This build writes the same changesets to a store of its own, and
	# its reads must hold what the older binary's did: two revisions with their
	# images, each as-of read at its revision, and the one not-found answer
	# before the object existed.
	nentries() { "$BIN" log read --dir "$1" --from 1 | grep -c '"entry":'; }
	E0=$(nentries "$D")
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >"$WORK/r-refused.out" 2>"$WORK/r-refused.err" &&
		fail "this build served the older binary's store"
	[ -f "$D/nextgen.addr" ] && fail "this build opened the API on the older binary's store"
	grep -q "release $RA does not bring this store forward from cluster version" "$WORK/r-refused.err" ||
		fail "this build's refusal of the older store: $(tail -3 "$WORK/r-refused.err")"
	[ "$(nentries "$D")" = "$E0" ] || fail "the refused start changed the store's entries from $E0 to $(nentries "$D")"
	REFUSAL=$(grep 'does not bring this store forward' "$WORK/r-refused.err" | tail -1)
	D=$WORK/r-own
	start "$BIN" "$D"
	nx 0 "$BIN" apply -f "$WORK/demo.json" --tenant root
	nx 0 "$BIN" apply -f "$EX/front.json" --tenant demo
	nx 0 "$BIN" get workload front --tenant demo --field id
	ID=$OUT
	nx 0 "$BIN" get workload front --tenant demo --field index
	AT1=$OUT
	nx 0 "$BIN" apply -f "$EX/back.json" --tenant demo
	nx 0 "$BIN" apply -f "$WORK/front2.json" --tenant demo
	nx 0 "$BIN" get workload front --tenant demo --field index
	AT2=$OUT
	show "$BIN" "$WORK/after.txt"
	nx 0 "$BIN" get --id "$ID" --at "$AT1"
	need "as of index $AT1, commit time " "get --id ID --at AT1"
	need "calls[0] -> back" "get --id ID --at AT1, on this build's own store"
	REFS=$(say "$OUT" | grep 'calls\[0\] ->')
	stop
	D=$WORK/main
	cat "$WORK/after.txt"
	for f in "$WORK/before.txt" "$WORK/after.txt"; do
		grep -q 'image = "docker.io/library/busybox:1.37"' "$f" || fail "$f: the history lacks revision 1's image"
		grep -q 'image = "docker.io/library/busybox:1.36"' "$f" || fail "$f: the history lacks revision 2's image"
		[ "$(grep -c '^rev ' "$f")" = 2 ] || fail "$f: the history does not hold two revisions"
		[ "$(grep -c '^\$ get --id ID --at ' "$f")" = 3 ] || fail "$f: not three as-of reads"
		grep -q '^(not found)$' "$f" || fail "$f: the read before the object existed is not the not-found answer"
	done
	say "this build on the older binary's store: ${REFUSAL#nextgen server: }; its $E0 store entries unchanged"
	say "history --id and get --at (at both revisions, and before the object existed) hold the same on this build's own store as on the older binary's"
	say "get --id ID --at AT1 on this build's own store:$REFS"
fi

if wants 1; then
	step "1. A store survives a newer release"
	# The binaries B, C and B1 (overlays, above).
	A=$BIN
	OV=$WORK/overlay
	overlays b c b1
	B=$WORK/nextgen-b
	C=$WORK/nextgen-c
	B1=$WORK/nextgen-b1
	say "built B and C (release $RB) and B1 (B's seed at release $RA) with go build -overlay"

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
		[ "$(field cluster_version "$bin")" = "$RB" ] || fail "$name: cluster_version is $(field cluster_version "$bin")"
		[ "$(field failed_entries "$bin")" = 0 ] || fail "$name: failed_entries is $(field failed_entries "$bin")"
		# 3. The two changed kinds at revision 2, the new kind and every other at 1.
		nx 0 "$bin" list kind --tenant root
		LIST=$OUT
		[ "$(say "$LIST" | wc -l | tr -d ' ')" = 23 ] || fail "$name: list kind shows: $LIST"
		[ "$(say "$LIST" | grep -c 'kind revision 1$')" = 21 ] || fail "$name: not 21 kinds at revision 1: $LIST"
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
	need "release $RB brings this store forward from cluster version $RA, in one finalize entry" "B's start"
	need "  + kind release_note: declared, 1 fields" "B's plan"
	need "  ~ kind domain revision 1 -> 2" "B's plan"
	need "    + keep_records (field $NEXT): list of string, default []" "B's plan"
	need "  ~ kind workload revision 1 -> 2" "B's plan"
	need "    + index on image (field 1)" "B's plan"
	need "  cluster version $RA -> $RB" "B's plan"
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
	[ "$(field cluster_version "$B")" = "$RB" ] || fail "cluster_version is $(field cluster_version "$B")"
	[ "$(field failed_entries "$B")" = 0 ] || fail "failed_entries is $(field failed_entries "$B")"
	say "2. B printed the plan and wrote one finalize entry before serving; cluster_version $RB, failed_entries 0"

	# 3 to 6.
	state "$B" b
	say "3. list kind: domain and workload at kind revision 2, release_note and the other 19 at 1"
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
	if [ "$(field cluster_version "$B")" = "$RA" ]; then
		nx 0 "$B" list kind --tenant root
		has "kind revision 2" && fail "cluster_version $RA with a kind at revision 2: $OUT"
		fail "the store is still at cluster version $RA after B's restart"
	fi
	state "$B" crash
	stop
	[ "$(finalizes "$D")" = 1 ] || fail "after the crash the log holds $(finalizes "$D") finalize entries"
	if tail -n +$((n0 + 1)) "$CR.out" | grep -q 'brings this store forward'; then
		how="the restart found the store at cluster version $RA and planned again"
	else
		how="the restart applied the logged finalize entry whole"
	fi
	say "9. a crash in the finalize entry's apply, then a restart ($how): cluster_version $RB, failed_entries 0, the state of 3 to 6, and one finalize entry in the log"
	D=$WORK/s

	# 10. A refuses the brought-forward store, and its backup.
	refused "$A" "$D" a-on-b
	OUT=$(cat "$WORK/a-on-b.out" "$WORK/a-on-b.err")
	need "cluster version $RB" "A on the brought-forward store"
	need "release $RA" "A on the brought-forward store"
	need "P0506" "A on the brought-forward store"
	has "running time continues" && fail "A went on to serve: $OUT"
	say "10. A on the store: exit $CODE: $(tail -1 "$WORK/a-on-b.err")"
	"$A" restore --from "$BK" --secret-key "$D.secrets.key" --secret-key-to "$WORK/r10.secrets.key" --dir "$WORK/r10" \
		--tokens "$WORK/r10.tokens" >"$WORK/r10.out" 2>&1 && fail "A restored the brought-forward store's backup: $(tail -5 "$WORK/r10.out")"
	OUT=$(cat "$WORK/r10.out")
	need "cluster version $RB" "A's restore"
	need "release $RA" "A's restore"
	need "P0506" "A's restore"
	say "    A's restore of its backup: $(grep "cluster version $RB" "$WORK/r10.out" | tail -1)"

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
	[ "$(field cluster_version)" = "$RA" ] || fail "C's copy is at cluster version $(field cluster_version)"
	stop
	D=$WORK/s
	say "11. C refused the store with P0508, P0509 and P0510 and wrote nothing: $L store entries, cluster_version $RA, and A opens it"

	# 12. The seed's pin.
	OUT=$("$A" debug seed --check 2>&1) || fail "debug seed --check on the tree: $OUT"
	need "ok sha256:" "debug seed --check"
	OUT=$("$B1" debug seed --check 2>&1) && fail "debug seed --check passed B's seed under release $RA: $OUT"
	need "release $RA's pin is" "B1's debug seed --check"
	say "12. debug seed --check: the tree $(say "$("$A" debug seed --check)"); B's seed under release $RA fails: $OUT"
	B1D=$(copy b1)
	refused "$B1" "$B1D" b1-on-s
	OUT=$(cat "$WORK/b1-on-s.out" "$WORK/b1-on-s.err")
	need "P0507" "B1 on S"
	say "    B1 on a copy of S, at its own release: $(tail -1 "$WORK/b1-on-s.err")"
	rm -rf "$OV" "$WORK/s0" "$WORK/crash" "$WORK/c" "$WORK/b1" "$WORK/r10" "$WORK/backups" "$C" "$B1"
	wants 2 || rm -f "$B" # step 2 uses B
	say "13. stages 1, 2 and 4: run on their own (scripts/stage1.sh, stage2.sh, stage4.sh)"

	# 14. A store an earlier release wrote. A refuses it before it writes anything, and the
	# release that made the store opens it again. Since release 8 the refusal is for the
	# placement's copies (P0512), which is asked before the controller declarations, so
	# this sub-step no longer reaches the declarations' guard: sub-step 15 does (P0522).
	# A build that fails: one that serves the store, or writes an entry to it before it
	# refuses; a finalize entry would leave the store at a cluster version the release that
	# made it refuses (P0506).
	PREV=${NEXTGEN_PREV:-}
	if [ -z "$PREV" ]; then
		TOP=$(cd "$ROOT" && git rev-parse --show-toplevel) || fail "not in a git checkout; give NEXTGEN_PREV"
		mkdir -p "$WORK/prevsrc"
		(cd "$TOP" && git archive "$PREV_REF" experiments/first-build) | tar -x -C "$WORK/prevsrc" || fail "git archive $PREV_REF"
		(cd "$WORK/prevsrc/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-prev" ./cmd/nextgen) || fail "go build at $PREV_REF"
		rm -rf "$WORK/prevsrc"
		PREV=$WORK/nextgen-prev
	fi
	D=$WORK/prev
	start "$PREV" "$D"
	RP=$(field cluster_version "$PREV")
	[ "$RP" -lt "$RA" ] || fail "the earlier release's binary makes a store at cluster version $RP, not below release $RA"
	nx 0 "$PREV" apply -f "$WORK/demo.json" --tenant root
	stop
	L=$(entries "$D")
	refused "$A" "$D" a-on-prev
	C14=$CODE
	OUT=$(cat "$WORK/a-on-prev.out" "$WORK/a-on-prev.err")
	need "release $RA refuses this store at cluster version $RP, and writes no store entry" "A on the earlier release's store"
	# Since release 8 the placement copies the workload's files, a change no finalize entry
	# makes (P0512); the declarations are compared only when nothing else refuses (P0522).
	need "error[P0512] copies change from [" "A's plan for the earlier release's store"
	need "(P0512)" "A's refusal of the earlier release's store"
	has "finalize written" && fail "A wrote its finalize entry on the earlier release's store: $OUT"
	[ "$(entries "$D")" = "$L" ] || fail "A wrote $(($(entries "$D") - L)) entries on the earlier release's store"
	[ "$(finalizes "$D")" = 0 ] || fail "A wrote a finalize entry on the earlier release's store"
	REF14=$(tail -1 "$WORK/a-on-prev.err")
	start "$PREV" "$D"
	[ "$(field cluster_version "$PREV")" = "$RP" ] || fail "the earlier release's store is at cluster version $(field cluster_version "$PREV") after A's refusal, not $RP"
	nx 0 "$PREV" get tenant demo --tenant root
	stop
	D=$WORK/s
	say "14. A on a store release $RP wrote: exit $C14, its $L store entries unchanged and no finalize entry; release $RP opens it again at cluster version $RP:"
	say "    ${REF14#nextgen server: }"
	rm -rf "$WORK/prev" "$WORK/nextgen-prev"

	# 15. A store a build of this release made whose kinds and copies are this tree's and
	# whose controller declarations are not: an overlay of this tree whose diagnoses
	# controller does not declare R0114. Its seed is not the pin (the hash covers the
	# declarations), and A finds no kind that differs (no P0507, no P0512), so the
	# declarations' guard is the only one asked. A refuses the store before it writes
	# anything (P0522, naming the controller and the field that differs), and the build
	# that made the store opens it again. A build that fails: one that does not compare the
	# stored declarations with its own serves the store, and its controllers run on
	# declarations they were not built for.
	OVD=$WORK/overlay-decl
	KC=$ROOT/internal/kinds/controllers.go
	mkdir -p "$OVD"
	sed 's/"R0113", "R0114"/"R0113"/' "$KC" >"$OVD/controllers.go"
	cmp -s "$KC" "$OVD/controllers.go" && fail "the declarations overlay changed nothing: controllers.go is not as expected"
	printf '{"Replace": {"%s": "%s"}}\n' "$KC" "$OVD/controllers.go" >"$OVD/decl.json"
	(cd "$ROOT" && nice -n 19 go build -p 2 -overlay "$OVD/decl.json" -o "$WORK/nextgen-decl" ./cmd/nextgen) >"$OVD/build.txt" 2>&1 ||
		fail "the declarations build failed: $(cat "$OVD/build.txt")"
	DB=$WORK/nextgen-decl
	OUT=$("$DB" debug seed --check 2>&1) && fail "debug seed --check passed a seed whose declarations are not the pin's: $OUT"
	need "release $RA's pin is" "the declarations build's debug seed --check"
	D=$WORK/decl
	start "$DB" "$D"
	[ "$(field cluster_version "$DB")" = "$RA" ] || fail "the declarations build makes a store at cluster version $(field cluster_version "$DB"), not $RA"
	nx 0 "$DB" apply -f "$WORK/demo.json" --tenant root
	stop
	L=$(entries "$D")
	refused "$A" "$D" a-on-decl
	C15=$CODE
	OUT=$(cat "$WORK/a-on-decl.out" "$WORK/a-on-decl.err")
	need "release $RA refuses this store at cluster version $RA, and writes no store entry" "A on the declarations build's store"
	need "error[P0522] controller diagnoses: its stored declaration differs from this release's in diagnoses" "A's plan for the declarations build's store"
	need "this store was made by another build of release $RA: the stored declarations of 1 controllers differ from this build's (P0522): diagnoses;" "A's refusal of the declarations build's store"
	has "P0507" && fail "A refused the declarations build's store for its seed kinds (P0507): $OUT"
	has "P0512" && fail "A refused the declarations build's store for a kind's copies (P0512): $OUT"
	has "finalize written" && fail "A wrote its finalize entry on the declarations build's store: $OUT"
	[ "$(entries "$D")" = "$L" ] || fail "A wrote $(($(entries "$D") - L)) entries on the declarations build's store"
	[ "$(finalizes "$D")" = 0 ] || fail "A wrote a finalize entry on the declarations build's store"
	REF15=$(tail -1 "$WORK/a-on-decl.err")
	start "$DB" "$D"
	[ "$(field cluster_version "$DB")" = "$RA" ] || fail "the declarations build's store is at cluster version $(field cluster_version "$DB") after A's refusal, not $RA"
	nx 0 "$DB" get tenant demo --tenant root
	stop
	D=$WORK/s
	say "15. A on a store a build of release $RA made with the diagnoses controller's declaration changed and every kind as it is: exit $C15, its $L store entries unchanged and no finalize entry; that build opens it again:"
	say "    $(grep -F 'error[P0522]' "$WORK/a-on-decl.out" | sed 's/^ *//')"
	say "    ${REF15#nextgen server: }"
	rm -rf "$OVD" "$WORK/decl" "$WORK/decl.secrets.key" "$DB"
fi

if wants 2; then
	step "2. History that can be asked"
	# The history: see h_setup.
	h_setup "$WORK/h"
	h_step5 ""

	# 9. The reference history's cost: 10,000 target changes. A roster holds 100
	# references; each write points all of them at other teams. The growth of
	# the stopped store's database counts the roster's own history rows too.
	sed "s/NAME/bulk/" "$X3/tenant.json" >"$WORK/h-bulk.json"
	nx 0 "$BIN" apply -f "$WORK/h-bulk.json" --tenant demo
	{
		printf '{"changes": ['
		i=0
		while [ $i -lt 200 ]; do
			[ $i -gt 0 ] && printf ','
			printf '{"op": "put", "kind": "team", "name": "u%d", "fields": {}}' $i
			i=$((i + 1))
		done
		printf ']}\n'
	} >"$WORK/h-teams.json"
	nx 0 "$BIN" apply -f "$WORK/h-teams.json" --tenant demo/bulk
	# roster FROM: the roster pointing at teams uFROM to uFROM+99.
	roster() {
		local i=$1
		printf '{"changes": [{"op": "put", "kind": "roster", "name": "r", "fields": {"teams": ['
		while [ $i -lt $(($1 + 100)) ]; do
			[ $i -gt "$1" ] && printf ','
			printf '"u%d"' $i
			i=$((i + 1))
		done
		printf ']}}]}\n'
	}
	roster 0 >"$WORK/h-r0.json"
	roster 100 >"$WORK/h-r1.json"
	nx 0 "$BIN" apply -f "$WORK/h-r0.json" --tenant demo/bulk
	stop
	B0=$(cat "$D"/state.db* | wc -c | tr -d ' ')
	start "$BIN" "$D"
	n=0
	while [ $n -lt 100 ]; do
		nx 0 "$BIN" apply -f "$WORK/h-r$(((n + 1) % 2)).json" --tenant demo/bulk
		n=$((n + 1))
	done
	nx 0 "$BIN" get roster r --tenant demo/bulk --field rev
	[ "$OUT" = 1.101 ] || fail "roster r is at revision $OUT after 100 writes, want 1.101"
	stop
	B1=$(cat "$D"/state.db* | wc -c | tr -d ' ')
	PER=$(((B1 - B0) / 10000))
	[ "$PER" -lt 250 ] || fail "10,000 reference target changes grew the database by $((B1 - B0)) bytes, $PER per change"
	say "9. 10,000 reference target changes (100 writes of 100 references) grew the stopped store's database from $B0 to $B1 bytes: $PER bytes per change"

	# 8. The reference history through a crash: the conformance check refhistory.
	OUT=$(NEXTGEN_READ_CHECK="$WORK/h-conf.nested" "$BIN" debug conformance --dir "$WORK/h-conf" 2>"$WORK/h-conf.err") ||
		fail "debug conformance: $OUT $(grep -v '^raft' "$WORK/h-conf.err" | tail -3)"
	need "ok refhistory" "debug conformance"
	[ "$(wc -l <"$WORK/h-conf.nested" | tr -d ' ')" = 1 ] || fail "the conformance run reported other nested reads than its own check's: $(cat "$WORK/h-conf.nested")"
	say "8. debug conformance: $(say "$OUT" | grep '^ok ' | tr '\n' ' ')(refhistory: a child killed at apply-rows in an entry with reference sets; after Open every newest reference history row equals the current target)"

	# 7. With slice 1's binary B: an as-of read before B's finalize reads the
	# kind revision of its own index.
	overlays b
	B=$WORK/nextgen-b
	D=$WORK/h7
	start "$BIN" "$D"
	printf '{"changes": [{"op": "put", "kind": "domain", "name": "s", "fields": {"domain": "s.example.test", "certificates": "none"}}]}\n' >"$WORK/h-domain.json"
	nx 0 "$BIN" apply -f "$WORK/h-domain.json" --tenant root
	nx 0 "$BIN" get domain s --tenant root --field index
	L0=$OUT
	stop
	start "$B" "$D"
	nx 0 "$B" get domain s --tenant root --at "$L0"
	need "as of index $L0" "B's get domain s --at L0"
	has keep_records && fail "get domain s --at L0 shows keep_records, which did not exist then: $OUT"
	nx 0 "$B" get domain s --tenant root
	say "$OUT" | grep -Eq '^ +[0-9]+ keep_records +\[\]$' || fail "get domain s does not show keep_records as []: $OUT"
	stop
	D=$WORK/h
	rm -f "$B"
	say "7. B on a store A made: get domain s --at $L0 shows no keep_records; get domain s shows keep_records []"
	say "10. stages 1, 2 and 4: run on their own (scripts/stage1.sh, stage2.sh, stage4.sh)"
fi

if wants 3; then
	step "3. One declared migration"
	# Tenant demo with child demo/sub; kinds team and ticket declared in demo
	# (examples/stage3). 300 tickets in demo by the owner and 200 in demo/sub by
	# p3, a second person, admin at the root. Ticket revision 2 adds note
	# (extends 1); revision 3 converts size from string to int (tables of its
	# own); revision 4 renames note to remark (extends 3).
	X3=$ROOT/examples/stage3
	# A token file of its own: a grant waiting in another step's file (step 2's p2)
	# would be written by enrolment at each start, through admission, and so hit
	# admit-propose in assertion 6 before the changeset does.
	TOK=$WORK/tokens3
	TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
	TOKEN_p3=$("$BIN" token add --file "$TOK" --person p3 --role admin | tail -1) || fail "token add p3"
	field() { nx 0 "${2:-$BIN}" status --field "$1"; say "$OUT"; }
	# as TOKEN WANT ARGS...: nx with another token.
	as() {
		local tok=$1 want=$2
		shift 2
		OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
		CODE=$?
		if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
			fail "nextgen $* exited $CODE, want $want: $OUT"
		fi
	}
	# krev: the revision number kind ticket describes now.
	krev() {
		nx 0 "$BIN" get kind ticket --tenant demo
		say "$OUT" | sed -n 's/^  describes  kind revision \([0-9][0-9]*\) (.*$/\1/p'
	}
	# counts: debug store --kind ticket, which reads the database file.
	counts() { "$BIN" debug store --dir "$D" --kind ticket 2>&1 || fail "debug store: $("$BIN" debug store --dir "$D" --kind ticket 2>&1)"; }
	# live500 NAME: 500 live tickets in exactly one revision, the kind's current one.
	live500() {
		local n c
		n=$(krev)
		c=$(counts)
		[ "$(say "$c" | grep -vc ': 0 live')" = 1 ] || fail "$1: live tickets in more than one revision, or none: $c"
		say "$c" | grep -q "^ticket revision $n: 500 live " || fail "$1: kind ticket is at revision $n, and its 500 live tickets are not there: $c"
		say "$n"
	}
	# tickets: name, identity and writer of every ticket in demo and demo/sub, and their revisions.
	tickets() {
		nx 0 "$BIN" list ticket --tenant demo
		say "$OUT" >"$1.demo"
		nx 0 "$BIN" list ticket --tenant demo/sub
		say "$OUT" >"$1.sub"
		cat "$1.demo" "$1.sub" | awk '{print $1, $2, $5}' | sort >"$1.writers"
		cat "$1.demo" "$1.sub" | awk '{print $1, $2, $4}' | sort >"$1.revs"
	}

	# 1. The kind that describes kinds has migration, field 7, on a fresh store
	# and on one slice 2's binary made.
	D=$WORK/m
	start "$BIN" "$D"
	nx 0 "$BIN" get kind kind --tenant root
	say "$OUT" | grep -Eq '^ +7 migration +list of record; default \{"j":\[\]\}, effect live$' || fail "get kind kind does not list migration as field 7: $OUT"
	say "$OUT" | grep -Eq '^ +5 next_field +8$' || fail "the kind that describes kinds' next_field is not 8: $OUT"
	S2=${NEXTGEN_SLICE2:-}
	if [ -z "$S2" ]; then
		TOP=$(cd "$ROOT" && git rev-parse --show-toplevel) || fail "not in a git checkout; give NEXTGEN_SLICE2"
		mkdir -p "$WORK/s2src"
		(cd "$TOP" && git archive "$SLICE2_REF" experiments/first-build) | tar -x -C "$WORK/s2src" || fail "git archive $SLICE2_REF"
		(cd "$WORK/s2src/experiments/first-build" && nice -n 19 go build -p 2 -o "$WORK/nextgen-s2" ./cmd/nextgen) || fail "go build at $SLICE2_REF"
		rm -rf "$WORK/s2src"
		S2=$WORK/nextgen-s2
	fi
	stop
	D=$WORK/m1
	start "$S2" "$D"
	sed "s/NAME/demo/" "$X3/tenant.json" >"$WORK/m-demo.json"
	nx 0 "$S2" apply -f "$WORK/m-demo.json" --tenant root
	nx 0 "$S2" get kind kind --tenant root
	has " migration " && fail "slice 2's binary already has migration: $OUT"
	stop
	# Slice 3's release 2 brought such a store forward with one finalize entry
	# that added migration. Release 3 (plans/typed-references.md, slice 2)
	# starts only on a fresh store (decision 12): it refuses this one before it
	# serves, writes no store entry, and its plan still names the kind that describes
	# kinds gaining migration.
	E0=$("$BIN" log read --dir "$D" --from 1 | grep -c '"entry":')
	rm -f "$D/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >"$WORK/m1.start" 2>"$WORK/m1.err" &&
		fail "this build served slice 2's store"
	[ -f "$D/nextgen.addr" ] && fail "this build opened the API on slice 2's store"
	OUT=$(cat "$WORK/m1.start" "$WORK/m1.err")
	need "release $RA refuses this store at cluster version 1, and writes no store entry" "the start on slice 2's store"
	need "  ~ kind kind revision 1 -> 2" "the refused plan"
	need "    + migration (field 7)" "the refused plan"
	need "release $RA does not bring this store forward from cluster version 1" "the start on slice 2's store"
	[ "$("$BIN" log read --dir "$D" --from 1 | grep -c '"entry":')" = "$E0" ] || fail "the refused start changed slice 2's store"
	say "1. get kind kind lists migration as field 7; slice 2's store is refused by release $RA (a fresh store only), its plan naming $(grep '+ migration' "$WORK/m1.start" | sed 's/^ *//'), and its $E0 store entries unchanged"
	rm -f "$WORK/nextgen-s2"

	# The tickets.
	D=$WORK/m
	start "$BIN" "$D"
	nx 0 "$BIN" apply -f "$WORK/m-demo.json" --tenant root
	sed "s/NAME/sub/" "$X3/tenant.json" >"$WORK/m-sub.json"
	nx 0 "$BIN" apply -f "$WORK/m-sub.json" --tenant demo
	nx 0 "$BIN" apply -f "$X3/kind-team.json" --tenant demo
	nx 0 "$BIN" apply -f "$X3/kind-ticket.json" --tenant demo
	# batch PREFIX COUNT: COUNT tickets; size is a number as a string, and "XL" for every 50th.
	batch() {
		local i=0 size
		printf '{"changes": ['
		while [ $i -lt "$2" ]; do
			[ $i -gt 0 ] && printf ','
			size=$((i % 8 + 1))
			[ $((i % 50)) = 49 ] && size=XL
			printf '{"op": "put", "kind": "ticket", "name": "%s%d", "fields": {"size": "%s", "team": "t1"}}' "$1" $i "$size"
			i=$((i + 1))
		done
		printf ']}\n'
	}
	batch t 300 >"$WORK/m-t.json"
	batch s 200 >"$WORK/m-s.json"
	nx 0 "$BIN" apply -f "$WORK/m-t.json" --tenant demo
	as "$TOKEN_p3" 0 apply -f "$WORK/m-s.json" --tenant demo/sub
	tickets "$WORK/m-t0"
	[ "$(wc -l <"$WORK/m-t0.writers" | tr -d ' ')" = 500 ] || fail "not 500 tickets: $(wc -l <"$WORK/m-t0.writers")"

	# 2. A compatible change: an optional note.
	sed 's/"effect": "live"}]}}]}/"effect": "live"}, {"name": "note", "type": {"base": "string", "max_len": 200}, "default": "", "effect": "live"}]}}]}/' \
		"$X3/kind-ticket.json" >"$WORK/m-k2.json"
	nx 0 "$BIN" plan -f "$WORK/m-k2.json" --tenant demo
	need "migration of kind ticket: revision 1 -> 2, extends revision 1's tables" "the plan of note"
	need '    + note (field 3): string, default ""' "the plan of note"
	need "  0 objects rewritten" "the plan of note"
	nx 0 "$BIN" apply -f "$WORK/m-k2.json" --tenant demo
	need committed "the apply of note"
	has "rewritten" && fail "the apply of note rewrote objects: $OUT"
	tickets "$WORK/m-t1"
	diff "$WORK/m-t0.revs" "$WORK/m-t1.revs" >/dev/null || fail "a ticket's revision changed with note: $(diff "$WORK/m-t0.revs" "$WORK/m-t1.revs" | head -5)"
	[ "$(krev)" = 2 ] || fail "kind ticket is at revision $(krev), want 2"
	say "2. note added: kind revision 2, extending 1; the plan says 0 objects rewritten, and none of the 500 tickets' revisions changed"

	# 3. size from string to int, without steps.
	sed -e 's/"size", "type": {"base": "string", "max_len": 16}/"size", "type": {"base": "int"}/' "$WORK/m-k2.json" >"$WORK/m-k3.json"
	cmp -s "$WORK/m-k2.json" "$WORK/m-k3.json" && fail "the int change changed nothing"
	nx 2 "$BIN" apply -f "$WORK/m-k3.json" --tenant demo
	need "error[P0508] ticket.size: size (field 1): its type changes from string to int, and the change carries no migration step for it" "the change without steps"
	say "3. size to int without steps: $OUT"

	# 4. A convert whose fallback is not an int.
	L=$(field last)
	sed 's/}]}}]}$/}], "migration": [{"step": "convert", "field": "size", "fallback": "none"}]}}]}/' "$WORK/m-k3.json" >"$WORK/m-k4.json"
	nx 2 "$BIN" apply -f "$WORK/m-k4.json" --tenant demo
	need 'error[P0518] ticket.migration[0]: convert size (fallback "none"): the fallback "none" is not of the new type int' "the wrong fallback"
	[ "$(field last)" = "$L" ] || fail "the refused convert moved the log from $L to $(field last)"
	say "4. a convert with fallback \"none\": refused, the log's last index still $L: $OUT"

	# A copy for each crash of assertion 6, before the convert.
	stop
	cp -R "$D" "$WORK/m0" && cp "$D.secrets.key" "$WORK/m0.secrets.key" || fail "copy the store"
	start "$BIN" "$D"

	# 5. The convert, fallback 0, over 500 tickets in two tenants.
	sed 's/"fallback": "none"/"fallback": 0/' "$WORK/m-k4.json" >"$WORK/m-k5.json"
	nx 0 "$BIN" plan -f "$WORK/m-k5.json" --tenant demo
	say "$OUT" >"$WORK/m-plan5"
	need "migration of kind ticket: revision 2 -> 3, tables of its own" "the convert's plan"
	need "    ~ size (field 1): converted from string to int, fallback 0" "the convert's plan"
	need "  tenant root/demo: 300 objects rewritten" "the convert's plan"
	need "  tenant root/demo/sub: 200 objects rewritten" "the convert's plan"
	need "warning[W0801]: tenant root/demo/sub: 200 of its ticket objects are rewritten by tenant root/demo's change to kind ticket" "the convert's plan"
	need "  500 objects rewritten" "the convert's plan"
	need "    ticket t49 " "the convert's plan"
	say "$OUT" | grep -q '^    ticket t49 .*(writer owner): size: "XL" -> 0$' || fail "the plan does not show t49's fallback: $(grep ' t49 ' "$WORK/m-plan5")"
	say "$OUT" | grep -q '^    ticket s1 .*(writer p3): size: "2" -> 2$' || fail "the plan does not show s1: $(grep ' s1 ' "$WORK/m-plan5")"
	[ "$(grep -c '^    ticket ' "$WORK/m-plan5")" = 500 ] || fail "the plan lists $(grep -c '^    ticket ' "$WORK/m-plan5") tickets, want 500"
	SIZE=$(sed -n 's/^  entry size \([0-9]*\) bytes, of a migration limit of 4194304$/\1/p' "$WORK/m-plan5")
	[ -n "$SIZE" ] || fail "the plan does not give the entry's size against the limit: $OUT"
	RID=01a25b00-0000-7000-8000-000000000005
	nx 0 "$BIN" apply -f "$WORK/m-k5.json" --tenant demo --request-id "$RID"
	need committed "the convert"
	need ", 1 outcomes" "the convert"
	need "500 objects rewritten into the kind's new revision, with no outcome each" "the convert"
	[ "$(field failed_entries)" = 0 ] || fail "failed_entries is $(field failed_entries)"
	C=$(counts)
	say "$C"
	say "$C" | grep -q '^ticket revision 3: 500 live ' || fail "debug store: $C"
	say "$C" | grep -q '^ticket revision 1: 0 live ' || fail "debug store: $C"
	say "$C" | grep -q '^ticket revision 2: 0 live ' || fail "debug store: $C"
	[ "$(live500 convert)" = 3 ] || fail "kind ticket is not at revision 3"
	tickets "$WORK/m-t2"
	diff "$WORK/m-t0.writers" "$WORK/m-t2.writers" >/dev/null || fail "a ticket's writer changed: $(diff "$WORK/m-t0.writers" "$WORK/m-t2.writers" | head -5)"
	[ "$(grep -c ' owner$' "$WORK/m-t2.writers")" = 300 ] && [ "$(grep -c ' p3$' "$WORK/m-t2.writers")" = 200 ] || fail "the writers: $(awk '{print $3}' "$WORK/m-t2.writers" | sort | uniq -c)"
	nx 0 "$BIN" get kind ticket --tenant demo
	KR3=$(say "$OUT" | sed -n 's/^  describes  kind revision 3 (\(.*\))$/\1/p')
	nx 0 "$BIN" get ticket t1 --tenant demo --field id
	T1=$OUT
	nx 0 "$BIN" history --id "$T1"
	H=$OUT
	[ "$(say "$H" | grep -c '^rev ')" = 2 ] || fail "t1's history does not hold two revisions: $H"
	say "$H" | sed -n '2p' | grep -q '^  size = "2"$' || fail "t1's first revision is not in its own shape: $H"
	say "$H" | grep -q '^  size = 2$' || fail "t1's newest revision does not hold size 2: $H"
	nx 0 "$BIN" get ticket t1 --tenant demo
	need "(kind revision $KR3)" "ticket t1"
	say "5. the convert: the plan lists 500 tickets by tenant ($(grep -c '^    ticket ' "$WORK/m-plan5")), warns demo/sub, and gives an entry of $SIZE bytes against 4194304; applied with 1 outcome; debug store: revision 3 500 live, 1 and 2 none; writers kept (300 owner, 200 p3); t1's history: size \"2\" then 2, under kind revision 3"
	nx 0 "$BIN" get ticket s0 --tenant demo/sub --field index
	SI=$OUT
	stop
	MOVES=$("$BIN" log read --dir "$D" --from 1 | grep -o '"op":"move"' | wc -l | tr -d ' ')
	[ "$MOVES" = 500 ] || fail "the log holds $MOVES move rows, want 500"

	# 6. A crash at each of three points, each on a fresh copy of the store before
	# the convert, then a restart.
	for P in admit-propose apply-move reply-before; do
		D=$WORK/m-$P
		cp -R "$WORK/m0" "$D" && cp "$WORK/m0.secrets.key" "$D.secrets.key" || fail "copy for $P"
		export NEXTGEN_CRASH=$P@1
		start "$BIN" "$D"
		unset NEXTGEN_CRASH
		nx any "$BIN" apply -f "$WORK/m-k5.json" --tenant demo --request-id "$RID"
		wait "$PID" 2>/dev/null
		PID=""
		tail -1 "$D.err" | grep -q "^crash point $P\$" || fail "$P: the server's stderr does not end with the crash point: $(tail -3 "$D.err")"
		start "$BIN" "$D"
		N=$(live500 "$P")
		case $P in
		admit-propose)
			[ "$N" = 2 ] || fail "$P: after the restart the kind is at revision $N, want 2 (old)"
			nx 0 "$BIN" apply -f "$WORK/m-k5.json" --tenant demo --request-id "$RID"
			need committed "$P: the retry"
			need "500 objects rewritten" "$P: the retry"
			N2=$(live500 "$P retried")
			[ "$N2" = 3 ] || fail "$P: after the retry the kind is at revision $N2"
			nx 0 "$BIN" apply -f "$WORK/m-k5.json" --tenant demo --request-id "$RID"
			need replayed "$P: a second retry"
			how="old (revision 2) after the restart; the retry applied it (revision 3), and a second retry replayed"
			;;
		apply-move)
			[ "$N" = 3 ] || fail "$P: after the restart the kind is at revision $N, want 3 (new)"
			how="new (revision 3) after the restart"
			;;
		reply-before)
			[ "$N" = 3 ] || fail "$P: after the restart the kind is at revision $N, want 3 (new)"
			nx 0 "$BIN" apply -f "$WORK/m-k5.json" --tenant demo --request-id "$RID"
			need replayed "$P: the retry"
			how="new (revision 3) after the restart; the retry replied replayed"
			;;
		esac
		[ "$(field failed_entries)" = 0 ] || fail "$P: failed_entries is $(field failed_entries)"
		stop
		rm -rf "$D" "$D.secrets.key"
		say "6. $P: 500 live in one revision, the kind's current one: $how"
	done
	D=$WORK/m
	rm -rf "$WORK/m0" "$WORK/m0.secrets.key"
	start "$BIN" "$D"

	# 9. A write to a rewritten ticket in demo/sub warns once. (Before 7, so the
	# rename's later kind revision is in the way.)
	tickets "$WORK/m-t3"
	sed 's/"note", "type"/"remark", "type"/; s/"migration": \[.*\]}}\]}$/"migration": [{"step": "rename", "field": "note", "to": "remark"}]}}]}/' \
		"$WORK/m-k5.json" >"$WORK/m-k7.json"
	nx 0 "$BIN" plan -f "$WORK/m-k7.json" --tenant demo
	P7=$OUT
	nx 0 "$BIN" apply -f "$WORK/m-k7.json" --tenant demo
	need committed "the rename"
	printf '{"changes": [{"op": "put", "kind": "ticket", "name": "s0", "fields": {"size": 10, "team": "t1"}}]}\n' >"$WORK/m-s0.json"
	as "$TOKEN_p3" 0 apply -f "$WORK/m-s0.json" --tenant demo/sub
	need "warning[W0801]: ticket s0 was rewritten by tenant root/demo's change to kind ticket (by owner, at index $SI); this is the first write to it since" "p3's write to s0"
	W9=$(say "$OUT" | grep 'warning\[W0801\]')
	[ "$(say "$OUT" | grep -c 'warning\[')" = 1 ] || fail "p3's write to s0 warns more than once: $OUT"
	printf '{"changes": [{"op": "put", "kind": "ticket", "name": "s0", "fields": {"size": 11, "team": "t1"}}]}\n' >"$WORK/m-s0b.json"
	as "$TOKEN_p3" 0 apply -f "$WORK/m-s0b.json" --tenant demo/sub
	has "warning[" && fail "the second write to s0 warns again: $OUT"
	printf '{"changes": [{"op": "put", "kind": "ticket", "name": "t0", "fields": {"size": 10, "team": "t1"}}]}\n' >"$WORK/m-t0.json"
	nx 0 "$BIN" apply -f "$WORK/m-t0.json" --tenant demo
	has "warning[" && fail "a write in demo, the kind's own tenant, warns: $OUT"
	say "9. p3's first write to s0 in demo/sub: $W9; the second write, and a write in demo, warn nothing"

	# 7. The rename: note to remark.
	OUT=$P7
	need "    ~ note (field 3): renamed to remark" "the rename's plan"
	need "  0 objects rewritten" "the rename's plan"
	nx 0 "$BIN" get kind ticket --tenant demo
	say "$OUT" | grep -Eq '^ +3 remark +string' || fail "remark is not field 3: $OUT"
	has " note " && fail "kind ticket still has note: $OUT"
	[ "$(krev)" = 4 ] || fail "kind ticket is at revision $(krev) after the rename, want 4"
	say "$(counts)" | grep -q '^ticket revision 4: 500 live (extends revision 3;' || fail "debug store after the rename: $(counts)"
	grep -v '^s0 \|^t0 ' "$WORK/m-t3.revs" >"$WORK/m-t3.revs2"
	tickets "$WORK/m-t4"
	grep -v '^s0 \|^t0 ' "$WORK/m-t4.revs" | diff "$WORK/m-t3.revs2" - >/dev/null || fail "a ticket's revision changed with the rename"
	say "7. note renamed to remark: field 3 kept, kind revision 4 extending 3, 0 objects rewritten, no ticket's revision changed"
	# On the root workload kind: a field added by changeset, then renamed.
	nx 0 "$BIN" apply -f "$EX/front.json" --tenant demo
	nx 0 "$BIN" get workload front --tenant demo --field id
	FID=$OUT
	nx 0 "$BIN" get workload front --tenant demo --field rev
	FREV=$OUT
	# wk FIELDS_TAIL: the workload kind as it reads, put back with FIELDS_TAIL after its fields.
	wk() {
		local cl cv cp dg fs
		nx 0 "$BIN" get kind workload --tenant root --field class
		cl=$OUT
		nx 0 "$BIN" get kind workload --tenant root --field converges
		cv=$OUT
		nx 0 "$BIN" get kind workload --tenant root --field copies
		cp=$OUT
		nx 0 "$BIN" get kind workload --tenant root --field diagnoses
		dg=$OUT
		nx 0 "$BIN" get kind workload --tenant root --field fields
		fs=$(say "$OUT" | sed "s/]\$/$1]/")
		printf '{"changes": [{"op": "put", "kind": "kind", "name": "workload", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s%s}}]}\n' \
			"$cl" "$cv" "$cp" "$dg" "$fs" "${2:-}"
	}
	wk ',{"name":"label","type":{"base":"string","max_len":40},"default":"","effect":"live"}' >"$WORK/m-wk1.json"
	nx 0 "$BIN" apply -f "$WORK/m-wk1.json" --tenant root
	need committed "the label field on workload"
	L=$(field last)
	wk '' ', "migration": [{"step": "rename", "field": "label", "to": "tag"}]' | sed 's/"name":"label"/"name":"tag"/' >"$WORK/m-wk2.json"
	nx 0 "$BIN" plan -f "$WORK/m-wk2.json" --tenant root
	need "~ label (field 38): renamed to tag" "the workload rename's plan"
	need "  0 objects rewritten" "the workload rename's plan"
	nx 0 "$BIN" apply -f "$WORK/m-wk2.json" --tenant root
	need committed "the workload rename"
	sleep 5
	nx 0 "$BIN" get workload front --tenant demo --field rev
	[ "$OUT" = "$FREV" ] || fail "workload front went from revision $FREV to $OUT"
	nx 0 "$BIN" decisions --from "$L" --target "$FID" --count
	[ "$OUT" = 0 ] || fail "$OUT decisions name workload front after the rename"
	wk '' ', "migration": [{"step": "rename", "field": "image", "to": "img"}]' | sed 's/"id":1,"name":"image"/"id":1,"name":"img"/' >"$WORK/m-wk3.json"
	nx 2 "$BIN" apply -f "$WORK/m-wk3.json" --tenant root
	need "error[P0501] workload.image (field 1): read by this release (" "the rename of image"
	R7=$OUT
	# The release's next start keeps the person's field and writes nothing.
	stop
	n0=$(wc -l <"$D.out")
	E0=$("$BIN" log read --dir "$D" --from 1 | grep -c '"entry":')
	start "$BIN" "$D"
	tail -n +$((n0 + 1)) "$D.out" | grep -q 'brings this store forward' && fail "the restart planned a finalize: $(tail -n +$((n0 + 1)) "$D.out")"
	nx 0 "$BIN" get kind workload --tenant root
	say "$OUT" | grep -Eq '^ +38 tag +string' || fail "after a restart workload has no field 38 tag: $OUT"
	stop
	[ "$("$BIN" log read --dir "$D" --from 1 | grep -c '"entry":')" = "$E0" ] || fail "the restart added an entry"
	start "$BIN" "$D"
	say "7. workload: label added by changeset and renamed to tag (field 38), front still at revision $FREV, 0 decisions name it in 5 s, and a restart keeps tag and writes no entry; renaming image: $R7"

	# 8. A migration above the size limit.
	cat >"$WORK/m-kblob.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "blob", "fields": {"class": "declared", "fields": [
  {"name": "data", "type": {"base": "string", "max_len": 65536}, "default": "", "effect": "live"}]}}]}
EOF
	nx 0 "$BIN" apply -f "$WORK/m-kblob.json" --tenant demo
	V=$(head -c 45000 /dev/zero | tr '\0' x)
	for part in 0 1; do
		{
			printf '{"changes": ['
			i=0
			while [ $i -lt 50 ]; do
				[ $i -gt 0 ] && printf ','
				printf '{"op": "put", "kind": "blob", "name": "b%d-%d", "fields": {"data": "%s"}}' $part $i "$V"
				i=$((i + 1))
			done
			printf ']}\n'
		} >"$WORK/m-blobs$part.json"
		nx 0 "$BIN" apply -f "$WORK/m-blobs$part.json" --tenant demo
	done
	cat >"$WORK/m-kblob2.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "blob", "fields": {"class": "declared", "fields": [
  {"name": "data", "type": {"base": "list", "elem": {"base": "string", "max_len": 65536}}, "default": [], "effect": "live"}],
  "migration": [{"step": "convert", "field": "data", "fallback": []}]}}]}
EOF
	L=$(field last)
	nx 2 "$BIN" apply -f "$WORK/m-kblob2.json" --tenant demo
	need "error[P0603] blob: the migration's entry is " "the large migration"
	need " bytes, over the limit of 4194304 bytes for a migration" "the large migration"
	[ "$(field last)" = "$L" ] || fail "the refused migration moved the log from $L to $(field last)"
	say "8. 100 blobs of 45,000 bytes, data converted to a list: $OUT"
	[ "$(field failed_entries)" = 0 ] || fail "failed_entries is $(field failed_entries)"
	stop
	say "10. stages 1, 2 and 4: run on their own (scripts/stage1.sh, stage2.sh, stage4.sh)"
fi

if wants 4; then
	step "4. The first demonstration's steps 5 and 6, in both orders"
	# docs/design.md, "Build path": 5. Query the state as it was before. 6.
	# Change incompatibly a kind whose fields the release's own code does not
	# read, such as a kind the tenant declared, and see the plan list every
	# affected object and carry the migration. A change to a field the release
	# reads is refused instead. Steps 5 and 6 also run in the other order.
	#
	# Each order runs on a fresh store with step 2's history (h_setup), then two
	# tickets by p3, a second person, admin at the root: c in demo, size "XL",
	# and q in demo/sub, size "4". Step 5 is step 2's assertions 1 to 6
	# (h_step5). Step 6 adds an optional note to ticket (kind revision 2,
	# extending 1, nothing rewritten), then converts size from string to int
	# with fallback 0 (revision 3, tables of its own), and tries route.host as
	# an int. Order A runs step 5, step 6, then step 5 again; order B runs step
	# 6, then step 5.
	X3=$ROOT/examples/stage3
	# as TOKEN WANT ARGS...: nx with another token.
	as() {
		local tok=$1 want=$2
		shift 2
		OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
		CODE=$?
		if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
			fail "nextgen $* exited $CODE, want $want: $OUT"
		fi
	}
	fig() { nx 0 "$BIN" status --field "$1"; say "$OUT"; }
	# tickets FILE: name, identity and writer of every ticket in demo and demo/sub.
	tickets() {
		nx 0 "$BIN" list ticket --tenant demo
		say "$OUT" >"$1"
		nx 0 "$BIN" list ticket --tenant demo/sub
		say "$OUT" >>"$1"
		awk '{print $1, $2, $5}' "$1" | sort >"$1.writers"
	}
	# kindput KIND SED TAIL: a put of KIND as it reads now, its fields passed
	# through SED and TAIL added after them.
	kindput() {
		local cl cv cp dg fs
		nx 0 "$BIN" get kind "$1" --tenant root --field class
		cl=$OUT
		nx 0 "$BIN" get kind "$1" --tenant root --field converges
		cv=$OUT
		nx 0 "$BIN" get kind "$1" --tenant root --field copies
		cp=$OUT
		nx 0 "$BIN" get kind "$1" --tenant root --field diagnoses
		dg=$OUT
		nx 0 "$BIN" get kind "$1" --tenant root --field fields
		fs=$(say "$OUT" | sed "$2")
		printf '{"changes": [{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s%s}}]}\n' \
			"$1" "$cl" "$cv" "$cp" "$dg" "$fs" "$3"
	}

	# s4_store ORDER: a fresh store with step 2's history and p3's two tickets.
	s4_store() {
		TOK=$WORK/tokens4$1
		TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
		TOKEN_p3=$("$BIN" token add --file "$TOK" --person p3 --role admin | tail -1) || fail "token add p3"
		h_setup "$WORK/s4$1"
		as "$TOKEN_p3" 0 apply -f "$X3/p3-tickets.json" --tenant demo
		need committed "p3's ticket c"
		as "$TOKEN_p3" 0 apply -f "$X3/p3-sub-tickets.json" --tenant demo/sub
		need committed "p3's ticket q"
		nx 0 "$BIN" get ticket c --tenant demo --field writer
		[ "$OUT" = p3 ] || fail "ticket c's writer is $OUT, want p3"
	}

	# s4_step6 ORDER: the first demonstration's step 6. Sets N (the note's
	# index), LM (the last index before the convert) and M (the convert's).
	s4_step6() {
		local o=$1 c
		tickets "$D-w0"
		[ "$(wc -l <"$D-w0.writers" | tr -d ' ')" = 5 ] || fail "not 5 tickets: $(cat "$D-w0")"
		# A compatible change first: it rewrites nothing.
		nx 0 "$BIN" plan -f "$X3/kind-ticket-note.json" --tenant demo
		need "migration of kind ticket: revision 1 -> 2, extends revision 1's tables" "the plan of note"
		need "  0 objects rewritten" "the plan of note"
		nx 0 "$BIN" apply -f "$X3/kind-ticket-note.json" --tenant demo
		need committed "the apply of note"
		N=$(say "$OUT" | sed -n 's/^committed at index //p')
		say "${o}6.1. note added to ticket at index $N: kind revision 2, extending revision 1's tables; the plan says 0 objects rewritten"
		# The incompatible change: size from string to int, fallback 0.
		nx 0 "$BIN" plan -f "$X3/kind-ticket-int.json" --tenant demo
		say "$OUT" >"$D-plan"
		say "$OUT"
		need "migration of kind ticket: revision 2 -> 3, tables of its own" "the convert's plan"
		need "    ~ size (field 1): converted from string to int, fallback 0" "the convert's plan"
		need "  tenant root/demo: 3 objects rewritten" "the convert's plan"
		need "  tenant root/demo/sub: 2 objects rewritten" "the convert's plan"
		need "warning[W0801]: tenant root/demo/sub: 2 of its ticket objects are rewritten by tenant root/demo's change to kind ticket" "the convert's plan"
		need "  5 objects rewritten" "the convert's plan"
		# Every affected object, under its tenant, with its writer and its change.
		c=$(awk '/^  tenant /{t=$2} /^    ticket /{print t, $2, $4, $5, $6, $7, $8, $9}' "$D-plan" | LC_ALL=C sort | tr '\n' ';')
		[ "$c" = 'root/demo/sub: q (writer p3): size: "4" -> 4;root/demo/sub: s (writer owner): size: "2" -> 2;root/demo: a (writer owner): size: "5" -> 5;root/demo: b (writer owner): size: "1" -> 1;root/demo: c (writer p3): size: "XL" -> 0;' ] ||
			fail "the plan does not list the five tickets by tenant, each with its writer and change: $c"
		grep -q '^  entry size [0-9]* bytes, of a migration limit of 4194304$' "$D-plan" || fail "the plan does not give the entry's size against the limit"
		say "${o}6.2. the plan of size to int: every affected object by tenant (demo: a, b, c; demo/sub: q, s), c's \"XL\" taken by the fallback 0, a warning for demo/sub, and $(sed -n 's/^  entry size \([0-9]*\) bytes.*/an entry of \1 bytes/p' "$D-plan") of 4194304"
		LM=$(fig generation).$(fig last)
		nx 0 "$BIN" apply -f "$X3/kind-ticket-int.json" --tenant demo
		need committed "the convert"
		need "5 objects rewritten into the kind's new revision, with no outcome each" "the convert"
		M=$(say "$OUT" | sed -n 's/^committed at index //p')
		CSM=$(say "$OUT" | sed -n 's/^changeset \([^,]*\), .*/\1/p')
		[ -n "$CSM" ] || fail "the convert's apply names no changeset: $OUT"
		[ "${LM%.*}" = "${M%.*}" ] && [ "${LM#*.}" -eq $((${M#*.} - 1)) ] || fail "LM $LM is not the entry just before the convert's $M"
		[ "$(fig failed_entries)" = 0 ] || fail "failed_entries is $(fig failed_entries)"
		nx 0 "$BIN" get kind ticket --tenant demo
		need "describes  kind revision 3 (" "kind ticket after the convert"
		say "$OUT" | grep -q '^     7 migration    \[{.*"step":"convert".*}\]$' || fail "kind ticket does not carry the convert step: $OUT"
		c=$("$BIN" debug store --dir "$D" --kind ticket 2>&1) || fail "debug store: $c"
		say "$c" | grep -q '^ticket revision 3: 5 live ' || fail "debug store: $c"
		[ "$(say "$c" | grep -c ': 0 live ')" = 2 ] || fail "debug store: $c"
		tickets "$D-w1"
		diff "$D-w0.writers" "$D-w1.writers" >/dev/null || fail "a ticket's writer changed: $(diff "$D-w0.writers" "$D-w1.writers")"
		say "${o}6.3. applied at index $M: kind ticket at revision 3, carrying the convert step; debug store: $(say "$c" | sed 's/ (.*//' | tr '\n' ';' | sed 's/;$//; s/;/, /g'); every writer kept (a, b, s by owner; c, q by p3)"
		# A field the release reads: route.host to an int, even with a convert step.
		kindput route 's/"name":"host","required":true,"type":{"base":"string","max_len":253}/"name":"host","required":true,"type":{"base":"int"}/' \
			', "migration": [{"step": "convert", "field": "host", "fallback": 0}]' >"$D-route.json"
		grep -q '"name":"host","required":true,"type":{"base":"int"}' "$D-route.json" || fail "the route kind's host field did not read as expected: $(cat "$D-route.json")"
		c=$(fig last)
		nx 2 "$BIN" apply -f "$D-route.json" --tenant root
		need "error[P0501] route.host (field 1): read by this release (plan's route checks; the node's gateways)" "route.host to an int"
		[ "$(fig last)" = "$c" ] || fail "the refused change moved the log from $c to $(fig last)"
		say "${o}6.4. route.host to an int, with a convert step: refused, the log unchanged: $(say "$OUT" | grep P0501)"
		# The migration is its own entry in each object's history: the kind change's
		# changeset and the actor who applied it, the writer kept (ADR 0002).
		for c in a:owner c:p3; do
			nx 0 "$BIN" get ticket "${c%%:*}" --tenant demo --field id
			nx 0 "$BIN" history --id "$OUT"
			say "$OUT" | grep -q "^rev [0-9.]* at index $M by the migration of kind ticket to revision 3 (changeset $CSM, applied by owner), writer ${c#*:} kept, live\$" ||
				fail "ticket ${c%%:*}'s history does not show the migration at $M as its own entry, applied by owner, writer ${c#*:} kept: $OUT"
		done
		say "${o}6.5. history of ticket a (owner's) and c (p3's): the entry at $M reads \"by the migration of kind ticket to revision 3 (changeset ${CSM%%-*}..., applied by owner)\", with each writer kept"
	}

	# s4_past ORDER: step 5 across the migration, read after it: the shapes,
	# revisions and references as they were.
	s4_past() {
		local o=$1 KR1 KR3 NOW
		nx 0 "$BIN" get kind ticket --tenant demo --at "$I0"
		KR1=$(say "$OUT" | sed -n 's/^  describes  kind revision 1 (\(.*\))$/\1/p')
		[ -n "$KR1" ] || fail "get kind ticket --at I0 does not describe revision 1: $OUT"
		nx 0 "$BIN" get kind ticket --tenant demo
		KR3=$(say "$OUT" | sed -n 's/^  describes  kind revision 3 (\(.*\))$/\1/p')
		[ -n "$KR3" ] || fail "kind ticket is not at revision 3: $OUT"
		nx 0 "$BIN" get ticket a --tenant demo --at "$I0"
		say "$OUT"
		need "as of index $I0, commit time " "get ticket a --at I0"
		need "(kind revision $KR1)" "get ticket a --at I0"
		say "$OUT" | grep -Eq '^ +1 size +"3"$' || fail "get ticket a --at I0 does not show size \"3\", a string: $OUT"
		has " note " && fail "get ticket a --at I0 shows note, which did not exist then: $OUT"
		need "team[0] -> t2 unresolved" "get ticket a --at I0"
		nx 0 "$BIN" get ticket b --tenant demo --at "$I0"
		need "(kind revision $KR1)" "get ticket b --at I0"
		need "team[0] -> t1 $X" "get ticket b --at I0"
		nx 0 "$BIN" get ticket a --tenant demo
		need "(kind revision $KR3)" "get ticket a"
		say "$OUT" | grep -Eq '^ +1 size +5$' || fail "get ticket a does not show size 5, an int: $OUT"
		say "${o}5.7. get ticket a --at I0: size \"3\", a string, in kind revision 1 ($KR1), its team t2 not yet resolved; ticket b's team then was t1 X ($X); today ticket a is size 5 in kind revision 3 ($KR3)"
		NOW=$(fig generation).$(fig applied)
		nx 0 "$BIN" diff --id "$TA" --from "$I0" --to "$NOW"
		say "$OUT"
		[ "$(say "$OUT" | wc -l | tr -d ' ')" = 4 ] || fail "diff --id a --from I0 --to now: $OUT"
		[ "$(say "$OUT" | sed -n 2p)" = "~ ticket a $TA (kind revision 1 -> 3)" ] || fail "diff --id a --from I0 --to now does not name both kind revisions: $OUT"
		say "$OUT" | grep -q '^    size (field 1): "3" -> 5$' || fail "diff --id a --from I0 --to now does not show \"3\" -> 5: $OUT"
		say "$OUT" | grep -q '^    note (field 3): (absent) -> ""$' || fail "diff --id a --from I0 --to now does not mark note absent at I0: $OUT"
		say "${o}5.8. diff --id a --from I0 --to $NOW: kind revision 1 -> 3, size \"3\" -> 5, and note (absent) -> \"\", absent in revision 1, not null"
		# Just before the convert, by index and by time.
		nx 0 "$BIN" list ticket --tenant demo --at "$LM"
		say "$OUT"
		TLM=$(say "$OUT" | sed -n "s/^as of index $LM, commit time \(.*\)\$/\1/p")
		[ -n "$TLM" ] || fail "list ticket --at LM does not name its read point: $OUT"
		[ "$(say "$OUT" | grep '^ ' | tr -d ' ' | tr '\n' ' ')" = 'size="5" team="t2" size="1" team="t2" size="XL" team="t2" ' ] ||
			fail "list ticket --at LM does not show the sizes as strings: $OUT"
		nx 0 "$BIN" get kind ticket --tenant demo --at "$LM"
		need "describes  kind revision 2 (" "get kind ticket --at LM"
		nx 0 "$BIN" get ticket c --tenant demo --at "$TLM"
		need "as of index $LM, commit time $TLM" "get ticket c --at TLM"
		need "(kind revision $KR1)" "get ticket c --at TLM"
		# ADR 0002 asks for the kind's shape at the read point, revision 2 with note; the
		# first build shows the row in the revision it was written under, and says so.
		need "  shape      kind revision 1, as it was written; the kind was at revision 2 at this read point" "get ticket c --at TLM"
		say "$OUT" | grep -Eq '^ +1 size +"XL"$' || fail "get ticket c --at TLM does not show size \"XL\": $OUT"
		say "${o}5.9. list ticket --at $LM, the last index before the convert at $M: a \"5\", b \"1\", c \"XL\", all strings; its commit time $TLM resolves to index $LM; the kind was at revision 2 then, and ticket c reads \"XL\" in revision 1, the revision it was written under, with a line saying the kind was at revision 2 (ADR 0002's shape at the read point is not built: see \"not shown\")"
		nx 0 "$BIN" diff --tenant demo --from "$LM" --to "$M"
		say "$OUT"
		TM=$(say "$OUT" | sed -n "s/^diff of tenant root\/demo from index $LM (commit time $TLM) to index $M (commit time \(.*\))\$/\1/p")
		[ -n "$TM" ] || fail "diff --tenant demo across the convert does not name M's commit time: $OUT"
		[ "$(say "$OUT" | grep '^[-+~] ' | cut -d' ' -f1-3 | tr '\n' ';')" = '~ kind ticket;~ ticket a;~ ticket b;~ ticket c;' ] ||
			fail "diff --tenant demo across the convert does not show exactly kind ticket and tickets a, b and c changed: $OUT"
		say "$OUT" | grep -q '^    migration (field 7): \[\] -> \[{"fallback":0,"field":"size","step":"convert"}\]$' || fail "diff --tenant demo across the convert does not show the kind's migration: $OUT"
		say "$OUT" | grep -q '^    size (field 1): "XL" -> 0$' || fail "diff --tenant demo across the convert does not show c's fallback: $OUT"
		say "${o}5.10. diff --tenant demo --from $LM --to $M: kind ticket changed, with its migration step, and tickets a, b and c, \"XL\" -> 0 among them; nothing from demo/sub"
		# demo/sub's history of the rewrite: q and s, each converted.
		nx 0 "$BIN" diff --tenant demo/sub --from "$LM" --to "$M"
		say "$OUT"
		[ "$(say "$OUT" | grep '^[-+~] ' | cut -d' ' -f1-3 | tr '\n' ';')" = '~ ticket q;~ ticket s;' ] ||
			fail "diff --tenant demo/sub across the convert does not show exactly tickets q and s: $OUT"
		[ "$(say "$OUT" | grep '^    size ' | tr '\n' ';')" = '    size (field 1): "4" -> 4;    size (field 1): "2" -> 2;' ] ||
			fail "diff --tenant demo/sub across the convert does not show q's and s's sizes converted: $OUT"
		say "${o}5.11. diff --tenant demo/sub --from $LM --to $M: tickets q \"4\" -> 4 and s \"2\" -> 2, rewritten by demo's change"
		# A read by time between the two entries, not only at a commit time: 1 ms before
		# the convert's commit time is LM, and the convert's commit time itself is M.
		nx 0 "$BIN" get ticket c --tenant demo --at "$TM"
		need "as of index $M, commit time $TM" "get ticket c --at TM"
		say "$OUT" | grep -Eq '^ +1 size +0$' || fail "get ticket c --at TM does not show size 0: $OUT"
		if [ "$TLM" = "$TM" ]; then
			say "${o}5.12. get ticket c --at $TM: index $M, size 0; LM and M share a commit millisecond, so 1 ms before is not between them, and is not read"
		else
			TB=$(ms_before "$TM")
			nx 0 "$BIN" get ticket c --tenant demo --at "$TB"
			need "as of index $LM, commit time $TLM" "get ticket c --at TM minus 1 ms"
			say "$OUT" | grep -Eq '^ +1 size +"XL"$' || fail "get ticket c --at TM minus 1 ms does not show size \"XL\": $OUT"
			say "${o}5.12. get ticket c --at $TM, the convert's commit time: index $M, size 0; at $TB, 1 ms before: index $LM, size \"XL\""
		fi
	}

	# ms_before T: the RFC 3339 time 1 ms before T, a time as the API prints it
	# (YYYY-MM-DDTHH:MM:SS.mmmZ).
	ms_before() {
		local s=${1%.*} ms=${1##*.} e
		ms=${ms%Z}
		if [ "$((10#$ms))" -gt 0 ]; then
			printf '%s.%03dZ\n' "$s" $((10#$ms - 1))
			return
		fi
		e=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "$s" +%s 2>/dev/null || date -u -d "${s}Z" +%s) || fail "ms_before $1"
		printf '%s.999Z\n' "$(date -j -u -r $((e - 1)) +%Y-%m-%dT%H:%M:%S 2>/dev/null || date -u -d "@$((e - 1))" +%Y-%m-%dT%H:%M:%S)"
	}

	say "-- order A: step 5, then step 6, then step 5 again"
	s4_store a
	say "A. step 5, before any migration:"
	h_step5 "A5."
	say "A. step 6:"
	s4_step6 A
	say "A. step 5 again, after the migration:"
	h_step5 "A5."
	s4_past A
	stop

	say ""
	say "-- order B: step 6, then step 5"
	s4_store b
	say "B. step 6, before any as-of read:"
	s4_step6 B
	say "B. step 5, at points before the migration:"
	h_step5 "B5."
	s4_past B
	stop

	say ""
	say "not shown, because of the stage's three cuts (plans/stage3.md, \"The three cuts\"):"
	say "  a watch seeing the migration: subscriptions are cut, so there is no feed for tenants and no watch in the command-line tool; the internal Subscribe carries the move rows, and no controller watches a declared kind"
	say "  a query language over the past: query workers are cut; the past is read by get --at, list --at and diff, not by a query"
	say "  the 150,000-object migration: the chunked migration is cut; a migration is one log entry of at most 4 MiB, about 13,000 tickets at slice 3's 320 bytes an object"
	say "not shown, short of ADR 0002:"
	say "  an as-of read in the kind's shape at the read point: the first build shows each row in the kind revision it was written under, and names the revision the kind was at then (5.9: at LM the kind was revision 2, with note; ticket c reads in revision 1, without it)"
	say "stages 1, 2 and 4: run on their own (scripts/stage1.sh, stage2.sh, stage4.sh)"
fi

nested_reads
say ""
say "PASS"
rm -rf "$WORK"
