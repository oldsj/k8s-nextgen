#!/usr/bin/env bash
# After kill -9, the last segment lost. The start rules have four marks of how far the log
# reached; this shows what each holds after an unclean stop when no checkpoint has run, and
# whether the start notices that the log's last segment is gone.
. "$(dirname "$0")/lib.sh"
D=$V/d4; rm -rf "$D"; mkdir -p "$D"
start "$D/member" "$D/log.txt" || exit 1
n=0
while [ "$(curl -s "$URL/status" | grep -o '"segments":[0-9]*' | cut -d: -f2)" -lt 2 ] && [ $n -lt 12 ]; do n=$((n+1)); load 1 8 "$D/a$n.txt" 5s >/dev/null; done
n=$((n+1)); load 1 4 "$D/a$n.txt" 5s
status
echo "before the kill: $(tree "$D/member" | tr '\n' ' ')"
killm
echo "the main file's meta after the kill: $("$NGSTORE" digest --db "$D/member/state.db" 2>&1 | cut -c1-200)"
"$NGSTORE" verify --dir "$D/member"
LASTSEG=$(ls "$D/member/log/"*.seg | tail -1)
mkdir "$D/away"; mv "$LASTSEG" "$D/away/"; rm -f "$D/member/state.clean"
echo "moved away: $(basename "$LASTSEG") ($(stat -c %s "$D/away/"*.seg) bytes)"
: >"$D/log2.txt"
if start "$D/member" "$D/log2.txt"; then
    echo "SERVED: $(grep 'ngstore: start:' "$D/log2.txt" | cut -c1-300)"; status
    killm
    "$NGSTORE" rebuild --dir "$D/member" --out "$D/rebuilt.db"
    "$NGSTORE" check --db "$D/rebuilt.db" --actor "$ACTOR" --tenant "$TENANT" "$D"/a*.txt | tail -3; echo "check exit ${PIPESTATUS[0]}"
else
    echo "REFUSED: $(tail -1 "$D/log2.txt")"
fi
rm -rf "$D"
