# Network spike: a need-to-know WireGuard mesh, a hybrid preshared key, and the node's own rules

Spike run on the night of 2026-12-07 to 2026-12-08. Tests [ADR 0023](../adr/0023-networking.md) (networking), [ADR 0024](../adr/0024-mesh-transport.md) (mesh transport) and [ADR 0018](../adr/0018-p384-and-ml-kem-1024-crypto-baseline.md) (crypto baseline), against [networking.md](networking.md). Code: `experiments/network-spike/`.

## Verdict

(Written last.)

## The questions

1. Need-to-know mesh over an IPv4 underlay, peers added on demand, instance addresses as /128s. Does WireGuard's AllowedIPs give the receiver-side source check for free? Show a spoofed source dropped.
2. Hybrid P-384 + ML-KEM-1024 exchange in Go's standard library between two node agents, installed as the WireGuard preshared key, rotated without dropping traffic. Sizes, time per exchange, and what authenticates it.
3. An address that follows a move: time until every peer sends to the new node, what a stale peer does, what happens to an open TCP connection.
4. Declared dependencies as the only reachability: per-instance allow lists on the node, and a node-local resolver that answers only declared dependencies.
5. IPv4 at the edges: SNAT from a node-local IPv4 address; an IPv4 alias per declared dependency, translated on the node.
6. Throughput, indicative: WireGuard against kernel IPsec (ESP, AES-256-GCM), same pods, same MTU, iperf3, 1 and 4 streams.
7. If time allows: load balancing across two instances by translating a per-dependency address on the node.

## The setup

- **Hardware.** The cluster node: a 24-vCPU amd64 VM (Hyper-V guest) on a Ryzen 9 5900XT with NVMe. Linux 6.18.58 (Talos), Kubernetes 1.37, Cilium as the cluster's CNI. The CPU has `aes vaes vpclmulqdq avx2`. All "nodes" below are pods on this one machine, so every latency here is a same-host latency.
- **Pods.** Image `alpine:3.22` with `iproute2`, `wireguard-tools` 1.0.20250521, `nftables` 1.1.3, `iperf3` 3.19.1, `tcpdump`, `bind-tools`, `socat`, `curl`. Each pod adds only `NET_ADMIN` to the default capabilities, with the `RuntimeDefault` seccomp profile; no privileged pods, no `SYS_ADMIN`, no host network, no modules, no eBPF. Requests 50m CPU / 64 MiB, limits 500m / 512 MiB.
- **Agent.** One Go 1.26.5 binary (`agent/`), built `GOOS=linux GOARCH=amd64 CGO_ENABLED=0` and copied into the pods. It uses `crypto/mlkem`, `crypto/ecdh`, `crypto/hkdf` and `crypto/sha512` from the standard library and `golang.zx2c4.com/wireguard/wgctrl` for WireGuard.
- **Topology.** Four pods `net-n1`..`net-n4`; each pod's network namespace stands for one node. The pod network (IPv4) is the underlay. The cluster prefix `P` is a random ULA /48 made when `scripts/up.sh` first runs. Node agent `i` has `P::i/128` on `wg0`; its two instances are `P:1::i1/128` and `P:1::i2/128` on a `dummy` link `inst0`, with IPv4 `100.64.i.11` and `100.64.i.12`. Every node routes `P::/48` into `wg0`.
- **Need-to-know peers.** Only four pairs: n1-n2, n1-n3, n2-n4, n3-n4 (n1 and n4 are not peers, nor are n2 and n3). Each peer's AllowedIPs are its node address plus the instance /128s this node needs from it.
- **Why instances are addresses on a dummy link.** A pod with only `NET_ADMIN` cannot create a network namespace (`unshare -n` and `ip netns add` fail with EPERM) and cannot forward IPv6 (`/proc/sys` is read-only, `forwarding=0`). So an instance here is a /128 on the node's own namespace with a process bound to it, not a namespace behind a veth. Two consequences: allow lists hook `output` and `input`, not `forward`; and two instances on one node could use each other's addresses, which a real node prevents by tying identity to the instance's own interface. Both are listed under "Needs a real node or VM".
- **MTU.** The pod's `eth0` has MTU 1370, but the CNI installs the default route with `mtu 1320`. See "MTU over a small underlay" below.

## Results

### Q1: the receiver-side source check

`scripts/q1-spoof.sh`. n1 adds `P:1::31` (an instance placed on n3) to its own `inst0` and sends 100 pings from it to `P:1::21` on n2, 10 ms apart. Then a control run of 100 pings from n1's own instance `P:1::11`. Counters are n2's `ip -s -s link show wg0`; the capture is `tcpdump -ni wg0` on n2 for the whole run.

| Run | Replies | n2 wg0 RX packets | n2 wg0 RX errors / frame | Seen by tcpdump on n2's wg0 |
|---|---|---|---|---|
| Spoofed source `P:1::31`, from n1 | 0 / 100 | +0 | +100 / +100 | 0 |
| Control, source `P:1::11` | 100 / 100 | +100 | +0 / +0 | 100 requests, 100 replies |

The run was done twice; both times the errors rose by exactly 100. WireGuard decrypts the packet, finds its inner source is not in the sending peer's AllowedIPs, and drops it before the stack sees it, counting it as a frame error. **The receiver-side source check comes for free**, as ADR 0023 assumes: a node can send only from addresses its peers have been told it holds.

The route side: pinging `P:1::99`, which is in no peer's AllowedIPs, fails at the sender at once with `Destination unreachable: Address unreachable` (WireGuard answers with ICMPv6 because no peer owns the destination). Nothing leaves the node.

Adding a peer on demand: n1 and n4 were not peers. After `wg set wg0 peer ... endpoint ... allowed-ips ...` on both sides, the first ping's round trip, which includes WireGuard's handshake, was 0.86, 7.15, 0.73, 0.76 and 0.75 ms over five cold adds (same host, so the network adds almost nothing; the handshake costs well under a millisecond of CPU).

### MTU over a small underlay

The pod network is itself an encapsulation: `eth0` has MTU 1370 and the CNI's default route carries `mtu 1320`. WireGuard over an IPv4 underlay adds 60 bytes (20 IPv4 + 8 UDP + 32 WireGuard), so on the default route `wg0` could have at most **1260 bytes, below IPv6's minimum of 1280**. Linux then refuses IPv6 on the link outright: `ip -6 addr add` on a WireGuard link with MTU 1260 fails with `RTNETLINK answers: Invalid argument`; at 1280 it works. The underlay path really carries 1320 bytes on the default route (`ping -M do -s 1292` passes, 1293 fails) and 1370 with a per-peer route (`ip route add <peer>/32 via <gw> dev eth0 mtu 1370`). With those routes `wg0` runs at 1310, and `ping -M do -s 1262` (a 1310-byte IPv6 packet) passes between instances while 1263 fails.

So the design's claim that the mesh "runs over any underlay" has a floor: the underlay must carry at least 1340 bytes of IPv4 (1360 over an IPv6 underlay) for the inner IPv6 network to exist at all. An underlay that is itself a tunnel (a VPN, PPPoE plus a provider tunnel, a cloud overlay, or a nested cluster like this one) can fall below it. Below the floor there is no fallback in WireGuard: the agent would have to refuse the peer, or use a different underlay route, and say why.

### Q2: the hybrid preshared key

**Construction (built as ADR 0024 describes).** Each node has a static ML-KEM-1024 key pair and a static P-384 key pair beside its WireGuard key. The public halves are "published" by `scripts/keys.sh` into a ConfigMap `net-pubkeys` and a file `/tmp/peers.json` in each pod, standing in for the control plane; that is state per node, not per pair. The exchange runs over TCP on the underlay (port 7000 on the pod IP), outside the tunnel. Code: `agent/keyx.go`.

```
msg1 I->R: version, flags, counter(8), WireGuard key of I (32), eI = ephemeral P-384 (97), ctR = Encaps(static ML-KEM key of R) (1568)
msg2 R->I: eR = ephemeral P-384 (97), ctI = Encaps(static ML-KEM key of I) (1568), tagR (48)
msg3 I->R: tagI (48)

ikm  = ECDH(eI,eR) || ECDH(eI, static R) || ECDH(static I, eR) || ssR || ssI
T    = SHA-384("mesh-psk v1" || pubs of I || pubs of R || msg1 || msg2 without its tag)    (pubs = WireGuard, ML-KEM, P-384 keys)
prk  = HKDF-Extract(SHA-384, ikm, salt = T)
psk  = HKDF-Expand(prk, "mesh-psk v1 psk", 32)       kc = HKDF-Expand(prk, "mesh-psk v1 confirm", 48)
tagR = HMAC-SHA-384(kc, "R" || T)     tagI = HMAC-SHA-384(kc, "I" || T)
```

The initiator checks `tagR`, installs the PSK, then sends `tagI`; the responder installs only after `tagI` checks. So a node never installs a key its peer has not derived, and a replayed or forged `msg1` costs the responder one exchange's CPU but changes nothing. An optional flag `-pfs` adds an ephemeral ML-KEM-1024 key from the initiator (another 1568 bytes each way); see "forward secrecy" below.

**What authenticates what.**

- The published keys are authenticated by the control plane, which is the trust root for them exactly as it already is for WireGuard keys. A control plane that publishes a false key can stand in the middle; nothing in the exchange can detect that.
- In the exchange, each node is authenticated to the other twice, independently: by its static P-384 key (only R can compute `ECDH(eI, static R)`, only I can compute `ECDH(static I, eR)`) and by its static ML-KEM key (only R can decapsulate `ctR`, only I can decapsulate `ctI`). Both are implicit, and the confirmation tags make them explicit before either side installs. There are no signatures.
- The transcript binds both nodes' WireGuard keys, so the PSK is only ever valid for that WireGuard pair.
- After the PSK is in, every WireGuard handshake is authenticated by Curve25519 **and** the PSK: WireGuard mixes the PSK into the response, so a party without it cannot complete a handshake or derive session keys.

**What an attacker who breaks one primitive can do.**

| Attacker breaks | Exchange | PSK | Mesh traffic |
|---|---|---|---|
| Curve25519 only | untouched (no Curve25519 in it) | secret | Reads WireGuard's initiation (identity, timestamp) but cannot complete a handshake or derive session keys without the PSK: confidential and authentic. Can cause handshakes to fail (denial of service). |
| P-384 only | computes the three ECDH values | still secret (`ssR`, `ssI` need the ML-KEM secret keys) | confidential; cannot impersonate (cannot decapsulate) |
| ML-KEM-1024 only | learns `ssR`, `ssI` | still secret (the ECDH values need P-384) | confidential; cannot impersonate (no P-384 static key) |
| P-384 and Curve25519 (a quantum computer that leaves ML-KEM standing) | ECDH values known | secret while ML-KEM holds | confidential; this is the case the design exists for |
| ML-KEM and P-384 | everything | known | protected only by Curve25519 |

**Forward secrecy.** With static ML-KEM keys only, an attacker who records traffic, later steals both nodes' static keys, and can break P-384 (a quantum computer) recovers every past PSK: `ssR` and `ssI` come from the stolen keys, and the ephemeral ECDH falls to the quantum computer. Rosenpass avoids this with an ephemeral KEM key per exchange. The `-pfs` variant does the same with an ephemeral ML-KEM-1024 key; its cost is measured below (about 0.2 ms more and 3.1 kB more per exchange).

**Sizes and time.** `agent keyx run -peer n2 -n 100 -q` from n1, the responder installing on each exchange. Time is from TCP connect to the confirmation sent, and includes installing the PSK on the initiator. Bytes are application bytes including 4-byte length framing, excluding TCP/IP headers.

| Variant | Initiator sends | Responder sends | Total p50 | Total p99 | Initiator CPU work p50 / p99 |
|---|---|---|---|---|---|
| Static keys (ADR 0024 as written) | 1,763 B | 1,717 B | 3.25 ms | 18.1 ms | 1.37 / 9.3 ms |
| Static keys, no install | 1,763 B | 1,717 B | 3.05 ms | 16.7 ms | 1.38 / 1.7 ms |
| Static + ephemeral ML-KEM (`-pfs`) | 3,331 B | 3,285 B | 3.49 ms | 23.6 ms | 1.55 / 17.5 ms |

The p99 tail is CPU throttling: each pod has a 500m limit, and the exchange arrives in bursts of 100. Installing the PSK through wgctrl took 15 to 90 µs (one outlier of 477 µs). The published record per node is about 2.3 kB (1,568 B ML-KEM key, 97 B P-384 key, 32 B WireGuard key, base64 in JSON); four nodes made a 9.4 kB ConfigMap.

Primitives, `go test -bench . -benchtime 2000x -cpu 1` (`agent/bench_test.go`). Pod column: inside a pod with a 500m CPU limit, so per-operation times are inflated by throttling. Laptop column: Apple M2, for reference.

| Operation | Pod (amd64, throttled) | Laptop (M2) |
|---|---|---|
| ML-KEM-1024 key generation | 131 µs | 78 µs |
| ML-KEM-1024 encapsulate | 103 µs | 62 µs |
| ML-KEM-1024 parse encapsulation key | 51 µs | 34 µs |
| ML-KEM-1024 decapsulate | 180 µs | 78 µs |
| P-384 key generation | 205 µs | 114 µs |
| P-384 ECDH | 660 µs | 358 µs |
| HKDF-SHA-384 | 3 µs | 3 µs |
| Whole exchange, both roles, one goroutine pair | 5.29 ms | 2.94 ms |
| Whole exchange with ephemeral ML-KEM | 5.74 ms | 3.12 ms |

Each side does three P-384 ECDHs, which dominate. Per pair and rotation this is a few milliseconds of CPU; a node with 100 peers rotating every two minutes spends well under 1% of one core.

**The PSK is really used** (`scripts/q2-proof.sh`, pair n1-n2, 20 pings each step):

| Step | Pings answered |
|---|---|
| 1. Exchange, both sides install, initiator re-adds the peer to force a handshake | 20 / 20 (both sides show the same PSK) |
| 2. n1 alone sets a random PSK, no new handshake | 20 / 20: the old session keeps running |
| 3. n1 re-adds peer n2 with that random PSK, forcing a handshake | 0 / 20; `latest-handshakes` shows 0 (no handshake ever completes) |
| 4. New exchange with re-add | 20 / 20 |

Step 2 matches the kernel: `set_peer` in `drivers/net/wireguard/netlink.c` only copies the new PSK into the handshake state; it does not expire the current session. A new PSK is used from the next handshake, which WireGuard starts about 120 s after the last one while traffic flows (REKEY_AFTER_TIME). The only ways to force one from outside are to remove and re-add the peer, or to change the interface's private key, which expires every peer's session.

**Comparison with Rosenpass and NetBird** (read from their sources on 2026-12-08: the Rosenpass whitepaper build of 2026-10-19 and repository; NetBird's documentation "enable post-quantum cryptography", its 2024 post on integrating Rosenpass, and its client code).

| | This spike (ADR 0024) | Rosenpass | NetBird today |
|---|---|---|---|
| Static keys | ML-KEM-1024 (1,568 B) + P-384 (97 B) per node | Classic McEliece 460896 (524,160 B public key) | none beyond WireGuard's |
| Ephemeral | P-384 both sides; ML-KEM-1024 optional (`-pfs`) | Kyber-512, moving to ML-KEM-512 (merged Oct 2026, not yet released) | X25519 + ML-KEM-1024 |
| Classical component inside the exchange | yes: three P-384 ECDHs | none; "authenticity is based on the security of Classic McEliece alone", and WireGuard supplies the classical half | X25519 |
| Authentication | static P-384 and static ML-KEM, both, plus confirmation tags | static McEliece only | the exchange rides NetBird's signalling, encrypted with the WireGuard keys; so authenticated by Curve25519 |
| Where it runs | underlay TCP, outside the tunnel | its own UDP socket on the underlay | inside the tunnel (the older Rosenpass integration also ran inside it) |
| Messages and bytes | 3 messages, 1,763 + 1,717 B | 3 messages (+ an ack), 1,092 + 1,132 + 176 B | in signalling offer/answer |
| Rotation | every 60 s in this spike | about every 2 min (responder 120 s, initiator 130 s); a key is overwritten with random bytes after 180 s | at each WireGuard rekey, about every 2 min |
| Getting the key used | measured below | plain `wg set ... preshared-key`; no forced handshake | the 2024 integration removed and re-added the peer after each new key; current code does a plain update and waits for WireGuard's own rekey, treating the next handshake as the confirmation |
| DoS protection | none (a forged msg1 costs one decapsulation and three ECDHs) | stateless responder ("biscuits") and cookies | n/a |

Where ADR 0024 differs: it is the only one of the three whose exchange is hybrid in itself and authenticated by keys other than Curve25519, so it still authenticates the pair if Curve25519 falls; NetBird's current design does not (its ML-KEM exchange is authenticated through the WireGuard keys). Rosenpass gets the same independence from WireGuard but only through McEliece, with half-megabyte public keys that the control plane would have to publish per node. Rosenpass also has things this spike lacks and the real agent needs: an ephemeral KEM for forward secrecy, a stateless responder against floods, retransmission, and a symbolic proof (ProVerif). NetBird's "strict" mode (no traffic until the key is in place) is what ADR 0024 requires on Managed and Attested nodes.

