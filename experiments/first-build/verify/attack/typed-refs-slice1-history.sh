#!/bin/bash
# Typed references, slice 1: history and as-of reads of references inside records
# (plans/typed-references.md, "What an independent verifier should attack", item 3).
# Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice1-history.sh
#
# One object, h1, of kind hk (sources: a list of records {volume: ref volume, spare: ref
# volume, path: string}), is written eight times: records added, reordered, replaced, a gap
# (a record with no volume), emptied, a waiting reference, its resolve by a later entry, and a
# same-changeset delete with a rewrite. A second object, h2, is written once, early, and never
# changed. After each write, get's references, get's fields and sources.volume.resolved are
# kept. At the end, get --at, list --at and get --at --field at each kept index must match
# what was kept, and diff between consecutive indexes names the change.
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
# shot NAME: get NAME's references and fields, and its resolved volumes, as now.
shot() {
	nx get hk "$1" --tenant demo
	say "$OUT" | sed -n -E '/^  (references|fields)$/,$p' | sed 's/^ *//' | grep -v -E '^(references|fields)$'
	nx get hk "$1" --tenant demo --field sources.volume.resolved
	say "resolved: $OUT"
}
shotat() {
	nx get hk "$1" --tenant demo --at "$2"
	say "$OUT" | sed -n -E '/^  (references|fields)$/,$p' | sed 's/^ *//' | grep -v -E '^(references|fields)$'
	nx get hk "$1" --tenant demo --at "$2" --field sources.volume.resolved
	say "resolved: $OUT"
}

start "$W/s" || exit 2
tenant demo >/dev/null
cat >"$J/kind.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "hk", "fields": {"class": "declared", "fields": [
  {"name": "sources", "type": {"base": "list", "elem": {"base": "record", "fields": [
    {"name": "volume", "type": {"base": "ref", "ref": "volume"}},
    {"name": "spare", "type": {"base": "ref", "ref": "volume"}},
    {"name": "path", "type": {"base": "string"}}]}}, "default": [], "effect": "live"}]}}]}
EOF
nx apply -f "$J/kind.json" --tenant demo
has committed || { say "kind hk refused: $OUT"; exit 2; }
V='{"class": "pinned", "size": "64Mi"}'
cs demo "$(P volume m1 "$V")" "$(P volume m2 "$V")" "$(P volume m3 "$V")"

WRITES=(
	"$(P hk h1 '{"sources": [{"volume": "m1", "path": "/a"}]}'),$(P hk h2 '{"sources": [{"volume": "m3"}, {"spare": "m2"}]}')"
	"$(P hk h1 '{"sources": [{"volume": "m1"}, {"volume": "m2", "spare": "m3"}]}')"
	"$(P hk h1 '{"sources": [{"volume": "m3"}, {"volume": "m1"}]}')"
	"$(P hk h1 '{"sources": [{"path": "/x"}, {"volume": "m2"}]}')"
	"$(P hk h1 '{"sources": []}')"
	"$(P hk h1 '{"sources": [{"volume": "m1"}, {"volume": "m1"}, {"volume": "m4", "spare": "m2"}]}')"
	"$(P volume m4 "$V")"
	"$(Dl volume m1),$(P hk h1 '{"sources": [{"volume": "m4", "spare": "m2"}]}')"
)
N=${#WRITES[@]}
i=0
while [ $i -lt $N ]; do
	cs demo "${WRITES[$i]}"
	[ -n "$IDX" ] || { say "write $i refused: $OUT"; exit 2; }
	AT[$i]=$IDX
	shot h1 >"$W/h1.$i"
	shot h2 >"$W/h2.$i"
	nx list hk --tenant demo
	say "$OUT" >"$W/list.$i"
	note "write $i at $IDX: $(grep -- '->' "$W/h1.$i" | tr '\n' '|')"
	i=$((i + 1))
done
# One more entry after the last, so that every kept index is strictly in the past.
cs demo "$(P volume m9 "$V")"

say "== get --at, list --at and --field at each index"
i=0
while [ $i -lt $N ]; do
	shotat h1 "${AT[$i]}" >"$W/h1at.$i"
	shotat h2 "${AT[$i]}" >"$W/h2at.$i"
	cmp -s "$W/h1.$i" "$W/h1at.$i" && cmp -s "$W/h2.$i" "$W/h2at.$i"
	ok $? "H$i: at ${AT[$i]}, get --at shows h1's and h2's references, fields and resolved targets as get printed then" "$(diff "$W/h1.$i" "$W/h1at.$i" | tr '\n' '|') $(diff "$W/h2.$i" "$W/h2at.$i" | tr '\n' '|')"
	nx list hk --tenant demo --at "${AT[$i]}"
	# list --at prints each object's fields; they must be get's fields then.
	L=$(say "$OUT" | grep '^    sources = ' | sed 's/^    sources = //' | tr '\n' '|')
	G=$( (grep -E '^[0-9]+ sources' "$W/h1.$i"; grep -E '^[0-9]+ sources' "$W/h2.$i") | sed -E 's/^[0-9]+ sources +//' | tr '\n' '|')
	[ "$L" = "$G" ]
	ok $? "H$i: list --at ${AT[$i]} shows the sources get printed then" "list: $L get: $G"
	i=$((i + 1))
done

say "== diff between consecutive indexes"
H1=$(idof hk h1 demo)
i=1
while [ $i -lt $N ]; do
	nx diff --from "${AT[$((i - 1))]}" --to "${AT[$i]}" --id "$H1"
	d=$(say "$OUT" | grep -E '^ +(sources|~)' | sed 's/^ *//' | tr '\n' '|')
	if [ $i = 6 ]; then
		# Only a resolve: a reference target is not a field, so no change to h1's fields.
		case "$d" in *"sources (field"*) false ;; *) true ;; esac
		ok $? "D$i: diff ${AT[$((i - 1))]}..${AT[$i]} (only m4's resolve) shows no change to sources" "$d"
	else
		case "$d" in *"sources (field"*) true ;; *) false ;; esac
		ok $? "D$i: diff ${AT[$((i - 1))]}..${AT[$i]} names sources" "$d"
	fi
	note "D$i: $d"
	i=$((i + 1))
done

say "== the resolve and the delete as of their indexes"
R5=$(grep -- '->' "$W/h1at.5" | tr '\n' '|')
R6=$(grep -- '->' "$W/h1at.6" | tr '\n' '|')
case "$R5" in *"sources[2].volume -> m4 unresolved"*) case "$R6" in *"sources[2].volume -> m4 0"*) true ;; *) false ;; esac ;; *) false ;; esac
ok $? "H: m4's reference is unresolved at ${AT[5]} and resolved at ${AT[6]}" "at 5: $R5 at 6: $R6"
stop
DR=$(drift)
[ -z "$DR" ]
ok $? "the reference history agrees with store_refs" "$(say "$DR" | head -5 | tr '\n' '|')"
summary
