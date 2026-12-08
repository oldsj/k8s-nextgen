#!/usr/bin/env bash
# kill -9 the server at three points of one apply (fault injection added to the
# verifier's copy: TB_CRASH=before-commit|after-commit|before-reply), restart on the
# same files, retry the same request ID, and check the result is one changeset with one outcome.
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
build >/dev/null || exit 1
for point in before-commit after-commit before-reply; do
  echo; echo "=================== crash point: $point"
  fresh
  TB_CRASH=$point start_server || { echo "server failed"; continue; }
  start_fake fake-node ""
  sleep 0.5
  echo "-- apply (server will SIGKILL itself at $point):"
  apply_raw cp-1 "$TBDIR/examples/hello.json"
  wait $SERVER_PID 2>/dev/null; SERVER_PID=""
  echo "-- after crash: applied_index $(q "select value from meta where key='applied_index'"), raft entries $(qr 'select count(*) from entries'), changesets $(q 'select count(*) from changesets')"
  start_server || { echo restart failed; continue; }
  grep 'store: restart' "$RUN/server.log" | tail -1
  echo "-- retry same request ID:"
  apply_raw cp-1 "$TBDIR/examples/hello.json"
  CS=$(q "select id from changesets where request_id='cp-1'")
  echo "-- changesets with request cp-1: $(q "select count(*) from changesets where request_id='cp-1'"); workload rows named hello: $(q "select count(*) from objects where kind='workload' and name='hello'")"
  echo "-- outcome of $CS after up to 15 s:"
  outcome "$CS" 15 | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" done:", d["done"], [(t["name"], t["state"], t.get("detail")) for t in d["targets"]])'
  echo "-- outcome rows for $CS: $(q "select count(*) from objects where kind='outcome' and json_extract(fields,'\$.changeset_id')='$CS'")"
  echo "-- placement/instance rows: $(q "select kind||':'||json_extract(fields,'\$.desired') from objects where kind in ('placement','instance')" | tr '\n' ' ')"
  echo "-- view:"; "$TB" view workload hello | sed -n '1,8p'
  cleanup_all; NODE_PID=""; SERVER_PID=""
done
