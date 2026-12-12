package main

// `nextgen debug oidc-provider` is the test identity provider of plans/c4-sign-in.md, D10: a
// small OpenID Connect provider on loopback, over TLS under a root it makes at start, that
// signs in one fixed person with no page and no prompt, and that lies on request, one lie at
// a time, so each of the gateway's checks on an ID token can be shown to refuse.
//
// It signs with ECDSA from Go's standard library, and shares no code with the gateway, which
// verifies with go-jose. It is a test tool: it has no accounts, and it must never listen
// anywhere but loopback.
//
//   GET  /.well-known/openid-configuration, /keys, /authorize, /end-session
//   POST /token
//   POST /test/person?sub=S[&username=U][&email=E][&groups=G1,G2|&groups=|&no-groups=1]
//                                                    who the next sign-in is, and the groups
//                                                    its ID token lists: family and admins when
//                                                    groups is not given, none for "groups=",
//                                                    and no groups claim with no-groups=1
//   POST /test/fault?name=N                           the lie to tell; "none" stops lying
//   GET  /test/count                                  token requests so far
//
// It logs each request's path, and never a code, a token or the client secret.

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hmac"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/subtle"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"flag"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

const debugOIDCProviderUsage = "debug oidc-provider --listen 127.0.0.1:PORT --issuer URL --client-id ID --client-secret-file F --redirect-uri URI --ca-out FILE"

// oidcFaults are the lies, and what each tests.
var oidcFaults = map[string]string{
	"none":             "no lie",
	"iss":              "the ID token names another issuer",
	"aud":              "the ID token is for another client",
	"azp":              "the ID token is for two clients and has no azp",
	"azp-other":        "the ID token's azp is another client",
	"nonce":            "the ID token has another nonce",
	"no-nonce":         "the ID token has no nonce",
	"expired":          "the ID token expired two minutes ago",
	"iat-future":       "the ID token was issued ten minutes from now",
	"iat-old":          "the ID token was issued twenty minutes ago",
	"alg-none":         "the ID token is unsigned, with alg none",
	"hs256":            "the ID token is signed with HS256 under the client secret",
	"unknown-key":      "the ID token is signed by a key that is not in the key set, under the published key's kid",
	"unknown-kid":      "the ID token is signed by a key that is not in the key set, under its own kid",
	"no-kid":           "the ID token has no kid (accepted: the key set holds one key)",
	"bad-signature":    "the ID token's payload was changed after signing",
	"sub-control":      "the subject has a line feed in it",
	"sub-empty":        "the subject is empty",
	"groups-many":      "the ID token has 65 groups",
	"groups-comma":     "a group has a comma in it",
	"groups-string":    "the groups claim is one string",
	"email-unverified": "the email is not verified (accepted, with no email header)",
	"no-id-token":      "the token answer has no ID token",
	"token-redirect":   "the token endpoint answers with a redirect",
	"token-500":        "the token endpoint answers 500 with a text of its own",
	"error":            "the authorization endpoint sends the person back with an error",
	"reuse-code":       "a code is redeemed as often as it is sent",
	"no-pkce":          "the code verifier is not checked",
	// Lies about the provider's own description and its key set, for the control plane.
	"desc-issuer":         "the description names another issuer",
	"desc-big":            "the description is over 1 MiB",
	"desc-hs-only":        "the description offers only HS256 and none",
	"desc-mixed":          "the description also lists RS256, HS256 and none, and the key carries an x5u member (accepted: ES384 and RS256 are kept, the member is dropped)",
	"desc-redirect":       "the description's address answers with a redirect to another host",
	"desc-keys-elsewhere": "the description puts the key set on another host",
	"keys-weak":           "the key set holds only keys that must never be used: a symmetric key, an RSA key of 1024 bits, a key with its private part, and a key for HS256",
}

type oidcPerson struct {
	Sub, Username, Email string
	Groups               []string // the groups claim; nil with NoGroups
	NoGroups             bool     // the ID token has no groups claim
}

// oidcDefaultGroups are the groups of a person set without groups=, as before groups could be set.
var oidcDefaultGroups = []string{"family", "admins"}

type oidcCode struct {
	challenge, nonce, redirect string
	person                     oidcPerson
	used                       bool
	made                       time.Time
}

type oidcProvider struct {
	issuer, clientID, clientSecret, redirectURI string
	key, otherKey                               *ecdsa.PrivateKey
	kid                                         string

	mu     sync.Mutex
	person oidcPerson
	fault  string
	codes  map[string]*oidcCode
	tokens int
}

func debugOIDCProvider(args []string) int {
	fs := flag.NewFlagSet("debug oidc-provider", flag.ContinueOnError)
	listen := fs.String("listen", "", "a loopback address and port")
	issuer := fs.String("issuer", "", "the issuer, an https URL that reaches --listen")
	clientID := fs.String("client-id", "", "the one client")
	secretFile := fs.String("client-secret-file", "", "a file holding the client's secret")
	redirectURI := fs.String("redirect-uri", "", "the client's one redirect URI")
	caOut := fs.String("ca-out", "", "where to write the root that signs this listener's certificate")
	downFile := fs.String("down-file", "", "while this file exists, every connection is closed before it is answered: the provider is down, and comes back with the same root")
	fail := func(a ...any) int {
		fmt.Fprintln(os.Stderr, append([]any{"nextgen debug oidc-provider:"}, a...)...)
		return exitError
	}
	if fs.Parse(args) != nil || fs.NArg() > 0 || *listen == "" || *issuer == "" || *clientID == "" || *secretFile == "" || *redirectURI == "" || *caOut == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugOIDCProviderUsage)
		return exitError
	}
	host, _, err := net.SplitHostPort(*listen)
	if err != nil {
		return fail(err)
	}
	if ip := net.ParseIP(host); ip == nil || !ip.IsLoopback() {
		return fail("--listen must be a loopback address: this provider signs anyone in")
	}
	iu, err := url.Parse(*issuer)
	if err != nil || iu.Scheme != "https" || iu.Host == "" {
		return fail("--issuer must be an https URL")
	}
	sec, err := os.ReadFile(*secretFile)
	if err != nil {
		return fail(err)
	}
	p := &oidcProvider{issuer: *issuer, clientID: *clientID, clientSecret: strings.TrimRight(string(sec), "\r\n"),
		redirectURI: *redirectURI, fault: "none", codes: map[string]*oidcCode{},
		person: oidcPerson{Sub: "test-person-1", Username: "tester", Email: "tester@example.test", Groups: oidcDefaultGroups}}
	if p.clientSecret == "" {
		return fail("the client secret is empty")
	}
	if p.key, err = ecdsa.GenerateKey(elliptic.P384(), rand.Reader); err != nil {
		return fail(err)
	}
	if p.otherKey, err = ecdsa.GenerateKey(elliptic.P384(), rand.Reader); err != nil {
		return fail(err)
	}
	p.kid = "test-" + oidcRand(6)
	cert, rootPEM, err := oidcListenerCert(iu.Hostname(), host)
	if err != nil {
		return fail(err)
	}
	if err := os.WriteFile(*caOut, rootPEM, 0o644); err != nil {
		return fail(err)
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /.well-known/openid-configuration", p.discovery)
	mux.HandleFunc("GET /keys", p.keys)
	mux.HandleFunc("GET /authorize", p.authorize)
	mux.HandleFunc("POST /token", p.token)
	mux.HandleFunc("GET /end-session", func(w http.ResponseWriter, r *http.Request) { fmt.Fprintln(w, "signed out of the test provider") })
	mux.HandleFunc("POST /test/person", p.setPerson)
	mux.HandleFunc("POST /test/fault", p.setFault)
	mux.HandleFunc("GET /test/count", func(w http.ResponseWriter, r *http.Request) {
		p.mu.Lock()
		defer p.mu.Unlock()
		fmt.Fprintln(w, p.tokens)
	})
	logged := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Printf("%s %s\n", r.Method, r.URL.Path) // the path only: a query can hold a code
		mux.ServeHTTP(w, r)
	})
	inner, err := net.Listen("tcp", *listen)
	if err != nil {
		return fail(err)
	}
	ln := tls.NewListener(oidcGate{inner, *downFile}, &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12})
	fmt.Printf("test provider: issuer %s, listening on %s, signing as %s; it signs anyone in and is for tests only\n", p.issuer, ln.Addr(), p.person.Sub)
	srv := &http.Server{Handler: logged, ReadHeaderTimeout: 10 * time.Second}
	return fail(srv.Serve(ln))
}

// oidcGate closes every connection it accepts while its file exists (--down-file).
type oidcGate struct {
	net.Listener
	down string
}

func (g oidcGate) Accept() (net.Conn, error) {
	for {
		c, err := g.Listener.Accept()
		if err != nil || g.down == "" {
			return c, err
		}
		if _, err := os.Stat(g.down); err != nil {
			return c, nil
		}
		c.Close()
	}
}

func oidcRand(n int) string {
	b := make([]byte, n)
	rand.Read(b)
	return base64.RawURLEncoding.EncodeToString(b)
}

// oidcListenerCert makes a P-384 root and a leaf for the issuer's host and the listen address.
func oidcListenerCert(name, ip string) (tls.Certificate, []byte, error) {
	rootKey, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	now := time.Now()
	root := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "nextgen test provider root"},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(48 * time.Hour), IsCA: true, BasicConstraintsValid: true,
		KeyUsage: x509.KeyUsageCertSign}
	rootDER, err := x509.CreateCertificate(rand.Reader, root, root, &rootKey.PublicKey, rootKey)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	leafKey, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	leaf := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: name},
		NotBefore: now.Add(-time.Hour), NotAfter: now.Add(48 * time.Hour), KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, IPAddresses: []net.IP{net.ParseIP(ip)}}
	if net.ParseIP(name) == nil {
		leaf.DNSNames = []string{name}
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leaf, root, &leafKey.PublicKey, rootKey)
	if err != nil {
		return tls.Certificate{}, nil, err
	}
	return tls.Certificate{Certificate: [][]byte{leafDER}, PrivateKey: leafKey},
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rootDER}), nil
}

// lie is the fault set now.
func (p *oidcProvider) lie() string {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.fault
}

func (p *oidcProvider) discovery(w http.ResponseWriter, r *http.Request) {
	doc := p.description()
	switch p.lie() {
	case "desc-issuer":
		doc["issuer"] = "https://accounts.elsewhere.example"
	case "desc-big":
		doc["padding"] = strings.Repeat("x", 1<<20)
	case "desc-hs-only":
		doc["id_token_signing_alg_values_supported"] = []string{"HS256", "none"}
	case "desc-mixed":
		doc["id_token_signing_alg_values_supported"] = []string{"ES384", "RS256", "HS256", "none"}
	case "desc-keys-elsewhere":
		doc["jwks_uri"] = "https://keys.elsewhere.example/keys"
	case "desc-redirect":
		http.Redirect(w, r, "https://elsewhere.example/.well-known/openid-configuration", http.StatusFound)
		return
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(doc)
}

func (p *oidcProvider) description() map[string]any {
	return (map[string]any{
		"issuer":                                p.issuer,
		"authorization_endpoint":                p.issuer + "/authorize",
		"token_endpoint":                        p.issuer + "/token",
		"jwks_uri":                              p.issuer + "/keys",
		"end_session_endpoint":                  p.issuer + "/end-session",
		"response_types_supported":              []string{"code"},
		"subject_types_supported":               []string{"public"},
		"id_token_signing_alg_values_supported": []string{"ES384"},
		"scopes_supported":                      []string{"openid", "profile", "email", "groups"},
		"code_challenge_methods_supported":      []string{"S256"},
		"token_endpoint_auth_methods_supported": []string{"client_secret_basic", "client_secret_post"},
	})
}

func (p *oidcProvider) keys(w http.ResponseWriter, r *http.Request) {
	pub := p.key.PublicKey
	x, y := make([]byte, 48), make([]byte, 48)
	pub.X.FillBytes(x)
	pub.Y.FillBytes(y)
	b64 := base64.RawURLEncoding.EncodeToString
	good := map[string]string{"kty": "EC", "crv": "P-384", "use": "sig", "alg": "ES384", "kid": p.kid, "x": b64(x), "y": b64(y)}
	keys := []map[string]string{good}
	switch p.lie() {
	case "desc-mixed":
		good["x5u"] = "https://elsewhere.example/chain.pem" // a member the control plane must not pass on
	case "keys-weak":
		weak, err := rsa.GenerateKey(rand.Reader, 1024)
		if err != nil {
			http.Error(w, "no key", http.StatusInternalServerError)
			return
		}
		keys = []map[string]string{
			{"kty": "oct", "kid": "symmetric", "k": b64([]byte("a symmetric key a provider must never publish"))},
			{"kty": "RSA", "kid": "rsa-1024", "use": "sig", "n": b64(weak.N.Bytes()), "e": "AQAB"},
			{"kty": "EC", "crv": "P-384", "kid": "with-private-part", "x": b64(x), "y": b64(y), "d": b64(p.otherKey.D.FillBytes(make([]byte, 48)))},
			{"kty": "EC", "crv": "P-384", "kid": "for-hs256", "alg": "HS256", "x": b64(x), "y": b64(y)},
		}
	}
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(map[string]any{"keys": keys})
}

func (p *oidcProvider) setPerson(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	if q.Get("sub") == "" {
		http.Error(w, "sub is required", http.StatusBadRequest)
		return
	}
	person := oidcPerson{Sub: q.Get("sub"), Username: q.Get("username"), Email: q.Get("email"), Groups: oidcDefaultGroups}
	switch {
	case q.Get("no-groups") == "1":
		person.Groups, person.NoGroups = nil, true
	case q.Has("groups") && q.Get("groups") == "":
		person.Groups = []string{}
	case q.Has("groups"):
		person.Groups = strings.Split(q.Get("groups"), ",")
	}
	p.mu.Lock()
	p.person = person
	p.mu.Unlock()
	fmt.Fprintln(w, "the next sign-in is", q.Get("sub"))
}

func (p *oidcProvider) setFault(w http.ResponseWriter, r *http.Request) {
	name := r.URL.Query().Get("name")
	what, ok := oidcFaults[name]
	if !ok {
		var names []string
		for n := range oidcFaults {
			names = append(names, n)
		}
		sort.Strings(names)
		http.Error(w, "no such fault; the faults are: "+strings.Join(names, " "), http.StatusBadRequest)
		return
	}
	p.mu.Lock()
	p.fault = name
	p.mu.Unlock()
	fmt.Printf("fault: %s\n", name)
	fmt.Fprintf(w, "%s: %s\n", name, what)
}

// authorize signs the fixed person in at once and sends the browser back with a code.
func (p *oidcProvider) authorize(w http.ResponseWriter, r *http.Request) {
	q := r.URL.Query()
	// A correct provider never redirects to an address it does not know.
	if q.Get("client_id") != p.clientID || q.Get("redirect_uri") != p.redirectURI {
		http.Error(w, "unknown client or redirect_uri", http.StatusBadRequest)
		return
	}
	back := func(v url.Values) {
		if s := q.Get("state"); s != "" {
			v.Set("state", s)
		}
		http.Redirect(w, r, p.redirectURI+"?"+v.Encode(), http.StatusFound)
	}
	p.mu.Lock()
	fault, person := p.fault, p.person
	p.mu.Unlock()
	if fault == "error" {
		back(url.Values{"error": {"access_denied"}, "error_description": {"DESCRIPTION-MARKER the person said no"}})
		return
	}
	scopes := strings.Fields(q.Get("scope"))
	openid := false
	for _, s := range scopes {
		openid = openid || s == "openid"
	}
	if q.Get("response_type") != "code" || !openid {
		back(url.Values{"error": {"invalid_request"}})
		return
	}
	if q.Get("code_challenge") == "" || q.Get("code_challenge_method") != "S256" {
		back(url.Values{"error": {"invalid_request"}, "error_description": {"PKCE with S256 is required"}})
		return
	}
	code := oidcRand(24)
	p.mu.Lock()
	for k, c := range p.codes {
		if time.Since(c.made) > 5*time.Minute {
			delete(p.codes, k)
		}
	}
	p.codes[code] = &oidcCode{challenge: q.Get("code_challenge"), nonce: q.Get("nonce"), redirect: q.Get("redirect_uri"), person: person, made: time.Now()}
	p.mu.Unlock()
	back(url.Values{"code": {code}})
}

func (p *oidcProvider) tokenError(w http.ResponseWriter, status int, code string) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": code, "error_description": "DESCRIPTION-MARKER from the test provider"})
}

func (p *oidcProvider) token(w http.ResponseWriter, r *http.Request) {
	p.mu.Lock()
	p.tokens++
	fault := p.fault
	p.mu.Unlock()
	if err := r.ParseForm(); err != nil {
		p.tokenError(w, http.StatusBadRequest, "invalid_request")
		return
	}
	// The client: HTTP Basic with each part form-encoded (RFC 6749, 2.3.1), or in the body.
	id, secret := r.PostForm.Get("client_id"), r.PostForm.Get("client_secret")
	if u, pw, ok := r.BasicAuth(); ok {
		var e1, e2 error
		id, e1 = url.QueryUnescape(u)
		secret, e2 = url.QueryUnescape(pw)
		if e1 != nil || e2 != nil {
			p.tokenError(w, http.StatusUnauthorized, "invalid_client")
			return
		}
	}
	if id != p.clientID || subtle.ConstantTimeCompare([]byte(secret), []byte(p.clientSecret)) != 1 {
		p.tokenError(w, http.StatusUnauthorized, "invalid_client")
		return
	}
	switch fault {
	case "token-redirect":
		http.Redirect(w, r, p.issuer+"/token?again=1", http.StatusTemporaryRedirect)
		return
	case "token-500":
		http.Error(w, "DESCRIPTION-MARKER the test provider fell over", http.StatusInternalServerError)
		return
	}
	if r.PostForm.Get("grant_type") != "authorization_code" {
		p.tokenError(w, http.StatusBadRequest, "unsupported_grant_type")
		return
	}
	p.mu.Lock()
	c := p.codes[r.PostForm.Get("code")]
	ok := c != nil && (!c.used || fault == "reuse-code") && time.Since(c.made) < 5*time.Minute
	if c != nil {
		c.used = true
	}
	p.mu.Unlock()
	if !ok || r.PostForm.Get("redirect_uri") != c.redirect {
		p.tokenError(w, http.StatusBadRequest, "invalid_grant")
		return
	}
	if fault != "no-pkce" {
		sum := sha256.Sum256([]byte(r.PostForm.Get("code_verifier")))
		if base64.RawURLEncoding.EncodeToString(sum[:]) != c.challenge {
			p.tokenError(w, http.StatusBadRequest, "invalid_grant")
			return
		}
	}
	ans := map[string]any{"access_token": "ACCESS-TOKEN-MARKER-" + oidcRand(12), "token_type": "Bearer", "expires_in": 300,
		"refresh_token": "REFRESH-TOKEN-MARKER-" + oidcRand(12)}
	if fault != "no-id-token" {
		ans["id_token"] = p.idToken(c, fault)
	}
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("Cache-Control", "no-store")
	_ = json.NewEncoder(w).Encode(ans)
}

// idToken makes the ID token, with the lie asked for.
func (p *oidcProvider) idToken(c *oidcCode, fault string) string {
	now := time.Now().Unix()
	cl := map[string]any{"iss": p.issuer, "aud": p.clientID, "sub": c.person.Sub, "iat": now, "exp": now + 300, "nonce": c.nonce}
	if !c.person.NoGroups {
		cl["groups"] = c.person.Groups
	}
	if c.person.Username != "" {
		cl["preferred_username"] = c.person.Username
	}
	if c.person.Email != "" {
		cl["email"], cl["email_verified"] = c.person.Email, true
	}
	switch fault {
	case "iss":
		cl["iss"] = p.issuer + "/other"
	case "aud":
		cl["aud"] = "another-client"
	case "azp":
		cl["aud"] = []string{p.clientID, "another-client"}
	case "azp-other":
		cl["azp"] = "another-client"
	case "nonce":
		cl["nonce"] = "another-nonce"
	case "no-nonce":
		delete(cl, "nonce")
	case "expired":
		cl["iat"], cl["exp"] = now-420, now-120
	case "iat-future":
		cl["iat"], cl["exp"] = now+600, now+900
	case "iat-old":
		cl["iat"] = now - 1200
	case "sub-control":
		cl["sub"] = c.person.Sub + "\nX-Nextgen-User: someone-else"
	case "sub-empty":
		cl["sub"] = ""
	case "groups-many":
		var gs []string
		for i := 0; i < 65; i++ {
			gs = append(gs, fmt.Sprintf("g%d", i))
		}
		cl["groups"] = gs
	case "groups-comma":
		cl["groups"] = []string{"family,admins"}
	case "groups-string":
		cl["groups"] = "family"
	case "email-unverified":
		cl["email_verified"] = false
	}
	hdr := map[string]string{"alg": "ES384", "typ": "JWT", "kid": p.kid}
	key := p.key
	switch fault {
	case "alg-none":
		hdr["alg"] = "none"
	case "hs256":
		hdr["alg"] = "HS256"
	case "unknown-key":
		key = p.otherKey
	case "unknown-kid":
		key, hdr["kid"] = p.otherKey, "another-kid"
	case "no-kid":
		delete(hdr, "kid")
	}
	enc := func(v any) string {
		b, _ := json.Marshal(v)
		return base64.RawURLEncoding.EncodeToString(b)
	}
	signing := enc(hdr) + "." + enc(cl)
	var sig []byte
	switch hdr["alg"] {
	case "none":
	case "HS256":
		m := hmac.New(sha256.New, []byte(p.clientSecret))
		m.Write([]byte(signing))
		sig = m.Sum(nil)
	default:
		sum := sha512.Sum384([]byte(signing))
		rr, ss, err := ecdsa.Sign(rand.Reader, key, sum[:])
		if err != nil {
			return ""
		}
		sig = make([]byte, 96)
		rr.FillBytes(sig[:48])
		ss.FillBytes(sig[48:])
	}
	if fault == "bad-signature" {
		cl["sub"] = "someone-else"
		signing = enc(hdr) + "." + enc(cl)
	}
	return signing + "." + base64.RawURLEncoding.EncodeToString(sig)
}
