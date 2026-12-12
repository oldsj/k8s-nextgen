#!/usr/bin/env bash
# what-if.sh: what the controllers would decide at once if a node were silent or rebooted
# (plans/what-if.md, W1 and "Build log: W1"). The answer comes from the controllers' own
# functions, evaluated and not applied, with the hypothesis laid over the observations; this
# script asks it, checks that asking changes nothing, then does each thing for real and checks
# that the controllers decide what was predicted.
#
#   scripts/what-if.sh            # two fake nodes on this machine, no machine
#
# Two fake nodes, a and b; a tenant wi with a workload pg that mounts a pinned volume db and
# four that mount none, w1 to w4. Placement takes the smallest name, so all five are on a. w4
# listens on 8080; its second revision declares 8081, so it never reads ready, and its
# outcome fails at the progress deadline (the server's --progress-deadline, 20 s).
#
# It needs bash 3.2 and no jq or curl, prints each step's result, and on any failure prints the
# step and exits 1. Every nextgen command it runs is bounded: one that does not return within
# its bound ends the step with a failure (step 1.8 shows it, with the server stopped). The
# server runs with the test hooks, and an undeclared read by a controller (C0101) or a read
# nested inside a held view fails the script.
#
# What it relies on from nextgen, beyond scripts/hold.sh's list:
#   - `what-if node NAME silent|rebooted` prints one line per instance, as
#     "  restarts  W/0 of root/wi/W: generation G to G2 on node N, reason R, failures F (unchanged), last end E",
#     "  stays     W/0 of root/wi/W: STATE on node N, generation G, failures F (unchanged) (changed|unchanged): WHY";
#     a line "  none would open or end" under diagnoses; one line per progressing outcome, as
#     "  workload root/wi/W rev R: fails at D ms (...)" or "  workload root/wi/W rev R: unchanged
#     by the hypothesis, ...: the hypothesis does not change its answer: ..."; "  volume wi/db:
#     pinned, ..., contents existing, fixed on a"; and the limits under "limits:";
#   - a second what-if asked while one runs exits 2 with "a what-if is running now", and the
#     test fault NEXTGEN_TEST_CONTROLLER_FAULT=runtime:slow-what-if:NODE/FORM:MS holds one MS
#     longer (step 1.12);
#   - status has the figure damping_writes (step 1.3);
#   - `decisions --from I --controller controller:instances` prints
#     "I controller:instances workload W: REASON [update instance W/0 placed generation G2 node N, insert placement W/0.G2 REASON node N generation G2]";
#   - `decisions --cause` prints "    cause: the due time of outcome (entry), D ms on the running clock; ...";
#   - `get instance W/0 --tenant wi --field last_end` prints its last end, with "reason":"restarted".
set -u

ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-run}
say() { printf '%s\n' "$*"; }
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
STEP="" PASSED=0 OUT="" CODE=0 PID="" APID="" BPID=""
BOUND=${WHATIF_BOUND:-30} # seconds a nextgen command may take before the step fails

step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	[ "$MODE" = run ] && [ -n "${WORK:-}" ] && say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM

# bounded SECS COMMAND...: runs COMMAND with its output in OUT and its exit in CODE; a command
# that has not returned after SECS seconds is killed and CODE is 124.
bounded() {
	local secs=$1 p i=0
	shift
	"$@" >"$WORK/cmd.out" 2>&1 &
	p=$!
	while kill -0 "$p" 2>/dev/null; do
		i=$((i + 1))
		if [ $i -gt $((secs * 50)) ]; then
			kill -9 "$p" 2>/dev/null
			wait "$p" 2>/dev/null
			OUT=$(cat "$WORK/cmd.out")
			CODE=124
			return
		fi
		sleep 0.02
	done
	wait "$p"
	CODE=$?
	OUT=$(cat "$WORK/cmd.out")
}
# nx WANT ARGS...: nextgen with the owner's token, bounded; any exit but WANT fails the step.
nx() {
	local want=$1
	shift
	bounded "$BOUND" env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" "$@" --dir "$D"
	[ "$CODE" = 124 ] && fail "nextgen $* did not return within $BOUND s"
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
lacks() { has "$1" && fail "${2:-output} has \"$1\": $OUT"; return 0; }
vf() { nx 0 view workload "$1" --tenant wi --field "$2"; say "$OUT"; }
# waitv SECS NAME FIELD WANT: until the view's field reads WANT.
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\""
		sleep 0.1
	done
}
at() {
	nx 0 apply -f "$1" --tenant wi
	need committed "$1"
}
last() { nx 0 status --field last; say "$OUT"; }
# line PREFIX: the one line of OUT that begins with PREFIX.
line() { say "$OUT" | grep -F -- "$1" | head -1; }

# Step 1.8's probe: run as a child by the script itself, with the server stopped. It runs one
# what-if with a bound of 3 s, as any step does; that step must end with a failure.
if [ "$MODE" = stall-probe ]; then
	WORK=$(mktemp -d "$TMPROOT/what-if-probe.XXXXXX")
	BIN=$WHATIF_BIN D=$WHATIF_DIR TOKEN_owner=$WHATIF_TOKEN BOUND=3
	trap 'rm -rf "$WORK"' EXIT
	step "1.8 probe: a what-if against a server that does not answer"
	nx 0 what-if node a rebooted
	say "the what-if returned (exit $CODE): $OUT"
	exit 0
fi
[ "$MODE" = run ] || { say "usage: scripts/what-if.sh" >&2; exit 2; }

WORK=$(mktemp -d "$TMPROOT/what-if.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
SCALE=10
D=$WORK/main TOK=$WORK/tokens
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p
	[ -n "$PID" ] && kill -CONT "$PID" 2>/dev/null
	for p in $APID $BPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), two fake nodes"
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_a=$("$BIN" token add --file "$TOK" --node a | tail -1)
TOKEN_b=$("$BIN" token add --file "$TOK" --node b | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_a" ] && [ -n "$TOKEN_b" ] || fail "token add printed no token"
mkdir -p "$D" "$WORK/a" "$WORK/b"

STEP=setup
# The slow-what-if test fault holds `what-if node b rebooted` 4 s, so step 1.12 asks while one
# runs; no other step asks it.
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_CONTROLLER_FAULT=runtime:slow-what-if:b/rebooted:4000 \
	"$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" --progress-deadline 20s >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
URL="http://$(cat "$D/nextgen.addr")"
SCRIPT="w4=listen:8080,j=exit:0,late=late:6s"
# fakenode NAME [--reboot]: the fake node NAME on its own state directory; its pid in APID or
# BPID.
fakenode() {
	local n=$1 tok
	shift
	[ "$n" = a ] && tok=$TOKEN_a || tok=$TOKEN_b
	NEXTGEN_TOKEN="$tok" "$BIN" fake run --server "$URL" --node "$n" --dir "$WORK/$n" --script "$SCRIPT" --time-scale "$SCALE" "$@" >>"$WORK/$n.log" 2>&1 &
	if [ "$n" = a ]; then APID=$!; else BPID=$!; fi
}
# session SECS NAME: until node NAME has a session open.
session() {
	local end=$((SECONDS + $1))
	while :; do
		nx any node "$2" --field session
		[ "$CODE" = 0 ] && [ -n "$OUT" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "node $2 has no session after $1 s"
		sleep 0.1
	done
}
fakenode a
fakenode b
session 20 a
session 20 b
printf '{"changes":[{"op":"put","kind":"tenant","name":"wi","fields":{"description":"made by scripts/what-if.sh"}}]}' >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
IMG=docker.io/library/busybox:1.37
# w4's declaration with its port; ready_within is long, so no diagnosis opens while it is not
# ready, and only the progress deadline fails its outcome.
w4() { printf '{"op":"put","kind":"workload","name":"w4","fields":{"image":"%s","ports":[{"port":%s}],"ready_within":"600s"}}' "$IMG" "$1"; }
{
	printf '{"changes":['
	printf '{"op":"put","kind":"volume","name":"db","fields":{"class":"pinned","size":"64Mi"}},'
	printf '{"op":"put","kind":"workload","name":"pg","fields":{"image":"%s","mounts":[{"volume":"db","path":"/data"}]}},' "$IMG"
	for w in w1 w2 w3; do printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s"}},' "$w" "$IMG"; done
	w4 8080
	printf ']}'
} >"$WORK/up.json"
at "$WORK/up.json"
WS="pg w1 w2 w3 w4"

step "1.1 Five workloads are ready on a; volume db is fixed on a with its contents existing"
for w in $WS; do
	waitv 60 "$w" outcome.state converged
	[ "$(vf "$w" instance.node)" = a ] || fail "$w is on node $(vf "$w" instance.node), want a"
	[ "$(vf "$w" ready)" = ready ] || fail "$w does not read ready: $(vf "$w" ready)"
done
nx 0 view workload pg --tenant wi
need "on node a, attached" "view workload pg"
nx 0 decisions --from 1.0 --kind volume_node --tenant wi
need "its data now exists there" "the volume_node decisions"
for w in $WS; do eval "G_$w=$(vf "$w" instance.generation)"; eval "F_$w=$(vf "$w" instance.failures)"; done
say "1.1 pg, w1, w2, w3 and w4 converged and ready on a, generation $G_pg $G_w1 $G_w2 $G_w3 $G_w4; db fixed on a, its data existing"
say "PASS 1.1 five workloads are ready on a; volume db is fixed on a with its contents existing"

step "1.2 what-if node a rebooted"
nx 0 what-if node a rebooted
say "$OUT" | sed -n '/^instances/,$p' | sed 's/^/    /' | cut -c1-220
for w in $WS; do
	g=$(eval echo "\$G_$w")
	f=$(eval echo "\$F_$w")
	need "  restarts  $w/0 of root/wi/$w: generation $g to $((g + 1)) on node a, reason lost, failures $f (unchanged), last end " "what-if rebooted, $w"
done
n=$(say "$OUT" | grep -c '^  restarts  ')
[ "$n" = 5 ] || fail "what-if rebooted names $n restarts, want 5: $OUT"
lacks "  waits  " "what-if rebooted"
lacks "on node b" "what-if rebooted (a move)"
need "  volume wi/db: pinned, " "what-if rebooted, the facts"
need "contents existing, fixed on a" "what-if rebooted, the facts"
need "limits:" "what-if rebooted"
need "one evaluation:" "what-if rebooted, its limits"
need "reports as of now:" "what-if rebooted, its limits"
need "forms not asked: silent" "what-if rebooted, its limits"
need ", 0 failed" "what-if rebooted, its limits"
say "1.2 five restarts on a, reason lost, failures unchanged; none moves, none waits; db listed as a fact"
say "PASS 1.2 what-if node a rebooted names five instances as restarts, each from its generation to the next, on a, reason lost, failures unchanged; none moves and none waits; db is listed as fixed on a"
PRED=$OUT

step "1.3 Asking changes nothing"
# It compares every figure the controller runtime and admission move when a controller is
# invoked, reads, waits, decides, is held or spends its decision budget, and damping_writes:
# the calls that may have changed this run's damping buckets. A silent ask evaluates
# controller:diagnoses for each of the five workloads, which loads and refills its bucket: a
# copy, or that figure moves.
FIGS="decisions admit_turns decision_refusals decision_resends controller_invocations invocations_change invocations_report invocations_due invocations_start invocations_reset invocations_audit invoked_secrets invoked_instances invoked_diagnoses invoked_sign-in invoked_outcomes invoked_retirement controller_store_reads controller_waits controller_retries undeclared_reads controller_failures_held decision_holds_begun decision_budget_reads controller_records held_secrets held_instances held_diagnoses held_sign-in held_outcomes held_retirement damping_writes"
snap() {
	local f s="" v
	nx 0 status
	for f in $FIGS; do
		v=$(say "$OUT" | awk -v k="$f" '$1 == k { print $2; exit }')
		[ -n "$v" ] || fail "status has no figure $f"
		s="$s $f=$v"
	done
	say "$s"
}
figs0=$(snap)
dw0=$(say "$figs0" | sed -n 's/.* damping_writes=\([0-9]*\).*/\1/p')
[ "${dw0:-0}" -gt 0 ] || fail "status damping_writes is \"$dw0\" after five workloads were diagnosed: the figure counts nothing"
idx0=$(last)
n0=$(nx 0 decisions --from 1.0 --count && say "$OUT")
w0=$(nx 0 waits && say "$OUT" | sed 's/, in -*[0-9]* ms (/ (/')
for i in $(seq 1 20); do
	nx 0 what-if node a rebooted
	nx 0 what-if node a silent
done
figs1=$(snap)
idx1=$(last)
n1=$(nx 0 decisions --from 1.0 --count && say "$OUT")
w1=$(nx 0 waits && say "$OUT" | sed 's/, in -*[0-9]* ms (/ (/')
[ "$idx0" = "$idx1" ] || fail "the log's index moved from $idx0 to $idx1 during forty asks"
[ "$n0" = "$n1" ] || fail "the count of decisions moved from $n0 to $n1"
[ "$w0" = "$w1" ] || fail "the waits changed: before \"$w0\", after \"$w1\""
[ "$figs0" = "$figs1" ] || fail "status figures moved: before$figs0; after$figs1"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status undeclared_reads is $OUT"
say "1.3 forty asks: index $idx1, $n1 decisions, $(say "$w1" | grep -c .) waits, damping_writes $dw0 before and after, figures$figs1"
say "PASS 1.3 asking changed nothing: after forty asks the log's index, the count of decisions, the list of waits and the damping figures in status are as before, and no decision budget was spent"

step "1.4 a is rebooted for real"
I4=$(last)
kill -9 "$APID" 2>/dev/null
wait "$APID" 2>/dev/null
fakenode a --reboot
for w in $WS; do waitv 60 "$w" instance.generation $(($(eval echo "\$G_$w") + 1)); done
sleep 1 # anything else controller:instances would decide about them has been decided by now
nx 0 decisions --from "$I4" --controller controller:instances
say "$OUT" | sed 's/^/    /' | cut -c1-240
DEC=$OUT
for w in $WS; do
	g=$(eval echo "\$G_$w")
	g2=$((g + 1))
	f=$(eval echo "\$F_$w")
	OUT=$PRED
	l=$(line "  restarts  $w/0 of root/wi/$w: ")
	pg2=$(say "$l" | sed -n 's/.*generation [0-9]* to \([0-9]*\) on node \([a-z0-9-]*\), reason \([a-z]*\), failures \([0-9]*\) .*, last end \([a-z]*\)$/\1 \2 \3 \4 \5/p')
	[ -n "$pg2" ] || fail "1.2's answer has no restart for $w: $PRED"
	rec=$(say "$PRED" | grep -F -A1 -- "  restarts  $w/0 of root/wi/$w: " | sed -n 's/^ *the last end recorded, without its session: //p')
	[ -n "$rec" ] || fail "1.2's answer gives no last end record for $w: $PRED"
	set -- $pg2
	OUT=$DEC
	got=$(say "$OUT" | grep -c " controller:instances workload $w: ")
	[ "$got" = 1 ] || fail "controller:instances made $got decisions about $w after the reboot, want 1: $OUT"
	need " controller:instances workload $w: " "decisions about $w"
	need "update instance $w/0 placed generation $1 node $2" "the decision about $w, against 1.2's generation and node"
	need "insert placement $w/0.$1 $3 node $2 generation $1]" "the decision about $w, against 1.2's reason"
	[ "$1" = "$g2" ] || fail "1.2 named generation $1 for $w, want $g2"
	nx 0 get instance "$w/0" --tenant wi --field last_end
	case $OUT in *'"reason":"'"$5"'"'*) ;; *) fail "$w's last end is $OUT, want reason $5 as 1.2 named" ;; esac
	# The whole record, but for the session: a rebooted node's new session is not known ahead.
	got=$(say "$OUT" | sed 's/,"session":"[^"]*"//; s/"session":"[^"]*",//')
	[ "$got" = "$rec" ] || fail "$w's last end is $got without its session; 1.2 named $rec"
	got=$(vf "$w" instance.failures)
	[ "$got" = "$4" ] || fail "$w's failures are $got after the reboot, 1.2 named $4"
done
n=$(say "$DEC" | grep -c .)
[ "$n" = 5 ] || fail "controller:instances made $n decisions after the reboot, want 5: $DEC"
say "1.4 the five decisions match 1.2: generation, node a, reason lost, failures unchanged, the last end recorded (but its session); no other"
say "PASS 1.4 a is rebooted for real: the decisions controller:instances then makes about the five workloads are the ones 1.2 named (instance, generations, node, reason, failures), and it makes no other about them"
for w in $WS; do waitv 60 "$w" ready ready; done

step "1.5 what-if node a silent, just after a new revision of w4"
G4=$(vf w4 instance.generation)
printf '{"changes":[%s]}' "$(w4 8081)" >"$WORK/w4b.json"
at "$WORK/w4b.json"
waitv 30 w4 instance.generation $((G4 + 1))
nx 0 what-if node a silent
say "$OUT" | sed -n '/^instances/,/^limits:/p' | sed 's/^/    /' | cut -c1-220
SIL=$OUT
lacks "  restarts  " "what-if silent"
lacks "  placed  " "what-if silent"
lacks "  stops  " "what-if silent"
lacks "  waits  " "what-if silent"
lacks "  backoff  " "what-if silent"
lacks "  decides  " "what-if silent"
lacks "  not predicted " "what-if silent"
n=$(say "$OUT" | grep -c '^  stays     ')
[ "$n" = 5 ] || fail "what-if silent names $n instances that stay, want 5: $OUT"
for w in $WS; do need "  stays     $w/0 of root/wi/$w: placed on node a" "what-if silent, $w"; done
need "diagnoses (controller:diagnoses):
  none would open or end" "what-if silent"
l=$(line "  workload root/wi/w4 rev ")
DUE=$(say "$l" | sed -n 's/.*: fails at \([0-9]*\) ms (.*/\1/p')
[ -n "$DUE" ] || fail "what-if silent does not say w4's outcome fails at a due time: $l"
lacks "may converge" "what-if silent"
say "1.5 no decision by controller:instances; pg, w1 to w4 stay; no diagnosis opens; w4's outcome fails at $DUE ms"
say "PASS 1.5 what-if node a silent, asked just after a new revision of one workload: no decision by instances is named and five instances stay; no diagnosis would open; that revision's outcome would not converge, and fails at the due time named"

step "1.6 a is stopped for real"
I6=$(last)
kill -9 "$APID" 2>/dev/null
wait "$APID" 2>/dev/null
APID=""
waitv 60 w4 outcome.state failed
nx 0 decisions --from "$I6" --controller controller:instances --count
[ "$OUT" = 0 ] || fail "controller:instances decided after a stopped: $(nx 0 decisions --from "$I6" --controller controller:instances && say "$OUT")"
nx 0 decisions --from "$I6" --controller controller:diagnoses --count
[ "$OUT" = 0 ] || fail "controller:diagnoses decided after a stopped: $(nx 0 decisions --from "$I6" --controller controller:diagnoses && say "$OUT")"
nx 0 decisions --from "$I6" --controller controller:outcomes --cause
say "$OUT" | sed 's/^/    /' | cut -c1-240
need "workload w4: w4: rev " "the outcome decision"
need "cause: the due time of outcome (entry), $DUE ms on the running clock" "the outcome's failure, against 1.5's due time"
say "1.6 no decision by instances or diagnoses; w4's outcome failed at the due time $DUE ms that 1.5 named"
say "PASS 1.6 a is stopped for real and its reports go stale: no decision by instances or diagnoses follows, and that outcome fails at the due time 1.5 named"

step "1.7 A node, a form or a token the what-if does not answer"
nx 2 what-if node nosuch silent
need 'node "nosuch" is not known to this control plane' "an unknown node"
need "The nodes it knows: a, b" "an unknown node"
need "what-if node NAME silent|rebooted" "an unknown node"
nx 2 what-if node a removed
need 'no form "removed"' "an unknown form"
need "what-if node NAME silent" "an unknown form"
need "what-if node NAME rebooted" "an unknown form"
TOKEN_wi=$("$BIN" token add --file "$TOK" --person dora --role admin --tenant wi | tail -1)
end=$((SECONDS + 20))
until bounded 10 env NEXTGEN_TOKEN="$TOKEN_wi" "$BIN" list workload --tenant wi --dir "$D" && [ "$CODE" = 0 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the token below the root is not accepted after 20 s: $OUT"
	sleep 0.2
done
bounded "$BOUND" env NEXTGEN_TOKEN="$TOKEN_wi" "$BIN" what-if node a silent --dir "$D"
[ "$CODE" = 2 ] || fail "a token below the root: what-if exited $CODE, want 2: $OUT"
need "below the root, so it may only read that tenant and the tenants below it, through get, list, history and diff" "a token below the root"
say "1.7 refused, exit 2, each saying what may be asked"
say "PASS 1.7 a node the store does not know, a form it does not know and a token below the root are each refused, and the refusal says what may be asked"

# a comes back on its state directory, as after a network cut: its executions are adopted.
fakenode a
session 20 a
waitv 60 pg ready ready

step "1.9 A held workload stays held under both forms"
printf '{"changes":[{"op":"put","kind":"workload","name":"w1","fields":{"image":"%s","hold":"recovering"}}]}' "$IMG" >"$WORK/hold.json"
at "$WORK/hold.json"
waitv 60 w1 instance.state held
for form in silent rebooted; do
	nx 0 what-if node a $form
	l=$(line "  stays     w1/0 of root/wi/w1: held on node a, ")
	[ -n "$l" ] || fail "what-if $form does not say w1 stays held: $OUT"
	say "    $form: $(say "${l#  }" | cut -c1-220)"
	case $l in *"(unchanged): it waits for the hold on w1 to be lifted: it is held (recovering since"*) ;; *) fail "what-if $form gives w1 no why, or the wrong one: $l" ;; esac
done
say "1.9 under silent and under rebooted, w1 stays held, because it waits for its hold to be lifted"
say "PASS 1.9 a held workload stays held under both forms, and the answer says why"

step "1.10 A done job stays done under both forms"
printf '{"changes":[{"op":"put","kind":"workload","name":"j","fields":{"image":"%s","lifecycle":"job"}}]}' "$IMG" >"$WORK/job.json"
at "$WORK/job.json"
waitv 60 j instance.state done
[ "$(vf j instance.node)" = a ] || fail "j ran on node $(vf j instance.node), want a"
for form in silent rebooted; do
	nx 0 what-if node a $form
	l=$(line "  stays     j/0 of root/wi/j: done on node a, ")
	[ -n "$l" ] || fail "what-if $form does not say j stays done: $OUT"
	say "    $form: $(say "${l#  }" | cut -c1-220)"
	case $l in *"(unchanged): j/0: the job is done (generation 1 exited 0), and is not started again until a revision needs a new generation"*) ;; *) fail "what-if $form gives j no why, or the wrong one: $l" ;; esac
done
say "1.10 under silent and under rebooted, j stays done: it exited 0, and only a new revision runs it again"
say "PASS 1.10 a done job stays done under both forms, and the answer says why"

step "1.11 An outcome whose instance is on a node the hypothesis leaves alone is not said to fail"
# late reads ready 6 s after its start (the fake node's late:6s), well before the deadline.
printf '{"changes":[{"op":"put","kind":"workload","name":"late","fields":{"image":"%s"}}]}' "$IMG" >"$WORK/late.json"
at "$WORK/late.json"
waitv 30 late instance.state placed
[ "$(vf late instance.node)" = a ] || fail "late is on node $(vf late instance.node), want a"
[ "$(vf late outcome.state)" = progressing ] || fail "late's outcome is $(vf late outcome.state) before the ask, want progressing"
nx 0 what-if node b silent
l=$(line "  workload root/wi/late rev ")
say "    $(say "${l#  }" | cut -c1-260)"
[ -n "$l" ] || fail "what-if node b silent lists no outcome for late: $OUT"
case $l in *": fails at "*) fail "what-if node b silent says late's outcome fails, though its instance is on a: $l" ;; esac
case $l in *": unchanged by the hypothesis, "*"fails at "*": the hypothesis does not change its answer: "*) ;; *) fail "what-if node b silent does not say late's outcome is unchanged, with its deadline: $l" ;; esac
[ "$(vf late outcome.state)" = progressing ] || fail "late's outcome was decided before the ask had answered; the step proves nothing: $(vf late outcome.state)"
I11=$(last)
kill -9 "$BPID" 2>/dev/null
wait "$BPID" 2>/dev/null
BPID=""
waitv 60 late outcome.state converged
nx 0 decisions --from "$I11" --controller controller:outcomes
say "$OUT" | sed 's/^/    /' | cut -c1-200
need "workload late: late: ready for " "the decision that converges late"
say "1.11 the answer said late's outcome is unchanged by b, with its deadline; b stopped for real, and late converged"
say "PASS 1.11 an outcome on a node the hypothesis leaves alone: the answer does not say it fails, and it converges when that node goes on reporting"

step "1.12 One what-if at a time: four asked at once, three refused at once, an apply meanwhile commits"
# The test fault holds `what-if node b rebooted` 4 s. Each ask runs in the background and
# writes its exit and output; whichever takes the what-if first holds one reader 4 s.
rm -f "$WORK"/ask*.code
for i in 1 2 3 4; do
	(
		env NEXTGEN_TOKEN="$TOKEN_owner" "$BIN" what-if node b rebooted --dir "$D" >"$WORK/ask$i.out" 2>&1
		echo $? >"$WORK/ask$i.tmp" && mv "$WORK/ask$i.tmp" "$WORK/ask$i.code"
	) &
done
sleep 1.5
done1=$(ls "$WORK"/ask*.code 2>/dev/null | wc -l | tr -d ' ')
[ "$done1" = 3 ] || fail "1.5 s after four asks, $done1 have answered, want 3 (refused at once), one still running"
printf '{"changes":[{"op":"put","kind":"workload","name":"w2","fields":{"image":"%s","ready_within":"300s"}}]}' "$IMG" >"$WORK/w2b.json"
at "$WORK/w2b.json"
running=$(ls "$WORK"/ask*.code 2>/dev/null | wc -l | tr -d ' ')
[ "$running" = 3 ] || fail "the apply committed only after the running what-if had answered: it proves nothing"
end=$((SECONDS + BOUND))
until [ "$(ls "$WORK"/ask*.code 2>/dev/null | wc -l | tr -d ' ')" = 4 ]; do
	[ "$SECONDS" -ge "$end" ] && fail "the running what-if has not answered after $BOUND s"
	sleep 0.1
done
ok=0 refused=0
for i in 1 2 3 4; do
	c=$(cat "$WORK/ask$i.code")
	OUT=$(cat "$WORK/ask$i.out")
	case $c in
	0) ok=$((ok + 1)); need "limits:" "the what-if that ran"; need "cost: one what-if runs at a time" "the what-if that ran" ;;
	2) refused=$((refused + 1)); need "a what-if is running now, and one runs at a time so that asking never holds more than one of the API's readers: ask again when it has answered" "a refused ask" ;;
	*) fail "ask $i exited $c: $OUT" ;;
	esac
done
[ "$ok" = 1 ] && [ "$refused" = 3 ] || fail "$ok asks answered and $refused were refused, want 1 and 3"
say "1.12 three refused within 1.5 s with the words; the apply committed while the fourth held its reader; the fourth answered"
say "PASS 1.12 one what-if at a time: of four asked at once three are refused at once, saying why, and an apply meanwhile commits"

step "1.8 A command that does not return ends the step with a failure"
kill -STOP "$PID"
t0=$SECONDS
bounded 30 env WHATIF_BIN="$BIN" WHATIF_DIR="$D" WHATIF_TOKEN="$TOKEN_owner" TMPDIR="$WORK" bash "$0" stall-probe
kill -CONT "$PID"
say "$OUT" | sed 's/^/    /'
[ "$CODE" = 1 ] || fail "the probe exited $CODE with the server stopped, want 1: $OUT"
need 'FAIL in step "1.8 probe: a what-if against a server that does not answer": nextgen what-if node a rebooted did not return within 3 s' "the probe"
[ $((SECONDS - t0)) -le 15 ] || fail "the probe took $((SECONDS - t0)) s"
nx 0 status --field last
say "1.8 with the server stopped, the what-if did not return and the step failed after its bound of 3 s; the server answers again"
say "PASS 1.8 the step ends with a failure when a command does not return"

STEP=end
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status undeclared_reads is $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
PASSED=1
say ""
say "what-if.sh: 12 of 12 passed"
