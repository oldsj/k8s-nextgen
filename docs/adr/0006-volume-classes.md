---
status: proposed
---

# Volumes come in three fixed classes, with no optional abilities

Fork, snapshot, live moves and scale to zero only mean something for stateful workloads if volumes can follow their instances, but requiring every volume to snapshot, clone and move would exclude shared file storage, databases on raw local disks, and very large volumes. A volume therefore belongs to one of three classes (portable, pinned, shared), each with fixed abilities that a provider implements fully or not at all. What a workload can do follows from the classes of its volumes and is stated in the plan when it is declared.

## Considered Options

- **One class with every ability mandatory.** Rejected: it leaves behind shared storage, raw-disk databases and large volumes.
- **Abilities optional per provider, as in Kubernetes' storage interface.** Rejected: what works is discovered when an operation fails, and snapshots end up inconsistent across providers.

## Consequences

- The set of classes is closed. A storage system that fits none of them cannot be offered as a volume.
- Cloud block storage qualifies as portable only with a stop-and-copy move, so each class has to state the cost of its move for the scheduler.
