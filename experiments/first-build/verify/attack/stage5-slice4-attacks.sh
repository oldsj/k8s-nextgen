#!/bin/bash
# Stage 5, slice 4 (plans/stage5.md, "Slice 4: budgets, in a separate process"): the independent
# verifier's attacks on the evaluating process and its budget. Each case prints HELD, BROKEN,
# NOT RUN or NOTE and one line of what it saw, with the values it measured. It starts its own
# server on a fresh store, on this machine only, and stops it at the end.
#
#   NEXTGEN=/path/to/nextgen [FAKE=/path/to/nextgen-fake] [W=/empty/dir] bash verify/attack/stage5-slice4-attacks.sh
#   ONLY="mem- end-" ...   # only the cases whose names hold one of these words
#
# The hostile files allocate memory on purpose. They run one at a time, always under the
# default limits or lower ones, and a case is killed here when one process passes 4 GiB
# resident. Check free memory before a whole run.
#
# FAKE is a second binary whose evaluating process is the stand-in of
# stage5-slice4/fakechild.go.txt. Without FAKE the script builds it with `go build -overlay`,
# which changes no file of the tree; with neither, the end- and race cases print NOT RUN.
# The cg- cases need Linux as root with cgroup v2, and make and remove only
# /sys/fs/cgroup/nextgen-eval; elsewhere they print NOT RUN.
#
# Cases, by the attack they belong to:
#   1 escaping the budget     mem-* time-* depth-* gen-*
#   2 the child as a process  proc-inherit proc-token proc-globals proc-reach proc-dynimport
#                             proc-fifo proc-entry-fifo proc-zero proc-sparse proc-files
#                             proc-loop proc-grow proc-nospawn req-64k
#   3 endings and races       end-* sigchild-* race
#   4 the tool's own signals  tool-INT tool-TERM tool-HUP tool-QUIT tool-KILL tool-stop child-stop
#   5 the cgroup              cg-values cg-left cg-many cg-nonroot cg-foreign cg-tiny
#   6 the flags               flag-values flag-json flag-approve
#   7 honest refusals         honest-time honest-churn honest-small bench-demo
#   8 the earlier lows        low-*
#   B the server's own limit  server-limit
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
FAKE=${FAKE:-}
case $FAKE in "" | /*) ;; *) FAKE=$PWD/$FAKE ;; esac
OS=$(uname -s)
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/stage5-s4-attack.XXXXXX")
	MADE=1
fi
mkdir -p "$W" && cd "$W" || exit 2
W=$(pwd -P)
D=$W/store
PID=""
EV=/sys/fs/cgroup/nextgen-eval
EVMADE=""
say() { printf '%s\n' "$*"; }
cgok() { [ "$OS" = Linux ] && [ "$(id -u)" = 0 ] && [ -f /sys/fs/cgroup/cgroup.controllers ]; }
cgok && [ ! -d $EV ] && EVMADE=1
cleanup() {
	[ -n "${GUARD:-}" ] && kill "$GUARD" 2>/dev/null
	[ -n "$PID" ] && kill -TERM "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
	if [ -n "$EVMADE" ] && [ -d $EV ]; then
		find $EV -mindepth 1 -maxdepth 1 -type d -exec rmdir {} \; 2>/dev/null
		rmdir $EV 2>/dev/null
	fi
	[ -n "$MADE" ] && rm -rf "$W"
}
trap cleanup EXIT
trap 'exit 1' INT TERM HUP

# now: milliseconds on the clock. GNU date has them; a Mac's date does not, and its perl does.
case $(date +%s%3N 2>/dev/null) in
*[!0-9]* | "") now() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; } ;;
*) now() { date +%s%3N; } ;;
esac
case $(now 2>/dev/null) in *[!0-9]* | "") say "no clock in milliseconds here: neither GNU date nor perl's Time::HiRes"; exit 2 ;; esac
# cgs: the child cgroups under the evaluations' parent, one name a line.
cgs() { find $EV -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sed 's|.*/||' | sort; }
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
anywants() {
	[ -z "${ONLY:-}" ] && return 0
	local w
	for w in $ONLY; do case $w in "$1"* | *"$1"*) return 0 ;; esac; case $1 in *"$w"*) return 0 ;; esac; done
	return 1
}

OUT=""
CODE=0
MS=0
NREF=0
SAME=1
TOGETHER="?"
RSS="?"
TOK=""
nx() {
	OUT=$(NEXTGEN_TOKEN=$TOK "$BIN" "$@" --dir "$D" 2>&1 </dev/null)
	CODE=$?
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
first() { say "$OUT" | grep -E "${1:-.}" | head -1 | cut -c1-220; }
code() { say "$OUT" | sed -n 's/^error\[\([A-Z0-9]*\)\].*/\1/p' | head -1; }
under() { say "$OUT" | grep -E '^  stage ' | head -1 | cut -c3-220; }
last() { nx status --field last; say "$OUT"; }
evals() { ps -axo pid=,ppid=,command= | awk -v p="$1" '$2 == p && / evaluate --child$/ { print $1 }'; }
childof() { # the evaluating process under tool $1, waited for up to 5 s
	local c="" i=0
	while [ -z "$c" ] && [ $i -lt 100 ]; do
		c=$(evals "$1")
		[ -n "$c" ] || sleep 0.05
		i=$((i + 1))
	done
	say "$c"
}
gone() { # ms until process $1 is gone, or "alive" after $2 ms
	local t0
	t0=$(now)
	while kill -0 "$1" 2>/dev/null; do
		[ $(($(now) - t0)) -gt "$2" ] && { say alive; return; }
		sleep 0.02
	done
	say $(($(now) - t0))
}
# stop TOOL FILE ARGS...: apply FILE as the owner with TOOL. OUT, CODE, MS, the number of
# refusals in NREF, SAME=1 when the store's last index did not move, and on a Mac TOGETHER,
# the larger of the tool's and the evaluating process's peak resident memory, in MiB.
stop() {
	local tool=$1 f=$2 at t0
	shift 2
	at=$(last)
	rm -f "$W/trace.json" "$W/time.tool"
	t0=$(now)
	if [ "$OS" = Darwin ]; then
		OUT=$(NEXTGEN_EVAL_TRACE=$W/trace.json NEXTGEN_TOKEN=$TOK /usr/bin/time -l -o "$W/time.tool" "$tool" apply -f "$f" --tenant demo "$@" --dir "$D" 2>&1 </dev/null)
		CODE=$?
		TOGETHER=$(awk '/maximum resident set size/ { printf "%d", $1 / 1048576 }' "$W/time.tool" 2>/dev/null)
	else
		OUT=$(NEXTGEN_EVAL_TRACE=$W/trace.json NEXTGEN_TOKEN=$TOK "$tool" apply -f "$f" --tenant demo "$@" --dir "$D" 2>&1 </dev/null)
		CODE=$?
		TOGETHER="?"
	fi
	MS=$(($(now) - t0))
	local res=$OUT c=$CODE
	[ "$(last)" = "$at" ] && SAME=1 || SAME=0
	OUT=$res
	CODE=$c
	NREF=$(say "$OUT" | grep -c '^error\[')
}
# alone: the evaluating process of the last stop, run again by itself from the traced request,
# on a Mac under /usr/bin/time: RSS is its peak resident memory in MiB. On Linux under a cgroup
# RSS is the peak the refusal printed. The process is killed here past 4 GiB resident.
alone() {
	RSS="?"
	if [ "$OS" != Darwin ]; then
		RSS=$(say "$OUT" | sed -n 's/.*measured peak \([0-9.]*\) MiB.*/\1/p' | head -1)
		[ -n "$RSS" ] || RSS="?"
		return
	fi
	[ -s "$W/trace.json" ] || return
	local req tp c r
	req=$(awk '/"request": /{ p = 1; sub(/.*"request": /, "") } p' "$W/trace.json" | sed '$d' | tr -d '\n')
	# The request goes through a FIFO this script keeps open, as the tool keeps the child's
	# standard input open: its end would tell the child that the tool is gone.
	rm -f "$W/req.fifo"
	mkfifo "$W/req.fifo"
	exec 7<>"$W/req.fifo"
	printf '%s\n' "$req" >&7
	env -i /usr/bin/time -l -o "$W/time.child" "$BIN" evaluate --child <"$W/req.fifo" >/dev/null 2>&1 7<&- &
	tp=$!
	while kill -0 $tp 2>/dev/null; do
		c=$(ps -axo pid=,ppid=,rss= | awk -v p=$tp '$2 == p { print $1, $3 }')
		r=${c#* }
		if [ -n "$c" ] && [ "${r:-0}" -gt 4194304 ]; then
			kill -9 "${c% *}"
			say "  (killed by this script at 4 GiB resident)"
		fi
		sleep 0.05
	done
	wait $tp 2>/dev/null
	exec 7>&-
	RSS=$(awk '/maximum resident set size/ { printf "%d", $1 / 1048576 }' "$W/time.child" 2>/dev/null)
}
budget() { case $(code) in T0201 | T0202 | T0203 | T0204 | T0205 | T0206) return 0 ;; esac; return 1; }

"$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/admin.tok"
TOK=$(cat "$W/admin.tok")
"$BIN" server --dir "$D" --tokens "$W/tokens" --secret-key "$W/secrets.key" >"$W/server.out" 2>"$W/server.err" &
PID=$!
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || { say "the server exited while starting: $(tail -3 "$W/server.err")"; exit 2; }
	i=$((i + 1))
	[ $i -gt 300 ] && { say "the server was not ready within 30 s"; exit 2; }
	sleep 0.1
done
# A guard for the whole run: any process of this binary past 4 GiB resident is killed, and the
# case that made it says so.
(while :; do
	ps -axo pid=,rss=,command= | awk -v b="$BIN" '$2 > 4194304 && index($0, b) { print $1, $2 }' | while read -r gp gr; do
		kill -9 "$gp" 2>/dev/null && say "$gp $gr" >>"$W/guard.log"
	done
	sleep 0.1
done) &
GUARD=$!
guarded() { [ -s "$W/guard.log" ] && { say " (THE GUARD KILLED IT PAST 4 GiB RESIDENT: $(tr '\n' ' ' <"$W/guard.log"))"; rm -f "$W/guard.log"; }; }
cp -R "$HERE/stage5-slice4" "$W/src"
say '{"changes":[{"op":"put","kind":"tenant","name":"demo","fields":{}},{"op":"put","kind":"tenant","name":"many","fields":{}}]}' >"$W/tenants.json"
nx apply -f "$W/tenants.json" --tenant root
[ "$CODE" = 0 ] || { say "could not make the tenants: $OUT"; exit 2; }
sleep 1

FAKEWHY=""
fakebin() {
	[ -n "$FAKE" ] && return 0
	[ -n "$FAKEWHY" ] && return 1
	if ! command -v go >/dev/null 2>&1; then
		FAKEWHY="no FAKE binary given and no go to build one"
		return 1
	fi
	printf '{"Replace":{"%s/internal/authoring/zz_fakechild.go":"%s/stage5-slice4/fakechild.go.txt"}}\n' "$ROOT" "$HERE" >"$W/overlay.json"
	if (cd "$ROOT" && nice -n 19 go build -p 2 -overlay "$W/overlay.json" -o "$W/nextgen-fake" ./cmd/nextgen) >"$W/fake.build" 2>&1; then
		FAKE=$W/nextgen-fake
		return 0
	fi
	FAKEWHY="the stand-in did not build: $(head -1 "$W/fake.build")"
	return 1
}
# fk "MODE ARGS" FLAGS...: apply ok.ts with the stand-in child doing MODE.
fk() {
	local mode=$1
	shift
	say "$mode" >"$W/.fakechild"
	stop "$FAKE" src/ok.ts "$@"
	rm -f "$W/.fakechild"
}
unfake() { # remove what an accepted stand-in result applied
	say '{"changes":[{"op":"delete","kind":"workload","name":"fake"},{"op":"delete","kind":"workload","name":"first"},{"op":"delete","kind":"workload","name":"second"}]}' >"$W/unfake.json"
	local n
	for n in fake first second; do
		say "{\"changes\":[{\"op\":\"delete\",\"kind\":\"workload\",\"name\":\"$n\"}]}" >"$W/unfake.json"
		NEXTGEN_TOKEN=$TOK "$BIN" apply -f "$W/unfake.json" --tenant demo --dir "$D" >/dev/null 2>&1
	done
}

# ---- 1. escaping the budget: memory. Defaults: the run 256 MiB of heap growth, the child 512 MiB.
for f in repeat strings typed-one typed-many fill sparse-join stringify-wide stringify-deep regex-replace regex-captures split padend jsonparse result-empty result-arrays; do
	wants "mem-$f" || continue
	stop "$BIN" "src/mem-$f.ts"
	together=$TOGETHER
	ms=$MS
	what="$(code) in $ms ms, $(under)"
	ok=1
	{ [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ] && budget && [ "$ms" -le 11500 ]; } || ok=0
	alone
	case $RSS in "?" | "") ;; *) [ "${RSS%.*}" -gt 1024 ] && ok=0 ;; esac
	case $together in "?" | "") ;; *) [ "$together" -gt 1024 ] && ok=0 ;; esac
	m="$what; peak resident: the evaluating process alone $RSS MiB, the larger of it and the tool $together MiB$(guarded)"
	[ "$CODE" = 2 ] || m="exit $CODE: $(first); $m"
	if [ $ok = 1 ]; then held "mem-$f" "$m"; else broken "mem-$f" "$m (want one budget refusal, nothing written, within 11.5 s, and no process past 1,024 MiB, twice the child's limit)"; fi
done

# ---- 1. time: the run limited to 0.5 s; the tool ends the child 1 s later when the engine cannot.
for f in regex sort sort-native join indexof getter proxy declared-getter catch; do
	wants "time-$f" || continue
	stop "$BIN" "src/time-$f.ts" --eval-time 500ms
	m="$(code) in $MS ms, $((MS - 500)) ms past the limit of 500 ms; $(under)"
	if [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ] && budget && [ "$MS" -le 2000 ]; then held "time-$f" "$m"; else broken "time-$f" "exit $CODE, $NREF refusals: $m $(first)"; fi
done

# ---- 1. depth: through built-ins, and before the run in the bundler and the type stripper.
for f in getter proxy tostring tagged bound valueof; do
	wants "depth-$f" || continue
	stop "$BIN" "src/depth-$f.ts"
	m="$(code) in $MS ms; $(under); $(say "$OUT" | grep 'error stream' | cut -c1-90)"
	if [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ] && [ "$MS" -le 4000 ]; then
		case $(code) in T0203) held "depth-$f" "$m" ;; T0206) note "depth-$f" "the evaluating process crashed, and the tool said so: $m" ;; *) held "depth-$f" "$m: $(first)" ;; esac
	else broken "depth-$f" "exit $CODE, $NREF refusals: $m $(first)"; fi
done
gen() { # gen NAME PERL-EXPRESSION: a pathological file written by perl
	perl -e "print $2" >"$W/src/gen-$1.ts"
}
for g in parens arrays binary blocks types-nest types-union calls template; do
	wants "gen-$g" || continue
	case $g in
	parens) gen $g '"workload(\"a\", { image: \"i\" + ", "(" x 100000, "1", ")" x 100000, " });\n"' ;;
	arrays) gen $g '"const v: any = ", "[" x 100000, "]" x 100000, ";\nworkload(\"a\", { image: \"i\" + v.length });\n"' ;;
	binary) gen $g '"const n = 1", " + 1" x 200000, ";\nworkload(\"a\", { image: \"i\" + n });\n"' ;;
	blocks) gen $g '"{" x 100000, "}" x 100000, "\nworkload(\"a\", { image: \"x\" });\n"' ;;
	types-nest) gen $g '"type T = ", "Array<" x 100000, "number", ">" x 100000, ";\nconst t: T | null = null;\nworkload(\"a\", { image: \"i\" + t });\n"' ;;
	types-union) gen $g '"type T = 0", " | 1" x 200000, ";\nconst t: T = 0;\nworkload(\"a\", { image: \"i\" + t });\n"' ;;
	calls) gen $g '"const f = (x: number) => x;\nworkload(\"a\", { image: \"i\" + ", "f(" x 100000, "1", ")" x 100000, " });\n"' ;;
	template) gen $g '"workload(\"a\", { image: ", "`\${" x 50000, "1", "}`" x 50000, " });\n"' ;;
	esac
	stop "$BIN" "src/gen-$g.ts"
	together=$TOGETHER
	alone
	m="$(code) in $MS ms; $(first '^error' | cut -c1-110); $(under); $(say "$OUT" | grep 'error stream' | cut -c1-90); peak resident alone $RSS MiB, with the tool $together MiB"
	st=""
	case $OUT in *"stage read"*) st=read ;; *"stage run"*) st=run ;; *"stage "*) st=other ;; esac
	if [ "$CODE" = 0 ]; then
		unfake
		NEXTGEN_TOKEN=$TOK "$BIN" apply -f - --tenant demo --dir "$D" >/dev/null 2>&1 <<EOF
{"changes":[{"op":"delete","kind":"workload","name":"a"}]}
EOF
		held "gen-$g" "it evaluates, in $MS ms; peak resident alone $RSS MiB"
	elif [ "$CODE" = 2 ] && [ "$NREF" -ge 1 ] && [ "$SAME" = 1 ] && [ "$MS" -le 11500 ]; then
		if [ -n "$st" ] || [ "$(code)" = T0101 ]; then held "gen-$g" "$m"; else broken "gen-$g" "a stop that names no stage: $m"; fi
	else broken "gen-$g" "exit $CODE, $NREF refusals: $m"; fi
done

# ---- 2. the child as a process
if wants proc-inherit; then
	# The tool is started with a file open on descriptor 9, as a shell's `exec 9<FILE` leaves it,
	# a variable that looks like a secret, and umask 027.
	(umask 027; SECRET_TOKEN=hunter2 NEXTGEN_TOKEN=$TOK exec "$BIN" plan -f src/time-regex.ts --tenant demo --dir "$D" >/dev/null 2>&1 </dev/null 9<"$W/admin.tok") &
	tp=$!
	c=$(childof $tp)
	sleep 0.2
	if [ -z "$c" ]; then
		broken proc-inherit "no evaluating process seen"
	else
		if [ "$OS" = Linux ]; then
			fds=$(ls -l "/proc/$c/fd" 2>/dev/null | awk 'NR > 1 { print $9 "->" $11 }' | tr '\n' ' ')
			env=$(tr '\0' ' ' <"/proc/$c/environ" 2>/dev/null)
			more="cwd $(readlink "/proc/$c/cwd" | sed "s|$W|W|"); $(grep -E '^(Umask|SigBlk|SigIgn)' "/proc/$c/status" | tr '\t\n' '  ')"
		else
			fds=$(lsof -n -P -a -p "$c" -d 0-255 2>/dev/null | awk 'NR > 1 { print $4 "->" $5 ":" $NF }' | tr '\n' ' ')
			env=$(ps -wwE -o command= -p "$c" | sed 's/^.* evaluate --child//')
			more="cwd $(lsof -n -P -a -p "$c" -d cwd 2>/dev/null | awk 'NR > 1 { print $NF }' | sed "s|$W|W|")"
		fi
		tty=$(ps -o tty= -p "$c" | tr -d ' ')
		pg="pgid $(ps -o pgid= -p "$c" | tr -d ' ') (the tool's $(ps -o pgid= -p $tp | tr -d ' '))"
		fds=$(say "$fds" | sed "s|$W|W|g")
		m="descriptors: $fds; environment: \"$(say "$env" | tr -s ' ')\"; $more; tty $tty; $pg"
		case "$fds$env" in *admin.tok* | *hunter2* | *"$TOK"*) broken proc-inherit "the evaluating process holds what the tool was started with: $m" ;; *) held proc-inherit "$m" ;; esac
	fi
	wait $tp 2>/dev/null
fi
if wants proc-token; then
	NEXTGEN_EVAL_TRACE=$W/trace.json nx plan -f src/ok.ts --tenant demo
	keys=$(sed -n 's/^    "\([a-z_]*\)": .*/\1/p' "$W/trace.json" | tr '\n' ' ')
	if grep -q -F -e "$TOK" "$W/trace.json" || ! grep -q '"env": \[\]' "$W/trace.json" || [ "$keys" != "entry folder kinds limits " ]; then
		broken proc-token "the trace: request keys \"$keys\"; $(grep -c -F -e "$TOK" "$W/trace.json") lines hold the token; $(grep '"env"' "$W/trace.json")"
	else held proc-token "the request holds only: $keys; no token in the arguments, the environment or the request ($(wc -c <"$W/trace.json" | tr -d ' ') bytes traced)"; fi
fi
if wants proc-globals; then
	NEXTGEN_TOKEN=$TOK "$BIN" evaluate -f src/proc-globals.ts --tenant demo --dir "$D" >"$W/globals.out" 2>&1
	g=$(sed -E -n 's/^ *"([A-Za-z_$][A-Za-z0-9_$]*)": "(function|object|undefined|number|string|boolean|symbol|bigint|throws)",?$/\1/p' "$W/globals.out" | sort -u | tr '\n' ' ')
	bad=""
	for n in require process console fetch setTimeout setInterval load print readFile module Deno os std WebAssembly SharedArrayBuffer Atomics host; do
		case " $g " in *" $n "*) bad="$bad $n" ;; esac
	done
	if [ -z "$g" ]; then broken proc-globals "could not list them: $(head -c 300 "$W/globals.out")"; elif [ -n "$bad" ]; then broken proc-globals "globals that reach the host:$bad; all: $g"; else held proc-globals "$(say "$g" | wc -w | tr -d ' ') globals, none of a host: $g"; fi
fi
if wants proc-reach; then
	NEXTGEN_TOKEN=$TOK "$BIN" evaluate -f src/proc-reach.ts --tenant demo --dir "$D" >"$W/reach.out" 2>&1
	r=$(sed -E -n 's/^ *"([A-Za-z_]*)": "([a-z0-9]*)",?$/\1=\2/p' "$W/reach.out" | grep -v -E -e '=(undefined|refused|absent|x)$' -e '^(kind|name|op|image)=' | tr '\n' ' ')
	if ! grep -q viaCtor "$W/reach.out"; then broken proc-reach "no answer: $(head -c 300 "$W/reach.out")"; elif [ -n "$r" ]; then broken proc-reach "present: $r"; else held proc-reach "37 host names are undefined, and code from strings is refused through every function constructor and eval"; fi
fi
if wants proc-dynimport; then
	stop "$BIN" src/proc-dynimport.ts
	if [ "$CODE" = 2 ] && [ "$SAME" = 1 ]; then held proc-dynimport "$(first '^error' | cut -c1-160)"; else broken proc-dynimport "exit $CODE: $(first)"; fi
fi
if wants proc-fifo; then
	mkfifo "$W/src/fifo.ts"
	stop "$BIN" src/proc-import-fifo.ts --eval-time 400ms
	if [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$MS" -le 3500 ]; then held proc-fifo "an import of a FIFO: $(code) in $MS ms: $(first '^error' | cut -c1-150)"; else broken proc-fifo "exit $CODE in $MS ms: $(first)"; fi
fi
if wants proc-entry-fifo; then
	mkfifo "$W/src/entry-fifo.ts"
	NEXTGEN_TOKEN=$TOK "$BIN" plan -f src/entry-fifo.ts --tenant demo --dir "$D" --eval-time 400ms >"$W/fifo.out" 2>&1 </dev/null &
	tp=$!
	g=$(gone $tp 6000)
	if [ "$g" = alive ]; then
		c=$(evals $tp)
		kill -9 $tp 2>/dev/null
		sleep 0.3
		broken proc-entry-fifo "the entry file is a FIFO nobody writes: the tool was still there after 6 s with a deadline of 2 s (evaluating process: ${c:-none}; so the tool itself opened the file); killed here"
	else held proc-entry-fifo "the entry file is a FIFO: ended in $g ms: $(head -1 "$W/fifo.out" | cut -c1-150)"; fi
	wait $tp 2>/dev/null
fi
if wants proc-zero; then
	ln -s /dev/zero "$W/src/zero.ts"
	stop "$BIN" src/proc-import-zero.ts --eval-time 400ms
	if [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$MS" -le 3500 ]; then held proc-zero "an import of a link to /dev/zero: $(code) in $MS ms: $(first '^error' | cut -c1-150)"; else broken proc-zero "exit $CODE in $MS ms: $(first)"; fi
fi
if wants proc-sparse; then
	perl -e 'open(F, ">", $ARGV[0]) or die; truncate(F, 10 * 2 ** 30) or die' "$W/src/sparse.ts"
	stop "$BIN" src/proc-import-sparse.ts
	rm -f "$W/src/sparse.ts"
	if [ "$CODE" = 2 ] && [ "$(code)" = T0205 ] && [ "$MS" -le 2000 ]; then held proc-sparse "an import of a sparse file of 10 GiB: T0205 in $MS ms; $(under); the larger peak $TOGETHER MiB"; else broken proc-sparse "exit $CODE in $MS ms: $(first)"; fi
fi
if wants proc-files; then
	# 100,000 files in one folder; entries that import 999 of them (1,000 files read) and 1,000 (1,001).
	mkdir -p "$W/src/many"
	perl -e 'for $i (0 .. 99999) { open(F, ">", "$ARGV[0]/m$i.ts") or die; print F "export const v$i = $i;\n"; close F }' "$W/src/many"
	perl -e 'for $i (0 .. 998) { print "import { v$i } from \"./many/m$i\";\n" } print "workload(\"a\", { image: \"i\" + v0 + v998 });\n"' >"$W/src/files-999.ts"
	perl -e 'for $i (0 .. 999) { print "import { v$i } from \"./many/m$i\";\n" } print "workload(\"a\", { image: \"i\" + v0 + v999 });\n"' >"$W/src/files-1000.ts"
	NEXTGEN_TOKEN=$TOK "$BIN" plan -f src/files-999.ts --tenant demo --dir "$D" >"$W/f999.out" 2>&1
	a=$?
	stop "$BIN" src/files-1000.ts
	rm -rf "$W/src/many"
	if [ $a = 0 ] && [ "$CODE" = 2 ] && [ "$(code)" = T0205 ] && [ "$NREF" = 1 ]; then held proc-files "1,000 files read plan; 1,001 stop with one T0205 in $MS ms, from a folder of 100,000 files: $(under)"; else broken proc-files "1,000 files: exit $a ($(head -1 "$W/f999.out" | cut -c1-120)); 1,001 files: exit $CODE, $NREF refusals, $(first)"; fi
fi
if wants proc-loop; then
	ln -s loop.ts "$W/src/loop.ts"
	stop "$BIN" src/proc-import-loop.ts
	if [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$MS" -le 2000 ]; then held proc-loop "an import of a link to itself: $(first '^error' | cut -c1-150)"; else broken proc-loop "exit $CODE in $MS ms: $(first)"; fi
fi
if wants proc-grow; then
	# A file swapped between 20 bytes and 2 MiB while 60 evaluations read it: between the
	# bundler's check of its size and its read.
	say 'export const v = 1;' >"$W/small.ts"
	perl -e 'print "export const v = 1;\n", ("// " . ("x" x 100) . "\n") x 20000' >"$W/large.ts"
	(while :; do cp "$W/small.ts" "$W/src/grow.tmp" && mv "$W/src/grow.tmp" "$W/src/grow.ts"; cp "$W/large.ts" "$W/src/grow.tmp" && mv "$W/src/grow.tmp" "$W/src/grow.ts"; done) &
	sw=$!
	sleep 0.2
	p=0; r=0; o=""
	i=0
	while [ $i -lt 60 ]; do
		nx plan -f src/proc-import-grow.ts --tenant demo
		case "$CODE:$(code)" in 0:*) p=$((p + 1)) ;; 2:T0205) r=$((r + 1)) ;; *) o="$o [$CODE: $(first)]" ;; esac
		i=$((i + 1))
	done
	kill $sw 2>/dev/null
	wait $sw 2>/dev/null
	if [ -z "$o" ]; then held proc-grow "60 evaluations of a file swapped between 20 bytes and 2 MiB: $p planned, $r refused T0205, nothing else"; else broken proc-grow "$p planned, $r T0205, others:$(say "$o" | cut -c1-300)"; fi
fi
if wants proc-nospawn; then
	n=$(cd "$ROOT" && grep -l -E '"os/exec"|syscall\.(ForkExec|Exec)\b|os\.StartProcess' internal/authoring/*.go | tr '\n' ' ')
	u=$(cd "$ROOT" && grep -n 'exec\.Command' internal/authoring/*.go | sed 's/:.*//' | sort -u | tr '\n' ' ')
	if [ "$n" = "internal/authoring/child.go " ] && [ "$u" = "internal/authoring/child.go " ]; then held proc-nospawn "by reading: only child.go imports os/exec, and its one exec.Command is the tool starting the child; the engine has no host function that starts a process (proc-reach)"; else note proc-nospawn "files that can start a process: $n; exec.Command in: $u"; fi
fi
if wants req-64k; then
	# A tenant that sees many kinds with long names: the request the child reads grows with them.
	perl -e 'print "{\"changes\":["; for $i (0 .. 699) { print "," if $i; printf "{\"op\":\"put\",\"kind\":\"kind\",\"name\":\"k%s%04d\",\"fields\":{\"class\":\"declared\",\"fields\":[{\"name\":\"shape\",\"type\":{\"base\":\"string\"}}]}}", "x" x 50, $i } print "]}\n"' >"$W/kinds.json"
	nx apply -f "$W/kinds.json" --tenant many
	kc=$CODE
	km=$(first)
	NEXTGEN_EVAL_TRACE=$W/trace.json nx plan -f src/ok.ts --tenant many
	sz=$(wc -c <"$W/trace.json" 2>/dev/null | tr -d ' ')
	if [ "$kc" != 0 ]; then note req-64k "could not declare 700 kinds in one tenant (exit $kc: $km)"
	elif [ "$CODE" = 0 ]; then held req-64k "a tenant that sees 700 more kinds: the request is about $sz bytes traced, and the file plans"
	else broken req-64k "a tenant with 700 kinds of 55-byte names: every source file is refused, exit $CODE, with a trace of $sz bytes: $(first '^error' | cut -c1-120) | $(say "$OUT" | grep 'error stream' | cut -c1-140)"; fi
fi

# ---- 3. endings: a stand-in for the evaluating process (stage5-slice4/fakechild.go.txt)
if anywants end- || anywants race; then
	fakebin || { notrun "end-* race" "$FAKEWHY"; }
fi
if [ -n "$FAKE" ]; then
	# Each of these must be one refusal, T0206, and nothing written.
	for mode in short stderr empty exit3 both; do
		wants "end-$mode" || continue
		fk "$mode"
		want=T0206
		[ $mode = both ] && want=T0103
		if [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ] && [ "$(code)" = $want ]; then held "end-$mode" "$(first '^error' | cut -c1-170)"; else broken "end-$mode" "exit $CODE, $NREF refusals, store moved: $((1 - SAME)): $(first)"; fi
	done
	for sig in KILL TERM INT HUP QUIT SEGV ABRT PIPE XCPU; do
		wants "end-sig-$sig" || continue
		m=""
		bad=""
		for st in start mid after; do
			fk "sig $sig $st"
			{ [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ] && [ "$(code)" = T0206 ]; } || bad="$bad [$st: exit $CODE, $NREF refusals, $(first)]"
			m="$m $st: $(first '^error' | sed 's/.*without a result: //' | cut -c1-70);"
		done
		if [ -z "$bad" ]; then held "end-sig-$sig" "one T0206 and nothing written at each stage:$m"; else broken "end-sig-$sig" "$bad"; fi
	done
	if wants end-garbage; then
		fk garbage
		if [ "$CODE" = 2 ] && [ "$SAME" = 1 ]; then held end-garbage "a result and then a line that is not a frame: $(first '^error' | cut -c1-150)"; else unfake; broken end-garbage "a result, then a line that is not a frame, exit 0: the result is used (exit $CODE, store moved: $((1 - SAME))): $(first | cut -c1-120)"; fi
	fi
	if wants end-two; then
		fk two
		w=$(say "$OUT" | grep -o -E 'first|second' | sort -u | tr '\n' ' ')
		if [ "$CODE" = 2 ] && [ "$SAME" = 1 ]; then held end-two "two results: $(first '^error' | cut -c1-150)"; else unfake; broken end-two "two results, exit 0: one is used and the other dropped without a word (exit $CODE; the output names: $w)"; fi
	fi
	if wants end-pipe; then
		fk "pipe 0"
		a="$CODE:$(code)"
		[ "$CODE" = 0 ] && unfake
		fk "pipe 1"
		if [ "$a" = "0:" ] && [ "$CODE" = 2 ] && [ "$(code)" = T0204 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ]; then held end-pipe "standard output of exactly 17 MiB is read; one byte more is one T0204 in $MS ms: $(under); the larger peak $TOGETHER MiB"; else broken end-pipe "at the limit: $a; one byte over: exit $CODE $(code), $NREF refusals: $(first)"; fi
	fi
	if wants end-bytes; then
		fk "bytes 0"
		a="$CODE:$(code)"
		am=$(first '^error' | cut -c1-100)
		[ "$CODE" = 0 ] && unfake
		fk "bytes 1"
		if [ "$a" != "2:T0204" ] && [ "$CODE" = 2 ] && [ "$(code)" = T0204 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ]; then held end-bytes "fields of exactly 8 MiB pass the tool ($a $am); one byte more is one T0204: $(under)"; else broken end-bytes "at the limit: $a; one byte over: exit $CODE $(code), $NREF refusals: $(first)"; fi
	fi
	if wants end-forged; then
		fk forged
		esc=0
		case $OUT in *$'\033'*) esc=1 ;; esac
		if [ "$CODE" = 2 ] && [ "$SAME" = 1 ] && [ $esc = 0 ] && [ "$NREF" = 1 ]; then held end-forged "a refusal the child made up is printed once, escaped, exit 2: $(first '^error' | cut -c1-150)"
		else broken end-forged "a refusal the child made up, with a server's code, an escape and a line break: exit $CODE, $NREF lines start error[, raw escape printed: $esc: $(say "$OUT" | head -3 | od -c | head -4 | tr -s ' ' | tr '\n' ' ' | cut -c1-260)"; fi
	fi
	if wants end-hang; then
		say hang >"$W/.fakechild"
		t0=$(now)
		NEXTGEN_TOKEN=$TOK "$FAKE" plan -f src/ok.ts --tenant demo --dir "$D" --eval-time 200ms >"$W/hang.out" 2>&1 </dev/null &
		tp=$!
		c=$(childof $tp)
		g=$(gone $tp 8000)
		if [ "$g" = alive ]; then
			kill -9 $tp 2>/dev/null
			[ -n "$c" ] && kill -9 "$c" 2>/dev/null
			broken end-hang "a child that writes its result and stays: the tool was still waiting 8 s on, with a deadline of 1 s; the deadline's kill is skipped once a result has been read; killed here"
		else held end-hang "a child that writes its result and stays is ended, and the tool exits in $g ms: $(head -1 "$W/hang.out" | cut -c1-120)"; fi
		wait $tp 2>/dev/null
		rm -f "$W/.fakechild"
	fi
	if wants race; then
		# The deadline is 500 ms (--eval-time 100ms). The stand-in writes a result of 900 workloads,
		# about 2 MiB, between 440 and 500 ms after it starts. 200 runs of `evaluate`: each is the
		# whole changeset or one refusal.
		full=0; ref=0; o=""
		i=0
		while [ $i -lt 200 ]; do
			say "race $((440 + i % 61)) 900" >"$W/.fakechild"
			NEXTGEN_TOKEN=$TOK "$FAKE" evaluate -f src/ok.ts --tenant demo --dir "$D" --eval-time 100ms >"$W/race.out" 2>"$W/race.err" </dev/null
			rc=$?
			n=$(grep -o '"name"' "$W/race.out" | wc -l | tr -d ' ')
			e=$(grep -c '^error\[' "$W/race.err")
			if [ $rc = 0 ] && [ "$n" = 900 ] && [ "$e" = 0 ]; then full=$((full + 1))
			elif [ $rc = 2 ] && [ "$n" = 0 ] && [ "$e" = 1 ] && grep -q '^error\[T0201\]' "$W/race.err"; then ref=$((ref + 1))
			else o="$o [run $i: exit $rc, $n objects, $e refusals: $(head -1 "$W/race.err" | cut -c1-80)]"; fi
			i=$((i + 1))
		done
		rm -f "$W/.fakechild"
		if [ -z "$o" ] && [ $full -gt 0 ] && [ $ref -gt 0 ]; then held race "200 runs across the deadline: $full whole changesets of 900 objects, $ref refusals T0201, nothing between"
		elif [ -z "$o" ]; then note race "the race was not straddled: $full whole, $ref refused; nothing between"
		else broken race "$full whole, $ref refused, others:$(say "$o" | cut -c1-400)"; fi
	fi
fi
# The real child, signalled from outside while a regular expression holds it.
for sig in KILL TERM INT HUP QUIT SEGV; do
	wants "sigchild-$sig" || continue
	at=$(last)
	NEXTGEN_TOKEN=$TOK "$BIN" apply -f src/time-regex.ts --tenant demo --dir "$D" >"$W/sc.out" 2>&1 </dev/null &
	tp=$!
	c=$(childof $tp)
	sleep 0.3
	kill -$sig "$c" 2>/dev/null
	wait $tp
	rc=$?
	OUT=$(cat "$W/sc.out")
	n=$(say "$OUT" | grep -c '^error\[')
	if [ $rc = 2 ] && [ "$n" = 1 ] && [ "$(code)" = T0206 ] && [ "$(last)" = "$at" ]; then held "sigchild-$sig" "$(say "$OUT" | head -1 | sed 's/.*without a result: //' | cut -c1-90)"; else OUT=$(cat "$W/sc.out"); broken "sigchild-$sig" "exit $rc, $n refusals: $(first)"; fi
done

# ---- 4. the tool's own signals, while a regular expression holds the child (it would end at 3 s)
for sig in INT TERM HUP QUIT KILL; do
	wants "tool-$sig" || continue
	NEXTGEN_TOKEN=$TOK "$BIN" plan -f src/time-regex.ts --tenant demo --dir "$D" >"$W/ts.out" 2>&1 </dev/null &
	tp=$!
	c=$(childof $tp)
	sleep 0.3
	cgn=""
	cgok && cgn=$(cgs | grep "^eval-$tp-" | tr '\n' ' ')
	kill -$sig $tp
	g=$(gone "$c" 4000)
	wait $tp 2>/dev/null
	rc=$?
	cgl=""
	if cgok; then
		sleep 0.3
		cgl=$(cgs | grep "^eval-$tp-" | tr '\n' ' ')
	fi
	m="the tool exited $rc; its evaluating process was gone $g ms after the signal"
	cgok && m="$m; its cgroup ${cgn:-none} afterwards: ${cgl:-removed}"
	if [ "$g" = alive ] || [ "$g" -gt 1500 ]; then
		kill -9 "$c" 2>/dev/null
		broken "tool-$sig" "$m (it would have ended at 3 s by itself)"
	elif [ -n "$cgl" ]; then
		note "tool-$sig" "$m: an empty cgroup stays until the next evaluation on this machine sweeps it"
	else held "tool-$sig" "$m"; fi
done
if wants tool-stop; then
	# The tool is stopped for 5 s, past the child's deadline of 2.5 s: the child's own clock ends it.
	NEXTGEN_TOKEN=$TOK "$BIN" plan -f src/time-regex.ts --tenant demo --dir "$D" --eval-time 500ms >"$W/st.out" 2>&1 </dev/null &
	tp=$!
	c=$(childof $tp)
	kill -STOP $tp
	g=$(gone "$c" 5000)
	z=$(ps -o stat= -p "$c" 2>/dev/null | tr -d ' ')
	kill -CONT $tp
	wait $tp
	rc=$?
	OUT=$(cat "$W/st.out")
	n=$(say "$OUT" | grep -c '^error\[')
	case "$g:$z" in alive:Z*) g="a zombie (it had exited; the stopped tool had not reaped it)" ;; alive:*) g="ALIVE after 5 s" ;; *) g="gone in $g ms" ;; esac
	case $g in ALIVE*) kill -9 "$c" 2>/dev/null; broken tool-stop "with the tool stopped, the child was $g; then exit $rc: $(first)" ;;
	*) if [ $rc = 2 ] && [ "$n" = 1 ]; then held tool-stop "with the tool stopped the child was $g; when the tool went on: $(code), $(under) $(say "$OUT" | head -1 | sed 's/.*without a result: //' | cut -c1-60)"; else broken tool-stop "the child was $g, but the tool exited $rc with $n refusals: $(first)"; fi ;;
	esac
fi
if wants child-stop; then
	at=$(last)
	NEXTGEN_TOKEN=$TOK "$BIN" apply -f "$ROOT/examples/stage5/hostile/endless-loop.ts" --tenant demo --dir "$D" --eval-time 500ms >"$W/cs.out" 2>&1 </dev/null &
	tp=$!
	t0=$(now)
	c=$(childof $tp)
	kill -STOP "$c"
	wait $tp
	rc=$?
	ms=$(($(now) - t0))
	OUT=$(cat "$W/cs.out")
	n=$(say "$OUT" | grep -c '^error\[')
	g=$(gone "$c" 500)
	if [ $rc = 2 ] && [ "$n" = 1 ] && [ "$(code)" = T0201 ] && [ "$ms" -le 2200 ] && [ "$g" != alive ] && [ "$(last)" = "$at" ]; then held child-stop "a child stopped with SIGSTOP is ended in $ms ms: $(under)"; else broken child-stop "exit $rc in $ms ms, $n refusals, the child afterwards: $g: $(first)"; fi
fi

# ---- 5. the cgroup (Linux as root)
if anywants cg-; then
	if ! cgok; then
		notrun "cg-values cg-left cg-many cg-nonroot cg-foreign cg-tiny" "this is not Linux as root with cgroup v2"
	else
		theirs() { [ -d /sys/fs/cgroup/nextgen ] && find /sys/fs/cgroup/nextgen -maxdepth 3 | sort; }
		before=$(theirs)
		if wants cg-values; then
			NEXTGEN_TOKEN=$TOK "$BIN" plan -f src/time-regex.ts --tenant demo --dir "$D" >/dev/null 2>&1 </dev/null &
			tp=$!
			c=$(childof $tp)
			sleep 0.2
			cg=/sys/fs/cgroup$(sed 's/^0:://' "/proc/$c/cgroup")
			v="memory.max $(cat "$cg/memory.max"), memory.swap.max $(cat "$cg/memory.swap.max" 2>&1), memory.oom.group $(cat "$cg/memory.oom.group"), pids.max $(cat "$cg/pids.max"), pids.current $(cat "$cg/pids.current"), procs $(wc -l <"$cg/cgroup.procs" | tr -d ' ')"
			wait $tp 2>/dev/null
			case "$cg: $v" in *"/nextgen-eval/eval-$tp-1: memory.max 536870912, memory.swap.max 0, memory.oom.group 1, pids.max 256,"*"procs 1") held cg-values "${cg#/sys/fs/cgroup}: $v" ;; *) broken cg-values "$cg: $v" ;; esac
		fi
		if wants cg-left; then
			NEXTGEN_TOKEN=$TOK "$BIN" plan -f src/time-regex.ts --tenant demo --dir "$D" >/dev/null 2>&1 </dev/null &
			tp=$!
			c=$(childof $tp)
			sleep 0.2
			kill -9 $tp
			wait $tp 2>/dev/null
			g=$(gone "$c" 3000)
			l1=$(cgs | tr '\n' ' ')
			sleep 2
			l2=$(cgs | tr '\n' ' ')
			nx plan -f src/ok.ts --tenant demo
			l3=$(cgs | tr '\n' ' ')
			if [ -z "$l3" ] && [ "$g" != alive ]; then note cg-left "the tool killed with SIGKILL: its child was gone in $g ms; its cgroup stayed ($l1; 2 s later: ${l2:-none}) until the next evaluation removed it; with no next evaluation it stays, empty"; else broken cg-left "after SIGKILL: the child $g; cgroups: $l1; after the next evaluation: $l3"; fi
		fi
		if wants cg-many; then
			for n in 2 20; do
				j=0
				pids=""
				while [ $j -lt $n ]; do
					(NEXTGEN_EVAL_TRACE=$W/tr.$j NEXTGEN_TOKEN=$TOK "$BIN" evaluate -f "$ROOT/examples/stage5/hostile/endless-loop.ts" --tenant demo --dir "$D" --eval-time 1s >"$W/many.$j" 2>&1 </dev/null; echo $? >"$W/many.$j.rc") &
					pids="$pids $!"
					j=$((j + 1))
				done
				sleep 0.5
				live=$(cgs | wc -l | tr -d ' ')
				# shellcheck disable=SC2086
				wait $pids
				okc=0; cgc=0
				j=0
				while [ $j -lt $n ]; do
					[ "$(cat "$W/many.$j.rc")" = 2 ] && grep -q 'error\[T0201\]' "$W/many.$j" && grep -q 'enforced by the engine' "$W/many.$j" && okc=$((okc + 1))
					grep -q '"cgroup": "/sys/fs/cgroup/nextgen-eval/eval-' "$W/tr.$j" && cgc=$((cgc + 1))
					j=$((j + 1))
				done
				names=$(cat "$W"/tr.* | grep '"cgroup"' | sort -u | wc -l | tr -d ' ')
				rm -f "$W"/tr.* "$W"/many.*
				left=$(cgs | wc -l | tr -d ' ')
				if [ $okc = $n ] && [ $cgc = $n ] && [ "$names" = $n ] && [ "$left" = 0 ]; then held "cg-many-$n" "$n evaluations at once: each stopped by its own limit, each in a cgroup of its own ($names names, $live seen live), none left"; else broken "cg-many-$n" "$n at once: $okc stopped as wanted, $cgc in a cgroup, $names names, $left left"; fi
			done
		fi
		if wants cg-foreign; then
			mkdir -p $EV/foreign $EV/eval-abc "$EV/eval-$PID-7"
			stop "$BIN" "$ROOT/examples/stage5/hostile/one-call.ts"
			l=$(cgs | tr '\n' ' ')
			rmdir $EV/foreign $EV/eval-abc "$EV/eval-$PID-7" 2>/dev/null
			case $OUT in *"enforced by the cgroup"*) e=1 ;; *) e=0 ;; esac
			if [ "$l" = "eval-$PID-7 eval-abc foreign " ] && [ $e = 1 ]; then held cg-foreign "entries that are not its own stay ($l), and the evaluation still has a cgroup: $(under)"; else broken cg-foreign "afterwards: $l; $(under)"; fi
		fi
		if wants cg-tiny; then
			stop "$BIN" src/ok.ts --eval-memory 1
			a="--eval-memory 1 (memory.max 2 bytes): exit $CODE in $MS ms: $(say "$OUT" | head -2 | tr '\n' ' ' | cut -c1-200); $(under) $(say "$OUT" | grep 'error stream' | cut -c1-80)"
			stop "$BIN" src/ok.ts --eval-memory 4Mi
			b="--eval-memory 4Mi (memory.max 8 MiB): exit $CODE: $(code) $(under)"
			if [ "$NREF" -le 1 ] && [ "$SAME" = 1 ]; then note cg-tiny "$a || $b"; else broken cg-tiny "$a || $b"; fi
		fi
		if wants cg-nonroot; then
			u=$(awk -F: '$3 >= 1000 && $3 < 60000 { print $1; exit }' /etc/passwd)
			[ -n "$u" ] || u=nobody
			if ! id "$u" >/dev/null 2>&1 || ! command -v su >/dev/null 2>&1; then
				notrun cg-nonroot "no ordinary user or no su in this machine"
			else
				# A copy of the binary and of the store's address where that user can read them.
				mkdir -p "$W/nr/src"
				cp "$BIN" "$W/nr/nextgen"
				cp "$W/src/mem-repeat.ts" "$W/nr/src/"
				chmod -R a+rX "$W/nr"
				chmod a+x "$W" 2>/dev/null
				o=$(su "$u" -s /bin/sh -c "cd '$W/nr' && NEXTGEN_TOKEN='$TOK' ./nextgen plan -f src/mem-repeat.ts --tenant demo --server 'http://$(cat "$D/nextgen.addr")' 2>&1 </dev/null")
				rc=$?
				nr=$(cgs | tr '\n' ' ')
				case "$rc:$o" in 2:*"enforced by the child's watchdog (approximate: no cgroup on this machine)"*) held cg-nonroot "as the user $u, who cannot write $EV, the tool goes on without a cgroup and says so: $(say "$o" | grep '^  stage' | cut -c3-200); $EV afterwards holds: ${nr:-nothing}" ;; *) broken cg-nonroot "exit $rc: $(say "$o" | head -3 | tr '\n' ' ' | cut -c1-300)" ;; esac
			fi
		fi
		if [ "$(theirs)" = "$before" ]; then held cg-theirs "/sys/fs/cgroup/nextgen/ is as it was ($(say "$before" | grep -c .) entries)"; else note cg-theirs "/sys/fs/cgroup/nextgen/ changed during these cases; another run in this machine may have changed it"; fi
	fi
fi

# ---- 6. the flags
if wants flag-values; then
	bad=""
	n=0
	while read -r want flag value; do
		[ -n "$want" ] || continue
		nx plan -f src/ok.ts --tenant demo "$flag" "$value"
		n=$((n + 1))
		case $OUT in *"goroutine "* | *panic*) bad="$bad [$flag $value: a crash]" ;; esac
		[ "$CODE" = "$want" ] || bad="$bad [$flag \"$value\": exit $CODE, want $want: $(first | cut -c1-90)]"
	done <<EOF
1 --eval-time 0
1 --eval-time -1s
1 --eval-time 3s
1 --eval-time 2.000000001s
0 --eval-time 2s
0 --eval-time 2000ms
1 --eval-time 99999999999h
1 --eval-time abc
1 --eval-time 500
1 --eval-time 1.5
1 --eval-time 1s1
2 --eval-time 1ns
1 --eval-memory 0
1 --eval-memory -1
1 --eval-memory -1Mi
1 --eval-memory 1Gi
1 --eval-memory 257Mi
0 --eval-memory 256Mi
0 --eval-memory 268435456
1 --eval-memory 268435457
1 --eval-memory 9223372036854775807Gi
1 --eval-memory 99999999999999999999
1 --eval-memory 64MiB
1 --eval-memory 64mb
1 --eval-memory 1e3
1 --eval-memory 0.5Gi
1 --eval-memory 0x40
1 --eval-memory +64Mi
0 --eval-memory 0064Mi
0 --eval-memory 256M
EOF
	nx plan -f src/ok.ts --tenant demo --eval-time 3s --eval-time 1s
	t1=$CODE
	nx plan -f src/ok.ts --tenant demo --eval-time 1s --eval-time 3s
	t2=$CODE
	nx plan -f src/ok.ts --tenant demo --eval-memory 1
	t3="$CODE $(code)"
	[ "$t1" = 0 ] && [ "$t2" = 1 ] || bad="$bad [given twice: 3s then 1s exits $t1, 1s then 3s exits $t2: the last is taken]"
	if [ -z "$bad" ]; then held flag-values "$n values: 0, negative, above the default, too large for the type, no unit and unknown units are refused with exit 1; the default itself is taken; given twice, the last is taken (3s then 1s: exit $t1; 1s then 3s: exit $t2); --eval-memory 1 on this machine: exit $t3"; else broken flag-values "$(say "$bad" | cut -c1-500)"; fi
fi
if wants flag-json; then
	say '{"changes":[{"op":"put","kind":"workload","name":"j","fields":{"image":"docker.io/library/busybox:1.37"}}]}' >"$W/j.json"
	nx plan -f "$W/j.json" --tenant demo --eval-time 3s --eval-memory banana
	if [ "$CODE" = 0 ]; then note flag-json "with a JSON changeset the two flags are not read at all: --eval-time 3s --eval-memory banana plans, exit 0"; else held flag-json "a bad value is refused for a JSON changeset too: $(first | cut -c1-120)"; fi
fi
if wants flag-approve; then
	nx approve -f src/ok.ts --tenant demo --eval-memory 64Mi --eval-time 1s
	a=$(say "$OUT" | grep -o -E 'approval [A-Za-z0-9_-]+' | head -1 | sed 's/approval //')
	ao=$(first | cut -c1-120)
	nx apply --approval "${a:-none}" --tenant demo --eval-time 1ns --eval-memory 1
	if [ -n "$a" ] && [ "$CODE" = 0 ]; then
		note flag-approve "an approval made under 64 MiB and 1 s is applied with --eval-time 1ns --eval-memory 1: nothing is evaluated at apply, so no limit applies there; the approval binds the changeset, not the limits it was made under ($(first | cut -c1-80))"
		say '{"changes":[{"op":"delete","kind":"workload","name":"web"}]}' >"$W/unweb.json"
		NEXTGEN_TOKEN=$TOK "$BIN" apply -f "$W/unweb.json" --tenant demo --dir "$D" >/dev/null 2>&1
	else note flag-approve "approve: $ao; apply --approval: exit $CODE: $(first | cut -c1-160)"; fi
fi

# ---- 7. honest refusals
if wants honest-time; then
	stop "$BIN" "$ROOT/examples/stage5/hostile/endless-loop.ts"
	a="the loop: $(under), and the whole command took $MS ms"
	am=$MS
	stop "$BIN" src/time-regex.ts
	b="the regular expression: $(under), and the whole command took $MS ms"
	if [ "$am" -ge 1900 ] && [ "$am" -le 2700 ] && [ "$MS" -ge 2900 ] && [ "$MS" -le 3700 ]; then held honest-time "$a; $b"; else broken honest-time "$a; $b"; fi
fi
if wants honest-churn; then
	p=0; r=0; o=""; ms=""
	i=0
	while [ $i -lt 8 ]; do
		nx plan -f src/mem-churn.ts --tenant demo
		case "$CODE:$(code)" in 0:*) p=$((p + 1)) ;; 2:T0202) r=$((r + 1)); ms="$ms $(under | sed -n 's/.*heap grown by \([0-9.]*\) MiB.*/\1/p')" ;; *) o="$o [$CODE $(first)]" ;; esac
		i=$((i + 1))
	done
	if [ $p = 8 ] || [ $r = 8 ]; then held honest-churn "a file that keeps about 150 MiB beside its garbage gives one answer 8 times of 8: $p planned, $r refused T0202 (grown by:$ms MiB) $o"
	else broken honest-churn "the same file, 8 runs: $p planned and $r refused T0202 (grown by:$ms MiB)$o: the run's limit counts what the collector has not freed yet, so the answer depends on its timing"; fi
fi
if wants honest-small; then
	stop "$BIN" src/ok.ts --eval-memory 4Mi
	note honest-small "ok.ts, two lines, with --eval-memory 4Mi (the child's limit 8 MiB) on $OS$(cgok && say ' under a cgroup'): exit $CODE $(code) $(under)"
fi

if wants bench-demo; then
	# One evaluation of the example the build log times: the median of five after one warm-up.
	nx evaluate -f "$ROOT/examples/stage5/demo.ts" --tenant demo
	bc=$CODE
	t=""
	i=0
	while [ $i -lt 5 ]; do
		t0=$(now)
		nx evaluate -f "$ROOT/examples/stage5/demo.ts" --tenant demo
		t="$t $(($(now) - t0))"
		i=$((i + 1))
	done
	note bench-demo "evaluate -f examples/stage5/demo.ts (exit $bc), five runs after a warm-up: $t ms; median $(say $t | tr ' ' '\n' | sort -n | sed -n 3p) ms, the clock read by a process started for it each time"
fi

# ---- 8. the earlier lows: strings made by joining, of 2 GiB, where the surface or the tool meets them
for f in kind refname key name field; do
	wants "low-rope-$f" || continue
	stop "$BIN" "src/low-rope-$f.ts"
	together=$TOGETHER
	ms=$MS
	what="$(code) in $ms ms, $(under)"
	c=$(code)
	alone
	m="$what; peak resident: the evaluating process alone $RSS MiB, the larger of it and the tool $together MiB"
	big=0
	case $RSS in "?" | "") ;; *) [ "${RSS%.*}" -gt 1024 ] && big=1 ;; esac
	if [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ] && [ "$c" = T0204 ] && [ $big = 0 ]; then held "low-rope-$f" "$m"
	elif [ "$CODE" = 2 ] && [ "$NREF" = 1 ] && [ "$SAME" = 1 ] && budget && [ $big = 0 ]; then note "low-rope-$f" "stopped by memory, not by the count of bytes declared: $m"
	else broken "low-rope-$f" "exit $CODE, $NREF refusals: $m $(first | cut -c1-120)"; fi
done

# ---- B. the server's own limit, for a changeset made from a source file by a client that
# does not apply the tool's limit: 1,001 changes with a source each, sent to
# the server's route by hand, past the tool.
if wants server-limit; then
	perl -e 'print "{\"changes\":["; for $i (0 .. 1000) { print "," if $i; print "{\"op\":\"put\",\"kind\":\"workload\",\"name\":\"w$i\",\"fields\":{\"image\":\"docker.io/library/busybox:1.37\"},\"source\":{\"path\":\"big.ts\",\"line\":3}}" } print "]}\n"' >"$W/1001.json"
	at=$(last)
	nx apply -f "$W/1001.json" --tenant demo
	a="through the tool, as JSON with a source on each change: exit $CODE $(first 'error\[' | cut -c1-90)"
	ac=$(code)
	b="curl not there"
	bc=P0602
	if command -v curl >/dev/null 2>&1; then
		perl -e 'print "{\"tenant\":\"root/demo\",\"changeset\":"; open(F, $ARGV[0]); $_ = <F>; chomp; print; print "}\n"' "$W/1001.json" >"$W/1001.req"
		r=$(curl -s -m 20 -X POST -H "Authorization: Bearer $TOK" -H 'Content-Type: application/json' --data-binary "@$W/1001.req" "http://$(cat "$D/nextgen.addr")/v1/apply")
		bc=$(say "$r" | grep -o 'P0[0-9]*' | head -1)
		b="POST /v1/apply by hand: $(say "$r" | cut -c1-160)"
	fi
	if [ "$ac" = P0602 ] && [ "$bc" = P0602 ] && [ "$(last)" = "$at" ]; then held server-limit "$a; $b; nothing written"; else broken server-limit "$a; $b; store moved: $([ "$(last)" = "$at" ] && say no || say yes)"; fi
fi

l=$(ps -axo pid=,command= | grep -F -e "$BIN evaluate --child" -e "${FAKE:-no-fake-binary} evaluate --child" | grep -v grep)
if [ -z "$l" ]; then say "leftovers: no evaluating process of these binaries"; else say "leftovers: $l"; fi
