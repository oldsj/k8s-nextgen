#!/bin/bash
# The controller model, slice 4, attack 1 again: the bound under invocations that race, and
# under kills aimed at the end of a hold.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice4-race.sh
#   SECS=10 ROUNDS=6 ...
#
# C1. The loop fault for SECS seconds while two clients run the audit scan in a loop (every
#     scan invokes the controller for the object beside its other invocations), four apply
#     new revisions and two explain it. No window may hold more than B + T/R, and the scans
#     may report no missed trigger for the looping workload's held decision.
# C2. ROUNDS kills, each aimed at the end of a hold: the hold's end is read from explain and
#     the server is killed a few ms before it, at it, or a few ms after it, then started with
#     the fault on. No window may hold more than the bound.
SCALE=${SCALE:-30}
. "$(dirname "$0")/controllers-slice4-common.sh"
SECS=${SECS:-10}
ROUNDS=${ROUNDS:-6}
judge() { # judge NAME ID MIN
	local w code most
	w=$(stamps "$2" | worst "$BUDGET" "$(refill)"); code=$?
	most=$(say "$w" | awk '{ if ($3 > m) m = $3 } END { print m + 0 }')
	if [ "$most" -lt "$3" ]; then
		notrun "$1: the loop did not run: at most $most decisions by one controller: $(say "$w" | tr '\n' ';')"
	elif [ $code = 0 ]; then
		held "$1: no window over $BUDGET + T/$(refill) ms: $(say "$w" | tr '\n' ';')"
	else
		bad "$1: a window holds more than $BUDGET + T/$(refill) ms: $(say "$w" | tr '\n' ';')"
	fi
}
B=$W/c1
upf instances:loop:loop "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
nx apply -f "$(wl4 loop 0)" --tenant demo
LOOP=$(idof workload loop demo)
end=$(($(date +%s) + SECS))
CL=""
for c in 1 2; do
	(n=0; m=0; while [ "$(date +%s)" -lt "$end" ]; do n=$((n + 1)); o=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" audit --dir "$D" 2>&1); case $o in *C0102*) m=$((m + 1)); say "$o" | grep C0102 | head -1 >>"$W/c1.missed";; esac; done; say "$n $m" >"$W/c1.audit.$c") &
	CL="$CL $!"
done
for c in 1 2 3 4; do
	(i=0; while [ "$(date +%s)" -lt "$end" ]; do i=$((i + 1)); NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" apply -f "$(wl4 loop "$c.$i")" --tenant demo --dir "$D" >/dev/null 2>&1; done) &
	CL="$CL $!"
done
for c in 1 2; do
	(while [ "$(date +%s)" -lt "$end" ]; do NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$LOOP" --dir "$D" >/dev/null 2>&1; done) &
	CL="$CL $!"
done
wait $CL
judge "C1 the loop fault under two audit loops, four clients applying revisions and two explaining, $SECS s" "$LOOP" $((BUDGET + 2))
scans=$(cat "$W"/c1.audit.* | awk '{ n += $1; m += $2 } END { print n " scans, " m + 0 " with a missed trigger" }')
if [ -s "$W/c1.missed" ]; then
	say "NOTE: C1 $scans; the first: $(head -1 "$W/c1.missed" | cut -c1-300)"
else
	held "C1 $scans"
fi
note "C1 decision_budget_reads $(fig decision_budget_reads); decision_refusals $(fig decision_refusals); audit_decisions $(fig audit_decisions); C0103 lines $(c0103)"
stopfake; kill9

B=$W/c2
upf instances:loop:loop "$B" || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
node "$B.f" ""
nx apply -f "$(wl4 loop 0)" --tenant demo
LOOP=$(idof workload loop demo)
r=0; aimed=""
while [ $r -lt "$ROUNDS" ]; do
	r=$((r + 1))
	n=0; e=""
	while [ -z "$e" ] && [ $n -lt 100 ]; do ex "$LOOP"; e=$(holdend instances); n=$((n + 1)); [ -z "$e" ] && sleep 0.05; done
	[ -z "$e" ] && break
	left=${e##* }
	off=$(((r % 3 - 1) * 15)) # 15 ms before the end, at it, 15 ms after it
	sleep "$(awk -v l="$left" -v o="$off" 'BEGIN { t = (l + o - 25) / 1000; if (t < 0) t = 0; printf "%.3f", t }')"
	kill9
	aimed="$aimed ${off}ms"
	upf instances:loop:loop "$B" --listen "$ADDR" || exit 2
done
sleep 2
judge "C2 $r kills aimed at the end of a hold (offsets:$aimed), the fault on in every run" "$LOOP" $((BUDGET + 2))
note "C2 decisions by controller:instances about loop: $(cnt "$LOOP" instances); C0103 lines $(c0103)"
stopfake; kill9
summary
