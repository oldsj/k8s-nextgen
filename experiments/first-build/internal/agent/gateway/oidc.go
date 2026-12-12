package gateway

// The provider's side of sign-in (plans/c4-sign-in.md, D5, D8 and D9): the settings one
// gateway signs people in with, the code exchange at the token endpoint, and the checks on
// the ID token. The gateway makes one kind of call to the provider, the code exchange. It
// dials only the addresses the agent gave it and never does a DNS lookup.
//
// go-jose v4 parses the provider's keys and verifies the ID token's signature. Read at
// v4.1.9: ParseSignedCompact refuses any algorithm outside the list it is given, at parse
// time; Verify, given a []byte, verifies an HMAC, and given a JSONWebKey ignores that key's
// own "alg" and "use"; given a key set it tries only the first key with the token's kid. So
// this file hands Verify only an RSA, ECDSA or Ed25519 public key it picked itself, and
// checks "use" and "alg" itself.

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/rsa"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"slices"
	"sort"
	"strings"
	"time"

	jose "github.com/go-jose/go-jose/v4"
)

// allowedAlgs is every ID token algorithm the gateway will ever accept (D5, line 1). Never
// "none", and never an HS algorithm, which anyone who knows the client secret could sign.
var allowedAlgs = map[string]jose.SignatureAlgorithm{
	"RS256": jose.RS256, "RS384": jose.RS384, "RS512": jose.RS512,
	"PS256": jose.PS256, "PS384": jose.PS384, "PS512": jose.PS512,
	"ES256": jose.ES256, "ES384": jose.ES384, "ES512": jose.ES512,
	"EdDSA": jose.EdDSA,
}

const (
	tokenTimeout = 10 * time.Second
	tokenBody    = 1 << 20
	tokenCalls   = 16 // at most this many code exchanges at once, over every gateway
	clockSkew    = 60 * time.Second
	iatMaxAge    = 10 * time.Minute
	maxValue     = 255 // bytes in sub, the name and the email
	maxGroups    = 64
	maxGroup     = 128 // bytes in one group
	maxSignedIn  = 30 * 24 * time.Hour
	maxKeys      = 8
	// The limits of a provider's RSA key. internal/derive holds the same numbers for the
	// control plane (SignInRSAMinBits, SignInRSAMaxBits); cmd/nextgen does not compile if the
	// two differ. The agent's import rule keeps this package from importing that one.
	SignInRSAMinBits = 2048
	SignInRSAMaxBits = 4096
	maxCodeBytes     = 4096
	maxStateBytes    = sealMax
)

// signIn is one gateway's settings, checked and ready to use. Its secret values are never
// printed: its String shows none, and nothing logs it any other way.
type signIn struct {
	gateway, host, provider string
	issuer, clientID        string
	clientSecret            string
	tokenAuth               string
	authURL                 *url.URL
	tokenURL                string
	endSession              string
	scope                   string
	algs                    []jose.SignatureAlgorithm
	provKeys                []jose.JSONWebKey // public signing keys only
	nameClaim               string
	lifetime                time.Duration
	keys                    []gatewayKey
	state                   *sealer
	client                  *http.Client
	tr                      *http.Transport
	tokenAddrN              int // how many addresses the agent gave for the token endpoint; none means new sign-ins fail
	// The built-in sign-in (builtin.go). With builtIn set, the provider's fields, client and tr
	// are empty.
	builtIn  bool
	live     map[string]*liveSignIn // by the sign-in's identity
	byCode   map[string]*liveSignIn // by its code
	codeKeys [][]byte               // one per gateway key, in the same order: the codes are derived under these
	browser  *sealer                // the sign-in host's own cookie
}

// String names the settings without any value.
func (si *signIn) String() string {
	if si.builtIn {
		return fmt.Sprintf("sign-in %s: host %s, built-in, %d keys held, %d live sign-ins", si.gateway, si.host, len(si.keys), len(si.live))
	}
	return fmt.Sprintf("sign-in %s: host %s, provider %s (%s), %d keys held, client secret held, %d provider keys, %d token endpoint addresses",
		si.gateway, si.host, si.provider, si.issuer, len(si.keys), len(si.provKeys), si.tokenAddrN)
}

// GoString does the same for %#v.
func (si *signIn) GoString() string { return si.String() }

// callback is the redirect URI: the one address registered at the provider.
func (si *signIn) callback() string { return "https://" + si.host + SignInCallbackPath }

// newSignIn checks one entry of the snapshot. An entry that fails any check yields an error
// that names the field and no value, and the gateway then answers 503 on its signed-in routes.
func newSignIn(s SignIn) (*signIn, error) {
	if s.BuiltIn != nil {
		return newBuiltIn(s) // builtin.go
	}
	si := &signIn{gateway: s.Gateway, host: strings.ToLower(s.Host), provider: s.Provider,
		issuer: s.Issuer, clientID: s.ClientID, clientSecret: s.ClientSecret, tokenAuth: s.TokenAuth, nameClaim: s.NameClaim}
	if !validHost(si.host) {
		return nil, errors.New("host is not a host name")
	}
	if si.issuer == "" || si.clientID == "" {
		return nil, errors.New("issuer or client_id is empty")
	}
	if si.clientSecret == "" {
		return nil, errors.New("client_secret is empty")
	}
	if si.tokenAuth != "basic" && si.tokenAuth != "post" {
		return nil, errors.New("token_auth is neither basic nor post")
	}
	// Every endpoint is on the issuer's own origin, as the control plane records them: the
	// browser is sent to, and the client secret goes to, the one host the owner declared.
	iu, err := httpsURL(s.Issuer)
	if err != nil {
		return nil, fmt.Errorf("issuer: %v", err)
	}
	au, err := httpsURL(s.AuthorizationEndpoint)
	if err != nil {
		return nil, fmt.Errorf("authorization_endpoint: %v", err)
	}
	if origin(au) != origin(iu) {
		return nil, errors.New("authorization_endpoint is not on the issuer's origin")
	}
	si.authURL = au
	tu, err := httpsURL(s.TokenEndpoint)
	if err != nil {
		return nil, fmt.Errorf("token_endpoint: %v", err)
	}
	if origin(tu) != origin(iu) {
		return nil, errors.New("token_endpoint is not on the issuer's origin")
	}
	si.tokenURL = tu.String()
	if s.EndSessionEndpoint != "" {
		// Shown as text on the sign-out page. One that is not https, or is elsewhere, is left out.
		if eu, err := httpsURL(s.EndSessionEndpoint); err == nil && origin(eu) == origin(iu) {
			si.endSession = eu.String()
		}
	}
	openid := false
	for _, sc := range s.Scopes {
		if sc == "" || strings.ContainsFunc(sc, func(r rune) bool { return r <= ' ' || r == '"' || r == '\\' || r > '~' }) {
			return nil, errors.New("scopes holds a scope that is not a scope token")
		}
		openid = openid || sc == "openid"
	}
	if !openid {
		return nil, errors.New("scopes lacks openid")
	}
	si.scope = strings.Join(s.Scopes, " ")
	for _, a := range s.Algs {
		if alg, ok := allowedAlgs[a]; ok {
			si.algs = append(si.algs, alg)
		}
	}
	if len(si.algs) == 0 {
		return nil, errors.New("algs names no algorithm the gateway accepts")
	}
	if si.provKeys, err = publicKeys(s.JWKS, si.algs); err != nil {
		return nil, fmt.Errorf("jwks: %v", err)
	}
	switch si.nameClaim {
	case "sub", "preferred_username", "email":
	default:
		return nil, errors.New("name_claim is not sub, preferred_username or email")
	}
	si.lifetime = time.Duration(s.SignedInForMs) * time.Millisecond
	if s.SignedInForMs < 1000 || si.lifetime > maxSignedIn {
		return nil, errors.New("signed_in_for_ms is not between 1 s and 30 days")
	}
	if si.keys, err = parseKeys(s.Keys); err != nil {
		return nil, err
	}
	if si.state, err = newSealer(si.keys, "state", ""); err != nil {
		return nil, err
	}
	var addrs []string
	for _, a := range s.TokenAddrs {
		ip, err := netip.ParseAddr(a)
		if err != nil {
			return nil, errors.New("token_addrs holds something that is not an address")
		}
		addrs = append(addrs, ip.String())
	}
	si.tokenAddrN = len(addrs)
	// No address is not a reason to refuse the entry: sign-ins already made must keep
	// opening while the agent cannot resolve the name. New ones fail at the exchange.
	pool, err := x509.SystemCertPool()
	if err != nil || pool == nil {
		pool = x509.NewCertPool()
	}
	if s.CAPEM != "" && !pool.AppendCertsFromPEM([]byte(s.CAPEM)) {
		return nil, errors.New("ca_pem holds no certificate")
	}
	port := tu.Port()
	if port == "" {
		port = "443"
	}
	d := &net.Dialer{Timeout: dialTimeout}
	si.tr = &http.Transport{
		Proxy: nil, // never a proxy from the environment
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			// The name is never resolved: only the agent's addresses are dialled.
			var last error = &net.OpError{Op: "dial", Net: "tcp", Err: errors.New("the agent gave no address for the token endpoint")}
			for _, a := range addrs {
				c, err := d.DialContext(ctx, "tcp", net.JoinHostPort(a, port))
				if err == nil {
					return c, nil
				}
				last = err
			}
			return nil, last
		},
		TLSClientConfig:        &tls.Config{RootCAs: pool, ServerName: tu.Hostname(), MinVersion: tls.VersionTLS12},
		TLSHandshakeTimeout:    5 * time.Second,
		ResponseHeaderTimeout:  tokenTimeout,
		MaxResponseHeaderBytes: headerBytes,
		MaxIdleConnsPerHost:    2,
		IdleConnTimeout:        30 * time.Second,
	}
	si.client = &http.Client{Transport: si.tr, Timeout: tokenTimeout,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return si, nil
}

// parseKeys checks an entry's gateway keys: 1 to maxKeys, each with an id of 1 to 16 letters
// and digits, none twice, and 32 bytes of standard base64. The error names no value.
func parseKeys(in []SignInKey) ([]gatewayKey, error) {
	if len(in) == 0 || len(in) > maxKeys {
		return nil, fmt.Errorf("keys holds %d keys; 1 to %d are served", len(in), maxKeys)
	}
	var out []gatewayKey
	seen := map[string]bool{}
	for _, k := range in {
		if k.ID == "" || len(k.ID) > 16 || seen[k.ID] || strings.ContainsFunc(k.ID, func(r rune) bool {
			return !(r >= '0' && r <= '9' || r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z')
		}) {
			return nil, errors.New("keys holds an id that is repeated or not 1 to 16 letters and digits")
		}
		seen[k.ID] = true
		b, err := base64.StdEncoding.DecodeString(k.Key)
		if err != nil || len(b) != 32 {
			return nil, errors.New("keys holds a key that is not 32 bytes of standard base64")
		}
		out = append(out, gatewayKey{id: k.ID, key: b})
	}
	return out, nil
}

// httpsURL parses an endpoint: https, a host, no user and no fragment.
func httpsURL(s string) (*url.URL, error) {
	u, err := url.Parse(s)
	if err != nil {
		return nil, errors.New("not a URL")
	}
	if u.Scheme != "https" || u.Hostname() == "" || u.User != nil || u.Fragment != "" || u.Opaque != "" {
		return nil, errors.New("not an https URL with a host and no user or fragment")
	}
	return u, nil
}

// origin is a URL's scheme, lower-case host and port, with 443 written out for https.
func origin(u *url.URL) string {
	port := u.Port()
	if port == "" {
		port = "443"
	}
	return u.Scheme + "://" + net.JoinHostPort(strings.ToLower(u.Hostname()), port)
}

// SignInAlgs lists the ID token algorithms the gateway accepts, sorted, for cmd/nextgen's
// check that the control plane's list is the same.
func SignInAlgs() []string {
	var out []string
	for a := range allowedAlgs {
		out = append(out, a)
	}
	sort.Strings(out)
	return out
}

// validHost says whether s is a lower-case DNS host name.
func validHost(s string) bool {
	if s == "" || len(s) > 253 {
		return false
	}
	for _, l := range strings.Split(s, ".") {
		if l == "" || len(l) > 63 || l[0] == '-' || l[len(l)-1] == '-' {
			return false
		}
		for _, c := range l {
			if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
				return false
			}
		}
	}
	return true
}

// publicKeys reads a JWK Set and keeps its public signing keys: RSA of 2048 bits or more,
// ECDSA and Ed25519, with "use" absent or "sig". A key of another kind, a symmetric key and a
// private key are left out one by one, so one odd key does not cost the set.
func publicKeys(text string, algs []jose.SignatureAlgorithm) ([]jose.JSONWebKey, error) {
	var set struct {
		Keys []json.RawMessage `json:"keys"`
	}
	if err := json.Unmarshal([]byte(text), &set); err != nil {
		return nil, errors.New("not a JWK Set")
	}
	var out []jose.JSONWebKey
	for _, raw := range set.Keys {
		var k jose.JSONWebKey
		if k.UnmarshalJSON(raw) != nil || !k.Valid() || (k.Use != "" && k.Use != "sig") {
			continue
		}
		// A key that names its algorithm is for that one, and it must be one this entry allows.
		if k.Algorithm != "" && !slices.Contains(algs, jose.SignatureAlgorithm(k.Algorithm)) {
			continue
		}
		switch pk := k.Key.(type) {
		case *rsa.PublicKey:
			if pk.N.BitLen() < SignInRSAMinBits || pk.N.BitLen() > SignInRSAMaxBits {
				continue
			}
		case *ecdsa.PublicKey, ed25519.PublicKey:
		default:
			continue // a symmetric key, a private key, or a kind D5 does not list
		}
		out = append(out, k)
	}
	if len(out) == 0 {
		return nil, errors.New("no public signing key")
	}
	return out, nil
}

// exchange redeems a code at the token endpoint and returns the ID token. Everything else in
// the answer, the access token and any refresh token included, is never read into a value.
// The reason is "" or one from the fixed list; note says how it failed, with nothing the
// provider wrote.
func (si *signIn) exchange(ctx context.Context, code, verifier string) (idToken, reason, note string) {
	form := url.Values{"grant_type": {"authorization_code"}, "code": {code},
		"redirect_uri": {si.callback()}, "code_verifier": {verifier}}
	if si.tokenAuth == "post" {
		form.Set("client_id", si.clientID)
		form.Set("client_secret", si.clientSecret)
	}
	ctx, cancel := context.WithTimeout(ctx, tokenTimeout)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, si.tokenURL, strings.NewReader(form.Encode()))
	if err != nil {
		return "", "exchange", "request"
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	if si.tokenAuth == "basic" {
		// RFC 6749, 2.3.1: each of the two is form-encoded before they are joined.
		req.SetBasicAuth(url.QueryEscape(si.clientID), url.QueryEscape(si.clientSecret))
	}
	resp, err := si.client.Do(req)
	if err != nil {
		return "", "exchange", errClass(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", "exchange", fmt.Sprintf("status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, tokenBody+1))
	if err != nil || len(body) > tokenBody {
		return "", "exchange", "body"
	}
	var ans struct {
		IDToken string `json:"id_token"`
	}
	if json.Unmarshal(body, &ans) != nil || ans.IDToken == "" {
		return "", "exchange", "no id_token"
	}
	return ans.IDToken, "", ""
}

// errClass names a failed call without the error's text, which could quote the provider.
func errClass(err error) string {
	var ce *tls.CertificateVerificationError
	var ne net.Error
	var oe *net.OpError
	switch {
	case errors.As(err, &ce):
		return "certificate"
	case errors.Is(err, context.DeadlineExceeded), errors.As(err, &ne) && ne.Timeout():
		return "timeout"
	case errors.As(err, &oe) && oe.Op == "dial":
		return "connect"
	}
	return "transport"
}

// person is who signed in, as the ID token said: what a ticket and a sign-in cookie hold and
// what the app receives.
type person struct {
	Sub       string   `json:"s"`
	Name      string   `json:"n"`           // the claim name_claim picks
	Email     string   `json:"m,omitempty"` // only when the provider says it is verified
	Groups    []string `json:"g,omitempty"`
	HasGroups bool     `json:"G,omitempty"` // the provider sent a groups claim, possibly empty
}

// check applies D5 to an ID token and returns who it names. The reason is "" or one from the
// fixed list; note is a fixed text, never one from the token.
func (si *signIn) check(raw, nonce string, now time.Time) (p person, reason, note string) {
	// 1. A compact JWS whose algorithm is on the list. go-jose refuses any other here.
	jws, err := jose.ParseSignedCompact(raw, si.algs)
	if err != nil {
		var ua *jose.ErrUnexpectedSignatureAlgorithm
		if errors.As(err, &ua) {
			return p, "alg", ""
		}
		return p, "signature", "not a compact JWS"
	}
	if len(jws.Signatures) != 1 {
		return p, "signature", "not one signature"
	}
	hdr := jws.Signatures[0].Protected
	// 2. The signature, under a key from the set: the one with the token's kid, or the only one.
	var cands []jose.JSONWebKey
	if hdr.KeyID != "" {
		for _, k := range si.provKeys {
			if k.KeyID == hdr.KeyID {
				cands = append(cands, k)
			}
		}
	} else if len(si.provKeys) == 1 {
		cands = si.provKeys
	}
	var payload []byte
	for _, k := range cands {
		if k.Algorithm != "" && k.Algorithm != hdr.Algorithm {
			continue
		}
		var key any
		switch pk := k.Key.(type) { // only these three ever reach Verify
		case *rsa.PublicKey:
			key = pk
		case *ecdsa.PublicKey:
			key = pk
		case ed25519.PublicKey:
			key = pk
		default:
			continue
		}
		if b, err := jws.Verify(key); err == nil {
			payload = b
			break
		}
	}
	if payload == nil {
		return p, "signature", ""
	}
	var c map[string]json.RawMessage
	if json.Unmarshal(payload, &c) != nil {
		return p, "claim", "the identity provider's ID token is not a JSON object"
	}
	str := func(name string) (string, bool) {
		var s string
		if r, ok := c[name]; !ok || json.Unmarshal(r, &s) != nil || bytes.TrimSpace(r)[0] != '"' {
			return "", false
		}
		return s, true
	}
	num := func(name string) (float64, bool) {
		var f float64
		if r, ok := c[name]; !ok || json.Unmarshal(r, &f) != nil || bytes.TrimSpace(r)[0] == 'n' || math.IsNaN(f) || math.IsInf(f, 0) {
			return 0, false
		}
		return f, true
	}
	// 3. The issuer, byte for byte.
	if iss, ok := str("iss"); !ok || iss != si.issuer {
		return p, "iss", ""
	}
	// 4. The audience holds the client ID; azp, if there, is the client ID, and it must be
	// there when the audience names more than one.
	var aud []string
	if one, ok := str("aud"); ok {
		aud = []string{one}
	} else if r, ok := c["aud"]; !ok || json.Unmarshal(r, &aud) != nil {
		return p, "aud", ""
	}
	found := false
	for _, a := range aud {
		found = found || a == si.clientID
	}
	azp, azpOK := str("azp")
	if _, there := c["azp"]; !found || (there && (!azpOK || azp != si.clientID)) || (len(aud) > 1 && !there) {
		return p, "aud", ""
	}
	// 5. The times.
	t := float64(now.Unix())
	exp, ok := num("exp")
	if !ok || t >= exp+clockSkew.Seconds() {
		return p, "time", "exp"
	}
	iat, ok := num("iat")
	if !ok || iat > t+clockSkew.Seconds() || iat < t-iatMaxAge.Seconds() {
		return p, "time", "iat"
	}
	if _, there := c["nbf"]; there {
		if nbf, ok := num("nbf"); !ok || nbf > t+clockSkew.Seconds() {
			return p, "time", "nbf"
		}
	}
	// 6. The nonce this sign-in started with.
	if got, ok := str("nonce"); !ok || subtle.ConstantTimeCompare([]byte(got), []byte(nonce)) != 1 {
		return p, "nonce", ""
	}
	// 7. The subject, and the other claims that become headers.
	sub, ok := str("sub")
	if !ok || !cleanValue(sub, maxValue) {
		return p, "sub", ""
	}
	p.Sub, p.Name = sub, sub
	email, hasEmail := str("email")
	verified := false
	if r, ok := c["email_verified"]; ok {
		verified = string(bytes.TrimSpace(r)) == "true" // the JSON value true, not the text "true"
	}
	if hasEmail && verified && cleanValue(email, maxValue) {
		p.Email = email
	}
	switch si.nameClaim {
	case "preferred_username":
		n, ok := str("preferred_username")
		if !ok || !cleanValue(n, maxValue) {
			return p, "claim", "the identity provider sent no usable preferred_username claim in the ID token"
		}
		p.Name = n
	case "email":
		if p.Email == "" {
			return p, "claim", "the identity provider sent no usable email claim that it says is verified in the ID token"
		}
		p.Name = p.Email
	}
	if r, there := c["groups"]; there {
		var gs []string
		if json.Unmarshal(r, &gs) != nil || bytes.TrimSpace(r)[0] != '[' {
			return p, "claim", "the identity provider sent a groups claim that is not a list of names"
		}
		if len(gs) > maxGroups {
			return p, "size", fmt.Sprintf("the identity provider sent more than %d groups", maxGroups)
		}
		for _, g := range gs {
			if len(g) > maxGroup {
				return p, "size", fmt.Sprintf("the identity provider sent a group name longer than %d bytes", maxGroup)
			}
			if !cleanValue(g, maxGroup) || strings.Contains(g, ",") {
				return p, "claim", "the identity provider sent a group name that is empty, or has a comma, a control character or a space at either end"
			}
		}
		p.Groups, p.HasGroups = gs, true
	}
	return p, "", ""
}

// cleanValue says whether s may become a header value: 1 to max bytes, valid UTF-8, no byte
// below 0x20 and no 0x7f, and no space at either end, which a server would trim away.
func cleanValue(s string, max int) bool {
	if s == "" || len(s) > max || s[0] == ' ' || s[len(s)-1] == ' ' {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < 0x20 || s[i] == 0x7f {
			return false
		}
	}
	return strings.ToValidUTF8(s, "") == s
}
