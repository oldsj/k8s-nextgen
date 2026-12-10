#!/bin/bash
# Typed references, slice 3: deleting a gateway, which this slice made possible, against every
# way a gateway is used (plans/typed-references.md, decision 6; "What an independent verifier
# should attack", items 2, 3 and 5). Each case prints HELD or DEFEATED, or a note where the
# plan names no rule.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice3-gwdelete.sh
#
# The store: gateways edge and edge2 on the fake node n1, domain home; tenant demo (object in
# the root) names edge; in root/demo routes page (no gateway, the tenant's default), api
# (names edge) and r2 (names edge2, while its tenant's default is edge); tenant x (object in
# root/demo) names edge, with route deep relying on it; tenant y (object in root/demo/x) names
# edge, with route deeper relying on it; a person's kind gk in root/demo whose object o1 in
# root/demo/x names edge.
#
# G1. delete gateway edge: refused, naming exactly api, demo, x, y and o1, each with its
#     tenant; nothing changes. delete gateway edge2: refused, naming r2 only.
# G2. Every referrer but demo repointed at edge2, one changeset per tenant; then one root
#     changeset that points demo at a gateway that does not exist (nope) and deletes edge.
#     Since slice 4 (the fix of this case) the changeset is refused R0206, naming route page
#     in root/demo, which relies on demo's default; the last index does not move. Then page
#     names edge2 itself, and the same changeset applies. The fake node; store_refs on the
#     stopped store (no row targets edge).
# G3. A route naming the retiring edge, and one relying on demo's unresolved default: R0206.
#     Gateway nope made later: demo's reference resolves; page, put back on demo's default,
#     is served through it.
# G4. edge made again under the same name: a new identity; api pointed at it reads the new
#     one; the fake node is given the new address. A delete and a put of one gateway in one
#     changeset.
# G5. History: get route api and get tenant demo --at indexes across the repoint and the
#     delete.
. "$(dirname "$0")/typed-refs-slice2-common.sh"

# prev I: the index before I ("G.N" or "N").
prev() { case $1 in *.*) say "${1%.*}.$((${1##*.} - 1))" ;; *) say $(($1 - 1)) ;; esac; }
start "$W/g" || exit 2
secretset dns root k
GW() { printf '{"node": "n1", "address": "%s"}' "$1"; }
DOM='{"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "credential": "dns"}'
TN() { printf '{"description": "t"%s}' "${1:+, \"gateway\": \"$1\"}"; }
RT() { printf '{"host": "%s.home.example.com", "to": "page", "port": 8080, "who": "public"%s}' "$1" "${2:+, \"gateway\": \"$2\"}"; }
PAGE="{$IMG, \"ports\": [{\"port\": 8080}]}"
cs root "$(P gateway edge "$(GW 192.0.2.10)")" "$(P gateway edge2 "$(GW 192.0.2.11)")" "$(P domain home "$DOM")" "$(P tenant demo "$(TN edge)")"
committed || { say "setup root refused: $OUT"; exit 2; }
cs root/demo "$(P workload page "$PAGE")" "$(P route page "$(RT page)")" "$(P route api "$(RT api edge)")" "$(P route r2 "$(RT r2 edge2)")" \
	"$(P tenant x "$(TN edge)")" "$(P kind gk '{"class": "declared", "fields": [{"name": "g", "type": {"base": "ref", "ref": "gateway"}, "effect": "live"}]}')"
committed || { say "setup root/demo refused: $OUT"; exit 2; }
cs root/demo/x "$(P workload page "$PAGE")" "$(P route deep "$(RT deep)")" "$(P tenant y "$(TN edge)")" "$(P gk o1 '{"g": "edge"}')"
committed || { say "setup root/demo/x refused: $OUT"; exit 2; }
cs root/demo/x/y "$(P workload page "$PAGE")" "$(P route deeper "$(RT deeper)")"
committed || { say "setup root/demo/x/y refused: $OUT"; exit 2; }
I0=$IDX
EDGE=$(idof gateway edge root)
EDGE2=$(idof gateway edge2 root)
API=$(idof route api root/demo)
R2=$(idof route r2 root/demo)
DEMO=$(idof tenant demo root)
X=$(idof tenant x root/demo)
Y=$(idof tenant y root/demo/x)
O1=$(idof gk o1 root/demo/x)
fake "$W/f" "page=listen:8080"
waitlog "$W/f/log" '^gateway edge built-in at 192\.0\.2\.10 \(private\), 4 routes' 40 || note "the fake node's gateway lines: $(grep '^gateway' "$W/f/log" | tail -2 | tr '\n' '|')"
note "fake node: $(grep -E '^gateway ' "$W/f/log" | tail -2 | tr '\n' '|')"

say "== G1: who refuses edge's delete"
L=$(last)
nx delete gateway edge --tenant root
note "delete gateway edge: exit $CODE"
say "$OUT" | grep 'error\[' | sed 's/^/     /'
n=$(say "$OUT" | grep -c 'error\[P0301\] edge:')
has "route api $API in root/demo depends on it through gateway[0]; change or delete api in root/demo first" &&
	has "tenant demo $DEMO depends on it through gateway[0]; change or delete demo in the same changeset" &&
	has "tenant x $X in root/demo depends on it through gateway[0]" &&
	has "tenant y $Y in root/demo/x depends on it through gateway[0]" &&
	has "gk o1 $O1 in root/demo/x depends on it through g[0]" && [ "$n" = 5 ] &&
	held "G1a refused P0301 naming api, demo, x (one deep), y (two deep) and o1, each with its tenant, and nothing else" || bad "G1a: $n P0301 lines: $OUT"
has 'r2 ' && bad "G1b route r2 (names edge2) is named for edge" || held "G1b route r2, naming edge2, is not named for edge"
[ "$(last)" = "$L" ] && held "G1c the last index did not move ($L)" || bad "G1c the last index moved: $L -> $(last)"
nx delete gateway edge2 --tenant root
n=$(say "$OUT" | grep -c 'error\[P0301\]')
has "route r2 $R2 in root/demo depends on it through gateway[0]" && [ "$n" = 1 ] && held "G1d delete edge2: refused naming r2 only" || bad "G1d: $OUT"

say "== G2: repoint, then delete edge with demo pointed at a gateway that does not exist"
cs root/demo "$(P route api "$(RT api edge2)")" "$(P tenant x "$(TN edge2)")"
committed || bad "G2 repoint in root/demo: $OUT"
I_API=$IDX
cs root/demo/x "$(P tenant y "$(TN edge2)")" "$(P gk o1 '{"g": "edge2"}')"
committed || bad "G2 repoint in root/demo/x: $OUT"
# One root changeset: demo names nope, which does not exist, and edge goes.
printf '{"changes": [%s, %s]}\n' "$(P tenant demo "$(TN nope)")" "$(Dl gateway edge)" >"$W/del.json"
nx plan -f "$W/del.json" --tenant root
note "plan (exit $CODE):"
say "$OUT" | sed 's/^/     /' | head -40
has 'error[R0206] page.gateway: no gateway serves it in tenant root/demo' && has "route page in root/demo names no gateway and relies on tenant demo's default" &&
	held "G2a the plan is refused R0206, naming route page in root/demo, served through demo's default until now" ||
	bad "G2a the plan of demo's default moving to a gateway that does not exist, with edge deleted, does not name route page (root/demo), which edge served through that default and which no gateway will serve; nor routes deep or deeper's tenants change, but page stops being served without a word"
L=$(last)
nx apply -f "$W/del.json" --tenant root
has 'error[R0206] page.gateway' && [ "$(last)" = "$L" ] && held "G2a2 the apply is refused the same way, and the last index did not move ($L)" || bad "G2a2: $(last) after $L: $OUT"
# page names edge2 itself; then nothing relies on demo's default and the same changeset applies.
cs root/demo "$(P route page "$(RT page edge2)")"
committed || bad "G2 page to edge2: $OUT"
nx apply -f "$W/del.json" --tenant root
I_DEL=$(say "$OUT" | sed -n 's/^committed at index //p')
[ -n "$I_DEL" ] && note "applied at $I_DEL" || bad "G2 the delete was refused: $OUT"
nx get --id "$EDGE" --field state
note "edge is $OUT"
sleep 3
G2LOG=$(tail -40 "$W/f/log")
waitlog "$W/f/log" '^gateway edge2 built-in at 192\.0\.2\.11 \(private\), 5 routes' 20
note "fake node after: $(grep -E '^gateway ' "$W/f/log" | tail -2 | tr '\n' '|')"
grep -E '^gateway edge built-in' "$W/f/log" | tail -1 >/dev/null
nx get route page --tenant root/demo
note "get route page: $(say "$OUT" | grep -E 'state|references|->' | tr '\n' '|')"
nx get tenant demo --tenant root
note "get tenant demo: $(say "$OUT" | grep -E -- '->' | tr '\n' '|')"

say "== G3: an unresolved default, and a retiring gateway"
csplan root/demo "$(P route new1 "$(RT new1)")"
has 'error[R0206] new1.gateway' && held "G3a a route relying on demo's unresolved default (nope) is refused R0206" || bad "G3a: $(say "$OUT" | head -5 | tr '\n' '|')"
csplan root/demo "$(P route new2 "$(RT new2 edge)")"
has 'error[R0206] new2.gateway' && held "G3b a route naming the retiring edge is refused R0206" || bad "G3b: $(say "$OUT" | head -5 | tr '\n' '|')"
csplan root/demo "$(P route page "$(RT page)")"
note "a put of page unchanged in root/demo: $(say "$OUT" | grep -E 'error|unchanged|page' | head -3 | tr '\n' '|')"
csplan root/demo "$(P route page "$(RT page) " | sed 's/"who": "public"/"who": "public", "where": "private"/')"
note "a put of page, where set to its default: $(say "$OUT" | grep -E 'error' | head -2 | tr '\n' '|')"
stopfake
stop
nrows=$(q "SELECT count(*) FROM store_refs WHERE hex(target) = upper(replace('$EDGE','-',''));")
[ "$nrows" = 0 ] && held "G2b no store_refs row targets the deleted edge" || bad "G2b $nrows store_refs rows still target edge"
d=$(drift)
[ -z "$d" ] && held "G2c no reference history drift" || bad "G2c drift: $d"
demo_row=$(q "SELECT name, coalesce(hex(target),'null') FROM store_refs WHERE hex(src) = upper(replace('$DEMO','-',''));")
note "tenant demo's stored reference: $demo_row"
start "$W/g" || exit 2
fake "$W/f" "page=listen:8080"
sleep 3
note "fake node after the restart: $(grep -E '^gateway |route demo/page' "$W/f/log" | tail -3 | tr '\n' '|')"
cs root "$(P gateway nope "$(GW 192.0.2.12)")"
committed || bad "G3 gateway nope: $OUT"
NOPE=$(idof gateway nope root)
nx get tenant demo --tenant root
has "gateway[0] -> nope $NOPE" && held "G3c demo's waiting reference resolves when nope is made" || bad "G3c: $(say "$OUT" | grep -- '->')"
cs root/demo "$(P route page "$(RT page)")"
committed || bad "G3d page back on demo's default: $OUT"
waitlog "$W/f/log" '^gateway nope built-in at 192\.0\.2\.12 \(private\), 1 routes' 20 && held "G3d route page is served through nope" || bad "G3d: $(grep -E '^gateway ' "$W/f/log" | tail -3 | tr '\n' '|')"

say "== G4: edge again, under the same name"
cs root "$(P gateway edge "$(GW 192.0.2.13)")"
if committed; then
	NEWEDGE=$(idof gateway edge root)
	[ "$NEWEDGE" != "$EDGE" ] && held "G4a a new edge has a new identity" || bad "G4a: the same identity $NEWEDGE"
	cs root/demo "$(P route api "$(RT api edge)")"
	committed || bad "G4 api to the new edge: $OUT"
	I_API2=$IDX
	R=$(refs route api --tenant root/demo)
	say "$R" | grep -q "^gateway\[0\] -> edge $NEWEDGE in root$" && held "G4b api refers to the new edge" || bad "G4b: $R"
	waitlog "$W/f/log" '^gateway edge built-in at 192\.0\.2\.13 \(private\), 1 routes' 20 && held "G4c the fake node is given the new edge (192.0.2.13) with api" || bad "G4c: $(grep -E '^gateway ' "$W/f/log" | tail -3 | tr '\n' '|')"
	grep -q '192\.0\.2\.10' <(tail -20 "$W/f/log") && note "the old address still shows in the last lines: $(tail -20 "$W/f/log" | grep 192.0.2.10 | tr '\n' '|')"
else
	bad "G4 a gateway under a retiring gateway's name was refused: $OUT"
fi
cs root "$(P gateway solo "$(GW 192.0.2.14)")"
cs root "$(Dl gateway solo)" "$(P gateway solo "$(GW 192.0.2.15)")"
note "a delete and a put of gateway solo in one changeset: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -2 | tr '\n' '|')"
if committed; then
	nx get gateway solo --tenant root
	note "solo after: $(say "$OUT" | grep -E 'id |state|address' | tr '\n' '|')"
fi

say "== G5: history across the repoint and the delete"
R=$(refs route api --tenant root/demo --at "$I0")
say "$R" | grep -q "^gateway\[0\] -> edge $EDGE in root$" && held "G5a get route api --at $I0 reads the old edge's identity, in root" || bad "G5a: $R"
R=$(refs route api --tenant root/demo --at "$I_API")
say "$R" | grep -q "^gateway\[0\] -> edge2 $EDGE2 in root$" && held "G5b get route api --at $I_API reads edge2" || bad "G5b: $R"
R=$(refs tenant demo --tenant root --at "$(prev "$I_DEL")")
say "$R" | grep -q "^gateway\[0\] -> edge $EDGE$" && held "G5c get tenant demo --at $(prev "$I_DEL") reads edge" || bad "G5c: $R"
R=$(refs tenant demo --tenant root --at "$I_DEL")
say "$R" | grep -q "^gateway\[0\] -> nope unresolved" && held "G5d get tenant demo --at $I_DEL reads nope, unresolved" || bad "G5d: $R"
nx get --id "$EDGE" --at "$(prev "$I_DEL")"
note "get --id edge --at $(prev "$I_DEL"): $(say "$OUT" | grep -E 'state|address' | tr '\n' '|')"
stopfake
stop
summary
