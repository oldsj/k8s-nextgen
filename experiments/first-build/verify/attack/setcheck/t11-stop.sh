#!/usr/bin/env bash
# t11-stop.sh SECS: claim B, a path with no thaw. The agent's process is stopped (SIGSTOP: it
# hangs, it does not die) when the first snapshot command of a set's run appears, under the
# freeze; SECS later it is continued. While it hangs nothing runs its watchdog or the unit's
# thaw. Are the volumes frozen for the whole of it, and what happens when it goes on?
. /var/tmp/sc/lib.sh
SECS=${1:-15}
systemctl is-active -q sc-writer || { wstart; sleep 2; }
w0=$(wc -l <"$SC/writer.log")
APID=$(systemctl show -p MainPID --value nextgen-agent.service)
J0=$(date '+%F %T')
python3 -I "$SC/watchkill.py" "$APID" lvcreate 1 19 >"$SC/stop.out" 2>&1 &
wp=$!
sleep 0.3
"$BIN" backup now tasks-db --tenant "$T" --timeout 60s >"$SC/now-stop.out" 2>&1 </dev/null &
np=$!
wait "$wp"; cut -c1-160 "$SC/stop.out"
t0=$(date +%s.%N)
sleep 2
c1=$(lastn "$(cpath tasks-db)"); sleep 3; c2=$(lastn "$(cpath tasks-db)")
echo "2 to 5 s after the stop: the writer went from $c1 to $c2; the agent's state: $(ps -o stat= -p "$APID")"
frozen
sleep $((SECS - 10 > 0 ? SECS - 10 : 0))
c3=$(lastn "$(cpath tasks-db)")
echo "$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN { printf "%.1f", b - a }') s after the stop: the writer is at $c3"
kill -CONT "$APID"; echo "the agent continued"
sleep 3
c4=$(lastn "$(cpath tasks-db)"); sleep 1; c5=$(lastn "$(cpath tasks-db)")
echo "after it: the writer went from $c4 to $c5 in 1 s"
frozen
wait "$np"; echo "the asking command exited $?:"; grep -vE '^asked for|^its backup set' "$SC/now-stop.out" | sed 's/\([0-9a-f]\{8\}\)[0-9a-f]\{56\}/\1/g' | cut -c1-330 | sed 's/^/   | /'
echo "the agent's log:"; journalctl -u nextgen-agent.service -o cat --no-pager --since "$J0" | grep -E 'backup run|watchdog|thaw' | cut -c1-330 | sed 's/^/   /' | head -8
echo "the writer's stalls: $(tail -n +$((w0 + 1)) "$SC/writer.log" | grep '^stall' | awk '{ printf "%.1f s; ", $4 }')"
echo "snapshots left: $(lvs --noheadings -o lv_name nextgen | grep -c ngsnap)"
