---
status: proposed
---

# The crypto baseline is P-384 with ML-KEM-1024, AES-256 and SHA-384

Every part of the system draws its algorithms from one baseline, apart from the few exceptions listed below. Key exchange is hybrid P-384 with ML-KEM-1024 (`SecP384r1MLKEM1024` in TLS 1.3, defined in [RFC 10024](https://www.rfc-editor.org/rfc/rfc10024.txt)). Signatures are ECDSA P-384 for now. Encryption is AES-256-GCM, and hashing in signatures is SHA-384. Traffic recorded today can be decrypted once a quantum computer exists, so key exchange must be post-quantum now; a signature only has to hold when it is checked, so signatures can move to ML-DSA-87 later without exposing old data. As of December 2026 there are also reports that 256-bit curves are weaker than assumed. The US agencies confirm discoveries that "impact the security of some cryptography currently in use", without naming the algorithms or saying whether the attack is classical, and no official source names P-256 or Curve25519. The NSA asks owners to inventory every elliptic curve other than P-384 and P-521, and EdDSA. Mozilla understands the advance to be classical, and says P-384 is not believed to be at immediate risk. Chrome and Edge stop trusting P-256 CA keys on 15 March 2027. NIST IR 8547 deprecates all quantum-vulnerable public-key algorithms after 2030, and NIST has announced a faster timeline ([research/crypto-baseline.md](../research/crypto-baseline.md); [research/evidence-audit.md](../research/evidence-audit.md), item 6). P-384 avoids the curves under suspicion, and the hybrid stays secure while either half holds.

The baseline has these exceptions, and no others:

- **Public clients at the gateway.** They may negotiate X25519MLKEM768 and other common suites, because many clients lack the P-384 hybrid.
- **WireGuard's own handshake and cipher.** The mesh starts on WireGuard, whose algorithms are fixed by the protocol ([ADR 0024](0024-mesh-transport.md)).
- **Passkeys.** WebAuthn authenticators mostly sign with ES256 (P-256), and the cluster accepts what authenticators offer.
- **TPM attestation and sealing keys.** They are usually RSA or P-256. They protect the node, not against a quantum attacker.
- **Token signatures from external OIDC providers.** They are usually RS256.

## Considered Options

- **Full CNSA 2.0 now (ML-KEM-1024, ML-DSA-87, LMS/XMSS).** Deferred for now. Go's standard library has had ML-DSA since Go 1.27 (August 2026): `crypto/mldsa`, ML-DSA keys in `crypto/x509` for issuing certificates, requests and revocation lists and for verifying chains, and ML-DSA-87 signatures in TLS 1.3. But ML-DSA certificates are not issued on the public web, WireGuard cannot meet it, and the exceptions above stay classical whatever the cluster's own authority does. Moving there from this baseline is mostly a change of signature algorithm, and when the cluster makes it is open (below).
- **X25519MLKEM768 and Ed25519, the common web defaults.** Rejected for internal use: we control both ends of every internal connection, so nothing forces the smaller parameters, and the NSA's inventory list covers Curve25519 and EdDSA. Public clients at the gateway are an exception (above).
- **Classical only, migrate later.** Rejected: it leaves recorded traffic exposed.

## Consequences

- The internal certificate authority issues P-384 certificates and is built so the signature algorithm can change per cluster. Go's standard library can issue and verify ML-DSA-87 certificates, so nothing in the code waits on it.
- Go's TLS prefers X25519MLKEM768 by default and ignores the order of `CurvePreferences`. Every internal endpoint therefore sets `CurvePreferences` to exactly `[SecP384r1MLKEM1024]`, and restricts its signature schemes the same way ([research/evidence-audit.md](../research/evidence-audit.md), item 6).
- The mesh starts on WireGuard, whose handshake and cipher are fixed by the protocol and do not match this baseline. Each node publishes a static ML-KEM-1024 key and a static P-384 key beside its WireGuard key. Each pair of nodes runs a hybrid P-384 + ML-KEM-1024 exchange between themselves, authenticated by those keys, with an ephemeral ML-KEM-1024 key in every exchange, and feeds the result into WireGuard's preshared key. Between Managed and Attested nodes, where the exchange is mandatory, mesh traffic therefore stays confidential, and each pair stays authenticated, even if Curve25519 is weakened ([research/spike-network.md](../research/spike-network.md)). On other nodes the exchange runs by default, and whether it can be turned off there is open. The control plane holds no per-pair keys. Whether kernel IPsec keyed with exactly this baseline replaces WireGuard is open too. See [ADR 0024](0024-mesh-transport.md).
- Node images and artifacts are signed with ECDSA P-384 for now. This is the hardest signature to change once machines are deployed. When it moves to ML-DSA-87 or LMS, and whether before the cluster's certificates, is open (below).
- The TPM that seals secrets uses classical algorithms. It protects the node, not against a quantum attacker.
- Image digests stay `sha256`. The concerns are about public-key algorithms, not hashes.
- Conformance tests connect to every endpoint and fail if anything outside the baseline is negotiated or used to sign, unless the exception list above covers that endpoint and algorithm. A Go endpoint left at its defaults fails them.

## Open

- **When the cluster's own authority and artifact signing move to ML-DSA-87.** Forced: Go issues and verifies ML-DSA-87 certificates and TLS 1.3 signatures; the public web does not issue ML-DSA certificates; WireGuard, TPMs, passkeys and external OIDC tokens stay classical whatever the cluster chooses. Option A: ML-DSA-87 for internal certificates and for node images and artifacts from the first build. Cost: larger certificates and handshakes on every internal connection (not measured here), every verifier outside Go has to support ML-DSA, and the conformance test's signature rule changes with it. Option B: ML-DSA-87 or LMS for node images and artifacts first, because that signature is the hardest to change once machines are deployed, and P-384 certificates until a date the owner sets. Cost: two signature algorithms in use, and a second switch later for certificates. Option C: P-384 for both until NIST's revised timeline or a disclosure of the December 2026 discoveries forces a move. Cost: every deployed machine trusts a P-384 signing key that later has to be replaced on every node, and the internal authority relies on P-384 holding until then.
