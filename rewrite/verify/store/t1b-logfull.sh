#!/usr/bin/env bash
# The log's own folder full: a small tmpfs mounted at member/log, so the log writer's write (or
# its roll) meets "no space" before the database does. Sizes: $1 MB (default 4: the write of a
# group fails; 9: the first segment rolls, then a write fails).
# Then a start while still full, room given, a start, and the check. Needs sudo for the mount.
. "$(dirname "$0")/lib.sh"
SIZE=${1:-4}
D=$V/d1b; M=$D/member/log
mountpoint -q "$M" && sudo umount "$M"
rm -rf "$D"; mkdir -p "$M"
sudo mount -t tmpfs -o "size=${SIZE}m,uid=$(id -u),gid=$(id -g)" tmpfs "$M" || exit 1
start "$D/member" "$D/log.txt" || exit 1
load 12 8 "$D/a1.txt" 3s >"$D/a1.out" 2>&1 &
L=$!
for i in $(seq 1 6); do sleep 2; echo "t=$((i*2)) log $(df --output=used,avail "$M" | tail -1) wal=$(stat -c %s "$D/member/state.db-wal" 2>/dev/null) db=$(stat -c %s "$D/member/state.db" 2>/dev/null) alive=$(kill -0 "$PID" 2>/dev/null && echo yes || echo no)"; done
wait "$L"; echo "load ended $?: $(tail -2 "$D/a1.out")"
echo "--- status while full"; status
echo "--- member log"; grep -v 'listening' "$D/log.txt" | cut -c1-300 | sort | uniq -c | sort -rn | head -12
echo "--- log folder: $(ls -la "$M" | tail -n +2 | awk '{print $9":"$5}' | tr '\n' ' ')"
echo "--- ack lines by type: $(cut -c1 "$D/a1.txt" | sort | uniq -c | tr '\n' ' ')"
killm
echo "--- a start while the log folder is still full"
: >"$D/log2.txt"
if start "$D/member" "$D/log2.txt"; then echo "started while full"; status; load 2 4 "$D/a2.txt" 3s; status; killm; fi
tail -6 "$D/log2.txt" | cut -c1-400
echo "--- log folder: $(ls -la "$M" | tail -n +2 | awk '{print $9":"$5}' | tr '\n' ' ')"
echo "--- room given"
sudo mount -o remount,size=64m "$M"
: >"$D/log3.txt"
start "$D/member" "$D/log3.txt" || tail -5 "$D/log3.txt"
status
load 2 4 "$D/a3.txt" 5s
echo "live: $("$LOADGEN" digest --url "$URL")"
killm
"$NGSTORE" verify --dir "$D/member"
"$NGSTORE" rebuild --dir "$D/member" --out "$D/rebuilt.db" && "$NGSTORE" digest --db "$D/rebuilt.db"
"$NGSTORE" check --db "$D/rebuilt.db" --actor "$ACTOR" --tenant "$TENANT" "$D"/a?.txt; echo "check exit $?"
sudo umount "$M" && echo unmounted
