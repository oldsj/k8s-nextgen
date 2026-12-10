#!/usr/bin/env bash
# Stage 5, authoring in TypeScript (plans/stage5.md): the steps of each slice, and a
# shell for the owner to try it in. It needs bash 3.2 and no jq, node or curl.
#
#   scripts/stage5.sh                     # the steps; prints PASS or the failing step
#   scripts/stage5.sh try                 # build, start a server, open a shell to try it
#   NEXTGEN=/path/to/nextgen scripts/stage5.sh   # a prebuilt binary; step 1.9 needs Go
#   TSC=/path/to/tsc scripts/stage5.sh          # step 1.8 with a native type checker
#   STEPS="1" scripts/stage5.sh                 # only these steps
#
# Run it from anywhere: it works in experiments/first-build, because the positions it
# checks are the paths as typed there (examples/stage5/demo.ts:19).
#
# What the script relies on from nextgen, beyond stage1.sh's list:
#   - `types` prints "wrote DIR/kinds.d.ts: N kinds as T sees them, read at index X".
#   - A refusal or a rejection for a source file prints `error[CODE] ...` and, on a line
#     below it, "  --> FILE:LINE:COLUMN   TEXT OF THE LINE".
#   - `evaluate` prints the changeset as JSON on stdout, and nothing else there.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT" || exit 1
EX=examples/stage5
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}

say() { printf '%s\n' "$*"; }

# try: the owner's shell (plans/stage5.md, slice 1, "What the owner types").
if [ "${1:-}" = try ]; then
	say "building bin/nextgen (the first build fetches two libraries from the Go module proxy)"
	nice -n 19 go build -p 2 -o bin/nextgen ./cmd/nextgen || exit 1
	T=$(mktemp -d "$TMPROOT/stage5-try.XXXXXX")
	SPID=""
	finish() {
		if [ -n "$SPID" ]; then
			kill -TERM "$SPID" 2>/dev/null
			wait "$SPID" 2>/dev/null
		fi
		rm -rf "$T"
		rm -f bin/n
		say ""
		say "stopped the server; removed its directory and bin/n"
		say "to try again: scripts/stage5.sh try"
		say "to run the steps: scripts/stage5.sh"
	}
	trap finish EXIT
	trap 'exit 1' INT TERM HUP
	TOKEN=$(bin/nextgen token add --file "$T/tokens" --person owner --role admin | tail -1)
	[ -n "$TOKEN" ] || { say "token add printed no token"; exit 1; }
	bin/nextgen server --dir "$T/store" --tokens "$T/tokens" --secret-key "$T/secrets.key" >"$T/server.out" 2>"$T/server.err" &
	SPID=$!
	i=0
	while [ ! -f "$T/store/nextgen.addr" ]; do
		kill -0 "$SPID" 2>/dev/null || { say "the server exited while starting:"; tail -5 "$T/server.err"; exit 1; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 1; }
		sleep 0.1
	done
	{
		say '#!/bin/sh'
		say "# Written by scripts/stage5.sh try, and removed when its shell exits."
		say "NEXTGEN_TOKEN='$TOKEN' exec '$ROOT/bin/nextgen' \"\$@\" --dir '$T/store'"
	} >bin/n
	chmod 700 bin/n
	cat <<'EOF'

A server is running on a fresh store. bin/n is nextgen with that server filled in.
Type these, one at a time:

  bin/n apply -f examples/stage5/tenant.ts --tenant root
  bin/n types --tenant demo --out examples/stage5
  bin/n plan -f examples/stage5/demo.ts --tenant demo
  bin/n apply -f examples/stage5/demo.ts --tenant demo
  bin/n get workload web --tenant demo --field source
  bin/n plan -f examples/stage5/mistakes/misspelled-field.ts --tenant demo
  bin/n evaluate -f examples/stage5/demo.ts --tenant demo     # optional: the JSON it becomes
  code examples/stage5                                         # optional: open mistakes/ and see the editor flag imge
  exit                                                         # stops the server and cleans up

EOF
	"${SHELL:-/bin/sh}"
	exit 0
fi

WORK=$(mktemp -d "$TMPROOT/stage5.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEPS=${STEPS:-"1 2 3 4"}
STEP=""
PID=""
D=$WORK/main
TOK=$WORK/tokens

step() { STEP=$1; say ""; say "== $1"; }
pass() { say "PASS $STEP"; }
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a nested read of the store was reported: $NEXTGEN_READ_CHECK" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/nested-reads
wants() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
cleanup() {
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

OUT=""
CODE=0
# nx WANT ARGS...: a client command as the owner; output (both streams) in $OUT.
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT"
	fi
}
# nxo WANT ARGS...: as nx, with stdout alone in $OUT.
nxo() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN "$BIN" "$@" --dir "$D" 2>"$WORK/stderr" </dev/null)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* exited $CODE, want $want: $OUT $(cat "$WORK/stderr")"
	fi
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
last() { nx 0 status --field last; say "$OUT"; }
lineof() { grep -n -F "$2" "$1" | head -1 | cut -d: -f1; }

if [ -z "${NEXTGEN:-}" ]; then
	nice -n 19 go vet ./... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m)"
TOKEN=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
[ -n "$TOKEN" ] || fail "token add printed no token"
mkdir -p "$D"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" >"$D.out" 2>"$D.err" &
PID=$!
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready within 30 s"
	sleep 0.1
done

if wants 1; then
	step "1.1 a tenant from a source file"
	nx 0 apply -f $EX/tenant.ts --tenant root
	need "committed"
	nx 0 get tenant demo --tenant root --field id
	pass

	step "1.2 types from the server's kinds"
	nx 0 types --tenant demo --out "$WORK/types"
	need "21 kinds as root/demo sees them"
	for want in 'declare function workload(name: string, fields: WorkloadFields): Workload;' \
		'  image: string;' '  calls?: Ref<"workload">[];' '  memory?: Bytes;'; do
		grep -q -F -x "$want" "$WORK/types/kinds.d.ts" || fail "kinds.d.ts lacks the line: $want"
	done
	grep -q 'function placement' "$WORK/types/kinds.d.ts" && fail "kinds.d.ts has a function for the decision kind placement"
	[ -f "$WORK/types/tsconfig.json" ] || fail "no tsconfig.json written"
	nx 0 types --tenant demo --out "$WORK/types2"
	cmp -s "$WORK/types/kinds.d.ts" "$WORK/types2/kinds.d.ts" || fail "two runs of types differ"
	pass

	step "1.3 one changeset, one diff"
	nxo 0 evaluate -f $EX/demo.ts --tenant demo
	say "$OUT" >"$WORK/ev1.json"
	nxo 0 evaluate -f $EX/demo.ts --tenant demo
	say "$OUT" >"$WORK/ev2.json"
	cmp -s "$WORK/ev1.json" "$WORK/ev2.json" || fail "two evaluations differ: $(diff "$WORK/ev1.json" "$WORK/ev2.json")"
	nx 0 plan -f "$WORK/ev1.json" --tenant demo
	d1=$(say "$OUT" | grep '^diff sha256:')
	nx 0 plan -f $EX/demo.ts --tenant demo
	d2=$(say "$OUT" | grep '^diff sha256:')
	nx 0 plan -f examples/stage1/two-workloads.json --tenant demo
	d3=$(say "$OUT" | grep '^diff sha256:')
	[ -n "$d1" ] && [ "$d1" = "$d2" ] && [ "$d2" = "$d3" ] || fail "diff lines differ: evaluated JSON $d1; source $d2; stage 1 JSON $d3"
	say "$d1"
	pass

	step "1.4 plan of a source file"
	nx 0 plan -f $EX/demo.ts --tenant demo
	need "+ workload api (new)"
	need "+ workload web (new)"
	need "web.calls[0] -> api (new in this changeset)"
	has "error[" && fail "the plan has an error: $OUT"
	pass

	step "1.5 apply of a source file"
	nx 0 apply -f $EX/demo.ts --tenant demo
	need "committed"
	n=$(lineof $EX/demo.ts 'workload("web"')
	nx 0 get workload web --tenant demo --field source
	[ "$OUT" = "$EX/demo.ts:$n" ] || fail "web's source is \"$OUT\", want $EX/demo.ts:$n"
	nx 0 get workload api --tenant demo --field id
	api=$OUT
	nx 0 get workload web --tenant demo --field calls.resolved
	[ "$OUT" = "$api" ] || fail "web.calls resolves to \"$OUT\", want api's identity $api"
	nx 2 delete workload api --tenant demo
	need "error[P0301]"
	need "web"
	pass

	step "1.6 mistakes, each at its position"
	at=$(last)
	# FILE CODE LINE:COLUMN: plan and apply each exit 2 and print the code and the position.
	while read -r f code pos; do
		for cmd in plan apply; do
			nx 2 $cmd -f "$EX/$f" --tenant demo
			need "error[$code]" "$cmd $f"
			need "  --> $EX/$f:$pos   " "$cmd $f"
		done
	done <<EOF
mistakes/misspelled-field.ts P0103 2:28
mistakes/misspelled-field.ts P0101 2:28
mistakes/port-out-of-range.ts P0104 2:28
mistakes/never-declared.ts T0103 6:15
mistakes/volume-in-calls.ts T0105 4:28
mistakes/bare-name.ts T0105 2:28
declared-twice.ts T0104 6:11
mistakes/key-twice.ts T0101 5:3
mistakes/syntax-error.ts T0101 4:3
EOF
	nx 2 plan -f $EX/declared-twice.ts --tenant demo
	need "first declared at $EX/demo.ts:$(lineof $EX/demo.ts 'workload("api"'):28"
	[ "$(last)" = "$at" ] || fail "a refused source file moved the last index from $at to $(last)"
	nx 0 plan -f $EX/mistakes/unresolved-ref.ts --tenant demo
	need "web2.calls[0] -> paymnts (unresolved)"
	pass

	step "1.7 sealed"
	while read -r f pos; do
		nx 2 plan -f "$EX/sealed/$f" --tenant demo
		case $OUT in "error[T0103]"* | "error[T0102]"*) ;; *) fail "$f: want T0103 or T0102: $OUT" ;; esac
		need "  --> $EX/sealed/$f:$pos" "$f"
	done <<EOF
date-now.ts 4:
new-date.ts 2:
random.ts 4:
environment.ts 5:
fetch.ts 3:
timer.ts 3:
code-from-string.ts 3:
import-fs.ts 2:
require.ts 3:
dynamic-import.ts 3:
EOF
	t0=$(date +%s)
	nx 2 plan -f $EX/sealed/endless-loop.ts --tenant demo
	t1=$(date +%s)
	need "error[T0201]"
	[ $((t1 - t0)) -le 4 ] || fail "the endless loop was stopped after $((t1 - t0)) s, want at most 4"
	[ "$(last)" = "$at" ] || fail "a sealed file moved the last index from $at to $(last)"
	pass

	step "1.8 the type checker"
	if [ -z "${TSC:-}" ]; then
		say "SKIP 1.8: no type checker (set TSC)"
	else
		C=$WORK/tsc
		mkdir -p "$C"
		cp -R $EX/. "$C/"
		cp "$WORK/types/kinds.d.ts" "$WORK/types/tsconfig.json" "$C/"
		printf '{"extends":"./tsconfig.json","include":["kinds.d.ts","demo.ts","prod.ts","tenant.ts"]}\n' >"$C/ok.json"
		OUT=$(cd "$C" && "$TSC" -p ok.json 2>&1) || fail "demo.ts and prod.ts do not type-check: $OUT"
		printf '{"extends":"./tsconfig.json","include":["kinds.d.ts","mistakes/misspelled-field.ts"]}\n' >"$C/m.json"
		OUT=$(cd "$C" && "$TSC" -p m.json 2>&1)
		need "TS2561"
		need "'imge'"
		printf '{"extends":"./tsconfig.json","include":["kinds.d.ts","mistakes/volume-in-calls.ts"]}\n' >"$C/v.json"
		OUT=$(cd "$C" && "$TSC" -p v.json 2>&1)
		need "TS2322"
		pass
	fi

	step "1.9 imports"
	if command -v go >/dev/null; then
		bad=$(go list -deps ./internal/store ./internal/admission ./internal/controllers ./internal/api ./internal/view |
			grep -E 'evanw/esbuild|dop251/goja|internal/authoring$')
		[ -z "$bad" ] || fail "the server's packages import: $bad"
		pass
	else
		say "SKIP 1.9: no Go"
	fi

	# 1.10 to 1.14 came from the independent check of slice 1.
	step "1.10 an imported file runs, its names used or not"
	nxo 0 evaluate -f $EX/imports/unused-name.ts --tenant demo
	need '"name": "base"' "the base's workload"
	need '"name": "top"'
	pass

	step "1.11 await, and a promise nobody handled"
	at=$(last)
	nx 2 plan -f $EX/sealed/await.ts --tenant demo
	need "error[T0101]"
	need "  --> $EX/sealed/await.ts:$(lineof $EX/sealed/await.ts 'await Promise'):"
	nx 2 plan -f $EX/sealed/rejected.ts --tenant demo
	need "error[T0103]"
	need "  --> $EX/sealed/rejected.ts:$(lineof $EX/sealed/rejected.ts 'missing.image'):"
	nx 2 apply -f $EX/sealed/rejected.ts --tenant demo
	[ "$(last)" = "$at" ] || fail "a refused file moved the last index from $at to $(last)"
	pass

	step "1.12 a source file's own source-map comment is never followed"
	S=$WORK/sm
	mkdir -p "$S/out" "$S/src"
	printf 'line one, outside\nPRIVATE-LINE-TWO\n' >"$S/out/private.txt"
	printf 'workload("g", { image: "x", calls: ["bare"] } as any);\n//# sourceMappingURL=../out/private.txt\n' >"$S/src/file.ts"
	MAP=$(printf '{"version":3,"sources":["../out/private.txt"],"names":[],"mappings":"AACA;AAAA;AAAA"}' | base64 | tr -d '\n')
	printf 'workload("g", { image: "x", calls: ["bare"] } as any);\n//# sourceMappingURL=data:application/json;base64,%s\n' "$MAP" >"$S/src/inline.ts"
	printf 'workload("mapped", { image: "x" });\n//# sourceMappingURL=data:application/json;base64,%s\n' "$MAP" >"$S/src/stored.ts"
	printf 'workload("m", { image: "x" }); //# sourceMappingURL=../out/private.txt\n' >"$S/src/midline.ts"
	for f in file inline; do
		nx 2 plan -f "$S/src/$f.ts" --tenant demo
		need "error[T0105]" "$f.ts"
		need "  --> $S/src/$f.ts:1:" "$f.ts"
		has PRIVATE && fail "$f.ts: a refusal printed a line of a file the comment named: $OUT"
	done
	nx 0 apply -f "$S/src/stored.ts" --tenant demo
	nx 0 get workload mapped --tenant demo --field source
	[ "$OUT" = "$S/src/stored.ts:1" ] || fail "the stored position is \"$OUT\", want $S/src/stored.ts:1"
	nx 2 plan -f "$S/src/midline.ts" --tenant demo
	need "error[T0101]" "midline.ts"
	has PRIVATE && fail "midline.ts: $OUT"
	pass

	step "1.13 no link or import attribute reads a file outside the folder"
	L=$WORK/ln
	mkdir -p "$L/out" "$L/src"
	say '{"secret":"OUTSIDE-SECRET"}' >"$L/out/creds.json"
	say 'export const leaked = "OUTSIDE-SECRET";' >"$L/out/lib.ts"
	ln -s ../out/creds.json "$L/src/linked.json"
	ln -s ../out/lib.ts "$L/src/linked.ts"
	ln -s ../out "$L/src/linkdir"
	say '{"v":"inside"}' >"$L/src/data.json"
	say 'export const x = 1;' >"$L/src/inside.ts"
	say 'import c from "./linked.json"; workload("g", { image: "x", env: { C: c.secret } });' >"$L/src/json.ts"
	say 'import { leaked } from "./linked"; workload("g", { image: "x", env: { C: leaked } });' >"$L/src/ts.ts"
	say 'import c from "./linkdir/creds.json"; workload("g", { image: "x", env: { C: c.secret } });' >"$L/src/dir.ts"
	say '// @ts-ignore' >"$L/src/text.ts"
	say 'import t from "./inside.ts" with { type: "text" }; workload("g", { image: "x", env: { C: String(t) } });' >>"$L/src/text.ts"
	for f in json ts dir text; do
		nx 2 evaluate -f "$L/src/$f.ts" --tenant demo
		need "error[T0102]" "$f.ts"
		has OUTSIDE && fail "$f.ts: a file outside the folder was read: $OUT"
	done
	say 'import c from "./data.json" with { type: "json" }; workload("g", { image: "x", env: { C: c.v } });' >"$L/src/ok.ts"
	nxo 0 evaluate -f "$L/src/ok.ts" --tenant demo
	need '"C": "inside"' "a JSON import inside the folder, with its attribute"
	pass

	step "1.14 types for a kind whose name is not an identifier"
	nx 0 apply -f $EX/kind-demo-widget.json --tenant demo
	nx 0 types --tenant demo --out "$WORK/types3"
	grep -q -F 'interface Kind_demo$widgetFields {' "$WORK/types3/kinds.d.ts" || fail "kinds.d.ts has no type for demo-widget: $(grep -n -i 'demo.widget' "$WORK/types3/kinds.d.ts")"
	grep -q -F 'Demo-widget' "$WORK/types3/kinds.d.ts" && fail "kinds.d.ts holds a type name with a hyphen"
	say 'export const w = declare("demo-widget", "w1", { shape: "round" });' >"$WORK/types3/use.ts"
	nxo 0 evaluate -f "$WORK/types3/use.ts" --tenant demo
	need '"kind": "demo-widget"'
	if [ -n "${TSC:-}" ]; then
		OUT=$(cd "$WORK/types3" && "$TSC" -p tsconfig.json 2>&1) || fail "kinds.d.ts with demo-widget does not type-check: $OUT"
	fi
	pass
fi

for s in 2 3 4; do
	if wants $s; then
		step "$s"
		say "not built (slice $s)"
	fi
done

kill -TERM "$PID"
wait "$PID" || fail "server did not stop cleanly"
PID=""
if [ -s "$NEXTGEN_READ_CHECK" ]; then
	say "FAIL: a nested read of the store:" >&2
	cat "$NEXTGEN_READ_CHECK" >&2
	exit 1
fi
say ""
say "PASS"
rm -rf "$WORK"
