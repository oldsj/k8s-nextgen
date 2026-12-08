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

