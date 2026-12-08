#!/bin/sh
# B2: while B1's call runs, the query's read transaction stays open, so a
# writer is locked out (rollback journal, the fixture's mode) and a WAL
# checkpoint cannot advance (WAL copy). Expect "database is locked" and
# checkpoint results 1|n|0 for the whole run, not just 200 ms.
. "$(dirname "$0")/lib.sh"
Q="SELECT count(*), instr(printf('%.*c', 800000, 'a'), printf('%.*c', 400000, 'a') || 'b') FROM workload"
echo "rollback journal:"
q alice v "$Q" & sleep 1
for i in 1 2 3; do sqlite3 "$QS_DB" "INSERT INTO tenants VALUES('rb-$i','root');" 2>&1 | head -1; sleep 1.5; done; wait
echo "WAL:"
sqlite3 "$QS_DB" 'PRAGMA journal_mode=wal' >/dev/null
q alice v "$Q" & sleep 1
for i in 1 2 3; do printf 'write + checkpoint (busy|log|done): '; sqlite3 "$QS_DB" "INSERT INTO tenants VALUES('wal-$i','root'); PRAGMA wal_checkpoint(TRUNCATE);"; sleep 1.5; done; wait
