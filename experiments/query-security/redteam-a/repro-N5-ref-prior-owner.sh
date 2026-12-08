#!/bin/zsh
# N5 (final retest): the reference view walks every reference made from the
# reader's objects' ids, including those made while the id belonged to another
# tenant; its cost shows how many the previous owner made (result is the same).
set -e
cd "$(dirname "$0")/.."
SP="${TMPDIR:-/tmp}/qs-rt-a"; mkdir -p "$SP"; F=9999-12-31T00:00:00Z
for n in 0 20000; do
  cp run/qs.db "$SP/R$n.db"
  sqlite3 "$SP/R$n.db" "INSERT INTO objects VALUES(310,'root/b',1,1,'b-to-a','{}','2026-11-15T00:00:00Z','2026-12-05T00:00:00Z'),(310,'root/a',1,1,'b-to-a','{}','2026-12-05T00:00:00Z','$F');"
  [ $n -gt 0 ] && sqlite3 "$SP/R$n.db" "WITH RECURSIVE s(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM s WHERE i<$((n-1))) INSERT INTO refs SELECT 310,'b-'||i,101,'2026-11-16T00:00:00Z','2026-12-01T00:00:00Z' FROM s;"
  for i in $(seq 21); do QS_DB="$SP/R$n.db" ./qs query --actor alice "SELECT count(*) FROM reference" | sed -n 's/.*elapsed=\([0-9.]*\)ms.*/\1/p'; done | sort -n | sed -n 11p | sed "s/^/prior-owner refs $n: median ms /"
done
