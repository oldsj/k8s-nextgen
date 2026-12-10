#!/bin/bash
# The controller model, slice 3, attacks 3 and 4: truth after a restart, and the memory lines.
# The plan's claim is that the answer is the same after kill -9 and a start, but for the read
# point. The build log names one answer that changes (diagnoses, with an open diagnosis).
# This script looks for others, and prints both answers for each.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-restart.sh
#
# R1. A progress deadline close by: a workload with no node, the server killed 3 s before
#     its deadline of 8 s. Is the due time explain names the same number after the start?
# R2. A workload placed and ready for less than the settle time (its outcome waits on a
#     report-form due time), and one not ready inside ready_within (its diagnosis waits on
#     one), killed with the node live and started with the node stopped.
# R3. A converged workload whose node has no session after the start: what does a person
#     read?
# R4. After the start every line marked as this run's memory is from this run.
. "$(dirname "$0")/controllers-slice3-common.sh"
due() { now "$1" | sed -n 's/^waiting until \([0-9][0-9]*\) ms on the running clock.*/\1/p' | head -1; }
B=$W/r
say "== R1: a progress deadline close by"
up "$B" --progress-deadline 8s || exit 2
tenant demo >/dev/null
cs demo "$(wlenv lonely 1)"
LON=$(idof workload lonely demo)
sleep 4
ex "$LON"; d0=$(due outcomes); l0=$(now outcomes | cut -c1-150)
kill9; up "$B" --progress-deadline 8s || exit 2
sleep 0.5
ex "$LON"; d1=$(due outcomes); l1=$(now outcomes | cut -c1-150)
note "before: $l0"; note "after:  $l1"
[ -n "$d0" ] && [ "$d0" = "$d1" ] && held "R1 the progress deadline is the same due time after the start ($d0 ms)" || bad "R1 the outcome's due time was $d0 ms before the kill and ${d1:-none} ms after the start: a restart inside the deadline moves it, and explain's answer with it"
say "== R2 and R3: answers that rest on a report"
node "$B.f" "slow=listen:9999"
cs demo "$(wlenv web 1)"
waitconv web demo 30
WEB=$(idof workload web demo)
cs demo "$(wlenv fresh 1)" '{"op": "put", "kind": "workload", "name": "slow", "fields": {"image": "docker.io/library/busybox:1.37", "ready_within": "300s", "ports": [{"port": 8080}]}}'
FR=$(idof workload fresh demo); SL=$(idof workload slow demo)
sleep 0.6
ex "$FR"; f0=$(now outcomes | cut -c1-170); nx waits; wf0=$(say "$OUT" | grep -c "controller:outcomes fresh .*report")
ex "$SL"; s0=$(now diagnoses | cut -c1-170)
ex "$WEB"; w0=$(answer); wr0=$(rest | cut -c1-100)
freeze; kill9
up "$B" --progress-deadline 8s || exit 2
sleep 1.5
ex "$FR"; f1=$(now outcomes | cut -c1-170); M=$(sect | grep "this run's memory: ")
ex "$SL"; s1=$(now diagnoses | cut -c1-170); M="$M
$(sect | grep "this run's memory: ")"
ex "$WEB"; w1=$(answer); wr1=$(rest | cut -c1-100); wi=$(now instances | cut -c1-170)
nx node n1 --field session; ses=$OUT
note "fresh, outcomes, before: $f0"; note "fresh, outcomes, after:  $f1"
[ "$f0" = "$f1" ] && held "R2 a workload ready for less than the settle time: outcomes answers the same" || bad "R2 outcomes for a workload ready for less than the settle time answers otherwise after the start, the node silent (above): the report-form wait is gone until the node reports"
note "slow, diagnoses, before: $s0"; note "slow, diagnoses, after:  $s1"
[ "$s0" = "$s1" ] && held "R2 a workload not ready inside ready_within: diagnoses answers the same" || bad "R2 diagnoses for a workload not ready inside ready_within answers otherwise after the start, the node silent (above)"
[ "$w0" = "$w1" ] && held "R3 a converged workload reads the same after the start: $wr1" || bad "R3 a converged workload's section changed: $(diff <(say "$w0") <(say "$w1") | grep '^[<>]' | cut -c1-200 | tr '\n' '|')"
note "R3 its node's session after the start: \"$(say "$ses" | head -1 | cut -c1-80)\"; instances says: $wi"
case "$wr1" in "at rest"*) note "R3 a person is told the workload is at rest and placed; nothing in the section says its node has had no session since the start" ;; esac
say "== R4: the memory lines after the start"
other=$(say "$M" | grep -v 'last invoked by the start of the control plane' | grep -v 'the due time registered for it is' | grep -v '^$')
[ -z "$other" ] && held "R4 after the start every memory line is an invocation by the start or a due time registered in this run ($(say "$M" | grep -c .) lines)" || bad "R4 a memory line after the start that this run cannot hold: $(say "$other" | head -3 | cut -c1-200 | tr '\n' '|')"
thaw; stopfake; stop
summary
