#!/bin/bash
# The controller model, slice 4, the cost of the budget's check: decisions a second with
# the check and without it. FLEET workloads are applied in one changeset to a control plane
# with one fake node; each needs one first placement by controller:instances. The rate is
# read from the commit times of those decisions' entries, so no client polls meanwhile.
#
#   NEXTGEN=/path/to/nextgen NEXTGEN_BASE=/path/to/the/binary/before W=/empty/dir bash verify/attack/controllers-slice4-cost.sh
#   FLEET=300 ...
#
# It gives no verdict: one short run of each binary, on a machine that does other work.
. "$(dirname "$0")/controllers-slice4-common.sh"
FLEET=${FLEET:-300}
rate() { # rate TAG DIR
	B=$2
	up "$B" || exit 2
	tenant demo >/dev/null
	node "$B.f" ""
	{
		printf '{"changes": ['
		i=0
		while [ $i -lt "$FLEET" ]; do
			i=$((i + 1))
			[ $i -gt 1 ] && printf ','
			printf '{"op": "put", "kind": "workload", "name": "c%d", "fields": {"image": "docker.io/library/busybox:1.37"}}\n' "$i"
		done
		printf ']}\n'
	} >"$W/cost.json"
	nx apply -f "$W/cost.json" --tenant demo
	[ "$CODE" = 0 ] || { notrun "$1: the changeset of $FLEET workloads was refused: $(say "$OUT" | head -1 | cut -c1-200)"; stopfake; kill9; return; }
	local n=0 got=0
	while [ $n -lt 300 ]; do
		got=$(sqlite3 "file:$D/state.db?mode=ro" "SELECT count(*) FROM store_decisions WHERE reason LIKE '%first placement%';" 2>/dev/null)
		[ "${got:-0}" -ge "$FLEET" ] && break
		n=$((n + 1)); sleep 0.5
	done
	set -- "$1" $(sqlite3 "file:$D/state.db?mode=ro" "SELECT count(*), max(l.time) - min(l.time) FROM store_decisions d JOIN store_log l ON l.idx = d.log_index WHERE d.reason LIKE '%first placement%';" 2>/dev/null | tr '|' ' ')
	note "$1: $2 first placements in $3 ms: $(awk -v n="$2" -v t="$3" 'BEGIN { if (t > 0) printf "%.0f", n * 1000 / t; else printf "?" }') decisions a second; decision_budget_reads $(fig decision_budget_reads); controller_store_reads $(fig controller_store_reads); invoked_instances $(fig invoked_instances)"
	stopfake; kill9
}
rate "with the check" "$W/c1"
if [ -n "${NEXTGEN_BASE:-}" ]; then
	REAL=$NEXTGEN; NEXTGEN=$NEXTGEN_BASE
	rate "the binary before the slice" "$W/c2"
	NEXTGEN=$REAL
	rate "with the check, again" "$W/c3"
else
	notrun "the binary before the slice: give NEXTGEN_BASE"
fi
summary
