---
status: proposed
---

# Control-plane resources are quota, and every request is authorized against the tenant tree

Kubernetes added fairness to its API server late, after a few clients could crowd out the rest and a single heavy list could take the control plane down ([research/k8s-lessons.md](../research/k8s-lessons.md), lesson 3.2). Its authorization is a set of rules beside its namespaces, and not the shape of the tenants themselves. Here one tree carries both: what a tenant may use of the control plane, and who may do what in it.

## Decision

**The control plane's own resources are quota, inherited down the tenant tree like compute.** They are:

- write rate and changeset size, with a fair write queue in front of the store's single writer;
- reads, with a share of the store's readers for each tenant;
- query cost, with row, byte and time limits on each query and a budget per tenant;
- the evaluation of controllers and derivations, by CEL cost estimates and WASM fuel;
- subscription counts;
- the storage and write rate of history and observations.

**Authorization follows the same tree.** A role is granted on a tenant and inherited by its children. Because SQL is the API ([ADR 0012](0012-sql-over-a-logical-schema.md)), every query is filtered to the tenants the actor may read. SQLite has no row-level security, so the server does the filtering: tenants write a restricted subset of SELECT, and the server compiles it into SQL over relations that each check the tenant of every revision they return. The translation layer is therefore a security boundary, and is tested as one.

**Limits are met at plan time, never at the next start.** The server's own reads have a budget separate from a person's, and the number of tenants has a limit checked at plan time, so a store the server wrote is a store it can start.

### Who a request is

- **A token is a line in the token file,** which holds the token's SHA-256 and never the token. A line names a person, a role, a tenant and an end. An agent's line also names the agent, which acts for that person. The server makes `actor` and `grant` objects match the file ("enrollment"), at its start, when a request finds the file changed, and by a look of its own once a second. Only the release's actor writes either kind (P0402).
- **What a role allows is fixed by the release:** `admin` reads, plans, applies and approves, `reader` reads. A node has no role and no line: it proves its key ([ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md)).
- **A line is bound to the identity of the tenant its path named when it was first enrolled.** A line whose tenant is gone is dead: it gets no grant, and a tenant made again under the same path does not admit it. A line for a tenant that does not exist yet waits for it.
- **A token is a bearer token.** Whoever holds it can use it from anywhere that reaches the API, until it ends or is removed. The API speaks TLS 1.3 alone, on loopback too, and the client checks the authority's pin.
- **A client never takes a token on its command line.** The command-line tool finds it in one order: a credential file named by `NEXTGEN_CREDENTIAL`, then the person's own credential file under their configuration folder, then the one that an install left on this machine, `/etc/nextgen/credential`, which root alone reads. `nextgen install` itself uses that last one and no other, since the person's own may be of another cluster. One that is there but wrong, such as a file that group or others may read, is an error and never a reason to try the next. A credential file holds one server, the authority's pin and one token, mode 0600, and its token goes to that server alone. Cost: a file is for one server.
- **A token expires,** 90 days after it is made unless set otherwise; `never` must be asked for. A grant goes when no line of its actor carries it: from a line's end its token is refused (A0100), and what was open with it ends. An expired line keeps its actor, so a new token for the same person is the same writer. A person whose every own line is removed is retired, and a person added again under the name is another person.

### When a right changes

- **A token change takes effect at the next request,** added or removed, with no restart. Each request first looks whether the file changed. A write is judged again in its turn, against the file and the store as they are then, so a token removed while its request waited writes nothing.
- **Removing a token ends every open request made with it,** and nothing more is sent to it. This holds whatever enrollment then returns.
- **A right also ends when nobody calls the API.** The server looks at the file once a second. The look finds a line that has run out too, and what rested on a person's last line, their sign-ins among it, ends in one entry ([ADR 0025](0025-sign-in-and-route-reach.md)). Cost: one file check a second.
- **An enrollment that cannot be written fails no request and does not keep the server from starting.** It is told in the log and tried again when the file or the store has moved, and after a second when the store did not answer. Each request's own right is judged from the file, the line's binding and the grant, so nothing is given by an enrollment that did not happen.
- **A token file that cannot be read or does not parse admits no token** until it reads again, and what is open with a token ends at its next look. Its last lines are kept for enrollment, so a slip in the file retires no actor and no grant. Each request is refused as one with an unknown token is, and the reason goes to the server's log and not to the caller. A server does not start on such a file.

### What a token below the root may do

- **It is bound to its own line.** Whatever other grants its actor holds, a token acts in its line's tenant and below, and only while its actor holds the grant for that line. It plans, applies, deletes and approves there, and sets, generates, stages, unsets, rolls and destroys secrets. No content of the token file can widen the scope.
- **The check runs in the write's turn, by tenant identity up the tree** ([ADR 0027](0027-admission-and-idempotent-requests.md)). A refusal is A0101. A tenant that does not exist gets the answer that one which is not its own gets, and the test reads no more for one than for the other. What can be judged without the body is judged before it, such as the operations that need admin on the root. An apply, a plan and a secret's change name their tenant in the body, so one that does not parse is a 400 to anyone with a credential, which says nothing of the store.
- **It reads its tenant and those below,** through every read: objects, history, diff, referrers, changesets, decisions, usage, explain, problems, outcomes and a workload's page. It reads every kind those tenants see, those declared in the tenants above included. A missing object and one it may not read get one answer (H0101), decided before any read whose cost depends on the object.
- **An answer leaves every other tenant out,** says that it may have, and gives no count. A reference whose target is in a tenant it may not read is shown by name and tenant, with the identity withheld. The facts of a diagnosis, and the evidence of an outcome, which holds a copy of them, are given as stored to whoever reads the root alone: to anyone else the object says that they are withheld, and `problems` and `explain` tell what of them is theirs. In decisions and explain, a cause that names an object it may not read is withheld.
- **It reads no secret object** through get and list, not even its metadata, though it sees a reference that names one. `secret show` and `secret list` answer it for its own tenants, and never with a value ([ADR 0029](0029-secrets.md)).
- **A refusal of plan about a route outside its tenants** says only "a route in another tenant" (R0203). The declared domains are listed only to a token that reads the root (R0201), and hints stop at the tenants it may read.
- **The cluster's own operations need admin on the root through a token whose line holds on the root:** snapshot, restore, adding and removing a node, replacing a volume, the list of controllers and `secret adopt`. `secret adopt` stays the root's because its reply names every tenant path in the earlier store. What-if and the store's status are for who reads the root.
- **A subscription is checked change by change** and sends it no secret change. One actor holds at most four open; a fifth is refused at once.
- **Its admin may raise `replacements` on a volume it wrote** with a plain apply, as the root may. That skips the check of `volume replace` that the node no longer reports the volume.
- **An as-of read checks today's grants,** not the grants at its read point (Open).
- Cost: a grant the actor holds outside its line needs a token of its own.

### Delegation: an agent holds no more than its person holds now

An agent that acts for a person ([ADR 0015](0015-agent-native.md)) has a token line of its own, with a role, a tenant and an end. A change shows both: the person is the writer of what the agent writes, the agent is the actor ([ADR 0004](0004-one-writer-per-object.md)), and the log entry and any approval record the delegation.

- In a tenant an agent holds the lower of what its own line gives and what its person's own lines in force give there, the person known by identity. Any line of the person that covers the tenant counts, and a line of another agent does not.
- Both are judged at each request and again in the write's turn, so an agent loses at once what its person loses: a role lowered, a line removed or one that has ended.
- An agent whose person has no line there gets the answers of a token that holds nothing.
- An agent ends with its person: once the person has no line of their own the agent's actor is retired, and a person added again under the same name is another person, whom the agent does not act for.
- So a token for an agent is made only for a person who has one, and a person's token is replaced by adding the new line before the old one is removed.

Cost: an agent can never do what its person may not, so an agent meant to outlast a person needs a person of its own.

### The fair write queue follows the tenant tree

One turn, the admission of one changeset, is out at a time. When a turn ends, the next is chosen from the root down: at each tenant, among its child tenants and its own actors with turns waiting, the one served least recently. One never served counts as served longest ago. A subtree shares its parent's turn, so a tenant with a thousand children or actors gets the same share among its siblings as a tenant with one.

- A tenant or actor keeps the turn it was last served for at least 65,536 turns after it has nothing waiting, so a writer that leaves the queue and rejoins gains nothing.
- An actor with four turns waiting is refused one more at once (Q0101), with a time to try again. An actor has at most five writes in hand, from the check of its token to the answer. A sixth is refused before its body is read, so what one actor has sent and has no answer to is at most five bodies of 8 MiB.
- No tenant has a reserved share, and weights come later.
- **Where a request waits.** A person's or an agent's changeset waits under the tenant it writes to, by the path it names and with no read of the store, when the token's lines may let it write there. Below the token's own tenant it waits no deeper than a turn has found a tenant: else a token could name tenants that are not there, each never served and so first. Every other changeset waits under the token's own tenant, where its turn refuses it, so nobody spends another's turns on writes that will be refused.
- **The platform's own writes** wait as actors of the root, beside the tenants below it and not inside the tenant a decision is about: each controller as one, a node's session, and an enrollment. A load inside one tenant, however deep, then delays a controller by one turn. They are never refused as over their share, since what makes them is bounded by the objects and nodes there are. An enrollment takes a turn only when it has something to write, once for all the requests that wait for it.
- A caller that goes away leaves the queue, and its write is not proposed.

**The bound, in turns.** Take a request whose path below the root has d levels, with k turns of its own actor ahead of it, and s_i siblings at level i that are given a turn while it waits. It waits at most 1 + (k + 1) × (1 + s₁) × … × (1 + s_d) turns, counting the turn in service and its own. A newcomer tenant beside one runaway tenant waits 2 turns. A victim beside a tenant that rotates over 256 child tenants, or creates 1,000 and writes once into each, waits 3 turns and gets 50% of them. The queue keeps the bound over 20,000 random turns three levels deep, with waiting requests dropped at random and no turn lost. Beside 32 writers of 1,000-object changesets in one tenant, or a tenant that writes from 256 tenants below it, a small apply of another tenant was at most the third entry after its sending (`rewrite/scripts/fair.sh`).

**The limit that remains.** A writer that creates tenants under its own gains nothing against anyone outside it, but whoever may create tenants directly under the root adds one top-level share per tenant. 1,000 fresh tenants under the root held a victim to 0.1% of turns (measured in the first build's queue, which has the same rules).

### Reads have shares too

The store has as many read connections for tenants as for itself, four and four. What a person or an agent reads draws on the tenants', as the tenant its token is for, and never on those the write turn, the controllers and the nodes' sessions use.

- One tenant below the root, with all that is below it, holds at most half of them, and one that comes free goes to whoever the queue's rule names. A read uses one at a time.
- A read that has none within 5 s, a read's own time limit, is refused as busy (S0503). An actor with 16 reads waiting is refused one more (Q0101). A read that waits holds no thread.
- A read whose reader the store ends, because its time is over or to cut the store's log, is answered S0503 too, and a write turn whose reader was ended before its time evaluates again. The store ends tenants' readers before its own ([ADR 0009](0009-sqlite-under-raft-in-process.md)). When it ended all of them at one line, 20 clients that list, beside heavy writers, let the log pass 1 GB in a minute and ended a node's session with the reader it was using. With tenants' first, the longest log beside the same load was 215 MB and the session held.
- **A long answer is written out as it is read.** The control plane holds a few rows and two pieces of 64 KiB of it, however long it is. The one who reads holds a turn and a connection of the store meanwhile, so a client has 2 s in all, beside the time the read itself takes, to take what is offered. What is not taken by then, and what the store ends after its 5 s, is cut: the connection ends without its last piece, and `nextgen` says that the answer was cut off and shows nothing of it. Cost: a very long list over a slow link is cut each time. Pages for lists are the way out.
- Explain, the list of problems, a workload's page, outcomes and what-if ask the controllers' functions on the same connections and under the same turns, never on the controllers' own. A question that waits, for an outcome or for more output, holds neither a turn nor a connection meanwhile, and its token is judged again at each look. An actor may have eight of them, and one more is refused (Q0103).

Cost: a tenant alone on the cluster reads two at a time, with two connections idle.

### What one changeset may ask of a turn

One turn is out at a time, in a process everyone shares, so a request of a few MiB that grows to gigabytes, or a walk whose length a tenant sets, is paid for by all. The bounds are figures of their own, not the size of the request.

| What | At most | Refused with |
|---|---|---|
| Levels of a tenant below the root | 64 | P0208 |
| Live tenants in a store. Only who may read the root is told how many there are | 20,000 | P0604 |
| Changes in a changeset | 1,000 | P0602 |
| References its objects make | 10,000 | P0602 |
| Its objects, with their defaults and with what they replace | 8 MiB | P0603 |
| Its entry in the log | 8 MiB | P0603 |
| What defaults fill in inside one object's records | 8 MiB | P0104 |
| Rejections a refusal lists, each message cut at 2,000 bytes | 1,000 | |

A kind has limits of its own ([ADR 0001](0001-kinds-are-objects.md)). A walk of the tenants below is a loop and never a call of itself: a chain of 4,000 tenants, made by one tenant's admin under their own line, ended a server that recursed once a level, for everyone. Cost: a larger change is written in parts, which are not atomic together.

**What waits for a name costs its maker nothing.** Tenants may refer to a name in the root before it exists, in any number, so making the object must not cost by how many wait. The entry that makes it says only that it was made. The applier writes one row, that the name is this object from this index on, and leaves every waiting reference as it was: a read joins the two ([ADR 0009](0009-sqlite-under-raft-in-process.md)). The object was made in 1 ms with a million references waiting, on one virtual machine. Neither the plan, the answer, the entry's size nor its charge says that anyone waits. The object's delete is then refused by its first page of referrers, up to 1,000 (P0301).

**What the root still pays for with other tenants' rows.** Some work of a turn grows with what tenants below hold:

- A change of a kind that converts a field writes every object of the kind below it, 0.5 s for 20,000 objects. Past 8 MiB of them it is refused (P0603), so tenants with enough objects can keep the root from that change. A change that converts nothing reads them all.
- A new kind in the root reads the kinds of every tenant below.
- A memory quota set on a tenant, or a workload put under one, walks the workloads it covers, 0.14 s and 0.4 s for 20,000.
- A write budget and a quota of tenants pass over the live tenants in memory, at most 20,000.
- Outside a turn, a list of an object's referrers reads all of them for each page and holds a page's keys, and usage, changesets and decisions read the log.

### Quotas a parent sets

**A quota of tenants.** Without one, one tenant's admin can make the store's 20,000 and leave no room for anyone. A tenant's `tenants` is the most tenants there may be below it, set by its parent, and 0, the default, is none.

- Each tenant below counts one, and one with a quota of its own counts itself and that quota, so what is made inside it never meets a limit above.
- A changeset that makes more, gives a tenant below more than is left, or sets a quota below what its tenant holds is refused (Q0204).
- A tenant with none draws on the nearest above that has one, and the plan that makes it so warns (W0204). Where none above has one, the store's 20,000 is the root's quota and counts the same way (P0604). So a tenant with a quota has its room kept for it, and learns nothing of the store's.
- A tenant deleted while tenants are still below it leaves them counted where it was.
- The count is kept in memory from the log, and one pass over the live tenants answers a changeset that makes any: 8 ms for one more tenant in a store of 19,000.

Costs: room given and not used is not there for others, and a changeset that deletes a tenant and makes another needs room for both. Without a quota, any tenant's admin can use up the store's room, and can find how much is left.

**A memory quota** is counted by the same rule, over the declared memory of live workloads: Q0201 for workloads past it, Q0202 for a child's quota that takes it past. What may still run counts as well ([ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md)): a workload that was made smaller counts what it declared before, and a deleted one what it declared, until its node reports that nothing of that is left. A refusal says how many bytes are of this sort. Costs: in a tenant with no room to spare, a changeset that deletes one workload and makes another, or lowers one and raises another, is refused until the first has ended on its node.

**A file quota.** A file content is never shared, found or counted across a tenant's line: another tenant that declares the same bytes is told new, is charged for them and holds its own copy. A tenant's `files` quota bounds the bytes of the contents it holds; a changeset that would pass it is refused at plan (Q0203). The same figure bounds the sealed values of its secrets, counted apart. The writer rule (P0401) does not apply to a content: only the turn writes one, from a workload's declaration, and what protects a content in use is the workload's reference to it ([design.md](../design.md#workload-unit)).

### Usage: every log entry is charged to exactly one tenant

An entry is charged one entry and its payload's bytes plus 1,024, under the actor that wrote it, in one of two shares. A changeset or an approval goes to its tenant's changes share, under its agent, else its writer. A decision goes to its tenant's decisions share, under its controller. The fixed 1,024 bytes stand for what is not counted: the record's framing and chain hash, its sync, and the rows and indexes the entry writes.

- **The charge is derived from the log alone,** so a replay and a rebuild reach the same figures.
- **A reference's target counts at one size, resolved or not,** here and against the 8 MiB an entry may have. The bytes of an entry hold the identity a name resolved to, and a tenant that read its own usage learned from 30 bytes whether a name in the root was there.
- The release's own entries, and the decisions of node sessions, which name no tenant, are charged to the root. A failed entry is charged to no one.
- `GET /v1/usage` reads a tenant and those below it, and names the index it read at. A tenant outside the token's line gets the answer a missing one gets.
- Usage only measures. The write budget refuses.

One workload deleted and put again, with a node running it, cost 7 entries and about 17 KB charged, 9.8 KB of it payload (measured in the first build, by the same charge).

### A write budget: a tenant's people and agents write to the log at a rate its parent sets

A tenant's `write_budget` is a rate R in bytes of log a minute, 0 meaning none, and no tenant has one by default. A tenant object lives in its parent, so the parent sets it.

- **Who draws on it.** A write is charged to the nearest tenant at or above its own that has a budget. A budget is shared with the budgets below it: those of a tenant's nearest budgeted descendants may not total more than its own, and a changeset that would make them is refused (P0605).
- **A budget has a level.** It refills on the running clock at the tenant's own rate, R less what the budgets below it hold, never above the capacity C, ten minutes of R. So the own rates in a subtree add up to its top's budget. Each changeset and approval takes from it what usage charges. Decisions, the bootstrap and finalize entries take nothing.
- **The level is a function of the log alone,** so a restart neither forgets a debt nor grants a burst, and a rebuild reaches the same level.
- **A write is refused while the level is at or below zero** (Q0102, HTTP 429 with `Retry-After`), and nothing is written. The check runs before the request joins the fair queue, so a tenant in debt takes no turns, and again in its turn. Only the second decides. The refusal names the tenant whose budget is spent, and when it has some again, only when the actor may read that tenant; else it says a minute.
- **A refusable entry takes its whole charge,** so one large entry can take the level far below zero. The debt is paid back at the rate, and time alone forgives none of it.
- **No change of budgets inside a budgeted subtree forgives a debt.** A changed budget lowers a level to its new capacity and never raises it. A rate of 0 removes the level and passes its debt to the budget above. A new budget at a top starts full, and there a change of rate holds the level between −C and C of the new rate. One made below another takes what the level above has above zero, up to its capacity, or its share of the debt, so making and removing a child's budget mints nothing.
- **A retry after a lost reply works while its tenant is in debt:** a committed request is answered from its stored reply before any check of the budget ([ADR 0027](0027-admission-and-idempotent-requests.md)).

**What a spent budget never refuses:** a changeset whose every change is a delete; one whose only changes are to child tenants' budgets; the apply of an approved changeset of either shape; every decision; and every entry by the release's actor. So a tenant in debt can always take down what it runs, and a parent can always slow a child down or let it go. Making an approval is refusable, and so is a changeset that changes its own tenant's budget, declares a kind, sets or resolves a reference, or has no rows.

Such a changeset is still charged, but takes the level no lower than −C and never raises it, so the debt it leaves is paid back within ten minutes of running time. It is charged besides to the budget's **allowance**, a second level that refills at the tenant's whole budget and holds ten minutes of it. While the allowance is at or below zero the changeset is refused (Q0104). So a tenant whose own rate is 0 can still delete and lower its children's budgets.

**The bound.** Over any span of running time at one budget, the refusable writes charged anywhere in a budgeted subtree total at most its top's capacity, plus the top's budget times the span, plus one entry for each level charged. The deletes and budget changes charged to one tenant's allowance total at most ten minutes of its budget, plus the budget times the span, plus one entry. The store stamps each entry with a running time no earlier than the one admission refilled the level to, so both can be checked from the kept log alone. Limits:

- Entries that are never refused are bounded per budgeted tenant, not per subtree: a subtree with budgets nested d deep may write them at up to d times its top's budget, plus ten minutes of each. Bounding them by the top alone would let one tenant's deletes refuse a sibling's.
- One shape still writes past a subtree's bound. When a tenant's own rate is 0, because the budgets below hold all of it, and the child that holds it is spent, one changeset that gives a new child a budget and lowers the spent child's by as much admits writes in the new child.
- Once the budgets below a tenant hold all of it, its own refusable writes are refused until a child's budget is lowered.
- A restart takes the running clock back to the last entry's running time, so a `Retry-After` given before it is short by that time.
- Decisions are charged to usage and refused by no budget. The decision budget of [ADR 0030](0030-controllers-run-on-declared-reads-and-due-times.md) is another thing: it counts one controller's decisions about one object.
- The root's budget cannot be set by a person: the root tenant's object is the release's.
- The running time admission reads is bounded for one proposing member only.

### What a tenant can still learn about what it may not read

Every answer about a tenant outside the token's line is the answer for one that does not exist. Three channels were found beside those answers:

- **Whether an object exists in a tenant above.** A plan that said "no such object" for one name and "not offered to you" for another told the two apart. Closed: a plan answers every reference it cannot confirm with one line, the same bytes in every case, that it resolves if the object exists and is offered. After the commit the view says that it waits or is withheld. Cost: a mistyped name in another tenant gets the vaguer line; a token that reads the other tenant gets the exact one.
- **How full a quota above is.** A tenant with a memory quota counts against its parent as a whole, so nothing a member does meets the parent's limit. A tenant with none draws on its parent's, and its members can find what is left by asking for more and less. Stated and not closed: the plan that makes such a tenant warns of it, and a refusal gives the parent's figures only to a token that may read it. The way to close it is to give the tenant a quota. A quota of tenants has the same channel, the same warning and the same way to close it.
- **How much the cluster writes.** Log indexes count every tenant's entries, and the time a commit waits shows how busy the store is. Stated and not closed: hiding it would make each read point a sealed value in every answer and every script, and leave the timing.

### What an answer about a workload tells of the cluster

Whoever does not read the root is told:

- **Of nodes,** only of the one that their own object's rows or its volumes name: its name, and whether it is heard. What a controller waits for is told as "a node" where it is another's. A wait for room gives what the workload needs and no node's figures.
- **Of a fault of the control plane,** that there is one. Its text is in the log.
- **Of a secret of their own tenant,** no more than the rows they read tell: a reference names it, and so does the diagnosis of a value that is lost (R0501), with the secret's name and identity, the versions, and whether the file is gone or cannot be read or opened. A changeset's outcomes leave a secret out, as a diff does.
- **Of a volume,** where its data is and what its node says of it: a word of a closed list, and the volume's own size where there is no room for it (R0112). The node's own words and what its volume group has free are the root's. So is that a copy which is set aside waits until another has gone, which is so only while little is free. The tenant is told until when its copy is kept, and that it goes sooner if the node needs the room; the plan of a delete tells the root alone whether that is so now (W0301).
- **Of a DNS zone,** the types of the records that a route's name holds and that the cluster did not write (R0213). Their values are the root's.
- No command that would be refused.

An object that is another tenant's and one that is not there give the same bytes. These answers are of now alone, since what nodes say and what a controller would do is not kept: a question for an earlier index is refused (A0400). The writer of an object is named to whoever reads the object, also where that is a person of the root. The figures of the store, a controller's own and a what-if are the root's (A0101). The store's digest reads all of it, so the status has it only when it is asked for.

`rewrite/scripts/views.sh` asks every route as a reader, a writer and an agent of one tenant, and looks for every name, identity and figure of another in each answer. The time an answer takes was measured once, with 3,000 questions about what is another's and as many about what is not there: the medians, of about 1.6 ms, differed by 21 µs at most. Not closed: whoever asks often enough may still tell the two apart.

### Tenant queries run outside the control plane

A query engine cannot be its own limit. Inside one process, one call to a built-in SQLite function never checks the interrupt and ran 6.7 s past a 200 ms deadline, and SQLite's heap limit is per process, so one tenant's queries made another tenant's fail for lack of memory ([spike-query-security.md](../research/spike-query-security.md)). The decision for tenant queries:

- **They run in worker processes** under operating-system limits: a cgroup per worker with a memory limit and no swap, CPU per tenant, a process count. A worker is killed at its deadline plus a small margin. SQLite's own limits stay as the first, graceful line, not the bound. Killing a worker also releases its snapshot, which bounds how long one query can hold back the store's checkpoints. It does not bound a tenant: in the prototype, one slot running deadline-length queries back to back let the write-ahead log reset only 1 time in 19. No estimate of a query's cost before it runs was built: SQLite's plan could not tell a filtered query from an unfiltered one, and the deadline stood in for it.
- **Only functions whose cost is linear in a capped input are offered.** Text lengths are capped, and functions that can amplify their input, such as `replace`, `printf`, `trim`, `instr` and `glob`, are not there.
- **Query admission is per tenant:** a cap per tenant, a cap in total, and a queue that serves the waiting tenant with the fewest running queries first. A query is charged to the tenant the actor authenticated as, never to a tenant it holds a grant on: charging an actor's grant let one tenant spend another's budget, cutting that tenant from 605 queries to 48 in the same time.
- **Each result names the time its data is from.** Where tenant queries read is open ([ADR 0009](0009-sqlite-under-raft-in-process.md)).

## Considered Options

- **A first-in, first-out write queue.** Rejected: a newcomer waits behind every write a runaway has in flight, about 32 turns against a runaway with 32 connections.
- **One flat queue of tenants, the one served least recently first.** Rejected: a tenant never served went first, so one changeset that created 1,000 tenants, then one write into each, held a victim to 0.1% of turns and a 5.0 s wait; and a writer rotating over N tenants made a victim wait N + 2 turns with only 3 tenants ever waiting.
- **Global rate limits now, fairness later.** Rejected: once tenants share a control plane without budgets, adding them breaks whoever was using more than their share, and Kubernetes' history shows the retrofit is slow.
- **Clamping every charge to a write budget's range, −C to C.** Rejected: one entry larger than C, admitted at a level just above zero, would cost at most C plus that level, and the bound would fail for it.
- **Refusing deletes and a parent's budget changes while a tenant is in debt.** Rejected: a tenant in debt could not take down what it runs, and a parent could not slow a runaway child. Cost: such entries need a bound of their own, the allowance.
- **Charging deletes and child budget changes to the parent's level, refusable.** Rejected: a parent in debt could then neither delete nor lower a child's budget, the way out the never-refused list exists for.
- **A budget made below another starting full.** Rejected: a parent could mint ten minutes of a child's rate each time it removes and makes the child's budget.
- **Authorization per object after the query runs.** Rejected: it leaks counts and timing, and it reads rows only to throw them away.
- **Tenant queries inside the control-plane process, bounded by SQLite's interrupt and heap limit.** Rejected: neither bound holds against a single function call or another tenant's memory use.

## Consequences

- Decisions are proposals and pass the same admission and fair queue as changesets ([ADR 0003](0003-declared-decisions-and-observed.md), [ADR 0027](0027-admission-and-idempotent-requests.md)). The queue orders writes by rate and reserves no quota, so a controller that grows into free headroom can take quota an approved plan needs. Whether quota is charged when declared objects are admitted is open in ADR 0027.
- Workloads, volumes and other objects have no limit on their number, only what a changeset, a quota and a write budget bound.
- With worker processes the per-query budget holds, and the per-tenant budget does not yet. On one Linux VM a kill landed up to 31 to 49 ms past the deadline with 8 tenants at their cap; a light tenant's short queries waited behind deadline-length ones, p99 147, 199 and 492 ms with 8, 16 and 32 tenants at their cap; idle workers kept the snapshots they last read open; and the supervisor's CPU, about one and two CPUs, was charged to no tenant. Each needs a mechanism before tenants share a store at scale (Open).
- A revoked grant keeps working for as long as the data tenant queries read lags the store, plus any query already running, unless grants are resolved from the live store (Open).
- A tenant whose load does not fit shared budgets can move to a nested cluster ([ADR 0021](0021-nested-clusters.md)).

## Open

- **What a role contains:** a fixed set of roles, or permissions per kind and operation.
- **How a person grants a delegation.** An agent's token line is made by whoever keeps the token file, not by the person the agent acts for. Whether a person delegates by an object of their own, with a ceiling, a subtree and an expiry, is not decided.
- **A process per query, or a pool of workers per tenant.** A process per query gives each query a fresh address space and costs about 4 ms on Linux, and its kill lands later, up to 92 ms past the deadline. A pool costs about 0.1 ms per query, but its workers must be retired and their snapshots released, and a dying worker and its replacement can briefly share one slot's memory limit.
- **How grants are resolved for a query.** From the live store at the start of each query, which removes the revocation delay at the cost of a read against the writer's state for every query; or from the same data the query reads, which makes the data's age the revocation bound. History reads take the first, and it is recommended, not yet confirmed. Cost: a person granted access today can read the tenant's past from before the grant, and a person whose grant was revoked cannot read that past at all.
- **Whether tenant controllers and derivations run out of process too.** Tenant queries do, because the engine could not limit itself; whether CEL and WASM evaluation of tenant code needs the same boundary is open in design.md.
- **The mechanisms the per-tenant query budget still needs:** a kill that stays within its target as more tenants reach their cap; a light tenant's short queries kept from waiting behind deadline-length ones; idle workers retired so that the snapshots they last read close; a tenant's share of the time snapshots are held, which back-to-back queries exceed; and the supervisor's own CPU charged to the tenant it works for ([spike-query-security.md](../research/spike-query-security.md)).
- **Whether a write turn is counted or timed.** The bound counts turns, so in time it grows with whoever sends the largest changesets, up to the limits on one. On a disk store in a virtual machine with 4 processors that the load's clients share, a turn of 1,000 objects of 18 fields takes about 70 ms, 154 ms at most. A small apply beside 32 writers of them takes 63 to 89 ms at the median over ten short runs, against 0.9 to 1.4 ms alone, and 265 ms at most. It waits for the turn that is out and no more, so charging turns by size would not shorten that; only a smaller limit on a changeset would.
- **What keeps reads from slowing writes.** The shares keep one tenant's readers from another's and from the write turn. The disk and the CPU they use have no share, and a tenant's reads have no budget in bytes. On the same machine beside 32 clients that list 1,000 objects of one tenant, a list of a third tenant's 1,000 objects takes 51 to 98 ms at the median and 145 ms at most, and a small apply 2.0 to 3.5 ms at the median, 2 to 3.4 times its time alone.

## Not built yet

- **Pages for lists.** Only `referrers` has them.
- **Tokens:** an end in the credential file that the tool refuses by itself, and a refusal that says when a token ended.
- **Usage:** the 1,024 bytes and the decisions share in the answer of `GET /v1/usage`, which has the changes share's payload bytes alone.
- **The write budget:** the check before the queue, and a check of the bounds from the kept log.
- **Query workers,** SQL itself ([ADR 0012](0012-sql-over-a-logical-schema.md)), subscriptions and their counts, budgets on evaluation, on history and on observations, weights in the queue, and offers between tenants.
