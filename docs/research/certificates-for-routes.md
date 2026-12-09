# Certificates for routes

Compiled on 2026-12-08. This note gathers what a route's certificate can come from, what each source needs, and which libraries could do the work. It bears on route certificates and domains ([ADR 0025](../adr/0025-sign-in-and-route-reach.md)), on what the gateway is built from ([ADR 0026](../adr/0026-gateway-classes.md)), and on principle 6 in [design.md](../design.md#principles). Terms follow [CONTEXT.md](../../CONTEXT.md).

Sourcing: each linked page was opened on the date above unless marked "(search)", which means the claim came from a search summary and the primary page was not opened. Short phrases in quotation marks were checked against the linked page. Sentences marked "Inference" are reasoning, not findings. Nothing was run or measured for this note.

## Summary

- **Only a DNS challenge works for a name the issuer cannot reach, and only a DNS challenge issues a wildcard.** HTTP and TLS-ALPN challenges need the name to reach the server from the internet.
- **Caddy gives no trusted certificate to a private name without set-up either.** Its own authority covers local and internal names, and is trusted only where its root is installed.
- **So a private name cannot be both trusted and set-up-free** unless a third party owns the name and its DNS. Inference.
- **Certificates are getting shorter-lived, and renewal information (ARI) is how a client keeps up.** Renewals that follow ARI are exempt from Let's Encrypt's rate limits. A reinstall that issues the same certificate again can hit a limit with no override.
- **`dns-persist-01` would let one standing DNS record replace a DNS credential.** It is not in production at Let's Encrypt.
- **Caddy, CertMagic, `acmez`, `x/crypto/acme` and libdns differ in what they take over.** `acmez` gets certificates and leaves managing them to the caller; CertMagic manages them and needs its own storage; Caddy is a whole server configured as one document.

## 1. Challenge types

- **HTTP-01** needs port 80 reachable from the internet and cannot issue a wildcard. **TLS-ALPN-01** needs port 443 reachable. **DNS-01** issues wildcards and works for names whose servers are not public, but needs a way to write the domain's DNS, usually a provider's API. The `_acme-challenge` name can be delegated to another zone with a CNAME, so the credential need not reach the main zone ([Let's Encrypt, challenge types](https://letsencrypt.org/docs/challenge-types/)).
- Inference: a route reachable from the internet can be issued a certificate for its own hostname with no DNS credential, because the issuer can reach it. The order can run anywhere that can tell the gateway what to answer.

## 2. What Caddy does by default

- Public names get certificates through the HTTP and TLS-ALPN challenges. `localhost`, internal names and IP addresses get certificates from Caddy's own local authority, which is "trusted only where the CA's root certificate is installed". A public name Caddy cannot validate is retried with backoff, at most a day apart, "for up to 30 days"; the page names no fallback ([Caddy, automatic HTTPS](https://caddyserver.com/docs/automatic-https)).
- DNS challenges need a DNS provider plugin, "which must be plugged in from one of the caddy-dns repositories", at build time ([Caddy, tls directive](https://caddyserver.com/docs/caddyfile/directives/tls); [extending Caddy](https://caddyserver.com/docs/extending-caddy)).

## 3. Why a private name cannot have both

- A publicly trusted issuer must check control of the name. For a name the issuer cannot reach, only the DNS challenge does that, and it needs write access to the domain's DNS: a domain someone owns and a credential or delegation someone sets up (section 1).
- A private authority needs no set-up on the server, but every client must trust its root. Caddy says so of its own (section 2).
- Inference: no set-up and a trusted certificate for a private name hold together only when a third party owns the name and writes its DNS. Tailscale does this for names under its own domain: it answers the DNS challenge itself, and machine names are published in the public Certificate Transparency logs ([Tailscale, enabling HTTPS](https://tailscale.com/kb/1153/enabling-https)).
- Browsers and passkeys: Chrome is reported to block WebAuthn on pages with certificate errors since version 110, and Firefox under an override for an untrusted issuer (search). If so, a route served with the cluster's own authority fails passkey sign-in wherever its root is not installed.
- Inference, on a name service run by a project: it means running a DNS zone and an API indefinitely, handling abuse, and every cluster calling home. Let's Encrypt allows 50 certificates per registered domain every 7 days across all accounts ([rate limits](https://letsencrypt.org/docs/rate-limits/)), so such a service needs an override from the issuer.

## 4. Rate limits and shorter lifetimes

- Let's Encrypt limits include: 50 certificates per registered domain every 7 days; 5 certificates for the same exact set of names every 7 days, refilling one every 34 hours, which reinstalls commonly hit; and 5 failed authorizations per name per account every hour. Renewals coordinated by ARI are "exempt from all rate limits" ([rate limits](https://letsencrypt.org/docs/rate-limits/)).
- The Baseline Requirements cap certificate lifetimes at 200 days, falling to 100 days for certificates issued from 15 March 2027 and to 47 days from 15 March 2029. Let's Encrypt's `tlsserver` profile already issues 45-day certificates, and its `shortlived` profile about 6 days ([profiles](https://letsencrypt.org/docs/profiles/)).
- Inference: a renewal rule fixed at two thirds of a lifetime is what ARI replaces, and a cluster that loses its account key and certificates on a reinstall can be locked out of the same names for days.

## 5. `dns-persist-01`

- One standing TXT record names the issuer and the ACME account, and stays valid indefinitely; adding `policy=wildcard` extends it to wildcards. Issuance then needs no DNS credential ([Let's Encrypt, dns-persist-01](https://letsencrypt.org/2026/02/18/dns-persist-01)).
- Status: on 25 June 2026 Let's Encrypt staff said it will not be deployed until an open issue in the draft is resolved ([community thread](https://community.letsencrypt.org/t/dns-persist-01-deployment-status-and-timeline/246468)). Not verified: its status after July 2026.
- Inference: with it, declaring a domain would become one pasted record, with no credential on any machine and no provider API code.

## 6. Libraries

- **Caddy embedded.** `caddy.Run` "runs the given config, replacing any existing config" ([package docs](https://pkg.go.dev/github.com/caddyserver/caddy/v2)); the configuration is one document, changed through the admin endpoint ([architecture](https://caddyserver.com/docs/architecture)). Modules, DNS providers included, are compiled in ([extending Caddy](https://caddyserver.com/docs/extending-caddy)). Raw TCP and UDP is `caddy-l4`, a separate project described as experimental, with breaking changes to expect ([caddy-l4](https://github.com/mholt/caddy-l4)). Inference: its automatic HTTPS issues in the serving process, so every serving node would hold the DNS credential and account key. Not verified: whether `caddy.Run` in a process still accepts changes with the admin endpoint disabled.
- **CertMagic.** "Persistent storage is a requirement"; instances that share storage form a cluster, "the sole criteria"; it runs its own renewal ([package docs](https://pkg.go.dev/github.com/caddyserver/certmagic)). Inference: it wants to be both the certificate controller and the store of certificates.
- **`acmez`.** It is "for getting certificates, not managing certificates", with solvers supplied by the caller, ARI (RFC 9773), profiles and external account binding ([acmez](https://github.com/mholt/acmez)). No storage or locking requirement is stated.
- **`x/crypto/acme`.** It implements RFC 8555, and its docs say "Most common scenarios will want to use autocert" ([package docs](https://pkg.go.dev/golang.org/x/crypto/acme)). Inference: it lacks ARI, from its absence on the page; the Go issue tracking it was not opened.
- **libdns.** A small interface for appending and deleting records, with "over 80" provider packages, each a separate module maintained by the community ([libdns](https://pkg.go.dev/github.com/libdns/libdns)). The RFC 2136 provider is young, with few commits and no releases ([libdns/rfc2136](https://github.com/libdns/rfc2136)); its quality was not checked.
- **HTTP/3.** Go 1.27's release notes do not mention HTTP/3 in `net/http` ([Go 1.27 release notes](https://go.dev/doc/go1.27)), so HTTP/3 means a third-party library. Not verified: which library Caddy uses for it.

## Not verified

- Chrome's and Firefox's WebAuthn behaviour with untrusted certificates (search summaries only).
- `dns-persist-01` status after July 2026.
- That `x/crypto/acme` lacks ARI.
- The quality of `libdns/rfc2136`.
- Package versions: the pages read were not all the latest versions.
