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
3. applies `hello` and waits for its outcome: converged once the node reports it ready (round 3: port 8080 accepts connections; round 1 used "running for 3 s"),
4. retries the same request ID and gets the original result back,
5. prints the combined view: declaration, decisions, observations, the container's output, outcome,
6. applies `examples/crash.json`, which exits 1 at once, and prints the R0102 diagnosis,
7. explains `crash`: the chain of log entries from declaration to diagnosis,
8. applies an image that does not exist (R0101) and `hello-world` as a `lifecycle: job` workload.

It stops the server and the agent and removes the node's `tb-*` containers when it ends. Logs: `run/server.log`, `run/node.log` (fake) or `vm/run-agent.sh log` (real).

`./stretch.sh` runs the harder scenarios on the fake node: lose the apply reply, `kill -9` and restart the server on the same files, retry the request ID, supersede a change before it converges, delete as retirement, put a name again and get a new identity, with a node that reports late.

## Round 2: history and kind changes (`demo2.sh`)

```
./demo2.sh        # both orders, fake node, port 7481, state in run2/
./demo2.sh a      # order A only: query, then migrate
./demo2.sh b      # order B only: migrate, then query
```

The design's demonstration steps 5 and 6, on the fake node. Two sources write workloads: `owner` in `root/demo` (`api`, `web` which calls `api`, `crash`) and `team-b` in `root/team-b` (`worker`, `batch`). The actor `platform` in tenant `root` changes the `workload` kind twice: revision 2 adds `stop_grace_s` (compatible, no migration); revision 3 renames `port` to `ports` and makes it a list, with a migration (`examples/round2/kind-workload-r3-migration.json`). Order A queries first and migrates after; order B migrates first and queries the past after. Both show: the design's example queries (every workload failing with R0102, what depends on `api`, the instances running at a point); an as-of query before the migration with the old columns, identical whichever order it ran in; one after with the new columns; a query spanning the migration that names its schema and marks cells `(absent)`; the plan that refuses the change without a migration and the plan that lists every rewritten object in both tenants and the writers still on the old shape; no restart caused by the migration. Order A also applies an old-shape changeset after the migration (accepted, converted, warned), shows a later kind change refused as not total and then flagged as lossy, one writer per object enforced, and a rollback of `root/demo` to before both kind changes, as a plan.

New commands:

- `tb query [--as-of N | --at TIME] [--from N] [--tsv] "SELECT ..."`: read-only SQL over the logical schema. Tables: one per kind (`workload`, `placement`, `instance`, `outcome`, `diagnosis`) with columns `id, tenant, name, rev, writer, changeset, log_index, kind_rev`, `belongs_to` for decisions, then the kind's fields as of the read point; `<kind>_history` with `--from` (every revision in the span, in its own shape); `reference`, `changeset`, `kind`; and `observation` for current reads only. The surface is in `internal/query/query.go`'s package comment.
- `tb rollback --to N [--out file]`: the plan for rolling a tenant back to log index N, converted forward through every kind migration since.
- A kind change is an ordinary `tb plan` / `tb apply` of `{"op":"put","kind":"kind","name":"workload","fields":{...},"migration":{"steps":[...]}}` with `--tenant root`.

## Round 3: readiness, memory and dependencies (`demo3.sh`)

```
./demo3.sh          # real node (gVisor, with per-instance networking), port 7482, state in run3/
./demo3.sh --fake   # fake node on the laptop
```

The design's demonstration step 4: break something five ways and get a diagnosis for each, in the design's message format (`error[CODE]`, the source line, typed facts, `help:`, retries, `more:`). In order:

1. `examples/badimage.json`: an image that does not exist, **R0101**.
2. `examples/crash.json`: a process that exits on start, **R0102**, then restarted with backoff (5 s, doubling).
3. `examples/round3/listener.json`: declares port 8080, serves 9090, **R0105** after its `ready_within_s` (8 s), with the port it does listen on and the fix.
4. `examples/round3/hog.json`: allocates 200 MiB under `memory_mib: 64`, **R0106** with the limit, the peak and what was killed.
5. `examples/round3/deps.json`: `web` calls `api`; `api` exits because `DB_HOST` is not set. The plan warns (W0201); `api` fails with R0102; `web` starts, waits for `api`, and fails with **R0107**, whose message follows the reference and shows `api`'s diagnosis as the deepest cause. `tb view workload web` and `tb explain workload web` show the same chain.

Then the fixes: `api-fixed.json` (adds `DB_HOST`): `api` converges and `web` becomes ready by itself, with no new decision about `web`, and its R0107 ends; `listener-fixed.json` (declares 9090) and `hog-fixed.json` (`memory_mib: 512`) converge and their diagnoses end. The last step queries every diagnosis with when it opened and ended. The diagnoses of `badimage` and `crash` stay open, and `crash`'s view shows its failures in a row and the next retry.

What round 3 added: readiness from the node's probe replaces the "running for 3 s" rule; `memory_mib`, `ready_within_s` and `env` on the workload kind; addresses assigned by the control plane from the subnet the node announces, and peers written into `/etc/hosts`; restarts as new placement generations with backoff; diagnoses that open and end (`internal/controllers/health.go`); the cause followed along references; plan warnings for calls to workloads that are not ready (`W0201`, `W0202`). Protocol additions are in `PROTOCOL.md`, section 4. `tb server --no-restart` turns restarts off (`demo2.sh` uses it, so round 2's generations stay put) and `--backoff` sets the first wait.

## The pieces

| Path | What |
|---|---|
| `cmd/tb` | one binary: `server`, `fakenode`, `agent`, `plan`, `apply`, `delete`, `view`, `explain`, `query`, `rollback` |
| `internal/store` | raft (go.etcd.io/raft/v3) single member, `raft.db`, apply loop into `state.db` |
| `internal/model` | seed kinds, validation from the kind object, diff, references, rejections; `kindchange.go` (kind changes, migrations), `rollback.go` (round 2) |
| `internal/query` | the logical schema and read-only SQL, as of a log index (round 2) |
| `internal/controllers` | node sessions and observations (in memory), scheduler (placement, addresses, restarts), outcome controller; `health.go` (round 3): readiness status, diagnoses that open and end, the cause along references |
| `internal/api` | client API and node API on one listener |
| `internal/cli`, `internal/fakenode` | the CLI (`diag.go`: diagnosis messages) and a scripted node; the fake node's behaviors (`listen:9090`, `oom:200`, `needenv:DB_HOST`, `waitfor:api`, `exit:1`, `fail`, `late:12s`) resolve against the assignment, so a fix changes what it does |
| `internal/nodeagent`, `internal/runtime`, `vm/` | the real node agent (skopeo, umoci, runsc) and the machine's setup |
| `PROTOCOL.md` | the node protocol |

CLI by hand, with a server running: `bin/tb plan -f examples/hello.json`, `bin/tb apply -f examples/hello.json --request-id x1`, `bin/tb view workload hello`, `bin/tb explain workload hello`, `bin/tb delete workload hello --request-id x2`.
