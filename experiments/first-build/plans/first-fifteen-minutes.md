# The first fifteen minutes

This plan makes the design's sixth principle, "It works with nothing set", something a script shows. The outcome, in the owner's words:

> On a fresh VM with a stock supported Linux and a prebuilt binary, by a written install path with no source checkout: one command makes a cluster, a short declaration hosts a private service, a request from someone not allowed is refused, and after a reboot the page is back with no help. No outside identity provider, no domain, no DNS credential. Every manual step is counted and the minutes are measured, by an agent that was given only the written path.

It is planned at commit `9be6143`, release 8. No code was written or run for it. Every "exists" below was read from the code at that commit; nothing was started on any machine. Paths are under `experiments/first-build` unless they start with `docs/`.

It answers the first two of the four questions in [intent.md](../../../docs/intent.md): is the first cluster still easy, and is it safe with nothing set. Where the two pull apart, this plan takes the safe side and counts the step it costs.

Sizes are **S** (one build and one check, a few hours of one builder) and **M** (two of those). Every size is a guess.

**Numbers given out after the plan was written.** Release 9 and node protocol version 13 went to a route narrowed to groups ([home-cluster.md](home-cluster.md), slice 1.3), which carries a release 8 store forward. The seed changes of this plan, of [two-tenants.md](two-tenants.md) and of [lose-the-machine.md](lose-the-machine.md) are built together by one builder as **release 10**, and their node protocol changes as **version 14**, in one slice that lands first ("the shapes of release 10"); it allocates every placeholder code of the three plans and writes them here. Where this plan says a release 8 store is refused, read: the store of the release before.

Built as [release-10-shapes.md](release-10-shapes.md): release 10 carries a release 9 store forward in one finalize entry, since the two controller declarations the plans ask for are left to the slices that build their controllers (its section 3). The codes given out:

- `R02XA` is **R0215** (certificate cluster outside the cluster's own domain) and `R02XB` is **R0216** (certificate shared under it), both declared on `route`; `R02XC` is **R0704** (the gateway's address is not on its node), declared on `gateway`. Slice 5 raises all three.
- **P0408**: a `sign_in` is written only by `sign-in admit`. Release 10 refuses every write with it.
- **P0525**: a value declared and not built (shared by the three plans). `certificates: cluster` is refused with the domain's own R0403 until slice 5, and `who: members` with R0205, as before, until slice 7.

## Where the build stands against the outcome

| Part of the outcome | Today |
|---|---|
| A stock Linux, a prebuilt binary, no source checkout | **Not met.** The scripts build from the tree, and a second script prepares the machine |
| One command makes a cluster | **Half met.** `scripts/home-trial/install.sh install --bin PATH` makes the units, a token and a store. It installs none of the programs the agent runs, and declares no gateway |
| A short declaration hosts a private page | **Not met.** A route needs a declared domain with a DNS method and a credential (R0201, R0208) |
| A request from someone not allowed is refused | **Not met.** The default `who: members` is refused at plan (R0205). `signed-in` needs an outside identity provider (R0210) |
| After a reboot the page is back with no help | **Met on the standing install**, with a test certificate authority and a test identity provider beside it. Not shown on a machine that has neither |
| Every step counted, by an agent given only the written path | **Not met.** There is no written path |

## What exists today, checked against the code

| What | Where it is | Shown by |
|---|---|---|
| An install as systemd units: the server, the agent, the gateway as an unprivileged user, a drain at shutdown, an hourly backup timer with no target | `scripts/home-trial/install.sh:456-523`, `scripts/home-trial/nextgen-*.service` | `home-stand.sh`, `drain.sh` |
| The first install makes one owner token, saved root-only in `/etc/nextgen/owner.token`, and the node's token in `/etc/nextgen/agent.env`. The secrets root key is made by the server's first start in `/etc/nextgen/secrets.key` | `install.sh:481-486` | `home-stand.sh` |
| `install.sh remove [--purge]` stops and removes the units and the binary; with `--purge`, the store and the settings. It keeps logical volumes | `install.sh:524-560` | `home-stand.sh down` |
| The machine is prepared by another script: `skopeo`, `umoci`, `nftables`, `iproute2`, `bzip2`, `curl`, `ca-certificates` from apt, and `runsc` at a pinned gVisor release checked against its sha512 | `scripts/stage4-vm.sh:21-22, 66-88` | `stage4.sh` |
| What that script checks: arm64 or amd64, cgroup v2 with the memory controller, IPv6 on, 1 GiB of free memory | `stage4-vm.sh:95-106` | `stage4-vm.sh check` |
| The programs the agent runs. Always: `runsc`, `skopeo`, `umoci`, `nft`, `ip`. Only when the node has a volume group: `vgs`, `lvs`, `lvcreate`, `lvchange`, `lvrename`, `blkid`, `findmnt`, `mkfs.ext4`, `mount`, `umount` | `internal/agent/image/image.go:112, 222, 305`, `internal/agent/netns`, `internal/agent/volume` | `stage4.sh`, `home2-node.sh` |
| The command-line tool takes the server from `--dir` or `--server`, and the token from `--token` or `NEXTGEN_TOKEN`. It reads no file for either, and `--tenant` is required on every write | `internal/cli/cli.go:66-95`, `internal/api/client.go:55-65`, `internal/cli/write.go:247` | every script |
| The server's plain listener is on loopback (7600) and its TLS listener on loopback (7643); the agent dials TLS with the cluster authority's pin | `install.sh:457`, `nextgen-server.service` | `node-link.sh` |
| A route's `who` is `public`, `signed-in` or `members`, default `members`. `members` is refused at plan with R0205: "the tenant's member list" is not built | `internal/kinds/seed.go:159`, `internal/derive/routes.go:97-104`, `internal/admission/routes.go:181-184` | `home1.sh` |
| A route's `certificate` is `shared`, `own`, `supplied` or `cluster`, default `shared`. Only `shared` is built: the other three are refused with R0207 | `seed.go:161`, `derive/routes.go:141-151` | `home1.sh` |
| A route under no declared domain is refused (R0201). A domain whose `certificates` is not `dns-challenge` gives its routes no certificate (R0208) | `admission/routes.go:241-250` | `home1.sh` |
| `signed-in` needs a declared `identity_provider` (R0210) and a `sign_in_host` on the gateway (R0211) | `internal/admission/signin.go:274-305` | `home-sign-in.sh` |
| Sign-in at the gateway: a start cookie on the route's host, a sealed state, a callback on the sign-in host, a one-minute ticket, a sign-in cookie bound to the route. A request that is not a page load gets 401 and is never redirected. A page load is a GET with `Sec-Fetch-Mode: navigate`, or with `text/html` in `Accept` when the browser sent no such header | `internal/agent/gateway/signin.go:8-22, 247-253` | `home-sign-in.sh` |
| A sign-in lasts its declared time and cannot be ended earlier: the cookie is sealed and the gateway keeps no list | `internal/admission/signin.go:173`, `gateway/signin.go:93-98` | `home-sign-in.sh` |
| The sign-in key is a secret the control plane makes when an identity provider is declared; each gateway is sent keys derived from it | `internal/kinds/controllers.go:56`, `seed.go:190` | `sign-in-cp.sh` |
| The cluster authority: a P-384 key derived from the secrets root key. It signs only the control plane's certificate; its own certificate is made again at each start, and clients pin the key | `internal/authority/authority.go:1-17` | `node-link.sh` |
| A gateway is declared by hand, with its node's name and the machine's address. A tenant's default gateway is a field of the tenant; the root tenant's own object can carry it | `examples/home1/edge.json`, `admission/routes.go:477-489` | `home1.sh` (a tenant below the root; the root's own default was read, not run) |
| Grants: two roles, `admin` and `node`, both on the root tenant. A token removed ends its sessions and open requests within a second | `seed.go:80-83`, [design.md](../../../docs/design.md) "Access" | `stage2.sh` |
| The authoring language has one function for each kind: `workload(...)`, `route(...)`, `gateway(...)` | `internal/authoring/prelude.go:203-207`, `examples/stage5/demo.ts` | `stage5.sh` |
| `apply` returns when the changeset commits and prints the count of outcomes. It does not wait for the workload | `internal/cli/write.go:243-363` | every script |
| Diagnoses for a workload that does not start: R0101 (pull), R0102 (exits on start), R0105 (port), R0106 (memory), R0109 (sandbox), R0110 (IPv4 only), R0114 (a declared file) | `internal/kinds` | `stage4.sh`, `files.sh` |
| The node protocol is spoken at versions 10 to 12 | `internal/nodeproto/check.go:206-207` | `typed-refs.sh` |

**What a person does today**, counted from the scripts and not run for this plan: eight steps, three of which need something outside the machine.

1. Check the tree out on a laptop with a Go toolchain and build for Linux.
2. Prepare the machine: `scripts/stage4-vm.sh install`.
3. Copy the binary, `install.sh`, six unit files and the backup script to the machine.
4. `install.sh install --bin PATH` as root.
5. Give every command the token and the server: `NEXTGEN_TOKEN=$(cat /etc/nextgen/owner.token)` and `--server http://127.0.0.1:7600`.
6. Have a DNS server the cluster may write, set its key as a secret, and fill five values into `examples/home1/domain.json`. The scripts run BIND and a test certificate authority for this (`scripts/home-trial/testbed.sh`).
7. Fill the node's name and the machine's address into `examples/home1/edge.json`.
8. Declare the page with `who: public`, or run an identity provider for `signed-in`. The scripts run a test provider.

## Why the default route is refused today

Four refusals stand between a fresh cluster and its first route. Each is correct for what is built.

- **R0201.** No declared domain covers the host. The fixes it names are the ADR's: declare the domain, choose the cluster authority, or supply a certificate. The second and third are not built.
- **R0207.** `certificate: cluster` is in the kind and refused as unbuilt.
- **R0205.** `who: members` is refused because nothing lists a tenant's members and nothing signs a person in without an outside provider.
- **R0210.** `who: signed-in` needs an `identity_provider` object, and the only kind of provider is an outside OIDC one.

The design saw the first one coming: "A private name cannot be both trusted and free of set-up" ([design.md](../../../docs/design.md), Gateway). It also says how the first person signs in, "built-in passkeys", and its own research found that a passkey needs HTTPS with a trusted certificate, or `http://localhost` ([access-and-delegation.md](../../../docs/research/access-and-delegation.md), 5.3). On a fresh machine with no domain there is neither. So the design's two answers for the first day do not meet, and this plan has to pick what the first day is.

## Decisions

Each is recommended and built unless the owner overturns it. Nothing waits for the owner.

### 1. A private page with no domain is at a name under the cluster's own domain, over HTTPS, with a certificate from the cluster authority. **New: for the owner to overturn. Design.**

The options, weighed:

| Option | What the person does first | Cost |
|---|---|---|
| The machine's address and a port, plain HTTP | Nothing. `http://ADDRESS:PORT` opens in any browser on the network | [ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md) rejects it: "a route is never served without TLS". A sign-in cookie would cross the network in clear, so the default `members` would mean nothing against anyone on the same network. Every route on one address shares its cookies, since cookies ignore the port. Nothing of it is kept when a domain comes |
| The address over HTTPS, with a certificate for the address | Nothing to resolve; a warning until the root is trusted | One address, so routes differ only by port, and cookies are shared across them as above. Nothing of it is kept |
| **A name under a domain the cluster makes for itself, with the cluster authority** | Resolve the name (one flag on curl, or one line in a device's hosts file), and trust the root once (one flag on curl, or one step on a device) | Two set-up steps for each device that uses a browser. A browser warns until the root is trusted |
| A name by mDNS | Nothing to resolve, on devices that answer `.local` | A listener on the node for multicast DNS. It does not cross a router or a VPN. Whether a name with more than one label under `.local` resolves on every system was not checked. The domain would have to end in `.local` from the first day |
| TLS with a certificate the browser warns about | Click through | It is the third option without the trust step. It teaches people to click through warnings, which is why the ADR rejects the cluster authority as a default |

**Recommended: the third.** The install makes one domain object, `<name>.internal`, where `<name>` is the cluster's name given at install and `home` when not given. Its certificates come from the cluster authority. A route under it says `certificate: "cluster"`.

- **With curl,** on the machine or anywhere that can reach it: `curl --cacert root.pem --resolve page.home.internal:443:ADDRESS https://page.home.internal/`. The certificate is checked in full. Nothing is skipped and there is no `-k`. The plan of the route prints this line with the address filled in.
- **In a browser on another device:** the name does not resolve until the device has one line in its hosts file, and the browser warns until the root is trusted. The plan of the route prints the hosts line and `nextgen authority root`, which prints the root to install. A person who clicks through the warning reaches the page and can sign in (decision 4 does not use a passkey). This is said in the plan when the route is declared, not found in a browser later (principle 4).
- **The next step up** is declaring a domain the person owns, with its DNS method. The route's `host` changes to a name under it and the `certificate` line is dropped. The workload, the gateway, the sign-in host's pages and the person's grant do not change. The cluster's own domain stays for routes that never need a public name.

**Where it stands against the ADR.** It follows ADR 0025: the cluster authority is one of the route's four certificates, "only when the route chooses it", and the route chooses it in one explicit line. It does not make the cluster authority a default. It adds one thing the ADR does not have: a domain whose certificates come from the cluster authority, made by the install. **Cost:** the first declaration carries a line whose only job is to say "I know browsers will warn". An alternative for the owner: let a route under the cluster's own domain need no line. That is one line shorter and makes the cluster authority a default for those names, which changes the ADR.

`.internal` is the name reserved for private use (from memory; not checked for this plan).

### 2. The root a person trusts can vouch only for the cluster's own domain. **New: for the owner to overturn. Design.**

Routes get their certificates from a second key, derived from the secrets root key under its own label, not from the key that signs the control plane's certificate. Its root certificate carries a name constraint: it is valid only for names under `<name>.internal`. A person who trusts it on a laptop has not given the cluster, or anyone who takes the cluster, the power to pose as their bank. `certificate: "cluster"` on a route outside the cluster's own domain is refused at plan.

- **Cost.** A second derived key and a second thing called an authority; the glossary's "Cluster authority" needs a sentence. A route with a public name cannot use the cluster authority at all, which the ADR allows today. Renaming the cluster's domain means every device trusts a new root.
- **Not verified.** That every current browser and operating system enforces a name constraint on a root a person added. If one does not, the constraint is still worth having and the plan's sentence about it must say which systems honour it.

### 3. Nothing resolves the name on the first day; the plan of a route prints how. **New: for the owner to overturn. Design.**

No DNS record is written and no mDNS is answered. The plan of a route under the cluster's own domain prints three lines: the curl line, the hosts line, and that the name is in no DNS. ADR 0025 leaves "where a private route's record is written" open, and this plan does not close it.

- **Cost.** A hosts line for each name on each device. It is the largest piece of friction left for a person with a browser, and the measurement, which uses curl, does not feel it. That is said in the getting-started page.
- **Next.** An experiment, outside this plan, on whether the node can answer its routes' names by mDNS on the systems a home has. If yes, the cluster's own domain may need to end in `.local`, and that would be decided before anyone has trusted a root.

### 4. The first person is recognised by admitting their browser from the command line. **New: for the owner to overturn. Design.**

The options, weighed:

| Option | Cost |
|---|---|
| A passkey from the first day, as ADR 0025 has it | It cannot work here: a passkey needs a certificate the browser trusts, so it would need the root installed before the first sign-in, on every device. It is also the largest to build |
| A sign-in link the command-line tool prints | The link is a bearer secret. It lands in the terminal's scrollback, in an agent's transcript, and in the browser's history |
| A one-time code the tool prints, typed into the sign-in page | No secret in a URL. The code is still a bearer secret shown to whoever ran the command, an agent included, and principle 3's one exception is that an agent is not shown a secret |
| **The browser shows a short code; a person who holds a token admits it** | The code is not a secret. A person can be talked into admitting someone else's code |
| Reach limited to the local network, with no person | It is `who: public` with `where: private`, which exists. It is not `members`: nobody is recognised, so every device on the network is admitted, and no grant can be removed |

**Recommended: the fourth.** The cluster is its own small provider, served by the gateway at its sign-in host, and its first proof of a person is a token.

1. A page load at a route with no sign-in gets a start cookie and goes to the sign-in host, as today. With no identity provider declared, the sign-in host answers with a page that shows a code of eight characters and the command to run.
2. The person runs `nextgen sign-in admit CODE`. The tool reads their token from its file (decision 10). The control plane writes a sign-in object: the person, the code and when it ends.
3. The gateway's node is sent the sign-in. The page, loaded again, finds it, and the browser is sent back to the route with a ticket, as today.

Security, in the task's terms:

- **No password on a command line.** The only thing typed is the code, which names a waiting browser and opens nothing by itself. It is derived, under the gateway's key, from a random value in a cookie the sign-in host gave that browser. Whoever reads the code off a screen or out of a shell history cannot use it without that cookie.
- **No secret in a URL.** The URL carries the sealed state it carries today. The code is in the page's body.
- **A sign-in ends when its grant is removed** (decision 6).
- **What is left.** Someone on the private network can load the page, read their own code, and ask the owner to run the command. `admit` prints who is being signed in and for how long and asks for a yes; it cannot show which browser asked, because the gateway keeps nothing between requests. A code lives five minutes. This is the known weakness of approving a code from another device, and a passkey removes it.

**What changes later.** With a domain declared and a trusted certificate, the same page registers a passkey after the first admit, and `admit` becomes how a first or a lost passkey is replaced, which is the design's recommended bootstrap with a code in place of a link ([design.md](../../../docs/design.md), "Passkey bootstrap and recovery"). With an identity provider declared, the sign-in host sends people to the provider as it does today. Passkeys are not in this plan.

**Words.** The glossary's "Session" is a node's, and "Approval" is a changeset's. This plan says a **sign-in** for the thing a browser holds, and **admit** for the command, after the glossary's Claim, which admits a machine "by approving a short code it displays". Both words are for the owner to change.

### 5. `members` means people with a grant on the route's tenant or a tenant above it. **New: for the owner to overturn. Design.**

It is the ADR's sentence, read against what the build has. On a one-person cluster the members of every tenant are one person: the owner, whose token carries `admin` on the root.

- `who: members` admits a sign-in whose person holds a grant, of any role but `node`, on the route's tenant or above. The control plane works the list out and sends each route its members; the gateway compares.
- `who: signed-in` with no identity provider admits any person with a sign-in. Today that is the same people, since only a token's holder can be admitted.
- **Limit, stated in the plan of a `members` route:** every person's grant is `admin` on the root, so `members` cannot yet tell two people apart by tenant. A signed-in person who is not a member (403) can be shown only once grants below the root exist. This plan shows the two refusals it can: no sign-in, and a sign-in whose grant was removed.
- **With an identity provider declared later:** `signed-in` admits anyone the provider signs in, as today. `members` admits them only when an actor with a grant stands for them. How a provider's name becomes an actor is not designed ([cluster-needs.md](../../../docs/research/cluster-needs.md), "An identity provider's groups as grants") and is not in this plan; until it is, a `members` route with a provider declared is still reached through `admit`.

### 6. A sign-in is an object, and the gateway serves only the sign-ins it was sent. **New: for the owner to overturn. Design.**

Today a sign-in cannot be ended early. A built-in sign-in can: its cookie names the sign-in object, and the gateway refuses a cookie whose sign-in is not in what the node was last sent.

- `nextgen sign-in list` shows each, with the person, when it was made and when it ends. `nextgen sign-in end ID` deletes one. A person's sign-ins are no longer sent once their grant is gone, so removing a token ends them.
- A sign-in lasts 12 hours, the identity provider's default, and at most 64 are live for one person.
- **Cost.** The gateway's node holds the list of live sign-ins, and each admit and each end is a write to the store and a new assignment for the node. A gateway cut off from the control plane serves the sign-ins it last heard of until each one's end, as it does its routes. A sign-in through an outside provider still cannot be ended early; that stays as it is.

### 7. The one command is `sudo ./install` from an unpacked bundle. **New: for the owner to overturn. Code.**

- **The bundle** is one file, `nextgen-<release>-linux-<arch>.tar.gz`, made from the tree by `scripts/first/bundle.sh` on a build machine. It holds the binary, the unit files, the install script, `runsc` with its sidecars at the pinned gVisor release (fetched and checked against its sha512 when the bundle is made), and a file of SHA-256 sums the install checks before it copies anything.
- **The path** is three commands: copy the bundle to the machine, unpack it, `sudo ./nextgen/install`. Publishing a download is not in this plan, so "copy" is `scp`.
- **What install does,** in order: checks the machine and stops with every unmet need named and its fix (decision 8); installs the distribution's packages that are missing and records which it added; copies `runsc`; calls today's `install.sh install`; waits for the node to enrol; applies the first-run changeset (a gateway on this node at the machine's address with a sign-in host, the cluster's own domain, and the root tenant's default gateway); prints what it made, where the token is, and the next command.
- **The machine's address** is the source address of its default route. `--address` overrides it. Install refuses when something already listens on 443 or 80 of it.
- **The first-run objects are declared objects,** written through the API with the owner's token. They are in history, in a backup, and changed by plan and apply like anything else. Install prints their plan.
- **Cost.** Install needs the network for the packages. A second run is the path for a newer bundle of the same release; a release that refuses the store is still a raise (`install.sh fresh`), and this plan does not shorten that.

### 8. "Supported Linux" is Ubuntu 24.04, amd64 or arm64. **New: for the owner to overturn. Code.**

It is what every test machine of the build runs. Install checks `/etc/os-release` and refuses anything else by name, unless `--unsupported`, which runs the same checks and promises nothing. The checks are `stage4-vm.sh`'s, each with its fix: the architecture, systemd, cgroup v2 with the memory controller, IPv6 on, 1 GiB of free memory, 2 GB of free disk, and 443 and 80 free.

- **Cost.** One distribution. Debian 12 packages the same `umoci` and an older `skopeo`; it was not run.

### 9. Five programs are needed for the first page: install copies one, fetches three and checks for one. **New: for the owner to overturn. Code.**

| Program | For | Install |
|---|---|---|
| `runsc` | the Sandbox class | copies it from the bundle |
| `skopeo` | pulling an image | apt, if missing |
| `umoci` | unpacking an image | apt, if missing |
| `nft` | each instance's network rules | apt (`nftables`), if missing |
| `ip` | each instance's network namespace | checks for it (`iproute2` is on a stock install) |
| `lvm2`'s five programs, `mkfs.ext4`, `blkid`, `findmnt`, `mount`, `umount` | volumes | checked only when `--volume-group` is given; the first page needs none |

**Could be folded in later:** `skopeo` and `umoci`, by pulling and unpacking in the binary, which would take the package step and the network away from install and close the zstd copy ([home-cluster.md](home-cluster.md), 4.2). `runsc` stays a program of its own; the bundle already carries it. Neither is in this plan.

### 10. The token stays in a root-only file, and the tool finds it and the server by itself. **New: for the owner to overturn. Design.**

- The owner's token is where it is today: `/etc/nextgen/owner.token`, mode 600, owned by root.
- With no `--token` and no `NEXTGEN_TOKEN`, the tool reads the file named by `NEXTGEN_TOKEN_FILE`, then `/etc/nextgen/owner.token`. With no `--server` and no `--dir`, it reads the server's address file under `/var/lib/nextgen/server`. So on the machine a command is `sudo nextgen apply -f page.ts`, with no secret on the line or in the environment.
- `--token` stays for the scripts and prints a warning when its value did not come from a file. Removing the flag is for the owner.
- With no `--tenant`, a write goes to the token's tenant: the root for the owner's token.
- **Cost.** Every command on the first day runs as root on the machine. Using the tool from a laptop needs the TLS listener off loopback, the pin and a token copied by hand; that is the next step and not in this plan. Nothing here gives a second person a token of their own with less than `admin`.

### 11. Uninstall is `sudo ./nextgen/install remove`, and `--purge` takes the data. **New: for the owner to overturn. Code.**

It calls today's `install.sh remove`: the units and the binary go, every instance is stopped, and the store, the settings, the secrets root key and the image cache stay. `--purge` removes those too, then `runsc` and the packages install recorded that it added. Logical volumes are never removed. It refuses on a machine marked live, as today.

- **Cost.** After `--purge` the secrets root key is gone, and with it every backup of that store is unreadable. Remove says so and asks for the cluster's name typed back.

### 12. The first declaration is two objects in seven lines, and nothing more is defaulted in this plan. **New: for the owner to overturn. Design.**

```ts
export const page = workload("page", {
  image: "docker.io/library/busybox:1.37",
  command: ["sh", "-c", "echo hello > /tmp/index.html && exec httpd -f -p 8080 -h /tmp"],
  ports: [{ port: 8080 }],
});
export const front = route("page", { host: "page.home.internal", to: page, port: 8080, certificate: "cluster" });
```

Today the same page needs five objects in three files, with eight values filled in by hand and one secret set (`examples/home1/domain.json`, `edge.json`, `page.json`). The gateway, the domain and the tenant's default come from install. `who` and `where` are left out, so the route is `members` and `private`, and the plan prints both.

**What could be defaulted, and why not now:**

- `port` on a route, when its workload declares one port. A default that reads another object is a derivation, not a default "stated in the kind". Later.
- `host`, as the route's name under the cluster's own domain. It would hide the one name the person must type into curl. Later, with decision 3's answer.
- `certificate`, under the cluster's own domain. Decision 1 says why not.

The image is the one `home1.sh` runs. `examples/home4`'s web server is the better page and is 15 KiB of JSON; the getting-started page links to it as the second thing to try.

### 13. The one command that applies it is `sudo nextgen apply -f page.ts`, and it says whether the page came up. **New: for the owner to overturn. Design.**

`apply` prints the plan, commits, and then waits for each workload's outcome, up to the workload's `ready_within` and three minutes for a first pull. It ends with one of two things: the route's address lines (the curl line of decision 1), or the open diagnosis with its code, its facts and its fix, and the `nextgen logs` command that shows the instance's output. `--no-wait` returns at the commit, as today. The exit code is 0 only when every outcome converged, and a failed outcome has a code of its own, apart from a refusal's.

- **Cost.** A changed default for `apply`: scripts that apply and go on now wait. The build's own scripts pass `--no-wait` where they depend on the old behaviour; that is a search and a list in the slice.

### 14. The written path is `docs/getting-started.md`. **New: for the owner to overturn. Design.**

One page, read top to bottom, with nothing to choose. Its outline:

1. **What you need.** One machine with Ubuntu 24.04, a user with sudo, and the bundle. What you do not need: a domain, an account anywhere, a DNS credential.
2. **Make the cluster.** Copy, unpack, `sudo ./nextgen/install`. What it printed, line by line.
3. **Host a page.** The seven lines, saved as `page.ts`, and `sudo nextgen apply -f page.ts`. How to read the plan it prints.
4. **See that a stranger is refused.** The curl line; it answers 401.
5. **Sign in.** The same curl line as a page load with a cookie file; it prints a code. `sudo nextgen sign-in admit CODE`. The curl line again; it prints the page.
6. **Reboot.** `sudo reboot`, wait, the curl line with the same cookie file.
7. **When it did not work.** What `apply` prints, and the five diagnoses a first page meets.
8. **In a browser.** The hosts line, the root, and what the warning means if you skip the root.
9. **Next.** A domain of your own; a better page (`examples/home4`); a second person; taking it all away.

Every command in it is copied from a run of the measurement, not typed from memory. The page says which release it was measured on.

### 15. The measurement gives a fresh agent the page and nothing else, and counts what it types. **New: for the owner to overturn. Code.**

`scripts/first/measure.sh` takes a clean machine reachable by ssh as a user with sudo, in `FIRST_SSH`, and the bundle's path. Making and deleting the machine is the supervisor's.

- It makes a work folder that holds the page, the bundle and one program, `m`. The agent is started by the command in `FIRST_AGENT` (the supervisor's; with none, the script prints the brief to hand over) with one brief: do what the page says, run every command through `./m`, ask nothing, and when the page does not say what to do, write what was missing to `stuck.txt` and stop.
- `m` runs a command on the laptop or the machine and appends one line to `steps.tsv`: when it began, when it ended, where it ran, its exit code and the command.
- The script then checks the outcome from outside, with its own commands: the cluster answers, the route is served, a request with no cookie gets 401, a request with the agent's cookie file gets the page, and the same after a reboot the script times.
- **A manual step** is one command the reader types. Also counted, each in its own column: a file made or edited; a value copied from one command's output into another; a command run again after a failure or a wait; a place the agent guessed or stopped. The last column is the page's defects, and its target is zero.
- **The report** is one row for each run: release, commit, steps, files, copied values, retries, guesses, minutes in all, and of those the minutes inside install, inside the first pull, and inside the reboot. Rows are kept in the plan's build log, so each slice is judged by the row it changes.

### 16. The target is fifteen minutes and twelve steps, from the first command on the machine to the page after the reboot. **New: for the owner to overturn. Code.**

- **Counted:** copying the bundle, install with its packages, the pull, the sign-in, and the reboot itself.
- **Not counted:** making the machine and its first boot; building the bundle; the agent's own thinking between commands, which is reported beside the total. Minutes are the sum of the commands' own time and the waits the page asks for.
- **Honest about it:** the package step and the pull depend on the network of the day. The row gives both, so a slow mirror reads as a slow mirror.

### 17. What a request that is not allowed gets. **New: for the owner to overturn. Design.**

| Request | Answer |
|---|---|
| No sign-in, not a page load (curl, a script, an API call) | 401, with a body of one sentence and the sign-in host's name. Never redirected. As today |
| No sign-in, a page load | To the sign-in host's page with the code. Nothing of the app is shown |
| A sign-in that has ended, or whose grant was removed | The same two answers: the cookie is no longer one the gateway serves |
| A sign-in whose person is not a member of the route's tenant | 403 with a page that names no tenant. Built, and reached only when grants below the root exist |
| A name no route has, on the gateway's address | 404 from the gateway, and no certificate for the name |
| Any request from outside the gateway's private address | Nothing listens there |

The app sees none of these requests. The gateway's log names the route and the reason, and no code or cookie.

### 18. What must be true for the page to come back after a reboot. **New: for the owner to overturn. Code.**

Nothing new is built; the slice shows it on a machine with no test bed beside it.

- The units are enabled, and install syncs before it starts them, as today.
- The store, the secrets root key and the sealed file are on disk. The certificate is a decision and its key a secret, so the control plane issues nothing at boot. The sign-in is an object and the sign-in key a secret, so the cookie from before the reboot still opens.
- The image is in the node's cache, so the instance starts with no network.
- The address must be the same. A machine whose address changed serves nothing until the gateway object is changed; the server says so with a diagnosis on the gateway that names both addresses. The diagnosis is new and small.

### 19. What a person reads when the first page does not start. **New: for the owner to overturn. Design.**

Three places, and each names the next.

- **Install** stops before it changes anything, with every unmet need and its fix in one list.
- **Plan** refuses a route it cannot serve, with the fix. After this plan the four refusals above are gone for the declaration of decision 12, and a route outside the cluster's own domain is still told to declare a domain.
- **Apply** waits and prints the diagnosis (decision 13). The page lists the five a first page meets: the image cannot be pulled (R0101), the process exits on start (R0102), the port does not accept connections (R0105), the port accepts IPv4 only (R0110), the sandbox did not start (R0109).

Not in this plan: a `nextgen doctor`. The three places are where a person already is.

### 20. The shapes of release 10 land in one small slice before the slices that use them. **New: for the owner to overturn. Code.**

The seed changes of the whole plan go into one release, release 10, and one slice (slice 2) carries all of them with the node protocol's new version. It serves nothing by itself: each new value is refused as unbuilt until its slice lands, as `certificate: cluster` is today. That is what lets five builders work side by side without sharing `internal/kinds` or `internal/nodeproto`.

- **Where it departs.** The owner overturned "declare ahead, refuse at plan" on 11 December ([home-cluster.md](home-cluster.md), decision 3), because a shape declared ahead was wrong a day later. Here the shapes are declared hours ahead, inside one release, by the plan that uses them, and any slice may change its shape before the supervisor writes the pin. If the owner overturns this too, slices 5 and 7 each carry their own seed change and run one after the other.
- **Cost.** Release 10 refuses a release 8 store (three controllers' declarations change), so the standing install is raised to it, by the supervisor, under what runs there. This plan never touches the standing install. If another plan has a seed change ready, it shares release 10.

## Slices

One script for the piece, `scripts/first.sh`, has a step for each slice; its PASS lines carry the slice's number. Steps run with fake nodes on the laptop where they can, and on the clean machine in `FIRST_SSH` where they cannot. A step that needs the machine says so and is skipped, by name, when the variable is not set.

| # | Slice | Size | Seed | Release | Node protocol | Packages and files | Runs beside | Needs |
|---|---|---|---|---|---|---|---|---|
| 1 | The rough path, measured | M | no | no | no | `scripts/first/` (new), `docs/getting-started.md` (a documents pass) | 2, 3 | nothing |
| 2 | Release 10's shapes | S | **yes: all of the plan's** | **9** | **13** | `internal/kinds`, `internal/release`, `internal/nodeproto`, `internal/fakenode` | 1, 3 | nothing |
| 3 | The tool finds the cluster | S | no | no | no | `internal/cli/cli.go`, `internal/api/client.go` | 1, 2, 4, 5, 6, 7 | nothing |
| 4 | One command, and its undoing | M | no | no | no | `scripts/first/` | 3, 5, 6, 7, 8 | 1 |
| 5 | A certificate from the cluster authority | M | in 2 | 9 | no | `internal/authority`, `internal/controllers/certificates.go`, `internal/admission/routes.go`, `internal/derive/routes.go`, `cmd/nextgen/authority.go` | 3, 4, 6, 7, 8 | 2 |
| 6 | The gateway admits a browser | M | no | no | in 2 | `internal/agent/gateway`, `internal/agent/agent/gateway.go` | 3, 4, 5, 7, 8 | 2 |
| 7 | `sign-in admit`, and members | M | in 2 | 9 | no | `internal/admission/signin.go`, `internal/derive/signin.go`, `internal/view/signin.go`, `internal/controllers/signin.go`, `internal/api` (a new file), `internal/cli` (a new file), `cmd/nextgen/main.go` | 3, 4, 5, 6, 8 | 2 |
| 8 | Apply says whether it worked | S | no | no | no | `internal/cli/write.go` | 4, 5, 6, 7 | 3 |
| 9 | The whole path, measured by an agent | S | no | no | no | `scripts/first/`, `scripts/first.sh`, `docs/getting-started.md` (a documents pass) | nothing | 4 to 8 |

**Side by side.** Three builders start at once on 1, 2 and 3. When 2 has landed, five work at once on 4, 5, 6, 7 and 8. Then one finishes with 9. Two places are shared, and both are small:

- Slices 5 and 7 each change one function of `internal/derive/routes.go` (`CertificateUnbuilt` and `Unserved`) and different files of `internal/admission`. Slice 2 moves `Unserved` into `internal/derive/signin.go`, so the two slices share no file.
- Slices 3, 7 and 8 are all in `internal/cli`, each in its own file.

Slices 6 and 7 meet only at the node protocol's fields, which slice 2 fixes. Each is shown alone: 6 with the gateway's snapshot test hook, 7 with a fake node.

### 1. The rough path, measured

The thinnest path that works end to end with no change to the product. It exists so the measurement starts on the first day and every later slice is judged by the row it changes.

- **Built.**
  - `scripts/first/bundle.sh`: builds the binary for one architecture and packs it with the unit files, `install.sh` and a wrapper, `install`, that runs `stage4-vm.sh`'s package and `runsc` steps and then `install.sh install`.
  - `scripts/first/measure.sh` and `m`, as decision 15 says.
  - `docs/getting-started.md`, a first draft that tells the truth about release 8: install, declare a workload with no route, read the instance's address with `nextgen view`, fetch the page from the machine itself, reboot, fetch it again. It says in a box at the top what is not yet there: no route, so no name, nobody refused and nobody signed in.
- **Done when:**
  - `PASS 1.1 the bundle unpacks on the clean machine and its sums check`
  - `PASS 1.2 an agent given only the page reaches the page's last step; steps.tsv has a line for each command`
  - `PASS 1.3 the script's own check: the cluster answers, the workload converged, the page is fetched from the node`
  - `PASS 1.4 after a reboot the page is fetched again with no command but the fetch; the seconds from power-on are printed`
  - `PASS 1.5 the row is printed: steps, files, copied values, retries, guesses, minutes, and the minutes inside install, the pull and the reboot`
  - `PASS 1.6 the outcome's parts not shown are printed by name: a route, a refusal, a sign-in`
- **Invariants.** The agent is given nothing but the page, the bundle and `m`. The measurement's check uses none of the agent's commands.
- **Could go wrong.** The agent cannot be started from a script. **Fallback:** the script prints the brief and the folder, the supervisor starts the agent, and the script is run again with `--check` to score what was done.
- **Not in this slice.** Any change to the product.

### 2. Release 10's shapes

- **Built.** Nothing is served. Each new value is refused at plan as unbuilt until its slice lands.
  - `domain.certificates` gains `cluster`.
  - A kind `sign_in`, in the root tenant: `person` (an actor's identity), `code`, `made`, `ends`. Written only by the control plane's admit path, as only enrolment writes actors and grants.
  - The controller declarations that read the sign-in key read it when a gateway has a sign-in host, not only when an identity provider is declared.
  - The node protocol's version 14: the sign-in entry for a gateway gains a mode (`provider` or `built-in`) and the list of live sign-ins (each an identity, a person's identity and name, and its end); a route gains its members, a list of persons' identities, and `who` gains `members`. Versions 10 to 12 are still spoken; a node below 13 is sent no built-in sign-in and no `members` route, and plan says so (R0212's rule).
  - The fake node speaks 13.
  - `Unserved` moves to `internal/derive/signin.go`, unchanged.
- **Files.** `internal/kinds/seed.go`, `internal/kinds/controllers.go`, `internal/kinds/release.go` and `internal/release` (the version and the pin, by the supervisor), `internal/nodeproto/schema.go`, `check.go` and `conn.go`, `internal/fakenode`, `internal/derive`.
- **Done when:**
  - `PASS 2.1 a release 10 server starts on a fresh store and its seed is the pin`
  - `PASS 2.2 a release 8 store is refused by name, and nothing in it changes`
  - `PASS 2.3 a domain with certificates cluster, and a route with who members, are each refused at plan as unbuilt, and the store's index does not move`
  - `PASS 2.4 a fake node at version 12 and one at 13 both hold a session; the first is sent nothing it does not know`
  - `PASS 2.5 scripts/stage1.sh, scripts/sign-in-cp.sh and scripts/home-sign-in.sh in its hook mode pass as before`
- **Seed and release.** All of the plan's, release 10, protocol 14.
- **Could go wrong.** A later slice finds a shape wrong. **Fallback:** it changes the shape and the supervisor rewrites the pin; nothing has been raised yet.

### 3. The tool finds the cluster

- **Built.** Decision 10: the token from `NEXTGEN_TOKEN_FILE` or `/etc/nextgen/owner.token`, the server from the address file under `/var/lib/nextgen/server`, the tenant from the token. One message when none is found: which files were tried and that the command may need `sudo`. A token file that others can read is refused, with the `chmod` that fixes it.
- **Done when:**
  - `PASS 3.1 with a token file and an address file in a test root, list and apply run with no flag and no variable`
  - `PASS 3.2 the token is in no process's arguments and no child's environment during the command`
  - `PASS 3.3 a token file readable by others is refused, and the message names the mode`
  - `PASS 3.4 with no file found, the message names each path tried`
  - `PASS 3.5 --token, NEXTGEN_TOKEN, --dir and --server work as before, and --token with a literal value prints the warning`
  - `PASS 3.6 a write with no --tenant goes to the token's tenant, and the plan's first line names it`
- **Invariants.** A flag or a variable given wins over a file. The tool never writes a token.
- **Not in this slice.** A token for a person who is not root; the tool on another machine.

### 4. One command, and its undoing

- **Built.** Decisions 7, 8, 9 and 11: `install` in full, with `runsc` in the bundle, the checks with their fixes, the packages recorded, the first-run changeset, and `remove` with `--purge`.
  - The first-run changeset is a file in the bundle with the node, the address and the name filled in by install. Until slice 5 lands it holds the gateway and the root tenant's default only; slice 5 adds the domain to the file.
  - Install can be run again: it changes nothing that is as it should be, and the first-run changeset proposes nothing the second time.
- **Done when:**
  - `PASS 4.1 on the clean machine, sudo ./nextgen/install ends with the node enrolled and a gateway declared at the machine's address; the minutes are printed`
  - `PASS 4.2 on a machine made to fail three checks, install lists all three with their fixes and changes nothing: no package, no file, no unit`
  - `PASS 4.3 a bundle with one byte changed is refused before anything is copied`
  - `PASS 4.4 a second install proposes nothing and restarts no instance`
  - `PASS 4.5 remove leaves the store and the key; a second install serves what was declared`
  - `PASS 4.6 remove --purge leaves no file, unit, user, package or program that install added, checked against a list taken before the first install`
  - `PASS 4.7 the measurement's row: steps and minutes before this slice and after`
- **Invariants.** A refused install changes nothing. Remove never deletes a logical volume. Install never prints a token.
- **Could go wrong.** The root tenant's own gateway default does not apply as read. **Fallback:** install makes a tenant named after the cluster with the default, and decision 10's tenant default points the tool there.
- **Not in this slice.** A download; a raise; a second node.

### 5. A certificate from the cluster authority

- **Built.** Decisions 1, 2 and 3.
  - The route authority: a key derived from the secrets root key under its own label, and a root certificate with a fixed start date and a name constraint to the cluster's own domain. `nextgen authority root` prints it.
  - A domain with `certificates: cluster` gets its shared certificate, for the domain and its wildcard, issued by the control plane at once and recorded as the certificate decision the gateway already serves. It is renewed at two thirds of 30 days.
  - A route under such a domain must say `certificate: "cluster"`; with `shared` it is refused, and the refusal names the line to add. `certificate: "cluster"` outside such a domain is refused.
  - The plan of the route prints: the certificate's limits (trusted only where the root is installed; the root vouches only for this domain), the curl line, the hosts line, and that no DNS holds the name.
  - Install's first-run changeset gains the domain.
- **Done when:**
  - `PASS 5.1 the first-run changeset declares the domain, and its certificate decision exists within seconds with no outside call`
  - `PASS 5.2 a public route under it is served: the curl line the plan printed, copied as it is, returns the page with the certificate checked`
  - `PASS 5.3 the same request without --cacert fails on the certificate`
  - `PASS 5.4 a certificate the route authority signs for a name outside the domain is refused by a client that trusts the root` (the script signs one with a test hook)
  - `PASS 5.5 certificate cluster on a route outside the domain, and shared on a route inside it, are each refused at plan with the fix`
  - `PASS 5.6 after a server restart and after a restore with the same root key, authority root prints a root that validates the certificate served before`
  - `PASS 5.7 the domain's plan and the route's plan each state the limits`
  - `PASS 5.8 the measurement's row`
- **Invariants.** No certificate from the route authority names anything outside the cluster's own domain. The route authority's key is never stored and never leaves the control plane. No route gets the cluster authority without saying so.
- **Could go wrong.** A client does not enforce the name constraint. **Fallback:** the control plane's own refusal still holds, and the limit is stated in the plan by system.
- **Codes asked for.** Two refusals on the route: `certificate: cluster` outside the cluster's own domain (`R02XA`), and `shared` under it (`R02XB`). One diagnosis on the gateway: its address is not on its node (`R02XC`, decision 18).
- **Not in this slice.** Any DNS answer for the name; a certificate of the route's own from the cluster authority; installing the root on a device.

### 6. The gateway admits a browser

- **Built.** The gateway's half of decisions 4, 6 and 17, shown with the gateway's snapshot test hook and no control plane.
  - With a sign-in entry in mode `built-in`, the sign-in host serves the code page in place of a redirect to a provider. The sign-in host sets a cookie of its own with a random value when it first shows the page, and the code is eight characters derived under the gateway's key from that value. So the code belongs to one browser: a copy of the page's URL, which carries the sealed state as today, shows another browser a different code. The page says the command and loads itself again every few seconds.
  - When the snapshot holds a live sign-in with that code, the sign-in host answers with the ticket to the route, as the provider's callback does today, and marks its own cookie as admitted, naming the sign-in, so the next route needs no second code. The done path on the route still checks the start cookie the sign-in began with.
  - The sign-in cookie on a route names the sign-in. A cookie whose sign-in is not in the snapshot, or is past its end, is treated as no cookie.
  - A `members` route is served only to a sign-in whose person is in the route's members; otherwise 403.
  - The bounds sign-in has today apply to the code page: by source address and overall.
- **Done when:**
  - `PASS 6.1 a page load with no cookie reaches the code page; a request that is not a page load gets 401 and no redirect`
  - `PASS 6.2 the code is in the page's body and in no URL, header or log line`
  - `PASS 6.3 with the sign-in in the snapshot, the same browser reaches the page; a second browser given the first one's URL is shown another code and does not`
  - `PASS 6.4 the sign-in taken out of the snapshot: the same cookie gets 401 within a second`
  - `PASS 6.5 a members route: a person in the list is served, a signed-in person not in it gets 403, and the app saw no request from the second`
  - `PASS 6.6 a second route asks for no second code`
  - `PASS 6.7 a snapshot from before version 14 is served as it was, and scripts/home-sign-in.sh in its hook mode passes as before`
  - `PASS 6.8 ten thousand page loads from one address: the gateway's memory does not grow by them, and a load from another address is still answered`
- **Break first.** For each sub-step the builder breaks the code it guards once, sees it fail, restores it, and names the break in the build log.
- **Invariants.** Nothing is served on a `members` or `signed-in` route without a sign-in the node was sent. A code opens nothing without the cookie it was derived from. The gateway keeps nothing between requests but what it keeps today.
- **Could go wrong.** A page that loads itself again reads as a page load each time and trips the bound. **Fallback:** the page has a button and no timer.

### 7. `sign-in admit`, and members

- **Built.** The control plane's half of decisions 4, 5 and 6, shown with a fake node.
  - `nextgen sign-in admit CODE`, `sign-in list` and `sign-in end ID`. `admit` prints who is admitted, until when, and on which gateway, and asks for a yes; `--yes` is for scripts. It writes the sign-in object as the token's person. A token that is an agent's, a node's or bound below the root is refused.
  - With no identity provider declared, a gateway that has a sign-in host is sent a `built-in` sign-in entry with its keys and the live sign-ins. R0210 no longer refuses `signed-in`.
  - `who: members` is no longer refused. Each `members` route is sent its members: persons with a grant, of a role other than `node`, on its tenant or above.
  - A sign-in past its end is retired by a controller at its due time. A person's sign-ins stop being sent when their grant is retired.
  - The plan of a `members` route says who its members are today, by name, and decision 5's limit.
- **Done when:**
  - `PASS 7.1 a route with no who is planned as members and private, and the plan names the owner as its one member`
  - `PASS 7.2 admit writes one sign-in; the fake node is sent it within a second; list shows it with its end`
  - `PASS 7.3 end, and separately the sign-in's own end, take it out of what the node is sent`
  - `PASS 7.4 a second person's token is added and they admit a browser; their token is removed; their sign-in is no longer sent, and the owner's is`
  - `PASS 7.5 admit with an agent's token, a node's token and a made-up code of the wrong form are each refused, and nothing is written`
  - `PASS 7.6 the sixty-fifth live sign-in of one person is refused`
  - `PASS 7.7 with an identity provider declared, a signed-in route is sent the provider's entry as before, and scripts/sign-in-cp.sh passes`
  - `PASS 7.8 history shows who admitted each sign-in and when; no code is in any diagnosis or log line`
- **Invariants.** Only a person's own token makes a sign-in for that person. A node is sent only live sign-ins of persons who hold a grant. A refused admit writes nothing.
- **Could go wrong.** Each admit is a new assignment for the gateway's node, and a busy sign-in host makes many. **Fallback:** the cap, and one assignment for a burst.
- **Not in this slice.** A role other than `admin` for a person; a grant below the root; a provider's person as a member; a passkey.

### 8. Apply says whether it worked

- **Built.** Decisions 13 and 19: the wait, the two endings, `--no-wait`, and the exit code. The build's scripts that need the old behaviour gain `--no-wait`; the slice lists them.
- **Done when:**
  - `PASS 8.1 a workload that starts: apply ends with converged and the route's lines, and exits 0`
  - `PASS 8.2 an image that does not exist: apply ends with R0101, its fix and the logs command, and exits with the code the usage names for an outcome that failed`
  - `PASS 8.3 a process that exits on start: apply ends with R0102 and the last lines the instance printed`
  - `PASS 8.4 a server that listens on IPv4 only: apply ends with R0110 and names the port`
  - `PASS 8.5 --no-wait returns at the commit; every script of the build passes as before`
  - `PASS 8.6 apply interrupted during the wait leaves the changeset committed and says so`
- **Invariants.** The wait changes nothing in the store. The exit code is 0 only when every outcome converged.
- **Could go wrong.** A first pull is slower than the wait. **Fallback:** the wait ends by saying the pull is still running and how to watch it, and exits with a code of its own.

### 9. The whole path, measured by an agent

- **Built.** The page in full (decision 14), with every command copied from a run. `scripts/first.sh all` on the clean machine. The table of rows in this plan's build log.
- **Done when:**
  - `PASS 9.1 an agent given only the page makes the cluster with one command`
  - `PASS 9.2 it declares the page of decision 12 with one file and one command, and apply ends with converged`
  - `PASS 9.3 a request with no sign-in gets 401`
  - `PASS 9.4 the agent's cookie file, after admit, gets the page`
  - `PASS 9.5 after a reboot the same cookie file gets the page with no command but the fetch`
  - `PASS 9.6 a second person's token removed: their cookie file gets 401`
  - `PASS 9.7 the machine reached no identity provider and wrote no DNS record: its outbound connections during the run are the package mirror and the image registry, listed`
  - `PASS 9.8 the row: steps at most twelve, guesses zero, minutes at most fifteen, or the row and what would bring it under`
  - `PASS 9.9 remove --purge leaves the machine as the list taken before install`
- **Invariants.** The page holds no command that was not run. A row is never edited after its run.
- **Not in this slice.** A browser. The page's eighth section is written from what the plan of the route prints, and says it was not run in a browser.

## What could go wrong

1. **The measurement flatters the path.** An agent with curl never needs the hosts line or the root, which are the two steps a person with a browser cannot skip. The row would say twelve steps and a person would count fifteen. **Guard:** the page's eighth section counts the browser's steps in words, and "not run in a browser" stays in the row until one is.
2. **Admitting a code from another screen is the wrong first sign-in.** It is safe against a stranger who cannot make the owner run a command, and weak against one who can. If the owner reads decision 4 and wants a passkey first, slices 6 and 7 are still the bootstrap, and the first day gains "install the root".
3. **The cluster authority on the first day becomes the habit.** A person who clicks through the warning once will do it again. The ADR's reason for refusing it as a default is this one. **Guard:** the explicit line, the limit in the plan, and the next step named in the page.
4. **Release 10 is raised under real data for a plan that serves a test page.** The raise is shown to work; it is still a morning on the standing install. **Guard:** release 10 is shared with whatever seed change is next in [home-cluster.md](home-cluster.md).
5. **A registry refuses an anonymous pull** on the day of a run. **Guard:** the row gives the pull's minutes, and apply's diagnosis names the registry's answer.
6. **The first-run objects surprise a later raise.** A fresh store on the same machine must make them again or adopt them. **Guard:** install's second run proposes them, and `install.sh fresh` already runs install.

## What this plan does not cover

- A browser, a passkey, and installing the root on a device.
- A name that resolves by itself: DNS for private names, or mDNS.
- A role below `admin`, a grant below the root, and a second person with a token of their own on another machine.
- The tool on a laptop.
- A download of the bundle, signed releases, and upgrades of the agent.
- A second node, and a volume. The first page needs neither.
- Pulling and unpacking in the binary.

## What would change the ADRs

- **[ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md).** A domain whose certificates come from the cluster authority, made at install (decision 1). The cluster authority for routes is a second derived key whose root is constrained to that domain (decision 2). The first sign-in is an admitted browser, and passkeys come after a trusted certificate (decision 4). `members` on a build with grants on the root only (decision 5). A built-in sign-in can be ended; one through a provider cannot (decision 6).
- **[design.md](../../../docs/design.md), principle 6.** It says "a domain is declared once" and then a route needs nothing set. With this plan the install declares the first domain, and the principle could say what a route gets before the person declares their own.
- **[ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md) and "Access".** Where the owner's token lives and how the tool finds it (decision 10).
- **`CONTEXT.md`.** "Sign-in" and "Admit" as terms; a sentence under "Cluster authority" for the route authority; "Session" keeps its one meaning.

None is changed by this plan. Each changes in the documents pass after its slice is shown.

## Not verified

- Nothing was run. Every line of "What exists today" was read at `9be6143`; the eight steps a person does today were counted from the scripts.
- That the root tenant's own object carries a default gateway for routes in the root. The code reads as if it does (`admission/routes.go:477-489`); every script uses a tenant below the root.
- That `to: page` in the authoring language takes a workload's handle on a route as `calls` does on a workload.
- That browsers and operating systems enforce a name constraint on a root a person added.
- That `.internal` is reserved for private use, and how browsers treat a name under it typed with no scheme.
- That a browser keeps and sends the gateway's cookies on a page whose certificate warning was clicked through. The plan says a person who clicks through can sign in; that rests on this.
- Multicast DNS for names of more than one label, on any system.
- That `skopeo`, `umoci` and `nftables` install from Ubuntu 24.04's own archive on arm64 as on amd64, and how long the package step takes on a clean machine. The fifteen minutes rest on it.
- That gVisor's licence and its release's layout allow the bundle to carry `runsc` with its sidecars as `stage4-vm.sh` installs them.
- Whether a release 10 with these seed changes could bring a release 8 store forward instead of refusing it. The plan assumes a raise because the controller declarations change.
- Debian, and any distribution but Ubuntu 24.04.

## Build log: slice 1

The rough path, measured, with no change to the product. Built at `46bfec0`, release 8. One walk of the page, by the builder, on a freshly made Ubuntu 24.04 amd64 machine (2 CPUs, 2 GiB, 20 GiB), through `m`. Depth was cut on the owner's word ("dont over test, we are going to rewrite this anyways"): one walk, no second architecture on a machine.

**Built.**

- `scripts/first/bundle.sh [--arch amd64|arm64] [--out DIR]`: builds the binary (`-trimpath`, CGO off) and writes `bin/nextgen-8-linux-<arch>.tar.gz`, one folder `nextgen/`: `install`, `bin/nextgen`, `lib/install.sh` with the six unit files and `backup.sh` beside it, `lib/prepare.sh`, `RELEASE` and `SHA256SUMS`. The archive is written in a fixed order, owned by root, with no extended attributes.
- `install`, the wrapper: checks the sums, runs `lib/prepare.sh setup` (packages, `runsc`, the machine's checks), then `lib/install.sh install --bin`, and prints the seconds of each part.
- `scripts/first/m`: `./m COMMAND` runs one shell line on the machine, keeping the folder and the exported variables between calls in `~/.m` (mode 700); `./m --local COMMAND` runs here. Each call appends a line to `steps.tsv` (number, began, ended, where, exit, command) and keeps the output in `out/N.txt`.
- `scripts/first/measure.sh`: prepare (refuses a machine that is not clean, builds the bundle for the machine's architecture, makes the work folder with the page, the bundle, `m`, `agent-brief.txt` and `run.env`, copies the bundle to the machine's home folder, timed, and prints the brief); `--check --work DIR [--by agent|builder]` (scores, checks the machine with its own commands, prints the row and the PASS lines); `--selftest` (the scoring rules on a made-up run, no machine). `FIRST_SSH` is a command prefix (`ssh -F CONFIG HOST`), from the environment or `experiments/local.env`.
- `scripts/first/score.py`: the scoring rules, in its header.
- `docs/getting-started.md`: install, a token, a workload with no route, its address from `nextgen view`, a fetch from the machine, a reboot, the fetch again; a box at the top naming what is not there (a route, a refusal, a sign-in); a table at the foot for the rows.

**Differences from the plan, and why.**

- `install` does not run `stage4-vm.sh` whole: that script fills an image cache of its own with two busybox images the agent never reads. `bundle.sh` cuts its inside part out word for word into `lib/prepare.sh` and runs it with no image list, so the steps are stage4-vm.sh's and the pull stays the agent's. New: for the owner to overturn. Code.
- The bundle is copied by the script before the agent starts, timed, and counted in the minutes but not as a step. The agent is told where it is. A step of `scp` would have put the machine's name on a public page.
- The plan's fallback is the main path: the script prints the brief, the supervisor starts the agent, `--check --by agent` scores it. `FIRST_AGENT` is honoured if set.
- A retry is an identical command run more times than the page gives it: step 6's fetch is step 5's, given twice, and is not a retry. New: for the owner to overturn. Code.
- The pull is read from the agent's journal: the apply step's end to its first `started` line, on the machine's clock (offset measured over one ssh round trip, about 0.3 s of noise).

**Results.**

- `FIRST_SSH=... scripts/first/measure.sh --work DIR`, the page walked through `./m`, then `scripts/first/measure.sh --check --work DIR --by builder`:

  ```text
  PASS 1.1 the bundle unpacks on the clean machine and its sums check (nextgen-8-linux-amd64.tar.gz, the one prepared)
  PASS 1.3 the script's own check: the cluster answers, the workload converged, the page is fetched from the node (it says "hello")
    the pull: 1.2 s from the apply's end to the instance's first start
  PASS 1.4 after a reboot the page is fetched again with no command but the fetch: at 9.08 s from the kernel's start (the instance started at 8.668266 s; firmware time not counted); 13 s from the reboot command, by this computer's clock
  PASS 1.5 the row is printed: steps, files, copied values, retries, guesses, minutes, and the minutes inside install, the pull and the reboot
  PASS 1.6 the outcome's parts not shown are printed by name: a route (the page has no name and is reached from the machine only), a refusal (nothing stands in front of the page to refuse anyone), a sign-in (nobody signs in)
  OPEN 1.2 needs the supervisor's agent: this run was walked by the builder, not a fresh agent (its last step reached: yes)
  ```

- The row (by the builder, not a fresh agent; it does not count for 1.2):

  | Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |
  |---|---|---|---|---|---|---|---|---|---|---|---|---|
  | 8 | 46bfec0cab79 | the builder, not a fresh agent | 12 | 1 | 2 | 1 | 0 | 1:03 | 0:29 | 0:01 | 0:31 | 0:20 |

  Seconds: total 63.0, of it the copy 0.9, install 28.5 (packages and `runsc` 26, units 2), pull 1.2, reboot 30.9 of which 30 are the page's `sleep 30`.
- `scripts/first/measure.sh --selftest`: `PASS selftest: the scoring rules hold on the made-up run`.
- The bundle: amd64 about 25 MB (the binary 49,814,728 bytes); arm64 builds (about 23 MB) and was not run on a machine.
- The packages install added on the clean machine: `skopeo`, `umoci`, `bzip2` and five they pull in (`netavark`, `aardvark-dns`, `containernetworking-plugins`, `golang-github-containers-image`, `golang-github-containers-common`). `nftables`, `iproute2`, `curl` and `ca-certificates` were there already. With `runsc` fetched and checked: 25 to 26 s on the home network.
- The eight steps a person does today, counted from the scripts, hold as listed above.
- The sub-steps were each broken once before the owner's word on depth (a byte added to the bundle on the machine: 1.1 fails; a file of the unpacked bundle changed: install refuses before anything; the server stopped: 1.3 fails; the agent's unit moved aside: 1.4 fails after the reboot; the last step taken away, and a `stuck.txt`: 1.2 fails; the retry rule and the file rule changed: the selftest fails). Each passed again once restored.

**Found by the walk.**

- The first bundle, made with macOS tar, carried the provenance attribute on each file, and GNU tar printed a warning for each of 16 entries. Fixed (`--no-xattrs --no-acls --no-fflags`), and the run made again on a fresh machine; the row above is the second run.
- The page said `ready unknown`; release 8 says `not ready ... pulling`. The prose was corrected after the run; no command changed.

**Limits.**

- One walk, by the builder, who wrote the page. A fresh agent's run is 1.2, and it is open.
- Guesses, copied values and files are heuristics read from the log alone (`score.py`'s header). A copied value is counted again each time it is typed.
- Through `m`, curl prints its progress meter, since its output is a pipe. In a terminal it prints only `hello`.
- Seconds from power-on are from the kernel's start; firmware time is not counted.
- The minutes depend on the network of the day: the package step and the pull are given apart.
- `remove --purge` leaves `runsc`, the packages and an empty `/var/tmp/nextgen-images` (seen on an unmeasured run; the page says so).

**Friction, in order of cost** (the list later slices are judged by):

1. Install's 29 s are almost all packages and `runsc` from the network (26 s). Carrying them in the bundle (slice 4) moves them to the build.
2. Step 6's fixed `sleep 30`: the page was back 9 s after the kernel started. A wait that ends when the page answers would take the reboot from 31 s to about 13.
3. Two values copied by hand: the instance's IPv6 address, 35 characters, into each curl. A route and a name (slices 5 to 7) take it away.
4. One retry: `apply` does not wait, so the view is run twice (slice 8).
5. `--server http://127.0.0.1:7600 --tenant root` on every command, and the token exported from a root-only file into the shell (slice 3).
6. Install's output: `curl: (22) ... 404` from the gVisor fetch, which is expected and reads as a failure, and a screen of apt output.
7. One file made by hand, `page.ts`.

**Sentences for the ADRs and `CONTEXT.md`.** None: nothing in the product changed.

**Invariants the step shows.** The agent's brief gives the page's location, the bundle's location on the machine and `./m`, and nothing else. The check's commands are its own: it reads the token from the file inside a root shell, never from the agent's environment, and fetches at the address read before its own reboot.

**The feature-table sentence.** Release 8 serves a declared page on a fresh Ubuntu 24.04 machine from one bundle and one install command, in about a minute of commands, and serves it again after a reboot with nothing run; the page has no name, refuses nobody and signs nobody in.

## Build log: slice 8

Apply says whether it worked. Built on `964d386`, release 10, with fake nodes on the laptop. No seed, release or node protocol change.

**What apply does now, in five lines.**

1. It waits when its standard output is a terminal, or with `--wait`, or with `NEXTGEN_APPLY_WAIT=1`. `--no-wait`, `NEXTGEN_APPLY_WAIT=0` or no terminal returns at the commit, as before. A flag wins over the variable, the variable over the terminal.
2. Waiting, it prints the plan (when the plan has no rejection), commits, then reads each workload it wrote until that revision's outcome is converged, failed or superseded, or a diagnosis is open about it. It also waits for an object a delete left retiring. Every other kind converges at the commit, so an apply of a tenant, a secret reference or a route alone prints "converged: N outcomes at the commit; nothing runs, so there is nothing to wait for", then the route's lines, and exits 0 at once.
3. Its bounds are three minutes from the commit to the process's start (the first pull), then the workload's `ready_within`, the settle time and 10 s more.
4. While it waits it prints one line each time where a workload stands changes: no instance yet; the instance, its node, generation and state; pulling, running, ready or not. The line holds no times, so it is printed again only on a change.
5. It ends with one of: converged, the evidence and the route's lines (exit 0); the open diagnosis, its facts, its fix, the last lines the instance printed and the `logs` and `view` commands (exit 5); the pull still running, not started, or not decided, with how to watch it (exit 6); or, on Ctrl-C, that the changeset stays committed and what is still progressing (exit 130, 143 for SIGTERM).

**Built.**

- `internal/cli/applywait.go` (new): the choice of the wait, the plan before the commit, the wait, its endings, and `applySourceAndWait` for a `.ts` file. Exit codes `ExitNotConverged = 5` and `ExitStillProgressing = 6`, and `ApplyExits`, the usage's sentence naming them.
- `internal/cli/write.go`: `apply` takes `--wait` and `--no-wait` and names its exit codes in its usage; `send` is split so that the wait gets the result; `PrintResult` prints "1 outcome", not "1 outcomes".
- `scripts/stage3.sh` line 1193: `need ", 1 outcome"`, for the word. The only line changed outside the slice's files, on the supervisor's word.
- `scripts/first-apply.sh` (new): 8.1 to 8.6, with one server and one fake node at time scale 10.

**Differences from the plan, and why.**

- **The wait is the default only at a terminal.** New: for the owner to overturn (supervisor's choice: 600 call sites in 70 scripts, 30 of them not editable, and fourteen builders mid-flight). Design. Decision 13 has every apply wait and the build's scripts gain `--no-wait`. Here no script changes behaviour, and none was edited for it. The measurement's `./m` runs commands over ssh with no terminal, so the measured agent gets no wait unless `m` gives it one; see "Assumptions for the owner".
- **The wait ends at the first diagnosis open about the revision it wrote,** not when the outcome fails at the progress deadline (10 minutes). New: for the owner to overturn. Design. The diagnosis is what a person needs to read, and it comes within seconds. **Cost:** a diagnosis that a retry would end (a registry that refused one pull) ends the wait as a failure while the cluster goes on retrying. The wait says so: the outcome is still progressing and fails at the deadline unless the cause ends.
- **Exit codes 5 (an outcome failed or was superseded, or a diagnosis is open) and 6 (the wait ended first: the pull still running, not started, or not decided).** New: for the owner to overturn. Code. 2 stays a refusal, 4 a lost connection, and 130 and 143 a signal, as for the evaluation of a source file.
- **The plan is printed before the commit only when it has no rejection.** A refused changeset prints apply's own refusal, as without the wait. The plan is a read of its own, so a write that lands between it and the commit can make it differ; the commit's lines are what was written. New: for the owner to overturn. Code.
- **What is waited for:** workloads written (insert or update) and objects a delete left retiring. A superseded outcome, or a workload at a later revision than the one written, ends as not converged (5). An unchanged apply prints that there is nothing to wait for and exits 0. `--approval` waits, with no route lines, since there is no changeset to plan. New: for the owner to overturn. Design.
- **The bounds:** three minutes for a first pull, counted from the commit to the first report of a running process; then `ready_within`, the settle time read from `status` (10 s when it cannot be read) and 10 s. New: for the owner to overturn. Code.
- Ctrl-C while the plan is read sends nothing and exits 130. Code.

**Shortcuts.** It polls the view every 250 ms, one request per workload, rather than subscribing. A changeset of hundreds of workloads makes hundreds of reads a second while it waits; not measured.

**Results.**

- `scripts/first-apply.sh`:

  ```text
  PASS 8.1 a workload that starts: apply ends with converged and the route's lines, and exits 0
  PASS 8.2 an image that does not exist: apply ends with R0101, its fix and the logs command, and exits with the code the usage names for an outcome that failed
  PASS 8.3 a process that exits on start: apply ends with R0102 and the last lines the instance printed
  PASS 8.4 a server that listens on IPv4 only: apply ends with R0110 and names the port
  PASS 8.5 --no-wait returns at the commit; every script of the build passes as before
  PASS 8.6 apply interrupted during the wait leaves the changeset committed and says so
  ```

  8.5 shows `--no-wait`, no terminal and `NEXTGEN_APPLY_WAIT=0` each returning with the outcome still progressing; the same command under a pseudo-terminal (python's `pty`) with no flag waits and converges; and no script but this one passes `--wait` to apply or sets the variable. "Every script passes as before" rests on that and on `stage1.sh` under the pre-check, not on running every script.
- `scripts/precheck.sh scripts/first-apply.sh`, with `NEXTGEN` unset: `PRECHECK PASS` (stage1 61 s and 65 s, first-apply 19 s).
- `scripts/stage3.sh`, run for the word: it fails earlier, in step 1, because it counts 23 kinds and release 10 has 26 ("b: list kind shows"). That line is older than this slice and is not touched; the word's line was not reached.
- **The one break.** The wait made to skip workloads, each treated as converged at the commit: apply returned 0 at once with the route's lines, and 8.1 failed with "apply returned 0, and the view says the outcome is progressing". Restored; it passes.

**Limits, and what was not verified.**

- No real node. A first pull longer than three minutes, with its "still pulling" ending and exit 6, was not run; nor R0105 and R0109, a delete's wait, `--approval` with the wait, Ctrl-C during the plan, or a token that cannot read `status`.
- That `sudo` drops `NEXTGEN_APPLY_WAIT`: Ubuntu's default `env_reset` is expected to (not checked on a machine). `sudo nextgen apply` at a terminal waits by the terminal test alone.
- That the wait changes nothing in the store: by reading the code (it calls only the view, an object, an object by identity and `status`), not by a measure.
- The pseudo-terminal check is one run on macOS.

**Assumptions for the owner.**

- The measurement (`scripts/first/m`, another builder's file) must give the agent what a person gets. Its machine side runs `eval "$c"` with no terminal, so apply returns at the commit there. Either `FIRST_SSH` carries `-tt`, so that the command has a terminal and `sudo` keeps the test, or `m`'s remote script exports `NEXTGEN_APPLY_WAIT=1` before `eval "$c"` and the page's `sudo` keeps it (`sudo --preserve-env=NEXTGEN_APPLY_WAIT`), a step a person would not take. The first is recommended.
- `cmd/nextgen/main.go` line 26, the mode table's usage for apply, does not yet name `--wait`, `--no-wait` or the exit codes; `cmd/nextgen/main.go` line 57 and `internal/cli/cli.go` lines 1 and 2 list the exit codes 0 to 4. Each needs 5 and 6. They are not this slice's files.

**Sentences for the ADRs and `CONTEXT.md`.** For `design.md` (principle 4, or the build path): "Run by a person, `apply` waits for each workload's outcome and ends with how to reach it, or with the open diagnosis and its fix; run by a script, it returns at the commit unless told to wait." For `CONTEXT.md`, under Outcome: "`apply` exits 0 only when every outcome of its changeset converged."

**Invariants the step shows.** The exit code is 0 only when every outcome converged: 8.1 reads the view after apply returns, and the break shows that check catching an apply that returned early. An interrupted wait leaves the changeset committed: 8.6 reads the workload's changeset after the interrupt.

**The feature-table sentence.** Release 10's `apply`, run at a terminal, waits for the page and says whether it came up: converged with the route's lines, or the diagnosis with its fix, the instance's last lines and the logs command, each with an exit code of its own.
## Build log: slice 6

The gateway admits a browser, shown with the gateway's snapshot test hook and no control plane, on release 10 (node protocol 14). Depth was cut on the owner's word ("dont over test, we are going to rewrite this anyways"): the plan's PASS lines and one break of the main claim, not one break for each sub-step.

**Built.**

- **The code page** (`internal/agent/gateway/builtin.go`, new). A sign-in entry with `built_in` makes the sign-in host serve one path, `/.nextgen/sign-in/code`. Everything else there answers 404, the provider's callback included.
  - A page load at a signed-in or members route with no cookie the gateway serves gets the start cookie on the route, as with a provider, and a 302 to the code page. The URL carries a sealed state that holds no provider parameters.
  - The first load of the code page sets the sign-in host's own cookie, `__Host-nextgen-browser`. It is sealed and holds 16 random bytes. The page shows the browser's code and `nextgen sign-in admit CODE`, and reloads itself every 5 seconds with a meta refresh. It runs no script, under `Content-Security-Policy: default-src 'none'; frame-ancestors 'none'`.
  - When the entry's live sign-ins hold one with that code, the page answers 303 to the route's done path with a ticket. It reseals its own cookie to name the sign-in until the sign-in's end, so a second route goes straight through.
- **How the code is made.**
  - **Derived:** HMAC-SHA256 under a code key over a counter byte and the browser's random value. Each character is one output byte taken modulo 31, and only bytes below 248 count, so no character is favoured. The alphabet is `ABCDEFGHJKMNPQRSTUVWXYZ23456789`, 8 characters, about 39.6 bits. It is slice 7's form, agreed through the supervisor.
  - **Keyed to:** this gateway and its sign-in host. The code key is HKDF-SHA-384 of the gateway key with the info `nextgen sign-in v1 code <sign-in host>`. A code made at one gateway matches nowhere else.
  - **Shown:** under the newest gateway key. **Matched:** under every key held, so a key rotation during a sign-in loses nothing.
  - **Lives:** as long as the browser's cookie before admission, five minutes. After that the page shows a new code from a new value.
  - **Wrong tries:** the gateway takes no typed code, so there is nothing to lock. A try is a fresh browser value: a code page load with no cookie, which costs one token of the bounds. The bounds are 30 at once and then 1 a second per source (an IPv4 address or an IPv6 /64), and 60 at once and then 20 a second over all sources. At the overall bound an attacker makes 864,000 values in 12 hours, each matching a live code with chance 1 in 31^8 (852,891,037,441). With 64 live codes sent, that is about 6.5 × 10^-5 per 12 hours. That is not nothing, so the recommendation to slice 7 below cuts it.
- **The sign-in cookie names the sign-in.** The ticket and the route's sign-in cookie carry the sign-in's identity. Under a built-in entry, a cookie opens only while the snapshot holds that sign-in, for the same person, before its end. Otherwise it is no cookie: 401 for a request that is not a page load, and the code page for a page load. The done path also refuses a ticket whose sign-in left the snapshot after it was issued. The cookie lasts until the sign-in's end.
- **Members.** `member_routes` is a new list in the gateway's snapshot, with `members` on each route. A gateway process from before it serves 404 there. A members route is served only to a built-in sign-in whose person is listed. Any other signed-in person gets 403, at the done path and on every later request, on a page that names no tenant and no member. A members route under a provider's entry answers 503.
- **The bound.** The code page takes a token from today's bound on code exchanges (`limit.go`), the same table, before it opens the state. It keeps nothing new between requests.
- **The agent** (`internal/agent/agent/gateway.go`). A protocol 14 `built_in` entry is passed to the gateway with its keys and live sign-ins and no token endpoint. A route with `who: members` goes among the members routes with its identity and members.
- **Smaller changes.**
  - The 401 under a built-in entry names the sign-in host.
  - Sign-out under a built-in entry says that the sign-in still opens other hosts and how to end it.
  - The `loaded:` line counts members routes and names a built-in entry with its count of live sign-ins.
  - Key parsing moved into `parseKeys` in `oidc.go`, unchanged.
- **`scripts/first-gateway.sh`** (new). It runs on macOS or Linux, on loopback, with a gateway on 127.0.0.1 and ::1 in one process and three `oidc-echo` apps. The script writes the snapshot, and admits a code by adding a live sign-in with it, as slice 7's control plane will send.

**Files.** `internal/agent/gateway/builtin.go` (new), `signin.go`, `proxy.go`, `oidc.go`, `snapshot.go`; `internal/agent/agent/gateway.go`; `scripts/first-gateway.sh` (new).

**Differences from the plan, and why.**

- **`nodeproto.LiveSignIn` has no code** in release 10's shapes. Without it the gateway cannot tell which sign-in belongs to a waiting browser's code. The gateway's own snapshot type carries `code`. The agent's translation has the line that copies it, commented out, under `TODO(first7): when LiveSignIn.Code is on main`. Slice 7 adds `Code string json:"code"` to `nodeproto.LiveSignIn` and moves protocol 14's pin, as agreed with the supervisor. Until both land, a real node never admits a code; the test hook does.
- **One break, not one for each sub-step** (the owner's word on depth).
- **6.7 runs `home-sign-in.sh` on the spike VM** when the laptop is not Linux, since its hook mode needs Linux (`FIRST_GATEWAY_SSH`). With no machine it prints NOT SHOWN.
- **6.8's "another address"** is ::1, sent to the same gateway process's listener there. On macOS only 127.0.0.1 is on the loopback, so a second IPv4 source is not at hand. The bound and its table are the process's, shared by both addresses.

**Shortcuts.**

- The code page's HTML is a format string in Go, with the host escaped. No template.
- No log line is written for a cookie that is no cookie: the request gets 401 or the code page. Today's provider path logs none for a 401 either.

**Pins.** None moved: no seed change, no protocol change in this slice.

**Results.**

- `. experiments/local.env; FIRST_GATEWAY_SSH=$MICROVM_SSH scripts/first-gateway.sh` from the laptop, under the spike VM's lock (`lock.sh take spikevm first6`, freed after):

  ```text
  PASS 6.1 a page load with no cookie reaches the code page; a request that is not a page load gets 401 and no redirect (page load: 302 to the sign-in host's code page, which answers 200 with a code of 8 characters; curl with no Accept: 401, no Location: "sign-in required: open https://web.first.test/ in a browser, and admit the code that sign-in.first.test shows"; the app saw nothing)
  PASS 6.3 with the sign-in in the snapshot, the same browser reaches the page; a second browser given the first one's URL is shown another code and does not (first browser: 303:sign-in.first.test 303:web.first.test 200:web.first.test, the app told the person's identity; second browser: a code of its own, still shown after the first one's code was admitted, and 401 at the route)
  PASS 6.6 a second route asks for no second code (hops: 302:two.first.test 303:sign-in.first.test 303:two.first.test 200:two.first.test: the sign-in host answered with the ticket at once, and showed no code page)
  PASS 6.5 a members route: a person in the list is served, a signed-in person not in it gets 403, and the app saw no request from the second (member: 302:mem.first.test 303:sign-in.first.test 303:mem.first.test 200:mem.first.test; the other person, signed in and served on a signed-in route: 302:mem.first.test 303:sign-in.first.test 403:mem.first.test, twice; the members app's count stayed at 1; the 403 page names no tenant: "forbidden: you are signed in, but mem.first.test admits only its members, and you are not one of them")
  PASS 6.4 the sign-in taken out of the snapshot: the same cookie gets 401 within a second (0.19 s from the snapshot's write; a page load with it goes to the code page again)
  PASS 6.8 ten thousand page loads from one address: the gateway's memory does not grow by them, and a load from another address is still answered (after 2000 loads to warm up, its resident size was 30464 KiB and 31296 KiB after 10,000 more, 832 KiB apart; of the 10,000, 3 were answered with the code page and 9997 with 429 by the bound per source; a load from ::1 then got the code page)
  PASS 6.2 the code is in the page's body and in no URL, header or log line (codes 386UDU4M 4MPF9ZTF CHWGJ9B4: each in a code page's body; none in the 36 responses' headers, Location URLs among them, in the gateway's log or in the apps' logs, which hold every URL the apps were asked for)
  PASS 6.7 a snapshot from before version 14 is served as it was, and scripts/home-sign-in.sh in its hook mode passes as before (on the machine in FIRST_GATEWAY_SSH (/var/tmp/nextgen-first-gateway, removed): "163 passed, 0 failed, 1 not shown, in 37 s"; a public route beside the built-in entry here: 200)
  8 passed, 0 failed
  ```

- `scripts/precheck.sh scripts/first-gateway.sh`, with `NEXTGEN` unset, on the laptop (6.7 NOT SHOWN there): `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` prints nothing. `GOOS=linux go vet ./internal/agent/... ./cmd/...` passes.
- **The break.** The code was derived without the browser's value (`m.Write([]byte(value[:0]))` in `code`). The script then failed at 6.3: `codes differ: no`. The second browser, given the first one's URL, was shown the first one's code and admitted at the sign-in host. Only the start cookie's check on the route stopped it (400). Restored, the script passed.

**Limits.**

- A WebSocket opened under a built-in sign-in lives until the sign-in's end, even after the sign-in leaves the snapshot. New requests are refused at once. A change to a members route's list does end its open connections.
- In 6.8, 9,997 of the 10,000 loads were refused by the bound, so it shows that refused loads keep nothing. A page load at a route, which is not bounded and answers with a redirect, was not measured.
- Nothing was run in a browser. The meta refresh, the `__Host-` cookies across the sign-in host and the route, and a page whose certificate warning was clicked through were not tried.
- The agent's translation was compiled and vetted for Linux and not run: no Linux agent, no control plane.
- The bound is shared by the code pages and the provider exchanges of every gateway in one process.
- A built-in entry with one bad live sign-in is refused whole, so its routes answer 503 until the next snapshot.

**Assumptions, each new: for the owner to overturn.**

1. The code's form is slice 7's: 8 characters of `ABCDEFGHJKMNPQRSTUVWXYZ23456789`, upper case, no hyphen shown (code).
2. A code lives five minutes, as the browser's cookie does before admission; the admitted cookie lives until the sign-in's end (design).
3. The code page reloads every 5 seconds with a meta refresh and no script (code).
4. Under a built-in entry the sign-in host serves only `/.nextgen/sign-in/code` (code).
5. The code page shares today's bound and its table, so the gateway keeps nothing new (code).
6. A members route is served only under a built-in entry; under a provider's it answers 503, since a provider's subject is never one of the cluster's persons (design).
7. The app is told `X-Nextgen-User` as the person's name, `X-Nextgen-Subject` as the person's identity, and `X-Nextgen-Issuer` as `https://<sign-in host>` (design).
8. The built-in 401 names the sign-in host (code).
9. Of two live sign-ins with one code, the one that ends later is taken (code).
10. Sign-out on a route clears that route's cookie only; the sign-in host's cookie still opens other routes until `sign-in end` (design).
11. **For slice 7:** send a live sign-in's code only for its first five minutes after it is made, then the entry without it. An admitted browser no longer needs the code, and a guess's window shrinks from 12 hours to 5 minutes, about 144 times (design).

**For other files (not held by this slice).**

- `cmd/nextgen/gateway.go`, beside the other mirrored names, once slice 7's constants are on main:
  `_ = map[bool]int{false: 0, gateway.CodeAlphabet == derive.SignInCodeAlphabet: 1}` and `_ = map[bool]int{false: 0, gateway.CodeLength == derive.SignInCodeLen: 1}`.
- `internal/agent/agent/gateway.go`, in `gatewaySignIns`: uncomment `// Code: l.Code,` when `LiveSignIn.Code` is on main.

**Sentences for the ADRs and `CONTEXT.md`.**

- ADR 0025: "With no identity provider, the gateway's sign-in host shows a browser a code derived under the gateway's key from a random value in a cookie it set. A token holder admits the code, and the gateway lets in only the browser that holds that cookie. A built-in sign-in's cookie names the sign-in, and the gateway refuses it once the sign-in is no longer sent."
- ADR 0028: "Under a built-in sign-in, the gateway serves a members route only to a sign-in whose person the route lists."
- `CONTEXT.md`, **Sign-in**: "... A built-in sign-in's browser is admitted by a code it shows; the code opens nothing in another browser."

**Invariants the step shows.** Nothing is served on a signed-in or members route under a built-in entry without a live sign-in in the snapshot (6.3, 6.4). A code opens nothing without the cookie it was derived from (6.3, and the break). A members route's app sees no request from a non-member (6.5). The gateway keeps nothing between requests but today's bound (6.8).

**The feature-table sentence.** With no identity provider, the gateway shows a browser a code at its sign-in host and lets it in once a sign-in with that code is sent. The code opens nothing in another browser, a sign-in that is no longer sent is refused within a second, and a members route serves only its members. Shown through the gateway's test hook; a real node waits for the protocol's code field (slice 7).
## Build log: slice 5

A certificate from the cluster authority: decisions 1, 2 and 3, and the diagnosis decision 18 asks for (R0704). Built at `964d386`, release 10, on one laptop with a fake node. No machine was used. No seed, kind, release or protocol change was made, and no controller declaration changed.

**Built.**

- **The route authority** (`internal/authority/route.go`).
  - Its key is ECDSA P-384, from a seed derived by HKDF-SHA-384 from the cluster authority's seed under the label `nextgen route authority, ECDSA P-384, 1`. So it comes from the secrets root key and is never stored. It is a different key from the one that signs the control plane's certificate, and neither gives the other.
  - Its root depends on the key and the domain alone:
    - subject `nextgen route authority <domain>`;
    - valid from 2026-12-01 to 2046-12-01 UTC;
    - a serial taken from a hash of the public key and the domain;
    - a deterministic signature (RFC 6979: Go's `crypto/ecdsa` with no random source);
    - a CA with path length zero;
    - a critical name constraint that permits the domain and the names under it, and excludes every IPv4 and IPv6 address.
  - `Issue` refuses a name outside the domain before any client sees it.
- **controller:certificates issues the certificate of a domain whose `certificates` is `cluster`.** It does so at its next pass (every 2 s), with no self-check, no order and no outside call.
  - The certificate:
    - a P-256 key, new at each issue, kept as the secret `tls-<domain object>` as an ordered certificate's key is;
    - the names `*.D` and `D`;
    - valid from an hour before the issue, for 30 days;
    - renewed at two thirds of that life;
    - a chain of the leaf, then the root.
  - It is recorded as the certificate decision the gateway already serves, with directory `cluster` and no account.
  - It is issued again at once when the recorded leaf is not signed by the root made now: another root key, or another domain name.
  - At each start, the domain's first pass logs the root's fingerprint: `controller:certificates: domain NAME: the route authority's root for D is sha256:..., derived from the secrets root key`.
  - A failure opens R0402 on the domain, with directory "the cluster's route authority".
- **`nextgen authority root`** (`internal/cli/authority.go`).
  - It goes through the API with slice 3's credential lookup.
  - It finds the domain whose certificates are `cluster` and reads that domain's certificate decision.
  - It checks the chain: the root is a self-signed CA, it carries the critical constraint to that domain alone, and it signed the leaf.
  - It prints the root as PEM. On standard error it prints the root's fingerprint, the domain it vouches for and its end date.
  - It never holds the route authority's key.
- **Plan.**
  - A route under the cluster's own domain must say `certificate: "cluster"`. With `shared`, or with no certificate line, it is refused with R0216, which names the line to add.
  - `certificate: "cluster"` anywhere else is refused with R0215.
  - The route's plan prints, in order:
    - the certificate and its limits;
    - that no DNS holds the name;
    - the line that saves the root;
    - the curl line, `--cacert root.pem --resolve HOST:443:ADDRESS`, with brackets round an IPv6 address;
    - the hosts line.
  - The domain's plan prints:
    - what controller:certificates does;
    - the limits;
    - that no DNS holds a name under the domain;
    - that the key is derived and never stored, so the same root key gives the same root after a restart or a restore, and another root key or another domain name gives a new one.
  - A renamed cluster domain's plan says that every device must trust a new root. A domain switched to `cluster` says that routes under it must say so.
  - Three refusals on a domain with `certificates: cluster`, each with P0104 as a placeholder (codes asked for below):
    - its name does not end in `.internal`;
    - another domain already has `certificates: cluster`;
    - it is made the cluster's own (inserted, renamed or switched) while a stored route that its certificate would name does not say `certificate: cluster`.
- **R0704** (decision 18).
  - The timed pass of controller:certificates opens R0704 on a gateway whose node reports `refused: address A is not held by this node`. Its facts name the node, the declared address, and the address the node named in its Hello.
  - It ends, with reason `ready`, when the node reports the gateway served.
  - Only a node whose session opened since the control plane started is judged.
- **Release 10's refusal of `certificates: cluster` is removed** (the R0403 case in `checkShapes10`).
- **Two test hooks**, each refused without `NEXTGEN_TEST_HOOKS=1`:
  - **`nextgen fake run --test-gateways-out FILE`** writes the gateways and certificates the fake node is sent, mode 600, each certificate's private key included. It is in the fake node only, never in the real agent. **It writes a certificate's private key to disk. The rewrite keeps such a hook out of anything that ships.**
  - **`nextgen authority test-sign --dir D --secret-key K --domain D --name N --out DIR`** signs a certificate for any name with the route authority, with no check of the name, for 5.4. **It derives the route authority's key outside the server, in its own process from the secrets root key file. It does so under the test hook only.**
- **`scripts/first-cert.sh`** runs these on this machine:
  - a server and a fake node;
  - the built-in gateway in its snapshot test mode, fed from what the fake node is sent;
  - Python's `http.server` on loopback, standing in for the page's instance.

  It takes steps 5.1 to 5.8 in order, and the R0704 step after 5.5. 5.8 prints GAP.

**Files.**

- New: `internal/authority/route.go`, `internal/cli/authority.go`, `scripts/first-cert.sh`.
- Changed: `internal/controllers/certificates.go`, `internal/admission/routes.go`, `internal/derive/routes.go`, `cmd/nextgen/authority.go`.
- Changed with the coordinator's approval, though not this slice's files:
  - `internal/admission/shapes10.go`: the `domain` case of `checkShapes10`, five lines removed.
  - `cmd/nextgen/fake_run.go`: the `--test-gateways-out` hook.
- Not changed: `internal/kinds`, `internal/release`, `internal/nodeproto`, any pin, `docs/`.

**Differences from the plan, and why.**

- **Install's first-run changeset does not gain the domain here.** At this commit install writes no first-run objects: they are slice 4's, as `scripts/first/bundle.sh` says. `first-cert.sh` applies the three objects as slice 4's changeset will hold them: a gateway, a tenant's default, and `domain home {domain: "home.internal", certificates: "cluster"}`. Slice 4 adds the domain to its changeset, named `home` unless the cluster is named at install.
- **R0704 is judged in controller:certificates' timed pass, not in a controller of its own.** A new seeded controller, or a changed declaration, would make the release refuse older stores (P0522). New: for the owner to overturn. Code.
- **The route authority's seed is derived from the cluster authority's seed**, inside `internal/authority`. The plan's other option was a fourth key derived from the root key in `internal/secrets/file.go`, which is not this slice's file. Both come from the secrets root key. New: for the owner to overturn. Code.
- **`authority root` reads the root from the certificate decision through the API.** It does not derive the root offline from the root key. So it works with no flags under `sudo` on the machine and from a laptop with a credential, and the route authority's key stays in the server. Its cost: it prints nothing until the first certificate is issued. New: for the owner to overturn. Design.
- **A gateway's sign-in host under `home.internal` is refused today.** `internal/admission/signin.go` (lines 231 and 236 at this commit) accepts a sign-in host only under a `dns-challenge` domain, and needs `cluster` accepted too. It is slice 7's file, and the point was passed to its builder.
- **5.2 appends one option to the plan's curl line on the laptop.** The gateway cannot listen at 127.0.0.1:443 as a user who is not root, so 5.2 runs the line as printed with `--connect-to HOST:443:127.0.0.1:PORT` appended. The line run alone is 5.8's, on the clean machine. New: for the owner to overturn. Code.

**Decisions the plan did not take.** Each is new: for the owner to overturn.

1. **The root is deterministic**: fixed dates, a serial from the key and the domain, and an RFC 6979 signature. A restart, or a restore with the same root key, gives the same root byte for byte. Another domain name gives another root. Design.
2. **The cluster's own domain must end in `.internal`, and a cluster has at most one.** Each is refused with P0104 for now. Design.
3. **A stored route that did not say `certificate: cluster` stops a domain becoming the cluster's own.** The person deletes those routes, makes the change, and declares them again with the line. Design.
4. **The route authority's certificate is issued while a restored control plane is held**, since it makes no outside call. Design.
5. **The leaf's key is P-256, new at each issue, and the chain holds the leaf and the root**, so a client that trusts the root needs nothing else. Code.
6. **The controller reaches the root key through the secrets service's provider** (`AuthoritySeed()`), by a type assertion to the service the server builds. With any other secret store it issues nothing and opens R0402 saying why. Code.
7. **R0215's `domain` fact names the absence when there is no cluster domain**: it reads "(none: no domain has certificates: cluster)". Code.
8. **A cluster domain's ACME fields are accepted and ignored**, not refused: directory, DNS method, credential and the rest. Code.
9. **R0704's `addresses` fact is the one address the node's Hello names**, not a list of the addresses the machine holds. Code.

**Shortcuts.**

- In `first-cert.sh` the gateway is the built-in gateway in its snapshot test mode, and the page is Python's `http.server` on loopback, not an instance.
- The restore in 5.6 uses a backup made by hand in the form `stage3.sh` uses on macOS (snapshot, stop, copy, `backup mac`), then `nextgen restore --node-kept`.
- Decision 3's refusal was checked once by hand with a scratch script on the laptop, outside the tree. With the shared route stored, plan refused the switch with P0104 naming the route. With the route deleted, the same switch passed plan. It is not in `first-cert.sh`.

**Pins.** None moved. Release 10 already declared R0215 and R0216 on `route` and R0704 on `gateway`.

**Results.**

- `scripts/first-cert.sh`, with `NEXTGEN` set to a binary of this tree:

  ```text
  the certificate decision for home exists 1.6 s after apply returned:
      3 issuer       "CN=nextgen route authority home.internal"
      12 directory    "cluster"
      13 account      ""
  no DNS self-check or ACME order in the server's log; no secret acme-account; the key is secret tls-home
  PASS 5.1 the first-run changeset declares the domain, and its certificate decision exists within seconds with no outside call
  the plan's curl line: curl --cacert root.pem --resolve page.home.internal:443:127.0.0.1 https://page.home.internal/
    -> exit 0: hello from scripts/first-cert.sh
  PASS 5.2 a public route under it is served: the curl line the plan printed, copied as it is, returns the page with the certificate checked
    -> exit 60: curl: (60) SSL certificate problem: self signed certificate in certificate chain
  PASS 5.3 the same request without --cacert fails on the certificate
    curl -> exit 60: curl: (60) SSL certificate problem: permitted subtree violation
    Python's ssl -> refused: [SSL: CERTIFICATE_VERIFY_FAILED] certificate verify failed: permitted subtree violation (_ssl.c:1032)
  PASS 5.4 a certificate the route authority signs for a name outside the domain is refused by a client that trusts the root
    error[R0215] other.certificate: page.example.com is not under home.internal, the cluster's own domain, and the cluster authority's root vouches only for names under it
      help: move the route under home.internal, or declare a domain for page.example.com with its DNS method and drop the certificate line
    error[R0216] other.certificate: other.home.internal is under home.internal, whose certificates come from the cluster authority, and the route says certificate: shared
      help: add certificate: "cluster" to the route; it says that a browser warns until the cluster's root is trusted
  PASS 5.5 certificate cluster on a route outside the domain, and shared on a route inside it, are each refused at plan with the fix
  SHOWN R0704 opens on a gateway whose node does not hold its address, and ends when the node serves it
  PASS 5.6 after a server restart and after a restore with the same root key, authority root prints a root that validates the certificate served before
  PASS 5.7 the domain's plan and the route's plan each state the limits
  GAP 5.8 the measurement's row: it needs the clean machine and slice 4's install, which writes the first-run changeset; not run on this machine
  ```

- In 5.4 the control passed: through the same gateway, `page.home.internal` was served to both clients, each trusting the root alone.
- In 5.6 the restart and the restore each logged the same root fingerprint as the first start.
- In the R0704 step, the gateway `away`, declared at 192.0.2.99, got an open R0704 naming `fake-a` and both addresses. Set to 127.0.0.2, which the fake node serves, the diagnosis ended with reason `ready`.
- `scripts/precheck.sh scripts/first-cert.sh`, with `NEXTGEN` unset: `PRECHECK PASS` (build, vet, imports, stage1 twice, first-cert).
- `gofmt -l cmd internal` printed nothing.

**One break.** I took the name constraint out of the root in `NewRoute`: the permitted domain, its critical flag and the excluded addresses. I also turned off `authority root`'s own check of the constraint, which would otherwise refuse the root at 5.2. 5.1 to 5.3 passed, and 5.4 failed: `FAIL in step "5.4 ...": curl trusting the root exited 0 for bank.example.com, want 60 (the certificate): hello from scripts/first-cert.sh`. Both files were restored byte for byte, and the script passes again.

**Limits.**

- **The name constraint was shown on two clients on one laptop:** macOS's curl 8.7.1, whose message "permitted subtree violation" comes from LibreSSL, and Python 3.13's ssl module on OpenSSL 3.6. No browser and no other system was tried. The control plane's own refusal (`Issue` refuses a name outside the domain) holds whatever the client.
- **`authority root` needs a credential and an issued certificate.** It prints nothing before the first issue. It prints the root the decision's chain holds, checked against the constraint and the leaf; the client does not derive it again.
- **A domain switched from `cluster` to `dns-challenge` keeps the routes that say `certificate: cluster`** until each is next changed, when R0215 refuses it. Until then they are served the domain's ordered certificate, not the route authority's.
- **R0704 has four limits:**
  - It is judged from the node's last report, matched on the agent's words `refused: address A is not held by this node`. If that wording changes, R0704 stops opening and nothing says so.
  - An open R0704 keeps the facts it opened with, even if the gateway moves again to another address the node lacks.
  - Whether R0704 ends when its gateway is deleted was not checked.
  - It runs every 2 s inside the certificates pass.
- **The server holds the route authority's key in memory** while it runs, one key per cluster domain.
- **Every route under the domain shares one key**, as under an ordered domain's shared certificate.

**Not verified.**

- 5.8, the measurement's row: it needs the clean machine and slice 4's install.
- That browsers enforce the constraint, and that `.internal` is reserved for private use (the plan's own open points).
- Renewal: no run reached `renew_at`.
- R0704 on a real agent: it was shown only with the fake node's refusal, which uses the agent's words.
- The IPv6 forms of the curl line and the hosts line: written, not run.
- A restore with another root key, where the certificate should be issued again at once: not run.
- Whether a person who clicks through the warning can use the page in a browser: not run.

**What surprised me.**

- `nextgen apply` prints the commit, not the plan's lines, so 5.7 reads them from `plan`.
- Object fields come back from the API JSON-quoted, so `authority root` must decode the chain before parsing it.
- On macOS a user who is not root may listen on port 443 at 0.0.0.0 but not at 127.0.0.1.
- A name constraint on DNS names alone leaves a certificate's IP addresses unconstrained, so the root also excludes every address.

**Assumptions.**

- The gateway picks the certificate by SNI against the decision's names, as for an ordered domain.
- The secrets root key stays the same through a restore when the restore is given the same key file. 5.6 shows this on one restore.

**Sentences for the ADRs and `CONTEXT.md`.**

- [ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md): "A domain may have `certificates: cluster`. It is the cluster's own domain, under `.internal`, one for each cluster. Its shared certificate is issued by the route authority at once, with no outside call, and renewed at two thirds of its 30 days. A route under it says `certificate: \"cluster\"`; a route anywhere else cannot."
- [ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md): "The route authority's key is derived from the secrets root key under its own label and is never stored. Its root carries a critical name constraint to the cluster's own domain and excludes every IP address. It is deterministic, so the same root key gives the same root after a restart or a restore, and a renamed domain gives a new root that every device must trust again."
- `CONTEXT.md`, under "Cluster authority": "The route authority is a second key derived the same way. Its root vouches only for names under the cluster's own domain. It signs the certificates of routes that say `certificate: \"cluster\"`; the cluster authority signs the control plane's certificate."
- `CONTEXT.md`, a new term: "Cluster's own domain: the one domain whose certificates are `cluster`, under `.internal`. Avoid: internal domain, local domain."

**Invariants.**

- **No certificate from the route authority names anything outside the cluster's own domain.** `Issue` refuses such a name. The root's critical constraint makes a client that enforces constraints refuse one anyway: 5.4 shows it, with the test hook that skips `Issue`'s check.
- **The route authority's key is never stored and never leaves the control plane.**
  - It is derived in memory from the secrets root key at each start.
  - The store holds the root, inside the chain, and the leaf's key, as a secret of the control plane's own. It never holds the authority's key.
  - `authority root` reads the root through the API.
  - The one exception is the test hook `authority test-sign`, which derives the key in its own process from the root key file.
- **No route gets the cluster authority without saying so.**
  - R0216 refuses a route under the domain that lacks the line.
  - R0215 refuses the line anywhere else.
  - A domain cannot become the cluster's own while a stored route under it lacks the line.

**Codes asked for.** P0104 stands in for three refusals on a domain with `certificates: cluster`, and each wants a code of its own on `domain`:

- its name is not under `.internal`;
- another domain already has `certificates: cluster`;
- a stored route under it does not say `certificate: cluster`.

**The feature-table sentence.** Release 10 gives a private page a name under the cluster's own domain, `home.internal`, with a certificate the control plane issues at once from a route authority derived from the secrets root key, whose root vouches only for that domain. A route takes that certificate only by saying `certificate: "cluster"`, and its plan prints the curl line, the hosts line and the limits.
## Build log: slice 4

One command, and its undoing. Built on `964d386`, release 10, with no Go change and no change to `scripts/home-trial/install.sh` or its units: install calls `install.sh install`, `remove` and `remove --purge` as they are, so nothing changes on a machine already installed. Run on freshly made Ubuntu 24.04 amd64 machines (2 CPUs, 2 GiB, 20 GiB), one per run.

**Built.**

- `scripts/first/install`, the bundle's `install`, in eight steps, in the order its header gives: the sums; every check of the machine before any change, each `missing` line with a `fix:` line; the missing packages from apt, recorded; `runsc` copied from the bundle; `install.sh install`; the wait for the node; the first-run changeset; what it made, where the token is, the next command and the seconds of each part. Then `install remove` and `install remove --purge` (decision 11).
- `scripts/first/first-run.json`: a gateway named after the cluster on the node at the machine's address, and a tenant of the same name whose default gateway it is. Install fills in the name, the node and the address.
- `scripts/first/bundle.sh`: the bundle carries `runsc` and `gvisor-bin` at the gVisor release `stage4-vm.sh` pins. They are fetched once, checked against the release's sha512 and kept under `bin/gvisor` (ignored by git). `lib/prepare.sh` is gone. The bundle is about 100 MB (25 MB before).
- `scripts/first/one-command.sh [--bundle FILE] [--work DIR] [--row FILE]`: steps 4.1 to 4.7 on a clean machine named by `FIRST_SSH`. Before anything, it takes a list of the machine: every path on the root filesystem but the folders the system and apt change by themselves, the unit files, users, groups, installed packages, and the programs `nextgen`, `runsc`, `skopeo` and `umoci` on the path. It compares the list after each step with it. Forwarding, nftables tables, links and mounts are printed beside the list, not judged. Without `FIRST_SSH`, 4.1 to 4.6 print SKIP.
- `docs/getting-started.md`: release 10; step 1 rewritten for install's new output; the page declares `user: "1000"`; "Taking it away" is `remove --purge`, with plain `remove` beside it; the fresh agent's findings on wording (the token line, the packages named, the indented `ready` line, the brackets in the command, `curl -s`, a reboot that may print nothing); the after row.

**Differences from the plan, and why.**

- The root tenant's object is the release's, and a put to it is refused (P0401), so the first run uses the plan's fallback: a tenant named after the cluster (`home`) with the default gateway. Decision 10's tenant default does not point the tool there yet. That is `internal/cli/credential.go`, about lines 151 to 157, which is not this slice's file. Install's `next:` line names `--tenant home`.
- The first-run file holds no sign-in host, as the slice says, until slices 5 and 7.
- The first run declares only an object that is not there, so a second install proposes nothing and does not undo a change made since. A gateway whose address is no longer the machine's is named and left as it is. New: for the owner to overturn. Code.
- Install skips `install.sh install` when the binary, the six unit files and `backup.sh` are the bundle's and the four units are active, so a second install restarts nothing. New: for the owner to overturn. Code.
- apt runs with `--no-install-recommends` and tries the install before an update. Its output goes to a file that is removed when apt succeeds and named when it fails. Three packages come with skopeo and umoci now, not six: `bzip2` (`runsc` is no longer fetched), `netavark` and `aardvark-dns` are not installed. New: for the owner to overturn. Code.
- The record is `/etc/nextgen/bundle.record`, mode 600: `name=`, `node=`, `address=`, one `package=` line each, `runsc=added`. New: for the owner to overturn. Code.
- Only `--purge` asks for the name typed back, read from standard input; plain `remove` asks nothing. A wrong name changes nothing. New: for the owner to overturn. Code.
- `--purge` keeps the recorded packages, and names them, when apt would also take a package install did not add. When install added skopeo, `--purge` removes `/var/lib/containers`: skopeo, run by the agent, keeps a blob cache there. New: for the owner to overturn. Code.
- The page's workload declares `user: "1000"`. The no-root rule refuses an image that declares no user (R0109), and busybox declares none. Decision 12's seven lines need the same line. New: for the owner to overturn. Design.

**Results.**

- `FIRST_SSH=... scripts/first/one-command.sh --work DIR` on a fresh machine, then again with `--row` and the row of a walk:

  ```text
  PASS 4.3 a bundle with one byte changed is refused before anything is copied (exit 1; it names bin/nextgen; the list is as before)
  PASS 4.2 on a machine made to fail three checks, install lists all three with their fixes and changes nothing: no package, no file, no unit
  PASS 4.1 on the clean machine, sudo ./nextgen/install ends with the node enrolled and a gateway declared at the machine's address; the minutes are printed
    install: done in 0:20 (19.8 s: checks 0.2 s, packages 16.6 s, runsc 0.1 s, units 2.3 s, enrolment 0.6 s, first run 0.1 s)
  PASS 4.4 a second install proposes nothing and restarts no instance (the same instance, generation, supervisor and unit start times)
  PASS 4.5 remove leaves the store and the key; a second install serves what was declared (workload page, the same object, converged and fetched; the same secrets root key)
  PASS 4.6 remove --purge leaves no file, unit, user, package or program that install added, checked against a list taken before the first install
  PASS 4.7 the measurement's row: steps and minutes before this slice and after
  ```

  4.2's three: IPv6 off, 999 MB free under `/var/lib`, and a process listening on port 80.
- Install's seconds on a fresh machine: 29 before this slice (main's bundle; packages and `runsc` 27), 19.4 to 25.0 after, in four runs. Of those, 16 to 21 s are apt, nearly all of it the update. A second install takes 0.3 to 0.5 s.
- What `remove` leaves: `/var/lib/nextgen`, `/etc/nextgen` (the tokens, the key, the record), `/var/lib/containers`, `/usr/local/bin/runsc` and `gvisor-bin`, the five packages and their files, and the user and group `nextgen-gw`. What `remove --purge` leaves: nothing in the list. At runtime it leaves the mount `/run/netns`, which a reboot takes away.
- The row, walked by the builder through `m` (it does not count for 1.2). The commit is the base; the slice's changes were not committed:

  | Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |
  |---|---|---|---|---|---|---|---|---|---|---|---|---|
  | 10 | 964d386a2e58 | the builder, not a fresh agent | 12 | 1 | 2 | 1 | 0 | 0:58 | 0:20 | 0:02 | 0:31 | 0:23 |

- One break: with the package purge in `remove --purge` taken out, 4.6 fails. It names the five packages, `skopeo` and `umoci` as programs, the two `cni-dhcp` units and the packages' files. Restored, it passes.

**Found by the runs.**

- The busybox page of slice 1 is refused at release 10 (R0109, no user).
- Transient `session-N.scope` units come and go with each ssh login, so the list skips transient units.
- After `remove` and a second install, the stored outcome reads `converged` before the new instance answers, so 4.5 waits for the fetch.
- apt's update leaves its catalogue under `/var/lib/swcatalog`, and PackageKit leaves a database under `/var/lib/PackageKit`. The list skips both as apt's own.

**For other slices** (lines this slice does not hold):

- `internal/cli/credential.go`, about lines 151 to 157: the owner's token defaults to the tenant `root`, and the fallback needs the cluster's tenant.
- `internal/cli/write.go`, `PrintResult`: "1 outcomes".
- `docs/getting-started.md`: under `sudo`, step 2's export and every `--server` and `--tenant root` are no longer needed (slice 9). "When it did not work" gives R0109 as "the sandbox did not start", but at release 10 R0109 refuses an image with no user.

**Not verified.** arm64; `--unsupported` on another system; `--address`; an IPv6-only machine; a machine with some of the packages already installed; apt failing part way; `--purge` keeping packages that another package needs; the refusal on a machine marked live; that a logical volume is never removed (there is no volume group on the machine; `install.sh` is unchanged and never removes one); a newer bundle of the same release over an older one; the enrolment timeout.

**Sentences for the ADRs and `CONTEXT.md`.** None.
## Build log: slice 7

`sign-in admit`, and members: the control plane's half of decisions 4, 5 and 6. Built on `964d386`, release 10, on one laptop, with fake nodes and no gateway. **The sign-in controller's declaration changed, so release 10 now refuses a release 8 or 9 store at start (P0522).** Release 10 was open and no install that keeps its store had taken it, so the seed was amended in place.

**Built.**

- `nextgen sign-in admit CODE`, `sign-in list` and `sign-in end ID` (`internal/cli/signin.go`; the API in `internal/api/signin.go`: `POST /v1/sign-in/admit`, `GET /v1/sign-in/list`, `POST /v1/sign-in/end`).
  - `admit` first sends a dry run and prints `admit the browser that shows this code as PERSON, until T, on gateway G`, then asks `admit? [y/N]`. On a yes it writes and prints `admitted: sign-in NAME (ID) for PERSON, until T, on gateway G; N live`. `--yes` is for scripts.
  - `list` shows the person's own sign-ins, or everyone's with `--all`: made, live or ended, and the end. It never shows the code.
  - `end` deletes one of the person's own sign-ins.
- The admit path (`internal/admission/signinadmit.go`). One write turn does five things: checks the person's grant; counts their live sign-ins; refuses the sixty-fifth (Q0105); puts one `sign_in` with the person, the code, `made` (now, to the second) and `ends` (12 hours later); and deletes the person's own ended sign-ins in the same changeset.
- The code's form (`derive.SignInCode`, constants in `internal/derive/signin.go`): 8 characters from `ABCDEFGHJKMNPQRSTUVWXYZ23456789`, stored upper case. Lower case is taken, as is one hyphen or space after the fourth character. A code of another form is refused P0104, and the refusal does not repeat what was typed.
- P0408 (`internal/admission/evaluate.go`): a put or a delete of a `sign_in` through plan or apply is refused for every token, an admin's included. Admit and end set a flag on the principal inside the server, and no token carries that flag.
- What a node is sent (`internal/view/signin.go`, `internal/session/signin.go`). With no identity provider declared, each gateway that has a sign-in host is sent a sign-in entry in mode `built_in`. It holds the gateway's keys and the live sign-ins of persons who hold a grant, each with its code and end. Each `members` route carries its members' actor identities.
  - A session below protocol 14 is sent neither. A `members` route is withheld, with a line in the server's log. The built-in entry is left out, with a note.
- Members (`view.Members`, `view.RouteMembers`): persons with a live grant of any role but `node`, on the route's tenant or a tenant above it. A person whose token was removed is retired, so they are not a member and their sign-ins are not sent.
- The sign-in controller (`internal/controllers/signin.go`; its declaration in `internal/kinds/controllers.go`):
  - It acts on `gateway` and `sign_in` as well. It reads a gateway's `sign_in_host` and a sign-in's `ends`, and has a due on `ends`.
  - A gateway with a sign-in host gets the sign-in key, as a provider's gateway does.
  - A `sign_in` kicks the sessions when it is made, when it is deleted, and at its end.
- Plan (`internal/admission/signin.go`):
  - A `members` route, and a `signed-in` route with no provider, print who is admitted (by name, up to 16), where they sign in and how, and decision 5's limit.
  - R0210 now refuses only a signed-in route that names groups when no provider is declared. A route served by the built-in sign-in, on a gateway with no sign-in host, is refused R0211.
  - `who: members` is no longer refused (`derive.Unserved`), and neither is a person's `sign_in` (`shapes10.go`; P0408 refuses it at evaluate instead).
  - A gateway's sign-in host may now have its certificate from `cluster` as well as from `dns-challenge`. This is where this slice joins slice 5.
- Protocol 14 gains `LiveSignIn.code`. `nextgen fake run` prints `members: N` under a members route.
- Q0105 is entered in [release-10-shapes.md](release-10-shapes.md)'s codes table.
- `scripts/first-admit.sh` shows 7.1 to 7.8 with one fake node. `FIRST_ADMIT_SKIP_CP=1` leaves out step 7's run of `sign-in-cp.sh`.
- Script lines whose old refusals became the new ones, with no check weakened:
  - `sign-in-cp.sh`: R0210 and R0205 become R0211, and a new check gives R0210 for groups.
  - `stage2.sh` step 11: R0205 and R0210 become R0211.
  - `release-10-shapes.sh`:
    - step 3 now shows that release 10 refuses a release 9 store and a release 8 store, by name, and writes nothing to either;
    - step 4 refuses a members route only for what it lacks;
    - step 6 shows a node at 13 being sent no members route and no built-in entry, and no longer searches the code for those two fields;
    - step 7 runs `groups.sh` without its release 8 store.
  - `groups.sh` step R8: release 10 refuses the release 8 store with P0522 and writes nothing, and the steps after it run on a fresh store.

**Differences from the plan, and why.**

- The plan says "A sign-in past its end is retired by a controller at its due time". The controller does not delete it. It kicks the sessions at the end, and from then on the sign-in is not sent. The object stays until its person's next admit or `sign-in end` deletes it, because only its writer may delete it and a controller writes decision kinds only. **New: for the owner to overturn. Code.**
- Decision 4 says a code lives five minutes. On the control plane a code is not a thing that lives: it is a field of a sign-in. The five minutes belong to the gateway's code page (slice 6).
- The slice names three tokens to refuse: an agent's, a node's, and one bound below the root. A `reader` on the root may admit as well as an `admin`, because admit sits behind read. **New: for the owner to overturn. Design.**
- Decision 5 says a `members` route with a provider declared "is still reached through `admit`". It is not: with a provider declared, no gateway is sent the built-in entry, so a members route admits nobody until a provider's person can be an actor. **New: for the owner to overturn. Design.**
- The fallback "one assignment for a burst" is not built: each admit kicks once.

**Who may admit, what a code is bound to, how long it lives, the guesses, and every way in found without a token.**

- **Who reaches the handler.** `POST /v1/sign-in/admit` sits behind the API's read check, so any token that may read reaches it.
  - The hook refuses a node's token, and a token whose line holds below the root (A0101).
  - The handler refuses every token that is not a person's own: an agent's, a controller's and the release's (A0101).
  - In the write's turn, the person's grant must allow read on the root, so `admin` or `reader` on the root tenant.
  - A person whose token was removed is retired, and is refused.
- **What a code is bound to.** On the control plane, to nothing but its sign-in: the person, the code, when it was made and when it ends.
  - The gateway (slice 6) derives the code under its key from a random value in a cookie it gave one browser. So a code names one browser at one gateway.
  - The control plane does not bind a sign-in to a gateway: every gateway that has a sign-in host is sent every live sign-in.
- **How long it lives.** A sign-in lives 12 hours from admit.
  - It ends earlier by `sign-in end`, and all of a person's sign-ins end when their token is removed.
  - A gateway cut off from the control plane serves what it was last sent until each sign-in's end, as decision 6 says.
  - The test hook `--test-lifetime` only shortens a sign-in, and only on a server that runs with the test hooks.
- **How many guesses.** The control plane counts none. It checks a code's form, not a browser, which it cannot see.
  - A guess happens at the gateway: a page load whose derived code equals a live sign-in's code. With L live sign-ins, each load hits with a chance of L in 31^8, about L in 8.5 × 10^11.
  - With 64 live sign-ins, 1,000 loads a second would be expected to hit once in about 154 days. That is arithmetic, not a measurement.
  - The bound on page loads is slice 6's (by source address, and overall). It is not measured here.
- **Every way found to be admitted without holding a token.**
  1. Be admitted by someone who holds one: load the page, read your code, and ask them. Admit says who is admitted and until when, and cannot say which browser asked. This is decision 4's known weakness.
  2. A code collision, as above: a browser whose code equals a live sign-in's code is let in as that sign-in's person.
  3. Nothing else was found.
     - Refused and shown: an agent's token, a node's token, a token below the root and a code of the wrong form (7.5); a `sign_in` put or deleted through apply by the owner (7.5); and a removed person's token (step 6).
     - Read in the code and not run: a controller writes decision kinds only (`decide.go`), so it cannot write a `sign_in`. A token removed and added again under the same name is a new actor, so its old sign-ins stay unsent.
     - Rests on slice 6, not checked here: a code read from a `sign_in` (through get, history or a node) opens nothing without the browser's cookie value.

**Shortcuts.**

- Admit has no request ID. If its reply is lost and it is retried, a second sign-in is made. **New: for the owner to overturn. Code.**
- Codes are not unique: two live sign-ins may share one. **New: for the owner to overturn. Code.**
- `list` leaves out the code. `get` and `history` of a `sign_in` show it to anyone who reads the root. **New: for the owner to overturn. Code.**
- R0210's title in the seed, "no identity provider is declared", still reads as before, and now applies to groups only. Changing the seed's words moves the pin, so they were left.

**Pins.**

- Release 10's seed in this tree: `sha256:614f44d8d2cd3e4a64236864287564056c53464273e3d01801dfaf35ee564744`. The shapes' first pin was `sha256:53280be29448d421cf770f5d3a6ca0809bddc671fba73009b45cd513ae618cf5`. The backups slice also changes a controller declaration in release 10, so the pin is set once both have landed.
- Protocol 14: `sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a`, for `LiveSignIn.code`. It was `sha256:6bba94f7c0bf0003d6877cad522bb487ffc1a509331b886cd459e59c45f508aa`.
- The pins of releases 8 and 9 and of protocol versions 10 to 13 did not move.

**Results.** Each command runs from `experiments/first-build`.

- `NEXTGEN=bin/nextgen bash scripts/first-admit.sh`:

  ```text
  PASS 7.1 a route with no who is planned as members and private, and the plan names the owner as its one member
  PASS 7.2 admit writes one sign-in; the fake node is sent it within a second; list shows it with its end
  PASS 7.3 end, and separately the sign-in's own end, take it out of what the node is sent
  PASS 7.4 a second person's token is added and they admit a browser; their token is removed; their sign-in is no longer sent, and the owner's is
  PASS 7.5 admit with an agent's token, a node's token and a made-up code of the wrong form are each refused, and nothing is written
  PASS 7.6 the sixty-fifth live sign-in of one person is refused
  PASS 7.7 with an identity provider declared, a signed-in route is sent the provider's entry as before, and scripts/sign-in-cp.sh passes
  PASS 7.8 history shows who admitted each sign-in and when; no code is in any diagnosis or log line
  first-admit: every step passed
  ```

  Measured once each, on a laptop shared with other runs:
  - The sign-in was in what the fake node was sent by the time admit returned.
  - After `sign-in end` returned, it was gone at once.
  - After its own end, it was gone within 41 ms (the bound is a second).
  - After the person's token was removed, their sign-in was gone 225 ms later (751 ms in an earlier run).
- `NEXTGEN=bin/nextgen bash scripts/release-10-shapes.sh`: `PASS all steps`, with PASS 2.2 now the refusal of release 9 and release 8 stores, and PASS 2.4 with a node at 13 sent no members route and no built-in sign-in.
- `NEXTGEN=bin/nextgen bash scripts/groups.sh fake`: `PASS release 8 store: release 10 refuses it at start with P0522, by name (the sign-in controller's declaration), and writes nothing to it`, then every fake step's PASS line.
  - One run under load failed 1.3.4 with `the store's index moved from 17 to 18`. Entry 18 was the domain controller's R0401 diagnosis, from its DNS self-check against `127.0.0.1:1`, landing after the step read the index. Run again alone, it passed.
- `NEXTGEN=bin/nextgen bash scripts/stage2.sh`: `PASS`. Step 11 now prints R0211 for members, and for signed-in with no identity provider, on a gateway with no sign-in host.
- From `experiments/first-build` with NEXTGEN unset, `scripts/precheck.sh scripts/first-admit.sh`: `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` prints nothing.
- `bin/nextgen debug seed --check` and `bin/nextgen debug protocol --check`: ok, at the pins above.
- **Breaks.** Each was built into a scratch binary and run as `FIRST_ADMIT_SKIP_CP=1 NEXTGEN=BINARY bash scripts/first-admit.sh`. The source was then restored and compared byte for byte.
  - **Main claim:** with P0408's check turned off in `evaluate.go`, 7.1 to 7.4 pass and 7.5 fails: `[owner] nextgen apply -f .../own.json --tenant root exited 0, want 2: committed at index 1.23`.
  - **The person-only check turned off:** 7.5 fails, because the agent's admit exited 0.
  - **The cap turned off:** 7.6 fails, because the sixty-fifth admit exited 0.
  - **The controller doing nothing for a live `sign_in`** (no kick, no due): 7.2 fails with `after 1013 ms, code … is not sent`.
  - **The due an hour after the end:** 7.3 fails with `stopped being sent the sign-in 1568 ms after its end, more than a second`. The sessions' 5 s resend took it out.
  - **The grant filter off in `LiveSignIns`:** 7.4 fails with `after 10003 ms, code … is not gone`.
  - Not broken on their own: R0211, the members line in plan (7.1), 7.7 and 7.8.

**Limits.**

- No gateway ran. The code page, the cookie, the code's derivation, the match, and the 403 for a person who is not a member are slice 6's. This slice shows only what a fake node is sent.
- On an agent below protocol 14, a signed-in route with no provider is sent but the built-in entry is not, so the gateway answers 503 there. **New: for the owner to overturn. Design.**
- Each admit is a new assignment for the node of every gateway that has a sign-in host.
- An admin cannot end another person's sign-in. Removing that person's token ends all of theirs. **New: for the owner to overturn. Design.**
- Every gateway with a sign-in host is sent every live sign-in. **New: for the owner to overturn. Design.**
- Not run: a `reader` admitting; another person's `sign-in end` refused (P0401, read in the code only); `list --all` and `--json`; a token removed and added again under the same name; two gateways.

**Assumptions for the owner.** Each is marked new above: a reader may admit; an ended sign-in is not deleted by a controller; a members route with a provider admits nobody; every gateway is sent every sign-in; no request ID; codes not unique; codes readable through get and history; an admin cannot end another's sign-in; a signed-in built-in route on an agent below 14 answers 503. One more: **R0210 is for groups only, and R0211 covers a route served by the built-in sign-in on a gateway with no sign-in host. New: for the owner to overturn. Code.**

**Sentences for the ADRs and `CONTEXT.md`.**

- ADR 0025: "With no identity provider declared, a gateway's sign-in host shows a browser an eight-character code, and a person who holds a token admits it with `nextgen sign-in admit CODE`. The sign-in lasts 12 hours, at most 64 are live for one person, and it ends at once by `nextgen sign-in end` or when the person's token is removed. `members`, the default, admits persons with a grant of any role but `node` on the route's tenant or above."
- ADR 0020: "Release 10 refuses a release 8 or release 9 store (P0522): the sign-in controller's declaration changed, and a release does not carry a controller's declaration forward."
- CONTEXT.md, **Sign-in**: "a person's admitted browser, at every gateway with a sign-in host and no identity provider. It is written only by `sign-in admit` with that person's own token, and is sent to gateways until its end, its deletion, or the removal of the person's token. Avoid: session (a node's)."
- CONTEXT.md, **Admit**: "to make a sign-in for a browser by typing the code it shows. Avoid: approve (a changeset's)."

**Invariants the slice shows.**

- Only a person's own token, through admit, makes a sign-in, and only for that person (7.5, and the P0408 break).
- A node is sent only the live sign-ins of persons who hold a grant (7.3, 7.4).
- A refused admit writes nothing (7.5 and 7.6: the index does not move).
- No code is in a log line or a decision (7.8).

**The feature-table sentence.** Release 10 lets a person who holds a token admit a browser's code with `nextgen sign-in admit`. The sign-in is sent to every gateway with a sign-in host within a second, and is withdrawn within a second of its end, of `sign-in end`, or of the removal of the person's token. A route with no `who` is `members`: served to persons with a grant on its tenant or a tenant above it.

## Build log: the join

Slices 3 to 8 joined on one real machine, and `docs/getting-started.md` rewritten to the path they make. Built on `382d8f2`, release 10, on one fresh Ubuntu 24.04 amd64 virtual machine. No seed, kind, release or protocol file changed, so no pin moved.

**Built.**

- **The first-run changeset declares the cluster's own domain** (`scripts/first/first-run.json`). Install's first run now puts three objects, each named for the cluster (NAME, `home` by default):
  - `domain NAME {domain: "NAME.internal", certificates: "cluster"}`;
  - `gateway NAME {node, address, sign_in_host: "sign-in.NAME.internal"}`;
  - `tenant NAME`, whose routes go through that gateway, as before.
- **Install** (`scripts/first/install`):
  - The first-run message names the domain and the sign-in host. The closing lines say what was made, that `sudo nextgen authority root` prints the root, and that `sudo nextgen` acts in tenant NAME when no `--tenant` is given. `next:` is now `sudo nextgen list workload`.
  - A second install still proposes nothing. It looks for the domain as well as the gateway and the tenant, and prints `unchanged: domain home, gateway home and tenant home are declared already; nothing is proposed`. A declared domain or sign-in host that differs from what install would declare is noted and left alone.
  - After the first run commits, install records `tenant=NAME` in `/etc/nextgen/bundle.record`, beside what it added.
- **The tenant default** (`internal/cli/credential.go`, `firstRunTenant`). When the tool uses the owner's token from its file (source 5) and no `--tenant` is given, it acts in the tenant the install record names (`root/NAME`), not `root`. With no record, an unreadable one, or a name that is not a tenant path, it acts in `root` as before. A credential file, `NEXTGEN_TOKEN` and `--tenant` are untouched.
- **`scripts/first-join.sh`** runs J.1 to J.6 on one clean machine reached by `FIRST_SSH`; with none, it prints SKIP for each. It prints every hop of each browser-like fetch: the status, the URL with any query shown only by its length, and the cookies set. Nothing it prints names the machine or its address.
- **`scripts/first/measure.sh`** follows the new page:
  - its own check reads the workload in `root/home`;
  - the pull matches `sudo nextgen apply`, and counts only an agent `started` line after the apply step began (a journal kept from an earlier install had given a pull of minus 279 s);
  - 1.6 names what it leaves to `first-join.sh`.
- **`docs/getting-started.md`**, rewritten. Every command on it was copied from the run below, and `CODE` joins `ADDRESS` as a placeholder. The path:
  1. install;
  2. the seven-line `page.ts` with its route, then `sudo nextgen apply -f page.ts`;
  3. `sudo nextgen authority root > root.pem`;
  4. the stranger's 401;
  5. the code page, `sudo nextgen sign-in admit CODE`, then the page;
  6. a second person added, admitted and taken away;
  7. the reboot and the fetch.

  After the path come "When it did not work" (R0109 corrected), "In a browser" (not run), "Taking it away", and the measured rows with this page's row added.

**Every hop a browser makes, as seen.** The fetches use `curl -L`, cookies kept in a file, and `Accept: text/html`, which is the gateway's page-load test when no `Sec-Fetch-Mode` is sent. From run 2's J.2 and J.3 lines:

1. Not signed in, `GET https://page.home.internal/`: **302**. It sets `__Host-nextgen-sign-in-start`, with Location the sign-in host.
2. `GET https://sign-in.home.internal/.nextgen/sign-in/code?…` (a query of 246 characters): **200**, the code page. It sets `__Host-nextgen-browser`. The page shows `nextgen sign-in admit CODE` with an 8-character code, and reloads itself every 5 s.
3. The person runs `sudo nextgen sign-in admit CODE` and answers `y`.
4. The same request as in 1: **302** again, setting `__Host-nextgen-sign-in-start` again.
5. The code page: **303** now. It sets `__Host-nextgen-browser`, with Location the route's host.
6. `GET https://page.home.internal/.nextgen/sign-in/done?…` (a query of 330 characters): **303**. It sets `__Host-nextgen-sign-in` and clears `__Host-nextgen-sign-in-start`, with Location the page.
7. `GET https://page.home.internal/`: **200**, the page.

From then on, the cookie file gets **200** on the first request.

The second person's browser (J.4) went the browser's way instead. After admit, the code page's own reload (5) answered 303 and went on through 6 to 7, with no new request to the page.

A request that is not a page load, with no cookie, gets **401** with no Location and the body `sign-in required: open https://page.home.internal/ in a browser, and admit the code that sign-in.home.internal shows`. A removed person's cookie file gets the same.

**Differences from the plan, and why.**

- The domain is named for the cluster (`home`). The sign-in host is `sign-in.NAME.internal`, one label below the domain, as R0701 requires. **New: for the owner to overturn. Design.**
- The tenant default is read from install's record: `tenant=` in `/etc/nextgen/bundle.record`, which only root can read, like the token beside it. It applies only to the owner's token found in its file. A credential file given to a person keeps `root` as its default, so a second person's commands act where they did before. **New: for the owner to overturn. Design (who gets the default) and code (where it is read).**
- J.4's second person is given `--role reader` on the root, the least a person needs to admit (slice 7). **New: for the owner to overturn. Design.**
- J.5 reboots with `sudo systemctl reboot`, as `measure.sh` does. The page says `sudo reboot`, and the walk below used the page's command.
- The plan's page fetches over HTTPS with one `--resolve`. A members route sends the browser to the sign-in host, so every page-load fetch needs a second `--resolve`, for `sign-in.home.internal`. Only the stranger's fetch and the removed person's fetch work with the line apply prints.
- **The page now has 19 steps, against decision 16's target of twelve.** Each `curl` carries the address because no name resolves, and the second person's seven commands are in the path. Moving step 6 below the end marker would give twelve. **New: for the owner to overturn. Design.**

**Defects found in files this slice does not hold.** None was edited; each has a one-line fix.

- `internal/derive/routes.go:163` (`ClusterRouteLines`). The hosts line names only the route's host, and the curl line has one `--resolve`. For a `members` or `signed-in` route served by the built-in sign-in, the browser is sent to the sign-in host too. Fix: when the route needs a sign-in, add the gateway's sign-in host to the hosts line (`ADDRESS page.home.internal sign-in.home.internal`), and name it in the curl line's limits.
- `internal/admission/routes.go:836-838` (`recordLine`). Under a domain with `certificates: cluster` it prints `record: none written; domain home has no records half, so DNS must already answer page.home.internal with ADDRESS`, two lines after `no DNS holds page.home.internal`. Fix: put `if view.FStr(e.dom, dom, kinds.DomainCertificates) == "cluster" { return "" }` before the records check. The page tells the reader the line is wrong.
- Apply waits only when its output is a terminal. Through `./m`, or any script, `sudo nextgen apply -f page.ts` returns at the commit, and the page's "converged" lines are not seen. This is not a defect, but the measurement walks a different apply than a person at a terminal. The page says so and names `--wait`.

**Shortcuts.**

- The tool parses the install record for one line. If tenant `home` is renamed or deleted after install, the default still points at it, and the server refuses the tool's requests there. **New: for the owner to overturn. Code.**
- `first-join.sh` gives apply a terminal with `script(1)`, to see it wait. It does not test `--wait`.

**Pins.** None moved. Release 10's seed and protocol 14 are as `382d8f2` left them.

**Results.** Each command runs from `experiments/first-build`, with `FIRST_SSH` set to reach the machine.

- `bash scripts/first-join.sh --bundle BUNDLE --work DIR` on a freshly made machine. This is run 2; the bundle was built by run 1 from this tree, `382d8f2e0a20+changes`.

  ```text
  PASS J.1 after one install, the page of decision 12 (2 objects, 7 lines, no who) applied with one command ends converged
  PASS J.2 a request for the page with no cookie is redirected to the code page and a request that is not a page load gets 401
  PASS J.3 after nextgen sign-in admit CODE with the installed credential, the same cookie file gets the page, over HTTPS checked against nextgen authority root
  PASS J.4 a second person's token is added, they admit a second cookie file, their token is removed, and their cookie file gets 401 while the first still gets the page
  PASS J.5 after a reboot the first cookie file gets the page with no command but the fetch
  PASS J.6 remove --purge leaves the machine as the list taken before install
  PASS first-join: slices 3 to 8 hold together on this machine
  ```

  Measured once:
  - install took 18.8 s (packages 15.5 s, enrolment 0.6 s, first run 0.1 s);
  - the page was ready 11.6 s after the commit;
  - the removed person's cookie file got 401 0.7 s after `token remove` returned;
  - after the reboot, the page answered 14 s from the reboot command, at 10.6 s of the machine's uptime, on the third fetch.

  Run 1, on the machine before it, passed the same seven lines.
- **A second install**, on the walked machine, printed `unchanged: domain home, gateway home and tenant home are declared already; nothing is proposed` and exited 0. The record still holds one `tenant=` line, and `sudo nextgen list workload` lists the page.
- **The builder's walk.** `scripts/first/measure.sh --bundle BUNDLE --work DIR`, then every page command through `./m` as written, with the address put in, then `measure.sh --check --work DIR --by builder`.
  - PASS 1.1, 1.3 (the instance's own fetch), 1.4 (the page at 8.6 s from the kernel's start, 11 s from the reboot command), 1.5 and 1.6. 1.2 is OPEN, as no fresh agent walked it.
  - The pull was scored again with `FIRST_STEPS=1.3` after the fix above.

  The row:

  | Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |
  |---|---|---|---|---|---|---|---|---|---|---|---|---|
  | 10 | 382d8f2e0a20+changes | the builder, not a fresh agent | 19 | 2 | 8 | 0 | 0 | 0:48 | 0:08 | 0:01 | 0:31 | 0:28 |

  The machine was the one run 2 had just purged, so apt already had its packages: install took 7.7 s, not about 19. The steps went from 12 to 19, and the copied values from 2 to 8, because the address is in eight of the fetches. One wait of a second, between `token remove` and the removed person's fetch, was mine and outside `./m`.
- From `experiments/first-build` with NEXTGEN and FIRST_SSH unset, `scripts/precheck.sh scripts/first-join.sh` printed `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` prints nothing. `shellcheck` is clean on `first-join.sh` and `measure.sh`, and `measure.sh --selftest` passes.
- **The break.** With the `domain` line taken out of `first-run.json` and the sign-in host left in, a run on the same machine failed:

  ```text
  FAIL J.1 install exit 1, apply exit 2; curl line: none; hosts line: none; objects 2, lines 7
  ```

  - Install's first run was refused: `error[R0701] home.sign_in_host: sign-in host sign-in.home.internal is not one label below a declared domain that obtains certificates`.
  - Apply was refused R0206: no gateway serves it in tenant root. No tenant had been made, so the default fell back to `root`.
  - Apply was also refused R0215: no domain has `certificates: cluster`.

  The file was restored and compared byte for byte with `cmp`. Run 2 followed on a fresh machine.

**Limits.**

- No browser was used. Each fetch is `curl` on the machine itself, with `--resolve` in place of DNS or a hosts file. The hops above are what a browser would be sent. A browser's own behaviour was not exercised: the meta refresh, `Sec-Fetch-Mode`, and the `__Host-` cookie rules.
- One architecture (amd64) and one machine. The gateway's address was the machine's IPv4 address; the IPv6 path the old page used was not run.
- The tenant default reaches only the owner's token from its file. `NEXTGEN_TOKEN` and a credential file default to `root`.
- `measure.sh`'s own checks (1.3, 1.4) still fetch the instance on port 8080 from the node. The route, the refusal and the sign-in are checked by `first-join.sh` only.
- Not run:
  - a fresh agent's walk (1.2);
  - arm64;
  - a second install between the first install and the page;
  - tenant `home` renamed or removed;
  - a `--name` other than `home`.

**Assumptions for the owner.** Each is marked new above:
- the domain and the sign-in host are named for the cluster;
- the default is read from install's record, and only for the owner's file;
- the second person is a reader;
- the page has 19 steps;
- a renamed tenant leaves the default pointing at nothing.

**Sentences for the ADRs and `CONTEXT.md`.**

- ADR 0025: "Install's first run declares the cluster's own domain, NAME.internal, with certificates from the cluster; a gateway with the sign-in host sign-in.NAME.internal; and a tenant NAME whose routes go through it. With the owner's token from its file, the tool acts in that tenant when no tenant is named. A browser reaching a members route is sent to the sign-in host and back, so a device that finds the route by its hosts file needs the sign-in host's name too."
- CONTEXT.md, **Sign-in host**: "the host, one label below a domain that obtains certificates, where a gateway shows its code to a browser that is not signed in. Avoid: login page."

**Invariants the join shows.**

- A request that is not a page load is never redirected: it gets 401 (J.2, J.4).
- A cookie file whose person's token was removed opens nothing within a second, and another person's still does (J.4).
- The page, its certificate and a sign-in survive a reboot with no command run (J.5).
- `remove --purge` leaves the machine's list as it was before install (J.6).
- A second install proposes nothing (run by hand).

**The feature-table sentence.** Release 10's install declares a cluster domain and a sign-in host. A two-object page with no `who` is then served at `https://page.home.internal`, with a certificate from the cluster. A stranger gets 401 or the code page, a person who admits the code gets the page, and the page is back after a reboot. This was walked once on a real machine, with no browser yet.

## Build log: sign1

Three fixes to the built-in sign-in of slices 6 and 7, from the independent check of those slices, whose claim held on all five of its points. Built on `382d8f2`, release 10, on one laptop, with fake nodes and one gateway in its snapshot test mode. No seeded kind, controller declaration or pin moved, and nothing in `internal/kinds`, `internal/release`, `internal/nodeproto` or `internal/agent` changed.

**Built.**

- **F1: a code a live sign-in holds is not admitted again, by anyone** (`internal/admission/signinadmit.go`).
  - Before this, a second admit of a code made a second live sign-in with the same code, whoever typed it. The gateway matches a code to the live sign-in with the latest end (`internal/agent/gateway/builtin.go`).
  - Now admit's write turn looks for a live sign-in with the code before it counts the person's sign-ins. If one holds it, admit is refused with P0408 on field `code`: "this code is already admitted: a live sign-in holds it, and a code admits one browser once; load the sign-in page again for a new code, and admit that one". The refusal names no person and does not repeat the code.
  - Admission runs one turn at a time, and a turn covers the read, the check and the commit, so of two admits of one code at once, one commits. `admit` sends a dry run before its question, and the dry run runs the same turn, so the refusal comes before the question.
  - The code is P0408, which release 10 gave this plan for "a `sign_in` is written only by `sign-in admit`". No code was allocated. **New: for the owner to overturn. Code.**
  - The code check comes before the cap, so a person at 64 live sign-ins who types a held code is told it is held. **New: for the owner to overturn. Code.**
  - A code stays refused for as long as the sign-in that holds it is live, also after the five minutes in which it is sent (F3). The gateway's code page gives a browser a new code after five minutes (slice 6), so no browser should still show the old one. **New: for the owner to overturn. Design.**
  - Slice 7's shortcut "Codes are not unique" no longer holds for sign-ins admitted from now on. A store that already holds two live sign-ins with one code keeps both until they end.
- **F3: a code is sent for five minutes after its admit, then the sign-in without it** (`internal/view/signin.go`, and the due in `internal/controllers/signin.go`).
  - `view.LiveSignIns` sends a live sign-in's code only while the time is before its `made` plus `view.SignInCodeFor()`, which is five minutes. After that it sends the sign-in with an empty code until its end.
  - The gateway's route cookie names the sign-in, not the code, so a browser that took its ticket keeps its route until the sign-in's end.
  - A guess at the gateway can now hit only a sign-in admitted in the last five minutes. With L of those, a load hits with a chance of L in 31^8 as before, but L now counts five minutes of admits, not twelve hours.
  - **The due.** The sign-in controller's invocation for a live sign-in now first waits until the code's end. When it is invoked then, it kicks the sessions, so the gateways are sent the sign-in without its code. It then waits for the sign-in's end as before. This is a due and a kick, not a write.
  - The controller's declaration reads `ends` and not `made`, and it may not change. So the code's end is computed as `ends`, less the 12-hour lifetime, plus the code's life. Admit writes `ends` as `made` plus the lifetime, both to the second, so this is `made` plus five minutes. **New: for the owner to overturn. Code.**
  - A sign-in shortened by `--test-lifetime` has an earlier end, so that sum falls before its made time and the due is skipped. The sessions' own resend, every 5 s, then drops the code. This is not shown.
  - The test hook is `NEXTGEN_TEST_SIGN_IN_CODE_FOR`, a Go duration. It is read only under `NEXTGEN_TEST_HOOKS=1`, and it can only shorten the five minutes. **New: for the owner to overturn. Code.**
  - The gateway needed no line. It already takes a live sign-in with an empty code: it checks a code's form only when one is given, and indexes only a code that is not empty (`builtin.go`). The agent copies the field as it is.
- **F2: a tenant admin's plan of a members route names nobody above the tenant** (`internal/admission/signin.go`, `membersLines`).
  - To a token that reads the root, plan names every member, as before (up to 16, then "and N more").
  - To a token whose line holds below the root, plan names a member only if one of the grants that makes them a member is at or below the token's line. A member's grant counts if it is on the route's tenant or a tenant above it. The other members are counted and not named: "today 3: carol and 2 people with a grant above this tenant". It reads "above tenant LINE" when the token's line is above the route's tenant. With nobody to name, it reads "today 2: 2 people with a grant above this tenant". The total counts every member. **New: for the owner to overturn. Design.**
  - What a node is sent is unchanged: each members route still carries every member's identity.
- `scripts/first-admit.sh` gains steps 9 to 11 (7.9 to 7.11).
  - Step 8's search for codes in the logs leaves out empty codes. An empty line would make `grep -F` match every file.
  - The outputs log and the helper's failure line now cut each word of a code's form in a command to its first two characters (`hide`). Before this, a failed admit printed its code on the failure line. This was seen in the F1 break run.
  - Step 10 runs a second server and store with the code's life cut to 6 s by the hook, and a second fake node. It also runs an oidc-echo app and the gateway in `--test-snapshot` mode on loopback. The script writes the gateway's snapshot from what the fake node was sent: the members route with its identity and members, and the built-in entry with its keys and live sign-ins. This plays the part of the agent's relay.
  - The script now needs curl and openssl.

**`get` and `history`: can the stored code be cleared at five minutes?** No, not without a change to the seed.

- Only admit and end write a `sign_in` (P0408). A controller writes decision kinds only, and the sign-in controller's declaration writes nothing of `sign_in`. So nothing may update or delete `code` at five minutes.
- `history` is the log, and the log keeps the put's entry with the code. Clearing the field would not take the code out of history.
- Hiding the code from `get` and `history` is a change to reads in `internal/api`, which was outside this task. It would not reach a dump of the store either.
- The shape that would do it: `sign_in.code`, and protocol 14's `LiveSignIn.code`, hold a keyed digest of the code, and the gateway compares digests. Then no plain code is stored, logged or sent. It moves the seed pin and the protocol pin. Not changed.
- Another shape: a decision kind holds the code, and a controller deletes it at five minutes. This changes a controller declaration, which makes the release refuse older stores (P0522). Not changed.
- Until then, a code read through `get` or `history` more than five minutes after its admit is one that no browser shows. Slice 7 already listed that a code opens nothing without the browser's cookie value.

**Differences from the brief, and why.**

- 7.10 runs with a code life of 6 s through the test hook, not five minutes.
- 7.10's browser runs against the gateway in its snapshot test mode, fed by the script from what the fake node was sent. No agent relays it.
- 7.9's "two at once" is six at once, three by each of two people, sent straight to the API with no dry run. The fair queue allows four waiting turns per actor, so all six wait in it.

**Shortcuts.**

- The due is computed from `ends` and the lifetime constant. If a later release changes the lifetime, a sign-in made before that has its due in the wrong place. The view uses `made`, so its code then drops at the sessions' next resend, up to 5 s late. **New: for the owner to overturn. Code.**
- F1 scans every sign-in in the store in the turn. A person holds at most 64 live ones, and their ended ones are deleted at their next admit.

**Pins.** Neither moved.

- `debug seed --check`: `ok sha256:8b24b768f5f32fbe8e37fb700daf4b1f733f3fd77dcfc3738eef5cf731591f20` before and after.
- `debug protocol --check`: `ok sha256:86e44a6b934af2d57b17b0c5d15e5e30dd493bf2efb7ca669bc310a0ed71a85a` before and after.

**Results.** Each command runs from `experiments/first-build`.

- `NEXTGEN=bin/nextgen bash scripts/first-admit.sh`: 7.1 to 7.8 as before, then:

  ```text
  PASS 7.9 a code a live sign-in holds is refused a second admit, and of two at once one commits
  PASS 7.10 five minutes after the admit the node is sent the sign-in without its code
  PASS 7.11 a tenant admin's plan of a members route names no person above the tenant and counts them
  first-admit: every step passed
  ```

  Measured once, on a laptop shared with other runs:
  - Six admits of one code at once committed one, and refused five with P0408.
  - The fake node was sent the sign-in without its code 13 ms after the code's end (6 ms in an earlier run). The sessions' own resend would take up to 5 s.
  - The browser admitted before still got 200 at the route afterwards, and the app was told `owner`.
  - The tenant admin's plan read `today 3: carol and 2 people with a grant above this tenant`. The owner's plan read `today 3: carol, owner, rdr`.
- From `experiments/first-build` with NEXTGEN unset, `scripts/precheck.sh scripts/first-admit.sh`: `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` prints nothing.
- **Breaks.** Each was built into a scratch binary and run as `FIRST_ADMIT_SKIP_CP=1 NEXTGEN=BINARY bash scripts/first-admit.sh`. The source was then restored and compared byte for byte.
  - **Main claim: the F1 check off.** 7.1 to 7.8 pass, and 7.9 fails because the reader's admit of the owner's code commits: `[rdr] nextgen sign-in admit NT… --yes exited 0, want 2: … admitted: sign-in si-… for rdr, … 1 live`.
  - **F3, the view sending the code for the sign-in's whole life:** 7.9 passes, and 7.10 fails: `sign-in …, made …: timed out in what fake-b was last sent, 16 s on`.
  - **F2, every member named to every token:** 7.9 and 7.10 pass, and 7.11 fails. The tenant admin's plan read `today 3: carol, owner, rdr`.
  - The due was not broken on its own. Without it the code still drops at the sessions' resend, up to 5 s after the code's end, so 7.10's bound of a second would catch its absence in most runs but not in every run.

**Limits.**

- The gateway ran in its snapshot test mode. A real agent relaying an assignment with an empty code to a gateway was not run.
- `members` still does not tell people apart by tenant at the gateway: decision 5's limit stands. F2 only hides names in the plan.

**Not verified.**

- A real five minutes.
- The code dropping for a sign-in shortened by `--test-lifetime`, which rests on the 5 s resend.
- A held code refused after its five minutes while its sign-in is live (read in the code only).
- F2 with a token whose line is between the root and the route's tenant (the "above tenant LINE" wording), with nobody to name, or with more than 16 names to show.
- Whether any read other than plan (`get` of a route, `explain`) shows members' names to a token below the root. Not looked for.
- A store holding two live sign-ins with one code from before this change.
- The race shows one run of six admits. That one commits rests on admission's one turn at a time, read in `internal/fairq`.

**Assumptions for the owner.** Each is marked new above:

- P0408 is used for a held code.
- The code check comes before the cap.
- A held code stays refused after its five minutes.
- The due is computed from `ends`.
- The test hook `NEXTGEN_TEST_SIGN_IN_CODE_FOR` is added.
- F2's rule for whom a plan names, and its words.

**Sentences for the ADRs and `CONTEXT.md`.**

- ADR 0025: "A code admits one browser once: admit refuses a code that a live sign-in holds. A gateway is sent a sign-in's code for five minutes after its admit, and the sign-in without its code after that, so a browser that took its ticket keeps its route until the sign-in's end, and a guessed code can match only a sign-in admitted in the last five minutes. To a token below the root, the plan of a members route names only the members whose grants are at or below what the token reads, and counts the rest."
- CONTEXT.md, **Sign-in**, add: "Its code is sent to gateways for five minutes after its admit, and no other live sign-in holds the same code."
- CONTEXT.md, **Admit**, add: "A code a live sign-in holds is not admitted again."

**Invariants the slice shows.**

- Of the sign-ins admitted from now on, at most one live sign-in holds a code (7.9, and the F1 break).
- A refused admit writes nothing (7.9: the index does not move).
- A node is sent a sign-in's code only for five minutes after its admit, and the sign-in until its end (7.10).
- A plan shown to a token below the root names no person whose every grant that makes them a member is above that token's line (7.11).

**The feature-table sentence.** A code admits one browser once and is sent to gateways only for five minutes after its admit, and a browser already admitted keeps its route until its sign-in ends. A tenant admin's plan of a members route names nobody above the tenant, and counts them.

## Build log: plan1, the lines the join found wrong

This slice fixes the two plan lines the join found wrong, both in files the join did not hold, and removes the sentences on the page that worked round them. It is built on `530b0c9`, release 10. No kind, seed, release or protocol file changed, and no controller was added or changed, so no pin moved.

**Built.**

- **The route's lines name the sign-in host** (`internal/derive/routes.go`, `ClusterRouteLines`, called from `internal/admission/routes.go`). The case is a route under the cluster's own domain whose `who` is `members` or `signed-in`, through a gateway that has a sign-in host. For such a route:
  - The curl line resolves both names: `curl --cacert root.pem --resolve page.home.internal:443:ADDRESS --resolve sign-in.home.internal:443:ADDRESS https://page.home.internal/`.
  - The hosts line holds both: `ADDRESS page.home.internal sign-in.home.internal`.
  - One more line, between them, says: ``a page load is sent to the sign-in host sign-in.home.internal, which shows a code, and `nextgen sign-in admit CODE` admits that browser; the curl line is not a page load, and gets 401 until -H 'Accept: text/html', a cookie file (-b FILE -c FILE) and -L are added``.

  A public route's lines are unchanged.
- **No record line under the cluster's own domain** (`recordLine`). A route under a domain with `certificates: cluster` no longer prints `record: none written; ... DNS must already answer`. That line contradicted `no DNS holds NAME`.
- **`scripts/first-cert.sh`.**
  - 5.2 now also asserts that the public route's plan prints no record line and no sign-in line.
  - A new step, 5.9, gives gateway `home` the sign-in host `sign-in.home.internal`. It then plans, and does not apply, a members route `club.home.internal` and a public route `open.home.internal`. It asserts each route's curl line and hosts line word for word, and the members route's page-load line. Neither plan may print a record line.
- **`scripts/first-join.sh`** builds no `--resolve` of its own now. Every request is made from what apply printed:
  - The stranger's fetch and the removed person's fetch are the curl line, with their own options before its URL.
  - The page's line (J.3, J.4, J.5) is the curl line with `-s`, `-H 'Accept: text/html'`, a cookie file and `-L`, as the plan's new line says.
  - Each browser-like page load (`hop.sh`, J.2 and J.4) finds names by the hosts line alone. It has one `--resolve` for each name on the line, at the line's address, as a device with that hosts file would. `hop.sh` is now written after J.1, once the lines are known.
- **`docs/getting-started.md`.**
  - The bullet for the wrong record line is gone, and the bullets list the new line.
  - Step 4's command is the curl line as printed now, with the second `--resolve`.
  - The removed person's fetch in step 6 is that line with `-b second.txt`.
  - Step 5 no longer says the sign-in host needs a `--resolve` by hand; it says to add what the plan says to add. Its commands are unchanged.
  - "In a browser" no longer says the plan's hosts line is wrong.
  - The measured rows are as they were.

**Differences from the plan, and why.**

- **A `signed-in` route under an identity provider names the sign-in host too.** The browser goes to the provider and comes back to the sign-in host's callback, so the curl line and the hosts line name the sign-in host. Its extra line reads `a page load is sent to identity provider P, and comes back through the sign-in host SIH`. The brief named only the built-in sign-in, but without this the hosts line is wrong in the same way. No script plans such a route under the cluster's own domain. **New: for the owner to overturn. Design.**
- **The extra line says how to make a page load.** It says the curl line is not a page load, and names what turns it into one. Without that, a reader of the plan cannot get from the printed curl line to the sign-in. **New: for the owner to overturn. Design.**
- **The curl line stays one plain request.** For a members route it gets 401, as step 4 shows. It was not made the page-load command, because a plain request still works for a public route, and the page's stranger step uses it as printed. **New: for the owner to overturn. Design.**
- **The no-DNS line names only the route's host.** `no DNS holds page.home.internal` does not name the sign-in host, though no DNS holds it either. **New: for the owner to overturn. Design.**
- **The new step is 5.9.** In `first-cert.sh` it comes after the 5.8 gap, and it runs on the restored control plane that 5.6 leaves. **New: for the owner to overturn. Code.**
- **In `first-join.sh`, page loads resolve by the hosts line.** The other fetches resolve by the curl line. The hosts line is the one a person with a browser uses, and only a page load reaches the sign-in host. **New: for the owner to overturn. Code.**

**Shortcuts.** None.

**Pins.** None moved.

**Results.** Each command runs from `experiments/first-build`.

- `NEXTGEN=BIN bash scripts/first-cert.sh`, with BIN built from this tree. It passed 5.1 to 5.7, R0704, and:

  ```text
  PASS 5.9 a members route's plan prints a curl line and a hosts line that name the sign-in host, and what a page load meets there; a public route's lines are as before
  ```

- `FIRST_SSH=... bash scripts/first-join.sh --bundle BUNDLE --work DIR`, on a freshly made machine, with the bundle built from this tree:

  ```text
  PASS J.1 after one install, the page of decision 12 (2 objects, 7 lines, no who) applied with one command ends converged
  PASS J.2 a request for the page with no cookie is redirected to the code page and a request that is not a page load gets 401
  PASS J.3 after nextgen sign-in admit CODE with the installed credential, the same cookie file gets the page, over HTTPS checked against nextgen authority root
  PASS J.4 a second person's token is added, they admit a second cookie file, their token is removed, and their cookie file gets 401 while the first still gets the page
  PASS J.5 after a reboot the first cookie file gets the page with no command but the fetch
  PASS J.6 remove --purge leaves the machine as the list taken before install
  PASS first-join: slices 3 to 8 hold together on this machine
  ```

  - The plan printed the curl line `curl --cacert root.pem --resolve page.home.internal:443:ADDRESS --resolve sign-in.home.internal:443:ADDRESS https://page.home.internal/` and the hosts line `ADDRESS page.home.internal sign-in.home.internal`. The apply output had no record line.
  - Measured once: install took 16.2 s. The removed person's cookie got 401 0.8 s after `token remove`. After the reboot, the page answered 12 s from the reboot command, at 9.2 s of the machine's uptime.
- **The pre-checks.** From `experiments/first-build` with NEXTGEN unset, `scripts/precheck.sh scripts/first-cert.sh` and `scripts/precheck.sh scripts/first-join.sh` each printed `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` prints nothing. `shellcheck` is clean on `first-join.sh`. On `first-cert.sh` it gives one info note, SC2012, on a line this slice did not change.
- **The break.** The sign-in host was left out of the hosts line by removing the line `names += " " + signInHost`, and a bundle was built from that tree. On a freshly made machine:

  ```text
  PASS J.1 ...
    the hosts line: ADDRESS page.home.internal
  FAIL J.2 authority root exit 0; not a page load: 401, Location ''; hops: hop 0: 302 https://page.home.internal/ (sets: __Host-nextgen-sign-in-start ) curl: (6) Could not resolve host: sign-in.home.internal hop 1: curl failed for https://sign-in.home.internal/.nextgen/sign-in/code ; code ''
  ```

  J.3 to J.5 then failed for want of a code; J.6 passed. With the same break, `first-cert.sh` failed 5.9: `the members route's hosts line is "127.0.0.1 club.home.internal"`. The line was restored before the passing runs above.
- **The record line's break.** With `recordLine` as it was, `first-cert.sh` failed 5.2: `the plan of a route under the cluster's own domain prints a record line: record: none written; domain home has no records half, so DNS must already answer page.home.internal with 127.0.0.1 ...`. Restored.

**Limits.**

- No browser and no hosts file were used. The hosts line's names were turned into `--resolve` options, which do for curl what a hosts file does for a browser.
- Nothing plans or runs the identity-provider form of the extra line.
- The IPv6 form of the lines (`[ADDRESS]` in `--resolve`) was not run.
- The page was not walked again, by the builder or a fresh agent. Step 4 and the removed person's fetch now carry the address twice, so `measure.sh` may count copied values differently.
- Not run on arm64.

**Assumptions for the owner.** Each is marked new above:
- the provider form names the sign-in host too;
- the extra line says how to make the curl line a page load;
- the curl line stays a plain request;
- the no-DNS line names only the route's host;
- the step is numbered 5.9;
- page loads in `first-join.sh` resolve by the hosts line.

**Sentences for the ADRs and `CONTEXT.md`.**

- ADR 0025: "The plan of a route under the cluster's own domain that signs people in prints a curl line and a hosts line naming the gateway's sign-in host as well as the route's host, since a browser is sent there. It prints no DNS record line, since no DNS holds those names."

**Invariants the step proves.**

- A browser that finds names only through the printed hosts line can be signed in and reach a members page (J.2 to J.5).
- The plan of a route under the cluster's own domain never prints a DNS record line (5.2, 5.9, J.1).
- A public route's curl line and hosts line name only its own host (5.2, 5.9).

**The feature-table sentence.** Under the cluster's own domain, the curl line and the hosts line that plan prints for a members route name the sign-in host, and they are enough to sign in and reach the page as printed. This was shown on a real machine with curl, with no browser yet.

## Build log: slice 9, the whole path walked by a fresh agent

Run by the supervisor with `scripts/first/measure.sh`, twice, each on a machine made for the run, each by a fresh agent given the brief's words and the work folder only.

- **Walk 1** (commit 093f92982b7a): stopped at step 5. With no terminal, `apply` printed no plan and did not wait, so the `curl` line that steps 4 to 7 use never appeared, and `sign-in admit` asked `admit? [y/N]` with nothing to answer it. The page did not say what to type there. `measure.sh --check --by agent`: PASS 1.1, 1.3, 1.4, 1.5, 1.6; FAIL 1.2. Row: 9 steps, 2 files, 2 copied, 0 retries, 2 guesses, 0:32.
- **The page was changed**, three sentences and no code: `apply --wait` and `admit --yes` where there is no terminal.
- **Walk 2** (commit 6f498719416f): reached the last step. PASS 1.1 to 1.6, 1.2 included; the page at 8.81 s from the kernel's start after the reboot. Row: 21 steps, 2 files, 9 copied, 1 retry, 4 guesses, 1:18, install 0:18, reboot 0:31.
- **The plan's lines.** 9.1, 9.2, 9.4 and 9.5: the agent did each and the page answered as written. 9.3 and 9.6: the stranger's fetch and the removed person's fetch printed `sign-in required`. 9.9 was not part of the walk; `first-join.sh` J.6 shows it on the same kind of machine. **9.7 is not built:** the machine's outbound connections were not listed. **9.8, the row and what would bring it under:** minutes 1:18 against fifteen. Steps 21 against twelve: 12 reach the outcome, 8 are the second person, one is a `cat` the page did not ask for; the second person's section below the page's end marker gives twelve. Guesses 4 against zero: three are the no-terminal forms, which the scoring counts because the page gives them in prose; they go when `apply` plans and waits without a terminal and the page's command blocks are what a reader with no terminal types. Copied 9: the address into each `curl` line and two codes; a shell variable for the address would take seven of them.
- **Two wording changes after walk 2**, no command changed: `--yes` goes at the end of the command; wait a second after a token is removed.
- **Not done:** a browser; a person; a real hosts file; arm64; a third walk after the two wording changes.

## Build log: first10

This slice reshapes `docs/getting-started.md` so that a reader with no terminal reaches the outcome (a private page served, a stranger refused, the page back after a reboot) in at most twelve typed steps, with no guess. It changes no code: no Go file, no script, no seed, release or protocol file, so no pin moved. It is built on `febb4ab`, release 10.

**Built.** Only the page changed.

- **Every command is literal.** Each command a reader types is in a command block, in the form that works with a terminal and without one:
  - `sudo nextgen apply -f page.ts --wait`, with one sentence that apply waits in a terminal without it, and without it elsewhere prints no plan and returns at the commit;
  - `sudo nextgen sign-in admit CODE --yes`, with one sentence that without `--yes` admit asks `admit? [y/N]` first.

  The prose forms ("where there is no terminal, add ...") are gone.
- **The path is six numbered steps.** Make the cluster, host a page, save the cluster's root and where its names are, see that a stranger is refused, sign in, reboot and fetch again. The second person is a section after the path's end marker, headed as optional, with its commands as before plus `--yes`. Its removed person's fetch is now `sleep 1 && curl ...`, so the wait of a second is a command.
- **No fetch carries the address.** Step 3 is one command that writes two files:

  ```sh
  sudo nextgen authority root > root.pem && cat > page.curl <<EOF
  cacert = root.pem
  resolve = page.home.internal:443:$(sudo nextgen get gateway home --tenant root --field address)
  resolve = sign-in.home.internal:443:$(sudo nextgen get gateway home --tenant root --field address)
  EOF
  ```

  - `page.curl` holds the options of the curl line apply prints, as curl reads them with `-K`.
  - The address comes from the gateway install declared, through `get --field address`, the read install itself makes.
  - Every fetch is then `curl -K page.curl https://page.home.internal/`, or that with `-s`, the page-load header, the cookie file and `-L`.
  - A file, not a shell variable, carries the address, because a person's shell loses its variables at the reboot and the last fetch comes after it. `./m` keeps exports in a file, so a variable would have passed the measurement and failed a person.
- The paragraph that told the reader to put the address in place of `ADDRESS` is gone. The placeholders line names `CODE` only.
- **Smaller changes.**
  - The note at the top says the path was walked through the measurement, and that `first-join.sh` runs the same path with its own commands; it no longer says the commands were copied from `first-join.sh`, since `page.curl`, `--wait` and `--yes` are not its forms.
  - "When it did not work" names `apply ... --wait`. "Taking it away" lists `page.curl` among the files left.
  - One sentence in step 3 says the command was walked on IPv4 only, and that an IPv6 address needs square brackets in `page.curl`.
  - One sentence in the optional section says an admit run straight after `token add` can be refused with `A0101` and works when run again (see Results).
- **"Measured runs".** Every row is as recorded, and the builder's row is added. The reading paragraphs changed only where the page's shape did: step 7 became step 6, "the last row" became "the fourth row" and "the fifth and sixth rows", and one paragraph on the reshaped page and its row was added.

**Files.** `docs/getting-started.md`; this build log.

**Differences from the brief, and why.**

- **Step 3 is two commands joined by `&&`, with a heredoc.** With the root and `page.curl` as two steps the path is 13. Saving a step elsewhere did not work:
  - `tar ... && sudo ./nextgen/install` on one line would leave the page with no `sudo ./nextgen/install` command, so `score.py` would find no install step and the row's Install column would read 0. The scoring rules are not this slice's to change.
  - The `sleep 30` wait happens while the machine is down, so no command on the machine can stand in for it.
  - The stranger's fetch is one of the outcomes.

  **New: for the owner to overturn. Design.**
- **The curl options go in a file, `page.curl`.** The brief offered a shell variable as an example. A variable does not outlive the reboot in a person's terminal (above). **New: for the owner to overturn. Design.**
- **The sign-in code is still copied by hand.** It could be cut out of the fetch's output and passed to admit in one command, which would save a step. That would teach admitting whatever code a page shows, and decision 4 rests on the person reading the code from the browser they hold. **New: for the owner to overturn. Design.**
- **A sentence on `A0101` after `token add`.** It was seen once, on the rehearsal machine. `first-join.sh` waits for the new credential to read `status` before it admits for this reason. **New: for the owner to overturn. Design.**

**Shortcuts.** One walk, as the brief says. The optional section was run by hand over ssh, not through `./m`, so it is not scored.

**Pins.** None moved.

**Results.** Each command runs from `experiments/first-build`. The machine was made for the walk with `vm.sh create` (2 GiB, 2 CPUs, no data disk) under the lock.

- **A rehearsal, discarded.** On the first machine I typed one stray `./m --local true` partway through. `steps.tsv` recorded it, so that run cannot give a clean row, and I did not edit the log. I finished the page over plain ssh as a rehearsal:
  - step 3 wrote `page.curl` with the address in it;
  - the stranger got `sign-in required`, the code page showed a code, admit with `--yes` admitted it, and the page printed `hello`;
  - in the optional section, the second person's admit, run within a second of `token add` and a fetch, was refused: `error[A0101] second may not read in tenant root: it has no grant of the role admin on the root tenant`. On the same machine, with the token added again, it was admitted first time.

  The machine was then deleted and made again.
- **The builder's walk.** `FIRST_SSH=... scripts/first/measure.sh --bundle BUNDLE --work DIR`, with BUNDLE from `scripts/first/bundle.sh --arch amd64` on this tree. Then each of the page's twelve commands through `./m`, as written, with only the code put in. Then `scripts/first/measure.sh --check --work DIR --by builder`:

  ```text
  step 1 ... step 12: page (steps 3 and 5: page file)
  PASS 1.1 the bundle unpacks on the clean machine and its sums check (nextgen-10-linux-amd64.tar.gz, the one prepared)
  PASS 1.3 the script's own check: the cluster answers, the workload converged, the page is fetched from the node (it says "hello")
    the pull: -15.8 s from the apply's end to the instance's first start
  PASS 1.4 after a reboot the page is fetched again with no command but the fetch: at 11.61 s from the kernel's start (the instance started at 11.193624 s; firmware time not counted); 17 s from the reboot command, by this computer's clock
  PASS 1.5 the row is printed ...
  PASS 1.6 the parts this check does not make are named ...
  OPEN 1.2 needs the supervisor's agent: this run was walked by the builder, not a fresh agent (its last step reached: yes)
  ```

  The row:

  | Release | Commit | Walked by | Steps | Files | Copied | Retries | Guesses | Minutes | Install | Pull | Reboot | Thinking |
  |---|---|---|---|---|---|---|---|---|---|---|---|---|
  | 10 | febb4ab63d36 | the builder, not a fresh agent | 12 | 2 | 0 | 0 | 0 | 1:24 | 0:26 | 0:-15 | 0:31 | 0:12 |

  - Install took 26.4 s, of it the packages 22.8 s. The apply with `--wait` took 17.9 s, ending `converged`.
  - The commit is `febb4ab63d36` with no `+changes`, because `bundle.sh` marks a tree dirty only by what is under `experiments/first-build`. The page walked was this slice's, uncommitted.
  - After the walk, the page gained only prose: the IPv6 sentence, the `A0101` sentence and the measured paragraph. Its command blocks are identical to the walked copy's, checked with `diff`.
- **The optional section after the reboot.** On the walked machine, after `--check` had rebooted it, I ran its commands as written over plain ssh, with the code read out of the fetch. The token was added, the second browser got a code, the second credential admitted it, and the fetch printed `hello`. The token was removed, `sleep 1 && curl ...` printed `sign-in required`, and the owner's cookie file still printed `hello`.
- **The break.** With the heredoc's `EOF` quoted, the shell does not put the address in, and `page.curl` holds `$(sudo ...)` as text. On the walked machine, `curl -s -S -K broken.curl https://page.home.internal/` failed with `curl: (49) Couldn't parse CURLOPT_RESOLVE entry 'page.home.internal:443:$(sudo'`, exit 49. The real `page.curl` then still gave `sign-in required`, exit 0. Also, the walk's `steps.tsv`, scored against the page at `febb4ab` with `python3 -I scripts/first/score.py OLD_PAGE WORK`, gives `guesses 5`, `retries 2`, `last no`. The twelve commands are this page's and not the old one's.
- **The pre-check.** From the worktree with NEXTGEN and FIRST_SSH unset, `scripts/precheck.sh scripts/first/measure.sh --selftest` printed `PRECHECK PASS (logs removed)`. This slice has no script of its own, and the measurement's selftest is the nearest. `gofmt -l cmd internal` prints nothing.

**What would cut more, each a code change.**

- **A bundle that unpacks and installs in one command**, such as `sh nextgen-10-linux-amd64.run`. Saves one step (11). It needs `bundle.sh` changed, and `score.py`'s install rule, which finds the install by the command `sudo ./nextgen/install`.
- **A command that writes the curl options**, such as `nextgen authority root --curl page.curl`, writing the root and `page.curl` with the address in the printed line's form. Saves no step. Step 3 becomes one short command with no heredoc and no `$(...)`, and an IPv6 address gets its brackets.
- **`token add` that returns once the server has taken the token**, as `first-join.sh` waits for. Saves the retry the optional section may meet. That section is outside the count.
- **Apply waiting by default when its output is not a terminal.** Saves no step, since `--wait` is now on the page. It would make the page's command and a person's habit the same.
- **The code copy** goes only with a sign-in that needs no code typed, such as a passkey, which this release does not have.

**Limits.**

- Walked by the builder, not a fresh agent: 9.8's row is met here (12 steps, 0 guesses, 1:24), and is open for the supervisor's agent.
- **Copied 0 is the scoring's count.** It looks for addresses, UUIDs and values of 24 characters or more. The eight-character code is still copied by hand once, in step 5.
- Not run with an IPv6 address, on arm64, in a real terminal, or in a browser.
- The rehearsal's `A0101` was seen once and not chased. Whether it is the token's take-up or something else was not found.
- `curl` without `-s` (step 4) prints its progress meter when its output is not a terminal, as before. It is noise on standard error.

**Assumptions for the owner.** Each is marked new above:
- step 3 is one command with `&&` and a heredoc;
- the options go in a file;
- the code stays copied by hand;
- the `A0101` sentence.

**Sentences for the ADRs and `CONTEXT.md`.** None. The page's shape is not a decision of the design.

**Invariants the step proves.**

- The path's commands are exactly what a reader types: the builder's twelve steps all matched the page, with no guess and no retry.
- No fetch on the path carries a value copied from another command's output. The one value copied by hand is the sign-in code, by design.
- The path survives the reboot for a person as well as for `./m`: what the fetches need is in files in the home folder.

**The feature-table sentence.** The getting-started path is six numbered steps and twelve typed commands, each in a command block that works with and without a terminal, with the address carried in a file. The builder walked it on a fresh machine in 1:24 with no guess and no copied address. A fresh agent has not yet walked it.

## Build log: the reshaped page walked by a fresh agent

Run by the supervisor with `scripts/first/measure.sh`, on a machine made for the run, by a fresh agent given the same brief as slice 9's walks and the work folder only. Commit ce57a0d6aaf0, the page of "Build log: first10".

- The agent reached the page's last step and wrote no stuck file. `measure.sh --check --by agent`: PASS 1.1 to 1.6, 1.2 included; the page at 8.06 s from the kernel's start after the reboot.
- **Row: 12 steps, 2 files, 0 copied, 0 retries, 0 guesses, 1:25**, install 0:21, reboot 0:32. The plan's 9.8 (steps at most twelve, guesses zero, minutes at most fifteen) is met.
- One value was put in by hand, the sign-in code, which the scoring does not count as copied.
- Noted by the agent, not changed: step 4's fetch prints curl's progress meter; the `curl` line apply prints writes the root without `sudo` and step 3 with it.
- **Not done:** the optional section by a fresh agent; a browser; a person; arm64; IPv6. 9.7, the machine's outbound connections listed, is still not built.

## Build log: first11

This slice builds the one line of slice 9 that was not built, 9.7: the machine's outbound connections during a measured run, listed and judged. It changes `scripts/first/measure.sh` and adds `scripts/first/egress.py`. The five services the operating system reaches by itself were allowed after the walk, as a group of their own, by the supervisor's decision (below). No Go file, no seed, release or protocol file, so no pin moved. It is built on `a79cbf9`, release 10.

**Built.**

- **The recorder.** Once prepare has found the machine clean, it writes one systemd unit, `/etc/systemd/system/first-egress.service`, and enables and starts it. The unit runs the `tcpdump` that Ubuntu 24.04's cloud image already ships, on the `any` interface, and writes one capture file a boot, named by the boot's ID, in `/var/log/first-egress` (mode 700). It keeps every DNS and UDP packet, the first packet of each TCP connection (SYN without ACK, IPv4 and IPv6), and ICMP echo requests. It keeps no payload of a TCP connection, so the pull's blobs are not in it. The unit starts before `network-pre.target` at each boot, so connections after a reboot are recorded, the page's reboot and the measurement's own both.
- **What the recorder leaves.** While it runs: the unit, its enable link, the folder and a `tcpdump` process. It installs no package and touches no file install reads; install found nothing of it. Prepare's clean check now also refuses a machine that holds the unit or the folder, so a recorder left by an unfinished run is found. At `--check`, 1.7 reads the files, then disables and stops the unit and removes it and the folder, and checks that none is left.
- **1.7, the plan's 9.7.** `--check` reads the capture with `tcpdump -r` into `WORK/egress.txt`, and the facts it judges by into `WORK/egress-facts.txt`: the interfaces of the default routes, the resolver's addresses, the time servers timesyncd names, the DHCP lease's server and the hosts of the apt sources. `python3 -I egress.py WORK/egress.txt WORK/egress-facts.txt WORK/getting-started.md` then lists every connection sent out of an uplink, grouped by what it is and by name; the same command judges a saved run again:
  - a destination's name is the owner name in the last DNS answer, on any interface, that held its address before the connection, followed back through its CNAMEs to the name that was asked;
  - allowed: the distribution's package archive (a host of the machine's apt sources); the image registry of the page's image and its blob store (for `docker.io`, five names of Docker Hub's in `egress.py`); the machine's resolver (port 53 to a resolver address); its time source (port 123 to a timesyncd server); its DHCP server (port 67 to the lease's server); and, printed apart, the distribution's own services, reached by the operating system and not by the cluster: exactly `api.snapcraft.io`, `contracts.canonical.com`, `esm.ubuntu.com`, `livepatch.canonical.com` and `motd.ubuntu.com`, no pattern;
  - broadcast, multicast and link-local packets are counted apart and not judged;
  - anything else fails 1.7, named, an address with no name included.

  1.7 passes when every destination is in one of the groups. Its PASS line says what the cluster's install and pull reached, and how many services of its own the operating system reached, by name. It also fails when the current boot has no capture file (the recorder did not come back after a reboot) or when the recorder could not be removed. It runs after 1.4 and is in the default `FIRST_STEPS`.
- **The selftest** gains three lines: on a made-up capture, a connection to `example.com` reached by a CNAME fails named `example.com`; with it gone the archive and the resolver pass; and a connection to `api.snapcraft.io` then passes, counted as one service of the operating system's own.

**Files.** `scripts/first/measure.sh`, `scripts/first/egress.py` (new); two sentences and the builder's row in `docs/getting-started.md`, "Measured runs", where the paragraph on the fresh agent's row now says "the eighth row" for "the last row"; this build log.

**Differences from the brief, and why.**

- **The machine's DHCP server is allowed** beside its resolver and time source. The machine renews its lease from the subnet's gateway at each boot, port 67 to the server its lease names. It is the machine's own network, as the resolver is. **New: for the owner to overturn. Design.**
- **Docker Hub's blob store has a fifth name**, `production.cloudfront.docker.com`. The walk's blobs came from it; the list had `production.cloudflare.docker.com` only.
- **Ubuntu's own services are allowed, as a group of their own.** The brief's list named the archive, the registry, the resolver and the time source, and the walk's capture held five more names, none of them the cluster's. The builder did not widen the list. The supervisor decided to allow exactly those five, printed apart, with no wider pattern, so that a sixth still fails by name. **New, the supervisor's decision: for the owner to overturn. Design.**
- **The walk's 1.7 was judged again from its saved capture.** In the walk, 1.7 read and removed the recorder, and then judged with a registry and an uplink each read as a control character: two `\1` in `sed` had been written as a byte by the tool that edited the script. It printed `FAIL 1.7 ... the registry '\x01' is not one this check knows the names of`. Those lines are gone: `egress.py` now reads the facts file and the page itself, and 1.7 saves the facts in the work folder. The walk's facts were read again from the walked machine, unchanged since, and its `egress.txt` judged with the command 1.7 runs. The break's run ran 1.7 end to end on a fresh machine before the five services were allowed, and its saved capture was judged again after.

**Shortcuts.** One walk and one break, as the brief says. The judge's names come from the capture's DNS answers, not from the program that opened each connection; which program opened a connection is inferred from when it was opened, by the steps' times.

**Pins.** None moved.

**Results.** Each command runs from `experiments/first-build`. Each machine was made for its run with `vm.sh create` (2 GiB, 2 CPUs, no data disk) under the lock, and deleted after.

- **The walk.** `FIRST_SSH=... scripts/first/measure.sh --work DIR`, which built the bundle from this tree, started the recorder and copied the bundle. Then each of the page's twelve commands through `./m`, as written, the sign-in code put in by hand. Then `scripts/first/measure.sh --check --work DIR --by builder`:

  ```text
  PASS 1.1 the bundle unpacks on the clean machine and its sums check (nextgen-10-linux-amd64.tar.gz, the one prepared)
  PASS 1.3 the script's own check: the cluster answers, the workload converged, the page is fetched from the node (it says "hello")
    the pull: -15.6 s from the apply's end to the instance's first start
  PASS 1.4 after a reboot the page is fetched again with no command but the fetch: at 8.33 s from the kernel's start (the instance started at 7.655138 s; firmware time not counted); 11 s from the reboot command, by this computer's clock
    the recorder: 3 boot(s) recorded, the current boot's included: yes; it was active when read; removed from the machine: yes
  FAIL 1.7 the machine's outbound connections: fail: the registry '\x01' is not one this check knows the names of; ...
  PASS 1.5 ... PASS 1.6 ... OPEN 1.2 needs the supervisor's agent: this run was walked by the builder, not a fresh agent (its last step reached: yes)
  ```

  The row: `| 10 | a79cbf951899 | the builder, not a fresh agent | 12 | 2 | 0 | 0 | 0 | 1:13 | 0:19 | 0:-15 | 0:31 | 0:17 |`. Install took 18.6 s and the apply with `--wait` 17.6 s.
- **The walk's list**, judged as above with `egress.py` as it now stands, the resolver's and the DHCP server's private address left out here:

  ```text
  the distribution's package archive:
    archive.ubuntu.com: 3 connections, tcp 80, to 3 addresses
  the image registry and its blob store (docker.io):
    auth.docker.io: 1 connection, tcp 443, to 1 address
    production.cloudfront.docker.com: 1 connection, tcp 443, to 1 address
    registry-1.docker.io: 2 connections, tcp 443, to 2 addresses
  the machine's resolver:
    (the subnet's gateway): 46 connections, udp 53, to 1 address
  the machine's DHCP server:
    (the subnet's gateway): 1 connection, udp 67, to 1 address
  the distribution's own services, reached by the operating system and not by the cluster:
    api.snapcraft.io: 3 connections, tcp 443, to 2 addresses
    contracts.canonical.com: 1 connection, tcp 443, to 1 address
    esm.ubuntu.com: 1 connection, tcp 443, to 1 address
    livepatch.canonical.com: 1 connection, tcp 443, to 1 address
    motd.ubuntu.com: 1 connection, tcp 443, to 1 address
  connections 61; broadcast, multicast and link-local packets, not counted: 1
  ```

  With the walk's recorder found for the current boot and removed, as its run printed, 1.7's line is:

  ```text
  PASS 1.7 the machine reached no identity provider and wrote no DNS record, before or after a reboot: the cluster's install and pull reached only the package archive (archive.ubuntu.com) and the image registry and its blob store (auth.docker.io, production.cloudfront.docker.com, registry-1.docker.io); the operating system reached 5 services of its own (api.snapcraft.io, contracts.canonical.com, esm.ubuntu.com, livepatch.canonical.com, motd.ubuntu.com); and the rest went to the machine's own resolver and DHCP server (the plan's 9.7)
  ```

  By the steps' times: the archive and the four Canonical names within a second of each other, during install (step 2), while its apt ran (only this timing suggests the distribution's apt hooks open the four); the three Docker Hub names during the apply (step 4); the DHCP server and `api.snapcraft.io` within three seconds of each boot, the page's reboot and the measurement's. No connection was opened in steps 5 to 9 or 12, the fetches and the sign-in: they stay on the machine. No time-source packet was seen in this run; timesyncd had synchronised before the recorder started. A connection counts once for each source port, destination and port, so the two boots' DHCP renewals are one.
- **The break.** On a second machine made for it: `measure.sh --bundle BUNDLE --work DIR2`, then `./m 'tar -xzf nextgen-10-linux-amd64.tar.gz'` and `./m 'curl -s -o /dev/null https://example.com'`, then `FIRST_STEPS=1.7 measure.sh --check --work DIR2 --by builder`:

  ```text
    the recorder: 1 boot(s) recorded, the current boot's included: yes; it was active when read; removed from the machine: yes
    the machine's resolver:
      (the subnet's gateway): 68 connections, udp 53, to 1 address
    the machine's time source:
      (the subnet's gateway): 3 connections, udp 123, to 1 address
    not allowed:
      api.snapcraft.io: 4 connections, tcp 443, to 3 addresses
      example.com: 1 connection, tcp 443, to 1 address
  FAIL 1.7 the machine's outbound connections: fail: api.snapcraft.io (4), example.com (1); the current boot recorded: yes; the recorder removed: yes
  ```

  That was before the five services were allowed. Its saved capture judged again with `egress.py` as it now stands puts `api.snapcraft.io` in the distribution's group and ends `verdict fail: example.com (1)`: `example.com` is named, and only it. `api.snapcraft.io` is there with no install and no reboot: snapd reaches it in a machine's first minutes, as at every boot. Afterwards the unit, its enable link, the folder and the process were all gone from the machine.
- **The pre-check.** From the worktree with NEXTGEN and FIRST_SSH unset, `scripts/precheck.sh scripts/first/measure.sh --selftest` printed `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` prints nothing.

**What the owner may choose instead.**

- **Stop the five rather than allow them**: have install's apt skip the distribution's hooks for its own run, if the four come from them (not checked), or measure on an image without snapd and the Pro client. The page asks for Ubuntu 24.04, whose cloud image has both.
- **A sixth service of the distribution's** fails 1.7 by name until it is added to `DISTRIBUTION` in `egress.py`, on purpose.

**Limits.**

- The name is the last DNS answer that held the address. An address two names share, with the second asked between the first's answer and its connection, is given the second's name. A program that resolves without the machine's resolver, or connects to a literal address, shows as an address with no name, which fails.
- IPv6 was not exercised: the machines had no IPv6 default route. The IPv6 SYN filter assumes no extension header.
- Not recorded: the copy of the bundle, which comes in over ssh before the recorder's file is read, and any connection after 1.7 has read the files.
- The page's commands and its other prose are unchanged.

**Assumptions for the owner.** Each is marked new above: the DHCP server is allowed; the five services of the distribution's are allowed as a group of their own, the supervisor's decision.

**Sentences for the ADRs and `CONTEXT.md`.** None. Which services a stock Ubuntu machine reaches is not a decision of the design. The page's "What you do not need" (an account anywhere, a DNS credential, an identity provider) holds: none of the five is an account the reader holds, an identity provider or a DNS service.

**Invariants the step proves.**

- The path's fetches and its sign-in open no connection off the machine: no identity provider is reached and no DNS record is written.
- The cluster's own outbound connections in the walk are the archive, during install, and Docker Hub, during the pull.
- The recorder survives a reboot and leaves nothing on the machine after `--check`.

**The feature-table sentence.** The measurement records every outbound connection of a run, across its reboots, and lists them by name. On Ubuntu 24.04 the cluster's install and pull reached only Ubuntu's archive and Docker Hub, and no identity provider or DNS service; the operating system reached five services of its own, listed apart, and 9.7 passes.
