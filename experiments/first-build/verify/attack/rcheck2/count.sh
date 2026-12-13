#!/usr/bin/env bash
# count.sh VOLUME BACKUP: on the node, as root, with the writer stopped. Restores VOLUME to BACKUP
# alone with `nextgen volume restore`, and counts the rows of restore_tick stamped at or before
# the time the restore's plan states for that backup that are not there after it. It prints one
# line of counts and exits 0 when none is missing, 1 when one is, 2 when it could not count.
#
#   RC_PSQL      as for writer.sh
#   RC_TENANT    the volume's tenant (home)
#   RC_WORKLOAD  the database's workload, waited for after the restore (tasks-db)
#
# Rows stamped after the stated time and back after the restore were written between the stated
# time and the volume's snapshot: the fix states the instant before the snapshot, so a few are
# expected. Rows stamped at or before it and missing are what the check found: the stated time
# was restic's own, taken after the snapshot.
set -u
[ $# = 2 ] || { echo "usage: count.sh VOLUME BACKUP" >&2; exit 2; }
: "${RC_PSQL:?RC_PSQL is not set}"
V=$1 B=$2 T=${RC_TENANT:-home} W=${RC_WORKLOAD:-tasks-db}
psql_() { eval "$RC_PSQL"; }
D=$(mktemp -d /run/rcheck2.XXXXXX) && [ -n "$D" ] && [ -d "$D" ] || { echo "count: no folder could be made under /run" >&2; exit 2; }
stamps() { # every row's stamp, in UTC to the microsecond, sorted as text
	printf '%s\n' "SELECT to_char(t AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.US\"Z\"') FROM restore_tick ORDER BY t;" |
		psql_ | grep -E '^[0-9]{4}-' | sort
}
nextgen volume restore "$V" --only --tenant "$T" --from "$B" --plan >"$D/plan" 2>&1 || { echo "count: the plan exited $?:"; cat "$D/plan"; exit 2; }
AT=$(sed -n "s/^  volume $V: backup [0-9a-f]*, taken \([^;]*\);.*/\1/p" "$D/plan")
[ -n "$AT" ] || { echo "count: the plan states no time for $V:"; cat "$D/plan"; exit 2; }
stamps >"$D/before" && [ -s "$D/before" ] || { echo "count: no rows read before the restore"; exit 2; }
nextgen volume restore "$V" --only --tenant "$T" --from "$B" >"$D/restore" 2>&1 || { echo "count: the restore exited $?:"; cat "$D/restore"; exit 2; }
end=$(($(date +%s) + 600))
until [ "$(nextgen view workload "$W" --tenant "$T" --field outcome.state)" = converged ]; do
	[ "$(date +%s)" -ge "$end" ] && { echo "count: $W did not converge in 600 s after the lift"; exit 2; }
	sleep 2
done
end=$(($(date +%s) + 120))
until stamps >"$D/after" && [ -s "$D/after" ]; do
	[ "$(date +%s)" -ge "$end" ] && { echo "count: no rows read after the restore"; exit 2; }
	sleep 2
done
CUT=$(date -u -d "$AT" +%Y-%m-%dT%H:%M:%S.%6NZ) # Postgres stamps to the microsecond; truncated, t <= CUT is t <= AT
NEAR=$(date -u -d "@$(($(date -u -d "$AT" +%s) - 5))" +%Y-%m-%dT%H:%M:%S.000000Z)
awk -v c="$CUT" '$1 <= c' "$D/before" >"$D/le"
awk -v c="$CUT" '$1 > c' "$D/before" >"$D/gt"
awk -v c="$CUT" -v n="$NEAR" '$1 > n && $1 <= c' "$D/before" >"$D/near"
MISSING=$(comm -23 "$D/le" "$D/after" | wc -l | tr -d ' ')
BACK=$(comm -12 "$D/gt" "$D/after" | wc -l | tr -d ' ')
echo "count: $V backup $B, stated $AT; rows at or before it $(wc -l <"$D/le" | tr -d ' ') ($(wc -l <"$D/near" | tr -d ' ') in its last 5 s), missing after the restore $MISSING; rows after it $(wc -l <"$D/gt" | tr -d ' '), back after the restore $BACK"
[ "$MISSING" = 0 ] || { comm -23 "$D/le" "$D/after" | sed -n '1p;$p' | sed 's/^/count: missing, first and last: /'; }
rm -rf "$D"
[ "$MISSING" = 0 ]
