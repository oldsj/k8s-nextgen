---
status: proposed
---

# No control plane above the clusters

The reasons that remain for running a second cluster are limiting the damage of a control-plane failure and serving disconnected or separately accredited environments. A hub that holds fleet state and pushes changes down is a control plane whose failure spans every cluster, and it cannot reach a disconnected one, so it defeats both reasons. Clusters instead stay independent: a change travels as a bundle, each cluster applies bundles under its own policy, a cluster vouches for a bundle with a signed endorsement, and promotion from one cluster to the next is a policy on the receiving cluster.

## Considered Options

- **A hub control plane holding fleet state.** Rejected for the reasons above. Kubernetes federation also failed twice in this shape, first by copying the single-cluster API and then by wrapping every type.

## Consequences

- No single place shows the state of every cluster. A fleet-wide view has to be assembled from each cluster, as a tool on top.
- A change cannot be applied to several clusters atomically.

## Not built yet

Bundles, endorsements and promotion. A cluster stands alone today.
