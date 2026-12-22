#!/usr/bin/env bash
# replicate.sh: three fresh members under load for DUR seconds with C workers; then every
# acknowledged write is checked against each member's database, and the three digests compared.
# The throughput printed is a single run.
source "$(dirname "$0")/lib.sh"
D=${D:-$HOME/rust-raft-spike/data/replicate}; C=${C:-32}; DUR=${DUR:-20}
rm -rf "$D"; mkdir -p "$D"
exec > >(tee "$D/out.txt") 2>&1
net_up 1 2 3
for i in 1 2 3; do start "$i" --init 1,2,3 >/dev/null; done
echo "leader: $(wait_leader 1 2 3)"
"$LG" --addrs "$ADDRS" --c "$C" --dur "${DUR}s" --prefix r --out "$D/acks.txt" --timeout 5s
wait_applied 1 2 3
for i in 1 2 3; do echo "member $i log syncs: $(field "$i" LogSyncs)"; done
digests 1 2 3
for i in 1 2 3; do "$BIN" check --db "$D/m$i/state.db" "$D/acks.txt" | sed "s/^/member $i: /"; done
same_digest 1 2 3 && echo "DIGESTS EQUAL" || echo "DIGESTS DIFFER"
