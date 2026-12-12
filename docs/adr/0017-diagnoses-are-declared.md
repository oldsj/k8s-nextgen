---
status: proposed
---

# Failures are declared diagnoses, not free text

A controller cannot report a failure as a free-text message. Every failure it can report is declared in advance as a diagnosis with a stable code, typed facts, a root cause followed across objects, and a fix where one is known, and each message has a test. Kubernetes reports failures as free-text events scattered across objects, which is quick to write and forces every user to learn where the clues are kept. Declaring diagnoses costs more for whoever writes a controller and makes failures queryable, documentable and testable for everyone who uses it.

A diagnosis is about one object, and its cause is followed along references when it is read. An object has at most one open diagnosis from each controller that diagnoses it. A domain is the one object with two: its certificates half and its records half are written by separate controllers, and neither failure explains the other. A workload that is not ready by its deadline while a workload it calls is not ready gets a diagnosis that names the callee's open diagnosis, and explain follows that chain to the deepest known cause ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)). In the prototype a cycle defeated this: with two workloads that each called the other, neither ready, explain stopped at the repeat and gave the other workload's diagnosis as the deepest known cause, which hid the real fault. The first build's explain stops at a cycle and says so; the scenario where the real fault must still show has not run. When the caller becomes ready its diagnosis ends by itself, with no change to the caller. When a diagnosis opens and ends, and how often, follows [ADR 0028](0028-evidence-outcomes-and-watches.md).

## Considered Options

- **Free-text reasons and events.** Rejected: nothing can be queried or tested, wording drifts, and the user assembles the cause by hand.
- **Free text now, structure later.** Rejected: once controllers and tools depend on message strings, they cannot be given structure without breaking those users.

## Consequences

- Adding a failure mode to a controller means declaring a diagnosis and writing its test.
- A kind that someone adds declares its own diagnoses along with its schema.
- The kind revision holds them: a code, a title, typed facts, a message and help. Until tenant controllers exist, only the release's kinds declare them. Whether a process exited on start is decided by whether it was ever ready in that execution, as its node reports, not by how long it ran: a process that crashed 4 s after each ready was never reported as exiting on start.
- A refusal the command-line tool makes before a plan has a code of its own, T0101 to T0206, declared in the tool in the form a kind declares a diagnosis. It is not stored, because nothing reached the server. The first build uses T0101 to T0105, T0201 and T0203.
- A held workload ([design.md](../design.md#workload-unit)) is diagnosed R0113, which says since when and by whom. It replaces the workload's open diagnosis while the hold stands, through the same damping as any change of code, and ends `lifted`. Cost: while held, the workload's other diagnoses, a missing volume (R0112) among them, are not shown; they come back after the lift if they still hold.
- A declared file the node could not deliver is diagnosed R0114, with the path and the node's words, and counts as a failed start with backoff. Declared files withheld because the node's assignment set cannot carry them open R0115 on the workload at once, while the instance is placed, and plan gives the same code as a warning before the change; it ends when a set carries the files again ([design.md](../design.md#workload-unit)).
- A diagnosis holds no source position of its own. The view reads it from the revision of the object the diagnosis is about.
- A changeset records an outcome, and apply waits for it by default.
- A diagnosis reports what was observed. It does not guess at causes the system cannot see.
- What a TCP readiness probe observes is a completed handshake, not an application that answers. Under gVisor the handshake completed before the application called `accept`, and a process that accepted connections and never answered was ready, with its caller ready too while the caller's requests timed out ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md); [NODE-NOTES.md](../../experiments/tracer-bullet/vm/NODE-NOTES.md)).
- A caller whose callee is not up starts at once, and its diagnosis names the callee's ([ADR 0008](0008-identity-references-and-deletion.md)).
- The facts a diagnosis needs come from the node agent through a typed protocol ([ADR 0028](0028-evidence-outcomes-and-watches.md)), so a diagnosis's test covers the agent's side as well as the control plane's.
- Scenarios it must survive: a chain of three workloads whose last exits on start and is then fixed; a cycle of two workloads, neither ready, where the real fault must still show; a process that becomes ready and then crashes, which is not reported as exiting on start; a child process killed for memory while the main process runs, which restarts nothing in a class with a guest kernel (R0108, run in the first build on the fake node only); in the Sandbox class the whole instance ends and is diagnosed as running out of memory ([ADR 0013](0013-isolation-classes.md)).
- In the first build no message has a test of its own. The demonstration scripts fix many messages, and some codes appear in no script, so those can degrade unnoticed.

## Open

- **Whether a caller that is still ready is told when a workload it calls stops being ready.** Only when the caller itself is not ready: nothing is reported that the caller's own check does not show, but a caller that keeps accepting connections while its callee is down shows nothing at all. Always: the caller's view names the callee's diagnosis, as a warning, but a caller that does not really need that callee, or has a fallback, is flagged for a failure it does not have.
- **The order in which a chain of diagnoses ends.** Forced: on a fake node that reported readiness early, a caller's diagnosis ended before its callee's ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)); on a real node in stage 4, the callee's diagnosis ended before its caller's, in both passing runs of the script on one VM ([experiments/first-build/plans/stage4.md](../../experiments/first-build/plans/stage4.md), "Build log: the full script on the real node"). Option A: a caller's diagnosis ends only after its callee's has ended. Cost: the caller's end waits for the callee's evidence to count, even when the caller's own check already passes. Option B: each diagnosis ends on its own evidence, in whatever order that arrives. Cost: a reader can see a caller recover while the callee it needs is still diagnosed.
