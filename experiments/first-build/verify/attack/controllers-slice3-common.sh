#!/bin/bash
# Shared helpers for the attacks on the controller model's slice 3 (plans/controllers.md,
# "Slice 3: why a controller has not acted" and "Build log: slice 3"): the controllers
# section of `explain --id`. Source it.
# Needs NEXTGEN (a built nextgen binary at release 4) and W (an empty scratch directory).
# Needs sqlite3. Builds on slice 2's helpers (up, upf, node, freeze, thaw, fig, audit, kill9,
# decs, waitconv, ...), which it does not change.
. "$(dirname "${BASH_SOURCE[0]}")/controllers-slice2-common.sh"
# ex ID: explain --id ID as the owner; OUT and CODE as nx.
ex() { nx explain --id "$1"; }
# sect: the controllers section of $OUT.
sect() { say "$OUT" | sed -n '/^    controllers, in the order they run/,$p'; }
# ctl NAME: the lines of $OUT under "controller:NAME" in the controllers section.
ctl() { say "$OUT" | awk -v c="      controller:$1" '$0 == c { on = 1; next } /^      controller:/ { on = 0 } on'; }
# now NAME: what controller NAME's function says now, one line per answer.
now() { ctl "$1" | sed -n 's/^ *evaluated now, not applied: //p'; }
mem() { ctl "$1" | sed -n "s/^ *this run's memory: //p"; }
# seq NAME: the number of controller NAME's last invocation for the object, from memory.
seq_() { ctl "$1" | sed -n 's/.*, as invocation \([0-9][0-9]*\) for this object$/\1/p'; }
rest() { say "$OUT" | grep -E '^      (at rest|not at rest)' | sed 's/^ *//'; }
# answer: the section without the read point, the memory lines and how long is left.
answer() {
	sect | sed 1d | grep -v "this run's memory: " |
		sed -E 's/, (in [0-9]+ ms|[0-9]+ ms ago, so its invocation is due) \(the due time/ (the due time/'
}
# figs: every figure of status that the controllers own, one per line.
figs() {
	nx status
	say "$OUT" | grep -E '^ *(controller_|invoked_|invocations_|feed_|audit_|undeclared_)' | sed 's/^ *//'
}
# waitsnap: the registered due times without how long is left.
waitsnap() { nx waits; say "$OUT" | sed -E 's/, in -?[0-9]+ ms / /' | sort; }
# snap FILE: what an explain must not change, written to FILE.
snap() {
	{
		say "last $(last)"
		nx decisions --from 1.0 --count; say "decisions $OUT"
		figs
		waitsnap
	} >"$1"
}
# tok TENANT PERSON: a token for an admin of one tenant.
tok() { "$NEXTGEN" token add --file "$TOK" --person "$2" --role admin --tenant "$1" | tail -1; }
# crashnode DIR SCRIPT: the fake node with a script (as node, named for reading).
wlenv() { printf '{"op": "put", "kind": "workload", "name": "%s", "fields": {%s, "env": {"V": "%s"}}}' "$1" "$IMG" "$2"; }
