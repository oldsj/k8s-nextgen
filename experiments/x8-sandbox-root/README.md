# x8: root inside, nobody outside

**Question.** Can published images that start as root run under the pinned `runsc`, started by the node's root, with a range of 65,536 node uids of their own, an EROFS root file that gVisor reads itself, a writable overlay with a size limit, and an id-mapped volume, so that the node sees no process of the instance or of gVisor as uid 0?

**Answer: yes, with all the pieces together, on amd64 and arm64.** Official Postgres, nginx, Redis and an s6-overlay image ran as published. Every process of an instance and of gVisor was uid 1,000,000,000 on the node, with no additional group and no capability that counts there. Volumes hold the image's own numbers. Four things must be done right, or the answer is no:

1. **The starter must hold no additional group.** gVisor's processes keep the groups of whoever starts `runsc`, and cannot drop them. Started from a root shell, they held the node's group 0, and root inside read a `root:root` file of mode 0640.
2. **`--directfs` must stay on** (its default). With it off, gVisor's kernel process runs as the node's `nobody`, the same uid for every instance.
3. **`run --detach`, and no `runsc-fd-parking` sidecar.** Otherwise a `runsc` process and that sidecar stay on the node as uid 0 for as long as the instance runs.
4. **At least one mount must go through the gofer** when the overlay is on disk. `/etc/hosts` is enough. With none, gVisor starts no gofer, makes no file for the overlay, and the start fails.

**Recommendation: build the plan's design as it stands**, with the spec below. The fallback, an unpacked root, also works, and is no faster.

## Run it

On an Ubuntu 24.04 machine of your own, as root:

```sh
./run.sh            # installs, runs 36 checks, ends with PASS or FAIL
X8_BREAK=1 ./run.sh check   # the break: no user mapping. Must end with FAIL
./measure.sh        # start time and memory (needs runc)
./bound.sh          # what bounds the overlay on the node (needs a static busybox)
./run.sh clean
```

| File | What it is |
|---|---|
| `run.sh` | Setup by digest and hash, the checks, the break |
| `spec.py` | Writes the OCI spec recommended here |
| `super.py` | A stand-in for `ng-super`: groups, cgroup, output, the end |
| `merge.py` | An image's layers to one tar stream. No path of the image is made on the node. It refuses nothing hostile, so it is not `ng-fetch` |
| `procs.py` | What the node sees of an instance, from `/proc/PID/status` |
| `taken.sh` | What a taken gVisor process could do on the node |
| `bound.sh` | The overlay's bound on the node's side, written after the rest, with a break of its own |
| `measure.sh`, `inrange.py` | The measurements, and an unpacked root in a range |

## The runs

Both machines: Ubuntu 24.04, kernel 6.8.0-147-generic, 2 CPUs; arm64 with 3 GiB, amd64 with 2 GiB. 22 December 2026. Single short runs.

| Run | arm64 | amd64 |
|---|---|---|
| `run.sh all`, from a machine with no `runsc` and no images | PASS, 36 of 36 | PASS, 36 of 36 |
| The break: no user mapping | FAIL, 7 checks: uid 0 seen four times, two node files read, `taken.sh` got 11 of 15 | FAIL, the same 7 |
| The starter keeps group 0 | FAIL: `groups ['0']` on every process | not run |
| Postgres, unpacked root, user range | works | works |
| EROFS, overlay in memory, no gofer | works | works (`measure.sh`) |
| EROFS, overlay `self`, no gofer | the start fails: `StartRoot" failed: EOF: the sandbox exited before the container started` | not run |
| Volume mapped by `mount -o X-mount.idmap=b:0:BASE:65536`, and by `runsc` | both work | by `runsc` |
| The merged tree against `umoci`'s unpack: type, mode, owner, links, SHA-256 | no difference, Postgres and s6 images | the same |

### What the processes hold

From `procs.py`, Postgres with its volume, on both machines:

| Process | uid, gid | Groups | Seccomp, no new privileges | Capabilities, in its own user namespace only |
|---|---|---|---|---|
| `runsc-sandbox`, gVisor's kernel | 1000000000 | none | 2, 1 | chown, dac_override, dac_read_search, fowner, fsetid, sys_ptrace |
| `gvisor_sentry`, the stubs that run the application's code | 1000000000 | none | 2, 1 | the same |
| `runsc-gofer` | 1000000000 | none | 2, 1 | chown, dac_override, dac_read_search, fowner, fsetid, sys_chroot |

All have their own user, network, mount, PID and cgroup namespaces.

| Setting | gVisor's kernel runs as | Its system-call filter for the node's files |
|---|---|---|
| directfs on, a volume through it | the range | read and write |
| directfs on, every mount `directfs=off` by annotation | the range | none |
| `--directfs=false` | 65534, shared by all instances, with no capability at all | none |

### Attempts from inside, and by a taken process

| Attempt | With the range | With no mapping |
|---|---|---|
| Root inside reads a node file `root:root` 0600 in a mounted folder | refused | read |
| The same, 0640 | refused; **read** if the starter keeps group 0 | read |
| Make a device node on the volume | refused | not tried |
| Leave a set-uid root program on the volume | **it works**: the node's disk holds `-rwsr-xr-x 0 0` | the same |
| `taken.sh`: 15 things, with every capability of the range and no filter | 15 refused | 11 got: `/etc/shadow`, the raw disk, its own memory limit, leaving its cgroup, signaling init |

The set-uid program raised a node user to root when the raw volume was mounted `suid`, and did not when mounted `nosuid`.

### Start and memory

`/bin/true` from start to end, median of 9. Memory: each of 10 (amd64: 8) idle instances, by the machine's available memory, good to about 3 MiB.

| | arm64 | amd64 |
|---|---|---|
| EROFS, overlay on disk (recommended) | 18 ms, 7 MiB | 35 ms, 8 MiB |
| EROFS, overlay in memory, no gofer | 15 ms, 3 MiB | 31 ms, 6 MiB |
| Unpacked root in the range | 17 ms, 6 MiB | 33 ms, 6 MiB |
| Unpacked root, no range (the Go build's way) | 18 ms, 5 MiB | 36 ms, 8 MiB |
| `runc`, unpacked root in the range | 13 ms, under 1 MiB | 20 ms, under 1 MiB |

An attached `runsc run` adds a root process of about 12 MiB for each instance; `--detach` leaves none. `exec` of `true` takes 4 to 5 ms (arm64).

Postgres, from a cold cache through `initdb` to ready, then `pgbench` for 8 s, on a loop device:

| | arm64 | amd64 |
|---|---|---|
| EROFS, volume by directfs | 3.2 s, 979 writes/s | 6.8 s, 431 writes/s |
| EROFS, volume by the gofer | 5.9 s, 725 writes/s | 12.2 s, 384 writes/s |
| Unpacked, volume by directfs | 3.1 s, 581 writes/s | 6.7 s, 442 writes/s |
| Unpacked, volume by the gofer | 4.3 s, 705 writes/s | 12.3 s, 383 writes/s |

The write rates swing with the disk. On EROFS, `initdb` through the gofer took about 1.8 times as long on both machines, so the volume stays on directfs. An EROFS file is not compressed: Postgres is 113 MiB as blobs and 303 MB as EROFS (arm64). `mkfs.erofs` took 0.2 to 0.8 s an image.

### Overlay, output, ends

- **The overlay's medium.** `memory` counts against the instance: 200 MiB of writes at a limit of 128 MiB killed it. `self` is a file in the instance's own folder, and the same writes passed.
- **Its size limit** holds: a write past it fails, `df` shows it full, the application still answers. gVisor's kernel enforces it, not the node, so a taken process could write past it. The next section bounds it.
- **`/tmp` is outside it.** On an image whose `/tmp` is empty, gVisor mounts a memory folder there with no size. 400 MiB into it at 256 MiB ended the instance. The spec below declares `/tmp` with a size.
- **A memory kill** ends the whole instance, whichever process inside grew. `memory.events` counts `oom_kill`; `runsc`'s process ends by signal 9. An application that kills itself ends with status 137 and counts none.
- **Output.** gVisor writes to each descriptor at its own offset. With both outputs on one plain file, one overwrote the other. A pipe, or a file opened to append, keeps both.
- **Killing.** After `cgroup.kill`, `runsc delete --force` and removing the cgroup, no process, mount, cgroup or overlay file was left. `runsc` keeps one empty network namespace mounted under its `--root`.
- **The supervisor killed**: the instance goes on, and its writes to output fail with an I/O error.

### What bounds the overlay on the node

`bound.sh` puts the execution's root folder and `runsc`'s log on an ext4 filesystem of their own, in a file of 288 MiB reserved by `fallocate`, for an overlay of 256 MiB. Then it writes past gVisor's limit on the overlay file's own descriptor, as the range's uid with no group and no capability. arm64 first, 22 December 2026, one run of each:

| | Written past gVisor's limit, of 1,024 MiB tried | Files on the node's own disk that gVisor holds open for writing |
|---|---|---|
| On a filesystem of its own | 8 MiB, then "no space" | none |
| The break, `X8_BREAK=1`: on the node's disk | 1,024 MiB | the overlay's file, and `runsc`'s log, held by the gofer |

The application answered throughout. Making and mounting the filesystem took 8 to 36 ms. Run on amd64 as well: the same result, 8 MiB past the limit and then refused, PASS, and the break fails on the same 2 checks; the filesystem took 94 ms to make there. The same script shows two more things: an instance with only an IPv6 address answers the node, and a file of mode 0400 is read inside if a number of the range owns it, and not, even by root inside, if the node's root does.

### `/run`, `scratch`, capabilities

- As published, all four write to `/run` in the overlay; the s6 image also runs its services from it.
- `scratch` works as a memory folder with `uid=`, `gid=` and `size=`. nginx as user 1000 needs two: `/run` and `/var/cache/nginx`. Without them it ends at once with status 1. Postgres as user 70 needs none.
- Taking one capability away at a time (amd64): all four images need **chown, setuid, setgid**, and the s6 image needs **dac_override**. None needed fowner, fsetid, kill, setpcap or net_bind_service. Port 80 was bound by a process with no capability at all. The nine give nothing on the node, so keep them for images not tried here.
- A user other than root holds none of the nine inside, though the spec lists them.

## What the builder uses

`runsc` flags: `--root DIR`, `--log FILE`, then `run --detach --bundle B --pid-file P ID`. Everything else at its default: `--directfs=true`, `--platform=systrap`, `--network=sandbox`, `--host-uds=none`. `--log` keeps `runsc`'s own errors apart from the application's.

OCI spec, beside the usual `/proc`, `/dev`, `/dev/pts`, `/dev/shm` and read-only `/sys`:

```json
{
  "root": {"path": "<instance folder>/root", "readonly": false},
  "process": {
    "user": {"uid": 0, "gid": 0}, "noNewPrivileges": true, "terminal": false,
    "capabilities": {"bounding": ["the nine"], "effective": ["the nine"], "permitted": ["the nine"]}
  },
  "linux": {
    "namespaces": [{"type": "pid"}, {"type": "mount"}, {"type": "ipc"}, {"type": "uts"},
                   {"type": "network", "path": "/run/netns/<instance>"}, {"type": "user"}],
    "uidMappings": [{"containerID": 0, "hostID": 1000000000, "size": 65536}],
    "gidMappings": [{"containerID": 0, "hostID": 1000000000, "size": 65536}],
    "cgroupsPath": "/<slice>/i-<execution>"
  },
  "mounts": [
    {"destination": "/tmp", "type": "tmpfs", "source": "tmp", "options": ["nosuid", "nodev", "mode=1777", "size=64m"]},
    {"destination": "/etc/hosts", "type": "bind", "source": "...", "options": ["bind", "ro", "nosuid", "nodev"]},
    {"destination": "/data", "type": "bind", "source": "<raw volume>/data", "options": ["bind", "rw", "nosuid", "nodev"],
     "uidMappings": [{"containerID": 0, "hostID": 1000000000, "size": 65536}],
     "gidMappings": [{"containerID": 0, "hostID": 1000000000, "size": 65536}]}
  ],
  "annotations": {
    "dev.gvisor.spec.rootfs.source": "<image>.erofs",
    "dev.gvisor.spec.rootfs.type": "erofs",
    "dev.gvisor.spec.rootfs.overlay": "self",
    "dev.gvisor.spec.rootfs.options": "size=256m",
    "dev.gvisor.spec.mount.hosts.source": "<the source of /etc/hosts>",
    "dev.gvisor.spec.mount.hosts.type": "bind",
    "dev.gvisor.spec.mount.hosts.share": "shared",
    "dev.gvisor.spec.mount.hosts.directfs": "off"
  }
}
```

Rules that go with it:

- **`root.path`** is an empty folder for each execution, on a filesystem of the execution's own (`bound.sh`). The overlay's file is made there, owned by the node's root. `--log` goes on the same filesystem.
- **The EROFS file** is made by `mkfs.erofs --quiet -x-1 --tar=f OUT`, with the merged tar on its standard input (or named after OUT). It keeps each file's time. Two makings differ in 7 bytes, the build time and its checksum, even with a fixed `-U`; `-T0` makes them equal, and sets every file's time to 0. So hash the file after it is made, and do not expect two nodes to agree.
- **The EROFS file** can be root's, mode 0600: `runsc` opens it and passes it on. An unpacked root is reached by path, so each folder above it must let the range through.
- **The volume** is mapped by `runsc`, by the mount's `uidMappings`, and not by `mount`. Both work. This way leaves no mount on the node. **The raw volume must be mounted `nosuid,nodev`**, beneath a folder of mode 0700.
- **The cgroup** is new for each execution, made and limited by us before the start: `memory.max`, `memory.swap.max`, `memory.oom.group`, `pids.max`. In a cgroup that already exists `runsc` writes no memory limit. One it makes itself gets the limit, but an attached `runsc run` removes it at the end, before its `memory.events` can be read.
- **Never start again in a cgroup after `cgroup.kill`.** On this kernel every process cloned into it afterwards is killed at once, with or without gVisor. Shown on both machines with a bare `clone3`.
- **The starter** calls `setgroups([])`, becomes a child subreaper, gives `runsc` a pipe for output, and reaps the process in the pid file. Its exit status is the application's.
- **`directfs=off`** goes on every mount that is not a volume, so an instance with no volume gets the strictest filter. **Since 23 December 2026 it goes on volumes too** ([ADR 0013](../../docs/adr/0013-isolation-classes.md)), and `spec.py` does so unless it is given `directfs=on`.

## Exact versions

Of the runs above. On 23 December 2026 `run.sh check` and `bound.sh` passed on amd64 and on arm64, both on kernel 6.8, under release-20261222.0, which `run.sh` now pins, with every mount through the gofer.

| | |
|---|---|
| gVisor | release-20261130.0, `gvisor.tar.bz2`, SHA-512 checked against the release's own and pinned in `run.sh` |
| `runsc`, SHA-256 | arm64 `9dfe4ea6efc878d7c22d4e1340bdd533fcd626a56f330947d76166d05766eb36`; amd64 `dd4eb307fa9af2954ab8995fdbbfaa52b598b226f5ab30b2bcf33eaa37df58a2` |
| `gvisor_sentry`, SHA-256 | arm64 `acfe50233d016cf5b6096335b32fb5fb70530dc00589c8d9c1d58d3156a49a72`; amd64 `68c68456240ae23d8a1ed8cfc38c2036974beab4ad72ee379000c6f0f60ce467` |
| Tools | erofs-utils 1.7.1-1build2, util-linux 2.39.3-9ubuntu6.7, skopeo 1.13.3, runc 1.3.4-0ubuntu1~24.04.1, umoci 0.4.7 |
| Images, by list digest | in `run.sh`: `postgres:17-alpine`, `nginx:1.29`, `redis:8`, `linuxserver/nginx:latest`, as of 22 December 2026 |

`runsc` needs three of the release's seven sidecars beside it, in `gvisor-bin/`: `gvisor_sentry`, `gvisor-sentry-prewarmer`, `gvisor-proc-umounter`. All checks pass with the other four left out, about 83 MiB less.

## What this changes in the plan

- **Numbers above 65,535** need not refuse an image. A process with uid 100000 ran, and owned files in the root, since gVisor keeps those itself. Only a volume refuses such a number (`Invalid argument`). Refuse it only for a workload that mounts one.
- **A range can be reused** once the last process of its instance is gone, and the secret and declared files made for it. Nothing else on disk carries its numbers.
- **`ng-super`** starts `runsc` detached and is the parent of gVisor's processes.
- **The bundle** carries three sidecars as well as `runsc`.

## Limits and what was not shown

- gVisor's EROFS has no extended attributes, so file capabilities in an image are lost (read in its source, not run). With `noNewPrivileges` they and set-uid programs do nothing anyway: an image that needs `sudo` does not work.
- An unpacked root in a range cannot hold an image's device nodes. The s6 image ships five.
- `taken.sh` stands for a taken process. It has the range's uid, namespace and every capability there, and none of the descriptors gVisor holds open: `bound.sh` tries the overlay's, and the volume's, the output's and the network's were not tried. No flaw in gVisor was used, and the kernel's own flaws are not covered: capabilities in a user namespace open kernel code that a process with none cannot reach, held back here by gVisor's filter.
- `runsc` itself runs as the node's root for the moment of a start, an `exec`, a kill and a delete. The checks look while an instance runs.
- No script here repeats these, which were run by hand: the table of directfs settings, the Postgres times, the capabilities taken away one at a time, the bare `clone3` after `cgroup.kill`, the comparison with `umoci`. The start and memory figures are without a network.
- Not run: calls out over IPv6, a hostile EROFS file, many instances under load, a restart of the machine, XFS, a kernel other than 6.8.
- Four images are not all images.

## GitHub's hosted runners

Not run. By its published description the `ubuntu-24.04` image has what `run.sh` needs: Ubuntu 24.04, kernel 7.0.0-1020-azure, and root by `sudo`. gVisor's default platform needs no `/dev/kvm`. For `ubuntu-24.04-arm` the kernel was not found in its description. Two risks: another kernel than the one tested, and Docker Hub's limit on anonymous pulls from shared addresses. **This workflow is untested:**

```yaml
name: x8 sandbox root
on:
  workflow_dispatch:
  push:
    paths: [experiments/x8-sandbox-root/**, .github/workflows/x8.yml]
permissions:
  contents: read
jobs:
  x8:
    strategy:
      fail-fast: false
      matrix:
        os: [ubuntu-24.04, ubuntu-24.04-arm]
    runs-on: ${{ matrix.os }}
    timeout-minutes: 15
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: uname -r && sudo experiments/x8-sandbox-root/run.sh all
      - name: The break must fail, and for the reason named
        run: |
          sudo X8_BREAK=1 experiments/x8-sandbox-root/run.sh check | tee break.log || true
          grep -q '^FAIL' break.log && grep -q 'FAIL.*uid 0' break.log
```
