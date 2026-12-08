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
