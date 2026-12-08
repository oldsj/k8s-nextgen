# Tracer bullet: one workload from declaration to running sandbox

Spike run on the night of 2026-12-07 to 2026-12-08. A throwaway prototype that runs the design's whole write path once, thinly: a changeset is planned and applied through a single-member raft log into SQLite, a scheduler writes a placement and an instance as decisions, a node agent runs the instance in gVisor and reports observations stamped with generation, session and sequence, and an outcome controller decides the changeset's outcome from that evidence. It tests [ADR 0001](../adr/0001-kinds-are-objects.md), [0003](../adr/0003-declared-decisions-and-observed.md), [0004](../adr/0004-one-writer-per-object.md), [0008](../adr/0008-identity-references-and-deletion.md), [0009](../adr/0009-sqlite-under-raft-in-process.md), [0017](../adr/0017-diagnoses-are-declared.md), [0027](../adr/0027-admission-and-idempotent-requests.md) and [0028](../adr/0028-evidence-outcomes-and-watches.md) by building them, not by measuring them. Code: `experiments/tracer-bullet/`.

## The questions

1. Does the design's path hold end to end: declare, plan, apply, place, run in a sandbox, observe, decide the outcome, view, explain?
2. What did building the thin slice force us to decide that the ADRs leave open, or get wrong?

## The setup

- **The laptop:** Apple M2, 8 cores, 24 GB, macOS 27.2, Go 1.26.5. The control plane (`tb server`), the CLI and the fake node run here.
- **The node:** an OrbStack 2.2.5 Linux machine on the laptop (Ubuntu 24.04 arm64, kernel shared with OrbStack), with gVisor release-20261130.0 (`runsc`, systrap platform, `--network=none`), `skopeo` and `umoci`. The agent runs there as root. Details in `experiments/tracer-bullet/vm/FINDINGS.md`.
- **Libraries:** `go.etcd.io/raft/v3` v3.7.0 (now on `google.golang.org/protobuf`; entries and hard state are pointer structs with getters), `modernc.org/sqlite` v1.64.0 (pure Go, so the agent cross-compiles with `CGO_ENABLED=0`).
- **One binary**, `tb`, with modes `server`, `fakenode`, `agent`, `plan`, `apply`, `delete`, `view`, `explain`.
- **Store:** single raft member, 50 ms tick. Raft log and hard state in `run/raft.db` (SQLite, `synchronous=FULL`), state in `run/state.db` (WAL, `synchronous=NORMAL`), `applied_index` written in every apply transaction. On restart the log is loaded into `raft.MemoryStorage` and `RestartNode` replays it; entries at or below `applied_index` are skipped.

Commands: `experiments/tracer-bullet/demo.sh` (real node) or `demo.sh --fake`; `stretch.sh` for the restart, supersede and delete scenarios on the fake node.

## Results

### What worked

| Step | Fake node | Real node (gVisor) |
|---|---|---|
| Seed changeset writes the `kind` and `workload` kind objects; validation reads the kind object | yes | yes |
| Plan shows a per-field diff and references; rejections as data (P0101, P0102, P0103) | yes | yes |
| Apply commits through the raft log, waits for the outcome and prints progress | yes | yes |
| Retry with the same request ID returns the original result (`replayed`) | yes | yes |
| Scheduler writes placement and instance decisions with copied facts | yes | yes |
| Node reports carry instance, generation, session and seq; only current ones count | yes | yes |
| Outcome converged after 3 s running, with the deciding observation copied as evidence | yes | yes |
| R0102 for a process that exits on start, with exit code, run time and last output | yes | yes |
| Explain walks declaration, outcome, placement, instance, diagnosis by log index | yes | yes |
| Server killed with `kill -9` and restarted on the same files: seed applied once, retry replays, outcome converges | yes | yes, by B by hand: the agent re-registers with the same session |
| Superseded outcome names the later changeset; old-generation reports marked stale | yes | not tried |
| Delete as retirement: instance stopped, then instance and placement retired, then outcome converged | yes | yes, by B by hand (container stopped with 143) |
| R0101 for an image that does not exist, with skopeo's error | yes | yes |
| `lifecycle: job` with `hello-world` converges on exit 0 | yes | yes |
| `demo.sh` refuses to run, with a message, when the machine is missing or stopped | n/a | yes (tested with the machine stopped) |
| Delete and put again under the same name gives a new identity; explain shows both | yes | not tried |

### Timings

| Path | Apply to converged | Where the time goes |
|---|---|---|
| Fake node | 3.5 s | 0.3 s fake pull, 0.2 s to the next report, 3.0 s "running for 3 s" rule |
| Real node, image cached | 4.5 to 5.0 s (three runs) | about 1.5 s to `running` (0.25 s unpack, the agent's 1 s "alive" rule, report), then the 3 s rule |
| Real node, crash detected and R0102 written | 1.0 s | exit 0.1 to 0.2 s after launch, outcome loop runs every 0.5 s |
| Real node, R0101 written | 1.0 s | skopeo fails at once on the missing repository |
| Real node, `hello-world` job converged | 0.3 to 0.5 s | |

Both 3 s and 1 s rules are timers standing in for a readiness check; without them a service converges in about 0.5 s on a cached image. The control plane's own share (commit through raft, placement decision, outcome decision) is a few milliseconds per log entry and never showed in these numbers. Pull, start and memory numbers for gVisor are in the node section below.

### The real demo, as printed

Third consecutive run of `./demo.sh` from a clean state, the image already cached in the machine (the explain, badimage and job steps that follow are cut here for length).

```
== build
== node: agent in nextgen-node (gVisor)
agent pid 528, log /var/lib/tb/agent.log in nextgen-node

== plan: tb plan -f examples/hello.json
plan for root/demo (read at log index 3)
  + workload hello (new)
      calls     []
      command   sh -c "echo hello from $(uname -sr); exec sleep 86400"
      image     docker.io/library/busybox:1.37
      isolation sandbox
      lifecycle service
      port      8080
  references: none   rejections: none

== plan a broken changeset: tb plan -f examples/missing-image.json
plan for root/demo (read at log index 3)
  references: none   rejections: 3
  error[P0101] broken.image: the field "image" is required
  error[P0102] broken.port: the field "port" must be an integer, got "eighty"
  error[P0103] broken.replicas: the kind has no field "replicas"

== apply it anyway: rejected, nothing committed
rejected, nothing committed:
  error[P0101] broken.image: the field "image" is required
  error[P0102] broken.port: the field "port" must be an integer, got "eighty"
  error[P0103] broken.replicas: the kind has no field "replicas"
tb: rejected

== apply: tb apply -f examples/hello.json --request-id demo-1
committed changeset cs_2 at log index 4, actor owner, tenant root/demo
  hello rev 1  progressing  waiting for the scheduler   [+0.0s]
  hello rev 1  progressing  node reports pulling   [+0.3s]
  hello rev 1  progressing  node reports starting   [+0.5s]
  hello rev 1  progressing  node reports running   [+1.5s]
  hello rev 1  converged    running 3.0 s at generation 1 (session 1cfccc1e, seq 4)   [+4.5s]
  (apply to converged: 5 s wall clock)

== retry with the same request ID
committed changeset cs_2 at log index 4 (replayed: the original result)

== view: tb view workload hello
workload hello  obj_17b14f4c5d14f0f9  tenant root/demo
  declared   rev 1 by owner in cs_2: image docker.io/library/busybox:1.37, port 8080, calls [], lifecycle service
  decision   placement gen 1 (rev 1) on nextgen-node by scheduler (facts: only registered node, session 1cfccc1e)
  decision   instance obj_84066091382f01a4 desired running
  observed   running, 3 s old, tb-obj_84066091382f01a4-g1, session 1cfccc1e seq 4, counts toward health
  output     hello from Linux 4.19.0-gvisor
  outcome    cs_2 converged

== a workload that crashes: tb apply -f examples/crash.json --request-id demo-2
committed changeset cs_3 at log index 8, actor owner, tenant root/demo
  crash rev 1  progressing  placed on nextgen-node, generation 1   [+0.0s]
  crash rev 1  progressing  node reports pulling   [+0.3s]
  crash rev 1  progressing  node reports exited   [+0.5s]
  crash rev 1  failed       R0102   [+1.0s]

x crash did not become ready (changeset cs_3)

error[R0102]: the main process exits on start
  instance obj_f6995b5a1edbf766 generation 1 on node nextgen-node exited with code 1 after 0.2 s
  last output:
      starting
      FATAL: environment variable DB_HOST is not set
  the node does not restart it; a new placement generation would.
  more: tb explain workload crash
```

### The node (implementer B)

Condensed from B's `experiments/tracer-bullet/vm/NODE-NOTES.md`, which has the full tables. One OrbStack machine, small samples: orders of magnitude.

| What | Measured |
|---|---|
| Cold pull, busybox:1.37 (2 MB) / nginx alpine (21 MB) / python slim (42 MB) | 1.0 s / 4.4 s / 2.2 s, network dominated |
| `umoci unpack`, every start | 0.25 to 0.34 s busybox, 1.1 s python (147 MB rootfs) |
| `runsc run` to first output line | 20 to 63 ms (12 runs) |
| Idle sandbox memory (busybox `sleep`) | 30 MB `runsc-sandbox` plus 12 MB gofer RSS; the machine's used memory moved by about 9 MB on delete |
| Crash detected | 0.13 s after launch |
| SIGTERM to exit / SIGKILL to exit | about 0.12 s / 9 ms |

gVisor surprises B hit: output is lost when `process.terminal` is true (umoci's default); stdout and stderr overwrite each other in a log file not opened with `O_APPEND`; `runsc wait` returns the exit status only once, so an agent that dies loses it unless a supervisor records it (B's agent runs each container under a small shell that writes the exit code to a file, and survives its own restart without stopping or duplicating containers); runsc's state directory follows `XDG_RUNTIME_DIR` unless `--root` is given; `--bundle` must be absolute; PID 1 in the sandbox dies on SIGTERM. `--network=none` only: sandbox networking needs a prepared network namespace, which was cut. B's own list of open decisions (who parents the sandbox, image digests, image garbage collection, unpack cost, output retention, readiness, stop grace, isolation class at placement, networking, limits, unknown containers) is in that file.

## What could not be verified

- **More than one raft member.** The log path, persistence and restart were built and exercised; replication, leader change and followers applying the same entries were not. The ADR 0028 claim that observations can be lost on a leader change without losing an outcome was exercised only as a single-member `kill -9` and restart, where in-memory observations and node sessions are lost and come back from the node's next reports.
- **Throughput.** Admission is one global lock and the outcome controller polls every 0.5 s. Nothing was measured under load (the laptop was on battery and shared); the store spike measures the store.
- **The full ADR 0028 acceptance test on the real node.** It ran on the fake node (`stretch.sh`: lost reply, server killed, superseded change, delete and recreate under the same name with a node that reports 12 s late, explain across both identities). The real node did the control-plane restart and delete by hand, not the whole sequence.
- **Approvals.** Apply re-plans and does not bind to an approved diff; the request-ID hash is over the input, not the canonical diff.
- **Diagnoses clearing, retries and restarts.** A failed instance stays failed; nothing re-places it as a new generation.
- **Networking, resource limits, x86-64 nodes, private registries.**
- **Watches and queries.** View and explain are fixed joins, not the logical SQL schema.

## Decisions the ADRs leave open

Each one is what the prototype chose and why. None is a recommendation unless it says so.

1. **Log entry format.** JSON in `raftpb.Entry.Data`: entry type (`seed`, `changeset`, `decision`), tenant, actor, request ID, content hash, changeset ID, cause, the row-level results (`insert`, `update`, `retire` with the full field set and the new revision) and the reference rows. The leader evaluates once; the apply loop writes rows without validating. A `proposal` ID lets the proposer wait for its own entry. Raw raft entries are kept as marshalled protobuf in `raft.db` so restart does not rebuild them field by field.
2. **Identity format.** `obj_` and 16 random hex characters, assigned by the leader during evaluation, before proposing. Changeset IDs are `cs_<n>`, counted under the admission lock; that only works while admission is serial. Node IDs are a hash of the node name, so they survive a control-plane restart without being in the log.
3. **Table layout.** One `objects` table for every class (declared and decision), JSON fields, a partial unique index on `(tenant, kind, name)` for live declared objects only, and one `history` table keyed by `(id, revision)`. Decisions are not partitioned. Decisions have names (the workload's name, or `cs_4/hello` for an outcome) only for people; they are not unique.
4. **Unresolved references.** A `refs` row with `target_id` NULL. When a declared object is inserted, the same apply transaction resolves waiting references to its name in its tenant, which also covers references created in the same changeset.
5. **The diff and the request hash.** The diff is per field, old and new, after defaults are filled in. A put that changes nothing yields `unchanged`, no row and no outcome. The request-ID content hash is SHA-256 of the client's changeset input re-marshalled with sorted keys, not of the canonical diff: ADR 0027 binds approvals to the diff, and the prototype has no approvals, so this question stays open.
6. **Request-ID scope and lifetime.** Scoped to the actor (`UNIQUE(actor, request_id)`), stored in the changeset row in the same commit, kept for ever. The replay check runs under the admission lock before evaluation. The stored result cannot hold the log index (the log assigns it after the result is written), so a replay reads the index from the changeset row.
7. **Tenant format.** A path string, `root/demo`; core kinds live in `root`. Actor and tenant come from unauthenticated headers.
8. **What the kind bootstrap contains.** Two kind objects, `kind` and `workload`. Decision kinds (`placement`, `instance`, `outcome`, `diagnosis`) have no kind objects and are not validated. ADR 0001 implies they should have them, and ADR 0003 says a decision's kind declares which facts it copies, so they will need kind objects too; the bootstrap is larger than "workload plus kind".
9. **What converged means without a readiness check.** Running for 3 s at the current generation and session, measured on the server's clock from the first `running` report it received, not from the agent's `started_at`, so clock skew between node and control plane does not matter. A `lifecycle: job` workload converges when it exits 0 instead.
10. **Restarts.** The node never restarts a container; a restart would be a new placement generation. The prototype does not restart failed instances at all: a failed outcome is terminal and the instance stays failed.
11. **Which facts a placement copies.** Node name, the node's session ID, when that session registered, and a reason ("only registered node", "workload revision 3 replaces 2").
12. **Observation expiry.** 15 s without a report makes an observation "unknown" and stops it counting; the agent heartbeats every 5 s.
13. **Poll or stream.** Long poll. The assignment version is the highest log index of any instance row on that node, so any decision about the node bumps it and nothing else needs to be tracked.
14. **Execution identity and container naming.** `tb-<instance_id>-g<generation>`. Node sessions live in memory only, not in the log (they are observations), so after a control-plane restart the server answers `unknown_node` and the agent registers again with the same session. This was added to the protocol during the spike.
15. **Who writes the first `progressing` outcome.** The outcome controller, in its own log entry right after the changeset's, before apply returns. A crash between the two entries would leave a changeset with no outcome; the prototype does not repair that, and a real build should either put the opening outcome in the changeset's entry or scan for changesets without outcomes at start.
16. **Decisions share admission with changesets.** Yes, one global lock around evaluate, propose and wait-until-applied, for changesets and for every controller decision.
17. **Superseded.** A target's outcome is superseded when the target's current revision is newer than the outcome's, whatever changed it, a delete included, and names the changeset that wrote the newer revision.
18. **Deletion.** Retiring a workload makes the scheduler set the instance to `desired: stopped`; when the node reports a terminal state for the current generation, the scheduler retires the instance and placement, and only then does the delete's outcome converge. If the node is away, the outcome stays progressing for ever; there is no timeout and no "still held" report yet.
19. **Diagnosis codes.** R0101 (pull failed), R0102 (exited within 10 s of starting), R0103 (a job exited non-zero), R0104 (exited after 10 s). A diagnosis is written when it starts; clearing it is not implemented.
20. **What the node is told.** An assignment carries the workload as of the revision the placement was computed from, read from history, so a newer declaration that has no placement yet never leaks to the node.

### Found while building, not left open by the ADRs but worth recording

- **Raft restart needs the configuration.** With etcd-io/raft v3.7, restarting with `Config.Applied` set to the applied index left the single member with no voters ("unpromotable"), because the membership lives only in the conf-change entry and there is no snapshot carrying a `ConfState`. The prototype replays the whole log from index 1 and skips state writes at or below `applied_index`. A real build needs snapshots that carry the `ConfState`, or must persist it, before it can compact the log.
- **A write outside the log crept in.** The first version patched the changeset's stored result with its log index after commit, directly in `state.db`. That breaks the rule that followers apply only log entries; the fix was to read the index from the changeset row. Any "small fix-up after commit" is the same mistake, and the store's narrow interface should make it impossible (the prototype exposes the raw `*sql.DB`).
- **Server restart and node sessions.** Keeping node sessions as observations (in memory) means a restarted control plane does not know its nodes. The protocol needed an `unknown_node` answer and re-registration with the same session; B's agent and the fake node both implement it.

## What this means for the ADRs

- **ADR 0009, Consequences:** add "Restart replays the log against the applied index, and the cluster configuration must be recoverable without the first entries: a snapshot carries the `ConfState`, so the log can be compacted." (Raft restart finding above.)
- **ADR 0009 or the store's interface:** add "Nothing writes to the state database except the apply loop; a value known only after commit, such as the log index, is read from the row, never patched in." (The write that crept in.)
- **ADR 0001, Consequences:** add "Decision kinds (placement, instance, outcome, diagnosis) are kinds too, so the seed changeset holds them, and the kind declares which facts a decision copies." Today only declared kinds are said to be objects; the prototype found that decision shapes need a home and ADR 0003 already assumes one.
- **ADR 0027, decision bullet on idempotency keys:** say what the key is checked against: "a retry with the same ID and the same evaluated input returns the original result." The prototype hashes the input; binding to the canonical diff would make a retry after an unrelated change to defaults fail, which is probably not intended. Also state the retention: "kept at least as long as declared history."
- **ADR 0028, decision bullet "Outcomes and diagnosis transitions are decisions":** add "The first `progressing` outcome is written in the same log entry as the changeset, so no committed changeset is ever without an outcome." The prototype wrote it in a second entry and has a crash window between the two.
- **ADR 0028, "Every observation names its execution":** add "A node's sessions are observations: after a control-plane restart a node registers again with the same session, and nothing about its instances is acted on until its first report." (Rule 4 of the view, made concrete in the protocol.)
- **ADR 0008, "Deletion is a retirement with an outcome":** add "The retirement's outcome converges when the node confirms the instance stopped, and stays progressing, saying who holds what, while the node is away." The prototype has no timeout or "still held" report, and that is the part that needs design.
- **design.md, Outcomes and diagnoses:** "converged" needs a definition per kind before readiness checks exist; the prototype used "running for 3 s at the current generation and session, measured on the control plane's clock". ADR 0028 rule 6 ("health is defined per kind") covers it, but the workload kind should say it.
- **ADR 0013, Consequences** (from B): the node runs each sandbox under a supervisor that outlives the agent, so an agent restart neither stops nor duplicates instances and an exit while the agent is down is still reported with its code; a Sandbox instance has no network until a namespace is prepared for it. Starting one from a cached image took 0.3 to 1.5 s here, dominated by unpacking; the sandbox itself starts in tens of milliseconds and holds about 30 to 45 MB idle.

## How to rerun

```
cd experiments/tracer-bullet
./demo.sh --fake      # no machine needed
./demo.sh             # needs the OrbStack machine nextgen-node, set up by vm/setup.sh
./stretch.sh          # restart, supersede, delete and recreate, on the fake node
vm/stub-test.sh hello # the agent alone against B's stub (also crash, badimage, regen, job)
```

`demo.sh` builds everything, starts from an empty `run/` and a node with no `tb-*` containers, and cleans up when it ends, so it can be rerun as often as needed. With the real node it exits with a message if the OrbStack machine is missing or not running.

## Independent verification

Done on 2026-12-08 by a verifier that did not build the prototype, on a copy of the committed code (`git archive HEAD experiments/tracer-bullet` into `experiments/.verify/tracer-bullet`). The copy differs from the original in three ways only: the server listens on port 7490; the agent keeps its state in `/var/lib/tbv` with runsc root `/run/tbv-runsc`, so it cannot see or remove the original's containers; and `internal/api/api.go` has a fault-injection hook, `TB_CRASH=before-commit|after-commit|before-reply`, that makes the server `SIGKILL` itself at that point of an apply. Scripts and their output: `experiments/.verify/tracer-bullet-checks/` (`evidence.sh`, `crash-points.sh`, `breaks-fake.sh`, `real-node.sh`, `agent-down-crash.sh`, `writer-and-supersede.sh`, transcripts in `out/`).

### The key result, rerun from clean

| Run | Passed | Whole script | Apply to converged (hello) |
|---|---|---|---|
| `demo.sh --fake` 1, 2, 3 | yes, yes, yes | 8.5 s, 7.6 s, 7.9 s | 3.5 s each (printed as 3 or 4 s) |
| `demo.sh` (real node) 1, 2, 3 | yes, yes, yes | 12.0 s, 8.9 s, 9.0 s | 5.5 s (cold: new state directory, so busybox was pulled), 4.5 s, 4.5 s |

Every step printed what the note shows: rejections P0101 to P0103, `replayed` on the retry, R0102 for `crash`, R0101 for `badimage`, the job converging. The timings in the note hold.

### Is it real?

Checked from the files and the machine, not from `tb`'s printing (`evidence.sh`):

- **The raft log is the write path.** After hello and crash, `raft.db` held 11 entries (a conf change, an empty leader entry, the seed, then 4 entries per workload: changeset, opening outcome, placement, deciding outcome), hard state commit 11, and `state.db` `applied_index` 11. For every log index, the number of `history` rows equals the number of rows in that raft entry's JSON, and every row in `objects` is found by its ID in the raft entry its `log_index` names. Three retries of the same request ID added no entries.
- **A retry is answered from stored state.** The apply handler reads `changesets` by `(actor, request_id)` under the admission lock and returns the stored result before evaluating anything; the log did not grow.
- **The container really runs in gVisor.** `runsc list` shows `tb-<instance>-g1` running; the process tree is agent, then a `sh` supervisor, then `runsc run`, then `runsc-sandbox` and `runsc-gofer`; `runsc exec <id> uname -a` prints `Linux hello 4.19.0-gvisor` while the machine's own kernel is `7.2.12-orbstack`; `runsc ps` inside shows `sleep` as PID 1; the line in the view is the content of the container's log file on the machine. On the fake node, by contrast, the output lines and skopeo's error text are hard-coded in `fakenode.go` keyed by script; only the real node proves output and errors.
- **The diagnosis is built from reported facts.** A crash the demo does not use (prints its own PID, hostname and kernel, then `zebra-42` on stderr, sleeps 2 s, exits 7) gave `R0102 ... exited with code 7 after 2.2 s` with exactly those lines. Only the closing sentence ("the node does not restart it...") is fixed text.
- **Observations carry generation, session and seq.** After an update to revision 2 the view showed g1 `stopped ... does not count: old_generation` and g2 `running ... counts toward health`. A late report from an old session is answered `stale: old_session` and not stored. But see break attempts 11 and 12: "current" is checked against the reporting node's session, not against the node the instance was placed on.

### Break attempts

| # | Attempt | Claimed by the note? | Result |
|---|---|---|---|
| 1 | `kill -9` before the changeset is proposed, restart, retry the ID | yes | **Holds.** Nothing committed; the retry commits once (`cs_2`), one outcome, converged. |
| 2 | `kill -9` after the changeset commits, before the opening outcome, restart, retry | yes ("server killed ... outcome converges") | **Fails.** The retry says `replayed`, the workload is placed and runs, but the changeset has no outcome row, ever: the outcome call returns `done: false, targets: []` indefinitely. Decision 15 names this window; the "What worked" table says the scenario passed because `stretch.sh` kills the server 0.5 s after the reply, outside the window. |
| 3 | `kill -9` after the opening outcome, before the reply, restart, retry | yes | **Holds.** Replayed, one changeset, converged. |
| 4 | `kill -9` while converging (fake node and real node), restart, retry | yes | **Holds.** Node re-registers with the same session; converged 3.5 s after the restart. |
| 5 | Client gives up mid-apply (no crash): 200 applies with `curl -m` 1 to 12 ms | not tried by the note | **Fails, 13 of 198** committed changesets had no outcome. `Propose` waits on the HTTP request's context; when the client disconnects after the entry is proposed, `Propose` returns an error, the handler skips `OpenOutcomes`, and the entry commits anyway. A retry then replays a result with no outcome. Same hole as 2, without any crash. |
| 6 | Same request ID, different content | yes | **Holds:** 409. Same content with keys reordered: replayed. Same ID from another actor: a separate changeset (scoped to the actor). Same meaning with a default spelled out (`isolation: sandbox`): 409, as decision 5 says. |
| 7 | Old node's late report after delete and recreate under the same name (raw HTTP node, session S1 then S2) | yes | **Holds** for the report itself: marked `old_session`, not stored, the new identity converged on S2's evidence. **Fails** for the follow-up (see 11). |
| 8 | Restart the agent while a container runs (real node) | yes | **Holds.** The container is adopted, not duplicated; new session; its report counts. |
| 9 | Container exits while the agent is down (real node) | yes (exit code kept) | **Partly.** The exit code (9) is recorded by the supervisor shell and reported after the agent returns. But the outcome had already been decided **converged** on the single `running` report sent before the agent died, 2 s after the process exited: the 3 s rule measures from the first `running` report and does not require a newer one. The later `exited` changes the view, not the outcome, and writes no diagnosis. |
| 10 | Two applies at once for one name, and one request ID sent twice at once | no | **Holds.** Serialized by the admission lock: create then update (first outcome superseded), or one commit and one replay. |
| 11 | An old session registers again (as the agent does after `unknown_node`) and reports | no | **Fails.** `Register` accepts any session and makes it current, so the old session's report (`exited`, "FROM THE OLD SESSION") counts toward health. Sessions have no order. |
| 12 | A second node (different name) reports on an instance placed on the first | no | **Fails.** Accepted and counted toward health: reports are not checked against the instance's placed node. |
| 13 | A second agent registers with the same node name | no | **Fails quietly.** The newcomer takes over the node's identity; both run the same instance generation until the first agent's long poll returns (up to 20 s) and it exits on `stale_session`. The real agent exits without stopping its containers. |
| 14 | Reference to a workload that does not exist, then create it, then delete it | no | **Holds.** Stored with `target_id` NULL, resolved when the target is created, delete then rejected with P0201; deleting both in one changeset passes; a same-named target in another tenant does not resolve it. The referrer is placed and run while unresolved (ADR 0008 says dependents wait). |
| 15 | Malformed changesets (bad JSON, unknown kind or op, empty name, wrong types, port 70000, `kind` itself) | no | **Holds:** 400 or 422 with codes. `{"changes": null}` commits an empty changeset. Names are not validated (`../../x y` is accepted as a name). |
| 16 | **The same name twice in one changeset** | no | **Fails badly.** Evaluation produces two inserts; the entry commits; the apply loop hits the unique index and calls `log.Fatalf`. On every restart the entry replays and the server dies again: the store is bricked by one request. With more members every replica would die on the same entry. |
| 17 | Another actor changes or deletes a person's workload | no | Accepted; the object's `writer` silently becomes the new actor (ADR 0004 and 0008 say a writer changes only by a recorded transfer). |

### Claims the note overstates, omits or gets wrong

- **Overstated:** "Server killed with `kill -9` ... outcome converges: yes". True only for a kill after the opening outcome. A kill in the gap after commit (2), or a client that disconnects (5), leaves a committed changeset with no outcome and nothing repairs it. Decision 15 calls this a crash window; it is also reachable without a crash.
- **Overstated:** "Node reports ... only current ones count: yes". Only the generation and the reporting node's current session are checked. The reporting node is not matched to the placement (12), and an old session can make itself current again (11). ADR 0028's "only evidence that matches the current placement counts" is not met.
- **Overstated:** decision 9, "converged = running 3 s at the current generation and session". It is "first heard running 3 s ago, last report under 15 s old"; one report can decide it, and the process may be dead (9).
- **Omitted:** a committed entry that cannot be applied kills the server and every restart (16). The leader's evaluation must guarantee its rows apply (uniqueness within the changeset), and the apply loop needs a defined answer for an entry that fails. This belongs in "What this means for ADR 0009".
- **Omitted:** node identity is a bare name with no authentication or fencing (13); the old agent leaves its containers running.
- **Omitted:** ADR 0004 and 0008's single writer is not enforced for declared objects (17); unresolved references do not make dependents wait (14); a delete's plan does not list what will be torn down.
- **Slightly wrong:** decision 17 says a superseded outcome names "the changeset that wrote the newer revision". It names the changeset of the *current* revision: with two later changes before the controller runs, `cs_2` is "superseded by cs_4", not by `cs_3`, which superseded it first.
- **Slightly wrong:** the setup points to `vm/FINDINGS.md`; the file is `vm/NODE-NOTES.md`.
- **Confirmed as stated:** the raft write path and restart by replay, the applied index in each apply transaction, the SQLite settings (checked with a probe: both files in WAL, `synchronous` 1 and 2, busy timeout 5000), request-ID scope and 409, rejections as data, explain from history, delete as retirement (also on the real node, which the note lists as tried by hand), delete and recreate with a new identity (also held on the real node, listed as "not tried"), the timings, and the gVisor facts.
- **Not checked:** the claim that `RestartNode` with `Config.Applied` set leaves the member unpromotable.

### What the design should learn

The two serious failures are at the boundary between "committed" and "what follows from it". A changeset and its first outcome must be one log entry, and nothing after `Propose` may depend on the client still being connected. A committed entry must always apply: the leader checks every constraint the apply loop enforces, and the apply loop never exits on a data error. Evidence needs the node as well as the generation and session in its key, sessions need an order (or the control plane must issue them), and "converged" needs a fresh report after the dwell time, not only a first one.

## Round 2: history and kind changes

Done on 2026-12-08 by a second implementer, on the fake node only, on top of round 1's code (round 1's `demo.sh` and `demo.sh --fake` still pass, rerun at the end of this round; so does `stretch.sh`). It builds the two steps of the design's first demonstration that round 1 skipped: step 5, query the state as it was before, and step 6, change a kind incompatibly with a migration, as a changeset. It runs them in both orders, as [ADR 0002](../adr/0002-one-revision-per-kind.md) requires. It tests ADRs [0001](../adr/0001-kinds-are-objects.md), [0002](../adr/0002-one-revision-per-kind.md) and [0012](../adr/0012-sql-over-a-logical-schema.md) by building them. Rerun: `experiments/tracer-bullet/demo2.sh` (both orders, about 30 s, port 7481, state in `run2/`).

### What was built

- **`tb query`**: read-only SQL over a logical schema, now or as of a log index (`--as-of N`) or a time (`--at`), and over a span (`--from N`). Each kind is a table; its columns are the kind revision current at the read point. Tables: `workload`, `placement`, `instance`, `outcome`, `diagnosis` (system columns `id, tenant, name, rev, writer, changeset, log_index, kind_rev`, `belongs_to` for decisions, then the kind's fields), `reference` (a reference is a join), `changeset`, `kind`, and `observation` for current reads only. With `--from`, `<kind>_history` holds every revision written in the span, each in its own shape. The SQL surface is one `SELECT` or `WITH ... SELECT` in SQLite's dialect; lists and copied facts are JSON text. For each query the logical tables are copied from history, in one read transaction, into a private in-memory SQLite database opened `query_only`, so the physical tables cannot be reached at all. Results state the schema of each table they use and their coverage.
- **Kind changes through plan and apply.** A put of `kind workload` in tenant `root` is a changeset like any other. Round 1's seed now also holds kind objects for the four decision kinds (round 1's open decision 8), so the query layer has their columns. Every stored row records the kind revision its shape follows, and the kind revision its source wrote in.
- **Migrations as data**: a list of steps, stored on the new kind revision: `rename` a field, `convert` a field with a built-in function (`wrap_list`, `first_of_list`, `int_to_string`, `string_to_int`, `join_words`), set a `default` where absent, `drop` a field. The leader checks and runs it on every current object under the admission lock, and the log entry carries the rewritten rows, not the steps to run.
- **`tb rollback --to N`**: the plan for rolling one tenant back to its declared state at log index N, converted forward through every kind migration since.
- **The scheduler compares what runs, not revision numbers**: a new revision whose runtime spec is unchanged moves the placement and instance to it at the same generation, so a migration restarts nothing.

### What works

| Check | Order A (query, then migrate) | Order B (migrate, then query) |
|---|---|---|
| Every workload failing with R0102 (a join of `workload` and `diagnosis`) | yes, now | yes, as of a time before the migration |
| What depends on `api` (`reference` joined to `workload`) | yes, now | yes, as of a time |
| The instances running at a point, with the workload revision each ran | yes, as of log 18 | yes, as of log 18 and now |
| A compatible change (new optional field with a default) plans and applies with no migration and rewrites nothing | yes | yes |
| An incompatible change without a migration is refused, listing every object it would break | yes (P0301, P0302) | yes |
| With a migration, the plan lists every rewritten object in both tenants with old and new values and its writer, and the writers still on the old shape | yes | yes |
| The kind and its 4 objects in 2 tenants change in one log entry; each rewrite is its own history row with actor `migration:workload@3` and the object's writer kept | yes | yes |
| The migration restarts nothing (same placement generation before and after) | yes | yes |
| As of before the migration: the old columns (`port`), and the same rows as a query run before the migration | yes (compared in the same run) | yes (compared with order A's) |
| As of after: the new columns (`ports`); asking for `port` now is an error, not a null | yes | yes |
| A query spanning the migration names its schema and marks `port`/`ports` absent per row | yes | yes |
| A changeset in the old shape after the migration: accepted, converted, the plan says so; a converted write is recorded as written in revision 2 | yes | not run |
| A later kind change with a partial function and no fallback is refused as not total (P0303); with a fallback it plans and names what is lost per object | yes | not run |
| A tenant rollback to before both kind changes, converted forward, shown as a plan | yes | not run |
| Another actor cannot change a person's workload (P0401); the migration is the only exception | yes | not run |

### Real output (order A, from `demo2.sh`)

The plan for the incompatible change, with its migration:

```
plan for root (read at log index 20)
  kind change: workload revision 2 -> 3, incompatible with migration
      field + ports (list<int> min 1 max 65535)
      field - port (int min 1 max 65535)
    migration (recorded as actor migration:workload@3):
      1. rename port to ports
      2. convert ports with wrap_list
    check: static: field types flow through every step to exactly the new kind's fields (total over every old shape)
    check: deterministic: steps come from a closed set of built-in pure functions; no clock, no randomness, no reads of other objects
    check: dynamic: ran on all 5 current workload objects; 5 pass the new kind
    rewrites 4 objects (root/demo: 3, root/team-b: 1):
      ~ root/demo/api rev 1 -> 2, writer stays owner: port 8080 -> absent, ports absent -> [8080]
      ~ root/team-b/worker rev 1 -> 2, writer stays team-b: port 9000 -> absent, ports absent -> [9000]
      ~ root/demo/crash rev 1 -> 2, writer stays owner: port 8081 -> absent, ports absent -> [8081]
      ~ root/demo/web rev 2 -> 3, writer stays owner: port 80 -> absent, ports absent -> [80]
    valid as they are, not rewritten: root/team-b/batch
    lossy: nothing is lost
    writer still on the old shape: team-b (last wrote kind revision 1 at log 9; tenants root/team-b; objects worker,batch)
    writer still on the old shape: owner (last wrote kind revision 2 at log 18; tenants root/demo; objects web)
    old shapes accepted and converted from kind revision 2 until a later change contracts
    kinds that refer to workload: workload.calls
    built-in code: port is read by the node assignment (this build also reads ports)
    the kind (revision 2 -> 3) and 4 objects in 2 tenants change in one log entry
  rejections: none
```

As of log 18, before the migration; the same rows came back when this ran again after it, and in order B, where it first ran after it:

```
query for root/demo at log index 18 (..., as of the past); the store is at 20
  schema   workload          kind workload revision 2 (since log 17)
  | tenant    | name  | rev | kind_rev | port | stop_grace_s |
  | root/demo | api   | 1   | 1        | 8080 | 10           |
  | root/demo | crash | 1   | 1        | 8081 | 10           |
  | root/demo | web   | 2   | 2        | 80   | 30           |
  coverage observations: none; they are not kept, so there is no table "observation" before now. What ran is known only from decisions (instance desired running) and the evidence copied into outcomes
```

Spanning the migration:

```
  span: log 18 to 25
  schema   workload_history  kind workload revisions 2 (from log 17), 3 (from log 21): the union of their columns; port absent under revision 3; ports absent under revision 2
  | name | rev | kind_rev | input_kind_rev | actor                | writer | port     | ports    |
  | web  | 2   | 2        | 2              | owner                | owner  | 80       | (absent) |
  | api  | 2   | 3        | 3              | migration:workload@3 | owner  | (absent) | [8080]   |
  | web  | 3   | 3        | 3              | migration:workload@3 | owner  | (absent) | [80]     |
  3 cells are absent: the row's kind revision has no such column (not null, not filled in)
```

The old shape after the migration (`web` with `port: 80`): the source is told, not overridden. The diff is `= workload web (unchanged, from rev 3)`, with the warning `W0301 workload web is written in the shape of kind revision 2; workload is now at revision 3. The server converted it with the kind's migration (port 80 -> absent, ports absent -> [80]).` team-b's old-shape write of `worker` with a new port committed as revision 3 with `input_kind_rev 2`, and the next kind plan lists team-b as still on the old shape.

The rollback of `root/demo` to log 4:

```
  note: workload api was written under kind revision 1; converted forward to 3 (revision 2: compatible, nothing to convert; revision 3: rename port to ports, convert ports with wrap_list)
  note: kinds are not rolled back: they belong to the root tenant, and this rolls back one tenant's declared objects
  not restorable: nothing (every migration since is lossless for these objects)
  ~ workload api (update, from rev 3)
      ports        8080 9090 -> 8080
  ~ workload web (update, from rev 3)
      stop_grace_s 30 -> 10
  - workload crash (retire, from rev 2)
```

A later change back to one port with `first_of_list` and no fallback: `error[P0303] migration.steps[1]: the migration is not total: first_of_list is partial (an empty list has no first element); give a "value" to use there`. With a fallback: `lossy: workload api in root/demo: port: first_of_list drops [9090]`.

### Decisions the ADRs leave open or get wrong (round 2)

1. **What validates a change to a kind: the bootstrap.** The kind of kinds is not validated by a kind object. Kind objects are checked by the type system compiled into the server (field names, known types, enum values, defaults that validate, reference targets that exist). `kind` itself cannot be changed by a changeset (P0107); it changes with the server version. Recommended: say so in ADR 0001. The alternative, a self-describing `kind` validated by its own previous revision, lets one changeset change the rules used to check it.
2. **Who may change a kind, and what happens in other tenants.** Kinds live in `root` here, and only the kind's writer may change it (seed kinds, written by `system`, can be taken over by any `root` actor: a gap). A `root` kind is seen by every tenant, so the migration rewrote team-b's `worker` without team-b taking part; the plan only groups the rewrites by tenant. Open: whether tenants that hold objects of a kind must approve, or are only told; tenant-local kinds and a kind name shadowing a parent's were not built.
3. **Compatible means two checks pass with no migration.** Statically, every old field keeps its type and every new field is optional or has a default; dynamically, every current object validates against the new kind (this catches a narrowed range or enum). A compatible change rewrites nothing. The default of a field it adds is filled when read (in queries and in the diff, so re-applying an unchanged object is still `unchanged`). So a stored row can lack a field its kind has. ADR 0002's "never holds a current object in a shape that revision does not describe" holds only if "describes" includes defaults; say so.
4. **How a migration is expressed.** An ordered list of four step types (rename, convert with a built-in function, default, drop), stored on the new kind revision. It cannot express: a value computed from other objects (the store track's `zone` from the instance's node is a derivation, not a migration); conditions ("if lifecycle is job"); splitting one object into two or merging two; moving objects between kinds or tenants; changing what a reference points at; arbitrary expressions (CEL was not used: it always terminates, but checking that it is total over a type is not free); records, which this prototype's type system lacks (so `command` list to a record was not tried).
5. **How totality and determinism are checked.** Totality: each built-in function declares its input and output types and whether it is total; the checker flows each field's type through the steps and requires the result to equal the new kind's fields exactly (no field left over, none missing without a default); a partial function needs a fallback value (P0303), and the plan lists every object where the fallback is used. Then the leader runs the migration on every current object and validates each result against the new kind (P0302 on failure), before proposing. Determinism: only built-in pure functions. **Finding:** replicas do not need the migration to be deterministic, because the log carries the rewritten rows, not the steps. Determinism is needed for three other things: the plan and the apply must agree (ADR 0027 binds approval to the diff); old-shape input is converted later with the same steps; and a rollback converts past state forward with them. That is why the migration is stored on the kind revision.
6. **What the plan for a kind change shows.** Field changes; the steps and the actor they will be recorded under; the checks and what they found; every rewritten object with tenant, writer, old and new values; objects valid as they are; what is lost, per object; the writers whose last write used an older shape; how long old shapes are accepted; kinds that refer to this one; the control plane's own code that reads a changed field; and that it is one log entry. ADR 0001 says "every object and every other kind the change affects"; the writers and the built-in code are the two it misses.
7. **The control plane's code reads core kinds.** The node assignment and the view read `port`; they had to change to read `ports` before the migration could apply (`EffectivePorts` in `controllers.go`). The plan lists built-in readers from a hand-written table. ADR 0001's third consequence is real: a core kind's shape is a contract with the server's code, and a change the running server cannot read must be refused, which means each server version declares the kind revisions it reads.
8. **Revisions, restarts and outcomes for rewritten objects.** Each rewritten object gets a new revision (so history has its own entry, as ADR 0002 asks). The scheduler compares the runtime spec, not the revision: same spec, same generation, no restart. A migration's rewrite does not supersede an earlier changeset's outcome. The outcome of a shape-only rewrite converges at commit, with that reason. That gives `crash`, which is failing, a converged outcome for its migrated revision: an outcome says the change took effect, not that the workload is healthy. Open: whether rewrites should have outcomes at all. Related: web's change of `stop_grace_s` also did not restart it, because the spec comparison is hard-coded; the design's per-field change effect (live, restart, replace) is what should decide.
9. **Which writers are on the old shape.** Every history row records the kind revision its source wrote in (`input_kind_rev`). A migration's rewrites are not writes by the source and are excluded. The plan lists each actor whose latest write is older than the new revision. Only actors are known, so "a source" and "a client" cannot be told apart, and an actor that wrote once long ago and never again is listed for ever.
10. **Old shapes after an incompatible change.** The kind revision states the oldest shape it still accepts (`accept_from`). Input that fails the current kind but passes an accepted older one is converted forward through the stored migrations, stored in the new shape, recorded as written in the old one, and the plan shows both forms with a warning (W0301). If the converted form equals the stored one the diff is `unchanged`. This makes one changeset do the data side of expand and contract at once while the input side stays open; contracting is a later kind change that raises `accept_from` (not run). Without `accept_from` old shapes are refused.
11. **A kind and its objects in one changeset.** Refused (P0109): objects would be validated against the old revision. Allowing it needs a rule for the order of evaluation inside a changeset.
12. **What a query sees while a migration is in flight.** Here a migration is one log entry and one SQLite transaction, and a query reads from one read transaction, so it sees all of the old or all of the new. The store track's layout run measured the same at 3,000 objects: readers during the migration saw either the old or the new column count, never a mix (`experiments/store-spike/layoutbench/results/A-homelab-rows.txt`). If large migrations are chunked behind a switch entry (benchmark B3), queries and the read point must ignore the staged rows until the switch; a query's read point must be a log index, never "whatever is in the tables".
13. **The read point.** A log index. A time is resolved to the last entry at or before it, using the leader's clock written into each entry when it is proposed (`log` table). Nothing keeps those times monotonic across leaders; a real build needs that or must say an `--at` answer is approximate.
14. **System columns and field names share a namespace.** The decision kinds have a field `revision` (the workload revision a placement was made from), which collided with the object's own revision, so the object's revision is `rev`. Field names that collide with system columns are refused for new kinds; the built-in decision kinds' `op` field on outcomes appears as `outcome_op`. The logical schema needs a fixed, documented set of system columns before any kind is written.
15. **SQL has no "absent".** ADR 0002 says a column absent on one side of a span is reported as absent, not filled in. SQL has one NULL. The prototype keeps NULL in SQL and marks a cell `(absent)` in the answer when the result includes `kind_rev` and the column is a field the row's kind revision lacks. After an alias or an expression it cannot tell. A real build needs either a typed marker in the wire format with a rule that spanning queries carry the row's kind revision, or a function such as `absent(col)`.
16. **Which schema a span uses.** The union of the columns of every kind revision in the span, for `<kind>_history`; the plain kind tables use the schema at the end. The answer names both. Note the asymmetry with decision 3: as of a point, a compatible field reads as its default; across a span, the same row shows it absent, because the row was written before the field existed.
17. **The past has no observations.** "The instances running at a point" is answered from instance decisions (desired running), which is what was decided, not what ran. The only record of what ran is the evidence copied into outcomes. The coverage line says so. ADR 0002's "results state their coverage" works, but the design's example query should say "desired" or join outcomes' evidence.
18. **Authorization on old rows.** Rows are filtered by the asking tenant's subtree now; kind rows from `root` are visible to all. Nothing else was built.
19. **The physical schema behind the logical one.** The prototype copies the logical tables into an in-memory database per query, which isolates the physical tables completely and costs a full copy of the visible state per query: right for a spike, wrong for a store. The store track measures typed tables per kind revision with a `kind_revs` table (its layout A) and generic tables with views (layout B); this round did not redo that.
20. **Rollback.** One tenant's declared objects at a past index, converted forward through the migrations since, with deletes for objects created later. An object deleted since comes back under a new identity (ADR 0008); one whose name now belongs to another identity gets a new revision of that identity; a different actor applying it would change writers (noted, and now refused by P0401). Kinds are not rolled back. Design.md's "rolling back is one step" for a kind is not true when the change was incompatible: going back is a new kind change with its own migration, which can be lossy (the `first_of_list` example).

### Round 1 findings fixed in this round

From the independent verification above:

- **Break 16, the same name twice in one changeset:** fixed. Evaluation rejects it (P0110). The apply loop no longer exits on an entry whose rows break a constraint: it rolls back that entry's rows, records the index in the `log` table as `apply-failed` with the error, advances the applied index, and the proposer gets an error. The skip path was not exercised, because evaluation now rejects the only known trigger.
- **Breaks 2 and 5, a committed changeset with no outcome:** fixed. The opening outcomes are rows in the changeset's own log entry, and `Propose` no longer uses the HTTP request's context. `stretch.sh` now shows the workload insert and its outcome at the same log index.
- **Break 17, one writer per object:** fixed for declared objects. A put or delete by an actor other than the object's writer is refused (P0401). A kind migration is the only path that rewrites another writer's object, and it keeps the writer.

### What could not be verified (round 2)

- **Size.** A handful of objects. The one-entry migration and the per-query copy were not measured; the store track's B3 and layout runs cover size.
- **More than one member.** The claim that replicas do not need deterministic migrations rests on the log carrying rows, which round 1 built; it was not run on replicas.
- **Contracting** (raising `accept_from`) and a kind change refused because the running server cannot read it: designed, not run.
- **A record type** and therefore `command` list to a record.
- **The real node.** Round 2 ran on the fake node only. The real node runs round 1's `demo.sh` unchanged with this code.

### What this means for the ADRs (round 2)

- **ADR 0001, Consequences:** add "The kind of kinds is the server's type system: kind objects are validated by it, and it changes only with the server version, not by a changeset." And: "A core kind's shape is also a contract with the control plane's own code. The plan for a kind change lists the built-in code that reads each changed field, and a change the running server cannot read is refused." And extend "Its plan must show every object and every other kind the change affects" with "and every writer still on the old shape".
- **ADR 0002, decision paragraph,** after "must carry a migration in the same changeset": add "A migration is a list of declarative steps (rename, set a default, drop, convert with a built-in function), stored on the new kind revision. The leader checks it for totality against the old and new kinds, runs it on every current object before proposing, and the log entry carries the rewritten rows. A compatible change rewrites nothing, and a field it adds reads as its default."
- **ADR 0002, "A source behind a migration is told, not overridden":** replace "Until the contracting changeset, the server accepts the old shape and converts it" with "The kind revision names the oldest shape it accepts. Input in an accepted older shape is converted forward through the stored migrations, and recorded with the kind revision it was written in; that record is how the plan for a contracting change lists the writers still on the old shape."
- **ADR 0002, "A migration is its own actor":** add "A rewrite that changes nothing that runs restarts nothing and does not supersede the outcome of an earlier changeset."
- **ADR 0002, "An as-of query uses the schema of its time":** add "A query over a span uses the union of the columns of the kind revisions in it, and every row carries the kind revision it was written under. SQL has no absent value, so absence is marked in the answer, not in SQL."
- **ADR 0002, new bullet on other tenants:** "A change to a kind rewrites objects in every tenant that sees the kind. The plan groups the rewrites by tenant." Then decide whether those tenants approve or are only told.
- **ADR 0002, Consequences, rollback:** add "Rolling back an incompatible kind change is a new kind change with its own migration, which may be lossy." Design.md's "Rolling back is one step" (Changing a kind) should say this.
- **ADR 0012, Consequences:** add "Every logical table has a fixed set of system columns (identity, tenant, name, revision, writer, changeset, log index, kind revision), and kind fields may not use those names." And: "A query's read point is a log index; a time is resolved to the last entry at or before it by the time recorded in the entry."
- **Design.md, the first demonstration's example query** ("the instances that were running a given revision"): the past holds decisions, not observations, so it answers "desired running"; say so, or have outcomes keep what ran.

## Round 3: readiness, memory and dependencies

Implementer A (control plane) built this round with B (node). `demo3.sh` on the real node, gVisor with one network namespace per instance, shows the five diagnoses the design lists in its own message format. Then it fixes three of them, and each diagnosis ends. Run: `./demo3.sh` (real, 35 s) or `./demo3.sh --fake` (26 s). `demo.sh` (real and `--fake`), `demo2.sh` and `stretch.sh` still pass after this round.

### What was built

- **Readiness in the model.** The node probes every declared port (TCP, 1 s period) at the instance's address and reports `ready` with per-port results. The control plane decides from that report. An instance is ready when its main process runs, every declared port accepts, and the probe that said so ran at least 1 s after start and arrived in a report less than 6 s old. Round 1's "running for 3 s" rule is gone. That rule is what let break 9 converge on a stale report.
- **Workload fields** `memory_mib` (default 256), `ready_within_s` (default 10) and `env`. They go to the node as `memory_bytes`, `readiness` and `env`.
- **Addresses.** The control plane assigns each instance an IPv4 address from the subnet the node registers, and keeps it across generations on that node. The node derives the IPv6 address from the instance ID. Peers (the workloads it `calls`) go to the node with both addresses and are written into `/etc/hosts`.
- **Restarts as decisions.** An exit or a failed pull is followed, after a backoff, by a new placement generation: 5 s, doubling, capped at 5 min, so the fourth failure waits 40 s. The failures in a row are kept on the instance decision.
- **Diagnoses that open and end** (`internal/controllers/health.go`). Each is a decision written by the actor `health`, with `opened_at`, `ended_at` and `end_reason`.
- **The cause followed along references.** R0107 names the callee's open diagnosis, recursively, and `explain` prints the deepest known cause. The plan warns when a workload calls something new (W0201) or not ready (W0202).
- **Protocol:** `PROTOCOL.md` section 4, which includes the answers to B.

### Real output (`demo3.sh`, real node, cut for length)

R0101 and R0102 print as in round 1, now with "next retry in N s".

```
error[R0105]: a declared port does not accept connections
  --> examples/round3/listener.json:1   {"changes": [{"op": "put", "kind": "workload", "name": "list ...
  instance obj_5466ee5c generation 1 on node nextgen-node (fd54:9f6f:1b55:1:c295:d0b:d7d9:b336, 10.88.0.4) has run 8 s (ready_within_s is 8); port 8080 does not accept connections: port 8080: connection refused at fd54:9f6f:1b55:1:c295:d0b:d7d9:b336
  the instance listens on 9090
  process: PID 1, CPU time 10ms: httpd
  last output:
      serving on 9090
  help: the process listens on 9090, not 8080: declare port 9090, or make it listen on 8080
  more: tb explain workload listener

error[R0106]: the instance ran out of memory
  --> examples/round3/hog.json:2   {"op": "put", "kind": "workload", "name": "hog", "fields": { ...
  instance obj_865cc192 generation 1 on node nextgen-node (fd54:9f6f:1b55:1:47a1:f7bc:bf5d:77d4, 10.88.0.5): its main process was killed for memory, exit code 137 after 0.1 s
  kills for memory in this generation: 2
  memory limit 64.0 MiB (memory_mib 64), peak use 64.0 MiB
  last output:
      allocating 200 MiB
      50 MiB
  help: raise memory_mib above 64, or make the process use less; memory_mib is both what is reserved and the limit
  next retry in 4 s
  more: tb explain workload hog

error[R0107]: a workload it calls is not ready
  --> examples/round3/deps.json:3   {"op": "put", "kind": "workload", "name": "web", "fields": { ...
  instance obj_348c2fe3 generation 1 on node nextgen-node (fd54:9f6f:1b55:1:6feb:1117:9c6e:ab6f, 10.88.0.7) has run 8 s and is not ready: port 80: connection refused at fd54:9f6f:1b55:1:6feb:1117:9c6e:ab6f
  it calls api, which is not ready:
  caused by error[R0102]: the main process exits on start  (api)
      instance obj_80330174 generation 1 (now 2) on node nextgen-node (fd54:9f6f:1b55:1:689e:1604:3eb7:888, 10.88.0.6) exited with code 1 after 0.2 s, 2 times in a row
      last output:
          api starting
          FATAL: environment variable DB_HOST is not set
      next retry in 6 s
  last output:
      waiting for api
      wget: download timed out
      waiting for api
      wget: download timed out
      waiting for api
  help: fix api first; web is not restarted for this, so if it keeps retrying api it becomes ready with no change to web
  more: tb explain workload web

== explain web
  log 24  placement insert   obj_d57ddcd617584fb3 rev 1 by scheduler: gen 1 rev 1 on nextgen-node (only registered node, session 7983dccf)   [cause: place web rev 1 (cs_6)]
  log 31  diagnosis insert   obj_231d3d106870c8f9 rev 1 by health: R0107 opens: a workload it calls is not ready (generation 1, revision 1); calls api, which is not ready (R0102)   [cause: web: R0107 opens at generation 1]
  log 32  outcome update     obj_2db8ac5af203f27f rev 2 by outcome: cs_6 failed (evidence: running gen 1 session 7983dccf seq 61)   [cause: cs_6 web: failed]
  open diagnosis, followed along references:
    web error[R0107]: a workload it calls is not ready (generation 1, since 01:10:16)
    api error[R0102]: the main process exits on start (generation 1, since 01:10:07)
  deepest known cause: api error[R0102]: the main process exits on start
    instance obj_80330174 generation 1 (now 2) on node nextgen-node (fd54:9f6f:1b55:1:689e:1604:3eb7:888, 10.88.0.6) exited with code 1 after 0.2 s, 2 times in a row
    last output:
        api starting
        FATAL: environment variable DB_HOST is not set
    next retry in 6 s

== the plan for a new change to web now warns that api is not ready
  ~ workload web (update, from rev 1)
  warning: W0202 web calls api, which is not ready now: error[R0102] the main process exits on start since 01:10:07, 2 times in a row. web will start and wait; until api is ready, web's diagnosis will name api's.


== restarts: crash has been restarted with backoff since step 2
  decision   instance obj_d8864a46e70d1df4 desired running, address 10.88.0.3, 2 failures in a row before this generation (generation 2 ended (exit code 1), 2 in a row; waited 10s)
  now        failed: the main process exits on start
      instance obj_d8864a46 generation 1 (now 3) on node nextgen-node (fd54:9f6f:1b55:1:7e69:c1a1:b967:5749, 10.88.0.3) exited with code 1 after 0.2 s, 3 times in a row
      next retry in 16 s

== FIX api: give it DB_HOST. api converges; web becomes ready by itself, with no change to web
committed changeset cs_7 at log index 33, actor owner, tenant root/demo
  api rev 2  progressing  placed on nextgen-node, generation 3   [+0.0s]
  api rev 2  progressing  node reports pulling   [+0.3s]
  api rev 2  progressing  node reports starting   [+0.5s]
  api rev 2  converged    ready at generation 3: the main process runs and port 8080 accepts connections (session 7983dccf, seq 69)   [+1.8s]
   (exit 0: 0 converged, 3 failed)
   web is ready
  decision   placement gen 1 (rev 1) on nextgen-node by scheduler (facts: only registered node, session 7983dccf)
  decision   instance obj_348c2fe38a7c9418 desired running, address 10.88.0.7
  now        ready: ready at generation 1: the main process runs and port 80 accepts connections
  diagnosis  error[R0107] a workload it calls is not ready, generation 1 (rev 1), opened 01:10:16, ended 01:10:19: cleared: ready at generation 1 (revision 1)
  now        ready: ready at generation 3: the main process runs and port 8080 accepts connections
  diagnosis  error[R0102] the main process exits on start, generation 1 (rev 1), opened 01:10:07, ended 01:10:18: cleared: ready at generation 3 (revision 2)

== every diagnosis, when it opened and when it ended (a query over the diagnosis decisions)
query for root/demo at log index 45 (2026-12-08T06:10:28.667212Z, now); the store is at 45
  schema   diagnosis         kind diagnosis revision 1 (since log 3)
  schema   workload          kind workload revision 1 (since log 3)
  | name     | code  | generation | workload_revision | opened   | ended    | end_reason                                  |
  |----------|-------|------------|-------------------|----------|----------|---------------------------------------------|
  | badimage | R0101 | 1          | 1                 | 06:09:54 | null     | null                                        |
  | crash    | R0102 | 1          | 1                 | 06:09:55 | null     | null                                        |
  | api      | R0102 | 1          | 1                 | 06:10:07 | 06:10:18 | cleared: ready at generation 3 (revision 2) |
  | web      | R0107 | 1          | 1                 | 06:10:16 | 06:10:19 | cleared: ready at generation 1 (revision 1) |
  | listener | R0105 | 1          | 1                 | 06:10:05 | 06:10:21 | cleared: ready at generation 2 (revision 2) |
  | hog      | R0106 | 1          | 1                 | 06:10:06 | 06:10:28 | cleared: ready at generation 3 (revision 2) |
  (6 rows)
```

On the real node `web` first went from R0107 to R0105 in the second after `api` became ready, because `web` retries `api` only every 2 s. The fix: an R0107 is not replaced by R0105 while the callee's diagnosis is still open or ended less than `ready_within_s` ago. The run above is after that fix.

### Decisions the ADRs leave open (round 3), with the answer built

1. **What "ready" means.** The main process runs and every declared port accepts a TCP connection. The verdict comes from a probe at least 1 s after start (`MinUp`) in a report less than 6 s old (`FreshFor`). A workload with no ports is ready after 1 s running. *Recommend* as built; the design's readiness section should state the freshness and minimum-up rule.
2. **How long "not ready" is allowed** before a diagnosis: the workload field `ready_within_s`, default 10 s. *Recommend* a field, not a global.
3. **Not ready does not restart.** There is no liveness rule; only an exit or a failed pull restarts. *Recommend* this until the design adds liveness on purpose.
4. **A restart is a new placement generation**, with failures in a row on the instance decision rather than on the diagnosis, so a crash loop does not rewrite the diagnosis on every failure. Backoff 5 s doubling, cap 5 min. *Recommend* as built.
5. **One open diagnosis per workload**, keyed by code and workload revision. It ends when the instance is ready ("cleared"), when another code replaces it, or when the workload retires. *Recommend* as built.
6. **Outcome versus diagnosis.** An outcome fails when a diagnosis opens for its revision and is terminal for it. A later recovery ends the diagnosis but does not rewrite the outcome. In the run, `web`'s changeset stays failed while `web` is ready. *Recommend* this, and say in ADR 0028 that an outcome is a verdict at a time and the diagnosis is the current state.
7. **Dependencies do not order start.** `web` starts with `api` and waits. The plan warns (W0201 for a callee in the same changeset, W0202 for one not ready now). `web` gets R0107 only when `web` itself is not ready by its deadline while a callee is not ready; a ready `web` gets nothing. It clears by itself, with no new decision about `web`, when `web` becomes ready. *Recommend* as built: start ordering would hide the problem rather than name it.
8. **Unresolved references block placement** (ADR 0008: dependents wait). Round 2's break 14 placed them; now they wait. *Recommend* as built.
9. **Who picks the address.** The control plane picks IPv4 from the node's announced subnet, and the node derives IPv6 from the instance ID. *Recommend* that the control plane picks every address once there is more than one node.
10. **IPv4-only listeners (B's question).** The node probes the IPv6 address and also reports the IPv4 result per port. By the design's rule (the declared port accepts at the instance's address, and the cluster is IPv6-first), a process that listens on IPv4 only is not ready. The diagnosis is R0105, with "accepts on IPv4 only" and the help "make the process listen on [::]:PORT (all addresses), not 0.0.0.0". *Recommend* keeping the rule and the specific message. Many images bind 0.0.0.0, so this will be the most common R0105.
11. **An out-of-memory kill inside a running sandbox** (B: a child can be killed while the main process lives) opens R0106 and keeps the instance not ready for 30 s after the kill. *Recommend* as built.
12. **`memory_mib` is both the reservation and the limit**, default 256 MiB. *Recommend* this for now: one number, as the design says, and the scheduler's sum stays honest.
13. **Sessions are ordered per node**, and evidence must come from the placed node: verifier breaks 11 and 12 are fixed (`409 stale_session`, `wrong_node`). Break 13 (two agents with one node name) is still open.
14. `demo2.sh` runs with `--no-restart` so round 2's same-generation statements stay true.
15. **Source lines** (`--> file:line`) come from the CLI's own file at apply time. The server does not store them.
16. **`ended_at` on a diagnosis** now means it cleared. In round 1 it meant the run ended. The run time is in the facts.

### What could not be verified (round 3)

- **IPv4-only on the real node.** The control plane's rule and message are built, and B's agent reports per-port IPv4 results. `demo3.sh` does not run an IPv4-only listener (busybox `httpd` binds both).
- **A child killed for memory while the sandbox runs**, on the real node. B's `oomhelper` stub scenario covers the node side. On the control plane it was run on the fake node only.
- **More than one node**, so placement around memory and address allocation across nodes.
- **Dependency cycles.** `calleesFirst` breaks them by name order. R0107 following a cycle stops at the first repeat, which was not exercised.
- **Restart cap at 5 min:** computed, not waited for.

### What this means for the ADRs (round 3)

- **ADR 0028:** add "A diagnosis opens and ends as decisions. It ends when the instance it names is ready, when another diagnosis replaces it, or when the workload is retired, and the end records which. An outcome that failed stays failed; the diagnosis is the current state." And: "Failures in a row are counted on the instance, not the diagnosis; a restart is a new placement generation after a backoff that is itself recorded."
- **ADR 0008:** keep "dependents of an unresolved reference wait", and add "A resolved callee that is not ready does not delay its callers' start. The plan warns, and the caller's diagnosis names the callee's."
- **ADR 0017:** add "A diagnosis caused by a reference is followed along the reference when it is read, not copied when it is written, so it shows the callee's current diagnosis and ends without a new decision about the caller."
- **Design.md, readiness:** state the rule as "the main process runs and every declared port accepts at the instance's address, from a probe at least 1 s after start in a report fresh within a few seconds". Add `ready_within_s` as the deadline, and "a process that listens on IPv4 only is not ready".
- **Design.md, scheduling:** "`memory_mib` is both what is reserved and the limit; default 256 MiB."
- **Design.md or ADR on nodes:** "Node sessions are ordered; a replaced session is refused, and evidence counts only from the node the instance is placed on."

## Independent verification of rounds 2 and 3

Done on 2026-12-08 by a verifier that built neither round, on copies of the committed code made with `git archive HEAD experiments/tracer-bullet` into `experiments/.verify/tracer-bullet-r23` (untouched, used for the reruns) and `experiments/.verify/tracer-bullet-r23-hook` (fault injection: `TB_CRASH=before-commit|after-commit|before-reply` in the apply handler, and `TB_CRASH=mid-apply`, which `SIGKILL`s the server halfway through writing a kind change's rows, before the SQLite commit). The patch is `experiments/tracer-bullet/verify/round23/hook.patch`. The real node is the OrbStack machine on the laptop (gVisor, one network namespace per instance), used only through `tb-` objects and cleaned after every script. Scripts are in `experiments/.verify/tracer-bullet-r23-checks/` with transcripts in `out/`; the ones worth keeping are copied to `experiments/tracer-bullet/verify/round23/` (`r1-*.sh`, `r2-*.sh`, `r3-*.sh`, `rerun.sh`, workloads in `wl/`).

### Rerun from clean

| Script | Runs passed | Duration (1, 2, 3) | Output checked |
|---|---|---|---|
| `demo.sh` (real node) | 3 of 3 | 9.2 s, 6.7 s, 7.3 s | R0102, R0101, apply to converged 2 s |
| `demo.sh --fake` | 3 of 3 | 6.4 s, 6.6 s, 7.0 s | the same |
| `demo2.sh` | 3 of 3 | 16.9 s, 19.6 s, 17.2 s | `SAME ROWS` in both orders, `rewrites 4 objects (root/demo: 3, root/team-b: 1)`, the lossy line, P0303 |
| `demo3.sh` (real node) | 3 of 3 | 36.8 s, 37.2 s, 47.0 s | R0101, R0102 twice, R0105, R0106, R0107; 6 diagnosis rows; `web is ready` |
| `demo3.sh --fake` | 3 of 3 | 27.5 s, 28.6 s, 28.4 s | the same |
| `stretch.sh` | 3 of 3 | 39.7 s, 38.4 s, 39.1 s | exit 0 |

The demos hold. `demo2.sh` runs in under 20 s, not the 30 s the note gives.

### Is round 2 real?

Checked from `raft.db` and `state.db`, not from `tb`'s printing (`r2-checks.sh real`):

- **One entry carrying results: yes.** The r3 migration is one raft entry of 10 rows: the kind row (with the steps stored on it as data), four rewritten workloads in two tenants carrying `ports` values already computed, each with actor `migration:workload@3` and its writer kept, and five outcome rows. `store.go` contains no migration code at all, so the apply loop cannot recompute anything.
- **History keeps the old shape: yes.** The `history` rows before the migration still hold `port`, the rewritten rows hold `ports`, and `kind_rev` and `input_kind_rev` are as described. No generation changed with `--no-restart`.
- **As of the migration's index, and one either side:** as of M-1, `port` works and `ports` is an error; as of M and M+1, the reverse. `--at` the entry's own timestamp gives kind revision 3; 1 µs earlier gives 1. Exact.

### Break attempts, round 2 (fake node)

| # | Attempt | Result |
|---|---|---|
| 1 | A migration partial on real data: an object with `ports: []` and a fallback of the wrong type (`"eighty"`), a fallback out of range (`0`), and a narrowed `max` with no migration | **Holds.** Each is refused with P0302 naming the object, before proposing: the raft entry count is the same before and after (32, 32). The narrowed range is called "compatible" by the static check and caught by the dynamic one. |
| 1b | The same wrong-typed fallback when no current object needs it | **Accepted.** The kind stores a migration whose fallback (`"eighty"`) fails the field's own type. The static check asks for a fallback but does not type-check it, so any later conversion that needs it (old-shape input, a rollback) produces an invalid object. |
| 2 | A kind change racing an old-shape apply of `api`, 10 rounds | **Holds.** Serialized by the admission lock; in both orders `api` ends with `ports: [8081]` at kind revision 3, recorded as written in revision 2. Without `accept_from`, the losing write is refused (P0103). |
| 3 | `kill -9` in the middle of applying the kind-change entry, and after commit, and before the reply | **Holds.** Mid-apply: committed in raft, nothing in SQLite (kind revision 2, no `ports`); on restart the entry replays whole; the retry replays the same log index. |
| 4 | Two incompatible changes to one kind in one changeset | **Holds:** P0110. |
| 5 | Changing the kind of kinds | **Holds:** P0107. |
| 6 | A kind declared in another tenant, including a name already used in `root` | **Holds** as designed: P0106; kinds are global and live in `root` only. Shadowing is not built. |
| 7 | **A decision kind changed by a changeset** (rename `diagnosis.code` to `kode`, by an actor `mallory` in `root`) | **Fails.** Accepted. The dynamic check ran on "0 current diagnosis objects" while one existed (it only reads declared objects); no diagnosis row was rewritten; `SELECT kode FROM diagnosis` returns null; the health controller keeps writing `code`; the kind's writer is now `mallory`. ADR 0002's "never holds a current object in a shape that revision does not describe" is broken for decisions. |
| 8 | A migration renaming the field a reference goes through (`calls` to `deps`) | **Partly.** Refs follow the new path and delete protection holds (P0201 from both `web.deps` and another kind's `route.targets`), R0107 still works (health reads the `refs` table). But W0201 and W0202 vanish and the node's peers (`/etc/hosts`) come from `Fields["calls"]` and are now empty. The plan's "built-in code" line says only "references (plan, delete protection)". |
| 9 | **A migration renaming `image` to `img`** | **Fails.** The plan lists "image is read by the node assignment" and refuses nothing. After apply every workload in every tenant got a new placement generation (1 to 2 for all five), because the spec hash reads `image` by name; on a real node each would start with an empty image. "A migration restarts nothing" holds only when no field the server reads is renamed. |
| 10 | A spanning join of `workload_history` and `instance_history` (only workload migrated) | **Wrong.** With `i.kind_rev` last, `port` shows `null`, not `(absent)`; decision rows are stored with `kind_rev` 0. With a literal `3 AS kind_rev`, cells are marked `(absent)` from a value the query made up. The note admits aliases and expressions; joins and the wrong `kind_rev` column are not mentioned. |
| 11 | A query as of a time the actor had no access | **Cannot be tested:** there is no access model. The tenant is the unauthenticated `X-Tenant` header; any caller sending `root` reads every tenant's history. The coverage line "by the asking actor's rights now" describes rights that do not exist. |
| 12 | Rollback of `root/demo` across the lossy r4 migration (`api` had `[8080, 9090]`) | **Holds.** `not restorable: workload api: kind revision 4: port: first_of_list drops [9090]`, also in the JSON. A rollback by another actor is refused with P0401. |

**Other tenants' objects.** The claim is true: root's `platform` rewrote team-b's `worker` with no approval. Only the actor applying the kind change saw the plan, which groups the rewrites by tenant. team-b is shown nothing ahead of time. Afterwards it finds an outcome row `converged: shape-only rewrite` in its own tenant, a history entry "rev 2 by team-b (actor migration:workload@3)" in `explain`, and a W0301 on its next apply.

### Break attempts, round 3

| # | Attempt | Node | Result |
|---|---|---|---|
| 1 | Where the probe connects | real | **Holds.** The agent runs in the machine's root network namespace and dials the instance's IPv6 ULA address over a host route to the instance's veth. The instance's namespace has `lo` and `eth0` with no kernel address, because gVisor's netstack (`--network=sandbox`) owns it. The process tree is agent, `sh`, `runsc run`, then `runsc-gofer` and `runsc-sandbox` with its `gvisor_sentry` children; `runsc ps` shows `httpd` as PID 1. The reason text names the IPv6 address. The agent also dials the IPv4 address every period (seen as TIME-WAIT from the bridge address). |
| 2 | A process that listens on IPv4 only (`httpd -p 0.0.0.0:8080`) | real | **Partly.** It is not ready, and R0105 opens. The agent's reason text says "accepts at the IPv4 address ... only". But the structured diagnosis and its help (`listen on [::]:PORT`) never fire. The agent sends `"ipv4": "accepting"` (a string), while the control plane reads `ipv4_accepting` (a bool, as PROTOCOL.md 4.4 specifies), so `IPv4Only` is always empty and the help is the generic "make the process listen on 8080". |
| 3 | Listens, then stops after 12 s, with a caller every 2 s | real | **Holds for the callee:** not ready within a probe or two, then R0105 after `ready_within_s`. **Callers are not told:** the caller stays ready with no diagnosis, because R0107 needs the caller itself to be not ready. |
| 4 | Accepts and never answers (`nc -lk -e sleep`) | real | Ready and converged, and so is its caller, whose requests time out. Expected (TCP accept is the rule), but it is the case a TCP probe cannot see. |
| 5 | A child killed for memory (64 MiB; the main process lives) | real | **Holds, with one wrong line.** R0106 opens: "a process inside it was killed for memory; the main process still runs", "kills for memory in this generation: 1", from the cgroup's `memory.events` `oom_kill` count (the code never knows which process). It clears 30 s later at the same generation. But `explain` also prints "restarted: a new generation is starting", and nothing restarted. |
| 6 | `memory_mib: 16`, the smallest value allowed, which is about gVisor's own overhead | real | **Not caught.** Accepted with no warning. In one run `httpd` became ready and converged; in another the cgroup recorded `oom_kill 2` within 2 s, and the instance restarts every time. `memory_mib: 8` is refused (P0102). |
| 7 | A dependency cycle, neither ready | fake | R0107 on each, naming the other. `explain` stops at the repeat, and its "deepest known cause" is the other R0107. The real fault (neither listens on its declared port, an R0105) is hidden by the cycle. |
| 8 | A chain c → b → a where a exits, then a fixed | fake | **Explain reaches a** (`deepest known cause: a error[R0102]`). After the fix all three end, but **in the wrong order**: c's and b's R0107 end 1 s *before* a's R0102. The fake node lets callers see a as ready before the control plane's freshness rule does. |
| 9 | Flapping: up 4 s, down 4 s, for 60 s | real | **No damping.** 8 diagnoses opened and 7 cleared: 15 log entries in a minute, two per flap, without bound. ADR 0028 only says "when it starts and when it clears, not on every report" and has no rate limit; the prototype meets the letter. |
| 10 | Backoff over 12 failures in a row (`--backoff 20ms`) | fake | **Holds.** 20, 40, 80 ... 40.96 s; counts right; one diagnosis across the loop. The 5 min cap is in code, not waited for. |
| 11 | **Ready for 4 s, then exits 1, for 90 s** | real | **Backoff never grows.** Each ready resets the failures, so every cycle is "1 in a row; waited 5s", a new generation about every 10 s, and two diagnosis entries (R0102 "exits on start" for a process that ran 4 s ready, then "cleared") plus two instance entries: about 24 log entries a minute for ever. |

### Round 1's failures, retested

| Round 1 break | Retest | Fixed? |
|---|---|---|
| 2, `kill -9` between commit and the first outcome | Crash hooks before commit, after commit and before the reply: the workload and its outcome share one log index, and each retry replays and converges | Yes |
| 5, a client disconnect mid-apply | 200 applies with `curl -m 1..12 ms`: 198 committed, 0 without an outcome; retries replayed 198 | Yes |
| 12, a report from a different node | Refused as `wrong_node`, not stored | Yes |
| 11, an old session re-registering | 409 `stale_session` while the server is up. **After a `kill -9` restart of the control plane, the replaced session registers first and its `exited` report counts toward health**, writing R0104 to the log before the real session takes over: the "replaced" set is in memory only | Partly |
| 13, two agents with one node name | The newcomer takes over; the first exits on `stale_session` after about 20 s (the note says so) | No, as stated |
| 9, a container dying while the agent is down | Real node: an outcome now converges only on a fresh ready probe, so a process that was really ready converges honestly. While the agent is down the view says unknown; when it returns, exit 9 is recorded and R0102 opens (round 1 wrote no diagnosis) | Yes |
| 16, the same name twice in one changeset | P0110, also for put plus delete of one name | Yes |
| 17, another actor editing a person's workload | P0401 on put and delete. But `X-Actor` is an unauthenticated header, so sending `owner` passes | Yes, for honest clients |

### Claims the note overstates, omits or gets wrong

- **Wrong:** round 3 decision 10 says R0105 for an IPv4-only listener says "accepts on IPv4 only" with the `[::]` help. With the real agent it never does: the agent and the control plane disagree on the field name and type (`ipv4` string versus `ipv4_accepting` bool). The note lists IPv4-only as not run on the real node; running it shows the protocol mismatch.
- **Wrong:** "Every stored row records the kind revision its shape follows." Decision rows (placement, instance, outcome, diagnosis) are stored with `kind_rev` 0.
- **Omitted:** decision kinds can be changed by a changeset, by any `root` actor, and their rows are not migrated or checked (round 2 break 7). Decision 2 mentions seed-kind takeover but not this consequence.
- **Overstated:** "a change the running server cannot read must be refused" is recommended, but the plan's built-in-readers table is the only guard. It is incomplete: `calls` feeds peers and warnings, and `memory_mib`, `ready_within_s` and `env` are not listed. It refuses nothing, so renaming `image` restarts every workload in every tenant (breaks 8 and 9). "The migration restarts nothing" is true for the demo's migration, not for migrations in general.
- **Omitted:** a migration's fallback value is not type-checked when no current object needs it (break 1b).
- **Understated:** decision 15 says absent marking fails after an alias or expression. It also fails on joins and trusts any column named `kind_rev` (break 10).
- **Overstated:** decision 18 and the coverage line, "by the asking actor's rights now". There are no rights. Tenant and actor are request headers, so P0401 and tenant filtering hold only for clients that tell the truth.
- **Omitted:** failures in a row reset when the instance is ready, so a process that crashes after becoming ready restarts every 5 s indefinitely, writing about 24 log entries a minute, and is labelled "exits on start". Decision 4's "5 s doubling, cap 5 min" describes only crashes before ready.
- **Omitted:** flapping writes two diagnosis entries per flap with no bound, and diagnoses in a chain can end callers first.
- **Omitted:** the smallest `memory_mib` the kind allows (16) is at gVisor's own overhead (NODE-NOTES says about 16 MiB), and the plan does not warn.
- **Omitted:** callers of a workload that stops listening stay ready with no diagnosis, and a cycle hides the real cause.
- **Slightly wrong:** a child OOM's `explain` says "restarted: a new generation is starting" when nothing restarted. `demo2.sh` takes under 20 s, not about 30 s.
- **Not mentioned among round 1's fixes:** the zombie session after a control-plane restart (round 1 break 11 is fixed only while the process stays up).
- **Confirmed as stated:** one log entry with result rows; history keeps the old shape; as-of exact at the migration index and at `--at` to the microsecond; P0302 and P0303 before proposing; atomic apply under `kill -9`; P0107, P0106, P0110; the lossy rollback plan; the old-shape conversion with W0301 and `input_kind_rev`; the readiness rule (fresh probe, MinUp, `ready_within_s`); R0106 from the cgroup kill counter; backoff doubling; explain following references; and round 1 breaks 2, 5, 9, 12, 16 and 17.

### What the design should learn

Round 2's core claim holds: a kind change is one log entry of results, atomic under a crash, and history keeps its shapes. The gaps are at the edges of "kind". Decision kinds and fields the server's own code reads are part of the server's contract, not data that anyone in `root` may migrate. The server needs to declare which kinds and fields it reads, and the leader should refuse a change to them, not list them in the plan. Readiness works on the real node, and the probe really dials the sandbox's IPv6 address. But the agent and control plane drifted apart on the one field that makes the IPv4-only diagnosis useful, which a protocol test would catch. ADR 0028 needs a damping rule: a rate bound on diagnosis transitions, and a failure counter that does not reset on a short-lived ready, or a flapping or crash-after-ready workload writes to the log without limit. Node sessions need durable ordering that survives a control-plane restart.
