package gateway

// Sign-in at the gateway (plans/c4-sign-in.md, D3 to D7): what a request to a signed-in
// route's host meets before it reaches the app, and the one path the sign-in host serves.
//
// R is a route's host, S the gateway's sign-in host, P the provider.
//
//  1. A page load at R with no valid sign-in cookie gets a start cookie on R and a 302 to P,
//     with a sealed state. Anything that is not a page load gets 401 and is never redirected.
//  2. P sends the browser to the callback on S. The gateway opens the state, refuses one it
//     has seen, redeems the code, checks the ID token, and answers 303 to R with a ticket
//     that lasts a minute and opens only on that route.
//  3. The done path on R opens the ticket, checks that this browser holds the start cookie
//     the sign-in began with, sets the sign-in cookie, and answers 303 to the path the person
//     first asked for.
//  4. Later requests carry the cookie. The gateway opens it and proxies, with the headers of
//     D7 set after everything the client sent under those names is removed.
//
// No address in the flow comes from the request: the return path is in the sealed start
// cookie, the route's host in the sealed state, the provider's endpoints in the snapshot.
// Nothing is kept between requests but the list of states already used.

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"time"
)

// The reserved path and the names the app sees. internal/derive/signin.go holds the same
// values for the plan's lines. The agent's import rule keeps this package from importing that
// one, so cmd/nextgen/gateway.go compares the two and does not compile if they differ.
const (
	SignInPrefix       = "/.nextgen/"
	SignInCallbackPath = "/.nextgen/sign-in/callback"
	SignInDonePath     = "/.nextgen/sign-in/done"
	SignOutPath        = "/.nextgen/sign-out"

	HeaderUser    = "X-Nextgen-User"
	HeaderSubject = "X-Nextgen-Subject"
	HeaderIssuer  = "X-Nextgen-Issuer"
	HeaderEmail   = "X-Nextgen-Email"
	HeaderGroups  = "X-Nextgen-Groups"

	// CookiePrefix starts the name of every cookie the gateway owns. A cookie under it never
	// reaches an app, and an app's Set-Cookie under it never reaches a browser.
	CookiePrefix    = "__Host-nextgen-"
	SignInCookie    = "__Host-nextgen-sign-in"
	SignInStartName = "__Host-nextgen-sign-in-start"
)

const (
	startFor      = 10 * time.Minute // a start cookie and a state
	ticketFor     = 60 * time.Second
	maxReturn     = 2048 // bytes of return path kept
	usedMax       = 65536
	cookieTries   = 4  // cookies of one name opened per request
	ticketReserve = 64 // the cookie holds what the ticket holds and a little more
)

// The plain texts that are sealed. Each carries its expiry in Unix seconds.

type stateBox struct {
	Route    string `json:"r"` // the route's identity
	Host     string `json:"h"` // R
	RIDHash  string `json:"b"` // SHA-256 of the start cookie's rid
	Verifier string `json:"v"` // PKCE
	Nonce    string `json:"n"`
	Exp      int64  `json:"e"`
}

type startBox struct {
	RID    string `json:"b"`
	Return string `json:"p"` // the path and query to come back to
	Exp    int64  `json:"e"`
}

type ticketBox struct {
	Route   string `json:"r"`
	RIDHash string `json:"b"`
	Who     person `json:"w"`
	SignIn  string `json:"s,omitempty"` // a built-in sign-in's identity (builtin.go)
	Exp     int64  `json:"e"`
}

type cookieBox struct {
	Route  string `json:"r"`
	Who    person `json:"w"`
	SignIn string `json:"s,omitempty"` // a built-in sign-in's identity: the cookie opens only while the snapshot holds it
	Iat    int64  `json:"i"`
	Exp    int64  `json:"e"`
}

func (b *stateBox) expiry() int64  { return b.Exp }
func (b *startBox) expiry() int64  { return b.Exp }
func (b *ticketBox) expiry() int64 { return b.Exp }
func (b *cookieBox) expiry() int64 { return b.Exp }

// routeSeals are one signed-in route's three sealers, keyed by the route's identity.
type routeSeals struct {
	start, ticket, cookie *sealer
}

func newRouteSeals(keys []gatewayKey, id string) (*routeSeals, error) {
	var rs routeSeals
	var err error
	if rs.start, err = newSealer(keys, "start", id); err != nil {
		return nil, err
	}
	if rs.ticket, err = newSealer(keys, "ticket", id); err != nil {
		return nil, err
	}
	if rs.cookie, err = newSealer(keys, "cookie", id); err != nil {
		return nil, err
	}
	return &rs, nil
}

// The additional data of each use (D6).
// A built-in sign-in's parts start with a word no provider's issuer can be, so a value sealed in
// one mode opens in neither the other mode nor at another sign-in host.
func (si *signIn) stateParts() []string {
	if si.builtIn {
		return []string{"built-in", si.host}
	}
	return []string{si.issuer, si.clientID}
}
func (rt *route) hostParts() []string { return []string{rt.host} }
func (rt *route) cookieParts() []string {
	if rt.si.builtIn {
		return []string{rt.host, "built-in", rt.si.host}
	}
	return []string{rt.host, rt.si.issuer, rt.si.clientID}
}

// usedStates remembers each state the provider has redeemed a code for, until that state
// expires, so a callback address works once. A state enters the list only then: before the
// provider has accepted a code for it, a state is something anyone can get by loading a page,
// and a list of those can be filled by a stranger. After, it cost a code the provider
// accepted, which a stranger cannot make. The callback looks a state up (has) before it calls
// the provider, and records it (add) after. A gateway restart empties the list; the provider's
// own refusal of a used code is what remains then.
type usedStates struct {
	mu    sync.Mutex
	m     map[[32]byte]int64 // expiry, Unix seconds
	swept int64
}

// has says whether a state is in the list and unexpired.
func (u *usedStates) has(key [32]byte, now int64) bool {
	u.mu.Lock()
	defer u.mu.Unlock()
	e, there := u.m[key]
	return there && e > now
}

// add records a state. ok is false when it was there already; full is true when the list
// holds usedMax unexpired states, and then nothing is recorded and the callback is refused.
// The bound on exchanges (limit.go) keeps the list from ever holding that many.
func (u *usedStates) add(key [32]byte, exp int64, now int64) (ok, full bool) {
	u.mu.Lock()
	defer u.mu.Unlock()
	if u.m == nil {
		u.m = map[[32]byte]int64{}
	}
	if e, there := u.m[key]; there && e > now {
		return false, false
	}
	if len(u.m) >= usedMax || now-u.swept >= 60 {
		for k, e := range u.m {
			if e <= now {
				delete(u.m, k)
			}
		}
		u.swept = now
	}
	if len(u.m) >= usedMax {
		return false, true
	}
	u.m[key] = exp
	return true, false
}

// own sets the headers every answer the gateway makes itself in this flow carries.
func own(w http.ResponseWriter) {
	h := w.Header()
	h.Set("Cache-Control", "no-store")
	h.Set("Referrer-Policy", "no-referrer")
	h.Set("X-Content-Type-Options", "nosniff")
	h.Set("Strict-Transport-Security", "max-age=31536000")
}

// say answers with a plain-text page.
func say(w http.ResponseWriter, code int, lines ...string) {
	own(w)
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.WriteHeader(code)
	fmt.Fprintln(w, strings.Join(lines, "\n"))
}

// redirect answers with a redirect and no body. to is always built by the gateway.
func redirect(w http.ResponseWriter, code int, to string) {
	own(w)
	w.Header().Set("Location", to)
	w.WriteHeader(code)
}

// setCookie sets one of the gateway's cookies with the attributes of D6; maxAge 0 clears it.
// Domain is never set, so the cookie is host-only, and the __Host- prefix makes a browser
// hold the gateway to that.
func setCookie(w http.ResponseWriter, name, value string, maxAge int) {
	if maxAge <= 0 {
		value, maxAge = "", -1 // Max-Age=0
	}
	http.SetCookie(w, &http.Cookie{Name: name, Value: value, Path: "/", Secure: true, HttpOnly: true,
		SameSite: http.SameSiteLaxMode, MaxAge: maxAge})
}

// refusal logs one line, the route or host and a reason from the fixed list, and answers.
// The page names nothing the request carried.
func (g *gw) refusal(w http.ResponseWriter, code int, where, reason, note string, lines ...string) {
	if note != "" {
		g.logf("sign-in refused: %s: %s (%s)", where, reason, note)
	} else {
		g.logf("sign-in refused: %s: %s", where, reason)
	}
	say(w, code, lines...)
}

// busy answers a callback that a bound on exchanges refused. A flood is what makes these, so
// the log gets one line when the refusals begin and then one a minute with their count.
func (g *gw) busy(w http.ResponseWriter, code int, where, bound string, lines ...string) {
	g.busyMu.Lock()
	g.busyN++
	if now := time.Now(); now.Sub(g.busyAt) >= time.Minute {
		g.logf("sign-in refused: %s: busy (%s; %d such refusals since the last line like this)", where, bound, g.busyN)
		g.busyAt, g.busyN = now, 0
	}
	g.busyMu.Unlock()
	say(w, code, lines...)
}

func randText(n int) string {
	b := make([]byte, n)
	rand.Read(b) // never returns an error since Go 1.24
	return base64.RawURLEncoding.EncodeToString(b)
}

func hashText(s string) string {
	h := sha256.Sum256([]byte(s))
	return base64.RawURLEncoding.EncodeToString(h[:])
}

// pageLoad says whether a request is a browser loading a page: a GET whose Sec-Fetch-Mode is
// navigate, or, when the browser sent no Sec-Fetch-Mode, whose Accept contains text/html.
func pageLoad(r *http.Request) bool {
	if r.Method != http.MethodGet {
		return false
	}
	if m := r.Header.Values("Sec-Fetch-Mode"); len(m) > 0 {
		return len(m) == 1 && m[0] == "navigate"
	}
	return strings.Contains(r.Header.Get("Accept"), "text/html")
}

// upgrades says whether a request asks to upgrade, as Go's reverse proxy decides it.
func upgrades(r *http.Request) bool {
	if r.Header.Get("Upgrade") == "" {
		return false
	}
	for _, v := range r.Header.Values("Connection") {
		for _, t := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(t), "upgrade") {
				return true
			}
		}
	}
	return false
}

// returnPath is the request's own path and query, to come back to after sign-in. It always
// starts with "/" and is used only after "https://R", so it cannot name another host. One
// that is too long, or is the gateway's own, becomes "/".
func returnPath(r *http.Request) string {
	p := r.URL.EscapedPath()
	if r.URL.RawQuery != "" {
		p += "?" + r.URL.RawQuery
	}
	if !strings.HasPrefix(p, "/") || len(p) > maxReturn || strings.HasPrefix(r.URL.Path, SignInPrefix) {
		return "/"
	}
	for i := 0; i < len(p); i++ {
		if p[i] <= 0x20 || p[i] >= 0x7f || p[i] == '\\' {
			return "/"
		}
	}
	return p
}

// signedIn opens the request's sign-in cookie for this route.
func (rt *route) signedIn(r *http.Request, now time.Time) (*cookieBox, bool) {
	for i, c := range r.CookiesNamed(SignInCookie) {
		if i == cookieTries {
			break
		}
		var b cookieBox
		if rt.seals.cookie.open(rt.cookieParts(), c.Value, &b, now) && b.Route == rt.id {
			// A built-in sign-in's cookie opens only while the snapshot holds its sign-in, for
			// the same person, before its end. Otherwise it is no cookie.
			if rt.si.builtIn {
				if l := rt.si.liveAt(b.SignIn, now); l == nil || l.person != b.Who.Sub {
					continue
				}
			}
			return &b, true
		}
	}
	return nil, false
}

func notReady(w http.ResponseWriter) {
	w.Header().Set("Retry-After", "5")
	say(w, http.StatusServiceUnavailable, "sign-in is not ready")
}

// serveSignedIn is a request to a signed-in route's host.
func (g *gw) serveSignedIn(w http.ResponseWriter, r *http.Request, rt *route) {
	if strings.HasPrefix(r.URL.Path, SignInPrefix) { // the gateway's own paths; the app never sees them
		switch r.URL.Path {
		case SignInDonePath:
			g.serveDone(w, r, rt)
		case SignOutPath:
			g.serveSignOut(w, r, rt)
		default:
			say(w, http.StatusNotFound, "not found")
		}
		return
	}
	if rt.si == nil || rt.seals == nil {
		notReady(w)
		return
	}
	now := time.Now()
	if c, ok := rt.signedIn(r, now); ok {
		if rt.members != nil && !rt.members[c.Who.Sub] {
			g.notMember(w, rt, c.SignIn)
			return
		}
		if !rt.admits(&c.Who) {
			g.notInGroups(w, rt, c.Who.Sub)
			return
		}
		ctx := r.Context()
		if upgrades(r) { // an open WebSocket ends when its sign-in does
			var cancel context.CancelFunc
			ctx, cancel = context.WithDeadline(ctx, time.Unix(c.Exp, 0))
			defer cancel()
		}
		g.forward(w, r.WithContext(ctx), rt, &c.Who)
		return
	}
	if !pageLoad(r) {
		if rt.si.builtIn {
			say(w, http.StatusUnauthorized, "sign-in required: open https://"+rt.host+"/ in a browser, and admit the code that "+rt.si.host+" shows")
			return
		}
		say(w, http.StatusUnauthorized, "sign-in required: open https://"+rt.host+"/ in a browser")
		return
	}
	g.serveStart(w, r, rt, now)
}

// notInGroups answers a signed-in person whom a route narrowed to groups does not admit: 403,
// on a page that names no group, neither the route's nor the person's. Their sign-in cookie for
// the route is cleared, so the next page load signs them in again and takes their groups from
// the provider as they are then. The log line names the route and the person's subject, and no
// group.
func (g *gw) notInGroups(w http.ResponseWriter, rt *route, sub string) {
	setCookie(w, SignInCookie, "", 0)
	g.refusal(w, http.StatusForbidden, rt.name, "in none of the route's groups", sub,
		"forbidden: you are signed in, but "+rt.host+" admits only people in certain groups at the identity provider, and your sign-in lists none of them",
		"if you were added to one just now, open https://"+rt.host+"/ again: you will be signed in afresh")
}

// serveStart begins a sign-in: the start cookie on R, and a 302 to the provider.
func (g *gw) serveStart(w http.ResponseWriter, r *http.Request, rt *route, now time.Time) {
	si := rt.si
	rid, verifier, nonce := randText(16), randText(32), randText(16)
	exp := now.Add(startFor).Unix()
	start, err := rt.seals.start.seal(rt.hostParts(), &startBox{RID: rid, Return: returnPath(r), Exp: exp})
	if err != nil {
		g.refusal(w, http.StatusInternalServerError, rt.name, "size", "start", "sign-in could not start")
		return
	}
	if si.builtIn { // to the code page on the sign-in host (builtin.go), with no provider's parameters
		state, err := si.state.seal(si.stateParts(), &stateBox{Route: rt.id, Host: rt.host, RIDHash: hashText(rid), Exp: exp})
		if err != nil {
			g.refusal(w, http.StatusInternalServerError, rt.name, "size", "state", "sign-in could not start")
			return
		}
		setCookie(w, SignInStartName, start, int(startFor.Seconds()))
		redirect(w, http.StatusFound, "https://"+si.host+SignInCodePath+"?state="+url.QueryEscape(state))
		return
	}
	state, err := si.state.seal(si.stateParts(), &stateBox{Route: rt.id, Host: rt.host, RIDHash: hashText(rid),
		Verifier: verifier, Nonce: nonce, Exp: exp})
	if err != nil {
		g.refusal(w, http.StatusInternalServerError, rt.name, "size", "state", "sign-in could not start")
		return
	}
	u := *si.authURL
	q := u.Query()
	q.Set("response_type", "code")
	q.Set("client_id", si.clientID)
	q.Set("redirect_uri", si.callback())
	q.Set("scope", si.scope)
	q.Set("state", state)
	q.Set("nonce", nonce)
	q.Set("code_challenge", hashText(verifier))
	q.Set("code_challenge_method", "S256")
	u.RawQuery = q.Encode()
	setCookie(w, SignInStartName, start, int(startFor.Seconds()))
	redirect(w, http.StatusFound, u.String())
}

// serveSignInHost is a request to the sign-in host: the callback, and 404 for everything else.
func (g *gw) serveSignInHost(w http.ResponseWriter, r *http.Request, s *route, hosts map[string]*route) {
	if s.si != nil && s.si.builtIn { // the code page, and nothing else: no provider sends codes here
		if r.URL.Path != SignInCodePath {
			say(w, http.StatusNotFound, "not found")
			return
		}
		g.serveCode(w, r, s.si, hosts)
		return
	}
	if r.URL.Path != SignInCallbackPath {
		say(w, http.StatusNotFound, "not found")
		return
	}
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		say(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	si := s.si
	if si == nil {
		notReady(w)
		return
	}
	const again = "open the page you wanted again to start over"
	now := time.Now()
	q, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil {
		g.refusal(w, http.StatusBadRequest, si.host, "state", "query", "sign-in failed: this address is not one the gateway issued", again)
		return
	}
	// The state must be one this gateway sealed, for this provider, and unexpired.
	var st stateBox
	if text := q.Get("state"); len(q["state"]) != 1 || len(text) > maxStateBytes || !si.state.open(si.stateParts(), text, &st, now) {
		g.refusal(w, http.StatusBadRequest, si.host, "state", "", "sign-in failed: this address is not one the gateway issued, or it is more than 10 minutes old", again)
		return
	}
	// It must not have been used: the provider has not redeemed a code for it before. The key
	// is what the state holds, not its text, so no respelling of one state counts as another.
	// Nothing is recorded yet: see usedStates.
	usedKey := sha256.Sum256([]byte(st.Route + "\n" + st.Verifier + "\n" + st.Nonce))
	if g.used.has(usedKey, now.Unix()) {
		g.refusal(w, http.StatusBadRequest, si.host, "used", "", "sign-in failed: this address was already used", again)
		return
	}
	// Its route must still be a signed-in route of this gateway at that host.
	rt := hosts[st.Host]
	if rt == nil || rt.kind != routeSignedIn || rt.id != st.Route || rt.si != si || rt.seals == nil {
		g.refusal(w, http.StatusBadRequest, si.host, "route", "", "sign-in failed: the route it was started for is no longer served", again)
		return
	}
	home := "open https://" + rt.host + "/ to start over"
	if e := q.Get("error"); len(q["error"]) > 0 {
		line := "the identity provider refused the sign-in"
		if safeErrorCode(e) { // the provider's code, never its description
			line += ": " + e
		}
		g.refusal(w, http.StatusForbidden, rt.name, "provider", "", line, home)
		return
	}
	code := q.Get("code")
	if code == "" || len(q["code"]) != 1 || len(code) > maxCodeBytes {
		g.refusal(w, http.StatusBadRequest, rt.name, "exchange", "no code", "sign-in failed: the identity provider sent no code", home)
		return
	}
	// From here the gateway calls the provider. Anyone can reach this line with a state from
	// a page load and a code they made up, so the calls are bounded per source and overall
	// (limit.go), and by how many may be in flight. A refusal here uses nothing up: the state
	// is not recorded and the code is not sent, so the same address works a moment later.
	const reload = "nothing was used up: reload this page in a few seconds"
	src := source(r.RemoteAddr)
	switch g.limit.take(src, now) {
	case "source":
		w.Header().Set("Retry-After", "5")
		g.busy(w, http.StatusTooManyRequests, rt.name, "source", "too many sign-ins from your network address just now", reload)
		return
	case "all":
		w.Header().Set("Retry-After", "5")
		g.busy(w, http.StatusServiceUnavailable, rt.name, "all sources", "sign-in is busy", reload)
		return
	}
	select {
	case g.tokenSem <- struct{}{}:
	default:
		g.limit.back(src)
		w.Header().Set("Retry-After", "5")
		g.busy(w, http.StatusServiceUnavailable, rt.name, "in flight", "sign-in is busy", reload)
		return
	}
	idToken, reason, note := si.exchange(r.Context(), code, st.Verifier)
	<-g.tokenSem
	if reason != "" {
		g.refusal(w, http.StatusBadGateway, rt.name, reason, note, "sign-in failed: the identity provider did not redeem the sign-in code", home)
		return
	}
	// The provider redeemed a code for this state: now it is used, whatever the ID token
	// turns out to hold. Of two callbacks that got this far with one state, one is refused.
	ok, full := g.used.add(usedKey, st.Exp, now.Unix())
	if full {
		w.Header().Set("Retry-After", "60")
		g.refusal(w, http.StatusServiceUnavailable, rt.name, "busy", "the list of used states is full", "sign-in is busy; try again in a minute")
		return
	}
	if !ok {
		g.refusal(w, http.StatusBadRequest, rt.name, "used", "", "sign-in failed: this address was already used", again)
		return
	}
	who, reason, note := si.check(idToken, st.Nonce, now)
	if reason != "" {
		line := "sign-in failed: the identity provider's answer did not pass the gateway's checks (" + reason + ")"
		if reason == "claim" || reason == "size" {
			line = "sign-in failed: " + note // a fixed text from check, never the token's
		}
		g.refusal(w, http.StatusForbidden, rt.name, reason, note, line, home)
		return
	}
	// The hand-over: a ticket only this route opens, for the browser that started.
	ticket, err := rt.seals.ticket.seal(rt.hostParts(), &ticketBox{Route: rt.id, RIDHash: st.RIDHash, Who: who, Exp: now.Add(ticketFor).Unix()})
	if err != nil || len(ticket) > sealMax-ticketReserve {
		g.refusal(w, http.StatusForbidden, rt.name, "size", "ticket", "sign-in failed: the identity provider sent more about this person than a cookie can hold", home)
		return
	}
	redirect(w, http.StatusSeeOther, "https://"+rt.host+SignInDonePath+"?t="+ticket)
}

// safeErrorCode says whether a provider's error code may be shown: 1 to 40 of a-z and "_".
func safeErrorCode(e string) bool {
	if e == "" || len(e) > 40 {
		return false
	}
	for i := 0; i < len(e); i++ {
		if !(e[i] >= 'a' && e[i] <= 'z' || e[i] == '_') {
			return false
		}
	}
	return true
}

// serveDone is the hand-over on R: the ticket becomes the sign-in cookie.
func (g *gw) serveDone(w http.ResponseWriter, r *http.Request, rt *route) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		say(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if rt.si == nil || rt.seals == nil {
		notReady(w)
		return
	}
	home := "open https://" + rt.host + "/ to start over"
	now := time.Now()
	q, err := url.ParseQuery(r.URL.RawQuery)
	var tk ticketBox
	if text := q.Get("t"); err != nil || len(q["t"]) != 1 || !rt.seals.ticket.open(rt.hostParts(), text, &tk, now) || tk.Route != rt.id {
		g.refusal(w, http.StatusBadRequest, rt.name, "browser", "ticket", "sign-in failed: this address is not for this host, or it is more than a minute old", home)
		return
	}
	// The browser must hold the start cookie this sign-in began with. This is what stops one
	// person's sign-in being planted in another person's browser.
	var start *startBox
	for i, c := range r.CookiesNamed(SignInStartName) {
		if i == cookieTries {
			break
		}
		var b startBox
		if rt.seals.start.open(rt.hostParts(), c.Value, &b, now) &&
			subtle.ConstantTimeCompare([]byte(hashText(b.RID)), []byte(tk.RIDHash)) == 1 {
			start = &b
			break
		}
	}
	if start == nil {
		if _, ok := rt.signedIn(r, now); ok { // the second of two tabs: already signed in
			redirect(w, http.StatusSeeOther, "https://"+rt.host+"/")
			return
		}
		g.refusal(w, http.StatusBadRequest, rt.name, "browser", "", "this sign-in was not started in this browser", home)
		return
	}
	// A route narrowed to groups (plans/home-cluster.md, 1.3): a person in none of them gets
	// no sign-in cookie, so their next page load signs in again and reads their groups afresh.
	if !rt.admits(&tk.Who) {
		setCookie(w, SignInStartName, "", 0)
		g.notInGroups(w, rt, tk.Who.Sub)
		return
	}
	lifetime := rt.si.lifetime
	if rt.si.builtIn {
		// The sign-in must still be live, and the cookie lasts until its end, no longer.
		l := rt.si.liveAt(tk.SignIn, now)
		if l == nil || l.person != tk.Who.Sub {
			setCookie(w, SignInStartName, "", 0)
			g.refusal(w, http.StatusBadRequest, rt.name, "ended", "sign-in "+tk.SignIn, "sign-in failed: this sign-in has ended", home)
			return
		}
		if rt.members != nil && !rt.members[tk.Who.Sub] {
			setCookie(w, SignInStartName, "", 0)
			g.notMember(w, rt, tk.SignIn)
			return
		}
		lifetime = l.ends.Sub(now)
	}
	cookie, err := rt.seals.cookie.seal(rt.cookieParts(), &cookieBox{Route: rt.id, Who: tk.Who, SignIn: tk.SignIn, Iat: now.Unix(), Exp: now.Add(lifetime).Unix()})
	if err != nil {
		g.refusal(w, http.StatusForbidden, rt.name, "size", "cookie", "sign-in failed: the identity provider sent more about this person than a cookie can hold", home)
		return
	}
	g.logf("signed in: %s: %s", rt.name, tk.Who.Sub)
	setCookie(w, SignInCookie, cookie, max(1, int(lifetime/time.Second)))
	setCookie(w, SignInStartName, "", 0)
	redirect(w, http.StatusSeeOther, "https://"+rt.host+start.Return)
}

// serveSignOut clears the sign-in cookie on R. It takes no parameter and redirects nowhere.
func (g *gw) serveSignOut(w http.ResponseWriter, r *http.Request, rt *route) {
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		w.Header().Set("Allow", "GET, POST")
		say(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if s := r.Header.Values("Sec-Fetch-Site"); len(s) > 0 && !(len(s) == 1 && (s[0] == "same-origin" || s[0] == "none")) {
		say(w, http.StatusForbidden, "sign-out must be asked for from "+rt.host+" itself")
		return
	}
	setCookie(w, SignInCookie, "", 0)
	if rt.si != nil && rt.si.builtIn {
		say(w, http.StatusOK, "signed out of "+rt.host,
			"this browser's sign-in still opens other hosts, and the next page load here goes on with no code until the sign-in ends: `nextgen sign-in end` ends it everywhere")
		return
	}
	lines := []string{"signed out of " + rt.host,
		"sign-ins on other hosts last until they expire",
		"this did not sign you out of the identity provider: until you do, the next page load here signs you in again with no prompt"}
	if rt.si != nil && rt.si.endSession != "" {
		lines = append(lines, "sign out at the provider too: "+rt.si.endSession)
	}
	say(w, http.StatusOK, lines...)
}

// setIdentity sets the headers of D7 on a request to the app. strip has already removed
// every spelling of them the client sent.
func setIdentity(h http.Header, issuer string, p *person) {
	h.Set(HeaderUser, p.Name)
	h.Set(HeaderSubject, p.Sub)
	h.Set(HeaderIssuer, issuer)
	if p.Email != "" {
		h.Set(HeaderEmail, p.Email)
	}
	if p.HasGroups {
		h.Set(HeaderGroups, strings.Join(p.Groups, ","))
	}
}

// ownCookie says whether a cookie's name is the gateway's.
func ownCookie(name string) bool {
	name = strings.TrimSpace(name)
	return len(name) >= len(CookiePrefix) && strings.EqualFold(name[:len(CookiePrefix)], CookiePrefix)
}

// stripCookies removes the gateway's cookies from a request's Cookie header, so an app never
// sees a sealed value.
func stripCookies(h http.Header) {
	lines := h.Values("Cookie")
	if len(lines) == 0 {
		return
	}
	var keep []string
	for _, line := range lines {
		for _, part := range strings.Split(line, ";") {
			part = strings.TrimSpace(part)
			name, _, _ := strings.Cut(part, "=")
			if part == "" || ownCookie(name) {
				continue
			}
			keep = append(keep, part)
		}
	}
	if len(keep) == 0 {
		h.Del("Cookie")
		return
	}
	h.Set("Cookie", strings.Join(keep, "; "))
}

// stripSetCookies removes an app's Set-Cookie of any of the gateway's names, so an app cannot
// replace or clear a sign-in.
func stripSetCookies(h http.Header) {
	lines := h.Values("Set-Cookie")
	var keep []string
	for _, line := range lines {
		name, _, _ := strings.Cut(line, "=")
		if name, _, _ = strings.Cut(name, ";"); ownCookie(name) {
			continue
		}
		keep = append(keep, line)
	}
	if len(keep) == len(lines) {
		return
	}
	h.Del("Set-Cookie")
	for _, l := range keep {
		h.Add("Set-Cookie", l)
	}
}
