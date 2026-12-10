#!/bin/bash
# Per-tenant write budgets, slice 2 (plans/write-budgets.md): the independent verifier's
# attacks on the write budget. Each case prints HELD, BROKEN, NOT RUN or NOTE and one line of
# what it saw. It starts its own servers on fresh stores, on this machine only, on loopback
# ports it picks, and stops them at the end. No fake node: every case is about admission.
#
#   NEXTGEN=/path/to/nextgen [W=/empty/dir] bash verify/attack/write-budgets-slice2-attacks.sh
#   ONLY="inv- shape-" ...        # only the groups whose names hold one of these words
#   LONG=1 ...                    # also inv-forgive, which waits 20 minutes of running time
#   NEXTGEN_WB_R4=...             # a binary of release 4 that counts usage (commit 8a4ac8f)
#   NEXTGEN_WB_BASE=...           # a binary of release 4 from before usage was counted (d448e69)
#   NEXTGEN_WB_R3=...             # a binary of release 3 (the commit before 4cef4e3)
#   NEXTGEN_WB2_NOTURN=...        # this tree built with the check in the turn removed
#                                 # (admit.go: "err = a.budgetInTurn(v, e, len(enc))" -> "err = nil")
#   NEXTGEN_WB_NEXT=...           # this tree built as the next release
#                                 # (internal/release/release.go: Version one higher)
#
# Without an older binary its cases are not run. It needs bash 3.2, python3 (standard library
# only, run with -I) and perl; no jq or curl. write-budgets-slice2-helper.py sits beside it.
#
# Groups and cases:
#   inv-    the invariant from the log: inv-concurrent inv-big inv-forgive inv-changes
#           inv-check-fails
#   shape-  never refused, and no way round: shape-mixed shape-own shape-child shape-outcome
#           shape-through shape-flips shape-approved shape-approved-mixed shape-twice
#   det-    the levels are a function of the log: det-trusted det-rebuilt det-snapshot det-clock
#   none-   a refusal writes nothing: none-before none-turn none-secret none-refused-id
#           none-committed-id
#   harm-   another tenant: harm-probe harm-ids harm-names harm-scope
#   rel-    the release raise: rel-r4-store rel-r4-back rel-r5-clean rel-r5-killed
#           rel-r5-snapshot rel-r5-midkill rel-r5-oldsnap rel-next rel-next-kill rel-newer-wal
#           rel-r3-store
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
H="python3 -I $HERE/write-budgets-slice2-helper.py"
BIN=${NEXTGEN:?set NEXTGEN to a built nextgen}
case $BIN in /*) ;; *) BIN=$PWD/$BIN ;; esac
abs() { case $1 in "" | /*) say "$1" ;; *) say "$PWD/$1" ;; esac; }
say() { printf '%s\n' "$*"; }
R4=$(abs "${NEXTGEN_WB_R4:-}")
BASE=$(abs "${NEXTGEN_WB_BASE:-}")
R3=$(abs "${NEXTGEN_WB_R3:-}")
NOTURN=$(abs "${NEXTGEN_WB2_NOTURN:-}")
NEXT=$(abs "${NEXTGEN_WB_NEXT:-}")
MADE=""
if [ -z "${W:-}" ]; then
	TMPROOT=${TMPDIR:-/tmp}
	W=$(mktemp -d "${TMPROOT%/}/wb2-attack.XXXXXX")
	MADE=1
fi
mkdir -p "$W" && cd "$W" || exit 2
W=$(pwd -P)
D=""
PID=""
PORT=""
ADDR=""
BG=""
cleanup() {
	[ -n "$BG" ] && kill "$BG" 2>/dev/null && wait "$BG" 2>/dev/null
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null && wait "$PID" 2>/dev/null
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

# try BINARY [ARGS...]: start a server on $D. It sets STARTED to "served" (and leaves it
# running), or to "exit N" with its last error line in LASTERR.
STARTED=""
LASTERR=""
try() {
	local bin=$1 i=0
	shift
	mkdir -p "$D"
	rm -f "$D/nextgen.addr"
	: >"$D.err"
	NEXTGEN_TEST_HOOKS=1 "$bin" server --dir "$D" --listen "127.0.0.1:$PORT" --tokens "$W/tokens" --secret-key "$D.secrets.key" --time-scale 10 "$@" >>"$D.out" 2>"$D.err" &
	PID=$!
	while kill -0 "$PID" 2>/dev/null; do
		if [ -f "$D/nextgen.addr" ]; then
			ADDR=$(cat "$D/nextgen.addr")
			STARTED=served
			return 0
		fi
		i=$((i + 1))
		[ $i -gt 300 ] && { say "a server neither served nor exited within 30 s on $D"; exit 2; }
		sleep 0.1
	done
	wait "$PID"
	STARTED="exit $?"
	PID=""
	LASTERR=$(grep -v '^raft' "$D.err" | tail -1 | cut -c1-260)
}
start() {
	try "$@"
	[ "$STARTED" = served ] || { say "setup: the server did not start on $D: $STARTED $LASTERR"; exit 2; }
}
# fresh NAME: a new store and a server of this build on it.
fresh() {
	[ -n "$PID" ] && kill9
	D=$W/$1
	PORT=$($H port)
	start "$BIN"
}
kill9() {
	[ -n "$PID" ] || return 0
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
stop() {
	[ -n "$PID" ] || return 0
	kill -TERM "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
OUT=""
CODE=0
nt() {
	local tok=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$tok "$BIN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
nx() { nt "$TOK" "$@"; }
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
first() { say "$OUT" | head -1 | cut -c1-"${1:-150}"; }
# ap JSON TENANT: apply one changeset given as text.
ap() {
	say "$1" >"$W/cs.json"
	nx apply -f "$W/cs.json" --tenant "$2"
}
must() { has committed || { say "setup: $1: $OUT"; exit 2; }; }
mk() { # mk NAME PARENT
	ap "{\"changes\": [{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$1\", \"fields\": {\"description\": \"attack\"}}]}" "$2"
	must "tenant $1 in $2"
}
setb() { # setb NAME PARENT RATE: the parent's changeset that sets the child's write_budget
	ap "{\"changes\": [{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$1\", \"fields\": {\"description\": \"attack\", \"write_budget\": $3}}]}" "$2"
}
wl() { say "{\"changes\": [{\"op\": \"put\", \"kind\": \"workload\", \"name\": \"$1\", \"fields\": {\"image\": \"docker.io/library/busybox:1.37\"}}]}"; }
put() { # put NAME TENANT
	ap "$(wl "$1")" "$2"
}
del() { ap "{\"changes\": [{\"op\": \"delete\", \"kind\": \"workload\", \"name\": \"$1\"}]}" "$2"; }
# debt TENANT PREFIX: puts until one is refused; the tenant is then in debt.
debt() {
	local i=0
	while :; do
		put "$2$i" "$1"
		has "error[Q0102]" && return 0
		must "a put in $1"
		i=$((i + 1))
		[ $i -gt 400 ] && { say "setup: $1 is not refused after 400 puts"; exit 2; }
	done
}
# lvl TENANT FIGURE: the tenant's own budget figure now (rate, level, above_in_ms, running).
lvl() {
	nx usage --tenant "$1" --json
	say "$OUT" | $H levels | awk -v f="$2" 'NR == 1 { for (i = 2; i <= NF; i++) { split($i, a, "="); if (a[1] == f) print a[2] } }'
}
field() { nx status --field "$1"; say "$OUT"; }
# check: debug budgets on $D; its last line in CHK, its exit in CHKC, all of it in $W/check.out.
CHK=""
CHKC=0
check() {
	"$BIN" debug budgets --dir "$D" >"$W/check.out" 2>&1
	CHKC=$?
	CHK=$(tail -1 "$W/check.out")
}
ofcheck() { grep -A4 "^tenant $1 (" "$W/check.out" | grep "$2" | sed 's/^ *//' | head -1; }
rows() { $H rows "$D" 2>&1; }
entries() { "$BIN" log read --dir "$D" 2>/dev/null | grep -c '"entry":'; }

TOK=$("$BIN" token add --file "$W/tokens" --person owner --role admin | tail -1)
ANN=$("$BIN" token add --file "$W/tokens" --person ann --role admin | tail -1)
BEN=$("$BIN" token add --file "$W/tokens" --person ben --role admin | tail -1)
CAT=$("$BIN" token add --file "$W/tokens" --person cat --role admin | tail -1)

# ---- 1. the invariant from the log
if wants inv-; then
	fresh inv
	# Twenty puts at once from four actors, at a level that pays for three: the check before
	# the queue passes all of them on the same reading, and only the check in the turn decides.
	mk conc root
	setb conc root 600
	K=0
	BPIDS=""
	for a in "$TOK" "$ANN" "$BEN" "$CAT"; do
		K=$((K + 1))
		$H burst "$ADDR" "$a" root/conc "c${K}n" 5 >>"$W/burst.out" &
		BPIDS="$BPIDS $!"
	done
	# shellcheck disable=SC2086
	wait $BPIDS
	T=$(field admit_budget_refused_in_turn)
	check
	if [ "$CHKC" = 0 ] && [ "$T" -gt 0 ]; then held inv-concurrent "20 puts at once from 4 actors at a level of 6000 bytes: $(tr '\n' ' ' <"$W/burst.out"); $T refused in the turn; debug budgets: $(ofcheck conc 'charged to its level' | cut -c1-60), $(ofcheck conc 'the lowest level')"; else broken inv-concurrent "debug budgets exit $CHKC, $T refused in the turn: $(tr '\n' ' ' <"$W/burst.out") $(grep violation "$W/check.out" | head -2 | tr '\n' ' ')"; fi

	# One entry far larger than the capacity, admitted at a full level: the builder charges it
	# whole. The bound (capacity + rate x span + one entry) holds just after it.
	mk big root
	setb big root 600
	$H bigcs a 60 >"$W/big1.json"
	nx apply -f "$W/big1.json" --tenant big
	must "the large changeset"
	BIGL=$(lvl big level)
	BIGR=$(lvl big running)
	put after big
	BIGMSG=$(first 240)
	check
	if [ "$CHKC" = 0 ] && [ "$BIGL" -lt -6000 ]; then held inv-big "an entry of about 111 KB admitted at a level of 6000 bytes (capacity 6000) takes its whole charge: level $BIGL bytes, below minus the capacity; debug budgets ok ($(ofcheck big 'the largest burst' | cut -c1-200)). The next put: $BIGMSG"; else broken inv-big "level $BIGL after the large entry; debug budgets exit $CHKC: $CHK"; fi

	# Twenty minutes of running time later Level.At says the level is full, whatever the debt:
	# "From -C to C takes twenty minutes; past that the level is full". A refusable entry is
	# charged whole and can leave the level far below -C, so the debt is forgiven at twenty
	# minutes, not at the time the refusal names, and the bound is passed.
	if [ -n "${LONG:-}" ]; then
		while :; do
			NOW=$(lvl big running)
			[ "$NOW" -gt $((BIGR + 1205000)) ] && break
			sleep 20
		done
		L2=$(lvl big level)
		$H bigcs b 60 >"$W/big2.json"
		nx apply -f "$W/big2.json" --tenant big
		R2=$(first 200)
		check
		if has committed; then broken inv-forgive "the debt of $BIGL bytes at 600 bytes a minute (the refusal said: $(say "$BIGMSG" | sed 's/.*; retry/retry/')) was gone after 20 minutes of running time: level $L2 bytes, and a second entry of about 111 KB was admitted ($R2). Two such entries in 20 minutes against a bound of 6000 + 12000 + one entry. debug budgets exit $CHKC: $(grep '^violation' "$W/check.out" | head -1)"; else held inv-forgive "after 20 minutes of running time the level is $L2 bytes and the second large entry is refused: $R2"; fi
	else
		notrun inv-forgive "needs 20 minutes of running time (LONG=1): after an entry larger than the capacity leaves the level below minus the capacity, is the level full again at 20 minutes?"
	fi

	# A budget given to a tenant with history, then lowered, raised, removed and given again
	# while in debt.
	mk chg root
	for n in p0 p1 p2 p3; do
		put $n chg
		must "a put in chg"
	done
	setb chg root 600
	L0=$(lvl chg level)
	debt chg q
	L1=$(lvl chg level)
	setb chg root 100
	S1=$(first 30)
	L2=$(lvl chg level)
	setb chg root 6000
	S2=$(first 30)
	L3=$(lvl chg level)
	put r1 chg
	P3=$(first 60)
	setb chg root 0
	S3=$(first 30)
	put r2 chg
	P4=$(first 30)
	setb chg root 600
	L5=$(lvl chg level)
	check
	if [ "$CHKC" = 0 ] && [ "$L0" = 6000 ] && [ "$L2" -ge -1000 ] && [ "$L2" -le 0 ] && [ "$L5" = 6000 ]; then held inv-changes "a first budget on a tenant with history starts full ($L0); in debt at $L1 bytes, lowered to 100 a minute ($S1) the level is held at minus the new capacity ($L2); raised to 6000 a minute ($S2) the level stays ($L3) and a put is still answered \"$P3\"; set to 0 ($S3) the next put is \"$P4\"; given again it starts full ($L5), so a parent that removes and gives a budget forgives the debt; debug budgets ok"; else broken inv-changes "levels $L0 $L1 $L2 $L3 $L5; puts \"$P3\" \"$P4\"; debug budgets exit $CHKC: $CHK"; fi
	kill9

	# debug budgets must be able to fail: a store written by a build without the check in the
	# turn.
	if [ -n "$NOTURN" ]; then
		D=$W/noturn
		PORT=$($H port)
		start "$NOTURN"
		mk conc root
		setb conc root 600
		: >"$W/burst2.out"
		K=0
		BPIDS=""
		for a in "$TOK" "$ANN" "$BEN" "$CAT"; do
			K=$((K + 1))
			$H burst "$ADDR" "$a" root/conc "c${K}n" 5 >>"$W/burst2.out" &
			BPIDS="$BPIDS $!"
		done
		# shellcheck disable=SC2086
		wait $BPIDS
		kill9
		check
		if [ "$CHKC" != 0 ] && grep -q 'a refusable entry was committed' "$W/check.out"; then held inv-check-fails "on a store written by a build with the check in the turn removed ($(tr '\n' ' ' <"$W/burst2.out")), debug budgets exits $CHKC: $(grep '^violation' "$W/check.out" | head -1)"; else broken inv-check-fails "debug budgets exit $CHKC on the store of a build with no check in the turn: $CHK; $(tr '\n' ' ' <"$W/burst2.out")"; fi
	else
		notrun inv-check-fails "set NEXTGEN_WB2_NOTURN to this tree built with the check in the turn removed"
	fi
fi

# ---- 2. never refused, and no way round
if wants shape-; then
	fresh shape
	mk loop root
	mk sub root/loop
	for n in d0 d1 d2 d3; do
		put $n loop
		must "a put in loop"
	done
	del d3 loop
	must "a delete in loop"
	del d3 loop
	TW=$(first 70)
	setb loop root 600
	ap '{"changes": [{"op": "delete", "kind": "workload", "name": "d2"}]}' loop
	must "a delete in loop"
	say '{"changes": [{"op": "delete", "kind": "workload", "name": "d1"}]}' >"$W/deld1.json"
	nx approve -f "$W/deld1.json" --tenant loop
	APPR=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
	say '{"changes": [{"op": "delete", "kind": "workload", "name": "d0"}, {"op": "put", "kind": "workload", "name": "zy", "fields": {"image": "docker.io/library/busybox:1.37"}}]}' >"$W/mixd.json"
	nx approve -f "$W/mixd.json" --tenant loop
	APPM=$(say "$OUT" | sed -n 's/^approval \([0-9a-f-]*\).*/\1/p' | head -1)
	debt loop l
	I0=$(field last)

	ap '{"changes": [{"op": "delete", "kind": "workload", "name": "d0"}, {"op": "put", "kind": "workload", "name": "zz", "fields": {"image": "docker.io/library/busybox:1.37"}}]}' loop
	A1=$OUT
	ap '{"changes": [{"op": "put", "kind": "tenant", "name": "sub", "fields": {"description": "other", "write_budget": 2000}}]}' loop
	A2=$OUT
	if say "$A1" | grep -q 'Q0102' && say "$A2" | grep -q 'Q0102.*this changeset would be charged'; then held shape-mixed "in debt, a delete with one put is refused ($(say "$A1" | sed 's/.*bytes a minute; //' | cut -c1-24)), and a child's budget with another field is refused in its turn ($(say "$A2" | sed 's/.*bytes a minute; //' | cut -c1-45))"; else broken shape-mixed "a delete with a put: $(say "$A1" | head -1 | cut -c1-90); a child's budget with a description: $(say "$A2" | head -1 | cut -c1-90)"; fi

	# A tenant's own budget: its object lives in its parent, so a changeset in the tenant that
	# names itself makes a child of that name, an insert, which is refusable.
	ap '{"changes": [{"op": "put", "kind": "tenant", "name": "loop", "fields": {"description": "self", "write_budget": 1000000}}]}' loop
	A3=$OUT
	L=$(lvl loop rate)
	LOU=$("$BIN" token add --file "$W/tokens" --person lou --role admin --tenant loop | tail -1)
	K=0
	until nt "$LOU" apply -f "$W/cs.json" --tenant root && false || has A0101; do
		K=$((K + 1))
		[ $K -gt 50 ] && break
		sleep 0.2
	done
	A4=$(first 110)
	if say "$A3" | grep -q 'Q0102' && [ "$L" = 600 ]; then held shape-own "a changeset in the tenant that puts a tenant of its own name with a budget is an insert of a child, refused in debt ($(say "$A3" | sed 's/.*bytes a minute; //' | cut -c1-45)); its rate is still $L. A token below the root writes nothing in this build, so no tenant's own token can try the parent's changeset: $A4"; else broken shape-own "rate $L after: $(say "$A3" | head -1 | cut -c1-120)"; fi

	ap '{"changes": [{"op": "put", "kind": "tenant", "name": "kid2", "fields": {"description": "attack", "write_budget": 1000000000}}]}' loop
	A5=$OUT
	ap '{"changes": [{"op": "put", "kind": "outcome", "name": "x", "fields": {}}]}' root
	A6=$(first 90)
	if say "$A5" | grep -q 'Q0102'; then held shape-child "in debt, the insert of a child with a budget of 1 GB a minute is refused in its turn"; else broken shape-child "$(say "$A5" | head -1 | cut -c1-120)"; fi
	case $A6 in *P0206*) held shape-outcome "a person cannot write a row of the outcome kind, which the never-refused list passes: $A6" ;; *) broken shape-outcome "a put of an outcome: $A6" ;; esac

	# Through a child made before the debt: what gets through today.
	N=0
	for i in 0 1 2 3 4 5 6 7 8 9; do
		put "t$i" loop/sub
		has committed && N=$((N + 1))
	done
	setb sub loop 1000000000
	S=$(first 30)
	note shape-through "known limit, for slice 3: with root/loop in debt, $N of 10 puts in its child root/loop/sub (made before the debt, no budget of its own) are admitted, each charged to the child and to no budget; the parent in debt may also give that child any budget ($S). Only making a new child is refused while in debt"

	# A parent in debt changes a child's budget again and again: never refused, by design.
	L0=$(field log_live_bytes)
	T0=$(ms)
	N=0
	$H flips sub 200 2000 >"$W/flips"
	while read -r line; do
		say "$line" >"$W/cs.json"
		nx apply -f "$W/cs.json" --tenant loop
		has committed && N=$((N + 1))
	done <"$W/flips"
	T1=$(ms)
	L1=$(field log_live_bytes)
	LV=$(lvl loop level)
	kill9
	check
	NEVER=$(ofcheck loop 'charged to its level' | sed -n 's/.*; \([0-9]* never refused, [0-9]* bytes\)$/\1/p')
	if [ "$N" -ge 150 ]; then broken shape-flips "a way round the bound, by design: root/loop, at 600 bytes a minute and at level $LV, had $N of 200 changes of its child's budget admitted in $((T1 - T0)) ms; the live log grew by $((L1 - L0)) bytes; charged to its level: $NEVER. Nothing bounds a tenant's never-refused entries but the fair queue. In this build only a root administrator can send them"; else held shape-flips "$N of 200 changes of a child's budget admitted in debt"; fi
	start "$BIN" --db-check off

	# An approved changeset is judged by its shape: a mixed one is refused in debt.
	LM=$(lvl loop level)
	I8=$(field last)
	nx apply --approval "$APPM" --tenant loop
	A9=$(first 110)
	I9=$(field last)
	case "$LM $A9" in
	-*Q0102*) if [ "$I8" = "$I9" ]; then held shape-approved-mixed "an approval of a delete with a put, applied at a level of $LM bytes, is refused and writes nothing: $A9"; else broken shape-approved-mixed "the refused approval wrote: the last index went from $I8 to $I9"; fi ;;
	-*) broken shape-approved-mixed "an approval of a delete with a put is admitted at a level of $LM bytes: $A9" ;;
	*) note shape-approved-mixed "the tenant was not in debt (level $LM): $A9" ;;
	esac
	# The approved delete, applied in debt.
	nx apply --approval "$APPR" --tenant loop
	A7=$(first 150)
	del d0 loop
	A8=$(first 40)
	case $A7 in *Q0102*) broken shape-approved "a delete is refused when it is an approved one: apply --approval of a changeset that deletes one workload answers \"$(say "$A7" | cut -c1-75)...refused before its turn\", while the same delete sent plainly is \"$A8\"" ;; *) held shape-approved "an approved delete applied in debt: $A7" ;; esac
	note shape-twice "a delete of an object already deleted writes nothing ($TW), so deletes are bounded by the puts before them"
	kill9
fi

# ---- 3. the levels are a function of the log
if wants det-; then
	fresh det
	mk det root
	mk kid root/det
	for n in x0 x1 x2; do
		put $n det
		must "a put in det"
	done
	setb det root 600
	debt det y
	del x0 det
	must "a delete in det"
	U0=$(lvl det level)
	kill9
	rows >"$W/rA"
	start "$BIN" --db-check off
	kill9
	rows >"$W/rB"
	check
	if cmp -s "$W/rA" "$W/rB" && [ "$CHKC" = 0 ] && grep -q '^level ' "$W/rA"; then held det-trusted "kill -9 in debt (usage said $U0 bytes), started trusting the database: the level row is the same ($(grep '^level' "$W/rA" | cut -d' ' -f3-)), and debug budgets agrees"; else broken det-trusted "$(diff "$W/rA" "$W/rB" | tr '\n' ' '); debug budgets exit $CHKC"; fi
	rm -f "$D"/state.db*
	start "$BIN"
	kill9
	rows >"$W/rC"
	check
	if cmp -s "$W/rA" "$W/rC" && [ "$CHKC" = 0 ]; then held det-rebuilt "the database deleted and rebuilt from the log's start: the same level row, the same last index, debug budgets ok"; else broken det-rebuilt "$(diff "$W/rA" "$W/rC" | tr '\n' ' '); debug budgets exit $CHKC"; fi
	start "$BIN" --db-check off
	nx snapshot
	SNAP=$(first 40)
	setb det root 900
	del x1 det
	setb kid det 5000
	setb det root 0
	setb det root 800
	del x2 det
	put z1 det
	kill9
	rows >"$W/rD"
	n0=$(wc -l <"$D.out")
	start "$BIN"
	RB=$(tail -n +$((n0 + 1)) "$D.out" | grep '^rebuilt from snapshot' | head -1)
	kill9
	rows >"$W/rE"
	check
	if cmp -s "$W/rD" "$W/rE" && [ "$CHKC" = 0 ] && [ -n "$RB" ]; then held det-snapshot "$SNAP taken in debt, then a change of rate, a delete, a child's budget, the budget removed and given again inside the window; killed and \"$RB\": the level rows are the same ($(grep -c '^level' "$W/rD") rows), debug budgets ok"; else broken det-snapshot "\"$RB\"; $(diff "$W/rD" "$W/rE" | tr '\n' ' '); debug budgets exit $CHKC: $CHK"; fi

	# The running clock across a restart, when the log has been idle.
	start "$BIN" --db-check off
	setb det root 600
	debt det w
	sleep 12
	LA=$(lvl det level)
	RA=$(lvl det running)
	kill9
	start "$BIN" --db-check off
	LB=$(lvl det level)
	RBN=$(lvl det running)
	if [ $((RBN - RA)) -lt -5000 ]; then note det-clock "the running clock starts again at the last entry's running time, not at its last reading: 12 s after the last entry, usage read level $LA bytes at running $RA ms; after kill -9 and a start, level $LB bytes at running $RBN ms. The level moved back by $((LA - LB)) bytes ($((RA - RBN)) ms of refill taken back): no debt forgotten and no burst, but a retry time given before the kill is no longer true, by up to the time since the last log entry"; else held det-clock "across kill -9 the level went from $LA bytes at running $RA ms to $LB at $RBN"; fi
	kill9
fi

# ---- 4. a refusal writes nothing
if wants none-; then
	fresh none
	mk t root
	mk kid root/t
	put d1 t
	must "a put in t"
	setb t root 600
	RID1=$("$BIN" id)
	RID2=$("$BIN" id)
	RID3=$("$BIN" id)
	wl r2 >"$W/r2.json"
	wl r1 >"$W/r1.json"
	say '{"changes": [{"op": "delete", "kind": "workload", "name": "d1"}]}' >"$W/del.json"
	say '{"changes": [{"op": "put", "kind": "tenant", "name": "kid9", "fields": {"description": "new"}}]}' >"$W/kid9.json"
	C2=$($H post "$ADDR" "$TOK" root/t "$W/r2.json" "$RID2")
	$H post "$ADDR" "$TOK" root/t "$W/del.json" "$RID3" >/dev/null
	debt t a
	X1=$($H post "$ADDR" "$TOK" root/t "$W/r1.json" "$RID1")
	# A refused secret command: the store is unchanged; is the secrets provider's file?
	Z0=$(wc -c <"$D/secrets.sealed" 2>/dev/null | tr -d ' ')
	I0=$(field last)
	for n in s1 s2 s3 s4 s5; do nx secret generate $n --tenant t; done
	SMSG=$(first 34)
	Z1=$(wc -c <"$D/secrets.sealed" 2>/dev/null | tr -d ' ')
	I1=$(field last)
	kill9
	rows >"$W/n0"
	start "$BIN" --db-check off
	I0=$(field last)
	F1=$($H flood "$ADDR" "$TOK" root/t "$W/r1.json" 2 4)
	I1=$(field last)
	F2=$($H flood "$ADDR" "$TOK" root/t "$W/kid9.json" 2 4)
	I2=$(field last)
	SB=$(field admit_budget_refused_before)
	ST=$(field admit_budget_refused_in_turn)
	kill9
	rows >"$W/n1"
	start "$BIN" --db-check off
	if [ "$I0" = "$I1" ] && cmp -s "$W/n0" "$W/n1" && [ "$SB" -ge 100 ]; then held none-before "$SB refusals before the queue ($F1): the last index stays $I1, and the level rows, the request rows and the failed entries are the same ($(tr '\n' ' ' <"$W/n1"))"; else broken none-before "$F1: last index $I0 to $I1; $(diff "$W/n0" "$W/n1" | tr '\n' ' ')"; fi
	if [ "$I1" = "$I2" ] && cmp -s "$W/n0" "$W/n1" && [ "$ST" -ge 100 ]; then held none-turn "$ST refusals in the turn, of a child tenant's insert ($F2): the last index stays $I2, the rows are the same"; else broken none-turn "$F2: last index $I1 to $I2, $ST refused in the turn; $(diff "$W/n0" "$W/n1" | tr '\n' ' ')"; fi

	case $SMSG in
	*Q0102*) if [ "${Z1:-0}" -gt "${Z0:-0}" ]; then broken none-secret "five secret generate commands for five new names, each refused in debt ($SMSG...; the last index stays $I0, $I1), grew the secrets provider's file from ${Z0:-0} to $Z1 bytes: a value is sealed before the refusal, and no store entry names it"; else held none-secret "five refused secret generate commands leave the provider's file at $Z1 bytes and the last index at $I1"; fi ;;
	*) note none-secret "secret generate in debt: $SMSG" ;;
	esac

	# A committed request's replay while its tenant is in debt.
	Y2=$($H post "$ADDR" "$TOK" root/t "$W/r2.json" "$RID2")
	Y3=$($H post "$ADDR" "$TOK" root/t "$W/del.json" "$RID3")
	case "$Y2|$Y3" in
	429*"nothing was written"*"|200"*'"replayed":true'*) broken none-committed-id "the replay of a committed request answers by its shape while the tenant is in debt: a committed put's request ID gets \"$(say "$Y2" | cut -c1-28) ... nothing was written; retry after ...\" (it was written: $(say "$C2" | sed -n 's/.*"index":"\([0-9.]*\)".*/index \1/p')), and a committed delete's gets its stored reply ($(say "$Y3" | sed -n 's/.*\("index":"[0-9.]*"\).*\("replayed":true\).*/\1 \2/p')). ADR 0027: the server returns the stored result on a retry" ;;
	200*'"replayed":true'*"|200"*'"replayed":true'*) held none-committed-id "both committed requests replay in debt" ;;
	*) note none-committed-id "put: $(say "$Y2" | cut -c1-120); delete: $(say "$Y3" | cut -c1-120)" ;;
	esac

	# The refused request ID after the refill: admitted once, then replayed.
	setb t root 600000
	sleep 2
	Z1=$($H post "$ADDR" "$TOK" root/t "$W/r1.json" "$RID1")
	Z2=$($H post "$ADDR" "$TOK" root/t "$W/r1.json" "$RID1")
	IX1=$(say "$Z1" | sed -n 's/.*"index":"\([0-9.]*\)".*/\1/p')
	IX2=$(say "$Z2" | sed -n 's/.*"index":"\([0-9.]*\)".*/\1/p')
	case "$X1|$Z1|$Z2" in
	429*"|200"*"|200"*'"replayed":true'*) if [ -n "$IX1" ] && [ "$IX1" = "$IX2" ]; then held none-refused-id "request $RID1 refused in debt (429), sent again after the refill: committed at index $IX1; sent a third time: replayed, index $IX2"; else broken none-refused-id "indexes $IX1 and $IX2: $Z1 | $Z2"; fi ;;
	*) broken none-refused-id "first: $(say "$X1" | cut -c1-60); after the refill: $(say "$Z1" | cut -c1-100); again: $(say "$Z2" | cut -c1-100)" ;;
	esac
	kill9
fi

# ---- 5. another tenant
if wants harm-; then
	fresh harm
	mk t root
	mk quiet root
	mk sibling-with-a-long-name root
	setb sibling-with-a-long-name root 700
	setb t root 600
	LOU=$("$BIN" token add --file "$W/tokens" --person lou --role admin --tenant t | tail -1)
	QUE=$("$BIN" token add --file "$W/tokens" --person que --role admin --tenant quiet | tail -1)
	RIDH=$("$BIN" id)
	wl h0 >"$W/h0.json"
	$H post "$ADDR" "$TOK" root/t "$W/h0.json" "$RIDH" >/dev/null
	debt t a
	MSG=$OUT
	wl never >"$W/never.json"
	say '{"changes": [{"op": "put", "kind": "tenant", "name": "kid9", "fields": {"description": "new"}}]}' >"$W/kid9.json"
	nx apply -f "$W/kid9.json" --tenant t
	MSG2=$OUT
	probe() { # probe NAME: 10 s of quiet's probe; its apply line
		NEXTGEN_TOKEN=$TOK "$BIN" probe --tenant quiet --duration 10s --prefix "$1" --dir "$D" >"$W/probe-$1.out" 2>&1
		grep '^apply: ' "$W/probe-$1.out" | sed 's/^apply: //'
	}
	P0=$(probe base)
	$H flood "$ADDR" "$TOK" root/t "$W/never.json" 12 8 >"$W/f1.out" &
	BG=$!
	P1=$(probe before)
	wait "$BG"
	$H flood "$ADDR" "$TOK" root/t "$W/kid9.json" 12 8 >"$W/f2.out" &
	BG=$!
	P2=$(probe turn)
	wait "$BG"
	# A request ID its actor has used passes the first check: one used ID, sent with other
	# content, reaches the queue each time (P0701 in its turn); a made-up ID does not.
	HL0=$(lvl t level)
	$H flood "$ADDR" "$TOK" root/t "$W/never.json" 12 8 "$RIDH" >"$W/f3.out" &
	BG=$!
	P3=$(probe usedid)
	wait "$BG"
	$H flood "$ADDR" "$TOK" root/t "$W/never.json" 12 8 new >"$W/f4.out" &
	BG=$!
	P4=$(probe newid)
	wait "$BG"
	HL1=$(lvl t level)
	BG=""
	BAD=$(cat "$W"/probe-*.out | grep -c 'refusals [A-Z]')
	ERRS=$(cat "$W"/probe-*.out | grep '^apply: ' | grep -vc 'errors 0$')
	if [ "$BAD" = 0 ] && [ "$ERRS" = 0 ]; then held harm-probe "quiet's applies, alone: $P0; beside 8 connections refused before the queue ($(cat "$W/f1.out")): $P1; beside 8 refused in their turns, the shape that skips the first check ($(cat "$W/f2.out")): $P2. No refusal and no error for quiet"; else broken harm-probe "quiet met $BAD refusal lines and $ERRS error lines: alone $P0; before $P1; turn $P2"; fi
	IDS="a used request ID sent with other content from 8 connections ($(cat "$W/f3.out")) reaches the queue each time; quiet's applies beside it: $P3; made-up IDs ($(cat "$W/f4.out")): $P4; alone: $P0; root/t's level $HL0 then $HL1 bytes"
	if [ "$BAD" = 0 ] && [ "$ERRS" = 0 ] && [ "$HL1" -ge "$HL0" ] && grep -q 'P0701=' "$W/f3.out" && ! grep -q 'ok=\|turn=\|P0701=' "$W/f4.out"; then held harm-ids "$IDS"; else broken harm-ids "$IDS"; fi
	case "$MSG $MSG2" in *sibling* | *quiet*) broken harm-names "a Q0102 names another tenant: $MSG $MSG2" ;; *) held harm-names "the refusals name root/t, its level and its rate and no other tenant: $(say "$MSG" | cut -c1-110)..." ;; esac
	until nt "$LOU" usage --tenant t && [ "$CODE" = 0 ]; do sleep 0.2; done
	OWN=$(say "$OUT" | grep -c 'write budget')
	nt "$LOU" usage --tenant sibling-with-a-long-name
	S1="$CODE $(first 60)"
	nt "$LOU" usage --tenant root
	S2="$CODE $(first 60)"
	nt "$LOU" usage --tenant nosuch
	S3="$CODE $(first 60)"
	until nt "$QUE" usage --tenant quiet && [ "$CODE" = 0 ]; do sleep 0.2; done
	nt "$QUE" usage --tenant t
	S4="$CODE $(first 60)"
	if [ "$OWN" = 1 ] && [ "$S1" = "$S3" ] && [ "$S2" = "$S3" ] && [ "$S4" = "$S3" ]; then held harm-scope "a token on root/t reads its own budget ($OWN line) and gets, for a sibling with a budget, for the root and for a tenant that does not exist, the same answer ($S3); a token on root/quiet gets it for root/t"; else broken harm-scope "own budget lines $OWN; sibling: $S1; root: $S2; missing: $S3; quiet's token on t: $S4"; fi
	kill9
fi

# ---- 6. the release raise
if wants rel-; then
	if [ -n "$R4" ]; then
		# A release 4 store, stopped cleanly, killed, and with its database deleted.
		D=$W/r4
		PORT=$($H port)
		BINSAVE=$BIN
		start "$R4"
		BIN=$R4
		mk one root
		BIN=$BINSAVE
		stop
		E0=$(entries)
		try "$BIN"
		A="$STARTED"
		M=$LASTERR
		E1=$(entries)
		start "$R4"
		BIN=$R4
		mk two root
		BIN=$BINSAVE
		kill9
		try "$BIN"
		B="$STARTED"
		rm -f "$D"/state.db*
		try "$BIN"
		C="$STARTED"
		E2=$(entries)
		case "$A|$B|$C|$M" in
		"exit 1|exit 1|exit 1|"*"(P0521)"*) if [ "$E0" = "$E1" ] && [ "$E2" = $((E1 + 1)) ]; then held rel-r4-store "a release 4 store stopped cleanly, killed, and with its database deleted is refused each time, before serving, its store entries unchanged ($E0, $E1; $E2 after release 4's own next write): $(say "$M" | cut -c1-150)..."; else broken rel-r4-store "refused, but the store's entries went $E0, $E1, $E2"; fi ;;
		*) broken rel-r4-store "clean: $A; killed: $B; database deleted: $C; $M" ;;
		esac
		try "$R4"
		BK="$STARTED"
		OUT=$(NEXTGEN_TOKEN=$TOK "$R4" usage --tenant root --dir "$D" 2>&1 | head -1)
		if [ "$BK" = served ]; then held rel-r4-back "after the three refused starts release 4 opens its store again: $OUT"; else broken rel-r4-back "release 4 on its own store after this build's refused starts: $BK $LASTERR"; fi
		stop

		# This build's store, cleanly stopped: release 4 refuses it and writes no entry.
		D=$W/r5
		PORT=$($H port)
		start "$BIN"
		mk one root
		setb one root 600
		put a one
		stop
		E0=$(entries)
		rows >"$W/r5a"
		try "$R4"
		A="$STARTED $LASTERR"
		E1=$(entries)
		rows >"$W/r5b"
		try "$BIN"
		B=$STARTED
		kill9
		check
		case $A in "exit 1"*"(P0506)"*) if [ "$E0" = "$E1" ] && cmp -s "$W/r5a" "$W/r5b" && [ "$B" = served ] && [ "$CHKC" = 0 ]; then held rel-r5-clean "release 4 refuses this build's cleanly stopped store (P0506); its $E0 store entries and its level rows are unchanged, this build serves it again and debug budgets is ok"; else broken rel-r5-clean "entries $E0 to $E1; this build then: $B; debug budgets exit $CHKC; $(diff "$W/r5a" "$W/r5b" | tr '\n' ' ')"; fi ;; *) broken rel-r5-clean "release 4 on a release 5 store: $A" ;; esac

		# The same store after kill -9: release 4 rebuilds the database with its own applier
		# before it refuses.
		start "$BIN" --db-check off
		put b one
		nx usage --tenant one
		U5=$(say "$OUT" | grep -v 'read at index\|level now')
		kill9
		rows >"$W/r5c"
		try "$R4"
		A="$STARTED"
		rows >"$W/r5d"
		try "$BIN"
		B="$STARTED $LASTERR"
		# What release 4's own start does to the database is release 4's; this case judges what
		# this build serves afterwards: the same level rows and the same usage as before the kill.
		case $B in
		served*)
			nx usage --tenant one
			U6=$(say "$OUT" | grep -v 'read at index\|level now')
			kill9
			rows >"$W/r5e"
			check
			if cmp -s "$W/r5c" "$W/r5e" && [ "$U5" = "$U6" ] && [ "$CHKC" = 0 ]; then held rel-r5-killed "release 4 started once on this build's killed store ($A) and left a database of its own ($(head -1 "$W/r5d" | cut -c1-40)); this build serves the store again with the level rows and the usage of before the kill; debug budgets: $CHK"; else broken rel-r5-killed "release 4 started once on this build's killed store ($A); this build serves it with other figures: $(diff "$W/r5c" "$W/r5e" | tr '\n' ' '); debug budgets exit $CHKC: $CHK"; fi
			;;
		*)
			try "$BIN" --db-check rebuild
			B2="$STARTED"
			kill9
			broken rel-r5-killed "release 4 started once on this build's killed store ($A) and left a database of its own ($(head -1 "$W/r5d" | cut -c1-70)). This build then refuses its own store: $B. With --db-check rebuild: $B2"
			;;
		esac
		kill9
	else
		for c in rel-r4-store rel-r4-back rel-r5-clean rel-r5-killed; do notrun $c "set NEXTGEN_WB_R4 to a binary built from commit 8a4ac8f"; done
	fi

	# The way to two figures that the raise is said to close: an older binary applying this
	# store's entries. With a log snapshot the older binary rebuilds from it, the budget tables
	# included, and applies the entries after it with its own applier.
	OLD=${BASE:-$R4}
	if [ -n "$OLD" ]; then
		D=$W/mixed
		PORT=$($H port)
		start "$BIN"
		mk one root
		setb one root 600
		put a one
		nx snapshot
		SNAP=$(first 40)
		put b one
		put c one
		del a one
		setb one root 700
		nx usage --tenant one
		U0=$(say "$OUT" | grep -A2 'write budget' | sed 's/^ *//' | tr '\n' ';' | cut -c1-200)
		kill9
		rows >"$W/mx0"
		E0=$(entries)
		try "$OLD"
		A="$STARTED $(say "$LASTERR" | sed -n 's/.*(\(P[0-9]*\)).*/\1/p')"
		E1=$(entries)
		try "$BIN"
		B=$STARTED
		U1=""
		if [ "$B" = served ]; then
			nx usage --tenant one
			U1=$(say "$OUT" | grep -A2 'write budget' | sed 's/^ *//' | tr '\n' ';' | cut -c1-200)
			kill9
		fi
		rows >"$W/mx1"
		check
		if [ "$B" = served ] && ! cmp -s "$W/mx0" "$W/mx1"; then broken rel-r5-snapshot "two figures again: this build's store, in debt, with a $SNAP, killed; the older binary started once ($A, entries $E0 to $E1) and rebuilt the database from the snapshot, applying the entries after it without this build's rule. This build then serves the store. Before: $U0 After: $U1 debug budgets exit $CHKC: $(grep '^violation' "$W/check.out" | head -1 | cut -c1-200)"; elif [ "$B" = served ]; then held rel-r5-snapshot "an older binary started once on this build's killed store with a snapshot ($A): the level rows are the same and debug budgets exit $CHKC"; else note rel-r5-snapshot "after the older binary's start ($A) this build: $B $LASTERR"; fi
	else
		notrun rel-r5-snapshot "set NEXTGEN_WB_BASE (commit d448e69) or NEXTGEN_WB_R4"
	fi

	# The stamp. killed NAME: this build's store with a tenant in debt and 40 entries after
	# it, killed; its level rows in $W/NAME.rows.
	killed() {
		local i
		D=$W/$1
		PORT=$($H port)
		start "$BIN"
		mk one root
		setb one root 600
		debt one k
		for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40; do put "r$i" root; done
		[ "${2:-}" = snapshot ] && nx snapshot && del k0 one && setb one root 700
		kill9
		rows >"$W/$1.rows"
	}
	if [ -n "$OLD" ]; then
		# The older binary killed in the middle of its rebuild.
		killed midkill
		BADK=""
		for t in 0.02 0.05 0.1 0.3; do
			NEXTGEN_TEST_HOOKS=1 "$OLD" server --dir "$D" --listen "127.0.0.1:$PORT" --tokens "$W/tokens" --secret-key "$D.secrets.key" --time-scale 10 >>"$D.out" 2>>"$D.err" &
			PID=$!
			sleep $t
			kill9
			try "$BIN" --db-check off
			MK=$STARTED
			kill9
			rows >"$W/midkill.after"
			check
			{ [ "$MK" = served ] && cmp -s "$W/midkill.rows" "$W/midkill.after" && [ "$CHKC" = 0 ]; } || BADK="$BADK after $t s: $MK $LASTERR, debug budgets exit $CHKC;"
		done
		if [ -z "$BADK" ]; then held rel-r5-midkill "the older binary killed 0.02, 0.05, 0.1 and 0.3 s into its start on this build's killed store, each time followed by this build trusting the database (--db-check off): served each time with the level rows of before; debug budgets: $CHK"; else broken rel-r5-midkill "$BADK"; fi

		# The older binary takes a log snapshot of its own while it catches up, when it is
		# started with a shorter snapshot interval than the store was run with. That snapshot
		# has no stamp, and the raft log now begins after it.
		killed oldsnap
		try "$OLD" --snapshot-every 20
		A="$STARTED $(say "$LASTERR" | sed -n 's/.*(\(P[0-9]*\)).*/\1/p')"
		SN=$(find "$D/snap" -name '*.snap' | wc -l | tr -d ' ')
		try "$BIN"
		B="$STARTED $LASTERR"
		case $B in
		served*)
			kill9
			rows >"$W/oldsnap.after"
			check
			if cmp -s "$W/oldsnap.rows" "$W/oldsnap.after" && [ "$CHKC" = 0 ]; then held rel-r5-oldsnap "the older binary started once with --snapshot-every 20 ($A, $SN log snapshots after it): this build serves the store with the level rows of before"; else broken rel-r5-oldsnap "the older binary started once with --snapshot-every 20 ($A): this build serves other level rows: $(diff "$W/oldsnap.rows" "$W/oldsnap.after" | tr '\n' ' ')"; fi
			;;
		*)
			mkdir -p "$W/oldsnap.aside"
			mv "$D"/snap/* "$D"/state.db* "$W/oldsnap.aside/" 2>/dev/null
			try "$BIN"
			B2="$STARTED $LASTERR"
			kill9
			broken rel-r5-oldsnap "this build's killed store, with no log snapshot; the older binary started once with --snapshot-every 20 ($A) took $SN log snapshot of its own database. This build then refuses its own store: $(say "$B" | cut -c1-230). With the snapshot and the database moved aside: $(say "$B2" | cut -c1-120). The log's entries are still in the store's folder (log read prints $(entries) of them)"
			;;
		esac
	else
		for c in rel-r5-midkill rel-r5-oldsnap; do notrun $c "set NEXTGEN_WB_BASE (commit d448e69) or NEXTGEN_WB_R4"; done
	fi

	if [ -n "$NEXT" ] && [ -n "$OLD" ]; then
		# The next release on a release 5 store an older binary rewrote: it must rebuild the
		# database, not trust it. Judged by the level rows, usage and debug budgets; the last
		# index moves by the next release's own entries.
		killed next snapshot
		grep '^level' "$W/next.rows" >"$W/next.l0"
		try "$OLD"
		A="$STARTED $(say "$LASTERR" | sed -n 's/.*(\(P[0-9]*\)).*/\1/p')"
		try "$NEXT"
		B=$STARTED
		RB=$(grep -c 'rebuilding' "$D.err")
		kill9
		rows | grep '^level' >"$W/next.l1"
		"$NEXT" debug budgets --dir "$D" >"$W/check.out" 2>&1
		CHKC=$?
		CHK=$(tail -1 "$W/check.out")
		if [ "$B" = served ] && [ "$RB" = 1 ] && cmp -s "$W/next.l0" "$W/next.l1" && [ "$CHKC" = 0 ]; then held rel-next "this build's killed store with a log snapshot; the older binary once ($A); the next release (this tree with release.Version one higher) rebuilds the database and serves the level rows of before; its debug budgets: $CHK"; else broken rel-next "this build's killed store with a log snapshot; the older binary started once ($A); the next release (this tree with release.Version one higher) then starts: $B, rebuilding $RB times, with level rows: $(diff "$W/next.l0" "$W/next.l1" | grep '^[<>]' | cut -c1-90 | tr '\n' ' '); its debug budgets exit $CHKC: $CHK"; fi

		# The same store, now finalized by the next release and killed: its newest log snapshot
		# is still release 5's. The start must serve.
		try "$NEXT"
		C1="$STARTED $(say "$LASTERR" | cut -c1-250)"
		kill9
		try "$NEXT"
		C2=$STARTED
		kill9
		rows | grep '^level' >"$W/next.l2"
		case "$C1" in
		served*) if cmp -s "$W/next.l0" "$W/next.l2"; then held rel-next-kill "the next release, killed after it brought the store forward, starts again on release 5's log snapshot with the level rows of before"; else broken rel-next-kill "the next release serves other level rows after a kill: $(diff "$W/next.l0" "$W/next.l2" | grep '^[<>]' | cut -c1-90 | tr '\n' ' ')"; fi ;;
		*) broken rel-next-kill "the next release brought the store forward and was killed; the newest log snapshot is release 5's. Its next start: $C1. The start after that: $C2, level rows $(cmp -s "$W/next.l0" "$W/next.l2" && say "as before" || say "different"). The refused start leaves the snapshot's copy as state.db, whose cluster version is 5, so the second start does not ask the stamp to name the next release" ;;
		esac
	else
		for c in rel-next rel-next-kill; do notrun $c "set NEXTGEN_WB_NEXT (this tree with release.Version one higher) and NEXTGEN_WB_BASE or NEXTGEN_WB_R4"; done
	fi

	if [ -n "$NEXT" ]; then
		# The cluster version read before the member opens: a newer store killed with its
		# version only in the write-ahead log is refused, and its files are not changed.
		D=$W/newer
		PORT=$($H port)
		start "$BIN"
		mk one root
		stop
		BINSAVE=$BIN
		start "$NEXT"
		BIN=$NEXT
		mk two root
		BIN=$BINSAVE
		kill9
		F0=$(cd "$D" && find . -maxdepth 1 ! -name . ! -name nextgen.addr | sort | tr '\n' ' ' && cksum state.db state.db-wal 2>&1 | tr '\n' ' ')
		WAL=$(wc -c <"$D/state.db-wal" 2>/dev/null | tr -d ' ')
		try "$BIN"
		B="$STARTED $(say "$LASTERR" | sed -n 's/.*(\(P[0-9]*\)).*/\1/p')"
		F1=$(cd "$D" && find . -maxdepth 1 ! -name . ! -name nextgen.addr | sort | tr '\n' ' ' && cksum state.db state.db-wal 2>&1 | tr '\n' ' ')
		kill9
		if [ "$B" = "exit 1 P0506" ] && [ "$F0" = "$F1" ] && [ "${WAL:-0}" -gt 0 ]; then held rel-newer-wal "the next release's store, killed with ${WAL} bytes of write-ahead log: this build refuses it (P0506) before the member opens; the folder's files and the bytes of state.db and state.db-wal are the same"; else broken rel-newer-wal "the next release's killed store (write-ahead log ${WAL:-0} bytes): this build: $B $(say "$LASTERR" | cut -c1-120); files before: $F0; after: $F1"; fi
	else
		notrun rel-newer-wal "set NEXTGEN_WB_NEXT to this tree built with release.Version one higher"
	fi

	if [ -n "$R3" ]; then
		D=$W/r3
		PORT=$($H port)
		BINSAVE=$BIN
		start "$R3"
		BIN=$R3
		mk one root
		BIN=$BINSAVE
		stop
		E0=$(entries)
		try "$BIN"
		E1=$(entries)
		case "$STARTED $LASTERR" in "exit 1"*P0508* | "exit 1"*P0514*) if [ "$E0" = "$E1" ]; then held rel-r3-store "a release 3 store still gets the release plan's refusal, not P0521, and no store entry: $(say "$LASTERR" | cut -c1-170)"; else broken rel-r3-store "refused, but entries $E0 to $E1"; fi ;; *) broken rel-r3-store "a release 3 store: $STARTED $LASTERR" ;; esac
	else
		notrun rel-r3-store "set NEXTGEN_WB_R3 to a binary built from the commit before 4cef4e3"
	fi
fi
exit 0
