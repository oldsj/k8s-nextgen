# Spike: microVMs under nested virtualization (Cloud Hypervisor and Firecracker)

Date: 2026-12-08, overnight. This spike tested ADR 0013 (MicroVM is the default where a node provides it, and is what makes live moves possible), ADR 0019 (a Portable volume reaches a microVM as virtio-blk; a live move switches disk and memory together) and four open questions in `docs/design.md`: Hypervisor, MicroVM default on cloud VMs, Live move cutover and Vertical resize. Everything ran inside one privileged pod on the cluster node, which is itself a Hyper-V VM. Every number here is therefore **a microVM under nested virtualization** (on AMD), which is what a cloud VM node gives. Nothing was measured on bare metal.

## Answers

(Filled in as results arrive; see Results.)

## Setup

**Hardware.** The cluster node: a 24-vCPU amd64 VM on a Ryzen 9 5900XT with NVMe, itself a guest of Hyper-V with nested virtualization (`kvm_amd`, nested paging on). Talos Linux, host kernel 6.18.58. The spike pod saw `/dev/kvm`, `/dev/net/tun` and `/dev/vhost-net` because it is privileged; no hostPath.

**Versions.** Cloud Hypervisor (CH) v55.0 (static release binary, `ch-remote` v55.0). Firecracker (FC) v1.18.0. One guest kernel for both: Firecracker CI `vmlinux-6.18.62` (has `CONFIG_VIRTIO_MEM=y`, `HOTPLUG_CPU=y`, `ACPI_HOTPLUG_CPU=y`; not `ACPI_HOTPLUG_MEMORY`). Postgres 17.12 (Debian `postgres:17-bookworm`).

**Pod** `mvm-node` (`experiments/microvm-spike/node-pod.yaml`): privileged, requests 500m CPU / 1 GiB, limits 3 CPU / 7 GiB, emptyDir `/work` (9 GiB, XFS on the node's NVMe). **Guest RAM is charged to the pod's memory cgroup**, and so is the page cache of the disk image files on `/work`. With no guest running the pod already sat at 0.8 to 1.0 GiB (page cache), so a guest of about 3 GiB is the most that fits, and a migration inside one pod holds the guest's memory twice.

**Guest image** (`mkimg.sh`): the pod's own root filesystem (postgres:17-bookworm plus `socat`, `iproute2`, `memload`) as an ext4 root disk, `/sbin/mvm-init` as PID 1 (mounts, sets `10.78.0.2/24` on `eth0`, starts a root command agent on TCP 7000 and Postgres with `shared_buffers=512MB max_connections=50`), and a separate 4 GiB ext4 data disk for PGDATA. Both disks are raw files on `/work`, each guest gets its own sparse copies. Both disks reach the guest as virtio-blk. Build time: 4.6 s.

**Network: two hosts in miniature** (`net.sh`). Bridge `sw0` (10.78.0.1/24) in the pod's network namespace stands for the node network, where clients run. Named netns `hA` and `hB` each have a veth into `sw0`, an inner bridge `br0` (10.78.0.11, 10.78.0.12) and a pre-created `tap0`. The guest is always 10.78.0.2 with one MAC. Each VMM runs with `ip netns exec hA|hB`.

**Launch commands** (in `lib.sh`):

- CH: `cloud-hypervisor --api-socket /tmp/A.sock --event-monitor path=/work/evA.log --kernel /work/img/vmlinux-6.18.62 --cmdline "console=ttyS0 reboot=k panic=1 root=/dev/vda rw init=/sbin/mvm-init mvm_ip=10.78.0.2 memhp_default_state=online" --cpus boot=2 --memory size=1G --disk path=/work/img/A-root.ext4,image_type=raw path=/work/img/A-data.ext4,image_type=raw --net tap=tap0,mac=06:00:0a:4e:00:02 --serial file=/work/serA.log --console off`
- FC: `firecracker --api-sock /tmp/F.sock --config-file F.json` with `boot-source`, two `drives` (root with `is_root_device: true`), `machine-config {vcpu_count: 2, mem_size_mib: 1024}`, one `network-interfaces` entry on `tap0`.

**Gate result.** Both hypervisors booted the same kernel and image in `hA`; Postgres answered `select version()` from the pod's namespace and the agent answered `uname -r` (`6.18.62+`).

**Measurement notes.** `pg_isready` and `psql` use libpq's `connect_timeout`, which cannot go below 2 s, so a poll against a guest that is not up yet can stall for 2 s. All waits here wrap each probe in `timeout 0.2` and poll every 10 ms. Timed runs held the shared benchmark lock.

## Results

Results are added below as each measurement ends. Scripts are in `experiments/microvm-spike/`.

### Q4. Vertical resize (hot-plug) with Postgres running

Script `q4hotplug.sh`, untimed: "seconds to visible" is a wall-clock poll through the guest agent every 50 ms, so it includes up to about 80 ms of polling overhead. A read-only pgbench (`-S -c 8 -j 4`) ran from outside the guest across every step.

CH launched with `--cpus boot=2,max=4 --memory size=1G,hotplug_method=virtio-mem,hotplug_size=2G`; FC with `"memory-hotplug": {"total_size_mib": 2048}` in the config file.

| Hypervisor | CPU add (2 to 4) | CPU remove (4 to 2) | Memory add (+2 GiB) | Memory remove (-2 GiB) | Postgres and the client |
|---|---|---|---|---|---|
| CH v55 | `ch-remote resize --cpus 4`: CPUs 2 and 3 present in the guest within 0.09 s but **stay offline**; online by hand (`echo 1 > .../cpuN/online`) took 0.08 s. Then `nproc` = 4 | `resize --cpus 2`: guest offlines them by itself, 0.08 s | `resize --memory 3G` (virtio-mem): MemTotal 984 to 3,032 MiB in 0.08 s, usable at once (a 2.2 GiB `memload` fill fit) | `resize --memory 1G`: MemTotal back to 1,040 MiB in 1.15 s (56 MiB above the boot size) | No client errors. `shared_buffers` stays 512 MB (needs a restart); the page cache and new backends use the added memory |
| FC v1.18 | Not possible: `PUT` and `PATCH /machine-config` after boot return "The requested operation is not supported after starting the microVM." | Not possible | `PATCH /hotplug/memory {"requested_size_mib":2048}`: plugged 2,048 MiB in 0.47 s; MemTotal 3,032 MiB | `requested_size_mib: 0`: after 51 s still 8 MiB plugged (MemTotal 992 MiB); unplug is cooperative and the guest could not free the last blocks | No client errors |

So both can add memory to a running Postgres in well under a second; only CH can change vCPUs, and its added vCPUs need onlining inside the guest (a udev rule or the guest agent would do it). Removing memory is best-effort in both and slow in FC. None of this grows `shared_buffers`, which only a restart changes: a vertical resize of a database is "more page cache and more CPUs now, bigger `shared_buffers` at the next restart".

An incidental observation, not a measurement (no lock): during the add step the read-only pgbench reached about 6,100 TPS against CH and about 230 TPS against FC. Q3 looks into this.
