#!/usr/bin/env bash
# release-13.d/removed.sh: group D of release 13 (plans/release-13.md, slice D, decisions 17 and
# 18): a removed call is diagnosed, R0119, from the store alone. Each PASS line carries the
# plan's words. It runs alone, and from scripts/release-13.sh:
#
#   bash scripts/release-13.d/removed.sh          # group D
#   NEXTGEN=/path/to/nextgen bash scripts/release-13.d/removed.sh   # a prebuilt binary; no vet, no build
#
# One server and one fake node on this computer, at time scale 10 (settle 1 s, restart backoff
# from 0.5 s). Tenant d-app holds five pairs, each app calling its db with env OK=1, and each app
# exits on start while OK is not set (the fake node's needenv:OK), so a changeset that drops OK
# makes the next start fail with R0102:
#
#   D.1  d1-app: one changeset removes the call and drops OK: R0119 in place of R0102.
#   D.2  d2-app: the call removed and the app left ready, nothing opens; then OK dropped: R0119
#        names the first changeset.
#   D.3  d1-app: the call declared again: R0119 ends lifted, then R0102 opens.
#   D.4  d3-app: as D.1, then OK set again with the call still removed: R0119 ends ready; then
#        the process exits after ready (R0104) and a changeset drops OK (R0102), and R0119 does
#        not open for the removal the app has been ready since.
#   D.5  d4-app: the call removed, a changeset converges (a new generation ready for its
#        ready_within and the settle time), then OK dropped: R0102. d5-app: the call removed,
#        d5-db deleted, then OK dropped: R0102. d2-app: d2-db deleted while R0119 is open on it:
#        R0119 ends lifted, then R0102.
#
# It needs bash 3.2 and no jq or curl, works in a fresh temporary directory kept on failure and
# removed on a pass, never touches a machine, and runs the server with the test hooks: a read a
# controller does not declare fails the run. No token is ever on a command line. On any failure
# it prints the step and exits 1.
#
# What it relies on from nextgen:
#   - apply's lines "committed at index I" and "changeset C, N outcome(s)";
#   - `view workload NAME --tenant T --field diagnosis.code|diagnosis.line|outcome.state`;
#   - `get diagnosis W/0 --tenant T --field id`, `get --id ID --field end_reason`;
#   - `problems --tenant T`: one line for each open diagnosis, exit 5;
#   - `explain workload NAME --tenant T`: "    diagnosis: LINE (open, at I)";
#   - `decisions --from I --tenant T --workload NAME --controller controller:diagnoses`, one line
#     each with the decision's reason: "W: opens error[CODE] ...", "W: ready; R0119 ends";
#   - `status --field undeclared_reads`;
#   - `fake exit --dir DIR --workload NAME --code N`.
set -u

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ALL="D"
WANT=${*:-$ALL}
for g in $WANT; do
	case " $ALL " in *" $g "*) ;; *)
		echo "usage: bash scripts/release-13.d/removed.sh [$ALL]...: no group $g" >&2
		exit 2
		;;
	esac
done
say() { printf '%s\n' "$*"; }

TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/release-13-removed.XXXXXX")
BIN=${NEXTGEN:-$WORK/nextgen}
NODE=fake-a SCALE=10 T=d-app
D=$WORK/main A=$WORK/fake TOK=$WORK/tokens
STEP="" PID="" NPID="" PASSED=0 OUT="" CODE=0 CS="" IX=""
step() { STEP=$1; say ""; say "== $1"; }
# fail works inside $(...) too: it stops the whole script, not only the subshell.
fail() {
	say "FAIL in step \"$STEP\": $*" >&2
	[ -s "${NEXTGEN_READ_CHECK:-}" ] && say "a read the check reports: $(cat "$NEXTGEN_READ_CHECK")" >&2
	say "work directory kept: $WORK" >&2
	kill -TERM $$ 2>/dev/null
	exit 1
}
trap 'exit 1' TERM
export NEXTGEN_READ_CHECK=$WORK/read-check
cleanup() {
	local p
	for p in $NPID $PID; do kill -9 "$p" 2>/dev/null; done
	wait 2>/dev/null
	[ "$PASSED" = 1 ] && rm -rf "$WORK"
}
trap cleanup EXIT
# nx WANT ARGS...: nextgen ARGS --dir D as the owner; output in OUT, exit code in CODE.
nx() {
	local want=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
	[ "$want" = any ] || [ "$CODE" = "$want" ] || fail "nextgen $* exited $CODE, want $want: $OUT"
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
need() { has "$1" || fail "${2:-output} lacks \"$1\": $OUT"; }
# vf NAME FIELD: one field of a workload's view.
vf() { nx 0 view workload "$1" --tenant "$T" --field "$2"; say "$OUT"; }
# waitv SECS NAME FIELD WANT: until the workload view's field reads WANT.
waitv() {
	local end=$((SECONDS + $1)) got
	while :; do
		got=$(vf "$2" "$3")
		[ "$got" = "$4" ] && return 0
		[ "$SECONDS" -ge "$end" ] && fail "$2: $3 is \"$got\" after $1 s, want \"$4\""
		sleep 0.2
	done
}
# decs FROM NAME: controller:diagnoses' decisions on workload NAME from index FROM, in OUT.
decs() { nx 0 decisions --from "$1" --tenant "$T" --workload "$2" --controller controller:diagnoses; }
# waitdec SECS FROM NAME TEXT: until one of those decisions holds TEXT.
waitdec() {
	local end=$((SECONDS + $1))
	while :; do
		decs "$2" "$3"
		has "$4" && return 0
		[ "$SECONDS" -ge "$end" ] && fail "no decision on $3 from $2 holds \"$4\" after $1 s: $OUT"
		sleep 0.2
	done
}
# app NAME CALLS ENV: one app's change, calling CALLS (a name or none) with env ENV (JSON or none).
BB=docker.io/library/busybox:1.37
app() {
	local x=""
	[ "$2" = none ] || x="$x,\"calls\":[\"$2\"]"
	[ "$3" = none ] || x="$x,\"env\":$3"
	printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"%s","command":["sleep","3600"],"ready_within":"1s","ports":[{"port":8080}]%s}}' "$1" "$BB" "$x"
}
del() { printf '{"op":"delete","kind":"workload","name":"%s"}' "$1"; }
OK='{"OK":"1"}'
# change NAME CHANGES: applies {"changes":[CHANGES]} to tenant d-app; its changeset in CS, its
# index in IX.
change() {
	printf '{"changes":[%s]}\n' "$2" >"$WORK/$1.json"
	nx 0 apply -f "$WORK/$1.json" --tenant "$T"
	IX=$(say "$OUT" | sed -n 's/^committed at index \([^ ]*\)$/\1/p')
	CS=$(say "$OUT" | sed -n 's/^changeset \([^,]*\),.*/\1/p')
	[ -n "$IX" ] && [ -n "$CS" ] || fail "apply printed no index or changeset: $OUT"
}
# stays SECS NAME CODE: the workload's diagnosis reads CODE throughout SECS seconds.
stays() {
	local end=$((SECONDS + $1)) got
	while [ "$SECONDS" -lt "$end" ]; do
		got=$(vf "$2" diagnosis.code)
		[ "$got" = "$3" ] || fail "$2: diagnosis.code turned \"$got\" while it should stay \"$3\""
		sleep 0.3
	done
}

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go vet ./cmd/... ./internal/... && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || fail "go vet or go build"
	go version
fi
say "running on $(uname -s) $(uname -m), groups: $WANT"

SCRIPT="d1-app=needenv:OK,d2-app=needenv:OK,d3-app=needenv:OK,d4-app=needenv:OK,d5-app=needenv:OK"

STEP=setup
TOKEN_owner=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_node=$("$BIN" token add --file "$TOK" --node "$NODE" | tail -1)
[ -n "$TOKEN_owner" ] && [ -n "$TOKEN_node" ] || fail "token add printed no token"
mkdir -p "$D" "$A"
NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$D" --tokens "$TOK" --secret-key "$D.secrets.key" --time-scale "$SCALE" >>"$D.out" 2>>"$D.err" &
PID=$!
i=0
until [ -f "$D/nextgen.addr" ]; do
	kill -0 "$PID" 2>/dev/null || fail "server exited while starting: $(tail -3 "$D.err")"
	i=$((i + 1))
	[ $i -gt 300 ] && fail "server not ready: $(tail -3 "$D.err")"
	sleep 0.1
done
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$NODE" --dir "$A" \
	--script "$SCRIPT" --time-scale "$SCALE" >>"$A.out" 2>&1 &
NPID=$!
say "server and fake node $NODE up; fake script $SCRIPT"

# ==== group D: a removed call is diagnosed (begin) ====
step "D setup: tenant d-app, five apps each calling its db, all converged"
printf '{"changes":[{"op":"put","kind":"tenant","name":"%s","fields":{"description":"made by scripts/release-13.d/removed.sh"}}]}\n' "$T" >"$WORK/tenant.json"
nx 0 apply -f "$WORK/tenant.json" --tenant root
ALLW=""
for n in 1 2 3 4 5; do ALLW="$ALLW${ALLW:+,}$(app d$n-db none none),$(app d$n-app d$n-db "$OK")"; done
change setup "$ALLW"
for n in 1 2 3 4 5; do
	waitv 60 d$n-db outcome.state converged
	waitv 60 d$n-app outcome.state converged
	[ "$(vf d$n-app diagnosis.code)" = "" ] || fail "d$n-app has $(vf d$n-app diagnosis.code) open at the start"
done
say "five pairs converged, nothing open"

step "D.1 one changeset removes d1-app's call to d1-db and drops OK"
B1=$(date -u +%Y-%m-%dT%H:%M:%S)
change d1-remove "$(app d1-app none none)"
E1=$(date -u +%Y-%m-%dT%H:%M:%S)
C1=$CS I1=$IX
say "changeset $C1 at index $I1"
waitv 60 d1-app diagnosis.code R0119
L=$(vf d1-app diagnosis.line)
say "$L"
AT=$(say "$L" | sed -n 's/.*, written by owner at \([^,]*\), removed its declared call to d1-db; no generation of d1-app started since then has been ready$/\1/p')
case $L in "error[R0119] d1-app is failing (R0102: d1-app exits on start: code "*", before it was ever ready), and changeset $C1, written by owner at "*) ;;
*) fail "R0119's line does not name R0102's first line, changeset $C1 and its writer: $L" ;;
esac
say "$AT" | grep -Eq '^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]:[0-9][0-9]:[0-9][0-9](\.[0-9]+)?Z$' || fail "R0119's time \"$AT\" is not a time"
AT19=$(say "$AT" | cut -c1-19)
{ [ "$B1" = "$AT19" ] || [ "$B1" \< "$AT19" ]; } && { [ "$AT19" = "$E1" ] || [ "$AT19" \< "$E1" ]; } ||
	fail "R0119 says the changeset was written at $AT, outside the apply's seconds $B1 to $E1"
decs "$I1" d1-app
need "d1-app: opens error[R0119] d1-app is failing (R0102: " "controller:diagnoses' decisions on d1-app"
has "error[R0102]" && fail "R0102 was opened on d1-app before R0119: $OUT"
nx 0 get diagnosis d1-app/0 --tenant "$T" --field id
R1=$OUT
nx 5 problems --tenant "$T"
say "$OUT"
[ "$(say "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "problems printed $(say "$OUT" | wc -l | tr -d ' ') lines, want 1"
say "$OUT" | grep -Eq "^R0119 workload d1-app, open since [^ ]*: d1-app is failing \(R0102: .*\), and changeset $C1, written by owner at $AT, removed its declared call to d1-db; no generation of d1-app started since then has been ready; help: if d1-app needs d1-db, declare the call again" ||
	fail "problems' line is not R0119's"
nx 0 explain workload d1-app --tenant "$T"
say "$OUT" | grep -F "diagnosis: error[R0119]" | cut -c1-200
need "    diagnosis: $L (open, at " "explain"
say "PASS D.1 a changeset removes app's call to db and app's next start fails: R0119 opens in place of R0102, naming db, the changeset, who wrote it and when, and what is failing; problems exits 5 and explain prints it"

step "D.2 d2-app's call removed and the app left running and ready; then OK dropped"
change d2-remove "$(app d2-app none "$OK")"
C2a=$CS I2=$IX
say "changeset $C2a at index $I2: the call removed, OK kept"
waitv 60 d2-app outcome.state converged
stays 3 d2-app ""
decs "$I2" d2-app
[ -z "$OUT" ] || fail "controller:diagnoses decided on d2-app, which is ready: $OUT"
say "d2-app converged and stayed ready for 3 s with nothing open"
change d2-fail "$(app d2-app none none)"
C2b=$CS
say "changeset $C2b: OK dropped"
waitv 60 d2-app diagnosis.code R0119
L=$(vf d2-app diagnosis.line)
say "$L"
case $L in *"and changeset $C2a, written by owner at "*", removed its declared call to d2-db;"*) ;; *) fail "R0119 on d2-app does not name changeset $C2a: $L" ;; esac
case $L in *"$C2b"*) fail "R0119 on d2-app names changeset $C2b, which removed no call: $L" ;; esac
say "PASS D.2 the call removed and app left running and ready: nothing opens; app then started again and failing: R0119 opens, naming that changeset"

step "D.3 d1-app's call to d1-db declared again, OK still dropped"
change d1-again "$(app d1-app d1-db none)"
I3=$IX
waitv 60 d1-app diagnosis.code R0102
nx 0 get --id "$R1" --field end_reason
[ "$OUT" = lifted ] || fail "d1-app's R0119 ($R1) ended with reason \"$OUT\", want lifted"
decs "$I3" d1-app
say "$OUT" | cut -c1-200
need "d1-app: its call to d1-db, removed by changeset $C1, is declared again; R0119 ends" "controller:diagnoses' decisions on d1-app"
need "d1-app: opens error[R0102] d1-app exits on start: code " "controller:diagnoses' decisions on d1-app"
has "opens error[R0119]" && fail "R0119 opened again on d1-app: $OUT"
say "PASS D.3 the call declared again: R0119 ends lifted, and what the node reports next opens, or does not, by the rules of before"

step "D.4 d3-app: the call removed with OK dropped; then OK set again with the call still removed"
change d3-remove "$(app d3-app none none)"
C3=$CS
waitv 60 d3-app diagnosis.code R0119
nx 0 get diagnosis d3-app/0 --tenant "$T" --field id
R3=$OUT
change d3-mend "$(app d3-app none "$OK")"
I4=$IX
waitv 60 d3-app outcome.state converged
waitv 60 d3-app diagnosis.code ""
nx 0 get --id "$R3" --field end_reason
[ "$OUT" = ready ] || fail "d3-app's R0119 ($R3) ended with reason \"$OUT\", want ready"
decs "$I4" d3-app
need "d3-app: ready; R0119 ends" "controller:diagnoses' decisions on d3-app"
say "R0119 of changeset $C3 ended ready once a generation started since stayed ready for the settle time"
# From the index of that end on, every decision on d3-app.
I5=$(say "$OUT" | tail -1 | awk '{ print $1 }')
"$BIN" fake exit --dir "$A" --workload d3-app --code 1 || fail "fake exit"
waitdec 60 "$I5" d3-app "d3-app: opens error["
say "$OUT" | cut -c1-200
need "d3-app: opens error[R0104]" "the decision on d3-app's exit after ready"
waitv 60 d3-app diagnosis.code ""
change d3-fail "$(app d3-app none none)"
I6=$IX
waitdec 60 "$I6" d3-app "d3-app: opens error["
say "$OUT" | cut -c1-200
need "d3-app: opens error[R0102]" "the decision on d3-app's failing start"
stays 2 d3-app R0102
decs "$I5" d3-app
has "error[R0119]" && fail "R0119 opened on d3-app for changeset $C3, which a ready generation has followed: $OUT"
say "PASS D.4 a later changeset to app converges with the call still removed: R0119 ends ready, and does not open for that removal when app fails again"

step "D.5 d4-app converged since its call was removed; d5-db deleted; d2-db deleted under an open R0119"
change d4-remove "$(app d4-app none "$OK")"
change d4-converge "$(app d4-app none '{"OK":"1","V":"2"}')"
waitv 60 d4-app outcome.state converged
# The generation the converged changeset started must run for its ready_within (1 s) and the
# settle time (1 s) before the next one replaces it: the rule's stand-in for its outcome.
sleep 1.5
change d4-fail "$(app d4-app none '{"V":"2"}')"
I7=$IX
waitdec 60 "$I7" d4-app "d4-app: opens error["
need "d4-app: opens error[R0102]" "the decision on d4-app's failing start"
stays 2 d4-app R0102
decs "$I7" d4-app
has "error[R0119]" && fail "R0119 opened on d4-app, which converged since its call was removed: $OUT"
say "d4-app: R0102, and no R0119"
change d5-remove "$(app d5-app none "$OK")"
waitv 60 d5-app outcome.state converged
change d5-delete "$(del d5-db)"
change d5-fail "$(app d5-app none none)"
I8=$IX
waitdec 60 "$I8" d5-app "d5-app: opens error["
need "d5-app: opens error[R0102]" "the decision on d5-app's failing start"
stays 2 d5-app R0102
decs "$I8" d5-app
has "error[R0119]" && fail "R0119 opened on d5-app, whose removed callee is deleted: $OUT"
say "d5-app: R0102, and no R0119"
nx 0 get diagnosis d2-app/0 --tenant "$T" --field id
R2=$OUT
change d2-delete "$(del d2-db)"
I9=$IX
waitv 90 d2-app diagnosis.code R0102
nx 0 get --id "$R2" --field end_reason
[ "$OUT" = lifted ] || fail "d2-app's R0119 ($R2) ended with reason \"$OUT\", want lifted"
decs "$I9" d2-app
say "$OUT" | cut -c1-200
need "d2-app: workload d2-db (" "controller:diagnoses' decisions on d2-app"
need ", whose call changeset $C2a removed, is gone; R0119 ends" "controller:diagnoses' decisions on d2-app"
say "d2-app: R0119 ended lifted once d2-db was gone, then R0102"
say "PASS D.5 a workload that fails with no call removed since it last converged, and one whose removed callee was deleted: R0102 as before, and no R0119"

step "status: no undeclared read"
nx 0 status --field undeclared_reads
[ "$OUT" = 0 ] || fail "status reads undeclared_reads $OUT"
[ -s "$NEXTGEN_READ_CHECK" ] && fail "the read check reports: $(cat "$NEXTGEN_READ_CHECK")"
say "PASS status reads undeclared_reads 0"
# ==== group D: a removed call is diagnosed (end) ====

PASSED=1
say ""
say "PASS release 13 removed calls: groups $WANT"
