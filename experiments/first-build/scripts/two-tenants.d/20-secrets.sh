#!/usr/bin/env bash
# Slice G2 of plans/two-tenants.md: a secret is attached only by its writer. An object may
# refer to a secret only when the object's writer is the secret's writer, or plan refuses it
# P0407 naming both; an agent counts as its person, and plan says under the object that an
# agent's token attached it. Sourced by scripts/two-tenants.sh after its setup; run alone, it
# runs the frame with this file only:
#
#   scripts/two-tenants.d/20-secrets.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/20-secrets.sh   # a prebuilt binary
#
# rows: writes.attach=G2.1
#
# Every object it makes is named g2-*, except what G2.4 plans: examples/postgres/postgres.json
# and the workload of examples/home3/app.json, which name a secret pg, and the identity
# provider of scripts/sign-in-cp.sh, which names a secret oidc. It sets pg in a and oidc in
# the root, and applies neither example. Besides alice (WRITER_a) it adds a second admin of
# a, avery, and an agent of alice's, helper, each with a line on a.
#
# What it relies on from nextgen: a refusal of this rule exits 2 and prints "error[P0407]
# OBJECT.FIELD: secret S was written by W1, and this KIND's writer is W2: ..."; a plan made
# with an agent's token prints under the object one line "an agent's token attaches secret S:
# agent A, writing as P, who wrote it; ...".

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	TWO_TENANTS_FILES=20 exec bash "$(cd "$(dirname "$0")/.." && pwd)/two-tenants.sh"
fi

# g2tok ARGS...: token add ARGS with a line on a; it returns the token once it reads a, that
# is once enrolment has written its grant.
g2tok() {
	local t end
	t=$("$BIN" token add --file "$TOK" "$@" --role admin --tenant a | tail -1)
	[ -n "$t" ] || fail "token add $* printed no token"
	end=$((SECONDS + 20))
	until as "$t" any list workload --tenant a && [ "$CODE" = 0 ]; do
		[ "$SECONDS" -ge "$end" ] && fail "the token of $* reads nothing of a after 20 s: $OUT"
		sleep 0.2
	done
	say "$t"
}
# g2wl NAME SECRET: a workload that reads field value of SECRET, in $WORK/NAME.json.
g2wl() { put_json "$1" '{"changes":[{"op":"put","kind":"workload","name":"'"$1"'","fields":{"image":"docker.io/library/busybox:1.37","command":["sleep","3600"],"user":"1000","secrets":[{"secret":"'"$2"'","field":"value","path":"/run/secrets/key"}]}}]}' >/dev/null; }

TOKEN_g2_avery=$(g2tok --person avery)
TOKEN_g2_helper=$(g2tok --person alice --agent helper)
printf '%s' "a-value-of-alice-g2" >"$WORK/g2-value"
as "$WRITER_a" 0 secret set g2-key --tenant a <"$WORK/g2-value"
need committed "alice's secret set g2-key"
nx 0 get secret g2-key --tenant a --field writer
[ "$OUT" = alice ] || fail "g2-key's writer: $OUT"

step "G2.1 a second admin of a attaches alice's secret"
g2wl g2-avery g2-key
I0=$(index_still)
as "$TOKEN_g2_avery" 2 plan -f "$WORK/g2-avery.json" --tenant a
need "error[P0407] g2-avery.secrets[0].secret: secret g2-key was written by alice, and this workload's writer is avery" "avery's plan"
say "$OUT" | sed -n '/P0407/,$p' | head -3 | sed 's/^/  /'
as "$TOKEN_g2_avery" 2 apply -f "$WORK/g2-avery.json" --tenant a
need "error[P0407]" "avery's apply"
[ "$(index)" = "$I0" ] || fail "avery's refused apply moved the index from $I0"
pass G2.1 "a second admin of a is refused attaching the first admin's secret, and the plan names both writers"

step "G2.2 the root attaches alice's secret in a"
g2wl g2-root g2-key
nx 2 apply -f "$WORK/g2-root.json" --tenant a
need "error[P0407] g2-root.secrets[0].secret: secret g2-key was written by alice, and this workload's writer is owner" "the owner's apply in a"
[ "$(index)" = "$I0" ] || fail "the owner's refused apply moved the index from $I0"
say "  $(say "$OUT" | grep 'P0407' | head -1)"
pass G2.2 "the root is refused attaching a's admin's secret to a workload it writes in a"

step "G2.3 alice attaches it, and so does her agent"
g2wl g2-alice g2-key
as "$WRITER_a" 0 plan -f "$WORK/g2-alice.json" --tenant a
lacks "an agent's token" "alice's own plan"
as "$WRITER_a" 0 apply -f "$WORK/g2-alice.json" --tenant a
need committed "alice's apply"
g2wl g2-helper g2-key
as "$TOKEN_g2_helper" 0 plan -f "$WORK/g2-helper.json" --tenant a
need "an agent's token attaches secret g2-key: agent helper, writing as alice, who wrote it" "the agent's plan"
n=$(say "$OUT" | grep -c "an agent's token")
[ "$n" = 1 ] || fail "the agent's plan has $n lines about an agent's token, want 1: $OUT"
say "  $(say "$OUT" | grep "an agent's token")"
as "$TOKEN_g2_helper" 0 apply -f "$WORK/g2-helper.json" --tenant a
need committed "the agent's apply"
as "$WRITER_a" 0 get workload g2-helper --tenant a --field writer
[ "$OUT" = alice ] || fail "g2-helper's writer: $OUT"
pass G2.3 "the secret's writer attaches it, and its agent does too: the plan prints one line saying an agent's token did it"

step "G2.4 home3's and sign-in's examples"
as "$WRITER_a" 0 secret generate pg password --tenant a
as "$WRITER_a" 0 plan -f "$ROOT/examples/postgres/postgres.json" --tenant a
lacks "error[" "the plan of examples/postgres/postgres.json"
need "secret pg field password" "the plan of examples/postgres/postgres.json"
# The workload of examples/home3/app.json, its second line; its route needs a domain, a
# gateway and an identity provider, which are the root's and not what this step shows.
APP=$(sed -n 2p "$ROOT/examples/home3/app.json" | sed 's/,[[:space:]]*$//')
case $APP in *'"name": "app"'*'"secret": "pg"'*) ;; *) fail "examples/home3/app.json's second line is not workload app naming secret pg" ;; esac
printf '{"changes": [%s]}\n' "$APP" >"$WORK/g2-home3-app.json"
as "$WRITER_a" 0 plan -f "$WORK/g2-home3-app.json" --tenant a
lacks "error[" "the plan of home3's app"
need "secret pg field password" "the plan of home3's app"
printf '%s' "g2-oidc-client-secret" >"$WORK/g2-oidc"
nx 0 secret set oidc --tenant root <"$WORK/g2-oidc"
put_json g2-idp '{"changes":[{"op":"put","kind":"identity_provider","name":"home","fields":{"issuer":"https://127.0.0.1:1","client_id":"nextgen-test","client_secret":"oidc"}}]}' >/dev/null
nx 0 plan -f "$WORK/g2-idp.json" --tenant root
lacks "error[" "the plan of the identity provider"
need "secret oidc field value: version 1, the client secret" "the plan of the identity provider"
say "alice generates pg in a and plans examples/postgres/postgres.json and home3's app; the owner sets oidc and plans sign-in's identity provider; no P0407"
pass G2.4 "home3's and sign-in's examples still plan: one writer wrote both sides"
