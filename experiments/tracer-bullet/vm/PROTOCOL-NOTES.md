# Protocol notes from implementer B

PROTOCOL.md worked as written for every stub scenario. One gap, and how the agent fills it with the smallest difference.

## 1. The control plane forgets the node (its own restart)

**Problem.** PROTOCOL.md says `409 stale_session` means a newer session registered, and the agent exits with code 3. It does not say what happens when the control plane does not know the node or session at all, which is what a control plane that keeps nodes in memory says after its own restart. A's server answers `404 {"error": "unknown_node"}` on assignments and reports. Exiting there would kill every agent on every control-plane restart; treating it as `stale_session` would be wrong.

**What the agent does (built, works against A's server and the stub).** On `404` or `409` whose body contains `unknown_node` or `unknown_session`, on any call but register, the agent registers again with the **same** `session_id` and carries on. A failed report is then retried with the same `seq` (only `node_id` is refreshed, in case it changed). It is not a new session: no containers are touched, and `seq` keeps counting.

**Proposed sentence for PROTOCOL.md, section 1:** "A `404 {"error": "unknown_node"}` (or `unknown_session`) on assignments or reports means the control plane has forgotten the node, for example after its restart; the agent registers again with the same `session_id` and continues. Only `409 stale_session` ends the agent."

Evidence: `internal/nodeagent/testdata/cprestart-2.jsonl` (404, register with the same session, report seq 6 retried and acked) and a manual run against `tb server` restarted under a running agent (same session, seq continued).

## 2. Smaller things the protocol leaves to the agent (no change needed)

- **Jobs.** A's assignment carries `lifecycle`; the agent ignores it. A process that ends is `exited` with its `exit_code` either way, and the control plane decides that exit 0 of a job is success. `hello-world` works this way end to end.
- **`starting` can be skipped in effect.** A process that ends within the first second goes `starting -> exited` and may never be `running`. A crash after 0.13 s did exactly that.
- **Terminal states after an agent restart.** An exit that happens while the agent is down is still reported, with its real exit code and finish time (the exit status is written by a shell outside the agent). If the agent dies while an instance is `pulling`, the new agent starts the pull again for the same container ID rather than reporting `failed`.
- **`stopped` carries the signal's exit code**, 143 for SIGTERM (busybox `sleep` as PID 1 under gVisor dies on SIGTERM; it does not ignore it as PID 1 would on Linux) and 137 for SIGKILL.
