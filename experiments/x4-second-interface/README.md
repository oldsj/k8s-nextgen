**Yes, in shape (a): a veth `eth1` for the attached network in the workload's namespace, made by the node before runsc starts, with its other end on a bridge that stands for the devices' network. runsc's default flags take it beside the cluster interface `eth0`, with the node's fixed addresses and hardware address. Unicast (IPv4, IPv6, link-local), mDNS (224.0.0.251 and ff02::fb), SSDP and broadcast arrive on it and leave from it; SSDP and python-zeroconf discovery work both ways; `eth0` goes on working, and nothing crosses between the two. A second sandbox on the same network works, and a restart keeps the hardware address. The checks inside it run as an unprivileged user with no capability. Two conditions apply to every shape. The sandbox sends no IGMP or MLD joins, so a bridge or switch that snoops with a querier present stops sending most groups to it unless the node marks its port. And a send that names no interface leaves by `eth0`'s default route, unless the node gives the namespace routes for multicast and broadcast on `eth1`.**

The other shapes:

- **(b) A macvlan on a VLAN of the node's NIC: yes, with `allmulticast` set on the macvlan.** Without it, no multicast arrives, and neither does IPv6 unicast to a peer that has not yet learned the sandbox's hardware address. With it, every check passes as in (a), including a second sandbox and a restart.
- **(b) An ipvlan on the same VLAN: no.** runsc takes it, but no unicast passes either way, and its hardware address cannot be set.
- **(c) `--network=host`: not built**, because (a) and (b) answered the question.

# X4: an attached network's interface in a gVisor sandbox

The question comes from [ADR 0023](../../docs/adr/0023-networking.md), item 11 ("Attached networks"): a workload with a grant gets "a fixed address, on an interface of its own beside the cluster one", for software that finds devices by multicast. The ADR's consequences say "how each isolation class gives an instance that interface has not been shown; multicast discovery end to end inside a gVisor sandbox could not be verified", and [the research note](../../docs/research/sandbox-passthrough.md), section 1, lists "mDNS or SSDP end to end in a sandbox" as not verified. This experiment answers both for the Sandbox class.

Everything runs on one machine, in network namespaces and devices whose names start `x4`, with test addresses only. Nothing touches the machine's own interfaces or routes.

```text
  cluster side                      x4node: stands in for the node     devices' network
  x4wN: eth0 10.79.0.(N+1)/32 ── x4hN 10.79.0.1, fe80::1, fd79::1
        fd79::(N+1)/128               (an echo server on :7777)
        eth1 172.29.77.(49+N)/24 ─ (a) x4bN ─ bridge x4br ─ x4d0 ──── x4dev: eth0 172.29.77.10/24
        fd29:77::(49+N)/64         (b) macvlan x4mN on x4up.77 ─ x4up ─ x4dev: eth0, eth0.77
        fe80::(49+N), MAC 02:00:00:77:00:(49+N)                         fd29:77::10, fe80::10
```

- **The workload's namespace** (`x4w1`, and `x4w2` for a second sandbox) is made as `internal/agent/netns` makes one: a veth `eth0` with a /32 and a /128, an IPv4 default route through 10.79.0.1 and only the cluster prefix for IPv6, through fe80::1. Beside it the node makes `eth1`, before runsc starts: the hardware address 02:00:00:77:00:50, `addrgenmode none` (so the kernel adds no link-local address of its own), the addresses 172.29.77.50/24, fd29:77::50/64 and fe80::50/64, and no default route.
- **The devices' network** is a bridge `x4br` in (a) and a VLAN, 77, in (b). In (b) `x4up` is a veth that stands for the node's NIC, carrying the VLAN as a trunk. The bridge and the VLAN device have no address: the node is not on the devices' network.
- **The peer**, `x4dev`, is a device on that network: 172.29.77.10, fd29:77::10 and fe80::10, with an echo server.
- **The checks** run inside the sandbox with `runsc exec` as user 65534 (`nobody`), whose `CapEff` is 0, on ports above 1024. They use two small tools: `x4mc` (Go, standard library only: echo, ask, multicast listen and send, an SSDP device and an SSDP search) and `x4zc.py`, which registers and browses a service with [python-zeroconf](https://pypi.org/project/zeroconf/0.154.1/), the mDNS library Home Assistant uses.
- **"Nothing crosses"** is checked four ways: a capture on the devices' network while the sandbox talks to the node; a capture of what the node's end of `eth0` receives while the sandbox sends multicast and broadcast; the peer routing the cluster side through the sandbox's `eth1` address; and the node routing the devices' network through its `eth0` address.

## What was run

**Machine.** The spike VM: Ubuntu 24.04.5 LTS, kernel 6.8.0-155-generic, 4 vCPUs.

**Software.** runsc release-20261130.0, the release the first build is checked against. iproute2 6.1.0, tcpdump 4.99.4, jq 1.7 and Python 3.12.3, already on the VM. `setup` downloads two pinned wheels, python-zeroconf 0.154.1 and its one dependency ifaddr 0.2.0, checks their SHA-256 and unpacks them into the work folder; nothing is installed. Home Assistant's zeroconf integration asks for 0.154.0 ([its manifest](https://github.com/home-assistant/core/blob/dev/homeassistant/components/zeroconf/manifest.json), read December 2026). `x4mc` is built on the laptop with Go 1.26.5.

**runsc flags.** As in X2 and X3: the agent's flags are its own `--root` and `--overlay2=root:self,size=...`, and the rest is runsc's default (systrap, `--network=sandbox` in a namespace of the sandbox's own). Here: `runsc --root <state> --overlay2=root:memory run --detach --bundle <bundle> <id>`, with the image a read-only bind of the VM's root filesystem. The bundle comes from `runsc spec -- sleep infinity` with the namespace's path put in, and keeps that spec's three capabilities. No flag was added for `eth1`.

**Commands.** From this folder, on the laptop; the machine is `MICROVM_SSH` in `experiments/local.env` (`X4_ENV` names another file):

```sh
./run.sh setup   # build x4mc, copy it and x4zc.py, fetch the wheels, bind the image
./run.sh a       # shape (a), with snooping, a second sandbox, a restart, multicast routes
./run.sh b       # shape (b): macvlan without and with allmulticast, then ipvlan
./run.sh clean   # remove everything, unload the modules the runs loaded
./run.sh all     # the four in order
```

Each check prints one `RESULT` line. A multicast or broadcast check sends three datagrams, 100 ms apart. The record is one run of `a` and one of `b`, then one run of `all` from clean that gave the same results.

## Results

"3 of 3" counts datagrams received. "eth0: 0" means the capture of what the node's end of `eth0` received from the sandbox saw none of them.

| Check | (a) two veths | (b) macvlan | (b) macvlan, allmulticast | ipvlan (l2) |
|---|---|---|---|---|
| runsc starts with `eth1` | yes | yes | yes | yes |
| `eth1`'s hardware address inside, and as the peer sees it | 02:00:00:77:00:50 | the same | the same | the parent's; setting one is refused ("Operation not supported") |
| `eth1`'s addresses inside | all three | all three | all three | all three |
| Addresses left on the Linux side of the namespace | none | none | none | none |
| Peer to sandbox, UDP: IPv4, IPv6, link-local | yes, yes, yes | yes, no, no | yes, yes, yes | no, no, no |
| Sandbox to peer, UDP: IPv4, IPv6, link-local | yes, yes, yes | yes, yes, yes | yes, yes, yes | no, no, no |
| Multicast in: mDNS 224.0.0.251, SSDP 239.255.255.250, mDNS ff02::fb | 3, 3, 3 of 3 | 0, 0, 0 | 3, 3, 3 | 0 for mDNS v4; with allmulticast 3 (v4) and 3 (v6) |
| Broadcast in: 255.255.255.255, 172.29.77.255 | 3, 3 | 3, 3 | not rerun | not run |
| Multicast out with the interface set (`IP_MULTICAST_IF`): mDNS v4, SSDP, mDNS v6 | 3, 3, 3; eth0: 0 | 3, 3, 3; eth0: 0 | not rerun | 3 for mDNS v4; eth0: 0 |
| Multicast out from a socket bound to `eth1`'s address, no interface set | 3; eth0: 0 | 3; eth0: 0 | not rerun | not run |
| Multicast out, nothing set: 224.0.0.251 | 0; **eth0: 3** | 0; **eth0: 3** | not rerun | not run |
| Multicast out, nothing set: ff02::fb | refused, "network is unreachable" | the same | not rerun | not run |
| Broadcast out: 172.29.77.255; 255.255.255.255 bound to `eth1`'s address | 3, 3; eth0: 0 | 3, 3; eth0: 0 | not rerun | not run |
| Broadcast out: 255.255.255.255, not bound | 0; **eth0: 3** | 0; **eth0: 3** | not rerun | not run |
| SSDP: the sandbox searches and the peer answers; the sandbox's NOTIFY; the peer searches and the sandbox answers | yes, yes, yes | not run | yes, yes, yes | not run |
| python-zeroconf: each finds the other's service, with the right address | yes, yes | not run | yes, yes | not run |
| `eth0`: the sandbox reaches the node over IPv4 and IPv6 | yes, yes | not run | yes, yes | not run |
| Cluster-side packets seen on the devices' network meanwhile | 0 | not run | 0 | not run |
| Through the sandbox: peer to its `eth0` address (v4, v6), peer to the node, node to its `eth1` address, node to the peer | no answer to any | not run | no answer to any | not run |
| A second sandbox: the peer's mDNS reaches both; sandbox 1 reaches sandbox 2 by unicast and by mDNS | yes, yes, yes | not run | yes, yes, yes | not run |
| A restart (the namespace made again, the same MAC): the peer reaches it; the hardware address it sees | yes; the same | not run | yes; the same; mDNS in 3 of 3 | not run |

In the (b) macvlan column the IPv6 ping from the peer passed although the peer's UDP ask to the same address did not. The ping ran after the sandbox's own sends to the peer, which gave the peer the sandbox's hardware address. Inference: the peer's neighbour solicitation goes to a multicast address, which the macvlan drops without allmulticast; once the peer knows the address it needs no solicitation.

### The node's settings, in (a)

- **`rp_filter`** strict in the workload's namespace (`all` and `eth1` set to 1): mDNS still arrives, 3 of 3. runsc takes the packets with a packet socket before the kernel's IP layer.
- **IGMP and MLD.** While the sandbox joined 239.255.255.250 and ff02::fb, a capture of what the node's end of `eth1` received saw 0 membership reports. runsc builds its network stack with IGMP and MLD off (see Sources), so the sandbox never tells the network which groups it wants.
- **Snooping with a querier.** The Linux bridge snoops by default (`mcast_snooping 1`) but has no querier (`mcast_querier 0`), and with no querier it floods all multicast; that is the state of the table above. With the bridge's own querier on and another member of 239.255.255.250 on a second port (a Linux socket in `x4o`, which does send reports), the bridge's group table listed only that port for the group, after a 12 s wait for the first query round. Then:

  | State | SSDP 239.255.255.250 to the sandbox | mDNS 224.0.0.251 to the sandbox |
  |---|---|---|
  | Querier on, another member joined | 0 of 3 | 3 of 3 |
  | The sandbox's port a router port (`bridge link set dev x4b1 mcast_router 2`) | 3 of 3 | not rerun |
  | A permanent group entry for its port (`bridge mdb add dev x4br port x4b1 grp 239.255.255.250 permanent`) | 3 of 3 | not rerun |
  | Snooping off (`ip link set x4br type bridge mcast_snooping 0`) | 3 of 3 | not rerun |

  The other member got all 12 SSDP datagrams. 224.0.0.x is never snooped and always flooded, which is why mDNS over IPv4 still arrived; Linux's bridge does the same for every IPv6 group but ff02::1 (see Sources), so with an MLD querier ff02::fb would not arrive either. That last part was not run.
- **Routes for multicast and broadcast on `eth1`.** With `224.0.0.0/4 dev eth1`, `255.255.255.255/32 dev eth1` and `ff00::/8 dev eth1` added in the namespace before runsc starts, runsc copies them, and the sends that name no interface go out of `eth1`: 224.0.0.251 3 of 3, ff02::fb 3 of 3, 255.255.255.255 3 of 3, and 0 on `eth0` in each case. The sandbox still reaches the node on `eth0`.

## What the node must set

For the bridge shape (a):

- `eth1` made in the namespace before runsc starts: up, with at least one address (runsc skips an interface that is down or has no address), its hardware address set, `addrgenmode none`, and no default route. runsc refuses a namespace with two default routes in one family ("more than one default route found"; read in the source, not run).
- The bridge's other ports: nothing, unless the bridge snoops with a querier present, as a network with a querying router or switch would. Then the sandbox's port needs `mcast_router 2`, or a permanent group entry per group, or snooping off.
- Optionally, the routes for multicast and broadcast on `eth1` above.
- After the sandbox stops, the namespace is made again before the next start: runsc removes `eth1`'s addresses from the Linux side, as X3 found for `eth0`.
- No runsc flag, no capability for the workload, and no `rp_filter` change.

For the macvlan shape (b), the same, and `allmulticast` on the macvlan (`ip link set eth1 allmulticast on`, before runsc starts or while it runs). It passes to the VLAN device and the NIC below (see Sources); `ip link` does not show that on the parent.

## What it means for the first build (inference, for the owner)

- `internal/agent/netns` would make `eth1` beside `eth0` for an instance with an attached network: a veth whose node end joins the network's bridge, or a macvlan on the network's VLAN device with `allmulticast`. The node needs the hardware address and the addresses for each attachment. The ADR moves the address with the instance; inference: the hardware address should move too, since devices on the network cache it.
- The bridge or VLAN device on the node carries no address, so the node itself is not on the devices' network. The separation then rests on gVisor's stack, which did not forward between its two interfaces in any check.
- Software that sends multicast without naming an interface (the table's "nothing set" rows) would announce itself on the cluster side. The routes above fix that inside the namespace. Whether the first build's node rules drop multicast from an instance's veth was not checked.
- Snooping is the open risk on a real network: the sandbox never joins, so a switch that snoops with a querier present would not send it SSDP. Ways round it, none run: the node joins the workload's groups on the parent device, so the kernel sends the reports; or the network's admin turns snooping off for that VLAN.
- Nothing here changes runsc's flags or the workload's capabilities.

## Not run

- Shape (c), `--network=host`.
- A real NIC, switch, VLAN or Wi-Fi network, and snooping on a real switch.
- IPv6 snooping (an MLD querier on the bridge).
- TCP on `eth1`: every check is UDP or ping.
- SSDP over IPv6 (ff02::c), LLMNR, WS-Discovery and NetBIOS; router advertisements on `eth1` (Thread border routers "announce routes to the host", [the research note](../../docs/research/sandbox-passthrough.md) quotes, section 6) and address autoconfiguration; DHCP on `eth1` (the brief asks for a fixed address).
- Home Assistant itself, avahi, or a real device.
- ipvlan's l3 and l3s modes, and SSDP or broadcast over ipvlan.
- A move to another node, and checkpoint and restore with `eth1`.
- A hostile workload trying to forward between the two interfaces. The checks run as `nobody` with no capability; gVisor's forwarding is off by default and turning it on needs `CAP_NET_ADMIN` in the sandbox (inference, not tried).
- Load: more than three datagrams a check, many groups, throughput or loss.

## Inference, marked as such

- **Why the macvlan needs allmulticast.** runsc reads frames through an `AF_PACKET` socket with no multicast membership, and its stack sends no joins, so the groups the workload joins never reach the Linux device. A macvlan delivers a multicast frame only if its filter holds the group, and allmulticast fills the filter (see Sources). The run agrees; the code path was read, not traced.
- **Why ipvlan fails.** An ipvlan hands a frame to its child by the child's IP address. runsc removes those addresses from the Linux side, so the ipvlan has nothing to match and keeps the traffic for its parent. Read in the source; the run agrees.
- **Why a send that names no interface uses `eth0`.** In gVisor's route lookup, a multicast or limited-broadcast destination with no interface goes through the route table, kept longest prefix first. Without the routes above, only the IPv4 default (on `eth0`) matches; IPv6 has no default, so ff02::fb finds no route. With them, `224.0.0.0/4`, `255.255.255.255/32` and `ff00::/8` on `eth1` match first. Read in the source; the runs agree.
- **IPv6 under snooping** and **a real switch**: read in Linux's bridge source and reasoned, not run.

## Surprises

- gVisor's stack has IGMP and MLD (the research note lists them as established), but runsc leaves both off. Multicast reaches the sandbox only because the networks here flood it.
- A macvlan without allmulticast breaks more than multicast: inbound IPv6 fails until the peer has heard from the sandbox.
- ipvlan, often used where a macvlan is, does not work with runsc at all.
- The first version of the leak capture counted 2 or 3 packets on `eth0` in the multicast-routes check. They were the node's own MLD reports on a fresh veth: tcpdump's `icmp6` does not match an ICMPv6 packet behind a hop-by-hop header, and the capture took both directions. The capture now takes only what the node's end receives and excludes ICMPv6 with `ip6 protochain 58`; the rerun saw 0.
- tcpdump loads the `ib_core` module on Ubuntu, because its libpcap looks for RDMA devices through libibverbs. `clean` unloads it with the rest.

## The VM afterwards

After `run.sh clean` (in `all`), checked by hand: no `x4` namespaces, devices, mounts, runsc, `x4mc`, tcpdump or Python processes, and no `/var/tmp/x4` or `/run/x4`. The loaded modules are the list from before the first run: `clean` unloads `veth`, `bridge`, `stp`, `llc`, `macvlan`, `ipvlan`, `8021q`, `garp`, `mrp` and `ib_core` when the runs loaded them. Nothing was installed. `/run/netns` was there before and stays.

## Sources

- gVisor, `runsc/sandbox/network.go` at release-20261130.0: `collectLinksAndRoutes` skips a down interface or one with no usable address (lines 397 to 431), refuses a second default route (459, 467), copies the hardware address (478) and removes the addresses from the Linux side (600); `createSocket` opens the `AF_PACKET` socket with `ETH_P_ALL` (848 to 851): <https://github.com/google/gvisor/blob/release-20261130.0/runsc/sandbox/network.go>
- gVisor, networking guide at release-20261130.0, lines 102 and 103: other interfaces "still use `AF_PACKET` sockets (with host addresses removed)": <https://github.com/google/gvisor/blob/release-20261130.0/g3doc/user_guide/networking.md>
- gVisor, `runsc/boot/loader.go` at release-20261130.0, line 2429: the stack is built with `ipv4.NewProtocol` and `ipv6.NewProtocol`, default options: <https://github.com/google/gvisor/blob/release-20261130.0/runsc/boot/loader.go>
- gVisor, `pkg/tcpip/network/ipv4/igmp.go` (`IGMPOptions.Enabled`, lines 95 to 104) and `pkg/tcpip/network/ipv6/mld.go` (`MLDOptions.Enabled`, lines 62 to 71), off unless set: <https://github.com/google/gvisor/blob/release-20261130.0/pkg/tcpip/network/ipv4/igmp.go>, <https://github.com/google/gvisor/blob/release-20261130.0/pkg/tcpip/network/ipv6/mld.go>
- gVisor, `pkg/tcpip/stack/stack.go` at release-20261130.0: `addRouteLocked` keeps the table longest prefix first (954 to 963); `FindRoute` sends multicast and limited broadcast with no interface through the table (1796 to 1945): <https://github.com/google/gvisor/blob/release-20261130.0/pkg/tcpip/stack/stack.go>
- Linux v6.8 (upstream, not Ubuntu's tree), `drivers/net/macvlan.c`: the multicast filter test (282), allmulticast passed to the lower device (776 to 783), and filling the filter (791 to 811): <https://github.com/torvalds/linux/blob/v6.8/drivers/net/macvlan.c>
- Linux v6.8, `drivers/net/ipvlan/ipvlan_core.c`: delivery by address lookup (353, 711): <https://github.com/torvalds/linux/blob/v6.8/drivers/net/ipvlan/ipvlan_core.c>
- Linux v6.8, `net/bridge/br_multicast.c`: in `br_multicast_ipv4_rcv` (3824) and `br_multicast_ipv6_rcv` (3893), IPv4 groups outside 224.0.0.x and IPv6 groups other than ff02::1 are marked for router ports only, which with a querier present means router ports and the group's members; `br_ip4_multicast_add_group` never enters 224.0.0.x in the group table (1588): <https://github.com/torvalds/linux/blob/v6.8/net/bridge/br_multicast.c>; when a querier counts as present, `net/bridge/br_private.h` (1147 to 1164): <https://github.com/torvalds/linux/blob/v6.8/net/bridge/br_private.h>
- python-zeroconf 0.154.1 and ifaddr 0.2.0 on PyPI: <https://pypi.org/project/zeroconf/0.154.1/>, <https://pypi.org/project/ifaddr/0.2.0/>
- Home Assistant, the zeroconf integration's manifest (dev branch, read December 2026): <https://github.com/home-assistant/core/blob/dev/homeassistant/components/zeroconf/manifest.json>
