#!/usr/bin/env bash
# what-if.sh: what the controllers would decide at once if a node were silent or rebooted
# (plans/what-if.md, W1 and "Build log: W1"), or if the node a volume is fixed on reported it
# missing (W3 and "Build log: W3", steps 3.1 to 3.11). The answer comes from the controllers' own
# functions, evaluated and not applied, with the hypothesis laid over the observations; this
# script asks it, checks that asking changes nothing, then does each thing for real and checks
# that the controllers decide what was predicted.
#
#   scripts/what-if.sh            # two fake nodes on this machine, no machine
#
# Two fake nodes, a and b; a tenant wi with a workload pg that mounts a pinned volume db and
# four that mount none, w1 to w4. b joins once the five are placed on a: placement takes the
# node with the least declared memory placed on it (plans/second-node.md, slice P), so with both
# nodes live they would spread. b is stopped before the job j and the workload late are applied,
# so that they go to a too. A node whose session expires opens R0117 on each workload placed
# there (steps 1.5 and 1.6). w4 listens on 8080; its second revision declares 8081, so it
# never reads ready, and its outcome fails at the progress deadline (the server's
# --progress-deadline, 20 s). Before the W3 steps, the job j and the workload late are
# deleted, so pg and w1 to w4 are the tenant's live workloads; the fake node a keeps a volume
# as a file under its directory, volumes/ID.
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
#   - `get instance W/0 --tenant wi --field last_end` prints its last end, with "reason":"restarted";
#   - `what-if volume NAME missing --tenant T` prints "  backoff   W/0 of root/wi/W: backoff on
#     node N, generation G, failures F (was F0), backoff B ms, last end volume wi/NAME missing: WHY",
#     with "            when: ..." under it, "  opens  R0112 for root/wi/W (node N, volume NAME):
#     WHY", "unchanged: root/wi/W, ...", "nothing would change: WHY" when nothing would, "node N
#     has no session now: ..." as its third line when the node has none, and "  not a
#     suggestion: `volume replace NAME --empty --tenant T` is the one command ...";
#   - the fake node reports a volume missing, and makes nothing, when its file is gone and the
#     control plane says its contents exist, and keeps a file still there when told the contents
#     are new; `volume replace NAME --empty` exits 2 with "still reports volume NAME present
#     (attached)" while the node reports it attached, and is accepted while it has no session;
#   - `fake exit --dir DIR --workload W --code 1` ends W's running process on that fake node.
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
session 20 a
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
for w in $WS; do waitv 60 "$w" instance.node a; done
fakenode b
session 20 b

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
# Since slice P, a silent node's session is taken as expired, and R0117 opens on each workload
# placed there. controller:diagnoses then decides about each first, so controller:outcomes is not
# evaluated for them and w4's due time is read from waits.
for w in $WS; do need "  opens  R0117 for root/wi/$w: $w: opens error[R0117] $w's node a has been silent since " "what-if silent, $w"; done
n=$(say "$OUT" | grep -c '^  opens  \|^  ends  ')
[ "$n" = 5 ] || fail "what-if silent names $n diagnoses, want R0117 on the five: $OUT"
need "not printed: controller:outcomes for workload root/wi/w4: not predicted, because controller:diagnoses would decide about it first" "what-if silent"
lacks "may converge" "what-if silent"
nx 0 waits
l=$(say "$OUT" | grep '^controller:outcomes ' | grep -F ': w4: rev ' | head -1)
DUE=$(say "$l" | sed -n 's/.*: due at \([0-9]*\) ms on the running clock.*/\1/p')
[ -n "$DUE" ] || fail "waits gives no due time for w4's outcome: $OUT"
say "1.5 no decision by controller:instances; pg, w1 to w4 stay; R0117 would open on each; w4's outcome not predicted, its due time in waits $DUE ms"
say "PASS 1.5 what-if node a silent, asked just after a new revision of one workload: no decision by instances is named and five instances stay; R0117 would open on each, and that revision's outcome, which R0117 comes before, is not predicted"

step "1.6 a is stopped for real"
I6=$(last)
kill -9 "$APID" 2>/dev/null
wait "$APID" 2>/dev/null
APID=""
waitv 60 w4 outcome.state failed
nx 0 decisions --from "$I6" --controller controller:instances --count
[ "$OUT" = 0 ] || fail "controller:instances decided after a stopped: $(nx 0 decisions --from "$I6" --controller controller:instances && say "$OUT")"
nx 0 decisions --from "$I6" --controller controller:diagnoses
for w in $WS; do need "workload $w: $w: opens error[R0117] $w's node a has been silent since " "the diagnoses decisions, against 1.5's"; done
n=$(say "$OUT" | grep -c .)
[ "$n" = 5 ] || fail "controller:diagnoses made $n decisions after a stopped, want R0117 on the five 1.5 named: $OUT"
nx 0 decisions --from "$I6" --controller controller:outcomes --cause
say "$OUT" | sed 's/^/    /' | cut -c1-240
need "workload w4: w4: rev " "the outcome decision"
need "cause: the due time of outcome (entry), $DUE ms on the running clock" "the outcome's failure, against 1.5's due time"
say "1.6 no decision by instances; R0117 opened on the five 1.5 named; w4's outcome failed at the due time $DUE ms that 1.5 read"
say "PASS 1.6 a is stopped for real and its reports go stale: no decision by instances follows, controller:diagnoses opens R0117 on the five 1.5 named, and that outcome fails at the due time 1.5 read"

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
# Since two-tenants R1 a token below the root is answered, for its own tenant only.
[ "$CODE" = 0 ] || fail "a token below the root: what-if exited $CODE, want 0: $OUT"
need "answers about tenants other than" "a token below the root"
need "are not shown, and nothing here says whether there are any" "a token below the root"
say "1.7 the two refused, exit 2, each saying what may be asked; the token below the root answered for its tenant, with the line that other tenants are not shown"
say "PASS 1.7 a node the store does not know and a form it does not know are each refused, and the refusal says what may be asked; a token below the root is answered for its own tenant and told that other tenants are not shown"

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

# b is stopped, so that j and late go to a: with b live, placement would take b, which has no
# memory placed. 1.11 asks about b while it is stopped.
kill -9 "$BPID" 2>/dev/null
wait "$BPID" 2>/dev/null
BPID=""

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
waitv 60 late outcome.state converged
nx 0 decisions --from "$I11" --controller controller:outcomes
say "$OUT" | sed 's/^/    /' | cut -c1-200
need "workload late: late: ready for " "the decision that converges late"
say "1.11 the answer said late's outcome is unchanged by b, with its deadline; with b stopped since before 1.10, late converged"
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

# W3 (plans/what-if.md, "Build log: W3"): a volume the node cannot find. j and late are
# deleted first, so pg and w1 to w4 are the tenant's live workloads. Node b is down from 1.10
# on, and w1 is held from 1.9. The steps run in the order 3.1, 3.3, 3.2, then 3.4 to 3.11:
# asking must change nothing before the thing is done for real. 3.11 adds the workload cr and
# its volume cv.
STEP="setup for W3"
for w in j late; do
	nx 0 get workload $w --tenant wi --field id
	id=$OUT
	nx 0 delete workload $w --tenant wi
	end=$((SECONDS + 30))
	until nx 0 get --id "$id" --field state && [ "$OUT" = retired ]; do
		[ "$SECONDS" -ge "$end" ] && fail "$w is $OUT 30 s after its delete, want retired"
		sleep 0.2
	done
done
waitv 60 pg ready ready
OTHERS="w1 w2 w3 w4"
pgput() { printf '{"changes":[{"op":"put","kind":"workload","name":"pg","fields":{"image":"%s","mounts":[{"volume":"db","path":"/data"}]%s}}]}' "$IMG" "$1"; }

step "3.1 what-if volume db missing"
G3=$(vf pg instance.generation)
[ "$(vf pg instance.failures)" = 0 ] || fail "pg has failures $(vf pg instance.failures) before the ask, want 0"
nx 0 what-if volume db missing --tenant wi
say "$OUT" | sed 's/^/    /'
PRED3=$OUT
need "what-if volume wi/db missing: read at index " "what-if volume"
need "hypothesis: node a, where volume wi/db is fixed, reports it missing when told it exists" "what-if volume"
l=$(line "  backoff   pg/0 of root/wi/pg: ")
[ -n "$l" ] || fail "what-if volume does not say pg's instance would go to backoff: $OUT"
case $l in *": backoff on node a, generation $G3, failures 1 (was 0), backoff "*" ms, last end volume wi/db missing: pg/0: execution $G3 ended (a pinned volume is missing: wi/db (what the node says of it is not known ahead)); failures 1, backoff "*) ;; *) fail "pg's verdict is not an end with the volume named, failures 1 and a backoff: $l" ;; esac
BO3=$(say "$l" | sed -n 's/.*, backoff \([0-9]*\) ms, last end .*/\1/p')
[ -n "$BO3" ] && [ "$BO3" -gt 0 ] || fail "pg's verdict names no backoff in ms: $l"
REC3=$(say "$PRED3" | grep -F -A1 -- "  backoff   pg/0 of root/wi/pg: " | sed -n 's/^ *the last end recorded, without its session: //p')
[ -n "$REC3" ] || fail "what-if volume gives no last end record for pg: $OUT"
n=$(say "$OUT" | sed -n '/^instances/,/^diagnoses/p' | grep -c '^  [a-z]')
[ "$n" = 1 ] || fail "what-if volume lists $n instances, want pg's alone: $OUT"
l=$(line "  opens  R0112 for root/wi/pg (node a, volume db): ")
[ -n "$l" ] || fail "what-if volume does not say R0112 would open on pg naming db and a: $OUT"
need "pg is not started: node a reports its pinned volume db missing" "R0112's reason"
n=$(say "$OUT" | sed -n '/^diagnoses/,/^outcomes/p' | grep -c '^  opens\|^  ends')
[ "$n" = 1 ] || fail "what-if volume names $n diagnoses, want R0112 alone: $OUT"
need "unchanged: root/wi/w1, root/wi/w2, root/wi/w3, root/wi/w4" "what-if volume, the four others"
for w in $OTHERS; do
	lacks "root/wi/$w:" "what-if volume (an instance of $w)"
	lacks "for root/wi/$w" "what-if volume (a diagnosis of $w)"
	lacks "workload root/wi/$w rev" "what-if volume (an outcome of $w)"
done
lacks "other answers that differ:" "what-if volume"
need "  volume wi/db: pinned, " "what-if volume, the facts"
need "contents existing, fixed on a" "what-if volume, the facts"
need "node a is told that volume wi/db's contents exist (it reported the volume made there), so it never makes it empty" "what-if volume, the facts"
need "and does not start the instance. No controller changes that" "what-if volume, the facts"
# The command is named in a sentence that says it is not a suggestion, what running it tells
# the node, and what the node does with a volume it still holds; never alone on a line.
need "  not a suggestion: \`volume replace db --empty --tenant root/wi\` is the one command that changes what node a is told, and it is for a volume whose data is known to be lost. Running it tells node a that the volume's contents are new. A node that still holds the volume (on the agent, its logical volume with a filesystem on it) keeps it and mounts it as it is, with its data; a node that cannot find it makes it, empty" "what-if volume, the facts"
need "node a last reported it attached" "what-if volume, the facts"
say "$OUT" | grep -q '^ *volume replace' && fail "the answer prints the command alone on a line: $OUT"
lacks "the one command that changes what the node is told:" "what-if volume, the facts"
# The figures are for an end of the generation running now; the when line says when the end
# would really come, and with what figures after a revision (3.2 does it) and after a failure.
need "            when: not at once. A running execution does not end when its volume goes: the figures are for an end of generation $G3, the one it runs now, but the volume's end comes at a later start. After a revision, which resets the failures in a row, it is with failures 1 and backoff $BO3 ms, as named; if generation $G3 fails first, it is at generation $((G3 + 1)) with failures 2 and backoff $((BO3 * 2)) ms" "what-if volume, pg's when"
need "the node's own words are not known ahead" "what-if volume, its limits"
need ", 0 failed" "what-if volume, its limits"
lacks "nothing would change" "what-if volume"
lacks "has no session now" "what-if volume, node a with a session"
# The command the answer names is refused now, as the answer says, and changes nothing.
nx 2 volume replace db --empty --tenant wi
need "node a still reports volume db present (attached)" "volume replace while the volume is attached"
say "3.1 pg/0 would end, volume wi/db missing, failures 1, backoff $BO3 ms, at a later start than generation $G3; R0112 would open naming db and a; w1 to w4 unchanged; the command named as not a suggestion; volume replace is refused now, as the answer says"
say "PASS 3.1 what-if volume db missing: pg's instance would end with the volume named, failures 1, a backoff, at a later start, as its when line says; R0112 would open naming db and a; the four other workloads are unchanged; the one command is named as not a suggestion, with what it tells the node"

step "3.3 Asking about a volume changes nothing"
figs0=$(snap)
idx0=$(last)
n0=$(nx 0 decisions --from 1.0 --count && say "$OUT")
w0=$(nx 0 waits && say "$OUT" | sed 's/, in -*[0-9]* ms (/ (/')
for i in $(seq 1 20); do nx 0 what-if volume db missing --tenant wi; done
figs1=$(snap)
idx1=$(last)
n1=$(nx 0 decisions --from 1.0 --count && say "$OUT")
w1=$(nx 0 waits && say "$OUT" | sed 's/, in -*[0-9]* ms (/ (/')
[ "$idx0" = "$idx1" ] || fail "the log's index moved from $idx0 to $idx1 during twenty asks"
[ "$n0" = "$n1" ] || fail "the count of decisions moved from $n0 to $n1"
[ "$w0" = "$w1" ] || fail "the waits changed: before \"$w0\", after \"$w1\""
[ "$figs0" = "$figs1" ] || fail "status figures moved: before$figs0; after$figs1"
say "3.3 twenty asks: index $idx1, $n1 decisions, $(say "$w1" | grep -c .) waits, $(say "$figs1" | grep -o 'damping_writes=[0-9]*') before and after"
say "PASS 3.3 asking about a volume changed nothing: after twenty asks the log's index, the count of decisions, the list of waits and the figures in status (damping_writes among them) are as before"

step "3.2 The fake node's volume file is removed and pg is restarted"
VOLS=$(ls "$WORK/a/volumes")
[ "$(say "$VOLS" | grep -c .)" = 1 ] || fail "node a holds $(say "$VOLS" | grep -c .) volume files, want db's alone: $VOLS"
DBF=$WORK/a/volumes/$VOLS
I32=$(last)
rm -f "$DBF"
# env is a restart field, so the revision needs a new generation: the node starts it and finds
# the volume gone. A change to a live field such as ready_within leaves the running execution
# be, and nothing ends (the first run of this step changed ready_within, and no R0112 opened).
pgput ',"env":{"STEP":"3.2"}' >"$WORK/pg2.json"
at "$WORK/pg2.json"
end=$((SECONDS + 60))
until nx 0 decisions --from "$I32" --controller controller:diagnoses && has "R0112 open"; do
	[ "$SECONDS" -ge "$end" ] && fail "no R0112 opened within 60 s after db's file was removed: $OUT"
	sleep 0.2
done
nx 0 decisions --from "$I32" --controller controller:instances
say "$OUT" | sed 's/^/    /' | cut -c1-260
DEC=$OUT
l=$(say "$DEC" | grep -F "a pinned volume is missing" | head -1)
[ -n "$l" ] || fail "controller:instances made no decision on a missing volume: $DEC"
g=$(say "$l" | sed -n 's/.*: pg\/0: execution \([0-9]*\) ended (a pinned volume is missing: .*/\1/p')
[ -n "$g" ] || fail "the decision on the missing volume names no generation: $l"
say "$DEC" | grep -F -B100 -- "$l" | grep -q "restart as generation $g on a, failures in a row reset" || fail "generation $g was not the revision's restart on a: $DEC"
[ "$g" -gt "$G3" ] || fail "the volume's end came at generation $g; 3.1's when line says a later start than generation $G3"
OUT=$l
need "pg/0: execution $g ended (a pinned volume is missing: " "the decision, against 3.1"
need "); failures 1, backoff " "the decision, against 3.1's failures"
need "[update instance pg/0 backoff generation $g node a failures 1 backoff_ms $BO3]" "the decision's row, against 3.1's failures and backoff of $BO3 ms"
nx 0 get instance pg/0 --tenant wi --field last_end
got=$(say "$OUT" | sed 's/,"session":"[^"]*"//; s/"session":"[^"]*",//; s/,"error":"[^"]*"//; s/"error":"[^"]*",//')
want=$(say "$REC3" | sed 's/,"error":"[^"]*"//; s/"error":"[^"]*",//')
[ "$got" = "$want" ] || fail "pg's last end is $got without its session and error; 3.1 named $want"
nx 0 decisions --from "$I32" --controller controller:diagnoses
say "$OUT" | sed 's/^/    /' | cut -c1-260
n=$(say "$OUT" | grep -c "R0112 open")
[ "$n" = 1 ] || fail "controller:diagnoses opened R0112 $n times, want once: $OUT"
need "pg is not started: node a reports its pinned volume db missing" "the diagnosis"
[ -e "$DBF" ] && fail "node a made db again, empty: $DBF"
nx 0 decisions --from "$I32" --kind volume_node --tenant wi --count
[ "$OUT" = 0 ] || fail "volume_node decisions were made about db: $(nx 0 decisions --from "$I32" --kind volume_node --tenant wi && say "$OUT")"
say "3.2 generation $g failed with the volume named, failures 1, backoff $BO3 ms, the last end as 3.1 named (but the node's words and session); R0112 opened once, naming db and a; no file and no volume_node decision"
say "PASS 3.2 the fake node's volume file is removed and pg is restarted: the decisions made are the ones 3.1 named, and no volume was made"

step "3.4 The one command the answer names: volume replace db --empty"
# The command is run as 3.1's answer named it, now that the volume's data is gone.
CMD3=$(say "$PRED3" | sed -n 's/^  not a suggestion: `\([^`]*\)` is the one command .*/\1/p')
[ -n "$CMD3" ] || fail "3.1's answer names no command: $PRED3"
I34=$(last)
nx 0 $CMD3
say "    $CMD3: $(say "$OUT" | tail -1)"
waitv 60 pg ready ready
[ -e "$DBF" ] || fail "pg is ready, and node a holds no file for db"
end=$((SECONDS + 30))
until nx 0 decisions --from "$I34" --kind volume_node --tenant wi && has "its data now exists there"; do
	[ "$SECONDS" -ge "$end" ] && fail "db's contents are not recorded as existing 30 s after pg read ready: $OUT"
	sleep 0.2
done
say "3.4 replaced; node a made db empty, pg reads ready, db's contents existing again"
say "PASS 3.4 the command the answer named changes what the node is told: after volume replace db --empty, node a makes db empty and pg runs"

step "3.5 Nothing would change: a volume fixed on no node, and a volume no workload mounts"
printf '{"changes":[{"op":"put","kind":"volume","name":"spare","fields":{"class":"pinned","size":"64Mi"}}]}' >"$WORK/spare.json"
at "$WORK/spare.json"
nx 0 what-if volume spare missing --tenant wi
say "$OUT" | sed -n '1,/^limits:/p' | sed 's/^/    /' | cut -c1-260
need "nothing would change: volume wi/spare is fixed on no node: no node is told of it, so none can report it missing" "what-if spare, unfixed"
need "unchanged: root/wi/pg, root/wi/w1, root/wi/w2, root/wi/w3, root/wi/w4" "what-if spare, unfixed"
need "  none: no workload mounts the volume, and no other answer differs" "what-if spare, unfixed"
need "diagnoses (controller:diagnoses):
  none would open or end" "what-if spare, unfixed"
spput() { printf '{"changes":[{"op":"put","kind":"workload","name":"sp","fields":{"image":"%s"%s}}]}' "$IMG" "$1"; }
spput ',"mounts":[{"volume":"spare","path":"/data"}]' >"$WORK/sp.json"
at "$WORK/sp.json"
waitv 60 sp ready ready
end=$((SECONDS + 30))
until nx 0 what-if volume spare missing --tenant wi && has "contents existing, fixed on a"; do
	[ "$SECONDS" -ge "$end" ] && fail "spare's contents are not existing on a 30 s after sp read ready: $OUT"
	sleep 0.2
done
need "  backoff   sp/0 of root/wi/sp: " "what-if spare, mounted by sp"
n=$(say "$OUT" | sed -n '/^instances/,/^diagnoses/p' | grep -c '^  [a-z]')
[ "$n" = 1 ] || fail "what-if spare lists $n instances, want sp's alone: $OUT"
need "unchanged: root/wi/pg, root/wi/w1, root/wi/w2, root/wi/w3, root/wi/w4" "what-if spare, mounted by sp"
spput '' >"$WORK/sp2.json"
at "$WORK/sp2.json"
waitv 60 sp ready ready
nx 0 what-if volume spare missing --tenant wi
say "$OUT" | sed -n '1,/^diagnoses/p' | sed 's/^/    /' | cut -c1-260
need "nothing would change: no workload mounts volume wi/spare, so no instance would end and no diagnosis would open" "what-if spare, unmounted"
need "unchanged: root/wi/pg, root/wi/sp, root/wi/w1, root/wi/w2, root/wi/w3, root/wi/w4" "what-if spare, unmounted"
need "  none: no workload mounts the volume, and no other answer differs" "what-if spare, unmounted"
need "contents existing, fixed on a" "what-if spare, unmounted"
say "3.5 unfixed: nothing would change, fixed on no node; mounted by sp: sp alone; unmounted: nothing would change, no workload mounts it"
say "PASS 3.5 a volume fixed on no node and a volume no workload mounts: the answer says, in words, that nothing would change and why, and every workload is unchanged"

step "3.6 A volume, a tenant, a form or a token the what-if does not answer"
printf '{"changes":[{"op":"put","kind":"tenant","name":"wj","fields":{"description":"made by scripts/what-if.sh"}}]}' >"$WORK/wj.json"
nx 0 apply -f "$WORK/wj.json" --tenant root
nx 2 what-if volume nosuch missing --tenant wi
need "no volume nosuch in root/wi. The pinned volumes in root/wi: db, spare" "a volume that does not exist"
nx 2 what-if volume db missing --tenant wj
need "no volume db in root/wj. The pinned volumes in root/wj: none" "another tenant's volume"
for s in root/wi pg spare sp/0 "node a"; do lacks "$s" "another tenant's volume"; done
nx 2 what-if volume db missing --tenant nosuch
need "no tenant root/nosuch" "an unknown tenant"
nx 2 what-if volume db gone --tenant wi
need 'no form "gone" for a volume' "an unknown form"
need "what-if volume NAME missing --tenant T" "an unknown form"
nx 1 what-if volume db missing
need "a what-if about a volume names its tenant" "no tenant"
bounded "$BOUND" env NEXTGEN_TOKEN="$TOKEN_wi" "$BIN" what-if volume db missing --tenant wi --dir "$D"
# Since two-tenants R1 a token below the root is answered about its own tenant's volume.
[ "$CODE" = 0 ] || fail "a token below the root: what-if volume in its own tenant exited $CODE, want 0: $OUT"
need "answers about tenants other than" "a token below the root"
say "3.6 refused: an unknown volume (the asked tenant's pinned volumes listed), another tenant's (nothing of root/wi shown), an unknown tenant, an unknown form, no tenant; a token below the root answered about its own tenant's volume"
say "PASS 3.6 a volume that does not exist, another tenant's volume and an unknown tenant or form are each refused, the refusal says what may be asked, and nothing of another tenant is shown; a token below the root is answered about its own tenant's volume"

step "3.7 A held workload that mounts the volume stays held"
pgput ',"env":{"STEP":"3.2"},"hold":"recovering"' >"$WORK/pgh.json"
at "$WORK/pgh.json"
waitv 60 pg instance.state held
nx 0 what-if volume db missing --tenant wi
say "$OUT" | sed -n '1,/^outcomes/p' | sed 's/^/    /' | cut -c1-260
l=$(line "  stays     pg/0 of root/wi/pg: held on node a, ")
[ -n "$l" ] || fail "what-if volume does not say pg stays held: $OUT"
case $l in *"(unchanged): it waits for the hold on pg to be lifted: it is held (recovering since"*) ;; *) fail "what-if volume gives pg no why, or the wrong one: $l" ;; esac
need "diagnoses (controller:diagnoses):
  none would open or end" "what-if volume, pg held"
need "nothing would change: no workload that mounts volume wi/db (pg) has an execution placed on node a now" "what-if volume, pg held"
need "contents existing, fixed on a" "what-if volume, pg held"
pgput ',"env":{"STEP":"3.2"},"hold":"none"' >"$WORK/pgl.json"
at "$WORK/pgl.json"
waitv 60 pg ready ready
say "3.7 pg held: it stays held, no diagnosis opens, and the answer says nothing would change because no execution of pg is placed on a; lifted, pg runs"
say "PASS 3.7 a held workload that mounts the volume stays held, and the answer says why nothing would change"

step "3.8 A name or tenant with a control character is printed escaped, never raw"
ESC=$(printf '\033')
RLO=$(printf '\342\200\256') # U+202E, which turns the text after it right to left
nx 2 what-if volume "d${ESC}[31mb" missing --tenant wi
need 'no volume "d\x1b[31mb" in root/wi. The pinned volumes in root/wi: db, spare' "a volume name with an escape character"
case $OUT in *"$ESC"*) fail "the refusal holds a raw escape character: $(say "$OUT" | od -c | head -3)" ;; esac
nx 2 what-if volume "d${RLO}b" missing --tenant wi
need 'no volume "d\u202eb" in root/wi' "a volume name with a direction character"
case $OUT in *"$RLO"*) fail "the refusal holds a raw direction character" ;; esac
nx 2 what-if volume db missing --tenant "w${ESC}i"
need 'no tenant "root/w\x1bi"' "a tenant with an escape character"
case $OUT in *"$ESC"*) fail "the refusal holds a raw escape character: $(say "$OUT" | od -c | head -3)" ;; esac
nx 2 what-if volume nosuch missing --tenant wi
need "no volume nosuch in root/wi." "a plain name, printed as it is"
say "3.8 an escape character in a volume name and in a tenant, and a direction character, are printed as \\x1b and \\u202e inside quotes; a plain name as it is"
say "PASS 3.8 a volume name or tenant with a control or direction character is refused with the name quoted and the character escaped, and no such character reaches the terminal"

step "3.9 The volume's node has no session: the answer says so at its top"
kill -9 "$APID" 2>/dev/null
wait "$APID" 2>/dev/null
APID=""
end=$((SECONDS + 30))
until nx any node a --field session && [ "$CODE" = 0 ] && [ -z "$OUT" ]; do
	[ "$SECONDS" -ge "$end" ] && fail "node a still has a session 30 s after its fake node was stopped: $OUT"
	sleep 0.1
done
[ "$(vf pg instance.state)" = placed ] || fail "pg is $(vf pg instance.state) with node a stopped, want placed"
nx 0 what-if volume db missing --tenant wi
say "$OUT" | sed -n '1,/^diagnoses/p' | sed 's/^/    /' | cut -c1-260
l=$(say "$OUT" | sed -n 3p)
[ "$l" = "node a has no session now: it reports nothing while it is away, so none of this happens until it joins again. The answer is what the controllers would decide once it is back and reports volume wi/db missing; what they decide while it stays away is asked as \`what-if node a silent\`" ] ||
	fail "the answer's third line does not say that node a has no session: $l"
need "  backoff   pg/0 of root/wi/pg: " "what-if volume, node a stopped"
need "  opens  R0112 for root/wi/pg (node a, volume db): " "what-if volume, node a stopped"
need "The API refuses it while node a has a session and reports the volume present (made or attached); node a has no session now, so the API would accept it now" "what-if volume, node a stopped"
lacks "node a last reported it" "what-if volume, node a stopped"
say "3.9 node a stopped, pg still placed: the answer's third line says node a has no session and none of it happens until it joins again; the command's line says the API would accept it now"
say "PASS 3.9 when the volume's node has no session, the answer says so at its top, before what it predicts for when the node is back"

step "3.10 After volume replace --empty and before node a reports the volume made, nothing would change"
# Node a is still stopped, so the API accepts the replace; pg stays placed on a, and the node
# is told db's contents are new, so nothing is laid over pg. A failure laid over it anyway
# (the told gate taken off) shows here as a backoff.
MARK="kept by scripts/what-if.sh step 3.10"
say "$MARK" >"$DBF"
I310=$(last)
nx 0 volume replace db --empty --tenant wi
G310=$(vf pg instance.generation)
[ "$(vf pg instance.state)" = placed ] || fail "pg is $(vf pg instance.state) after the replace, want placed"
nx 0 what-if volume db missing --tenant wi
say "$OUT" | sed -n '1,/^limits:/p' | sed 's/^/    /' | cut -c1-260
need "nothing would change: node a is told that volume wi/db's contents are new (not yet reported made there, or \`volume replace --empty\` came after), and a node told so never reports the volume missing: it mounts the volume as it is when it still holds it, and makes it, empty, when it cannot find it. So the hypothesis does not hold now" "what-if volume, told new"
l=$(line "  stays     pg/0 of root/wi/pg: placed on node a, generation $G310, ")
[ -n "$l" ] || fail "what-if volume does not say pg stays placed at generation $G310: $OUT"
lacks "  backoff   pg/0" "what-if volume, told new"
lacks "R0112" "what-if volume, told new"
need "diagnoses (controller:diagnoses):
  none would open or end" "what-if volume, told new"
need "contents new, fixed on a" "what-if volume, told new"
lacks "not a suggestion:" "what-if volume, told new"
need "the hypothesis does not hold now: the node it is fixed on is told its contents are new" "what-if volume, told new, its limits"
fakenode a
session 20 a
waitv 60 pg ready ready
end=$((SECONDS + 30))
until nx 0 decisions --from "$I310" --kind volume_node --tenant wi && has "its data now exists there"; do
	[ "$SECONDS" -ge "$end" ] && fail "db's contents are not recorded as existing 30 s after pg read ready: $OUT"
	sleep 0.2
done
[ "$(cat "$DBF")" = "$MARK" ] || fail "node a did not keep db's file as it was: $(cat "$DBF")"
say "3.10 replaced with node a stopped; pg placed at generation $G310: nothing would change, node a told the contents are new; back, node a kept db's file as it was and pg reads ready"
say "PASS 3.10 after volume replace --empty, while pg is placed and before node a reports the volume made, the answer says nothing would change because node a is told the contents are new, and names no backoff and no diagnosis"

step "3.11 A workload that has failed twice in a row: its when line, against the real thing"
printf '{"changes":[{"op":"put","kind":"volume","name":"cv","fields":{"class":"pinned","size":"64Mi"}},{"op":"put","kind":"workload","name":"cr","fields":{"image":"%s","mounts":[{"volume":"cv","path":"/data"}]}}]}' "$IMG" >"$WORK/cr.json"
at "$WORK/cr.json"
waitv 60 cr ready ready
[ "$(vf cr instance.node)" = a ] || fail "cr is on node $(vf cr instance.node), want a"
for n in 1 2; do
	g=$(vf cr instance.generation)
	"$BIN" fake exit --dir "$WORK/a" --workload cr --code 1 || fail "fake exit"
	waitv 60 cr instance.generation $((g + 1))
	waitv 60 cr ready ready
done
FC=$(vf cr instance.failures)
GC=$(vf cr instance.generation)
[ "$FC" = 2 ] || fail "cr has failures $FC after two exits, want 2"
[ "$(vf cr instance.state)" = placed ] || fail "cr is $(vf cr instance.state), want placed"
nx 0 what-if volume cv missing --tenant wi
say "$OUT" | sed -n '/^instances/,/^outcomes/p' | sed 's/^/    /' | cut -c1-300
l=$(line "  backoff   cr/0 of root/wi/cr: ")
case $l in *": backoff on node a, generation $GC, failures 3 (was 2), backoff "*" ms, last end volume wi/cv missing: "*) ;; *) fail "cr's verdict is not an end of generation $GC with failures 3: $l" ;; esac
w=$(say "$OUT" | grep -F -A2 -- "  backoff   cr/0 of root/wi/cr: " | sed -n 's/^ *when: //p')
case $w in "these figures may be one generation behind. Its failures in a row are 2 now, and a running execution does not end when its volume goes: the figures are for an end of generation $GC, the one it runs now, but the volume's end comes at a later start. If generation $GC fails first, as in a crash loop, the end is at generation $((GC + 1)) with failures 4 and backoff "*" ms; after a revision, which resets the failures in a row, it is with failures 1 and backoff "*" ms") ;;
*) fail "cr's when line does not say the figures may be one generation behind, with the figures after a failure first: $w" ;; esac
BOC=$(say "$w" | sed -n 's/.* with failures 4 and backoff \([0-9]*\) ms;.*/\1/p')
[ -n "$BOC" ] || fail "cr's when line names no backoff after a failure first: $w"
need "  opens  R0112 for root/wi/cr (node a, volume cv): " "what-if volume cv"
# Now for real, as in a crash loop: cv's file goes, then generation GC fails first.
nx 0 get volume cv --tenant wi --field id
CVF=$WORK/a/volumes/$OUT
[ -e "$CVF" ] || fail "node a holds no file for cv: $CVF"
I311=$(last)
rm -f "$CVF"
"$BIN" fake exit --dir "$WORK/a" --workload cr --code 1 || fail "fake exit"
end=$((SECONDS + 60))
until nx 0 decisions --from "$I311" --controller controller:diagnoses && has "R0112"; do
	[ "$SECONDS" -ge "$end" ] && fail "no R0112 about cr within 60 s after cv's file was removed: $OUT"
	sleep 0.2
done
nx 0 decisions --from "$I311" --controller controller:instances
say "$OUT" | sed 's/^/    /' | cut -c1-260
need "cr/0: execution $GC ended (exit 1 after " "the decisions, generation $GC failing first"
need "cr/0: execution $((GC + 1)) ended (a pinned volume is missing: " "the decisions, the volume's end"
need "[update instance cr/0 backoff generation $((GC + 1)) node a failures 4 backoff_ms $BOC]" "the decisions, against cr's when line"
say "3.11 cr at generation $GC with failures 2: the line names generation $GC, failures 3; its when line names generation $((GC + 1)), failures 4, backoff $BOC ms after a failure first; for real, generation $GC exited 1 and generation $((GC + 1)) ended on the missing volume with failures 4, backoff $BOC ms"
say "PASS 3.11 for a workload that has failed twice in a row, the answer says at the instance's line that its figures may be one generation behind, and the figures it gives after a failure first are the ones controller:instances then decides"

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
say "what-if.sh: 23 of 23 passed"
