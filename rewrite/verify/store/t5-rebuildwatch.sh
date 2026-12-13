#!/usr/bin/env bash
# Whether the offline rebuild (no reader pool, no raft) checkpoints as it applies: the sizes of
# its database and write-ahead log while it runs. $1: a member folder with a whole log.
. "$(dirname "$0")/lib.sh"
D=$V/d5; rm -rf "$D"; mkdir -p "$D"
"$NGSTORE" rebuild --dir "$1" --out "$D/out.db" >"$D/out.txt" 2>&1 &
R=$!
while kill -0 $R 2>/dev/null; do echo "db=$(stat -c %s "$D/out.db" 2>/dev/null) wal=$(stat -c %s "$D/out.db-wal" 2>/dev/null)"; sleep 0.3; done
cat "$D/out.txt"; echo "after: db=$(stat -c %s "$D/out.db") wal=$(stat -c %s "$D/out.db-wal" 2>/dev/null)"
rm -rf "$D"
