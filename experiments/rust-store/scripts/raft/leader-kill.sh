#!/usr/bin/env bash
# leader-kill.sh: three members under load; every few seconds the leader is killed with kill -9,
# and restarted 2 s later. At the end every acknowledged write is checked against each member,
# and the digests compared. The client prints every gap in acknowledgements over 200 ms.
source "$(dirname "$0")/lib.sh"
D=${D:-$HOME/rust-raft-spike/data/leader-kill}; C=${C:-32}; ROUNDS=${ROUNDS:-5}
rm -rf "$D"; mkdir -p "$D"
exec > >(tee "$D/out.txt") 2>&1
net_up 1 2 3
for i in 1 2 3; do start "$i" --init 1,2,3 >/dev/null; done
wait_leader 1 2 3 >/dev/null
DUR=$(( ROUNDS * 7 + 5 ))
"$LG" --addrs "$ADDRS" --c "$C" --dur "${DUR}s" --prefix k --out "$D/acks.txt" --timeout 3s >"$D/load.txt" &
LGP=$!
sleep 3
for r in $(seq 1 "$ROUNDS"); do
  l=$(leader 1 2 3)
  t0=$(date +%s%N)
  kill9 "$l"
  others=$(echo 1 2 3 | tr ' ' '\n' | grep -v "^$l$" | tr '\n' ' ')
  n=0; while [ "$n" = 0 ] || [ "$n" = "$l" ]; do n=$(leader $others); sleep 0.02; done
  echo "round $r: killed leader $l; member $n leads after $(( ($(date +%s%N) - t0) / 1000000 )) ms"
  sleep 2
  echo "  member $l restarted in $(start "$l") ms"
  sleep 2
done
wait $LGP
cat "$D/load.txt"
wait_applied 1 2 3
digests 1 2 3
for i in 1 2 3; do "$BIN" check --db "$D/m$i/state.db" "$D/acks.txt" | sed "s/^/member $i: /"; done
same_digest 1 2 3 && echo "DIGESTS EQUAL" || echo "DIGESTS DIFFER"
grep -h "truncating\|snapshot" "$D"/m*.log | sort | uniq -c | head
