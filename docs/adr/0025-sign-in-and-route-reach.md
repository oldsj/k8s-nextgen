---
status: proposed
---

# People sign in with built-in passkeys or an external provider, and routes separate who from where

People need to sign in at the gateway and the API, and a homelab or a cluster's first admin has no Okta or Google Workspace to sign in with. A page also needs a name, a certificate and a DNS record before a browser opens it without a warning, and on Kubernetes those come from three separate projects.

## Decision

### Who signs people in

- **The cluster keeps a small list of users with passkeys (WebAuthn):** a kind in the store, with no passwords and no separate service. No identity service is shipped. Sign-in at the gateway is built into the gateway.
- **Organizations connect an OIDC provider** (Okta, Entra, one they run themselves and others) through the identity provider interface. One whose addresses are at several hosts, as Google's are, is not taken yet.
- **A gateway's sign-in host is reserved:** no route in any tenant may claim it.
- **A person is let in by a code,** which someone with a token admits (below), whether an identity provider is declared or not. It needs nothing outside the cluster.

### A route states who and where

A route states two independent things. The plan shows both for every route, and a tenant's policy can forbid any value.

- **Who may use it:** `public`, `signed-in`, or `members`, the default: persons with any role on the route's tenant or above.
- **Where it is reachable from:** `internet`, or `private`, the default: networks the gateway listens on privately, such as a LAN, a cloud's private network or a VPN.

A tool used while traveling is `members` on the `internet`, protected by sign-in and not by network location.

**A signed-in route may list groups.** The gateway then admits a signed-in person only when the provider's groups claim, read at sign-in and kept with the sign-in, lists one of them, matched exactly. Anyone else gets 403 on a page that names no group, and no cookie at that route, so their next page load signs in again. A group added at the provider admits at the person's next sign-in. One taken away keeps the route until the sign-in ends, up to the provider's sign-in lifetime (12 hours by default), unless the group is taken off the route, which bites at once. Plan refuses groups on a route that is not signed-in (P0524). A node whose agent cannot judge a route's groups, or cannot sign people in, is not sent the route, and the route says so (R0212). It is never served as public meanwhile.

**A route names a hostname, a port or a range of ports on its gateway's addresses.** It never gets an address of its own, so every route on a gateway shares that gateway's ports, and a route with a range takes the whole range. A range is there for software such as a game server that takes one UDP port per player.

**A change that can narrow who a gateway admits reaches it at once.** A change to a route, a gateway, an identity provider or a tenant asks every node's session to send its set again, and the session sends only what differs. Measured in the first build on a real node, for a route narrowed to other groups: the first refusal came 12 to 13 ms after apply returned, in three rounds, with no request served in between. Cost: one more read of the store per connected node for each such row, with at most one set being made and one waiting per node in a burst.

### Sign-in by a code

- **The gateway's sign-in host shows a browser an eight-character code,** derived under the gateway's key from a random value in a cookie it set. Each gateway is sent a key of its own, made from one that stays in the control plane, so whoever takes a gateway's process can sign for that gateway and no other. A person admits it, as themselves, with `nextgen sign-in admit CODE`, by a token of their own that holds on the root, a reader's too. An agent's token admits nobody and ends no sign-in: its person did not see the code. The gateway lets in only the browser that holds that cookie.
- **A code admits one browser once.** Admit refuses a code that a live sign-in holds (P0408). A sign-in's code lets a browser in for five minutes from its admit, whatever the sign-in's life. It travels with the time it stops, so no message has to take it back, and what a gateway is sent after that time has the sign-in without it. So a guessed code can match only a sign-in admitted in the last five minutes.
- **No read gives a sign-in's code,** not to a reader of the root either, and no refusal repeats one. An admit is an entry of its own and no changeset: reads show the hash of a changeset's diff, and from that a code could be guessed while it still lets a browser in.
- **Only `sign-in admit` writes a person's `sign_in`,** and plan refuses any other write of one (P0408). The exchange of a provider's code writes the others (below), through the same part of admission. The controller `sign-in` may end one, for its time, because a gateway says that its person signed out, or because its provider is declared no longer, and may make or change none.
- **A sign-in's end is set when it is admitted:** the earlier of 12 hours and the last end of its person's own lines in the token file. At most 64 are live for one person. `nextgen sign-in end` ends one at once. Each person ends their own, and an administrator of the root anyone's: a person of a provider's has no token that could be taken away.
- **A cookie names its sign-in,** and the gateway refuses it once the sign-in is no longer sent. On a `members` route the gateway serves only a sign-in whose person the route lists.
- **Signing out in the browser ends the sign-in,** and not only that browser's cookie. The gateway refuses it at once at each of its routes and ends the connections it opened, and tells the control plane, which ends it at every other gateway. The node keeps the sign-out until the control plane has ended the sign-in, so a gateway that starts again lets nobody in by it.
- **Costs:** a node that has any gateway can end any sign-in, and can start none. A gateway that is cut off from the control plane keeps a sign-in that was ended elsewhere until its own end, 12 hours at most. A sign-out is lost if the agent and the gateway both start again before the control plane heard of it.
- To a token below the root, the plan of a members route names only the members whose grants are at or below the token's tenant, and counts the rest.

Limit: that a code was taken is kept in the gateway's memory on each node. Within the five minutes a gateway that starts again, or the same gateway on another node, gives the sign-in once more, to a browser that holds the same cookie and no other. A reader on the root may admit.

### A sign-in ends with the right it rests on, and holds no right open

A person whose last line leaves the token file, or whose last line of their own runs out, loses their sign-ins in the entry that takes their grants, also when nobody calls the API at that time ([ADR 0022](0022-control-plane-quota-and-authorization.md)). Every row that refers to another holds it, so a sign-in would otherwise keep its person's actor in the store, and the enrollment would fail. So nothing but a sign-in may refer to an actor or a grant, and nothing to a sign-in, in the root as below it (P0402).

An enrollment that cannot be written is told in the log and fails no request. A store of an earlier release may hold such a reference all the same. Then what it refers to stays until the reference is gone, the log names both, everyone else's enrollment goes on, and the actor keeps no line, so it has no right. Cost: until then nobody new is enrolled under that person's name.

### Sign-in by a provider

One identity provider at most is declared, in the root tenant (R0605): nothing chooses between two at sign-in. **A route for groups goes through it. A signed-in route without groups shows the code and a link to the provider side by side,** so a provider that is away keeps nobody out, and a route for members shows the code alone. The plan of a new provider, or of a new issuer, names the signed-in routes without groups, and says that everyone who has an account there gets in.

**The control plane exchanges a provider's code for its token and checks it,** and the gateway only sends the browser there and takes it back. The client secret then never leaves the control plane, and the process that reads what strangers send needs no way out of the node ([ADR 0032](0032-each-privilege-is-its-own-program.md)). Cost: while the control plane is away nobody signs in by a provider, as nobody does by a code. Whoever is signed in stays so.

**A sign-in is one kind of object, whoever vouched for the person:** the cluster, for a person of its own, or a provider, by its issuer and its own name for them. The exchange tells the gateway which sign-in was made and nothing of the person, who comes with the sign-in itself, as for a code's. So a sign-out, an end by command and a gateway that starts again work the same way for both. A provider's person is never a person of the cluster, whatever their name: their sign-in refers to no actor, opens no route for members, and is not touched by the token file.

**What a browser brings back is refused unless it is this browser's own answer, and the first.** The gateway gives the browser a cookie with a random value and the provider a state that holds the value's hash, signed for ten minutes under the gateway's key. The nonce and the verifier of the PKCE challenge (S256, sent always) are made from the value under that key, and are in no address. The browser goes on to the page that it began at and to no address that a request names. Limits: that a state came back is kept in memory, so a gateway that starts again takes it once more from the same browser, and the provider then refuses its code; and the gateway does not compare the `iss` that some providers add (RFC 9207), since there is one provider and the token names its issuer.

**The node asks, and the control plane judges.** It exchanges a code only for a node that it sent that gateway's sign-in, 64 at once for a node and 30 s each, beside the node's link and never in its way.

**A token signs somebody in when all of this holds:** it is signed by a key that the provider publishes, with RS, PS, ES256, ES384 or EdDSA and with what the provider says it uses, never with `none` or a shared secret; its issuer is the declared one byte for byte; it was made for this client, and by its `azp` too where it says one; it has not ended and is no older than 10 minutes, with 60 s for clocks that differ; it has this sign-in's nonce; and it names a subject and the claim declared as the name. An email counts when the provider says that it is verified. A person in more than 64 groups, or in one whose name is longer than 128 bytes, is refused with that word and not let in with some of them.

**What a provider says of itself** is read every 10 minutes and at once when its object changes. Every address in it has to be at the issuer's own scheme, host and port, so the control plane asks nothing and sends nobody elsewhere. What was read last stays in use while a reading fails (R0601 to R0604), and the next try comes after 1 min, doubling to 1 h. A token with a key that is not known has the keys read once more, at most once a minute. Cost: a provider whose addresses are at several hosts, as Google's are, is refused (R0603).

**Such a sign-in lasts as long as the provider's object says, and 12 hours at the most.** It ends with its provider: when that is deleted, or has another issuer. At most 64 are live for one person of a provider's and 20 begin in an hour, since each is an entry in the log that somebody with no right in the cluster causes. The count of an hour is in the control plane's memory and begins again with it.

**Nothing of an exchange is written down.** No code, token, secret or answer is in a log, a diagnosis or a refusal, and a refusal is in words of the platform's own. The groups are kept with the sign-in and told to the gateway, and to no application.

**An application is told** the person's name, a subject and an issuer, in `X-Nextgen-User`, `X-Nextgen-Subject` and `X-Nextgen-Issuer`. For a person of the cluster the subject is their identity and the issuer the gateway's sign-in host; for a provider's, both are the provider's. A subject is unique at one issuer only, so an application keeps the two together. A sign-in whose person cannot be told in a header opens nothing.

### A page of another origin cannot act in a signed-in person's name

The sign-in cookie comes with every request a browser sends to the route, whichever page asked for it. `SameSite=Lax` holds back only the requests of another site, and two hosts under one registrable domain are one site, so there one tenant's page could have a person's browser send a POST to another tenant's application, or open a WebSocket at it.

So on a route that needs a sign-in the gateway refuses with 403, and says why, a WebSocket and every request but GET, HEAD and OPTIONS when its `Origin` is another than the route's own. An origin is scheme, host and port, the port as the request names it, and `null` is another. With no `Origin`, `Sec-Fetch-Site` decides: anything but `same-origin` and `none` is refused. With neither header the request passes, because it comes from no browser or from an old one. A public route is untouched.

Costs: a front end on another host cannot call such an API, nor open a WebSocket at it, and a list of allowed origins for a route can come later; an application that changes something on a GET is not protected; and a browser too old to send either header is not protected.

### Hostnames and domains

- **Hostnames are unique across the cluster.** A route's hostname is checked against every tenant's routes when it is planned, and again in the turn that writes it, so of two changes at once one is refused (R0203). A writer who may not read the other tenant is told "a route in another tenant", in the same bytes whichever tenant it is. That the host is taken they do learn, since they may not have it.
- **A hostname, a domain and a sign-in host have one spelling:** a DNS name of two labels or more in lowercase, 253 bytes at most and 63 a label, with no dot at its end, no `*`, and no address. Plan refuses any other (P0104). Otherwise two spellings of one name would be two names in the store and one at the gateway.
- **A domain is declared once,** in the tenant it was granted to, and a cluster has any number. A tenant is granted a domain by the tenant above it, as quota and policy come down the tenant tree, and cannot claim a hostname under a domain granted to another tenant. How a grant of a domain is recorded is open (below).
- **A tenant may be given hostnames,** DNS suffixes set where its object lives, so by the tenant above:
  - A host under a name given to a tenant is routed only from that tenant or below it, and a tenant given names, or below one, routes only under them. With no names given, any tenant routes any free host.
  - A name given to a tenant overlaps no name given to a tenant that is neither above it nor below it, and lies under the names of the nearest tenant above it that has some.
  - A tenant's names are not narrowed or taken back while a tenant below holds a name they would no longer cover, and a name is not given while another tenant's live route sits under it.
  - A refusal names nothing of a tenant outside the writer's ancestors and descendants, except that a host under another tenant's name names the outermost tenant beside them that holds it.
- **A route belongs to the declared domain that covers its hostname,** the longest match. A route under no declared domain is refused at plan time, and the diagnosis names the fixes in order: declare the domain, choose the cluster's authority, or supply a certificate. After a domain is declared, a route under it needs nothing set: it gets its DNS record and its certificate unasked.
- **A domain's apex is the root tenant's:** only a route in the root tenant may use it, whatever the domain's `records` say.
- **What a route rests on is judged from both sides.** A route goes to a port its workload declares (R0204), and to a gateway that is there (R0206), which has a sign-in host if the route signs people in (R0211). A change of the workload's ports, of a tenant's default gateway or of a domain that would break a live route is refused and names the routes its writer may read. It says that there are others, without a count. A gateway its writer may not read is not judged, because the answer would say whether it is there: such a route waits. That no tenant at or above theirs names a gateway they are told, since nothing would ever serve the route.

**A domain is one object with two optional, independent halves.** Its core, which tenant has the domain and so which routes it covers, is always there. **Certificates** say how the domain's certificates are obtained: by DNS challenge, or only the way a route reachable from the internet can be issued one without DNS. **Records** say whether the cluster writes DNS records for routes under the domain, and through which provider. Each half names its own DNS method and credential, or the two share one, so a narrow credential can serve certificates and a wider one records. One object gives "a domain is declared once" a single place, and lets the plan state a route's certificate and its record together.

**Declaring a domain checks itself at once:** it writes and removes a test record and issues the shared certificate at set-up, so a bad credential fails then and not at the first route. A change to its DNS method, credential or zone is checked the same way after it applies, and a diagnosis opens if it fails. A changed set-up is not checked at plan time, because plan writes no DNS records. The diagnosis says what was tried and what credential each shipped DNS method needs, so there is no separate command to check a domain. A domain may sit below its zone's apex: its DNS method names the zone, and the control plane never guesses it.

**The DNS methods are a short list shipped in the binary** ([ADR 0026](0026-gateway-classes.md)). A domain whose DNS host is not on the list delegates its challenge name to one that is, by CNAME. Each shipped method is a dependency this project answers for.

### A route's certificate is one of a closed set

The plan states each one's limits.

- **The domain's shared certificate** (`shared`), the default. When the domain has a DNS method, it is one wildcard per domain: hostnames stay out of the public certificate logs, a new route waits for no order, and one key serves every name. Cost: hosts are one label below the domain, and the key is on every gateway node that serves the domain.
- **A certificate of its own** for its hostname (`own`). Cost: the hostname is published in the public certificate logs, and each one counts against the issuer's limits. It serves a hostname deeper than one label.
- **One its owner supplies** (`supplied`), held as a secret with fields `certificate` and `key`; the plan refuses a secret that lacks either. Cost: nobody renews it, and the platform serves what the secret holds. A diagnosis opens before it expires.
- **The cluster's own authority** (`cluster`), only when the route chooses it, and only for a route under the cluster's own domain.

**The cluster's own domain** is one that says `certificates: cluster`. It lies under `.internal`, and there is one for each cluster. Its shared certificate is issued by the route authority at once, with no outside call, and renewed at two thirds of its 30 days.

- The route authority's key is derived from the secrets root key under its own label and is never stored. Its root carries a critical name constraint to the cluster's own domain and excludes every IP address. A renamed domain gives a new root that every device must trust again.
- **The root is kept with the certificate it signed,** in the store and so in a backup, and is used again for as long as its name, key and constraint are what a new one would have. So a restart, a renewal and a restore leave its fingerprint as it was. A domain that is deleted and declared again gets a root with another fingerprint and the same name and key, and a device that trusts the earlier one trusts what this one signs. The root ends on 1 January 2046.
- **A device gets the root from the gateway,** by its address, at `/.nextgen/root.pem` on port 80, or from the API at `/v1/authority`. The first comes over plain HTTP, so the plan of a route there prints the root's fingerprint, to compare before the device trusts it. The plan that declares the domain cannot: the root is made in the seconds after it.
- The plan of a route there also prints a hosts line naming the gateway's address and the route's host, and the gateway's sign-in host if the route signs people in, since a browser is sent there; and no DNS record line, since no DNS holds those names. A token that may not read the root is told the gateway's address when a tenant above it named the gateway, and not when the route or its own tenant does: the answer would say whether there is such a gateway ([ADR 0022](0022-control-plane-quota-and-authorization.md)).
- **A key that is lost is made again unasked,** with a new certificate under the same root. Until that is there, a gateway serves the certificate it has, for as long as it runs. The control plane looks at its start and every ten minutes for the key of each certificate, and a key that somebody else wrote under the name it uses opens R0402, which says what to delete.
- Cost: browsers warn until the root is installed, and passkey sign-in fails where the root is not trusted, which rests on search summaries, not the browser vendors' pages ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 3). No DNS resolves the name, so each device needs a hosts line or a resolver.

**The cluster's authority is never a default or a fallback for a route, and a route is never served without TLS.** A private name cannot have both no set-up and a trusted certificate: a public issuer must check control of the name, and for a name it cannot reach only a DNS challenge does that, which needs a domain someone owns and a way to write its DNS ([research/certificates-for-routes.md](../research/certificates-for-routes.md), sections 1 to 3). A route reachable from the internet can get a certificate of its own with no DNS method, because the issuer can reach it through the HTTP or TLS-ALPN challenge. Its name must still point at the gateway, by hand or by the cluster writing the record.

### What the control plane asks outside

One client asks everything outside: certificate authorities, DNS providers' interfaces and identity providers. What answers it is a stranger's, and where it goes comes from a declaration of the root, from DNS and from what those servers say.

- **It speaks HTTPS only,** and trusts the roots that the declaration names and no others, or this machine's own where it names none.
- **An address is judged after the lookup,** and the connection goes to an address that was judged. A private one may be asked, since a home's own provider has one. This machine, its link and the address that a cloud keeps for its machines may not. A DNS server that is written to directly is judged the same way.
- **It follows no redirect,** ends a request after 20 s, and takes no answer longer than 1 MiB.
- **A failure is told without anything of the answer's body.**

Cost: a provider or an authority on the control plane's own machine is reached at the machine's address and never at loopback.

### Issuing and renewing

- **ACME runs in the control plane.** Declaring a domain that says `certificates: dns-challenge` agrees to the terms of service of the authority it names. A certificate is recorded in the store as a decision, and its key is a secret that reaches only the gateway nodes that serve its domain. The DNS credential stays on control-plane machines; for a challenge over HTTP or TLS-ALPN the gateway only serves the answer it is given.
- **Renewal follows the issuer's renewal information (ARI)** where the issuer offers it, and never earlier than a third of the certificate's life. Cost: a renewal asked for earlier, such as after a revocation, waits until that floor.
- **An order is in the store before anything is done for it:** first that one is asked for, then its name, then the values it puts in the zone. A control plane killed at any point goes on with the same order and takes its values away. An authority accepts no name for a new order, so one that was asked for and whose answer was not heard counts as failed, and another is made after the pause.
- **An order that fails is told in the authority's words (R0402), and the next one waits:** a minute, then twice as long each time, to an hour. Every order asked for in the last day counts, whatever came of it, and also after a restart, because each counts against the authority's limits. The DNS set-up is tried before the first order and after each change of it, so a wrong credential uses up none (R0401).
- **The account key and certificates are part of the backup,** so a reinstall does not issue the same certificates again and hit the issuer's limits ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 4). No certificate is ordered when its key could not be kept.
- **A domain's certificate names the domain and its wildcard.** A host is served by the longest declared domain that holds a certificate valid now and naming it. An expired certificate is never served while a valid one names the host. A route keeps its current certificate until the new one exists, and a domain's plan lists the routes that move.
- **A change that would leave a served route with no certificate is refused:** deleting a domain, changing one, or deleting an outer domain before the inner one's certificate is issued.
- **Deleting a domain that has DNS records of the cluster's is refused (P0410):** nothing would remove them any more. So is a change that takes away the DNS method or the credential of its records half while it has some. `records: none`, with both kept, removes them first. A domain deleted while an order is open leaves that order's TXT values in the zone.
- Deleting a domain ends its certificate record. The key is left as a secret version, and the plan names the command that destroys it.

### DNS records

The cluster writes DNS records for routes, when the domain's records half asks, through the external DNS provider interface, the same interface the DNS challenge uses.

- **One address record for each served route** under a domain whose records half is declared, and one for each gateway's sign-in host under it, pointing at the gateway's address. Each is a decision, recorded before the DNS write and removed only by the controller that wrote it.
- **Ownership is proved in the zone.** Beside each address record the cluster writes a companion record that names the cluster and carries a token keyed under a key derived from the secrets root key. Ownership survives a restore of the store, and a credential that can write TXT records in the zone cannot forge it.
- **It survives a fresh store under the kept root key too.** An ownership record that names another cluster, whose token verifies under this store's key for that cluster, the name and the address, was written by an earlier store under the same root key. The controller takes it back, writes its own ownership record and then removes the earlier one. A token that does not verify stays foreign (R0213). The token holds no time, so an old value put back beside a hand-made record at a name the cluster let go is taken as the cluster's own.
- **A name that holds anything the cluster did not write, of any type, is foreign** and never written beside, and the route gets a diagnosis. An explicit record wins over the cluster's under a wildcard too.
- **A check never rewrites a value someone changed:** it opens a diagnosis naming both values. A record of the cluster's that is gone, with nothing in its place, is written again.
- **The condition is part of the write where the DNS host allows it.** A dynamic update (RFC 2136) carries it: the name is as it was seen, or nothing changes. A provider's API has no such condition, so there it is a look at the name and then a write. Cost: what somebody writes in the moment between the two is not seen until the next check.
- **A record the cluster wrote that no route or sign-in host in the store wants is reported on the domain and left exactly as it is:** the store may be older than the route, or another control plane restored from the same backup may serve it. A person removes one by naming it in the domain's `remove_records`. The plan lists each, and a value someone else put at the name is never removed.
- **A gateway whose address changes gets its new record written and answered before the old one goes.**
- **A route's plan names its record,** or says none is written and the owner's DNS must already answer the name. The records of a route that is deleted go within seconds.

Costs: each host is looked at every two minutes, by its name with dynamic updates, so no zone transfer is needed and the cost grows with the cluster's hosts, and by a list of the whole zone at a provider's API; some hundreds of hosts for a domain are what one pass has time for with dynamic updates; the cluster's identifier is public, so anyone can tell which names one cluster serves; records no route wants stay in the zone until a person names them; and a store whose root key is lost no longer recognizes its own records, which read as foreign until they are deleted at the DNS host and written again.

### A restored control plane is held

It writes and removes no DNS record, runs no certificate order or challenge, and counts no failure for either, until a person with the admin role lifts it with `nextgen restore live`. It still serves its routes and signs people in. Two control planes from one backup share the root key, so each takes the other's records for its own, and so do two live stores under one root key, which take each other's records at each check with no decision, diagnosis or write budget. Because a record no route wants is only reported, neither removes the other's. Cost: one more command after a real restore before records and certificates move. Limit: only the restore command holds a copy. A copy made any other way, a cloned disk or a copied directory, is not held and writes as the live one does, so it is never started with the DNS credential.

## Considered Options

- **External OIDC only.** Rejected: the first admin and a homelab would need an outside account before they could sign in.
- **Ship an identity service (Dex, Zitadel, Keycloak).** Rejected: another system to run, upgrade and secure, for a job a user list with passkeys does.
- **The provider's code exchanged in the gateway.** Rejected: the client secret would be on every gateway node, and the process that faces strangers would need a way out.
- **The cluster's own authority as the default for a private route.** Rejected: every device warns until the root is installed, which teaches people to click through warnings, and passkey sign-in fails where the root is not trusted, so the default `members` route would plan cleanly and fail in a browser.
- **A route with no TLS when no certificate is available.** Rejected: sign-in cookies would cross the network in clear, and passkeys need a secure page.
- **A certificate per hostname as the default.** Not taken: every hostname would be published in the public certificate logs, and each new route would wait for an order and count against the issuer's limits. It stays a choice for a route.
- **Three kinds joined by references: a DNS provider, a certificate issuer and a record publisher**, as Kubernetes users assemble it from separate projects. Not taken: more flexible, but three places to look when a name does not work.
- **Three audiences (Members, Authenticated, Public).** Rejected: it ties who may use a route to where it can be reached from, and leaves unclear how members reach a route that is not on the internet.

## Consequences

- Install's first run declares the cluster's own domain, NAME.internal, with certificates from the cluster; a gateway with the sign-in host sign-in.NAME.internal; and a tenant NAME whose routes go through it, in which the tool acts when no tenant is named. A first page with a sign-in then needs no identity provider, no DNS and no connection off the machine but the download of what is installed and run.
- Writing address records needs a credential with write access to the zone, wider than one limited to challenge records. A domain that asks for records holds that wider credential on control-plane machines.
- A record's TTL is 300 s, so a moved or deleted route's old address can stay cached for five minutes. A record holds one address, the gateway's, since a gateway has one node. A private address is written as it is, in any zone, which publishes a LAN address in a public zone.
- A wrong zone or credential is accepted and reported seconds after the change.
- Certificate lifetimes are falling to 100 days for certificates issued from 15 March 2027 and 47 days from 15 March 2029, so renewal runs often, and the control plane owns its backoff and the issuer's limits ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 4).
- Until offers are built, domains live in the root tenant only, as gateways and identity providers do.

## Open

- **How a domain is granted to a tenant.** Decided: the tenant above grants it, and a provider covers only granted domains. Hostnames are given as a field on the tenant's object (above). Not designed: whether a domain, with its certificates and records, is granted the same way or by an object of its own, and what happens to routes and providers under a domain when its grant is withdrawn. Also open: names that already overlap in a store are checked only when next changed, and narrowing does not check live routes. The rules need a word for a tenant with the tenants above and below it; none is chosen.
- **Where a private route's record is written.** Forced: a route reachable only privately still needs its name to resolve on the private network. Option A: a public zone pointing at a private address. Cost: the private address and the hostname are visible to anyone who looks the name up. Option B: a resolver on the private network. Cost: a resolver the cluster must write to, or run, on each private network. Not designed.
- **A name service run by the project.** Forced: a private name can be trusted with no set-up only when a third party owns the name and writes its DNS, as Tailscale does for names under its own domain ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 3). Not taken now. Cost: a DNS zone and an API run by the project indefinitely, abuse handling, every cluster calling home, and an issuer's override of its limit of 50 certificates per registered domain a week. A Tunnel-class provider that brings its own name and certificate is the nearer form.
- **When to use `dns-persist-01`.** One standing DNS record would replace the DNS credential, but Let's Encrypt has not deployed it ([research/certificates-for-routes.md](../research/certificates-for-routes.md), section 5). The DNS method stays a closed set that can grow to include it.
- **A route whose domains hold no valid certificate at all** is still sent the expired one. Serving nothing instead is not decided.
- **Account recovery for passkey users.**
- **For the owner to confirm:** the TTL, the one address of a record, and a private address written in a public zone (Consequences).

## Not built yet

The gateway serves routes over TLS by name, signs a browser in by a code that a person admits, lets in the members a route lists, refuses another origin's requests, and ends a sign-in it is no longer sent. The cluster's own domain has its certificate, renewed by its due time; any other has one by ACME with a DNS challenge, over RFC 2136 or Cloudflare's API, and the DNS records of its routes and sign-in hosts. A gateway is sent the routes and the sign-in host it serves, whom they let in, and the keys of the domains of those names and no other. A route that cannot be served as it is declared is left out, and never served as less than that: one with no certificate yet, one whose node cannot sign people in (R0212), one that lists groups with no provider declared. A person signs in by an identity provider, and groups decide. A gateway whose address or port its node cannot give it says so (R0704, R0705). A device gets the root, and the plan of a route prints where it is served, whom it lets in, its hosts line and the root's fingerprint. The kinds are in the seed. A sign-in ends by command, at its time, with a sign-out at any gateway and with its person's right. A reference that P0402 forbids is refused, and admission lets the controller `sign-in` end a sign-in and make or change none. Plan holds a route, a domain and a gateway's sign-in host to the rules above: one route for a hostname, under a declared domain, at a gateway that serves it. Not built, in the order of [rewrite/PLAN.md](../../rewrite/PLAN.md):

- **What plan checks of a tenant's hostnames,** and the lines a plan prints of a domain and of the records that a change writes or removes, among them the one about the key that a deleted domain leaves. A tenant's `hostnames`, and a route's `where: internet` and `certificate: own` or `supplied`, are refused (P0525) until they are enforced.
- **What a restored store finds in a zone:** a record of the cluster's that nothing in the store wants is not looked for, so it is not reported (R0411), and `remove_records` is refused. Revoking a certificate has no command. An order that fails is not made at another authority.
- **A real authority and a real provider.** Certificates and records were shown against an ACME server for tests and a name server on one machine ([names.sh](../../rewrite/scripts/node/names.sh)), and Cloudflare's API against a stand-in in a test. Sign-in by a provider was run against a stand-in on a machine of ours, slow, away and giving wrong tokens ([provider.sh](../../rewrite/scripts/node/provider.sh)).
- **A supplied certificate, a port or a range of ports as a route's name, and `internet` on a gateway:** the kinds have no field or value for them yet, beyond the word `supplied`. A route's `own` certificate comes with `internet` and the challenges over HTTP and TLS-ALPN: until then a domain's shared certificate covers every host that plan allows under it.
- **Passkeys,** the hold of a restored control plane, and domains outside the root tenant.
