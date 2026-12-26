---
status: proposed
---

# Failures are declared diagnoses, not free text

Kubernetes reports failures as free-text events scattered across objects, which is quick to write and forces every user to learn where the clues are kept. Declaring diagnoses costs more for whoever writes a controller and makes failures queryable, documentable and testable for everyone who uses it.

## Decision

A controller cannot report a failure as a free-text message. Every failure it can report is declared in advance as a diagnosis with a stable code, typed facts, a root cause followed across objects, and a fix where one is known, and each message has a test.

A diagnosis is about one object, and its cause is followed along references when it is read. An object has at most one open diagnosis from each controller that diagnoses it. A domain is the one object with two: its certificates half and its records half are written by separate controllers, and neither failure explains the other.

A workload that is not ready by its deadline while a workload it calls is not ready gets a diagnosis that names the callee's open diagnosis, and explain follows that chain to the deepest known cause ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)). Of two that call each other, one names the other as its cause only when that one has a fault of its own, such as an exit; two that only wait each say what they wait for (R0105). Otherwise a cycle hides the real fault, as it did in the prototype. A caller names its callee by name and identity, and by the callee's code only when both are in one tenant. When the caller becomes ready its diagnosis ends by itself, with no change to the caller. Explain and the list of problems tell the deepest cause itself, the first ten workloads on the way to it and how many steps there are; a circle is told as one, and a cause in a tenant that the asker may not read is told as being in another tenant, with no name, kind or code.

A workload's diagnosis stands until the workload is ready, has another in its place, or is gone. A new generation or revision that is placed ends none: it is no evidence that anything is well, and the row that says how it ended can be held for up to 30 s by its controller's budget ([ADR 0030](0030-controllers-run-on-declared-reads-and-due-times.md)). While a newer revision is declared, the diagnosis says at which revision it was seen. The outcome of the newer one is not judged by it, so an apply that mends a workload does not fail for what it mends. R0111, R0117 and R0120 say where a workload is, and end when that is over.

- Cost: while a mend starts, the problem that it mends is still listed.
- Limit: a workload that was ready, and ends while that budget is spent, has no diagnosis until its row is written. `explain` says meanwhile that nothing of it runs.

When a diagnosis opens and ends, and how often, follows [ADR 0028](0028-evidence-outcomes-and-watches.md).

## Considered Options

- **Free-text reasons and events.** Rejected: nothing can be queried or tested, wording drifts, and the user assembles the cause by hand.
- **Free text now, structure later.** Rejected: once controllers and tools depend on message strings, they cannot be given structure without breaking those users.

## Consequences

### Declaring one

- Adding a failure mode to a controller means declaring a diagnosis and writing its test.
- A kind that someone adds declares its own diagnoses along with its schema.
- The kind revision holds them: a code, a title, typed facts, a message and help. Until tenant controllers exist, only the release's kinds declare them. Whether a process exited on start is decided by whether it was ever ready in that execution, as its node reports, not by how long it ran: a process that crashed 4 s after each ready was never reported as exiting on start.
- **A code may be declared before the code that raises it is built,** with its facts, message and help, so a later slice changes no seed. A value a release declares and does not build is refused at plan by name, with P0525 or the kind's own code, so nothing half-built is applied. Where a declared message would not be true and the seed that holds it is closed, admission builds the words under the same code. Cost: a diagnosis's facts are fixed once a store holds one (P0514), so a declared code's facts can still be changed only while no store holds it.
- **Refusals and warnings about backups.** W0306 says that a set is larger than one run holds, and W0307 which volumes a new call or mount has backed up more often than before. W0305 warns, when a volume is made or its backup turned on, that nothing backs it up and its data is on one disk only. R0904 refuses a delete of the backup target while a volume of any tenant is backed up to it. R0309 refuses a `from_backup` on a volume that is already made; it comes with restores ([ADR 0006](0006-volume-classes.md)).
- A diagnosis reports what was observed. It does not guess at causes the system cannot see.
- A diagnosis holds no source position of its own. The view reads it from the revision of the object the diagnosis is about.
- A changeset records an outcome, and apply waits for it by default.

### From the node to the words

- **What a node could not do reaches the control plane as a code with figures, never as a sentence.** If the control plane matched on words, a change of wording could turn a diagnosis off with every test passing. The node protocol has a closed list of reasons, each with its own typed facts ([ADR 0033](0033-the-node-link.md)): a volume group with no room says which group, how much was asked and how much is free.
  - The same holds between a controller's function and what prints its answer: the function returns a value, and one crate turns values into words. What a tool printed may travel beside a reason, cut to 512 bytes, in a type that can be shown and not compared, so code that reads it does not compile.
  - A diagnosis's facts are the same: a figure, a name or a word of a closed list, with a tool's own words in the fact `error` alone, and only where they are about the workload.
  - What a node says of a volume, of the room it has, of a fault of its own, or of a tool that it runs for itself, names what is the node's: the agent's log has it, and what explain tells the root. A workload's tenant reads them as they are stored, so none holds a figure of a node, the name of a node that is not the workload's own or its volume's, or anything of another tenant.
  - Cost: a new kind of failure on a node is a new version of the protocol; until then it arrives as `internal` with the tool's words.
- The facts a diagnosis needs come from the node agent through a typed protocol ([ADR 0028](0028-evidence-outcomes-and-watches.md)), so a diagnosis's test covers the agent's side as well as the control plane's.
- What a TCP readiness probe observes is a completed handshake, not an application that answers. Under gVisor the handshake completed before the application called `accept`, and a process that accepted connections and never answered was ready, with its caller ready too while the caller's requests timed out ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)).

### Codes and what they mean

- A held workload ([design.md](../design.md#workload-unit)) is diagnosed R0113, which says since when and by whom. It replaces the workload's open diagnosis while the hold stands, through the same damping as any change of code, and ends `lifted`. Cost: while held, the workload's other diagnoses, a missing volume (R0112) among them, are not shown; they come back after the lift if they still hold.
- A declared file the node could not deliver is diagnosed R0114, with the path and the node's words, and counts as a failed start with backoff. R0115 is not used again: it was the first build's, for files withheld because a node's set could not carry them, and nothing is withheld for room here.
- A workload that no node has room for, or whose needs no node delivers, is R0120, with the memory and the room for new volumes it needs, and what no node delivers. Where a node could take it but for the work being on another, that is a path between nodes ([ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md)). What the nodes have free is not among its facts, since other tenants' workloads make that figure. An instance that ended because it had as many processes as it may is R0121: without it that end reads as an exit with status 2 and no reason.
- A workload on a silent node is diagnosed R0117: `controller:diagnoses` opens it on each workload whose node's session has expired, naming the node and since when, and its words say why the workload stays: it says nothing, and the line `cut_off: replace-now` would move it; it mounts a volume on that node; or it declares `replace-now` and no other node can take it. A workload that declares `replace-now` is not diagnosed while another node can take it, since it is placed there. R0117 ends when the node has a connection open again, or when the instance is placed on another node ([design.md](../design.md#when-the-control-plane-is-unreachable)). A new line goes into the words, since P0514 refuses a change to a declared code's facts in a later release.
- An instance that needs a node it has no path to is diagnosed R0118, naming the other node and why. It is opened from the session's record of what a node's set lacks, which is held in memory and written nowhere, and ends when the path exists. Its help names the node that lacks the path, which may be the instance's own node or the other.
- A workload that fails after a changeset removed one of its declared calls is diagnosed R0119, in place of the diagnosis it would have had, R0102, R0104 or R0105. `controller:diagnoses` opens it when three things hold: the changeset removed the call after the start of the workload's last ready generation, the call is still removed, and the workload it named still exists.
  - It names the other workload, the changeset, who wrote it and when, and keeps the code and first line of the diagnosis it stands in for.
  - It ends `ready` once a generation has stayed ready for the settle time an outcome waits, and `retired` with the workload. When the call is declared again or the other workload is gone, it stays until the workload is ready or fails, and the diagnosis of that failure replaces it at once, past the damping.
  - It is read from the store alone: no instance gains a path to the node's resolver, and nothing is read on a node ([ADR 0023](0023-networking.md) is not widened). So it says what changed, not why the workload fails.
  - It does not see an application that stays ready while its requests fail, a call that was never declared, or anything an instance tried on its node, and it can name a removal that is not the cause, which its help says.
  - `controller:diagnoses` finds the last ready generation from its instance's history and recorded ends, not from outcomes, because `controller:outcomes` reads diagnoses and a controller that read both would be a cycle (P0801). A generation replaced by a new revision records no end, and counts as ready when it ran for its `ready_within` and the settle time with no diagnosis open.
- A caller whose callee is not up starts at once, and its diagnosis names the callee's ([ADR 0008](0008-identity-references-and-deletion.md)).
- A refusal the command-line tool makes before a plan has a code of its own, T0101 to T0206, declared in the tool in the form a kind declares a diagnosis. It is not stored, because nothing reached the server.
- A refusal of an ask has a code of its own that is not stored, as the tool's are not: P0526 refuses `nextgen backup now` and names why ([ADR 0006](0006-volume-classes.md)).
- P0409 refuses a person's write of a file's content.

- Scenarios it must survive: a chain of three workloads whose last exits on start and is then fixed; a cycle of two workloads, neither ready, where the real fault must still show (both run on fake nodes by `rewrite/scripts/controllers.sh`); a process that becomes ready and then crashes, which is not reported as exiting on start; a child process killed for memory while the main process runs, which restarts nothing in a class with a guest kernel (R0108); in the Sandbox class the whole instance ends and is diagnosed as running out of memory ([ADR 0013](0013-isolation-classes.md)).

## Open

- **Whether a caller that is still ready is told when a workload it calls stops being ready.** Only when the caller itself is not ready: nothing is reported that the caller's own check does not show, but a caller that keeps accepting connections while its callee is down shows nothing at all. Always: the caller's view names the callee's diagnosis, as a warning, but a caller that does not really need that callee, or has a fallback, is flagged for a failure it does not have.
- **The order in which a chain of diagnoses ends.** Forced: on a fake node that reported readiness early, a caller's diagnosis ended before its callee's ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)); on a real node the callee's ended before its caller's, in two runs on one VM of the first build. Option A: a caller's diagnosis ends only after its callee's has ended. Cost: the caller's end waits for the callee's evidence to count, even when the caller's own check already passes. Option B: each diagnosis ends on its own evidence, in whatever order that arrives. Cost: a reader can see a caller recover while the callee it needs is still diagnosed.

## Not built yet

The codes of a workload are raised, but these:

- **R0118,** the path between nodes, with `cut_off: replace-now` (M3, [rewrite/PLAN.md](../../rewrite/PLAN.md)). R0309 and R0901 are not declared yet, and come with what raises them.
- **Of the checks of routes, domains and gateways,** plan raises R0201 to R0204, R0206, R0208 to R0211, R0214 to R0216, R0404 to R0409, R0605, R0701 and R0702, and controllers raise R0212, R0213, R0401, R0402, R0410, R0601 to R0604 and R0703 to R0706. R0217 to R0220 and R0411 are declared, and nothing raises them yet ([ADR 0025](0025-sign-in-and-route-reach.md)).
- **A test for each message.**
- **Diagnoses of a tenant's own controllers.**
