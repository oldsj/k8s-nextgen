#!/bin/bash
# Stage 5, slice 1 (plans/stage5.md, "Build log: slice 1"): the independent verifier's attacks on
# authoring in TypeScript. Each case prints HELD, BROKEN or NOT RUN and one line of what it saw.
# It starts its own server on a fresh store, on this machine only, and stops it at the end.
#
#   NEXTGEN=/path/to/nextgen [TSC=/path/to/tsc] [W=/empty/dir] bash verify/attack/stage5-slice1-attacks.sh
#   ONLY="sourcemap symlink" ...   # only the cases whose names hold one of these words
#
# The sources are in verify/attack/stage5-slice1/. The script copies them to $W/src and makes
# there what cannot be kept in a repository: a file outside the folder ($W/outside), links that
# leave the folder, and a source map written into a comment.
#
# Cases, by the attack they belong to:
#   1 handles    forged-shape json-parse proxy wrongkind cross-tenant pollute replace-builtins
#   2 sealed     dotdot eval-paths symlink text-symlink sourcemap-file sourcemap-inline
#                unused-import async-lost sloppy case determinism
#   3 time       sort catch-interrupt microtask regex-signals rope server-limits
#   4 positions  positions samename override-position throw-null escape
#   5 kinds      kinds-route
#   6 server     same-as-json lone-surrogate approval
#   7 types      types-hyphen
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/stage5-attack.XXXXXX")
	MADE=1
fi
mkdir -p "$W" && cd "$W" || exit 2
W=$(pwd -P)
D=$W/store
PID=""
say() { printf '%s\n' "$*"; }
cleanup() {
	[ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	[ -n "$MADE" ] && rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

OUT=""
CODE=0
# nx TOKEN-FILE ARGS...: a client command; both streams in $OUT, the exit code in $CODE.
nx() {
	local tok=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$(cat "$W/$tok.tok") "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
first() { say "$OUT" | grep -E "${1:-.}" | head -1 | cut -c1-200; }
held() { say "HELD    $1: $2"; }
broken() { say "BROKEN  $1: $2"; }
notrun() { say "NOT RUN $1: $2"; }
wants() {
	[ -z "${ONLY:-}" ] && return 0
	local w
	for w in $ONLY; do case $1 in *"$w"*) return 0 ;; esac; done
	return 1
}

"$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/admin.tok"
"$BIN" token add --file "$W/tokens" --node n1 | tail -1 >"$W/node.tok"
"$BIN" server --dir "$D" --tokens "$W/tokens" --secret-key "$W/secrets.key" >"$W/server.out" 2>"$W/server.err" &
PID=$!
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || { say "the server exited while starting: $(tail -3 "$W/server.err")"; exit 2; }
	i=$((i + 1))
	[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 2; }
	sleep 0.1
done

cp -R "$HERE/stage5-slice1" "$W/src"
mkdir -p "$W/outside"
say '{"secret":"OUTSIDE-JSON-CONTENT"}' >"$W/outside/creds.json"
say 'export const leaked = "OUTSIDE-TS-CONTENT";' >"$W/outside/lib.ts"
printf 'line one of a private file\nPRIVATE-LINE-TWO token=hunter2\nline three\n' >"$W/outside/private.txt"
ln -s ../outside/creds.json "$W/src/linked.json"
ln -s ../outside/lib.ts "$W/src/linked.ts"
ln -s ../outside "$W/src/linkdir"
ln -s ../outside/private.txt "$W/src/anyfile.ts"
# A source map in a comment: every line of the script maps to line 2 of the file outside.
MAP=$(printf '{"version":3,"sources":["../outside/private.txt"],"names":[],"mappings":"AACA;AAAA;AAAA;AAAA;AAAA"}' | base64 | tr -d '\n')
printf 'workload("g", { image: "x" });\nworkload("h", { image: "x", calls: ["bare"] } as any);\n//# sourceMappingURL=data:application/json;base64,%s\n' "$MAP" >"$W/src/sourcemap-inline.ts"
printf 'workload("spoofed", { image: "x" });\n//# sourceMappingURL=data:application/json;base64,%s\n' "$MAP" >"$W/src/sourcemap-apply.ts"

say '{"changes":[{"op":"put","kind":"tenant","name":"demo","fields":{}},{"op":"put","kind":"tenant","name":"other","fields":{}}]}' >"$W/tenants.json"
nx admin apply -f "$W/tenants.json" --tenant root
[ "$CODE" = 0 ] || { say "could not make the tenants: $OUT"; exit 2; }
say '{"changes":[{"op":"put","kind":"tenant","name":"sub","fields":{}}]}' >"$W/sub.json"
nx admin apply -f "$W/sub.json" --tenant demo
nx admin apply -f src/kind-widget.json --tenant demo
[ "$CODE" = 0 ] || { say "could not declare the tenant's kind: $OUT"; exit 2; }
# A token below the root gets its grant only when its tenant exists.
"$BIN" token add --file "$W/tokens" --person sue --role admin --tenant root/demo/sub | tail -1 >"$W/sub.tok"
"$BIN" token add --file "$W/tokens" --person omar --role admin --tenant root/other | tail -1 >"$W/other.tok"
sleep 2
last() { nx admin status --field last; say "$OUT"; }

# ---- 1. forged handles
if wants forged-shape; then
	nx admin plan -f src/forged-shape.ts --tenant demo
	has 'error[P0102]' && held forged-shape "a hand-made {ref:{kind,name}} is plain data, and the server refuses it: $(first P0102)" || broken forged-shape "$(first)"
fi
if wants json-parse; then
	nx admin plan -f src/json-parse.ts --tenant demo
	has 'error[P0102]' && held json-parse "a handle through JSON is plain data: $(first P0102)" || broken json-parse "$(first)"
fi
if wants proxy; then
	nx admin plan -f src/proxy.ts --tenant demo
	has 'error[P0102]' && held proxy "a Proxy of a handle is plain data: $(first P0102)" || broken proxy "$(first)"
fi
if wants wrongkind; then
	nx admin plan -f src/wrongkind.ts --tenant demo
	has 'error[T0105]' && held wrongkind "$(first T0105)" || broken wrongkind "$(first)"
fi
if wants cross-tenant; then
	nx admin plan -f src/cross-tenant.ts --tenant demo
	n=$(say "$OUT" | grep -c 'error\[P0106\]')
	[ "$n" -ge 2 ] && held cross-tenant "names with a path in them are refused by the server ($n P0106)" || broken cross-tenant "$(first)"
fi
if wants pollute; then
	nx admin evaluate -f src/pollute-declared.ts --tenant demo
	has 'replaced-through-a-ref' && broken pollute "override() took ref(\"volume\", \"nope\") as the declared handle of workload api, after three accessors on Object.prototype; the file gains nothing it could not write directly" ||
		held pollute "$(first 'error|image')"
fi
if wants replace-builtins; then
	nx admin evaluate -f src/replace-builtins.ts --tenant demo
	if has EVIL || ! has '"written"' || ! has '"written2"'; then broken replace-builtins "$(first 'EVIL|error')"; else held replace-builtins "the changeset is what was written"; fi
fi

# ---- 2. the sealed surface
if wants dotdot; then
	bad=""
	for f in dotdot sub-dotdot; do
		nx admin evaluate -f src/$f.ts --tenant demo
		has 'error[T0102]' || bad="$bad $f"
	done
	[ -z "$bad" ] && held dotdot "an import by ../ is refused T0102, through a folder too" || broken dotdot "$bad"
fi
if wants eval-paths; then
	nx admin evaluate -f src/indirect-eval.ts --tenant demo
	has 'e refused;viaGen refused;viaAsync refused;viaCls refused;viaBound refused;viaReflect refused' && held eval-paths "six ways to a function constructor, all refused" || broken eval-paths "$(first '"C"')"
fi
if wants symlink; then
	for f in symlink-json symlink-ts symlink-dir; do
		nx admin evaluate -f src/$f.ts --tenant demo
		has 'OUTSIDE-' && broken $f "a link inside the folder reads a file outside it into the changeset: $(first OUTSIDE | tr -s ' ')" || held $f "$(first error)"
	done
fi
if wants text-symlink; then
	nx admin evaluate -f src/text-symlink.ts --tenant demo
	has 'hunter2' && broken text-symlink "with { type: \"text\" } reads a file that is not TypeScript, whole, through a link named .ts: $(first hunter2 | tr -s ' ')" || held text-symlink "$(first error)"
fi
if wants sourcemap-file; then
	nx admin evaluate -f src/sourcemap-file.ts --tenant demo
	has 'line one of a private file' && broken sourcemap-file "a comment made the tool read ../outside/private.txt, with no link, and print its first line: $(first '\-\->')" || held sourcemap-file "$(first)"
fi
if wants sourcemap-inline; then
	nx admin plan -f src/sourcemap-inline.ts --tenant demo
	has 'PRIVATE-LINE-TWO' && broken sourcemap-inline "a source map in a comment chose the file and line a refusal prints: $(first '\-\->')" || held sourcemap-inline "$(first)"
	nx admin apply -f src/sourcemap-apply.ts --tenant demo
	nx admin get workload spoofed --tenant demo --field source
	case $OUT in src/sourcemap-apply.ts:1) held sourcemap-stored "the stored position is $OUT" ;; *) broken sourcemap-stored "the row's stored position is \"$OUT\", not src/sourcemap-apply.ts:1" ;; esac
fi
if wants unused-import; then
	nx admin evaluate -f src/unused-import.ts --tenant demo
	has '"base"' && held unused-import "the imported file's declaration is in the changeset" || broken unused-import "import { base } from \"./base\" with base unused: base.ts never ran, its workload is not in the changeset, and nothing says so (exit $CODE)"
fi
if wants async-lost; then
	nx admin plan -f src/async-lost.ts --tenant demo
	if [ "$CODE" = 0 ] && has '+ workload first' && ! has 'workload third'; then broken async-lost "a TypeError after an await is lost: the plan shows first alone and exits 0"; else held async-lost "$(first error)"; fi
fi
if wants sloppy; then
	nx admin evaluate -f src/sloppy.ts --tenant demo
	has 'an undeclared name becomes a global' && broken sloppy "the file does not run as a strict module: a write to a frozen handle is ignored and an undeclared name becomes a global" || held sloppy "$(first error)"
fi
if wants case; then
	nx admin evaluate -f src/case.ts --tenant demo
	if has 'src/BASE.ts'; then broken case "import \"./BASE\" resolved to base.ts on this file system and the position names src/BASE.ts; a case-sensitive one refuses the same file"; else held case "$(first 'error|path')"; fi
fi
if wants determinism; then
	nx admin evaluate -f src/imported.ts --tenant demo; a=$OUT
	touch src/imported.ts src/lib/deep/far.ts
	b=$(TZ=Asia/Tokyo LANG=ja_JP.UTF-8 NEXTGEN_TOKEN=$(cat "$W/admin.tok") "$BIN" evaluate -f src/imported.ts --tenant demo --dir "$D" 2>&1)
	nx admin evaluate -f src/stack.ts --tenant demo
	[ "$a" = "$b" ] && ! has "$W" && held determinism "two runs give the same bytes, with the files touched and another time zone and locale; an error's stack names no absolute path" || broken determinism "the runs differ, or a stack names $W"
fi

# ---- 3. the time limit, and memory
timed() { # timed FILE: plan it, seconds in $SECS
	local t0=$(date +%s)
	nx admin plan -f "src/$1" --tenant demo
	SECS=$(($(date +%s) - t0))
}
if wants sort; then
	timed sort.ts
	has 'error[T0201]' && [ $SECS -le 4 ] && held sort "a sort of 3,000,000 numbers with a comparator is stopped in $SECS s" || broken sort "$SECS s: $(first)"
fi
if wants catch-interrupt; then
	timed catch-interrupt.ts
	has 'error[T0201]' && [ $SECS -le 4 ] && held catch-interrupt "try, catch and finally do not catch the stop ($SECS s)" || broken catch-interrupt "$SECS s: $(first)"
fi
if wants microtask; then
	timed microtask.ts
	has 'error[T0201]' && [ $SECS -le 4 ] && held microtask "an endless chain of promise jobs is stopped in $SECS s" || broken microtask "$SECS s: $(first)"
fi
if wants regex-signals; then
	NEXTGEN_TOKEN=$(cat "$W/admin.tok") "$BIN" evaluate -f src/regex.ts --tenant demo --dir "$D" >/dev/null 2>&1 &
	p=$!
	sleep 5
	if kill -0 $p 2>/dev/null; then
		m="alive after 5 s, past the limit of 2 s"
		kill -INT $p; sleep 2
		kill -0 $p 2>/dev/null && m="$m; alive 2 s after SIGINT (what Ctrl-C sends)"
		kill -TERM $p 2>/dev/null; sleep 2
		kill -0 $p 2>/dev/null && m="$m; alive 2 s after SIGTERM"
		kill -9 $p 2>/dev/null
		wait $p 2>/dev/null
		broken regex-signals "a regular expression that backtracks: $m; stopped with SIGKILL"
	else
		wait $p
		held regex-signals "the evaluation ended within 5 s (exit $?)"
	fi
fi
if wants rope; then
	# Killed here at 1.5 GiB resident, so that the machine is not harmed.
	NEXTGEN_TOKEN=$(cat "$W/admin.tok") "$BIN" plan -f src/rope.ts --tenant demo --dir "$D" >"$W/rope.out" 2>&1 &
	p=$!
	peak=0; t0=$(date +%s); why=""
	while kill -0 $p 2>/dev/null; do
		r=$(ps -o rss= -p $p 2>/dev/null | tr -d ' ')
		[ -n "$r" ] && [ "$r" -gt "$peak" ] && peak=$r
		[ "$peak" -gt 1572864 ] && { kill -9 $p; why="killed by this script at 1.5 GiB resident"; break; }
		[ $(($(date +%s) - t0)) -ge 30 ] && { kill -9 $p; why="killed by this script after 30 s"; break; }
		sleep 0.1
	done
	wait $p 2>/dev/null
	if [ -n "$why" ]; then broken rope "a string doubled 31 times costs the engine nothing; the tool builds its 2 GiB when the object is declared, outside the time limit: $why, $(($(date +%s) - t0)) s in"; else held rope "peak $((peak / 1024)) MiB: $(head -1 "$W/rope.out" | cut -c1-160)"; fi
fi
if wants server-limits; then
	at=$(last)
	nx admin plan -f src/big-changeset.ts --tenant demo
	has 'error[P0602]' && [ "$(last)" = "$at" ] && held server-limits "1,001 objects from one file: $(first P0602)" || broken server-limits "$(first)"
fi

# ---- 4. positions
if wants positions; then
	bad=""
	while read -r f pos; do
		nx admin plan -f "src/$f" --tenant demo
		has "  --> src/$pos" || bad="$bad [$f wants $pos, got: $(first '\-\->')]"
	done <<EOF
imported.ts lib/deep/far.ts:3:28
imported.ts imported.ts:2:9
oneline.ts oneline.ts:1:9
oneline.ts oneline.ts:1:70
template.ts template.ts:5:9
template.ts template.ts:7:13
nonascii2.ts nonascii2.ts:1:35
multiline-call.ts multiline-call.ts:2:
helper.ts helper.ts:3:
EOF
	[ -z "$bad" ] && held positions "file and line are right in an imported file two folders down, two declarations on one line, after a template string, on a line with characters outside ASCII (column in UTF-16 units), and in a call spread over lines; a helper's object gets the helper's line, as the plan says" || broken positions "$bad"
	nx admin plan -f src/dyn-nonascii.ts --tenant demo
	has 'error[T0102]' && held dyn-nonascii "$(first T0102)" || broken dyn-nonascii "an import() after characters outside ASCII is T0101, not T0102: $(first error)"
fi
if wants samename; then
	nx admin plan -f src/samename.ts --tenant demo
	n=$(say "$OUT" | grep -c -- '-->')
	[ "$n" = 2 ] && held samename "each rejection has its own object's position" || broken samename "two kinds, one name: each of the 2 rejections prints both positions ($n arrows), the volume's line under the workload's mistake too (the build log says so)"
fi
if wants override-position; then
	nx admin plan -f src/override.ts --tenant demo
	has 'override.ts:3:' && held override-position "$(first '\-\->')" || broken override-position "a value written by override() on line 3 is reported at the declaration: $(first '\-\->')"
fi
if wants throw-null; then
	nx admin plan -f src/throw-null.ts --tenant demo
	has '-->' && held throw-null "$(first '\-\->')" || broken throw-null "throw null is refused with no file, line or column: $(first error)"
fi
if wants escape; then
	nx admin plan -f src/escape.ts --tenant demo
	case $OUT in *$'\033['*) broken escape "a thrown message reaches the terminal with its escape sequences as written (ESC [ 31 m, and a window title)" ;; *) held escape "$(first error | cat -v)" ;; esac
fi

# ---- 5. the kinds route
if wants kinds-route; then
	if command -v curl >/dev/null && command -v python3 >/dev/null; then
		A=$(cat "$D/nextgen.addr")
		kq() { curl -s --max-time 5 -o "$W/body.json" -w '%{http_code}' -H "Authorization: Bearer $(cat "$W/$1.tok")" "http://$A$2"; }
		c1=$(kq sub "/v1/kinds?tenant=root/demo/sub")
		seen=$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
w = [k for k in d["kinds"] if k["name"] == "demowidget"]
print(len(d["kinds"]), "kinds;", "the parent kind demowidget with keys " + ",".join(sorted(w[0].keys())) if w else "no demowidget")' "$W/body.json" 2>&1)
		c2=$(kq sub "/v1/objects?tenant=root/demo&kind=kind")
		c3=$(kq sub "/v1/kinds?tenant=root/other")
		c4=$(kq other "/v1/kinds?tenant=root/demo")
		c5=$(kq node "/v1/kinds?tenant=root")
		c6=$(kq sub "/v1/kinds?tenant=root/nosuch")
		[ "$c3" = 404 ] && [ "$c4" = 404 ] && [ "$c5" = 403 ] && [ "$c6" = 404 ] && held kinds-route "a sibling's kinds and a missing tenant get one answer (404), a node's token 403" || broken kinds-route "sibling $c3 and $c4, node $c5, missing $c6"
		case $seen in *id,*tenant*) broken kinds-route-identities "a token on root/demo/sub reads ($c1) $seen: the identities of the kind object, its revision and its tenant, and its revision count, for a tenant whose objects it may not list ($c2)" ;; *) held kinds-route-identities "$seen" ;; esac
	else
		notrun kinds-route "needs curl and python3"
	fi
	nx sub plan -f src/approve.ts --tenant demo/sub
	has 'error[A0101]' && say "NOTE    kinds-route: a token below the root reads the kinds and evaluates, and may not plan or apply: $(first A0101 | cut -c1-90)"
fi

# ---- 6. what the server receives
if wants same-as-json; then
	bad=""
	for n in privileged privileged2 privileged3 privileged4; do
		nx admin plan -f src/$n.ts --tenant demo; a=$(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | sort | tr '\n' ' ')
		nx admin plan -f src/$n.json --tenant demo; b=$(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | sort | tr '\n' ' ')
		[ -n "$a" ] && [ "$a" = "$b" ] || bad="$bad [$n: source $a, JSON $b]"
	done
	nx admin plan -f src/nested-bare.ts --tenant demo
	[ "$(say "$OUT" | grep -c 'error\[T0105\]')" = 2 ] || bad="$bad [a bare name inside a record: $(first error)]"
	[ -z "$bad" ] && held same-as-json "a secret, a node, a grant and two decision kinds get the JSON path's refusals; a bare name inside a record in a list is T0105" || broken same-as-json "$bad"
fi
if wants lone-surrogate; then
	nx admin plan -f src/lone.json --tenant demo; j=$(first error)
	nx admin plan -f src/lone.ts --tenant demo
	if [ "$CODE" = 0 ] && [ -n "$j" ]; then broken lone-surrogate "the JSON is refused ($j); the source file with the same string plans, exit 0, with the character replaced by U+FFFD"; else held lone-surrogate "source: $(first error); JSON: $j"; fi
fi
if wants approval; then
	cp src/approve.ts "$W/src/approve-work.ts"
	nx admin approve -f src/approve-work.ts --tenant demo
	ap=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
	printf 'workload("appr", { image: "CHANGED-AFTER-APPROVAL" });\nworkload("extra", { image: "x" });\n' >"$W/src/approve-work.ts"
	nx admin apply --approval "$ap" --tenant demo
	nx admin get workload appr --tenant demo --field image; img=$OUT
	nx admin get workload extra --tenant demo --field image
	[ "$img" = approved-image ] && [ "$CODE" != 0 ] && held approval "the approval holds what was evaluated when it was made; the file changed afterwards and the apply wrote approved-image alone" || broken approval "image $img; extra: $OUT"
fi

# ---- 7. the generated types
if wants types-hyphen; then
	nx admin apply -f src/kind-hyphen.json --tenant other
	if [ "$CODE" != 0 ]; then
		notrun types-hyphen "the server refused a kind named demo-widget: $(first error)"
	else
		nx admin types --tenant other --out "$W/types-other"
		if grep -q '^interface Demo-widgetFields' "$W/types-other/kinds.d.ts"; then
			m="kinds.d.ts holds \"interface Demo-widgetFields\", which is not TypeScript"
			if [ -n "${TSC:-}" ]; then
				say 'declare("demo-widget", "a", { shape: "s" });' >"$W/types-other/use.ts"
				m="$m; tsc: $(cd "$W/types-other" && "$TSC" -p tsconfig.json 2>&1 | head -1)"
			fi
			broken types-hyphen "a kind the server takes, named demo-widget: $m"
		else
			held types-hyphen "$(grep -n -i 'demo.widget' "$W/types-other/kinds.d.ts" | head -1)"
		fi
	fi
fi
say "done; work directory $W$([ -n "$MADE" ] && say ' (removed)')"
