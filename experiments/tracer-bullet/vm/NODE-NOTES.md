# Node notes (implementer B): the agent, gVisor facts, timings, open questions

For A to merge into `docs/research/spike-tracer-bullet.md`. (The plan called this file `vm/FINDINGS.md`.) All numbers come from one OrbStack Linux machine on the laptop (arm64 laptop, Ubuntu 24.04 arm64, kernel shared with OrbStack's VM, 8 GB given to the machine), gVisor release-20261130.0 on its default systrap platform, skopeo 1.13.3, umoci 0.4.7. One machine, small samples: read them as orders of magnitude.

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

## Round 3

Round 3 covers the node side of three diagnoses: a declared port the process never listens on, running out of memory, and a dependency that is not ready. It adds per-instance networking under gVisor, the readiness probe, memory limits with out-of-memory evidence, fresh evidence in every report, and restart without losing the address. The setup is the same OrbStack machine as round 1, with gVisor release-20261130.0 (systrap) and kernel 7.2 (OrbStack's), on arm64. All numbers come from that one VM on a laptop. Code: `internal/runtime/net.go`, `internal/runtime/cgroup.go`, and additions to `runtime.go` and `internal/nodeagent/agent.go`. Wire fields: `PROTOCOL.md` section 4, plus B's additions listed below.

### Proof (stub on port 7491, `vm/stub-test.sh <scenario>`, transcripts in `internal/nodeagent/testdata/`)

| Scenario | What it shows | Result |
|---|---|---|
| `ready` | busybox `nc -lk -p 8080`: `running`, `ready: true`, with `address`, `address6` and `evidence` | PASS |
| `wrongport` | declares 8080 but listens on 9090: `ready: false`, reason `port 8080: connection refused at fd54:…`, `listening: [9090]`, `processes` from `runsc ps`, never ready | PASS |
| `late` | listens after 3 s and stops listening at 8 s: ready goes false, true, false, and each change is reported at once | PASS |
| `oom` | 64 MiB limit, 1 MiB every 20 ms as PID 1: `exited` 137, `oom.killed`, count 1, peak 67108864 = limit | PASS |
| `oomhelper` | the allocator is a child; PID 1 survives: `running`, `oom.killed`, output "Killed / helper ended with 137" | PASS |
| `peers` | `client` reaches `api` by name over IPv4 (/etc/hosts from `peers`), by IPv6 address, and `http://example.com` through SNAT | PASS |
| `restart3` | generation 2 of the same instance: same `address` and `address6`, ready again | PASS |
| `hello`, `crash`, `badimage`, `regen` (round 1) | still pass with networking on | PASS |

Also rerun after the round-3 changes: `job`, `restart-test.sh` (the agent is killed and restarted, and the new session re-reports the same container) and `cp-restart-test.sh`. All passed. Integration: A's `demo3.sh` ran against this agent at about 06:04 UTC. The agent log shows OOM kills (137, `oom_kill=1`, peak = 64 MiB, 207–235 ms after launch), readiness changes and new generations restarting.

### How networking under gVisor was made to work

For each container, before `runsc run`, the agent runs plain `ip` commands. There is no CNI plugin.

1. `ip netns add tb-<container id>`.
2. A veth pair: `tbh<11 hex>` on the host and `eth0` in the namespace, MTU 1500.
3. In the namespace: `lo` up, then `eth0` gets `<ULA>/128 nodad`, a route to `fe80::1`, and `fd54:9f6f:1b55::/48 via fe80::1`. For IPv4 it gets `10.88.0.N/32`, `10.88.0.1 scope link` and `default via 10.88.0.1`.
4. On the host side: `fe80::1/64` and `10.88.0.1/32` on every host veth, plus `<ULA>/128 dev tbh… src fd54:9f6f:1b55::1` and `10.88.0.N/32 dev tbh…`.
5. The OCI spec's `linux.namespaces` network entry gets `"path": "/var/run/netns/tb-<id>"`, and runsc runs with `--network=sandbox` (the default). runsc copies the addresses, routes and MTU of `eth0` into netstack, removes the addresses from the host-side view of the namespace, and moves packets over an AF_PACKET socket.
6. `/etc/hosts` (own name, then `peers`) and `/etc/resolv.conf` (the node's non-loopback nameservers) are written into the rootfs.

Once per agent start, the agent:

- sets `net.ipv4.ip_forward=1` and `net.ipv6.conf.all.forwarding=1`;
- creates the nft table `ip tb_nat` with `ip saddr 10.88.0.0/24 oifname != "tbh*" masquerade`;
- creates a dummy interface `tb0` holding the node's own address in the cluster prefix, `fd54:9f6f:1b55::1`;
- creates the cgroup `/sys/fs/cgroup/tb`.

Stopping a container deletes its namespace, which removes the veth pair and the routes.

The ULA /48 `fd54:9f6f:1b55::/48` is 40 random bits, picked once. Instances use `fd54:9f6f:1b55:1::/64`. The low 64 bits of an instance's address are sha256(instance_id), so the address is the same in every generation and would be the same on any node.

What the attempts showed, in order:

| Attempt | Result |
|---|---|
| `runsc run` with umoci's spec (a network namespace with no path) | Only loopback inside: runsc made a fresh, empty namespace. This is why round 1 had no network. |
| `--network=host` (round 1) | "Network is unreachable" inside. |
| Namespace path in the spec plus a veth | Works at once. Inside, `ip addr` shows the scraped `eth0` with both addresses; the node gets "hi" from `nc` over IPv6 and IPv4 in 10–17 ms. |
| Instance routes `::/0` via `fe80::1` | Inside, `wget http://[2606:4700:4700::1111]/` hung until its 4 s timeout: a ULA has no IPv6 path to the internet. With only the /48 routed, it fails in 29 ms with "Network is unreachable", and names fall back to IPv4. |
| Instance routes only the /48 | The node's probe to the instance timed out (`timeout after 500ms`) while IPv4 worked. The node chose its OrbStack ULA on `eth0` as the source, and the instance had no route back to it. Fix: give the node an address in the cluster prefix (`tb0`) and add `src` to the host route. |
| Instance to instance, IPv6, with forwarding off | Refused (nc rc=1). With `net.ipv6.conf.all.forwarding=1` it works, and routing goes veth to veth on the node. Turning forwarding on did not disturb the machine's own IPv6 (systemd-networkd handles router advertisements itself; the kernel's `accept_ra` was already 0, and the default route stayed). |
| Outbound IPv4 through SNAT | Works: `http://example.com` and `https://api.github.com/zen` from inside. DNS needed a `resolv.conf`: busybox has none, and the machine's own resolver is OrbStack's, reachable from the sandbox. |
| Writing `/etc/resolv.conf` into the rootfs after the sandbox started | Not seen inside. With the default `--overlay2=root:self`, files must be written before start. |

Other facts:

- **runsc container IDs match by prefix.** `runsc kill tb-nettest` failed with "id "tb-nettest" is ambiguous and could refer to multiple containers" while `tb-nettest2` existed. The protocol's `tb-<instance>-g1` is a prefix of `-g10` to `-g19`. The two rarely coexist, but a real build needs IDs that are not prefixes of each other.
- The same `fe80::1` and `10.88.0.1` on every host veth is fine on Linux and keeps each instance's configuration identical.
- No GSO, XDP or MTU flags were needed. The MTU is the veth's 1500; throughput was not measured.

### The readiness probe

- **Interval and timeout:** a probe every `period_ms` (1000) with `timeout_ms` (500), from launch until the process ends. `ready` = the state is `running` (alive 1 s) **and** every declared port accepts. A port accepts when a TCP connect from the node's root namespace to `[address6]:port` completes within the timeout. Each port is also probed at the IPv4 address, reported as `ipv4`.
- **When not ready:** at most every 5 s the agent runs `runsc exec <id> cat /proc/net/tcp /proc/net/tcp6` and reports the ports in state LISTEN as `listening`, plus up to 10 lines of `runsc ps` as `processes`. Both need the image to have `cat`; a `scratch` image returns `listening_error`.
- **If the process listens on IPv4 only,** the reason says "accepts at the IPv4 address … only: the process listens on IPv4 only". busybox `nc -l` listens on both families in gVisor, so this case was not hit.
- **What a TCP connect misses:**
  - In gVisor the sentry's netstack completes the handshake as soon as a socket listens; the application need not call `accept`. A listener that is deadlocked, or an HTTP server that answers 500, counts as ready.
  - It checks the path from the node only. It does not check the path a peer, the gateway or a future eBPF or mesh path would use.
  - It says nothing about TLS or protocol.
- **Timings:**
  - Launch to ready: 1008–1201 ms in 7 runs; 4037 ms when the listener started after 3 s. It is bounded below by the protocol's 1 s running rule; the port itself accepts about 100 ms after launch.
  - A listener going away was reported within one period (5.0 s after it became ready, as scripted).

### Memory and out-of-memory under runsc (`vm/mem-test.sh`, then the agent)

The allocator was busybox `awk` keeping 1 MiB strings, one every 20 ms. The limit was 64 MiB.

| Setup | What happened |
|---|---|
| OCI `memory.limit` only; runsc creates `/sys/fs/cgroup/<id>` (`memory.max`=64 MiB, `memory.swap.max`=max) | **No OOM kill in 60 s.** The process reached 1560 MiB and the cgroup's `swap.current` reached 1.5 GiB (the machine has 9 GB of swap). `memory.events`: max 9749, oom_kill 0. |
| `memory.limit` = `memory.swap` (swap.max=0) | Exit status **137** about 2.3 s after start. `memory.events` oom_kill 1. Kernel: "Memory cgroup out of memory: Killed process N (gvisor_sentry) … shmem-rss:53896kB". The application had printed 48 MiB: about 16 MiB of the 64 MiB went to the sandbox itself. |
| `--ignore-cgroups` | No limit at all (1736 MiB at 60 s). **gVisor enforces nothing itself**, even though the spec's limit shows inside: `/proc/meminfo` MemTotal = 65536 kB, `free` = 64. |
| Child allocator, PID 1 `sh` waiting | Only the child died: the shell printed "Killed" and "allocator ended with 137", the sandbox ran on, and runsc exited 0. |

Who kills what:

- The **host kernel's memcg OOM killer** does the killing. gVisor has no OOM killer of its own.
- Under systrap, each application address space is a host stub process also named `gvisor_sentry`, a child of the sandbox. The kernel picks the stub with the most shmem-rss, which is the biggest application process. The sentry sees that process die by signal 9: the main process gives exit 137, and a child gives 137 to its parent.
- The sandbox as a whole survived in both runs. That the kernel never picks the sentry itself was observed, not guaranteed.

What the agent sees, and where the evidence is:

- **Exit status:** 137, which is the same as any SIGKILL. Only the cgroup tells them apart.
- **Evidence:**
  - `memory.events` `oom_kill`, and `memory.peak` (= the limit).
  - `dmesg`, with a host PID that does not map to a sandbox PID.
  - runsc's debug log (only with `--debug`): "Signal 9, PID: 1" and "application exiting with killed by signal 9", never the word OOM.
  - `runsc events` was not tried.
- **Which process was killed** is therefore not known from the node: `oom.process` and `oom.pid` stay empty.
- **A cgroup that runsc creates is deleted the moment `runsc run` returns,** taking the evidence with it. So the agent creates `/sys/fs/cgroup/tb/<id>` itself (memory.max, swap.max=0) and passes it as `linux.cgroupsPath`. runsc joins it and leaves it, so `memory.events` and `memory.peak` are still readable after death. The agent removes the cgroup when it removes the container.
- **Speed:** with the agent, launch to exit 137 took 1.64 s. The OOM count and the exit were seen on the same 200 ms tick and reported at once. With an allocator that does not sleep, the sandbox died 119 ms after `runsc run`.

### Fresh evidence

- Every observation now carries `evidence: {checked_at, check, runsc_state_at, runsc_state}`.
  - The exit file is checked every 200 ms. `runsc state` (an exec) runs once a second per live container.
  - At agent start, each adopted container gets `check: "agent start: runsc state \"running\", exit file absent"` with that moment's time.
- Every report also carries `agent_started_at`.
- `readiness.last_probe_at` and `memory.sampled_at` say how old the probe and memory facts are.
- A control plane can thus refuse an observation whose `checked_at` is older than its dwell time. The verifier's break 9 needs that on A's side.

### Restart without losing the address

- A new generation of an instance waits until every other generation of that instance has stopped and its namespace is gone. Then it sets up the same IPv6 address (from `instance_id`) and the same IPv4 (A's `address`, or the agent's pick reused).
- In `restart3`, the address was dark for about 1.8 s: g1 was unassigned at 21.47, removed at 21.62, g2 was launched at 22.07 and ready at 23.27.

### Timings

| What | Measured |
|---|---|
| Namespace, veth and addresses per container (`ip` called 15 times) | 5–119 ms, median about 35 ms (24 runs) |
| Node setup once (sysctls, nft, tb0, cgroup) | 6–10 ms |
| Unpack (unchanged) | 270–600 ms |
| Launch to first output | 42–84 ms |
| Launch to ready | 1.0–1.2 s (the 1 s rule dominates) |
| Node to instance TCP connect | 10–17 ms with `nc` |
| OOM: launch to exit 137, 64 MiB at 50 MiB/s | 1.64 s |
| Restart: address dark | about 1.8 s |

### Open decisions and gaps in the design, ADR 0013 and ADR 0023

1. **Who allocates an instance's address.** The design says the address follows the instance through moves, so the control plane must own it. A's protocol has the control plane assign IPv4 from a per-node /24, while the IPv6 comes from the node (a hash of the instance ID). That is the reverse of the design's priorities. The IPv6 address should be in the instance decision; the node-local IPv4 can stay a node matter.
2. **The node needs an address in the cluster prefix.** Without one, its own traffic to instances (probes, and later the L7 proxy and DNS) uses a source the instance cannot route back to. Neither the design nor ADR 0023 mentions a node address inside the /48.
3. **Instances get no IPv6 default route.** Inside, only the cluster /48 is routed; with `::/0`, IPv6-first clients hang on AAAA answers. ADR 0023 should say so: IPv6 inside never reaches the internet, and outbound goes over the per-instance IPv4 SNAT.
4. **IPv4-only listeners.** Software that binds `0.0.0.0` is unreachable at the instance's IPv6 address. The probe names this case, but the design says nothing about it. The options are a diagnosis, a per-instance IPv4 that peers may use, or translation at the node.
5. **Restart keeps the address, so generations cannot overlap.** A rollout that keeps the address leaves it dark for seconds (1.8 s here). A surge rollout needs a second address. The design should say which one "the address follows the instance" means.
6. **Memory includes the sandbox.** About 16 MiB of a 64 MiB limit went to gVisor itself. Does the declared memory number include that, or does the node add it on top? Swap must also be switched off explicitly (`memory.swap.max=0`); otherwise a limit only means "swap". ADR 0013 should name both.
7. **OOM attribution.** The node knows the count and the peak, but not which process died, unless it runs gVisor with debug logging. A diagnosis can say "the main process was killed for memory" only from 137 together with `oom_kill`.
8. **Readiness is a TCP connect from the node.** In gVisor it passes before the application calls `accept`. The design's "accept connections" should say "complete a TCP handshake", and the HTTP readiness path matters more under a user-space network stack.
9. **Name resolution.** `peers` go into `/etc/hosts` at start, so a peer that moves needs a restart. The design says resolution happens on the node, which needs a resolver the sandbox reaches (a node DNS at the node's cluster address). A per-instance file is the spike's stand-in.
10. **ADR 0023's "no CNI plugin" holds.** Networking took 15 `ip` calls, one nft table and two sysctls, with no plugin. Not tested: how the per-tenant L7 proxy and the eBPF L4 path attach to these veths.
11. **runsc's container IDs are prefix-matched.** The node's naming of sandboxes must avoid IDs that are prefixes of each other.

### What this means for the ADRs (proposed sentences)

- **ADR 0013, Consequences:** "A Sandbox instance's memory limit is the host cgroup of its sandbox, with swap off. gVisor enforces no limit of its own. The kernel kills the largest process inside, which the instance sees as SIGKILL, and the node learns of it only from the cgroup's `oom_kill` count. The limit also covers the sandbox's own memory, about 16 MB here."
- **ADR 0023, item 6:** add "The node also holds an address in the cluster prefix, the source of its own traffic to instances. An instance routes only the cluster prefix over IPv6; everything else leaves over its node-local IPv4."
- **ADR 0023, item 7:** add "Software that listens only on IPv4 is not reachable at the instance's address; the plan or the diagnosis says so."

### Not verified in round 3

- `runsc events` as an OOM source.
- An x86 node.
- Throughput and GSO.
- More than two instances at once.
- IPv4-only listeners (none of the images used had one).
- The details of A's integrated run (see A's results note).
