# Design review (Fable 5.2), at commit 17317b7

An outside review of the whole design at commit `17317b7`, kept as it was delivered and lightly formatted. Line numbers refer to that commit. Its findings are taken up in the ADRs on identity and deletion (0008), history (0002), admission (0027), evidence (0028) and Portable volumes (0019), and in the open questions in [design.md](../design.md). Every ADR is proposed rather than accepted. ADR numbers in the review itself refer to the reviewed commit.

Paths: `design` is `docs/design.md`, `ADR nnnn` is `docs/adr/nnnn-*.md`, `research/x` is `docs/research/x.md`, and `CONTEXT` is `CONTEXT.md`.

## 1. Verdict

The center (store, kinds, plan and apply, history, explain) is coherent and one person can build it. Everything around it is a long roadmap recorded as 31 accepted decisions.

- **Strongest part:** the write model. One writer per object, three write paths, plans bound to a revision and row-result replication agree with each other and with the research.
- **Weakest part:** storage fencing (ADR 0019 and 0029). It has a two-authority hole and no defined data path for the only isolation class that will exist at first.
- **Second weakness:** the first build leaves four store-shaping questions unanswered while including things that can wait.

## 2. Did the previous round's fixes work?

| Issue | Status | What remains |
|---|---|---|
| Cut-off stops stateful workloads (ADR 0019) | Resolved, with new problems | Two authorities with a witness (H1); one-copy volumes undefined; VM default ambiguous; epoch definition too narrow |
| Decisions had no write path (ADR 0020) | Resolved in shape | Retention wording conflict; relation to references, quota and the fair queue unstated |
| Self-upgrade (ADR 0021) | Partial | Timing of expansions, behavior gating, away nodes, self-managed agents |
| Virtual control planes (ADR 0022) | Partial, new problem | Nested nodes conflict with ADR 0024; fork semantics; rehearsal depends on it |
| Fairness and authorization (ADR 0023) | Partial | Roles and agent delegation still open; SQL filter is a hand-built security boundary |
| "No overlay, no proxy" (ADR 0025) | Resolved | Load balancing, wake hold and proxy cost unspecified or unmeasured |
| Identity and threat model (ADR 0026) | Resolved for nodes | No row for tenant code in the control plane; no credential revocation |
| Mesh transport (ADR 0027) | Resolved | One throughput claim is weak |
| First-build scope | Partial | See section 5 |
| Storage (ADR 0029) | Partial | H1, H5; the epoch-to-DRBD mapping is unproven but gated by spike 2 |
| SQLite HA (ADR 0028) | Resolved as a plan | Thresholds are set for 5,000 nodes |
| Crypto baseline (ADR 0018) | Consistent with ADR 0027 only | Conflicts with passkeys, TPM, OIDC |
| No unsandboxed workloads (ADR 0024) | Resolved | Knock-on effects not propagated |
| Sign-in, route reach, gateway classes (ADR 0030, 0031) | Partial | The two overlap; raw-port sign-in undefined |

Details:

- **ADR 0020.** "The latest decision is always kept" conflicts with "time-partitioned tables, dropped whole" unless a separate current-decisions table exists. Unstated: whether decisions hold references, count against quota, or pass through the fair queue.
- **ADR 0021.** Release N+1 expands the store layout before finalize, while ADR 0028 says "layout changes happen at a finalize entry". Only shapes are gated, not behavior: leadership moving between N and N+1 members flips scheduler, autoscaler and derivation logic. Finalize is refused while any agent is two versions behind, and powered-off machines and away laptops can block it indefinitely. The first build runs on a self-managed node whose agent upgrade path is undesigned.
- **ADR 0022.** "The parent places the nested cluster's nodes" means a node agent inside a Sandbox or MicroVM launching its own sandboxes, which needs nested KVM or gVisor inside a microVM; neither the requirement nor the cost is stated. Forking a tenant's history omits nodes, observations and secret values, so scheduler decisions are not comparable. Upgrade rehearsal rests on this far-off feature.
- **ADR 0023.** Roles and agent delegation are open in a design whose main users are agents. The tenant filter is a hand-built SQL security boundary.
- **ADR 0025.** In-cluster load balancing is unspecified. Holding the first connection in eBPF is unverified. A proxy per tenant per node has no memory figure. The research recommended opt-in L7, and the ADR chose default-on without new evidence. What the in-cluster L7 credential is remains unstated.
- **ADR 0026.** No row for tenant-supplied code inside the control plane. Credentials live 12 hours with no revocation.
- **ADR 0028.** Probation with named benchmarks and a named fallback is right, but the thresholds are for 5,000 nodes.
- **ADR 0018.** One baseline for "every part of the system", with conformance tests that fail on anything else, conflicts with passkeys (mostly ES256, P-256), TPM attestation keys (RSA or P-256) and OIDC tokens (mostly RS256). It needs an explicit exception list.
- **ADR 0024.** ADR 0029's data path assumes a VMM. design contradicts itself on Sandbox wake. The follow-on demo is microVM-shaped.
- **ADR 0030 and 0031.** A route's `where` and its choice of gateway express the same thing twice. A raw TCP or UDP route defaults to `members` with no way to sign in to Postgres or SSH. WebAuthn needs a DNS name and a browser-trusted certificate. Recovery is undesigned.

## 3. Consistency

All internal links resolved.

Contradictions:

- Sandbox wake: one place says waking is a cold start, another that it resumes from a snapshot in seconds.
- A VM on the default Portable volume matches both cut-off defaults, Stay and Replace after lease.
- Portable with one copy has no replica to hold the epoch and nothing to replace from, and its cut-off behavior is unstated.
- The epoch advances only on replacement in CONTEXT and design, but also on degrade to one copy and on a move in research/volume-storage.
- A cut-off node "may not start anything new" but may wake scaled-to-zero workloads.
- Finalize and layout timing, as above.
- The first-build diagnosis points at `services/api.ts:14`, but authoring is in neither the In nor the Out list. "A port already in use" barely exists when every instance has its own address.

Terms against CONTEXT: "service" and "compile" in the intent-object paragraph; "replicas" for instance count; "nested control plane" for nested cluster; "users" against Actor's avoid list; "member" meaning both a control-plane member and a route's `members`.

Stale: "route audiences" in the principles; ADR 0019's title says leases are enforced by fencing; ADR 0003 says two write paths; ADR 0025 hard-codes the node's WireGuard key as identity; research/volume-storage calls ADR 0019 proposed and cites old line numbers; research/crypto-baseline says the mesh key exchange is carried over the control plane's channel.

## 4. Design soundness

### High

- **H1. A Portable volume with a witness has two tiebreakers.** Put the primary and the witness on one side of a partition, and the replica and the control plane on the other. The primary and witness continue. The control plane waits out the lease, advances the epoch at the replica and starts a replacement. That is two writers. Recommendation: an epoch advance requires acceptance by a majority of {primary, replica, witness} when a witness exists, and the control plane only proposes. Add this partition to spike 2.
- **H2. History across kind revisions is undefined.** The store never holds an object in a shape the current revision does not describe, yet any query can run as of a past time and a tenant can be rolled back. Recommendation: keep history in the shape it was written, version the logical schema by revision, and resolve as-of queries against the kind as it was then.
- **H3. Deletion and ownership are undefined.** Observations and decisions refer to the declared object, so either they block every delete or a second, owned link exists. No cascade rule, teardown order, or account of stopping instances of a deleted workload. Recommendation: an owned "belongs to" link distinct from Reference, deletion as a declared tombstone with an outcome, and a teardown order derived from references.
- **H4. Where observations, diagnoses and outcomes live is undecided.** If observations are off the log, outcomes and diagnoses are lost or differ per replica after a failover. Recommendation: outcomes and diagnosis transitions are decisions; raw observations stay leader-local and are re-reported; say which class Instance is.
- **H5. Portable volumes on the Sandbox class have no data path.** ADR 0029 ends in virtio-blk to a VMM, and gVisor has none. Recommendation: define the Sandbox path (host-mounted filesystem on the thin volume, fenced at the host) and measure Postgres on it, or move MicroVM ahead of the serverless Postgres demo.

### Medium

- **M1. SQL as the API** hides unions, lists and maps as tables, tenant-scoped kind names, and a custom SQL rewriter as the security boundary. Generate per-kind views with the tenant predicate bound, deny base tables, accept a restricted SELECT subset first.
- **M2. Tenant-supplied code runs in the control plane** (WASM controllers, CEL, SQL) with no row in the threat model. Run tenant modules out of process.
- **M3. Upgrades gate shapes, not behavior.** Gate new controller behavior on the cluster version, upgrade away agents at rejoin instead of blocking finalize, design the self-managed agent upgrade first.
- **M4. Credentials live 12 hours with no revocation.** Bind them to the placement epoch, or shorten the default.
- **M5. Scale to zero on by default for every MicroVM container** suspends workloads that poll outward, hold an outbound stream or run a timer.
- **M6. MicroVM by default on cloud VMs** contradicts the research: nested virtualization can degrade memory-intensive workloads by two orders of magnitude. Default to MicroVM on bare metal only.
- **M7. In-cluster load balancing is unspecified.** Pick per-dependency addresses translated at the node.
- **M8. Sign-in for raw-port routes, and WebAuthn prerequisites.**

### Low

Migration for real users is import only and meets gVisor limits, IPv6-only networking and declared outbound at once; thin-pool exhaustion takes out every Portable volume on a node; redaction has to reach the Raft log, snapshots and backups.

## 5. Scope

Too much for one person as a single build. The risk is not ambition on paper; it is 31 accepted ADRs creating an obligation to keep an untested design consistent. Keep accepted only the store-shaping ADRs. Split the first build: milestone 0 is the store, kinds, plan and apply, references, history, as-of queries and a kind migration behind a single-member log with a fake runtime; milestone 1 adds `runsc` and the five diagnoses. Drop from the first build the fair write queue, subscriptions with joins, and the second store implementation and checker. Missing from the first build, and store-shaping: H2, H3, H4, object identity, the logical schema mapping, and where reference and uniqueness invariants are checked.

## 6. Evidence

- WireGuard "about twice" IPsec compares different CPUs from different sources.
- Waking by holding a connection in eBPF rests on SYN retransmit, about 1 s, unverified.
- The cost of synchronous replication rests on one 2020 mailing-list post.
- "12 to 75% of ext4" was measured on ZFS datasets, not zvols.
- The store envelope is an estimate, and the headroom figure is one localhost benchmark.
- The crypto baseline rests on two secondary sites, and Go 1.27 is described as unreleased in December 2026, which by Go's cadence it would not be. It is the stated reason for deferring ML-DSA.
- Firecracker snapshots with a host block device, and Cloud Hypervisor migration over DRBD, are unverified.
- No number for per-tenant proxy memory.

## 7. Top 7 next steps

1. Write the four missing store decisions (H2, H3, H4, identity and renames).
2. Build milestone 0 and run demo steps 1 to 3, 5, 6, then 6 followed by 5.
3. Run benchmarks B3, B4 and B6 at the 100-node envelope.
4. One consistency sweep, and re-status the ADRs.
5. Fix ADR 0019 and 0029 on paper: the majority rule, one-copy semantics, VM defaults, the epoch definition.
6. Build milestone 1 with outcomes and diagnoses on the path from step 1.
7. Spike Postgres in gVisor on a thin volume with checkpoint, restore and fork before committing to the serverless Postgres demo.
