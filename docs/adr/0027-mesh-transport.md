---
status: accepted
---

# The mesh runs on WireGuard first; the target is our own keying on kernel IPsec

The first build of the mesh uses WireGuard: it is in every Linux kernel, its NAT traversal is proven in production meshes, and its handshake has a formal analysis. It does not meet [ADR 0018](0018-p384-and-ml-kem-1024-crypto-baseline.md). Its cipher and curve are ChaCha20-Poly1305 and Curve25519, fixed by the protocol, and it has no NIC crypto offload, so a single stream tops out around 12 to 13 Gbit/s on a fast machine and every byte costs node CPU ([research/networking.md](../research/networking.md), section 4). Live moves and Portable volume replication are the bulk traffic that pays it. Post-quantum protection is added in the one place WireGuard allows: each node publishes an ML-KEM-1024 key beside its WireGuard key, and each peer pair runs a hybrid P-384 + ML-KEM-1024 exchange directly between the two nodes and feeds the result into WireGuard's preshared key, rotating every few minutes. This is NetBird's model on ADR 0018's algorithms. It is mandatory on Managed and Attested nodes ([ADR 0026](0026-threat-model-and-node-trust-tiers.md)), where no traffic flows between a pair until the key is in place. The target transport is the kernel's IPsec ESP, UDP-encapsulated for NAT traversal, with keys negotiated by the node agent over the post-quantum TLS channel using exactly ADR 0018's algorithms and installed into the kernel, as Cloudflare ships. The reason for the target is first the crypto baseline, which WireGuard can never meet because its algorithms are fixed, and second NIC offload as headroom for bulk traffic on 25 to 100 Gbit/s networks. It is not that IPsec is faster: without offload, WireGuard measured about twice IPsec AES-GCM's throughput per tunnel. A spike on throughput and NAT traversal decides when, or whether, the target replaces WireGuard; if WireGuard's CPU cost on moves and replication is acceptable and the doubts about Curve25519 stay unconfirmed, staying on WireGuard longer is a valid outcome.

## Considered Options

- **A new protocol with its own cryptographic design.** Rejected: it would have no formal analysis, unlike WireGuard's handshake, and this project should not design cryptography.
- **Per-pair preshared keys issued by the control plane** (ADR 0018 as first written). Rejected: the control plane holds state for every pair of nodes, and rotation stops when a node is cut off.
- **IKEv2 through strongSwan for the IPsec target.** Rejected: a C daemon in an image whose only userland is the node agent. The node agent negotiates keys itself.
- **A modified WireGuard handshake with ML-KEM, as Tailscale does.** Rejected: it needs userspace WireGuard and a fork of the protocol.
- **IPsec from the first build.** Rejected for now: ESP NAT traversal in a mesh is less proven, and the first build should not depend on it before the spike.

## Consequences

- WireGuard's own handshake stays on Curve25519. Recorded mesh traffic remains confidential while either Curve25519 or the hybrid exchange holds. WireGuard is not CNSA-compliant, and the docs say so.
- The control plane only publishes each node's WireGuard and ML-KEM keys, which is state per node, not per pair. Pairs keep rotating their keys while cut off from the control plane.
- On Self-managed and Personal device nodes the exchange runs by default. Whether it can be turned off there is not decided.
- Until the IPsec target ships, encryption of bulk traffic between nodes costs CPU in the resource the scheduler is packing, and the scheduler has to count it.
- The IPsec target needs a key exchange in Go in the node agent, rekeying, and ESP-in-UDP that works through the same NATs WireGuard does. The spike gates it: single-stream and multi-stream throughput against WireGuard on the same hardware, with and without NIC offload, and connection setup through common home and cloud NATs.
- [ADR 0018](0018-p384-and-ml-kem-1024-crypto-baseline.md) is amended: its WireGuard consequence now points here.
