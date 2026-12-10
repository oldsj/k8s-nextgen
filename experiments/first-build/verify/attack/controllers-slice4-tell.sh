#!/bin/bash
# The controller model, slice 4, attack 5: do explain and status tell the truth about a
# hold, and does explain spend the budget?
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice4-tell.sh
#   CLIENTS=20 EACH=10 ...
#
# T1. CLIENTS clients each explain the held object EACH times inside one hold (R is 10 s
#     here). The count of decisions, the hold's end, the last index and the figures the
#     budget owns must not change.
# T2. A real decision is held (a restart for a new revision), the server is killed inside
#     the hold and started without the fault. status and explain are read as soon as the
#     server answers: what does each say while the store still implies the hold?
# T5. `view workload` has a line `held` while a controller's budget holds a decision about
#     the workload (added after the check). It must name the hold explain names, be there
#     right after a restart, be gone once the held decision is made, and reading it must
#     not spend the budget: 40 views inside one hold leave the decisions as they were.
# T3. C0103: how many lines for a loop that has gone on for several refills, and after a
#     restart. Then the audit scan is run inside a hold: it must report no missed trigger.
SCALE=${SCALE:-3}
. "$(dirname "$0")/controllers-slice4-common.sh"
CLIENTS=${CLIENTS:-20}
EACH=${EACH:-10}
# fresh MIN: wait for a hold of loop with MIN ms or more left; T and LEFT.
fresh() {
	local n=600 e
	while [ $n -gt 0 ]; do
		ex "$LOOP"; e=$(holdend instances)
		T=${e%% *}; LEFT=${e##* }
		[ -n "$e" ] && [ "$LEFT" -ge "$1" ] && return 0
		n=$((n - 1)); sleep 0.1
	done
	return 1
}
B=$W/t
upf instances:loop:loop "$B" || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
node "$B.f" ""
nx apply -f "$(wl4 loop 0)" --tenant demo
LOOP=$(idof workload loop demo)
if fresh 7000; then
	N0=$(cnt "$LOOP" instances); L0=$(last); R0=$(fig decision_budget_reads); H0=$(fig decision_holds_begun); I0=$(fig invoked_instances)
	c=0
	while [ $c -lt "$CLIENTS" ]; do
		c=$((c + 1))
		(i=0; while [ $i -lt "$EACH" ]; do i=$((i + 1)); NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$LOOP" --dir "$D" 2>&1 | grep -c 'evaluated now, not applied: held by its decision budget until '"$T"' ms' ; done >"$W/t1.$c") &
		CL="${CL:-} $!"
	done
	wait $CL
	SAME=$(cat "$W"/t1.* | grep -c '^1$')
	ex "$LOOP"; e=$(holdend instances)
	N1=$(cnt "$LOOP" instances); L1=$(last)
	if [ "${e%% *}" != "$T" ]; then
		notrun "T1: the hold ended while the explains ran (they took longer than the $LEFT ms it had left); $SAME of $((CLIENTS * EACH)) explains named the hold's end as $T ms"
	elif [ "$N1" = "$N0" ] && [ "$L1" = "$L0" ] && [ "$(fig decision_budget_reads)" = "$R0" ] && [ "$(fig decision_holds_begun)" = "$H0" ] && [ "$SAME" = $((CLIENTS * EACH)) ]; then
		held "T1 $((CLIENTS * EACH)) explains from $CLIENTS clients inside one hold: decisions stay $N0, the last index $L0, the hold's end $T ms in every answer; decision_budget_reads $R0, decision_holds_begun $H0; invoked_instances $I0 -> $(fig invoked_instances)"
	else
		bad "T1 after $((CLIENTS * EACH)) explains: decisions $N0 -> $N1, last $L0 -> $L1, decision_budget_reads $R0 -> $(fig decision_budget_reads), holds begun $H0 -> $(fig decision_holds_begun), $SAME answers named the hold's end as $T ms"
	fi
else
	notrun "T1: no hold of loop with 7 s left was read"
fi

# vheld: the `held` lines of view workload loop.
vheld() { nx view workload loop --tenant demo; say "$OUT" | sed -n 's/^  held  *//p'; }
if fresh 6000; then
	N0=$(cnt "$LOOP" instances); L0=$(last)
	V=$(vheld)
	i=0; same=0; while [ $i -lt 40 ]; do i=$((i + 1)); [ "$(vheld | sed 's/, in [0-9]* ms:/:/')" = "$(say "$V" | sed 's/, in [0-9]* ms:/:/')" ] && same=$((same + 1)); done
	ex "$LOOP"; e=$(holdend instances)
	case $V in
	"held by controller:instances' decision budget until $T ms on the running clock, in "*" ms: test fault: loop/0"*)
		if [ "${e%% *}" != "$T" ]; then
			notrun "T5: the hold ended while the views ran"
		elif [ "$(cnt "$LOOP" instances)" = "$N0" ] && [ "$(last)" = "$L0" ] && [ $same = 40 ]; then
			held "T5 view workload names the hold explain names (until $T ms), and 40 views inside it leave the decisions at $N0 and the last index at $L0: $(say "$V" | cut -c1-150)"
		else
			bad "T5 after 40 views inside one hold: decisions $N0 -> $(cnt "$LOOP" instances), last $L0 -> $(last), $same of 40 views read the same line"
		fi ;;
	*) bad "T5 view workload has no held line that names the hold explain names (until $T ms): '$(say "$V" | cut -c1-200)'" ;;
	esac
else
	notrun "T5: no hold of loop with 6 s left was read"
fi

# T2. A real decision held, a kill inside the hold, a start without the fault.
if fresh 7000; then
	nx apply -f "$(wl4 loop 1)" --tenant demo
	n=0; until ex "$LOOP" && now instances | grep -q 'The decision held: loop/0: revision 1.2 needs a new generation'; do n=$((n + 1)); [ $n -gt 50 ] && break; sleep 0.1; done
	sleep 3
	ex "$LOOP"; e=$(holdend instances); T=${e%% *}; LEFT=${e##* }
	note "T2 before the kill: status held_instances $(fig held_instances); explain: $(rest | cut -c1-120); the hold ends at $T ms on the running clock, in $LEFT ms"
	VB=$(vheld)
	kill9
	up "$B" --listen "$ADDR" || exit 2
	VA=$(vheld)
	case "$VB/$VA" in
	*"until $T ms"*"revision 1.2 needs a new generation"*/*"until $T ms"*"revision 1.2 needs a new generation"*) held "T5 view workload names the held restart and the hold's end ($T ms) before the kill and in the first read after the start: $(say "$VA" | cut -c1-170)" ;;
	*) bad "T5 view workload's held line before the kill: '$(say "$VB" | cut -c1-170)'; in the first read after the start: '$(say "$VA" | cut -c1-170)' (the hold ends at $T ms)" ;;
	esac
	ex "$LOOP"; e=$(holdend instances)
	note "T2 after the start the hold ends at ${e%% *} ms on the running clock, in ${e##* } ms: the running time since the last entry is not carried over a restart, so the hold has that much longer to run"
	seq=""; wrong=0; i=0
	while [ $i -lt 12 ]; do
		i=$((i + 1))
		f=$(fig held_instances)
		ex "$LOOP"; e=$(holdend instances)
		if [ -n "$e" ]; then x=held; else x=$(now instances | cut -c1-40); fi
		seq="$seq [$f/$x/$(mem instances | grep -c 'a decision is held')]"
		[ -n "$e" ] && [ "$f" = 0 ] && wrong=$((wrong + 1))
		sleep 0.05
	done
	note "T2 after the start, twelve reads of status held_instances / explain's evaluated answer / memory lines that name a hold: $seq"
	if [ $wrong = 0 ]; then
		held "T2 after kill -9 and a start, status never counted 0 objects held while explain named a hold from the store"
	else
		bad "T2 after kill -9 and a start, status counted 0 objects held in $wrong of 12 reads while explain named the hold from the store"
	fi
	waitview 30 2 view workload loop --tenant demo --field instance.generation && { VG=$(vheld); [ -z "$VG" ] && held "T5 once the held restart is made, view workload has no held line" || bad "T5 with the held restart made, view workload still has a held line: $(say "$VG" | cut -c1-170)"; }
	waitview 1 2 view workload loop --tenant demo --field instance.generation && note "T2 the held restart was made: $(nx decisions --from 1.0 --target "$LOOP" --controller controller:instances --cause; say "$OUT" | tail -2 | tr '\n' ' ' | cut -c1-260)"
else
	notrun "T2: no hold of loop with 7 s left was read"
fi
stopfake; kill9

# T3. C0103 lines over several refills of one loop, and after a restart, at a shorter R.
SCALE=30
B=$W/t3
upf instances:loop:loop "$B" || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
node "$B.f" ""
nx apply -f "$(wl4 loop 0)" --tenant demo
LOOP=$(idof workload loop demo)
sleep 8
A=$(c0103); NA=$(cnt "$LOOP" instances)
kill9
upf instances:loop:loop "$B" --listen "$ADDR" || exit 2
sleep 4
Bn=$(c0103); NB=$(cnt "$LOOP" instances)
if [ "$A" = 1 ] && [ "$Bn" = 2 ]; then
	held "T3 one C0103 line for a loop of $NA decisions ($((NA - BUDGET)) holds), and one more after a restart ($NB decisions)"
else
	bad "T3 C0103 lines: $A after $NA decisions, $Bn after a restart and $NB decisions"
fi
audit
if [ "$CODE" = 0 ] && [ "$(missed)" = 0 ]; then
	held "T3 the audit scan, run while controller:instances holds a decision about loop, reports no missed trigger: $(say "$OUT" | grep 'controller:instances' | cut -c1-80)"
else
	bad "T3 the audit scan, run inside a hold, exits $CODE: $(say "$OUT" | grep -E 'C0102|not' | head -2 | tr '\n' ' ' | cut -c1-300)"
fi
sleep 3
NC=$(cnt "$LOOP" instances)
[ "$NC" -gt "$NB" ] && [ "$NC" -le $((NB + 8)) ] && held "T3 after the scan the loop goes on, one decision every R ($NB then $NC decisions)" || bad "T3 after the scan the loop's decisions went from $NB to $NC in about 5 s (R is $(refill) ms)"
stopfake; kill9
notrun "T4: explain of an object whose held decision is about another object (a workload whose volume's budget is spent): a pinned volume is attached by one workload (R0302), and the instances controller decides about a volume twice, then once more for each volume replace --empty, which is refused (P0511) unless the node is gone or reports the volume missing. Twenty decisions about one volume inside B x R need ten real losses of its data"
summary
