---
status: proposed
---

# The crypto baseline is P-384 with ML-KEM-1024, AES-256 and SHA-384

Every part of the system draws its algorithms from one baseline, apart from the few exceptions listed below. Key exchange is hybrid P-384 with ML-KEM-1024 (`SecP384r1MLKEM1024` in TLS 1.3). Signatures are ECDSA P-384 for now. Encryption is AES-256-GCM, and hashing in signatures is SHA-384. Traffic recorded today can be decrypted once a quantum computer exists, so key exchange must be post-quantum now; a signature only has to hold when it is checked, so signatures can move to ML-DSA-87 later without exposing old data. As of December 2026 there are also reports that 256-bit curves (P-256, possibly Curve25519) are weaker than assumed: officials confirm a classical discovery affecting algorithms in current use without naming them, and which curves it reaches is unconfirmed. Chrome plans to stop trusting P-256 CA keys in March 2027, and NIST IR 8547 deprecates all quantum-vulnerable public-key algorithms after 2030 ([research/crypto-baseline.md](../research/crypto-baseline.md)). P-384 avoids the suspect curves, and the hybrid stays secure while either half holds.

The baseline has these exceptions, and no others:

- **Public clients at the gateway.** They may negotiate X25519MLKEM768 and other common suites, because many clients lack the P-384 hybrid.
- **WireGuard's own handshake and cipher.** The mesh starts on WireGuard, whose algorithms are fixed by the protocol ([ADR 0024](0024-mesh-transport.md)).
- **Passkeys.** WebAuthn authenticators mostly sign with ES256 (P-256), and the cluster accepts what authenticators offer.
- **TPM attestation and sealing keys.** They are usually RSA or P-256. They protect the node, not against a quantum attacker.
- **Token signatures from external OIDC providers.** They are usually RS256.

## Considered Options

- **Full CNSA 2.0 now (ML-KEM-1024, ML-DSA-87, LMS/XMSS).** Deferred: ML-DSA is not yet public in Go's standard library, ML-DSA certificates are not issued on the public web, and WireGuard cannot meet it. Moving there from this baseline is mostly a change of signature algorithm.
- **X25519MLKEM768 and Ed25519, the common web defaults.** Rejected for internal use: we control both ends of every internal connection, so nothing forces the smaller parameters, and Curve25519 is among the curves under suspicion. Public clients at the gateway are an exception (above).
- **Classical only, migrate later.** Rejected: it leaves recorded traffic exposed.

## Consequences

- The internal certificate authority issues P-384 certificates and is built so the signature algorithm can change per cluster. ML-DSA-87 follows once Go's standard library exposes it publicly.
- The mesh starts on WireGuard, whose handshake and cipher are fixed by the protocol and do not match this baseline. Each node publishes an ML-KEM-1024 key beside its WireGuard key, and each pair of nodes runs a hybrid P-384 + ML-KEM-1024 exchange between themselves and feeds the result into WireGuard's preshared key, so mesh traffic stays confidential even if Curve25519 is weakened. The control plane holds no per-pair keys. The target transport is kernel IPsec keyed with exactly this baseline. See [ADR 0024](0024-mesh-transport.md).
- Node images and artifacts are signed with ECDSA P-384 for now, with ML-DSA-87 or LMS next. This is the hardest signature to change once machines are deployed, so it moves first.
- The TPM that seals secrets uses classical algorithms. It protects the node, not against a quantum attacker.
- Image digests stay `sha256`. The concerns are about public-key algorithms, not hashes.
- Conformance tests connect to every endpoint and fail if anything outside the baseline is negotiated or used to sign, unless the exception list above covers that endpoint and algorithm.
