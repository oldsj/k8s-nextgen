#!/usr/bin/env bash
# Round 1 break 9 on the real node: the process is ready, the agent is killed, the
# process exits while the agent is down. Does the outcome converge on the old report?
set -uo pipefail
export TB_PORT=${TB_PORT:-7495}
. "$(dirname "$0")/lib.sh"
WL=$(cd "$(dirname "$0")" && pwd)/wl
trap 'cleanup_all; real_stop >/dev/null 2>&1' EXIT
fresh; SERVER_FLAGS=--no-restart start_server; real_stop >/dev/null 2>&1; real_agent start | tail -1
"$TB" apply -f $WL/probe.json --request-id warm >/dev/null   # image pulled, so timing is the process's
R=$(curl -s -X POST -H 'X-Actor: owner' -H 'X-Tenant: root/demo' -d "{\"request_id\":\"d1\",\"changeset\":$(cat $WL/dies.json)}" $TB_SERVER/v1/apply)
CS=$(echo "$R" | python3 -c 'import json,sys; print(json.load(sys.stdin)["changeset_id"])')
for i in $(seq 40); do sleep 0.1; s=$(outcome $CS | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["targets"][0].get("detail",""))'); case "$s" in *ready*|*accepts*) break;; esac; done
echo "at ready: $s"; real_agent kill >/dev/null 2>&1; echo "agent killed"
sleep 20; echo "outcome 20 s later: $(outcome $CS | oc)"
"$TB" view workload dies | grep -E '^  now'
real_agent start | tail -1; sleep 6
echo "after the agent returns: $(outcome $CS | oc)"
"$TB" view workload dies | grep -E '^  now|exit'
q "select json_extract(fields,'\$.code'), coalesce(json_extract(fields,'\$.ended_at'),'open') from history where kind='diagnosis' and belongs_to=(select id from objects where kind='workload' and name='dies')"
