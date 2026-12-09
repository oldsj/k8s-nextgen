# What sandboxes and microVMs can pass through

Compiled on 2026-12-08. This note gathers what gVisor, Cloud Hypervisor, Firecracker and Kata Containers can give an instance beyond a plain filesystem and network: GPUs, tunnel devices, UDP and multicast, host character devices, NFS, and several parts in one sandbox. It also covers waking a service on its first UDP datagram, and the network needs of home-automation software. It bears on Shared volumes ([ADR 0006](../adr/0006-volume-classes.md)), the exit and attached networks ([ADR 0023](../adr/0023-networking.md)), and devices and the MicroVM class's hypervisor ([ADR 0013](../adr/0013-isolation-classes.md)). Terms follow [CONTEXT.md](../../CONTEXT.md).

Sourcing: quotes came through a page fetcher that summarizes, so exact wording should be checked against the linked page before it is quoted elsewhere. Where a claim rests on reading source code, the file is named. Sentences marked "Inference" are reasoning, not findings. Each section ends with what could not be verified. Nothing was run for this note.

## Summary

- **gVisor passes through NVIDIA GPUs and little else.** Other host devices are refused by default; a passthrough policy for host character devices is weeks old, and whether it forwards the ioctls a serial adapter needs is unproven.
- **gVisor implements a tunnel device**, inside its own network stack, with `CAP_NET_ADMIN`. No tested WireGuard or OpenVPN client inside it was found, and kernel WireGuard is not available there.
- **NFS bind-mounted into gVisor works with open defects.** Unlinking one of several hard links leaves a `.nfsXXXX` file, so a recursive delete fails; some write errors at `fsync` and `close` are dropped; a `root_squash` export refuses user 0; and gVisor sets up no notification of changes made outside the sandbox.
- **Cloud Hypervisor shares a filesystem into a guest (virtio-fs); Firecracker does not**, and has no plans to. Firecracker gained PCI passthrough with VFIO in 2026, tested with NVMe only.
- **No hypervisor checked passes a USB device or a host serial adapter** except by passing a whole PCI controller.
- **A UDP service can be woken on its first datagram** only if the waking side keeps the socket and hands it over, as systemd does. No general proxy that holds UDP for a sleeping service was found.
- **Home-automation software expects host networking** for multicast discovery, and treats radios reached over the network as second best.

## 1. gVisor (runsc)

**GPUs.**
- Established: "nvproxy supports the following driver capabilities: compute, utility, graphics and video." The default is `compute,utility`; others need `--nvproxy-allowed-driver-capabilities`, and "NVENC/NVDEC requires video" ([gVisor GPU guide](https://gvisor.dev/docs/user_guide/gpu/)). Officially supported GPUs are T4, A100, A10G, L4 and H100; others "will likely work as well". Only `/dev/nvidiactl`, `/dev/nvidia-uvm` and `/dev/nvidia#` are exposed.
- Version-dependent: video was unsupported until the capability work of November 2024, and the ffmpeg `h264_nvenc` issue closed in June 2025 ([#9452](https://github.com/google/gvisor/issues/9452)). nvproxy on the KVM platform is still an open request (#11436).
- Other vendors: "Device files for custom hardware is generally not supported with the notable exceptions of NVIDIA GPUs and TPU devices" ([compatibility](https://gvisor.dev/docs/user_guide/compatibility/)). No `/dev/dri` or VA-API support was found. That is the absence of a statement, not an explicit no.
- Not verified: NVENC on consumer GeForce cards; media transcoding under runsc.

**Tunnel devices.**
- Established, from `pkg/sentry/devices/tundev/tundev.go`: the sentry implements `/dev/net/tun`, only with gVisor's own network stack, not `--network=host`. `TUNSETIFF` needs `CAP_NET_ADMIN` in the sandbox's network namespace. Supported ioctls are `TUNSETIFF`, `TUNGETIFF` and `TUNSETPERSIST`; others return ENOTTY.
- Version-dependent: `TUNSETPERSIST` and `IFF_TUN_EXCL` landed in May 2025 ([#11665](https://github.com/google/gvisor/issues/11665)). A 2023 report of OpenVPN failing was closed as stale, unanswered (#8517).
- Not verified: any tested WireGuard (wireguard-go) or OpenVPN client inside runsc. Inference: kernel WireGuard is not available inside the sandbox, since the sentry has no such driver. Raw sockets are off by default (`--net-raw=false`).

**UDP, multicast and broadcast.**
- Established: gVisor's network stack has IGMP, MLD and group joins (closed issues #4916, #6567), and multicast routing (closed July 2024, #7338). `SO_BROADCAST` through the host's stack was fixed in November 2022, and the reporter said broadcast already worked under gVisor's own stack (#8090).
- Open defects: UDP sockets bound to the IPv6 any-address receive IPv4 multicast (#5956); `IPPacketInfo` is not filled in properly (#3556); netlink port IDs are shared across the sandbox (#17813, November 2026). gVisor lacks some rtnetlink multicast subscriptions ([dnsmasq list, 2024](https://lists.thekelleys.org.uk/pipermail/dnsmasq-discuss/2024q1/017485.html)).
- Not verified: mDNS or SSDP end to end in a sandbox. Inference: the sandbox's interface is a packet socket on a veth, so whether LAN multicast arrives depends on the node's bridge, as for any bridged container.

**Host character devices and USB.**
- Established, from `runsc/config/flags.go`: `--character-device-policy` defaults to `emulated-only`, which "fails opens of other devices with ENXIO"; `prefer-emulated` and `passthrough` open host devices through the gofer. The sandbox is now confined to a device cgroup that allows the devices listed in the OCI spec "for host character device passthrough" (PR #17291, merged 14 November 2026, narrowed by #17981 on 2 December 2026).
- Version-dependent: this is weeks old and not in the user documentation.
- Not verified: whether ioctls, such as termios for a serial adapter or usbfs for `/dev/bus/usb`, reach a passed-through device. The gofer's special-file code shows read, write, poll, seek and mmap, and no ioctl path, so a USB serial adapter is unproven.

**NFS mounted on the node and passed in.**
- Established: it is served like any bind mount, through the gofer or directfs, which is on by default. Mounts default to `shared` mode, which "requires revalidation on every filesystem access" ([filesystem guide](https://gvisor.dev/docs/user_guide/filesystem/)).
- Open defects on NFS: unlinking one hard link leaves a `.nfsXXXX` file, so `rm -rf` fails with ENOTEMPTY (#17693, November 2026); `fsync` and `close` drop EDQUOT, ENOSPC and EIO on FUSE and NFS bind mounts (#16043, in review); `root_squash` exports give EPERM for user 0 (#575, a 2022 comment; the issue "Support for NFS" has been open since 2019 with no maintainer statement).
- Changes made outside: "gVisor will not setup inotify watches with the host and will not trigger notifications when files are changed externally" (#8089, open). Watch defects with hard links are open too (#16143, #14619).
- Performance: only general statements. "In terms of raw disk I/O, gVisor does not introduce significant fundamental overhead" ([performance guide](https://gvisor.dev/docs/architecture_guide/performance/)); directfs gave a "12% reduction in the absolute time" on the workloads measured ([directfs post](https://gvisor.dev/blog/2023/06/27/directfs/)).
- Not verified: whether `flock` and `fcntl` locks reach the node and the NFS server or stay inside the sentry; any large sequential read figure over NFS.

**Several parts in one sandbox.**
- Established: "Each pod is a single gVisor sentry", and "Each container is a process (or set of processes) within that sentry" ([gvisor-users, February 2024](https://groups.google.com/g/gvisor-users/c/z5IVr__gQMU)). A volume shared between containers needs a `dev.gvisor.spec.mount.<NAME>.share` annotation, or changes made by one container are not seen by watches in another ([containerd configuration](https://gvisor.dev/docs/user_guide/containerd/configuration/)).
- Checkpoint: sockets on the host's stack are lost on restore, and GPU checkpoint is not supported on arm64 ([checkpoint and restore](https://gvisor.dev/docs/user_guide/checkpoint_restore/)).
- Not verified from a sentence in the documentation: that all parts share one network stack and loopback. It is expected from the pod model.

## 2. Cloud Hypervisor

From the documentation under [docs/](https://github.com/cloud-hypervisor/cloud-hypervisor/blob/main/docs/):
- GPUs: it "only supports assigning PCI devices"; NVIDIA "Turing, Ampere, Hopper, and Lovelace" are named (`vfio.md`).
- USB and serial: the device model lists no USB controller (`device_model.md`). Inference: a USB device reaches a guest only by passing a whole PCI USB controller, and the serial port is a guest console, not a host adapter.
- Shared filesystem: virtio-fs through `virtiofsd`, which needs `--memory shared=on`; DAX "is not available" (`fs.md`).
- A second interface on a node's network: macvtap by file descriptor, "to bridge the guest directly onto the network the host is on"; the node cannot reach the guest that way (`macvtap-bridge.md`). Not verified: a VLAN parent interface, or several `--net` options (the networking page returned 404).
- Snapshot: "The generic vfio_pci driver does not implement migration and is treated as non migratable"; only devices with VFIO migration v2 snapshot. Restore on demand refuses VFIO, vDPA and vfio-user, and network file descriptors must be supplied again (`snapshot_restore.md`). Not verified: virtio-fs across a snapshot.

## 3. Firecracker

- Version-dependent, moving in 2026: PCI in 1.13, virtio-pmem in 1.14, PCI hotplug as a preview in 1.16, and in the unreleased changelog "Added support for PCI device passthrough with VFIO" ([CHANGELOG](https://github.com/firecracker-microvm/firecracker/blob/main/CHANGELOG.md)). The FAQ's "only 6 emulated devices" is out of date.
- VFIO limits, per PRs #5870 and #6055: MSI-X only, no INTx, incompatible with virtio-balloon and virtio-mem, and snapshots refused because the "device state is opaque to the VMM and cannot be serialized or restored". Tested with NVMe only, with no statement on GPUs; in 2019 the maintainers saw "no known path to supporting GPUs" (#849).
- Shared filesystem: a virtio-fs PR was closed in 2020 because "the attack surface implications are large" (#1351), and "virtio-fs support is not currently on our roadmap" (October 2023, #1180).
- USB and serial: none found.
- Network: "Multiple interfaces can be set up"; tap only, with "no multi queue support"; a bridge "exposes your microVM to the local network" (`docs/network-setup.md`). After a snapshot, "Guest network connectivity is not guaranteed to be preserved after resume", and tap names must match or be overridden.

## 4. Kata Containers

- Filesystem sharing and VFIO passthrough: yes for QEMU, Cloud Hypervisor and Dragonball, no for Firecracker ([virtualization design](https://github.com/kata-containers/kata-containers/blob/main/docs/design/virtualization.md)).
- GPUs: the NVIDIA path is QEMU only, and "Cold-plug is by design the only supported mode" ([NVIDIA GPU passthrough](https://kata-containers.github.io/kata-containers/use-cases/NVIDIA-GPU-passthrough-and-Kata-QEMU)).
- virtio-fs "does not support inotify today"; the workaround covers only configuration and secret mounts up to eight files and 1 MB (`docs/design/inotify.md`).
- Limits (`docs/Limitations.md`): privileged mode does not pass host devices; no host networking; no checkpoint and restore commands; no mounting of a path inside a volume.
- Not verified: USB or serial passthrough, either way.

## 5. Waking a service on its first UDP datagram

- systemd: `ListenDatagram=` works, and `Accept=` "is ignored for datagram sockets". The listening socket itself is passed to the service, so the first datagram waits in the kernel's buffer, "As long as the socket buffer does not run full" ([socket activation](http://0pointer.de/blog/projects/socket-activation.html)). `TriggerLimitBurst` defaults to 20 ([systemd.socket](https://www.freedesktop.org/software/systemd/man/latest/systemd.socket.html)). Limit: the service must accept an inherited socket.
- `systemd-socket-proxyd` handles stream sockets only. A third-party forwarder exists as a "workaround to systemd-socket-proxyd not forwarding UDP datagrams", and oversize payloads are "silently discarded" ([forwarder](https://github.com/wmark/systemd-transparent-udp-forwarderd)).
- Game servers: one wake proxy holds the client for 25 s, because the game's client "times out" at 30 s, for one TCP edition of one game only ([lazymc](https://github.com/timvisee/lazymc)). Another counts packets and holds none ([Lazytainer](https://github.com/vmorganp/Lazytainer)). No wake proxy for a UDP game protocol was found.
- eBPF: one project redirects to an activator that "proxies the initial request(s)", described for TCP only ([zeropod](https://github.com/ctrox/zeropod)).
- NFQUEUE: packets are dropped when no listener is attached unless the rule bypasses, and when the queue (1,024 by default) is full unless it fails open. This rests on search results for the libnetfilter_queue documentation, not read first-hand.
- Disputed: whether one hosting platform starts machines on UDP; its documentation is silent and community reports conflict.
- Not verified: how often and how fast a game client retries its first UDP packet.

## 6. Home-automation software without host networking

One widely used home-automation platform's documentation was read, with two related projects' for radios.
- Its container install uses host networking and privileged mode, with a serial device passed in for radios ([installation](https://www.home-assistant.io/installation/linux/)). No sentence was found saying other modes are unsupported.
- Bridging to Apple's home protocol needs UDP 5353 and TCP 21063. Without host networking it "requires running an mDNS forwarder on your Docker host" plus an advertised address, and its secure video needs host networking ([HomeKit](https://www.home-assistant.io/integrations/homekit/)).
- Zeroconf discovery covers 93 integrations. A macvtap guest needs `trustGuestRxFilters="yes"` to receive multicast ([zeroconf](https://www.home-assistant.io/integrations/zeroconf/)).
- Matter "relies on (local) IPv6 and mDNS (multicast traffic) traveling freely", with devices "on the same VLANs/VLAN"; running its server as a standalone container "is unsupported", and its container uses host networking, "Required for mDNS to work correctly" ([Matter](https://www.home-assistant.io/integrations/matter/)). Thread is IPv6 only, and border routers "announce routes to the host" ([Thread](https://www.home-assistant.io/integrations/thread/)).
- Radios over the network: Zigbee coordinators accept `socket://IP:PORT`, but "it is not recommended to use a connection over Wi-Fi, WAN, or VPN" ([ZHA](https://www.home-assistant.io/integrations/zha/)), and another Zigbee project prefers wired Ethernet to a serial proxy ([remote adapter](https://www.zigbee2mqtt.io/advanced/remote-adapter/connect_to_a_remote_adapter.html)). Z-Wave over TCP "introduces an additional point of failure", with no authentication or encryption (zwave-js `docs/usage/tcp-connection.md`); an ESPHome proxy is accepted too ([Z-Wave JS](https://www.home-assistant.io/integrations/zwave_js/)).
- Not verified: which integrations need broadcast rather than multicast.
