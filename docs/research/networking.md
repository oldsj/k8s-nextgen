# Networking: what the platform should provide, and what is still undecided

Compiled on 2026-12-07. This file checks the networking parts of [the design sketch](../design.md) and [ADR 0018](../adr/0018-p384-and-ml-kem-1024-crypto-baseline.md) against Talos KubeSpan, Cilium, Istio ambient, Linkerd, Tailscale and Headscale, Nebula, NetBird, Fly.io, Cloudflare, Nomad with Consul, and Kubernetes' IPv6 experience. It ends with the decisions to make. Terms follow [CONTEXT.md](../../CONTEXT.md); each system is described in its own terms.

Sourcing: a plain link was opened on that date and the claim was checked against its text. A link marked "(search)" was not opened; the claim rests on what the search result showed for that page. Statements marked "Inference" are this file's reading, not something a source says. Anything else is under "Not verified".

## 1. What the design promises, and where it disagrees with itself

Quoted from `docs/design.md` (line numbers as of this date):

- Goal (57): "An IPv6-only, encrypted cluster network with no overlay, no CNI plugin and no proxy layer."
- Addressing (266): "Every workload gets a routable IPv6 address. There is no overlay, no CNI plugin, no NAT inside the cluster and no proxy layer for virtual service addresses."
- Transport (267): "Nodes discover each other, exchange keys and form a full mesh automatically, as Talos KubeSpan does … The mesh runs over whatever the underlay offers, including IPv4-only networks and NAT."
- Policy (268): "Every workload has a cryptographic identity." Resolution and load balancing "happen on the node" (270).
- Scale to zero (365): "The network layer holds the first incoming connection while the snapshot resumes."
- Autoscaling signals (371): "request rate, concurrency and message-queue depth come from the platform itself."
- Observability (528): "Logs, resource metrics, request metrics and traces are produced for every instance" with "no agents or sidecars".
- Helpers (236): "The platform already does the two most common helper jobs, log shipping and the network proxy."
- Cut-off (444): "Nodes hold discovery data, routes, policy and certificates locally … Certificates live long enough to cover an outage."
- ADR 0018: "The control plane gives each node pair a rotating ML-KEM-1024-derived preshared key over the post-quantum TLS channel."

Contradictions and gaps:

1. **The mesh is an overlay.** WireGuard over an IPv4 or NAT underlay encapsulates inner IPv6 packets in outer UDP; that is what "overlay" means. Inference: what the design avoids is a *second* encapsulation (Cilium in tunnel mode encapsulates pod traffic "twice", first by VXLAN or Geneve, then by WireGuard, per [Cilium WireGuard docs](https://docs.cilium.io/en/stable/security/network/encryption-wireguard/)) and a separate pod address space. The goal should say that.
2. **Four features need something that parses requests on the node.** Request metrics and traces (528) and request-rate signals (371) need HTTP or gRPC parsing; "the network proxy" (236) names one; the gateway "enforces identity policy on requests" (385). Inference: holding a *first connection* (365) does not strictly need L7 (see 2.5), but request metrics do. "No proxy layer" is true only of virtual service addresses (266), not of the data path.
3. **Identity enforcement is unstated.** "Cryptographic identity" can mean per-workload certificates checked end to end, or node keys plus a source-address-to-workload table. They differ on what a compromised node can do (section 3).
4. **No threat model**, while laptops and spot machines join as nodes (296) and self-managed nodes are root-accessible by their operator ([ADR 0014](../adr/0014-node-modes-trust-tiers-and-lifecycles.md)).
5. **ADR 0018's per-pair keys** put the control plane in the data path's key schedule, and the state is N²/2 pairs, on top of the open mesh-scale question (691). It also conflicts with the cut-off promise: rotation stops when the control plane is unreachable.
6. **Algorithm mismatch.** ADR 0018 fixes AES-256-GCM and says Curve25519 is "among the curves under suspicion", but WireGuard uses ChaCha20-Poly1305 and Curve25519 with no negotiation ([WireGuard protocol](https://www.wireguard.com/protocol/)). The ADR acknowledges WireGuard "is not CNSA-compliant".
7. **Address stability on moves is unstated.** An instance "keeps its identity when it moves" (CONTEXT.md). Whether its *address* moves with it decides how routing works (section 2.2).

## 2. The layers, and how other systems build each

### 2.1 Transport encryption and the underlay

| System | Mechanism | Key distribution | What is encrypted |
|---|---|---|---|
| Talos KubeSpan | Kernel WireGuard full mesh, UDP 51820 | Node generates key, "never leaves the node"; public key via a discovery service | Node-to-node only by default; "pod-to-pod traffic is routed and encapsulated by CNI" ([KubeSpan](https://docs.siderolabs.com/talos/v1.11/networking/kubespan)) |
| Cilium WireGuard | Kernel WireGuard, UDP 51871 | Public key in a `CiliumNode` annotation | Pod-to-remote-pod; same-node traffic "not encrypted"; node traffic is beta ([docs](https://docs.cilium.io/en/stable/security/network/encryption-wireguard/)) |
| Tailscale | wireguard-go per device | Coordination server is "a shared drop box for public keys"; "the private key never, ever leaves its node"; DERP relays "blindly forward already-encrypted traffic" ([How Tailscale works](https://tailscale.com/blog/how-tailscale-works)) | All traffic between devices |
| Nebula | Noise-based, AES-256-GCM default | Host certificates from a CA; lighthouses for discovery and NAT traversal ([Nebula docs](https://nebula.defined.net/docs/)) | All host-to-host |
| Fly.io | WireGuard between hosts | Internal | "connectivity between hosts in our network happens entirely over WireGuard" ([6PN post](https://fly.io/blog/ipv6-wireguard-peering/)) |
| Istio ambient | mTLS in HBONE tunnels from a per-node ztunnel | Workload certs from Istio CA | Pod-to-pod including same node ([data plane](https://istio.io/latest/docs/ambient/architecture/data-plane/)) |
| Linkerd | mTLS between per-pod proxies | Per-pod cert bound to the ServiceAccount, "expire after 24 hours" | Meshed TCP only; hybrid ML-KEM-768 + X25519 key exchange ([automatic mTLS](https://linkerd.io/2/features/automatic-mtls/)) |
| Nomad + Consul | Envoy sidecar per allocation, mTLS | Consul CA | Requires `bridge` networking ([Nomad service mesh](https://developer.hashicorp.com/nomad/docs/networking/consul/service-mesh)) |

KubeSpan notes: NAT traversal works when one end can accept inbound UDP, and the docs recommend that "one end of all possible node-node communication allows UDP port 51820, inbound"; MTU is underlay minus 80; `allowDownPeerBypass` can send traffic unencrypted. During a short discovery outage "Talos uses its last known in-memory discovery state" and existing tunnels continue ([discovery docs](https://docs.siderolabs.com/talos/v1.14/configure-your-talos-cluster/system-configuration/discovery) (search)).

**IPsec as the alternative.** IKEv2 can carry post-quantum key exchange: [RFC 9370](https://www.rfc-editor.org/rfc/rfc9370.html) (May 2023) adds up to seven additional key exchanges in IKE_INTERMEDIATE rounds, so large ML-KEM values are fragmented and protected. strongSwan 6.0.0 (December 2024) implements it with `mlkem1024` ([search](https://strongswan.org/blog/2024/12/03/strongswan-6.0.0-released.html)). Cloudflare's IPsec lists "ML-KEM-768/1024 + DH Group 20 (P-384) in IKEv2", which is exactly ADR 0018's baseline, and its appliance "can also key its IPsec ESP dataplane through this control plane instead of IKEv2" over a post-quantum TLS 1.3 connection ([Cloudflare PQC products](https://developers.cloudflare.com/ssl/post-quantum-cryptography/pqc-cloudflare-products/)). Inference: that appliance is a shipped precedent for what ADR 0018 proposes, centrally keyed data-plane encryption, but with ESP and AES-GCM, which match the baseline, instead of WireGuard, which does not.

### 2.2 Addressing

Fly.io is the closest precedent for IPv6-only private networking. Addresses are `fdaa::/16` ULA with a 32-bit organization ID, a 32-bit host ID and a 32-bit instance ID; each instance gets a /112 and each organization effectively a /48. Isolation between organizations is "a trivial BPF program that enforces the 'don't cross the streams' rule". Because WireGuard allowed-IPs cannot overlap, BPF swaps the host and network parts of the address around WireGuard ([6PN post](https://fly.io/blog/ipv6-wireguard-peering/)). The current docs warn "6PN addresses are not static and will change over time", and services must bind to the 6PN address ([private networking](https://docs.fly.io/networking/private-networking)).

KubeSpan gives each node an address from the cluster's ULA prefix, persisted across reboots ([KubeSpan](https://docs.siderolabs.com/talos/v1.11/networking/kubespan)).

The choice this exposes (Inference):

- **Address contains the node** (Fly). Each node owns a prefix, every peer's allowed-IPs is one static entry, placement needs no mesh update. But a live move changes the address, which breaks open TCP connections, and live moves are a core feature here.
- **Address independent of the node.** The address follows the instance, so connections survive a live move. Every node must then learn per-instance routes, and every move is a route change pushed to every peer that might send to it. Until the update lands, the old node can still claim the address (section 3).
- **Tenant bits in the address** (Fly's organization ID) make "same tenant?" a prefix comparison in the kernel. Offers across tenants (CONTEXT.md) then need an exception list, as Fly's DNS address `fdaa::3` is the exception to its rule.

### 2.3 Identity and authorization

Two families exist.

**Node key plus source address.** WireGuard's cryptokey routing binds each peer's public key to "a list of tunnel IP addresses that are allowed inside the tunnel"; after decryption, a packet whose source is outside that list is dropped ([wireguard.com](https://www.wireguard.com/)). Tailscale enforces policy on the receiver: "Central ACL policies are enforced by each Tailscale node's incoming packet filter" ([How Tailscale works](https://tailscale.com/blog/how-tailscale-works)); "Rule enforcement happens on each device directly" ([ACLs](https://tailscale.com/kb/1018/acls)). Fly isolates organizations by address prefix in BPF. Nebula puts the identity in the certificate: it asserts "a node's IP address, name, and membership within user-defined groups", and each host's firewall matches on groups ([Nebula docs](https://nebula.defined.net/docs/)). Slack's stated goal was to "allow or deny traffic based on the identity of a connecting host, not just its IP address" ([Introducing Nebula](https://slack.engineering/introducing-nebula-the-open-source-global-overlay-network-from-slack/)).

**Per-workload certificates.** Istio ambient's per-node ztunnel holds a separate certificate per service-account identity on its node; the CA checks the node, and "Requests for identities not running on the node are rejected", which "is critical to ensure that a compromised node does not compromise the entire mesh" ([data plane](https://istio.io/latest/docs/ambient/architecture/data-plane/)). Linkerd binds each proxy's certificate to the pod's ServiceAccount. SPIRE agents attest workloads by kernel-reported PID ([secrets.md](secrets.md)).

**Cilium tried to combine the two and is moving away.** Its mutual authentication did the SPIFFE handshake "out-of-band" while WireGuard or IPsec carried the data. It stayed beta with "Integrate with WireGuard" and "Use auth secret for network encryption" listed as TODO ([mutual auth](https://docs.cilium.io/en/stable/network/servicemesh/mutual-authentication/mutual-authentication/)). Cilium 1.19 added a ztunnel integration (beta, TCP only, namespace enrollment, no Cluster Mesh) that encrypts same-node traffic too ([ztunnel encryption](https://docs.cilium.io/en/stable/security/network/encryption-ztunnel/)). InfoQ reports that in 1.20 "its older Mutual Authentication feature is now deprecated" and ztunnel "remains beta" ([InfoQ](https://infoq.com/news/2026/10/cilium-120-kubernetes-networking)). Inference: separating the identity handshake from the encrypted channel did not converge in two years. The project moved to the model where the identity is in the channel.

Inference on what each buys here:

- With node-to-node WireGuard and tight per-instance allowed-IPs, a receiving node knows which *node* sent a packet and that the node is entitled to that source address. That is as strong as a per-workload certificate held by the node, because in both cases the node holds the credential.
- Per-workload credentials are still needed for things the mesh does not cover. Buckets need them, since "access comes from the workload's identity, with no static keys" (design). So do cross-cluster calls, which arrive from another cluster's nodes, external callers through the gateway, and any L7 authorization.

### 2.4 Service discovery and load balancing

The design resolves a declared name "on the node to healthy instances". Fly's `.internal` DNS returns AAAA records only "for started (running) Machines", and plain 6PN connections bypass the proxy entirely ([private networking](https://docs.fly.io/networking/private-networking)). Kubernetes' lesson is that virtual service addresses built on iptables have "unfixable performance problems" ([k8s-lessons.md, 6.2](k8s-lessons.md)). Inference: the options are (a) DNS returning instance addresses, with no virtual address and the client choosing, (b) a per-node socket-level load balancer in eBPF that rewrites the destination at `connect()`, or (c) a per-node proxy. Option (a) ages badly with client DNS caching during rollouts and live moves. Option (b) is how Cilium's kube-proxy replacement is generally described (not checked; see Not verified). Neither (a) nor (b) is a proxy.

### 2.5 The per-node proxy

| System | Where L7 runs | Notes |
|---|---|---|
| Cilium | One Envoy per node, embedded in the agent or as a DaemonSet | It "becomes responsible for proxying all matching L7 requests on that node"; used for L7 policy, Gateway API and "L7 Protocol Visibility" ([Envoy docs](https://docs.cilium.io/en/stable/security/network/proxy/envoy/)) |
| Istio ambient | ztunnel per node for L4 only; waypoints for L7 | "a L4 data plane is sufficient to obtain mTLS and L4 policy enforcement - no waypoint proxy is required" ([data plane](https://istio.io/latest/docs/ambient/architecture/data-plane/)) |
| Linkerd, Consul | Proxy per pod or allocation | What the design calls sidecars |
| Fly.io | fly-proxy on the path of public and Flycast traffic only | "Requests to apps without services configured on your private network don't get routed through Fly Proxy and so Machines can't be automatically stopped or started" ([autostop](https://docs.fly.io/launch/autostop-autostart)) |

Fly's case is the clearest evidence for gap 2: wake-on-request works only where the proxy is in the path. Its numbers: resume from suspend "takes a few hundred milliseconds"; a cold start "about 2 seconds or more" ([autostop](https://docs.fly.io/launch/autostop-autostart)).

Inference on what needs what:

| Feature | L4 on the node (eBPF, no proxy) | Needs L7 parsing |
|---|---|---|
| Wake on first connection | Yes: hold or drop the SYN and let TCP retransmit; QUIC and UDP need a buffer | No |
| Concurrency signal | Yes (open connections) | Better per request for HTTP/2 and gRPC, which multiplex |
| Request rate, latency, traces | No | Yes |
| Rollout traffic shifting by request | Connection-level only | Yes |
| Identity policy per request (385) | No | Yes |

A shared per-node L7 proxy terminates plaintext for every tenant on that node. Cilium's page does not discuss isolation between tenants on the shared Envoy. Istio scoped L7 into per-namespace or per-service-account waypoints. Inference: in this design, with microVM isolation, a shared host proxy is the one place where two tenants' plaintext meet outside their VMs.

### 2.6 Ingress and egress, and the cost of IPv6-only

DNS lookups run from this machine on 2026-12-07: `github.com`, `api.github.com`, `objects.githubusercontent.com` and `ghcr.io` return no AAAA record. `registry-1.docker.io`, `quay.io`, `gcr.io`, `registry.k8s.io`, `pypi.org`, `registry.npmjs.org`, `proxy.golang.org` and `pkg-containers.githubusercontent.com` do. So an IPv6-only workload that clones from GitHub or calls its API needs translation.

- **DNS64 has known costs.** [RFC 6147](https://www.rfc-editor.org/rfc/rfc6147.html): "DNS64 may alter answers coming from an authoritative server", and an unaware validator "might reject all the data that comes from DNS64 as having been tampered with". The RFC assumes the client resolves names, so IPv4 literals bypass it and need a CLAT (464XLAT).
- **EKS chose not to use NAT64 at all.** In an EKS IPv6 cluster, pods get "an IPv6 address and a host-local IPv4 address" that is not reported to the control plane and is SNATed to the node's IPv4. "This built-in NAT capability eliminates the need for DNS64 and NAT64." Every VPC still needs an IPv4 block, and nodes get both families ([EKS IPv6](https://docs.aws.amazon.com/eks/latest/userguide/cni-ipv6.html)). Inference: that is an IPv6-only *cluster* network with IPv4 *egress* on every workload by default, which is close to what the design's opt-in 464XLAT shim provides, but made the default and without a NAT64 box.
- **IPv6-only Kubernetes in practice.** Practitioners report Talos's own images on `ghcr.io` as the first thing to break, and fall back to public NAT64 resolvers, pull-through registries, or an IPv4 address on nodes ([Kubernetes: IPv6-only for real](https://galexrt-github-io.pages.dev/blog/2025/kubernetes-ipv6-only-for-real-in-good-this-time) (search); the page did not load when fetched). Kubernetes took from v1.9 to v1.23 to reach dual-stack GA ([k8s-lessons.md, 6.1](k8s-lessons.md)).
- Inference: image and artifact pulls are done by the node agent over the node's underlay, not over the cluster network, so the IPv6-only cluster network does not affect them unless the node itself has no IPv4.

### 2.7 Cross-cluster

Fly will not "forward packets between different 6PNs, unless you explicitly allow it" ([private networking](https://docs.fly.io/networking/private-networking)). Cilium's mutual authentication and ztunnel both exclude Cluster Mesh, and its WireGuard mode needs every cluster to have it enabled, since "mixed mode is currently not supported" (pages above). Inference: peering (design 428) cannot rest on address-based identity alone. Cluster B cannot check that a source address belongs to workload X unless it trusts cluster A's placement table, so per-workload credentials signed by A's authority are the natural thing to present across the boundary.

## 3. Threat model

Inference throughout, built on the facts above.

| Attacker | Node WireGuard + address table | Per-workload certs held by the node (Istio ambient) | Certs held inside the microVM guest |
|---|---|---|---|
| Passive on underlay, records for later | Protected now; post-quantum only with a PQ PSK (2.1) | Protected; PQ with hybrid TLS | Same |
| Active on underlay | Protected | Protected | Protected |
| Malicious tenant workload, no escape | Protected: source address enforced by the host, policy at the receiver | Protected | Protected |
| Root on a node (self-managed operator, stolen laptop, escape) | Can act as any workload placed on that node, or any address left in its allowed-IPs after a move; sees every workload's plaintext on that node | Same: can request only certs for workloads placed there; sees plaintext | Same in practice: the host can read guest memory |
| Node with a stale allowed-IPs entry after a move | Can claim the moved instance's address until every peer updates | Old cert valid until expiry unless revoked | Same as left |
| Compromised control plane | Everything | Everything | Everything |

Conclusions:

- **No transport choice limits a root-compromised node to less than its own workloads.** The real control is *what is placed on which node*. The design already lets a tenant require hardware-keyed nodes. The same lever should cover managed versus self-managed and spot nodes, and policy should say who may require it.
- **The difference between the families is revocation and freshness**, not node compromise. Address-based identity is revoked by removing a route everywhere. A certificate is revoked by expiry, and the design wants lifetimes long enough to cover an outage (444). A short lifetime and outage tolerance pull against each other, as SPIRE's 24-hour `availability_target` shows ([secrets.md](secrets.md)).
- **A laptop that joins is a full mesh peer today.** In a full mesh every node accepts handshakes from it, and the gateway's default audience is "machines on the cluster's mesh with the right role" (390). Tailscale distributes policy to all devices ([ACLs](https://tailscale.com/kb/1018/acls)); whether its coordination server limits each device's peer list to what policy allows was not confirmed. A need-to-know peer list makes a joined laptop reachable only from nodes that host what it calls or what calls it.
- **Shared per-node L7 proxy**: a bug in it crosses tenants on that node. A per-tenant or in-guest proxy does not.

## 4. Performance and scale

**Throughput, single TCP stream** (Tailscale, iperf3, Gbit/s) ([more throughput](https://tailscale.com/blog/more-throughput)):

| Hardware | Kernel WireGuard | wireguard-go baseline | wireguard-go with UDP GSO/GRO |
|---|---|---|---|
| AWS c6i.8xlarge | 2.67 | 5.34 | 7.32 (underlay limit) |
| i5-12400, 25 Gb NIC | 11.8 | 8.36 | 13.0 |

On a 2012 Xeon, hardware UDP segmentation offload raised wireguard-go from 4.86 to 6.59.

**IPsec** (RHEL 9.4, libreswan, AES-GCM, no NIC offload, Xeon Gold 5420+, E810 100 Gb): about 6 Gbit/s for one tunnel; 14 tunnels "around 50 Gbit/s" using 13.54 sender and 17.77 receiver cores ([Red Hat](https://www.redhat.com/en/blog/ipsec-performance-red-hat-enterprise-linux-9-performance-analysis-aes-gcm)). Cilium's benchmark (Ryzen 3950X, kernel 5.10) found WireGuard reached higher peak throughput, while IPsec was more CPU-efficient at 10 Gbit/s and better on request/response ([Cilium benchmark](https://docs.cilium.io/en/stable/operations/performance/benchmark/)). Its exact numbers are in charts not read here. A user reports about 58 Gbit/s with ConnectX-6 Dx IPsec packet offload ([NVIDIA forum](https://forums.developer.nvidia.com/t/cx6-dx-crypto-enable-card-ipsec-full-offload-performance/376821) (search)). WireGuard has no NIC crypto offload; its own benchmark page calls its numbers "old, crusty, and not super well conducted" ([performance](https://www.wireguard.com/performance/)).

Inference for bulk traffic: a live move of a 64 GiB microVM at 10 Gbit/s takes at least about 55 s of copy time before dirty-page rounds. Portable-volume replication runs constantly. Both share node CPU with workloads, so the encryption cost is paid in the resource the scheduler is packing. On 25 Gb and faster links, offloaded AES-GCM (IPsec, or kTLS in the replication protocol) is the only option that does not grow with throughput.

**Mesh scale:**

- Full mesh state is N−1 peers per node and N(N−1)/2 pairs: 1,000 nodes gives 499,500 pairs; 5,000 gives about 12.5 million.
- The kernel handles many peers. A 2021 patch cut per-peer allocation "from 18,688 bytes to 1,856 bytes", citing deployments "approaching 400,000 peers" on one machine ([kernel patch](https://lore.kernel.org/all/20210604151738.220232-6-Jason@zx2c4.com/) (search)). Inference: the limit is churn, not kernel memory. Every join, leave, NAT rebinding and per-instance route change fans out to N peers.
- ADR 0018's PSKs rotated hourly: 1,000 nodes is about 139 keys per second from the control plane; 5,000 nodes is about 3,470 per second (Inference, arithmetic).
- **On-demand tunnels exist in production.** Tailscale removes a peer from the WireGuard config after 5 minutes idle (`LazyWG`, now a build option "for memory-constrained devices with large netmaps") ([search](https://pkg.go.dev/tailscale.com/wgengine@v1.106.4)). NetBird's lazy connections default to a 15-minute idle threshold. The triggering packet is delivered since v0.74.0. During a Signal outage "new connections can't open", and lazy mode closes only when both ends are lazy ([NetBird lazy connections](https://docs.netbird.io/manage/peers/lazy-connection)). Inference: on-demand tunnels need a rendezvous when a connection starts, which conflicts with "keeps working" on a cut-off node unless endpoints and keys are cached locally.
- **Control-server scale.** Headscale "can likely handle 100s of devices (maybe more)" and "will start to struggle" when many nodes change often ([Headscale FAQ](https://headscale.net/stable/about/faq/)). Nebula ran Slack's overlay of "over 50,000 production hosts" as of December 2021, with a CA and lighthouses rather than a coordination server ([Nebula docs](https://nebula.defined.net/docs/)). KubeSpan documents no size limit (search above).

**Post-quantum on WireGuard, how others do it:**

| System | Mechanism | Central state | During control-plane outage |
|---|---|---|---|
| ADR 0018 | Control plane issues per-pair ML-KEM-derived PSK | N²/2 keys | Rotation stops; new pairs get no key |
| NetBird | Peers exchange hybrid X25519 + ML-KEM-1024 through Signal, then "at every WireGuard rekey (about every two minutes)" over the tunnel; HKDF into the PSK; strict mode: "No traffic flows until the post-quantum key is in place" ([NetBird PQ](https://docs.netbird.io/how-to/enable-post-quantum-cryptography)) | None | Existing pairs keep rotating |
| Rosenpass | Separate PQ key exchange feeding the PSK; NetBird now calls its Rosenpass support "deprecated" ([Rosenpass](https://rosenpass.eu/), NetBird page) | None | Same |
| Tailscale v1.106 | "the handshake adds an ephemeral ML-KEM-768 key agreement step" in its wireguard-go fork; falls back to classic with older peers ([PQC key exchange](https://tailscale.com/blog/pqc-key-exchange)) | None | Same |
| WireGuard itself | Optional PSK "mixed into the public key cryptography", for "say, post-quantum resistance" ([protocol](https://www.wireguard.com/protocol/)) | — | — |

Inference: each node publishing an ML-KEM-1024 encapsulation key beside its WireGuard public key is N items of state, like the WireGuard keys themselves. Pairs then derive PSKs between themselves, as NetBird does, and the control plane leaves the key schedule. Tailscale's approach needs a modified handshake, so it rules out kernel WireGuard.

## 5. Decisions to make

1. **What the networking goal promises.**
   Options: (a) keep "no overlay, no proxy layer"; (b) reword to "one encrypted encapsulation between nodes, no CNI, no virtual-IP proxy, L7 processing on the node only where a feature needs it".
   Recommendation: (b). The current wording is contradicted by the mesh itself and by four features.

2. **Where L7 runs.**
   Options: (a) a shared per-node proxy, as in Cilium; (b) L4 on the node in eBPF, with L7 only at the gateway; (c) a per-tenant or per-workload L7 component (Istio waypoints, or a platform proxy inside the microVM); (d) the node does L4 and wake, and L7 is opt-in per declared dependency, using (c).
   Trade-offs: (a) is cheapest but puts every tenant's plaintext in one process; (b) loses request metrics for east-west traffic, and with it the "request rate" signal; (c) costs memory per workload.
   Recommendation: (d). Wake, concurrency and L4 policy need no proxy. Request metrics and traces become a property of a declared dependency, and the docs stop promising them "for every instance" without one.

3. **How workload identity is enforced.**
   Options: (a) node keys plus a per-instance address table checked at the receiver; (b) per-workload certificates on every connection (ztunnel style); (c) both: (a) inside the cluster, and short-lived per-workload credentials, issued only to the node an instance is placed on, for L7, buckets, the gateway and peering.
   Recommendation: (c). State the rule Istio states: a node can obtain credentials and addresses only for instances placed on it.

4. **A threat model and node trust tiers.**
   Options: (a) all nodes equal; (b) tiers (managed and hardware-keyed, managed, self-managed, spot) that placement policy can require per tenant, with the default excluding spot and self-managed nodes from tenants that do not opt in.
   Recommendation: (b), written as an ADR with the attacker table above. Pair it with need-to-know peering: a node learns only the peers its placements require.

5. **Transport protocol.**
   Options: (a) WireGuard only; (b) IPsec only (ESP via the kernel, keyed by the node agent over the PQ TLS channel as Cloudflare's appliance does, or by IKEv2 with RFC 9370); (c) WireGuard for the mesh, and an ESP or kTLS path for bulk traffic between nodes with offload-capable NICs.
   Trade-offs: (a) is simplest and has proven NAT traversal, but conflicts with the AES and P-384 baseline and has no offload; (b) matches ADR 0018 exactly and offloads, but strongSwan is a C daemon in a one-process image, and ESP NAT traversal is less proven in meshes.
   Recommendation: (a) for the first build, and record the conflict with ADR 0018 honestly. Measure live moves and replication before choosing (c).

6. **Post-quantum keys for the mesh.**
   Options: (a) ADR 0018 as written, control-plane per-pair PSKs; (b) per-node ML-KEM-1024 keys published like WireGuard keys, with pairwise hybrid (P-384 + ML-KEM-1024) exchange between nodes and the result fed into the PSK at each rekey (NetBird's model on ADR 0018's algorithms); (c) a modified handshake (Tailscale), which means userspace WireGuard.
   Recommendation: (b), and amend ADR 0018. It removes the N² central state and keeps rotation going while cut off. Strict mode should be the default for managed nodes.

7. **Mesh topology.**
   Options: (a) full mesh; (b) need-to-know peers, with lazy tunnels and locally cached endpoints and keys; (c) a hierarchy of site relays.
   Recommendation: (b), with relays only for NAT cases (DERP-like, blind forwarding). Cache endpoints and keys on the node so that a cut-off node can still open tunnels to known peers. This answers open question 691 without a hierarchy.

8. **Addresses and moves.**
   Options: (a) the address contains the node (Fly), so it changes on a move; (b) the address is per instance, follows live moves, and is pushed as a route; (c) (b) plus tenant bits in the prefix for kernel-level tenant checks.
   Recommendation: (b), because live moves must keep connections. Decide (c) together with how offers across tenants are enforced. On ULA versus a global prefix: ULA by default (Fly and KubeSpan both use it), global as a per-cluster option.

9. **IPv4 for workloads.**
   Options: (a) NAT64/DNS64 at the edge, with 464XLAT opt-in (current design); (b) EKS style, where every instance gets a non-routable IPv4 address SNATed by its node for outbound only, on by default, with NAT64 only for nodes without IPv4; (c) dual-stack inside the cluster.
   Recommendation: (b). GitHub and GHCR have no IPv6 today, DNS64 breaks DNSSEC validation, and literals need a CLAT anyway. The cluster network stays IPv6-only; only egress gets IPv4.

10. **Cross-cluster peering.**
    Options: (a) a mesh between clusters' nodes with address-based identity; (b) traffic through each side's gateway, presenting per-workload credentials signed by the origin cluster's authority.
    Recommendation: (b). Neither Cilium's mutual authentication nor its ztunnel supports Cluster Mesh, and address-based identity cannot cross a trust boundary.

11. **What "Members" means at the gateway.**
    Options: (a) any machine on the mesh; (b) people authenticate as users through the gateway, and only nodes are mesh peers.
    Recommendation: (b), so that letting a laptop join as a spot node and letting a person reach a private route are separate grants.

## Not verified

- Whether Tailscale's coordination server sends each device only the peers its policy allows.
- Whether Go's standard library offers `SecP384r1MLKEM1024` in `crypto/tls` as of this date (ADR 0018 assumes it).
- Kernel IPsec packet-offload and WireGuard numbers on the same 25 or 100 Gb hardware; no head-to-head comparison was found.
- Cilium's exact WireGuard and IPsec numbers, which are in charts.
- KubeSpan or Talos behavior at hundreds or thousands of nodes, and Nebula's current largest deployment.
- Whether holding a SYN for a few hundred milliseconds of snapshot resume works across common client stacks (the first SYN retransmit is typically about 1 s; this was not checked).
- How Cilium's kube-proxy replacement balances connections (socket-level rewrite at `connect()`).
- Pure-Go IKEv2 or ESP keying implementations suitable for the node agent.
- GitHub's IPv6 status beyond the DNS lookups above; it may differ by region or change.
