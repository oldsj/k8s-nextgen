#!/usr/bin/env bash
# carry.sh W: the attacks on release 13's carry of a release 12 store (plans/release-13.md, slice
# S0). W holds make12.sh's store (W/r12, stopped clean). Every case works on a copy of it.
#
#   C1  the raise on a copy with no node connected: every table before and after, row by row
#   C2  a second start of release 13 on the carried copy: the tables again
#   C3  release 13 killed (-9) as soon as it says the finalize entry is written, and once before
#       it says so; then started again: one finalize entry, and the object tables against C1's
#   C4  the database lost (state.db* removed): release 13 rebuilds from release 12's log snapshot
#       and log, then raises: the object tables against C1's
#   C5  what the backups controller does on the carried store with a node at protocol 16: its
#       waits and `view volume` for a carried volume that declared no period, for a volume made
#       under release 13, and for the carried volume once its unchanged declaration is applied
#   C6  a release 12 binary on the carried store: its refusal, and which files it changed
#   C7  a release 13 whose seed adds a default, removes one, or makes the field required: each
#       refusal's words, the store's entries, and which files changed
set -u
S13=${S13:?} W=${1:?}
. "$S13/scripts/lib.sh"
OLD=$B/ng12 NEW=$B/ng13
[ -d "$W/r12" ] || die "no $W/r12: run make12.sh first"
PY=$S13/scripts/diffdump.py
# against DUMP: every table of C1's carried database against DUMP, by table. Two raises of one
# store differ in the finalize entry's index and time and in the new kind revisions' identities.
against() { python3 -I "$PY" "$W/dump.c1" "$1" 2 | cut -c1-330 | sed 's/^/  /'; }
nfinal() { "$NEW" log read --dir "$1" --from 1 | grep -c '"type":"finalize"'; }

say "== C1 the raise, no node"
rm -rf "$W/c1" "$W/c1.out" "$W/c1.err"
cp -Rp "$W/r12" "$W/c1"
E0=$(entries "$W/c1" "$NEW")
"$NEW" debug release-plan --dir "$W/c1" >"$W/c1.plan" 2>&1
say "release-plan exit $?; entries unchanged: $([ "$(entries "$W/c1" "$NEW")" = "$E0" ] && echo yes || echo NO); files changed by release-plan: $(hashdir "$W/c1" | diff "$W/hash.r12" - | grep -c '^[<>]')"
hashdir "$W/c1" | diff "$W/hash.r12" - | grep '^[<>]' | awk '{print "   " $1 " " $3}'
start "$W/c1" "$NEW" || die "release 13 did not start on the release 12 store: exit $CODE: $(tail -3 "$W/c1.err")"
sed -n '/brings this store forward/,/finalize written/p' "$W/c1.out" | grep -E 'backup_|newest_set|finalize written|cluster version' | cut -c1-200
fields "$W/c1" "$NEW" >"$W/c1.fields"
diff "$W/r12.fields" "$W/c1.fields" >/dev/null && say "C1 every volume's backup_every, backup_keep, newest_at and due_ms read as under release 12" || {
	say "C1 FIELDS DIFFER:"
	diff "$W/r12.fields" "$W/c1.fields"
}
must "$W/c1" "$NEW" status
say "$OUT" | grep -E '^(cluster_version|last|failed_entries|undeclared_reads)' | tr '\n' ' '
say
stop
say "finalize entries: $(nfinal "$W/c1"); the entries before it unchanged: $([ "$(entries "$W/c1" "$NEW" | head -n "$(say "$E0" | grep -c .)")" = "$E0" ] && echo yes || echo NO)"
dump "$W/c1" "$W/dump.c1"
say "-- every table, release 12's database against the carried one:"
python3 -I "$PY" "$W/dump.r12" "$W/dump.c1" 3

say "== C2 a second start"
start "$W/c1" "$NEW" || die "the second start: exit $CODE: $(tail -3 "$W/c1.err")"
sleep 1
stop
dump "$W/c1" "$W/dump.c1b"
say "finalize entries: $(nfinal "$W/c1")"
python3 -I "$PY" "$W/dump.c1" "$W/dump.c1b" 2
hashdir "$W/c1" >"$W/hash.c1"

say "== C3 a kill around the finalize entry"
for how in after before; do
	c=$W/c3$how
	rm -rf "$c" "$c.out" "$c.err"
	cp -Rp "$W/r12" "$c"
	NEXTGEN_TEST_HOOKS=1 "$NEW" server --dir "$c" --listen 127.0.0.1:0 --tokens "$W/tokens" --secret-key "$W/secrets.key" >>"$c.out" 2>>"$c.err" &
	p=$!
	if [ "$how" = after ]; then
		i=0
		until grep -q 'finalize written' "$c.out" 2>/dev/null; do
			i=$((i + 1))
			[ $i -gt 2000 ] && break
			sleep 0.005
		done
	else
		i=0
		until grep -q 'brings this store forward' "$c.out" 2>/dev/null; do
			i=$((i + 1))
			[ $i -gt 2000 ] && break
			sleep 0.002
		done
	fi
	kill -9 "$p" 2>/dev/null
	wait "$p" 2>/dev/null
	say "killed ($how it said finalize written): said finalize written: $(grep -c 'finalize written' "$c.out"); finalize entries in the log: $(nfinal "$c")"
	start "$c" "$NEW" || die "the start after the kill: exit $CODE: $(tail -3 "$c.err")"
	fields "$c" "$NEW" >"$c.fields"
	diff "$W/r12.fields" "$c.fields" >/dev/null && say "  fields as under release 12" || {
		say "  FIELDS DIFFER:"
		diff "$W/r12.fields" "$c.fields"
	}
	must "$c" "$NEW" status
	say "  $(say "$OUT" | grep -E '^(cluster_version|failed_entries)' | tr '\n' ' ')"
	stop
	say "  finalize entries after the next start: $(nfinal "$c"); $(grep -c 'rebuil' "$c.err") rebuild lines"
	dump "$c" "$W/dump.c3$how"
	against "$W/dump.c3$how"
done

say "== C4 the database lost, rebuilt by release 13 from release 12's log"
c=$W/c4
rm -rf "$c" "$c.out" "$c.err"
cp -Rp "$W/r12" "$c"
rm -f "$c"/state.db*
ls "$c/snap" 2>/dev/null | tr '\n' ' '
say
start "$c" "$NEW" || die "the start with no database: exit $CODE: $(tail -3 "$c.err")"
grep -h 'rebuil' "$c.out" "$c.err" | cut -c1-200 | head -3
fields "$c" "$NEW" >"$c.fields"
diff "$W/r12.fields" "$c.fields" >/dev/null && say "  fields as under release 12" || {
	say "  FIELDS DIFFER:"
	diff "$W/r12.fields" "$c.fields"
}
stop
dump "$c" "$W/dump.c4"
against "$W/dump.c4"

say "== C5 what the backups controller does on the carried store"
c=$W/c5
rm -rf "$c" "$c.out" "$c.err" "$W/agent5" "$W/agent5.log"
cp -Rp "$W/c1" "$c"
cp -Rp "$W/agent" "$W/agent5"
start "$c" "$NEW" || die "C5's start: exit $CODE"
fake "$c" "$NEW" "$W/agent5" --protocol 10-16
sleep 4
must "$c" "$NEW" apply -f "$W/new.json" --tenant a --no-wait
end=$((SECONDS + 40))
until nx "$c" "$NEW" get volume_backup new --tenant a --field newest && [ "$CODE" = 0 ] && [ -n "$OUT" ]; do
	[ "$SECONDS" -ge "$end" ] && { say "  (no backup of a/new after 40 s: $OUT)"; break; }
	sleep 0.3
done
sleep 2
nx "$c" "$NEW" waits
say "$OUT" | grep -E 'volume (data|new|late|logs|exact|bdata|off|heldvol)[:,]' | sed 's/^ *//' | cut -c1-230
for v in data new; do
	nx "$c" "$NEW" view volume "$v" --tenant a
	say "view volume $v: $(say "$OUT" | grep -E '^ *backup' | head -2 | tr -s ' ')"
	nx "$c" "$NEW" get volume_backup "$v" --tenant a --field due_ms
	due=$OUT
	nx "$c" "$NEW" get volume_backup "$v" --tenant a --field newest_at
	say "  $v: newest_at=$OUT due_ms=$due"
done
say "-- the unchanged declaration of data, planned on the carried store:"
nx "$c" "$NEW" plan -f "$W/data-again.json" --tenant a
say "$OUT" | cut -c1-240
say "-- and applied:"
nx "$c" "$NEW" apply -f "$W/data-again.json" --tenant a --no-wait
sleep 3
nx "$c" "$NEW" waits
say "$OUT" | grep -E 'volume data[:,]' | sed 's/^ *//' | cut -c1-230
nx "$c" "$NEW" view volume data --tenant a
say "view volume data: $(say "$OUT" | grep -E '^ *backup' | head -2 | tr -s ' ')"
nx "$c" "$NEW" get volume_backup data --tenant a --field due_ms
due=$OUT
nx "$c" "$NEW" get volume_backup data --tenant a --field newest_at
say "  data: newest_at=$OUT due_ms=$due"
must "$c" "$NEW" status
say "$(say "$OUT" | grep -E '^(undeclared_reads|failed_entries)' | tr '\n' ' ')"
stopnode
stop

say "== C6 a release 12 binary on the carried store"
c=$W/c6
rm -rf "$c" "$c.out" "$c.err"
cp -Rp "$W/c1" "$c"
hashdir "$c" >"$W/hash.c6.before"
E6=$(entries "$c" "$NEW")
if start "$c" "$OLD"; then
	say "RELEASE 12 STARTED ON THE CARRIED STORE"
	stop
else say "release 12 exited $CODE: $(tail -1 "$c.err" | cut -c1-260)"; fi
say "entries unchanged: $([ "$(entries "$c" "$NEW")" = "$E6" ] && echo yes || echo NO); files changed, added or removed:"
hashdir "$c" | diff "$W/hash.c6.before" - | grep '^[<>]' | awk '{print "   " $1 " " $3}'
if start "$c" "$NEW"; then
	fields "$c" "$NEW" >"$c.fields"
	diff "$W/r12.fields" "$c.fields" >/dev/null && say "release 13 then starts on it; fields as under release 12" || say "release 13 then starts; FIELDS DIFFER"
	stop
	dump "$c" "$W/dump.c6"
	against "$W/dump.c6"
else say "RELEASE 13 NO LONGER STARTS after release 12's refusal: exit $CODE: $(tail -2 "$c.err")"; fi

say "== C7 the refusals"
for v in removed added required; do
	c=$W/c7$v
	rm -rf "$c" "$c.out" "$c.err"
	cp -Rp "$W/r12" "$c"
	X=$B/ng13x_$v
	"$X" debug release-plan --dir "$c" >"$c.plan" 2>&1
	pc=$?
	say "$v: release-plan exit $pc: $(grep -E 'error\[' "$c.plan" | tr -s ' ' | tr '\n' ';' | cut -c1-330)"
	say "   after release-plan: entries unchanged: $([ "$(entries "$c" "$NEW")" = "$E0" ] && echo yes || echo NO); files changed: $(hashdir "$c" | diff "$W/hash.r12" - | grep '^[<>]' | awk '{print $3}' | sort -u | tr '\n' ' ')"
	rm -rf "$c"
	cp -Rp "$W/r12" "$c"
	if start "$c" "$X"; then
		say "   THE SERVER STARTED"
		stop
	else say "   server exit $CODE: $(grep -hE 'refuses|error\[' "$c.out" "$c.err" | tr -s ' ' | tr '\n' ';' | cut -c1-420)"; fi
	say "   after the server: entries unchanged: $([ "$(entries "$c" "$NEW")" = "$E0" ] && echo yes || echo NO); finalize entries: $(nfinal "$c"); files changed: $(hashdir "$c" | diff "$W/hash.r12" - | grep '^[<>]' | awk '{print $3}' | sort -u | tr '\n' ' ')"
	# and release 12 still opens it, with the same rows
	if start "$c" "$OLD"; then
		stop
		dump "$c" "$W/dump.c7$v"
		python3 -I "$PY" "$W/dump.r12" "$W/dump.c7$v" 1 | sed 's/^/   r12 again: /' | cut -c1-200
	else say "   RELEASE 12 NO LONGER STARTS on it: exit $CODE: $(tail -2 "$c.err")"; fi
done
say "== done"
