#!/bin/bash
# Shared helpers for the typed references slice 1 attacks (plans/typed-references.md,
# "What an independent verifier should attack", items 1 to 4). Source it.
# Needs NEXTGEN (a built binary) and W (an empty scratch directory). Needs sqlite3 and curl.
set -u
: "${NEXTGEN:?give NEXTGEN, a built nextgen binary}"
: "${W:?give W, an empty scratch directory}"
mkdir -p "$W"
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
TOK=$W/tokens
PID=""
D=""
OUT=""
CODE=0
NHELD=0
NBAD=0

say() { printf '%s\n' "$*"; }
note() { printf '  .. %s\n' "$*"; }
bad() { NBAD=$((NBAD + 1)); printf 'DEFEATED: %s\n' "$*"; }
held() { NHELD=$((NHELD + 1)); printf 'HELD: %s\n' "$*"; }
# check NAME COND-EXIT: HELD if the last command (a test) succeeded.
ok() { if [ "$1" = 0 ]; then held "$2"; else bad "$2${3:+: $3}"; fi; }
summary() { say ""; say "== $NHELD held, $NBAD defeated"; }

cleanup() { if [ -n "$PID" ]; then kill -9 "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; fi; }
trap cleanup EXIT

# Tokens: the owner (root admin), and an admin scoped to root/demo.
if [ ! -f "$W/tokens.env" ]; then
	TOKEN_owner=$("$NEXTGEN" token add --file "$TOK" --person owner --role admin | tail -1)
	printf 'TOKEN_owner=%s\n' "$TOKEN_owner" >"$W/tokens.env"
fi
. "$W/tokens.env"

# start DIR [FLAGS...]
start() {
	local dir=$1 i=0
	shift
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 "$NEXTGEN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	D=$dir
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { say "server exited while starting: $(tail -3 "$dir.err")"; PID=""; return 1; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "not ready in 30 s"; return 1; }
		sleep 0.1
	done
}
stop() {
	[ -n "$PID" ] || return 0
	kill -TERM "$PID"
	wait "$PID"
	PID=""
}
# nx ARGS...: as the owner against $D.
nx() {
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
# asT TOKEN ARGS...: as another token.
asT() {
	local t=$1
	shift
	OUT=$(NEXTGEN_TOKEN=$t "$NEXTGEN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
has() { case $OUT in *"$1"*) return 0 ;; esac; return 1; }
last() { nx status --field last; say "$OUT"; }
# ap FILE TENANT: apply; prints the index, or "" when refused.
ap() {
	nx apply -f "$1" --tenant "$2"
	say "$OUT" | sed -n 's/^committed at index //p'
}
# js TENANT JSON: write a changeset to a file and apply it; OUT holds the output, IDX the index.
IDX=""
js() {
	local f
	f=$W/cs.$$.$RANDOM.json
	printf '%s\n' "$2" >"$f"
	nx apply -f "$f" --tenant "$1"
	IDX=$(say "$OUT" | sed -n 's/^committed at index //p')
}
jsplan() {
	local f
	f=$W/cs.$$.$RANDOM.json
	printf '%s\n' "$2" >"$f"
	nx plan -f "$f" --tenant "$1"
}
vol() { js "$1" "{\"changes\": [{\"op\": \"put\", \"kind\": \"volume\", \"name\": \"$2\", \"fields\": {\"class\": \"pinned\", \"size\": \"64Mi\"}}]}"; }
tenant() { js "${2:-root}" "{\"changes\": [{\"op\": \"put\", \"kind\": \"tenant\", \"name\": \"$1\", \"fields\": {\"description\": \"attack\"}}]}"; }
idof() { nx get "$1" "$2" --tenant "$3" --field id; say "$OUT"; }
# refs KIND NAME TENANT [--at I]: the reference lines of get, one per line, trimmed.
refs() {
	nx get "$@"
	say "$OUT" | sed -n '/^  references/,/^  fields/p' | grep -- '->' | sed 's/^ *//'
}
# The store's database, read without a server (the server must be stopped, or read immutable).
q() { sqlite3 "file:$D/state.db?immutable=1" "$1"; }
# drift: reference history rows whose newest row at (src, field, pos) differs from store_refs,
# and store_refs rows the history does not end with (slice 2's check).
drift() {
	q "WITH newest AS (SELECT h.* FROM store_ref_history h JOIN (SELECT src, field, pos, max((gen<<40)+idx) m FROM store_ref_history GROUP BY src, field, pos) x
		ON h.src=x.src AND h.field=x.field AND h.pos=x.pos AND (h.gen<<40)+h.idx=x.m)
	SELECT 'history-not-refs', hex(n.src), n.field, n.pos FROM newest n WHERE n.kind IS NOT NULL AND NOT EXISTS
		(SELECT 1 FROM store_refs r WHERE r.src=n.src AND r.field=n.field AND r.pos=n.pos AND r.name IS n.name AND r.target IS n.target AND r.kind IS n.kind)
	UNION ALL SELECT 'refs-not-history', hex(r.src), r.field, r.pos FROM store_refs r WHERE NOT EXISTS
		(SELECT 1 FROM newest n WHERE r.src=n.src AND r.field=n.field AND r.pos=n.pos AND r.name IS n.name AND r.target IS n.target AND n.kind IS NOT NULL);"
}
# setrows ID: the store_refs rows from an object, "field pos name target-or-null".
setrows() { q "SELECT field, pos, name, coalesce(hex(target),'null') FROM store_refs WHERE hex(src) = upper(replace('$1','-','')) ORDER BY field, pos;"; }
