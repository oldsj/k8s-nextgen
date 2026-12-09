---
status: proposed
---

# Gateways have classes with fixed abilities

Kubernetes lets several gateway implementations coexist through GatewayClass, which users value, but what an implementation cannot do is found only when something fails. Here a cluster can run several gateways, and each has a class from a closed set: **Built-in** (the project's Go proxy on nodes, the default and the reference), **Cloud L4** (a cloud TCP load balancer or announced address in front of built-in gateway nodes), **Managed L7** (a cloud application load balancer or a CDN in front) or **Tunnel** (an outbound tunnel for a cluster behind NAT). A provider implements a class fully or not at all, and each class states what it cannot do, such as hold a connection while a scaled-to-zero workload wakes. A route names a gateway or gets its tenant's default, and the plan states what the chosen class loses.

A gateway is owned by the tenant that runs it, and that tenant offers it to other tenants. A route in another tenant refers to an offered gateway with a typed reference, through an offer, and a tenant's default gateway is such a reference. A route carries its own hostname and lives in its own tenant, so there is no central list of listeners for a gateway's owner to edit, and the design needs no object like Kubernetes' ListenerSet. Kubernetes added ListenerSet to the Gateway API, in its Standard channel from v1.5 in April 2026, because hostnames, ports and TLS settings were listeners on the central Gateway object, so every new hostname or certificate needed the gateway's owner ([Gateway API v1.5 announcement](https://kubernetes.io/blog/2026/04/21/gateway-api-v1-5/) and [GEP-1713](https://gateway-api.sigs.k8s.io/geps/gep-1713/), cited for that history and its reason, read through a search summary and not quoted). This is the pattern volume classes ([ADR 0006](0006-volume-classes.md)) and isolation classes ([ADR 0013](0013-isolation-classes.md)) use, applied to the edge that [ADR 0010](0010-integrated-inside-pluggable-at-the-edges.md) keeps pluggable.

## Considered Options

- **One built-in gateway, with providers only for the public address.** Rejected: no way to run separate private and internet gateways, or to put a managed load balancer or tunnel in front as a first-class choice.
- **Hostnames and certificates as listeners on the gateway object**, as Kubernetes' Gateway was before ListenerSet. Rejected: every new hostname or certificate would need the gateway's owner, the problem ListenerSet was added to solve.
- **A fully pluggable data plane, with third-party gateways as full implementations.** Rejected: it is the pluggable-in-the-middle model ADR 0010 rejects, and features that depend on the gateway (waking, sign-in, rollouts) would vary by implementation.

## Consequences

- The built-in class is always available and is what other classes are measured against.
- A route's reference to a gateway in another tenant holds only while that tenant offers it, and withdrawing the offer is checked against the routes that refer to it, as any reference is.
- In the first build, offers are not built, so gateways live in the root tenant only and a route or tenant names its gateway as text. That is a first-build limit, not the design ([experiments/first-build/plans/home-trial.md](../../experiments/first-build/plans/home-trial.md), "Build log: slice 3").
- Gateway providers join the provider interfaces that ship one default.
- Cloud L4 adds nothing to test beyond the built-in class, since it only forwards to it. Managed L7 and Tunnel providers state their lost abilities, and the plan surfaces them per route.
