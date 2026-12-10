#!/bin/bash
# The controller model, slice 2: a due time across kill -9. scripts/controllers.sh step 2.5
# accepts a restart whose cause is "the start of the control plane" and an empty `waits`
# after the start, so it would also pass if the start lost the wait and restarted the
# instance at once. This script measures it: a workload that exits on start is in backoff
# with several seconds left; the server is killed and started on the same address; the
# instance's generation must not move before the due time, must move soon after it, and
# one backoff must have one restart.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-due.sh
#   ROUNDS=3 ...
. "$(dirname "$0")/controllers-slice2-common.sh"
B=$W/d
up "$B" || exit 2
ADDR=$(cat "$B/nextgen.addr")
tenant demo >/dev/null
node "$B.f" "crash=exit:1"
cs demo "$(P workload crash "$(wl "[]" "[]")")"
gen() { nx view workload crash --tenant demo --field instance.generation; say "$OUT"; }
wline() { nx waits; say "$OUT" | grep '^controller:instances crash ' | grep '(instance.due_ms, field)' | head -1; }
for r in $(seq 1 "${ROUNDS:-3}"); do
	n=0
	while :; do
		Wl=$(wline); IN=$(say "$Wl" | sed -n 's/.*, in \([0-9][0-9]*\) ms .*/\1/p')
		[ "${IN:-0}" -ge 5000 ] && break
		n=$((n + 1)); [ $n -gt 900 ] && { say "crash never waited 5 s or more: $Wl"; exit 2; }
		sleep 0.1
	done
	DUE=$(say "$Wl" | sed -n 's/.*: due at \([0-9][0-9]*\) ms .*/\1/p')
	G=$(gen); L=$(last)
	kill9
	up "$B" --listen "$ADDR" || exit 2
	t0=$(python3 -I -c 'import time; print(int(time.time() * 1000))')
	W2=$(wline); IN2=$(say "$W2" | sed -n 's/.*, in \([0-9][0-9]*\) ms .*/\1/p'); DUE2=$(say "$W2" | sed -n 's/.*: due at \([0-9][0-9]*\) ms .*/\1/p')
	lastin=${IN2:-0}; i=0
	while [ "$(gen)" = "$G" ] && [ $i -lt 600 ]; do
		x=$(wline | sed -n 's/.*, in \([0-9-][0-9]*\) ms .*/\1/p'); [ -n "$x" ] && lastin=$x
		i=$((i + 1)); sleep 0.05
	done
	t1=$(python3 -I -c 'import time; print(int(time.time() * 1000))')
	nx decisions --from "$L" --tenant demo --workload crash --controller controller:instances --cause
	nres=$(say "$OUT" | grep -c 'restart after backoff')
	cause=$(say "$OUT" | grep -A1 'restart after backoff' | grep 'cause: ' | head -1 | sed 's/^ *//' | cut -c1-110)
	note "round $r: before kill -9 due at $DUE ms, in $IN ms; after the start due at ${DUE2:-(none listed)} ms, in ${IN2:-?} ms; the generation moved $((t1 - t0)) ms after the start, when the wait last read \"in $lastin ms\"; $nres restart decisions; $cause"
	if [ "$(gen)" = "$G" ]; then bad "round $r: no restart 30 s after the start (the wait was lost)"; continue; fi
	[ "${DUE2:-$DUE}" = "$DUE" ] && held "round $r: the same due time is registered after the start" || bad "round $r: the due time changed from $DUE to $DUE2 across the kill"
	if [ "$lastin" -gt 1500 ]; then bad "round $r: the instance restarted with $lastin ms of its backoff left"; else held "round $r: the restart came no earlier than the due time (the wait last read in $lastin ms)"; fi
	[ "$nres" = 1 ] && held "round $r: one restart for one backoff" || bad "round $r: $nres restarts for one backoff"
done
audit; ok "$CODE" "the audit scan decides nothing" "$(say "$OUT" | grep C0102 | head -1 | cut -c1-200)"
stopfake; stop
summary
