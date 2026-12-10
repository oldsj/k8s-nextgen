#!/bin/bash
# The controller model, slice 2, attack 2's smallest case: a false C0102 from a change that
# is on its way. The build log says a decision under the audit trigger "waits up to 2 s for a
# trigger in flight and takes it as its cause if one arrives". This script delays one change
# in the feed by about half a second, with the stall-feed test fault, and runs the audit scan
# in that half second.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-audit.sh
#
# A1. The feed stops at the insert of workload late until one more entry is applied. The audit
#     scan starts; 0.6 s later another entry is applied, so the feed hands the insert over
#     inside the 2 s the audit's decision waits. HELD if the scan reports no missed trigger
#     and the first placement's cause is the change.
# A2. The control: the same with no fault. The change arrives before the scan.
# A3. The same stall, and the entry that ends it comes 4 s later, after the 2 s: the scan may
#     then fairly say the trigger was missed. Printed as a note.
. "$(dirname "$0")/controllers-slice2-common.sh"
run() { # run NAME FAULT DELAY: prints the scan's exit code, its C0102 count, the placement's cause
	local name=$1 fault=$2 delay=$3 B=$W/$1 code n cause
	if [ -n "$fault" ]; then upf "$fault" "$B" || exit 2; else up "$B" || exit 2; fi
	tenant demo >/dev/null
	cs demo "$(P workload first "$(wl "[]" "[]")")"
	node "$B.f" ""
	waitconv first demo || { say "first never converged"; exit 2; }
	audit; [ "$CODE" = 0 ] || { say "$name: the scan before the case is not clean: $OUT"; exit 2; }
	cs demo "$(P workload late "$(wl "[]" "[]")")"
	(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" audit --dir "$D" >"$W/$name.audit" 2>&1; echo $? >"$W/$name.code") &
	local apid=$!
	sleep "$delay"
	cs demo "$(P workload other "$(wl "[]" "[]")")"
	wait $apid
	code=$(cat "$W/$name.code"); n=$(grep -c C0102 "$W/$name.audit")
	nx decisions --from 1.0 --tenant demo --workload late --controller controller:instances --cause
	cause=$(say "$OUT" | grep 'cause:' | head -1 | sed 's/^ *//')
	RES="scan exit $code, $n C0102 lines; late's first placement: $cause; audit_decisions $(fig audit_decisions)"
	RCODE=$code
	grep -h 'stops at\|resumed' "$B.err" "$B.out" 2>/dev/null | head -2 | cut -c1-200 | while read -r l; do note "$name server: $l"; done
	stopfake; stop
}
say "== A1: a change handed over 0.6 s into the audit scan"
run a1 "runtime:stall-feed:late:1" 0.6
if [ "$RCODE" = 0 ]; then held "A1 $RES"; else bad "A1 the audit scan reports a missed trigger (C0102) for a change the feed handed over about 0.6 s later, inside the 2 s it says it waits: $RES"; fi
say "== A2: the control, no fault"
run a2 "" 0.6
ok "$RCODE" "A2 $RES"
say "== A3: the change handed over 4 s into the scan (past the 2 s)"
run a3 "runtime:stall-feed:late:1" 4
note "A3 $RES"
summary
