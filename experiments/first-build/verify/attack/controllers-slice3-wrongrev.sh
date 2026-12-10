#!/bin/bash
# The controller model, slice 3, attack 9: the wrong-revision diagnosis. Another track's check
# found that after a workload's second revision the open diagnosis named the new revision
# while carrying the old generation's facts. The build log could not reproduce it and names
# three windows where it may remain. This script tries each, with the test faults.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice3-wrongrev.sh
#
# X1. Diagnoses alone is invoked between the new revision's commit and the instances
#     decision. The fault instances:drop-changes drops the change that would invoke instances
#     for the workload, so diagnoses runs for that change and instances only at its next due
#     time or report.
# X2. An instances invocation that fails while diagnoses goes on: the server is restarted
#     with instances:undeclared-read for the workload, and the new revision is applied.
# X3. A revision that changes only a field a running instance takes live (ready_within).
#
# X4. No fault: K crash loops are each given a second revision while their reports arrive.
#
# A case is defeated when a diagnosis is stored for the new revision by a decision that comes
# before the instances decision that starts that revision's first generation, or with none.
. "$(dirname "$0")/controllers-slice3-common.sh"
crashwl() { printf '{"op": "put", "kind": "workload", "name": "%s", "fields": {%s, "env": {"V": "%s"}, "ready_within": "%s"}}' "$1" "$IMG" "$2" "${3:-10s}"; }
# judge TAG NAME: read the decisions about NAME after its second revision.
judge() {
	local tag=$1 name=$2 dn gn
	nx decisions --from 1.0 --tenant demo --workload "$name"
	say "$OUT" | grep -E 'needs a new generation|replaces|opens|ends' | cut -c1-200 | while read -r l; do note "$tag: $l"; done
	# the first diagnosis decision that follows the second revision, and the instances decision for it
	dn=$(say "$OUT" | grep -n 'R0102 replaces R0102' | head -1 | cut -d: -f1)
	gn=$(say "$OUT" | grep -n 'revision 1.2 needs a new generation' | head -1 | cut -d: -f1)
	nx view workload "$name" --tenant demo --field diagnosis.target_rev; local tr=$OUT
	nx get workload "$name" --tenant demo --field rev; local wr=$OUT
	note "$tag: workload rev $wr; the open diagnosis names revision ${tr:-none}"
	if [ -n "$dn" ] && { [ -z "$gn" ] || [ "$dn" -lt "$gn" ]; }; then
		bad "$tag a diagnosis for revision 1.2 was stored (decision line $dn) ${gn:+before}${gn:-with no} decision that starts a generation of revision 1.2${gn:+ (line $gn)}: it carries the facts of a generation that ran revision 1.1"
	elif [ -z "$dn" ] && [ "$tr" = "$wr" ] && [ -z "$gn" ]; then
		bad "$tag the open diagnosis names revision $tr and no generation of it was started"
	else
		held "$tag no diagnosis for revision 1.2 was stored before a generation of it started (replaces at line ${dn:-none}, new generation at line ${gn:-none})"
	fi
}
waitdiag() { waitview "${2:-30}" 1.1 view workload "$1" --tenant demo --field diagnosis.target_rev; }
if [ "${ONLY:-}" != X4 ]; then
say "== X1: diagnoses alone, between the new revision and the instances decision"
B=$W/x1
upf "instances:drop-changes:crash" "$B" || exit 2
tenant demo >/dev/null
cs demo "$(crashwl crash 1)"
node "$B.f" "crash=exit:1,crash2=exit:1,crash3=exit:1"
waitdiag crash 30 || note "crash has no diagnosis for 1.1: $(nx view workload crash --tenant demo; say "$OUT" | head -6 | tr '\n' '|' | cut -c1-300)"
# Apply the second revision while the instance waits out a backoff of 2 s or more.
n=0; until nx waits && say "$OUT" | grep '^controller:instances crash ' | sed -n 's/.*, in \([0-9][0-9]*\) ms .*/\1/p' | awk '$1 >= 1500 {f=1} END {exit !f}'; do n=$((n + 1)); [ $n -gt 300 ] && break; sleep 0.1; done
cs demo "$(crashwl crash 2)"
sleep 0.4
nx view workload crash --tenant demo --field diagnosis.target_rev; note "X1 0.4 s after revision 1.2: the open diagnosis names revision $OUT; generation $(nx view workload crash --tenant demo --field instance.generation; say "$OUT")"
ex "$(idof workload crash demo)"; note "X1 explain then: instances: $(now instances | head -1 | cut -c1-140); $(mem instances | grep -E 'pending|missed' | cut -c1-120)"
sleep 6
judge X1 crash
stopfake; kill9
say "== X2: an instances invocation that fails while diagnoses goes on"
B=$W/x2
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" "crash=exit:1,crash2=exit:1,crash3=exit:1"
cs demo "$(crashwl crash2 1)"
waitdiag crash2 30
kill9
upf "instances:undeclared-read:crash2" "$B" || exit 2
sleep 3
cs demo "$(crashwl crash2 2)"
sleep 6
ex "$(idof workload crash2 demo)"; note "X2 explain: instances: $(now instances | head -1 | cut -c1-120); $(mem instances | grep failed | cut -c1-120)"
note "X2 diagnoses: $(now diagnoses | head -1 | cut -c1-160)"
judge X2 crash2
stopfake; kill9
say "== X3: a revision that changes only a field taken live"
B=$W/x3
up "$B" || exit 2
tenant demo >/dev/null
node "$B.f" "crash=exit:1,crash2=exit:1,crash3=exit:1"
cs demo "$(crashwl crash3 1 10s)"
waitdiag crash3 30
G0=$(nx view workload crash3 --tenant demo --field instance.generation; say "$OUT")
cs demo "$(crashwl crash3 1 11s)"
sleep 0.5
nx view workload crash3 --tenant demo --field diagnosis.target_rev; T3=$OUT
G1=$(nx view workload crash3 --tenant demo --field instance.generation; say "$OUT")
nx decisions --from 1.0 --tenant demo --workload crash3; say "$OUT" | grep -E 'needs a new generation|replaces' | cut -c1-200 | while read -r l; do note "X3: $l"; done
note "X3 0.5 s after a revision that changes only ready_within: generation $G0 -> $G1; the open diagnosis names revision $T3"
case $OUT in *"needs a new generation"*) note "X3 ready_within is not taken live: the revision started a new generation, so this case tests nothing" ;; *) if [ "$T3" = 1.2 ]; then note "X3 the diagnosis names revision 1.2 with the facts of a generation started for revision 1.1 (no decision says revision 1.2 needs a new generation): by design for a field taken live"; else held "X3 the diagnosis still names revision $T3"; fi ;; esac
stopfake; kill9
fi
say "== X4: no fault: K crash loops, each given a second revision while its reports arrive"
# Each invocation opens its own read of the store. A report invokes instances, diagnoses and
# outcomes for the workload; if the second revision commits after instances has read and
# before diagnoses reads, diagnoses sees the new revision beside the old generation's reports.
K=${K:-40}
B=$W/x4
up "$B" || exit 2
tenant demo >/dev/null
sc=""; for i in $(seq 1 "$K"); do sc="$sc${sc:+,}r$i=exit:1"; done
node "$B.f" "$sc"
for i in $(seq 1 "$K"); do cs demo "$(crashwl "r$i" 1)"; done
sleep 4
for i in $(seq 1 "$K"); do cs demo "$(crashwl "r$i" 2)"; done
sleep 5
hit=0; first=""
for i in $(seq 1 "$K"); do
	nx decisions --from 1.0 --tenant demo --workload "r$i"
	dn=$(say "$OUT" | grep -n 'R0102 replaces R0102' | head -1 | cut -d: -f1)
	gn=$(say "$OUT" | grep -n 'revision 1.2 needs a new generation' | head -1 | cut -d: -f1)
	if [ -n "$dn" ] && [ -n "$gn" ] && [ "$dn" -lt "$gn" ]; then
		hit=$((hit + 1))
		[ -z "$first" ] && first=$(nx decisions --from 1.0 --tenant demo --workload "r$i" --cause; say "$OUT" | grep -B1 -A3 'R0102 replaces R0102' | head -8 | cut -c1-210)
	fi
done
if [ "$hit" = 0 ]; then held "X4 in $K tries with no fault, no diagnosis for revision 1.2 was stored before the decision that starts its first generation"; else bad "X4 in $hit of $K tries with no fault, diagnoses replaced the open diagnosis for revision 1.2 before instances started a generation of it"; say "$first" | while read -r l; do note "X4 $l"; done; fi
stopfake; stop
summary
