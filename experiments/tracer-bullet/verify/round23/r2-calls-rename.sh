#!/usr/bin/env bash
# After a migration renames workload.calls to deps (accepted by the plan), does the
# control plane still know web depends on api? Fake node, port 7497.
set -uo pipefail
export TB_PORT=${TB_PORT:-7497}
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
E=$TBDIR/examples/round2
for mode in calls deps; do
  echo "== $mode"
  cleanup_all; fresh; SERVER_FLAGS=--no-restart start_server; start_fake fake-node "api=needenv:DB_HOST,web=waitfor:api"; sleep 0.5
  if [ $mode = deps ]; then
    python3 - $E/kind-workload-r2-compatible.json > $T/deps.json <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); c=d["changes"][0]
for f in c["fields"]["fields"]:
    if f["name"]=="calls": f["name"]="deps"
c["migration"]={"steps":[{"rename":"calls","to":"deps"}]}
print(json.dumps(d))
PY
    "$TB" apply -f $T/deps.json --request-id kd --tenant root --actor platform | tail -1
  fi
  F=$(cs "{\"changes\":[{\"op\":\"put\",\"kind\":\"workload\",\"name\":\"api\",\"fields\":{\"image\":\"docker.io/library/busybox:1.37\",\"port\":8080}},{\"op\":\"put\",\"kind\":\"workload\",\"name\":\"web\",\"fields\":{\"image\":\"docker.io/library/busybox:1.37\",\"port\":8080,\"ready_within_s\":3,\"$mode\":[\"api\"]}}]}" w)
  "$TB" plan -f $F | grep -E 'W020|references' | head -2
  "$TB" apply -f $F --request-id w1 >/dev/null; sleep 6
  echo "diagnoses: $(q "select w.name||':'||json_extract(d.fields,'\$.code') from objects d join objects w on w.id=d.belongs_to where d.kind='diagnosis'" | tr '\n' ' ')"
  grep -o 'assigned [^ ]* (web[^)]*)' "$RUN/node-fake-node.log" | head -1
  SID=$(q "select json_extract(fields,'\$.session_id') from objects where kind='node'" 2>/dev/null)
  "$TB" view workload web | grep -E '^  now|caused by|peers' | head -3
done
