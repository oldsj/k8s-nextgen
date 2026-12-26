**Of 35 well-known public images, 11 start and serve on IPv6 in the Sandbox class as they are, 18 do with a named change (a writable path, a listen address, a user-owned /run, a config value), 3 start and then need a database, a configuration or a device, 2 do not run, and 1 is not settled. The rule that stops the most is the read-only root, not the user rule or the IPv6 rule. Only one image needs a capability (a tunnel client). The IPv6 rule stops 8 of the 35.**

## The question

Which published container images start and serve in the first build's Sandbox class as it is: under runsc, as a fixed non-root user, with no added capabilities, with listeners that must be reachable on IPv6? For each image: yes; yes with a named change; or no, and why.

## What was run

One VM: x86_64, 4 vCPUs, 8 GiB, Ubuntu 24.04, kernel 6.8, runsc release-20261130.0, skopeo 1.13.3, umoci 0.4.7. Five passes on 12 December 2026, about 70 runs in all, each a single short run:

```sh
X6_ENV=../local.env X6_PAR=3 experiments/x6-image-sweep/run.sh LIST
experiments/x6-image-sweep/run.sh clean
```

`example.list` shows the list format. The full list of 35 is not kept here; the figures below are of that list. For each image `run.sh` does this, with no orchestrator code:

1. Checks the reference has a linux/amd64 image, and reads the image's config `User` and whether `/etc/passwd` names that user.
2. Pulls with skopeo and unpacks with umoci, as the build's agent does. The spec is umoci's, patched as the agent patches it: the user by number (the image's own if it names one other than root, else 1000:1000), umoci's default capabilities (three, none usable by a user other than root) and nothing added, `no_new_privileges`. Then the stricter parts of this question: a read-only root (the build itself gives the root runsc's overlay), `/tmp` as a tmpfs, and each `VOLUME` the image declares as a tmpfs owned by the user it runs as. The workload's own network namespace has IPv4 and IPv6 addresses and outbound IPv4 through NAT.
3. Starts it with `runsc run --detach` and watches it for 60 s.
4. Reads its listeners from the sandbox's `/proc/net/{tcp,tcp6,udp,udp6}` with a static busybox copied into the root, and connects to each TCP port from the node over IPv6 and over IPv4.
5. Reads memory after 60 s: the sandbox cgroup's `memory.current`, and runsc's own figure (`runsc events --stats`).

Pass one gave each image its defaults plus only what it refuses to start without (a license flag, a subcommand). Later passes tried the one change its output asked for. An image that fails only for want of a database or a configuration counts as "starts: needs X", not as a no.

## Results

Images that declare root, or no user, ran as 1000:1000. Every listener on `::` was reached from the node over IPv6 and over IPv4.

| Answer | Images | What it took |
|---|---|---|
| Yes, as they are | 11 | At most a subcommand, a license flag or a small script. Language runtimes (Node, Bun, a JRE), a key-value store and several Go servers are among them |
| Yes, with a named change | 18 | A writable path, a user-owned `/run`, a listen address, or a configuration file |
| Starts, needs X | 3 | A database, or a configuration and a device |
| No | 2 | One needs `NET_ADMIN` and a tunnel device: the capability rule stops it, by design. One has an s6-overlay init whose log service exits 1 as a user other than root, also with `/run` and its configuration folder user-owned |
| Not settled | 1 | A database that aborts as its own user (exit 134) and prints nothing |

The changes, by the well-known image or framework that shows each:

- **A writable path.** Postgres exits when it cannot write its lock file in `/var/run/postgresql`; an operator gives it that path. Others exit with EROFS on their own data, log or configuration folder.
- **A user-owned `/run`.** An init of the s6-overlay family exits with `/run belongs to uid 0`. It runs with a tmpfs there that the user owns, or when the image's own program is started directly.
- **A home folder.** Software that writes below `$HOME`, which is `/root`, needs `HOME` set to a writable path.
- **A listen address.** nginx-unprivileged listens on `0.0.0.0:8080` until its config says `listen [::]:8080;`. mosquitto listens on loopback only until it has a config file. Python's `ThreadingHTTPServer(("", port))` binds `0.0.0.0`; an `AF_INET6` server on `::` with `IPV6_V6ONLY` off serves both. qdrant takes `QDRANT__SERVICE__HOST=::`; that run was refused by Docker Hub (below).
- **For a runtime image the listen address is the application's choice.** Node's `listen(port)` and Bun's `Bun.serve({port})` with no host bind `::` and take IPv4 too.

Two of the IPv6 changes, nginx's among them, are named from documentation and were not run. Three of the 18 still listened on IPv4 only after the change that made them start, so each needs a second one.

## By rule, across the 35

- **Read-only root: 16** need a writable path the image does not declare as a `VOLUME`. The build's own class gives the root runsc's overlay, so most of these would start there; a declared volume per path is the clean change.
- **Starting as root: 6** are stopped by it as they are, all with an s6-overlay init that refuses a `/run` it does not own. With a tmpfs `/run` owned by the user four run, one runs when started directly, and one does not. 27 of the 35 declare root. Apart from those six and the tunnel client, none failed for the user: each ran as 1000, or failed for something else.
- **IPv4-only listeners: 8,** as they are or after the change that made them start. Go, Node, Bun, Java, .NET and Rust servers in this set bind `::` by default.
- **Capabilities: 1.**

## Other findings

- **Port 80 as a non-root user.** A server bound port 80 as uid 1000 with no capability inside runsc. Linux would refuse that bind to a non-root user unless `ip_unprivileged_port_start` allows it; the reason runsc allows it was not looked into (inference: gVisor's netstack does not apply the privileged range).
- **umoci 0.4.7 cannot read zstd layers.** Unpack fails with `blob is not correct mediatype`. `run.sh` copies such an image again with `--dest-compress --dest-compress-format gzip`, which umoci then reads. The build's agent unpacks with umoci too, so it will meet the same images.
- **nginx-unprivileged's IPv6 script does not run here.** Its entrypoint script that adds `listen [::]:8080` cannot edit a read-only root, and with a writable root it still skips, because the unprivileged image's `default.conf` differs from the packaged one. The listen line belongs in the config.
- **A Go server may reject `"address": "::"`** (`too many colons in address`) and take `"[::]"`.
- **An example configuration can cost more than the software.** One image's default configuration downloads a 968 MiB database, and the sandbox died at 32 s.
- **Memory at rest** is small for most: under 50 MiB for 16 of the images that stayed up, 100 to 230 MiB for web apps on .NET, Node, Python and Elixir, and 0.4 to 1.2 GiB for the three largest. runsc's own figure differs from the cgroup's in both directions (85 against 25 for one server).

## What was not run

- **Docker Hub refused further anonymous pulls** (`toomanyrequests`) late in the sweep. Four retests went unrun.
- Nothing was served beyond the listener check: no request was sent past the TCP connect, no data was written to a real volume, and no device was attached.
- One run per image, on one VM. Memory after 60 s is a single reading.
- Images that need a credential to pull were not tested.
