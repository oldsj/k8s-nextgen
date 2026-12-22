#!/usr/bin/env bash
# After 3 s of load and a kill: what SQLite's own shared-memory header says of the write-ahead
# log: frames in it (mxFrame, offset 16) and frames copied to the database (nBackfill, offset 96).
. "$(dirname "$0")/lib.sh"
D=$V/d6; rm -rf "$D"; mkdir -p "$D"
start "$D/member" "$D/log.txt" || exit 1
load 3 8 "$D/a1.txt" 3s
status | grep -o '"applied":[0-9]*'
echo "live: mxFrame=$(od -An -tu4 -j16 -N4 "$D/member/state.db-shm" | tr -d ' ') nBackfill=$(od -An -tu4 -j96 -N4 "$D/member/state.db-shm" | tr -d ' ') db=$(stat -c %s "$D/member/state.db") wal=$(stat -c %s "$D/member/state.db-wal")"
sleep 2
echo "idle 2 s: mxFrame=$(od -An -tu4 -j16 -N4 "$D/member/state.db-shm" | tr -d ' ') nBackfill=$(od -An -tu4 -j96 -N4 "$D/member/state.db-shm" | tr -d ' ') db=$(stat -c %s "$D/member/state.db") wal=$(stat -c %s "$D/member/state.db-wal")"
grep -v 'listening\|features\|start:\|made a new' "$D/log.txt" | head -5
killm; rm -rf "$D"
