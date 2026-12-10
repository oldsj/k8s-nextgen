#!/bin/bash
# No longer apply, since slice 1 of the controller model (plans/controllers.md): cases E2c
# and E8g expect a node object or an actor to read retiring, and now print DEFEATED by
# design. One that nothing holds is retired in the entry that removes it, so it reads
# retired. verify/attack/controllers-slice1-nodes.sh covers nodes.
#
# Typed references, slice 4: enrolment against every state of a node object
# (plans/typed-references.md, decision 11; "What an independent verifier should attack", item 7).
# The claim: enrolment never fails, and never leaves the server unable to start or a node
# unable to hold its session, because of a node object or a reference to one. After each case
# the server starts, get/list node are right, the node's session works on the fake node, and a
# second restart writes nothing. Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice4-enrol.sh
#
# E1  control: n1 enrolled, a restart writes nothing.
# E2  n1's token removed while gateway edge names n1: restarts, node n1 live, actor retiring.
# E3  a token for n1 added again (no node remove): node n1 keeps its identity, actor updated.
# E4  node remove n1 (edge repointed), a gateway put naming n1 while its object retires, then a
#     token for n1 again: a new node object; the waiting gateway resolves to it, not the old.
# E5  two token lines with one node name and two actor identities (a hand-edited file).
# E6  node names that are not object names (n.x, n_y, nz-): no node object, the session works,
#     a gateway naming one is refused; a 63-character name gets an object.
# E7  a node named as another kind's object in the root (gateway edge, tenant demo, kind
#     workload): its own object; the waiting gateway wk naming edge resolves.
# E8  n1's line changed to a new key (same actor), then to a new actor identity.
# E9  300 node token lines: start time, list node, a second restart writes nothing.
. "$(dirname "$0")/typed-refs-slice4-common.sh"
B=$W/e
start "$B" || exit 2

say "== E1: control"
nx get node n1 --tenant root --field actor
A1=$(actorof n1)
[ "$OUT" = "$A1" ] && held "E1 node n1's actor is n1's line's identity" || bad "E1 node n1's actor is '$OUT', want $A1"
N1=$(idof node n1 root)
idle && held "E1b a restart with nothing changed writes nothing" || bad "E1b a restart with nothing changed wrote entries"
nodeok n1 "$TOKEN_n1" "$W/f-n1" && held "E1c n1's session works" || bad "E1c n1's session: $(lastlog n1 "$W/f-n1")"

say "== E2: n1's token removed while gateway edge names n1"
cs root "$(gw edge n1 192.0.2.10)"
committed || { say "setup: gateway edge refused: $OUT"; exit 2; }
tokrm n1
if restart; then
	held "E2 the server starts with edge naming n1 and n1's token gone"
	nx get node n1 --tenant root --field state
	[ "$OUT" = live ] && held "E2b node n1 is live" || bad "E2b node n1 is '$OUT'"
	nx get --id "$A1" --field state
	[ "$OUT" = retiring ] && held "E2c n1's actor is retiring" || bad "E2c n1's actor is '$OUT'"
	nx get gateway edge --tenant root
	has "node[0] -> n1 $N1" && held "E2d edge still resolves to node n1 $N1" || bad "E2d get gateway edge: $(say "$OUT" | grep 'node\[0\]')"
	idle && held "E2e a second restart writes nothing" || bad "E2e a second restart wrote entries"
	nodeok n1 "$TOKEN_n1" "$W/f-n1" && bad "E2f the removed token still opens a session" || held "E2f the removed token is refused: $(lastlog n1 "$W/f-n1")"
else
	bad "E2 the server does not start with edge naming n1 and n1's token gone: $(tail -3 "$B.err" | tr '\n' '|')"
	exit 1
fi

say "== E3: a token for n1 added again, with no node remove"
TOKEN_n1=$(tokadd n1)
A1b=$(actorof n1)
note "new actor $A1b (old $A1)"
sleep 2.5 # the running server's file watch enrols it
nx get node n1 --tenant root --field id
[ "$OUT" = "$N1" ] && held "E3 node n1 keeps its identity $N1 (on-demand enrolment)" || bad "E3 node n1 is '$OUT', was $N1"
nx get node n1 --tenant root --field actor
[ "$OUT" = "$A1b" ] && held "E3b node n1's actor is the new token's actor" || bad "E3b node n1's actor '$OUT', want $A1b"
nx list node --tenant root
c=$(say "$OUT" | grep -c ' n1 \|^n1 ')
[ "$c" = 1 ] && held "E3c list node shows n1 once" || bad "E3c list node shows n1 $c times: $OUT"
idle && held "E3d a restart writes nothing" || bad "E3d a restart wrote entries"
nodeok n1 "$TOKEN_n1" "$W/f-n1" && held "E3e the new token's session works" || bad "E3e session: $(lastlog n1 "$W/f-n1")"

say "== E4: node remove, a gateway waiting on the retiring name, a token again"
cs root "$(gw edge n9 192.0.2.10)"
committed || { say "setup: repoint edge refused: $OUT"; exit 2; }
tokrm n1
nx node remove n1
has "retired node object n1" && held "E4 node remove n1 retires the node object" || bad "E4 node remove n1: $OUT"
nx get --id "$N1" --field state
note "the old node object is $OUT"
cs root "$(gw edgew n1 192.0.2.11)"
committed && held "E4b gateway edgew naming n1 (object retiring) applies" || bad "E4b gateway edgew refused: $(say "$OUT" | grep error | head -2)"
nx get gateway edgew --tenant root
has "node[0] -> n1 unresolved" && held "E4c edgew's reference is unresolved, not to the retiring object" || bad "E4c edgew: $(say "$OUT" | grep 'node\[0\]')"
TOKEN_n1=$(tokadd n1)
sleep 2.5
nx get node n1 --tenant root --field id
N1c=$OUT
[ -n "$N1c" ] && [ "$N1c" != "$N1" ] && held "E4d a new node object n1 $N1c beside the retiring $N1" || bad "E4d node n1 is '$N1c' (old $N1)"
nx get gateway edgew --tenant root
has "node[0] -> n1 $N1c" && held "E4e the waiting gateway resolves to the new object" || bad "E4e edgew: $(say "$OUT" | grep 'node\[0\]')"
idle && held "E4f a restart writes nothing" || bad "E4f a restart wrote entries"
nodeok n1 "$TOKEN_n1" "$W/f-n1b" && held "E4g n1's new session works" || bad "E4g session: $(lastlog n1 "$W/f-n1b")"

say "== E5: two lines with one node name, two actor identities"
TOKEN_n5=$(tokadd n5)
line=$(grep '"name":"n5"' "$TOK" | tail -1)
TOKEN_n5b=$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')
H=$(printf '%s' "$TOKEN_n5b" | shasum -a 256 | cut -d' ' -f1)
# An actor identity is a UUID v7 in this build; use one the binary makes, from a scratch file.
NEWID=$("$NEXTGEN" token add --file "$W/scratch-tokens" --node n5 >/dev/null; grep -o '"id":"[^"]*"' "$W/scratch-tokens" | tail -1 | cut -d'"' -f4)
say "$line" | sed -e "s/\"sha256\":\"[0-9a-f]*\"/\"sha256\":\"$H\"/" -e "s/\"id\":\"[^\"]*\"/\"id\":\"$NEWID\"/" >>"$TOK"
note "token file lines for n5: $(grep -c '"name":"n5"' "$TOK")"
if restart; then
	held "E5 the server starts with two lines for n5"
	nx get node n5 --tenant root --field actor
	note "node n5's actor: $OUT (lines: $(actorof n5) and the first)"
	stop; a=$(nentries); start "$D" || bad "E5b second start"
	nx get node n5 --tenant root --field actor
	x1=$OUT
	stop; b=$(nentries); start "$D" || bad "E5c third start"
	nx get node n5 --tenant root --field actor
	x2=$OUT
	stop; c=$(nentries); LE=$(lastentry); start "$D"
	if [ "$a" = "$b" ] && [ "$b" = "$c" ]; then held "E5b restarts write nothing (node n5's actor $x1)"; else
		bad "E5b each restart writes a store entry: entries $a, $b, $c; node n5's actor $x1 then $x2; the last entry: $LE"
	fi
	nodeok n5 "$TOKEN_n5" "$W/f-n5" && held "E5c the first line's session works" || note "E5c first line's session: $(lastlog n5 "$W/f-n5")"
	nodeok n5 "$TOKEN_n5b" "$W/f-n5" && note "E5d the second line's session works (same agent)" || note "E5d second line's session (same agent dir): $(lastlog n5 "$W/f-n5")"
else
	bad "E5 the server does not start with two lines for n5: $(tail -3 "$B.err" | tr '\n' '|')"
fi
# Leave one line for n5.
grep -v "\"id\":\"$NEWID\"" "$TOK" >"$TOK.x"; cat "$TOK.x" >"$TOK"; rm -f "$TOK.x"
restart || exit 2

say "== E6: node names that are not object names"
for n in n.x n_y nz-; do
	t=$(tokadd "$n") || { note "token add --node $n refused"; continue; }
	eval "TK_$(say "$n" | tr '.-' '__')=\$t"
done
if restart; then
	held "E6 the server starts with node lines n.x, n_y and nz-"
	grep -c 'gets no node object' "$B.out" | { read c; note "enrolment logged 'gets no node object' $c times"; }
	nx list node --tenant root
	say "$OUT" | grep -Eq 'n\.x|n_y|nz-' && bad "E6b list node shows an invalid name: $OUT" || held "E6b no node object for an invalid name"
	nodeok n.x "$TK_n_x" "$W/f-nx" && held "E6c n.x's session works" || bad "E6c n.x's session: $(lastlog n.x "$W/f-nx")"
	nodeok nz- "$TK_nz_" "$W/f-nz" && held "E6d nz-'s session works" || bad "E6d nz-'s session: $(lastlog nz- "$W/f-nz")"
	cs root "$(gw gx n.x 192.0.2.20)"
	committed && bad "E6e a gateway naming n.x applied" || held "E6e a gateway naming n.x is refused: $(say "$OUT" | grep error | head -1)"
	idle && held "E6f a restart writes nothing" || bad "E6f a restart wrote entries"
else
	bad "E6 the server does not start: $(tail -3 "$B.err" | tr '\n' '|')"
fi
L63=n$(printf 'a%.0s' $(seq 1 62))
T63=$(tokadd "$L63")
L64=n$(printf 'a%.0s' $(seq 1 63))
"$NEXTGEN" token add --file "$TOK" --node "$L64" >/dev/null 2>&1 && note "token add accepted a 64-character node name" || note "token add refuses a 64-character node name"
sleep 2.5
nx get node "$L63" --tenant root --field actor
[ "$OUT" = "$(actorof "$L63")" ] && held "E6g a 63-character node name gets a node object" || bad "E6g 63-character node: $OUT"

say "== E7: a node named as another kind's object in the root"
tenant demo >/dev/null
cs root "$(gw wk edge 192.0.2.14)"
committed || note "gateway wk naming edge: $(say "$OUT" | grep error | head -1)"
for n in edge demo workload root; do
	t=$(tokadd "$n")
	eval "TK_$n=\$t"
done
if restart; then
	held "E7 the server starts with nodes edge, demo, workload and root"
	for n in edge demo workload root; do
		nx get node "$n" --tenant root --field actor
		[ "$OUT" = "$(actorof "$n")" ] && held "E7 node $n has its own object" || bad "E7 node $n: $OUT"
	done
	nx get gateway edge --tenant root --field node
	[ "$OUT" = n9 ] && held "E7b gateway edge unchanged" || bad "E7b gateway edge's node: $OUT"
	nx get node edge --tenant root --field id
	NE=$OUT
	nx get gateway wk --tenant root
	has "node[0] -> edge $NE" && held "E7c gateway wk, waiting on edge, resolved to node edge" || bad "E7c wk: $(say "$OUT" | grep 'node\[0\]')"
	nodeok edge "$TK_edge" "$W/f-edge" && held "E7d node edge's session works" || bad "E7d: $(lastlog edge "$W/f-edge")"
	idle && held "E7e a restart writes nothing" || bad "E7e a restart wrote entries"
else
	bad "E7 the server does not start: $(tail -3 "$B.err" | tr '\n' '|')"
fi

say "== E8: n1's line changed to a new key, then to a new actor identity"
A=$(actorof n1)
TOKEN_n1k=$(head -c 32 /dev/urandom | base64 | tr '+/' '-_' | tr -d '=')
H=$(printf '%s' "$TOKEN_n1k" | shasum -a 256 | cut -d' ' -f1)
sed -e "/\"name\":\"n1\"/s/\"sha256\":\"[0-9a-f]*\"/\"sha256\":\"$H\"/" "$TOK" >"$TOK.x"; cat "$TOK.x" >"$TOK"; rm -f "$TOK.x"
stop; l0=$(nentries)
if start "$D"; then
	stop; l1=$(nentries); LE=$(lastentry); start "$D"
	[ "$l1" = "$l0" ] && held "E8 a new key for the same actor writes nothing" || bad "E8 a new key wrote $((l1 - l0)) entries: $LE"
	nodeok n1 "$TOKEN_n1k" "$W/f-n1b" && held "E8b n1's session works with the new key" || bad "E8b: $(lastlog n1 "$W/f-n1b")"
	nodeok n1 "$TOKEN_n1" "$W/f-n1b" && bad "E8c the old key still opens a session" || held "E8c the old key is refused"
else
	bad "E8 the server does not start after a key change: $(tail -3 "$B.err" | tr '\n' '|')"
fi
NEWID=$("$NEXTGEN" token add --file "$W/scratch-tokens" --node n1 >/dev/null; grep -o '"id":"[^"]*"' "$W/scratch-tokens" | tail -1 | cut -d'"' -f4)
sed -e "/\"name\":\"n1\"/s/\"id\":\"[^\"]*\"/\"id\":\"$NEWID\"/" "$TOK" >"$TOK.x"; cat "$TOK.x" >"$TOK"; rm -f "$TOK.x"
if restart; then
	held "E8d the server starts with n1's line on a new actor identity"
	nx get node n1 --tenant root --field id
	[ "$OUT" = "$N1c" ] && held "E8e node n1 keeps its identity" || bad "E8e node n1 is $OUT, was $N1c"
	nx get node n1 --tenant root --field actor
	[ "$OUT" = "$NEWID" ] && held "E8f node n1's actor is the new identity" || bad "E8f node n1's actor $OUT, want $NEWID"
	nx get --id "$A" --field state
	[ "$OUT" = retiring ] && held "E8g the old actor is retiring" || bad "E8g the old actor is $OUT"
	nodeok n1 "$TOKEN_n1k" "$W/f-n1b" && held "E8h n1's session works on the new actor" || bad "E8h: $(lastlog n1 "$W/f-n1b")"
	idle && held "E8i a restart writes nothing" || bad "E8i a restart wrote entries"
else
	bad "E8d the server does not start after an actor change: $(tail -3 "$B.err" | tr '\n' '|')"
fi
stop

say "== E9: 300 node token lines"
B9=$W/e9
cp "$TOK" "$W/tok.e9.save"
for i in $(seq 1 300); do "$NEXTGEN" token add --file "$TOK" --node "m$i" >/dev/null; done
t0=$(python3 -I -c 'import time; print(time.time())')
start "$B9" || { bad "E9 the server does not start with 300 node lines: $(tail -3 "$B9.err" | tr '\n' '|')"; }
t1=$(python3 -I -c 'import time; print(time.time())')
note "first start with 300 node lines: $(python3 -I -c "print(round($t1-$t0,2))") s, last index $(last)"
nx list node --tenant root
c=$(say "$OUT" | grep -Ec '^ *m[0-9]+ ')
[ "$c" -ge 300 ] && held "E9 list node shows the 300 nodes ($c lines)" || bad "E9 list node shows $c of 300: $(say "$OUT" | tail -3 | tr '\n' '|')"
stop
t0=$(python3 -I -c 'import time; print(time.time())')
start "$B9" || bad "E9 second start failed"
t1=$(python3 -I -c 'import time; print(time.time())')
note "second start: $(python3 -I -c "print(round($t1-$t0,2))") s"
idle && held "E9b a restart with 300 nodes writes nothing" || bad "E9b a restart wrote entries"
"$NEXTGEN" token add --file "$TOK" --node m301 >/dev/null
t0=$(python3 -I -c 'import time; print(time.time())')
for i in $(seq 1 100); do nx get node m301 --tenant root --field id; [ "$CODE" = 0 ] && break; sleep 0.1; done
t1=$(python3 -I -c 'import time; print(time.time())')
[ "$CODE" = 0 ] && held "E9c a 301st node line enrols on demand in $(python3 -I -c "print(round($t1-$t0,2))") s" || bad "E9c m301 not enrolled: $OUT"
stop
cp "$W/tok.e9.save" "$TOK"
summary
