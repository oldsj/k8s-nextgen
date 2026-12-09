# The original prompt

This project began with one prompt and one answer. Both are kept here word for word, typing slips included. The answer was written by Claude Fable 5.2 at high effort.

This is the north star, not dogma. It says where the project is headed and what it is for. It decides nothing: `design.md` and the ADRs are the decisions, and they have moved from this answer in places, each for a reason they give. When a choice is hard, read this again and ask which option leads toward it. A decision that leads away from it should say so, and why.

This file is not edited to match the design.

## The prompt

> think big. what could a completely greenfield, modern reimplementation of a kubenetes-like cluster orchestrator/ service runner thing / compute generalizer  look like. and what are cool features that would be possible or more easy to implement if we could compared to k8s

## The answer

**Kubernetes is a key-value store of YAML with dozens of independent polling loops around it.** A greenfield design would change three foundations: the state store, the workload unit, and the network model. Most of the cool features follow from those.

**The foundations**

- **Transactional, queryable, versioned state store instead of etcd.** Multi-object transactions, typed references between objects (foreign keys, not label strings), and full history. Think FoundationDB or Postgres semantics rather than a flat KV with watches.
- **Snapshot-able microVMs as the default workload unit.** Firecracker-style VMs give hard isolation, with WASM components as the lightweight tier under the same API. The key property is that any workload can be checkpointed, restored, moved and forked.
- **Identity and declared dependencies instead of IPs and label selectors.** "A calls B" is one object that drives service discovery, mTLS, network policy and the dependency graph. There is no flat pod network and no bolted-on mesh.
- **Controllers as sandboxed modules inside the control plane.** WASM plugins declare what they read and write and run on a durable workflow engine (Temporal-style). That replaces operators as pods with broad RBAC and hand-rolled reconcile loops.
- **One scheduler for services, batch and GPUs.** Borg had this; Kubernetes split it into add-ons. Gang scheduling, queues, fair share and device topology are built in.
- **Tenants as a first-class hierarchy.** Each tenant gets its own virtual control plane, quota and cost attribution, instead of namespaces plus convention.

**What that makes possible**

1. **Real plan and apply.** The server computes the exact diff and blast radius before committing, and applies a multi-resource change atomically, so a release is never half-applied.
2. **"Why" as a query.** Every change carries its cause, so "why is this pending" returns a causal chain instead of an event hunt.
3. **Time travel.** You can query the cluster as it was at 03:00 and diff it against now, or roll the whole tenant back.
4. **Referential integrity.** Deleting a secret that something mounts is rejected, or shown in the plan. "What depends on this" is a lookup.
5. **Non-disruptive node drains.** Workloads live-migrate, so node upgrades, spot reclaims and continuous bin-packing stop being disruptive events.
6. **Scale to zero with millisecond resume.** Workloads restore from a snapshot rather than cold booting.
7. **Fork production.** You can clone a running workload and its volume copy-on-write into a debug sandbox, or branch a whole environment for a PR preview.
8. **Global by default.** A service spans regions and clouds, and placement is a constraint (latency, cost, data residency) rather than a federation project.
9. **Preemption without lost work.** A lower-priority training job is checkpointed and resumed elsewhere instead of killed.
10. **Content-addressed everything.** Images, config and controller modules are hashes, and the cluster is its own registry. A release is one hash, which makes air-gapped transfer and attestation nearly trivial.
11. **Built-in progressive delivery.** Revisions are immutable first-class objects, with rollout and automatic rollback gated on SLOs.
12. **An API safe for agents to operate.** Typed diffs, blast-radius estimates and capability-scoped credentials come from the same plan and identity machinery.

**Reality check**

Kubernetes won on its extensible API and ecosystem, not on its internals. Any replacement needs a compatibility layer that accepts Deployments, Services and Helm charts, or it starts with zero software to run.

Most of these ideas already exist in isolation: Nomad and Borg for the unified scheduler, Fly Machines and Modal for snapshot microVMs, kcp for virtual control planes, Talos for the single-binary immutable node, and wasmCloud for WASM workloads. Nobody has combined them on one coherent state model.

If I had to pick one bet, it is the state store. Plan/apply, causality, time travel and referential integrity all come from it, and those are the things that hurt most in day-2 operations today.
