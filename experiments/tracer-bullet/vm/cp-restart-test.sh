#!/usr/bin/env bash
# Control-plane restart and stale-session test against the stub.
# 1. The stub dies for 6 s: the agent retries its report with the same seq.
# 2. A fresh stub (knows no node) answers 404 unknown_node: the agent registers
#    again with the SAME session and the retried report lands.
# 3. Another session registers for the node: the agent's next poll gets 409
#    stale_session and the agent exits with code 3.
# Transcripts: testdata/cprestart-1.jsonl, cprestart-2.jsonl, cprestart.agent.log.
set -uo pipefail
cd "$(dirname "$0")/.."
td=internal/nodeagent/testdata
M=${TB_MACHINE:-nextgen-node}
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-agent-linux-arm64 ./internal/nodeagent/cmd/agent || exit 1
go build -o bin/stubcp ./internal/nodeagent/cmd/stubcp || exit 1
vm/run-agent.sh stop >/dev/null
bin/stubcp --scenario steady --duration 60s > $td/cprestart-1.jsonl 2>/dev/null &
s1=$!; sleep 0.3
vm/run-agent.sh start bin/tb-agent-linux-arm64 http://host.orb.internal:7491
sleep 8; echo "== stub down"; kill $s1; sleep 6
echo "== fresh stub up"
bin/stubcp --scenario steady --duration 40s > $td/cprestart-2.jsonl &
s2=$!; sleep 8
sess=$(jq -r 'select(.path=="/v1/node/register") | .req.session_id' $td/cprestart-1.jsonl | head -1)
sess2=$(jq -r 'select(.path=="/v1/node/register") | .req.session_id' $td/cprestart-2.jsonl | head -1)
[ "$sess" = "$sess2" ] && echo "PASS same session $sess re-registered" || echo "FAIL session $sess vs $sess2"
echo "== another session registers"
curl -s -XPOST 127.0.0.1:7491/v1/node/register -d '{"node_name":"'$M'","session_id":"intruder-session"}'; echo
for i in $(seq 30); do sleep 1; orb -m $M -u root bash -c 'kill -0 $(cat /var/lib/tb/agent.pid) 2>/dev/null' || break; done
orb -m $M -u root bash -c 'kill -0 $(cat /var/lib/tb/agent.pid) 2>/dev/null' && echo "FAIL agent still running" || echo "agent gone after ${i}s"
vm/run-agent.sh log | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<host-ip>/g' > $td/cprestart.agent.log
grep -E 'retry|registering again|registered|stale_session' $td/cprestart.agent.log
kill $s2 2>/dev/null; vm/run-agent.sh stop >/dev/null
