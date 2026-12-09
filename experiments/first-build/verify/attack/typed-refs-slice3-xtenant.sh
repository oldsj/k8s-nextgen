#!/bin/bash
# Typed references, slice 3: the cross-tenant rule (plans/typed-references.md, decision 5;
# "What an independent verifier should attack", item 5). Only a reference to a kind that lives
# only in the root (gateway, domain, identity_provider) resolves in the root; every other
# reference resolves in the referrer's own tenant and never in a sibling's. Each case prints
# HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice3-xtenant.sh
#
# X1. A person's kind gk, declared in root/demo, with g: ref gateway, d: ref domain, s: ref
#     secret, v: ref volume; an object in root/demo/x names a root gateway, a root domain, a
#     root secret and a root volume. g and d resolve in the root; s and v stay unresolved, and
#     their stored rows name root/demo/x as the tenant they wait in.
# X2. A waiting volume reference in root/demo/x: the root, then the parent root/demo, then a
#     sibling root/demo/z make a volume of the name; it stays unresolved; root/demo/x makes it
#     and it resolves to that one.
# X3. Siblings: kind rk declared in the root (a person's), used in root/a and root/b. A
#     reference in root/a to a volume, and to an rk object, of a name only root/b holds, stays
#     unresolved when root/b makes it.
# X4. A tenant below the root declaring a kind named gateway, domain or identity_provider; a
#     kind of a name a tenant above or below declares (P0207 both ways).
# X5. A root-only kind's object below the root: put gateway, domain, identity_provider in
#     root/demo.
# X6. The hints of a gateway reference: a name held by a volume in a sibling tenant or in the
#     parent is never hinted; one in the root is, with "in root".
# X7. A root domain a person's object in root/demo/x refers to: its delete is refused P0301,
#     naming the referrer with its tenant.
. "$(dirname "$0")/typed-refs-slice2-common.sh"

start "$W/x" || exit 2
secretset dns root k
secretset rootsec root r
tenant demo >/dev/null
cs demo "$(P tenant x '{"description": "x"}')" "$(P tenant z '{"description": "z"}')"
committed || { say "setup tenants refused: $OUT"; exit 2; }
GW='{"node": "n1", "address": "192.0.2.10"}'
DOM='{"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "credential": "dns"}'
cs root "$(P gateway edge "$GW")" "$(P domain home "$DOM")" "$(P volume rootvol "$V")"
committed || { say "setup root refused: $OUT"; exit 2; }
EDGE=$(idof gateway edge root)
HOME_=$(idof domain home root)
KIND='{"class": "declared", "fields": [
  {"name": "g", "type": {"base": "ref", "ref": "gateway"}, "effect": "live"},
  {"name": "d", "type": {"base": "ref", "ref": "domain"}, "effect": "live"},
  {"name": "s", "type": {"base": "ref", "ref": "secret"}, "effect": "live"},
  {"name": "v", "type": {"base": "ref", "ref": "volume"}, "effect": "live"}]}'
cs demo "$(P kind gk "$KIND")"
committed || { say "kind gk refused: $OUT"; exit 2; }

say "== X1: which references reach the root"
cs root/demo/x "$(P gk o1 '{"g": "edge", "d": "home", "s": "rootsec", "v": "rootvol"}')"
committed || { bad "X1 setup: o1 refused: $OUT"; }
note "apply o1: $(say "$OUT" | grep -- '->' | tr '\n' '|')"
R=$(refs gk o1 --tenant root/demo/x)
note "get gk o1: $(say "$R" | tr '\n' '|')"
say "$R" | grep -q "^g\[0\] -> edge $EDGE in root$" && held "X1a g (ref gateway) from root/demo/x resolves to the root's edge" || bad "X1a g: $R"
say "$R" | grep -q "^d\[0\] -> home $HOME_ in root$" && held "X1b d (ref domain) from root/demo/x resolves to the root's domain home" || bad "X1b d: $R"
say "$R" | grep -q "^s\[0\] -> rootsec unresolved$" && held "X1c s (ref secret) does not reach the root's secret rootsec" || bad "X1c s reached another tenant: $R"
say "$R" | grep -q "^v\[0\] -> rootvol unresolved$" && held "X1d v (ref volume) does not reach the root's volume rootvol" || bad "X1d v reached another tenant: $R"
O1=$(idof gk o1 root/demo/x)
stop
# The tenant each stored row resolves in: g and d the root's, s and v root/demo/x's (the
# tenant object x's identity is the tenant's).
rows=$(q "SELECT field, hex(tenant) FROM store_refs WHERE hex(src) = upper(replace('$O1','-','')) ORDER BY field;" 2>&1)
note "o1's stored rows (field|tenant): $(say "$rows" | tr '\n' ' ')"
start "$W/x" || exit 2
XID=$(idof tenant x root/demo | tr -d '-' | tr 'a-f' 'A-F')
stop
gt=$(say "$rows" | sed -n '1p' | cut -d'|' -f2)
dt=$(say "$rows" | sed -n '2p' | cut -d'|' -f2)
st=$(say "$rows" | sed -n '3p' | cut -d'|' -f2)
vt=$(say "$rows" | sed -n '4p' | cut -d'|' -f2)
[ "$gt" = "$dt" ] && [ "$st" = "$XID" ] && [ "$vt" = "$XID" ] && [ "$gt" != "$XID" ] &&
	held "X1e stored rows: g and d in one tenant (the root), s and v waiting in root/demo/x ($XID)" || bad "X1e stored rows' tenants: $rows; x is $XID"
start "$W/x" || exit 2

say "== X2: a waiting volume reference in root/demo/x"
cs root/demo/x "$(P gk o2 '{"v": "later"}')"
committed || bad "X2 setup: $OUT"
for where in root root/demo root/demo/z; do
	vol "$where" later >/dev/null
	committed || { bad "X2 volume later in $where refused: $OUT"; continue; }
	R=$(refs gk o2 --tenant root/demo/x)
	say "$R" | grep -q '^v\[0\] -> later unresolved$' && held "X2 volume later made in $where: o2's reference in root/demo/x stays unresolved" ||
		bad "X2 volume later made in $where resolved o2's reference in root/demo/x: $R"
done
vol root/demo/x later >/dev/null
LX=$(idof volume later root/demo/x)
R=$(refs gk o2 --tenant root/demo/x)
say "$R" | grep -q "^v\[0\] -> later $LX$" && held "X2 made in root/demo/x itself: it resolves to that one" || bad "X2 made in root/demo/x: $R"

say "== X3: siblings"
tenant a >/dev/null
tenant b >/dev/null
cs root "$(P kind rk '{"class": "declared", "fields": [{"name": "v", "type": {"base": "ref", "ref": "volume"}, "effect": "live"}, {"name": "o", "type": {"base": "ref", "ref": "rk"}, "effect": "live"}]}')"
if committed; then
	cs root/a "$(P rk ra '{"v": "bvol", "o": "bobj"}')"
	committed || bad "X3 setup: $OUT"
	cs root/b "$(P volume bvol "$V")" "$(P rk bobj '{}')"
	committed || bad "X3 setup b: $OUT"
	R=$(refs rk ra --tenant root/a)
	note "rk ra in root/a after root/b made bvol and bobj: $(say "$R" | tr '\n' '|')"
	say "$R" | grep -q '^v\[0\] -> bvol unresolved$' && held "X3a a volume a sibling makes does not resolve root/a's reference" || bad "X3a: $R"
	say "$R" | grep -q '^o\[0\] -> bobj unresolved$' && held "X3b an rk object a sibling makes does not resolve root/a's reference to the shared kind" || bad "X3b: $R"
	cs root "$(P rk bobj '{}')"
	R=$(refs rk ra --tenant root/a)
	say "$R" | grep -q '^o\[0\] -> bobj unresolved$' && held "X3c an rk object the root makes does not resolve root/a's reference (rk is not root-only)" || bad "X3c: $R"
else
	note "X3: the root's person kind rk refused: $(say "$OUT" | grep error | head -2 | tr '\n' '|'); declaring rk in root/a and root/b instead"
	for tt in a b; do cs root/$tt "$(P kind rk '{"class": "declared", "fields": [{"name": "v", "type": {"base": "ref", "ref": "volume"}, "effect": "live"}]}')"; done
	cs root/a "$(P rk ra '{"v": "bvol"}')"
	cs root/b "$(P volume bvol "$V")"
	R=$(refs rk ra --tenant root/a)
	say "$R" | grep -q '^v\[0\] -> bvol unresolved$' && held "X3a a volume a sibling makes does not resolve root/a's reference" || bad "X3a: $R"
fi

say "== X4: a kind named like a root-only kind, below the root"
for k in gateway domain identity_provider; do
	cs root/demo "$(P kind "$k" '{"class": "declared", "fields": [{"name": "f", "type": {"base": "string"}, "effect": "live"}]}')"
	committed && bad "X4 root/demo declared a kind named $k: $OUT" || held "X4 root/demo may not declare a kind named $k: $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1)"
done
cs root/demo "$(P kind shadow '{"class": "declared", "fields": [{"name": "f", "type": {"base": "string"}, "effect": "live"}]}')"
committed || bad "X4 setup shadow: $OUT"
cs root "$(P kind shadow '{"class": "declared", "fields": [{"name": "f", "type": {"base": "string"}, "effect": "live"}]}')"
committed && bad "X4 the root declared kind shadow, which root/demo declares: a reference from root/demo now looks it up in the root first" || held "X4 the root may not declare a kind root/demo declares: $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1)"
cs root/demo/x "$(P kind shadow '{"class": "declared", "fields": [{"name": "f", "type": {"base": "string"}, "effect": "live"}]}')"
committed && bad "X4 root/demo/x declared kind shadow, which root/demo declares" || held "X4 root/demo/x may not declare a kind root/demo declares: $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1)"

say "== X5: a root-only kind's object below the root"
for spec in "gateway g9 $GW" "domain d9 $DOM" "identity_provider i9 {\"issuer\": \"https://idp.example.com\", \"client_id\": \"c\", \"client_secret\": \"rootsec\"}"; do
	k=${spec%% *}
	rest=${spec#* }
	n=${rest%% *}
	f=${rest#* }
	cs root/demo "$(P "$k" "$n" "$f")"
	committed && bad "X5 a $k was put in root/demo" || held "X5 a $k is refused in root/demo: $(say "$OUT" | grep -o 'error\[[A-Z0-9]*\]' | head -1)"
done

say "== X6: hints of a gateway reference"
vol root/demo/z sibvol >/dev/null
vol root/demo parvol >/dev/null
cs root/demo/x "$(P workload page "{$IMG, \"ports\": [{\"port\": 8080}]}")"
rt() { printf '{"host": "%s.home.example.com", "to": "page", "port": 8080, "gateway": "%s"}' "$1" "$2"; }
csplan root/demo/x "$(P route r1 "$(rt r1 sibvol)")" "$(P route r2 "$(rt r2 parvol)")" "$(P route r3 "$(rt r3 rootvol)")"
note "plan: $(say "$OUT" | grep -A2 'error\[' | tr '\n' '|')"
has 'sibvol is a' && bad "X6a a volume in a sibling tenant is hinted for a gateway reference: $OUT" || held "X6a a sibling's volume is not hinted"
has 'parvol is a' && bad "X6b a volume in the parent tenant is hinted for a gateway reference: $OUT" || held "X6b the parent's volume is not hinted"
has '  rootvol is a volume in root, not a gateway' && held "X6c the root's volume is hinted, with in root" || bad "X6c: $OUT"
has 'does not reach another tenant' && bad "X6d a gateway reference got the across-tenants line: $OUT" || held "X6d no across-tenants line for a gateway reference"

say "== X7: a root domain a person's object below the root refers to"
nx delete domain home --tenant root
note "delete domain home: exit $CODE: $(say "$OUT" | grep 'error\[' | tr '\n' '|')"
has "error[P0301] home: gk o1 $O1 in root/demo/x depends on it through d[0]; change or delete o1 in root/demo/x first" && held "X7 refused P0301, naming gk o1 in root/demo/x" || bad "X7: exit $CODE: $OUT"
nx delete gateway edge --tenant root
has "error[P0301] edge: gk o1 $O1 in root/demo/x depends on it through g[0]" && held "X7b delete gateway edge refused, naming gk o1 in root/demo/x" || bad "X7b: exit $CODE: $OUT"
stop
summary
