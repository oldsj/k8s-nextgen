#!/bin/bash
# Typed references, slice 1: a token scoped below the root must not learn, through a refusal,
# a plan or a history read about a record's reference, the name or identity of an object
# outside its scope. Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice1-scope.sh
#
# Kind sk, declared in root/demo (sources: a list of records {volume: ref volume}), is used
# in root/demo and in root/demo/sub. LOW is an admin token scoped to root/demo/sub; in this
# build such a token only reads (A0101), so the owner writes and LOW reads. In root/demo:
# volume hidden, object top naming it, object top3 waiting on the name later. Every line LOW
# is shown is searched for top's, top3's and hidden's names and identities.
. "$(dirname "$0")/typed-refs-slice1-common.sh"
J=$W/j
mkdir -p "$J"
P() { printf '{"op": "put", "kind": "%s", "name": "%s", "fields": %s}' "$1" "$2" "$3"; }
Dl() { printf '{"op": "delete", "kind": "%s", "name": "%s"}' "$1" "$2"; }
cs() {
	local t=$1
	shift
	local IFS=,
	printf '{"changes": [%s]}\n' "$*" >"$J/cs.json"
	nx apply -f "$J/cs.json" --tenant "$t"
	IDX=$(say "$OUT" | sed -n 's/^committed at index //p')
}
V='{"class": "pinned", "size": "64Mi"}'

start "$W/s" || exit 2
tenant demo >/dev/null
cs demo "$(P tenant sub '{"description": "below demo"}')"
cat >"$J/kind.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "sk", "fields": {"class": "declared", "fields": [
  {"name": "sources", "type": {"base": "list", "elem": {"base": "record", "fields": [
    {"name": "volume", "type": {"base": "ref", "ref": "volume"}}]}}, "default": [], "effect": "live"}]}}]}
EOF
nx apply -f "$J/kind.json" --tenant demo
cs demo "$(P volume hidden "$V")"
cs demo "$(P sk top '{"sources": [{"volume": "hidden"}]}')" "$(P sk top3 '{"sources": [{"volume": "later"}]}')"
TOPAT=$IDX
TOP=$(idof sk top demo)
TOP3=$(idof sk top3 demo)
HID=$(idof volume hidden demo)
stop
LOWTOK=$("$NEXTGEN" token add --file "$TOK" --person low --role admin --tenant root/demo/sub | tail -1)
start "$W/s" || exit 2
lx() { asT "$LOWTOK" "$@"; }
SEEN=$W/low-saw
: >"$SEEN"
lowsaw() { say "$OUT" >>"$SEEN"; }
leak() { # leak CASE [WORDS]: HELD if LOW's last output names none of top, top3, hidden or their
	# identities, apart from WORDS, which LOW itself sent.
	local hit="" o=$OUT w
	for w in ${2:-}; do o=${o//"$w"/}; done
	for x in "$TOP" "$TOP3" "$HID" top3 "sk top " "hidden $HID"; do
		case $o in *"$x"*) hit="$hit [$x]" ;; esac
	done
	[ -z "$hit" ]
	ok $? "$1" "LOW was shown$hit: $(say "$OUT" | head -3 | tr '\n' '|')"
}

say "== A1: an object in LOW's tenant names hidden, which exists only in root/demo"
# A token below the root only reads in this build (A0101), so the owner writes in
# root/demo/sub and LOW reads.
printf '{"changes": [%s]}\n' "$(P sk low '{"sources": [{"volume": "hidden"}]}')" >"$J/low.json"
lx plan -f "$J/low.json" --tenant root/demo/sub
lowsaw
note "LOW's plan: exit $CODE: $(say "$OUT" | head -1)"
leak "A1: LOW's plan names nothing outside its scope"
nx plan -f "$J/low.json" --tenant root/demo/sub
note "the owner's plan: $(say "$OUT" | grep -- '->' | sed 's/^ *//')"
cs root/demo/sub "$(P sk low '{"sources": [{"volume": "hidden"}]}')"
LOWAT=$IDX
LOWID=$(idof sk low root/demo/sub)
for args in "get sk low --tenant root/demo/sub" "get sk low --tenant root/demo/sub --at $LOWAT" "get --id $LOWID --at $LOWAT" \
	"list sk --tenant root/demo/sub --at $LOWAT" "diff --from $TOPAT --to $LOWAT --id $LOWID" "diff --from $TOPAT --to $LOWAT --tenant root/demo/sub" \
	"history --id $LOWID"; do
	# shellcheck disable=SC2086
	lx $args
	lowsaw
	note "LOW's \"$args\": exit $CODE"
	leak "A1: LOW's \"$args\" names nothing outside its scope"
done
lx get sk low --tenant root/demo/sub
has "sources[0].volume -> hidden unresolved"
ok $? "A1: low.sources[0].volume -> hidden is unresolved, as LOW reads it" "$OUT"

say "== A2: LOW reads top, outside its scope, by identity"
for args in "get --id $TOP" "get --id $TOP --at $TOPAT" "diff --from $TOPAT --to $TOPAT --id $TOP" "history --id $TOP" "explain --id $TOP" \
	"get sk top --tenant root/demo" "get sk top --tenant root/demo --at $TOPAT" "list sk --tenant root/demo --at $TOPAT" \
	"get --id $HID" "get volume hidden --tenant root/demo"; do
	# shellcheck disable=SC2086
	lx $args
	o=$OUT
	for w in $args; do o=${o//"$w"/}; done
	say "$o" >>"$SEEN"
	[ "$CODE" != 0 ]
	ok $? "A2: LOW's \"$args\" is refused (exit $CODE)" "$OUT"
	leak "A2: LOW's \"$args\" names nothing outside its scope but what LOW sent" "$args"
done

say "== A3: LOW deletes hidden in root/demo, which top refers to"
lx delete volume hidden --tenant root/demo
lowsaw
[ "$CODE" != 0 ]
ok $? "A3: refused (exit $CODE)" "$OUT"
leak "A3: the refusal does not name top, the referrer outside LOW's scope"
note "A3: $(say "$OUT" | head -2 | tr '\n' ' ')"

say "== A4: a volume in LOW's tenant whose name top3 (in root/demo) waits on"
cs root/demo/sub "$(P volume later "$V")"
LATERAT=$IDX
nx get sk top3 --tenant demo
has "sources[0].volume -> later unresolved"
ok $? "A4: volume later made in root/demo/sub does not resolve top3's reference in root/demo" "$OUT"
for args in "get volume later --tenant root/demo/sub" "diff --from $TOPAT --to $LATERAT --tenant root/demo/sub" \
	"list volume --tenant root/demo/sub --at $LATERAT"; do
	# shellcheck disable=SC2086
	lx $args
	lowsaw
	leak "A4: LOW's \"$args\" names nothing outside its scope"
done
cs root/demo/sub "$(Dl volume later)"
[ -n "$IDX" ]
ok $? "A4: volume later in root/demo/sub is deletable; top3's waiting name in root/demo does not hold it" "$OUT"

say "== A5: everything LOW was shown"
OUT=$(cat "$SEEN")
leak "A5: nothing LOW was shown in this run names top, top3, hidden or their identities"
stop
summary
