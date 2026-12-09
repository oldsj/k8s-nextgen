#!/bin/bash
# Typed references, slice 1: a crash inside the apply of a changeset that writes references
# inside records (plans/typed-references.md, "What an independent verifier should attack",
# item 4). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice1-crash.sh
#   POINTS="apply-rows" ...   (default: apply-before apply-mid apply-rows apply-after)
#
# A base store holds kind ck (sources: a list of records {volume: ref volume, spare: ref
# volume}), volumes n1 to n3, object c0 naming n1, and object c2 whose reference to n5 waits.
# The changeset X, in one entry: deletes n1, rewrites c0 to name n2 and n3, inserts c1 naming
# n2 and the missing n4 (waiting), and inserts volume n5, which resolves c2's reference. For
# each crash point the server is killed inside X's apply; the store is then opened as left
# (--db-check quick) and rebuilt from the log. On both: X is wholly applied or wholly absent
# (rows and references together), the two agree, the reference history agrees with
# store_refs, and a retry with the same request id applies once.
# Case M does the same at apply-move and apply-rows for a migration that drops sources.
# Last, the store's conformance check runs once on a fresh store.
. "$(dirname "$0")/typed-refs-slice1-common.sh"
J=$W/j
mkdir -p "$J"
POINTS=${POINTS:-"apply-before apply-mid apply-rows apply-after"}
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
copy() { rm -rf "$2" "$2.secrets.key"; cp -R "$1" "$2"; cp "$1.secrets.key" "$2.secrets.key"; }
V='{"class": "pinned", "size": "64Mi"}'

# The base store.
B=$W/base
start "$B" || exit 2
tenant demo >/dev/null
cat >"$J/kind.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "ck", "fields": {"class": "declared", "fields": [
  {"name": "label", "type": {"base": "string"}, "default": "", "effect": "live"},
  {"name": "sources", "type": {"base": "list", "elem": {"base": "record", "fields": [
    {"name": "volume", "type": {"base": "ref", "ref": "volume"}},
    {"name": "spare", "type": {"base": "ref", "ref": "volume"}}]}}, "default": [], "effect": "live"}]}}]}
EOF
nx apply -f "$J/kind.json" --tenant demo
cs demo "$(P volume n1 "$V")" "$(P volume n2 "$V")" "$(P volume n3 "$V")"
cs demo "$(P ck c0 '{"sources": [{"volume": "n1"}]}')" "$(P ck c2 '{"sources": [{"volume": "n5"}]}')"
[ -n "$IDX" ] || { say "base refused: $OUT"; exit 2; }
stop
printf '{"changes": [%s, %s, %s, %s]}\n' "$(Dl volume n1)" "$(P ck c0 '{"sources": [{"volume": "n2", "spare": "n3"}]}')" \
	"$(P ck c1 '{"sources": [{"spare": "n2"}, {"volume": "n4"}]}')" "$(P volume n5 "$V")" >"$J/x.json"
cat >"$J/drop.json" <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "ck", "fields": {"class": "declared", "fields": [
  {"name": "label", "type": {"base": "string"}, "default": "", "effect": "live"}],
  "migration": [{"step": "drop", "field": "sources"}]}}]}
EOF

# state: one line per fact the case checks, as the API shows it.
state() {
	local o
	for o in c0 c1 c2; do
		nx get ck $o --tenant demo
		if [ "$CODE" != 0 ]; then
			say "$o: absent"
			continue
		fi
		say "$o: $(say "$OUT" | grep -E '^ +[0-9]+ sources' | sed -E 's/^ +[0-9]+ sources +//')"
		say "$OUT" | grep -- ' -> ' | sed -E "s/^ */$o refs: /"
	done
	for o in n1 n5; do
		nx get volume $o --tenant demo --field state
		say "$o: $([ "$CODE" = 0 ] && say "$OUT" || say absent)"
	done
}
# applied STATE-FILE: X wholly applied (yes), wholly absent (no), or neither (mixed: ...).
verdict() {
	local f=$1 n=0 y=0
	grep -q '^c0: \[{"volume":"n1"}\]$' "$f" && grep -q '^c0 refs: sources\[0\].volume -> n1 ' "$f" && n=$((n + 1))
	grep -q '^c0: \[{"spare":"n3","volume":"n2"}\]$' "$f" && grep -q '^c0 refs: sources\[0\].volume -> n2 ' "$f" &&
		grep -q '^c0 refs: sources\[0\].spare -> n3 ' "$f" && ! grep -q 'c0 refs: .* -> n1' "$f" && y=$((y + 1))
	grep -q '^c1: absent$' "$f" && n=$((n + 1))
	grep -q '^c1 refs: sources\[0\].spare -> n2 0' "$f" && grep -q '^c1 refs: sources\[1\].volume -> n4 unresolved' "$f" && y=$((y + 1))
	grep -q '^c2 refs: sources\[0\].volume -> n5 unresolved' "$f" && grep -q '^n5: absent$' "$f" && n=$((n + 1))
	grep -q '^c2 refs: sources\[0\].volume -> n5 0' "$f" && grep -q '^n5: live$' "$f" && y=$((y + 1))
	grep -q '^n1: live$' "$f" && n=$((n + 1))
	grep -q '^n1: absent$' "$f" && y=$((y + 1))
	if [ $y = 4 ]; then say yes; elif [ $n = 4 ]; then say no; else say "mixed: applied $y of 4 parts, absent $n of 4"; fi
}

run_point() { # CASE POINT CHANGESET-FILE STATEFN VERDICTFN RID
	local c=$1 pt=$2 x=$3 st=$4 vd=$5 rid=$6 C=$W/c-$1-$2
	say "== $c at $pt"
	copy "$B" "$C"
	start "$C" || { bad "$c $pt: start"; return; }
	nx test crash "$pt"
	note "armed: $OUT"
	nx apply -f "$x" --tenant demo --request-id "$rid"
	note "apply: exit $CODE: $(say "$OUT" | tail -1)"
	wait "$PID" 2>/dev/null
	PID=""
	if ! tail -1 "$C.err" | grep -q "^crash point $pt\$"; then
		bad "$c $pt: the server did not stop at the crash point: $(tail -2 "$C.err" | tr '\n' '|')"
		return
	fi
	copy "$C" "$C-rb"
	start "$C" --db-check quick || { bad "$c $pt: restart as left"; return; }
	$st >"$C.state"
	stop
	start "$C-rb" || { bad "$c $pt: restart rebuilt"; return; }
	$st >"$C-rb.state"
	stop
	local a b
	a=$($vd "$C.state")
	b=$($vd "$C-rb.state")
	note "as left: $a; rebuilt: $b"
	case "$a" in yes | no) true ;; *) false ;; esac
	ok $? "$c $pt: as left, the changeset is wholly applied or wholly absent, rows and references together ($a)" "$(tr '\n' '|' <"$C.state")"
	cmp -s "$C.state" "$C-rb.state"
	ok $? "$c $pt: as left and rebuilt from the log agree" "$(diff "$C.state" "$C-rb.state" | tr '\n' '|')"
	local d1 d2
	d1=$(D=$C drift)
	d2=$(D=$C-rb drift)
	[ -z "$d1$d2" ]
	ok $? "$c $pt: the reference history agrees with store_refs, as left and rebuilt" "$d1 $d2"
	start "$C" || { bad "$c $pt: restart for the retry"; return; }
	nx apply -f "$x" --tenant demo --request-id "$rid"
	note "retry: exit $CODE: $(say "$OUT" | grep -E 'committed|replayed|error' | head -2 | tr '\n' ' ')"
	$st >"$C.after"
	stop
	a=$($vd "$C.after")
	[ "$a" = yes ] && [ -z "$(D=$C drift)" ]
	ok $? "$c $pt: after a retry with the same request id the changeset is applied once, with no drift" "$a $(tr '\n' '|' <"$C.after")"
	rm -rf "$C-rb" "$C-rb.secrets.key"
}

n=0
for pt in $POINTS; do
	n=$((n + 1))
	run_point X "$pt" "$J/x.json" state verdict "01a25d00-0000-7000-8000-00000000a$(printf '%03d' $n)"
done

# Case M: the migration that drops sources.
mstate() {
	local o
	nx get kind ck --tenant demo
	say "kind: $(say "$OUT" | grep -cE '^ +[0-9]+ sources ') sources field"
	for o in c0 c2; do
		nx get ck $o --tenant demo
		say "$o refs: $(say "$OUT" | grep -c -- ' -> ')"
	done
	nx plan -f "$J/deln1.json" --tenant demo
	say "delete n1: $(say "$OUT" | grep -q 'error\[P0301\]' && say refused || say allowed)"
}
mverdict() {
	local f=$1
	if grep -q '^kind: 1 sources field$' "$f" && grep -q '^c0 refs: 1$' "$f" && grep -q '^c2 refs: 1$' "$f" && grep -q '^delete n1: refused$' "$f"; then
		say no
	elif grep -q '^kind: 0 sources field$' "$f" && grep -q '^c0 refs: 0$' "$f" && grep -q '^c2 refs: 0$' "$f" && grep -q '^delete n1: allowed$' "$f"; then
		say yes
	else say "mixed"; fi
}
printf '{"changes": [%s]}\n' "$(Dl volume n1)" >"$J/deln1.json"
for pt in apply-move apply-rows; do
	n=$((n + 1))
	run_point M "$pt" "$J/drop.json" mstate mverdict "01a25d00-0000-7000-8000-00000000b$(printf '%03d' $n)"
done

say "== the store's conformance check, on a fresh store"
OUT=$(NEXTGEN_READ_CHECK="$W/conf.nested" "$NEXTGEN" debug conformance --dir "$W/conf" 2>"$W/conf.err")
CODE=$?
note "$(say "$OUT" | tr '\n' ' ')"
[ "$CODE" = 0 ] && has "ok records"
ok $? "debug conformance passes, its records case among them" "exit $CODE: $OUT $(tail -3 "$W/conf.err")"
summary
