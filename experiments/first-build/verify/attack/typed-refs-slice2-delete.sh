#!/bin/bash
# Typed references, slice 2: delete paths that might skip the one rule (P0301), against what
# release 2's R0303 refused (plans/typed-references.md, decision 6; "What an independent
# verifier should attack", item 2). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen NEXTGEN_R2=/path/to/nextgen-r2 W=/empty/dir bash verify/attack/typed-refs-slice2-delete.sh
#
# R. A volume deleted while the workload that attached it is retiring but not gone: the fake
#    node runs pg with volume db, then goes away, so pg's instance stays placed and pg stays
#    retiring after its delete. Release 2 refused the volume's delete (R0303: its attach map
#    held every workload not retired). The reference rule reads only live referrers' sets, and
#    a retiring workload holds none. Then a new volume db is made under the same name, and the
#    node comes back: what is it given, and what does get workload pg show?
# R3. (Added in slice 3.) pg and db deleted in one changeset with the node away; then a new db,
#    and workloads pg2 and a new pg mounting it: R0302 must not count retiring pg's old db.
# S. Secret paths besides delete: secret destroy of a version a workload runs; a tenant's
#    delete; a delete of a referred-to secret in a changeset that also deletes the workload.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
: "${NEXTGEN_R2:?give NEXTGEN_R2, a release 2 binary}"
R3=$NEXTGEN

# scenario BIN DIR: pg on the fake node, the node gone, pg deleted; then the volume's delete.
# Prints the delete's output; leaves the server running.
scenario() {
	NEXTGEN=$1
	start "$2" || exit 2
	tenant demo >/dev/null
	secretset pgpass demo pw
	cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[$(s pgpass /run/secrets/pgpass)]")")"
	committed || { say "setup refused: $OUT"; exit 2; }
	fake "$2.f1" "pg=ok"
	waitlog "$2.f1/log" '^volume demo/db attached$' 30 || { say "the fake node never attached db: $(tail -5 "$2.f1/log")"; exit 2; }
	waitlog "$2.f1/log" 'pg/0' 30
	sleep 1
	killfake
	nx get workload pg --tenant demo --field id
	PGID=$OUT
	cs demo "$(Dl workload pg)"
	committed || { say "delete pg refused: $OUT"; exit 2; }
	sleep 1
	nx get --id "$PGID" --field state
	PGSTATE=$OUT
	nx delete volume db --tenant demo
	DELOUT=$OUT
	DELCODE=$CODE
}

say "== R: a volume's delete while its workload is retiring (release 2, then release 3)"
scenario "$NEXTGEN_R2" "$W/r2"
note "release 2: pg is $PGSTATE; delete volume db exits $DELCODE: $(say "$DELOUT" | grep -E 'error|committed' | head -2)"
R2CODE=$DELCODE
stop
NEXTGEN=$R3
scenario "$R3" "$W/r3"
note "release 3: pg is $PGSTATE; delete volume db exits $DELCODE: $(say "$DELOUT" | grep -E 'error|committed' | head -2)"
if [ "$R2CODE" != 0 ] && [ "$DELCODE" = 0 ]; then
	bad "R1 delete volume db while workload pg is $PGSTATE (its instance still placed): release 2 refused it (R0303), this build commits it"
elif [ "$DELCODE" != 0 ]; then
	held "R1 delete volume db while workload pg is $PGSTATE is refused"
else
	held "R1 both releases commit the delete (no regression)"
fi
if [ "$DELCODE" = 0 ]; then
	nx get volume db --tenant demo --field id
	OLDDB=$(nx list volume --tenant demo >/dev/null; say "$OUT" | grep -E '^ *db ' | head -1)
	# A new db under the same name, while pg is still retiring.
	cs demo "$(P volume db "$V")"
	NEWOK=$IDX
	nx get volume db --tenant demo --field id
	NEWDB=$OUT
	note "a new volume db: committed at ${NEWOK:-refused}, id $NEWDB"
	# A new workload pg2 mounting the new db: R0302 by name still sees retiring pg.
	csplan demo "$(P workload pg2 "$(wl "[$(m db /data)]" "[]")")"
	note "plan of pg2 mounting the new db: $(say "$OUT" | grep -E 'error' | head -1)"
	has 'error[R0302]' && bad "R2 pg2 mounting the new volume db (no one attaches it) is refused R0302 by name, because retiring pg attached the old db (reachable under release 2 too, by one changeset deleting pg and db)" || held "R2 pg2 may mount the new db"
	nx get --id "$PGID"
	note "get --id pg (retiring): $(say "$OUT" | grep -E 'db|state' | head -4 | tr '\n' '|')"
	# The node comes back once its old session expires (about 60 s): pg's instance is
	# stopped and the old db set aside.
	# The same node directory (its key) comes back.
	F=$W/r3.f1
	n0=$(wc -l <"$F/log")
	for i in $(seq 1 16); do
		fake "$F" "pg=ok"
		sleep 5
		tail -n +$((n0 + 1)) "$F/log" | grep -q 'refused S0101' || break
		killfake
		n0=$(wc -l <"$F/log")
	done
	sleep 8
	stopfake
	note "the node, back: $(tail -n +$((n0 + 1)) "$F/log" | grep -E 'db|pg/0|refused' | head -6 | tr '\n' '|')"
	nx get --id "$PGID" --field state
	note "pg is now $OUT"
fi
stop

# R3 (added with slice 3's fix of R1 and of R2's finding): pg and db deleted in one changeset
# while the node is away, which both releases commit; then a new volume db and a workload pg2
# mounting it. A retiring workload's mounts are matched by the volume's identity, so retiring
# pg's old db does not count against the new one. A new workload named pg mounting the new db
# is admitted too: it is not the retiring pg.
say ""
say "== R3: a retiring workload's old volume and a new one of the same name"
NEXTGEN=$R3
start "$W/r3b" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
committed || { say "setup refused: $OUT"; exit 2; }
fake "$W/r3b.f1" "pg=ok"
waitlog "$W/r3b.f1/log" '^volume demo/db attached$' 30 || { say "the fake node never attached db: $(tail -5 "$W/r3b.f1/log")"; exit 2; }
sleep 1
killfake
cs demo "$(Dl workload pg)" "$(Dl volume db)"
committed && held "R3a pg and db deleted in one changeset with the node away: committed" || bad "R3a pg and db together: $OUT"
cs demo "$(P volume db "$V")"
committed || { say "the new db refused: $OUT"; exit 2; }
csplan demo "$(P workload pg2 "$(wl "[$(m db /data)]" "[]")")"
has 'error[R0302]' && bad "R3b pg2 mounting the new db is refused R0302 by retiring pg's old db: $OUT" || held "R3b pg2 may mount the new db while pg, which mounted the old db, retires"
csplan demo "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
has 'error[' && bad "R3c a new pg mounting the new db: $OUT" || held "R3c a new workload pg may mount the new db while the old pg retires"
stop

say ""
say "== S: secret paths"
NEXTGEN=$R3
start "$W/s" || exit 2
tenant demo >/dev/null
secretset sa demo aaa
secretset sa demo aab
cs demo "$(P workload w1 "$(wl "[]" "[$(s sa /run/secrets/a)]")")"
committed || { say "w1 refused: $OUT"; exit 2; }
nx get workload w1 --tenant demo
note "w1 runs $(say "$OUT" | grep -E 'secret_versions|sa' | head -3 | tr '\n' '|')"
nx secret destroy sa --version 2 --tenant demo
[ "$CODE" != 0 ] && held "S1 secret destroy of the version w1 runs is refused: $(say "$OUT" | grep error | head -1)" || bad "S1 secret destroy of the version w1 runs committed: $OUT"
nx secret destroy sa --version 1 --tenant demo
note "secret destroy of version 1 (not run): exit $CODE $(say "$OUT" | grep -E 'error|committed' | head -1)"
nx delete tenant demo --tenant root
[ "$CODE" != 0 ] && held "S2 delete tenant demo (holding sa and w1) is refused: $(say "$OUT" | grep error | head -1)" || bad "S2 delete tenant demo committed: $OUT"
cs demo "$(Dl secret sa)" "$(Dl workload w1)"
[ -z "$IDX" ] && has 'error[P0403]' && held "S3 delete secret sa with w1 in one changeset: refused P0403 only" || bad "S3 delete secret sa with w1: $OUT"
nx get workload w1 --tenant demo --field state
[ "$OUT" = live ] && held "S4 w1 still live after the refused changeset" || bad "S4 w1 is $OUT"
stop
summary
