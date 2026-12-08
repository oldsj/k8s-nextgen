# Build plan for the first build

- **Status:** Draft.
- **Scope:** The first build described in [design.md](design.md) (Build path): the store, the typed model, plan and apply, history and explain, running real OCI images in the Sandbox class on one machine.
- **Goal:** Run the seven steps of the first demonstration. Every stage ends by running some of them.

## How the build works

- **Seven stages, each ending in a demonstration.** A stage is done when its demonstration runs from a script. That script is the stage's test, and it is the only test the stage needs ([AGENTS.md](../AGENTS.md), Tests).
- **A fake node comes before a real one.** Stages 1 to 4 run against a fake node: a node agent that speaks the real protocol and plays scripted behavior, such as "start fails with exit code 1" or "report late". The store is the center, and the fake node lets every failure in the demonstration be produced on demand, on a Mac, with no Linux. The real runtime arrives in stage 5 and the fake node stays as the harness for the store's scenarios.
- **Building tests the ADRs.** Each stage names the ADRs it tests. When the code disagrees with an ADR, the ADR is rewritten in the same commit as the code that showed it.
- **Each stage forces a few decisions.** They are listed under "Decides". Each is made with the smallest thing that works, and recorded in the ADR it belongs to.
- **One binary.** The control plane, the node agent, the fake node and the command-line tool are modes of one Go binary, as the design has it.

## Stages

### 1. Log and store

- **Builds:** A single-member `etcd-io/raft` log. Log entries that carry row-level results. An apply loop that writes them to SQLite with the applied index in the same transaction. Objects with a store-assigned identity, a tenant, a kind and a revision. The tenant tree. Kinds as objects, with a small bootstrap schema that validates the first kind. The narrow store interface.
- **Leaves out:** Plans, references, history queries, any API.
- **Done when:** A Go program commits a changeset of two objects, the process is killed between the log commit and the SQLite apply, and after a restart both objects are there exactly once.
- **Tests ADRs:** 0001, 0009.
- **Decides:** The log entry format. The identity format. The physical layout: a table per kind, or generic object tables with a generated view per kind. What the bootstrap schema contains (open question: kind bootstrap).

### 2. Plan and apply

- **Builds:** The type system, enough for the built-in workload kind: scalars with units, enums, records, lists, maps, tagged unions, optional fields with defaults, references. References in both states, with the dependency obligation. Plan, returning the diff and rejections as structured data. Apply with a request ID. Admission one proposal at a time. The actor and tenant on every request, behind the authorization hook with one admin role, and a round-robin write queue per tenant. The HTTP API and the command-line tool, taking changesets as JSON.
- **Leaves out:** CEL constraints, until a kind needs one. Approvals by a second person. Warnings, which need a node.
- **Done when:** Demonstration steps 1 to 3 run: two workloads with a typed reference, a plan, an atomic apply. A second apply with the same request ID returns the first result. Deleting the referenced workload is rejected, naming the referrer.
- **Tests ADRs:** 0004, 0008, 0011, 0027.
- **Decides:** The canonical form of a diff. How an unresolved reference is stored.

### 3. History and kind changes

- **Builds:** History of declared objects in the shape they were written, with kind revisions as history. A kind change that carries a migration, with the plan listing every object it rewrites. The query layer: read-only SQL over a view per kind, restricted to a subset of SELECT, at the current time or as of a past one, filtered to the actor's tenants.
- **Leaves out:** The cold history tier in a bucket. Redaction. Joins with telemetry.
- **Done when:** Demonstration steps 5 and 6 run in both orders: query the state as it was, change a kind incompatibly with a migration, and query across the change with the schema of the time.
- **Tests ADRs:** 0002, 0012.
- **Decides:** How unions, lists and maps appear as tables (open question: SQL surface). A size limit for a migration in one transaction, measured.

### 4. Decisions, evidence and the fake node

- **Builds:** The decision and observation write paths. A scheduler that places instances on one node, and one built-in derivation from a workload to its instances. The node agent protocol, with a session and a sequence number on every report. The fake node. The view. Outcomes per target, including superseded. Diagnoses as declared kinds, with the dependency-not-ready diagnosis first. Explain. Retirement on delete, with a tombstone. Watch on one kind with filters, with a cursor and a reset.
- **Leaves out:** Joined subscriptions. WASM controller modules; controllers are Go inside the binary. Autoscaling and rollout strategies beyond replace.
- **Done when:** Demonstration step 7 runs against the fake node: approve a change, lose the reply, kill the controller, replace the workload under the same name, reconnect the old node with a late report, and ask what happened to the original change.
- **Tests ADRs:** 0003, 0008, 0017, 0028.
- **Decides:** Which facts a placement copies in. How long a tombstone lives. What explain returns as data.

### 5. The real runtime

- **Builds:** A node agent on Linux that pulls OCI images and runs them with gVisor's `runsc`, on a self-managed node. Per-instance addresses on the one node. Local volumes. The readiness check. The other four diagnoses, from real failures: an image that does not exist, a process that exits on start, a declared port the process never listens on, and running out of memory.
- **Leaves out:** The mesh, the gateway, snapshots, moves, scale to zero, the L7 proxy.
- **Done when:** Demonstration step 4 runs on a Linux VM on a Mac: each of the five failures gives its diagnosis, with its message fixed by a test. Step 7 runs again with the real node in place of the fake one.
- **Tests ADRs:** 0013, 0017.
- **Decides:** How the agent and the control plane talk (open question: internal protocol). Which gVisor limits need a diagnosis from the start.

### 6. Authoring

- **Builds:** The command-line tool evaluates a local TypeScript source into a changeset: types generated from the server's kinds, types stripped by esbuild, the result run by goja in a separate process under a budget. Source positions carried through, so a diagnosis points at the line that declared the object. This reuses the bake-off code in `experiments/config-bakeoff-typescript`.
- **Leaves out:** Sources in Git, evaluation inside the control plane.
- **Done when:** The whole demonstration runs from a TypeScript source, and the process-exits-on-start diagnosis prints the source line, as in the design's example.
- **Tests ADRs:** 0015, 0016.
- **Decides:** The budget around the whole evaluation (open question: evaluation budgets).

### 7. Measure

- **Builds:** A load generator for the store. Benchmarks B1, B3, B4 and B6 from [research/control-plane-store-ha.md](research/control-plane-store-ha.md), on one member, at a homelab envelope and at the research note's envelope.
- **Done when:** The results are written into the research note, and ADR 0009 says whether SQLite stays, with the numbers.
- **Tests ADRs:** 0009.
- **Decides:** Whether SQLite passes its probation. Whether large migrations are chunked.

## What comes after

In the order the design gives: the spike of Postgres in gVisor on a thin volume, the MicroVM class, then serverless Postgres with branches. A second control-plane member, with the linearizability checker, comes when the store has passed stage 7.

## Where it runs

Stages 1 to 4, 6 and 7 run natively on macOS or Linux. Stage 5 needs Linux, and runs in a Linux VM on the Mac.
