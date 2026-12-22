#!/usr/bin/env bash
# second-start.sh: after a refused rebuild, does the next start of the same folder give the
# same answer, and does a refusal leave the folder as it was? (plans/release-12.md, "Build log:
# the standing install's raise, and the start that refused": "The same folder gets the same
# answer"; and "Build log: the check of the start that refused, and its fix".)
#
# The case: a store whose newest log snapshot's copy carries a stamp one release BELOW the
# copy's own cluster version, which the stamp rule refuses. The copy is made from this release's
# own store by editing it with sqlite3 (cluster version one below this release, stamp two below)
# and writing its new SHA-256 into the snapshot's metadata, so only the two numbers differ from
# what the member published. Three folders are made from that store:
#
#   lost     state.db removed: every start rebuilds from the snapshot, and must refuse it
#   kept     state.db, -wal and -shm as the kill left them: under rebuild (the default) a start
#            does not trust them after an unclean stop, so it must refuse the snapshot and leave
#            them; under full, quick and off it checks their pages and serves from them
#   copied   state.db is the refused copy, in WAL mode, as a refused start of c9af06e left it:
#            under full, quick and off a start reads it directly and must refuse it by the same
#            rule as the snapshot's, then refuse the snapshot
#
# Each folder is started three times under each database check. Every start must give the answer
# its case wants, and after each refusal every file in the folder must hash as before the first,
# but state.db-shm, which holds no data (sums, below).
#
#   verify/attack/stampcheck/second-start.sh             # builds the tree's binary
#   NEXTGEN=/path/to/nextgen verify/attack/stampcheck/second-start.sh
#   verify/attack/stampcheck/second-start.sh below5      # the copy below cluster version 5
#
# With below5 the copy is edited to cluster version 4 and its stamp table dropped, as a store
# written before stamps were kept, and only lost and kept are started: a state.db at cluster
# version 4 is refused by the store's own rule for stores below 5, which is not this question.
# On c9af06e the lost folder's first start refused the snapshot and the second the store below
# 5, after writing the copy in place: two answers to one folder.
#
# Needs sqlite3 and python3. It works in a fresh folder under TMPDIR and serves on loopback.
# Exit 0 when every case passes, 1 when one fails.
#
# What it showed on c9af06e (the checker's script, the lost folder alone): under --db-check
# rebuild the three starts refuse alike. Under full, quick and off the first start refuses and
# leaves the refused copy in place as state.db; the second start opens that file directly, where
# the release test had no floor (member.stampProblem), and goes on from it.
set -u

CASE=${1:-earlier}
case $CASE in
earlier | below5) ;;
*)
	printf 'usage: second-start.sh [below5]\n' >&2
	exit 2
	;;
esac
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/stampcheck.XXXXXX") || exit 1
[ -d "$WORK" ] || exit 1
BIN=${NEXTGEN:-$WORK/nextgen}
PORT=${PORT:-23490}
PID=""
say() { printf '%s\n' "$*"; }
cleanup() {
	[ -n "$PID" ] && kill -9 "$PID" 2>/dev/null
	rm -rf "$WORK"
}
trap cleanup EXIT

if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$BIN" ./cmd/nextgen) || {
		say "FAIL go build"
		exit 1
	}
fi
for t in sqlite3 python3; do
	command -v $t >/dev/null || {
		say "SKIP no $t"
		exit 0
	}
done

TOK=$WORK/tokens
TOKEN=$("$BIN" token add --file "$TOK" --person owner --role admin | tail -1)
# start DIR [FLAGS]: 0 when it serves, 1 when it exited
start() {
	local dir=$1 i=0
	shift
	rm -f "$dir/nextgen.addr"
	"$BIN" server --dir "$dir" --tokens "$TOK" --secret-key "$WORK/secrets.key" --listen "127.0.0.1:$PORT" "$@" >"$dir.out" 2>"$dir.err" &
	PID=$!
	while [ ! -f "$dir/nextgen.addr" ]; do
		if ! kill -0 "$PID" 2>/dev/null; then
			wait "$PID"
			PID=""
			return 1
		fi
		i=$((i + 1))
		[ $i -gt 300 ] && return 1
		sleep 0.1
	done
	return 0
}
kill9() {
	kill -9 "$PID" 2>/dev/null
	wait "$PID" 2>/dev/null
	PID=""
}
tenant() {
	say "{\"changes\": [{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$1\", \"fields\": {\"description\": \"second-start.sh\"}}]}" >"$WORK/$1.json"
	NEXTGEN_TOKEN=$TOKEN "$BIN" apply -f "$WORK/$1.json" --tenant root --no-wait --dir "$D" >/dev/null || say "apply $1 failed"
}
# sums DIR: every file under DIR, its path and the start of its SHA-256, one a line, sorted,
# but state.db-shm: SQLite's shared-memory index of the write-ahead log, which every reader of
# a non-empty state.db-wal writes, the store's own look before it opens included
# (store.refuseNewer), and which holds no data.
sums() {
	python3 -I - "$1" <<'EOF'
import hashlib, os, sys
top = sys.argv[1]
for d, _, fs in sorted(os.walk(top)):
    for f in sorted(fs):
        p = os.path.join(d, f)
        r = os.path.relpath(p, top)
        if r != "state.db-shm":
            print(r, hashlib.sha256(open(p, "rb").read()).hexdigest()[:16])
EOF
}

# The store: a tenant, a log snapshot, two more tenants, then SIGKILL.
D=$WORK/base
mkdir -p "$D"
start "$D" || {
	say "FAIL the server did not start: $(tail -2 "$D.err")"
	exit 1
}
tenant before
SNAP=$(NEXTGEN_TOKEN=$TOKEN "$BIN" snapshot --dir "$D" | awk '{print $NF}')
tenant after1
tenant after2
CV=$(NEXTGEN_TOKEN=$TOKEN "$BIN" status --field cluster_version --dir "$D")
kill9
DATA=$(ls "$D"/snap/*.data | tail -1)
if [ "$CASE" = below5 ]; then
	EDIT="UPDATE store_info SET cluster_version = 4; DROP TABLE store_stamp;"
	WHAT="cluster version 4, with no stamp table"
else
	EDIT="UPDATE store_info SET cluster_version = $((CV - 1)); UPDATE store_stamp SET release = $((CV - 2));"
	WHAT="cluster version $((CV - 1)), stamped release $((CV - 2))"
fi
sqlite3 "$DATA" "$EDIT" || exit 1
python3 -I - "$D/snap" <<'EOF' || exit 1
import sys, os, hashlib, struct, json, glob
def crc32c(data):
    table = []
    for i in range(256):
        c = i
        for _ in range(8):
            c = (c >> 1) ^ 0x82F63B78 if c & 1 else c >> 1
        table.append(c)
    crc = 0xFFFFFFFF
    for b in data:
        crc = table[(crc ^ b) & 0xFF] ^ (crc >> 8)
    return crc ^ 0xFFFFFFFF
def varint(n):
    out = bytearray()
    while True:
        b, n = n & 0x7F, n >> 7
        out.append(b | 0x80 if n else b)
        if not n:
            return bytes(out)
snap = sorted(glob.glob(os.path.join(sys.argv[1], "*.snap")))[-1]
raw = open(snap, "rb").read()
ver, blen, crc = struct.unpack("<III", raw[8:20])
body = raw[20:20 + blen]
assert crc32c(body) == crc and body[0] == 0x0A
n, i, shift = 0, 1, 0
while True:
    c = body[i]; i += 1
    n |= (c & 0x7F) << shift; shift += 7
    if not c & 0x80:
        break
desc = json.loads(body[i:i + n])
data = open(os.path.join(sys.argv[1], desc["file"]), "rb").read()
desc["size"], desc["sha256"] = len(data), hashlib.sha256(data).hexdigest()
dj = json.dumps(desc, separators=(",", ":")).encode()
nb = b"\x0a" + varint(len(dj)) + dj + body[i + n:]
open(snap, "wb").write(raw[:8] + struct.pack("<III", ver, len(nb), crc32c(nb)) + nb)
EOF
# The three folders. kept is the store as the kill left it, its snapshot edited; lost has no
# state.db; copied has the edited copy as state.db, turned to WAL mode by sqlite3 as the old
# member's read-write open of it did.
rm -f "$D/nextgen.addr"
mv "$D" "$WORK/kept"
cp -R "$WORK/kept" "$WORK/lost"
rm -f "$WORK/lost/state.db" "$WORK/lost/state.db-wal" "$WORK/lost/state.db-shm"
cp -R "$WORK/lost" "$WORK/copied"
cp "$(ls "$WORK/copied"/snap/*.data | tail -1)" "$WORK/copied/state.db"
sqlite3 "$WORK/copied/state.db" "PRAGMA journal_mode = WAL;" >/dev/null || exit 1
say "the store: release $CV; its log snapshot at $SNAP now reads $WHAT"

bad=0
# check FOLDER MODE WANT: three starts of a copy of FOLDER under MODE, each answering WANT, and
# each refusal leaving every file of the folder as it was before the first start.
check() {
	local base=$1 mode=$2 want=$3 n a answers="" changed=""
	D=$WORK/$base-$mode
	cp -R "$WORK/$base" "$D"
	sums "$D" >"$D.before"
	for n in 1 2 3; do
		if start "$D" --db-check "$mode"; then
			a=serves
			kill9
		elif grep -q "refusing to start: the log snapshot at $SNAP was not written by this release's applier" "$D.err"; then
			a=refused-the-snapshot
			sums "$D" >"$D.after"
			if [ -z "$changed" ] && ! cmp -s "$D.before" "$D.after"; then
				changed="after start $n: $(diff "$D.before" "$D.after" | grep '^[<>]' | awk '{print $2}' | sort -u | tr '\n' ' ')"
			fi
		else
			a="exited:$(grep -v '^raft' "$D.err" | tail -1 | cut -c1-160)"
		fi
		answers="$answers$a|"
	done
	if [ "$answers" != "$want|$want|$want|" ]; then
		say "FAIL $base --db-check $mode: three starts of the same folder: $answers want $want"
		bad=1
	elif [ -n "$changed" ]; then
		say "FAIL $base --db-check $mode: three starts, one answer: $want, but a refusal changed files in the folder, $changed"
		bad=1
	elif [ "$want" = serves ]; then
		say "PASS $base --db-check $mode: three starts, one answer: $want"
	else
		say "PASS $base --db-check $mode: three starts, one answer: $want, and every file in the folder as it was"
	fi
}
for mode in rebuild full quick off; do
	check lost "$mode" refused-the-snapshot
done
check kept rebuild refused-the-snapshot
for mode in full quick off; do
	check kept "$mode" serves
done
if [ "$CASE" != below5 ]; then
	for mode in rebuild full quick off; do
		check copied "$mode" refused-the-snapshot
	done
fi
exit $bad
