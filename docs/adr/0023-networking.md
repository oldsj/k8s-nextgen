---
status: proposed
---

# The cluster network: one encrypted encapsulation, L7 for HTTP and gRPC, declared outbound

The mesh is an encapsulation whenever it crosses an IPv4 or NAT underlay, and request metrics, traces, request-rate autoscaling and per-request policy all need something that parses requests ([research/networking.md](../research/networking.md), section 1). A network with no overlay and no proxy layer is therefore not on offer. What can be left out is what Kubernetes puts around them: a plugin interface, a virtual-IP proxy and a sidecar in each pod.

## Decision

### 1. Goal

The cluster network is IPv6-only and encrypted: one encrypted encapsulation between nodes, no CNI plugin and no virtual-IP proxy. HTTP and gRPC get L7 by default, in a small proxy per tenant per node. Other traffic is L4, on the node, by rules in nftables; whether some of them become eBPF programs is a later choice (Consequences).

### 2. Ports are typed by protocol

Each port a workload declares is a record of a number and a protocol.

- **`http` and `grpc` ports get L7 by default:** request metrics, traces, request-rate autoscaling, retries and timeouts, and per-route rules. A workload can turn L7 off for a port.
- **`tcp` and database protocols get L4 by default,** on the node: allow lists built from declared dependencies, load balancing, connection metrics, detecting the first connection to a scaled-to-zero workload, and concurrency signals.
- **The allow lists sit on the node's forward path.** On the caller's node they are keyed by the caller's interface, the target and the port, and on the target's node by the caller's address, the target's interface and the port. Each end blocks on its own, and a changed declaration applies at the latest from the next connection. A list without connection tracking must reject a reply-direction segment that has SYN set and ACK clear, or the target can open connections back to the caller.
- **Load balancing picks a target per connection on the caller's node,** and a target is drained from the callers' maps before it is removed. Removed abruptly, connections opened in the push window failed or waited out a timeout; drained first, 1 in about 43 timed out and none were refused.

**The first connection to a sleeping workload is held, not dropped,** until the instance has resumed.

- A port that already passes through a proxy, an `http` or `grpc` port with L7 on or a route at the gateway, is held by that proxy, which accepts the connection and waits.
- Any other port is held by the node agent on the instance's node: a rule on the forward path sends the SYN to a queue (NFQUEUE), the agent starts one wake for the instance however many SYNs wait, and it releases them when the instance listens. Nothing relays the connection afterwards. The queue has no bypass, so while no agent reads it a SYN is dropped and the client's retransmit tries again; with a bypass the SYN would reach a namespace with no listener and the client would be refused.
- A segment that is not a SYN, sent to a sleeping instance, is answered with a reset, as for an address a node no longer holds, so a client whose connection was open at the sleep reconnects and its SYN is the wake. That rule is an inference by analogy: no source read describes the case, and it has not been run.
- The node wakes an instance it holds without asking the control plane, and reports it afterwards ([ADR 0019](0019-portable-volumes-fencing-and-replication.md) allows this for a node that holds the volume's current epoch and the paired memory image).
- A call to a sleeping workload wakes it, and it sleeps again when idle. No application can hold another workload awake; an application that wants to decide who may wake a workload does so by being the always-on caller in front of it.

Dropping the SYN instead costs the client its first retransmit, 1 s on Linux and Apple systems and 3 s on Windows ([research/evidence-audit.md](../research/evidence-audit.md), item 2; [research/workload-open-choices.md](../research/workload-open-choices.md), sections 1 and 4).

### 3. Where L7 runs

In a proxy per tenant per node, started only when that tenant has HTTP or gRPC instances on that node. It is the edge program that also serves as the gateway ([ADR 0032](0032-each-privilege-is-its-own-program.md)), run inside a sandbox belonging to the tenant; there is no Envoy. The plaintext of two tenants never shares a process.

### 4. Workload identity

Inside the cluster, identity is the node's mesh key plus a per-instance address table.

- **The receiver checks it.** On WireGuard the check is its AllowedIPs: a packet whose source is not placed on the sending node is dropped before the receiving node's network stack sees it. If the mesh moves to IPsec, the check needs an equivalent of its own there, such as each security association's selectors or a rule on the receiving node ([ADR 0024](0024-mesh-transport.md)).
- **The sending node checks it too,** by the interface the packet arrives on. It drops anything from an instance's interface whose source is not that instance's address, and everything from an interface that has no entry yet, apart from neighbor discovery and ARP. Without it, an instance could send with the address of another instance on the same node, and its packets arrived ([research/spike-network.md](../research/spike-network.md)).
- **Short-lived per-workload credentials cover what the mesh does not:** L7, buckets, the gateway and peering. By default they live 12 hours and are renewed hourly, so a cut-off node goes on serving through an outage of up to about 11 hours; a tenant can shorten them.
- **A node can obtain addresses and credentials only for instances placed on it.**

### 5. Mesh topology

A node learns only the peers its placements require. Tunnels open on demand. Endpoints and keys are cached on the node, so a cut-off node can still reach peers it already knows; a peer it has never needed requires the control plane. Blind relays are used only where NAT requires them.

### 6. Addresses

- **Each cluster has a random ULA /48** ([RFC 4193](https://www.rfc-editor.org/rfc/rfc4193.html)), and a delegated global prefix is a per-cluster option. Its global ID comes from the root tenant's identity, so nothing new is stored. A prefix collision is detected and refused when peering, and would be harmless anyway, because peering goes gateway to gateway.
- **Each instance has its own address,** which follows it through live moves and is pushed to peers as a route. It comes from the instance's identity, in subnet 1, checked against live instances, written on the instance and kept across generations. Each node also holds an address, in subnet 0, which is the source of the node's own traffic into the mesh.
- **An instance's only IPv6 route is the cluster prefix,** through its node, with one exception: an attached network (part 11). With a default route, IPv6 connections from an instance to the internet hung until the client's timeout; with the prefix alone they fail at once, and names fall back to IPv4.
- **Addresses carry no tenant bits.** Tenant boundaries are enforced by declared dependencies and offers. The control plane chooses every address and tells each node its own and its instances'.

### 7. IPv4

**The cluster's internal network is IPv6-only, carried inside the mesh tunnels.** The tunnels run over any underlay whose path carries at least 1,340 bytes of IPv4 (1,360 of IPv6), including IPv4-only networks and NAT. Below that the inner IPv6 network cannot exist, because Linux refuses IPv6 on a link under 1,280 bytes. WireGuard sends its packets without DF, so a path that drops fragments silently loses every packet above its size. The agent therefore measures each peer's path MTU and whether fragments pass, sets the MTU of the routes via that peer to the path minus the tunnel's overhead (60 bytes over IPv4, 80 over IPv6), and refuses a peer below the floor with that reason ([research/spike-network.md](../research/spike-network.md)).

**Outbound IPv4.** Each instance also gets a node-local IPv4 address that its node SNATs for outbound traffic to the internet and to private IPv4 networks. The addresses are 198.18.128.0/17, half of what RFC 2544 sets aside for measuring network devices, which a home or an office has no reason to use. An instance has its address and its default route from its start, whatever it declares, so a changed list of destinations changes nothing inside it. NAT64 is used only on nodes with no IPv4 at all.

**IPv4-only software that calls another workload** gets a node-local IPv4 alias for that declared dependency, translated by the node. The kernel's NAT cannot translate between address families, so the translation is either a relay in the node agent or a kernel translator; which one is open (below).

**Software that listens only on IPv4 is reached through a relay that its port asks for.** A port declared `ipv4: true` is answered at the instance's IPv6 address by the node's edge program, which opens a connection to the port over the instance's node-local IPv4 link. TCP only at first.

- **Who may call the port is still checked by the node's rules, before the relay.** A connection that they let through is then turned, by address translation, to one socket that the agent opened for the relay at port 1021 of the node's address, and the relay reads from the kernel which instance and port it was for. One socket for all, and not one at each instance's address and port, since a program of the node that listens on every address would keep the relay from a port of the same number.
- A connection stays with the execution it was opened to while a new generation takes over.
- **Its limits:** 2,000 connections on a node, 250 of one caller, 1,000 of the node itself with its gateways, 500 to one instance, and at most an instance's even part where more than four have relayed ports. What is over that is reset. One caller begins 1,000 at once and then 200 a second, and what is over that waits. Cost: no part of it is kept for each tenant, so eight callers, of one tenant or of several, can fill it.
- An application that does not answer shows as a connection that is accepted and then reset, not as one refused, and when the relay ends, so does every connection it carries.
- **It is never turned on by itself,** because the application then sees every caller as the node, and an application that trusts a sign-in header from its gateway's address would trust every caller. The plan says so (W0110) when the workload also has a route with sign-in, whichever of the two is written last.
- Without the line, an instance whose declared port accepts only IPv4 is not ready, and its diagnosis (R0110) prints the line to add.

The gateway accepts IPv4 inbound.

### 8. Outbound is declared

- **A workload declares a list of external destinations,** each a name, an IPv4 prefix or `internet`, with a port, TCP only for now. An instance reaches only what it declares, an empty list reaches nothing, and the plan lists every external destination a workload can reach. `internet` means public addresses only; a private network is reached only by declaring its prefix.
- **A name is looked up through a resolver on the node.** It gives an instance the IPv4 addresses of the names that the instance declares, and says of any other name, to any instance, that it does not exist. It says so at once and asks no one: a question that the node's rules refused would leave most applications waiting for their own timeout.
- **Of the addresses a name has,** an instance is told those that are public or inside a prefix the same workload declares on that port, and each is open to it before the answer is sent. An answer holds for as long as its records say, at least 30 s and at most an hour, and the address stays open 5 s longer.
- **Never reachable:** the node's own addresses, the instance pool, loopback, link-local, multicast and reserved ranges.
- A removed destination or an expired name stops new connections; connections already open continue.
- **What is refused is refused at once,** with a reset for TCP, and alike whether the address is another instance's, nobody's, the node's or on another node, so a refusal tells nothing.
- **Enforcement is a tenant setting, on by default,** and `outbound: open` turns it off.

### 9. Peering

Traffic between clusters goes gateway to gateway, with per-workload credentials signed by the origin cluster's authority. Meshes are never joined across clusters.

### 10. Exits

A workload can declare an exit: a tunnel to an outside VPN provider that carries all its outbound traffic.

- **The node holds the tunnel, outside every instance:** a kernel WireGuard device on the node, with the provider's key. The node sends the workload's interface into the tunnel by routing rules with an `unreachable` rule behind them, and drops in nftables any traffic from that interface to anything but the tunnel, or to the node itself.
- **A workload that declares an exit has no other way out,** and the guarantee does not rest on a rule inside the instance. Each of the two layers holds alone, for IPv4, IPv6 and name lookups. Lookups, sent to the node's resolver address, are forwarded through the tunnel to the provider's resolver.
- While the tunnel is down, or its device is gone, nothing of the workload's leaves the node, and traffic resumes when the tunnel is back, with no restart of the instance.
- Several workloads on one node can share one exit, and then share the tunnel's address at the provider. No instance holds a tunnel device or a privilege for it, so an exit runs in either isolation class.

Shown in the Sandbox class with runsc's default flags, on one VM, in network namespaces, by rules written by hand, with a WireGuard peer standing for the provider ([experiments/x2-wireguard-exit](../../experiments/x2-wireguard-exit/README.md)). Not run: a real VPN provider, a real NAT or a path with an MTU below 1,500 bytes, the provider's key rotation or a change of its endpoint, more than one exit on a node, and connections from outside through the exit, such as a forwarded port.

### 11. Attached networks

An admin declares a network outside the cluster that exists on certain nodes, such as a VLAN. A workload with a grant attaches to it with a fixed address, on an interface of its own beside the cluster one.

- **Traffic on an attached network does not pass the node's call rules:** the workload can reach everything on that network and be reached on every port it listens on. The plan says so in plain words, and cannot list what the workload talks to there. The grant to attach is what limits it.
- Only nodes that have the network can hold the instance, and its address there moves with it.
- It exists for software that must be on the same network segment as the devices it serves, such as home-automation software: discovery by multicast (mDNS, SSDP) does not cross a router, and devices call back to the address they discovered ([research/sandbox-passthrough.md](../research/sandbox-passthrough.md), sections 1 and 6). A workload that only fetches from devices on such a network uses a declared outbound call and needs no attachment.

### 12. Members

Members are people who sign in through the gateway; who may use a route and where it is reachable from are separate settings ([ADR 0025](0025-sign-in-and-route-reach.md)). Being a node on the mesh grants nothing there. Joining the mesh as a node and reaching a private route are separate grants.

### The rules on a node

- **They are one nftables table, with a small one for ARP beside it,** filled in one transaction before the link they are for is there. The agent replaces the whole.
- **What a link sends is judged once, on its way in,** before the node looks up where it goes. A false source is dropped before anything reads the packet, connection tracking included.
- **What passes with no connection of its own is held as closely,** since its content would carry words from one tenant to another: neighbor discovery reaches the node's end of the link and nothing beyond, and an ICMP error passes only if the connection that it quotes is the sender's own. In ARP a link speaks for its own address alone: the machine has one table of neighbors for all links, and one instance's false ones filled it.
- **If a table cannot be loaded, the one before stays,** nothing new starts, and the node does not report the set as applied. If another program takes the table away, as a firewall that is loaded again does, the agent hears of it from the kernel and puts it back; until then what the machine forwards is open to instances, for 10 to 20 ms on the test machine (`net.sh`). A connection that was opened meanwhile ends when the table is back.
- **Another table's drop wins over our accept,** whatever the order. The agent changes no table but its own; it says in its log which chains of others drop what they do not name.
- **A changed call reaches a running instance without a restart.** The rules change within a second, and the callee's name is added to the instance's hosts file, which the node rewrites in place.
- **The machine's forwarding is turned on when an instance first declares a call or a destination,** after the rules are loaded, and off when the node has nothing left. Where the agent turned it on, nothing but instances' packets is forwarded. That guard is strict: another program that needs forwarding, and starts after the agent turned it on, is stopped by it. On a machine that forwarded before, there is no guard and nothing is turned off. Links that learned their route from the network keep it (`accept_ra` 2 while the machine forwards).

**Two executions of an instance share its one address while a new generation takes over** ([ADR 0028](0028-evidence-outcomes-and-watches.md)). The connection-tracking mark of each connection holds a number of the execution that opened it and of the one it was opened to, and where an address is shared the packet's own mark, set from it, chooses the link. So an open connection stays with the execution it was opened to, the newer one can call others before anything is sent to it, and no request is lost over the change. The older one is asked to end one second after the newer took the address. The packet's mark is cleared once its way is chosen, since other software on a machine gives marks a meaning. An execution that is over loses its place in the network before anything else is given back, so what cannot be given back at once has nothing open to it.

**What one execution may take of the machine's connection-tracking table:** a sixteenth of it open at once. The kernel keeps a connection for a while after it is over and does not count it, so an execution may also begin only a sixteenth at once and after that a tenth of it each second, and a TCP connection that is over is kept for 10 s and not for 120. It may send the resolver 100 datagrams a second, and over TCP the resolver answers it 200 questions at once and then 100 a second. A tenant's executions on a node together may have an eighth of the table open. They may begin a sixteenth at once, and in every 10 s another sixteenth, which is as long as what is over is kept. So a tenant holds a quarter of the table at most, and four such tenants could fill it.

**The ports toward one destination are shared as well.** All instances leave a node with its one address, which has 64,512 ports toward one destination address and port, however large the table is. Of those a tenant has the same parts: about 8,000 connections open from one node to one destination, about 400 new ones a second once it has begun 4,000 at once, and never more than a quarter of the ports. They are counted for a 64th of all addresses together, by the last six bits, so a tenant that uses very many of two such addresses is stopped earlier.

**Port 53 of a node is the resolver's or closed.** The rules let an instance reach it only while the agent holds the resolver's sockets, so a name server that the machine has there itself is never asked. When a resolver ends, the next gets sockets that no earlier one had.

### Between two nodes

- **WireGuard's allowed addresses are a third check,** after the caller's node and before the callee's. Each of the three drops an undeclared call alone, shown on two real machines in the first build. One independent pass there found no defect: with root on one node, its agent stopped, its own rules removed and its allowed addresses widened, the other node's rule and its WireGuard check left reachable only the instance and port a declared call names.
- **A node publishes its WireGuard key only when it finds `wg` and the kernel's module,** and the key is its promise to enforce the path. It applies its peers and rules from each set only when they changed, and with no peer it makes no device, table or socket. An agent that stops leaves the device, its peers and its rules in place, and one that starts again changes nothing until a set says otherwise.
- TCP's segment size across the mesh is clamped to the device's MTU less 60.
- **A route's backend on another node carries its readiness as its node last reported it,** and the gateway counts it ready only while an applied peer allows its address.
- **A node cut from the control plane keeps its path:** declared calls across go on, and its session expires as for any silent node. But a route's backend there counts as ready only while its node's last report is under 15 s old, so the route stops answering through the gateway while the backend still runs.
- **A path cut while the node link is up is not seen by the control plane:** the node stays in session, its path reads ready, and every call across fails. Each agent logs one line for a peer in use, once it has had no handshake past WireGuard's refusal of the session's keys, and nothing else says so.
- A removed call leaves both nodes' sets, and an open connection across stops with it. A removed node's peer leaves every other node's device, and its old key gets no handshake. An instance moved with its address is never on a local interface and in a peer of the same node at once.
- **Every move of an instance is a route change pushed to the nodes that hold a route to it.** Between VMs on one laptop, new connections reached the new holder 6 to 36 ms (median about 14) after the route landed on the caller's node. An open TCP connection survives a move only if its state moves with the instance; one that does not is reset or closed.
- **Until the change lands, the old node can still claim the address** ([ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md)), and a lagging caller still sends to the old node. The old node rejects mesh traffic for an address it no longer holds, with a TCP reset, or an ICMPv6 error with the kernel's rate limit raised, until every peer has applied the change. A plain ICMPv6 error is rate-limited (30 sent, about 4,200 suppressed), so without the reset a busy caller waits for its own timeout.

## Considered Options

- **No overlay and no proxy layer.** Rejected: the mesh is an encapsulation, and request metrics, traces, request-rate autoscaling and per-request policy need L7.
- **One shared L7 proxy per node, as Cilium runs Envoy.** Rejected: every tenant's plaintext meets in one process, and a bug in it crosses tenants.
- **A proxy per instance.** Rejected: its memory is paid by every instance, which is the sidecar cost this design avoids.
- **L7 only at the gateway.** Rejected: traffic between workloads would lose request metrics, traces and the request-rate signal.
- **Per-workload certificates on every connection, as Istio's ztunnel does.** Rejected for traffic inside the cluster: the node holds those certificates too, so they are no stronger against a rooted node than the address table, and they add a handshake to every connection. They are kept where the mesh does not reach.
- **A full mesh.** Rejected: pairs grow with the square of the node count, every join, leave and route change fans out to every node, and a laptop that joins is reachable from every node.
- **Addresses that contain the node, as on Fly.io.** Rejected: a live move changes the address and breaks open connections.
- **Tenant bits in addresses.** Rejected: offers across tenants would need an exception list in the kernel, and the check would repeat what declared dependencies already enforce.
- **The old node forwards traffic for a moved address to its new node.** Rejected: the receiver's source check drops packets forwarded with another node's instance address, so forwarding can never deliver.
- **Holding the first connection in eBPF.** Rejected: an eBPF program can only pass or drop a packet, and dropping the SYN adds the client's retransmit, about a second, to every wake.
- **An NFQUEUE hold by the node agent for every port.** Rejected for ports that already pass through the tenant's proxy or the gateway: that proxy accepts the client's connection anyway and can wait there, as Neon's and Fly's proxies do. The research reads the systems that keep a holder in the path as those that have a proxy there for other reasons, such as sign-in, routing and TLS, which is an inference ([research/workload-open-choices.md](../research/workload-open-choices.md), section 1).
- **The tenant's proxy accepts every first connection and relays it.** Rejected: every byte of a woken L4 connection would pass through the proxy for its life, and the tenant's proxy would have to run wherever such connections are held, not only where the tenant serves HTTP. Where no proxy is in the path for other reasons, the systems read get the waker out of the way: Knative's activator leaves once an instance exists, and systemd passes the listening socket itself to the service ([research/workload-open-choices.md](../research/workload-open-choices.md), section 1).
- **NAT64 with DNS64 for outbound.** Rejected: GitHub and GHCR had no IPv6 when checked, DNS64 breaks DNSSEC validation, and IPv4 literals need a translator in the instance anyway.
- **Dual-stack inside the cluster.** Rejected: two address families everywhere. Per-instance IPv4 egress and per-dependency aliases meet the need of IPv4-only clients; IPv4-only listeners are covered in part 7.
- **A diagnosis only for software that listens only on IPv4**. Rejected: software that cannot be told to listen on IPv6 then does not run at all. **A translation in the kernel** for the same case. Rejected: nftables cannot translate between address families, and a module of its own on every node is a large price for a few old programs ([research/node-edge-open-questions.md](../research/node-edge-open-questions.md), section 4). Cost of the relay taken: a copy through user space on the callee's node, and the caller's address is lost.
- **Outbound open by default.** Rejected: the plan could not say what a workload can reach outside the cluster.
- **One interface, with the gateway present on the device network and relaying discovery, instead of an attached network.** Rejected: relays work for some discovery protocols and fail for others, and a device pairs with the address it sees, not the workload behind the relay.
- **A Helper inside each instance that holds the tunnel, instead of an exit.** Rejected: every such instance would need the privileges a tunnel needs, and the block on other traffic would be a rule inside the instance, which the instance can change.
- **An exit as a workload of its own that holds the tunnel and carries other workloads' traffic.** Rejected for the Sandbox class, where both ways of giving it a tunnel failed. A WireGuard device made by the node and handed to the sandbox carried downloads at about 1.2 Gbit/s but stalled uploads, never sent again after the device was reset until the sandbox restarted, and left a second sandbox in the namespace no network. A WireGuard client inside the sandbox needs `CAP_NET_ADMIN`, which the agent cannot grant; the packaged and current clients failed to start, and a 2023 client changed in two places ran but stalled downloads ([experiments/x2-wireguard-exit](../../experiments/x2-wireguard-exit/README.md)). In the MicroVM class it was not tried. Forwarding another workload's traffic through such an instance was not run in any class.
- **One mesh joined across clusters.** Rejected: address-based identity cannot cross a trust boundary, because one cluster cannot check another's placements.

## Consequences

- Request metrics and traces exist for HTTP and gRPC ports that keep L7 on. Other ports get connection metrics, and no request metrics.
- The project maintains an L7 proxy, in the edge program, and an L4 data path, set by the node agent. The proxy's memory is paid per tenant per node, not per instance and not once per node. An estimate from published figures, not a measurement, puts it at about 35 MiB for the proxy, from figures for Caddy, plus about 20 MiB for its sandbox: about 2.6 GiB at 50 tenants on one node and 26 GiB at 500, against about 1.75 GiB for one shared Envoy carrying the connections of the same 500 tenants ([research/evidence-audit.md](../research/evidence-audit.md), item 7).
- - **The rules are nftables with connection tracking for replies.** An eBPF form of the source check was measured; one of the allow lists, the load balancer and the IPv4 translation has not been built. eBPF comes with the MicroVM class, whose tap traffic nftables does not see on output. Cost: connection tracking on every instance packet, with its table limits; an IPv4 alias needs the relay or Jool; and the rules are written twice when eBPF follows ([research/spike-network.md](../research/spike-network.md)). On one node, the cost of either form of allow list to veth-to-veth throughput was within the noise: two runs with no rules differed by 18%.
- There are two wake paths in the end. The node agent's hold comes first, with serverless Postgres; the proxy's arrives with the per-tenant proxy. On one node, a Postgres instance in the Sandbox class answered its first connection 60 to 130 ms after it arrived with the memory image in the page cache, and in about 0.4 to 0.5 s from disk, through either an NFQUEUE hold or a proxy; the two differed by about 5 ms. A capture showed one SYN per connection, with no retransmit, and when the SYN was dropped instead, the first answer took 1.04 s ([research/spike-sandbox-postgres.md](../research/spike-sandbox-postgres.md)).
- The hold was measured with the client on the instance's own node, on one amd64 node that is itself a VM, with the rule on the client kernel's output hook. A caller on another node retransmits its SYN after a second, so the hold expects two SYNs for one connection. That is an inference from the kernel's source, which skips a retransmit while the earlier copy is still queued on the same machine; a caller on another node, a caller across the mesh and a guest behind a tap have not been run ([research/workload-open-choices.md](../research/workload-open-choices.md), section 1).
- While the agent is down or restarting, every wake waits at least the client's retransmit. A queue holds 1,024 packets by default and drops beyond that, so a burst of first connections above it falls back to retransmits. UDP is not covered.
- What would overturn the hold: a forward-path hold that fails for a caller on another node or for a MicroVM instance's tap, whose ports would then be held by a relay; or a relay measured at no cost that matters for a long-lived Postgres connection, for example spliced in the kernel, which would make one path simpler than two.
- The agent owns the MTU of each peer's routes, and two nodes whose path is under the floor cannot be peers; the agent says why.
- Blocking outbound by hostname needs name-aware filtering on the node, which allows the addresses a declared name resolves to. Imported Kubernetes configuration has no outbound declarations, so import has to infer them or set outbound open and say so in the plan.
- A workload that declares an exit has no outbound traffic while its exit is down, by design. They leave through a tunnel on its own node, so every node that runs such a workload holds the provider's key and a tunnel to the provider.
- An attached network is outside the cluster's call rules, so declared dependencies, the address table's source checks and the plan's list of what a workload reaches do not cover it. In the Sandbox class, an experiment on one VM gave an instance that interface: a veth made in the instance's namespace before runsc starts, its other end on a bridge, is taken by runsc's default flags beside the cluster interface with the fixed addresses and hardware address the node set, and unicast, mDNS, SSDP and broadcast pass both ways with nothing crossing between the two interfaces. A macvlan on a VLAN works only with `allmulticast` set; an ipvlan does not. Two conditions hold for every shape: the sandbox sends no group joins, so a snooping switch with a querier stops sending most groups to it unless the node speaks for it; and a send that names no interface leaves by the cluster interface unless the node gives the namespace routes for multicast and broadcast on the attached one. Not run: a real switch, TCP, and the MicroVM class ([experiments/x4-second-interface](../../experiments/x4-second-interface/README.md); [research/sandbox-passthrough.md](../research/sandbox-passthrough.md), sections 1 and 6).
- A cluster can peer only through a gateway. Peering needs per-workload credentials from the origin cluster's authority before any traffic crosses.
- The transport and its keying are decided in [ADR 0024](0024-mesh-transport.md). Which nodes may run which tenants is decided in [ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md).

## Open

- **How an IPv4 alias is translated.** Forced: nftables cannot translate between address families. A relay in the node agent works and keeps the caller's own IPv6 address, and added 0.16 ms per round trip in pods on one machine. Jool SIIT works in the kernel with an explicit address map, but only from a second IPv6 address of the caller: mapping to the caller's own address breaks its native IPv6 connections to the same target. Option A: the relay. Cost: every byte of an aliased connection passes through a process on the caller's node. Option B: a kernel translator (Jool SIIT), with the relay where the module cannot be loaded. Cost: an out-of-tree kernel module to track against every kernel the project ships, as DRBD is; a second IPv6 address per aliasing instance, placed with it and in its node's AllowedIPs at the target's node; and target allow lists that accept that address as the caller. Option C: NAT46 in eBPF. Cost: not built or tested, and maintained by this project.
- **Holding a first UDP datagram while a workload wakes.** The waker must keep the datagram until the instance can read it. systemd does this by passing the listening socket itself to the service, and no proxy that holds UDP for a sleeping service was found ([research/sandbox-passthrough.md](../research/sandbox-passthrough.md), section 5). An experiment on one VM showed two ways that work for the Sandbox class: a forwarder on the node, and the kernel's packet queue, each held a client's first datagram while a stopped server woke and delivered it, so the client needed no resend. A resume answered in about 10 to 25 ms and a restore of a 256 MiB server in about 40 to 120 ms from the page cache; a cold start fits only when the server binds before the client gives up. The queue keeps the client's address and the forwarder shows the node's. IPv4 only, a test client and server ([experiments/x3-udp-wake-hold](../../experiments/x3-udp-wake-hold/README.md)). Option A: the packet queue, as for TCP. Cost: a queue holds 1,024 packets by default and drops beyond that. Option B: a forwarder in the agent. Cost: the server sees the node's address, not the client's.
- **A port the exit's provider forwards to the workload.** Forced: some providers forward one port from their side to the tunnel's address, and change it over time, and a workload such as a download client needs to know it. With the tunnel on the node, the provider's port reaches the node, not the instance. Option A: the node forwards that port to the one workload that declares it, and publishes the number where the workload can read it. Cost: one workload per exit and node can have the port, and the agent speaks the provider's port protocol. Option B: no forwarded port. Cost: software that needs one is slower or cannot accept connections. Not run.
- **IPv6 egress with a delegated global prefix.** Forced: an instance's only IPv6 route is the cluster prefix, so with a ULA prefix its IPv6 never reaches the internet, and outbound goes over its node's IPv4 SNAT. Option A: the same with a delegated global prefix. Cost: destinations reachable only over IPv6 cannot be reached. Option B: with a delegated global prefix, an instance gets a route to the internet through its node, under the same outbound declarations. Cost: outbound rules for IPv6 as well as IPv4, and a cluster whose instances reach the internet differently depending on its prefix.
- **How long a cut-off node keeps a stale address mapping.** Forced: a cut-off node keeps its cached endpoints, keys and address mappings so that it can still reach peers it knows ([research/access-and-delegation.md](../research/access-and-delegation.md)). Option A: a bound, after which a cut-off node stops trusting mappings it has not refreshed. Cost: a long outage cuts the node off from peers it could still reach. Option B: no bound until the control plane returns. Cost: for the whole outage the node may attribute an address to an instance that no longer holds it.

## Not built yet

One node's network is built: calls between instances on it, declared outbound with the resolver, the relay for `ipv4: true`, and the rules above. Ports are `tcp` only. Not built:

- **The path between nodes:** the mesh, its peers and keys, addresses for nodes, the MTU measurement, relays, and backends on another node ([rewrite/PLAN.md](../../rewrite/PLAN.md), M3). No tunnel has crossed a real NAT, and no path with a small MTU, such as PPPoE, has been tried.
- **L7 for calls between workloads,** the per-tenant proxy, load balancing, drains, and per-workload credentials.
- **Holding a first connection,** with scale to zero.
- **`outbound: open`, IPv6 destinations, IPv4 aliases, NAT64, exits, attached networks and peering.**
