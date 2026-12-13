#!/usr/bin/env bash
# A full disk: the member's folder on a 64 MB tmpfs, loaded until it is full, with snapshots
# asked for along the way. Then: a start while still full, room given, a start, and the check
# of every acknowledgement against a rebuild from the log. Needs sudo for the mount only.
. "$(dirname "$0")/lib.sh"
D=$V/d1; M=$V/full
mountpoint -q "$M" && sudo umount "$M"
rm -rf "$D"; mkdir -p "$D" "$M"
sudo mount -t tmpfs -o "size=64m,uid=$(id -u),gid=$(id -g)" tmpfs "$M" || exit 1
start "$M/member" "$D/log.txt" || exit 1
load 45 16 "$D/a1.txt" 5s >"$D/a1.out" 2>&1 &
L=$!
for i in $(seq 1 30); do
    sleep 2
    kill -0 "$L" 2>/dev/null || break
    echo "t=$((i*2)) $(df --output=used,avail "$M" | tail -1) snap=$(curl -s -m 20 -X POST "$URL/snapshot") alive=$(kill -0 "$PID" 2>/dev/null && echo yes || echo no)"
done
wait "$L"; echo "load ended $?: $(cat "$D/a1.out" | tail -3)"
echo "--- status while full"; status
echo "--- member log"; grep -v '^ngstore: listening' "$D/log.txt" | sort | uniq -c | sort -rn | head -25
echo "--- tree while full"; tree "$M/member"; df --output=used,avail "$M" | tail -1
echo "--- ack lines by type: $(cut -c1 "$D/a1.txt" | sort | uniq -c | tr '\n' ' ')"
killm
echo "--- a start while still full"
sums "$M/member" >"$D/before.sums"
: >"$D/log2.txt"
if start "$M/member" "$D/log2.txt"; then echo "started while full"; status; load 2 4 "$D/a2.txt" 3s; killm; fi
cat "$D/log2.txt" | tail -8
sums "$M/member" >"$D/after.sums"; diff "$D/before.sums" "$D/after.sums" | head -20; echo "(diff of the folder across that start ends)"
echo "--- room given"
sudo mount -o remount,size=400m "$M"
: >"$D/log3.txt"
start "$M/member" "$D/log3.txt" || { tail -5 "$D/log3.txt"; }
status; LIVE=$("$LOADGEN" digest --url "$URL"); echo "live: $LIVE"
load 2 4 "$D/a3.txt" 5s
LIVE=$("$LOADGEN" digest --url "$URL"); echo "live: $LIVE"
killm
"$NGSTORE" verify --dir "$M/member"
"$NGSTORE" rebuild --dir "$M/member" --out "$D/rebuilt.db" && "$NGSTORE" digest --db "$D/rebuilt.db"
"$NGSTORE" check --db "$D/rebuilt.db" --actor "$ACTOR" --tenant "$TENANT" "$D"/a?.txt; echo "check exit $?"
sudo umount "$M" && rmdir "$M" && echo unmounted
