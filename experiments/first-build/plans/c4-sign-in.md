# C4: sign-in at the gateway

This plan covers step C4 of [home-trial.md](home-trial.md): a route says who may reach it, the built-in gateway signs the person in against an OpenID Connect provider, and the app receives who the person is in headers. It is a plan only. Nothing here is built.

Two implementers build it in parallel after a short shared step. **B** has the control plane. **A** has the node. The owner is not present while it is built, so every choice made for the owner is listed under "Assumed, for the owner to overturn".

**How to read the marks.** *[code]* means I read it in this repository on 8 December. *[source]* means I read the library's source at the version named. *[inference]* is reasoning. *[memory]* is a claim about a standard or a browser that I did not open a page for today; the verifier should treat each one as a thing to test. "Not verified" at the end collects them.

## Words used here

The glossary already uses three words this slice would reach for, so the plan avoids them.

- **A sign-in** is one person's signed-in state on one route's host, held by their browser as a cookie. The glossary's Session is a node agent's contact with the control plane, so this is never called a session.
- **The sign-in host** is the one hostname per gateway where the provider sends people back. Decision 17 and the research note call it "the sign-in name".
- **The person** is who signs in. The glossary's Identity is the store's identifier of an object, so the plan says "who the person is", and keeps "identity provider" (design.md's term) and "identity headers" (the code's name since slice 7).
- **The provider** here always means the identity provider: the OpenID Connect server outside the cluster. At home it is "the home provider".

## The shape, in brief

- **One `identity_provider` object, in the root tenant,** names the issuer, the client ID and the secret that holds the client secret. A gateway gains one field, `sign_in_host`. A route says `who: signed-in`. Nothing else is set.
- **The control plane checks the provider** when it is declared: it reads the provider's discovery document and its signing keys, records them as a decision, and opens a diagnosis if it cannot. It sends the endpoints, the keys, the client secret and a cookie key to the gateway's node.
- **The gateway runs the flow:** authorization code with PKCE. The provider sends the person back to the sign-in host. The gateway redeems the code there, checks the ID token, and hands the result to the route's host in a one-minute ticket. The route's host sets a host-only, encrypted cookie.
- **The app receives** `X-Nextgen-User` and four more headers, set by the gateway after it removes anything the client sent.
- **Nothing is kept on the node's disk and nothing in the gateway's memory matters:** a sign-in survives a restart of the gateway, the agent and the control plane.

## Decisions

Each has the option I recommend, the options I rejected, and the cost.

### D1. The kinds

**Recommended.**

- **`identity_provider`, a new declared kind, in the root tenant only** (P0209 elsewhere, as for a gateway and a domain). One object per cluster in this build. Fields:

  | Field | Type | Default | Why |
  |---|---|---|---|
  | `issuer` | string, 512 | none, required | It names an outside party. No default can know it. |
  | `client_id` | string, 255 | none, required | It is the registration a person made at that party. |
  | `client_secret` | reference to a `secret` | none, required | The value is field `value` of that secret. See D8 for why it is not optional. |
  | `ca` | string, 16384 | `""` | One more trusted root, as PEM, for a provider whose certificate is not public. Same shape as the domain's `directory_root`. |
  | `name_claim` | enum `sub`, `preferred_username`, `email` | `sub` | Which claim fills `X-Nextgen-User` (D5). `sub` is the safe one. |
  | `signed_in_for` | duration, 1 min to 30 days | 12 h | How long a sign-in lasts (D6). |

- **`gateway.sign_in_host`**, a string, default `""`. It is needed only once a route on the gateway says `signed-in`. It has no default because a gateway belongs to no domain, and because a person types the same name into the provider: a silent default could not make the provider agree. The refusal that asks for it suggests `sign-in.<the route's domain>`.
- **`route.who: signed-in`** is served. `members` is still refused (D2).
- **`provider_metadata`, a new decision kind,** written by a new controller, `controller:sign-in`. It records what the provider said about itself: the endpoints, the algorithms, the scopes asked for and the provider's public signing keys. The keys are public, so they may be in the store.
- **Scopes are not a field.** The gateway asks for `openid profile email`, and adds `groups` only when the provider's discovery document lists it. The decision records what was asked.

**How it relates to the gateway and to a domain.**
- The provider is how people sign in to the cluster, so it is the cluster's, not a route's and not a domain's. A gateway signs people in through it. A tenant that uses an offered gateway accepts the provider that gateway uses, and the plan says so on every `signed-in` route.
- The sign-in host is the gateway's, because a gateway's address serves it and a second gateway would need its own. It must sit one label below a declared domain, so that domain's shared certificate covers it. It serves routes under any domain, because the hand-over to a route's host shares no cookie (D3).
- In the design beyond this build, the object would live in the tenant that owns the gateway and be offered with it. Offers are not built, so it is root-only, as gateways and domains are.

**What the plan prints for a route that requires sign-in.** Under the route's existing three lines:

```text
who: signed-in: anyone that identity provider home (id.example.com) signs in; no member list is checked
sign-in: at https://sign-in.home.example.com on gateway home; its redirect URI, registered once at the provider, is https://sign-in.home.example.com/.nextgen/sign-in/callback
  its limits: a person stays signed in for 12h, then signs in again; a person removed at the provider keeps this route for up to 12h; a request that is not a page load gets 401, never a redirect; a WebSocket is closed when its sign-in ends
the app receives: X-Nextgen-User (the provider's sub claim), X-Nextgen-Subject, X-Nextgen-Issuer, X-Nextgen-Email when the provider says it is verified, X-Nextgen-Groups when the provider sends groups
  its limits: the app must trust these headers only from the gateway; workloads that call web directly can send them too: none declares a call to it
  the gateway keeps the path /.nextgen/ on this host for itself
```

- With `name_claim: preferred_username` the third line adds: "the provider may let a person change this name or give it to another person; an app that keys its accounts on it would then hand one person's account to another".
- When a workload in the tenant declares a call to the route's workload, the "none declares" clause names each one instead.

**Rejected.**
- **The provider's fields on the gateway object.** The API will sign people in through the same provider later, and two gateways would repeat it.
- **A provider per tenant.** `members` is defined against the cluster's people, and a provider per tenant needs a sign-in host and keys per tenant. Cost of not doing it: a tenant cannot bring its own provider.
- **More than one provider.** It needs a page where the person chooses. Refused at plan time (R0605).
- **A `scopes` field.** One more thing to set, for a list that is the same at nearly every provider.

**Cost.** One provider signs in everyone on every gateway. The sign-in host takes one hostname from routes.

### D2. What `who` means, and what is refused

Decisions 9, 10 and 17 of home-trial.md, settled as recommendations:

- **`public`:** unchanged.
- **`signed-in`: anyone the provider signs in.** No list is checked in the cluster. The provider decides who has an account, and may restrict which accounts can use this client. That restriction covers every `signed-in` route at once: one route cannot be narrower than another in this build.
- **`members`: refused at plan time,** R0205, as today, with its text changed to say that sign-in is built and the member list is not. The default `who` stays `members`, so a route must still write its `who`. That is the design's default doing its job: nothing is served with less than it declares.
- **Decision 9, how the person reaches the app: headers set by the gateway** (D7). A signed assertion is not built.
- **Decision 10: `signed-in` only.** O1 (`members`) stays an optional later slice.
- **Decision 17: one sign-in host per gateway,** registered once (D3).

**Also refused at plan time, as not built:**
- a `signed-in` route while no identity provider is declared (R0210);
- a `signed-in` route on a gateway with no `sign_in_host` (R0211);
- a route whose host is a gateway's sign-in host (R0209);
- a second identity provider (R0605).

**Cost of `signed-in` only.** Every account at the home provider reaches every `signed-in` route. An app for one person needs `members`, or its own check of `X-Nextgen-User`.

### D3. Where the provider sends people back

**Recommended: one sign-in host per gateway, and the code never reaches a route's host.**

- The redirect URI is `https://<sign-in host>/.nextgen/sign-in/callback`. It is registered once. A new `signed-in` route needs nothing at the provider, which is what principle 6 asks.
- The gateway redeems the code at the sign-in host, then sends the browser to `https://<route host>/.nextgen/sign-in/done` with a ticket. The ticket is encrypted, lasts 60 seconds, names one route, and is tied to the browser that started.
- Cookies are host-only, one per route's host. No cookie is set on the sign-in host and none on a parent domain. A person who opens a second route is sent round again; if the provider still knows them, that is a few redirects and no prompt.
- The sign-in host serves only the callback path. Every other path there is 404. No route may take that host.

**Why the code must stay on the sign-in host.** *[inference]* Every route shares one client and one redirect URI, so the provider cannot tell a code meant for one route from a code meant for another. A simpler design would forward the code to the route's host and redeem it there, with the PKCE verifier in that host's cookie. It fails like this: a tenant's app can register a service worker on its own host, and a service worker sees the address of every page load on that host, the gateway's reserved path included. The tenant starts a sign-in at a victim route in its own browser, copies the challenge and nonce from the address bar, and sends a person a link that pairs them with a state for the tenant's own route. The person's code then lands on the tenant's host, the service worker reads it, and the tenant redeems it at the victim route with its own verifier. With the exchange on the sign-in host, where no tenant content is ever served, a state fixes both the verifier and the route, and what reaches a tenant's host is a ticket good for that tenant's route only.

**Rejected.**
- **A reserved callback path on every route's host.** The provider then binds each code to its route, and the flow is one hop shorter. Cost: every `signed-in` route's host is registered at the provider by hand. Wildcard redirect URIs are not standard *[memory]*. This is decision 17's "overturn" option, and it is the right choice if the owner would rather register hosts than run the hand-over.
- **One cookie on the parent domain.** One sign-in for every route. Cost: the browser sends it to every host under the domain, including hosts this gateway does not serve, and any app under the domain can plant a cookie of the same name for its siblings. The `__Host-` prefix stops that planting and cannot be used with a domain cookie *[memory]*.
- **A cookie on the sign-in host, to skip the provider on the second route.** It saves one round trip to the provider. Cost: a second long-lived cookie and a second thing to sign out of. The provider's own memory of the person already does this.

**Cost.** Two hops after the provider instead of one. One hostname reserved. A ticket in one URL for up to 60 seconds.

### D4. The flow, step by step

Names: `R` is the route's host, `S` is the sign-in host, `P` is the provider. All random values come from `crypto/rand`. "Sealed" means the format in D6.

1. **A request arrives at `R`** with no valid sign-in cookie.
   - If it is a page load, go on. A page load is a `GET` whose `Sec-Fetch-Mode` is `navigate`, or, when the browser sent no `Sec-Fetch-Mode`, whose `Accept` contains `text/html`.
   - Anything else gets `401` with the text `sign-in required: open https://R/ in a browser`. It is never redirected.
2. **The gateway starts.** It makes `rid` (16 bytes), a PKCE verifier (32 bytes, base64url) and a nonce (16 bytes, base64url).
   - It sets the start cookie on `R`: sealed `{rid, return path, expiry}`, 10 minutes. The return path is the request's own path and query, kept only if it is at most 2048 bytes; otherwise `/`.
   - It builds the state: sealed `{route identity, R, SHA-256(rid), verifier, nonce, expiry}`, 10 minutes.
   - It answers `302` to the provider's authorization endpoint with `response_type=code`, `client_id`, `redirect_uri` (the callback on `S`), `scope`, `state`, `nonce`, `code_challenge` (base64url of SHA-256 of the verifier) and `code_challenge_method=S256`. Nothing else is sent: no `prompt`, no `max_age`.
3. **The person signs in at `P`.** `P` sends the browser to `https://S/.nextgen/sign-in/callback?code=…&state=…`.
4. **The callback, on `S`.**
   - The state must open under this gateway's state key and be unexpired, or `400`. A state the gateway did not issue cannot open.
   - The state must not have been used: the gateway keeps the SHA-256 of each state the provider has redeemed a code for, until that state expires, in memory, at most 65,536 of them. A second use is `400` and no call is made to the provider. A state enters the list only after the provider redeems a code for it (below): a state costs a stranger one page load, a redeemed code cannot be made by a stranger, so the list cannot be filled from outside. After a gateway restart the list is empty, and the provider's own refusal of a used code is what remains.
   - The state's route must still be a `signed-in` route on this gateway with that host, or `400`.
   - If the provider sent `error`, the gateway shows a plain-text page naming the error code, only if the code is 1 to 40 characters of `a-z` and `_`. It never shows `error_description`.
   - The gateway posts to the token endpoint: `grant_type=authorization_code`, `code`, `redirect_uri`, `code_verifier`, and the client secret by HTTP Basic, or in the body when the provider offers only that (D8). Ten seconds, 1 MiB at most, at most 16 calls at once. Before each call two bounds are checked, because a state and a made-up code are enough to cause one: 30 calls and then one a second for each source (an IPv4 address or an IPv6 /64), and 60 calls and then 20 a second for all sources. A callback over a bound gets `429` (its source) or `503` (all sources, or 16 in flight) with `Retry-After: 5` and a page that says to reload; the state is not used and the code is not sent, so the reload works. Limit: every person behind one address shares that address's bound, and a flood from many addresses holds new sign-ins up for as long as it lasts.
   - Once the provider has redeemed the code, the state is recorded as used, before the ID token is checked.
   - It checks the ID token (D5). The access token and any refresh token are dropped at once: never stored, never sent to the app.
   - It answers `303` to `https://R/.nextgen/sign-in/done?t=<ticket>`. The ticket is sealed `{route identity, SHA-256(rid), the claims of D5, expiry}`, 60 seconds, under that route's ticket key.
5. **The hand-over, on `R`.** The path is the gateway's; the app never sees it.
   - The ticket must open under this route's ticket key, be unexpired, and name this route.
   - The start cookie must open, and the SHA-256 of its `rid` must equal the ticket's. Otherwise `400` with "this sign-in was not started in this browser", and a link to `/`. This is what stops one person's sign-in being planted in another person's browser.
   - The gateway sets the sign-in cookie (D6), clears the start cookie, and answers `303` to `https://R<return path>`. The address is always built from `R` and the path, so a path such as `//other.example` stays on `R`.
6. **Every later request to `R`** carries the cookie. The gateway opens it, removes every identity header the client sent, sets its own (D7), removes its own cookies from the `Cookie` header, and proxies.

**No address in this flow comes from the person.** The return path lives in a sealed cookie, the route's host lives in the sealed state, and the provider's endpoints come from the control plane. Sign-out takes no redirect parameter.

**Every answer the gateway makes itself** in this flow carries `Cache-Control: no-store`, `Referrer-Policy: no-referrer`, `X-Content-Type-Options: nosniff` and `Strict-Transport-Security: max-age=31536000`, and is plain text or a redirect.

**Sign-out.** `GET` or `POST https://R/.nextgen/sign-out` clears the sign-in cookie on `R` and answers a plain page: "signed out of R". When the browser sends `Sec-Fetch-Site` and it is neither `same-origin` nor `none`, the answer is `403`, so another site cannot sign a person out.
- It signs out of one host. Sign-ins on other routes' hosts last until they expire.
- It does not sign out of the provider. When the provider publishes an `end_session_endpoint`, the page gives it as a link, "sign out at the provider too". Without that step, the next page load on `R` signs the person in again with no prompt. The page says so.
- Signing everyone out of everything is a rotation of the cookie key, twice (D6).

**A client that is not a browser** gets `401` and nothing else. Tokens for scripts are not built. A webhook from outside cannot reach a `signed-in` route; it needs a `public` route.

**A WebSocket.** It is the only upgrade the gateway carries, on any route. After a `101` the gateway passes bytes it does not read, so it can strip no header from them: an upgrade to HTTP/2 over clear text (`h2c`), any other upgrade token, a list of tokens, an `HTTP2-Settings` header and `CONNECT` get `400`, and a WebSocket handshake must be a GET over HTTP/1.1 with version 13 and one 16-byte key. The app's `101` is passed on only with the `Sec-WebSocket-Accept` for that key, else `502`. Limit: an app that answers a WebSocket handshake and then reads the bytes as HTTP requests is not covered. The upgrade request is checked like any request: no valid cookie, `401`; its headers are stripped and set as any request's. An open WebSocket is closed when its sign-in expires. The request's context gets a deadline at the cookie's expiry, for requests that ask to upgrade only; Go's reverse proxy closes the instance's side when the context ends *[source: `net/http/httputil/reverseproxy.go`, Go 1.26.5, lines 845 to 854]*.

**A request made as the sign-in runs out.** The cookie is checked when a request's headers arrive. A request already in flight finishes, however long its body. The next page load is sent round to sign in, and comes back to the same path. The next request that is not a page load gets `401`: a form post made after expiry loses its body. That is the cost of a fixed lifetime; the remedy is a longer `signed_in_for`.

**Two tabs.** A second start on the same host replaces the first start cookie. The tab that finishes second gets the "not started in this browser" page, unless a valid sign-in cookie is already there, in which case it is sent to `/`.

**Cross-site requests.** The cookie is `SameSite=Lax`, so a form post or a fetch from another site carries no cookie and gets `401`. Apps behind a `signed-in` route get that protection without asking. A cross-origin API call with credentials does not work, and its preflight gets `401`.

**Rejected.**
- **State kept in the gateway's memory.** Shorter addresses. Cost: a gateway restart breaks every sign-in in progress, and a gateway on two nodes would need to share it.
- **The implicit or hybrid flow.** Tokens would pass through the browser.
- **Refresh tokens,** to re-check the person without a prompt. Cost: a long-lived token per person to hold somewhere. Not built; the lifetime bounds staleness instead.

### D5. What is checked in the ID token, and which claim names the person

The gateway refuses the sign-in unless every line holds. *[memory: these follow OpenID Connect Core, section 3.1.3.7.]*

1. The token is a compact JWS whose `alg` is one of `RS256`, `RS384`, `RS512`, `PS256`, `PS384`, `PS512`, `ES256`, `ES384`, `ES512`, `EdDSA`, and is one the provider's discovery document lists. Never `none`. Never an `HS` algorithm, which would let anyone who knows the client secret sign a token.
2. The signature verifies under a public key from the key set the control plane sent. With a `kid`, that key. With no `kid`, only when the set holds exactly one key.
3. `iss` equals the declared issuer, byte for byte.
4. `aud` contains the client ID. If `azp` is present it equals the client ID, and it must be present when `aud` has more than one entry.
5. `exp` is in the future, allowing 60 seconds. `iat` is present, at most 60 seconds ahead and at most 10 minutes old. `nbf`, if present, is not more than 60 seconds ahead.
6. `nonce` equals the nonce in the state, compared in constant time.
7. `sub` is 1 to 255 bytes with no control characters.

Not checked, and why: `at_hash` (the access token is dropped unused), `acr` and `amr` (the gateway asks for no level of sign-in), `auth_time`.

**Claims come from the ID token only.** The UserInfo endpoint is not called. A provider that returns `email` or `preferred_username` only from UserInfo yields no `X-Nextgen-Email`, and with `name_claim` set to one of those the sign-in is refused with a page that says which claim was missing. *[memory: the standard allows a provider to do this; many put the claims in the ID token.]* The owner's one check against the home provider shows which it does.

**Which claim names the person: `sub`, by default.** It is the only claim the standard promises is stable and never reused *[memory]*.
- `preferred_username` reads better, and the provider may let it change or be reused. The plan says so when it is chosen.
- `email` is used only when `email_verified` is true; otherwise the sign-in is refused.
- **Rejected: `preferred_username` as the default.** An app that keys accounts on a name that can be reused hands one person's account to the next. A default must be the safe choice.

**Values are cleaned before they become headers or a cookie.** A value with a byte below 0x20 or 0x7f is refused: for `sub` and the name claim the sign-in fails, for `email` the header is left out. Each value is at most 255 bytes. Groups: at most 64, each at most 128 bytes, none with a comma; if the provider sends more or longer, the sign-in is refused with a page that says so, because silently dropping a group could change what an app allows.

### D6. The sign-in cookie, and its keys

**Recommended: an encrypted cookie in the browser. No store of sign-ins anywhere.**

**The cookies, exactly.**

| | Sign-in cookie | Start cookie |
|---|---|---|
| Name | `__Host-nextgen-sign-in` | `__Host-nextgen-sign-in-start` |
| Attributes | `Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=<signed_in_for, in seconds>` | `Path=/; Secure; HttpOnly; SameSite=Lax; Max-Age=600` |
| `Domain` | never set | never set |
| Holds, sealed | route identity, `sub`, the name, email, groups, issued at, expiry | `rid`, the return path, expiry |

- `__Host-` makes the browser refuse the cookie unless it is `Secure`, has `Path=/` and has no `Domain`, so no other host can set or receive it *[memory]*.
- `SameSite=Lax`, not `Strict`: with `Strict` the browser would not send the new cookie on the last redirect of a chain that began at the provider, and the person would loop *[memory]*.
- The expiry inside the sealed value is what the gateway trusts. `Max-Age` only tells the browser when to drop it.
- A sealed value over 3,800 bytes is refused before it is set, so a cookie never exceeds the browsers' 4,096 *[memory]*. The limits on groups in D5 keep it far below that.
- The gateway removes both cookies from the `Cookie` header before it proxies, and removes any `Set-Cookie` of either name from an app's response. An app never sees a sealed value and cannot replace one.

**The sealed format.** `v1.<key id>.<base64url, no padding, of a 12-byte random nonce followed by the AES-256-GCM output>`. The plain text is JSON. AES-256-GCM is the baseline's cipher (ADR 0018). Each use has its own key and its own additional data:

| Use | Key | Additional data |
|---|---|---|
| State | HKDF-SHA-384 of the gateway key, info `nextgen sign-in v1 state` | `state` and the issuer and client ID |
| Start cookie | info `nextgen sign-in v1 start <route identity>` | `start` and the route's host |
| Ticket | info `nextgen sign-in v1 ticket <route identity>` | `ticket` and the route's host |
| Sign-in cookie | info `nextgen sign-in v1 cookie <route identity>` | `cookie`, the route's host, the issuer and the client ID |

- A key per route, from the route's identity and not its name, means a value sealed for one route cannot open on another, even a later route that reuses the name or the host.
- The issuer and client ID in the additional data mean that changing the provider ends every sign-in.
- HKDF is `crypto/hkdf` in the standard library *[source: `go doc crypto/hkdf Key`, Go 1.26.5]*.

**Where the key lives.**
- The cookie key is a secret, `sign-in-key`, in the root tenant, in the secret provider. `controller:sign-in` makes it once, 48 random bytes, when the first identity provider is declared. Nobody is shown it. It is part of the backup with every other secret.
- The control plane never sends that value to a node. For each gateway it derives a **gateway key**: HKDF-SHA-384 of the value, info `nextgen sign-in v1 gateway <gateway identity>`, 32 bytes. A gateway node cannot make a cookie another gateway accepts.
- The gateway key travels as certificate keys do: in `Assign`, to the agent's memory, over the local socket, to the gateway's memory. It is never on the node's disk and never logged.

**Rotation.**
- A new version of `sign-in-key` is a rotation. The control plane sends each gateway two keys: from the latest version and from the one before it. The gateway seals with the first and opens with either. The key id in a sealed value is the secret's version number.
- One rotation signs nobody out. A second rotation, within one `signed_in_for` of the first, signs out everyone still holding a cookie from two versions back. Rotating twice in a row signs everyone out.
- Nothing rotates the key on a schedule. A person does it, with the secrets work's command.

**What restarts do.**
- **The gateway restarts:** it dials the agent, gets the same keys, and every cookie still opens. Sign-ins in progress carry on, because the state is sealed and not remembered. Only the list of used states is lost (D4, step 4).
- **The agent restarts:** the gateway keeps serving its last snapshot, keys included, as today. Nobody notices.
- **The control plane restarts:** the key is in the secret provider, so the node gets the same key again.
- **The agent and the gateway both restart while the control plane is down:** the gateway serves nothing at all until the agent's first `Assign`. That is slice 7's existing limit, not a new one.

**Rejected.**
- **A list of sign-ins in the gateway's memory.** A sign-in could be ended one at a time. Cost: every gateway restart signs everyone out, and a gateway on two nodes needs shared state.
- **A list of sign-ins in the store.** One place to end a sign-in. Cost: the control plane on the path of every request, against "When the control plane is unreachable".
- **A key made on the node and kept in a root-only file.** It never crosses the node protocol. Cost: a value outside the secrets model, with no versions or history, on the node's disk; and two nodes of one gateway could not share sign-ins.

**Cost of the recommended option.** One sign-in cannot be ended early. A stolen cookie works on its one host until it expires. A person removed at the provider keeps each route for up to `signed_in_for`.

### D7. What the app receives

| Header | Value | When |
|---|---|---|
| `X-Nextgen-User` | the claim `name_claim` picks; `sub` by default | always |
| `X-Nextgen-Subject` | `sub` | always |
| `X-Nextgen-Issuer` | the declared issuer | always |
| `X-Nextgen-Email` | `email` | only when `email_verified` is true |
| `X-Nextgen-Groups` | the `groups` claim, joined with commas | only when the provider sent it |

- On a `signed-in` route the gateway first removes every header slice 7 lists, and every header starting `X-Nextgen-`, then sets these. On a `public` route it only removes, as today.
- **One addition to slice 7's removal:** a header whose name matches a reserved name once `_` is read as `-` is removed too, for example `X_Nextgen_User`. Some app servers fold the two spellings into one variable *[memory]*, and Go keeps them apart, so today such a header passes *[code: `strip` in `proxy.go` compares canonical names only]*.
- **A signed assertion is not offered** (decision 9, option b). Cost: an app cannot check who the person is without trusting where the request came from. It would be one more header holding a short-lived signed token and a published key, and it can be added without changing anything here.

**What an app must do to trust them: accept them only from the gateway.** What the node's rules already ensure *[code: `internal/agent/netns/rules.go`]*:
- **From outside the node,** nothing reaches an instance: the forward chain drops everything towards an instance's interface except a declared call from another instance.
- **From another instance,** only a workload that declares a call to the app's port reaches it, and it cannot use another instance's address.
- **From the gateway's user,** only the instances and ports that routes name.

**What is missing.**
1. **A workload that declares a call to the app can send these headers itself,** from its own address. The app can tell the two apart only by source address: the gateway's connections come from the node's own address in the cluster prefix (ADR 0023, part 6; not observed, see "Not verified"). Most apps cannot check that, or can only through a "trusted proxies" setting. So the plan names every such caller on the route (D1), and the home app should have no callers.
2. **Any other local user on the node can reach any instance.** The output rule limits only the gateway's user. A node is single-purpose and has no other users; the plan does not change this.
3. **A second route to the same workload with `who: public`** reaches the app with no identity headers at all, since the gateway removes them on every route and sets them only on `signed-in` ones. So an app must treat a missing header as "nobody", never as "trusted".

### D8. Which process talks to the provider, and what a compromised gateway node can do

**Recommended: the control plane reads the provider's discovery document and keys; the gateway redeems codes.**

- **The control plane** (`controller:sign-in`) fetches `<issuer>/.well-known/openid-configuration` and the key set, checks them, records them, and fetches them again every 10 minutes. This is "declaring checks itself", as a domain does: a wrong issuer is a diagnosis in the store within seconds, not a line in a node's log.
- **The gateway** makes one kind of call: the code exchange at the token endpoint. So the client secret reaches the node of each gateway that has a `signed-in` route, as that domain's certificate key already does.
- **The gateway's user may reach only the token endpoint.** Today its output rule drops everything but instances. The agent resolves the token endpoint's host with the system resolver, every 30 seconds, and opens the rule to exactly those addresses and that port. The gateway dials only the addresses the agent gave it, and checks the certificate against the host name. The gateway never does a DNS lookup.

**The rule about the DNS credential does not carry over, and here is why.** The DNS credential can obtain a certificate for any name in the zone, from anywhere, and the gateway never needs it. The client secret is narrower: it is useful only with a code, and the provider sends codes only to the registered redirect URI, which is this gateway. And the gateway needs it on every sign-in.

**What a compromised gateway node can do.** Stated plainly, because the choice rests on it.
- **Already, before this slice:** read every request and response on every route it serves, for every tenant, because it holds the domain's certificate key.
- **With this slice:**
  - tell any app behind it that a request comes from any person. It sets the headers. No design in which the gateway sets headers avoids this;
  - make sign-in cookies for any person on any route of that gateway, and read every cookie that passes;
  - read the client secret, and keep using it after the node is removed, until someone changes it at the provider. With it and a code, it can act as the client. To get a code it must still receive the provider's redirect, which needs the certificate key or the name's DNS.
- **It cannot:** make a cookie that another gateway accepts; read the cluster's `sign-in-key`; reach the DNS credential or the ACME account key; change who the provider says a person is on other gateways.
- **After removing the node:** change the client secret at the provider, set the new value, and rotate `sign-in-key` twice.

**Rejected.**
- **The control plane redeems codes too.** The client secret never leaves control-plane machines. Cost: a request path from the gateway to the control plane, which the one-way socket and the node protocol do not have; every sign-in fails while the control plane is unreachable; and it removes only the third bullet above, since the node still sets headers and seals cookies. This is the option to take if the owner wants the client secret held as the DNS credential is.
- **The gateway does everything, discovery included.** Less control-plane code. Cost: a wrong issuer shows only at the first sign-in, in a log on the node, and the gateway's user needs wider reach.
- **A client with no secret (PKCE only).** No secret reaches any node, and one less thing to set. Cost: anyone who can receive a redirect for the name can redeem a code; and some providers require a secret for a web client *[memory]*. Not built. If the owner prefers it, `client_secret` becomes optional and the rest stands.

**Cost of the recommended option.**
- The client secret is in memory on gateway nodes.
- The gateway trusts the keys the control plane last fetched. If the provider changes its signing key, sign-ins fail for up to 10 minutes, and for as long as the control plane is down. People already signed in are not affected.
- A gateway node that cannot reach the token endpoint (a firewall, a resolver that answers differently on the node) is not a diagnosis in the store, because nothing flows back from the gateway. It is a line in the gateway's log and a `502` page for the person. On the trial the control plane and the node are one machine, so the control plane's own check covers most of it.

### D9. Libraries

- **`github.com/go-jose/go-jose/v4` v4.1.9**, for parsing the provider's key set and verifying the ID token's signature. *[source: read at that version, the newest the Go module proxy lists on 8 December, released 5 November 2026.]*
  - `ParseSignedCompact(token, algs)` takes the list of allowed algorithms and refuses any other at parse time (`jws.go`).
  - `Verify` with a key set picks the key by `kid` and refuses a token with no `kid` (`tryJWKS` in `jwk.go`). So the "exactly one key" case in D5 is the gateway's own two lines: verify with that one key.
  - `JSONWebKey.IsPublic` tells a public key from a symmetric or private one. The control plane keeps only public keys.
  - Its `go.mod` requires nothing but Go 1.24.
- **The standard library for everything else:** `net/http` for discovery, the key set and the code exchange; `crypto/aes`, `crypto/cipher`, `crypto/hkdf`, `crypto/rand`, `crypto/sha256`, `crypto/sha512` and `crypto/subtle` for the cookie. The code exchange is one POST.
- **Rejected: `github.com/coreos/go-oidc/v3` v3.22.0** *[source: read `oidc/verify.go` and `oidc/jwks.go` at that version, released 3 December 2026]*. Its `Verify` checks the issuer, the audience, the expiry and `nbf`. It does not check the nonce ("it's the user's responsibility", `oidc.go`) or `azp`. It brings `golang.org/x/oauth2` v0.36.0 as a second module, and its discovery and remote key set make their own calls, which this design gives to the control plane. Cost of rejecting it: the seven checks in D5 are about 60 lines of this project's own code. They are written out above so the verifier can attack each one.
- **Rejected: `golang.org/x/oauth2`** (v0.38.0 is the newest). It would save the one POST.
- **Take care with HTTP Basic at the token endpoint:** the client ID and the secret are each form-encoded before they are joined and base64-encoded *[memory: RFC 6749, section 2.3.1]*. A secret with a `+` or `%` breaks without it.

### D10. The test provider

**Recommended: a small one in this binary, `nextgen debug oidc-provider`.**

- It listens on loopback over TLS, with a root it makes at start and writes to a file, which the script passes as the identity provider's `ca`. So the script exercises `ca`, and the rule "the issuer is https" has no test exception.
- It signs in one fixed person with no page and no prompt. `POST /test/person?sub=…` on the same listener switches who the next request signs in, so a check can use two people.
- It can be told to lie, one lie at a time: `POST /test/fault?name=…`. That is what lets the checks of D5 be shown at all, because the gateway gets the ID token directly from the provider, and only a provider can hand it a bad one.
- It refuses a code used twice, and checks PKCE, as a correct provider does.
- It needs no network, no image and no package.

**Rejected: a well-known provider from an image in the VM** (Dex is the usual small one). It is an independent implementation, so it would catch a misunderstanding of the standard that the in-tree provider shares. Cost: an image or a build to fetch into the VM, and it cannot be told to lie, so none of the ID token checks could be shown. I did not verify its current release or how it signs in a fixed person without a form.

**Cost of the recommended option.** The provider and the client come from one plan. Two things soften that: different implementers write the two ends (B the provider, A the client), and a different library signs than verifies (the standard library signs, go-jose verifies). The owner's check against the home provider is the only evidence of working with an independent implementation.

## Assumed, for the owner to overturn

Each sits in one place in the code, named in the build plan.

1. **One sign-in host per gateway, with a hand-over to the route's host** (D3). Overturn: a callback on every route's host, each registered at the provider.
2. **The gateway redeems codes, so the client secret reaches gateway nodes** (D8). Overturn: the control plane redeems them.
3. **A client secret is required** (D8). Overturn: allow a client with none.
4. **`signed-in` means anyone the provider signs in; `members` is not built** (D2).
5. **`X-Nextgen-User` is `sub` unless `name_claim` says otherwise** (D5).
6. **A sign-in lasts 12 hours, fixed, with no renewal** (D6). It is one field.
7. **An encrypted cookie, no list of sign-ins** (D6), so one sign-in cannot be ended early.
8. **Headers only, no signed assertion** (D7).
9. **One identity provider per cluster, in the root tenant** (D1).
10. **Claims from the ID token only; UserInfo is never called** (D5).
11. **Sign-out is per host, with a link to the provider's own sign-out** (D4).
12. **`groups` is asked for only when the provider lists the scope** (D1).
13. **The test provider is in-tree** (D10).
14. **go-jose is the one new module** (D9).
15. **The reserved path is `/.nextgen/`** on `signed-in` routes' hosts and on the sign-in host. `nextgen` is a working name, so the prefix is one constant.

## What this slice needs from the secrets work

Read from `internal/secrets/service.go`, `internal/admission/secrets.go` and `internal/view/secrets.go` as they stood in the working tree late on 8 December, while that work was still moving.

**Enough already, if these keep their meaning:**
1. `Service.Read(ctx, "root", name)`: the latest version's field `value`, and its number. Used for the client secret and for `sign-in-key`.
2. `Service.ReadVersion(ctx, "root", name, n)`: field `value` of version `n`. Used for the cookie key one version back.
3. `Service.Write(ctx, principal, "root", name, value)`: a controller's write. Used once, to make `sign-in-key`.
4. `view.SecretVersions` and `SecretVersion.Has("value")`: so plan can refuse an identity provider whose `client_secret` names no secret (P0501), a secret with no field `value` (P0502), or a destroyed value (P0503), with the codes the secrets work already declares.

**Asked for, none of it blocking:**
5. **Version N−1 of `sign-in-key` must stay readable** for one `signed_in_for` after version N is written. If old versions are ever destroyed automatically, this secret needs a hold. Today nothing destroys one unasked, as far as I could read.
6. **A way to record a controller's write as `generated`,** so `secret show` says the key was made and never typed.
7. **`secret set` on a client secret should list the identity provider in its plan,** as it lists workloads that move. In this plan the gateway reads the latest version on every `Assign`, as a domain reads its credential, so a new value reaches every gateway node within seconds and no plan line says so. That is the secrets design's "following", done silently. Either the secrets work lists the identity provider as a consumer that moves at once, or the owner accepts the gap for the trial.
8. **The command that rotates `sign-in-key`** (a `secret generate` that writes a new version of an existing secret). Until it exists the script sets it from a file of random bytes.

**Not needed:** delivery to workloads. The gateway is not a workload. Its values travel in `Assign` and the local socket, in memory, as certificate keys do.

## Threats, for the independent verifier

Each line is a check to run against the built system, with the result that passes. The script covers most; the verifier runs them again from this list alone, with `nextgen debug oidc-provider` as the provider.

1. **Open redirect.**
   - Start a sign-in at `https://R//evil.example/x` and at `https://R/\evil.example`. Pass: the last redirect stays on `R`.
   - `…/.nextgen/sign-out?rd=https://evil.example` and the same on the callback and done paths. Pass: no redirect leaves `R` or `S`; unknown parameters are ignored.
   - Hand-edit `redirect_uri` in the address sent to the provider. Pass: the provider refuses, or the token call fails; either way no sign-in.
2. **A cookie of one tenant's route used on another's.** Sign in at route `R1` (tenant a). Send its cookie value by hand to `R2` (tenant b), same gateway. Pass: `R2` treats it as no cookie.
3. **A route of one tenant reading another's sign-in.**
   - The app behind `R2` echoes its request. Pass: it never receives a `__Host-nextgen-` cookie, its own route's included.
   - The app behind `R2` answers with `Set-Cookie: __Host-nextgen-sign-in=…` and with a `Domain=` cookie of the same name. Pass: the gateway removes the first; the browser's rule covers the second (owner's browser check).
   - A ticket made for `R2` sent to `R1`'s done path. Pass: `400`.
4. **The code cannot be steered across routes** (D3). Start at `R1` in jar 1 and at `R2` in jar 2. Build an authorization address with jar 2's state and jar 1's challenge and nonce. Pass: the callback fails at the code exchange, because the state's verifier does not match, and no ticket for any route is issued. Then tell the test provider to skip its PKCE check and repeat. Pass: the gateway's own nonce check refuses it, reason `nonce`.
5. **Header forgery.** With a valid sign-in, send `X-Nextgen-User`, `X-Nextgen-Subject`, `x-nextgen-groups`, `X_Nextgen_User`, `X-Forwarded-User`, `Remote-User`, each as another person, and the same headers twice. Pass: the app sees only the gateway's values, once each. Over HTTP/2 as well.
6. **A replayed code.** Send the same callback address twice. Pass: the second is `400`, and the provider's log shows one token request. Then restart the gateway and send it again. Pass: refused, this time by the provider.
7. **A callback for a state the gateway did not issue.** Random text; a state from another gateway key; a real state with one character changed; a real state after 10 minutes. Pass: `400` each time, and no call to the provider.
8. **A sign-in planted in another browser.** Complete the callback in jar 1, and present the done address in jar 2. Pass: `400`, "not started in this browser".
9. **A lying provider.** One fault at a time: wrong audience, wrong issuer, wrong nonce, expired, `alg: none`, signed with `HS256` under the client secret, signed by a key not in the set, a reused code accepted. Pass: no sign-in cookie, and the app receives no request. For the reused code: the gateway's own list refuses it.
10. **Sign-in on plain HTTP.**
    - `http://R/` and `http://S/.nextgen/sign-in/callback?code=x&state=y`. Pass: `308` to HTTPS, no cookie set, nothing processed.
    - Every `Set-Cookie` the gateway sends has `Secure`, `HttpOnly`, `SameSite=Lax`, `Path=/`, no `Domain`, and a `__Host-` name.
    - An identity provider with an `http://` issuer. Pass: refused at plan time.
    - A discovery document with an `http://` token endpoint. Pass: R0603, and no sign-in is offered.
11. **An app reachable around the gateway.**
    - From an instance with no declared call: the app's port. Pass: no connection.
    - From outside the node: the instance's address. Pass: no connection.
    - As the gateway's user on the node: the token endpoint's port connects; the API's port and an unrouted instance do not.
    - From an instance that declares a call to the app, with `X-Nextgen-User: someone`. **Expected: the app receives it.** This is the stated limit. Pass: the route's plan named that workload.
12. **Nothing secret at rest or in a log.** Use a client secret with a marker in it. Pass: the marker, the gateway key, a code, an ID token and a cookie value appear in no file under the store, the agent's state directory, or any log, and not in `log read`.
13. **Fail closed.**
    - A `signed-in` route while the provider's check has never passed. Pass: `503`, and the app receives no request.
    - A gateway binary from before this slice, fed by this slice's agent. Pass: it serves `404` for the `signed-in` route, never the app (see A, step 2).
    - A route changed from `signed-in` to `public` and back. Pass: old cookies still open, since the route's identity did not change; a deleted and re-made route refuses them.
14. **The sign-in host.** Any path but the callback is `404`. A route at that host is refused at plan time.

## The build plan

### The shared step, first

B does these two things and tells A. They take minutes, and A starts on them.

1. **The protocol fields,** in `internal/nodeproto/schema.go`, as written under "Protocol fields". The version is the next free one; this plan calls it 9, because 7 and 8 are taken by the secrets delivery and by C5. B raises `ProtocolMin` and `ProtocolMax` and pins the hash, as each earlier slice did.
2. **The shared names,** in a new file `internal/derive/signin.go`, so the plan's lines and the gateway cannot drift:
   - `SignInPrefix = "/.nextgen/"`, `SignInCallbackPath = "/.nextgen/sign-in/callback"`, `SignInDonePath = "/.nextgen/sign-in/done"`, `SignOutPath = "/.nextgen/sign-out"`;
   - `HeaderUser`, `HeaderSubject`, `HeaderIssuer`, `HeaderEmail`, `HeaderGroups`;
   - `SignInCallback(host string) string`, the redirect URI.

### Protocol fields (version 9)

```go
// Assign gains:
// SignIns says how each of the node's gateways signs people in (version 9): one entry per
// gateway that has a sign-in host, at least one route with who signed-in, and a provider
// whose check has passed. Its secret values are held in memory only, never logged or reported.
SignIns []SignIn `json:"sign_ins"`

type SignIn struct {
	Gateway               string      `json:"gateway"`                // Gateway.Name
	Host                  string      `json:"host"`                   // the sign-in host; the gateway serves only the callback there
	Domain                string      `json:"domain"`                 // the Assign.Certificates entry that serves Host; "" until issued
	Provider              string      `json:"provider"`               // the identity_provider object's name, for logs
	Issuer                string      `json:"issuer"`
	ClientID              string      `json:"client_id"`
	ClientSecret          string      `json:"client_secret"`          // the value
	TokenAuth             string      `json:"token_auth"`             // "basic" | "post"
	AuthorizationEndpoint string      `json:"authorization_endpoint"`
	TokenEndpoint         string      `json:"token_endpoint"`
	EndSessionEndpoint    string      `json:"end_session_endpoint"`   // "" when the provider has none
	Scopes                []string    `json:"scopes"`
	Algs                  []string    `json:"algs"`                   // the ID token algorithms allowed
	JWKS                  string      `json:"jwks"`                   // the provider's public keys, as a JWK Set's JSON text
	CAPEM                 string      `json:"ca_pem"`                 // one more trusted root, or ""
	NameClaim             string      `json:"name_claim"`             // "sub" | "preferred_username" | "email"
	SignedInForMs         int64       `json:"signed_in_for_ms"`
	Keys                  []SignInKey `json:"keys"`                   // the gateway keys, newest first; seal with the first, open with any
}

type SignInKey struct {
	ID  string `json:"id"`  // the sign-in-key secret's version, as text
	Key string `json:"key"` // 32 bytes, standard base64
}

// Route gains:
ID ident.ID `json:"id"` // the route object's identity: what a sign-in is bound to
```

- `Route.Who` is already on the wire and now matters: `"public"` or `"signed-in"`.
- When the client secret or the cookie key cannot be read, the gateway gets no `SignIn` entry, and the session logs why without the value. The node then answers `503` on that gateway's `signed-in` routes.
- `Assign.Certificates` must include the certificate of the sign-in host's domain, even when no route is under that domain.

### B: the control plane

**Files B owns here:** `internal/kinds/seed.go` and `reads.go`, `internal/admission/routes.go` (or a new `signin.go` beside it), `internal/derive/routes.go` and `signin.go`, `internal/controllers/signin.go` (new) and `controllers.go`, `internal/nodeproto/**`, `internal/session/serve.go`, `internal/view/read.go`, `cmd/nextgen/debug_oidc.go` (new) and its line in `debug.go`, `cmd/nextgen/fake_run.go`, `scripts/stage1.sh` (the seed's kind count only), `examples/sign-in/`. `seed.go` is also being changed by the secrets work tonight: B touches only the kinds named here and re-reads the file before each edit.

In order:

1. **The shared step.**
2. **The seed.**
   - `identity_provider`, declared, converges at commit, with D1's fields and the R06xx diagnoses.
   - `provider_metadata`, a decision: `provider` (the object's identity, indexed), `issuer`, `authorization_endpoint`, `token_endpoint`, `end_session_endpoint`, `token_auth`, `algs`, `scopes`, `pkce` (`s256` or `unadvertised`), `jwks` (text, at most 65,536 bytes), `jwks_sha256`, `checked_at`.
   - `gateway.sign_in_host`, and the gateway kind's R07xx diagnoses.
   - The route kind's R0209 to R0211, and R0205's new text.
   - `sign-in` joins `kinds.Controllers`.
3. **Admission.** The rules, each in one function:
   - `identity_provider` outside the root tenant: P0209.
   - `issuer` must be `https://`, with a lower-case host, an optional port and path, and no query, fragment or user: P0104 on `issuer`.
   - `ca`, when set, must parse as PEM certificates: P0104 on `ca`.
   - `client_secret`: P0501, P0502 or P0503 as in "What this slice needs", item 4.
   - A second identity provider: R0605.
   - `gateway.sign_in_host`: a valid host (P0104); one label below a declared domain that obtains certificates (R0701); not a route's host (R0702).
   - A route whose host is any gateway's sign-in host: R0209.
   - A `signed-in` route: an identity provider exists (R0210) and its gateway has a sign-in host (R0211).
   - `derive.Unserved` stops refusing `signed-in`. This is the one place that says which `who` values are served.
4. **The plan's lines.** `derive.RouteLines` gains D1's lines for a `signed-in` route. The callers named are the workloads in the route's tenant whose `calls` include the route's workload, after the changeset.
5. **The controller,** `controller:sign-in`, on the pattern of `certificates.go`. Every 2 seconds it reads the identity providers. For each one whose object changed, or whose last check is older than 10 minutes:
   - GET the discovery document over TLS that trusts the system's roots and `ca`. Ten seconds, 1 MiB.
   - Its `issuer` must equal the declared one exactly (R0602).
   - It must offer what the gateway needs (R0603): `authorization_endpoint`, `token_endpoint` and `jwks_uri`, each `https://`; `code` among `response_types_supported`; `S256` among `code_challenge_methods_supported` when that list is present, and `pkce: unadvertised` recorded when it is absent; at least one algorithm from D5 among `id_token_signing_alg_values_supported`; `client_secret_basic` or `client_secret_post` among `token_endpoint_auth_methods_supported`, and `basic` when that list is absent.
   - GET the key set. Keep only public keys whose `use` is absent or `sig`. None left is R0604.
   - Write or replace the `provider_metadata` decision. End any open diagnosis.
   - On failure: keep the last good decision, open the diagnosis, and retry after 1 minute, doubling to 1 hour, and at once when the object changes.
   - Once: if the root tenant has no secret `sign-in-key`, write one, 48 bytes from `crypto/rand`.
6. **The session.** `view` gains the read that builds `SignIns` for a node's gateways; `serve.go` fills in the values, where it fills in certificate keys today:
   - the client secret: `Read("root", <client_secret>)`;
   - the keys: `Read("root", "sign-in-key")` for version N, `ReadVersion` for N−1 when N > 1 and it is readable; each run through HKDF-SHA-384 with info `nextgen sign-in v1 gateway <gateway identity>` to 32 bytes.
   - `Route.ID` is set for every route.
   - The sign-in host's domain joins the node's certificates.
7. **The fake node** prints one line per entry: `sign-in G: host H, provider P (issuer), N keys held, client secret held`. Never a value.
8. **`nextgen debug oidc-provider`,** as D10 describes:
   - flags: `--listen 127.0.0.1:PORT`, `--issuer URL`, `--client-id`, `--client-secret-file`, `--redirect-uri`, `--ca-out FILE`;
   - `/.well-known/openid-configuration`, `/keys`, `/authorize`, `/token`, `/end-session`;
   - the fixed person: `sub` `test-person-1`, `preferred_username` `tester`, `email` `tester@example.test` verified, `groups` `["family","admins"]`;
   - an ES384 signing key made at start; a P-384 root and leaf for the listener;
   - `/test/person` and `/test/fault`, with the faults of threat 9, and one more, "PKCE not checked", for threat 4;
   - it logs each request's path and never a code, a token or the secret.
9. **`stage2.sh`** gains one step with the fake node: the plan refusals of this slice, the plan's lines for a `signed-in` route, and the fake node's `sign-in` line. No VM needed.

### A: the node

**Files A owns here:** `internal/agent/gateway/**` (new files `signin.go`, `seal.go`, `oidc.go` beside `proxy.go`), `internal/agent/agent/gateway.go` and `rules.go`, `internal/agent/netns/rules.go`, `cmd/nextgen/gateway.go`, `scripts/home-sign-in.sh` (new), `scripts/home-trial/**`, `go.mod` for go-jose.

In order:

1. **The socket's snapshot.** `gateway.Snapshot` gains `SignIns`, a copy of the protocol's entries plus `TokenAddrs []string`, the token endpoint's addresses as the agent resolved them. `gateway.Route` gains `Who` and `ID`. `SignIn` gets the `String` and `GoString` that `Cert` has, so a stray print shows no value.
2. **Fail closed for an old gateway.** The agent writes `public` routes under `routes`, as today, and `signed-in` routes under a new name, `signed_in_routes`. A gateway process from before this slice does not know the new name and serves `404` for them. Any other `who` is left out and logged.
3. **The agent.**
   - It keeps `Assign.SignIns` in memory, replaced on every `Assign`, never logged.
   - It resolves each token endpoint's host every 30 seconds and at each `Assign`. A failed lookup keeps the last addresses.
   - The output rule gains two sets, `provider4` and `provider6`, of address and port, and one accept line each for the gateway's user. Everything else is still dropped.
   - A sign-in host is served like a route for certificates: only once its `Domain` names a certificate the node holds.
4. **Sealing** (`seal.go`): D6's format, keys and additional data, in one file, with nothing else in it.
5. **The checks on a request** (`signin.go`), for a host in `signed_in_routes`:
   - paths under `/.nextgen/` are the gateway's: done, sign-out, and `404` for the rest;
   - no entry in `SignIns` for the gateway, or no key: `503`, "sign-in is not ready";
   - a valid cookie: strip, set the headers, remove the gateway's cookies, proxy; an upgrade gets the deadline of D4;
   - otherwise D4, step 1.
   - The sign-in host is its own entry in the table: the callback, and `404` for everything else; port 80 redirects as for a route.
6. **The provider's side** (`oidc.go`): the code exchange and D5's checks. The HTTP client dials only `TokenAddrs`, verifies the certificate for the token endpoint's host against the system's roots and `CAPEM`, follows no redirects, and uses no proxy from the environment.
7. **Stripping.** `strip` gains the underscore rule of D7. `ModifyResponse` removes the gateway's cookie names from an app's `Set-Cookie`.
8. **Logging.** One line per completed sign-in: the route and the `sub`. One line per refusal: the route and a reason from a fixed list (`state`, `used`, `route`, `exchange`, `alg`, `signature`, `iss`, `aud`, `time`, `nonce`, `sub`, `claim`, `size`, `browser`). Never a code, a token, a cookie, a key or the provider's own error text.
9. **The script,** below.

A may add `nextgen debug gateway-feed FILE`, which serves a snapshot from a file on a socket, if it wants to run the gateway before B's half lands. It is not required.

### Diagnoses

Codes follow the existing numbering: R02xx is the route's, R06xx is new for the identity provider, R07xx is new for the gateway. If another slice has taken a number by the time this is built, take the next free one and say so in the build log.

| Code | On | Raised | Says | Fix it gives |
|---|---|---|---|---|
| R0205 | route | plan | (text changed) `who members needs the tenant's member list, which this release does not have` | set `who: signed-in`, or `public` |
| R0209 | route | plan | `{host} is gateway {gateway}'s sign-in host` | give the route another host |
| R0210 | route | plan | `who signed-in needs an identity provider, and none is declared` | declare an `identity_provider` in the root tenant, with its issuer, client ID and client secret |
| R0211 | route | plan | `gateway {gateway} has no sign-in host` | set `sign_in_host` on gateway {gateway}, such as `sign-in.{domain}`, and register `{callback}` at the provider |
| R0601 | identity_provider | controller | `identity provider {provider}: {url} could not be read: {error}` | check the issuer, that the control plane can reach it, and `ca` if its certificate is not public; checked again every minute |
| R0602 | identity_provider | controller | `identity provider {provider}: it says its issuer is {found}, and {declared} is declared` | set `issuer` to exactly {found} |
| R0603 | identity_provider | controller | `identity provider {provider}: it does not offer {missing}, which sign-in at the gateway needs` | names what is missing; nothing is served with less |
| R0604 | identity_provider | controller | `identity provider {provider}: its keys at {url} could not be read, or none is a public signing key: {error}` | as R0601 |
| R0605 | identity_provider | plan | `{other} is already the cluster's identity provider; choosing between providers at sign-in is not built` | change {other} instead |
| R0701 | gateway | plan | `sign-in host {host} is not one label below a declared domain that obtains certificates` | use a host such as `sign-in.{domain}` |
| R0702 | gateway | plan | `{host} is already routed by {other}` | choose another sign-in host, or change {other} |

While R0601 to R0604 are open and no earlier check passed, the gateway has no `SignIn` entry, and `signed-in` routes answer `503`. Each diagnosis says so in its message: `signed-in routes on its gateways answer 503 until this passes`, or `…keep using what was read at {checked_at}` when an earlier check passed.

### The script: `scripts/home-sign-in.sh`

It runs as `home1.sh` does: built on the laptop, run as root inside a Linux VM, with `testbed.sh` (`TESTBED_NO_VG=1`) for the certificate authority and DNS, installed with `install.sh`, and removed at the end, pass or fail. Everything is on loopback and the VM's own address. The client is `curl` with a cookie jar and `--resolve`. No person and no browser.

| Step | Does | Shows |
|---|---|---|
| 0 | Test bed up; install; declare the domain; wait for its certificate; gateway with `sign_in_host: sign-in.<zone>`; tenants `a` and `b`, each with an app that echoes its request's headers and the address it came from | the ground the rest stands on |
| 1 | Plan, in turn: a `signed-in` route with no provider; `who: members`; a route at the sign-in host; a provider with an `http://` issuer; a provider whose `client_secret` names no secret; after step 2, a second provider | R0210, R0205, R0209, P0104, P0501, R0605, each with its fix |
| 2 | Declare the identity provider while the test provider is not running; then start `nextgen debug oidc-provider` | R0601 opens within 5 s; it ends within 5 s of the provider starting; a `provider_metadata` decision exists; `sign-in-key` exists at version 1 |
| 3 | Plan and apply route `web.<zone>` in tenant `a`, `who: signed-in` | the plan's lines of D1, with the callback address and the lifetime |
| 4 | `curl` with no cookie: once plain, once with `Accept: text/html` | `401`; then `302` to the provider with `code_challenge_method=S256`, a state, a nonce and the callback as `redirect_uri`; the start cookie's exact attributes |
| 5 | `curl -L` with a jar, to `/some/path?q=1` | lands on `/some/path?q=1` with `200`; the app saw the five headers with the test person's values; the app saw no `__Host-nextgen-` cookie; the sign-in cookie's exact attributes; **the address the app saw the request come from**, recorded in the build log |
| 6 | The same jar, with forged headers, the underscore spelling included | threat 5 |
| 7 | Route `other.<zone>` in tenant `b`, `who: signed-in`. The jar from step 5; then step 5's cookie value sent by hand | no cookie is sent to the other host; the hand-sent value is treated as none; threat 2 and 3 |
| 8 | The callback and done addresses captured in step 5, replayed: unchanged, with a changed state, in a fresh jar, and at the other route | threats 6, 7, 8, and a ticket refused on another route |
| 9 | The steering check, with the provider checking PKCE and then not | threat 4 |
| 10 | Start addresses with `//evil.example/` and a backslash; sign-out with `?rd=` | threat 1 |
| 11 | Each fault in turn, then none | threat 9; then a clean sign-in works again |
| 12 | `http://` requests to the route and to the callback | threat 10 |
| 13 | Restart the gateway; `kill -9` the agent; restart the server | the jar's cookie works after each; `sign-in-key` is still at version 1 |
| 14 | Rotate `sign-in-key` once, then again | the cookie works after one rotation and is refused after two |
| 15 | Set `signed_in_for` to 1 minute; sign in; open the upgrade echo of slice 7; wait 65 s | the open connection is closed at expiry; a page load is sent to sign in; a plain request gets `401` |
| 16 | Sign out; then a request with `Sec-Fetch-Site: cross-site` | the cookie is cleared with the same attributes; `403` |
| 17 | From an instance with no declared call, and as the gateway's user to the API | threat 11, first three parts |
| 18 | A workload that declares a call to the app sends `X-Nextgen-User` | the app receives it, and the route's plan named that workload: the limit, shown |
| 19 | Search every file and log for the marker in the client secret, a captured code, the ID token and a cookie value | threat 12 |
| 20 | `scripts/stage4.sh` and `scripts/home1.sh` | nothing earlier broke |

Step 15 adds about 70 seconds. The whole script should stay under 5 minutes.

### What stays for the owner, once, against the home provider

1. Let the trial reach the provider on 443 at the router, as "Safety beside production" in home-trial.md already lists.
2. Register one client at the home provider for the trial, with the redirect URI the plan prints. Keep its secret out of the shell history: `nextgen secret set` from a file or a prompt.
3. Declare the identity provider and set the gateway's `sign_in_host`. Check that no diagnosis is open.
4. Put a `signed-in` route on the echo app. Open it in a browser. Sign in with a passkey.
5. Read the echo: the five headers, and whether `email` and `groups` came. If they did not, the home provider keeps those claims at UserInfo, and choice 10 needs another look.
6. Open the route in a second browser profile: it must ask for sign-in. Sign out, and follow the link to the provider's sign-out.
7. In the browser's developer tools, check the cookie: `__Host-` name, `Secure`, `HttpOnly`, `SameSite=Lax`, host-only.

This is the only evidence that the client works with a provider this project did not write, and the only run in a real browser.

### Not shown by the script

- A real browser: the `__Host-` and `SameSite` rules, the redirect chain, a service worker.
- A provider this project did not write.
- A provider that changes its signing key.
- A gateway on more than one node, and two gateways.
- A gateway node that can reach the provider when the control plane cannot, or the reverse.
- WebSocket over HTTP/2, and load.

### Not built

- `members`, and the list of people in the store.
- Built-in passkeys, which ADR 0025 makes the cluster's own way to sign in.
- Sign-in for the API and the command-line tool.
- Tokens for clients that are not browsers; the `connect` tunnel for raw ports.
- A signed assertion for apps.
- Ending one sign-in early.
- More than one provider; a provider per tenant; UserInfo; refresh tokens.
- A diagnosis for a gateway node that cannot reach the token endpoint.
- Rotation of the cookie key on a schedule.

## What this means for the ADRs

For the supervisor to apply, if the owner keeps the recommendations.

- **ADR 0025.**
  - After "Organizations connect an OIDC provider … through the identity provider interface", add: "An identity provider is declared once, as one object. The control plane reads the provider's own description and signing keys and records them; a provider it cannot read is a diagnosis. The gateway redeems sign-in codes, so the provider's client secret reaches the gateway nodes that serve a `signed-in` or `members` route, and no others."
  - Add: "A gateway has one sign-in host, registered once at the provider. A sign-in is held by the browser as an encrypted, host-only cookie per route, so one route's app can neither read nor replace another's, and a sign-in cannot be ended before it expires."
  - Add to Consequences: "An app receives who the person is in headers the gateway sets. The plan names every workload that can reach the app without passing the gateway, because each of those can send the same headers."
  - Add to Consequences: "The sign-in host is reserved: no route may use it."
- **design.md, Gateway.** In "Who and where are separate settings", after `signed-in`, add "(the plan states how long a sign-in lasts, which is also how long a person removed at the provider keeps the route)".
- **design.md, Secrets.** "Delivery uses the workload's identity" covers workloads. Add that a gateway receives certificate keys, the client secret and its cookie key over the node protocol, held in memory.
- **CONTEXT.md.** Add **Identity provider** (avoid: IdP, auth server, SSO), **Sign-in** (a person's signed-in state on one route's host; avoid: session, login) and **Sign-in host** (avoid: callback host, auth domain, sign-in name). The Actor entry avoids "User", and the header `X-Nextgen-User` settled in slice 7 uses it; either the header is an exception, as a name apps expect, or it becomes `X-Nextgen-Person` before any app depends on it.
- **home-trial.md.** Decision 9's "trusted only from its address" needs the caveat in D7: an app that cannot check the source address is exposed to its own callers.

## Not verified

- **Browser behaviour,** all from memory, none tested and no page opened today: the `__Host-` prefix rules; that `SameSite=Lax` cookies are sent on the last hop of a redirect chain that began on another site, and `Strict` ones are not; that a service worker sees page loads to paths the gateway answers; the 4,096-byte cookie limit; that a script cannot replace an `HttpOnly` cookie.
- **The standards,** from memory: the ID token checks of OpenID Connect Core 3.1.3.7; that a provider may return profile claims only from UserInfo; that a provider must refuse a reused code (RFC 6749, 4.1.2); exact matching of redirect URIs; the form-encoding inside HTTP Basic (RFC 6749, 2.3.1); that `sub` is the only claim promised stable.
- **The home provider:** whether it puts `email`, `preferred_username` and `groups` in the ID token; which algorithm signs its tokens; whether it lists `S256` and a `groups` scope; whether it offers an `end_session_endpoint`; whether it can restrict a client to some accounts.
- **The address an app sees a gateway's request come from.** ADR 0023 says a node's own traffic comes from its address in the cluster prefix. Slice 7 did not record it. Step 5 does.
- **That app servers fold `X_Nextgen_User` into `X-Nextgen-User`.** A known class of fault; no server was checked.
- **The kind language's spelling of a 12-hour default.** If it has no hour unit, write it in seconds.
- **The well-known test provider I rejected:** its current release, and how it signs in a fixed person with no form.
- **The secrets work's final shape.** I read it mid-change. The four calls I rely on existed late on 8 December.
- **go-jose's behaviour when `Verify` is given a single `JSONWebKey` whose own `alg` or `use` disagrees with the token.** I read the key-set path only.
- **Nothing in this plan was run.**

## Build log: C4 (gateway)

The gateway's half, built on 8 and 9 December. The control-plane half, the agent's join and the node's rules are other slices. Everything below ran in a Linux pod, on loopback, with no agent and no control plane; nothing ran on a node, and nothing ran in a browser.

### What was built

- **Two defects in the gateway as slice 7 left it, fixed first** (`internal/agent/gateway/proxy.go`).
  - **Forged identity headers.** One request with 14 forged headers: 9 reached the app (`X_Nextgen_User`, `X-Nextgen_User`, `X_nextgen_groups`, `Remote_User`, `Remote_Name`, `X_Forwarded_User`, `X_Forwarded_Preferred_Username`, `X_Auth_Request_Email`, `X_Webauth_User`). `strip` now compares every header's name as a forgiving backend would fold it: any case, `_` read as `-`, no spaces around it. After the fix none of the 14 reaches the app. Go's server already merges repeats of one spelling, refuses a name with a space before the colon (400), and folds a line that starts with a space into the header before it; all three are checked.
  - **The reserved list** is slice 7's 17 names, with three of its families widened to whole prefixes: `X-Nextgen-`, `X-Auth-Request-`, `X-Remote-`, `X-Webauth-`. The exact names stay for `X-Forwarded-User`, `-Email`, `-Preferred-Username`, `-Groups`, `-Access-Token` and `Remote-User`, `-Email`, `-Groups`, `-Name`, because `X-Forwarded-For`, `-Host` and `-Proto` are legitimate. No list of names other proxies use can be complete, so the comment says what an app must do: trust `X-Nextgen-*` and nothing else. Request trailers are stripped the same way.
  - **One bad certificate dropped a good one.** A snapshot whose pair for a name did not load (a key that does not match) left that name with no certificate, and the handshake failed. Now the pair is skipped with a log line, the certificate held for its names before stays in use (`kept from before` in the load line), and every other certificate and route loads as given. Limits: the kept certificate lives in the gateway's memory only, so a gateway that starts on a bad pair, or restarts while one is being sent, has nothing to keep and logs `none is held from before; the name is not served`. To reach the control plane later it needs a `Certificates` list in `nodeproto.Report` beside version 8's `Gateways` (domain, `served`, `kept` or `refused`, and the error). The socket is one-way, so the agent would make the same check on `Assign.Certificates` before it feeds the gateway.
- **The test provider,** `nextgen debug oidc-provider` (`cmd/nextgen/debug_oidc.go`), as D10 says: loopback only (it refuses another address), TLS under a root it makes and writes out, one fixed person, no page. It checks the redirect URI, PKCE and code reuse as a correct provider does. `POST /test/fault?name=…` makes it tell one of 27 lies; `POST /test/person` changes who signs in; `GET /test/count` counts token requests. It signs with the standard library's ECDSA (ES384) and shares no code with the gateway.
- **The app,** `nextgen debug oidc-echo` (`cmd/nextgen/debug_oidc_echo.go`): it reads the socket itself and answers with the request's head byte for byte, so no spelling of a header is folded before the script sees it. It answers an upgrade with 101 and echoes; `/set-cookie` tries to plant the gateway's cookie names.
- **The flow** (`signin.go`, `seal.go`, `oidc.go` beside `proxy.go`), as D3 to D7 say: the start cookie and sealed state; the callback on the sign-in host only; the used-state list; the code exchange with PKCE; D5's seven checks; the 60-second ticket bound to the start cookie's `rid`; the host-only `__Host-` cookie; the five headers; sign-out; 401 for anything that is not a page load; an upgraded connection closed at the cookie's expiry.
- **The snapshot** (`snapshot.go`): `sign_ins`, `signed_in_routes`, and `who` and `id` on a route. Fields are under "The fields" below.
- **The test hooks** on `nextgen gateway`, refused without `NEXTGEN_TEST_HOOKS=1`: `--test-snapshot FILE` (the snapshot from a file, read again when it changes, and the socket never dialled), `--test-https PORT`, `--test-http PORT`. Addresses the gateway builds are never given a port, so the script maps hosts to the test ports with curl's `--connect-to`.
- **`scripts/home-sign-in.sh`**: `MODE=hook` is built. `MODE=node` prints SKIP; the checks use only `setup`, `reconf`, `gwlog`, `gwrestart` and the curl helpers, which are what a node mode replaces.

### Read before use

- **`github.com/go-jose/go-jose/v4` v4.1.9**, the newest the module proxy lists; release notes read from v4.1.4 to v4.1.9 (v4.1.5 checks the algorithm against the key's curve; v4.1.6 caps RSA keys in a JWK at 4096 bits; v4.1.7 is five security fixes). Source read: `jws.go` (`ParseSignedCompact`, `sanitized`), `signing.go` (`Verify`, `DetachedVerify`, `newVerifier`), `jwk.go` (`tryJWKS`, `unmarshalJSON`, `Valid`, `IsPublic`), `asymmetric.go` (the three `verifyPayload`).
  - `ParseSignedCompact` refuses an algorithm outside the list at parse time. True, as the plan says.
  - **The plan is wrong about `Verify` with a key set:** it tries only the first key that has the token's `kid`. Given one `JSONWebKey` it ignores that key's `alg` and `use` (this answers the plan's "Not verified" item). Given a `[]byte` it verifies an HMAC.
  - So the gateway never hands `Verify` a key set. It keeps only RSA (2048 bits or more), ECDSA and Ed25519 public keys with `use` absent or `sig`, parses the set key by key so one unknown key does not cost the rest, tries every key with the token's `kid`, refuses a key whose own `alg` differs from the token's, and passes `Verify` the bare public key.
- **Go 1.26.5's standard library:** `crypto/hkdf.Key` (generic over the hash; SHA-384 here), `Request.CookiesNamed`, `textproto`'s handling of a space in a header name, the server's `invalid header name` check, and `ReverseProxy`: it removes hop-by-hop headers before `Rewrite` runs, so a client's `Connection: X-Nextgen-User` cannot remove the gateway's header (checked), and it closes an upgraded connection when the request's context ends.

### Shown: `scripts/home-sign-in.sh`, 147 PASS, 0 FAIL, twice in a row, 25 s a run

`NEXTGEN=… OLD_NEXTGEN=… scripts/home-sign-in.sh`, as root in the pod, the gateway as `nobody` on ports 18443 and 18080. One line per check. By section:

1. **No sign-in (10).** 401 and no redirect for a plain request, a POST, a `cors` fetch and an upgrade; 302 to the provider for a page load, with exactly the parameters of D4; the start cookie's exact attributes.
2. **A sign-in (11).** Each hop's status and address; the sign-in cookie's exact attributes; the return to `/some/path?q=1`; the five headers with the test person's values; no gateway cookie reaches the app; the app's own cookies pass; HTTP/2 and HTTP/1.1. **The address the app saw the request come from was `127.0.0.1`**, which says nothing about a node.
3. **Forged headers (7).** 27 forged headers in every spelling, on a signed-in route and a public one, over both protocols.
4. **A second host (7).** The first host's cookie is not sent to the second; the second gets its own cookie through the hand-over with one more code redeemed (the test provider never prompts, so "no second prompt" is the provider's property, not shown here); each route's cookie is refused on the other; an app's `Set-Cookie` under the gateway's names is removed in three spellings.
5. **Replays (16).** A callback address twice (400, no call to the provider); a state respelt, random, missing, changed in one character, sealed under another key; a ticket in a browser that did not start it, in one with its own start cookie, on another route, with a character added; after a real gateway restart the old callback is refused by the provider (502, one call) and old cookies still open.
6. **Steering (2).** Threat 4, with PKCE checked by the provider (502) and not (403, reason `nonce`).
7. **Open redirects (11).** Five hostile start paths; forwarding headers; redirect parameters on the callback, done and sign-out paths; a hand-edited `redirect_uri`; and no `Location` in the whole run names any host but the routes', the sign-in host's and the provider's.
8. **Plain HTTP (4).** 308 with no cookie and nothing processed; settings with an `http://` endpoint are refused whole (503).
9. **A lying provider (38).** Each lie: no ticket, no cookie, nothing to the app, the expected reason logged once: wrong issuer, audience, `azp` (two forms), nonce (two), expired, `iat` ahead and too old, `alg: none`, HS256 under the client secret, an unknown key under the right `kid` and under its own, a payload changed after signing, a subject with a line feed and an empty one, 65 groups, a comma in a group, groups as a string, no ID token, a redirect and a 500 from the token endpoint, an error from the authorization endpoint (its code shown, its description never), a code redeemed twice. Also: a wrong client secret, a token endpoint certificate under the wrong root, no address for the token endpoint, the three `name_claim` values, an unverified email, a token with no `kid`, `token_auth: post`, two people in two browsers.
10. **Cookies and keys (20).** Six tamperings, each 401; one rotation keeps a cookie and a second ends it; a new route identity refuses the old cookie; `signed-in` to `public` and back keeps it; another client ID ends every sign-in; with `signed_in_for` 4 s an upgraded connection is closed at 4 s (and held open under 12 h), the expired cookie gets 401, and a page load signs in again and returns to the same path.
11. **Sign-out (5).** 403 for `cross-site` and `same-site`; the cookie cleared with the same attributes; other hosts untouched.
12. **Fail closed (11).** 404 on every path of the sign-in host but the callback; a route at the sign-in host is not served; a route whose `who` does not fit its list is not served; a signed-in route with no identity, or with no sign-in settings, answers 503 with or without a cookie; the reserved path, `/%2enextgen/` included, never reaches the app; a bad certificate pair is skipped and the old one kept; **a gateway built from the code before this slice, given this snapshot, answers 404 for both signed-in routes and serves the public one.**
13. **Cookies and logs (5).** All 78 distinct `Set-Cookie` lines of the run have the full attribute set; the gateway's and the apps' logs hold no client secret, key, code, state, ticket, cookie value, token or provider error text; every refusal logged a reason from the list.

### Not shown

- **Everything that needs a real browser:** that a browser enforces `__Host-` and refuses a `Domain=` cookie of the same name planted by a sibling host (threat 3, second part); that `SameSite=Lax` sends the new cookie on the last hop of the chain and withholds it from a cross-site POST or fetch (D4, "Cross-site requests"); the service-worker premise behind D3 and so threat 4 as a browser would meet it; the two-tabs case as tabs; that a script cannot replace an `HttpOnly` cookie.
- **Everything that needs a node:** threat 11 whole (an instance with no declared call, outside the node, the gateway's user and the token endpoint); the address an app sees a request come from; threat 12 beyond the gateway's own log (the store, the agent's state directory, `log read`); restarts of the agent and the server (script steps 13 and 14 used the hook's file for keys).
- **Everything in the control plane:** the plan-time refusals, the plan's lines, the controller and its diagnoses, the key derivation per gateway (script steps 0 to 3, 17, 18, 20).
- **The old gateway through the socket.** The 404 was shown with the committed gateway code plus the three test flags, reading the same file. A real old binary takes only the socket.
- **A state or a ticket past its own expiry.** There is no clock hook. Expiry is one check in `sealer.open`, shared by all four sealed values, and it was shown on the cookie.
- **Limits that were built and never reached:** 16 exchanges at once; 65,536 used states; the 10 s and 1 MiB bounds on the token answer; a sealed value over 3,800 bytes.
- **A provider this project did not write,** and one that puts claims only at UserInfo or sends no `groups`. A provider that changes its signing key. WebSocket over HTTP/2. Two gateways, or one gateway on two nodes.
- **`gofmt`, `go vet` and the build are clean for the gateway and `cmd/nextgen` on linux/amd64, linux/arm64 and darwin.** No unit tests were written.

### The fields

**The snapshot** (`internal/agent/gateway/snapshot.go`), which the agent's join must fill:

- `gateways[].routes[]`: the `public` routes only, with `who` `"public"` or absent.
- `gateways[].signed_in_routes[]`: the `signed-in` routes, each with `who: "signed-in"` and `id`, the route object's identity in its text form. The gateway serves 404 for a route whose `who` does not fit its list, and 503 for a signed-in route with no usable `id`.
- `sign_ins[]`, at most one per gateway: `gateway`, `host`, `provider`, `issuer`, `client_id`, `client_secret`, `token_auth`, `authorization_endpoint`, `token_endpoint`, `end_session_endpoint`, `scopes`, `algs`, `jwks`, `ca_pem`, `name_claim`, `signed_in_for_ms`, `keys[]{id,key}`, and `token_addrs`, the token endpoint's addresses as the agent resolved them. That is the protocol's `SignIn` without `domain`, plus `token_addrs`.

**The protocol, version 9: what this half expects** is the plan's `SignIn` and `SignInKey` as written, `Route.ID`, and `Route.Who`. The gateway refuses a whole entry, and answers 503 on that gateway's signed-in routes for people already signed in too, unless:

- `host` is a lower-case host name; `issuer`, `client_id` and `client_secret` are not empty; `token_auth` is `basic` or `post`;
- `authorization_endpoint` and `token_endpoint` are `https` with a host, no user and no fragment (an `end_session_endpoint` that is not is left out, not refused);
- `scopes` holds `openid` and only scope tokens;
- `algs` holds at least one of D5's ten;
- `jwks` holds at least one key the gateway keeps: RSA of 2048 to 4096 bits, ECDSA, or Ed25519, public, with `use` absent or `sig`;
- `name_claim` is one of the three; `signed_in_for_ms` is 1,000 to 2,592,000,000;
- `keys` holds 1 to 8 keys, each `id` 1 to 16 letters and digits and not repeated, each `key` exactly 32 bytes in standard base64;
- `ca_pem` is empty or holds a certificate; every `token_addrs` entry is an IP address. An empty `token_addrs` is accepted: sign-ins already made keep opening and new ones fail at the exchange.

**Where the plan's protocol section needs to change.**

1. **The server sends a `signed-in` route, and any `SignIn`, only to a node whose Hello has `capability >= 2`** (`nodeproto.CapabilitySignIn`), because today's agent serves every route it is sent and ignores `Route.Who`. This came from the control-plane half. The capability is raised in `internal/agent/agent/agent.go` by whoever builds the join, in the same change, never before it. The gateway's own guard stays: the two cover different gaps.
2. **R0604 must use the gateway's rule for a usable key,** not "public, `use` absent or `sig`" alone. Otherwise a provider whose only key is RSA of 1024 or 8192 bits passes the controller's check and every sign-in fails at the gateway with reason `signature`.
3. **`algs` is the intersection** of the discovery document's list and D5's. An entry with none is refused whole.
4. **"When the client secret or the cookie key cannot be read, the gateway gets no `SignIn` entry"** has a cost the plan does not state: people already signed in get 503 too, since the keys that open their cookies came in that entry.
5. **`Domain` is the agent's concern only.** The join should pass the entry on whether or not the sign-in host's certificate has come: without the certificate the handshake at the sign-in host fails by itself, and routes under other domains keep opening cookies.
6. **`SignInKey.ID`** is letters and digits. The plan's "version number, as text" fits.

### Changes needed in files this slice does not own

- **`internal/agent/netns/rules.go`:** `GatewayOut` gains `Provider []netip.AddrPort`. `Ruleset` gains two sets, `provider4` (`ipv4_addr . inet_service`) and `provider6` (`ipv6_addr . inet_service`), and two lines in chain `output` before the drop: `meta skuid UID ct state new ip daddr . tcp dport @provider4 accept` and `meta skuid UID ct state new ip6 daddr . tcp dport @provider6 accept`.
- **`internal/agent/agent/gateway.go`:** keep `Assign.SignIns` in memory, never logged; resolve each token endpoint's host at each Assign and every 30 seconds, keeping the last addresses on failure; fill `token_addrs`; put them in `gatewayOut`; write `signed-in` routes under `signed_in_routes` with `who` and `id`, `public` ones under `routes`, and leave out any other `who` with a log line. `gatewayOut` must still include the backends of signed-in routes.
- **`internal/agent/agent/agent.go`:** the capability, as above.
- **`cmd/nextgen/debug.go`:** nothing is required. The two debug commands join the `debug` mode from an `init` in `debug_oidc_echo.go`, so this slice changed no other file's switch. Two `case` lines in `runDebug` would be plainer, and then that `init` goes.
- **`internal/derive/signin.go`** (the plan's shared names): it does not exist yet. The constants are exported from `internal/agent/gateway/signin.go` (`SignInPrefix`, `SignInCallbackPath`, `SignInDonePath`, `SignOutPath`, the five `Header…` names). One of the two files should import the other.
- **`internal/agent/image/image.go`** does not build for darwin as of this log (`unix.Syncfs` is undefined there). It is not this slice's file and was left alone. The rest of the tree builds for darwin, and all of it for linux/amd64 and linux/arm64.

### Where the plan was wrong, unsafe or unbuildable, and what was done

1. **Unsafe: the used-state list keyed on the SHA-256 of the state's text.** Go's base64 decoder skips CR and LF, and unless strict accepts stray trailing bits, so one state can be written many ways and a used one would pass again. The list is keyed on what the state holds (route, verifier, nonce), and sealed values are decoded strictly and refused if they hold CR or LF. Checked: "the used state respelt with a line feed".
2. **Wrong: go-jose's `Verify` with a key set** (above).
3. **Not said: a full used-state list.** It refuses new callbacks with 503 until entries expire. Forgetting the oldest would let a state be used again. Cost: 65,536 callbacks with valid states inside 10 minutes stop new sign-ins. Sign-ins already made are not affected.
4. **Not said: values a server would change.** `sub`, the name, the email and a group are also refused with a space at either end or invalid UTF-8. A `groups` claim that is not a list of strings is refused, not dropped.
5. **Not said: `email_verified` must be the JSON value `true`.** The text `"true"` does not count.
6. **The reason list** gains `provider` (the provider sent an error) and `busy` (the 16-call cap or a full list). `exchange` and `time` carry a fixed note, such as `status 400`, `certificate`, `connect`, `iat`.
7. **Statuses the plan did not give:** 403 for a refused ID token and for a provider's error; 502 for a failed exchange; 405 for a method the callback, done or sign-out path does not take.
8. **The additional data** is a JSON array of the format's version, the key id, the use and the plan's parts, so no two lists of parts read the same. This is inside the gateway only.
9. **Sign-out clears the sign-in cookie only,** as the plan says. A first draft cleared the start cookie too; curl 7.88.1 keeps a cookie that a response clears when a second expired cookie follows it (reproduced against a plain Python server), so the jar check failed. Browsers are not known to share this.
10. **The plan's `strip` addition covered `_` for the reserved names.** The independent check of level 1 found the same hole in the names apps trust by habit, so the rule is applied to the whole reserved set.

### Choices for the owner

- **The reserved header list** (above): wider breaks an app that uses one of those names for itself; narrower trusts apps to ignore them.
- **Sign-out by `GET` with no `Sec-Fetch-Site`** is allowed, as the plan says. A browser too old to send the header can be signed out by a link on another site.
- **A ticket is not single-use by a list.** It is tied to the start cookie, which the hand-over clears, and lasts 60 seconds.
- **The gateway accepts `signed_in_for` down to 1 second,** so the script can show expiry in seconds. Admission holds the 1-minute floor.
- **`email_verified` as text is refused** (5 above). The owner's check against the home provider shows whether that matters.
- **The script's old-gateway check takes `OLD_NEXTGEN`,** a binary built from the code before this slice with the three test flags added. Without it the line reads NOT SHOWN.

### Left in place

The pod `c4-dev` in the spike namespace, with `/work/c4` (two binaries, the two scripts, their run logs). Nothing else in the cluster was touched.

## Build log: C4 (control plane)

The control plane's half, built on 8 and 9 December: the kinds and plan-time checks, the sign-in controller, the sign-in key, protocol version 9 and what the session sends. It ran with fake nodes, the test provider and a lying stand-in, on loopback. No gateway and no agent ran against it, and nobody signed in through it.

### What was built

- **The kinds** (`internal/kinds/seed.go`, 19 kinds now). `identity_provider`, declared, root tenant only: `issuer`, `client_id`, `client_secret` (a secret's name), `client_secret_field` (default `value`), `ca`, `name_claim` (default `sub`), `signed_in_for` (default `12h`, 1 min to 30 days), `key_rotations` (default 0), and `secret_versions`, which admission records as it does for a domain. `provider_metadata`, a decision kind indexed by provider: the issuer, the three endpoints, `jwks_uri`, `token_auth`, `algs`, `scopes`, `pkce`, `jwks`, `jwks_sha256`, `checked_at`. `gateway` gains `sign_in_host` as its last field (field 5). Diagnoses: R0209 to R0212 on a route, R0601 to R0605 on an identity provider, R0701 and R0702 on a gateway.
- **Plan** (`internal/admission/signin.go`, hooks in `routes.go`, `secrets.go`, `evaluate.go`). Refused: an identity provider outside the root tenant (P0209); an issuer that is not an `https` URL with no query, fragment or user, a `ca` that is not PEM certificates, a client ID with a space or control character, `key_rotations` lowered (P0104); a client secret that names no secret, field or live version (P0501 to P0503); a second provider (R0605); a sign-in host that is not one label below a declared domain with `certificates: dns-challenge` (R0701), that a route already has (R0702), or that another gateway has (P0104); a route at a sign-in host (R0209); `who: signed-in` with no provider (R0210) or on a gateway with no sign-in host (R0211, which names `sign-in.<domain>` and the redirect URI); `who: members` (R0205, now "needs the tenant's member list"). Printed: D1's lines under a signed-in route, with the workloads that declare a call to the app; the redirect URI to register under a gateway and under the provider; where the client secret goes; "every sign-in ends" when the issuer or client ID changes; what a rotation does. `secret set` on the client secret lists `identity_provider home` among what moves, and `secret show` names it as the version's user. `secret destroy` of the recorded version is refused.
- **The controller,** `controller:sign-in` (`internal/controllers/signin.go`, `signin_fetch.go`), one pass every 2 s. It reads the issuer's `/.well-known/openid-configuration` and the key set when the object changes and then every 10 min. It records `provider_metadata` only when the content differs. A failure keeps the last decision, opens the diagnosis, and retries after 1 min, doubling to 1 h, and at once when the object changes. `NEXTGEN_SIGNIN_REFRESH`, honoured only with `NEXTGEN_TEST_HOOKS=1`, shortens the refresh and the first retry.
- **The provider's answers as untrusted input.** One origin: only the declared issuer's origin is ever asked, the key set must be on it, and no redirect is followed to any host. HTTPS, TLS 1.2 or later, the system's roots plus `ca`, no proxy. 10 s a request, 64 KiB of headers, 1 MiB a body, 64 keys, 64 KiB of kept keys. The description must name the declared issuer exactly (R0602) and offer the code flow, S256 when it lists challenge methods, one of D5's ten algorithms, and `client_secret_basic` or `client_secret_post` (R0603). `algs` recorded is the provider's list cut to D5's ten. Text the provider controls is cut to 200 bytes and quoted before it enters a diagnosis or the log.
- **The usable-key rule,** `derive.SignInKeys` (`internal/derive/signin_keys.go`): public only, RSA of 2048 to 4096 bits, P-256, P-384, P-521 or Ed25519, `use` absent or `sig`, an `alg` that fits the key and the recorded list. A key with any private or symmetric member is dropped. Kept keys are written out again from their parsed numbers, so `x5c`, `x5u` and anything else in a key never reaches a gateway. None kept is R0604. No JOSE library is in the control plane: the rule is in the standard library, so nothing rests on go-jose's handling of `alg`, `use` or a key set.
- **The sign-in key.** While a provider is declared, the controller keeps the secret `sign-in-key` in the root tenant at version `1 + key_rotations`, one new version a pass, 48 bytes from the system's random source. The controller is the secret's writer, so the owner's `secret set`, `reveal` and `destroy` on it are refused (P0401). **Rotation is `key_rotations` raised by one on the identity provider.** The session sends each gateway `HKDF-SHA384(key version, info "nextgen sign-in v1 gateway " + the gateway's identity)`, 32 bytes, for the latest version, and for the version before it while now is less than one `signed_in_for` after the latest was written. The key itself is never sent.
- **Protocol version 9** (`internal/nodeproto`), pinned `sha256:2b262293…ae891` on top of version 8 as it stood: `Assign.sign_ins[]` with the plan's `SignIn` and `SignInKey` as written, `Route.id`, and `CapabilitySignIn = 2`. `ProtocolMin` and `ProtocolMax` are both 9, as earlier versions did. B's volume flag is not in this pin: whoever lands second pins 9 over both.
- **What a node is sent** (`internal/session/signin.go`, `internal/view/signin.go`). A `SignIn` entry is built only for a gateway on that node with a sign-in host and at least one signed-in route, when one provider is declared, its recorded description is for the issuer it declares now, and its client secret has a recorded version. The client secret and the keys are read from the secret provider at send time, for that node only.
- **The capability gate.** A node whose Hello has `capability` below 2 is sent no route that is not `public`, and no `SignIn`. The fake node says 2; its hidden `--capability 1` plays an agent from before sign-in. The real agent still says 1.
- **A withheld route is visible in two places** (the coordinator's addition): a `not served` line in `nextgen node NAME`, naming the route, gateway and node; and diagnosis R0212 on the route, opened by `controller:sign-in` and ended when the node's agent supports sign-in or the route stops needing it. There is no route view to put a line in.
- **The fake node** prints one block per sign-in: names, the lifetime, key versions and byte counts. Its hidden `--test-sign-ins-out FILE`, refused without `NEXTGEN_TEST_HOOKS=1`, writes what it was sent to a file so the script can compare and search for it.
- **`scripts/sign-in-cp.sh`,** a script of its own: `stage2.sh` is 1,590 lines and B was editing it. `stage1.sh` now expects 19 kinds, and step 11 of `stage2.sh` expects R0210 for `signed-in` and the new R0205 text for `members`.
- **`verify/oidc-standin`,** a lying provider for the description and the key set. The test provider's 27 lies are all about ID tokens, so it cannot show a wrong issuer in the description, an oversized description or refused keys. It should gain those lies and this program should go.

### Shown: `scripts/sign-in-cp.sh`, every step passed

`NEXTGEN=… OIDC_STANDIN=… scripts/sign-in-cp.sh`, in the pod `c4cp-dev` (linux/amd64) and on the laptop (darwin), about 2 minutes.

1. Refusals before a provider: R0210, R0205, P0209, P0501, P0104 (plain HTTP issuer, a `ca` that is not PEM).
2. The provider declared against `nextgen debug oidc-provider`: its plan with `(default)` marks; the decision (`1 public signing keys … ES384, token endpoint auth basic, PKCE s256`); R0605 for a second one.
3. The sign-in key at version 1, written by `controller:sign-in`; the owner's `reveal` and `set` refused.
4. R0211 with its suggestion, R0701, R0702, R0209, two gateways with one sign-in host; the plans of the gateway and of the signed-in route.
5. Two fake nodes: `fake-a`, whose gateway serves the signed-in route, holds the client secret as set, one 32-byte key, endpoints on the issuer's origin and one public key; `fake-b`, with one public route, was sent `sign_ins: []`. A third, `fake-c`, with `--capability 1`: no signed-in route, no sign-in, the `not served` line and R0212.
6. `secret set` on the client secret: the plan names the identity provider; the node holds the new value.
7. A rotation: the plan's line; the node holds version 2 then version 1, and version 1 is the key it held before. `key_rotations` lowered is refused.
8. Diagnoses, each with the node still holding its sign-in: a wrong issuer in the description (R0602), a description over 1 MiB (R0601), keys that must not be used (R0604: symmetric, RSA 1024, one with its private part, one for HS256), only HS256 and `none` offered (R0603), a redirect (R0601), a key set on another host (R0603, and that host was never asked), nothing listening (R0601, retries at 3, 6 and 12 s). From a provider listing ES256, RS256, HS256 and `none`, the node is sent ES256 and RS256. An issuer never read: the diagnosis says 503 and the node's sign-in goes. Back at the first issuer: read at once, the diagnosis ends.
9. Both client secrets and both gateway keys, as text, as base64 at each alignment, and the keys as hex: in no file under the work directory and in no command's output.

Also: the tree with this slice built for darwin, linux/arm64 and linux/amd64, and `go vet` and `debug protocol --check` were clean, at the moment it was brought in.

### Not shown

- **Anything with a gateway, an agent or a browser.** The two halves have not met: the fields match by reading, below, and nothing more.
- **The sign-in key's own value was not searched for.** Nothing outside the control plane can read it. The keys derived from it were searched for.
- **The previous key dropped after one sign-in lifetime,** and two rotations in a row: there is no clock hook. It is one comparison in `session/signin.go`.
- **Two gateways holding different keys.** Only one gateway with a signed-in route had a node that supports sign-in. The gateway's identity is in the HKDF info; no run compared two.
- **The sign-in host's certificate.** No test bed ran, so `domain` was empty ("no certificate for its host yet"). The lookup reuses `view.NodeCertificates` and was not exercised with a certificate.
- **A client secret or key that cannot be read at send time,** a destroyed previous key version, a provider with `client_secret_field` other than `value`, `secret roll` or `--stage` on the client secret, the `secret destroy` refusal, a response slower than 10 s, oversized headers, a key set of over 64 keys or 64 KiB, R0212 ending.
- **A provider this project did not write.**
- **A store seeded before this build.** It has neither new kind, and `view.LoadKinds` needs both. What the server does on the home trial's store was not checked.

### The fields, against the gateway's half

Names and types are the plan's and match "The fields" above, read side by side. Every difference:

1. **The control plane is stricter about endpoints.** The gateway takes any `https` endpoint. The controller records only endpoints on the issuer's origin, so a provider that serves its token endpoint or keys from another host is refused with R0603. `end_session_endpoint` elsewhere is left out.
2. **The key rule is one rule now,** in `derive.SignInKeys`, with the gateway's limits (RSA to 4096 bits). It is also stricter in two ways the gateway accepts without harm: a key whose own `alg` is not in the recorded list is dropped, and members other than the public numbers are removed.
3. **`algs` is the intersection,** as the gateway expects. `scopes` is `openid profile email`, plus `groups` only when the provider lists it.
4. **No entry means 503 for people already signed in too.** The session leaves the entry out only when it cannot work: no provider, no recorded description for the declared issuer, no recorded client secret version, a client secret that cannot be read, or no sign-in key. A failed refresh keeps the last description, and the entry keeps going out. A previous key that cannot be read is left out alone.
5. **`domain` is filled when the sign-in host's certificate is held, else empty.** The entry is sent either way.
6. **`keys[].id`** is the secret's version number as text; at most two keys are sent.
7. **`token_addrs`** is the agent's. Nothing here fills it.

**What should move.** `internal/derive/signin.go` now exists with `SignInPrefix`, the three paths, the five header names, `SignInAlgs` and `GatewayKey`. The gateway's own copies of the paths and header names (`internal/agent/gateway/signin.go`) should come from it, and its key check can call `derive.SignInKeys` or use `derive.SignInRSAMinBits` and `SignInRSAMaxBits`. The agent raises its capability to `nodeproto.CapabilitySignIn` in the change that builds the join, not before.

### Where the plan was wrong, unsafe or unbuildable, and what was done

1. **Unsafe: sending a signed-in route to today's agent.** It serves every route it is sent and ignores `who`. The capability gate above.
2. **Unbuildable: rotation by `secret set`.** Only a secret's writer can set it, and the controller is the writer. Rotation is `key_rotations`.
3. **Wrong: the key is not recorded as `generated`.** `generate` makes 32 letters and digits. The controller writes 48 random bytes as 64 base64 characters, recorded as `set` by `controller:sign-in`.
4. **Not said: a diagnosis opened for an earlier issuer.** The same code stayed open with the old issuer's facts. A diagnosis opened for an earlier revision of the object is now replaced.
5. **Not said: what the owner reads a provider's diagnosis in.** There is no view for an identity provider, a gateway or a route. The decision's line in `nextgen decisions --target ID --kind diagnosis` carries the message and what the gateways do meanwhile.
6. **`go.mod` was not touched.** The plan gave the JOSE library to the node side, and the control plane does not use it.

### Limits

- **An identity provider and a gateway cannot be deleted,** as before this slice: delete exists for workloads, volumes, routes and domains.
- **Not refused at plan time,** each failing closed with 503: clearing or changing `sign_in_host` while signed-in routes use it (plan prints what stops), changing a tenant's default gateway, deleting the domain over a sign-in host.
- **Old versions of `sign-in-key` are never destroyed.**
- **R0212 costs one index read per route per 2 s pass,** in every tenant.

### Choices for the owner

- **Endpoints must be on the issuer's origin.** It keeps the control plane and the gateway talking to one declared host. It refuses providers that split hosts. A declared list of further origins on the kind would relax it.
- **`key_rotations` as the way to rotate.** A command (`nextgen sign-in rotate`) would read better and would need a way for a person to ask a controller for a write.
- **Refresh every 10 min; retries 1 min doubling to 1 h.** A provider that rotates its signing key and drops the old one at once fails sign-ins for up to 10 min.
- **A node with no session is not diagnosed.** R0212 opens only once the node's agent has said what it supports.
- **The fake node's `--test-sign-ins-out`** writes secrets to a file on purpose, behind the test-hook variable.

### What this means for the ADRs

- A decision kind can hold what an outside system said about itself (`provider_metadata`), not only what a controller decided about a declared object.
- A controller can be a secret's writer, and then no person can read or set that secret. The secrets ADR should say so, and say how a person asks for a rotation.
- The node protocol's `capability` is now a gate on what a node is sent, by number.

### Left in place

The pod `c4cp-dev` in the spike namespace, with `/work/c4cp` (the tree as built, two binaries, the run logs). Nothing else in the cluster was touched.

## Build log: C4 (the join)

The two halves joined, on 9 December: the agent passes protocol 9's sign-in entries to the gateway, the node's rule lets the gateway's user reach the provider's token endpoint, and the agent says it enforces sign-in. It ran end to end on the laptop's test VM (arm64, runsc) through the installed server, agent and gateway, with the test bed's authority and DNS and the test provider on the node's loopback. Nothing ran in a browser.

### What was built

- **The join** (`internal/agent/agent/gateway.go`). A route with `who: public` goes under the gateway's `routes`; one with `who: signed-in` goes under `signed_in_routes` with its identity; any other `who` is left out with a log line, never served as public. `Assign.sign_ins` is kept in memory, never logged, and passed on for the gateways this node serves, without `domain` and with `token_addrs`.
- **The token endpoint's addresses.** The agent resolves each token endpoint's host at an assignment (only hosts it has no address for, 3 s at most) and every 30 s. A failed lookup keeps the addresses held and logs a line. A host that is an address is used as it is. At most 16 addresses.
- **The pair check before feeding.** A certificate whose key does not fit it is not given to the gateway. It is logged, and the last good pair for that domain, held in the agent's memory, is fed in its place.
- **The node's rule** (`internal/agent/netns/rules.go`): `GatewayOut.Provider`, sets `provider4` and `provider6` (address and port), and two accept lines for the gateway's user before its drop, in a block of their own. Nothing wider: the token endpoint's addresses on its one port. The gateway never fetches the provider's keys, so no key endpoint is opened.
- **The capability** (`internal/agent/agent/agent.go`, one line): the Hello says `nodeproto.CapabilitySignIn`.
- **The test provider's lies about itself** (`cmd/nextgen/debug_oidc.go`): `desc-issuer`, `desc-big`, `desc-hs-only`, `desc-mixed`, `desc-redirect`, `desc-keys-elsewhere`, `keys-weak`. 34 lies now.
- **`scripts/home-sign-in.sh`, `MODE=node`.** It installs as `scripts/home1.sh` does, declares a domain, a sign-in host, the identity provider (its `ca` is the test provider's root) and five busybox workloads: `web` and `other` behind signed-in routes, `pub` behind a public one, `caller` with a declared call to `web`, `stranger` with none. Each app answers with the request it received, byte for byte. It removes the installation at the end, pass or fail. `MODE=hook` is unchanged but for two checks.

### The differences between the halves, settled

1. **Endpoints off the issuer's origin: the stricter rule holds in both.** The gateway now refuses an entry whose authorization or token endpoint is not on the issuer's origin (503 on its signed-in routes), and leaves out an `end_session_endpoint` elsewhere. No reason was found to keep the looser rule: the browser and the client secret go to the one host the owner declared.
2. **Keys: one rule, held in two places.** The gateway now drops a key whose own `alg` is not in the entry's list, and an RSA key over 4096 bits. It does not call `derive.SignInKeys`, and it does not import `internal/derive` for the paths and header names either: the agent's import rule (`importcheck` in `scripts/stage4.sh`) allows `internal/agent/...` only `agent`, `nodeproto`, `timing`, `ident` and `rev`. Instead `cmd/nextgen/gateway.go` compares the gateway's four paths, five header names and two RSA limits with `internal/derive`'s at compile time, and `nextgen gateway` refuses to start if the two algorithm lists differ. A drift does not build.
3. **At most two keys, with version numbers as ids:** the gateway accepts 1 to 8 keys with ids of letters and digits. That holds what the control plane sends, and was left.
4. **`domain`:** the join does not read it. The entry is passed either way. Until the certificate comes, the handshake at the sign-in host fails and nothing else does.
5. **An entry left out is 503 for people already signed in:** the agent replaces its entries at every assignment and keeps none from before. A restarted agent sends the gateway nothing until its first assignment, so a restart is not such a gap (shown).

### Shown: `MODE=node scripts/home-sign-in.sh`, 94 PASS, 0 FAIL, 137 s

`OLD_NEXTGEN` was built from the commit before the join (`1546589`), `NEXTGEN` from the tree as landed (`4e723c0` with this script). Both carry protocol 9 as pinned at `sha256:9464…6832`, so no run mixed two pins. The pin has moved since, for a field unrelated to sign-in; nothing was run on that state. By section:

1. **The capability gate (6).** With the old binary installed: `nextgen node` says both signed-in routes are not sent and not served, the route has R0212, its host answers 404, the public route answers. The binary replaced by the new one: the route answers 401, R0212 ends, nothing is listed as not served, the agent logs where the token endpoint is and the gateway loads one sign-in.
2. **A sign-in (10).** 401 for a plain request and an upgrade; 302 with D4's parameters; the callback, the ticket, the cookie with its exact attributes; the five headers at the app. **The app saw the request come from the node's own address on the instances' network; the client's address is in `X-Forwarded-For`.**
3. **Forged headers (4).** The 27 spellings, on the signed-in route and the public one, over both protocols.
4. **The second host and the public route (5).** Its own cookie by hand-over with one more code; each cookie refused on the other host; the public route untouched.
5. **Replays, redirects, plain HTTP, tampering (12).**
6. **The lying provider (23).** All 22 ID-token and token-endpoint lies, and the provider's error.
7. **The node's rules (6).** `stranger` cannot reach the app's address. **`caller`, which declares a call to `web`, reaches it without the gateway and sends `X-Nextgen-User: forged-by-caller`; the app receives it. Sign-in does not cover a declared caller: the app cannot tell it from the gateway.** The route's plan names `caller` for this reason. The gateway's user reaches the token endpoint; its attempts at the control plane on the same loopback address, the test authority and an address outside the node are dropped, and the rule's counter rises. The sets held `127.0.0.1 . 19443` and `::1 . 19443`.
8. **Restarts (6).** The agent killed with `kill -9` between the start and the callback: the sign-in completes, and for 10 s across the new agent's start a signed-in person is never refused. The gateway restarted between the provider and the callback: the sign-in completes at the new process, and earlier cookies open on both hosts. The server restarted: no refusal for 10 s, and a new sign-in works.
9. **Sign-out (2).**
10. **Rotation (6),** with `signed_in_for: 1m`, the shortest the kind allows. `key_rotations` raised by one: the gateway holds two keys, earlier cookies open, a new one is sealed under key 2. 55 s later the control plane sends key 2 alone. **A 12-hour cookie made before `signed_in_for` was lowered stops opening then too:** the earlier key is kept for one lifetime as declared at that moment, not for the longest cookie still out.
11. **The provider goes away (4).** Before the code is redeemed: a plain 502 page, no cookie, reason `exchange (connect)`. People signed in stay in. R0601 opens on the identity provider. A new page load is still sent to the provider's address: the gateway does not probe it.
12. **Cookies and secrets (9).** The client secret (as text, as base64, and as the token request sends it), a code, a state, a ticket and two cookie values are in none of: the three units' journals, `/var/lib/nextgen` (the store and the agent's state), `/etc/nextgen`, `/run/nextgen`, any process's environment or command line. No file in the agent's state names a client secret or a key. The machine is left with no installation, device, rule table or process.

`MODE=hook` in the pod, with the same gateway: 149 PASS, 0 FAIL, twice.

### Not shown

- **The gateway's keys and the sign-in key were not searched for.** The script cannot read them to compare.
- **R0601 within a minute rests on a test hook:** the server ran with `NEXTGEN_SIGNIN_REFRESH=5s`. At the default it takes up to 10 min.
- **Built and never run:** a certificate pair that does not fit (the control plane cannot be made to send one); a token endpoint's host that stops resolving or moves; a route with a `who` the agent does not know.
- **The gate replaced the whole binary,** server and gateway too, not the agent alone. An old gateway under a new agent was shown only with a file (the gateway's build log).
- **An address outside the node trying the app. Two gateways, or two nodes. A WebSocket on the node** (shown in the pod). **A provider this project did not write.**
- **The provider's seven new lies against the controller.** Each answer was read once with curl. `scripts/sign-in-cp.sh` still uses the stand-in.

### For the owner, with a browser

Each needs the home provider and two signed-in routes, `a.<domain>` and `b.<domain>`. None was run.

1. **The chain as a browser runs it.** In a private window open `https://a.<domain>/some/path?q=1`. Sign in at the provider. Expect to land on the same path, with the address bar never left on the sign-in host. Press Back twice: expect the provider's page or a 400 "already used" page, never a second sign-in.
2. **No second prompt.** In the same window open `https://b.<domain>/`. Expect the app with no password asked.
3. **`HttpOnly`.** On `a`, in the console: `document.cookie`. Expect no `__Host-nextgen-sign-in`.
4. **`__Host-` against a sibling (threat 3).** On `b`, in the console: `document.cookie = "__Host-nextgen-sign-in=x; Domain=<domain>; Path=/; Secure"`. Expect the browser to store nothing (Application, Cookies). Reload `a`: still signed in as yourself.
5. **`SameSite=Lax`.** From a page on another site (a local HTML file will do), submit a form with `method=post` to `https://a.<domain>/`, and run `fetch("https://a.<domain>/", {credentials: "include"})`. Expect 401 for both. Follow a plain link from that page: expect the app.
6. **Sign-out from elsewhere.** From that other page, follow a link to `https://a.<domain>/.nextgen/sign-out`. Expect 403 and to stay signed in. Open the same address from `a`'s own page: expect "signed out", and `b` still signed in.
7. **A service worker cannot see a code (D3, threat 4).** With the developer tools open on `a`, sign in again. Expect the request that carries `code=` to go to the sign-in host only, and no service worker listed for that host.
8. **Two tabs.** Signed out, open `a` in two tabs at once and sign in. Expect both to end signed in, the second perhaps at `/`.
9. **A WebSocket.** With `signed_in_for: 1m`, open a page of an app that holds a WebSocket. Expect it to close within a minute and the next page load to sign in again.
10. **Plain HTTP.** Type `http://a.<domain>/`. Expect HTTPS, and no request over HTTP the second time.
11. **The provider itself.** Check that the email header appears (`email_verified` must be JSON `true`) and what the groups header holds.

### The stand-in

`verify/oidc-standin` can go when `scripts/sign-in-cp.sh` step 8 sets the test provider's lies instead of the mode file: `wrong-issuer` is `desc-issuer`, `big` is `desc-big`, `hs-only` is `desc-hs-only`, `redirect` is `desc-redirect`, `other-origin` is `desc-keys-elsewhere`, `weak-keys` is `keys-weak`, and the stand-in's ordinary answer (four algorithms listed, an `x5u` member) is `desc-mixed`. Two expectations change: the test provider signs with ES384 on P-384, so the node is sent ES384 and RS256, and it offers both client authentication methods. The script and the stand-in are their owner's to change and remove.

### Choices for the owner

- **A token endpoint on a private or loopback address is allowed.** The home provider may sit on the LAN or on the node. `netns.Public` was not used to refuse one. What a wrong DNS answer can do is bounded by TLS: the certificate must verify for the host name before the client secret is sent.
- **The earlier key lives one lifetime as declared at the rotation** (10 above). Lowering `signed_in_for` and then rotating ends long cookies early. It fails closed; plan does not say so.
- **The shared names are compared, not imported** (2 above). Letting the gateway import `internal/derive` would need the import rule in `scripts/stage4.sh` changed.
- **A bad certificate pair is still only a log line.** `nodeproto.Report` has no field for it.

### Left in place

On the test VM: one work directory of a failed first run, `/var/tmp/home-sign-in.jX9NA3`, with a test client secret and logs. A safety check refused its removal by the agent, so a person removes it. `/run/nextgen/secrets`, an empty directory from before this work, was left. The pod `c4-dev` is as before, with the newer binary, script and run logs.

## Build log: fixes from the second independent check (control plane)

Defects 1, 2, 3, 7 and 8 of `reports/level2-verification.md`, and the owner's decisions on its design questions, built on 9 December. Each fix has a step in `scripts/sign-in-cp.sh`.

### A. The control plane's own secrets are a class of their own (defects 1, 2, 3)

- **The class** (`internal/view/ownsecrets.go`). A secret is the control plane's own when a controller made it: the secret's writer is that controller, which its record already says, and no one else can become its writer. In the root tenant the names `sign-in-key`, `tls-*`, `acme-account` and `acme-account-*` are reserved for their controller whether or not the secret exists yet (`derive.ReservedSecret`). No field was added to the secret kind: a new value for a version's `how` is refused by the kind's own enum, and the writer already carries the fact, also in stores written before this fix.
- **Nothing names one** (`internal/admission/secrets.go`, P0507). A workload, a domain's credential and an identity provider's client secret that name one are refused at plan time: "secret sign-in-key is the control plane's own, of controller:sign-in: nothing may be given it, and no object may name it".
- **Nobody else writes or reads one.** `set`, `--stage`, `generate`, `roll`, `destroy` and `reveal` by a person or an agent are refused with P0507, on a secret a controller made and on a reserved name that holds nothing yet.
- **The node send path** (`internal/session/serve.go`, `signin.go`). Before a workload's secret is read for a node, the session checks the class again from the store. One of the control plane's own is not read; the delivery carries an error, and the node does not start the instance. On a real node the agent turns that error into the instance's start failure, which is the workload's diagnosis. No new workload diagnosis was built: `internal/controllers/instances.go` is another implementer's.
- **A controller does not adopt a secret it did not make.** `secrets.Service` refuses to read a secret under a reserved name whose writer is not that controller, for every caller: the sign-in controller, the certificates controller and the session. `controller:sign-in` opens R0606 on the identity provider, which names the writer and the versions and gives the command: `nextgen secret destroy sign-in-key --version N --tenant root`. That one command is allowed to the secret's own writer. Once every version in it is destroyed, the controller becomes the secret's writer (`admission.adopts`) and writes its own key in the next version.
- **Rotation cannot wait on a reference.** A new version of one of the control plane's own secrets moves no object: the code that moved, or refused for, a workload that runs it is skipped for the class.
- **`secret show` and `list`** print `made by controller:sign-in: the control plane's own…`, or `not made by controller:sign-in, which this name is reserved for: it is not used`.

### B. The sign-in host is reserved

Already built in the first half, and unchanged: a route in any tenant at a gateway's `sign_in_host` is R0209, and a `sign_in_host` that a route in any tenant holds is R0702. Step 4 shows both across tenants. Which tenant may claim which host under a domain was not built.

### C. Where the control plane connects (defect 7)

- `providerDial` (`internal/controllers/signin_fetch.go`) resolves the issuer's host once, checks every address, and connects to a checked address, so a second lookup cannot give another. Refused: loopback, link-local, multicast, unspecified, and the reserved and documentation ranges (`0.0.0.0/8`, `192.0.0.0/24`, `192.0.2.0/24`, `198.18.0.0/15`, `198.51.100.0/24`, `203.0.113.0/24`, `240.0.0.0/4`, `2001:db8::/32`, `100::/64`, `2001:2::/48`). Private addresses and `100.64.0.0/10` are allowed.
- `NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1`, honoured only with `NEXTGEN_TEST_HOOKS=1`, allows loopback for the test provider.
- The diagnosis is coarse. Anything before an answer reads "the provider could not be reached over verified TLS; the control plane's log says why". A redirect's target is no longer in it. The detail is in the control plane's log only. A refused address is said as such, with the class and never a port's state.
- Not done: plan does not refuse an issuer written as a refused address; the controller's diagnosis does, seconds later.

### D. Where a secret is delivered (defect 8)

Admission calls the one rule in `internal/nodeproto/secretrule.go`, which the node applies again: `CheckSecretPath`, `CheckSecretVariable`, and `CheckSecretDeliveries` on the set as the node will be sent it. Files land below `/run/secrets/` only; no exception was needed, since every example and script delivers there. Admission's own copy of the variable rule is gone.

### E. Small

- `key_rotations` starts at 0 and rises by one a change (P0104 otherwise), so the controller writes one key for each change a person makes.
- The plan of a change to `signed_in_for` says that sign-ins already made keep their lifetime, and that after lowering it a rotation ends older sign-ins early, by how much.

### Shown: `scripts/sign-in-cp.sh`

- Step 3: nine commands on `sign-in-key`, `tls-anything`, `tls-d` and `acme-account` as the owner, each P0507, and the key still at v1; a root workload naming `sign-in-key`, `tls-d`, `tls-not-made-yet` or `acme-account`, a domain credential and a client secret naming the key, each P0507.
- Step 6: `/etc/passwd`, a whole secret at `/etc`, one path inside another, `LD_PRELOAD` and `PATH`, each P0504; `/run/secrets/appkey` and `APP_KEY` accepted.
- Step 7: `key_rotations` 1 to 500 refused; the plan of `signed_in_for` 12h to 1h.
- Step 8: the diagnosis of a provider that is down holds no connection result.
- Step 9, a second control plane, with a test hook (`NEXTGEN_TEST_SKIP_OWN_SECRET_CHECK=1`, only with `NEXTGEN_TEST_HOOKS=1`) that lets plan accept what a store from before these rules may hold. The owner's own `sign-in-key`: R0606, not used, a new version of it refused, its version destroyed, then the control plane's own key at v2. A root workload naming the key: its node logs `not sent: secret sign-in-key is the control plane's own`, and no value. With that workload still declared, a rotation reaches v3. Without the loopback hook, the issuer on loopback is never connected to.
- Step 10: the key the owner chose is searched for with the rest. None is found.

### Not shown

- The certificates controller meeting a `tls-*` secret it did not make: the read is refused by the same code, and what diagnosis it then opens on the domain was not run. A person's `tls-*` or `acme-account` being taken over.
- A real node: the start failure and the workload's diagnosis for a delivery that carries the error.
- Link-local, multicast and reserved addresses: one function, run only for loopback. A name that resolves to several addresses.
- R0606 ending: it ends with the next passed check of the provider, up to 10 minutes later.
- An agent's commands on the class (only the owner's were run).

### Choices and limits

- **The class is told by the writer's actor name starting `controller:`.** A person so named would have their secrets treated as the control plane's own, which fails closed.
- **A person's secret under a reserved name can still be revealed by its writer,** until they destroy it: it is their own value.
- **Two test hooks were added,** both behind `NEXTGEN_TEST_HOOKS=1`. One relaxes plan's check; neither relaxes the session's or the controllers'.
- **A fresh cluster declares `key_rotations: 0`.** A file carried over from another cluster with a higher count is refused, and says so.

### What this means for the ADRs

- The secrets ADR needs the class: who makes such a secret, that its names are reserved in the root tenant, that nothing may name it, and how a name taken earlier is cleared.
- The node protocol ADR can say that the session re-checks a delivery's class at send time, and the node re-checks its path and variable.

## Build log: fixes from the second independent check (gateway)

Defects 4, 6 and 10 of `reports/level2-verification.md`, built on 9 December. D4's callback steps and D4's WebSocket paragraph above are rewritten to match. Two earlier lines no longer hold: deviation 3 of the gateway's log ("a full used-state list") and the first choice of the join's log ("a token endpoint on a private or loopback address is allowed").

### Defect 4: a flood filled the list of used states

- **The root fix** (`internal/agent/gateway/signin.go`). A state enters the list only after the provider has redeemed a code for it. The callback now runs: the state opens; it is not in the list; its route is still served; no `error`; one code; the bounds below; the exchange; the state is recorded; the ID token is checked. A state costs a stranger one page load. A redeemed code cannot be made by a stranger. So a stranger cannot add an entry.
- **Why it is sound.** A replay needs a code the provider accepts. Before the exchange there is none, so there is nothing to protect. After it the state is recorded, whatever the ID token then holds. Of two callbacks that pass the exchange with one state, the second is refused at the record.
- **What a state no longer does.** A callback with no code, with the provider's `error`, or with a code the provider refuses leaves its state usable until it expires (10 minutes). That is the browser's own state. The start cookie and PKCE still bind it to that browser.
- **The token endpoint is not the new amplifier** (`limit.go`). A state and a made-up code make the gateway call the provider, so two bounds stand before every call. One source, an IPv4 address or an IPv6 /64: 30 calls, then one a second. All sources: 60 calls, then 20 a second. And 16 in flight, as before. The gateway keeps 8,192 sources; past that, new sources share one bound.
- **What a person sees at a bound.** `429` "too many sign-ins from your network address just now", or `503` "sign-in is busy", each with `Retry-After: 5` and "nothing was used up: reload this page in a few seconds". The state is not recorded and the code is not sent, so the reload signs them in.
- **The list cannot fill.** At most 60 + 20 × 600 = 12,060 exchanges fit in a state's 10 minutes, and the list holds 65,536. The "full" refusal stays in the code and is not reachable through the callback.
- **The log.** A refusal at a bound is one line when they begin, then one a minute with a count.
- Limits. Everyone behind one address shares its bound: 30 sign-ins at once, then 60 a minute. A proxy in front of the gateway would make every person one source. A flood from many addresses holds new sign-ins up for as long as it lasts, and the provider then gets at most 20 calls a second from this gateway. An IPv6 /48 is 65,536 sources. A slow provider holds each call up to 10 s, so a few sources can hold the 16 places.

### Defect 6: an upgrade was carried unread

- **One upgrade is carried, a WebSocket** (`proxy.go`, `notCarried`), on every route, public ones too. Refused with a plain `400` before anything reaches the app: `Upgrade` with any other token or a list of tokens, `HTTP2-Settings` in any spelling the strip folds, `CONNECT`, and a WebSocket handshake that is not a GET over HTTP/1.1 with version 13 and one 16-byte key.
- **The app's answer is checked too.** A `101` is passed on only when it carries the `Sec-WebSocket-Accept` for that request's key. Any other `101` is `502`. An app cannot be talked into another protocol by a header the gateway let through.
- **The handshake is a request like any other.** The strip and the identity headers apply to it: the app received the gateway's `X-Nextgen-User` and neither of two forged spellings.
- **Kept:** the closing of a removed route's connections (`route.done`, from `1546589`) and the closing at the sign-in's expiry. Neither was changed, and the expiry check still passes with a real handshake.
- Limits. After the `101` the gateway passes bytes it does not read. An app that answers a WebSocket handshake and then reads those bytes as HTTP requests is not covered, and cannot be from here. A WebSocket over HTTP/2 is refused. An app that used another upgrade stops working: none is known.

### Defect 10: a lookup's answer went into the allow set unread

- **The filter** (`internal/agent/agent/gateway.go`, `tokenAddrRefused`, `tokenAddrs`). Each address a lookup gives for the token endpoint's host, and an issuer written as an address, is checked before it enters the node's sets or the gateway's snapshot. Allowed: public addresses; private ones (10/8, 172.16/12, 192.168/16, 100.64/10, IPv6 unique local), because a home provider sits there. Never: unspecified, loopback, link-local, multicast, the other ranges of `netns.NotPublic`, the IPv6 documentation range, anything in IPv6 outside 2000::/3 and fc00::/7, and the node's own addresses.
- **The node's own addresses** come from the interfaces (`net.InterfaceAddrs`), IPv4 and IPv6. `netns.OwnIPv4` lists IPv4 only.
- **A provider on the same node.** Three cases. Behind this node's gateway as a route: its host resolves to the gateway's address, which is the node's own and one a gateway this node serves, and that one own address is allowed. On loopback: refused. On another of the node's addresses (a bridge, an overlay): refused. The brief's "unless the owner's own DNS says so" is not built: the agent cannot tell whose DNS answered, so the rule goes by address alone.
- **The test set-up** is the second case. `NEXTGEN_TEST_HOOKS=1` in the agent's environment allows loopback and nothing else. `scripts/home-sign-in.sh` first shows the refusal by an agent as installed, then sets the hook.
- **When every address is refused** the host has none: the sets are empty, the gateway's load line says `0 token endpoint addresses`, a new sign-in fails at the exchange with `502`, and sign-ins already made keep working. The agent logs each address and its reason once per change. It is a log line, not a diagnosis on the provider: the node's report has no field for it.

### Shown

- **`MODE=hook`, in the pod: 164 PASS, 0 FAIL, 41 s** (149 before; section 14 is new, 15 checks).
  - A real state with no code (`400`), then with a made-up code (`502`, one call): nothing used up. The real code then works once (`303`) and never twice (`400`).
  - 3,000 states harvested and spent with no code: `400` each, no call to the provider, and a sign-in completes.
  - One address, 400 made-up codes: 30 calls to the provider, 322 × `429`, 48 × `503`. A person at another address signs in meanwhile. A person behind that address gets `429` with the page, and the same address reloaded 3 s later signs them in.
  - 40 addresses, 30 made-up codes each: 64 calls, 1,136 × `503`. A sign-in completes 4 s after. People already signed in were never held up.
  - `h2c` with `HTTP2-Settings`: `400` on a signed-in route with a cookie and on a public route, nothing at the apps. Six more header forms, a handshake with no key, and `CONNECT`: refused.
  - A WebSocket: `101` with the right accept value, bytes both ways, the gateway's headers at the app. An app's `101` without the accept value: `502`.
- **The verifier's script** `verify/attack/level2-signin-dos.sh`, in the pod, with its 65,536 states: `HELD: a sign-in still completes after the flood`, 0 "full" lines, 14 s. It must run as a user other than root, because the gateway refuses root.
- **`MODE=node`, on the test VM: 92 PASS, 0 FAIL, 1 not shown, 134 s.** New there: the loopback refusal and the hook (2), `h2c` refused on both routes (1), a state not used up by a callback with no code (1). OLD_NEXTGEN was not set, so the capability gate of the join's run was not repeated (1 not shown). The server and the agent were one binary, built from the shared tree at `95973ca` plus its uncommitted changes, protocol pin `sha256:7fa0c5f3…79ae28`.
- **The address filter's table:** 38 addresses, each allowed or refused as listed above, run once in the pod as a throwaway test and not kept.
- The first node run failed 25 checks through the script's own fault: after the agent's restart it did not wait for the gateway to load the addresses. The gateway's load line now gives the count and the script waits for it.
- The node script now sets `NEXTGEN_SIGNIN_ALLOW_LOOPBACK=1` for the server beside `NEXTGEN_TEST_HOOKS=1`, which the control plane needs for an issuer on loopback.

### Not shown

- The floods on a node, and from real separate machines: every source in the pod was a loopback address.
- The table of 8,192 sources filling, and a slow provider holding the 16 places.
- An own address that a gateway serves being allowed, and another own address being refused, on a node: the table covers both, no node check does.
- A real WebSocket client and frames: the echo app answers the handshake and echoes bytes.
- Anything with a browser.

### The stand-in stays

The test provider's seven lies about its description and key set have still not been run against the controller. `scripts/sign-in-cp.sh` was left alone, so `verify/oidc-standin` stays for now.

### What this means for the ADRs

Nothing in `design.md` or the ADRs names the used list, the bounds or the address filter. One line belongs in the sign-in decision when it is written up: the gateway carries one upgrade, a WebSocket.
