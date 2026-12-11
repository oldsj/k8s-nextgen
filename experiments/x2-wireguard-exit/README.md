**Yes, in shape (a), the platform's exit: a kernel WireGuard device on the node, outside the sandbox, with routing rules and nftables rules on the sandbox's veth that the agent could write. The sandbox runs with runsc's default flags and is not changed. Its IPv4, IPv6 and name lookups all go through the tunnel. With the provider cut off, or the exit device deleted, nothing leaves the node but WireGuard's own packets, ARP and neighbour discovery. Traffic resumes 0.1 s after the tunnel is back, with no restart. A second sandbox uses the same exit.**

The other two shapes come up, each with limits:

- **(b) The device handed to the sandbox.** runsc takes a kernel WireGuard device as the namespace's only interface (an L3 device with no hardware address), and the checks pass. Uploads stall: bulk TCP from the sandbox gets almost nothing through, while downloads get about 1.2 Gbit/s. After the device is set down and up, or deleted and made again, the running sandbox never sends again; a restart is needed. A second sandbox in the same namespace gets no network.
- **(c) wireguard-go inside the sandbox: not with anything the first build could run.** It needs `CAP_NET_ADMIN`, which the first build's agent cannot grant: the node protocol has no field for it. With the capability added, Ubuntu's package and current upstream both fail to start. A build of the 2023 release with two small changes runs and passes the leak checks, but its downloads stall.

# X2: a WireGuard exit for a gVisor sandbox

The question comes from [ADR 0023](../../docs/adr/0023-networking.md), item 10 ("Exits") and its Open item "Which isolation class gives an exit its tunnel device", which is "settled by running a WireGuard client in a sandbox". If no shape works, the media class goes to the MicroVM class.

Everything runs on one machine, in network namespaces. Nothing goes to the internet except apt.

```text
 sandbox (runsc)              x2node: stands in for the node          x2net: the outside          x2prov: the VPN provider
 x2w-* namespace              (forwarding on, rules in table x2)      (a router)                  (kernel WireGuard, wgp)
 eth0 10.77.0.N/32  ── veth ── x2h-*  10.77.0.1, fe80::1              leak target 172.30.9.9,     tunnel 10.200.0.1/24, fd20::1/64
      fd77::N/128                x2wg: the exit (a)                   fd30:9::9: HTTP and DNS     behind it, tunnel only:
                                 x2up 172.30.0.2 ──────────────────── 172.30.0.1 | 172.30.1.1 ── 10.99.0.1, fd99::1: HTTP, DNS, iperf3
```

- The **leak target** is reachable from the node by the ordinary route. A request or name lookup there means traffic left outside the tunnel. It logs everything it sees.
- The **tunnel-only server** sits behind the provider. It answers with the address it sees, so an answer says which tunnel address the request came from. It also serves the workload's name lookups (`behind.x2.test`) and logs where each came from.
- The provider has a peer for each shape: (a) 10.200.0.2 and fd20::2, (b) .3 and ::3, (c) .4 and ::4. Keys are made at run time, in memory on the VM.
- Each workload namespace is made as `internal/agent/netns` makes one: a veth, a /32 and a /128, next hops 10.77.0.1 and fe80::1. One change: it also gets an IPv6 default route, the worst case for a leak.
- "Tunnel down" is tried two ways for every shape. In the **path cut**, a rule in `x2net` drops UDP port 51820, as when the provider or the path to it fails; both ends keep their configuration. In the **device loss**, the WireGuard device is deleted, or set down and up.
- While the tunnel is down, a capture on the node's only way out (`x2up`, outbound) counts every packet that is not WireGuard to the provider's port, ARP or neighbour discovery.

## The three shapes

**(a) The platform's exit.** A kernel WireGuard device, `x2wg`, in the node's namespace. For each bound veth the node has:

- `ip rule iif <veth> lookup 2001 pref 1001` and `ip rule iif <veth> unreachable pref 1002`, for IPv4 and IPv6. Table 2001 holds `default dev x2wg`. If the device is gone the table has no route, and the next rule refuses the packet, so nothing falls through to the main table.
- In nftables (`table inet x2`), the veth in a set `exitv`. Forwarding from it to anything but `x2wg` is dropped, and so is forwarding to it from anything but `x2wg`. Packets from it to the node itself are dropped. Name lookups sent to the node (10.77.0.1:53) are sent on to the provider's resolver (DNAT to 10.99.0.1), and the exit's traffic is masqueraded out of `x2wg`. TCP MSS is clamped to the route's MTU.

The sandbox's resolver is 10.77.0.1, on the node, where the first build's agent also puts the resolver it names in a workload's `resolv.conf`.

**(b) The device handed to the sandbox.** A kernel WireGuard device made in `x2node` and moved into the sandbox's namespace, so its UDP socket stays on the node's side, as [WireGuard's own namespace note](https://www.wireguard.com/netns/) describes. It is the namespace's only interface, with `default dev wg0` for both families. The sandbox's resolver is 10.99.0.1, through the tunnel.

**(c) A client inside the sandbox.** wireguard-go on gVisor's own tunnel device, `/dev/net/tun`, which gVisor implements inside its network stack. The sandbox keeps its ordinary veth. On the node, the veth is in a set `tunv`: it may send only UDP to the provider's address and port, and replies; everything else from it is dropped. So if the client fails or the workload changes its routes, nothing leaves.

## What was run

**Machine.** The spike VM: Ubuntu 24.04.5 LTS, kernel 6.8.0-147-generic, 4 vCPUs.

**Software.** runsc release-20261130.0, the release the first build is checked against. The kernel's WireGuard module (version 1.0.0). `setup` installed `wireguard-tools` 1.0.20210914-1ubuntu4, `wireguard-go` 0.0.20230223-1ubuntu0.24.04.2 and `iperf3` 3.16-1build2. nftables, tcpdump, curl, dig, jq and Python 3 were already there.

**runsc flags.** The first build's agent gives runsc its own `--root` and `--overlay2=root:self,size=<release.RootfsWrites>`; the rest is runsc's default: platform systrap, and `--network=sandbox` in a network namespace of the sandbox's own. Here:

- `runsc --root <state> --overlay2=root:memory run --detach --bundle <bundle> <id>`. The overlay is in memory because the image is a read-only bind of the VM's own root filesystem, and `root:self` would put its backing file there.
- The bundle comes from `runsc spec -- sleep infinity`, with the network namespace's path put in. The capabilities stay `runsc spec`'s three (`CAP_AUDIT_WRITE`, `CAP_KILL`, `CAP_NET_BIND_SERVICE`), which are also what the agent's bundle has. (c) adds `CAP_NET_ADMIN` in its second half.
- `/etc/resolv.conf` and `/etc/nsswitch.conf` are bind-mounted, and in (c) the key file is mounted read-only at `/run/keys/wg.key`.
- The checks run inside with `runsc exec`.
- One run of (c) added `--gso=false --software-gso=false` (`X2_RUNSC_EXTRA`). Nothing else differs from the defaults.

**wireguard-go for (c).** Three builds:

1. Ubuntu's package, 0.0.20230223.
2. Current upstream, `golang.zx2c4.com/wireguard` at `v0.0.0-20261024220952-b3bc704ef0ee`, with the first change below.
3. Upstream at `v0.0.0-20230223181233-21636207a675`, whose `version.go` says 0.0.20230223, the version Ubuntu packages (whether Ubuntu patches it was not checked), with both changes below. This is the one that ran. It was built on the laptop with go1.26.5: `GOWORK=off GOFLAGS=-mod=mod CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -ldflags=-checklinkname=0`. That release's `golang.org/x/net` needs `-checklinkname=0` to link with a current Go.

The two changes, both to get past something gVisor does differently from Linux:

```diff
--- a/tun/tun_linux.go   (setMTU)
+++ b/tun/tun_linux.go
+	if errno == unix.ENOTTY {
+		// gVisor's network stack does not implement SIOCSIFMTU. Keep the
+		// device's own MTU; the caller can set it over netlink.
+		return nil
+	}
 	if errno != 0 {
 		return fmt.Errorf("failed to set MTU of TUN device: %w", errno)
--- a/main.go   (the UAPI accept loop)
+++ b/main.go
 			conn, err := uapi.Accept()
 			if err != nil {
-				errs <- err
-				return
+				// log the error and keep accepting instead of shutting down
+				logger.Errorf("x2: UAPI accept error, ignored: %v", err)
+				time.Sleep(100 * time.Millisecond)
+				continue
 			}
```

**Commands.** From the repository root. `experiments/local.env` names the VM (`MICROVM_SSH`); `X2_ENV` names another file that does. `run.sh` copies itself to the VM and runs there under `sudo`.

| run | command |
|---|---|
| the record below | `X2_WGGO=<build 3> experiments/x2-wireguard-exit/run.sh all` (setup, a, b, c, clean) |
| (c) with build 2 | `X2_WGGO=<build 2> run.sh c` |
| (c) without offload | `X2_RUNSC_EXTRA="--gso=false --software-gso=false" X2_WGGO=<build 3> run.sh c` |
| earlier runs | `run.sh setup`, then `a`, `b` and `c` one at a time, while the checks were being written; the same results where the checks were the same |

`X2_WGGO` names a linux/amd64 wireguard-go binary that `run.sh` copies to the VM for the second half of (c). Without it, (c) stops after the packaged wireguard-go fails.

## Results

From the one `run.sh all` run, except where a row says otherwise.

| check | (a) platform's exit | (b) device in the sandbox | (c) wireguard-go inside |
|---|---|---|---|
| runsc starts | yes, defaults | yes, with `wg0` as the only interface | yes; wireguard-go needs `CAP_NET_ADMIN` added and build 3 |
| tunnel-only server, IPv4 and IPv6 | answers, from 10.200.0.2 and fd20::2 | answers, from 10.200.0.3 and fd20::3 | answers, from 10.200.0.4 and fd20::4 |
| name lookup through `resolv.conf` | answered; the provider's resolver saw it from 10.200.0.2 | answered, from 10.200.0.3 | answered, from 10.200.0.4 |
| leak target: HTTP over IPv4 and IPv6, DNS sent to it directly | nothing; it saw 0 requests | nothing; 0 | nothing; 0 |
| path cut: every way out (7 tries) | nothing answers; leak target saw 0 | the same | the same |
| path cut: packets out of the node, and how many were not WireGuard, ARP or neighbour discovery | 18, none | 18, none | 19, none |
| resumes after the path cut, no restart | 0.1 s | 0.1 s | 0.1 s |
| device lost | deleted: nothing answers; 2 packets out, none of another kind; made again, resumes in 0.1 s | set down and up: nothing answers; 1 packet out, an ICMP port unreachable from the node to the provider; no resume in 76 s. Deleted and made again: no resume in 76 s. A restart on a namespace made again resumes in 0.1 s | not run |
| the workload routes round the tunnel | not tried: the sandbox's only way out is its veth, which the node sends into the exit | not tried: `wg0` is the only interface | default route set back to `eth0`: the leak target gets nothing; the node's `tun-out` drop counter goes from 0 to 3 |
| each node layer alone (path cut) | routing rules removed, nftables left: nothing leaks, 15 drops counted. nftables binding removed, routing left: nothing leaks | – | – |
| a second sandbox | through the same exit: answers from 10.200.0.2; two at once both arrive | in the same namespace: only `lo`, no network | not run |
| throughput, Gbit/s, down / up | 1.26 / 1.26 (an 8 MiB HTTP download: 157 MB/s) | 1.16 / 0.00 (an 8 MiB HTTP download: 97 MB/s) | 0.00 / 0.14 (an 8 MiB HTTP download: 0 bytes in 20 s) |
| the same without a tunnel | sandbox 15.58 / 16.21; plain namespace 19.94 / 20.01 | – | – |

The throughput figures are one 5-second iperf3 run each, the receiver's figure, with the server behind the provider. A plain namespace (no sandbox) through the exit gave 0.77 / 0.95, slower than the sandbox; that was not looked into.

### (b) in more detail

- runsc copies the namespace's up interfaces that have addresses into its own network stack and takes the addresses off the host side. A device with no hardware address is used as raw IP, with no Ethernet header ([runsc/sandbox/network.go](https://github.com/google/gvisor/blob/master/runsc/sandbox/network.go)). `default dev wg0`, a route with no gateway, was accepted.
- The upload stall: iperf3 sent 1 MB in 3 s with 88 retransmissions, and the receiver got 128 KB. `wg0`'s transmit drop counter rose from 68 to 110 over that run. A small request straight after still worked. An earlier run gave the same (90 retransmissions, drops 81 to 124). Inference, not tested: runsc hands the kernel large segmented packets through its packet socket (segmentation offload is on by default), and the WireGuard device drops them. Rerunning (b) with `X2_RUNSC_EXTRA="--gso=false --software-gso=false"` would test that; it was not run.
- Because runsc takes the addresses off the device, a second sandbox started on the same namespace sees only `lo`.
- When `wg0` was set down, the WireGuard socket on the node's side closed, and the node answered the provider's next packet with ICMP port unreachable. That packet comes from the node, not the workload.

### (c) in more detail

Each step, with `CAP_NET_ADMIN` added unless it says otherwise:

| step | result |
|---|---|
| `/dev/net/tun` | present, `crw-rw-rw-` |
| wireguard-go, the agent's three capabilities | `Failed to create TUN device: operation not permitted` |
| capabilities with `CAP_NET_ADMIN` | `CapEff: 0000000020001420` |
| `SIOCSIFMTU` on `eth0` (Python `fcntl.ioctl`) | `Inappropriate ioctl for device` (`ENOTTY`) |
| `ip link set eth0 mtu 1500` (netlink) | ok |
| build 1, Ubuntu's package | `Failed to create TUN device: failed to set MTU of TUN device: inappropriate ioctl for device` |
| build 2, upstream with the MTU change | `Failed to create TUN device: invalid argument` |
| build 3 without the accept change (an earlier run) | starts, brings the device up, then shuts down at once, exit 0 |
| build 3 | runs; it logs one `UAPI accept error, ignored: invalid argument` and goes on |
| `wg set`, `ip addr add`, `ip link set wg0 up`, a route to the provider via `eth0` | ok |
| `ip route replace default dev wg0` | accepted, but gVisor added it as a second default beside `eth0`'s, which still won; the node dropped everything (an earlier run) |
| `ip route del` the `eth0` defaults, then `ip route add default dev wg0`, IPv4 and IPv6 | ok, and the checks above pass |
| runsc with `--gso=false --software-gso=false` | the same: download 0, upload 0.13 Gbit/s |

Why each wireguard-go build stops:

- **Build 1.** wireguard-go sets the device's MTU with the `SIOCSIFMTU` ioctl. gVisor answers `ENOTTY` to it, on `eth0` as on the tunnel device, but takes the same change over netlink.
- **Build 2.** Current upstream opens the device with `IFF_VNET_HDR` and then asks for offloads with `TUNSETOFFLOAD`. gVisor's tunnel device answers only `TUNSETIFF`, `TUNSETPERSIST` and `TUNGETIFF`, and logs a warning for flags it does not support in `TUNSETIFF` ([tundev.go](https://github.com/google/gvisor/blob/release-20261130.0/pkg/sentry/devices/tundev/tundev.go)). Which call returned `EINVAL` was not traced.
- **Build 3 without the second change.** wireguard-go watches its control socket with inotify, reading into a zero-length buffer. Linux blocks that read until an event comes. gVisor returns `EINVAL` at once for any buffer shorter than one event ([inotify.go](https://github.com/google/gvisor/blob/release-20261130.0/pkg/sentry/vfs/inotify.go), `Read`). wireguard-go takes the error as its control socket being gone and shuts down. The change ignores it, which also loses the shutdown when the socket file is deleted.

The download stall in (c) was not traced. gVisor's tunnel device refuses a write larger than its MTU with `EMSGSIZE` ([tundev.go](https://github.com/google/gvisor/blob/release-20261130.0/pkg/sentry/devices/tundev/tundev.go), `Write`); whether that is the cause is not known.

## What it means for ADR 0023

- **The question as asked has a yes.** A sandboxed workload can send all its traffic through a WireGuard tunnel with nothing leaving while it is down, in shape (a), with no change to the sandbox and nothing given to it.
- **Shape (a) is not quite ADR 0023's exit.** Item 10 makes an exit "another workload that carries its outbound traffic", whose workload "declares that it needs a tunnel device". In (a) the tunnel device is the node's, and the node holds the provider's key. What (a) shows that carries over to the ADR's shape: the node's two layers (routing rules with an `unreachable` rule behind them, and nftables drops on the veth) each hold alone, they hold for IPv6 and name lookups, and resuming needs no restart. Routing a workload's veth to an exit instance on the same node, or on another node through the mesh, was not run.
- **For the Open item, an exit instance in the Sandbox class:**
  - (b) gives the exit's instance a tunnel device with no capability at all, because the node makes and configures the device. Its upload stall and its failure to come back after the device is reset make it unusable as it stands.
  - (c) holds `CAP_NET_ADMIN` in its own namespace, as option A of the Open item says. It works only with a wireguard-go changed in two places, and its downloads stall. The agent cannot grant the capability today.
  - Neither was run forwarding another workload's traffic, which is what an exit instance does.
- **On "a no for every shape sends the media class to the MicroVM class":** (a) is a yes, so this experiment does not send it there. If the design keeps the exit as a workload of its own, the answer for that workload in the Sandbox class is not yet a yes.

## Not run

- An exit instance forwarding another workload's traffic, on the same node or across the mesh: the shape ADR 0023 describes.
- A real VPN provider, a real NAT, or a path with an MTU below 1,500.
- (c) through a device loss, and a second sandbox in (c).
- What stalls (b)'s uploads and (c)'s downloads: no packet capture inside the sandbox, no debug log, and no other MTU. (b) was not rerun with segmentation offload off; (c) was, with the same result.
- Throughput beyond one 5-second run each, and the CPU cost.
- The node's DNS DNAT and masquerade with more than one exit, and what an exit's own name lookups need.
- WireGuard's key rotation and the provider changing its endpoint.
- An escape from the sandbox. In (a) and (c) the node's rules keep the traffic in, and they sit in the node's namespace. In (b) only the namespace the node made does, and that namespace holds the device. Inference: a process that escaped gVisor into its own namespace would still meet the node's rules in (a) and (c), but could change the device and routes in (b). Not tested; that is gVisor's own boundary.

## Inference, marked as such

- That gVisor uses a device with no hardware address as raw IP is read from `runsc/sandbox/network.go` on the master branch, not at the release tag. The run agrees: (b) carries traffic.
- `default dev wg0` was accepted although runsc's code refuses a default route with no gateway. Inference: the netlink library hands that route over with a destination of 0.0.0.0/0 rather than none, so runsc treats it as an ordinary route. Not checked in the library.
- That (b) never sends again after the device is set down and up: inference, runsc's socket bound to the device stops on the error it gets while the device is down. Not traced.
- The (b) upload stall and the (c) download stall: the guesses above are inference.

## The VM afterwards

After `run.sh clean`, checked by hand:

- no `/var/tmp/x2` or `/run/x2`;
- no network namespaces, no mounts of the experiment's, no WireGuard, veth or dummy links outside the loopback and the VM's own interface;
- no nftables table in the VM's own namespace;
- no runsc, Python server, iperf3, tcpdump or wireguard-go process.

One cleanup problem turned up and is fixed in `clean`: runsc leaves a namespace file (`null-netns`) mounted in its state folder, so the folder could not be removed until it was unmounted. X1 met the same.

What stays:

- The packages `wireguard-tools`, `wireguard-go` and `iperf3`, with `libiperf0` and `libsctp1`, installed by `setup`. The `iperf3` service is disabled and not running.
- The `veth` module, loaded until a reboot. `clean` does not unload modules; the `wireguard` and `dummy` modules were unloaded by hand after this run.
- `/run/netns`, the empty mount point `ip netns` makes the first time it is used.

## Sources

- gVisor, `runsc/sandbox/network.go`: how `--network=sandbox` takes a namespace's interfaces and routes (master branch, read December 2026): <https://github.com/google/gvisor/blob/master/runsc/sandbox/network.go>
- gVisor, `runsc/boot/network.go`: how the sandbox side sets up each interface (master branch): <https://github.com/google/gvisor/blob/master/runsc/boot/network.go>
- gVisor, the tunnel device, `pkg/sentry/devices/tundev/tundev.go`, at release-20261130.0: `TUNSETIFF` needs `CAP_NET_ADMIN`; the ioctls it answers; `EMSGSIZE` on a write above the MTU: <https://github.com/google/gvisor/blob/release-20261130.0/pkg/sentry/devices/tundev/tundev.go>
- gVisor, inotify, `pkg/sentry/vfs/inotify.go`, at release-20261130.0: `EINVAL` for a read shorter than one event: <https://github.com/google/gvisor/blob/release-20261130.0/pkg/sentry/vfs/inotify.go>
- WireGuard, "Routing & Network Namespace Integration": a device keeps its UDP socket in the namespace it was made in: <https://www.wireguard.com/netns/>
- wireguard-go source, `tun/tun_linux.go` (`setMTU`), `main.go` and `ipc/uapi_linux.go`, at the two versions above: <https://git.zx2c4.com/wireguard-go/>
