# The crypto baseline in December 2026

Compiled on 2026-12-07. This file backs [ADR 0018](../adr/0018-p384-and-ml-kem-1024-crypto-baseline.md), which sets one algorithm baseline for the whole system: hybrid P-384 with ML-KEM-1024 for key exchange, ECDSA P-384 for signatures until ML-DSA-87, AES-256-GCM and SHA-384. The question is whether the facts the ADR relies on hold, as of the first week of December 2026, when several statements about elliptic-curve security appeared within a few days. Terms follow [CONTEXT.md](../../CONTEXT.md).

Sourcing: a plain link was opened on that date and the claim was checked against its text. A link marked "(search)" was not opened; the claim rests on what the search result showed for that page. Where a claim comes from a secondary article that was opened, the article is the link and the claim is marked "as reported". Statements marked "Inference" are this file's reading, not something a source says. Anything else is under "Not verified".

## CNSA 2.0 and the NSA advisory

- **The advisory.** "Immediate Actions to Push Toward Post-Quantum", identifier PP-26-4956, version 1.0, issued for national security systems, the Department of War and the defense industrial base, as reported by [PQC Handbook](https://pqchandbook.com/news/2026/nsa-immediate-actions/). It asks owners, operators and vendors to "immediately accelerate" the move to post-quantum cryptography and cites recent discoveries affecting some cryptography in use without naming them. Its six actions are: inventory cryptography, move TLS to 1.3 with post-quantum settings, stand up post-quantum certificate authorities and roots of trust, replace certificates and re-sign software and firmware, update products, and triage systems that cannot be upgraded.
- **Deadlines.** Unchanged, as reported by the same article: CNSA 2.0 required in new acquisitions from 2027, equipment that cannot support it phased out by the end of 2030, CNSA 2.0 in use by the end of 2031. A search summary of other coverage agrees that the advisory restates existing milestones rather than setting new ones ([Encryption Consulting](https://www.encryptionconsulting.com/nsa-pqc-advisory-cnsa-2-0-2027-deadline/) (search)).
- **Algorithms.** ML-KEM-1024 and ML-DSA-87 for general use, LMS or XMSS for firmware and software signing. For hybrid TLS key exchange the advisory points to a TLS hybrid RFC in which `SecP384r1MLKEM1024` is the only group that pairs ML-KEM-1024 with P-384. As an interim option it allows CNSA 1.0 algorithms, including P-384 and RSA of at least 3072 bits. All as reported by [PQC Handbook](https://pqchandbook.com/news/2026/nsa-immediate-actions/).
- **The joint statement.** NSA, ONCD and CISA said American AI companies disclosed discoveries affecting some cryptography in use, and assessed "no immediate and widespread threat", as reported by [PostQuantum.com](https://postquantum.com/post-quantum/is-p256-broken/).

## NIST IR 8547

- **Final, October 2026.** The [published report](https://nvlpubs.nist.gov/nistpubs/ir/2026/NIST.IR.8547.pdf) is dated October 2026 and titled "Transition to Post-Quantum Cryptography Standards". NIST will "deprecate quantum-vulnerable public-key cryptography after 2030 and disallow its use under NIST standards and guidelines after 2035". The tables apply that to ECDSA, EdDSA and RSA signatures and to finite-field and elliptic-curve Diffie-Hellman and RSA key establishment, at every security strength listed.
- **Earlier federal deadlines.** The same report cites an OMB memorandum requiring the most sensitive federal systems to use post-quantum key establishment by 31 December 2030 and post-quantum signatures by 31 December 2031.
- **Symmetric algorithms.** Approved symmetric primitives with at least 128 bits of classical security are "believed to meet the requirements of at least Category 1"; those at 112 bits are disallowed in 2030. AES-256 and SHA-384, which the baseline uses, are not affected.
- **A faster schedule is coming.** [NIST's statement of 3 December 2026](https://www.nist.gov/pqc/nist-statement-implications-recent-research-cryptographic-security) says it "will soon release a revised and more aggressive deprecation timeline". No dates were given. Inference: the 2030 and 2035 dates in ADR 0018 are the current ones and are likelier to move earlier than later.

## Reports that 256-bit curves are weaker than assumed

- **What is on the record.** Officials confirm a classical discovery affecting algorithms in current use and do not name the algorithms. The NCSC's Ollie Whitehouse said the discovery is new and valid, that there is no immediate threat, and that he expects the capability to stay with national security agencies, as reported by [PostQuantum.com](https://postquantum.com/post-quantum/is-p256-broken/). France's ANSSI and other national bodies issued statements without changing any deadline, as reported by the same article.
- **What is not.** That the discovery concerns P-256 rests on a source quoted secondhand by Bruce Schneier. That it extends to Curve25519 rests on one anonymous source and on commentators' readings of the NSA advisory. All as reported by [PostQuantum.com](https://postquantum.com/post-quantum/is-p256-broken/), which classes both as unconfirmed. [int08h](https://www.int08h.com/post/how-cooked-are-your-keys/) (4 December, updated 6 December) agrees that P-256 is "the only curve named consistently so far", that "no public paper spells out what's happening to P-256", and treats Curve25519 as a hypothetical worst case. Neither claims P-384 or RSA is affected.
- **Chrome.** [Chrome's post of 3 December 2026](https://blog.google/security/keeping-https-connections-safe-in-chrome/): "As of March 15, 2027, Chrome intends to stop trusting Certification Authority (CA) keys using ECDSA P-256 (secp256r1)." Server keys are not covered by that date, and the post "strongly encourage[s]" operators to move their own keys off P-256 as well. Edge plans the same date and Firefox set none but will prefer P-384 over X25519 and P-256 when a server lacks the hybrid key exchange, as reported by [PostQuantum.com](https://postquantum.com/post-quantum/is-p256-broken/).
- **Let's Encrypt.** [Its post of 3 December 2026](https://letsencrypt.org/2026/12/03/crypto-algorithms): its ECDSA roots and intermediates already use 384-bit keys, and "we recommend that all ACME clients requesting ECDSA certificates default to requesting 384 bit certificates", and RSA clients 3072 bits. It targets general availability of Merkle Tree Certificates, which carry post-quantum signatures, in early February 2027.

## Lattice results and ML-KEM and ML-DSA

- **The lattice paper.** Anthropic published a quantum attack on lattice problems on 30 November 2026, as reported by [PostQuantum.com](https://postquantum.com/post-quantum/is-p256-broken/), which also reports that NCSC, NIST, ANSSI and Singapore's CSA say it does not threaten ML-KEM or ML-DSA.
- **NIST.** [NIST's statement](https://www.nist.gov/pqc/nist-statement-implications-recent-research-cryptographic-security) says it "has assessed the recent research results reported by Anthropic" and "remains confident in the security of our post-quantum cryptography standards". It does not name ML-KEM or ML-DSA.
- **Inference.** The undisclosed discovery is described by officials as classical and about algorithms already in use, and the published lattice result is said not to reach the standards. A hybrid of P-384 with ML-KEM-1024 therefore has no half that any official body calls weakened.

## Go

- **Go 1.26.** The [release notes](https://go.dev/doc/go1.26): "The hybrid `SecP256r1MLKEM768` and `SecP384r1MLKEM1024` post-quantum key exchanges are now enabled by default." `crypto/mlkem` already provides ML-KEM-1024 (the notes add an `Encapsulator` method on `DecapsulationKey1024`). There is no `crypto/mldsa`.
- **Go 1.27 (draft notes).** The [draft release notes](https://go.googlesource.com/website/+show/refs/heads/master/_content/doc/go1.27.md) add "the new crypto/mldsa package", ML-DSA signatures in TLS 1.3 (`MLDSA44`, `MLDSA65`, `MLDSA87`), and a pure, non-hybrid `MLKEM1024` key exchange in TLS that can be enabled through `Config.CurvePreferences`. The ML-KEM-1024 primitive itself is not new in 1.27; only its use as a TLS key exchange on its own is.

## WireGuard

- **No upstream post-quantum key exchange.** NetBird's [article of 3 December 2026](https://netbird.io/knowledge-hub/post-quantum-key-exchange-ml-kem): "WireGuard by itself doesn't use post-quantum cryptography for key exchange."
- **The preshared-key approach.** NetBird runs a hybrid X25519 and ML-KEM-1024 exchange per peer pair, passes both secrets through HKDF-SHA256 and puts the result in WireGuard's preshared-key slot, so the key holds while either half holds. It is an open pull request under external audit, to ship opt-in and experimental. This is the shape ADR 0018 takes for the mesh, with P-384 in place of X25519 and the exchange run directly between each pair of nodes ([ADR 0024](../adr/0024-mesh-transport.md)).

## What this means for ADR 0018

- Every fact the ADR states holds against these sources. Its description of the curve reports as unconfirmed is accurate for which curves are affected; that a classical discovery exists is on the record from the NCSC and the US agencies, and the ADR now says so.
- Inference: Chrome's decision affects only CA keys, but the reason it gives applies to any long-lived P-256 key, which supports P-384 for the internal certificate authority and for image signing.

## Not verified

- **The NSA advisory itself.** The [NSA press release](https://www.nsa.gov/Press-Room/Press-Releases-Statements/Press-Release-View/Article/4662430/nsa-advises-immediate-transition-to-post-quantum-cryptography-to-protect-nation/) and the advisory PDF on media.defense.gov both returned HTTP 403. Its identifier, algorithms, interim options, deadlines and the RFC it cites for hybrid TLS rest on PQC Handbook and on search summaries. Its date is given as 1 December by some coverage and 2 December by others; the PDF's path is dated 1 December.
- **The NSA, ONCD and CISA joint statement**, the NCSC statement, the ANSSI notice, and the Edge and Mozilla posts were not opened. They rest on PostQuantum.com's account.
- **Anthropic's lattice paper** was not found or read. Its date and the claim that it does not reach ML-KEM or ML-DSA rest on PostQuantum.com and on NIST's statement, which does not name the two standards.
- **The [i-scoop article](https://www.i-scoop.eu/post-quantum-cryptography-ai-alarm/)** (search) was not opened.
- **Whether `SecP384r1MLKEM1024` interoperates** between Go 1.26 and other TLS stacks (OpenSSL, BoringSSL, rustls) was not checked.
- **Go 1.27's final contents.** The notes are a draft; the release is not out.
