#!/usr/bin/env bash
# catchup.sh: three members, a snapshot every SNAP entries keeping KEEP behind it, under load the
# whole time. (1) A follower is killed and kept down until the leader has compacted past the
# follower's last entry, then started: the leader has to send it a snapshot. (2) Another
# follower's folder is emptied and it is started with nothing. (3) Member 4 starts empty, is
# added as a learner, then the voters are changed to replace one follower with it, and that
# follower is stopped. (4) The three voters are stopped and started again, so the members whose
# log was replaced by a snapshot read it back, take more load, and are checked once more. Times
# are seconds since the load began, to match the client's gaps.
source "$(dirname "$0")/lib.sh"
D=${D:-$HOME/rust-raft-spike/data/catchup}; C=${C:-32}; SNAP=${SNAP:-10000}; KEEP=${KEEP:-500}; DUR=${DUR:-90}
rm -rf "$D"; mkdir -p "$D"
exec > >(tee "$D/out.txt") 2>&1
ADDRS=1=10.77.0.1:7000,2=10.77.0.2:7000,3=10.77.0.3:7000,4=10.77.0.4:7000
MEMBER_FLAGS="--snapshot-every $SNAP --keep $KEEP $MEMBER_FLAGS"
net_up 1 2 3 4
for i in 1 2 3 4; do heal "$i"; done
for i in 1 2 3; do start "$i" --init 1,2,3 >/dev/null; done
wait_leader 1 2 3 >/dev/null
T0=$(date +%s%N)
el() { awk -v n="$(( ($(date +%s%N) - T0) / 1000000 ))" 'BEGIN { printf "%6.1fs", n / 1000 }'; }
"$LG" --addrs "$ADDRS" --c "$C" --dur "${DUR}s" --prefix s --out "$D/acks.txt" --timeout 3s >"$D/load.txt" &
LGP=$!
# caught_up N SINCE: waits until member N has applied what the leader had logged when it started.
caught_up() {
  local n=$1 t=$2 want l
  l=$(leader 1 2 3 4); want=$(field "$l" LastLog)
  until [ "$(field "$n" Applied)" -ge "$want" ] 2>/dev/null; do sleep 0.1; [ $(( ($(date +%s%N) - t) / 1000000000 )) -gt 120 ] && { echo "member $n not caught up in 120 s"; break; }; done
  echo "$(el) member $n has applied $want (the leader's last entry when it started) $(( ($(date +%s%N) - t) / 1000000 )) ms after its start; snapshots installed $(field "$n" SnapshotsInstalled), last install $(field "$n" LastInstallMs) ms; leader $l: snapshots built $(field "$l" SnapshotsBuilt), last build $(field "$l" LastBuildMs) ms, $(field "$l" LastBuildBytes) bytes"
}
sleep 5
L=$(leader 1 2 3); F=$(echo 1 2 3 | tr ' ' '\n' | grep -v "^$L$" | head -1); G=$(echo 1 2 3 | tr ' ' '\n' | grep -v "^$L$" | tail -1)
flast=$(field "$F" LastLog)
kill9 "$F"
echo "$(el) (1) killed follower $F at its last entry $flast; leader $L"
w0=$(date +%s)
until [ "$(field "$L" Purged)" -gt "$flast" ] 2>/dev/null; do sleep 0.2; [ $(( $(date +%s) - w0 )) -gt 60 ] && { echo "$(el) the leader has not purged past $flast in 60 s: purged $(field "$L" Purged), snapshot $(field "$L" Snapshot)"; break; }; done
echo "$(el) leader $L has purged through $(field "$L" Purged) (snapshot at $(field "$L" Snapshot), last entry $(field "$L" LastLog)); starting member $F"
t=$(date +%s%N); start "$F" >/dev/null; caught_up "$F" "$t"
sleep 3
kill9 "$G"; rm -rf "$D/m$G"
echo "$(el) (2) killed follower $G and removed its folder; leader $(leader 1 2 3) at $(field "$(leader 1 2 3)" LastLog)"
sleep 2
t=$(date +%s%N); start "$G" >/dev/null; caught_up "$G" "$t"
sleep 3
L=$(leader 1 2 3)
t=$(date +%s%N); start 4 >/dev/null
echo "$(el) (3) member 4 started empty; asking leader $L to add it as a learner"
echo "$(el) $(curl -s -X POST "http://$(ip_of "$L"):7000/admin/add-learner?id=4")"
echo "  member 4: snapshots installed $(field 4 SnapshotsInstalled), applied $(field 4 Applied)"
echo "$(el) replacing voter $G with 4: $(curl -s -X POST "http://$(ip_of "$L"):7000/admin/change-membership?voters=$L,$F,4")"
sleep 1; stop "$G"; echo "$(el) stopped member $G; voters $(field "$L" Voters), learners $(field "$L" Learners)"
wait $LGP; cat "$D/load.txt"
V="$L $F 4"
wait_applied $V
digests $V
for i in $V; do "$BIN" check --db "$D/m$i/state.db" "$D/acks.txt" | sed "s/^/member $i: /"; done
same_digest $V && echo "DIGESTS EQUAL" || echo "DIGESTS DIFFER"
echo "(4) the voters started again:"
for i in $V; do echo "  $(start "$i" >/dev/null; grep "up in" "$D/m$i.log" | tail -1 | sed 's/; listening.*//')"; done
wait_leader $V >/dev/null
"$LG" --addrs "$ADDRS" --c "$C" --dur 10s --prefix t --out "$D/acks2.txt" --timeout 3s
wait_applied $V
digests $V
for i in $V; do "$BIN" check --db "$D/m$i/state.db" "$D/acks.txt" "$D/acks2.txt" | sed "s/^/member $i: /"; done
same_digest $V && echo "DIGESTS EQUAL" || echo "DIGESTS DIFFER"
grep -h "snapshot\|truncating" "$D"/m*.log | sed 's/^/log: /' | sort | uniq -c | sort -rn | head -20
