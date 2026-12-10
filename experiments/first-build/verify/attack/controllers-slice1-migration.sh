#!/bin/bash
# The controller model, slice 1, attack 1, and the attack that replaces
# typed-refs-slice3-retiring.sh (which expects R0303 and fails by design at release 4).
# A kind migration rewrites a retiring referrer between the start of its retirement and its
# tombstone: the class of defect R0303 stood in for. Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice1-migration.sh
#
# The scenario: workload pg mounting volume db runs on the fake node n1; the node is stopped
# (SIGSTOP), so it reports nothing; pg is deleted and stays retiring with its instance placed.
# M1. The control: pg keeps mounts[0].volume -> db; a new workload mounting db is refused R0302.
# M2. A person adds a field to the seed kind workload with a default step. The migration
#     rewrites retiring pg. pg still holds its reference, in the store's table and in get.
# M3. delete volume db: accepted, and it waits for pg by identity. db is not set aside and no
#     tombstone is written while pg is retiring. A second migration, with db retiring too.
# M4. A new workload mounting db: refused. A new db and a new pg under the old names.
# M5. The node continues: the instance stops before the volume is set aside; pg then db
#     retire; no stored reference names a tombstoned object at any point.
. "$(dirname "$0")/controllers-slice1-common.sh"
B=$W/m
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
committed || { say "setup refused: $OUT"; exit 2; }
node "$B.f1" "pg=ok"
waitlog "$B.f1/log" '^volume demo/db attached$' 30 || { say "the fake node never attached db: $(tail -5 "$B.f1/log")"; exit 2; }
waitview 20 converged view workload pg --tenant demo --field outcome.state
PG=$(idof workload pg demo)
DB=$(idof volume db demo)
freeze
cs demo "$(Dl workload pg)"
committed || { say "delete pg refused: $OUT"; exit 2; }
note "pg is $(state "$PG") after its delete at $IDX"

say "== M1: the control"
nx get --id "$PG"
has "mounts[0].volume -> db $DB" && held "M1 retiring pg still lists mounts[0].volume -> db" || bad "M1 retiring pg lists no reference to db: $OUT"
csplan demo "$(P workload pg2 "$(wl "[$(m db /data)]" "[]")")"
has 'error[R0302]' && held "M1b pg2 mounting db while pg retires: refused R0302" || bad "M1b: $(say "$OUT" | grep -E '^error|^\+ ' | head -2 | tr '\n' '|')"

# migrate NAME: add a required field NAME to the seed kind workload, with a default step.
migrate() {
	local cl cv cp dg fs
	nx get kind workload --tenant root --field class; cl=$OUT
	nx get kind workload --tenant root --field converges; cv=$OUT
	nx get kind workload --tenant root --field copies; cp=$OUT
	nx get kind workload --tenant root --field diagnoses; dg=$OUT
	nx get kind workload --tenant root --field fields
	fs=$(say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f.append({"name": sys.argv[1], "type": {"base": "string", "max_len": 8}, "required": True, "effect": "live"}); print(json.dumps(f))' "$1")
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "workload", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [{"step": "default", "field": "%s", "value": "x"}]}}]}\n' \
		"$cl" "$cv" "$cp" "$dg" "$fs" "$1" >"$W/mig-$1.json"
	nx apply -f "$W/mig-$1.json" --tenant root
}

say "== M2: a migration of the seed kind workload rewrites retiring pg"
R0=$(nx get --id "$PG" --field rev; say "$OUT")
migrate zz
note "the migration: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -3 | tr '\n' '|')"
if [ "$CODE" != 0 ]; then
	note "M2 not run: the migration was refused"
else
	R1=$(nx get --id "$PG" --field rev; say "$OUT")
	[ "$R0" != "$R1" ] && held "M2 the migration rewrote retiring pg ($R0 to $R1), still $(state "$PG")" || bad "M2 the migration did not rewrite retiring pg (rev $R1)"
	nx get --id "$PG"
	has "mounts[0].volume -> db $DB" && held "M2a after the migration, pg still lists mounts[0].volume -> db" || bad "M2a after the migration pg lists no reference to db: $(say "$OUT" | sed -n '/references/,/fields/p' | tr '\n' '|')"
	n=$(sqlite3 "file:$D/state.db?mode=ro" "SELECT count(*) FROM store_refs WHERE hex(src) = upper(replace('$PG','-','')) AND hex(target) = upper(replace('$DB','-','')) AND obligation = 1;")
	[ "$n" = 1 ] && held "M2b the store holds one dependency reference from pg to db after the migration" || bad "M2b the store holds $n dependency references from pg to db after the migration"
	csplan demo "$(P workload pg2 "{$IMG, \"zz\": \"x\", \"mounts\": [$(m db /data)], \"secrets\": []}")"
	has 'error[R0302]' && held "M2c after the migration, pg2 mounting db is refused R0302" || bad "M2c after the migration, pg2 mounting db plans without R0302: $(say "$OUT" | grep -E '^error|^\+ ' | head -2 | tr '\n' '|')"
fi

say "== M3: delete volume db while the rewritten pg retires"
cs demo "$(Dl volume db)"
CS3=$(changeset)
if committed && has "db waits for workload pg $PG (retiring), through mounts[0].volume"; then
	held "M3 delete volume db is accepted and waits for pg by identity"
else
	bad "M3 delete volume db: $(say "$OUT" | grep -E 'error|committed|waits|retire' | head -3 | tr '\n' '|')"
fi
[ "$(state "$DB")" = retiring ] && held "M3a db is retiring, not retired, while pg retires" || bad "M3a db is $(state "$DB") while pg retires"
[ "$(outcome "$CS3")" = progressing ] && held "M3b the delete's outcome is progressing" || bad "M3b the delete's outcome is $(outcome "$CS3")"
migrate yy
note "a second migration, with db retiring: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten' | head -2 | tr '\n' '|')"
sleep 3
nx get --id "$PG"
has "mounts[0].volume -> db $DB" && held "M3c after a second migration, pg still lists its reference to db" || bad "M3c after a second migration pg lists no reference to db"
[ "$(state "$DB")" = retiring ] && held "M3d db is still retiring 3 s later" || bad "M3d db is $(state "$DB") while pg retires"
nx decisions --from 1.0 --target "$DB"
say "$OUT" | grep -q 'aside\|tombstone' && bad "M3e a decision sets db aside or retires it while pg retires: $OUT" || held "M3e no decision sets db aside or retires it while pg retires"
grep -q 'set aside' "$B.f1/log" && bad "M3f the node's log sets a volume aside while pg's instance is placed" || held "M3f the node's log has no set aside"
nodangle "M3g with both retiring"

say "== M4: the names again"
csplan demo "$(P workload w3 "{$IMG, \"zz\": \"x\", \"yy\": \"x\", \"mounts\": [$(m db /data)], \"secrets\": []}")"
has 'error[R0304]' && held "M4 a new workload mounting the retiring db is refused R0304" || bad "M4 a new workload mounting the retiring db: $(say "$OUT" | grep -E '^error|^\+ ' | head -2 | tr '\n' '|')"
cs demo "$(P volume db "$V")" "$(P workload pg "{$IMG, \"zz\": \"x\", \"yy\": \"x\", \"mounts\": [$(m db /data)], \"secrets\": []}")"
if committed; then
	PGN=$(idof workload pg demo)
	DBN=$(idof volume db demo)
	nx get --id "$PGN"
	has "mounts[0].volume -> db $DBN" && [ "$DBN" != "$DB" ] && held "M4a a new pg and db under the old names: the new pg refers to the new db ($DBN)" || bad "M4a the new pg's reference: $(say "$OUT" | grep -- '->')"
	nx get --id "$PG"
	has "mounts[0].volume -> db $DB" && held "M4b the retiring pg still refers to the old db" || bad "M4b the retiring pg's reference: $(say "$OUT" | grep -- '->')"
else
	note "M4a not run: a new pg and db under the old names was refused: $(say "$OUT" | grep error | head -2 | tr '\n' '|')"
fi

say "== M5: the node continues"
n0=$(wc -l <"$B.f1/log")
thaw
waitstate "$DB" retired 40 && held "M5 db retired once the node continued" || bad "M5 db is $(state "$DB") 40 s after the node continued; pg is $(state "$PG")"
[ "$(state "$PG")" = retired ] && held "M5a pg retired" || bad "M5a pg is $(state "$PG")"
nx decisions --from 1.0 --tenant demo
ORD=$(say "$OUT" | grep -nE "instance pg/0 stopped|tombstone workload pg|volume_node db node n1 aside|tombstone volume db" | cut -d: -f1 | tr '\n' ' ')
ORDS=$(say "$ORD" | tr ' ' '\n' | grep . | sort -n | tr '\n' ' ')
[ "$ORD" = "$ORDS" ] && [ "$(say "$ORD" | wc -w | tr -d ' ')" = 4 ] && held "M5b decisions in order: instance stopped, pg's tombstone, db aside, db's tombstone" || bad "M5b the decisions' order: $(say "$OUT" | grep -E 'stopped|tombstone|aside' | tr '\n' '|')"
L=$(tail -n +$((n0 + 1)) "$B.f1/log" | grep -nE 'pg/0.*(stop|end)|set aside' | head -6 | tr '\n' '|')
note "the node's log after it continued: $L"
[ "$(grep -c "volume demo/db set aside" "$B.f1/log")" = 1 ] && held "M5c the node set one db aside, once" || bad "M5c set aside lines: $(grep -c 'set aside' "$B.f1/log")"
nodangle "M5d at the end"
[ "$(outcome "$CS3")" != progressing ] && held "M5e the delete of db reads $(outcome "$CS3")" || bad "M5e the delete of db still reads progressing"
if [ -n "${PGN:-}" ]; then
	[ "$(state "$PGN")" = live ] && [ "$(state "$DBN")" = live ] && held "M5f the new pg and db are live" || bad "M5f the new pg is $(state "$PGN"), the new db $(state "$DBN")"
	waitlog "$B.f1/log" '^volume demo/db attached$' 5
	note "attached lines in the node's log: $(grep -c '^volume demo/db attached$' "$B.f1/log")"
fi
stopfake
stop
conf
summary
