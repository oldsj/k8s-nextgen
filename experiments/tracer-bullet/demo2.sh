#!/usr/bin/env bash
# Round 2 of the tracer bullet, on the fake node: the design's demonstration
# steps 5 (query the state as it was before) and 6 (change a kind incompatibly,
# with a migration, as a changeset), run in both orders as ADR 0002 requires.
#   ./demo2.sh          both orders
#   ./demo2.sh a        order A only: query, then migrate
#   ./demo2.sh b        order B only: migrate, then query
# Each order starts from a fresh run2/ directory. Port 7481, so it never meets demo.sh.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
cd "$HERE"
PORT=7481
export TB_SERVER=http://127.0.0.1:$PORT
TB="$HERE/bin/tb"
E=examples/round2
ONLY=${1:-ab}
PLATFORM=(--tenant root --actor platform)
TEAMB=(--tenant root/team-b --actor team-b)

die() { echo "demo2: $*" >&2; exit 1; }
step() { echo; echo "== $*"; }
note() { echo "   ($*)"; }
idx() { "$TB" query --tsv "SELECT max(log_index) FROM changeset"; }

pkill -f "$TB server --dir run2" 2>/dev/null
pkill -f "$TB fakenode --server $TB_SERVER" 2>/dev/null
sleep 0.2
lsof -nP -iTCP:$PORT -sTCP:LISTEN >/dev/null 2>&1 && die "something else is listening on 127.0.0.1:$PORT"

echo "== build"
go build -o bin/tb ./cmd/tb || die "build failed"

SERVER_PID=""; NODE_PID=""
stop() {
  [ -n "$NODE_PID" ] && kill "$NODE_PID" 2>/dev/null
  [ -n "$SERVER_PID" ] && kill "$SERVER_PID" 2>/dev/null
  wait 2>/dev/null
  SERVER_PID=""; NODE_PID=""
}
trap stop EXIT
start() {
  stop
  rm -rf run2 && mkdir -p run2
  "$TB" server --dir run2 --listen 127.0.0.1:$PORT --no-restart > run2/server.log 2>&1 &
  SERVER_PID=$!
  for i in $(seq 50); do curl -sf -o /dev/null -X POST -d '{"changes":[]}' $TB_SERVER/v1/plan && break; sleep 0.1; done
  "$TB" fakenode --server $TB_SERVER --node fake-node --script crash=exit:1 > run2/node.log 2>&1 &
  NODE_PID=$!
}

# The state both orders start from: two sources (owner in root/demo, team-b in
# root/team-b) write workloads; a compatible kind change; one write under it.
setup() {
  step "setup: owner declares api and web (web calls api) in root/demo"
  "$TB" apply -f $E/demo-apps.json --request-id s1 >/dev/null || die "demo-apps"
  "$TB" view workload web | head -2
  step "setup: team-b declares worker and batch in root/team-b"
  "$TB" apply -f $E/team-b-apps.json --request-id s2 "${TEAMB[@]}" >/dev/null || die "team-b"
  ROLL=$(idx)
  note "log index $ROLL: the point the rollback goes back to"
  step "setup: owner declares crash, which exits on start (R0102)"
  "$TB" apply -f $E/crash.json --request-id s3 | grep -E 'failed|error\['
  step "a compatible kind change: workload revision 2 adds stop_grace_s (optional, default 10); no migration"
  "$TB" plan -f $E/kind-workload-r2-compatible.json "${PLATFORM[@]}"
  "$TB" apply -f $E/kind-workload-r2-compatible.json --request-id k2 "${PLATFORM[@]}"
  step "owner sets web's stop_grace_s to 30 (written under kind revision 2)"
  "$TB" apply -f $E/web-grace.json --request-id s4 | tail -1
  BEFORE=$(idx)
  note "log index $BEFORE: \"before\" for the queries below"
}

Q_SHAPE="SELECT tenant, name, rev, kind_rev, port, stop_grace_s FROM workload ORDER BY tenant, name"
Q_SHAPE_NEW="SELECT tenant, name, rev, kind_rev, ports, stop_grace_s, writer FROM workload ORDER BY tenant, name"
Q_FAILING="SELECT w.tenant, w.name, d.code, d.title, d.generation FROM workload w JOIN diagnosis d ON d.belongs_to = w.id WHERE d.code = 'R0102'"
Q_DEPENDS="SELECT r.from_tenant, r.from_kind, r.from_name, r.path, r.to_id FROM reference r JOIN workload t ON t.id = r.to_id WHERE t.name = 'api'"
Q_RUNNING="SELECT w.name, i.revision AS workload_rev, i.placement_generation AS gen, i.desired FROM instance i JOIN workload w ON w.id = i.workload_id WHERE i.desired = 'running' ORDER BY w.name"
Q_SPAN="SELECT name, rev, kind_rev, input_kind_rev, actor, writer, port, ports FROM workload_history WHERE name IN ('web', 'api') ORDER BY log_index, name"

migrate() {
  step "an incompatible kind change without a migration: rename port to ports and make it a list"
  "$TB" plan -f $E/kind-workload-r3-no-migration.json "${PLATFORM[@]}"
  step "the same change with a migration (rename, then convert with wrap_list): the plan"
  "$TB" plan -f $E/kind-workload-r3-migration.json "${PLATFORM[@]}"
  step "apply it: the kind and every object it rewrites change in one log entry"
  "$TB" apply -f $E/kind-workload-r3-migration.json --request-id k3 "${PLATFORM[@]}"
  AFTER=$(idx)
  note "log index $AFTER: the migration"
  step "explain web: the migration is in its history as its own actor, and web keeps its writer"
  "$TB" explain workload web | grep -E 'workload (insert|update)|placement update'
}

order_a() {
  echo; echo "################ ORDER A: query, then migrate ################"
  start
  setup
  step "STEP 5 (now): every workload failing with R0102"
  "$TB" query "$Q_FAILING"
  step "STEP 5 (now): what depends on api"
  "$TB" query "$Q_DEPENDS"
  step "STEP 5 (as of $BEFORE): the instances running, with the workload revision each runs"
  "$TB" query --as-of $BEFORE "$Q_RUNNING"
  step "STEP 5 (as of $BEFORE, before any migration): the workload table"
  "$TB" query --as-of $BEFORE "$Q_SHAPE" | tee run2/a-asof-before.txt
  cp run2/a-asof-before.txt "$HERE/run2-a-asof-before.txt"
  migrate
  step "as of $BEFORE again, now that the migration is applied: history keeps its shape"
  "$TB" query --as-of $BEFORE "$Q_SHAPE" > run2/a-asof-before-again.txt
  cat run2/a-asof-before-again.txt
  if diff <(grep '^  |' run2/a-asof-before.txt) <(grep '^  |' run2/a-asof-before-again.txt) >/dev/null; then
    echo "   SAME ROWS as the query run before the migration"
  else
    echo "   DIFFERENT from the query run before the migration:"; diff run2/a-asof-before.txt run2/a-asof-before-again.txt
  fi
  step "now: the new columns (port is gone; asking for it is an error, not a null)"
  "$TB" query "$Q_SHAPE" 2>&1 | head -2
  "$TB" query "$Q_SHAPE_NEW"
  step "a query spanning the migration (log $BEFORE to now)"
  "$TB" query --from $BEFORE "$Q_SPAN"
  step "instances as of now: same generation as before, the migration restarted nothing"
  "$TB" query "$Q_RUNNING"
  step "one writer per object: team-b tries to change owner's web (the migration was the only sanctioned exception)"
  "$TB" apply -f $E/web-grace.json --request-id x1 --actor team-b
  step "the same name twice in one changeset is rejected before it reaches the log"
  "$TB" apply -f $E/duplicate-name.json --request-id x2
  step "a source writes the OLD shape after the migration: owner plans web with port 80"
  "$TB" plan -f $E/web-old-shape.json
  step "team-b applies worker in the old shape with a new port: accepted, converted, recorded as written in revision 2"
  "$TB" apply -f $E/worker-old-shape.json --request-id b9 "${TEAMB[@]}"
  "$TB" query --from $BEFORE --tenant root/team-b "SELECT name, rev, kind_rev, input_kind_rev, actor, writer, port, ports FROM workload_history WHERE name = 'worker' ORDER BY log_index"
  step "owner moves api to the new shape with two ports"
  "$TB" apply -f $E/api-two-ports.json --request-id s5 | tail -1
  step "a later kind change back to one port, with first_of_list and no fallback: not total"
  "$TB" plan -f $E/kind-workload-r4-not-total.json "${PLATFORM[@]}" | grep -E 'kind change|P030|rejections'
  step "the same with a fallback value: total, but lossy, and the plan says what is lost"
  "$TB" plan -f $E/kind-workload-r4-lossy.json "${PLATFORM[@]}" | grep -E 'kind change|migration|check|lossy|writer|rewrites|~ |rejections'
  step "roll root/demo back to log $ROLL (before crash, the compatible change and the migration), as a plan"
  "$TB" rollback --to $ROLL --out run2/rollback.json
  stop
}

order_b() {
  echo; echo "################ ORDER B: migrate, then query ################"
  start
  setup
  migrate
  step "STEP 5 after the migration, as of $BEFORE (before it): the old columns"
  "$TB" query --as-of $BEFORE "$Q_SHAPE" | tee run2/b-asof-before.txt
  if [ -f "$HERE/run2-a-asof-before.txt" ]; then
    if diff <(grep '^  |' "$HERE/run2-a-asof-before.txt") <(grep '^  |' run2/b-asof-before.txt) >/dev/null; then
      echo "   SAME ROWS as order A's query, which ran before its migration"
    else
      echo "   rows differ from order A's:"; diff <(grep '^  |' "$HERE/run2-a-asof-before.txt") <(grep '^  |' run2/b-asof-before.txt)
    fi
  fi
  step "as of $AFTER (the migration): the new columns"
  "$TB" query --as-of $AFTER "$Q_SHAPE_NEW"
  step "spanning log $BEFORE to now"
  "$TB" query --from $BEFORE "$Q_SPAN"
  step "STEP 5 as of a time: what was failing with R0102, and what depended on api, at the time of log $BEFORE"
  T=$("$TB" query --tsv --as-of $BEFORE "SELECT at FROM changeset ORDER BY log_index DESC LIMIT 1")
  "$TB" query --at "$T" "$Q_FAILING"
  "$TB" query --at "$T" "$Q_DEPENDS"
  step "instances as of $BEFORE and now: the same generation"
  "$TB" query --as-of $BEFORE --tsv "$Q_RUNNING" | sed 's/^/   before  /'
  "$TB" query --tsv "$Q_RUNNING" | sed 's/^/   now     /'
  stop
}

rm -f "$HERE/run2-a-asof-before.txt"
case "$ONLY" in
  a) order_a ;;
  b) order_b ;;
  *) order_a; order_b ;;
esac
rm -f "$HERE/run2-a-asof-before.txt"
echo
echo "== done. Logs: run2/server.log, run2/node.log"
