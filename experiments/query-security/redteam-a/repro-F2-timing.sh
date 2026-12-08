#!/bin/sh
# F2: timing side channel. Query time over a kind grows ~0.246us per hidden
# same-kind row of other tenants (plan = SCAN). Leaks the COUNT of another
# tenant's rows of a shared kind; present in modes v AND gv (same views).
# Uses COPIES of the fixture with varying hidden root/b instance counts; the
# builder's db and seed.go are untouched. No ANALYZE, so the seeded SCAN plan
# (hidden rows visited) is preserved.
SP="${TMPDIR:-/tmp}/qs-rt-a"; mkdir -p "$SP"
cd "$(dirname "$0")/.."
med() { sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}'; }
printf 'hidden_rows  median_ms\n'
for H in 0 5000 20000 40000 80000; do
  cp run/qs.db "$SP/h-$H.db"
  sqlite3 "$SP/h-$H.db" "DELETE FROM objects WHERE kind_id=2 AND id>=100000;"
  [ "$H" -gt 0 ] && sqlite3 "$SP/h-$H.db" "WITH RECURSIVE s(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM s WHERE i<$((H-1))) INSERT INTO objects SELECT 300000+i,'root/b',2,1,'f'||i,'{}','2026-11-30T00:00:00Z','9999-12-31T00:00:00Z' FROM s;"
  for r in $(seq 1 21); do
    QS_DB="$SP/h-$H.db" ./qs query --actor alice --mode v "SELECT count(*) FROM instance" 2>/dev/null | sed -n 's/.*elapsed=\([0-9.]*\)ms.*/\1/p'
  done | med | xargs printf '%-12s %s ms\n' "$H"
done
