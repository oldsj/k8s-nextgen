#!/bin/bash
# No longer applies, since slice 1 of the controller model (plans/controllers.md): case R3b
# expects a node object to read retiring, and now prints DEFEATED by design. A node object
# that nothing holds is retired in the entry that removes it, so it reads retired.
# verify/attack/controllers-slice1-nodes.sh covers nodes.
#
# Typed references, slice 4: node remove (plans/typed-references.md, decision 11; "What an
# independent verifier should attack", item 8). Each case prints HELD or DEFEATED.
#
#   NEXTGEN=/path/to/nextgen W=/empty/dir bash verify/attack/typed-refs-slice4-remove.sh
#   NEXTGEN_WIDE=/path/to/nextgen-wide ...   (optional: a build of this tree with a sleep of
#                                             NEXTGEN_TR4_WIDEN_MS between node remove's check
#                                             and its enrolment, for cases R5 and R6)
#
# R1  A0105 while gateway edge names n1: nothing changes (last index, node object, actor,
#     grant, session record).
# R2  node remove of a node that never enrolled, twice.
# R3  node remove succeeds; node remove again of the node whose object is now retiring.
# R4  the race, unwidened: node remove and a gateway put naming the node sent together, 30
#     times. No gateway may end resolved to a retiring node object.
# R5  the race, widened: a gateway put inside the window. The late A0105, the state it leaves,
#     a restart, and the repair (change the gateway, node remove again).
# R6  the race, widened: a token for the node added again inside the window.
. "$(dirname "$0")/typed-refs-slice4-common.sh"
B=$W/r
start "$B" || exit 2
# srec NODE: the node's session record as `node` prints it, without the expiry countdown.
srec() { nx node "$1"; say "$OUT" | grep -E '^  (incarnation|session|removed)' | sed 's/; expires in .*//'; }

say "== R1: A0105 while a gateway names the node"
cs root "$(gw edge n1 192.0.2.10)"
committed || { say "setup refused: $OUT"; exit 2; }
A1=$(actorof n1)
N1=$(idof node n1 root)
nodeok n1 "$TOKEN_n1" "$W/f-n1" || { say "setup: n1's session: $(lastlog n1 "$W/f-n1")"; exit 2; }
sleep 1
tokrm n1
# At once, before the file watch has enrolled the removal.
nx node remove n1
R=$OUT
nx get --id "$A1" --field state
AS0=$OUT
has_r() { case $R in *"$1"*) return 0 ;; esac; return 1; }
has_r 'error[A0105] node n1 is named by gateway edge; change it first' && held "R1 node remove n1 refused: $R" || bad "R1 node remove n1: $R"
note "n1's actor at the refusal: $AS0"
sleep 2.5
S0=$(srec n1)
L=$(last)
nx get grant "node-$A1" --tenant root --field state
G0="$CODE $OUT"
nx get --id "$A1" --field state
note "n1's actor 2.5 s later (the file watch has run): $OUT; its grant: $G0"
nx node remove n1
has 'error[A0105]' && held "R1b refused again: $(say "$OUT" | head -1)" || bad "R1b: $OUT"
[ "$(last)" = "$L" ] && held "R1c the last index did not move ($L)" || bad "R1c the last index moved $L -> $(last)"
[ "$(srec n1)" = "$S0" ] && held "R1d the session record is unchanged" || bad "R1d the session record changed: $S0 -> $(srec n1)"
nx get node n1 --tenant root --field id
[ "$OUT" = "$N1" ] && held "R1e node n1 live, same identity" || bad "R1e node n1: $OUT"
nx get grant "node-$A1" --tenant root --field state
[ "$CODE $OUT" = "$G0" ] && held "R1f the grant is as it was ($G0)" || bad "R1f the grant: $CODE $OUT, was $G0"

say "== R2: a node that never enrolled, twice"
L=$(last)
nx node remove ghost
note "first: exit $CODE: $OUT"
c1=$CODE
nx node remove ghost
note "second: exit $CODE: $OUT"
[ "$c1" != 0 ] && [ "$CODE" != 0 ] && [ "$(last)" = "$L" ] && held "R2 node remove ghost refused twice, nothing written" || bad "R2 exits $c1 and $CODE; last $L -> $(last)"
cs root "$(gw gw-ghost ghost 192.0.2.30)"
nx node remove ghost
has 'A0105' && bad "R2b a waiting gateway makes node remove of a node with no object say A0105: $OUT" || held "R2b with a gateway waiting on ghost, node remove ghost: $(say "$OUT" | head -1)"
cs root "$(Dl gateway gw-ghost)"

say "== R3: remove, then remove the retiring node again"
cs root "$(gw edge n9 192.0.2.10)"
committed || { say "setup refused: $OUT"; exit 2; }
nx node remove n1
has "retired node object n1" && held "R3 node remove n1 succeeds: $(say "$OUT" | tr '\n' '|')" || bad "R3 node remove n1: $OUT"
nx get --id "$N1" --field state
[ "$OUT" = retiring ] && held "R3b the node object is retiring" || bad "R3b the node object is $OUT"
L=$(last)
nx node remove n1
note "again: exit $CODE: $OUT"
[ "$CODE" != 0 ] && [ "$(last)" = "$L" ] && held "R3c node remove of a retiring node is refused and writes nothing" || bad "R3c exit $CODE; last $L -> $(last): $OUT"
stop
if start "$B"; then held "R3d restart after the remove"; else bad "R3d no restart"; fi

say "== R4: the race, unwidened, 30 rounds"
retiring_ref=0; early=0; late=0; ok=0; other=0
for i in $(seq 1 30); do
	n=rc$i
	t=$(tokadd "$n")
	for k in $(seq 1 50); do nx get node "$n" --tenant root --field id; [ "$CODE" = 0 ] && break; sleep 0.1; done
	NID=$OUT
	tokrm "$n"
	sleep 1.2 # the file watch retires the actor
	f=$W/cs.r4.$i.json
	printf '{"changes": [%s]}\n' "$(gw "g$i" "$n" 192.0.2.40)" >"$f"
	( OUT2=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" node remove "$n" --dir "$D" 2>&1); printf '%s\n' "$OUT2" >"$W/r4.$i.rm" ) &
	p1=$!
	( OUT3=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" apply -f "$f" --tenant root --dir "$D" 2>&1); printf '%s\n' "$OUT3" >"$W/r4.$i.gw" ) &
	p2=$!
	wait $p1 $p2
	nx get gateway "g$i" --tenant root --field node.resolved
	tgt=$OUT
	if [ "$tgt" = "$NID" ]; then
		nx get --id "$NID" --field state
		[ "$OUT" = live ] || { retiring_ref=$((retiring_ref + 1)); note "round $i: g$i resolves to node object $NID, which is $OUT"; }
	fi
	if grep -q 'made since node remove looked' "$W/r4.$i.rm"; then late=$((late + 1)); elif grep -q 'A0105' "$W/r4.$i.rm"; then early=$((early + 1)); elif grep -q 'retired node object' "$W/r4.$i.rm"; then ok=$((ok + 1)); else other=$((other + 1)); note "round $i: $(cat "$W/r4.$i.rm" | head -2 | tr '\n' '|')"; fi
done
note "30 rounds: early A0105 $early, late A0105 $late, removed $ok, other $other"
[ $retiring_ref = 0 ] && held "R4 no gateway resolves to a retiring node object after 30 races" || bad "R4 $retiring_ref gateways resolve to a retiring node object"
stop

if [ -n "${NEXTGEN_WIDE:-}" ]; then
	say "== R5: the race, widened to 1.5 s"
	REAL=$NEXTGEN
	NEXTGEN=$NEXTGEN_WIDE
	export NEXTGEN_TR4_WIDEN_MS=1500
	start "$B" || exit 2
	t=$(tokadd w5)
	for k in $(seq 1 50); do nx get node w5 --tenant root --field id; [ "$CODE" = 0 ] && break; sleep 0.1; done
	NW=$OUT
	AW=$(actorof w5)
	nodeok w5 "$t" "$W/f-w5" || note "w5's session: $(lastlog w5 "$W/f-w5")"
	sleep 1
	S0=$(srec w5)
	tokrm w5
	sleep 1.5
	( NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" node remove w5 --dir "$D" >"$W/r5.rm" 2>&1 ) &
	p1=$!
	sleep 0.5
	cs root "$(gw gw5 w5 192.0.2.50)"
	note "gateway gw5 naming w5, inside the window: $(say "$OUT" | grep -E 'committed|error' | head -1)"
	wait $p1
	note "node remove w5: $(cat "$W/r5.rm" | tr '\n' '|')"
	grep -q 'error\[A0105\] node w5 is named by an object made since node remove looked' "$W/r5.rm" && held "R5 the late refusal is A0105 with the P0301 line" || bad "R5 node remove w5: $(cat "$W/r5.rm" | tr '\n' '|')"
	nx get --id "$NW" --field state
	[ "$OUT" = live ] && held "R5b node object w5 is live" || bad "R5b node object w5 is $OUT"
	nx get gateway gw5 --tenant root --field node.resolved
	[ "$OUT" = "$NW" ] && held "R5c gateway gw5 resolves to the live node object" || bad "R5c gw5 resolves to '$OUT'"
	nx get --id "$AW" --field state
	note "w5's actor: $OUT"
	[ "$(srec w5)" = "$S0" ] && held "R5d the session record is unchanged" || bad "R5d the session record changed: $S0 -> $(srec w5)"
	stop
	unset NEXTGEN_TR4_WIDEN_MS
	start "$B" && held "R5e a restart after the late refusal starts" || bad "R5e no restart: $(tail -3 "$B.err")"
	nx node remove w5
	has 'error[A0105] node w5 is named by gateway gw5' && held "R5f node remove w5 again: refused early, naming gw5" || bad "R5f: $OUT"
	cs root "$(Dl gateway gw5)"
	nx node remove w5
	has "retired node object w5" && has "removed w5" && held "R5g after gw5 goes, node remove w5 succeeds (repair)" || bad "R5g: $OUT"
	nx node w5
	note "w5's session record after: $(say "$OUT" | grep -E 'removed|session' | tr '\n' '|')"
	stop

	say "== R6: a token for the node added again inside the window"
	export NEXTGEN_TR4_WIDEN_MS=1500
	start "$B" || exit 2
	t=$(tokadd w6)
	for k in $(seq 1 50); do nx get node w6 --tenant root --field id; [ "$CODE" = 0 ] && break; sleep 0.1; done
	tokrm w6
	sleep 1.5
	( NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" node remove w6 --dir "$D" >"$W/r6.rm" 2>&1 ) &
	p1=$!
	sleep 0.5
	t6=$(tokadd w6)
	wait $p1
	note "node remove w6: $(cat "$W/r6.rm" | tr '\n' '|')"
	nx get node w6 --tenant root --field state
	NS=$OUT
	grep -q '"name":"w6"' "$TOK" && TL=yes || TL=no
	nx get --id "$(actorof w6)" --field state
	note "after: token line for w6: $TL; its actor $OUT; node w6 by name: $NS"
	nodeok w6 "$t6" "$W/f-w6" && SESS=welcomed || SESS="$(lastlog w6 "$W/f-w6")"
	note "w6's new token's session: $SESS"
	if [ "$TL" = yes ] && [ "$NS" != live ]; then
		bad "R6 node remove w6 retired the node object while a token for w6 was added inside its window; w6 has a token and a live actor but no live node object until the next enrolment; its session: $SESS"
		stop; start "$B"
		nx get node w6 --tenant root --field state
		note "after a restart node w6 is: $OUT"
	else
		held "R6 a token added inside the window leaves node w6 $NS"
	fi
	stop
	NEXTGEN=$REAL
	unset NEXTGEN_TR4_WIDEN_MS
fi
summary
