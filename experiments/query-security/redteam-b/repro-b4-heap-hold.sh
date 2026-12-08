#!/bin/sh
# B4: one query of alice's holds ~63 MB of SQLite heap for its whole 200 ms
# (a sorted LIMIT 625 of 99 kB keys, then a cross join), re-issued as soon as
# it returns. bob's group_concat over his 5,000 instances fails with "out of
# memory" in some runs and is 3 to 5 times slower in the rest (SQLite frees
# other connections' page caches when the heap is near the limit).
. "$(dirname "$0")/lib.sh"
"$W/harness" pair -repeat 3s -n 1 -vsql "SELECT group_concat(name || node, ',') FROM instance" \
  -attack "SELECT count(*) FROM (SELECT printf('%.*c', 99000, 'x') || name AS k FROM instance ORDER BY k LIMIT 625) a, instance b, instance c"
