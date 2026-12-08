---
status: proposed
---

# Failures are declared diagnoses, not free text

A controller cannot report a failure as a free-text message. Every failure it can report is declared in advance as a diagnosis with a stable code, typed facts, a root cause followed across objects, and a fix where one is known, and each message has a test. Kubernetes reports failures as free-text events scattered across objects, which is quick to write and forces every user to learn where the clues are kept. Declaring diagnoses costs more for whoever writes a controller and makes failures queryable, documentable and testable for everyone who uses it.

## Considered Options

- **Free-text reasons and events.** Rejected: nothing can be queried or tested, wording drifts, and the user assembles the cause by hand.
- **Free text now, structure later.** Rejected: once controllers and tools depend on message strings, they cannot be given structure without breaking those users.

## Consequences

- Adding a failure mode to a controller means declaring a diagnosis and writing its test.
- A kind that someone adds declares its own diagnoses along with its schema.
- A changeset records an outcome, and apply waits for it by default.
- A diagnosis reports what was observed. It does not guess at causes the system cannot see.
