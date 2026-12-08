# Build plan for the first build

- **Status:** Draft.
- **Scope:** The first build described in [design.md](design.md) (Build path): the store, the typed model, plan and apply, history and explain, and real OCI images run in the Sandbox class on one machine.
- **Goal:** Run the seven steps of the first demonstration, and survive the failures the spikes found. Every stage ends by running some of them.

## How the build works

- **Five stages, each ending in a demonstration.** A stage is done when its script runs. The script is the stage's only test ([AGENTS.md](../AGENTS.md), Tests). Each script includes the failures that verifiers found in the spikes and that the real build must survive.
- **A fresh codebase, with the prototype as a reference.** The tracer bullet in `experiments/tracer-bullet` answered its questions in a shape the spikes then rejected: one table of JSON objects, where measurement chose a table per kind revision; a raw database handle exposed by its store, through which a write outside the log crept in; sessions held in memory; tenant and actor taken from unchecked headers, so its queries had no access model; and the protocol written twice by hand, so a field the agent sent as `ipv4` was read as `ipv4_accepting` and a diagnosis never fired ([research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)). Growing it would mean replacing each of these.
  - **Carried over:** the demonstration scripts (`demo.sh`, `demo2.sh`, `demo3.sh`, `stretch.sh`) and the verifiers' break scripts (`verify/`, `verify/round23/`), rewritten for the new command-line tool, with the crash points of `verify/round23/hook.patch` built into the binary; the example changesets in `examples/`; `PROTOCOL.md`, as the first draft of the typed schema; the node agent's gVisor findings in `vm/NODE-NOTES.md`, its transcripts in `internal/nodeagent/testdata/` and `vm/setup.sh`; and the lists of open decisions (the tracer-bullet note's decisions, NODE-NOTES's open decisions and `experiments/phase3/*-open-choices.md`), which become the stages' Decides and Blocked by entries.
  - **Not carried:** any of its Go code. The new packages are written to the ADRs, and the prototype is read, not imported. The query grammar and query worker in `experiments/query-security`, and the TypeScript bake-off in `experiments/config-bakeoff-typescript`, are read the same way in stages 3 and 5.
- **What is still most uncertain comes first.** Measurement has made some of the store's layout decisions: a table per kind revision named by an id, with no SQLite views and a budget on schema objects; etcd's order of sending before syncing; and large migrations in chunks behind one switch ([research/spike-store.md](research/spike-store.md)). Where checkpoints run and where tenant queries read are still open ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open)). What remains most uncertain is evidence. In the prototype, sessions, reports from the wrong node, flapping and crash loops broke more often than anything else, and the damping bound and where the order of sessions is kept are still unchosen. So the store and changesets come first, because everything stands on them and the prototype's worst store failures came through changesets; evidence second; kind changes and tenant queries third; the real runtime, which the prototype already ran under gVisor, fourth; authoring, which reuses bake-off code, last.
- **A fake node before the real one.** Stages 2 and 3 run against a fake node built from the same protocol schema as the real agent. It plays scripted behavior, such as "exit on start" or "report late", on demand and on a Mac. The real runtime arrives in stage 4, and the fake node stays as the harness for the control plane's scenarios.
- **Building tests the ADRs.** Each stage names the ADRs it tests. When the code disagrees with an ADR, the ADR is rewritten in the same commit as the code that showed it.
- **Decisions and owner choices.** "Decides" lists the decisions a stage forces. Each is made with the smallest thing that works and recorded in its ADR. "Blocked by" lists choices left to the owner in an ADR's Open section that the stage cannot finish without, with what each option would change in the stage. This plan makes none of them.
- **One binary.** The control plane, the node agent, the fake node and the command-line tool are modes of one Go binary.

## The store's probation

- **The measurement runs beside the build, not in it.** ADR 0009's deciding runs are B1, B2, B4 and B7 on three machines, each with its own NVMe drive, for 30 minutes at 2,000 decisions a second, with checkpoints out of the apply loop: a B1 p99 of at most 50 ms passes, over 200 ms fails. Whether those drives have power-loss protection, which syncs in tens of microseconds, or are consumer drives without it, which sync in 0.4 to 3 ms, is open and matters as much as their number; one member on one machine with a consumer drive, at homelab rates, is the cheapest run that bears on the first build ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open)). It needs the machines, not the new code. It runs as soon as they exist, with the store spike's harness, which has both fixes behind flags and reports p99 by part ([research/spike-store.md](research/spike-store.md)). It is repeated on the real store when a second member is built.
- **Meanwhile the first build runs one member on SQLite**, with ADR 0009's fixes from the start ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)).
- **Three things in the code keep the fallback reachable.** The fallback is in-memory replicated state fed by the same log, with SQLite as a projection for history and queries. First, log entries carry row-level results and no SQL, so another state machine can apply the same log. Second, admission, plan and controllers read current state through the narrow store interface, never through SQL, and the SQLite package is internal to the store, so nothing else can import it. This costs the first build what ADR 0009 gives as the reason to reject the in-memory store now: admission's joins and reference checks are written by hand. Whether to pay that now, to keep the fallback reachable, is the owner's choice. Third, history and tenant queries go through a snapshot reader, which is the part SQLite keeps in the fallback.

## Stages

### 1. The log, the store and changesets

- **Builds:**
  - A single-member `etcd-io/raft` log. One apply loop is the only writer to SQLite, with the applied index in the same transaction. The Raft loop sends before it syncs and applies before its next save, as etcd does; checkpoint work stays out of the apply loop's commit as far as the write-ahead log's bound allows, and where checkpoints run is open; a log snapshot carries the voter configuration ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)).
  - The narrow store interface: commit returning a revision, a snapshot reader with a cost budget, subscribe from a revision, history and as-of reads. No SQLite type crosses it.
  - A table per kind revision, named by an id, with generated SQL and no SQLite views. The number of schema objects is checked against a budget at admission ([research/spike-store.md](research/spike-store.md)).
  - Kinds as objects. The kind that describes kinds is checked by compiled code. The seed holds the workload kind and the decision kinds. The release lists the kinds and fields its own code reads, and the leader refuses a changeset that changes any of them ([ADR 0001](adr/0001-kinds-are-objects.md)).
  - Objects with an identity, a tenant in the tenant tree, a kind and a revision. The type system, enough for the workload kind. References, resolved or unresolved, with the dependency obligation.
  - Changesets. A plan returns its differences and rejections as data. Apply carries a request ID, ordered per actor, and replies only after commit. Every check runs before proposing, one proposal at a time in commit order, the writer of each object included, so a committed entry always applies. An approval binds to the canonical diff. A changeset's outcome is opened in its own log entry ([ADR 0027](adr/0027-admission-and-idempotent-requests.md); [research/spike-admission-model.md](research/spike-admission-model.md)).
  - The actor and tenant on every request, behind the authorization hook with one admin role. A fair write queue per tenant. The HTTP API and the command-line tool, taking changesets as JSON.
- **Leaves out:** history and kind changes that carry a migration (stage 3); decisions from controllers (stage 2); CEL constraints, until a kind needs one; approvals required by policy, which come with policy; pipelined admission, which waits for a second member.
- **Done when:** this script runs.
  1. Start one member on an empty directory and see the seed written. Restart it from a log snapshot: it keeps its voter.
  2. Run steps 1 to 3 of the first demonstration: two workloads with a typed reference, the plan, an atomic apply. Deleting the referenced workload is refused, naming the referrer.
  3. Kill the process at each crash point: before proposing, between commit and apply, during apply, before the reply. After each restart both objects exist once, the changeset has its outcome, and a retry with the same request ID gets the stored reply.
  4. Disconnect clients 1 to 12 ms into their applies: every changeset that applied has an outcome.
  5. Apply a changeset that names one object twice: it is refused before anything is proposed, and the next changeset applies.
  6. Reuse a request ID with different content: refused. Have a second actor write the first actor's workload: refused, naming the writer.
  7. Approve a plan, change an object it refers to, then apply the approved plan: refused, because its canonical diff changed.
  8. Change `image` in the workload kind, a field the release reads; change a decision kind; change the kind that describes kinds. Each is refused, naming what it touched.
  9. Add tenant kinds until the schema budget is reached: the next is refused at admission.
- **Tests ADRs:** 0001, 0004, 0008, 0009, 0011, 0012, 0022, 0027.
- **Decides:** The log entry format, which carries the owner's answers to the six choices below that shape it: the bootstrap, the recovery generation, field identity, element changes for lists and maps, tenant-leading keys, and what a writer is when an agent acts for a person. The identity format. The form of the canonical diff. How an unresolved reference is stored.
- **Blocked by:**
  - The bootstrap ([ADR 0001, Open](adr/0001-kinds-are-objects.md#open)). A genesis entry of three objects, with the rest of the seed admitted as a changeset, adds a second write path to step 1 and a crash point between the two. The whole seed in the bootstrap keeps one path, and a bug in the seed is then a corrupt store, not a rejected plan.
  - Whether revisions carry a recovery generation ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open)). With one: every revision, cursor, placement, session and credential is two-part from the first entry, and step 3's restarts carry it. Without: each counter gets its own rule for a restore, and adding the generation later changes every revision already stored.
  - Whether a field has an identity separate from its name ([ADR 0002, Open](adr/0002-one-revision-per-kind.md#open)). With one: the kind that describes kinds and every kind revision in step 1's seed carry field identities. Without: fields are known by name, and adding identities later changes every stored kind revision.
  - Whether list and map fields replicate as element changes ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open)). As element changes: a more complex entry format from the first entry. As whole values: a simpler format, and entries that grow with the size of each list.
  - Clustering by tenant ([ADR 0012, Open](adr/0012-sql-over-a-logical-schema.md#open)). Clustered: tenant-leading keys on the tables tenants query, costing about a third of the write rate in one run on a decision table, unmeasured on declared tables. Not clustered: the timing channel between tenants stays open. Either way the keys are set when step 1 creates the first tables.
  - What a writer is when an agent acts for a person, and for a team ([ADR 0004, Open](adr/0004-one-writer-per-object.md#open)), for step 6. The person, the agent, or a group: the writer column on every row, and the rule step 6 checks, follow from it.
  - The SQLite driver ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open)). Pure Go keeps one static binary, cross-compiled for the Linux VM. The C library adds a C toolchain to every build. SQLite in WASM turns running out of memory into a Go panic. Only the store package depends on the choice.

### 2. Sessions and evidence, on the fake node

- **Builds:**
  - The node protocol, defined once in a typed schema that the control plane, the node agent and the fake node are all built from. Every report carries the session, a sequence number and the placement generation ([ADR 0028](adr/0028-evidence-outcomes-and-watches.md)).
  - Sessions. The control plane orders each node's sessions durably, so after a restart a replaced session cannot open first and have its reports count.
  - A scheduler that places instances on one node, and one built-in derivation from a workload to its instances. Instances, outcomes and the start and end of each diagnosis are decisions, admitted like changesets.
  - Evidence. Only reports from the node an instance is placed on, in its current session, at its current placement generation, count, and only fresh ones decide. A restart is a new placement generation after a recorded backoff. An instance counts its failures in a row, and a brief ready does not reset them. A workload's diagnoses open and end at a bounded rate ([research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
  - Outcomes: converged, failed, superseded (naming the changeset that replaced it) and progressing. The five diagnoses of step 4 as declared kinds. The view. Explain. Retirement, with a tombstone.
  - The fake node.
- **Leaves out:** the real runtime (stage 4); subscriptions (stage 3); more than one node and placement policy, which come with replication; rollouts beyond replace, and controllers as WASM modules, after the first build.
- **Done when:** this script runs.
  1. Run step 4 on the fake node: each of the five failures gives its diagnosis.
  2. Make a workload flap, ready for 4 s and not ready for 4 s, for ten minutes: its diagnoses open and end within the damping bound.
  3. Make a process crash 4 s after each time it becomes ready: its failures in a row keep counting, its backoff grows to the cap, and its diagnosis does not say it exits on start.
  4. Send a report from a node the instance is not placed on: refused. Stop the node's agent, let the instance exit, and bring the agent back: the outcome does not converge on the report from before.
  5. Kill the control plane while an agent on a replaced session still runs. After the restart that session cannot open first, and none of its reports count.
  6. Start a second agent under the first one's node name: what follows is the owner's choice below.
  7. Run step 7 on the fake node: approve a change, lose the reply, kill the control plane, replace the workload under the same name, reconnect the old node with a late healthy report, and ask what happened to the original change. The late report counts for nothing, and explain names the original object, the applied revision, the controller's decision, what actually ran and any missing evidence.
  8. Rename a field in the protocol schema: the control plane and the fake node change together, or the build fails.
- **Tests ADRs:** 0003, 0008, 0014, 0017, 0028.
- **Decides:** The damping bound, and the rule that resets failures in a row. Where the order of sessions is kept: in the log or in local durable state. The protocol's transport; research recommends one connection per node, dialled by the agent ([research/node-edge-open-questions.md](research/node-edge-open-questions.md), section 1). Which facts a placement copies in. How long a tombstone lives. What explain returns as data.
- **Blocked by:**
  - What makes an outcome fail ([ADR 0028, Open](adr/0028-evidence-outcomes-and-watches.md#open)). The first diagnosis: steps 1 to 3 show failed at once, and a workload that recovers stays failed. A progress deadline: each step waits out a deadline set short for the script, and a flap that recovers converges.
  - A second agent with one node name ([ADR 0014, Open](adr/0014-node-modes-trust-tiers-and-lifecycles.md#open)), for step 6. Refused: the second agent waits for the first session to expire. Takes over: the old agent stops its instances when it learns, and the script measures the overlap. A node is its admitted key: the stage builds admitting a node by key, which otherwise waits for adoption.
  - Reusing a retiring object's name ([ADR 0008, Open](adr/0008-identity-references-and-deletion.md#open)), for step 7. Kept until retirement completes: the replacement waits until the old node returns or its retirement is ended. Reused at once: the replacement starts at once, and every lookup by name skips the retiring object.
  - Start order of callers and callees (ADR 0008, Open), for the dependency in step 1. Start at once: the caller runs, and its diagnosis names the callee. Wait: the caller does not start, and the wait is reported.

### 3. Kind changes, history and tenant queries

- **Builds:**
  - History in the shape it was written, each row with its kind revision. As-of reads resolve to a log index. A query over a span uses the union of the kind revisions' columns, and marks a column a row lacks as absent ([ADR 0002](adr/0002-one-revision-per-kind.md)).
  - Kind changes. A compatible change rewrites nothing. A migration is declarative steps, checked for totality with its fallbacks type-checked, and run by the leader before proposing, with the rewritten rows in the log. A large one is written in chunks of about 1,000 rows that readers cannot see and made current by one switch, with admission holding writes to that kind for the switch. A renamed field keeps its change effect. The plan lists every object rewritten, by tenant, and the server code that reads a changed field ([research/spike-store.md](research/spike-store.md), B3).
  - Tenant queries. A restricted subset of SELECT, compiled by the server into SQL it writes. One visibility rule: a revision is visible only if it belongs to a tenant the actor can read at the query's time, with no stored owner. Index walks bounded to readable tenants. One message for every refusal. Query workers outside the control-plane process, under a cgroup and killed at their limits, reading where ADR 0009's open choice puts them, admitted per tenant and charged to the tenant the actor authenticated as ([research/spike-query-security.md](research/spike-query-security.md)).
  - Subscriptions on one kind with filters: a durable feed for declared objects and decisions, a current-state view with reset for observations, and a watch in the command-line tool.
- **Leaves out:** offers between tenants, with ADR 0012's choice of how far back one reaches; retention, the cold history tier and redaction; joined subscriptions; more than about 1,000 tenant kinds, which ADR 0012 leaves to a measurement with a production-size reader pool. All come after the first build.
- **Done when:** this script runs.
  1. Run steps 5 and 6 of the first demonstration in both orders, on a kind the tenant declared, whose fields the release does not read, with two actors writing objects of the migrated kind.
  2. Propose a migration whose fallback has the wrong type: refused before anything is proposed, naming it.
  3. Rename a workload field the server does not read: nothing restarts. Rename one it reads: refused, naming the code that reads it.
  4. Migrate 150,000 objects in chunks while decisions keep applying and a watch runs on the kind: no query sees a staged row. Kill the process mid-build: after the restart the kind is in its old revision or its new one, never a mix.
  5. Query another tenant's kind, a kind that does not exist, and a construct outside the subset: each gets the same message. If the design gains an operation that changes an object's tenant, which none does yet, move an object into the actor's tenant: its revisions from before the move are not returned.
  6. Run a query past its time and memory limits: it is killed, and the apply loop's latency does not change meanwhile.
  7. Cut a watch between its snapshot and its stream, and resume another from an old cursor: each gets a reset, never a gap.
- **Tests ADRs:** 0001, 0002, 0004, 0012, 0022, 0028.
- **Decides:** How unions, lists and maps appear as tables. Whether subscribers see a migration's chunks as they apply or only at the switch. How stale a query may be, and how long a revoked grant keeps working, both stated in the query contract.
- **Blocked by:**
  - Where tenant queries read ([ADR 0009, Open](adr/0009-sqlite-under-raft-in-process.md#open)). A follower: the stage adds a non-voting member, even to a one-member installation, which brings a second member into a first build that design.md says has one. A snapshot reader on the same file: the stage builds a reader that moves to each new snapshot, untested, and a running query still holds back checkpoints. A second database per member: a second apply loop, and twice its disk writes.
  - A process per query or a pool ([ADR 0022, Open](adr/0022-control-plane-quota-and-authorization.md#open)). Per query: about 4 ms each, and a kill up to 92 ms late. A pool: idle query workers must be retired and their snapshots released.
  - How grants are resolved (ADR 0022, Open). From the live store: a read against the writer for every query. From the data the query reads: a revocation lags by that data's staleness.
  - Other tenants and a kind migration ([ADR 0004, Open](adr/0004-one-writer-per-object.md#open)), for step 1. Told: the plan groups the rewrites by tenant, and each other tenant gets a warning. Approval: the kind change waits for every affected tenant.
  - An outcome for a shape-only rewrite ([ADR 0002, Open](adr/0002-one-revision-per-kind.md#open)), for step 3: converged at commit, or only history and a warning.

### 4. The real runtime

- **Builds:**
  - A node agent on a self-managed Linux node that pulls OCI images and runs them with gVisor's `runsc`. Before each create it makes the instance's cgroup with swap off and its network namespace, puts the instance's address on the interface, and adds a `/dev/shm`. Instances' supervisors outlive the agent ([ADR 0013](adr/0013-isolation-classes.md); [research/spike-tracer-bullet.md](research/spike-tracer-bullet.md)).
  - An IPv6 /128 per instance from the cluster's prefix, and a node-local IPv4. The node's address in the prefix sits on its own interface, and the prefix is an instance's only route ([ADR 0023](adr/0023-networking.md); [research/spike-network.md](research/spike-network.md)).
  - Readiness: every declared port completes a TCP handshake at the instance's IPv6 address, probed at least 1 s after start, in a report less than 6 s old, within the workload's `ready_within_s`. An IPv4-only listener is not ready. Running out of memory is known from the cgroup's `oom_kill` count.
  - The L4 rules built from declared calls. The isolation class field, with one working value, Sandbox.
- **Leaves out:** snapshots, scale to zero, the wake hold and volumes, which come with serverless Postgres (leaving volumes out of the first build is a plan choice the owner may reverse; design.md and ADR 0019 follow it); the mesh, the gateway, the L7 proxy and IPv4 aliases, which come with more than one node; the MicroVM class.
- **Done when:** this script runs, in a Linux VM on a Mac.
  1. Run step 4: an image that does not exist, a process that exits on start, a declared port nothing listens on, running out of memory, and a dependency that is not ready each give their diagnosis, with the message fixed by the script.
  2. Kill a child process for memory while the main process runs on: the diagnosis says so, and explain does not say the instance restarted.
  3. Restart the agent: its instances keep running and are adopted. Stop it, let an instance exit, and start it again: the outcome does not converge on the old report.
  4. Call a declared peer and an undeclared one: the first connects and the second does not.
  5. Run an instance at the smallest memory size the plan accepts: it starts and stays up.
  6. Run step 7 with the real node in place of the fake one.
- **Tests ADRs:** 0013, 0014, 0017, 0023, 0028.
- **Decides:** Which gVisor limits need a diagnosis from the start. The smallest memory size the plan accepts. How the agent adopts its instances after its own restart.
- **Blocked by:**
  - Whether a declared memory size includes gVisor's own, about 16 MiB ([ADR 0013, Open](adr/0013-isolation-classes.md#open)), for steps 1 and 5. Included: the plan warns near the floor. Added by the node: the scheduler adds an overhead per instance, measured for each runsc build.
  - The L4 rules in eBPF or nftables ([ADR 0023, Open](adr/0023-networking.md#open)), for step 4. nftables: the prototype agent's own nftables table grows into the allow lists. eBPF: the stage writes the allow-list program, of which only the sending node's source check has been run.

### 5. Authoring

- **Builds:** The command-line tool evaluates a local TypeScript source into a changeset: types generated from the server's kinds, types stripped by esbuild, the result run by goja in a separate process under a budget, with source positions carried through ([research/config-language-bakeoff-typescript.md](research/config-language-bakeoff-typescript.md)).
- **Leaves out:** sources in Git, with delivery from Git; evaluation inside the control plane, with ADR 0022's choice on tenant code. Both after the first build.
- **Done when:** this script runs.
  1. Run the whole first demonstration from a TypeScript source.
  2. Make a process exit on start: the diagnosis prints the source line that declared the workload.
  3. Evaluate a source that loops forever and one that allocates without bound: each is stopped at the budget, with a diagnosis.
- **Tests ADRs:** 0015, 0016.
- **Decides:** The budget around one evaluation; research recommends a limit per stage of the evaluation, enforced by a cgroup on Linux ([research/tenant-code-and-secrets.md](research/tenant-code-and-secrets.md), section 2).

## What comes after

In this order, each ending in a demonstration as the stages do.

1. **Serverless Postgres on the Sandbox class**: compute that sleeps and wakes on a connection, on a Portable volume with one copy, with a copy-on-write branch per pull request. It needs first:
   - Memory image identity. Each memory image is stored with a volume snapshot taken in the same pause, and a restore onto any other volume state is refused; the epoch cannot serve, because writes do not move it; a fork gets its own identity, and a forked Postgres a new timeline before it archives WAL ([ADR 0019](adr/0019-portable-volumes-fencing-and-replication.md)). Leaving this out of the first build is safe because it takes no memory images and has no volumes.
   - Copy-on-write volumes on dm-thin, mounted on the node and passed into the sandbox. Volumes enter here.
   - The wake hold, scale to zero and the L4 wake path, blocked by ADR 0023's choice of hold and ADR 0013's choices on the Sandbox default and on sleeping instances across a runsc upgrade.
   - Real hardware still gates it. The fork and branch ran only in an arm64 VM on a laptop (a fork in 1.2 s and a disk-only branch in 7.3 s under load, and small writes at 10 to 40% of their earlier rate in the first second after a snapshot); gVisor's cost, about half of runc's read-only throughput and 60% of its read-write throughput, comes from one node whose CPU mitigations may colour it; and restore on another node is untested ([research/spike-sandbox-postgres.md](research/spike-sandbox-postgres.md)). These are rerun on an amd64 machine with its own NVMe before the demonstration counts.
2. **The MicroVM class**, blocked by ADR 0013's choices of hypervisor and of the default on cloud VMs. It reuses memory image identity. Under Firecracker it needs `Writeback` drives; under Cloud Hypervisor it reads a move's outcome from the hypervisor's events, never its exit code. Nothing was measured on bare metal, so KVM on bare metal is measured first ([research/spike-microvm.md](research/spike-microvm.md)).
3. **A second control-plane member**, on whichever state machine the probation chose. It brings the logical export and import, the conformance suite with its linearizability and gap-free history checker, membership changes under load, failover beyond a killed process, and B1 rerun on the real store ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)). Pipelined admission follows it.
4. **Replication of Portable volumes** on DRBD, with more than one node, the mesh and placement policy. It is blocked by ADR 0019's choices on handing a volume to a live move's destination, on a holder with a witness running degraded without the control plane, and on a holder writing with no peer. It is gated by runs on real machines and NICs, with three copies, power loss and a live move on a DRBD volume end to end ([research/spike-drbd-fencing.md](research/spike-drbd-fencing.md); [research/spike-fencing-model.md](research/spike-fencing-model.md)).

Also after the first build: upgrades between releases, with ADR 0020's choice, safe to leave out because the first build is one release that refuses changes to what it reads; quota charged at admission, with ADR 0027's choice and real budgets, since the first build has metering hooks only; and the full role model and delegation (ADR 0022).

## Where it runs

- Stages 1 to 3 and 5 run natively on macOS or Linux. Query workers' and evaluations' limits hold only under Linux cgroups, so the steps that kill a query or stop an evaluation run in the Linux VM.
- Stage 4 runs in a Linux VM on a Mac, set up from the prototype's `vm/setup.sh`.
- The probation run needs three machines, each with its own NVMe drive, of the kind ADR 0009 leaves open. Serverless Postgres's hardware runs need an amd64 machine with NVMe, and the MicroVM class needs KVM on bare metal.

## Proposed cuts, not applied

These would shrink the first build. None is applied; each is the owner's to make.

- **Query workers, and reads away from the writer's file** (stage 3). Saves: the worker processes and their cgroups, per-tenant query admission, and the choice of where tenant queries read, while the restricted grammar, the visibility rule and a result that names its read point stay. Risks: a query runs on past its deadline or memory inside the control plane, as one SQLite function call ran 6.7 s past a 200 ms deadline, and a long reader on the writer's file once grew the write-ahead log to 16.7 GB and stalled apply for 66 s ([ADR 0022](adr/0022-control-plane-quota-and-authorization.md)).
- **The chunked migration of 150,000 objects** (stage 3, step 4). Saves: the staged rows, the switch and their crash test; at homelab size, 3,000 objects, a migration as one entry took 182 ms, and a migration above a measured size could be refused. Risks: a large migration cannot run until chunks are built, and ADR 0020's limited forms, which the measurements favour, rest on chunked backfills ([ADR 0009](adr/0009-sqlite-under-raft-in-process.md)).
- **Subscriptions** (stage 3). Saves: the durable feed, the current-state view with reset, the watch and step 7 of stage 3's script; no step of the first demonstration uses one. Risks: the subscription contract, with its cursors and resets, is designed after the history format is fixed, and the choice about when subscribers see a chunked migration waits with it ([ADR 0002](adr/0002-one-revision-per-kind.md)).
- **The fair write queue** (stage 1). Saves: a per-tenant queue in front of the writer that does nothing with one tenant and one role. Risks: fairness arrives after tenants share a store, the retrofit ADR 0022 rejects because adding budgets later breaks whoever was using more than their share ([ADR 0022](adr/0022-control-plane-quota-and-authorization.md)).
- **The schema budget** (stage 1, step 9). Saves: counting schema objects at admission, and its script step. Risks: tenant kinds grow without a limit while each schema change makes every connection reparse the whole schema, 72 ms for one reader at 1,000 kinds and 0.78 s at 5,000 ([ADR 0012](adr/0012-sql-over-a-logical-schema.md)).
