# Tracer bullet

Throwaway prototype for one end-to-end path of the design: a workload is declared, planned and applied through a single-member raft log into SQLite, placed by a scheduler, run in gVisor on a Linux machine, observed, and given an outcome that `view` and `explain` show. Results and every decision it forced: [docs/research/spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md).

## Run it

```
cd experiments/tracer-bullet
./demo.sh            # real node: the agent runs containers in gVisor in the OrbStack machine nextgen-node
./demo.sh --fake     # fake node on the laptop, no machine needed
```

The real run needs OrbStack with the machine `nextgen-node` running (create and set it up once with `vm/setup.sh`). If the machine is missing or stopped, `demo.sh` says so and exits. Each run builds `bin/tb` (and `bin/tb-linux-arm64` for the machine), starts the control plane on `127.0.0.1:7480` with a fresh `run/` directory, starts the node, then:

1. plans `examples/hello.json` (busybox printing `hello from $(uname -sr)`, then sleeping),
2. plans and applies a broken changeset to show rejections (P0101, P0102, P0103),
3. applies `hello` and waits for its outcome: converged after it has run for 3 s,
4. retries the same request ID and gets the original result back,
5. prints the combined view: declaration, decisions, observations, the container's output, outcome,
6. applies `examples/crash.json`, which exits 1 at once, and prints the R0102 diagnosis,
7. explains `crash`: the chain of log entries from declaration to diagnosis,
8. applies an image that does not exist (R0101) and `hello-world` as a `lifecycle: job` workload.

It stops the server and the agent and removes the node's `tb-*` containers when it ends. Logs: `run/server.log`, `run/node.log` (fake) or `vm/run-agent.sh log` (real).

`./stretch.sh` runs the harder scenarios on the fake node: lose the apply reply, `kill -9` and restart the server on the same files, retry the request ID, supersede a change before it converges, delete as retirement, put a name again and get a new identity, with a node that reports late.

## The pieces

| Path | What |
|---|---|
| `cmd/tb` | one binary: `server`, `fakenode`, `agent`, `plan`, `apply`, `delete`, `view`, `explain` |
| `internal/store` | raft (go.etcd.io/raft/v3) single member, `raft.db`, apply loop into `state.db` |
| `internal/model` | seed kinds, validation from the kind object, diff, references, rejections |
| `internal/controllers` | node sessions and observations (in memory), scheduler, outcome controller, diagnoses |
| `internal/api` | client API and node API on one listener |
| `internal/cli`, `internal/fakenode` | the CLI and a scripted node |
| `internal/nodeagent`, `internal/runtime`, `vm/` | the real node agent (skopeo, umoci, runsc) and the machine's setup |
| `PROTOCOL.md` | the node protocol |

CLI by hand, with a server running: `bin/tb plan -f examples/hello.json`, `bin/tb apply -f examples/hello.json --request-id x1`, `bin/tb view workload hello`, `bin/tb explain workload hello`, `bin/tb delete workload hello --request-id x2`.
