#!/usr/bin/env bash
# t6-stall.sh STALL_MS TIME_S TIME_R: claim F, the window the builder left open. Run S, a client
# built with a stall injected between its second read and its delete (a build overlay outside
# the tree; the server and the agent are the release's own), restores both volumes to TIME_S.
# Once S says it stalls, run R, the release's own client, restores both to TIME_R. S's delete
# then lands after R's delete, wherever STALL_MS puts it. What then: the exits, what each
# volume was made from, whether the data is that backup's, and what is set aside.
. /var/tmp/sc/lib.sh
MS=$1 TS=$2 TR=$3
wstop
mkdir -p "$SC/stall"
for lv in $(lvs --noheadings -o lv_name nextgen | grep ngv-aside-); do lvremove -q -y "nextgen/$lv" >/dev/null 2>&1; done
ids() { "$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$1" --plan 2>/dev/null </dev/null | sed -n 's/^  volume [a-z-]*: backup \([0-9a-f]*\), taken.*/\1/p' | tr '\n' ' '; }
read -r AS BS <<<"$(ids "$TS")"
read -r AR BR <<<"$(ids "$TR")"
echo "S --from $TS: tasks-db ${AS:0:8}, tasks-files ${BS:0:8} (stalls $MS ms before its delete); R --from $TR: tasks-db ${AR:0:8}, tasks-files ${BR:0:8}"
echo "before: tasks-db is volume $(vid tasks-db), tasks-files $(vid tasks-files); commit $("$BIN" status </dev/null | awk '$1 == "commit" { print $2 }')"
SC_STALL_BEFORE_DELETE_MS=$MS "$SC/nextgen-stall" volume restore tasks-db tasks-files --tenant "$T" --from "$TS" --timeout 75s >"$SC/stall/S" 2>&1 </dev/null &
ps_=$!
end=$((SECONDS + 60))
until grep -q '^sc: this run stalls' "$SC/stall/S"; do [ $SECONDS -lt $end ] || { echo "S never reached its stall:"; cat "$SC/stall/S"; exit 2; }; sleep 0.05; done
"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$TR" --timeout 75s >"$SC/stall/R" 2>&1 </dev/null &
pr=$!
wait "$ps_"; es=$?
wait "$pr"; er=$?
for r in S R; do
	echo "run $r exited $([ $r = S ] && echo $es || echo $er):"
	grep -vE '^    |^  (stops|set aside|room|not brought|volume |one instant|no backup is)|^volume restore in|^if this command' "$SC/stall/$r" | cut -c1-300 | sed "s/^/   $r | /"
done
waitready 120 && echo "both workloads ready" || echo "NOT ready after 120 s: tasks hold $(vf tasks hold) $(vf tasks ready), tasks-db hold $(vf tasks-db hold) $(vf tasks-db ready)"
for v in tasks-db tasks-files; do
	fb=$("$BIN" get volume $v --tenant home --field from_backup 2>/dev/null </dev/null | unq)
	d=unknown
	[ -f "$SC/ref/$fb" ] && { cmp -s "$SC/ref/$fb" "$(cpath $v)" && d="that backup's, byte for byte" || d="NOT that backup's (last $(lastn "$(cpath $v)"), the backup's last $(lastn "$SC/ref/$fb"))"; }
	echo "$v: volume $(vid $v), from_backup ${fb:0:8}, made_from $(rec $v made_from | cut -c1-8); its counters are $d"
done
echo "on the node:"; lvs --noheadings -o lv_name,lv_size nextgen | sed 's/^/   /'
"$BIN" problems 2>&1 </dev/null | head -6 | cut -c1-220
echo "commit $("$BIN" status </dev/null | awk '$1 == "commit" { print $2 }')"
