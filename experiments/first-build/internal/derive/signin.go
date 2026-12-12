package derive

import (
	"crypto/hkdf"
	"crypto/sha512"
	"fmt"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Sign-in at the gateway (plans/c4-sign-in.md). This file holds the names and rules the
// control plane and the gateway share, so the plan's lines and what the gateway serves cannot
// drift: the reserved paths, the identity headers, the redirect URI, the algorithms an ID
// token may be signed with, the gateway key's derivation and what plan prints.

// The gateway keeps SignInPrefix on every signed-in route's host and on the sign-in host.
// "nextgen" is a working name, so the prefix is this one constant.
const (
	SignInPrefix       = "/.nextgen/"
	SignInCallbackPath = SignInPrefix + "sign-in/callback"
	SignInDonePath     = SignInPrefix + "sign-in/done"
	SignOutPath        = SignInPrefix + "sign-out"
)

// The headers an app behind a signed-in route receives, set by the gateway after it removes
// anything the client sent.
const (
	HeaderUser    = "X-Nextgen-User"
	HeaderSubject = "X-Nextgen-Subject"
	HeaderIssuer  = "X-Nextgen-Issuer"
	HeaderEmail   = "X-Nextgen-Email"
	HeaderGroups  = "X-Nextgen-Groups"
)

// SignInCallback is the redirect URI registered once at the provider for a sign-in host.
func SignInCallback(host string) string { return "https://" + host + SignInCallbackPath }

// SignInKeySecret is the cluster's sign-in key: a secret in the root tenant that
// controller:sign-in makes and rotates. Its value never leaves the control plane; each
// gateway gets keys derived from it (GatewayKey).
const SignInKeySecret = "sign-in-key"

// SignInKeyBytes is how many random bytes a version of the sign-in key is made from.
const SignInKeyBytes = 48

// SignInAlgs are the algorithms an ID token may be signed with, in the order the control
// plane records them. Never "none", and never an HS algorithm: anyone who knows the client
// secret could sign a token with one.
var SignInAlgs = []string{"RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "ES256", "ES384", "ES512", "EdDSA"}

// SignInScopes are the scopes the gateway asks for: groups only when the provider lists it.
func SignInScopes(supported []string) []string {
	out := []string{"openid", "profile", "email"}
	if slices.Contains(supported, "groups") {
		out = append(out, "groups")
	}
	return out
}

// GatewayKey derives one gateway's key from a version of the sign-in key: HKDF-SHA-384, no
// salt, info "nextgen sign-in v1 gateway <gateway identity>", 32 bytes. A gateway node holds
// only its own gateways' keys, so it cannot make a cookie another gateway accepts.
func GatewayKey(signInKey []byte, gatewayID string) ([]byte, error) {
	return hkdf.Key(sha512.New384, signInKey, nil, "nextgen sign-in v1 gateway "+gatewayID, 32)
}

// ValidIssuer says why s cannot be an identity provider's issuer, or "": it is https, with a
// lower-case host, an optional port and path, and no query, fragment or user.
func ValidIssuer(s string) string {
	u, err := url.Parse(s)
	switch {
	case err != nil:
		return "it is not a URL"
	case u.Scheme != "https":
		return "an issuer is https://, so the provider's own description and its keys are read over verified TLS"
	case u.User != nil:
		return "it names a user"
	case u.RawQuery != "" || u.ForceQuery || u.Fragment != "" || strings.Contains(s, "#"):
		return "it has a query or a fragment"
	case u.Hostname() == "" || u.Hostname() != strings.ToLower(u.Hostname()):
		return "its host is empty or not lower case"
	case u.Opaque != "" || strings.ContainsAny(s, " \t\r\n"):
		return "it is not a plain https URL"
	}
	return ""
}

// Origin is a URL's scheme, host and port, with the scheme's default port left out:
// "https://id.example.com". It is "" for a URL that does not parse or has no host.
func Origin(s string) string {
	u, err := url.Parse(s)
	if err != nil || u.Hostname() == "" {
		return ""
	}
	host, port := strings.ToLower(u.Hostname()), u.Port()
	if strings.Contains(host, ":") {
		host = "[" + host + "]"
	}
	if port == "" || (u.Scheme == "https" && port == "443") || (u.Scheme == "http" && port == "80") {
		return u.Scheme + "://" + host
	}
	return u.Scheme + "://" + host + ":" + port
}

// SignInHostFor suggests a sign-in host under a route's domain.
func SignInHostFor(domain string) string { return "sign-in." + domain }

// Lifetime writes a sign-in's lifetime as plan shows it: "12h", "30m", "36h".
func Lifetime(ms int64) string {
	d := time.Duration(ms) * time.Millisecond
	s := d.String() // "12h0m0s", "1m30s"
	if strings.HasSuffix(s, "m0s") {
		s = strings.TrimSuffix(s, "0s")
	}
	if strings.HasSuffix(s, "h0m") {
		s = strings.TrimSuffix(s, "0m")
	}
	return s
}

// SignIn is what RouteSignInLines needs to know of a signed-in route.
type SignIn struct {
	Provider, Issuer string   // the identity_provider object's name, and its issuer
	Gateway, Host    string   // the route's gateway and that gateway's sign-in host
	NameClaim        string   // sub | preferred_username | email
	SignedInForMs    int64    // how long a sign-in lasts
	Workload         string   // the route's workload
	Callers          []string // the workloads in the route's tenant that declare a call to it
	// Groups narrow the route (plans/home-cluster.md, 1.3): a signed-in person is admitted only
	// if the provider lists them in one of these. Empty admits every signed-in person.
	Groups []string
	// NoGroupsScope: the provider's recorded description does not list the scope groups, so
	// the gateway does not ask for it.
	NoGroupsScope bool
}

// RouteSignInLines are what plan prints under a route that requires sign-in, below
// RouteLines: who is let in, where they sign in and its limits, and what the app receives
// and from whom it must not trust it.
func RouteSignInLines(s SignIn) []string {
	life := Lifetime(s.SignedInForMs)
	callers := "none declares a call to it"
	if len(s.Callers) > 0 {
		callers = strings.Join(s.Callers, ", ") + " declare a call to it"
		if len(s.Callers) == 1 {
			callers = s.Callers[0] + " declares a call to it"
		}
	}
	who := fmt.Sprintf("who: signed-in: anyone that identity provider %s (%s) signs in; every signed-in person is admitted, since the route lists no groups", s.Provider, issuerHost(s.Issuer))
	if len(s.Groups) > 0 {
		who = fmt.Sprintf("who: signed-in: anyone that identity provider %s (%s) signs in and lists in %s; any other signed-in person gets 403, on a page that names no group",
			s.Provider, issuerHost(s.Issuer), GroupList(s.Groups))
	}
	lines := []string{
		who,
		fmt.Sprintf("sign-in: at https://%s on gateway %s; its redirect URI, registered once at the provider, is %s", s.Host, s.Gateway, SignInCallback(s.Host)),
		fmt.Sprintf("  its limits: a person stays signed in for %s, then signs in again; a person removed at the provider keeps this route for up to %s; a request that is not a page load gets 401, never a redirect; a WebSocket is closed when its sign-in ends", life, life),
	}
	if len(s.Groups) > 0 {
		lines = append(lines, fmt.Sprintf("  its limits: a person's groups are the provider's groups claim at sign-in, kept with the sign-in; a person added to a group at the provider is admitted at their next sign-in, and one taken out of every listed group keeps this route until their sign-in ends, up to %s; a person the provider sends no groups claim for is in no group", life))
		if s.NoGroupsScope {
			lines = append(lines, "  the provider's recorded description does not list the scope groups, so the gateway does not ask for it: unless the provider sends a groups claim anyway, nobody is admitted here")
		}
	}
	lines = append(lines, fmt.Sprintf("the app receives: %s (the provider's %s claim), %s, %s, %s when the provider says it is verified, %s when the provider sends groups",
		HeaderUser, s.NameClaim, HeaderSubject, HeaderIssuer, HeaderEmail, HeaderGroups))
	if s.NameClaim == "preferred_username" {
		lines = append(lines, "  the provider may let a person change this name or give it to another person; an app that keys its accounts on it would then hand one person's account to another")
	}
	reach := "  a node whose agent does not enforce sign-in is not sent this route, and does not serve it"
	if len(s.Groups) > 0 {
		reach = "  a node whose agent does not enforce sign-in, or speaks node protocol below version 13 and so does not know groups, is not sent this route, and does not serve it"
	}
	return append(lines,
		fmt.Sprintf("  its limits: the app must trust these headers only from the gateway; workloads that call %s directly can send them too: %s", s.Workload, callers),
		fmt.Sprintf("  the gateway keeps the path %s on this host for itself", SignInPrefix),
		reach)
}

// GroupList writes a route's groups for plan: each quoted with every character outside ASCII
// escaped, so a space, a character that prints as nothing and a letter written in two ways
// (composed, or a letter and a combining accent) each show as what the gateway compares,
// joined with "or": `group "family"`, `one of the groups "a" or "b"`.
func GroupList(gs []string) string {
	q := make([]string, len(gs))
	for i, g := range gs {
		q[i] = strconv.QuoteToASCII(g)
	}
	if len(q) == 1 {
		return "group " + q[0]
	}
	return "one of the groups " + strings.Join(q[:len(q)-1], ", ") + " or " + q[len(q)-1]
}

func issuerHost(issuer string) string {
	if u, err := url.Parse(issuer); err == nil && u.Host != "" {
		return u.Host + strings.TrimSuffix(u.Path, "/")
	}
	return issuer
}

// ReservedSecret says which controller a secret's name belongs to in the root tenant, or "":
// the sign-in key to controller:sign-in, a certificate key and the ACME account key to
// controller:certificates. No person or agent may make a secret under such a name, and no
// workload, domain or identity provider may name one (admission, P0507).
func ReservedSecret(name string) string {
	switch {
	case name == SignInKeySecret:
		return "controller:sign-in"
	case strings.HasPrefix(name, "tls-"), name == AccountKeySecret, strings.HasPrefix(name, AccountKeySecret+"-"):
		return "controller:certificates"
	}
	return ""
}

// Unserved names the first of a route's who and where that this release cannot serve, with
// the ability it needs and the fix. setting is "" when the release serves both. Nothing is
// served with less than the route declares, so plan refuses the route instead. Every who is
// served: public, signed-in, and members (plans/first-fifteen-minutes.md, slice 7).
func Unserved(who, where string) (setting, value, ability, fix string) {
	if where == "internet" {
		return "where", where, "a gateway class that is reachable from the internet",
			"set where to private; the built-in gateway listens on a private address only"
	}
	return "", "", "", ""
}

// The built-in sign-in (plans/first-fifteen-minutes.md, decisions 4, 5 and 6): with no identity
// provider declared, a gateway's sign-in host shows a browser a code, and a person who holds a
// token admits it with `nextgen sign-in admit CODE`. The gateway derives the code; the control
// plane checks only its form, and sends it back with the sign-in it admits.
const (
	// SignInCodeAlphabet is what a code is made of: upper-case letters and digits with 0, O, 1,
	// I and L left out, so a code read off a screen is typed back the same.
	SignInCodeAlphabet = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"
	// SignInCodeLen is a code's length: 31^8 codes, about 40 bits.
	SignInCodeLen = 8
	// SignInLifetimeMs is how long an admitted sign-in lasts: 12 hours, the identity
	// provider's default.
	SignInLifetimeMs = 12 * 60 * 60 * 1000
	// MaxLiveSignIns is how many sign-ins one person may have live at once.
	MaxLiveSignIns = 64
)

// SignInCode is a code as a person typed it, in the form the gateway derives and the sign-in
// stores: lower case is raised, and one hyphen or space after the fourth character is dropped.
// ok is false for anything else that is not SignInCodeLen characters of SignInCodeAlphabet.
func SignInCode(typed string) (code string, ok bool) {
	c := strings.ToUpper(strings.TrimSpace(typed))
	if len(c) == SignInCodeLen+1 && (c[4] == '-' || c[4] == ' ') {
		c = c[:4] + c[5:]
	}
	if len(c) != SignInCodeLen {
		return "", false
	}
	for i := 0; i < len(c); i++ {
		if !strings.ContainsRune(SignInCodeAlphabet, rune(c[i])) {
			return "", false
		}
	}
	return c, true
}

// BuiltInSignIn is what the lines of a route served by the built-in sign-in need.
type BuiltInSignIn struct {
	Gateway, Host string   // the route's gateway and its sign-in host
	Who           string   // signed-in or members
	Tenant        string   // the route's tenant, as a path
	Members       []string // the members' names, for a members route
	Provider      string   // an identity provider that is declared: the gateway uses it, not the code page
}

// MembersShown is how many members plan names before it counts the rest.
const MembersShown = 16

// RouteBuiltInLines are what plan prints under a route whose who is members, or signed-in
// with no identity provider declared: who is let in, where and how they sign in, and the
// limits of both.
func RouteBuiltInLines(b BuiltInSignIn) []string {
	var lines []string
	if b.Who == "members" {
		names := "none"
		if len(b.Members) > 0 {
			shown := b.Members[:min(len(b.Members), MembersShown)]
			names = strings.Join(shown, ", ")
			if n := len(b.Members) - len(shown); n > 0 {
				names += fmt.Sprintf(" and %d more", n)
			}
		}
		lines = append(lines,
			fmt.Sprintf("who: members: persons with a grant, of any role but node, on tenant %s or a tenant above it; today %d: %s", b.Tenant, len(b.Members), names),
			"  its limits: only a person whose token holds on the root can admit a browser, so every person who can sign in today is a member of every members route: members does not yet tell people apart by tenant; a signed-in person who is not a member gets 403",
			"  a person stops being a member when their grant is removed, and their sign-ins are then sent to no gateway")
		if b.Provider != "" {
			lines = append(lines, fmt.Sprintf("  identity provider %s is declared, so the sign-in host sends people to it; nobody it signs in is a member, and this route admits nobody until a provider's person can be one", b.Provider))
		}
	} else {
		lines = append(lines, "who: signed-in: any person whose browser a token holder admitted; with no identity provider declared, that is a person who holds a token on this cluster, each admitting their own browser")
	}
	if b.Provider == "" {
		lines = append(lines,
			fmt.Sprintf("sign-in: at https://%s on gateway %s, which shows a browser a code of %d characters; a person who holds a token admits it with `nextgen sign-in admit CODE`", b.Host, b.Gateway, SignInCodeLen),
			fmt.Sprintf("  its limits: a sign-in lasts %s, at most %d live for one person; `nextgen sign-in end ID` ends one at once, and removing a person's token ends all of theirs", Lifetime(SignInLifetimeMs), MaxLiveSignIns),
			"  its limits: anyone who can load the sign-in page can ask a token holder to admit their code; admit says who is signed in and for how long, and cannot say which browser asked")
	}
	reach := "  a node whose agent does not enforce sign-in, or speaks node protocol below version 14, is not sent this route, and does not serve it"
	if b.Who != "members" {
		reach = "  a node whose agent does not enforce sign-in is not sent this route; one that speaks node protocol below version 14 is sent no code page, and answers 503 on it"
	}
	return append(lines, fmt.Sprintf("  the gateway keeps the path %s on this host for itself", SignInPrefix), reach)
}
