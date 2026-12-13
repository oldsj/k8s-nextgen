#!/usr/bin/env bash
# One request identifier sent again and again, each time with a new object: before and after a
# kill, across a snapshot, after an older database and its own marker are put back inside the
# live log (trusted, replayed to the floor), and after a fall back to the older snapshot. Each
# send after the first must answer Replayed with the first object, and the check must find the
# request landed once. $1: a member folder stopped clean (the base of t2-stale.sh), and its
# acknowledgement files are $2...
. "$(dirname "$0")/lib.sh"
BASE=$1; shift
D=$V/d3; M=$D/member; rm -rf "$D"; mkdir -p "$D"; cp -a "$BASE" "$M"
RID=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n'); CONTENT=$(printf '%s' "$RID" | xxd -r -p | sha256sum | cut -d' ' -f1)
TRIED=""; FIRST=""; FIRSTIDX=""
send() { # sends RID with a new object; prints the answer
    local obj diff body ans; obj=$(od -An -tx1 -N16 /dev/urandom | tr -d ' \n'); diff=$(printf '%s' "$obj" | xxd -r -p | sha256sum | cut -d' ' -f1)
    TRIED="${TRIED:+$TRIED,}$obj"
    body='{"base":null,"generation":1,"tenant":"'$TENANT'","actor":"'$ACTOR'","body":{"Changeset":{"id":"'$obj'","agent":null,"diff":"'$diff'","changes":1}},"request":{"actor":"'$ACTOR'","id":"'$RID'","content":"'$CONTENT'","reply":"'$obj'"},"rows":[{"op":"Insert","id":"'$obj'","tenant":"'$TENANT'","kind":"'$KIND'","kind_rev":1,"class":"Declared","name":"o-'$obj'","rev":1,"prev":0,"writer":"'$ACTOR'","target":null,"set":{"1":"'$obj$obj$obj$obj'"},"old":{}}],"refs":[],"resolves":[]}'
    ans=$(curl -s -m 20 -X POST -H 'content-type: application/json' -d "$body" "$URL/commit")
    [ -z "$FIRST" ] && { FIRST=$obj; FIRSTIDX=$(printf '%s' "$ans" | grep -o '"index":[0-9]*' | cut -d: -f2); }
    echo "  send $1: $ans $(printf '%s' "$ans" | grep -q "\"reply\":\"$FIRST\"" && echo "(names the first object)" || echo "(DOES NOT NAME THE FIRST OBJECT $FIRST)")"
}
startline() { grep 'ngstore: start:' "$D/log.txt" | tail -1 | cut -c1-330; }
start "$M" "$D/log.txt" || exit 1
send first; send again
killm; start "$M" "$D/log.txt" || exit 1; echo "after kill -9: $(startline)"; send after-kill
load 1 8 "$D/b1.txt" >/dev/null; stopm
mkdir "$D/oldx"; cp -a "$M/state.db" "$M/state.clean" "$D/oldx/"; echo "OLDX: $(cat "$D/oldx/state.clean")"
start "$M" "$D/log.txt" || exit 1
load 3 8 "$D/b2.txt" >/dev/null; snap; sleep 1; send across-a-snapshot; status | grep -o '"snapshot":[^,]*,"snapshots":[0-9]*,"floor":[0-9]*'
load 1 8 "$D/b3.txt" >/dev/null; stopm
echo "log: $(ls "$M/log" | tr '\n' ' ')"
cp "$D/oldx/state.db" "$D/oldx/state.clean" "$M/"
if start "$M" "$D/log.txt"; then
    echo "older database and its marker put back: $(startline)"; send after-old-database
    LIVE=$("$LOADGEN" digest --url "$URL"); AT=${LIVE#index=}; AT=${AT%% *}
    killm
    "$NGSTORE" rebuild --dir "$M" --out "$D/thr.db" --through "$AT" >/dev/null; echo "  live $LIVE"; echo "  log  $("$NGSTORE" digest --db "$D/thr.db")"
else
    echo "older database and its marker put back: REFUSED: $(tail -1 "$D/log.txt" | cut -c1-300)"; rm -f "$M/state.clean"
fi
NEWEST=$(ls "$M"/snap/*.db | xargs -n1 basename | sort -n | tail -1)
b=$(od -An -tu1 -j 30000 -N1 "$M/snap/$NEWEST" | tr -d ' '); printf "$(printf '\\%03o' $((b ^ 1)))" | dd of="$M/snap/$NEWEST" bs=1 seek=30000 conv=notrunc status=none
start "$M" "$D/log.txt" || { tail -2 "$D/log.txt"; exit 1; }; echo "newest snapshot $NEWEST damaged, after kill: $(startline)"; send after-fall-back
LIVE=$("$LOADGEN" digest --url "$URL"); killm
echo "A $RID Applied $FIRSTIDX $FIRST $TRIED" >"$D/b9.txt"
"$NGSTORE" rebuild --dir "$M" --out "$D/rebuilt.db" >/dev/null; echo "live $LIVE"; echo "log  $("$NGSTORE" digest --db "$D/rebuilt.db")"
"$NGSTORE" check --db "$D/rebuilt.db" --actor "$ACTOR" --tenant "$TENANT" "$@" "$D"/b?.txt | tail -4; echo "check exit ${PIPESTATUS[0]}"
rm -rf "$D"
