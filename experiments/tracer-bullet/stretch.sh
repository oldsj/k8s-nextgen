#!/usr/bin/env bash
# Stretch (design.md demonstration step 7) against the fake node:
# apply and drop the reply, kill and restart the server, retry the request ID,
# delete as retirement, put the name again (new identity), a late report for the
# retired instance is marked stale, then explain.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE"
TB="$HERE/bin/tb"
pkill -f "$TB server" 2>/dev/null; pkill -f "$TB fakenode" 2>/dev/null; sleep 0.2
go build -o bin/tb ./cmd/tb || exit 1
rm -rf run && mkdir -p run
start_server() {
  "$TB" server --dir run >> run/server.log 2>&1 &
  SERVER_PID=$!
  for i in $(seq 50); do curl -sf -o /dev/null -X POST -d '{"changes":[]}' http://127.0.0.1:7480/v1/plan && break; sleep 0.1; done
}
cleanup() { kill $NODE_PID $SERVER_PID 2>/dev/null; wait 2>/dev/null; }
trap cleanup EXIT
start_server
"$TB" fakenode --node fake-node --script slow=late:12s > run/node.log 2>&1 &
NODE_PID=$!
step() { echo; echo "== $*"; }

step "apply hello and lose the reply (the client throws it away)"
curl -s -o /dev/null -X POST -H 'X-Actor: owner' -H 'X-Tenant: root/demo' \
  -d "{\"request_id\":\"s-1\",\"changeset\":$(cat examples/hello.json)}" http://127.0.0.1:7480/v1/apply
echo "reply discarded; the client does not know the changeset ID"
sleep 0.5

step "kill -9 the server and restart it on the same run/ directory"
kill -9 $SERVER_PID; wait $SERVER_PID 2>/dev/null
sqlite3 run/state.db "select 'applied_index before restart: ' || value from meta where key='applied_index'"
start_server
grep "store: restart" run/server.log

step "retry the same request ID: the original result, then wait for the outcome"
"$TB" apply -f examples/hello.json --request-id s-1
"$TB" view workload hello | head -3
CS=$(sqlite3 run/state.db "select id from changesets where request_id='s-1'")
curl -s "http://127.0.0.1:7480/v1/changesets/$CS/outcome?wait_s=30" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("outcome of", d["changeset_id"], [ (t["name"], t["state"], t.get("detail")) for t in d["targets"]])'

step "a change superseded before it converged: apply hello rev 2 without waiting, then rev 3 at once"
"$TB" apply -f examples/hello-v2.json --request-id s-6 --no-wait
"$TB" apply -f examples/hello.json --request-id s-7
CS6=$(sqlite3 run/state.db "select id from changesets where request_id='s-6'")
curl -s "http://127.0.0.1:7480/v1/changesets/$CS6/outcome" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("outcome of", d["changeset_id"], [ (t["name"], t["state"], t.get("superseded_by")) for t in d["targets"]])'
grep "server marks stale" run/node.log | head -2
"$TB" view workload hello

step "slow (its node reports 12 s late): apply, delete before any report, put the name again"
"$TB" apply -f examples/slow.json --request-id s-2 --no-wait
OLD=$(sqlite3 run/state.db "select id from objects where kind='workload' and name='slow'")
sleep 1
"$TB" delete workload slow --request-id s-3
"$TB" apply -f examples/slow.json --request-id s-4
NEW=$(sqlite3 run/state.db "select id from objects where kind='workload' and name='slow' and retired=0")
echo "old identity $OLD, new identity $NEW"

step "delete hello: retirement with an outcome"
"$TB" delete workload hello --request-id s-5

step "view slow (the new identity) and explain slow (both identities)"
"$TB" view workload slow
"$TB" explain workload slow
