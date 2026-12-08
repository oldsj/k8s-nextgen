#!/usr/bin/env bash
# Round 3 break attempts that need no real node: dependency cycle, three-deep chain and
# its fix order, restart backoff over many failures. Port 7496.
set -uo pipefail
export TB_PORT=${TB_PORT:-7496}
. "$(dirname "$0")/lib.sh"
trap cleanup_all EXIT
wl() { echo "{\"op\":\"put\",\"kind\":\"workload\",\"name\":\"$1\",\"fields\":{\"image\":\"docker.io/library/busybox:1.37\",\"port\":8080,\"ready_within_s\":3,\"calls\":$2 ${3:-}}}"; }
diags() { q "select h.log_index, w.name, json_extract(h.fields,'\$.code'), h.revision, coalesce(json_extract(h.fields,'\$.ended_at'),'open'), coalesce(json_extract(h.fields,'\$.end_reason'),''), json_extract(h.fields,'\$.facts.cause_workload') from history h join objects w on w.id=h.belongs_to where h.kind='diagnosis' order by h.log_index"; }

cycle() {
  echo "== a calls b, b calls a; neither ever listens on its port"
  cleanup_all; fresh; start_server; start_fake fake-node "a=listen:9999,b=listen:9999"; sleep 0.5
  F=$(cs "{\"changes\":[$(wl a '["b"]'),$(wl b '["a"]')]}" cy)
  "$TB" plan -f $F | grep -E 'references|warning|W02' | head -4
  "$TB" apply -f $F --request-id cy1 | tail -3
  sleep 6; diags
  echo "-- view a / view b (now + diagnosis):"; "$TB" view workload a | grep -E '^  now|diagnosis|caused|deepest' ; "$TB" view workload b | grep -E '^  now|diagnosis|caused|deepest'
  echo "-- explain a:"; "$TB" explain workload a | sed -n '/open diagnosis/,$p' | head -12
}

chain() {
  echo; echo "== c calls b calls a; a exits on start (needs DB_HOST); then fix a"
  cleanup_all; fresh; start_server; start_fake fake-node "a=needenv:DB_HOST,b=waitfor:a,c=waitfor:b"; sleep 0.5
  F=$(cs "{\"changes\":[$(wl a '[]'),$(wl b '["a"]'),$(wl c '["b"]')]}" ch)
  "$TB" apply -f $F --request-id ch1 >/dev/null
  sleep 7; diags
  echo "-- explain c:"; "$TB" explain workload c | sed -n '/open diagnosis/,$p' | head -14
  echo "-- fix a (DB_HOST):"
  F2=$(cs "{\"changes\":[$(wl a '[]' ',"env":["DB_HOST=db"]')]}" ch2)
  "$TB" apply -f $F2 --request-id ch2 | tail -1
  for i in $(seq 30); do sleep 1; n=$(q "select count(*) from objects where kind='diagnosis' and json_extract(fields,'\$.ended_at') is null"); [ "$n" = 0 ] && break; done
  echo "-- diagnoses after the fix (ended_at in order?):"; diags
  q "select w.name, json_extract(h.fields,'\$.ended_at') from history h join objects w on w.id=h.belongs_to where h.kind='diagnosis' and json_extract(h.fields,'\$.ended_at') is not null order by json_extract(h.fields,'\$.ended_at')"
}

backoff() {
  echo; echo "== restart backoff over many failures (server --backoff 20ms, crash exits 0.8 s after start)"
  cleanup_all; fresh; SERVER_FLAGS="--backoff 20ms" start_server; start_fake fake-node "crash=exit:1"; sleep 0.5
  "$TB" apply -f "$TBDIR/examples/crash.json" --request-id bo1 >/dev/null
  for i in $(seq 120); do sleep 1; g=$(q "select json_extract(fields,'\$.placement_generation') from objects where kind='instance'"); [ "${g:-0}" -ge 13 ] && break; done
  echo "after ${i} s: generation $g"
  q "select revision, json_extract(fields,'\$.placement_generation'), json_extract(fields,'\$.failures'), json_extract(fields,'\$.restart_reason'), at from history where kind='instance' order by revision" | tail -14
  echo "diagnosis entries: $(q "select count(*) from history where kind='diagnosis'")"
  "$TB" view workload crash | grep -E 'times in a row|next retry|^  now|decision   instance'
}

for s in ${1:-cycle chain backoff}; do $s; done
