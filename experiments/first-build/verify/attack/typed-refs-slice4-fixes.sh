#!/bin/bash
# Typed references, slice 4: slice 3's findings as fixed (plans/typed-references.md, "Build
# log: slice 4", "Slice 3's findings, fixed first"). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice4-fixes.sh
#
# retiringSince (R0303 and R0302 read a retiring workload's mounts from just before its
# retirement began). pg mounting db runs on the fake node n1; the node goes; pg is deleted and
# stays retiring with its instance placed.
# F1  two migrations of the seed kind workload (fields zz, then yy), each rewriting retiring pg:
#     delete volume db refused R0303; pg2 mounting db refused R0302.
# F2  then a restart: the same.
# F3  pg made again under its name (a new identity, mounting db2) and deleted again while the
#     first pg still retires: delete db still refused R0303, naming the first pg.
# checkTenantDefault (a change to a tenant's default that leaves a live route relying on it
# with no live gateway is refused R0206).
# T1  route p in root/demo relies on demo's default edge; p deleted (retiring), then demo's
#     default cleared: applies.
# T2  nested: tenant x (object in root/demo) defaults to edge, route deep in root/demo/x relies
#     on it. x's default moved to nope, in root/demo: refused R0206 naming deep. demo's default
#     cleared in the root, with no route of root/demo relying on it: applies.
# T3  demo's default moved to a gateway made in the same changeset: applies.
# T4  demo's default deleted with its gateway in one changeset while a route relies on it.
# T5  tenant demo's object deleted while route p2 in root/demo relies on its default, then put
#     again with a gateway that does not exist (an insert, which the check does not read).
# T6  500 routes in root/demo on demo's default: time the plan of a move to nope (refused) and
#     to a live gateway.
. "$(dirname "$0")/typed-refs-slice4-common.sh"
B=$W/f
start "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P volume db2 "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
committed || { say "setup refused: $OUT"; exit 2; }
fake "$B.f1" "pg=ok"
waitlog "$B.f1/log" '^volume demo/db attached$' 30 || { say "the fake node never attached db: $(tail -5 "$B.f1/log")"; exit 2; }
sleep 1
killfake
PG=$(idof workload pg demo)
cs demo "$(Dl workload pg)"
committed || { say "delete pg refused: $OUT"; exit 2; }
# mig FIELD: a person adds FIELD to the seed kind workload, with a default step.
mig() {
	local cl cv cp dg fs
	nx get kind workload --tenant root --field class; cl=$OUT
	nx get kind workload --tenant root --field converges; cv=$OUT
	nx get kind workload --tenant root --field copies; cp=$OUT
	nx get kind workload --tenant root --field diagnoses; dg=$OUT
	nx get kind workload --tenant root --field fields
	fs=$(say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f.append({"name": sys.argv[1], "type": {"base": "string", "max_len": 8}, "default": "", "effect": "live"}); print(json.dumps(f))' "$1")
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "workload", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": [{"step": "default", "field": "%s", "value": "x"}]}}]}\n' \
		"$cl" "$cv" "$cp" "$dg" "$fs" "$1" >"$W/mig-$1.json"
	nx apply -f "$W/mig-$1.json" --tenant root
}
r0303() {
	csplan demo "$(Dl volume db)"
	has 'error[R0303] db: db is attached by pg, which is retiring' && held "$1 delete volume db: R0303" || bad "$1 delete volume db plans without R0303: $(say "$OUT" | grep -E '^error|^- ' | head -2 | tr '\n' '|')"
	csplan demo "$(P workload pg3 "{$IMG, \"mounts\": [$(m db /data)], \"secrets\": []}")"
	has 'error[R0302]' && held "$1 pg3 mounting db: R0302" || bad "$1 pg3 mounting db plans without R0302: $(say "$OUT" | grep -E '^error' | head -2 | tr '\n' '|')"
}

say "== F1: two migrations of the workload kind"
mig zz
note "migration zz: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -1)"
mig yy
note "migration yy: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -1)"
nx history --id "$PG"
note "pg's history: $(say "$OUT" | grep -cE 'rev ') revisions; state $(nx get --id "$PG" --field state; say "$OUT")"
r0303 F1
say "== F2: a restart after the migrations"
stop
start "$B" || exit 2
r0303 F2
say "== F3: pg made again, and deleted again, while the first pg retires"
cs demo "$(P workload pg "$(wl "[$(m db2 /data)]" "[]")")"
note "pg made again: $(say "$OUT" | grep -E 'error|committed' | head -1)"
PG2=$(idof workload pg demo)
cs demo "$(Dl workload pg)"
note "deleted again: $(say "$OUT" | grep -E 'error|committed' | head -1); second pg $PG2 is $(nx get --id "$PG2" --field state; say "$OUT")"
r0303 F3
csplan demo "$(Dl volume db2)"
note "F3 delete volume db2 (the second pg, never placed, mounted it): $(say "$OUT" | grep -E '^error|^- ' | head -1)"
stop

say "== T: a tenant's default"
B2=$W/t
start "$B2" || exit 2
secretset dns root k
DOM='{"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "credential": "dns"}'
TN() { printf '{"description": "t"%s}' "${1:+, \"gateway\": \"$1\"}"; }
RT() { printf '{"host": "%s.home.example.com", "to": "page", "port": 8080, "who": "public"%s}' "$1" "${2:+, \"gateway\": \"$2\"}"; }
PAGE="{$IMG, \"ports\": [{\"port\": 8080}]}"
cs root "$(gw edge n1 192.0.2.10)" "$(gw edge2 n1 192.0.2.11)" "$(P domain home "$DOM")" "$(P tenant demo "$(TN edge)")"
committed || { say "setup refused: $OUT"; exit 2; }
cs root/demo "$(P workload page "$PAGE")" "$(P route p "$(RT p)")" "$(P tenant x "$(TN edge)")"
committed || { say "setup root/demo refused: $OUT"; exit 2; }
cs root/demo/x "$(P workload page "$PAGE")" "$(P route deep "$(RT deep)")"
committed || { say "setup root/demo/x refused: $OUT"; exit 2; }

say "-- T1"
csplan root "$(P tenant demo "$(TN)")"
has 'error[R0206] p.gateway' && held "T1 (control) clearing demo's default with p relying on it: R0206 naming p" || bad "T1 control: $(say "$OUT" | grep -E '^error|committed' | head -2 | tr '\n' '|')"
cs root/demo "$(Dl route p)"
committed || note "delete route p: $OUT"
nx get route p --tenant root/demo
note "route p after its delete: exit $CODE"
csplan root "$(P tenant demo "$(TN)")"
has 'error' && bad "T1 with p retiring, clearing demo's default is refused: $(say "$OUT" | grep '^error' | head -2 | tr '\n' '|')" || held "T1 with p retiring, clearing demo's default plans"

say "-- T2"
csplan root/demo "$(P tenant x "$(TN nope)")"
has 'error[R0206] deep.gateway' && has 'route deep in root/demo/x' && held "T2 x's default moved to nope: R0206 naming deep in root/demo/x" || bad "T2: $(say "$OUT" | grep -E '^error|route deep|committed' | head -3 | tr '\n' '|')"
cs root "$(P tenant demo "$(TN)")"
committed && held "T2b demo's default cleared (no route of root/demo relies on it; deep relies on x)" || bad "T2b: $(say "$OUT" | grep '^error' | head -2 | tr '\n' '|')"
cs root "$(P tenant demo "$(TN edge)")"

say "-- T3"
cs root/demo "$(P route p2 "$(RT p2)")"
committed || note "route p2: $(say "$OUT" | grep '^error' | head -1)"
csplan root "$(gw edge3 n1 192.0.2.13)" "$(P tenant demo "$(TN edge3)")"
has 'error' && bad "T3 demo's default moved to edge3 made in the same changeset is refused: $(say "$OUT" | grep '^error' | head -2 | tr '\n' '|')" || held "T3 demo's default moved to edge3 made in the same changeset plans"

say "-- T4"
cs root "$(gw edge4 n1 192.0.2.14)" "$(P tenant demo "$(TN edge4)")"
committed || note "demo on edge4: $(say "$OUT" | grep '^error' | head -1)"
csplan root "$(Dl gateway edge4)" "$(P tenant demo "$(TN edge4)")"
note "T4 plan: $(say "$OUT" | grep -E '^error|route p2' | head -3 | tr '\n' '|')"
has 'error' && held "T4 deleting demo's default gateway while p2 relies on it is refused" || bad "T4 deleting edge4 with demo still naming it plans"
csplan root "$(Dl gateway edge4)" "$(P tenant demo "$(TN edge)")"
has 'error' && bad "T4b deleting edge4 and moving demo to edge in one changeset refused: $(say "$OUT" | grep '^error' | head -2 | tr '\n' '|')" || held "T4b deleting edge4 and moving demo to edge in one changeset plans"
cs root "$(P tenant demo "$(TN edge)")"

say "-- T5: delete tenant demo's object while routes rely on its default"
csplan root "$(Dl tenant demo)"
note "T5 plan of delete tenant demo: exit $CODE: $(say "$OUT" | grep -E '^error|^- |committed' | head -3 | tr '\n' '|')"
if [ "$CODE" = 0 ] && ! has 'error'; then
	cs root "$(Dl tenant demo)"
	note "delete tenant demo: $(say "$OUT" | grep -E 'error|committed' | head -1)"
	if committed; then
		bad "T5 tenant demo's object is deleted while route p2 in root/demo relies on its default; nothing names p2"
		cs root "$(P tenant demo "$(TN nope)")"
		committed && bad "T5b tenant demo's object put again with gateway nope (an insert) while p2 relies on it: applies" || held "T5b put again with nope: $(say "$OUT" | grep '^error' | head -1)"
	fi
else
	held "T5 delete tenant demo is refused while it has objects: $(say "$OUT" | grep '^error' | head -1 | cut -c1-200)"
fi

say "-- T6: 500 routes on demo's default"
B3=$W/t6
stop
start "$B3" || exit 2
secretset dns root k
cs root "$(gw edge n1 192.0.2.10)" "$(gw edge2 n1 192.0.2.11)" "$(P domain home "$DOM")" "$(P tenant demo "$(TN edge)")"
f=$W/r500.json
{
	printf '{"changes": [%s' "$(P workload page "$PAGE")"
	for i in $(seq 1 500); do printf ', %s' "$(P route "r$i" "$(RT "r$i")")"; done
	printf ']}\n'
} >"$f"
nx apply -f "$f" --tenant root/demo
note "500 routes: $(say "$OUT" | grep -E 'error|committed' | head -1)"
printf '{"changes": [%s]}\n' "$(P tenant demo "$(TN nope)")" >"$W/t6a.json"
printf '{"changes": [%s]}\n' "$(P tenant demo "$(TN edge2)")" >"$W/t6b.json"
for k in 1 2; do
	t0=$(python3 -I -c 'import time; print(time.time())'); nx plan -f "$W/t6a.json" --tenant root; t1=$(python3 -I -c 'import time; print(time.time())')
	A=$(python3 -I -c "print(int(($t1-$t0)*1000))")
	c=$(say "$OUT" | grep -c '^error\[R0206\]')
	m=$(say "$OUT" | grep -o 'and [0-9]* more routes' | head -1)
	t0=$(python3 -I -c 'import time; print(time.time())'); nx plan -f "$W/t6b.json" --tenant root; t1=$(python3 -I -c 'import time; print(time.time())')
	Bm=$(python3 -I -c "print(int(($t1-$t0)*1000))")
	note "run $k: move to nope: $A ms, $c R0206 lines, '$m'; move to edge2: $Bm ms"
done
[ "$c" = 8 ] && [ "$m" = "and 492 more routes" ] && held "T6 the refusal names 8 routes and counts 492 more" || bad "T6 $c lines, '$m'"
stop
summary
