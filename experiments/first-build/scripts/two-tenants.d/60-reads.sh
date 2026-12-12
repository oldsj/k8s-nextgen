#!/usr/bin/env bash
# Slice R1 of plans/two-tenants.md: a tenant's explain and what-if. A token whose line holds
# below the root explains what is in its tenants (an object by its tenant, a changeset by its
# tenant, a request by its own actor), gets H0101 for anything else, as for what does not
# exist, and asks a what-if about a node whose answer holds its tenants' instances and nothing
# of any other tenant, not even a count (decision 14). Sourced by scripts/two-tenants.sh after
# its setup (see its header). Run alone, it runs the frame with this file only:
#
#   scripts/two-tenants.d/60-reads.sh
#   NEXTGEN=/path/to/nextgen scripts/two-tenants.d/60-reads.sh   # a prebuilt binary
#
# rows: reads.explain=R1.3
#
# Every object it makes is named r1-*. In a, by alice (TOKEN_a): a workload r1-alpha with a
# route at r1-a.r1.example.com; a secret r1-key with a random value, a workload r1-wait that
# mounts it, and a second version staged, so that r1-wait waits for `secret roll`. In b, by bob
# (TOKEN_b): a pinned volume r1-bvol, a workload r1-bravo that mounts it, and a route at
# r1-b.r1.example.com. In the root, by the owner: a gateway r1-edge on the fake node and a
# domain r1d. Reads are made with a's reader, carol (TOKEN_a_reader), and with a's admin.
#
# What it relies on from nextgen:
#   - `explain ... --json`, `what-if node NODE silent --json`, and H0101 as the one answer for
#     "absent" and "not yours";
#   - the what-if answer to a token below the root has, first in its limits, "answers about
#     tenants other than root/a and those below it are not shown";
#   - an explanation of a workload lists its secrets: "secret NAME: runs version N; version M
#     is staged and waits for `nextgen secret roll NAME` to move it".

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	# Alone: the frame, with this file only.
	TWO_TENANTS_FILES=60 exec bash "$(cd "$(dirname "$0")/.." && pwd)/two-tenants.sh"
fi

R1_READER=$TOKEN_a_reader
if [ -z "$R1_READER" ]; then
	say "no reader token (the seed has no role reader): a's reads are made with a's admin"
	R1_READER=$TOKEN_a
fi
r1apply() { # r1apply TOKEN TENANT NAME JSON: apply; it must commit. The changeset in R1_CS.
	put_json "$3" "$4" >/dev/null
	as "$1" 0 apply -f "$WORK/$3.json" --tenant "$2"
	need committed "apply $3 in $2"
	R1_CS=$(say "$OUT" | sed -n 's/^changeset \([0-9a-f-]*\),.*/\1/p' | head -1)
	[ -n "$R1_CS" ] || fail "apply $3 in $2 printed no changeset: $OUT"
}
# r1miss TOKEN ARGS...: the answer must be H0101; it is kept in R1_MISS.
r1miss() {
	local t=$1
	shift
	as "$t" any "$@"
	[ "$CODE" != 0 ] || fail "nextgen $* was answered: $OUT"
	need "error[H0101]" "nextgen $*"
	R1_MISS=$OUT
}
# r1none WHAT PATTERN...: none of the patterns is in OUT.
r1none() {
	local what=$1 p
	shift
	for p in "$@"; do lacks "$p" "$what"; done
}

step "R1 setup"
wl() { printf '{"op":"put","kind":"workload","name":"%s","fields":{"image":"docker.io/library/busybox:1.37"%s}}' "$1" "${2:+,$2}"; }
printf '%s' "not-a-real-key" >"$WORK/r1-dns"
nx 0 secret set r1-dns --tenant root <"$WORK/r1-dns"
r1apply "$TOKEN_root" root r1-root '{"changes":[{"op":"put","kind":"gateway","name":"r1-edge","fields":{"node":"'"$NODE"'","address":"192.0.2.11"}},{"op":"put","kind":"domain","name":"r1d","fields":{"domain":"r1.example.com","dns":"rfc2136","dns_server":"127.0.0.1:1","dns_key_name":"k","credential":"r1-dns"}}]}'
r1apply "$TOKEN_a" a r1-alpha '{"changes":['"$(wl r1-alpha '"ports":[{"port":8080}]')"',{"op":"put","kind":"route","name":"r1-alpha","fields":{"host":"r1-a.r1.example.com","to":"r1-alpha","port":8080,"who":"public","gateway":"r1-edge"}}]}'
R1_CS_A=$R1_CS
R1_VALUE="r1-value-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
printf '%s' "$R1_VALUE" >"$WORK/r1-value"
as "$TOKEN_a" 0 secret set r1-key password=- --tenant a <"$WORK/r1-value"
need committed "alice's secret set"
r1apply "$TOKEN_a" a r1-wait '{"changes":['"$(wl r1-wait '"secrets":[{"secret":"r1-key","field":"password","path":"/run/secrets/k"}]')"']}'
as "$TOKEN_a" 0 secret set r1-key password=- --stage --tenant a <"$WORK/r1-value"
need "staged" "alice's staged version"
R1_CS_STAGE=$(say "$OUT" | sed -n 's/^changeset \([0-9a-f-]*\),.*/\1/p' | head -1)
r1apply "$TOKEN_b" b r1-bravo '{"changes":[{"op":"put","kind":"volume","name":"r1-bvol","fields":{"class":"pinned","size":"64Mi"}},'"$(wl r1-bravo '"ports":[{"port":8080}],"mounts":[{"volume":"r1-bvol","path":"/data"}]')"',{"op":"put","kind":"route","name":"r1-bravo","fields":{"host":"r1-b.r1.example.com","to":"r1-bravo","port":8080,"who":"public","gateway":"r1-edge"}}]}'
R1_CS_B=$R1_CS
nx 0 get workload r1-bravo --tenant b --field id
R1_ID_B=$OUT
nx 0 get volume r1-bvol --tenant b --field id
R1_VOL_B=$OUT
nx 0 get workload r1-alpha --tenant a --field id
R1_ID_A=$OUT
# What of b must appear nowhere in an answer to a's token: names, paths, identities, the person.
R1_B="r1-bravo r1-bvol r1-b.r1.example.com root/b b/r1 bob $R1_ID_B $R1_VOL_B $R1_CS_B"
# Wait until the root's what-if sees b's volume fixed on the node, so a's answer could hold it.
end=$((SECONDS + 30))
until nx any what-if node "$NODE" silent --json && [ "$CODE" = 0 ] && has '"name": "b/r1-bvol"'; do
	[ "$SECONDS" -ge "$end" ] && fail "the root's what-if does not show b/r1-bvol on $NODE after 30 s: $OUT"
	sleep 0.5
done
say "a: r1-alpha (changeset $R1_CS_A), r1-wait with secret r1-key, version 2 staged; b: r1-bravo $R1_ID_B with r1-bvol on $NODE"

step "R1.1 a's reader explains a's workload and its changeset"
as "$R1_READER" 0 explain workload r1-alpha --tenant a --json
need "\"name\": \"r1-alpha\"" "a's reader explains r1-alpha"
need "$R1_ID_A" "a's reader explains r1-alpha"
as "$R1_READER" 0 explain --id "$R1_ID_A" --json
need "\"name\": \"r1-alpha\"" "a's reader explains r1-alpha by identity"
as "$R1_READER" 0 explain --changeset "$R1_CS_A" --json
need "\"subject\": \"changeset $R1_CS_A\"" "a's reader explains a's changeset"
need "\"tenant\": \"root/a\"" "a's reader explains a's changeset"
need "\"name\": \"r1-alpha\"" "a's reader explains a's changeset"
pass R1.1 "a's reader explains a's workload and its changeset"

step "R1.2 b's, by name, by identity and by changeset"
for who in reader admin; do
	if [ $who = reader ]; then T=$R1_READER; else T=$TOKEN_a; fi
	r1miss "$T" explain workload r1-nosuch --tenant b
	NAME_MISS=$R1_MISS
	r1miss "$T" explain workload r1-bravo --tenant b
	[ "$OUT" = "$NAME_MISS" ] || fail "a's $who: b's workload by name: \"$OUT\", not the answer for one that does not exist: \"$NAME_MISS\""
	r1miss "$T" explain workload r1-bravo --tenant nosuch
	[ "$OUT" = "$NAME_MISS" ] || fail "a's $who: a tenant that does not exist: \"$OUT\", not \"$NAME_MISS\""
	r1miss "$T" explain --id 01a00000-0000-7000-8000-000000000000
	ID_MISS=$R1_MISS
	r1miss "$T" explain --id "$R1_ID_B"
	[ "$OUT" = "$ID_MISS" ] || fail "a's $who: b's workload by identity: \"$OUT\", not \"$ID_MISS\""
	r1miss "$T" explain --id "$R1_VOL_B"
	[ "$OUT" = "$ID_MISS" ] || fail "a's $who: b's volume by identity: \"$OUT\", not \"$ID_MISS\""
	r1miss "$T" explain --changeset 01a00000-0000-7000-8000-000000000000
	CS_MISS=$R1_MISS
	r1miss "$T" explain --changeset "$R1_CS_B"
	[ "$OUT" = "$CS_MISS" ] || fail "a's $who: b's changeset: \"$OUT\", not \"$CS_MISS\""
	r1miss "$T" explain --request 01a00000-0000-7000-8000-000000000000 --actor bob
	say "a's $who: b's workload by name and by identity, b's volume, b's changeset and bob's request each get the bytes of the answer for what does not exist"
done
as "$TOKEN_b" any explain workload r1-alpha --tenant a
need "error[H0101]" "b's admin explains a's r1-alpha"
as "$TOKEN_b" any explain --changeset "$R1_CS_A"
need "error[H0101]" "b's admin explains a's changeset"
pass R1.2 "the same for b's gives H0101, by name, by identity and by changeset"

step "R1.3 a's what-if for the node"
as "$R1_READER" 0 what-if node "$NODE" silent --json
need '"workload": "r1-alpha"' "a's what-if"
need '"workload": "r1-wait"' "a's what-if"
need "r1-a.r1.example.com" "a's what-if: a's route on the gateway"
need "answers about tenants other than root/a and those below it are not shown" "a's what-if"
# shellcheck disable=SC2086 # R1_B is a list of words
r1none "a's what-if" $R1_B
# No count of what was left out: the counts are of a's objects only.
A_OBJS=$(say "$OUT" | sed -n 's/^  "objects": \([0-9]*\),/\1/p')
nx 0 what-if node "$NODE" silent --json
ALL_OBJS=$(say "$OUT" | sed -n 's/^  "objects": \([0-9]*\),/\1/p')
[ -n "$A_OBJS" ] && [ -n "$ALL_OBJS" ] && [ "$A_OBJS" -lt "$ALL_OBJS" ] || fail "a's what-if counts $A_OBJS objects, the root's $ALL_OBJS: a's count should be of a's alone"
as "$R1_READER" 0 what-if node "$NODE" rebooted
# shellcheck disable=SC2086
r1none "a's what-if, rebooted, as text" $R1_B
need "answers about tenants other than root/a" "a's what-if, rebooted, as text"
as "$R1_READER" any what-if node nosuch silent
[ "$CODE" = 2 ] || fail "a's what-if about a node that does not exist exited $CODE: $OUT"
lacks "$NODE" "a's what-if about a node that does not exist: the nodes are the cluster's own"
as "$R1_READER" any what-if volume r1-bvol missing --tenant b
need "error[H0101]" "a's what-if about b's volume"
as "$R1_READER" any what-if volume r1-nosuch missing --tenant nosuch
need "error[H0101]" "a's what-if about a tenant that does not exist"
say "a's what-if: $A_OBJS objects, the root's $ALL_OBJS; b's names, paths, identities, volume, route and person appear nowhere, as JSON or text; an unknown node is refused without the node list; b's volume and an unknown tenant get H0101"
pass R1.3 "a's what-if for the node lists a's instances and none of b's; b's names appear nowhere in the answer"

step "R1.4 the root's what-if"
nx 0 what-if node "$NODE" silent --json
need '"workload": "r1-alpha"' "the root's what-if"
need '"workload": "r1-bravo"' "the root's what-if"
need '"name": "b/r1-bvol"' "the root's what-if"
need "r1-b.r1.example.com" "the root's what-if"
lacks "are not shown" "the root's what-if"
pass R1.4 "the root's what-if lists both"

step "R1.5 a workload that waits on a secret"
as "$R1_READER" 0 explain workload r1-wait --tenant a --json
need "secret r1-key: runs version 1; version 2 is staged and waits for" "a's reader explains r1-wait"
lacks "$R1_VALUE" "a's reader explains r1-wait"
as "$TOKEN_a" 0 explain workload r1-wait --tenant a --json
need "secret r1-key: runs version 1" "a's admin explains r1-wait"
lacks "$R1_VALUE" "a's admin explains r1-wait"
if [ -n "$R1_CS_STAGE" ]; then
	as "$R1_READER" 0 explain --changeset "$R1_CS_STAGE" --json
	need '"name": "r1-key"' "a's reader explains the staged version's changeset"
	lacks "$R1_VALUE" "a's reader explains the staged version's changeset"
	lacks '"applied"' "a's reader explains the staged version's changeset: a secret's story is left out"
fi
pass R1.5 "a's explain of a workload that waits on a secret names the secret and no value"

step "R1.6 a controller's cause in a's explain names no row of the root"
# The fake node restarts as after a reboot: its session, a row of the root, changes, and the
# instances controller places r1-alpha again, so its last decision was invoked by a row a may
# not read.
kill "$NPID" 2>/dev/null
wait "$NPID" 2>/dev/null
NEXTGEN_TOKEN="$TOKEN_node" "$BIN" fake run --server "http://$ADDR" --node "$NODE" --dir "$WORK/node" \
	--script "$FAKE" --time-scale 10 --reboot >>"$WORK/node.out" 2>&1 &
NPID=$!
bgpid "$NPID" # the frame stops it at the end: a step file's NPID does not reach the frame's cleanup
end=$((SECONDS + 30))
until nx any explain workload r1-alpha --tenant a --json && [ "$CODE" = 0 ] && has '"last_cause": "a change at' && ! has "to workload r1-alpha"; do
	[ "$SECONDS" -ge "$end" ] && fail "the root's explain of r1-alpha names no change to another row after the node restarted: $OUT"
	sleep 0.5
done
say "the root's: $(say "$OUT" | grep -m1 '"last_cause"' | sed 's/^ *//')"
as "$R1_READER" 0 explain workload r1-alpha --tenant a --json
need "to an object this token may not read" "a's reader explains r1-alpha after the node restarted"
pass R1.6 "a's explain of r1-alpha gives its controller's last cause without the root's row that invoked it"
