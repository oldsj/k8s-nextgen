# The node: an OrbStack machine with gVisor, and the node agent

Implementer B's part of the tracer bullet. The agent is `internal/nodeagent` (loop and wire structs) and `internal/runtime` (skopeo, umoci, runsc). It is standard library only. `cmd/tb` runs it as `tb agent`; `internal/nodeagent/cmd/agent` is the same agent as its own binary.

## Set up the machine (once; safe to rerun)

```sh
vm/setup.sh        # creates nextgen-node if missing, installs skopeo umoci jq, gVisor release-20261130.0, prints versions, runs `runsc do echo ok`
```

## Run the agent against the real control plane

```sh
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-linux-arm64 ./cmd/tb
bin/tb server --dir run &                                     # listens on 127.0.0.1:7480
vm/run-agent.sh start                                         # = start bin/tb-linux-arm64 http://host.orb.internal:7480
bin/tb apply -f examples/hello.json --request-id demo-1
vm/run-agent.sh log                                           # agent log since the last start
vm/run-agent.sh stop                                          # kill the agent, force-delete every tb-* container, wipe state
```

`vm/run-agent.sh start [binary] [server]` runs `<binary> agent --server <server> --node nextgen-node` as root in the machine, detached (`setsid`), logging to `/var/lib/tb/agent.log`. Other subcommands: `kill` (the agent only; containers keep running, for the restart test), `status`, `log [N]`. Extra agent flags go in `TB_AGENT_FLAGS`.

## Prove the agent against the stub control plane

```sh
vm/stub-test.sh hello      # also: crash, badimage, regen, job; prints PASS or FAIL, exit 0 on PASS
vm/restart-test.sh         # kill the agent mid-run, restart it: same container re-reported by a new session
vm/cp-restart-test.sh      # stub down 6 s (report retried with the same seq), fresh stub (re-register, same session), another session registers (agent exits 3)
```

Each writes the stub's transcript (one JSON line per request with its response) to `internal/nodeagent/testdata/<scenario>.jsonl` and the agent's log beside it. The stub listens on `127.0.0.1:7481`; it can be run alone with `go run ./internal/nodeagent/cmd/stubcp --scenario hello`.

These scripts run `vm/run-agent.sh stop` first, which kills any agent in the machine, so do not run them while a demo is using the real node.

## Where things are in the machine

| Path | What |
|---|---|
| `/var/lib/tb/oci` | one OCI layout; each image string is a tag (sha256 of the string) |
| `/var/lib/tb/bundles/<container_id>` | unpacked bundle per container |
| `/var/lib/tb/logs/<container_id>.log` | the container's stdout and stderr (kept after removal) |
| `/var/lib/tb/state/<container_id>.json`, `.exit` | the agent's record and the exit status, read back after an agent restart |
| `/run/tb-runsc` | runsc's `--root`; use `runsc --root /run/tb-runsc list` |
| `/var/lib/tb/agent.log`, `agent.pid` | the agent |

Container IDs are `tb-<instance_id>-g<placement_generation>`.

Findings, timings and open questions: `vm/NODE-NOTES.md`. A proposed protocol addition: `vm/PROTOCOL-NOTES.md`.
