#!/bin/bash
# Shared helpers for the attacks on the controller model's slice 4 (plans/controllers.md,
# "Slice 4: the damping rule" and "Build log: slice 4"): the decision budget, the hold, and
# the diagnoses controller's wait for a generation that runs the revision. Source it.
# Needs NEXTGEN (a built nextgen binary at release 4) and W (an empty scratch directory).
# Needs sqlite3. Builds on slice 3's helpers (up, upf, node, kill9, ex, now, mem, rest, fig,
# audit, waitstate, ...), which it does not change.
. "$(dirname "${BASH_SOURCE[0]}")/controllers-slice3-common.sh"
BUDGET=${BUDGET:-20}
REFILL_MS=${REFILL_MS:-30000}
# refill: one refill at the time scale, in ms.
refill() { say $((REFILL_MS / SCALE)); }
notrun() { printf 'NOT RUN: %s\n' "$*"; }
# hexid ID: an identity as the store's tables hold it, in hex.
hexid() { say "$1" | tr -d '-' | tr 'a-f' 'A-F'; }
# stamps ID: every stored decision about the object, in log order: "CONTROLLER-HEX RUNNING-MS".
# Read from the database beside a running or stopped server.
stamps() {
	sqlite3 "file:$D/state.db?mode=ro" "SELECT hex(d.controller), l.running FROM store_decisions d JOIN store_log l ON l.idx = d.log_index WHERE hex(d.target) = '$(hexid "$1")' ORDER BY d.gen, d.log_index;" 2>/dev/null | tr '|' ' '
}
# worst B R-MS: reads stamps; for each controller, the window of its decisions that is worst
# against the bound B + T/R (T the running time from the window's first decision to its
# last). Prints one line per controller: "CONTROLLER (the end of its identity) total N worst n in T ms allowed A
# excess E". Exits 1 if any window holds more than the bound.
worst() {
	awk -v b="$1" -v r="$2" '
		{ c = $1; n[c]++; t[c, n[c]] = $2 }
		END {
			bad = 0
			for (c in n) {
				e = -1000000; wn = 0; wt = 0
				for (i = 1; i <= n[c]; i++) for (j = i; j <= n[c]; j++) {
					cnt = j - i + 1; T = t[c, j] - t[c, i]; a = b + int(T / r)
					if (cnt - a > e) { e = cnt - a; wn = cnt; wt = T; wa = a }
				}
				printf "%s total %d worst %d in %d ms allowed %d excess %d\n", substr(c, 21), n[c], wn, wt, wa, e
				if (e > 0) bad = 1
			}
			exit bad
		}'
}
# cnt ID CONTROLLER: how many decisions the store holds by the controller about the object.
cnt() { nx decisions --from 1.0 --target "$1" --controller "controller:$2" --count; say "$OUT"; }
# holdend NAME: the end of controller NAME's hold in the explain in $OUT, and the ms left:
# "T LEFT", or nothing when its evaluated answer is not a hold.
holdend() { now "$1" | sed -n 's/^held by its decision budget until \([0-9][0-9]*\) ms on the running clock, in \([0-9][0-9]*\) ms .*/\1 \2/p'; }
# clock: the running clock, in ms, at the read point of the explain in $OUT.
clock() { say "$OUT" | sed -n 's/.*the running clock read \([0-9][0-9]*\) ms\.$/\1/p'; }
# wl4 NAME V: a changeset file that puts workload NAME with env V; prints the file.
wl4() {
	local f="$W/wl4-$1-$2.json"
	printf '{"changes": [{"op": "put", "kind": "workload", "name": "%s", "fields": {"image": "docker.io/library/busybox:1.37", "env": {"V": "%s"}}}]}\n' "$1" "$2" >"$f"
	say "$f"
}
c0103() { grep -c 'warning\[C0103\]' "$D.out"; }
