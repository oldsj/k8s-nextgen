#!/bin/bash
# The controller model, slice 2: at rest nothing runs, with more than one workload.
# scripts/controllers.sh step 2.3 reads the figures with one workload on the node. This
# script does it with N workloads, all ready, on one fake node that reports every keepalive.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-idle.sh
#   N=300 SECS=30 ...
. "$(dirname "$0")/controllers-slice2-common.sh"
N=${N:-300}
SECS=${SECS:-30}
B=$W/i
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
# 100 workloads to a changeset.
i=0
while [ $i -lt "$N" ]; do
	{
		printf '{"changes": ['
		j=0
		while [ $j -lt 100 ] && [ $i -lt "$N" ]; do
			[ $j = 0 ] || printf ','
			printf '{"op": "put", "kind": "workload", "name": "w%s", "fields": {"image": "docker.io/library/busybox:1.37"}}' "$i"
			i=$((i + 1)); j=$((j + 1))
		done
		printf ']}\n'
	} >"$W/ws.json"
	nx apply -f "$W/ws.json" --tenant demo
	[ "$CODE" = 0 ] || { say "apply refused: $(say "$OUT" | head -2)"; exit 2; }
done
# Wait until every outcome has converged and no due time is registered.
n=0
until nx check outcomes && nx waits && [ -z "$OUT" ] && [ "$(nx decisions --from 1.0 --tenant demo --controller controller:outcomes --count; say "$OUT")" -ge "$N" ]; do
	n=$((n + 1)); [ $n -gt 600 ] && { say "the $N workloads did not come to rest in 120 s: waits: $(nx waits; say "$OUT" | head -2)"; exit 2; }
	sleep 0.2
done
sleep 2
I0=$(fig controller_invocations); R0=$(fig controller_store_reads); L0=$(last)
P0=$(grep -c . "$B.f/log" 2>/dev/null)
sleep "$SECS"
I1=$(fig controller_invocations); R1=$(fig controller_store_reads); L1=$(last)
nx waits; WN=$(say "$OUT" | grep -c .)
note "$N workloads ready on one node, $SECS s: invocations $I0 -> $I1, store reads by controllers $R0 -> $R1, last index $L0 -> $L1, due times registered $WN"
[ "$I0" = "$I1" ] && [ "$R0" = "$R1" ] && held "at rest with $N workloads no controller is invoked and none reads the store for $SECS s" || bad "at rest with $N workloads: invocations $I0 -> $I1, store reads $R0 -> $R1 in $SECS s"
[ "$L0" = "$L1" ] && held "the last index did not move" || note "the last index moved $L0 -> $L1 (the sessions controller and the timed loops are not on the runtime)"
audit; ok "$CODE" "the audit scan decides nothing" "$(say "$OUT" | grep C0102 | head -1 | cut -c1-200)"
note "the scan: $(say "$OUT" | tr '\n' ';' | cut -c1-240)"
stopfake; stop
summary
