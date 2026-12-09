#!/bin/bash
# Shared helpers for the slice 3 (one declared migration) attacks. Source it.
# Needs NEXTGEN (a built binary) and W (a scratch directory).
set -u
X3=${X3:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/examples/stage3}
: "${NEXTGEN:?give NEXTGEN, a built nextgen binary}"
: "${W:?give W, a scratch directory}"
mkdir -p "$W"
TOK=$W/tokens
PID=""
D=""
OUT=""
CODE=0

say() { printf '%s\n' "$*"; }
note() { printf '  .. %s\n' "$*"; }
bad() { printf 'BROKE: %s\n' "$*"; }
held() { printf 'HELD: %s\n' "$*"; }

tokens() {
	[ -f "$TOK" ] && return 0
	TOKEN_owner=$("$NEXTGEN" token add --file "$TOK" --person owner --role admin | tail -1)
	TOKEN_p3=$("$NEXTGEN" token add --file "$TOK" --person p3 --role admin | tail -1)
	printf 'TOKEN_owner=%s\nTOKEN_p3=%s\n' "$TOKEN_owner" "$TOKEN_p3" >"$W/tokens.env"
}
[ -f "$W/tokens.env" ] && . "$W/tokens.env"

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
# nx ARGS...: as owner against $D
nx() {
	OUT=$(NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
as3() {
	OUT=$(NEXTGEN_TOKEN=$TOKEN_p3 "$NEXTGEN" "$@" --dir "$D" 2>&1)
	CODE=$?
}
field() { nx status --field "$1"; say "$OUT"; }
krev() {
	nx get kind "${1:-ticket}" --tenant "${2:-demo}"
	say "$OUT" | sed -n 's/^  describes  kind revision \([0-9][0-9]*\) (.*$/\1/p'
}
counts() { "$NEXTGEN" debug store --dir "$D" --kind "${1:-ticket}" 2>&1; }
# arm POINT [N]: arm a crash point in the running server (test hooks).
arm() {
	curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $TOKEN_owner" -H 'Content-Type: application/json' \
		--data "{\"point\":\"$1\",\"n\":${2:-1}}" "http://$(cat "$D/nextgen.addr")/v1/test/crash"
}
# drift: reference history rows whose newest row at (src, field, pos) differs from store_refs (slice 2's check).
drift() {
	cd "$D" && sqlite3 "file:state.db?immutable=1" "
	WITH newest AS (SELECT h.* FROM store_ref_history h JOIN (SELECT src, field, pos, max((gen<<40)+idx) m FROM store_ref_history GROUP BY src, field, pos) x
		ON h.src=x.src AND h.field=x.field AND h.pos=x.pos AND (h.gen<<40)+h.idx=x.m)
	SELECT 'history-not-refs', hex(n.src), n.field, n.pos FROM newest n WHERE n.kind IS NOT NULL AND NOT EXISTS
		(SELECT 1 FROM store_refs r WHERE r.src=n.src AND r.field=n.field AND r.pos=n.pos AND r.name IS n.name AND r.target IS n.target AND r.kind IS n.kind)
	UNION ALL SELECT 'refs-not-history', hex(r.src), r.field, r.pos FROM store_refs r WHERE NOT EXISTS
		(SELECT 1 FROM newest n WHERE r.src=n.src AND r.field=n.field AND r.pos=n.pos AND r.name IS n.name AND r.target IS n.target AND n.kind IS NOT NULL);"
}
# copy SRC DST; the base store is made first when a script copies it and it is not there yet.
copy() { if [ "$1" = "$W/base" ] && [ ! -d "$W/base" ]; then base "$W/base" || return 1; fi; rm -rf "$2" "$2.secrets.key"; cp -R "$1" "$2" && cp "$1.secrets.key" "$2.secrets.key"; }

# dumpdb DIR: every table of state.db, rows sorted, read-only.
dumpdb() {
	(
		cd "$1" || exit 1
		for t in $(sqlite3 "file:state.db?immutable=1" "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name"); do
			say "== $t"
			sqlite3 -cmd ".mode quote" "file:state.db?immutable=1" "SELECT * FROM \"$t\"" | LC_ALL=C sort
		done
	)
}

# batch PREFIX COUNT [TEAM]: tickets; size a number as a string, "XL" every 10th.
batch() {
	local i=0 size
	printf '{"changes": ['
	while [ $i -lt "$2" ]; do
		[ $i -gt 0 ] && printf ','
		size=$((i % 8 + 1))
		[ $((i % 10)) = 9 ] && size=XL
		printf '{"op": "put", "kind": "ticket", "name": "%s%d", "fields": {"size": "%s", "team": "%s"}}' "$1" $i "$size" "${3:-t1}"
		i=$((i + 1))
	done
	printf ']}\n'
}

# base DIR: demo, demo/sub, team t1 in demo, 30 tickets in demo (owner), 20 in demo/sub (p3),
# t5 retired and made again, note added (ticket revision 2). Stopped.
base() {
	tokens
	start "$1" || return 1
	sed "s/NAME/demo/" "$X3/tenant.json" >"$W/demo.json"
	sed "s/NAME/sub/" "$X3/tenant.json" >"$W/sub.json"
	nx apply -f "$W/demo.json" --tenant root
	nx apply -f "$W/sub.json" --tenant demo
	nx apply -f "$X3/kind-team.json" --tenant demo
	nx apply -f "$X3/kind-ticket.json" --tenant demo
	printf '{"changes": [{"op": "put", "kind": "team", "name": "t1", "fields": {"lead": "ann"}}]}\n' >"$W/team.json"
	nx apply -f "$W/team.json" --tenant demo
	batch t 30 >"$W/t.json"
	batch s 20 >"$W/s.json"
	nx apply -f "$W/t.json" --tenant demo || return 1
	as3 apply -f "$W/s.json" --tenant demo/sub || return 1
	printf '{"changes": [{"op": "delete", "kind": "ticket", "name": "t5"}]}\n' >"$W/del5.json"
	nx apply -f "$W/del5.json" --tenant demo
	note "delete t5: $OUT"
	printf '{"changes": [{"op": "put", "kind": "ticket", "name": "t5", "fields": {"size": "5", "team": "t1"}}]}\n' >"$W/put5.json"
	nx apply -f "$W/put5.json" --tenant demo
	note "put t5 again: $OUT"
	sed 's/"effect": "live"}]}}]}/"effect": "live"}, {"name": "note", "type": {"base": "string", "max_len": 200}, "default": "", "effect": "live"}]}}]}/' \
		"$X3/kind-ticket.json" >"$W/k2.json"
	nx apply -f "$W/k2.json" --tenant demo
	note "note: $OUT"
	sed -e 's/"size", "type": {"base": "string", "max_len": 16}/"size", "type": {"base": "int"}/' "$W/k2.json" |
		sed 's/}]}}]}$/}], "migration": [{"step": "convert", "field": "size", "fallback": 0}]}}]}/' >"$W/k5.json"
	stop
}
