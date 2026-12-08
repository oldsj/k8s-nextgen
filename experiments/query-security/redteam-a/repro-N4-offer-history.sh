#!/bin/zsh
# N4 (final retest): an offer names an object id for all time, so the recipient
# reads, with --as-of, every past version of that id, including versions that
# belonged to a third tenant before a move, or an unrelated object before id reuse.
set -e
cd "$(dirname "$0")/.."
SP="${TMPDIR:-/tmp}/qs-rt-a"; mkdir -p "$SP"; cp run/qs.db "$SP/O.db"; F=9999-12-31T00:00:00Z
sqlite3 "$SP/O.db" "INSERT INTO tenants VALUES('root/c','root');
INSERT INTO objects VALUES(380,'root/c',4,1,'c-secret-db','{\"engine\":\"c-private\"}','2026-11-15T00:00:00Z','2026-12-05T00:00:00Z'),(380,'root/b',4,1,'b-db','{\"engine\":\"pg\"}','2026-12-05T00:00:00Z','$F');
INSERT INTO offers VALUES(380,'root/a','2026-12-06T00:00:00Z','$F');
INSERT INTO objects VALUES(390,'root/c',4,1,'c-reused-id','{\"engine\":\"c-old\"}','2026-11-10T00:00:00Z','2026-11-14T00:00:00Z'),(390,'root/b',4,1,'b-new','{}','2026-11-20T00:00:00Z','$F');
INSERT INTO offers VALUES(390,'root/a','2026-12-06T00:00:00Z','$F');"
for m in v g gv; do for T in 2026-11-12T00:00:00Z 2026-12-01T00:00:00Z; do
  echo "-- alice, $m, as of $T (root/c rows must not appear)"
  QS_DB="$SP/O.db" ./qs query --actor alice --mode $m --as-of $T "SELECT * FROM database WHERE id IN (380,390)"
done; done
