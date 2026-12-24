---
status: proposed
---

# The crypto baseline is P-384 with ML-KEM-1024, AES-256 and SHA-384

Every part of the system draws its algorithms from one baseline, apart from the few exceptions listed below. Key exchange is hybrid P-384 with ML-KEM-1024 (`SecP384r1MLKEM1024` in TLS 1.3, defined in [RFC 10024](https://www.rfc-editor.org/rfc/rfc10024.txt)). Signatures are ECDSA P-384 for now. Encryption is AES-256-GCM, and hashing in signatures is SHA-384. Traffic recorded today can be decrypted once a quantum computer exists, so key exchange must be post-quantum now; a signature only has to hold when it is checked, so signatures can move to ML-DSA-87 later without exposing old data. As of December 2026 there are also reports that 256-bit curves are weaker than assumed. The US agencies confirm discoveries that "impact the security of some cryptography currently in use", without naming the algorithms or saying whether the attack is classical, and no official source names P-256 or Curve25519. The NSA asks owners to inventory every elliptic curve other than P-384 and P-521, and EdDSA. Mozilla understands the advance to be classical, and says P-384 is not believed to be at immediate risk. Chrome and Edge stop trusting P-256 CA keys on 15 March 2027. NIST IR 8547 deprecates all quantum-vulnerable public-key algorithms after 2030, and NIST has announced a faster timeline ([research/crypto-baseline.md](../research/crypto-baseline.md); [research/evidence-audit.md](../research/evidence-audit.md), item 6). P-384 avoids the curves under suspicion, and the hybrid stays secure while either half holds.

## Decision

The baseline has these exceptions, and no others:

- **Public clients at the gateway.** They may negotiate X25519MLKEM768 and other common suites, because many clients lack the P-384 hybrid.
- **Servers outside that this project does not run:** a certificate authority, a DNS provider's interface, an identity provider, an image registry. Nobody here chooses what they offer. The control plane offers the first three what the gateway offers public clients, TLS 1.3 and 1.2, and takes certificates signed as the public web's are; the program that fetches images offers a registry its library's defaults.
- **WireGuard's own handshake and cipher.** The mesh starts on WireGuard, whose algorithms are fixed by the protocol ([ADR 0024](0024-mesh-transport.md)).
- **Passkeys.** WebAuthn authenticators mostly sign with ES256 (P-256), and the cluster accepts what authenticators offer.
- **TPM attestation and sealing keys.** They are usually RSA or P-256. They protect the node, not against a quantum attacker.
- **Token signatures from external OIDC providers.** They are usually RS256.
- **Data at rest at a backup target.** A volume's backups are encrypted by restic, with restic's own algorithms (AES-256 in counter mode with Poly1305-AES, keys wrapped under scrypt), under a key derived from the secrets root key ([ADR 0029](0029-secrets.md)). A format of the project's own could use this baseline, at the cost of a client for chunking and deduplication, a pruning tool, and backups no stock tool can read.

## Considered Options

- **Full CNSA 2.0 now (ML-KEM-1024, ML-DSA-87, LMS/XMSS).** Deferred for now. The libraries are ready: `rustls` 0.23.49 lists ML-DSA-44, 65 and 87 among the signatures it makes and checks on `aws-lc-rs`. But ML-DSA certificates are not issued on the public web, WireGuard cannot meet it, and the exceptions above stay classical whatever the cluster's own authority does. Moving there from this baseline is mostly a change of signature algorithm, and when the cluster makes it is open (below).
- **X25519MLKEM768 and Ed25519, the common web defaults.** Rejected for internal use: we control both ends of every internal connection, so nothing forces the smaller parameters, and the NSA's inventory list covers Curve25519 and EdDSA. Public clients at the gateway are an exception (above).
- **Classical only, migrate later.** Rejected: it leaves recorded traffic exposed.

## Consequences

- The internal certificate authority issues P-384 certificates and is built so the signature algorithm can change per cluster. The cluster authority signs only the control plane's own certificate.
  - Its key is derived from the secrets root key under a label that names the algorithm ("ECDSA P-384, 1"), so an ML-DSA-87 authority is a new label and a new pin, and a client accepts a list of pins so that a move can pin both.
  - The authority's own certificate is made again at each start and has no end (9999), since clients pin its key and not a date; as a critical constraint it vouches for `control-plane.nextgen.invalid` and no address, for any other program told to trust it.
  - The control plane's certificate lives 7 days, on a key held in memory only, and is made again at two thirds of that. Its start is the authority's own and not the hour it was made, so a machine that starts with its clock behind can still connect.
  - No session is resumed and no ticket given: each connection proves both ends anew ([ADR 0029](0029-secrets.md)).
- **Every internal endpoint offers one key exchange and one cipher suite.** TLS is `rustls` with `aws-lc-rs`, and only one crate of the project names them. An endpoint's provider is built with `SECP384R1MLKEM1024` as its only group and `TLS13_AES_256_GCM_SHA384` as its only suite, on TLS 1.3 alone, and it accepts only a P-384 chain signed with ECDSA and SHA-384. The group is not among the library's defaults, so an endpoint left at its defaults fails to connect rather than connecting on something weaker. Hashing, key derivation, sealing and signatures use the same `aws-lc-rs`. Cost: a C library in every program that speaks TLS.
- A node's proof binds to its TLS connection through RFC 9266's `tls-exporter`. TLS 1.3 makes that safe: it has no renegotiation, and the exporter depends on the whole handshake ([ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md)).
- The mesh starts on WireGuard, whose handshake and cipher are fixed by the protocol and do not match this baseline. Each pair of nodes opens a TLS 1.3 connection between themselves with this baseline's hybrid group, mutually authenticated by P-384 certificates for their node keys, and takes WireGuard's preshared key from the connection's exporter. Between Managed and Attested nodes, where the preshared key is mandatory, recorded mesh traffic therefore stays confidential even if Curve25519 is weakened. Authentication rests on the P-384 signatures until certificates move to ML-DSA-87, so a quantum attacker active during an exchange could pass as a node. On other nodes the preshared key is used by default, and whether it can be turned off there is open. The control plane holds no per-pair keys. Whether kernel IPsec keyed with exactly this baseline replaces WireGuard is open too. See [ADR 0024](0024-mesh-transport.md).
- Node images and artifacts are signed with ECDSA P-384 for now. This is the hardest signature to change once machines are deployed. When it moves to ML-DSA-87 or LMS, and whether before the cluster's certificates, is open (below).
- The TPM that seals secrets uses classical algorithms. It protects the node, not against a quantum attacker.
- Image digests stay `sha256`. The concerns are about public-key algorithms, not hashes.
- Conformance tests connect to every endpoint and fail if anything outside the baseline is negotiated or used to sign, unless the exception list above covers that endpoint and algorithm. A script tries every other group, suite and version against each endpoint.

## Open

- **When the cluster's own authority and artifact signing move to ML-DSA-87.** Forced: the TLS library has ML-DSA-87; the public web does not issue ML-DSA certificates; WireGuard, TPMs, passkeys and external OIDC tokens stay classical whatever the cluster chooses. Option A: ML-DSA-87 for internal certificates and for node images and artifacts from the start. Cost: larger certificates and handshakes on every internal connection (not measured here), every other verifier has to support ML-DSA, and the conformance test's signature rule changes with it. Option B: ML-DSA-87 or LMS for node images and artifacts first, because that signature is the hardest to change once machines are deployed, and P-384 certificates until a date the owner sets. Cost: two signature algorithms in use, and a second switch later for certificates. Option C: P-384 for both until NIST's revised timeline or a disclosure of the December 2026 discoveries forces a move. Cost: every deployed machine trusts a P-384 signing key that later has to be replaced on every node, and the internal authority relies on P-384 holding until then. The authority is P-384 today, which is option C for now; a move is a new pin on every node and tool.

## Not built yet

The control plane's port, the node link, sealing and the derived keys follow the baseline. Not built: the mesh's preshared key ([ADR 0024](0024-mesh-transport.md)); the control plane's members, whose link is plain TCP until M3 ([rewrite/PLAN.md](../../rewrite/PLAN.md), D1); signed images and artifacts; the TPM; passkeys; and backups.
