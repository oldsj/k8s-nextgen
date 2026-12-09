# Home trial: from the first build to a class 3 app beside the existing cluster

This plan takes the first build from stage 4 to a real household web app on one trial machine, beside the existing cluster. The app has a Postgres database and signs users in. The owner set this target: workload class 3 below.

The home cluster's details stay private and appear here only as classes. The machines are the laptop, the Hyper-V host and **the trial VM**. The existing cluster is **production**.

**The trial borrows nothing from production's edge.** It is reached through this project's own built-in gateway, at names of its own, with publicly trusted certificates. The only thing it uses from production is the owner's OIDC provider, for sign-in at the gateway (ADR 0025).

The scripts stay the tests. Decisions 1, 2, 13 and 18 are decided. In decision 3 the owner has ruled out the cluster's own authority as the default for routes; the rest of it is recommended. The others are recommendations, and the slices assume them.

**Where stage 4 stands.** Built and committed: protocol 2, node identity, node removal, the agent and the call rules. The full `scripts/stage4.sh` has not yet passed end to end in the VM, and level 0 waits for it.

The workload classes, from the owner's cluster:
1. Static or near-static family pages, with no state.
2. Stateless proxies to things outside the cluster.
3. Web apps with Postgres. They sign users in through an OIDC provider that runs in production.
4. Media servers and downloaders on NFS. Some need a GPU.
5. UDP and raw-TCP game servers. Each keeps a world on a block volume and wakes when a player joins.
6. Platform pieces: a registry, build caches, CI runners, image builds and an agent runtime.
7. Home automation. It needs an address of its own on a second network, and reaches its radios over the network.

## Principle 6: like Caddy, for a cluster

The owner confirmed this direction, and it becomes design.md's sixth principle (decision 18):
- **Safe defaults, unasked.** A route that names a hostname and a workload serves HTTPS, with no certificate setting at all. Port 80 redirects.
- **One binary, and one command** from a declaration to something that serves.
- **Short declarations.** A declaration is short because the kind's defaults fill the rest, and the plan shows every value they filled. Principle 3 still rules out shorthand syntax.
- **No compiled-in plugins.** Nobody builds their own binary to add a DNS provider.
- **The test, at level 1.** The static page and its route are 5 lines. The cluster's one-time setup is about 5 lines plus one `nextgen secret set`.

## What home use needs that stage 4 lacks

Ranked by how soon a real household service hits it.

| # | Need | Level | What the design says | The smallest version here | What it cuts | Stopgap? |
|---|---|---|---|---|---|---|
| 1 | A way in from the LAN, with TLS and a name | 1 | Routes are objects. The built-in class is a Go proxy. Public certificates come from ACME (ADRs 0025, 0026) | The built-in gateway on the node's address, with HTTP routes by host. One ACME wildcard for the cluster's domain, by DNS-01. One wildcard record in the LAN resolver | Sign-in, raw TCP and UDP, wake, `where: internet`, HTTP/3, other gateway classes | No |
| 2 | Secrets, the core | 1 | The store never holds a value. A default provider ships. The root key is sealed to each machine | A `secret` kind, an encrypted file provider and `secret set`. The control plane reads values for the DNS credential and keys | Delivery to workloads (level 2), sealing, rotation | The key file |
| 3 | Restart after a reboot | 1 | On a self-managed node systemd is packaging only: units start the binary, and the agent asks nothing else of it | Units with `KillMode=process`, so stopping the agent leaves supervisors running. A new boot ID drops every execution and places new ones | Nothing | No |
| 4 | Logs | 1 | Collection without agents, a recent window, export | The supervisor rotates the log at a cap. Root reads it on the node | Reading through the API, and export | Yes |
| 5 | IPv4-only listeners | 1 | ADR 0023 option A: refused, with a diagnosis | Choose images that listen on `::` | Software that cannot | No: it is the ADR |
| 6 | Data on the node | 2 | Three classes. Pinned is a thick LV (ADR 0006) | A `volume` kind with `pinned` only: a thick LV, mounted on the node and passed into the sandbox | Portable, Shared, snapshots | No |
| 7 | Restart after a power cut | 2 | The store rebuilds after an unclean stop | Volumes are mounted before anything starts. A hard power-off is tested | Nothing | No |
| 8 | Secrets for workloads | 2 | Files in memory. Environment variables are flagged | tmpfs files over loopback, plus a pull auth file | Issued credentials | No |
| 9 | Sign-in | 2 | Built into the gateway. Passkeys, or an external OIDC provider (ADR 0025) | `signed-in` against the owner's provider. The identity goes to the app in headers | Passkeys, recovery, and `members` (optional) | No |
| 10 | Outbound, and names | 2 | Declared per workload, behind node SNAT, filtered by name | An `outside` field, forwarding for the pool, masquerade, allow sets, and a resolver for declared names | UDP, IPv6 egress | No |
| 11 | Backups | 2 | Three outputs, an external target, a restore that has been demonstrated | Dumps from a workload. A host timer copies the control plane. Both are rehearsed | Incremental backup past the kept log; in-place restore | The timer and the loop |
| 12 | Upgrade without a wipe | 2 | Expand, finalize, contract (ADR 0020) | Freeze format 2, allow only compatible seed changes, finalize at start | Contract, several members | No: ADR 0020 with one member |
| 13 | Private registry pulls | 2, if needed | Credentials are secrets | `--authfile` written from a secret into memory | Nothing | No |
| 14 | Config files | Later | Files are part of the workload | Pick apps configured by environment and secret files | All config files | Deferred |
| 15 | More than one instance or node | Never, in this plan | Replicas, the mesh, several members | One VM holds the control plane and the agent | Everything | Not applicable |

## The built-in gateway: the smallest true subset

**It is the built-in class under construction, not a partial class.**
- A route that needs an ability this release has not built is refused at plan time. The diagnosis names the ability. Nothing is ever served with less than it declares.
- This is how the isolation field has one working value.
- ADR 0026's "fully or not at all" binds providers. The built-in class is the reference.

**What it builds, and when.**
- **Level 1.**
  - Routes are objects that name a host, a workload and a port.
  - `who` and `where` keep the design's defaults, `members` and `private`, and the plan shows both. `who: public` is served.
  - `where: private` is served only on the gateway's private address.
  - The built-in class. A route names a gateway, or gets its tenant's default.
  - Publicly trusted certificates, handled unasked.
- **Level 2.**
  - `signed-in`, through the identity provider interface with the owner's OIDC provider. Sign-in is built into the gateway.
  - Optionally, `members`.

**What waits.**
- Passkeys, the user list, and account recovery.
- `where: internet`, and the Cloud L4, Managed L7 and Tunnel classes.
- Raw TCP and UDP routes, ports and port ranges.
- Holding a connection while a workload wakes, and traffic shifting in rollouts.
- HTTP/3 and path routing.
- A tenant's policy that forbids values.
- The per-tenant L7 proxy between workloads (ADR 0023, part 3).

**Its address.**
- A `gateway` object names its node and an address on that node. On the trial, that is the node's own LAN address. The agent refuses an address the node does not hold.
- It listens on 443, and on 80 only to redirect.
- The control-plane API stays on loopback, and ssh is unchanged.
- A dedicated or announced address waits.

**Names on the LAN.**
- The cluster's domain is a sub-zone of a domain the owner controls, used only for the cluster (decision 3).
- The owner adds one wildcard record for it to the LAN resolver, pointing at the trial's address. New routes then need no resolver change.
- Public DNS holds only the challenge records. No address is published.

**Certificates: publicly trusted by default** (decision 3).
- **Configured once.** A `certificate_provider` object holds the domain, the DNS method and a reference to the credential secret. Every route under that domain then gets a certificate unasked.
- **One wildcard** for `*.<domain>` (decision 4). Private hostnames stay out of the public certificate logs, and a new route needs no new order. A route host one label deeper is refused, because the wildcard does not cover it.
- **No provider covers the host: refused at plan time.** I agree with the coordinator's lean. The diagnosis names the fix: put a `certificate_provider` for the domain and set its credential. The cluster's authority is an explicit choice per route, and it comes with the authority, which this plan does not need.
  - One addition: a covered route whose first certificate is still being issued applies, and the plan says "waiting for the certificate". The host is not served over plain HTTP meanwhile.
  - If issuance or renewal fails, the provider object carries a diagnosis with the days left.
- **ACME runs in the control plane** (decision 5).
  - A certificate controller does DNS-01 there, with the account key and the certificate key kept as secrets in the provider.
  - The certificate is recorded in the store. Its key reaches the gateway's node over the node protocol, on loopback in the trial.
  - The DNS credential never leaves the control-plane machine.
  - Renewal happens at two thirds of the certificate's life.
- **The credential is a secret, so level 1 takes C3's core.** The `secret` kind, the default provider and `nextgen secret set` move into level 1, before ACME. Delivery to workloads stays in level 2.
  - The stand-in would be a root-only file read by the controller. It is not recommended. It is a throwaway path outside the secrets model, with no versions or history and no place in backups, and it departs from the design's secrets.
- **Writing the challenge record, with no compiled-in plugins** (decision 6). A short list of DNS methods ships in the binary:
  - RFC 2136 updates with TSIG, a standard;
  - the API of the provider that hosts the owner's domain, if it lacks RFC 2136.
  - A domain at another provider delegates `_acme-challenge` with a CNAME to a zone that one of these serves.
  - The credential is limited to the challenge records.
- **The cluster's own authority** still serves internal channels, such as node protocol TLS later. The trial does not need it: everything runs on one machine, over loopback.

**Sign-in at the gateway** (level 2, C4).
- An `identity_provider` object holds:
  - the issuer;
  - a client ID;
  - a secret reference for the client secret;
  - a CA bundle, needed only if the provider's certificate is not public.
- **The gateway is the OIDC client.**
  - It uses the authorization code flow with PKCE, at one sign-in name under the domain, registered once at the provider.
  - After sign-in it sets a host-only cookie on the route's host.
- **`signed-in`** admits any user the provider signs in. The owner's provider already limits who has an account.
- **Reaching the provider.** The gateway reaches it at its LAN name, through production's own gateway, as any LAN client does. Instances need no outbound for sign-in.
- **The identity reaches the app in headers the gateway sets,** after it removes any the client sent (decision 9).
  - The app trusts the headers only from the gateway's source address.
  - The node's source check stops other instances from forging that address (ADR 0023, part 4).

**Go's standard library first, or Caddy now** (decision 7).
- **The standard library first.**
  - The gateway uses `net/http`, its reverse proxy and `crypto/tls`. That gives HTTP/1.1, HTTP/2 and WebSocket upgrades.
  - The controller uses `golang.org/x/crypto/acme`, checked against its documentation in the slice.
  - It adds one `x/` module and no plugin system.
  - Cost:
    - no HTTP/3;
    - the DNS methods are this project's code;
    - design.md's sentence about embedding Caddy changes;
    - if Caddy comes later, the proxy core is replaced, though routes and kinds stay.
- **Caddy now.**
  - Its reverse proxy, automatic HTTPS, ACME and HTTP/3 come at once.
  - Cost:
    - a large dependency tree;
    - DNS providers are its compiled-in modules, against principle 6;
    - it has a process-wide configuration and an admin endpoint, which have to be driven and switched off;
    - ACME would run in every proxy, holding the DNS credential on every gateway node;
    - sign-in would be a Caddy module written to its interfaces.
- **Recommended: the standard library first.** Revisit when HTTP/3 or the per-tenant L7 proxy is built.

**Where it runs.**
- `nextgen gateway` is a mode of the same binary, in its own unit. It runs as an unprivileged user that may bind 443 and 80.
- The agent hands it routes, certificates and keys over a local socket. An agent restart drops none of its connections.
- An nft output rule lets the gateway's user reach only the instance addresses and ports that routes name.

**Later, for game servers: raw TCP and UDP routes with port ranges.** These are what such routes would add. They are not designed here.
- Workload ports with protocol `udp`, and ranges of ports.
- Routes that name a port or range on the gateway's addresses. A range takes the whole range (ADR 0025).
- An L4 path in the gateway: TCP relayed; UDP relayed per flow with idle timeouts. It goes from outside IPv4 to the instance's IPv6, which nftables cannot translate (ADR 0023, Open).
- `where: internet`: an internet address for the gateway, and the router's port forward to it.
- `who: public`, since sign-in cannot apply to raw UDP.
- The hold for a first UDP datagram while a world wakes, which is open (ADR 0023).

## The trial VM: size, disks and sleep

Decision 1 is decided: a new `nextgen-` VM on the Hyper-V host. Facts about the host:
- about 7 GiB of memory free;
- about 280 GiB of local disk free;
- two other VMs, both off;
- its owner plans for it to sleep when idle. Today nothing sleeps.

**Memory, in estimates.** Measure at level 0 and at C6 with `memory.peak`.
- The VM's system: about 0.4 GiB.
- Server, agent and gateway: about 0.3 GiB. The store's 512 MB figure is for 5 to 20 nodes.
- The page: 64 MiB.
- Postgres: a limit of 0.75 to 1 GiB.
- The app: 0.25 to 0.5 GiB.
- The dump workload: about 0.1 GiB.
- The weekly restore test's scratch Postgres: 0.5 to 0.75 GiB.

**What each size allows.**
- **3 GiB:** levels 0 and 1 with room. Level 2 only with tight limits: Postgres at 768 MiB, the app at 256 MiB, the restore test at 512 MiB. That leaves little page cache.
- **4 GiB:** level 2 with Postgres at 1 GiB, the app at 512 MiB, and the restore test running beside them.
- **Recommended:**
  - Static memory: 3 GiB for levels 0 and 1, raised to 4 GiB, with the VM off, before C6.
  - 2 vCPUs with a cap.
  - At 4 GiB about 3 GiB stays free on the host. Check the off VMs' memory before starting either of them.
- **Disks.**
  - Two fixed-size virtual disks on the host's local disk: 20 GiB for the system and the store, 40 GiB for the volume group.
  - That is 60 of the 280 GiB. Nothing goes on the NAS.

**Sleep.** First check, on that host, what a sleep does to a running VM: it may pause it, save it, or block the sleep.
- **Level 0:** no effect. A run cut short by a sleep is run again.
- **Level 1:** the page is down while the host sleeps.
  - Nothing on the LAN can wake the host through the trial, because its gateway sleeps with it.
  - On waking, the clock jumps. The store and the agent treat it as a pause (stage 2's run clock).
  - Certificates are renewed at two thirds of their life, so a short sleep does not let one expire.
- **Level 2:** a household app cannot live on a host that sleeps when idle.
  - Either the host stays awake while a household app runs there, or the trial moves to an always-on machine. The move is the restore drill.
  - A dump missed during a sleep trips the age alert.
  - Power lost during a sleep is a power cut (C2).
  - A waker outside the host is not designed here.

## Level 0: stage 4 on the trial VM

**What runs: nothing a household can use.**
- No way in from the LAN, no way out, and no names.
- No data that survives.
- An IPv4-only listener is never ready.
- Nothing restarts after a reboot.
- The next release wipes the store.

**What it proves.** Stage 4's runtime works on the trial's hypervisor, and the trial cannot reach production.

**Demonstration.** On the trial VM:
1. `scripts/stage4.sh` passes.
2. `scripts/home-fence.sh` passes, and prints fsync p50 and p99 on the store's disk.

**Slices: 2** (slices 1 and 2). Gates:
- `scripts/stage4.sh` passes end to end in the laptop's VM. It does not yet.
- The trial VM exists.
- The router has rules for the trial's VLAN, as described under Safety. Only the owner can make these.

## Level 1: a static page through the built-in gateway

**What runs:** class 1. A page in an image that listens on `::` is reached from the LAN at `https://page.<the cluster's domain>`. Its certificate is publicly trusted: no warning, and no root to install. It survives a reboot.

**The declaration, as the test of principle 6:**

```json
{"changes": [
  {"op": "put", "kind": "workload", "name": "page", "fields": {
    "image": "<registry>/<page image>:<tag>", "ports": [{"port": 8080}]}},
  {"op": "put", "kind": "route", "name": "page", "fields": {
    "host": "page.<the cluster's domain>", "to": "page", "port": 8080, "who": "public"}}]}
```

- Five lines, setting six values.
- `who: public` must be written, because the default, `members`, cannot be checked at this level. Without it the route is refused, not served open.
- The plan shows the values the defaults filled:
  - the gateway: the tenant's default;
  - `where: private`;
  - the certificate: the domain's wildcard, from ACME;
  - the isolation class, the lifecycle, the memory, the readiness timeout, the stop grace and the port's protocol.
- The cluster's setup is done once:
  - a changeset of about 5 lines: the gateway, the tenant's default gateway, and the certificate provider;
  - one `nextgen secret set` for the DNS credential.
  - `install.sh` writes both from flags.

**Demonstration: `scripts/home1.sh`.** It runs from the laptop over ssh, or in place on the trial VM. ACME uses the staging directory unless `HOME_ACME=production`; the live certificate is issued once.
- **Step 0. Checks.**
  - The trial is named in `local.env`.
  - `stage4-vm.sh check` and the fence script pass.
  - The units are installed.
  - It refuses to run on a VM marked live.
- **Step 1. Setup.** Apply the setup changeset, and set the credential from a file named in `local.env`; the value is never printed.
  - The wildcard is issued.
  - A second run places no new order.
- **Step 2. Apply the page.** Apply the five lines.
  - `plan` shows the filled values, and what this release has not built.
  - The page becomes ready.
- **Step 3. Fetch from the laptop.** Fetch `https://page.<domain>/` and find the page's marker.
  - The name resolves through the LAN resolver. Until the owner's record exists, the script pins the name and says so.
  - With the production directory, the fetch needs no extra trust. With staging, it trusts the staging root.
  - Port 80 redirects.
- **Step 4. Refusals in the plan.** Each of these is refused:
  - a host under no configured domain;
  - a host two labels deep;
  - `who: members`;
  - `where: internet`.

  The gateway's user cannot reach an instance port that no route names. A marker secret appears in no store file, in no `log read` output and in no script log.
- **Step 5. Restarts.**
  - The agent restarts: the page keeps serving, with no gap.
  - The gateway restarts: the script prints the gap.
  - The server restarts: the certificate is kept.
- **Step 6. Reboot.** The old execution is dropped and a new one becomes ready. The script prints the time from boot until the page is served.
- **Step 7. Log cap.** A workload writes logs fast, and its log stays under the cap.
- **End.** The route is deleted, and the gateway stops answering for that host.

**Slices: 7** (slices 3 to 9). Gates:
- level 0 passes;
- **the cluster's domain:** a sub-zone of a domain the owner controls, and a DNS credential limited to its challenge records;
- **the LAN resolver:** the wildcard record;
- **the router:**
  - the LAN may reach the trial on 80 and 443, from the admin zone first;
  - the control plane may reach the ACME CA and the DNS provider;
- **the image:** the trial can pull the page's image without credentials.

## Level 2: a class 3 app

**What runs:**
- one class 3 app;
- its Postgres;
- a nightly dump that leaves the machine;
- a weekly restore test.

Classes 1 and 2 run too. Class 2 arrives at C5.

**Postgres runs as an ordinary service on a Pinned volume first** (decision 13, decided).
- The design's serverless Postgres needs Portable volumes with one copy, scale to zero and the wake hold. That is the build plan's next phase.
- Pinned is a permanent class, so this is not throwaway work.
- Moving to serverless Postgres later takes one dump and one restore.

**The steps, in order: 13 slices, plus 1 optional.**

**C1. A Pinned volume.** 2 slices. B: the kind, the mounts, placement and the protocol. A: LVM, the mount, passing it in, and adoption.
- A seed kind `volume`: class `pinned` only, a size, and its node, fixed at first placement.
- A workload field `mounts`: records of a volume and a path.
- Postgres's data directory goes in a subdirectory, because `lost+found` stops `initdb`.
- **The LV.** The agent makes a thick LV in a dedicated volume group.
  - It formats an LV only if the LV has no filesystem signature.
  - It mounts the LV before the instance starts, and binds it into the sandbox.
  - Deleting a volume renames its LV for a later purge. Nothing else removes one.
- **Gate:** a commit counter inside the sandbox loses no acknowledged commit when the hypervisor powers the VM off hard. If it loses one, stop: the virtual disk's cache lies.

**C2. Restart after a power cut.** 1 slice, A.
- At boot the server starts first. The agent follows, and mounts volumes before it starts anything.
- The store rebuilds after the unclean stop. Postgres recovers from its own WAL.
- The script cuts power from inside the VM with the kernel's immediate-reboot trigger. The owner repeats the cut once from the hypervisor.
- **Gate:** no acknowledged write is lost, in the store or in Postgres.

**C3. Secrets for workloads.** 1 slice, A.
- A workload field: records of a secret, a pinned version and a path.
- The agent writes each value to a read-only file in memory. An environment variable is allowed, and the plan flags it.
- The same path writes the auth file for pulls from a private registry.
- **Gate:** a marker value is absent from the agent's state directory.

**C4. Sign-in at the gateway.** 2 slices. B: the `identity_provider` kind, the protocol, and serving `signed-in`. A: the OIDC flow, the sign-in name, cookies and identity headers.
- **Gate:**
  - the script signs in a test user against a test provider it runs on loopback;
  - the owner signs in once against the real provider;
  - forged identity headers from the client arrive stripped.

**C5. Outbound and names.** 2 slices. B: the field and the protocol. A: the rules and the resolver.
- **The `outside` field:** records of a destination and a port. A destination is a name, an IPv4 prefix, or `internet`, which means public addresses only.
- **Forwarding.** The node forwards IPv4 for the pool only, and masquerades.
  - Each instance has an allow set. TCP only.
  - Instances get a default IPv4 route to the pool's first address.
- **The resolver.** It runs in the agent, on the pool's first address.
  - It answers declared names only, and adds each answer to the allow set for its TTL.
  - It gives no AAAA answers.
- **Who needs it.** The dump's upload and class 2 do. The app needs none if it trusts the gateway's headers.
- **Gate:** the fence script, run inside an instance that declares `internet`, reaches nothing in production.

**C6. Postgres, backups and the restore test.** 2 slices, B.
- **Postgres's memory.** Running out of memory ends the whole sandbox instance, and every connection with it (ADR 0013). Postgres's own settings keep any backend from outgrowing the limit:
  - few connections;
  - a small `work_mem`;
  - `shared_buffers` at about a quarter of the limit.
- **A dump workload.** It is a looping `service`. Each night it runs `pg_dump` to the off-machine target, keeps a few dumps, and pings the owner's alerting.
- **A weekly restore test.** It restores the newest dump into a scratch Postgres, checks it, and reports. A missing or failed report alerts.
- **The control plane.** A host timer copies the newest snapshot, the sealed log segments, the token file, the node keys and the provider file. The root key is kept apart, in the owner's password manager.
- **`nextgen volume replace NAME --empty`** acknowledges a lost Pinned volume, for a rebuild on a new machine.
- **Gate:**
  - the restore drill passes once;
  - the restore test's `memory.peak` stays under 80% of its limit.

**C7. Upgrade without a wipe: deferred by the owner's decision 15.** The store is not frozen for the trial. A release with an incompatible change is handled by the restore drill: take a dump, wipe the store, apply the declarations again, restore the dump. What follows is kept for when the freeze comes. 2 slices. B: 3a's compatible kind change, and finalize at start. A: the agent's state format, and adoption across an upgrade.
- Entry format 2, the snapshot format and the agent's state format are frozen.
- A release may add kinds, fields with defaults, enum values and diagnoses.
- At start, a newer release writes its seed expansion as one entry and records the cluster version. An incompatible release refuses the store in one line.
- Postgres does not restart when the agent is replaced.
- **Gate:**
  - 3a's change has landed;
  - the owner has decided to freeze;
  - an upgrade from N to N+1 that adds a field runs while Postgres serves.

**C8. The app, and the move.** 1 slice, B: `scripts/home3.sh` and `examples/home3/`.
- The app is one `service`.
  - It listens on `::` and calls Postgres.
  - It gets its secrets as files.
  - It trusts identity headers from the gateway's address.
- Its route is `who: signed-in`, at a new name under the cluster's domain. The existing deployment keeps its own name in production.
- **Gate:**
  - every check in the next section;
  - the host does not sleep while the app runs there.

**O1. `members`** (optional). 1 slice, B.
- Person actors are linked to the provider's subject.
- A new grant role lets a person use the tenant's `members` routes and nothing else.
- It is a compatible change, so it can come after the freeze.

**Level 2's other gates.**
- 4 GiB.
- An OIDC client registered at the owner's provider for the trial's sign-in name.
- Decisions 8 to 17.

## Running a household database on one node with one copy

**What the owner accepts.**
- **Losing up to a day.** A lost disk, VM or host loses every write since the last dump. Continuous WAL archiving would cut that to minutes (decision 14).
- **No second copy.** Corruption has nothing to fail over to. The restore test is the only proof that the dumps work.
- **Downtime.** Every reboot, upgrade, power cut and host sleep takes the app down.
- **New code holds the data.** A bug in the agent's LV handling can lose a volume. C1's guards narrow the risk, and the dumps cover it.
- **A disk that lies.** C1's gate catches it once. A later change to the host's settings can bring it back.
- **Production must be up too.** Sign-in needs its OIDC provider. The trial adds failure modes and removes none.
- **One OOM restarts the database.** A backend that outgrows the limit ends the whole instance.

**Before a household app moves:**
- **The restore drill.** On a fresh VM:
  1. restore the control plane;
  2. enrol the node anew;
  3. replace the volume empty;
  4. restore last night's dump;
  5. sign a user in.

  Time it, and write the time down.
- **The weekly restore test** has passed four times in a row.
- **The power-off gates** of C1 and C2 have passed on the real host.
- **The old deployment keeps running** in production, at its own name, with its database and its backups. The move back has been rehearsed once: users go back to the old name, and the trial's dump is restored into the old database.
- **Monitoring.** Production's monitoring probes the trial's name, and alerts on a dump older than a day.
- **The trial VM is marked live.** Destructive scripts refuse to run there, and unattended agents may not touch it.
- **The first app** is one whose lost day of writes the household can tolerate.

**What never moves while there is one control-plane member and no replicated storage:**
- databases the household cannot lose a day of, including those that run two instances today;
- the OIDC provider, the registry, the secret operator's source, DNS, and anything production needs to start or recover;
- backup targets. Backups leave the trial VM, and never land on the production NAS disk;
- anything that must stay up while the trial reboots or its host sleeps.

## How much of the home cluster each level can ever take

| Class | Level | What it needs that this plan does not give |
|---|---|---|
| 1. Static pages | 1 | Nothing. |
| 2. Stateless proxies | 2, from C5 | Nothing, as long as it is TCP. |
| 3. Postgres apps with sign-in | 2 | Only one instance, with a lost day accepted. Two Postgres instances on two machines need a second node, with Pinned volumes on each and Postgres's own replication. |
| 4. Media on NFS, GPU | None | Shared volumes (ADR 0006), gated by an experiment on hard links over NFS under gVisor. An NVIDIA device in the Sandbox class, gated by an experiment on a consumer card. An exit (ADR 0023) for the download client. A second node. |
| 5. Game servers | None | Raw UDP routes with port ranges on the built-in gateway, with `where: internet` and a port forward. UDP ports on workloads. A block volume. A hold for a first UDP datagram, which is open. |
| 6. Platform pieces | None | The registry could run at level 2 but must not move. With no plain-container class (ADR 0013), image builds run in the MicroVM class or not at all. The agent runtime needs the MicroVM class. |
| 7. Home automation | None | An attached network (ADR 0023), which is decided and not built. No isolation class has shown the extra interface yet. |

Far away, across the classes:
- **The VPN that a download client sends everything through.** It becomes an exit (ADR 0023), which is decided and not built. The exit needs a tunnel device, which is unproven inside the sandbox. Otherwise it waits for the MicroVM class.
- **iSCSI and NFS.**
  - NFS shares become Shared volumes, which exist on their own (ADR 0006). They have known defects under gVisor.
  - iSCSI block volumes would need a provider for a full class.
- **The Postgres operator.** It never runs here: the platform's own controllers replace operators.
- **Scale to zero.** It comes after the first build. Until then trial apps are always on, and hold their memory.
- **Mixed architectures, sleeping nodes and the small boards.** They need more nodes, and the Intermittent lifecycle (ADR 0014).

At most, this plan takes classes 1 and 2 and the least critical class 3 apps.

## Order against stages 3a, 3b and 5

- **Levels 0 and 1** follow stage 4 and need nothing from stage 3. Stores stay disposable. After each release, `home1.sh` applies the setup and the page again, and sets the credential again from its file.
- **C1 to C6** need nothing from stage 3. They change the seed before the freeze.
- **C7** is deferred (decision 15), so nothing from 3a is pulled forward for the trial. When it comes, it needs one part of 3a: the compatible kind change.
- **Before the freeze,** land anything in 3a, 3b or stage 5 that changes the entry format, the snapshot format or the seed incompatibly.
- **O1 and later additions** are compatible changes, and can land after the freeze.
- **Stage 5 is not needed.** The declarations are files in a repository, applied by a script.
- **The sequence:**
  1. stage 4;
  2. level 0;
  3. level 1;
  4. C1 to C6;
  5. C8.

  C7, and the part of 3a it needs, come after the trial (decision 15).

## Safety beside production

**Where.**
- The Hyper-V host, on its local disk. Not on the NAS, and not on the machine that holds production's control plane or its storage.
- The store and the volume group get separate virtual disks.

**Network.** The trial gets its own VLAN behind the router, with default drop.
- **In:**
  - 80 and 443 from the LAN zones the owner chooses, the admin zone first;
  - ssh from the admin zone.
  - Never from the internet.
- **Out:**
  - the internet: pulls, the ACME CA and the DNS provider;
  - production's gateway on 443, for sign-in from level 2 on;
  - the registry;
  - the backup target;
  - the router's resolver;
  - time.
- **Never:**
  - production's API or its nodes;
  - the NAS;
  - the router's admin;
  - the family and admin zones.

**Credentials.**
- The trial holds none of production's.
- Its own are kept narrow:
  - a DNS credential limited to the challenge records;
  - a new OIDC client of its own.

**Removal, in order.**
1. Take a last dump.
2. Delete the routes.
3. Run `token remove --node N` and `nextgen node remove N`.
4. Stop the units.
5. Delete the VM and its disks.
6. Then remove:
   - the router rules;
   - the LAN resolver's wildcard;
   - the challenge records or CNAME;
   - the DNS credential, revoked at the provider;
   - the OIDC client;
   - the BUILD-RULES line.

The certificates expire on their own. Then check that the trial's address answers nothing.

**Checks before anything household-facing points at the trial:**
- the level's script passes twice in a row on the trial VM;
- the fence script passes, from inside an instance too from level 2 on;
- the reboot and power-off steps pass;
- production's control-plane sync p99, and its worker on the host, show no change during the trial's power cut and backup;
- a write outside the challenge records with the DNS credential is refused;
- BUILD-RULES and OVERNIGHT name the trial VM.

## Decisions for the owner

### 1. Where the trial runs: decided
A new `nextgen-` VM on the Hyper-V host. It starts at 3 GiB and goes to 4 GiB before C6, as described under "The trial VM". Overturning is cheap: the move is the restore drill.

### 2. The way in: decided
This project's built-in gateway, at the trial's own names. No route on production's gateway.

### 3 to 7. Certificates and the gateway: decided
The owner settled these after an independent review. ADRs 0025 and 0026 and `docs/research/certificates-for-routes.md` hold the decision and its sources; where the sections above differ, this wins.
- **Domains.** A cluster has any number of domains, each declared once as one `domain` object with two optional, independent halves: certificates and DNS records. It replaces `certificate_provider`. A route's hostname belongs to the declared domain that covers it, longest match.
- **A route's certificate is a closed choice:** the domain's shared one (the default: one wildcard per domain, by DNS challenge), one of its own, one its owner supplies, or the cluster's own authority as an explicit choice. The cluster's authority is never a default or a fallback, and no route is served without TLS. A route under no declared domain is refused at plan time with the fixes named.
- **A route reachable from the internet** can get a certificate of its own with no DNS method. Not built in this plan, which serves private routes only.
- **Set-up checks itself.** Declaring a domain writes and removes a test record and issues the shared certificate at once. `nextgen domain check` is read-only and says which DNS method serves a domain.
- **ACME runs in the control plane.** The certificate is a decision in the store, keys are secrets, and the DNS credential stays on the control-plane machine. Renewal follows the issuer's renewal information where offered.
- **Built from** Go's standard library for the proxy and TLS, `acmez` for ACME, and the libdns interface for DNS with a short fixed list of providers compiled in. Not Caddy, not CertMagic, not `x/crypto/acme`. Cost: no HTTP/3 yet; balancing, health checks and retries are this project's own work.
- **The cluster writes DNS records for routes** (the records half). For the trial, private routes use one hand-made wildcard record in the LAN resolver; where a private route's record should be written is open.
- **Overturning:** cheap before household use; after it, names and certificates are issued again.

### 8. How an outside destination is declared
- **Options.**
  - (a) A new field, `outside`.
  - (b) Widen `calls`.
- **Recommended: (a).** The kind system has no union types yet.
- **Overturning:** a seed change. It is free before the freeze.

### 9. How the signed-in identity reaches the app (new)
- **Options.**
  - (a) Headers set by the gateway, trusted only from its address.
  - (b) A signed token in a header.
  - (c) The app runs its own OIDC behind the gateway.
- **Recommended: (a).**
  - Few apps verify tokens.
  - (c) needs outbound and a second client.
- **Overturning:** cheap, for each app.

### 10. `signed-in` only, or `members` too (new)
- **Recommended:** `signed-in` for the first app, with O1 when the provider has accounts beyond the household.
- **Overturning:** O1 is compatible.

### 11. Volumes
- **Recommended:** Pinned on a thick LV in a dedicated volume group, as its own kind.
- **Overturning:** one dump and restore for each database.

### 12. Secrets
- **Recommended:** the default provider, with its root key in a root-only file and a copy in the owner's password manager. It is a stopgap for sealing.
- **Overturning:** the values are entered again.

### 13. Postgres: decided
An ordinary service on Pinned.

### 14. Backups
- **Recommended:** nightly dumps and a weekly restore test first, then continuous WAL archiving before any app whose day of writes matters.

### 15. When the store stops being disposable: decided
- **Decided:** not for the trial. The owner accepts doing the move again after an incompatible release ("it's just a home cluster"), so the format is not frozen and C7 is deferred.
- **Cost:** each such release loses the store's history and takes the app down for the length of the restore drill; the database's data survives only through its dump, because a wiped store does not know the old volume.
- **Overturning:** build C7 when the downtime or the lost history starts to matter.

### 16. Scheduled work
- **Recommended:** looping services, as a stopgap.

### 17. The sign-in name (new)
- **Recommended:** one host under the cluster's domain, registered once at the provider.
- **Overturning:** register each route's host instead.

### 18. Principle 6: decided
Like Caddy, for a cluster, as stated at the top.

### Also assumed, for the owner to overturn
- One VM holds the control plane and the agent. The node protocol stays on loopback, so it carries secrets and keys without TLS.
- Only the root tenant is used.
- The VM is amd64.
- There are no config files.
- Logs are read on the node.

### Departures from the ADRs and the build plan
None of these is hidden in a slice.
1. **The design's secrets.** The root key is a file, not sealed to each machine.
2. **ADR 0020.** With one member, finalize happens at start, inside the release.
3. **The build plan.** The trial's store stops being disposable before v0.1.0.
4. **Stage 4's "Not in this stage".** Looping services stand in for scheduled jobs. (`KillMode=process` is no longer a stand-in: the owner decided that systemd is packaging only on a self-managed node, and supervisors stay this project's own processes.)
5. **design.md's Gateway.** If decision 7 holds, it uses Go's standard library and `x/crypto/acme`, not embedded Caddy, until HTTP/3.

There are no departures from ADRs 0025 or 0026. The new text for them, and for design.md, is:
- principle 6;
- a certificate provider configured once per domain, with a wildcard;
- a route refused when no provider covers its host;
- ACME in the control plane;
- identity headers, trusted by source address;
- an unbuilt ability refused at plan time.

## Slices for levels 0 and 1

Two implementers work after stage 4.
- **A** owns `internal/agent/**`, `cmd/nextgen/{agent,supervise,gateway}*.go`, `scripts/stage4-vm.sh`, `scripts/home-trial/`, and `internal/dnschallenge/`. A also owns `scripts/stage4.sh` during slice 1.
- **B** owns everything else.
- **Order.**
  - Slices 1 and 2 run at once. Slice 1 needs stage 4's script to pass.
  - Then slices 3 (B) and 8 (A) run at once.
  - Slice 4 follows 3.
  - Slice 5 (A) can run at any time after 1.
  - Slice 7 follows 3's schema.
  - Slice 6 follows 4 and 5.
  - Slice 9 runs beside 7.
- Until slice 9 lands, implementers run its steps by hand from this plan.

### Slice 1 (A): stage 4 on any Linux VM
- **Files:** `scripts/stage4-vm.sh`, `scripts/stage4.sh`.
- `stage4-vm.sh install` sets up any Linux VM, as root.
- `stage4.sh` runs over ssh when `STAGE4_SSH` names a host.
- **Done when:** `STAGE4_SSH=<the trial> scripts/stage4.sh` passes on the trial VM.

### Slice 2 (B): the fence
- **Files:** `scripts/home-fence.sh`.
- It reads two lists from `local.env`: targets that must be refused, and targets that must answer.
- It prints each target as REFUSED or OPEN, then fsync p50 and p99.
- `--netns` runs it inside an instance's namespace.
- **Done when:** it exits 0 on the trial VM, and exits 1 when the router's resolver is added to the must-refuse list.

### Slice 3 (B): the gateway, route and certificate provider kinds, and protocol 3
- **Files:** `internal/kinds/seed.go`, `internal/derive/derive.go`, `internal/controllers/diagnoses.go`, `internal/nodeproto/schema.go`, `internal/fakenode/`, `scripts/stage2.sh`.
- **The kinds:**
  - `gateway`: `class` [built-in], `node`, `address`, and `reach` [private];
  - the tenant gains `gateway`;
  - `route`: `host`, `to`, `port`, `gateway`, `who` [public, signed-in, members] defaulting to members, and `where` [private, internet] defaulting to private;
  - `certificate_provider`: `domain`, `dns`, `credential`, and `directory`, which defaults to the ACME CA's production directory.
- **Diagnoses:**
  - no provider covers the host, naming the fix;
  - a host deeper than the wildcard;
  - a host already routed;
  - a port the workload does not declare;
  - a `where` or `who` this release cannot serve;
  - no gateway.
- **Protocol version 3:** the node's gateways and their routes.
- **Done when:** `scripts/stage1.sh && scripts/stage2.sh` pass, with a new step in which the fake node receives the gateway and the route, and each diagnosis appears.

### Slice 4 (B): secrets, the core
- **Files:** `internal/secrets/` (new), `internal/kinds/seed.go`, `internal/cli/`, `cmd/nextgen/server.go`, `scripts/stage2.sh`.
- **The `secret` kind** holds versions and who changed them. It never holds a value.
- **The default provider** is an encrypted file. Its root key is in a separate root-only file.
- **`nextgen secret set NAME`** reads the value from stdin.
- **A read path** serves controllers inside the server.
- **Done when:** `scripts/stage2.sh` passes with a step that sets a marker value, shows "changed" in `plan`, and finds the marker in no store file, in no `log read` output and in no script log.

### Slice 5 (A): the DNS challenge methods
- **Files:** `internal/dnschallenge/` (new), `cmd/nextgen/debug.go`.
- RFC 2136 with TSIG, and the API of the provider that hosts the owner's domain.
- `nextgen debug dns-txt set|clear NAME` writes and removes a TXT record, and waits until every authoritative server answers.
- **Done when:** on the trial VM, a TXT record set under the cluster's domain is seen by every authoritative server and is gone after `clear`, and a write outside the challenge names is refused.

### Slice 6 (B): the certificate controller
- **Files:** `internal/controllers/certificates.go` (new), `internal/kinds/seed.go`, `internal/nodeproto/schema.go`, `go.mod`.
- **Issuance.** One wildcard for each provider, issued by DNS-01 with `x/crypto/acme`.
  - The account key and the certificate key are secrets.
  - The certificate is a decision object.
  - Renewal happens at two thirds of its life.
  - A failure leaves a diagnosis with the days left.
- **Delivery.** The key and the certificate go only to nodes that hold a gateway with a route under the domain.
- **Done when:** `STEPS="0 1" scripts/home1.sh` on the trial VM gets a staging wildcard, a second run places no new order, and neither key appears in the store or in `log read`.

### Slice 7 (A): the gateway
- **Files:** `internal/agent/gateway/` (new), `internal/agent/netns/rules.go`, `cmd/nextgen/gateway.go`, `internal/agent/agent/agent.go`.
- **Listening.** `nextgen gateway` listens on the gateway's address, on 443 with SNI and on 80 to redirect.
- **Proxying.** It sends each request, by host, to the instance's IPv6 address. It adds forwarding headers, removes identity headers, and passes WebSocket upgrades.
- **Its inputs.** The agent passes it routes, the certificate and the key over a local socket.
- **Its reach.** An nft output rule limits the gateway's user to routed addresses and ports.
- **Done when:** `STEPS="2 3 4" scripts/home1.sh` passes on the trial VM.

### Slice 8 (A): boot, units and the log cap
- **Files:** `scripts/home-trial/` (the units for server, agent and gateway, and `install.sh`), `internal/agent/state/boot_linux.go`, `internal/agent/sandbox/supervise.go`.
- **The units.**
  - The server starts first.
  - The agent and the gateway follow it, and retry.
  - `KillMode=process` for the agent.
- **A new boot ID:** stale namespaces and rules are cleared, and old executions are reported as dropped.
- **The log** rotates at 4 MiB, keeping one older file.
- **`install.sh`** writes the setup changeset from flags. It writes the live marker only when asked.
- **Done when:** `STEPS="5 6 7" scripts/home1.sh` passes on the trial VM.

### Slice 9 (B, beside slice 7): the script
- **Files:** `scripts/home1.sh`, `examples/home1/page.json` (the five lines), `examples/home1/setup.json`.
- It runs steps 0 to 7 and End, from the laptop over ssh or in place.
- It follows stage 4's SKIP rules, and never wipes a store on a VM marked live.
- **Done when:** with no trial named, `scripts/home1.sh` prints `SKIP home1:` and exits 0; with the trial named, it passes twice in a row.

## Not in this plan

- Building anything for classes 4, 5 and 7. Their decisions are in ADRs 0006, 0013, 0023 and 0025.
- A second node or a second control-plane member.
- Scale to zero, serverless Postgres, passkeys, `where: internet`, raw routes, and HTTP/3.
- The cluster's authority, and routes that choose it explicitly.
- Logs through the API, config files, and IPv4-only listeners (ADR 0023 option B).

## Build log: slice 2

`scripts/home-fence.sh` is written. Its header lists the `local.env` keys, with placeholder examples only. It has not run on the trial VM, which does not exist yet.

**Tested** in the dev pod, as root, against loopback listeners started for the test. `sh -n` and `shellcheck -s sh` are clean.
- Must-refuse: a closed loopback port, a documentation address that never answers, and a name that does not resolve. Must-answer: a loopback listener on IPv4 and one on IPv6. Result: each as it must be, `PASS`, exit 0.
- The IPv4 listener added to the must-refuse list: `FAIL ... OPEN (must be REFUSED)`, exit 1.
- A must-answer target with nothing listening: exit 1. An empty must-refuse list: exit 2.
- fsync on the pod's disk, 100 writes of 4 KiB: p50 about 3.7 ms, p99 5 to 7 ms, of which about 1.4 ms is starting `dd` and the timing.

**Not tested.** `--netns` and `icmp:` targets: the pod has no `ip` and no `ping`. The script refuses with exit 2 when they are missing. The slice's done condition, exit 1 with the router's resolver on the must-refuse list, needs the trial VM.

**Decisions.**
1. **Keys:** `HOME_FENCE_REFUSE` and `HOME_FENCE_ANSWER`, each separated by spaces, are required. `HOME_FENCE_STORE` (default `/var/lib/nextgen`), `HOME_FENCE_TIMEOUT` (3 s) and `HOME_FENCE_SYNCS` (200) are optional. `--env FILE` reads another file.
2. **Targets:** `host:port` over TCP, with IPv6 as `[address]:port`, and `icmp:host`. UDP is left out, because a UDP probe cannot tell "refused" from "no reply" without an answering service.
3. **REFUSED means no connection,** whatever the reason: a reset, no route, a name that does not resolve, or no answer within the timeout. The reason is printed after it. A must-answer target that is REFUSED fails the run too, so a dead network cannot pass.
4. **Either list empty is exit 2,** not a pass.
5. **TCP probes use bash's `/dev/tcp` under `timeout`,** because `nc` differs between distributions and is often missing. The script is POSIX sh; bash is only the probe.
6. **fsync is timed one `dd ... conv=fsync` at a time,** with `date +%s%N`, to get percentiles from stock tools. Starting `dd` is in each number, so the same loop without fsync runs first and its p50 is printed as the overhead. The numbers are printed, not judged.
7. **The output names no host.** It prints the kernel release and the targets the owner listed, so a run pasted into a report holds only what `local.env` already holds.

**On placement order** (asked by the coordinator; nothing changed). A caller placed before its callee is not worth fixing in the scheduler. A callee can be placed again at any time later, so the agent has to update a caller's peers while it runs anyway, and it now does. Ordering the first placement would hide that path in the common case without removing it.

## Build log: slice 4

Secrets, the core: a `secret` seed kind, the default provider, `nextgen secret set`, and a read path for controllers inside the server. There is no delivery to workloads and no change to the node protocol. Stage 2's new step 10 sets a random marker value, shows `value: changed` in the plan, and finds the marker nowhere: not in the work directory (store files, kept log segments, snapshots, and the server's and fake nodes' logs) and not in `log read`. After a restart, a plan of the same value says `unchanged`, so the server read version 1 back.

**Choices, for the owner.**
1. **The kind.** `secret` is a declared kind with three fields:
   - `version`: the current version's number;
   - `versions`: a map from `v1`, `v2` and so on to each version's writer identity;
   - `provider`: `file`, the one provider.

   The seed has 11 kinds, so stage 1's seed check counts 11.
2. **Only `secret set` writes a secret object.** `apply` or `plan` of one is refused `P0403`. The server marks its own write with a principal flag that no token can carry.
3. **A version is pinned by number, not by content hash.** A hash of a short value can be guessed offline by anyone who can read the store. Version N is the Nth distinct value set. Setting the same value again writes nothing.
4. **What plan shows.** `secret set NAME --plan` shows the ordinary plan, with the version and versions diff, plus one line: `value: changed (the value is never shown)`, or `value: unchanged, the same as version N`.
5. **Authorisation under the existing grants.** `--plan` needs `plan` on the tenant and `set` needs `apply`, so admin on the root allows both.
   - The store's writer rule applies too: once one person has set a secret, another person's set is refused `P0401` ("its writer is ..."). That suits one owner. Sharing a secret between people waits for groups as writers.
6. **The provider.** One file, `secrets.sealed`, in the store's directory.
   - Each version is sealed with AES-256-GCM (`crypto/cipher`), with a fresh random 96-bit nonce from `crypto/rand` stored before the ciphertext. Random nonces are safe to about 2^32 seals under one key.
   - The additional data is the version's address (the tenant's identity, the name and the version), so a sealed value moved to another address does not open.
   - The file is rewritten whole on each set: a synced temporary file, a rename, then a synced directory.
   - A value is at most 64 KiB. Every version is kept: nothing refers to versions yet, so nothing frees one.
7. **The root key.** `secrets.key` in the store's directory by default; `--secret-key FILE` puts it elsewhere. It is 64 hex digits, mode 0600, and is made on the first start, when neither file exists.
   - **This departs from the design,** as this plan says. The key is a root-only file, not sealed to the machine, and there are no recovery shares.
   - In the default place, a copy of the store's directory carries both the key and the values. The design's backup keeps them apart, so a backup should use `--secret-key` outside the directory.
8. **Start-up refusals.** The provider opens before the store. Each refusal is one line and changes nothing, like the store's other start-up refusals. It refuses when:
   - the key is missing but the provider file exists;
   - the provider file is missing but the key exists;
   - the key file is readable by group or others;
   - the key is not 64 hex digits;
   - the key does not open the file's check value: a wrong key.
9. **Order of a set.** The value is written to the provider, and synced, before the changeset that names its version. So the store never names a version the provider lacks. If the changeset then fails, a version nothing names is left behind, and the next set replaces it.
10. **The value is every byte on stdin.** A trailing newline is part of the value, so give it with `printf`, not `echo`. An empty value is refused.
11. **The value's path.** It goes from the client to the server as the raw body of `POST /v1/secret/set`, over the API's plain HTTP on loopback. The server clears its copy of the request after use, but Go's memory is not locked or wiped. Nothing puts the value in a reply, an error or a log line.
12. **The read path.** `secrets.Service.Read(tenant, name)` gives the current version's value inside the server. Nothing calls it yet; slice 6 will.
13. **Files outside the plan's list,** each needed for the route or the rule:
    - `internal/api/secrets.go` and `client.go`: the route and the client;
    - `internal/authz`: the flag;
    - `internal/admission`: `P0403`;
    - `internal/kinds/reads.go`: the reads;
    - `cmd/nextgen/main.go`: the `secret` mode;
    - `scripts/stage1.sh`: the seed's count.

**How "no script log" was checked.** The script never prints the marker. The step greps every file under the work directory. After the run, the pod's captured stage 1 and stage 2 output was searched for the marker's fixed prefix, `nextgen-secret-marker-`, and the prefix was not found.

**Not done.** Delivery to workloads, rotation of the root key, deleting a secret or a version, sealing to the machine, and a test of a crash between the provider write and the changeset.

## Build log: slice 1

### What was built
- **`scripts/stage4-vm.sh install`** sets up any Debian or Ubuntu VM as root. `setup` remains as the same command.
  - It installs skopeo, umoci, nftables, iproute2, bzip2, curl and ca-certificates with apt.
  - It installs runsc at the pinned gVisor release, checked against its sha512, and fills the image cache.
  - On another distribution, `check` still runs and names what is missing, and `install` says to install the packages by hand.
- **Which machine it sets up,** in this order:
  - on Linux run as root, the machine it runs on;
  - `STAGE4_SSH` over ssh, as root or as a user with passwordless sudo;
  - `STAGE4_VM` with OrbStack, as before.
- **`scripts/stage4.sh` with `STAGE4_SSH` set:**
  - It reads the host's architecture with `uname -m` and builds `bin/nextgen-linux-{arm64,amd64}` for it.
  - It runs `go vet` and the import checks.
  - It copies the script, `examples/stage4` and the binary to `/var/tmp/nextgen-stage4` on the host, replacing an earlier copy.
  - It runs the same steps there as root, directly or with `sudo -n`.
- **Names.** Neither script prints or contains a host name; the name stays in `local.env` or the environment. The `STAGE4_VM` path is unchanged.

### Shown
- `STAGE4_SSH` pointed at the laptop's OrbStack VM through OrbStack's own ssh, with no change to the machine. The login was a user with passwordless sudo.
- `stage4-vm.sh check` and `install` over ssh: every requirement met, nothing installed.
- `stage4.sh` over ssh, all steps: PASS, on arm64.
- The amd64 binary cross-builds (`ELF 64-bit x86-64`). It has not run anywhere: no amd64 VM was at hand.

### Not shown
- A stock VM installed from nothing. The VM used already had every package.
- apt on a fresh Debian or Ubuntu image.
- A login as root without sudo.

## Build log: slice 3

The edge's kinds, `gateway`, `route` and `certificate_provider`, with the route's diagnoses and protocol version 3. Plan refuses every route this release cannot serve as declared, and the plan shows each value a default filled. Nothing is served yet: the agent's gateway is slice 7, and certificates are slice 6. Stage 2's new step 11 plans the page from level 1 with its defaults shown. It raises each route diagnosis, applies the page, and sees the fake node receive the gateway and the route with its one backend.

**Choices, for the owner.** The certificate questions are still open, so each contested rule sits in one function in `internal/derive/routes.go`:
- `CertificateFor` holds the wildcard rule.
- `Unserved` holds the `who` and `where` this release serves.
- `RouteLines` holds what plan says a route gets.
1. **The kinds,** as this plan lists them.
   - `gateway`: `class` [`built-in`], `node`, `address`, and `reach` [`private`]. `class` and `reach` have defaults.
   - `route`: `host`, `to` (a reference to a workload), `port`, `gateway`, `who` (default `members`) and `where` (default `private`). Every field's effect is live.
   - `certificate_provider`:
     - `domain`;
     - `dns` [`rfc2136`]; slice 5 adds the owner's provider's API when it is built;
     - `credential`, a reference to a `secret`;
     - `directory`, which defaults to Let's Encrypt's production directory.
   - The tenant gains `gateway`.
   - The seed has 14 kinds, so stage 1's seed check counts 14.
2. **Enum values may hold inner hyphens.** The kind language allowed only `a-z`, digits and `_`. So `built-in` and `signed-in` would have had to be spelled differently from the ADRs. The rule is relaxed for enum values only: a hyphen may appear inside a value, but not at its start or end. Field names are unchanged.
3. **Gateways and providers live in the root tenant.** A put of either in another tenant is refused `P0209`.
   - A route or a tenant names its gateway by name, as text. A reference resolves only in the referrer's own tenant, and a route's tenant is not the root.
   - So a gateway has no dependency obligation to its routes. Delete exists for workloads only, so a gateway cannot be deleted from under a route yet.
4. **A route's default gateway is its own tenant's `gateway` field.** It is not inherited from the tenants above. Plan shows `gateway: home, the tenant's default`.
5. **The route's checks are plan-time refusals,** each a diagnosis the route kind declares:
   - each has a code, facts, a message and a help line;
   - it is rendered by the same code that renders workload diagnoses;
   - it is printed as `error[R02xx] route.field: ...` with a `help:` line.

   A refusal now carries `facts` and `help` in its JSON. The six diagnoses:
   - `R0201`: no provider covers the host. It names the providers' domains and the fix: put a `certificate_provider` for the host's parent domain and set its credential. The cluster's own authority is never a fallback.
   - `R0202`: the host is not exactly one label below the provider's domain, either deeper or the domain itself. One wildcard per provider domain. The fix suggests a covered host, such as `a-page.<domain>` for `a.page.<domain>`.
   - `R0203`: another route in the cluster already has the host. Plan reads every tenant's routes to check, which costs one list per tenant.
   - `R0204`: the workload does not declare the port. A workload change that drops a port that a live route uses is refused the same way.
   - `R0205`: a `who` or `where` this release cannot serve: `members`, `signed-in` or `internet`. The diagnosis names the missing ability. So the default `who: members` is refused, and the page must write `who: public`, as this plan says.
   - `R0206`: no gateway. The route names none and its tenant has no default, or it names one the root tenant lacks.
   - Plan also refuses a host that is not lower-case DNS labels, a gateway address that is not an IP address, and a provider domain of one label. These use `P0104`.
   - None is opened on a live route yet. A route waiting on a workload that does not exist yet is not port-checked until the workload exists.
6. **Plan shows defaults.** Plan already printed every field of a new object, but nothing marked which values the kind's default had filled.
   - Each field line now ends `(default)` when the kind's default filled it.
   - It ends `(default protocol)` when elements of a list of records left that sub-field to its default.
   - The JSON plan carries `default` and `default_in`.
   - A route's plan adds three lines: the gateway (and whether it is the tenant's default), where it is served, and its certificate (`*.<domain>, from certificate_provider <name>`).
   - It is one mechanism for every kind, so the workload's isolation, lifecycle, memory, readiness timeout, stop grace and the port's protocol show as defaults too.
7. **Protocol version 3.** `Assign` gains `gateways`: each gateway's name, class, address, reach and routes.
   - A route carries its name (`tenant/route`), host, `who`, `where`, workload and port, and its backends: each instance of the workload that has an address.
   - Certificates are left out until slice 6.
   - The binary speaks version 3 only, as version 2 did before it. Versions 1 and 2 stay pinned.
   - The session sends the set again when the gateways change, as it does for instances.
8. **The real agent needs no change.** It builds from the same `nodeproto` constants and ignores `gateways`.
   - An agent binary built before this change is refused `S0106` by a server built after it.
   - The server and the agent must therefore be rebuilt together, which the stage 4 script already does.
9. **The fake node prints its gateways** whenever they change: one `gateway` line, and one `route` line per route with its backend count.
10. **Files outside the plan's list:**
    - `internal/admission/routes.go`, `evaluate.go` and `types.go`: the checks and the default marks;
    - `internal/kinds/reads.go`, `types.go`, `validate.go` and `kindkind.go`: the reads, the refusal's facts and help, `Defaulted`, and the enum rule;
    - `internal/view/read.go` and `internal/session/serve.go`: the node's gateways;
    - `internal/cli/write.go`: the marks;
    - `cmd/nextgen/fake_run.go` and `debug_protocol.go`;
    - `scripts/stage1.sh`;
    - `examples/stage2/page.json` and `edge.json`.

**Not done.**
- Opening a route diagnosis on a live route, for example when its workload's instance has no address.
- A tenant policy that forbids values.
- Port ranges and raw TCP or UDP routes.
- Certificates, which are slice 6, and serving, which is slice 7.

## Build log: slice 8

### What was built
- **Units** in `scripts/home-trial/`: `nextgen-server.service` and `nextgen-agent.service`.
  - The server's unit counts as started only once the server listens: `ExecStartPost` waits for `nextgen.addr`.
  - The agent's unit is ordered after it, and the agent retries until the server answers.
  - Both units: `Restart=always`, 2 s growing to 60 s over 5 restarts (`RestartSteps` needs systemd 254; older ones wait 2 s each time).
  - The agent's unit has `KillMode=process`. `RestartPreventExitStatus=3 4` keeps a stop asked by the server, or a state from another machine, down until the owner acts.
  - The gateway's unit goes in `UNITS` in `install.sh` with slice 7.
- **`install.sh`.**
  - `install --bin PATH [--node NAME] [--listen ADDR] [--live]` installs the binary and the units, and starts both.
    - On the first install, it makes the token file, the owner's token (`/etc/nextgen/owner.token`) and the node's token. The node's token goes in `/etc/nextgen/agent.env`, read as `$NEXTGEN_TOKEN`, so it is not on a command line.
    - Run again, it upgrades in place, and the agent takes its instances back.
  - `remove [--purge]` disables and removes the units and the binary, and ends the instances with `agent clean`. `--purge` also removes `/var/lib/nextgen` and `/etc/nextgen`.
  - It does not yet write the setup changeset from flags, as the plan says. That waits for slice 3's kinds.
- **The live marker** `/etc/nextgen/live` is written only by `install --live`. `nextgen agent clean`, `install.sh remove`, `stage4-vm.sh clean` (new) and `stage4.sh` refuse to run where it exists.
- **A new boot.**
  - The agent keeps the boot ID in `DIR/boot_id`. A different one at start means every execution in the state is from a previous boot.
  - Those executions are left out of the hello and not taken back, even when they still run. They are marked finished, so a repeated assignment is neither started nor reported.
  - After the welcome, the agent:
    1. kills their supervisors and containers;
    2. removes their namespaces and cgroups, and the whole nft table;
    3. writes the new boot ID last;
    4. logs `new boot: dropped N executions from the previous boot (node restarted)`.
  - A test hook, `--boot-id-file` with `NEXTGEN_TEST_HOOKS=1`, reads another file in place of the kernel's boot ID.
- **Sandboxes from a previous boot that still run are ended, not taken back.** After a real boot none can run, so one that does means the boot ID was replaced or misread. The hello has already left it out, so the controller is placing a new execution, and two copies must not run. Its times are also on another boot's clock.
- **The log while running.**
  - runsc writes to a FIFO, `exec/ID/out`, opened for reading and writing. The supervisor copies the FIFO to `log`, and moves `log` to `log.1` before it passes `release.LogRotate`, 4 MiB.
  - With the supervisor dead, a write blocks once the 64 KiB pipe buffer fills, rather than failing, until `supervise --wait` reads again.
  - The agent's last lines read `log.1` when `log` was just rotated. An ended execution keeps a 1 MiB `log`, as before, and no `log.1`.
- **Words.** The agent's line is now `took back R running, X exited, D dropped, O orphans removed` (also in `agent try --adopt`). `stage4.sh` expects `took back`.

### Shown, on the laptop's VM (systemd 255), with no reboot
- **Start order.** The server's unit became active 1.3 ms before the agent's, and only once the server was listening. The agent was welcomed at once.
- **The log cap.** `chatty` runs `yes` into stdout. Its execution directory, read every 2 s for 10 s, held 8.1 to 9.4 MiB in all (`log` 0.5 to 1.4 MB, `log.1` 4 MiB). It stayed ready.
- **A restart through systemd.** `systemctl restart nextgen-agent` gave `took back 2 running`, with the same containers and supervisors. A second `install.sh install`, an upgrade in place, gave the same.
- **A new boot, the old sandboxes still running:** `dropped 2`. No old container or namespace was left, and new generations became ready.
- **A new boot, the old sandboxes gone first:** supervisors killed and the machine's names removed, as a reboot would. It also gave `dropped 2`, then new generations ready.
- **Live marker:** each of the four refused, and the instances stayed.
- **`install.sh remove --purge`:** no unit files, binary, state or instances left.
- **`scripts/stage4.sh`, all steps:** PASS.

### Not shown, and what it needs
- **The decision does not say "node restarted".** The session keeps its incarnation, so the server counts each missing execution as dropped after it acknowledged the set. That counts as a failure, with a backoff (5 s at the first, doubling). Before the fix above, a repeated assignment was even reported as "the sandbox did not start".
  - To restart at once with that reason, B adds a field to the hello: the boot ID, or a flag that the state is from another boot.
  - The server would then count the missing executions as at a takeover (`LossAll`), with the reason "node restarted".
  - A new incarnation per boot would do it with no protocol change. But the glossary keeps the incarnation across restarts, and a takeover waits for the old session to expire (S0101).
- A real reboot and power cut, on the trial VM.
- How systemd orders the units at a real boot.

## Build log: the test bed

`scripts/home-trial/testbed.sh up|status|down`, as root on a Linux VM, in `/var/tmp/ng-testbed` (`TESTBED_DIR`). It refuses where `/etc/nextgen/live` exists. `up` can run again; it prints only shell assignments on stdout, for `eval "$(testbed.sh up)"`. The names are `TESTBED_ACME_DIRECTORY`, `TESTBED_API_ROOT`, `TESTBED_ISSUING_ROOT`, `TESTBED_ZONE`, `TESTBED_DNS`, `TESTBED_DNS_PORT`, `TESTBED_TSIG_NAME`, `TESTBED_TSIG_ALGORITHM`, `TESTBED_TSIG_FILE`, `TESTBED_TSIG_SECRET_FILE` and `TESTBED_VG`. The secret is never printed.

### What it runs
- **The ACME test authority.** Pebble v2.10.3, the release binary, checked against the sha256 GitHub records for each asset (arm64 and amd64).
  - From its README at that tag:
    - its API needs a TLS certificate;
    - `-dnsserver` sets the one DNS server it queries;
    - the issuing root is new at each start and is served at the management API's `/roots/0`;
    - `PEBBLE_VA_NOSLEEP=1` removes its random validation delay;
    - `-strict false` is advised for steady tests.
  - The API's certificate comes from a root made by `up` (`ca/root.pem`), not Pebble's test root, whose key is public. `up` saves the issuing root as `pebble/issuing-root.pem`.
  - It listens on `127.0.0.1:14000` (ACME) and `127.0.0.1:15000` (management), and queries `127.0.0.1:5353`.
- **The DNS server.** BIND's `named`, authoritative for `trial.example.test` on `127.0.0.1:5353` only, with no recursion.
  - Updates must be signed with the TSIG key `ng-testbed-update` (hmac-sha256, made by `tsig-keygen`). The policy grants TXT records only (`zonesub TXT`).
  - `dns/tsig.key` is in BIND's format for `nsupdate -k`; `dns/tsig.secret` holds the base64 secret alone. Both are mode 600.
  - It runs as root under `setsid`, with every file under the test bed's directory.
- **The volume group** `ngtestbed`: a sparse 4 GiB file, `vg.img`, on a loop device.
- **Packages.** `bind9`, `bind9-utils`, `bind9-dnsutils` and `lvm2` come from the distribution's signed archive. On this VM that is 14 packages with dependencies.
  - `up` records every package the install added; `down` purges exactly those, and leaves any that were there before.
  - The stock `named.service` is kept from starting during the install by a temporary `policy-rc.d`, then disabled.
  - After installing lvm2, `up` reloads udev's rules. Without that, the first `lvcreate` found no `/dev` node.
  - On a machine with initramfs-tools, installing lvm2 rebuilds the initramfs; this VM has none.
- **`down`:**
  - refuses while a logical volume in the group is mounted;
  - otherwise removes the group, the physical volume and the loop device;
  - stops Pebble and named, and purges the recorded packages;
  - removes LVM's metadata copies of the group in `/etc/lvm` (and the directory, when lvm2 was ours) and the test bed's directory.

### Shown, on the laptop's VM, with stock tools only
- **DNS.**
  - `nsupdate -k` added a TXT record at `_acme-challenge.web.trial.example.test`, and `dig` answered it. A signed delete removed it, and `dig` answered nothing.
  - An unsigned update, and a signed one for an A record, were both REFUSED.
  - The VM's LAN address got connection refused on 5353.
- **ACME.** `curl --cacert ca/root.pem` fetched the directory. Without the root, curl refused the certificate. The issuing root read `CN = Pebble Root CA …`.
- **Volume.** A 256 MiB logical volume was made, formatted ext4, mounted and written. `down` refused while it was mounted. It was then unmounted and removed. The 4 GiB file held 128 KiB on disk.
- **The whole cycle.** `up` from nothing took 11 s, most of it apt. A second `up` changed nothing.
- **After `down`:** no packages, loop device, mapper device, process, `/etc/lvm`, `/etc/bind` or directory left.
- **Live marker:** with it present, `up` refused.

### Not shown
- A DNS-01 order from start to finish. That needs an ACME client, which waits for the owner's choice of library.
- Pebble actually querying `127.0.0.1:5353` during a validation.
- Debian, amd64, and a machine with AppArmor confining `named`. A named from a stock Ubuntu profile may not read files under `/var/tmp`; inferred, not checked.

## Build log: C1 (control plane)

The `volume` kind, `mounts` on a workload, placement on a pinned volume's node, and protocol version 4. The node half (LVM, the attach, passing it into the sandbox, taking it back after a restart) is A's, next. Stage 2's new step 12 does five things on the fake node:
- it plans a workload with a pinned volume and shows plan's line about not moving;
- it sees the volume made and attached;
- it raises R0302, R0303 and R0301;
- it shows R0112 for a volume the node reports missing, and a deleted volume set aside;
- it removes the volume's node and shows R0111 while the workload waits, unplaced, with another fake node up.

**Choices, for the owner.**
1. **The `volume` kind.**
   - `class` is required, with no default, because the class decides whether the workload can move. Its values are `portable`, `pinned` and `shared`; only `pinned` is built. The other two are refused at plan time with `R0301`, which names the missing ability.
   - `size` is a quantity in bytes, from 64 MiB to 16 TiB.
   - Neither `class` nor `size` changes after the volume is made (`R0305`). Growing a volume is later work.
   - The seed has 16 kinds, so stage 1 counts 16.
2. **A volume's node is a decision, not a field.** The decision kind `volume_node` (`volume`, indexed; `node`) is written once by the instances controller, as its own decision, just before the first placement that needs it. Nothing changes it in this slice. `view workload` shows each volume's path, class, size, node and reported state.
3. **`mounts` is the workload's field 11:** records of `volume` (a name in the workload's own tenant) and `path`.
   - It is copied to the placement, and its effect is `replace`, so changing it starts a new instance.
   - Plan refuses (`P0104`) a path that is not absolute and clean, or is `/`, and a volume attached twice by one workload.
   - It refuses `R0304` when the volume does not exist in the tenant after the changeset.
4. **One workload per pinned volume, read-write.** A second workload that attaches it is refused at plan time (`R0302`), naming the workload that has it. There is no read-only attach yet.
5. **Plan says it when the volume is chosen.** Under the workload it prints `volume db is pinned (1Gi): its node is chosen at the first placement and then fixed; the workload runs only there and cannot be moved live`. Once the node is fixed, the line names it.
6. **Placement.** A workload with a fixed pinned volume is placed only on that node.
   - If the node has no session, the instance is not placed. If the node is removed, the instance waits, and `R0111` names the volume and the node. It is never placed elsewhere with an empty volume.
   - The way out is to bring the node back or delete the workload. `volume replace --empty` is C6.
   - Limit: a workload that attaches two pinned volumes already fixed on different nodes is not refused. It is placed on the first volume's node, and the second will be reported missing.
7. **Delete.** A volume that any workload still names is refused (`R0303`). Deleting the workload and the volume in one changeset is allowed.
   - A deleted volume stays retiring in the store; there is no tombstone in this slice.
   - Its node is told `aside`: keep the data for a later purge, never delete it.
   - Not checked: putting a new volume under a deleted one's name.
8. **The node's report of a volume is evidence, held in memory, not in the store.** After a control-plane restart the state is blank until the node's next report. A missing volume fails the execution before its process runs, and `R0112` names the volume, the node and the node's error. It mirrors R0109.

**Protocol version 4, for A** (`internal/nodeproto/schema.go`, pinned `sha256:691a475e…`):
- `Assign.volumes []Volume`: every volume fixed on this node.
  - `id` names the storage.
  - `name` is the tenant path below root plus the volume, such as `"home/db"`, for logs.
  - `class` is `"pinned"`, meaning a thick LV.
  - `size_bytes`.
  - `state` is `"active"` (make it if absent, keep it) or `"aside"` (deleted: set the data aside for a later purge, never delete it).
- `Assignment.volumes []Attach{volume, path}`: the volumes an instance attaches read-write, at absolute clean paths, before its process starts. `volume` is the id of one of `Assign.volumes`.
- `Report.volumes []VolumeReport{volume, state, error}`: every volume the node holds, in every report.
  - `state` is `"made"`, `"attached"` (a running instance has it), `"missing"` (its data cannot be found; `error` says why), or `"aside"`.
  - The node keeps reporting an aside volume until it is purged.
- `Execution.volume_missing` (the volume's id) and `Execution.volume_error`: set when an instance is not started because a volume it attaches is missing. The execution's state is `failed`, with no process. This raises `R0112`.
- The fake node pretends all of this. Its behaviour `volmissing` reports the instance's first volume missing.

### Not shown
- The real agent: it builds against version 4 but ignores the volume fields until A's half.
- Shared volumes, which are separate objects and not this slice.
- Purging an aside volume.
- A control-plane restart while a volume is attached.

## Build log: small fixes after C1

Three small items. Stage 2's step 10 and step 12 show each one.

**1. A node that restarted: a boot identifier in the Hello (protocol version 5).**
- **The field.** `Hello.boot` is an `ident.ID`. On Linux, it is the UUID in `/proc/sys/kernel/random/boot_id`. Zero means not known.
- **What the server keeps.** `node_session` gains `boot`, which records the incarnation's last boot.
- **What a new boot does.** A Hello from the recorded incarnation with a different boot writes the new boot. The Hello's inventory is then counted as the whole truth about the node, as at a takeover (`LossAll`).
  - Each missing execution ends with the reason "node restarted". The controller's reason reads `pg/0: execution 1 lost: node fake-g restarted (session …); restart at once as generation 2`.
  - No failure is counted. The new generation is placed at once, with no backoff.
  - `last_end.reason` is `restarted`.
- **A first boot, a zero boot and a reconnect.**
  - The first boot the server sees for an incarnation is only recorded.
  - A zero boot changes nothing, so an agent without the field keeps today's behaviour, and keeps being welcomed.
  - A reconnect within one boot writes nothing.
- **Why a boot identifier and not a restarted flag.** The kernel gives the identifier, and it is the same for every agent process within one boot. A flag would have to be cleared after the first Hello that carried it. An agent that crashed or lost its connection before the welcome would then send it twice, or never. With a flag, the server could not tell a node that rebooted from an agent that only restarted. With the identifier, it compares the boot with the one it recorded, and the answer does not depend on what the agent remembers.
- **The fake node.** It keeps a pretend boot in its directory. `fake run --reboot` makes a new boot and drops every execution, keeping the key and the incarnation.
- **The pin.** Version 5 is pinned as `sha256:5bfed625bf2d1f4e1dd65a3d3626c3146074e8f08e1fa957a7e28fa1a71ed7fb`.
- **For A.** Set `Hello.Boot` to the agent's boot ID, which it already reads for slice 8 (`ag.bootID`), parsed with `ident.Parse`. Until then the real agent sends zero, and nothing changes for it.
- **Not shown:** the real agent sending its boot.

**2. Pinned volumes on two nodes.** Plan refuses a workload that attaches two pinned volumes already fixed on different nodes. The refusal is `R0306`, which names both volumes and both nodes, for example: `wb attaches pinned volume b on node fake-h and pinned volume db on node fake-g; it can run on only one node`.
- Limit: volumes not yet fixed are not checked. The first placement fixes them all on one node.

**3. The secrets key outside the store's directory.** Step 10 now starts a second server, on its own store, with `--secret-key` in another directory.
- The key is made there, with mode 600, and no key is made beside the store.
- After a restart, a plan of the same value says unchanged.
- The default location is not changed; it waits for the owner.

## Build log: C1 (node)

### What was built
- **`internal/agent/volume`** holds the volume group's LVM commands, the signature check, the format and the mount. **`internal/agent/agent/volumes.go`** keeps the node's volumes.
- **The flag.** `nextgen agent --volume-group VG`. In the unit it is `NEXTGEN_VOLUME_GROUP`, set by `install.sh install --volume-group VG`. Without it, a volume is missing with the error "this node has no volume group".
- **The logical volume.**
  - It is named `ngv-<volume id>`, from the id alone. It is thick (`lvcreate --type linear`), of the declared size rounded up to LVM's extent.
  - It is made when the Assign lists the volume as active, or when an execution that attaches it starts, whichever comes first. One LVM or mount operation runs at a time.
  - A logical volume smaller than declared is an error; it is never resized.
- **Format only a blank device.** `blkid -p` must find no signature of any kind; then `mkfs.ext4 -m 0`.
  - A device with an ext4 signature is mounted as it is.
  - Any other signature is an error, and the device is left untouched. That covers another filesystem, LUKS and a partition table.
- **ext4, mounted `rw,nodev,nosuid,noatime,data=ordered,barrier=1,errors=remount-ro`.**
  - With data=ordered and barriers, an `fsync` returns after the data and the journal commit have reached the device with a cache flush. That is what the gate needs, on a disk that honours flushes. data=journal would write everything twice for no gain to an application that calls `fsync`.
  - errors=remount-ro stops writes on a damaged filesystem.
  - The journal replays at the next mount.
  - ext4 needs only e2fsprogs, which a stock image has; XFS would need xfsprogs.
- **The subdirectory: the agent makes it.**
  - The volume is mounted at `DIR/volumes/<id>`, and the agent passes in only `DIR/volumes/<id>/data`. So the instance sees an empty directory at its path, and never `lost+found`.
  - Postgres can set `PGDATA` to the mount path itself. This works for every image, and nothing in the instance can touch the filesystem's root.
- **Into the sandbox.** A bind mount (`rbind,rw`) of that directory at the declared path. At runsc release-20261130.0, `runsc flags` says:
  - `--overlay2` wraps only `root` (the mount is `root` or `all`; the agent uses `root`), so the bind is not under an overlay;
  - `--file-access-mounts` defaults to `shared`;
  - `--directfs` defaults to true, so the sentry opens the host files directly.
  - Writes go to the host filesystem. `fsync` reached the device: the loop device under the volume group counted 507 flushes in 2 s while the counter below ran. The dm device's own counter stays at 0; it does not count flushes.
- **Taking back.**
  - After an agent restart, mounts are left in place and re-used.
  - After a new boot, the first execution that attaches a volume, or the first Assign, mounts it again before anything starts.
- **Aside.** An Assign volume in state `aside` is unmounted, its directory removed, and its logical volume renamed `ngv-aside-<id>`. Nothing removes one. A volume set aside is never made again under its id.
- **Reports.** Every report lists every volume the node holds:
  - `made`;
  - `attached` when a running instance has it;
  - `missing` with the error;
  - `aside`, read from `lvs` at start, so a restarted agent reports what it holds before its first Assign.
- **A volume that cannot be made or mounted.** The execution is not started. It reports `failed` with `volume_missing` and `volume_error`, and the log gets the same line.
- **Protocol version 5.** The hello carries `boot`, the boot ID parsed with `ident.Parse`.

### Shown, in the laptop's VM with `testbed.sh up` (group `ngtestbed`)
1. A workload with a 1 GiB volume at `/d` wrote a file. The instance saw `.`, `..` and `f`, with no `lost+found`. The view said `attached`.
2. A new generation read the first generation's line and added its own.
3. An agent `kill -9` left the volume mounted. The new agent said `took back 1 running`, and the volume was still attached.
4. **A new boot, with the old sandbox and mount really gone.** The agent first killed the supervisors, deleted the containers, unmounted the volume and changed the boot ID. Then:
   - it said `dropped 1`;
   - it mounted the volume again before generation 3 started;
   - generation 3 read both earlier lines.
5. **Limits.**
   - `/` stopped at 512 MiB, as before.
   - `/d` took 700 MB with `conv=fsync`. Then 257 MB more took it to ENOSPC at the 1 GiB size: `df` showed 973 MB, 100%.
   - The instance stayed ready.
6. **Durability under `kill -9`.** A counter in busybox appends `i`, runs `sync -d` (fdatasync), then prints `ack i`. The sandbox was killed with `kill -9` five times, each about 1.5 s into a generation (generations 1 to 5, exit 137).
   - The file held 2386 lines, 1 to 2386 with no gap.
   - Every last acknowledged value (602, 843, 1275, 1662, 2061) was in it.
   - **This does not prove the power-cut gate.** A killed process leaves the page cache in place, so this shows only that nothing in the agent loses or reorders acknowledged writes. The gate needs the hypervisor to cut power to the trial VM.
7. **Delete.** Deleting the workload and the volume in one changeset gave `ngv-aside-<id>` (1 GiB), unmounted. Mounted read-only by hand, it still held the file.
8. **A group that does not exist** (`--volume-group nosuchvg`): the view showed `missing: volume group nosuchvg does not exist on this node (the agent's --volume-group): vgs: Volume group "nosuchvg" not found`, then R0112.
   - With no group at all, the agent gives `this node has no volume group: start the agent with --volume-group NAME`.
9. **A new boot with protocol 5.** The server logged `kw/0: execution 1 lost: node node-a restarted (session 1.2.3); restart at once as generation 2`, with no failure and no backoff. The instance was ready again 1.8 s after the agent started, with its volume.
- `scripts/stage4.sh`, all steps: PASS. Then `testbed.sh down` left nothing.

### Not shown
- The power-cut gate (C1) and C2, on the trial VM.
- A device that already carries a foreign signature; the code refuses it, but no test made one.
- A volume set aside while its instance still runs. The unmount fails and is retried at the next Assign. Not exercised.
- Postgres itself.
