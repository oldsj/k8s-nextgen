#!/usr/bin/env bash
# Round 1's failed break attempts, retested on rounds 2+3's code (fake node / raw HTTP node).
# Adapted from experiments/tracer-bullet/verify/{crash-points,breaks-fake,writer-and-supersede}.sh.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
X=$TBDIR/examples

crash_points() {
  for point in before-commit after-commit before-reply; do
    echo; echo "== crash point: $point"
    fresh; TB_CRASH=$point start_server || { echo "server failed"; continue; }
    start_fake fake-node ""; sleep 0.5
    apply_raw cp-1 "$X/hello.json"
    wait $SERVER_PID 2>/dev/null; SERVER_PID=""
    echo "after crash: applied_index $(q "select value from meta where key='applied_index'"), raft entries $(qr 'select count(*) from entries'), changesets $(q 'select count(*) from changesets'), outcome rows $(q "select count(*) from objects where kind='outcome'")"
    start_server || { echo restart failed; continue; }
    echo -n "retry: "; apply_raw cp-1 "$X/hello.json"
    CS=$(q "select id from changesets where request_id='cp-1'")
    echo "changesets for cp-1: $(q "select count(*) from changesets where request_id='cp-1'"); outcome rows for $CS: $(q "select count(*) from objects where kind='outcome' and json_extract(fields,'\$.changeset_id')='$CS'")"
    echo -n "outcome after up to 15 s:"; outcome "$CS" 15 | oc
    echo "workload row log_index vs its outcome's: $(q "select o.log_index from objects o where kind='workload' and name='hello'") / $(q "select log_index from history where kind='outcome' and revision=1")"
    cleanup_all
  done
}

disconnect() {
  echo; echo "== client gives up mid-apply (curl -m 1..12 ms), 200 times"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  for i in $(seq 200); do
    sed "s/\"hello\"/\"h$i\"/" $X/hello.json > "$T/h$i.json"
    curl -s -m $(python3 -c "import random;print(round(random.uniform(0.001,0.012),4))") -o /dev/null -X POST -d "{\"request_id\":\"d-$i\",\"changeset\":$(cat $T/h$i.json)}" $TB_SERVER/v1/apply
  done
  sleep 3
  echo "changesets committed: $(( $(q 'select count(*) from changesets') - 1 ))"
  echo "changesets with no outcome: $(q "select count(*) from changesets c where c.id<>'cs_1' and not exists (select 1 from objects o where o.kind='outcome' and json_extract(o.fields,'\$.changeset_id')=c.id)")"
  for i in $(seq 200); do curl -s -X POST -d "{\"request_id\":\"d-$i\",\"changeset\":$(cat $T/h$i.json)}" $TB_SERVER/v1/apply; echo; done | python3 -c '
import json,sys,collections
c=collections.Counter(json.loads(l).get("replayed") for l in sys.stdin if l.strip()); print("retries: replayed", c[True], " new", c[False])'
  echo "changesets with no outcome after retries: $(q "select count(*) from changesets c where c.id<>'cs_1' and not exists (select 1 from objects o where o.kind='outcome' and json_extract(o.fields,'\$.changeset_id')=c.id)")"
  cleanup_all
}

sessions_and_nodes() {
  echo; echo "== old session re-registers; a different node reports (raw HTTP node)"
  fresh; start_server
  reg() { curl -s -w ' HTTP%{http_code}' -X POST -d "{\"node_name\":\"$1\",\"session_id\":\"$2\"}" $TB_SERVER/v1/node/register; echo; }
  NID=$(curl -s -X POST -d '{"node_name":"n1","session_id":"S1"}' $TB_SERVER/v1/node/register | python3 -c 'import json,sys;print(json.load(sys.stdin)["node_id"])')
  "$TB" apply -f $X/slow.json --request-id l-1 --no-wait >/dev/null; sleep 2
  I=$(q "select id from objects where kind='instance' and retired=0")
  rep() { curl -s -X POST -d "{\"node_id\":\"$1\",\"session_id\":\"$2\",\"seq\":$3,\"observations\":[{\"instance_id\":\"$I\",\"placement_generation\":1,\"state\":\"$4\",\"started_at\":\"$(date -u +%FT%TZ)\",\"exit_code\":1,\"ready\":true,\"last_output\":[\"$5\"]}]}" $TB_SERVER/v1/node/reports; echo; }
  rep $NID S1 1 running "S1 running"
  echo -n "S2 registers: "; reg n1 S2
  rep $NID S2 1 running "S2 running"
  echo -n "old S1 registers again: "; reg n1 S1
  echo -n "S1 reports exited: "; rep $NID S1 2 exited "FROM THE OLD SESSION"
  sleep 1; "$TB" view workload slow | grep -E 'observed|output|now'
  echo "-- node n2 (another name) reports the instance placed on n1 as exited:"
  N2=$(curl -s -X POST -d '{"node_name":"n2","session_id":"Z"}' $TB_SERVER/v1/node/register | python3 -c 'import json,sys;print(json.load(sys.stdin)["node_id"])')
  rep $N2 Z 1 exited "I am n2"
  sleep 1; "$TB" view workload slow | grep -E 'observed|output|now'
  echo "-- server restart: sessions are in memory. Does S1 (replaced) get back in?"
  kill9_server; start_server
  echo -n "S1 registers after restart: "; reg n1 S1
  echo -n "S1 reports exited: "; rep $NID S1 3 exited "S1 AFTER RESTART"
  echo -n "S2 registers (the real current agent): "; reg n1 S2
  sleep 1; "$TB" view workload slow | grep -E 'observed|output|now'
  echo "decisions written while S1 was current again after the restart:"
  q "select log_index, kind, name, json_extract(fields,'\$.code'), json_extract(fields,'\$.state') from history where kind in ('diagnosis','outcome') order by log_index"
  grep -E 'health|outcome' "$RUN/server.log" | tail -5
  cleanup_all
}

two_agents() {
  echo; echo "== a second agent registers with the same node name"
  fresh; start_server; start_fake fake-node ""; A=$NODE_PID; sleep 0.5
  "$TB" apply -f $X/hello.json --request-id t-1 | tail -1
  start_fake fake-node ""; B=$NODE_PID; sleep 22
  echo "first fake node alive? $(kill -0 $A 2>/dev/null && echo yes || echo no)   second alive? $(kill -0 $B 2>/dev/null && echo yes || echo no)"
  grep -h 'stale\|exit' "$RUN/node-fake-node.log" | tail -3
  "$TB" view workload hello | grep -E 'observed|now'
  kill $A $B 2>/dev/null; NODE_PID=""
  cleanup_all
}

dup_and_writer() {
  echo; echo "== same name twice in one changeset; another actor edits a person's workload"
  fresh; start_server; start_fake fake-node ""; sleep 0.5
  apply_raw m-dup "$(cs '{"changes":[{"op":"put","kind":"workload","name":"dup","fields":{"image":"a"}},{"op":"put","kind":"workload","name":"dup","fields":{"image":"b"}}]}')"
  apply_raw m-dup2 "$(cs '{"changes":[{"op":"put","kind":"workload","name":"dup","fields":{"image":"a"}},{"op":"delete","kind":"workload","name":"dup"}]}' 2)"
  echo "server alive? $(kill -0 $SERVER_PID 2>/dev/null && echo yes || echo NO); raft entries $(qr 'select count(*) from entries')"
  apply_raw w-1 $X/hello.json owner | tail -c 120
  echo -n "alice puts: "; apply_raw w-2 $X/hello-v2.json alice
  echo -n "alice deletes: "; curl -s -w ' HTTP%{http_code}\n' -X POST -H 'X-Actor: alice' -d '{"request_id":"w-3","changeset":{"changes":[{"op":"delete","kind":"workload","name":"hello"}]}}' $TB_SERVER/v1/apply
  echo -n "alice puts the same name in tenant root/demo/sub (a subtree): "; apply_raw w-4 $X/hello-v2.json alice root/demo/sub | tail -c 100
  echo -n "alice claims to be owner (X-Actor is an unauthenticated header): "; apply_raw w-5 $X/hello-v2.json owner | tail -c 60
  echo "writer now: $(q "select writer, revision from objects where kind='workload' and name='hello' and tenant='root/demo'")"
  cleanup_all
}

for s in ${1:-crash_points disconnect sessions_and_nodes two_agents dup_and_writer}; do $s; done
