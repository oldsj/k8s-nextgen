#!/bin/bash
# Stage 5, slice 2 (plans/stage5.md, "Build log: slice 2"): the independent verifier's attacks on
# layers, override(), the generic override type and printable(). Each case prints HELD, BROKEN,
# NOT RUN or NOTE and one line of what it saw. It starts its own server on a fresh store, on this
# machine only, and stops it at the end.
#
#   NEXTGEN=/path/to/nextgen [TSC=/path/to/tsc] [W=/empty/dir] bash verify/attack/stage5-slice2-attacks.sh
#   ONLY="ovr esc" ...   # only the cases whose names hold one of these words
#
# The sources are in verify/attack/stage5-slice2/. The script copies them to $W/src and makes
# there what a repository should not hold: a file whose name holds an escape sequence, a line
# with a raw C1 byte, a line cut inside a character, and a line ended by a bare carriage return.
#
# Cases, by the attack they belong to:
#   1 override's position  ovr-layers ovr-nested ovr-nested-tool ovr-other-file ovr-empty-field
#                          ovr-dotted ovr-samename
#   2 the override type    types-ok types-ref types-wrongkind types-nested-typo types-undefined
#                          types-hyphen types-no-own-kinds (each needs TSC)
#   3 printable()          esc-server esc-twice esc-cr esc-file esc-c1 esc-utf8cut esc-long esc-bidi
#                          cr-line
#   4 layers               layer-name-kind layer-delete layer-redeclare layer-other-tenant
#                          layer-two-paths layer-cycle
#   5 approval             approval-file approval-store
#   6 timing (opt-in: run only when ONLY names them; they run scripts/stage5.sh)
#                          timing-load timing-int timing-kill timing-try-kill
#   7 the slice's fixes    throw-neighbours (and esc-*, ovr-* above)
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
FB=$(cd "$HERE/../.." && pwd)
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/stage5-s2-attack.XXXXXX")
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
nx() {
	OUT=$(NEXTGEN_TOKEN=$(cat "$W/admin.tok") "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
first() { say "$OUT" | grep -E "${1:-.}" | head -1 | cut -c1-200 | cat -v; }
held() { say "HELD    $1: $2"; }
broken() { say "BROKEN  $1: $2"; }
notrun() { say "NOT RUN $1: $2"; }
note() { say "NOTE    $1: $2"; }
wants() {
	[ -z "${ONLY:-}" ] && return 0
	local w
	for w in $ONLY; do case $1 in *"$w"*) return 0 ;; esac; done
	return 1
}
# optin: a case that runs only when ONLY names it.
optin() { [ -n "${ONLY:-}" ] && wants "$1"; }
# esc: the output holds a raw ESC or a raw C1 CSI byte.
esc() { say "$OUT" | LC_ALL=C grep -q "$(printf '\033')\|$(printf '\233')"; }
lineof() { grep -n -F "$2" "$1" | head -1 | cut -d: -f1; }

"$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/admin.tok"
"$BIN" server --dir "$D" --tokens "$W/tokens" --secret-key "$W/secrets.key" >"$W/server.out" 2>"$W/server.err" &
PID=$!
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || { say "the server exited while starting: $(tail -3 "$W/server.err")"; exit 2; }
	i=$((i + 1))
	[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 2; }
	sleep 0.1
done

cp -R "$HERE/stage5-slice2" "$W/src"
printf 'workload("efile", { image: "busybox", memory: "9XB" as any });\n' >"$W/src/e$(printf '\033')[31mvil.ts"
printf 'import "./e\\u001b[31mvil";\n' >"$W/src/esc-file.ts"
printf 'workload("c1", { image: "busybox", memory: "9XB" as any }); // \233[31m RAW C1\n' >"$W/src/esc-c1.ts"
printf 'workload("lng", { image: "busybox", memory: "9XB" as any }); //  %s\n' "$(printf 'é%.0s' $(seq 100))" >"$W/src/esc-utf8cut.ts"
printf '// a comment ended by a bare carriage return\rworkload("crl", { image: "busybox", memory: "9XB" as any });\nworkload("crm", { image: "busybox" });\n' >"$W/src/cr-line.ts"

say '{"changes":[{"op":"put","kind":"tenant","name":"demo","fields":{}},{"op":"put","kind":"tenant","name":"other","fields":{}},{"op":"put","kind":"tenant","name":"ap","fields":{}},{"op":"put","kind":"tenant","name":"ap2","fields":{}},{"op":"put","kind":"tenant","name":"hy","fields":{}},{"op":"put","kind":"tenant","name":"lab","fields":{}}]}' >"$W/tenants.json"
nx apply -f "$W/tenants.json" --tenant root
[ "$CODE" = 0 ] || { say "could not make the tenants: $OUT"; exit 2; }
nx apply -f src/kind-hyphen.json --tenant hy
[ "$CODE" = 0 ] || { say "could not declare the kind demo-widget: $OUT"; exit 2; }
S=src
B=$S/ovr-base.ts

# ---- 1. the override's position
if wants ovr-layers; then
	nx plan -f $S/ovr-l2.ts --tenant demo
	p=$(say "$OUT" | grep -A2 'web.ports' | tr '\n' '|')
	m=$(say "$OUT" | grep -A2 'web.memory' | tr '\n' '|')
	case "$p" in *"got 70003"*"--> $S/ovr-l2.ts:4:"*"declared at $B:2:"*) pok=1 ;; *) pok="" ;; esac
	case "$m" in *"--> $S/ovr-l1.ts:4:"*"declared at $B:2:"*) mok=1 ;; *) mok="" ;; esac
	[ -n "$pok" ] && [ -n "$mok" ] && held ovr-layers "ports written three times in two layers: the last value (70003) at ovr-l2.ts:4; memory written once in layer 1 is still shown at ovr-l1.ts:4; both with the base below" ||
		broken ovr-layers "ports: $p memory: $m"
fi
if wants ovr-nested; then
	nx plan -f $S/ovr-nested.ts --tenant demo
	has "--> $S/ovr-nested.ts:3:" && has "[1].port" && held ovr-nested "a list replaced whole by a layer; its second record's port is refused at the layer: $(first '\-\->')" || broken ovr-nested "$(first error) $(first '\-\->')"
fi
if wants ovr-nested-tool; then
	nx plan -f $S/ovr-nested-tool.ts --tenant demo
	has "error[T0105] web.mounts[0].volume" && has "--> $S/ovr-nested-tool.ts:3:" && has "declared at $B:2:" && held ovr-nested-tool "the tool's own refusal (T0105) of a record a layer wrote is shown at the layer" || broken ovr-nested-tool "$(first error) $(first '\-\->')"
fi
if wants ovr-other-file; then
	nx plan -f $S/ovr-other.ts --tenant demo
	has "--> $S/ovr-sub/patch.ts:3:" && has "declared at $B:2:" && held ovr-other-file "declared in one file, overridden in a second one folder down, entry a third: $(first '\-\->')" || broken ovr-other-file "$(first '\-\->') $(first declared)"
fi
if wants ovr-empty-field; then
	nx plan -f $S/ovr-empty.ts --tenant demo
	if has 'error[P0106] Bad_Name' && say "$OUT" | grep -A1 'P0106' | grep -q -- "--> $S/ovr-empty.ts:3:"; then
		broken ovr-empty-field "a rejection with no field (P0106, the name written by the declaring call on line 2) is shown at an override on line 3 that wrote a field named \"\", with \"declared at\" under it"
	else
		held ovr-empty-field "$(first '\-\->')"
	fi
fi
if wants ovr-dotted; then
	nx plan -f $S/ovr-dotted.ts --tenant demo
	if has 'web.a.b' && has "--> $B:2:" && ! has "--> $S/ovr-dotted.ts"; then
		broken ovr-dotted "a field named \"a.b\" written by the layer (ovr-dotted.ts:3) is shown at the base's declaration ($B:2) and the layer is not named: PositionOf cuts the path at the first dot"
	else
		held ovr-dotted "$(first '\-\->')"
	fi
fi
if wants ovr-samename; then
	nx plan -f $S/ovr-samename.ts --tenant demo
	n=$(say "$OUT" | grep -c -- '-->')
	has "--> $S/ovr-samename.ts:4:" && held ovr-samename "two kinds named web: the workload's bad memory is shown at the override, with the base below, and the volume's line too ($n arrows; one rejection names an object by name only, as the build log says)" || broken ovr-samename "$(first '\-\->')"
fi

# ---- 2. the generic override type
tcheck() { # tcheck DIR FILE: the type checker on one file with the generated kinds.d.ts
	(cd "$1" && printf '{"extends":"./tsconfig.json","include":["kinds.d.ts","%s"]}\n' "$2" >t.json && "$TSC" -p t.json 2>&1)
}
if [ -n "${TSC:-}" ]; then
	nx types --tenant demo --out "$W/src"
	mkdir -p "$W/hy" "$W/lab"
	cp $S/types-hyphen*.ts "$W/hy/"
	cp $S/ovr-base.ts $S/types-ok.ts "$W/lab/"
	nx types --tenant hy --out "$W/hy"
	nx types --tenant lab --out "$W/lab"
fi
tcase() { # tcase NAME FILE WANT(ok|error) TOOLWANT(ok|error) [DIR] [TENANT]
	local name=$1 f=$2 want=$3 twant=$4 dir=${5:-$W/src} ten=${6:-demo} t tc tool
	wants "$name" || return 0
	[ -n "${TSC:-}" ] || { notrun "$name" "needs TSC"; return 0; }
	t=$(tcheck "$dir" "$f")
	[ -n "$t" ] && tc=error || tc=ok
	nx plan -f "$dir/$f" --tenant "$ten"
	[ "$CODE" = 0 ] && tool=ok || tool=error
	if [ "$tc" = "$want" ] && [ "$tool" = "$twant" ]; then
		held "$name" "type checker $tc, tool $tool, as they should: $(say "$t" | head -1 | cut -c1-140)$(first 'error\[' | cut -c1-80)"
	else
		broken "$name" "type checker $tc (want $want), tool $tool (want $twant): $(say "$t" | head -1 | cut -c1-140) $(first 'error\[' | cut -c1-80)"
	fi
}
tcase types-ok types-ok.ts ok ok
tcase types-ref types-ref.ts error error
tcase types-wrongkind types-wrongkind.ts error error
tcase types-nested-typo types-nested-typo.ts error error
tcase types-undefined types-undefined.ts ok ok
tcase types-hyphen types-hyphen.ts ok ok "$W/hy" hy
tcase types-hyphen-bad types-hyphen-bad.ts error error "$W/hy" hy
tcase types-no-own-kinds types-ok.ts ok ok "$W/lab" lab

# ---- 3. printable(): every way text reaches the terminal
if wants esc-server; then
	nx plan -f $S/esc-server.ts --tenant demo
	esc && broken esc-server "the server's rejection of a .ts plan prints the object's name with its escape sequences raw: $(first P0106 | cut -c1-60) (the JSON path prints the same line)" || held esc-server "$(first error)"
fi
if wants esc-twice; then
	nx plan -f $S/esc-twice.ts --tenant demo
	esc && broken esc-twice "the tool's own T0104 prints its object's name raw in the first line, before the escaped facts: $(first T0104)" || held esc-twice "$(first T0104)"
fi
if wants esc-cr; then
	nx plan -f $S/esc-cr.ts --tenant demo
	case $OUT in *$'\r'*) broken esc-cr "a carriage return in a thrown message reaches the terminal" ;; *) held esc-cr "$(first T0103 | cut -c1-120)" ;; esac
fi
if wants esc-file; then
	nx plan -f $S/esc-file.ts --tenant demo
	esc && broken esc-file "an imported file whose name holds ESC [ 31 m is printed raw in the --> line: $(first '\-\->' | cut -c1-60)" || held esc-file "$(first '\-\->')"
fi
if wants esc-c1; then
	nx plan -f $S/esc-c1.ts --tenant demo
	esc && broken esc-c1 "a raw C1 byte (0x9b, CSI on an 8-bit terminal) in the source line reaches the terminal; printable() passes invalid UTF-8 through" || held esc-c1 "$(first '\-\->')"
fi
if wants esc-utf8cut; then
	nx plan -f $S/esc-utf8cut.ts --tenant demo
	if say "$OUT" | iconv -f UTF-8 -t UTF-8 >/dev/null 2>&1; then held esc-utf8cut "the line's text cut at 120 bytes is valid UTF-8"; else broken esc-utf8cut "the line's text is cut at 120 bytes inside a character: the output is not valid UTF-8"; fi
fi
if wants esc-long; then
	nx plan -f $S/esc-long.ts --tenant demo
	n=$(say "$OUT" | wc -c | tr -d ' ')
	[ "$n" -gt 65536 ] && note esc-long "a thrown message of 200,000 characters is printed whole ($n bytes); the source line is cut at 120 bytes, the message is not" || held esc-long "$n bytes"
fi
if wants esc-bidi; then
	nx plan -f $S/esc-bidi.ts --tenant demo
	case $OUT in *$'\xe2\x80\xae'*) note esc-bidi "a right-to-left override (U+202E) in a thrown message and in the line's text is printed as itself: it is a format character, not a control one, so printable() keeps it" ;; *) held esc-bidi "$(first T0103)" ;; esac
fi
if wants cr-line; then
	nx plan -f $S/cr-line.ts --tenant demo
	if has 'crl.memory' && say "$OUT" | grep -A1 'crl.memory' | grep -q 'workload("crm"'; then
		broken cr-line "after a bare carriage return the engine counts a line and lineText does not: crl's mistake is shown with crm's line of text: $(first '\-\->')"
	else
		held cr-line "$(first '\-\->')"
	fi
fi

# ---- 4. a layer that changes what it should not
if wants layer-name-kind; then
	nx plan -f $S/layer-name-kind.ts --tenant demo
	has 'web.name' && has 'web.kind' && [ "$CODE" != 0 ] && held layer-name-kind "name and kind are not fields: P0103 for each, at the layer" || broken layer-name-kind "$(first)"
fi
if wants layer-delete; then
	nx evaluate -f $S/layer-delete.ts --tenant demo
	if [ "$CODE" = 0 ] && has '"name": "api"' && has '"name": "web"' && ! has EVIL; then
		held layer-delete "emptying objects(), writing to web.fields and to a handle's ref change nothing: both objects as declared"
	else
		broken layer-delete "$(first 'EVIL|error|name')"
	fi
fi
if wants layer-redeclare; then
	nx plan -f $S/layer-redeclare.ts --tenant demo
	has 'error[T0104]' && has "first declared at $B:2" && held layer-redeclare "$(first T0104)" || broken layer-redeclare "$(first)"
fi
if wants layer-other-tenant; then
	nx plan -f $S/layer-other-tenant.ts --tenant demo
	[ "$CODE" = 2 ] && has 'error[T0103]' && has 'override(): the first argument' && held layer-other-tenant "override(ref(...)) is refused: $(first TypeError | cut -c1-120)" || broken layer-other-tenant "$(first)"
fi
if wants layer-two-paths; then
	nx plan -f $S/layer-two-paths.ts --tenant demo
	[ "$CODE" = 0 ] && has '"SEEN":"webapi"' && held layer-two-paths "./ovr-base, ./x/../ovr-base and ./ovr-base.ts are one module; the base ran once" || broken layer-two-paths "$(first 'error|SEEN')"
fi
if wants layer-cycle; then
	nx plan -f $S/cycle-a.ts --tenant demo
	[ "$CODE" = 2 ] && has 'error[T0103]' && has -- '-->' && held layer-cycle "two layers that import each other: refused with a position, $(first '\-\->')" || broken layer-cycle "exit $CODE: $(first)"
fi

# ---- 5. approval across layers
if wants approval-file; then
	mkdir -p "$W/ap"
	cp $S/ap-base.ts $S/ap-layer.ts "$W/ap/"
	nx apply -f "$W/ap/ap-base.ts" --tenant ap
	nx approve -f "$W/ap/ap-layer.ts" --tenant ap
	a=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
	sed 's/busybox:base/busybox:CHANGED-FILE/' "$W/ap/ap-base.ts" >"$W/ap/x" && mv "$W/ap/x" "$W/ap/ap-base.ts"
	nx apply --approval "$a" --tenant ap
	nx get workload api --tenant ap --field image
	i=$OUT
	nx get workload web --tenant ap --field memory
	[ "$i" = busybox:base ] && [ "$OUT" = 536870912 ] && held approval-file "the base file changed after the layer was approved: the approval applied what was approved (api busybox:base, web 512Mi) without reading either file" || broken approval-file "api $i, web memory $OUT"
fi
if wants approval-store; then
	mkdir -p "$W/ap2"
	cp $S/ap-base.ts $S/ap-layer.ts "$W/ap2/"
	nx apply -f "$W/ap2/ap-base.ts" --tenant ap2
	nx approve -f "$W/ap2/ap-layer.ts" --tenant ap2
	a=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
	sed 's/busybox:base/busybox:CHANGED-AND-APPLIED/' "$W/ap2/ap-base.ts" >"$W/ap2/x" && mv "$W/ap2/x" "$W/ap2/ap-base.ts"
	nx apply -f "$W/ap2/ap-base.ts" --tenant ap2
	nx apply --approval "$a" --tenant ap2
	r=$OUT
	c=$CODE
	nx get workload api --tenant ap2 --field image
	[ "$c" = 2 ] && case $r in *P0702*) true ;; *) false ;; esac && [ "$OUT" = busybox:CHANGED-AND-APPLIED ] &&
		held approval-store "the base was changed and applied after the layer's approval: the approval, which carries the base's old puts, is refused P0702 and reverts nothing" ||
		broken approval-store "exit $c, api now $OUT: $(say "$r" | head -2)"
fi

# ---- 7. neighbours of the slice's fix for throw-null
if wants throw-neighbours; then
	bad=""
	for c in "throw-undef.ts:2" "throw-null-import.ts:throw-null-lib.ts:3" "throw-null-fn.ts:2" "throw-null-multi.ts:4" "throw-zero.ts:2"; do
		f=${c%%:*}
		rest=${c#*:}
		case $rest in *:*) at="${rest%%:*}:${rest#*:}" ;; *) at="$f:$rest" ;; esac
		nx plan -f $S/$f --tenant demo
		has "--> $S/$at" || bad="$bad [$f: $(first '\-\->|error')]"
	done
	[ -z "$bad" ] && held throw-neighbours "throw undefined, throw null at the end of an imported file, inside a function, after a statement of several lines, and throw 0: each names its file and line" || broken throw-neighbours "$bad"
fi

# ---- 6. timing (opt-in)
listleft() { # processes and folders the stage script left
	local p
	p=$(ps -axo pid=,command= | grep -E "$1" | grep -v grep | awk '{print $1}' | tr '\n' ' ')
	say "processes: ${p:-none}; folders: $(ls -d "$2"/stage5.* "$2"/stage5-try.* 2>/dev/null | tr '\n' ' ')"
}
if optin timing-load; then
	if [ -z "${TSC:-}" ]; then T5=""; else T5=$TSC; fi
	n=$(sysctl -n hw.ncpu 2>/dev/null || nproc)
	pids=""
	for _ in $(seq "$n"); do (end=$((SECONDS + 100)); while [ $SECONDS -lt $end ]; do :; done) & pids="$pids $!"; done
	t0=$SECONDS
	o=$(cd "$FB" && TSC=$T5 NEXTGEN=$BIN STEPS="1 2" nice -n 10 scripts/stage5.sh 2>&1)
	c=$?
	kill $pids 2>/dev/null
	wait $pids 2>/dev/null
	[ "$c" = 0 ] && held timing-load "steps 1 and 2 passed in $((SECONDS - t0)) s with $n busy loops on $n cores" || broken timing-load "exit $c after $((SECONDS - t0)) s: $(say "$o" | grep FAIL | head -1 | cut -c1-200)"
fi
# timing-int: SIGINT to the script's process group, as Ctrl-C at a terminal sends it.
# timing-kill: SIGKILL to the script's shell alone, as when its terminal or parent dies.
for sig in int kill; do
	optin "timing-$sig" || continue
	TD=$W/t-$sig
	mkdir -p "$TD"
	set -m
	(cd "$FB" && TMPDIR=$TD NEXTGEN=$BIN STEPS="1 2" exec scripts/stage5.sh >"$TD/log" 2>&1) &
	sp=$!
	set +m
	i=0
	until grep -q '^== 2.4' "$TD/log" 2>/dev/null; do i=$((i + 1)); [ $i -gt 600 ] && break; sleep 0.1; done
	sleep 2
	if [ $sig = int ]; then kill -INT -- -"$sp"; else kill -KILL "$sp"; fi
	wait "$sp" 2>/dev/null
	sleep 3
	left=$(listleft "$TD/" "$TD")
	case $left in "processes: none; folders: ") held "timing-$sig" "SIG$(say $sig | tr a-z A-Z) during 2.4: nothing left" ;; *) broken "timing-$sig" "SIG$(say $sig | tr a-z A-Z) during 2.4 left $left" ;; esac
	ps -axo pid=,command= | grep -E "$TD/" | grep -v grep | awk '{print $1}' | xargs kill -9 2>/dev/null
done
if optin timing-try-kill; then
	say "NOTE    timing-try-kill: run by hand (it builds bin/nextgen in the worktree); see the report"
fi
say "done; work directory $W$([ -n "$MADE" ] && say ' (removed)')"
