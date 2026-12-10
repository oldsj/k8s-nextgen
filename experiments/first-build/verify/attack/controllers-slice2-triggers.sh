#!/bin/bash
# The controller model, slice 2, attack 1: missed triggers the demonstration does not reach.
# Each case makes a change that only one path of one declaration can deliver, waits for what
# should follow, and then runs the audit scan: a C0102 there is a trigger the runtime missed
# and the scan found; an object left as it was with a clean scan is one neither found.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-triggers.sh
#
# T1. A callee's readiness changes with no store change. web calls api and is never ready
#     itself (it listens on another port than it declares). api has a long ready_within, so
#     it gets no diagnosis, and turns ready 25 s after it starts. While api is not ready, web
#     reads R0107 (it calls api, which is not ready). When api's report turns ready nothing
#     in the store that controller:diagnoses declared for web changes: only the observation.
#     web must then move from R0107 to R0105, and the decision's cause must be a report.
# T2. An object made and deleted within one feed batch. The feed is stopped (stall-feed)
#     while workload quick is made and deleted, and volume qv with workload qw mounting it
#     are made and deleted. Nothing may be placed for them afterwards, each must read
#     retired, and each changeset's outcome must end.
# T3. A kind's revision changed under a running controller: a person adds a field to the
#     seed kind workload, with a default step, while workloads run. Then a workload's env
#     changes: it must restart once. Then it is deleted: it must retire.
# T4. A volume's state on a removed node: pg mounts db; the node goes away; both are
#     deleted; the node is removed. Both must retire, and the scan must decide nothing.
# T5. An update that drops a reference: with the node stopped, w drops its mount of v in
#     one changeset and v is deleted in the next. When the node continues v must retire.
. "$(dirname "$0")/controllers-slice2-common.sh"
X=$ROOT/examples/controllers
clean() { audit; ok "$CODE" "$1: the audit scan decides nothing" "$(say "$OUT" | grep C0102 | head -2 | cut -c1-260)"; }
# diagof NAME: the codes of the workload's open diagnoses, from explain.
diagof() { nx explain workload "$1" --tenant demo; say "$OUT" | grep '^ *diagnosis: .*(open' | grep -o 'error\[R01[0-9]*\]' | sort -u | tr '\n' ' '; }

say "== T1: a callee's readiness, with no store change"
B=$W/t1
up "$B" || exit 2
tenant demo >/dev/null
cs demo '{"op": "put", "kind": "workload", "name": "api", "fields": {'"$IMG"', "ready_within": "600s", "ports": [{"port": 8080}]}}' \
	'{"op": "put", "kind": "workload", "name": "web", "fields": {'"$IMG"', "ready_within": "2s", "ports": [{"port": 8081}], "calls": ["api"]}}'
committed || { say "T1 setup refused: $OUT"; exit 2; }
L1=$IDX
node "$B.f" "api=late:25s,web=listen:9090"
i=0; until [ "$(diagof web)" = "error[R0107] " ] || [ $i -gt 150 ]; do i=$((i + 1)); sleep 0.1; done
D0=$(diagof web)
nx waits; note "T1 while api is not ready web reads: ${D0:-no diagnosis}; waits registered: $(say "$OUT" | grep -c .) ($(say "$OUT" | grep ' web ' | cut -c1-120 | tr '\n' '|'))"
if [ "$D0" != "error[R0107] " ]; then note "T1 not run: web did not read R0107 alone before api turned ready"; else
	i=0; until [ "$(diagof web)" = "error[R0105] " ] || [ $i -gt 400 ]; do i=$((i + 1)); sleep 0.1; done
	D1=$(diagof web)
	nx decisions --from "$L1" --tenant demo --workload web --controller controller:diagnoses --cause
	C1=$(say "$OUT" | grep -A1 'R0105' | grep 'cause:' | head -1 | sed 's/^ *//')
	if [ "$D1" = "error[R0105] " ]; then held "T1 web moved from R0107 to R0105 when api's report turned ready; $C1"; else bad "T1 40 s later, with api ready, web still reads: $D1"; fi
	nx decisions --from "$L1" --tenant demo --workload api --cause
	note "T1 decisions about api meanwhile: $(say "$OUT" | grep -v cause | sed 's/ controller:/ /' | cut -c1-90 | tr '\n' '|')"
fi
clean T1
stopfake; stop

say "== T2: made and deleted within one feed batch"
B=$W/t2
upf "runtime:stall-feed:mark:4" "$B" || exit 2
tenant demo >/dev/null
nx apply -f "$X/kind-note.json" --tenant demo
node "$B.f" ""
sleep 1
L2=$(last)
cs demo '{"op": "put", "kind": "note", "name": "mark", "fields": {"text": "the feed stops here"}}'
cs demo "$(P workload quick "$(wl "[]" "[]")")"; CSA=$(changeset); QK=$(idof workload quick demo)
cs demo "$(Dl workload quick)"; CSB=$(changeset); note "T2 delete quick: $(say "$OUT" | grep -E 'retire|waits' | tr '\n' '|' | cut -c1-160)"
cs demo "$(P volume qv "$V")" "$(P workload qw "$(wl "[$(m qv /data)]" "[]")")"; CSC=$(changeset); QW=$(idof workload qw demo); QV=$(idof volume qv demo)
cs demo "$(Dl workload qw)" "$(Dl volume qv)"; CSD=$(changeset)
grep -hq 'the change feed stops' "$B.out" "$B.err" && note "T2 the feed stood still over the four changesets" || note "T2 the feed did not stop: the case is void"
sleep 4
for o in "quick $QK" "qw $QW" "qv $QV"; do set -- $o; [ "$(state "$2")" = retired ] && held "T2 $1 reads retired" || bad "T2 $1 reads $(state "$2")"; done
nx decisions --from "$L2" --tenant demo
n=$(say "$OUT" | grep -c 'insert instance')
[ "$n" = 0 ] && held "T2 no instance was placed for a workload deleted before the feed handed it over" || bad "T2 $n placements for workloads already deleted: $(say "$OUT" | grep 'insert instance' | head -2 | cut -c1-200)"
note "T2 decisions: $(say "$OUT" | sed 's/ controller:/ /' | cut -c1-110 | tr '\n' '|' | cut -c1-600)"
for c in "$CSA" "$CSB" "$CSC" "$CSD"; do o=$(outcome "$c"); case $o in converged*|failed*|superseded*) ;; *) bad "T2 changeset $c reads \"$o\" after its objects are retired" ;; esac; done
note "T2 outcomes: make quick \"$(outcome "$CSA" | cut -c1-60)\"; delete quick \"$(outcome "$CSB" | cut -c1-40)\"; make qw and qv \"$(outcome "$CSC" | cut -c1-60)\"; delete them \"$(outcome "$CSD" | cut -c1-40)\""
grep -q 'made\|attached' "$B.f/log" 2>/dev/null && note "T2 the node's log: $(grep -c . "$B.f/log") lines, $(grep -c 'qv' "$B.f/log") about qv"
clean T2
stopfake; stop

say "== T3: the workload kind is revised under running controllers"
B=$W/t3
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P workload a "$(wl "[]" "[]")")" "$(P workload b "$(wl "[]" "[]")")"
node "$B.f" ""
waitconv a demo; waitconv b demo
for fld in class converges copies diagnoses; do nx get kind workload --tenant root --field $fld; eval "K_$fld=\$OUT"; done
nx get kind workload --tenant root --field fields
FS=$(say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f.append({"name": "zz", "type": {"base": "string", "max_len": 8}, "required": True, "effect": "live"}); print(json.dumps(f))')
printf '{"changes": [{"op": "put", "kind": "kind", "name": "workload", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [{"step": "default", "field": "zz", "value": "x"}]}}]}\n' \
	"$K_class" "$K_converges" "$K_copies" "$K_diagnoses" "$FS" >"$W/mig.json"
I0=$(fig controller_invocations)
nx apply -f "$W/mig.json" --tenant root
if [ "$CODE" != 0 ]; then note "T3 not run: the migration was refused: $(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-200)"; else
	L3=$(last); sleep 2
	note "T3 the migration committed; invocations $I0 -> $(fig controller_invocations); a is at generation $(nx view workload a --tenant demo --field instance.generation; say "$OUT")"
	clean "T3 after the migration"
	cs demo "$(P workload a "{$IMG, \"env\": {\"A\": \"1\"}, \"zz\": \"y\"}")"
	committed || note "T3 the env change was refused: $(say "$OUT" | head -2 | tr '\n' '|' | cut -c1-200)"
	if waitview 20 2 view workload a --tenant demo --field instance.generation; then held "T3 after the kind's revision changed, a's env change restarts it"; else bad "T3 a is at generation $OUT after its env changed under the new kind revision"; fi
	nx decisions --from "$L3" --tenant demo --workload a --controller controller:instances
	n=$(say "$OUT" | grep -c 'needs a new generation'); [ "$n" = 1 ] && held "T3 one restart decision" || bad "T3 $n restart decisions"
	nx delete workload b --tenant demo; BID=$(say "$OUT" | sed -n 's/^  retire[d]* workload b \([^ ]*\) .*/\1/p')
	waitstate "$BID" retired 20 && held "T3 b, deleted under the new kind revision, retires" || bad "T3 b reads $(state "$BID")"
	waitconv a demo 30
	clean "T3 at the end"
fi
stopfake; stop

say "== T4: a volume's state on a removed node"
B=$W/t4
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
node "$B.f" ""
waitconv pg demo || { say "pg never converged"; exit 2; }
PG=$(idof workload pg demo); DB=$(idof volume db demo)
killfake
cs demo "$(Dl workload pg)" "$(Dl volume db)"
"$NEXTGEN" token remove --file "$TOK" --node n1 >/dev/null
i=0; until nx node remove n1 && [ "$CODE" = 0 ]; do i=$((i + 1)); [ $i -gt 50 ] && break; sleep 0.2; done
waitstate "$DB" retired 30 && [ "$(state "$PG")" = retired ] && held "T4 pg and db retire after the node is removed" || bad "T4 pg $(state "$PG"), db $(state "$DB") after node remove"
nx decisions --from 1.0 --target "$DB" --cause
note "T4 db's last decisions: $(say "$OUT" | tail -4 | sed 's/^ *//' | cut -c1-150 | tr '\n' '|')"
clean T4
TOKEN_n1=$("$NEXTGEN" token add --file "$TOK" --node n1 | tail -1); printf 'TOKEN_n1=%s\n' "$TOKEN_n1" >"$W/node.env"
stop

say "== T5: an update drops a reference, then its target is deleted"
B=$W/t5
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume v "$V")" "$(P workload w "$(wl "[$(m v /data)]" "[]")")"
node "$B.f" ""
waitconv w demo || { say "w never converged"; exit 2; }
VID=$(idof volume v demo)
freeze
cs demo "$(P workload w "$(wl "[]" "[]")")"; note "T5 w without its mount: $(say "$OUT" | grep -E '^committed|error' | head -1 | cut -c1-120)"
cs demo "$(Dl volume v)"; CS5=$(changeset); note "T5 delete v: $(say "$OUT" | grep -E 'retire|waits|error' | tr '\n' '|' | cut -c1-200); v reads $(state "$VID")"
sleep 2
S5=$(state "$VID")
thaw
if waitstate "$VID" retired 30; then held "T5 v retires once the node continues (it read $S5 while the node was stopped)"; else bad "T5 v reads $(state "$VID") 30 s after the node continued"; fi
waitview 30 2 view workload w --tenant demo --field instance.generation || note "T5 w is at generation $OUT"
waitconv w demo 30 || note "T5 w's outcome: $OUT"
note "T5 the delete's outcome: $(outcome "$CS5" | cut -c1-80)"
clean T5
stopfake; stop
summary
