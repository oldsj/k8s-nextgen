# Node protocol (tracer bullet)

The only contract between implementer A (control plane, fake node) and implementer B (node agent). JSON over HTTP/1.1, UTF-8, `Content-Type: application/json`. Times are RFC 3339 UTC strings. Unknown fields are ignored by both sides. Each side writes its own Go structs from this file; there is no shared Go package.

## Direction and addresses

- **The agent always dials the control plane.** The control plane never connects to a node. The agent polls for assignments and pushes reports.
- The control plane listens on the laptop at `127.0.0.1:7480`.
- The real agent runs as root in the OrbStack machine `nextgen-node` and uses `--server http://host.orb.internal:7480` (verified: a server bound to the laptop's 127.0.0.1 is reachable from the machine at that name). The fake node runs on the laptop and uses `http://127.0.0.1:7480`.
- No authentication. The node is named by `--node` (default: the hostname).

## Identity of an execution

| Field | Set by | Meaning |
|---|---|---|
| `instance_id` | control plane | The instance decision's identity. Stable across placements. |
| `placement_generation` | control plane | Increments every time the scheduler writes a new placement for the instance (new revision, new node, restart). |
| `revision` | control plane | The revision of the declared workload the placement was computed from. |
| `session_id` | agent | A random UUID made at agent start. A restarted agent is a new session. |
| `seq` | agent | Report sequence number, starting at 1 for each session, +1 per report. |

The agent names each container `tb-<instance_id>-g<placement_generation>` (runsc container ID), so two generations never share a container. An observation counts toward current health only if its `instance_id`, `placement_generation` and `session_id` match the control plane's current placement and the node's current session. Anything else is kept as history and marked stale.

## 1. Register

`POST /v1/node/register`

```json
{"node_name": "nextgen-node", "session_id": "6f1c0b2e-...", "agent_version": "tb-0.1",
 "runtime": {"isolation": ["sandbox"], "runsc_version": "release-20261130.0", "arch": "arm64"}}
```

Response `200`:

```json
{"node_id": "node_7c2a...", "session_id": "6f1c0b2e-...", "poll_wait_ms": 20000, "heartbeat_ms": 5000}
```

- The node ID is stable per `node_name`. A register with a new `session_id` makes it the node's current session; reports from older sessions get `stale` back and do not count.
- Registering is idempotent for the same `(node_name, session_id)`.

## 2. Assignments (long poll)

`GET /v1/node/assignments?node_id=node_7c2a...&session_id=6f1c...&since=0&wait_ms=20000`

The server answers at once if its assignment `version` is greater than `since`, otherwise it holds the request until something changes or `wait_ms` passes, then answers with the unchanged set. A plain 1 s poll with `wait_ms=0` is also valid. Response `200`:

```json
{"version": 7,
 "instances": [
   {"instance_id": "obj_9d41...", "placement_generation": 2,
    "workload": {"id": "obj_51aa...", "tenant": "root/demo", "name": "hello", "revision": 3},
    "image": "docker.io/library/busybox:1.37",
    "command": ["sh", "-c", "echo hello from $(uname -sr); exec sleep 86400"],
    "port": 8080,
    "desired": "running"}
 ]}
```

- The list is the node's **complete** desired set. An instance (or generation) the agent runs that is not in the list, or has `desired: "stopped"`, is stopped and deleted.
- `command` may be empty: then the image's own entrypoint and cmd run. `port` is informational in this spike (no readiness check, no networking: containers run with `--network=none`).
- `409` with `{"error": "stale_session"}` means a newer session registered for this node: the agent exits with code 3.

## 3. Reports

`POST /v1/node/reports`

```json
{"node_id": "node_7c2a...", "session_id": "6f1c...", "seq": 12, "sent_at": "2026-12-08T01:02:03Z",
 "observations": [
   {"instance_id": "obj_9d41...", "placement_generation": 2, "revision": 3,
    "container_id": "tb-obj_9d41...-g2",
    "state": "exited",
    "started_at": "2026-12-08T01:02:01Z", "finished_at": "2026-12-08T01:02:02Z",
    "exit_code": 1, "error": "",
    "last_output": ["starting", "FATAL: environment variable DB_HOST is not set"]}
 ]}
```

Response `200`: `{"ack_seq": 12, "stale": [{"instance_id": "obj_...", "placement_generation": 1, "reason": "old_generation"}]}`. `reason` is one of `old_generation`, `old_session`, `unknown_instance`, `retired`.

- **When to report:** at once on every state change of any instance, and every `heartbeat_ms` with the full current set (also when empty). A report carries every instance the agent holds, not only the changed one.
- **Retries:** if a report fails, the agent retries the same body (same `seq`) with backoff of 0.5, 1, 2, 4 s capped at 4 s. The server treats a repeated `(session_id, seq)` as a duplicate and acks it. A gap in `seq` is accepted.
- `last_output`: the last 20 lines of combined stdout and stderr, each cut to 300 bytes.

## Observed states of an instance on the node

```
assigned -> pulling -> starting -> running -> exited      (process ended; exit_code set)
                |          |          \-----> stopped     (stopped because unassigned)
                v          v
              failed     failed                           (error set; no process ran)
```

| State | Meaning | Fields set |
|---|---|---|
| `pulling` | Image download or unpack in progress | — |
| `starting` | Bundle ready, `runsc run` launched, no exit seen yet for 1 s | `started_at` |
| `running` | Process alive 1 s after launch | `started_at`, `last_output` |
| `exited` | Main process ended by itself | `exit_code`, `finished_at`, `last_output` |
| `failed` | Pull, unpack or sandbox creation failed | `error` (the tool's stderr, last 2 KB) |
| `stopped` | Agent stopped it because it was unassigned | `exit_code` if known |

The agent never restarts a container. Restarting is the control plane's decision (a new placement generation). After `exited`, `failed` or `stopped` the agent keeps reporting that terminal state while the instance is still assigned, so a late-joining control plane learns it.

## How the real agent runs an instance (verified on the laptop)

1. `skopeo copy docker://<image> oci:/var/lib/tb/oci:<sha256 of the image string>` (pulls the host's platform).
2. `umoci unpack --image /var/lib/tb/oci:<tag> /var/lib/tb/bundles/<container_id>`.
3. Edit `config.json`: `.process.terminal=false` (required: umoci sets `true`, and runsc then prints nothing), `.process.args=command` when `command` is set, `.hostname=<workload name>`.
4. `runsc --network=none run --bundle <dir> <container_id>` as a child process; its stdout and stderr are the container's; its exit status is the container's exit code (verified: `exit 3` gives 3, SIGKILL gives 137).
5. Stop: `runsc kill <id> SIGTERM`, after 5 s `runsc kill <id> SIGKILL`, then `runsc delete --force <id>`.

## Stub control plane (B builds it, for B's hand-back)

`go run ./internal/nodeagent/cmd/stubcp --listen 127.0.0.1:7481 --scenario <name>` runs on the laptop (the agent in the machine uses `--server http://host.orb.internal:7481`), implements the three endpoints above with fixed answers and prints every request body it receives, one JSON line each, to stdout. It returns version 1 with the scenario's list, and bumps the version when the list changes. Scenarios:

- `hello`: one instance, generation 1, image `docker.io/library/busybox:1.37`, the command above. After 10 s the list becomes empty (expect `stopped`).
- `crash`: one instance, command `["sh","-c","echo starting; echo FATAL: environment variable DB_HOST is not set >&2; exit 1"]` (expect `exited`, `exit_code` 1, both lines in `last_output`).
- `badimage`: image `docker.io/library/does-not-exist-tb:0` (expect `failed` with skopeo's error text).
- `regen`: `hello` at generation 1, then after 8 s the same `instance_id` at generation 2 (expect g1 `stopped`, g2 `running`, two container IDs).

B hands back when all four transcripts match, saved under `internal/nodeagent/testdata/<scenario>.jsonl`.

## Changes

- 2026-12-08 00:12 (A): **Unknown node after a control-plane restart.** The control plane keeps node sessions in memory, so after it restarts it answers `GET /v1/node/assignments` and `POST /v1/node/reports` for a node it does not know with `404 {"error": "unknown_node"}`. The agent then registers again **with the same `session_id`** (the session is the agent process, which did not restart) and carries on; its next report must carry every instance it holds, as usual. An agent that ignores this keeps retrying and is not seen until it restarts; nothing else changes. The fake node implements it.
- 2026-12-08 00:20 (A, from B's notes in `vm/PROTOCOL-NOTES.md`): the agent also treats `404` or `409` with `unknown_session` the same way, and retries a failed report with the same `seq` after registering again. Only `409 stale_session` ends the agent. B's agent implements both.
