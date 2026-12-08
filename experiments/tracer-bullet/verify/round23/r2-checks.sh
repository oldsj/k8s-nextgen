#!/usr/bin/env bash
# Round 2 (history and kind changes): is it real, and break attempts. Fake node, port 7494.
set -uo pipefail
export TB_PORT=${TB_PORT:-7494}
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
E=$TBDIR/examples/round2
PL=(--tenant root --actor platform); TEAMB=(--tenant root/team-b --actor team-b)
idx() { q "select value from meta where key='applied_index'"; }
SERVER_FLAGS=--no-restart

setup() { # demo2's setup: two sources, a compatible kind change, one write under it
  cleanup_all; fresh; start_server; start_fake fake-node "crash=exit:1"; sleep 0.5
  "$TB" apply -f $E/demo-apps.json --request-id s1 >/dev/null
  "$TB" apply -f $E/team-b-apps.json --request-id s2 "${TEAMB[@]}" >/dev/null
  ROLL=$(idx)
  "$TB" apply -f $E/crash.json --request-id s3 >/dev/null
  "$TB" apply -f $E/kind-workload-r2-compatible.json --request-id k2 "${PL[@]}" >/dev/null
  "$TB" apply -f $E/web-grace.json --request-id s4 >/dev/null
  sleep 1; BEFORE=$(idx)
}
migrate() { "$TB" apply -f $E/kind-workload-r3-migration.json --request-id k3 "${PL[@]}" >/dev/null; M=$(q "select log_index from changesets where request_id='k3'"); }
# a variant of a kind file, edited with python: kindvar <src> <python expr on d> <out>
kindvar() { python3 -c "import json,sys; d=json.load(open('$1')); $2; json.dump(d, open('$3','w'))"; }

real() {
  echo "== A. is the migration one log entry carrying results? (from raft.db and state.db)"
  setup; migrate
  echo "migration committed at log index $M; raft entries $(qr 'select count(*) from entries'), applied $(idx)"
  qr "select data from entries where idx=$M" | python3 -c '
import json,sys
e=json.loads(sys.stdin.read())
print(" entry type", e["type"], "actor", e["actor"], "tenant", e["tenant"], "rows", len(e["rows"]))
for r in e["rows"]:
    f=json.loads(json.dumps(r["fields"]))
    keep={k:f.get(k) for k in ("port","ports","state","target_name","detail") if k in f}
    print("  ", r["op"], r["kind"], r["tenant"], r["name"], "rev", r["revision"], "kind_rev", r.get("kind_rev"), "actor", r.get("actor",""), keep, ("MIGRATION STEPS IN ROW" if r["kind"]=="kind" and "migration" in f else ""))
print(" top-level keys:", sorted(e.keys()))'
  echo "-- does the apply loop run migration code? grep store.go for migration/runMigration/ConvertForward:"
  grep -c -E 'runMigration|ConvertForward|Migration' "$TBDIR/internal/store/store.go"
  echo "-- history of api and worker on disk (state.db history table):"
  q "select tenant||'/'||name, revision, kind_rev, input_kind_rev, actor, writer, log_index, json_extract(fields,'\$.port'), json_extract(fields,'\$.ports') from history where kind='workload' and name in ('api','worker') order by name, revision"
  echo "-- current objects (state.db objects):"
  q "select tenant||'/'||name, revision, kind_rev, writer, json_extract(fields,'\$.port'), json_extract(fields,'\$.ports') from objects where kind='workload' order by tenant, name"
  echo "-- generations before/after (no restart claimed):"
  q "select name, revision, json_extract(fields,'\$.placement_generation'), json_extract(fields,'\$.revision'), log_index from history where kind='instance' order by name, revision"
  echo "-- outcomes for the migration changeset, and crash's earlier outcome:"
  q "select name, json_extract(fields,'\$.state'), json_extract(fields,'\$.detail'), json_extract(fields,'\$.superseded_by') from objects where kind='outcome' and (json_extract(fields,'\$.changeset_id')=(select id from changesets where request_id='k3') or name like '%crash%')"
  echo "-- as-of at M-1, M, M+1 (M=$M):"
  for i in $((M-1)) $M $((M+1)); do echo "as of $i:"; "$TB" query --as-of $i --tenant root --tsv "SELECT tenant, name, rev, kind_rev, port FROM workload ORDER BY tenant,name" 2>&1 | head -6
     "$TB" query --as-of $i --tenant root --tsv "SELECT tenant, name, rev, kind_rev, ports FROM workload ORDER BY tenant,name" 2>&1 | head -6; done
  echo "-- --at the migration's own time, and 1 microsecond before:"
  AT=$(q "select at from log where idx=$M"); echo "entry time $AT"
  "$TB" query --at "$AT" --tenant root --tsv "SELECT name, kind_rev FROM workload WHERE name='api'" 2>&1
  B=$(python3 -c "import datetime as d; t=d.datetime.strptime('$AT','%Y-%m-%dT%H:%M:%S.%fZ')-d.timedelta(microseconds=1); print(t.strftime('%Y-%m-%dT%H:%M:%S.%fZ'))")
  "$TB" query --at "$B" --tenant root --tsv "SELECT name, kind_rev FROM workload WHERE name='api'" 2>&1
  echo "-- spanning query joining two kinds, only workload migrated (instance kind_rev last):"
  "$TB" query --from $BEFORE --tenant root "SELECT w.name, w.rev, w.port, w.ports, i.placement_generation, i.kind_rev FROM workload_history w JOIN instance_history i ON i.workload_id = w.id WHERE w.name='web' ORDER BY w.log_index, i.log_index" 2>&1 | tail -12
  echo "-- the same with w.kind_rev last:"
  "$TB" query --from $BEFORE --tenant root "SELECT w.name, w.rev, w.port, w.ports, i.placement_generation, w.kind_rev FROM workload_history w JOIN instance_history i ON i.workload_id = w.id WHERE w.name='web' ORDER BY w.log_index, i.log_index" 2>&1 | tail -10
  echo "-- the same with a renamed column (w.port AS p):"
  "$TB" query --from $BEFORE --tenant root --tsv "SELECT name, kind_rev, port AS p, ports FROM workload_history WHERE name='web' ORDER BY log_index" 2>&1
  echo "-- a lie: a literal column named kind_rev:"
  "$TB" query --from $BEFORE --tenant root --tsv "SELECT name, port, ports, 3 AS kind_rev FROM workload_history WHERE name='web' ORDER BY log_index" 2>&1
}

partial() {
  echo; echo "== B. a migration that is partial on real data must be refused before proposing"
  setup; migrate
  "$TB" apply -f $E/api-two-ports.json --request-id s5 >/dev/null
  # empty list in an object: first_of_list has no answer; a fallback of the wrong type; a narrowed range
  apply_raw e1 "$(cs '{"changes":[{"op":"put","kind":"workload","name":"noports","fields":{"image":"docker.io/library/busybox:1.37","ports":[]}}]}' e)" | tail -1
  before=$(qr 'select count(*) from entries')
  kindvar $E/kind-workload-r4-lossy.json "d['changes'][0]['migration']['steps'][1]['value']='eighty'" $T/badfallback.json
  kindvar $E/kind-workload-r4-lossy.json "d['changes'][0]['migration']['steps'][1]['value']=0" $T/zerofallback.json
  kindvar $E/kind-workload-r3-migration.json "d['changes'][0]['fields']['fields'][2]['max']=1000; d['changes'][0]['migration']=None; d['changes'][0]['fields'].pop('accept_from')" $T/narrow.json
  # narrow a range with no migration: the static check calls it compatible
  python3 - $T/narrow.json <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); c=d['changes'][0]; c.pop('migration',None)
# current kind is revision 3 (ports list); narrow ports max to 1000
json.dump(d, open(sys.argv[1],'w'))
PY
  for f in badfallback zerofallback narrow; do
    echo "-- $f: plan rejections:"; "$TB" plan -f $T/$f.json "${PL[@]}" 2>&1 | grep -E 'error|P03|kind change|lossy|check' | head -6
    echo -n "   apply: "; curl -s -w ' HTTP%{http_code}\n' -X POST -H 'X-Actor: platform' -H 'X-Tenant: root' -d "{\"request_id\":\"p-$f\",\"changeset\":$(cat $T/$f.json)}" $TB_SERVER/v1/apply | cut -c1-300
  done
  echo "raft entries before $before, after $(qr 'select count(*) from entries'); kind workload revision $(q "select revision from objects where kind='kind' and name='workload'")"
  echo "-- the same fallback of the wrong type when no object needs it (delete noports first):"
  "$TB" delete workload noports --request-id e2 >/dev/null
  echo -n "   apply badfallback: "; curl -s -w ' HTTP%{http_code}\n' -X POST -H 'X-Actor: platform' -H 'X-Tenant: root' -d "{\"request_id\":\"p-bf2\",\"changeset\":$(cat $T/badfallback.json)}" $TB_SERVER/v1/apply | cut -c1-200
  echo "   stored migration on kind workload: $(q "select json_extract(fields,'\$.migration') from objects where kind='kind' and name='workload'")"
  echo "-- now an old-shape (revision 3, ports []) write converted forward through it? (accept_from not set on r4, so refused):"
  apply_raw e3 "$(cs '{"changes":[{"op":"put","kind":"workload","name":"noports2","fields":{"image":"docker.io/library/busybox:1.37","ports":[]}}]}' e3)" | cut -c1-250
}

race() {
  echo; echo "== C. a kind change racing an apply of an object in the old shape (10 rounds)"
  for r in $(seq 10); do
    setup
    sed 's/8080/8081/' $E/demo-apps.json | python3 -c 'import json,sys; d=json.load(sys.stdin); d["changes"]=d["changes"][:1]; print(json.dumps(d))' > $T/api-old.json
    (curl -s -o $T/k.out -w '%{http_code}' -X POST -H 'X-Actor: platform' -H 'X-Tenant: root' -d "{\"request_id\":\"rk\",\"changeset\":$(cat $E/kind-workload-r3-migration.json)}" $TB_SERVER/v1/apply > $T/k.code) & P1=$!
    (apply_raw ra $T/api-old.json > $T/a.out) & P2=$!
    wait $P1 $P2
    echo "round $r: kind $(cat $T/k.code) at $(q "select log_index from changesets where request_id='rk'"), api write $(tail -c 8 $T/a.out | tr -d '\n') at $(q "select log_index from changesets where request_id='ra'"); api now rev $(q "select revision||' kind_rev '||kind_rev||' fields ports='||coalesce(json_extract(fields,'\$.ports'),'-')||' port='||coalesce(json_extract(fields,'\$.port'),'-') from objects where kind='workload' and name='api'"), input_kind_rev of last api write: $(q "select input_kind_rev from history where kind='workload' and name='api' and actor='owner' order by revision desc limit 1")"
  done
  echo "-- the same race with a migration that does not accept old shapes (no accept_from):"
  setup
  kindvar $E/kind-workload-r3-migration.json "d['changes'][0]['fields'].pop('accept_from')" $T/noaccept.json
  (curl -s -o /dev/null -X POST -H 'X-Actor: platform' -H 'X-Tenant: root' -d "{\"request_id\":\"rk\",\"changeset\":$(cat $T/noaccept.json)}" $TB_SERVER/v1/apply) & P1=$!
  sleep 0.01; apply_raw ra $T/api-old.json | cut -c1-250; wait $P1
}

kill9() {
  echo; echo "== D. kill -9 during the kind-change apply"
  for point in mid-apply after-commit before-reply; do
    cleanup_all; fresh; start_server; start_fake fake-node "crash=exit:1"; sleep 0.5
    "$TB" apply -f $E/demo-apps.json --request-id s1 >/dev/null
    "$TB" apply -f $E/team-b-apps.json --request-id s2 "${TEAMB[@]}" >/dev/null
    "$TB" apply -f $E/kind-workload-r2-compatible.json --request-id k2 "${PL[@]}" >/dev/null
    sleep 1; kill9_server
    echo "-- $point"; TB_CRASH=$point start_server; start_fake fake-node ""
    curl -s -w ' HTTP%{http_code}\n' -X POST -H 'X-Actor: platform' -H 'X-Tenant: root' -d "{\"request_id\":\"k3\",\"changeset\":$(cat $E/kind-workload-r3-migration.json)}" $TB_SERVER/v1/apply | tail -c 80
    wait $SERVER_PID 2>/dev/null; SERVER_PID=""
    tail -1 "$RUN/server.log" | cut -c1-140
    echo "   after crash: applied $(idx), raft entries $(qr 'select count(*) from entries'), kind rev $(q "select revision from objects where kind='kind' and name='workload'"), workloads with ports: $(q "select count(*) from objects where kind='workload' and json_extract(fields,'\$.ports') is not null")"
    start_server; sleep 0.5
    echo "   after restart: applied $(idx), kind rev $(q "select revision from objects where kind='kind' and name='workload'"), workloads with ports $(q "select count(*) from objects where kind='workload' and json_extract(fields,'\$.ports') is not null") of $(q "select count(*) from objects where kind='workload'"), history rows by the migration $(q "select count(*) from history where actor like 'migration:%'")"
    echo -n "   retry k3: "; curl -s -X POST -H 'X-Actor: platform' -H 'X-Tenant: root' -d "{\"request_id\":\"k3\",\"changeset\":$(cat $E/kind-workload-r3-migration.json)}" $TB_SERVER/v1/apply | cut -c1-120; echo
  done
}

authz() {
  echo; echo "== G. a query as of a time when the actor had no access; tenants are headers"
  setup; migrate
  echo "-- team-b asks for workloads now and as of $BEFORE:"; "$TB" query --tenant root/team-b --tsv "SELECT tenant, name FROM workload" ; "$TB" query --as-of $BEFORE --tenant root/team-b --tsv "SELECT tenant, name FROM workload"
  echo "-- anyone sending X-Tenant: root sees every tenant's history:"; "$TB" query --as-of $BEFORE --tenant root --actor team-b --tsv "SELECT tenant, name, writer FROM workload"
  echo "-- team-b's changeset table includes root's kind changes:"; "$TB" query --tenant root/team-b --tsv "SELECT id, tenant, actor FROM changeset"
  echo "-- grep for any notion of grants or rights over time in query.go/api.go:"; grep -n -i -E 'grant|rights|permission|authori' "$TBDIR/internal/query/query.go" "$TBDIR/internal/api/api.go" | head
}

rollback() {
  echo; echo "== H. rollback of a tenant across a lossy migration"
  setup; migrate
  "$TB" apply -f $E/api-two-ports.json --request-id s5 >/dev/null; TWO=$(idx)
  "$TB" apply -f $E/kind-workload-r4-lossy.json --request-id k4 "${PL[@]}" | tail -2
  echo "api now: $(q "select fields from objects where kind='workload' and name='api'")"
  echo "-- rollback root/demo to $TWO (api had ports [8080,9090]):"; "$TB" rollback --to $TWO 2>&1 | grep -E 'not restorable|lost|drops|port|api|rejection|error' | head -12
  echo "-- the JSON: not_restorable"; curl -s -X POST -H 'X-Tenant: root/demo' -d "{\"to_index\":$TWO}" $TB_SERVER/v1/rollback | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["not_restorable"]); print([ (c["name"], c.get("fields",{}).get("port")) for c in d["changeset"]["changes"]])'
  echo "-- rollback root/demo to $ROLL (before r3; api port 8080) by alice:"; "$TB" rollback --to $ROLL --actor alice 2>&1 | grep -E 'P0401|written by|not restorable' | head -5
  echo "-- rollback root/team-b to $ROLL:"; "$TB" rollback --to $ROLL "${TEAMB[@]}" 2>&1 | grep -E 'not restorable|~|-|\+' | head -8
  echo "-- the lossy plan: what it showed (lossy section) at apply time was printed above; plan again for a 3-port object:"
}

kinds() {
  echo; echo "== I-M. kind-change shapes"
  setup
  echo "-- I. two incompatible changes to one kind in one changeset:"
  python3 -c "import json; a=json.load(open('$E/kind-workload-r3-migration.json')); b=json.load(open('$E/kind-workload-r3-no-migration.json')); print(json.dumps({'changes':a['changes']+b['changes']}))" > $T/two.json
  "$TB" plan -f $T/two.json "${PL[@]}" 2>&1 | grep -E 'error|rejections' | head -4
  echo "-- L. the kind of kinds:"
  apply_raw kk "$(cs '{"changes":[{"op":"put","kind":"kind","name":"kind","fields":{"class":"declared","fields":[{"name":"class","type":"string"}]}}]}' kk)" platform root | cut -c1-250
  echo "-- L2. a decision kind (diagnosis): rename code to kode, by any root actor (seed kinds are written by system):"
  python3 - > $T/diag.json <<'PY'
import json
fs=[("kode","string"),("title","string"),("target_id","string"),("instance_id","string"),("generation","int"),("workload_revision","int"),("started_at","string"),("ended_at","string"),("end_reason","string"),("facts","object")]
print(json.dumps({"changes":[{"op":"put","kind":"kind","name":"diagnosis","fields":{"class":"decision","fields":[{"name":n,"type":t} for n,t in fs]},"migration":{"steps":[{"rename":"code","to":"kode"}]}}]}))
PY
  "$TB" plan -f $T/diag.json --tenant root --actor mallory 2>&1 | grep -E 'kind change|rewrites|dynamic|error|one log' | head -6
  apply_raw kd $T/diag.json mallory root | cut -c1-200
  "$TB" query --tenant root --tsv "SELECT name, kode, kind_rev FROM diagnosis" 2>&1 | head -4
  echo "   stored diagnosis rows still hold 'code': $(q "select count(*) from objects where kind='diagnosis' and json_extract(fields,'\$.code') is not null") of $(q "select count(*) from objects where kind='diagnosis'"); kind diagnosis writer now $(q "select writer from objects where kind='kind' and name='diagnosis'")"
  echo "-- M. a kind declared in a tenant other than root, and one named like an existing kind:"
  apply_raw kt "$(cs '{"changes":[{"op":"put","kind":"kind","name":"workload","fields":{"class":"declared","fields":[{"name":"image","type":"string"}]}}]}' kt)" team-b root/team-b | cut -c1-200
  apply_raw kt2 "$(cs '{"changes":[{"op":"put","kind":"kind","name":"gadget","fields":{"class":"declared","fields":[{"name":"size","type":"int"}]}}]}' kt2)" team-b root/team-b | cut -c1-200
  echo "-- the seed kind workload taken over by another root actor (writer system):"
  "$TB" plan -f $E/kind-workload-r3-migration.json --tenant root --actor mallory 2>&1 | grep -E 'P0401|rejections'
}

refkind() {
  echo; echo "== J/K. a migration renaming the field references go through, and one renaming a field the server's code reads"
  setup
  apply_raw nk "$(cs '{"changes":[{"op":"put","kind":"kind","name":"route","fields":{"class":"declared","fields":[{"name":"targets","type":"list<ref:workload>","default":[]}]}}]}' nk)" platform root | tail -c 60
  apply_raw r1 "$(cs '{"changes":[{"op":"put","kind":"route","name":"r1","fields":{"targets":["api"]}}]}' r1)" | tail -c 60
  python3 - $E/kind-workload-r2-compatible.json > $T/deps.json <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); c=d["changes"][0]
for f in c["fields"]["fields"]:
    if f["name"]=="calls": f["name"]="deps"
c["migration"]={"steps":[{"rename":"calls","to":"deps"}]}
print(json.dumps(d))
PY
  "$TB" plan -f $T/deps.json "${PL[@]}" 2>&1 | grep -E 'rewrites|kinds that refer|built-in|rejections|error' | head -6
  "$TB" apply -f $T/deps.json --request-id kdeps "${PL[@]}" | tail -2
  echo "refs now: $(q "select o.name||'.'||r.path||'->'||r.target_name||':'||coalesce(r.target_id,'NULL') from refs r join objects o on o.id=r.from_id" | tr '\n' ' ')"
  echo -n "delete api (still referenced by web.deps and r1.targets): "; "$TB" delete workload api --request-id dapi 2>&1 | grep -E 'P0201|committed' | head -3
  echo "web's assignment peers (the server reads 'calls'):"; sleep 1
  NID=$(q "select json_extract(fields,'\$.node_id') from objects where kind='instance' limit 1")
  SID=$(grep -o 'session [0-9a-f-]*' "$RUN/server.log" | tail -1 | cut -d' ' -f2)
  curl -s "$TB_SERVER/v1/node/assignments?node_id=$NID&session_id=$SID&since=0&wait_ms=0" | python3 -c 'import json,sys; d=json.load(sys.stdin); print([(i["workload"]["name"], i["peers"]) for i in d.get("instances",[])]) if "instances" in d else print(d)'
  echo "-- K. rename image to img (the node assignment reads image):"
  python3 - $E/kind-workload-r2-compatible.json > $T/img.json <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); c=d["changes"][0]
for f in c["fields"]["fields"]:
    if f["name"]=="image": f["name"]="img"
    if f["name"]=="calls": f["name"]="deps"
c["migration"]={"steps":[{"rename":"image","to":"img"}]}
print(json.dumps(d))
PY
  "$TB" plan -f $T/img.json "${PL[@]}" 2>&1 | grep -E 'built-in|rejections' | head -4
  q "select name, json_extract(fields,'\$.placement_generation') from objects where kind='instance' order by name" | tr '\n' ' '; echo " <- generations before"
  "$TB" apply -f $T/img.json --request-id kimg "${PL[@]}" | tail -2
  sleep 3
  q "select name, json_extract(fields,'\$.placement_generation') from objects where kind='instance' order by name" | tr '\n' ' '; echo " <- generations after"
  curl -s "$TB_SERVER/v1/node/assignments?node_id=$NID&session_id=$SID&since=0&wait_ms=0" | python3 -c 'import json,sys; d=json.load(sys.stdin); print([(i["workload"]["name"], i["image"], i["placement_generation"]) for i in d.get("instances",[])])'
  "$TB" view workload api | grep -E '^  now|diagnosis' | head -3
}

othertenants() {
  echo; echo "== N. what team-b is shown when root's migration rewrites its objects"
  setup
  "$TB" plan -f $E/kind-workload-r3-migration.json "${PL[@]}" | grep -E 'team-b|rewrites'
  migrate
  echo "-- team-b's explain of worker:"; "$TB" explain workload worker "${TEAMB[@]}" | grep -E 'workload (insert|update)'
  echo "-- team-b's view of worker:"; "$TB" view workload worker "${TEAMB[@]}" | sed -n 1,3p
  echo "-- team-b's plan of an unchanged old-shape put:"; "$TB" plan -f $E/team-b-apps.json "${TEAMB[@]}" | grep -E 'W0301|=|~' | head -4
  echo "-- anything addressed to team-b in the log (outcomes in team-b's tenant for the migration)?"
  q "select tenant, name, json_extract(fields,'\$.state'), json_extract(fields,'\$.detail') from objects where kind='outcome' and json_extract(fields,'\$.changeset_id')=(select id from changesets where request_id='k3')"
}

for s in ${1:-real partial race kill9 authz rollback kinds refkind othertenants}; do $s; done
