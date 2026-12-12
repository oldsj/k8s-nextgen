**Of 35 public images that a working home cluster runs, 11 start and serve on IPv6 in the Sandbox class as they are, 18 do with a named change (a writable path, a listen address, a user-owned /run, a config value), 3 start and then need a database, a configuration or a device, 2 do not run, and 1 is not settled. The rule that stops the most is the read-only root, not the user rule or the IPv6 rule. Only one image needs a capability (a VPN client). The IPv6 rule stops 8 of the 35; the two whose IPv6 change was run then listened on `::`.**

## The question

Which of the public container images a working home cluster runs today start and serve in this build's Sandbox class as it is: under runsc, as a fixed non-root user, with no added capabilities, with listeners that must be reachable on IPv6? For each image: yes; yes with a named change; or no, and why.

## What was run

One VM: x86_64, 4 vCPUs, 8 GiB, Ubuntu 24.04, kernel 6.8, runsc release-20261130.0, skopeo 1.13.3, umoci 0.4.7. Five passes on 12 December 2026, about 70 runs in all, each a single short run:

```sh
X6_ENV=../local.env X6_PAR=3 experiments/x6-image-sweep/run.sh LIST
experiments/x6-image-sweep/run.sh clean
```

`example.list` shows the list format. For each image `run.sh` does this, with no orchestrator code:

1. Checks the reference has a linux/amd64 image, and reads the image's config `User` and whether `/etc/passwd` names that user.
2. Pulls with skopeo and unpacks with umoci, as the build's agent does. The spec is umoci's, patched as the agent patches it: the user by number (the image's own if it names one other than root, else 1000:1000), umoci's default capabilities (three, none usable by a user other than root) and nothing added, `no_new_privileges`. Then the stricter parts of this question: a read-only root (the build itself gives the root runsc's overlay), `/tmp` as a tmpfs, and each `VOLUME` the image declares as a tmpfs owned by the user it runs as. The workload's own network namespace has IPv4 and IPv6 addresses and outbound IPv4 through NAT.
3. Starts it with `runsc run --detach` and watches it for 60 s.
4. Reads its listeners from the sandbox's `/proc/net/{tcp,tcp6,udp,udp6}` with a static busybox copied into the root, and connects to each TCP port from the node over IPv6 and over IPv4.
5. Reads memory after 60 s: the sandbox cgroup's `memory.current`, and runsc's own figure (`runsc events --stats`).

Pass one gave each image its defaults plus only what it refuses to start without (an EULA flag, a subcommand). Later passes tried the one change its output asked for. An image that fails only for want of a database or a configuration counts as "starts: needs X", not as a no.

## Results

Memory is the cgroup's `memory.current` after 60 s, in MiB. "Declared" is the image config's `User`: empty means root. Images that declare root ran as 1000:1000. Every listener marked `::` was reached from the node over IPv6 and over IPv4.

### Yes, as they are (11)

| Image | Declared | Listener | Memory | Given |
|---|---|---|---|---|
| valkey/valkey 9.1 alpine | root | `::` and `0.0.0.0` (two sockets) | 14 | |
| binwiederhier/ntfy 2.33 | root | `::`, port 80 | 25 | the `serve` subcommand |
| copyparty/ac 1.20 | root | `::` | 49 | |
| itzg/minecraft-bedrock-server | root | `::` (UDP 19132) | 557 | `EULA=TRUE` |
| itzg/minecraft-server java25 | root | `::` | 1214 | `EULA=TRUE`, `MEMORY=1G` |
| itzg/mc-router 1.54 | 65532 | `::` | 19 | |
| immich-app/immich-machine-learning 3.3 | root | `::` | 223 | |
| oven/bun 1.4 distroless (runtime) | 0 | `::` | 13 | a `Bun.serve({port})` script |
| node 24 alpine (runtime) | root | `::` | 26 | a `listen(port)` script |
| node 22 alpine (runtime) | root | `::` | 23 | the same script |
| eclipse-temurin 25 JRE (runtime) | root | `::` | 37 | `java -m jdk.httpserver -b ::` |

For the four runtime images the listen address is the application's choice, not the image's. Node's `listen(port)` and Bun's `Bun.serve({port})` with no host bind `::` and take IPv4 too. The Java line shows only that the JVM runs and can serve on `::`; the address there was given.

### Yes, with a named change (18)

| Image | Declared | As it is | The change | After the change |
|---|---|---|---|---|
| nginxinc/nginx-unprivileged 1.30 | 101 | `0.0.0.0:8080` only | `listen [::]:8080;` in its config | not run; inference |
| homeassistant/home-assistant 2026.10 | root | s6-overlay's init exits: `/run belongs to uid 0` | start `python3 -m homeassistant --config /config` directly, `/config` writable | `::`, 407 MiB |
| eclipse-mosquitto 2.0 | root | loopback only (no configuration means local only) | a config file with `listener 1883` | `::` and `0.0.0.0`, 12 MiB |
| zwavejs/zwave-js-ui 11.25 | root | exits: cannot write `/usr/src/app/store` | that path writable | `::`, 117 MiB |
| jellyfin/jellyfin 12.2 | root | `0.0.0.0:8096` only, 159 MiB | IPv6 turned on in its network settings | not run; inference |
| cloudnative-pg/postgresql 18.6 | 26 | exits: lock file in `/var/run/postgresql`, read-only | that path writable (an operator gives it one) | `::` and `0.0.0.0`, 96 MiB |
| seerr-team/seerr | node | exits: EROFS on `/app/config` | that path writable | `::`, 199 MiB |
| linuxserver/sonarr 4.0 | root | s6-overlay's init exits: `/run belongs to uid 0` | `/run` a tmpfs owned by the user | `::`, 114 MiB |
| linuxserver/radarr 6.4 | root | the same | the same | `::`, 128 MiB |
| linuxserver/prowlarr 2.7 | root | the same | the same | `::`, 128 MiB |
| linuxserver/qbittorrent 5.3 | root | the same; then no web UI: `$HOME` is `/root` | user-owned `/run` and `HOME=/config` | `::`, 44 MiB |
| pocket-id/pocket-id 2.19 distroless | 65532 | exits: `ENCRYPTION_KEY` unset, then `/app/data` read-only | the key, and `/app/data` writable | `::`, 34 MiB |
| kieraneglin/pinchflat | root | exits: EROFS in its permission check | a writable root (the path was not found) | web UI on `0.0.0.0:8945` only, 203 MiB |
| qdrant/qdrant 1.18 unprivileged | 1000:1000 | exits: `./storage` read-only | `/qdrant/storage` and `/qdrant/snapshots` writable | `0.0.0.0` only, 38 MiB |
| rustfs/rustfs 1.0 | rustfs (10001) | exits: telemetry cannot write `/logs` | `/logs` and `/data` writable | `::`, 37 MiB |
| project-zot/zot 2.1 | 0 | exits: `/var/lib/registry` read-only; writable, its example config downloads a 968 MiB scanner database and the sandbox died at 32 s | a minimal config with `"address": "[::]"` | `::`, 65 MiB |
| python 3.13 alpine (runtime) | root | stdlib `ThreadingHTTPServer(("", port))` binds `0.0.0.0` only | an `AF_INET6` server on `::` with `IPV6_V6ONLY` off | `::` (run on another image's Python) |
| microsoft playwright/python (runtime) | root | the same as Python | the same | inference |

Three of the 18 still listen on IPv4 only after the change that made them start (pinchflat, qdrant, and nginx until its config changes): each needs a second change, a listen address. For qdrant it is `QDRANT__SERVICE__HOST=::`; that run was refused by Docker Hub (below).

### Starts, needs X (3)

| Image | Needs |
|---|---|
| immich-app/immich-server 3.3 | a database (`getaddrinfo ENOTFOUND database`) |
| rommapp/romm 5.4 | a database; also writes `/etc/nginx/conf.d` at start, so that path must be writable |
| koenkk/zigbee2mqtt 2.14 | `/app/data` writable, then a configuration and its radio; until then an onboarding page on `0.0.0.0:8080` only |

### No (2), and not settled (1)

| Image | Why |
|---|---|
| qdm12/gluetun 3.41 | a VPN client: needs `NET_ADMIN`, `/dev/net/tun` and iptables. The capability rule stops it, by design. |
| a camera recorder image (s6-overlay, built for a GPU) | s6-overlay as non-root: with `/run` and `/config` user-owned the init starts, but its `log-prepare` service exits 1 and nothing listens after 60 s. Its real use needs a GPU, not tested here. |
| memgraph/memgraph 3.6 | aborts (exit 134) as its own user 101, with a read-only or a writable root, printing nothing after its banner. The next test (its `/etc/memgraph` volume not covered by a tmpfs) was refused by Docker Hub. |

## By rule, across the 35

- **Read-only root: 16** need a writable path the image does not declare as a `VOLUME`: zwave-js-ui, postgres, seerr, pocket-id, pinchflat, qdrant, rustfs, zot, romm, zigbee2mqtt, home-assistant's `/config`, qbittorrent's `$HOME`, and `/run` for the s6-overlay images (which must also be owned by the user). The build's own class gives the root runsc's overlay, so most of these would start there; a declared volume per path is the clean change.
- **Starting as root: 6** are stopped by it as they are: the s6-overlay images (home-assistant, a camera recorder image (s6-overlay, built for a GPU), four from linuxserver). Their init refuses a `/run` owned by root. With a tmpfs `/run` owned by the user, four of them run; home-assistant runs when started directly; the camera recorder image does not. 27 of the 35 declare root. Apart from those six and gluetun, none failed for the user: each ran as 1000, or failed for something else.
- **IPv4-only listeners: 8** listen on IPv4 only as they are, or after the change that made them start: nginx-unprivileged, jellyfin, qdrant, pinchflat, zigbee2mqtt's onboarding page, the Python standard library server (two images), and mosquitto (loopback only, until configured). Go, Node, Bun, Java, .NET and Rust servers in this set bind `::` by default.
- **Capabilities: 1** (gluetun).

## Other findings

- **Port 80 as a non-root user.** ntfy bound port 80 as uid 1000 with no capability inside runsc. Linux would refuse that bind to a non-root user unless `ip_unprivileged_port_start` allows it; the reason runsc allows it was not looked into (inference: gVisor's netstack does not apply the privileged range).
- **umoci 0.4.7 cannot read zstd layers.** home-assistant's image uses them; unpack fails with `blob is not correct mediatype`. `run.sh` copies such an image again with `--dest-compress --dest-compress-format gzip`, which umoci then reads. The build's agent unpacks with umoci too, so it will meet the same images.
- **nginx-unprivileged's IPv6 script does not run here.** Its entrypoint script that adds `listen [::]:8080` cannot edit a read-only root, and with a writable root it still skips, because the unprivileged image's `default.conf` differs from the packaged one. The listen line belongs in the config.
- **zot rejects `"address": "::"`** (`too many colons in address`); `"[::]"` works.
- **Memory at rest** is small for most services: under 50 MiB for 16 of the images that stayed up, 100 to 230 MiB for the web apps on .NET, Node, Python and Elixir and for jellyfin, 407 MiB for home-assistant, and 0.5 to 1.2 GiB for the two game servers. runsc's own figure differs from the cgroup's in both directions (for ntfy 85 against 25).

## What was not run

- **Docker Hub refused further anonymous pulls** (`toomanyrequests`) late in the sweep. Four retests went unrun: memgraph without the tmpfs over `/etc/memgraph`, qdrant with `QDRANT__SERVICE__HOST=::`, zigbee2mqtt with an IPv6 listen setting, and the Python IPv6 server on the Python image (it was run on another image's Python instead).
- jellyfin's and nginx's IPv6 changes are named from their documentation, not run.
- Nothing was served beyond the listener check: no request was sent past the TCP connect, no data was written to a real volume, and no device (GPU, Zigbee or Z-Wave radio) was attached.
- One run per image, on one VM. Memory after 60 s is a single reading.
- Images the cluster pulls with a credential were not tested, and neither were images built for the cluster itself (three public ones were run; the figures above leave them out).
