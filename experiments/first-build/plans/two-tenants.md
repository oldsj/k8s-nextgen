# Two tenants that can each deploy

The outcome, in the owner's words: "Two tenants that can each deploy. Each has a credential that can plan, apply, inspect and remove its own services and nothing else; shown: neither reads the other's output or secrets, claims its names, reaches its workloads without a declared call, or changes its objects. The authorization model stays small. No token on a command line."

This plan was written on 12 December 2026 at commit `9be6143`, release 8, node protocol 12. No code was written or run for it. Every "exists" below was read from the code at that commit, and the place is named. Every "shown" names its script. It answers the third of the four questions in [intent.md](../../../docs/intent.md), "does it hold with several tenants?", and is held to the other three: the first cluster stays one machine, one token and the root tenant, and nothing here asks its owner to learn a role.

Sizes are **S** (one build and one check), **M** (two of those) and **L** (three or more), as in [home-cluster.md](home-cluster.md). Every size is a guess. Refusal codes written `A01xx`, `P04xx`, `R02xx` and `Q02xx` are **placeholders**: no code was allocated.

**Numbers given out after the plan was written.** Release 9 and node protocol 13 went to a route narrowed to groups ([home-cluster.md](home-cluster.md), slice 1.3), which carries a release 8 store forward. This plan's seed changes are **release 10** and its node protocol change is **version 14**, built together with those of [first-fifteen-minutes.md](first-fifteen-minutes.md) and [lose-the-machine.md](lose-the-machine.md) by one builder, in one slice that lands first ("the shapes of release 10") and stands in for T0; it allocates every placeholder code of the three plans and writes them here.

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
