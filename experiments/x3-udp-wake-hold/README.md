Yes. On the spike VM (kernel 6.8, runsc release-20261130.0), both a forwarder on the node and the kernel's packet queue (NFQUEUE, which that kernel has) held a client's first UDP datagram while a stopped server woke in a gVisor sandbox, and delivered it: in every trial where the server bound before the client gave up, the client's first datagram reached the server and was answered, so the client needed no resend. A resume answered in about 10 to 25 ms, a restore of a 256 MiB server in about 40 to 120 ms with its image in the page cache and 0.18 to 0.45 s from disk, and a cold start took the sandbox about 45 to 60 ms plus however long the server takes to bind (5.3 s for the stand-in). Restore and resume fit every client budget read. A cold start fits only when the server binds before the client gives up, about 6.5 s for RakNet's defaults: the hold keeps the datagram, it does not make the client wait longer.

# X3: holding a first UDP datagram while a sandboxed server wakes

The question comes from the home cluster's class 5, UDP game servers that wake when a player joins (`experiments/first-build/plans/home-cluster.md`, "Class 5"; `experiments/first-build/plans/home-trial.md`, "Later, for game servers"), and from [ADR 0023](../../docs/adr/0023-networking.md), Open: "Holding a first UDP datagram while a workload wakes". ADR 0023 designs the hold for TCP: a rule on the node's forward path holds the first connection to a sleeping workload and the node agent releases it when the instance listens. None of it is built: the first build's gateway and agent have no wake hold of any kind. A no would leave class 5 as always-on servers.

Everything runs on one machine, in network namespaces whose names start `x3`. Nothing leaves the machine.

```text
 x3cli: the clients            x3node: stands in for the node                 x3w1: the workload's namespace
 172.31.0.2, 172.31.0.3        172.31.0.1 public (x3n0)                        made as the agent makes one:
         x3c0 ──── veth ────── x3n0       forwarding on, nft table x3          eth0 10.78.0.2/32,
                               10.78.0.1 (x3h1) ─────────── veth ───────────── default via 10.78.0.1
                               (a) the forwarder on :19132                     runsc sandbox x3s1:
                               (b) DNAT :19133 -> 10.78.0.2:19132,             x3udp server on :19132
                                   queue rule on the forward path
```

## The two holds, and a baseline

Both start one wake for however many clients wait, decide that the port is bound the same way, and hold at most 32 datagrams for each client. Both are in [x3udp](x3udp): `fwd.go` is (a), `nfq.go` is (b), and `main.go` has the server, the client and the readiness probe.

**(a) A forwarder on the node** (`x3udp fwd`). It owns the public port. A datagram from a client address it has not seen gets a connected socket of its own toward the workload. While the workload is asleep the forwarder keeps the client's datagrams in memory, up to 32 and 64 KiB for each client and 4,096 in all, and drops the rest. The first datagram starts the wake command. When the port is bound it sends the held datagrams in order. A reply on a client's socket goes back to that client from the public socket, so it comes from the address and port the client sent to. After the wake the forwarder still relays every datagram, both ways, in user space.

**(b) The kernel holds the datagram** (`x3udp nfq`). nftables in `x3node` translates the public port to the workload's address (DNAT, `iifname "x3n0" ip daddr 172.31.0.1 udp dport 19133 dnat to 10.78.0.2:19132`). On the forward path, `ip daddr @sleeping udp dport 19132 queue num 0` sends datagrams for a sleeping workload to queue 0, with no bypass. The helper reads the queue with only the first 64 bytes of each packet copied up, enough to read the sender. The first packet starts the wake. The helper keeps every verdict until the port is bound, then takes the address out of `@sleeping` and accepts the packets. They are delivered unchanged: the workload sees the client's address, and connection tracking sends the replies back from the public address and port. Nothing is relayed afterwards. A packet from a client that already has 32 waiting is dropped. The queue itself holds at most 1,024 packets, the default.

**The baseline, drop** (`x3udp nfq -mode drop`). The same rule, but the helper drops every packet while the workload wakes and only starts the wake, as an eBPF hook that cannot hold a packet would. The client's own next resend connects.

**When the port counts as bound.** After the wake command returns, the holder sends a zero-length datagram from the node to the workload's port on a connected socket. It waits up to 30 ms for an answer, and tries again 10 ms after a refusal. An ICMP port unreachable (a refusal) means nothing is bound yet. A reply means bound. Silence twice running also means bound, for a server that ignores an empty datagram, but only while the sandbox still runs: before each silent probe counts, the holder asks `runsc state` (`-alive`), and a sandbox that has stopped ends the wake as a failure. gVisor's network stack answers a closed UDP port with port unreachable (Facts, below), so this works without knowing the game's protocol. Its cost: the server receives one empty datagram from the node's address once it is bound, and a `runsc state` for each silent probe.

**After a failed wake.** If the command fails, the sandbox stops, or the port is not bound within the time allowed (90 s here, 3 s in the failure check), the holder discards what it held. For 2 s after that it drops everything and starts no wake, so a server that crashes at start is not started again for every datagram. The next datagram after that starts a new wake.

## What was run

**Machine.** The spike VM: Ubuntu 24.04.5 LTS, kernel 6.8.0-155-generic, 4 vCPUs, 8 GiB, itself a VM (nested virtualisation). The kernel has everything shape (b) needs, as modules: `CONFIG_NFT_QUEUE=m`, `CONFIG_NETFILTER_NETLINK_QUEUE=m`, `CONFIG_NFT_NAT=m`, `CONFIG_NF_CONNTRACK=m`, `CONFIG_NF_DEFRAG_IPV4=m` (also `CONFIG_NFT_TPROXY=m`). nftables 1.0.9. The laptop's test VM has no `CONFIG_NFT_QUEUE`, so shape (b) cannot run there.

**Software.** runsc release-20261130.0, the release the first build is checked against. x3udp built with Go 1.26.5 for linux/amd64, with `github.com/florianl/go-nfqueue/v2` v2.1.0 (the module the sandbox Postgres experiment used for its TCP hold).

**runsc.** As in x2: `runsc --root <state> --overlay2=root:memory`, with runsc's other defaults (platform systrap, `--network=sandbox` in the namespace the spec names). The bundle comes from `runsc spec -- /var/tmp/x3/bin/x3udp server <flags>`, with the namespace's path put in; the image is a read-only bind of the machine's root filesystem. The wake commands, each run as `nsenter -t 1 -m -- <command>` (see Surprises):

```sh
runsc --root <state> --overlay2=root:memory run --detach --bundle <bundle> x3s1                          # cold
runsc --root <state> --overlay2=root:memory restore --detach --image-path <img> --bundle <bundle> x3s1    # restore
runsc --root <state> resume x3s1                                                                           # resume
```

The checkpoint is `runsc checkpoint --image-path <img> x3s1`, taken when the server answers, with runsc's defaults: no compression, zero pages left out, and restore's `--background` on (the image goes on loading after `restore` returns).

**The server** (`x3udp server`) answers every datagram with what it saw: `ECHO from=<address:port> len=<n> sum=<first 4 bytes of SHA-256> seq=<the client's sequence number>`. The **echo** server binds at once. The **slow** stand-in (`-delay 5s -mem 256`) sleeps 5 s and then allocates and touches 256 MiB before it binds, as a game server loads a world. With `-touch` it also reads all 256 MiB before every reply, so a restored server must have its whole image in memory to answer.

**The client** (`x3udp client`) sends `X3 <id> <seq>` padded to 64 bytes and sends a new one every second until a reply comes, for at most 60 s. It reads on an unconnected socket, so it sees where each reply came from, and it reports the time from its first send to its first reply, how many it sent, whether the server saw the length it sent, and the address the server saw.

**Ways to wake**, each made fresh for every trial (`prep` in `run.sh`): **cold**, no sandbox; **restore**, the server run until it answers, checkpointed, its sandbox deleted, the namespace made again; **restoredc**, the same and then `echo 3 > /proc/sys/vm/drop_caches`, so the image is read from disk; **resume**, the server run until it answers, then `runsc pause`.

**Commands**, from the laptop (`X3_ENV` names `experiments/local.env` when the script is not in the main checkout):

```sh
./run.sh setup     # build and copy x3udp, namespaces, nft table x3, the wake scripts
./run.sh facts
./run.sh sizes
X3_REPS=3 ./run.sh wake
./run.sh extras
X3_EXTRAS=fail-exit ./run.sh extras      # again, after the fix in Surprises
X3_INTERVAL=500ms X3_GIVEUP=6500ms X3_SIZE=1464 X3_REPS=1 X3_WAYS=cold X3_SERVERS=slow X3_PATHS='fwd nfq' ./run.sh wake
X3_INTERVAL=500ms X3_GIVEUP=6500ms X3_SIZE=1464 X3_REPS=1 X3_WAYS=cold X3_SERVERS=slow X3_PATHS='fwd nfq' X3_SLOW='-delay 8s -mem 256' ./run.sh wake
X3_REPS=2 X3_WAYS='cold restore restoredc resume' X3_SERVERS=slow X3_PATHS='fwd nfq' X3_SLOW='-delay 5s -mem 256 -touch' ./run.sh wake
X3_SIZE=4000 X3_REPS=1 X3_WAYS='cold restore' X3_SERVERS=echo X3_PATHS='fwd nfq' ./run.sh wake
X3_SIZE=65507 X3_REPS=1 X3_WAYS='cold restore' X3_SERVERS=echo X3_PATHS='fwd nfq' ./run.sh wake
./run.sh clean
```

The 72-trial matrix ran before `-alive` existed. In it every readiness came from a refusal followed by an answer, except 8 restores from disk of the slow server, where the first probe went unanswered for 30 ms; the sandbox was running in each. The runs after it have `-alive`.

## Results

### Facts about runsc's network (`./run.sh facts`)

| What | Seen |
|---|---|
| A probe to the namespace before any sandbox | refused (the host kernel's port unreachable) |
| `runsc run --detach`, first run on the machine | returned in 141 ms (30 to 50 ms in later trials) |
| eth0's IPv4 address in the namespace while the sandbox runs | none: runsc takes it into its own network stack |
| Probes from the node while the server starts, `-delay 3s` | refused 0 to 21 ms, silent 61 to 102 ms, refused 131 ms to 3.14 s (gVisor's port unreachable), answered at 3.16 s |
| `runsc checkpoint` of the echo server | image 1 MiB, the sandbox stopped |
| `runsc restore` without a `create` first | works |
| Restore into the same namespace, not made again | silent: eth0 has no address left to take, so the restored server has no network |
| Restore into a namespace made again | a probe answered, in 1.3 ms |
| `runsc usage` and the host's `Shmem` before and after `runsc pause`, echo server | unchanged: `usage` total 4,087,808 bytes both times, `Shmem` 4,884 and 4,896 KiB. A paused sandbox keeps its memory |
| A datagram sent straight to a paused sandbox, resumed 1.5 s later | answered at 1.50 s: the paused sandbox's packets wait and are read on resume |

### Sizes, server awake (`./run.sh sizes`)

The veths have an MTU of 1,500, so datagrams of 1,473 bytes and more cross them as IPv4 fragments.

| Path | 64 | 1,472 | 1,473 | 4,000 | 8,972 | 20,000 | 65,507 bytes | Replies of 4,000 and 65,000 bytes |
|---|---|---|---|---|---|---|---|---|
| direct, to the workload | intact | intact | intact | intact | intact | intact | intact | not run |
| DNAT, shape (b)'s path | intact | intact | intact | intact | intact | intact | intact | both whole |
| forwarder, shape (a) | intact | intact | intact | intact | intact | intact | intact | both whole |

A fragmented first datagram held while the server woke, cold and by restore, echo server, one trial each (`X3_SIZE=4000` and `65507`): delivered intact by both holds, one send each, first reply in 41 to 63 ms (forwarder) and 51 to 65 ms (queue). The queue sees one reassembled datagram: connection tracking reassembles before the forward hook (the netfilter design; seen here as intact lengths, not looked at in the queue).

### Wake times (`X3_REPS=3 ./run.sh wake`)

Three trials in each row; median and range in ms. The wake command and the port bound are timed by the holder from the first datagram in. The first reply is timed by the client from its first send to its first reply; client, node and workload are on one machine, so the two clocks start within a fraction of a millisecond. Sends: datagrams the client sent up to its first reply, at one a second. Every trial connected; none gave up.

| Way | Server | Hold | Wake command | Port bound | First reply | Sends | Server saw |
|---|---|---|---|---|---|---|---|
| cold | echo | forwarder | 34 (33–38) | 46 (44–50) | **47 (45–51)** | 1 | the node, 10.78.0.1 |
| cold | echo | queue | 35 (32–36) | 46 (43–47) | **60 (56–60)** | 1 | the client |
| cold | echo | drop | 34 (34–37) | 46 (45–48) | 1001 (1001–1002) | 2 | the client |
| restore | echo | forwarder | 39 (38–41) | 41 (39–42) | **42 (40–42)** | 1 | the node |
| restore | echo | queue | 36 (36–45) | 39 (37–46) | **49 (48–59)** | 1 | the client |
| restore | echo | drop | 36 (36–41) | 37 (37–42) | 1001 (1001–1001) | 2 | the client |
| restoredc | echo | forwarder | 178 (176–181) | 182 (178–184) | **183 (178–185)** | 1 | the node |
| restoredc | echo | queue | 212 (180–282) | 216 (183–286) | **232 (192–299)** | 1 | the client |
| restoredc | echo | drop | 243 (175–433) | 246 (178–442) | 1001 (1001–1002) | 2 | the client |
| resume | echo | forwarder | 10 (7–10) | 11 (8–11) | **12 (9–12)** | 1 | the node |
| resume | echo | queue | 8 (8–8) | 8 (8–9) | **21 (19–22)** | 1 | the client |
| resume | echo | drop | 8 (7–10) | 8 (8–10) | 1001 (1001–1001) | 2 | the client |
| cold | slow | forwarder | 36 (33–43) | 5292 (5285–5311) | **5293 (5286–5312)** | 6 | the node |
| cold | slow | queue | 33 (31–37) | 5305 (5296–5313) | **5317 (5307–5323)** | 6 | the client |
| cold | slow | drop | 33 (32–33) | 5286 (5285–5297) | 6004 (6004–6004) | 7 | the client |
| restore | slow | forwarder | 49 (44–52) | 69 (64–75) | **73 (65–77)** | 1 | the node |
| restore | slow | queue | 43 (38–45) | 58 (55–60) | **71 (70–73)** | 1 | the client |
| restore | slow | drop | 41 (39–45) | 56 (49–57) | 1001 (1001–1002) | 2 | the client |
| restoredc | slow | forwarder | 239 (192–372) | 257 (240–419) | **270 (243–430)** | 1 | the node |
| restoredc | slow | queue | 248 (226–296) | 296 (268–338) | **318 (283–355)** | 1 | the client |
| restoredc | slow | drop | 406 (230–552) | 450 (264–605) | 1001 (1001–1002) | 2 | the client |
| resume | slow | forwarder | 9 (8–11) | 9 (9–11) | **10 (9–12)** | 1 | the node |
| resume | slow | queue | 8 (7–8) | 8 (8–9) | **20 (18–23)** | 1 | the client |
| resume | slow | drop | 8 (7–10) | 9 (8–11) | 1001 (1001–1002) | 2 | the client |

In the forwarder and queue cold slow rows all 6 held datagrams were delivered and all 6 answered. The queue's 10 to 15 ms after the port is bound is the helper starting `nft` to take the address out of `@sleeping` before it accepts the packets.

**A server that needs its whole image** (`-touch`, two trials each, both holds; first reply in ms): cold 5,312 to 5,326 (6 sends); restore 102 to 123; restore from disk 300 to 445; resume 11 to 25. All connected on the first datagram. The restored server took longer than 30 ms to answer each probe, so readiness came from two silent probes, with the sandbox running.

**Memory while paused.** For the slow server `Shmem` was 268,296 to 268,592 KiB both running and paused, in each of its nine resume trials; for the echo server 4,952 to 5,164 KiB. Pause saves no memory.

### A client with RakNet's defaults

The client sent 1,464-byte datagrams (1,492 bytes on the wire, RakNet's first size) every 500 ms and gave up at 6.5 s, as RakNet does by default (The budget, below), against a cold slow server. One trial for each hold.

| Server binds after | Hold | Result |
|---|---|---|
| 5 s, `-delay 5s -mem 256` | forwarder | connected, first reply at 5,302 ms after 11 sends; all 11 answered |
| 5 s | queue | connected at 5,298 ms after 11 sends; all 11 answered |
| 8 s, `-delay 8s -mem 256` | forwarder | gave up after 13 sends, no reply |
| 8 s | queue | gave up after 13 sends, no reply |

### Two clients, fifty datagrams, failed wakes (`./run.sh extras`)

| Check | Forwarder | Queue |
|---|---|---|
| Two clients, the second 0.5 s after the first, one cold wake of the slow server | one wake; A held 6 and B held 5, all delivered; A's first reply at 5,311 ms, B's at 4,810 ms | the same: one wake, 6 and 5 delivered, 5,313 and 4,812 ms |
| One client sends 50 datagrams 100 ms apart during a cold wake of the slow server | 32 held, 18 dropped, 32 delivered and answered (sequence 1 to 32); first reply 5,310 ms | the same; first reply 5,302 ms |
| The wake command fails (restore from a missing image), client gives up at 8 s | the command failed in 113 ms; 3 wakes, 2 s apart; 8 datagrams in, none delivered; client gave up | the same, 115 ms |
| The server exits at start (`-exit 1`), before `-alive` | counted bound at 110 ms (refused, then silent twice): 10 datagrams delivered to a stopped sandbox | counted bound at 103 ms: 1 delivered, the rest went through the DNAT to nothing |
| The same, with `-alive` (`X3_EXTRAS=fail-exit`) | wake failed at 93 ms, the datagram dropped; 4 wakes in 10 s, the later three failing in 8 ms; none delivered | wake failed at 88 ms; the same |

The later wakes after a failed start fail at once: `runsc run` refuses with "container already exists", because the stopped sandbox is still there. Nothing here deletes it between wakes.

## The budget: how long game clients keep trying

Read from each library's source at a pinned commit. "Arithmetic" marks a figure computed from the constants, not seen in a run.

| Client | Resend | Gives up | What it sends | Source |
|---|---|---|---|---|
| RakNet (the library Minecraft Bedrock's network protocol is built on) | every 500 ms | after 13 sends, at about 6.5 s (arithmetic): `ID_CONNECTION_ATTEMPT_FAILED` | 4 sends at the largest MTU (1,492), 4 at 1,200, then 576, with don't-fragment set | [RakPeerInterface.h L139](https://github.com/facebookarchive/RakNet/blob/1a16989/Source/RakPeerInterface.h#L139) (`sendConnectionAttemptCount=12`, `timeBetweenSendConnectionAttemptsMS=500`); [RakPeer.cpp L104](https://github.com/facebookarchive/RakNet/blob/1a16989/Source/RakPeer.cpp#L104), [L5709](https://github.com/facebookarchive/RakNet/blob/1a16989/Source/RakPeer.cpp#L5709), [L5750–5754](https://github.com/facebookarchive/RakNet/blob/1a16989/Source/RakPeer.cpp#L5750-L5754); [MTUSize.h L33](https://github.com/facebookarchive/RakNet/blob/1a16989/Source/MTUSize.h#L33) |
| go-raknet (a Go Bedrock client library) | every 500 ms | `Dial` gives up at 10 s | 4 sends at each of 3 sizes, about 6 s of sends (arithmetic) | [dial.go L205–211, L334, L406–416](https://github.com/Sandertv/go-raknet/blob/0aa7190/dial.go#L205-L211) |
| CloudburstMC Network (a Java RakNet library) | every 1 s | 10 s | 1,400, then 1,200, then 576 | `RakClientOfflineHandler.java` L63–64, L242 and `RakConstants.java` L57–63 at commit `eb56d86`; read once, not checked again |
| GameNetworkingSockets (Valve's, as in Steam's networking) | every 500 ms | 10 s (`TimeoutInitial`) | the same connect request | [steamnetworkingtypes.h L1153–1154](https://github.com/ValveSoftware/GameNetworkingSockets/blob/27706bd/include/steam/steamnetworkingtypes.h#L1153-L1154); [csteamnetworkingsockets.cpp L76](https://github.com/ValveSoftware/GameNetworkingSockets/blob/27706bd/src/steamnetworkingsockets/clientlib/csteamnetworkingsockets.cpp#L76); [connections.h L33](https://github.com/ValveSoftware/GameNetworkingSockets/blob/27706bd/src/steamnetworkingsockets/clientlib/steamnetworkingsockets_connections.h#L33); [connections.cpp L3489, L3727–3736](https://github.com/ValveSoftware/GameNetworkingSockets/blob/27706bd/src/steamnetworkingsockets/clientlib/steamnetworkingsockets_connections.cpp#L3727-L3736) |
| ENet | backs off from 500 ms, doubling: sends at 0, 0.5, 1.5, 3.5, 7.5, 15.5 s (arithmetic) | about 31.5 s (arithmetic) | the same connect command | [enet.h L214, L224–226](https://github.com/lsalzman/enet/blob/5a9c537/include/enet/enet.h#L214); [peer.c L417–425](https://github.com/lsalzman/enet/blob/5a9c537/peer.c#L417-L425); [protocol.c L1377–1388, L1507–1508](https://github.com/lsalzman/enet/blob/5a9c537/protocol.c#L1377-L1388) |
| Quake III Arena (id's released engine; Source descends from the first Quake's, so this is a relative, not Source) | every 3 s (`RETRANSMIT_TIMEOUT`) | never while connecting: the timeout applies only once connected | the challenge request | [client.h L33](https://github.com/id-Software/Quake-III-Arena/blob/dbe4ddb/code/client/client.h#L33); [cl_main.c L1493–1513, L1948–1954](https://github.com/id-Software/Quake-III-Arena/blob/dbe4ddb/code/client/cl_main.c#L1493-L1513) |

Not found or not read: the Source engine's own connect retry (`cl_resend`; Valve's developer wiki refused the fetch), Minecraft Bedrock's own client (closed source), Valheim and Factorio. That Valheim uses Steam's networking, so GameNetworkingSockets' 10 s, is inference from it running on Steam; not checked.

RakNet servers have an optional limit of "at most 1 per 100 milliseconds" connections from one address (`SetLimitIPConnectionFrequency`, off by default) and a ban list by address ([RakPeerInterface.h L296–317](https://github.com/facebookarchive/RakNet/blob/1a16989/Source/RakPeerInterface.h#L296-L317)).

## What it means for the design (inference)

- **The shortest budget read is RakNet's, about 6.5 s, and the longest bounded one 31.5 s (ENet).** Restore and resume are two orders of magnitude inside it. A cold start is the game server's own start, and a real world load can be longer than 6.5 s (not measured here). With a hold, a player whose client gave up during a cold start connects on the next try, because the server is up by then; without one the same is true, so for a cold start the hold saves the first try only when the server binds inside the budget.
- **The queue suits the design better than the forwarder.** It is the shape ADR 0023 already chose for TCP, it keeps the client's address (a forwarder shows every player as the node, which breaks a server's per-address limit or ban list such as RakNet's), and nothing stays in the path after the wake. The forwarder's lead is that it needs no kernel module and could run where `nft_queue` is missing, as on the laptop's test VM. The queue's extra 10 to 15 ms is the helper starting `nft`; a netlink call in the agent would not pay it (not measured).
- **Holding versus dropping costs the client one resend interval**: 1 s here, 500 ms for RakNet and GameNetworkingSockets, 3 s for Quake III. Held, the first try connects; dropped, the second does.
- **A restore needs the address back in the namespace.** runsc takes eth0's address when it starts and does not give it back, so the agent must remake (or re-address) the instance's namespace between the checkpoint and the restore. Only remaking was run.
- **Pause and resume is the fastest wake and keeps all memory.** It suits a short idle; checkpoint and restore suits a long one. A paused sandbox also queues its own datagrams, so for a paused instance the hold matters less than the trigger: something must see the first datagram and resume.
- **UDP readiness needs either an answer or knowledge of the workload.** A refusal is reliable with gVisor. Silence is ambiguous: it is what a bound server that ignores the probe gives, what a stopped sandbox gives, and what the start of a sandbox gave for about 40 ms in the one probe timeline taken (Facts), before gVisor's stack was up. `-alive` closes the stopped case. A port that declares a probe the server answers would close the rest.
- **A failed start must be cleaned before the next wake**, or every retry fails at once on the stopped sandbox's name.

## What was not run

- IPv6. The design's instance addresses are IPv6; this ran IPv4 only, the shape of a home port forward.
- A real game server or client. RakNet's schedule was played by the test client (interval, give-up, first size); its size fallback, don't-fragment bit and reply handling were not.
- The node agent and gateway of the first build. The holds are separate programs and the wakes are shell scripts.
- Many clients, a flood from forged source addresses (each first datagram from a new address can start a wake and take 32 places), and a full queue of 1,024.
- The helper dying while it holds packets. With no bypass the kernel drops what it cannot queue; not seen here.
- Images larger than 256 MiB, compressed images, a server with a volume.
- More than three trials a row, or another machine than the spike VM.
- Re-adding only the address to eth0 before a restore, instead of remaking the namespace.

## Surprises

- **`ip netns exec` breaks `runsc run`.** It mounts a sysfs of its own, and runsc then fails with "cannot set up cgroup for root: ... stat /sys/fs/cgroup/memory: no such file or directory". Every wake in the first trial failed this way. Each wake command now runs under `nsenter -t 1 -m`, in the host's mount namespace.
- **runsc takes the namespace's address and keeps it.** While a sandbox runs, eth0 has no IPv4 address, and after a checkpoint a restore into the same namespace has no network.
- **Silence fooled the first readiness rule.** A server that exits at start leaves a stopped sandbox that answers nothing, and the holder took two silent probes for a bound port and delivered the datagrams into it. The `runsc state` check fixed it.
- **A paused sandbox does not lose a datagram.** It is answered on resume.
- **Restore returns in 38 to 52 ms for a 256 MiB server** with its image in the page cache, because it goes on loading in the background; a server that reads all its memory first answered in 102 to 123 ms.
