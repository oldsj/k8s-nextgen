#!/usr/bin/env bash
# halt3.sh W: two more cases on halt.sh's folders (W is halt.sh's work folder, run first).
#
#   H7  the finalize entry in the middle of a batch replayed over a database that is behind it:
#       the stand-in's folder (log to 12, the finalize entry at 11, a write at 12) with release
#       13's own database (applied to 9) put in place of the stand-in's, and no clean-stop
#       marker; release 13 started three times under each database check (rebuild, quick, off);
#       the files across the starts; then the stand-in: its rows against its own.
#   H6b (known) the store born at release 14 that release 13 rebuilt before it refused it: what
#       the stand-in then does with the database release 13's applier built.
set -u
S13=${S13:?} W=${1:?}
. "$S13/scripts/lib.sh"
R13=$B/ng13 R14=$B/ng14
PY=$S13/scripts/diffdump.py
FIN=$("$R14" log read --dir "$W/h14" --from 1 | grep '"type":"finalize"' | sed -n 's/.*"index":\([0-9]*\).*/\1/p' | head -1)
rest() {
	python3 -I - "$1/state.db" "$FIN" <<'PY'
import sqlite3, sys, pathlib
db = sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri() + "?mode=ro", uri=True)
fin = int(sys.argv[2])
def one(q, *a):
    try:
        r = db.execute(q, a).fetchone()
        return r[0] if r else None
    except Exception as e:
        return "(%s)" % e
print("    at rest: cluster version %s; applied index %s; store_log's highest index %s; the finalize entry in store_log: %s; in store_failed_entries: %s; stamp %s" % (
    one("select cluster_version from store_info where id = 1"), one("select applied_index from store_meta"), one("select max(idx) from store_log"),
    one("select count(*) from store_log where idx = ?", fin), one("select count(*) from store_failed_entries where idx = ?", fin),
    one("select release || ' at ' || idx from store_stamp")))
PY
}
say "== H7 the finalize entry (index $FIN) in the middle of a replayed batch, the database behind it"
for check in rebuild quick off; do
	c=$W/c7$check
	rm -rf "$c" "$c.out" "$c.err"
	cp -Rp "$W/h14" "$c"
	rm -f "$c"/state.db* "$c/CLEAN"
	cp -p "$W/h13/state.db" "$c/state.db"
	say " --db-check $check:"
	hashdir "$c" >"$c.hash.0"
	for i in 1 2 3; do
		: >"$c.err"
		if start "$c" "$R13" --db-check "$check"; then
			must "$c" "$R13" status
			say "  start $i: RELEASE 13 SERVES: $(say "$OUT" | grep -E '^(cluster_version|last)' | tr '\n' ' ')"
			stop
		else say "  start $i: exit $CODE: $(grep -h 'halt\|P05' "$c.err" | tail -1 | cut -c1-200)"; fi
		hashdir "$c" >"$c.hash.$i"
		say "    files changed since the start before: $(diff "$c.hash.$((i - 1))" "$c.hash.$i" | grep '^[<>]' | awk '{print $3}' | sort -u | tr '\n' ' ')"
	done
	rest "$c"
	: >"$c.err"
	if start "$c" "$R14"; then
		must "$c" "$R14" status
		say "  then the stand-in starts: $(say "$OUT" | grep -E '^(cluster_version|last|failed_entries)' | tr '\n' ' '); $(grep -ch 'rebuil' "$c.err") rebuild lines"
		stop
		dump "$c" "$c.dump"
		python3 -I "$PY" "$W/dump.h14" "$c.dump" 1 | grep -E '^TABLE|tables the same' | cut -c1-160 | sed 's/^/    /'
	else say "  THE STAND-IN DOES NOT START: exit $CODE: $(tail -2 "$c.err" | cut -c1-300)"; fi
done

say "== H6b the store born at 14, after release 13 rebuilt its database and refused it"
c=$W/born/c6.lost
if [ -d "$c" ]; then
	J=$W
	W=$W/born
	rest "$c"
	ls "$c" | tr '\n' ' '
	say
	: >"$c.err"
	if start "$c" "$R14"; then
		must "$c" "$R14" status
		say "  the stand-in starts on it: $(say "$OUT" | grep -E '^(cluster_version|last|failed_entries|last_stop)' | tr '\n' ' '); rebuild lines: $(grep -h 'rebuil' "$c.err" | cut -c1-200 | tr '\n' '|')"
		stop
		dump "$c" "$c.dump"
		dump "$W/c6" "$W/c6.dump"
		python3 -I "$PY" "$W/c6.dump" "$c.dump" 1 | grep -E '^TABLE|tables the same' | cut -c1-160 | sed 's/^/    /'
	else say "  THE STAND-IN DOES NOT START: exit $CODE: $(tail -2 "$c.err" | cut -c1-300)"; fi
else say "  no $c: halt.sh's H6 did not run"; fi
say "== done"
