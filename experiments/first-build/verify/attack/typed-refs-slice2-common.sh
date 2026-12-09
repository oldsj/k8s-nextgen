#!/bin/bash
# Shared helpers for the typed references slice 2 attacks (plans/typed-references.md,
# "Slice 2" and "What an independent verifier should attack"). Source it.
# Needs NEXTGEN (a built nextgen binary at release 3) and W (an empty scratch directory);
# NEXTGEN_R2 (a release 2 binary, commit 1f7aa12) for the cases that compare with it.
# Needs sqlite3. Builds on the slice 1 helpers (start, stop, nx, js, refs, q, drift, ...).
. "$(dirname "${BASH_SOURCE[0]}")/typed-refs-slice1-common.sh"
FPID=""
if [ ! -f "$W/node.env" ]; then
	TOKEN_n1=$("$NEXTGEN" token add --file "$TOK" --node n1 | tail -1)
	printf 'TOKEN_n1=%s\n' "$TOKEN_n1" >"$W/node.env"
fi
. "$W/node.env"
cleanup2() {
	if [ -n "$FPID" ]; then kill -9 "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null; FPID=""; fi
	cleanup
}
trap cleanup2 EXIT

# fake DIR [SCRIPT]: run the fake node n1 against the server in $D; its output is DIR/log.
fake() {
	mkdir -p "$1"
	"${FAKEBIN:-$NEXTGEN}" fake run --server "http://$(cat "$D/nextgen.addr")" --node n1 --token "$TOKEN_n1" --dir "$1" --script "${2:-}" >>"$1/log" 2>&1 &
	FPID=$!
}
stopfake() { [ -n "$FPID" ] || return 0; kill -TERM "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null; FPID=""; }
killfake() { [ -n "$FPID" ] || return 0; kill -9 "$FPID" 2>/dev/null; wait "$FPID" 2>/dev/null; FPID=""; }
# waitlog FILE PATTERN [SECONDS]: wait for a line matching PATTERN; 1 if it never comes.
waitlog() {
	local i=0 n=$((${3:-30} * 10))
	until grep -Eq "$2" "$1" 2>/dev/null; do
		i=$((i + 1))
		[ $i -gt $n ] && return 1
		sleep 0.1
	done
}
# secretset NAME TENANT VALUE
secretset() { OUT=$(printf '%s' "$3" | NEXTGEN_TOKEN=$TOKEN_owner "$NEXTGEN" secret set "$1" --tenant "$2" --dir "$D" 2>&1); CODE=$?; }
P() { printf '{"op": "put", "kind": "%s", "name": "%s", "fields": %s}' "$1" "$2" "$3"; }
Dl() { printf '{"op": "delete", "kind": "%s", "name": "%s"}' "$1" "$2"; }
# cs TENANT CHANGE...: apply one changeset of the changes given; OUT, CODE and IDX as js.
cs() {
	local t=$1
	shift
	local IFS=,
	js "$t" "{\"changes\": [$*]}"
}
csplan() {
	local t=$1
	shift
	local IFS=,
	jsplan "$t" "{\"changes\": [$*]}"
}
V='{"class": "pinned", "size": "64Mi"}'
IMG='"image": "docker.io/library/busybox:1.37"'
# wl MOUNTS SECRETS: a workload's fields, mounts and secrets given as JSON lists.
wl() { printf '{%s, "mounts": %s, "secrets": %s}' "$IMG" "${1:-[]}" "${2:-[]}"; }
m() { printf '{"volume": "%s", "path": "%s"}' "$1" "$2"; }
s() { printf '{"secret": "%s", "field": "value", "path": "%s"}' "$1" "$2"; }
# committed: the last apply committed.
committed() { [ -n "$IDX" ]; }
