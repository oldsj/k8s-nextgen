#!/bin/bash
# The controller model, slice 1, attack 7: node remove, and enrolment again under the old
# name, around a retirement the node holds. Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/controllers-slice1-nodes.sh
#
# Workload pg mounts volume db on the fake node n1; workload keep mounts volume kept there
# too and is never deleted. The node goes away (kill -9). pg and db are deleted: both retire
# held by the node.
# N1. node remove n1 (after token remove): pg's instance is stopped by decision, db's node
#     record reads lost, both retire, and the node object is retired in its own entry.
# N2. A token for n1 is added again: a new node object under the old name, the old one still
#     retired, and the retired pg and db untouched.
# N3. The same node directory returns under the new enrolment: what it is told of the old db
#     (retired, lost) and of kept (live, fixed on the name n1); a new pg and db under the old
#     names run there with a new volume identity.
# N4. A restart of the server writes nothing more, and no stored reference names a tombstoned
#     object.
. "$(dirname "$0")/controllers-slice1-common.sh"
B=$W/n
up "$B" || exit 2
tenant demo >/dev/null
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")" "$(P volume kept "$V")" "$(P workload keep "$(wl "[$(m kept /data)]" "[]")")"
committed || { say "setup refused: $OUT"; exit 2; }
node "$B.f1" "pg=ok,keep=ok"
for w in pg keep; do waitview 30 converged view workload $w --tenant demo --field outcome.state || { say "$w never converged"; exit 2; }; done
PG=$(idof workload pg demo); DB=$(idof volume db demo); KEPT=$(idof volume kept demo); KEEP=$(idof workload keep demo)
NO=$(idof node n1 root)
killfake
cs demo "$(Dl workload pg)" "$(Dl volume db)"
note "with the node away: pg $(state "$PG"), db $(state "$DB")"

say "== N1: node remove"
"$NEXTGEN" token remove --file "$TOK" --node n1 >/dev/null
i=0; until nx node remove n1 && [ "$CODE" = 0 ]; do i=$((i + 1)); [ $i -gt 50 ] && break; sleep 0.2; done
note "node remove n1: exit $CODE: $(say "$OUT" | tr '\n' '|' | cut -c1-200)"
waitstate "$DB" retired 30 && [ "$(state "$PG")" = retired ] && held "N1 pg and db retired after node remove" || bad "N1 pg $(state "$PG"), db $(state "$DB") after node remove"
[ "$(state "$NO")" = retired ] && held "N1a the node object is retired" || bad "N1a the node object is $(state "$NO")"
nx decisions --from 1.0 --target "$DB"
say "$OUT" | grep -q 'volume_node db node n1 lost' && held "N1b db's node record reads lost" || bad "N1b db's decisions: $(say "$OUT" | tail -3 | cut -c1-160 | tr '\n' '|')"
note "the live workload keep, placed on the removed node: $(nx view workload keep --tenant demo; say "$OUT" | grep -iE 'instance|node|state|outcome' | head -4 | tr '\n' '|' | cut -c1-300)"
note "the live volume kept: $(nx explain --id "$KEPT"; say "$OUT" | tail -2 | cut -c1-200 | tr '\n' '|')"

say "== N2: a token for n1 again"
TOKEN_n1=$("$NEXTGEN" token add --file "$TOK" --node n1 | tail -1)
i=0; until nx get node n1 --tenant root --field id && [ "$CODE" = 0 ]; do i=$((i + 1)); [ $i -gt 50 ] && break; sleep 0.2; done
NN=$OUT
[ "$CODE" = 0 ] && [ "$NN" != "$NO" ] && [ "$(state "$NO")" = retired ] && held "N2 a new node object n1 ($NN) beside the retired one" || bad "N2 get node n1: exit $CODE: $NN; the old one is $(state "$NO")"
[ "$(state "$PG")" = retired ] && [ "$(state "$DB")" = retired ] && held "N2a the retired pg and db stay retired" || bad "N2a pg $(state "$PG"), db $(state "$DB")"

say "== N3: the same node directory returns under the new enrolment"
n0=$(wc -l <"$B.f1/log")
node "$B.f1" "pg=ok,keep=ok"
sleep 5
note "the node's log since it returned: $(tail -n +$((n0 + 1)) "$B.f1/log" | head -8 | cut -c1-120 | tr '\n' '|')"
cs demo "$(P volume db "$V")" "$(P workload pg "$(wl "[$(m db /data)]" "[]")")"
committed || note "a new pg and db: $(say "$OUT" | grep error | head -2 | tr '\n' '|')"
PGN=$(idof workload pg demo); DBN=$(idof volume db demo)
waitview 30 converged view workload pg --tenant demo --field outcome.state && held "N3 a new pg and db under the old names run on the node enrolled again" || bad "N3 the new pg reads $(nx view workload pg --tenant demo --field outcome.state; say "$OUT")"
nx get --id "$PGN"
has "mounts[0].volume -> db $DBN" && [ "$DBN" != "$DB" ] && held "N3a the new pg refers to the new db" || bad "N3a $(say "$OUT" | grep -- '->')"
nx explain --id "$DB"
note "explain of the old db: $(say "$OUT" | sed -n '2p' | cut -c1-160)"
nodangle "N3b"

say "== N4: a restart"
L=$(last)
stopfake; stop
up "$B" || exit 2
sleep 2
[ "$(last)" = "$L" ] && held "N4 a restart writes nothing (last $L)" || note "N4 last was $L and is $(last) after a restart"
[ "$(state "$NO")" = retired ] && [ "$(state "$NN")" = live ] && held "N4a the old node object is retired and the new one live" || bad "N4a old $(state "$NO"), new $(state "$NN")"
nodangle "N4b"
stop
summary
