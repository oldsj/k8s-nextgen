package view

import (
	"cmp"
	"os"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/nodeproto"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Sign-in at the gateway (plans/c4-sign-in.md): the reads the control plane's parts share.
// Nothing here holds a secret's value: the session reads the client secret and the sign-in
// key from the secret provider as it sends.

// Provider is an identity provider object's fields.
type Provider struct {
	Object        store.Object
	Issuer        string
	ClientID      string
	Secret        string // the secret that holds the client secret, in the root tenant
	SecretField   string
	SecretVersion int64 // the version recorded for the provider; 0 when none is
	CA            string
	NameClaim     string
	SignedInForMs int64
	KeyRotations  int64
}

// ReadProvider reads an identity provider object of kind revision kr.
func ReadProvider(kr kinds.KindRev, o store.Object) Provider {
	p := Provider{Object: o, Issuer: FStr(kr, o, kinds.ProviderIssuer), ClientID: FStr(kr, o, kinds.ProviderClientID),
		Secret: FStr(kr, o, kinds.ProviderClientSecret), SecretField: FStr(kr, o, kinds.ProviderSecretField),
		CA: FStr(kr, o, kinds.ProviderCA), NameClaim: FStr(kr, o, kinds.ProviderNameClaim),
		SignedInForMs: FInt(kr, o, kinds.ProviderSignedInFor), KeyRotations: FInt(kr, o, kinds.ProviderKeyRotations)}
	rec := map[string]int64{}
	FJSON(kr, o, kinds.ProviderSecretVers, &rec)
	p.SecretVersion = rec[p.Secret]
	return p
}

// Providers lists the live identity providers, by name. Plan allows one.
func Providers(v store.View, k Kinds) ([]Provider, error) {
	objs, err := store.ListAll(v, k.Root, k.IdentityProvider.Kind)
	if err != nil {
		return nil, err
	}
	var out []Provider
	for _, o := range objs {
		if o.State != store.Live {
			continue
		}
		kr, err := v.KindRev(o.KindRev)
		if err != nil {
			return nil, err
		}
		out = append(out, ReadProvider(kr, o))
	}
	return out, nil
}

// Metadata is a provider_metadata decision: what the provider said about itself when the
// sign-in controller last read it. All of it is public.
type Metadata struct {
	Object                store.Object
	Issuer                string
	AuthorizationEndpoint string
	TokenEndpoint         string
	EndSessionEndpoint    string
	JWKSURI               string
	TokenAuth             string
	Algs, Scopes          []string
	PKCE                  string
	JWKS, JWKSSHA256      string
	CheckedAt             string
	// The step record of the read (plans/controllers.md, slice 5): the provider's revision at
	// the last attempt, the failed attempts in a row, the last one's diagnosis, the next
	// attempt after a failure in ms on the running clock, and what the job waits for.
	AttemptRev string
	Failures   int64
	LastError  string
	DueMs      int64
	WaitingOn  string
}

// Read says whether the record holds a description that was read. A record with no issuer
// is a first attempt that has not passed, and nothing is served from it.
func (m Metadata) Read() bool { return m.Issuer != "" }

// ProviderMetadata is the provider's live provider_metadata decision, if it has one.
func ProviderMetadata(v store.View, k Kinds, provider ident.ID) (Metadata, bool, error) {
	recs, err := v.ByIndex(k.ProviderMetadata.Kind, kinds.StrValue(provider.String()))
	if err != nil {
		return Metadata{}, false, err
	}
	kr := k.ProviderMetadata
	for _, r := range recs {
		if r.State != store.Live {
			continue
		}
		m := Metadata{Object: r, Issuer: Str(kr, r, "issuer"), AuthorizationEndpoint: Str(kr, r, "authorization_endpoint"),
			TokenEndpoint: Str(kr, r, "token_endpoint"), EndSessionEndpoint: Str(kr, r, "end_session_endpoint"),
			JWKSURI: Str(kr, r, "jwks_uri"), TokenAuth: Str(kr, r, "token_auth"), PKCE: Str(kr, r, "pkce"),
			JWKS: Str(kr, r, "jwks"), JWKSSHA256: Str(kr, r, "jwks_sha256"), CheckedAt: Str(kr, r, "checked_at"),
			AttemptRev: Str(kr, r, "attempt_rev"), Failures: Int(kr, r, "failures"), LastError: Str(kr, r, "last_error"),
			DueMs: Int(kr, r, "due_ms"), WaitingOn: Str(kr, r, "waiting_on"),
			Algs: []string{}, Scopes: []string{}}
		JSON(kr, r, "algs", &m.Algs)
		JSON(kr, r, "scopes", &m.Scopes)
		return m, true, nil
	}
	return Metadata{}, false, nil
}

// SignInRef is one gateway's sign-in as the store has it: everything a node is sent but the
// client secret and the gateway keys, which the session adds from the secret provider.
type SignInRef struct {
	SignIn        nodeproto.SignIn // ClientSecret and Keys empty
	GatewayID     ident.ID         // what the gateway's keys are derived for
	Secret, Field string           // the client secret: a secret in the root tenant, and its field
	Version       int64            // the version recorded for the provider
}

// SignIns lists the sign-in of each gateway in gws that needs one and can have it. With an
// identity provider declared:
//   - the gateway has a sign-in host and at least one route with who signed-in;
//   - one identity provider is declared;
//   - its check has passed for the issuer it declares now: a provider_metadata decision
//     whose issuer is the declared one. A decision read for another issuer is not used, and
//     neither is a record with no issuer, which is a first attempt that has not passed.
//
// With none declared, the built-in sign-in (plans/first-fifteen-minutes.md, slice 7): a
// gateway with a sign-in host and a route with who signed-in or members is sent an entry in
// mode built-in, with the live sign-ins (LiveSignIns) and no client secret. A members route
// with a provider declared has no entry of its own: nobody the provider signs in is a member.
//
// A gateway with a signed-in route and no entry answers 503 on that route. Domain is left
// empty: the caller fills it with the certificate that serves the sign-in host.
func SignIns(v store.View, k Kinds, gws []nodeproto.Gateway) ([]SignInRef, error) {
	out := []SignInRef{}
	needs, builtIn := false, false
	for _, g := range gws {
		needs = needs || slices.ContainsFunc(g.Routes, func(r nodeproto.Route) bool { return r.Who == "signed-in" })
		builtIn = builtIn || slices.ContainsFunc(g.Routes, func(r nodeproto.Route) bool { return r.Who == "signed-in" || r.Who == "members" })
	}
	if !builtIn {
		return out, nil
	}
	ps, err := Providers(v, k)
	if err == nil && len(ps) == 0 {
		return builtInSignIns(v, k, gws)
	}
	if err != nil || len(ps) != 1 || !needs {
		return out, err
	}
	p := ps[0]
	m, ok, err := ProviderMetadata(v, k, p.Object.ID)
	if err != nil || !ok || !m.Read() || m.Issuer != p.Issuer || p.SecretVersion == 0 {
		return out, err
	}
	for _, g := range gws {
		if !slices.ContainsFunc(g.Routes, func(r nodeproto.Route) bool { return r.Who == "signed-in" }) {
			continue
		}
		o, err := v.Object(k.Root, k.Gateway.Kind, g.Name)
		if err != nil {
			continue
		}
		host := FStr(k.Gateway, o, kinds.GatewaySignInHost)
		if host == "" {
			continue
		}
		out = append(out, SignInRef{GatewayID: o.ID, Secret: p.Secret, Field: p.SecretField, Version: p.SecretVersion,
			SignIn: nodeproto.SignIn{Gateway: g.Name, Host: host, Provider: p.Object.Name, Issuer: p.Issuer, ClientID: p.ClientID,
				TokenAuth: m.TokenAuth, AuthorizationEndpoint: m.AuthorizationEndpoint, TokenEndpoint: m.TokenEndpoint,
				EndSessionEndpoint: m.EndSessionEndpoint, Scopes: m.Scopes, Algs: m.Algs, JWKS: m.JWKS, CAPEM: p.CA,
				NameClaim: p.NameClaim, SignedInForMs: p.SignedInForMs, Keys: []nodeproto.SignInKey{}}})
	}
	slices.SortFunc(out, func(a, b SignInRef) int { return strings.Compare(a.SignIn.Gateway, b.SignIn.Gateway) })
	return out, nil
}

// builtInSignIns is SignIns with no identity provider declared: one entry in mode built-in for
// each gateway with a sign-in host and a signed-in or members route. Every entry carries every
// live sign-in: a sign_in names no gateway, and a code matches only at the gateway whose key
// derived it. A sign-in carries its code for its first SignInCodeFor only (LiveSignIns).
func builtInSignIns(v store.View, k Kinds, gws []nodeproto.Gateway) ([]SignInRef, error) {
	out := []SignInRef{}
	var live []nodeproto.LiveSignIn // read once, for the first gateway that has an entry
	for _, g := range gws {
		if !slices.ContainsFunc(g.Routes, func(r nodeproto.Route) bool { return r.Who == "signed-in" || r.Who == "members" }) {
			continue
		}
		o, err := v.Object(k.Root, k.Gateway.Kind, g.Name)
		if err != nil {
			continue
		}
		host := FStr(k.Gateway, o, kinds.GatewaySignInHost)
		if host == "" {
			continue
		}
		if live == nil {
			if live, err = LiveSignIns(v, k, time.Now()); err != nil {
				return out, err
			}
		}
		out = append(out, SignInRef{GatewayID: o.ID, SignIn: nodeproto.SignIn{Gateway: g.Name, Host: host,
			SignedInForMs: derive.SignInLifetimeMs, Keys: []nodeproto.SignInKey{}, Scopes: []string{}, Algs: []string{},
			BuiltIn: &nodeproto.BuiltInSignIn{Live: live}}})
	}
	slices.SortFunc(out, func(a, b SignInRef) int { return strings.Compare(a.SignIn.Gateway, b.SignIn.Gateway) })
	return out, nil
}

// The sign_in kind's fields (plans/release-10-shapes.md). The kind is the release's as a whole
// in kinds.ReleaseReads, so no change to any of its fields is admitted, and these are read by
// name here.
var (
	signInPerson = kinds.ReadField{Kind: "sign_in", Name: "person"}
	signInCode   = kinds.ReadField{Kind: "sign_in", Name: "code"}
	signInMade   = kinds.ReadField{Kind: "sign_in", Name: "made"}
	signInEnds   = kinds.ReadField{Kind: "sign_in", Name: "ends"}
)

// SignInRecord is one sign_in object: a browser a person admitted.
type SignInRecord struct {
	Object     store.Object
	Person     ident.ID
	PersonName string // as ActorName shows it: "owner", or "owner (retired)"
	Code       string
	Made, Ends time.Time
	By         string // who wrote it, as ActorName shows it
}

// Live says whether the sign-in is live at now: its object is, and its end has not come.
func (s SignInRecord) Live(now time.Time) bool {
	return s.Object.State == store.Live && now.Before(s.Ends)
}

// ReadSignIn reads a sign_in object of kind revision kr.
func ReadSignIn(v store.View, kr kinds.KindRev, o store.Object) SignInRecord {
	s := SignInRecord{Object: o, Code: FStr(kr, o, signInCode), By: v.ActorName(o.Writer)}
	s.Person, _ = ident.Parse(FStr(kr, o, signInPerson))
	s.PersonName = v.ActorName(s.Person)
	s.Made, _ = time.Parse(time.RFC3339, FStr(kr, o, signInMade))
	s.Ends, _ = time.Parse(time.RFC3339, FStr(kr, o, signInEnds)) // one that does not parse has ended
	return s
}

// SignInEnds is a sign_in object's end, the one field controller:sign-in reads. An end that
// does not parse is the zero time: the sign-in has ended.
func SignInEnds(kr kinds.KindRev, o store.Object) time.Time {
	t, _ := time.Parse(time.RFC3339, FStr(kr, o, signInEnds))
	return t
}

// AllSignIns lists every sign_in object in the root tenant that is not gone, by name.
func AllSignIns(v store.View, k Kinds) ([]SignInRecord, error) {
	kr, err := v.Kind(k.Root, "sign_in")
	if err != nil {
		return nil, err
	}
	objs, err := store.ListAll(v, k.Root, kr.Kind)
	if err != nil {
		return nil, err
	}
	out := make([]SignInRecord, 0, len(objs))
	for _, o := range objs {
		okr, err := v.KindRev(o.KindRev)
		if err != nil {
			return nil, err
		}
		out = append(out, ReadSignIn(v, okr, o))
	}
	return out, nil
}

// Person is a person with a live grant of a role other than node, and the tenants they hold
// one on.
type Person struct {
	ID      ident.ID
	Name    string
	Tenants []ident.ID
}

// Persons maps each live person actor that holds a live grant of a role other than node to
// those grants' tenants. An agent's grant makes no one a member: an agent is not a person.
func Persons(v store.View) (map[ident.ID]Person, error) {
	as, err := v.Actors()
	if err != nil {
		return nil, err
	}
	gs, err := v.Grants()
	if err != nil {
		return nil, err
	}
	out := map[ident.ID]Person{}
	for _, a := range as {
		if a.Type != kinds.ActorPerson || a.State != store.Live {
			continue
		}
		var ts []ident.ID
		for _, g := range gs {
			if g.Actor == a.ID && g.Role != "node" {
				ts = append(ts, g.Tenant)
			}
		}
		if len(ts) > 0 {
			out[a.ID] = Person{ID: a.ID, Name: a.Display, Tenants: ts}
		}
	}
	return out, nil
}

// Members are a tenant's members (plans/first-fifteen-minutes.md, decision 5): the persons with
// a grant, of a role other than node, on the tenant or a tenant above it, by name.
func Members(v store.View, t store.Tenant) ([]Person, error) {
	ps, err := Persons(v)
	if err != nil {
		return nil, err
	}
	up := map[ident.ID]bool{t.ID: true}
	for x, i := t, 0; x.Parent != x.ID && i < 64; i++ {
		if x, err = v.TenantByID(x.Parent); err != nil {
			return nil, err
		}
		up[x.ID] = true
	}
	var out []Person
	for _, p := range ps {
		if slices.ContainsFunc(p.Tenants, func(id ident.ID) bool { return up[id] }) {
			out = append(out, p)
		}
	}
	slices.SortFunc(out, func(a, b Person) int { return strings.Compare(a.Name, b.Name) })
	return out, nil
}

// RouteMembers are the identities a members route is sent, nil for any other route. A route
// whose members cannot be read is sent none, and so admits nobody.
func RouteMembers(v store.View, t store.Tenant, who string) []ident.ID {
	if who != "members" {
		return nil
	}
	ms, err := Members(v, t)
	if err != nil {
		return nil
	}
	out := make([]ident.ID, len(ms))
	for i, m := range ms {
		out[i] = m.ID
	}
	return out
}

// signInCodeFor is a code's own life (plans/first-fifteen-minutes.md, decision 4): a gateway is
// sent a sign-in's code for this long after its admit, and the sign-in without it after.
const signInCodeFor = 5 * time.Minute

// SignInCodeFor is how long after its admit a sign-in's code is sent to gateways: five minutes.
// Under the test hooks (NEXTGEN_TEST_HOOKS=1), NEXTGEN_TEST_SIGN_IN_CODE_FOR, a Go duration,
// shortens it; it never lengthens it. controller:sign-in reads it for its due at the code's end.
//
// A browser admitted in that time keeps its cookies, which name the sign-in and not the code,
// until the sign-in's end. A browser that has not loaded the code page since its admit is
// shown a new code after it: the gateway's value for a browser not admitted lives five minutes
// too. So a guessed browser value can match a live code for five minutes, not twelve hours.
func SignInCodeFor() time.Duration {
	if os.Getenv("NEXTGEN_TEST_HOOKS") == "1" {
		if d, err := time.ParseDuration(os.Getenv("NEXTGEN_TEST_SIGN_IN_CODE_FOR")); err == nil && d > 0 && d < signInCodeFor {
			return d
		}
	}
	return signInCodeFor
}

// LiveSignIns are the sign-ins a gateway with the built-in sign-in is sent: each sign_in that
// is live and before its end, of a person who holds a grant (Persons), by end then identity. A
// person whose grant is removed is sent none, so removing their token ends their sign-ins.
// Each carries its code until SignInCodeFor after its made time, and no code after: a
// sign-in whose made time does not parse is sent with none.
func LiveSignIns(v store.View, k Kinds, now time.Time) ([]nodeproto.LiveSignIn, error) {
	all, err := AllSignIns(v, k)
	if err != nil {
		return nil, err
	}
	ps, err := Persons(v)
	if err != nil {
		return nil, err
	}
	out := []nodeproto.LiveSignIn{}
	codeFor := SignInCodeFor()
	for _, s := range all {
		p, ok := ps[s.Person]
		if !ok || !s.Live(now) {
			continue
		}
		code := ""
		if !s.Made.IsZero() && now.Before(s.Made.Add(codeFor)) {
			code = s.Code
		}
		out = append(out, nodeproto.LiveSignIn{ID: s.Object.ID, Person: s.Person, PersonName: p.Name,
			Ends: s.Ends.UTC().Format(time.RFC3339), Code: code})
	}
	slices.SortFunc(out, func(a, b nodeproto.LiveSignIn) int {
		return cmp.Or(strings.Compare(a.Ends, b.Ends), strings.Compare(a.ID.String(), b.ID.String()))
	})
	return out, nil
}

// RouteAt is one route, the gateway that serves it and that gateway's node ("" when the
// gateway does not exist).
type RouteAt struct {
	Route   store.Object // live or not: a deleted route is listed until it is gone
	Path    string       // "tenant/route", the tenant's path below the root
	Who     string
	Gateway string
	Node    string
}

// Routes lists every route in every tenant, deleted ones included: what the sign-in
// controller checks against each node's support for sign-in.
func Routes(v store.View, k Kinds) ([]RouteAt, error) {
	gws, err := store.ListAll(v, k.Root, k.Gateway.Kind)
	if err != nil {
		return nil, err
	}
	node := map[string]string{}
	for _, g := range gws {
		if g.State == store.Live {
			node[g.Name] = FStr(k.Gateway, g, kinds.GatewayNode)
		}
	}
	ts, err := Tenants(v, k)
	if err != nil {
		return nil, err
	}
	var out []RouteAt
	for _, t := range ts {
		def := ""
		if to, err := v.Object(t.Parent, k.Tenant.Kind, t.Path[strings.LastIndex(t.Path, "/")+1:]); err == nil {
			def = FStr(k.Tenant, to, kinds.TenantGateway)
		}
		var after store.Position
		for {
			rs, nextPos, err := v.List(t.ID, k.Route.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, r := range rs {
				gw := FStr(k.Route, r, kinds.RouteGateway)
				if gw == "" {
					gw = def
				}
				out = append(out, RouteAt{Route: r, Path: strings.TrimPrefix(t.Path+"/", kinds.RootTenant+"/") + r.Name,
					Who: FStr(k.Route, r, kinds.RouteWho), Gateway: gw, Node: node[gw]})
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	return out, nil
}

// SignInKey is the cluster's sign-in key as the store records it. No value is here.
//
// The key is used only when controller:sign-in made the secret (Foreign false). A secret of
// that name that someone else made is never used: its value is one somebody chose. The
// controller takes the name over once every version in it has been destroyed, and then
// writes its own versions after them: Base is the last version it did not write.
type SignInKey struct {
	Exists      bool
	Foreign     bool    // the secret's writer is not controller:sign-in
	Writer      string  // who its writer is, as ActorName shows it
	ForeignLive []int64 // versions someone else wrote whose value is not destroyed
	Base        int64   // the highest version the controller did not write; 0 when it wrote all
	Latest      int64
	LatestAt    string // RFC 3339, UTC
	Previous    bool   // version Latest-1 is the controller's and its value was not destroyed
}

// Usable says whether the key may be read for a gateway: the controller made the secret and
// its latest version is one the controller wrote.
func (k SignInKey) Usable() bool { return k.Exists && !k.Foreign && k.Latest > k.Base }

// ReadSignInKey reads the sign-in key's record.
func ReadSignInKey(v store.View, k Kinds, name string) SignInKey {
	o, err := v.Object(k.Root, k.Secret.Kind, name)
	if err != nil || o.State != store.Live {
		return SignInKey{}
	}
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return SignInKey{}
	}
	owner := derive.ReservedSecret(name)
	out := SignInKey{Exists: true, Writer: strings.TrimSuffix(v.ActorName(o.Writer), " (retired)")}
	out.Foreign = out.Writer != owner
	latest, versions := SecretVersions(kr, o)
	out.Latest = latest
	for _, x := range versions {
		mine := versionBy(v, x.By) == owner
		if !mine {
			out.Base = max(out.Base, x.N)
			if x.DestroyedAt == "" {
				out.ForeignLive = append(out.ForeignLive, x.N)
			}
		}
		switch x.N {
		case latest:
			out.LatestAt = x.At
		case latest - 1:
			out.Previous = mine && x.DestroyedAt == ""
		}
	}
	return out
}
