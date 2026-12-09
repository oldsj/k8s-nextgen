#!/bin/sh
# Stage 3 slice 2 verifier: back up the slice2_setup.sh store (the backup form of
# scripts/stage3.sh step 1), restore it into a new directory, start it, and check that a token
# granted below the root keeps its scope, and what as-of reads do across the restore's
# generation. Source slice2_setup.sh's output (ENV as $1); P2B is a token granted demo/sib.
. "$1"
start() {
	rm -f "$1/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$BIN" server --dir "$1" --tokens "$2" --secret-key "$3" >>"$1.out" 2>>"$1.err" &
	echo $! >"$WORK/pid"
	i=0; while [ ! -f "$1/nextgen.addr" ]; do i=$((i+1)); [ $i -gt 300 ] && { echo "not ready: $(tail -3 "$1.err")"; exit 1; }; sleep 0.1; done
}
stop() { kill -TERM "$(cat "$WORK/pid")"; while kill -0 "$(cat "$WORK/pid")" 2>/dev/null; do sleep 0.1; done; }
start "$D" "$TOK" "$D.secrets.key"
NEXTGEN_TOKEN=$OWN "$BIN" snapshot --dir "$D" >/dev/null
stop
BK=$WORK/backup
rm -rf "$BK"; mkdir -p "$BK/server/snap" "$BK/server/raft/history"
SNAP=$(cd "$D/snap" && ls -- *.snap | sort | tail -1); SNAP=${SNAP%.snap}
cp -p "$D/snap/$SNAP.snap" "$D/snap/$SNAP.data" "$BK/server/snap/"
cp -p "$D"/raft/*.seg "$BK/server/raft/"
for f in "$D"/raft/history/*.seg "$D/raft/retained" "$D/secrets.sealed"; do
	case $f in
	*/history/*) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/history/" ;;
	*/retained) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/" ;;
	*) [ -f "$f" ] && cp -p "$f" "$BK/server/" ;;
	esac
done
cp -p "$TOK" "$BK/tokens"
LAST=$("$BIN" log verify --dir "$BK/server" | sed -n 's/^log ok: indexes [0-9]*\.\.\([0-9]*\) .*/\1/p')
{
	echo "snapshot_index $((16#$SNAP))"; echo "log_last $LAST"; echo "made $(date -u +%Y%m%dT%H%M%SZ)"
	(cd "$BK" && find . -type f ! -name MANIFEST | sort | while read -r f; do shasum -a 256 "$f"; done)
} >"$BK/MANIFEST"
"$BIN" backup mac --dir "$BK" --secret-key "$D.secrets.key" >/dev/null
R=$WORK/restored
"$BIN" restore --from "$BK" --secret-key "$D.secrets.key" --dir "$R" --tokens "$WORK/rtokens" >"$WORK/restore.out" 2>&1
echo "restore exit $?; its token commands:"; grep -E 'token add' "$WORK/restore.out" | sed 's/--file [^ ]*/--file F/' | sort -u
start "$R" "$WORK/rtokens" "$D.secrets.key"
BASE=http://$(cat "$R/nextgen.addr")
q() { curl -s -m 5 -w ' [%{http_code}]' -H "Authorization: Bearer $1" "$BASE$2" | cut -c1-200; echo; }
echo "-- status as owner:"; curl -s -H "Authorization: Bearer $OWN" "$BASE/v1/status" | tr ',' '\n' | grep -A1 -E '"generation"|"applied"' | tr -d '\n'; echo
echo "-- P2B (demo/sib) on the restored server:"
q "$P2B" "/v1/object?tenant=root/demo/sib&kind=ticket&name=sibt"
q "$P2B" "/v1/object?tenant=root/demo&kind=ticket&name=a"
q "$P2B" "/v1/status"
echo "-- as-of reads after the restore (I1=$I1, b moved to t2 there)"
for p in "$I0" "$I1" "${I1#*.}"; do
	printf -- '-- get ticket b --at %s: ' "$p"; NEXTGEN_TOKEN=$OWN "$BIN" get ticket b --tenant demo --at "$p" --dir "$R" 2>&1 | grep -E 'as of|->|error' | tr '\n' ' '; echo
done
G=$(curl -s -H "Authorization: Bearer $OWN" "$BASE/v1/status" | python3 -I -c 'import json,sys; d={x["name"]:x["value"] for x in json.load(sys.stdin)}; print(d["generation"])')
printf -- '-- get ticket b --at %s.%s: ' "$G" "${I1#*.}"; NEXTGEN_TOKEN=$OWN "$BIN" get ticket b --tenant demo --at "$G.${I1#*.}" --dir "$R" 2>&1 | grep -E 'as of|->|error' | tr '\n' ' '; echo
stop
