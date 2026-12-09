package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"os"
	"path/filepath"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authority"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/secrets"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// The control plane's TLS listener (plans/node-link.md, N1). The cluster's authority is made
// from the secret provider's root key at every start, its pin printed and its certificate
// written to DIR/authority.pem; with --listen-tls, a second http.Server serves the same handler
// over TLS 1.3 (internal/authority). DIR/authority.pem and DIR/nextgen.tls-addr are outputs,
// rewritten at each start and never read back.

const (
	authorityFile = "authority.pem"
	tlsAddrFile   = "nextgen.tls-addr"

	// The TLS listener faces the network: a connection that sends no request headers, or
	// does not finish its handshake, within tlsHeaderTimeout is closed; so is one idle for
	// tlsIdleTimeout between requests. Request headers are capped at tlsMaxHeader bytes. A
	// request's body must arrive within tlsBodyTimeout of its headers (bodyDeadline).
	tlsHeaderTimeout = 10 * time.Second
	tlsIdleTimeout   = 2 * time.Minute
	tlsMaxHeader     = 64 << 10
	tlsBodyTimeout   = 30 * time.Second
)

type tlsOptions struct {
	listen   *string
	leafLife *time.Duration
}

func tlsFlags(fs *flag.FlagSet) *tlsOptions {
	return &tlsOptions{
		listen:   fs.String("listen-tls", "", "also serve the API and the node route over TLS 1.3 on this IP and port (port 0 picks one), with a certificate from the cluster's authority; the address is written to DIR/nextgen.tls-addr"),
		leafLife: fs.Duration("tls-leaf-life", 0, "test hook, with NEXTGEN_TEST_HOOKS=1: how long each TLS leaf certificate lives (default 7 days); it is renewed at two-thirds of it"),
	}
}

// check refuses bad TLS flags before anything is opened.
func (o *tlsOptions) check() error {
	if *o.leafLife != 0 && os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		return errors.New("--tls-leaf-life is a test hook; it needs NEXTGEN_TEST_HOOKS=1")
	}
	if *o.leafLife < 0 {
		return errors.New("--tls-leaf-life must be positive")
	}
	if *o.listen != "" {
		if _, err := netip.ParseAddrPort(*o.listen); err != nil {
			return fmt.Errorf("--listen-tls %s: an IP and port, such as 0.0.0.0:7643 or [::1]:0, written as an IP", *o.listen)
		}
	}
	return nil
}

// start makes the authority, prints its pin, writes DIR/authority.pem and, with --listen-tls,
// serves h over TLS and writes DIR/nextgen.tls-addr. stop ends the TLS listener and removes
// that file; it may be called more than once.
func (o *tlsOptions) start(ctx context.Context, dir string, sp *secrets.File, s store.Store, h http.Handler) (stop func(), err error) {
	cluster, err := clusterID(ctx, s)
	if err != nil {
		return nil, err
	}
	var ips []net.IP
	if *o.listen != "" {
		ap := netip.MustParseAddrPort(*o.listen)
		ips = append(ips, net.IP(ap.Addr().Unmap().AsSlice()))
	}
	seed := sp.AuthoritySeed()
	a, err := authority.New(seed, cluster, *o.leafLife, ips...)
	clear(seed)
	if err != nil {
		return nil, err
	}
	if err := writeOutput(filepath.Join(dir, authorityFile), a.PEM(), 0o644); err != nil {
		return nil, err
	}
	fmt.Printf("cluster authority %s (its certificate: %s)\n", a.Pin(), filepath.Join(dir, authorityFile))
	addrFile := filepath.Join(dir, tlsAddrFile)
	os.Remove(addrFile)
	if *o.listen == "" {
		return func() {}, nil
	}
	ln, err := net.Listen("tcp", *o.listen)
	if err != nil {
		return nil, err
	}
	p := new(http.Protocols)
	p.SetHTTP1(true) // HTTP/1.1 only: the node route hijacks the connection
	// The timeouts that leave the hijacked node route alone (plans/node-link.md, N2). The
	// header timeout also bounds the TLS handshake (net/http uses the smallest of the read
	// header, read and write timeouts for it), and the read deadline is lifted once the
	// headers are in; Accept clears every deadline when it takes the connection. There is no
	// ReadTimeout or WriteTimeout: they would cut the API's streamed responses (subscribe) and
	// a long request. A request's body is bounded by bodyDeadline instead, before the token
	// is looked at too. Still unbounded: how long a response takes to write, and how many
	// connections are open. A node session is bounded by its own deadlines: the hello's, the
	// silence, and each frame's write (nodeproto.WriteTimeout).
	srv := &http.Server{Handler: logTLS(bodyDeadline(h)), TLSConfig: a.ServerConfig(), Protocols: p,
		ReadHeaderTimeout: tlsHeaderTimeout, IdleTimeout: tlsIdleTimeout, MaxHeaderBytes: tlsMaxHeader}
	go func() {
		if err := srv.ServeTLS(ln, "", ""); err != nil && !errors.Is(err, http.ErrServerClosed) {
			fmt.Fprintf(os.Stderr, "the TLS listener stopped: %v\n", err)
		}
	}()
	if err := writeOutput(addrFile, []byte(ln.Addr().String()+"\n"), 0o600); err != nil {
		srv.Close()
		return nil, err
	}
	fmt.Printf("listening with TLS on %s\n", ln.Addr())
	var once sync.Once
	return func() {
		once.Do(func() {
			sctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
			defer cancel()
			srv.Shutdown(sctx)
			os.Remove(addrFile)
		})
	}, nil
}

// clusterID is the cluster's identifier, the root tenant's ID, read in one short view.
func clusterID(ctx context.Context, s store.Store) (string, error) {
	v, err := s.Read(ctx, store.DefaultBudget)
	if err != nil {
		return "", err
	}
	defer v.Close()
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return "", err
	}
	return root.ID.String(), nil
}

// logTLS logs each request the TLS listener passes on, its method, path and peer only, so a
// handshake that fails can be shown to have reached nothing.
func logTLS(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		fmt.Printf("tls request %s %s from %s\n", r.Method, r.URL.Path, r.RemoteAddr)
		h.ServeHTTP(w, r)
	})
}

// bodyDeadline bounds a request body's read on the TLS listener (the verification's L2). With
// no ReadTimeout nothing else does: net/http waits for an unread body of under 256 KiB before
// it writes the response, so a client that sent headers and a Content-Length but no body held
// its connection, with no token at all. The read deadline is set once the headers are in and
// lifted when the body has been read to its end, so a handler that works on after reading is
// not cut off. A request with no body (every GET: the node route, which hijacks, and
// subscribe, which streams) is left as it was. net/http sets the next request's deadlines
// itself.
func bodyDeadline(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.ContentLength != 0 && r.Body != nil && r.Body != http.NoBody {
			rc := http.NewResponseController(w)
			if rc.SetReadDeadline(time.Now().Add(tlsBodyTimeout)) == nil {
				r.Body = &deadlineBody{ReadCloser: r.Body, lift: func() { rc.SetReadDeadline(time.Time{}) }}
			}
		}
		h.ServeHTTP(w, r)
	})
}

// deadlineBody lifts the read deadline once its body has been read to the end.
type deadlineBody struct {
	io.ReadCloser
	lift func()
	once sync.Once
}

func (b *deadlineBody) Read(p []byte) (int, error) {
	n, err := b.ReadCloser.Read(p)
	if err == io.EOF {
		b.once.Do(b.lift)
	}
	return n, err
}

// writeOutput writes an output file whole: a temporary file, then a rename.
func writeOutput(path string, b []byte, mode os.FileMode) error {
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, b, mode); err != nil {
		return err
	}
	if err := os.Chmod(tmp, mode); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}
