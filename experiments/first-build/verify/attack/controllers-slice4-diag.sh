#!/bin/bash
# The controller model, slice 4, attack 6: the diagnoses controller's wait for a generation
# that runs the revision (the guard is derive.Runs, not revision equality).
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice4-diag.sh
#
# D1. A new revision whose generation never starts: controller:instances fails for the
#     workload (the test fault undeclared-read), so diagnoses waits with no due time. The
#     server runs with --progress-deadline 8s. What is a person shown before the deadline,
#     and what does the outcome at the deadline say?
# D2. A rollback while the new revision is starting: a crash loop at revision 1.1, then
#     revision 1.2 and at once revision 1.3 with the content of 1.1. No diagnosis may name a
#     revision that no generation has run.
# D3. As D1, and the cause is this slice: the restart for the new revision is held by the
#     decision budget (the loop fault). What does the diagnoses controller say meanwhile?
. "$(dirname "$0")/controllers-slice4-common.sh"
crashwl() { printf '{"op": "put", "kind": "workload", "name": "%s", "fields": {%s, "env": {"V": "%s"}, "ready_within": "%s"}}' "$1" "$IMG" "$2" "${3:-10s}"; }
waitdiag() { waitview "${2:-30}" 1.1 view workload "$1" --tenant demo --field diagnosis.target_rev; }
person() { # person TAG NAME ID CHANGESET
	nx view workload "$2" --tenant demo
	note "$1 view workload $2: $(say "$OUT" | grep -E '^  (outcome|diagnosis|instance|ready) ' | tr '\n' '|' | cut -c1-700)"
	note "$1 the changeset's outcome: $(outcome "$4" | tr '\n' ' ' | cut -c1-300)"
	ex "$3"
	note "$1 explain: $(rest | cut -c1-200)"
	note "$1 explain, instances: $(now instances | head -1 | cut -c1-160); $(mem instances | grep failed | cut -c1-160)"
	note "$1 explain, diagnoses: $(now diagnoses | head -1 | cut -c1-300)"
	note "$1 explain, outcomes: $(now outcomes | head -1 | cut -c1-200)"
}
say "== D1: a new revision whose generation never starts"
B=$W/d1
up "$B" --progress-deadline 8s || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
node "$B.f" "crash=exit:1,rb=exit:1"
cs demo "$(crashwl crash 1)"
waitdiag crash 30 || note "D1 crash has no diagnosis for 1.1"
CID=$(idof workload crash demo)
kill9
upf "instances:undeclared-read:crash" "$B" --progress-deadline 8s --listen "$ADDR" || exit 2
sleep 2
cs demo "$(crashwl crash 2)"
CS=$(changeset)
sleep 2
person "D1 2 s after revision 1.2" crash "$CID" "$CS"
sleep 10
person "D1 12 s after revision 1.2, past the progress deadline" crash "$CID" "$CS"
nx view workload crash --tenant demo --field diagnosis.target_rev; TR=$OUT
nx decisions --from 1.0 --tenant demo --workload crash
if say "$OUT" | grep -q 'revision 1.2 needs a new generation'; then
	notrun "D1: a generation of revision 1.2 was started; the fault did not stop controller:instances"
elif [ "$TR" = 1.2 ]; then
	bad "D1 the open diagnosis names revision 1.2, which no generation has run"
else
	held "D1 no diagnosis names revision 1.2 while no generation of it runs (the open diagnosis names revision ${TR:-none})"
fi
case $(outcome "$CS") in
*"no generation"* | *"controller:instances"* | *"not started"* | *"C0101"*) held "D1 the outcome at the progress deadline says that revision 1.2 was never started: $(outcome "$CS" | tr '\n' ' ' | cut -c1-200)" ;;
*) bad "D1 the outcome at the progress deadline does not say that revision 1.2 never ran: $(outcome "$CS" | tr '\n' ' ' | cut -c1-300)" ;;
esac
stopfake; kill9

say "== D2: a rollback while the new revision is starting"
B=$W/d2
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" "crash=exit:1,rb=exit:1"
cs demo "$(crashwl rb 1)"
waitdiag rb 30 || note "D2 rb has no diagnosis for 1.1"
RID=$(idof workload rb demo)
cs demo "$(crashwl rb 2)"
cs demo "$(crashwl rb 1)"
sleep 6
nx decisions --from 1.0 --tenant demo --workload rb
say "$OUT" | grep -E 'needs a new generation|replaces|opens|ends' | cut -c1-170 | while read -r l; do note "D2: $l"; done
g2=$(say "$OUT" | grep -n 'revision 1.2 needs a new generation' | head -1 | cut -d: -f1)
g3=$(say "$OUT" | grep -n 'revision 1.3 needs a new generation' | head -1 | cut -d: -f1)
nx view workload rb --tenant demo --field diagnosis.target_rev; TR=$OUT
nx view workload rb --tenant demo; note "D2 view: $(say "$OUT" | grep -E '^  (outcome|diagnosis|instance) ' | tr '\n' '|' | cut -c1-500)"
if [ "$TR" = 1.2 ]; then
	bad "D2 the open diagnosis names revision 1.2 after the rollback to the content of 1.1"
elif [ "$TR" = 1.3 ] && [ -z "$g3" ] && [ -n "$g2" ]; then
	bad "D2 the open diagnosis names revision 1.3, a generation of revision 1.2 was started (decision line $g2) and none of revision 1.3"
else
	held "D2 after the rollback the open diagnosis names revision ${TR:-none}; generations started for 1.2 at line ${g2:-none}, for 1.3 at line ${g3:-none}"
fi
audit; ok "$CODE" "D2 the audit scan decides nothing" "$(say "$OUT" | grep C0102 | head -1 | cut -c1-200)"
stopfake; kill9

say "== D3: the restart for the new revision is held by the decision budget"
B=$W/d3
upf instances:loop:loop "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
nx apply -f "$(wl4 loop 0)" --tenant demo
LID=$(idof workload loop demo)
sleep 2
nx apply -f "$(wl4 loop 1)" --tenant demo
CS=$(changeset)
n=0; until ex "$LID" && now instances | grep -q 'The decision held: loop/0: revision 1.2 needs a new generation'; do n=$((n + 1)); [ $n -gt 30 ] && break; sleep 0.05; done
d=$(now diagnoses | head -1)
case $d in
*"waiting for controller:instances to start a generation"*"held"*) held "D3 while the restart is held, diagnoses says it waits for controller:instances and that the restart is held: $(say "$d" | cut -c1-260)" ;;
*"waiting for controller:instances to start a generation"*) note "D3 while the restart is held, diagnoses says only that it waits for controller:instances, with no due time; the hold and its end are on the instances controller's lines: $(say "$d" | cut -c1-300)" ;;
*) note "D3 diagnoses: $(say "$d" | cut -c1-300); instances: $(now instances | cut -c1-160)" ;;
esac
stopfake; kill9
summary
