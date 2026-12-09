package controllers

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// controller:sign-in (plans/c4-sign-in.md, D6 and D8). It does three things, one pass every
// 2 s:
//
//  1. The sign-in key. While an identity provider is declared, the secret sign-in-key in the
//     root tenant has version 1 + the provider's key_rotations. The controller writes one new
//     version a pass, 48 bytes from the system's random source, until it does. Raising
//     key_rotations by one is how a person rotates the key. The controller is the secret's
//     writer, so nobody else can set, reveal or destroy it. No version is ever destroyed here.
//  2. The provider's description and keys. It reads them (signin_fetch.go) when the object
//     changes and then every Refresh (10 min), and records them as the provider_metadata
//     decision when they differ from what is recorded. A failed read opens the object's
//     diagnosis and keeps the last decision; it is tried again after Backoff (1 min), doubling
//     to BackoffCap (1 h), and at once when the object changes.
//  3. Routes a node cannot be sent. A signed-in route whose gateway's node runs an agent that
//     does not enforce sign-in is not sent to it (session/signin.go); the controller opens
//     R0212 on the route, and ends it when the node's agent does, or the route changes.

// SignInOptions are the sign-in controller's settings; it runs when Secrets is set.
type SignInOptions struct {
	Secrets SecretStore
	// Every is the pass interval; default 2 s.
	Every time.Duration
	// Refresh is how long a passed check stands; default 10 min.
	Refresh time.Duration
	// Backoff is the first wait after a failed check, doubling to BackoffCap; defaults 1 min, 1 h.
	Backoff, BackoffCap time.Duration
	// AllowLoopback lets the issuer be a loopback address: a test hook, for a test provider on
	// the control plane's own machine. Without it a loopback address is never connected to.
	AllowLoopback bool
}

var signInP = authz.Principal{Controller: admission.SignIn}

type signInState struct {
	rev      string    // the provider's revision at the last check
	next     time.Time // no check before
	failures int
}

func (c *Controllers) runSignIn(ctx context.Context) {
	o := c.o.SignIn
	if o.Secrets == nil {
		return
	}
	if o.Every == 0 {
		o.Every = 2 * time.Second
	}
	if o.Refresh == 0 {
		o.Refresh = 10 * time.Minute
	}
	if o.Backoff == 0 {
		o.Backoff = time.Minute
	}
	if o.BackoffCap == 0 {
		o.BackoffCap = time.Hour
	}
	st := map[ident.ID]*signInState{}
	for {
		if err := c.signInPass(ctx, o, st); err != nil && ctx.Err() == nil {
			c.o.Logf("controller:sign-in: %v", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(o.Every):
		}
	}
}

type providerWork struct {
	p    view.Provider
	meta view.Metadata
	has  bool
	diag store.Object
	open bool
}

// routeWork is a route whose R0212 must open or end.
type routeWork struct {
	r    view.RouteAt
	diag store.Object
	open bool
	want bool
}

func (c *Controllers) signInPass(ctx context.Context, o SignInOptions, st map[ident.ID]*signInState) error {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	k := c.k
	ps, err := view.Providers(v, k)
	if err != nil {
		v.Close()
		return err
	}
	var work []providerWork
	for _, p := range ps {
		w := providerWork{p: p}
		if w.meta, w.has, err = view.ProviderMetadata(v, k, p.Object.ID); err != nil {
			v.Close()
			return err
		}
		if w.diag, w.open, err = view.OpenDiagnosis(v, k, p.Object.ID); err != nil {
			v.Close()
			return err
		}
		work = append(work, w)
	}
	key := view.ReadSignInKey(v, k, derive.SignInKeySecret)
	routes, err := c.withheldRoutes(v)
	v.Close()
	if err != nil {
		return err
	}

	now := time.Now()
	for _, w := range work {
		// 1. The sign-in key. A secret of its name that the controller did not make is never
		// used and never written to while a version someone chose still has a value: R0606
		// says how to clear it. Once every such version is destroyed the controller takes the
		// name over (admission, adopts) and writes its own versions after them.
		if key.Exists && key.Foreign && len(key.ForeignLive) > 0 {
			if !w.open || view.Str(c.k.Diagnosis, w.diag, "code") != "R0606" {
				vs := make([]string, len(key.ForeignLive))
				for i, n := range key.ForeignLive {
					vs[i] = strconv.FormatInt(n, 10)
				}
				c.openOn(ctx, c.k.IdentityProvider, w.p.Object, w.diag, w.open, "R0606", map[string]string{"provider": w.p.Object.Name,
					"secret": derive.SignInKeySecret, "writer": key.Writer, "versions": strings.Join(vs, ", "),
					"state": "signed-in routes answer 503 until the control plane has a key of its own"})
			}
			continue
		}
		// One new version a pass until the latest is the controller's own and at
		// base + 1 + key_rotations, where base is the last version it did not write. Plan lets
		// key_rotations rise by one a change, so this is one write for each change.
		if want := key.Base + 1 + w.p.KeyRotations; key.Latest < want {
			b := make([]byte, derive.SignInKeyBytes)
			if _, err := rand.Read(b); err != nil {
				return err
			}
			text := []byte(base64.StdEncoding.EncodeToString(b))
			clear(b)
			n, err := o.Secrets.Write(ctx, signInP, "root", derive.SignInKeySecret, text)
			clear(text)
			if err != nil {
				c.o.Logf("controller:sign-in: the sign-in key: %v", err)
			} else {
				c.o.Logf("controller:sign-in: the sign-in key, secret %s, is at version %d of %d (%d random bytes; the value is shown to nobody)",
					derive.SignInKeySecret, n, want, derive.SignInKeyBytes)
				key.Latest = n
			}
		}
		// 2. The provider's description and keys.
		s := st[w.p.Object.ID]
		if s == nil {
			s = &signInState{}
			st[w.p.Object.ID] = s
		}
		if s.rev != w.p.Object.Rev.String() { // the object changed: check at once
			s.rev, s.next, s.failures = w.p.Object.Rev.String(), time.Time{}, 0
		}
		if now.Before(s.next) {
			continue
		}
		cctx, cancel := context.WithTimeout(ctx, 3*providerTimeout)
		read, fault := readProvider(cctx, w.p.Issuer, w.p.CA, o.AllowLoopback)
		cancel()
		if ctx.Err() != nil {
			return nil
		}
		if fault != nil {
			s.failures++
			wait := o.Backoff
			for i := 1; i < s.failures && wait < o.BackoffCap; i++ {
				wait *= 2
			}
			wait = min(wait, o.BackoffCap)
			s.next = now.Add(wait)
			c.o.Logf("controller:sign-in: identity provider %s: %v; failure %d in a row, next check in %s", w.p.Object.Name, fault, s.failures, wait)
			c.openProviderDiagnosis(ctx, w, fault)
			continue
		}
		s.failures, s.next = 0, now.Add(o.Refresh)
		for _, d := range read.Dropped {
			c.o.Logf("controller:sign-in: identity provider %s: not kept: %s", w.p.Object.Name, d)
		}
		if err := c.recordProvider(ctx, w, read, now); err != nil {
			s.next = now.Add(o.Backoff) // the decision was refused: read and record again
		}
	}
	// 3. Routes a node cannot be sent.
	for _, r := range routes {
		c.routeDiagnosis(ctx, r)
	}
	return nil
}

// recordProvider records a passed check: the provider_metadata decision when its content
// differs from what is recorded, and the end of an open diagnosis. A check that finds what is
// recorded, with no diagnosis open, writes nothing.
func (c *Controllers) recordProvider(ctx context.Context, w providerWork, r *providerRead, now time.Time) error {
	m := w.meta
	same := w.has && m.Issuer == r.Issuer && m.AuthorizationEndpoint == r.AuthorizationEndpoint && m.TokenEndpoint == r.TokenEndpoint &&
		m.EndSessionEndpoint == r.EndSessionEndpoint && m.JWKSURI == r.JWKSURI && m.TokenAuth == r.TokenAuth && m.PKCE == r.PKCE &&
		m.JWKS == r.JWKS && slices.Equal(m.Algs, r.Algs) && slices.Equal(m.Scopes, r.Scopes)
	if same && !w.open {
		return nil
	}
	name := w.p.Object.Name
	d := admission.Decision{Tenant: w.p.Object.Tenant, RequestID: ident.New(), Target: w.p.Object.ID}
	var keys struct {
		Keys []json.RawMessage `json:"keys"`
	}
	json.Unmarshal([]byte(r.JWKS), &keys)
	if same {
		d.Reason = fmt.Sprintf("identity provider %s: read again, and it is as recorded at %s", name, m.CheckedAt)
	} else {
		fields := map[string]json.RawMessage{"issuer": raw(r.Issuer), "authorization_endpoint": raw(r.AuthorizationEndpoint),
			"token_endpoint": raw(r.TokenEndpoint), "end_session_endpoint": raw(r.EndSessionEndpoint), "jwks_uri": raw(r.JWKSURI),
			"token_auth": raw(r.TokenAuth), "algs": raw(r.Algs), "scopes": raw(r.Scopes), "pkce": raw(r.PKCE), "jwks": raw(r.JWKS),
			"jwks_sha256": raw(r.JWKSSHA256), "checked_at": raw(now.UTC().Format(time.RFC3339))}
		row := admission.DecisionRow{Op: "update", Kind: "provider_metadata", ID: m.Object.ID, Prev: m.Object.Rev, Fields: fields}
		if !w.has {
			fields["provider"] = raw(w.p.Object.ID.String())
			row = admission.DecisionRow{Op: "insert", Kind: "provider_metadata", Name: name, Fields: fields}
		}
		d.Rows = append(d.Rows, row)
		d.Reason = fmt.Sprintf("identity provider %s: read %s: %d public signing keys (%d bytes, sha256 %s), ID tokens signed with %s, token endpoint auth %s, PKCE %s",
			name, r.Issuer, len(keys.Keys), len(r.JWKS), r.JWKSSHA256[:12], strings.Join(r.Algs, " "), r.TokenAuth, r.PKCE)
	}
	if w.open {
		d.Rows = append(d.Rows, admission.DecisionRow{Op: "update", Kind: "diagnosis", ID: w.diag.ID, Prev: w.diag.Rev,
			Fields: map[string]json.RawMessage{"state": raw("ended"), "end_reason": raw("ready")}})
		d.Reason += "; " + view.Str(c.k.Diagnosis, w.diag, "code") + " ends"
	}
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	return c.decide(ctx, v, signInP, d)
}

// openProviderDiagnosis opens the fault's diagnosis on the provider, replacing an open one
// with another code, or one opened for an earlier revision of the object: its facts name the
// issuer of that revision. The same code open for this revision writes nothing: the facts of
// the first failure stand, and the log has each attempt.
func (c *Controllers) openProviderDiagnosis(ctx context.Context, w providerWork, f *providerFault) {
	if w.open && view.Str(c.k.Diagnosis, w.diag, "code") == f.code && view.Str(c.k.Diagnosis, w.diag, "target_rev") == w.p.Object.Rev.String() {
		return
	}
	o := w.p.Object
	facts := map[string]string{"provider": o.Name, "state": "signed-in routes on its gateways answer 503 until this passes"}
	if w.has && w.meta.Issuer == w.p.Issuer {
		facts["state"] = "its gateways keep using what was read at " + w.meta.CheckedAt
	}
	for k, v := range f.facts {
		facts[k] = v
	}
	c.openOn(ctx, c.k.IdentityProvider, o, w.diag, w.open, f.code, facts)
}

// openOn opens code on a declared object, replacing its open diagnosis if it has one.
func (c *Controllers) openOn(ctx context.Context, kr kinds.KindRev, o, open store.Object, isOpen bool, code string, facts map[string]string) {
	newID := ident.New()
	ins := admission.DecisionRow{Op: "insert", Kind: "diagnosis", ID: newID, Name: o.Name, Fields: map[string]json.RawMessage{
		"target": raw(o.ID.String()), "target_rev": raw(o.Rev.String()), "code": raw(code), "state": raw("open"), "facts": raw(facts)}}
	line := code
	if decl, ok := kr.Diagnosis(code); ok {
		line = diag.Render(decl, facts).Line()
	}
	if st := facts["state"]; st != "" { // what the gateways do meanwhile: the message's second line
		line += "; " + st
	}
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID, Reason: "opens " + line, Rows: []admission.DecisionRow{ins}}
	if isOpen {
		d.Rows = []admission.DecisionRow{{Op: "update", Kind: "diagnosis", ID: open.ID, Prev: open.Rev, Fields: map[string]json.RawMessage{
			"state": raw("ended"), "end_reason": raw("replaced"), "replaced_by": raw(newID.String())}}, ins}
	}
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return
	}
	c.decide(ctx, v, signInP, d)
}

// withheldRoutes lists the routes whose R0212 must open or end: open on a live signed-in
// route whose gateway's node has a session with an agent that does not enforce sign-in; ended
// when the route is public, deleted, on another gateway, or the node's agent enforces it. A
// node with no session since the control plane started changes nothing: nothing is known of
// its agent, and it is sent nothing.
func (c *Controllers) withheldRoutes(v store.View) ([]routeWork, error) {
	rs, err := view.Routes(v, c.k)
	if err != nil {
		return nil, err
	}
	var out []routeWork
	for _, r := range rs {
		w := routeWork{r: r}
		live := r.Route.State == store.Live && r.Who == "signed-in" && r.Node != ""
		known, enforces := false, false
		if live {
			known, enforces = c.o.Sessions.EnforcesSignIn(r.Node)
		}
		w.want = live && known && !enforces
		if w.diag, w.open, err = view.OpenDiagnosis(v, c.k, r.Route.ID); err != nil {
			return nil, err
		}
		if w.open && view.Str(c.k.Diagnosis, w.diag, "code") != "R0212" {
			continue
		}
		if w.want != w.open && (w.want || !live || known) {
			out = append(out, w)
		}
	}
	return out, nil
}

func (c *Controllers) routeDiagnosis(ctx context.Context, w routeWork) {
	o := w.r.Route
	if w.want {
		c.openOn(ctx, c.k.Route, o, store.Object{}, false, "R0212", map[string]string{"route": w.r.Path, "node": w.r.Node, "gateway": w.r.Gateway})
		return
	}
	reason, why := "ready", "the node's agent supports sign-in, or the route no longer needs it"
	if o.State != store.Live {
		reason, why = "retired", "deleted"
	}
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
		Reason: fmt.Sprintf("route %s: %s; R0212 ends", w.r.Path, why),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "diagnosis", ID: w.diag.ID, Prev: w.diag.Rev, Fields: map[string]json.RawMessage{
			"state": raw("ended"), "end_reason": raw(reason)}}}}
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return
	}
	c.decide(ctx, v, signInP, d)
}
