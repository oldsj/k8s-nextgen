package gateway

// The built-in sign-in (plans/first-fifteen-minutes.md, slice 6, decisions 4, 6 and 17): a
// gateway with no identity provider signs people in itself. A token holder admits a browser
// from the command line by the code the browser shows.
//
// R is a route's host, S the gateway's sign-in host.
//
//  1. A page load at R with no sign-in cookie the gateway serves gets the start cookie on R, as
//     with a provider, and a 302 to the code page on S, with a sealed state.
//  2. The code page. The first time a browser loads it, S sets its own cookie (BrowserCookie),
//     sealed, holding a random value, and shows a code: CodeLength characters derived under
//     the gateway's key from that value. The code is in the page's body only, never in a URL,
//     a header or a log line. Another browser given the same URL holds another value and is
//     shown another code. The page loads itself again every few seconds.
//  3. When the snapshot holds a live sign-in with the browser's code, S answers 303 to R's
//     done path with a ticket, as the provider's callback does, and seals the sign-in's
//     identity into its own cookie, so the next route needs no code. The done path on R checks
//     the start cookie, as before.
//  4. The sign-in cookie on R names the sign-in. One whose sign-in is not in the snapshot, or
//     is past its end, is no cookie.
//
// The gateway keeps nothing between requests for this but what it keeps for a provider: the
// bound on the code page is the bound on code exchanges (limit.go), with the same table.

import (
	"crypto/hkdf"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/sha512"
	"errors"
	"fmt"
	"html"
	"net/http"
	"net/url"
	"strings"
	"time"
)

const (
	// SignInCodePath is the code page on the sign-in host.
	SignInCodePath = "/.nextgen/sign-in/code"
	// BrowserCookie is the sign-in host's own cookie: a browser's random value, and once
	// admitted the sign-in's identity.
	BrowserCookie = "__Host-nextgen-browser"
	// CodeAlphabet and CodeLength are the code's form: 31 characters, with no 0, O, 1, I or L to
	// misread, 8 of them (about 39.6 bits). internal/derive/signin.go holds the same values
	// (SignInCodeAlphabet, SignInCodeLen) for `sign-in admit`; the agent's import rule keeps this
	// package from importing that one.
	CodeAlphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
	CodeLength   = 8

	codeFor     = 5 * time.Minute // a browser value not admitted, and so its code, lasts this long
	codeRefresh = 5               // seconds between the code page's own reloads
	codeInfo    = "nextgen sign-in v1 code "
)

// liveSignIn is one entry of BuiltIn.Live, checked.
type liveSignIn struct {
	id, person, name string
	ends             time.Time
}

// browserBox is the sealed value of BrowserCookie.
type browserBox struct {
	Value  string `json:"v"`           // random; the code is derived from it
	SignIn string `json:"s,omitempty"` // the sign-in it was admitted as, once admitted
	Exp    int64  `json:"e"`
}

func (b *browserBox) expiry() int64 { return b.Exp }

// newBuiltIn checks a built-in entry. Any provider field set refuses it: an entry is one mode.
func newBuiltIn(s SignIn) (*signIn, error) {
	si := &signIn{gateway: s.Gateway, host: strings.ToLower(s.Host), builtIn: true,
		live: map[string]*liveSignIn{}, byCode: map[string]*liveSignIn{}}
	if !validHost(si.host) {
		return nil, errors.New("host is not a host name")
	}
	if s.Issuer != "" || s.ClientID != "" || s.ClientSecret != "" || s.AuthorizationEndpoint != "" || s.TokenEndpoint != "" || s.JWKS != "" {
		return nil, errors.New("built_in is present with a provider's fields")
	}
	// The issuer the app is told in its header: the sign-in host.
	si.issuer, si.provider = "https://"+si.host, "built-in"
	var err error
	if si.keys, err = parseKeys(s.Keys); err != nil {
		return nil, err
	}
	if si.state, err = newSealer(si.keys, "state", ""); err != nil {
		return nil, err
	}
	if si.browser, err = newSealer(si.keys, "browser", si.host); err != nil {
		return nil, err
	}
	for _, k := range si.keys {
		ck, err := hkdf.Key(sha512.New384, k.key, nil, codeInfo+si.host, 32)
		if err != nil {
			return nil, err
		}
		si.codeKeys = append(si.codeKeys, ck)
	}
	for _, l := range s.BuiltIn.Live {
		ends, err := time.Parse(time.RFC3339, l.Ends)
		switch {
		case !validRouteID(l.ID) || !validRouteID(l.Person):
			return nil, errors.New("built_in.live holds an id or a person that is not an identity")
		case err != nil:
			return nil, errors.New("built_in.live holds an end that is not RFC 3339")
		case l.PersonName == "" || len(l.PersonName) > maxValue || strings.ContainsFunc(l.PersonName, func(r rune) bool { return r < 0x20 || r == 0x7f }):
			return nil, errors.New("built_in.live holds a person_name that is empty, too long or has a control character")
		case l.Code != "" && !validCode(l.Code):
			return nil, errors.New("built_in.live holds a code that is not one the gateway shows")
		case si.live[l.ID] != nil:
			return nil, errors.New("built_in.live holds one id twice")
		}
		e := &liveSignIn{id: l.ID, person: l.Person, name: l.PersonName, ends: ends}
		si.live[l.ID] = e
		// Of two sign-ins with one code, the one that lasts longer is taken.
		if l.Code != "" && (si.byCode[l.Code] == nil || si.byCode[l.Code].ends.Before(ends)) {
			si.byCode[l.Code] = e
		}
	}
	return si, nil
}

// validCode says whether s has the form of a code.
func validCode(s string) bool {
	if len(s) != CodeLength {
		return false
	}
	for i := 0; i < len(s); i++ {
		if strings.IndexByte(CodeAlphabet, s[i]) < 0 {
			return false
		}
	}
	return true
}

// code is the code of a browser value under one of the gateway's keys.
func code(key []byte, value string) string {
	// Each character is one byte of HMAC-SHA256(key, counter || value), taken modulo 31 only
	// when it is below 248 (8 × 31), so every character is equally likely; a byte at or above
	// 248 is skipped. 32 bytes almost always give 8; the counter makes more if not.
	n := len(CodeAlphabet)
	limit := 256 - 256%n
	out := make([]byte, 0, CodeLength)
	for ctr := byte(0); len(out) < CodeLength; ctr++ {
		m := hmac.New(sha256.New, key)
		m.Write([]byte{ctr})
		m.Write([]byte(value))
		for _, b := range m.Sum(nil) {
			if int(b) < limit && len(out) < CodeLength {
				out = append(out, CodeAlphabet[int(b)%n])
			}
		}
	}
	return string(out)
}

// liveAt is the sign-in with this identity, if the snapshot holds it and it has not ended.
func (si *signIn) liveAt(id string, now time.Time) *liveSignIn {
	if l := si.live[id]; l != nil && now.Before(l.ends) {
		return l
	}
	return nil
}

// admitted is the live sign-in a browser value's code was admitted as, under any key held.
func (si *signIn) admitted(value string, now time.Time) *liveSignIn {
	for _, k := range si.codeKeys {
		if l := si.byCode[code(k, value)]; l != nil && now.Before(l.ends) {
			return l
		}
	}
	return nil
}

// browserOf opens the request's BrowserCookie. A value admitted as a sign-in that is no longer
// live is no cookie.
func (si *signIn) browserOf(r *http.Request, now time.Time) *browserBox {
	for i, c := range r.CookiesNamed(BrowserCookie) {
		if i == cookieTries {
			break
		}
		var b browserBox
		if si.browser.open([]string{si.host}, c.Value, &b, now) && b.Value != "" {
			if b.SignIn != "" && si.liveAt(b.SignIn, now) == nil {
				continue
			}
			return &b
		}
	}
	return nil
}

// serveCode is the code page on the sign-in host.
func (g *gw) serveCode(w http.ResponseWriter, r *http.Request, si *signIn, hosts map[string]*route) {
	if r.Method != http.MethodGet {
		w.Header().Set("Allow", "GET")
		say(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	now := time.Now()
	// The bounds of today's code exchanges, by source and overall, before anything else.
	const reload = "reload this page in a few seconds"
	switch g.limit.take(source(r.RemoteAddr), now) {
	case "source":
		w.Header().Set("Retry-After", "5")
		g.busy(w, http.StatusTooManyRequests, si.host, "source", "too many sign-in pages from your network address just now", reload)
		return
	case "all":
		w.Header().Set("Retry-After", "5")
		g.busy(w, http.StatusServiceUnavailable, si.host, "all sources", "sign-in is busy", reload)
		return
	}
	const again = "open the page you wanted again to start over"
	q, err := url.ParseQuery(r.URL.RawQuery)
	var st stateBox
	if text := q.Get("state"); err != nil || len(q["state"]) != 1 || len(text) > maxStateBytes || !si.state.open(si.stateParts(), text, &st, now) {
		g.refusal(w, http.StatusBadRequest, si.host, "state", "", "sign-in failed: this address is not one the gateway issued, or it is more than 10 minutes old", again)
		return
	}
	rt := hosts[st.Host]
	if rt == nil || rt.kind != routeSignedIn || rt.id != st.Route || rt.si != si || rt.seals == nil {
		g.refusal(w, http.StatusBadRequest, si.host, "route", "", "sign-in failed: the route it was started for is no longer served", again)
		return
	}
	b := si.browserOf(r, now)
	var l *liveSignIn
	switch {
	case b != nil && b.SignIn != "":
		l = si.liveAt(b.SignIn, now)
	case b != nil:
		if l = si.admitted(b.Value, now); l != nil {
			// The browser is admitted: S's own cookie now names the sign-in, until its end.
			text, err := si.browser.seal([]string{si.host}, &browserBox{Value: b.Value, SignIn: l.id, Exp: l.ends.Unix()})
			if err != nil {
				g.refusal(w, http.StatusInternalServerError, si.host, "size", "browser", "sign-in could not go on", again)
				return
			}
			setCookie(w, BrowserCookie, text, max(1, int(l.ends.Sub(now)/time.Second)))
			g.logf("admitted at the sign-in host: %s: %s (sign-in %s)", rt.name, l.name, l.id)
		}
	}
	if l != nil {
		ticket, err := rt.seals.ticket.seal(rt.hostParts(), &ticketBox{Route: rt.id, RIDHash: st.RIDHash,
			Who: person{Sub: l.person, Name: l.name}, SignIn: l.id, Exp: now.Add(ticketFor).Unix()})
		if err != nil {
			g.refusal(w, http.StatusInternalServerError, rt.name, "size", "ticket", "sign-in could not go on", again)
			return
		}
		redirect(w, http.StatusSeeOther, "https://"+rt.host+SignInDonePath+"?t="+ticket)
		return
	}
	if b == nil {
		b = &browserBox{Value: randText(16), Exp: now.Add(codeFor).Unix()}
		text, err := si.browser.seal([]string{si.host}, b)
		if err != nil {
			g.refusal(w, http.StatusInternalServerError, si.host, "size", "browser", "sign-in could not start", again)
			return
		}
		setCookie(w, BrowserCookie, text, int(codeFor.Seconds()))
	}
	c := code(si.codeKeys[0], b.Value)
	own(w)
	h := w.Header()
	h.Set("Content-Type", "text/html; charset=utf-8")
	h.Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
	h.Set("X-Frame-Options", "DENY")
	w.WriteHeader(http.StatusOK)
	host := html.EscapeString(rt.host)
	fmt.Fprintf(w, `<!doctype html>
<html><head><meta charset="utf-8"><meta http-equiv="refresh" content="%d"><title>Sign in to %s</title></head>
<body>
<h1>Sign in to %s</h1>
<p>This browser's code is</p>
<p><strong id="code">%s</strong></p>
<p>Someone who holds a token for this cluster admits it with:</p>
<pre>nextgen sign-in admit %s</pre>
<p>This page loads itself again every %d seconds and goes on to %s once the code is admitted. The code lasts five minutes; after that this page shows a new one.</p>
<p>The code opens nothing in another browser: only this one, which holds the cookie it was made from.</p>
</body></html>
`, codeRefresh, host, host, c, c, codeRefresh, host)
}

// notMember answers a signed-in person a members route does not list: 403, on a page that
// names no tenant and no member. The log line names the route and the sign-in.
func (g *gw) notMember(w http.ResponseWriter, rt *route, signIn string) {
	g.refusal(w, http.StatusForbidden, rt.name, "not a member", "sign-in "+signIn,
		"forbidden: you are signed in, but "+rt.host+" admits only its members, and you are not one of them")
}
