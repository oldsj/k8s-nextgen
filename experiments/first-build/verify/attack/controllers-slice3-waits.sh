#!/bin/bash
# The controller model, slice 3, attack 2: a wait whose named read does not end it. For a
# line "the wait ends with a change to X" or "The due time ends the wait", this script makes
# exactly that change, or lets that time pass, and looks at whether the controller was
# invoked for the object and the wait ended, and at the cause of the decision that followed.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-waits.sh
#   W5=1 ...   # end W4's wait with `node remove` in place of the node continuing
#
# W1. node.session: a workload with no node; a node opens a session.
# W2. the due time of outcome (entry form): the progress deadline passes with no node.
# W3. the due time of instance.due_ms (field form): a backoff passes.
# W4. instance.execution, instance.state, the state of an object of any kind, the state of a
#     workload: a retiring workload on a stopped node, and the retiring volume it mounts; the
#     node continues.
# W5. `node remove`, which the instances line names in words only: it ends the same wait.
# W6. A due time of the report form (workload.ready_within), with the node silent: does the
#     time explain names stay the time registered, and does the answer stay the wait that the
#     runtime registered? A report goes stale with time alone, and no trigger says so.
. "$(dirname "$0")/controllers-slice3-common.sh"
X=$ROOT/examples/controllers
B=$W/w
up "$B" --progress-deadline 8s || exit 2
tenant demo >/dev/null
cs demo "$(wlenv lonely 1)"
LON=$(idof workload lonely demo)
sleep 1
ex "$LON"
T=$(now outcomes | sed -n 's/^waiting until \([0-9][0-9]*\) ms on the running clock.*/\1/p')
say "== W2: the progress deadline, with no node"
note "outcomes: $(now outcomes | cut -c1-200)"
waitview 20 failed view workload lonely --tenant demo --field outcome.state
nx decisions --from 1.0 --target "$LON" --cause
case $OUT in *"cause: the due time of outcome (entry), $T ms on the running clock"*) held "W2 the outcome failed by a decision whose cause is the due time explain named, $T ms" ;; *) bad "W2 explain named $T ms; the decision's cause: $(say "$OUT" | grep cause: | head -2 | cut -c1-200)" ;; esac
ex "$LON"
note "after it: outcomes: $(now outcomes | cut -c1-160)"
say "== W1: node.session"
ex "$LON"; s0=$(seq_ instances)
case $(now instances) in *"the wait ends with a change to node.session"*) ;; *) note "instances does not wait on node.session: $(now instances | cut -c1-200)" ;; esac
node "$B.f" "crash=exit:1,slow=listen:9999"
waitview 20 1 view workload lonely --tenant demo --field instance.generation
ex "$LON"; s1=$(seq_ instances)
nx decisions --from 1.0 --target "$LON" --cause
c=$(say "$OUT" | grep -A1 'first placement' | grep cause: | sed 's/^ *//')
case $c in *"node.session"*|*"node_session"*) held "W1 a node's session ended the wait: instances invocation $s0 -> $s1; $c" ;; *) bad "W1 the placement's cause is not the node's session: $c" ;; esac
say "== W3: a backoff"
cs demo "$(wlenv crash 1)"
CR=$(idof workload crash demo)
n=0; DUE=""
while [ $n -lt 300 ]; do
	ex "$CR"
	DUE=$(now instances | sed -n 's/^waiting until \([0-9][0-9]*\) ms on the running clock, in \([0-9][0-9]*\) ms (the due time of instance.due_ms, field form).*/\1 \2/p')
	[ -n "$DUE" ] && [ "${DUE#* }" -ge 3000 ] && break
	n=$((n + 1)); sleep 0.1
done
note "instances: $(now instances | cut -c1-200)"
sleep $((${DUE#* } / 1000 + 2))
nx decisions --from 1.0 --target "$CR" --cause
case $OUT in *"cause: the due time of instance.due_ms (field), ${DUE% *} ms on the running clock"*) held "W3 the restart's cause is the due time explain named, ${DUE% *} ms" ;; *) bad "W3 explain named ${DUE% *} ms and no decision has that cause: $(say "$OUT" | grep 'cause: the due' | tail -2 | cut -c1-200)" ;; esac
say "== W6: a due time of the report form, with the node silent"
cs demo '{"op": "put", "kind": "workload", "name": "slow", "fields": {"image": "docker.io/library/busybox:1.37", "ready_within": "300s", "ports": [{"port": 8080}]}}'
SL=$(idof workload slow demo)
sleep 3
freeze
sleep 1
ex "$SL"; n0=$(now diagnoses); r0=$(mem diagnoses | sed -n 's/^the due time registered for it is \([0-9][0-9]*\) ms.*/\1/p')
e0=$(say "$n0" | sed -n 's/^waiting until \([0-9][0-9]*\) ms.*/\1/p')
note "slow, the node just stopped: diagnoses: $(say "$n0" | cut -c1-150)"
note "registered: ${r0:-none} ms; evaluated: ${e0:-none} ms"
[ -n "$e0" ] && [ "$e0" = "$r0" ] && held "W6 the due time explain evaluates for a report-form wait is the one registered" || bad "W6 explain evaluates the report-form due time as ${e0:-none} ms; the one registered, which waits lists, is ${r0:-none} ms"
sleep 3
ex "$SL"; n1=$(now diagnoses); r1=$(mem diagnoses | sed -n 's/^the due time registered for it is \([0-9][0-9]*\) ms.*/\1/p'); s1=$(seq_ diagnoses)
note "3 s later, no report and no trigger since: diagnoses: $(say "$n1" | cut -c1-150); registered: ${r1:-none} ms; $(rest | cut -c1-120)"
case $n1 in "waiting until"*) held "W6 with the node silent for 3 s the answer is still the wait that is registered" ;; *) bad "W6 with the node silent for 3 s, and no invocation since, diagnoses evaluates to \"$(say "$n1" | cut -c1-80)\" while its due time of ${r1:-none} ms is still registered and listed by waits: the function's answer changed with time alone, which is neither a declared read nor a due time" ;; esac
thaw
say "== W4 and W5: a held retirement"
nx apply -f "$X/pg.json" --tenant demo
waitconv pg demo
PG=$(idof workload pg demo); DB=$(idof volume db demo)
freeze
nx delete workload pg --tenant demo
nx delete volume db --tenant demo
sleep 1
ex "$PG"; note "pg: retirement: $(now retirement | cut -c1-200)"; note "pg: instances: $(now instances | cut -c1-200)"
ex "$DB"; note "db: retirement: $(now retirement | cut -c1-200)"; note "db: instances: $(now instances | cut -c1-200)"
if [ "${W5:-0}" = 1 ]; then
	"$NEXTGEN" token remove --file "$TOK" --node n1 >/dev/null 2>&1
	nx node remove n1; note "node remove n1: exit $CODE: $(say "$OUT" | head -1 | cut -c1-120)"
else
	thaw
fi
waitstate "$PG" retired 20 && waitstate "$DB" retired 20
r=$?
nx decisions --from 1.0 --target "$PG" --cause; P=$OUT
nx decisions --from 1.0 --target "$DB" --cause; Dd=$OUT
c1=$(say "$P" | grep -A1 'controller:instances.*stopped' | grep cause: | tail -1 | sed 's/^ *//')
c2=$(say "$P" | grep -A1 'controller:retirement' | grep cause: | tail -1 | sed 's/^ *//')
c3=$(say "$Dd" | grep -A1 'controller:retirement' | grep cause: | tail -1 | sed 's/^ *//')
c4=$(say "$Dd" | grep -A1 'controller:instances' | grep cause: | tail -1 | sed 's/^ *//')
note "pg stopped by instances: $c1"; note "pg retired by retirement: $c2"; note "db retired by retirement: $c3"; note "db set aside by instances: $c4"
[ $r = 0 ] && held "W4 pg and db retired once the node ${W5:+was removed or }continued" || bad "W4 pg is $(state "$PG") and db is $(state "$DB") 20 s after"
if [ "${W5:-0}" = 1 ]; then
	case $c1 in *"instance.execution"*) held "W5 node remove ended the wait as a report of instance.execution" ;; *) note "W5 the wait explain said ends with a change to instance.execution was ended by: $c1" ;; esac
else
	case $c1 in *"a report of instance.execution"*) held "W4 instances' wait on instance.execution ended with that report" ;; *) bad "W4 instances named instance.execution; the cause: $c1" ;; esac
fi
case $c2 in *"to instance pg/0"*) held "W4 retirement's wait on instance.state ended with a change to instance pg/0" ;; *) bad "W4 retirement named instance.state for pg; the cause: $c2" ;; esac
case $c3 in *"to workload pg"*|*"$PG"*) held "W4 db's retirement, waiting on the state of an object of any kind, ended with the change to pg" ;; *"to volume_node db"*) held "W4 db's retirement named two waits, the retiring pg and volume_node.state; the last to end, a change to volume_node db, is its decision's cause" ;; *) bad "W4 db's retirement named the state of any object; the cause: $c3" ;; esac
stopfake; audit; note "audit: exit $CODE"
stop
summary
