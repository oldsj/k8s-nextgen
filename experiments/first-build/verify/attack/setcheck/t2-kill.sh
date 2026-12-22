#!/usr/bin/env bash
# t2-kill.sh WORD NTH [SIGNAL]: claim B. With the writer running, a backup is asked for, and the
# agent's main process is sent SIGKILL when the NTH process named WORD (lvcreate: under the
# freeze; restic: after the thaw) appears. Then: is any volume frozen, is a snapshot left, what
# the records and the asking command say, and whether the next run is good.
. /var/tmp/sc/lib.sh
WORD=$1 NTH=${2:-1} SIG=${3:-9}
systemctl is-active -q sc-writer || { wstart; sleep 3; }
: >"$SC/writer.log.mark"
w0=$(wc -l <"$SC/writer.log")
APID=$(systemctl show -p MainPID --value nextgen-agent.service)
J0=$(date '+%F %T')
echo "== kill at $WORD #$NTH (signal $SIG); the agent is process $APID; the writer at $(lastn "$(cpath tasks-db)")"
python3 -I "$SC/watchkill.py" "$APID" "$WORD" "$NTH" "$SIG" >"$SC/kill.out" 2>&1 &
wp=$!
sleep 0.3
"$BIN" backup now tasks-db --tenant "$T" --timeout 90s >"$SC/now-kill.out" 2>&1 </dev/null &
np=$!
wait "$wp"
cat "$SC/kill.out"
kt=$(date +%s.%N)
sleep 0.5
echo "0.5 s after: lvcreate or restic still running: $(pgrep -fa 'lvcreate|restic' | grep -v pgrep | cut -c1-120 | tr '\n' ';')"
frozen
c1=$(lastn "$(cpath tasks-db)"); sleep 1; c2=$(lastn "$(cpath tasks-db)")
echo "the writer went from $c1 to $c2 in 1 s"
sleep 6
echo "the agent's unit: $(systemctl is-active nextgen-agent.service), process $(systemctl show -p MainPID --value nextgen-agent.service)"
echo "snapshots and volumes:"; lvs --noheadings -o lv_name,origin,lv_attr nextgen | sed 's/^/   /'
echo "mounts under the backup base: $(grep -c ' /run/nextgen' /proc/mounts) ; $(grep ngs- /proc/mounts | cut -c1-100)"
echo "journal since the kill:"
journalctl -u nextgen-agent.service -o cat --no-pager --since "$J0" | grep -E 'thaw|frozen|backup|snapshot|killed|status=' | cut -c1-230 | sed 's/^/   /' | head -30
wait "$np"; echo "the asking command exited $?:"; sed 's/^/  | /' "$SC/now-kill.out" | cut -c1-300
echo "stalls of the writer since: $(tail -n +$((w0 + 1)) "$SC/writer.log" | grep '^stall' | tr '\n' ';')"
for v in tasks-db tasks-files; do echo "record $v: newest $(rec $v newest | cut -c1-8) set $(rec $v newest_set | tail -c 9) at $(rec $v newest_at) failures $(rec $v failures) $(rec $v last_error | cut -c1-160)"; done
"$BIN" backup list --tenant "$T" 2>&1 | sed -n '/by backup set/,$p' | head -6 | cut -c1-260
