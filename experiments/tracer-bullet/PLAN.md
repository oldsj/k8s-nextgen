# Tracer bullet: plan

One documented command on the laptop declares a workload from a public image, plans, applies, waits for the outcome, and prints the view, with the container's output from gVisor (`runsc`) in a Linux machine on the laptop. Throwaway prototype: one Go module, one binary `tb` with modes. Read `experiments/OVERNIGHT.md`, `PROTOCOL.md` (the node contract) and design.md's State store, Data model and API, Outcomes and diagnoses first. Use CONTEXT.md's terms.

## Verified by the planner (23:48–00:05)

- OrbStack machine **`nextgen-node`** (Ubuntu 24.04 arm64, kernel shared with OrbStack) is running. gVisor **release-20261130.0** installed from the release tarball (`releases/release/20261130.0/aarch64/gvisor.tar.bz2`, sha512 checked; the old per-binary `latest/` URLs now 404). `runsc`, `containerd-shim-runsc-v1` and the `gvisor-bin/` directory sit in `/usr/local/bin/`. Default platform (systrap) works; no flags needed beyond `--network=none`.
- `runsc --network=none do echo hi` works. Image to container without a daemon: `skopeo copy` + `umoci unpack` (apt packages), then `runsc run` on the bundle. `.process.terminal` must be set to `false` or the output is lost. `exit 3` gives exit status 3; `uname -sr` inside prints `Linux 4.19.0-gvisor`.
- The machine reaches the laptop's `127.0.0.1` server at `host.orb.internal`; the laptop reaches the machine at `nextgen-node.orb.local`. OrbStack mounts the laptop's filesystem at the same paths inside the machine, so a cross-compiled binary in this folder runs there directly.
- Libraries: `go.etcd.io/raft/v3` (latest v3.7.0; single member = `raft.StartNode(cfg, []raft.Peer{{ID: 1}})`, then the Ready loop: persist entries and HardState, apply `CommittedEntries`, `ApplyConfChange` for conf entries, `Advance`). `modernc.org/sqlite` (pure Go, so the whole binary cross-compiles with `CGO_ENABLED=0`). Check both with Context7 before coding.

## The demo (A owns `demo.sh`)

`experiments/tracer-bullet/demo.sh` (real node) or `demo.sh --fake` (fake node, macOS only). It builds `bin/tb` and `bin/tb-linux-arm64`, starts `tb server` on a fresh `run/` directory, starts the node (`vm/run-agent.sh` or `tb fakenode`), runs the CLI steps below, then stops both. Expected output, roughly:

```
== plan: tb plan -f examples/hello.json
plan for root/demo (read at log index 3)
  + workload hello (new)
      image    docker.io/library/busybox:1.37
      command  sh -c "echo hello from $(uname -sr); exec sleep 86400"
      port     8080
  references: none   rejections: none
== apply: tb apply -f examples/hello.json --request-id demo-1733
committed changeset cs_4 at log index 5, actor owner, tenant root/demo
  hello rev 1  progressing  placed on nextgen-node, generation 1
  hello rev 1  progressing  node reports pulling
  hello rev 1  converged    running 3.0 s at generation 1 (session 6f1c, seq 6)
== retry with the same request ID
committed changeset cs_4 at log index 5 (replayed: the original result)
== view: tb view workload hello
workload hello  obj_51aa  tenant root/demo
  declared   rev 1 by owner in cs_4: image busybox:1.37, port 8080, calls []
  decision   placement gen 1 on nextgen-node by scheduler (facts: only node, session 6f1c)
  decision   instance obj_9d41 desired running
  observed   running, 2 s old, tb-obj_9d41-g1, session 6f1c seq 7, counts toward health
  output     hello from Linux 4.19.0-gvisor
  outcome    cs_4 converged
```

With R0102 done, demo.sh also applies `examples/crash.json` and prints the diagnosis in the design's format (`error[R0102]: the main process exits on start`, exit code, run time, last output).

## Data model

Kinds: a seed changeset at first start writes two kind objects, `kind` and `workload`, whose `fields` hold a tiny schema (field name, type, required, default). Validation reads the `workload` kind object, not a Go struct. Decision and observed kinds (`placement`, `instance`, `outcome`, `diagnosis`, `node`) are hard-coded and unvalidated.

`workload` fields: `image` (string, required), `command` (list of string, optional), `port` (int 1–65535, optional), `calls` (list of references to `workload`, default `[]`), `isolation` (enum, only `sandbox`, default `sandbox`).

Object: `{id, tenant, kind, class, name, revision, fields, writer, changeset, log_index}`. `id` is `obj_` + 16 random hex chars, assigned by the leader before proposing. `class` is `declared` or `decision`. Tenant is a path string, `root/demo` in the demo.

Decisions, each with `belongs_to` = the workload's id:

- `placement`: `{workload_id, revision, instance_id, node_id, generation, facts: {node_name, session_id, registered_at, reason}}`, writer `scheduler`.
- `instance`: `{workload_id, revision, placement_generation, node_id, desired: running|stopped}`, writer `scheduler`.
- `outcome`: `{changeset_id, target_id, target_revision, state: progressing|converged|failed|superseded, superseded_by?, evidence: {observation copy}, diagnosis_id?}`, writer `outcome`. One per changeset target.
- `diagnosis`: `{code, target_id, instance_id, generation, started_at, ended_at?, facts: {exit_code, run_seconds, last_output, node_name}}`, writer `outcome`.

Observations are not in the log (ADR 0028): the server keeps them in memory, keyed by `(instance_id, generation)`, stamped with `node_id, session_id, seq, received_at`, and marked stale or `unknown` after 15 s without a report.

## Log entry (JSON in `raftpb.Entry.Data`)

```json
{"v": 1, "proposal": "p_8f3a", "type": "seed|changeset|decision",
 "tenant": "root/demo", "actor": "owner", "request_id": "demo-1733", "changeset_id": "cs_4", "cause": "apply",
 "rows": [{"op": "insert|update|retire", "id": "obj_51aa", "tenant": "root/demo", "kind": "workload",
           "class": "declared", "name": "hello", "revision": 1, "belongs_to": null,
           "fields": {"image": "...", "calls": []}, "writer": "owner"}],
 "refs": [{"from_id": "obj_51aa", "path": "calls[0]", "target_kind": "workload", "target_name": "api", "target_id": null}],
 "result": {"changeset_id": "cs_4", "revisions": [{"id": "obj_51aa", "name": "hello", "revision": 1}]}}
```

The leader evaluates once and proposes results; the apply loop writes rows mechanically, never re-validates. `proposal` lets the proposer wait for its entry to be applied.

## SQLite schema (`run/state.db`, WAL, `synchronous=NORMAL`)

```sql
CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);              -- applied_index, written in every apply txn
CREATE TABLE objects(id TEXT PRIMARY KEY, tenant TEXT, kind TEXT, class TEXT, name TEXT,
  revision INTEGER, belongs_to TEXT, fields TEXT /*JSON*/, writer TEXT, changeset TEXT,
  log_index INTEGER, retired INTEGER DEFAULT 0);
CREATE UNIQUE INDEX objects_name ON objects(tenant, kind, name) WHERE retired = 0 AND class = 'declared';
CREATE TABLE history(id TEXT, revision INTEGER, tenant TEXT, kind TEXT, class TEXT, name TEXT,
  op TEXT, fields TEXT, writer TEXT, changeset TEXT, actor TEXT, cause TEXT, log_index INTEGER,
  PRIMARY KEY(id, revision));
CREATE TABLE refs(from_id TEXT, path TEXT, target_kind TEXT, target_name TEXT, target_id TEXT,
  PRIMARY KEY(from_id, path));                                         -- target_id NULL = unresolved
CREATE TABLE changesets(id TEXT PRIMARY KEY, tenant TEXT, actor TEXT, request_id TEXT,
  content_hash TEXT, result TEXT, log_index INTEGER, UNIQUE(actor, request_id));
```

The Raft log persists to `run/raft.db` (a second SQLite file, `synchronous=FULL`): `entries(idx PRIMARY KEY, term, type, data)` and `hardstate(term, vote, commit)`. On restart: load into `raft.MemoryStorage`, `RestartNode`, and skip committed entries at or below `meta.applied_index`.

## Client HTTP API (A)

Every request carries `X-Actor` (CLI default `owner`) and `X-Tenant` (default `root/demo`); both are recorded in the changeset row and history.

| Call | Body or query | Answer |
|---|---|---|
| `POST /v1/plan` | changeset `{"changes":[{"op":"put|delete","kind":"workload","name":"hello","fields":{...}}]}` | `{read_index, diff:[{op:create|update|retire, kind, name, id, from_revision, fields:{f:{old,new}}}], refs:[{from,path,to,state:resolved|unresolved}], rejections:[{code,path,message}], warnings:[]}` |
| `POST /v1/apply` | `{"request_id": "...", "changeset": {...}}` | `200 {changeset_id, log_index, revisions, replayed}`; `422 {rejections}`; `409` same request ID with different content |
| `GET /v1/changesets/{id}/outcome?wait_s=60` | | `{changeset_id, targets:[{target_id,name,revision,state,evidence,diagnosis}]}`; holds until no target is `progressing` or the wait ends |
| `GET /v1/view/workload/{name}` | | `{declaration, decisions:{placement, instance, outcomes, diagnoses}, observations:[{..., age_s, counts}], output}` |
| `GET /v1/explain/workload/{name}` | | `{chain:[{step, object_id, revision, writer, summary}], diagnosis}` |

Admission: one global mutex around plan-validate-propose-wait-applied, for changesets and controller decisions alike. Apply re-plans; it does not take a plan ID. Rejection codes: `P0101` missing required field, `P0102` wrong type, `P0103` unknown field, `P0201` delete of a workload still referenced (names the referrer). Plus the node API in PROTOCOL.md on the same listener.

## Controllers (A, goroutines in `tb server`)

- **Scheduler**, on each apply and every 2 s: for each live workload whose current placement is missing or at an older revision, propose one decision entry with a placement (generation + 1) and an instance on the one registered node. No node: do nothing (outcome stays progressing). On retirement: instance `desired: stopped`.
- **Outcome**: at apply, propose `progressing` for each target. Converged when an observation at the current generation and session has been `running` for at least 3 s; failed on `exited` or `failed` at the current generation, opening a diagnosis; superseded when a later changeset changes the target first. It copies the deciding observation into `evidence`.
- **R0102** (the main process exits on start): `exited` within 10 s of `started_at`. Facts: exit code, run seconds, last output, node. `R0101` (image cannot be pulled) from `failed` during `pulling`, if time allows.

## Package layout and ownership

```
experiments/tracer-bullet/
  go.mod, go.sum            A   module tracerbullet, go 1.26; A creates it in its first 5 minutes
  cmd/tb/main.go            A   modes: server, fakenode, agent (calls nodeagent.Main), plan, apply, view, explain, delete
  internal/store/           A   raft node, raft.db, apply loop, state.db, narrow interface
  internal/model/           A   seed kinds, validation, diff, references
  internal/api/             A   client API and node API handlers, observation cache
  internal/controllers/     A   scheduler, outcome, diagnoses
  internal/cli/             A   HTTP client and printing
  internal/fakenode/        A   scripted node on the same protocol
  examples/  demo.sh  bin/  run/   A
  internal/nodeagent/       B   agent loop; func Main(args []string) error; own wire structs
  internal/nodeagent/cmd/agent/, cmd/stubcp/, testdata/   B
  internal/runtime/         B   skopeo, umoci, config.json patch, runsc run/kill/delete, output ring
  vm/                       B   setup.sh (idempotent install), run-agent.sh, FINDINGS.md
```

One module. B uses the standard library only and shells out to `skopeo`, `umoci` and `runsc`. If B needs a dependency, B does not touch `go.mod`: it lists the `go get` line in its hand-back. B builds with `CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -o bin/tb-agent-linux-arm64 ./internal/nodeagent/cmd/agent` until A's `cmd/tb` has the agent mode. Neither edits the other's files; questions go to the supervisor.

## Implementer A (control plane, CLI, fake node). Start about 00:20.

1. **Store (to T+30).** go.mod, raft single member with the Ready loop, raft.db, apply loop into state.db with `applied_index` in the same transaction, seed changeset. Done when `tb server` starts twice on the same `run/` and the seed is applied once (`sqlite3 run/state.db 'select * from meta'`).
2. **Plan and apply (to T+55).** Model validation from the kind object, diff, refs, rejections; `/v1/plan`, `/v1/apply` with request-ID replay; CLI `plan` and `apply --no-wait`. Done when a second apply with the same ID prints `replayed`, and a missing `image` gives `P0101`.
3. **Node API, scheduler, fake node (to T+75).** Register, assignments long poll, reports with the observation cache; scheduler decisions; `tb fakenode --script hello=ok,crash=exit:1` (behavior keyed by workload name, default `ok`: pulling 0.3 s, then running with two fake output lines). Done when the fake node logs its assignment and the server holds a `running` observation at generation 1.
4. **Outcome, view, demo (to T+90, about 01:50). Milestone 1.** Outcome controller, outcome wait in `apply`, `view`, `demo.sh --fake`. Done when `demo.sh --fake` prints converged and the view. Write the first findings into the results note.
5. **Failures on the fake node (to T+120).** Scripts `exit:1` (exits after 0.5 s with output lines) and `late:20s` (holds reports); R0102 with facts; stale marking for old generations and sessions; minimal explain.
6. **Integrate the real node (when B hands back, by 03:30 at the latest). Milestone 2.** Add the `agent` mode to `cmd/tb`, cross-compile, run `demo.sh` against `vm/run-agent.sh`. Done when the real demo prints `hello from Linux 4.19.0-gvisor` in the view and `crash.json` gives R0102 with exit code 1.
7. **Then, in order:** delete as retirement (instance stopped, outcome reports it), R0101 from the real `badimage`, stretch: design.md demonstration step 7 against the fake node (apply, drop the reply, kill and restart the server, put `hello` again after a delete so it has a new identity, let the `late` fake node report for the old instance, then explain the original changeset).

## Implementer B (node agent, Linux machine). Start about 00:20.

1. **Machine (to T+20).** `vm/setup.sh`: create `nextgen-node` if missing (`orb create ubuntu:noble nextgen-node`), apt install `bzip2 skopeo umoci jq`, install gVisor release-20261130.0 from the tarball with its sha512, print versions. Never touch other OrbStack machines. Done when it runs clean twice and `runsc --network=none do echo ok` prints ok.
2. **Runtime (to T+50).** `internal/runtime`: pull (cache by image string), unpack, patch config, run with output ring of 20 lines and a log file under `/var/lib/tb/logs`, stop, exit code. Done when a small check program runs the hello and crash commands in the machine and prints the right exit codes and lines.
3. **Agent (to T+90).** `internal/nodeagent`: register, long poll, reconcile the complete set by container ID, reports on change and on heartbeat with `seq`, retries with the same `seq`, exit 3 on `stale_session`. Build `stubcp`. `vm/run-agent.sh start [binary] [server]` runs the agent as root in the machine in the background (`orb -m nextgen-node -u root <abs binary> agent --server <server> --node nextgen-node`, log to `/var/lib/tb/agent.log`; defaults `bin/tb-linux-arm64`, `http://host.orb.internal:7480`); `vm/run-agent.sh stop` kills it and force-deletes every `tb-*` runsc container. demo.sh calls both.
4. **Hand-back (by T+105, about 02:05).** All four stubcp scenarios pass (PROTOCOL.md); transcripts saved. Report to the supervisor: commands, any `go get` lines, gaps. A integrates.
5. **After hand-back:** help A integrate (answers through the supervisor), then measure and write into `vm/FINDINGS.md`: cold and warm pull time, time from `runsc run` to first output line, memory of an idle sandbox, any gVisor surprise. Then a restart test: kill the agent mid-run, restart it, show the new session and what happens to the old container.

## What to cut first

In order: step 7 stretch; delete as retirement; R0101; explain; Raft restart recovery (start each demo on a fresh `run/`, keep the applied index in the transaction); long poll (plain 1 s poll); the heartbeat (report on change only). Never cut: the Raft log in the write path, request-ID replay, plan rejections as data, generation and session on reports, the real node.

## Integration

A integrates. B hands back to the supervisor when the agent passes the stub. A adds `case "agent": nodeagent.Main(args)` in `cmd/tb/main.go`, builds `bin/tb-linux-arm64`, and changes `demo.sh` to start it with `vm/run-agent.sh`. A protocol disagreement is settled by PROTOCOL.md; if it is silent, A decides and notes it.

## Results note: `docs/research/spike-tracer-bullet.md` (A writes it, as it goes; B's findings come from `vm/FINDINGS.md`)

Sections: the questions (does the design's path hold end to end; what did the thin slice force); the setup (laptop, OrbStack machine, gVisor release, Go and library versions, exact commands); results (the demo transcript, timings from apply to converged on fake and real nodes, pull and start times, a table of what worked); what could not be verified; **decisions the ADRs leave open** (every one the prototype made, each with what was chosen and why). Expected entries, extend as found: log entry format; identity format; table layout; how unresolved references are stored; canonical diff; where request IDs are scoped and how long kept; tenant name format; what the kind bootstrap contains and whether decision kinds need kind objects; what "converged" means with no readiness check (running 3 s); no restart by the node, restart as a new generation; which facts a placement copies; observation expiry period; poll versus stream for nodes; execution identity and container naming; who writes the first `progressing` outcome; whether decisions share admission with changesets. Then "What this means for the ADRs" (ADR and sentence to change) and how to rerun.

## Risks to watch

- OrbStack shares one kernel across machines; gVisor's systrap works there today but a different kernel may not. Fallback: a Lima VM named `nextgen-node` (vz, Ubuntu 24.04), same setup script.
- etcd-io/raft's bootstrap and restart are easy to get subtly wrong (conf change entry, HardState order); cut restart before it eats the schedule.
- Integration slips past 03:30: the fake node demo is the floor, and the stub transcripts plus a manual `curl` against the real agent show the rest.
