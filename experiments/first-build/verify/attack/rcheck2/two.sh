#!/usr/bin/env bash
# two.sh VOLUME BACKUP1 BACKUP2: on the node, as root, with the writer stopped. One restore at a
# time (plans/one-application.md, "Build log: one restore at a time, and what a restore does not
# bring back"). A restore of VOLUME alone to BACKUP1 is ended just after its delete, by the
# command's test hook, as a kill there would end it; then two runs start at once, one to BACKUP1
# (the command that began it, run again) and one to BACKUP2. It counts the rows of restore_tick
# before and after, and prints which backup the volume came back from.
#
#   RC_PSQL      as for writer.sh
#   RC_TENANT    the volume's tenant (home)
#   RC_WORKLOAD  the database's workload, waited for after the restore (tasks-db)
#   RC_TIMEOUT   each of the two runs' --timeout (300s)
#
# Exit 0 when exactly one run declared the volume again and ended 0, the other ended 2 and said
# nothing was written, and the volume holds the rows of the first run's backup: none stamped at
# or before its stated time missing, and none of the other backup's rows after it. Exit 1 when
# not, as when both declares are admitted; 2 when it could not count.
set -u
[ $# = 3 ] || { echo "usage: two.sh VOLUME BACKUP1 BACKUP2" >&2; exit 2; }
: "${RC_PSQL:?RC_PSQL is not set}"
V=$1 B1=$2 B2=$3 T=${RC_TENANT:-home} W=${RC_WORKLOAD:-tasks-db} TO=${RC_TIMEOUT:-300s}
psql_() { eval "$RC_PSQL"; }
D=$(mktemp -d /run/rcheck2.XXXXXX) && [ -n "$D" ] && [ -d "$D" ] || { echo "two: no folder could be made under /run" >&2; exit 2; }
stamps() { # every row's stamp, in UTC to the microsecond, sorted as text
	printf '%s\n' "SELECT to_char(t AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"') FROM restore_tick ORDER BY t;" |
		psql_ | grep -E '^[0-9]{4}-' | sort
}
stated() { # stated BACKUP: the time the restore's plan states for it
	nextgen volume restore "$V" --only --tenant "$T" --from "$1" --plan >"$D/plan" 2>&1 || { echo "two: the plan to $1 exited $?:" >&2; cat "$D/plan" >&2; return 1; }
	sed -n "s/^  volume $V: backup [0-9a-f]*, taken \([^;]*\);.*/\1/p" "$D/plan"
}
AT1=$(stated "$B1") && [ -n "$AT1" ] || exit 2
AT2=$(stated "$B2") && [ -n "$AT2" ] || exit 2
stamps >"$D/before" && [ -s "$D/before" ] || { echo "two: no rows read before the restore"; exit 2; }
NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_RESTORE_EXIT=deleted nextgen volume restore "$V" --only --tenant "$T" --from "$B1" >"$D/kill" 2>&1
k=$?
grep -q 'test hook: the command ends here, after deleted' "$D/kill" || { echo "two: the first run exited $k and did not end at the delete:"; cat "$D/kill"; exit 2; }
echo "two: a restore of $V to $B1 ended just after its delete (exit $k)"
nextgen volume restore "$V" --only --tenant "$T" --from "$B1" --timeout "$TO" >"$D/run1" 2>&1 &
p1=$!
nextgen volume restore "$V" --only --tenant "$T" --from "$B2" --timeout "$TO" >"$D/run2" 2>&1 &
p2=$!
wait "$p1"
e1=$?
wait "$p2"
e2=$?
BS=("" "$B1" "$B2") ATS=("" "$AT1" "$AT2") ES=("" "$e1" "$e2")
for i in 1 2; do
	echo "two: run $i, --from ${BS[i]}, exited ${ES[i]}:"
	sed 's/^/  | /' "$D/run$i"
done
DECL=$(cat "$D/run1" "$D/run2" | grep -c '^declared again at index [1-9]')
end=$(($(date +%s) + 600))
until [ "$(nextgen view workload "$W" --tenant "$T" --field outcome.state)" = converged ]; do
	[ "$(date +%s)" -ge "$end" ] && { echo "two: $W did not converge in 600 s"; exit 2; }
	sleep 2
done
end=$(($(date +%s) + 120))
until stamps >"$D/after" && [ -s "$D/after" ]; do
	[ "$(date +%s)" -ge "$end" ] && { echo "two: no rows read after the restore"; exit 2; }
	sleep 2
done
FROM=""
for i in 1 2; do
	at=${ATS[i]} b=${BS[i]}
	CUT=$(date -u -d "$at" +%Y-%m-%dT%H:%M:%S.%6NZ) # Postgres stamps to the microsecond; truncated, t <= CUT is t <= AT
	awk -v c="$CUT" '$1 <= c' "$D/before" >"$D/le$i"
	awk -v c="$CUT" '$1 > c' "$D/before" >"$D/gt$i"
	m=$(comm -23 "$D/le$i" "$D/after" | wc -l | tr -d ' ')
	back=$(comm -12 "$D/gt$i" "$D/after" | wc -l | tr -d ' ')
	echo "two: backup $b, stated $at: rows at or before it $(wc -l <"$D/le$i" | tr -d ' '), missing after the restore $m; rows after it $(wc -l <"$D/gt$i" | tr -d ' '), back after the restore $back"
	# From this backup: none of its rows missing, and fewer rows after its time back than the
	# writer adds in 5 s (the stretch between the stated instant and the snapshot's freeze).
	[ "$m" = 0 ] && [ "$back" -lt 100 ] && FROM=$i
done
echo "two: rows before the restore $(wc -l <"$D/before" | tr -d ' '), after it $(wc -l <"$D/after" | tr -d ' '); declares admitted $DECL"
rc=0
case "$e1 $e2" in
"0 2") WIN=1 LOSE=2 ;;
"2 0") WIN=2 LOSE=1 ;;
*) WIN="" LOSE="" rc=1 ;;
esac
if [ -n "$WIN" ]; then
	grep -q 'nothing was written' "$D/run$LOSE" || { echo "two: run $LOSE, refused, does not say nothing was written"; rc=1; }
	[ "$FROM" = "$WIN" ] || rc=1
fi
[ "$DECL" = 1 ] || rc=1
if [ -n "$FROM" ]; then
	echo "two: the volume came back from backup ${BS[FROM]}, the one run $FROM asked for"
else
	echo "two: the rows match neither backup"
fi
if [ "$rc" = 0 ]; then
	echo "two: one restore at a time held: run $WIN was admitted and ended 0, run $LOSE was refused with exit ${ES[LOSE]} and wrote nothing, and $V came back from run $WIN's backup"
else
	echo "two: one restore at a time did not hold: exits $e1 and $e2, declares admitted $DECL"
fi
rm -rf "$D"
exit "$rc"
