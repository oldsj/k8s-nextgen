#!/usr/bin/env bash
# ADR 0004 (one writer): can another actor change a person's workload? And which changeset
# does a superseded outcome name when two later changes land before the controller runs?
set -uo pipefail
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
build >/dev/null || exit 1
X=$TBDIR/examples
fresh; start_server   # no node: nothing converges, outcomes stay progressing until superseded
apply_raw w-1 $X/hello.json owner >/dev/null
echo "-- alice changes owner's workload:"; apply_raw w-2 $X/hello-v2.json alice
echo "   writer now: $(q "select writer, revision from objects where kind='workload' and name='hello'")"
echo "-- alice deletes it:"
curl -s -w ' HTTP%{http_code}\n' -X POST -H 'X-Actor: alice' -d '{"request_id":"w-3","changeset":{"changes":[{"op":"delete","kind":"workload","name":"hello"}]}}' $TB_SERVER/v1/apply
sleep 1
q "select json_extract(fields,'\$.changeset_id'), json_extract(fields,'\$.state'), json_extract(fields,'\$.superseded_by') from objects where kind='outcome' order by log_index"
