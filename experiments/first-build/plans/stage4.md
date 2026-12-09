# Stage 4: the real runtime

This stage puts a real node agent on a Linux machine. The agent pulls OCI images, runs them under gVisor's `runsc`, and speaks the node protocol that stage 2 built against the fake node. The fake node stays as the harness. Both are built from one schema.

`scripts/stage4.sh` is the stage's only test. `scripts/stage1.sh` and `scripts/stage2.sh` keep passing after every slice. On the laptop, build only with `nice -n 19 go build -p 2`.

Implementers check current documentation for `runsc`, `skopeo`, `umoci`, `nft` and `ip` before writing code that drives them. The gVisor facts below come from the prototype's notes (`experiments/tracer-bullet/vm/NODE-NOTES.md`, gVisor release-20261130.0). They are not re-verified.

**The order this plan assumes.**
- The review recommends this order: the foundation pass, then this stage, then stage 3 split in two. Stage 3a (kind changes and history) may run beside this stage, and 3b (tenant queries) comes after. The owner has not confirmed that order.
- This plan is written against the code as it will be after the foundation.
- It touches the store only through the seed. It adds fields and three diagnoses, and no kinds.
- If stage 3 goes first, those seed changes become kind revisions written through stage 3's kind-change path. Nothing else here moves.
- If 3a runs beside this stage, slice 2 (ports) and 3a's field-rename step need one owner for `internal/kinds`.

## Decisions for the owner

Each decision is recommended, not decided. The build proceeds on the recommendation. Each says what overturning costs.

### 1. Whether a declared memory size includes gVisor's own memory
- **Options.**
  - (a) Included. The cgroup's `memory.max` is the declared size, and plan shows the sandbox's share.
  - (b) Added by the node. The cgroup is the declared size plus an overhead measured for each runsc build, and the scheduler sums it.
- **Recommended: (a).**
  - The user sees one number, and the kernel enforces that number.
  - The sandbox's own memory is not a constant. It varies with the runsc build, the platform, and the workload's files and sockets. A fixed add-on is wrong both ways.
  - The prototype saw about 16 MiB of a 64 MiB limit used by the sandbox.
- **The floor.** The seed's `memory` minimum rises from 16 MiB to a measured floor. It is the smallest size at which slice 1's test workload starts, stays ready for 30 s and shows `oom_kill` 0, in five runs of five. It is rounded up to a power of two, and is at least twice the measured overhead. 64 MiB is expected. Below the floor, plan refuses the field.
- **What plan shows.** Plan prints one more line for a workload's memory: `memory 64Mi: about 16Mi of it is the sandbox's own (measured for this release)`. The number is a constant in `internal/release`, taken from slice 1.
- **Overturning.** (b) adds a per-build overhead to the release, a sum in the scheduler, and a larger `memory.max`. No stored field changes.

### 2. The L4 rules: nftables or eBPF
- **Options.**
  - (a) nftables first.
  - (b) eBPF on each instance's host veth.
- **Recommended: (a).**
  - The network spike measured nftables allow lists on VMs: on the forward path, keyed by the caller's interface, with conntrack. Only the source check was written in eBPF.
  - The prototype agent already owns an nft table.
  - eBPF needs a loader: either a new Go dependency or clang on the node.
- **Cost.**
  - conntrack runs on every instance packet, with its table limits.
  - nftables does not see a MicroVM's tap traffic on `output`. MicroVM is not in this stage.
- **Overturning.** The rules come from one function in one file, `internal/agent/netns/rules.go`. It takes tuples of (caller veth, callee address, port) and (veth, address). eBPF replaces that file and adds a loader. The protocol and the control plane do not change.

### 3. Node identity and enrolment
- **Options.**
  - (a) The bearer node token still enrols the node. The agent also generates a P-384 key on the node, which never leaves it (P-384 is ADR 0018's curve).
    - The first join records the key's fingerprint on `node_session`.
    - Every hello proves the key by signing a nonce from the control plane.
  - (b) A node is its admitted key. A second key under one name is refused for good, not only until the first session expires.
  - (c) Single-use join credentials, exchanged over TLS for an identity tied to the key, as design.md's Nodes section says.
- **Recommended: (a).**
  - It is design.md's rule without the credential exchange.
  - It gives the handshake the shape the review asked for: room for node keys, even if TLS waits.
  - An incarnation is bound to its key. A hello with a recorded incarnation and a different key is refused S0109. So the T8 attack, which reads an incarnation from the API, fails.
  - A takeover after expiry records the new incarnation's key, as stage 2 records the incarnation now.
- **Cost.** Without TLS, someone on the wire can take a token or an open session. The script runs over loopback.
- **Overturning.**
  - (b) rewrites stage 2's steps 5 and 6, and the "refused" choice that stage 2 confirmed.
  - (c) replaces the token check at the upgrade. The key and the proof stay in both.

### 4. What stops a cloned node
- **Options.**
  - (a) Run identities and a machine check.
    - Each agent process makes a run identity and sends it in the hello.
    - The control plane refuses a second live process with the same incarnation (S0108). It does not replace the open session.
    - The agent records the machine ID when it creates its state directory. It refuses a directory created on another machine.
  - (b) A ratchet. Each welcome carries a new secret, which the agent stores and shows next time. A clone that missed a rotation is caught.
  - (c) Nothing until attested nodes.
- **Recommended: (a).**
  - It fixes REPORT-stage2's finding 4, where a cloned incarnation churned 20 sessions in 2 s. The live connection wins, and the other process is refused about once a second.
  - A reconnect by the same run replaces the old connection, as now.
  - A new run after the old connection has closed is welcomed, as an agent restart is now.
- **Cost.**
  - A clone that runs alone, with the original switched off, is not told apart. Cloned VM disks often keep the machine ID too.
  - The live connection wins even when it is the clone. Then the operator removes the node.
  - After a machine crash, the old connection stays open at the control plane until its silence limit. The restarted agent waits that long.
- **Overturning.** (b) adds a field to the welcome and the hello, a protocol version, and a durable write per session. A crash between receiving and storing the secret locks the true node out until it is removed.

### 5. How a node is removed
- **Options.**
  - (a) `token remove --node N`, then `nextgen node remove N`:
    - the server runs enrolment at once, which retires the node's actor and grant;
    - the sessions registry writes a decision that tombstones the node's `node_session`;
    - the open session is refused S0110, with `stop_all`;
    - the node's instances lose their placement at once, as a lost node's do after grace, and wait for a node.
  - (b) `token remove` and a server restart. Enrolment at start retires the actor, and the session follows.
  - (c) A node that has been silent for a set time is removed.
- **Recommended: (a).**
  - The token file stays the only source of enrolment, and only the `token` commands edit it.
  - `node remove` is refused while the node still has a token line. The refusal says to run `token remove` first.
  - On S0110, the agent stops everything, deletes its key and incarnation, and exits 3. Its next start makes a new key and incarnation, and joins at once with a new token.
- **Cost.** An agent that was away during removal gets "unauthorized" when it returns. It keeps its instances until someone stops it. Sending it S0110 based on its key alone waits for TLS.
- **Overturning.** (b) needs nothing new except a restart. (c) adds a timer to the sessions registry.

### 6. Ports as records
- **Options.**
  - (a) `ports`: a list of records `{port: int 1..65535, protocol: enum [tcp], default tcp}`, replacing `port`.
  - (b) `ports`: a list of integers, with TCP implied.
  - (c) `port`, as now.
- **Recommended: (a).**
  - This is where the foundation planned to build its decision 2b: records are built where they are first used.
  - ADR 0023 types ports by protocol.
  - The review's finding 3 is about one `port` field against "every declared port".
  - Records are built minimally: one level deep, with scalar sub-fields, stored keyed by sub-field identity, inside a list. Plan shows a changed element as replaced. The field's effect stays `replace`.
- **Cost.** A seed change, made while stores are disposable. Every example with `port` changes, and so does stage 1's check of the field list.
- **Overturning.** (b) is a smaller type. (c) leaves the review's finding open.

### 7. Where the agent keeps its own state
- **Options.**
  - (a) A state directory with one small JSON record per execution. At start, it is reconciled with what the kernel shows.
  - (b) An embedded database.
  - (c) No local state: rebuild from the kernel and the next assignment.
- **Recommended: (a).**
  - (c) loses exit codes and `oom_kill` counts once a process is gone. It also loses when each generation started.
  - (b) breaks the agent's import rule for little gain.
  - The directory has a `format` file. An agent refuses a format above its own. This is the research's expand-and-finalize rule at its smallest. Only format 1 exists.
- **Cost.** A crash between a change to the kernel and a record write leaves an orphan. Orphans are removed after the welcome.
- **Overturning.** (b) or (c) replaces one package, `internal/agent/state`.

### Also assumed, for the owner to overturn
- **The control plane chooses IPv6 addresses.**
  - The cluster's /48 is a ULA derived from the root tenant's identity, so nothing new is stored.
  - A node's address is in subnet 0, derived from its actor's identity.
  - An instance's address is in subnet 1, derived from its identity. It is written on the instance decision as a new `address` field, checked against live instances, and kept across generations.
  - The node-local IPv4 comes from the agent's `--ipv4-pool`. It is kept per instance on the node.
- **No outbound traffic.** Instances reach only their declared calls. The agent pulls images, so instances need no route out. There is no SNAT and no resolver: `/etc/hosts` is written when the instance starts.
- **gVisor limits diagnosed from the start:**
  - R0108: a child process killed for memory. In the Sandbox class it cannot appear: the kernel's OOM killer kills `gvisor_sentry`, which holds every guest process, so the whole instance ends and gives R0106 (measured in slice 4). This is a stated limit of the class. A class with a guest kernel that reports a child's kill can give R0108;
  - R0109: the sandbox did not start;
  - R0110: a port that accepts only on IPv4;
  - the memory floor, refused at plan time.

  A system call gVisor lacks is not diagnosed. runsc names it only in its debug log. The process's exit gives R0102, with its output.
- **The order a chain of diagnoses ends is observed, not decided.** Step 1 prints it for ADR 0017.

## The agent

### Processes
- **The agent.** `nextgen agent --server URL --node NAME --token T --dir DIR [--ipv4-pool CIDR] [--image-cache DIR] [--runsc PATH]`. It runs as root, one per machine, and holds `DIR/lock` with flock.
- **The supervisor.** For each execution, the agent starts `nextgen supervise DIR/exec/ID`, detached with setsid so that its parent is init.
  - It runs `runsc run` in the foreground as its child, with the log opened O_APPEND.
  - When runsc exits, it reads `oom_kill` from the cgroup's `memory.events`, and `memory.peak`.
  - It writes `exit.json` (code, signal, `oom_kill`, peak, end time) by rename and fsync, and exits. It does nothing else.
- **A supervisor that dies first.** The agent starts `nextgen supervise --wait`, which runs `runsc wait`.
  - It is not known whether `runsc wait` returns the code after the first waiter has died. Slice 1 finds out.
  - If it does not, the end is recorded with `lost_status` set, and with the `oom_kill` count from the cgroup. The agent owns that cgroup and keeps it.
- **Under systemd.** Decided by the owner after this plan was written: on a self-managed node systemd is packaging only. Units start the binary, the agent's unit uses `KillMode=process` so supervisors outlive it, and no supervisor gets a systemd scope. The same code then runs as the only process in the managed image.
- **Packages,** under `internal/agent`:
  - `agent`: the connection loop and reconcile;
  - `state`: the records;
  - `image`: skopeo and umoci;
  - `sandbox`: the spec, runsc, the cgroup and the supervisor;
  - `netns`: namespaces, addresses and rules;
  - `probe`.
- **The import rule** is the fake node's. From `internal`, the agent imports only `nodeproto`, `timing`, `ident` and `rev`, checked by `go list -deps`.
  - `golang.org/x/sys/unix` is already in `go.mod`, and becomes a direct dependency. No new module is added.
  - `sandbox` and `netns` build only on Linux. On a Mac, `agent` prints that it runs on Linux.

### Names and the state directory
- **Execution IDs.** An execution's ID is `<instance>-<generation, padded to 10 digits>`. runsc matches IDs by prefix, and with padding no ID is a prefix of another.
- **Names on the machine:**
  - network namespace `ng-<12 hex>`;
  - host veth `ngh<12 hex>`;
  - cgroup `/sys/fs/cgroup/nextgen/<ID>`;
  - nft table `inet nextgen`;
  - dummy interface `nextgen0`, holding the node's address;
  - runsc root `/run/nextgen/runsc`.
- **`DIR` holds:**
  - `format`, `key` (mode 0600), `incarnation`, `machine` (the machine ID when the directory was made) and `lock`;
  - `ipv4.json`;
  - `exec/ID/{record.json, exit.json, log, bundle/}`.
- **Images** live in `--image-cache`, an OCI layout shared across runs. The default is `DIR/images`.
- **Writes.** Every write is by rename, with fsync of the file and its directory.
- **Times.** Times that must survive an agent restart use the boot clock.

### Running an execution
1. Write the record, with phase `preparing`.
2. Make the cgroup:
   - `memory.max` is the declared size;
   - `memory.swap.max` is 0;
   - `memory.oom.group` is 0, or a child's kill takes the whole sandbox.
3. Make the network namespace, the veth and the addresses (next section).
4. Pull the image if its reference is not in the cache, and report its digest. Unpack it into the bundle, and patch the spec:
   - terminal off, and the args and env;
   - the hostname;
   - the namespace path and `cgroupsPath`;
   - a `/dev/shm` tmpfs;
   - `/etc/hosts` from `calls`, and an empty `/etc/resolv.conf`.

   Check runsc's current default for the rootfs overlay. A memory-backed overlay counts against the instance's memory.
5. Start the supervisor. Set the record's phase to `started`, with the supervisor's PID and its start time from `/proc`.

- **An execution starts at most once.** A record that says `started` is never started again.
- **Stopping.**
  - `runsc kill` with TERM, then KILL after `stop_grace`, then `runsc delete --force`.
  - Once the exit is read, the agent removes the namespace, the cgroup and the bundle.
  - The log stays, capped at 1 MiB.
- **A new generation** of an instance starts only after the old one is gone. It keeps the address, so the instance is dark for about 2 s.

### Addresses and the network namespace
- **From the welcome.** The welcome gives the cluster prefix and the node's address. The agent puts the node's address on `nextgen0`.
- **Inside each namespace:**
  - the instance's /128, with no duplicate address detection;
  - a link-local gateway;
  - a route for the cluster prefix only;
  - its IPv4 /32, and a route to the pool's first address only.
- **On the host:**
  - a /128 route to the veth, with its source set to the node's address;
  - a /32 route for the IPv4 address.
- **Order.** `runsc --network=sandbox` copies this into gVisor's netstack when the sandbox is created. So everything is in place before create.
- **Changes to the whole machine:**
  - IPv6 forwarding on;
  - `accept_ra` set to 2 on the uplink, so that forwarding does not drop its router;
  - the nft table.

  IPv4 forwarding stays off.

### Readiness
- **Probes.** A TCP connect from the root namespace to every declared port, every 1 s, with a 500 ms timeout. Each port is probed at both the IPv6 and the IPv4 address.
- **Ready** means all of these:
  - every declared port completed a handshake at the IPv6 address;
  - the instance has been up for at least 1 s;
  - the last probe is less than 2 s old.
- **Times.** The real agent never scales these times. The script's workloads use `ready_within` 4 s, because a real start takes 1.0 to 1.4 s.
- **Listening ports.** While an instance is not ready, the agent reads them at most every 5 s, with `runsc exec ID cat /proc/net/tcp /proc/net/tcp6`. A port that accepts only at the IPv4 address is reported with `ipv4_accepting`.
- **Not proven.** gVisor's netstack completes a handshake before the process calls `accept`. A handshake is still the rule, as ADR 0023 says.

### Memory
- The agent reads `oom_kill` from `memory.events` every 200 ms.
- A rise while the main process runs is a child's kill. The report carries `oom_kills` and `since_oom_ms`.
- An exit has `oom_killed` set only when both hold: the main process died by SIGKILL, and `oom_kill` rose within one poll of the end. So a plain exit 137 is not read as running out of memory.
- `memory_limit` and `memory_peak` come from the cgroup.

### The L4 rules
- **The table.** The agent rebuilds `inet nextgen` whole and atomically, with `nft -f`, whenever an assignment changes its calls or its instances.
- **Prerouting, at raw priority.** A packet from an `ngh*` veth is dropped when its (veth, source address) pair is not that instance's. This is the sending node's source check.
- **Forward:**
  - established and related packets are accepted;
  - a new TCP connection is accepted only when (caller veth, callee address, port) is in the set `calls` and (callee veth, caller address, port) is in the set `accepts`;
  - any other packet to or from an `ngh*` veth is dropped.

  The rules check both ends, as ADR 0023 says. On one node, the agent builds `accepts` from its own assignments' calls. A `callers` list in the assignment waits for more than one node.
- **Input from `ngh*`.** Neighbour discovery and established packets are accepted, and the rest are dropped. So instances cannot reach the agent or the host.
- **Output** is untouched, so probes reach instances.
- **Where calls come from.** An assignment's `calls` field holds each callee's instance address and ports, taken from the workload's live `calls`.
  - A changed `calls` reaches the rules within a second, at the same generation.
  - A callee added this way has no hosts entry until the next generation.

### Adoption, when the agent starts
1. Lock the directory. Compare `machine` with the machine ID, and exit 4 if they differ. Load the key.
2. Read every record, `runsc list` and `runsc state`. For each execution:
   - **The supervisor is alive (same PID and start time) and the container runs:** adopt it.
     - Probe it once before the hello, so a restart never reports a running instance as not ready.
     - `ever_ready` and `max_ready_for_ms` come from the record. Ready-for time restarts from that probe.
   - **`exit.json` exists:** report the exit.
   - **The container runs and its supervisor is dead:** start `supervise --wait`.
   - **Phase `preparing` and no container:** clean up. Start it after the welcome if it is still assigned.
   - **Phase `started`, no container and no exit:** leave it out of the inventory. The control plane counts it as dropped, which is a failure with backoff.
3. Send the hello with that inventory.
4. **The machine is changed only after a welcome.** Before the welcome, adoption only reads. So a refused clone, or a second agent on a copied directory, cannot stop anything.
5. After the welcome:
   - remove orphans: containers, namespaces, veths and cgroups with `ng` names and no record;
   - keep the nft table until the first assignment, then rebuild it;
   - log `adopted R running, X exited, D dropped, O orphans removed`.

### Reports and the session
- **Reports.** The agent sends a report on every change, at most one per 50 ms, and on every ping, echoing the ping's tick. A report always carries the full inventory, as now. The timings come from the welcome.
- **The log.** One line per event in `DIR/log`, as the fake node does: `welcomed S`, `refused CODE MESSAGE`, `started ID`, `stopped ID` and `adopted ...`.
- **Refusals.**
  - On S0102 or S0110, the agent stops everything, logs `stopped N instances`, and exits 3.
  - On S0108, it retries after the retry-after.
- **Test hooks,** only with `NEXTGEN_TEST_HOOKS=1`:
  - `--die-after-ready WORKLOAD`: exit without cleanup, right after the first report that shows the workload ready;
  - `--machine-id X`.

## The protocol, version 2

The fake node and the agent are both built from `internal/nodeproto`. All the changes below are one schema change, with one new pin, `nodeproto.Pinned[2]`. The binary speaks version 2 only. Stores are disposable, and every part ships in one binary.

| Where | Change | Why |
|---|---|---|
| Upgrade reply | header `Nextgen-Nonce`, 32 random bytes | so a proof cannot be replayed |
| Hello | `run`, new for each process | tells a reconnect from a second process (decision 4) |
| Hello | `key` (the P-384 public key) and `proof` (a signature over a context string, the nonce, node, incarnation, run and key) | node identity (decision 3) |
| Hello | `classes` (`["sandbox"]`) and `runtime` (the runsc version) | placement checks the isolation class; `node` shows the runtime |
| Welcome | `prefix` and `node_address` | the control plane owns addresses |
| Refused | S0108 a second live process; S0109 a wrong key or proof; S0110 node removed, with `stop_all` | decisions 3 to 5 |
| Assignment | `port *int` becomes `ports [{port, protocol}]` | every declared port is probed (decision 6) |
| Assignment | `address`, `isolation`, and `calls [{workload, instance, address, ports}]` | addresses, the class and the L4 rules |
| Execution | `image_digest`, `address`, `ipv4`, `oom_kills`, `since_oom_ms` and `start_error` | what a real node knows; R0108 and R0109 |
| PortResult | `ipv4_accepting` | R0110, from one shared type. The prototype broke on a string field against a bool |
| Exit | `signal` and `lost_status` | exit 137 is ambiguous; a supervisor can be lost |

- **What the existing messages already carry:**
  - `pulling` and `pull_error` give R0101;
  - `exit` gives R0102, R0103, R0104 and R0106;
  - `ports_accepting` and `listening` give R0105;
  - readiness and `ever_ready` feed the outcome;
  - `memory_limit` and `memory_peak` are shown;
  - `output` carries the log's last lines;
  - the hello's inventory carries adoption;
  - the Ack refuses report items, as now.
- **The fake node:**
  - it makes a key in its directory, and fills in every new field;
  - it reports `classes` `["sandbox"]` and runtime `fake`;
  - it gains `childoom:M`, a child killed for memory every M ms while ready;
  - it gains `listen4:P`, where port P accepts on IPv4 only.
- **On the control plane:**
  - `evidence` passes the new fields through.
  - `candidate()` in `diagnoses.go` gains three branches:
    - `start_error` gives R0109, before the exit checks;
    - a running instance whose `oom_kills` rose gives R0108, whatever its readiness;
    - a port with `ipv4_accepting` that does not accept at IPv6 gives R0110, in place of R0105.
  - R0108 ends when the execution ends, or after 10 minutes with no new kill (one minute at scale 10).
  - An execution's isolation class must be in the node's `classes`. If it is not, the instance waits, as it does with no node.

## Where it runs

- **The machine.** A Linux VM on the laptop: a new OrbStack machine, named by `STAGE4_VM` in the uncommitted `experiments/local.env`.
  - The name must start with `nextgen-`.
  - These are never touched: the OrbStack machine that must be left alone, the stopped Lima VMs, and every other machine.
- **`scripts/stage4-vm.sh`**, adapted from the prototype's `vm/setup.sh`:
  - it creates the machine only when `STAGE4_CREATE=1`, and never starts or stops one;
  - it installs skopeo, umoci, nftables, iproute2, and runsc at gVisor release-20261130.0, checked by sha512;
  - it fills the image cache with `busybox:1.37` and `busybox:1.36`;
  - `stage4-vm.sh check` prints each requirement as met or missing.
- **Requirements:**
  - Linux with cgroup v2, the memory controller enabled at the root, and `memory.peak`;
  - IPv6, nftables, iproute2 and root;
  - arm64 or amd64;
  - about 1 GiB of free memory, and 1 GB of disk including the machine's own system. The script's work directory stays under 200 MB, and is removed after a pass;
  - the registry, at setup only. The run pulls nothing, and the missing image is a name under `.invalid`, which fails without the network.
- **How the script runs:**
  - On the laptop, `scripts/stage4.sh` builds the Linux binary for the VM's architecture with `nice -n 19 go build -p 2`, and runs the `go list` import checks.
  - It then runs itself inside the VM as root, through `orb`, with `TMPDIR=/var/tmp`. The server, agent and CLI all run inside the VM, over loopback.
  - On a Linux machine with runsc present, run as root, it runs in place.
- **With no VM.** If `orb` is missing, `STAGE4_VM` is unset, or the machine is missing or stopped, the script prints `SKIP stage 4: <reason>` and exits 0. It never prints PASS. With `STAGE4_REQUIRE=1`, it exits 1 instead.
- **Fallbacks,** untested:
  - A new Hyper-V VM named `nextgen-...`, for amd64, under the OVERNIGHT rules.
  - The dev pod is not a fallback: it cannot make network namespaces or write cgroups. `stage2.sh` keeps running there.

## The demonstration: `scripts/stage4.sh`

**Conventions.** The script follows `stage2.sh`:
- bash 3.2, with no `jq` or `curl`;
- `NEXTGEN`, `STEPS` and stage 2's helpers;
- a tenant and workloads per step;
- every step checks `failed_entries` 0, and retires its workloads.

**Setup.**
- It runs at time scale 10, with `--progress-deadline 20s`.
- The workloads are in `examples/stage4/`. They run `busybox:1.37` with `ready_within` 4s, and are adapted from the prototype's `verify/round23/wl/`.
- The script's work directory is the agent's `DIR`.
- At start and at exit, the hidden command `nextgen agent clean` removes every `ng` namespace, veth, cgroup and container, and the nft table.

**What the script adds to the output contract:**
- `node NAME --field key|run|classes|runtime`;
- `view --field address|ipv4|oom_kills|memory_peak`;
- the agent's log lines above;
- `agent clean` prints `removed N`.

### Step 0. Setup
- The import checks pass.
- The server starts, `token add --node N` runs, and the agent starts.
- Within 5 s:
  - `node N --field session` is set;
  - `classes` is `sandbox`;
  - `runtime` matches `runsc --version`.

### Step 1. Six diagnoses, and IPv4
Apply `missing`, `crash`, `listener`, `hog`, `api`, `web` (which calls api), `v4only` and `nocmd`.
- Each shows its diagnosis's first line. The script holds each line in full, as `stage2.sh` step 1 does.
  - missing: R0101.
  - crash: R0102. Its output shows both a stdout line and a stderr line.
  - listener: R0105, listening on 9090.
  - hog: R0106. It uses `exec awk`, so the allocator is the main process.
  - api: R0102, because DB_HOST is missing.
  - web: R0107, naming api.
  - v4only: R0110, with help `listen on [::]:8080`.
  - nocmd: R0109. Its command is not in the image, so runsc refuses it before any process runs, and the view says `the node said: running container: ...`.
- Fix api. api becomes ready at a generation after the one it had before the fix. Which generation depends on how far the crash loop got. web becomes ready at generation 1, with no new placement.
- The script prints the order in which api's and web's diagnoses ended.

### Step 2. A child killed for memory takes the sandbox
`childhog` runs httpd as a child of `sh`, beside a child awk that allocates 200 MiB within the memory floor.
- In the Sandbox class the kernel's OOM killer kills `gvisor_sentry`, which holds every guest process. So the whole instance ends with exit 137 and `oom_kill` 1, as `hog` does.
- Within 30 s:
  - childhog shows R0106 at its limit of the floor;
  - `instance.generation` is 2 or more.
- No decision names R0108. R0108 cannot appear in this class; the fake node checks it in `stage2.sh` step 1.

### Step 3. Adoption
**(a) Restart.** Record the containers from `runsc list`, and the supervisors' PIDs. Then `kill -9` the agent and start it again.
- The containers, the PIDs and the incarnation are the same.
- The log says `adopted N running`.
- No decisions are written.
- Read every 200 ms through the restart, no workload ever reads `not ready`.

**(b) An exit while the agent is away.**
- Apply `w3b`, with the agent run with `--die-after-ready w3b`. After the agent exits, `runsc kill` w3b's container with KILL.
- Two seconds later: the outcome is `progressing`, readiness is `unknown`, and nothing has been written.
- Start the agent without the hook. Then:
  - the decisions show generation 1's end as `exit 137 (killed)`, not R0106;
  - generation 2 runs after a backoff of 500 ms;
  - the outcome converges, in a session newer than the one before.

**(c) A lost supervisor.** `kill -9` w3b's supervisor, then `runsc kill` its container.
- Generation 2's end is recorded, with its code or as `(status lost)`.
- Generation 3 reads `ready`, and its container is in `runsc list`. The outcome alone is not enough: it still says `converged` from generation 2, and (d) must start after generation 3's container exists.

**(d) Clones.** Copy `DIR` to a second directory, and start a second agent on the copy.
- Its log says `refused S0108` at least twice.
- `node --field session` is unchanged, and no `node_session` decision is written in 10 s.
- The containers are untouched.
- Started again with `--machine-id other`, the second agent exits 4, naming the machine.

### Step 4. Calls
`srv` serves on 8080. `good` calls srv, and `bad` calls nothing.
- In good, `runsc exec` of `wget -T 2 http://srv:8080/` succeeds.
- In bad, the same by srv's address fails.
- Apply bad with `calls: [srv]`. Within 2 s, srv's address works from bad, and bad's generation is unchanged.

### Step 5. The memory floor
`tiny` serves at exactly the floor.
- It converges and stays ready for 30 s of real time, with `oom_kills` 0 and `memory_peak` below the floor.
- `plan` prints the sandbox's share.
- At one MiB below the floor, `plan` is refused with the field's minimum.

### Step 6. Stage 2's step 7, with the real node
- This runs stage 2's step 7 again, with `kill -STOP` of the agent process only. The supervisors and containers keep running. `kill -CONT` takes the place of the fake's `late:3s`.
- After the CONT, the agent's hello carries the old instance as ready. That report counts for nothing (E0105).
- The explain checks are stage 2's, with this node's name.

### End. Removal
Leave `tiny` running. Run `token remove --node N`, then `node remove N`.
- The agent logs `refused S0110` and `stopped 1 instances`, then exits 3.
- `runsc list` is empty. There are no `ng-` namespaces in `ip netns`, and nothing under `nextgen/` in the cgroup tree.
- tiny's instance is `waiting`, with no node, and it reads `unknown` once the last report is stale. Its outcome stays `converged`: an outcome is decided once for its changeset and never changes.
- Run `token add --node N` and restart the agent. It is welcomed within 2 s with a new `key`, and tiny converges on it.

### Runtime
About 4 to 5 minutes inside the VM, plus about 2 minutes to build on the laptop.

### What the prototype's verifiers broke, and where this script checks it

| Break | Checked in |
|---|---|
| An IPv4-only listener: a string field against a bool | step 1 (v4only) |
| Swap absorbs memory; runsc deletes its own cgroup, losing `oom_kill` | step 1 (hog) |
| stdout and stderr overwrite each other in the log | step 1 (crash) |
| A child's kill made explain say "restarted" | `stage2.sh` step 1, on the fake node; in the Sandbox class a child's kill ends the instance (step 2) |
| A container that died while the agent was down converged on a stale report | step 3b |
| Exit 137 read as running out of memory | step 3b |
| runsc ID prefixes: `-g1` matches `-g10` | step 3c reaches generation 3; slice 1 tests generations 1 and 10 |
| A second agent under one name; a cloned incarnation churning sessions | step 3d |
| `memory_mib` 16 accepted, then killed in one of two runs | step 5 |

**`stage2.sh` keeps passing** after every slice, against the fake node. Its step 8 now uses a version above the newest pin. Its step 1 gains `childhog` (`childoom`), `v4only` (`listen4`) and `nocmd` (`nostart`), so R0108, R0109 and R0110 are also checked on the laptop.

## Slices

Two implementers work at once.
- **A** owns `internal/agent/**`, `cmd/nextgen/{agent,supervise}*.go` and `scripts/stage4-vm.sh`. A adds two lines to `cmd/nextgen/main.go` in slice 1.
- **B** owns everything else, and does not touch `main.go`.
- **Order.** Slices 1 and 2 run at once. Slice 3 follows slice 2. Slice 4 follows slice 3's schema. Slice 5 runs beside slice 4. Slice 6 is last.

### Slice 1 (A): the sandbox, the supervisor and adoption, on their own
This is the riskiest part, so it comes first.

**Files:**
- `internal/agent/{sandbox,netns,image,state}/*`, with no rules yet;
- `cmd/nextgen/{agent_try,supervise}.go`;
- `scripts/stage4-vm.sh`.

The prototype's `experiments/tracer-bullet/internal/runtime/{runtime,cgroup,net}.go` is the reference. It is read, not imported.

**What changes:**
- **`nextgen agent try`,** a hidden command. It runs one image with a memory size and ports, and probes it. It prints `ready after N ms`, or its exit with `oom_kill`. It keeps its record.
- **`try --adopt`** adopts what an earlier, killed `try` left behind.
- **Measurements,** written into a "Build log: slice 1" section of this plan:
  - the floor: five runs each at 32, 48, 64 and 96 MiB, with `oom_kill` and the peak;
  - the sandbox's own memory;
  - the time from launch to ready;
  - whether `runsc wait` returns a code after its first waiter died;
  - executions at generations 1 and 10 side by side.

**Done when:**
- `scripts/stage4-vm.sh check` passes.
- In the VM, `nextgen agent try --hold 10s`, then `kill -9`, then `nextgen agent try --adopt`, prints `adopted 1 running`. The hog prints `oom_killed`.

### Slice 2 (B): records and ports
**Files:**
- `internal/kinds/*`: records, `ports`, and `WorkloadPorts` in `reads.go`;
- `internal/derive/derive.go`: the placement copies `ports`, and the memory line;
- `internal/view/read.go`: the schema's `port` is filled from the first port until slice 3;
- `internal/controllers/diagnoses.go`: `NotAccepting` over `ports`;
- `examples/stage1/*` and `examples/stage2/*`;
- `scripts/stage1.sh`: the field-list check.

**Done when:** `scripts/stage1.sh && scripts/stage2.sh` pass, and `plan` of a workload with two ports shows both.

### Slice 3 (B): protocol 2 and node identity, on the control plane and the fake node
**Files:**
- `internal/{nodeproto,session,evidence,authz,api}/*`;
- `internal/admission/actors.go`: enrolment on demand;
- `cmd/nextgen/server.go`;
- `internal/controllers/{diagnoses,instances}.go`;
- `internal/kinds/seed.go`: R0108 to R0110, `node_session.key`, `instance.address` and the memory floor;
- `internal/view/*`;
- `internal/cli/{nodes,explain}.go`, with `node remove`;
- `internal/fakenode/*` and `cmd/nextgen/fake*.go`;
- `verify/attack/{proto,common}.go`;
- `scripts/stage2.sh`: steps 1 and 8.

**What changes:**
- `schema.go` and its pin land first, within the slice's first hour, so slice 4 can build on them.
- The memory floor is slice 1's number.

**Done when:** `scripts/stage2.sh && verify/run.sh proto` pass. T8 is refused S0109 for a stolen incarnation, and S0108 for a copied key, with no session churn.

### Slice 4 (A): the agent
**Files:** `internal/agent/{agent,probe}/*` and `cmd/nextgen/agent.go`.

**What changes:** the session loop, reconcile, reports, adoption, the test hooks and `agent clean`, against protocol 2.

**Done when:** `STEPS="0 1 2 3" scripts/stage4.sh` passes in the VM. Until slice 5 lands, the implementer runs those steps by hand from this plan.

### Slice 5 (B, beside slice 4): the script
**Files:** `scripts/stage4.sh` and `examples/stage4/*`.

**Done when:** on the laptop with no VM named, `scripts/stage4.sh` prints `SKIP stage 4:` and exits 0, and with `STAGE4_REQUIRE=1` it exits 1.

### Slice 6 (A): the rules, the floor and removal
**Files:** `internal/agent/netns/rules.go`, and `internal/agent/agent/*` for S0110.

**Done when:** `scripts/stage4.sh` passes twice in a row in the VM, and `scripts/stage2.sh` passes.

## What the foundation needs changed

- **Pins.** `nodeproto.Pinned` gains version 2, and the binary's range becomes 2-2.
- **Step 8 of stage 2.** Its `--protocol 2-2` becomes a version above the newest pin, computed with a new `debug protocol --newest`. Later pins then do not edit the step.
- **The hello's version fields** must stay decodable under every schema, because they are read before the schema check.
- **Enrolment** must be callable after start, for `node remove`. The foundation runs it only at start, from `server.go`.
- **Records.** The foundation's decision 2b representation is built here, minimally, for `ports`. The foundation builds none of it.
- **The seed** gains fields and diagnoses, but no kinds, so stage 1's "10 kinds" stays:
  - `ports` replaces `port`;
  - `instance.address`;
  - `node_session.key`;
  - R0108 to R0110;
  - a higher memory minimum.
- **Codes.** S0106 and S0107 stay. S0108 to S0110 follow them.
- **Clocks.** Nothing changes on the control plane. The agent keeps its own times on the boot clock.

## Not in this stage

- Volumes, snapshots, scale to zero and the wake hold.
- The mesh, the gateway, the L7 proxy and IPv4 aliases.
- More than one node.
- The MicroVM class.
- TLS on the node protocol, and single-use join credentials. They wait for the cluster's authority and ADR 0018's baseline. The key and the proof leave room for them.
- Outbound traffic, SNAT and the node's resolver.
- HTTP and command readiness.
- Diagnosing unsupported system calls.
- Image garbage collection, private registries, and image digests fixed at plan time.
- Agent self-upgrade.
- A node reboot. Every execution on it is counted as dropped.
- A restart by a cut-off node.
- The decision on the order a chain of diagnoses ends.
- The cycle where the real fault must show. Explain does not handle it yet.
- Telling a ready caller that its callee stopped.
- Logs and exec through the control plane.
- More than one instance per workload, and CPU limits.
- Architectures other than the VM's, and throughput.

## What this means for the ADRs

These files are not edited here. Below are the sentences that would change.

### ADR 0013
- **Open, "Whether a declared memory size includes the sandbox's own memory."** It becomes a consequence: "A declared size includes the sandbox's own memory. The smallest size accepted is the measured floor, and plan shows the sandbox's share."
- **Consequence, "Each limit a workload hits needs a diagnosis from the start."** Add: "In the first build these are a child killed for memory (R0108), a sandbox that did not start (R0109) and a port that accepts only on IPv4 (R0110). An unsupported system call shows only as the exit."
- **Consequence, "A Sandbox instance's memory limit is a cgroup on the node around its sandbox, with swap off..."** Add: "The agent makes the cgroup, with group kill off, and keeps it until the end is recorded. A supervisor per execution, outside the agent, writes the exit to disk."
- **Consequence, "The isolation class field has one working value, Sandbox, in the first build."** Add: "A node lists its classes in its hello."

### ADR 0014
- **Consequence, "...no command yet removes a node's record."** It becomes: "`node remove` retires the node's actor and ends its session. A reinstalled machine then joins at once."
- **Open, "What detects two agents with one recorded incarnation."** It becomes: "A second live agent process with one incarnation is refused, and an agent refuses a state directory made on another machine. A clone that runs alone is not told apart. The remaining options are a ratchet secret and attestation."
- **Add:** "The node's key is made on the node and never leaves it. The incarnation is bound to the key, and each hello proves it. A bearer token enrols the node until TLS."

### ADR 0017
- The child-kill scenario is built, as R0108.
- The open item on the order a chain ends records the order observed in step 1.

### ADR 0023
- **Open, "The L4 rules in the first build: eBPF or nftables."** It becomes: "nftables, keyed by the caller's interface, with conntrack. eBPF comes with MicroVM taps."
- **Open, IPv4-only listeners:** "Option A is built (R0110)."
- **Item 6.** Add: "The control plane chooses each instance's address and keeps it on the instance."
- **Item 2.** Add: "A port is a record of a number and a protocol. The first build has tcp only."
- **The consequence on measuring in nftables.** Add: "and built in the first build's agent."

### ADR 0028
- **The protocol consequence.** Add: "The hello carries the node's key, a proof over a nonce, and a run identity for each agent process."
- **Add:** "After an agent restart, readiness is measured again before the hello. Only whether an instance was ever ready carries over."

### build-plan.md, stage 4
- "in a report less than 6 s old" becomes "in a fresh report (ADR 0028)".
- The two Blocked-by items become decisions.
- Stage 4's carried-forward list loses clones, keys and node removal.

### design.md
- **Nodes:** "...are not yet told apart" becomes "a second live agent is refused; a clone that runs alone is not yet told apart".
- **The memory line** follows ADR 0013.
- **First-build open questions:** the two on memory and the L4 rules are removed.

### CONTEXT.md
- **Add "Supervisor":** the process for each execution that outlives the agent and records its exit.
- **Add "Node key."**
- **"Agent incarnation"** says it is bound to the node key.

## Build log: slice 2

Records and ports, built from decision 6 and "Slice 2 (B)".

**What was built.**

- Records, minimally. A record is allowed only as a list's element. Its sub-fields are scalars (no references; a reference sub-field came later, in [typed-references.md](typed-references.md), slice 1). The kind check refuses a record at the top level or in a map with P0505. It also refuses a list or map inside a record. The code is `internal/kinds/record.go`.
- A record's value is stored as a JSON object keyed by sub-field identity. Authored and displayed values are keyed by name. `Display`, `view.JSON` and `view.Named` re-key them by name.
- Sub-field identities come from the kind's one identity space. They are assigned after every top-level field has its identity, so the existing ids do not move. A sub-field keeps its id by name from the previous revision, and an id is never reused. Kind changes are still refused until stage 3, so keeping an id has not been exercised.
- On the workload, `ports` replaces `port`. Each element is `{port: int 1..65535, required; protocol: enum [tcp], default tcp}`. The field is optional with no default, as `port` was. Its effect stays `replace`. `kinds.WorkloadPorts` is the release's read.
- The placement copies `workload.ports`. The node protocol's single `port` is filled from the first element until slice 3. R0105 lists every declared port when no report names one.
- `plan` shows the whole list and then one line per changed element, compared by position. For example: `ports[1] replaced: {"port":9090,...} -> {"port":9091,...}`. `FieldDiff.Elements` carries these lines. `get kind` prints sub-fields with their ids. `debug decide` uses `ports`.
- Examples and scripts. Every stage 1 and stage 2 example now uses `"ports": [{"port": N}]`. stage1.sh step 1 checks for ` 3 ports `, and stage2.sh's generated workloads use `ports`. `missing-image.json` still fails on the port's type.

**Departures.**

- Sub-field identities differ between kinds: the workload's are 11 and 12, the placement's 15 and 16. So a copied record list is re-keyed by sub-field name when admission copies it (`kinds.Recopy`). The seed's copy check compares types apart from sub-field identities (`kinds.SameShape`).
- The kind that describes kinds keeps its records with no declared sub-fields as plain JSON. A record with sub-fields is what the new code handles.
- Element changes are found by position. A reordered list shows each moved element as replaced.

**For the owner.**

- Should a copied field share its source's sub-field identities, rather than being re-keyed by name? Sharing would make the placement's stored value byte-equal to the workload's. It would cost a rule that two kinds' identity spaces overlap.
- `ports` has no default, so a workload without ports stores the field as absent, not `[]`.

## Build log: slice 1

All numbers come from one machine: the OrbStack VM named by `STAGE4_VM` (Ubuntu 24.04, arm64, OrbStack's kernel, 8 GB, 9 GB of swap), gVisor release-20261130.0 on systrap, skopeo 1.13.3, umoci 0.4.7, nftables 1.0.9, iproute2 6.1.0. The workload is busybox:1.37 `httpd -f -p 8080` unless named. The image was warm in the cache unless named.

### What was built
- `internal/agent/state`: the directory (format 1, `machine`, flock on `lock`, `ipv4.json`), records and `exit.json`, every write by rename with fsync of the file and its directory, and the boot clock. It builds on macOS.
- `internal/agent/image`: skopeo into one shared OCI layout, under a cross-process lock, and umoci unpack. It reports the manifest digest. A short reference is qualified as `docker.io/library/...`.
- `internal/agent/sandbox` (Linux only): the cgroup, the spec patch, runsc calls with `--root /run/nextgen/runsc`, and `supervise` and `supervise --wait`.
- `internal/agent/netns` (Linux only): the namespace, veth, addresses and `nextgen0`. No rules.
- `cmd/nextgen/agent_try.go`, `supervise.go`, `agent_other.go` (macOS stubs) and `agent_usage.go`, plus the two lines in `main.go`.
- `scripts/stage4-vm.sh check|setup`.
- The agent packages import nothing from `internal` outside `internal/agent` (`go list -deps`).

### Done-when checks
- `scripts/stage4-vm.sh check`: all met, exit 0, after `setup` filled busybox:1.36 into `/var/tmp/nextgen-images`.
- `agent try --hold 10s` was killed with `kill -9` after ready. A second `orb` session then ran `agent try --adopt`, which printed `adopted 1 running, 0 exited, 0 dropped, 0 orphans removed`. The supervisor survived the first session's end.
- Hog at 64 MiB (`awk` as PID 1, 1 MiB strings): `exited ...: code 137 signal 9 oom_kill 2 peak 64.0MiB oom_killed`, after printing 48 MiB. A plain `kill -9 $$` as PID 1 gave code 137 with `oom_kill 0`, and no `oom_killed`.

### The memory floor
Each run waited for ready, held 30 s, checked the port, and read `oom_kill` and `memory.peak`. The five runs at each size ran at the same time, each in its own directory.

| Size | Ready for 30 s | `oom_kill` | Peak (MiB) |
|---|---|---|---|
| 32 MiB | 5 of 5 | 0 in all | 12.1, 12.5, 12.8, 15.4, 19.3 |
| 48 MiB | 5 of 5 | 0 in all | 12.8, 13.0, 12.8, 12.1, 12.6 |
| 64 MiB | 5 of 5 | 0 in all | 11.9, 12.7, 13.9, 14.5, 13.2 |
| 96 MiB | 5 of 5 | 0 in all | 12.7, 11.8, 12.5, 12.2, 14.4 |

Single extra runs, each held 10 s:
- 24 MiB twice: ready, peaks 12.8 and 12.7.
- 16 MiB twice: ready, peaks 16.0 (at the limit, with 4 MiB of file pages reclaimed) and 12.6.
- 32 MiB right after `drop_caches`: ready, peak 32.0 (at the limit), no kill. The next run peaked at 24.8.

**By the plan's rule the floor is 32 MiB, not the 64 MiB expected.** 32 is the smallest tested size that passed five of five. It is a power of two, and at least twice the overhead of about 12 to 13 MiB. An idle httpd even ran at 16 MiB. The floor holds only for an idle workload: any real use adds its own memory on top.

### The sandbox's own memory
- Idle `sleep`: 10.6 to 10.8 MiB in the cgroup, of which 9.2 MiB is anonymous memory.
- Idle httpd after 30 s: 10.2 to 13.4 MiB, with anonymous memory at 9.4 to 10.1 MiB.
- **The first sandbox after the page cache is dropped pays more.** The cgroup charges a page to the first process that reads it. That sandbox was charged about 37 MiB of runsc's own binary pages as file memory. Those pages stay charged to `/sys/fs/cgroup/nextgen` after its cgroup is removed. They can be reclaimed, so a 32 MiB instance hits its limit but is not killed.
- For the plan line `memory 64Mi: about 16Mi of it is the sandbox's own`, the constant is about **12 MiB**. The prototype's 16 MiB was measured from what an allocator could reach before the kill, not from the cgroup at idle.

### Time from launch to ready
- Twenty runs (the floor's): ready after 1003 to 1107 ms. The 1 s minimum up time sets this.
- The port first accepted at 34 to 152 ms. The values cluster at about 40 and about 140 ms, which is the step of `try`'s 100 ms probe and its 100 ms timeout.
- Preparing a warm image (cgroup, namespace, unpack, spec) took 268 to 340 ms. The first run, with a 1.1 s cold pull, took 1359 ms.
- `try` probes every 100 ms with a 100 ms timeout before ready. The agent's 1 s and 500 ms would hide the real time: a probe sent before the netstack is up waits out its whole timeout. The first version showed the port accepting at 1084 ms for that reason.

### `runsc wait` after the first waiter died
- **A waiter killed while waiting does not take the status.** In a manual test, `runsc wait` was killed with `kill -9`, then a second `runsc wait` was started. It returned `{"exitStatus":137}` when the container was killed.
- **W1. The supervisor is killed; its `runsc run` lives on as an orphan.** `try --adopt` started `supervise --wait`. The container was then killed, and the exit was recorded as code 137, signal 9.
- **W2. `runsc run` itself is killed.** The sandbox dies with it. runsc shows the container `stopped`, and `wait` says "sandbox no longer running and its exit status is unavailable". Adoption counts it as dropped and removes the container.
- **W3. The supervisor is killed, and the container ends before anyone waits.** The orphaned `runsc run` collects the status, deletes the container, and exits to init. Nothing records the status. Adoption finds no container and no exit, and counts it as dropped. `oom_kill` is still readable, because the agent's cgroup stays.
- So the supervisor must not set a parent-death signal on `runsc run`, and nothing may kill `runsc run`. `lost_status` with a code from `runsc wait` is reachable only in W1's window. Otherwise the end shows as dropped, as the plan's step 2 says.

### Generations 1 and 10 side by side
- `sb-0000000001` and `sb-0000000010` ran at once. `runsc state` of each full ID resolved to that container.
- `runsc kill sb-0000000001 TERM` stopped only generation 1.
- A prefix such as `sb-000000001` still resolves when only one ID matches it (here, generation 10). Padded full IDs are never prefixes of each other, so the agent is safe as long as it always passes full IDs.

### The rootfs overlay
- runsc's default is `--overlay2=root:self`. The upper layer is a host file, `bundle/rootfs/.gvisor.filestore.<ID>`, 1 GiB sparse.
- A 64 MiB instance wrote 80 MiB into its rootfs, then slept:
  - **default (`root:self`):** no kill. The cgroup was at its limit with 52 MiB of file memory, which can be reclaimed. The data is on the host disk, under the bundle.
  - **`root:memory`:** killed for memory (`oom_killed`).
  - **`none`:** the same as the default, with the writes in the host's rootfs directory.
- So the default counts against `memory.current` as reclaimable page cache, but does not get the instance killed. Disk use under the bundle is not limited by anything the agent sets.

### What the VM held before this slice
These are the prototype's, and were left alone: the cgroup `/sys/fs/cgroup/tb`, the dummy `tb0`, the nft table `ip tb_nat` (masquerading 10.88.0.0/24), `/var/lib/tb`, an empty `/run/tb-runsc`, `/var/tmp/sv`, and `/run/user/0/runsc/null-netns`. No containers were running. The VM is the prototype's machine, and its disk had about 12 GB free.

This slice leaves behind:
- `/var/tmp/nextgen-images` (3.7 MiB);
- the parent cgroup `/sys/fs/cgroup/nextgen`, with the reparented page cache;
- `nextgen0`, holding `try`'s node address;
- an empty `/run/nextgen/runsc`.

The test directories were removed.

### Decisions made in this slice
- Records gain a third phase, `ended`, written once the exit is read and the machine is cleaned up. Adoption skips ended records.
- The supervisor writes its own errors to `exec/ID/supervise.log`, which keeps them out of the instance's `log`.
- The namespace and veth names hash the execution ID, not the instance.
- `try` uses its own test prefix (`fd6e:6774:7279::/48`) and IPv4 pool (`10.89.0.0/24`), apart from the prototype's 10.88.0.0/24. Slice 1 does not turn on forwarding and makes no nft table.
- The spec carries the memory limit as well as the cgroup, so `/proc/meminfo` inside shows the declared size.
- `stage4-vm.sh` installs runsc from gVisor's per-binary files (`runsc` and `runsc.sha512`), not the prototype's tarball. The image cache is `/var/tmp/nextgen-images`.
- `go.mod` still marks `golang.org/x/sys` as `// indirect`. `go build` accepts this, and `go mod tidy` would change it. `go.mod` is a shared file, so it was not edited.

### Not measured
- The floor with the runs one after another, or under traffic.
- amd64.
- The KILL after `stop_grace`: TERM always ended the process, with code 143.
- runsc's exit code when a sandbox fails to start, which R0109 needs. runsc's own errors exit 128 in `wait`. Whether `run` does the same is not checked.
- Limits on the overlay file's size on disk.
- `runsc events` as a source of out-of-memory events.
- The install branch of `stage4-vm.sh` and `STAGE4_CREATE=1`.

## Build log: slice 5

The demonstration script, `scripts/stage4.sh`, and its workloads in `examples/stage4/`. It is written against the plan's output contract. The agent, protocol 2, `node remove` and the new view fields were being built at the same time, so the script has not yet run in the machine.

**What was built.**

- The script follows `stage2.sh`: bash 3.2 and stage 2's helpers, with no jq or curl. Each step has its own tenant, checks `failed_entries` 0, and retires its workloads. `tiny` is the one exception, and stays from step 5 to the end. The steps are 0 to 6 and `end`, chosen with `STEPS`.
- Where it runs:
  - It runs in place on Linux as root when runsc is present.
  - Otherwise it needs `orb` and `STAGE4_VM`. With either missing, or with the machine missing or stopped, it prints `SKIP stage 4: <reason>` and exits 0, or exits 1 with `STAGE4_REQUIRE=1`.
  - Given a running machine, it builds `bin/nextgen-linux-<arch>` with `nice -n 19 go build -p 2` and runs `go vet`. It then runs stage 2's import checks plus the agent's: from `internal`, the agent may import only `nodeproto`, `timing`, `ident` and `rev`. Last, it re-runs itself through `orb -m "$STAGE4_VM" -u root` with `TMPDIR=/var/tmp`.
  - It sources nothing. The owner exports `STAGE4_VM` from `local.env`. It prints no machine name other than that value.
- The memory floor is not written into the script. The script reads it from plan's refusal of `memory` 1 MiB (`must be between MIN and MAX`), and fills `FLOOR` in `hog`, `childhog` and `tiny`.
- The workloads are adapted from the prototype's `verify/round23/wl/`. They use `busybox:1.37` (1.36 for `web7b`), `ready_within` 4s and `ports` as records. The missing image is `nextgen.invalid/missing:1`.
- Checked on the laptop:
  - `bash -n` is clean under bash 3.2, and shellcheck passes;
  - with `STAGE4_VM` unset, the script prints SKIP and exits 0, and exits 1 with `STAGE4_REQUIRE=1`;
  - with a machine name that does not exist, it prints SKIP;
  - with no `orb` on the PATH, it prints SKIP.

**Choices the plan left open.** The script's header lists every assumed command, flag, field and log line. Each is marked `[plan]` or `[chosen]`. The chosen ones:

- The image cache is `/var/tmp/nextgen-images`, the value of `scripts/stage4-vm.sh`'s `CACHE`.
- An execution's runsc ID is `<instance.id>-<generation %010d>`, under `--root /run/nextgen/runsc`.
- The agent's `DIR` is `$WORK/agent`, beside the server's directory and step 3d's clone rather than the work directory itself.
- `runtime` contains the release word from `runsc --version`.
- `address` and `ipv4` print bare addresses. `oom_kills` and `memory_peak` print plain integers, with the peak in bytes.
- R0110's line is `v4only has run N s (ready_within 4 s); port 8080 accepts connections on IPv4 only`.
- A SIGKILL end is shown as `exit 137 (killed)` in the decision's reason. A lost supervisor's end is shown as `(status lost)`.
- Plan prints the memory line from "What plan shows": `about NMi of it is the sandbox's own`.
- Exit 4 names the machine on stderr.

**Departures.**

- A `STAGE4_VM` that does not start with `nextgen-` is a failure, not a SKIP.
- Step 6 uses no `late:` script. The agent's hello after `kill -CONT` is the late report, as the plan says. The explain checks are stage 2's, with this node's name.

## Build log: slice 4

### What was built
- `internal/agent/agent`: the session (hello with the proof, the inventory, classes `sandbox` and the runtime from `runsc --version`), reconnect with full jitter, S0108 retried after `retry_after`, S0102 and S0110 stop everything and exit 3, reports on every change (checked every 50 ms) and on every ping, reconcile of the assignment set, the memory poll every 200 ms, probes every 1 s, listening ports every 5 s while not ready, a lost supervisor (`supervise --wait`, or the exit written with `lost_status` when the container is gone), adoption read before the hello and acted on after the welcome, and `agent clean`.
- `internal/agent/probe`: the TCP probe at IPv6 and IPv4, and the `/proc/net/tcp` parser.
- `cmd/nextgen/agent.go`: `agent`, `agent clean` and `agent try`.
- `state`: a record keeps the whole assignment, so adoption can report it; the exit keeps `start_error`; writes use a temporary name of their own, and the IPv4 pool takes a lock, because executions start in parallel. The first run lost an execution to a shared `.tmp` name.
- Hooks left for slice 6: `removed()` for S0110, and the live `calls` copied into the held assignment with no rules yet. The welcome turns on IPv6 forwarding, and sets `accept_ra` 2 on the uplink only when the kernel takes routes from RAs (on the VM it is 0: networkd does it).

### R0109: a sandbox that does not start
`runsc run` exits 128 and writes one line beginning `running container: ` to the log, for example `... creating process: failed to load /nonexistent: no such file or directory` (or `permission denied` for a file that is not executable). An application's own exit 128 writes no such line. The supervisor stores that line as `start_error`, and the agent reports the execution `failed` with it. An application that prints such a line would be read as a start failure.

### Step 2 does not hold under gVisor
A child that runs out of memory takes the whole sandbox. The kernel's OOM killer picks `gvisor_sentry` (dmesg: `Killed process ... (gvisor_sentry)`), so `runsc run` exits 137 with `oom_kill` 1, three times in three generations. `memory.oom.group` 0 does not help, because every guest process lives in the one sentry. The agent reads it, correctly, as R0106. R0108 needs a guest-side limit below the cgroup's, so that the sentry kills the child first; that is not in runsc's flags as checked, and is open.

### Steps 0 to 3 in the VM
With `scripts/stage4.sh` as written, step 1 stops at the first check that depends on the control plane. With a copy changed in four places, steps 0, 1 and 3 pass; step 2 fails as above. The four changes, each outside the agent:
1. `FLOOR` is read by `ex tenant.json floor` before it is set; `set -u` stops the script. Run with `FLOOR=0` in the environment.
2. R0110's text from the control plane has no `(ready_within 4 s)`.
3. The view does not show an execution's output, so `crash: to stdout` is missing; the agent reports it (`output`, the last 5 lines).
4. `api is ready at generation 2`: at time scale 10 the crash loop reached generation 4 before the fix in one run of three. Step 3b's `exit 137 (killed)` is `exit 137 after ready 0 s` in the decision. Step 3d takes `c0` when `outcome.state` still says `converged` from generation 2, before generation 3's container exists, so the clone looks as if it changed the containers. It changed nothing: the containers it was blamed for were started by the main agent 0.1 s before the copy.

Measured on the way: adoption after `kill -9` of the agent reported `adopted 2 running` with the same containers, supervisors and incarnation, no decisions, and never not ready. The clone was refused S0108 10 times in 10 s. During step 2's three OOM kills the agent once lost its session to the 1.5 s silence deadline and was welcomed again at once; the cause, the agent or the loaded VM, was not found. A lost supervisor's end reached the control plane within 1 s as `exit -1`, `lost_status`.

## Build log: slice 3

Protocol 2 and node identity, on the control plane and the fake node. `scripts/stage1.sh` and `scripts/stage2.sh` pass in the pod. The proto attack, run from this tree, refused T8 S0109 for a stolen incarnation with its own key and S0108 for a copied key and incarnation, 5 of 5 tries each, with the session unchanged, the first connection open and no decisions.

### Decisions the owner should see

1. **Removal is an update, not a tombstone.** The store tombstones only retiring objects, and admission lets only controller:retirement write a tombstone. So `node remove` sets the node_session's `state` to `removed`, and the instance on that node gets `state: waiting` with no node. controller:instances then places it again as generation + 1 with reason `lost` on a placeable node. The instance keeps its ID and its address.
2. **A rejoin after removal updates the same node_session record** back to `joined` with the new key and incarnation, rather than inserting a second record.
3. **A0102** is the new code for `node remove` while a node token line remains (HTTP 409). The order is: reload the token file, refuse if a line names the node, run enrolment, then remove.
4. **Enrolment on demand.** The connect route runs enrolment when a node token is unknown, at most once a second. Without it, `token add` after a removal would need a server restart.
5. **S0109 also covers a hello with no run** or a proof that does not verify, as well as a key that does not match the incarnation's recorded key.
6. **S0108 retries after 1 s.** The same run reconnecting replaces its own connection, as before.
7. **The key on the wire** is base64 of the PKIX DER encoding of a P-384 public key. The fingerprint is `sha256:` and the hex of the DER's SHA-256. The proof is ECDSA over SHA-384 of a length-prefixed message: a fixed context string, the nonce, the node, the incarnation, the run and the key.
8. **Address collisions** are checked by scanning each node_session's node index for live instances. Nothing indexes addresses yet.
9. **The fake node's IPv4 pool is 10.88.0.0/16**, for the `ipv4` field only.
10. **Exit.Signal is an int**, the signal number. The fake node gives 9 for code 137.
11. **The memory line goes in the plan's Derives lines**: `memory 32Mi: about 12Mi of it is the sandbox's own (measured for this release)`. A retire has no line.
12. **The timing field `child_oom_ms`** is new: R0108 holds for 10 minutes after a child's OOM kill, scaled.
13. **R0108's message** reads "a child process was killed for memory (N so far in this execution, the last T ago)". It is shown while the execution stays ready.
14. **A Refused frame inside a session** is now acted on by the fake node, so S0110 stops it even when it comes after the Welcome.

### The two constants

`release.MemoryFloor` is 32 MiB and `release.SandboxShare` is 12 MiB, from slice 1's measurements. They were measured on one arm64 VM, with the runs at the same time, under no traffic. The seed's memory minimum is the floor, so `examples/stage1/kind-workload-image.json` now says 33554432.

### Not done

- `verify/attack/proto.go` covers T8's two cases. No attack covers `node remove`, or the rejoin after it. Those were checked once by hand in the pod: the fake node exited 3 after S0110 and deleted its key; the instance waited and was placed again as generation 2 with the same address when the node rejoined with a new key.
- Classes are checked only for `sandbox`. No fake node offers another class.

## Build log: fixes from the real node

What slice 4's run in the VM showed, fixed outside the agent. `scripts/stage1.sh` and `scripts/stage2.sh` pass in the pod, and `sh -n scripts/stage4.sh` is clean. Stage 4 itself was not run here.

### Step 2 follows the class
In the Sandbox class a child that runs out of memory takes the whole instance (slice 4). Step 2 now expects what a real node does: childhog shows R0106 at its limit of the floor, its generation reaches 2 or more, and no decision names R0108. The step's comment and its line say why: the sentry holds every guest process, so the kernel kills it whole. R0108 stays in the seed and in `stage2.sh` step 1, on the fake node. The demonstration's step 2 and the list of gVisor limits are rewritten to match.

### Script defects
1. `ex` filled in `FLOOR` before the floor was read, so `set -u` stopped setup. It now fills in only `NAME` until `FLOOR` is set.
2. Step 3c waited for `converged`, which still holds from generation 2. It now waits for `ready`, which reads only a report about the current generation, and checks that generation 3's container is in `runsc list`. Step 3d's `c0` is taken after that.
3. Step 1 no longer expects api at generation 2. It checks that api is ready at a generation after the one it had before the fix.

### Control-plane texts
1. R0110 now says `(ready_within 4 s)`, as the plan and R0105 do. The code changed: `ready_within` is a new fact of R0110.
2. The view now prints the last output lines the node reported, under `output`, from the last report that has any, else from the last counted end. The code changed. The lines come from any generation, so in a crash loop they may be from the generation before.
3. An end by a signal now says how: `exit 137 (killed) after ...` for SIGKILL with no OOM kill, `(signal N)` for another signal, `(status lost)` when the supervisor was lost. The code changed to match the plan; the plan's `lost_status` for the decision's text is now `(status lost)`.
4. Found on the way: step 5 looked for `sandbox's share: N MiB`, but plan prints the line "What plan shows" gives, `about 12Mi of it is the sandbox's own`. The code was right; the script and the plan's contract list now say the plan's line.

### The end step's outcome after removal
The end step read tiny's outcome once right after `node remove` and wanted `progressing`; it read `converged` in 1 run of 3. The controller is right: an outcome is decided once for its changeset and never changes, and losing a node starts no new changeset. The pod check of `node remove` read `converged` too. The script and the demonstration text changed instead. The step now waits up to 10 s for `instance.state` `waiting` with no node, then up to 10 s for `ready` `unknown`, and checks that the outcome is still `converged`. Why the other two runs read `progressing` was not found. A changeset's outcome is `progressing` only until it converges, so they probably read tiny before step 5's outcome had converged, or under another changeset.

### R0109 is checked
- On a real node, step 1 gains `nocmd`, whose command `does-not-exist` is not in the image. It checks R0109's line and `the node said: running container: `. Step 1 is now "Six diagnoses, and IPv4".
- On the fake node, a new behaviour `nostart` reports `failed` with a `start_error` beginning `running container: `. `stage2.sh` step 1 gains `nocmd=nostart` and is now "Eight diagnoses". An end with a start error is now described as `the sandbox did not start: ...`, with `reason: start` in `last_end`.

### Not checked
Stage 4 was not run, so the new checks in steps 1 to 3 and 5 are untested against runsc. In particular, whether the agent reports `start_error` for `does-not-exist` as `running container: ...`, and whether the decision for step 3b carries signal 9.

## Build log: slice 6 (agent)

### What was built
- `internal/agent/netns/rules.go`: the table `inet nextgen`, replaced in one `nft -f` transaction (`table {}`, `delete table`, `table {...}`). The sets are `src6` and `src4` (veth . address), and `calls` and `accepts` (veth . address . port). The chains:
  - Prerouting, at raw priority: drops a packet from `ngh*` whose source is not its own instance's. Link-local sources pass, for neighbour discovery.
  - Forward: accepts established packets; accepts a new TCP connection only when the caller's (veth, callee address, port) is in `calls` and the callee's (veth, caller address, port) is in `accepts`; drops everything else to or from `ngh*`.
  - Input from `ngh*`: accepts neighbour discovery and established packets, and drops the rest.
  - Output: untouched, so probes reach instances. nft keywords: chains cannot be named `fwd` or `in`.
- `internal/agent/agent/rules.go`: the table is built from the held executions and their live `calls`. It is rebuilt at once when an execution's network is made, before its sandbox starts, and soon after every assignment and every end. An identical table is not reloaded. An agent restart leaves the table in place, and the first assignment after the welcome rebuilds it.
- S0110 arrives on an open session, not only in answer to a hello. On it, or on any refusal with `stop_all`, the agent:
  - stops every execution;
  - removes orphans and the table;
  - after S0110, deletes `key` and `incarnation`;
  - logs `stopped N instances` and exits 3, the plan's code, the same as for S0102.
- The `connection lost` line now gives the time since the last frame, the slowest step of the session loop, and the frames queued.

### Results in the VM
- Steps 0, 1, 3, 4, 5 and end pass on a copy of the script. The copy has slice 4's workarounds and two more, for the control plane:
  - `plan` prints `about 12Mi of it is the sandbox's own`, not `sandbox's share: N MiB`.
  - In one run of three, tiny's outcome still read `converged` right after `node remove`.
- Step 4: good reaches srv by name, and bad does not reach it by address. After `calls: [srv]`, bad's first try got through, at generation 1.
- End: the agent logged `refused S0110` and `stopped 1 instances` and exited 3. No containers, namespaces or cgroups were left. With a new token, it was welcomed with a new key.
- `agent clean` afterwards: `removed 0`, with no table left.

### The session loss during OOM kills
- The agent's session loop makes no runsc or cgroup calls. Those run in each execution's goroutine.
- The reader has its own goroutine and a 16-frame queue. At two pings a second, the loop would have to stall for 8 s before reading stopped.
- An `i/o timeout` therefore means no frame arrived within the 1.5 s silence. Either the control plane did not send, or the VM did not run the agent.
- Two more step 2 runs, with 1 and 3 OOM kills, lost no session. The cause is not found. The new log line will tell next time.

## Build log: the full script on the real node

The unmodified `scripts/stage4.sh`, all steps, in the VM. Two runs in a row passed after three fixes. `scripts/stage2.sh` passed on the laptop.

### Fixes
1. **Agent: a memory kill is reported only once the sandbox has outlived it by 1 s.**
   - In the Sandbox class, a kill takes the sentry, and with it the whole instance.
   - The 200 ms poll saw `oom_kill` rise before the exit was read. A report then carried `oom_kills` 1 while the execution still ran, and childhog opened R0108 for one decision before R0106.
2. **Agent: `/etc/hosts` is a read-only bind mount of `DIR/exec/ID/hosts`, rewritten in place when the live `calls` change.**
   - The control plane placed `good` 7 ms before its callee `srv`, so good's first assignment had no calls. wget then failed with `bad address 'srv:8080'`.
   - runsc's bind mounts see host changes: a rewrite was visible inside within 0.5 s.
   - The plan's "a callee added this way has no hosts entry until the next generation" no longer holds.
3. **Script (B's file): step 1 waits up to 15 s for `crash: to stdout`** instead of reading the view once.
   - The view shows the current execution's output. When the read lands on a new generation that has just started, it has none yet.

### Result lines, both passing runs
- Step 1: `api ready at generation 4 (it was at 3)`; diagnoses ended api then web.
- R0109: `nocmd: the sandbox did not start`, and the view shows `the node said: running container: ...`.
- Step 2: `childhog: R0106 at its limit of 32 MiB and generation 2`.
- Step 3:
  - (a) `adopted 2 running`, never not ready.
  - (b) `exit 137 (killed)`; generation 2 after a 500 ms backoff.
  - (c) a lost supervisor; generation 3 ready.
  - (d) the clone was refused S0108 10 times; with another machine ID it exited 4.
- Step 4: bad reached srv 0.0 s after `calls: [srv]`, on its first try.
- Step 5: tiny at 32 MiB was ready for 30 s, with no kills and a peak of 18 MiB.
- Step 6 passed.
- End: `refused S0110` and `stopped 1 instances`, exit 3, nothing left on the machine. With a new token, the agent was welcomed with a new key.
- No session was lost in these runs. A passing run deletes the agent's log, so a loss would not have been seen unless it failed a step.

## Build log: fixes after the independent check

1. **An execution started twice.** The agent started the supervisor before the record said `started`. A `kill -9` in between left a `preparing` record, and the restarted agent started the same ID again beside the running sandbox.
   - Now the record is written `started` before the supervisor is started, and adoption finds a supervisor whose PID was never recorded by its command line (`nextgen supervise DIR/exec/ID`).
   - An agent killed after the write and before the exec leaves a started record with no supervisor and no container. That counts as dropped: a failure with backoff, never a second start.
   - A `preparing` record now always means no supervisor was started, so it is still cleaned up and started again.
   - Adoption also takes back a started execution whose supervisor lives while its container is not yet running.
   - Check: `killwin.sh`, two runs. The caught execution was adopted with its own supervisor, `started <ID>` appeared once, and there were 3 containers, 3 cgroups and 3 namespaces for 3 workloads.
2. **Open connections outlived a removed call.** The forward chain no longer accepts established traffic as such.
   - Every packet to or from an `ngh*` veth must match the live sets. The original direction is checked on its destination port. The reply direction is checked on its source port (`ct direction reply oifname . ip6 saddr . tcp sport @calls ...`).
   - Related ICMPv6 passes, and traffic not touching `ngh*` is untouched.
   - Cost: two set lookups per forwarded packet instead of one conntrack match. No new tool is needed; the VM has no `conntrack` binary.
   - Check: `estab.sh`. The echo count stayed at 4 after `calls: []`. An allowed connection kept counting (4, then 10 over 6 s) across a table rebuild caused by a new generation of another workload.
3. **Hosts writes were unordered.** Each change still starts a goroutine, but writers take a per-execution lock and read the live calls when they hold it. The last write carries the last state.
4. **Script (B's file), step 6:** before `explain --changeset C1`, the script now waits up to 20 s for W1 to read `retired`.
   - httpd as PID 1 ignores TERM, so W1's stop takes the whole 10 s `stop_grace`. The explain ran while W1 was still `retiring`.
   - This was a timing assumption in the script, not a regression.

The unmodified script then passed once, all steps. `agent clean` printed `removed 0`.

## Build log: a limit on root filesystem writes

**The limit.** The agent runs every instance with `runsc --overlay2=root:self,size=N`.
- `N` is `release.RootfsWrites`, 512 MiB. `cmd/nextgen/agent.go` passes it to the agent as `Options.RootfsWrites`; 0 leaves runsc's default.
- **The flag at the pinned release.** `runsc flags` at release-20261130.0 documents `--overlay2` as `{mount}:{medium}[,size={size}]`, where `size` "overrides default overlay upper layer size". The medium stays `self`: the writes stay in `bundle/rootfs/.gvisor.filestore.<ID>` on the node's disk, now capped.
- **The other media, not chosen:**
  - `root:memory` counts writes against the instance's memory, so a big write is a memory kill.
  - `dir=` on a size-limited filesystem per execution needs a mount per execution and does no more than `size`.
  - A quota needs a filesystem with project quotas, which a stock VM does not have.
- No seed or protocol change. A declared size can come later as a workload field; the agent would pass it in the assignment.

**What the instance sees.** Inside the instance, `/` is `overlay (rw,size=524288k)`. A write past the cap fails with ENOSPC (`No space left on device`). The instance keeps running and stays ready. Nothing is killed and nothing is reported.

**Shown,** with the verifier's `dd` from `misc.sh` against `bad` (memory 256 MiB):
- **400 MB:** written in 0.32 s. The exec directory held 405 MB.
- **1500 MB:** stopped at 512 MB after 0.86 s with ENOSPC. The exec directory peaked at 517 MB, and a further `echo` also failed with ENOSPC.
- **After `rm`:**
  - The directory fell back to 5 MB within 5 s.
  - Writes of 300 MB, then 450 MB, after deleting each, fit within the cap.
- `memory.current` was 254 of 256 MiB during the writes, from the filestore's page cache, with no kill.
- `scripts/stage4.sh`, all steps: PASS.

**What it costs.** No start time, memory, kernel or filesystem requirement beyond today's. The page cache still counts against the instance's memory, as before. The node's disk now holds up to 512 MiB per running instance, plus the unpacked image.

**What remains unlimited or limited elsewhere:**
- **`/tmp`** is a tmpfs in the sandbox's memory. A 400 MB write there in `bad` gave a memory kill: `code 137 signal 9 oom_killed`, R0106 as decided for gVisor, then a restart.
- **`/dev/shm`** is a 64 MiB tmpfs, in memory.
- **The log** (the instance's stdout and stderr, in `exec/ID/log`) is capped at 1 MiB only when the execution ends. While it runs, nothing limits it. That is the remaining way to fill the node's disk.
- **The unpacked image** is not limited; its size is the image's.
