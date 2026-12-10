#!/bin/bash
# Typed references, slice 4: only enrolment writes nodes (plans/typed-references.md, decision
# 10 (b); "Build log: slice 4", P0402). A person may add a field to a seed kind (P0519): can a
# person then become the writer of the node kind or its objects, and does enrolment still work
# after? Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice4-writers.sh
#
# W1  a person's put, delete, and put setting actor, of node objects: P0402; in a tenant below
#     the root too; a tenant kind named node (P0207).
# W2  a person adds an optional field (with a default step) to the seed kind node. Who writes
#     the kind object and the node objects after; enrolment of a new node, and an actor change
#     of a known node, after; restart.
# W3  a person adds a required field with no default to the seed kind node while no node
#     object exists (a fresh store with no node token): then a node token is added, and the
#     server restarted.
# W4  the same with node objects present: the migration needs a default; then a node with a new
#     token.
# W5  the same on the seed kind actor, to see whether W4 is older than slice 4.
# W6  W4's kind change, then a known node's token made again (a new actor for its object).
# W8  W4's kind change, a new node's token, then a person's token: does the person's token
#     work; does removing the node's token line repair it.
# W7  a person's delete of the kind node, and a change to its field actor.
. "$(dirname "$0")/typed-refs-slice4-common.sh"
B=$W/w
start "$B" || exit 2
A1=$(actorof n1)

# kindput NAME FIELDS-JSON MIGRATION-JSON: a changeset putting kind NAME in the root with the
# class, converges, copies and diagnoses it has now.
kindput() {
	local cl cv cp dg
	nx get kind "$1" --tenant root --field class; cl=$OUT
	nx get kind "$1" --tenant root --field converges; cv=$OUT
	nx get kind "$1" --tenant root --field copies; cp=$OUT
	nx get kind "$1" --tenant root --field diagnoses; dg=$OUT
	printf '{"changes": [{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "%s", "converges": "%s", "copies": %s, "diagnoses": %s, "fields": %s, "migration": %s}}]}\n' \
		"$1" "$cl" "$cv" "${cp:-[]}" "${dg:-[]}" "$2" "${3:-[]}"
}
# addfield KIND FIELD-JSON: the kind's fields with FIELD-JSON appended.
addfield() {
	nx get kind "$1" --tenant root --field fields
	say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f.append(json.loads(sys.argv[1])); print(json.dumps(f))' "$2"
}

say "== W1: a person's writes of node objects"
cs root "$(P node n9 "{\"actor\": \"$A1\"}")"
has 'error[P0402]' && held "W1 put node n9: $(say "$OUT" | grep error | head -1)" || bad "W1 put node n9: $OUT"
cs root "$(P node n1 "{\"actor\": \"$A1\"}")"
has 'error[P0402]' && held "W1b put node n1 (setting actor to its own value): P0402" || bad "W1b: $OUT"
cs root "$(Dl node n1)"
has 'error[P0402]' && held "W1c delete node n1: P0402" || bad "W1c: $OUT"
tenant demo >/dev/null
cs demo "$(P node n9 "{\"actor\": \"$A1\"}")"
has 'error' && held "W1d put node in root/demo refused: $(say "$OUT" | grep error | head -1)" || bad "W1d put node in root/demo: $OUT"
js demo '{"changes": [{"op": "put", "kind": "kind", "name": "node", "fields": {"class": "declared", "fields": [{"name": "x", "type": {"base": "string", "max_len": 8}, "default": "", "effect": "live"}]}}]}'
has 'error' && held "W1e a kind named node in root/demo refused: $(say "$OUT" | grep error | head -1)" || bad "W1e root/demo declared a kind node: $OUT"
# A changeset that moves n1's actor through an update of only that field, from a person.
cs root "{\"op\": \"put\", \"kind\": \"node\", \"name\": \"n1\", \"fields\": {\"actor\": \"$(actorof n1 | sed 's/.$/0/')\"}}"
has 'error[P0402]' && held "W1f a person's change of node n1's actor: P0402" || bad "W1f: $OUT"

say "== W2: a person adds an optional field to the seed kind node"
FS=$(addfield node '{"name": "rack", "type": {"base": "string", "max_len": 16}, "default": "none", "effect": "live"}')
kindput node "$FS" '[{"step": "default", "field": "rack", "value": "none"}]' >"$W/w2.json"
nx apply -f "$W/w2.json" --tenant root
note "the kind change: exit $CODE: $(say "$OUT" | grep -E 'error|committed|rewrit' | head -3 | tr '\n' '|')"
if [ "$CODE" = 0 ]; then
	nx get kind node --tenant root --field writer
	note "kind node's writer is now: $OUT"
	nx get node n1 --tenant root --field writer
	WN=$OUT
	note "node n1's writer after the migration: $WN"
	case $WN in *owner*) bad "W2 the migration made the person the writer of node n1";; *) held "W2 node n1's writer after the migration: $WN";; esac
	cs root "$(P node n1 "{\"actor\": \"$A1\", \"rack\": \"r1\"}")"
	has 'error[P0402]' && held "W2b a person's put of node n1 setting the added field: P0402" || bad "W2b the person wrote node n1: $(say "$OUT" | grep -E 'error|committed' | head -2)"
	t=$(tokadd n2)
	sleep 2.5
	nx get node n2 --tenant root --field rack
	[ "$CODE" = 0 ] && held "W2c enrolment puts a new node n2 after the kind change (rack $OUT)" || bad "W2c node n2 not made: $OUT; server log: $(grep -E 'enrol|failed' "$B.out" | tail -2 | tr '\n' '|')"
	# n1's actor changes: its line given a new actor identity.
	NEWID=$("$NEXTGEN" token add --file "$W/scratch-tokens" --node n1 >/dev/null; grep -o '"id":"[^"]*"' "$W/scratch-tokens" | tail -1 | cut -d'"' -f4)
	sed -e "/\"name\":\"n1\"/s/\"id\":\"[^\"]*\"/\"id\":\"$NEWID\"/" "$TOK" >"$TOK.x"; cat "$TOK.x" >"$TOK"; rm -f "$TOK.x"
	stop
	if start "$B"; then
		held "W2d the server restarts after the kind change and an actor change for n1"
		nx get node n1 --tenant root --field actor
		[ "$OUT" = "$NEWID" ] && held "W2e enrolment updated node n1's actor" || bad "W2e node n1's actor $OUT, want $NEWID"
	else
		bad "W2d the server does not start: $(tail -3 "$B.err" | tr '\n' '|')"
		start "$B" 2>/dev/null
	fi
fi
stop

say "== W3: a required field with no default, on a store with no node object"
TOK0=$TOK
TOK=$W/tokens3
# The owner of this store: a new token for a new file.
TOKEN_owner3=$("$NEXTGEN" token add --file "$W/tokens3" --person owner --role admin | tail -1)
SAVE=$TOKEN_owner
TOKEN_owner=$TOKEN_owner3
B3=$W/w3
start "$B3" || exit 2
nx list node --tenant root
note "nodes: $(say "$OUT" | grep -vc '^$')"
FS=$(addfield node '{"name": "serial", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}')
kindput node "$FS" '[]' >"$W/w3.json"
nx apply -f "$W/w3.json" --tenant root
note "the kind change: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -3 | tr '\n' '|')"
if [ "$CODE" = 0 ]; then
	t=$(tokadd n3)
	sleep 2.5
	nx get node n3 --tenant root --field id
	note "on-demand enrolment of n3: get node n3: exit $CODE; server log: $(grep -iE 'enrol.*(fail|n3)|P0101' "$B3.out" | tail -2 | tr '\n' '|')"
	nodeok n3 "$t" "$W/f-n3" && note "n3's session works" || note "n3's session: $(lastlog n3 "$W/f-n3")"
	stop
	if start "$B3"; then
		held "W3 the server starts with a node token after a person made a node field required"
		nx get node n3 --tenant root --field id
		[ "$CODE" = 0 ] && note "node n3 exists" || note "node n3 does not exist: $OUT"
	else
		bad "W3 a person's kind change (a required field on the seed kind node, no default) stops the server from starting once a node token is added: $(grep -E 'error|enrol' "$B3.err" "$B3.out" | tail -3 | tr '\n' '|')"
	fi
else
	held "W3 a required field with no default on the seed kind node is refused: $(say "$OUT" | grep error | head -1)"
fi
stop
TOKEN_owner=$SAVE
TOK=$TOK0

say "== W4: a required field with a default step, node objects present"
B4=$W/w4
start "$B4" || exit 2
FS=$(addfield node '{"name": "serial", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}')
kindput node "$FS" '[{"step": "default", "field": "serial", "value": "x"}]' >"$W/w4.json"
nx apply -f "$W/w4.json" --tenant root
note "the kind change: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -3 | tr '\n' '|')"
if [ "$CODE" = 0 ]; then
	t=$(tokadd n4)
	sleep 2.5
	nx get node n4 --tenant root --field id
	E4=$CODE
	note "on-demand enrolment of n4: get node n4: exit $CODE; server log: $(grep -iE 'enrol' "$B4.out" | tail -2 | cut -c1-300 | tr '\n' '|')"
	stop
	if start "$B4"; then
		[ "$E4" = 0 ] && held "W4 enrolment puts node n4 under a required added field, and the server restarts" || note "W4 the server restarts, node n4 not made"
		nx get node n4 --tenant root --field id
		[ "$CODE" = 0 ] || bad "W4b node n4 not made after the restart: $OUT"
	else
		bad "W4 a person's kind change (a required field on the seed kind node, with a default step) stops the server from starting once a new node token is added: $(grep -hE 'error|enrol' "$B4.err" "$B4.out" | tail -3 | cut -c1-400 | tr '\n' '|')"
	fi
else
	held "W4 refused: $(say "$OUT" | grep error | head -1)"
fi
stop

say "== W5: the same on the seed kind actor (is W4 new in slice 4, or older?)"
TOK0=$TOK
TOK=$W/tokens5
TOKEN_owner5=$("$NEXTGEN" token add --file "$TOK" --person owner --role admin | tail -1)
SAVE=$TOKEN_owner
TOKEN_owner=$TOKEN_owner5
B5=$W/w5
start "$B5" || exit 2
FS=$(addfield actor '{"name": "serial", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}')
kindput actor "$FS" '[{"step": "default", "field": "serial", "value": "x"}]' >"$W/w5.json"
nx apply -f "$W/w5.json" --tenant root
note "the kind change on actor: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -3 | tr '\n' '|')"
if [ "$CODE" = 0 ]; then
	"$NEXTGEN" token add --file "$TOK" --person bob --role admin >/dev/null
	stop
	if start "$B5"; then held "W5 a new person's token after a required field on actor: the server starts"; else
		note "W5 (not slice 4's: the seed kind actor) a required field on actor stops the server from starting once a new person's token is added: $(grep -hE 'enrolment' "$B5.err" | tail -1 | cut -c1-300)"
	fi
else
	note "W5 refused: $(say "$OUT" | grep error | head -1)"
fi
stop
TOKEN_owner=$SAVE
TOK=$TOK0

say "== W6: a required node field, then a known node's actor changes"
TOK=$W/tokens6
TOKEN_owner6=$("$NEXTGEN" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_owner=$TOKEN_owner6
"$NEXTGEN" token add --file "$TOK" --node n6 >/dev/null
B6=$W/w6
start "$B6" || exit 2
FS=$(addfield node '{"name": "serial", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}')
kindput node "$FS" '[{"step": "default", "field": "serial", "value": "x"}]' >"$W/w6.json"
nx apply -f "$W/w6.json" --tenant root
note "the kind change: exit $CODE: $(say "$OUT" | grep -E 'error|committed' | head -2 | tr '\n' '|')"
"$NEXTGEN" token remove --file "$TOK" --node n6 >/dev/null
"$NEXTGEN" token add --file "$TOK" --node n6 >/dev/null # a new actor for a known node
stop
if start "$B6"; then held "W6 the server starts after n6's actor changes under a required node field"; else
	bad "W6 the server does not start after node n6's token is made again (a new actor for a known node object) under a required node field: $(grep -hE 'enrolment' "$B6.err" | tail -1 | cut -c1-300)"
fi
stop

say "== W8: after W4's kind change, a person's token added after a new node's token; then the repair"
TOK=$W/tokens8
TOKEN_owner=$("$NEXTGEN" token add --file "$TOK" --person owner --role admin | tail -1)
B8=$W/w8
start "$B8" || exit 2
FS=$(addfield node '{"name": "serial", "type": {"base": "string", "max_len": 16}, "required": true, "effect": "live"}')
kindput node "$FS" '[{"step": "default", "field": "serial", "value": "x"}]' >"$W/w8.json"
nx apply -f "$W/w8.json" --tenant root
tokadd n8 >/dev/null
sleep 1.5
BOB=$("$NEXTGEN" token add --file "$TOK" --person bob --role admin | tail -1)
sleep 2.5
asT "$BOB" get kind node --tenant root --field class
[ "$CODE" = 0 ] && held "W8 bob's token, added after n8's, works on demand" || bad "W8 bob's token, added after node n8's under the required field, does not work: exit $CODE: $(say "$OUT" | head -1 | cut -c1-200)"
stop
tokrm n8
if start "$B8"; then
	held "W8b with n8's token line removed, the server starts"
	asT "$BOB" get kind node --tenant root --field class
	[ "$CODE" = 0 ] && held "W8c and bob's token works" || bad "W8c bob's token still fails: $(say "$OUT" | head -1)"
else
	bad "W8b with n8's token line removed, the server still does not start: $(tail -1 "$B8.err")"
fi
stop

say "== W7: a person's delete of the kind node, and a change to its actor field"
TOK=$W/tokens7
TOKEN_owner=$("$NEXTGEN" token add --file "$TOK" --person owner --role admin | tail -1)
B7=$W/w7
start "$B7" || exit 2
cs root "$(Dl kind node)"
has 'error' && held "W7 delete kind node refused: $(say "$OUT" | grep error | head -1 | cut -c1-200)" || bad "W7 delete kind node: $(say "$OUT" | grep -E 'committed|error' | head -1)"
nx get kind node --tenant root --field fields
FS=$(say "$OUT" | python3 -I -c 'import json,sys; f=json.load(sys.stdin); f[0]["type"]["max_len"]=8; print(json.dumps(f))')
kindput node "$FS" '[]' >"$W/w7.json"
nx apply -f "$W/w7.json" --tenant root
has 'error' && held "W7b a change to node's actor field refused: $(say "$OUT" | grep error | head -1 | cut -c1-200)" || bad "W7b actor field narrowed: $OUT"
stop
TOKEN_owner=$SAVE
TOK=$TOK0
TOKEN_owner=$SAVE
TOK=$TOK0
summary
