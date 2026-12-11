package view

import (
	"slices"
	"strings"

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

// SignIns lists the sign-in of each gateway in gws that needs one and can have it:
//   - the gateway has a sign-in host and at least one route with who signed-in;
//   - one identity provider is declared;
//   - its check has passed for the issuer it declares now: a provider_metadata decision
//     whose issuer is the declared one. A decision read for another issuer is not used, and
//     neither is a record with no issuer, which is a first attempt that has not passed.
//
// A gateway with a signed-in route and no entry answers 503 on that route. Domain is left
// empty: the caller fills it with the certificate that serves the sign-in host.
func SignIns(v store.View, k Kinds, gws []nodeproto.Gateway) ([]SignInRef, error) {
	out := []SignInRef{}
	needs := false
	for _, g := range gws {
		needs = needs || slices.ContainsFunc(g.Routes, func(r nodeproto.Route) bool { return r.Who == "signed-in" })
	}
	if !needs {
		return out, nil
	}
	ps, err := Providers(v, k)
	if err != nil || len(ps) != 1 {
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
