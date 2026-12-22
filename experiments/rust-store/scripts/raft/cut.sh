#!/usr/bin/env bash
# cut.sh: three members under load. The leader is cut from the other two with an nftables drop
# in its namespace for CUT seconds, then healed; then a follower is cut and healed. While the
# leader is cut, a probe writes to it directly every 0.5 s and its own status is read every
# 0.1 s. At the end every acknowledged write (the client's and the probe's) is checked against
# each member, and the digests compared. With MEMBER_FLAGS="--break ack-local" this is the break.
source "$(dirname "$0")/lib.sh"
D=${D:-$HOME/rust-raft-spike/data/cut}; C=${C:-32}; CUT=${CUT:-8}
rm -rf "$D"; mkdir -p "$D"
exec > >(tee "$D/out.txt") 2>&1
net_up 1 2 3
for i in 1 2 3; do heal "$i"; start "$i" --init 1,2,3 >/dev/null; done
wait_leader 1 2 3 >/dev/null
"$LG" --addrs "$ADDRS" --c "$C" --dur "$(( CUT * 2 + 20 ))s" --prefix c --out "$D/acks.txt" --timeout 3s >"$D/load.txt" &
LGP=$!
sleep 3
l=$(leader 1 2 3); others=$(echo 1 2 3 | tr ' ' '\n' | grep -v "^$l$" | tr '\n' ' ')
echo "cutting leader $l from $others"
t0=$(date +%s%N); ms() { echo $(( ($(date +%s%N) - t0) / 1000000 )); }
cut_off "$l"
: >"$D/probes.txt"
touch "$D/probing"
( n=0; while [ -f "$D/probing" ]; do
    r=$(curl -s -m 3 -o "$D/probe.body" -w '%{http_code} %{time_total}' -d "put probe-$n v" "http://$(ip_of "$l"):7000/propose" || true)
    code=${r%% *}
    if [ "$code" = 200 ]; then echo "probe-$n ack 0" >>"$D/probes.txt"; else echo "probe-$n unknown 0" >>"$D/probes.txt"; fi
    echo "  probe at $(ms) ms: HTTP $r $(head -c 60 "$D/probe.body" 2>/dev/null | tr -d '\n')"
    n=$((n+1)); sleep 0.5
  done ) &
PP=$!
new=""; last_state=Leader; stepped=""
while [ "$(ms)" -lt $(( CUT * 1000 )) ]; do
  s=$(field "$l" State); q=$(field "$l" MillisSinceQuorumAck)
  [ "$s" != "$last_state" ] && { echo "  cut-off member $l: state $s at $(ms) ms"; last_state=$s; }
  if [ -z "$new" ]; then n=$(leader $others); [ "$n" != 0 ] && [ "$n" != "$l" ] && { new=$n; echo "  member $new leads the other two at $(ms) ms; cut-off member $l state $s, ms since quorum ack $q"; }; fi
  sleep 0.1
done
rm -f "$D/probing"; wait $PP 2>/dev/null || true
echo "  at the heal ($(ms) ms) cut-off member $l: state $(field "$l" State), term $(field "$l" Term), last log $(field "$l" LastLog), committed $(field "$l" Committed); member $new: term $(field "$new" Term), last log $(field "$new" LastLog)"
heal "$l"; t0=$(date +%s%N)
until [ "$(field "$l" State)" = Follower ] && [ "$(field "$l" Leader)" = "$new" ]; do sleep 0.05; [ "$(ms)" -gt 10000 ] && break; done
echo "healed: member $l follows $new after $(ms) ms"
sleep 3
f=$(echo $others | tr ' ' '\n' | grep -v "^$(leader 1 2 3)$" | head -1)
L2=$(leader 1 2 3)
echo "cutting follower $f for $CUT s; leader $L2 at term $(field "$L2" Term)"; cut_off "$f"; sleep "$CUT"
echo "  at the heal: follower $f term $(field "$f" Term) state $(field "$f" State); leader $L2 term $(field "$L2" Term)"
heal "$f"; sleep 2
L3=$(leader 1 2 3); echo "healed follower $f; 2 s later member $L3 leads at term $(field "$L3" Term)"
wait $LGP; cat "$D/load.txt"
wait_applied 1 2 3
digests 1 2 3
for i in 1 2 3; do "$BIN" check --db "$D/m$i/state.db" "$D/acks.txt" "$D/probes.txt" | sed "s/^/member $i: /"; done
same_digest 1 2 3 && echo "DIGESTS EQUAL" || echo "DIGESTS DIFFER"
grep -h "truncating" "$D"/m*.log | sed 's/^/log: /'
