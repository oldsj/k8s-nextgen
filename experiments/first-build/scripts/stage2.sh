#!/usr/bin/env bash
# The stage 2 demonstration, and the stage's only test (plans/stage2.md, "The
# demonstration"). It needs bash 3.2, perl (for millisecond times) and no jq
# or curl. It works in a fresh temporary directory, prints each step's
# result, and on any failure prints the step and exits 1.
#
#   scripts/stage2.sh
#   NEXTGEN=/path/to/nextgen scripts/stage2.sh             # a prebuilt binary; step 8 needs go and is skipped without it
#   NEXTGEN=... TMPDIR=/var/tmp scripts/stage2.sh          # on Linux
#   STEPS="1 4" scripts/stage2.sh                          # only these steps (setup always runs)
#   STAGE2_SCALE=1 STEPS="2 3" scripts/stage2.sh           # the long form: real timings, ten minutes each
#   STAGE2_SCALE=1 STAGE2_LITERAL=1 STAGE2_WATCH_S=1200 STEPS="2 3" scripts/stage2.sh
#   STAGE2_SCALE=1 STEPS=9L scripts/stage2.sh    # the owner's incident, unscaled: a 40-minute
#                                   # SIGSTOP (STAGE2_PAUSE_S) over 5 fake nodes and 20 healthy
#                                   # instances, then ten minutes watched
#                                   # the write-rate table's own workloads (4 s, not 0.4 s), for
#                                   # twenty minutes, each ten-minute window checked against it
#
# It runs at time scale 10 (STAGE2_SCALE). Only steps 2 and 3 run at other
# scales. Before running it on the laptop while the sizing study may be
# running, check `pgrep -f 'verify/sizing|storespike'`.
#
# What the script relies on, beyond the plan's command lines and its fixed
# output lines ("The contract it assumes"). The slice that prints each is in
# brackets; change this list and the script together.
#   - [stage 1] `server` writes <dir>/nextgen.addr (host:port) once ready, and
#     takes `--listen host:port`. Agents dial http://<that address>.
#   - [stage 1] `token add` prints the token as its last line; `id` prints one
#     identity; `status --field F` and `get ... --field F` print the value
#     alone; `apply` and `delete` print `committed` or `replayed` and a line
#     starting `changeset <id>`; `approve` prints a line `approval <id>`.
#   - [stage 1] client flags may follow positional arguments.
#   - [3] `token add --file F --node NAME` prints the token as its last line.
#   - [3] `decisions --from INDEX [--tenant T] [--workload NAME | --target ID]
#     [--kind K]` prints one line per decision, in log order:
#     `<index> <controller> <kind> <name>: <reason> [<op> <kind> <name> <note>, ...]`.
#     Each names its controller (`controller:instances`); with `--count`, a
#     number alone. `--from` takes `status --field last` as printed (or
#     1.57), and counts decisions after it. `--workload` names a live
#     workload in the tenant; `--target` takes any object's identity, live,
#     retiring or retired. A diagnosis row's note is its code and `open`
#     (`R0104 open`), or its code, `ended` and the end reason (`R0102 ended
#     ready`). A placement's note starts with its reason (`lost node fake-a
#     generation 3`), a node_session's names the node, and an outcome's is
#     its state (`converged`, `failed`). [5]/[6]: an execution's end is in
#     the decision's reason, written by the controller, like `ended (exit 1
#     after ready ...)`.
#   - [3] `get --id ID --field state` prints `live`, `retiring` or `retired`.
#   - [5] `node NAME --field F` prints the value alone: `incarnation` (the
#     identity in the agent's <dir>/incarnation file), `session` (empty when
#     none is open), `refusals` (a number).
#   - [5] `fake run` logs, one per line in <dir>/log: `refused <code>
#     <message>`, `welcomed <session>`, and on S0102 `replaced by another
#     agent; stopped N instances`, then exits 3. `fake report` prints
#     `refused E0102 ...` and exits 2, or prints `counted`.
#   - [5] `status --field F`: `pauses`, `last_pause_ms`.
#   - [6] `view workload NAME --tenant T` prints the view as plans/stage2.md
#     shows it: a first line `workload NAME <id> rev R ...`, an `outcome` line
#     with its state, `generation N` and `session S` once converged, and
#     `error[CODE]` when it copies a diagnosis, then the diagnosis lines.
#     `--field` takes ready (ready | not ready | unknown), instance.id,
#     instance.generation, instance.failures, instance.backoff_ms,
#     instance.node, outcome.state, outcome.changeset, diagnosis.code,
#     diagnosis.line, flips.
#   - [6] `history --id ID` prints one revision a line, with `failures` and
#     `backoff_ms` as `name=value` or `name: value`.
#   - [7] `explain` prints the lines the plan fixes: `workload`, `applied:`,
#     `outcome:`, `decision`, `ran:` and `missing:`.
#   - [1] `debug protocol --check` prints `ok` and the hash; `--hash` prints
#     the hash alone; `--sample report` prints a sample report as JSON.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
EX=$ROOT/examples/stage2
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/stage2.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEPS=${STEPS:-"1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19"}
SCALE=${STAGE2_SCALE:-10}
LITERAL=${STAGE2_LITERAL:-0}
STEP=""
PID=""
D=$WORK/main
TOK=$WORK/tokens
LISTEN=""
URL=""
FAKES=""
FAKEFLAGS=""
SKIPPED=""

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

# Every server these steps start runs with the store's read check on (the test
# hook). A read begun by a goroutine that still holds a view is written here,
# one line for each pair of call sites, and the script fails at the end on it.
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
	local p
	for p in $FAKES $PID; do
		kill -CONT "$p" 2>/dev/null
		kill -9 "$p" 2>/dev/null
	done
	wait 2>/dev/null
}
trap cleanup EXIT

now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
# sleep_ms N: sleep N milliseconds.
sleep_ms() { sleep "$(awk -v n="$1" 'BEGIN { printf "%.3f", n / 1000 }')"; }
# scaled_ms N: N real milliseconds at this scale.
scaled_ms() { say $(($1 / SCALE)); }
secs() { awk -v n="$1" 'BEGIN { printf "%.1f", n / 1000 }'; }

for s in $STEPS; do
	case $s in 2 | 3) ;; 9L) [ "$SCALE" = 1 ] || fail "step 9L runs only at scale 1" ;; *) [ "$SCALE" = 10 ] || fail "step $s runs only at scale 10; STAGE2_SCALE=$SCALE is for steps 2, 3 and 9L" ;; esac
done
GRACE_MS=$(scaled_ms 65000)
EXPIRY_MS=$(scaled_ms 30000)
REFILL_MS=$(scaled_ms 100000)
WATCH_MS=$(scaled_ms 600000)
TEN_MS=$WATCH_MS # ten minutes, scaled
[ -n "${STAGE2_WATCH_S:-}" ] && WATCH_MS=$((STAGE2_WATCH_S * 1000))
PD="$(($(scaled_ms 80000) / 1000))s" # 8 s at scale 10

# serve BIN DIR [FLAGS...]: start a server, wait until it is ready, set PID.
serve() {
	local bin=$1 dir=$2 i=0
	shift 2
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" --time-scale "$SCALE" --progress-deadline "$PD" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	eval "SDIR_$PID=\$dir" # stop scans the server it stops
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
}
# start: the main server, on its first address every time, so agents dial the same port.
start() {
	serve "$BIN" "$D" $LISTEN
	if [ -z "$LISTEN" ]; then
		LISTEN="--listen $(cat "$D/nextgen.addr")"
		URL="http://$(cat "$D/nextgen.addr")"
	fi
}
alive() { kill -0 "$PID" 2>/dev/null; }
kill9() {
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
stop() {
	# The audit scan before the server stops (plans/controllers.md, slice 2): a decision it
	# makes means a controller missed a trigger. It scans the server being stopped, which is
	# not always the main one.
	local sdir
	eval "sdir=\${SDIR_$PID:-\$D}"
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" audit --dir "$sdir" 2>&1) || fail "the audit scan before the server in $sdir stopped: $OUT"
	kill -TERM "$PID"
	wait "$PID" || fail "server did not stop cleanly"
	PID=""
}
dead() {
	local i=0
	while alive; do
		i=$((i + 1))
		[ $i -gt 100 ] && fail "server still running after its crash point"
		sleep 0.1
	done
	wait "$PID" 2>/dev/null
	PID=""
}

# nx WANT ARGS...: a client command as owner against the main server. Output in
# $OUT, exit code in $CODE. Fails unless it exits WANT ("any" takes all).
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
needre() { say "$OUT" | grep -Eq "$1" || fail "${2:-output} does not match /$1/: $OUT"; }
field() { nx 0 status --field "$1"; say "$OUT"; }
getf() { nx 0 get "$2" "$3" --tenant "$1" --field "$4"; say "$OUT"; }
# vf TENANT NAME FIELD: one field of a workload's view.
vf() { nx 0 view workload "$2" --tenant "$1" --field "$3"; say "$OUT"; }
nodef() { nx 0 node "$1" --field "$2"; say "$OUT"; }
dec_count() {
	local from=$1
	shift
	nx 0 decisions --from "$from" --count "$@"
	say "$OUT"
}
no_failed() { [ "$(field failed_entries)" = 0 ] || fail "failed_entries is $(field failed_entries)"; }
uuid() { say "$1" | grep -o '[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}' | head -1; }
line() { say "$OUT" | grep "^$1" | head -1; }
ex() { sed "s/NAME/$1/" "$EX/$2" >"$WORK/$1.json"; say "$WORK/$1.json"; }
tenant() { nx 0 apply -f "$(ex "$1" tenant.json)" --tenant root; }

# waitfor SECS PATTERN ARGS...: run the client command ARGS every 100 ms until
# its output matches the extended regular expression PATTERN.
waitfor() {
	local secs=$1 pat=$2 i=0 n
	shift 2
	n=$(awk -v s="$secs" 'BEGIN { printf "%d", s * 10 }')
	while :; do
		nx any "$@"
		[ "$CODE" = 0 ] && say "$OUT" | grep -Eq "$pat" && return 0
		i=$((i + 1))
		[ $i -ge "$n" ] && fail "waited $secs s for /$pat/ from nextgen $*; last: $OUT"
		sleep 0.1
	done
}

# fake NAME DIR SCRIPT [BIN]: start a fake node in the background. Its pid is
# in $FPID, its log in DIR/log.
FPID=""
fake() {
	local name=$1 dir=$2 script=$3 bin=${4:-$BIN} url=${5:-$URL} tok
	mkdir -p "$dir"
	tok=$(eval "printf '%s' \"\$TOKEN_$(say "$name" | tr - _)\"")
	NEXTGEN_TOKEN="$tok" "$bin" fake run --server "$url" --node "$name" --dir "$dir" --script "$script" --time-scale "$SCALE" $FAKEFLAGS >>"$dir/log" 2>&1 &
	FPID=$!
	FAKES="$FAKES $FPID"
}
stopfake() {
	kill -CONT "$1" 2>/dev/null
	kill -TERM "$1" 2>/dev/null
	wait "$1" 2>/dev/null
}
# retire TENANT NAME...: delete each workload and wait for its tombstone.
retire() {
	local t=$1 n id
	shift
	for n in "$@"; do
		id=$(getf "$t" workload "$n" id)
		nx 0 delete workload "$n" --tenant "$t"
		waitfor 15 '^retired$' get --id "$id" --field state
	done
}
# session_gt A B: true if session number A sorts after B ("1.5.3").
session_gt() {
	awk -v a="$1" -v b="$2" 'BEGIN { split(a, x, "."); split(b, y, ".");
		for (i = 1; i <= 3; i++) { if (x[i] + 0 > y[i] + 0) exit 0; if (x[i] + 0 < y[i] + 0) exit 1 } exit 1 }'
}
# outcome_of TENANT NAME: the view's outcome line.
outcome_of() { nx 0 view workload "$2" --tenant "$1"; say "$OUT" | grep '^ *outcome' | head -1; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	# Stage 1's import rule, and the fake node's: it shares only the schema
	# with the control plane (plans/stage2.md, "Package layout").
	bad=$(cd "$ROOT" && go list -f '{{.ImportPath}} {{join .Imports " "}}' ./cmd/... ./internal/... |
		awk '{p=$1; for (i = 2; i <= NF; i++) {
			if ($i ~ /internal\/store\/member$/ && p !~ /internal\/store$/ && p !~ /internal\/store\/member$/ && p !~ /cmd\/kvmember$/) print p " imports " $i;
			if ($i == "modernc.org/sqlite" && p !~ /internal\/store\/internal\/sqlite$/) print p " imports " $i }}')
	[ -z "$bad" ] || fail "import rule: $bad"
	bad=$(cd "$ROOT" && go list -deps ./internal/fakenode | grep -E '/internal/(store|admission|session|evidence|controllers|view)(/|$)')
	[ -z "$bad" ] || fail "the fake node imports the control plane: $bad"
	go version
fi
say "running on $(uname -s) $(uname -m), time scale $SCALE, progress deadline $PD"

# Setup: tokens, the server, the tenants.
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
[ -n "$TOKEN_owner" ] || fail "token add printed no token"
TOKEN_second=$("$BIN" token add --file "$TOK" --person second --role admin | tail -1) # step 14
TOKEN_agent=$("$BIN" token add --file "$TOK" --person owner --agent helper --role admin | tail -1) # step 16
for n in a b c d e f g h i j; do
	t=$("$BIN" token add --file "$TOK" --node "fake-$n" | tail -1)
	[ -n "$t" ] || fail "token add --node fake-$n printed no token"
	eval "TOKEN_fake_$n=\$t"
done
start
say "server at $URL"
FA=$WORK/fake-a # fake-a keeps one directory, so one incarnation, through steps 1 to 4
FLAP=400ms
[ "$LITERAL" = 1 ] && FLAP=4s # the write-rate table's workloads: ready 4 s, not ready 4 s; a crash 4 s after each ready
SCRIPT_A="missing=fail,crash=exit:1,listener=listen:9090,hog=oom:200,api=needenv:DB_HOST,web=waitfor:api,flappy=flap:$FLAP/$FLAP,flapcall=listen:9090,crashy=crashready:$FLAP,w4a=ok,w4b=ok+die:200ms,childhog=childoom:500,v4only=listen4:8080,nocmd=nostart"

if wants 1; then
	step "1. Eight diagnoses"
	tenant s1
	fake fake-a "$FA" "$SCRIPT_A"
	PA=$FPID
	nx 0 apply -f "$EX/s1.json" --tenant s1
	for c in 'missing|^ *error\[R0101\] missing: image does-not-exist:1 cannot be pulled' \
		'crash|^ *error\[R0102\] crash exits on start: code 1 after [0-9.]+ s, before it was ever ready' \
		'listener|^ *error\[R0105\] listener has run [0-9.]+ s \(ready_within 1 s\); port 8080 does not accept connections' \
		'hog|^ *error\[R0106\] hog ran out of memory: killed at its limit of 64 MiB after [0-9.]+ s' \
		'api|^ *error\[R0102\] api exits on start: ' \
		'web|^ *error\[R0107\] web has run [0-9.]+ s and is not ready; it calls api, which is not ready' \
		'childhog|^ *error\[R0108\] childhog: a child process was killed for memory \([0-9]+ so far in this execution' \
		'v4only|^ *error\[R0110\] v4only has run [0-9.]+ s \(ready_within 1 s\); port 8080 accepts connections on IPv4 only' \
		'nocmd|^ *error\[R0109\] nocmd: the sandbox did not start'; do
		waitfor 15 "${c#*|}" view workload "${c%%|*}" --tenant s1
		say "$OUT" | grep -E "${c#*|}" | head -1
	done
	nx 0 view workload listener --tenant s1
	need "the instance listens on 9090" "listener's view"
	need "declare port 9090, or make the process listen on 8080" "listener's help"
	nx 0 view workload web --tenant s1
	needre 'caused by error\[R0102\]' "web's view"
	need "deepest known cause: error[R0102] in api" "web's view"
	nx 0 view workload v4only --tenant s1
	need "listen on [::]:8080" "v4only's help"
	nx 0 view workload nocmd --tenant s1
	need "the node said: running container: " "nocmd's start error"
	# A child killed for memory: the main process runs on, ready, at generation 1.
	waitfor 15 '^ready$' view workload childhog --tenant s1 --field ready
	[ "$(vf s1 childhog diagnosis.code)" = R0108 ] || fail "childhog's diagnosis is $(vf s1 childhog diagnosis.code), want R0108 while ready"
	[ "$(vf s1 childhog oom_kills)" -ge 1 ] || fail "childhog shows oom_kills $(vf s1 childhog oom_kills)"
	[ "$(vf s1 childhog instance.generation)" = 1 ] || fail "childhog left generation 1"
	case $(vf s1 childhog address) in fd*:*) ;; *) fail "childhog's address is $(vf s1 childhog address), want one in the cluster's fd00::/8 prefix" ;; esac
	say "childhog: R0108 while ready at generation 1, oom_kills $(vf s1 childhog oom_kills), address $(vf s1 childhog address), ipv4 $(vf s1 childhog ipv4)"
	b0=$(vf s1 missing instance.backoff_ms)
	for c in missing:R0101 crash:R0102 listener:R0105 hog:R0106 api:R0102 web:R0107 v4only:R0110 nocmd:R0109; do
		waitfor 12 '^failed$' view workload "${c%%:*}" --tenant s1 --field outcome.state
		o=$(outcome_of s1 "${c%%:*}")
		case $o in *"error[${c#*:}]"*) ;; *) fail "${c%%:*}'s outcome does not copy ${c#*:}: $o" ;; esac
	done
	say "all eight outcomes failed, each copying its code"
	[ "$(vf s1 web instance.generation)" = 1 ] || fail "web is at generation $(vf s1 web instance.generation), want 1: a caller is not restarted for its callee"
	nx 0 view workload web --tenant s1
	webrev=$(say "$OUT" | sed -n '1s/.* rev \([0-9.]*\).*/\1/p')
	from=$(field last)
	nx 0 apply -f "$EX/s1-fix.json" --tenant s1
	waitfor 15 '^ready$' view workload api --tenant s1 --field ready
	waitfor 15 '^ready$' view workload web --tenant s1 --field ready
	waitfor 12 '^converged$' view workload api --tenant s1 --field outcome.state
	[ "$(vf s1 api instance.failures)" = 0 ] || fail "api's failures in a row are $(vf s1 api instance.failures)"
	nx 0 decisions --from "$from" --tenant s1 --workload api --kind diagnosis
	needre 'R0102.*ended.*ready|ended.*ready.*R0102' "api's diagnosis decisions"
	waitfor 15 'ended.*ready' decisions --from "$from" --tenant s1 --workload web --kind diagnosis
	nx 0 view workload web --tenant s1
	[ "$(say "$OUT" | sed -n '1s/.* rev \([0-9.]*\).*/\1/p')" = "$webrev" ] || fail "web's revision changed from $webrev"
	[ "$(vf s1 web instance.generation)" = 1 ] || fail "web left generation 1"
	[ "$(vf s1 web outcome.state)" = failed ] || fail "web's first outcome is $(vf s1 web outcome.state), want failed"
	b1=$(vf s1 missing instance.backoff_ms)
	[ "${b0:-0}" -gt 0 ] && [ "$b1" -ge $((b0 * 4)) ] || fail "missing's backoff went from $b0 to $b1 ms, want at least two doublings"
	say "after the fix: api's R0102 ended ready and its outcome converged; web's R0107 ended ready at rev $webrev, generation 1, first outcome still failed; missing's backoff $b0 -> $b1 ms"
	no_failed
	retire s1 missing crash listener hog web api childhog v4only nocmd
	stopfake "$PA"
fi

if wants 2 || wants 3; then
	label=""
	wants 2 && label="2. A flap"
	wants 3 && label="${label:+$label, and }3. A crash after each ready"
	step "$label (watched together for $(secs "$WATCH_MS") s)"
	fake fake-a "$FA" "$SCRIPT_A"
	PA=$FPID
	from=$(field last)
	t0=$(now_ms)
	if wants 2; then
		tenant s2
		nx 0 apply -f "$EX/flappy.json" --tenant s2
	fi
	if wants 3; then
		tenant s3
		nx 0 apply -f "$EX/crashy.json" --tenant s3
	fi
	mid=""
	if [ "$WATCH_MS" -gt "$TEN_MS" ]; then
		# A longer watch: mark the end of the first ten minutes, so each window is counted.
		sleep_ms "$TEN_MS"
		mid=$(field last)
		sleep_ms $((WATCH_MS - TEN_MS))
	else
		sleep_ms "$WATCH_MS"
	fi
	elapsed=$(($(now_ms) - t0))
	# windows TENANT WORKLOAD FIRST LATER: with a mark, count each window's decisions and check
	# them against the write-rate table's bounds (only at scale 1 with the table's workloads).
	windows() {
		[ -n "$mid" ] || return 0
		local w1 w2
		w1=$(($(dec_count "$from" --tenant "$1" --workload "$2") - $(dec_count "$mid" --tenant "$1" --workload "$2")))
		w2=$(dec_count "$mid" --tenant "$1" --workload "$2")
		say "$2: $w1 decisions in the first $(secs "$TEN_MS") s (table: $3), $w2 in the next $(secs $((elapsed - TEN_MS))) s (table: $4)"
		if [ "$SCALE" = 1 ] && [ "$LITERAL" = 1 ]; then
			[ "$w1" -le "$3" ] || fail "$2 wrote $w1 decisions in its first ten minutes, over the table's $3"
			[ "$w2" -le "$4" ] || fail "$2 wrote $w2 decisions in its second ten minutes, over the table's $4"
		fi
	}
	if wants 2; then
		tr=$(dec_count "$from" --tenant s2 --workload flappy --kind diagnosis)
		all=$(dec_count "$from" --tenant s2 --workload flappy)
		bound=$((6 + elapsed / REFILL_MS))
		[ "$tr" -le "$bound" ] && [ "$tr" -ge 3 ] || fail "flappy's diagnosis transitions are $tr, want 3 to $bound"
		[ "$all" = $((tr + 2)) ] || fail "flappy has $all decisions, want its $tr transitions plus 1 placement and 1 outcome"
		flips=$(vf s2 flappy flips)
		minflips=100
		[ "$LITERAL" = 1 ] && minflips=$((elapsed / 8000)) # one flip each 4 s; allow half
		[ "$flips" -ge "$minflips" ] || fail "flappy flipped $flips times, want at least $minflips"
		o=$(outcome_of s2 flappy)
		case $o in *failed*"error[R0105]"*) ;; *) fail "flappy's outcome: $o" ;; esac
		say "flappy: $flips flips, $tr diagnosis transitions (bound $bound; the prototype wrote 150 per ten minutes), $all decisions in all"
		windows s2 flappy 14 6
		# flapcall calls flappy and listens on the wrong port, so its diagnosis swings between
		# R0107 (flappy not ready) and R0105 (its own port). One bucket damps both codes.
		ctr=$(dec_count "$from" --tenant s2 --workload flapcall --kind diagnosis)
		call=$(dec_count "$from" --tenant s2 --workload flapcall)
		nx 0 decisions --from "$from" --tenant s2 --workload flapcall --kind diagnosis
		say "$OUT" | grep -q R0107 || fail "flapcall never had R0107: $OUT"
		[ "$ctr" -ge 2 ] && [ "$ctr" -le "$bound" ] || fail "flapcall's diagnosis transitions are $ctr, want 2 to $bound"
		[ "$call" = $((ctr + 2)) ] || fail "flapcall has $call decisions, want its $ctr transitions plus 1 placement and 1 outcome"
		if [ -z "$mid" ]; then
			[ "$call" -le 14 ] || fail "flapcall wrote $call decisions in $(secs "$elapsed") s, over the table's 14 per ten minutes"
		fi
		say "flapcall (calls flappy): $ctr diagnosis transitions, $call decisions in all (table: 14)"
		windows s2 flapcall 14 6
	fi
	if wants 3; then
		inst=$(vf s3 crashy instance.id)
		nx 0 history --id "$inst"
		fails=$(say "$OUT" | sed -n 's/.*failures[=: ]*\([0-9][0-9]*\).*/\1/p')
		backs=$(say "$OUT" | sed -n 's/.*backoff_ms[=: ]*\([0-9][0-9]*\).*/\1/p' | awk '$1 > 0 && $1 != last { print; last = $1 }' | tr '\n' ' ')
		say "$fails" | awk 'NR > 1 && $1 < prev { bad = 1 } { prev = $1 } END { exit bad }' || fail "crashy's failures in a row fell: $(say "$fails" | tr '\n' ' ')"
		maxf=$(say "$fails" | sort -n | tail -1)
		[ "${maxf:-0}" -ge 7 ] || fail "crashy reached $maxf failures in a row, want at least 7"
		want=""
		for b in 5000 10000 20000 40000 80000 160000 300000; do want="$want$((b / SCALE)) "; done
		case "$backs" in "$want"*) ;; *) fail "crashy's backoff_ms went $backs; want $want" ;; esac
		nx 0 decisions --from "$from" --tenant s3 --workload crashy --kind diagnosis
		say "$OUT" | grep -q R0102 && fail "a crashy diagnosis is R0102: $OUT"
		[ "$(say "$OUT" | grep -c R0104)" -ge 1 ] || fail "no R0104 for crashy: $OUT"
		opens=$(say "$OUT" | grep -vc ended)
		[ "$opens" = "$(say "$OUT" | grep -v ended | grep -c R0104)" ] || fail "a crashy diagnosis opened that is not R0104: $OUT"
		waitfor 5 'crashy exited with code 1 after it had been ready for [0-9.]+ s' view workload crashy --tenant s3
		tr=$(dec_count "$from" --tenant s3 --workload crashy --kind diagnosis)
		all=$(dec_count "$from" --tenant s3 --workload crashy)
		execs=$(vf s3 crashy instance.generation)
		[ "$all" -le $((2 * execs + tr + 1)) ] || fail "crashy has $all decisions, over 2 x $execs executions + $tr transitions + 1"
		say "crashy: failures in a row up to $maxf, backoff_ms $backs; every diagnosis R0104; $all decisions for $execs executions and $tr transitions"
		windows s3 crashy 27 10
	fi
	no_failed
	wants 2 && retire s2 flapcall flappy
	wants 3 && retire s3 crashy
	stopfake "$PA"
fi

if wants 4; then
	step "4. Wrong node; an exit while the agent is away"
	tenant s4
	fake fake-a "$FA" "$SCRIPT_A"
	PA=$FPID
	nx 0 apply -f "$EX/w4a.json" --tenant s4
	waitfor 15 '^ready$' view workload w4a --tenant s4 --field ready
	waitfor 12 '^converged$' view workload w4a --tenant s4 --field outcome.state
	inst=$(vf s4 w4a instance.id)
	from=$(field last)
	OUT=$(NEXTGEN_TOKEN="$TOKEN_fake_b" "$BIN" fake report --server "$URL" --node fake-b --instance "$inst" --generation 1 --ready 2>&1)
	CODE=$?
	say "$OUT"
	[ "$CODE" = 2 ] || fail "fake report exited $CODE, want 2"
	need "refused E0102 instance $inst is not placed on node fake-b" "fake report"
	[ "$(vf s4 w4a instance.generation)" = 1 ] && [ "$(vf s4 w4a ready)" = ready ] && [ "$(vf s4 w4a outcome.state)" = converged ] ||
		fail "w4a changed after fake-b's report"
	[ "$(dec_count "$from")" = 1 ] || fail "$(dec_count "$from") decisions since fake-b's report, want only its first join"
	nx 0 decisions --from "$from"
	need fake-b "the one decision"
	say "(a) fake-b's report was refused; the only decision since is fake-b's first join"

	nx 0 apply -f "$EX/w4b.json" --tenant s4
	waitfor 15 '^1$' view workload w4b --tenant s4 --field instance.generation
	placed=$(field last)
	old_session=$(nodef fake-a session)
	i=0
	while kill -0 "$PA" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 150 ] && fail "fake-a did not die after w4b's first ready report"
		sleep 0.1
	done
	wait "$PA" 2>/dev/null
	"$BIN" fake exit --dir "$FA" --workload w4b --code 1 || fail "fake exit"
	sleep_ms 2000
	[ "$(vf s4 w4b outcome.state)" = progressing ] || fail "w4b's outcome is $(vf s4 w4b outcome.state) while fake-a is away"
	[ "$(vf s4 w4b ready)" = unknown ] || fail "w4b reads $(vf s4 w4b ready) while fake-a is away, want unknown"
	[ "$(dec_count "$placed" --tenant s4 --workload w4b)" = 0 ] || fail "decisions written for w4b while fake-a was away"
	say "(b) while fake-a is away: w4b progressing, unknown, nothing written"
	fake fake-a "$FA" "$SCRIPT_A"
	PA=$FPID
	waitfor 15 '^converged$' view workload w4b --tenant s4 --field outcome.state
	[ "$(vf s4 w4b instance.generation)" = 2 ] || fail "w4b is at generation $(vf s4 w4b instance.generation), want 2"
	[ "$(vf s4 w4b instance.backoff_ms)" = "$((5000 / SCALE))" ] || fail "w4b's backoff is $(vf s4 w4b instance.backoff_ms) ms, want $((5000 / SCALE))"
	nx 0 decisions --from "$placed" --tenant s4 --workload w4b
	needre 'ended \(exit 1 after ready' "w4b's decisions"
	o=$(outcome_of s4 w4b)
	case $o in *"generation 2"*) ;; *) fail "w4b's outcome does not copy generation 2: $o" ;; esac
	s=$(say "$o" | sed -n 's/.*session \([0-9.]*\).*/\1/p')
	session_gt "$s" "$old_session" || fail "w4b converged in session $s, not newer than $old_session"
	say "after the restart: generation 1's exit recorded, generation 2 placed after $(vf s4 w4b instance.backoff_ms) ms, converged in session $s (fake-a died in $old_session)"
	no_failed
	retire s4 w4a w4b
	stopfake "$PA"
fi

if wants 5; then
	step "5. A replaced agent after a restart"
	tenant s5
	fake fake-c "$WORK/c1" z5=ok
	C1=$FPID
	nx 0 apply -f "$EX/z5.json" --tenant s5
	waitfor 15 '^converged$' view workload z5 --tenant s5 --field outcome.state
	kill -STOP "$C1"
	# A new key under the node's name needs a token added after the recorded key was last seen
	# live (S0111, plans/node-link.md N3): C2 gets one added once C1 is stopped.
	sleep_ms 200
	TOKEN_fake_c=$("$BIN" token add --file "$TOK" --node fake-c | tail -1)
	[ -n "$TOKEN_fake_c" ] || fail "token add --node fake-c printed no token"
	fake fake-c "$WORK/c2" z5=ok
	C2=$FPID
	inc2=""
	i=0
	while [ -z "$inc2" ]; do
		i=$((i + 1))
		[ $i -gt 50 ] && fail "C2 made no incarnation"
		sleep 0.1
		inc2=$(cat "$WORK/c2/incarnation" 2>/dev/null)
	done
	waitfor $(((EXPIRY_MS * 3) / 1000 + 5)) "^$inc2\$" node fake-c --field incarnation
	grep -q '^refused S0101' "$WORK/c2/log" || fail "C2 was not refused first: $(cat "$WORK/c2/log")"
	grep -q '^welcomed' "$WORK/c2/log" || fail "C2 was not welcomed: $(cat "$WORK/c2/log")"
	waitfor 10 '^2$' view workload z5 --tenant s5 --field instance.generation
	t_gen2=$(now_ms)
	[ "$(vf s5 z5 instance.failures)" = 0 ] || fail "z5's failures are $(vf s5 z5 instance.failures)"
	say "C2 refused with S0101, then welcomed; z5 restarted on C2 at generation 2 as lost"
	kill9
	kill -STOP "$C2"
	kill -CONT "$C1"
	start
	restarted=$(field last)
	sleep_ms 2000
	i=0
	while kill -0 "$C1" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt 100 ] && fail "C1 did not exit after the restart"
		sleep 0.1
	done
	t_stop=$(now_ms)
	wait "$C1"
	c1code=$?
	[ "$c1code" = 3 ] || fail "C1 exited $c1code, want 3"
	grep -Eq '^refused S0102 .*replaced' "$WORK/c1/log" || fail "C1 was not refused S0102: $(tail -5 "$WORK/c1/log")"
	grep -q 'replaced by another agent; stopped 1 instances' "$WORK/c1/log" || fail "C1 did not stop its instance: $(tail -5 "$WORK/c1/log")"
	[ "$(nodef fake-c refusals)" -ge 1 ] || fail "no refusals for fake-c"
	[ -z "$(nodef fake-c session)" ] || fail "fake-c has session $(nodef fake-c session) before C2 returns"
	kill -CONT "$C2"
	waitfor 10 '.' node fake-c --field session
	[ "$(nodef fake-c incarnation)" = "$inc2" ] || fail "fake-c's incarnation is no longer C2's"
	[ "$(vf s5 z5 instance.generation)" = 2 ] || fail "z5 left generation 2"
	[ "$(dec_count "$restarted" --tenant s5 --workload z5)" = 0 ] || fail "decisions for z5 since the restart"
	say "after the restart: C1 refused S0102, stopped 1 instance, exited 3; C2 back in session $(nodef fake-c session), z5 still at generation 2"
	say "overlap: C2's generation 2 started $(secs $((t_stop - t_gen2))) s before C1 stopped (C1 was stopped by SIGSTOP all that time)"
	no_failed
	retire s5 z5
	stopfake "$C2"
fi

if wants 6; then
	step "6. A second agent under one name"
	tenant s6
	fake fake-d "$WORK/d1" d6=ok
	D1=$FPID
	nx 0 apply -f "$EX/d6.json" --tenant s6
	waitfor 15 '^converged$' view workload d6 --tenant s6 --field outcome.state
	from=$(field last)
	fake fake-d "$WORK/d2" d6=ok
	D2=$FPID
	sleep 5
	grep -q '^refused S0101 node fake-d has a live session' "$WORK/d2/log" || fail "D2 was not refused S0101: $(cat "$WORK/d2/log")"
	grep -q '^welcomed' "$WORK/d2/log" && fail "D2 was welcomed while D1 lives"
	grep '^refused' "$WORK/d2/log" | grep -v S0101 && fail "D2 had another refusal"
	[ "$(dec_count "$from")" = 0 ] || fail "decisions written while D2 was refused"
	inc2=$(cat "$WORK/d2/incarnation")
	t0=$(now_ms)
	kill -9 "$D1"
	wait "$D1" 2>/dev/null
	# D1 is gone, so D2's takeover is now legitimate. A new key under a recorded name needs a
	# token added after the old key was last seen (S0111, plans/node-link.md N3), so D2 restarts
	# with one: the same directory, so the same key and incarnation.
	sleep_ms 200
	TOKEN_fake_d=$("$BIN" token add --file "$TOK" --node fake-d | tail -1)
	[ -n "$TOKEN_fake_d" ] || fail "token add --node fake-d printed no token"
	stopfake "$D2"
	fake fake-d "$WORK/d2" d6=ok
	D2=$FPID
	waitfor 10 "^$inc2\$" node fake-d --field incarnation
	took=$(($(now_ms) - t0))
	[ "$took" -ge "$EXPIRY_MS" ] && [ "$took" -le $((EXPIRY_MS * 3 / 2)) ] || fail "D2 took over after $took ms, want $EXPIRY_MS to $((EXPIRY_MS * 3 / 2))"
	[ "$(dec_count "$from" --kind node_session)" = 1 ] || fail "want one node_session decision"
	waitfor 10 '^2$' view workload d6 --tenant s6 --field instance.generation
	nx 0 decisions --from "$from" --tenant s6 --workload d6
	need lost "d6's restart"
	[ "$(vf s6 d6 instance.backoff_ms)" = 0 ] && [ "$(vf s6 d6 instance.failures)" = 0 ] || fail "d6 backed off or counted a failure"
	say "D2 took over $(secs "$took") s after D1 died, with one node_session decision; d6 at generation 2 as lost, no backoff"
	no_failed
	retire s6 d6
	stopfake "$D2"
fi

if wants 7; then
	step "7. What happened to the change"
	tenant s7
	fake fake-e "$WORK/e" web=late:3s
	E=$FPID
	nx 0 approve -f "$EX/web7.json" --tenant s7
	A1=$(uuid "$(line 'approval ')")
	[ -n "$A1" ] || fail "approve printed no approval: $OUT"
	nx 0 test crash reply-before
	R=$("$BIN" id)
	nx 4 apply --approval "$A1" --request-id "$R" --tenant s7
	dead
	start
	waitfor 15 '^1$' view workload web --tenant s7 --field instance.generation
	[ "$(vf s7 web instance.node)" = fake-e ] || fail "web/0 is not on fake-e"
	W1=$(getf s7 workload web id)
	kill9
	kill -STOP "$E"
	start
	nx 0 apply --approval "$A1" --request-id "$R" --tenant s7
	say "$OUT"
	need replayed "the retry"
	C1=$(uuid "$(line 'changeset ')")
	nx 0 delete workload web --tenant s7
	C2=$(uuid "$(line 'changeset ')")
	nx 0 apply -f "$EX/web7b.json" --tenant s7
	C3=$(uuid "$(line 'changeset ')")
	W2=$(getf s7 workload web id)
	[ "$W1" != "$W2" ] || fail "the new web has the old identity"
	cont=$(field last)
	kill -CONT "$E"
	waitfor 20 '^converged$' view workload web --tenant s7 --field outcome.state
	[ "$(vf s7 web instance.node)" = fake-e ] || fail "the new web is not on fake-e"
	nx 0 explain --changeset "$C1"
	say "$OUT"
	needre "^ *workload web $W1: retired" "explain"
	need "the name is now $W2" "explain"
	needre '^ *applied: rev 1\.1' "explain"
	needre "^ *outcome: superseded by $C2" "explain"
	needre '^ *decision.*controller:instances.*generation 1.*fake-e' "explain"
	needre '^ *ran: generation 1 on fake-e: late report .*counted for nothing \(E0105' "explain"
	needre '^ *missing: reports from before this control plane started at [0-9:.]+ \(index [0-9.]+\) are not kept: generation 1 on fake-e$' "explain"
	[ "$(say "$OUT" | grep -c 'not kept')" = 1 ] || fail "explain says more than once what a restart lost"
	say "$OUT" | grep '^ *outcome:' | grep -q converged && fail "W1's outcome converged"
	nx 0 decisions --from "$cont" --target "$W1"
	# W1's retirement finishes after the reconnect: its instance stopped, then the tombstone,
	# then the delete's outcome. Nothing else, and no decision makes W1's instance ready.
	say "$OUT" | grep -v 'controller:instances .*\[update instance [^ ]* stopped' |
		grep -v 'controller:retirement .*\[tombstone workload web retired\]' |
		grep -v 'controller:outcomes .*\[update outcome [^ ]* converged\]' | grep -q . &&
		fail "decisions for W1 after the reconnect: $OUT"
	[ "$(say "$OUT" | grep -c 'controller:instances')" -le 1 ] || fail "more than one instance decision for W1 after the reconnect: $OUT"
	# After a restart, with fake-e stopped so nothing new is counted, explain still tells W2's
	# convergence from its outcome's decision and does not call the converging report missing.
	kill -STOP "$E"
	kill9
	start
	nx 0 explain --changeset "$C3"
	needre '^ *outcome: converged at .*: generation 1 on fake-e, session [0-9.]+, report [0-9]+' "explain after a restart"
	needre "^ *ran: generation 1 on fake-e: ready for [0-9]+ ms \\(session [0-9.]+, report [0-9]+\\), as the outcome's decision records it" "explain after a restart"
	needre '^ *missing: reports from before this control plane started .* are not kept: generation 1 on fake-e$' "explain after a restart"
	say "$OUT" | grep -q 'no counted report' && fail "explain calls W2's converging report missing: $OUT"
	kill -CONT "$E"
	say "explain names W1 retired, its name now W2, superseded by $C2, a late report counted for nothing; W2 converged on fake-e, told from its decision after a restart"
	no_failed
	retire s7 web
	stopfake "$E"
fi

if wants 8; then
	step "8. Renaming a protocol field"
	SCHEMA=$ROOT/internal/nodeproto/schema.go
	if ! command -v go >/dev/null 2>&1 || [ ! -f "$SCHEMA" ]; then
		say "SKIP 8: needs go and the source"
		SKIPPED="8"
	else
		nx 0 debug protocol --check
		need ok "debug protocol --check"
		needre 'sha256:[0-9a-f]{64}' "debug protocol --check"
		H0=$("$BIN" debug protocol --hash)
		NEWEST=$("$BIN" debug protocol --newest)
		ABOVE=$((NEWEST + 1))
		re='^\([[:space:]]*\)PortsAccepting\([[:space:]]*\)\[\]PortResult\([[:space:]]*\)`json:"ports_accepting"`'
		sed "s/$re/\1PortsOpen\2[]PortResult\3\`json:\"ports_accepting\"\`/" "$SCHEMA" >"$WORK/schema-a.go"
		sed "s/$re/\1PortsAccepting\2[]int\3\`json:\"ports_accepting\"\`/" "$SCHEMA" >"$WORK/schema-b.go"
		sed "s/$re/\1PortsAccepting\2[]PortResult\3\`json:\"open_ports\"\`/" "$SCHEMA" >"$WORK/schema-c.go"
		for v in a b c; do
			cmp -s "$SCHEMA" "$WORK/schema-$v.go" && fail "overlay $v changed nothing: the PortsAccepting line is not as expected"
			printf '{"Replace": {"%s": "%s"}}\n' "$SCHEMA" "$WORK/schema-$v.go" >"$WORK/overlay-$v.json"
			(cd "$ROOT" && nice -n 19 go build -p 2 -overlay "$WORK/overlay-$v.json" -o "$WORK/nextgen-$v" ./cmd/nextgen) >"$WORK/build-$v.txt" 2>&1
			CODE=$?
			if [ "$v" = c ]; then
				[ "$CODE" = 0 ] || fail "overlay c did not build: $(cat "$WORK/build-c.txt")"
			else
				[ "$CODE" != 0 ] || fail "overlay $v built"
				grep -q 'internal/evidence/' "$WORK/build-$v.txt" && grep -q 'internal/fakenode/' "$WORK/build-$v.txt" ||
					fail "overlay $v's errors do not name both internal/evidence/ and internal/fakenode/: $(cat "$WORK/build-$v.txt")"
				say "($v) does not build; the errors name internal/evidence/ and internal/fakenode/:"
				grep -E 'internal/(evidence|fakenode)/' "$WORK/build-$v.txt" | head -4
			fi
		done
		"$WORK/nextgen-c" debug protocol --sample report | grep -q '"open_ports"' || fail "(c)'s sample report has no open_ports"
		H1=$("$WORK/nextgen-c" debug protocol --hash)
		[ "$H0" != "$H1" ] || fail "(c) has the same schema hash"
		# (c) changed the schema without a new protocol version: its own check names the pin.
		OUT=$("$WORK/nextgen-c" debug protocol --check 2>&1) && fail "(c)'s debug protocol --check passed: $OUT"
		need "is not the pin for protocol version $NEWEST, $H0" "(c)'s debug protocol --check"
		say "(c) debug protocol --check: $OUT"
		# (c)'s own server and fake node, on a store of their own.
		stop
		D8=$WORK/s8
		serve "$WORK/nextgen-c" "$D8"
		P8=$PID
		URL8="http://$(cat "$D8/nextgen.addr")"
		OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$WORK/nextgen-c" apply -f "$(ex s8 tenant.json)" --tenant root --dir "$D8" 2>&1) || fail "tenant s8: $OUT"
		fake fake-a "$WORK/fake8" "listener=listen:9090,good=ok" "$WORK/nextgen-c" "$URL8"
		F8=$FPID
		OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$WORK/nextgen-c" apply -f "$EX/p8.json" --tenant s8 --dir "$D8" 2>&1) || fail "p8: $OUT"
		i=0
		while :; do
			OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$WORK/nextgen-c" view workload listener --tenant s8 --dir "$D8" 2>&1)
			good=$(NEXTGEN_TOKEN=$TOKEN_owner "$WORK/nextgen-c" view workload good --tenant s8 --field outcome.state --dir "$D8" 2>&1)
			has "the instance listens on 9090" && [ "$good" = converged ] && break
			i=$((i + 1))
			[ $i -gt 150 ] && fail "(c): listener's view: $OUT; good: $good"
			sleep 0.1
		done
		say "(c) builds: the wire name is open_ports, listener's R0105 still says the instance listens on 9090, and good converged"
		stopfake "$F8"
		# The mixed pair: (c)'s server, the original fake node.
		fake fake-b "$WORK/fake8b" good=ok "$BIN" "$URL8"
		F8B=$FPID
		i=0
		until grep -q '^refused S0105' "$WORK/fake8b/log"; do
			i=$((i + 1))
			[ $i -gt 100 ] && fail "the mixed pair was not refused S0105: $(cat "$WORK/fake8b/log")"
			sleep 0.1
		done
		l=$(grep '^refused S0105' "$WORK/fake8b/log" | head -1)
		case $l in *"$H0"*"$H1"* | *"$H1"*"$H0"*) ;; *) fail "S0105 does not name both hashes: $l" ;; esac
		say "the mixed pair: $l"
		stopfake "$F8B"
		kill -TERM "$P8"
		wait "$P8"
		PID=""
		start
		# An agent offering only a version above the newest pin: no version in common.
		FAKEFLAGS="--protocol $ABOVE-$ABOVE" fake fake-b "$WORK/fake8v" good=ok
		F8V=$FPID
		i=0
		until grep -q '^refused S0106' "$WORK/fake8v/log"; do
			i=$((i + 1))
			[ $i -gt 100 ] && fail "an agent offering $ABOVE-$ABOVE was not refused S0106: $(cat "$WORK/fake8v/log")"
			sleep 0.1
		done
		l=$(grep '^refused S0106' "$WORK/fake8v/log" | head -1)
		case $l in *"the agent speaks $ABOVE-$ABOVE, the control plane "*"-$NEWEST"*) ;; *) fail "S0106 does not name both ranges: $l" ;; esac
		say "a fake offering $ABOVE-$ABOVE: $l"
		stopfake "$F8V"
		# Releases: a control plane built two releases above this tree's bootstraps a store at
		# that cluster version (CV). The file names below say 5, from when this tree was release 3.
		REL=$ROOT/internal/release/release.go
		RV=$(sed -n 's/^const Version = \([0-9][0-9]*\)$/\1/p' "$REL")
		[ -n "$RV" ] || fail "release.go names no Version"
		CV=$((RV + 2))
		sed "s/^const Version = $RV\$/const Version = $CV/" "$REL" >"$WORK/release5.go"
		cmp -s "$REL" "$WORK/release5.go" && fail "the release overlay changed nothing: release.go is not as expected"
		printf '{"Replace": {"%s": "%s"}}\n' "$REL" "$WORK/release5.go" >"$WORK/overlay-r5.json"
		(cd "$ROOT" && nice -n 19 go build -p 2 -overlay "$WORK/overlay-r5.json" -o "$WORK/nextgen-r5" ./cmd/nextgen) >"$WORK/build-r5.txt" 2>&1 ||
			fail "the release $CV build failed: $(cat "$WORK/build-r5.txt")"
		stop
		D8R=$WORK/s8r
		serve "$WORK/nextgen-r5" "$D8R"
		P8R=$PID
		URL8R="http://$(cat "$D8R/nextgen.addr")"
		# This tree's release is below that cluster version minus one: refused S0107. The fake
		# node is given no --release, so the line it is refused with pins that a fake node's
		# default release is this tree's release.Version.
		fake fake-b "$WORK/fake8r" good=ok "$BIN" "$URL8R"
		F8R=$FPID
		i=0
		until grep -q '^refused S0107' "$WORK/fake8r/log"; do
			i=$((i + 1))
			[ $i -gt 100 ] && fail "a release $RV agent was not refused S0107 by a cluster at version $CV: $(cat "$WORK/fake8r/log")"
			sleep 0.1
		done
		l=$(grep '^refused S0107' "$WORK/fake8r/log" | head -1)
		need_in() { case $1 in *"$2"*) ;; *) fail "$3: $1" ;; esac; }
		need_in "$l" "release $RV is below the cluster version $CV minus one" "S0107 does not name this tree's release and the cluster version"
		say "a fake with no --release (release $RV, this tree's) at cluster version $CV: $l"
		stopfake "$F8R"
		# Two releases above the cluster version is above it plus one: welcomed, and takes no work.
		FAKEFLAGS="--release $((CV + 2))" fake fake-b "$WORK/fake8s" good=ok "$BIN" "$URL8R"
		F8S=$FPID
		i=0
		until grep -q '^takes no work' "$WORK/fake8s/log"; do
			i=$((i + 1))
			[ $i -gt 100 ] && fail "a release $((CV + 2)) agent took work at cluster version $CV: $(cat "$WORK/fake8s/log")"
			sleep 0.1
		done
		grep -q '^welcomed' "$WORK/fake8s/log" && fail "a release $((CV + 2)) agent opened a session: $(cat "$WORK/fake8s/log")"
		say "a release $((CV + 2)) fake at cluster version $CV: $(grep '^takes no work' "$WORK/fake8s/log" | head -1)"
		stopfake "$F8S"
		kill -TERM "$P8R"
		wait "$P8R"
		PID=""
		start
	fi
fi

if wants 9; then
	step "9. The control plane returns from a long pause"
	tenant s9
	fake fake-f "$WORK/fa9" "h1=ok,h2=ok,h3=ok,p9=late:3s,q9=late:3s"
	A=$FPID
	nx 0 apply -f "$EX/s9.json" --tenant s9
	for h in h1 h2 h3; do waitfor 15 '^converged$' view workload "$h" --tenant s9 --field outcome.state; done
	incA=$(cat "$WORK/fa9/incarnation")
	fake fake-f "$WORK/f2" "h1=ok"
	F2=$FPID
	hs=""
	for h in h1 h2 h3; do hs="$hs $(vf s9 "$h" instance.generation)/$(vf s9 "$h" outcome.changeset)"; done
	# check9 NAME FROM: the checks both halves share.
	check9() {
		local w=$1 from=$2 h now n
		waitfor 10 '^converged$' view workload "$w" --tenant s9 --field outcome.state
		now=""
		for h in h1 h2 h3; do now="$now $(vf s9 "$h" instance.generation)/$(vf s9 "$h" outcome.changeset)"; done
		[ "$now" = "$hs" ] || fail "h1 to h3 changed: [$hs] -> [$now]"
		for h in h1 h2 h3; do [ "$(vf s9 "$h" outcome.state)" = converged ] || fail "$h is $(vf s9 "$h" outcome.state)"; done
		[ "$(dec_count "$from" --tenant s9 --kind diagnosis)" = 0 ] || fail "a diagnosis opened"
		[ "$(nodef fake-f incarnation)" = "$incA" ] || fail "fake-f changed agent"
		grep -q '^welcomed' "$WORK/f2/log" && fail "F2 opened a session"
		grep '^refused' "$WORK/f2/log" | grep -v S0101 && fail "F2 had another refusal"
		n=$(dec_count "$from")
		[ "$n" -le 1 ] || fail "$n decisions since $from, want at most 1"
		if [ "$n" = 1 ]; then
			nx 0 decisions --from "$from"
			has "$w" && has converged || fail "the one decision is not $w's outcome converging: $OUT"
		fi
		say "$w converged though the 8 s deadline passed during the pause; $n decision since (bound: 0 per node plus 1); h1 to h3 unchanged; F2 only refused S0101"
	}

	nx 0 apply -f "$EX/p9.json" --tenant s9
	waitfor 10 '^1$' view workload p9 --tenant s9 --field instance.generation
	[ "$(vf s9 p9 ready)" != ready ] || fail "p9 is ready already"
	from=$(field last)
	pauses=$(field pauses)
	kill -STOP "$PID"
	sleep 12
	kill -CONT "$PID"
	sleep_ms $((GRACE_MS + 2000))
	[ "$(field pauses)" = $((pauses + 1)) ] || fail "pauses went from $pauses to $(field pauses)"
	lp=$(field last_pause_ms)
	[ "$lp" -ge 11000 ] && [ "$lp" -le 13000 ] || fail "last_pause_ms is $lp, want 11000 to 13000"
	check9 p9 "$from"
	say "(a) the server paused $(secs "$lp") s"

	nx 0 apply -f "$EX/q9.json" --tenant s9
	waitfor 10 '^1$' view workload q9 --tenant s9 --field instance.generation
	from=$(field last)
	kill9
	kill -STOP "$A"
	sleep 12
	start
	sleep 2
	kill -CONT "$A"
	sleep_ms $((GRACE_MS + 2000))
	check9 q9 "$from"
	say "(b) after a kill -9 and a restart while the agent was stopped: F2 was refused while fake-f was awaiting"
	no_failed
	retire s9 h1 h2 h3 p9 q9
	stopfake "$F2"
	stopfake "$A"
fi

if wants 9L; then
	PAUSE_S=${STAGE2_PAUSE_S:-2400}
	step "9L. The owner's incident: a $PAUSE_S s pause, unscaled, over 5 nodes and 20 healthy instances"
	tenant sl
	names=""
	for i in $(seq -w 1 20); do names="$names l$i"; done
	script=$(for n in $names; do printf '%s=ok,' "$n"; done)
	script=${script%,}
	# Nodes start from fake-e down to fake-a, each given four workloads once its session opens:
	# four instances on each node. Placement takes the placeable node with the least declared
	# memory placed on it, ties by name (plans/second-node.md, slice P), and the new node has
	# none, so it takes all four; before slice P it took the smallest name, which the new node
	# also has.
	LF=""
	set -- $names
	for n in e d c b a; do
		fake "fake-$n" "$WORK/l-$n" "$script"
		LF="$LF $FPID"
		waitfor 30 '.' node "fake-$n" --field session
		cs="$WORK/sl-$n.json"
		printf '{"changes": [' >"$cs"
		sep=""
		for w in "$1" "$2" "$3" "$4"; do
			printf '%s\n  {"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3600"], "ready_within": "1s", "ports": [{"port": 8080}]}}' "$sep" "$w" >>"$cs"
			sep=","
		done
		printf ']}\n' >>"$cs"
		nx 0 apply -f "$cs" --tenant sl
		for w in "$1" "$2" "$3" "$4"; do waitfor 120 '^converged$' view workload "$w" --tenant sl --field outcome.state; done
		shift 4
	done
	# snap: each instance's node, identity, generation and state, and its outcome's changeset.
	snap() { for n in $names; do printf '%s %s %s %s %s %s\n' "$n" "$(vf sl "$n" instance.node)" "$(vf sl "$n" instance.id)" "$(vf sl "$n" instance.generation)" "$(vf sl "$n" instance.state)" "$(vf sl "$n" outcome.changeset)"; done; }
	before=$(snap)
	say "placed: $(say "$before" | awk '{ c[$2]++ } END { for (k in c) printf "%s %d, ", k, c[k] }' | sed 's/, $//')"
	from=$(field last)
	pauses=$(field pauses)
	kill -STOP "$PID"
	say "paused the server at $(date -u +%H:%M:%S) for $PAUSE_S s"
	sleep "$PAUSE_S"
	kill -CONT "$PID"
	say "resumed at $(date -u +%H:%M:%S); watching $(secs "$TEN_MS") s"
	sleep_ms "$TEN_MS"
	[ "$(field pauses)" = $((pauses + 1)) ] || fail "pauses went from $pauses to $(field pauses)"
	lp=$(field last_pause_ms)
	say "last_pause_ms $lp; decision_refusals $(field decision_refusals), decision_resends $(field decision_resends), decision_longest_wait_ms $(field decision_longest_wait_ms)"
	after=$(snap)
	[ "$after" = "$before" ] || fail "an instance moved, restarted or changed outcome: $(diff <(say "$before") <(say "$after") | grep '^[<>]')"
	for n in $names; do [ "$(vf sl "$n" outcome.state)" = converged ] || fail "$n's outcome is $(vf sl "$n" outcome.state)"; done
	[ "$(dec_count "$from" --tenant sl --kind diagnosis)" = 0 ] || fail "a diagnosis opened"
	nx 0 decisions --from "$from"
	all=$OUT
	n=$(dec_count "$from")
	say "every decision written from the pause to ten minutes after the resume ($n; bound: 1 per node for a takeover, here 0):"
	say "$all" | sed 's/^/    /'
	[ "$n" -le 5 ] || fail "$n decisions after the resume, over 1 per node"
	say "no instance replaced or restarted; all 20 outcomes still converged; $n decisions"
	no_failed
	retire sl $names
	for p in $LF; do stopfake "$p"; done
fi

if wants 10; then
	# A secret's value never reaches the store, the kept log, log read or a log (home trial
	# slice 4). The marker is random and never printed; the step feeds it on stdin through a
	# pipe, so no file of the script's holds it.
	step "10. A secret's value stays out of the store"
	tenant s10
	MARK="nextgen-secret-marker-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
	nx 0 secret set db --tenant s10 --plan < <(printf '%s' "$MARK")
	need "+ secret db (new)" "the first plan"
	need "secret root/s10/db: would be version 1" "the first plan"
	need "field value: set, 46 bytes" "the first plan"
	nx 0 secret set db --tenant s10 < <(printf '%s' "$MARK")
	need "secret root/s10/db: version 1" "secret set"
	# A set never compares with the value held: the same value again plans, and makes, a new
	# version, and the plan of it reads as the plan of any other value does.
	nx 0 secret set db --tenant s10 --plan < <(printf '%s' "$MARK")
	need "secret root/s10/db: would be version 2" "a plan of the same value"
	need "version (field 1): 1 -> 2" "a plan of the same value"
	has "unchanged" && fail "a plan says the value offered is the value held: $OUT"
	nx 0 secret set db --tenant s10 --plan < <(printf '%s' "$MARK.2")
	need "field value: set, 48 bytes" "a plan of another value"
	need "version (field 1): 1 -> 2" "a plan of another value"
	nx 0 secret set db --tenant s10 < <(printf '%s' "$MARK")
	need "secret root/s10/db: version 2" "the same value again"
	printf '{"changes":[{"op":"put","kind":"secret","name":"db2","fields":{"version":1,"versions":{}}}]}' >"$WORK/secret.json"
	nx 2 apply -f "$WORK/secret.json" --tenant s10
	need "error[P0403]" "a secret object put by apply"
	say "plan names the field and its size and never the value; a second set of the same value is version 2, as any value would be; apply of a secret object is refused P0403"
	nx 0 snapshot
	stop
	"$BIN" log read --dir "$D" --from 1 >/dev/null 2>&1 || fail "log read failed"
	n=$("$BIN" log read --dir "$D" --from 1 2>&1 | grep -cF -- "$MARK")
	[ "$n" = 0 ] || fail "log read shows the marker on $n lines"
	hits=$(grep -rlF -- "$MARK" "$WORK" 2>/dev/null)
	[ -z "$hits" ] || fail "the marker is in: $hits"
	say "the marker is in no file under the work directory (the store, its kept log and snapshots, the server's and the fakes' logs) and not in log read"
	start
	got=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal db --tenant s10 --version 1 --dir "$D" 2>/dev/null)
	[ "$got" = "$MARK" ] || fail "after a restart, reveal did not print version 1's value"
	got=""
	say "after a restart the server reads version 1 again: its writer's reveal prints the value set"
	no_failed
	# The root key kept outside the store's directory (--secret-key): a second server, on its own
	# store, makes the key where it is told, mode 600, and none beside the store; after a
	# restart it reads its secret again.
	MAIN=$PID
	D10=$WORK/d10k
	KEY10=$WORK/keys10/root.key
	mkdir -p "$WORK/keys10"
	k10() { OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D10" 2>&1) || fail "nextgen $* (key outside the store): $OUT"; }
	serve "$BIN" "$D10" --secret-key "$KEY10"
	k10 apply -f "$(ex s10k tenant.json)" --tenant root
	k10 secret set db --tenant s10k < <(printf '%s' "$MARK")
	need "secret root/s10k/db: version 1" "secret set with the key outside the store"
	[ -f "$KEY10" ] || fail "no key at $KEY10"
	[ "$(ls -l "$KEY10" | cut -c1-10)" = "-rw-------" ] || fail "the key's mode: $(ls -l "$KEY10")"
	[ -e "$D10/secrets.key" ] && fail "a key beside the store as well as at --secret-key"
	[ -e "$D/secrets.key" ] && fail "a key in the main store's directory"
	stop
	serve "$BIN" "$D10" --secret-key "$KEY10"
	got=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal db --tenant s10k --dir "$D10" 2>/dev/null)
	[ "$got" = "$MARK" ] || fail "after a restart, key outside the store, reveal did not print the value"
	got=""
	stop
	PID=$MAIN
	say "with --secret-key outside the store's directory: the key is made there, mode 600, none beside the store, and a restart reads the secret again"
fi

if wants 11; then
	# The edge (home trial slice 3, and domains): the gateway, route and domain kinds. Plan
	# refuses a route this release cannot serve as declared, each with a route diagnosis, and
	# shows every value a default filled. The fake node receives the gateway and its route.
	step "11. A route: its diagnoses at plan time, its defaults shown, and the gateway on the node"
	tenant s11
	P=$EX/page.json
	# rplan WANT SED: plan the page with an edit; output in $OUT.
	rplan() { sed "$2" "$P" >"$WORK/page11.json"; nx "$1" plan -f "$WORK/page11.json" --tenant s11; }
	rplan 2 ''
	need "error[R0206] page.gateway: no gateway serves it in tenant root/s11" "the page before any gateway"
	need "error[R0201] page.host: no declared domain covers page.home.example.com" "the page before any domain"
	need "help: in order: declare the domain, a domain object for home.example.com in the root tenant; or set certificate: cluster" "R0201's fixes, in order"
	printf '%s' "not-a-real-tsig-key" | nx 0 secret set dns --tenant root
	nx 0 apply -f "$EX/edge.json" --tenant root
	need "insert gateway home" "the edge's setup"
	need "insert domain home" "the edge's setup"
	rplan 2 's/"who": "public"/"who": "public", "gateway": "nope"/'
	need "error[R0206] page.gateway" "a route naming no gateway"
	need "it names nope, which is not a gateway in the root tenant" "R0206's facts"
	rplan 2 's/, "who": "public"//'
	need "error[R0211] page.who: gateway home has no sign-in host" "who left to its default, members, on a gateway with no sign-in host"
	rplan 2 's/"who": "public"/"who": "signed-in"/'
	need "error[R0211] page.who: gateway home has no sign-in host" "who signed-in with no identity provider, on a gateway with no sign-in host"
	rplan 2 's/"who": "public"/"who": "public", "where": "internet"/'
	need "error[R0205] page.where: where internet needs" "where internet"
	rplan 2 's/page.home.example.com/page.example.org/'
	need "error[R0201] page.host: no declared domain covers page.example.org" "a host outside every domain"
	need "the declared domains: home.example.com" "R0201's facts"
	rplan 2 's/page.home.example.com/a.page.home.example.com/'
	need "error[R0202] page.host: a.page.home.example.com is more than one label below home.example.com" "a host too deep"
	need "such as a-page.home.example.com" "R0202's fix"
	rplan 2 's/"port": 8080, "who"/"port": 9999, "who"/'
	need "error[R0204] page.port: page does not declare port 9999" "a port the workload lacks"
	need "it declares: 8080" "R0204's facts"
	rplan 2 's/"who": "public"/"who": "public", "certificate": "cluster"/'
	need "error[R0215] page.certificate: page.home.example.com is not under (none: no domain has certificates: cluster), the cluster's own domain" "certificate cluster"
	rplan 2 's/"who": "public"/"who": "public", "certificate": "own"/'
	need "error[R0207] page.certificate: certificate own needs" "certificate own"
	say "plan refuses R0201, R0202, R0204, R0205 (internet), R0211 (members, and signed-in with no identity provider, on a gateway with no sign-in host), R0206, R0215 (cluster, with no cluster domain) and R0207 (own), each with its facts and fix"
	nx 0 plan -f "$P" --tenant s11
	need "ports (field 3) = [{\"port\":8080,\"protocol\":\"tcp\"}]    (default protocol)" "the page's plan"
	need 'isolation (field 5) = "sandbox"    (default)' "the page's plan"
	need 'stop_grace (field 10) = 10000    (default)' "the page's plan"
	need 'where (field 6) = "private"    (default)' "the page's plan"
	need "gateway: home, the tenant's default" "the page's plan"
	need "certificate: shared, *.home.example.com of domain home, issued by DNS challenge from acme-v02.api.letsencrypt.org" "the page's plan"
	need "its limits: one key for every route under home.example.com" "the page's plan"
	say "the five-line page plans with its defaults shown:"
	say "$OUT" | grep -E 'default|gateway:|certificate:|served:' | sed 's/^/    /'
	nx 0 apply -f "$P" --tenant s11
	printf '{"changes":[{"op":"put","kind":"route","name":"page2","fields":{"host":"page.home.example.com","to":"page","port":8080,"who":"public"}}]}' >"$WORK/page2.json"
	nx 2 plan -f "$WORK/page2.json" --tenant s11
	need "error[R0203] page2.host: page.home.example.com is already routed by root/s11/page" "a second route for the host"
	printf '{"changes":[{"op":"put","kind":"workload","name":"page","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8081}]}}]}' >"$WORK/page-port.json"
	nx 2 plan -f "$WORK/page-port.json" --tenant s11
	need "error[R0204] page.port: page does not declare port 8080" "a workload change that leaves the route's port"
	say "R0203 refuses a second route for the host; R0204 refuses a workload change that drops the route's port"
	# f11 is a new directory under fake-f, so a new key, and a new key under a
	# recorded name needs a token added after the old key was last seen (S0111, plans/node-link.md N3).
	TOKEN_fake_f=$("$BIN" token add --file "$TOK" --node fake-f | tail -1)
	[ -n "$TOKEN_fake_f" ] || fail "token add --node fake-f printed no token"
	fake fake-f "$WORK/f11" page=listen:8080
	F11=$FPID
	i=0
	until grep -q "route s11/page page.home.example.com -> page port 8080, who public, where private, 1 backends" "$WORK/f11/log"; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the fake node did not receive the route with its backend: $(cat "$WORK/f11/log")"
		sleep 0.1
	done
	grep -q "gateway home built-in at 192.0.2.10 (private), 1 routes" "$WORK/f11/log" || fail "the fake node's gateway line: $(cat "$WORK/f11/log")"
	say "the fake node receives, over protocol version $("$BIN" debug protocol --newest):"
	grep -E '^(gateway|  route)' "$WORK/f11/log" | tail -2 | sed 's/^/    /'
	stopfake "$F11"
	no_failed
fi

if wants 12; then
	# Volumes (home trial C1): a pinned volume is made and attached on the node that first runs
	# its workload, and the workload stays there. Plan says so when the volume is chosen, and
	# refuses a second workload attaching it and a delete while a workload names it.
	step "12. A pinned volume: made and attached on its node, never moved, and its refusals; a node restart"
	tenant s12
	printf '{"changes":[{"op":"put","kind":"volume","name":"db","fields":{"class":"pinned","size":"1Gi"}},{"op":"put","kind":"workload","name":"pg","fields":{"image":"docker.io/library/postgres:17","ports":[{"port":5432}],"mounts":[{"volume":"db","path":"/var/lib/postgresql"}]}}]}' >"$WORK/pg12.json"
	nx 0 plan -f "$WORK/pg12.json" --tenant s12
	need "volume db is pinned (1Gi): its node is chosen at the first placement and then fixed; the workload runs only there and cannot be moved live" "the plan of a workload with a pinned volume"
	say "plan, when the volume is chosen:"
	line "    volume db is pinned" | sed 's/^ */    /'
	nx 0 apply -f "$WORK/pg12.json" --tenant s12
	fake fake-g "$WORK/f12" "pg=listen:5432,lost=volmissing"
	F12=$FPID
	i=0
	until grep -q "volume s12/db attached" "$WORK/f12/log"; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the fake node did not attach the volume: $(cat "$WORK/f12/log")"
		sleep 0.1
	done
	say "the fake node, over protocol version $("$BIN" debug protocol --newest):"
	grep '^volume s12/db' "$WORK/f12/log" | sed 's/^/    /'
	waitfor 15 'on node fake-g, attached' view workload pg --tenant s12
	say "view workload pg: $(line '  volume' | sed 's/^ *//')"
	printf '{"changes":[{"op":"put","kind":"workload","name":"pg2","fields":{"image":"docker.io/library/postgres:17","mounts":[{"volume":"db","path":"/data"}]}}]}' >"$WORK/pg2.json"
	nx 2 plan -f "$WORK/pg2.json" --tenant s12
	need "error[R0302] pg2.mounts[0].volume: pg2 attaches volume db, which pg already attaches read-write" "a second workload attaching db"
	say "$(line 'error')"
	nx 2 delete volume db --tenant s12
	needre "error\[P0301\] db: workload pg [0-9a-f-]+ depends on it through mounts\[0\]\.volume; change or delete pg in the same changeset" "deleting a volume pg names"
	say "$(line 'error')"
	printf '{"changes":[{"op":"put","kind":"volume","name":"p","fields":{"class":"portable","size":"1Gi"}}]}' >"$WORK/p12.json"
	nx 2 plan -f "$WORK/p12.json" --tenant s12
	need "error[R0301] p.class: class portable needs" "a portable volume"
	say "$(line 'error')"

	# A volume the node cannot find: the instance is not started, with a diagnosis naming it.
	printf '{"changes":[{"op":"put","kind":"volume","name":"gone","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"lost","fields":{"image":"docker.io/library/busybox:1.37","mounts":[{"volume":"gone","path":"/data"}]}}]}' >"$WORK/lost12.json"
	nx 0 apply -f "$WORK/lost12.json" --tenant s12
	waitfor 20 'R0112' view workload lost --tenant s12
	need "lost is not started: node fake-g reports its pinned volume gone missing" "the missing volume's diagnosis"
	say "view workload lost:"
	say "$OUT" | grep -E 'volume |R0112|the node said' | sed 's/^ */    /'
	# Deleting a volume sets its data aside on the node; it is never deleted in this release.
	printf '{"changes":[{"op":"delete","kind":"workload","name":"lost"},{"op":"delete","kind":"volume","name":"gone"}]}' >"$WORK/del12.json"
	nx 0 apply -f "$WORK/del12.json" --tenant s12
	i=0
	until grep -q "volume s12/gone set aside for a later purge" "$WORK/f12/log"; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the fake node did not set the deleted volume aside: $(cat "$WORK/f12/log")"
		sleep 0.1
	done
	say "deleting volume gone: the fake node prints \"volume s12/gone set aside for a later purge\""

	# The node restarts: a new boot in its Hello. pg's execution went with the old boot, so it
	# is placed again at once, as generation 2, with no failure counted and no backoff.
	stopfake "$F12"
	FAKEFLAGS="--reboot" fake fake-g "$WORK/f12" "pg=listen:5432"
	F12=$FPID
	waitfor 20 '^2$' view workload pg --tenant s12 --field instance.generation
	[ "$(vf s12 pg instance.failures)" = 0 ] || fail "pg counted a failure after the node restarted: $(vf s12 pg instance.failures)"
	grep -q "pg/0: execution 1 lost: node fake-g restarted" "$D.out" "$D.err" || fail "no \"node fake-g restarted\" reason in the server's log"
	waitfor 15 'on node fake-g, attached' view workload pg --tenant s12
	say "fake-g restarts (fake run --reboot, a new boot in its Hello): $(grep -h 'pg/0: execution 1 lost: node fake-g restarted' "$D.out" "$D.err" | head -1 | sed 's/.*instances: //')"
	say "    failures in a row 0; $(line '  volume' | sed 's/^ *//')"

	# The volume's node is removed: pg waits for it, and is not placed on fake-h with an empty one.
	stopfake "$F12"
	"$BIN" token remove --file "$TOK" --node fake-g >/dev/null
	nx 0 node remove fake-g
	fake fake-h "$WORK/f12h" "pg=listen:5432"
	F12H=$FPID
	waitfor 20 'R0111' view workload pg --tenant s12
	need "pg waits for node fake-g, which holds its pinned volume db; it is not placed on another node with an empty volume" "the waiting workload's diagnosis"
	say "after node remove fake-g, with fake-h up:"
	say "$OUT" | grep -E 'R0111' | sed 's/^ */    /'
	[ "$(vf s12 pg instance.node)" = "" ] || fail "pg was placed on $(vf s12 pg instance.node)"
	grep -q 'started pg' "$WORK/f12h/log" && fail "fake-h started pg: $(cat "$WORK/f12h/log")"
	# A workload cannot attach pinned volumes fixed on two nodes: wb's volume b is fixed on
	# fake-h, and db on fake-g.
	printf '{"changes":[{"op":"put","kind":"volume","name":"b","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"wb","fields":{"image":"docker.io/library/busybox:1.37","mounts":[{"volume":"b","path":"/b"}]}}]}' >"$WORK/wb12.json"
	nx 0 apply -f "$WORK/wb12.json" --tenant s12
	waitfor 15 'on node fake-h' view workload wb --tenant s12
	printf '{"changes":[{"op":"delete","kind":"workload","name":"pg"},{"op":"put","kind":"workload","name":"wb","fields":{"image":"docker.io/library/busybox:1.37","mounts":[{"volume":"b","path":"/b"},{"volume":"db","path":"/db"}]}}]}' >"$WORK/both12.json"
	nx 2 plan -f "$WORK/both12.json" --tenant s12
	need "error[R0306] wb.mounts[1].volume: wb attaches pinned volume b on node fake-h and pinned volume db on node fake-g; it can run on only one node" "pinned volumes on two nodes"
	say "$(line 'error')"
	stopfake "$F12H"
	no_failed
fi

if wants 13; then
	# Domains (slices 5 and 6): plan refuses a domain this release cannot serve as declared;
	# a declared domain checks its DNS at once, and a DNS method that cannot write fails the
	# self-check in seconds with a diagnosis on the domain. The test bed demonstration
	# (scripts/certs-testbed.sh) shows the rest: a wildcard issued by a test authority.
	step "13. A domain: its refusals at plan time, and a self-check that fails fast"
	printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" | nx 0 secret set tsig13 --tenant root
	dom13() { printf '{"changes":[{"op":"put","kind":"domain","name":"%s","fields":{%s}}]}' "$1" "$2" >"$WORK/dom13.json"; }
	base='"domain":"d13.example.com","dns":"rfc2136","credential":"tsig13","dns_server":"127.0.0.1:1","dns_key_name":"nextgen-update"'
	dom13 d13 '"domain":"d13.example.com","certificates":"none","records":"dns","dns":"rfc2136","dns_server":"127.0.0.1:1","dns_key_name":"k"'
	nx 2 plan -f "$WORK/dom13.json" --tenant root
	need "error[R0404]" "records dns with no credential"
	need "records needs a DNS method and a credential, and has no credential" "R0404 for the records half"
	dom13 d13 '"domain":"d13.example.com","dns":"rfc2136","credential":"tsig13","dns_key_name":"k"'
	nx 2 plan -f "$WORK/dom13.json" --tenant root
	need "error[R0405]" "rfc2136 without a server"
	need "dns_server is empty" "R0405's facts"
	dom13 d13 '"domain":"d13.example.com","dns":"rfc2136"'
	nx 2 plan -f "$WORK/dom13.json" --tenant root
	need "error[R0404]" "no credential"
	dom13 d13 "$base"
	dom13 d13 "$base"',"zone":"other.example.com"'
	nx 2 plan -f "$WORK/dom13.json" --tenant root
	need "zone \"other.example.com\" does not hold domain d13.example.com" "a zone that does not hold the domain"
	dom13 d13 "$base"',"zone":"example.com"'
	nx 0 plan -f "$WORK/dom13.json" --tenant root
	say "plan refuses R0404 for the records half (records dns with no credential), R0405 (rfc2136 without a server), R0404 (no credential) and a zone that does not hold the domain; a parent zone plans"
	from=$(field last)
	nx 0 apply -f "$WORK/dom13.json" --tenant root
	id=$(getf root domain d13 id)
	t0=$(date +%s)
	waitfor 20 'R0401' decisions --from "$from" --target "$id" --kind diagnosis
	say "$OUT" | grep -q "the DNS self-check through rfc2136 failed" || fail "R0401's line: $OUT"
	say "a domain whose DNS server cannot be reached: R0401 on the domain in $(($(date +%s) - t0)) s or less:"
	say "$OUT" | grep R0401 | head -1 | cut -c1-200 | sed 's/^/    /'
	dom13 d14 '"domain":"d13.example.com","dns":"rfc2136","credential":"tsig13","dns_server":"127.0.0.1:1","dns_key_name":"k"'
	nx 2 plan -f "$WORK/dom13.json" --tenant root
	need "error[R0406]" "a domain declared twice"
	say "R0406 refuses a second domain object for d13.example.com"
	no_failed
fi


if wants 14; then
	# Secrets fixes after the review. A person who may plan but did not write a secret learns
	# nothing about its value from a plan. A store that names secret versions its provider
	# lacks, as after a restore without the sealed file, starts with a diagnosis per missing
	# version, and the secret can be set again.
	step "14. A plan says nothing of another writer's value; a provider that lost values is diagnosed"
	tenant s14
	MARK="nextgen-secret-marker-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
	nx 0 secret set db --tenant s14 < <(printf '%s' "$MARK")
	OUT=$(NEXTGEN_TOKEN=$TOKEN_second "$BIN" secret set db --tenant s14 --plan --dir "$D" < <(printf '%s' "$MARK") 2>&1)
	CODE=$?
	[ "$CODE" = 2 ] || fail "a plan by another writer exited $CODE, want 2: $OUT"
	need "error[P0401]" "a plan by another writer"
	has "unchanged" && fail "a rejected plan says whether the value matched: $OUT"
	has "field value" && fail "a rejected plan says what the set would do to the field: $OUT"
	# The API's own reply, not only the CLI's lines: the right value and a wrong one answer alike.
	guess() { printf '{"op":"set","set":{"set":{"value":"%s"}}}' "$(printf '%s' "$1" | base64 | tr -d '\n')" | curl -s -H "Authorization: Bearer $TOKEN_second" --data-binary @- "http://$(cat "$D/nextgen.addr")/v1/secret/plan?tenant=root/s14&name=db"; }
	right=$(guess "$MARK")
	wrong=$(guess "$MARK.other")
	case $right in *P0401*) ;; *) fail "the API's reply to another writer's plan: $right" ;; esac
	[ "$right" = "$wrong" ] || fail "the API answers the right and a wrong value differently: $(diff <(say "$right" | tr ',' '\n') <(say "$wrong" | tr ',' '\n') | grep '^[<>]' | head -4)"
	say "another writer's plan is refused P0401, and says the same for the right value and a wrong one"
	# The secret's own writer, here through the owner's agent, may set it, and agents are refused
	# reveal: plan must not tell that agent whether a guess is the value held. The right value
	# and a wrong one of the same length answer alike, apart from the second they were asked in.
	own() { printf '{"op":"set","set":{"set":{"value":"%s"}}}' "$(printf '%s' "$1" | base64 | tr -d '\n')" | curl -s -H "Authorization: Bearer $TOKEN_agent" --data-binary @- "http://$(cat "$D/nextgen.addr")/v1/secret/plan?tenant=root/s14&name=db" | sed 's/"at": *"[^"]*"//g'; }
	right=$(own "$MARK")
	wrong=$(own "${MARK%?}#")
	say "$right" | grep -Eq '"changed": ?true' || fail "the writer's plan of the value held does not plan a new version: $right"
	[ "$right" = "$wrong" ] || fail "plan answers the writer's right and wrong guesses differently: $(diff <(say "$right" | tr ',' '\n') <(say "$wrong" | tr ',' '\n') | grep '^[<>]' | head -4)"
	say "the writer's own agent learns nothing from plan either: the value held and a wrong guess both plan version 2, in the same words"
	stop
	mkdir -p "$WORK/lost14"
	mv "$D/secrets.sealed" "$D.secrets.key" "$WORK/lost14/"
	start
	waitfor 15 'R0501.*db' decisions --from 1.0 --kind diagnosis --tenant s14
	say "started with an empty provider; the store's secrets are diagnosed:"
	say "$OUT" | grep R0501 | head -2 | cut -c1-220 | sed 's/^/    /'
	nx 0 secret set db --tenant s14 < <(printf '%s' "$MARK.2")
	need "secret root/s14/db: version 2" "setting a lost secret again"
	waitfor 30 'ended' decisions --from 1.0 --kind diagnosis --tenant s14
	say "set again as version 2; its diagnosis ends"
	no_failed
fi

if wants 15; then
	# Outbound (home trial C5, the control-plane half): a workload's outside field. Plan
	# refuses a destination the node could not or must not allow; the node receives each
	# destination sorted into its kind, and a change reaches it live.
	step "15. Outside: destinations checked at plan time, and sent to the node live"
	tenant s15
	# oplan WANT OUTSIDE: plan a workload with an outside list; output in $OUT.
	oplan() {
		printf '{"changes":[{"op":"put","kind":"workload","name":"up","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}],"outside":%s}}]}' "$2" >"$WORK/up15.json"
		nx "$1" plan -f "$WORK/up15.json" --tenant s15
	}
	oplan 2 '[{"destination":"2001:db8::/32","port":443}]'
	need "IPv6 destinations are not built" "an IPv6 prefix"
	oplan 2 '[{"destination":"0.0.0.0/0","port":443}]'
	need "write internet" "a prefix of 0"
	oplan 2 '[{"destination":"169.254.169.254","port":80}]'
	need "overlaps 169.254.0.0/16" "the metadata address"
	oplan 2 '[{"destination":"192.0.2.1/24","port":5432}]'
	need "write 192.0.2.0/24" "a prefix with host bits"
	oplan 2 '[{"destination":"*.example.com","port":443}]'
	need "wildcard names are not built" "a wildcard name"
	oplan 2 '[{"destination":"internet","port":443},{"destination":"INTERNET","port":443}]'
	need "internet port 443 is listed twice" "a duplicate"
	oplan 2 '[{"destination":"api.example.com","port":443,"protocol":"udp"}]'
	need "error[" "udp"
	say "plan refuses IPv6, a prefix of 0, link-local, host bits, wildcards, duplicates and UDP"
	oplan 0 '[{"destination":"api.example.com","port":443},{"destination":"192.0.2.7","port":5432}]'
	nx 0 apply -f "$WORK/up15.json" --tenant s15
	# f15 is a new directory under fake-f, so a new key, and a new key under a
	# recorded name needs a token added after the old key was last seen (S0111, plans/node-link.md N3).
	TOKEN_fake_f=$("$BIN" token add --file "$TOK" --node fake-f | tail -1)
	[ -n "$TOKEN_fake_f" ] || fail "token add --node fake-f printed no token"
	fake fake-f "$WORK/f15" up=listen:8080
	F15=$FPID
	i=0
	until grep -q "outside up/0: name api.example.com:443/tcp, prefix 192.0.2.7/32:5432/tcp" "$WORK/f15/log"; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the fake node did not receive the outside destinations: $(cat "$WORK/f15/log")"
		sleep 0.1
	done
	oplan 0 '[{"destination":"internet","port":443}]'
	need "outside" "the live change's plan"
	nx 0 apply -f "$WORK/up15.json" --tenant s15
	i=0
	until grep -q "outside up/0: internet internet:443/tcp" "$WORK/f15/log"; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the live change did not reach the fake node: $(cat "$WORK/f15/log")"
		sleep 0.1
	done
	nx 0 decisions --from 1.0 --kind placement --tenant s15 --count
	[ "$OUT" = 1 ] || fail "$OUT placements after a live outside change, want 1"
	say "the fake node receives, over protocol version $("$BIN" debug protocol --newest), and again after a live change with no new placement:"
	grep '^outside' "$WORK/f15/log" | sed 's/^/    /'
	stopfake "$F15"
	no_failed
fi

if wants 16; then
	# The secrets model (plans/home-trial.md, "Build log: secrets model"; design.md "Secrets").
	# Every value below holds a random marker that the script never prints and never writes
	# to a file: values reach the commands through pipes. At the end the marker is in no file
	# under the work directory.
	step "16. Secrets: named fields, recorded versions, stage and roll, holds, destroy, reveal"
	tenant s16
	M="nextgen-secret-marker-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
	s16() { nx "$1" secret "${@:2}" --tenant s16; }
	# The marker as it could be found: raw, and as base64 at each of the three alignments, since
	# the node protocol carries a value as base64 in JSON. A newline separates grep's patterns.
	PATS=$M
	for o in 0 1 2; do
		t=${M:$o}
		PATS="$PATS
$(printf '%s' "${t:0:$((${#t} / 3 * 3))}" | base64 | tr -d '\n')"
	done
	printf 'ab%s' "$M" | base64 | tr -d '\n' | grep -qF -- "$PATS" || fail "the base64 patterns do not find the marker in a made-up frame"
	printf 'a%s' "$M" | base64 | tr -d '\n' | grep -qF -- "$PATS" || fail "the base64 patterns do not find the marker in a made-up frame"
	recorded() { getf s16 workload "$1" secret_versions | tr -d ' \n'; }

	# The command line. A literal is refused and not repeated; a value comes from a file or
	# stdin; one trailing newline goes unless --exact; set changes only the fields named.
	s16 1 set app "password=lit-$M"
	need "error[S0401]" "a literal value"
	need "password=@FILE" "the literal's refusal"
	has "$M" && fail "the refusal repeats the literal"
	s16 0 set app username=@<(printf 'u-%s\n' "$M") password=- < <(printf 'p1-%s' "$M")
	need "secret root/s16/app: version 1" "the first set"
	need "field username: set, 48 bytes, 1 trailing newline removed (--exact keeps it)" "a file with a trailing newline"
	need "field password: set, 49 bytes" "a value from stdin"
	s16 0 set nl --exact < <(printf 'x\n')
	need "field value: set, 2 bytes" "--exact"
	has "trailing newline removed" && fail "--exact removed a newline: $OUT"
	s16 0 set app password=- < <(printf 'p2-%s' "$M")
	need "secret root/s16/app: version 2" "a set of one field"
	need "field username: carried forward" "a set of one field"
	s16 0 generate app token
	need "field token: generated, 32 characters from A-Z, a-z and 0-9; shown to nobody" "generate"
	s16 0 unset app token
	need "secret root/s16/app: version 4" "unset"
	need "field token: removed" "unset"
	s16 0 import env --env-file <(printf '# a comment\nexport DATABASE_URL="postgres://%s"\nPORT=8080\n' "$M")
	need "field DATABASE_URL: set, 57 bytes" "import"
	need "field PORT: set, 4 bytes" "import"
	say "a literal is refused S0401 and not repeated; values come from a file or stdin; set carries the other fields forward; generate, unset and import each make a version"

	# References are checked at plan time, and the version a workload runs is recorded.
	wl() { printf '{"changes":[{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37","memory":"%s","secrets":%s}}]}' "$1" "${3:-256Mi}" "$2" >"$WORK/$1.json"; }
	wl api '[{"secret":"nope","field":"password","path":"/run/secrets/pw"}]'
	nx 2 plan -f "$WORK/api.json" --tenant s16
	need "error[P0501]" "a secret that does not exist"
	wl api '[{"secret":"app","field":"token","path":"/run/secrets/pw"}]'
	nx 2 plan -f "$WORK/api.json" --tenant s16
	need "error[P0502]" "a field the version does not have"
	wl api '[{"secret":"app","field":"password","path":"/run/secrets/pw"},{"secret":"env","deliver":"environment"}]'
	nx 0 plan -f "$WORK/api.json" --tenant s16
	need "secret app field password: version 4, a file at /run/secrets/pw, mode 0400, owner the user the image's process runs as, read-only, in memory" "the workload's plan"
	need "environment: 2 secret values are delivered as environment variables (DATABASE_URL, PORT), which leak into logs and crash reports" "the environment's one line"
	nx 0 apply -f "$WORK/api.json" --tenant s16
	[ "$(recorded api)" = '{"app":4,"env":1}' ] || fail "api records $(recorded api), want app 4 and env 1"
	wl held '[{"secret":"app","field":"password","path":"/run/secrets/pw","version":4}]'
	nx 0 apply -f "$WORK/held.json" --tenant s16
	printf '{"changes":[{"op":"put","kind":"workload","name":"api","fields":{"image":"docker.io/library/busybox:1.37","secrets":[{"secret":"app","field":"password","path":"/run/secrets/pw"},{"secret":"env","deliver":"environment"}],"secret_versions":{"app":1,"env":1}}}]}' >"$WORK/typed.json"
	nx 2 plan -f "$WORK/typed.json" --tenant s16
	need "error[P0505]" "a version typed by the author"
	say "plan refuses a missing secret (P0501), a missing field (P0502) and a typed secret_versions (P0505); api records $(recorded api)"

	# The node is sent each field's bytes; the fake node prints names and sizes only.
	fake fake-i "$WORK/f16" ""
	F16=$FPID
	sent() {
		local i=0
		until grep -qF "$1" "$WORK/f16/log"; do
			i=$((i + 1))
			[ $i -gt 300 ] && fail "the fake node was not sent \"$1\": $(grep '^secret' "$WORK/f16/log")"
			sleep 0.1
		done
	}
	sent "secret api/0 generation 1: app version 4 (password 49 bytes) as file /run/secrets/pw mode 0400"
	sent "secret api/0 generation 1: env version 1 (DATABASE_URL 57 bytes, PORT 4 bytes) as environment"
	sent "secret held/0 generation 1: app version 4 (password 49 bytes)"

	# secret set is one changeset: the version, and every workload that moves. The plan says so first.
	s16 0 set app --plan password=- < <(printf 'p3-%s' "$M")
	need "~ workload api: app 4 -> 5; restarts instance api/0 at a new placement generation" "the set's plan"
	need "= workload held: held at 4 (declared); latest is 5; does not move" "the set's plan"
	[ "$(recorded api)" = '{"app":4,"env":1}' ] || fail "a plan moved api: $(recorded api)"
	s16 0 set app password=- < <(printf 'p3-%s' "$M")
	need "workload api: version 4 -> 5; restarts instance api/0" "the set"
	[ "$(recorded api)" = '{"app":5,"env":1}' ] || fail "after the set api records $(recorded api)"
	[ "$(recorded held)" = '{"app":4}' ] || fail "the held workload moved: $(recorded held)"
	sent "secret api/0 generation 2: app version 5 (password 49 bytes)"
	say "secret set planned and made one changeset: version 5, api moved to it and restarted as generation 2, held stayed at 4"

	# --stage writes the version and moves nobody; roll moves them later, with a plan.
	s16 0 set app --stage password=- < <(printf 'p4-%s' "$M")
	need "secret root/s16/app: version 6" "a staged set"
	need "staged: no workload moves" "a staged set"
	[ "$(recorded api)" = '{"app":5,"env":1}' ] || fail "a staged set moved api: $(recorded api)"
	wl api '[{"secret":"app","field":"password","path":"/run/secrets/pw"},{"secret":"env","deliver":"environment"}]'
	nx 0 apply -f "$WORK/api.json" --tenant s16
	[ "$(recorded api)" = '{"app":5,"env":1}' ] || fail "applying the workload again moved it: $(recorded api)"
	s16 0 roll app --plan
	need "workload api: version 5 -> 6; restarts instance api/0" "the roll's plan"
	need "workload held: held at 4 (declared), latest is 6; does not move" "the roll's plan"
	s16 0 roll app
	[ "$(recorded api)" = '{"app":6,"env":1}' ] || fail "after the roll api records $(recorded api)"
	sent "secret api/0 generation 3: app version 6 (password 49 bytes)"
	s16 0 roll app
	need "nothing to move" "a second roll"
	nx 0 decisions --from 1.0 --kind placement --tenant s16 --count
	[ "$OUT" = 4 ] || fail "$OUT placements in s16, want 4: api's three and held's one"
	wl held '[{"secret":"app","field":"password","path":"/run/secrets/pw","version":4}]' 300Mi
	nx 0 plan -f "$WORK/held.json" --tenant s16
	need "secret app: held at 4 (declared); latest is 6" "the held workload's plan"
	say "--stage made version 6 and moved nobody, applying the workload again did not move it, roll moved api, and held says: held at 4 (declared); latest is 6"

	# destroy removes a value, and is refused while a workload runs the version.
	s16 2 destroy app --version 4
	need "error[P0506]" "destroying a version a workload runs"
	need "run by workload held" "destroying a version a workload runs"
	s16 0 destroy app --version 1
	need "the value of version 1 destroyed" "destroy"
	wl old '[{"secret":"app","field":"password","path":"/run/secrets/pw","version":1}]'
	nx 2 plan -f "$WORK/old.json" --tenant s16
	need "error[P0503]" "a workload naming a destroyed version"

	# reveal: refused to an agent by the server, recorded for a person, and shown by show.
	s16 0 show app
	need "revealed: never" "show before any reveal"
	OUT=$(NEXTGEN_TOKEN=$TOKEN_agent "$BIN" secret reveal app password --tenant s16 --dir "$D" 2>&1)
	CODE=$?
	[ "$CODE" = 2 ] || fail "an agent's reveal exited $CODE, want 2"
	need "error[S0403]" "an agent's reveal"
	OUT=$(curl -s -X POST -H "Authorization: Bearer $TOKEN_agent" "$URL/v1/secret/reveal?tenant=root/s16&name=app&field=password")
	need "S0403" "an agent's reveal, straight to the API"
	has "$M" && fail "the API showed an agent a value"
	s16 0 show app
	need "revealed: never" "show after an agent's refused reveal"
	got=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal app password --tenant s16 --dir "$D" 2>/dev/null)
	[ "$got" = "p4-$M" ] || fail "reveal did not print version 6's password"
	got=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" secret reveal app username --tenant s16 --version 2 --dir "$D" 2>/dev/null)
	[ "$got" = "u-$M" ] || fail "reveal did not print version 2's username, carried forward from version 1"
	got=""
	OUT=$(NEXTGEN_TOKEN=$TOKEN_agent "$BIN" secret generate bot --tenant s16 --dir "$D" 2>&1) || fail "an agent's generate: $OUT"
	s16 0 show app
	needre 'v6 .*used by: workload api .*revealed: 20[0-9T:.-]+Z by owner' "show after a reveal"
	needre 'v4 .*used by: workload held \(held\) .*revealed: never' "show: the held workload"
	needre 'v1 .*value destroyed: 20[0-9T:-]+Z by owner' "show: the destroyed version"
	needre 'v3 .* generated ' "show: how version 3 was made"
	SHOW=$OUT
	s16 0 show bot
	need "owner via helper" "show: the agent beside its person"
	s16 0 show app --json
	need '"revealed": "20' "show --json"
	need '"used_by"' "show --json"
	s16 0 list
	need "secret root/s16/nl " "list"
	need "unused since 20" "list: a secret nothing uses"
	nx 0 history --id "$(getf s16 secret app id)"
	need "revealed_at" "the secret's history: the reveal is a changeset"
	say "an agent's reveal is refused S0403 by the server; a person's is recorded, and show says:"
	say "$SHOW" | cut -c1-200 | sed 's/^/    /'

	stopfake "$F16"
	nx 0 snapshot
	stop
	n=$("$BIN" log read --dir "$D" --from 1 2>&1 | grep -cF -- "$PATS")
	[ "$n" = 0 ] || fail "log read shows the marker on $n lines"
	hits=$(grep -rlF -- "$PATS" "$WORK" 2>/dev/null)
	[ -z "$hits" ] || fail "the marker is in: $hits"
	say "the marker, raw or as base64, is in no file under the work directory (the store, its kept log and snapshots, the sealed file, the server's log, the fake node's log and state) and not in log read"
	start
	no_failed
fi

if wants 17; then
	# Deleting routes and domains. A route's delete stops its host being served at the node's
	# next assignment. A domain's delete is refused while a route falls under it that no other
	# declared domain covers; once allowed, its retries end and its open diagnosis ends. A
	# gateway whose address the node does not hold is shown on the node.
	step "17. Deleting a route and a domain; a gateway the node refuses"
	tenant s17
	printf '%s' "bm90LWEtcmVhbC10c2lnLWtleQ==" | nx 0 secret set tsig17 --tenant root
	printf '{"changes":[
		{"op":"put","kind":"gateway","name":"gw17","fields":{"node":"fake-f","address":"192.0.2.99"}},
		{"op":"put","kind":"domain","name":"d17","fields":{"domain":"d17.example.com","dns":"rfc2136","credential":"tsig17","dns_server":"127.0.0.1:1","dns_key_name":"k"}}]}' >"$WORK/edge17.json"
	nx 0 apply -f "$WORK/edge17.json" --tenant root
	did=$(getf root domain d17 id)
	waitfor 20 'R0401' decisions --from 1.0 --target "$did" --kind diagnosis
	printf '{"changes":[
		{"op":"put","kind":"workload","name":"page17","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}},
		{"op":"put","kind":"route","name":"page17","fields":{"host":"page.d17.example.com","to":"page17","port":8080,"who":"public","gateway":"gw17"}}]}' >"$WORK/page17.json"
	nx 0 apply -f "$WORK/page17.json" --tenant s17
	# f17 is a new directory under fake-f, so a new key, and a new key under a
	# recorded name needs a token added after the old key was last seen (S0111, plans/node-link.md N3).
	TOKEN_fake_f=$("$BIN" token add --file "$TOK" --node fake-f | tail -1)
	[ -n "$TOKEN_fake_f" ] || fail "token add --node fake-f printed no token"
	fake fake-f "$WORK/f17" page17=listen:8080
	F17=$FPID
	i=0
	until grep -q "route s17/page17 page.d17.example.com" "$WORK/f17/log"; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the fake node did not receive the route: $(cat "$WORK/f17/log")"
		sleep 0.1
	done
	waitfor 10 'gateway      gw17 refused' node fake-f
	need "gw17 refused: address 192.0.2.99 is not held by this node; not served" "the refused gateway on the node"
	say "a gateway at an address the node does not hold, as \`nextgen node fake-f\` shows it:"
	say "$OUT" | grep 'gateway ' | sed 's/^/    /'
	printf '{"changes":[{"op":"delete","kind":"domain","name":"d17"}]}' >"$WORK/deld17.json"
	nx 2 plan -f "$WORK/deld17.json" --tenant root
	need "error[R0407] d17: domain d17.example.com cannot be deleted: no other declared domain covers root/s17/page17 (page.d17.example.com)" "a domain with a route under it"
	nx 2 delete domain d17 --tenant root
	need "error[R0407]" "delete domain with a route under it"
	say "R0407 refuses the domain's delete while root/s17/page17 falls under it"
	printf '{"changes":[{"op":"delete","kind":"route","name":"page17"}]}' >"$WORK/delr17.json"
	nx 0 plan -f "$WORK/delr17.json" --tenant s17
	need "serving stops: page.d17.example.com is dropped from its gateway at each node's next assignment" "the route delete's plan"
	say "the route's delete plans:"
	say "$OUT" | grep -E 'delete|serving stops' | sed 's/^/    /'
	nx 0 delete route page17 --tenant s17
	i=0
	until grep -q "gateway gw17 built-in at 192.0.2.99 (private), 0 routes" "$WORK/f17/log"; do
		i=$((i + 1))
		[ $i -gt 300 ] && fail "the fake node still has the route: $(cat "$WORK/f17/log")"
		sleep 0.1
	done
	say "the fake node's gateway has 0 routes after the delete"
	nx 0 plan -f "$WORK/deld17.json" --tenant root
	need "renewal stops: no certificate is ordered or renewed for d17.example.com and *.d17.example.com" "the domain delete's plan"
	need "left behind: the certificate key's secret tls-d17 in the root tenant" "the domain delete's plan"
	say "the domain's delete plans:"
	say "$OUT" | grep -E 'renewal|left behind|certificate ends' | sed 's/^/    /'
	from=$(field last)
	nx 0 delete domain d17 --tenant root
	waitfor 20 'ended' decisions --from "$from" --target "$did" --kind diagnosis
	need "deleted; R0401 ends" "the domain's diagnosis ends"
	n1=$(grep -c 'controller:certificates: domain d17' "$D.out")
	sleep 3
	n2=$(grep -c 'controller:certificates: domain d17' "$D.out")
	[ "$n1" = "$n2" ] || fail "the deleted domain was tried again: $n1 then $n2 log lines"
	say "deleted: R0401 ends as retired, and no attempt follows in 3 s"
	stopfake "$F17"
	no_failed
fi

if wants 18; then
	# volume replace --empty (home trial C6): a pinned volume whose node is gone is
	# acknowledged lost, and its workload starts again with the volume empty on another node.
	# Refused without --empty, and while the node still reports the volume present.
	step "18. volume replace --empty: a lost pinned volume, acknowledged"
	tenant s18
	printf '{"changes":[{"op":"put","kind":"volume","name":"db","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"pg","fields":{"image":"docker.io/library/postgres:17","ports":[{"port":5432}],"mounts":[{"volume":"db","path":"/var/lib/postgresql"}]}}]}' >"$WORK/pg18.json"
	nx 0 apply -f "$WORK/pg18.json" --tenant s18
	# f18 is a new directory under fake-i (step 16's was f16), so a new key, and a new key under a
	# recorded name needs a token added after the old key was last seen (S0111, plans/node-link.md N3).
	TOKEN_fake_i=$("$BIN" token add --file "$TOK" --node fake-i | tail -1)
	[ -n "$TOKEN_fake_i" ] || fail "token add --node fake-i printed no token"
	fake fake-i "$WORK/f18" "pg=listen:5432"
	F18=$FPID
	waitfor 20 'on node fake-i, attached' view workload pg --tenant s18
	nx 2 volume replace db --tenant s18 --plan
	need "volume replace needs --empty" "replace without --empty"
	nx 2 volume replace db --empty --tenant s18 --plan
	need "node fake-i still reports volume db present (attached)" "replace while the node has it"
	say "refused without --empty, and while fake-i reports db attached"
	stopfake "$F18"
	"$BIN" token remove --file "$TOK" --node fake-i >/dev/null
	nx 0 node remove fake-i
	# f18h is a new directory under fake-h (step 12's was f12h), so a new key, and a new key under a
	# recorded name needs a token added after the old key was last seen (S0111, plans/node-link.md N3).
	TOKEN_fake_h=$("$BIN" token add --file "$TOK" --node fake-h | tail -1)
	[ -n "$TOKEN_fake_h" ] || fail "token add --node fake-h printed no token"
	fake fake-h "$WORK/f18h" "pg=listen:5432"
	F18H=$FPID
	waitfor 20 'R0111' view workload pg --tenant s18
	nx 0 volume replace db --empty --tenant s18 --plan
	need "the data of volume db on node fake-i is gone" "the replace plan"
	need "starts empty for pg, on the node its next placement chooses" "the replace plan"
	say "the plan of volume replace db --empty:"
	say "$OUT" | grep -E 'replacements|gone|starts empty|no longer sent' | sed 's/^/    /'
	nx 0 volume replace db --empty --tenant s18
	waitfor 20 'on node fake-h, attached' view workload pg --tenant s18
	grep -q "volume s18/db made" "$WORK/f18h/log" || fail "fake-h did not make the volume: $(cat "$WORK/f18h/log")"
	nx 0 decisions --from 1.0 --kind volume_node --tenant s18
	say "pg runs on fake-h with db empty; the volume's node decisions:"
	say "$OUT" | grep volume_node | sed 's/^/    /' | cut -c1-200
	stopfake "$F18H"
	no_failed
fi

if wants 19; then
	# A volume that existed is never made again, empty (home trial C6). Once its node reports
	# it made or attached, the control plane records its contents as existing and tells the
	# node so in every Assign (Volume.existing). The fake node keeps each volume as a file;
	# removing it loses the volume, as lvremove would. At the next start the node reports it
	# missing (R0112) and does not make it; volume replace --empty lifts that.
	step "19. A lost volume is reported missing, not made again empty"
	tenant s19
	printf '{"changes":[{"op":"put","kind":"volume","name":"db","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"pg","fields":{"image":"docker.io/library/postgres:17","ports":[{"port":5432}],"mounts":[{"volume":"db","path":"/var/lib/postgresql"}]}}]}' >"$WORK/pg19.json"
	nx 0 apply -f "$WORK/pg19.json" --tenant s19
	fake fake-j "$WORK/f19" "pg=listen:5432"
	F19=$FPID
	waitfor 20 'on node fake-j, attached' view workload pg --tenant s19
	waitfor 20 'its data now exists there' decisions --from 1.0 --kind volume_node --tenant s19
	# The workload's user: numbers only, and a change of it leaves the volume's data with its
	# old owner, which plan says.
	sed 's/"mounts"/"user":"postgres","mounts"/' "$WORK/pg19.json" >"$WORK/pg19u.json"
	nx 2 plan -f "$WORK/pg19u.json" --tenant s19
	need "is not a user: write UID or UID:GID, as numbers" "a user by name"
	sed 's/"mounts"/"user":"70:70","mounts"/' "$WORK/pg19.json" >"$WORK/pg19u.json"
	nx 0 plan -f "$WORK/pg19u.json" --tenant s19
	need "user the image's own user -> 70:70: the data already on pinned volume db keeps its owner" "plan of a user change"
	say "a user by name refused; a user change's plan names the volume's owner"
	vid=$(getf s19 volume db id)
	[ -f "$WORK/f19/volumes/$vid" ] || fail "fake-j holds no file for volume db"
	rm "$WORK/f19/volumes/$vid"
	"$BIN" fake exit --dir "$WORK/f19" --workload pg --code 1 || fail "fake exit"
	waitfor 40 'R0112' view workload pg --tenant s19
	say "$OUT" | grep -E 'R0112|the node said' | sed 's/^ */    /'
	need "existed on this node and is gone from its volume group; it is not made again, empty" "R0112's text"
	[ -f "$WORK/f19/volumes/$vid" ] && fail "fake-j made volume db again, empty"
	grep -q "volume s19/db missing" "$WORK/f19/log" || fail "fake-j did not report db missing: $(tail -5 "$WORK/f19/log")"
	nx 0 volume replace db --empty --tenant s19
	waitfor 40 'on node fake-j, attached' view workload pg --tenant s19
	[ -f "$WORK/f19/volumes/$vid" ] || fail "fake-j did not make db after volume replace --empty"
	waitfor 20 'fixed again, empty, on node fake-j' decisions --from 1.0 --kind volume_node --tenant s19
	say "volume db's decisions:"
	say "$OUT" | grep volume_node | sed 's/^/    /' | cut -c1-200
	stopfake "$F19"
	no_failed
fi

stop
nested_reads
say ""

if [ -n "$SKIPPED" ]; then
	say "PASS except $SKIPPED (skipped)"
else
	say "PASS"
fi
rm -rf "$WORK"
