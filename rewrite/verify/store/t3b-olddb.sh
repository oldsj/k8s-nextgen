#!/usr/bin/env bash
# An older database with its own clean-stop marker put back under a longer log, its applied
# index inside the live log: (c) with no snapshot above it, (b) with a snapshot above it.
# For each: the folder's sums before and after the start, and whether the start served.
# $1: a member folder stopped clean (the base of t2-stale.sh).
. "$(dirname "$0")/lib.sh"
D=$V/d3b; M=$D/member; rm -rf "$D"; mkdir -p "$D"; cp -a "$1" "$M"
try() { # NAME
    sums "$M" >"$D/before.sums"; : >"$D/try.log"
    if start "$M" "$D/try.log" >/dev/null; then
        LIVE=$("$LOADGEN" digest --url "$URL"); AT=${LIVE#index=}; AT=${AT%% *}
        echo "$1: SERVED: $(grep 'ngstore: start:' "$D/try.log" | cut -c1-260)"
        killm; rm -f "$D/thr.db"*; "$NGSTORE" rebuild --dir "$M" --out "$D/thr.db" --through "$AT" >/dev/null
        echo "  live $LIVE"; echo "  log  $("$NGSTORE" digest --db "$D/thr.db")"
    else
        sums "$M" >"$D/after.sums"
        echo "$1: REFUSED (exit 3 is a refused start): $(grep -v features "$D/try.log" | tail -1 | cut -c1-330)"
        echo "  folder $(cmp -s "$D/before.sums" "$D/after.sums" && echo unchanged || { echo "CHANGED across the refused start:"; diff "$D/before.sums" "$D/after.sums" | cut -c1-150 | head -8; })"
        echo "  marker now: $([ -f "$M/state.clean" ] && echo there || echo gone)"
    fi
}
start "$M" "$D/log.txt" || exit 1; load 1 8 "$D/b1.txt" >/dev/null; stopm
mkdir "$D/oldx"; cp -a "$M/state.db" "$M/state.clean" "$D/oldx/"; echo "OLDX: $(cat "$D/oldx/state.clean")"
start "$M" "$D/log.txt" || exit 1; load 1 8 "$D/b2.txt" >/dev/null; status | grep -o '"last_log":[0-9]*\|"snapshot":[^,]*\|"floor":[0-9]*' | tr '\n' ' '; echo; stopm
cp -a "$M" "$D/keep"
cp "$D/oldx/state.db" "$D/oldx/state.clean" "$M/"
try "(c) no snapshot above the old database"
rm -rf "$M"; mv "$D/keep" "$M"
start "$M" "$D/log.txt" || exit 1; load 3 8 "$D/b3.txt" >/dev/null; snap >/dev/null; sleep 1; load 1 8 "$D/b4.txt" >/dev/null; status | grep -o '"last_log":[0-9]*\|"snapshot":[^,]*\|"floor":[0-9]*' | tr '\n' ' '; echo; stopm
cp "$D/oldx/state.db" "$D/oldx/state.clean" "$M/"
try "(b) a snapshot above the old database"
try "(b) the start after it"
rm -rf "$D"
