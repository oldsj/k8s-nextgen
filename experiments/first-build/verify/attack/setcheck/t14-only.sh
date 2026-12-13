#!/usr/bin/env bash
# t14-only.sh N TIME_SET TIME_ONLY: claims E and F together. N times, at once: run X restores
# both volumes to TIME_SET (its plan says one instant), run Y restores tasks-files alone
# (--only) to TIME_ONLY. Can X end 0 with the two volumes from different instants? What is left
# when one is refused part way, and does X run again finish it?
. /var/tmp/sc/lib.sh
N=$1 TX=$2 TY=$3
wstop
mkdir -p "$SC/only"
fbs() { for v in tasks-db tasks-files; do printf '%s %s; ' "$v" "$("$BIN" get volume $v --tenant home --field from_backup 2>/dev/null </dev/null | unq | cut -c1-8)"; done; }
px=$("$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$TX" --plan 2>/dev/null </dev/null | sed -n 's/^  volume \([a-z-]*\): backup \([0-9a-f]\{8\}\).*/\1 \2;/p' | tr '\n' ' ')
py=$("$BIN" volume restore tasks-files --only --tenant "$T" --from "$TY" --plan 2>/dev/null </dev/null | sed -n 's/^  volume \([a-z-]*\): backup \([0-9a-f]\{8\}\).*/\1 \2;/p' | tr '\n' ' ')
echo "X (both, --from $TX) names: $px   Y (tasks-files --only, --from $TY) names: $py"
for i in $(seq 1 "$N"); do
	for lv in $(lvs --noheadings -o lv_name nextgen | grep ngv-aside-); do lvremove -q -y "nextgen/$lv" >/dev/null 2>&1; done
	ms=$((RANDOM % 200))
	"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$TX" --timeout 70s >"$SC/only/$i-X" 2>&1 </dev/null &
	pxp=$!
	sleep "0.$(printf '%03d' "$ms")"
	"$BIN" volume restore tasks-files --only --tenant "$T" --from "$TY" --timeout 70s >"$SC/only/$i-Y" 2>&1 </dev/null &
	pyp=$!
	wait "$pxp"; ex=$?
	wait "$pyp"; ey=$?
	echo "round $i: Y $ms ms after X; X exit $ex, Y exit $ey; now: $(fbs) tasks hold $(vf tasks hold) $(vf tasks ready), tasks-db hold $(vf tasks-db hold) $(vf tasks-db ready)"
	for r in X Y; do grep -hE '^(held|deleted|declared|lifted)|refused|another run|nothing was written|stay held|wait' "$SC/only/$i-$r" | cut -c1-210 | sed "s/^/     $r | /"; done
	if ! waitready 60; then
		echo "   not ready: X run again:"
		"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$TX" --timeout 100s >"$SC/only/$i-X2" 2>&1 </dev/null; echo "     X again exit $?"
		grep -hE '^(held|deleted|declared|lifted)|refused|another run|nothing was written|stay held' "$SC/only/$i-X2" | cut -c1-210 | sed "s/^/     X2 | /"
		waitready 120 && echo "   ready; now: $(fbs)" || echo "   STILL not ready: $(fbs) tasks $(vf tasks hold), tasks-db $(vf tasks-db hold)"
	fi
done
"$BIN" problems 2>&1 </dev/null | head -4 | cut -c1-200
