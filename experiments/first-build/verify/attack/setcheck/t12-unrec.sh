#!/usr/bin/env bash
# t12-unrec.sh DELAY: a backup at the target that the store did not record, made for real: the
# agent is killed DELAY seconds after the first restic of a set's run appears, late enough for
# the orphaned restic to finish before the agent starts again. Then: what `backup list` says of
# it, and whether `volume restore` can choose it, by its identifier or by a time.
. /var/tmp/sc/lib.sh
DELAY=${1:-3.2}
systemctl is-active -q sc-writer || { wstart; sleep 3; }
for lv in $(lvs --noheadings -o lv_name nextgen | grep ngv-aside-); do lvremove -q -y "nextgen/$lv" >/dev/null 2>&1; done
APID=$(systemctl show -p MainPID --value nextgen-agent.service)
J0=$(date '+%F %T')
python3 -I "$SC/watchkill.py" "$APID" restic 2 9 "${WORD2:-snapshots}" >"$SC/unrec-watch.out" 2>&1 &
wp=$!
sleep 0.3
"$BIN" backup now tasks-db --tenant "$T" --timeout 60s >"$SC/now-unrec.out" 2>&1 </dev/null &
np=$!
wait "$wp"
cat "$SC/unrec-watch.out" | cut -c1-200
echo "the agent killed when the listing after the first backup appeared"
wait "$np"; echo "the asking command exited $?:"; grep -vE '^asked for|^its backup set' "$SC/now-unrec.out" | sed 's/\([0-9a-f]\{8\}\)[0-9a-f]\{56\}/\1/g' | cut -c1-260 | sed 's/^/   | /'
sleep 6
echo "the agent's log:"; journalctl -u nextgen-agent.service -o cat --no-pager --since "$J0" | grep -E 'backup run|ended [0-9]+ processes|status=' | cut -c1-230 | sed 's/^/   /' | head -10
echo "backup list, newest first:"
"$BIN" backup list --tenant "$T" 2>&1 </dev/null | sed -n '/by backup set/,$p' | sed -n '2,8p' | sed 's/\([0-9a-f]\{8\}\)[0-9a-f]\{56\}/\1/g' | cut -c1-240 | uniq
"$BIN" backup list --tenant "$T" --all 2>&1 </dev/null | grep 'not recorded' | head -1 >"$SC/unrec.line"
if [ -s "$SC/unrec.line" ]; then
	id=$(grep -oE '(tasks-db|tasks-files) [0-9a-f]{64}' "$SC/unrec.line" | head -1 | awk '{ print $2 }')
	vn=$(grep -oE '(tasks-db|tasks-files) [0-9a-f]{64}' "$SC/unrec.line" | head -1 | awk '{ print $1 }')
	echo "a backup the store did not record: $vn ${id:0:8}"
	echo "\$ nextgen volume restore $vn --only --from ${id:0:12} --plan"
	"$BIN" volume restore "$vn" --only --tenant "$T" --from "${id:0:12}" --plan >"$SC/unrec-plan.out" 2>&1 </dev/null; echo "   exit $?: $(head -2 "$SC/unrec-plan.out" | cut -c1-260)"
	echo "\$ nextgen volume restore tasks-db tasks-files --from now --plan"
	"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$(date -u +%FT%TZ)" --plan 2>&1 </dev/null | grep -E '^  volume |instant|newer' | sed 's/\([0-9a-f]\{8\}\)[0-9a-f]\{56\}/\1/g' | cut -c1-230 | sed 's/^/   /'
else
	echo "no backup is marked as not recorded"
fi
frozen
echo "snapshots left: $(lvs --noheadings -o lv_name nextgen | grep -c ngsnap)"
