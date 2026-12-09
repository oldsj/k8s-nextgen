#!/bin/bash
# Slice 3 attack 6, a detail: on the base store (ticket revision 2 extends 1 with note), a live
# read and an as-of read at the same, current index, of a ticket written under revision 1.
# Usage: NEXTGEN=... W=... bash slice3_asof.sh
. "$(dirname "$0")/slice3_common.sh"
copy "$W/base" "$W/asof"
start "$W/asof" || exit 1
L=$(field last)
nx get ticket t9 --tenant demo
say "-- live:        $(say "$OUT" | grep -E 'kind revision|note|size' | tr -s ' ' | tr '\n' ';')"
nx get ticket t9 --tenant demo --at "$L"
say "-- as of $L: $(say "$OUT" | grep -E 'kind revision|note|size' | tr -s ' ' | tr '\n' ';')"
nx apply -f "$W/k5.json" --tenant demo
nx get ticket t9 --tenant demo --field id
nx diff --from "$L" --to "$(field last)" --id "$OUT"
say "-- diff across the convert: $(say "$OUT" | tail -n +2 | tr -s ' ' | tr '\n' ';')"
stop
