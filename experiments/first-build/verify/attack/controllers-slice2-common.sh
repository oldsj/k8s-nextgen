#!/bin/bash
# Shared helpers for the attacks on the controller model's slice 2 (plans/controllers.md,
# "Slice 2: the runtime" and "Build log: slice 2"): the runtime that invokes controllers from
# declared reads, reports and due times, the derived order, the cause of a decision and the
# audit scan. Source it.
# Needs NEXTGEN (a built nextgen binary at release 4) and W (an empty scratch directory).
# Needs sqlite3. Builds on slice 1's helpers (up, node, freeze, thaw, state, waitstate,
# waitview, dangling, ...), which it does not change.
. "$(dirname "${BASH_SOURCE[0]}")/controllers-slice1-common.sh"
# fig NAME: one figure of status.
fig() { nx status --field "$1"; say "$OUT"; }
# audit: run the audit scan; OUT and CODE as nx. missed: its C0102 lines.
audit() { nx audit; }
missed() { say "$OUT" | grep -c 'C0102'; }
# upf FAULT DIR [FLAGS...]: a server at the time scale with one controller test fault.
upf() {
	local f=$1 dir=$2 i=0
	shift 2
	mkdir -p "$dir"
	rm -f "$dir/nextgen.addr"
	NEXTGEN_TEST_HOOKS=1 NEXTGEN_TEST_CONTROLLER_FAULT=$f "$NEXTGEN" server --dir "$dir" --tokens "$TOK" --secret-key "$dir.secrets.key" --time-scale "$SCALE" "$@" >>"$dir.out" 2>>"$dir.err" &
	PID=$!
	D=$dir
	while [ ! -f "$dir/nextgen.addr" ]; do
		kill -0 "$PID" 2>/dev/null || { say "server exited while starting: $(tail -3 "$dir.err")"; PID=""; return 1; }
		i=$((i + 1))
		[ $i -gt 300 ] && { say "not ready in 30 s"; return 1; }
		sleep 0.1
	done
}
# kill9: the server dies with no warning.
kill9() { [ -n "$PID" ] || return 0; kill -9 "$PID" 2>/dev/null; wait "$PID" 2>/dev/null; PID=""; }
# decs TENANT: every decision in the tenant with its cause, in log order.
decs() { nx decisions --from 1.0 --tenant "$1" --cause; say "$OUT"; }
# rss: the server's resident memory in MiB.
rss() { ps -o rss= -p "$PID" | awk '{printf "%d", $1 / 1024}'; }
# waitconv NAME TENANT [SECONDS]: wait for a workload's outcome to converge.
waitconv() { waitview "${3:-30}" converged view workload "$1" --tenant "$2" --field outcome.state; }
