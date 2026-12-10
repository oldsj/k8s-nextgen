#!/bin/bash
# Typed references, slice 3: what a token scoped below the root learns about a gateway's
# referrers and about the root's gateways (plans/typed-references.md, decision 6: "a referrer
# in another tenant is named with its tenant"; "What an independent verifier should attack",
# item 5). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice3-scope.sh
#
# Gateway edge in the root; tenant demo's object (in the root) and route api in root/demo name
# it; tenant x's object (in root/demo) names it; in root/demo/x, tenant y's object and a
# person's object o1 name it. LOW is an admin token scoped to root/demo/x. Outside its scope:
# edge, demo, api, x's object. Every read LOW can make (get, list, get --at, diff, history,
# plan, delete) is searched for the names and identities of the referrers outside its scope,
# and for hint lines.
. "$(dirname "$0")/typed-refs-slice2-common.sh"
J=$W/j
mkdir -p "$J"
start "$W/s" || exit 2
secretset dns root k
GW='{"node": "n1", "address": "192.0.2.10"}'
DOM='{"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "credential": "dns"}'
TN() { printf '{"description": "t"%s}' "${1:+, \"gateway\": \"$1\"}"; }
RT() { printf '{"host": "%s.home.example.com", "to": "page", "port": 8080, "who": "public"%s}' "$1" "${2:+, \"gateway\": \"$2\"}"; }
PAGE="{$IMG, \"ports\": [{\"port\": 8080}]}"
cs root "$(P gateway edge "$GW")" "$(P domain home "$DOM")" "$(P tenant demo "$(TN edge)")" "$(P volume rootvol "$V")"
I0=$IDX
cs root/demo "$(P workload page "$PAGE")" "$(P route api "$(RT api edge)")" "$(P tenant x "$(TN edge)")" \
	"$(P kind gk '{"class": "declared", "fields": [{"name": "g", "type": {"base": "ref", "ref": "gateway"}, "effect": "live"}]}')"
cs root/demo/x "$(P workload page "$PAGE")" "$(P route deep "$(RT deep)")" "$(P tenant y "$(TN edge)")" "$(P gk o1 '{"g": "edge"}')"
I1=$IDX
[ -n "$I0" ] && [ -n "$I1" ] || { say "setup refused: $OUT"; exit 2; }
EDGE=$(idof gateway edge root)
DEMO=$(idof tenant demo root)
API=$(idof route api root/demo)
X=$(idof tenant x root/demo)
Y=$(idof tenant y root/demo/x)
O1=$(idof gk o1 root/demo/x)
DEEP=$(idof route deep root/demo/x)
stop
LOW=$("$NEXTGEN" token add --file "$TOK" --person low --role admin --tenant root/demo/x | tail -1)
start "$W/s" || exit 2
SEEN=$W/low-saw
: >"$SEEN"
# leak CASE: HELD if LOW's last output names none of the referrers outside its scope (demo,
# api, x's object) by name or identity, and holds no hint line.
leak() {
	local hit="" o=$OUT x
	for x in "$DEMO" "$API" "$X" "tenant demo " "route api " "tenant x " "is a volume" "is in root;" "rootvol is"; do
		case $o in *"$x"*) hit="$hit [$x]" ;; esac
	done
	[ -z "$hit" ]
	ok $? "$1" "LOW was shown$hit: $(say "$OUT" | grep -v '^ *$' | head -4 | tr '\n' '|')"
}
lx() { asT "$LOW" "$@"; say "$OUT" >>"$SEEN"; }

say "== S1: LOW deletes or plans the delete of edge, in the root"
lx delete gateway edge --tenant root
note "delete gateway edge: exit $CODE: $(say "$OUT" | head -2 | tr '\n' '|')"
leak "S1a LOW's delete of edge names no referrer outside its scope"
printf '{"changes": [%s]}\n' "$(Dl gateway edge)" >"$J/del.json"
lx plan -f "$J/del.json" --tenant root
note "plan of edge's delete in the root: exit $CODE: $(say "$OUT" | head -1)"
leak "S1b LOW's plan of edge's delete names no referrer outside its scope"
lx apply -f "$J/del.json" --tenant root
leak "S1c LOW's apply of edge's delete names no referrer outside its scope"

say "== S2: LOW plans in its own tenant"
printf '{"changes": [%s]}\n' "$(P route r9 "$(RT r9 rootvol)")" >"$J/r9.json"
lx plan -f "$J/r9.json" --tenant root/demo/x
note "plan of a route naming rootvol (a root volume): exit $CODE: $(say "$OUT" | head -2 | tr '\n' '|')"
leak "S2a no hint about a root volume"
printf '{"changes": [%s]}\n' "$(P route deep "$(RT deep)")" >"$J/deep.json"
lx plan -f "$J/deep.json" --tenant root/demo/x
note "plan of route deep: exit $CODE: $(say "$OUT" | head -2 | tr '\n' '|')"
leak "S2b the plan of a route on x's default names nothing outside the scope"

say "== S3: LOW's reads in its own tenant"
for args in "get route deep --tenant root/demo/x" "get tenant y --tenant root/demo/x" "get gk o1 --tenant root/demo/x" \
	"get tenant y --tenant root/demo/x --at $I1" "get --id $Y --at $I1" "list tenant --tenant root/demo/x" "list route --tenant root/demo/x --at $I1" \
	"diff --from $I0 --to $I1 --tenant root/demo/x" "diff --from $I0 --to $I1 --id $Y" "history --id $Y" "history --id $O1"; do
	# shellcheck disable=SC2086
	lx $args
	note "\"$args\": exit $CODE"
	leak "S3 LOW's \"$args\" names no referrer outside its scope"
done
# Since slice 4 (the fix of this finding) a reference whose target is in a tenant LOW may not
# read shows the name and the tenant, not the identity.
lx get tenant y --tenant root/demo/x
note "S3: tenant y's reference as LOW reads it: $(say "$OUT" | grep -- '->' | sed 's/^ *//')"
has "$EDGE"
[ $? != 0 ] && has "gateway[0] -> edge resolved (its identity is outside this token's scope) in root"
ok $? "S3e LOW reads tenant y's reference to the root's edge by name and tenant, without edge's identity" "$(say "$OUT" | grep -- '->' | tr '\n' '|')"
lx get tenant y --tenant root/demo/x --field gateway.resolved
[ "$OUT" = withheld ]
ok $? "S3f get --field gateway.resolved prints withheld for LOW" "$OUT"

say "== S4: LOW reads outside its scope"
for args in "get gateway edge --tenant root" "get --id $EDGE" "list gateway --tenant root" "get tenant x --tenant root/demo" "get --id $X" \
	"get route api --tenant root/demo" "get --id $API" "history --id $EDGE" "diff --from $I0 --to $I1 --id $EDGE" "get tenant demo --tenant root"; do
	# shellcheck disable=SC2086
	lx $args
	o=$OUT
	[ "$CODE" != 0 ]
	ok $? "S4 LOW's \"$args\" is refused (exit $CODE)" "$(say "$OUT" | head -3 | tr '\n' '|')"
done

say "== S5: everything LOW was shown"
OUT=$(cat "$SEEN")
leak "S5 nothing LOW was shown names demo, api or x's object, or holds a hint"
has "$EDGE"
[ $? != 0 ]
ok $? "S5b nothing LOW was shown holds the root gateway edge's identity" "$(grep -n "$EDGE" "$SEEN" | head -3 | tr '\n' '|')"
stop
summary
