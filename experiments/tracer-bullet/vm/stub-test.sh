#!/usr/bin/env bash
# Run the agent in the machine against the stub control plane for one scenario.
#   vm/stub-test.sh <hello|crash|badimage|regen|job>
# Saves the transcript to internal/nodeagent/testdata/<scenario>.jsonl; exits 0 on PASS.
set -uo pipefail
cd "$(dirname "$0")/.."
sc=${1:?scenario}
mkdir -p bin internal/nodeagent/testdata
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-agent-linux-arm64 ./internal/nodeagent/cmd/agent || exit 1
go build -o bin/stubcp ./internal/nodeagent/cmd/stubcp || exit 1
vm/run-agent.sh stop >/dev/null
bin/stubcp --listen 127.0.0.1:7491 --scenario "$sc" > "internal/nodeagent/testdata/$sc.jsonl" &
stub=$!
sleep 0.3
vm/run-agent.sh start bin/tb-agent-linux-arm64 http://host.orb.internal:7491 >/dev/null
wait $stub; rc=$?
vm/run-agent.sh log | sed -E 's/(192\.168|0\.250)\.[0-9]+\.[0-9]+/<host-ip>/g' > "internal/nodeagent/testdata/$sc.agent.log"
vm/run-agent.sh stop >/dev/null
exit $rc
