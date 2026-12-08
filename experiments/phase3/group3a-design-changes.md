# Group 3a: changes docs/design.md and CONTEXT.md need

These follow the edits to ADRs 0018, 0023 and 0024. Each item gives the file, the existing sentence quoted exactly (each occurs once in `docs/design.md` as of this writing), and the replacement. Owner choices left open in those ADRs are in [group3a-open-choices.md](group3a-open-choices.md); the last section lists open questions design.md should gain or change for them.

ADR 0018 now links an external source it did not link before ([RFC 10024](https://www.rfc-editor.org/rfc/rfc10024.txt)), and ADRs 0018, 0023 and 0024 now link `evidence-audit.md`, `spike-network.md` and `spike-sandbox-postgres.md`. `docs/research/sources.md` needs regenerating with `python3 -I scripts/gen_sources.py` (AGENTS.md). This agent did not run it, because the file is outside its three.

## docs/design.md

### Networking and identity (ADRs 0023, 0024)

1. Existing: "The tunnels run over whatever the underlay offers, including IPv4-only networks and NAT, so IPv6-only inside does not require IPv6 outside."
   Replacement: "The tunnels run over whatever the underlay offers, including IPv4-only networks and NAT, so IPv6-only inside does not require IPv6 outside, provided the path carries at least 1,340 bytes of IPv4 (1,360 of IPv6). The node agent measures each peer's path MTU and sets the MTU of the routes via that peer from it, because WireGuard's packets carry no DF and a path that drops fragments would otherwise lose them silently."
   Why: ADR 0023 part 7. Below 1,340 bytes the tunnel is under IPv6's 1,280-byte minimum; on VMs, a path that dropped fragments moved 0 bytes of TCP.

2. Existing: "The mesh starts on WireGuard with a post-quantum preshared key, and the target is kernel IPsec keyed by the node agent ([ADR 0024](adr/0024-mesh-transport.md))."
   Replacement: "The mesh starts on WireGuard with a post-quantum preshared key, which each pair of nodes derives between themselves in a hybrid P-384 + ML-KEM-1024 exchange authenticated by keys each node publishes, and the target is kernel IPsec keyed by the node agent ([ADR 0024](adr/0024-mesh-transport.md))."
   Why: ADR 0024 now states that the exchange is authenticated by published P-384 and ML-KEM keys, not by Curve25519.

3. Existing: "Inside the cluster, the receiving node checks each packet's source address against the instances placed on the sending node."
   Replacement: "Inside the cluster, the sending node checks each packet's source address against the instance's own interface, and the receiving node checks it against the instances placed on the sending node."
   Why: ADR 0023 part 4. On VMs, with no check on the sending node, an instance sent with the address of another instance on the same node and 50 of 50 packets arrived; the mesh's check never sees traffic that stays on one node.

4. Existing: "Each instance has its own address, which follows it through live moves and is pushed as a route to the nodes that need it."
   Replacement: "Each instance has its own address, which follows it through live moves and is pushed as a route to the nodes that need it. Each node also has an address in the prefix, and an instance's only IPv6 route is the prefix, through its node."
   Why: ADR 0023 part 6, measured on the tracer-bullet node and held on the network VMs.

5. Existing: "`tcp` and database ports get L4 in eBPF on the node: allow lists from declared dependencies, load balancing, connection metrics, concurrency signals, and holding the first connection to wake a scaled-to-zero workload."
   Replacement: "`tcp` and database ports get L4 in eBPF on the node: allow lists from declared dependencies, load balancing, connection metrics, concurrency signals, and detecting the first connection to a scaled-to-zero workload. eBPF cannot hold a packet, so that first connection is held by the node agent or by the tenant's proxy while the workload wakes."
   Why: ADR 0023 part 2; evidence-audit item 2 and the sandbox spike's Q4 (dropping the SYN added about 1 s to every wake).

6. Existing: "Resolution and load balancing happen on the node, which keeps the control plane out of the request path."
   Replacement: "Resolution and load balancing happen on the node, which keeps the control plane out of the request path. A target leaving a load-balanced set is drained from the callers' maps before it is removed."
   Why: ADR 0023 part 2 and Consequences; removing a target abruptly failed or stalled the connections opened in the push window.

7. Existing: "Software that can speak only IPv4 to another workload gets a node-local IPv4 alias for that declared dependency, translated by the node."
   Replacement: "Software that can speak only IPv4 to another workload gets a node-local IPv4 alias for that declared dependency, translated by the node. Software that listens only on IPv4 cannot be reached at its instance's address, and its instance is not ready."
   Why: ADR 0023 part 7. How the alias is translated is open (item 12 below).

### Autoscaling (ADR 0023)

8. Existing: "The network layer holds the first incoming connection while the snapshot resumes."
   Replacement: "The node holds the first incoming connection, in the node agent or the tenant's proxy, while the snapshot resumes."
   Why: ADR 0023 part 2. "The network layer" was read as the eBPF path, which cannot hold a packet.

### Gateway (ADR 0018)

9. Existing: "Internal certificates come from the cluster's own authority, and they and every encrypted channel in the system use one algorithm baseline, P-384 with ML-KEM-1024 ([ADR 0018](adr/0018-p384-and-ml-kem-1024-crypto-baseline.md))."
   Replacement: "Internal certificates come from the cluster's own authority, and they and every encrypted channel in the system use one algorithm baseline, P-384 with ML-KEM-1024 ([ADR 0018](adr/0018-p384-and-ml-kem-1024-crypto-baseline.md)). Go's TLS defaults prefer a different hybrid, so every internal endpoint names the baseline's key exchange explicitly."
   Why: ADR 0018 Consequences; evidence-audit item 6.

### Risks (ADR 0023)

10. Existing: "Per-instance IPv4 egress and per-dependency IPv4 aliases cover most IPv4-only software. Software that must accept IPv4 connections from other workloads, or that carries addresses inside its own protocol, may still break."
    Replacement: "Per-instance IPv4 egress and per-dependency IPv4 aliases cover IPv4-only clients. Software that listens only on IPv4 cannot be reached at its instance's address until it listens on IPv6 or the node translates for it, and software that carries addresses inside its own protocol may still break."
    Why: ADR 0023 part 7 and Open.

### Open questions (ADRs 0018, 0023, 0024)

11. Existing: "When kernel IPsec keyed by the node agent replaces WireGuard, decided by a throughput and NAT-traversal spike ([ADR 0024](adr/0024-mesh-transport.md))."
    Replacement: "When, or whether, kernel IPsec keyed by the node agent replaces WireGuard. Between two VMs on one laptop, kernel ESP cost less CPU per byte than WireGuard; a test on two bare-metal hosts with a current kernel and NIC offload, and a test through real NATs, decide it ([ADR 0024](adr/0024-mesh-transport.md))."

12. Existing: "Are per-instance IPv4 egress and per-dependency IPv4 aliases enough for real-world software, or does some software need IPv4 between workloads?"
    Replacement: "Are per-instance IPv4 egress and per-dependency IPv4 aliases enough for real-world software, or does some software need IPv4 between workloads? Whether an alias is translated by a relay in the node agent or by a kernel translator, and whether a port that listens only on IPv4 can be declared and translated by the node ([ADR 0023](adr/0023-networking.md))."

13. New bullet, after "**Mesh transport.**": "**Post-quantum signatures.** When the cluster's own authority and the signing of node images and artifacts move from ECDSA P-384 to ML-DSA-87, which Go's standard library supports since Go 1.27 ([ADR 0018](adr/0018-p384-and-ml-kem-1024-crypto-baseline.md))."

14. New bullet, after "**Scale to zero and wake triggers.**": "**Wake hold and the L4 data path.** Whether the first connection to a sleeping workload is held by an NFQUEUE hold in the node agent, by the tenant's proxy, or by each for its own ports; and whether the first build's L4 rules are eBPF or nftables, the form in which they were measured ([ADR 0023](adr/0023-networking.md))."

## CONTEXT.md

No change. The ADRs use no term the glossary lacks or defines differently; "underlay", "preshared key" and "path MTU" are used only in ADRs 0023 and 0024 and in design.md's networking section, as before.

## Left alone, for the supervisor to weigh

- design.md, Implementation: "**Network.** WireGuard in the kernel and eBPF on the node." Stays true while ADR 0023 keeps eBPF. If the owner picks nftables for the first build (ADR 0023, Open), it becomes "WireGuard in the kernel, nftables on the node first and eBPF later".
- design.md, Autoscaling: "It is off by default on the Sandbox class, where waking takes seconds". This belongs to ADR 0013 (group 3b), not to these edits. The wake measured on one node was 60 to 130 ms from the page cache; see [group3a-open-choices.md](group3a-open-choices.md).
