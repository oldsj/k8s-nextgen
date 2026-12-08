#!/bin/sh
# N2 (fix round): reference's target-visibility EXISTS seeks objects by id and walks
# every past version of a HIDDEN target before failing. The row is (correctly) not
# returned, but its cost reveals the hidden object's version count (its owner's write
# activity). Copies: ref api(101) -> billing(201, root/b), with 0 vs 20,000 past versions.
SP="${TMPDIR:-/tmp}/qs-rt-a"; mkdir -p "$SP"; cd "$(dirname "$0")/.."
med() { sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}'; }
for n in 0 20000; do
  cp run/qs.db "$SP/RV$n.db"
  sqlite3 "$SP/RV$n.db" "INSERT INTO refs VALUES(101,'peer',201,'2026-11-15T00:00:00Z','9999-12-31T00:00:00Z');"
  [ $n -gt 0 ] && sqlite3 "$SP/RV$n.db" "WITH RECURSIVE s(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM s WHERE i<$((n-1))) INSERT INTO objects SELECT 201,'root/b',1,1,'billing','{}',strftime('%Y-%m-%dT%H:%M:%SZ','2026-11-01T00:00:00','+'||i||' seconds'),strftime('%Y-%m-%dT%H:%M:%SZ','2026-11-01T00:00:01','+'||i||' seconds') FROM s;"
  for r in $(seq 1 15); do QS_DB="$SP/RV$n.db" ./qs query --actor alice "SELECT count(*) FROM reference" | sed -n 's/.*elapsed=\([0-9.]*\)ms.*/\1/p'; done | med | xargs printf "hidden target versions %s: median %s ms\n" "$n"
done
