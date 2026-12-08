# Node notes (implementer B): the agent, gVisor facts, timings, open questions

For A to merge into `docs/research/spike-tracer-bullet.md`. (The plan called this file `vm/FINDINGS.md`.) All numbers come from one OrbStack Linux machine on the laptop (Apple M2, Ubuntu 24.04 arm64, kernel shared with OrbStack's VM, 8 GB given to the machine), gVisor release-20261130.0 on its default systrap platform, skopeo 1.13.3, umoci 0.4.7. One machine, small samples: read them as orders of magnitude.

## What the agent does

- **Starts** with a new random session ID, reloads what a previous session left on the machine, registers, and long-polls its complete desired set (`since`, `wait_ms` from the register answer).
- **Reconciles by container ID** `tb-<instance_id>-g<placement_generation>`: an ID in the set and not held is pulled and started; an ID held and not in the set (or `desired: stopped`) is stopped and removed. A new generation of the same instance is a new container; the old one is stopped. The agent never restarts a container.
- **Runs an instance:** `skopeo copy docker://<image> oci:/var/lib/tb/oci:<hash of the image string>` (skipped when the tag is already in the layout), `umoci unpack`, patch `config.json` (`process.terminal=false`, `process.args` when the command is set, `hostname` = workload name), then `runsc --root /run/tb-runsc --network=none run --bundle ... <id>` in the foreground **inside a detached shell** (`setsid sh -c 'runsc run ... >> log 2>&1; echo $? > <id>.exit'`). The container's output goes to a log file; its exit status to a file.
- **Reports** every held instance at once on any state change and every `heartbeat_ms` (also when empty), with `seq` +1 per report, `started_at`, `finished_at`, `exit_code`, `error` (tool stderr, last 2 KB) and `last_output` (last 20 lines of the log file, each cut to 300 bytes). A failed report is retried with the same body and `seq`, backoff 0.5, 1, 2, 4 s. States: `pulling`, `starting`, `running` (alive 1 s after launch), `exited`, `failed`, `stopped`.
- **Stops** with `runsc kill SIGTERM`, `SIGKILL` after 5 s, `runsc delete --force`, then removes the bundle and its record; the log file stays. A `stopped` observation is sent once, then the instance is dropped.
- **Survives its own restart.** Because containers run under their own session, killing the agent (even `kill -9`) leaves them running. The new agent reads `/var/lib/tb/state/*.json` and `runsc list`, adopts each running container as `running` with its original `started_at`, reads the exit file of any that ended while it was down (real exit code and finish time), registers with a new session, and re-reports at once (20 ms after start). Nothing is restarted or duplicated. A `tb-` container with no record is removed. An instance that was still `pulling` is started over.
- **Survives the control plane's restart.** `404 unknown_node` makes it register again with the same session (`vm/PROTOCOL-NOTES.md`). `409 stale_session` makes it exit with code 3.
- `--network=none` for every container. Outbound networking was not cheap (below), so the demo has none.

## Proof

| Check | Result | Transcript (`internal/nodeagent/testdata/`) |
|---|---|---|
| stub `hello`: running with `hello from Linux 4.19.0-gvisor`, then `stopped` (143) when unassigned | PASS | `hello.jsonl` |
| stub `crash`: `exited`, exit 1, both lines in `last_output` | PASS | `crash.jsonl` |
| stub `badimage`: `failed` with skopeo's error | PASS | `badimage.jsonl` |
| stub `regen`: g1 running, g1 stopped, g2 running, two container IDs | PASS | `regen.jsonl` |
| stub `job` (stretch): `hello-world` with no command, `exited` 0 with "Hello from Docker!" | PASS | `job.jsonl` |
| agent killed and restarted: new session re-reports the same container, same `started_at`, one `tb-` container | PASS | `restart.jsonl` |
| container killed while the agent is down: new session reports `exited` 137 with the real finish time | PASS | `restart-exit.jsonl` |
| stub down 6 s: report retried with the same seq; fresh stub: re-register with the same session; another session registers: agent exits 3 within one long poll | PASS | `cprestart-1.jsonl`, `cprestart-2.jsonl` |
| against A's real `tb server` (port 7482, separate run dir): hello converged, crash R0102 exit 1, badimage R0101 with skopeo's text, hello-world job converged, agent restart, server restart, delete stops the container | all worked | (manual run; CLI output in B's hand-back) |

## Timings

| What | Measured | Notes |
|---|---|---|
| Cold pull, busybox:1.37 (2 MB) | 1.0 s | skopeo into an empty OCI layout |
| Cold pull, nginx:1.27-alpine (21 MB) | 4.4 s | home connection, one sample |
| Cold pull, python:3.13-slim (42 MB) | 2.2 s | one sample; network variance dominates |
| Re-pull of an image already in the layout | 0.6–0.7 s | skopeo still fetches the manifest; the agent skips it entirely (0 ms) when its tag is present |
| umoci unpack | 0.25–0.34 s busybox, 0.46 s nginx, 1.13 s python (147 MB rootfs) | per container, every start |
| `runsc run` to first output line | 20–63 ms (12 runs) | busybox `echo` |
| Assignment received to `running` reported, warm image | 1.4 s | 0.25 s unpack, then the protocol's 1 s rule |
| Agent start to registered | 9–20 ms | |
| Agent start to first report | 10–25 ms | after a restart, this report already carries the adopted running container |
| `tb apply` to converged, real node, warm image | 5.0 s | 1.5 s to running, plus the outcome controller's 3 s running rule |
| Crash detected (`exit 1`) | 0.13 s after launch | |
| Stop: SIGTERM to exit | about 0.12 s | `exec sleep` as PID 1 dies on SIGTERM under gVisor (143) |
| SIGKILL to exit | 9 ms | 137 |
| Memory of one idle sandbox (busybox `sleep`) | RSS 30 MB `runsc-sandbox` + 12 MB `runsc-gofer` = 45 MB summed | the machine's used memory moved by only about 9 MB when it was deleted, so much of the RSS is shared or page cache |

## gVisor facts hit

- **Output is lost with a terminal.** umoci writes `process.terminal: true`; runsc then prints nothing to the redirected stdout. The agent sets it to `false` (the planner found this too).
- **stdout and stderr overwrite each other in a log file opened without `O_APPEND`.** With `runsc run > log 2>&1`, a container's `echo hi; echo err >&2` left only `err` in the file: the sandbox writes each host descriptor at its own offset. Opening the log with `>>` fixes it.
- **`runsc wait` gives the exit status once.** A second `runsc wait` on the same container says "sandbox no longer running and its exit status is unavailable". An agent that runs containers detached and dies would lose the exit code. Hence the detached shell that writes the exit status to a file.
- **`runsc run --detach` returns in about 30 ms**, but the agent does not use it (exit status above).
- **runsc's state directory follows `XDG_RUNTIME_DIR`** (`/run/user/0/runsc` in an `orb -u root` shell). An agent restarted from a different environment would not see its own containers. The agent passes `--root /run/tb-runsc` on every call.
- **`--bundle` must be absolute**: a relative path fails in the gofer with "failed to open directory /proc/<pid>/root/bundles/...".
- **PID 1 inside the sandbox dies on SIGTERM** even without a handler (busybox `sleep`), so the 5 s SIGKILL fallback was never needed in these runs.
- **Networking.** `--network=none` works. `runsc do` with the default sandbox network reached the internet (it builds its own network namespace). `runsc run --network=host` gave "Network is unreachable" inside the container, and busybox has no `/etc/resolv.conf` to begin with; `run` with sandbox networking needs a prepared network namespace (a CNI step). Not cheap tonight, so cut.
- `uname -sr` in the sandbox prints `Linux 4.19.0-gvisor`, whatever the host kernel.
- Default platform systrap worked under OrbStack's shared kernel with no flags.

## Decisions the design and ADR 0013 leave open (what the agent chose)

1. **How a node keeps an instance alive across an agent restart.** ADR 0013 says nothing about who parents the sandbox. Chosen: each container under its own session with the exit status written to a file; the agent is only an observer and can die at any time. A real build would use a shim (containerd's `containerd-shim-runsc-v1` ships in the release) or the agent's own small per-instance supervisor.
2. **What a node persists.** Chosen: a JSON record per container plus the exit file. The node is the only holder of "what is running here" between sessions; the control plane learns it again from the first report. Open: should re-registration carry the full inventory instead of waiting for the first report?
3. **Image identity.** The agent caches by image string, so a moved tag is never re-pulled, and it does not report the digest it ran. Open: does the placement pin a digest (the declaration resolved at plan time) or does the node resolve it? The observation should carry the digest either way.
4. **Image cache and garbage collection.** One shared OCI layout per node; nothing is ever deleted. Open: who evicts images and logs, and when.
5. **Unpacking per container.** Every start unpacks a fresh bundle (0.25–1.1 s here). A snapshotting store (overlay over a shared unpacked image) would cut start time; ADR 0013's "scale to zero, resume in seconds" depends on this.
6. **Output.** Chosen: a log file per container, kept after removal, with the last 20 lines in each report. Open: retention, size limits, and whether output is an observation at all or a separate stream.
7. **Running means alive 1 s.** No readiness check exists (`port` is informational), so `running` is a timer. Open: readiness as the node's job or the control plane's.
8. **Stop grace period.** Fixed 5 s. Open: a declared field, and whether `stopped` with 143 versus 137 matters to an outcome.
9. **Isolation class on the wire.** The agent registers `isolation: ["sandbox"]` and the runsc version; nothing checks the class at placement. Open: placement should match the declared class against what the node registered.
10. **Networking for Sandbox instances.** Not built. Open: who creates the network namespace (the agent through CNI, or runsc's own), and how ADR 0023's per-tenant proxy reaches into it.
11. **Resource limits.** None set; the OCI spec from umoci has no limits. Open: where CPU and memory limits come from and how the node enforces them for a sandbox (cgroups around the sandbox, as runsc does).
12. **Unknown containers on a node.** Chosen: a `tb-` container with no record is removed at agent start. Open: report them instead, so the control plane can decide.
13. **Job versus service.** The node does not need to know: it reports `exited` with the code; A's control plane reads `lifecycle` to call exit 0 a success.

## What this means for the ADRs

- **ADR 0013, Consequences**: add "The node runs each sandbox under a supervisor that outlives the node agent, so an agent restart neither stops nor duplicates instances and an exit while the agent is down is still reported with its code." (The spike shows the plain `runsc` CLI needs this: its exit status can be read only once.)
- **ADR 0013, Consequences**: add "Starting a Sandbox instance from a pulled image took about 0.3 to 1.5 s on the laptop, dominated by unpacking the image; the sandbox itself starts in tens of milliseconds and holds about 30 to 45 MB when idle." (The supervisor checks the wording against the results note.)
- **ADR 0013**: the sentence about the first build inheriting gVisor's limits could name networking: "A Sandbox instance needs a network namespace prepared for it; without one it has no network."

## Not verified

- An x86-64 node, and any kernel other than OrbStack's. Only arm64 images.
- Private registries and authentication; large images; many instances on one node.
- The SIGKILL fallback after 5 s (SIGTERM always worked).
- `vm/setup.sh`'s install branch (gVisor was already installed by the planner; the script detected it and skipped the download; it checks the tarball's sha512 file).
- Report retry against A's server (tested against the stub only).

## How to rerun

See `vm/README.md`: `vm/setup.sh`, then `vm/stub-test.sh <hello|crash|badimage|regen|job>`, `vm/restart-test.sh`, `vm/cp-restart-test.sh`.
