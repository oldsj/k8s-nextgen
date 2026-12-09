---
status: proposed
---

# People sign in with built-in passkeys or an external provider, and routes separate who from where

People need to sign in at the gateway and the API, and a homelab or a cluster's first admin has no Okta or Google Workspace to sign in with. The cluster therefore keeps a small list of users with passkeys (WebAuthn): a kind in the store, with no passwords and no separate service. Organizations connect an OIDC provider (Google, GitHub, Okta, Entra and others) through the identity provider interface. No identity service is shipped. A route states two independent things: who may use it, `public`, `signed-in` or `members` (signed-in users with a role on the route's tenant), and where it is reachable from, `internet` or `private` (networks the gateway listens on privately, such as a LAN, a cloud's private network or a VPN). The default is `members` and `private`. A route names a hostname, a port or a range of ports on its gateway's addresses; a route never gets an address of its own. A range is there for software such as a game server that takes one UDP port per player.

Hostnames are unique across the cluster. A cluster has any number of domains. Each is declared once, in the tenant it was granted to. A tenant is granted a domain by the tenant above it, as quota and policy come down the tenant tree, and a tenant cannot claim a hostname under a domain granted to another tenant. How a grant is recorded is not yet designed (below). A route's hostname belongs to the declared domain that covers it, the longest match. A route under no declared domain is refused at plan time, and the diagnosis names the fixes in order: declare the domain, choose the cluster's authority, or supply a certificate. After a domain is declared, a route under it needs nothing set: it gets its DNS record and its certificate unasked.

A route's certificate is one of a closed set, and the plan states each one's limits:

- **The domain's shared certificate**, the default. When the domain has a DNS method, it is one wildcard per domain: hostnames stay out of the public certificate logs, a new route waits for no order, and one key serves every name. Cost: hosts are one label below the domain, and the key is on every gateway node that serves the domain.
- **A certificate of its own** for its hostname. Cost: the hostname is published in the public certificate logs, and each one counts against the issuer's limits. It serves a hostname deeper than one label.
- **One its owner supplies**, held as a secret with fields `certificate` and `key`; the plan refuses a secret that lacks either. Cost: nobody renews it; a diagnosis opens before it expires.
- **The cluster's own authority**, only when the route chooses it. Cost: browsers warn until the cluster's root is installed, and passkey sign-in fails where the root is not trusted, which rests on search summaries, not the browser vendors' pages ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 3).

The cluster's authority is never a default or a fallback for a route, and a route is never served without TLS. A private name cannot have both no set-up and a trusted certificate: a public issuer must check control of the name, and for a name it cannot reach only a DNS challenge does that, which needs a domain someone owns and a way to write its DNS ([research/certificates-for-routes.md](../research/certificates-for-routes.md), sections 1 to 3). A route reachable from the internet can get a certificate of its own with no DNS method, because the issuer can reach it through the HTTP or TLS-ALPN challenge. Its name must still point at the gateway, by hand or by the cluster writing the record.

A domain is one object, declared once. Its core is always there: which tenant has the domain, and so which routes it covers; that is what is granted down the tenant tree. Two halves are each optional and independent. **Certificates** say how the domain's certificates are obtained: by DNS challenge, or only the way a route reachable from the internet can be issued one without DNS. **Records** say whether the cluster writes DNS records for routes under the domain, and through which provider. Each half names its own DNS method and credential, or the two share one, so a narrow credential can serve certificates and a wider one records. One object gives "a domain is declared once" a single place, and lets the plan state a route's certificate and its record together.

The cluster writes DNS records for routes, when the domain's records half asks, through the external DNS provider interface, the same interface the DNS challenge uses. Declaring a domain checks itself at once: it writes and removes a test record and issues the shared certificate at set-up, so a bad credential fails then and not at the first route. A read-only `domain check` command says which shipped DNS method serves a domain and what credential to create. A domain may sit below its zone's apex: its DNS method names the zone, and the control plane never guesses it. `domain check` finds the zone and prints the line to add.

ACME runs in the control plane. A certificate is recorded in the store as a decision, and its key is a secret that reaches only the gateway nodes that serve its domain. The DNS credential stays on control-plane machines; for a challenge over HTTP or TLS-ALPN the gateway only serves the answer it is given. Renewal follows the issuer's renewal information (ARI) where the issuer offers it. The account key and certificates are part of the backup, so a reinstall does not issue the same certificates again and hit the issuer's limits ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 4).

## Considered Options

- **External OIDC only.** Rejected: the first admin and a homelab would need an outside account before they could sign in.
- **Ship an identity service (Dex, Zitadel, Keycloak).** Rejected: another system to run, upgrade and secure, for a job a user list with passkeys does.
- **The cluster's own authority as the default for a private route.** Rejected: every device warns until the root is installed, which teaches people to click through warnings, and passkey sign-in fails where the root is not trusted, so the default `members` route would plan cleanly and fail in a browser.
- **A route with no TLS when no certificate is available.** Rejected: sign-in cookies would cross the network in clear, and passkeys need a secure page.
- **A certificate per hostname as the default.** Not taken: every hostname would be published in the public certificate logs, and each new route would wait for an order and count against the issuer's limits. It stays a choice for a route.
- **Three kinds joined by references: a DNS provider, a certificate issuer and a record publisher**, as Kubernetes users assemble it from separate projects. Not taken: more flexible, but three places to look when a name does not work.
- **Three audiences (Members, Authenticated, Public).** Rejected: it ties who may use a route to where it can be reached from, and leaves unclear how members reach a route that is not on the internet.

## Consequences

- Signing in to the gateway is built into the gateway; it is not a separate service.
- A tool used while traveling is `members` on the `internet`, protected by sign-in rather than by network location.
- The plan shows both settings for every route, and a tenant's policy can forbid any value.
- Without an address per route, every route on a gateway shares that gateway's ports, and a route with a range takes the whole range.
- Account recovery for passkey users is not designed yet.
- A route's hostname is checked against every tenant's routes when it is planned, because hostnames are unique across the cluster. The first build reads one list per tenant to do it.
- A route that supplies its own certificate carries the renewal itself: the platform serves what the secret holds.
- Writing address records needs a credential with write access to the zone, wider than one limited to challenge records. A domain that asks for records holds that wider credential on control-plane machines.
- The DNS methods are a short list shipped in the binary ([ADR 0026](0026-gateway-classes.md)). A domain whose DNS host is not on the list delegates its challenge name to one that is, by CNAME. Each shipped method is a dependency this project answers for.
- Certificate lifetimes are falling to 100 days for certificates issued from 15 March 2027 and 47 days from 15 March 2029, so renewal runs often, and the control plane owns its backoff and the issuer's limits ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 4).
- In the first build, offers are not built, so domains, built as the `certificate_provider` kind, live in the root tenant only, as gateways do ([experiments/first-build/plans/home-trial.md](../../experiments/first-build/plans/home-trial.md), "Build log: slice 3").

## Open

- **How a domain is granted to a tenant.** Decided: the tenant above grants it, and a provider covers only granted domains. Not designed: whether the grant is a field on the tenant or an object of its own, how it is narrowed further down the tree, and what happens to routes and providers under a domain when its grant is withdrawn.
- **Where a private route's record is written.** Forced: a route reachable only privately still needs its name to resolve on the private network. Option A: a public zone pointing at a private address. Cost: the private address and the hostname are visible to anyone who looks the name up. Option B: a resolver on the private network. Cost: a resolver the cluster must write to, or run, on each private network. Not designed.
- **A name service run by the project.** Forced: a private name can be trusted with no set-up only when a third party owns the name and writes its DNS, as Tailscale does for names under its own domain ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 3). Not taken now. Cost: a DNS zone and an API run by the project indefinitely, abuse handling, every cluster calling home, and an issuer's override of its limit of 50 certificates per registered domain a week. A Tunnel-class provider that brings its own name and certificate is the nearer form.
- **When to use `dns-persist-01`.** One standing DNS record would replace the DNS credential, but Let's Encrypt has not deployed it ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 5). The DNS method stays a closed set that can grow to include it.
