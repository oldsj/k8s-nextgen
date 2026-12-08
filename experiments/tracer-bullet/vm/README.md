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

## Round 3: networking, readiness, memory (what A needs to know)

- The agent now gives every container its own network namespace (`--network=sandbox`, the default; `TB_AGENT_FLAGS=--network=none` restores round 1). It registers `runtime.network = {cidr: 10.88.0.0/24, gateway: 10.88.0.1, cidr6: fd54:9f6f:1b55:1::/64}`. It uses an assigned IPv4 `address` from that /24, or picks one itself. Every instance also gets an IPv6 `address6` derived from its `instance_id`. Both addresses stay the same across generations.
- It reads the protocol's section 4 fields: `ports`, `readiness`, `memory_bytes`, `address`, `peers` (written to `/etc/hosts`, `address6` too if given), `env`, `lifecycle`. It reports `address`, `address6`, `ready`, `readiness` (with per-port `ipv4` results), `processes`, `memory`, `oom` and `evidence` (what was checked and when).
- Run it against the real server exactly as before: `vm/run-agent.sh start` (the default server is `http://host.orb.internal:7480`).
- `vm/run-agent.sh stop` now also removes `tb-*` network namespaces and `/sys/fs/cgroup/tb/tb-*`.
- What it sets up once on the machine: IPv4 and IPv6 forwarding, the nft table `ip tb_nat` (masquerade 10.88.0.0/24), the dummy interface `tb0` with `fd54:9f6f:1b55::1`, and the cgroup `/sys/fs/cgroup/tb`.

## Prove the agent against the stub control plane

```sh
vm/stub-test.sh hello      # also: crash, badimage, regen, job; prints PASS or FAIL, exit 0 on PASS
vm/restart-test.sh         # kill the agent mid-run, restart it: same container re-reported by a new session
vm/cp-restart-test.sh      # stub down 6 s (report retried with the same seq), fresh stub (re-register, same session), another session registers (agent exits 3)
```

Each writes the stub's transcript (one JSON line per request with its response) to `internal/nodeagent/testdata/<scenario>.jsonl` and the agent's log beside it. The stub listens on `127.0.0.1:7491`; it can be run alone with `go run ./internal/nodeagent/cmd/stubcp --scenario hello`.

Round 3 scenarios (same script): `ready` (port 8080 accepts: ready), `wrongport` (declares 8080, listens on 9090: not ready, `listening: [9090]`, `runsc ps`), `late` (ready, then not ready when the listener goes), `oom` (64 MiB limit, allocator as PID 1: `exited` 137, `oom.killed`, peak = limit), `oomhelper` (a child is OOM-killed, PID 1 lives on: `running`, `oom.killed`), `peers` (two instances: client reaches api by name over IPv4, by IPv6 address, and the internet through SNAT), `restart3` (generation 2 of the same instance keeps both addresses). `vm/mem-test.sh <cg|cgswap|ignore|helper> [MiB]` runs the raw runsc memory experiments without the agent.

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
