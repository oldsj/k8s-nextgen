#!/usr/bin/env bash
# Break attempts on the fake node (scenario name as $1, or all).
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
build >/dev/null || exit 1
X=$TBDIR/examples
T=$(mktemp -d)
cs() { echo "$1" > "$T/c.json"; echo "$T/c.json"; }
oc() { python3 -c 'import json,sys; d=json.load(sys.stdin); print(" done:", d["done"], [(t["name"], t["state"], t.get("detail") or t.get("superseded_by")) for t in d["targets"]])'; }

converge_kill() {
  echo "== kill -9 during convergence (after running is reported, before the 3 s rule)"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  "$TB" apply -f $X/hello.json --request-id k-1 --no-wait
  sleep 1.2; kill9_server; echo "killed at +1.2 s; outcome row state: $(q "select json_extract(fields,'\$.state') from objects where kind='outcome'")"
  start_server; "$TB" apply -f $X/hello.json --request-id k-1
  outcome cs_2 15 | oc
  echo "changesets: $(q 'select count(*) from changesets') workloads: $(q "select count(*) from objects where kind='workload'") outcomes: $(q "select count(*) from objects where kind='outcome'")"
  cleanup_all
}

disconnect() {
  echo "== client gives up mid-apply (curl -m 1 to 12 ms), 200 times with new request IDs"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  for i in $(seq 200); do
    sed "s/\"hello\"/\"h$i\"/" $X/hello.json > "$T/h$i.json"
    curl -s -m $(python3 -c "import random;print(round(random.uniform(0.001,0.012),4))") -o /dev/null -X POST -d "{\"request_id\":\"d-$i\",\"changeset\":$(cat $T/h$i.json)}" $TB_SERVER/v1/apply
  done
  sleep 2
  echo "changesets committed: $(( $(q 'select count(*) from changesets') - 1 ))"
  echo "changesets with no outcome: $(q "select count(*) from changesets c where c.id<>'cs_1' and not exists (select 1 from objects o where o.kind='outcome' and json_extract(o.fields,'\$.changeset_id')=c.id)")"
  grep -c 'not applied' "$RUN/server.log" | sed 's/^/server log "not applied" lines: /'
  echo "-- retry each with the same ID: replayed or new?"
  for i in $(seq 200); do curl -s -X POST -d "{\"request_id\":\"d-$i\",\"changeset\":$(cat $T/h$i.json)}" $TB_SERVER/v1/apply; echo; done | python3 -c '
import json,sys,collections
c=collections.Counter(json.loads(l).get("replayed") for l in sys.stdin if l.strip()); print(" replayed:", c[True], " new:", c[False])'
  echo "changesets with no outcome after retries: $(q "select count(*) from changesets c where c.id<>'cs_1' and not exists (select 1 from objects o where o.kind='outcome' and json_extract(o.fields,'\$.changeset_id')=c.id)")"
  cleanup_all
}

same_id() {
  echo "== same request ID, different content / different actor / same meaning spelled differently"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  apply_raw r-1 $X/hello.json
  apply_raw r-1 $X/hello-v2.json
  apply_raw r-1 $X/hello.json alice
  apply_raw r-1 "$(cs '{"changes":[{"kind":"workload","op":"put","name":"hello","fields":{"port":8080,"command":["sh","-c","echo hello from $(uname -sr); exec sleep 86400"],"image":"docker.io/library/busybox:1.37"}}]}')"
  apply_raw r-1 "$(cs '{"changes":[{"op":"put","kind":"workload","name":"hello","fields":{"image":"docker.io/library/busybox:1.37","command":["sh","-c","echo hello from $(uname -sr); exec sleep 86400"],"port":8080,"isolation":"sandbox"}}]}')"
  echo "rows: changesets $(q 'select count(*) from changesets'), hello workloads $(q "select count(*) from objects where kind='workload' and name='hello'")"
  cleanup_all
}

concurrent() {
  echo "== two applies at once for the same name (different IDs), and the same ID twice at once"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  apply_raw c-1 $X/hello.json > $T/a & P1=$!; apply_raw c-2 $X/hello-v2.json > $T/b & P2=$!; wait $P1 $P2
  cat $T/a $T/b
  apply_raw c-3 $X/slow.json > $T/a & P1=$!; apply_raw c-3 $X/slow.json > $T/b & P2=$!; wait $P1 $P2; cat $T/a $T/b
  echo "hello rows: $(q "select id, revision, retired from objects where kind='workload' and name='hello'")  slow rows: $(q "select count(*) from objects where kind='workload' and name='slow'")"
  sleep 5; for c in cs_2 cs_3; do outcome $c | oc; done
  "$TB" view workload hello
  cleanup_all
}

refs() {
  echo "== reference to a workload that does not exist, then create it, then delete the target"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  F=$(cs '{"changes":[{"op":"put","kind":"workload","name":"web","fields":{"image":"docker.io/library/busybox:1.37","calls":["api"]}}]}')
  "$TB" plan -f $F; apply_raw f-1 $F
  echo "refs: $(q 'select from_id, path, target_name, coalesce(target_id,"NULL") from refs')"
  apply_raw f-2 "$(cs '{"changes":[{"op":"put","kind":"workload","name":"api","fields":{"image":"docker.io/library/busybox:1.37"}}]}')"
  echo "refs after api created: $(q 'select path, target_name, coalesce(target_id,"NULL") from refs')"
  echo "-- delete api (still called by web):"; "$TB" delete workload api --request-id f-3
  echo "-- delete web and api together:"; apply_raw f-4 "$(cs '{"changes":[{"op":"delete","kind":"workload","name":"web"},{"op":"delete","kind":"workload","name":"api"}]}')"
  echo "-- web calls a name in another tenant? put web2 calling api in tenant root/other:"
  curl -s -X POST -H 'X-Tenant: root/other' -d '{"request_id":"f-5","changeset":{"changes":[{"op":"put","kind":"workload","name":"api","fields":{"image":"x"}}]}}' $TB_SERVER/v1/apply; echo
  apply_raw f-6 "$(cs '{"changes":[{"op":"put","kind":"workload","name":"web2","fields":{"image":"docker.io/library/busybox:1.37","calls":["api"]}}]}')"
  echo "refs: $(q 'select path, target_name, coalesce(target_id,"NULL") from refs')"
  cleanup_all
}

malformed() {
  echo "== malformed changesets"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  for body in 'not json' '{"changes":null}' '{"changes":[{"op":"put","kind":"placement","name":"x","fields":{}}]}' \
     '{"changes":[{"op":"zap","kind":"workload","name":"x","fields":{"image":"a"}}]}' \
     '{"changes":[{"op":"put","kind":"workload","name":"","fields":{"image":"a"}}]}' \
     '{"changes":[{"op":"put","kind":"workload","name":"../../x y","fields":{"image":"a","command":"notalist"}}]}' \
     '{"changes":[{"op":"put","kind":"workload","name":"bigport","fields":{"image":"a","port":70000}}]}' \
     '{"changes":[{"op":"put","kind":"kind","name":"evil","fields":{}}]}'; do
    echo "-- $body"; curl -s -w ' HTTP%{http_code}\n' -X POST -d "{\"request_id\":\"m-$RANDOM\",\"changeset\":$body}" $TB_SERVER/v1/apply
  done
  echo "-- put the same name twice in one changeset:"
  apply_raw m-dup "$(cs '{"changes":[{"op":"put","kind":"workload","name":"dup","fields":{"image":"a"}},{"op":"put","kind":"workload","name":"dup","fields":{"image":"b"}}]}')"
  sleep 1; echo "server alive? $(kill -0 $SERVER_PID 2>/dev/null && echo yes || echo NO)"; tail -2 "$RUN/server.log"
  echo "-- restart the server on the same files:"; SERVER_PID=""; start_server && echo restarted || { echo "RESTART FAILED"; tail -3 "$RUN/server.log"; }
  cleanup_all
}

two_agents() {
  echo "== a second node registers with the same node name"
  fresh; start_server; start_fake fake-node ""; A=$NODE_PID; sleep 0.5
  "$TB" apply -f $X/hello.json --request-id t-1
  start_fake fake-node ""; B=$NODE_PID; sleep 4
  echo "first fake node alive? $(kill -0 $A 2>/dev/null && echo yes || echo no)   second alive? $(kill -0 $B 2>/dev/null && echo yes || echo no)"
  grep -h 'assigned\|stale' "$RUN/node-fake-node.log" | tail -4
  "$TB" view workload hello | sed -n 3,6p
  echo "-- now the first node's session reconnects after a server restart (both re-register):"
  kill9_server; start_server; sleep 3
  grep -c 'registered' "$RUN/server.log" | sed 's/^/registrations in server log: /'
  kill $A $B 2>/dev/null; NODE_PID=""
  cleanup_all
}

late_old_node() {
  echo "== an old node's late report after delete and recreate under the same name (raw HTTP node)"
  fresh; start_server
  NID=$(curl -s -X POST -d '{"node_name":"n1","session_id":"S1"}' $TB_SERVER/v1/node/register | python3 -c 'import json,sys;print(json.load(sys.stdin)["node_id"])')
  "$TB" apply -f $X/slow.json --request-id l-1 --no-wait; sleep 2.5
  I1=$(q "select id from objects where kind='instance' and retired=0"); echo "old instance $I1"
  rep() { curl -s -X POST -d "{\"node_id\":\"$NID\",\"session_id\":\"$1\",\"seq\":$2,\"observations\":[{\"instance_id\":\"$3\",\"placement_generation\":1,\"state\":\"$4\",\"started_at\":\"2026-12-08T00:00:00Z\",\"last_output\":[\"$5\"]}]}" $TB_SERVER/v1/node/reports; echo; }
  rep S1 1 $I1 running "old one"
  "$TB" delete workload slow --request-id l-2 --no-wait; sleep 2.5
  rep S1 2 $I1 stopped "old one stopped"; sleep 3
  "$TB" apply -f $X/slow.json --request-id l-3 --no-wait; sleep 2.5
  I2=$(q "select id from objects where kind='instance' and retired=0"); echo "new instance $I2"
  echo "-- node restarts as session S2, reports the new instance running"
  curl -s -o /dev/null -X POST -d '{"node_name":"n1","session_id":"S2"}' $TB_SERVER/v1/node/register
  rep S2 1 $I2 running "new one"
  echo "-- late report from old session S1 (seq 3): old instance running again, and new instance exited"
  curl -s -X POST -d "{\"node_id\":\"$NID\",\"session_id\":\"S1\",\"seq\":3,\"observations\":[{\"instance_id\":\"$I1\",\"placement_generation\":1,\"state\":\"running\"},{\"instance_id\":\"$I2\",\"placement_generation\":1,\"state\":\"exited\",\"exit_code\":1,\"started_at\":\"2026-12-08T00:00:00Z\",\"last_output\":[\"FROM THE OLD SESSION\"]}]}" $TB_SERVER/v1/node/reports; echo
  sleep 3.5; "$TB" view workload slow; outcome cs_4 | oc
  echo "-- the old session S1 re-registers (as an agent does after unknown_node) and reports the new instance exited"
  curl -s -o /dev/null -X POST -d '{"node_name":"n1","session_id":"S1"}' $TB_SERVER/v1/node/register
  rep S1 4 $I2 exited "FROM THE OLD SESSION AGAIN"
  sleep 1; "$TB" view workload slow | sed -n 4,9p
  echo "-- a report about an instance on another node? register n2 and have it report $I2:"
  N2=$(curl -s -X POST -d '{"node_name":"n2","session_id":"Z"}' $TB_SERVER/v1/node/register | python3 -c 'import json,sys;print(json.load(sys.stdin)["node_id"])')
  curl -s -X POST -d "{\"node_id\":\"$N2\",\"session_id\":\"Z\",\"seq\":1,\"observations\":[{\"instance_id\":\"$I2\",\"placement_generation\":1,\"state\":\"running\",\"last_output\":[\"I am n2\"]}]}" $TB_SERVER/v1/node/reports; echo
  "$TB" view workload slow | sed -n 4,9p
  cleanup_all
}

supersede() {
  echo "== superseded before converged, and old-generation observations"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  "$TB" apply -f $X/hello.json --request-id s-1 --no-wait; sleep 0.8
  "$TB" apply -f $X/hello-v2.json --request-id s-2
  outcome cs_2 | oc; "$TB" view workload hello
  cleanup_all
}

for s in ${1:-converge_kill disconnect same_id concurrent refs malformed two_agents late_old_node supersede}; do echo; $s; NODE_PID=""; SERVER_PID=""; done
