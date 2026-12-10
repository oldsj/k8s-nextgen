#!/bin/bash
# The controller model, slice 4, attack 3: a held end. Nothing is exempt from the decision
# budget, so the decision that records a retiring workload's stopped execution can be held.
# The stop the node reported is held in this run's memory until that decision commits
# (plans/controllers.md, "After the independent check of slice 3", finding 14), and the node
# drops a stopped execution at its next set once one report of it has gone out. No test
# fault is used: workload w is given 19 revisions one after the other, so controller:instances
# has made 20 decisions about it (a first placement and 19 restarts) when it is deleted.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice4-heldend.sh
#   SCALE=3 DELAYS="0.3 1 3" ...        # the time scale (R is 30 s / SCALE); when to kill
#   NEXTGEN_BASE=/path/to/a/binary/built/at/the/commit/before ...   # E3 is asked of it
#
# E1. No kill: the stop is held, and w retires at the hold's end. How long from the delete?
# E2. kill -9 inside the hold, once, DELAY seconds after explain first names the held stop;
#     the server is started again on the same address and the node's process is kept. Does w
#     retire? One case per delay in DELAYS.
# E7. No kill, and a new set to the node inside the hold (see E4): does w retire at the
#     hold's end?
# E3. The same single kill, at the same moment after the delete, of the binary built at the
#     commit before the slice, which holds nothing.
# E4. As E2, and inside the hold another workload on the same node is given a new revision,
#     so the node is sent a new set, before the one kill. Does w retire? E6: the same with
#     the server stopped by SIGTERM, as a planned restart does. E5: the same change and
#     kill as E4, at the same moments, of the binary before the slice.
#
# A build that never holds this stop (the fix after the check: a decision that records an
# observation the node will not repeat is never held) is told apart in E1: explain names no
# held stop and w retires at once. The cases then run on fixed times after the delete, as the
# base binary's cases always did: E2 kills DELAY seconds after the delete; E4, E4b and E6 send
# the new set 50 ms after the delete and kill 0, 0.2 and 0.1 s after it has gone out, around
# the moment the node reports the stop.
#
# Two more cases ask whether another decision of the instances controller records something
# the node will not repeat. Both are about a live workload with its budget spent, both still
# held on that build:
# E8. The node's machine restarts (a new boot, no executions kept). "execution N lost: node
#     restarted; restart at once" is held; the server is killed inside the hold and started.
#     Does w run again?
# E9. w's execution exits (`fake exit`). The decision that records the end is held; the node
#     is sent a new set; the server is killed inside the hold and started. Is w started again?
# E10. The exact kill point, with the budget spent: as controllers-slice3-killpoint.sh, the
#     node is stopped (SIGSTOP), w is deleted, the crash point admit-propose is armed and the
#     node continues, so the server dies at the first decision a controller proposes after the
#     node reports the stop. It is started again. Does w retire?
SCALE=${SCALE:-3}
. "$(dirname "$0")/controllers-slice4-common.sh"
DELAYS=${DELAYS:-0.3 1 3}
REV=${REV:-19}
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
# spend DIR: a fresh store, a node, and workload w with 20 decisions of controller:instances.
spend() {
	B=$1
	up "$B" || exit 2
	ADDR=$(cat "$D/nextgen.addr")
	tenant demo >/dev/null
	node "$B.f" ""
	nx apply -f "$(wl4 other 0)" --tenant demo
	nx apply -f "$(wl4 w 0)" --tenant demo
	waitview 30 1 view workload w --tenant demo --field instance.generation || { notrun "$2: w was not placed"; return 1; }
	waitview 30 1 view workload other --tenant demo --field instance.generation || { notrun "$2: other was not placed"; return 1; }
	WID=$(idof workload w demo)
	local i=0
	while [ $i -lt "$REV" ]; do
		i=$((i + 1))
		nx apply -f "$(wl4 w "$i")" --tenant demo
		waitview 30 $((i + 1)) view workload w --tenant demo --field instance.generation || { notrun "$2: generation $((i + 1)) did not come: $(ex "$WID"; now instances | cut -c1-200)"; return 1; }
	done
	N0=$(cnt "$WID" instances)
}
# heldstop SECONDS: wait until explain names the stop as the decision held; T and LEFT.
heldstop() {
	local n=$(($1 * 10)) e
	while [ $n -gt 0 ]; do
		ex "$WID"
		e=$(holdend instances)
		if [ -n "$e" ] && now instances | grep -q 'The decision held: w/0: stopped; execution'; then
			T=${e%% *}; LEFT=${e##* }
			return 0
		fi
		[ "$(state "$WID")" = retired ] && return 1
		n=$((n - 1))
		sleep 0.1
	done
	return 1
}

spend "$W/e1" E1 && {
	t0=$(ms)
	nx delete workload w --tenant demo
	if heldstop 15; then
		note "E1 after $N0 decisions the stop is held: $(now instances | cut -c1-260)"
		note "E1 the fake node's stored executions while the stop is held: $(ls "$B.f" 2>/dev/null | tr '\n' ' ')"
		if waitstate "$WID" retired $((LEFT / 1000 + 25)); then
			held "E1 no kill: w retired $(($(ms) - t0)) ms after its delete; the stop was held for up to $LEFT ms more when explain first named it (R is $(refill) ms)"
		else
			ex "$WID"; bad "E1 no kill: w is $(state "$WID") $((LEFT / 1000 + 25)) s after its delete: $(now instances | cut -c1-200)"
		fi
	elif [ "$(state "$WID")" = retired ]; then
		HOLDS=0
		nx decisions --from 1.0 --target "$WID" --controller controller:instances
		held "E1 no kill: the stop is not held with the budget spent ($N0 decisions): w was retired when explain was first read, $(($(ms) - t0)) ms after its delete: $(say "$OUT" | tail -1 | cut -c1-110)"
		note "E1 decisions by controller:instances about w: $(cnt "$WID" instances) (the stop counts toward the budget)"
	else
		notrun "E1: explain never named a held stop within 15 s of the delete (w is $(state "$WID")): $(now instances | cut -c1-200)"
	fi
}
stopfake; kill9
# after DELAY: on a build that does not hold the stop, the fixed time of the kill, in ms.
after() { awk -v d="$1" 'BEGIN { printf "%d", d * 1000 }'; }

# E7. No kill, and the node is sent a new set inside the hold (it then drops the stopped
# execution and reports it no more). Is the counted stop still there at the hold's end?
spend "$W/e7" E7 && {
	t0=$(ms)
	nx delete workload w --tenant demo
	if [ "${HOLDS:-1}" = 0 ]; then
		nx apply -f "$(wl4 other 1)" --tenant demo
		if waitstate "$WID" retired 20; then
			held "E7 no kill, a new set to the node right after the delete: w retired within $(($(ms) - t0)) ms of its delete"
		else
			ex "$WID"; bad "E7 no kill, a new set to the node right after the delete: w is $(state "$WID") 20 s after its delete: $(now instances | cut -c1-240)"
		fi
	elif heldstop 15; then
		nx apply -f "$(wl4 other 1)" --tenant demo
		waitview 10 2 view workload other --tenant demo --field instance.generation || note "E7 other did not reach generation 2"
		if waitstate "$WID" retired $((LEFT / 1000 + 25)); then
			held "E7 no kill, a new set to the node inside the hold: w retired $(($(ms) - t0)) ms after its delete"
		else
			ex "$WID"; bad "E7 no kill, a new set to the node inside the hold: w is $(state "$WID") $((LEFT / 1000 + 25)) s after its delete: $(now instances | cut -c1-240)"
		fi
	else
		notrun "E7: explain never named a held stop within 15 s of the delete (w is $(state "$WID"))"
	fi
}
stopfake; kill9

# killed NAME DELAY: the delete, the kill DELAY s after the held stop is named (or, for a
# binary that holds nothing, AFTER ms after the delete), the start, and the verdict.
killed() {
	local name=$1 delay=$2 t0 seen=0
	t0=$(ms)
	nx delete workload w --tenant demo
	if [ -n "${AFTER:-}" ]; then
		if [ -n "${SET:-}" ]; then
			sleep "$(awk -v a="$SETAT" 'BEGIN { printf "%.2f", a / 1000 }')"
			newset "$name"
			sleep "$delay"
		else
			sleep "$(awk -v a="$AFTER" 'BEGIN { printf "%.2f", a / 1000 }')"
		fi
		LEFT=0
	elif heldstop 15; then
		seen=$(($(ms) - t0))
		[ -n "${SET:-}" ] && newset "$name"
		sleep "$delay"
	else
		notrun "$name: explain never named a held stop within 15 s of the delete (w is $(state "$WID"))"
		return
	fi
	KILLAT=$(($(ms) - t0))
	note "$name killed $KILLAT ms after the delete${seen:+ (held stop first named at $seen ms, $LEFT ms of the hold left then)}; w is $(state "$WID"); decisions by controller:instances about w: $(cnt "$WID" instances)"
	local how="kill -9"
	if [ -n "${TERM_NOT_KILL:-}" ]; then how=SIGTERM; stop; else kill9; fi
	up "$B" --listen "$ADDR" || exit 2
	if waitstate "$WID" retired $((LEFT / 1000 + 20)); then
		held "$name w retired after one $how at $KILLAT ms after its delete: $(($(ms) - t0)) ms from the delete"
	else
		ex "$WID"
		bad "$name w is $(state "$WID") $((LEFT / 1000 + 20)) s after one $how at $KILLAT ms after its delete and a start; sessions open: $(fig sessions_open); explain: $(rest | cut -c1-200); instances: $(now instances | cut -c1-330)"
		nx audit; note "$name the audit scan: $(say "$OUT" | tr '\n' ' ' | cut -c1-300)"
		sleep 10
		note "$name 10 s later w is $(state "$WID"); held_instances $(fig held_instances)"
		nx node remove n1; rm1=$(say "$OUT" | head -1 | cut -c1-160); sleep 3
		note "$name \`node remove n1\` answered: $rm1 (exit $CODE); 3 s later w is $(state "$WID")"
	fi
}
# newset NAME: another workload on the node gets a new revision, so the node is sent a set.
newset() {
	SETAT=${SETAT:-$(($(ms) - t0))}
	nx apply -f "$(wl4 other 1)" --tenant demo
	waitview 10 2 view workload other --tenant demo --field instance.generation || note "$1 other did not reach generation 2"
	note "$1 other restarted as generation 2 at $(($(ms) - t0)) ms after the delete: the node was sent a new set"
}
i=0
for dl in $DELAYS; do
	i=$((i + 1))
	if [ "${HOLDS:-1}" = 0 ]; then
		spend "$W/e2.$i" "E2.$i" && AFTER=$(after "$dl") killed "E2.$i (killed $dl s after the delete)" 0
	else
		spend "$W/e2.$i" "E2.$i" && killed "E2.$i (delay $dl s)" "$dl"
	fi
	LASTKILL=${KILLAT:-}
	stopfake; kill9
done
if [ -n "${NEXTGEN_BASE:-}" ] && [ -n "${LASTKILL:-}" ]; then
	REAL=$NEXTGEN
	NEXTGEN=$NEXTGEN_BASE
	spend "$W/e3" E3 && AFTER=$LASTKILL killed "E3 (the binary before the slice, killed $LASTKILL ms after the delete)" 0
	stopfake; kill9
	NEXTGEN=$REAL
else
	notrun "E3: give NEXTGEN_BASE, a binary built at the commit before the slice"
fi
if [ "${HOLDS:-1}" = 0 ]; then
	SETAT=50
	spend "$W/e4" E4 && SET=1 AFTER=1 killed "E4 (a new set 50 ms after the delete, then one kill at once)" 0
	E4KILL=${KILLAT:-}
	stopfake; kill9
	spend "$W/e4b" E4b && SET=1 AFTER=1 killed "E4b (a new set 50 ms after the delete, then one kill 0.2 s later)" 0.2
	stopfake; kill9
	spend "$W/e6" E6 && SET=1 AFTER=1 TERM_NOT_KILL=1 killed "E6 (a new set 50 ms after the delete, then the server is stopped with SIGTERM 0.1 s later and started)" 0.1
	stopfake; kill9
else
	SETAT=""
	spend "$W/e4" E4 && SET=1 killed "E4 (a new set inside the hold, then one kill)" 1
	E4KILL=${KILLAT:-}
	E4SET=$SETAT
	stopfake; kill9
	SETAT=""
	spend "$W/e6" E6 && SET=1 TERM_NOT_KILL=1 killed "E6 (a new set inside the hold, then the server is stopped with SIGTERM and started)" 1
	stopfake; kill9
	SETAT=$E4SET
fi
if [ -n "${NEXTGEN_BASE:-}" ] && [ -n "$E4KILL" ] && [ -n "$SETAT" ]; then
	REAL=$NEXTGEN
	NEXTGEN=$NEXTGEN_BASE
	spend "$W/e5" E5 && SET=1 AFTER=$E4KILL killed "E5 (the binary before the slice: the same new set and kill)" 1
	stopfake; kill9
	NEXTGEN=$REAL
else
	notrun "E5: give NEXTGEN_BASE, a binary built at the commit before the slice"
fi

# heldnow PATTERN SECONDS: wait until explain names a held decision whose reason matches.
heldnow() {
	local n=$(($2 * 10)) e
	while [ $n -gt 0 ]; do
		ex "$WID"; e=$(holdend instances)
		if [ -n "$e" ] && now instances | grep -Eq "The decision held: w/0: $1"; then T=${e%% *}; LEFT=${e##* }; return 0; fi
		n=$((n - 1)); sleep 0.1
	done
	return 1
}
gen() { nx view workload w --tenant demo --field instance.generation; say "$OUT"; }
runs() { nx view workload w --tenant demo; say "$OUT" | grep -Eq '^  ready +ready '; }
# E8. The node's machine restarts with the budget spent.
spend "$W/e8" E8 && {
	G0=$(gen)
	killfake
	"$NEXTGEN" fake run --server "http://$(cat "$D/nextgen.addr")" --node n1 --token "$TOKEN_n1" --dir "$B.f" --script "" --time-scale "$SCALE" --reboot >>"$B.f/log" 2>&1 &
	FPID=$!
	if heldnow '.*(lost|restart)' 15; then
		note "E8 held, $LEFT ms left: $(now instances | sed 's/.*The decision held: //' | cut -c1-150)"
		sleep 1
		kill9
		up "$B" --listen "$ADDR" || exit 2
		n=0; until runs || [ $n -ge $((LEFT / 100 + 250)) ]; do n=$((n + 1)); sleep 0.1; done
		if runs; then
			nx decisions --from 1.0 --target "$WID" --controller controller:instances
			held "E8 after the node's machine restarted, a hold and one kill -9 inside it, w runs again: generation $G0 then $(gen); the last decision: $(say "$OUT" | tail -1 | sed 's/^[0-9.]* controller:instances workload w: //' | cut -c1-120)"
		else
			ex "$WID"; nx view workload w --tenant demo
			bad "E8 after the node's machine restarted, a hold and one kill -9 inside it, w does not run $((LEFT / 1000 + 25)) s later: $(say "$OUT" | grep -E '^  (ready|instance) ' | tr '\n' '|' | cut -c1-260); instances: $(ex "$WID"; now instances | cut -c1-200)"
		fi
	else
		notrun "E8: explain named no held decision about a lost execution within 15 s of the node's restart: generation $G0 then $(gen); instances: $(now instances | cut -c1-160)"
	fi
}
stopfake; kill9
# E9. An exit with the budget spent, a new set, one kill inside the hold.
spend "$W/e9" E9 && {
	G0=$(gen)
	# The exit is recorded once generation 20 reads ready: the running fake node reads it.
	n=0; until runs || [ $n -ge 100 ]; do n=$((n + 1)); sleep 0.1; done
	"$NEXTGEN" fake exit --dir "$B.f" --workload w --code 1 >/dev/null 2>&1 || note "E9 fake exit failed"
	if heldnow '.*(ended|exit)' 15; then
		note "E9 held, $LEFT ms left: $(now instances | sed 's/.*The decision held: //' | cut -c1-150)"
		nx apply -f "$(wl4 other 1)" --tenant demo
		waitview 10 2 view workload other --tenant demo --field instance.generation || note "E9 other did not reach generation 2"
		sleep 0.5
		kill9
		up "$B" --listen "$ADDR" || exit 2
		n=0; until [ "$(gen)" -gt "$G0" ] 2>/dev/null || [ $n -ge $((LEFT / 100 + 300)) ]; do n=$((n + 1)); sleep 0.1; done
		nx decisions --from 1.0 --target "$WID" --controller controller:instances
		if [ "$(gen)" -gt "$G0" ] 2>/dev/null; then
			held "E9 after an exit, a hold, a new set and one kill -9 inside the hold, w is started again: generation $G0 then $(gen); the decisions since: $(say "$OUT" | tail -2 | sed 's/^[0-9.]* controller:instances workload w: //' | cut -c1-110 | tr '\n' '|')"
		else
			ex "$WID"; nx view workload w --tenant demo
			bad "E9 after an exit, a hold, a new set and one kill -9 inside the hold, w is not started again $((LEFT / 1000 + 30)) s later: generation $(gen); $(say "$OUT" | grep -E '^  (ready|instance) ' | tr '\n' '|' | cut -c1-260); instances: $(ex "$WID"; now instances | cut -c1-240)"
		fi
	else
		notrun "E9: explain named no held decision about an ended execution within 15 s of the exit: generation $G0 then $(gen); instances: $(now instances | cut -c1-200)"
	fi
}
stopfake; kill9
# E10. The kill at the proposal, with the budget spent.
spend "$W/e10" E10 && {
	freeze
	nx delete workload w --tenant demo
	sleep 1
	nx test crash admit-propose
	thaw
	i=0; while kill -0 "$PID" 2>/dev/null && [ $i -lt 100 ]; do i=$((i + 1)); sleep 0.1; done
	if kill -0 "$PID" 2>/dev/null; then
		notrun "E10: the server was not killed at admit-propose within 10 s; w is $(state "$WID")"
	else
		wait "$PID" 2>/dev/null; PID=""
		up "$B" --listen "$ADDR" || exit 2
		if waitstate "$WID" retired 25; then
			held "E10 with the budget spent, w retired after a kill at the first proposal that follows the node's report of the stop"
		else
			ex "$WID"; bad "E10 with the budget spent, w is $(state "$WID") 25 s after a kill at admit-propose and a start: $(now instances | cut -c1-240)"
		fi
	fi
}
stopfake; kill9
summary
