#!/bin/bash
# Typed references, slice 1: attacks on the claim that (object, field, position) names one
# reference, because a record's sub-field identity never collides with a field's or another
# sub-field's in the same kind, across kind revisions; and on the shapes the slice says are
# not built. Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice1-identity.sh
#
# Cases:
#   I1  a new field given, by an explicit id, the identity of a record sub-field that the
#       same revision drops (the drop's references, the new field's, history by name);
#   I2  a new field given a kept sub-field's identity: refused;
#   I3  a new record field whose sub-field is given a kept field's identity: refused;
#   I4  a compatible revision adds a record field with references: new identities, and a
#       refusal of an older object's target names the sub-field, not "field N";
#   I5  a reference sub-field naming a kind that does not exist: refused at declaration, as a
#       top-level reference to it is (P0202);
#   I6  shapes not built: a record in a map, a record outside a list, a record in a record, a
#       list in a record, refused before anything is stored; a "." in a field or sub-field
#       name refused;
#   I7  a sub-field given an identity above the engine's cap: refused, as a field's is;
#   I8  a record field dropped by one revision, another added by the next: new identities,
#       each reference named by its own revision.
. "$(dirname "$0")/typed-refs-slice1-common.sh"
CASES=${CASES:-"I1 I2 I3 I4 I5 I6 I7 I8"}
wants() { case " $CASES " in *" $1 "*) return 0 ;; esac; return 1; }
J=$W/j
mkdir -p "$J"
# kind NAME FIELDS-JSON [MIGRATION-JSON] > file
kindf() { printf '{"changes": [{"op": "put", "kind": "kind", "name": "%s", "fields": {"class": "declared", "fields": [%s]%s}}]}\n' "$1" "$2" "${3:+, \"migration\": $3}"; }
put() { printf '{"changes": [{"op": "put", "kind": "%s", "name": "%s", "fields": %s}]}\n' "$1" "$2" "$3"; }
del() { printf '{"changes": [{"op": "delete", "kind": "%s", "name": "%s"}]}\n' "$1" "$2"; }
apply() { nx apply -f "$1" --tenant "${2:-demo}"; IDX=$(say "$OUT" | sed -n 's/^committed at index //p'); }

start "$W/s" || exit 2
tenant demo >/dev/null
for v in v1 v2 v3 v4 v5 v6; do vol demo $v; done

SRC='{"name": "sources", "type": {"base": "list", "elem": {"base": "record", "fields": [{"name": "volume", "type": {"base": "ref", "ref": "volume"}}, {"name": "path", "type": {"base": "string"}}]}}, "default": [], "effect": "live"}'
A='{"name": "a", "type": {"base": "string"}, "default": "", "effect": "live"}'

if wants I1; then
	say "== I1: a dropped sub-field's identity given to a new field in the same revision"
	kindf ik "$A, $SRC" >"$J/ik1.json"
	apply "$J/ik1.json"
	nx get kind ik --tenant demo
	note "ik revision 1: $(say "$OUT" | grep -E '^ +[0-9]+ (a|sources) ' | sed 's/^ *//' | tr '\n' '|')"
	put ik o1 '{"sources": [{"volume": "v1", "path": "/x"}]}' >"$J/o1.json"
	apply "$J/o1.json"
	X1=$IDX
	OID=$(idof ik o1 demo)
	# sources is 2, volume 3, path 4. Revision 2 drops sources and gives a new ref field id 3.
	kindf ik "$A, {\"name\": \"target\", \"id\": 3, \"type\": {\"base\": \"ref\", \"ref\": \"volume\"}, \"effect\": \"live\"}" '[{"step": "drop", "field": "sources"}]' >"$J/ik2.json"
	apply "$J/ik2.json"
	X2=$IDX
	if [ -z "$X2" ]; then
		held "I1: a new field given the identity of the sub-field the revision drops is refused: $(say "$OUT" | grep error | head -1)"
	else
		note "accepted at $X2: a field given identity 3, which revision 1's sources.volume held"
		put ik o1 '{"target": "v2"}' >"$J/o1b.json"
		apply "$J/o1b.json"
		X3=$IDX
		del volume v1 >"$J/dv1.json"
		apply "$J/dv1.json"
		[ -n "$IDX" ]
		ok $? "I1a: after the drop, v1 (named by the dropped sources[0].volume) is deletable" "$OUT"
		del volume v2 >"$J/dv2.json"
		apply "$J/dv2.json"
		[ -z "$IDX" ] && has "depends on it through target[0]"
		ok $? "I1b: v2, named by the new field holding identity 3, is not deletable, and the refusal names target[0]" "$OUT"
		R1=$(refs ik o1 --tenant demo --at "$X1")
		R3=$(refs ik o1 --tenant demo --at "$X3")
		note "at $X1: $R1 | at $X3: $R3"
		case "$R1" in "sources[0].volume -> v1 "*) true ;; *) false ;; esac
		ok $? "I1c: as of $X1 the reference reads sources[0].volume -> v1" "$R1"
		case "$R3" in "target[0] -> v2 "*) true ;; *) false ;; esac
		ok $? "I1d: as of $X3 the same (object, 3, 0) reads target[0] -> v2" "$R3"
		nx diff --from "$X1" --to "$X3" --id "$OID"
		note "diff $X1..$X3: $(say "$OUT" | tr '\n' '|')"
		bad "I1e (the claim only, low): the build log's \"no identity is reused across revisions\" does not hold for a given identity: revision 2 of ik gives field target identity 3, which revision 1's sources.volume held. I1a to I1d show no harm: the drop clears identity 3's set in the same entry, and history names each by its own revision"
	fi
fi

if wants I2; then
	say "== I2: a new field given a kept sub-field's identity"
	kindf ik2 "$A, $SRC" >"$J/k.json"
	apply "$J/k.json"
	kindf ik2 "$A, $SRC, {\"name\": \"b\", \"id\": 3, \"type\": {\"base\": \"string\"}, \"effect\": \"live\"}" >"$J/k2.json"
	apply "$J/k2.json"
	[ -z "$IDX" ] && has "used twice"
	ok $? "I2: refused, identity 3 used twice" "$OUT"
fi

if wants I3; then
	say "== I3: a new record field whose sub-field is given a kept field's identity"
	kindf ik3 "$A, $SRC" >"$J/k.json"
	apply "$J/k.json"
	kindf ik3 "$A, $SRC, {\"name\": \"more\", \"type\": {\"base\": \"list\", \"elem\": {\"base\": \"record\", \"fields\": [{\"name\": \"v\", \"id\": 1, \"type\": {\"base\": \"ref\", \"ref\": \"volume\"}}]}}, \"default\": [], \"effect\": \"live\"}" >"$J/k2.json"
	apply "$J/k2.json"
	[ -z "$IDX" ] && has "used twice"
	ok $? "I3: refused, identity 1 used twice" "$OUT"
fi

if wants I4; then
	say "== I4: a compatible revision adds a record field with references"
	kindf ik4 "$A, $SRC" >"$J/k.json"
	apply "$J/k.json"
	put ik4 p1 '{"a": "x", "sources": [{"volume": "v3"}]}' >"$J/p1.json"
	apply "$J/p1.json"
	Y1=$IDX
	kindf ik4 "$A, $SRC, {\"name\": \"more\", \"type\": {\"base\": \"list\", \"elem\": {\"base\": \"record\", \"fields\": [{\"name\": \"w\", \"type\": {\"base\": \"ref\", \"ref\": \"volume\"}}, {\"name\": \"u\", \"type\": {\"base\": \"ref\", \"ref\": \"volume\"}}]}}, \"default\": [], \"effect\": \"live\"}" >"$J/k2.json"
	apply "$J/k2.json"
	nx get kind ik4 --tenant demo
	F=$(say "$OUT" | grep -E '^ +[0-9]+ (a|sources|more) ' | sed 's/^ *//' | tr '\n' '|')
	note "ik4 revision 2: $F"
	case "$F" in *"5 more"*"{6 w ref, 7 u ref}"*) true ;; *) false ;; esac
	ok $? "I4a: the added record field and its sub-fields take 5, 6 and 7, after revision 1's 1 to 4" "$F"
	# An object written under revision 1 is updated with only the new field.
	put ik4 p1 '{"a": "x", "sources": [{"volume": "v3"}], "more": [{"w": "v4", "u": "v3"}]}' >"$J/p1b.json"
	apply "$J/p1b.json"
	del volume v4 >"$J/dv4.json"
	apply "$J/dv4.json"
	[ -z "$IDX" ] && has "depends on it through more[0].w;"
	ok $? "I4b: deleting v4 is refused through more[0].w (not \"field 6\")" "$(say "$OUT" | grep error)"
	del volume v3 >"$J/dv3.json"
	apply "$J/dv3.json"
	[ -z "$IDX" ] && has "through sources[0].volume;" && has "through more[0].u;"
	ok $? "I4c: deleting v3 is refused through sources[0].volume and more[0].u" "$(say "$OUT" | grep error | tr '\n' '|')"
	R=$(refs ik4 p1 --tenant demo --at "$Y1")
	note "as of $Y1 (revision 1): $R"
	case "$R" in "sources[0].volume -> v3 "*) [ "$(say "$R" | wc -l | tr -d ' ')" = 1 ] ;; *) false ;; esac
	ok $? "I4d: as of $Y1, under revision 1, only sources[0].volume" "$R"
fi

if wants I5; then
	say "== I5: a reference sub-field naming a kind that does not exist"
	kindf ik5 "{\"name\": \"t\", \"type\": {\"base\": \"ref\", \"ref\": \"nosuchkind\"}, \"effect\": \"live\"}" >"$J/k5a.json"
	apply "$J/k5a.json"
	note "top-level: $(say "$OUT" | head -1)"
	kindf ik6 "{\"name\": \"s\", \"type\": {\"base\": \"list\", \"elem\": {\"base\": \"record\", \"fields\": [{\"name\": \"t\", \"type\": {\"base\": \"ref\", \"ref\": \"nosuchkind\"}}]}}, \"default\": [], \"effect\": \"live\"}" >"$J/k5b.json"
	apply "$J/k5b.json"
	if [ -z "$IDX" ]; then
		held "I5: refused at declaration: $(say "$OUT" | head -1)"
	else
		bad "I5a: kind ik6, whose record sub-field refers to kind nosuchkind, is accepted at $IDX; the same reference as a top-level field is refused P0202"
		put ik6 q1 '{"s": [{"t": "x"}]}' >"$J/q1.json"
		L=$(last)
		apply "$J/q1.json"
		note "put of ik6 q1: exit $CODE: $OUT"
		[ "$CODE" = 2 ]
		ok $? "I5b: a put of an object naming it is refused as a refusal (exit 2), not a failure" "exit $CODE, last index $L -> $(last): $OUT"
	fi
fi

if wants I6; then
	say "== I6: shapes not built"
	L=$(last)
	for c in \
		'map|{"name": "m", "type": {"base": "map", "elem": {"base": "record", "fields": [{"name": "v", "type": {"base": "ref", "ref": "volume"}}]}}, "default": {}}' \
		'single|{"name": "m", "type": {"base": "record", "fields": [{"name": "v", "type": {"base": "ref", "ref": "volume"}}]}}' \
		'nested|{"name": "m", "type": {"base": "list", "elem": {"base": "record", "fields": [{"name": "inner", "type": {"base": "record", "fields": [{"name": "v", "type": {"base": "ref", "ref": "volume"}}]}}]}}, "default": []}' \
		'listinrecord|{"name": "m", "type": {"base": "list", "elem": {"base": "record", "fields": [{"name": "v", "type": {"base": "list", "elem": {"base": "ref", "ref": "volume"}}}]}}, "default": []}' \
		'dotfield|{"name": "a.b", "type": {"base": "ref", "ref": "volume"}}' \
		'dotsub|{"name": "m", "type": {"base": "list", "elem": {"base": "record", "fields": [{"name": "v.w", "type": {"base": "ref", "ref": "volume"}}]}}, "default": []}'; do
		n=${c%%|*}
		kindf "sh$n" "${c#*|}" >"$J/sh$n.json"
		L=$(last)
		apply "$J/sh$n.json"
		if [ -z "$IDX" ] && [ "$(last)" = "$L" ]; then
			held "I6 $n: refused, nothing stored: $(say "$OUT" | grep error | head -1)"
		else
			K=$IDX
			nx get kind "sh$n" --tenant demo
			F=$(say "$OUT" | grep -E '^ +1 m ' | sed 's/^ *//')
			put "sh$n" z1 '{"m": [{"inner": {"v": "v5"}}]}' >"$J/z1.json"
			apply "$J/z1.json"
			bad "I6 $n: the kind is accepted at $K ($F); a put of an object with a reference in it: $(say "$OUT" | head -1)"
		fi
	done
fi

if wants I7; then
	say "== I7: a sub-field identity above the engine's cap"
	kindf ik7 "{\"name\": \"s\", \"type\": {\"base\": \"list\", \"elem\": {\"base\": \"record\", \"fields\": [{\"name\": \"t\", \"id\": 4000000000, \"type\": {\"base\": \"ref\", \"ref\": \"volume\"}}]}}, \"default\": [], \"effect\": \"live\"}" >"$J/k7.json"
	apply "$J/k7.json"
	if [ -z "$IDX" ]; then
		held "I7: refused: $(say "$OUT" | grep error | head -1)"
	else
		put ik7 r1 '{"s": [{"t": "v5"}]}' >"$J/r1.json"
		apply "$J/r1.json"
		R=$(refs ik7 r1 --tenant demo)
		bad "I7: a sub-field given identity 4000000000 is accepted (a field's is capped at 1000000, P0104); its reference: $R"
	fi
fi

if wants I8; then
	say "== I8: a record field dropped by one revision, then another record field added by the next"
	kindf ik8 "$A, $SRC" >"$J/k8a.json"
	apply "$J/k8a.json"
	put ik8 s1 '{"sources": [{"volume": "v6"}]}' >"$J/s1.json"
	apply "$J/s1.json"
	Z1=$IDX
	kindf ik8 "$A" '[{"step": "drop", "field": "sources"}]' >"$J/k8b.json"
	apply "$J/k8b.json"
	kindf ik8 "$A, {\"name\": \"more\", \"type\": {\"base\": \"list\", \"elem\": {\"base\": \"record\", \"fields\": [{\"name\": \"w\", \"type\": {\"base\": \"ref\", \"ref\": \"volume\"}}]}}, \"default\": [], \"effect\": \"live\"}" >"$J/k8c.json"
	apply "$J/k8c.json"
	nx get kind ik8 --tenant demo
	F=$(say "$OUT" | grep -E '^ +[0-9]+ (a|more) ' | sed 's/^ *//' | tr '\n' '|')
	case "$F" in *"5 more"*"{6 w ref}"*) true ;; *) false ;; esac
	ok $? "I8a: revision 3's record field and sub-field take 5 and 6, after revision 1's 1 to 4" "$F"
	put ik8 s1 '{"more": [{"w": "v6"}]}' >"$J/s1b.json"
	apply "$J/s1b.json"
	Z3=$IDX
	R1=$(refs ik8 s1 --tenant demo --at "$Z1" | tr '\n' '|')
	R3=$(refs ik8 s1 --tenant demo --at "$Z3" | tr '\n' '|')
	case "$R1$R3" in "sources[0].volume -> v6 "*"|more[0].w -> v6 "*"|") true ;; *) false ;; esac
	ok $? "I8b: as of $Z1 sources[0].volume -> v6, as of $Z3 more[0].w -> v6, each named by its own revision" "$R1 $R3"
	del volume v6 >"$J/dv6.json"
	apply "$J/dv6.json"
	[ -z "$IDX" ] && [ "$(say "$OUT" | grep -c 'error\[P0301\]')" = 1 ] && has "ik8 s1" && has "through more[0].w;"
	ok $? "I8c: deleting v6 is refused through ik8 s1's more[0].w, and not through the dropped sources" "$(say "$OUT" | grep error | tr '\n' '|')"
fi

stop
D=$W/s
note "reference drift (history against store_refs): $(drift | wc -l | tr -d ' ') rows"
[ -z "$(drift)" ]
ok $? "the reference history agrees with store_refs at the end" "$(drift | head -5 | tr '\n' '|')"
summary
