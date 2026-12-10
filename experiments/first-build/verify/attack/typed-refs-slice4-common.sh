#!/bin/bash
# Shared helpers for the typed references slice 4 attacks (plans/typed-references.md, "Slice 4";
# "What an independent verifier should attack", items 7 and 8). Source it.
# Needs NEXTGEN (a built nextgen binary at release 3, slice 4) and W (an empty scratch directory).
# Builds on the slice 1 and slice 2 helpers (start, stop, nx, js, cs, P, Dl, fake, waitlog, ...).
. "$(dirname "${BASH_SOURCE[0]}")/typed-refs-slice2-common.sh"
FPIDS=""
cleanup4() {
	for p in $FPIDS; do kill -9 "$p" 2>/dev/null; wait "$p" 2>/dev/null; done
	FPIDS=""
	cleanup2
}
trap cleanup4 EXIT

# tokadd NODE: a node token, printed; its line is appended to $TOK.
tokadd() { "$NEXTGEN" token add --file "$TOK" --node "$1" | tail -1; }
tokrm() { "$NEXTGEN" token remove --file "$TOK" --node "$1" >/dev/null 2>&1; }
# actorof NODE: the node actor's identity, from NODE's last line in the token file.
actorof() { grep "\"type\":\"node\",\"name\":\"$1\"" "$TOK" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p' | tail -1; }
# gw NAME NODE ADDRESS: a put of a gateway, as a change.
gw() { P gateway "$1" "{\"node\": \"$2\", \"address\": \"$3\"}"; }
# nodeok NODE TOKEN DIR: the fake node NODE opens a session (welcomed) within 15 s; 0 if so.
nodeok() {
	mkdir -p "$3"
	touch "$3/log"
	local n0
	n0=$(cat "$3/log" 2>/dev/null | wc -l | tr -d ' ')
	"$NEXTGEN" fake run --server "http://$(cat "$D/nextgen.addr")" --node "$1" --token "$2" --dir "$3" --script "" >>"$3/log" 2>&1 &
	local fp=$!
	local i=0 rc=1
	while [ $i -lt 150 ]; do
		if tail -n +$((n0 + 1)) "$3/log" | grep -q '^welcomed'; then rc=0; break; fi
		if tail -n +$((n0 + 1)) "$3/log" | grep -q '^refused'; then rc=1; break; fi
		i=$((i + 1))
		sleep 0.1
	done
	kill -TERM "$fp" 2>/dev/null
	wait "$fp" 2>/dev/null
	return $rc
}
# lastlog NODE DIR: the fake node's last refused or welcomed line.
lastlog() { grep -E '^(welcomed|refused)' "$2/log" | tail -1; }
# restart: stop and start the server on $D; 1 if it did not start.
restart() { stop; start "$D"; }
# nentries: the number of store entries in $D's log (raft's own entries, such as a new term's
# empty entry, are not store entries, though they move `status --field last`). The server
# must be stopped.
nentries() { "$NEXTGEN" log read --dir "$D" --from 1 2>/dev/null | grep -c '"entry":'; }
# lastentry: the last store entry, cut short, for a note. The server must be stopped.
lastentry() { "$NEXTGEN" log read --dir "$D" --from 1 2>/dev/null | grep '"entry":' | tail -1 | cut -c1-400; }
# idle: a restart that should write nothing; 0 if two restarts wrote no store entry.
LASTIDLE=""
idle() {
	local a b
	stop
	a=$(nentries)
	start "$D" || return 2
	stop
	b=$(nentries)
	LASTIDLE=$(lastentry)
	start "$D" || return 2
	[ "$a" = "$b" ] && return 0
	note "a restart wrote $((b - a)) store entries; the last: $LASTIDLE"
	return 1
}
