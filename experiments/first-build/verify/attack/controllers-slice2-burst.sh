#!/bin/bash
# The controller model, slice 2, the plan's attack 4 and ADR 0030's scenario "a burst of
# 1,000 changes to one workload". One workload's env is changed N times, one changeset
# after another, as fast as the tool applies them. Several triggers for one object before a
# controller runs make one invocation, so the restarts should be far fewer than N; the
# workload must end at the last revision's placement, converged, and a scan must decide
# nothing.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-burst.sh
#   N=1000 ...
. "$(dirname "$0")/controllers-slice2-common.sh"
N=${N:-1000}
B=$W/u
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
cs demo "$(P workload hot "{$IMG, \"env\": {\"V\": \"0\"}}")"
waitconv hot demo || { say "hot never converged"; exit 2; }
L0=$(last); I0=$(fig invoked_instances); T0=$(fig controller_invocations)
t0=$(date +%s)
i=1; refused=0
while [ $i -le "$N" ]; do
	printf '{"changes": [{"op": "put", "kind": "workload", "name": "hot", "fields": {"image": "docker.io/library/busybox:1.37", "env": {"V": "%s"}}}]}\n' "$i" >"$W/hot.json"
	nx apply -f "$W/hot.json" --tenant demo
	[ "$CODE" = 0 ] || refused=$((refused + 1))
	i=$((i + 1))
done
t1=$(date +%s)
CSL=$(changeset)
waitconv hot demo 90 && held "after $N changes the workload's outcome converges" || bad "after $N changes hot's outcome reads: $OUT"
nx get workload hot --tenant demo --field rev; REV=$OUT
nx view workload hot --tenant demo
G=$(nx view workload hot --tenant demo --field instance.generation; say "$OUT")
nx decisions --from "$L0" --tenant demo --workload hot --controller controller:instances
R=$(say "$OUT" | grep -c 'needs a new generation')
LASTR=$(say "$OUT" | grep 'needs a new generation' | tail -1 | sed 's/^[0-9.]* controller:instances workload hot: //' | cut -c1-90)
note "$N changes in $((t1 - t0)) s ($refused refused); hot is at revision $REV, generation $G; $R restart decisions; the last: $LASTR"
note "invocations of instances $I0 -> $(fig invoked_instances), of every controller $T0 -> $(fig controller_invocations); controller_retries $(fig controller_retries); entries $L0 -> $(last)"
o=$(outcome "$CSL"); case $o in converged*) held "the last changeset's outcome: $(say "$o" | cut -c1-60)" ;; *) bad "the last changeset's outcome: $o" ;; esac
case $LASTR in *"revision $REV "*|*"revision $REV"*) held "the last restart is for the last revision ($REV)" ;; *) bad "the last restart is not for revision $REV: $LASTR" ;; esac
[ "$R" -le "$N" ] && [ "$R" -ge 1 ] && held "$R restarts for $N changes" || bad "$R restarts for $N changes"
audit; ok "$CODE" "the audit scan decides nothing" "$(say "$OUT" | grep C0102 | head -1 | cut -c1-200)"
stopfake; stop
summary
