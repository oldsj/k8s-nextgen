#!/usr/bin/env bash
# Slice G3 of plans/two-tenants.md: names given to a tenant. The root gives a tenant hostnames,
# DNS suffixes; a host under one is routed only from that tenant or below it (R0217), and a
# tenant given names routes only under them (R0218). A child's names lie under its parent's
# (R0219), and a name is not given while another tenant's live route sits under it (R0220).
# With the slice, the refusal of a host already routed (R0203) names a route in a tenant the
# token may not read as "a route in another tenant", and R0201 lists the root's domains only
# to a token that reads the root. Its fix adds three rules on a tenant's names, each R0219:
# a name overlaps no name given outside the tenant's line, its parents and the tenants below
# it (G3.7); a name lies under the nearest named tenant's above it (G3.8); and a tenant's
# names are not narrowed or taken back while a tenant below holds a name they would no longer
# cover (G3.9). R0217 to a token outside the holder's line names no tenant below one beside
# the token's own (G3.7). Sourced by scripts/two-tenants.sh after its setup; run alone, it
# runs the frame with this file only:
#
#   scripts/two-tenants.d/30-names.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/30-names.sh   # a prebuilt binary
#
# rows: names.given=G3.2
#
# Every object it makes is named g3-*: in the root a secret, a gateway on NODE and three
# domains under test.example; in a and in b a workload g3-web; routes; tenants g3-kid and
# g3-mid in a and g3-low in a/g3-mid, which stay. It gives a the name a.test.example and a's
# tenants names under it, and takes each back at the end; b and its tenants are never given a
# name.
#
# What it relies on from nextgen: the refusals print "error[CODE] OBJECT.FIELD: MESSAGE" with
# the route kind's and the tenant kind's declared messages for R0217 to R0220.

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	TWO_TENANTS_FILES=30 exec bash "$(cd "$(dirname "$0")/.." && pwd)/two-tenants.sh"
fi

# g3apply TOKEN TENANT NAME JSON: write JSON to $WORK/NAME.json and apply it, wanting a commit.
g3apply() {
	put_json "$3" "$4" >/dev/null
	as "$1" 0 apply -f "$WORK/$3.json" --tenant "$2"
	need committed "apply $3 in $2"
}
# g3route NAME HOST: a route to g3-web's port 8080 through g3-gw, in $WORK/NAME.json.
g3route() { put_json "$1" '{"changes":[{"op":"put","kind":"route","name":"'"$1"'","fields":{"host":"'"$2"'","to":"g3-web","port":8080,"who":"public","gateway":"g3-gw"}}]}' >/dev/null; }
# g3names TENANT NAMES-JSON: the root gives TENANT the names; NAMES-JSON is a JSON list.
g3names() { put_json "g3-names-$1" '{"changes":[{"op":"put","kind":"tenant","name":"'"$1"'","fields":{"description":"made by scripts/two-tenants.sh","hostnames":'"$2"'}}]}'; }

printf '%s' "not-a-real-key" >"$WORK/g3-dns"
nx 0 secret set g3-dns --tenant root <"$WORK/g3-dns"
dom() { printf '{"op":"put","kind":"domain","name":"%s","fields":{"domain":"%s","dns":"rfc2136","dns_server":"127.0.0.1:1","dns_key_name":"k","credential":"g3-dns"}}' "$1" "$2"; }
g3apply "$TOKEN_root" root g3-edge '{"changes":[{"op":"put","kind":"gateway","name":"g3-gw","fields":{"node":"'"$NODE"'","address":"192.0.2.30"}},'"$(dom g3-a a.test.example)"','"$(dom g3-b b.test.example)"','"$(dom g3-free free.test.example)"']}'
for X in a b; do
	eval "W=\$WRITER_$X"
	g3apply "$W" "$X" "g3-web-$X" '{"changes":[{"op":"put","kind":"workload","name":"g3-web","fields":{"image":"docker.io/library/busybox:1.37","ports":[{"port":8080}]}}]}'
done
say "the root's gateway g3-gw and domains a.test.example, b.test.example and free.test.example; a workload g3-web in a and in b"

step "G3.1 a is given a.test.example and routes under it"
nx 0 apply -f "$(g3names a '["a.test.example"]')" --tenant root
need committed "the root gives a the name a.test.example"
nx 0 get tenant a --tenant root --field hostnames
need a.test.example "a's hostnames"
g3route g3-app app.a.test.example
as "$WRITER_a" 0 apply -f "$WORK/g3-app.json" --tenant a
need committed "a's route to app.a.test.example"
pass G3.1 "a is given a.test.example; a routes app.a.test.example"

step "G3.2 b routes under a's name"
I0=$(index_still)
g3route g3-steal app2.a.test.example
as "$WRITER_b" 2 apply -f "$WORK/g3-steal.json" --tenant b
need "error[R0217] g3-steal.host: app2.a.test.example is under a.test.example, which is given to tenant root/a" "b's route under a's name"
[ "$(index)" = "$I0" ] || fail "b's refused route moved the index from $I0"
say "  $(say "$OUT" | grep 'R0217' | head -1)"
pass G3.2 "b is refused app2.a.test.example, and the refusal names a"

step "G3.3 a routes outside its names"
g3route g3-out app.free.test.example
as "$WRITER_a" 2 plan -f "$WORK/g3-out.json" --tenant a
need "error[R0218] g3-out.host: tenant root/a may route only under the names given to it, and app.free.test.example is under none of them" "a's route outside its names"
need "the names: a.test.example" "a's route outside its names"
say "  $(say "$OUT" | grep 'R0218' | head -1)"
pass G3.3 "a, given names, is refused a host outside them"

step "G3.4 b, given nothing, routes a free host"
g3route g3-free app.free.test.example
as "$WRITER_b" 0 apply -f "$WORK/g3-free.json" --tenant b
need committed "b's route to app.free.test.example"
pass G3.4 "a tenant given nothing routes a free host, as before"

step "G3.5 giving b a name a's live route sits under"
I0=$(index_still)
nx 2 apply -f "$(g3names b '["test.example"]')" --tenant root
need "error[R0220] b.hostnames[0]: route g3-app of tenant root/a is live under test.example" "the root giving b test.example"
[ "$(index)" = "$I0" ] || fail "the refused names moved the index from $I0"
say "  $(say "$OUT" | grep 'R0220' | head -1)"
# A child's names lie under its parent's: alice makes g3-kid in a.
put_json g3-kid '{"changes":[{"op":"put","kind":"tenant","name":"g3-kid","fields":{"description":"made by scripts/two-tenants.d/30-names.sh","hostnames":["kid.free.test.example"]}}]}' >/dev/null
as "$WRITER_a" 2 plan -f "$WORK/g3-kid.json" --tenant a
need "error[R0219] g3-kid.hostnames[0]: kid.free.test.example is not under a name given to tenant root/a, the parent of tenant root/a/g3-kid" "a's child named outside a's names"
say "  $(say "$OUT" | grep 'R0219' | head -1)"
g3apply "$WRITER_a" a g3-kid '{"changes":[{"op":"put","kind":"tenant","name":"g3-kid","fields":{"description":"made by scripts/two-tenants.d/30-names.sh","hostnames":["kid.a.test.example"]}}]}'
say "  the same child given kid.a.test.example: committed"
pass G3.5 "giving b a suffix that a's live route sits under is refused and names the route"

step "G3.6 b and the root's objects, and the host a routes"
put_json g3-root-b '{"changes":[{"op":"put","kind":"gateway","name":"g3-gw-b","fields":{"node":"'"$NODE"'","address":"192.0.2.31"}},'"$(dom g3-dom-b b2.test.example)"']}' >/dev/null
as "$WRITER_b" 2 plan -f "$WORK/g3-root-b.json" --tenant b
need "error[P0209] g3-gw-b: a gateway lives in the root tenant" "a gateway in b"
need "error[P0209] g3-dom-b: a domain lives in the root tenant" "a domain in b"
g3route g3-take app.a.test.example
as "$WRITER_b" 2 plan -f "$WORK/g3-take.json" --tenant b
need "error[R0203] g3-take.host: app.a.test.example is already routed by a route in another tenant" "b's route to a's host"
lacks "g3-app" "b's route to a's host"
say "  $(say "$OUT" | grep 'R0203' | head -1)"
# The same plan by the owner, whose token reads a: the route is named.
nx 2 plan -f "$WORK/g3-take.json" --tenant b
need "error[R0203] g3-take.host: app.a.test.example is already routed by root/a/g3-app" "the owner's plan of b's route to a's host"
# R0201 lists the root's domains only to a token that reads the root.
g3route g3-nodomain app.nodomain.example
as "$WRITER_b" 2 plan -f "$WORK/g3-nodomain.json" --tenant b
need "error[R0201] g3-nodomain.host: no declared domain covers app.nodomain.example" "b's route under no domain"
lacks "the declared domains" "b's route under no domain"
lacks "test.example" "b's route under no domain"
nx 2 plan -f "$WORK/g3-nodomain.json" --tenant b
need "the declared domains: " "the owner's plan of b's route under no domain"
say "  the owner's plan of the same route names root/a/g3-app; R0201 lists the declared domains to the owner and not to b"
pass G3.6 "b is refused a domain, a gateway and the host a already routes (P0209, R0203)"

# g3tenant FILE NAME NAMES-JSON: a tenant NAME given NAMES-JSON, in $WORK/FILE.json, whose path
# it prints.
g3tenant() { put_json "$1" '{"changes":[{"op":"put","kind":"tenant","name":"'"$2"'","fields":{"description":"made by scripts/two-tenants.d/30-names.sh","hostnames":'"$3"'}}]}'; }

step "G3.7 b's child given a name that overlaps one given to a"
I0=$(index_still)
as "$WRITER_b" 2 apply -f "$(g3tenant g3-bkid-under g3-bkid '["z.a.test.example"]')" --tenant b
need "error[R0219] g3-bkid.hostnames[0]: z.a.test.example overlaps a name given to another tenant" "b's child given a name under a's"
for x in root/a g3-kid g3-app kid.a.test.example; do lacks "$x" "b's child given a name under a's"; done
[ "$(index)" = "$I0" ] || fail "the refused name moved the index from $I0"
say "  $(say "$OUT" | grep 'R0219' | head -1)"
for n in a.test.example test.example; do
	as "$WRITER_b" 2 plan -f "$(g3tenant "g3-bkid-$n" g3-bkid '["'"$n"'"]')" --tenant b
	need "error[R0219] g3-bkid.hostnames[0]: $n overlaps a name given to another tenant" "b's child given $n"
	for x in root/a g3-kid g3-app; do lacks "$x" "b's child given $n"; done
done
say "  the same name as a's, a.test.example, and one above it, test.example: refused the same way"
# R0217 to b names the tenant beside b's line that holds the host's outermost name.
g3route g3-deep x.kid.a.test.example
as "$WRITER_b" 2 plan -f "$WORK/g3-deep.json" --tenant b
need "error[R0217] g3-deep.host: x.kid.a.test.example is under a.test.example, which is given to tenant root/a" "b's route under a's child's name"
lacks "g3-kid" "b's route under a's child's name"
say "  $(say "$OUT" | grep 'R0217' | head -1)"
nx 2 plan -f "$WORK/g3-deep.json" --tenant b
need "error[R0217] g3-deep.host: x.kid.a.test.example is under kid.a.test.example, which is given to tenant root/a/g3-kid" "the owner's plan of b's route under a's child's name"
say "  the owner's plan of the same route names root/a/g3-kid, which the owner's token reads"
pass G3.7 "b's child is refused a name under a's, the same or above it, and the refusal names nothing of a; R0217 to b names a, not a's child"

step "G3.8 a tenant below a child of a that has no names"
g3apply "$WRITER_a" a g3-mid '{"changes":[{"op":"put","kind":"tenant","name":"g3-mid","fields":{"description":"made by scripts/two-tenants.d/30-names.sh"}}]}'
as "$WRITER_a" 2 plan -f "$(g3tenant g3-low-out g3-low '["low.free.test.example"]')" --tenant a/g3-mid
need "error[R0219] g3-low.hostnames[0]: low.free.test.example is not under a name given to tenant root/a, the nearest tenant above tenant root/a/g3-mid/g3-low that has names" "a's grandchild named outside a's names"
need "the names given to root/a: a.test.example" "a's grandchild named outside a's names"
say "  $(say "$OUT" | grep 'R0219' | head -1)"
g3apply "$WRITER_a" a/g3-mid g3-low '{"changes":[{"op":"put","kind":"tenant","name":"g3-low","fields":{"description":"made by scripts/two-tenants.d/30-names.sh","hostnames":["low.a.test.example"]}}]}'
say "  the same tenant given low.a.test.example: committed"
pass G3.8 "a tenant below a child given no names is held to a's names, the nearest named tenant above it"

step "G3.9 narrowing or taking back a's names while tenants below a hold names under them"
I0=$(index_still)
nx 2 apply -f "$(g3names a '["app.a.test.example"]')" --tenant root
need "error[R0219] a.hostnames: tenant root/a/g3-kid holds kid.a.test.example, which would be under none of the names given to tenant root/a" "the root narrowing a's names"
need "tenant root/a/g3-mid/g3-low holds low.a.test.example" "the root narrowing a's names"
[ "$(index)" = "$I0" ] || fail "the refused narrowing moved the index from $I0"
say "  $(say "$OUT" | grep 'R0219' | head -1)"
nx 2 plan -f "$(g3names a '[]')" --tenant root
need "error[R0219] a.hostnames: tenant root/a/g3-kid holds kid.a.test.example, and tenant root/a, above it, would hold no name" "the root taking back a's names"
say "  $(say "$OUT" | grep 'R0219' | head -1)"
# alice, who wrote them, takes back the names of the tenants below a (a tenant cannot be
# deleted yet); the root then takes a's name back, so the files after this one find a given
# no name, as the setup left it.
as "$WRITER_a" 0 apply -f "$(g3tenant g3-low-none g3-low '[]')" --tenant a/g3-mid
need committed "alice taking back g3-low's name"
as "$WRITER_a" 0 apply -f "$(g3tenant g3-kid-none g3-kid '[]')" --tenant a
need committed "alice taking back g3-kid's name"
nx 0 apply -f "$(g3names a '[]')" --tenant root
need committed "the root takes back a's name once no tenant below a holds one"
say "  alice takes back the names below a; the root then takes a's name back: committed"
pass G3.9 "narrowing or taking back a's names while a tenant below a holds a name under them is refused and names that tenant"
