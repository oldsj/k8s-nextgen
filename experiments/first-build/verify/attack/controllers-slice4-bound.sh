#!/bin/bash
# The controller model, slice 4, attack 1: the bound. "In any T of running time one
# controller writes at most B + T/R decisions about one object, whatever invokes it." The
# running times of the stored decisions are read from the database and every window of
# consecutive decisions is checked, for each controller that decided about the object.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice4-bound.sh
#   SCALES="1 10 30 100" SECS=8 ROUNDS=8 ...
#
# B1. The loop fault at each time scale in SCALES, for SECS seconds (65 s at time scale 1,
#     where R is 30 s), while four clients apply new revisions of the looping workload (more
#     triggers for the same pair).
# B2. kill -9 at odd moments: ROUNDS kills, each after a random 0.1 to 1.6 s, the fault on in
#     every run. The running clock does not advance while the control plane is down, so a
#     restart that granted a burst would show as a window over the bound.
# B3. A burst, a pause just under B x R with the fault off, the fault on again: the windows
#     that straddle the edge of B x R. The running times of every decision are printed.
. "$(dirname "$0")/controllers-slice4-common.sh"
SCALES=${SCALES:-1 10 30 100}
SECS=${SECS:-8}
ROUNDS=${ROUNDS:-8}
judge() { # judge NAME ID MIN
	local s w
	s=$(stamps "$2")
	w=$(say "$s" | worst "$BUDGET" "$(refill)")
	local code=$?
	local most
	most=$(say "$w" | awk '{ if ($3 > m) m = $3 } END { print m + 0 }')
	if [ "$most" -lt "$3" ]; then
		notrun "$1: the loop did not run: at most $most decisions by one controller (wanted $3 or more): $(say "$w" | tr '\n' ';')"
	elif [ $code = 0 ]; then
		held "$1: no window over $BUDGET + T/$(refill) ms: $(say "$w" | tr '\n' ';')"
	else
		bad "$1: a window holds more than $BUDGET + T/$(refill) ms: $(say "$w" | tr '\n' ';')"
	fi
}
for SCALE in $SCALES; do
	B=$W/b1.$SCALE
	upf instances:loop:loop "$B" || exit 2
	tenant demo >/dev/null
	node "$B.f" "loop=listen:8080"
	nx apply -f "$(wl4 loop 0)" --tenant demo
	LOOP=$(idof workload loop demo)
	secs=$SECS
	[ "$SCALE" = 1 ] && [ "$secs" -lt 65 ] && secs=65
	for c in 1 2 3 4; do
		(i=0; end=$(($(date +%s) + secs)); while [ "$(date +%s)" -lt "$end" ]; do i=$((i + 1)); NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" apply -f "$(wl4 loop "$c.$i")" --tenant demo --dir "$D" >/dev/null 2>&1; done) &
	done
	wait $(jobs -p | grep -v -e "^$PID\$" -e "^$FPID\$") 2>/dev/null
	judge "B1 the loop fault and four clients applying revisions, time scale $SCALE, $secs s" "$LOOP" $((BUDGET + 2))
	note "C0103 lines: $(c0103); held_instances $(fig held_instances); decision_budget_reads $(fig decision_budget_reads)"
	stopfake; kill9
done

SCALE=30
B=$W/b2
upf instances:loop:loop "$B" || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
node "$B.f" "loop=listen:8080"
nx apply -f "$(wl4 loop 0)" --tenant demo
LOOP=$(idof workload loop demo)
r=0
while [ $r -lt "$ROUNDS" ]; do
	r=$((r + 1))
	sleep "$(awk -v s="$RANDOM" 'BEGIN { printf "%.2f", 0.1 + (s % 150) / 100 }')"
	kill9
	upf instances:loop:loop "$B" --listen "$ADDR" || exit 2
done
sleep 2
judge "B2 $ROUNDS kills at odd moments, the fault on in every run, time scale $SCALE" "$LOOP" $((BUDGET + 2))
note "the running clock now: $(ex "$LOOP"; clock) ms; decisions by controller:instances about loop: $(cnt "$LOOP" instances)"
stopfake; kill9

SCALE=30
B=$W/b3
upf instances:loop:loop "$B" || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
node "$B.f" "loop=listen:8080"
nx apply -f "$(wl4 loop 0)" --tenant demo
LOOP=$(idof workload loop demo)
sleep 4
N1=$(cnt "$LOOP" instances)
kill9
up "$B" --listen "$ADDR" || exit 2
# The pause: just under B x R of running time since the burst, the fault off. The running
# clock of a new run starts at the last entry's running time, so an entry is written at the
# end of the pause: without it the time the pause took is lost at the kill.
sleep $(((BUDGET * $(refill)) / 1000 - 6))
tenant pause >/dev/null
N2=$(cnt "$LOOP" instances)
note "the pause ends at $(ex "$LOOP"; clock) ms on the running clock; B x R is $((BUDGET * $(refill))) ms"
kill9
upf instances:loop:loop "$B" --listen "$ADDR" || exit 2
sleep 6
N3=$(cnt "$LOOP" instances)
judge "B3 a burst, a pause just under B x R with the fault off, the fault on again (decisions $N1, $N2, $N3), time scale $SCALE" "$LOOP" $((BUDGET + 2))
stamps "$LOOP" | awk '{ print $2 }' | tr '\n' ' ' | cut -c1-900 | sed 's/^/  .. running times: /'
say ""
stopfake; kill9
summary
