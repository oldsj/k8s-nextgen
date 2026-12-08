# Neon: serverless Postgres as evidence for the design

Compiled on 2026-12-07. Sourcing: a plain link was opened on that date and the claim was checked against its text. A link marked "(search)" was not opened; the claim rests on what the search result showed for that page. Statements marked "Inference" are this file's reading, not something a source says. Anything else is under "Not verified".

This note backs the goal that Postgres runs well on the cluster, including serverless Postgres with branches, and records why Neon is evidence for the design's core features: scale to zero, fork and live moves.

## 1. What Neon is

- **A serverless Postgres service, open source.** The repository is Apache-2.0 ([neondatabase/neon](https://github.com/neondatabase/neon)).
- **Owned by Databricks.** Databricks announced on 14 May 2025 its "intent to acquire Neon", subject to closing conditions ([Databricks press release](https://www.databricks.com/company/newsroom/press-releases/databricks-agrees-acquire-neon-help-developers-deliver-ai-systems)). Reported price about $1B ([SiliconANGLE](https://siliconangle.com/2025/05/14/databricks-buys-serverless-database-startup-neon-reported-1b/) (search)). Some Neon docs pages now carry Databricks "Lakebase" branding (search).
- **Fast start and branching.** "Neon can spin up a fully isolated Postgres instance in 500 milliseconds or less", and it "supports instant branching and forking of not only database schema but also data" (Databricks press release).

## 2. How it works

From the [architecture overview](https://neon.com/docs/introduction/architecture-overview):

- **Compute and storage are split** "into an ephemeral compute layer and a durable storage layer connected by WAL."
- **Safekeepers** handle "durable replication of WAL"; a transaction commits once "a quorum of safekeepers has acknowledged the WAL record" (Paxos).
- **Pageservers** "materialize page versions by combining previously materialized base pages and committed WAL records", replaying WAL up to a requested LSN on a cache miss.
- **Branching:** "the new branch points to an existing point in history and begins diverging from there using copy-on-write semantics"; "Only new or modified data consumes additional storage."
- **Scale to zero:** compute endpoints can "scale to zero entirely", because "When compute starts, it simply attaches to existing database history rather than reconstructing local state."

## 3. What Neon had to build on Kubernetes

Neon runs on Kubernetes, but built a VM layer to get live resizing and moves ([neondatabase/autoscaling](https://github.com/neondatabase/autoscaling), [ARCHITECTURE.md](https://github.com/neondatabase/autoscaling/blob/main/ARCHITECTURE.md)):

- **NeonVM** is "A Kubernetes custom resource definition (CRD) and controller (`neonvm-controller`) for managing resizeable VMs", with "QEMU ... as our hypervisor."
- **Why VMs:** the goal is to "dynamically change the amount of CPUs and memory of running postgres instances, without breaking TCP connections", and to "Use VM live migration to move running postgres instances between physical nodes" when "the original node doesn't have the room."
- **Resizing** goes "autoscaler-agent → API server → NeonVM controller → VM's QEMU", live-scaling CPU and memory slots; a vm-monitor inside the VM requests "immediate upscaling due to sharp changes in demand."
- **Live migration** takes "typically around 100ms", and "the VM retains its IP address, ensuring that connections are preserved" ([autoscaling architecture](https://neon.com/docs/introduction/autoscaling-architecture)). The README describes VM networking as an extra address "on a bridge network spanning the cluster with a flat topology."
- **Not a product for others:** "We do not officially support use of autoscaling externally" (autoscaling README). The main README describes running Neon "on a workstation for small experiments", not production self-hosting.

## 4. What this means for the design

**Inference.** Neon needed VMs, live migration, in-place resizing and addresses that survive moves, and had to add all four to Kubernetes as custom resources and controllers. Those are built-in primitives here: microVMs (ADR 0013, 0024), live moves with per-instance addresses that follow the instance (ADR 0025), scale to zero with a held first connection, and fork on Portable volumes (ADR 0006, 0029). On this platform, serverless Postgres is composed from core features rather than built as a separate platform.

| Neon feature | Neon's mechanism | This design |
|---|---|---|
| Scale to zero | Stateless compute attaching to remote storage | Snapshot the microVM; the node holds the first connection and wakes it |
| Branching | Copy-on-write pointer into WAL history | Fork a Portable volume (dm-thin copy-on-write) plus the VM snapshot |
| Live resize and moves | NeonVM + QEMU live migration in Kubernetes | MicroVM live moves, built in; address follows the instance |

**Inference: where the design is coarser.** Neon branches at the database's storage layer, so a branch is a pointer into history and storage is not bound to one node. Here a branch is a block-level copy-on-write fork of a whole volume, taken from a snapshot, and bounded by the node's disk. That works for any database, not only Postgres, and is enough for a database per pull request. Matching Neon's storage model at scale would mean running Neon's storage layer (safekeepers and pageservers) as workloads on the platform.

## Not verified

- Whether the Databricks acquisition closed, and when.
- Neon's scale-to-zero wake time; only the 500 ms start figure from the press release was checked.
- Whether a branch can start at an arbitrary LSN; the architecture page says only "an existing point in history".
- Whether the live-migration figure (~100 ms) and the README's flat bridge network describe the same deployment.
