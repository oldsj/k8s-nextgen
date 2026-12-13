#!/usr/bin/env bash
# t8-node.sh MODE: the node's edges.
#   reconnect   the agent stopped, `backup now` asked, the agent started 3 s later: is the run
#               still one set, of one instant
#   cprestart   the control plane restarted and `backup now` asked as soon as it answers, while
#               the agent's session may not be back: one set, or two runs alone
#   reboot      `backup now` asked and the node rebooted (systemctl reboot) once restic runs
#   afterboot   after it: nothing frozen, no snapshot left, the records, and the next run
#   full        the volume group filled so that one snapshot fits and two do not; `backup now`
. /var/tmp/sc/lib.sh
MODE=$1
sets() { "$BIN" backup list --tenant "$T" 2>&1 </dev/null | sed -n '/by backup set/,$p' | sed -n "2,${1:-4}p" | cut -c1-250; }
recs() { for v in tasks-db tasks-files; do echo "   record $v: newest $(rec $v newest | cut -c1-8) set $(rec $v newest_set | tail -c 9) at $(rec $v newest_at) failures $(rec $v failures) $(rec $v last_error | cut -c1-200)"; done; }
now() { date -u +%FT%T.%NZ; }
asknow() { # asknow TIMEOUT: one ask of tasks-db, printed; then the data of what it names
	local a rc st ida idb
	a=$(now)
	"$BIN" backup now tasks-db --tenant "$T" --timeout "$1" >"$SC/n.out" 2>&1 </dev/null
	rc=$?
	echo "asked $a, ended $(now), exit $rc"
	grep -vE '^asked for|^its backup set' "$SC/n.out" | cut -c1-280 | sed 's/^/   | /'
	ida=$(sed -n 's/^home\/tasks-db: backup \([0-9a-f]*\) taken.*/\1/p' "$SC/n.out")
	idb=$(sed -n 's/^home\/tasks-files: backup \([0-9a-f]*\) taken.*/\1/p' "$SC/n.out")
	st=$(sed -n 's/^one time: \([^,]*\),.*/\1/p' "$SC/n.out")
	if [ -n "$ida" ] && [ -n "$idb" ] && [ -n "$st" ]; then
		[[ "$st" > "$a" ]] && echo "   the time printed is after the ask" || echo "   BAD: the time printed $st is NOT after the ask $a"
		sleep 1
		fetchcheck "$ida" "$idb" "$st"
	elif [ -n "$ida" ] && [ -n "$idb" ]; then
		echo "   two times printed: fetched and compared against the earlier"
		st=$(sed -n 's/^home\/tasks-db: backup [0-9a-f]* taken \([^ ]*\).*/\1/p' "$SC/n.out")
		sleep 1
		fetchcheck "$ida" "$idb" "$st"
	fi
}
case $MODE in
reconnect)
	systemctl is-active -q sc-writer || { wstart; sleep 2; }
	systemctl stop nextgen-agent.service
	echo "the agent stopped at $(now)"
	(sleep 3; systemctl start nextgen-agent.service; echo "the agent started at $(now)") &
	asknow 90s
	wait
	recs
	jl | grep -E 'backup run .*(started|frozen|nothing was frozen)' | tail -3 | cut -c1-230 | sed 's/^/   /'
	"$BIN" decisions --from 1.0 --target "$(vid tasks-files)" 2>/dev/null </dev/null | grep -E ' orders ' | tail -2 | cut -c1-230 | sed 's/^/   /'
	"$BIN" decisions --from 1.0 --target "$(vid tasks-db)" 2>/dev/null </dev/null | grep -E ' orders ' | tail -2 | cut -c1-230 | sed 's/^/   /'
	;;
cprestart)
	systemctl is-active -q sc-writer || { wstart; sleep 2; }
	systemctl restart nextgen-server.service
	until "$BIN" status >/dev/null 2>&1 </dev/null; do sleep 0.05; done
	echo "the control plane answers again at $(now)"
	asknow 90s
	recs
	jl | grep -E 'backup run .*(started|frozen|nothing was frozen)' | tail -3 | cut -c1-230 | sed 's/^/   /'
	"$BIN" decisions --from 1.0 --target "$(vid tasks-files)" 2>/dev/null </dev/null | grep -E ' orders ' | tail -2 | cut -c1-230 | sed 's/^/   /'
	"$BIN" decisions --from 1.0 --target "$(vid tasks-db)" 2>/dev/null </dev/null | grep -E ' orders ' | tail -2 | cut -c1-230 | sed 's/^/   /'
	echo "sets, newest first:"; sets 3
	;;
reboot)
	systemctl is-active -q sc-writer || { wstart; sleep 2; }
	cat /proc/sys/kernel/random/boot_id >"$SC/boot0"
	recs
	"$BIN" backup now tasks-db --tenant "$T" --timeout 30s >"$SC/n-reboot.out" 2>&1 </dev/null &
	python3 -I "$SC/watchkill.py" 1 restic 1 0
	echo "restic seen at $(now): rebooting"
	sync "$SC/boot0"
	systemctl reboot
	;;
afterboot)
	[ "$(cat /proc/sys/kernel/random/boot_id)" != "$(cat "$SC/boot0")" ] && echo "a new boot" || echo "NOT a new boot"
	end=$((SECONDS + 120)); until "$BIN" status >/dev/null 2>&1 </dev/null; do [ $SECONDS -lt $end ] || break; sleep 2; done
	waitready 240 && echo "both workloads ready" || echo "NOT ready: tasks $(vf tasks ready), tasks-db $(vf tasks-db ready)"
	frozen
	echo "snapshots left: $(lvs --noheadings -o lv_name nextgen | grep -c ngsnap)"
	journalctl -b -u nextgen-agent.service -o cat --no-pager | grep -E 'backup|thaw|frozen' | head -8 | cut -c1-230 | sed 's/^/   /'
	recs
	echo "sets, newest first:"; sets 3
	wstart; sleep 3
	asknow 90s
	;;
full)
	systemctl is-active -q sc-writer || { wstart; sleep 2; }
	for lv in $(lvs --noheadings -o lv_name nextgen | grep ngv-aside-); do lvremove -q -y "nextgen/$lv" >/dev/null 2>&1; done
	free=$(vgs --noheadings --units m -o vg_free nextgen | tr -d ' m' | cut -d. -f1)
	fill=$((free - 150))
	lvcreate -q -y -L "${fill}m" -n sc-filler nextgen >/dev/null 2>&1 && echo "the group had $free MiB free; a filler of $fill MiB leaves $(vgs --noheadings --units m -o vg_free nextgen | tr -d ' ')"
	asknow 60s
	recs
	jl | grep -E 'backup run' | tail -4 | cut -c1-300 | sed 's/^/   /'
	frozen
	echo "sets, newest first:"; sets 3
	"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$(date -u +%FT%TZ)" --plan 2>&1 </dev/null | grep -E '^  volume |instant|newer' | cut -c1-260
	lvremove -q -y nextgen/sc-filler >/dev/null 2>&1 && echo "the filler removed; free $(vgs --noheadings --units m -o vg_free nextgen | tr -d ' ')"
	;;
esac
