#!/usr/bin/env bash
# Round 1 break 11 after a control-plane restart: replaced sessions are remembered in memory only.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
X=$TBDIR/examples
fresh; start_server
reg() { curl -s -w ' HTTP%{http_code}' -X POST -d "{\"node_name\":\"$1\",\"session_id\":\"$2\"}" $TB_SERVER/v1/node/register; echo; }
NID=$(curl -s -X POST -d '{"node_name":"n1","session_id":"S1"}' $TB_SERVER/v1/node/register | python3 -c 'import json,sys;print(json.load(sys.stdin)["node_id"])')
"$TB" apply -f $X/slow.json --request-id z-1 --no-wait >/dev/null; sleep 2
I=$(q "select id from objects where kind='instance' and retired=0")
rep() { curl -s -X POST -d "{\"node_id\":\"$NID\",\"session_id\":\"$1\",\"seq\":$2,\"observations\":[{\"instance_id\":\"$I\",\"placement_generation\":1,\"state\":\"$3\",\"started_at\":\"$(date -u -v-30S +%FT%TZ)\",\"exit_code\":1,\"ready\":true,\"readiness\":{\"ready\":true,\"last_probe_at\":\"$(date -u +%FT%TZ)\"},\"last_output\":[\"$4\"]}]}" $TB_SERVER/v1/node/reports; echo; }
echo -n "S2 replaces S1: "; reg n1 S2
for i in 1 2 3; do rep S2 $i running "S2 running" >/dev/null; sleep 1; done
"$TB" view workload slow | grep -E '^  now'
echo -n "S1 tries again (refused while the server is up): "; reg n1 S1
echo "-- kill -9 and restart the control plane; the zombie S1 registers before S2 does"
kill9_server; start_server
echo -n "S1 registers: "; reg n1 S1
echo -n "S1 reports exited: "; rep S1 4 exited "FROM THE ZOMBIE SESSION"
sleep 3
echo "-- 3 s later, before S2 comes back:"
"$TB" view workload slow | grep -E 'observed|now|diagnosis'
q "select log_index, kind, json_extract(fields,'\$.code'), json_extract(fields,'\$.state'), json_extract(fields,'\$.failures') from history where kind in ('diagnosis','outcome','instance') order by log_index"
echo -n "S2 registers: "; reg n1 S2
grep -E 'health|scheduler' "$RUN/server.log" | tail -4
