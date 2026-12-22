package gateway

// The proxy. Caddy is the model for its behaviour; it is not a dependency.
//
// - 443: TLS, with the certificate chosen by server name: an exact name first, then the
//   wildcard one label up. A name no certificate covers, or no name, fails the handshake.
//   HTTP/1.1 and HTTP/2. The Host header must equal the server name, or 421.
// - 80: GET or HEAD of /.nextgen/root.pem, whatever the host, is the cluster's root (root.go);
//   any other method there is 405. A target that does not begin with / is 400, whatever the host.
//   Every other request is a 308 to the same URL over HTTPS for a routed host, and 404 for
//   anything else.
// - A host with no route on this address gets 404 "not found". The answer is the same for
//   every unknown host and names no other route.
// - A route with no ready instance gets 503 at once.
// - Requests go by host to an instance's IPv6 address and port, round robin over the ready
//   ones. X-Forwarded-For, -Host and -Proto are set; any the client sent are dropped first.
//   Identity headers the client sent are removed, in every spelling a backend might fold
//   into one of them (strip). WebSocket and other upgrades pass through.
// - A route that requires sign-in is served by signin.go: the app is reached only with a
//   valid sign-in cookie, and then with the identity headers the gateway sets.
// - A certificate pair that does not load is skipped and logged; the certificate held for its
//   names before stays in use, and every other certificate and route is served as given.
// - Limits: request headers 64 KiB and 10 s to arrive; idle client connections 120 s; no
//   limit on a body or a whole response, so long downloads, uploads and WebSockets live.
//   To an instance: 3 s to connect, 60 s for the response headers, response headers 64 KiB.

import (
	"bytes"
	"context"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"log"
	"net"
	"net/http"
	"net/http/httputil"
	"net/netip"
	"net/url"
	"os"
	"os/signal"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// IdentityHeaders are removed from every request before it is proxied, with every header
// under IdentityPrefixes. They are names that common apps trust from a proxy in front of them.
// No list of these can be complete: an app behind the gateway should be set to trust the
// X-Nextgen- headers and no others.
var IdentityHeaders = []string{
	"X-Forwarded-User", "X-Forwarded-Email", "X-Forwarded-Preferred-Username", "X-Forwarded-Groups",
	"X-Forwarded-Access-Token", "X-Auth-Request-User", "X-Auth-Request-Email",
	"X-Auth-Request-Preferred-Username", "X-Auth-Request-Groups", "X-Auth-Request-Access-Token",
	"X-Remote-User", "Remote-User", "Remote-Email", "Remote-Groups", "Remote-Name",
	"X-Webauth-User", "X-Webauth-Email",
}

// IdentityPrefix is the gateway's own prefix: it sets the headers under it on a signed-in
// route (signin.go), and removes every one a client sent, on every route.
const IdentityPrefix = "X-Nextgen-"

// IdentityPrefixes are removed whole: the gateway's own prefix, and the three families of
// IdentityHeaders that have more members than any list would hold.
var IdentityPrefixes = []string{IdentityPrefix, "X-Auth-Request-", "X-Remote-", "X-Webauth-"}

const (
	headerBytes   = 64 << 10
	headerTimeout = 10 * time.Second
	idleTimeout   = 120 * time.Second
	dialTimeout   = 3 * time.Second
	respTimeout   = 60 * time.Second
	redial        = time.Second
)

const (
	routePublic     = iota // anyone may reach it
	routeSignedIn          // a person must sign in first
	routeSignInHost        // the gateway's sign-in host: the callback and nothing else
)

type route struct {
	name  string
	kind  int
	host  string
	id    string      // a signed-in route's identity
	si    *signIn     // its gateway's sign-in settings; nil: not ready, and it answers 503
	seals *routeSeals // nil with si, or when the route has no usable identity
	// groups narrow a signed-in route (plans/home-cluster.md, 1.3): a person is admitted only
	// when their sign-in lists one of them. nil: every signed-in person is admitted. Never
	// logged and never shown: a refusal names the route only.
	groups map[string]bool
	// members are a members route's persons (plans/first-fifteen-minutes.md, decision 5): only a
	// built-in sign-in of one of them is served. nil on every other route. Never logged.
	members map[string]bool
	ready   []string
	rr      atomic.Uint64
	// done is closed when a snapshot loads without this route: the same name, kind, address,
	// host and groups. Its open connections, WebSockets and other upgraded ones among them, end
	// then. A route kept from one snapshot to the next keeps its channel; one whose groups
	// changed does not, so a person a change of groups leaves out loses an open WebSocket too.
	done chan struct{}
}

// admits says whether a signed-in person may reach the route: always on a route with no
// groups, and on one with groups only when the person's sign-in lists one of them. A person
// whose provider sent no groups claim is in no group.
func (r *route) admits(p *person) bool {
	if r.groups == nil {
		return true
	}
	for _, g := range p.Groups {
		if r.groups[g] {
			return true
		}
	}
	return false
}

// sameGroups says whether two routes are narrowed to the same groups.
func sameGroups(a, b map[string]bool) bool {
	if (a == nil) != (b == nil) || len(a) != len(b) {
		return false
	}
	for g := range a {
		if !b[g] {
			return false
		}
	}
	return true
}

func (r *route) pick() string {
	if len(r.ready) == 0 {
		return ""
	}
	return r.ready[int(r.rr.Add(1)-1)%len(r.ready)]
}

type table struct {
	byAddr  map[string]map[string]*route // address, then host
	certs   map[string]*tls.Certificate  // name, exact or "*.<domain>"
	signIns []*signIn
	root    servedRoot // the cluster's root, served on port 80 at RootPath (root.go)
}

type server struct {
	https, http *http.Server
}

// Options are Run's settings.
type Options struct {
	Socket string // the agent's socket
	// The test hooks. cmd/nextgen refuses them without NEXTGEN_TEST_HOOKS=1.
	TestSnapshot string // serve this file's snapshot, read again whenever it changes, and never dial the socket
	TestHTTPS    int    // listen here in place of 443
	TestHTTP     int    // listen here in place of 80
}

type gw struct {
	logf  func(string, ...any)
	ports [2]string // https, http
	t     atomic.Pointer[table]
	proxy *httputil.ReverseProxy

	used     usedStates    // the sign-in states the provider has redeemed a code for
	tokenSem chan struct{} // bounds the code exchanges in flight
	limit    tokenLimit    // bounds the code exchanges per source and overall
	busyMu   sync.Mutex
	busyAt   time.Time // the last log line for a refusal by a bound
	busyN    int       // such refusals since

	mu      sync.Mutex
	servers map[string]*server // by address
	retry   map[string]bool    // addresses whose listen failed
}

type ctxKey struct{}

// fwd is what the proxy needs to know of one request: the instance it goes to, and on a
// signed-in route who the person is.
type fwd struct {
	backend string
	issuer  string
	who     *person
}

// Run is `nextgen gateway`: it serves what the agent's socket says until SIGTERM.
func Run(o Options) int {
	lg := log.New(os.Stderr, "gateway: ", 0)
	g := &gw{logf: lg.Printf, servers: map[string]*server{}, retry: map[string]bool{}, ports: [2]string{"443", "80"},
		tokenSem: make(chan struct{}, tokenCalls)}
	if o.TestHTTPS > 0 {
		g.ports[0] = strconv.Itoa(o.TestHTTPS)
	}
	if o.TestHTTP > 0 {
		g.ports[1] = strconv.Itoa(o.TestHTTP)
	}
	g.t.Store(&table{byAddr: map[string]map[string]*route{}, certs: map[string]*tls.Certificate{}})
	tr := &http.Transport{
		DialContext:            (&net.Dialer{Timeout: dialTimeout, KeepAlive: 30 * time.Second}).DialContext,
		MaxIdleConnsPerHost:    16,
		IdleConnTimeout:        90 * time.Second,
		ResponseHeaderTimeout:  respTimeout,
		ExpectContinueTimeout:  time.Second,
		MaxResponseHeaderBytes: headerBytes,
		DisableCompression:     true,
	}
	g.proxy = &httputil.ReverseProxy{
		Transport: tr,
		Rewrite: func(pr *httputil.ProxyRequest) {
			f, _ := pr.In.Context().Value(ctxKey{}).(fwd)
			pr.SetURL(&url.URL{Scheme: "http", Host: f.backend})
			pr.Out.Host = pr.In.Host
			pr.SetXForwarded()
			strip(pr.Out.Header)
			strip(pr.Out.Trailer)
			stripCookies(pr.Out.Header)
			if f.who != nil { // after strip: what the app receives here is the gateway's, once
				setIdentity(pr.Out.Header, f.issuer, f.who)
			}
		},
		ModifyResponse: func(resp *http.Response) error {
			stripSetCookies(resp.Header)
			// A 101 is carried only when it is a WebSocket's: the app's answer to this
			// handshake's own key. Anything else that switches protocols is a 502.
			if resp.StatusCode == http.StatusSwitchingProtocols &&
				(resp.Request == nil || resp.Request.Header.Get("Sec-Websocket-Key") == "" ||
					resp.Header.Get("Sec-Websocket-Accept") != webSocketAccept(resp.Request.Header.Get("Sec-Websocket-Key"))) {
				return errors.New("the app switched protocols without a WebSocket handshake's answer; not carried")
			}
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			if !errors.Is(err, context.Canceled) {
				g.logf("%s: %v", hostOnly(r.Host), err)
			}
			refuse(w, http.StatusBadGateway, "bad gateway")
		},
		ErrorLog: lg,
	}
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, syscall.SIGTERM, syscall.SIGINT)
	if o.TestSnapshot != "" {
		g.logf("TEST HOOK: serving the snapshot in %s on ports %s and %s; the agent's socket is not used", o.TestSnapshot, g.ports[0], g.ports[1])
		go g.followFile(o.TestSnapshot)
	} else {
		go g.follow(o.Socket)
	}
	go func() {
		for range time.Tick(5 * time.Second) {
			g.mu.Lock()
			again := len(g.retry) > 0
			g.mu.Unlock()
			if again {
				g.listen()
			}
		}
	}()
	<-stop
	g.logf("stopping")
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	g.mu.Lock()
	for _, s := range g.servers {
		_ = s.http.Shutdown(ctx)
		_ = s.https.Shutdown(ctx)
	}
	g.mu.Unlock()
	return 0
}

// follow reads snapshots from the agent for the life of the process.
func (g *gw) follow(socket string) {
	quiet := false
	for {
		c, err := Dial(socket)
		if err != nil {
			if !quiet {
				g.logf("agent socket: %v; serving the last snapshot, redialling every %v", err, redial)
				quiet = true
			}
			time.Sleep(redial)
			continue
		}
		quiet = false
		g.logf("connected to the agent")
		r := NewReader(c)
		for {
			s, err := r.Next()
			if err != nil {
				g.logf("agent connection lost (%v); serving the last snapshot", err)
				break
			}
			g.load(s)
		}
		c.Close()
		time.Sleep(redial)
	}
}

// followFile is the test hook: it loads the snapshot in a file, and again whenever the file
// changes. A file that does not parse is logged and the last snapshot stays.
func (g *gw) followFile(path string) {
	var last []byte
	for ; ; time.Sleep(200 * time.Millisecond) {
		b, err := os.ReadFile(path)
		if err != nil || bytes.Equal(b, last) {
			continue
		}
		last = b
		var s Snapshot
		if err := json.Unmarshal(b, &s); err != nil {
			g.logf("TEST HOOK: %s does not parse as a snapshot; serving the last one", path)
			continue
		}
		g.load(&s)
	}
}

// load replaces the table and makes the listeners match it.
func (g *gw) load(s *Snapshot) {
	old := g.t.Load()
	t := &table{byAddr: map[string]map[string]*route{}, certs: map[string]*tls.Certificate{}}
	var certNotes []string
	var skipped []string // the names of pairs that did not load
	note := func(names []string, leaf *x509.Certificate, kept bool) {
		fp := sha256.Sum256(leaf.Raw)
		n := fmt.Sprintf("%s (sha256 %s, until %s)", strings.Join(names, ","), hex.EncodeToString(fp[:6]), leaf.NotAfter.UTC().Format("2006-01-02"))
		if kept {
			n += " kept from before"
		}
		certNotes = append(certNotes, n)
	}
	for _, c := range s.Certs {
		kp, err := tls.X509KeyPair([]byte(c.CertPEM), []byte(c.KeyPEM))
		var leaf *x509.Certificate
		if err == nil {
			leaf, err = x509.ParseCertificate(kp.Certificate[0])
		}
		if err != nil {
			// One bad pair costs only itself. The parse error names no key material.
			names := c.Names
			if len(names) == 0 {
				names = pemNames(c.CertPEM)
			}
			g.logf("certificate %v: %v; skipped", names, err)
			skipped = append(skipped, names...)
			continue
		}
		kp.Leaf = leaf
		names := c.Names
		if len(names) == 0 {
			names = leaf.DNSNames
		}
		for _, n := range names {
			t.certs[strings.ToLower(n)] = &kp
		}
		note(names, leaf, false)
	}
	// A name whose new pair did not load keeps the certificate it was served with before.
	for _, n := range skipped {
		n = strings.ToLower(n)
		if t.certs[n] != nil {
			continue // a good pair for the same name came in this snapshot
		}
		if was := old.certs[n]; was != nil {
			t.certs[n] = was
			note([]string{n}, was.Leaf, true)
		} else {
			g.logf("certificate %s: none is held from before; the name is not served", n)
		}
	}
	// Sign-in: one entry per gateway. An entry that does not pass its checks leaves the
	// gateway with none, and its signed-in routes answer 503.
	signIns := map[string]*signIn{}
	sHosts := map[string]string{} // gateway, then the sign-in host to reserve even when the entry is bad
	for _, e := range s.SignIns {
		if _, twice := signIns[e.Gateway]; twice {
			g.logf("sign-in for gateway %s: two entries; its signed-in routes answer 503", e.Gateway)
			signIns[e.Gateway] = nil
			continue
		}
		if h := strings.ToLower(e.Host); validHost(h) {
			sHosts[e.Gateway] = h
		}
		si, err := newSignIn(e)
		if err != nil { // the error names a field and never a value
			g.logf("sign-in for gateway %s: %v; its signed-in routes answer 503", e.Gateway, err)
		}
		signIns[e.Gateway] = si
	}
	var notes []string
	for _, gwy := range s.Gateways {
		a, err := netip.ParseAddr(gwy.Address)
		if err != nil {
			g.logf("gateway %s: address %q: %v", gwy.Name, gwy.Address, err)
			continue
		}
		addr := a.String()
		hosts := t.byAddr[addr]
		if hosts == nil {
			hosts = map[string]*route{}
			t.byAddr[addr] = hosts
		}
		ready := 0
		add := func(r Route, kind int, groups, members map[string]bool) *route {
			rt := &route{name: r.Name, kind: kind, host: strings.ToLower(r.Host), groups: groups, members: members}
			if was := old.byAddr[addr][rt.host]; was != nil && was.name == rt.name && was.kind == kind && sameGroups(was.groups, groups) && sameGroups(was.members, members) && was.done != nil {
				rt.done = was.done
			} else {
				rt.done = make(chan struct{})
			}
			for _, b := range r.Backends {
				if b.Ready {
					rt.ready = append(rt.ready, b.Addr)
				}
			}
			if len(rt.ready) > 0 {
				ready++
			}
			hosts[rt.host] = rt
			return rt
		}
		for _, r := range gwy.Routes {
			if r.Who != "" && r.Who != "public" { // never serve to anyone what asked for less
				g.logf("gateway %s: route %s says who %q among the public routes; not served", gwy.Name, r.Name, r.Who)
				continue
			}
			add(r, routePublic, nil, nil)
		}
		si := signIns[gwy.Name]
		signedIn := func(r Route, groups, members map[string]bool) {
			if was := hosts[strings.ToLower(r.Host)]; was != nil && (was.kind == routePublic || was.groups == nil && groups != nil || was.members == nil && members != nil) {
				g.logf("gateway %s: host %s is both route %s and route %s; served as %s, which admits fewer", gwy.Name, r.Host, was.name, r.Name, r.Name)
			}
			rt := add(r, routeSignedIn, groups, members)
			rt.id, rt.si = r.ID, si
			if si == nil {
				return
			}
			if members != nil && !si.builtIn { // members are persons the cluster admitted, never a provider's subjects
				g.logf("gateway %s: route %s is a members route and the gateway's sign-in is not built-in; it answers 503", gwy.Name, r.Name)
				return
			}
			if !validRouteID(r.ID) {
				g.logf("gateway %s: route %s has no usable identity; it answers 503", gwy.Name, r.Name)
				return
			}
			if rt.seals, err = newRouteSeals(si.keys, r.ID); err != nil {
				g.logf("gateway %s: route %s: %v; it answers 503", gwy.Name, r.Name, err)
			}
		}
		for _, r := range gwy.SignedInRoutes {
			if r.Who != "signed-in" || len(r.Groups) > 0 {
				g.logf("gateway %s: route %s says who %q with %d groups among the signed-in routes; not served", gwy.Name, r.Name, r.Who, len(r.Groups))
				continue
			}
			signedIn(r, nil, nil)
		}
		// A route narrowed to groups comes last, so that of two routes at one host the one
		// that admits fewer people is served. One with no group would admit every signed-in
		// person, so it is not served.
		for _, r := range gwy.GroupRoutes {
			if r.Who != "signed-in" || len(r.Groups) == 0 {
				g.logf("gateway %s: route %s says who %q with %d groups among the routes narrowed to groups; not served", gwy.Name, r.Name, r.Who, len(r.Groups))
				continue
			}
			groups := make(map[string]bool, len(r.Groups))
			for _, gr := range r.Groups {
				groups[gr] = true
			}
			signedIn(r, groups, nil)
		}
		// A members route comes after them: of two routes at one host, it admits fewer. Its
		// list may be empty, and then it admits no one.
		for _, r := range gwy.MemberRoutes {
			if r.Who != "members" || len(r.Groups) > 0 {
				g.logf("gateway %s: route %s says who %q with %d groups among the members routes; not served", gwy.Name, r.Name, r.Who, len(r.Groups))
				continue
			}
			members := make(map[string]bool, len(r.Members))
			for _, m := range r.Members {
				members[m] = true
			}
			signedIn(r, nil, members)
		}
		// The sign-in host is its own entry. It takes its host from any route: no route's
		// app is ever served where the provider sends codes.
		if h := sHosts[gwy.Name]; h != "" {
			if was := hosts[h]; was != nil {
				g.logf("gateway %s: route %s is at the sign-in host %s; the route is not served", gwy.Name, was.name, h)
			}
			hosts[h] = &route{name: "sign-in host of " + gwy.Name, kind: routeSignInHost, host: h, si: si}
		}
		if si != nil {
			t.signIns = append(t.signIns, si)
			notes = append(notes, si.String())
		}
		note := fmt.Sprintf("%s on %s: %d routes, %d of them signed-in, %d of those narrowed to groups, %d with a ready instance", gwy.Name, addr,
			len(gwy.Routes)+len(gwy.SignedInRoutes)+len(gwy.GroupRoutes)+len(gwy.MemberRoutes), len(gwy.SignedInRoutes)+len(gwy.GroupRoutes), len(gwy.GroupRoutes), ready)
		if len(gwy.MemberRoutes) > 0 {
			note += fmt.Sprintf(", %d members routes", len(gwy.MemberRoutes))
		}
		notes = append(notes, note)
	}
	// The root port 80 serves is set before the table is stored, and never after.
	var rootNote string
	t.root, rootNote = rootOf(t.certs)
	g.t.Store(t)
	// End the connections of every route this snapshot dropped or changed in kind.
	kept := map[chan struct{}]bool{}
	for _, hosts := range t.byAddr {
		for _, rt := range hosts {
			kept[rt.done] = true
		}
	}
	ended := 0
	for _, hosts := range old.byAddr {
		for _, rt := range hosts {
			if rt.done != nil && !kept[rt.done] {
				close(rt.done)
				kept[rt.done] = true // closed once
				ended++
			}
		}
	}
	if ended > 0 {
		g.logf("%d routes removed: their open connections end now", ended)
	}
	for _, si := range old.signIns { // the settings were rebuilt: let the old ones' idle connections go
		if si.tr != nil { // a built-in sign-in has none
			si.tr.CloseIdleConnections()
		}
	}
	sort.Strings(notes)
	g.logf("loaded: %s; certificates: %s; %s", orNone(notes), orNone(certNotes), rootNote)
	g.listen()
}

func orNone(s []string) string {
	if len(s) == 0 {
		return "none"
	}
	return strings.Join(s, "; ")
}

// listen opens 443 and 80 on each address in the table, and closes those no longer in it.
func (g *gw) listen() {
	t := g.t.Load()
	g.mu.Lock()
	defer g.mu.Unlock()
	for addr, s := range g.servers {
		if _, ok := t.byAddr[addr]; !ok {
			go func() {
				ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
				defer cancel()
				_ = s.http.Shutdown(ctx)
				_ = s.https.Shutdown(ctx)
			}()
			delete(g.servers, addr)
			g.logf("closed %s", addr)
		}
	}
	for addr := range t.byAddr {
		if g.servers[addr] != nil {
			continue
		}
		s, err := g.open(addr)
		if err != nil {
			if !g.retry[addr] {
				g.logf("listen on %s: %v; retrying every 5s", addr, err)
			}
			g.retry[addr] = true
			continue
		}
		delete(g.retry, addr)
		g.servers[addr] = s
	}
	for addr := range g.retry {
		if _, ok := t.byAddr[addr]; !ok {
			delete(g.retry, addr)
		}
	}
}

func (g *gw) open(addr string) (*server, error) {
	l443, err := net.Listen("tcp", net.JoinHostPort(addr, g.ports[0]))
	if err != nil {
		return nil, err
	}
	l80, err := net.Listen("tcp", net.JoinHostPort(addr, g.ports[1]))
	if err != nil {
		l443.Close()
		return nil, err
	}
	el := log.New(os.Stderr, "gateway: "+addr+": ", 0)
	s := &server{
		https: &http.Server{Handler: g.secure(addr), ReadHeaderTimeout: headerTimeout, IdleTimeout: idleTimeout,
			MaxHeaderBytes: headerBytes, ErrorLog: el,
			TLSConfig: &tls.Config{MinVersion: tls.VersionTLS12, GetCertificate: g.cert}},
		http: &http.Server{Handler: g.plain(addr), ReadHeaderTimeout: headerTimeout, IdleTimeout: idleTimeout,
			MaxHeaderBytes: headerBytes, ErrorLog: el},
	}
	go func() { _ = s.https.ServeTLS(l443, "", "") }()
	go func() { _ = s.http.Serve(l80) }()
	g.logf("listening on %s %s and %s", addr, g.ports[0], g.ports[1])
	return s, nil
}

func (g *gw) cert(hello *tls.ClientHelloInfo) (*tls.Certificate, error) {
	name := strings.ToLower(strings.TrimSuffix(hello.ServerName, "."))
	if name == "" {
		return nil, errors.New("no server name")
	}
	certs := g.t.Load().certs
	if c := certs[name]; c != nil {
		return c, nil
	}
	if i := strings.IndexByte(name, '.'); i > 0 {
		if c := certs["*"+name[i:]]; c != nil {
			return c, nil
		}
	}
	return nil, errors.New("no certificate for this name")
}

func (g *gw) secure(addr string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host := hostOnly(r.Host)
		if r.TLS == nil || host != strings.ToLower(r.TLS.ServerName) {
			refuse(w, http.StatusMisdirectedRequest, "misdirected request")
			return
		}
		hosts := g.t.Load().byAddr[addr] // one table for the whole request
		rt := hosts[host]
		if rt == nil {
			refuse(w, http.StatusNotFound, "not found")
			return
		}
		// On every route, public ones too: nothing but a WebSocket leaves HTTP.
		if why := notCarried(r); why != "" {
			refuse(w, http.StatusBadRequest, why)
			return
		}
		switch rt.kind {
		case routePublic:
			g.forward(w, r, rt, nil)
		case routeSignedIn:
			g.serveSignedIn(w, r, rt)
		case routeSignInHost:
			g.serveSignInHost(w, r, rt, hosts)
		default:
			refuse(w, http.StatusNotFound, "not found")
		}
	})
}

// notCarried says why a request that asks to leave HTTP is refused, or "". After a 101 the
// gateway is a pipe: it reads no more headers, so it strips and sets none. It therefore
// carries one upgrade only, a WebSocket (RFC 6455), whose bytes after the handshake are
// frames and not requests. An upgrade to HTTP/2 over clear text (h2c), any other upgrade
// token, a list of tokens, an HTTP2-Settings header and CONNECT are refused: each would let
// a client send the app requests the gateway never sees.
func notCarried(r *http.Request) string {
	if r.Method == http.MethodConnect {
		return "CONNECT is not carried"
	}
	var up []string
	for k, v := range r.Header {
		switch foldName(k) {
		case "http2-settings":
			return "an upgrade to HTTP/2 is not carried"
		case "upgrade":
			up = append(up, v...)
		}
	}
	if len(up) == 0 {
		return ""
	}
	if len(up) != 1 || !strings.EqualFold(strings.TrimSpace(up[0]), "websocket") {
		return "only a WebSocket upgrade is carried"
	}
	key, err := base64.StdEncoding.DecodeString(r.Header.Get("Sec-Websocket-Key"))
	if r.Method != http.MethodGet || r.ProtoMajor != 1 || !upgrades(r) || err != nil || len(key) != 16 ||
		len(r.Header.Values("Sec-Websocket-Key")) != 1 || r.Header.Get("Sec-Websocket-Version") != "13" {
		return "not a WebSocket handshake"
	}
	return ""
}

// webSocketAccept is the Sec-WebSocket-Accept a server gives for a handshake's key (RFC 6455, 4.2.2).
func webSocketAccept(key string) string {
	sum := sha1.Sum([]byte(key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"))
	return base64.StdEncoding.EncodeToString(sum[:])
}

// forward proxies a request to one of the route's ready instances. who is the person on a
// signed-in route and nil on a public one; only signin.go passes one.
func (g *gw) forward(w http.ResponseWriter, r *http.Request, rt *route, who *person) {
	b := rt.pick()
	if b == "" {
		w.Header().Set("Retry-After", "1")
		refuse(w, http.StatusServiceUnavailable, "no instance is ready")
		return
	}
	f := fwd{backend: b, who: who}
	if who != nil {
		f.issuer = rt.si.issuer
	}
	ctx, cancel := context.WithCancel(context.WithValue(r.Context(), ctxKey{}, f))
	defer cancel()
	if rt.done != nil {
		// The reverse proxy closes an upgraded connection when its request's context ends.
		go func() {
			select {
			case <-rt.done:
				cancel()
			case <-ctx.Done():
			}
		}()
	}
	g.proxy.ServeHTTP(w, r.WithContext(ctx))
}

// validRouteID says whether s can be a route's identity: 1 to 64 of 0-9, a-f and "-".
func validRouteID(s string) bool {
	if s == "" || len(s) > 64 {
		return false
	}
	for i := 0; i < len(s); i++ {
		if !(s[i] >= '0' && s[i] <= '9' || s[i] >= 'a' && s[i] <= 'f' || s[i] == '-') {
			return false
		}
	}
	return true
}

// pemNames is the DNS names of the first certificate in a PEM text, for a log line.
func pemNames(text string) []string {
	blk, _ := pem.Decode([]byte(text))
	if blk == nil {
		return nil
	}
	c, err := x509.ParseCertificate(blk.Bytes)
	if err != nil {
		return nil
	}
	return c.DNSNames
}

func (g *gw) plain(addr string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t := g.t.Load() // one table for the whole request
		// The one path that is not a redirect: matched on the request's own bytes, with no
		// query, before the host is looked at (root.go).
		if r.RequestURI == RootPath {
			serveRoot(w, r, t.root)
			return
		}
		// The redirect appends the target to the host, so a target that does not begin with "/"
		// (such as "x:.evil.example/", or "*") would name another host. An absolute address is
		// read for its path, which begins with "/".
		uri := r.URL.RequestURI()
		if !strings.HasPrefix(uri, "/") {
			refuse(w, http.StatusBadRequest, "bad request: the target must begin with /")
			return
		}
		host := hostOnly(r.Host)
		if t.byAddr[addr][host] == nil {
			refuse(w, http.StatusNotFound, "not found")
			return
		}
		http.Redirect(w, r, "https://"+host+uri, http.StatusPermanentRedirect)
	})
}

func refuse(w http.ResponseWriter, code int, msg string) {
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(code)
	fmt.Fprintln(w, msg)
}

func hostOnly(h string) string {
	if x, _, err := net.SplitHostPort(h); err == nil {
		h = x
	}
	return strings.ToLower(strings.TrimSuffix(h, "."))
}

// strip removes every header a client sent under a reserved name. A name is compared as a
// backend might fold it: without regard to case, with "_" read as "-" (a CGI-style server
// turns both X-Nextgen-User and X_Nextgen_User into HTTP_X_NEXTGEN_USER), and without spaces
// around it. Go's server has already merged repeats of one spelling into one entry, and
// refused a name with a space inside it, so every value of every spelling goes.
func strip(h http.Header) {
	for k := range h {
		if reserved(k) {
			delete(h, k)
		}
	}
}

// foldName is a header's name as the most forgiving backend would read it.
func foldName(k string) string {
	b := []byte(strings.Trim(k, " \t"))
	for i, c := range b {
		switch {
		case c >= 'A' && c <= 'Z':
			b[i] = c + 'a' - 'A'
		case c == '_':
			b[i] = '-'
		}
	}
	return string(b)
}

var reservedNames, reservedPrefixes = func() (map[string]bool, []string) {
	m := map[string]bool{}
	for _, n := range IdentityHeaders {
		m[foldName(n)] = true
	}
	var p []string
	for _, n := range IdentityPrefixes {
		p = append(p, foldName(n))
	}
	return m, p
}()

// reserved says whether a header's name, in any spelling, is one the gateway removes.
func reserved(name string) bool {
	n := foldName(name)
	if reservedNames[n] {
		return true
	}
	for _, p := range reservedPrefixes {
		if strings.HasPrefix(n, p) {
			return true
		}
	}
	return false
}
