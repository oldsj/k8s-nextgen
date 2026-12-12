#!/usr/bin/env bash
# Stage 5, authoring in TypeScript (plans/stage5.md): the steps of each slice, and a
# shell for the owner to try it in. It needs bash 3.2 and no jq, node or curl.
#
#   scripts/stage5.sh                     # the steps; prints PASS or the failing step
#   scripts/stage5.sh try                 # build, start a server, open a shell to try it
#   NEXTGEN=/path/to/nextgen scripts/stage5.sh   # a prebuilt binary; step 1.9 needs Go
#   TSC=/path/to/tsc scripts/stage5.sh          # step 1.8 with a native type checker
#   STEPS="1" scripts/stage5.sh                 # only these steps
#   STAGE4_VM=NAME scripts/stage5.sh            # step 4L inside that OrbStack machine, when it runs
#
# Run it from anywhere: it works in experiments/first-build, because the positions it
# checks are the paths as typed there (examples/stage5/demo.ts:19).
#
# What the script relies on from nextgen, beyond stage1.sh's list:
#   - `types` prints "wrote DIR/kinds.d.ts: N kinds as T sees them, read at index X".
#   - A refusal or a rejection for a source file prints `error[CODE] ...` and, on a line
#     below it, "  --> FILE:LINE:COLUMN   TEXT OF THE LINE".
#   - `evaluate` prints the changeset as JSON on stdout, and nothing else there.
#   - `view` prints, on the line under a diagnosis's first line, "    --> FILE:LINE" and,
#     when that line of a .ts file here declares the workload, three spaces and the line;
#     `explain` prints the same, indented six spaces, under each "diagnosis:" line.
#   - A stopped evaluation prints one refusal, T0201 to T0206, with a line
#     "  stage S, measured M, enforced by E" under the position, if there is one.
#   - NEXTGEN_EVAL_TRACE=FILE makes the tool write, before it starts the evaluating process,
#     that process's arguments, environment, extra descriptors, cgroup and request as JSON.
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
	FPID=""
	finish() {
		if [ -n "$FPID" ]; then
			kill -TERM "$FPID" 2>/dev/null
			wait "$FPID" 2>/dev/null
		fi
		if [ -n "$SPID" ]; then
			kill -TERM "$SPID" 2>/dev/null
			wait "$SPID" 2>/dev/null
		fi
		rm -rf "$T"
		rm -f bin/n
		say ""
		say "stopped the server and the fake node; removed their directory and bin/n"
		say "to try again: scripts/stage5.sh try"
		say "to run the steps: scripts/stage5.sh"
	}
	trap finish EXIT
	trap 'exit 1' INT TERM HUP
	TOKEN=$(bin/nextgen token add --file "$T/tokens" --person owner --role admin | tail -1)
	[ -n "$TOKEN" ] || { say "token add printed no token"; exit 1; }
	NODE=$(bin/nextgen token add --file "$T/tokens" --node fake-a | tail -1)
	[ -n "$NODE" ] || { say "token add --node printed no token"; exit 1; }
	# Time scale 10, as stage2.sh runs: a diagnosis shows in seconds, not minutes.
	bin/nextgen server --dir "$T/store" --tokens "$T/tokens" --secret-key "$T/secrets.key" \
		--time-scale 10 --progress-deadline 8s >"$T/server.out" 2>"$T/server.err" &
	SPID=$!
	i=0
	while [ ! -f "$T/store/nextgen.addr" ]; do
		kill -0 "$SPID" 2>/dev/null || { say "the server exited while starting:"; tail -5 "$T/server.err"; exit 1; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 1; }
		sleep 0.1
	done
	# One fake node, scripted to break broken.ts's workloads five ways. A name not in its
	# script runs as it should, so demo.ts's workloads become ready on it.
	mkdir -p "$T/fake-a"
	NEXTGEN_TOKEN="$NODE" bin/nextgen fake run --server "http://$(cat "$T/store/nextgen.addr")" --node fake-a --dir "$T/fake-a" \
		--script "missing=fail,crash=exit:1,listener=listen:9090,hog=oom:200,orders=needenv:DB_HOST,shop=waitfor:orders" \
		--time-scale 10 >"$T/fake-a.log" 2>&1 &
	FPID=$!
	{
		say '#!/bin/sh'
		say "# Written by scripts/stage5.sh try, and removed when its shell exits."
		say "NEXTGEN_TOKEN='$TOKEN' exec '$ROOT/bin/nextgen' \"\$@\" --dir '$T/store'"
	} >bin/n
	chmod 700 bin/n
	cat <<'EOF'

A server is running on a fresh store, at time scale 10, with one fake node, fake-a.
bin/n is nextgen with that server filled in. Type these, one at a time.

Declare, plan, apply:
  bin/n apply -f examples/stage5/tenant.ts --tenant root
  bin/n types --tenant demo --out examples/stage5
  bin/n plan -f examples/stage5/demo.ts --tenant demo
  bin/n apply -f examples/stage5/demo.ts --tenant demo
  bin/n get workload web --tenant demo --field source
  bin/n plan -f examples/stage5/mistakes/misspelled-field.ts --tenant demo
  bin/n evaluate -f examples/stage5/demo.ts --tenant demo     # optional: the JSON it becomes
  code examples/stage5                                         # optional: open mistakes/ and see the editor flag imge

A layer: prod.ts changes web's memory and env without editing demo.ts. Note the index
demo.ts's apply printed ("committed at index 1.8", say): it is the state before the layer.
  bin/n plan -f examples/stage5/prod.ts --tenant demo
  bin/n apply -f examples/stage5/prod.ts --tenant demo
  bin/n get workload web --tenant demo --field source          # still demo.ts: where web is declared
  bin/n plan -f examples/stage5/prod-typo.ts --tenant demo     # a typo in a layer, shown at the layer's line
  bin/n get workload web --tenant demo --at 1.8                # web as it was before the layer

Five ways to break, and one fix (the fake node plays each failure):
  bin/n apply -f examples/stage5/tenants.ts --tenant root
  bin/n apply -f examples/stage5/broken.ts --tenant lab
  bin/n view workload crash --tenant lab                       # after a few seconds; also missing, listener, hog, orders, shop
  bin/n apply -f examples/stage5/fixed.ts --tenant lab
  bin/n view workload shop --tenant lab                        # ready; its revision did not change

A diagnosis points at the line of the source file that declared the workload:
  bin/n view workload crash --tenant lab                       # under R0102: --> examples/stage5/broken.ts:19 and that line
  bin/n view workload crash --tenant lab --field diagnosis.declared
  bin/n explain workload crash --tenant lab                    # the same line under each diagnosis
  (cd /tmp && $OLDPWD/bin/n view workload crash --tenant lab)  # elsewhere: the position from the store, with no text

A kind, its objects, and an incompatible change to it:
  bin/n apply -f examples/stage5/kind-team.ts --tenant demo
  bin/n apply -f examples/stage5/kind-ticket.ts --tenant demo
  bin/n types --tenant demo --out examples/stage5              # ticket() appears; size is a string
  bin/n apply -f examples/stage5/tickets.ts --tenant demo
  bin/n plan -f examples/stage5/kind-ticket-v2.ts --tenant demo   # each ticket, and what its size becomes
  bin/n apply -f examples/stage5/kind-ticket-v2.ts --tenant demo
  bin/n types --tenant demo --out examples/stage5              # size is now a number
  bin/n plan -f examples/stage5/tickets.ts --tenant demo       # refused at "XL", the line the editor flags too

  exit                                                         # stops the server and the fake node, and cleans up

EOF
	"${SHELL:-/bin/sh}"
	exit 0
fi

WORK=$(mktemp -d "$TMPROOT/stage5.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEPS=${STEPS:-"1 2 3 4 4L"}
# Step 4L removes the evaluations' parent cgroup at its end if this run made it: any step's
# evaluation on Linux as root makes it.
EV=/sys/fs/cgroup/nextgen-eval
made=""
[ -d $EV ] || made=1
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
FAKES=""
cleanup() {
	local p
	for p in $FAKES; do
		kill -CONT "$p" 2>/dev/null
		kill -9 "$p" 2>/dev/null
	done
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
	wait 2>/dev/null
	# A failed step keeps the work folder to be read; an interrupted run removes it, with
	# the tokens and the secrets key in it.
	[ -n "$STOPPED" ] && rm -rf "$WORK"
}
STOPPED=""
trap cleanup EXIT
trap 'STOPPED=1; exit 130' INT HUP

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
	# The kinds are the server's: every kind in the root, and none yet in demo. The names
	# list prints and the names the types hold must be one set, compared name by name.
	nx 0 list kind --tenant root
	listed=$(say "$OUT" | awk '{print $1}' | sort)
	nk=$(say "$listed" | grep -c .)
	[ "$nk" -gt 0 ] || fail "list kind printed no kind"
	nx 0 types --tenant demo --out "$WORK/types"
	[ "$OUT" = "$(say "$OUT" | grep -x "wrote $WORK/types/kinds.d.ts: $nk kinds as root/demo sees them, read at index [0-9]*\.[0-9]*")
wrote $WORK/types/tsconfig.json" ] || fail "types printed other than $nk kinds: $OUT"
	typed=$(sed -n 's/^type KindName = \(.*\);$/\1/p' "$WORK/types/kinds.d.ts" | tr -d '" ' | tr '|' '\n' | sort)
	[ "$listed" = "$typed" ] || fail "the kinds listed and the kinds typed differ: $(diff <(say "$listed") <(say "$typed"))"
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

if wants 2; then
	# Step 2: the whole first demonstration from source files, one of them a layer
	# (plans/stage5.md, slice 2). It runs on the store step 1 left, on a server restarted at
	# time scale 10 with a fake node, as stage2.sh runs; on a fresh store it first applies
	# what step 1 would have.
	SCALE=10
	ADDR=$(cat "$D/nextgen.addr")
	URL="http://$ADDR"
	for n in fake-a fake-e; do
		t=$("$BIN" token add --file "$TOK" --node "$n" | tail -1)
		[ -n "$t" ] || fail "token add --node $n printed no token"
		eval "TOKEN_$(say "$n" | tr - _)=\$t"
	done
	# start: the server on the same store and address, at time scale 10.
	start() {
		local i=0
		rm -f "$D/nextgen.addr"
		NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen "$ADDR" \
			--time-scale $SCALE --progress-deadline 8s >>"$D.out" 2>>"$D.err" &
		PID=$!
		while [ ! -f "$D/nextgen.addr" ]; do
			kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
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
	kill9() {
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
		PID=""
	}
	dead() {
		local i=0
		while kill -0 "$PID" 2>/dev/null; do
			i=$((i + 1))
			[ $i -gt 100 ] && fail "server still running after its crash point"
			sleep 0.1
		done
		wait "$PID" 2>/dev/null
		PID=""
	}
	# fake NAME SCRIPT: a fake node in the background, its pid in FPID.
	fake() {
		local tok
		mkdir -p "$WORK/$1"
		tok=$(eval "printf '%s' \"\$TOKEN_$(say "$1" | tr - _)\"")
		NEXTGEN_TOKEN="$tok" "$BIN" fake run --server "$URL" --node "$1" --dir "$WORK/$1" --script "$2" --time-scale $SCALE >>"$WORK/$1/log" 2>&1 &
		FPID=$!
		FAKES="$FAKES $FPID"
	}
	stopfake() {
		kill -CONT "$1" 2>/dev/null
		kill -TERM "$1" 2>/dev/null
		wait "$1" 2>/dev/null
	}
	# waitfor SECS PATTERN ARGS...: the client command every 100 ms until its output matches.
	waitfor() {
		local secs=$1 pat=$2 i=0
		shift 2
		while :; do
			nx any "$@"
			[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
			i=$((i + 1))
			[ $i -ge $((secs * 10)) ] && fail "waited $secs s for /$pat/ from nextgen $*; last: $OUT"
			sleep 0.1
		done
	}
	needre() { say "$OUT" | grep -Eq "$1" || fail "${2:-output} does not match /$1/: $OUT"; }
	vf() { nx 0 view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
	uuid() { say "$1" | grep -o '[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}' | head -1; }
	line() { say "$OUT" | grep "^$1" | head -1; }
	index() { nx 0 status --field generation; local g=$OUT; nx 0 status --field last; say "$g.$OUT"; }
	stop
	start

	step "2.1 a declaration that moves changes nothing"
	nx any get workload web --tenant demo --field id
	if [ "$CODE" != 0 ]; then
		say "(step 1 did not run: applying tenant.ts and demo.ts first)"
		nx 0 apply -f $EX/tenant.ts --tenant root
		nx 0 apply -f $EX/demo.ts --tenant demo
	fi
	n=$(lineof $EX/demo.ts 'workload("web"')
	{
		say "// Two lines added at the top move every declaration down by two."
		say "// Nothing else changes."
		cat $EX/demo.ts
	} >"$WORK/moved.ts"
	nx 0 plan -f "$WORK/moved.ts" --tenant demo
	need "= workload api "
	need "= workload web "
	has "~ " && fail "the moved file plans a change: $OUT"
	nx 0 apply -f "$WORK/moved.ts" --tenant demo
	need "unchanged: nothing to propose"
	nx 0 get workload web --tenant demo --field source
	[ "$OUT" = "$EX/demo.ts:$n" ] || fail "web's source is \"$OUT\", want $EX/demo.ts:$n: the stored line stays the old one (decision 7)"
	say "the moved copy plans no change and applies nothing; the stored position stays $OUT"
	pass

	step "2.2 the layer: prod.ts on demo.ts"
	BEFORE=$(index)
	nx 0 plan -f $EX/prod.ts --tenant demo
	say "$OUT"
	need "= workload api "
	need "~ workload web "
	# The changed fields are the lines indented four spaces under "~ workload web" that name a field.
	ch=$(say "$OUT" | awk '/^~ workload web /{on=1; next} /^[^ ]/{on=0} on && /^    [a-z_]+ \(field [0-9]+\):/{print $1}' | tr '\n' ' ')
	[ "$ch" = "memory env " ] || fail "the layer changes \"$ch\", want \"memory env \""
	need "memory (field 7): 134217728 -> 536870912"
	need 'env (field 9): {"LOG_LEVEL":"info"} -> {"LOG_LEVEL":"warn"}'
	nx 0 apply -f $EX/prod.ts --tenant demo
	need "update workload web "
	has "workload api" && fail "the layer's apply wrote api: $OUT"
	nx 0 get workload web --tenant demo --field source
	[ "$OUT" = "$EX/demo.ts:$n" ] || fail "after the layer web's source is \"$OUT\", want the declaring call $EX/demo.ts:$n"
	nx 0 get workload web --tenant demo --field memory
	[ "$OUT" = 536870912 ] || fail "web's memory is $OUT after the layer"
	# A mistake in a layer is shown at the layer's override, with the declaration under it.
	at=$(last)
	nx 2 plan -f $EX/prod-typo.ts --tenant demo
	need 'error[P0103] web.memroy'
	need "  --> $EX/prod-typo.ts:$(lineof $EX/prod-typo.ts 'override(web'):"
	need "  declared at $EX/demo.ts:$n:"
	nx 2 apply -f $EX/prod-typo.ts --tenant demo
	[ "$(last)" = "$at" ] || fail "a refused layer moved the last index from $at to $(last)"
	say "the layer changed web's memory and env and nothing else; web's source is still $EX/demo.ts:$n; a typo in a layer is shown at the layer's line"
	pass

	step "2.3 demonstration steps 1 to 3: declare, plan, apply"
	if wants 1; then
		say "shown by 1.3 to 1.5: two workloads with a typed reference, the plan, one atomic apply"
		pass
	else
		say "SKIP 2.3: step 1 did not run"
	fi

	step "2.4 demonstration step 4: five ways to break, from broken.ts"
	nx 0 apply -f $EX/tenants.ts --tenant root
	fake fake-a "missing=fail,crash=exit:1,listener=listen:9090,hog=oom:200,orders=needenv:DB_HOST,shop=waitfor:orders"
	PA=$FPID
	nx 0 apply -f $EX/broken.ts --tenant lab
	need committed
	for c in 'missing|^ *error\[R0101\] missing: image does-not-exist:1 cannot be pulled' \
		'crash|^ *error\[R0102\] crash exits on start: code 1 after [0-9.]+ s, before it was ever ready' \
		'listener|^ *error\[R0105\] listener has run [0-9.]+ s \(ready_within 1 s\); port 8080 does not accept connections' \
		'hog|^ *error\[R0106\] hog ran out of memory: killed at its limit of 64 MiB after [0-9.]+ s' \
		'orders|^ *error\[R0102\] orders exits on start: ' \
		'shop|^ *error\[R0107\] shop has run [0-9.]+ s and is not ready; it calls orders, which is not ready'; do
		waitfor 15 "${c#*|}" view workload "${c%%|*}" --tenant lab
		say "$OUT" | grep -E "${c#*|}" | head -1
	done
	nx 0 get workload crash --tenant lab --field source
	[ "$OUT" = "$EX/broken.ts:$(lineof $EX/broken.ts 'workload("crash"')" ] || fail "crash's source is \"$OUT\""
	nx 0 get workload shop --tenant lab --field rev
	shoprev=$OUT
	from=$(last)
	nx 0 plan -f $EX/fixed.ts --tenant lab
	need "~ workload orders "
	need 'env (field 9): {} -> {"DB_HOST":"db.internal"}'
	[ "$(say "$OUT" | grep -c '^~ ')" = 1 ] || fail "fixed.ts changes more than orders: $OUT"
	nx 0 apply -f $EX/fixed.ts --tenant lab
	waitfor 15 '^ready$' view workload orders --tenant lab --field ready
	waitfor 15 '^ready$' view workload shop --tenant lab --field ready
	waitfor 15 'ended.*ready' decisions --from "$from" --tenant lab --workload shop --kind diagnosis
	nx 0 get workload shop --tenant lab --field rev
	[ "$OUT" = "$shoprev" ] || fail "shop's revision changed from $shoprev to $OUT"
	say "after fixed.ts: orders ready; shop's R0107 ended by itself at rev $shoprev"
	stopfake "$PA"
	waitfor 15 '^$' node fake-a --field session
	pass

	step "2.5 demonstration step 5: the state as it was before the layer"
	nx 0 get workload web --tenant demo --at "$BEFORE"
	need "as of index $BEFORE"
	needre '^ +7 memory +134217728$' "web as of $BEFORE"
	needre '^ +calls\[0\] -> api [0-9a-f-]+$' "web as of $BEFORE"
	nx 0 get workload web --tenant demo --at "$BEFORE" --field memory
	[ "$OUT" = 134217728 ] || fail "web's memory as of $BEFORE is $OUT, want 134217728"
	say "web as of $BEFORE: memory 134217728 (128Mi), calls[0] -> api; now 536870912"
	pass

	step "2.6 demonstration step 6: a kind changed incompatibly, from source files"
	nx 0 apply -f $EX/kind-team.ts --tenant demo
	need "insert kind team"
	nx 0 apply -f $EX/kind-ticket.ts --tenant demo
	need "insert kind ticket"
	has "kind team" && fail "kind-ticket.ts wrote team again: $OUT"
	nx 0 types --tenant demo --out "$WORK/types6"
	grep -q -F 'declare function ticket(name: string, fields: TicketFields): Ticket;' "$WORK/types6/kinds.d.ts" || fail "kinds.d.ts has no function ticket"
	tsize() { awk '/^interface TicketFields \{/{on=1} on && /^  size/{print; exit}' "$1"; }
	[ "$(tsize "$WORK/types6/kinds.d.ts")" = "  size: string;" ] || fail "ticket's size is typed \"$(tsize "$WORK/types6/kinds.d.ts")\""
	nx 0 apply -f $EX/tickets.ts --tenant demo
	need "insert ticket rewrite-billing"
	nx 0 plan -f $EX/kind-ticket-v2.ts --tenant demo
	say "$OUT"
	need "migration of kind ticket: revision 1 -> 2, tables of its own"
	need "    ~ size (field 1): converted from string to int, fallback 0"
	needre '^    ticket login-page [0-9a-f-]+ \(writer owner\): size: "3" -> 3$' "the plan"
	needre '^    ticket refunds [0-9a-f-]+ \(writer owner\): size: "5" -> 5$' "the plan"
	needre '^    ticket rewrite-billing [0-9a-f-]+ \(writer owner\): size: "XL" -> 0$' "the plan"
	need "  3 objects rewritten"
	nx 0 apply -f $EX/kind-ticket-v2.ts --tenant demo
	need "3 objects rewritten into the kind's new revision"
	nx 0 types --tenant demo --out "$WORK/types6"
	[ "$(tsize "$WORK/types6/kinds.d.ts")" = "  size: number;" ] || fail "after the migration ticket's size is typed \"$(tsize "$WORK/types6/kinds.d.ts")\""
	at=$(last)
	nx 2 plan -f $EX/tickets.ts --tenant demo
	t=$(lineof $EX/tickets.ts '"rewrite-billing"')
	need 'error[P0102] rewrite-billing.size: the field "size" must be an integer, got "XL"'
	need "  --> $EX/tickets.ts:$t:"
	# route.host is read by the release: changing it is refused, naming its reader. The file is
	# written from the route kind the server holds, so it follows any change to the seed.
	{
		printf 'kind("route", {\n'
		for f in class converges; do
			nx 0 get kind route --tenant root --field $f
			printf '  %s: "%s",\n' $f "$OUT"
		done
		for f in copies diagnoses; do
			nx 0 get kind route --tenant root --field $f
			printf '  %s: %s,\n' $f "$OUT"
		done
		nx 0 get kind route --tenant root --field fields
		printf '  fields: %s,\n' "$(say "$OUT" | sed 's/"name":"host","required":true,"type":{"base":"string","max_len":253}/"name":"host","required":true,"type":{"base":"int"}/')"
		printf '  migration: [{ step: "convert", field: "host", fallback: 0 }],\n});\n'
	} >"$WORK/route-host-int.ts"
	grep -q '"name":"host","required":true,"type":{"base":"int"}' "$WORK/route-host-int.ts" || fail "the route kind's host field did not read as expected: $(cat "$WORK/route-host-int.ts")"
	nx 2 apply -f "$WORK/route-host-int.ts" --tenant root
	need "error[P0501] route.host (field 1): read by this release (plan's route checks; the node's gateways)"
	need "  --> $WORK/route-host-int.ts:1:"
	[ "$(last)" = "$at" ] || fail "a refused file moved the last index from $at to $(last)"
	if [ -n "${TSC:-}" ]; then
		C=$WORK/tsc6
		mkdir -p "$C"
		cp -R $EX/. "$C/"
		cp "$WORK/types6/kinds.d.ts" "$WORK/types6/tsconfig.json" "$C/"
		printf '{"extends":"./tsconfig.json","include":["kinds.d.ts","tickets.ts"]}\n' >"$C/t.json"
		OUT=$(cd "$C" && "$TSC" -p t.json 2>&1) && fail "tickets.ts type-checks against the migrated kind"
		need "tickets.ts($t,"
		say "the type checker refuses tickets.ts at line $t too"
	else
		say "SKIP the type check of tickets.ts: no type checker (set TSC)"
	fi
	pass

	step "2.7 demonstration step 7: approve, lose the reply, lose the controller, replace, reconnect"
	fake fake-e web=late:3s
	E=$FPID
	nx 0 approve -f $EX/web7.ts --tenant replay
	A1=$(uuid "$(line 'approval ')")
	[ -n "$A1" ] || fail "approve printed no approval: $OUT"
	nx 0 test crash reply-before
	R=$("$BIN" id)
	# The approval is applied by its identity, without the file.
	nx 4 apply --approval "$A1" --request-id "$R" --tenant replay
	dead
	start
	waitfor 15 '^1$' view workload web --tenant replay --field instance.generation
	[ "$(vf replay web instance.node)" = fake-e ] || fail "web/0 is not on fake-e"
	nx 0 get workload web --tenant replay --field id
	W1=$OUT
	nx 0 get workload web --tenant replay --field source
	[ "$OUT" = "$EX/web7.ts:$(lineof $EX/web7.ts 'workload("web"')" ] || fail "the approved web's source is \"$OUT\""
	kill9
	kill -STOP "$E"
	start
	nx 0 apply --approval "$A1" --request-id "$R" --tenant replay
	need replayed "the retry"
	C1=$(uuid "$(line 'changeset ')")
	nx 0 delete workload web --tenant replay
	C2=$(uuid "$(line 'changeset ')")
	nx 0 apply -f $EX/web7b.ts --tenant replay
	need "insert workload web"
	C3=$(uuid "$(line 'changeset ')")
	nx 0 get workload web --tenant replay --field id
	W2=$OUT
	[ "$W1" != "$W2" ] || fail "the new web has the old identity"
	cont=$(last)
	kill -CONT "$E"
	waitfor 20 '^converged$' view workload web --tenant replay --field outcome.state
	[ "$(vf replay web instance.node)" = fake-e ] || fail "the new web is not on fake-e"
	nx 0 explain --changeset "$C1"
	say "$OUT"
	needre "^ *workload web $W1: retired" "explain"
	need "the name is now $W2" "explain"
	needre '^ *applied: rev 1\.1' "explain"
	needre "^ *outcome: superseded by $C2" "explain"
	needre '^ *decision.*controller:instances.*generation 1.*fake-e' "explain"
	needre '^ *ran: generation 1 on fake-e: late report .*counted for nothing \(E0105' "explain"
	needre '^ *missing: reports from before this control plane started at [0-9:.]+ \(index [0-9.]+\) are not kept: generation 1 on fake-e$' "explain"
	# The rest of stage2.sh step 7's checks, on the same lines.
	[ "$(say "$OUT" | grep -c 'not kept')" = 1 ] || fail "explain says more than once what a restart lost"
	say "$OUT" | grep '^ *outcome:' | grep -q converged && fail "W1's outcome converged"
	nx 0 decisions --from "$cont" --target "$W1"
	say "$OUT" | grep -v 'controller:instances .*\[update instance [^ ]* stopped' |
		grep -v 'controller:retirement .*\[tombstone workload web retired\]' |
		grep -v 'controller:outcomes .*\[update outcome [^ ]* converged\]' | grep -q . &&
		fail "decisions for W1 after the reconnect: $OUT"
	[ "$(say "$OUT" | grep -c 'controller:instances')" -le 1 ] || fail "more than one instance decision for W1 after the reconnect: $OUT"
	kill -STOP "$E"
	kill9
	start
	nx 0 explain --changeset "$C3"
	needre '^ *outcome: converged at .*: generation 1 on fake-e, session [0-9.]+, report [0-9]+' "explain after a restart"
	needre "^ *ran: generation 1 on fake-e: ready for [0-9]+ ms \\(session [0-9.]+, report [0-9]+\\), as the outcome's decision records it" "explain after a restart"
	needre '^ *missing: reports from before this control plane started .* are not kept: generation 1 on fake-e$' "explain after a restart"
	say "$OUT" | grep -q 'no counted report' && fail "explain calls W2's converging report missing: $OUT"
	stopfake "$E"
	pass

	step "2.8 the type checker on the demonstration's files"
	if [ -z "${TSC:-}" ]; then
		say "SKIP 2.8: no type checker (set TSC)"
	else
		C=$WORK/tsc8
		mkdir -p "$C"
		cp -R $EX/. "$C/"
		# tickets.ts is left out: 2.6 checks it against the migrated kind.
		nx 0 types --tenant demo --out "$WORK/types8"
		cp "$WORK/types8/kinds.d.ts" "$WORK/types8/tsconfig.json" "$C/"
		printf '{"extends":"./tsconfig.json","include":["kinds.d.ts","tenants.ts","broken.ts","fixed.ts","web7.ts","web7b.ts","kind-team.ts","kind-ticket.ts","kind-ticket-v2.ts"]}\n' >"$C/ok.json"
		OUT=$(cd "$C" && "$TSC" -p ok.json 2>&1) || fail "the demonstration's files do not type-check: $OUT"
		printf '{"extends":"./tsconfig.json","include":["kinds.d.ts","prod-typo.ts"]}\n' >"$C/typo.json"
		OUT=$(cd "$C" && "$TSC" -p typo.json 2>&1)
		need "prod-typo.ts($(lineof $EX/prod-typo.ts 'override(web'),"
		need "TS2561"
		need "'memroy'"
		say "$(say "$OUT" | head -1)"
		pass
	fi
fi

if wants 3; then
	# Step 3: a diagnosis prints the source position kept on the revision it is about, and
	# the text of that line when that line of a .ts file here declares the object
	# (plans/stage5.md, slice 3). It runs in a tenant of its own, pos, with a fake node of its own, fake-p, that
	# makes each workload its script names exit on start; any other name runs as it should.
	if ! wants 2; then
		# Step 2's helpers that step 3 uses, when step 2 did not run to define them.
		SCALE=10
		ADDR=$(cat "$D/nextgen.addr")
		URL="http://$ADDR"
		start() {
			local i=0
			rm -f "$D/nextgen.addr"
			NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --listen "$ADDR" \
				--time-scale $SCALE --progress-deadline 8s >>"$D.out" 2>>"$D.err" &
			PID=$!
			while [ ! -f "$D/nextgen.addr" ]; do
				kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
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
		fake() {
			local tok
			mkdir -p "$WORK/$1"
			tok=$(eval "printf '%s' \"\$TOKEN_$(say "$1" | tr - _)\"")
			NEXTGEN_TOKEN="$tok" "$BIN" fake run --server "$URL" --node "$1" --dir "$WORK/$1" --script "$2" --time-scale $SCALE >>"$WORK/$1/log" 2>&1 &
			FPID=$!
			FAKES="$FAKES $FPID"
		}
		stopfake() {
			kill -CONT "$1" 2>/dev/null
			kill -TERM "$1" 2>/dev/null
			wait "$1" 2>/dev/null
		}
		waitfor() {
			local secs=$1 pat=$2 i=0
			shift 2
			while :; do
				nx any "$@"
				[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
				i=$((i + 1))
				[ $i -ge $((secs * 10)) ] && fail "waited $secs s for /$pat/ from nextgen $*; last: $OUT"
				sleep 0.1
			done
		}
		vf() { nx 0 view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
		uuid() { say "$1" | grep -o '[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}' | head -1; }
		line() { say "$OUT" | grep "^$1" | head -1; }
	fi
	TOKEN_fake_p=$("$BIN" token add --file "$TOK" --node fake-p | tail -1)
	[ -n "$TOKEN_fake_p" ] || fail "token add --node fake-p printed no token"
	stop # the server reads its tokens when it starts
	start
	ABIN=$BIN
	case $ABIN in /*) ;; *) ABIN=$ROOT/$ABIN ;; esac
	# nxin DIR WANT ARGS...: nx, run in DIR. It must end within 10 s: a pipe it opened to read
	# would hold it.
	nxin() {
		local dir=$1 want=$2 p i=0
		shift 2
		(cd "$dir" && NEXTGEN_TOKEN=$TOKEN exec "$ABIN" "$@" --dir "$D") >"$WORK/nxin.out" 2>&1 </dev/null &
		p=$!
		while kill -0 "$p" 2>/dev/null; do
			i=$((i + 1))
			if [ $i -gt 100 ]; then
				kill -9 "$p" 2>/dev/null
				wait "$p" 2>/dev/null
				fail "nextgen $* in $dir still ran after 10 s: it waited on a file"
			fi
			sleep 0.1
		done
		wait "$p"
		CODE=$?
		OUT=$(cat "$WORK/nxin.out")
		[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* in $dir exited $CODE, want $want: $OUT"
	}
	# under: the line printed right under the diagnosis's first line.
	under() { say "$OUT" | grep -A1 -E '^ *error\[R0102\]' | sed -n 2p; }
	# wt NAME: a TypeScript file that declares one workload, by the call on line 2.
	wt() {
		printf '// One workload, declared on the next line.\nworkload("%s", { image: "docker.io/library/busybox:1.37", command: ["sleep", "3600"], ready_within: "1s", ports: [{ port: 8080 }] });\n' "$1"
	}
	printf '{"changes": [{"op": "put", "kind": "tenant", "name": "pos", "fields": {"description": "where stage5.sh step 3 points diagnoses at lines"}}]}\n' >"$WORK/pos.json"

	step "3.1 a diagnosis prints the line that declared the workload"
	nx 0 apply -f "$WORK/pos.json" --tenant root
	fake fake-p "crash=exit:1,far=exit:1,abs=exit:1,link=exit:1,pipe=exit:1,esc=exit:1"
	PP=$FPID
	nx 0 apply -f $EX/broken.ts --tenant pos
	C1=$(uuid "$(line 'changeset ')")
	[ -n "$C1" ] || fail "the apply of broken.ts printed no changeset: $OUT"
	N=$(lineof $EX/broken.ts 'workload("crash"')
	TEXT=$(sed -n "${N}p" $EX/broken.ts)
	waitfor 30 '^ *error\[R0102\] crash exits on start' view workload crash --tenant pos
	say "$OUT"
	[ "$(under)" = "    --> $EX/broken.ts:$N   $TEXT" ] || fail "under R0102 is \"$(under)\", want \"    --> $EX/broken.ts:$N   $TEXT\""
	[ "$(vf pos crash diagnosis.declared)" = "$EX/broken.ts:$N" ] || fail "diagnosis.declared is \"$OUT\", want $EX/broken.ts:$N"
	pass

	step "3.2 from another directory: the position, from the store, with no text"
	mkdir -p "$WORK/elsewhere"
	nxin "$WORK/elsewhere" 0 view workload crash --tenant pos
	[ "$(under)" = "    --> $EX/broken.ts:$N" ] || fail "under R0102, run elsewhere, is \"$(under)\""
	say "$(under)"
	pass

	step "3.3 a file whose line no longer declares the workload: no text"
	mkdir -p "$WORK/moved/$EX"
	# A line put in above the call: line $N now names crash in quotes but declares nothing.
	{
		sed -n "1,$((N - 1))p" $EX/broken.ts
		say 'const note = { name: "crash" }; // names "crash", declares nothing'
		sed -n "$N,\$p" $EX/broken.ts
	} >"$WORK/moved/$EX/broken.ts"
	nxin "$WORK/moved" 0 view workload crash --tenant pos
	[ "$(under)" = "    --> $EX/broken.ts:$N" ] || fail "with a line put in above the call, under R0102 is \"$(under)\""
	say "$(under)"
	cp $EX/broken.ts "$WORK/moved/$EX/broken.ts"
	nxin "$WORK/moved" 0 view workload crash --tenant pos
	[ "$(under)" = "    --> $EX/broken.ts:$N   $TEXT" ] || fail "with the file as applied, in the same folder, under R0102 is \"$(under)\""
	say "the same folder with the file as applied shows the text: the line, not the folder, left it out"
	pass

	step "3.4 a layer changes crash: the position is still the call that declared it"
	nx 0 get workload crash --tenant pos --field rev
	R1=$OUT
	nx 0 apply -f $EX/crash-layer.ts --tenant pos
	need "update workload crash"
	nx 0 get workload crash --tenant pos --field rev
	R2=$OUT
	[ "$R2" != "$R1" ] || fail "the layer did not change crash's revision ($R1)"
	nx 0 get workload crash --tenant pos --field source
	[ "$OUT" = "$EX/broken.ts:$N" ] || fail "after the layer crash's source is \"$OUT\", want $EX/broken.ts:$N"
	waitfor 30 "^$R2\$" view workload crash --tenant pos --field diagnosis.target_rev
	nx 0 view workload crash --tenant pos
	need "error[R0102] crash exits on start"
	[ "$(under)" = "    --> $EX/broken.ts:$N   $TEXT" ] || fail "after the layer, under R0102 is \"$(under)\""
	has crash-layer.ts && fail "the view names the layer: $OUT"
	say "rev $R2, written by crash-layer.ts: its diagnosis points at $EX/broken.ts:$N, the declaring call"
	pass

	step "3.5 explain prints the same line under each diagnosis"
	nx 0 explain workload crash --tenant pos
	say "$OUT"
	nd=$(say "$OUT" | grep -c '^ *diagnosis: ')
	np=$(say "$OUT" | grep -A1 '^ *diagnosis: ' | grep -cxF "      --> $EX/broken.ts:$N   $TEXT")
	[ "$nd" -ge 2 ] || fail "explain shows $nd diagnoses for crash, want 2 or more (one for each revision)"
	[ "$np" = "$nd" ] || fail "explain shows $nd diagnoses and $np lines naming $EX/broken.ts:$N under them"
	nx 0 explain workload crash --tenant pos --json
	need '"declared": ['
	need "\"$EX/broken.ts:$N\""
	pass

	step "3.6 a workload applied from JSON: its file and line, with no text"
	J=$(lineof $EX/crash.json '"name": "crash"')
	nx 0 apply -f $EX/crash.json --tenant pos
	need "update workload crash"
	nx 0 get workload crash --tenant pos --field rev
	R3=$OUT
	waitfor 30 "^$R3\$" view workload crash --tenant pos --field diagnosis.target_rev
	nx 0 view workload crash --tenant pos
	[ "$(under)" = "    --> $EX/crash.json:$J" ] || fail "after crash.json, under R0102 is \"$(under)\": a JSON file's line is not shown"
	say "$(under)"
	# A diagnosis about an earlier revision reads that revision's position from the history.
	nx 0 explain --changeset "$C1"
	has "crash.json" && fail "explain of broken.ts's changeset shows the current row's position: $OUT"
	[ "$(say "$OUT" | grep -A1 '^ *diagnosis: error\[R0102\] crash' | grep -cxF "      --> $EX/broken.ts:$N   $TEXT")" -ge 1 ] ||
		fail "explain of broken.ts's changeset does not point at $EX/broken.ts:$N: $OUT"
	nx 0 explain workload crash --tenant pos
	[ "$(say "$OUT" | grep -A1 '^ *diagnosis: ' | grep -cxF "      --> $EX/crash.json:$J")" = 1 ] ||
		fail "explain of crash does not show crash.json once: $OUT"
	say "rev $R3 points at $EX/crash.json:$J; the diagnosis about rev $R1, read from the history, still at $EX/broken.ts:$N"
	pass

	step "3.7 a stored path the tool does not read: outside the folder, absolute, through a link, or a pipe"
	mkdir -p "$WORK/far/a/b" "$WORK/abs" "$WORK/in" "$WORK/outside" "$WORK/pipe"
	wt far >"$WORK/far/far.ts"
	nxin "$WORK/far/a/b" 0 apply -f ../../far.ts --tenant pos
	wt abs >"$WORK/abs/abs.ts"
	nxin "$WORK/abs" 0 apply -f "$WORK/abs/abs.ts" --tenant pos
	# The tool stores a source file's path with its links resolved, so link.ts is applied as a
	# file and then moved outside, with a link left in its place.
	wt link >"$WORK/in/link.ts"
	nxin "$WORK/in" 0 apply -f link.ts --tenant pos
	mv "$WORK/in/link.ts" "$WORK/outside/link.ts"
	ln -s "$WORK/outside/link.ts" "$WORK/in/link.ts"
	wt pipe >"$WORK/pipe/pipe.ts"
	nxin "$WORK/pipe" 0 apply -f pipe.ts --tenant pos
	cases="far|$WORK/far/a/b|../../far.ts abs|$WORK/abs|$WORK/abs/abs.ts link|$WORK/in|link.ts pipe|$WORK/pipe|pipe.ts"
	for c in $cases; do
		nm=${c%%|*}
		waitfor 30 "^ *error\\[R0102\\] $nm exits on start" view workload "$nm" --tenant pos
	done
	# Each file is there as it was applied, and declares its workload on line 2. Only pipe.ts,
	# inside the folder the command runs in, is read.
	for c in $cases; do
		nm=${c%%|*}
		rest=${c#*|}
		dir=${rest%%|*}
		p=${rest#*|}
		nxin "$dir" 0 view workload "$nm" --tenant pos
		if [ "$nm" = pipe ]; then
			case "$(under)" in "    --> $p:2   workload(\"pipe\", "*) ;; *) fail "pipe.ts, inside its folder, is not read: \"$(under)\"" ;; esac
		else
			[ "$(under)" = "    --> $p:2" ] || fail "the stored path $p is read: \"$(under)\""
		fi
		say "$nm: $(under)"
	done
	# Then each file is made a pipe with no writer. Opening one to read without O_NONBLOCK
	# would wait for a writer that never comes, and nxin fails after 10 s. The check that the
	# path is a regular file refuses a pipe before the open, so this fails when that check is
	# gone; O_NONBLOCK is for a pipe swapped in between the check and the open, which no
	# sub-step can time.
	for f in "$WORK/far/far.ts" "$WORK/abs/abs.ts" "$WORK/outside/link.ts" "$WORK/pipe/pipe.ts"; do
		rm -f "$f"
		mkfifo "$f" || fail "mkfifo $f"
	done
	for c in $cases; do
		nm=${c%%|*}
		rest=${c#*|}
		dir=${rest%%|*}
		p=${rest#*|}
		nxin "$dir" 0 view workload "$nm" --tenant pos
		[ "$(under)" = "    --> $p:2" ] || fail "with a pipe at $p, under R0102 is \"$(under)\""
	done
	say "each path made a pipe: the position alone, at once"
	pass

	step "3.8 a stored path is printed escaped"
	mkdir -p "$WORK/esc"
	E=$(printf 'esc\033[2J\nforged.ts')
	wt esc >"$WORK/esc/$E"
	nxin "$WORK/esc" 0 apply -f "$E" --tenant pos
	waitfor 30 '^ *error\[R0102\] esc exits on start' view workload esc --tenant pos
	nxin "$WORK/esc" 0 view workload esc --tenant pos
	case $OUT in *$'\033'*) fail "the view printed an escape character: $(say "$OUT" | od -c | head -5)" ;; esac
	case "$(under)" in "    --> esc\\x1b[2J\\x0aforged.ts:2   workload(\"esc\", "*) ;; *) fail "under R0102 is \"$(under)\"" ;; esac
	say "$OUT" | grep -q '^forged' && fail "a line break in the stored path started a line: $OUT"
	say "$(under | cut -c1-72)"
	nxin "$WORK/esc" 0 view workload esc --tenant pos --field diagnosis.declared
	[ "$OUT" = 'esc\x1b[2J\x0aforged.ts:2' ] || fail "diagnosis.declared is \"$OUT\""
	stopfake "$PP"
	pass
fi

# demotenant: tenant demo, for steps run alone.
demotenant() {
	nx any get tenant demo --tenant root --field id
	[ "$CODE" = 0 ] || nx 0 apply -f $EX/tenant.ts --tenant root
}
# evals TOOLPID: the evaluating processes the tool started, one pid a line.
evals() { ps -axo pid=,ppid=,command= | awk -v p="$1" '$2 == p && / evaluate --child$/ { print $1 }'; }
# leftovers: evaluating processes of this script's binary.
leftovers() {
	local r
	r=$(cd "$(dirname "$BIN")" && pwd -P)/$(basename "$BIN")
	ps -axo pid=,command= | grep -F -e "$BIN evaluate --child" -e "$r evaluate --child" | grep -v grep
}
# stopped FILE CODE MAXSECS ARGS...: apply FILE with ARGS; it exits 2 within MAXSECS with one
# refusal, CODE, naming the stage, the limit, the measured value and what enforced it, and
# nothing is written: the store's last index and the tenant's workloads are as they were. It
# runs against a server with no node, where nothing else writes: step 4's own, or 4L's.
stopped() {
	local f=$1 code=$2 max=$3 t0 t1 at li n res
	shift 3
	nx 0 list workload --tenant demo
	at=$OUT
	li=$(last)
	t0=$(date +%s)
	nx 2 apply -f "$f" --tenant demo "$@"
	t1=$(date +%s)
	res=$OUT
	[ "$(last)" = "$li" ] || fail "$f moved the store's last index from $li to $(last)"
	nx 0 list workload --tenant demo
	[ "$OUT" = "$at" ] || fail "$f changed the tenant's workloads: before $at; after $OUT"
	OUT=$res
	need "error[$code" "$f"
	n=$(say "$OUT" | grep -c '^error\[')
	[ "$n" = 1 ] || fail "$f: $n refusals, want one: $OUT"
	case $code in T0201 | T0202 | T0203 | T0204 | T0205 | T0206)
		need "  stage " "$f"
		need "enforced by " "$f"
		[ $code = T0206 ] || { need "limit of " "$f"; need "measured " "$f"; }
		;;
	esac
	[ $((t1 - t0)) -le "$max" ] || fail "$f was stopped after $((t1 - t0)) s, want at most $max"
	say "$OUT" | grep -v '^  help:' | sed 's/^/  | /'
	say "  | (in $((t1 - t0)) s, by the clock's whole seconds)"
}
# The small limits each stop in about a second: the run 0.5 s and 64 MiB of heap growth,
# the evaluating process 2.5 s and 128 MiB.
SMALL="--eval-time 500ms --eval-memory 64Mi"
H=$EX/hostile

# server4 DIR: start a server on a fresh store at DIR, with the same tokens, and wait for it.
# Its pid is in P4.
server4() {
	mkdir -p "$1"
	"$BIN" server --dir "$1" --tokens "$TOK" --secret-key "$1.secrets.key" >"$1.out" 2>"$1.err" &
	P4=$!
	FAKES="$FAKES $P4"
	local i=0
	while [ ! -f "$1/nextgen.addr" ]; do
		kill -0 "$P4" 2>/dev/null || fail "step 4's server exited while starting: $(tail -3 "$1.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "step 4's server not ready within 30 s"
		sleep 0.1
	done
}

if wants 4; then
	# Step 4 runs against a server of its own, on a fresh store with no node: the fake nodes
	# of steps 2 and 3 write to the main store by themselves, and here nothing else writes, so
	# the store's last index shows that a stopped evaluation wrote nothing.
	DMAIN=$D
	D=$WORK/step4
	server4 "$D"
	demotenant
	li=$(last)
	sleep 2
	[ "$(last)" = "$li" ] || fail "step 4's store moved from $li to $(last) with nothing applied: something else writes to it"
	step "4.1 an endless loop"
	stopped $H/endless-loop.ts T0201 3 $SMALL
	need "  --> $H/endless-loop.ts:5:"
	need "time limit of 0.5 s"
	need "enforced by the engine"
	pass

	step "4.2 unbounded recursion"
	stopped $H/recursion.ts T0203 3 $SMALL
	need "  --> $H/recursion.ts:3:"
	pass

	step "4.3 an array that doubles for ever, and a file that keeps half the limit"
	stopped $H/doubling-array.ts T0202 3 $SMALL
	need "memory limit of 64 MiB"
	need "enforced by the engine, on the child's heap watchdog"
	need "not resident memory"
	# half-kept.ts keeps about half the default run limit of 256 MiB and makes garbage beside
	# it: garbage not yet collected counts toward the limit, but not enough to stop it.
	nx 0 plan -f $H/half-kept.ts --tenant demo
	need "+ workload half (new)"
	say "  | half-kept.ts, at the default limits: planned"
	pass

	step "4.4 2 GiB inside one built-in call"
	stopped $H/one-call.ts T0202 3 $SMALL
	case $OUT in
	*"enforced by the child's watchdog (approximate: no cgroup on this machine)"* | *"enforced by the cgroup"*) ;;
	*) fail "want the child's watchdog or the cgroup: $OUT" ;;
	esac
	pass

	step "4.5 a regular expression the engine cannot interrupt"
	stopped $H/regex.ts T0201 3 $SMALL
	case $OUT in
	*"enforced by the tool's deadline"* | *"enforced by the cgroup's kill at the deadline"*) ;;
	*) fail "want the tool's deadline or the cgroup's kill: $OUT" ;;
	esac
	pass

	step "4.6 ten million objects are stopped at the 1,001st, as the file declares it"
	# 4.7 shows where the count stops; this shows when: at the declaring call, inside a loop
	# that would run for ten million, before the run's time or memory limit is reached.
	stopped $H/ten-million.ts T0204 3 $SMALL
	need "measured 1,001 objects"
	need "enforced by the child, as the file declares"
	need "  --> $H/ten-million.ts:4:"
	pass

	step "4.7 1,001 objects"
	stopped $H/one-more.ts T0204 3 $SMALL
	need "the objects it declared went past the limit of 1,000 objects"
	need "measured 1,001 objects"
	need "  --> $H/one-more.ts:3:"
	pass

	step "4.8 a 2 MiB import, and a link out of the folder"
	HW=$WORK/hostile
	mkdir -p "$HW" "$WORK/outside"
	cp $H/big-import.ts $H/link-out.ts "$HW/"
	# 2,100 strings of 1,000 bytes: about 2 MiB of JSON.
	{
		printf '['
		i=0
		x=$(printf '%01000d' 0)
		while [ $i -lt 2100 ]; do
			[ $i -gt 0 ] && printf ','
			printf '"%s"' "$x"
			i=$((i + 1))
		done
		printf ']\n'
	} >"$HW/big.json"
	printf 'export const image = "docker.io/library/busybox:1.37";\n' >"$WORK/outside/image.ts"
	ln -s "$WORK/outside" "$HW/outside"
	stopped "$HW/big-import.ts" T0205 3
	need "the size of big.json went past the limit of 1 MiB a file"
	need "stage read"
	stopped "$HW/link-out.ts" T0102 3
	need "it is a link to a file outside the entry file's folder"
	pass

	step "4.9 nothing left, and demo.ts still plans"
	l=$(leftovers)
	[ -z "$l" ] || fail "evaluating processes are left: $l"
	nx 0 plan -f $EX/demo.ts --tenant demo
	need "plan for root/demo"
	has "error[" && fail "the plan has an error: $OUT"
	pass

	step "4.10 an evaluating process that crashes"
	stopped $H/crash.ts T0206 3 --eval-time 500ms
	need "the evaluating process ended without a result: it exited with status 2"
	need "its error stream says: fatal error: stack overflow"
	pass

	step "4.11 a signal to the tool ends the evaluating process"
	# The regular expression holds the engine inside one built-in call, so the child cannot
	# stop by itself before its deadline. SIGINT and SIGTERM to the tool end it at once.
	# SIGKILL gives the tool no chance: the child sees its standard input close and exits.
	for sig in INT TERM KILL; do
		NEXTGEN_TOKEN=$TOKEN "$BIN" plan -f $H/regex.ts --tenant demo --dir "$D" >"$WORK/sig.out" 2>&1 </dev/null &
		tp=$!
		i=0
		c=""
		while [ -z "$c" ]; do
			c=$(evals $tp)
			i=$((i + 1))
			[ $i -gt 50 ] && fail "no evaluating process under the tool after 5 s"
			sleep 0.1
		done
		sleep 0.3
		kill -$sig $tp
		wait $tp 2>/dev/null
		code=$?
		i=0
		while kill -0 "$c" 2>/dev/null; do
			i=$((i + 1))
			[ $i -gt 20 ] && fail "SIG$sig: the evaluating process $c was still there 2 s after the tool ended"
			sleep 0.1
		done
		case $sig in
		INT) [ $code = 130 ] && grep -q "stopped by SIGINT while the source file ran; nothing was sent" "$WORK/sig.out" ;;
		TERM) [ $code = 143 ] && grep -q "stopped by SIGTERM while the source file ran; nothing was sent" "$WORK/sig.out" ;;
		KILL) [ $code = 137 ] ;;
		esac || fail "SIG$sig: the tool exited $code: $(cat "$WORK/sig.out")"
		say "SIG$sig: the tool exited $code; its evaluating process was gone within $((i / 10)).$((i % 10)) s"
	done
	[ -f /sys/fs/cgroup/cgroup.controllers ] && [ "$(id -u)" = 0 ] || say "  | no cgroup on this machine: 4L.4 shows a signal to the tool removes the child's cgroup"
	pass

	step "4.12 what the evaluating process is told"
	# NEXTGEN_EVAL_TRACE names a file the tool writes, before it starts the child, with the
	# child's arguments, environment, extra descriptors, cgroup and request. 4L.3 reads the
	# same from /proc on Linux.
	OUT=$(NEXTGEN_EVAL_TRACE=$WORK/trace.json NEXTGEN_TOKEN=$TOKEN "$BIN" plan -f $EX/demo.ts --tenant demo --dir "$D" 2>&1)
	need "plan for root/demo"
	OUT=$(cat "$WORK/trace.json")
	need '"args": ['
	need '"evaluate",'
	need '"--child"'
	need '"env": [],'
	need '"extra_files": 0,'
	grep -q -F -e "$TOKEN" "$WORK/trace.json" && fail "the trace holds the token"
	keys=$(sed -n 's/^    "\([a-z_]*\)": .*/\1/p' "$WORK/trace.json" | tr '\n' ' ')
	[ "$keys" = "entry folder kinds limits " ] || fail "the request's fields are \"$keys\", want entry folder kinds limits"
	sed -n '/"request"/,/"kinds"/p' "$WORK/trace.json" | sed 's/^/  | /'
	# While a child runs: on a Mac, ps -E shows its environment after its arguments, and lsof
	# its descriptors. The tool is started holding a file on descriptor 9, as a shell's
	# `exec 9<FILE` leaves one; the child must not hold it. 4L.3 does the same on Linux.
	if [ "$(uname -s)" = Darwin ]; then
		: >"$WORK/inherited-descriptor"
		NEXTGEN_TOKEN=$TOKEN "$BIN" plan -f $H/endless-loop.ts --tenant demo --dir "$D" >/dev/null 2>&1 </dev/null 9<"$WORK/inherited-descriptor" &
		tp=$!
		c=""
		i=0
		while [ -z "$c" ] && [ $i -lt 50 ]; do
			c=$(evals $tp)
			i=$((i + 1))
			sleep 0.1
		done
		[ -n "$c" ] || fail "no evaluating process under the tool"
		e=$(ps -wwE -o command= -p "$c")
		tfd=$(lsof -n -P -a -p "$tp" -d 9 2>/dev/null | awk 'NR > 1 { print $4, $NF }')
		cfd=$(lsof -n -P -a -p "$c" -d 0-1023 2>/dev/null | awk 'NR > 1 { print $4, $5, $NF }')
		wait $tp 2>/dev/null
		case $e in *NEXTGEN_TOKEN* | *"$TOKEN"* | *HOME=* | *PATH=*) fail "the child's environment is not empty: $e" ;; esac
		case $tfd in *inherited-descriptor) ;; *) fail "the tool was not holding the file on descriptor 9: \"$tfd\"" ;; esac
		case $cfd in *inherited-descriptor*) fail "the child holds the descriptor the tool was started with: $cfd" ;; esac
		say "$cfd" | grep -q -v -E '^[012][rwu]? PIPE |^[0-9]+u KQUEUE ' && fail "the child holds a descriptor beyond its pipes and the runtime's own: $cfd"
		say "  | ps -E of the child: $e"
		say "  | the tool holds descriptor $tfd; the child holds: $(say "$cfd" | tr '\n' ';')"
	fi
	pass

	step "4.13 the two flags lower a limit and never raise one"
	for a in "--eval-time 0" "--eval-time -1s" "--eval-time 3s" "--eval-memory 0" "--eval-memory -1Mi" "--eval-memory 1Gi"; do
		# shellcheck disable=SC2086
		nx 1 plan -f $EX/demo.ts --tenant demo $a
		need "a limit can be lowered, not raised" "$a"
		say "  | $OUT"
	done
	for cmd in plan "apply" "approve" evaluate; do
		nx 1 $cmd -f $EX/demo.ts --tenant demo --eval-time 3s
		need "a limit can be lowered, not raised" "$cmd"
	done
	nx 0 plan -f $EX/demo.ts --tenant demo --eval-time 2s --eval-memory 256Mi
	pass

	step "4.14 the server still holds its own limit"
	# The tool now stops 1,001 objects first (4.7). The server's own limit is unchanged.
	{
		printf '{"changes": ['
		i=0
		while [ $i -lt 1001 ]; do
			[ $i -gt 0 ] && printf ','
			printf '{"op":"put","kind":"workload","name":"w%d","fields":{"image":"docker.io/library/busybox:1.37"}}' $i
			i=$((i + 1))
		done
		printf ']}\n'
	} >"$WORK/1001.json"
	nx 2 plan -f "$WORK/1001.json" --tenant demo
	need "error[P0602]"
	pass
	kill -TERM "$P4"
	wait "$P4" 2>/dev/null
	D=$DMAIN
fi

# 4L: Linux as root with cgroup v2, where the kernel holds the evaluating process's limits.
# Elsewhere the step builds for the machine STAGE4_VM names and runs inside it, as stage4.sh
# does, or prints SKIP 4L with the reason.
cg4l() { [ "$(uname -s)" = Linux ] && [ "$(id -u)" = 0 ] && [ -f /sys/fs/cgroup/cgroup.controllers ]; }
if wants 4L && ! cg4l; then
	step "4L"
	if [ "${STAGE5_INSIDE:-0}" = 1 ]; then
		fail "inside the machine, but not Linux as root with cgroup v2"
	fi
	skip4l() { say "SKIP 4L: $*"; }
	VM=${STAGE4_VM:-}
	if [ -z "$VM" ]; then
		skip4l "this is not Linux as root with cgroup v2, and STAGE4_VM is not set (export it from experiments/local.env)"
	elif ! command -v orb >/dev/null 2>&1; then
		skip4l "this is not Linux as root with cgroup v2, and there is no orb"
	elif ! pgrep -x OrbStack >/dev/null 2>&1; then
		# orb starts OrbStack when it is not running; this script does not.
		skip4l "OrbStack is not running; this script does not start it"
	else
		case $VM in nextgen-*) ;; *) fail "STAGE4_VM must start with nextgen-" ;; esac
		st=$(orb list 2>/dev/null | awk -v m="$VM" '$1 == m { print $2 }')
		if [ "$st" != running ]; then
			skip4l "the machine STAGE4_VM names is ${st:-not there}; this script does not start it"
		else
			case $(orb -m "$VM" uname -m) in
			aarch64 | arm64) ARCH=arm64 ;;
			x86_64 | amd64) ARCH=amd64 ;;
			*) fail "the machine is neither arm64 nor amd64" ;;
			esac
			BINL=$ROOT/bin/stage5-linux-$ARCH
			GOOS=linux GOARCH=$ARCH nice -n 19 go build -p 2 -o "$BINL" ./cmd/nextgen || fail "go build for linux/$ARCH"
			say "running 4L inside the machine STAGE4_VM names ($ARCH)"
			# OrbStack shows the laptop's /Users at the same path inside the machine.
			orb -m "$VM" -u root env STAGE5_INSIDE=1 NEXTGEN="$BINL" STEPS=4L TMPDIR=/var/tmp \
				bash "$ROOT/scripts/stage5.sh" 2>&1 | sed 's/^/  4L| /'
			[ "${PIPESTATUS[0]}" = 0 ] || fail "4L failed inside the machine"
			rm -f "$BINL"
			say "PASS 4L (inside the machine)"
		fi
	fi
fi

if wants 4L && cg4l; then
	demotenant
	theirs() { [ -d /sys/fs/cgroup/nextgen ] && find /sys/fs/cgroup/nextgen -maxdepth 3 | sort; }
	before=$(theirs)

	step "4L.1 2 GiB inside one built-in call, under a cgroup"
	stopped $H/one-call.ts T0202 3 $SMALL
	need "memory limit of 128 MiB"
	need "enforced by the cgroup"
	# The kernel counts the one process twice with memory.oom.group set: once as the victim and
	# once in the group's kill. Any count above 0 is the kernel's memory kill.
	case $OUT in *", oom_kill "[1-9]*) ;; *) fail "no oom_kill counted: $OUT" ;; esac
	peak=$(say "$OUT" | sed -n 's/.*measured peak \([0-9.]*\) MiB.*/\1/p' | head -1)
	[ -n "$peak" ] || fail "no peak measured: $OUT"
	awk -v p="$peak" 'BEGIN { exit !(p <= 128) }' || fail "the peak $peak MiB is over the limit of 128 MiB"
	pass

	step "4L.2 the regular expression, under a cgroup"
	stopped $H/regex.ts T0201 3 $SMALL
	need "enforced by the cgroup's kill at the deadline"
	pass

	step "4L.3 what the evaluating process holds, under a cgroup"
	# The tool holds a file on descriptor 9, as a shell's `exec 9<FILE` leaves one.
	: >"$WORK/inherited-descriptor"
	NEXTGEN_TOKEN=$TOKEN "$BIN" plan -f $H/endless-loop.ts --tenant demo --dir "$D" >"$WORK/loop.out" 2>&1 </dev/null 9<"$WORK/inherited-descriptor" &
	tp=$!
	c=""
	i=0
	while [ -z "$c" ] && [ $i -lt 50 ]; do
		c=$(evals $tp)
		i=$((i + 1))
		sleep 0.1
	done
	[ -n "$c" ] || fail "no evaluating process under the tool"
	sleep 0.3
	env=$(tr '\0' '\n' <"/proc/$c/environ")
	cg=$(cat "/proc/$c/cgroup")
	fds=$(ls -l "/proc/$c/fd" | awk 'NR > 1 { print $9, $10, $11 }')
	tfd=$(readlink "/proc/$tp/fd/9")
	cgd=/sys/fs/cgroup${cg#0::}
	pids=$(cat "$cgd/pids.current" 2>/dev/null)
	mmax=$(cat "$cgd/memory.max" 2>/dev/null)
	wait $tp
	[ -z "$env" ] || fail "the child's environment is not empty: $env"
	case $cg in "0::/nextgen-eval/eval-$tp-"*) ;; *) fail "the child is in the cgroup \"$cg\", want one under nextgen-eval" ;; esac
	case $tfd in *inherited-descriptor) ;; *) fail "the tool was not holding the file on descriptor 9: \"$tfd\"" ;; esac
	say "$fds" | grep -E -q " -> (/|.*$D|.*$TOK|.*inherited-descriptor)" && fail "the child holds a file: $fds"
	for n in 0 1 2; do
		say "$fds" | grep -q "^$n -> pipe:" || fail "the child's descriptor $n is not a pipe: $fds"
	done
	say "  | the tool holds descriptor 9 -> $tfd; the child does not"
	say "  | /proc/$c/environ: empty"
	say "  | /proc/$c/cgroup: $cg (memory.max $mmax, pids.current $pids)"
	say "$fds" | sed 's/^/  | fd /'
	pass

	step "4L.4 a signal to the tool removes the child's cgroup"
	for sig in INT TERM; do
		NEXTGEN_TOKEN=$TOKEN "$BIN" plan -f $H/regex.ts --tenant demo --dir "$D" >"$WORK/sig.out" 2>&1 </dev/null &
		tp=$!
		c=""
		i=0
		while [ -z "$c" ] && [ $i -lt 50 ]; do
			c=$(evals $tp)
			i=$((i + 1))
			sleep 0.1
		done
		[ -n "$c" ] || fail "no evaluating process under the tool"
		sleep 0.3
		cg=$(cat "/proc/$c/cgroup")
		cgd=/sys/fs/cgroup${cg#0::}
		case $cg in "0::/nextgen-eval/eval-$tp-"*) ;; *) fail "the child is in the cgroup \"$cg\", want one under nextgen-eval" ;; esac
		[ -d "$cgd" ] || fail "no cgroup $cgd while the child runs"
		kill -$sig $tp
		wait $tp 2>/dev/null
		code=$?
		[ -d "$cgd" ] && fail "SIG$sig: the tool exited $code and its cgroup $cgd is still there"
		kill -0 "$c" 2>/dev/null && fail "SIG$sig: the evaluating process $c is still there"
		say "  | SIG$sig: the tool exited $code; ${cgd#/sys/fs/cgroup/} was removed before it exited"
	done
	say "  | SIGHUP, SIGQUIT and SIGKILL of the tool leave the empty cgroup until the next evaluation sweeps it (listed, not fixed)"
	pass

	step "4L.5 nothing left in the cgroups"
	l=$(leftovers)
	[ -z "$l" ] || fail "evaluating processes are left: $l"
	left=$(find $EV -mindepth 1 -maxdepth 1 -type d)
	[ -z "$left" ] || fail "child cgroups are left: $left"
	[ "$(theirs)" = "$before" ] || fail "/sys/fs/cgroup/nextgen/ changed"
	say "  | $EV holds no child cgroup; /sys/fs/cgroup/nextgen/ is as it was ($(say "$before" | grep -c .) entries)"
	if [ -n "$made" ]; then
		rmdir $EV || fail "could not remove $EV"
		say "  | removed $EV, which this run made"
	fi
	pass
fi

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
