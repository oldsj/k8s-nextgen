#!/usr/bin/env bash
# Forged, stale and missing evidence, one case at a time on a copy of one base folder.
# The base: a store with history (a segment moved), two snapshots, stopped clean; and two older
# clean-stop copies of its database and marker (OLD0 below the live log, OLD1 inside it).
# Each case prints: whether the start was refused (and its words) or served, whether the folder
# changed across a refused start, and for a start that served, its digest beside the digest of
# a rebuild from the untouched base's log (REF).
. "$(dirname "$0")/lib.sh"
D=$V/d2; B=$D/base; C=$D/case
flip() { # FILE OFFSET: flips the low bit of one byte
    local b; b=$(od -An -tu1 -j "$2" -N1 "$1" | tr -d ' ')
    printf "$(printf '\\%03o' $((b ^ 1)))" | dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}
snaps() { ls "$1"/snap/*.db 2>/dev/null | xargs -n1 basename | sed 's/\.db$//' | sort -n; }
if [ "${1:-}" != reuse ]; then
    rm -rf "$D"; mkdir -p "$D"
    start "$B/member" "$D/base.log" || exit 1
    load 2 8 "$D/a1.txt" >/dev/null; stopm
    mkdir "$D/old0"; cp -a "$B/member/state.db" "$B/member/state.clean" "$D/old0/"
    start "$B/member" "$D/base.log" || exit 1
    load 3 8 "$D/a2.txt" >/dev/null; snap >/dev/null; load 3 8 "$D/a3.txt" >/dev/null; stopm
    mkdir "$D/old1"; cp -a "$B/member/state.db" "$B/member/state.clean" "$D/old1/"
    start "$B/member" "$D/base.log" || exit 1
    load 5 8 "$D/a4.txt" >/dev/null; snap >/dev/null; load 5 8 "$D/a5.txt" >/dev/null; snap >/dev/null; load 2 8 "$D/a6.txt" >/dev/null
    status; stopm
    # another store, for a snapshot and a segment that are not this store's
    start "$D/other/member" "$D/other.log" || exit 1
    load 2 8 "$D/o1.txt" >/dev/null; snap >/dev/null; stopm
fi
echo "base: $(tree "$B/member" | tr '\n' ' ')"
echo "old0: $(cat "$D/old0/state.clean")"; echo "old1: $(cat "$D/old1/state.clean")"; echo "base marker: $(cat "$B/member/state.clean")"
"$NGSTORE" verify --dir "$B/member"
rm -f "$D/ref.db"; "$NGSTORE" rebuild --dir "$B/member" --out "$D/ref.db" >/dev/null && REF=$("$NGSTORE" digest --db "$D/ref.db"); echo "REF $REF"
"$NGSTORE" check --db "$D/ref.db" --actor "$ACTOR" --tenant "$TENANT" "$D"/a?.txt
NEW=$(snaps "$B/member" | tail -1); OLD=$(snaps "$B/member" | tail -2 | head -1); LASTIDX=${REF#index=}; LASTIDX=${LASTIDX%% *}
SEG1=$(ls "$B/member/log/"*.seg | head -1 | xargs basename); SEGL=$(ls "$B/member/log/"*.seg | tail -1 | xargs basename)
HSEG=$(ls "$B/member/log/history/"*.seg | head -1 | xargs basename)
OSNAP=$(snaps "$D/other/member" | tail -1)
echo "newest=$NEW older=$OLD first live=$SEG1 last=$SEGL history=$HSEG other store's snapshot=$OSNAP"

run_case() { # NAME ; the mutation is the function m_NAME, run in the member folder
    local name=$1 st line
    rm -rf "$C"; cp -a "$B" "$C"
    (cd "$C/member" && "m_$name") || { echo "CASE $name: the mutation failed"; return; }
    sums "$C/member" >"$D/before.sums"
    : >"$D/case.log"
    if start "$C/member" "$D/case.log" >/dev/null; then
        line=$(grep 'ngstore: start:' "$D/case.log" | tail -1 | cut -c1-420)
        echo "CASE $name: SERVED live $("$LOADGEN" digest --url "$URL") $([ "$("$LOADGEN" digest --url "$URL")" = "$REF" ] && echo "= REF" || echo "DIFFERS FROM REF")"
        echo "    $line"
        echo "    snap folder now: $(cd "$C/member/snap" && find . -type f | sort | tr '\n' ' ')"
        killm
    else
        sums "$C/member" >"$D/after.sums"
        echo "CASE $name: REFUSED: $(tail -1 "$D/case.log" | cut -c1-420)"
        echo "    folder $(cmp -s "$D/before.sums" "$D/after.sums" && echo unchanged || { echo CHANGED:; diff "$D/before.sums" "$D/after.sums" | cut -c1-160 | head -6; })"
    fi
}
unclean() { rm -f state.clean; }
m_control_clean() { :; }
m_control_unclean() { unclean; }
m_old0_db_and_marker() { cp "$D/old0/state.db" "$D/old0/state.clean" .; }
m_old1_db_and_marker() { cp "$D/old1/state.db" "$D/old1/state.clean" .; }
m_old1_db_under_new_marker() { cp "$D/old1/state.db" .; }
m_marker_edited_to_match_damaged_db() { flip state.db 20000; printf 'nextgen-clean-1 store=%s size=%s sha256=%s applied=%s\n' "$(sed 's/.*store=\([0-9a-f]*\).*/\1/' state.clean)" "$(stat -c %s state.db)" "$(sha256sum state.db | cut -d' ' -f1)" "$(sed 's/.*applied=//' state.clean)" >state.clean; }
m_both_snapshots_damaged() { unclean; flip "snap/$NEW.db" 30000; flip "snap/$OLD.db" 30000; }
m_newest_is_older_renamed() { unclean; cp "snap/$OLD.db" "snap/$NEW.db"; cp "snap/$OLD.sum" "snap/$NEW.sum"; }
m_older_renamed_above_newest() { unclean; local i=$(( ${NEW%-*} + 10 )); cp "snap/$OLD.db" "snap/$i-1.db"; cp "snap/$OLD.sum" "snap/$i-1.sum"; }
m_older_renamed_above_newest_clean() { local i=$(( ${NEW%-*} + 10 )); cp "snap/$OLD.db" "snap/$i-1.db"; cp "snap/$OLD.sum" "snap/$i-1.sum"; }
m_sum_of_another_file() { unclean; cp "snap/$OLD.sum" "snap/$NEW.sum"; truncate -s "$(stat -c %s "snap/$OLD.db")" "snap/$NEW.db"; }
m_other_stores_snapshot_as_newest() { unclean; local i=$(( ${NEW%-*} + 10 )); cp "$D/other/member/snap/$OSNAP.db" "snap/$i-1.db"; cp "$D/other/member/snap/$OSNAP.sum" "snap/$i-1.sum"; }
m_first_live_segment_removed_unclean() { unclean; rm "log/$SEG1"; }
m_first_live_segment_removed_clean() { rm "log/$SEG1"; }
m_history_removed_unclean() { unclean; rm -r log/history; }
m_history_segment_damaged() { unclean; flip "log/history/$HSEG" 5000; }
m_last_segment_is_other_stores() { unclean; cp "$D/other/member/log/00000000000000000001.seg" "log/$SEGL"; }
m_all_log_is_other_stores() { rm -r log; cp -a "$D/other/member/log" log; }
m_segment_duplicated_as_next() { unclean; local n; n=$(printf '%020d.seg' $(( 10#${SEGL%.seg} + 1 ))); cp "log/$SEGL" "log/$n"; }
m_snapshot_dir_removed_unclean() { unclean; rm -r snap; }
m_db_is_newest_snapshot_with_forged_marker() { cp "snap/$NEW.db" state.db; printf 'nextgen-clean-1 store=%s size=%s sha256=%s applied=%s\n' "$(sed 's/.*store=\([0-9a-f]*\).*/\1/' state.clean)" "$(stat -c %s state.db)" "$(sha256sum state.db | cut -d' ' -f1)" "${NEW%-*}/1" >state.clean; }
for c in control_clean control_unclean old0_db_and_marker old1_db_and_marker old1_db_under_new_marker marker_edited_to_match_damaged_db \
    both_snapshots_damaged newest_is_older_renamed older_renamed_above_newest older_renamed_above_newest_clean sum_of_another_file \
    other_stores_snapshot_as_newest first_live_segment_removed_unclean first_live_segment_removed_clean history_removed_unclean \
    history_segment_damaged last_segment_is_other_stores all_log_is_other_stores segment_duplicated_as_next snapshot_dir_removed_unclean \
    db_is_newest_snapshot_with_forged_marker; do
    [ -n "${ONLY:-}" ] && [ "$ONLY" != "$c" ] && continue
    run_case "$c"
done
# the offline tools on a damaged history segment
rm -rf "$C"; cp -a "$B" "$C"; flip "$C/member/log/history/$HSEG" 5000
echo "verify with a damaged history segment: $("$NGSTORE" verify --dir "$C/member" 2>&1 | cut -c1-300) (exit ${PIPESTATUS[0]})"
echo "rebuild with a damaged history segment: $("$NGSTORE" rebuild --dir "$C/member" --out "$D/x.db" 2>&1 | cut -c1-300)"; rm -f "$D/x.db"*
rm -rf "$C"
