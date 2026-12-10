#!/bin/bash
# The controller model, slice 3, attacks 1 and 4, the edges: explain while the control plane
# restarts, while the feed is slow but not stopped, on objects being retired at that moment,
# and what the memory lines say then.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-edges.sh
#
# E1. A failure that should clear: instances' first invocation for c proposes a row it did
#     not declare (a test fault, once). After a change to c invokes it again and it
#     succeeds, is the failure gone from c's section and from status?
# E2. The note that says a trigger was missed: instances' change triggers for a are dropped
#     (a test fault), so a second revision of a does not invoke it. Explain says it would decide and that no invocation is pending; the
#     audit scan then makes the decision; explain after it.
# E3. The feed slow, not stopped (the test fault stall-feed): a workload applied behind the
#     stall. What does its section say, and does anything in it name the feed?
# E4. Explain across kill -9 and a start, in a loop: every answer is an error or a whole
#     section; the first whole section after each start is printed.
# E5. Explain of objects while they retire: 200 notes deleted in one changeset while four
#     clients explain each by identity.
. "$(dirname "$0")/controllers-slice3-common.sh"
X=$ROOT/examples/controllers
B=$W/e
upf "runtime:stall-feed:stallmark:8,instances:undeclared-write:c,instances:drop-changes:a" "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
cs demo "$(wlenv ok 1)"; waitconv ok demo
say "== E1: a failure that should clear"
cs demo "$(wlenv c 1)"; CID=$(idof workload c demo); sleep 1
ex "$CID"; f0=$(mem instances | grep -c 'its last invocation failed'); note "c: $(mem instances | grep failed | cut -c1-150); $(rest | cut -c1-80)"
cs demo "$(wlenv c 2)"; sleep 2
ex "$CID"; f1=$(mem instances | grep -c 'its last invocation failed')
[ "$f0" = 1 ] && [ "$f1" = 0 ] && [ "$(fig controller_failures_held)" = 0 ] && held "E1 after an invocation that succeeded the failure is gone from the section and from status" || bad "E1 failure lines $f0 -> $f1; controller_failures_held $(fig controller_failures_held): $(mem instances | cut -c1-200 | tr '\n' '|')"
say "== E2: the note that says a trigger was missed"
cs demo "$(wlenv a 1)"; AID=$(idof workload a demo); waitconv a demo
# The first change to a new object is not dropped (the runtime does not know its name yet);
# the change to its env is.
cs demo "$(wlenv a 2)"; sleep 1
ex "$AID"; note "a: instances: $(now instances | head -1 | cut -c1-120)"; note "a: $(mem instances | grep -E 'missed|pending' | cut -c1-200)"
case $(now instances)$(mem instances) in *"it would decide"*"a trigger was missed"*) held "E2 with its trigger dropped, explain says instances would decide and that a trigger was missed if that stays so" ;; *) bad "E2 explain does not say a trigger was missed: $(ctl instances | cut -c1-200 | tr '\n' '|')" ;; esac
audit; note "audit: exit $CODE: $(say "$OUT" | grep C0102 | head -1 | cut -c1-160)"
sleep 1
ex "$AID"
case $(mem instances) in *"a trigger was missed"*) bad "E2 after the audit scan made the decision the note is still there: $(mem instances | cut -c1-200 | tr '\n' '|')" ;; *) held "E2 after the audit scan made the decision the note is gone; last decision: $(ctl instances | grep 'from the store' | cut -c1-120)" ;; esac
note "a, last invoked: $(mem instances | grep 'last invoked' | cut -c1-140)"
say "== E3: the feed slow, not stopped"
cs demo "$(wlenv stallmark 1)"
cs demo "$(wlenv late 1)"; LID=$(idof workload late demo)
sleep 1.5
ex "$LID"; L=$OUT
note "late, applied behind a stalled feed: $(rest | cut -c1-140)"
note "late: instances: $(now instances | head -1 | cut -c1-110)"; note "late: $(mem instances | cut -c1-220 | tr '\n' '|')"
note "lines of the section that name the feed: $(say "$L" | grep -c 'feed')"
LM=$(mem instances)
nx status --field feed_stopped; note "status --field feed_stopped: exit $CODE"
case $LM in *"a trigger was missed"*) case $L in *"the change feed"*) held "E3 the section says the feed is behind" ;; *) bad "E3 while the feed is slow and not stopped, explain of an object behind it says \"If that stays so, a trigger was missed: nextgen audit finds it\" and no line names the feed; the trigger is not missed, the feed has not handed it over" ;; esac ;; *) note "E3 no missed-trigger note: $(say "$LM" | cut -c1-160)" ;; esac
for i in 1 2 3 4 5 6 7 8 9; do cs demo "$(wlenv ok $((i + 1)))"; done
waitview 20 1 view workload late --tenant demo --field instance.generation && held "E3 once the feed moved, late was placed" || bad "E3 late is not placed 20 s after the stall ended"
stopfake; kill9
say "== E4: explain across kill -9 and a start"
B=$W/e4
up "$B" || exit 2
tenant demo >/dev/null
nx apply -f "$X/kind-note.json" --tenant demo
node "$B.f" "crash=exit:1"
cs demo "$(wlenv web 1)" "$(wlenv crash 1)"; waitconv web demo
WEB=$(idof workload web demo); CR=$(idof workload crash demo)
ADDR=$(cat "$D/nextgen.addr")
nx decisions --from 1.0 --target "$WEB" --count; n0=$OUT
( i=0; while [ ! -f "$W/e4.stop" ]; do i=$((i + 1)); NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$WEB" --dir "$D" >"$W/e4.$i.out" 2>&1; echo $? >"$W/e4.$i.code"; done ) &
LP=$!
for k in 1 2 3; do sleep 1.5; kill9; up "$B" --listen "$ADDR" || exit 2; done
sleep 2; touch "$W/e4.stop"; wait $LP
whole=0; err=0; part=0; nosec=0
for f in "$W"/e4.*.out; do
	if grep -q 'controllers, in the order they run' "$f"; then
		if grep -q '^      controller:retirement' "$f" && grep -Eq '^      (at rest|not at rest)' "$f"; then whole=$((whole + 1)); else part=$((part + 1)); cp "$f" "$W/e4.part"; fi
	elif [ "$(cat "${f%.out}.code")" != 0 ]; then err=$((err + 1))
	else nosec=$((nosec + 1)); cp "$f" "$W/e4.nosec"; fi
done
note "explains across three kills: $whole whole sections, $err errors, $part cut short, $nosec that exited 0 with no controllers section"
[ "$part" = 0 ] && held "E4 no explain printed a section cut short" || bad "E4 $part explains printed a section cut short: $(tail -3 "$W/e4.part" | cut -c1-160 | tr '\n' '|')"
[ "$nosec" = 0 ] && held "E4 no explain exited 0 without the section" || bad "E4 $nosec explains just after a start exited 0 and printed no controllers section at all, with no line saying why: $(tail -2 "$W/e4.nosec" | cut -c1-160 | tr '\n' '|')"
grep -l 'a trigger was missed' "$W"/e4.*.out 2>/dev/null | head -1 | while read -r f; do note "E4 just after a start a section said: $(grep 'a trigger was missed' "$f" | head -1 | sed 's/^ *//' | cut -c1-200)"; done
nx decisions --from 1.0 --target "$WEB" --count; [ "$OUT" = "$n0" ] && held "E4 the decisions about web are the same $n0 after the three restarts under explain" || bad "E4 decisions about web $n0 -> $OUT"
rm -f "$W"/e4.*.out "$W"/e4.*.code "$W/e4.stop"
say "== E5: explain of objects while they retire"
NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" load --tenant demo --kind note --concurrency 8 --duration 2s --prefix e5 --dir "$D" >"$W/load.out" 2>&1
: >"$W/names"
for t in $(sqlite3 "file:$D/state.db?mode=ro" "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'k\_%' ESCAPE '\';"); do
	sqlite3 "file:$D/state.db?mode=ro" "SELECT name FROM $t WHERE name GLOB 'e5-[0-9]*-[0-9]*' AND state = 0 LIMIT 200;" >>"$W/names" 2>/dev/null
done
sort -u "$W/names" | head -200 >"$W/names.u"; mv "$W/names.u" "$W/names"
: >"$W/ids"; while read -r nm; do idof note "$nm" demo >>"$W/ids"; done <"$W/names"
R0=$(fig controller_records)
{ printf '{"changes": ['; awk 'NR > 1 {printf ","} {printf "{\"op\": \"delete\", \"kind\": \"note\", \"name\": \"%s\"}", $1}' "$W/names"; printf ']}\n'; } >"$W/del.json"
for c in 1 2 3 4; do ( while read -r id; do NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$id" --dir "$D" 2>&1 | grep -E '^      (at rest|not at rest)|^error|not found' | head -1 | cut -c1-60; done <"$W/ids" >"$W/e5.$c" ) & EP="${EP:-} $!"; done
nx apply -f "$W/del.json" --tenant demo; dc=$CODE; [ "$dc" = 0 ] || note "the delete was refused: $(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-200)"
wait $EP
sleep 2
note "$(wc -l <"$W/ids" | tr -d ' ') notes deleted (exit $dc) under four explain loops; what the explains read: $(cat "$W"/e5.[1-4] | sed -E 's/[0-9]+ ms/T ms/g' | sort | uniq -c | sort -rn | head -5 | tr -s ' ' | tr '\n' ';' | cut -c1-420)"
R1=$(fig controller_records)
[ "$R1" -le "$R0" ] && held "E5 controller_records $R0 before the deletes, $R1 after: explain of a retiring object left no record" || bad "E5 controller_records $R0 before the deletes and $R1 after"
audit; ok "$CODE" "E5 the audit scan after decides nothing" "$(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-200)"
stopfake; stop
summary
