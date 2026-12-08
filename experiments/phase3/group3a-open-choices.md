# Group 3a: choices left for the owner

Each choice below is an `## Open` bullet at the end of the named ADR, with what the evidence forces and what each option costs. The evidence links are to the notes in `docs/research/`. After them: answers that research notes recommend but nobody has decided, notes for other ADRs, and evidence that could not be reconciled.

## Open choices

### ADR 0018: when signatures move to ML-DSA-87

- **Choice.** When the cluster's own certificate authority and the signing of node images and artifacts move from ECDSA P-384 to ML-DSA-87. Forced: Go 1.27 (August 2026) ships `crypto/mldsa`, ML-DSA in `crypto/x509` (issuing certificates, requests and revocation lists, verifying chains) and ML-DSA-87 in TLS 1.3, so the deferral's old reason is gone; the public web does not issue ML-DSA certificates; WireGuard, TPMs, passkeys and external OIDC tokens stay classical whatever the cluster chooses ([evidence-audit.md](../../docs/research/evidence-audit.md), item 6).
- **Both now, from the first build.** Cost: larger certificates and handshakes on every internal connection (not measured), every verifier outside Go must support ML-DSA, and the conformance test's signature rule changes with it.
- **Artifact signing first (ML-DSA-87 or LMS), certificates at a date the owner sets.** The ADR already says artifact signing "moves first", because it is hardest to change on deployed machines. Cost: two signature algorithms in use, and a second switch later.
- **Both on P-384 until NIST's revised timeline or a disclosure of the December 2026 discoveries forces a move.** Cost: every deployed machine trusts a P-384 signing key that later has to be replaced on every node.

### ADR 0024: when, or whether, kernel IPsec replaces WireGuard

- **Choice.** Forced: WireGuard can never meet the baseline. Published same-hardware tests had WireGuard 1.15 to 1.7 times faster on one stream, on kernels before the VAES AES-GCM code, with IPsec ahead on CPU per Gbit/s ([evidence-audit.md](../../docs/research/evidence-audit.md), item 1). On two arm64 VMs behind a 2.2 Gbit/s userspace switch, ESP moved 15 to 25% more per CPU-second than WireGuard ([spike-network.md](../../docs/research/spike-network.md), verification point 6). NIC offload, bare metal on a current kernel and real NATs are untested.
- **Stay on WireGuard until a bare-metal test settles it** (two hosts on Linux 6.19 or later, with and without NIC offload, 1, 4 and 32 streams, per-CPU security associations, plus ESP-in-UDP through common home and cloud NATs). Cost: the mesh stays outside the baseline until then, and its encryption CPU stays outside every cgroup.
- **Build the IPsec path now, keeping WireGuard where ESP-in-UDP cannot cross a NAT.** Cost: two transports to build and test, and the agent's own ESP key exchange and rekeying before the NAT test.
- **Keep WireGuard with the hybrid preshared key for good.** Cost: never CNSA-compliant, no NIC offload on 25 to 100 Gbit/s links, and encryption CPU the scheduler can only estimate.

### ADR 0024: turning the exchange off on Self-managed and Personal device nodes

- **Choice.** It runs there by default.
- **Always on.** Cost: about 2.3 kB of published keys per node, a few milliseconds of CPU per pair and rotation (under 1% of a core for 100 peers every two minutes), and one more listening service.
- **An operator may turn it off per node.** Cost: recorded traffic to and from that node is protected by Curve25519 alone, and the plan has to say which tenants' traffic crosses such nodes.

### ADR 0023: how an IPv4 alias is translated

- **Choice.** Forced: nftables cannot translate between address families. The verifier recommends the kernel translator as the decision, with the relay as a fallback; the evidence below supports either ([spike-network.md](../../docs/research/spike-network.md), Q5 and verification point 5).
- **A relay in the node agent.** Works in pods, keeps the caller's own IPv6 address, added 0.16 ms per round trip on one host. Cost: every byte of an aliased connection passes through a process on the caller's node.
- **Jool SIIT in the kernel, with the relay where the module cannot load.** Works on a VM, with no cost measurable at that underlay's noise, but only from a second IPv6 address of the caller: mapping the alias to the caller's own address broke its native IPv6 connections to the same target. Cost: an out-of-tree module to track per kernel, as DRBD is; a second address per aliasing instance, in AllowedIPs at the target's node; target allow lists that accept that address as the caller.
- **NAT46 in eBPF.** Cost: not built or tested; this project maintains it.

### ADR 0023: IPv4-only listeners

- **Choice.** Forced: a process listening only on IPv4 cannot be reached at the instance's address, and the instance is not ready (tracer-bullet round 3, held under verification; the structured diagnosis did not fire because of a field mismatch between agent and control plane, [spike-tracer-bullet.md](../../docs/research/spike-tracer-bullet.md)).
- **A diagnosis only.** Cost: software that cannot be told to listen on IPv6 does not run.
- **A port declared `ipv4`, translated by the node.** Recommended by research, not decided ([node-edge-open-questions.md](../../docs/research/node-edge-open-questions.md), section 4). Cost: an L4 translation path and a source pool per node; the application sees callers as pool addresses. Untested.
- **An IPv4 address per instance that peers may use.** Cost: dual-stack between workloads, which ADR 0023 rejects.

### ADR 0023: which hold wakes a sleeping workload

- **Choice.** Forced: not eBPF, which can only pass or drop; a drop added about 1 s to every wake ([spike-sandbox-postgres.md](../../docs/research/spike-sandbox-postgres.md), Q4; [evidence-audit.md](../../docs/research/evidence-audit.md), item 2). On one node (author's numbers, not yet rerun independently), an NFQUEUE hold and a proxy both answered a Postgres instance's first connection in 60 to 130 ms from the page cache and 0.4 to 0.5 s from disk, within 5 ms of each other.
- **NFQUEUE hold in the node agent.** Cost: a netfilter queue in front of every sleeping workload; SYNs are dropped while no agent reads it.
- **The tenant's proxy accepts and relays.** Cost: every byte of a woken L4 connection passes through the proxy for its life, and the proxy runs wherever such connections are held.
- **Each for its own ports** (proxy for ports already proxied, NFQUEUE for the rest). Cost: two wake paths.

### ADR 0023: the L4 rules in the first build, eBPF or nftables

- **Choice.** Forced: the sending node's source check, the allow lists (with conntrack, or stateless with a SYN check), per-connection DNAT load balancing and SNAT all worked in nftables on VMs; only the source check was also built in eBPF ([spike-network.md](../../docs/research/spike-network.md), verification points 1, 2, 4, 5).
- **eBPF from the first build**, as ADR 0023 part 2 states. Cost: the allow lists, the load balancer and the IPv4 translation are programs this project writes and maintains, none built yet.
- **nftables first, eBPF later.** Cost: the alias needs the relay or Jool; per-connection state lives in conntrack or stateless rule pairs; "in eBPF" in ADR 0023 and design.md holds only later.

## Recommended by research, not decided

- **A stable dependency address per target, translated per connection in eBPF at the caller's own interface** (veth or tap), doing load balancing, connection metrics and the wake hold in one place ([runtime-open-questions.md](../../docs/research/runtime-open-questions.md), section 2). The spikes support the per-connection translation on the caller's node: `numgen` DNAT split 45/45 between two nodes, a held connection to the remaining target survived a map change, and a drain before removal avoided refused connections ([spike-network.md](../../docs/research/spike-network.md), Q7 and verification point 4). They contradict one detail: the recommendation has the eBPF hook "hold the first SYN", which eBPF cannot do. The eBPF translation itself is untested.
- **Four wake triggers, an idle rule counting outbound traffic and an explicit hold, and scale to zero on by default only for MicroVM containers with a port, queue or schedule** ([runtime-open-questions.md](../../docs/research/runtime-open-questions.md), section 1). The spikes measured only the inbound-connection trigger. The Sandbox wake of 60 to 130 ms on one node weakens design.md's stated reason for keeping Sandbox off by default ("where waking takes seconds"), which is ADR 0013's and design.md's to settle, not these ADRs'.
- **Three outbound levels: address, name (the default for HTTP and HTTPS) and origin** ([runtime-open-questions.md](../../docs/research/runtime-open-questions.md), section 4). The spikes support the address level only: SNAT plus a declared set allowed the declared destination and refused an undeclared one in 0.2 ms ([spike-network.md](../../docs/research/spike-network.md), Q5). Names and origins were not tested.
- **IPv6-only rules: declared `ipv4` ports translated inbound, a resolver that never answers both A and AAAA for one name, and readiness checked over IPv6** ([node-edge-open-questions.md](../../docs/research/node-edge-open-questions.md), section 4). The tracer bullet supports the readiness part: an IPv4-only listener was unreachable over IPv6 and its instance was not ready. The translation and the resolver rule are untested.
- **The agent binary signed under ADR 0018's artifact signing, with release metadata carrying its version and an expiry** ([node-edge-open-questions.md](../../docs/research/node-edge-open-questions.md), section 3). No spike bears on it. ADR 0018 was not changed for it.
- **The per-tenant proxy may share the tenant's existing sandbox, and a proxy mode on `httputil.ReverseProxy` alone is the fallback if embedded Caddy costs too much** ([evidence-audit.md](../../docs/research/evidence-audit.md), item 7). The memory figure in ADR 0023 is that note's estimate, not a measurement; no spike measured a proxy's memory.

## Notes for other ADRs

- **ADR 0014** (group 3b): the row "Malicious tenant workload, no escape" says the workload "cannot forge a source address, because its node sets it and the receiver checks it". That now rests on ADR 0023 part 4's check by interface on the sending node, which a real node needs (without it, a same-node spoof arrived 50 of 50). The row's wording still holds; it could name the interface check.
- **ADR 0013** (group 3b): gVisor's own network stack takes an instance's addresses from its interface when the sandbox is created, so the node agent puts the new address on the interface before every restore ([spike-sandbox-postgres.md](../../docs/research/spike-sandbox-postgres.md), verification `vaddr`). ADR 0023 does not state this.
- **IPv6 egress with a delegated global prefix.** ADR 0023 part 6 gives an instance only the cluster prefix as its IPv6 route, as verified on a ULA cluster. Whether a cluster with a delegated global prefix routes IPv6 to the internet is not decided anywhere.

## Evidence that could not be reconciled

- **The wake numbers have no independent rerun.** The sandbox verifier's wake script exists (`experiments/sandbox-postgres/verify/vwake.sh`), but no result was written while this group worked; its window was waiting on the benchmark lock. ADR 0023 states the numbers as from one node.
- **"No SYN retransmit" with a 1.5 s hold.** The sandbox spike reports a held SYN surviving a 1.5 s wake with no retransmit. Its client ran on the same host as the hold, where Linux skips a retransmit while the original SYN is still held in the host's own queue (inference, not checked). A remote client retransmits after 1 s, or 3 s on Windows ([evidence-audit.md](../../docs/research/evidence-audit.md), item 2). The ADR claims only that a hold avoids the retransmit's delay, not that none is sent.
- **The transcript and the WireGuard keys.** The author's note says the transcript binds both nodes' WireGuard keys; the verifier showed that swapped WireGuard keys in the published file were keyed without error and cut the pair, because the key installed is taken from the file by name. ADR 0024 follows the verifier: both keys in the transcript, and each node checks its own published keys against its device.
- **Jool as decision or choice.** The verifier's proposed wording makes the kernel translator the decision; this group's brief frames relay against kernel translation as an open choice. ADR 0023 states what is forced and leaves the choice open.
- **Throughput comparisons point different ways and none is current.** Older same-hardware tests favour WireGuard on one stream and IPsec on CPU; the VM run favours ESP on CPU per byte, on one arm64 CPU type behind a userspace switch. The pods' 0.49 Gbit/s WireGuard ceiling was the pod environment, not WireGuard. Nothing here measures a current kernel on bare metal.
- **WireGuard's CPU outside cgroups** was measured only in pods on one host (0.3 CPU-seconds charged against 3.5 cores busy); the VM run did not check cgroup attribution. ADR 0024 states it as measured in pods.
- **The Cloud Hypervisor live move that kept pgbench connections** (about 21 ms client gap, nested, inside one pod, with no mesh route change) has no verifier yet, so ADR 0023 says only that an open connection survives a move if its state moves with the instance.
