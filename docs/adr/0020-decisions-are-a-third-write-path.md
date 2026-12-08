---
status: accepted
---

# Decisions are a third write path

[ADR 0003](0003-declared-and-observed-objects.md) splits objects into declared and observed, but a controller's decisions (a placement, an instance count, scaling to zero, a re-packing move) fit neither. They need the durability of declared state: a decision lost in a restart is a placement the system no longer knows it made, and explain walks the chain from observation to decision to action, so a decision's history is the answer to "why". They arrive at the rate of observations: the autoscaler and the re-packing scheduler decide continuously, while the store was sized for changesets at human and Git cadence ([research/sqlite-control-plane.md](../research/sqlite-control-plane.md)). Decisions are therefore a third class with their own write path in the replicated store. The latest decision for each object is always kept, and older ones are compacted under their own retention. Each decision copies in the facts it relied on, so the reason survives after the observations it was made from have expired. Controllers damp their decisions so that they do not write on every fluctuation.

## Considered Options

- **Decisions as declared objects.** Rejected: declared history would fill with machine churn and stop being a record of what people and sources asked for, which is the reason ADR 0003 separates observed state.
- **Decisions as observed objects.** Rejected: observed state may be lost on restart and expires, so a placement could vanish and explain would lose its middle link.
- **Decisions referring to the observations they used, without copying them.** Rejected: observations expire, so "why" would stop being answerable after a short time.

## Consequences

- The store has three write paths: declared (through changesets, long history), decisions (replicated, latest kept, history compacted) and observed (cheaper, short retention).
- A decision is larger than a bare choice, because it carries its inputs. Its kind declares which facts it copies.
- Controllers need hysteresis: a scaling decision changes only when the signal has moved past a threshold for long enough. How much each controller damps is part of its kind.
- The store's sizing has been re-run with decision write rates included ([research/control-plane-store-ha.md](../research/control-plane-store-ha.md)). Decision history lives in time-partitioned tables dropped whole, and SQLite stays only if it passes that note's go/no-go benchmarks ([ADR 0028](0028-sqlite-with-raft-from-the-first-build.md)).
- Explain can answer "why" for as long as decision history is kept, not as long as observations are.
