---
status: proposed
---

# The system upgrades itself by expanding first, finalizing, then contracting

The built-in kinds ship as a seed changeset ([ADR 0001](0001-kinds-are-objects.md)), the control plane's Go code depends on code generated from their shapes, and the store holds one revision of each kind ([ADR 0002](0002-one-revision-per-kind.md)). A rolling control-plane upgrade puts binaries N and N+1 on one kind revision at the same time; an automatic rollback after a seed migration leaves binary N on shapes it does not know; and if replicas re-execute changesets, two versions of the code can compute different results from the same log. The system therefore upgrades itself the way CockroachDB does. Release N+1 makes only compatible, expanding changes to the core kinds and the store's own layout. Once every control-plane member runs N+1, an explicit finalize records the new cluster version at one point in the log, and from then on rolling back to N is refused. Contracting changes, which remove what N needed, wait for release N+2. Replicas replicate the results of a changeset, the revisions it produced, never the changeset to be run again.

## Considered Options

- **Each binary migrates the seed on start.** Rejected: the first upgraded member changes shapes the others still depend on, and a rollback cannot undo it.
- **Incompatible seed changes with a stop-the-world upgrade.** Rejected: every upgrade becomes an outage of the control plane, and its rollback is a restore from backup.
- **Replicas re-run changesets.** Rejected: identical results then depend on every replica running identical code, which a rolling upgrade breaks by design.

## Consequences

- Until finalize, an upgrade can be rolled back automatically. After finalize it cannot, so finalize is a deliberate step, a changeset with a plan, that policy can hold for approval.
- Every change to a core kind is written twice, as an expansion in one release and a contraction in a later one. A release that needs a contraction cannot skip the release before it.
- Expanding changes are applied by one log entry, written once every control-plane member runs N+1 and before finalize, so no member ever reads a shape its binary does not know. Contracting changes are applied at or after the finalize entry.
- Behavior is gated like shape. New scheduler, autoscaler or derivation behavior turns on only at the finalized cluster version, so leadership moving between N and N+1 members during an upgrade does not flip what the controllers decide.
- Code that reads a core kind must work at both the previous and the current cluster version until finalize, and an N leader preserves fields it does not understand when it writes results. Mixed-version tests elect an old leader mid-upgrade.
- The previous binary checks the cluster version before writing anything. If finalize has passed it refuses to start, so a node that boots its fallback image after finalize stops instead of corrupting the store.
- Node agents follow the same rule from the other side: the control plane supports agents one version behind, so the plan for finalizing N+2 lists every node whose agent is still on N, and refuses while any reachable node is on that list. A node that is away, such as a powered-off machine or an Intermittent laptop, does not block finalize: it is listed, and when it rejoins its agent upgrades before it receives work. A node that cannot upgrade is retired and adopted again.
- Managed nodes get new agents with their image. Self-managed nodes need their own upgrade path for the agent binary, with a rollback. It is designed before the first release, because it is the first upgrade that will ever run.
- An upgrade can be rehearsed in a nested cluster forked from real state ([ADR 0021](0021-nested-clusters.md)), running the new build against a copy of the cluster's history.
