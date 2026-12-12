# The original prompt, answered again by Claude Fable 5.2 at max effort

On 11 December 2026 the prompt in [origin.md](origin.md) was given again, word for word, to Claude Fable 5.2 at max effort. It ran in an empty folder with no tools, so it could not see this repository or the first answer. The answer is kept here word for word; only its headings sit one level lower, to fit this page.

This is a second reading of the same question, kept beside the first. It decides nothing: `design.md` and the ADRs are the decisions. [origin.md](origin.md) is still the north star. [origin-gpt-astra.md](origin-gpt-astra.md) is a third reading, by another model.

This file is not edited to match the design.

## The prompt

> think big. what could a completely greenfield, modern reimplementation of a kubenetes-like cluster orchestrator/ service runner thing / compute generalizer  look like. and what are cool features that would be possible or more easy to implement if we could compared to k8s

## The answer

Kubernetes is closer to a distributed init system than a distributed operating system. It starts things, restarts them, wires them together loosely, and places each pod exactly once. Networking, rollouts, tenancy, scale-to-zero and multi-cluster all live in bolt-ons because the core can't express them.

A greenfield design could be the real OS, with `fork()`, swap, process migration, capabilities and a queryable `/proc` that remembers history. I'd keep k8s's best ideas (declared intent, level-triggered reconciliation, an extensible typed API, OCI images) and reverse six of its root decisions. The cool features mostly fall out of those reversals, so they're listed under the bet that enables each.

### Six bets

#### 1. The control plane is a database, and controllers are deterministic functions over it

K8s keeps opaque objects in etcd and puts all logic in asynchronous controllers that each hold a private cache of the world. Here the store is transactional, relational, keeps every past version, and can be forked cheaply. Controllers are pure functions from observed state to desired child state, run incrementally inside the control plane as sandboxed WASM. Anything that touches the real world goes through durable workflows with undo steps, journaled in the same store.

- **`plan` for the whole cluster.** Fork the state, run every controller and the scheduler against the fork, and read the diff: what restarts, where it lands, what gets preempted, what it costs. A k8s dry-run validates one object and has no idea what downstream controllers will do with it. The same mechanism rehearses failures: "lose rack 2" is a query against a fork.
- **`why`, time travel and undo.** Every write records its cause, so "why is this pending" returns a causal chain, where k8s offers events that expire after an hour by default. Reverting an intent reverts everything derived from it, and deletes stay recoverable for a retention window.
- **Transactions and SQL.** An app revision commits atomically. "Which internet-reachable workloads run an image with this CVE, and who owns them" is one join. Cross-object invariants such as "no two replicas on one power circuit" are enforced at commit.
- **Replay-tested extensions.** Determinism lets you run a new controller version against last month's real history before it touches production, and fault-inject the control plane itself in simulation.

*Replaces:* etcd, informers, admission webhooks, most operator boilerplate, OPA/Kyverno, the diffing half of Argo CD/Flux.

#### 2. One workload primitive with dials, and snapshot as a universal verb

K8s can only move a pod by killing it, like an OS that can't context-switch, swap or migrate a process between cores. Here a *unit* is an image, an isolation level (WASM, process, gVisor, microVM, confidential VM, full VM) and a lifecycle (service, job, function, actor, pet VM). All of them share one API, network, volume model, identity and quota system. MicroVMs are the default, which makes checkpoint, restore, fork and live migration clean operations on any unit.

- **Live migration.** Draining a node or upgrading its OS restarts nothing, and PodDisruptionBudget choreography mostly disappears.
- **Freeze as swap.** Idle units freeze to disk and resume on the first packet in well under a second, so everything scales to zero: sixty services, five awake. Preemption freezes too, so low-priority batch work can fill all idle capacity safely.
- **Fork a running unit** with copy-on-write memory and disk. Debug a quarantined clone of the broken prod instance, or serve each task from a warm snapshot for Lambda-style compute on your own hardware.
- **`spawn` as a syscall.** A unit can create children inside its own budget with narrowed permissions. CI runs, build farms, pipelines and agent swarms become supervision trees on the same scheduler. That extends down to millions of small stateful actors, which upstream k8s (specified to 150,000 pods per cluster) can't represent.

*Replaces:* KubeVirt, Knative/KEDA, Kata/RuntimeClass, the Deployment/StatefulSet/Job/CronJob zoo, Argo Workflows/Tekton.

#### 3. Typed app graphs instead of bags of YAML

K8s has no notion of an application; a release is a bag of loosely related objects produced by text templating. Here components declare typed imports and exports ("provides HTTP `orders.v1`", "needs Postgres ≥ 16"). Config is a typed language evaluated hermetically on the server, so a package is a function with a signature. Environments are instantiations of one graph with different bindings, and tenants nest (org, team, project, environment) and inherit quota and policy.

- **Dependency-aware rollouts.** Schema migration first, then consumers, gated on SLOs and rolled back as one revision with its config and secrets. Nothing has to crash-loop until its dependency appears.
- **Contract checks at deploy time.** "v42 drops a field that billing still imports" fails the plan.
- **Credentials minted per binding**, short-lived and rotated by the platform, so apps never hold long-lived secrets.
- **Fork an environment.** Swap the data bindings for copy-on-write clones, and a per-PR preview with real data exists in seconds and sleeps when idle.

*Replaces:* Helm, Kustomize, Argo CD/Flux, Argo Rollouts, external-secrets glue, init-container wait loops.

#### 4. Identity is the network

K8s networking is built on IP addresses, with identity, policy, encryption and routing layered on by separate projects. Here every unit has a cryptographic identity rooted in node attestation. The network is an encrypted overlay keyed by identity and enforced by the node at the unit boundary, with no sidecars. There is no ambient connectivity: the import/export graph compiles into what may talk to what.

- **Policy writes itself.** Default-deny is the absence of an edge, and that includes egress.
- **mTLS, discovery, load balancing and per-edge rate, error and latency metrics** with zero config, plus a service map that is always correct because it is the enforcement table.
- **One mechanism** for ingress, mesh, cross-site traffic and human access. A laptop is another identity and can stand in for a unit in the live graph during development.
- **Traffic primitives**: canary by percentage, shadowing, routing tagged requests to a fork, holding a connection while a frozen unit wakes.

*Replaces:* the CNI decision, kube-proxy, NetworkPolicy, service mesh, ingress controllers, cert-manager, external-dns, Telepresence.

#### 5. No cluster boundary: a fleet of sites

In k8s the cluster is the universe, and anything spanning two of them is your problem. Here there is a small global intent plane, sites (a rack, a homelab, a cloud region, an edge box) that keep running on last-known intent when partitioned, and gossip for soft state. Nodes are appliances, the Talos idea taken to its conclusion: OS and orchestrator are one image and one binary with runtime, dataplane, storage and telemetry built in. They enroll by TPM attestation over any network, and the same binary runs single-node on a laptop.

- Homelab plus cloud burst is one system, and site failover is a scheduling decision.
- Edge sites keep working offline.
- Control-plane upgrades roll out site by site and canary themselves.

*Replaces:* kubeadm, Cluster API, KubeFed/Karmada, the kubelet + containerd + CSI + device-plugin stack.

#### 6. The scheduler is a continuous optimizer with learned resources and real prices

K8s places each pod once, greedily, against requests a human guessed, and cost surveys keep putting average CPU utilization under 20%. Cheap migration and queryable state let the scheduler re-solve placement continuously. You declare SLOs and priority, resource envelopes are learned from usage, teams have budgets, capacity has a price, and power is a schedulable resource.

- No hand-tuned requests and limits. Node pressure is resolved by migrating or freezing a low-priority unit before the OOM killer gets involved.
- Continuous defragmentation, with idle nodes powered off and woken over IPMI or wake-on-LAN.
- Batch work follows cheap power and spare capacity across sites, and GPUs, gang scheduling and data locality are in the core model.

*Replaces:* VPA/HPA tuning, descheduler, Karpenter, Kueue/Volcano, Kubecost.

### What it feels like

A sketch of the CLI (names invented):

```
$ ctl plan deploy shop@v42 --env prod
  ~ schema     migration 0042 runs first (orders needs pg.shop ≥ 42)
  ~ orders     3 units, canary 5%, gate: p99 < 200ms for 10m
  ! contract   orders.v1 drops `legacy_id`, still imported by billing@v17
  ↻ placement  2 units live-migrate off node-b, 0 restarts
  $ cost       +$0.00/h, node-d stays powered off

$ ctl why embed-7f3
  pending: needs gpu.vram ≥ 24G, only node-c qualifies
  node-c cordoned by tx 8841 "firmware upgrade" (alice, 14:02)
  workflow 8841 paused at approval gate

$ ctl fork env prod --as pr-212 --data cow --idle freeze
$ ctl undo tx 8841
```

Those verbs matter more now that the operator is increasingly an AI agent. A whole-cluster plan, a token narrowed to "deploy this revision to this environment for the next ten minutes", a causal audit log and undo are the guardrails that make that safe. A unit that forks in milliseconds is also the sandbox agents want to run in.

### The catch

- **The ecosystem is k8s's real moat.** OCI images are mandatory on day one, and the long tail probably needs a translation layer for common k8s kinds, or real k8s clusters running as units.
- **Integration cuts both ways.** K8s is pluggable everywhere because it had to be vendor-neutral. This design wins by co-designing network, storage and runtime, so you own all three, with narrow driver interfaces only at the hardware and cloud edge.
- **MicroVM-by-default has costs**: memory overhead, patchy nested virtualization in clouds, and GPUs or passthrough devices that resist snapshot and migration. Units on local NVMe need replication before they can move.
- **Pure-function controllers are constraining** for logic that is inherently imperative or time-based, which is why the workflow engine exists. A continuous optimizer also needs hysteresis and migration budgets or it thrashes.

### Where I'd start

Bets 1 and 2 can't be retrofitted into k8s, and most of the other features get cheap once they exist; 3 and 4 are mostly a compiler on top of them. I'd ship a single binary aimed at homelabs and small fleets first, where integration matters more than ecosystem and where plan, fork, scale-to-zero and power-down pay off immediately. From there it can grow up-market, in the direction k8s can't grow down.

Prior art worth stealing from: Borg, Omega and Autopilot; Fly.io's flyd, Corrosion and macaroons; Oxide's saga-based control plane; Nomad; Talos; Firecracker and Cloud Hypervisor; Feldera/DBSP and VMware's DCM; Datomic; FoundationDB- and TigerBeetle-style simulation testing; Cloudflare Durable Objects; Juju relations; Tailscale.
