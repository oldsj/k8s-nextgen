#!/bin/sh
# N1 (fix round): page-locality timing. After the tenant-leading index seek, alice's
# query no longer visits hidden rows, but it fetches her rows from table pages that
# other tenants' rows (of ANY kind) share when they were written at the same time.
# Same visible rows (50,005), same hidden total (50,000); only the interleaving differs.
# Works in v, g and gv (same views). Copies of the fixture; builder's files untouched.
SP="${TMPDIR:-/tmp}/qs-rt-a"; mkdir -p "$SP"; cd "$(dirname "$0")/.."
F="'{}','2026-11-30T00:00:00Z','9999-12-31T00:00:00Z'"
cp run/qs.db "$SP/C50.db"; cp run/qs.db "$SP/I50.db"
sqlite3 "$SP/C50.db" "DELETE FROM objects WHERE kind_id=2 AND id>=100000; WITH RECURSIVE s(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM s WHERE i<99999) INSERT INTO objects SELECT 100000+i, CASE WHEN i<50000 THEN 'root/a' ELSE 'root/b' END, 2,1,'f'||i,$F FROM s;"
sqlite3 "$SP/I50.db" "DELETE FROM objects WHERE kind_id=2 AND id>=100000; WITH RECURSIVE s(i) AS (SELECT 0 UNION ALL SELECT i+1 FROM s WHERE i<99999) INSERT INTO objects SELECT 100000+i, CASE i%2 WHEN 0 THEN 'root/a' ELSE 'root/b' END, CASE i%2 WHEN 0 THEN 2 ELSE 6 END,1,'f'||i,$F FROM s;"
med() { sort -n | awk '{a[NR]=$1} END{print a[int((NR+1)/2)]}'; }
for v in C50 I50; do
  for r in $(seq 1 15); do QS_DB="$SP/$v.db" ./qs query --actor alice "SELECT count(*) FROM instance" | sed -n 's/.*elapsed=\([0-9.]*\)ms.*/\1/p'; done | med | xargs printf "%s (hidden %s) median %s ms\n" "$v" "$([ $v = C50 ] && echo contiguous || echo 'interleaved, other kind')"
done
