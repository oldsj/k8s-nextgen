---
status: proposed
---

# Declared objects, decisions and observed objects are separate, each with its own write path

Kubernetes keeps what was asked for (spec) and what is happening (status) in one object, so every status update rewrites the thing a person declared, and people and controllers contend on the same object.

## Decision

Objects fall into three classes, each with its own write path, durability and retention:

- **Declared objects** record what someone asked for. They change only through a changeset, and their history is a record of people's and sources' choices.
- **Decisions** record a choice a controller made about a declared object: a placement, an instance count, scaling to zero, a re-packing move, a rollout holding at a revision. A decision lost in a restart is a placement the system no longer knows it made, and explain walks the chain from observation to decision to action, so decisions are durable and replicated like declared state. They arrive at machine rate, so each object's current decision is kept in a current table, and older decisions move to time-partitioned history tables that are dropped whole under their own retention. A decision copies in the facts it relied on, so its reason survives after the observations it was made from expire, and controllers damp their decisions so they do not write on every fluctuation.
- **Observed objects** record what is happening (an instance's health, a node's condition). They are written by the system, refer to the declared object they belong to, change constantly, and have the cheapest write path and the shortest retention. An observed kind is a kind of the observed class: its kind object is in the store and checked like any other, and its objects are never in the log. A member keeps each object's current observation in memory, rebuilt from reports after a restart, with no history. So nothing that must survive a restart may rest on an observation alone. How an execution ended is repeated by its node until the control plane says it is stored ([ADR 0033](0033-the-node-link.md)). What a controller decides by, such as the memory a node can give, is a decision about the node, written when it changes enough to matter and not at every report ([ADR 0014](0014-node-modes-trust-tiers-and-lifecycles.md)). Cost: for up to one report after a start, a view says `not heard since the control plane started`.

One act is none of the three: an ask, a person's request for an action that changes no declared state, such as a backup now. Declaring it would show as a change at every later apply of the same file, and a person asked for no change. The command gives its ask an identity and sends it again each second for as long as it waits. The control plane holds an ask in memory for 30 s after it last came: at most 8 of a person, 32 in a tenant and 256 in all. A controller reads it as it reads a node's report, and the decision it leads to records its identity and who asked. A restart loses what is held, and nothing that was met: the command asks again, and is answered from the record. It departs from the rule that a person acts by changeset, and is taken only for actions that leave no declared state behind. The first is `nextgen backup now` ([ADR 0006](0006-volume-classes.md)).

A summary such as "3 of 3 ready" is a query, not a stored field. The separation applies to writing and storage only: reading a declared object returns one view that combines the declaration, the decisions about it and the current observations, and that view is the default way to read. Where outcomes, diagnoses and instances live, and how observations are matched to executions, is [ADR 0028](0028-evidence-outcomes-and-watches.md).

## Considered Options

- **One object with a spec section and a status section, as in Kubernetes.** Rejected: the history of declared state fills with status churn, so it stops being a record of decisions, and the two halves need different write rates and retention that one object cannot give them.
- **Decisions as declared objects.** Rejected: declared history would fill with machine churn.
- **Decisions as observed objects.** Rejected: observed state may be lost on restart and expires, so a placement could vanish and explain would lose its middle link. Nomad, which keeps only heartbeats off its Raft log, writes every allocation through it, and each allocation copies its job and the placement metrics it was chosen by ([state-model-prior-art.md](../research/state-model-prior-art.md)).
- **An ask as a declared field that a changeset sets.** Rejected: the field would be planned and shown as a change every time the declaration is applied again, the fault the first walk found with `from_backup`.
- **Decisions referring to the observations they used, without copying them.** Rejected: observations expire, so "why" would stop being answerable after a short time.

## Evidence against

Omega kept desired and observed state in separate records, and its builders found that this "made it harder to assemble a picture of what was going on". Kubernetes merged the two into one object for that reason (Brian Grant, [The Technical History of Kubernetes](https://itnext.io/the-technical-history-of-kubernetes-2fe1988b522a)). This decision repeats Omega's choice for writing and takes Kubernetes' choice for reading. Omega's difficulty was on the read side, and Kubernetes' difficulty with whole-object rewrites for every heartbeat and status update was on the write side.

## Consequences

- Reading "the state of `api`" always joins several objects, so the query layer has to make that join cheap and natural.
- The store has three write paths: declared (through changesets, long history), decisions (replicated, current kept, history partitioned) and observed (cheaper, short retention).
- A decision is larger than a bare choice, because it carries its inputs. Its kind declares which facts it copies. A placement copies the workload's revision and every field that needs a new placement generation to change: image, command, port, isolation, lifecycle, memory, environment, the declared files and the size of its root and its scratch folders. Fields that apply live are read when used. A placement copies each declared file's path, mode, owner, size and a reference to its content. Each distinct content is stored once in the workload's tenant, named by its SHA-256, so a restart writes no file content. The reference inside a placement's copy is a name, not a stored reference: the workload's own reference holds the content ([design.md](../design.md#workload-unit)).
- Controllers need hysteresis: a scaling decision changes only when the signal has moved past a threshold for long enough. How much each controller damps is part of its declaration, as a decision budget per object ([ADR 0030](0030-controllers-run-on-declared-reads-and-due-times.md)); a controller's own hysteresis, such as the diagnosis bucket, sits inside it.
- Decision write rates are part of the store's sizing ([research/control-plane-store-ha.md](../research/control-plane-store-ha.md)). Which part of sleeping and waking is a decision is open (below). If every sleep and every wake is one, each is at least one replicated write through the store's single writer. At the 1,000 wakes a second that agent platforms target ([research/agent-platforms.md](../research/agent-platforms.md)), wakes alone would be half the 2,000 decisions a second at which benchmark B1 sets its latency limit, and the store's commit latency at that rate on real hardware is not yet known ([ADR 0009](0009-sqlite-under-raft-in-process.md)).
- Decisions are proposals: they pass the same admission as changesets ([ADR 0027](0027-admission-and-idempotent-requests.md)) and the same fair write queue and control-plane quota ([ADR 0022](0022-control-plane-quota-and-authorization.md)). A decision admitted between a plan's approval and its apply can take quota the plan needs; whether quota is charged when declared objects are admitted is open in ADR 0027.
- Explain can answer "why" for as long as decision history is kept, not as long as observations are.
- An instance's output is observed state held on its node, not in the store. It is read through the API from the node and never stored, so it is gone when the node no longer holds it ([ADR 0028](0028-evidence-outcomes-and-watches.md)).

## Open

- **Which part of sleeping and waking is a decision.** A node cut off from the control plane may wake an instance whose memory image and volume epoch it holds ([design.md](../design.md#when-the-control-plane-is-unreachable)), so at least that wake is made without the control plane. Every sleep and wake a decision: explain keeps each one, and a cut-off node's wake is recorded only when it rejoins. Cost: one replicated write per sleep and per wake, at agent-platform rates half of B1's limit. The scale-to-zero policy declared, and each sleep and wake observed by the node. Cost: explain keeps a wake only as long as observations last, and an outcome that depends on one must copy it.

## Not built yet

Declared objects and decisions are built. Not built:

- **The observed class.** No kind has it: nodes' reports are held in the control plane's memory, outside the store.
- **History in partitions** that are dropped under a retention.
- **Sleeping and waking.**
