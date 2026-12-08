#!/usr/bin/env bash
# Agent restart test against the stub: start the agent, let `steady` run,
# kill the agent (containers stay), start it again (new session), and check
# that the new session re-reports the same container (same started_at) and
# that exactly one tb- container exists. Transcript: testdata/restart.jsonl.
set -uo pipefail
cd "$(dirname "$0")/.."
td=internal/nodeagent/testdata
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-agent-linux-arm64 ./internal/nodeagent/cmd/agent || exit 1
go build -o bin/stubcp ./internal/nodeagent/cmd/stubcp || exit 1
vm/run-agent.sh stop >/dev/null
bin/stubcp --listen 127.0.0.1:7491 --scenario steady --expect-sessions 2 --duration 30s > $td/restart.jsonl &
stub=$!
sleep 0.3
vm/run-agent.sh start bin/tb-agent-linux-arm64 http://host.orb.internal:7491
sleep 10
echo "== kill the agent"; vm/run-agent.sh kill
sleep 3
echo "== restart"; t0=$(date +%s)
vm/run-agent.sh start bin/tb-agent-linux-arm64 http://host.orb.internal:7491
wait $stub; rc=$?
echo "== containers after restart"; orb -m "${TB_MACHINE:-nextgen-node}" -u root runsc --root /run/tb-runsc list
n=$(orb -m "${TB_MACHINE:-nextgen-node}" -u root runsc --root /run/tb-runsc list -quiet | grep -c '^tb-')
[ "$n" = 1 ] || { echo "FAIL: $n tb- containers, want 1"; rc=1; }
orb -m "${TB_MACHINE:-nextgen-node}" -u root cat /var/lib/tb/agent.log | tail -n 40 | sed -E 's/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/<host-ip>/g' > $td/restart.agent.log
vm/run-agent.sh stop >/dev/null
exit $rc
