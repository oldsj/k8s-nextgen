#!/usr/bin/env bash
# How the write-ahead log and the database file grow under load: sizes twice a second.
# $1: tmpfs (the member's folder on a 400 MB tmpfs; needs sudo for the mount) or disk.
. "$(dirname "$0")/lib.sh"
D=$V/d1c; M=$D/m
mountpoint -q "$M" && sudo umount "$M"
rm -rf "$D"; mkdir -p "$M"
[ "${1:-disk}" = tmpfs ] && { sudo mount -t tmpfs -o "size=400m,uid=$(id -u),gid=$(id -g)" tmpfs "$M" || exit 1; }
start "$M/member" "$D/log.txt" || exit 1
load 6 8 "$D/a1.txt" 3s >"$D/a1.out" 2>&1 &
L=$!
for i in $(seq 1 14); do sleep 0.5; echo "t=$i/2 wal=$(stat -c %s "$M/member/state.db-wal" 2>/dev/null) db=$(stat -c %s "$M/member/state.db" 2>/dev/null) applied=$(curl -s -m 2 "$URL/status" | grep -o '"applied":[0-9]*')"; done
wait "$L"; tail -1 "$D/a1.out"; grep -c checkpoint "$D/log.txt"; grep checkpoint "$D/log.txt" | sort | uniq -c | head -5
killm
mountpoint -q "$M" && sudo umount "$M" && echo unmounted
rm -rf "$D"
