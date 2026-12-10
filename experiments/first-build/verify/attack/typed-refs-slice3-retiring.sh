#!/bin/bash
# No longer applies, since slice 1 of the controller model (plans/controllers.md): cases T1,
# T2 and T3 expect R0303, and now print DEFEATED by design. A delete of a volume that a
# retiring workload still mounts is accepted and waits for the workload, and a retiring
# object keeps its references until its tombstone, so nothing reads them from the history.
# verify/attack/controllers-slice1-migration.sh replaces this script.
#
# Typed references, slice 3: R0303's return (plans/typed-references.md, "Build log: slice 3",
# fix 2 and "Shortcuts"). A retiring workload's mounts are read from the reference history at
# the index before its current revision, which is its retirement "only if nothing writes the
# retiring workload again before it retires". Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice3-retiring.sh
#
# The scenario: workload pg mounting volume db runs on the fake node n1; the node goes away;
# pg is deleted, so it stays retiring with its instance placed.
# T1. delete volume db: refused R0303 (the control).
# T2. A person adds a field to the seed kind workload with a default step, in the root. The
#     migration rewrites every live and retiring workload, retiring pg too. Then delete volume
#     db.
# T3. On a copy of the store from before T2, the reference history is made to start after
#     pg's retirement (store_ref_history_from moved, the server started with --db-check off):
#     the fall-back by name refuses db's delete.
# T4. The node comes back, pg retires fully, and db's delete applies.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
copy() { rm -rf "$2" "$2.secrets.key"; cp -R "$1" "$2"; cp "$1.secrets.key" "$2.secrets.key"; }
B=$W/r
start "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
committed || { say "setup refused: $OUT"; exit 2; }
fake "$B.f1" "pg=ok"
waitlog "$B.f1/log" '^volume demo/db attached$' 30 || { say "the fake node never attached db: $(tail -5 "$B.f1/log")"; exit 2; }
sleep 1
killfake
PG=$(idof workload pg demo)
cs demo "$(Dl workload pg)"
committed || { say "delete pg refused: $OUT"; exit 2; }
I_RET=$IDX
nx get --id "$PG" --field state
note "pg is $OUT after its delete at $I_RET"

say "== T1: the control"
csplan demo "$(Dl volume db)"
has 'error[R0303] db: db is attached by pg, which is retiring' && held "T1 delete volume db while pg retires: refused R0303" || bad "T1: $(say "$OUT" | grep -E 'error|committed' | head -2)"
csplan demo "$(P workload pg2 "$(wl "[$(m db /data)]" "[]")")"
has 'error[R0302]' && held "T1b pg2 mounting db while pg retires: refused R0302" || bad "T1b: $(say "$OUT" | grep -E '^error' | head -2)"
stop
copy "$B" "$W/r-t3"
copy "$B" "$W/r-t4"
start "$B" || exit 2

say "== T2: a migration of the seed kind workload rewrites retiring pg"
nx get kind workload --tenant root --field class; cl=$OUT
nx get kind workload --tenant root --field converges; cv=$OUT
nx get kind workload --tenant root --field copies; cp=$OUT
nx get kind workload --tenant root --field diagnoses; dg=$OUT
nx get kind workload --tenant root --field fields
fs=$(say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f.append({"name": "zz", "type": {"base": "string", "max_len": 8}, "required": True, "effect": "live"}); print(json.dumps(f))')
printf '{"changes": [{"op": "put", "kind": "kind", "name": "workload", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [{"step": "default", "field": "zz", "value": "x"}]}}]}\n' \
	"$cl" "$cv" "$cp" "$dg" "$fs" >"$W/mig.json"
nx apply -f "$W/mig.json" --tenant root
note "the migration: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewritten|retiring|pg' | head -5 | tr '\n' '|')"
if [ "$CODE" = 0 ]; then
	nx get --id "$PG"
	note "pg after the migration: $(say "$OUT" | grep -E 'rev |state' | tr '\n' '|')"
	# The attach-once check reads the same history: a new workload mounting db while pg,
	# retiring, may still have it mounted.
	csplan demo "$(P workload pg2 "{$IMG, \"zz\": \"x\", \"mounts\": [$(m db /data)], \"secrets\": []}")"
	has 'error[R0302]' && held "T2b after the migration, pg2 mounting db (retiring pg may still have it mounted) is refused R0302" ||
		bad "T2b after a migration rewrote retiring pg, pg2 mounting db plans without R0302: $(say "$OUT" | grep -E '^error|^\+ ' | head -2 | tr '\n' '|')"
	csplan demo "$(Dl volume db)"
	note "plan of delete volume db: $(say "$OUT" | grep -E '^error|^- ' | head -2 | tr '\n' '|')"
	if has 'error[R0303]'; then
		held "T2 after a migration rewrote retiring pg, delete volume db is still refused R0303"
	else
		bad "T2 after a migration of the seed kind workload rewrote retiring pg (its instance still placed, db attached on its node), delete volume db plans without R0303: the history is read at the index before the migration, where pg's references are already cleared"
		cs demo "$(Dl volume db)"
		note "apply of delete volume db: $(say "$OUT" | grep -E 'error|committed' | head -1)"
	fi
else
	note "T2 not run: the migration was refused"
fi
stop

say "== T3: no reference history at pg's retirement (the fall-back by name)"
# Move where the history starts to after pg's retirement.
G=${I_RET%%.*}
N=${I_RET##*.}
sqlite3 "$W/r-t3/state.db" "UPDATE store_ref_history_from SET gen = $G, idx = $((N + 1)) WHERE id = 1;" || note "the update failed"
D=$W/r-t3
note "history now from: $(q 'SELECT gen, idx FROM store_ref_history_from')"
if start "$W/r-t3" --db-check off; then
	nx get workload pg --tenant demo --at "$I_RET"
	note "get pg --at $I_RET: $(say "$OUT" | grep -E 'references|not known' | head -2 | tr '\n' '|')"
	csplan demo "$(Dl volume db)"
	has 'error[R0303]' && held "T3 with no history at pg's retirement, delete volume db is refused R0303, by name" || bad "T3: $(say "$OUT" | grep -E 'error|^- ' | head -2 | tr '\n' '|')"
	stop
else
	note "T3 not run: the server did not start on the changed store"
fi

say "== T4: pg retires fully, then db goes (on a copy from before T2)"
start "$W/r-t4" || exit 2
F=$B.f1
n0=$(wc -l <"$F/log")
for i in $(seq 1 16); do
	fake "$F" "pg=ok"
	sleep 5
	tail -n +$((n0 + 1)) "$F/log" | grep -q 'refused S0101' || break
	killfake
	n0=$(wc -l <"$F/log")
done
for i in $(seq 1 30); do
	nx get --id "$PG" --field state
	[ "$OUT" = retired ] && break
	sleep 2
done
note "pg is $OUT; the node: $(tail -n +$((n0 + 1)) "$F/log" | grep -E 'db|pg/0' | head -4 | tr '\n' '|')"
cs demo "$(Dl volume db)"
if [ "$(nx get --id "$PG" --field state; say "$OUT")" = retired ]; then
	committed && held "T4 pg retired: delete volume db applies" || bad "T4 pg retired, delete volume db refused: $(say "$OUT" | grep error | head -2)"
else
	note "T4: pg did not retire in time; delete volume db: $(say "$OUT" | grep -E 'error|committed' | head -1)"
fi
stopfake
stop
summary
