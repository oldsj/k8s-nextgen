---
status: proposed
---

# Gateways have classes with fixed abilities

Kubernetes lets several gateway implementations coexist through GatewayClass, which users value, but what an implementation cannot do is found only when something fails.

## Decision

A cluster can run several gateways, and each has a class from a closed set: **Built-in** (the project's own edge on nodes, the default and the reference), **Cloud L4** (a cloud TCP load balancer or announced address in front of built-in gateway nodes), **Managed L7** (a cloud application load balancer or a CDN in front) or **Tunnel** (an outbound tunnel for a cluster behind NAT). A provider implements a class fully or not at all, and each class states what it cannot do, such as hold a connection while a scaled-to-zero workload wakes. A route names a gateway or gets its tenant's default, and the plan states what the chosen class loses.

A gateway is owned by the tenant that runs it, and that tenant offers it to other tenants. A route in another tenant refers to an offered gateway with a typed reference, through an offer, and a tenant's default gateway is such a reference. A route carries its own hostname and lives in its own tenant, so there is no central list of listeners for a gateway's owner to edit, and the design needs no object like Kubernetes' ListenerSet. Kubernetes added ListenerSet to the Gateway API, in its Standard channel from v1.5 in April 2026, because hostnames, ports and TLS settings were listeners on the central Gateway object, so every new hostname or certificate needed the gateway's owner ([Gateway API v1.5 announcement](https://kubernetes.io/blog/2026/04/21/gateway-api-v1-5/) and [GEP-1713](https://gateway-api.sigs.k8s.io/geps/gep-1713/), cited for that history and its reason, read through a search summary and not quoted). This is the pattern volume classes ([ADR 0006](0006-volume-classes.md)) and isolation classes ([ADR 0013](0013-isolation-classes.md)) use, applied to the edge that [ADR 0010](0010-integrated-inside-pluggable-at-the-edges.md) keeps pluggable.

The built-in class is built on `hyper` for HTTP and `rustls` for TLS, in the edge program ([ADR 0032](0032-each-privilege-is-its-own-program.md)); on `instant-acme` for ACME, which has renewal information and DNS challenges; and on DNS writes of the project's own, for a short fixed list of providers shipped in the release: RFC 2136 updates signed with TSIG, and Cloudflare's API. A DNS host not on the list is served by delegating the challenge name by CNAME to one that is, and `dns-persist-01` is watched as a way to need no DNS credential at all. Caddy is the model for behavior, a hostname that is served over HTTPS unasked, and is not embedded. ACME runs in the control plane, not in the serving process ([ADR 0025](0025-sign-in-and-route-reach.md); [research/certificates-for-routes.md](../research/certificates-for-routes.md), section 6).

## Considered Options

- **One built-in gateway, with providers only for the public address.** Rejected: no way to run separate private and internet gateways, or to put a managed load balancer or tunnel in front as a first-class choice.
- **`pingora`, Cloudflare's proxy framework.** Not taken: its own files call its `rustls` support highly experimental, its other choices bring a second TLS library, and it has a server and worker model of its own. A small proxy on `hyper` passed the same 17 checks as the first build's gateway in a spike; `pingora` was read and not built ([research/spike-rust-proxy.md](../research/spike-rust-proxy.md)). Cost: safe defaults are the project's to write; the spike's proxy let through a request with two `Host` lines and one with a header over 64 KiB, and it held memory after a burst until its allocator was set.
- **Hostnames and certificates as listeners on the gateway object**, as Kubernetes' Gateway was before ListenerSet. Rejected: every new hostname or certificate would need the gateway's owner, the problem ListenerSet was added to solve.
- **Caddy embedded as a library.** Rejected: its configuration is one document, replaced whole on each change, so every route change would reload it and the store's model and Caddy's would be kept in step; DNS providers are modules compiled in; its automatic HTTPS issues in the serving process, which would put the DNS credential and account key on every gateway node; and raw TCP and UDP are a separate, experimental project. It would have brought a mature proxy, with balancing, health checks and retries, and HTTP/3.
- **CertMagic for certificates.** Rejected: it wants to be both the certificate controller and the storage of certificates, and the store already is both. Backing its storage with secrets would hide certificate state from the store.
- **`x/crypto/acme` for ACME.** Not taken: it has no renewal information (ARI), inferred from its documentation, and renewals that follow ARI are exempt from the issuer's limits as lifetimes fall to 47 days.
- **A fully pluggable data plane, with third-party gateways as full implementations.** Rejected: it is the pluggable-in-the-middle model ADR 0010 rejects, and features that depend on the gateway (waking, sign-in, rollouts) would vary by implementation.

## Consequences

- The built-in class is always available and is what other classes are measured against.
- A route's reference to a gateway in another tenant holds only while that tenant offers it, and withdrawing the offer is checked against the routes that refer to it, as any reference is.
- The built-in class carries one upgrade, a WebSocket handshake, checked both ways: the app's `101` must carry the accept value for the request's key. Any other upgrade, HTTP/2 over cleartext and `CONNECT` are refused before they reach the app. Cost: an app that uses another upgrade does not work behind it, and a WebSocket over HTTP/2 is refused.
- The built-in class bounds what one sender or one route takes from the others: 12,000 connections in all and 250 from one address, or one /64 of IPv6; 250 requests at once from one address and 1,000 to one route; a head of at most 64 KiB and 100 lines within 10 s; a body of at most 16 GiB that never stops for 30 s; 60 s for an application to answer and for a client to take what it is sent.
  - A request that two programs could read in two ways is refused and its connection closed, and a connection also closes after a body sent in chunks over HTTP/1.1.
  - Every header by which an application might trust a sign-in or an address is taken out of what the sender sent, by families of names, in every spelling; no such list is whole, so an application trusts the `X-Nextgen-` headers and no others.
  - Costs: four addresses can fill one public route, everyone behind one address shares its bound, and handshakes a second are not bounded.
- **Until offers exist, gateways live in the root tenant only,** and a route's or a tenant's gateway is a typed reference that resolves in the root from any tenant, by a rule of the release. Deleting a gateway that a route or tenant refers to is refused, naming the referrer and its tenant. A change to a tenant's default gateway that would leave a route that names no gateway served by nothing is refused (R0206), naming the route. A route that names no gateway, in a tenant with no default, is served by the default of the nearest tenant above that has one. A gateway's node is a typed reference to a node object, which may wait, unresolved.
- Gateway providers join the provider interfaces that ship one default.
- The built-in class has no HTTP/3, which needs a library of its own. Load balancing, health checks and retries are this project's own work, and the control plane owns ACME's backoff, the issuer's limits and the ARI schedule.
- Cloud L4 adds nothing to test beyond the built-in class, since it only forwards to it. Managed L7 and Tunnel providers state their lost abilities, and the plan surfaces them per route.

## Not built yet

The built-in gateway serves routes over TLS within the bounds above. Not built: what the control plane sends it, ACME and DNS writes, offers, and the classes Cloud L4, Managed L7 and Tunnel ([ADR 0025](0025-sign-in-and-route-reach.md) has the order).
