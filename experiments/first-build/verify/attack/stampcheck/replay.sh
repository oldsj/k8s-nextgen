#!/usr/bin/env bash
# replay.sh OLD_TREE: do the entries an earlier release applied after its log snapshot, replayed
# by this release from that snapshot, give the same database? (plans/release-12.md, "Build log:
# the check of the start that refused, and its fix".)
#
# What it pins: a start that rebuilds from an earlier release's log snapshot trusts that this
# release's applier writes, for the same entries, the rows the earlier release's applier wrote.
# Nothing in the code checks it: it holds because the applier's code is the same in both
# releases. This script checks it from outside.
#
# The steps. The earlier release's binary is built from OLD_TREE, this release's from this tree.
# Under the earlier release, on loopback: a store with tenants, workloads, a kind and a fake node;
# a log snapshot; then, still under the earlier release, more changes of many kinds (tenants, a
# kind and its second revision, objects of it, workloads changed and deleted, a secret, a volume,
# a backup, a second fake node) and a clean stop. Then two copies of the folder: "live", the
# database as the earlier release applied it; and "replayed", with its clean-stop marker removed
# and opened by this release's `debug release-plan`, which opens the store as a server's start
# does and writes no store entry: with no marker, it rebuilds state.db from the earlier release's
# snapshot and applies every entry after it itself, then says what it would finalize. Each
# database is dumped table by table (dump.py) and the two dumps compared. Only store_meta and
# store_stamp may differ: this release appends its own election entry, an empty one, so the
# applied index and term move by one entry and the stamp names this release.
#
#   verify/attack/stampcheck/replay.sh OLD_TREE
#   STAMPCHECK_OLD_TREE=OLD_TREE verify/attack/stampcheck/replay.sh
#   NEXTGEN=/path/to/nextgen verify/attack/stampcheck/replay.sh OLD_TREE   # this release's binary
#
# OLD_TREE is the earlier release's experiments/first-build: its binary is built from it and its
# examples are applied. Needs python3. Works in a fresh folder under TMPDIR, serves on loopback.
# Exit 0 when only store_meta and store_stamp differ, 1 when any other row or the schema
# differs, 2 when it could not make the store.
set -u

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../../.." && pwd)
say() { printf '%s\n' "$*"; }
OLD_TREE=${1:-${STAMPCHECK_OLD_TREE:-}}
if [ -z "$OLD_TREE" ] || [ ! -d "$OLD_TREE/cmd/nextgen" ]; then
	say "usage: verify/attack/stampcheck/replay.sh OLD_TREE (the earlier release's experiments/first-build), or STAMPCHECK_OLD_TREE"
	exit 2
fi
OLD_TREE=$(cd "$OLD_TREE" && pwd)
TMPROOT=${TMPDIR:-/tmp}
TMPROOT=${TMPROOT%/}
WORK=$(mktemp -d "$TMPROOT/replay.XXXXXX") || exit 2
[ -d "$WORK" ] || exit 2
OLD=$WORK/nextgen-old
NEW=${NEXTGEN:-$WORK/nextgen}
PORT=${PORT:-23493}
PID="" FA="" FB=""
cleanup() {
	for p in $PID $FA $FB; do kill -9 "$p" 2>/dev/null; done
	rm -rf "$WORK"
}
trap cleanup EXIT

command -v python3 >/dev/null || {
	say "SKIP no python3"
	exit 0
}
(cd "$OLD_TREE" && nice -n 19 go build -p 2 -o "$OLD" ./cmd/nextgen) || {
	say "FAIL go build of the earlier release in $OLD_TREE"
	exit 2
}
if [ -z "${NEXTGEN:-}" ]; then
	(cd "$ROOT" && nice -n 19 go build -p 2 -o "$NEW" ./cmd/nextgen) || {
		say "FAIL go build"
		exit 2
	}
fi

TOK=$WORK/tokens
TOKEN=$("$OLD" token add --file "$TOK" --person owner --role admin | tail -1)
TOKEN_FA=$("$OLD" token add --file "$TOK" --node fake-a | tail -1)
TOKEN_FB=$("$OLD" token add --file "$TOK" --node fake-b | tail -1)
D=$WORK/old
mkdir -p "$D"
NEXTGEN_TEST_HOOKS=1 "$OLD" server --dir "$D" --tokens "$TOK" --secret-key "$WORK/secrets.key" --listen "127.0.0.1:$PORT" --time-scale 20 >"$WORK/server.out" 2>"$WORK/server.err" &
PID=$!
i=0
while [ ! -f "$D/nextgen.addr" ]; do
	i=$((i + 1))
	if ! kill -0 "$PID" 2>/dev/null || [ $i -gt 300 ]; then
		say "FAIL the earlier release's server did not start: $(tail -2 "$WORK/server.err")"
		exit 2
	fi
	sleep 0.1
done
URL=http://$(cat "$D/nextgen.addr")
bad=0
# nx ARGS: a command of the earlier release's, as the owner, against the store.
nx() {
	NEXTGEN_TOKEN=$TOKEN "$OLD" "$@" --dir "$D" >"$WORK/nx.out" 2>&1 || {
		say "the earlier release refused: $*: $(head -2 "$WORK/nx.out" | tr '\n' ' ')"
		bad=2
	}
}
# named NAME FILE: FILE with NAME in place of the word NAME, as a file under WORK.
named() {
	sed "s/NAME/$1/" "$2" >"$WORK/$1.json"
	say "$WORK/$1.json"
}
put() { # put FILE: FILE as a file under WORK
	cat >"$WORK/$1"
	say "$WORK/$1"
}
EX=$OLD_TREE/examples

# Before the snapshot.
nx apply -f "$(named demo "$EX/stage1/tenant.json")" --tenant root --no-wait
nx apply -f "$(named s1 "$EX/stage2/tenant.json")" --tenant root --no-wait
nx apply -f "$EX/stage1/v1.json" --tenant demo --no-wait
nx apply -f "$EX/stage1/two-workloads.json" --tenant demo --no-wait
nx apply -f "$EX/typed-refs/kind-backup.json" --tenant root --no-wait
NEXTGEN_TOKEN=$TOKEN_FA "$OLD" fake run --server "$URL" --node fake-a --dir "$WORK/fake-a" --script "w4a=ok,api=ok,web=waitfor:api,crash=exit:1,missing=fail" --time-scale 20 >"$WORK/fake-a.log" 2>&1 &
FA=$!
sleep 2
nx apply -f "$EX/stage2/w4a.json" --tenant s1 --no-wait
sleep 3
SNAP=$(NEXTGEN_TOKEN=$TOKEN "$OLD" snapshot --dir "$D" | awk '{print $NF}')

# After the snapshot, still under the earlier release.
nx apply -f "$(named t2 "$EX/stage1/tenant.json")" --tenant root --no-wait
nx apply -f "$(named thing "$EX/stage1/thing.json")" --tenant root --no-wait
nx apply -f "$EX/stage1/v2.json" --tenant demo --no-wait
nx apply -f "$EX/stage1/front.json" --tenant demo --no-wait
nx apply -f "$EX/stage1/back.json" --tenant demo --no-wait
nx apply -f "$EX/stage1/front3.json" --tenant demo --no-wait
nx delete workload v --tenant demo
head -c 18 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$WORK/pw"
nx secret set pgpass "value=@$WORK/pw" --tenant t2
nx apply -f "$EX/typed-refs/pg.json" --tenant t2 --no-wait
nx apply -f "$EX/typed-refs/nightly.json" --tenant t2 --no-wait
nx apply -f "$(put thing-one.json <<'EOF'
{"changes": [{"op": "put", "kind": "thing", "name": "one", "fields": {"note": "made before the kind changed"}}]}
EOF
)" --tenant demo --no-wait
nx apply -f "$(put thing-r2.json <<'EOF'
{"changes": [{"op": "put", "kind": "kind", "name": "thing", "fields": {
  "class": "declared", "fields": [
    {"name": "note", "type": {"base": "string", "max_len": 256}, "effect": "live"},
    {"name": "extra", "type": {"base": "string", "max_len": 64}, "default": "", "effect": "live"}]}}]}
EOF
)" --tenant root --no-wait
nx apply -f "$(put thing-two.json <<'EOF'
{"changes": [{"op": "put", "kind": "thing", "name": "two", "fields": {"note": "made after", "extra": "x"}}, {"op": "put", "kind": "thing", "name": "one", "fields": {"note": "changed after", "extra": "y"}}]}
EOF
)" --tenant demo --no-wait
nx apply -f "$EX/controllers/kind-note.json" --tenant root --no-wait
nx apply -f "$EX/controllers/note.json" --tenant demo --no-wait
nx apply -f "$EX/stage2/s1.json" --tenant s1 --no-wait
NEXTGEN_TOKEN=$TOKEN_FB "$OLD" fake run --server "$URL" --node fake-b --dir "$WORK/fake-b" --script "w4b=ok+die:200ms,flappy=flap:400ms/400ms,page=ok" --time-scale 20 >"$WORK/fake-b.log" 2>&1 &
FB=$!
nx apply -f "$EX/stage2/w4b.json" --tenant s1 --no-wait
nx apply -f "$EX/stage2/flappy.json" --tenant s1 --no-wait
nx apply -f "$EX/stage2/s1-fix.json" --tenant s1 --no-wait
sleep 6
nx delete workload w4b --tenant s1
sleep 2
kill -TERM $FA $FB 2>/dev/null
wait $FA $FB 2>/dev/null
FA="" FB=""
sleep 1
APPLIED=$(NEXTGEN_TOKEN=$TOKEN "$OLD" status --field applied --dir "$D")
CV=$(NEXTGEN_TOKEN=$TOKEN "$OLD" status --field cluster_version --dir "$D")
kill -TERM "$PID"
wait "$PID"
rc=$?
PID=""
if [ $bad != 0 ] || [ $rc != 0 ] || [ ! -f "$D/CLEAN" ]; then
	say "FAIL the earlier release's store was not made: refusals above, or its stop exited $rc$([ -f "$D/CLEAN" ] || echo ' with no clean-stop marker')"
	exit 2
fi
say "the earlier release, at cluster version $CV: its log snapshot at $SNAP, then entries $((SNAP + 1))..$APPLIED applied by it after the snapshot, and a clean stop"

cp -R "$D" "$WORK/live"
cp -R "$D" "$WORK/replayed"
rm "$WORK/replayed/CLEAN"
"$NEW" debug release-plan --dir "$WORK/replayed" >"$WORK/plan.out" 2>"$WORK/plan.err"
rc=$?
grep '^member:' "$WORK/plan.err" | cut -c1-240 | sed 's/^/   /'
if [ $rc != 0 ]; then
	say "FAIL this release's debug release-plan exited $rc: $(grep -v '^raft' "$WORK/plan.err" | tail -2 | tr '\n' ' ')"
	exit 2
fi
grep -q "rebuilding .*: the last stop was not clean" "$WORK/plan.err" || {
	say "FAIL this release did not rebuild from the earlier release's snapshot: $(head -3 "$WORK/plan.err" | tr '\n' ' ')"
	exit 2
}
python3 -I "$HERE/dump.py" "$WORK/live/state.db" "$WORK/live.dump" || exit 2
python3 -I "$HERE/dump.py" "$WORK/replayed/state.db" "$WORK/replayed.dump" || exit 2
meta() { grep -E '^store_(meta|stamp) ' "$1" | tr '\n' ' '; }
say "   applied by the earlier release: $(meta "$WORK/live.dump")"
say "   replayed by this release:       $(meta "$WORK/replayed.dump")"
count() { grep -c "^$1 " "$WORK/live.dump"; }
say "   $(grep -c '^TABLE' "$WORK/live.dump") tables, $(grep -c '^[a-z]' "$WORK/live.dump") rows; changesets $(count store_changesets), decisions $(count store_decisions), kind revisions $(count store_kind_revs), failed entries $(count store_failed_entries)"
diff "$WORK/live.dump" "$WORK/replayed.dump" | grep '^[<>]' | grep -Ev '^[<>] (TABLE )?store_(meta|stamp) ' >"$WORK/differ"
if [ -s "$WORK/differ" ]; then
	head -20 "$WORK/differ" | cut -c1-200 | sed 's/^/   /'
	say "FAIL replay: $(wc -l <"$WORK/differ" | tr -d ' ') lines of the dumps differ outside store_meta and store_stamp, between the earlier release's database and this release's rebuild from its snapshot at $SNAP"
	exit 1
fi
say "PASS replay: this release's rebuild from the earlier release's log snapshot at $SNAP, replaying entries $((SNAP + 1))..$APPLIED, gives the earlier release's database in every table and every row but store_meta and store_stamp"
exit 0
