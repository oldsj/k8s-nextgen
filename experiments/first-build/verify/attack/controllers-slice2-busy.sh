#!/bin/bash
# The controller model, slice 2, attack 2: a false C0102. A busy cluster, with no test fault,
# while `nextgen audit` runs again and again. Every trigger is delivered, so an audit scan
# that decides anything has reported a missed trigger where there was none.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice2-busy.sh
#   SECS=60 PERSONS=1 WRITERS=8 PAUSE=20ms ...   # the load: people, writers each, for how long
#   NOTES=1 ...                                  # and a writer of notes beside them
#
# A fake node runs every workload. `nextgen load` writes new workloads, each of which needs a
# first placement (controller:instances) and later a converged outcome (controller:outcomes).
# The audit scan runs in a loop beside it. The script prints how many scans ran, how many
# ended with a decision, how many could not run, and the first C0102 lines. After the load:
# every workload written has an instance, and a last scan at rest decides nothing.
. "$(dirname "$0")/controllers-slice2-common.sh"
SECS=${SECS:-60}
WRITERS=${WRITERS:-8}
PAUSE=${PAUSE:-20ms}
PERSONS=${PERSONS:-1}
B=$W/b
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P workload first "$(wl "[]" "[]")")"
node "$B.f" ""
waitconv first demo || { say "the first workload never converged"; exit 2; }
audit
[ "$CODE" = 0 ] || { say "the scan before the load is not clean: $OUT"; exit 2; }
L0=$(last)
# NOTES=1: one more process writes objects of a person's kind as fast as it may. They place
# nothing, and each still invokes controller:outcomes and controller:retirement once.
if [ -n "${NOTES:-}" ]; then
	nx apply -f "$ROOT/examples/controllers/kind-note.json" --tenant demo
	t=$("$NEXTGEN" token add --file "$TOK" --person busynotes --role admin | tail -1)
	sleep 1
	NEXTGEN_TOKEN=$t nice -n 19 "$NEXTGEN" load --tenant demo --kind note --concurrency 16 --duration "${SECS}s" --prefix busyn --dir "$D" >"$W/notes.out" 2>&1 &
	NPID=$!
fi
# One writer process for each person, each with its own token: a person's share of waiting
# writes (Q0101) bounds one process, so more people means more entries a second.
LPIDS=""
for p in $(seq 1 "$PERSONS"); do
	t=$("$NEXTGEN" token add --file "$TOK" --person "busy$p" --role admin | tail -1)
	NEXTGEN_TOKEN=$t nice -n 19 "$NEXTGEN" load --tenant demo --concurrency "$WRITERS" --duration "${SECS}s" --prefix "busy$p" --pause "$PAUSE" --dir "$D" >"$W/load$p.out" 2>&1 &
	LPIDS="$LPIDS $!"
	LPID=$!
done
scans=0; dirty=0; norun=0
: >"$W/audits.out"
while kill -0 "$LPID" 2>/dev/null; do
	audit
	scans=$((scans + 1))
	case $CODE in
	0) ;;
	*) if has C0102; then dirty=$((dirty + 1)); else norun=$((norun + 1)); fi
	   printf '%s\n' "--- scan $scans, exit $CODE" "$OUT" >>"$W/audits.out" ;;
	esac
done
wait $LPIDS
[ -n "${NPID:-}" ] && wait "$NPID" && note "notes: committed $(sed -n 's/^committed //p' "$W/notes.out")"
L1=$(last)
note "load, $PERSONS people: committed $(cat "$W"/load*.out | sed -n 's/^committed //p' | awk '{s += $1} END {print s}') workloads, $(cat "$W"/load*.out | sed -n 's/^over-share refusals //p' | awk '{s += $1} END {print s}') over-share refusals, $(cat "$W"/load*.out | sed -n 's/^other errors //p' | awk '{s += $1} END {print s}') other errors"
note "entries $L0 -> $L1 in $SECS s; $scans audit scans beside it: $dirty with a decision, $norun that did not run"
note "status: audit_decisions $(fig audit_decisions), invocations_audit $(fig invocations_audit), controller_retries $(fig controller_retries), feed_resumes $(fig feed_resumes), feed_scans $(fig feed_scans), undeclared_reads $(fig undeclared_reads)"
note "the server's log: $(grep -hc 'readers are in use\|readers busy' "$B.out" "$B.err" | paste -sd+ - | bc) lines about busy readers, $(grep -hc 'read again later' "$B.out" "$B.err" | paste -sd+ - | bc) decisions refused and read again"
grep -h 'readers are in use\|readers busy' "$B.out" "$B.err" | head -2 | cut -c1-260 | while read -r l; do note "busy readers: $l"; done
grep -h 'C0102' "$W/audits.out" | head -5 | cut -c1-300 | while read -r l; do note "$l"; done
grep -v 'C0102\|objects scanned\|^---' "$W/audits.out" | sort | uniq -c | head -3 | while read -r l; do note "a scan that did not run: $l"; done
if [ "$dirty" = 0 ]; then held "no audit scan beside the load made a decision ($scans scans)"; else bad "$dirty of $scans audit scans beside a load with no fault reported a missed trigger (C0102)"; fi
if [ "$norun" = 0 ]; then held "every audit scan beside the load ran"; else note "$norun of $scans scans exited non-zero without a C0102 line (the scan could not run)"; fi
# The cause of each such decision, as stored.
nx decisions --from "$L0" --tenant demo --cause
say "$OUT" | grep -B1 'cause: the audit scan' | grep -v '^--' | head -6 | cut -c1-260 | while read -r l; do note "$l"; done
# At rest: every workload has an instance, and a scan decides nothing.
# Wait for the work the load left: every workload converged or failed.
n=0
while [ $n -lt 120 ]; do audit; [ "$CODE" = 0 ] && break; has C0102 && break; n=$((n + 1)); sleep 1; done
ok $CODE "a scan at rest after the load decides nothing" "$(say "$OUT" | grep C0102 | head -2)"
nx list workload --tenant demo
NW=$(say "$OUT" | grep -c .)
nx list instance --tenant demo
NI=$(say "$OUT" | grep -c .)
if [ "$NW" = "$NI" ]; then held "every one of $NW workloads has an instance"; else bad "$NW workloads and $NI instances after the load came to rest"; fi
stopfake
stop
summary
