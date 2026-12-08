#!/bin/sh
# N3 (fix round): ref_owner.from_tenant is set once, by an AFTER INSERT trigger, from
# the referrer's EARLIEST version (LIMIT 1 on objects_id). Three ordinary histories
# make alice (root/a) read bob's (root/b) reference rows, in every mode:
#  A: object moved to root/b by a new version, reference created AFTER the move;
#  B: object moved in place (UPDATE tenant) after its reference was created;
#  C: id retired in root/a and reused by a root/b object that then adds a reference.
SP="${TMPDIR:-/tmp}/qs-rt-a"; mkdir -p "$SP"; cd "$(dirname "$0")/.."
cp run/qs.db "$SP/mv.db"
sqlite3 "$SP/mv.db" "
INSERT INTO objects VALUES(260,'root/a',1,1,'mover','{}','2026-11-15T00:00:00Z','2026-12-05T00:00:00Z');
INSERT INTO objects VALUES(260,'root/b',1,1,'mover','{}','2026-12-05T00:00:00Z','9999-12-31T00:00:00Z');
INSERT INTO refs VALUES(260,'bob-dep-after-move',101,'2026-12-06T00:00:00Z','9999-12-31T00:00:00Z');
INSERT INTO objects VALUES(270,'root/a',1,1,'inplace','{}','2026-11-15T00:00:00Z','9999-12-31T00:00:00Z');
INSERT INTO refs VALUES(270,'bob-dep-inplace',101,'2026-11-16T00:00:00Z','9999-12-31T00:00:00Z');
UPDATE objects SET tenant='root/b' WHERE id=270;
INSERT INTO objects VALUES(280,'root/a',1,1,'old','{}','2026-11-15T00:00:00Z','2026-11-20T00:00:00Z');
INSERT INTO objects VALUES(280,'root/b',1,1,'bobs-new','{}','2026-11-25T00:00:00Z','9999-12-31T00:00:00Z');
INSERT INTO refs VALUES(280,'bob-dep-reused-id',101,'2026-11-26T00:00:00Z','9999-12-31T00:00:00Z');"
for m in v g gv; do echo "alice, mode $m:"; QS_DB="$SP/mv.db" ./qs query --actor alice --mode $m "SELECT from_id, field, to_id FROM reference WHERE field LIKE 'bob%'"; done
echo "bob (current owner):"; QS_DB="$SP/mv.db" ./qs query --actor bob "SELECT from_id, field, to_id FROM reference WHERE field LIKE 'bob%'"
