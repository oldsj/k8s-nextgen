#!/bin/bash
# Typed references, slice 4: a node's identity and a token scoped below the root (plans/
# typed-references.md, "Build log: slice 4", fix 3: a reference whose target is in a tenant the
# token may not read is shown by name and tenant, without the identity). Each case prints HELD
# or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice4-scope.sh
#
# A person's kind nk in root/demo has a field n: ref node, which resolves in the root. Object o1
# names node n1. LOW is an admin token scoped to root/demo.
# C1  every read LOW has (get, list, history, get --at, list --at, diff, --field n.resolved,
#     and the API's JSON for object, objects and history) holds neither n1's node object
#     identity nor gateway edge's.
# C2  LOW's other routes (subscribe, changesets, decisions, node, view, explain) are refused.
# C3  node remove n1 while o1 names it: A0105 names "nk o1 in root/demo".
# C4  get node n2 --at an index where n2's first object was retiring.
. "$(dirname "$0")/typed-refs-slice4-common.sh"
B=$W/c
start "$B" || exit 2
tenant demo >/dev/null
cs root "$(gw edge n1 192.0.2.10)"
I0=$IDX
cs demo "$(P kind nk '{"class": "declared", "fields": [{"name": "n", "type": {"base": "ref", "ref": "node"}, "effect": "live"}]}')"
cs demo "$(P nk o1 '{"n": "n1"}')"
committed || { say "setup refused: $OUT"; exit 2; }
I1=$IDX
N1=$(idof node n1 root)
EDGE=$(idof gateway edge root)
O1=$(idof nk o1 demo)
nx get nk o1 --tenant demo
note "the owner reads o1: $(say "$OUT" | grep -- '->' | sed 's/^ *//')"
LOW=$("$NEXTGEN" token add --file "$TOK" --person low --role admin --tenant root/demo | tail -1)
sleep 1.5
SEEN=$W/low-saw
: >"$SEEN"
lx() { asT "$LOW" "$@"; say "$OUT" >>"$SEEN"; }

say "== C1: LOW's reads"
for args in "get nk o1 --tenant root/demo" "get --id $O1" "list nk --tenant root/demo" "history --id $O1" \
	"get nk o1 --tenant root/demo --at $I1" "list nk --tenant root/demo --at $I1" "diff --from $I0 --to $I1 --tenant root/demo" \
	"diff --from $I0 --to $I1 --id $O1" "get nk o1 --tenant root/demo --field n.resolved" "get nk o1 --tenant root/demo --field n"; do
	# shellcheck disable=SC2086
	lx $args
	note "\"$args\": exit $CODE: $(say "$OUT" | grep -E -- '->|withheld|^[0-9a-f-]{36}$|resolved' | head -2 | sed 's/^ *//' | tr '\n' '|')"
	case $OUT in *"$N1"*) bad "C1 \"$args\" shows node n1's identity" ;; *) held "C1 \"$args\" holds no node identity" ;; esac
done
A=$(cat "$D/nextgen.addr")
for path in "object?tenant=root/demo&kind=nk&name=o1" "objects?tenant=root/demo&kind=nk" "history?id=$O1" "object?tenant=root/demo&kind=nk&name=o1&at=$I1"; do
	J=$(curl -s -H "Authorization: Bearer $LOW" "http://$A/v1/$path")
	say "$J" >>"$SEEN"
	case $J in *"$N1"*) bad "C1 the API's /v1/$path holds node n1's identity" ;;
		*'"withheld":true'*) held "C1 /v1/$path: the reference is withheld" ;;
		*) note "C1 /v1/$path: $(say "$J" | cut -c1-200)"; held "C1 /v1/$path holds no node identity" ;; esac
done
grep -q "$N1" "$SEEN" && bad "C1b something LOW was shown holds node n1's identity" || held "C1b nothing LOW was shown holds node n1's identity"
grep -q "$EDGE" "$SEEN" && bad "C1c something LOW was shown holds edge's identity" || held "C1c nothing LOW was shown holds edge's identity"

say "== C2: LOW's other routes"
for path in "subscribe?tenant=root/demo" "changesets?tenant=root/demo" "decisions?tenant=root/demo" "node?name=n1" "view?node=n1" "explain?tenant=root/demo&kind=nk&name=o1" "status"; do
	c=$(curl -s -m 3 -o "$W/c2.out" -w '%{http_code}' -H "Authorization: Bearer $LOW" "http://$A/v1/$path")
	if [ "$c" = 403 ] || [ "$c" = 401 ]; then held "C2 /v1/$path refused ($c)"; else
		grep -q "$N1" "$W/c2.out" && bad "C2 /v1/$path answers $c with node n1's identity" || note "C2 /v1/$path answers $c: $(head -c 200 "$W/c2.out")"
	fi
done

say "== C3: node remove while a tenant's object names the node"
tokrm n1
sleep 1.5
nx node remove n1
has 'error[A0105] node n1 is named by gateway edge, nk o1 in root/demo; change it first' && held "C3 $(say "$OUT" | head -1)" || bad "C3: $OUT"

say "== C4: get node --at while the first object retires"
cs demo "$(P nk o1 '{"n": "n9"}')"
cs root "$(gw edge n9 192.0.2.10)"
nx node remove n1
has "retired node object n1" || note "node remove n1: $OUT"
I_rm=$(nx get --id "$N1" --field index; say "$OUT")
TOKEN_n1=$(tokadd n1)
for k in $(seq 1 50); do nx get node n1 --tenant root --field id; [ "$CODE" = 0 ] && break; sleep 0.1; done
nx get node n1 --tenant root --at "$I_rm"
note "get node n1 --at $I_rm (the old object retiring, no new one yet): exit $CODE: $(say "$OUT" | grep -E 'id |state|not found|error' | head -3 | sed 's/^ *//' | tr '\n' '|')"
nx get node n1 --tenant root --at "$I_rm" --field state
[ "$OUT" = live ] && bad "C4 get node n1 --at $I_rm reads the retiring object as live" || held "C4 get node n1 --at $I_rm: '$OUT'"
stop
summary
