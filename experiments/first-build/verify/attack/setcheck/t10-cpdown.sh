#!/usr/bin/env bash
# t10-cpdown.sh SECS: claim A at a control plane restart. With the set's period at 1m and the
# writer running, the server is stopped for SECS (over a period, so a backup is due when it
# comes back), then started. Is the first run after it one set, or each volume alone?
. /var/tmp/sc/lib.sh
SECS=${1:-75}
systemctl is-active -q sc-writer || { wstart; sleep 2; }
c0=$("$BIN" status </dev/null | awk '$1 == "commit" { print $2 }')
"$BIN" view volume tasks-db --tenant "$T" </dev/null | grep -E '^  (backup|newest|next)' | cut -c1-200
systemctl stop nextgen-server.service
echo "the server stopped at $(date -u +%T), for $SECS s"
sleep "$SECS"
J0=$(date '+%F %T')
systemctl start nextgen-server.service
echo "the server started at $(date -u +%T.%N)"
sleep 25
echo "the server's log:"
journalctl -u nextgen-server.service -o short-precise --no-pager --since "$J0" | grep -E 'listening on|session .* opened' | cut -c8-200 | sed 's/^/   /'
echo "the agent's log:"
journalctl -u nextgen-agent.service -o short-precise --no-pager --since "$J0" | grep -E 'welcomed|backup run .*(started|frozen|done|failed)' | cut -c8-250 | sed 's/^/   /' | head -10
echo "decisions of controller:backups since commit $c0:"
for v in tasks-db tasks-files; do "$BIN" decisions --from "1.$c0" --target "$(vid $v)" 2>/dev/null </dev/null | grep -E 'controller:backups.* orders ' | cut -c1-200 | sed 's/^/   /'; done
echo "newest first:"
"$BIN" backup list --tenant "$T" 2>&1 </dev/null | sed -n '/by backup set/,$p' | sed -n '2,6p' | sed 's/\([0-9a-f]\{8\}\)[0-9a-f]\{56\}/\1/g' | cut -c1-120 | uniq
for v in tasks-db tasks-files; do "$BIN" view volume $v --tenant "$T" </dev/null | grep -E '^  newest' | sed 's/\([0-9a-f]\{8\}\)[0-9a-f]\{56\}/\1/g' | cut -c1-200 | sed "s/^/   $v:/"; done
"$BIN" volume restore tasks-db tasks-files --tenant "$T" --from "$(date -u +%FT%TZ)" --plan 2>&1 </dev/null | grep -E '^  volume |instant|newer' | sed 's/\([0-9a-f]\{8\}\)[0-9a-f]\{56\}/\1/g' | cut -c1-230
