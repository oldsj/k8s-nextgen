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
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// controller:sign-in (plans/c4-sign-in.md, D6 and D8; plans/controllers.md, slice 5). It runs
// on the runtime, for one object at a time: an identity provider, a route, a gateway or a
// sign_in. The last two are the built-in sign-in's (plans/first-fifteen-minutes.md, slice 7):
//   - a gateway with a sign-in host: the sign-in key exists, as step 1 below writes it, with no
//     identity provider needed;
//   - a sign_in: the nodes are sent the change at once (a kick of the sessions), and again at
//     its end, a due on the wall clock, so that a gateway stops being sent it then. The object
//     is not deleted: it is its person's, and its person's next admit or end deletes it.
//
// For an identity provider, in this order, one step an invocation:
//
//  1. The sign-in key. While an identity provider is declared, the secret sign-in-key in the
//     root tenant has version 1 + the provider's key_rotations. The controller writes one new
//     version, 48 bytes from the system's random source, until it does. Raising key_rotations
//     by one is how a person rotates the key. The controller is the secret's writer, so nobody
//     else can set, reveal or destroy it. No version is ever destroyed here. The write is a
//     changeset of the secret, not a decision: the secret's change invokes the controller
//     again.
//  2. The provider's description and keys, a job with a step outside the store. Its step
//     record is the provider_metadata decision: what was read, and what cannot be observed
//     afterwards, which is the provider's revision at the last attempt, the failed attempts
//     in a row, the last error and the next attempt's due time. What the issuer serves is
//     read again, never kept as known. An attempt is due:
//     - when no record exists;
//     - when the provider changed since the last attempt (attempt_rev), which ends a backoff
//     at once;
//     - after a failure, at due_ms on the running clock: Backoff (1 min), doubling to
//     BackoffCap (1 h);
//     - after a read that passed, one check period (10 min) after the record's last entry,
//     then every period: a due time of the third form. A read that finds what is recorded
//     writes nothing.
//     A failed read opens the provider's diagnosis and keeps what was read before. There is
//     no failed state: the record carries the last error and the next due time.
//
// For a route: a signed-in route whose gateway's node runs an agent that does not enforce
// sign-in is not sent to it (session/signin.go); the controller opens R0212 on the route, and
// ends it when the node's agent does, or the route changes.
//
// The function reads the running clock only to compare it with a due time the store holds.
// Between invocations it keeps nothing.
//
// A restored control plane that is held (restore.Held) takes neither outside step for a
// provider: it returns a wait until a person says it is the live one, and the lift invokes
// it. A route's R0212 reads the store and the nodes' sessions only, and is decided all the
// same.

// SignInOptions are the sign-in controller's settings; it acts when Secrets is set.
type SignInOptions struct {
	Secrets SecretStore
	// Refresh is how long a passed check stands: the check period. Zero is the period the
	// controller's declaration states, 10 min.
	Refresh time.Duration
	// Backoff is the first wait after a failed check, doubling to BackoffCap; defaults 1 min, 1 h.
	Backoff, BackoffCap time.Duration
	// AllowLoopback lets the issuer be a loopback address: a test hook, for a test provider on
	// the control plane's own machine. Without it a loopback address is never connected to.
	AllowLoopback bool
}

var signInP = authz.Principal{Controller: admission.SignIn}

// signInMadeField is a sign-in's made time, which controller:sign-in reads since release 11.
var signInMadeField = kinds.ReadField{Kind: "sign_in", Name: "made"}

// signInOptions are the settings with their defaults.
func (c *Controllers) signInOptions(ctl *controller) SignInOptions {
	o := c.o.SignIn
	if o.Refresh == 0 {
		o.Refresh = kinds.IssuerPeriodMs * time.Millisecond
		for _, ch := range ctl.decl.Checks {
			if ch.System == "issuer" {
				o.Refresh = time.Duration(ch.PeriodMs) * time.Millisecond
			}
		}
	}
	if o.Backoff == 0 {
		o.Backoff = time.Minute
	}
	if o.BackoffCap == 0 {
		o.BackoffCap = time.Hour
	}
	return o
}

// reconcileSignIn is controller:sign-in for one object.
func (c *Controllers) reconcileSignIn(in *invocation) error {
	kr, err := c.kindRev(in.v, in.o.KindRev)
	if err != nil {
		return err
	}
	switch kr.Name {
	case "route":
		return c.signInRoute(in)
	case "gateway":
		return c.signInGateway(in)
	case "sign_in":
		return c.signInEntry(in, kr)
	}
	return c.signInProvider(in, kr)
}

// wall is the wall clock as the controller's function reads it: a what-if's one reading of
// it, or the clock.
func (in *invocation) wall() time.Time {
	if in.reading != nil {
		return in.reading.wall
	}
	return time.Now()
}

// kick sends each node's set again now, not at its next keepalive: from an invocation that is
// applied, never from one evaluated for explain or a what-if.
func (in *invocation) kick() {
	if in.dry == nil && in.reading == nil && in.c.o.Sessions != nil {
		in.c.o.Sessions.Kick()
	}
}

// signInGateway is the controller for one gateway (plans/first-fifteen-minutes.md, slice 7):
// a gateway with a sign-in host has a sign-in key to derive its keys from, for the built-in
// sign-in, whether or not an identity provider is declared. While none is, nothing else makes
// the key. The key is written as in step 1 of an identity provider, one version, and only when
// the control plane has no usable key; a rotation is still an identity provider's
// key_rotations.
func (c *Controllers) signInGateway(in *invocation) error {
	k, v, o := c.k, in.v, in.o
	if o.State != store.Live {
		return in.nothing("gateway %s is deleted", o.Name)
	}
	host := view.FStr(k.Gateway, o, kinds.GatewaySignInHost)
	if host == "" {
		return in.nothing("gateway %s has no sign-in host, so it needs no sign-in key", o.Name)
	}
	opt := c.signInOptions(in.ctl)
	if opt.Secrets == nil {
		return in.nothing("this control plane has no secret provider, so it keeps no sign-in key")
	}
	if held, _ := restore.Held(); held && (in.dry != nil || c.held("sign-in")) {
		return in.waitLive("until a person says this control plane is the live one: it was restored from a backup, and until then it writes no sign-in key")
	}
	key := view.ReadSignInKey(v, k, derive.SignInKeySecret)
	if key.Usable() {
		return in.nothing("gateway %s has sign-in host %s, and the sign-in key is at version %d", o.Name, host, key.Latest)
	}
	if key.Exists && key.Foreign && len(key.ForeignLive) > 0 {
		return in.waitRead("secret", "versions", "for each version of secret %s that %s wrote to be destroyed: a key someone chose is never used, and gateway %s is sent no sign-in meanwhile",
			derive.SignInKeySecret, key.Writer, o.Name)
	}
	return c.writeSignInKey(in, key, key.Latest+1, fmt.Sprintf("gateway %s has sign-in host %s", o.Name, host))
}

// writeSignInKey writes version key.Latest+1 of the sign-in key, where want is the version the
// key is to reach and why says who asked. The key is one secret for every provider and gateway,
// and two of them are two invocations that may run at once. One writes at a time, and reads the
// key again first: when another invocation wrote the version meanwhile, its entry invokes this
// one again.
func (c *Controllers) writeSignInKey(in *invocation, key view.SignInKey, want int64, why string) error {
	if !in.outside("write version %d of the sign-in key, secret %s in the root tenant, which is to be at version %d (%s): %d random bytes, shown to nobody",
		key.Latest+1, derive.SignInKeySecret, want, why, derive.SignInKeyBytes) {
		return nil
	}
	opt := c.signInOptions(in.ctl)
	in.v.Close() // the secret's changeset needs a reader
	c.signInKeyMu.Lock()
	defer c.signInKeyMu.Unlock()
	fresh, err := c.o.Store.Read(in.ctx, c.o.Budget)
	if err != nil {
		return err
	}
	now := view.ReadSignInKey(fresh, c.k, derive.SignInKeySecret)
	fresh.Close()
	if now.Latest != key.Latest {
		return nil
	}
	b := make([]byte, derive.SignInKeyBytes)
	if _, err := rand.Read(b); err != nil {
		return err
	}
	text := []byte(base64.StdEncoding.EncodeToString(b))
	clear(b)
	n, err := opt.Secrets.Write(in.ctx, signInP, "root", derive.SignInKeySecret, text)
	clear(text)
	if err != nil {
		c.o.Logf("controller:sign-in: the sign-in key: %v", err)
		return fmt.Errorf("the sign-in key was not written: %w", err)
	}
	c.o.Logf("controller:sign-in: the sign-in key, secret %s, is at version %d of %d (%d random bytes; the value is shown to nobody)",
		derive.SignInKeySecret, n, want, derive.SignInKeyBytes)
	return nil // the secret's change invokes this controller again
}

// signInEntry is the controller for one sign_in (plans/first-fifteen-minutes.md, decision 6):
// the gateways are sent the set of live sign-ins again when one is made, and at its end, so a
// node holds a new one within a second and drops an ended one at once. A sign-in past its end
// is not sent (view.LiveSignIns); its object stays until its person admits again or ends it,
// since only its writer may delete it. A deleted one is kicked by the feed's tombstone.
func (c *Controllers) signInEntry(in *invocation, kr kinds.KindRev) error {
	o := in.o
	if o.State != store.Live {
		return in.nothing("sign-in %s is deleted, and its gateways are sent the set without it", o.ID)
	}
	ends, now := view.SignInEnds(kr, o), in.wall()
	in.kick()
	if !now.Before(ends) {
		return in.nothing("sign-in %s ended at %s, and its gateways are sent the set without it; its person's next admit deletes it, or `nextgen sign-in end %s`",
			o.ID, ends.UTC().Format(time.RFC3339), o.ID)
	}
	// The code's end (plans/first-fifteen-minutes.md, "Build log: sign1", F3): its gateways
	// are sent the code for view.SignInCodeFor after the admit, then the sign-in without it.
	// This is a due and a kick, not a write. It is computed from made, which the declaration
	// reads since release 11, as view.LiveSignIns computes it, so a sign-in whose life was
	// shortened has the same due. A made time that does not parse sends no code, and has no due.
	made, err := time.Parse(time.RFC3339, view.FStr(kr, o, signInMadeField))
	if codeEnds := made.Add(view.SignInCodeFor()); err == nil && now.Before(codeEnds) && codeEnds.Before(ends) {
		in.waitUntil(time.Duration(in.running())+codeEnds.Sub(now), "sign_in", "ends", "field",
			fmt.Sprintf("sign-in %s's code is sent until %s, and its gateways are then sent the sign-in without it, until its end at %s",
				o.ID, codeEnds.UTC().Format(time.RFC3339), ends.UTC().Format(time.RFC3339)))
		return nil
	}
	in.waitUntil(time.Duration(in.running())+ends.Sub(now), "sign_in", "ends", "field",
		fmt.Sprintf("sign-in %s ends at %s, and its gateways are then sent the set without it", o.ID, ends.UTC().Format(time.RFC3339)))
	return nil
}

// endDiagnosis is the row that ends an open diagnosis.
func endDiagnosis(d store.Object, reason string) admission.DecisionRow {
	return admission.DecisionRow{Op: "update", Kind: "diagnosis", ID: d.ID, Prev: d.Rev,
		Fields: map[string]json.RawMessage{"state": raw("ended"), "end_reason": raw(reason)}}
}

// signInProvider is the controller for one identity provider.
func (c *Controllers) signInProvider(in *invocation, kr kinds.KindRev) error {
	k, v, o := c.k, in.v, in.o
	name := o.Name
	meta, has, err := view.ProviderMetadata(v, k, o.ID)
	if err != nil {
		return err
	}
	dg, open, err := view.OpenDiagnosis(v, k, o.ID)
	if err != nil {
		return err
	}
	code := ""
	if open {
		code = view.Str(k.Diagnosis, dg, "code")
	}
	if o.State != store.Live {
		// A deleted provider is read no more: its diagnosis ends, and nothing then holds it.
		if !open {
			return in.nothing("identity provider %s is deleted, and no diagnosis is open on it", name)
		}
		return in.decide(admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
			Reason: fmt.Sprintf("identity provider %s: deleted; %s ends", name, code),
			Rows:   []admission.DecisionRow{endDiagnosis(dg, "retired")}})
	}
	opt := c.signInOptions(in.ctl)
	if opt.Secrets == nil {
		return in.nothing("this control plane has no secret provider, so it keeps no sign-in key and reads no identity provider")
	}
	// The hold is logged once, by an invocation and not by an evaluation for explain.
	if held, _ := restore.Held(); held && (in.dry != nil || c.held("sign-in")) {
		return in.waitLive("until a person says this control plane is the live one: it was restored from a backup, and until then it reads no identity provider and writes no sign-in key")
	}
	issuer, ca := view.FStr(kr, o, kinds.ProviderIssuer), view.FStr(kr, o, kinds.ProviderCA)
	rotations := view.FInt(kr, o, kinds.ProviderKeyRotations)

	// 1. The sign-in key. A secret of its name that the controller did not make is never
	// used and never written to while a version someone chose still has a value: R0606
	// says how to clear it. Once every such version is destroyed the controller takes the
	// name over (admission, adopts) and writes its own versions after them.
	key := view.ReadSignInKey(v, k, derive.SignInKeySecret)
	if key.Exists && key.Foreign && len(key.ForeignLive) > 0 {
		if code == "R0606" {
			return in.waitRead("secret", "versions", "for each version of secret %s that %s wrote to be destroyed: R0606 is open, and the provider is not read meanwhile",
				derive.SignInKeySecret, key.Writer)
		}
		vs := make([]string, len(key.ForeignLive))
		for i, n := range key.ForeignLive {
			vs[i] = strconv.FormatInt(n, 10)
		}
		return in.decide(c.openOn(k.IdentityProvider, o, dg, open, "R0606", map[string]string{"provider": name,
			"secret": derive.SignInKeySecret, "writer": key.Writer, "versions": strings.Join(vs, ", "),
			"state": "signed-in routes answer 503 until the control plane has a key of its own"}))
	}
	// One new version an invocation until the latest is the controller's own and at
	// base + 1 + key_rotations, where base is the last version it did not write. Plan lets
	// key_rotations rise by one a change, so this is one write for each change.
	if want := key.Base + 1 + rotations; key.Latest < want {
		return c.writeSignInKey(in, key, want, "identity provider "+name+"'s key_rotations")
	}
	if code == "R0606" {
		return in.decide(admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
			Reason: fmt.Sprintf("identity provider %s: no version of secret %s that someone else wrote still has a value, and the control plane's own key is at version %d; R0606 ends",
				name, derive.SignInKeySecret, key.Latest),
			Rows: []admission.DecisionRow{endDiagnosis(dg, "ready")}})
	}

	// 2. The provider's description and keys: is an attempt due?
	rev := o.Rev.String()
	docURL := strings.TrimSuffix(issuer, "/") + "/.well-known/openid-configuration"
	now := time.Duration(in.running())
	var anchor int64 // the running time of the record's last entry, in ms
	if has {
		if anchor, err = v.RunningAt(meta.Object.Index); err != nil {
			return err
		}
	}
	why := ""
	switch {
	case !has:
		why = "no read of it is recorded"
	case meta.AttemptRev != rev:
		why = fmt.Sprintf("the provider is at revision %s, and the last attempt was for revision %s", rev, meta.AttemptRev)
	case meta.DueMs > 0:
		// The backoff after a failed read: a field of the record, on the running clock.
		if due := time.Duration(meta.DueMs) * time.Millisecond; now < due {
			in.waitUntil(due, "provider_metadata", "due_ms", "field",
				fmt.Sprintf("identity provider %s: %s is read again after %d failed attempts in a row; the last error: %s", name, docURL, meta.Failures, meta.LastError))
			return nil
		}
		why = fmt.Sprintf("the backoff after %d failed attempts in a row has passed", meta.Failures)
	default:
		// The check period after a read that passed: the record's last entry plus whole periods.
		next, passed := in.period(anchor, opt.Refresh, "provider_metadata", "")
		if !passed {
			in.waitUntil(next, "provider_metadata", "", "period",
				fmt.Sprintf("identity provider %s: %s is read again every %s from the record's last entry; a read that finds what is recorded writes nothing", name, docURL, opt.Refresh))
			return nil
		}
		why = fmt.Sprintf("the check period of %s has passed", opt.Refresh)
	}
	if !in.outside("read %s and the issuer's keys: %s", docURL, why) {
		return nil
	}

	// The attempt: the one step outside the store. No view is held open across it.
	in.v.Close()
	cctx, cancel := context.WithTimeout(in.ctx, 3*providerTimeout)
	read, fault := readProvider(cctx, issuer, ca, opt.AllowLoopback)
	cancel()
	c.issuerReads.Add(1)
	if in.ctx.Err() != nil {
		return nil
	}
	now = time.Duration(in.running())
	d := admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID}
	record := func(fields map[string]json.RawMessage) {
		fields["attempt_rev"] = raw(rev)
		row := admission.DecisionRow{Op: "update", Kind: "provider_metadata", ID: meta.Object.ID, Prev: meta.Object.Rev, Fields: fields}
		if !has {
			fields["provider"] = raw(o.ID.String())
			row = admission.DecisionRow{Op: "insert", Kind: "provider_metadata", Name: name, Fields: fields}
		}
		d.Rows = append(d.Rows, row)
	}
	if fault != nil {
		// A failed read never ends the job: the record takes the failures in a row, the last
		// error and the next due time, and what was read before stays.
		failures := int64(1)
		if has && meta.AttemptRev == rev {
			failures = meta.Failures + 1
		}
		wait := opt.Backoff
		for i := int64(1); i < failures && wait < opt.BackoffCap; i++ {
			wait *= 2
		}
		wait = min(wait, opt.BackoffCap)
		due := now + wait
		c.o.Logf("controller:sign-in: identity provider %s: %v; failure %d in a row, next check in %s", name, fault, failures, wait)
		// last_error is the diagnosis's own words: nothing a connection attempt returned,
		// which goes to the log only (providerFault.detail).
		record(map[string]json.RawMessage{"failures": raw(failures), "last_error": raw(clip(fault.say(), 1000)), "due_ms": raw(due.Milliseconds()),
			"waiting_on": raw(clip(fmt.Sprintf("the next read of %s, due at %d ms on the running clock, %s after failed attempt %d in a row: %s",
				docURL, due.Milliseconds(), wait, failures, fault.say()), 1000))})
		d.Reason = fmt.Sprintf("identity provider %s: %s", name, fault.say())
		// The fault's diagnosis, replacing an open one with another code, or one opened for an
		// earlier revision of the object: its facts name the issuer of that revision. The same
		// code open for this revision stands, with the facts of the first failure.
		if !(open && code == fault.code && view.Str(k.Diagnosis, dg, "target_rev") == rev) {
			facts := map[string]string{"provider": name, "state": "signed-in routes on its gateways answer 503 until this passes"}
			if has && meta.Read() && meta.Issuer == issuer {
				facts["state"] = "its gateways keep using what was read at " + meta.CheckedAt
			}
			for fk, fv := range fault.facts {
				facts[fk] = fv
			}
			od := c.openOn(k.IdentityProvider, o, dg, open, fault.code, facts)
			d.Rows, d.Reason = append(d.Rows, od.Rows...), od.Reason
		}
		d.Reason = clip(fmt.Sprintf("%s; failure %d in a row, read again in %s", clip(d.Reason, admission.MaxReason-60), failures, wait), admission.MaxReason)
		if err := in.decide(d); err != nil {
			return err
		}
		// The decision's entry changes the record, which invokes the controller again, and
		// that invocation registers the due time from the record. It is registered here too,
		// so that the job is never without one.
		in.waitUntil(due, "provider_metadata", "due_ms", "field",
			fmt.Sprintf("identity provider %s: %s is read again after %d failed attempts in a row; the last error: %s", name, docURL, failures, clip(fault.say(), 1000)))
		return nil
	}
	for _, dr := range read.Dropped {
		c.o.Logf("controller:sign-in: identity provider %s: not kept: %s", name, dr)
	}

	// A read that passed. The record is written when its content differs from what is
	// recorded, when it ends a run of failures, or when the provider changed since the last
	// attempt. Otherwise nothing is written, and the next check is one period on.
	m := meta
	same := has && m.Read() && m.Issuer == read.Issuer && m.AuthorizationEndpoint == read.AuthorizationEndpoint && m.TokenEndpoint == read.TokenEndpoint &&
		m.EndSessionEndpoint == read.EndSessionEndpoint && m.JWKSURI == read.JWKSURI && m.TokenAuth == read.TokenAuth && m.PKCE == read.PKCE &&
		m.JWKS == read.JWKS && slices.Equal(m.Algs, read.Algs) && slices.Equal(m.Scopes, read.Scopes)
	if same && !open && m.AttemptRev == rev && m.Failures == 0 && m.DueMs == 0 {
		next, _ := in.period(anchor, opt.Refresh, "provider_metadata", "")
		in.waitUntil(next, "provider_metadata", "", "period",
			fmt.Sprintf("identity provider %s: %s is read again every %s from the record's last entry; a read that finds what is recorded writes nothing", name, docURL, opt.Refresh))
		return nil
	}
	fields := map[string]json.RawMessage{"failures": raw(0), "last_error": raw(""), "due_ms": raw(0),
		"waiting_on": raw(clip(fmt.Sprintf("the next read of %s, one check period (%s) after this record's last entry, then every period: the issuer has no change feed",
			docURL, opt.Refresh), 1000))}
	if same {
		d.Reason = fmt.Sprintf("identity provider %s: read again, and it is as recorded at %s", name, m.CheckedAt)
	} else {
		var keys struct {
			Keys []json.RawMessage `json:"keys"`
		}
		json.Unmarshal([]byte(read.JWKS), &keys)
		for fk, fv := range map[string]any{"issuer": read.Issuer, "authorization_endpoint": read.AuthorizationEndpoint,
			"token_endpoint": read.TokenEndpoint, "end_session_endpoint": read.EndSessionEndpoint, "jwks_uri": read.JWKSURI,
			"token_auth": read.TokenAuth, "algs": read.Algs, "scopes": read.Scopes, "pkce": read.PKCE, "jwks": read.JWKS,
			"jwks_sha256": read.JWKSSHA256, "checked_at": time.Now().UTC().Format(time.RFC3339)} {
			fields[fk] = raw(fv)
		}
		d.Reason = fmt.Sprintf("identity provider %s: read %s: %d public signing keys (%d bytes, sha256 %s), ID tokens signed with %s, token endpoint auth %s, PKCE %s",
			name, read.Issuer, len(keys.Keys), len(read.JWKS), read.JWKSSHA256[:12], strings.Join(read.Algs, " "), read.TokenAuth, read.PKCE)
	}
	record(fields)
	if has && m.Failures > 0 {
		d.Reason += fmt.Sprintf("; %d failed attempts in a row end", m.Failures)
	}
	if open {
		d.Rows = append(d.Rows, endDiagnosis(dg, "ready"))
		d.Reason += "; " + code + " ends"
	}
	d.Reason = clip(d.Reason, admission.MaxReason)
	if err := in.decide(d); err != nil {
		return err
	}
	// As after a failure: the entry invokes the controller again, and the next check is
	// registered here too, one period from now.
	in.waitUntil(time.Duration(in.running())+opt.Refresh, "provider_metadata", "", "period",
		fmt.Sprintf("identity provider %s: %s is read again every %s from the record's last entry; a read that finds what is recorded writes nothing", name, docURL, opt.Refresh))
	return nil
}

// openOn is the decision that opens code on a declared object, replacing its open diagnosis
// if it has one.
func (c *Controllers) openOn(kr kinds.KindRev, o, open store.Object, isOpen bool, code string, facts map[string]string) admission.Decision {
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
	return d
}

// enforcesSignIn says whether a node's agent enforces sign-in, as its session says. known is
// false for a node with no session since the control plane started. It is an observation:
// a node's session that opens or ends invokes the controller for the route again.
func (in *invocation) enforcesSignIn(node string) (known, enforces bool) {
	in.observe("node.session", "sessions")
	return in.c.o.Sessions.EnforcesSignIn(node)
}

// signInRoute is the controller for one route: R0212 is open on a live signed-in route whose
// gateway's node has a session with an agent that does not enforce sign-in; it ends when the
// route is public, deleted, on another gateway, or the node's agent enforces it. A node with
// no session since the control plane started changes nothing: nothing is known of its agent,
// and it is sent nothing.
func (c *Controllers) signInRoute(in *invocation) error {
	k, v, o := c.k, in.v, in.o
	dg, open, err := view.OpenDiagnosis(v, k, o.ID)
	if err != nil {
		return err
	}
	if open && view.Str(k.Diagnosis, dg, "code") != "R0212" {
		return in.nothing("route %s has another diagnosis open, %s", o.Name, view.Str(k.Diagnosis, dg, "code"))
	}
	t, err := v.TenantByID(o.Tenant)
	if err != nil {
		return err
	}
	path := strings.TrimPrefix(t.Path+"/", kinds.RootTenant+"/") + o.Name
	ends := func(reason, why string) error {
		return in.decide(admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID,
			Reason: fmt.Sprintf("route %s: %s; R0212 ends", path, why),
			Rows:   []admission.DecisionRow{endDiagnosis(dg, reason)}})
	}
	if o.State != store.Live {
		if open {
			return ends("retired", "deleted")
		}
		return in.nothing("route %s is deleted, and R0212 is not open on it", path)
	}
	const noNeed = "the node's agent supports sign-in, or the route no longer needs it"
	who := view.FStr(k.Route, o, kinds.RouteWho)
	if who != "signed-in" && who != "members" { // a members route needs sign-in too (slice 7)
		if open {
			return ends("ready", noNeed)
		}
		return in.nothing("route %s is who %s: it needs no sign-in", path, who)
	}
	gw := view.FStr(k.Route, o, kinds.RouteGateway)
	if gw == "" {
		// The tenant's default gateway.
		if to, err := v.Object(t.Parent, k.Tenant.Kind, t.Path[strings.LastIndex(t.Path, "/")+1:]); err == nil {
			gw = view.FStr(k.Tenant, to, kinds.TenantGateway)
		}
	}
	node := ""
	if g, err := v.Object(k.Root, k.Gateway.Kind, gw); err == nil && gw != "" {
		node = view.FStr(k.Gateway, g, kinds.GatewayNode)
	}
	if node == "" {
		if open {
			return ends("ready", noNeed)
		}
		return in.waitRead("gateway", "node", "for route %s to have a gateway with a node: gateway %q has none", path, gw)
	}
	known, enforces := in.enforcesSignIn(node)
	switch {
	case !known:
		return in.waitObs("node.session", "for node %s, which serves gateway %s, to open a session: nothing is known of its agent since this control plane started", node, gw)
	case !enforces && !open:
		return in.decide(c.openOn(k.Route, o, store.Object{}, false, "R0212", map[string]string{"route": path, "node": node, "gateway": gw}))
	case enforces && open:
		return ends("ready", noNeed)
	case open:
		return in.waitObs("node.session", "for node %s to run an agent that enforces sign-in: R0212 is open, and route %s is not sent to it", node, path)
	}
	return in.nothing("node %s, which serves gateway %s, enforces sign-in: route %s is sent to it", node, gw, path)
}
