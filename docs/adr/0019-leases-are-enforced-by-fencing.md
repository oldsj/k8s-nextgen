---
status: proposed
---

# Leases are enforced by fencing at the volume, not by self-stop timers

A cut-off node cannot tell whether it is isolated or the control plane is down. If a cut-off copy stops itself when its lease expires, a control-plane outage longer than the lease stops every workload with a Portable volume, which is the default class, and the control plane becomes part of the path of running requests. But only the control plane can start a replacement, so while it is down no second copy can appear, and a cut-off copy has no reason to stop. The protection therefore moves to the volume. Each Portable volume's replica holds an epoch. When the control plane replaces an instance it first advances the epoch, and the replica rejects any write carrying an older one. A cut-off copy keeps running under every cut-off behavior; for a Portable volume the control plane by default still waits out the lease before replacing it, and fencing makes a late copy harmless to the volume.

## Considered Options

- **Self-stop when the lease expires** (the earlier design). Rejected: it turns a control-plane outage into an outage of every default stateful workload, and its safety depends on the node's clock agreeing with the control plane's about when the lease ends.
- **Self-stop only when the node can reach neither the control plane nor its volume's replica.** Rejected: it still stops workloads during an outage that a fenced volume would make safe, and it adds a second timer to reason about.
- **Default Portable volumes to Stay, with no replacement while the node is unreachable.** Rejected: a Portable workload on a node that has died would wait for a person, which throws away what the Portable class is for.

## Consequences

- The cut-off behaviors keep their names and now differ only in when the control plane starts a replacement: Stay (never while the node is unreachable), Replace after lease (the default for Portable volumes, after the lease and an epoch advance) and Replace now. No behavior stops an instance on a timer.
- Safety no longer depends on node clocks. The one remaining clock assumption is that the control plane's own clock runs at close to the right rate while it waits out the lease. The wait only avoids replacing on a brief loss of contact; the epoch is what prevents two writers.
- Fencing covers the volume, nothing else. A late copy can still serve stale reads, and anything it does outside its volume, such as calling another service, is not fenced. The plan says so for Replace after lease.
- The epoch is part of the Portable class: every Portable provider must reject writes from a stale epoch, or it does not implement the class. For cloud block storage this is a forced detach through the cloud's API before the replacement attaches.
- The default Portable provider replicates synchronously, so a write is committed only when the replica has checked its epoch and accepted it. A cut-off copy that cannot reach its replica blocks on writes instead of diverging. Whether synchronous replication costs too much is checked in [research/volume-storage.md](../research/volume-storage.md). The mechanism, DRBD under the project's own control logic, is [ADR 0029](0029-volume-replication-on-drbd.md).
- Two copies need a third vote. It is the control plane, plus an optional diskless witness that holds the epoch and no data. Without a witness, a volume that loses its replica while the control plane is unreachable stops writing until the control plane returns.
- Waiting out the lease is the default. A workload can choose Replace now instead, which for a Portable volume advances the epoch first and replaces at once. Once the replica has acknowledged the new epoch, the lease wait guards only against stale reads.
- A cut-off node can wake a scaled-to-zero instance only if it holds the current epoch of the instance's Portable volumes.
- A workload that declares that it replicates its own data (Postgres with Patroni, CockroachDB) is steered by the plan toward Pinned volumes, and the plan states that it then cannot be forked or moved live. A named option, Portable with one copy, keeps fork and scale to zero without replicating twice. Its own replication protocol, not the volume, decides which member may write.
