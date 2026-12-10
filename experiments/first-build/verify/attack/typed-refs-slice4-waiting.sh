#!/bin/bash
# Typed references, slice 4: a gateway's waiting node reference (plans/typed-references.md,
# decisions 4, 8 and 10). Each case prints HELD or DEFEATED, or a note where the plan names no
# rule.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice4-waiting.sh
#
# G1  gateway gq naming node q, which never enrols, and a route through it: what the plans say,
#     and whether anything serves it. A tenant's default on gq, and a route relying on it.
# G2  gateway e2 on node n2 (enrolled); repointed to n1; n2's token removed and node remove n2;
#     e2 repointed back to n2 (waits); a token for n2 again: e2 resolves to the new node n2.
# G3  get gateway e2 --at each of those indexes, and list gateway --at, match what get printed
#     then.
# G4  the fake node n2 after its re-enrolment is given gateway e2 (wiring by name).
. "$(dirname "$0")/typed-refs-slice4-common.sh"
prev() { case $1 in *.*) say "${1%.*}.$((${1##*.} - 1))" ;; *) say $(($1 - 1)) ;; esac; }
B=$W/g
start "$B" || exit 2
secretset dns root k
DOM='{"domain": "home.example.com", "dns": "rfc2136", "dns_server": "127.0.0.1:1", "dns_key_name": "k", "credential": "dns"}'
RT() { printf '{"host": "%s.home.example.com", "to": "page", "port": 8080, "who": "public"%s}' "$1" "${2:+, \"gateway\": \"$2\"}"; }
PAGE="{$IMG, \"ports\": [{\"port\": 8080}]}"

say "== G1: a gateway on a node that never enrols, and a route through it"
cs root "$(P domain home "$DOM")" "$(gw gq q 192.0.2.60)"
committed && held "G1 gateway gq naming node q (never enrolled) applies, waiting" || bad "G1: $(say "$OUT" | grep error | head -2)"
cs root "$(P tenant demo '{"description": "t", "gateway": "gq"}')"
committed || note "tenant demo on gq: $(say "$OUT" | grep error | head -1)"
f=$W/g1r.json
printf '{"changes": [%s, %s, %s]}\n' "$(P workload page "$PAGE")" "$(P route p1 "$(RT p1 gq)")" "$(P route p2 "$(RT p2)")" >"$f"
nx plan -f "$f" --tenant root/demo
note "plan of routes p1 (gateway gq) and p2 (demo's default gq): $(say "$OUT" | grep -iE 'error|gq|q |node|wait|serve' | head -6 | tr '\n' '|')"
if has 'error'; then note "G1b the routes are refused: $(say "$OUT" | grep error | head -2 | tr '\n' '|')"; else
	nx apply -f "$f" --tenant root/demo
	note "G1b routes through a gateway whose node never enrolled apply: $(say "$OUT" | grep -E 'committed|wait|not enrolled|node q' | head -3 | tr '\n' '|')"
fi
nx get route p1 --tenant root/demo
note "get route p1: $(say "$OUT" | grep -iE 'state|served|gateway|diagnos|outcome' | head -5 | tr '\n' '|')"
nx get gateway gq --tenant root
note "get gateway gq: $(say "$OUT" | grep -iE 'state|node|diagnos|outcome' | head -5 | tr '\n' '|')"

say "== G2: repoint away, node remove, repoint back, re-enrol"
TOKEN_n2=$(tokadd n2)
for k in $(seq 1 50); do nx get node n2 --tenant root --field id; [ "$CODE" = 0 ] && break; sleep 0.1; done
N2a=$OUT
cs root "$(gw e2 n2 192.0.2.62)"
committed || { say "setup e2 refused: $OUT"; exit 2; }
I_put=$IDX
nx get gateway e2 --tenant root; G_put=$(refs gateway e2 --tenant root)
cs root "$(gw e2 n1 192.0.2.62)"
I_away=$IDX
G_away=$(refs gateway e2 --tenant root)
tokrm n2
sleep 1.5
nx node remove n2
has "retired node object n2" && held "G2 node remove n2 after e2 moved to n1" || bad "G2 node remove n2: $OUT"
I_rm=$(nx get --id "$N2a" --field index; say "$OUT")
cs root "$(gw e2 n2 192.0.2.62)"
committed && held "G2b e2 repointed back to n2 (its object retiring) applies" || bad "G2b: $(say "$OUT" | grep error | head -2)"
I_back=$IDX
G_back=$(refs gateway e2 --tenant root)
say "$G_back" | grep -q 'node\[0\] -> n2 unresolved' && held "G2c e2 waits on n2: $G_back" || bad "G2c e2 after repointing back: $G_back"
TOKEN_n2=$(tokadd n2)
for k in $(seq 1 50); do nx get node n2 --tenant root --field id; [ "$CODE" = 0 ] && break; sleep 0.1; done
N2b=$OUT
I_re=$(nx get node n2 --tenant root --field index; say "$OUT")
G_re=$(refs gateway e2 --tenant root)
[ "$N2b" != "$N2a" ] && say "$G_re" | grep -q "node\[0\] -> n2 $N2b" && held "G2d e2 resolves to the new node n2 $N2b in enrolment's entry $I_re" || bad "G2d e2: $G_re (new $N2b, old $N2a)"

say "== G3: get --at and list --at across it"
chk() {
	local at=$1 want=$2 what=$3 got
	got=$(refs gateway e2 --tenant root --at "$at")
	[ "$got" = "$want" ] && held "G3 --at $at ($what): $got" || bad "G3 --at $at ($what): got '$got', want '$want'"
}
chk "$I_put" "$G_put" "put on n2"
chk "$I_away" "$G_away" "moved to n1"
chk "$(prev "$I_back")" "$G_away" "before moving back"
chk "$I_back" "$G_back" "back on n2, waiting"
chk "$(prev "$I_re")" "$G_back" "the index before n2's re-enrolment"
chk "$I_re" "$G_re" "n2 re-enrolled"
nx list gateway --tenant root --at "$I_back"
note "list gateway --at $I_back: $(say "$OUT" | grep e2 | head -2 | tr '\n' '|')"
nx get node n2 --tenant root --at "$I_put" --field id
[ "$OUT" = "$N2a" ] && held "G3b get node n2 --at $I_put is the first object" || bad "G3b get node n2 --at $I_put: $OUT"
nx get node n2 --tenant root --at "$I_back"
[ "$CODE" != 0 ] && held "G3c get node n2 --at $I_back finds no live node n2" || note "G3c get node n2 --at $I_back: $(say "$OUT" | head -3 | tr '\n' '|')"

say "== G4: the re-enrolled node n2 is given gateway e2"
mkdir -p "$W/f-n2"
"$NEXTGEN" fake run --server "http://$(cat "$D/nextgen.addr")" --node n2 --token "$TOKEN_n2" --dir "$W/f-n2" --script "none=ok" >>"$W/f-n2/log" 2>&1 &
FPIDS="$FPIDS $!"
waitlog "$W/f-n2/log" '^gateway e2 built-in at 192\.0\.2\.62' 20 && held "G4 the fake node n2 is given gateway e2" || bad "G4 the fake node n2 was not given e2: $(tail -4 "$W/f-n2/log" | tr '\n' '|')"
for p in $FPIDS; do kill -TERM "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
FPIDS=""
stop
summary
