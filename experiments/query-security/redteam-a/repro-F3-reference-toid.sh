#!/bin/sh
# F3: the reference view's to_id is gated by the referrer's visibility, not the
# target's. A visible object that references a hidden, non-offered object leaks
# that object's id/existence. Uses a COPY with one added ref api(101,root/a) ->
# billing(201,root/b, hidden, not offered). Not triggered by the stock fixture.
SP="${TMPDIR:-/tmp}/qs-rt-a"; mkdir -p "$SP"
cd "$(dirname "$0")/.."
cp run/qs.db "$SP/ref.db"
sqlite3 "$SP/ref.db" "INSERT INTO refs VALUES(101,'peer',201,'2026-11-15T00:00:00Z','9999-12-31T00:00:00Z');"
echo "alice sees to_id=201 (a hidden root/b object id) though she cannot read it:"
QS_DB="$SP/ref.db" ./qs query --actor alice --mode v "SELECT * FROM reference WHERE field='peer'"
