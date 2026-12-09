package controllers

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
)

// Reading an identity provider (plans/c4-sign-in.md, D8). Everything the provider returns is
// untrusted input. The rules, each in one place below:
//
//   - one origin: the control plane asks the declared issuer's origin and nothing else. The
//     description is at the issuer plus /.well-known/openid-configuration; the key set must be
//     on the same origin; no redirect is followed, to any host.
//   - bounded: 10 s per request, 64 KiB of response headers, 1 MiB per body, 64 keys, and a
//     kept key set of at most 64 KiB.
//   - HTTPS only, TLS 1.2 or later, the system's roots plus the object's ca. No proxy.
//   - the description names the declared issuer exactly, offers the code flow, S256 when it
//     lists challenge methods, one of the algorithms derive.SignInAlgs allows (never none or an
//     HS algorithm), and client_secret_basic or client_secret_post.
//   - a key is kept only by derive.SignInKeys, the one rule for a usable key: public, RSA of
//     2048 to 4096 bits, P-256, P-384, P-521 or Ed25519, for signing, usable with a kept
//     algorithm. Kept keys are written out again from their parsed numbers, so nothing else
//     the provider put in a key (certificates, URLs) reaches a gateway.

const (
	providerTimeout   = 10 * time.Second
	providerHeaderMax = 64 << 10
	providerBodyMax   = 1 << 20
	providerURLMax    = 2048
)

// providerFault is a failed read: one of the identity provider's diagnoses and its facts,
// less provider and state, which the caller adds.
type providerFault struct {
	code  string
	facts map[string]string
	// detail goes to the control plane's log only: what a connection attempt returned says
	// what listens where on the control plane's network, and a diagnosis is read more widely.
	detail string
}

// unreached is a request that got no answer from the provider: the name did not resolve, the
// address is refused, nothing listened, or TLS did not verify. The diagnosis says only that;
// detail has the rest, for the log.
type unreached struct{ detail string }

func (u *unreached) Error() string {
	return "the provider could not be reached over verified TLS; the control plane's log says why"
}

// refusedAddr says why the control plane does not connect to ip, or "". Private addresses
// are allowed: a home's identity provider lives on one. Refused: loopback (the control
// plane's own machine), link-local (which holds cloud metadata services), multicast,
// unspecified, and the reserved and documentation ranges.
func refusedAddr(ip netip.Addr, loopback bool) string {
	ip = ip.Unmap()
	switch {
	case ip.IsLoopback():
		if loopback {
			return ""
		}
		return "loopback"
	case ip.IsUnspecified():
		return "unspecified"
	case ip.IsLinkLocalUnicast(), ip.IsLinkLocalMulticast(), ip.IsInterfaceLocalMulticast():
		return "link-local"
	case ip.IsMulticast():
		return "multicast"
	}
	for _, r := range reservedNets {
		if r.Contains(ip) {
			return "reserved"
		}
	}
	return ""
}

var reservedNets = func() []netip.Prefix {
	var out []netip.Prefix
	for _, s := range []string{"0.0.0.0/8", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4",
		"2001:db8::/32", "100::/64", "2001:2::/48"} {
		out = append(out, netip.MustParsePrefix(s))
	}
	return out
}()

// providerDial resolves the host once, checks every address it resolved to, and connects to
// a checked address: the address dialled is the address checked, so a second lookup cannot
// give another. An address in a refused range is never dialled.
func providerDial(loopback bool) func(ctx context.Context, network, addr string) (net.Conn, error) {
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		host, port, err := net.SplitHostPort(addr)
		if err != nil {
			return nil, err
		}
		ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
		if err != nil {
			return nil, err
		}
		var last error
		var refused []string
		d := net.Dialer{Timeout: providerTimeout}
		for _, ip := range ips {
			if why := refusedAddr(ip, loopback); why != "" {
				refused = append(refused, why)
				continue
			}
			conn, err := d.DialContext(ctx, "tcp", net.JoinHostPort(ip.Unmap().String(), port))
			if err == nil {
				return conn, nil
			}
			last = err
		}
		if last == nil {
			return nil, &answered{say: fmt.Sprintf("the issuer's host resolves only to addresses the control plane does not connect to (%s); a private address is allowed, loopback, link-local, multicast, unspecified and reserved ones are not",
				strings.Join(refused, ", "))}
		}
		return nil, last
	}
}

// answered is an answer that is not a provider's, with a detail for the log only.
type answered struct{ say, detail string }

func (a *answered) Error() string { return a.say }

func (f *providerFault) Error() string {
	if f.detail != "" {
		return f.say() + " (" + f.detail + ")"
	}
	return f.say()
}

func (f *providerFault) say() string {
	for _, k := range []string{"error", "missing", "found"} {
		if v := f.facts[k]; v != "" {
			return f.code + ": " + v
		}
	}
	return f.code
}

// providerRead is what a passed check records: the provider_metadata fields but checked_at.
type providerRead struct {
	Issuer, AuthorizationEndpoint, TokenEndpoint, EndSessionEndpoint, JWKSURI string
	TokenAuth, PKCE, JWKS, JWKSSHA256                                         string
	Algs, Scopes                                                              []string
	Dropped                                                                   []string // why keys were dropped, for the log
}

// shown quotes text a provider controls for a diagnosis or a log line: bounded, and with no
// control character.
func shown(s string) string {
	if len(s) > 200 {
		s = s[:200] + "..."
	}
	return strconv.Quote(s)
}

// providerClient is the HTTP client for one provider: no proxy, no redirects, no connection
// kept, the system's roots and the object's ca.
func providerClient(caPEM string, loopback bool) (*http.Client, error) {
	pool, err := x509.SystemCertPool()
	if err != nil || pool == nil {
		pool = x509.NewCertPool()
	}
	if caPEM != "" && !pool.AppendCertsFromPEM([]byte(caPEM)) {
		return nil, errors.New("ca holds no certificate")
	}
	return &http.Client{
		Timeout: providerTimeout,
		Transport: &http.Transport{Proxy: nil, DisableKeepAlives: true, MaxResponseHeaderBytes: providerHeaderMax, DialContext: providerDial(loopback),
			TLSHandshakeTimeout: providerTimeout, ResponseHeaderTimeout: providerTimeout,
			TLSClientConfig: &tls.Config{RootCAs: pool, MinVersion: tls.VersionTLS12}},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}, nil
}

// providerGet reads one JSON document of at most providerBodyMax bytes.
func providerGet(ctx context.Context, cl *http.Client, u string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, u, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("Accept", "application/json")
	resp, err := cl.Do(req)
	if err != nil {
		var ue *url.Error
		if errors.As(err, &ue) { // the URL is already in the diagnosis
			err = ue.Err
		}
		var a *answered
		if errors.As(err, &a) {
			return nil, a
		}
		return nil, &unreached{detail: strings.Trim(shown(err.Error()), `"`)}
	}
	defer resp.Body.Close()
	if resp.StatusCode >= 300 && resp.StatusCode < 400 {
		to := "another address"
		if l, err := url.Parse(resp.Header.Get("Location")); err == nil && l.Host != "" {
			to = shown(l.Scheme + "://" + l.Host)
		}
		return nil, &answered{say: fmt.Sprintf("it answered %d, a redirect; no redirect is followed", resp.StatusCode), detail: "the redirect is to " + to}
	}
	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("it answered %d", resp.StatusCode)
	}
	b, err := io.ReadAll(io.LimitReader(resp.Body, providerBodyMax+1))
	if err != nil {
		return nil, &answered{say: "its answer could not be read in full", detail: strings.Trim(shown(err.Error()), `"`)}
	}
	if len(b) > providerBodyMax {
		return nil, fmt.Errorf("its answer is over the limit of %d bytes", providerBodyMax)
	}
	return b, nil
}

// endpoint checks a URL the description names: HTTPS, no user, no fragment, bounded, and on
// the issuer's origin. It returns why not, or "".
func endpoint(u, issuerOrigin string) string {
	if u == "" {
		return "it names none"
	}
	if len(u) > providerURLMax {
		return fmt.Sprintf("the one it names is over %d bytes", providerURLMax)
	}
	p, err := url.Parse(u)
	if err != nil || p.Scheme != "https" || p.Host == "" || p.User != nil || p.Fragment != "" || p.Opaque != "" {
		return "it names " + shown(u) + ", which is not an https URL without a user or a fragment"
	}
	if o := derive.Origin(u); o != issuerOrigin {
		return "it names one at " + shown(o) + ", and only the issuer's own origin, " + issuerOrigin + ", is asked or sent to"
	}
	return ""
}

// readProvider reads and checks the provider at issuer.
func readProvider(ctx context.Context, issuer, caPEM string, loopback bool) (*providerRead, *providerFault) {
	docURL := strings.TrimSuffix(issuer, "/") + "/.well-known/openid-configuration"
	detail := func(err error) string {
		var u *unreached
		var a *answered
		switch {
		case errors.As(err, &u):
			return u.detail
		case errors.As(err, &a):
			return a.detail
		}
		return ""
	}
	unreadable := func(err error) *providerFault {
		return &providerFault{code: "R0601", facts: map[string]string{"url": docURL, "error": err.Error()}, detail: detail(err)}
	}
	if why := derive.ValidIssuer(issuer); why != "" {
		return nil, unreadable(errors.New("the issuer is not usable: " + why))
	}
	cl, err := providerClient(caPEM, loopback)
	if err != nil {
		return nil, unreadable(err)
	}
	body, err := providerGet(ctx, cl, docURL)
	if err != nil {
		return nil, unreadable(err)
	}
	var doc struct {
		Issuer                string   `json:"issuer"`
		AuthorizationEndpoint string   `json:"authorization_endpoint"`
		TokenEndpoint         string   `json:"token_endpoint"`
		EndSessionEndpoint    string   `json:"end_session_endpoint"`
		JWKSURI               string   `json:"jwks_uri"`
		ResponseTypes         []string `json:"response_types_supported"`
		ChallengeMethods      []string `json:"code_challenge_methods_supported"`
		Algs                  []string `json:"id_token_signing_alg_values_supported"`
		TokenAuth             []string `json:"token_endpoint_auth_methods_supported"`
		Scopes                []string `json:"scopes_supported"`
	}
	if err := json.Unmarshal(body, &doc); err != nil {
		return nil, unreadable(errors.New("its answer is not the JSON document OpenID Connect Discovery describes"))
	}
	if doc.Issuer != issuer {
		return nil, &providerFault{code: "R0602", facts: map[string]string{"found": strings.Trim(shown(doc.Issuer), `"`), "declared": issuer}}
	}
	origin := derive.Origin(issuer)
	lacks := func(format string, a ...any) *providerFault {
		return &providerFault{code: "R0603", facts: map[string]string{"missing": fmt.Sprintf(format, a...)}}
	}
	out := &providerRead{Issuer: issuer, AuthorizationEndpoint: doc.AuthorizationEndpoint, TokenEndpoint: doc.TokenEndpoint,
		JWKSURI: doc.JWKSURI, Algs: []string{}, PKCE: "s256", TokenAuth: "basic"}
	for _, e := range []struct{ name, u string }{{"an authorization_endpoint", doc.AuthorizationEndpoint},
		{"a token_endpoint", doc.TokenEndpoint}, {"a jwks_uri", doc.JWKSURI}} {
		if why := endpoint(e.u, origin); why != "" {
			return nil, lacks("%s that can be used: %s", e.name, why)
		}
	}
	// Signing out at the provider is optional: an end_session_endpoint that cannot be used is
	// left out, and signing out then ends the sign-in at the gateway only.
	if endpoint(doc.EndSessionEndpoint, origin) == "" {
		out.EndSessionEndpoint = doc.EndSessionEndpoint
	}
	if !slices.Contains(doc.ResponseTypes, "code") {
		return nil, lacks("the authorization code flow (response type code)")
	}
	if doc.ChallengeMethods == nil {
		out.PKCE = "unadvertised" // the gateway sends S256 all the same; RFC 7636 has servers ignore what they do not know
	} else if !slices.Contains(doc.ChallengeMethods, "S256") {
		return nil, lacks("the S256 code challenge method")
	}
	for _, a := range derive.SignInAlgs {
		if slices.Contains(doc.Algs, a) {
			out.Algs = append(out.Algs, a)
		}
	}
	if len(out.Algs) == 0 {
		return nil, lacks("an ID token signing algorithm among %s; none and the HS algorithms are never accepted", strings.Join(derive.SignInAlgs, ", "))
	}
	switch {
	case doc.TokenAuth == nil, slices.Contains(doc.TokenAuth, "client_secret_basic"):
	case slices.Contains(doc.TokenAuth, "client_secret_post"):
		out.TokenAuth = "post"
	default:
		return nil, lacks("client_secret_basic or client_secret_post at the token endpoint")
	}
	out.Scopes = derive.SignInScopes(doc.Scopes)

	nokeys := func(err error) *providerFault {
		return &providerFault{code: "R0604", facts: map[string]string{"url": doc.JWKSURI, "error": err.Error()}, detail: detail(err)}
	}
	body, err = providerGet(ctx, cl, doc.JWKSURI)
	if err != nil {
		return nil, nokeys(err)
	}
	jwks, dropped, err := derive.SignInKeys(body, out.Algs)
	if err != nil {
		return nil, nokeys(err)
	}
	sum := sha256.Sum256(jwks)
	out.JWKS, out.JWKSSHA256, out.Dropped = string(jwks), hex.EncodeToString(sum[:]), dropped
	return out, nil
}
