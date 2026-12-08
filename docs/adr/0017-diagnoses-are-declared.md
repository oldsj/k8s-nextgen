---
status: proposed
---

# Failures are declared diagnoses, not free text

A controller cannot report a failure as a free-text message. Every failure it can report is declared in advance as a diagnosis with a stable code, typed facts, a root cause followed across objects, and a fix where one is known, and each message has a test. Kubernetes reports failures as free-text events scattered across objects, which is quick to write and forces every user to learn where the clues are kept. Declaring diagnoses costs more for whoever writes a controller and makes failures queryable, documentable and testable for everyone who uses it.

A diagnosis is about one object, and its cause is followed along references when it is read. A workload that is not ready by its deadline while a workload it calls is not ready gets a diagnosis that names the callee's open diagnosis, and explain follows that chain to the deepest known cause ([spike-tracer-bullet.md](../research/spike-tracer-bullet.md)). When the caller becomes ready its diagnosis ends by itself, with no change to the caller. When a diagnosis opens and ends, and how often, follows [ADR 0028](0028-evidence-outcomes-and-watches.md).

## Considered Options

- **Free-text reasons and events.** Rejected: nothing can be queried or tested, wording drifts, and the user assembles the cause by hand.
- **Free text now, structure later.** Rejected: once controllers and tools depend on message strings, they cannot be given structure without breaking those users.

## Consequences

- Adding a failure mode to a controller means declaring a diagnosis and writing its test.
- A kind that someone adds declares its own diagnoses along with its schema.
- A changeset records an outcome, and apply waits for it by default.
- A diagnosis reports what was observed. It does not guess at causes the system cannot see.
- The facts a diagnosis needs come from the node agent through a typed protocol ([ADR 0028](0028-evidence-outcomes-and-watches.md)), so a diagnosis's test covers the agent's side as well as the control plane's.
- Scenarios it must survive: a chain of three workloads whose last exits on start and is then fixed; a cycle of two workloads, neither ready, where the real fault must still show; a process that becomes ready and then crashes, which is not reported as exiting on start; a child process killed for memory while the main process runs, which restarts nothing.

## Open

- **Whether a caller that is still ready is told when a workload it calls stops being ready.** Only when the caller itself is not ready: nothing is reported that the caller's own check does not show, but a caller that keeps accepting connections while its callee is down shows nothing at all. Always: the caller's view names the callee's diagnosis, as a warning, but a caller that does not really need that callee, or has a fallback, is flagged for a failure it does not have.
