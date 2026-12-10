#!/bin/bash
# The controller model, slice 1: a tombstone that should have been refused (the plan's attack
# 3), and a domain held by a diagnosis (part of attack 5). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice1-race.sh
#   RACES=30 ...   # how many races of each kind (default 30)
#
# R1. A delete that retires its object in its own entry, raced with a put that refers to the
#     object: volume v$i, which nothing holds, is deleted while a new workload mounting it is
#     put, from two processes at once. Exactly one commits. No entry fails with the verdict
#     held (that would be admission letting through what the applier caught), and no stored
#     reference names a tombstoned object.
# R2. The same, the referrer first: workload w$i mounts v$i and nothing runs it. One process
#     deletes w$i, the other deletes v$i. The volume's delete is refused while w$i is live,
#     or retires v$i after w$i; v$i is never retired with w$i live.
# R3. A put under a retiring object's name, raced with its tombstone: pg mounts db on the fake
#     node; both are deleted; while they retire, a new db and a new pg mounting it are put
#     again and again. Every reference of a live object names a live object.
# R4. A domain whose certificate order cannot succeed has an open diagnosis (R0401). Its
#     delete waits for the diagnosis to end, and completes.
. "$(dirname "$0")/controllers-slice1-common.sh"
RACES=${RACES:-30}
B=$W/r
up "$B" || exit 2
tenant demo >/dev/null
# bg FILE JSON: apply a changeset in the background; its output goes to FILE.
bg() {
	printf '%s\n' "$2" >"$1.json"
	NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" apply -f "$1.json" --tenant demo --dir "$D" >"$1" 2>&1 &
}
won() { grep -q '^committed at index' "$1"; }

say "== R1: a delete that retires at once, raced with a new reference"
both=0; none=0; putwon=0; delwon=0
for i in $(seq 1 "$RACES"); do
	cs demo "$(P volume "v$i" "$V")"
	VI=$(idof volume "v$i" demo)
	# Which process starts first alternates, so that each side wins some races.
	if [ $((i % 2)) = 0 ]; then
		bg "$W/r1d$i" "{\"changes\": [$(Dl volume "v$i")]}"; p1=$!
		bg "$W/r1p$i" "{\"changes\": [$(P workload "n$i" "$(wl "[$(m "v$i" /data)]" "[]")")]}"; p2=$!
	else
		bg "$W/r1p$i" "{\"changes\": [$(P workload "n$i" "$(wl "[$(m "v$i" /data)]" "[]")")]}"; p2=$!
		bg "$W/r1d$i" "{\"changes\": [$(Dl volume "v$i")]}"; p1=$!
	fi
	wait $p1 $p2
	if won "$W/r1d$i" && won "$W/r1p$i"; then both=$((both + 1)); note "race $i: both committed; v$i is $(state "$VI")"
	elif won "$W/r1d$i"; then delwon=$((delwon + 1))
	elif won "$W/r1p$i"; then putwon=$((putwon + 1))
	else none=$((none + 1)); fi
done
[ $both = 0 ] && held "R1 $RACES races: the delete won $delwon, the put won $putwon, neither $none, both 0" || bad "R1 both the delete and the put that refers to its object committed in $both of $RACES races"
nx status
fh=$(say "$OUT" | sed -n 's/^failed_held  *//p')
[ "$fh" = 0 ] && held "R1a no entry failed with the verdict held" || bad "R1a failed_held is $fh: admission let through a tombstone the applier refused"
nodangle "R1b"

say "== R2: the referrer and its target deleted from two processes"
bad2=0; vref=0; vok=0
for i in $(seq 1 "$RACES"); do
	cs demo "$(P volume "x$i" "$V")" "$(P workload "y$i" "$(wl "[$(m "x$i" /data)]" "[]")")"
	XI=$(idof volume "x$i" demo); YI=$(idof workload "y$i" demo)
	if [ $((i % 2)) = 0 ]; then
		bg "$W/r2w$i" "{\"changes\": [$(Dl workload "y$i")]}"; p1=$!
		bg "$W/r2v$i" "{\"changes\": [$(Dl volume "x$i")]}"; p2=$!
	else
		bg "$W/r2v$i" "{\"changes\": [$(Dl volume "x$i")]}"; p2=$!
		bg "$W/r2w$i" "{\"changes\": [$(Dl workload "y$i")]}"; p1=$!
	fi
	wait $p1 $p2
	sx=$(state "$XI"); sy=$(state "$YI")
	if [ "$sx" = retired ] && [ "$sy" = live ]; then bad2=$((bad2 + 1)); note "race $i: x$i is retired while y$i is live"; fi
	if won "$W/r2v$i"; then vok=$((vok + 1)); else vref=$((vref + 1)); fi
done
[ $bad2 = 0 ] && held "R2 $RACES races: the volume's delete committed $vok times and was refused $vref times; never retired under a live workload" || bad "R2 a volume was retired under a live workload in $bad2 of $RACES races"
nx status
fh=$(say "$OUT" | sed -n 's/^failed_held  *//p')
[ "$fh" = 0 ] && held "R2a no entry failed with the verdict held" || bad "R2a failed_held is $fh"
nodangle "R2b"

say "== R3: the old names put again while the old objects retire"
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
node "$B.f1" "pg=ok"
waitview 30 converged view workload pg --tenant demo --field outcome.state || { say "pg never converged"; exit 2; }
PG=$(idof workload pg demo); DB=$(idof volume db demo)
r3bad=0
for i in 1 2 3 4 5 6; do
	cs demo "$(Dl workload pg)" "$(Dl volume db)"
	committed || { note "round $i: the delete was refused: $(say "$OUT" | grep error | head -1 | cut -c1-120)"; }
	cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
	committed || { note "round $i: the put was refused: $(say "$OUT" | grep error | head -1 | cut -c1-120)"; }
	d=$(dangling)
	[ -z "$d" ] || { r3bad=$((r3bad + 1)); note "round $i: $d"; }
	nx get workload pg --tenant demo
	pgn=$(idof workload pg demo); dbn=$(idof volume db demo)
	nx get --id "$pgn"
	has "mounts[0].volume -> db $dbn" || { r3bad=$((r3bad + 1)); note "round $i: the live pg does not refer to the live db: $(say "$OUT" | grep -- '->')"; }
done
sleep 8
d=$(dangling)
[ -z "$d" ] || r3bad=$((r3bad + 1))
n=$(sqlite3 "file:$D/state.db?mode=ro" "SELECT count(*) FROM store_refs WHERE obligation = 1;")
[ $r3bad = 0 ] && held "R3 six rounds of delete and put again under the old names: every stored dependency reference ($n now) is from a live or retiring object to a live or retiring one" || bad "R3 $r3bad bad reads: $d"
nx status
note "status: $(say "$OUT" | grep -E '^failed_' | tr -s ' ' | tr '\n' '|')"
for x in "$PG" "$DB"; do waitstate "$x" retired 30 || bad "R3a the first $x is $(state "$x") 30 s later"; done
stopfake

say "== R4: a domain held by an open diagnosis"
secretset dns root "not-a-real-tsig-key"
cs root "$(P domain home '{"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "nextgen-update", "credential": "dns", "directory": "https://127.0.0.1:1/directory"}')"
committed || note "the domain was refused: $(say "$OUT" | grep error | head -2 | tr '\n' '|')"
DOM=$(idof domain home root)
i=0
until nx explain --id "$DOM" && has 'R0401 open'; do i=$((i + 1)); [ $i -gt 100 ] && break; sleep 0.2; done
has 'R0401 open' || note "no diagnosis opened on the domain in 20 s"
nx delete domain home --tenant root
CSD=$(changeset)
note "delete domain home: $(say "$OUT" | grep -E 'retire|waits|error' | tr '\n' '|'); it is $(state "$DOM")"
waitstate "$DOM" retired 30 && held "R4 the domain retired once controller:certificates ended its diagnosis; its delete reads $(outcome "$CSD")" || { bad "R4 the domain is $(state "$DOM") 30 s after its delete"; nx explain --id "$DOM"; note "$(say "$OUT" | grep 'held by' | tr '\n' '|')"; }
stop
summary
