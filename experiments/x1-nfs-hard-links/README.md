**Yes, but only on an export that maps every request to the volume's owner (`all_squash,anonuid=<owner>,anongid=<owner>`) or does not squash root. On a root-squashing export the answer is no: the sandbox's first create fails with `EACCES` (`mkdir` in the owner's 0755 folder), or with `EPERM` in a 0777 folder, because runsc reaches the NFS client as host root.**

Where links work, three gVisor defects remain:

1. An unlinked name leaves a `.nfsXXXX` file. The file keeps the data after both names are gone, and it stays until the sandbox stops.
2. Because of those files, `rm -r` of a download folder fails with `ENOTEMPTY`.
3. Over two client mounts (two nodes), the server can give a deleted file's inode number to a new file. The sandbox that held the old file then gets `ESTALE` reading the new one. This was seen in each sandbox run where the number was reused, and in no host run.

The checks go further than links. File locks do not reach between sandboxes. inotify reports nothing. A `close` without `fsync` drops `ENOSPC`.

# X1: hard links between two gVisor sandboxes on one NFS mount

The question comes from [ADR 0006](../../docs/adr/0006-volume-classes.md): "Hard links work between workloads that attach the same path, as a download client and a media server need when one hands files to the other without a copy". The ADR also says that link is "tested before Shared volumes are built". The defects it and [research/sandbox-passthrough.md](../../docs/research/sandbox-passthrough.md) (section 1) list are checked here as well.

Setup: sandbox A (the downloader) writes into `dl/`, and sandbox B (the library) links A's files into `lib/`. Both run as the volume's owner, 1500:1500. The same steps run three ways:

- as plain host processes on the same mount (the control),
- as two runsc sandboxes on the NFS mount,
- as the same two sandboxes on a local disk (a second baseline).

## What was run

**Machine.** The spike VM: Ubuntu 24.04.5 LTS, kernel 6.8.0-147-generic, 4 vCPUs, 7.8 GiB of memory, and an empty 40 GiB second disk.

**Software.**

- runsc release-20261130.0, the release the first build is checked against.
- The kernel NFS server (`nfs-kernel-server` 1:2.6.4-3ubuntu5.1). It exports an ext4 filesystem on the second disk to the VM itself, over the loopback address.
- The client mounts take the kernel's defaults: `hard,proto=tcp,timeo=600,retrans=2`, attribute caching on, and no `actimeo`, `noac` or `lookupcache` options.

**The NFS versions and mounts.**

- NFSv4.1 and NFSv3, each as one mount shared by A and B. This is two instances on one node.
- Each version again as two mounts made with `nosharecache`, A on one and B on the other. This stands in for two nodes.

**runsc flags: the agent's.**

- `runsc --root <state> --overlay2=root:self,size=536870912 run --bundle <bundle> <id>`. This is what the first build's agent gives runsc (`experiments/first-build/internal/agent/sandbox` and `internal/agent/agent/exe.go`). The 512 MiB is `release.RootfsWrites`.
- Everything else is runsc's default: platform systrap, `--directfs=true`, `--file-access-mounts=shared`, and `--network=sandbox` in a network namespace of the sandbox's own.
- The volume is an OCI bind mount with options `rbind,rw` at `/data`. The process user is `{uid: 1500, gid: 1500}`, the volume's owner, as ADR 0006 requires.
- One variant adds `--directfs=false`, so every file operation goes through the gofer.

**What differs from the agent.**

- The bundle comes from `runsc spec` rather than from an image.
- The sandbox starts with `run --detach`, and the checks run in it with `runsc exec --user 1500:1500`.
- No cgroup limits are set.

None of these touches the file path.

**The probe.** One static Go binary, `probe/`, built on the laptop with go1.26.5: `GOWORK=off CGO_ENABLED=0 GOOS=linux GOARCH=amd64 nice -n 19 go build -p 2 -trimpath`. It makes one system call per step: write, link, rename, unlink, stat, read, hold open, wait for a change, inotify watch, `fcntl` and `flock` locks, and fill a disk. It prints the result and the errno name. The same binary runs as a host process (through `setpriv --reuid=1500 --regid=1500 --clear-groups`) and inside each sandbox.

**Commands.** The commands run from the repository root. `experiments/local.env` names the VM (`MICROVM_SSH`); `X1_ENV` names another file that does. `run.sh` copies itself to the VM and runs there under `sudo`.

| run | export options (`X1_EXPORT_OPTS`, given to `setup`) | command |
|---|---|---|
| 1 | `rw,sync,no_subtree_check` (the default: root is squashed) | `run.sh setup`, then `run.sh test v41` |
| 9, 10 | the same | `X1_WAIT_MS=3000 run.sh test v41`; then the same with `X1_RUNSC_EXTRA=--directfs=false` |
| 11 | `rw,sync,no_subtree_check,no_root_squash` | `X1_WAIT_MS=3000 run.sh test v41` |
| 2, 3, 4, 5 | `rw,sync,no_subtree_check,all_squash,anonuid=1500,anongid=1500` | `run.sh test v41`, `test v3`, `test two41`, `extras v41` (each with the default 70 s wait) |
| 6 | the same | `run.sh test two3` (70 s wait) |
| 7, 8 | the same | `X1_WAIT_MS=3000 run.sh test two3` (twice), once with `test v41` |
| 12 | the same | `X1_WAIT_MS=3000 X1_RUNSC_EXTRA=--directfs=false run.sh test v41` |
| 13, 14 | the same | `run.sh enospc` (run 13 with `fsync` only; run 14 and two repeats, with and without) |
| 15, 16 | the same | `X1_WAIT_MS=2000 run.sh test v41`; `run.sh extras v41` |
| 17 | the same | `X1_WAIT_MS=10000 X1_RUNSC_EXTRA=--directfs=false run.sh test two3` |
| last | — | `run.sh clean` |

`run.sh all` runs setup, the four tests, extras, enospc and clean in one go, on the export given.

## Results

### The link checks

The checks are in `test_run` in `run.sh`. A cell gives the result of every run of that kind.

| check | host, one mount | sandbox, root squashed (runs 1, 9, 10) | sandbox, one mount, `all_squash` or `no_root_squash` (2, 3, 7b, 11, 12, 15) | host, two mounts (4, 6, 7, 8, 17) | sandbox, two mounts (4, 6, 7, 8, 17) | sandbox, local disk |
|---|---|---|---|---|---|---|
| c0: A writes as 1500 into a 0777 folder | ok, owned 1500 | **`EPERM`**, nothing left on the server | ok, owned 1500 | ok | ok | ok |
| c1: B links A's file | pass | **fail** (A's `mkdir` of its folder got `EACCES`; B's link got `ENOENT`) | pass | pass | pass | pass |
| c2: one inode, nlink 2, under both names, seen by both | pass | fail | pass | fail: one side sees nlink 1 (attribute cache) | fail, the same as the host | pass |
| c3: link to a temporary name, then rename over an existing library file | pass | fail | pass | pass | pass | pass |
| c3b: the same, over a library name that is itself a link | pass | fail | pass | fail: stale nlink on one side | fail, the same as the host | pass |
| c4: A unlinks its original; the library name keeps the data | pass, no `.nfs` file | fail | pass, but **one `.nfsXXXX` file** stays and nlink stays 2 | pass, no `.nfs` file | pass, **one `.nfs` file** | pass |
| c7: B then removes the library name too | pass, nothing left | fail | **fail: the `.nfs` file still holds the 6 bytes, 1 link** | pass | **fail, the same** | pass |
| c4b: A runs `rm -r` on a download folder whose file the library linked | pass | — | **fail: `ENOTEMPTY`**, a `.nfs` file left in the folder | pass | pass | pass |
| c4b: the library copy reads the data afterwards | pass | fail | pass | pass | pass | pass |
| c5: B holds a file open while A unlinks it; B reads through its descriptor | pass | fail | pass (a `.nfs` file stays until the sandbox stops) | v4.1 pass; v3 **`ESTALE`** | v4.1 pass; v3 `ESTALE`, the same as the host | pass |
| c8: B reads five new files made by A after c5 | all read | — | all read (no inode number reused) | all read, **including one that reused c5's number** (runs 7, 17) | **`ESTALE` on the file that reused c5's number** (runs 8, 17); the others read | all read |

**Leftovers on one mount.** In run 15, three `.nfs` files stood on the server while both sandboxes ran. One second after B stopped, one remained. None remained after A stopped. A host process's `rm -r` of the run folder then succeeded.

Over two mounts, the files stayed until the sandboxes stopped, as on one mount. `--directfs=false` changes none of this (runs 10, 12, 17).

**The export decides whether anything works.** The same sandbox, with the same user and flags, behaves three ways:

- **root squashed:** nothing can be created;
- **`no_root_squash`:** works (run 11);
- **`all_squash,anonuid=1500,anongid=1500`:** works.

Host processes running as 1500 work on all three.

The cause can be seen on the VM. `run.sh` prints the identity of each sandbox's processes (run 16):

| process | uids and gids | CapEff | uid_map |
|---|---|---|---|
| sentry | 0 0 0 0 | `000000000008001f` | `0 0 4294967295` |
| gofer | 0 0 0 0 | `000000000004001f` | the same |

So every file operation reaches the NFS client as host root, whatever user the sandbox's process has. See Inference for how gVisor then sets the owner.

**Writing as user 0** (run 5 and run 16, `all_squash` export, one v4.1 mount):

- A host process as 0:0 writes, and the file is owned 1500:1500 on the server.
- A sandbox process as 0:0 gets `EPERM`, and nothing is created.

### How long B takes to see A's change (c6)

B polls without pause from just before A's change. A figure is milliseconds from the moment A's call returned. "Not seen" means not within the wait.

| what B waits for | one mount, v4.1 and v3 (runs 2, 3) | two v3 mounts, host (run 6, 70 s wait) | two v3 mounts, sandbox (run 6) | two v3 mounts, sandbox, directfs off (run 17, 10 s wait) | two v4.1 mounts, host (run 4) | two v4.1 mounts, sandbox (run 4) |
|---|---|---|---|---|---|---|
| a write's new size | ≤ 0.8 ms, host and sandbox | 2580 | 2570 | 2569 (host 2578) | 2579 | not seen in 70 s |
| new content of a rewritten file | ≤ 0.8 | at once | **`ESTALE` for 70 s** | at once | not seen in 70 s | not seen in 70 s |
| a new link's name | ≤ 1.2 | 29581 | 59578 | 401 (host: not seen in 10 s) | 59579 | 39477 |
| the old name's nlink 2 | ≤ 1.2 | 2581 | 5578 | 402 (host 2583) | 5579 | 39479 |

The other runs agree:

- Runs 7 and 8 (3 s wait) saw no new name within 3 s on either side.
- Every two-mount run saw the new size within 2.57 to 2.59 s on both sides, except the v4.1 sandbox.

The sandbox's own path adds no fixed delay; the NFS client's caches set it, as for host processes. Over two v4.1 mounts some changes were never seen, even by host processes (see Not run).

### Other checks (run 5, repeated in run 16; `all_squash`, one v4.1 mount)

| check | host processes | two sandboxes |
|---|---|---|
| e1: inotify watch on `lib/` while A links and writes there | 4 events | **0 events** |
| e2: `fcntl` lock: B tries while A holds it | `EAGAIN` | **B gets the lock** |
| e2: `flock`: B tries while A holds it | `EAGAIN` | **B gets the lock** |
| e3: a write as user 0 | ok, owned 1500:1500 | **`EPERM`** |

Run 16's host `fcntl` gave B the lock too, but A's own lock call waited 42 s for it. The NFS server had restarted moments before, and run 16's `flock`, a second later, gave `EAGAIN`. Run 5 is the clean control. Inference: the wait was the server's NFSv4 grace period.

### A full export (`run.sh enospc`, runs 13 and 14 and two repeats)

The export is a 32 MiB ext4 file (24 MiB free), exported with the same `all_squash` options and mounted as v4.1. 64 MiB is written in 1 MiB writes. Then `fsync` and `close`, or `close` alone:

| | `write` | `fsync` | `close` | bytes on the server after |
|---|---|---|---|---|
| host, with fsync | ok | `ENOSPC` | ok | 30408704, 29360128, 29360128 |
| host, close only | ok | — | **`ENOSPC`** | 0 |
| sandbox, with fsync | ok | `ENOSPC` | ok | 0 |
| sandbox, close only | ok | — | **ok** | 0 |

## What it means for ADR 0006 and the research note

These are findings for the owner. The documents are not changed here.

- **"Hard links work between workloads that attach the same path."** True on an `all_squash` export whose anonymous user and group are the volume's owner, or on a `no_root_squash` export. False on a root-squashing export, which is the NFS server's default.
- **"An export that squashes root refuses user 0, which writing as the volume's owner avoids."** Not true under runsc. A sandbox writing as the owner, 1500, is refused on a root-squashing export too. The sentry and gofer act on the NFS client as host root, so the squash applies to every write the sandbox makes. A sandbox writing as user 0 is refused even on the `all_squash` export, where a host process as user 0 succeeds.
- **"Unlinking one of several hard links leaves a `.nfsXXXX` file, so a recursive delete fails."**
  - Confirmed, on one mount, with directfs on or off.
  - The file also keeps the data after the last name is removed. It goes only when the sandboxes stop, so space is not freed while they run.
  - Over two mounts the `.nfs` file still appears, but `rm -r` of the download folder passed (runs 4, 6, 17).
- **"Some write errors at `fsync` and `close` are dropped."** Half confirmed for NFS:
  - `fsync` reported `ENOSPC` in the sandbox as on the host.
  - `close` without `fsync` returned ok in the sandbox, where the host's returned `ENOSPC`. A program that writes and closes without `fsync` loses its data on a full volume and is told nothing.
- **"Whether file locks reach the NFS server is not known."** Now known for this case: between two sandboxes on one mount they do not. B takes a lock A holds, with `fcntl` and with `flock`. Inference: each sentry keeps its own locks.
- **"gVisor sets up no notification of changes made outside the sandbox."** Confirmed: no inotify events, here even for changes made by another sandbox on the same mount.
- **Not in the documents: `ESTALE` on a reused inode number.** After B held a file A deleted, the server gave that inode number to a new file of A's. B's sandbox could not read the new file, while a host process B could. Seen with directfs on (run 8) and off (run 17). A file that cannot be read for at least 70 s is a defect a media library would meet in normal use.

## Not run

- **Two real nodes.**
  - The two-node case is two `nosharecache` mounts on one VM, over the loopback address.
  - For NFSv3 that is a fair stand-in.
  - For NFSv4.1 it is not: both mounts share one client identity, so the server gives delegations and does not recall them between the two. That is the likely reason some v4.1 changes were never seen (inference).
- **A real NAS export**, another NFS server, `sec=krb5`, or a server whose `anonuid` is not the owner.
- **Mount options other than the kernel's defaults**, such as `actimeo`, `noac` or `lookupcache=none`.
- **runsc variants other than `--directfs=false`.** Not tried: rootless runsc, `--file-access-mounts=exclusive`, a release later than 20261130.0 (gVisor PR #18025 merged on 7 December 2026 and touches the gofer's inode cache), and the KVM platform.
- **Errors other than `ENOSPC`.** `EDQUOT` and `EIO` were not provoked.
- **The checks under load or at scale.** Each case ran once or twice, with a few small files. Nothing measured large-file throughput.
- **Why the sandbox's file is 0 bytes on the server** after `fsync` returned `ENOSPC`, where the host's held about 29 MiB.
- **A search of gVisor's tracker for the inode-reuse `ESTALE`.** One web search found no gVisor report. The closest are gVisor PR #18025, which is not about NFS or `ESTALE`, and an issue in another sandbox project with the same mechanism (sources below).

## Inference, marked as such

- **Why the export matters.** The sentry creates the file as host root. Inference: gVisor then sets the owner to the sandbox process's user. This would explain all three exports and the user 0 case:
  - with root squashed to nobody, the create fails in the owner's 0755 folder; in a 0777 folder the chown to 1500 fails with `EPERM`, and gVisor removes the file;
  - with `no_root_squash`, both steps succeed;
  - with `all_squash` to 1500, the file is born owned by 1500, so a chown to 1500 changes nothing and succeeds, while a chown to 0 fails with `EPERM`.

  What was seen: the sentry's identity, the errors, and that nothing is left on the server. The chown step itself was not traced.
- **The `.nfsXXXX` files.**
  - The Linux NFS client renames a file it still has open rather than removing it ("silly rename"). The sentry, or the gofer with directfs off, keeps a host descriptor for a file it has looked up, so the name is busy. gVisor #17693 describes the sentry holding host descriptors after one hard link is unlinked.
  - Over two mounts, the folder delete passed while c4 still left a file. Inference: the holder that matters is a sandbox on the same NFS client as the delete. In c4 that was A itself, which had looked the file up under both names; in c4b on two mounts, only B, on the other mount, had.
- **The `ESTALE` on reused inode numbers.** Inference: the sentry keys its cache of host files by inode number and device. It serves a new file with the same number from a stale entry for the deleted one. A host process does not.
  - Run 6 did not record the new file's number, so its 70 s of `ESTALE` is attributed to the same cause by inference.
  - A web search result describes the same mechanism for bind mounts on NFS in another project (microsandbox #1937). The page itself was not read.
- **The visibility delays.** About 2.6 s for a size change fits the NFS client's file attribute cache (`acregmin`, 3 s by default; B's last look came just before A's change). Up to 60 s for a new name fits the directory attribute cache's ceiling (`acdirmax`, 60 s by default). These are the kernel client's defaults, not gVisor's.

## The VM afterwards

`run.sh clean` was run last and checked by hand on the VM. The checks found:

- no mounts under `/srv/x1` or `/mnt/x1`, and no loop devices;
- no `/var/tmp/x1`, `/run/x1` or `/etc/exports.d/x1*`;
- no network namespaces and no runsc processes;
- the second disk blank (no signature);
- `nfs-server`, `nfsdcld`, `rpcbind`, `rpcbind.socket` and `rpc-statd` stopped, and `nfs-server`, `rpcbind`, `rpcbind.socket` and `nfs-blkmap` disabled;
- the `nfsd` module unloaded.

Three cleanup problems turned up and are fixed in `clean`:

- An unmount was refused while nfsd still held the small export, until the server stopped.
- runsc leaves a namespace file mounted in its state folder.
- The `nfsd` module could be unloaded only a moment after its filesystem was unmounted.

What stays:

- The packages `nfs-kernel-server`, `nfs-common`, `rpcbind`, `keyutils` and `libnfsidmap1`, installed by `setup`.
- The NFS client modules (`nfs`, `nfsv3`, `nfsv4`, `lockd`, `sunrpc`), loaded until a reboot.
- `/run/rpc_pipefs`, and the `nfs-client`, `rpc_pipefs` and `rpcbind` targets, which `nfs-common` keeps active.

## Sources

- gVisor #17693, after one hard link is unlinked the sentry keeps holding host descriptors (open, November 2026; fix PR #17697 open). That this is what leaves the `.nfsXXXX` files on NFS is inference: <https://github.com/google/gvisor/issues/17693>
- gVisor #16043, "gofer: fsync(2)/close(2) drop deferred write errors (EDQUOT, ENOSPC, EIO) for files on FUSE/NFS bind mounts" (open, opened 20 October 2026; fix PR #17895 in review). It names `specialFileFD.OnClose()` as the close path NFS bind mounts take: <https://github.com/google/gvisor/issues/16043>
- gVisor #575, "Support for NFS" (open since July 2019); a comment of 25 January 2022: "uid=0 has EPERM on any fs operations": <https://github.com/google/gvisor/issues/575>
- gVisor #8089, no inotify for changes made outside the sandbox (open), as quoted in the research note: <https://github.com/google/gvisor/issues/8089>
- gVisor PR #18025, "gofer: Prevent inode cache reuse on file creation and race on socket …" (merged 7 December 2026; after review its fix was narrowed to bound sockets): <https://github.com/gvisor/gvisor/pull/18025>
- microsandbox #1937, "Linux bind mount on NFS: a new directory that reuses a deleted directory's inode number is unusable in the guest" (search result only): <https://github.com/superradcompany/microsandbox/issues/1937>
- gVisor filesystem guide: <https://gvisor.dev/docs/user_guide/filesystem/>
- gVisor directfs: <https://gvisor.dev/blog/2023/06/27/directfs/>
- `nfs(5)`, the client's attribute cache options `acregmin` and `acdirmax`: <https://man7.org/linux/man-pages/man5/nfs.5.html>
- `exports(5)`, `root_squash`, `all_squash`, `anonuid`: <https://man7.org/linux/man-pages/man5/exports.5.html>
