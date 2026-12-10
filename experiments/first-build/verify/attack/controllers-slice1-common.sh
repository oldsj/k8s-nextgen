#!/bin/bash
# Shared helpers for the attacks on the controller model's slice 1 (plans/controllers.md,
# "Slice 1" and "Build log: slice 1"): a retirement that completes for every kind, and a
# retiring object that keeps its references until its tombstone. Source it.
# Needs NEXTGEN (a built nextgen binary at release 4) and W (an empty scratch directory).
# Needs sqlite3. Builds on the typed references helpers (start, stop, nx, cs, q, held, bad).
. "$(dirname "${BASH_SOURCE[0]}")/typed-refs-slice2-common.sh"
SCALE=${SCALE:-10}
# up DIR [FLAGS...]: a server at the time scale.
up() { local d=$1; shift; start "$d" --time-scale "$SCALE" "$@"; }
# node DIR [SCRIPT]: the fake node n1 at the time scale, against the server in $D.
node() {
	mkdir -p "$1"
	"$NEXTGEN" fake run --server "http://$(cat "$D/nextgen.addr")" --node n1 --token "$TOKEN_n1" --dir "$1" --script "${2:-}" --time-scale "$SCALE" >>"$1/log" 2>&1 &
	FPID=$!
}
# freeze and thaw: the node reports nothing, then continues (as stage 2's step 7 does).
freeze() { kill -STOP "$FPID"; }
thaw() { kill -CONT "$FPID"; }
stopfake() { [ -n "$FPID" ] || return 0; kill -CONT "$FPID" 2>/dev/null; kill -TERM "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null; FPID=""; }
state() { nx get --id "$1" --field state; say "$OUT"; }
# waitstate ID WANT [SECONDS]: 1 if the object does not read WANT in time.
waitstate() {
	local i=0 n=$((${3:-30} * 5))
	until [ "$(state "$1")" = "$2" ]; do
		i=$((i + 1))
		[ $i -gt $n ] && return 1
		sleep 0.2
	done
}
waitview() { # waitview SECONDS WANT ARGS...
	local n=$(($1 * 5)) want=$2
	shift 2
	until nx "$@" && [ "$OUT" = "$want" ]; do
		n=$((n - 1))
		[ $n -le 0 ] && return 1
		sleep 0.2
	done
}
changeset() { say "$OUT" | sed -n 's/^changeset \([^,]*\),.*/\1/p'; }
outcome() { nx explain --changeset "$1" --field outcome; say "$OUT"; }
# uuid HEX: 32 hex digits as an identity is printed.
uuid() { say "$1" | tr 'A-F' 'a-f' | sed -E 's/^(.{8})(.{4})(.{4})(.{4})(.{12})$/\1-\2-\3-\4-\5/'; }
# dangling: every stored reference whose target is not live or retiring, or whose holder is
# retired, one per line: "SRC(state) field pos -> TARGET(state)". Empty when the invariant
# holds: no live or retiring object's reference names a tombstoned object, and a retired
# object holds none. Reads the database beside a running server, then asks the server, then
# reads the row again: the three reads are not one snapshot.
dangling() {
	local src field pos tgt ss ts still
	sqlite3 "file:$D/state.db?mode=ro" "SELECT hex(src), field, pos, hex(target) FROM store_refs WHERE target IS NOT NULL AND obligation = 1;" 2>/dev/null |
		while IFS='|' read -r src field pos tgt; do
			ss=$(state "$(uuid "$src")")
			ts=$(state "$(uuid "$tgt")")
			case "$ss/$ts" in live/live | live/retiring | retiring/live | retiring/retiring) ;;
			*)
				# The rows were read before the states. A state only moves forward, so the
				# row is a violation only if it is still stored after the states were read.
				still=$(sqlite3 "file:$D/state.db?mode=ro" "SELECT count(*) FROM store_refs WHERE hex(src) = '$src' AND field = $field AND pos = $pos AND hex(target) = '$tgt';" 2>/dev/null)
				[ "$still" = 1 ] && say "$(uuid "$src")($ss) field $field pos $pos -> $(uuid "$tgt")($ts)"
				;;
			esac
		done
}
# nodangle WHAT: HELD if no dangling reference is stored now.
nodangle() {
	local d
	d=$(dangling)
	if [ -z "$d" ]; then held "$1: no stored reference names a tombstoned object"; else bad "$1: a dangling reference: $d"; fi
}
conf() { OUT=$("$NEXTGEN" debug conformance 2>&1); CODE=$?; }
