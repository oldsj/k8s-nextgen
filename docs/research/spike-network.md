# Network spike: a need-to-know WireGuard mesh, a hybrid preshared key, and the node's own rules

Spike run on the night of 2026-12-07 to 2026-12-08. Tests [ADR 0023](../adr/0023-networking.md) (networking), [ADR 0024](../adr/0024-mesh-transport.md) (mesh transport) and [ADR 0018](../adr/0018-p384-and-ml-kem-1024-crypto-baseline.md) (crypto baseline), against [networking.md](networking.md). Code: `experiments/network-spike/`.

## Verdict

Run 00:09 to 04:52 US Eastern on 2026-12-08, in pods on one cluster node with only `NET_ADMIN`. Every number is same-host.

| Question | Result | Verdict |
|---|---|---|
| 1. Source check from AllowedIPs | 100 spoofed pings, 0 replies, receiver's frame errors +100, none reach the stack; sending to an unrouted address fails at the sender | **Holds**, for free |
| 2. Hybrid PSK | ADR 0024's version built: static ML-KEM-1024 + P-384 keys published per node, exchange over the underlay, 3.5 kB per exchange, 3.2 ms p50; PSK proven in use; rotation lossless only with an extra "installed" message and a forced handshake by the initiator | **Works**, with a procedure the ADR must state |
| 3. Address that moves | routes land in 1 to 2 ms per peer; probe gap 6 to 17 ms; a lagging peer black-holes silently and still accepts the old node's claim; open TCP is reset | **Works** for new connections; open connections need state to move |
| 4. Declared dependencies | allow list enforced at both ends, ingress alone still blocks; resolver answers only declaring instances; changes apply on the next packet | **Works** (by address; identity by interface untested) |
| 5. IPv4 at the edges | SNAT + declared IPv4 outbound: two rules; NAT46 impossible in nftables; userspace relay works and keeps the caller's IPv6 address | **SNAT works; alias needs a relay** (or eBPF) |
| 6. Throughput | WireGuard stuck at 0.49 Gbit/s with 3.5 uncharged cores; ESP-in-UDP 1.1 / 4.5 Gbit/s (1 / 4 streams) | **Not fair in pods; indicative only**; needs VMs |
| 7. Load balancing | 50/50 over 100 connections; caller's address kept; removing a target moves only new connections | **Works** |

Also: the pod network's MTU leaves `wg0` at 1,260 bytes on the default route, below IPv6's 1,280, where Linux refuses IPv6 outright; a mesh over a small-MTU underlay needs at least 1,340 bytes of IPv4 path.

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

The planner's simpler variant (the exchange inside an already-up tunnel, authenticated only by WireGuard's classical handshake) was not built: its cost is the same exchange over a different socket, and it lacks the property the supervisor asked for. The cost of the static keys over ephemeral-only is one ML-KEM encapsulation and decapsulation more per side and two extra P-384 ECDHs (the static-ephemeral pairs), which from the primitive costs below is about 0.86 ms per side on the laptop (an estimate from the benchmarks, not a separate run).

**Forward secrecy.** With static ML-KEM keys only, an attacker who records traffic, later steals both nodes' static keys, and can break P-384 (a quantum computer) recovers every past PSK: `ssR` and `ssI` come from the stolen keys, and the ephemeral ECDH falls to the quantum computer. Rosenpass avoids this with an ephemeral KEM key per exchange. The `-pfs` variant does the same with an ephemeral ML-KEM-1024 key; its cost is measured below (0.18 ms more on the laptop, 0.45 ms in a throttled pod, and 3,136 bytes more per exchange).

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

**Rotation under load** (`scripts/q2-rotate.sh`). One pair per run; the initiator runs an exchange every 60 s while `ping -i 0.01` (about 65 pings/s in practice: the pods are CPU-limited) and `iperf3 -b 50M` cross the tunnel. Every run starts from matching keys in use. "Handshakes" are WireGuard handshakes seen by the initiator (`wg show latest-handshakes`, sampled each second); "initiations" are 148-byte handshake initiations captured on the initiator's underlay.

| Scenario | Length, rotations | Pings lost | iperf3 retransmits | Handshakes / initiations | What happened |
|---|---|---|---|---|---|
| Both install at once, nothing forced | 20 min, 20 | 0 / 78,000 | 18 | 11 / 11, every 120 s | A new key is used at WireGuard's next rekey, 0 to 120 s after both sides install. Half the keys installed were never used: they were replaced before a rekey came. |
| Responder installs 5 s late | 20 min, 20 | 0 during rotations (469 at start-up, see below) | not captured | 10 / 12 | The rekeys (every 120 s) never fell inside the 5 s windows (60 s marks + 5 s), so nothing was exposed; the timed test below forces the overlap. |
| Responder never installs | 10 min, 10 | 24,542 / 36,053 (68%) | iperf3 failed | 0 new / 98 | First rekey at +120 s fails; WireGuard retries every 5 s and never completes; the old session carries traffic until +180 s (REJECT_AFTER_TIME), then **all traffic stops** and stays stopped. |
| Responder re-adds the peer after installing | 10 min, 10 | 8,925 / 37,373 (24%) | 26,647 | 10 / 10 | **A 15.3 to 15.5 s outage at every rotation.** The responder dropped its sessions; the initiator kept sending under its old session, which the responder can no longer decrypt; the responder sends only in reply, so nobody starts a handshake until the initiator's no-reply timer fires (KEEPALIVE_TIMEOUT 10 s + REKEY_TIMEOUT 5 s). |
| **Responder installs and acknowledges; the initiator then re-adds the peer** | 10 min, 10 | **0 / 37,391** | 7 | 10 / 10, one per rotation | The new key is in use within about a millisecond of both sides holding it. |
| Responder re-adds, acknowledges; initiator then re-adds too | 10 min, 10 | 2 / 37,163 | 349 | 10 / 10 | Works, but the responder's re-add drops a few packets in flight. |

The start-up of the "5 s late" run is itself a result: the script's first exchange forced a handshake on the initiator while the responder was still 5 s from installing. Two handshakes failed (initiations at +0 s and +5 s), the third succeeded at +10 s, and 469 pings were lost with others delayed up to 2.1 s. **Forcing a handshake on the side that installs first loses traffic until the other side installs.**

So there is a clean procedure, and it needs one more message than the exchange itself: (1) the initiator installs and confirms (msg3); (2) the responder installs and answers "installed" (msg4, one byte here); (3) the initiator removes and re-adds the peer with the same endpoint, AllowedIPs and the new PSK, which drops its own sessions only; its next packet is queued while a handshake runs under the new key. The responder must not re-add on its own. Without step 3 the key is still used, but only at the next natural rekey, up to 120 s later (and an idle pair may wait longer). The re-add costs one handshake per rotation per pair.

**A late side, timed against the rekey** (`scripts/q2-window.sh`). The exchange runs about 1 s before WireGuard's own rekey (120 s after the last handshake); the initiator installs at once, the responder D seconds later; no forced handshake. Pings every 10 ms throughout.

| Responder late by | Handshake attempts (seconds after the last good handshake) | Pings lost | Interruption |
|---|---|---|---|
| 5 s | +120 fails, +125 succeeds | 0 / 8,994 | none: the old session keeps carrying traffic |
| 70 s | +120, +125 ... +185 fail (14 attempts), +190 succeeds | 454 / 12,898 | 10.1 s, from +180 (old session expires) to +190.8 |

So without a forced handshake, a late side costs nothing as long as it installs within about 60 s of the rekey (before the old session's 180 s limit); after that the pair is cut off until the next 5-second retry after the late side installs. A side that never installs cuts the pair off for good, which is the behaviour ADR 0024 wants on Managed and Attested nodes ("no traffic flows until the key is in place"), and a hazard everywhere else unless the agent falls back.

### Q3: an address that follows a move

`scripts/q3-move.sh`, `agent/ctl.go`. The process does not move: the address does, and a fresh listener on the new node answers. X = `P:1::22` starts on n2. n1 and n3 send UDP probes to X every 1 ms (the reply names the node). `agent ctl` on n4 plays the control plane: it tells the old node to release X (remove it from `inst0`, stop the listener), tells the new node to claim it, then pushes "X is on N" in parallel to every node holding a route to X. Each node applies it with one wgctrl call that adds X/128 to peer N's AllowedIPs; WireGuard removes it from the previous peer by itself (checked with `wg show`: X appears under one peer only). The new holder must already know its callers as peers: n2 and n3 are not peers in the starting topology, so the control plane adds them before the first move (the first run, without that, left n3 unable to reach X on n2 at all).

Ten moves, alternating n2 → n4 → n2, 3 to 5 s apart:

| Measure | Result |
|---|---|
| Push to acknowledged, per peer (peer exists) | 0.9 to 1.6 ms (one outlier 45.8 ms); the wgctrl call itself 0.4 to 0.8 ms |
| Push to all three peers acknowledged | 1.3 to 1.9 ms |
| Release to all routes acknowledged | 5.6 to 7.4 ms (release and claim each take about 2 ms through the stand-in control plane) |
| Probe gap per move (last reply from old node to first from new), n1 | 5.8 to 17.4 ms; 55 probes lost of 57,502 over all ten moves |
| Probe gap per move, n3 | 6.4 to 8.0 ms; about 52 lost in the moves (plus 2,214 at start-up before n3's first reply) |
| First move to n4, where n1 had no peer n4 | n1's apply took 9.8 ms: add peer and MTU route 4.5 ms, hybrid exchange + install + responder's "installed" 4.9 ms, route 0.4 ms. Probe gap 17.4 ms. |

The new-peer case needed the "installed" acknowledgement from Q2: in the first attempt, without it, n1's first handshake to n4 raced n4's install of the PSK, failed, and n1 got no replies for the 3.2 s until X moved back (WireGuard retries after 5 s).

**A stale peer** (n3's route update delayed 2 s; the others apply at once):

| | Result |
|---|---|
| n1 (prompt) | gap 7.5 ms, 6 probes lost |
| n3 (2 s late) | gap 2.008 s, 1,854 probes lost: its packets still go to n2 |
| n2 (old holder) | `Ip6InAddrErrors` +1,857: it receives the packets for an address it no longer has and, with forwarding off, drops them silently |
| ICMPv6 back to n3 | none seen on n3 (0 packets) |

So during the window a stale peer's traffic is black-holed, not refused: the sender learns nothing until the route arrives. With forwarding on, a real node might instead forward or answer with ICMPv6 (see "Needs a real node or VM").

**The stale-claim window** (n3's update delayed 10 s): n2, which has released X, adds X back to its own link and pings n3's instance from X. During the window n3 answers all 5 (it still believes X is behind n2). After n3 applies the move, 0 of 5 are answered and n3's `wg0` frame errors rise by exactly 5. This is the window ADR 0023 names: until the route change lands, the old node can still claim the address, towards exactly the peers that have not yet applied it.

**An open TCP connection** across the move. The old node leaves the socket open (no FIN, no RST), as a frozen or vanished process would. The new node has a listener on X but no state for the connection, so the next segment that reaches it gets a reset:

| Client | Error | Time after last good round trip |
|---|---|---|
| n3 | `read: connection reset by peer` | 11 ms |
| n1 | `read: connection reset by peer` | 219 ms (its segment sent during the switch went to n2 and was dropped; the retransmission reached n4) |

So an address that follows a move keeps new connections working within milliseconds, but an open TCP connection survives only if the connection state moves too (a live move of the process, as ADR 0023 intends for live migration). A restarted instance on a new node resets its clients quickly, which is the better failure.

### Q4: declared dependencies as the only reachability

`scripts/q4-deps.sh`, `agent/resolver.go`. On n1, instance A (`P:1::11`) declares `calls ledger`; instance B (`P:1::12`) declares nothing. The ledger L is `P:1::21` on n2, TCP 5432. Both nodes load the same nftables table `inet mesh`: a set `allow` of `ipv6_addr . ipv6_addr . inet_service` (caller, target, port); an `egress` chain on `output` that accepts members and rejects any other traffic from `P:1::/64` into `P::/48` (`admin-prohibited`); and an `ingress` chain on `input` that accepts members and answers anything else from an instance to an instance with a TCP reset. Established traffic is accepted first. The control plane pushes the same element to both ends (`nft add element inet mesh allow '{ A . L . 5432 }'`). The ingress check keys on the source address, which Q1 showed the mesh makes trustworthy between nodes.

| Caller → L:5432 | Both ends enforcing | n1's egress rules flushed (a node that skips its own rules) |
|---|---|---|
| A (declares ledger) | allowed | allowed |
| B (declares nothing) | blocked at n1: `permission denied` (egress reject counter +2) | blocked at n2: `connection refused` (ingress reject counter +1) |

An allow-list change takes effect on the next packet: adding `B . L . 5432` on both ends and connecting at once succeeded within 60 ms of the start of the command (which includes the connection and five round trips); removing it blocked B again at once.

The resolver listens on the node's own addresses (`P::1` and `100.64.1.1`), reads the declarations on each query, and answers a name only to an instance that declares it:

| Query | Answer |
|---|---|
| `dig -b A @P::1 ledger AAAA` | NOERROR, `ledger. 5 IN AAAA P:1::21` |
| `dig -b B @P::1 ledger AAAA` | NXDOMAIN |
| `dig -b 100.64.1.11 @100.64.1.1 ledger A` (A's IPv4) | NOERROR, `ledger. 5 IN A 100.64.255.1` (the alias of Q5) |
| `dig -b 100.64.1.12 @100.64.1.1 ledger A` (B's IPv4) | NXDOMAIN |
| B again, right after B's declaration is added | NOERROR |

Limits: here the instances are addresses in the node's own namespace, so these rules sit on `output`/`input` and identify an instance by its source address; on one node, B could simply bind A's address. A real node attaches identity to the instance's interface.

**What eBPF would change.** With each instance behind its own veth or tap, a tc program on that interface knows which instance sent a packet without trusting its source address, so the same-node spoofing above disappears, and the allow list becomes a map lookup keyed by (instance, target, port) on that interface's ingress. The same hook works for sandboxes and microVMs, whose traffic arrives on a tap, where nftables `output` never sees it. It can run without conntrack: the allow decision is made per packet, or per connection with a small map of its own, which avoids conntrack's table limits and its cost on every packet. The resolver stays in userspace either way. None of this could run in a pod (no BPF; see below).

### Q5: IPv4 at the edges

`scripts/q5-snat.sh` and `scripts/q5-ipv4.sh`, on n1. Instance A's node-local IPv4 is `100.64.1.11`.

**SNAT and declared outbound.** `curl --interface 100.64.1.11 https://<address>/`:

| Rules on n1 | Destination | Result |
|---|---|---|
| none | 1.1.1.1:443 | times out (exit 28): the source is not routable beyond the node |
| `ip nat` postrouting: `ip saddr 100.64.0.0/10 oif eth0 masquerade` | 9.9.9.9:443 | HTTP 404 (connected) |
| masquerade + an `output` filter: accept `ip daddr . tcp dport @declared` (`{ 1.1.1.1 . 443 }`), reject the rest from `100.64.0.0/10` | 1.1.1.1:443 (declared) | HTTP 301 (connected) |
| same | 9.9.9.9:443 (undeclared) | refused at once: `Failed to connect ... after 0 ms` |

So per-instance IPv4 egress, as on EKS, is two nftables rules on the node, and "outbound is declared" for IPv4 literals is a set lookup. Names (`calls https://api.github.com`) need the resolver to fill the set with what the name resolves to; not tested.

**NAT46 in nftables does not exist.** Both forms are refused when the rule is added:

- `ip daddr 100.64.255.1 dnat ip6 to P:1::21` in an `ip` table: `Error: conflicting protocols specified: ip vs. ip6. You must specify ip or ip6 family in dnat statement`.
- `dnat to P:1::21` in an `ip` table: `Error: Could not resolve hostname: Name has no usable address` (an `ip` table cannot take an IPv6 address).

The kernel's NAT keeps the address family. Jool needs a kernel module, and TAYGA needs `/dev/net/tun`; neither is possible in a pod.

**The alias as a userspace relay** (`agent relay`). The alias `100.64.255.1` is on n1's `inst0`. The relay listens on `100.64.255.1:5432`, maps the caller's IPv4 to its instance's IPv6, and dials `[L]:5432` from that IPv6 address.

| Check | Result |
|---|---|
| IPv4-only client: `echo hello \| socat - TCP4:100.64.255.1:5432,bind=100.64.1.11` | `hello ledger` |
| The caller as seen by L (`ss` on n2) | `[P:1::11]`: A's own IPv6 address, so L's allow list and the mesh's source check see A |
| Round trips in 5 s, one connection, no pause (pods limited to 500m CPU) | direct IPv6 10,626 (0.47 ms each); through the alias 7,935 (0.63 ms each): about 0.16 ms added per round trip |
| Single stream, 10 s, under the bench lock | direct IPv6 504 Mbit/s; IPv4 through the relay 503 Mbit/s. Both are at WireGuard's ceiling in this environment (Q6), so this shows only that the relay is not the bottleneck below 0.5 Gbit/s |

### Q7: load balancing by translating a dependency address

`scripts/q7-lb.sh`, on n1. The dependency address `P:2::1` belongs to no instance. One nftables rule in a `nat` `output` chain translates it:

```
nft add rule ip6 lb out ip6 daddr P:2::1 tcp dport 5432 dnat to numgen inc mod 2 map '{ 0 : L1, 1 : L2 }'
```

L1 is `P:1::21` on n2 and L2 is `P:1::31` on n3.

| Check | Result |
|---|---|
| 100 new connections from A to `P:2::1:5432` | 50 to L1, 50 to L2 |
| The caller as seen by each target (`ss`) | `[P:1::11]` on both: the translation changes only the destination |
| Two connections held open, then the rule replaced with `mod 1 map { 0 : L1 }` | 50 new connections all go to L1; both held connections (one on each target) keep working for their full 15 s (147 and 149 round trips): conntrack keeps existing flows where they were |

This is per-node L4 balancing without a virtual-IP proxy. It depends on conntrack; the eBPF version would keep its own flow map. A note on the setup: the first attempt found n1 could not reach n3 at all, because the Q2 "never installs" run had left the n1-n3 pair with different PSKs. One new exchange fixed it, which is the same failure as that run, met again by accident.

### Q6: throughput, WireGuard against kernel ESP-in-UDP

`scripts/q6-bench.sh`, run under the bench lock (04:46 to 04:52). The four node pods were deleted first; two pods `net-bench-a`/`-b` (1 CPU / 1 GiB limits each, the track's whole CPU budget) on the same host. Inner MTU 1300 for both tunnels. WireGuard: `wg0` with IPv6 inside. ESP: tunnel mode, ESP-in-UDP on port 4500 (`encap espinudp 4500 4500`), `aead 'rfc4106(gcm(aes))'` with a 288-bit key (AES-256 + salt), 128-bit ICV, `flag af-unspec` for IPv6 inside IPv4, and `agent espudp` holding the `UDP_ENCAP_ESPINUDP` socket on both sides. `iperf3 -t 20`, one and four streams, two runs each. "Plain" is pod to pod over IPv4 with no tunnel, as a ceiling. CPU: each pod's `cpu.stat` `usage_usec` delta, and the busy time of the whole node from `/proc/stat` (which the pods see unfiltered). The node is shared: with no test running it showed **25.4 CPU-seconds busy per 20 s** (other tracks), which is the baseline to subtract, and it moves.

| Tunnel | Streams | Run | Gbit/s | Retransmits | Sender pod CPU s | Sender throttled s | Receiver pod CPU s | Node busy CPU s |
|---|---|---|---|---|---|---|---|---|
| plain | 1 | 1 | 23.3 | 375 | 10.0 | 0.0 | 7.9 | 62.0 |
| plain | 1 | 2 | 23.9 | 353 | 10.1 | 0.0 | 7.9 | 61.7 |
| plain | 4 | 1 | 39.1 | 1137 | 20.1 | 16.1 | 15.7 | 98.7 |
| plain | 4 | 2 | 37.9 | 1021 | 20.1 | 21.3 | 15.9 | 99.6 |
| WireGuard | 1 | 1 | 0.49 | 0 | 0.3 | 0.0 | 7.0 | 99.2 |
| WireGuard | 1 | 2 | 0.48 | 0 | 0.3 | 0.0 | 7.1 | 97.0 |
| WireGuard | 4 | 1 | 0.49 | 0 | 0.4 | 0.0 | 7.1 | 96.2 |
| WireGuard | 4 | 2 | 0.49 | 0 | 0.4 | 0.0 | 7.1 | 101.9 |
| ESP | 1 | 1 | 0.69 | 105 | 2.9 | 0.0 | 4.8 | 58.5 |
| ESP | 1 | 2 | 1.11 | 39 | 2.1 | 0.0 | 3.7 | 50.2 |
| ESP | 4 | 1 | 3.89 | 887 | 8.5 | 0.0 | 16.5 | 131.3 |
| ESP | 4 | 2 | 4.51 | 202 | 7.4 | 0.0 | 14.9 | 124.4 |

Plain UDP between the pods (`iperf3 -u -b 0 -l 1300`, 20 s): 632 Mbit/s, 0.22% lost, limited by the single iperf3 sender.

Node CPU per gigabyte moved, subtracting the idle baseline: plain one stream about 0.6 CPU-s/GB; ESP about 13 (one stream) and 10 (four streams); **WireGuard about 60**, at a fixed 0.48 to 0.49 Gbit/s whatever the number of streams, with 3.5 to 3.8 cores of the node busy that no pod is charged for (the sender pod used 0.3 s of its 20 s).

**This comparison is not fair and cannot be made fair in pods**, so the numbers are indicative only:

- The supervisor's suggestion, both tunnels without CPU limits, was not possible: the namespace's quota was at 21.25 of 22 CPUs, and the LimitRange gives every container a limit. Both pods ran at 1 CPU.
- The two tunnels charge CPU to different places. WireGuard encrypts and decrypts in kernel workers that belong to no pod (sender pod 0.3 CPU-s per run); ESP encrypts in the sending task's context and decrypts in softirq, much of which lands on the pods (sender 2 to 8.5 CPU-s). The node-wide view is the only common measure, and it carries other tracks' load.
- WireGuard's fixed ceiling of 0.49 Gbit/s with 3.5+ cores busy is far below the published 10+ Gbit/s per tunnel and below ESP here, and it did not move with the stream count, the pod CPU limit (the 500m node pods gave the same 505 Mbit/s in Q5) or throttling (none). Something in this environment (a Hyper-V guest running Cilium, WireGuard's UDP leaving a pod veth) serialises it; it was not found tonight. ADR 0024's ordering (WireGuard faster than IPsec without offload) is therefore neither confirmed nor refuted here.

What the run does show: ESP-in-UDP with AES-256-GCM works between pods with only `NET_ADMIN` and a socket option, scales with streams (0.9 to 4.2 Gbit/s), and costs the pods it runs in; a scheduler must count it. Where WireGuard's cost lands (outside every cgroup) is the stronger finding for ADR 0024's consequence that "the scheduler has to count it": with WireGuard it cannot count it from cgroups at all.


## What the pod environment could not show

Everything above ran in pods that add only `NET_ADMIN`, as the supervisor required. These could not be done there, and were not faked (found by the planner's probes and confirmed where this run touched them):

- **Nested network namespaces.** `unshare -n` and `ip netns add` fail with EPERM (no `SYS_ADMIN`, and the seccomp profile). So instances are addresses on a dummy link in the node's own namespace, not namespaces behind veths.
- **Forwarding.** `/proc/sys` is read-only and `net.ipv6.conf.all.forwarding=0`, so a node cannot forward between instances and the mesh, and allow lists sit on `output`/`input` rather than `forward`.
- **eBPF.** `unprivileged_bpf_disabled=1` and no `CAP_BPF`/`SYS_ADMIN`.
- **xfrm interfaces** ("Unknown device type"), **raw ESP** (protocol 50 never arrived between pods; the pod network carries only TCP, UDP and ICMP), **userspace TUN** (`/dev/net/tun` absent: no wireguard-go, no TAYGA), **Jool** (not in the kernel; modules cannot load).

## Needs a real node or VM

Each item is a point this spike could not test, stated so it can be scheduled on VMs:

1. **Instance identity from its own interface.** With each instance in its own namespace (or sandbox, or microVM) behind a veth or tap, show that an instance cannot send from another instance's address on the same node: an eBPF (tc) or nftables `iifname` check keyed on the interface. In the pods, two instances on one node could use each other's addresses (shown in Q1: n1 simply added n3's address to its own link; only the receiver stopped it).
2. **Allow lists on the forward path.** The Q4 rules on `forward` (and in eBPF on tc ingress of each instance interface) instead of `output`/`input`, with conntrack and without it.
3. **The stale-route case where a node must forward or drop.** In Q3 the old node received packets for an address it no longer held and dropped them silently because forwarding is off. On a real node with forwarding on, the old node could instead forward them to the new holder (over the mesh) or answer with ICMPv6; which one happens, and whether forwarding creates a loop with a stale peer, must be tested with forwarding enabled.
4. **eBPF data path cost and behaviour.** Allow lists, load balancing (Q7) and the IPv4 alias in eBPF (tc or sockops), compared with nftables: rule-update latency, per-packet cost, and behaviour without conntrack.
5. **NAT46 in the kernel.** Neither nftables nor anything in a pod translates IPv4 to IPv6 (Q5). Jool (module) or an eBPF NAT46 program needs a VM; the relay in Q5 is the userspace fallback.
6. **IPsec with xfrm interfaces and raw ESP.** Q6 used ESP-in-UDP with policy-based xfrm. Route-based IPsec (xfrm interfaces), raw ESP on a plain underlay, and NIC crypto offload need a VM or bare metal; offload needs real hardware.
7. **Throughput, done properly.** Two VMs (or bare-metal nodes) each running only the mesh, no CPU limits, nothing else on the host: WireGuard against ESP-in-UDP with AES-256-GCM, one and four streams, with each machine's total CPU. In pods, WireGuard was stuck at 0.49 Gbit/s using 3.5+ uncharged cores for a reason not found, and the host was shared (Q6).
8. **NAT traversal through real NATs.** Every underlay here was one flat pod network on one host; home and cloud NATs (ADR 0024's gate) were not tested.
9. **Underlay MTU discovery.** That the agent finds a 1340-byte path or refuses the peer, on a real small-MTU path (PPPoE, a VPN), rather than the pod network's fixed numbers.

## What this means for the ADRs

**ADR 0024 (mesh transport).**

- "each node publishes an ML-KEM-1024 key beside its WireGuard key, and each peer pair runs a hybrid P-384 + ML-KEM-1024 exchange directly between the two nodes and feeds the result into WireGuard's preshared key, rotating every few minutes." Change to: "each node publishes a static ML-KEM-1024 key and a static P-384 key beside its WireGuard key. Each peer pair runs a hybrid exchange directly between the two nodes over the underlay: each side encapsulates to the other's published ML-KEM key, both contribute ephemeral P-384 shares and an ephemeral ML-KEM-1024 key adds forward secrecy, and HKDF-SHA-384 over all the secrets and a transcript of the public values gives WireGuard's preshared key. The exchange is authenticated by the published keys, not by Curve25519, so it still authenticates the pair if Curve25519 is broken. The responder acknowledges that it has installed the key, and only then does the initiator re-add the peer to force a handshake under it; without that, a new key takes effect only at WireGuard's next rekey, up to two minutes later. Keys rotate every few minutes."
- Consequences, "The control plane only publishes each node's WireGuard and ML-KEM keys": add "and P-384 key (about 2.3 kB per node in all)".
- Consequences, "Pairs keep rotating their keys while cut off from the control plane": add "A pair whose two sides hold different keys loses all traffic 180 seconds after its last good handshake and stays cut off until they match again (measured), so the agent never rotates without the peer's acknowledgement, and alerts on a pair whose exchange fails."
- Consequences, "The IPsec target needs ... ESP-in-UDP that works through the same NATs WireGuard does": add "ESP-in-UDP needs the node agent to hold a UDP socket with `UDP_ENCAP_ESPINUDP` set on each side, or the receiver drops the packets; raw ESP did not cross the Kubernetes pod network here at all (planner's probe)." Q6's numbers go beside the sentence about published measurements, marked as from one host in pods.

- Consequences, "Until the IPsec target ships, encryption of bulk traffic between nodes costs CPU in the resource the scheduler is packing, and the scheduler has to count it": add "WireGuard's encryption runs in kernel workers outside every cgroup (measured: 0.3 CPU-s charged to the sending pod against 3.5 cores busy on the node), so the agent must measure it from the node's own counters; ESP's cost lands mostly on the sending and receiving workloads."
- The paragraph's "without offload, published measurements put WireGuard at about twice IPsec AES-GCM's throughput per tunnel": add "A same-host test in pods could not confirm this: WireGuard was held at 0.49 Gbit/s by something in that environment while ESP-in-UDP reached 1.1 Gbit/s on one stream and 4.5 on four; the gate needs VMs or bare metal."

**ADR 0018 (crypto baseline).** Consequences, "Each node publishes an ML-KEM-1024 key beside its WireGuard key, and each pair of nodes runs a hybrid P-384 + ML-KEM-1024 exchange between themselves": change to "Each node publishes a static ML-KEM-1024 key and a static P-384 key beside its WireGuard key, and each pair of nodes runs a hybrid P-384 + ML-KEM-1024 exchange between themselves, authenticated by those keys".

**ADR 0023 (networking).**

- Part 7, "the tunnels run over any underlay, including IPv4-only networks and NAT": add "whose path carries at least 1,340 bytes of IPv4 (1,360 of IPv6). Below that the inner IPv6 network cannot exist, because Linux refuses IPv6 on a link under 1,280 bytes; the agent measures the path and refuses such a peer with that reason."
- Part 7, "IPv4-only software that calls another workload gets a node-local IPv4 alias for that declared dependency, translated by the node": change "translated by the node" to "served by a relay in the node agent that connects from the caller's own IPv6 address. The kernel's NAT cannot translate between address families; an eBPF NAT46 can replace the relay later."
- Consequences, "Until the change lands, the old node can still claim the address": add "Measured on one host, a route push lands on each peer in 1 to 2 ms. A peer that has not applied it sends traffic for the moved address to the old node, which drops it without an error, and still accepts packets from the old node with that address as source. An open TCP connection is reset by the new node unless its state moves with the instance."

**The design's open questions** (`docs/design.md`, networking): whether per-node ML-KEM keys are needed is answered yes, with a P-384 key beside them, if the exchange is to be authenticated independently of Curve25519; and how long a new PSK takes to apply is answered: up to 120 s, or one handshake if the agent forces it as above.

## Objects left in the namespace

All labelled `track=network`: pods `net-bench-a` and `net-bench-b` (Q6, 1 CPU / 1 GiB each), and ConfigMap `net-pubkeys` (the published keys of the last key generation). The node pods `net-n1`..`net-n4` were deleted before Q6 to stay within the track's 2-CPU budget; `scripts/rerun.sh` recreates them.

## How to rerun

`experiments/network-spike/scripts/rerun.sh` (needs `experiments/local.env`): recreates the four node pods, then runs `up.sh`, `keys.sh`, Q1, the Q2 proof, a 3-minute rotation with the clean procedure, Q4, and a short Q6 (which deletes the node pods to stay in budget and takes the bench lock in an allowed slice). The other scripts run one question each: `q2-rotate.sh`, `q2-window.sh`, `q3-move.sh moves|delayed|tcp|stale`, `q5-snat.sh`, `q5-ipv4.sh`, `q7-lb.sh`, `q6-bench.sh`. State (the random prefix, keys, pod addresses) is kept outside the repository in `$STATE` (default `/tmp/network-spike-state`). The agent builds with `GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build` in `agent/`; `go test -bench . -run x` there gives the primitive costs.
