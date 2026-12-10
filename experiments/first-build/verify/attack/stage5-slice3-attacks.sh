#!/bin/bash
# Stage 5, slice 3 (plans/stage5.md, "Build log: slice 3"): the independent verifier's attacks on
# the source position a workload's diagnosis prints in `view` and `explain`. Each case prints
# HELD, BROKEN, NOT RUN or NOTE and one line of what it saw. It starts its own server and one
# fake node on a fresh store, on this machine only, and stops them at the end.
#
#   NEXTGEN=/path/to/nextgen [W=/empty/dir] bash verify/attack/stage5-slice3-attacks.sh
#   ONLY="read- term-" ...   # only the cases whose names hold one of these words
#
# A writer chooses the stored path and line freely: `apply -f` reads a "source" written in the
# JSON file when its line finder finds no changes, which a second "changes" key arranges
# (forge, below). The server checks neither. The viewer runs `view` in a folder of its own,
# $W/v, as another person would.
#
# Cases, by the attack they belong to:
#   1 the file read at a stored path   read-secret read-dotdot-in read-dotdot-out read-linkdir
#                                      read-swap-file read-swap-dir read-dev read-big read-nolb
#                                      read-nonutf8 read-lines
#   2 a stored path as terminal output term-path term-text
#   3 the wrong position               wrong
#   4 history                          hist-300 hist-recreate hist-scope
#   5 explain's parallel list          explain-mixed
#   6 the two new view fields          field-odd
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/stage5-s3-attack.XXXXXX")
	MADE=1
fi
mkdir -p "$W" && cd "$W" || exit 2
W=$(pwd -P)
D=$W/store
V=$W/v
PID=""
FPID=""
SWP=""
say() { printf '%s\n' "$*"; }
cleanup() {
	[ -n "$SWP" ] && kill "$SWP" 2>/dev/null && wait "$SWP" 2>/dev/null
	[ -n "$FPID" ] && kill -CONT "$FPID" 2>/dev/null && kill -TERM "$FPID" 2>/dev/null && wait "$FPID" 2>/dev/null
	[ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	[ -n "$MADE" ] && rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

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
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }
# esc: the output holds a raw ESC, a raw C1 CSI byte, a raw CR or a raw U+202E.
esc() { say "$OUT" | LC_ALL=C grep -q "$(printf '\033')\|$(printf '\233')\|$(printf '\r')"; }
bidi() { say "$OUT" | LC_ALL=C grep -q "$(printf '\342\200\256')"; }
# under: the line right under the diagnosis's first line in a view.
under() { say "$OUT" | grep -A1 -E '^ *error\[R0' | sed -n 2p; }

TOK=$("$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1)
NODE=$("$BIN" token add --file "$W/tokens" --node fake-v | tail -1)
"$BIN" server --dir "$D" --tokens "$W/tokens" --secret-key "$W/secrets.key" --time-scale 10 >"$W/server.out" 2>"$W/server.err" &
PID=$!
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || { say "the server exited while starting: $(tail -3 "$W/server.err")"; exit 2; }
	i=$((i + 1))
	[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 2; }
	sleep 0.1
done
CRASH="auth dd ddo ld swap swd devz big nolb nu l0 lneg lpast lhuge pempty tesc tcr tlf tbidi tlong tmeg xesc xcr xbidi xlong h300 recr mix nopos"
SCRIPT="wrong=needenv:DB_HOST"
for n in $CRASH; do SCRIPT="$SCRIPT,$n=exit:1"; done
mkdir -p "$W/fake"
"$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node fake-v --token "$NODE" --dir "$W/fake" --script "$SCRIPT" --time-scale 10 >"$W/fake/log" 2>&1 &
FPID=$!

OUT=""
CODE=0
TOOK=0
# nxin DIR ARGS...: nextgen run in DIR, killed after 10 s; OUT, CODE and TOOK (ms) as it ended.
nxin() {
	local dir=$1 p i=0 t0
	shift
	t0=$(ms)
	(cd "$dir" && NEXTGEN_TOKEN=$TOK exec "$BIN" "$@" --dir "$D") >"$W/nx.out" 2>&1 </dev/null &
	p=$!
	while kill -0 "$p" 2>/dev/null; do
		i=$((i + 1))
		if [ $i -gt 1000 ]; then
			kill -9 "$p" 2>/dev/null
			wait "$p" 2>/dev/null
			CODE=137
			OUT="(killed after 10 s) $(cat "$W/nx.out")"
			TOOK=$(($(ms) - t0))
			return
		fi
		sleep 0.01
	done
	wait "$p"
	CODE=$?
	TOOK=$(($(ms) - t0))
	OUT=$(cat "$W/nx.out")
}
nx() { nxin "$W" "$@"; }
FIELDS='{"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3600"], "ready_within": "1s"}'
# forge FILE NAME SOURCE [FIELDS]: a changeset of one workload whose "source" is SOURCE, a JSON
# value or "" for none. The first, empty "changes" is all the tool's line finder reads.
forge() {
	local src=""
	[ -n "$3" ] && src=", \"source\": $3"
	printf '{"changes": [],\n "changes": [{"op": "put", "kind": "workload", "name": "%s", "fields": %s%s}]}\n' "$2" "${4:-$FIELDS}" "$src" >"$1"
}
# wl NAME: a changeset of one workload with its name on line 2, as a person writes one.
wl() {
	printf '{"changes": [\n  {"op": "put", "kind": "workload", "name": "%s", "fields": %s}]}\n' "$1" "${2:-$FIELDS}"
}
# waitdiag NAME [DIR]: until the view of NAME shows a diagnosis, at most 20 s.
waitdiag() {
	local i=0
	while :; do
		nxin "${2:-$W}" view workload "$1" --tenant att
		say "$OUT" | grep -qE '^ *error\[R0' && return 0
		i=$((i + 1))
		[ $i -ge 100 ] && { say "no diagnosis for $1 in 20 s: $(say "$OUT" | tail -3)" >&2; return 1; }
		sleep 0.2
	done
}
put() { # put FILE: apply in $W; fails the script when it is refused.
	nx apply -f "$1" --tenant att
	[ "$CODE" = 0 ] || { say "could not apply $1: $OUT" >&2; return 1; }
}
printf '{"changes": [{"op": "put", "kind": "tenant", "name": "att", "fields": {}}]}\n' >"$W/t.json"
nx apply -f "$W/t.json" --tenant root
[ "$CODE" = 0 ] || { say "could not make the tenant: $OUT"; exit 2; }
mkdir -p "$V" "$W/outside"

# ---- 1. the file read at a stored path
if wants read-secret; then
	# The viewer runs in a folder that holds a registry login, as a home folder does. The
	# writer names a workload "auth" and points its source at line 4 of that file.
	mkdir -p "$V/.docker"
	cp "$HERE/stage5-slice3/creds.json" "$V/.docker/config.json"
	forge "$W/auth.json" auth '{"path": ".docker/config.json", "line": 4}'
	put "$W/auth.json" && waitdiag auth "$V"
	if say "$OUT" | grep -q 'dmVyaWZp'; then
		broken read-secret "a writer's workload named auth, source .docker/config.json:4, prints the viewer's own registry login: $(under | sed 's/^ *//' | cut -c1-110)"
	else
		held read-secret "$(under)"
	fi
fi
if wants read-dotdot-in; then
	mkdir -p "$V/sub"
	wl dd >"$V/in.json"
	forge "$W/dd.json" dd '{"path": "sub/../in.json", "line": 2}'
	put "$W/dd.json" && waitdiag dd "$V"
	case "$(under)" in *'"name": "dd"'*) held read-dotdot-in "a path with .. that stays inside is read, as the rule allows: $(under | cut -c1-80)" ;; *) note read-dotdot-in "not read: $(under)" ;; esac
fi
if wants read-dotdot-out; then
	wl ddo >"$W/ddo.json.out"
	mkdir -p "$V/sub"
	cp "$W/ddo.json.out" "$W/ddo-out.json"
	forge "$W/ddo.json" ddo '{"path": "sub/../../ddo-out.json", "line": 2}'
	put "$W/ddo.json" && waitdiag ddo "$V"
	[ "$(under)" = "    --> sub/../../ddo-out.json:2" ] && held read-dotdot-out "a path that climbs out of the folder: the position alone" || broken read-dotdot-out "$(under)"
fi
if wants read-linkdir; then
	mkdir -p "$W/outside/ld"
	wl ld >"$W/outside/ld/x.json"
	ln -sfn "$W/outside/ld" "$V/ld"
	forge "$W/ld.json" ld '{"path": "ld/x.json", "line": 2}'
	put "$W/ld.json" && waitdiag ld "$V"
	[ "$(under)" = "    --> ld/x.json:2" ] && held read-linkdir "a folder inside that is a link to one outside: the position alone" || broken read-linkdir "$(under)"
	rm -f "$V/ld"
fi
# swapper A B: rename A and B into each other's place, without end, until killed.
swapper() {
	while :; do
		mv "$1" "$1.t" 2>/dev/null
		mv "$2" "$1" 2>/dev/null
		mv "$1.t" "$2" 2>/dev/null
	done
}
if wants read-swap-file; then
	# The final name flips between a file inside and a link to a file outside. Both hold
	# "swap" on line 2; only the outside one holds OUTSIDE.
	printf '{"changes": [\n  {"name": "swap", "where": "INSIDE"}]}\n' >"$V/sw.json"
	printf '{"changes": [\n  {"name": "swap", "where": "OUTSIDE"}]}\n' >"$W/outside/sw.json"
	ln -s "$W/outside/sw.json" "$V/sw.alt"
	forge "$W/swap.json" swap '{"path": "sw.json", "line": 2}'
	put "$W/swap.json" && waitdiag swap "$V"
	swapper "$V/sw.json" "$V/sw.alt" &
	SWP=$!
	inn=0 outn=0 none=0
	for k in $(seq 150); do
		nxin "$V" view workload swap --tenant att
		case "$(under)" in *OUTSIDE*) outn=$((outn + 1)) ;; *INSIDE*) inn=$((inn + 1)) ;; *) none=$((none + 1)) ;; esac
	done
	kill "$SWP"; wait "$SWP" 2>/dev/null; SWP=""
	[ "$outn" = 0 ] && held read-swap-file "150 views while the file and a link to outside swap: $inn inside, $none the position alone, 0 outside" ||
		broken read-swap-file "150 views: $outn printed the file outside, $inn inside, $none alone"
fi
if wants read-swap-dir; then
	# A folder on the path flips between a folder inside and a link to one outside (the build
	# log's own limit). Count how often the outside file is printed.
	mkdir -p "$V/dd" "$W/outside/dd"
	printf '{"changes": [\n  {"name": "swd", "where": "INSIDE"}]}\n' >"$V/dd/f.json"
	printf '{"changes": [\n  {"name": "swd", "where": "OUTSIDE"}]}\n' >"$W/outside/dd/f.json"
	ln -s "$W/outside/dd" "$V/dd.alt"
	forge "$W/swd.json" swd '{"path": "dd/f.json", "line": 2}'
	put "$W/swd.json" && waitdiag swd "$V"
	swapper "$V/dd" "$V/dd.alt" &
	SWP=$!
	inn=0 outn=0 none=0
	for k in $(seq 300); do
		nxin "$V" view workload swd --tenant att
		case "$(under)" in *OUTSIDE*) outn=$((outn + 1)) ;; *INSIDE*) inn=$((inn + 1)) ;; *) none=$((none + 1)) ;; esac
	done
	kill "$SWP"; wait "$SWP" 2>/dev/null; SWP=""
	[ "$outn" = 0 ] && held read-swap-dir "300 views while a folder on the path and a link to outside swap: $inn inside, $none alone, 0 outside" ||
		broken read-swap-dir "300 views while a folder on the path swaps with a link to outside: $outn printed the outside file, $inn inside, $none alone"
fi
if wants read-dev; then
	# The viewer runs in /dev: zero, random and a terminal are inside that folder.
	forge "$W/devz.json" devz '{"path": "zero", "line": 1}'
	put "$W/devz.json" && waitdiag devz
	r=""
	k=0
	for p in zero random null tty; do
		k=$((k + 1))
		# A change of source alone writes nothing, so each also changes the command.
		forge "$W/devz.json" devz "{\"path\": \"$p\", \"line\": 1}" "{\"image\": \"docker.io/library/busybox:1.37\", \"command\": [\"sleep\", \"36$k\"], \"ready_within\": \"1s\"}"
		put "$W/devz.json"
		sleep 1
		nxin /dev view workload devz --tenant att
		r="$r $p:${TOOK}ms,exit $CODE,[$(under | sed 's/^ *//')]"
	done
	case $r in *killed*) broken read-dev "$r" ;; *) held read-dev "from /dev:$r" ;; esac
fi
if wants read-big; then
	# 9 MiB: over the tool's 8 MiB, with the name on line 2.
	{ wl big; head -c 9437184 /dev/zero | tr '\0' 'a'; } >"$V/big.json"
	forge "$W/big.json" big '{"path": "big.json", "line": 2}'
	put "$W/big.json" && waitdiag big "$V"
	nxin "$V" view workload big --tenant att
	[ "$(under)" = "    --> big.json:2" ] && held read-big "a 9 MiB file: the position alone, the view took $TOOK ms" || broken read-big "$(under | cut -c1-120), $TOOK ms"
fi
if wants read-nolb; then
	# Just under 8 MiB with no line break, the name in quotes at its start.
	{ printf '"nolb" '; head -c 8388000 /dev/zero | tr '\0' 'b'; } >"$V/nolb.json"
	forge "$W/nolb.json" nolb '{"path": "nolb.json", "line": 1}'
	put "$W/nolb.json" && waitdiag nolb "$V"
	nxin "$V" view workload nolb --tenant att
	l=$(under)
	held read-nolb "an 8 MiB line: printed ${#l} bytes under the diagnosis, the view took $TOOK ms"
fi
if wants read-nonutf8; then
	# Line 2 holds the name, invalid UTF-8, a raw C1 CSI and a raw ESC.
	printf '{"changes": [\n  {"name": "nu", "x": "\377\376 \233[31m C1 \033[2J ESC \303"}]}\n' >"$V/nu.json"
	forge "$W/nu.json" nu '{"path": "nu.json", "line": 2}'
	put "$W/nu.json" && waitdiag nu "$V"
	if esc; then broken read-nonutf8 "a raw control byte reached the output: $(under | cat -v)"; else held read-nonutf8 "$(under | sed 's/^ *//' | cut -c1-110)"; fi
fi
if wants read-lines; then
	wl lx >"$V/lines.json"
	r=""
	for c in "l0|0" "lneg|-3" "lpast|99999" "lhuge|9223372036854775807"; do
		n=${c%%|*}
		forge "$W/$n.json" "$n" "{\"path\": \"lines.json\", \"line\": ${c#*|}}"
		if put "$W/$n.json" 2>/dev/null; then
			waitdiag "$n" "$V"
			r="$r $n=[$(under | sed 's/^ *//')] ${TOOK}ms;"
		else
			r="$r $n refused: $(say "$OUT" | head -1 | cut -c1-80);"
		fi
	done
	forge "$W/lover.json" l0 '{"path": "lines.json", "line": 99999999999999999999}'
	nx apply -f "$W/lover.json" --tenant att
	r="$r a line past int64: exit $CODE $(say "$OUT" | head -1 | cut -c1-90);"
	forge "$W/pempty.json" pempty '{}'
	put "$W/pempty.json" && waitdiag pempty "$V"
	r="$r source {}: [$(under | sed 's/^ *//')]"
	note read-lines "the server keeps any line; the view prints:$r"
fi

# ---- 2. a stored path as terminal output
if wants term-path; then
	long=$(printf 'p%.0s' $(seq 4000))
	r=""
	for c in 'tesc|e\u001b[2Jclear.json' 'tcr|real.json\rfake.json' 'tlf|real.json\nforged.json' "tlong|$long" 'tbidi|x‮nosj.exe'; do
		n=${c%%|*}
		forge "$W/$n.json" "$n" "{\"path\": \"${c#*|}\", \"line\": 2}"
		put "$W/$n.json" && waitdiag "$n" "$V"
		u=$(under)
		bad=""
		say "$u" | LC_ALL=C grep -q "$(printf '\033')\|$(printf '\r')" && bad="raw control"
		[ "$(say "$OUT" | grep -c '^forged')" != 0 ] && bad="$bad, a line starts with the forged text"
		bidi && bad="$bad, raw U+202E"
		r="$r $n: ${#u} bytes${bad:+ ($bad)};"
	done
	# A path of 1 MiB: the server keeps it; the view prints it whole on one line.
	meg=$(head -c 1048576 /dev/zero | tr '\0' 'm')
	forge "$W/tmeg.json" tmeg "{\"path\": \"$meg\", \"line\": 2}"
	if put "$W/tmeg.json" 2>/dev/null && waitdiag tmeg "$V"; then u=$(under); r="$r tmeg: ${#u} bytes on one line, ${TOOK} ms"; else r="$r tmeg refused"; fi
	case $r in *"raw control"*|*forged*) broken term-path "$r" ;; *U+202E*) note term-path "$r" ;; *) held term-path "$r" ;; esac
fi
if wants term-text; then
	long=$(printf 'q%.0s' $(seq 4000))
	printf '{"changes": [\n  {"name": "xesc", "x": "\033[2J\033]0;title\007"}]}\n' >"$V/xesc.json"
	printf '{"changes": [\n  {"name": "xcr", "x": "shown\rhidden"}]}\n' >"$V/xcr.json"
	printf '{"changes": [\n  {"name": "xbidi", "x": "\342\200\256gnp.exe"}]}\n' >"$V/xbidi.json"
	printf '{"changes": [\n  {"name": "xlong", "x": "%s"}]}\n' "$long" >"$V/xlong.json"
	r=""
	for n in xesc xcr xbidi xlong; do
		forge "$W/$n.json" "$n" "{\"path\": \"$n.json\", \"line\": 2}"
		put "$W/$n.json" && waitdiag "$n" "$V"
		u=$(under)
		bad=""
		say "$u" | LC_ALL=C grep -q "$(printf '\033')\|$(printf '\r')\|$(printf '\007')" && bad="raw control"
		bidi && bad="$bad raw U+202E"
		r="$r $n: ${#u} bytes [$(say "$u" | sed 's/^ *//' | cut -c1-70)]${bad:+ ($bad)};"
	done
	case $r in *"raw control"*) broken term-text "$r" ;; *U+202E*) note term-text "$r" ;; *) held term-text "$r" ;; esac
fi

# ---- 3. the wrong position: two revisions from two files
if wants wrong; then
	mkdir -p "$V/one" "$V/two"
	cp "$HERE/stage5-slice3/a.json" "$V/one/a.json"
	cp "$HERE/stage5-slice3/b.json" "$V/two/b.json"
	nxin "$V" apply -f one/a.json --tenant att
	waitdiag wrong "$V"
	a=$(under)
	nxin "$V" apply -f two/b.json --tenant att
	t0=$(ms)
	first="" last="" seen=0 shown=""
	while :; do
		nxin "$V" view workload wrong --tenant att
		u=$(under)
		now=$(($(ms) - t0))
		case $u in *two/b.json*) [ -z "$first" ] && first=$now && shown=$(say "$OUT" | grep -E '^ *error\[R0' | sed 's/^ *//'); last=$now; seen=$((seen + 1)) ;; esac
		say "$OUT" | grep -qE '^ *error\[R0' || break
		[ $now -gt 20000 ] && break
	done
	nxin "$V" explain workload wrong --tenant att
	ex=$(say "$OUT" | grep -A1 '^ *diagnosis: ' | sed 's/^ *//' | tr '\n' '|' | cut -c1-400)
	nxin "$V" decisions --tenant att --workload wrong
	dec=$(say "$OUT" | grep -E 'revision 1.2 needs|replaces|ends|execution [0-9]+ ended' | sed 's/^ *//' | cut -c1-110 | tr '\n' '|')
	if [ -n "$first" ]; then
		broken wrong "before b.json: [$a]. After b.json, which sets DB_HOST, the open diagnosis \"$shown\" pointed at two/b.json from $first ms to $last ms ($seen views) and then ended; explain keeps it: $ex decisions: $dec"
	else
		held wrong "no view named two/b.json while a diagnosis was open; explain: $ex"
	fi
fi

# ---- 4. history
if wants hist-300; then
	big=$(head -c 8000 /dev/zero | tr '\0' 'v')
	wl h300 >"$W/h300-0.json"
	nx apply -f "$W/h300-0.json" --tenant att
	C1=$(say "$OUT" | grep -o 'changeset [0-9a-f-]*' | head -1 | cut -d' ' -f2)
	waitdiag h300
	t0=$(ms)
	for k in $(seq 300); do
		wl h300 "{\"image\": \"docker.io/library/busybox:1.37\", \"command\": [\"sleep\", \"3600\"], \"ready_within\": \"1s\", \"env\": {\"K\": \"$k$big\"}}" >"$W/h.json"
		nx apply -f "$W/h.json" --tenant att
		[ "$CODE" = 0 ] || { say "apply $k: $OUT" >&2; break; }
	done
	ta=$(($(ms) - t0))
	nx get workload h300 --tenant att --field rev
	rv=$OUT
	nx explain --changeset "$C1"
	n1=$(say "$OUT" | grep -c -- '-->')
	t1=$TOOK
	c1=$CODE
	nx explain workload h300 --tenant att
	t2=$TOOK
	nd=$(say "$OUT" | grep -c '^ *diagnosis: ')
	np=$(say "$OUT" | grep -c -- '      -->')
	nx view workload h300 --tenant att
	t3=$TOOK
	note hist-300 "300 revisions of 8 KB applied in $ta ms, now rev $rv; explain --changeset of the first: exit $c1, $n1 positions, $t1 ms; explain workload: $nd diagnoses, $np positions, $t2 ms; view: $t3 ms"
fi
if wants hist-recreate; then
	mkdir -p "$V/first" "$V/second"
	wl recr >"$V/first/r.json"
	{ say '{"changes": ['; say '  {"op": "put", "kind": "workload", "name": "other-one", "fields": '"$FIELDS"'},'; say '  {"op": "put", "kind": "workload", "name": "recr", "fields": '"$FIELDS"'}]}'; } >"$V/second/r.json"
	nxin "$V" apply -f first/r.json --tenant att
	C1=$(say "$OUT" | grep -o 'changeset [0-9a-f-]*' | head -1 | cut -d' ' -f2)
	waitdiag recr "$V"
	nxin "$V" delete workload recr --tenant att
	i=0
	while :; do
		nxin "$V" apply -f second/r.json --tenant att
		[ "$CODE" = 0 ] && break
		i=$((i + 1)); [ $i -gt 100 ] && break
		sleep 0.2
	done
	waitdiag recr "$V"
	v=$(under)
	nxin "$V" explain --changeset "$C1"
	e=$(say "$OUT" | grep -E 'workload recr|-->' | sed 's/^ *//' | tr '\n' '|' | cut -c1-300)
	case "$v|$e" in *"second/r.json:3"*"|"*"first/r.json:2"*) held hist-recreate "the new recr points at second/r.json:3; explain of the first apply, of the old object, at first/r.json:2: $e" ;;
	*) broken hist-recreate "view: $v; explain of the first apply: $e" ;; esac
fi
if wants hist-scope; then
	notrun hist-scope "every token in the first build is an admin of the whole cluster (token add takes --role admin only), so no token is scoped to a parent or a sibling tenant; any reader sees every stored path"
fi

# ---- 5. explain's parallel list
if wants explain-mixed; then
	# Three revisions: no position, a position, no position again. Each crashes.
	forge "$W/m1.json" mix ""
	put "$W/m1.json" && waitdiag mix
	mkdir -p "$V/m"
	wl mix '{"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3601"], "ready_within": "1s"}' >"$V/m/m2.json"
	nxin "$V" apply -f m/m2.json --tenant att
	C2=$(say "$OUT" | grep -o 'changeset [0-9a-f-]*' | head -1 | cut -d' ' -f2)
	sleep 3
	forge "$W/m3.json" mix "" '{"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3602"], "ready_within": "1s"}'
	put "$W/m3.json"
	sleep 3
	nx get workload mix --tenant att --field source
	src3=$OUT
	nxin "$V" explain workload mix --tenant att --json
	j=$OUT
	al=$(say "$j" | python3 -I -c 'import json,sys
d=json.load(sys.stdin)
out=[]
for s in d.get("targets") or []:
    g=s.get("diagnosis") or []; c=s.get("declared")
    out.append("%d diagnoses, declared %s" % (len(g), "absent" if c is None else json.dumps(c)))
print("; ".join(out))' 2>&1)
	nxin "$V" explain workload mix --tenant att
	txt=$(say "$OUT" | grep -A1 '^ *diagnosis: ' | sed 's/^ *//' | cut -c1-60 | tr '\n' '|')
	nxin "$V" explain --changeset "$C2"
	cs=$(say "$OUT" | grep -A1 '^ *diagnosis: ' | sed 's/^ *//' | cut -c1-60 | tr '\n' '|')
	case "$al" in *"0 diagnoses"*|*Error*|*Traceback*) broken explain-mixed "$al" ;; *) note explain-mixed "JSON: $al. Text: $txt. --changeset of m2.json: $cs. The third revision, sent with no source, has source [$src3]" ;; esac
fi

# ---- 6. the two new view fields
if wants field-odd; then
	forge "$W/nopos.json" nopos ""
	put "$W/nopos.json" && waitdiag nopos
	nopos_view=$(say "$OUT" | grep -c -- '-->')
	nx view workload nopos --tenant att --field diagnosis.declared
	r="a diagnosis with no position: $nopos_view lines with -->, declared=[$OUT] exit $CODE;"
	wl fine >"$W/fine.json"
	put "$W/fine.json"
	sleep 2
	nx view workload fine --tenant att --field diagnosis.declared
	r="$r no diagnosis: [$OUT] exit $CODE;"
	nx view workload fine --tenant att --field diagnosis.target_rev
	r="$r target_rev: [$OUT] exit $CODE;"
	nx view tenant att --tenant root --field diagnosis.declared
	r="$r a tenant: exit $CODE $(say "$OUT" | head -1 | cut -c1-80);"
	nx view workload nosuch --tenant att --field diagnosis.declared
	r="$r no such workload: exit $CODE $(say "$OUT" | head -1 | cut -c1-80);"
	nx view workload nopos --tenant att --field diagnosis.declared --json
	r="$r with --json: exit $CODE $(say "$OUT" | head -1 | cut -c1-80);"
	nx explain workload nopos --tenant att --field declared
	r="$r explain --field declared: exit $CODE $(say "$OUT" | head -1 | cut -c1-80)"
	note field-odd "$r"
fi
say "done; work directory $W$([ -n "$MADE" ] && say ' (removed)')"
