#!/bin/bash
# The controller model, slice 3, attack 6: cost and bounds. Explain finds a controller's last
# decision about an object by reading every decision of that controller about it, a thousand
# at a time, inside its one view of the store.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-cost.sh
#   FIRST=3000 SECOND=5500 COST_SCALE=20000 OBJECTS=2000 ...
#   NEXTGEN_BASE=/path/to/a/binary/built/at/the/commit/before ...   # C1b is asked of it too
#
# C1a. A workload that exits on start is left to restart at a high time scale until FIRST
#      decisions are stored about it (about 70 a second here; 50,000 would take the crash
#      loop about 12 minutes of load, more than this run is allowed). Explain of it is timed,
#      alone and from 20 clients at once for 10 s, beside the time `get` of another object and
#      an apply take meanwhile, and the server's resident memory.
# C1b. The loop goes on to SECOND decisions. A read of the store has a budget of 10,000 rows,
#      and explain reads every decision about the object more than once inside one read:
#      does explain --id still answer, in the same run and after kill -9 and a start?
# C2.  OBJECTS objects of a person's kind, each explained once, from 20 clients at once.
. "$(dirname "$0")/controllers-slice3-common.sh"
X=$ROOT/examples/controllers
FIRST=${FIRST:-3000}; SECOND=${SECOND:-5500}; SCALE=${COST_SCALE:-20000}; OBJECTS=${OBJECTS:-2000}
ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
# timed ARGS...: run nx ARGS; prints the milliseconds, and "!" after them if it failed.
timed() { local t0; t0=$(ms); nx "$@"; say "$(($(ms) - t0))$([ "$CODE" = 0 ] || say '!')"; }
count() { nx decisions --from 1.0 --target "$CR" --count; say "$OUT"; }
grow() { local n=0; thaw; until [ "$(count)" -ge "$1" ] || [ $n -gt 170 ]; do n=$((n + 1)); sleep 1; done; freeze; sleep 1; }
B=$W/c
up "$B" --progress-deadline 100000s || exit 2
ADDR=$(cat "$D/nextgen.addr")
tenant demo >/dev/null
nx apply -f "$X/kind-note.json" --tenant demo
node "$B.f" "crash=exit:1"
cs demo "$(wlenv calm 1)" "$(wlenv crash 1)"
CR=$(idof workload crash demo); CALM=$(idof workload calm demo)
sleep 3
say "== C1a: explain of a workload with $FIRST decisions"
n0=$(count); e0=$(timed explain --id "$CR")
note "at $n0 decisions about crash: explain takes $e0 ms; get of another object $(timed get --id "$CALM") ms; resident memory $(rss) MiB"
grow "$FIRST"
n1=$(count); M1=$(rss)
e1=$(timed explain --id "$CR"); e2=$(timed explain --id "$CR"); g1=$(timed get --id "$CALM")
note "at $n1 decisions, the node stopped: explain takes $e1 ms, then $e2 ms (\"!\" marks a failure); get of another object $g1 ms; resident memory $M1 MiB"
case $e2 in *!) ;; *) [ "$n1" -gt "$n0" ] && note "that is about $(( (e2 - ${e0%!}) * 1000 / (n1 - n0) )) microseconds for each stored decision" ;; esac
for c in $(seq 1 20); do ( while [ ! -f "$W/c.stop" ]; do NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$CR" --dir "$D" >/dev/null 2>"$W/c.err.$c" && echo >>"$W/c.n.$c" || echo >>"$W/c.f.$c"; done ) & CP="${CP:-} $!"; done
sleep 2
gs=""; for i in 1 2 3 4 5; do gs="$gs $(timed get --id "$CALM")"; sleep 0.5; done
a0=$(ms); cs demo "$(wlenv calm 2)"; a1=$(ms)
waitview 20 2 view workload calm --tenant demo --field instance.generation; a2=$(ms)
sleep 3
touch "$W/c.stop"; wait $CP; rm -f "$W/c.stop"
M2=$(rss)
nans=$(cat "$W"/c.n.* 2>/dev/null | wc -l | tr -d ' '); nfail=$(cat "$W"/c.f.* 2>/dev/null | wc -l | tr -d ' ')
note "20 clients for about 10 s: $nans explains answered, $nfail failed; get of another object meanwhile:$gs ms (alone: $g1 ms); an apply took $((a1 - a0)) ms"
note "the instances controller's decision for that apply (the node is stopped, so by the change alone) came $((a2 - a1)) ms after it; resident memory $M2 MiB (was $M1)"
[ "$nfail" = 0 ] && held "C1a every explain of the 20 clients answered" || bad "C1a $nfail explains of a workload with $n1 decisions failed when 20 clients asked at once, $nans answered: $(cat "$W"/c.err.* 2>/dev/null | sort | uniq -c | sort -rn | head -1 | cut -c1-120)"
[ $((a2 - a1)) -lt 5000 ] && held "C1a beside 20 explain loops of a workload with $n1 decisions, a controller decided within $((a2 - a1)) ms of the change" || bad "C1a beside 20 explain loops a controller's decision came $((a2 - a1)) ms after the change"
rm -f "$W"/c.n.* "$W"/c.f.* "$W"/c.err.*
say "== C1b: explain of a workload with $SECOND decisions"
grow "$SECOND"
n2=$(count)
ex "$CR"; r1=$CODE; l1=$(say "$OUT" | grep -E '^error' | head -1 | cut -c1-120)
[ "$r1" = 0 ] && held "C1b explain --id of a workload with $n2 decisions answers" || bad "C1b explain --id of a workload with $n2 decisions fails: $l1"
kill9; up "$B" --progress-deadline 100000s --listen "$ADDR" || exit 2
sleep 2
ex "$CR"; r2=$CODE; l2=$(say "$OUT" | grep -E '^error' | head -1 | cut -c1-120)
[ "$r2" = 0 ] && held "C1b after kill -9 and a start it answers" || bad "C1b after kill -9 and a start, explain --id of the workload with $n2 decisions fails: $l2"
nx view workload crash --tenant demo; note "view workload of it: exit $CODE"
if [ -n "${NEXTGEN_BASE:-}" ]; then
	kill9; REAL=$NEXTGEN; NEXTGEN=$NEXTGEN_BASE
	up "$B" --progress-deadline 100000s --listen "$ADDR" || exit 2
	sleep 2
	ex "$CR"; note "the binary of the commit before the slice, on the same store: explain --id exits $CODE: $(say "$OUT" | grep -E '^error' | head -1 | cut -c1-100)"
	[ "$r1" != 0 ] && [ "$CODE" = 0 ] && note "so the slice lowers the number of decisions at which explain of an object fails"
	kill9; NEXTGEN=$REAL
	up "$B" --progress-deadline 100000s --listen "$ADDR" || exit 2
	sleep 2
fi
say "== C2: $OBJECTS objects explained at once from 20 clients"
made=0; n=0
while [ "$made" -lt "$OBJECTS" ] && [ $n -lt 20 ]; do
	n=$((n + 1))
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 16 --duration 3s --prefix "o$n" --dir "$D" >"$W/load.out" 2>&1
	c=$(sed -n 's/^committed //p' "$W/load.out"); made=$((made + ${c:-0}))
done
sleep 2
: >"$W/ids"
for t in $(sqlite3 "file:$D/state.db?mode=ro" "SELECT name FROM sqlite_master WHERE type = 'table' AND name LIKE 'k\_%' ESCAPE '\';"); do
	sqlite3 "file:$D/state.db?mode=ro" "SELECT lower(hex(id)) FROM $t WHERE name GLOB 'o[0-9]*-[0-9]*-[0-9]*' AND state = 0;" >>"$W/ids" 2>/dev/null
done
sort -u "$W/ids" | head -n "$OBJECTS" | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12})$/\1-\2-\3-\4-\5/' >"$W/ids.u"
M3=$(rss); F0=$(figs | tr '\n' ';')
t0=$(ms)
NEXTGEN_TOKEN=$TOKEN_owner xargs -P 20 -n 1 -I ID sh -c '"$0" explain --id ID --dir "$1" >/dev/null 2>&1 || echo ID' "$NEXTGEN" "$D" <"$W/ids.u" >"$W/c2.failed"
t1=$(ms)
M4=$(rss); F1=$(figs | tr '\n' ';')
a0=$(ms); cs demo "$(wlenv calm 3)"; a1=$(ms)
nf=$(wc -l <"$W/c2.failed" | tr -d ' '); no=$(wc -l <"$W/ids.u" | tr -d ' ')
note "$no objects ($made made) explained once each from 20 clients in $((t1 - t0)) ms; $nf failed; resident memory $M3 -> $M4 MiB; an apply just after took $((a1 - a0)) ms"
[ "$no" -gt 0 ] && [ "$nf" = 0 ] && held "C2 every one of $no explains answered" || bad "C2 $nf of $no explains failed (the first: $(head -1 "$W/c2.failed"))"
[ "$F0" = "$F1" ] && held "C2 the controllers' figures are the same after $no explains" || bad "C2 the controllers' figures moved across the explains: $(diff <(say "$F0" | tr ';' '\n') <(say "$F1" | tr ';' '\n') | grep '^[<>]' | tr '\n' '|' | cut -c1-300)"
thaw; stopfake; stop
summary
