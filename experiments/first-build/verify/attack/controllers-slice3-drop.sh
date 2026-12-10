#!/bin/bash
# The controller model, slice 3, attack 8: the record drop. When an object reads as retired
# and nothing is pending for it, the runtime drops its record, its due time, the observations
# it read and its last failure; status counts the records as controller_records.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-drop.sh
#   N=5000 ...   # how many objects
#
# D1. N objects of a person's kind are made and retired: controller_records returns to what
#     it was, with no due time and no failure held, and the audit scan decides nothing.
# D2. A retired object triggered again: a workload on a node is deleted, and its delete's
#     outcome converges after its tombstone. Its record does not come back to stay, the
#     outcome converges, and explain of the retired object adds no record.
# D3. A workload whose controller failed (a test fault) is retired: the failure held for it
#     goes with its record.
. "$(dirname "$0")/controllers-slice3-common.sh"
X=$ROOT/examples/controllers
N=${N:-5000}
B=$W/d
upf "instances:undeclared-read:bad" "$B" || exit 2
tenant demo >/dev/null
nx apply -f "$X/kind-note.json" --tenant demo
node "$B.f" ""
cs demo "$(wlenv keep 1)"; waitconv keep demo
sleep 1
R0=$(fig controller_records); M0=$(rss)
say "== D2: a retired object triggered again"
cs demo "$(wlenv gone 1)"; waitconv gone demo
G=$(idof workload gone demo)
nx delete workload gone --tenant demo; C=$(changeset)
waitstate "$G" retired 20 || note "gone is $(state "$G")"
n=0; until case $(outcome "$C") in converged*) true ;; *) false ;; esac || [ $n -gt 100 ]; do n=$((n + 1)); sleep 0.1; done
sleep 1
R1=$(fig controller_records)
case $(outcome "$C") in converged*) conv=1 ;; *) conv=0 ;; esac
[ "$conv" = 1 ] && [ "$R1" = "$R0" ] && held "D2 the delete's outcome converged after the tombstone and controller_records is back at $R0" || bad "D2 the delete's outcome is $(outcome "$C"); controller_records $R0 before the workload, $R1 after it retired"
ex "$G"; note "explain of the retired workload: exit $CODE: $(rest | cut -c1-110); instances: $(now instances | cut -c1-80); outcomes: $(now outcomes | cut -c1-100)"
for i in 1 2 3 4 5; do ex "$G"; done
R2=$(fig controller_records); [ "$R2" = "$R0" ] && held "D2 explain of a retired object adds no record ($R2)" || bad "D2 after explain of a retired object controller_records is $R2, not $R0"
say "== D3: a failure held for an object that retires"
cs demo "$(wlenv bad 1)"
BD=$(idof workload bad demo); sleep 1
F0=$(fig controller_failures_held)
ex "$BD"; note "bad: $(mem instances | grep failed | cut -c1-140)"
nx delete workload bad --tenant demo; waitstate "$BD" retired 20 || note "bad is $(state "$BD")"
sleep 1
F1=$(fig controller_failures_held); R3=$(fig controller_records)
[ "$F0" = 1 ] && [ "$F1" = 0 ] && [ "$R3" = "$R0" ] && held "D3 the failure held for bad went with its record (failures held $F0 -> $F1, records $R3)" || bad "D3 failures held $F0 -> $F1 and records $R0 -> $R3 after bad retired"
say "== D1: $N objects made and retired"
made=0; n=0
while [ "$made" -lt "$N" ] && [ $n -lt 40 ]; do
	n=$((n + 1))
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 16 --duration 4s --prefix "m$n" --dir "$D" >"$W/load.out" 2>&1
	c=$(sed -n 's/^committed //p' "$W/load.out"); [ -n "$c" ] || { say "load failed: $(head -2 "$W/load.out")"; exit 2; }
	made=$((made + c))
done
sleep 2
RL=$(fig controller_records); ML=$(rss)
: >"$W/names"
for t in $(sqlite3 "file:$D/state.db?mode=ro" "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'k\_%' ESCAPE '\';"); do
	sqlite3 "file:$D/state.db?mode=ro" "SELECT name FROM $t WHERE name GLOB 'm[0-9]*-[0-9]*-[0-9]*' AND state = 0;" >>"$W/names" 2>/dev/null
done
sort -u -o "$W/names" "$W/names"
split -l 250 "$W/names" "$W/del."
for f in "$W"/del.*; do
	{ printf '{"changes": ['; awk 'NR > 1 {printf ","} {printf "{\"op\": \"delete\", \"kind\": \"note\", \"name\": \"%s\"}", $1}' "$f"; printf ']}\n'; } >"$f.json"
	nx apply -f "$f.json" --tenant demo
done
n=0; until [ "$(fig controller_records)" -le "$R0" ] || [ $n -gt 300 ]; do n=$((n + 1)); sleep 0.2; done
sleep 1
RE=$(fig controller_records); ME=$(rss)
note "$made notes ($(wc -l <"$W/names" | tr -d ' ') names): controller_records $R0 before, $RL with them live, $RE once retired; resident memory $M0, $ML, $ME MiB; controller_waits $(fig controller_waits)"
[ "$RL" -ge $((R0 + made)) ] && [ "$RE" = "$R0" ] && held "D1 controller_records went from $R0 to $RL and back to $RE" || bad "D1 controller_records: $R0 before, $RL with $made objects live, $RE once they retired"
audit; ok "$CODE" "D1 the audit scan after decides nothing" "$(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-200)"
stopfake; stop
summary
