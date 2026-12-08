#!/bin/bash
# B7 (new): one tenant keeps one of its 4 slots busy, back to back, with
# queries that each stop at the deadline. Rollback journal (the fixture's
# mode): a writer with busy_timeout 0 is refused almost every time; with a
# 1 s busy_timeout every write waits ~200 ms. WAL: writes go through, but
# wal_checkpoint(TRUNCATE) almost never succeeds and the WAL grows.
. "$(dirname "$0")/lib2.sh"
for k in 0 1; do cp "$QSDIR/run/qs.db" "$W/d$k.db"; echo "== rollback journal, busy_timeout 0, alice slots busy: $k"; QS_DB="$W/d$k.db" "$W/harness2" walhold -journal delete -exec pool -k $k -for 6s | grep -E 'TRUNCATE|latency'; done
cp "$QSDIR/run/qs.db" "$W/b1.db"; echo "== rollback journal, busy_timeout 1000, alice slots busy: 1"; RTB_BUSY_MS=1000 QS_DB="$W/b1.db" "$W/harness2" walhold -journal delete -exec pool -k 1 -for 6s | grep -E 'TRUNCATE|latency'
for k in 0 4; do cp "$QSDIR/run/qs.db" "$W/w$k.db"; echo "== WAL, alice slots busy: $k"; QS_DB="$W/w$k.db" "$W/harness2" walhold -exec pool -k $k -for 10s | tail -4; done
