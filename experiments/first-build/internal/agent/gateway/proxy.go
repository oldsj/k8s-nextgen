package gateway

// The proxy. Caddy is the model for its behaviour; it is not a dependency.
//
// - 443: TLS, with the certificate chosen by server name: an exact name first, then the
//   wildcard one label up. A name no certificate covers, or no name, fails the handshake.
//   HTTP/1.1 and HTTP/2. The Host header must equal the server name, or 421.
// - 80: a 308 to the same URL over HTTPS for a routed host; anything else is refused.
// - A host with no route on this address gets 404 "not found". The answer is the same for
//   every unknown host and names no other route.
// - A route with no ready instance gets 503 at once.
// - Requests go by host to an instance's IPv6 address and port, round robin over the ready
//   ones. X-Forwarded-For, -Host and -Proto are set; any the client sent are dropped first.
//   Identity headers the client sent are removed (IdentityHeaders). WebSocket and other
//   upgrades pass through.
// - Limits: request headers 64 KiB and 10 s to arrive; idle client connections 120 s; no
//   limit on a body or a whole response, so long downloads, uploads and WebSockets live.
//   To an instance: 3 s to connect, 60 s for the response headers, response headers 64 KiB.

import (
	"context"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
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
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

// IdentityHeaders are removed from every request before it is proxied. The X-Nextgen- prefix
// is reserved for the sign-in slice, which will set X-Nextgen-User, X-Nextgen-Email and
// X-Nextgen-Groups; the others are names that common apps trust from a proxy.
var IdentityHeaders = []string{
	"X-Forwarded-User", "X-Forwarded-Email", "X-Forwarded-Preferred-Username", "X-Forwarded-Groups",
	"X-Forwarded-Access-Token", "X-Auth-Request-User", "X-Auth-Request-Email",
	"X-Auth-Request-Preferred-Username", "X-Auth-Request-Groups", "X-Auth-Request-Access-Token",
	"X-Remote-User", "Remote-User", "Remote-Email", "Remote-Groups", "Remote-Name",
	"X-Webauth-User", "X-Webauth-Email",
}

// IdentityPrefix is the reserved prefix; every header that starts with it is removed.
const IdentityPrefix = "X-Nextgen-"

const (
	headerBytes   = 64 << 10
	headerTimeout = 10 * time.Second
	idleTimeout   = 120 * time.Second
	dialTimeout   = 3 * time.Second
	respTimeout   = 60 * time.Second
	redial        = time.Second
)

type route struct {
	name  string
	ready []string
	rr    atomic.Uint64
}

func (r *route) pick() string {
	if len(r.ready) == 0 {
		return ""
	}
	return r.ready[int(r.rr.Add(1)-1)%len(r.ready)]
}

type table struct {
	byAddr map[string]map[string]*route // address, then host
	certs  map[string]*tls.Certificate  // name, exact or "*.<domain>"
}

type server struct {
	https, http *http.Server
}

type gw struct {
	logf  func(string, ...any)
	t     atomic.Pointer[table]
	proxy *httputil.ReverseProxy

	mu      sync.Mutex
	servers map[string]*server // by address
	retry   map[string]bool    // addresses whose listen failed
}

type ctxKey struct{}

// Run is `nextgen gateway`: it serves what the agent's socket says until SIGTERM.
func Run(socket string) int {
	lg := log.New(os.Stderr, "gateway: ", 0)
	g := &gw{logf: lg.Printf, servers: map[string]*server{}, retry: map[string]bool{}}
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
			b, _ := pr.In.Context().Value(ctxKey{}).(string)
			pr.SetURL(&url.URL{Scheme: "http", Host: b})
			pr.Out.Host = pr.In.Host
			pr.SetXForwarded()
			strip(pr.Out.Header)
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
	go g.follow(socket)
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

// load replaces the table and makes the listeners match it.
func (g *gw) load(s *Snapshot) {
	t := &table{byAddr: map[string]map[string]*route{}, certs: map[string]*tls.Certificate{}}
	var certNotes []string
	for _, c := range s.Certs {
		kp, err := tls.X509KeyPair([]byte(c.CertPEM), []byte(c.KeyPEM))
		if err != nil {
			g.logf("certificate %v: %v", c.Names, err) // the parse error names no key material
			continue
		}
		leaf, err := x509.ParseCertificate(kp.Certificate[0])
		if err != nil {
			g.logf("certificate %v: %v", c.Names, err)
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
		fp := sha256.Sum256(leaf.Raw)
		certNotes = append(certNotes, fmt.Sprintf("%s (sha256 %s, until %s)", strings.Join(names, ","),
			hex.EncodeToString(fp[:6]), leaf.NotAfter.UTC().Format("2006-01-02")))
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
		for _, r := range gwy.Routes {
			rt := &route{name: r.Name}
			for _, b := range r.Backends {
				if b.Ready {
					rt.ready = append(rt.ready, b.Addr)
				}
			}
			if len(rt.ready) > 0 {
				ready++
			}
			hosts[strings.ToLower(r.Host)] = rt
		}
		notes = append(notes, fmt.Sprintf("%s on %s: %d routes, %d with a ready instance", gwy.Name, addr, len(gwy.Routes), ready))
	}
	g.t.Store(t)
	sort.Strings(notes)
	g.logf("loaded: %s; certificates: %s", orNone(notes), orNone(certNotes))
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
	l443, err := net.Listen("tcp", net.JoinHostPort(addr, "443"))
	if err != nil {
		return nil, err
	}
	l80, err := net.Listen("tcp", net.JoinHostPort(addr, "80"))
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
	g.logf("listening on %s 443 and 80", addr)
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
		rt := g.t.Load().byAddr[addr][host]
		if rt == nil {
			refuse(w, http.StatusNotFound, "not found")
			return
		}
		b := rt.pick()
		if b == "" {
			w.Header().Set("Retry-After", "1")
			refuse(w, http.StatusServiceUnavailable, "no instance is ready")
			return
		}
		g.proxy.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), ctxKey{}, b)))
	})
}

func (g *gw) plain(addr string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		host := hostOnly(r.Host)
		if g.t.Load().byAddr[addr][host] == nil {
			refuse(w, http.StatusNotFound, "not found")
			return
		}
		http.Redirect(w, r, "https://"+host+r.URL.RequestURI(), http.StatusPermanentRedirect)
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

func strip(h http.Header) {
	for _, n := range IdentityHeaders {
		h.Del(n)
	}
	for k := range h {
		if strings.HasPrefix(k, IdentityPrefix) {
			delete(h, k)
		}
	}
}
