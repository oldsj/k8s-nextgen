# Two tenants that can each deploy

The outcome, in the owner's words: "Two tenants that can each deploy. Each has a credential that can plan, apply, inspect and remove its own services and nothing else; shown: neither reads the other's output or secrets, claims its names, reaches its workloads without a declared call, or changes its objects. The authorization model stays small. No token on a command line."

This plan was written on 12 December 2026 at commit `9be6143`, release 8, node protocol 12. No code was written or run for it. Every "exists" below was read from the code at that commit, and the place is named. Every "shown" names its script. It answers the third of the four questions in [intent.md](../../../docs/intent.md), "does it hold with several tenants?", and is held to the other three: the first cluster stays one machine, one token and the root tenant, and nothing here asks its owner to learn a role.

Sizes are **S** (one build and one check), **M** (two of those) and **L** (three or more), as in [home-cluster.md](home-cluster.md). Every size is a guess. Refusal codes written `A01xx`, `P04xx`, `R02xx` and `Q02xx` are **placeholders**: no code was allocated.

**Numbers given out after the plan was written.** Release 9 and node protocol 13 went to a route narrowed to groups ([home-cluster.md](home-cluster.md), slice 1.3), which carries a release 8 store forward. This plan's seed changes are **release 10** and its node protocol change is **version 14**, built together with those of [first-fifteen-minutes.md](first-fifteen-minutes.md) and [lose-the-machine.md](lose-the-machine.md) by one builder, in one slice that lands first ("the shapes of release 10") and stands in for T0; it allocates every placeholder code of the three plans and writes them here.

Built as [release-10-shapes.md](release-10-shapes.md): release 10 carries a release 9 store forward in one finalize entry, since the two controller declarations the plans ask for are left to the slices that build their controllers (its section 3). The codes given out:

- `P04xx` (G2) is **P0407**: an object refers to a secret another actor wrote.
- `R02xx` (G3) are four, each declared: **R0217** a host under a name given to another tenant and **R0218** a tenant given names routes outside them (on `route`); **R0219** a tenant's name not inside its parent's and **R0220** a name given while another tenant's live route sits under it (on `tenant`).
- `Q02xx` (G4) are **Q0201** (the plan passes the tenant's memory quota) and **Q0202** (a child's quota is more than its parent has left).
- `A01xx`: none; G1 refuses with A0101. A0102 to A0105 and P0403 to P0406 were left alone.
- A tenant's `hostnames` is checked for form at plan (at most 16, each a DNS name, none twice: P0104); nothing else reads it or `memory` until G3 and G4.

One word is used with care. A **credential file** here is a file on a person's or an agent's machine that holds a bearer token and the server it is for. It is not the glossary's issued credential, which is short-lived and belongs to an instance.

## What exists today, checked against the code

The task named seven things to check. Five are as stated, one is half true, and one is narrower than stated.

| Stated | In the code at release 8 |
|---|---|
| The store has a tree of tenants | **Yes.** `tenant` is a seed kind; a tenant object lives in its parent and carries `description`, `gateway`, `write_budget` and `decision_budget` (`internal/kinds/seed.go`). Names are unique within a tenant. Tenants nest to `store.MaxTenantDepth` |
| Tokens are in a file | **Yes.** `internal/authz/authz.go`: JSON lines of a token's SHA-256, its actor's identity, type (person, agent, node), roles, the tenant the line holds on, and when it was added. Mode 0600 or the server refuses it. The file is read again when it changes, within a second (`watchTokens`, `internal/api/nodes.go`). No line expires |
| A tenant-scoped token is read only, and deploying needs a root token | **Yes.** `Grants.Authorize` refuses every operation to a token whose line holds below the root. Such a token reads through the routes registered with `authAs(…, true, …)` only |
| "Every person may change every tenant" | **Half.** Admin on the root may write into every tenant. But the writer rule already stops it changing or deleting an object another actor wrote: P0401, `internal/admission/evaluate.go`, checked for every change to an object that exists. So today's cost is: every person with a root token may read everything and may create objects in any tenant |
| Roles are "recommended, not decided" | **Yes.** [ADR 0022](../../../docs/adr/0022-control-plane-quota-and-authorization.md), Open: "What a role contains". The `grant` kind's `role` is an enum of `admin` and `node` |
| What-if, explain and logs need a root token | **Two of three.** `GET /v1/what-if` and `GET /v1/explain` are registered with `auth`, so a token below the root is refused. `GET /v1/logs` is registered with `authAs(authz.Read, true, …)` and checks `mayRead` on the workload's tenant: a tenant's token reads its own output today, and `scripts/logs.sh` shows another tenant's token refused (PASS 1.1.4). [cluster-needs.md](../../../docs/research/cluster-needs.md) says "a root token only" for all three; for output it is out of date |
| The CLI takes `--token` | **Yes.** `internal/cli/cli.go`, `connFlags`: `--token`, else `NEXTGEN_TOKEN`. `nextgen agent`, `fake run`, `fake report` and `debug bind` take `--token` too; the agent also reads `NEXTGEN_TOKEN` |

**Authorization today, in order.**

1. The API turns the bearer token into an actor from the token file (`authAs`, `internal/api/server.go`).
2. It asks `Grants.Authorize`, which reads the actor's grant objects from a fresh view of the live store (`grantReader`, `cmd/nextgen/server.go`). Admin on the root passes everything but a node's session.
3. A write then waits its turn in the fair write queue and is evaluated on a fresh view inside the turn (`Admitter.run`, `internal/admission/admit.go`). **The grant is not read again in the turn.** So authorization is checked at the request, not in commit order: a write that passed step 2 commits even if its grant was retired while it waited.
4. Grants and actors are objects with one writer, the release's actor: enrolment makes them match the token file (`internal/admission/actors.go`), and admission refuses anyone else P0402. `token add --tenant T` already makes enrolment write an `admin` grant on T. Only reads use it.

**What a token below the root reads today:** objects, lists, kinds, history, diff, referrers, usage and output, each of its own tenant and those below, never a secret object, and one answer (H0101) for "absent" and "not yours". **What it cannot:** changesets, decisions, subscribe, the workload view, explain, what-if, `secret show` and `secret list`, status, and every write.

**Between tenants today, without any role.**

- A reference resolves in the referrer's own tenant. Only `gateway`, `domain`, `identity_provider` and `node` resolve in the root (`internal/admission/refs.go`, `rootOnly`). So a workload cannot name another tenant's secret, volume or workload, and a call to another tenant's workload cannot be written.
- On a node each execution has its own network namespace. One nftables table is built from the declared calls of what runs there, and everything else between instances is dropped (`internal/agent/netns/rules.go`). Enforcement is by workload, not by tenant. `scripts/stage4.sh` shows it inside one tenant. **No script shows it across two.**
- Outbound traffic is denied unless declared in `outside`; the instance address pool and the node's own addresses are never allowed (`internal/admission/outside.go`, `netns/rules.go`).
- A hostname has one route in the whole cluster, first come first served (R0203, `internal/admission/routes.go`). Domains, gateways and the one identity provider live in the root only (P0209). **No name is given to a tenant:** any tenant may route any free host under any domain.
- Memory is declared for each workload (default 256 MiB) and enforced by a cgroup for each execution. **There is no CPU limit, no limit on processes, and no quota for a tenant on anything but its writes to the log.** Placement takes the first node by name and does not look at what is free.
- A write budget on a tenant refuses its writes while spent, and the fair write queue follows the tenant tree. Reads have a budget for each read and no share for a tenant: all API reads share four readers.

**Tokens on command lines in `scripts/`, counted.** 50 lines in 20 scripts hold `--token`: 46 pass a node's token to `agent`, `fake run`, `fake report` or `debug bind`, 3 pass a person's token to the CLI (`node-link.sh` twice, `referrers.sh` once), and 1 is a comment. 13 more lines sit in 13 files under `verify/`, all on the node side. 108 lines in `scripts/*.sh` set `NEXTGEN_TOKEN` in a command's environment. 185 `token add` calls in 26 scripts read the new token from standard output. The standing install already keeps its tokens off the command line: a file readable by root, and an environment file for the agent's unit.

## The model, in one page

- **Two roles for people and agents, on a tenant, inherited down the tree:** `admin` and `reader`. `node` stays as it is. What each role may do is a table in the release, not an object.
- **A grant is still an object with one writer:** enrolment, from the token file. A tenant's admin grants nothing.
- **A token is bound to the tenant its line names.** What it may do is that tenant and below, and only while its actor holds the grant there.
- **A write is authorized in its turn,** on the view it is admitted against. A read is authorized at the request, against the live store.
- **The root is `admin` on the root tenant,** inherited everywhere. It still cannot change or delete what another actor wrote, reveal a secret it did not set, or attach one.

| | `admin` on T | `reader` on T | Neither |
|---|---|---|---|
| Read objects, history, diff, referrers, kinds, usage in T and below | yes | yes | H0101 |
| Read output, the workload view, explain, changesets, decisions, subscribe, what-if, for T and below | yes | yes | H0101 or refused |
| `secret show`, `secret list` in T and below | yes | no | no |
| Plan, apply (delete included), approve in T and below | yes | no | A0101 |
| `secret set`, `generate`, `stage`, `roll`, `unset`, `destroy`, `adopt` in T and below | yes | no | A0101 |
| `secret reveal` | its writer only, never an agent's token (as today) | no | no |
| Declare a child tenant under T; declare a kind in T | yes | no | no |
| Change T's own object (its budget, its names, its quota) | no: it lives in T's parent | no | no |
| Gateways, domains, the identity provider, nodes, controllers, snapshot, restore, `node remove`, `volume replace`, status | only when T is the root | no | no |

## Decisions

Each is a recommendation. Nothing waits for the owner: the build goes ahead on these, and each is **for the owner to overturn**.

### 1. Two fixed roles, `admin` and `reader`. **New: for the owner to overturn. Design.**

- **Recommended.** The table above, fixed in the release. It settles ADR 0022's open question "what a role contains" as a fixed set.
- **Why `reader` at all.** Today's token below the root is a reader, and seven `token add --tenant` lines in five scripts, and three attack scripts under `verify/attack`, rest on it being read only. An agent that only inspects is also the common case. It costs one enum value.
- **Cost.** No rule per kind or per verb: a person who may deploy may also set secrets and declare kinds. A tenant that wants a narrower person makes a child tenant.
- **Not taken.** One role only (`admin`): smaller, and every token that reads could also delete. Rules per kind and operation: Kubernetes' shape, with its bindings to audit.
- **Departs from:** nothing in the origin. It fills an ADR's open item.

### 2. A token is bound to the tenant its line names. **Kept from stage 3. For the owner to overturn. Design.**

- **Recommended.** Keep the rule: a request made with a token may touch only the line's tenant and below, and only while the token's actor holds the role there. One person may hold two tokens for two tenants; neither token reaches the other's tenant.
- **Cost.** A person who works in three tenants holds three credential files, or one for a tenant above them.

### 3. Enrolment stays the one writer of grants. **New: for the owner to overturn. Design.**

- **Recommended.** A grant is made by a line in the token file and written by the release's actor, as today. Whoever can write that file on the control plane's machine gives access. A tenant's admin cannot give anyone a role, and no API route issues a token.
- **Why.** The goal does not ask for it, and each way to do it is a design question of its own: a token's hash in the store is then in history and every backup for good, and a route that writes the token file writes state outside the store. People are meant to sign in with passkeys or a provider ([ADR 0025](../../../docs/adr/0025-sign-in-and-route-reach.md)); the token file is the stand-in until then.
- **Cost.** A second tenant's first token needs a shell on the control plane's machine. This is the brief's example ("owner of a tenant, who may write and grant within it") made smaller on purpose.

### 4. Writes are authorized in the turn. **New: for the owner to overturn. Code, and it makes the build match [ADR 0027](../../../docs/adr/0027-admission-and-idempotent-requests.md).**

- **Recommended.** Inside the write's turn, on the turn's view, admission reads the actor's live grants and refuses unless it holds `admin` on the request's tenant or one above it, and the token's line holds there too. The check at the request stays, so that a refused actor takes no turn in the fair queue; the turn's check decides. An approval is checked the same way when it is applied: its proposer must hold `admin` on the tenant then, and so must its approver, or it does not count.
- **Reads** are checked at each request against the live store, as today (ADR 0022 recommends it). A read has no commit to be ordered against.
- **Controllers and the release** are not checked against grants: they are the seed's actors, as today.
- **Cost.** One read of the grant list in every person's turn. The list is small (one grant for each token line).

### 5. What a removed grant ends. **New: for the owner to overturn. Design.**

A grant goes when no token line of its actor carries it: the line was removed, or it expired.

- **At the next request:** the token is refused (built).
- **Within a second:** every open request made with that token ends: a subscription, a follow of output (built: `track` and `endWithout`). An expired line is treated as a removed one.
- **From the commit that retires the grant:** every write of that actor in that tenant is refused in its turn, a write already waiting in the queue included.
- **Approvals in flight:** one proposed by the actor can no longer be applied; one the actor gave no longer counts. Neither is deleted; explain shows them.
- **Not ended:** what the actor wrote. Its workloads run on and its objects keep it as writer. Nobody else can change them ("What could go wrong", 1).

### 6. What the root may still do, and how it is seen. **New: for the owner to overturn. Design.**

- **Recommended.** `admin` on the root is `admin` on every tenant by inheritance. It reads everything, output included, and may create objects in any tenant. It may not change or delete an object another actor wrote (P0401, built), reveal a secret it did not set (built), or attach one (decision 10). Only it makes a tenant directly under the root, which closes "the limit that remains" in ADR 0022 for everyone but the root.
- **Seen.** Every write is an entry with its actor and tenant. A tenant's admin reads its tenant's history and changesets, so a write the root made there is in front of it with the root's actor named.
- **Not seen.** Reads. The root reading a tenant's output leaves no record. A record of reads is requirement 9 of [operating-a-shared-platform.md](../../../docs/research/operating-a-shared-platform.md) and is not in this plan.

### 7. The credential is a file, and `--token` goes. **New: for the owner to overturn. Design.**

- **Recommended.**
  - `token add … --out FILE` writes a credential file, created new with mode 0600, and prints no token. The file is JSON: the server's URL, the authority pin, the token, and for the reader's benefit the actor, the tenant, the role and the expiry.
  - The CLI finds a token in this order: the file named by `NEXTGEN_CREDENTIAL`; the variable `NEXTGEN_TOKEN`; the file `nextgen/credential` under the user's configuration folder. A file readable by group or others is refused, as the server's token file is.
  - `--token` is removed from every CLI command and from `nextgen agent`. Given, it is refused before anything is sent, with a message that names the three sources. The agent takes `--token-file FILE` or `NEXTGEN_TOKEN`.
  - `fake run`, `fake report` and `debug bind` are test tools. They keep `--token`, and their usage says so.
- **What the scripts change to.** The 3 CLI lines become `NEXTGEN_TOKEN=… nextgen …`. The 46 node-side lines in 20 scripts move to the environment as well, so that no line under `scripts/` holds `--token`. The 108 lines that set `NEXTGEN_TOKEN` and the 185 `token add` calls do not change: `token add` without `--out` still prints the token as its last line.
- **Cost.** `NEXTGEN_TOKEN` stays. A variable is not on the command line, but the same user and root can read it from a running process, and it is inherited by every child. The design says as much about secrets delivered as variables. The 13 lines under `verify/` keep `--token`, because a builder may not edit them; that is why the test tools keep the flag.
- **Not taken.** A keychain: three platforms' code, and nothing for an agent on a server. Removing `NEXTGEN_TOKEN`: 108 lines, and nothing gained for a test script whose token lives ten seconds.

### 8. A credential file is for one server. **New: for the owner to overturn. Code.**

- **Recommended.** The token from a credential file is sent only to the server the file names. A command given `--server` or `--dir` for another server is refused, and names both. A command given neither goes to the file's server.
- **Why.** Without it, a test script that forgot `NEXTGEN_TOKEN` would send a person's real token to a test server, or a bare command would act on the real cluster.

### 9. A person's or agent's token expires. **New: for the owner to overturn. Design.**

- **Recommended.** `token add` for a person or an agent writes `expires` on the line: 90 days unless `--expires` says otherwise; `--expires never` must be typed. A node's line has none. An expired line is refused with a message that says when it expired, and its open requests end within a second. `token list --file F` shows each line's actor, tenant, role, added and expires and the first eight digits of its hash, and `token remove --hash PREFIX` removes one line.
- **Cost.** A standing install's owner token must be made with `--expires never` or made again every 90 days; `install.sh` types `never`. Expiry is the control plane's wall clock: a clock set back revives a line.

### 10. A secret is attached only by its writer. **New: for the owner to overturn. Design.**

[ADR 0029](../../../docs/adr/0029-secrets.md), Open, "Who may attach a secret": any writer in a tenant can attach any ordinary secret of the tenant to a workload and read the value from inside.

- **Recommended: not a right of its own yet.** Instead, one rule in admission: an object may refer to a secret only when the object's writer is the secret's writer. A workload, the identity provider and a domain's DNS credential all fall under it. It is the rule `reveal` already follows, and `secret roll` already refuses to move a workload another actor wrote.
- **What it closes.** A second person with `admin` on the tenant, their agent, and the root acting in the tenant: none can run a workload that reads another writer's secret.
- **What it leaves.** A person's own agent writes as the person, so it can still attach the person's secret and read it from inside. Closing that needs a rule that an agent's change to a workload holding a secret waits for its person's approval. That is the first policy, and it belongs with delegation.
- **Cost in simplicity.** No new kind, field or grant. One new refusal. Two people who share a tenant cannot share a secret: each sets their own, until handing a secret to another writer is designed (ADR 0029, Open).
- **Not taken.** A grant for each secret: closes all of it, and adds an object to write for every use of every secret, on the first cluster too.

### 11. Names can be given to a tenant. **New: for the owner to overturn. Design.**

- **Recommended.** A tenant object gains `hostnames`, a list of DNS suffixes, each under a declared domain. It is set where the tenant object lives, so by an admin of the parent. Two rules at plan time:
  1. A host under a suffix given to a tenant may be routed only from that tenant or below it.
  2. A tenant that has been given names, or sits below one that has, may route only under them.
  A child's suffixes must lie inside its parent's. Giving a suffix that another tenant's live route already sits under is refused and names the route.
- **With nothing set, nothing changes:** a tenant with no names given takes any free host, first come first served. This answers "is it safe with nothing set?" with **no, on purpose**: 12 scripts and the home's own declarations route from tenants that have been given nothing.
- **Cost.** One field. A free name that nobody was given can still be taken first by a tenant that was given nothing.
- **Not taken.** A tenant below the root routes nothing until given names: safe by default, and every one of those declarations changes.

### 12. A memory quota on a tenant, charged when a workload is admitted. **New: for the owner to overturn. Design. It takes a side on an open item of ADR 0027.**

- **Recommended.** A tenant object gains `memory`, in bytes; 0 means none. The declared memory of the live workloads in the tenant and below may not total more than it. A plan that would pass it is refused with both figures. A child's quota may not exceed what its parent has left, as write budgets already require.
- **Why memory.** It is the one compute figure a workload declares, and it is both the reservation and the limit.
- **Cost.** With nothing set a tenant has no quota: again **no, on purpose**, as with write budgets. And the quota is not checked against what the nodes hold: placement by capacity is [scheduler.md](scheduler.md)'s. So "cannot starve the other of memory" is true only when the root gives quotas that fit the node.

### 13. Tenants directly under the root share a node's CPU equally. **New: for the owner to overturn. Design.**

- **Recommended.** On a node, the cgroup of each execution sits under a cgroup for its tenant's first level below the root, with the CPU controller on and equal weights. Under contention each such tenant gets an equal share however many instances it runs; with no contention nothing is held back. Nothing is declared and nothing is refused.
- **Cost.** The assignment does not carry its workload's tenant today, so this is node protocol 14. A workload still declares no CPU, and the plan cannot say whether one fits.
- **If overturned:** list CPU with processes, disk and network as not bounded, and drop slice N2.

### 14. A tenant's reads leave other tenants out, with no count. **New: for the owner to overturn. Design.**

- **Recommended.** Explain, what-if, decisions, changesets and subscribe answer for the token's tenant and below. What-if about a node gives the instances, diagnoses and outcomes of those tenants, and says in one line that answers about other tenants are not shown. It gives no count of them, which would say how busy a neighbour is.
- **Cost.** A tenant's what-if is not the whole truth about a node, and says so.

### 15. One release carries every seed change of this plan. **New: for the owner to overturn. Code.**

- **Recommended.** Release 10, in slice T0: `grant.role` gains `reader`; `tenant` gains `hostnames` and `memory`. T0 declares and enforces nothing. The slices that enforce come after it and change no seed.
- **Cost.** Between T0 and G3 and G4 a tenant can declare names and a quota that nothing checks. No release is raised on the standing install until the whole plan is in.

### 16. The script is a frame and one file for each slice. **New: for the owner to overturn. Code.**

- **Recommended.** `scripts/two-tenants.sh` sets up and then runs each file under `scripts/two-tenants.d/` in name order. A slice adds its own file and touches nobody else's. Each line the script prints starts with one of three words: `PASS` (shown), `GAP` (not true yet; names the slice that closes it), `LISTED` (not closed by this plan; says why). The plan is done when no `GAP` line is left.

## What isolation must be shown

`scripts/two-tenants.sh` makes tenants `a` and `b` under the root, an `admin` token for each as a credential file, and one `reader` token for `a`. "Fake" means fake nodes on the laptop; "node" means one real node on a test machine, never the standing install.

| | What | Today | In this plan | Shown on |
|---|---|---|---|---|
| **Reads** | Objects, history, diff, referrers, kinds | Built, one answer H0101 | S1 shows it across two tenants | fake |
| | Output | Built (`logs.sh` 1.1.4) | S1 | fake |
| | Usage | Built (`write-budgets.sh`) | S1 | fake |
| | Explain, what-if | Root only | **Gap: R1** | fake |
| | Changesets, decisions, the workload view, subscribe | Root only | **Gap: R2** | fake |
| | Diagnoses and outcomes | Objects of decision kinds in the tenant, so read by list | S1 checks it | fake |
| | `secret show`, `secret list` | Root only | **Gap: R2**, for `admin` | fake |
| | Status, controllers, waits, nodes | Root only | Stays: the cluster's own | fake |
| **Writes** | Plan, apply, delete, approve in its own tenant | Root only | **Gap: G1** | fake |
| | The same in the other tenant | Refused, as every write is | G1: refused A0101 in the turn | fake |
| | An object the other actor wrote | Built, P0401 | S1 | fake |
| | Secrets: set, reveal | Root only; reveal by the writer | **Gap: G1** | fake |
| | Secrets: attach another writer's | Open in ADR 0029 | **Gap: G2** | fake |
| | Volumes | A mount resolves in its own tenant (R0304) | S1; `volume replace` stays the root's | fake |
| | Its own tenant object | Lives in the parent | G1 shows it refused | fake |
| **Names** | A host the other routes | Built, R0203 | S1 | fake |
| | A host under names given to the other | Not built | **Gap: G3** | fake |
| | A domain, a gateway, the identity provider | Built: root only, P0209 | S1 | fake |
| | An object's name | Unique within a tenant; the same name in two tenants is two objects | S1 | fake |
| **Network** | A call to the other tenant's workload | Cannot be written | S1 | fake |
| | A packet between two tenants' instances on one node, no call declared | Built by workload, never shown across tenants | **N1** | node |
| | `outside` naming the other's instance address | Never allowed | N1 | node |
| | `outside` naming another node's address | Not read; one node only here | LISTED | |
| | Through the gateway | A public route is public. A `signed-in` route admits everyone the one provider knows | LISTED: groups on a route are [home-cluster.md](home-cluster.md) 1.3 | |
| **Resources** | Memory | A limit for each instance; no quota | **Gap: G4** | fake |
| | CPU | No limit | **Gap: N2** | node |
| | Processes, disk I/O, network rate | No limit | LISTED | |
| | Volume bytes, the image cache's size | No quota; nothing removes images | LISTED | |
| | Room on a node | Placement does not look | LISTED: scheduler.md | |
| **The node** | Files and secrets of an execution | A folder for each, root only; secrets in memory | N1: nothing of `a` is visible inside `b` | node |
| | Volumes | Named by identity, mounted where only root reads | N1 | node |
| | Host users | No range for a tenant and no user namespace: two tenants may run as one host user. The sandbox is the boundary | LISTED | |
| | The image cache | One for the node, keyed by reference, one lock held across a pull | LISTED: a start's time says whether a neighbour pulled the image, and a large pull delays a neighbour's start. No pull credential exists yet; when one does, a cached private image must be checked for each tenant | |
| | The gateway | One process serves every tenant's routes | LISTED | |
| | The node's session | Carries the secret values of every instance placed there (ADR 0029) | LISTED | |
| **The control plane's share** | Writes | Built: the fair queue and write budgets | S1: `b` over its budget is refused while `a` applies | fake |
| | Tenants under the root | Any root token | G1: the root only | fake |
| | Reads | A budget for each read; four readers shared; no share for a tenant | LISTED, with one measured figure from S1 | fake |
| | Subscriptions | No cap, and root only | R2 opens them to tenants and caps them at four for each actor | fake |
| | What-if | One at a time for the whole cluster | LISTED: a tenant can keep it busy | |

## Slices

| # | Slice | Size | Seed | Release | Node protocol | Packages | Can be built beside |
|---|---|---|---|---|---|---|---|
| T0 | The seed for the whole plan | S | **yes, all of it** | **9** | no | `internal/kinds`, `internal/release` | C1, S1, N1 |
| G1 | The grant check in the turn; `admin` below the root writes; `reader` reads | M | no | no | no | `internal/authz` (the grants half), `internal/admission` (`admit.go`, a new file), `internal/api/server.go`, `cmd/nextgen/server.go` | C1, S1, N1, N2. After T0 |
| G2 | A secret is attached only by its writer | S | no | no | no | `internal/admission` | everything outside `internal/admission` |
| G3 | Names given to a tenant | S | in T0 | no | no | `internal/admission` (`routes.go`) | everything outside `internal/admission`. After T0 |
| G4 | A memory quota | S | in T0 | no | no | `internal/admission` (a new file) | everything outside `internal/admission`. After T0 |
| C1 | The credential file; no `--token` | M | no | no | no | `internal/cli`, `cmd/nextgen` (`agent.go`, `main.go`), `scripts/` (49 lines in 20 files) | T0, G1 to G4, S1, N1, R1 |
| C2 | Expiry, `token list`, remove one line | S | no | no | no | `internal/authz` (the token half), `internal/cli/cli.go`, `scripts/home-trial/install.sh` | G2 to G4, R1, N1, N2. After G1 and C1 |
| R1 | A tenant's explain and what-if | M | no | no | no | `internal/api` (`nodes.go`, `whatif.go`), `internal/view`, `internal/controllers` | C1, C2, G2 to G4, N1, N2, and R2 with care. After G1 |
| R2 | A tenant's changesets, decisions, view, subscribe and secret lists | S | no | no | no | `internal/api` (`server.go`, `secrets.go`) | C1, G2 to G4, R1 with care, N1, N2. After G1 |
| S1 | The script's frame, and what holds today | M | no | no | no | `scripts/` (new files only) | everything, from the base commit |
| N1 | Two tenants on one real node | S | no | no | no | `scripts/two-tenants.d/` (one new file) | everything. Needs a test machine |
| N2 | Equal CPU between tenants on a node | M | no | no | **13** | `internal/nodeproto`, `internal/session`, `internal/agent/sandbox`, `internal/agent/agent`, `internal/fakenode` | everything but N1's machine. After T0 only for the release |
| S2 | The whole script on release 10, no `GAP` left | S | no | no | no | `scripts/` | nothing: it is last |

**Four builders, side by side.**

- **Track A, admission:** T0, then G1, G2, G3, G4 in order. One builder, because G1 to G4 share `internal/admission` and each adds a call in `evaluate.go`.
- **Track B, the credential:** C1 from the base commit; C2 once G1 is in.
- **Track C, the script and the node:** S1 from the base commit, then N1 and N2 on a test machine, then S2.
- **Track D, reads:** R1 and R2 once G1 is in. They share the package `internal/api` and no file; one builder takes both, or two take one each and merge.

From the base commit three builders start at once (T0, C1, S1). After G1 four run. The only release is T0's and the only protocol change is N2's.

### T0. The seed for the whole plan

- **Built.** `grant.role` accepts `reader`. `tenant` gains `hostnames` (a list of at most 16 strings, each a DNS name) and `memory` (bytes, default 0). `release.Version` is 9, and the seed pins move. Nothing reads the new fields. `token add --role reader` is accepted and enrolled; until G1 the role gives what a token below the root has today.
- **Done when,** in `scripts/two-tenants.d/00-seed.sh`:
  - `PASS T0.1 release 10 starts on a fresh store, and what a release 9 store does under it is shown (carried forward in one finalize entry if no declaration reads the new fields, as release 9 carried release 8; refused with P0512 or P0522 otherwise)`
  - `PASS T0.2 a tenant is declared with hostnames and memory, and get shows both`
  - `PASS T0.3 token add --role reader --tenant a is enrolled: the store holds a grant of reader on a`
  - `PASS T0.4 stage1.sh, stage3.sh and write-budgets.sh pass on release 10`
- **Could go wrong.** The scripts that reach an earlier release's refusal (`stage3.sh`, `write-budgets.sh`, `typed-refs.sh`) meet a different first code again, as at release 8. **Fallback:** fix the step, as release 8 did.

### G1. The grant check in the turn

- **Built.**
  - In the turn, on the turn's view: the actor holds `admin` on the request's tenant or above it, and the token's line holds there. Else A0101, naming the actor, the operation and the tenant. Plan is checked the same way on its own view.
  - The check at the request uses the same function, so a refused actor takes no turn.
  - `reader`: the scoped reads, and nothing else. `admin` below the root: the scoped reads, the writes, and the secret commands for its tenant.
  - An approval applied: proposer and approver both hold `admin` on the tenant in that turn.
  - A tenant directly under the root is made by `admin` on the root only; a tenant's own object is in its parent, so its `admin` cannot change it.
  - The seven `token add --role admin --tenant` lines in `logs.sh`, `referrers.sh`, `what-if.sh`, `stage3.sh` and `write-budgets.sh` become `--role reader`.
- **Done when,** in `10-grants.sh`:
  - `PASS G1.1 a's admin plans and applies a workload in a, reads it, and deletes it`
  - `PASS G1.2 a's admin is refused A0101 for plan, apply, approve and delete in b, and the refusal names no object of b`
  - `PASS G1.3 a's reader reads a and is refused every write and every secret command`
  - `PASS G1.4 a's admin is refused a change to a's own tenant object, and a tenant beside a under the root`
  - `PASS G1.5 a's admin declares a child tenant under a and applies into it`
  - `PASS G1.6 a write held in the queue while its token's line is removed is refused in its turn, and the store's index does not move`
  - `PASS G1.7 an approval a's admin proposed cannot be applied after the line is removed, and one it gave no longer counts`
  - `PASS G1.8 the root creates a workload in a; a's admin sees the root named in history; the root is refused a change to a workload a's admin wrote (P0401)`
  - `PASS G1.9 a's admin sets a secret in a and reveals it; b's admin gets H0101 for the same name`
- **Invariants.** No write commits for an actor whose grant was retired by an earlier entry. A refusal names nothing of a tenant the token may not read.
- **Could go wrong.** G1.6 needs a write held in the queue. **Fallback:** the crash point `admit-propose` exists; add a hold point before the turn's check, under the test hooks.
- **Not in this slice.** The other reads (R1, R2); a tenant's admin granting; rules for each kind.

### G2. A secret is attached only by its writer

- **Built.** At plan time, for every reference to a secret: the referring object's writer is the secret's writer, or P04xx, naming both. An agent counts as its person, as everywhere.
- **Done when,** in `20-secrets.sh`:
  - `PASS G2.1 a second admin of a is refused attaching the first admin's secret, and the plan names both writers`
  - `PASS G2.2 the root is refused attaching a's admin's secret to a workload it writes in a`
  - `PASS G2.3 the secret's writer attaches it, and its agent does too: the plan prints one line saying an agent's token did it`
  - `PASS G2.4 home3's and sign-in's examples still plan: one writer wrote both sides`
- **Could go wrong.** A fresh store adopts secrets as "whoever ran it" and workloads are applied again by the same person; a raise run by two people would now be refused. **Fallback:** none needed for one owner; the refusal says who must apply.

### G3. Names given to a tenant

- **Built.** Decision 11's two rules in the route check, and the two checks on the tenant object (a child's suffix inside its parent's; no live route of another tenant under a suffix being given). Refusals R02xx, naming the host, the suffix and the tenant that holds it.
- **Done when,** in `30-names.sh`:
  - `PASS G3.1 a is given a.test.example; a routes app.a.test.example`
  - `PASS G3.2 b is refused app2.a.test.example, and the refusal names a`
  - `PASS G3.3 a, given names, is refused a host outside them`
  - `PASS G3.4 a tenant given nothing routes a free host, as before`
  - `PASS G3.5 giving b a suffix that a's live route sits under is refused and names the route`
  - `PASS G3.6 b is refused a domain, a gateway and the host a already routes (P0209, R0203)`

### G4. A memory quota

- **Built.** At plan time, in the turn: the declared memory of live workloads in the tenant and below, plus the change, against the nearest `memory` at or above; Q02xx with the quota, what is used and what was asked. A child's quota within its parent's remainder. `usage` prints the figure beside the log's.
- **Done when,** in `40-quota.sh`:
  - `PASS G4.1 a, with 1 GiB, applies three workloads of 256 MiB and is refused a fourth of 512 MiB with all three figures`
  - `PASS G4.2 raising a workload's memory past the quota is refused; deleting one makes room`
  - `PASS G4.3 two applies that each take the last 256 MiB: one commits, one is refused`
  - `PASS G4.4 b's applies are not refused while a is at its quota`
  - `PASS G4.5 a tenant with no quota is not refused`
- **Not in this slice.** CPU, volume bytes, a held or ended workload charged less, a quota checked against the nodes.

### C1. The credential file; no `--token`

- **Built.** Decisions 7 and 8. `token add --out FILE`. The lookup order. `--token` refused by the CLI and the agent; `--token-file` on the agent. The 49 script lines.
- **Done when,** in `50-credential.sh`:
  - `PASS C1.1 token add --out writes a file of mode 0600 and prints no token; a second run refuses to overwrite it`
  - `PASS C1.2 with NEXTGEN_CREDENTIAL set and no other flag, get, plan and apply reach the file's server`
  - `PASS C1.3 a credential file readable by group is refused before anything is sent`
  - `PASS C1.4 --token on a CLI command and on agent is refused, and the token given is in no output`
  - `PASS C1.5 a credential file with --server of another server is refused, naming both; the other server received no request`
  - `PASS C1.6 no line under scripts/ holds --token, and during a run of this script no process's arguments held a token`
  - `PASS C1.7 stage2.sh and node-link.sh pass with their node tokens in the environment`
- **Could go wrong.** A fake node started under another host's shell in `node-link.sh` needs the variable set on that side. **Fallback:** `--token-file` there.

### C2. Expiry, `token list`, remove one line

- **Built.** Decision 9. `install.sh` types `--expires never` for the owner's token.
- **Done when,** in `51-expiry.sh`:
  - `PASS C2.1 a token made with --expires 3s works, then is refused with the time it expired`
  - `PASS C2.2 a follow of output opened with it ends within two seconds of the expiry`
  - `PASS C2.3 token list shows actor, tenant, role, added and expires, and no token`
  - `PASS C2.4 token remove --hash removes one of a person's two lines; the other still works`
  - `PASS C2.5 a token file from release 8, with no expires, still loads`

### R1. A tenant's explain and what-if

- **Built.** Both routes check a read's scope. Explain by identity or name: the object's tenant. By changeset: the changeset's tenant. By request: the token's own actor only. What-if: decision 14.
- **Done when,** in `60-reads.sh`:
  - `PASS R1.1 a's reader explains a's workload and its changeset`
  - `PASS R1.2 the same for b's gives H0101, by name, by identity and by changeset`
  - `PASS R1.3 a's what-if for the node lists a's instances and none of b's; b's names appear nowhere in the answer`
  - `PASS R1.4 the root's what-if lists both`
  - `PASS R1.5 a's explain of a workload that waits on a secret names the secret and no value`
- **Could go wrong.** A line of an explanation names an object of another tenant. **Fallback:** the line keeps its source and says "an object this token may not read", as a withheld reference does today.

### R2. A tenant's changesets, decisions, view, subscribe and secret lists

- **Built.** Each route checks scope. Subscribe is held to the token's tenant; at most four for each actor. `secret show` and `list` for `admin`.
- **Done when,** in `61-reads.sh`:
  - `PASS R2.1 a's reader lists a's changesets and decisions and reads a workload's view`
  - `PASS R2.2 each of those for b gives H0101 or an empty list, the same as for a tenant that does not exist`
  - `PASS R2.3 a's subscription sees a's entries and none of b's while b applies`
  - `PASS R2.4 a fifth subscription by one actor is refused`
  - `PASS R2.5 a's admin lists a's secrets; a's reader and b's admin do not`
  - `PASS R2.6 a search of every answer given to b's token finds no name, identity or output byte of a`

### S1. The script's frame, and what holds today

- **Built.** Decision 16. The setup, at the base commit, with a root token and the tokens below the root that exist today. Every row of the table above marked built, across two tenants, as `PASS`; every gap as `GAP` with its slice; every listed row as `LISTED` with its reason. One measured figure: the median time of `a`'s `get` alone, and while `b` runs 32 lists in a loop.
- **Done when:** `PASS S1.1` to `S1.12`, one for each built row on fake nodes: reads of objects, history, diff, referrers, kinds, output, usage and diagnoses; P0401; a mount of the other's volume; a call that cannot be written; R0203; P0209; the write budget. And `GAP` and `LISTED` lines whose count matches the table.

### N1. Two tenants on one real node

- **Built.** One file of steps. No code.
- **Done when,** in `70-node.sh`:
  - `PASS N1.1 an instance of b sends to an instance of a by address and nothing arrives; the same inside a with the call declared arrives`
  - `PASS N1.2 b's outside naming a's instance address is refused or carries nothing`
  - `PASS N1.3 inside b's instance no path shows a's files, secrets or volume`
  - `PASS N1.4 b's token is refused a's output, and a's is read`
  - `PASS N1.5 a and b each run a workload of the same name, and each route answers with its own`

### N2. Equal CPU between tenants on a node

- **Built.** Decision 13. Protocol 14 carries the workload's tenant path; versions 10 to 13 are still spoken and get today's layout.
- **Done when,** in `71-cpu.sh`:
  - `PASS N2.1 b runs eight busy instances and a runs one: over 30 s a's instance gets between 40% and 60% of the node's CPU`
  - `PASS N2.2 with b idle, a's instance uses every CPU`
  - `PASS N2.3 an agent at protocol 12 runs both tenants as before`
- **Could go wrong.** The sandbox runtime may place its own processes outside the cgroup the agent made. **Fallback:** measure first; if the share cannot be held, the slice ends with the figure and CPU is listed.

### S2. The whole script on release 10

- **Done when:** `scripts/two-tenants.sh` prints no `GAP`, and its last line is `PASS two tenants: N shown, M listed`.

## What could go wrong

1. **A removed person leaves objects nobody can change.** The writer rule has no hand-over. With one token for all, nobody met it. With a tenant for each person, removing a person strands their workloads, and the root cannot delete them. The smallest step, not in this plan: `admin` on a tenant's parent may delete, and only delete, what it did not write, with the plan saying so.
2. **Two people in one tenant cannot work on the same objects,** and after G2 cannot share a secret. A tenant is, in practice, one person and their agents.
3. **Three attack scripts under `verify/attack` rest on "a token below the root is read only".** They make `--role admin --tenant` tokens and will meet the new rule. A builder may not edit them; the checker restates them with `reader`.
4. **The secret commands may reach admission by a path G1's check does not cover.** They were not traced. G1.9 and G1.3 are there to find out.
5. **`reader` reads what `admin` reads, except secrets.** Output can hold what a workload prints, including a secret it should not have printed.
6. **A credential file is a bearer token on a disk.** Whoever copies it is its actor until it expires or is removed.
7. **Decision 11's default lets a tenant take a name first.** Until the root gives names, the first tenant to route a host has it.
8. **The memory quota can exceed the node.** Two quotas that total more than the node's memory both pass, and the kernel decides who is killed.
9. **Opening subscribe and what-if to tenants gives them two more ways to load the control plane.** R2 caps one; what-if stays one at a time for everyone.
10. **Release 10 may need a fresh store.** If T0 cannot carry a release 9 store forward, the standing install is raised once, after S2, with adoption as release 8 was.

## What this plan does not cover

- Groups from an identity provider as grants; sign-in at the API with a passkey or a provider.
- An agent that may do less than its person; an agent's change waiting for its person's approval.
- A second person's approval required by policy, within or across tenants.
- A tenant's admin giving a role; a credential issued through the API.
- Handing an object or a secret to another writer; retiring a tenant with what is in it.
- A record of reads and of refused requests.
- Offers: one tenant letting another refer to its object, or call its workload.
- Quotas on CPU, volume bytes, images and reads; placement by capacity.
- Dedicated machines, a nested cluster, and a pull credential for each tenant.

## What would change the ADRs

For a documents pass after the build, not for a builder.

- **ADR 0022:** two roles and what each holds; a grant below the root; "What a role contains" leaves Open; only the root makes a tenant under the root; subscriptions are capped; a tenant reads its own explain and what-if. `design.md`, Access, loses "every person with access may change every tenant".
- **ADR 0027:** authorization is in the turn in the first build; an approval needs its proposer's and approver's grants at apply; quota for memory is charged when a declared object is admitted.
- **ADR 0029:** "Who may attach a secret" narrows to a person's own agent.
- **ADR 0023 or 0025:** names given to a tenant.
- **ADR 0013 or 0014:** tenants share a node's CPU equally.
- **`CONTEXT.md`:** Grant gains the two roles; a term for names given to a tenant; a term for the credential file that keeps it apart from an issued credential.

## Not verified

- No code was built or run. No script was run.
- **Read by a search agent, not by the planner:** the node's network rules, the image cache, volumes on disk, folders and modes, cgroups, placement, and the readers' pool. Three were then checked by hand: the one-route-per-host rule, the cgroup's limits, and that an assignment carries no tenant.
- That the writer rule refuses a delete as it refuses a change: read at one place in `evaluate.go`, not run.
- How the secret commands reach admission, and whether `secret adopt` and `install.sh fresh` hold under G2.
- Whether an explanation's lines can name another tenant's object.
- Whether diagnoses and outcomes are read by a token below the root through list today.
- Whether the sandbox runtime's processes stay in the agent's cgroup, which N2 rests on.
- Whether `outside` can name another node's address or a gateway's.
- Whether adding two fields to `tenant` trips a release check other than the two named in T0.1.
- The count of 12 scripts that route is of scripts that declare a route, not of routes in tenants below the root.
- Whether a route narrowed to groups ([home-cluster.md](home-cluster.md), 1.3) is built at this commit.

## Build log: S1, the script's frame and what holds today

Built on `46bfec0`, release 8, node protocol 12. One builder, in its own worktree; nothing committed. Laptop only, fake nodes. No Go change, no seed change, no release raise.

### Say first (written after the frame and before the slice's own file)

Checked against a server of this tree before any check was written, with two tenants, a token below the root for each, and a fake node:

1. **Diagnoses and outcomes are read by a token below the root through list** ("Not verified", item 6): **yes.** `list diagnosis --tenant a` and `list outcome --tenant a` with a's token list a's; with b's token they give H0101, the same answer as for a tenant that does not exist; `get --id` of b's diagnosis with a's token gives H0101 too.
2. **`token add --role reader` is accepted at release 8, and then breaks enrolment.** The CLI takes any role. Enrolment refuses the grant P0105 ("the field "role" must be one of admin, node, got "reader""), and every token added to the file after that line is then not enrolled ("enrolment after it failed, so a token added since may not work"). So the frame makes the reader token only when the binary's seed (`debug seed`) has the role `reader`, which T0 adds. A defect for T0 or C2, not fixed here: the CLI should refuse a role the seed does not have.
3. **One person may hold two token lines, and they are one actor** (`AddToken`: "a second token for one person is the same actor"). The frame gives alice a line on a and a line on the root, and bob the same with b. At release 8 a token below the root writes nothing, so a's objects are written with alice's root line: the same writer as a's admin will be once G1 lets a's own token write. The frame finds out which token writes by planning with the tenant's own token first, so no edit is needed when G1 lands.
4. **A token's line binds it whatever else its actor holds.** alice's token on a reads nothing of b, though alice is admin on the root through her other line (`Grants.Authorize` and `Scope`). The steps rest on this.
5. **R0203 names the other tenant's route to the tenant refused.** b's plan of a host a routes is refused "… is already routed by root/a/s1-web": the refusal tells b that tenant a exists and holds a route of that name. Recorded as built behaviour, not changed (G3's refusals should say less, or the same).
6. **A call to another tenant's workload is not refused: it is unresolved.** A workload in b with `calls: ["s1-log-a"]` (a workload of a) plans, and its reference is "(unresolved)", exactly as for a name that exists nowhere. A tenant path in place of a name (`root/a/s1-log-a`) is refused P0106. So "cannot be written" means: the reference never resolves to the other tenant's workload.
7. **`types --tenant T` writes `kinds.d.ts` and `tsconfig.json` into the current directory** unless given `--out`. The script always gives `--out`.
8. **The plan's S1 counts twelve PASS steps and names fourteen things.** The table has twelve rows marked S1 or built-and-staying: the five reads (objects to kinds, output, usage, diagnoses, and status with controllers, waits and nodes, which "stays"), P0401, volumes, R0203, P0209, an object's name, a call, the write budget. The script has one PASS step for each row, S1.1 to S1.12, in the table's order. The measured figure is printed in the LISTED line of the reads row.
9. **The frame.** `two-tenants.sh` holds the table's 40 rows as data, each with the slice that shows it or LISTED. A slice's file claims rows in a header line (`# rows: ROW=STEP …`) and prints its PASS lines through a helper; the frame checks that each claimed row got its PASS line, and prints every unclaimed row as GAP (naming its slice) or LISTED (with its reason). Adding a file needs no edit to the frame. The count of rows printed must equal the table's.

### What was built

- **`scripts/two-tenants.sh`, the frame.**
  - Setup on a fresh store, with the test hooks and one fake node: tokens for the owner (admin on the root), alice and bob (admin, one line each on the root and one on a or b), a node; tenants a and b made by the owner; the tokens below the root added once their tenants exist, and waited for until they read.
  - `TOKEN_a_reader` only when the seed has the role `reader`. `WRITER_a` and `WRITER_b` are the tenant's own token if a plan made with it is admitted, else the same person's root line; the run says which.
  - The fake node's script is the `# fake:` lines of every file.
  - Each file under `scripts/two-tenants.d/` whose name starts with a digit is sourced in a subshell, in name order, with the helpers the header lists (`nx`, `as`, `need`, `lacks`, `pass`, `listed`, `put_json`, `index`, `bgpid`, `fail`). Exit 0: its claims are checked; exit 2: not run here, its rows stay as the table has them; anything else fails the run.
  - Then every row of the table, once: claimed and shown ("  ROW: shown, PASS STEP"), GAP with today's state and the slice that closes it, or LISTED with its reason. The sum must equal the 40 rows of the table. The last line counts them; with no gap it is `PASS two tenants: N shown, M listed`.
  - Exit 0 with gaps, unless `TWO_TENANTS_STRICT=1`. `TWO_TENANTS_FILES="05 10"` runs only the files whose names start so.
  - Every request carries its token in `NEXTGEN_TOKEN`. The one exception is `fake run --token`, which has no other way at this commit (decision 7 keeps the flag on the test tools).
- **`scripts/two-tenants.d/05-today.sh`, slice S1.** Objects named `s1-*` in each tenant, written by that tenant's person, and in the root a gateway, a domain and its credential, written by the owner. Twelve steps, one for each built row, each made from both sides:
  - S1.1 get, list, history, diff, referrers by name and by identity, a declared kind, and `types`: the other tenant's give exactly the bytes a missing object gives (H0101); its own read in full, naming nothing of the other.
  - S1.2 output: its own read; the other's H0101, the same as a missing workload, and `output_requests` unchanged, so the node was not asked.
  - S1.3 usage: its own names only its own person; the other's H0101; the root reads both.
  - S1.4 diagnoses and outcomes by list, and a diagnosis by identity.
  - S1.5 `status`, `controllers`, `waits` and `node` refused A0101 to both tenants' tokens, read by the root.
  - S1.6 bob, admin on the root through his other line, plans and applies a change and a delete of a's `s1-web`: P0401 "its writer is alice", and the store's index does not move; and alice against b's.
  - S1.7 a mount of the other's volume: R0304. A volume name both hold (`s1-spare`) resolves to the tenant's own identity. Referrers of a's `s1-data` name a's `s1-web` and not b's. `volume replace --plan` with a tenant's token: A0101.
  - S1.8 a route for the host the other routes: R0203; a free host plans.
  - S1.9 a gateway, a domain and an identity provider in a tenant: P0209 each.
  - S1.10 `s1-web` in a and in b: two identities, two writers; a change to one leaves the other's `get` byte for byte the same.
  - S1.11 a call to the other's workload is "(unresolved)", as one to a name that exists nowhere; by tenant path P0106; applied, the other's workload gains no referrer.
  - The reads' share, measured, printed as the LISTED line of `cp.reads`.
  - S1.12 one tenant at 600 bytes a minute is refused Q0102 after three puts while the other applies; its budget set back to none, it applies again. Both ways round. Both budgets end at none.

### Files

- `experiments/first-build/scripts/two-tenants.sh` (new).
- `experiments/first-build/scripts/two-tenants.d/05-today.sh` (new).
- This build log.

Not touched: any Go file, the seed, any pin, any other script, `verify/`, `docs/`. Nothing held by the builders beside this one, nor any file of the work named to merge first.

### Differences from the plan, and why

1. **No credential files.** The plan's setup makes "an admin token for each as a credential file". C1 builds them; the frame passes tokens in `NEXTGEN_TOKEN`, as the brief says, so C1 changes nothing of it.
2. **No reader token at release 8.** It would break enrolment (say first, 2). The frame makes it when the seed has the role.
3. **Writes in a and b by the same person's root line,** at release 8 (say first, 3). The plan's S1 says "with a root token and the tokens below the root that exist today"; this keeps the writer the person who will write once G1 is in.
4. **Twelve steps, one per row** (say first, 8), not the done-when's list of fourteen names. Output, usage and diagnoses are steps of their own; status, controllers, waits and nodes is S1.5; an object's name is S1.10.
5. **The figure** is the median of a's `get` measured by `nextgen probe`, which times each request in its own process, so a process start is not in it. Probe writes its objects first, so it runs with `WRITER_a` (alice's root line today), not a's own token. "b runs 32 lists in a loop" is read as 32 loops at once: 32 `probe` processes in b, started 0.2 s apart because the fair queue gives one actor 4 waiting writes (Q0101 when they started together), each doing a get and a list every millisecond for 18 s.
6. **`GAP writes.other`**, though today a token below the root is refused every write: the row asks for A0101 in the turn, which G1 builds. The line says what holds today.
7. **The rows are ids, not the table's words.** Each line starts with the row's id (`reads.objects`, `cp.writes` …) and then the table's group and words, so a slice's file can name the row it closes.

### Shortcuts

- The row table is a string in the frame. A new row in the plan is an edit to the frame; a new file is not.
- A file's PASS lines are counted through a helper that writes them to a file in the run's directory; a PASS printed with `echo` is not counted, and a row it claims then fails the run.
- The fake node is one, shared by every file, with one script; a file that needs another node starts its own and registers it with `bgpid`.

### Results

From `experiments/first-build`, on the laptop, base `46bfec0`, with other builders' runs on the laptop at the same time.

- `env -u NEXTGEN bash scripts/two-tenants.sh`: exit 0, 12 shown, 17 gaps, 11 listed, of 40 rows. The PASS lines, word for word:
  - `PASS S1.1 a's token and b's token each read their own tenant's objects, history, diff, referrers and kinds, and get H0101 for the other's, by name and by identity, the same answer as for what does not exist`
  - `PASS S1.2 each tenant's token reads its own workload's output and gets H0101 for the other's, and the node is not asked`
  - `PASS S1.3 each tenant's token reads its own usage, naming none of the other's actors, and gets H0101 for the other's; the root reads both`
  - `PASS S1.4 each tenant's token lists its own diagnoses and outcomes and gets H0101 for the other's, by list and by identity`
  - `PASS S1.5 status, controllers, waits and a node are refused A0101 to each tenant's token and read by the root`
  - `PASS S1.6 a change and a delete of an object the other tenant's person wrote are refused P0401 from both sides, at plan and at apply, and nothing commits`
  - `PASS S1.7 a mount of the other tenant's volume is refused R0304 from both sides, a volume name both tenants hold resolves to the tenant's own, and volume replace stays the root's`
  - `PASS S1.8 a host the other tenant routes is refused R0203 from both sides`
  - `PASS S1.9 a gateway, a domain and an identity provider are refused P0209 in each tenant`
  - `PASS S1.10 the same name in a and in b is two objects, with two identities and two writers, and a change to one leaves the other as it was`
  - `PASS S1.11 a call to the other tenant's workload never resolves to it from either side: unresolved as a missing name, P0106 by path, and no referrer in the other tenant`
  - `PASS S1.12 a tenant over its write budget is refused Q0102 while the other applies, from both sides`
- **The figure**, two runs: a's `get` median 0.7 ms (p99 2.2 ms, 500 gets) alone and 13.5 ms (p99 22.2 ms, 334 gets) while b ran 25,378 lists; then 0.5 ms (p99 1.4 ms) alone and 14.5 ms (p99 29.0 ms, 310 gets) while b ran 24,115 lists. No error and no refusal in either. About twenty to thirty times slower. The 32 loops also use the laptop's CPU, so the figure mixes the four readers with the laptop's cores, and other builders were running; it says that a neighbour's reads slow a tenant's by an order of magnitude here, not by how much on a server.
- `TWO_TENANTS_FILES=none TWO_TENANTS_STRICT=1 bash scripts/two-tenants.sh` with a prebuilt binary: 29 gaps (S1's twelve rows among them, "Closed by S1"), exit 1, "FAIL: TWO_TENANTS_STRICT=1 and 29 rows are gaps".
- `env -u NEXTGEN bash scripts/precheck.sh scripts/two-tenants.sh`: build 3 s, vet 1 s, imports 0 s, stage1 53 s, stage1-symlink 52 s, two-tenants 41 s, `PRECHECK PASS (logs removed)`.
- `gofmt -l cmd internal`: nothing (no Go file changed).

### Each step broken once

Each break was a `go build -overlay` of one changed file, so the tree was never edited, run with `TWO_TENANTS_FILES=05 NEXTGEN=<broken binary> bash scripts/two-tenants.sh`. Each failed at the step it guards, with every step before it passing:

- **S1.1**, `mayRead` (`internal/api/history.go`) returning true: "a's token, get workload s1-web in b: "workload s1-web in root/b …", not the answer for what does not exist".
- **S1.2**, `logs` not checking the scope (`internal/api/logs.go`): "a's token, logs of b's s1-log-b: "workload s1-log-b in root/b: instance … on node fake-a …"".
- **S1.3**, `usage` without its scope check (`internal/api/usage.go`): the first break, `mayRead` alone, **passed**: the route checks the token's path before it opens a view, a second guard. With both off: "a's token, usage of b: "usage of root/b and the tenants below it …"".
- **S1.4**, list skipping the scope for the kind `diagnosis` (`internal/api/server.go`): "a's token, list diagnosis in b: "s1-crash/0 … controller:diagnoses live", not the answer for what does not exist".
- **S1.5**, `status` registered as a scoped read (`server.go`): "a's token was answered status: member 1 …".
- **S1.6**, the writer rule off for objects that exist (`internal/admission/evaluate.go`): "bob's plan (put) of a's s1-web lacks "error[P0401] s1-web: its writer is alice"".
- **S1.7**, R0304 not raised (`internal/admission/volumes.go`): "nextgen plan -f …/s1-thief-a.json --tenant a exited 0, want 2".
- **S1.8**, R0203 off (`internal/admission/routes.go`): "nextgen plan -f …/s1-steal-a.json --tenant a exited 0, want 2".
- **S1.9**, a gateway and a domain allowed outside the root (`routes.go`): "a gateway in a lacks "error[P0209] s1-gw: a gateway lives in the root tenant"".
- **S1.11**, a workload's name not found in its own tenant looked for in `root/a` and `root/b` (`internal/admission/refs.go`): "a call from a to b's workload lacks "s1-call.calls[0] -> s1-log-b (unresolved)"". The same break for every kind failed earlier, at S1.7: the volume `s1-vol-b` resolved from a.
- **S1.12**, a spent budget refusing nothing (`internal/admission/budget.go`): "b at 600 bytes a minute is still not refused after 20 puts".
- **S1.10 was not broken in code.** Every break of "a name is per tenant" found fails the setup before S1.10 runs, since the setup writes the same names in both tenants and S1.1 and S1.6 rest on it.
- **The frame**, on a copy of the scripts in a scratch folder with a prebuilt binary: a file that claims a row and prints no PASS line: "30-quiet.sh claims row names.given for step G3.1, and printed no "PASS G3.1" line"; a file that prints it: the row is shown and the count drops to 28 gaps; a file that exits 2: "did not run here", its row stays GAP; a row claimed twice: "FAIL: row names.given is claimed twice, the second time by 31-dup.sh"; a row the table lacks: "FAIL: 31-dup.sh claims row no.such, which the table does not have"; a file that exits 1: "FAIL in step "31-dup.sh": 31-dup.sh exited 1".

### Limits

- Fake nodes only. Nothing about the node (network, files, volumes on disk, CPU) is shown; those rows are N1's and N2's.
- Every write in a and b is made by a token on the root at release 8, so S1 shows what admission refuses whoever writes, not what a tenant's own token may write.
- The figure is one run of 10 s each way on a shared laptop.
- `fake run` takes its token on the command line: during a run the node's token is in the process list. C1.6 ("during a run of this script no process's arguments held a token") will see it unless `fake run` learns to read `NEXTGEN_TOKEN` or a file.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). The frame holds the table as data, and a file claims rows in a `# rows:` header;** an unclaimed row prints as GAP or LISTED from the table. To overturn: each file prints its own GAP lines, and the frame only counts.
2. **New: for the owner to overturn (code). A file is sourced in a subshell, and exit 2 means "not run here",** for N1 and N2 without a machine.
3. **New: for the owner to overturn (code). At release 8 the tenants' objects are written by their person's line on the root,** found by planning with the tenant's own token first.
4. **New: for the owner to overturn (code). The reader token is made only when the seed has `reader`.**
5. **New: for the owner to overturn (code). The figure is probe's in-process median with a root-line token, and "32 lists in a loop" is 32 loops at once.**
6. **New: for the owner to overturn (design). `writes.other` is a gap until G1,** though today's refusal already holds: the plan asks for the refusal in the turn.

No diagnosis code was needed.

### What this means for the ADRs and `CONTEXT.md`

Nothing changes in a decision: S1 shows what is built. For a documents pass, ADR 0022's consequences may say, from S1:

> Between two tenants, a token below the root reads its own tenant's objects, history, diff, referrers, kinds, usage, diagnoses, outcomes and output, and gets for the other's the same answer as for what does not exist, whatever else its actor holds. Admission refuses a change to an object another actor wrote (P0401), a mount of a volume the tenant does not hold (R0304), a host another tenant routes (R0203) and a gateway, domain or identity provider outside the root (P0209); a reference never resolves into another tenant.

Two findings for the ADRs' open items, not decisions: R0203's refusal names the other tenant's route, so a tenant learns another's tenant path and route name by trying a host; and `token add` takes a role the seed does not have, which then stops enrolment.

### The invariants the steps prove

1. **"Not yours" and "absent" are the same bytes** for every read a token below the root has (S1.1 to S1.4). Broken by a scope that always holds, S1.1 fails; by one route without it, that route's step fails.
2. **A refused read of output does not reach the node** (S1.2).
3. **A token's line bounds it**, whatever other line its actor holds (S1.1 to S1.5: alice's token on a reads nothing of b though alice is admin on the root).
4. **A reference resolves only in its own tenant or, for the four root kinds, in the root** (S1.7, S1.11). Broken by a fallback to another tenant, S1.7 or S1.11 fails.
5. **Only an object's writer changes or deletes it**, across tenants (S1.6), and a refused apply leaves the index where it was.
6. **One tenant's spent write budget does not refuse the other's writes** (S1.12).

### The feature-table sentence

`docs/design.md`'s row for tenants is the nearest. Proposed, until G1: "Two tenants on one control plane read only their own objects, output, usage and diagnoses, cannot change each other's objects, mount each other's volumes, take each other's hosts or name each other's workloads, and one tenant's spent write budget does not stop the other's writes (shown with fake nodes); a tenant's own token cannot yet write."

### Not run

- No real node, no VM, and nothing on the trial machine.
- The script with a release that has `reader` (T0) or a tenant token that writes (G1): the detection of both was read, not run.
- S1.10 broken in code (above).

## Build log: C1, the credential file; no `--token` (with first-fifteen-minutes.md, slice 3)

Built on `46bfec0`, release 8. One builder, in its own worktree; nothing committed. Shown on the laptop with fake nodes only, no machine. This log also covers slice 3 of [first-fifteen-minutes.md](first-fifteen-minutes.md), "The tool finds the cluster", which shares C1's code. No seed change, no release raise, no node protocol change, and no diagnosis code.

### Said first

- **Where the default file is.**
  - **A person's:** `$XDG_CONFIG_HOME/nextgen/credential`, else `~/.config/nextgen/credential`. Nothing writes it by itself; `token add … --out` writes the file it is given.
  - **A node agent's:** none by default. The agent takes `--token-file FILE` (the token alone, or a credential file, mode 0600) or `NEXTGEN_TOKEN`.
  - **The install's** (slice 3): the owner's token where install.sh already puts it, `/etc/nextgen/owner.token`, mode 600, root's; the server from `/var/lib/nextgen/server/nextgen.addr`; the tenant from the token's line in `/etc/nextgen/tokens`.
  - **install.sh and the units change in comments only.** The fact behind that was checked: the standing install's agent already gets its token from `/etc/nextgen/agent.env` (`EnvironmentFile`, mode 600) as `NEXTGEN_TOKEN`. It was never on the command line or in the process list. What leaked was elsewhere: every child of the agent (`supervise`, the sandbox runtime, skopeo, umoci, nft, ip) inherited `NEXTGEN_TOKEN`, and the agent's `--token` default was the token itself, so a usage error printed it. Both are fixed in the agent, not in the unit. The agent now reads the variable once and removes it from its environment, and it has no `--token` flag to default.
- **What a credential file holds.**
  - It is JSON with seven fields: `server`, `authority`, `token`, `actor`, `tenant`, `roles` and `made`.
    - `server`: `http://` to a loopback address, or `https://HOST:PORT`.
    - `authority`: the cluster authority's pin. It is required for `https://`, and it is how the file carries trust.
    - `actor`, `tenant`, `roles` and `made`: for the person reading the file. The server judges what the token may do.
  - It has no expiry until C2.
  - It is created new, with `O_EXCL` and mode 0600, and never overwritten. Under `sudo`, the file and any folder made for it are given to the person who ran `sudo`.
- **A mode wider than 0600.**
  - A credential file or token file that group or others may read or write is refused before anything is read or sent. The message names the mode, gives `chmod 600 FILE`, and says to take the token as seen: remove its line and make a new one.
  - The file is not used. The lookup does not fall through to the next source, because a source that is there but wrong is an error.
- **What nextgen prints with no credential.** The places it looked, one line each, then `next:` and the command.
  - With no install on the machine (as 3.4 printed it, the work folder shortened):
    ```text
    no credential, and no cluster installed on this machine. Looked, in order, at:
      NEXTGEN_CREDENTIAL: not set
      NEXTGEN_TOKEN: not set
      WORK/cfg/nextgen/credential: not there
      WORK/root/etc/nextgen/owner.token: not there (an install puts the owner's token here)
    next: install a cluster on this machine (scripts/home-trial/install.sh install --bin PATH, as root),
    or get a credential file from a cluster's owner and save it as WORK/cfg/nextgen/credential (mode 0600), or name it in NEXTGEN_CREDENTIAL
    ```
  - With an install whose token file this user cannot read, it says "there, readable by root only", gives the same command again behind `sudo`, and gives the one command that makes the person a credential of their own: `sudo nextgen token add --file /etc/nextgen/tokens --person NAME --role admin --out PATH`.

### What was built

- **One lookup order for both plans.** **New: for the owner to overturn (design).** Decision 7 of this plan and decision 10 of first-fifteen-minutes.md differ in two places: decision 10 keeps `--token` with a warning and reads `NEXTGEN_TOKEN_FILE`. This build follows decision 7 and drops `NEXTGEN_TOKEN_FILE`, since `NEXTGEN_CREDENTIAL` names a file already. The first source that is there wins:
  1. `--token`: refused, before anything is read or sent, and its value is never printed.
  2. `NEXTGEN_CREDENTIAL`: a credential file.
  3. `NEXTGEN_TOKEN`: a token alone. It goes where `--server` or `--dir` say, else to the install's server on this machine. The CLI removes it from its own environment once read, so the authoring evaluator it starts does not inherit it.
  4. The person's file (above).
  5. The install's token file (above). So on the cluster's machine `sudo nextgen list tenant` names no token, server or tenant.
  6. Otherwise the message above.
- **Decision 8, for every file.** A token from a file (2, 4 and 5) goes only to that file's server. `--server` or `--dir` naming another server is refused, and the message names both. `--dir` is read: the server is the same when the folder's `nextgen.addr` or `nextgen.tls-addr` names it. An `--authority` that differs from the file's pin is refused. **New: for the owner to overturn (code):** decision 8 is also applied to the install's token file, so `sudo nextgen … --dir OTHER` is refused rather than sending the owner's token to another server.
- **The tenant from the token** (slice 3). With no `--tenant`, a command takes the tenant of the token found, where it is known: a credential's `tenant`, or the install token's line. This covers plan, apply, approve, delete, list, and get without `--id`. A failed lookup is reported as that, not as a usage error.
- **`token add … --out FILE [--server URL] [--authority PIN]`** writes the credential and prints "token for … written to FILE (mode 0600 …)". It prints no token.
  - The server comes from `--server`, else `--dir`'s `nextgen.addr`, else the install's address file. `https://` needs `--authority`.
  - A file already there is refused before any line is added to the token file. `--server` or `--authority` without `--out` is refused.
- **The agent.**
  - `--token` is refused on every system, before the flags are parsed, so its value is never echoed. The message names `--token-file` and `NEXTGEN_TOKEN`.
  - It reads `--token-file FILE` (mode checked; a bare token or a credential file) or `NEXTGEN_TOKEN`, then removes the variable from its environment before it starts any process.
- **The test tools** (`fake run`, `fake report`, `debug bind`) keep `--token`, as decision 7 says, and their usage says so. When `--token` is not given they take `NEXTGEN_TOKEN` and remove it from their environment. `fake_run.go` was not changed: the variable is added to the tool's arguments inside the process, so no process list shows it.
- **The scripts.** 49 lines in 20 scripts moved their token from `--token "$T"` to `NEXTGEN_TOKEN="$T"` before the binary. That is 46 node-side lines and 3 CLI lines, the plan's count, which was right. After `timeout N` or `peer` the prefix is `env NEXTGEN_TOKEN=…`. The one comment that held `--token`, in `stage4.sh`, was reworded, and the agent unit's comment says why the token stays off the command line.
- **One line keeps `--token`: `logs.sh`'s fake node of the earlier release** (`"$LOGS_OLD_NEXTGEN" fake run … --token`). That binary is built from an older commit and takes its token no other way. C1.6 lets it through by name.
- **Files.**
  - New: `internal/cli/credential.go` (the lookup, the file, the message), `cmd/nextgen/token_flag.go` (the agent's refusal and its token, the test tools' variable) and `scripts/two-tenants.d/50-credential.sh`.
  - Changed: `internal/cli/cli.go` and `write.go`; `cmd/nextgen/agent.go`, `agent_other.go`, `agent_usage.go`, `fake.go`, `debug.go`, `debug_bind.go` and `main.go`; the 20 scripts; `scripts/home-trial/nextgen-agent.service` (comment only).
  - Not changed: `internal/api/client.go`, `install.sh`, `fake_run.go`, `debug_oidc.go`, and the server.

### Differences from the plans, and why

1. **`--token` is refused, not warned** (slice 3's decision 10 and its 3.5 line). The two plans conflict. C1 is the wider decision (every command and the agent, not only a first-day install), so it wins here, and 3.5's line is reworded to say what holds.
2. **No `NEXTGEN_TOKEN_FILE`.** `NEXTGEN_CREDENTIAL` takes its place, and it also carries the server. A bare token in a file is read by the agent's `--token-file`, not by the CLI.
3. **The install's token comes after the person's file**, so a person with their own credential on the cluster's machine uses it, and root with none uses the owner's.
4. **No migration of the standing install.** **New: for the owner to overturn (code).** Nothing changes there: its agent already takes the variable from its environment file.
5. **C1.7 ran `stage2.sh` only.** `node-link.sh` needs a Linux host given by `STAGE4_SSH`, and this slice was laptop only. Its 13 changed lines were not run. The plan's fallback (`--token-file` on the far side) was not needed for the code. Whether `env NEXTGEN_TOKEN=…` survives the far host's shell is what is left unshown.
6. **The PASS lines of C1.6, C1.7, 3.1, 3.2, 3.4 and 3.5** say more than the plan's, or less where a part was not run. They are below word for word.

### Results

From `experiments/first-build`, on the laptop (macOS, arm64), with the tree's binary:

- `NEXTGEN=<this tree's binary> scripts/two-tenants.d/50-credential.sh`, all steps:

  ```text
running on Darwin arm64
PASS C1.1 token add --out writes a file of mode 0600 and prints no token; a second run refuses to overwrite it
PASS C1.2 with NEXTGEN_CREDENTIAL set and no other flag, get, plan and apply reach the file's server
PASS C1.3 a credential file readable by group is refused before anything is sent
PASS C1.4 --token on a CLI command and on agent is refused, and the token given is in no output
PASS C1.5 a credential file with --server of another server is refused, naming both; the other server received no request
PASS 3.1 with a token file and an address file in a test root, list and apply run with no flag and no variable (the test root is NEXTGEN_TEST_ROOT, under NEXTGEN_TEST_HOOKS=1)
PASS 3.2 the token is in no process's arguments and no child's environment during the command (the arguments: checked at C1.6; no child's environment can be read on Darwin, so that half rests on the code (the token from a file is never put in the environment, and NEXTGEN_TOKEN is removed from it before a child starts))
PASS 3.3 a token file readable by others is refused, and the message names the mode
PASS 3.4 with no file found, the message names each path tried, and with the install's file unreadable it gives the command again with sudo
PASS 3.5 NEXTGEN_TOKEN, --dir and --server work as before, and a variable given wins over a file; --token is refused, not warned (C1.4: two-tenants.md's decision 7 replaces decision 10's warning)
PASS 3.6 a write with no --tenant goes to the token's tenant, and the plan's first line names it
PASS C1.7 stage2.sh passes with its node tokens in the environment
NOT RUN C1.7 node-link.sh: it runs on a Linux host given by STAGE4_SSH, and this slice runs on the laptop only; its 13 changed lines were not run
PASS C1.6 no line under scripts/ holds --token, and during a run of this script no process's arguments held a token (30 distinct command lines sampled; let through by name: logs.sh's earlier-release fake node under LOGS_OLD_NEXTGEN, and this script's decoy)
PASS credential: C1 and slice 3
  ```
  3.4 also printed the message shown under "Said first".
- **This run came before the script's last two changes.** The code was the same.
  - C1.6 now checks the process list before the lines under `scripts/`, so that each half can be broken on its own.
  - C1.7 now runs `stage2.sh` without this script's `STEPS` and checks that all its steps ran. Its line now ends "(all its steps, 1 to 19)". The cause is in "Breaks found in the script" below.
  - The precheck ran the script as it stands.

- `scripts/stage2.sh` with `NEXTGEN` set to this tree's binary, run alone before the script existed: PASS.
- `go vet ./cmd/... ./internal/...`, `GOOS=linux go vet ./cmd/nextgen`, and `gofmt -l cmd internal` (which prints nothing): clean.
- `scripts/precheck.sh scripts/two-tenants.d/50-credential.sh`, `NEXTGEN` unset: build 2 s, vet 0 s, imports, stage1 56 s, stage1-symlink 53 s, 50-credential 206 s (all steps, `stage2.sh` included), `PRECHECK PASS`.

### Each sub-step broken once

Each break was a `go build -overlay` of one changed file, so the tree was never edited. Each binary was run through `NEXTGEN=<broken binary> STEPS="C1 3" scripts/two-tenants.d/50-credential.sh`, and C1.7's through all steps. The two breaks of C1.6 edited one script line by hand and put it back.

- **C1.1**, the credential file written with mode 0644: `FAIL in step "C1.1": the credential file has mode 644, not 600`.
- **C1.2**, `NEXTGEN_CREDENTIAL` not read: `FAIL in step "C1.2": apply with the credential: no credential, and no cluster installed on this machine. Looked, in order, at: …`.
- **C1.3 and 3.3** (one check, `readPrivate`), the mode not checked: `FAIL in step "C1.3": the refusal does not name the mode: connection lost: Get "http://127.0.0.1:…/v1/object?kind=tenant&name=c12&tenant=root": EOF`. The request reached the listener, which is what the step guards against.
- **C1.4**, the CLI's `--token` parsed but not refused: `FAIL in step "C1.4": get --token: no credential, and no cluster installed on this machine. …`.
- **C1.5**, decision 8 skipped: `FAIL in step "C1.5": a credential was sent to another --server: tenant c12 in root`. With the check gone, the command went to the file's own server and ignored `--server`. The step fails either way, but its message names the wrong cause.
- **C1.6, the lines**: `stage2.sh` line 251 put back to `--token "$tok"` by hand, and `STEPS=C1`: `FAIL in step "C1.6": lines under scripts/ hold --token: …/scripts/stage2.sh:251: "$bin" fake run --server "$url" --node "$name" --token "$tok" …`.
- **C1.6, the process list**: the same line, and `STEPS=C1.7`. `stage2.sh` passed, since `fake run` still takes `--token`, and then: `FAIL in step "C1.6": a process ran with --token: <binary> fake run --server http://127.0.0.1:49250 --node fake-a --to…`. The line was then put back from a copy, and `git diff` shows `stage2.sh`'s two intended lines only.
- **C1.7**, the test tools not taking `NEXTGEN_TOKEN`: `FAIL in step "C1.7": stage2.sh: … FAIL in step "1. Eight diagnoses": waited 15 s for /^ *error\[R0101\] missing: image does-not-exist:1 cannot be pulled/ …`. The fake nodes never connected.
- **3.1**, `NEXTGEN_TEST_ROOT` ignored (so the install's paths are the real ones, absent on the laptop): `FAIL in step "3.1": apply with no flag and no variable: no credential, and no cluster installed on this machine. …`.
- **3.4**, the message without the places tried: `FAIL in step "3.4": the message lacks "NEXTGEN_CREDENTIAL: not set": …`.
- **3.5**, `NEXTGEN_TOKEN` not read: caught at the first use of the variable, 3.1's check that `t31` is on the install's server: `FAIL in step "3.1": t31 is not on the install's server: no credential, …`. 3.5 never ran.
- **3.6**, the tenant default left out of the writes: caught at the first write without `--tenant`, in C1.2: `FAIL in step "C1.2": apply with the credential: nextgen apply: usage:apply -f FILE --tenant T …`.
- **3.2** was not broken on its own. Its argument half is C1.6's process list, broken above. Its environment half cannot be read on macOS.

### Breaks found in the script

- **`STEPS` reached `stage2.sh`.** The first break of C1.7 passed. This script was run as `STEPS=C1.7 …`, so `STEPS` was in the environment, and `stage2.sh`, which reads the same variable, ran none of its steps and printed PASS. A run of all steps, as in Results, sets `STEPS` only in the script's shell, so it was not affected. The fix: `stage2.sh` runs under `env -u STEPS`, and C1.7 counts its step headers, at least 18 (steps 2 and 3 share one). After the fix, the same break failed as shown above.
- **The first run's C1.6 caught this slice's own comment**: the agent unit's comment said "the agent refuses --token". It was reworded.

### Limits

- **`NEXTGEN_TOKEN` stays, as decision 7 says.** Root and the same user can read it from a running process. The CLI and the agent remove it from their own environment once read, so their children do not inherit it, but a script's shell still holds it.
- **3.2's environment half was read only where the system shows it.** macOS gives no user another process's environment (`ps -E` shows none), so on the laptop that half rests on the code. On Linux the script reads `/proc/PID/environ` of the evaluator while a `.ts` apply runs.
- **The process list is sampled every 0.1 s**, for the processes whose arguments name this script's binary or its work folder. A process shorter than that can be missed.
- **One credential file, one server.** A person with two clusters names the other's file with `NEXTGEN_CREDENTIAL`. There is no list of contexts.
- **The tenant default applies only where the tenant is known**: a credential's `tenant` line, or the install token's line in a token file this user can read.
- **The test root** (`NEXTGEN_TEST_ROOT`) is read only under `NEXTGEN_TEST_HOOKS=1`, as the other test hooks are.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design). One lookup order for both plans**, with `NEXTGEN_CREDENTIAL` in place of `NEXTGEN_TOKEN_FILE` and `--token` refused (What was built).
2. **New: for the owner to overturn (design). The install's token file is the last source**, after the person's file.
3. **New: for the owner to overturn (code). Decision 8 holds for the install's token file too.**
4. **New: for the owner to overturn (design). A source that is there but wrong is an error, never a reason to try the next.** Examples: a file of mode 0644, a credential that is not JSON, an install token file with no address file.
5. **New: for the owner to overturn (code). The tenant default covers get and list as well as the writes.**
6. **New: for the owner to overturn (code). Under `sudo`, `token add --out` gives the file to the person who ran it** (`SUDO_UID`), so a person's credential made by root is theirs.
7. **New: for the owner to overturn (code). The test tools take `NEXTGEN_TOKEN` when `--token` is not given**, inside the process, so the scripts' node lines carry no flag.
8. **New: for the owner to overturn (code). `logs.sh`'s earlier-release fake node keeps `--token`**, and C1.6 lets it through by name.
9. **New: for the owner to overturn (code). No change to the standing install or install.sh** (What was built).
10. **New: for the owner to overturn (code). `NEXTGEN_TEST_ROOT`** puts the install's three paths under another folder, under the test hooks only.

### Found, for others

- **`verify/attack/level2-image-symlink.sh` line 113 runs `agent --token`** and will now be refused. A builder may not edit it, so the checker should restate it with `NEXTGEN_TOKEN` or `--token-file`. The other 12 lines under `verify/` run the test tools, which keep the flag.
- **The server's answer to a request with no token** (`internal/api/server.go`, G1's) still says "set NEXTGEN_TOKEN". It could name the credential file.
- **Slice 3's invariant "the tool never writes a token"** holds for the lookup. `token add --out` is the one command that writes a token, and only to a new file.

### What this means for the ADRs and `CONTEXT.md`

Proposed text, for a documents pass. **`docs/design.md`** (where it describes the CLI and the agent's token) and the ADR on identity:

> **A client finds its token by itself, and never takes it on the command line.** In order: a credential file named by `NEXTGEN_CREDENTIAL`; a token in `NEXTGEN_TOKEN`; the person's own credential file under their configuration folder; on the cluster's machine, the owner's token file. A credential file holds the server, its authority's pin and the token, mode 0600, and its token is sent only to that server. A token file readable by others is refused. `--token` is refused by the CLI and the agent, and the agent removes the variable from its environment before it starts any process.

**`CONTEXT.md`**: **Credential file** may want an entry:

> **Credential file**:
> A file, mode 0600, that holds one token and the one server it is for (the server's URL and its authority's pin), written by `token add --out`. The CLI finds it by itself.
> _Avoid_: kubeconfig, context (one file is for one server; there is no list)

### The invariants the steps prove

1. **A token from a file reaches only that file's server**: another `--server` or `--dir` is refused, and the other server receives nothing (C1.5, 3.5). Broken, C1.5 fails.
2. **A file others can read is never used**, and nothing is sent (C1.3, 3.3). Broken, C1.3 fails.
3. **No token is on a command line** under `scripts/` or in this script's processes (C1.6). Broken, C1.6 fails.
4. **A flag or a variable given wins over a file** (3.5), except that a file's token never goes to another server (invariant 1).

### The feature-table sentence

The nearest row of `docs/design.md`'s table is about identity and tenants. Proposed addition: "A person's token is a credential file the tool finds by itself, never on a command line; on the cluster's machine, `sudo nextgen` needs no token, server or tenant."

### What was not run

- `node-link.sh` (C1.7's second half): it needs a Linux host, and this slice was laptop only.
- The environment half of 3.2 on Linux: the script has the check, but it was run on macOS only.
- The real install: `sudo nextgen …` against `/etc/nextgen` on a machine. Slice 3 was shown through `NEXTGEN_TEST_ROOT`.
- `token add --out` under `sudo` (the chown to `SUDO_UID`) and with an `https://` server and a pin.
- The agent with `--token-file`, on Linux. Only its refusal of `--token` ran (on macOS, where `agent` is otherwise refused). `GOOS=linux go vet` compiles it.
- The other 18 changed scripts: only `stage2.sh` ran. Their lines were moved by one rule; `bash -n` passes on each.

## Build log: G1, the grant check in the turn

Built on `46bfec0`, release 8, in one builder's worktree; nothing committed. The brief named `6254cd4` as the base; `46bfec0` differs from it only in plans. Laptop only, no node: every step is about admission and the API. No seed change, no release raise, no node protocol change. The role `reader` is not in release 8's seed, so G1.3 waits for T0 (below).

### Said first, before the code

Written before any code was changed, from the code at `46bfec0`.

**1. Every path by which a write reaches admission, and whether the turn's check covers it.**

| Path | How it reaches admission | Who writes | Covered by the check in the turn |
|---|---|---|---|
| `apply` | `POST /v1/apply` → `Admitter.Apply` → `turn` → `evaluate` | the token's actor | **Yes** |
| `delete` | the CLI sends a changeset of op `delete` to `POST /v1/apply` (`internal/cli/write.go`) | the token's actor | **Yes**, as apply |
| `plan` | `POST /v1/plan` → `Admitter.Plan` → `evaluate` on its own view, outside the queue | the token's actor | **Yes**, on plan's own view; plan proposes nothing |
| `approve` | `POST /v1/approve` → `Admitter.Approve` → `turn` → `evaluate` as the proposer | the approver; the diff is evaluated as the proposer | **Yes**, for the approver; the proposer is checked when it applies |
| `apply --approval` | `POST /v1/apply` with an approval → `Admitter.Apply` → `turn` | the proposer, or its agent | **Yes**, the applier; and the approval's approver, in the same turn |
| `secret set`, `generate`, `stage`, `unset`, `import` | `POST /v1/secret/plan` and `/apply` → `secrets.Service.Set` → `setLocked` → `Admitter.Plan`, then the provider's put, then `Admitter.Apply`, as the token's actor with `SecretSet` | the token's actor | **Yes**: both calls carry the token's principal. The tenant is in the query, so the check at the request sees it |
| `secret roll`, `destroy` | the same routes → `Roll`, `Destroy` → `Admitter.Plan` and `Apply` with `SecretSet` | the token's actor | **Yes** |
| `secret reveal` | `POST /v1/secret/reveal` → `Reveal`: reads the secret object, then the provider's value, then `Admitter.Apply` to record the reveal; the value is returned only on a committed changeset | the token's actor | **Yes**: a refusal in the turn means no value is shown. The value is read from the provider before the turn, and dropped |
| `secret adopt` | `POST /v1/secret/adopt/plan` and `/apply` → `Adopt` → `setLocked` | the token's actor | **Yes** for the write. But `Adopt` reads the earlier sealed file and puts every tenant path in it, and the writers of existing secrets, into its reply before admission is called. **So it stays the root's** (decision G1-c below) |
| `volume replace` | `POST /v1/volume/replace`, an `Admin` route → `Admitter.Plan` and `Apply` as a put that raises `replacements` | the token's actor | **Yes**; the route is the root's |
| A plain apply that raises a volume's `replacements` | `POST /v1/apply` | the volume's writer | **Yes**. `checkReplace` (`volreplace.go`) sees only the store, so the route's check that the node no longer reports the volume is skipped. The root could do this before; now a tenant's admin can too, on a volume it wrote |
| `token add`, `token remove` | edit the token file on the control plane's machine; nothing reaches the API | | Not a write through admission |
| Enrolment | `Admitter.Enrol` → `Apply` as the release's actor | the release | Exempt: the release is not checked against grants (decision 4) |
| `node remove` | an `Admin` route; enrolment, then `RetireNode` → `Apply` as the release | the release | Exempt; the route is the root's |
| A raise: the seed, finalize | committed directly at start (`admission.go`, `release.go`) | the release | Exempt |
| Adopt at a raise | secrets: `secret adopt` above; certificates: `WriteOwn` as the controller; volumes: the node side, recorded through `Decide` | a controller | Exempt |
| Controllers' own writes | `Admitter.Decide` → `run`, with no `evaluate`; it refuses anyone not a controller (`decide.go`) | a controller | Exempt |
| Sessions' writes | `decider.Do` as `controller:sessions` | a controller | Exempt |
| A controller's secret | `secrets.Write`, `WriteOwn` → `Admitter.Apply` as the controller | a controller | Exempt |
| `what-if` | evaluates in memory; writes nothing | | Nothing to check |
| `snapshot`, `restore/live`, `audit`, `test/crash` | `Admin` routes; `restore/live` writes a marker file, not an entry | | Not through admission; the routes are the root's |
| `nextgen debug decide` | calls `Admitter.Apply` in the process with a principal that has no identity | | Fails at `resolve` before and after this slice; no token takes this path |

**2. What a token below the root can do today, and what this slice changes.**

- **Today** (`authz.go`, `Grants.Authorize`): every operation is refused A0101 to a token whose line holds below the root. It reads through `Scope` only: objects, lists, kinds, history, diff, referrers, usage and output, in its tenant and below, never a secret object, with H0101 for "absent" and "not yours".
- **This slice gives** to a token whose line holds on T, while its actor holds `admin` on T or above: plan, apply, delete and approve in T and below; `secret set`, `generate`, `stage`, `unset`, `roll`, `destroy` and `reveal` (its writer only, as today) in T and below.
- **This slice takes away** nothing from a token below the root. It keeps `secret adopt` for `admin` on the root through a root line, which was already everyone who could reach it.
- **Not given in this slice:** `secret show`, `secret list`, changesets, decisions, subscribe, the workload view, explain, what-if, status. They stay the root's until R1 and R2. `Authorize` keeps refusing a read to a token below the root, so those routes are unchanged.
- **The three attack scripts** that rest on "a token below the root is read only":
  - `verify/attack/write-budgets-slice2-attacks.sh`, case `shape-own`: LOU, `admin` on `loop`, applies in `root` and waits for A0101. Under G1, `root` is above LOU's line, so it is still refused A0101.
  - `verify/attack/typed-refs-slice1-scope.sh`, case A1: LOW, `admin` on `root/demo/sub`, plans in `root/demo/sub` and expects nothing outside its scope named. Under G1 the plan is evaluated instead of refused.
  - `verify/attack/stage5-slice1-attacks.sh`, case `kinds-route`: `sub` plans in `demo/sub` and prints a NOTE if refused A0101. Under G1 it may plan there.
  - Each was run on a binary built from `46bfec0` before any change. `write-budgets` (`ONLY=shape-`): `shape-own` prints BROKEN, because its own first step meets P0605 before LOU is reached (`shape-mixed` and `shape-child` print BROKEN for the same reason). That is on the base, not this slice's. `typed-refs`: all HELD, and LOW's plan is refused A0101. `stage5` (`ONLY=kinds-route`): `kinds-route` HELD, `kinds-route-identities` BROKEN (on the base), and the NOTE that `sub` may not plan. What each does after G1 is under Results.

**3. Whether P0401 refuses a delete as it refuses a change.** Read: yes. In `evaluate`, the writer check (`exists && cur.Writer != writer`, P0401) comes before the branch for op `delete`, and a delete always names an object that exists. G1.8 runs it.

**4. Codes.** A0102, A0103, A0104 and A0105 are taken (node remove with a token left, an unreadable token file, a node's session over plain HTTP, node remove while the node is named), and so is P0403 (a secret object written other than by `secret set`). P0404 to P0406 are free in the code and in every plan. This slice needs no new code: every refusal of the grant check is A0101, as the plan says, at the request and in the turn. No code is asked for.

**5. Where the plan could not check a fact this slice rests on.**

- The secret commands: traced in the table above. All of them reach admission with the token's own principal, so the turn's check covers them. `secret adopt` reads across tenants before admission is called, so it is kept for the root.
- That a write can wait in the queue while its grant is retired, and then take its turn: read. Enrolment's changeset is a turn in the fair queue. A write that joined the queue behind it is dispatched inside enrolment's `t.End()` (`fairq.go`), before `tokensNow` calls `endWithout`, and once a turn starts it runs with `context.WithoutCancel` (`admit.go`, `run`). So the window is real, and the turn's check is the one that closes it. G1.6 makes it happen with a hold under the test hooks.
- That a grant below the root waits for its tenant: read in `Enrol`. A line whose tenant does not exist yet is enrolled at the next change of the token file. The script adds each tenant's tokens after the tenant exists, as `referrers.sh` does.
- That a person added again keeps its actor (`AddToken`), and that `token remove --person` removes the person's agents' lines too (`RemoveTokens`): read. So a removed person's agents lose their grants in the same enrolment.

### What was built

- **`internal/authz/roles.go` (new).** The role table, `roleOps`: `admin` allows read, plan, apply and approve. The row for `reader` is written as a comment, for T0 to uncomment. `Within` compares two tenant paths and reads nothing, so it answers the same for a tenant that does not exist. `HeldOn` finds a grant that allows the op on the tenant or above it, and is held on the token's line or above it. `Check` is the one grant check:
  - a node's token is refused everything but its session;
  - `admin` on the root, through a root line, may do anything;
  - the op `Admin` (snapshot, restore, node remove, volume replace, audit, secret adopt, the test hooks) needs that, and nothing less;
  - otherwise the tenant must be the line's or below it, and the actor must hold a role that allows the op on the line's tenant or above it.
  
  Every refusal is A0101. It names the actor, the op, the tenant asked for and the token's line, and nothing of any other tenant.
- **`internal/authz/authz.go`.** `GrantReader` returns each grant with its tenant's path (`GrantsOf`, which replaces `RolesOf`). `Authorize` still refuses a token below the root every op but plan, apply and approve, with the old words and a clause added at their end ("; it writes there through plan, apply, approve and the secret commands but adopt"). `scripts/what-if.sh` matches the old words. Every other request goes to `Check`. `Scope` is unchanged in effect: below the root, the tenants of the grants whose role allows a read.
- **`internal/admission/grants.go` (new).** `GrantsOf` reads an actor's grants on a view. `mayWrite` runs `Check` on the turn's view: controllers and the release are exempt, and a refusal ends "(the grants were read on the view at index I, the one this write is admitted against)". `approverHolds` checks that an approval's approver, or its agent, still holds a role that allows approve on the approval's tenant. Without it the approval "does not count".
- **`internal/admission/admit.go`.** Four calls, three lines each: `mayWrite` in `Plan`, after its view is read; in `Apply`'s turn and in `Approve`'s turn, after the actor is resolved; and `approverHolds` in `Apply`'s turn, after the approval's other checks (P0704). `evaluate.go` is unchanged.
- **`internal/api/server.go`.**
  - The refusal from `Authorize` is now 403. Before, it fell to the generic code.
  - `plan`, `apply` and `approve` run the request check again with the tenant in the body (`writeIn`). The first check, before the body is read, ran on the line's own tenant. So a refused write takes no turn, and "no such tenant" is never told apart from "not yours".
  - `secret adopt` is an `Admin` route (decision G1-c).
  - Under the test hooks, `POST /v1/test/hold` (`?actor=NAME`, `?release=1`) holds one actor's applies after the request check and before the queue. This is the plan's fallback for G1.6. A held write goes on with `context.WithoutCancel`, as a turn already given out does.
  - The 401 help for a request with no token now names the credential file too (`NEXTGEN_CREDENTIAL`, `nextgen token add --out FILE`), as the credential slice asked.
- **`cmd/nextgen/server.go`.** The grant adapter reads a view and calls `admission.GrantsOf`.
- **`scripts/two-tenants.d/10-grants.sh` (new).** S1's frame was on main before this file was written, so it is written to the frame. It claims `writes.own`, `writes.other`, `writes.tenant`, `cp.tenants` and `writes.secrets`. It also runs alone, with its own store and no node, which is how the pre-check runs it. It adds three people of its own on a (ada, amy, abe) and touches no other file's token.

**Differences from the plan.**
- G1.3 is left out, and so is the role `reader`: T0 adds it to the seed.
- The plan has `admit.go` and "a new file" for admission. `evaluate.go` needed nothing, because the check runs once per turn, before `evaluate`.
- The plan names no hold route. It names its fallback ("a hold point before the turn's check, under the test hooks"), and the hold sits in the API, so that the request check has already passed.
- The plan's slice text says the grant must be on the tenant "and below it". Built: on the line's tenant or above it (G1-a).

### Results

Every command was run from `experiments/first-build`, on the laptop, with a binary of this tree.

- `scripts/two-tenants.d/10-grants.sh` (alone): exit 0, "10-grants.sh alone: 8 of 8 passed (G1.3 waits for slice T0)". Its lines:
  - `PASS G1.1 a's admin plans and applies a workload in a, reads it, and deletes it`
  - `PASS G1.2 a's admin is refused A0101 for plan, apply, approve and delete in b, and the refusal names no object of b`
  - `PASS G1.4 a's admin is refused a change to a's own tenant object, and a tenant beside a under the root`
  - `PASS G1.5 a's admin declares a child tenant under a and applies into it`
  - `PASS G1.6 a write held in the queue while its token's line is removed is refused in its turn, and the store's index does not move`
  - `PASS G1.7 an approval a's admin proposed cannot be applied after the line is removed, and one it gave no longer counts`
  - `PASS G1.8 the root creates a workload in a; a's admin sees the root named in history; the root is refused a change to a workload a's admin wrote (P0401)`
  - `PASS G1.9 a's admin sets a secret in a and reveals it; b's admin gets H0101 for the same name`
- `scripts/two-tenants.sh` from main (S1's frame and `05-today.sh`) with this file beside it, on this tree's binary: exit 0, "writes in a are made with a's own token", every S1 line still PASS, and "two tenants: 17 shown, 12 gaps, 11 listed, of 40 rows". At S1 it was 12 shown, so the five rows above moved from gap to shown. This run was on the build just before the last three edits: the adopt line in G1.9, the clause "but adopt", and the 401 help.
- **The break.** The check in `Apply`'s turn (`mayWrite`, three lines) was removed in a copy given to `go build -overlay`, so the tree was never edited. The file then failed at G1.6: "the held apply exited 0, want 2: committed at index 1.18". ada's write, held while her only line was removed, committed with no grant behind it. With the check restored, which is the tree as it is, it passes.
- **The three attack scripts** on this binary, each with exit 0 (they ran before the instruction to stop at naming them):
  - `write-budgets-slice2-attacks.sh` (`ONLY=shape-`): the same lines as on the base. `shape-own`, `shape-mixed` and `shape-child` are BROKEN on P0605 before any token below the root is reached.
  - `typed-refs-slice1-scope.sh`: all HELD. LOW's plan is now evaluated ("plan for root/demo/sub"), and still names nothing outside its scope. A3, LOW's delete in `root/demo`, is refused A0101 by the line ("acts in root/demo/sub and the tenants below it only").
  - `stage5-slice1-attacks.sh` (`ONLY=kinds-route`): `kinds-route` HELD and `kinds-route-identities` BROKEN, as on the base. The NOTE "may not plan or apply" is no longer printed, because the plan is admitted.
- The scripts that make a token below the root, run on this binary: `referrers.sh`, `stage3.sh`, `write-budgets.sh`, `what-if.sh` and `logs.sh fake` each exit 0 with every PASS.
- `gofmt -l cmd internal` prints nothing. `scripts/precheck.sh scripts/two-tenants.d/10-grants.sh`, with `NEXTGEN` unset and on the final tree: build, vet, imports, `stage1.sh` twice and `10-grants` passed, "PRECHECK PASS (logs removed)".

### Decisions, each new: for the owner to overturn

- **G1-a (design).** A token's reach is its line. It writes in its line's tenant and below, while its actor holds a role that allows the write on the line's tenant or above it. A grant held only below the line does not count. Reads are as they were: the grant must be on the line's tenant exactly.
- **G1-b (design).** An approval's proposer is checked when it applies, as the applying actor through its own token. It is not checked at approve. The approver is checked at approve, and its grant again at apply.
- **G1-c (design).** `secret adopt` stays the root's, because its reply names every tenant in the earlier store and the writers of existing secrets, before admission runs.
- **G1-d (code).** The check at the request runs twice for a write whose tenant is in its body: before the body is read, on the line's tenant, then on the body's.
- **G1-e (code).** The test hold sits in the API, after the check at the request and before the queue.
- **G1-f (design).** A reveal outside the token's line is refused A0101 before anything is read, with the same answer whether or not the secret exists. `get secret` outside the scope answers H0101, as every read does.
- **G1-g (design).** Every refusal of the grant check is A0101. The one made in the turn says which view's index it read.
- **G1-h (design).** A tenant's admin may raise `replacements` on a volume it wrote, with a plain apply. The root already could. The route's check that the node no longer reports the volume is skipped by that path, as it was for the root.

### Found, not fixed (not this slice's files)

- **R0203 names the other tenant's route to a tenant's admin.** It is in `internal/admission/routes.go` (`routedBy`). The frame's run shows it: "from a: s1-b.d.example.com is refused R0203, naming root/b/s1-web". Before this slice, a token below the root could not plan, so only the root saw it. Now a's own token learns a tenant path and an object name of b that `get` would answer H0101 for. A fix that needs no seed change: when the other route is outside the writer's line, pass `other` as "a route in another tenant". G3 (names given to a tenant) is the slice that touches route admission.
- **R0201 lists the root's domain names** (`domains`) to a tenant's admin who names a host under no domain. These are objects of the root, which that token cannot read. This is inference from the code. It was not run.
- The CLI's help for `token add --tenant` still says "Below the root the token is read only" (`internal/cli/cli.go`), and the command prints ", read only, below the root". Both are in C1's package.

### Limits and what was not verified

- Not shown by any script: the check in `Plan`'s view and in `Approve`'s turn. Every script case is refused at the request first, and the hold holds applies only.
- Not run: G1.3, until T0. The six `--role admin --tenant` lines in `logs.sh`, `what-if.sh`, `stage3.sh`, `referrers.sh` and `write-budgets.sh` stay admin until then, so those tokens can now write. Those scripts still pass.
- Not checked: a removed person's objects can still be changed only by that person, who no longer exists ("Listed, not closed" above).
- Not checked: whether a tenant's admin can reach anything through `volume` or `node` routes. They are `Admin` routes, refused at the request.
- Not run: the other scripts in `scripts/`; the pre-check runs `stage1.sh`.
- No property test, no fuzzing, no machine.

### For the ADRs and CONTEXT.md

- ADR 0027: "A write is authorized inside its admission turn, on the view the turn admits it against, so a removed grant ends every write whose turn comes after the removal's; the check at the request only saves a refused write its turn."
- The ADR on identity and grants: "A token's line bounds it: it writes in its line's tenant and below while its actor holds admin on that tenant or above, and reads there while its actor holds admin on that tenant exactly. Admin on the root through a root line is the cluster's own; secret adopt, snapshot, restore, node remove, volume replace and audit need it."
- CONTEXT.md, Grant: "A role held on a tenant holds in the tenants below it. What a role allows is fixed by the release (admin: read, plan, apply, approve)."

**Invariant shown:** no changeset is admitted for an actor that holds no grant allowing it on the turn's view (G1.6, G1.7, and the break).

**Feature-table sentence:** "Two tenants: a tenant's own token plans, applies, deletes, approves and sets and reveals secrets in its tenant and below, is refused A0101 everywhere else, and a removed line ends its writes in their turn (G1, `scripts/two-tenants.d/10-grants.sh`); a reader waits for T0."

## Build log: N1, two tenants on one real node

Built on `aec3aea`, release 8, node protocol 12. One builder, in its own worktree; nothing committed. No Go change, no seed change, no release raise. Narrowed during the build by the owner ("don't over test, we are going to rewrite this anyway"): the five PASS lines with their positive controls, and two quick looks measured once and printed as LISTED lines. The image cache's timing, DNS inside a sandbox, and filling the node's disk or memory were dropped and not run.

### What was built

- **`scripts/two-tenants.d/70-node.sh`**, one file under the S1 frame. Its header claims four rows: `net.packet=N1.1 net.outside=N1.2 node.files=N1.3 node.volumes=N1.3`.
  - With `TWO_TENANTS_SSH` unset it says why and exits 2, so the frame prints those rows as GAP and passes. `TWO_TENANTS_SSH` holds the command that runs a shell on a test machine, the same form as `MEASURE_SSH`; no address or user is in the file.
  - With it set, on the laptop: it builds the Linux binary (or takes `TWO_TENANTS_LINUX_BIN`), copies it and itself to `/var/tmp/nextgen-two-tenants`, refusing if that folder exists, and runs itself there as root with `TWO_TENANTS_INSIDE=1`. The machine's PASS and LISTED lines go through the frame's `pass` and `listed`, so the frame counts them; every other line is indented. The folder is removed after a pass and kept after a failure.
  - On the machine: a server, an agent with a volume group, and the gateway as nobody on 8443 and 8088 with a test certificate for `*.n1.test`. The volume group is `TWO_TENANTS_VG` if given, else one on a loop device over a 512 MiB sparse file. The node's token goes to the agent in `NEXTGEN_TOKEN`, so no token is on any command line of this file. It refuses on a machine marked live or where a nextgen server, agent or gateway runs, and puts the link, the cgroup, `/run/nextgen` and the logical volumes back as it found them.
  - In each of a and b, written by the tenant's person through the person's root line (release 8): a secret, a volume, `n1-web` (the same name in both) serving a page with busybox httpd and logging each request's path and peer, with the secret as a file, the volume mounted and one declared file; `n1-peer`, which calls `n1-web`; `n1-out`, whose `outside` names the other tenant's instance address; a route for `n1-X.n1.test`. The secret, the file, the volume and the page each hold a marker unique to the run.
  - A cross-tenant attempt that gets through prints `FINDING` with the command and what arrived; the step prints no PASS, the run goes on, and the file exits 1 at the end. A positive control that fails stops the run.
- **The steps, each from both sides:**
  - N1.3, run first, before any send: a search, as root in each sandbox with `CAP_DAC_OVERRIDE` and `CAP_DAC_READ_SEARCH`, of every file outside `/proc`, `/sys` and `/dev`, and every process's environment and command line, for all eight markers. The markers go in reversed and are turned round into a file under `/dev/shm`, which the search prunes, so the search's own command line holds none. Positive control: each tenant's `n1-web` finds all four of its own. Also printed: the execution folder, its files folder, the volumes folder and the secrets ramfs on the node, each 0700 and root's.
  - N1.1: from `n1-peer`, which holds a call to its own tenant's `n1-web` on the same port, a GET to the other tenant's `n1-web` by IPv6 and by IPv4; the other's log must not hold the path. Positive control: the same GET by the call, to the tenant's own `n1-web`, is logged with the peer's address, and the body is its own page.
  - N1.2: `outside` naming the other's IPv6 instance address is refused at plan (P0104, "IPv6 destinations are not built"). Naming its IPv4 address is admitted, and the GET arrives nowhere. Positive control: the same `outside` list opens TCP to the machine's DNS server on 53.
  - N1.4: `logs workload` of the other's `n1-web` with a tenant's token gives the same bytes as a missing workload (H0101); its own is read.
  - N1.5: each route through the one gateway answers with its own tenant's page and marker; the two `n1-web` are two instances.
  - Two looks, printed as `LISTED node.services` and `LISTED node.view`: from inside each tenant's `n1-peer`, every TCP port the machine listens on, at the node's IPv4 address, nextgen0's IPv6 address and the pool's first address, and the API's and gateway's ports on 127.0.0.1; and inside each `n1-web`, `ps`, `/proc/*/cmdline`, `ip addr`, routes, neighbours, `/proc/net/*`, `/sys/class/net`, `/etc/hosts`, the hostname and the mounts, searched for the other tenant's addresses and instance identity.

### Files

- `experiments/first-build/scripts/two-tenants.d/70-node.sh` (new).
- This build log.

Not touched: any Go file, the frame, `05-today.sh`, any other script, `verify/`, `docs/`.

### Differences from the plan, and why

1. **The node steps do not use the frame's server.** The frame's server and fake node are on the laptop; the file starts its own server, agent and gateway on the machine, with tenants a and b made the same way. The frame's helpers count its lines.
2. **N1.4 and N1.5 claim no row.** Their rows (`reads.output`, `names.object`) are S1's, and a row is claimed once. They print PASS lines all the same.
3. **The two looks print under ids that are not rows of the table** (`node.services`, `node.view`), so the table's counts do not change.
4. **N1.2's positive control** is the machine's DNS server, found with `resolvectl dns`, on TCP 53. Without one it says so and runs no positive control.
5. **No UDP was sent.** Calls are TCP, so a UDP send has no positive control; the owner narrowed the slice before it was added.

### Results

From `experiments/first-build`, on the laptop, base `aec3aea`, against a test VM (Ubuntu 24.04, amd64, 2 CPUs, 3 GiB) made a node with `scripts/stage4-vm.sh install` (copied to the machine and run there as root: runsc release-20261130.0, skopeo, umoci, busybox 1.37 and 1.36 in the shared cache).

- `TWO_TENANTS_SSH="<ssh command>" TWO_TENANTS_FILES=70 bash scripts/two-tenants.sh`: exit 0, "4 shown, 25 gaps, 11 listed, of 40 rows". The lines, word for word:
  - `PASS N1.3 inside b's instance no path shows a's files, secrets or volume, and inside a's none of b's: a search of every file, environment and command line in each tenant's two sandboxes, as root there, finds only its own tenant's markers, and each tenant's n1-web finds all four of its own (secret, declared file, volume, page)`
  - `PASS N1.1 an instance of b sends to an instance of a by address and nothing arrives; the same inside a with the call declared arrives (and from a to b, both ways: by IPv6 and IPv4, from an instance that holds a call to its own tenant's workload on the same port)`
  - `PASS N1.2 b's outside naming a's instance address is refused or carries nothing (IPv6: refused at plan; IPv4: admitted, and the send arrives nowhere while the same list opens TCP to the machine's DNS server), and the same from a to b`
  - `PASS N1.4 b's token is refused a's output, and a's is read (H0101, the same as for a missing workload; and the same from a's token for b's), on a real node`
  - `PASS N1.5 a and b each run a workload of the same name, and each route answers with its own (n1-web in both, two instances; each route's page carries its own tenant's marker through the one gateway)`
  - `LISTED node.services`: 44 attempts from inside a's and b's instances, at ports 22, 53, 8088, 8443 and the API's two, reached none. From the node itself, 22 at its IPv4 and nextgen0 addresses, and 22 and 53 at the pool's first address, open. The API and the gateway listen on 127.0.0.1, and a sandbox's loopback is its own.
  - `LISTED node.view`: inside b's `n1-web`, `ps` shows 2 processes, all its own, and the interfaces `eth0` and `lo`; nothing names a's instance addresses or identity; the same from a for b; each view shows its own address. The node's own view, to root, shows every tenant's sandboxes and veths.
- Each cross-tenant GET timed out (`wget: download timed out`), in both directions, by IPv6 and IPv4, and from `n1-out` by IPv4.
- `TWO_TENANTS_FILES=70 bash scripts/two-tenants.sh` without `TWO_TENANTS_SSH`: "70-node.sh: TWO_TENANTS_SSH is not set: no test machine, so the node steps (N1.1 to N1.5) are not run here", "70-node.sh did not run here", the four rows GAP "Closed by N1", exit 0.
- `env -u NEXTGEN bash scripts/precheck.sh scripts/two-tenants.sh`: stage1 52 s, stage1-symlink 54 s, two-tenants 42 s, `PRECHECK PASS (logs removed)`. A first precheck, run while a node run used the laptop, failed in S1's step S1.6: "the store's index moved from 42 to 43 over the refused applies". Run again alone, it passed. That step is S1's and this slice did not touch it; it may be a controller's write in the window. Not looked into.
- `gofmt -l cmd internal`: nothing.

### Two runs that found the script's own faults, not the product's

- The first run reported eight "findings" in N1.3: each tenant's secret and volume markers seemed to be inside the other's sandboxes. They came from the search's own command line, which held all eight markers and which `/proc/*/cmdline` showed. Hence the reversed markers. Lesson: a search for a secret through `/proc` must not carry the secret on its own command line.
- The second run stopped on N1.3's positive control: root in the sandbox could not read the tenant's own secret, a 0400 file of the workload's user, without `CAP_DAC_OVERRIDE`. With it the search reads everything root there can.

### Each step broken once

- **N1.1 and N1.2, one break:** `internal/agent/netns/rules.go` with `iifname "ngh*" oifname "ngh*" accept` added before the forward chain's drop, built with `go build -overlay`, run with `TWO_TENANTS_LINUX_BIN=<broken binary>`. Both steps printed FINDING with no PASS, and the run failed "70-node.sh exited 1". Among them: "b's n1-web received a request from a's n1-peer, which declares no call to it", the same from b, and "a's n1-out, whose outside names <b's IPv4>:8080, reached b's n1-web", the same from b. N1.3, N1.4 and N1.5 passed in that run.
- **N1.3 and N1.1 have positive controls,** as the brief asks: each tenant's own sandbox shows its four markers, and the call inside a tenant arrives.
- **N1.4, N1.5 and the looks were not broken here.** N1.4's guard is S1.2's, broken there on fake nodes; N1.5's would need a gateway that mixes routes. Not done, on the owner's narrowing.

### Limits

- One machine, one run of each kind. The node addresses tried are the machine's IPv4 address, nextgen0's IPv6 address and the pool's first address; the hypervisor's network and other machines were not.
- No UDP and no ICMP between tenants. A sandbox has no raw socket (its three capabilities), so source spoofing was not tried; the prerouting rule that pins a veth's source address was read, not attacked.
- The search finds a marker only as written; a value in another encoding would be missed. The node side (execution folders, the ramfs, volume mounts) was checked by mode only; nothing tried to escape gVisor.
- Writes in a and b are the person's root line, as everywhere at release 8.
- The volume group was the loop device. The VM's second disk (20 GiB) arrived empty: `wipefs -n` printed nothing, `blkid` found no signature, and its first MiB was zeros. It was not used.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (code). The node file runs its own server, agent and gateway on the machine** and hands its lines to the frame, in place of the frame's server with a real agent dialling the laptop.
2. **New: for the owner to overturn (code). A leak is a FINDING that stops no other step,** and the file exits 1 at the end, so the run fails.
3. **New: for the owner to overturn (code). The two looks print under ids that are not rows.**
4. **New: for the owner to overturn (code). The default volume group is a loop device;** `TWO_TENANTS_VG` names a real one.

No diagnosis code was needed.

### What this means for the ADRs and `CONTEXT.md`

Nothing changes in a decision. For a documents pass, the consequences of the ADR on the network between instances may say, from N1:

> On one node, two tenants' instances do not reach each other by address, by IPv6 or IPv4, even from an instance that holds a call to its own tenant's workload on the same port; a declared call inside a tenant does reach. `outside` cannot name an instance's IPv6 address, and naming its IPv4 address carries nothing. Inside a sandbox, a search as root finds none of another tenant's secret, declared files, volume or page, and the sandbox's processes, interfaces, routes and sockets name nothing of the other tenant. An instance reaches none of the node's own TCP services.

A finding for an open item, not a decision: admission admits an `outside` prefix inside a node's instance pool (10.89.0.0/24 by default), because it does not know the pools; the node's rules carry nothing to it. Plan could refuse it, as it refuses link-local.

`CONTEXT.md`: no new term.

### The invariants the steps prove

1. **Between tenants on one node, a packet passes only by a declared call,** and a call is written only inside a tenant (N1.1, with S1). Broken by an accept between veths, N1.1 fails.
2. **`outside` never reaches another instance** (N1.2). Broken the same way, N1.2 fails.
3. **Nothing of one tenant's execution is readable inside another's sandbox,** files, secrets, volume and process data included, while its own is (N1.3).
4. **"Not yours" and "absent" are the same bytes for output on a real node** (N1.4).
5. **One name in two tenants is two instances behind two routes** (N1.5).

### The feature-table sentence

`docs/design.md`'s row for tenants, added to S1's: "On one real node, two tenants' instances do not reach each other without a declared call, `outside` does not reach an instance, and neither sandbox shows the other's files, secrets or volume (shown on a test machine)."

### Not run

- The image cache's timing, DNS inside a sandbox, filling the node's disk or memory, CPU (N2), process counts: dropped on the owner's narrowing, or not this slice's.
- A break of N1.4, N1.5 and the two looks.
- `05-today.sh` and `70-node.sh` in one run against the machine: each was run separately.
- The file on `main` after `tenC1` (the credential file, `--token` refused): it was built and run on `aec3aea` only.

## Build log: C2, expiry, `token list`, remove one line (and G1.3, the reader)

Built on `964d386`, release 10, node protocol 14, in one builder's worktree; nothing committed. Laptop only, fake nodes. No seed change, no release raise, no node protocol change, no new controller and no diagnosis code: an expired token is refused A0100, the code of a token the file does not hold.

### What was built

- **A line carries `expires`** (`internal/authz/authz.go`). `token add` for a person or an agent writes it: 90 days unless `--expires` says otherwise (`3s`, `90m`, `12h`, `30d`, or `never`, which must be typed and writes no field). A node's token takes no `--expires`, and a node line that carries one is refused at load. A line with no `expires`, as every line before this slice, never expires.
- **When a line has expired:**
  - **At the next request** the token is refused in the authorization hook (`Grants.Authorize`), before anything else: `error[A0100] the token's line for ACTOR expired at TIME, so the token is refused, and what was open with it has ended`, with help that names `token list`, `token add` and `token remove --hash`. `Scope` gives it nothing, so no scoped read gets through either.
  - **Within a second** what was open with it ends. An expiry counts as a change of the token file (`Tokens.Changed`), so the server's once-a-second watch enrols again and runs `endWithout`, which ends every open request whose token the file no longer `Has`; an expired line is not had.
  - **At that enrolment** the line's roles are taken away: `Lines()` gives an expired line with no roles, so its grants are deleted. **Its actor stays live.** So a new token for the same person is the same actor and writer, and nothing it wrote is stranded.
- **`token list --file F`** prints, for each line, the first eight hex digits of the token's SHA-256, the type, the actor (`person via agent` for an agent), the tenant, the roles, when it was added and when it expires (to the millisecond, UTC; `never`; ` (expired)` once past). The file holds no token and the list prints no whole hash. It reads the file whatever its mode.
- **`token remove --file F --hash PREFIX`** removes the one line whose hash starts so: at least eight hex digits, exactly one match, or nothing is removed. The actor's other lines stay. With none left, enrolment retires the actor, as after `--person`.
- **`install.sh`**, one line: the owner's token on a first install is made with `--expires never`. The line runs only when `/etc/nextgen/tokens` does not exist, so a machine already installed, the standing install included, is not touched by it.
- **The reader, end to end.** Release 10's `reader` row (`roles.go`) was already in force. No code was needed: `token add --role reader --tenant a` enrols, the token reads a (objects, history, output), and `Check` refuses it every write. The help of `--role` and the message of `token add` no longer say that a token below the root reads and writes.
- **`scripts/two-tenants.d/55-tokens.sh`** (new): C2.1 to C2.5 and G1.3. It runs under the frame and alone (its own store and one fake node). It claims no row of the table. It adds people of its own (cid, pia, rae, old8) with lines on a, or on the root for old8.

### Files

- Changed: `internal/authz/authz.go`, `internal/cli/cli.go`, `scripts/home-trial/install.sh` (one line).
- New: `scripts/two-tenants.d/55-tokens.sh`.
- Not changed: `internal/authz/roles.go`, the server, admission, the seed.

### Differences from the plan, and why

1. **The file is `55-tokens.sh`, not `51-expiry.sh`:** the task named it so. It carries G1.3 as well, which waited for the role.
2. **An expired line keeps its actor.** Decision 5 says the grant goes; it does not say the actor goes. A removed line still retires the actor.
3. **The refusal is A0100 with HTTP 403.** It comes from the hook, whose refusals the API answers 403; no line of `internal/api` was changed.

### Results

From `experiments/first-build`, on the laptop (macOS, arm64), with this tree's binary:

- `NEXTGEN=<this tree's binary> scripts/two-tenants.d/55-tokens.sh`, alone: "55-tokens.sh alone: 6 of 6 passed":
  ```text
PASS C2.1 a token made with --expires 3s works, then is refused with the time it expired
PASS C2.2 a follow of output opened with it ends within two seconds of the expiry
PASS C2.3 token list shows actor, tenant, role, added and expires, and no token
PASS C2.4 token remove --hash removes one of a person's two lines; the other still works
PASS C2.5 a token file from release 8, with no expires, still loads
PASS G1.3 a's reader reads a and is refused every write and every secret command
  ```
  Measured once in each of two runs: the follow ended at most 799 ms and 830 ms after the expiry (bound 2000 ms). G1.3 tried 15 commands (plan, apply, approve, delete; secret set, set --stage, generate, import, unset, roll, destroy, adopt, show, list, reveal): each A0101, the store's index unmoved.
- `NEXTGEN=<this tree's binary> bash scripts/two-tenants.sh` (every file): exit 0, the six lines above, every other file's PASS lines as before, and "two tenants: 17 shown, 12 gaps, 11 listed, of 40 rows" (C2 claims no row).
- `scripts/what-if.sh` on this binary: 23 of 23 passed.
- `scripts/precheck.sh scripts/two-tenants.d/55-tokens.sh`, `NEXTGEN` unset: build, vet, imports, stage1 71 s, stage1-symlink 62 s, 55-tokens, `PRECHECK PASS (logs removed)`. `gofmt -l cmd internal` prints nothing.

### The break

`Principal.ExpiredBy` made to return false, in a copy given to `go build -overlay`, so the tree was never edited. The file then failed: `FAIL in step "C2.1 and C2.2 ...": cid's follow still open 15 s after token add`. The expired token's follow ran on. With the tree as it is, it passes.

### Decisions, each new: for the owner to overturn

- **C2-a (design).** An expired line keeps its actor live and loses its roles; a removed line retires the actor. A person who renews a token after it expired keeps writership of what they wrote.
- **C2-b (code).** The expiry refusal is made in the authorization hook. `Tokens.Find`, which only the API calls and always follows with `Authorize`, now finds an expired line, with its `Expires`, so that the refusal can say when. `Tokens.Principal` and `Has` stay closed to it.
- **C2-c (code).** A passed expiry counts as a change of the token file, so the existing once-a-second watch enrols again and ends open requests. No change to the server.
- **C2-d (design).** `--expires` takes `Ns`, `Nm`, `Nh`, `Nd` (whole days), any Go duration, or `never`; zero and negative are refused. A node's token refuses `--expires`, and a node line with `expires` makes the file not read.
- **C2-e (design).** `token remove --hash` needs at least eight hex digits and exactly one match.
- **C2-f (design).** A line whose `expires` does not parse makes the whole file not read, as any malformed line does: the tokens in force stay, and new requests get A0103.
- **C2-g (code).** `token list` reads a file of any mode and prints eight hex digits of each hash.

### Limits

- **The control plane's wall clock decides,** as decision 9 says: a clock set back revives a line until the line is removed.
- **A write already waiting in the queue** when its line expires is refused in its turn once enrolment has taken the grant away, within about a second. `Check` in the turn does not look at the expiry itself.
- **A follow ended by an expiry exits 0** and prints no line saying why; the refusal at the next request does. A removed line ends one the same way.
- **The credential file carries no `expires`** (decision 7 asks for it, for the reader's benefit): its struct is in `internal/cli/credential.go`, not this slice's file.

### Lines outside this slice's files, for whoever holds them

- `cmd/nextgen/main.go` line 45, the usage of `token`: it should name `token list --file F`, `--expires D`, `--hash PREFIX` and the role `reader`.
- `internal/cli/credential.go`, `Credential`: an `expires` field, written by `token add --out`.
- `cmd/nextgen/restore.go`: a restore says every line of the restored file "works again", expired lines included; and line 663's comment "read only, below the root" is out of date since G1.
- **Found, not this slice's:** `scripts/stage3.sh` line 612 expects 23 kinds in step 1, and release 10 lists 26, so `stage3.sh` fails there on this tree. This slice changes no kind.

### Not verified

- Linux; the real install (`install.sh` was not run); an agent's token expiring (the code is the person's); a subscription ended by an expiry (the same `endWithout` as the follow); a write held in the queue across an expiry; a restore of a file with expired lines; the clock set back.
- Each sub-step was not broken on its own: one break, of the main claim.

### For the ADRs and `CONTEXT.md`

- The ADR on identity and grants: "A person's or agent's token line expires, 90 days after it is made unless set otherwise; `never` must be asked for, and a node's line never expires. From its expiry the token is refused with the time it expired, what was open with it ends within a second, and its grants go; its actor stays, so a new token for the same person is the same writer."
- `CONTEXT.md`, Grant: "A grant goes when no token line of its actor carries it: the line was removed (the actor is retired) or it expired (the actor stays)."

### The invariants the steps prove

1. **No request is answered for a token whose line has expired,** and nothing opened with it stays open more than two seconds past the expiry (C2.1, C2.2). Broken, C2.2 fails.
2. **Removing one line ends that token only;** the actor's other tokens keep working (C2.4).
3. **A reader writes nothing:** every write and secret command is refused, and the index does not move (G1.3).

### The feature-table sentence

Added to the row for tenants: "A person's or agent's token expires (90 days by default, `never` only when asked); `token list` shows each line without its token, and `token remove --hash` ends one; a `reader` token reads its tenant and writes nothing."
## Build log: R1 and R2

Built on `964d386`, release 10, node protocol 14, in one builder's worktree; nothing committed. Laptop only, fake nodes. No seed change, no new or changed controller declaration, no release raise, no pin moved, no protocol change, no diagnosis code allocated.

### What was built

- **`internal/api/scope.go` (new).** Helpers for a read by a token whose line holds below the root. `tenantIn` gives H0101 whether the tenant does not exist or is not the token's. `objectIn` adds the kind (never `secret`) and the object, with the same answer. `readsTenant` opens its own view for routes that read none. `scoped` and `mayShow`.
- **`internal/api/server.go`.** These routes now check a read's scope (`authAs(authz.Read, true, …)`): changesets, decisions, subscribe, what-if, view, explain, secret show and secret list. Reads by the root are unchanged.
  - Changesets: of the token's tenant, else H0101.
  - Decisions: a token below the root that names no tenant gets its line's tenant. A tenant or a target outside its scope gets H0101. A decision whose cause is a change to an object the token may not read, such as the node's session in the root, says "a change at I to an object this token may not read". Its trigger keeps the index and loses the row.
  - Subscribe: each change is checked in a view of its own. A change outside the token's tenants, or to a secret, is not sent, and nothing says so. A failed check ends the stream. One actor holds at most four subscriptions, through all its tokens, root included. A fifth is answered 429 at once: "carol holds 4 subscriptions open, the most one actor may: end one before opening another".
- **`internal/api/nodes.go`.**
  - View: `objectIn`.
  - Explain by identity or name: the object's tenant.
  - Explain by changeset: the changeset's tenant.
  - Explain by request: the token's own actor only, then the changeset's tenant.
  - A secret in an explained changeset is named by kind and name, and its story is left out, because a token below the root reads no secret object.
- **`internal/api/secrets.go`.** For a token below the root, `secret show` and `secret list` first get H0101 outside its tenants, then need the role admin, which is checked as the op apply: "error[A0101] carol may not read the secrets of root/a: secret show and secret list need the role admin there or above it".
- **`internal/api/whatif.go` and `internal/controllers/whatif.go`.** A `WhatIfScope` goes to `WhatIf` and `WhatIfVolume`; it is nil for the root.
  - An object of another tenant is skipped before evaluation, so it reaches no list, no count and no line.
  - Volumes are filtered by owner, and so are a gateway's routes. A gateway that carries none of the token's routes is left out.
  - A node that does not exist is refused without the list of nodes.
  - A what-if about a volume of another tenant gets H0101.
  - The bound's refusal gives no count.
  - The first limit line says: "answers about tenants other than root/a and those below it are not shown, and nothing here says whether there are any".
- **`internal/view/explain.go`.**
  - `CauseIn`: `Cause` with a predicate that withholds an unreadable row.
  - A workload's story gains `secrets`, one line for each secret it uses, with names and version numbers only: "secret r1-key: runs version 1; version 2 is staged and waits for `nextgen secret roll r1-key` to move it". A version held by a reference, and a secret that is gone, each say so.
- **`scripts/two-tenants.d/60-reads.sh` (new), R1.** It claims `reads.explain`. It runs under the frame or alone: alone, it starts the frame with itself only.
- **`scripts/two-tenants.d/65-lists.sh` (new), R2.** It claims `reads.changesets`, `reads.secrets` and `cp.subscribe`, and runs the same two ways.

**Differences from the plan.**
- R2's file is `65-lists.sh`, not `61-reads.sh`, as the brief's note named it.
- R1.5: a workload cannot wait on a secret that does not exist, because admission refuses it (P0501). Nothing in the instances controller waits on a secret either. So "waits on a secret" is shown as a staged version that waits for `secret roll`. explain had no line about secrets before, so the `secrets` lines were added for this step.
- The plan's fallback for a line of an explanation that names another tenant's object ("an object this token may not read") is used in decisions' causes. It is not used in the controller section of an explanation, which is `controllers/explain.go`, not this slice's file (below).

### Results

Every command was run from `experiments/first-build` on a binary of this tree.

- `NEXTGEN=<binary> TWO_TENANTS_FILES="60 65" scripts/two-tenants.sh`: exit 0.
  - `PASS R1.1 a's reader explains a's workload and its changeset`
  - `PASS R1.2 the same for b's gives H0101, by name, by identity and by changeset`
  - `PASS R1.3 a's what-if for the node lists a's instances and none of b's; b's names appear nowhere in the answer`
  - `PASS R1.4 the root's what-if lists both`
  - `PASS R1.5 a's explain of a workload that waits on a secret names the secret and no value`
  - `PASS R2.1 a's reader lists a's changesets and decisions and reads a workload's view`
  - `PASS R2.2 each of those for b gives H0101 or an empty list, the same as for a tenant that does not exist`
  - `PASS R2.3 a's subscription sees a's entries and none of b's while b applies`
  - `PASS R2.4 a fifth subscription by one actor is refused`
  - `PASS R2.5 a's admin lists a's secrets; a's reader and b's admin do not`
  - `PASS R2.6 a search of every answer given to b's token finds no name, identity or output byte of a`
- `NEXTGEN=<binary> scripts/two-tenants.sh`, every file: exit 0, every S1, G1, C1 and credential line still PASS, and "two tenants: 21 shown, 8 gaps, 11 listed, of 40 rows". The four rows above moved from gap to shown. In that run a's what-if counted 21 objects and the root's 63.
- R2.2 gives H0101 in every case, never an empty list. For a's reader and a's admin, b's changesets, b's decisions (by tenant, by workload and by identity), b's workload's view and a subscription to b each give the same bytes as for a tenant that does not exist. b's admin gets the same for a's.
- R2.6 searched 21 answers given to b's token (116,139 bytes, b's subscription included) for a's names, `root/a`, alice, carol, a's identities, a's changeset, `started r2-alpha` and the secret's value. None was found.
- `env -u NEXTGEN scripts/precheck.sh scripts/two-tenants.sh`: build, vet, imports, `stage1` twice and the whole two-tenants script passed, "PRECHECK PASS (logs removed)". `gofmt -l cmd internal` prints nothing.

### Each step broken once

Each break was a copy given to `go build -overlay`. The tree was never edited, and the tree as it is passes.

| Break | Fails at |
|---|---|
| **The main claim:** what-if evaluates every tenant's objects (the scope's skip in `evaluateAll` removed) | R1.3: "a's what-if holds "r1-bravo"" |
| explain by changeset does not check the changeset's tenant | R1.2: b's changeset explained to a |
| no `secrets` lines in a workload's story | R1.5 |
| a secret's story kept in an explained changeset | R1.5: "holds "applied"" |
| changesets read the tenant without the scope | R2.2: a's reader lists b's changesets |
| subscribe sends a change of any tenant | R2.3: a's subscription holds `r2-bravo` |
| no cap on subscriptions | R2.4: the fifth was not refused |
| secret list does not check for admin | R2.5: a's reader lists a's secrets |

Not broken: the withheld cause in decisions, which no step reaches with a name of the other tenant; the filtering of what-if's volumes and gateways; explain by request.

### Decisions, each new: for the owner to overturn

- **R-a (design).** A decision whose cause is a change to an object the token may not read keeps its index and says "an object this token may not read". The node's session in the root is such an object.
- **R-b (design).** For a token below the root, a what-if leaves out the volumes and gateway routes of other tenants. It also leaves out a gateway that carries none of the token's routes. A node it names that does not exist is refused without the cluster's list of nodes.
- **R-c (design).** `secret show` and `secret list` need admin, checked as the op apply, which only admin allows. A reader of the tenant gets A0101, and a token of another tenant gets H0101 first.
- **R-d (design).** A token below the root that names no tenant to `decisions` gets its line's tenant only, not the tenants below it.
- **R-e (design).** A token below the root is sent no change to a secret object by subscribe.
- **R-f (code).** The cap of four subscriptions counts every actor, the root's owner included, across all its tokens.
- **R-g (code).** The fifth subscription is answered 429 with no diagnosis code. Should it have one? A code is asked for here, not allocated.
- **R-h (code).** A subscription whose check cannot be read ends, rather than sending the change unchecked.
- **R-i (design).** A workload's explanation lists each secret it uses, by name, with the version it runs and a newer one waiting.
- **R-j (code).** R2's file is `65-lists.sh`.

### Found, not fixed (not this slice's files)

- **`scripts/what-if.sh` lines 397 and 698** (steps 1.7 and 3.6) need a token below the root to be refused what-if, with the words "below the root, so it may only read that tenant and the tenants below it, through get, list, history and diff". R1 opens what-if, so step 1.7 now fails: "a token below the root: what-if exited 0, want 2". This was run, and it stopped at 1.7. Step 3.6 will fail the same way. Both lines should instead show a tenant's what-if leaving the other tenant out, or be removed.
- **`internal/authz/authz.go` line 166**, the refusal to a token below the root, still lists the reads as "get, list, history and diff". It now reads more.
- **`internal/controllers/explain.go`**, the controller section of an explanation, uses the unscoped `view.Cause` for a controller's last decision, and names the rows that last invoked it. For a's own workloads every line seen names a's objects or the node. A row of the root (a node session) or of a gateway could appear there. The fix is `view.CauseIn` with the same predicate.

### Limits and what was not verified

- No run showed a line of the controller section of an explanation naming another tenant. That was not searched for beyond R1's and R2.6's answers.
- Log indexes in every answer show how many entries the whole cluster has written. `took_ms` and what-if's busy refusal show a neighbour's what-if. These were not hidden.
- Subscribe with `--tenant a` sends a's own entries, not those of a's child tenants, as the store's filter is exact. Without `--tenant` it sends all of the token's tenants.
- Not run: R1 and R2 against a real node; a child tenant of a; explain by request with a's token.
- No property test and no fuzzing.

### For the ADRs and CONTEXT.md

- The ADR on identity and grants: "A token whose line holds below the root reads explain, what-if, changesets, decisions, the workload view and subscribe for its tenants, and `secret show` and `secret list` there when it holds admin. An answer leaves every other tenant out, says that it may have, and gives no count."
- The ADR on the control plane's share: "One actor holds at most four subscriptions open."
- CONTEXT.md, What-if: "Asked with a token below the root, it answers about the token's tenants only."

**Invariants shown:** an answer to a tenant's token names no object, identity, person or output byte of another tenant (R1.2, R1.3, R2.2, R2.3, R2.6). "Not yours" and "absent" are the same bytes on every route this slice opened (R1.2, R2.2, R2.5).

**Feature-table sentence:** "Two tenants: a tenant's token explains, asks what-if, lists changesets and decisions, reads a workload's view and subscribes for its own tenants, each leaving the other out with no count; a tenant's admin lists its secrets; one actor holds four subscriptions (R1 and R2, `scripts/two-tenants.d/60-reads.sh` and `65-lists.sh`)."
## Build log: N2, equal CPU between tenants on a node

Built on `964d386`, release 10, node protocol 14. One builder, in its own worktree; nothing committed. No seed change, no release raise, no protocol change, no pin moved: `Assignment.tenant` was already in protocol 14 (release-10-shapes.md). No diagnosis code was needed.

### What was built

- **The control plane** (`internal/session/tenant.go`, new, and a gate in `serve.go`): a session at protocol 14 or above (`TenantSince`) is sent each instance's tenant path below the root, `["a"]` for tenant a, `["a","x"]` for a's tenant x, nothing for the root's. A session below 14 is sent none.
- **The node** (`internal/agent/sandbox/cgroup.go`, `internal/agent/agent`): an execution assigned by a session at 14 gets its cgroup under a group for its tenant path's first name, `nextgen/tenant-a/<execution>`, or `nextgen/root/<execution>` for the root's own. The agent makes the group, turns the cpu controller on in `nextgen` for its children and gives the group `cpu.weight` 100. The group goes when its last execution's cgroup goes; the orphan pass at start removes an empty one. An execution assigned by a session below 14 keeps today's layout, `nextgen/<execution>`. If the cpu controller cannot be turned on, the execution runs and the agent logs once that tenants do not share the node's CPU equally.
- **A test hook:** with `NEXTGEN_TEST_HOOKS=1`, `NEXTGEN_TEST_PROTOCOL_MAX=P` makes the agent offer versions up to P and name P's pinned schema, as `fake run --protocol` does. The agent's welcome line names the protocol: `welcomed SESSION, protocol N`.
- **`scripts/two-tenants.d/80-cpu.sh`**, claiming `res.cpu=N2.1`. On the frame's fake node it always prints N2.0. With `TWO_TENANTS_SSH` it copies itself and a Linux binary to the machine and starts a server and an agent there, as `70-node.sh` does; without, it says so and exits 2. A share is the execution cgroup's `cpu.stat` `usage_usec` over the window, divided by the window times the machine's CPUs. Beside it the file prints the node's busy time from `/proc/stat` and the part the `nextgen` cgroup accounts for, and the processes that name the execution but sit outside its cgroup.

### Results

From `experiments/first-build`, against a test VM made a node by `scripts/stage4-vm.sh install` (Ubuntu, amd64, 2 CPUs, 3 GiB, runsc release-20261130.0, busybox 1.37 from the shared cache). A busy workload runs one shell loop for each CPU.

- `TWO_TENANTS_SSH="<ssh command>" TWO_TENANTS_FILES=80 bash scripts/two-tenants.sh`: exit 0, "1 shown, 28 gaps, 11 listed, of 40 rows". The lines, word for word:
  - `PASS N2.0 the control plane sends each instance its tenant path below the root at node protocol 14, as the frame's fake node holds it: ["a"] for a's n2-a, ["a","n2-x"] for a's tenant n2-x's n2-ax, ["b"] for b's n2-b, and none for the root's n2-root`
  - `PASS N2.2 with b idle, a's instance uses every CPU (97.2% of the node's 2 CPUs over 10.05 s, b's eight idle instances 0.0%)`
  - `PASS N2.1 b runs eight busy instances and a runs one: over 30 s a's instance gets between 40% and 60% of the node's CPU (45.5% over 30.06 s; b's eight 51.9%; the node busy 100.0%, of which the nextgen cgroup accounts for 97.4%)`
  - `PASS N2.3 an agent at protocol 12 runs both tenants as before (a's one and b's eight instances ready, each execution's cgroup directly under the node's, no tenant's group; with b's eight busy, a's instance got 11.1% of the node's CPU over 30.04 s and b's 86.3%, against 45.5% with the groups: before protocol 14 the node's CPU is shared by execution)`
- **Measured once, as asked:** a with one busy instance, b with four busy and four idle, over 30 s: a 47.5%, b 49.9%. Over three runs of the file, a against b: one against eight 45.2/51.8, 48.1/49.0, 45.5/51.9; one against four 48.3/48.8, 45.0/52.4, 47.5/49.9; at protocol 12, one against eight 11.2/85.8, 11.1/86.3. The rest of the node, about 3%, was the server, the agent and the machine.
- Without `TWO_TENANTS_SSH`: N2.0 passes, then "80-cpu.sh: TWO_TENANTS_SSH is not set: no test machine, so the node steps (N2.1 to N2.3) are not run here"; `res.cpu` stays GAP; exit 0.
- `gofmt -l cmd internal`: nothing. `go vet` for linux and darwin: clean. `env -u NEXTGEN bash scripts/precheck.sh scripts/two-tenants.sh`: `PRECHECK PASS (logs removed)`.
- `scripts/release-10-shapes.sh` fails at its step 6 on its line 429 (below). A copy with that one line left out passed every step, its 2.4 included: a fake node held to 13 is sent no tenant.

### What surprised me

- **runsc turns every controller on.** Given a `cgroupsPath`, runsc turns on every controller in each cgroup above the execution's (observed: `nextgen` and each group hand down `cpuset cpu io memory hugetlb pids rdma misc`, while the agent writes only `+memory +pids` and, for the groups, `+cpu`). So before protocol 14 the cpu controller was already on, each execution had the default weight, and the node's CPU was shared by execution, not by thread: at protocol 12, b's eight instances got 86% and a's one 11%. The groups move the equal share from execution to tenant; inside a group executions still share equally. The plan's "inside a group threads share as before" was never the case. `nextgen` lists `cpuset` and `io`, which the root cgroup did not list before or after the run; how was not looked into.
- **Two host processes of each execution sit outside its cgroup:** the supervisor (`nextgen supervise`) and one runsc process stay in the agent's cgroup (here the ssh session's scope). Their CPU is not the tenant's. The `nextgen` cgroup accounted for 97% of the node's busy time, so they used little. This answers "Not verified", item 7: the sandbox itself (its sentry and gofer, 9 processes for a busy instance on 2 CPUs) is in the execution's cgroup.

### The break

One: the agent never puts an execution in a group (`exe.go`: `sandbox.Group(a.Tenant, false)`), built with `go build -overlay`, run with `TWO_TENANTS_LINUX_BIN`. N2.2 passed (97.0%); N2.1 failed: "b runs eight busy instances and a one: a's instance got 10.8% of the node's CPU over 30.04 s, want between 40% and 60% (b's 86.5%)". The script checks the share before the layout, so that a node without groups fails on the figure. The tree was not changed for the break.

### Differences from the plan, and why

1. **The file is `80-cpu.sh`, not `71-cpu.sh`,** as the brief named it.
2. **N2.0, a fifth line not in the plan,** shows the tenant path on the fake node, so the protocol half runs on every run without a machine. It claims no row.
3. **N2.3 uses the test hook, not a release 8 agent:** a release 8 agent cannot join a release 10 server (S0107, a release below the cluster version minus one). The hook gives a release 10 agent whose session speaks 12.
4. **N2.3 does not check that the cpu controller is off,** since runsc turns it on below 14 too (above). It checks the layout, with no group, and prints the share.
5. **N2.2's bar is 90% of every CPU,** set before the run and not changed; measured 97%.

### Assumed, for the owner to overturn

1. **New: for the owner to overturn (design). The root's own instances share one group, `root`,** one equal share beside each tenant.
2. **New: for the owner to overturn (design). Inside a group, executions share the tenant's part equally,** one weight each. This is runsc's doing; the agent does not change it.
3. **New: for the owner to overturn (design). With no cpu controller the instance still runs,** and the agent logs once. Nothing is declared, so nothing is refused.
4. **New: for the owner to overturn (code). Group names are `tenant-<first name>` and `root`.** An execution identity is hexadecimal digits and hyphens, so it never meets a group's name.
5. **New: for the owner to overturn (code). A session below 14 is sent no tenant,** and its executions keep today's layout. The comments in `internal/nodeproto` say it "may be sent to any session".
6. **New: for the owner to overturn (code). The test hook `NEXTGEN_TEST_PROTOCOL_MAX`,** and the protocol in the agent's welcome line.
7. **New: for the owner to overturn (code). An empty group is removed** when its last execution's cgroup goes, and by the orphan pass.

### Lines outside this slice's files that now need a change (not edited)

- `scripts/release-10-shapes.sh` line 429 greps `internal/session` for `.Tenant =` and fails, by design, on `tenant.go`: "the code that builds a node's messages fills a version 14 field: internal/session/tenant.go:36". That grep should go, and line 432's sentence should leave `Assignment.tenant` out. The same step's dynamic check, a fake node held to 13 is sent no tenant (line 414), passes; it is now the guard on the gate.
- "Release 10 fills none" in `internal/nodeproto` (`schema.go` line 286, `conn.go` line 65, `check.go` line 212) and in release-10-shapes.md (lines 77 and 211) is stale for the tenant.
- `scripts/measure.sh` reads `/sys/fs/cgroup/nextgen/*/` as executions; one in a group is at `nextgen/*/*/`.

### Not verified

- A node raised from 13 to 14 with executions running (they stay where they are, each one more peer of the groups until replaced); a tenant two levels down beside its parent on a real node (its path is shown on the fake node only); the root's group under contention.
- One machine, 2 CPUs, one run per figure; a node with more CPUs, and a sandbox with a CPU limit, were not tried.
- Processes and memory, only CPU. `agent clean` (`cmd/nextgen/agent_try.go`, not this slice's) removes a group only through its last execution's cgroup; an empty group with no execution is left to the agent's orphan pass.
## Build log: G2, a secret is attached only by its writer

Built on `964d386`, release 10, node protocol 14, by one builder that built G2, G3 and G4 in that order in one worktree; nothing committed. No seed change, no release raise, no protocol change, no new controller. On the laptop with the frame's fake node.

### What was built

- **`internal/admission/secretwriters.go` (new).** For every object that this changeset's own changes insert or update, every reference to a secret that resolves after the change is checked: the secret's writer must be the object's writer, or plan refuses P0407 on the field, naming both writers. The control plane's own secrets are skipped, because P0507 already refuses them. An agent writes as its person, so its change passes, and plan prints one line under the object: "an agent's token attaches secret g2-key: agent helper, writing as alice, who wrote it; the agent can read the value from inside". A new secret that would resolve a waiting reference written by another actor is refused P0407 too.
- **`internal/admission/evaluate.go`.** The call after `checkSecrets`, the waiting-reference check in the resolves loop, and the lines printed under an object. The map of lines is shared with `quota.go`.
- **`scripts/two-tenants.d/20-secrets.sh` (new).** It claims `writes.attach=G2.1`, and runs alone through the frame.

### Differences from the plan, and why

- The code is P0407, which release 10 gave out.
- Every secret reference the object holds after the change is checked, not only the fields the change writes. So a second admin who changes another field of a workload that holds alice's secret is refused.

### Results

Every command was run from `experiments/first-build`, with `NEXTGEN` set to a binary of this tree.

- `scripts/two-tenants.d/20-secrets.sh`, run alone, exits 0:
  - `PASS G2.1 a second admin of a is refused attaching the first admin's secret, and the plan names both writers`
  - `PASS G2.2 the root is refused attaching a's admin's secret to a workload it writes in a`
  - `PASS G2.3 the secret's writer attaches it, and its agent does too: the plan prints one line saying an agent's token did it`
  - `PASS G2.4 home3's and sign-in's examples still plan: one writer wrote both sides`

  The refusal reads: "error[P0407] g2-avery.secrets[0].secret: secret g2-key was written by alice, and this workload's writer is avery: an object refers only to a secret its own writer wrote". Its help: "alice applies this workload, or avery sets a secret of their own and names it; handing a secret to another writer is not designed (ADR 0029, Open)".
- `TWO_TENANTS_FILES="10 20 30 40" bash scripts/two-tenants.sh` exits 0. Every PASS of the four files prints, then "two tenants: 8 shown, 21 gaps, 11 listed, of 40 rows".
- **The break.** The check's loop was skipped (`if true || ...`) in a binary built from a changed copy, and the file was restored before the run. G2.1 failed: "nextgen plan -f .../g2-avery.json --tenant a exited 0, want 2".

### Decisions, each new: for the owner to overturn

- **G2-a (design).** Every secret reference the object holds after the change is checked, not only the written fields.
- **G2-b (code).** Only objects that the changeset's own changes put are checked. Objects a roll moves are not checked again, because `secret roll` already refuses to move another actor's workload.
- **G2-c (code).** The control plane's own secrets are skipped, because P0507 refuses them.
- **G2-d (code).** A new secret that would resolve another actor's waiting reference is refused.
- **G2-e (code).** The wording of the agent's line. It prints once for each secret under each object.

### Limits and what was not verified

- Objects already in a store are not checked until they are written. A store carried forward with a workload that refers to another writer's secret keeps running it. The next change to that workload, by anyone but the secret's writer, is refused.
- Not run: a refusal for the identity provider's `client_secret` or a domain's `credential`. Both are secret references, so the same check covers them, but no script shows it. `secret roll`, and an approval applied for its proposer, were not run either.

### For the ADRs and CONTEXT.md

ADR 0029, Open, "Who may attach a secret": "An object refers only to a secret its own writer wrote, or plan refuses it (P0407). An agent writes as its person, so its person's secrets are its own. Handing a secret to another writer is not designed."

**Invariant shown:** every object an admitted changeset writes refers only to secrets its writer wrote (G2.1, G2.2 and the break).

**Feature-table sentence:** "A secret is attached only by its writer: a second admin of the tenant, or the root, is refused P0407, and the refusal names both writers (G2, `scripts/two-tenants.d/20-secrets.sh`)."

## Build log: G3, names given to a tenant

Built with G2, in the same way.

### What was built

- **`internal/admission/names.go` (new).** `checkNames` runs after `checkRoutes`. It reads every live tenant object from the root down, with the changeset's tenant changes laid over them.
  - **R0217 (route).** The host is under a name given to a tenant that the route's tenant is not at or below. The most particular name wins. The refusal names the tenant that holds the name, as the plan asks.
  - **R0218 (route).** A tenant given names, or below one, routes only under the names of the nearest named tenant at or above it. The refusal names that tenant when the token reads it, and otherwise the route's own tenant.
  - **R0219 (tenant).** A name the changeset adds lies under the names of the nearest named tenant at or above the child's parent.
  - **R0220 (tenant).** No live route of a tenant outside the child sits under a name the changeset adds. The changeset's own routes count. A route outside the token's line is named only as "a route in another tenant".
- **`internal/admission/routes.go`.** `routedBy` (R0203) names a route outside the writer's line as "a route in another tenant", and nothing else of it. R0201 lists the declared domains only to a token that reads the root. The certificate lines were not touched.
- **`internal/admission/refs.go`.** The resolver carries the writer's line, and a hint names no tenant above it. **`admit.go`:** an approval applied for its proposer carries the approver's line. **`evaluate.go`:** the call.
- **`scripts/two-tenants.d/30-names.sh` (new).** It claims `names.given=G3.2`, and runs alone through the frame. At its end, a's name is taken back.

### Differences from the plan, and why

- Decision 11 says each name is "under a declared domain". This is not checked, because no code was given out for it. Release 10 gave out R0217 to R0220.
- "A child's suffixes must lie inside its parent's" is checked against the nearest named tenant at or above the child. A parent given no names, below a named grandparent, passes on the grandparent's names.

### Results

- `scripts/two-tenants.d/30-names.sh`, run alone, exits 0:
  - `PASS G3.1 a is given a.test.example; a routes app.a.test.example`
  - `PASS G3.2 b is refused app2.a.test.example, and the refusal names a`
  - `PASS G3.3 a, given names, is refused a host outside them`
  - `PASS G3.4 a tenant given nothing routes a free host, as before`
  - `PASS G3.5 giving b a suffix that a's live route sits under is refused and names the route`
  - `PASS G3.6 b is refused a domain, a gateway and the host a already routes (P0209, R0203)`

  Among its lines:
  - "error[R0217] g3-steal.host: app2.a.test.example is under a.test.example, which is given to tenant root/a"
  - "error[R0218] g3-out.host: tenant root/a may route only under the names given to it, and app.free.test.example is under none of them"
  - "error[R0220] b.hostnames[0]: route g3-app of tenant root/a is live under test.example"
  - "error[R0219] g3-kid.hostnames[0]: kid.free.test.example is not under a name given to tenant root/a, the parent of tenant root/a/g3-kid"
  - "error[R0203] g3-take.host: app.a.test.example is already routed by a route in another tenant". The owner's plan of the same route names root/a/g3-app.
- `scripts/sign-in-cp.sh` and `scripts/typed-refs.sh` on this binary each exit 0.
- **The break.** R0217 was skipped (`if false && held != nil`) in a binary built from a changed copy, and the file was restored. G3.2 failed: "nextgen apply -f .../g3-steal.json --tenant b exited 0, want 2: committed at index 1.21".

### Found, not fixed (not this slice's files)

- **`scripts/two-tenants.d/05-today.sh` fails at S1.8, as the R0203 change means it to.** Line 239 expects R0203 to name root/$Y/s1-web to $X's token. It should expect "error[R0203] s1-steal.host: s1-$Y.d.example.com is already routed by a route in another tenant", with `lacks "root/$Y/s1-web"`, and line 242's words should change with it. Until then, the whole `two-tenants.sh` stops at S1.8.

### Decisions, each new: for the owner to overturn

- **G3-a (design).** A tenant's names are those of the nearest named tenant at or above it. The root is never given names.
- **G3-b (code).** R0219 and R0220 check only the names a changeset adds. Narrowing a parent's names is not checked against its children or their routes. Giving a tenant names does not check its own routes outside them.
- **G3-c (design).** R0217 names the tenant that holds the name to any token, as the plan asks. It tells a tenant's token another tenant's path.
- **G3-d (code).** R0218 names the restricting tenant when the token reads it, and otherwise the route's own tenant.
- **G3-e (design).** R0203 and R0220 name a route outside the token's line only as "a route in another tenant". R0201 leaves out the domains for a token below the root. A hint stops at the line.
- **G3-f (code).** An approval applied for its proposer is bounded by the approver's line.

### Limits and what was not verified

- Names given to two tenants that are not nested may overlap, and this is not refused. A host under both can then be routed by neither.
- Every route plan reads every tenant object, within the turn's budget of 10,000 rows. Its cost at the tenant budget was not measured.
- Not shown by a script: the hint bound in `refs.go`, R0201 to a tenant's token beyond the one plan in G3.6, and the approval path.

### For the ADRs and CONTEXT.md

ADR 0023 or 0025: "A tenant may be given hostnames, DNS suffixes set where its object lives. A host under a name given to a tenant is routed only from that tenant or below it. A tenant given names, or below one, routes only under them. A child's names lie under its parent's, and a name is not given while another tenant's live route sits under it. With no names given, any tenant routes any free host." CONTEXT.md needs a term for a name given to a tenant.

**Invariant shown:** a host under a name given to a tenant is routed by no tenant outside it (G3.2 and the break).

**Feature-table sentence:** "Names given to a tenant: the root gives a tenant DNS suffixes, a host under them is refused to every other tenant (R0217), and a tenant given names routes only under them (G3, `scripts/two-tenants.d/30-names.sh`)."

## Build log: G4, a memory quota

Built with G2 and G3, in the same way.

### What was built

- **`internal/admission/quota.go` (new).** `checkMemory` runs after `budgetTree`, in plan and in the turn. A tenant's charge is the declared memory of the live workloads in it and below it, down to the nearest tenants below that have a quota. Those tenants count by their quota instead, as write budgets do.
  - **Q0201: a workload change.** The changeset is checked against the nearest tenant with a quota at or above its own. It is refused when it would leave that tenant above its quota and holding more than before. The refusal gives the quota, what is held and what the changeset asks: "tenant root/a has a memory quota of 1 GiB: its workloads hold 768 MiB, and this changeset asks 512 MiB more".
  - **Q0201: a quota.** A quota set below what its tenant already holds is refused.
  - **Q0202.** A child's quota that is more than the nearest quota above it has left is refused, and so is the removal of a child's quota that would push that tenant over.
  - Plan prints, under a tenant given a quota, "memory quota Q: its workloads hold H". Under a workload that a quota counts, it prints "memory quota: tenant T holds X of its Q after this changeset".
- **`scripts/two-tenants.d/40-quota.sh` (new).** It claims `res.memory=G4.1`. It reads what a holds before it, from the line plan prints under a, and gives a that much plus 1 GiB. Alone, that is exactly 1 GiB. At its end it takes the quota back and deletes its workloads.

### Differences from the plan, and why

- **`usage` does not print the figure beside the log's.** It lives in `internal/api/usage.go` and `internal/cli/usage.go`, which this builder did not hold. Plan prints it instead.
- The tenant kind's `memory` is read by its name (`kr.FieldByName`), as `budgettree.go` reads `write_budget`. `internal/kinds/reads.go` has no `TenantMemory`. Whether adding one moves a pin was not checked.

### Results

- `scripts/two-tenants.d/40-quota.sh`, run alone, exits 0:
  - `PASS G4.1 a, with 1 GiB, applies three workloads of 256 MiB and is refused a fourth of 512 MiB with all three figures`
  - `PASS G4.2 raising a workload's memory past the quota is refused; deleting one makes room`
  - `PASS G4.3 two applies that each take the last 256 MiB: one commits, one is refused`
  - `PASS G4.4 b's applies are not refused while a is at its quota`
  - `PASS G4.5 a tenant with no quota is not refused`

  G4.3 holds both applies with the test hook, after their check at the request, then lets them go. The run printed: "committed: q4-r2; refused: q4-r1: error[Q0201] q4-r1.memory: tenant root/a has a memory quota of 1 GiB: its workloads hold 1 GiB, and this changeset asks 256 MiB more". The Q0202 step printed: "error[Q0202] q4-kid.memory: tenant root/a/q4-kid would be given a memory quota of 512 MiB, and tenant root/a has 256 MiB left of its quota of 1 GiB: its workloads hold 768 MiB".
- In the run of files 10 to 40 together, it printed "a's workloads held 1536 MiB before this file; the root gives a a quota of 2560 MiB: 1 GiB free", and every PASS.
- **The break.** The workload refusal was skipped (`if false && ...`) in a binary built from a changed copy, and the file was restored. G4.1 failed: "nextgen apply -f .../q4-fourth.json --tenant a exited 0, want 2: committed at index 1.17".

### Decisions, each new: for the owner to overturn

- **G4-a (design).** A quota holds the quotas of the tenants below it that have one, and the workloads of those that do not, as write budgets do.
- **G4-b (design).** A quota set below what its tenant holds is refused Q0201.
- **G4-c (design).** A changeset that leaves a tenant over its quota, but holding less than before, is admitted.
- **G4-d (code).** A retiring workload is not charged. A held workload, or a job that is done, is charged while its object lives.
- **G4-e (code).** The root's `memory` is not read, so a quota on the root does nothing.
- **G4-f (code).** Removing a child's quota so that the tenant above passes its own is refused Q0202.
- **G4-g (code).** Q0201 is printed on the first workload in the changeset that grows.

### Limits and what was not verified

- Nothing is checked against the nodes (decision 12). A quota larger than any node fits is admitted.
- A store whose tenants are already over a quota cannot arise from an earlier release, because no quota existed before release 10. That was not run.
- Not run: a quota two levels up, with a quota'd child between; a roll or an approval charged against a quota.

### For the ADRs and CONTEXT.md

ADR 0027, Open: "A tenant's memory quota is charged in the write's turn, against the declared memory of the live workloads in the tenant and below it, down to the tenants below that have a quota, which count by their quota. A child's quota is held to what its parent has left. Nothing is checked against the nodes." CONTEXT.md, Tenant: "memory, a quota in bytes; 0 is none."

**Invariant shown:** no admitted changeset leaves a tenant above its memory quota while holding more than before (G4.1 to G4.3 and the break).

**Feature-table sentence:** "A memory quota on a tenant: the declared memory of the live workloads in it and below may not pass it, and two applies that race for the last of it are decided in their turn (G4, `scripts/two-tenants.d/40-quota.sh`)."

## Build log: G3's fix, names that overlap between lines

G3's independent check found this, and G3's own limits listed it. a held `a.test.example`. b's admin gave b's child `b/c` the name `z.a.test.example`, inside a's, and it committed. After that, a's own route at `z.a.test.example` was refused R0217 "is given to tenant root/b/c". So a token of b narrowed what a may route, and the refusal told a the name of b's child. This fix closes that, and the two items listed with it: names that overlap between tenants that are not nested, and a parent's names narrowed under its children's. No seed change, no release, no new controller and no node protocol change.

A tenant's **line** here is the tenant, the tenants above it and the tenants below it. Two names **overlap** when they are the same or one is under the other.

### What was built

- **`internal/admission/names.go`.** Three rules on a tenant object's names, each refused R0219, checked in `checkNames`, which `evaluate` runs at plan and again in the turn:
  - **Rule 1.** A name a changeset gives a tenant overlaps no name given to a tenant outside its line, after the changeset: tenants beside it in the same changeset count. The refusal says only "NAME overlaps a name given to another tenant". It names no tenant, route or name of the other line, and not whether the other name is above or below. That holds for every token, the root's included.
  - **Rule 2.** A name given to a tenant lies under the names of the nearest named tenant above it. This was G3's R0219. It now has its own words when that tenant is not the parent: the declared message says "the parent", which was wrong for a grandparent. Example: "low.free.test.example is not under a name given to tenant root/a, the nearest tenant above tenant root/a/g3-mid/g3-low that has names".
  - **Rule 3.** When a changeset changes a tenant's names, every name given to a tenant below it must still lie under one of the new names. Taking them all back counts. The refusal names each tenant below and the name it holds, since both are in the writer's line: "tenant root/a/g3-kid holds kid.a.test.example, which would be under none of the names given to tenant root/a". Its help says who can take that name back.
  - **R0217's words.** To a token that reads the tenant holding the name, R0217 names that tenant and the most particular name, as before. To a token that does not read it, R0217 names the outermost tenant holding a name the host is under, with that name. It does so only when that tenant's object lives in a tenant at or above the token's line, which makes it a sibling of the token's tenant or of a tenant above it. Otherwise R0217 says "HOST is under a name given to another tenant" and names neither tenant nor name.
- **`scripts/two-tenants.d/30-names.sh`.** Three new steps, G3.7 to G3.9. G3.1 to G3.6 are unchanged and pass as they were. The file used to end with the root taking a's name back. That now happens inside G3.9, after alice takes back the names of a's tenants. A tenant cannot be deleted yet (P0504), so `g3-kid`, `g3-mid` and `g3-low` stay, holding no names.

**Which code carries which.** R0217 and R0218 are on `route` and R0219 and R0220 are on `tenant`, all as before. R0219 now carries all three rules. Its declared words are used for rule 2 when the nearest named tenant is the parent. New words under the same code are used for rule 2 further up, for rule 1 and for rule 3. R0220 already did the same for "a route in another tenant". No code was allocated.

### Differences from the brief, and why

- **R0217 still names the holding tenant to a token outside its line, in one case: when that tenant sits beside the token's line.** The brief asked R0217 to name no tenant below what the asking token reads, and asked whether it should still name the holder at all. G3.2 must pass as it is, and it needs b told "root/a". Rule 1 does not remove the case. b can still route under a name held by a's child, and b holds no names, so R0218 does not refuse it. Naming the outermost holder tells b "root/a" there, not a's child. G3.7 shows it.
- **Rule 1 names nothing even to the root.** The brief says the refusal "says only" that the name overlaps. R0220 still names the route and its tenant to a token that reads them. So the root, giving b a name above a's live route, learns about a from R0220 (G3.5).

### Results

- `NEXTGEN=<this tree's binary> TWO_TENANTS_FILES=30 scripts/two-tenants.sh` (the same as `scripts/two-tenants.d/30-names.sh` run alone) exits 0:
  - `PASS G3.1 a is given a.test.example; a routes app.a.test.example`
  - `PASS G3.2 b is refused app2.a.test.example, and the refusal names a`
  - `PASS G3.3 a, given names, is refused a host outside them`
  - `PASS G3.4 a tenant given nothing routes a free host, as before`
  - `PASS G3.5 giving b a suffix that a's live route sits under is refused and names the route`
  - `PASS G3.6 b is refused a domain, a gateway and the host a already routes (P0209, R0203)`
  - `PASS G3.7 b's child is refused a name under a's, the same or above it, and the refusal names nothing of a; R0217 to b names a, not a's child`
  - `PASS G3.8 a tenant below a child given no names is held to a's names, the nearest named tenant above it`
  - `PASS G3.9 narrowing or taking back a's names while a tenant below a holds a name under them is refused and names that tenant`

  Among its lines:
  - "error[R0219] g3-bkid.hostnames[0]: z.a.test.example overlaps a name given to another tenant": bob's apply, with the index unchanged. The output holds none of "root/a", "g3-kid", "g3-app" or "kid.a.test.example". The same is refused for `a.test.example` and for `test.example`, and each of those also gets R0220's "a route in another tenant is live under ...".
  - "error[R0217] g3-deep.host: x.kid.a.test.example is under a.test.example, which is given to tenant root/a": the same plan by the owner names "kid.a.test.example, which is given to tenant root/a/g3-kid".
  - "error[R0219] a.hostnames: tenant root/a/g3-kid holds kid.a.test.example, and tenant root/a, above it, would hold no name": the root taking back a's names.
  - G3.5's refusal of the root giving b `test.example` now prints rule 1's R0219 beside the R0220 it needs.
- `NEXTGEN=<this tree's binary> scripts/two-tenants.sh`, every file, exits 0. Every PASS from S1.1 to R2.6 and N2.0 printed, and 70-node.sh and 80-cpu.sh did not run here. The last line was "two tenants: 24 shown, 5 gaps, 11 listed, of 40 rows", the same as before.
- `scripts/precheck.sh scripts/two-tenants.sh` from this worktree with `NEXTGEN` unset: build, vet, imports, stage1, stage1-symlink and two-tenants each passed, and it printed "PRECHECK PASS (logs removed)".
- `gofmt -l cmd internal` prints nothing.

### Each sub-step broken once

Each break was built as its own binary from a changed copy of `names.go`, and the file was then restored.

- **Rule 1 skipped** (`if false && ...`): G3.7 failed: "nextgen apply -f .../g3-bkid-under.json --tenant b exited 0, want 2: committed at index 1.23". This is the break the brief asked for.
- **R0217 always names the most particular holder:** G3.7 failed. b was told "x.kid.a.test.example is under kid.a.test.example, which is given to tenant root/a/g3-kid".
- **Rule 2 checked only when the nearest named tenant is the parent:** G3.8 failed: "nextgen plan -f .../g3-low-out.json --tenant a/g3-mid exited 0, want 2".
- **Rule 3 skipped:** G3.9 failed: "nextgen apply -f .../g3-names-a.json --tenant root exited 0, want 2: committed at index 1.25".

### Decisions, each new: for the owner to overturn

- **N-a (design).** Taking back all of a tenant's names counts as narrowing. Rule 2 alone would allow it: the tenant below would then stand on the next named tenant above, or on none. Cost: the root cannot narrow or take back a name that a tenant has passed down to a tenant below it until that tenant's admin takes the name back first. P0401 stops the root changing an object another actor wrote. G3.9 shows the order: alice, then the root.
- **N-b (design).** R0217, to a token that may not read the holder, names the outermost holder and its name only when that holder sits beside the token's line: its object lives at or above the token's own tenant. Otherwise it names nothing. Decision 11 holds for that case. G3-c is narrowed by this.
- **N-c (design).** Rule 1 names nothing of the other line to any token, the root's included, as the brief asks. A tenant's admin can still learn, one plan at a time, that some name overlapping a candidate is held elsewhere, but never by whom. R0217 already tells a tenant the holder beside it.
- **N-d (code).** R0219 carries rules 1 to 3, with new words for rule 1, rule 3 and rule 2 above the parent, and no code was allocated. If release 10 is amended again, these could be declared on `tenant` with their own facts. Rule 1's message would be "{suffix} overlaps a name given to another tenant" with the facts suffix and tenant. Rule 3's would be "tenant {below} holds {suffix}, which would be under none of the names given to tenant {tenant}" with the facts below, suffix, tenant and given. R0219's own message would say "the nearest tenant above ... that has names" rather than "the parent".
- **N-e (code).** For one name, rule 2 stops the checks that follow, as it did before. Rule 1 and R0220 are both reported. Rule 3 gives one refusal for each name below that would fall outside, on the field `hostnames` with no index.
- **N-f (code).** Rules 1 and 2 check only the names a changeset adds, as G3-b did. Rule 3 checks every change to a tenant's names. Rule 3 replaces the half of G3-b that said "narrowing a parent's names is not checked against its children".

### Limits and what was not verified

- A store that already holds overlapping names, such as the check's `b/c` with `z.a.test.example`, is not repaired. Its names are checked only when they next change. No store that keeps its data has taken release 10.
- The turn's check was not shown by a race. It is the same `evaluate` that plan runs; G4.3 shows the turn checking again for quotas.
- Rule 3 does not check routes. A narrowed tenant's own routes, and those of the tenants below it, may sit outside the new names. R0218 refuses them only at their next write. That half of G3-b stands.
- Not shown by a script: R0217's branch that names nothing. It needs the holder to sit below a tenant beside the token's line that holds no names itself, such as a child of a named while a holds none. In the script, a holds names throughout. Also not shown: names that overlap between two tenants put in one changeset.
- Rules 1 and 3 read nothing more than the walk of every tenant that G3 already made. A changeset that only takes names back now walks the tenants too, where before it read nothing. The cost at the tenant budget was not measured.

### For the ADRs and CONTEXT.md

ADR 0025, beside "a tenant cannot claim a hostname under a domain granted to another tenant": "A name given to a tenant overlaps no name given to a tenant that is neither above it nor below it. It lies under the names of the nearest tenant above it that has some. A tenant's names are not narrowed or taken back while a tenant below holds a name they would no longer cover. A refusal names nothing of a tenant outside the writer's line, except that a host under another tenant's name names the tenant beside the writer's line that holds it." CONTEXT.md needs a word for "the tenant, the tenants above it and the tenants below it". The plan says "line", but "line" also means a line of the token file and the tenant a token's line holds on. The owner should choose the word.

**Invariants shown:** no name given after this change overlaps a name held by a tenant outside the line of the tenant it is given to (G3.7 and its break). Every name a tenant holds lies under the names of the nearest named tenant above it, both when names are given and when the names above change (G3.8, G3.9 and their breaks).

**Feature-table sentence:** "Names given to a tenant: the root gives a tenant DNS suffixes, a host under them is refused to every other tenant (R0217), a tenant given names routes only under them (R0218), a name overlaps no name given outside the tenant's line, lies under the nearest named tenant's names above it, and is not left uncovered when those change (R0219) (G3, `scripts/two-tenants.d/30-names.sh`)."
