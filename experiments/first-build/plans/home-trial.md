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
7. **The root key.** Outside the store's directory by default (see "Build log: slice 6" and "Build log: secrets fixes after the review"); `--secret-key FILE` puts it elsewhere. It is 64 hex digits, mode 0600, and is made on the first start, when neither file exists.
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

## Build log: domains and DNS

Slice 5, reshaped by the owner's decision on domains: a cluster declares each domain once, and a route's certificate is one of four stated choices.

### Built
- **The `domain` kind** replaces `certificate_provider`. It is declared in the root tenant only (P0209), as a gateway is. Its fields:
  - `domain`, the zone's apex;
  - `dns`, `credential`, `dns_server` and `dns_key_name`, which both halves share;
  - `certificates` (`dns-challenge` by default, or `none`), with its own `certificates_dns` and `certificates_credential` when they differ;
  - `records` (`none` by default, or `dns`), with `records_dns` and `records_credential`;
  - `directory` (Let's Encrypt by default), `directory_root` (one more trusted root, for a test authority) and `contact`.
  The halves are flat fields with a prefix, because a record type exists only inside lists.
- **Plan refuses a domain** it cannot serve as declared:
  - R0403: `records: dns`, which is not built;
  - R0404: a half with no DNS method or credential;
  - R0405: `rfc2136` without `dns_server` or `dns_key_name`;
  - R0406: a domain already declared by another object.
- **`route.certificate`** is `shared` (the default), `own`, `supplied` or `cluster`. Only `shared` is built. The other three are refused with R0207, which names what is missing and says a route is never served without TLS.
  - R0201 now lists the fixes in order: declare a domain; `certificate: cluster`; `certificate: supplied`.
  - R0208 refuses a shared certificate from a domain with `certificates: none`.
- **The plan's route line** names the certificate, its domain and its issuer. A second line gives its limits: one key for every route under the domain; the wildcard name is public in Certificate Transparency logs; renewal follows the issuer's renewal information, else two thirds of the certificate's life.
- **`internal/dnswrite`** puts the libdns interface behind three calls:
  - `Present` adds one TXT value;
  - `Clear` removes that value and leaves any others;
  - `Wait` polls every authoritative server, with recursion off, until each answers with the value (or without it).
  A write is refused unless its name is `_acme-challenge.<domain>` or one label below it.
  The authoritative servers are the zone's NS records, each resolved through `/etc/resolv.conf`, on port 53. The server's `--dns-authority HOST:PORT` replaces them, as a test hook, for a zone that is not delegated (the test bed's).
- **Two methods are compiled in:** `rfc2136` (TSIG, hmac-sha256/384/512) and `cloudflare`.
  - **Why Cloudflare:** of the hosted providers, its libdns module is the most used and the most recently released, and it covers the most hosted zones.
  - **Its credential:** one secret holding one token, or two lines: a token with Zone.DNS:Edit on this zone only, then a token with Zone:Read on all zones, which the module uses to find the zone by name.
  - **Not tested:** the Cloudflare method has not been run against Cloudflare.
- **`nextgen domain check NAME`** is read-only. It prints:
  - the domain's name servers;
  - the shipped method that serves them (Cloudflare, found by `*.ns.cloudflare.com`) and the credential to create;
  - otherwise the RFC 2136 recipe (a TSIG key granted TXT updates and nothing more), and the `_acme-challenge` CNAME delegation to a zone on a shipped method.
  It names an existing `_acme-challenge` CNAME when there is one.
- **`nextgen debug dns-txt set|clear NAME --zone Z --value V --method M ... --secret-file F [--authority A]`** writes or removes one value and waits for every authoritative server. The credential comes from a file, never from the command line.
- **`testbed.sh`:** `TESTBED_NO_VG=1` brings up Pebble and BIND only, with no lvm2, loop device or volume group. This is the one change to A's file. It ran in the dev pod: root, Debian 12, no loop devices.

### Libraries, read before use
- **github.com/mholt/acmez/v3 v3.1.7.** I read `client.go`, `solver.go`, `acme/ari.go`, `acme/order.go` and `acme/certificate.go`.
  - `ObtainCertificate(ctx, OrderParameters)` takes `Replaces` for an ARI replacement.
  - A solver may implement `Wait`, which runs after `Present` and before the challenge is accepted.
  - `GetRenewalInfo` returns an error wrapping `ErrUnsupported` when the directory has no `renewalInfo`.
  - Its go.mod pins Pebble v2.10.1 for its own tests.
- **github.com/libdns/libdns v1.1.1.** Records are typed (`libdns.TXT{Name, TTL, Text}`), with names relative to the zone. Text is one unquoted string; the provider splits it.
- **github.com/libdns/rfc2136 v1.0.1**, read in full because the reviewer warned about it.
  - **Its history:** it now has releases (v1.0.1, tagged 2025-05-02). The provider is 187 lines, with a 503-line test file, built on miekg/dns (v1.1.72 here).
  - **How it writes:** `AppendRecords` sends one TSIG-signed UPDATE that inserts. `DeleteRecords` with data removes that exact record. Both use TCP only, with a TSIG fudge of 300 s.
  - **How it fails:** it checks only the Rcode and adds the extended error's text, so a wrong key reads `dns: bad authentication`. That is enough for a diagnosis.
  - **What it lacks:** it does not find the zone, so the domain must be the zone's apex. `GetRecords` uses AXFR, which dnswrite never calls. It splits TXT strings with Go's `%q`, which is safe for the base64url values of challenges.
  - **Verdict:** small, plain and tested; I trust it for TXT insert and delete. Running it against the test bed's BIND confirmed the writes, the deletes and the refused key.
- **github.com/libdns/cloudflare v0.2.2.** I read the provider and the README.
  - It looks the zone up by exact name.
  - Its README states the token scopes above.
  - It carries a TODO for retries and rate limits, so a 429 fails the attempt and the controller's backoff retries it.

### Shown, in the dev pod, with `TESTBED_NO_VG=1 testbed.sh up`
- **Writes, with `debug dns-txt` against BIND on 127.0.0.1:5353:**
  - `set` was answered by the authority in under 0.1 s, and `dig` showed the value;
  - `clear` removed it;
  - `www.trial.example.test` was refused before anything was sent;
  - a wrong TSIG secret gave `dns: bad authentication` in 0.01 s.
- **`domain check`** on public names named Cloudflare and the token scope for a zone it serves, and gave the RFC 2136 recipe and the CNAME delegation for one it does not.

### Choices for the owner
1. **Domains are root-only.** A tenant cannot declare its own domain in this build.
2. **The declared name must be the zone's apex.** libdns needs the zone, and finding it from the SOA record is not built. A subdomain is served through a CNAME delegation of `_acme-challenge`.
3. **The Cloudflare credential:** should the second token (Zone:Read on all zones) be required, so the first can be limited to one zone? Today one token with both permissions on all zones is also accepted.
4. **`records: dns`** (the design's external DNS) is refused at plan time until it is built.

## Build log: slice 6

### Built
- **The certificates controller** (`internal/controllers/certificates.go`, actor `controller:certificates`) reads the root tenant's domains every 2 s. For each domain with `certificates: dns-challenge`, it keeps the shared certificate `*.<domain>`:
  1. **Self-check.** It writes `_acme-challenge.<domain>` = `nextgen-self-check-<random>`, waits until every authoritative server answers it, then removes it. This runs before every order, so a domain checks itself as soon as it is declared.
  2. **Order.** acmez orders by DNS challenge, through the same writer. The account key is the secret `acme-account` in the root tenant, made once. The certificate key is new for each order and is kept as the secret `tls-<domain object>` only once the order succeeds.
  3. **Record.** A `certificate` decision targets the domain. It holds the names, issuer, serial, `not_before`, `not_after`, `renew_at`, `renew_by` (`ari` or `two-thirds`), the chain, `key_secret` with its `key_version`, the directory and the account URL. The chain is public, so it is in the store; the keys are not.
  4. **Renewal.** It renews at the time the issuer's renewal information selects, else at two thirds of the certificate's life. A renewal names the old certificate in `replaces`, and orders again without it if the issuer refuses.
  5. **Failure.** It opens R0401 (the self-check failed) or R0402 (the order failed) on the domain. Each gives the cause and `certificate: none issued yet`, or the days the current one has left. It retries after 1 min, doubling to 1 h, and at once when the domain object changes. A success ends the open diagnosis.
  6. **Restart.** Nothing is ordered when the domain has a live certificate for `*.<domain>` from the same directory whose `renew_at` has not come.
- **The secrets write path for controllers:** `secrets.Service.Write(ctx, principal, tenant, name, value)` returns the version that holds the value. `ReadVersion` reads a pinned version, as a certificate pins its key. A controller's version is recorded under its controller name.
- **Protocol version 6** (pinned `sha256:e1095558…6766`) sends the certificate and its key to a node only when one of its gateways has a route under the domain. The session reads the key at the pinned version for each Assign; the key never enters the store.
- **The fake node** prints `certificate D: NAMES, not after T, its key held`, and never the key.
- **The secrets root key's default moves out of the store's directory:**
  - the file is `secrets-<12 hex>.key`, named for the store's directory, so two stores on one machine never share a key by accident;
  - run as root, it is in `/etc/nextgen` (directory 0700, file 0600, made on the first start);
  - otherwise, in `$XDG_CONFIG_HOME/nextgen` (default `~/.config/nextgen`);
  - `--secret-key` still overrides it, and the one-line start-up refusals stay (two more after the review: a symbolic link and another owner).
  - The demonstration scripts (`stage1.sh`, `stage2.sh`, `dbstart.sh` and `certs-testbed.sh`) pass `--secret-key DIR.secrets.key` inside their work directory. stage1's copied store uses the original store's key, as a restore would.
- **Backups.** A backup of the store copies `secrets.sealed` with the rest of the store's directory, and never the root key: without the key, the sealed file is unreadable. Keep one copy of the key in the owner's password manager, typed or pasted in by hand. No command prints it; read it from the file once, when the cluster is set up.

### Protocol fields for A (version 6)
- `Assign.Certificates []Certificate`, where `Certificate` is `{Domain, Names []string, NotAfter (RFC 3339), ChainPEM, KeyPEM (PKCS #8)}`.
- `Route.Domain` names the entry in `Assign.Certificates` that serves `Route.Host`. It is `""` while no certificate is issued, and the gateway then serves nothing for that host.
- **The one place they plug in:** where the proxy now loads its test certificate from files, build a `tls.Certificate` with `tls.X509KeyPair([]byte(c.ChainPEM), []byte(c.KeyPEM))` for each entry. Then select by `Route.Domain` (or by SNI against `Names`) in `GetCertificate`.
- **Handling the key:** keep it in memory only, never log it, and replace the set on every Assign.

### Shown, in the dev pod, with `scripts/certs-testbed.sh` (Pebble v2.10.3 and BIND from `testbed.sh`)
1. **A wrong TSIG secret.** R0401 was open on the domain within 2 s of the apply: `add TXT _acme-challenge.trial.example.test: dns: bad authentication`.
2. **Issuance.** The self-check passed, and Pebble issued `*.trial.example.test` 7 s after the apply.
   - `renew_by: ari`: Pebble offers renewal information, and `renew_at` fell inside its window.
   - The chain verifies with `openssl verify` to Pebble's issuing root.
3. **Delivery.** A fake node with the route `page.trial.example.test` printed the route as `served with the certificate of trial.example.test`, then the certificate's names and expiry, with `its key held`.
4. **Restart.** After a restart and 10 s, there was still one certificate decision, and no second self-check or order.
5. **No leaks.** There was no `PRIVATE KEY` and no TSIG secret in any file under the work directory. That covers both stores, their kept logs and snapshots, `log read`, the servers' logs and the fake node's log. The one exception is the fake node's own identity key.
- **`stage2.sh` step 13** shows the plan refusals R0403, R0405, R0404 and R0406, and R0401 within 2 s for a DNS server that cannot be reached, with no test bed.

### Not shown, and limits
- **Renewal itself.** A certificate reaching `renew_at` was not exercised. Pebble's certificates last 90 days here, so it would need a clock hook or a short-lived profile.
- **R0402,** an order that fails after the self-check passes.
- **Cloudflare,** against Cloudflare.
- **Let's Encrypt's own limits.**
  - A new key is made for each order. The account is registered again (idempotently) for each attempt.
  - A domain cannot be deleted in this stage (P0504), so its controller keeps retrying, with backoff, until the object is changed.
  - The self-check runs before every attempt, which means one TXT write and removal for each retry.

## Build log: secrets fixes after the review

An independent review of slice 4 read the code and ran nothing. I confirmed each of the six defects with one command before fixing it. All six were real.

1. **A guess-checking oracle.** Confirmed: a second admin's `POST /v1/secret/plan` was rejected P0401, yet the reply said `"changed":false,"version":1` for the right value and `"changed":true,"version":2` for a wrong one. The CLI hid this; the API did not.
   - **Fix:** `Set` plans the new version first. A rejected plan returns only the plan, before the value is compared with anything.
   - **Step 14** checks that the API's replies to a right and a wrong guess are byte for byte the same.
2. **A restore that silently lacks secrets.** Confirmed by the step itself before the fix: a start with an empty provider opened nothing.
   - **Fix:** a new controller, `controller:secrets`, compares every version the store names with the provider, at start and every 10 s. For each missing version it opens R0501 on the secret: `secret db in root/s14: the secret provider holds no value for version 1, which the store names`. The fix it gives is to set the secret again, or to restore `secrets.sealed` from the same backup, with its key.
   - Starting is not refused.
   - The diagnosis ends when the provider holds that version again, or holds a newer current version. A version replaced that way is not opened again.
3. **A lost value blocked setting again.** Confirmed: `secret x version 1: the provider holds no such version`, exit 1.
   - **Fix:** a current version the provider lacks counts as changed, so the new value becomes the next version.
   - **Step 14** sets it again as version 2 and sees R0501 end.
4. **Advice that could destroy another store's key.** Confirmed in the text: `restore it, or remove the key to start with no secrets`.
   - **Fix:** no refusal tells anyone to remove a key file. Instead: restore the sealed file from the same backup as the store; if the key belongs to another store, give this one its own key with `--secret-key`.
   - **The default path now always carries the store's directory:** `/etc/nextgen/secrets-<12 hex>.key` as root, and the same name under `~/.config/nextgen` otherwise. The hex is the first 12 digits of the SHA-256 of the directory's absolute path.
   - **The cost:** a store moved to another directory is refused, with the "key is missing" line, until it is given its key with `--secret-key`. Installs should pass `--secret-key` explicitly.
5. **No key id.** Confirmed: the sealed file had only `format`, `check` and `values`.
   - **Fix:** the sealed file names its key (`key_id`), and so does each value (`<key id>:<base64>`). The id is 16 hex digits of a SHA-256 of a fixed label and the key, so it reveals nothing of the key.
   - A wrong key is refused, naming both ids. A rotation can reseal values one at a time.
   - The format stays 1. A sealed file without a key id is refused, because stores are disposable.
6. **The key file's owner and symbolic links.** Confirmed: the server started with the key given as a symbolic link.
   - **Fix:** `Lstat` refuses a symbolic link, anything but a regular file, and a file owned by a user other than the server's.
   - The stale build log line (item 7 of slice 4) is corrected.

**Pins today, for the owner's decision.**
- A domain's `credential` (and `certificates_credential`) reads the secret's current version at each attempt.
- A certificate's `key_secret` pins `key_version`. The session sends that exact version to nodes, so a later key version does not reach a node until a certificate names it.

**Not shown.** A rotation of the root key, and a file owned by another user (that needs two users; the pod runs as root).

## Build log: slice 7

### What was built
- **`nextgen gateway`** is a mode of the one binary (`cmd/nextgen/gateway.go`, `internal/agent/gateway`). It uses only Go's standard library: `net/http`, `httputil.ReverseProxy` and `crypto/tls`. It refuses to run as root.
- **Its unit, `nextgen-gateway.service`,** runs it as the system user `nextgen-gw`, which `install.sh install` makes, with no home and no shell. The unit grants one capability, `CAP_NET_BIND_SERVICE`, through `AmbientCapabilities` and `CapabilityBoundingSet`, so it binds 443 and 80 without root. It also sets `NoNewPrivileges`, `ProtectSystem=strict`, `LimitCORE=0` and `RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6`. `install.sh` lists it in `UNITS`; `remove --purge` also removes the user.
- **The socket.** The agent listens on `/run/nextgen/gateway.sock`, owned by root with group `nextgen-gw`, mode 0660. It also checks the peer's kernel credentials (`SO_PEERCRED`) and accepts only root or the gateway's user.
  - The agent writes one JSON snapshot per line: the gateways it serves, each route's host and backends (`[v6]:port` and ready or not), and the certificates with their keys. The whole state goes each time, at once on connect and again on any change. Nothing flows back.
  - The agent sends nothing until its first Assign, so a restarted agent never hands the gateway an empty table.
  - The gateway keeps serving its last snapshot while the agent is away and redials every second.
- **The agent** takes `--gateway-user nextgen-gw` (in the agent's unit). It leaves out a gateway whose address no interface holds and logs `gateway NAME: address A is not held by this node; not served`. It rechecks readiness every 0.5 s.
- **Certificates.** Protocol 6 landed while this slice was built, so they are wired: `Assign.Certificates` replaces the gateway's set on every Assign. A route is served only once its `Route.Domain` names a certificate in that set. Until then its host is not served at all: the handshake fails and port 80 gives 404.
  - The test hook `--gateway-test-cert` and `--gateway-test-key` (needs `NEXTGEN_TEST_HOOKS=1`) adds a pair from files and serves every route with it.
  - Certificates join in one place, `gatewayCerts` in `internal/agent/agent/gateway.go`.
  - Keys are held in memory only. `Cert` prints as its names only. The gateway logs names, a SHA-256 prefix and the expiry date.
- **Serving.**
  - 443: the certificate is chosen by server name, the exact name first, then the wildcard one label up. A name nothing covers, or no name, fails the handshake. HTTP/1.1 and HTTP/2. A Host that differs from the server name gets 421.
  - 80: a 308 to HTTPS for a routed host, and 404 otherwise.
  - Any unknown host gets the same `404 not found`.
  - A route with no ready instance gets `503 no instance is ready` with `Retry-After: 1`, at once.
  - Requests go round robin over ready instances, with the original Host. X-Forwarded-For, -Host and -Proto are set; ones the client sent are dropped.
  - Upgrades pass through.
- **Identity headers removed from every request.** The prefix `X-Nextgen-` is reserved for the sign-in slice (`X-Nextgen-User`, `X-Nextgen-Email`, `X-Nextgen-Groups`). These are also removed:
  - `X-Forwarded-User`, `X-Forwarded-Email`, `X-Forwarded-Preferred-Username`, `X-Forwarded-Groups`, `X-Forwarded-Access-Token`;
  - `X-Auth-Request-User`, `-Email`, `-Preferred-Username`, `-Groups`, `-Access-Token`;
  - `X-Remote-User`, `Remote-User`, `Remote-Email`, `Remote-Groups`, `Remote-Name`, `X-Webauth-User`, `X-Webauth-Email`.
- **Limits.**
  - From clients: request headers 64 KiB, 10 s for them to arrive, idle connections 120 s.
  - No limit on a body or a response, so downloads, uploads and WebSockets live.
  - To instances: 3 s to connect, 60 s for the response headers, response headers 64 KiB.
  - A stopping gateway gives requests in flight 5 s.
- **The output rule.** Table `inet nextgen` gains set `gateway` (IPv6 address and port) and chain `output`. For the gateway's uid it accepts established traffic and new TCP connections to the set, and drops everything else. The set holds every backend of every served route.

### Checks, in the VM, through the real control plane
- Units were installed with `install.sh`, with a self-made P-256 wildcard pair through the test hook. The domain's directory and DNS server pointed at closed local ports, so nothing left the machine.
- The page workload was busybox `httpd` on 8080 and `nc` on 8081.
  - The `nc` script echoed the request's headers, or answered an upgrade with 101 and then echoed bytes.
  - A WebSocket check sees the upgrade and the bytes pass. It does not check WebSocket framing.
- Results:
  - **Address check.** A gateway at an address the node lacks was logged and left out. After the gateway was moved to the node's address, it listened within seconds.
  - **Requests.** HTTPS returned the page over HTTP/2. Port 80 gave 308 with the path and query kept. An unknown host gave 404. A name no certificate covers failed the handshake. A Host header that differs from the server name gave 421. The WebSocket echo passed.
  - **Forged headers.** `X-Nextgen-User`, `X-Nextgen-Anything`, `X-Forwarded-User` and `Remote-User` from the client did not reach the app. A client's `X-Forwarded-For` was replaced.
  - **The gateway's user** reached the routed 8080. It timed out on an unrouted instance's 8080, which root reached, on an unrouted port of the routed instance, and on the API on loopback. The drop counter rose.
  - **From inside the page instance,** the other instance and the gateway's address were unreachable.
  - **Listeners.** The node listened on the API on loopback and the gateway's 443 and 80, nothing else.
  - **Agent `kill -9`** 4 s into a 64 MiB download at 4 MiB/s: the download finished whole (67108864 bytes, curl exit 0). The gateway logged the lost connection and reconnected to the restarted agent.
  - **Gateway restart:** 14 ms from `stopping` to listening again. One of 300 requests, sent every 10 ms, failed.
  - **Not ready.** The page's `httpd` was stopped in the instance: 503 within 0.9 to 1.1 s, answered in 5 ms. After it was let back, 200 again within 1.5 to 2.5 s, with no gateway restart.
  - **No certificate.** With no test pair and no issued certificate, the route was not served: the handshake failed and port 80 gave 404.
  - `scripts/stage4.sh` passed.
- **A fix in `stage4.sh`.** Its server now takes `--secret-key` in its work directory. The new default as root, `/etc/nextgen/secrets.key`, was left behind by a stage 4 run, and the next `install.sh` server then refused to start: the key was there and `secrets.sealed` was not.

### Not done, and limits
- Not run: a certificate issued by Pebble and delivered over protocol 6, end to end. HTTP/2 to instances, and WebSocket over HTTP/2.
- The gateway listens only once a snapshot names its address. With the agent down at boot, it serves nothing until the agent's first Assign.
- One gateway process serves every gateway on the node. A route's backends on other nodes count as not ready, because readiness comes from this agent's own executions.

## Build log: slice 9

### What was built
- **`scripts/home1.sh`** is level 1 end to end on one Linux machine. It runs as `stage4.sh` does: on the laptop it builds, then runs inside `STAGE4_VM`, or on `STAGE4_SSH` over ssh, or in place as root on Linux.
  - It refuses a machine marked live, and a machine with an installation: a unit file, `/usr/local/bin/nextgen`, `/etc/nextgen` or `/var/lib/nextgen`.
  - It removes what it installed with `install.sh remove --purge`, pass or fail. It takes the test bed down if it brought it up. It removes its work directory on a pass.
  - Its last line is `PASS`, `PASS, with step N not shown`, or `FAIL in step ...`.
- **The test bed** is `scripts/home-trial/testbed.sh` with `TESTBED_NO_VG=1`: Pebble and BIND on loopback. This slice needs no volume group. `certs-testbed.sh` was not used: it drives a fake node, and this script needs the real one.
- **`examples/home1/`** holds:
  - `edge.json`: the gateway and the tenant `home`;
  - `domain.json` and `wrong.json`: domains, with the test bed's values filled in by the script;
  - `page.json`: the page, 4 lines and 7 fields: image, command and ports; host, to, port and who;
  - `outside.json`: a route under no domain.
- **`install.sh`** gains `--secret-key FILE` (default `/etc/nextgen/secrets.key`) and `--server-flags "FLAGS"`. The server's unit passes `--secret-key ${NEXTGEN_SECRET_KEY} $NEXTGEN_SERVER_FLAGS` from `server.env`. The script passes a key inside its work directory, and `--dns-authority` for the test bed's zone, which is not delegated.

### The second of two passes in a row, from a clean VM
1. **Install.**
   - Three units are active.
   - The gateway runs as `nextgen-gw` with `cap_net_bind_service` only.
   - The secrets key is the file given, mode 0600.
2. **The domain.**
   - The TSIG secret is set from standard input.
   - After `apply`, the self-check passed. Pebble issued `*.trial.example.test` 7 s later, with an expiry, its issuer and `renew_by: ari`.
3. **The page.** Plan shows `certificate (field 7) = "shared"    (default)` and `certificate: shared, *.trial.example.test of domain trial, issued by DNS challenge from 127.0.0.1:14000`, with its limits.
4. **HTTPS.**
   - The first 200 came 2 to 5 s after the apply.
   - curl verified the certificate against the authority's root, with no `-k`, and got the page.
   - The gateway served `*.trial.example.test` with the issued expiry.
   - Port 80 gave `308 https://page.trial.example.test/a?b=1`.
5. **No domain.** Plan refuses `page.example.org` with R0201, the declared domains, and the three fixes in order.
6. **Agent `kill -9`.** 99 requests, sent every 50 ms, all answered. The new agent took back 1 running instance.
   - **Gateway restart.** 42 requests, 0 failed. The first run had 1 failure in 43. The page answers again with the same certificate fingerprint.
7. **Server restart.**
   - 144 requests, 0 failed.
   - After 10 s there was still 1 certificate decision, and no second self-check or order.
   - The page still answered with the same certificate.
8. **A wrong credential.** A second domain, `wrong.trial.example.test`, had a wrong TSIG secret. R0401 was open in 2 s: `add TXT _acme-challenge.wrong.trial.example.test: dns: bad authentication`.
9. **Not shown: removing the route.**
   - `nextgen delete route page --tenant home` exits 2 with `error[P0504] page: delete exists for workloads and volumes only in this stage, not route`.
   - `delete domain trial` is refused the same way, `not domain`.
   - Deleting routes is B's area. The script records this and carries on.
10. **No secrets leaked.** No `PRIVATE KEY` and no TSIG secret appeared in the commands' outputs, the three units' journals or the store, except the agent's own identity key.

`scripts/stage4.sh` passed once after the two runs. The VM was left clean: no units, no user `nextgen-gw`, no `/etc/nextgen`, the test bed's packages purged, and only `table ip tb_nat`. `/run/nextgen/runsc/null-netns` remains.

### What a first-time owner would trip on
- **The route must say `who: public`.** The default, `members`, is refused (R0205) until sign-in is built. So the smallest page has 7 fields, not 6.
- **No deletes.** Neither a route nor a domain can be deleted yet (P0504). A wrong domain stays, retrying with backoff, until it is changed.
- **A refused gateway address shows only in the agent's journal.** When the gateway's address is not one the node holds, the line is `gateway home: address A is not held by this node; not served`. Nothing in the API shows it.
- **Keep a copy of the secrets root key.** It is `/etc/nextgen/secrets.key` by default. Without it a backup's secrets cannot be read.
  - **A key left behind breaks the next install.** If a key file exists and `secrets.sealed` does not, the server refuses to start. Before slice 7's fix, a stage 4 run as root left such a key behind.
- **`--dns-authority` is for the test bed only,** whose zone is not delegated. A real zone is found through its NS records.
- **Pebble makes a new issuing root at each start,** so a curl trust file from an earlier run fails. The trial's Let's Encrypt chain needs nothing extra.

## Build log: a domain below the apex

The owner's trial domain is a subdomain of a zone hosted at Cloudflare. The rule "the declared name must be the zone's apex" blocked it. A domain now takes an optional `zone`.

### What changed
- **The `zone` field.** A string on the domain kind, default empty. Empty means the domain is its own zone, as before. Plan refuses a zone that is not the domain or a parent of it: `zone "other.example.com" does not hold domain d13.example.com`. Plan never looks the zone up.
- **Writing records.** `dnswrite.New` takes the domain and the method's zone. Records are written in the zone, named relative to it: `_acme-challenge.sub` in zone `example.test`. This holds for both shipped methods, in the challenge, the self-check and `debug dns-txt`. The writer still writes only `_acme-challenge.<domain>` or one label below it. A name in the zone but outside the domain is refused.
- **`debug dns-txt`** takes `--zone`, the zone records go in, and `--domain`, the declared domain, which defaults to the zone.
- **`domain check`** finds the zone itself and prints the line to add:

  ```text
  domain www.example.com: in zone example.com, name servers elliott.ns.cloudflare.com, hera.ns.cloudflare.com
    the domain is below its zone's apex: add to the domain object
      zone: example.com
    method: cloudflare
  ```

### The local resolver that answers names under the domain
On the owner's network, the LAN resolver answers every name under the trial domain itself, as a redirect zone. A TXT, SOA or NS lookup for a name under the domain through `/etc/resolv.conf` returns that resolver's own answer, not the zone's.

- **`domain check`** follows delegations down from the top-level domain. It asks the resolver only for the top-level domain's NS records and for name servers' addresses. Each level below is asked of the parent zone's own servers, with recursion off. A referral or answer that names the child means the child is a zone. So the redirect zone cannot hide the real zone. The CNAME check on `_acme-challenge.<domain>` also asks the zone's servers directly; it used to ask the resolver.
- **The wait and the self-check** ask the resolver for two things only: the zone's NS records and the name servers' addresses. The TXT record is asked of each of the zone's servers directly, with recursion off.
- **Checked by reading every resolver call in `internal/dnswrite` and the certificates controller.** No name under the domain goes to the resolver when `zone` is a parent. Two limits remain:
  - With no `zone`, the domain is its own zone, so its NS records are asked of the resolver. Under a redirect zone that answer is wrong. `domain check` shows the `zone:` line to add first.
  - An rfc2136 `dns_server` given as a name under the domain would be resolved through the system. Give an address or a name outside the domain.

### Least privilege for Cloudflare
I read libdns/cloudflare v0.2.2, the version in `go.mod`.
- Every call first finds the zone with `GET /zones?name=<zone>` (`client.go`, `getZoneInfo`). It uses `ZoneToken` when set, else `APIToken`, and needs exactly one zone in the reply.
- Its zone cache is unexported, so a zone ID cannot be handed in. Doing so would mean wrapping its HTTP client.
- The records calls then use `/zones/{id}/dns_records`, which need Zone.DNS:Edit.
- The module's README asks for Zone:Read on all zones. That is more than the lookup needs.

So `domain check` now asks for one token, limited to the one zone, with Zone.DNS:Edit. It says that if the self-check fails with `expected 1 zone, got 0`, the owner should add Zone:Read on that same zone, and never on all zones. Whether Zone.DNS:Edit alone lists its zone through `GET /zones?name=` is not verified. That is inference from certbot's Cloudflare plugin, which documents a DNS:Edit token on one zone. The owner's first test settles it. The two-line form, a DNS token and then a zone token, still works.

### Shown on the test bed, in the dev pod
The bed has a second zone, `example.test`, on the same named, with the same TSIG policy (`scripts/home-trial/testbed.sh`: the zone file, its block in named.conf, and `TESTBED_PARENT_ZONE`). `trial.example.test` stays its own zone, so the domain below the apex is `sub.example.test`. A domain under `trial.example.test` with zone `example.test` would write records that the child zone hides.

`scripts/certs-testbed.sh` step 2b:
- `debug dns-txt set _acme-challenge.sub.example.test --zone example.test --domain sub.example.test` was answered by the zone's server in 0.0 s and cleared in 0.0 s. `dig` found the record in `example.test`.
- `_acme-challenge.other.example.test` was refused.
- The domain `sub` with `zone: example.test` was issued `*.sub.example.test` in 7 s.

The apex case, `trial.example.test`, is unchanged and still passes. Step 4 now counts 2 certificates and 2 self-checks across the restart. `scripts/stage2.sh` step 13 adds the zone refusal and a parent zone that plans.

### Cloudflare: the test to run
Cloudflare stays untested until the owner supplies a token. On the trial VM, with the token alone in a root-only file:

```sh
nextgen domain check <trial domain>
nextgen debug dns-txt set _acme-challenge.<trial domain> --zone <zone> --domain <trial domain> \
  --value nextgen-test-1 --method cloudflare --secret-file <token file> --wait 60s
nextgen debug dns-txt clear _acme-challenge.<trial domain> --zone <zone> --domain <trial domain> \
  --value nextgen-test-1 --method cloudflare --secret-file <token file> --wait 60s
```

- `<zone>` is the `zone:` line that `domain check` prints.
- Pass: `set` prints `answered by` for every Cloudflare server, and `clear` prints `gone from` for each.
- `expected 1 zone, got 0` means the token cannot list its zone. Add Zone:Read on that one zone and run it again.
- Then the domain object gets `zone: <zone>`.

## Build log: C5 (control plane)

This is B's half of C5, "Outbound and names": the field and the protocol. A builds the rules and the resolver on the node.

### Decision 8, for the owner
The recommendation is taken: **(a) a new field, `outside`**, not a wider `calls`. The kind system has no union types, so `calls` stays a list of workload references. Overturning it is a seed change, free before the freeze.

### The field
`outside` is a list of records on the workload, default `[]`, effect `live`:
- `destination` (required): a DNS name, an IPv4 prefix or address, or `internet`.
- `port` (required): 1 to 65535.
- `protocol`: `tcp`, the only value.

```json
"outside": [{"destination": "api.example.com", "port": 443}, {"destination": "192.0.2.0/24", "port": 5432}]
```

It is live: a change reaches the node in a new assignment, with no new placement. The node must apply it to a running instance. It is the workload's last field, after the secret references. A field's identity is its position, so a field placed in the middle renumbers the rest, and stage 1 caught that.

### What plan refuses
Each refusal is on the field `outside`:
- an IPv6 prefix or address: IPv6 egress is not built;
- `0.0.0.0/0`, with the fix `write internet`;
- a prefix that overlaps 0.0.0.0/8, loopback, 169.254.0.0/16 (link-local, where cloud metadata listens), multicast or 240.0.0.0/4;
- a prefix with host bits set, with the canonical form to write;
- a wildcard name, and anything that is not a name of two labels or more;
- the same destination and port twice;
- more than 32 entries;
- a protocol other than `tcp` (the kind's enum).

Private prefixes are allowed. Naming one is the owner's explicit choice to reach something on the LAN. `internet` never reaches them.

### The protocol: version 8
Version 7 is the secrets delivery's (`Assignment.secrets`). This change takes 8. 7 is not pinned here, because it has not landed. Whichever lands second re-pins 8 over both. The binary speaks 8 only.

`Assignment.outside` is a list of `Outside`, one per declared destination, sorted into its kind:

| Field | Values |
|---|---|
| `kind` | `name`, `prefix` or `internet` |
| `destination` | a lower-case name with no trailing dot; a canonical IPv4 prefix (an address is sent as `/32`); or `internet` |
| `port` | 1 to 65535 |
| `protocol` | `tcp` |

What the node does with each kind, as the schema's comment states it:
- **name:** the node's resolver answers it, and only declared names, with A records only. Each answer's addresses join the instance's allow set for the answer's TTL, on that port.
- **prefix:** the prefix joins the allow set on that port.
- **internet:** public IPv4 addresses only, on that port. Never private, shared (100.64.0.0/10), loopback, link-local, multicast or reserved ranges, and never the node's own addresses.

An empty list means the instance reaches nothing outside. The fake node prints each instance's destinations, `outside up/0: name api.example.com:443/tcp, prefix 192.0.2.7/32:5432/tcp`.

### Shown
`scripts/stage2.sh` step 15:
- plan refuses IPv6, a prefix of 0, link-local, host bits, wildcards, a duplicate and UDP;
- the fake node receives both destinations;
- a live change to `internet` reaches the fake node with no new placement.

### Runs
`scripts/stage1.sh`, `scripts/stage2.sh` (steps 1 to 15) and `scripts/certs-testbed.sh` passed in the dev pod. They ran on HEAD plus this change and the domain change. The shared tree held the secrets rework mid-edit, and its seed did not compile.

### Left for A
The node half: forwarding and masquerade for the pool, a default IPv4 route in each instance, the allow sets, and the resolver on the pool's first address. The default route and resolver can be set for every instance. With an empty allow set nothing passes, so a live change needs no restart.

## Build log: secrets model

The first build's secrets now follow the model in `docs/design.md` ("Secrets"): a secret is a set of named fields, a version covers all of them, and the version a consumer runs is a recorded decision.

### Built

**The model.**
- A secret has named fields. A one-value secret has one field, `value`. A field's name matches `[A-Za-z_][A-Za-z0-9_.-]{0,62}`, so it can be a file's name or a variable's.
- The store holds, per version: its number, who set it (and the agent beside the person, when one acted), when, how (`set`, `generated` or `imported`), the fields' names, and when its value was destroyed or last revealed and by whom. It never holds a value.
- The sealed provider stores a version's fields together under one address, `tenant/name/version`. It keeps the key id, the random nonce, the address as authenticated data, and every check the review fixes added. Limits: 64 KiB a field, 256 KiB a version, 64 fields.
- The sealed file's format is now 2. A file of format 1 is refused at start with a line that says to start a fresh store directory. Nothing is converted: the secret kind's fields changed too, so a store from before this change does not open either.

**The command line.** `nextgen secret`:

| Command | What it does |
|---|---|
| `set NAME [FIELD \| FIELD=@FILE \| FIELD=- ...]` | Changes the fields named and carries the rest forward. A bare field reads a hidden prompt on a terminal, or stdin when piped. No argument means the field `value`. |
| `unset NAME FIELD` | A new version without the field. |
| `generate NAME [FIELD]` | 32 characters from A-Z, a-z and 0-9, about 190 bits. The reply states both. The value is shown to nobody. |
| `import NAME --env-file F` | One field per `KEY=value` line. Blank lines and `#` lines are skipped, `export ` is dropped, one pair of matching quotes is removed, a repeated key is refused. |
| `show NAME`, `list` | Fields, versions, who made each and how, what uses each version, and `revealed: never` or when and by whom. Never a value. |
| `reveal NAME [FIELD] [--version N]` | Prints one value to stdout and a sentence to stderr. Recorded on the version. |
| `roll NAME` | Moves every consumer that is not held to the latest version. |
| `destroy NAME --version N` | Removes the value and keeps the record. |

- `FIELD=text` is refused with `S0401`. The refusal names the three ways to give a value and does not repeat the text.
- One trailing newline is removed, and the reply says so: `field password: set, 49 bytes, 1 trailing newline removed (--exact keeps it)`. `--exact` keeps every byte.
- `--plan` shows the plan and writes nothing. `--json` gives every reply a structured form.
- **A set never compares with the value held.** Every set is a new version, also of the same bytes, and the plan says so. See "The guess through plan" below.

**Pins as recorded decisions.**
- A workload declares `secrets`: each entry names a `secret`, an optional `field`, an optional `version`, and where it lands (`deliver`, `path`, `variable`, `mode`, `user`).
- Admission records `secret_versions` on the workload, a map from secret name to version. For each secret it is the declared `version` (a hold), else the version already recorded, else the latest. Applying a workload again does not move it. An author who writes `secret_versions` is refused (`P0505`).
- `secret set` is one changeset: the new version and every consumer that moves. The plan lists each one and what it does to instances: `~ workload api: app 4 -> 5; restarts instance api/0 at a new placement generation`, and `= workload held: held at 4 (declared); latest is 5; does not move`.
- `--stage` writes the version and moves nobody. `secret roll NAME` moves them later, with a plan.
- A workload's own plan says `secret app: held at 4 (declared); latest is 6`, or for one left behind by a staged set, `runs version 5 (recorded); latest is 6; nextgen secret roll app moves it`.
- Plan refuses a secret that does not exist (`P0501`), a field the version lacks (`P0502`), a version that does not exist or whose value is destroyed (`P0503`), and a malformed reference (`P0504`).
- `destroy` is refused while anything runs the version (`P0506`). The check is in admission's turn, so a workload cannot take the version in the same instant.
- A domain records the version of its DNS secret the same way, in `secret_versions`. The certificate controller reads the recorded version. A `secret set` in the root tenant moves the domain in the same changeset, and the plan says nothing restarts. The certificate's own private key already was a recorded version (`key_secret`, `key_version`).

**Reveal and agents.** The server refuses `reveal` to a token made for an agent (`token add --person P --agent A`) with `S0403`, at the API and not only in the command. A reveal is a changeset by the person, so it is in the secret's history.

### The guess through plan
An independent check of level 1 found that whoever may set a secret could confirm guesses of its value. `secret set --plan` answered `unchanged` for the value held and a new version for any other, at about 0.33 ms a guess, and a plan leaves no record. The earlier fix closed this only for a caller who may not set. Agents are refused `reveal`, so this was the one way an owner's agent could learn a value of low entropy.

The fix: the server compares nothing. The reply has no `unchanged` form, and the code path that read the held value to compare it is gone. Before and after, with the owner's agent planning the value held and then a wrong one:

```text
before   right guess: unchanged: secret root/db is already these values, version 1; nothing would be written and nobody moves
         wrong guess: secret root/db: would be version 2
after    right guess: secret root/db: would be version 2
         wrong guess: secret root/db: would be version 2
```

`scripts/stage2.sh` step 14 holds it: through the API, with the agent's token, the value held and a wrong value of the same length get the same reply, apart from the second they were asked in.

- **The cost.** Setting the same value again makes a version and moves the workloads that are not held, which restarts their instances. The plan shows the moves first, and `--stage` writes the version without them.
- **What is left.** A set that carries fields forward is refused when the whole version would pass 256 KiB, so a writer can learn the total size of the fields it did not name, by offering large values. That is a size, not a value.
- **Not built:** a comparison kept for a person at a terminal, or one that is recorded and rate-limited. Both leave a comparison in the server, and the server cannot tell an agent that holds a person's token from the person.

### Shown
In the dev pod: `scripts/stage1.sh`, and `scripts/stage2.sh` steps 1 to 16. Step 16 is new and covers every item above against the fake node. Steps 10 and 14 were changed to the new text and the new request body. The hidden prompt was run once by hand through a pseudo-terminal on the laptop: the typed value was not echoed, and reveal returned it.

### Not shown, and limits
- **An agent with its person's token is a person.** The server tells an agent from a person by the token's type. Nothing stops an agent that holds a person's own token from revealing. The honest claim is: a reveal is always recorded, and a token made for an agent cannot reveal.
- **Reveal follows the store's writer rule.** Only the secret's writer can reveal it. An owner cannot reveal a secret a controller wrote, such as a certificate's private key.
- **The node connection is plain HTTP in this build.** Values travel in the clear between the control plane and the node, as certificate keys already do.
- **`scripts/certs-testbed.sh` ran to the end of step 4 only.** Steps 1 to 4 passed in the dev pod after the certificate controller's change: the self-check, both issuances, the wrong TSIG secret's `R0401`, and the restart. The change is one read, the DNS secret at the domain's recorded version in place of the latest. The script's later steps, which another change was adding at the time, did not run, so its own check that the TSIG secret is in no file was not repeated.
- **Any writer in a tenant can run a workload that reads any of the tenant's secrets.** Reveal is for the secret's writer; delivery is for the tenant.
- **A domain declared before its secret exists** records no version. The first `secret set` of that name in the root tenant records it. Until then the controller says to set the secret, as before.
- **Field names are one comma-joined string** in a version's record, because the type system has no list inside a record.
- **The versions list grows without bound.** Each `set` and each `destroy` adds or marks a record; nothing trims it.
- **The provider's address is the secret's name, not its identity.** A secret deleted and made again under the same name starts at version 1 over the old address. This was raised before and is not addressed here.

### Choices for the owner
- **Every set is a new version**, as above. The other way is a comparison for some callers only.
- **A clean break** for the sealed format and the store, with a refusal that says what to do, and no converter.
- **The trailing newline goes by default** for every `set`, the DNS secret included. Before this, every byte was kept and the DNS writer trimmed.
- **A new reference takes the latest version, staged or not.** Staging holds back the consumers that already run the secret, not ones declared afterwards.
- **`/v1/secret/set` is gone.** The API is `/v1/secret/plan`, `apply`, `reveal`, `show` and `list`.
- **Replies name the secret by tenant path**, `secret root/t/db: version 1`. `scripts/home1.sh` checks for the old text `secret tsig: version 1` and needs that one line changed.
- **The file's mode is one of 0400, 0440 and 0444**, checked by plan. A secret's file is never writable or executable.

## Build log: C3

Delivery of a secret to a workload: the node half of the secrets model above.

### Built

**The declaration.** Each entry of a workload's `secrets` says where the secret lands.

| Field | Meaning |
|---|---|
| `deliver` | `file` (the default) or `environment` |
| `path` | With `field`: a file that holds the field's raw bytes. Without: a directory with one file per field, named as the field |
| `mode` | `0400` (the default), `0440` or `0444` |
| `user` | The files' owner. Absent: the user the image's process runs as |
| `variable` | For `environment` with `field`: the variable's name. Absent: the field's name. A whole secret gives one variable per field |

The plan states it: `secret db field password: version 1, a file at /run/secrets/db-password, mode 0400, owner the user the image's process runs as, read-only, in memory`. Environment delivery is flagged in one line per workload: `environment: 1 secret values are delivered as environment variables (DB_PASSWORD), which leak into logs and crash reports`.

**The protocol.** `Assignment.secrets` is a list of `SecretDelivery`. It was written as version 7. Version 8 landed first with `Assignment.outside`, so 8 is pinned over both and the binary speaks 8 only. 7 is pinned for the record and no binary spoke it alone.

| Field | Values |
|---|---|
| `secret`, `version` | The name, and the version the store recorded for the workload |
| `field` | One field, or empty for the whole secret |
| `deliver`, `path`, `variable` | As declared |
| `mode` | The permission bits as a number: 256 is 0400 |
| `user` | The owner, or -1 for the user the process runs as |
| `values` | A list of `field` and `value`: raw bytes, base64 in the frame's JSON |
| `error` | Why the control plane could not read the version. It holds no value. The node does not start the instance and reports this as its start error |

- Values are sent only in the assignment set of the node that runs the instance.
- The session remembers the last set it sent as a SHA-256 digest, not as a copy.
- The fake node prints names and sizes, `secret api/0 generation 2: db version 3 (password 12 bytes) as file /run/secrets/db mode 0400`, and drops each value before it writes its state file.

**The node.**
- The agent mounts one ramfs at `/run/nextgen/secrets`, mode 0700, owned by root. A ramfs lives in the page cache and is never written to swap. The agent refuses to write a value anywhere that is not that ramfs.
- Each execution with secrets has a directory there, named for the execution. Its files are written with the declared mode and owner.
- **How a value reaches the sandbox under `runsc`:** each file or directory is a read-only OCI bind mount of the ramfs path. `runsc`'s gofer process serves it to the sandbox's kernel. A write from inside is refused.
- **For the environment,** the `config.json` that carries the values is written in the execution's ramfs directory, with an absolute path to the root filesystem, and `runsc` is given that directory as its bundle. The bundle's own `config.json` on disk never holds them.
- The execution's record on disk holds the assignment without values, so adoption after an agent restart still works. The agent zeroes its own copy once the sandbox has started, or has failed to.
- The directory is removed when the execution is cleaned up. `agent clean` and the orphan sweep remove one whose execution is gone. A reboot empties the ramfs.

### Shown on a real node
`scripts/secrets-node.sh`, in the laptop's VM under `runsc`, passed twice in a row. Its first run stopped at step 5 on the script's own count, taken while two instances were still restarting; the script now waits for them. The node binary was built from a private copy of the tree, because other changes in the shared tree were mid-edit. Every value held one random marker, and the script searched for it raw and as base64.

1. Four workloads read version 1. Each printed the SHA-256 of what it read, and the script compared. The file was mode 0400, owned by the process's user, and a write was refused. A whole secret was a directory (0550) of two files (0440, user 1000). One workload read a variable.
2. `secret set --plan` named the two workloads that would restart and the one held. The set restarted them at generation 2 on version 2. The held one stayed at generation 1.
3. `--stage` moved nobody for 3 s. `secret roll` moved them, with a plan first.
4. An agent's reveal was refused. A person's was recorded and `show` printed it.
5. **Where the values were, with four instances running:**
   - the agent's ramfs: 5 files, as meant;
   - the store, its kept log, the sealed file, the server's and the agent's output, the agent's records, bundles and kept instance logs: none;
   - every process's `/proc/PID/cmdline` and `/proc/PID/environ` on the node: none;
   - `runsc`'s state directory `/run/nextgen/runsc`, a tmpfs: **one file, the saved spec of the instance that takes its secret in the environment.** File delivery leaves nothing there;
   - the image cache, `/var/log`, `/etc`, `/tmp`, `/var/tmp`, `/var/lib/nextgen` and the boot's journal: none.
6. After the workloads were deleted, the ramfs was empty and nothing under `/run/nextgen` held the marker.

`scripts/stage4.sh`, all steps, passed in the same VM with the same binary, so the agent's change did not break an instance without secrets, nor adoption of one.

### Not shown, and limits
- **The connection to the node is plain HTTP.** A value crosses the network in the clear. On one machine that is loopback. Across machines it needs the transport security that the node protocol does not have yet.
- **Environment delivery puts the value in `runsc`'s saved spec on a tmpfs,** and a tmpfs can be written to swap. The test machine had swap on. This is one more cost of the opt-in.
- **The agent's own memory is not locked.** Between receiving a value and starting the sandbox, a node with swap could write the agent's pages out. Each sandbox's cgroup has swap off.
- **Memory was not searched:** not the page cache after a file is removed, not a core dump of the agent or the sandbox.
- **Delivery uses the node's session, not the workload's identity,** and there is no local socket. The design names both. They need workload identity, which this build does not have.
- **A running instance keeps its files if the secret's value is later lost.** A version in use cannot be destroyed, so this needs a lost sealed file.
- **The control plane reads and opens each value again at every assignment check** of a node that runs it. That is a decryption in memory per ping, with no disk read.
- **Not run:** an agent restart with secrets in place (adoption), a failed start's clean-up, a control plane that cannot read a version (the `error` path), and a node reboot.

### Choices for the owner
- **ramfs, not tmpfs,** for the node's copy, because a ramfs is never swapped. It has no size limit of its own; the limits on a version bound what an instance can hold there.
- **The default owner is the user the image's process runs as,** read from the image's configuration.
- **Three modes only.** Group and world read are allowed, because an image may drop to another user after start.
- **A secret that cannot be read stops the start** with the reason. The instance is never started without it.

## Build log: deletes, the gateway report, volume replace, backup, and three level 1 defects

### Built
- **Routes and domains can be deleted.** `nextgen delete route NAME --tenant T` plans "serving stops: HOST is dropped from its gateway at each node's next assignment". `nextgen delete domain NAME --tenant root` plans that renewal and the DNS self-check stop, that the certificate decision stays on record, and that the key's secret `tls-NAME` is left behind, with every version, for `secret destroy`. A deleted domain's retries end, and its open diagnosis ends `retired`.
- **No change to the domains may leave a served route without a certificate.** One check runs for every changeset that puts or deletes a domain. It compares, for every route, the domain whose certificate serves it before and after. A route left with none refuses the delete (R0407) or the change (R0408), naming the routes. A route that moves is named in the plan.
- **A domain's certificate names the domain and its wildcard,** `*.D` and `D`. A host is served by the longest domain whose certificate names it. The node keeps a route on the certificate it has until the new domain's certificate exists (`view.NodeCertificates`). Before this, declaring a domain at a served route's host took the route off its gateway, silently. A certificate recorded with the wildcard alone is ordered again once, at the next pass.
- **Renewal works.** The update row that recorded a renewed certificate carried `domain`, which is set when the certificate is made, so every renewal was refused (P0203). The certificate was thrown away, and each retry left one more key version that nothing names. The update now leaves `domain` out. An issued certificate whose decision is refused is kept in memory and recorded again without a new order, while the domain is unchanged and the certificate unexpired. A restart forgets it, leaving one key version that nothing names. Those versions are for `secret destroy`.
- **A wrong zone is not reported as a wrong credential.** When a DNS write fails, the controller asks the RFC 2136 server for the zone's SOA. A domain below its zone's apex, declared without `zone`, reads: "nz.example.test is not a zone: it is inside zone example.test, which SERVER serves; set the domain's zone to example.test (… the credential is not known to be at fault)". Bind answers such a write NOTAUTH, which the TSIG client reports as "bad authentication".
- **The node reports its gateways** (`Report.gateways`: name, `served` or `refused`, and the error), part of node protocol version 8. `nextgen node NAME` prints them. A gateway at an address the node does not hold shows as refused there, not only in the agent's journal.
- **`nextgen volume replace NAME --empty --tenant T [--plan]`** acknowledges a lost pinned volume. It is refused without `--empty`, refused for a volume that is not pinned and fixed on a node, and refused while the volume's node has a session and reports the volume made or attached. Its plan says the data on the old node is gone and nothing copies or restores it. It also names the workloads that start empty, on the node their next placement chooses, and says the old node is no longer sent the volume. It writes the volume's new field `replacements`, one higher. The instances controller then fixes the volume again on the new node, recording `replacement` on its `volume_node` row.
- **Backup and restore of the control plane:** `scripts/home-trial/backup.sh` and `restore-drill.sh`. `nextgen-backup.service` and `nextgen-backup.timer` run the backup hourly. `scripts/backup-drill.sh` tests both against a server taking writes.

### How the backup is consistent
The server first takes a snapshot. Every file is then copied either whole or as a prefix:
- A snapshot's data is renamed in complete before its `.snap` is written, and the copy is checked against the size and SHA-256 the `.snap` records.
- A sealed segment is never written again.
- A live segment is only appended to. Every record has a CRC, so a record cut by the copy is a torn tail. The server cuts that tail at start, as after a power cut.
- `nextgen log verify` checks the copied chain, and the copy is kept only if the log runs on from the snapshot without a gap.

The copy is therefore the store at one index: the state a crash at that moment would leave.

The live segments must be copied. The server refuses to start from a snapshot alone, because the log's hard state is in them: "the hard state's commit 0 is below the log snapshot". `secrets.sealed` is replaced by rename, and it is copied after the log, so it holds every version the copied log names.

The backup never copies the root key. It refuses a target that would hold the key, or a target inside the store's directory, and it checks that no copied file equals the key.

### Shown
- **`scripts/stage2.sh` step 17:**
  - the route delete;
  - the domain delete refused while the route falls under it, then planned and done;
  - the diagnosis of a failing domain ends on delete, and no more attempts follow;
  - a gateway at 192.0.2.99 reported refused by the fake node.
- **`scripts/stage2.sh` step 18:**
  - `volume replace` refused without `--empty`, and while the node reports the volume attached;
  - after the node is removed, the plan, then the workload placed on another fake node with the volume made empty.
- **`scripts/certs-testbed.sh`:**
  - **4b:** the domain delete's plan.
  - **4c:** the zone named instead of the credential, then the wrong domain deleted and its retries ended.
  - **4d:** a domain declared at a served route's host. The plan names the move, and every assignment keeps the route with a certificate until the new one arrives.
  - **4e:** a second Pebble issues certificates valid for 150 s. The first, for a route at the domain's own host, had not_after 04:47:46 and renew_at 04:45:54 (ARI). The renewal was recorded as an update, and the fake node received the new certificate, valid to 04:48:24, before the first expired.
- **`scripts/backup-drill.sh`:**
  - A writer added a volume and a secret in turn. 31 pairs were written when the backup began, and 82 by the end.
  - The restore came up at index 73, with volumes v1..v34 and no gap, and all 33 secret versions opened.
  - Both refusals of a target worked.
  - A restore whose sealed file was older than its store was reported as not whole: the version did not open, and R0501 was open.

### Not shown, and limits
- **Running `volume replace` on a live node does not move an instance** still placed there that reports the volume missing. A hand-written change to `replacements` bypasses the API's check of the node's report. What the agent does with data left on a returning node is not decided.
- **The backup is not encrypted.** It holds the store, which has no secret values, and the sealed file, which is useless without the key. It does hold the node key. `owner.token` and `agent.env` are not copied. The token file is copied with `cp`, so a `token add` during the copy could tear it.
- **The restore drill opens values with `secret reveal`, after the server already takes changes,** and each reveal is recorded. The check the design asks for, where restore asks for the key and opens every value before taking changes, belongs to the secrets work.
- **A gateway that the node refuses shows in `nextgen node`, but opens no diagnosis on the gateway object.** That needs gateway diagnoses in the seed, and a controller that opens and ends them from the in-memory report, as R0112 does from volume evidence.
- **Not run on the real node:** the verifier's two scripts. The test bed cases above reproduce them with the fake node.

## Build log: four defects from the level 1 re-check

### Built
- **A route is never left waiting for a certificate that is not issued (R0409).** For every route, the check that runs on a changeset that puts or deletes a domain now asks which domain's issued, unexpired certificate serves the route before the change, and which would after it. A route served now that would have none after is refused: "this change to domain D cannot be made yet: ROUTE would move to domain OTHER's certificate, which is not issued, and would not be served until it is". The help says to declare the other domain first and wait for its certificate. This covers deleting the outer domain while the inner one has no certificate, and one changeset that declares the inner domain and deletes the outer. A refusal was chosen over deferring the delete, since nothing in the store holds a deferred delete today.
- **A changed DNS set-up is self-checked at once.** The plan of a domain change to `dns`, `certificates_dns`, `credential`, `certificates_credential`, `dns_server`, `dns_key_name` or `zone` says: "the DNS set-up changes (FIELDS): the controller self-checks it at once after the change, and a failure opens R0401 on the domain; the current certificate stays until T, and its renewal at T works only with the new set-up". Plan writes no DNS records, so the check runs in the certificates controller: it self-checks a domain whose set-up differs from the one that last passed, even while its certificate needs nothing. A failure opens R0401 at once and retries with the usual backoff; a pass ends an open R0401. After a server start, a domain changed since its certificate was recorded is checked once; the others are not.
- **A host is never served an expired certificate while another valid one names it.** The node's certificates are chosen among those valid now, longest domain first. Only when no covering domain has a valid certificate is an expired one sent, as before.
- **A deleted domain's certificate ends.** The certificates controller updates it: it names no host, holds no chain and has no renewal time. The serial, issuer, dates and the key secret it used stay on record. A domain declared again under the same name takes that record over at its first issue, so `get certificate NAME` shows one certificate. The delete's plan says so, and names the key's secret as left behind, with the command: `nextgen secret destroy tls-NAME --version N --tenant root`, once per version.
- **A renewal time is never earlier than a third of the certificate's life from now** (or from not-before, if later). The authority's renewal information on a 150 s certificate named a time already past, so the controller ordered again seconds after the first issue. The decision's reason says when the floor was used.

### Shown
- **`scripts/certs-testbed.sh` 4b:** after `delete domain sub`, its certificate names nothing and holds no chain; its serial stays.
- **4f:** a route `deep` served with the zone's certificate. A changeset that declares domain `deep.ZONE` and deletes the zone's domain: R0409, naming the route. The inner domain declared without its zone, so its self-check never passes, then `delete domain`: R0409, and the route is still served with the zone's certificate.
- **4g:** the 150 s domain's zone changed to a wrong one. The plan names the change. R0401 opens seconds after the apply, not at renewal. At the inner certificate's expiry, the route moves to the zone's valid certificate.
- **On the test VM,** with the level 1 installation (`scripts/home1.sh` to its step 4) and the test bed's Pebble at 150 s, the verifier's three scripts each printed HELD:
  - `level1-takedown.sh`: 200 after the domain was declared at the route's host.
  - `level1-outer-delete.sh`: `delete domain outer` refused with R0409, naming `root/home/inner`; the host still answered 200.
  - `level1-renewal.sh`: the page answered with a verified certificate after the first one expired.
  - The renewal floor was used once in that run. The VM was left clean.
- `scripts/stage1.sh` and `scripts/stage2.sh`: PASS.

### Not shown, and limits
- The set-up self-check after a change writes one TXT record per change; it does not run at plan time, so a wrong zone is still accepted, and is reported seconds later.
- A route on a domain with no valid certificate at all is still sent the expired one. Whether serving nothing is better is for the owner.
- The certificate record of a deleted domain is ended by the controller, a few seconds after the delete; until then the node is not sent it anyway, since the domain is no longer declared.

## Build log: the trial VM

A fresh install on a stock amd64 machine: Ubuntu Server 24.04.5, kernel 6.8, 2 vCPU, 3.9 GiB, under Hyper-V with nested virtualisation, and an empty second disk of 40 GiB.

### Prerequisites
- **From the distribution's archive.** `scripts/stage4-vm.sh install` adds skopeo, umoci, nftables, iproute2, bzip2, curl and ca-certificates. It took 16 s. python3, openssl, lvm2 and bind9-dnsutils were already in the stock image. The test bed adds bind9 and bind9-utils.
- **Downloads.**
  - gVisor release 20261130.0 from storage.googleapis.com, checked against its SHA-512.
  - Pebble, from GitHub, fetched by the test bed.
- **The volume group.** `pvcreate /dev/sdb` and `vgcreate nextgen /dev/sdb`.

### Results
- `scripts/stage4.sh`: PASS in 109 s.
- `scripts/home1.sh`: PASS in 55 s, and again in 44 s.
  - The first 200 came 2 s after the apply.
  - Across the agent's `kill -9`: 103 requests, 0 failed.
  - Across the gateway's restart: 45 requests, 1 failed, the longest gap 125 ms.
  - Across the server's restart: 152 requests, 0 failed.
  - The laptop VM's runs were not timed as a whole, so there is no comparison. Each step's timings match slice 9's.
- **The sandbox platform is systrap.** `/dev/kvm` exists, but the agent passes no `--platform`, so runsc uses its default.
- **Memory at rest,** with the page and the counter running, from each unit's `MemoryCurrent`:
  - the server: 16 MiB;
  - the agent: 37 MiB, which includes the two instances' supervisors;
  - the gateway: 5 MiB.
  - Resident sizes: the server 31 MiB, the agent 19 MiB, the gateway 16 MiB, each supervisor 15 MiB. The machine used 507 MiB of 3.9 GiB in all.

### What broke, and the fixes
- **runsc.** Release 20261130.0 publishes no bare `runsc`, only `gvisor.tar.bz2`. Its runsc also needs the sidecars in `gvisor-bin/` beside it (139 MB). Without them every sandbox failed with `sidecar "gvisor_sentry" not usable`. `stage4-vm.sh` now falls back to the tarball and installs both.
- **BIND under AppArmor.** Ubuntu's profile for `named` let it read nothing under `/var/tmp`, so the test bed's `named` stopped at once with `named.conf: permission denied`. The test bed now keeps its DNS files in `/var/lib/bind/ng-testbed`, with a link from its own directory. `down` removes them.
- **`home1.sh` step 2** expected `secret tsig: version 1`. The secrets work changed the reply to `secret root/tsig: version 1`.
- **`home1.sh` step 9** now needs both deletes to pass. Before, a refused delete was only "not shown".
- **`install.sh remove` left things behind.**
  - The `nextgen0` device kept one address per node identity. A new installation or a stage 4 run brings a new identity. An ordinary restart of the agent leaks nothing, since the node keeps its address.
    - The agent now removes every other address from `nextgen0` once its own is in place.
    - `remove` deletes the device.
  - `remove` also unmounts runsc's `null-netns` and the secrets' ramfs, and removes `/run/nextgen`.
  - After the last run, nothing of the installation was left: no units, no `/etc/nextgen`, `/var/lib/nextgen`, `/run/nextgen` or `nextgen0`, and no nft table.
  - For `STAGE4_VM`, once it is free: `install.sh remove --purge`, or by hand `ip link del nextgen0; umount /run/nextgen/runsc/null-netns; rm -rf /run/nextgen/runsc`.
- **The backup.** `install.sh` installs B's `backup.sh` to `/usr/local/lib/nextgen` and both of its units. It writes `/etc/nextgen/backup.env` with an empty `NEXTGEN_BACKUP_TARGET`, and enables the timer. `remove` takes them away again.
  - While the target is empty, each hourly run fails at its argument check and copies nothing. The unit is then left marked failed. An `ExecCondition` that skips the run while the target is empty would keep it quiet; the unit is B's.

## Build log: C2

Restart after a power cut. The order at boot:
- the server starts first;
- the agent follows, and mounts volumes before it starts anything;
- the gateway serves once the agent has given it state;
- the store rebuilds after an unclean stop.

### What was built
- **The units' order.**
  - The agent: `After=nextgen-server.service network-online.target lvm2-monitor.service`.
  - The gateway: `After=` and `Wants=` on the agent and `network-online.target`.
  - The agent takes nothing from the server until it has been welcomed. The gateway serves nothing until the agent's first snapshot.
- **Volumes at start.** When a volume's device is missing, the agent activates the logical volume (`lvchange -ay`) before waiting for udev. Its log names each volume it mounts.
- **The installation reaches the disk.** `install.sh` runs `sync` before it starts the units, and again at the end of `remove`.
- **The image cache survives a cut.**
  - After a pull, the agent syncs the cache's file system.
  - Before an image is used, the agent checks it: the layout's files must parse, the manifest must match its hash, and every blob must have its recorded size.
  - A damaged cache is emptied, and its images are pulled again.
- **`scripts/home2-powercut.sh`** runs from the laptop. **`scripts/home2-node.sh`** runs on the machine.
  - It refuses `STAGE4_VM` by name, by ssh target and by the remote host's name.
  - It sets up the test bed, an installation, a domain with its certificate, the page, and a counter on a Pinned volume. The counter's CGI appends each value and runs `sync -d` before it answers.
  - It then cuts power six times: with `echo b > /proc/sysrq-trigger`, and with `Stop-VM -TurnOff -Force` and then `Start-VM` on the hypervisor. Each kind is cut three times: idle, during applies (each acknowledged one recorded on the laptop, at most 400 a cut), and during a burst of counter writes.
  - After each cut it checks:
    - every acknowledged store write is there;
    - the counter has no gaps and holds the highest acknowledged value;
    - the page is served with the same certificate fingerprint, and there is one certificate decision;
    - both workloads are ready again;
    - the server recorded `execution N lost: node node-1 restarted ... restart at once`.

### Results: PASS, 6 cuts in a row, nothing lost
| Cut | New boot | Page back | Counter back | Acknowledged in the cut |
|---|---|---|---|---|
| sysrq, idle | 5 s | 7 s | 8 s | none |
| sysrq, applies | 6 s | 8 s | 8 s | 214 store writes |
| sysrq, burst | 6 s | 7 s | 8 s | 74 counter values |
| hypervisor, idle | 66 s | 68 s | 69 s | none |
| hypervisor, applies | 71 s | 71 s | 71 s | 400 store writes |
| hypervisor, burst | 67 s | 69 s | 70 s | 756 counter values |

- All 614 acknowledged store writes and all 830 acknowledged counter values were there after every cut.
- The certificate stayed the same, with 1 decision throughout.
- No cut needed a hand.
- Most of a hypervisor cut's time is the machine's own boot.
- **A secret's file after a cut.** A workload with a secret file was served over a route, then cut with sysrq.
  - The file came back with the same value 3 s after the machine answered.
  - The value was in no file under `/var/lib/nextgen`, `/etc`, `/var/tmp`, `/var/log`, `/root` or `/home`, and in no journal line.

### What the cuts found, before the fixes above
1. **The installation itself was lost.** The first cut came 17 s after `install.sh`. The three unit files, `/usr/local/bin/nextgen`, `owner.token` and `server.env` were all empty after it. systemd read the empty units as masked, and nothing started at boot. Fixed with `sync`.
2. **The image cache was damaged, and the workloads never came back.** `index.json` and `oci-layout` were empty, so every pull failed with `skopeo copy: initializing destination ...: EOF`. The instances retried with backoff for good. skopeo does not sync what it writes. Fixed in the agent as above.
3. **The server would not start with 3,459 tenants (B's area).** An earlier run's apply loop wrote some 3,000 tenants during one cut, because the hypervisor's ssh stalled. After that cut, every start of the server ended with `kind 01a2592a-...: store: the read passed its budget: more than 10000 rows`. That kind is `tenant`, with 3,459 rows; its history had 3,459 rows and outcomes had 3,472.
   - This is not damage from the cut: the store rebuilt, and its last stop read `clean` on later tries. Any restart at that size would fail the same way.
   - No acknowledged write was lost: a copy of the store held all 3,280 acknowledged tenants, plus 177 more whose acknowledgements never reached the laptop.
   - The loop is now capped at 400 a cut.
4. **Instance logs** of executions lost in a cut can be empty. They were never acknowledged, and the server's record of the loss is what counts.

### Not shown
- A WebSocket on a removed route, and the gateway taking a renewed certificate with no failed requests. Both wait for the next round on the node, now that deletes and renewal exist.

## Build log: a store past 3,000 tenants would not start

The trial machine's power-cut runs found it (C2's third finding above): a server whose store held about 3,460 tenants failed every start with `store: the read passed its budget: more than 10000 rows`. The read was the controllers' first scan at start (`view.Workloads`, which walks every tenant through `view.Tenants`), held to `store.DefaultBudget`, the 10,000-row budget that protects the server from a person's read. The sessions' assignment build (`view.NodeVolumes` walks every tenant), the secrets service's checks and admission's plan of a route or domain delete walk every tenant the same way, and would have failed at the same size.

What changed:
- **The server's own reads use `store.ScanBudget`** (10,000,000 rows, 60 s): start-up, the controllers, the sessions, the secrets service and admission. A person's reads through the API keep `DefaultBudget`. A person's read that walks every tenant can still pass it; it fails with an error, and nothing else stops.
- **A tenant budget, held at plan time.** Admission refuses a changeset that would take the live tenants past `--tenant-budget` (20,000 by default, the root included) with `P0604`, so the bound is met when the write is planned and never at the next start.
- **Every kind's name index now covers every row.** Object kinds had a unique index on `(tenant, name)` over live rows only. SQLite cannot use a partial index for `View.List`'s query, which does not name the state, so each list of one tenant's objects read the whole table: a walk over every tenant was quadratic, and a start with 19,000 tenants took 22 s. The index is now `(tenant, name, CASE WHEN state = 0 THEN 0 ELSE id END)`, unique, which keeps live names unique and serves the list. Decision kinds with an indexed field (`volume_node`, `instance`, ...) had no tenant index at all; they now have both, six schema objects in place of five. A store made before this change keeps its old indexes: still slow at that size, but it starts.

Measured on the laptop (Apple silicon, one member):

| Tenants | Start before | Start after |
| --- | --- | --- |
| 3,600 | fails (budget) | 1.4 s (ScanBudget, old index) |
| 5,000 | not run | about 1 s (stage 1, step 13) |
| 19,001 | fails (budget) | 22 s with the old index, 2.7 s with the new one |

The largest store tried held 19,001 tenants (33 MB); the twentieth changeset of 1,000 was refused with P0604 at 19,001 of 20,000. Applying them took about 9 s. Stage 1's step 13 shows it in about 4 s: 5,000 tenants under a budget of 5,001, the next one refused with P0604, a restart that serves in about 1 s, and a workload committed in the last tenant.

Not done: paging the walks instead of one large read. The sessions' and controllers' walks still read every tenant on every scan; the tenant budget bounds that cost, and the time per scan at 20,000 tenants was not measured. Workloads, volumes and other objects have no count budget of their own yet: a store would pass the scan budget's 10,000,000 rows only far beyond any size tried here.

The backup unit: `nextgen-backup.service` now has `ExecCondition` testing that `NEXTGEN_BACKUP_TARGET` is set, and reads `backup.env` only if it is there. With no target the hourly run is skipped and the unit stays inactive; a configured run that fails still marks it failed. Checked on the test VM (systemd 255) with a transient unit of the same condition: an empty target left it inactive, a set target with a failing run left it failed.

## Build log: a volume that existed is never made again, empty

The C6 drill found it: an agent whose logical volume had vanished made a new, empty one under the same identity and reported it `made`, so Postgres would have started on an empty cluster with no diagnosis. This is the control plane's half, and the fake node's.

- **The record.** `volume_node` has a new field, `contents`: `new` until the volume's node reports it `made` or `attached`, then `existing`. controller:instances writes it, one decision, reason "node N reports it made; its data now exists there, and the node is told so".
- **The wire.** Protocol version 9 carries `Assign.volumes[].existing`. It is true when the volume's record says `existing` and no `volume replace --empty` came after it. A node told `existing` that cannot find the volume's storage reports it `missing`, so the instance is not started and R0112 opens. It never makes the volume. Version 9 is pinned over this block and C4's sign-in block together.
- **Lifting it.** `volume replace --empty` is allowed once the node reports the volume missing. If the instance stays on that node, the controller fixes the volume again there with `contents: new`, so the next Assign says `existing: false` and the node makes it empty. If the node is gone, the existing path fixes the volume on the next node, also with `contents: new`.
- **The fake node** keeps each volume it makes as a file, DIR/volumes/<id>. Removing the file loses the volume, as `lvremove` does on a real node. At the next start it reports the volume missing ("existed on this node and is gone from its volume group; it is not made again, empty").
- **Stage 2, step 19:** pg on fake-j; `contents` becomes `existing`; the file is removed and pg exits; R0112 opens with the node's words, and no file is made; `volume replace --empty`; pg is attached again with a new file, and `contents` becomes `existing` again.

Not done here: the real agent's half (`internal/agent`, another implementer). Until it lands, `scripts/home3-postgres.sh` step 5 fails on a real node with "the node made pg-data again, empty". The control plane and the fake node show the path; a real node does not yet.

## Build log: the vanished volume, the agent's half

The agent's side of the block above, on the real node.

- **The rule.** A volume is made, and formatted, only when the Assign says `existing: false`. Told `existing: true`, the agent never makes it. Three things make it report the volume `missing` with the reason, and create nothing:
  - the logical volume `ngv-<id>` is not in the group;
  - the logical volume holds no filesystem signature;
  - its filesystem UUID is not the one the agent recorded when it made it.
- **The agent's record**, the second line of defence. At a volume's first mount the agent writes `<agent dir>/volume-records/<id>.json`: the group, the filesystem UUID from `blkid -p`, and the time. The folder's entry is synced. The control plane does not know the UUID, so only the record catches a logical volume of the right name with another filesystem on it. When the control plane says `existing: false` for a volume the agent has a record of (after `volume replace --empty`), the agent makes it empty, logs that it did, and replaces the record.
- **The volume group not there** is "not ready", never "gone". `Check` fails with `ErrNoGroup`; the agent logs one "waiting" line, reports nothing for the volume, and tries again every 2 s. An inactive logical volume is listed by `lvs` and activated by `Ensure`, so it is never taken as gone either. In the six power cuts the group was active before the agent started every time, and the counter came back with its value each time.

### Shown on the trial VM
- **Removed under a stopped node.** The counter answered 2, 3, 4. The agent was stopped, the volume unmounted and `lvremove`d, and the agent started. 20 s later the group held no logical volume. The volume read `missing: volume gone: the logical volume ... is not in the group`, and R0112 was open with the node's words.
- **`volume replace counter --empty`.** It committed, the agent made the logical volume again, the counter was ready again after the backoff, and it answered 1.
- **No group at the start.** The counter answered 3. The agent was stopped, the group deactivated, and the physical volume's SCSI device deleted, so the group was gone. The agent started, and for 15 s the workload was not ready with its volume "not reported", never missing. The log held one "waiting: no volume group" line. The disk was rescanned; 2 s later the counter answered 4 and the group held the same logical volume.

## Build log: C5 (node), the parts outside the rules

The rules (`internal/agent/netns/rules.go`) wait for the sign-in join, which is changing that file. Built so far:

- **The default route.** Each instance gets a default IPv4 route via the pool's first address, as well as the route to that address. The node's rules decide what passes. With no outbound rules yet, the forward chain drops all of the instance's IPv4, as before.
- **resolv.conf** names the pool's first address. Before, it was empty.
- **The resolver** (`internal/agent/agent/outside.go`). It runs in the agent on the pool's first address, port 53, UDP and TCP. The sockets bind with `IP_FREEBIND`, because the address lives on each instance's host veth and may not exist yet. The asker is known by its source address.
  - An A query for a name the asker declares is forwarded to the machine's own resolvers (`/etc/resolv.conf`, over TCP when the answer is truncated). Each public address joins the asker's allow list on each declared port of that name. It stays for the answer's TTL, at least 30 s and at most 1 h. The answer leaves only after the rules hold its addresses.
  - An address that is not public is dropped from the answer and never joins the list. A declared public name pointed at a home address (DNS rebinding) cannot open the LAN. Naming a private prefix is the only way to reach one.
  - AAAA and other types for a declared name get an empty answer. An undeclared name gets NXDOMAIN. A source that is no instance gets REFUSED.
- **The allow lists** (`outsideAllowed`): for each live instance, its prefixes on their ports, its `internet` ports, and its unexpired name answers. Answers for a name or port no longer declared are dropped. `outside` is now a live field on the running instance. `netns.NotPublic` lists what `internet` never reaches: 0/8, 10/8, 100.64/10, 127/8, 169.254/16, 172.16/12, 192.0.0/24, the three documentation ranges, 192.88.99/24, 192.168/16, 198.18/15, 224/4 and 240/4. The node's own IPv4 addresses are excluded too.

Shown on the trial VM, from inside three sandboxes with busybox `nslookup`. The instance that declared `example.com:443`, `localtest.me:80` and `internet:443` had these routes: `default via` the pool's first address, and the address itself. It got:
  - example.com: two public addresses;
  - AAAA example.com: an empty answer;
  - example.org: NXDOMAIN;
  - localtest.me: an empty answer, logged as "dropped 127.0.0.1, not a public address".

The two instances that declared nothing got NXDOMAIN for all of them. The input rule that lets DNS reach the resolver was put in by hand for this check. It belongs in `rules.go`.

Left for after the join, in `rules.go` and the welcome:
- IPv4 forwarding and the masquerade for the pool;
- the allow sets in the forward chain;
- the input accept for DNS to the resolver;
- the fence gate.

`experiments/local.env` has no `HOME_FENCE_REFUSE` or `HOME_FENCE_ANSWER`, and no key file beside it holds them. The gate will use targets derived on the machine: its gateway, its DNS server, its own address, and the Hyper-V host if the alias resolves.

## Build log: a removed route ends its open connections

Decided: when a snapshot loads without a route, the gateway ends that route's open connections at once. This covers WebSockets and other upgraded connections, and requests still in flight. A route keeps its connections from one snapshot to the next only when its name, kind (public or signed-in), address and host are all unchanged. So a route that changes from public to signed-in also ends the connections it had while public. The stated time is the snapshot's arrival: the close follows the load at once.

The change is in `internal/agent/gateway/proxy.go`, three places:
- `route.done`, a channel that is carried over to the new table when the route is kept;
- `load` closes the channels of the routes that were dropped, and logs "N routes removed: their open connections end now";
- `forward` gives each request a context that is cancelled when its route's channel closes. Go's reverse proxy closes an upgraded connection when the request's context ends.

Nothing else in the sign-in files changed.

Shown on the trial VM: a WebSocket-style upgraded connection (101, then a line a second) to a Python backend through the gateway. `delete route ws` committed while the connection was open, and the connection ended 2.4 s after the commit.

## Build log: a declared name's private answer, inside a declared prefix

The resolver's rule for a declared name's addresses changed. An address is kept on a port when it is public, or when it falls inside a prefix the same workload declares on that port. A home network's names of interest often answer with private addresses: an identity provider, a NAS, anything behind split DNS. The owner who declared that network can now reach them by name. Rebinding into a declared prefix is no escalation. Rebinding anywhere else is dropped from the reply and logged with the reason.

Never kept, declared or not:
- the node's own IPv4 addresses, every interface's, the pool's first address among them. A declared prefix that covers one of them still excludes that address, and that address only;
- the instance pool, because instances reach each other through `calls`, not around it;
- 0/8, loopback, link-local, multicast and 240/4.

A private address stays in the allow list only while its prefix is still declared on that port. A live change that removes the prefix drops it at the next rebuild.

Shown on the trial VM. Two workloads declared the same four names on port 5432. `withprefix` also declared `10.0.0.0/8` on 5432; `noprefix` did not. The names are nip.io names, which answer with the address written in them, so no home address left the machine.

| Name answers | withprefix | noprefix |
|---|---|---|
| 10.20.30.40 | answered 10.20.30.40 | empty: "not a public address, and in no prefix declared on this port" |
| 10.89.0.1, the pool's first address, on the node | empty: "the node's own address" | empty |
| 10.89.0.77, in the pool | empty: "in the node's instance pool" | empty |
| 127.0.0.2 | empty: "in 127.0.0.0/8, never reachable" | empty |

## Build log: a workload's user

C6 was blocked: the postgres image starts as root, chowns its data directory and drops to its own user, and a sandbox's root has three capabilities, so the chown fails. The decision: **a workload states the user it runs as, and gets no added capabilities.** The process is never root, so it needs none.

- **The kind.** The workload kind has `user` (restart): `"70"` or `"70:70"`, a uid and a gid as numbers; a uid alone runs with the group of the same number. Left out, the process runs as the image's own configured user, as before. A name such as `"postgres"` is refused at plan time (P0104): names in the image's passwd file are not resolved, because the control plane does not read images. The placement copies `user`.
- **Plan.** A change of `user` on a workload whose pinned volume is already fixed on a node adds a line under the workload: the data on the volume keeps its old owner, nothing changes it, and the owner must change the owner of its files on that node, or the new user may not read them. No migration is built.
- **Protocol 9**, re-pinned (no released agent spoke it): `Assignment.user` is the workload's user, and `Volume.owner` is the user of the workload that mounts the volume. The owner goes with the volume, not the instance, because the agent makes volumes in its own loop, often before an instance on the node attaches one. A first version that took it from the node's instances lost that race on the build machine: the volume was made owned by root and initdb could not chmod it.
- **The node.** The spec's `process.user` is the workload's uid and gid, with no additional groups. The capabilities stay as `umoci` writes them: `CAP_AUDIT_WRITE`, `CAP_KILL` and `CAP_NET_BIND_SERVICE`, bounding only, with `noNewPrivileges`. That is kept on purpose. None of the three can be used by a user other than root. A volume's root directory (the `data` directory passed in) is owned by the workload's user when the node formats the volume, and only then: a volume made before keeps its owner. A secret delivered as a file is owned by the workload's user, mode 0400, by default.
- **Postgres** runs as `70:70`, the postgres user and group of `postgres:17.12-alpine3.25` (read from the image's `/etc/passwd` and `/etc/group` in the build machine's image cache). There is no root step. The image's entrypoint sees that it is not root and runs initdb and Postgres directly. The password is read from the file, through `POSTGRES_PASSWORD_FILE`. The restore test in `backup.sh` runs its scratch server as the same user, without gosu.

### For the owner

- **An image that insists on starting as root and dropping privileges itself does not run today.** Many home images do (those that chown at start, or use gosu, su-exec or s6 to drop privileges). Such an image runs only when it also works as a fixed non-root user: set `user` to the uid it drops to, and make sure its volume's files belong to that uid.
- Granting capabilities is a separate, explicit choice for later: a closed list on the workload, shown in plan, and never a default.
- `user` takes numbers only. Find the number in the image (`/etc/passwd`), not by assuming it.
- When you change `user` on a workload with data, change the owner of the volume's files on its node yourself, as plan says.

## Build log: C6 on a real node

The examples are in `examples/postgres` (`make.py` writes `postgres.json` and `writer.json`), and the drill is `scripts/home3-postgres.sh`. It ran on the build machine: amd64, Ubuntu 24.04, 4 CPUs, 4 GiB, with the volume group `nextgen` on its second disk and prerequisites from `stage4-vm.sh install`. It takes `BUILD_SSH` (from `experiments/local.env`) for a machine reached by ssh, and `HOME3_VG` for its volume group. Its instances have no outbound: the image came through the agent.

### Results: PASS

- **Up.** Postgres was ready 18 s after apply. pg-data's root is owned by 70:70, Postgres runs as uid 70, and there is no root step. The entrypoint ran initdb with the password from the file.
- **The gate.** Postgres was killed with SIGKILL while the writer ran. It recovered ("not properly shut down; automatic recovery", "redo done"). Rows 1 to 313, every acknowledged row, were there, plus one row committed whose acknowledgement was not printed. 12 inserts failed while Postgres was down, and the writer retried them.
- **Clean shutdown.** A restart by the agent printed "SIGTERM: a fast shutdown", "database system is shut down" and "postgres exited 0". The next start found the database "shut down", with no recovery.
- **Dump and restore test.** The dump was 4,132 bytes, with 1 kept, owned by 70:70. The restore test of it in a scratch Postgres gave acks 314. memory.peak was 89 MiB of 512 MiB (17%) for pg-backup and 47 MiB for pg.
- **The lost volume.** pg-data's logical volume was removed with the agent down. The node reported it missing (R0112) and did not make it. After `volume replace --empty`, the volume was made again, owned by 70:70, and initdb ran on it.
- **The restore.** The newest dump, restored with pg_restore, gave 314 rows, as before the dump.

The drill's own defects, fixed on the way: its ready check compared against `true`, but the view field says `ready`; its volume lookup did not expect the agent's tenant-qualified name (`pg/pg-data`); and it read the writer's log after deleting the writer. The writer re-reads `max(n)` after a failed insert, so a commit whose acknowledgement was lost does not retry into a duplicate key.

### The owner's choices

- **Image:** `postgres:17.12-alpine3.25`, as user 70:70.
- **Sizes:** pg-data 512 MiB, pg-dumps 256 MiB, both pinned.
- **Memory:** 512 MiB for pg, which follows `pg.sh`: shared_buffers 128 MB, 10 connections, work_mem 4 MB, and one autovacuum worker. pg-backup gets 512 MiB, and pg-writer (the drill's client) 64 MiB.
- **Dumps:** one a day, with 7 kept, and a restore test once a week (`DUMP_EVERY`, `KEEP`, `TEST_EVERY`).
- **Reports:** a line in the instance's log and in `/dumps/report`. A failure ends the instance, which raises R0104 in `nextgen view` and restarts it with backoff. A stalled loop shows only as an old report.
- **Off the machine:** with `UPLOAD_URL` set, each dump is also sent with an HTTP POST. That needs an `outside` entry on pg-backup and the node's half of outbound.

### Not shown

A power cut with Postgres on the volume, a dump uploaded off the machine, and a restore across nodes.

## Build log: C8 (the app)

`scripts/home3.sh` runs on the laptop against the trial machine (`TRIAL_SSH`, `TRIAL_VM` and `SPIKE_HYPERV` from `experiments/local.env`). Each run starts from a fresh install and removes it at the end. The machine's half is the same file, run as `home3.sh node setup|checks|after|clean`. It reuses `scripts/home-trial/testbed.sh` and `install.sh` as `home1.sh` does. The sign-in is the four hops of `home-sign-in.sh` (`MODE=node`), with no person and no browser. The power-off is the two hypervisor commands of `home2-powercut.sh`, on the trial VM only.

### What runs

- **The edge.** The test bed stands in for Let's Encrypt and the owner's DNS. One domain is declared, and its wildcard is issued by DNS challenge. The test identity provider (`nextgen debug oidc-provider`, on the node's loopback) is declared once as the `identity_provider` `home`, and the gateway has `sign_in_host` `sign-in.<zone>`.
- **The database.** Postgres from `examples/postgres` runs on its two Pinned volumes, with its generated password, as 70:70.
- **The app** (`examples/home3`, `make.py` writes `app.json` from `app.sh`) is one `service`:
  - It uses the pinned Postgres image as it is, so nothing is built or published. Its shell, `psql` and busybox `nc -lk -e` serve one small script per connection; the image has no busybox `httpd`.
  - It runs as its own user, `1000:1000`, a number the image does not name.
  - It reads the password from its file, owned by 1000 and mode 0400, into a `PGPASSFILE` in its own memory. The password is never in an environment or on a command line.
  - It calls `pg` through a declared call and declares no `outside`.
  - It greets the person named in `X-Nextgen-User` and increments one row in Postgres.
  - No workload declares a call to it, so the gateway is the only sender that can reach it. That is why it trusts the header.
- **The route** is `app.<zone>`, `who: signed-in`, with nothing else set.

### Results: PASS, two runs in a row from a fresh install

Each run makes 24 checks on the machine plus 5 from the laptop. Both passing runs were built from 95973ca (the node checks each secret delivery; paths resolved beneath the image's root), with the uncommitted sign-in changes then in the shared tree. Those changes refuse an issuer on loopback, so the script sets the server's test hooks `NEXTGEN_TEST_HOOKS=1` and `NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1` for the test provider.

- **Sign-in.**
  - With no cookie, the page is not served: a plain request gets 401, and a page load gets 302 to the provider.
  - The test person signs in with no human.
  - The page shows "Hello, test-person-1. Visit number 1.", and the next request shows 2.
  - A forged `X-Nextgen-User` with no cookie gets 401.
- **No certificate and no record were asked for the new name.** There is still one certificate decision, and the gateway serves the name with the domain's wildcard.
- **What the app reaches.** From inside its instance, as its user, it reaches `pg:5432`. It does not reach:
  - 1.1.1.1:443 or example.com:443;
  - the node's address on the instances' network (ports 7600, 22 and 19443);
  - the node's LAN address (22, 443);
  - the provider's port;
  - the router.
- **The password** is found nowhere:
  - not in the journal since the install;
  - not in any file under `/var/lib/nextgen` or `/etc/nextgen`;
  - not in any process's environment or command line, on the host or in pg, pg-backup and app.

  The image's entrypoint unsets `POSTGRES_*` before it starts Postgres.
- **Restarts.** `nextgen-agent`, `nextgen-gateway` and `nextgen-server` were each restarted. Each time the person stayed signed in and the count went on by one.
- **One hard power-off** (`Stop-VM -TurnOff -Force`, then `Start-VM`) while the laptop requested the page about 35 times a second:
  - The page was served again over HTTPS 78 s and 80 s after the power-off, with no hand: ssh was back with a new boot after 72 s.
  - It came back with the same certificate.
  - The same cookie still signed the person in.
  - The count was the last acknowledged one plus one in both runs: 183 then 184, and 188 then 189.
  - There was one certificate decision, so no new order.
  - Postgres recovered on its own ("not properly shut down", "redo done").
- **Backup.** A dump was taken, and the restore test passed with the app's table in it: "restore test ok ...: visits 1".
- **Memory at rest**, 30 s after the last restart (second run, MiB). `current` is the cgroup's `memory.current`; anon is the processes' own memory, and file is page cache. The agent's file figure is the image layers it unpacked.

  | unit or instance | current | anon | file | limit |
  |---|---|---|---|---|
  | nextgen-server | 13 | 12 | 0 | none |
  | nextgen-agent | 1,124 | 30 | 1,042 | none |
  | nextgen-gateway | 7 | 7 | 0 | none |
  | instance pg | 98 | 21 | 67 | 512 |
  | instance pg-backup | 12 | 10 | 0 | 512 |
  | instance app | 15 | 12 | 0 | 64 |
  | the machine, used | 586 (first run) | | | 4 GiB |

### Not shown, and findings

- **A new name's DNS record does not come unasked.** The certificate does: the wildcard covers the name, and nothing was ordered. But the cluster writes no record for a route. The domain's `records: dns` is refused at plan time (R0403, not built), and the test bed's key may write TXT records only. Every request here names the gateway's address itself (`--resolve`, `--connect-to`), as `home1.sh` does. On the trial, the owner's one wildcard record in the LAN resolver stands in for it. The design's sixth principle holds for certificates only, today.
- **The test provider does not come back after a power-off.** It is a plain process, and it makes a new root at each start. A person signed in before stays signed in, because the gateway's keys come from the control plane. A new sign-in after the power-off is not shown.
- The node's checks on secret deliveries and paths beneath an image's root (95973ca) were in the tree, and the app passed them unchanged. The uncommitted sign-in changes broke the first attempt: the control plane now refuses an issuer that resolves to loopback (R0601), so the test provider needs the server's test hooks, as above.

### For the owner: moving a real household app

1. **The client at the real provider.**
   - Register a web client whose one redirect URI is `https://sign-in.<domain>/.nextgen/sign-in/callback`.
   - Give the control plane its secret: `nextgen secret set oidc --tenant root < client-secret`.
   - Declare the provider once: `nextgen apply -f idp.json --tenant root`, with `issuer`, `client_id` and `client_secret: oidc`, and no `ca` for a provider under a public root.
   - Set `sign_in_host` on the gateway: `nextgen apply -f edge.json --tenant root`.
2. **The DNS provider's token.**
   - Give the token: `nextgen secret set cloudflare --tenant root < token`.
   - Declare the domain once with `"dns": "cloudflare", "credential": "cloudflare"`: `nextgen apply -f domain.json --tenant root`.
   - Then add one wildcard record, `*.<domain>` pointing at the gateway's address, in the LAN resolver by hand: the records half is not built.
3. **The app's image, and its root or capability needs.**
   - Find the user the image means to run as, by number: `docker run --rm --entrypoint cat IMAGE /etc/passwd`.
   - Set `user` on the workload to that number, and declare its calls, its secrets as files and any `outside` entries.
   - Check with `nextgen plan -f app.json --tenant home`.
   - An image that must start as root, to chown or to drop privileges, does not run: there are no added capabilities.
4. **The data.**
   - Dump the database where it runs now: `pg_dump -Fc -d app -f app.dump`.
   - Copy the dump into the dumps volume on the node: `cp app.dump /var/lib/nextgen/agent/volumes/<pg-dumps id>/data/`.
   - Restore it from inside pg-backup: `runsc --root /run/nextgen/runsc exec --user 70:70 <pg-backup's execution> pg_restore -h pg -U postgres -d app --no-owner /dumps/app.dump`.
   - No nextgen command moves data in today. The volume's id is in the agent's log ("volume home/pg-dumps (ID): mounted"), and the execution is `<instance id>-<generation, 10 digits>`.
   - Files the app keeps outside the database need the same copy into a volume, owned by the app's user.

## Build log: fixes from the second independent check (node)

Two defects from the check of level 2, both on the node.

### An image's symlinks, followed by the agent as root

The agent runs as root, and whoever may write a workload picks its image. `PatchSpec` wrote the sandbox's `hosts` and `resolv.conf` with `os.MkdirAll`, `os.Remove` and `os.WriteFile` on a path joined onto the image's rootfs. An image whose `etc` is a symlink out of the rootfs made the agent replace the files the link points at.

**The rule now.** Every file operation the agent performs inside a directory whose content it does not control goes through `internal/agent/beneath`. That package opens the directory once and resolves each path beneath it in the kernel, with `openat2` (Linux 5.6). Every later step works on the file descriptor the resolution returned, never on a path string, so nothing can be swapped between a check and its use. A kernel without `openat2` gets a refusal, not a fallback.
- `beneath.Open` resolves as the sandbox itself would (`RESOLVE_IN_ROOT`): an absolute link, or one with `..`, stays inside.
- `beneath.OpenNoLinks` refuses any symlink (`RESOLVE_BENEATH` with `RESOLVE_NO_SYMLINKS`). It is for a path that is later handed to another program as a string.
- `WriteFile` removes what is at the name, a symlink included, and creates the file exclusively, so the bytes land in a file that call made.

**Every place under `internal/agent` that touches an image's root or a volume's filesystem:**

| Place | Before | After |
|---|---|---|
| `sandbox.PatchSpec`: `etc/hosts`, `etc/resolv.conf` | `os.MkdirAll`, `os.Remove`, `os.WriteFile` on a joined path. Only the last component was guarded | `beneath.Open(rootfs).WriteFile`. A linked `etc` inside the root is followed inside. One that leads nowhere inside is a start error |
| `sandbox.PatchSpec`: `root.path` of the spec kept in memory for a secret in the environment | The image configuration's value, joined onto the bundle when relative | Always the bundle's own `rootfs` |
| `volume.MountOwned`: the volume's `data` directory | `os.MkdirAll` and `os.Chown` by path. The path is later a bind source for `runsc`, which follows a link the ordinary way | `beneath.OpenNoLinks(mount)`: `data` must be a real directory in the volume's own filesystem. A symlink is an error, and nothing is changed through it |
| `image.Unpack` | `os.RemoveAll(bundle)`, then `umoci unpack` | Unchanged. `os.RemoveAll` removes a symlink and never descends through one. The unpack is umoci's: the node had 0.4.7, the release that fixed the unpack's own symlink defect (CVE-2021-29136; recalled from its release notes, not read again for this). The agent does nothing to the rootfs after it |
| `agent.cleanup` | `os.RemoveAll(bundle)` | Unchanged, for the same reason |
| Secret files (`sandbox.WriteSecrets`) | Written under the agent's ramfs, in a directory the agent makes, exclusively | Unchanged. That directory is root's, mode 0700, and not in any image's root. A field's name is checked before it becomes a file's name |
| Mount points inside the root: secret binds, volume binds, the `hosts` bind | Not made by the agent. They are `destination` entries in the spec | Unchanged, and `runsc`'s to resolve. See below |
| `config.json`, the execution's log and record | In the bundle and the execution's directory, which are the agent's | Unchanged. An image's files land only under `rootfs` |

**What `runsc` does with a mount destination that is a symlink in the image.**
- Tried, with `runsc` release-20261130.0: an image whose `run` is a symlink to a directory outside its rootfs, with a secret file and a secret directory delivered at `/run/secrets`. Inside the sandbox both secrets were there and `/run` was still the link. The directory outside gained nothing. The destination was resolved in the sandbox's own view of its root.
- Read, in gVisor's source at its main branch (`runsc/cmd/gofer.go`, `runsc/specutils/specutils.go`): the gofer passes on the mounts "after they have been resolved (direct paths, no symlinks)", and `SafeMount` mounts through the descriptor of the opened destination and refuses when that is not the path it expected.
- Not read: the resolver itself, in `runsc/cmd/sandboxsetup`. The claim rests on the trial, for this release and the default settings.

### The node checks what it is told to deliver

The node took the control plane's word for a delivery's path, variable, mode and owner. It now checks each one itself, before anything of the instance is made. One bad delivery refuses the start with the reason as the start error, and nothing is delivered in part.

The rules are in `internal/nodeproto/secretrule.go`, which the agent may import and which plan can call too, so the two cannot drift. No type changed, so the protocol's pin is as it was.

| Export | Rule |
|---|---|
| `SecretPlace` | `/run/secrets/`, the one place secret files are put |
| `CheckSecretPath` | Absolute, in its plain form, strictly below `SecretPlace`, at most 255 bytes |
| `CheckSecretVariable` | A letter or `_`, then letters, digits and `_`. Not a variable the loader, the shell or a language runtime acts on, compared without regard to case: the `LD_`, `DYLD_`, `BASH_FUNC_` and `MALLOC_` families, and a list that holds `PATH`, `IFS`, `ENV`, `HOME`, `PYTHONPATH`, `NODE_OPTIONS`, `GLIBC_TUNABLES` and others |
| `CheckSecretMode` | 0400, 0440 or 0444 |
| `CheckSecretDeliveries` | All of the above for each delivery, the owner -1 or a user id, a field's name usable as a file's name, no two paths equal or one inside another, no variable twice |

### Shown
On a stock amd64 machine with `runsc`, as root. Nothing was published; the two hostile images were built on that machine's disk from the cached busybox.
- **`TestImageSymlinksStayInTheRoot`** (`internal/agent/sandbox`), the check's own test with four more cases. Against the old `PatchSpec` it printed `DEFEATED: the node's hosts was replaced` for `etc` linked out, absolutely and relatively. Now all five print `HELD`.
- **`verify/attack/level2-image-symlink.sh`**, through the real server, agent and `runsc`. A directory outside every rootfs stands for the node's `/etc`, so a defeat harms nothing.

| Case | Before | After |
|---|---|---|
| An image whose `etc` is a symlink out of its rootfs | DEFEATED: the stand-in `hosts` and `resolv.conf` were replaced with the sandbox's | HELD: `R0109`, "etc ... is a symlink that leads to no directory inside it; it is not followed outside" |
| An image whose `run` and `etc/hosts` are symlinks out, with secrets at `/run/secrets` | The directory outside gained nothing | HELD, the same |
| A secret at `/etc/cron.d/x` on an ordinary image | The instance started | HELD: "the node refuses this instance's secrets: secret db: path "/etc/cron.d/x" is not below /run/secrets/" |
| An ordinary image with a secret, and one with a new volume as user 70:70 | | Both start. The volume is owned by 70:70 and writable |

- **`TestCheckSecretDeliveries`** (`internal/nodeproto`): eighteen bad deliveries refused, a traversal among them, and a good set passed.

### Not shown, and limits
- **A traversal path on a real node.** Plan already refuses `..`, so this control plane cannot send one. The node's rule for it is shown by the test only. The path outside `/run/secrets/` was shown on the node because plan still accepted it then.
- **Volume mount destinations are not checked on the node.** A workload's `mounts[].path` goes to `runsc` as plan accepted it. The trial above covers where `runsc` resolves it.
- **umoci is trusted for the unpack.** The agent does not check its version. An install with a umoci older than 0.4.7 has the unpack's own defect.
- **A symlinked `data` on a volume** was shown refused by a throwaway test on a directory, not on a mounted volume.
- **Not run after the change:** `scripts/stage4.sh` and `scripts/secrets-node.sh`. The attack script starts an ordinary image, a secret and a volume through the same code.
- **An image whose `etc` links to a path that does not exist inside it no longer starts.** Before, the agent wrote through the link.

## Build log: the restore drill

The plan's gate before a household app moves: lose the whole machine and come back. `scripts/home-restore-drill.sh` runs it on a second build machine (amd64, 4 GiB, a volume group on its own disk), driven from the laptop over ssh. It reuses `scripts/home2-node.sh setup` (the test bed, `install.sh`, the domain and the page), `install.sh`, `backup.sh` through its unit, `restore-drill.sh` and `examples/postgres`. The step "sign a user in" was not part of this drill.

### What runs

1. **First life.** A fresh install; the test bed's DNS and ACME authority; a domain and a served page with a certificate; Postgres from `examples/postgres` with its generated password, its dump workload and the writer, which prints `ack N` after row N commits. The backup runs by its unit, `nextgen-backup.service`, to a target directory. One dump is taken on demand.
2. **What the owner holds** is copied to a scratch directory on the laptop, and nothing else leaves the machine:

   | Held | Size | What it is |
   |---|---|---|
   | `backup/nextgen-<time>/` | 960 to 1,016 KiB | The backup target's contents: one run of the control-plane backup (the store's snapshot and log segments, the sealed secrets, the token file's hashes, the node's key) |
   | `app-<time>.dump` | 4 KiB (about 2.6 KB) | The newest Postgres dump, custom format |
   | `secrets.key` | 65 bytes | The secrets root key: the hand copy |

   The dump left the machine because the drill copied it. The dump's upload (`UPLOAD_URL` in `examples/postgres/backup.sh`) is not built into this drill.
3. **The loss.** `install.sh remove --purge`; every logical volume removed, the volume group removed and made again; `/etc/nextgen`, `/var/lib/nextgen` and `/run/nextgen` gone. The drill checks that nothing of the first life is left: no files there, no binary, units, gateway user, logical volumes, mounts, sandboxes, `runsc` or `nextgen` processes, network namespaces, nft table, `nextgen0`, or IPv4 forwarding. The test bed stays: it plays the outside world (the DNS provider and the certificate authority). The systemd journal also stays; the drill reads volume ids from it and nothing else.
4. **Second life,** from the three things held. The drill prints each command the owner runs as `owner$` and what they see after it.

### Results: PASS, runs 4 and 5 (runs 1 to 3 found the defects below; run 5 after the agent fix)

Numbers are run 5's unless marked.

**The owner's commands, in order, and what each showed.**

| # | Command | What the owner sees |
|---|---|---|
| 1 | `install.sh install --bin ... --volume-group nextgen --server-flags "--dns-authority ..."` | "made /etc/nextgen/tokens; the owner's token is in /etc/nextgen/owner.token". The server flags are not in the backup: the owner has to know them (finding 4) |
| 2 | `systemctl stop nextgen-agent nextgen-gateway nextgen-server` | Nothing. No diagnosis says to stop first (finding 1) |
| 3 | `install -o root -g root -m 600 secrets.key /etc/nextgen/secrets.key` | Without the `chown`, run 1: "the root key ... is owned by user 501, not by the server's user 0 (chown it) (nothing was changed)". Clear |
| 4 | `restore-drill.sh --from BACKUP --into SCRATCH --secret-key /etc/nextgen/secrets.key` | "8 files match the MANIFEST", "started; applied index 34, snapshot index 32", 16 objects, "RESTORED ... 4 not shown by rule; the root key opened the sealed file at start" |
| 5 | `cp -a BACKUP/server /var/lib/nextgen/server; cp BACKUP/tokens /etc/nextgen/tokens` | Nothing. `restore-drill.sh` only says "a real restore is the same with --into /var/lib/nextgen/server" (finding 1) |
| 6 | `systemctl start nextgen-server`, then any `nextgen` command | `error[A0100] a missing or unknown bearer token`: install's new owner token is not in the restored token file |
| 7 | `systemctl start nextgen-agent` with install's node token | Before the fix, nothing in the agent's log at all. After it: "cannot reach the control plane at http://127.0.0.1:7600: upgrade refused: 401 Unauthorized: {"error":"error[A0100] a node session needs a node's bearer token"}; retrying" |
| 8 | `nextgen token add --file /etc/nextgen/tokens --person owner --role admin`, and `--node node-1`, the latter put into `agent.env` | Nothing says to do this (finding 2) |
| 9 | `systemctl restart nextgen-server` | Needed: the server reads its token file at start only. Run 3 added the tokens to a running server and got A0100 again (finding 2) |
| 10 | `nextgen status`, `node node-1`, `view workload pg`, `list volume` | See "What the restored control plane believed" |
| 11 | `systemctl start nextgen-agent nextgen-gateway` | In the agent's log: "refused S0101 node node-1 has a live session from before the control plane started from another agent (incarnation ...); a second agent waits until it expires, 64.6 s from now". The session opened 65 s later |
| 12 | `nextgen node node-1` | A new incarnation and key, "replaced" the old incarnation, "gateway home served". The node object is the same object, by name: "enrol anew" is a new incarnation of node-1, not a new node |
| 13 | `nextgen view workload pg` | `error[R0112] pg is not started: node node-1 reports its pinned volume pg-data missing`, and "the logical volume ... is not in the group, and this volume was made before; it is not made again empty: restore it, or acknowledge the loss with volume replace --empty". Clear, and it names the command |
| 14 | `nextgen volume replace NAME --empty` for `counter`, `pg-data`, `pg-dumps` | One changeset each. The owner finds the list with `list volume`; no single view lists every missing volume (finding 5) |
| 15 | `nextgen delete workload pg-writer` | Nothing says to stop the app's writers before the dump goes back (finding 3) |
| 16 | Put the dump into the `pg-dumps` volume, then `pg_restore -h pg -U postgres -d app --clean --if-exists --no-owner` inside `pg-backup` | The owner needs the volume's directory on the node and `runsc exec`: there is no `nextgen` command for either (finding 3) |

**The data.** The dump held 157 rows, 1 to 157, with no gap. The writer's last acknowledged row before the loss was 394. The loss was rows 158 to 394, 237 rows: exactly those acknowledged after the dump (run 4: 133 kept, 230 lost). The writer went on for the 10 s the drill waits and for the copy to the laptop, so the window is wider than a nightly schedule's would look.

**The password.** The file delivered to the new `pg` had the same sha256 as in the first life. It came back with the sealed secrets; nobody typed it. `pg_restore` signed in with it over TCP.

**The certificate.** The page answered 200 with a certificate that verifies against the test bed's issuing root, and its sha256 was the first life's. It was restored from the store (the control plane's own secret `tls-trial`, with its key), and it was still valid, so nothing was issued again.

**Time.** From the start of the install to the page served and the database answering: 106 s (run 4: 101 s; run 2: 95 s). Of that, 65 s was the wait in step 11; the new agent's session opened at 79 s. The owner's own typing is not in it.

### What the restored control plane believed that was false

- **A live session for the old node** until it expired: `session none open; expires in 64.8 s unless heard`. It made the new agent wait 65 s (S0101), which says why and for how long. Right for a control plane that restarts under a running node, wrong here, where the old agent can never come back: its key is gone. Nothing lets the owner say so.
- **The volumes on node-1:** "pinned 512 MiB, on node node-1, not reported". True only in name until the new agent reported them missing.
- **pg's outcome** read "converged at 1.32 ... ready for 11040 ms" in run 2, before the node spoke (run 4 caught it still progressing). `ready unknown` beside it was the honest part.
- **The last stop:** run 2's direct restore said "last_stop not clean: no clean-stop marker", true of the copy, which was taken from a running server.

### Findings

1. **Putting the store back is not a command.** Stop the units, copy `server/` and `tokens` into place, chown the key. `restore-drill.sh` checks a backup but restores only into a scratch directory, and its one line on a real restore leaves out the units and the key's owner. Every step was found by reading the scripts, not from a diagnosis.
2. **The tokens.** The backup holds hashes only, so neither token comes back. Install made new ones, and the restored token file drops them. The owner must add both with `token add` (as root on the machine, which needs no other credential), put the node's into `agent.env`, and restart the server, which reads the token file at start only. The CLI's A0100 says the token is unknown; nothing says why or what to do. The agent said nothing at all: **fixed in the agent** (below).
3. **The dump goes back by hand.** Stop the writers; copy the file into the dump volume's directory under `/var/lib/nextgen/agent/volumes/<id>/data`, owned by 70:70; run `pg_restore` in the `pg-backup` sandbox with `runsc exec`. The volume's id came from the agent's log.
4. **Not in the backup:** both tokens, `server.env` (here `--dns-authority`; for a real domain, whatever the server was started with), `backup.env` (the target itself), the volumes' data (by design: the dump stands for it), and the journal. The node's key is in it but a new node does not use it.
5. **Each missing volume is found one workload at a time,** through R0112 in `view workload`. `list volume` lists them all but does not say which are missing.
6. **`restore-drill.sh` could no longer prove the secrets.** Since reveal became the writer's alone and the control plane's own secrets are shown to nobody, its token "drill" got P0401 and P0507 for all 4 versions and it printed `NOT RESTORED WHOLE`. **Fixed:** those two refusals are counted as "not shown by rule", R0501 is still checked, and the proof of the key is the server's own start, which refuses a key that does not open the sealed file. What is no longer shown: that each single value opens. Here the delivered password and the served certificate showed two of them.

### Fixed in my files

- **`internal/agent/agent/agent.go`:** the agent logged nothing when it could not connect, a refused token included. It now logs each distinct failure once, for example "cannot reach the control plane at http://127.0.0.1:7600: upgrade refused: 401 ...; retrying", and nothing more while it repeats.
- **`scripts/home-trial/restore-drill.sh`:** finding 6.
- **`scripts/home-trial/install.sh`:** `remove` stopped half way when the installed binary did not run (a build with a seed that panicked at start, mid-edit in the shared tree), and left `/usr/local/bin/nextgen` behind, so the next install refused. A failed `agent clean` is now reported and the removal goes on.

### Not shown, and limits

- **Signing a user in** (step 5 of the plan's drill) was not run.
- **A truly fresh machine.** The same machine was purged and its volume group made again. Its installed packages, `runsc`, the image cache under `/var/tmp`, and the test bed survived. A new machine would also pull the Postgres image again.
- **The old certificate's expiry.** It was still valid. A restore after its expiry would need a new issue; not tried.
- **Restoring the node's key** from the backup, so the old incarnation is not replaced. Not tried.
- **A restore with no test bed:** a real domain's DNS provider and certificate authority are outside the machine and were not touched by the loss here either.

## Build log: a route's DNS record

The design's sixth principle says that once a domain is declared, a route under it needs nothing set: it gets its DNS record and its certificate unasked. Until now only the certificate came. The domain's `records` half was declared in the kind, but plan refused `records: dns` with R0403 ("this release cannot do what the domain asks": writing DNS records for routes). C8 found the gap. This slice builds the half. Plan no longer raises R0403 for it. The code stays declared and unused.

### What runs

- **`controller:records`**, a new controller and actor (`internal/controllers/records.go`). For each domain with `records: dns`, it keeps one address record for:
  - every live route whose host falls under the domain (the domain whose certificate covers it, longest first);
  - each gateway's `sign_in_host` under the domain.

  The record points at the address of the gateway that serves the host.
- **A new decision kind, `dns_record`.** It belongs to the domain and is named for the host. Its fields are `host`, `type`, `value`, `ttl`, `zone`, `for` (`route home/app` or `gateway home sign-in`) and `status`, which is `kept` or `removed`.
- **It removes exactly its own records.** The order of each step ensures it:
  - A record is decided (a row with `kept`) before it is written, so every record the controller may have written has a row.
  - A record is deleted at the DNS host before its row says `removed`. A crash between the two repeats the delete, which removes nothing the second time.
  - A changed address removes the old value, records the new one, then writes it.
- **A name that already holds something is left alone.** Before a host's first write, the zone's authoritative servers are asked, without recursion, what the name holds (A, AAAA, CNAME). If it holds anything, nothing is written, and the route gets R0213 or the gateway R0703. The diagnosis says what the name holds and what the cluster would write. It opens only when the object has no other open diagnosis.
  - The name is asked again every two minutes. The diagnosis ends when the route goes, or when the name is clear and the cluster's record is written.
  - The zone's wildcard does not count: an answer equal to a random sibling name's answer is the wildcard's.
- **A record goes when its host goes.** The route is deleted, its host changes, the gateway's sign-in host changes, `records` is set to `none`, or the domain is deleted. In each case the record is removed.
- **A self-check of the credential** runs once when the half is declared and again whenever its DNS set-up changes, as the certificates half does.
  - It writes an A record at `nextgen-self-check-<random>.<domain>` with 192.0.2.1 (a documentation address). It waits until every authoritative server answers it, then removes it.
  - A failure opens R0410 on the domain. Nothing is written or removed until the check passes.
- **Every kept record is re-checked** at the zone's servers every two minutes and written again if it is gone.
- **Writes go through `internal/dnswrite`.** New calls: `AddAddress`, `RemoveAddress`, `At`, `WaitAddress` and `SelfCheckAddress`. They write A and AAAA records only, at a plain host name under the domain: never a name with a `_` label, a wildcard, or a name outside the domain.
- **Plan.**
  - The domain's plan has a `records: dns through <method>` line.
  - Plan refuses a records half with no method or credential (R0404, half `records`), and `rfc2136` with no server or key name (R0405).
  - A route's plan has one line, either:
    - `record: A app.<zone> -> <address>, TTL 300 s, written in zone <zone> through rfc2136 by domain trial; removed when the route goes or moves; ...`, or
    - `record: none written; domain X has no records half, so DNS must already answer <host> with <address>`. That is the owner's home set-up today: a wildcard at the router.
  - A route's delete plan says `record removed: A <host> -> <address>`.
  - A domain's delete plan, or a change to `records: none`, lists every record that goes, "and no other".
- **`nextgen domain check`** now says what the records half needs:
  - BIND: `grant KEY zonesub TXT A AAAA`, or a second key set as `records_credential`;
  - Cloudflare: the same Zone.DNS:Edit token;
  - a delegated `_acme-challenge` CNAME does not serve this half;
  - without the half, the owner's DNS must answer each route's name.
- **The test bed.** Its key may now write A and AAAA records as well as TXT. `TESTBED_DNS_LOCAL=127.0.0.1` (opt-in; unset, nothing changes) makes named answer on that address's port 53 too. named binds only an address an interface holds, so 127.0.0.2 does not work. A process given a `resolv.conf` naming it then resolves the zone with the system's own resolver.

### Choices for the owner (the design is silent on each)

1. **TTL 300 s.** A moved or deleted route's old address can stay cached for up to five minutes. A shorter TTL means more queries at the DNS host.
2. **The address is the gateway's `address` field, one value.** In this build a gateway has one node and one address, so a record has one value: A for IPv4, AAAA for IPv6. A gateway on several nodes would need one value per node address in one record set, and a rule for a node that is down. Not built.
3. **A private address is written as it is, in any zone.** This is the owner's home case: a LAN address in a public zone, or in a local one. Cost in a public zone: the LAN address is published, though only reachable inside. The plan line shows the address before anything is written.
4. **A record the owner made with the same address still counts as foreign.** It is left alone, R0213 says so, and the cluster never removes it. The other choice, adopting it, would delete the owner's record when the route goes.
5. **A sign-in host gets a record too,** since a browser must find it as well as the route.
6. **Records come with a declared route, not a ready workload.** The record exists before the instance is ready. A route whose gateway does not exist gets no record.
7. **Each half of a domain keeps its own diagnosis.** The certificates half's R0401 and R0402 and the records half's R0410 may both be open at once. Neither replaces or ends the other (`view.OpenDiagnosisOf`; the certificates controller now looks only at its own codes). That breaks "at most one open diagnosis" for domains. A single object per half would keep it.
8. **The halves share `dns_server`, `dns_key_name` and `zone`.** Only the method and the credential can differ.
9. **The rows are never tombstoned,** since a controller cannot write a tombstone. A removed record's row stays as history with `removed`.

### Results

- **`scripts/certs-testbed.sh` on the trial machine, step 4h, fake node: PASS** (the whole script passes).
  - After `records: dns` is applied, the self-check passes and `page.<zone> A 192.0.2.10` (the gateway's address) is answered 2 s later, with nothing set on the route.
  - The decision reads `A page.<zone> -> 192.0.2.10, TTL 300 s, in zone <zone>, for route t1/page`.
  - A new route's plan names its record.
  - A name holding a record the cluster did not write keeps it, and R0213 opens.
  - A deleted route's record is gone from the zone's server 1 s later.
  - When the route at the foreign name is deleted, R0213 ends and the foreign record stays.
  - Neither the TSIG secret nor a key is in any file.
- **`scripts/home3.sh`** additions:
  - the app's host and the sign-in host get their A records with nothing asked;
  - the signed-in page is fetched by name, with the system's resolver pointed at the zone's server, and no `--resolve` or `--connect-to`;
  - a foreign record is left alone with R0213, and the diagnosis ends when that route goes;
  - after the power-off, with the test bed started again, the record is still there;
  - the app route's delete plan names its record, and deleting the route removes it within a minute while the sign-in host's record stays.

  `home3.sh` also sets `NEXTGEN_TEST_HOOKS=1` in the agent's environment, so the gateway may reach the test provider on loopback, as `home-sign-in.sh` does since 0b3ed30. Without it, sign-in fails at the code exchange (502).
- **`RUNS=1 scripts/home3.sh` from a fresh install: PASS, 32 machine checks passed, 0 failed.** Built from f4df6a5 plus 17 changed files in the tree. The power-off was survived with no hand: the page answered again 79 s after it.
- **Stages 1 and 2 pass** on the laptop. Stage 1 now counts 20 seed kinds. Stage 2's R0403 check became R0404 for a records half with no credential.

### Not shown

- Cloudflare, AAAA, a gateway whose address changes (the move path), the self-check failing on a real node, and a domain deleted while it still holds records. R0407 normally removes the routes first.
- An owner's wildcard in the zone, which the controller should not count as foreign.
- `records: none` turned on a live domain.
- Laptop clients still use `--resolve`, because the laptop cannot reach the test bed's DNS.

### For the owner

- Turn the half on:
  - add `"records": "dns"` to the domain object;
  - give the credential the right to write address records (BIND: `update-policy { grant KEY zonesub TXT A AAAA; };`; Cloudflare: the token's Zone.DNS:Edit already covers it);
  - run `nextgen apply -f domain.json --tenant root`.
- The hand-made wildcard lives in the router's resolver, not in the zone, so the controller never sees it and it blocks nothing. While the router answers names under the domain itself, its answer wins for LAN clients. Remove it once each route's record is answered at the zone (`dig @<a zone server> app.<domain>`).
- `nextgen domain check <domain>` says what each DNS host needs.

## Build log: restore as a command

The restore drill passed only because the script knew things the owner would not. This closes four of those gaps in the control plane. The drill's steps for the volumes and the dump are unchanged.

### 1. `nextgen restore`

```text
nextgen restore --from BACKUP --secret-key FILE --dir D [--tokens F] [--secret-key-to F]
                [--replace] [--node-lost NAME]... [--node-kept NAME]...
```

`--dir`, `--tokens` and `--secret-key` mean what they mean to `nextgen server`. `--secret-key-to` is where the server reads its key, when the owner's copy is somewhere else. The command runs as the user that will run the server, with the server stopped.

Before anything is put in place it:

1. refuses a running server (it tries the store's own lock), a key inside the backup, and a key that would land inside the store's directory;
2. lists what it would replace and stops unless `--replace` is given: the store's directory (its newest snapshot's index and times), a different token file (whose tokens stop working, by name), a different root key. With `--replace` each is renamed beside the new one as `*.replaced-<time>`. Nothing is removed;
3. copies the backup twice into a scratch directory beside the store's directory and checks each copied file against the MANIFEST: the copy is what is checked;
4. reads the token file, verifies the log, and opens the sealed file with the key (a wrong key is refused with the server's own line);
5. starts the store on the second copy and **opens every secret version the store names**. A version that is missing from the sealed file, or does not open, is named with its tenant, and the restore ends there. The second copy is thrown away, so what is put in place is the backup's bytes;
6. asks about each node the backup records (see 3 below).

Then the key, the token file, and last the store's directory by one rename. Each file is mode 0600 and each directory 0700, owned by the command's user. The store carries a marker, `restored`, written into the copy before the rename: the time, the backup's name and time, and the backup's last revision. The server prints it at start, shows it in `status` (`restored_at`, `restored_from`, `restored_index`), and says that "last stop: not clean" is expected at the first start, since a backup is a copy of a running store.

It ends by printing what the backup does not hold and the command for each: the tokens (hashes only; one `token add` line per person, agent and node in the restored file), the server's flags, the backup's own settings, each node's session, each volume by tenant and node with `volume replace NAME --empty`, everything observed, and the changes since the backup.

### 2. A started control plane does not assert what it cannot know

**Why the two paths differed.** `explain` was given when the control plane started and said "reports from before this control plane started are not kept". `view workload` was not: it printed the stored outcome as it stood. `ready` came from the evidence in memory, so it read `unknown`, beside an outcome that read "converged ... ready for 11040 ms".

**The rule, after every start, not only a restore.** Reports live in the memory of the control plane that counted them. So a decision made at or before this start's index, about an instance on a node that has not opened a session since, is shown as not known. After a restore the line names the restore's time; after an ordinary restart, the start's.

| View | Reads | After a start, before the node connects |
|---|---|---|
| `view workload`: outcome | a stored decision | "not known since the restore at T: decided before it, and node N has not connected since", then "before it: converged at ..." |
| `view workload`: instance state, open diagnosis | stored decisions | the same note on each |
| `view workload`: ready, now, output | evidence in memory | already `unknown` and empty |
| `view workload`: volumes | evidence in memory | already "not reported" |
| `node`: session | memory, plus the stored record | "not known since ...: none has opened since. The recorded agent is waited for; another agent under this name is refused for N s". Before, "none open; expires in 64.8 s unless heard" |
| `node`: gateways served, routes not served | the node's last report, in memory | already empty |
| certificates on nodes | what the control plane sends, from the store | not an observation |
| `explain` | stored decisions, with the start | already says it |

`--field outcome.state` and the JSON `state` still give the stored state, with `not_known` beside it. A script that reads only the state right after a start reads what was decided before it.

### 3. The old node's session

The suggestion was to end every recorded session at the restore, because no connection survived it. That reason is true of every restart, and the wait is not about connections: it gives an agent that still runs instances the time to reconnect before another agent takes its name. A restore does not show the node's machine is gone. A control plane restored on its own machine, or rolled back in place, has nodes that still run. Only the owner knows.

So the owner says it, once, to the restore: `--node-lost NAME` or `--node-kept NAME` for each recorded node, and the command refuses until each has an answer, saying what each means.

- **Lost:** the recorded session is counted as ended at the restore. The first agent with the node's token takes the name at once, by the same takeover decision, whose reason says so. The cost is stated in the refusal: if the old agent does still run, two agents act under one name until the old one next connects and is told to stop (S0102).
- **Kept:** nothing changes. The old agent reconnects as itself; another agent waits the full grace.

The mark holds only while the node's record is still the backup's. Any session opened after the restore, the new agent's included, is protected by the unchanged rule.

### 4. Tokens

A node's token added to the file was seen without a restart, on the node route only, when an unknown token arrived. A person's or an agent's was read at start only. A removed token of any kind kept working until a restart or a `node remove`. The stage 4 header was true for nodes alone.

Now every request that carries a token first checks whether the token file changed (one `stat`: another file, size or time) and, if so, reads it and runs enrolment. A token added is accepted, and a token removed is refused, at the next request. A file that does not read keeps the tokens in force and is tried again at most once a second.

A0100 now says what to check: that the token was made for this control plane, that a lost token is made again with `token add` on the control plane's machine, and that after a restore a token made since the backup is not in the file. The node's A0100 says the same for `--node`. The answer names no path.

### The scripts

Changed only where the command replaces a hand step:

- `scripts/home-trial/restore-drill.sh`, step 1: `sha256sum -c` and the two `cp -a` lines are now `nextgen restore` into the scratch directory. New pass-through flags `--node-kept` and `--node-lost`. Header updated.
- `scripts/home-restore-drill.sh`, second life: the key's `install -o root`, the `rm -rf` and `cp -a` of the store and token file, and the server restart after `token add` are gone. In their place: `nextgen restore` run as the owner first would (refused while the server runs, then for what it would replace, then for the node), then with `--replace --node-lost node-1`. The drill now fails if the new agent is made to wait.
- `scripts/backup-drill.sh`: one expected line. A sealed file older than the store is now refused by step 1 as "missing from the backup's sealed file".

### Results

One run of each, on the files as they are in the tree.

- **`scripts/home-restore-drill.sh`, second build machine (amd64): PASS.** The page served and the database answering 46 s after the install began (106 s before). The new agent's session opened 1 s after it started (65 s before), with no S0101; the takeover's node record shows the old incarnation replaced. 153 rows restored of 374 acknowledged, the 221 lost being exactly those after the dump. The password's and the certificate's hashes are the first life's.
- **What the owner typed for the control plane:** `systemctl stop` of the three units; `nextgen restore ... --replace --node-lost node-1`; `systemctl start nextgen-server`; `token add` for the owner and the node; `systemctl start nextgen-agent nextgen-gateway`. No `chown`, no `cp`, no server restart.
- **What the command told them on the way:** "a server is running on /var/lib/nextgen/server: stop it first", with the units; then the three things it would replace (the fresh install's store, its token file "which holds node node-1, person owner: every token in it stops working", and its different root key); then the question about node-1. Each refusal ends "(nothing was changed)".
- **Before the node spoke,** `view workload pg` read "outcome not known since the restore at T: decided before it, and node node-1 has not connected since", with the stored line under "before it:", and `node node-1` read "session ended at the restore of T, where this node was given as lost". Once the node connected, `ready` and the volume's "missing" line were its own reports.
- **A0100,** with the fresh install's tokens: the new text for the person and for the node, the latter in the agent's log.
- **`scripts/backup-drill.sh`, same machine: PASS.** 34 secret versions opened before the store was put in place; a sealed file older than the store refused as "secret late version 1 in root/bk is missing from the backup's sealed file".
- **`scripts/stage1.sh` and `scripts/stage2.sh`, on the laptop: PASS.**
- **A check kept outside the tree,** with a fake node at a tenth of the timings: a person's token added to a running server is accepted at the next request and refused at the next request after `token remove`; six refusals (an existing store, a wrong key, an unanswered node, a version missing, a version that does not open, a file that does not match the MANIFEST) leave no store, token file or scratch directory; a node given as kept makes a new agent wait the full grace; a third agent after the restore is refused S0101; a second restore over the first keeps the first as `*.replaced-<time>`.

Built for darwin, linux/arm64 and linux/amd64. The node protocol is unchanged.

### Not shown, and limits

- **A node given as lost that still runs.** The S0102 path it relies on is stage 2's; the two together were not run.
- **A restore that fails between the renames.** The message says what is in place and to run again with `--replace`. Not forced.
- **A backup from an older build.** The command reads the store with this build's kinds and refuses one it cannot read.
- **The scratch copy.** The check costs two copies of the backup beside the store's directory. The store's own fatal errors end the command with a `member:` line and leave the scratch directory, which holds a copy of the key.
- **The token file check** relies on the file's size, time or identity changing. `token add` and `token remove` change the size.
- **`token remove` on a node** is now seen at the next request. Its open session stays until it next connects.
- **`--field outcome.state`** is unchanged, as above.

### What this means for the ADRs

- Restore is a command with a stated contract: every secret value opens before anything is put in place, and nothing is removed.
- Evidence does not outlive the control plane that counted it. Every view of a decision made on reports says so after a start.
- A restore asks the owner whether each node is lost or kept. The session rule has one stated exception, the owner's word at a restore.
- A token file change takes effect without a restart, for every kind of token, removal included.

## Build log: shown after level 2 (control plane)

Things the control plane had not shown, each shown by one short run. The runs are on the laptop, in an Ubuntu container that holds the test bed (BIND and Pebble, `TESTBED_NO_VG=1`), with a linux/arm64 build. The script is `scripts/cp-shown.sh [STEP...]`. Steps 1 to 6 are its steps. Step 7 was run by hand, as written below. Each step starts a new store, and step 6 runs in step 5's store.

### Results

1. **`records: none` on a live domain, and the records half removed: PASS.**
   - With records written for routes `a` and `b`, the plan for `records: none` reads: `records removed at the DNS host, the ones controller:records wrote and no other: A a.<zone> -> 192.0.2.10, A b.<zone> -> 192.0.2.10`.
   - Both records were gone 2 s after the apply. Each removal is a decision with the reason "the domain's records half is set to none". A record at `other.<zone>` that the cluster did not write was not touched.
   - Turning the half back on wrote the records again. Removing the field from the object (a put without `records`) gives the same plan and the same removal.
2. **A gateway whose address changes: PASS.**
   - Both records followed the gateway to its new address in 3 s. The two names were sampled four times a second, and not one sample was empty.
   - **Defect fixed** (`internal/controllers/records.go`, `moveRecord`). The move used to remove the old value before adding the new one, so for that moment the name answered nothing. Now it is make before break: write the new value, wait until the zone's servers answer it, remove the old one, then update the row. A crash at any point leaves the row on the old value, and the next pass repeats the steps, each a no-op by then.
   - For a few seconds both values answer, and a client may get either. With or without the overlap, a resolver that cached the old value keeps sending clients there until the TTL ends (300 s).
   - **The test bed's method.** RFC 2136 could replace the value in one update message, removing the one old record and adding the new one atomically. libdns's `SetRecords` deletes the whole set at the name first, which would also remove a value the owner added there, so it is not used.
   - **A hosted provider's API** (Cloudflare) has no transaction across records. Make before break is the only order with no window, and it is what runs. Not run against Cloudflare.
3. **AAAA: PASS.** The gateway's address was changed to `2001:db8::10`. The A records were removed and AAAA records written, by the same make-before-break move. A route added afterwards got AAAA. No A record was left.
4. **The records self-check failing and recovering: PASS.**
   - The test bed's key was limited to TXT records, as it was before the records half was built. The self-check then failed at once with R0410, saying `add A nextgen-self-check-<random>.<zone>: dns response error code "REFUSED"`. No record was written.
   - With A and AAAA granted again and nothing changed in the store, R0410 ended and the route's record was written 61 s later, at the next attempt after the backoff (1 min, doubling to 1 h).
   - Fixing the DNS host's policy does not wake the controller. Changing the domain's set-up does: it runs a new self-check at once.
5. **A `tls-*` secret the certificates controller did not make: PASS after a fix.** R0606 ending: PASS.
   - **Defect fixed** (`internal/controllers/certificates.go`, `order`; `internal/secrets/service.go`, `CanWrite`). With a person's `tls-tb` in the store, the controller placed the ACME order and the authority issued the certificate. Only then was keeping the key refused (`P0401 its writer is owner`), so the certificate was thrown away. Each retry would order again, and at Let's Encrypt every order counts against the account's limits.
   - Now, before any order, it asks the secrets service whether the key could be kept: a plan that writes nothing. R0402 opens in 2 s with `nothing is ordered, since the certificate's key could not be kept: secret tls-tb refused: P0401 its writer is owner; destroy each version that has a value, nextgen secret destroy tls-tb --version N --tenant root, and controller:certificates makes its own`.
   - Once the owner destroyed v1, the certificate was issued 66 s later, at the next attempt after the backoff, with its key in `tls-tb` v2, made by `controller:certificates`.
   - **R0606.** A person's `sign-in-key` gets R0606 on the identity provider. Once its version was destroyed, R0606 ended 2 s later and the control plane made its own key. The provider was re-read every 3 s in this run (`NEXTGEN_SIGNIN_REFRESH=3s`); by default it can take up to 10 min.
6. **An agent's commands on the control plane's own secrets: PASS.**
   - Thirteen commands were run with an agent's token: reveal, set, `set --stage`, roll, destroy and generate on `sign-in-key`, `tls-tb` (made by the controller), a `tls-` name not made yet, and `acme-account`. Every one was refused and nothing changed.
   - `reveal` gets S0403 ("agents are not shown secret values"): the rule for agents is checked first, whatever the secret. The others get P0507.
   - A root workload that names `tls-tb`, applied by the agent, got P0507.
7. **A store made before tonight's kinds: a defect, fixed** (`cmd/nextgen/server.go`, `sameSeed`).
   - A store was written by a build of 1f62db4, before `identity_provider`. This build used to exit at start with `nextgen server: kind "dns_record": store: not found`: a refusal, but not one that says why.
   - Now the server compares the store's kinds with this release's seed before it starts anything else, and refuses in one line:

     ```text
     nextgen server: this store was made by an earlier release and this release does not open it: it lacks kinds identity_provider, provider_metadata, dns_record and fields workload.user, gateway.sign_in_host, placement.user, volume_node.contents; a release does not change a store's kinds in this build, so start the store with the release that made it, or start this one on a new directory
     ```

   - The store is unchanged by the attempt: the old build opened it again and found its seed and a clean last stop.
   - **For the check-in report:** a trial store does not survive a build that adds a kind or a field. The owner keeps the release that made the store, or starts again. Upgrading a store's kinds is not built.
8. **Scale with everything on.** `scripts/cp-scale.sh` (its own script, about 5 minutes, run by nothing else) builds this store: 5,000 tenants, one domain on the test bed with both halves, and 200 tenants each with a workload and a route, served by one fake node. One run, in the container (2 CPUs):
   - **Applying.** 5,000 tenants applied in 1.0 s. The 200 workload-and-route changesets took 246 s, **1.2 s each**. Every record was answered 4.7 s after the last apply, and there were 200 `dns_record` decisions.
   - **Start-up** of the full store: serving in 0.8 s. **Memory:** 78 MiB resident while the fake node was served (peak 86 MiB); 56 MiB after a restart. **Store size:** 13 MB (state.db 7.0 MB, raft 5.1 MB).
   - **controller:certificates:** 2 ms a pass when idle, longest 1.8 s while the routes were applied.
   - **controller:records:**
     - An idle pass takes **1.4 s**, and passes run every 2 s, so the controller is reading about 40% of the time.
     - The pass that checks every kept record (the first after a start, then every 2 minutes) took 2.0 s and sent **802 DNS queries, 4 per record**: A and AAAA at the name, and again at a random sibling name to detect a wildcard.
     - While routes were being applied, passes took 19 s on average and 46 s at the longest.
     - A pass never overlaps the next: one goroutine runs pass, then wait. A long pass delays everything behind it, so a new route's record waits for the pass in progress to end.
   - **Findings with numbers:**
     - **The route apply walks every tenant.** The host-uniqueness check (`routedBy`, `internal/admission/routes.go`) lists the routes of all 5,000 tenants on every route put: 1.2 s an apply here. At 10 times the tenants it would be about 12 s an apply. Filling N tenants with a route each costs N times the tenant count, which is quadratic. An index on the route's host would make it one lookup, but it changes the route kind, so it needs a fresh store or an upgrade path (item 7).
     - **controller:records reads every tenant every pass,** through `view.Routes`. That is 1.4 s every 2 s at 5,000 tenants, and about 14 s at 50,000, when the pass would never rest. It should read only when something changed, as the certificates controller's passes do (2 ms).
     - **DNS queries grow with the records, and with a hosted DNS host they cost more.** It is 4 queries per kept record every 2 minutes against the test bed, which is named directly (`--dns-authority`). Without that flag, `Servers` looks up the zone's name servers and their addresses again on every call, so each record costs that lookup on top. At 2,000 records and 30 ms per query, the 2-minute check would run about 4 minutes, longer than its own period.
     - Nothing hit a read budget.

### Changed

- `internal/controllers/records.go`: the move is make before break.
- `internal/controllers/certificates.go` and `internal/secrets/service.go`: nothing is ordered when the certificate's key could not be kept.
- `cmd/nextgen/server.go`: an older store is refused in one line.
- `scripts/cp-shown.sh` is new, and so is `scripts/cp-scale.sh`, with a test hook (`NEXTGEN_TEST_PASS_TIMES=1` under `NEXTGEN_TEST_HOOKS=1`) that logs every pass's time. Without the hook, a pass over 1 s is logged, and so is a records pass that sent DNS queries.

No protocol change, and no change to the node's files or `docs/`.

### Not shown

- Cloudflare for the records half.
- The move through a crash between its steps.
- A domain deleted while it holds records.
- `nextgen restore` of a backup made by an earlier release. Restore starts the store on a copy, not through `nextgen server`, so whether it says the same is not known.

## Build log: shown after level 2 (node)

Items from the list of what nobody had shown, run on the trial machine (amd64, 4 GiB, `runsc` release-20261130.0). Each was built from the shared tree at the commit named, with other implementers' uncommitted changes in it. The runs are `scripts/home-shown.sh ITEM` unless named otherwise. Each starts from a fresh install by `home3.sh node setup` and ends with `home3.sh node clean`.

### Results

| # | Item | Commit | Result |
|---|---|---|---|
| 1 | A new sign-in after a hard power-off (`home-shown.sh signin`) | 879cbe9 | PASS. The test bed and the test provider now run as units. A person with an empty cookie jar signed in with no hand: 200 after 4 redirects, 11 s after ssh came back (70 s after the power-off). The visit count went on from before the power-off (2). |
| 2a | `scripts/home1.sh` (level 1), on the trial machine with `STAGE4_SSH` | 879cbe9 | PASS. No drift to fix. |
| 2b | `scripts/secrets-node.sh` | 879cbe9 | PASS. No drift to fix. |
| 3 | Six power cuts (`home2-powercut.sh`), with the domain's records written and an outbound workload | 879cbe9 | PASS, 6 of 6. No acknowledged store write or counter value lost (591 store writes; the counter reached 977). Back in 6 to 9 s (sysrq) and 67 to 72 s (Hyper-V). IPv4 forwarding after every cut: off, with no marker and no table, before the agent started; then on, with the marker and the table. |
| 4 | A gateway and an agent restart, 8 s into a WebSocket and a 60 MiB download through a signed-in route | 879cbe9 | See below. |
| 5 | 200 applies of a changed workload | 879cbe9 | One thing grew without bound: ended executions' directories, fixed. Agent memory grew 9 MiB. See below. |
| 6 | The log cap and the journal after that | 879cbe9 | PASS. No secret value found (below). |
| O1 | IPv6 forwarding: guarded like IPv4 (the verifier's finding) | 6fc9271 | Fixed. See below. |

**Item 1, how.**
- `testbed.sh units` runs named and Pebble as units of their own, `ng-testbed-named` and `ng-testbed-pebble`, enabled, with the same commands and pid files as `up`. `down` removes them.
- `testbed.sh provider-unit POST -- CMD...` runs the test identity provider as `ng-testbed-oidc`, after the server.
- **The provider cannot keep its keys.** `nextgen debug oidc-provider` makes a new TLS root and new signing keys at each start, and has no flag to keep them. The workaround is in the unit only. Its `ExecStartPost` waits until the provider answers under its new root. It then declares the identity provider again with that root, and the control plane reads the provider again.
- Just after such a restart, the first sign-in got 502 at the callback, after 2 redirects; one 4 s later passed. The gateway has the old root until the new read reaches it. A real provider keeps its keys, so this is a property of the test tool.
- Pebble also makes a new issuing root at each start. The served certificate was issued under the first one, which the test keeps. A renewal after a reboot would be under a new root.

**Item 4: what the client sees.**

| Restart | WebSocket | Download (60 MiB at about 2 MiB/s) | Right after |
|---|---|---|---|
| `systemctl restart nextgen-gateway` (took 5.0 s) | Closed by the other end, 13.2 s in: the 5 s the gateway waits at stop, then EOF. 26 echoes before | curl exit 18, "Transferred a partial file": 25,161,728 of 62,914,560 bytes | A new WebSocket with the same cookie: 101, 6 echoes. The cookie survives a gateway restart |
| `systemctl restart nextgen-agent` (23 ms) | Open for all 25 s, 50 echoes, none lost | Complete: exit 0, 62,914,560 bytes | 101, 6 echoes |

- A gateway restart ends every open connection: an upgraded one when its process exits, and a download when the 5 s shutdown wait runs out.
- For those 5 s, no new connection is accepted.
- An agent restart does not touch the data path.

**Items 5 and 6: 200 applies of a changed workload.**
- Each apply changed the workload's command; the script waited until the new generation was ready. All 200 were ready within 30 s: 445 s in all, generation 201 at the end. The workload printed 40 KiB at each start.

| Measure | Before | After 50 | After 100 | After 150 | After 200 |
|---|---|---|---|---|---|
| Server memory (RSS) | 36.6 MiB | 37.2 | 37.8 | 40.0 | 41.4 |
| Agent memory (RSS) | 21.4 MiB | 22.6 | 25.1 | 27.3 | 29.8 |
| Gateway memory (RSS) | 19.9 MiB | 18.3 | 17.5 | 17.5 | 17.6 |
| Store directory | 1.9 MiB | 2.3 | 2.7 | 3.1 | 3.6 |
| Image cache | 117 MiB | same | same | same | same |
| Execution directories | 4 | 54 | 104 | 154 | 204 |
| Bundles, sandboxes, namespaces, cgroups | 4 each | 4 | 4 | 4 | 4 |
| Logical volumes | 2 | 2 | 2 | 2 | 2 |
| Lines in the nft table | 123 | 123 | 123 | 123 | 123 |
| The agent's own log | 4 KiB | 8 | 12 | 20 | 28 |

- **Grew without bound: ended executions' directories,** one per change, for good. Each holds a record, `exit.json` and a log capped at 1 MiB. After 200 changes there were 204 directories and 13.0 MiB of logs. **Fixed** (`internal/agent/agent/exe.go`, `pruneEnded`): when an execution ends, only the newest 3 ended executions of that instance keep their directory. The repeat is under "Fixes, shown".
- **The agent's memory grew 8.4 MiB over 200 changes,** about 43 KiB a change, and had not come down 15 s later. It is not known whether this is the Go heap not yet returned or something kept; not looked into. The server's 4.8 MiB is the same question; the store grows with history by design.
- **Bounded:** bundles, sandboxes, namespaces, cgroups, logical volumes, the rule set and the image cache.
- **The agent's own log** (`/var/lib/nextgen/agent/log`) is appended for good, with no cap: 28 KiB after 200 changes, about 120 bytes a change. Not fixed; a day of such churn is far below any disk.
- **The log cap held:** the largest execution log was 1,017,416 bytes, under the 1 MiB cap. The nextgen units' journal was 551,238 bytes. The machine's whole journal is 480 MiB, from many runs, and not this run's.
- **No secret value outside the ramfs:** each delivered value of at least 12 characters (3), and the provider's client secret, was looked for in the whole journal, under `/var/lib/nextgen`, in `/etc/nextgen/*.env` and in the image cache. None was found, and none was printed.

### O1: IPv6 forwarding

- **Before:** `hostSetup` wrote `net.ipv6.conf.all.forwarding = 1` at every welcome, with no marker and no guard. Neither `agent clean` nor a stop of everything (S0110) turned it back. This run found it at 1 on a machine with no installation, left by the runs before.
- **Is it needed?** Yes. Each instance has its own namespace and veth. A call between two instances on one node comes in on the caller's veth and goes out on the callee's, and the kernel forwards that only with IPv6 forwarding on. The gateway's traffic to an instance leaves the host itself and is not forwarded.
- **Now (`adopt.go`):** IPv6 is handled exactly as IPv4, through one `family` type.
  - When it is off: the marker `/run/nextgen/ipv6-forwarding` is written first. Then the rules are loaded, with `meta nfproto ipv6 iifname != "ngh*" oifname != "ngh*" drop` in the forward chain. Only then is the setting turned on.
  - When it is already on: no marker and no guard, and the agent never turns it off.
  - `agent clean` and a stop of everything turn it off, if the marker says the agent turned it on, before the table goes.
  - `accept_ra 2` on the uplink is still set first, as before.
- The guard is a new argument to `netns.Ruleset`, which has one caller.

### Fixes, shown

One run of `home-shown.sh fixes 200`, built from 6fc9271 with the two fixes. Each line below is the run's own.

| When | IPv6 forwarding, marker, guard | IPv4 forwarding, marker, guard | Table |
|---|---|---|---|
| Before the first start | 1, no, no: left on by the runs before the fix | 0, no, no | no |
| Running (the setting was already on, so not the agent's) | 1, no, no | 1, yes, yes | yes |
| After a hard power-off, before the agent started (a boot unit ordered before it) | 0, no, no | 0, no, no | no |
| After the power-off, the agent running | 1, **yes, yes** | 1, yes, yes | yes |
| After `install.sh remove --purge` (`agent clean`) | **0**, no, no | 0, no, no | no |

- With the IPv6 guard loaded, the app's call to Postgres still worked: after the power-off, a new person signed in and the page, which reads Postgres, answered.
- **Execution directories after 200 changes: 7** (4 live, 3 ended), against 204 before the fix. The memory and the other numbers were as in the first run: agent 21.8 to 30.4 MiB, server 35.6 to 41.8 MiB, store 1.8 to 3.5 MiB, everything else flat.
- The "all execution logs" byte counts above include files named `log*` inside the bundles' root filesystems. The largest file, 1,017,416 bytes, is a capped log.

### Changed

- `internal/agent/agent/exe.go`: `pruneEnded`, keeping the newest 3 ended executions of each instance.
- `internal/agent/agent/adopt.go`, `agent.go`, `rules.go`, `internal/agent/netns/rules.go`: IPv6 forwarding with a marker and a guard, as IPv4. No protocol change.
- `scripts/home-trial/testbed.sh`: `units` and `provider-unit`, additively; `down` removes the units.
- `scripts/home2-node.sh` and `home2-powercut.sh`: the domain writes its records; a workload declares outbound; a boot unit records forwarding before the agent starts, and each cut checks it.
- `scripts/home-shown.sh` is new.

### Not shown

- **Where the agent's 43 KiB a change goes.** It needs a heap profile, about 30 minutes.
- **A longer churn.** 200 changes took 7.5 minutes. A day of household churn is fewer changes than that.
- **The verifier's open connection after `outside` shrinks.** It was not run. The cost is as documented: an open connection is not cut.
- **A gateway restart that keeps open connections.** None does today: the gateway is one process.

## Build log: fixes from the third independent check (DNS records)

The check (`reports/level2-verification.md`, "Third check at 126c8e2", D1 to D5) found that the records half wrote the gateway's address beside the owner's own records in three cases, and called its own record foreign for good after a restore. Its summary: records should only be turned on for a zone with nothing hand-made in it. A home zone is full of hand-made records, so the half now decides from what the zone holds, and proves in the zone what the cluster wrote.

### What changed

- **Ownership is proved in the zone** (D4, and the basis for the rest; `internal/dnswrite/address.go`, `internal/controllers/records.go`).
  - Beside every address record the controller writes one TXT record at `_nextgen.<host>`. Its value is `nextgen cluster=<id> v=<token>` (see the change after acceptance below; the first version also named the route, which published it).
  - A name is the cluster's own if and only if that record is there and names this cluster. The two are written in one update where the method allows (rfc2136: one message, so neither is ever there without the other), and removed together.
  - **The cluster's identifier** is the root tenant's ID. The seed writes it once, the store keeps it, and a restore brings it back. Two stores restored from one backup share it, and would each take the other's records for their own.
  - **The companion name collides with nothing.** Its first label starts with `_`, which no host may (P0104), so it is never a route's host. `_nextgen` is not `_acme-challenge`, so it never meets a challenge record, the wildcard's (`_acme-challenge.<domain>`) included. A wildcard `*.<domain>` in the zone is never read as an explicit record at it, because the listing below holds only records written at their own names.
  - **After a restore** that forgot a record, the controller finds the ownership record. The address record is then the cluster's own: the row is decided again ("taken back") and the record moves and goes with its route. A name whose ownership record names another cluster, or holds any other TXT, is foreign.
- **The zone's own records decide, not a resolver's answers** (D1, D2, D3). Each pass that has DNS work lists the zone once:
  - rfc2136: a zone transfer (AXFR) signed with the same key, so the server must allow the key to transfer the zone (`allow-transfer { key K; };`; the test bed now does).
  - Cloudflare: its API's record list, every type, paged.

  A listing that fails writes and removes nothing, and the pass is tried again after the backoff. The self-check now also writes an ownership pair at a random name and finds both in the listing, so a key that cannot list fails at set-up with R0410 and says so.
- **Anything at the name is foreign, of any type** (D2): A, AAAA, CNAME, MX, TXT, NS, SRV, CAA, whatever the listing shows. At the zone's own apex its SOA, NS and keys are left out, and DNSSEC records everywhere. The method lists every type, so no type is unseen. The one case not covered is a server that refuses the transfer, and then nothing is written at all.
- **An explicit record wins, under a wildcard too** (D1). A listing holds `*.<domain>` under the name `*`, never at the host. An explicit `nas.<domain>` is foreign whatever its value. A host that only the wildcard answered is free, and gets the cluster's record, which then takes precedence for that one name.
  - The old check could not tell the two apart. A query answer carries nothing that says it came from a wildcard (only DNSSEC's label count would), so it compared with a random sibling, which an explicit record with the wildcard's value defeats.
  - Cloudflare's API lists a wildcard as its own record named `*.<domain>`, the same distinction.
- **The two-minute check never writes blind** (D3). Before it touches a kept record it reads the listing.
  - Anything beside or in place of the cluster's value, at the name or its companion, opens R0213 (R0703 for a sign-in host). The diagnosis names what the name holds and what the cluster would write, and nothing is written.
  - The owner chooses: delete their record, and the cluster's is written again at the next check and R0213 ends; or delete the route.
  - A record gone with nothing in its place is written again, as before. A move happens only when the name holds nothing but the cluster's own record.
- **The apex** (D5). With the records half on, a route whose host is a domain's apex is refused at plan unless it is in the root tenant: new code R0214, "only the root tenant may route a domain's apex". The controller also skips such a route if one exists from before. No example or script uses an apex route, so nothing breaks. The rest of D5, first come first served for every tenant below the apex, is the owner's question and is not changed.
- **Texts.** The plan's records lines name the ownership record. `nextgen domain check` names `allow-transfer`. R0213's message reads "holds ... in the zone", and its help offers deleting the route.
- **The test bed** (`scripts/home-trial/testbed.sh`) allows the key to transfer both zones, and to write MX, so the scripts can play the owner adding a mail record. `up` does not restart a named already running, so a changed configuration needs `down` then `up`, or a HUP to named.
- **The verifier's script** (`verify/attack/level3-dns-foreign-check.sh`): its throwaway DNS server now answers a signed AXFR, the only change, so the controller can list its zone.

### Results

- **`verify/attack/level3-dns-foreign-check.sh bin/nextgen`, on the laptop: HELD, HELD, HELD; HELD.** The explicit record under a wildcard was left alone (`198.51.100.7`), the MX-only name got no address, and the name repointed by hand stayed `198.51.100.9` after a restart.
- **`scripts/cp-shown.sh 7`, in the container with BIND: PASS**, every line:
  - D1: under a wildcard with the same value, `nas` was left alone with R0213, and `wild`, which only the wildcard answered, was written.
  - D2: MX-only and TXT-only names got no address, and R0213 opened on each route.
  - D3: a name repointed by hand was not written over after a restart; R0213 named both values. Once the owner deleted their record, the cluster's was written again and R0213 ended.
  - D5: an apex route was refused in t1 (R0214) and written for root.
  - D4: a store restored from before `late`'s record took it back ("the zone holds this cluster's ownership record for it, so it is the cluster's own and taken back"). The record then followed the gateway to a new address and went with the route, ownership record and all.
- The full `scripts/cp-shown.sh` (steps 1 to 7) and `scripts/certs-testbed.sh`, in the container: PASS. Stages 1 and 2 on the laptop: PASS.

### Change after acceptance: the ownership record publishes no names

A TXT record in a public zone is readable by anyone. The first value, `nextgen cluster=<id> for=route t1/app`, published every tenant's and route's name, and which hosts are sign-in hosts. The value is now `nextgen cluster=<root tenant ID> v=<token>`.

- **The token** is the first 16 hex digits of SHA-256 over a fixed label, the cluster's identifier, the host and the address written. Its inputs are all public already (the address record beside it, the identifier in the same value), so it reveals nothing new. It is derived, so it survives any restore with nothing to keep.
  - It tells which address at a name the cluster wrote. An owner's value put there in place of the cluster's is never taken for the cluster's, even with the ownership record still there.
  - A move writes the new address with its own ownership record, then removes the old pair.
  - The `dns_record` decision's ID was not used. A store restored from before the record was written does not have it, which is the case ownership must cover.
- **After a restore,** an ownership record of this cluster's can sit at a host that nothing in the store wants: the route was deleted or moved after the backup.
  - The controller removes each address there that a token vouches for, and the ownership record with it. The decision on the domain says so: "<host>: A <ip> and its ownership record removed from zone <zone>: the zone holds this cluster's ownership record for it, and no route or sign-in host in the store wants it (the store was restored from before its route was deleted or moved)". The decision's row marks the record removed.
  - A value the owner put at that name stays, and the reason says so.
  - An ownership record left with no address of the cluster's (a crash between two updates) is removed quietly.
  - Only hosts under the domain are looked at, and only those whose deepest live domain is this one.
- **Shown:** `scripts/cp-shown.sh 7`, in the container, PASS. The value it reads is `"nextgen cluster=01a259d7-... v=4ed3fdadf7f1ae29"`, and the step fails on any other form.
  - New in the step: `gone`, written after the backup for a route the restored store lacks, with a value the owner added there. After the restore its cluster address and ownership record were removed, with the decision above, and the owner's value stayed.
  - `late` was taken back as before.
  - The verifier's script does not read the value, so it is unchanged.
  - The full `scripts/cp-shown.sh` (steps 1 to 7) and `scripts/certs-testbed.sh`, in the container: PASS. The verifier's script on the laptop: HELD.

### For the owner

- **One zone transfer per pass with DNS work,** in place of four queries per record (802 queries at 200 records before). A transfer grows with the whole zone, not with the cluster's records, so a zone with thousands of hand-made records costs a larger transfer every 2 minutes.
- **A DNS host that grants updates but not transfers cannot be used** with rfc2136. The self-check then fails with R0410 and says why.
- **The cluster identifier is public.** Every ownership record carries the root tenant's ID, so anyone can tell that a name is served by a nextgen cluster, and which names are served by the same one. It names no tenant, route or gateway.
- **Cloudflare's path is still unrun.** Its listing and its handling of a TXT beside an address are untested.
- **Not run either:** `home3.sh` on the trial machine with ownership records (the machine is the node implementer's), a crash between a decision and its write, and a zone with DNSSEC.

## Build log: fixes from the third independent check (restore)

The third check (`reports/level2-verification.md`, "Third check at 126c8e2", R1 to R6) found that a backup was trusted as the control plane's own disk, that a node given as lost was not locked out, and four smaller things. Each is fixed below.

### R1. A backup is authenticated

The MANIFEST's last two lines are now the root key's id and a MAC: HMAC-SHA-256 over every byte before the MAC's line, under a key derived from the secrets root key by HKDF-SHA-256 with the label `nextgen backup manifest v1`. The root key is never in a backup, so whoever can write the backup's directory cannot make a MANIFEST that verifies. `nextgen backup mac --dir BACKUP --secret-key FILE` writes the two lines; `scripts/home-trial/backup.sh` runs it as its last step.

`nextgen restore` reads the key first, then checks the MAC, before it reads or believes anything else. It refuses, naming the reason:

- no MAC: "made before backups were authenticated, or its MANIFEST was written again by someone without the root key";
- a MAC that does not verify: "its MANIFEST was changed after the backup was made";
- another key's id: "made under root key X, and the key given is key Y: a wrong key".

`--accept-unauthenticated` restores a backup with no MAC. The refusal names the flag and says what it risks; the restore prints a warning and records `authenticated: false` in the marker.

What the MAC covers: every file's name and SHA-256. Every file restore uses is read once through a root on the backup's directory (`os.Root`, Go's standard library: no name leaves the directory, and a link out of it is refused by the operating system), checked against its SHA-256, and those bytes are what is placed or parsed. The scratch directory is a root too. `internal/agent/beneath` is the agent's and is not imported. The MANIFEST may name only what `backup.sh` writes (a snapshot, log segments, `retained`, the sealed secrets, the token file, a node's key); any other name is refused, so no stray file or database reaches the store's directory.

**`backup.sh` and the unit.** `nextgen-backup.service` runs as root with `--secret-key` from `server.env`, and the key is root's, mode 0600: it could already read the key, and the unit is unchanged. `backup.sh` now refuses to run where the key is not readable, runs `nextgen backup mac`, and removes the backup if that fails. Its header says so.

### R2. A node given as lost is locked out

`--node-lost NAME` now means the node's token and record end at the restore.

- The restore leaves the node's token lines out of the token file it places, and says how many. The old agent is refused at the upgrade (A0100) from the server's first moment.
- At its first start the server ends the node's record exactly as `node remove` does: the same decision, with the restore as its author. The incarnation and its key end; the instances placed there wait for a node.
- A node enrols under the name only with a token added after the restore, as a first join with a new key.

The wait is no longer skipped for anyone: the earlier "session ended at the restore" code is gone.

### R3. No copy of the root key

The key is read once into memory and cleared at the end. The sealed file is opened from the backup's own bytes. The scratch directory holds the backup's store twice and its token file, never the key. With `--secret-key-to` the key is written once, where the server reads it.

A signal (INT, TERM, HUP) before anything is placed removes the scratch directory and ends the restore; the handler is set before the first file is made. Once placing begins, a signal waits for the end. A scratch directory left by a crash or a power cut is removed by the next restore of that store, under the lock, which says so.

### R4. A removed token ends what was opened with it

A session and every open request are tied to the SHA-256 of the token they were opened with. After each read of a changed token file the server closes every node session, and cancels every open request (a subscription), whose token has no line left. The server also looks at the token file once a second, so this happens within a second with no other request. Nothing more is sent on a closed session, and the agent's next connection is refused at the upgrade. A token removed between the upgrade and the session's opening is caught by one more check as the session opens. The node's record stays until `node remove`.

### R5. Tokens are as of the backup

The closing output has a heading, "TOKENS ARE AS OF THE BACKUP", and lists every line the restored file holds, never merged: kind, name, roles, when added, and the first digits of the token's hash. `token add` now writes the time into the line; older lines say they carry none. When a token file was on the machine, the restore names each token that is in the backup and not in that file ("if one of these was removed on purpose since the backup, it works again") and each that stops working.

### R6. Restore and the server exclude each other

Both take one lock, `DIR.lock` beside the store's directory: the server shared for as long as it runs, the restore exclusively from its first check to its last line. Neither waits. The lock is beside the directory and not in it because the restore renames the directory itself; a lock inside would move with it and leave a gap between the two renames. Before printing RESTORED the restore reads the marker of the store in place and checks that no server holds that store.

### Results

One run of each unless said, on my files as they are in the tree.

- **`scripts/home-restore-drill.sh`, second build machine: PASS.** The backup was made by its unit with a MAC; the restore printed "its MANIFEST verified under the root key". The page served 44 s and the database answered 43 s after the install began. With node-1 given as lost, the restored token file held one line (the owner's), the server's first start ended node-1's record, and the new agent's session opened 1 s after it started, as a first join.
- **`scripts/backup-drill.sh`, same machine: PASS.** It now also changes a MANIFEST by hand and sees "does not verify under the root key", then makes the MAC again with the key to reach the older-sealed-file case.
- **`scripts/stage2.sh`: PASS. `scripts/stage1.sh`: PASS on its second run.** The first run failed at step 13 (a read of a 5,000-tenant store passed its 2 s budget) while three other runs loaded the laptop; alone, it passed, "restarted and serving in 1 s". I did not find a cause in this change and did not rule one out.
- **`verify/attack/level3-restore.sh`, unchanged:** `HELD 4`, `HELD 3 (or not hit)`, then it stops inside case 1. Its backup is made by hand with no MAC, so every restore in it is refused at once: case 3 is not exercised, case 1 is refused as it should be, and the script then cannot restart its server, because its own case 4 put back a token line whose actor the server had retired and it counted on case 1's restore to replace that store. Case 2 needs a restore with `--node-lost`, which only case 1's tampered backup gave it.
- **The same script with three changes, kept outside the tree** (the good backup gets `nextgen backup mac`; case 4 does not put the old line back; case 2 restores the good backup with `--node-lost` and gives the replacement a new token): `HELD 4`, `HELD 3`, `HELD 1`, `HELD 2`. The verifier's script needs those changes to test R2 and R3 again; they are the verifier's to make.
- **A check kept outside the tree,** with a fake node at a tenth of the timings:
  - R1: refused, with nothing placed and no scratch left, for a MANIFEST written again with no MAC, one with the old MAC kept, a wrong key, a stray `state.db` named under a valid MAC, and a file that does not match. `--accept-unauthenticated` restored the no-MAC backup with the warning.
  - R2: the old agent, alive with its old token and key, opened no session and its token got A0100; the record read "removed"; the replacement, with a token added after the restore, had a session at once under a new key; the workload ran on it.
  - R3: TERM and HUP at 20 ms to 400 ms after the start left no scratch directory in ten tries; a planted leftover directory holding a key was removed by the next restore, which said so; the key was nowhere under the store's parent.
  - R4: a person's open subscription ended within a second of `token remove`; a node's session ended at once; a workload applied afterwards was not sent to it.
  - R5: a token added before the backup and removed after it was named under "In the backup and NOT in the token file this restore replaced".
  - R6: a restore beside a running server was refused by the lock; a server started while the lock was held exclusively was refused with "a restore of ... is at work".

Built for darwin, linux/arm64 and linux/amd64. The node protocol is unchanged.

### Not shown, and limits

- **An old genuine backup** verifies. The MAC shows who wrote a backup, not that it is the newest: someone who can write the target can put back an older backup of the owner's own. The token list at the end is what shows it.
- **The backup still holds a node's key** (`agent/key`), now under the MAC but readable by whoever reads the backup.
- **A token file that is removed or unreadable** leaves the tokens in force, sessions included.
- **`--accept-unauthenticated`** is the owner's risk, as the refusal says.
- **A server built before this change** does not take `DIR.lock`. The store's own lock still refuses a restore beside it at the start and at the end.
- **The token watch** costs one `stat` a second.
- **The verifier's script as written** stops inside its case 1 and does not exercise cases 2 and 3: see Results.

### What this means for the ADRs

- A backup is authenticated under a key derived from the secrets root key. The backup target is not trusted for integrity; it is still trusted not to roll back, and it holds a node's key.
- A node given as lost at a restore is removed: token, record and key.
- A token's removal ends every connection opened with it, within a second.
- A restore and a server of one store exclude each other by a lock beside the store's directory.

## Build log: fixes from the re-check at 887c4e1 (DNS records)

The re-check (`reports/level2-verification.md`, "Re-check at 887c4e1") found D1 to D5 fixed, and three new findings in the records half: N3, N4 and N5.

### What changed

- **N3 (a): removing a record that no route wants is never automatic** (`internal/controllers/records.go`, `internal/kinds/seed.go`, `internal/admission/routes.go`).
  - **What it is.** A record whose ownership record vouches for it, at a host that no route or sign-in host in this store wants, is left exactly as it is.
  - **R0411** on the domain lists each one as `HOST TYPE VALUE`. Its message: "written by this cluster, wanted by no route in this store: the store may have been restored from before the route was made, or another control plane restored from the same backup may serve it; they are left exactly as they are". It ends when the list empties. When the list changes it ends, and opens again at the next pass with the new list.
  - **Removing one.** A person names it in the domain's new field `remove_records` (a list of `HOST TYPE VALUE`, as R0411 prints them) and applies. The plan lists each entry: "remove_records: controller:records removes HOST A VALUE and its ownership record from the zone, if this cluster's ownership record vouches for it and no route or sign-in host in this store wants it; otherwise it is left alone".
  - **The removal.** The controller removes that address and its ownership record. A decision on the domain says so, and its row marks the record removed. A value the owner put at the name is never removed.
  - **The plan refuses** an entry that is not a host under the domain, A or AAAA, and an address of that type.
  - **Before (`887c4e1`):** such a record was removed at once. Two control planes from one backup removed each other's records at every pass.
- **N3 (b): a restored control plane holds its outward writes.** Both controllers ask `restore.Held()`, the restore implementer's function, before each domain's work.
  - While held, `controller:records` writes and removes no DNS record and lists nothing. `controller:certificates` runs no self-check, no order and no challenge.
  - Neither changes anything in the store about it: no failure is counted and no backoff grows. Each logs the hold's sentence once, ending with `nextgen restore live`. Both loops poll every 2 s, so a lift takes effect within 2 s without `OnLift`.
  - Not shown in a script here: the `restore live` command is not yet in the shared tree's `cmd/nextgen`. The call sites were built and vetted only.
- **N5: the ownership token is keyed.** The token is now 16 hex digits of HMAC-SHA-256 over the cluster identifier, the host and the address.
  - **The key** is derived from the secrets root key by HKDF-SHA-256 with its own label, "nextgen dns ownership v1". `internal/secrets/file.go` derives it when the provider opens and keeps only the derived key, never the root key. The provider and the service offer `OwnershipMAC(msg)`; the controller asks the service for a MAC and holds neither key.
  - **Effect.** A party that may write only TXT records in the zone can no longer make an ownership record the cluster accepts, so it cannot make the cluster take any address for its own. With (a) in place, a forged record could not cause a removal anyway; the key closes the overwrite path too.
  - **A restore keeps the root key,** so ownership survives a restore. Two control planes from one backup share the key, so each takes the other's records for its own. With (a) in place, neither removes them.
- **N4: an ownership-looking TXT at `_nextgen.*.<domain>` no longer stalls the domain.** Only names exactly as the zone lists them count, and only plain hosts (letters, digits and hyphens, no `*`, no `_` label) are a host's companion. The wildcard companion is passed over. Before, every pass failed with "not a plain host name".
- **The verifier's script** `verify/attack/level3-dns-orphans.sh` changed in three places, each marked "builder":
  - 1a now expects the orphan left alone and listed in R0411, the decision on N3.
  - tb's ownership record in the D4 bed can no longer be forged, as the token is keyed. Instead the owner deletes the hand-made record before the restart and the cluster writes its own.
  - 1a reads diagnoses with `nextgen decisions --kind diagnosis`. The script's `nextgen diagnoses` does not exist, so its "R0213 open: N" counts always read 0.

### Results

- **`verify/attack/level3-dns-orphans.sh bin/nextgen`, on the laptop: HELD, every case.**
  - D5, 1b, 1e, 1d (refused and cut short), 1a (left alone and listed; nothing else changed) and D4 all held.
  - 1c: in 20 s, neither clone removed the other's record. The script's own formula no longer computes the token ("NO (my formula is wrong)"), as intended.
- **`scripts/cp-shown.sh 7 8`, in the container with BIND: PASS.**
  - Step 7: `gone` is now left exactly as it is with R0411. Named in `remove_records`, which the plan lists, it goes with its ownership record. The owner's value there stays and R0411 ends.
  - New step 8: two control planes from one backup (store and root key copied), both serving, a route each.
    - Each lists the other's records in R0411, and neither removes one.
    - With a TXT naming this cluster at `_nextgen.*.ZONE`, the clone still writes a new route's record (N4).
    - With the clone stopped, the owner names its records in `remove_records`: they go, and the live cluster's stay.
- The full `scripts/cp-shown.sh` (steps 1 to 8) and `scripts/certs-testbed.sh`, in the container: PASS. Stages 1 and 2 on the laptop: PASS.

### For the owner

- **A store whose root key is lost loses ownership of its records.** Its tokens no longer match, so its own records read as foreign (R0213) and are left alone. To take them back, delete them at the DNS host and the cluster writes them again.
- **Records no route wants stay in the zone until a person names them** in `remove_records`. A restore from an old backup can leave several, each listed in R0411.
- **The three costs from the third check stand:**
  - one zone transfer per pass, which grows with the zone;
  - a DNS host that grants updates but not transfers cannot be used;
  - the cluster identifier is public.
- **Not run:** Cloudflare; the hold end to end (waiting on `nextgen restore live`); `home3.sh` with these changes. The node implementer runs `home3.sh` from `887c4e1`, which has the public token and automatic orphan removal.

## Build log: fixes from the re-check at 887c4e1 (restore)

The re-check (`reports/level2-verification.md`, "Re-check at 887c4e1") left three things open for restore and one stated limit that was silent. Each is below, then what was run and what was not.

### N1. The MAC covers what was read from the source

`backup.sh` built the backup in `TARGET/.partial-<time>`, hashed it there and sealed it there. A line added to the copied token file before the hashing got a genuine MAC.

It now builds, checks, hashes and seals the backup in a staging directory: a new directory from `mktemp -d`, mode 0700, beside the store's directory on the control plane's own disk (`--staging DIR` names another parent). It refuses a staging path that another user could write or replace: every directory from the staging parent up to `/` must belong to this user or to root, and be closed to group and others or carry the sticky bit. It refuses a staging directory inside the target.

Only the sealed backup goes to the target. It is copied to `TARGET/.partial-<time>`; the copy's MANIFEST must be byte for byte the sealed one, every file must match it, and no other file may be there; then the copy is renamed to `TARGET/nextgen-<time>`. The sealed backup stays in staging until the copy checks out. A copy that something else changed while it was written is removed and made again, 3 times at most; after that the run fails and no backup is made.

Which of the two options: the private directory, not "hash each file from one read". One place to reason about, and the checks the script already runs on the copy (the snapshot's own hash, `log verify`, "no file equals the root key") now also run where nobody else can write.

The cost is the same whether the target is on the control plane's filesystem or another. The backup's bytes are written twice and read once more for the check, and the control plane's disk needs room for one whole backup while a run lasts. It is always a copy, never a rename: a rename would hand the target the only sealed copy before it was checked.

What a writer of the target can still do: remove a backup, or spoil one after it has its name, which restore refuses under the key. They can make a run fail by spoiling the copy 3 times. They cannot get a line of theirs sealed. The verifier's condition "the backup target is writable only by the control plane's own user" is no longer a condition for the MAC.

### N2. `--node-lost` is true whatever token file the server reads

Two changes, and the second is the one the claim rests on.

**Restore finds the server's token file.** In order: `--tokens`; else the file the server that last ran on the directory read; else the file the installed unit starts the server with; else the server's own default, `DIR/tokens`. When the second and third disagree, `--tokens` is required. The second comes from a new one-line file, `DIR/token-file`, which the server writes at each start with the path of the token file it reads; restore reads it from the directory it is about to replace. The third is the `--tokens` of the `ExecStart` line of `/etc/systemd/system/nextgen-server.service`, when that line's `--dir` is this directory. Restore prints which it took and why.

It does not require `--tokens` on a new directory with no unit, where the coordinator's text would. The server's default there is `DIR/tokens`, the same file, and the claim below does not depend on the guess. Requiring it would also have emptied the verifier's case 3, which restores into a new directory with no `--tokens`.

**The store itself keeps the lost node out.** The marker already names the nodes given as lost and the restore's time. At its start the server refuses every token line of such a node that was added before the restore, in whatever token file it reads, at start and after every reload. A line with no `added` time is from before that field and is refused. Enrolment does not see a refused line, so the node is a node with no token. A token added after the restore enrols the name as a new node, as before. The server prints each refused line with the `token remove` command, and prints when the token file it reads is not the one the restore wrote: "the tokens in force are this file's, not the backup's".

So the sentence restore prints is now this one: "the server refuses every token of that node added before this restore, whatever token file it reads". The time is compared to the second, the precision a line carries: a line added in the restore's own second stands.

### N3. A restored control plane is held until a person says it is the live one

A copy of a control plane has the cluster's identifier and the root key. Nothing in a zone can tell it from the original; only the person restoring knows.

- **The marker says `held: true`.** Restore writes it. Restore's last lines say what is held, why, and the one command that lifts it.
- **One function for the controllers:** `restore.Held() (held bool, why string)` in `internal/restore`. One atomic load. `why` is a sentence that ends with the command. The server sets it from the marker before any controller starts (`restore.SetHold`). `restore.OnLift(func())` lets a controller run its pass at the lift. The two call sites in `records.go` and `certificates.go` are the control-plane implementer's.
- **The lift is `nextgen restore live`**, a request to the running server (`POST /v1/restore/live`). It needs the admin role and a person's own token: an agent's token is refused even with the role, a node's has no such role. The server rewrites the marker (`held: false`, `lifted_by`, `lifted_at`) through a file beside it and a rename, then stops holding, with no restart, and logs who and when. A second lift is refused and says who lifted it. After a restart the server prints who said it and when.
- **Where it shows.** `nextgen status` has a figure `held` with the sentence, and after the lift `live_said_by` and `live_said_at`. `nextgen get` of a domain, a certificate, a route or a DNS record prints a `held` line with the sentence. The line is made when the object is read, so it is not stored and goes with the lift. The server's log has a `HELD:` line at each start while held.
- **A drill never lifts it.** `restore-drill.sh` and `backup-drill.sh` do not call the command. `home-restore-drill.sh` does, as its step 7, because there the first life's machine is gone and the restored control plane is the live one.

**What else writes outside the machine.** DNS record writes and removals, certificate orders and their DNS challenges are the controllers' (the control-plane implementer's call sites). One more was found: `backup.sh`. A held copy on a machine with the backup timer and the same target would put its backups beside the live one's, and the newest would be the copy's. `backup.sh` now reads the marker and makes no backup while it says held. The sign-in controller's fetches are reads and run. Nothing else in the server dials out: the nodes dial in, and a copy at another address has no nodes.

### The token file that does not read

Decision: the coordinator's. A token file that is gone, closed to the server's user, or does not parse leaves the tokens last read in force for what is open, a node's session or a subscription, and every new request is refused until the file reads again.

- The refusal is `error[A0103]`, status 503, and names the file and the reason. 503, not 401, so an agent takes it as a control plane that is not ready and tries again, and no caller is told its token is wrong.
- The server looks once a second (a stat and an open). It logs the first failure, with the reason and when the tokens in force were read, and every recovery. The failure line says that removing the file shuts nobody out, and what does: `token remove`, or an empty file.
- Why not as it was, open and logged: an owner who removes the file to shut everyone out now does shut out every new request, and is told so by the first command they run. Why not wholly closed: ending the nodes' sessions on a slip with one file would stop the control plane's view of every workload.
- The cost: a node whose session drops while the file does not read cannot open another until it does, and is treated as any node not heard from. And the refusal goes to any caller, before its token is looked at, so the token file's path is shown to anyone who can reach the API's port.

### What was run

- **`verify/attack/level3-restore.sh`, on the laptop: HELD 1, 2, 3, 4 and 5.** Case 5: restore with `--tokens` left out took the token file the last server had recorded, and the node given as lost was not welcomed back.
- **`verify/attack/level3-backup-race.sh`, on the build machine, three times: HELD each time.** Each time the racer did append its line to the copy on the target; `backup.sh` said the copy did not match the sealed backup, made it again, and the backup that restored did not hold the line.
- **`scripts/backup-drill.sh`, on the build machine: PASS.**
- **`scripts/home-restore-drill.sh`, on the build machine: PASS**, the page at 46 s. Step 7 shows `status --field held`, the route's `held` line, `backup.sh` refusing while held, `nextgen restore live` by the owner, and the server's two log lines.
- **A check on loopback** (not in the tree): a never-restored server refuses the lift; a node's and an agent's token are refused; the owner's lifts it, the marker records it, a second lift is refused, a restart stays lifted. The token file at mode 000 and then removed: the request is refused with A0103 each time, and the log holds two failures and two recoveries.
- **A second check on loopback** (not in the tree), the marker alone: a server whose marker gives `n1` as lost, reading a token file that still holds `n1`'s line and is not the file the restore wrote. The old token is refused (A0100), another node's token is not, and a token added for `n1` afterwards stands; the server printed the refused line and that it reads another file. Shown by the token's standing, not by a node's session.
- **Stages 1 and 2: PASS**, each run alone on the laptop.
- Built for darwin, linux/arm64 and linux/amd64; `nextgen debug protocol --check` unchanged.

### What was not shown

- The hold stopping a real DNS write or certificate order: the call sites are the control-plane implementer's, and in the drill the first life's certificate came back with the store, so nothing was ordered.
- The staging path's refusals (another user's directory, a writable parent): read, not run. A different local user racing the target: not run.
- The lost node kept out by the marker alone was shown by its token's standing on loopback, not with an agent: the verifier's case 5 passed through the first change (the recorded token file).
- The unit's `ExecStart` as the source of the token file: the drill gives `--tokens`.
- `list` and `explain` do not carry the `held` line; `get` and `status` do.
- A node's reconnect while the token file does not read. A person's long-lived stream.
- **A copy made any way other than `nextgen restore` is not held.** A cloned disk or a copied store directory carries no marker, or the original's, so its server writes outward at once. The hold covers the copies restore makes.

### After the last pass at cae9dec: a lost node enrolled again beside its old line

The last pass found that `token add --node N` succeeds while N's refused old line is still in the token file, and the new agent then gets no session and nothing is logged.

**The cause, read and then shown.** `token add` gives a new line the actor of a line already in the file for the same node. The old line's actor ended at the restore. Enrolment refused the whole reload with "names actor ..., which is retired", and that error went to no log: the reload ran on a request, and nothing printed it. The new token was in the file, so the agent's connection passed the token check and failed at the actor.

**What changed.**

- The server refuses such a line by rule, with its own reason: added beside the node's line from before the restore, so it carries that line's actor. Enrolment no longer sees it, so it cannot stop the other lines from enrolling.
- Every refused line of a lost node is logged once per line, at the start or at the reload that brings it, with the reason and the commands. The agent's refusal (A0100) carries the same reason.
- An enrolment that fails after a reload is now printed. It was silent for any cause, not only this one.
- `token add --node N` removes N's refused lines first when it can tell N was given as lost, prints that it did, and the new line is then a new node's and the only one. It can tell when the store is named with the new `--dir`, when the token file is the store's `DIR/tokens`, or when the server of a store beside the file or at install.sh's place recorded that it reads this file. When it cannot tell, the add goes on as before, and the server's log line says what to run.

**Run:** `scripts/backup-drill.sh` on the build machine, with the case added at its end: PASS. The old agent: no session, one log line. A line added beside the old one: no session, the reason logged once. `token add --dir`: "removed 2 line(s) of node n1 first", and the new node's session opened. Stage 2 on the laptop: PASS. Built for darwin, linux/arm64 and linux/amd64; the protocol pin is unchanged.

**Not run:** `token add` finding the store with no `--dir` (install.sh's layout); a real agent.

### Stage 4 at 6abf39c: every read of the store stopped for a minute, and the removal step hung

Stage 4 failed at step 3 from `6abf39c`: for about 58 s at a time, twice in a row, no read of the store returned. A person's 2 s reads failed and the server's own 60 s reads just made it.

**The cause, from a goroutine dump taken during the stall.** Every reader waited for a connection. Nobody held a view while blocked elsewhere, except four `controller:outcomes` workers: each was in `reconcileOutcome`, which holds a view, and inside it in `convergeDelete`, which asked the store for the workload's history, a second read. The store has four reader connections and the controller has four workers. Four views held and four more wanted is every connection: nothing moved until the views' 60 s budget ended, and then the next four retired workloads did it again.

- The code is from stage 2. It needs four retired workloads reconciled in the same instant, which step 2 of stage 4 sets up by retiring eight.
- It failed every time on the laptop's test machine (7 processors) and passed steps 0 to 3 on the build machine (4 processors) from the same tree. The coordinator's bisect put the first failing commit at `887c4e1`, the records pass that reads the store more. Why that pass made it certain was not worked out.
- It was not the token file's check, the sessions tied to a token, the re-enrolment fix or the agent.

**The fix.** `reconcileOutcome` closes its view before `convergeDelete`, which reads the history first and only then takes a view. One read at a time for each worker.

**The same shape elsewhere.** A scan of the controllers, the session registry, the API and evidence for a call that takes a reader while a view is held found two more, both fixed:

- `nextgen explain` read each object's history with a second read under the request's view. Four such requests at once would have stopped reads for their 2 s budget. A view now serves an object's history itself (`View.History`), and `explain` uses it.
- The session registry's start read the store's status under its view. One goroutine, once, so it could not stall by itself; the status is now read first.

Everything else the scan listed closes its view before it decides (`decide` does this) or calls only evidence, which reads no store. The scan was a pattern match over those packages, not a proof: admission, the secrets service and the views' own helpers were not scanned.

**Made loud.** With `NEXTGEN_TEST_HOOKS=1` the store notes each read's goroutine and the place that opened it. A read begun by a goroutine that still holds a view is reported once for each pair of places, on standard error and in the file `NEXTGEN_READ_CHECK` names. Stages 1, 2 and 4 run with the hooks, so they report the shape without having to hit the stall. Without the hooks nothing is noted. A view never closed is reported the same way at its goroutine's next read. The scripts do not yet fail on a report.

**The removal step hung, a second fault, from R4.** With the stall gone, stage 4 hung at its last step. Since "removing a node's token ends its session at once", `node remove`, which needs the token gone first, found no session to send S0110 on. The agent kept its instances and dialled for ever, and the script waited for it to exit. This has been so since `be1f823`; stage 4 was not run then.

The fix keeps R4's rule and adds one stated exception. The token file's reader remembers, in memory, which node each removed node token named. When an agent dials with such a token and that node's record is removed, the server accepts the connection, checks that the Hello proves the key and incarnation the record ended with, sends S0110 (stop everything, delete the key, exit) and closes. No session opens and no assignment or secret is sent. If the record is not removed, or the proof fails, the answer is the refusal any unknown token gets. After a server restart the removed tokens are not known, and such an agent gets only that refusal.

**Run.** All from the working tree with these fixes and the control-plane implementer's scale fixes, unless said.

- **`scripts/stage4.sh` in full: PASS on the laptop's test machine** (arm64, 7 processors), where steps 0 to 3 had failed every time, and **PASS on the build machine** (amd64, 4 processors). No nested read was reported in the test machine's run.
- **Stage 2 on the laptop: PASS**, no nested read reported.
- **The check fires on the old code:** the outcome controller as committed, run under the check in the test machine (steps 0 to 2), reported "a goroutine that holds a view opened at controllers/controllers.go:242 opens another read at controllers/outcomes.go:140".
- **`scripts/backup-drill.sh` on the build machine: PASS.** It was built a few minutes earlier, before the removed-node answer landed.
- **`scripts/home-restore-drill.sh` on the build machine: FAIL, twice, in the first life, before any restore.** Once "pg not ready in 300 s" (R0105: port 5432 does not accept connections, though the instance listens on it), once "the page does not answer 200 in 120 s". Not explained. It passed at 08:44 UTC on the tree before `6abf39c`. Four servers and agents of another check (`/var/tmp/userck.*`, started 07:21 to 07:31 UTC) are still running on that machine; they were there when it passed, too.
- Built for darwin, linux/arm64 and linux/amd64; the protocol pin is unchanged.

**Not shown.** Why the stall did not show before `887c4e1`. The restore drill's first life fails on the build machine in three different ways across three runs (the coordinator's "no dump in 180 s" at `6abf39c`, and the two above): none is explained, and none was traced to the control plane. The removed-node answer has no check of its own beyond stage 4's last step: a wrong key or another incarnation was not tried. Stage 1's one failure at step 13 earlier tonight is not explained by this: that step retires no workload and runs no `explain`.


### A nested read fails stages 1, 2 and 4; the hold shown after a real restore with a zone

**The gate.** `scripts/stage1.sh`, `stage2.sh` and `stage4.sh` set `NEXTGEN_READ_CHECK` to `nested-reads` in their work directory, and every server they start inherits it. At the end each script fails if the file is not empty, prints the two call sites of each pair (the view held, then the read begun) and keeps the work directory. A step that fails earlier says so too if the file has a line. The gate's own function was run on a line in the check's format and on no file; it was not run against a server with a nested read put back.

**The rest of the scan.** Read by hand for a read begun while a view is held:

- **Admission:** seven places open a view. Each closes its view before the next read; `run` closes the turn's view before the commit; the functions given a view get only the view, and the store is named nowhere inside them. Nothing found.
- **The secrets service:** three places open a read (`current`, `infos`, `each`). Under them only the view and the sealed file are used, and every call into admission comes after `current` has returned. Nothing found.
- **The view helpers:** they take a view and hold no store and no context, so they cannot open a read. Nothing found.
- **Their callers** that hold a view in other packages (the volume replace request, the session's secret reads, the sign-in controller's key write, the overload reply): each closes its view first.

Nothing was changed in the code. This is a reading, not a proof; the gate is what catches the next one.

**Runs with the gate on, from the working tree:** stage 4 in full on the build machine PASS; stage 1 PASS and stage 2 PASS on the laptop. No nested read was reported in any of them.

**The hold after a real restore, with a zone attached, on a node.** `scripts/home-restore-drill.sh` now lists the test bed's zone by a signed zone transfer and counts the test authority's order lines in its log.

- **First life:** the domain has `records: dns`, so route `page` has its record and its ownership record in the zone. After the backup a second route, `late`, is applied: its record and ownership record were in the zone 1 s later.
- **The loss:** the zone the machine leaves has 8 records (the SOA not counted), and the authority's log 1 order line. Both are kept for comparison.
- **Held:** the restored store has route `page` and no route `late`. The owner then declares route `new` and domain `sub`, which wants a certificate. 46 s after the restored server started, the last 10 s with those two declared, the zone was record for record as the lost machine left it, and the log still had 1 order line. `late`'s record and ownership record were there, untouched. R0411 was not open: the records controller reports nothing while held.
- **Lifted, with no restart:** `new`'s record and ownership record were in the zone 2 s after the lift; `sub`'s certificate was ordered and issued within 8 s (2 order lines); R0411 opened on the domain naming `late`'s record. Every record the lost machine left was still in the zone, `late`'s with them, and the only additions were `new`'s two.

One run on the build machine, PASS: the page served at 57 s and the database answered at 39 s after the install began.

**Not shown.**

- A route deleted while held, whose record should go only after the lift: the drill adds, it does not delete. The container test bed's step 9 covers it with a fake node.
- A write wanted for a record that already exists: `page`'s record is the same before and after, since the machine keeps its address, so the hold is seen through `new` and `sub` only.
- R0411 is reported after the lift, not before it. While held the owner sees the hold in `status` and `get`, and no list of what the zone holds beyond the store.
- The order count is a count of lines in the test authority's log that match three patterns, the same ones the control-plane script uses.
- The drill's clean phase left the boot probe unit of `home2-node.sh setup` on the machine. It now removes it; that change was run by hand on the machine, not by a second run of the drill.


### Two low findings from the check of the late changes

**`token add --node N` with no store to ask (L2).** The command looks for a restored store beside the token file, in `server` beside it, and at the install path. When it finds none whose server reads the file, and the file already holds a line for the node, it now prints a note above the token: it could not tell whether the node was given as lost at a restore; if it was, the server refuses the token; run again with `--dir D`, or remove the old line first with `nextgen token remove`. A first token for a node prints no note, since there is no old line to stand beside. The token is still alone on the last line. The server's log line for a refused line now ends with the one-step command, `nextgen token add --file F --node N --dir D`, with its own file and directory filled in, after the `token remove` it already named. The store's directory is in the server's log only, not in the 401 the agent gets.

**A removed token with no key (L3).** At most four removed-node proofs are in hand at once (`maxRemovedProofs`); the count covers the read of the store and the wait for the Hello. Past four the caller gets the plain 401. Shown with a fake node on the laptop: ten callers with the removed token and no key got four 101s, each held 5 s, and six 401s at once; the owner's `status` took 0.04 s meanwhile; the node's own agent, let go afterwards, was told S0110 once and exited.

What stays, and why it is accepted:

- The answers still differ: a holder of a removed token learns whether that node's record was removed (a 101 held up to 5 s, against a 401). They already held the node's token, which named the node and once gave everything the node had; the fact that it was removed is not worth hiding from them.
- The same holder can keep all four places taken, 5 s at a time. The removed node's own agent then gets the plain refusal and dials again, so its stop is delayed for as long as they keep at it. Nothing else waits on those places.

**Run.** `scripts/backup-drill.sh` on the build machine, PASS, with both checks added: the note from `token add`, and the server's line naming both commands. Built for darwin, linux/arm64 and linux/amd64; the protocol pin is unchanged. See the runs below for what was run after the change that followed.

**Found on the way: the lock-out failed open within the restore's second. Fixed, failing closed.** The backup drill's first run failed: the lost node's old agent opened a session. The old line was added in the same second as the restore (10:32:37Z against 10:32:37.911Z), and `RefuseNodes` let a line from the restore's own second stand, because a line carried its time only to the second. The coordinator's decision, for the owner to overturn: a node named lost is locked out, so a line that cannot be told from one older than the restore is refused.

- `token add` now writes a line's time with nine digits of a second, and `nextgen restore` keeps the marker's time as fine as the clock gives it (it was cut to the millisecond). Such a line is compared with the restore exactly; a time equal to the restore's is refused.
- A line from an older build carries a whole second. It is refused when its second is the restore's second or an earlier one. A line with no time, or one that does not parse, is refused as before.
- The file's format did not change: the field is the same RFC 3339 string, an older build reads the finer time, and this build reads older files.
- A refused line is logged once with its reason and the two commands, as any refused line is. `token add --node N --dir D` counts it among the lost node's lines, removes them and adds a new one.
- A token added by this build after the restore, even within the same second, is later than the restore to the nanosecond and stands. Only a whole-second line from an older build, added after the restore inside its second, is refused though it was in fact newer; the person sees the reason in the log and adds it again.

The backup drill no longer waits. It hits the edge on purpose: one old line is stamped, to the second, with the restore's own second, and a second old line is left as written. Both are refused, each with its own reason, and `token add --dir` removes all three of the node's lines.

**Runs after this change, from the working tree:** `scripts/backup-drill.sh` on the build machine PASS; `verify/attack/level3-restore.sh`, unchanged, on the laptop, five of five HELD; `scripts/home-restore-drill.sh` on the build machine PASS (page at 57 s, database at 41 s, the hold and the zone as before, and its clean phase now leaves no unit); stage 2 with the gate on the laptop PASS, no nested read. Stages 1 and 4 were not run again.

**Not shown.** Two clocks: a token file written on another machine with a clock behind the restoring machine's would have newer lines refused, and one ahead would let an older line stand. The token file and the restore are on one machine in the home trial.

**Limits, older than this change.** The agent's link to the server is plain HTTP. Whoever can answer for the server can tell a live agent S0110, and it stops everything and deletes its key. On the home trial the agent and the server are on one machine.


### Two "not shown" lines closed: the gate against the real defect, and a delete and a change while held

**The gate against the real defect.** In a private copy of the tree, `outcomes.go` was put back as committed at `6abf39c`, with the nested read. `STEPS="0 1 2 3" scripts/stage4.sh` from that copy, in the laptop's test machine, one run: steps 0 to 3 printed their results, then the script failed at its end, exit 1:

```text
FAIL: a nested read of the store, by call site (the view held, then the read begun):
    controllers/controllers.go:247  then  controllers/outcomes.go:140
work directory kept: ...
```

This run did not stall at step 3; the gate caught the shape without the stall. The copy is deleted, the kept work directory is removed, and the shared tree was not touched.

**A delete and a change while held, in the restore drill.** A script-only change to `scripts/home-restore-drill.sh`.

- **First life, before the backup:** route `old`, and route `moved`, which names a second gateway, `side`, at the documentation address 192.0.2.10. The node does not hold that address, so it refuses to serve that gateway and what it serves is untouched; the records controller writes the record all the same. The zone the lost machine leaves has 12 records.
- **Held:** besides route `new` and domain `sub`, the owner deletes route `old` and moves gateway `side` to 192.0.2.20. 51 s after the restored server started, the last 10 s with all four declared, the zone was record for record as left: `old`'s record still there, `moved` still at 192.0.2.10, 1 order line.
- **Lifted:** `old`'s record and ownership record were gone 6 s after the lift. `moved` pointed at 192.0.2.20 and no longer at 192.0.2.10, with the controller's decision "now points at 192.0.2.20, not 192.0.2.10 (its gateway's address changed; the new value was written before the old was removed)". Against the zone as left, the only records gone were `old`'s two and `moved`'s two at the old address; the only ones written were `moved`'s two at the new address and `new`'s two. `late`'s stayed, under R0411.

One run on the build machine, PASS: the page at 62 s and the database at 45 s after the install began.

**Still not shown.** "New before old" is the controller's own decision line and the zone's state after; the drill does not catch the zone between the two writes. The changed record belongs to a gateway the node does not serve: a change of the address the node does serve was not made, since it would move what the machine listens on.


### A read of the whole uncommitted change, and five small fixes from it

A fresh reviewer read every Go hunk of the uncommitted change with its callers, and ran nothing. It found no data race, no leak, no lock-order fault, and nothing in the token or lost-node code that lets a removed or lost node in. With test hooks off, the read check changes no behaviour and costs nothing.

- **One fault in older code: a removed token's session could stay open.** The server reads the token file again and then runs enrolment. When enrolment failed after the file was read, the sessions of a removed token were not ended, and the file was not read again until it next changed. A client that hung up at that moment was enough to fail enrolment. Now the sessions and open requests of a token no longer in force end whatever enrolment returned, in both places that read the file (`tokensNow` and `enrolUnknown`, `internal/api/nodes.go`). This goes by the tokens in force, so a file that did not read ends nothing. Fixed from reading; no fault test makes enrolment fail at that moment.
- **A time written with a comma.** The parser takes a fraction after a comma as well as after a point, and such a line took the whole-second rule with its fraction still on. The whole-second rule now cuts the time to its second first (`notAfter`, `internal/authz/authz.go`). Only a hand-written line can carry a comma.
- **Two comments** said the old rule and now say the code's (`Tokens.lost`, `View.ByIndex`).
- **Checked after these fixes:** the reviewer read them again and found them right, with no lock cycle. Stages 1, 2 and 4 pass, with level 1, the secrets script, sign-in in node mode, the backup drill, the verifier's restore attack script (5 of 5 held), `cp-shown.sh` 1 to 9 and `sign-in-cp.sh`.
- **Found and left:**
  - A failed enrolment is not tried again until the token file changes. A token added since may not work, and a removed token's actor and grant stay in the store until then. The server's log says the first half.
  - The records pass reads the store only when the watch counts a change. If the watch stalled, the pass would act on an old reading with no bound; no path that stalls it for good was found. A bound would be to read again when the reading is older than the two-minute check.
  - `token add --dir D` with a directory that holds no store removes nothing and prints no note. The server still refuses the line and logs why.
  - The read check drops the error when it cannot write its report file, so a stage's gate would pass. The line still goes to the server's standard error.
  - The host check may count a live route under a tenant that is not live (not confirmed).
  - A lost node's old agent that dials again can be told the node was removed, and it then deletes its key. That is the removed-node answer working as written; it is a behaviour to know.

### What this means for the ADRs

- A backup is sealed where only the control plane's user can write, and only then leaves the machine. The backup target is not trusted for the contents, only for keeping them.
- A restored control plane is held: it writes nothing outside its machine until a person says it is the live one. The lift is a recorded act (who, when) through the server. This is the answer to two control planes from one backup, alongside the keyed ownership token.
- Giving a node as lost is recorded in the restored store, not only in a token file: the store refuses that node's older tokens whatever file the server reads.
- The server records which token file it reads, in its store's directory.
- A token file that does not read: what is open stays, new requests are refused with a message that names the file, and the server says so at once and at every recovery.

### The hold shown (N3 (b)), `scripts/cp-shown.sh 9`

Step 9, in the container test bed, PASS:

1. **Set-up.** A control plane with domain tb (records and its certificate issued) and routes a and b, backed up by `backup.sh`. The live one then writes `late9`, which the backup does not have, and stops. `nextgen restore` puts the backup into a second directory with its own token file and key path, as the drill does, and a server starts on it.
2. **While held:** route `nine` applied, route `b` deleted, and a new domain `sub.ZONE` declared, which needs a certificate. After 7 s (three passes of each controller):
   - the zone, listed by a signed transfer, was the same record for record;
   - the test authority's log showed no new order;
   - no diagnosis was opened or ended, and no backoff line was logged, so no failure was counted;
   - each controller logged the hold's sentence exactly once;
   - `status` and `get` of the domain, a route and the certificate said `held`.
3. **A node's token is refused** for `nextgen restore live`: "error[A0101] node:fake-t may not admin". The hold stayed.
4. **The owner's `nextgen restore live` lifted it, with no restart.** Within 6 s:
   - `nine` was written;
   - `b`'s record was removed (its route was deleted in this store by a planned delete, so its row is this store's to remove);
   - `sub`'s certificate was ordered at the test authority and issued;
   - `late9`, written after the backup, was left alone and listed in R0411, as N3 (a) says.

**Each outward write and whether it is held:**
- Route records and the sign-in host's record: held. They are the same records pass.
- The records self-check (R0410), which writes a pair at a random name: held. It runs inside the domain's work, after the hold check.
- The certificates self-check (R0401) and every order and challenge: held. The hold check comes before both `recheck` and `certAttempt`.
- `nextgen debug dnstxt`: not held. A person runs it by hand, outside the controllers.
- No other code writes to a zone or an authority.
- No call site was missing.

Stage 2 on the laptop, after this change: PASS. `scripts/certs-testbed.sh` in the container passed through step 4d. During step 4e (renewal with 150 s certificates) the laptop's Docker daemon went away, and the run ended there unfinished, not failed. It was not run again.

## Build log: where the memory goes (node)

`scripts/home-shown.sh memory 1000`, built from e402917 and again with the fix: 1,000 applies of a changed workload, one every 2.2 s, on the trial machine. Resident memory every 100 applies. Heap profiles at 0, 500 and 1,000 applies, from a test hook: with `NEXTGEN_TEST_HOOKS=1`, SIGUSR2 makes the process write a heap profile to `/var/tmp/nextgen-heap` (`cmd/nextgen/heaphook.go`). No port is opened.

| After applies | 0 | 500 | 1,000 |
|---|---|---|---|
| Agent RSS, before the fix (e402917) | 22.0 MiB | 45.2 MiB | 67.9 MiB |
| Agent live heap, before the fix | 2.6 MiB | 14.7 MiB | 26.2 MiB |
| Agent RSS, with the fix | 21.8 MiB | 24.0 MiB | 24.5 MiB |
| Agent live heap, with the fix | 2.5 MiB | 3.1 MiB | 3.3 MiB |
| Server RSS (both runs) | 35.2 MiB | 49.8 MiB | 60.6 MiB |
| Server live heap | 3.9 MiB | 8.4 MiB | 11.3 MiB |
| Server anonymous memory | 15.2 MiB | 29.6 MiB | 40.6 MiB |
| Store files (`.seg` plus `state.db`) | 1.0 MiB | 4.2 MiB | 9.1 MiB |

**The agent leaked, about 43 KiB a change. Fixed.**
- Each execution kept a pointer to the previous generation's, to wait for it to be gone. That chain held every generation ever run on the node, with its last lines and its assignment.
- The profile named `agent.lastLines` (16 KiB read buffers held by the lines that point into them), `strings.genSplit` and `agent.(*Agent).newExe`.
- Now an execution keeps only the previous one's `done` channel (`internal/agent/agent/exe.go`). The agent is flat from 100 to 1,000 applies.

**The server grows about 2.6 MiB per 100 changes. This is the store, and it is bounded.**
- 6.7 MiB of the 7.4 MiB live heap added by 1,000 applies is raft entries held in memory: `go.etcd.io/raft/v3.(*raft).appendEntry` and `protobuf/internal/impl.mergeBytes`, under the store's `raft.MemoryStorage`.
- `internal/store/raftlog` drops them at each snapshot, every 10,000 entries (`member.SnapshotEvery`). No snapshot fell within these 1,000 applies, so the drop was not seen. That the curve is a sawtooth with a top is read from the code, not measured.
- About 10 MiB of the server's anonymous memory is outside the Go heap: Go's own total (`Sys`) was 32 MiB, and the anonymous memory 41 MiB. This is inferred to be SQLite's page cache (modernc), which allocates outside the Go heap. Its cap is `cache_size` -65536, that is 64 MiB, and it is filled only as far as the database (4.8 MiB) lets it. Not measured separately.
- The file-backed memory, the binary, stayed at 20.7 MiB. The store is not mapped.
- Nothing grows that belongs to the control plane's own code.

**Not shown.** A run long enough to cross a snapshot (10,000 entries) and see the server's memory fall. At this rate that is several thousand applies, about three hours.

`scripts/home3.sh` from a fresh install, built from a clean export of cae9dec (which has the fix): PASS, 2 runs, 70 of 70 checks (25 and 10 per run, twice). The page was back 79 s and 75 s after the power-off. The ownership record `_nextgen.app.ZONE` was written beside the address record, survived the power-off, and went with the route, while the sign-in host's stayed. The run did not meet the restore hold.

## Build log: the two scale findings (route hosts, the records controller)

**A route apply no longer walks every tenant. Fixed.**
- The route kind's `host` is now an indexed field (`internal/kinds/seed.go`). A declared kind may now carry one indexed field, as a decision kind could (`internal/kinds/kindkind.go`).
- The store gives it a partial index over live rows, `WHERE state = 0`, the way the name index was done (`internal/store/schema.go`). `ByIndex` reads it for declared kinds (`internal/store/view.go`).
- `routedBy` asks the index for the host and checks only the rows it returns (`internal/admission/routes.go`).
- Cost: one index entry for each live route, written with the route. Nothing at start-up: the restart took 825 ms before and 826 ms after, at 5,000 tenants.
- Limit: `ByIndex` reads the current route kind revision's table only. A route still on an older revision of the kind is not seen by the check.
- The seed changed, so this needs a fresh store.

**An idle records pass no longer reads every tenant. Fixed.**
- The watermark is a change counter, not the store's revision. The controllers' watch (`Store.Subscribe`) adds one for each change to a route, gateway, domain, DNS record, diagnosis or tenant, and once on each subscribe (`internal/controllers/controllers.go`). The store has no rows-changed-since read to use instead.
- A pass rereads the store only when the counter moved, or when the controller made a decision on the pass before. Otherwise it reuses the work it read last (`internal/controllers/records.go`).
- The zone's name servers are looked up once for each domain's pass, not on every query (`internal/dnswrite/dnswrite.go`).

**Measured with `scripts/cp-scale.sh` in the container, 5,000 tenants, 200 routes, before (6abf39c) and after.**

| | Before | After |
|---|---|---|
| Route apply, each | 1,189 ms | 17 ms |
| 200 applies, total | 238 s | 3.4 s |
| Records passes while routes were applied | 14, mean 15.4 s, longest 47.4 s | 2, mean 2.7 s, longest 3.6 s |
| Idle records passes | mean 1,081 ms, longest 1,151 ms | mean 336 ms, longest 1,344 ms |
| Last record answered after the last apply | 4.2 s | 4.2 s |
| Store | 13 MB | 12 MB |

- The longest idle pass after the change is one reread after a change. The rest do no store read and send no DNS query.

On the changed build in the container: stages 1 and 2 PASS, `scripts/cp-shown.sh` steps 1 to 9 PASS, `scripts/certs-testbed.sh` PASS. No read went over its budget. Not committed: the change stays in the working tree.

**Fixes from the check of the late changes (L1, L4).**
- **L1. A store made before the host index is refused at start, and by restore.** `sameSeed` (`cmd/nextgen/server.go`) now also checks that each field this release's seed indexes is indexed in the store. Before this, a store from 6abf39c opened with no warning, and then every route put failed with `kind route has no indexed field`.
  - At start, the server refuses in one line: `... it lacks the index on the indexed fields route.host; ...`.
  - Restore runs the same check on its throwaway copy (`cmd/nextgen/restore.go`). It refuses with the same line before anything is replaced: `(nothing was changed)`.
  - Shown with a store made by a 6abf39c server. For restore, the backup was made by `backup.sh` from that server, then restored by the new build.
- **What a migration would take (not written).** The kind revision that declares `host` indexed is a new revision of the route kind, with its own table and index. A migration would:
  - commit that revision through the log, so every member and every replay of a backup agrees;
  - move each live route into it;
  - only then let `routedBy` trust the index.
  Until every route has moved, the check would have to read both tables. The server's start would have to run it before admission opens.
- **L4. A records pass that read nothing stays due.**
  - A failed store read marks the cached reading not valid (`cache.ok = false`), so the next pass reads again even though the dirty flag was cleared (`internal/controllers/records.go`).
  - A change whose kind the watch could not look up is counted as a change (`internal/controllers/controllers.go`), so it is not taken as seen.
  - Not shown by a fault test: both read from the code.
- **Checks on the tree with these fixes.** Stage 1 PASS on the laptop. `cp-shown.sh` steps 1 to 9 PASS in the container, with no budget lines and no nested-read report.
- **Before these fixes**, on the tree with the restore implementer's late changes: `certs-testbed.sh`, `cp-shown.sh` steps 1 to 9 and `sign-in-cp.sh` all PASS in the container. That run had `NEXTGEN_TEST_HOOKS=1` and `NEXTGEN_READ_CHECK` set, and the nested-read check fired nowhere: not at `routedBy`'s `ByIndex` read, and not in the records controller.

## Build log: the standing install

Until now every script on the trial machine set up, checked and removed its install. `scripts/home-stand.sh` puts one up and leaves it running: the server, the agent and the gateway as units, with the test bed and the test identity provider as units beside them. Through the built-in gateway it serves a static page (public) and the example Postgres app of `examples/home3` (signed in), with Postgres on its Pinned volumes and the backup instance. It uses test names and the test authority, because the owner's DNS token and wildcard record are not in place.

### What was built

- **`scripts/home-stand.sh up | check [--wait SECS] | down --yes`**, run on the laptop with `TRIAL_SSH` from `local.env`.
  - `up` builds the Linux binary and one for the laptop, copies the scripts and the examples to `/var/lib/nextgen-stand` on the machine, and runs `home-stand.sh node up` there as root. Run again, it updates: the new binary is installed over the same store, and the declarations are applied again.
  - On the machine, `node up` runs, in order: `testbed.sh up` and `testbed.sh units` (BIND and Pebble as units); `install.sh install`; the test hooks; the domain; the gateway with its `sign_in_host`, and the tenant; the test provider as a unit (`testbed.sh provider-unit`); Postgres with its backup instance, the page and the app. It waits until all four workloads are ready.
  - `check` runs on the laptop. It reads only what `up` left in `~/.nextgen-stand` (the test root, the names, the address), and uses ssh for one hop, because the provider listens on the machine's loopback. It prints one line each:
    - the static page answers 200 with a certificate that verifies against the test root;
    - the signed-in page answers after the four sign-in hops, with no person and no browser;
    - a second visit counts one more.

    `--wait` retries until all three pass or the time runs out.
  - `down --yes` removes all of it: the units, the store, the logical volumes with Postgres's data, the test bed and the stand's folder. It refuses without `--yes`.
- **One file each for the domain and the identity provider:** `scripts/home-trial/stand/domain.json` and `stand/idp.json`. Every route's host and the gateway's sign-in host are filled from the domain file's `domain`, so a real domain is that one file changed.
  - While `domain.json` holds the placeholder `DNS_SERVER`, `up` runs the test bed and gives the server `--dns-authority`.
  - While `idp.json` holds `PROVIDER_ROOT`, `up` runs the test provider and sets the test hooks. With a real provider, `up` removes the test provider's unit, which would otherwise declare the test provider again at its next start.
- **`stand/edge.json`** (the gateway, with `sign_in_host`, and the tenant `home`) and **`stand/page.json`** (busybox `httpd` behind a public route).
- **The old store.** `up` stops an installation it did not make and moves `/var/lib/nextgen` and `/etc/nextgen` aside as `*.old-<date>-<time>`. It deletes nothing, and leaves their logical volumes in the group.
  - This machine had none: no `/etc/nextgen`, no `/var/lib/nextgen`, no store file anywhere on the root file system, and no logical volume. That path of `up` has not run.
  - The old work folders (`/var/tmp/nextgen-home1`, `/var/tmp/nextgen-home3`, `/var/tmp/nextgen-images`) were left as they were.
- **A guard for the stand** (`install.sh`, `testbed.sh`). While `/var/lib/nextgen-stand/state/installed` exists, `install.sh remove` and `testbed.sh down` refuse, unless `NEXTGEN_STAND_DOWN=1` (set by `down`).
  - Without it, `home3.sh` and `home-shown.sh` would remove the stand. Their setup refuses a machine with an installation, and the laptop's half then runs `clean`: `install.sh remove --purge`, `lvremove` of every `ngv-*` volume, and `testbed.sh down`.
  - With the guard, `remove` refuses, the volumes stay mounted and cannot be removed, and the test bed stays.

### Files

- New: `scripts/home-stand.sh`; `scripts/home-trial/stand/domain.json`, `idp.json`, `edge.json`, `page.json`.
- Changed: `scripts/home-trial/install.sh` and `testbed.sh` (the guard).
- No Go code changed. This release had no defect that stopped the install.

### Differences from the plan, and why

- **The stand's own folder is `/var/lib/nextgen-stand`, not under `/var/tmp`.** systemd-tmpfiles ages `/var/tmp` at 30 days on Ubuntu. The test bed lives there too (`TESTBED_DIR`).
- **`install.sh` keeps its fixed paths.** The stand still shares `/etc/nextgen`, `/var/lib/nextgen`, `/usr/local/bin/nextgen` and the `nextgen-*` units with the other home scripts. The guard stands in for separate paths.
- **The gateway's address is read at each `up`** from the default route's interface, and the gateway is declared again with it. The address is a DHCP lease. If it changes at a reboot, the gateway listens on an address the machine no longer has until `up` is run again.
- **`check` takes the provider's hop over ssh.** The test provider refuses to listen anywhere but loopback, because it signs anyone in. A browser on the laptop reaches it through `ssh -L 19443:127.0.0.1:19443`. That path was walked once with `curl -L`: 200 after 4 redirects.
- **The test root on the laptop holds every issuing root Pebble has had.** Pebble makes a new one at each start, and the certificate stays under the one it was issued from. After the reboot and one stop and start, the file holds three.

### Shortcuts

- The standing install runs with `NEXTGEN_TEST_HOOKS=1` on the server and the agent, and `NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1` on the server, because the test provider is on loopback.
- No control-plane backup target is set: the hourly timer runs and skips. The secrets root key is in `/etc/nextgen/secrets.key` only.

### Pins

The binary of this commit, `runsc` release-20261130.0 on the machine, Pebble v2.10.3 (sha256 in `testbed.sh`), `postgres:17.12-alpine3.25` and `busybox:1.37`.

### Results

Built from 71dc257 with this change in the tree. Each command was run on the laptop with `TRIAL_SSH` set.

- **`scripts/home-stand.sh up`.** The first run stopped with R0701: a gateway's `sign_in_host` was applied before its domain. The domain is now applied first. The second run: all six units active and enabled; page, pg, pg-backup and app ready.
- **`scripts/home-stand.sh check`:** PASS, 3 of 3.
- **The reboot.** `ssh TRIAL_SSH sudo -n reboot`; ssh answered with a new boot ID 9 s later.
  - `scripts/home-stand.sh check --wait 600` then passed on a try 7 s after its first, about 19 s after the reboot, with no hand.
  - The count went on from 6 to 7 and 8.
  - The agent's log: "new boot ... dropped 4 executions from the previous boot"; both volumes mounted again. The provider's unit started once and declared the provider again.
- **A stop and a start of everything,** as the owner's note says: `systemctl stop` of the six units, then `nextgen agent clean` (removed 16), then `systemctl start` of the six. `check --wait 600` passed 17 s after its first try.
- **`scripts/home-stand.sh up` again** (the update path) on the final tree: PASS, then `check` PASS.
- **The guard.** On the machine, `install.sh remove --purge` and `testbed.sh down` (with and without the stand's `TESTBED_DIR`) each refused with exit 1, and all six units stayed active.
- **A workload of the owner's own,** through the laptop's binary and an ssh tunnel to the API:
  - plan, apply, ready, and its page over HTTPS;
  - a broken tag, shown as R0101 in `view` and `explain`;
  - delete. The route must go first, or in the same changeset (P0301).
- **The backup instance** made a dump when asked (`now` in the dump volume), and its restore test passed: "visits 1". Restoring that dump into a scratch database from inside `pg-backup` worked only with the password given (`PGPASSWORD` from `/run/secrets/pg-password`). The plan's command for the owner, as written, gets "fe_sendauth: no password supplied".
- **`scripts/precheck.sh scripts/referrers.sh`:** PRECHECK PASS. **`gofmt -l cmd internal`:** prints nothing.

**Each check line broken once.**
- `systemctl stop ng-testbed-oidc`: line 1 PASS; line 2 FAIL "the provider answered nothing, not 302 to the callback"; line 3 FAIL.
- `systemctl stop nextgen-gateway`: all three FAIL, connection refused.
- A test root that is not the authority's (`HOME_STAND_DIR` pointed at a copy with another root): all three FAIL, the certificate does not verify.
- Each was restored, then `check` PASS.
- Not broken: the guard. Breaking it would remove the stand.

### Limits

- **The certificate is good until 11 March 2027, and it will not renew.** Renewal is due 8 February 2027. Pebble keeps its accounts in memory and has restarted since the order. The certificate of Pebble's API, made by `testbed.sh`, lasts 30 days.
- **The test provider makes new keys and a new TLS root at each start.** Its unit declares the provider again each time. A browser must accept the provider's certificate at `https://localhost:19443` again after each start.
- **No other device on the LAN finds the names except through a hosts file.** The test zone's server listens on the machine's loopback only.
- **A changed DHCP address** needs `up` again (above).
- **The dump instance dumps every 24 hours from its own start, and a restart starts the wait again.** This is read from its report: three starts, and no dump until one was asked for. A machine restarted daily would never dump on its own.
- **`down` was not run.** The stand is left up, as asked.
- **What collides with the stand:**
  - scripts: every script that installs on the trial machine or cleans it: `home1.sh`, `home2-node.sh`, `home3.sh`, `home-shown.sh`, `home-sign-in.sh` (node mode), `secrets-node.sh`, `node-link.sh` and `home-restore-drill.sh`, and `install.sh`, `testbed.sh` or `nextgen agent clean` run by hand. Each refuses the machine's live marker before any clean step, in every copy (Fix round, below); `node-link.sh`'s tidy-up from the laptop still unmounts the secrets' ramfs;
  - ports: 80 and 443 on the machine's address; 7600 and 7643 on loopback (the API); 5353, and 53 on 127.0.0.1 (BIND); 14000 and 15000 (Pebble); 19443 (the provider);
  - the volume group `nextgen` (`ngv-*` volumes);
  - the units `nextgen-server`, `nextgen-agent`, `nextgen-gateway`, `nextgen-backup.timer`, `ng-testbed-named`, `ng-testbed-pebble` and `ng-testbed-oidc`;
  - the user `nextgen-gw`, and `/var/lib/bind/ng-testbed`.

### Assumptions for the owner

- The owner's token is on the laptop in `~/.nextgen-stand/owner.token`, mode 0600, beside a `nextgen` binary for the laptop.
- `down` deletes Postgres's data with the rest.

### For the ADRs and `CONTEXT.md`

- Nothing changes in the design. A sentence for the home trial, if one is wanted: "A standing install on the trial machine runs the current release at test names. It comes back after a reboot with no hand, and only its own command removes it."
- No new term.

### The invariants this step shows

- A reboot brings back every unit, every volume, the certificate and Postgres's data with no hand: the count went on.
- The test root on the laptop verifies the served certificate across Pebble's restarts.
- The clean step of another home script does not remove the stand.

### Feature-table sentence

Home trial: a standing install on the trial machine, at test names, serves a static page and a signed-in Postgres app through the built-in gateway; `home-stand.sh check` passes before and after a reboot with no hand.

### Fix round

The independent check found the guard real only in this tree's copy of the scripts, a `check` line that did not prove its claim, and a `down` that would take volumes it did not make. Each finding, what changed, and the command that shows it. Built from 71dc257 with this change in the tree. `up` was run again over the live store, then `check`. `down` was not run, and the machine was not rebooted again.

1. **The guard lived only in the caller's copy (high, data loss; it also closes the restore drill's clean step).** `home3.sh` and `home-shown.sh` send their own `install.sh` and `testbed.sh`. From `main` or any older branch those had no guard, so a failed setup's clean step would have removed the store, the secrets root key and Postgres's volumes. The restore drill's `clean` removes `/etc/nextgen` and `/var/lib/nextgen` with `rm -rf` while the volumes are still mounted.
   - **Changed.** `up` marks the machine live (`/etc/nextgen/live`) before it changes anything, with the stand's note (`state/live-ours`) beside it. `home-stand.sh`'s machine half refuses a live marker without the note and accepts its own. It sets `NEXTGEN_STAND=1`, and `testbed.sh` accepts the marker only with that and the note. `install.sh install` never read the marker. `down` removes the marker and the note first.
   - **Shown by reading only,** on `main` at fc3d7a7. None of these was run against the machine. The line that refuses the marker, before any clean step:
     - `home1.sh` line 83, the first line of its machine half. Its clean at the end is `install.sh remove`, which refuses too.
     - `home3.sh` line 147, before the phase is read at line 221, so `setup` and `clean` both stop there.
     - `home-shown.sh` has no check of its own. Its `setup` and `clean` run `home3.sh node setup` and `node clean`, which stop at `home3.sh` line 147, and its `units` runs `testbed.sh`, which stops at its line 74. The rest of its `clean` removes `/var/tmp/nextgen-heap` and a unit `ng-boot-probe`, neither of them the stand's.
     - `home-sign-in.sh` line 290, in node mode. Its exit trap removes an installation only after it has set one up.
     - `secrets-node.sh` line 37.
     - `node-link.sh` line 139 on the machine. Its laptop half then runs its tidy-up anyway: `nextgen agent clean` refuses the marker (`internal/agent/agent/adopt.go`), and `pkill` names only its own binaries, but `umount /run/nextgen/secrets` runs unconditionally. Listed below, not fixed.
     - `home-restore-drill.sh` line 108, before the phase is read at line 158, so `life1` and `clean` both stop there. The restore drill's finding is closed.
     - Also `home2-node.sh` line 25, `install.sh remove` line 113 and `testbed.sh` line 74.
   - **Before:** on the machine, `ls /etc/nextgen/live`: no such file. **After `up`:** `/etc/nextgen/live` and `state/live-ours` are there. The provider unit restarted under the marker, and `up` reported "provider unit: active", which waits for the unit's step after start, so that step ran under the marker. `check`, whose provider hop runs the machine half, passed 3 of 3. The unit's step after start also runs at each boot; the reboot was not repeated.
   - **Not shown by running:** another tree's `home3.sh` refusing on this machine. Running it would test the guard by risking the stand.
2. **`check`'s third line passed after a loss of Postgres's data (medium).** It now fails unless the first count is above the count the last passing check ended at.
   - **Before**, the staged script, with `HOME_STAND_DIR` pointing at a copy of the laptop's folder whose `last-count` was raised to 1000000: `PASS a second visit counts one more: 19, then 20 (Postgres holds the count; the last passing check ended at 1000000)`.
   - **After**, the same: `FAIL the count did not go on: 23, then 24, but the last passing check ended at 1000000 (Postgres's data lost or replaced?)`, exit 1. Against the real folder, `check` passes.
   - A visit by a person in between only raises the count. Two visits at the same moment can still give a false FAIL.
3. **`down` would remove the volumes of a store `up` moved aside (medium).** `up` now records once, in `state/lvs-before`, the `ngv-*` volumes in the group before the stand's first install. `down` removes only `ngv-*` volumes not in that record, and with no record removes none. A stand made before the record existed counts as its own only the volumes its agent has mounted. On this machine that recorded none: both volumes are the stand's.
   - Not run; read. The filter was tried on the laptop with sample names: with a record holding `ngv-old`, the volumes `ngv-old` and `ngv-new` give `ngv-new`; with an empty record, both.
4. **The test client ID was the trial machine's name (the private-string scan).** The stand's is now `nextgen-stand`, in `stand/idp.json`, which the provider unit's `--client-id` is read from. `up` makes the provider unit again when its command has changed (kept in `state/provider-cmd`). Otherwise it runs only the unit's step after start, as before.
   - **Before:** the unit's command held the old ID. **After `up`:** the unit holds `--client-id nextgen-stand`, and `nextgen get identity_provider home --field client_id` prints `nextgen-stand`.
   - The first `check` after that `up` failed once: "the provider answered 400, not 302 to the callback". By the journals, the gateway loaded the new client ID 3 s after `up` returned, and the check's provider hop came 1 s before that. `up` waits for a `provider_metadata` decision, and an older one matches, so it does not wait for the gateway. The next `check` passed. Listed below.
5. **The owner's page** was corrected: who the guard stops and its limits, that `up` does not renew the test authority's API certificate, the cookie jar in a private folder, and a warning near the top that a broken change replaces the working version with no rollback.
6. **This section,** and the list of colliding scripts under "Limits", corrected.

**Results of the fix round**, each run on the laptop with `TRIAL_SSH` set:
- `scripts/home-stand.sh up`: "logical volumes that are not the stand's, which down leaves: 0"; "marked live: /etc/nextgen/live (the stand's own)"; "provider unit: active"; page, pg, pg-backup and app ready; six units enabled.
- `scripts/home-stand.sh check`: once FAIL (item 4), then PASS 3 of 3.
- On the machine: seven units active and enabled, counting `nextgen-backup.timer`; the two volumes still there and mounted.
- `scripts/precheck.sh scripts/home-stand.sh check`, with `NEXTGEN` unset: PRECHECK PASS.

**Listed, not fixed:**
- `node-link.sh`'s laptop half unmounts `/run/nextgen/secrets` on the machine after its check has refused. The stand's running workloads keep what they have read. The values come back at the agent's next start.
- `up` does not wait for the gateway to load a changed identity provider (item 4). `check --wait` covers it.
- `check` does not see a stopped server, agent, DNS server or test authority, or a backup instance that does not dump (the check's finding 5).
- What `up` run again resets: the server's test hooks for a moment, the four workloads' declarations, and the tenant `home`. It does not renew the test authority's API certificate, which ends 30 days after the test bed's first `up` (the check's finding 6).
- `home3.sh clean` and `home2-node.sh clean` remove every unmounted `ngv-*` volume in the group. Both now stop at the marker before that.
