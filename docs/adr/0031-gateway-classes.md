---
status: accepted
---

# Gateways have classes with fixed abilities

Kubernetes lets several gateway implementations coexist through GatewayClass, which users value, but what an implementation cannot do is found only when something fails. Here a cluster can run several gateways, and each has a class from a closed set: **Built-in** (the project's Go proxy on nodes, the default and the reference), **Cloud L4** (a cloud TCP load balancer or announced address in front of built-in gateway nodes), **Managed L7** (a cloud application load balancer or a CDN in front) or **Tunnel** (an outbound tunnel for a cluster behind NAT). A provider implements a class fully or not at all, and each class states what it cannot do, such as hold a connection while a scaled-to-zero workload wakes. A route names a gateway or gets its tenant's default, and the plan states what the chosen class loses. This is the pattern volume classes ([ADR 0006](0006-volume-classes.md)) and isolation classes ([ADR 0013](0013-isolation-classes.md)) already use, applied to the edge that [ADR 0010](0010-integrated-inside-pluggable-at-the-edges.md) keeps pluggable.

## Considered Options

- **One built-in gateway, with providers only for the public address.** Rejected: no way to run separate private and internet gateways, or to put a managed load balancer or tunnel in front as a first-class choice.
- **A fully pluggable data plane, with third-party gateways as full implementations.** Rejected: it is the pluggable-in-the-middle model ADR 0010 rejects, and features that depend on the gateway (waking, sign-in, rollouts) would vary by implementation.

## Consequences

- The built-in class is always available and is what other classes are measured against.
- Gateway providers join the provider interfaces that ship one default.
- Cloud L4 adds nothing to test beyond the built-in class, since it only forwards to it. Managed L7 and Tunnel providers state their lost abilities, and the plan surfaces them per route.
