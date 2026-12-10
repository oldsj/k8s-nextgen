#!/bin/bash
# The controller model, slice 4, attack 4: is anything the system means damped by accident,
# and what does a person see while it is? No test fault is used.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice4-meant.sh
#   REVS=24 MOUNTS=25 FLEET=30 ...
#
# M1. A rollout: REVS revisions of one workload, each applied once the one before has its
#     generation. The first 19 restarts fit the budget; from the 20th the restart is held.
#     Printed: how long each of the later ones took from apply to its generation, and what
#     the changeset's outcome, `view`, `status` and explain say inside the hold.
# M2. One changeset makes a pinned volume and MOUNTS workloads that mount it, placed
#     together. The instances controller's decisions about the volume share one budget.
# M3. A node whose machine restarts with FLEET workloads on it: each instance is restarted
#     once. Is any decision held?
# M4. A person working on a crash loop: a workload that exits on start is given a new
#     revision every 2 s, FIXES times, each still exiting. Every revision resets the
#     backoff, so the crash loop's own decisions spend the budget. How long does each
#     revision wait for its restart, and is any revision's restart lost?
. "$(dirname "$0")/controllers-slice4-common.sh"
REVS=${REVS:-24}
MOUNTS=${MOUNTS:-25}
FLEET=${FLEET:-30}
ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time * 1000'; }
gen() { nx view workload "$1" --tenant demo --field instance.generation; say "$OUT"; }

B=$W/m1
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
nx apply -f "$(wl4 w 0)" --tenant demo
waitview 30 1 view workload w --tenant demo --field instance.generation || { say "w was not placed"; exit 2; }
WID=$(idof workload w demo)
i=0; slow=""; okall=1; seen=""
while [ $i -lt "$REVS" ]; do
	i=$((i + 1))
	t0=$(ms)
	nx apply -f "$(wl4 w "$i")" --tenant demo
	CS=$(changeset)
	n=0
	until [ "$(gen w)" = $((i + 1)) ]; do
		n=$((n + 1))
		if [ $n = 5 ] && [ -z "$seen" ]; then
			# Half a second in and no generation: what a person sees.
			seen=$i
			note "M1 revision $((i + 1)) has no generation 0.5 s after its apply. What a person sees:"
			note "   the changeset's outcome: $(outcome "$CS" | cut -c1-200)"
			nx view workload w --tenant demo; note "   view workload w: $(say "$OUT" | tr '\n' '|' | cut -c1-500)"
			nx get workload w --tenant demo; note "   get workload w mentions a hold: $(say "$OUT" | grep -ci 'held')"
			ex "$WID"
			note "   explain --id: $(rest | cut -c1-200)"
			note "   explain, instances: $(now instances | cut -c1-200)"
			note "   explain, diagnoses: $(now diagnoses | cut -c1-260)"
			note "   explain, outcomes: $(now outcomes | cut -c1-200)"
			note "   status: held_instances $(fig held_instances), decision_holds_begun $(fig decision_holds_begun); C0103 lines in the log: $(c0103)"
		fi
		[ $n -gt 400 ] && { okall=0; break; }
		sleep 0.1
	done
	d=$(($(ms) - t0))
	[ $i -ge $((BUDGET - 3)) ] && slow="$slow r$((i + 1)):${d}ms"
done
waitconv w demo 60; conv=$?
stamps "$WID" | worst "$BUDGET" "$(refill)" >"$W/m1.worst"; wc=$?
if [ $okall = 1 ] && [ $conv = 0 ]; then
	held "M1 $REVS revisions one after another all got their generation, and w converged; apply to generation, the later ones:$slow (R is $(refill) ms)"
else
	bad "M1 a revision never got its generation, or w did not converge:$slow; outcome $(nx view workload w --tenant demo --field outcome.state; say "$OUT")"
fi
[ $wc = 0 ] && held "M1 no window over the bound: $(tr '\n' ';' <"$W/m1.worst")" || bad "M1 a window over the bound: $(tr '\n' ';' <"$W/m1.worst")"
note "M1 C0103 lines: $(c0103): $(grep 'C0103' "$D.out" | head -1 | cut -c14-200)"
audit; ok "$CODE" "M1 the audit scan decides nothing" "$(say "$OUT" | grep C0102 | head -1 | cut -c1-200)"
stopfake; kill9

B=$W/m2
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
{
	printf '{"changes": [{"op": "put", "kind": "volume", "name": "shared", "fields": {"class": "pinned", "size": "64Mi"}}'
	i=0
	while [ $i -lt "$MOUNTS" ]; do
		i=$((i + 1))
		printf ',\n{"op": "put", "kind": "workload", "name": "m%d", "fields": {"image": "docker.io/library/busybox:1.37", "mounts": [{"volume": "shared", "path": "/data"}]}}' "$i"
	done
	printf ']}\n'
} >"$W/m2.json"
t0=$(ms)
nx apply -f "$W/m2.json" --tenant demo
if [ "$CODE" != 0 ]; then
	notrun "M2: one changeset with a volume and $MOUNTS workloads that mount it was refused: $(say "$OUT" | head -2 | tr '\n' ' ' | cut -c1-240)"
else
	VID=$(idof volume shared demo)
	i=0; placed=0; n=0
	while [ $n -lt 300 ]; do
		placed=0; i=0
		while [ $i -lt "$MOUNTS" ]; do i=$((i + 1)); [ "$(gen "m$i")" = 1 ] && placed=$((placed + 1)); done
		[ $placed = "$MOUNTS" ] && break
		n=$((n + 1)); sleep 0.2
	done
	NV=$(cnt "$VID" instances)
	if [ $placed = "$MOUNTS" ] && [ "$(c0103)" = 0 ]; then
		held "M2 $MOUNTS workloads that mount one volume were all placed in $(($(ms) - t0)) ms with no decision held; controller:instances made $NV decisions about the volume; decision_budget_reads $(fig decision_budget_reads), decision_refusals $(fig decision_refusals)"
	else
		bad "M2 $placed of $MOUNTS placed; C0103 lines $(c0103); decisions about the volume $NV; held_instances $(fig held_instances)"
	fi
	nx decisions --from 1.0 --target "$VID"; note "M2 the decisions about the volume: $(say "$OUT" | cut -c1-150 | tr '\n' '|' | cut -c1-600)"
fi
stopfake; kill9

B=$W/m3
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" ""
{
	printf '{"changes": ['
	i=0
	while [ $i -lt "$FLEET" ]; do
		i=$((i + 1))
		[ $i -gt 1 ] && printf ','
		printf '{"op": "put", "kind": "workload", "name": "f%d", "fields": {"image": "docker.io/library/busybox:1.37"}}\n' "$i"
	done
	printf ']}\n'
} >"$W/m3.json"
nx apply -f "$W/m3.json" --tenant demo
n=0; until [ "$(gen "f$FLEET")" = 1 ] && [ "$(gen f1)" = 1 ]; do n=$((n + 1)); [ $n -gt 150 ] && break; sleep 0.2; done
sleep 2
killfake
"$NEXTGEN" fake run --server "http://$(cat "$D/nextgen.addr")" --node n1 --token "$TOKEN_n1" --dir "$B.f" --script "" --time-scale "$SCALE" --reboot >>"$B.f/log" 2>&1 &
FPID=$!
t0=$(ms)
n=0; again=0
while [ $n -lt 150 ]; do
	again=0; i=0
	while [ $i -lt "$FLEET" ]; do i=$((i + 1)); [ "$(gen "f$i")" = 2 ] && again=$((again + 1)); done
	[ $again = "$FLEET" ] && break
	n=$((n + 1)); sleep 0.2
done
if [ $again = "$FLEET" ] && [ "$(c0103)" = 0 ]; then
	held "M3 a node's machine restarted with $FLEET workloads: each was restarted as generation 2 within $(($(ms) - t0)) ms and no decision was held"
else
	bad "M3 $again of $FLEET at generation 2 after the node's machine restarted; C0103 lines $(c0103); held_instances $(fig held_instances)"
fi
stopfake; kill9

FIXES=${FIXES:-8}
B=$W/m4
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" "crashy=exit:1"
nx apply -f "$(wl4 crashy 0)" --tenant demo
waitview 30 1 view workload crashy --tenant demo --field instance.generation || { say "crashy was not placed"; exit 2; }
CID=$(idof workload crashy demo)
sleep 4
i=0; waits=""; lost=0; most=0
while [ $i -lt "$FIXES" ]; do
	i=$((i + 1))
	t0=$(ms)
	nx apply -f "$(wl4 crashy "$i")" --tenant demo
	n=0
	until nx decisions --from 1.0 --target "$CID" --controller controller:instances && has "revision 1.$((i + 1)) needs a new generation"; do
		n=$((n + 1)); [ $n -gt $(($(refill) / 100 + 50)) ] && { lost=$((lost + 1)); break; }
		sleep 0.1
	done
	d=$(($(ms) - t0)); [ $d -gt $most ] && most=$d
	waits="$waits r$((i + 1)):${d}ms"
	[ $d -lt 2000 ] && sleep "$(awk -v d="$d" 'BEGIN { printf "%.2f", (2000 - d) / 1000 }')"
done
ex "$CID"
note "M4 decisions by controller:instances about crashy: $(cnt "$CID" instances); C0103 lines: $(c0103); explain now: $(rest | cut -c1-160)"
nx view workload crashy --tenant demo; note "M4 view workload crashy: $(say "$OUT" | grep -E '^  (outcome|instance|diagnosis) ' | tr '\n' '|' | cut -c1-400)"
stamps "$CID" | worst "$BUDGET" "$(refill)" >"$W/m4.worst"; wc=$?
if [ $lost = 0 ]; then
	held "M4 each of $FIXES revisions of a crash loop got its restart; from apply to the restart decision:$waits (R is $(refill) ms; the longest $most ms)"
else
	bad "M4 $lost of $FIXES revisions of a crash loop got no restart within R + 5 s:$waits"
fi
[ $wc = 0 ] && held "M4 no window over the bound: $(tr '\n' ';' <"$W/m4.worst")" || bad "M4 a window over the bound: $(tr '\n' ';' <"$W/m4.worst")"
stopfake; kill9
summary
