#!/bin/bash
# The controller model, slice 3, attack 1: does explain change anything? "Evaluated, not
# applied" rests on decide, waitUntil, observe and the damping bucket being the only writes in
# the four functions; nothing in the types enforces it.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-pure.sh
#   CLIENTS=8 ROUNDS=20 SECS=40 ...   PARTS="1 2" (default both)
#
# P1. At a standstill (the node stopped with SIGSTOP, the server at time scale 1 with a
#     progress deadline of 600 s, so that no due time passes while the explains run): a
#     converged workload, one in a backoff of 16 s or more, a flapping one, a held volume and
#     its retiring workload. CLIENTS clients each explain every one of them ROUNDS times.
#     Nothing may differ after: the last index, the number of decisions, every figure the
#     controllers own, the registered due times, and each object's own section. If a
#     registered due time passed while the explains ran, the script says so and gives no
#     verdict on the figures.
# P2. Beside work: two fresh servers run the same thing for SECS seconds, a crash loop, a
#     flapping workload and `load` of another kind; on the second, CLIENTS clients explain
#     the two workloads all the while. Compared: the decisions about each workload by
#     controller, their reasons and causes in order, and the figures. The two runs are not
#     one schedule, so counts may differ by a restart. A node's session reaches the
#     instances controller as a report or as a change, whichever comes first (the race of
#     controllers-slice2-cause.sh's U4): the two are read as one cause here.
. "$(dirname "$0")/controllers-slice3-common.sh"
X=$ROOT/examples/controllers
CLIENTS=${CLIENTS:-8}; ROUNDS=${ROUNDS:-20}; SECS=${SECS:-40}; PARTS=${PARTS:-"1 2"}
FL='{"op": "put", "kind": "workload", "name": "flappy", "fields": {"image": "docker.io/library/busybox:1.37", "command": ["sleep", "3600"], "ready_within": "1s", "ports": [{"port": 8080}]}}'
p1() {
say "== P1: explain at a standstill"
B=$W/p1
SCALE=1
up "$B" --progress-deadline 600s || exit 2
tenant demo >/dev/null
node "$B.f" "crash=exit:1,flappy=flap:400ms/400ms"
nx apply -f "$X/pg.json" --tenant demo
cs demo "$(wlenv web 1)" "$(wlenv crash 1)" "$FL"
waitconv web demo; waitconv pg demo
WEB=$(idof workload web demo); CR=$(idof workload crash demo); FLID=$(idof workload flappy demo)
PG=$(idof workload pg demo); DB=$(idof volume db demo)
# Wait until flappy's diagnosis is held by damping and crash waits 8 s or more, then stop the node.
n=0
while :; do
	ex "$FLID"; d=$(mem diagnoses | grep -c 'held by damping')
	nx waits; w=$(say "$OUT" | grep '^controller:instances crash ' | sed -n 's/.*, in \([0-9][0-9]*\) ms .*/\1/p' | head -1)
	[ "${w:-0}" -ge 14000 ] && break
	n=$((n + 1)); [ $n -gt 900 ] && { note "crash never waited 14 s or more (backoff left ${w:-none})"; break; }
	sleep 0.1
done
freeze
nx delete workload pg --tenant demo
nx delete volume db --tenant demo
sleep 2
IDS="$WEB $CR $FLID $PG $DB"
ex "$FLID"; note "flappy before: diagnoses: $(now diagnoses | head -1 | cut -c1-160); $(mem diagnoses | grep damping | cut -c1-120)"
nx waits; say "$OUT" | cut -c1-200 | while read -r l; do note "waits: $l"; done
LEFT=$(say "$OUT" | sed -n 's/.*, in \(-\{0,1\}[0-9][0-9]*\) ms .*/\1/p' | sort -n | head -1)
snap "$W/p1.before"
for id in $IDS; do ex "$id"; answer >"$W/p1.before.$id"; done
t0=$(date +%s)
for c in $(seq 1 "$CLIENTS"); do
	( for r in $(seq 1 "$ROUNDS"); do for id in $IDS; do NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$id" --dir "$D" >/dev/null 2>&1 || echo x >>"$W/p1.fails"; done; done ) &
	PIDS="${PIDS:-} $!"
done
wait $PIDS; PIDS=""
t1=$(date +%s)
N=$((CLIENTS * ROUNDS * $(say $IDS | wc -w)))
note "$N explains by $CLIENTS clients in $((t1 - t0)) s; $( [ -f "$W/p1.fails" ] && wc -l <"$W/p1.fails" | tr -d ' ' || echo 0) failed"
snap "$W/p1.after"
for id in $IDS; do ex "$id"; answer >"$W/p1.after.$id"; done
# The damped workload's due time passes by itself while the explains run; what may differ is
# named here and judged by reading.
d=$(diff "$W/p1.before" "$W/p1.after")
if [ -n "$LEFT" ] && [ $(((t1 - t0 + 3) * 1000)) -ge "$LEFT" ]; then note "P1 a registered due time was $LEFT ms away and the explains took $((t1 - t0)) s: no verdict on the figures. What moved: $(say "$d" | grep '^[<>]' | tr '\n' '|' | cut -c1-500)"
elif [ -z "$d" ]; then held "P1 after $N explains the last index, the decisions, every controller figure and every due time read the same"; else bad "P1 after $N explains something moved: $(say "$d" | grep '^[<>]' | tr '\n' '|' | cut -c1-600)"; fi
for id in $IDS; do
	d=$(diff "$W/p1.before.$id" "$W/p1.after.$id")
	[ -z "$d" ] && held "P1 the section of $id reads the same after the explains" || bad "P1 the section of $id changed: $(say "$d" | grep '^[<>]' | cut -c1-300 | tr '\n' '|')"
done
thaw; stopfake; kill9
SCALE=10
}
case " $PARTS " in *" 1 "*) p1 ;; esac
case " $PARTS " in *" 2 "*) ;; *) summary; exit 0 ;; esac

say "== P2: explain beside work"
run() { # run TAG EXPLAIN(0|1)
	local tag=$1 with=$2 B=$W/p2-$1 hp=""
	up "$B" || exit 2
	tenant demo >/dev/null
	nx apply -f "$X/kind-note.json" --tenant demo
	node "$B.f" "crash=exit:1,flappy=flap:400ms/400ms"
	cs demo "$(wlenv crash 1)" "$FL"
	CR=$(idof workload crash demo); FLID=$(idof workload flappy demo)
	if [ "$with" = 1 ]; then
		for c in $(seq 1 "$CLIENTS"); do
			( while [ ! -f "$W/p2.stop" ]; do
				NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$CR" --dir "$D" >/dev/null 2>&1; echo >>"$W/p2.n.$c"
				NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" explain --id "$FLID" --dir "$D" >/dev/null 2>&1; echo >>"$W/p2.n.$c"
			done ) &
			hp="$hp $!"
		done
	fi
	NEXTGEN_TOKEN=$TOKEN_owner nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 4 --duration "${SECS}s" --prefix "l$tag" --dir "$D" >"$W/load.$tag" 2>&1
	touch "$W/p2.stop"; [ -n "$hp" ] && wait $hp; rm -f "$W/p2.stop"
	freeze
	sleep 1
	nx decisions --from 1.0 --tenant demo --workload crash --cause; say "$OUT" >"$W/p2.$tag.crash"
	nx decisions --from 1.0 --tenant demo --workload flappy --cause; say "$OUT" >"$W/p2.$tag.flappy"
	figs >"$W/p2.$tag.figs"
	# How late each restart was: the entry's running time is not printed, so lateness is read
	# from the next "ended" report's cause being later; the number of restarts stands in.
	local restarts ends diags
	restarts=$(grep -c 'restart after backoff' "$W/p2.$tag.crash")
	ends=$(grep -c 'execution .* ended' "$W/p2.$tag.crash")
	diags=$(grep -c 'controller:diagnoses' "$W/p2.$tag.flappy")
	note "$tag: load $(sed -n 's/^committed //p' "$W/load.$tag") notes; crash restarts $restarts, ends $ends; flappy's diagnosis decisions $diags; explains $(cat "$W"/p2.n.* 2>/dev/null | wc -l | tr -d ' ')"
	note "$tag: $(grep -E '^(controller_invocations|invoked_instances|invoked_diagnoses|controller_retries|undeclared_reads|audit_scans_not_run|controller_failures_held) ' "$W/p2.$tag.figs" | tr -s ' ' | tr '\n' ';')"
	sed -E 's/^[0-9.]+ //; s/after [0-9.]+ s/after T s/; s/address [0-9a-f:]+/address A/; s/[0-9]+ ms on the running clock/T ms/; s/report [0-9]+/report N/; s/read at [0-9.]+/read at I/; s/a change at [0-9.]+ to [a-z_]+ [^ ]+ \([0-9a-f-]+\)/a change/; s/cause: (a report of node.session by node |a change); read at I/cause: the session of the node, as a report or as a change; read at I/' "$W/p2.$tag.crash" >"$W/p2.$tag.crash.norm"
	eval "R_$tag=$restarts; G_$tag=$diags"
	rm -f "$W"/p2.n.*
	thaw; audit; note "$tag: the audit scan after: exit $CODE, $(missed) decisions"
	stopfake; kill9
}
run without 0
run with 1
# The reasons in order: one run's list must be the start of the other's.
a=$W/p2.without.crash.norm; b=$W/p2.with.crash.norm
la=$(wc -l <"$a"); lb=$(wc -l <"$b"); m=$((la < lb ? la : lb))
if [ "$(head -n "$m" "$a")" = "$(head -n "$m" "$b")" ]; then held "P2 the decisions about crash, their reasons and causes, are the same in order with and without explain ($la and $lb lines)"; else bad "P2 the decisions about crash differ in order with explain: $(diff <(head -n "$m" "$a") <(head -n "$m" "$b") | grep '^[<>]' | head -4 | cut -c1-200 | tr '\n' '|')"; fi
d=$((R_without - R_with)); [ $d -lt 0 ] && d=$((-d))
[ $d -le 1 ] && held "P2 crash restarted $R_without times without explain and $R_with with it" || bad "P2 crash restarted $R_without times without explain and $R_with with it"
d=$((G_without - G_with)); [ $d -lt 0 ] && d=$((-d))
[ $d -le 2 ] && held "P2 flappy's diagnosis was decided $G_without times without explain and $G_with with it: the damping bound is not moved by explain" || bad "P2 flappy's diagnosis was decided $G_without times without explain and $G_with with it"
summary
