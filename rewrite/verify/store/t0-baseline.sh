#!/usr/bin/env bash
# One short run to see the tools work: load, snapshots, a clean stop, the check.
. "$(dirname "$0")/lib.sh"
D=$V/d0; rm -rf "$D" "$D".*; mkdir -p "$D"
start "$D/member" "$D/log.txt" || exit 1
load 3 8 "$D/a1.txt"; snap; load 2 8 "$D/a2.txt"; snap; load 2 8 "$D/a3.txt"; snap
status
stopm
tree "$D/member"
tail -5 "$D/log.txt"
"$NGSTORE" verify --dir "$D/member"
"$NGSTORE" rebuild --dir "$D/member" --out "$D/rebuilt.db" && "$NGSTORE" digest --db "$D/rebuilt.db" && "$NGSTORE" digest --db "$D/member/state.db"
"$NGSTORE" check --db "$D/rebuilt.db" --actor "$ACTOR" --tenant "$TENANT" "$D"/a?.txt
head -3 "$D/a1.txt"; cat "$D/member/state.clean" | head -c 600; echo; ls "$D/member/snap"; head -c 300 "$D/member/snap/"*.sum | head -20
