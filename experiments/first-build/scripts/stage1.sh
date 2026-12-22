#!/usr/bin/env bash
# The stage 1 demonstration, and the stage's only test (plans/stage1b.md,
# "The demonstration"). It needs bash 3.2 and no jq or curl, works in a fresh
# temporary directory, prints each step's result, and on any failure prints
# the step and exits 1.
#
#   scripts/stage1.sh
#   NEXTGEN=/path/to/nextgen scripts/stage1.sh            # a prebuilt binary; no Go needed
#   NEXTGEN=... TMPDIR=/var/tmp scripts/stage1.sh         # on Linux
#   STEPS="2 5 6" scripts/stage1.sh                       # only these steps (setup always runs)
#
# Before running it on the laptop while the sizing study may be running, check
# `pgrep -f 'verify/sizing|storespike'`.
#
# What the script relies on from nextgen, beyond the plan's command lines.
# Slices 3, 4 and 6 must print these, or this list and the script change together:
#   - `server` writes <dir>/nextgen.addr once it is ready, and prints
#     "rebuilt from snapshot S" when it rebuilds the database.
#   - `token add` prints the new token, alone, as its last line of stdout.
#   - `id` prints one identity.
#   - `server` prints "member 1 leads at term T; voters [1]; ..." as its first
#     line, and "seed found at index 1.3 ..." when the seed was there already.
#   - `snapshot` prints the snapshot's log index as its last word.
#   - `status --field F` prints the value alone. Fields used: last, first,
#     applied, generation, bootstrap_index, failed_entries, schema_objects,
#     admit_recent_max_ms, admit_recent_p50_ms.
#   - `list kind --tenant root` ends each line with "kind revision N", and
#     `get kind K` prints "describes  kind revision N" and one line per field,
#     "ID NAME ..." with the identity right-aligned in two columns.
#   - `get ... --field F` prints the value alone. `--field id` is the identity,
#     `--field writer` the writer, `--field calls.resolved` the resolved
#     identities of `calls` (or "unresolved").
#   - `plan` prints "+ KIND NAME (new)" per new object, its fields after
#     defaults, then each reference as "OBJ.FIELD[POS] -> NAME (new in this
#     changeset)", "(unresolved)" or "-> NAME ID".
#   - `apply` prints "committed", "replayed" or "unchanged" and the changeset's
#     identity on a line starting "changeset ". `approve` prints the approval's identity on
#     a line starting "approval ". `--timing` adds a line "timing: N ms" (N may
#     have a decimal point).
#   - `changesets --tenant T` prints one line per changeset, with "N of M
#     outcomes" and the actor.
#   - `list KIND --tenant T` prints one line per object, starting with its name.
#   - `load` prints "over-share refusals N", "other errors N" and, when N > 0,
#     the first refusal's text.
#   - `check outcomes` prints "changesets without outcomes: N" and exits 1 when
#     N > 0. `test crash POINT[@N]` arms a crash point in a server started with
#     NEXTGEN_TEST_HOOKS=1; without it the route is a 404. `apply
#     --abandon-after D` drops the connection after D and exits 4 if no reply came.
#   - `apply` prints one line per object written, with its name and identity.
#   - Every client command takes its flags after its positional arguments too
#     (`get workload web --tenant demo --field id --dir D`), as the plan writes them.
#   - Rejections print as `error[CODE] ...`. Exit codes: 0 ok, 1 error,
#     2 rejected, 3 over its share, 4 connection lost.
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
EX=$ROOT/examples/stage1
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/} # macOS's TMPDIR ends in /; no path below depends on it
WORK=$(mktemp -d "$TMPROOT/stage1.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
STEPS=${STEPS:-"1 2 3 4 5 6 7 8 9 10 11 12 13"}
STEP=""
PID=""
D=$WORK/main
EX11=$WORK/w-template.json
TOK=$WORK/tokens
SERVER_FLAGS=""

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
	if [ -n "$PID" ]; then
		kill -9 "$PID" 2>/dev/null
		wait "$PID" 2>/dev/null
	fi
}
trap cleanup EXIT

# start DIR [FLAGS...]: start a server with the test hook on, and wait until it
# is ready. Its stdout goes to DIR.out, its stderr to DIR.err.
start() {
	local dir=$1 i=0
	shift
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" "$@" >"$dir.out" 2>>"$dir.err" &
	PID=$!
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$dir.err")"
		i=$((i + 1))
		[ $i -gt 300 ] && fail "server not ready within 30 s"
		sleep 0.1
	done
}
alive() { kill -0 "$PID" 2>/dev/null; }
kill9() {
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
stop() {
	kill -TERM "$PID"
	wait "$PID" || fail "server did not stop cleanly"
	PID=""
}
# dead: the server killed itself at a crash point; collect it.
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

# nx WANT WHO ARGS...: run a client command against $D as token WHO (owner,
# second, agent, loop). Its output is in $OUT. Fails unless it exits WANT
# ("any" takes every exit code; the code is in $CODE).
OUT=""
CODE=0
nx() {
	local want=$1 who=$2 tok
	shift 2
	tok=$(eval "printf '%s' \"\$TOKEN_$who\"")
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	if [ "$want" != any ] && [ "$CODE" != "$want" ]; then
		fail "nextgen $* as $who exited $CODE, want $want: $OUT"
	fi
}
# field NAME: one value from the server's status.
field() { nx 0 owner status --field "$1"; say "$OUT"; }
# get TENANT KIND NAME FIELD
getf() { nx 0 owner get "$2" "$3" --tenant "$1" --field "$4"; say "$OUT"; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
no_failed() { [ "$(field failed_entries)" = 0 ] || fail "failed_entries is $(field failed_entries)"; }
# ex NAME FILE: a copy of an example with NAME in place of the placeholder.
ex() { sed "s/NAME/$1/" "$EX/$2" >"$WORK/$1.json"; say "$WORK/$1.json"; }
tenant() { nx 0 owner apply -f "$(ex "$1" tenant.json)" --tenant root; }
uuid() { say "$1" | grep -o '[0-9a-f]\{8\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{4\}-[0-9a-f]\{12\}' | head -1; }
line() { say "$OUT" | grep "^$1" | head -1; }
# count NAME: lines of $OUT whose first word is NAME.
count() { say "$OUT" | awk -v n="$1" '$1 == n' | wc -l | tr -d ' '; }
# Whole milliseconds from "N" or "N.M".
int_ms() { say "$1" | sed 's/\..*//'; }

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	# The import rule (plans/stage1b.md, "Package layout"): only internal/store
	# and cmd/kvmember import member; only the sqlite package imports the driver.
	bad=$(cd "$ROOT" && go list -f '{{.ImportPath}} {{join .Imports " "}}' ./cmd/... ./internal/... |
		awk '{p=$1; for (i = 2; i <= NF; i++) {
			if ($i ~ /internal\/store\/member$/ && p !~ /internal\/store$/ && p !~ /internal\/store\/member$/ && p !~ /cmd\/kvmember$/) print p " imports " $i;
			if ($i == "modernc.org/sqlite" && p !~ /internal\/store\/internal\/sqlite$/) print p " imports " $i }}')
	[ -z "$bad" ] || fail "import rule: $bad"
	go version
fi
say "running on $(uname -s) $(uname -m)"

# Setup: tokens and a server. Step 1's checks belong to slice 3; this is only
# what the later steps need.
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1) || fail "token add owner"
TOKEN_second=$("$BIN" token add --file "$TOK" --person second --role admin | tail -1) || fail "token add second"
TOKEN_agent=$("$BIN" token add --file "$TOK" --person owner --agent agent-a --role admin | tail -1) || fail "token add agent"
TOKEN_loop=$("$BIN" token add --file "$TOK" --person loop --role admin | tail -1) || fail "token add loop"
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_second" ] && [ -n "$TOKEN_agent" ] && [ -n "$TOKEN_loop" ] || fail "token add printed no token"
start "$D"

# seed_there: the fourteen kinds of the seed (stage 2 added node_session, foundation slice 1 actor and
# grant, the home trial's slice 4 secret and slice 3 gateway and route, C1 volume and volume_node, slice 6 domain and certificate, C4 identity_provider and provider_metadata, the records half's dns_record, typed references' node, the controller model's controller, release 10's sign_in, backup_target and volume_backup, and release 11's file_content), each once at kind revision 1, and failed_entries 0, in the server at $D.
seed_there() {
	local k
	nx 0 owner list kind --tenant root
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 26 ] || fail "${1:-}: list kind shows: $OUT"
	for k in kind tenant actor grant secret gateway route domain workload volume placement instance outcome diagnosis node_session volume_node certificate identity_provider provider_metadata dns_record node controller sign_in backup_target volume_backup file_content; do
		[ "$(count "$k")" = 1 ] || fail "${1:-}: kind $k is not there once: $OUT"
	done
	[ "$(say "$OUT" | grep -c 'kind revision 1$')" = 26 ] || fail "${1:-}: not every kind is at kind revision 1: $OUT"
	[ "$(field generation)" = 1 ] || fail "${1:-}: generation is not 1"
	[ "$(field bootstrap_index)" = 3 ] || fail "${1:-}: bootstrap_index is not 3"
	no_failed
}

if wants 1; then
	step "1. Seed, crash in the seed, log snapshot"
	seed_there "the first start"
	nx 0 owner list kind --tenant root
	say "$OUT"
	nx 0 owner get kind workload --tenant root
	say "$OUT"
	need "describes  kind revision 1" "get kind workload"
	for f in " 1 image " " 2 command " " 3 ports " " 4 calls " " 7 memory " "10 stop_grace "; do
		need "$f" "get kind workload's field identities"
	done
	say "seed: 26 kinds at kind revision 1, generation $(field generation), bootstrap_index $(field bootstrap_index), schema objects $(field schema_objects)"
	# The seed's pin (plans/stage3.md, decision 7): a seed change without a new release fails here.
	pin=$("$BIN" debug seed --check 2>&1) || fail "debug seed --check: $pin"
	case $pin in "ok sha256:"*) ;; *) fail "debug seed --check printed: $pin" ;; esac
	say "the seed matches its release's pin: $pin"

	# The bootstrap's apply dies; the restart applies the saved entry, once.
	MAIN_PID=$PID
	C=$WORK/crashed
	mkdir -p "$C"
	NEXTGEN_CRASH=apply-rows@1 NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$C" --tokens "$TOK" --secret-key "$C.secrets.key" >"$C.out" 2>>"$C.err" &
	PID=$!
	dead
	tail -1 "$C.err" | grep -q "^crash point apply-rows\$" || fail "stderr does not name apply-rows: $(tail -2 "$C.err")"
	[ ! -f "$C/nextgen.addr" ] || fail "the crashed server wrote its address"
	start "$C"
	MAIN_D=$D
	D=$C
	seed_there "the directory crashed in the seed"
	grep -q "^seed found at index 1.3" "$C.out" || fail "the restart did not find the saved seed: $(cat "$C.out")"
	say "crashed in the seed's apply, restarted: the seed is there once, at index 3, and failed_entries is 0"
	stop
	D=$MAIN_D
	PID=$MAIN_PID

	tenant demo
	demo=$(getf root tenant demo id)
	nx 0 owner snapshot
	say "$OUT"
	S=$(say "$OUT" | awk '{print $NF}')
	[ "$(field first)" = $((S + 1)) ] || fail "after the snapshot at $S the log starts at $(field first)"
	say "after the snapshot at $S the log starts at $(field first)"
	n=1
	while [ $n -le 20 ]; do
		nx 0 owner apply -f "$(ex "p$n" tenant.json)" --tenant demo
		n=$((n + 1))
	done
	last=$(field last)
	kill9
	start "$D" $SERVER_FLAGS
	grep -q "^member 1 leads at term [0-9]*; voters \[1\];" "$D.out" || fail "after kill -9: $(head -1 "$D.out")"
	say "$(head -1 "$D.out")"
	[ "$(field last)" -ge "$last" ] || fail "last went from $last to $(field last) across kill -9"
	seed_there "after kill -9"
	[ "$(getf root tenant demo id)" = "$demo" ] || fail "tenant demo is not there after kill -9"
	stop
	rm -f "$D"/state.db*
	start "$D" $SERVER_FLAGS
	grep -q "^rebuilt from snapshot $S," "$D.out" || fail "without state.db the server did not rebuild from snapshot $S: $(cat "$D.out")"
	say "$(grep '^rebuilt from snapshot' "$D.out")"
	seed_there "after the rebuild"
	[ "$(getf root tenant demo id)" = "$demo" ] || fail "tenant demo is not there after the rebuild"
	say "after the rebuild the seed and tenant demo $demo are there"
	# A page lost while the member was down: the database still opens and its applied index
	# still fits the log, but a page in the middle is zeros. The start's check must find it and
	# rebuild, not serve from it.
	stop
	pages=$(($(wc -c <"$D/state.db") / 4096))
	dd if=/dev/zero of="$D/state.db" bs=4096 seek=$((pages / 2)) count=1 conv=notrunc 2>/dev/null || fail "dd"
	start "$D" $SERVER_FLAGS
	grep -q "^database check ([a-z]*) found damage" "$D.out" || fail "a zeroed page $((pages / 2)) of $pages was not found: $(cat "$D.out")"
	say "$(grep '^database check' "$D.out" | cut -c1-160)"
	grep -q "^rebuilt from snapshot $S," "$D.out" || fail "the damaged database was not rebuilt from snapshot $S: $(cat "$D.out")"
	seed_there "after the damaged page"
	[ "$(getf root tenant demo id)" = "$demo" ] || fail "tenant demo is not there after the damaged page"
	say "page $((pages / 2)) of $pages zeroed while down: found at start, rebuilt from snapshot $S, and the seed and demo are there"
fi
wants 1 || tenant demo

if wants 2; then
	step "2. Demonstration steps 1 to 3, and deletion"
	nx 0 owner plan -f "$EX/two-workloads.json" --tenant demo
	say "$OUT"
	need "+ workload api (new)" "plan"
	need "+ workload web (new)" "plan"
	need "web.calls[0] -> api (new in this changeset)" "plan"
	has "error[" && fail "the plan has rejections: $OUT"
	nx 0 owner apply -f "$EX/two-workloads.json" --tenant demo --request-id "$("$BIN" id)"
	say "$OUT"
	need committed "apply"
	nx 0 owner changesets --tenant demo
	need "2 of 2 outcomes" "changesets"
	api=$(getf demo workload api id)
	web=$(getf demo workload web id)
	[ "$(getf demo workload web calls.resolved)" = "$api" ] || fail "web.calls does not resolve to api's identity $api"
	[ "$(getf demo workload web source)" = "$EX/two-workloads.json:6" ] || fail "web's source is $(getf demo workload web source), want $EX/two-workloads.json:6"
	say "web's source is $(getf demo workload web source)"
	last=$(field last)
	nx 2 owner delete workload api --tenant demo
	say "$OUT"
	need "error[P0301]" "delete"
	need web "delete"
	need "$web" "delete"
	[ "$(field last)" = "$last" ] || fail "the refused delete moved last from $last"
	nx 0 owner apply -f "$EX/worker.json" --tenant demo
	r=$(getf demo workload worker calls.resolved)
	case $r in *unresolved*) ;; *) fail "worker.calls is $r before queue exists, want unresolved" ;; esac
	nx 0 owner apply -f "$EX/queue.json" --tenant demo
	queue=$(getf demo workload queue id)
	[ "$(getf demo workload worker calls.resolved)" = "$queue" ] || fail "worker.calls does not resolve to queue's identity $queue"
	say "worker's reference was unresolved, then resolved to queue $queue"
	no_failed
fi

if wants 3; then
	step "3. Crash points"
	for point in admit-propose log-synced apply-rows reply-before; do
		T=c-$point
		tenant "$T"
		nx 0 owner test crash "$point"
		R=$("$BIN" id)
		nx 4 owner apply -f "$EX/two-workloads.json" --tenant "$T" --request-id "$R"
		dead
		tail -1 "$D.err" | grep -q "^crash point $point\$" || fail "stderr does not name $point: $(tail -2 "$D.err")"
		start "$D" $SERVER_FLAGS
		nx 0 owner apply -f "$EX/two-workloads.json" --tenant "$T" --request-id "$R"
		first=$OUT
		want=replayed
		[ "$point" = admit-propose ] && want=committed
		need "$want" "the first retry after $point"
		nx 0 owner apply -f "$EX/two-workloads.json" --tenant "$T" --request-id "$R"
		need replayed "the second retry after $point"
		[ "$(say "$first" | grep '^changeset ' | head -1)" = "$(line 'changeset ')" ] || fail "the two retries name different changesets"
		[ "$(uuid "$(say "$first" | grep api)")" = "$(uuid "$(say "$OUT" | grep api)")" ] || fail "the two retries give api different identities"
		nx 0 owner list workload --tenant "$T"
		[ "$(count api)" = 1 ] && [ "$(count web)" = 1 ] || fail "after $point, workloads are: $OUT"
		nx 0 owner changesets --tenant "$T"
		[ "$(say "$OUT" | grep -c 'outcomes')" = 1 ] || fail "after $point, changesets are: $OUT"
		need "2 of 2 outcomes" "changesets after $point"
		say "crash $point: first retry $want, second replayed; api and web once each; one changeset with 2 of 2 outcomes"
	done
	no_failed
fi

if wants 4; then
	step "4. Disconnects"
	tenant drop
	n=1
	while [ $n -le 12 ]; do
		eval "R$n=$("$BIN" id)"
		nx any owner apply -f "$(ex "d$n" d.json)" --tenant drop --request-id "$(eval "printf '%s' \"\$R$n\"")" --abandon-after "${n}ms"
		n=$((n + 1))
	done
	nx 0 owner check outcomes
	need "changesets without outcomes: 0" "check outcomes after the abandoned applies"
	replayed=0
	committed=0
	n=1
	while [ $n -le 12 ]; do
		nx 0 owner apply -f "$WORK/d$n.json" --tenant drop --request-id "$(eval "printf '%s' \"\$R$n\"")"
		if has replayed; then replayed=$((replayed + 1)); elif has committed; then committed=$((committed + 1)); else fail "retry of d$n: $OUT"; fi
		n=$((n + 1))
	done
	nx 0 owner check outcomes
	need "changesets without outcomes: 0" "check outcomes after the retries"
	nx 0 owner list workload --tenant drop
	n=1
	while [ $n -le 12 ]; do
		[ "$(count "d$n")" = 1 ] || fail "d$n is not there once: $OUT"
		n=$((n + 1))
	done
	say "$replayed of 12 applied while their client was gone ($committed applied only on the retry); twelve objects, once each"
	no_failed
fi

if wants 5; then
	step "5. One object named twice"
	last=$(field last)
	nx 2 owner apply -f "$EX/twice.json" --tenant demo
	say "$OUT"
	need "error[P0201]" "twice"
	[ "$(field last)" = "$last" ] || fail "the refusal moved last from $last"
	nx 0 owner apply -f "$EX/after-twice.json" --tenant demo
	need committed "after-twice"
	no_failed
fi

if wants 6; then
	step "6. Request IDs and writers"
	R=$("$BIN" id)
	nx 0 owner apply -f "$EX/v1.json" --tenant demo --request-id "$R"
	last=$(field last)
	nx 2 owner apply -f "$EX/v2.json" --tenant demo --request-id "$R"
	say "$OUT"
	need "error[P0701]" "v2 with v1's request ID"
	[ "$(field last)" = "$last" ] || fail "the refusal moved last from $last"
	# web exists from step 2; run alone, this step makes it.
	nx any owner get workload web --tenant demo --field id
	[ "$CODE" = 0 ] || nx 0 owner apply -f "$EX/two-workloads.json" --tenant demo
	nx 2 second apply -f "$EX/web-second.json" --tenant demo
	say "$OUT"
	need "error[P0401]" "second's put"
	need "web: its writer is owner" "second's put"
	nx 0 agent apply -f "$EX/web-agent.json" --tenant demo
	need committed "the agent's put"
	[ "$(getf demo workload web writer)" = owner ] || fail "web's writer is $(getf demo workload web writer)"
	nx 0 owner changesets --tenant demo
	need "owner via agent-a" "changesets"
	say "the agent's put committed with writer owner and actor owner via agent-a"

	# A writer is an actor's identity, not a name. second writes an object; second's token is
	# removed and made again, so the person named second is a new actor; the old one is retired
	# at the next start and still owns what it wrote.
	nx any owner get workload by-second --tenant demo --field id
	if [ "$CODE" != 0 ]; then
		nx 0 second apply -f "$(ex by-second d.json)" --tenant demo
		[ "$(getf demo workload by-second writer)" = second ] || fail "by-second's writer is $(getf demo workload by-second writer)"
		"$BIN" token remove --file "$TOK" --person second || fail "token remove second"
		TOKEN_second=$("$BIN" token add --file "$TOK" --person second --role admin | tail -1) || fail "token add second again"
		stop
		start "$D" $SERVER_FLAGS
		grep "^enrolled: " "$D.out" || fail "the restart enrolled nothing: $(cat "$D.out")"
		grep -q "^enrolled: retired person second" "$D.out" || fail "the old second was not retired: $(grep '^enrolled' "$D.out")"
	fi
	[ "$(getf demo workload by-second writer)" = "second (retired)" ] || fail "by-second's writer is $(getf demo workload by-second writer)"
	last=$(field last)
	nx 2 second apply -f "$WORK/by-second.json" --tenant demo
	say "$OUT"
	need "error[P0401]" "the new second's put"
	need "its writer is second (retired)" "the new second's put"
	[ "$(field last)" = "$last" ] || fail "the refusal moved last from $last"
	say "second made again is a new actor: its put of by-second is refused, naming second (retired)"
	no_failed
fi

if wants 7; then
	step "7. Approvals"
	tenant appr
	nx 0 owner apply -f "$EX/back.json" --tenant appr
	nx 0 owner approve -f "$EX/solo.json" --tenant appr
	A1=$(uuid "$(line 'approval ')")
	[ -n "$A1" ] || fail "approve printed no approval: $OUT"
	nx 0 owner apply -f "$EX/other.json" --tenant appr
	nx 0 owner apply --approval "$A1" --tenant appr
	need committed "A1"
	say "A1 committed after an unrelated write"

	nx 0 owner approve -f "$EX/front.json" --tenant appr
	A2=$(uuid "$(line 'approval ')")
	[ -n "$A2" ] || fail "approve printed no approval: $OUT"
	old=$(getf appr workload back id)
	nx 0 owner delete workload back --tenant appr
	nx 0 owner apply -f "$EX/back.json" --tenant appr
	new=$(getf appr workload back id)
	[ "$old" != "$new" ] || fail "back kept its identity $old"
	last=$(field last)
	nx 2 owner apply --approval "$A2" --tenant appr
	say "$OUT"
	need "error[P0702]" "A2"
	need "calls[0]" "A2"
	need "$old" "A2"
	need "$new" "A2"
	[ "$(field last)" = "$last" ] || fail "the refusal moved last from $last"

	nx 0 owner approve -f "$EX/front3.json" --tenant appr
	A3=$(uuid "$(line 'approval ')")
	[ -n "$A3" ] || fail "approve printed no approval: $OUT"
	nx 0 owner apply -f "$EX/missing.json" --tenant appr
	last=$(field last)
	nx 2 owner apply --approval "$A3" --tenant appr
	say "$OUT"
	need "error[P0702]" "A3"
	[ "$(field last)" = "$last" ] || fail "the refusal moved last from $last"
	say "A2 and A3 refused: their diffs changed"

	# An approval is for a named proposer: only they apply it, and they are its writer.
	nx 0 owner approve -f "$(ex for-second d.json)" --tenant appr --for second
	A4=$(uuid "$(line 'approval ')")
	[ -n "$A4" ] || fail "approve printed no approval: $OUT"
	nx 0 second apply --approval "$A4" --tenant appr
	need committed "A4 applied by second"
	[ "$(getf appr workload for-second writer)" = second ] || fail "for-second's writer is $(getf appr workload for-second writer), want second"
	say "A4, approved by owner for second, applied by second; its writer is second"
	nx 0 owner approve -f "$(ex for-second-2 d.json)" --tenant appr --for second
	A5=$(uuid "$(line 'approval ')")
	[ -n "$A5" ] || fail "approve printed no approval: $OUT"
	last=$(field last)
	for who in loop owner; do
		nx 2 $who apply --approval "$A5" --tenant appr
		say "$OUT"
		need "error[P0704]" "A5 applied by $who"
		need "is for second" "A5 applied by $who"
	done
	[ "$(field last)" = "$last" ] || fail "the refusals moved last from $last"
	say "A5, approved for second, refused to loop and to owner, naming second"
	no_failed
fi

if wants 8; then
	step "8. Kinds the release reads"
	for c in "kind-workload-image.json|P0501|workload.image (field 1): read by this release (runtime spec compare)" \
		"kind-outcome.json|P0502|outcome: a decision kind changes only with a release" \
		"kind-kind.json|P0503|kind: the kind that describes kinds changes only with a release"; do
		f=${c%%|*}
		rest=${c#*|}
		code=${rest%%|*}
		text=${rest#*|}
		last=$(field last)
		nx 2 owner apply -f "$EX/$f" --tenant root
		say "$OUT"
		need "error[$code] $text" "$f"
		[ "$(field last)" = "$last" ] || fail "the refusal of $f moved last from $last"
	done
	no_failed
fi

if wants 9; then
	step "9. Schema budget"
	base=$(field schema_objects)
	budget=$((base + 17))
	stop
	SERVER_FLAGS="--schema-budget $budget"
	start "$D" $SERVER_FLAGS
	n=1
	refused=""
	while [ $n -le 20 ]; do
		before=$(field schema_objects)
		last=$(field last)
		nx any owner apply -f "$(ex "thing$n" thing.json)" --tenant demo
		if [ "$CODE" = 2 ]; then
			refused=$n
			break
		fi
		[ "$CODE" = 0 ] || fail "thing$n exited $CODE: $OUT"
		[ "$(field schema_objects)" = $((before + 5)) ] || fail "thing$n added $(($(field schema_objects) - before)) schema objects, want 5"
		n=$((n + 1))
	done
	[ "$refused" = 4 ] || fail "refused at thing${refused:-none}, want thing4"
	say "$OUT"
	have=$((base + 15))
	need "error[P0601]" "thing4"
	need "needs 5 schema objects; the file has $have of a budget of $budget" "thing4"
	[ "$(field schema_objects)" = "$have" ] && [ "$(field last)" = "$last" ] || fail "the refusal changed schema_objects or last"
	say "thing1 to thing3 committed, 5 schema objects each; thing4 refused at $have of $budget"
	no_failed
fi

if wants 10; then
	step "10. A runaway writer"
	tenant loop
	# (a) and (b): 32 writers that always keep turns waiting. (c) and (d): 2 writers in a closed
	# loop, each pausing 2 ms after its reply, so its next write arrives during the other's turn
	# and the runaway never has a turn waiting when its own ends. The old queue let such a
	# writer rejoin ahead of a newcomer each time; (c) and (d) make 5 applies to catch it.
	for c in "a|loop|32|0s" "b|demo|32|0s" "c|loop|2|2ms" "d|demo|2|2ms"; do
		k=${c%%|*}
		rest=${c#*|}
		lt=${rest%%|*}
		rest=${rest#*|}
		conc=${rest%%|*}
		pause=${rest#*|}
		NEXTGEN_TOKEN=$TOKEN_loop "$BIN" load --tenant "$lt" --concurrency "$conc" --pause "$pause" --duration 6s --prefix "run$k" --dir "$D" >"$WORK/load-$k.out" 2>&1 &
		LP=$!
		sleep 1
		worst=0
		worst_ms=
		tries=1
		[ "$conc" -le 4 ] && tries=5
		i=1
		while [ $i -le $tries ]; do
			if [ "$k" = a ] || [ "$k" = b ]; then f="$EX/second.json"; [ "$k" = b ] && f="$EX/second-b.json"
			else f=$(ex "second-$k$i" d.json); fi
			nx 0 owner apply -f "$f" --tenant demo --timing
			took=$(say "$OUT" | sed -n 's/^timing: \([0-9.]*\) ms.*/\1/p' | head -1)
			[ -n "$took" ] || fail "no timing line: $OUT"
			t=$(int_ms "$took")
			[ "$t" -ge "$worst" ] && { worst=$t; worst_ms=$took; }
			i=$((i + 1))
		done
		applied_then=$(field applied)
		maxms=$(field admit_recent_max_ms)
		p50ms=$(field admit_recent_p50_ms)
		wait $LP || fail "load exited non-zero: $(cat "$WORK/load-$k.out")"
		OUT=$(cat "$WORK/load-$k.out")
		say "$OUT"
		refusals=$(say "$OUT" | sed -n 's/.*over-share refusals \([0-9]*\).*/\1/p' | head -1)
		others=$(say "$OUT" | sed -n 's/.*other errors \([0-9]*\).*/\1/p' | head -1)
		if [ "$conc" -gt 4 ]; then
			[ "${refusals:-0}" -ge 1 ] || fail "($k) no over-share refusals"
			need "error[Q0101]" "load ($k)"
		fi
		[ "${others:-x}" = 0 ] || fail "($k) load had other errors: ${others:-none reported}"
		bound=$(($(int_ms "$maxms") * 2 + 50))
		[ $bound -gt 500 ] && bound=500
		[ "$worst" -le "$bound" ] && [ "$worst" -lt 500 ] || fail "($k) the second's apply took $worst_ms ms, over the bound $bound ms"
		[ "$(field applied)" -gt "$applied_then" ] || fail "($k) the runaway stopped committing"
		say "($k) load of $conc in $lt: the second's apply took $worst_ms ms (the longest of $tries); bound 2 x $maxms + 50 = $bound ms (500 at most); first-in, first-out estimate $conc x $p50ms ms"
	done
	no_failed
fi

if wants 11; then
	step "11. The kept log: sealed segments, the chain, retention, an old format refused"
	# A fresh member with 4 KiB segments, so 200 applies seal several.
	stop
	D=$WORK/kept
	start "$D" --log-segment-bytes 4096
	tenant logt >/dev/null
	printf '%s\n' '{"changes": [{"op": "put", "kind": "workload", "name": "NAME", "fields": {"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3600"], "calls": ["queue"]}}]}' >"$EX11"
	i=1
	while [ $i -lt 200 ]; do
		sed "s/NAME/w$i/" "$EX11" >"$WORK/w.json"
		nx 0 owner apply -f "$WORK/w.json" --tenant logt
		i=$((i + 1))
	done
	nx 0 owner snapshot
	S11=$(say "$OUT" | awk '{print $NF}' | tail -1)
	n=$(ls "$D"/raft/history/*.seg 2>/dev/null | wc -l | tr -d ' ')
	[ "$n" -ge 2 ] || fail "after 200 applies and a snapshot at $S11, raft/history holds $n segments"
	OUT=$("$BIN" log verify --dir "$D" 2>&1) || fail "log verify: $OUT"
	say "$OUT"
	need "log ok: indexes 1.." "log verify"
	need "chain checked from chain(0)" "log verify"
	bytes=$(say "$OUT" | sed -n 's/.* segments, \([0-9]*\) bytes.*/\1/p')
	last=$(say "$OUT" | sed -n 's/.*indexes 1\.\.\([0-9]*\) .*/\1/p')
	say "$n sealed segments; the kept log holds $last entries in $bytes bytes, $((bytes / last)) bytes an entry"
	# Without the first segment (the bootstrap's kind revisions): the script's own applies.
	seg1=$(ls "$D"/raft/history/*.seg | head -1)
	seg2=$(ls "$D"/raft/history/*.seg | sed -n 2p)
	f2=$(od -An -t u8 -j 12 -N 8 "$seg2" | tr -d ' ')
	rest=$((bytes - $(wc -c <"$seg1")))
	OUT=$("$BIN" log read --dir "$D" --from $((last - 5)) --to $((last - 5)) 2>&1)
	say "entries $f2..$last: $rest bytes, $((rest / (last - f2 + 1))) bytes an entry on disk; one workload put's payload is $(say "$OUT" | sed 's/.*"entry"://' | wc -c | tr -d ' ') bytes of JSON"
	OUT=$("$BIN" log read --dir "$D" --from 3 --to 3 2>&1) || fail "log read: $OUT"
	say "$OUT" | cut -c1-200
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 1 ] && need '"index":3,' "log read" && need '"krs"' "log read (the bootstrap's kind revisions)"
	# A byte flipped inside a sealed record: log verify names it.
	F=$WORK/flipped
	cp -R "$D" "$F"
	seg=$(ls "$F"/raft/history/*.seg | head -1)
	at=$(($(wc -c <"$seg") / 2))
	printf '\x5a' | dd of="$seg" bs=1 seek=$at conv=notrunc 2>/dev/null || fail "dd"
	OUT=$("$BIN" log verify --dir "$F" 2>&1) && fail "log verify passed a flipped byte at $at in $seg: $OUT"
	say "$OUT"
	need "log bad: $seg: offset " "log verify on the flipped copy"
	off=$(say "$OUT" | sed -n 's/.*: offset \([0-9]*\):.*/\1/p')
	[ -n "$off" ] && [ "$off" -le "$at" ] || fail "log verify named offset $off for a byte flipped at $at"
	say "byte $at flipped in a sealed segment: log verify names the record at offset $off"
	rm -rf "$F"
	# Retention: a restart keeping 1 byte of sealed log, one more apply and a snapshot empty raft/history.
	kept=$(field log_kept_first)
	stop
	start "$D" --log-segment-bytes 4096 --log-keep-bytes 1
	sed "s/NAME/w200/" "$EX11" >"$WORK/w.json"
	nx 0 owner apply -f "$WORK/w.json" --tenant logt
	nx 0 owner snapshot
	n=$(ls "$D"/raft/history/*.seg 2>/dev/null | wc -l | tr -d ' ')
	[ "$n" = 0 ] || fail "with --log-keep-bytes 1, raft/history still holds $n segments"
	kept2=$(field log_kept_first)
	[ "$kept2" -gt "$kept" ] || fail "log_kept_first went from $kept to $kept2"
	say "with --log-keep-bytes 1: raft/history empty, log_kept_first $kept -> $kept2"
	# Retention recorded what it removed: the kept log still verifies, chained from that record,
	# and status names no missing history. (One more apply, so the kept log holds an entry.)
	sed "s/NAME/w201/" "$EX11" >"$WORK/w.json"
	nx 0 owner apply -f "$WORK/w.json" --tenant logt
	OUT=$("$BIN" log verify --dir "$D" 2>&1) || fail "log verify after retention: $OUT"
	need "log ok: indexes $kept2.." "log verify after retention"
	need "chain checked from the chain retention recorded before index $kept2" "log verify after retention"
	say "after retention: $OUT"
	nx 0 owner status
	has log_history && fail "status names missing history after retention: $OUT"
	# A live segment set to format 1: the server refuses with one line and leaves the directory as it was.
	stop
	O=$WORK/old
	cp -R "$D" "$O"
	seg=$(ls "$O"/raft/*.seg | head -1)
	printf '\x01\x00\x00\x00' | dd of="$seg" bs=1 seek=8 conv=notrunc 2>/dev/null || fail "dd"
	[ -f "$O/CLEAN" ] || fail "no clean-stop marker after a clean stop"
	before=$(cd "$O" && find . -type f | sort | xargs cksum)
	"$BIN" server --dir "$O" --tokens "$TOK" --secret-key "$D.secrets.key" >"$O.out" 2>"$O.err" && fail "server started on a format 1 segment"
	OUT=$(cat "$O.err")
	say "$OUT"
	[ "$(say "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "the refusal is not one line: $OUT"
	need "nextgen: $O holds a store in format 1 (log segment raft/$(basename "$seg")); this release reads format 2 only. Stores are disposable until v0.1.0: remove $O and start again." "the refusal"
	after=$(cd "$O" && find . -type f | sort | xargs cksum)
	[ "$before" = "$after" ] || fail "the refused start changed the directory"
	say "a format 1 segment: refused in one line, the directory unchanged"
	start "$D"
fi

if wants 12; then
	step "12. The store's conformance checks"
	# A fresh store of its own, through store.Store and store.View only: the three verdicts,
	# replay, rebuild after a child exits without Close, gap-free subscription, history and
	# as-of, times and the chain, the two reader counters (pools), and a nested read refused
	# at once (nested), and the reference history through a crash (refhistory). The nested
	# check makes one nested read on purpose, so its report goes to a file of its own, which
	# must hold that one line and no other.
	OUT=$(NEXTGEN_READ_CHECK="$WORK/conf.nested" "$BIN" debug conformance --dir "$WORK/conf" 2>"$WORK/conf.err") || fail "debug conformance: $OUT $(grep -v '^raft' "$WORK/conf.err" | tail -3)"
	say "$OUT"
	for c in verdicts replay rebuild subscribe history times pools nested refhistory; do
		need "ok $c" "debug conformance"
	done
	[ "$(wc -l <"$WORK/conf.nested" | tr -d ' ')" = 1 ] || fail "the conformance run reported other nested reads than its own check's: $(cat "$WORK/conf.nested")"
	grep -q 'rebuilding .*the last stop was not clean' "$WORK/conf.err" || fail "the rebuild check did not rebuild: $(grep -v '^raft' "$WORK/conf.err" | tail -3)"
fi

if wants 13; then
	step "13. A store of 5,000 tenants starts and serves"
	# The server's own walks over every tenant (start-up, the controllers, the sessions'
	# assignments, admission's plan) read with store.ScanBudget, not a person's 10,000-row
	# budget, and the tenant budget is held at plan time (P0604), never at the next start.
	stop
	MAIN_D=$D
	D=$WORK/many
	start "$D" --tenant-budget 5001
	n=0
	while [ $n -lt 5000 ]; do
		i=$n
		{
			printf '{"changes":['
			while [ $i -lt $((n + 1000)) ]; do
				[ $i -gt $n ] && printf ','
				printf '{"op":"put","kind":"tenant","name":"m%05d","fields":{}}' $i
				i=$((i + 1))
			done
			printf ']}\n'
		} >"$WORK/many.json"
		nx 0 owner apply -f "$WORK/many.json" --tenant root
		n=$((n + 1000))
	done
	nx 2 owner apply -f "$(ex m05000 tenant.json)" --tenant root
	need "error[P0604] tenant: adds 1 tenants; the store holds 5001 of a budget of 5001" "the 5,001st tenant"
	stop
	t0=$(date +%s)
	start "$D" --tenant-budget 5001
	t1=$(date +%s)
	grep -q 'budget' "$D.err" "$D.out" && fail "a read passed its budget at start: $(grep budget "$D.err" "$D.out" | head -2)"
	nx 0 owner get tenant m04999 --tenant root --field id
	nx 0 owner apply -f "$EX/solo.json" --tenant m04999
	need "committed" "a workload in the last tenant"
	say "5,000 tenants: the 5,001st refused at plan time (P0604); restarted and serving in $((t1 - t0)) s"
	stop
	D=$MAIN_D
	start "$D"
fi

stop
nested_reads
say ""
say "PASS"
rm -rf "$WORK"
