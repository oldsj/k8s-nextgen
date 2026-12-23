---
status: proposed
---

# Integrated inside, pluggable at the edges

Kubernetes is pluggable in the middle (network plugin, storage plugin, container runtime, ingress), which gives every installation a different combination and puts the work of making them fit on the operator. Here everything below the API is one product with one supported path, designed and tested together: the node operating system, the node agent, the network, default storage, the command-line tool and the console. Provider interfaces exist only where the system meets something it cannot choose for the user: which cloud or hardware supplies machines, which identity provider, which external secret manager, where long-term telemetry goes.

## Considered Options

- **Integration everywhere, with no provider interfaces.** Rejected: the system would be unusable in an environment its author did not anticipate.
- **Interfaces and alternatives at every layer, as in Kubernetes.** Rejected: the matrix of combinations is a large part of Kubernetes' complexity, and none of it is needed here.

## Consequences

- Requirements on machines are stated up front, and some users are left out on purpose.
- A user who wants a different network or runtime has no supported way to get one.
- Every built-in part is maintained by this project for as long as it exists. Kubernetes moved its built-in cloud providers and volume drivers out at great cost, which is why the edges keep interfaces.

## Not built yet

The managed node image, the console, and every provider interface.
