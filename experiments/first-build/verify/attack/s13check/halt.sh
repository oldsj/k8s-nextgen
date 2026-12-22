#!/usr/bin/env bash
# halt.sh W [SNAPSHOT_EVERY]: the attacks on "release 13's applier applies no finalize entry
# above its release" (plans/release-13.md, slice F). A release 13 store is made (with a log
# snapshot every SNAPSHOT_EVERY entries; 0 for none), then a release 14 stand-in (this tree
# built with release.Version 14 by an overlay, bin/ng14) raises it, writes one more changeset
# and stops: its database is the truth to compare with. Every case works on a copy.
#
#   H1  release 13 on the stand-in's folder as it stopped: the refusal, and the files it changed
#   H2  the database lost: release 13 rebuilds and halts; three starts; the files across them;
#       what the database at rest reads; then the stand-in on the halted folder: its rows
#   H3  the stand-in killed (-9) after its last write, so the finalize entry is in the middle of
#       the batch release 13 replays: three starts; then the stand-in: its rows
#   H4  release 13 killed (-9) during the halted start, at four delays; then as H2
#   H5  `nextgen restore`, by release 13, of a backup of the stand-in's folder whose newest log
#       snapshot is below the finalize entry; then by the stand-in
set -u
S13=${S13:?} W=${1:?} EVERY=${2:-6}
. "$S13/scripts/lib.sh"
R13=$B/ng13 R14=$B/ng14
PY=$S13/scripts/diffdump.py
rm -rf "$W"
mkdir -p "$W"
"$R13" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/token.owner"
cat >"$W/mk.py" <<'PY'
import json, sys
def put(kind, name, fields): return {"op": "put", "kind": kind, "name": name, "fields": fields}
W = {"image": "docker.io/library/busybox:1.37", "user": "1000", "ports": [{"port": 8080}]}
V = {"class": "pinned", "size": "64Mi"}
c = sys.argv[1]
if c == "tenants":
    ch = [put("tenant", "a", {"description": "s13check a"}), put("tenant", "b", {"description": "s13check b"})]
elif c == "a":
    ch = [put("volume", "data", V), put("volume", "logs", dict(V, backup_every="6h", backup_keep=7)),
          put("workload", "web", dict(W, mounts=[{"volume": "data", "path": "/data"}])),
          put("workload", "held", dict(W, hold="recovering", mounts=[{"volume": "logs", "path": "/d"}]))]
elif c == "b":
    ch = [put("volume", "bdata", V)]
elif c == "late":
    ch = [put("volume", "late", V), put("workload", "latew", dict(W, mounts=[{"volume": "late", "path": "/data"}]))]
print(json.dumps({"changes": ch}))
PY
for n in tenants a b late; do python3 -I "$W/mk.py" $n >"$W/$n.json"; done
objtables() { grep -E '^([kh]_[0-9a-f]+|store_info|store_kind_revs|store_objects) ' "$1"; }
snapflag=""
[ "$EVERY" != 0 ] && snapflag="--snapshot-every $EVERY"

D=$W/h13
# shellcheck disable=SC2086
start "$D" "$R13" $snapflag || die "release 13 did not start"
must "$D" "$R13" apply -f "$W/tenants.json" --tenant root
must "$D" "$R13" apply -f "$W/a.json" --tenant a --no-wait
must "$D" "$R13" apply -f "$W/b.json" --tenant b --no-wait
sleep 1
must "$D" "$R13" status
say "release 13's store: $(say "$OUT" | grep -E '^(cluster_version|last|failed_entries)' | tr '\n' ' '); snapshots: $(ls "$D/snap" 2>/dev/null | tr '\n' ' ')"
stop
cp -Rp "$D" "$W/h14"
D=$W/h14
start "$D" "$R14" || die "the release 14 stand-in did not start on release 13's store: exit $CODE: $(tail -3 "$D.err")"
grep -h 'brings this store forward\|finalize written\|cluster version' "$D.out" | cut -c1-200
FIN=$("$R14" log read --dir "$D" --from 1 | grep '"type":"finalize"' | sed -n 's/.*"index":\([0-9]*\).*/\1/p' | head -1)
must "$D" "$R14" apply -f "$W/late.json" --tenant a --no-wait
sleep 1
must "$D" "$R14" status
say "the stand-in's store: $(say "$OUT" | grep -E '^(cluster_version|last|failed_entries)' | tr '\n' ' '); the finalize entry: ${FIN:-?}; snapshots: $(ls "$D/snap" 2>/dev/null | tr '\n' ' ')"
"$R14" log read --dir "$D" --from 1 | grep '"type":"finalize"' | cut -c1-200
cp -Rp "$D" "$W/h14.running" 2>/dev/null # a copy while it runs: what a kill -9 leaves
stop
dump "$D" "$W/dump.h14"
hashdir "$D" >"$W/hash.h14"

# halted DIR N: start release 13 on DIR N times; each start's exit, its halt line, and whether
# any file but state.db-shm changed since the start before.
halted() {
	local d=$1 n=$2 i
	hashdir "$d" >"$d.hash.0"
	for i in $(seq 1 "$n"); do
		: >"$d.err"
		if start "$d" "$R13"; then
			say "  start $i: RELEASE 13 SERVES"
			must "$d" "$R13" status
			say "  $(say "$OUT" | grep -E '^(cluster_version|last)' | tr '\n' ' ')"
			stop
		else say "  start $i: exit $CODE: $(grep -h 'halt\|P05' "$d.err" | tail -1 | cut -c1-220)"; fi
		hashdir "$d" >"$d.hash.$i"
		say "    files changed since the start before: $(diff "$d.hash.$((i - 1))" "$d.hash.$i" | grep '^[<>]' | awk '{print $3}' | sort -u | tr '\n' ' ')"
	done
	if [ -f "$d/state.db" ]; then
		python3 -I - "$d/state.db" "${FIN:-0}" <<'PY'
import sqlite3, sys, pathlib
import os
# read-only: through its write-ahead log when one is left, as immutable after a clean stop
wal = sys.argv[1] + "-wal"
mode = "mode=ro" if os.path.exists(wal) and os.path.getsize(wal) > 0 else "mode=ro&immutable=1"
db = sqlite3.connect(pathlib.Path(sys.argv[1]).resolve().as_uri() + "?" + mode, uri=True)
fin = int(sys.argv[2])
def one(q, *a):
    try:
        r = db.execute(q, a).fetchone()
        return r[0] if r else None
    except Exception as e:
        return "(%s)" % e
print("    at rest: cluster version %s; store_log rows %s, highest index %s; the finalize entry's row in store_log: %s; in store_failed_entries: %s; volumes: %s" % (
    one("select cluster_version from store_info where id = 1"), one("select count(*) from store_log"), one("select max(idx) from store_log"),
    one("select count(*) from store_log where idx = ?", fin), one("select count(*) from store_failed_entries where idx = ?", fin), one("select count(*) from store_objects")))
PY
	fi
}
# then14 DIR: the stand-in on DIR; its object tables against the stand-in's own database.
then14() {
	local d=$1
	: >"$d.err"
	if start "$d" "$R14"; then
		must "$d" "$R14" status
		say "  then the stand-in starts: $(say "$OUT" | grep -E '^(cluster_version|last|failed_entries)' | tr '\n' ' '); $(grep -ch 'rebuil' "$d.err") rebuild lines; finalize entries $("$R14" log read --dir "$d" --from 1 | grep -c '"type":"finalize"')"
		stop
		dump "$d" "$d.dump"
		if diff <(objtables "$W/dump.h14") <(objtables "$d.dump") >"$d.objdiff"; then say "  its object tables equal the stand-in's own ($(objtables "$d.dump" | wc -l | tr -d ' ') rows)"; else
			say "  ITS OBJECT TABLES DIFFER: $(grep -c '^[<>]' "$d.objdiff") lines"
			head -8 "$d.objdiff" | cut -c1-260
		fi
		python3 -I "$PY" "$W/dump.h14" "$d.dump" 1 | grep -E '^TABLE|tables the same' | cut -c1-160 | sed 's/^/    /'
	else say "  THE STAND-IN DOES NOT START: exit $CODE: $(tail -3 "$d.err" | cut -c1-300)"; fi
}

say "== H1 release 13 on the stand-in's folder as it stopped"
c=$W/c1
cp -Rp "$W/h14" "$c"
halted "$c" 2
then14 "$c"

say "== H2 the database lost"
c=$W/c2
cp -Rp "$W/h14" "$c"
rm -f "$c"/state.db*
halted "$c" 3
then14 "$c"

say "== H3 the stand-in killed after its last write"
c=$W/c3
cp -Rp "$W/h13" "$c"
start "$c" "$R14" || die "H3's stand-in"
must "$c" "$R14" apply -f "$W/late.json" --tenant a --no-wait
kill -9 "$PID"
wait "$PID" 2>/dev/null
PID=""
halted "$c" 3
say "  (this case wrote its own last changeset, so its rows differ from the stand-in's own by that changeset's identities: expected)"
then14 "$c"

say "== H3b the stand-in's folder as a kill left it (copied while it ran), its write-ahead log lost"
c=$W/c3b
cp -Rp "$W/h14.running" "$c"
rm -f "$c/state.db-wal" "$c/state.db-shm" "$c/nextgen.addr"
halted "$c" 3
then14 "$c"

say "== H4 release 13 killed during the halted start"
c=$W/c4
cp -Rp "$W/h14" "$c"
rm -f "$c"/state.db*
for delay in 0.01 0.03 0.08 0.2; do
	NEXTGEN_TEST_HOOKS=1 "$R13" server --dir "$c" --listen 127.0.0.1:0 --tokens "$W/tokens" --secret-key "$W/secrets.key" >>"$c.out" 2>>"$c.kill.err" &
	p=$!
	sleep "$delay"
	if kill -9 "$p" 2>/dev/null; then r="killed at $delay s"; else r="had exited by $delay s"; fi
	wait "$p" 2>/dev/null
	say "  $r; files: $(ls "$c" | tr '\n' ' ')"
done
halted "$c" 2
then14 "$c"

say "== H5 nextgen restore of a backup whose log holds the entry above its newest log snapshot"
BK=$W/backup
mkdir -p "$BK/server/snap" "$BK/server/raft/history"
D=$W/h14
SNAP=$(cd "$D/snap" 2>/dev/null && ls -- *.snap 2>/dev/null | sort | tail -1)
SNAP=${SNAP%.snap}
if [ -z "$SNAP" ]; then say "  no log snapshot in the stand-in's folder: restore needs one; not run"; else
	cp -p "$D/snap/$SNAP.snap" "$D/snap/$SNAP.data" "$BK/server/snap/"
	cp -p "$D"/raft/*.seg "$BK/server/raft/"
	for f in "$D"/raft/history/*.seg "$D/raft/retained" "$D/secrets.sealed"; do
		case $f in
		*/history/*) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/history/" ;;
		*/retained) [ -f "$f" ] && cp -p "$f" "$BK/server/raft/" ;;
		*) [ -f "$f" ] && cp -p "$f" "$BK/server/" ;;
		esac
	done
	cp -p "$W/tokens" "$BK/tokens"
	OUT=$("$R14" log verify --dir "$BK/server")
	LAST=$(say "$OUT" | sed -n 's/^log ok: indexes [0-9]*\.\.\([0-9]*\) .*/\1/p')
	{
		say "snapshot_index $((16#$SNAP))"
		say "log_last $LAST"
		say "made $(date -u +%Y%m%dT%H%M%SZ)"
		(cd "$BK" && find . -type f ! -name MANIFEST | sort | while read -r f; do shasum -a 256 "$f"; done)
	} >"$BK/MANIFEST"
	"$R14" backup mac --dir "$BK" --secret-key "$W/secrets.key" >/dev/null 2>&1 || say "  (backup mac failed)"
	say "  the backup: snapshot at $((16#$SNAP)), log to $LAST, the finalize entry at ${FIN:-?}"
	hashdir "$BK" >"$W/hash.bk"
	for who in 13 14; do
		bin=$B/ng$who
		"$bin" restore --from "$BK" --secret-key "$W/secrets.key" --secret-key-to "$W/rs$who.secrets.key" --dir "$W/rs$who" --tokens "$W/rs$who.tokens" >"$W/rs$who.out" 2>&1
		say "  release $who's restore: exit $?: $(grep -v '^$' "$W/rs$who.out" | tail -2 | tr '\n' '|' | cut -c1-420)"
		say "    left behind: $(ls -d "$W"/rs$who* "$W"/.rs$who* 2>/dev/null | sed "s|$W/||" | tr '\n' ' '); in the target: $(ls -A "$W/rs$who" 2>/dev/null | tr '\n' ' '); the backup changed: $(hashdir "$BK" | diff "$W/hash.bk" - | grep -c '^[<>]') files"
		if [ "$who" = 13 ]; then
			"$bin" restore --from "$BK" --secret-key "$W/secrets.key" --secret-key-to "$W/rs$who.secrets.key" --dir "$W/rs$who" --tokens "$W/rs$who.tokens" >"$W/rs$who.out2" 2>&1
			say "    a second restore by release 13: exit $?: $(grep -v '^$' "$W/rs$who.out2" | tail -1 | cut -c1-300)"
			say "    in the target after it: $(ls -A "$W/rs$who" 2>/dev/null | tr '\n' ' ')"
		fi
	done
	if [ -d "$W/rs14" ] && [ -n "$(ls -A "$W/rs14" 2>/dev/null)" ]; then
		SAVE=$W/secrets.key
		cp -p "$W/rs14.secrets.key" "$W/rs14key" 2>/dev/null
		NEXTGEN_TEST_HOOKS=1 "$R14" server --dir "$W/rs14" --listen 127.0.0.1:0 --tokens "$W/rs14.tokens" --secret-key "$W/rs14.secrets.key" >>"$W/rs14.srv.out" 2>>"$W/rs14.srv.err" &
		p=$!
		i=0
		until [ -f "$W/rs14/nextgen.addr" ] || ! kill -0 $p 2>/dev/null || [ $i -gt 200 ]; do
			i=$((i + 1))
			sleep 0.1
		done
		if [ -f "$W/rs14/nextgen.addr" ]; then
			kill -TERM $p
			wait $p 2>/dev/null
			dump "$W/rs14" "$W/rs14.dump"
			diff <(objtables "$W/dump.h14") <(objtables "$W/rs14.dump") >"$W/rs14.objdiff" && say "  the stand-in's restore has the stand-in's object tables, row for row" || say "  the stand-in's restore differs in object tables: $(grep -c '^[<>]' "$W/rs14.objdiff") lines (a restore writes its own entry, so some may be meant)"
		else
			wait $p 2>/dev/null
			say "  the stand-in's restored store did not start: $(tail -2 "$W/rs14.srv.err" | cut -c1-300)"
		fi
	fi
fi
say "== H6 (known, listed by the builder) a store BORN at release 14: a bootstrap entry above the release"
J=$W
W=$W/born # a store of its own: its own tokens and root key
mkdir -p "$W"
"$R14" token add --file "$W/tokens" --person owner --role admin | tail -1 >"$W/token.owner"
c=$W/c6
start "$c" "$R14" || die "H6's stand-in: $(tail -2 "$c.err")"
must "$c" "$R14" apply -f "$J/tenants.json" --tenant root
must "$c" "$R14" apply -f "$J/a.json" --tenant a --no-wait
sleep 1
must "$c" "$R14" status
say " born at: $(say "$OUT" | grep -E '^(cluster_version|last)' | tr '\n' ' '); snapshots: $(ls "$c/snap" 2>/dev/null | tr '\n' ' ')"
cp -Rp "$c" "$c.killed" # as a kill -9 would leave it
stop
say " as it stopped clean:"
halted "$c" 1
say " as a kill left it (copied while running):"
rm -f "$c.killed/nextgen.addr"
halted "$c.killed" 2
say " with the database lost and no log snapshot:"
cp -Rp "$c" "$c.lost"
rm -f "$c.lost"/state.db*
FIN=0
halted "$c.lost" 2
if start "$c.lost" "$R13"; then
	nx "$c.lost" "$R13" list volume --tenant a
	say " release 13 serves it: list volume (exit $CODE): $(say "$OUT" | head -3 | tr '\n' '|' | cut -c1-200)"
	nx "$c.lost" "$R13" apply -f "$J/b.json" --tenant b --no-wait
	say " and takes a write (exit $CODE): $(say "$OUT" | tail -1 | cut -c1-160)"
	stop
	if start "$c.lost" "$R14"; then
		must "$c.lost" "$R14" status
		say " the stand-in then opens it: $(say "$OUT" | grep -E '^(cluster_version|last|failed_entries)' | tr '\n' ' ')"
		stop
	else say " THE STAND-IN THEN DOES NOT OPEN IT: exit $CODE: $(tail -2 "$c.lost.err" | cut -c1-300)"; fi
fi
say "== done"
