---
status: proposed
---

# People sign in with built-in passkeys or an external provider, and routes separate who from where

People need to sign in at the gateway and the API, and a homelab or a cluster's first admin has no Okta or Google Workspace to sign in with. The cluster therefore keeps a small list of users with passkeys (WebAuthn): a kind in the store, with no passwords and no separate service. Organizations connect an OIDC provider (Google, GitHub, Okta, Entra and others) through the identity provider interface. No identity service is shipped. A route states two independent things: who may use it, `public`, `signed-in` or `members` (signed-in users with a role on the route's tenant), and where it is reachable from, `internet` or `private` (networks the gateway listens on privately, such as a LAN, a cloud's private network or a VPN). The default is `members` and `private`. A route names a hostname, a port or a range of ports on its gateway's addresses; a route never gets an address of its own. A range is there for software such as a game server that takes one UDP port per player.

Hostnames are unique across the cluster. A certificate provider can live in any tenant, and covers only the domains that tenant has been granted. A tenant is granted a domain by the tenant above it, as quota and policy come down the tenant tree, and a tenant cannot claim a hostname under a domain granted to another tenant. By default a route uses its tenant's shared certificate for its hostname. A route can instead ask for a certificate of its own for its hostname, or use a certificate its owner supplies, held as a secret. How a grant of a domain is recorded, as a field on the tenant or as an object of its own, is not yet designed (below).

## Considered Options

- **External OIDC only.** Rejected: the first admin and a homelab would need an outside account before they could sign in.
- **Ship an identity service (Dex, Zitadel, Keycloak).** Rejected: another system to run, upgrade and secure, for a job a user list with passkeys does.
- **Three audiences (Members, Authenticated, Public).** Rejected: it ties who may use a route to where it can be reached from, and leaves unclear how members reach a route that is not on the internet.

## Consequences

- Signing in to the gateway is built into the gateway; it is not a separate service.
- A tool used while traveling is `members` on the `internet`, protected by sign-in rather than by network location.
- The plan shows both settings for every route, and a tenant's policy can forbid any value.
- Without an address per route, every route on a gateway shares that gateway's ports, and a route with a range takes the whole range.
- Account recovery for passkey users is not designed yet.
- A route's hostname is checked against every tenant's routes when it is planned, because hostnames are unique across the cluster. The first build reads one list per tenant to do it.
- A route that supplies its own certificate carries the renewal itself: the platform serves what the secret holds.
- In the first build, offers are not built, so certificate providers live in the root tenant only, as gateways do ([experiments/first-build/plans/home-trial.md](../../experiments/first-build/plans/home-trial.md), "Build log: slice 3").

## Open

- **How a domain is granted to a tenant.** Decided: the tenant above grants it, and a provider covers only granted domains. Not designed: whether the grant is a field on the tenant or an object of its own, how it is narrowed further down the tree, and what happens to routes and providers under a domain when its grant is withdrawn.
