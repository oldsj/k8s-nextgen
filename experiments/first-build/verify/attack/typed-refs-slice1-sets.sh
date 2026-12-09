#!/bin/bash
# Typed references, slice 1: sets left behind or wrongly cleared, and same-changeset cases
# (plans/typed-references.md, "What an independent verifier should attack", items 1 and 2).
# Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice1-sets.sh
#
# Kind bk in root/demo: label (string), vols (list of ref volume), sources (list of records
# {volume: ref volume, spare: ref volume, path: string}), extra (list of records {v: ref
# volume}). The rule checked after each step: a volume is deletable exactly when nothing live
# refers to it, and another field's references on the same object are untouched.
#   S1 retiring the referrer        S5 another field's sets untouched by a put
#   S2 a put that empties the list  S6 a migration that drops a record field (and a tenant below)
#   S3 a put that removes the middle record   S7 a migration that renames a record field
#   S4 a put that clears one sub-field, keeping the record   S8 a migration that keeps it
#   C1 delete target and referrer together
#   C2 delete target, rewrite the referrer without it (the name moves to another sub-field)
#   C3 delete target, rewrite the referrer still naming it
#   C4 two records naming one target   C5 two sub-fields of one record naming one target
#   C6 a record list beside a plain list of references naming one target
#   END the store: no reference from a retired object, no target that is not live, no drift.
. "$(dirname "$0")/typed-refs-slice1-common.sh"
J=$W/j
mkdir -p "$J"
P() { printf '{"op": "put", "kind": "%s", "name": "%s", "fields": %s}' "$1" "$2" "$3"; }
Dl() { printf '{"op": "delete", "kind": "%s", "name": "%s"}' "$1" "$2"; }
# cs TENANT CHANGE...: one changeset; IDX is its index, empty when refused.
cs() {
	local t=$1
	shift
	local IFS=,
	printf '{"changes": [%s]}\n' "$*" >"$J/cs.json"
	nx apply -f "$J/cs.json" --tenant "$t"
	IDX=$(say "$OUT" | sed -n 's/^committed at index //p')
}
errs() { say "$OUT" | grep 'error\[' | sed 's/^.*depends on it through \([^;]*\);.*$/\1/' | tr '\n' ' ' | sed 's/ $//'; }
# deletable CASE VOLUME [TENANT]
deletable() {
	cs "${3:-demo}" "$(Dl volume "$2")"
	[ -n "$IDX" ]
	ok $? "$1: volume $2 is deletable" "$(say "$OUT" | grep error | head -2 | tr '\n' '|')"
}
# refused CASE VOLUME "THROUGH..." [TENANT]: the delete is refused through exactly these places.
refused() {
	cs "${4:-demo}" "$(Dl volume "$2")"
	[ -z "$IDX" ] && [ "$(errs)" = "$3" ]
	ok $? "$1: deleting $2 is refused through $3" "got: $(say "$OUT" | grep error | tr '\n' '|')"
}

start "$W/s" || exit 2
tenant demo >/dev/null
cs demo "$(P tenant sub '{"description": "below demo"}')"
cat >"$J/kind.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "bk", "fields": {"class": "declared", "fields": [
  {"name": "label", "type": {"base": "string"}, "default": "", "effect": "live"},
  {"name": "vols", "type": {"base": "list", "elem": {"base": "ref", "ref": "volume"}}, "default": [], "effect": "live"},
  {"name": "sources", "type": {"base": "list", "elem": {"base": "record", "fields": [
    {"name": "volume", "type": {"base": "ref", "ref": "volume"}},
    {"name": "spare", "type": {"base": "ref", "ref": "volume"}},
    {"name": "path", "type": {"base": "string"}}]}}, "default": [], "effect": "live"},
  {"name": "extra", "type": {"base": "list", "elem": {"base": "record", "fields": [
    {"name": "v", "type": {"base": "ref", "ref": "volume"}}]}}, "default": [], "effect": "live"}]}}]}
EOF
nx apply -f "$J/kind.json" --tenant demo
has committed || { say "kind bk refused: $OUT"; exit 2; }
V='{"class": "pinned", "size": "64Mi"}'
ch=()
for v in a1 a2 a3 a4 b1 b2 b3 c1 c2 c3 d1 d2 d3 d4 e1 e2 e3 f1 f2 g1 h1 h2 i1 i2 j1 k1 k2 l1; do ch+=("$(P volume $v "$V")"); done
cs demo "${ch[@]}"
[ -n "$IDX" ] || { say "volumes refused: $OUT"; exit 2; }
cs root/demo/sub "$(P volume f3 "$V")" "$(P volume f4 "$V")"
[ -n "$IDX" ] || { say "volumes in sub refused: $OUT"; exit 2; }

say "== S1: retiring the referrer"
cs demo "$(P bk o1 '{"vols": ["a3"], "sources": [{"volume": "a1", "spare": "a4"}], "extra": [{"v": "a2"}]}')"
refused S1 a1 "sources[0].volume"
refused S1 a4 "sources[0].spare"
cs demo "$(Dl bk o1)"
for v in a1 a2 a3 a4; do deletable "S1 after delete bk o1" $v; done

say "== S2: a put that empties the list"
cs demo "$(P bk o2 '{"vols": ["b3"], "sources": [{"volume": "b1"}, {"volume": "b2"}]}')"
cs demo "$(P bk o2 '{"vols": ["b3"], "sources": []}')"
deletable S2 b1
deletable S2 b2
refused S2 b3 "vols[0]"

say "== S3: a put that removes the middle record"
cs demo "$(P bk o3 '{"sources": [{"volume": "c1"}, {"volume": "c2"}, {"volume": "c3"}]}')"
cs demo "$(P bk o3 '{"sources": [{"volume": "c1"}, {"volume": "c3"}]}')"
deletable S3 c2
refused S3 c3 "sources[1].volume"
refused S3 c1 "sources[0].volume"
R=$(refs bk o3 --tenant demo | sed 's/ [0-9a-f-]*$//' | tr '\n' '|')
[ "$R" = "sources[0].volume -> c1|sources[1].volume -> c3|" ]
ok $? "S3: get lists exactly sources[0].volume -> c1 and sources[1].volume -> c3" "$R"

say "== S4: a put that clears one sub-field and keeps the record; a record whose first ref sub-field is absent"
cs demo "$(P bk o4 '{"sources": [{"volume": "d1", "spare": "d2", "path": "/p"}]}')"
cs demo "$(P bk o4 '{"sources": [{"volume": "d1", "path": "/p"}]}')"
deletable S4 d2
refused S4 d1 "sources[0].volume"
cs demo "$(P bk o4b '{"sources": [{"spare": "d3"}, {"volume": "d4"}]}')"
refused S4 d3 "sources[0].spare"
refused S4 d4 "sources[1].volume"
nx get bk o4b --tenant demo --field sources.volume.resolved
note "o4b sources.volume.resolved: $OUT (one target; the gap at 0 is not shown)"

say "== S5: a put that changes one field leaves the others' sets"
cs demo "$(P bk o5 '{"vols": ["e3"], "sources": [{"volume": "e1"}], "extra": [{"v": "e2"}]}')"
cs demo "$(P bk o5 '{"vols": ["e3"], "sources": [], "extra": [{"v": "e2"}]}')"
deletable S5 e1
refused S5 e2 "extra[0].v"
refused S5 e3 "vols[0]"

say "== C1: delete the target and the referrer together"
cs demo "$(P bk o8 '{"sources": [{"volume": "g1"}]}')"
cs demo "$(Dl volume g1)" "$(Dl bk o8)"
[ -n "$IDX" ]
ok $? "C1: one changeset deletes g1 and its referrer" "$OUT"

say "== C2: delete the target and rewrite the referrer without it"
cs demo "$(P bk o9 '{"sources": [{"volume": "h1", "spare": "h2"}]}')"
cs demo "$(Dl volume h1)" "$(P bk o9 '{"sources": [{"volume": "h2"}]}')"
[ -n "$IDX" ]
ok $? "C2: delete h1 and rewrite o9 to name h2 as its volume" "$OUT"
refused C2 h2 "sources[0].volume"

say "== C3: delete the target and rewrite the referrer still naming it"
cs demo "$(P bk o10 '{"sources": [{"volume": "i1"}, {"volume": "i2"}]}')"
I1OLD=$(idof volume i1 demo)
printf '{"changes": [%s, %s]}\n' "$(Dl volume i1)" "$(P bk o10 '{"sources": [{"volume": "i2"}, {"volume": "i1"}]}')" >"$J/c3.json"
nx plan -f "$J/c3.json" --tenant demo
note "plan: $(say "$OUT" | grep -E 'o10\.sources|error' | sed 's/^ *//' | tr '\n' '|')"
cs demo "$(Dl volume i1)" "$(P bk o10 '{"sources": [{"volume": "i2"}, {"volume": "i1"}]}')"
if [ -z "$IDX" ]; then
	held "C3: refused: $(say "$OUT" | grep error | head -2 | tr '\n' '|')"
else
	R=$(refs bk o10 --tenant demo | tr '\n' '|')
	note "applied at $IDX (a person's reference waits, decision 4); o10: $R"
	case "$R" in *"sources[1].volume -> i1 unresolved"*) case "$R" in *"$I1OLD"*) false ;; esac ;; *) false ;; esac
	ok $? "C3: o10's sources[1].volume is left waiting on the name i1, not pointing at the retired $I1OLD" "$R"
	cs demo "$(P volume i1 "$V")"
	I1NEW=$(idof volume i1 demo)
	R=$(refs bk o10 --tenant demo | tr '\n' '|')
	case "$R" in *"sources[1].volume -> i1 $I1NEW"*) true ;; *) false ;; esac
	ok $? "C3: a new volume i1 resolves it, in its own entry, to the new identity" "$R"
fi

say "== C4: two records naming one target"
cs demo "$(P bk o11 '{"sources": [{"volume": "j1"}, {"volume": "j1"}]}')"
refused C4 j1 "sources[0].volume sources[1].volume"
cs demo "$(P bk o11 '{"sources": [{"volume": "j1"}]}')"
refused C4 j1 "sources[0].volume"
cs demo "$(P bk o11 '{"sources": [{"path": "/none"}]}')"
deletable C4 j1

say "== C5: two sub-fields of one record naming one target"
cs demo "$(P bk o12 '{"sources": [{"volume": "k1", "spare": "k1"}]}')"
refused C5 k1 "sources[0].volume sources[0].spare"
cs demo "$(P bk o12 '{"sources": [{"volume": "k1"}]}')"
refused C5 k1 "sources[0].volume"
cs demo "$(Dl volume k1)" "$(P bk o12 '{"sources": [{"spare": "k2"}]}')"
[ -n "$IDX" ]
ok $? "C5: delete k1 and rewrite o12 to name k2 as its spare" "$OUT"

say "== C6: a record list beside a plain list of references, naming one target"
cs demo "$(P bk o13 '{"vols": ["l1"], "sources": [{"volume": "l1"}]}')"
cs demo "$(Dl volume l1)" "$(P bk o13 '{"vols": ["l1"], "sources": []}')"
[ -z "$IDX" ] && [ "$(errs)" = "vols[0]" ]
ok $? "C6: delete l1 with o13's records cleared but vols still naming it is refused through vols[0]" "$(say "$OUT" | grep error | tr '\n' '|')"
cs demo "$(Dl volume l1)" "$(P bk o13 '{"vols": [], "sources": []}')"
[ -n "$IDX" ]
ok $? "C6: delete l1 with both cleared applies" "$OUT"

say "== S6: a migration that drops the record field extra (objects in demo and in demo/sub)"
cs demo "$(P bk o6 '{"sources": [{"volume": "f2"}], "extra": [{"v": "f1"}]}')"
cs root/demo/sub "$(P bk o7 '{"sources": [{"volume": "f4"}], "extra": [{"v": "f3"}]}')"
refused "S6 before" f3 "extra[0].v" root/demo/sub
cat >"$J/kind-drop.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "bk", "fields": {"class": "declared", "fields": [
  {"name": "label", "type": {"base": "string"}, "default": "", "effect": "live"},
  {"name": "vols", "type": {"base": "list", "elem": {"base": "ref", "ref": "volume"}}, "default": [], "effect": "live"},
  {"name": "sources", "type": {"base": "list", "elem": {"base": "record", "fields": [
    {"name": "volume", "type": {"base": "ref", "ref": "volume"}},
    {"name": "spare", "type": {"base": "ref", "ref": "volume"}},
    {"name": "path", "type": {"base": "string"}}]}}, "default": [], "effect": "live"}],
  "migration": [{"step": "drop", "field": "extra"}]}}]}
EOF
nx apply -f "$J/kind-drop.json" --tenant demo
has committed
ok $? "S6: the drop of extra applies" "$OUT"
deletable S6 f1
deletable S6 f3 root/demo/sub
deletable "S6 (o5's extra, from S5)" e2
refused S6 f2 "sources[0].volume"
refused S6 f4 "sources[0].volume" root/demo/sub
refused S6 e3 "vols[0]"

say "== S7: a migration that renames sources to srcs"
sed -e 's/"name": "sources"/"name": "srcs"/' -e 's/"step": "drop", "field": "extra"/"step": "rename", "field": "sources", "to": "srcs"/' "$J/kind-drop.json" >"$J/kind-rename.json"
nx apply -f "$J/kind-rename.json" --tenant demo
has committed
ok $? "S7: the rename applies" "$OUT"
refused S7 f2 "srcs[0].volume"
refused S7 f4 "srcs[0].volume" root/demo/sub
R=$(refs bk o6 --tenant demo | tr '\n' '|')
case "$R" in "srcs[0].volume -> f2 "*) true ;; *) false ;; esac
ok $? "S7: get names the renamed field" "$R"
cs demo "$(P bk o6 '{"srcs": []}')"
deletable S7 f2

say "== S8: a migration that drops label and keeps srcs and vols (every object moved)"
cat >"$J/kind-keep.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "bk", "fields": {"class": "declared", "fields": [
  {"name": "vols", "type": {"base": "list", "elem": {"base": "ref", "ref": "volume"}}, "default": [], "effect": "live"},
  {"name": "srcs", "type": {"base": "list", "elem": {"base": "record", "fields": [
    {"name": "volume", "type": {"base": "ref", "ref": "volume"}},
    {"name": "spare", "type": {"base": "ref", "ref": "volume"}},
    {"name": "path", "type": {"base": "string"}}]}}, "default": [], "effect": "live"}],
  "migration": [{"step": "drop", "field": "label"}]}}]}
EOF
nx apply -f "$J/kind-keep.json" --tenant demo
has committed
ok $? "S8: the drop of label applies" "$(say "$OUT" | grep -E 'error|committed' | head -3)"
refused S8 f4 "srcs[0].volume" root/demo/sub
refused S8 e3 "vols[0]"
refused S8 c1 "srcs[0].volume"
refused S8 c3 "srcs[1].volume"
refused S8 d4 "srcs[1].volume"
refused S8 d3 "srcs[0].spare"

say "== END: the store"
stop
H() { say "$1" | tr 'A-F' 'a-f' | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12})$/\1-\2-\3-\4-\5/'; }
SRCS=$(q "SELECT DISTINCT hex(src) FROM store_refs;")
TGTS=$(q "SELECT DISTINCT hex(target) FROM store_refs WHERE target IS NOT NULL;")
DR=$(drift)
NREFS=$(q "SELECT count(*) FROM store_refs;")
start "$W/s" || exit 2
badsrc=""
for x in $SRCS; do
	nx get --id "$(H "$x")" --field state
	[ "$OUT" = live ] || badsrc="$badsrc $(H "$x"):$OUT"
done
badtgt=""
for x in $TGTS; do
	nx get --id "$(H "$x")" --field state
	[ "$OUT" = live ] || badtgt="$badtgt $(H "$x"):$OUT"
done
note "store_refs: $NREFS rows from $(say "$SRCS" | grep -c .) objects to $(say "$TGTS" | grep -c .) targets"
[ -z "$badsrc" ]
ok $? "END: every object store_refs holds a reference from is live" "$badsrc"
[ -z "$badtgt" ]
ok $? "END: every target store_refs points at is live" "$badtgt"
[ -z "$DR" ]
ok $? "END: the reference history agrees with store_refs" "$(say "$DR" | head -5 | tr '\n' '|')"
stop
summary
