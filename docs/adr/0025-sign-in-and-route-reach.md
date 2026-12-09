---
status: proposed
---

# People sign in with built-in passkeys or an external provider, and routes separate who from where

People need to sign in at the gateway and the API, and a homelab or a cluster's first admin has no Okta or Google Workspace to sign in with. The cluster therefore keeps a small list of users with passkeys (WebAuthn): a kind in the store, with no passwords and no separate service. Organizations connect an OIDC provider (Google, GitHub, Okta, Entra and others) through the identity provider interface. No identity service is shipped. A route states two independent things: who may use it, `public`, `signed-in` or `members` (signed-in users with a role on the route's tenant), and where it is reachable from, `internet` or `private` (networks the gateway listens on privately, such as a LAN, a cloud's private network or a VPN). The default is `members` and `private`. A route names a hostname, a port or a range of ports on its gateway's addresses; a route never gets an address of its own. A range is there for software such as a game server that takes one UDP port per player.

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
