package main

// The node link's client trust check and its key-exchange refusals, attacked in process
// (plans/node-link.md, "Independent verification"). Each case runs a real TLS 1.3 handshake
// over a pipe: one end is trust.ClientConfig or authority.ServerConfig, the other a crafted
// peer. Run with: go test ./verify/attack/nodelink/ -run . -v

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"net"
	"strings"
	"testing"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authority"
	"github.com/oldsj/k8s-nextgen/internal/authority/trust"
	"github.com/oldsj/k8s-nextgen/internal/authz"
)

// TestTokenTimes: how S0111's comparison (authz.AddedAfter) reads a token line's time in other
// forms. Only a later instant may pass; every form it cannot read, or cannot order against the
// last sighting, must fail closed.
func TestTokenTimes(t *testing.T) {
	at := time.Date(2026, 12, 9, 15, 0, 0, 500_000_000, time.UTC)
	cases := []struct {
		added string
		want  bool
	}{
		{"2026-12-09T15:00:00.400000000Z", false},
		{"2026-12-09T15:00:00.500000000Z", false},
		{"2026-12-09T15:00:00.600000000Z", true},
		{"2026-12-09T15:00:00Z", false},
		{"2026-12-09T15:00:01Z", true},
		{"2026-12-09T16:00:00.600000000+01:00", true},
		{"2026-12-09T14:00:00.600000000-01:00", true},
		{"2026-12-09T16:00:00.400000000+01:00", false},
		{"2026-12-09T15:00:00,6Z", false},
		{"2026-12-09t15:00:00.6z", false},
		{" 2026-12-09T15:00:01Z", false},
		{"2026-12-09T15:00:00.5000000001Z", false},
		{"2026-12-09 15:00:01Z", false},
		{"1765292401", false},
		{"", false},
	}
	for _, c := range cases {
		got := authz.AddedAfter(c.added, at)
		if got != c.want {
			t.Errorf("HELD NOT: AddedAfter(%q, %s) = %v, want %v", c.added, at.Format(time.RFC3339Nano), got, c.want)
		} else {
			t.Logf("held: %q -> %v", c.added, got)
		}
	}
	// A line written by a machine whose clock is ahead passes for as long as the clock is ahead:
	// the plan's recorded cost, shown here.
	t.Logf("a line dated 9999 passes: %v", authz.AddedAfter("9999-12-31T23:59:59.000000000Z", at))
}

func seed(b byte) []byte {
	s := make([]byte, 48)
	for i := range s {
		s[i] = b
	}
	return s
}

func p384(t *testing.T) *ecdsa.PrivateKey {
	k, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

type spec struct {
	name     string
	dns      []string
	eku      []x509.ExtKeyUsage
	ca       bool
	sigAlg   x509.SignatureAlgorithm
	from, to time.Time
}

// mint signs a certificate for pub with parent's key (parent nil: self-signed).
func mint(t *testing.T, s spec, pub any, parent *x509.Certificate, signer any) *x509.Certificate {
	if s.from.IsZero() {
		s.from, s.to = time.Now().Add(-time.Hour), time.Now().Add(time.Hour)
	}
	if s.sigAlg == 0 {
		s.sigAlg = x509.ECDSAWithSHA384
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(time.Now().UnixNano()), Subject: pkix.Name{CommonName: s.name},
		DNSNames: s.dns, ExtKeyUsage: s.eku, NotBefore: s.from, NotAfter: s.to, SignatureAlgorithm: s.sigAlg,
		KeyUsage: x509.KeyUsageDigitalSignature}
	if s.ca {
		tmpl.IsCA, tmpl.BasicConstraintsValid, tmpl.KeyUsage = true, true, x509.KeyUsageCertSign|x509.KeyUsageDigitalSignature
	}
	if parent == nil {
		parent = tmpl
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, parent, pub, signer)
	if err != nil {
		t.Fatal(err)
	}
	c, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// handshake runs one TLS handshake over a pipe and returns the client's and the server's errors.
func handshake(client, server *tls.Config) (error, error) {
	a, b := net.Pipe()
	defer a.Close()
	defer b.Close()
	a.SetDeadline(time.Now().Add(5 * time.Second))
	b.SetDeadline(time.Now().Add(5 * time.Second))
	serr := make(chan error, 1)
	go func() {
		s := tls.Server(b, server)
		err := s.Handshake()
		if err != nil {
			b.Close()
		}
		serr <- err
	}()
	c := tls.Client(a, client)
	cerr := c.Handshake()
	if cerr != nil {
		a.Close()
	}
	return cerr, <-serr
}

// crafted is a server that offers this chain with this key, under the node link's own rules
// (TLS 1.3, the hybrid group), so only the chain differs from the real control plane.
func crafted(key any, chain ...*x509.Certificate) *tls.Config {
	var raw [][]byte
	for _, c := range chain {
		raw = append(raw, c.Raw)
	}
	return &tls.Config{MinVersion: tls.VersionTLS13, CurvePreferences: []tls.CurveID{trust.Group},
		Certificates: []tls.Certificate{{Certificate: raw, PrivateKey: key}}}
}

// TestTrust: every chain but the real one is refused by the client, and the refusal comes from
// the client's own check (its error), not from luck.
func TestTrust(t *testing.T) {
	real, err := authority.New(seed(7), "cluster-a", 0)
	if err != nil {
		t.Fatal(err)
	}
	other, err := authority.New(seed(9), "cluster-b", 0)
	if err != nil {
		t.Fatal(err)
	}
	pins := []string{real.Pin()}
	ak, err := authority.KeyFromSeed(seed(7))
	if err != nil {
		t.Fatal(err)
	}
	authCert := mustParse(t, real.PEM())
	otherCert := mustParse(t, other.PEM())
	otherKey, err := authority.KeyFromSeed(seed(9))
	if err != nil {
		t.Fatal(err)
	}
	leafOK := spec{name: trust.ServerName, dns: []string{trust.ServerName}, eku: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}

	type tc struct {
		name   string
		server *tls.Config
		want   string // a substring of the client's error; "" means it must succeed
	}
	var cases []tc
	cases = append(cases, tc{"control: the real control plane", real.ServerConfig(), ""})
	cases = append(cases, tc{"a control plane with another root key", other.ServerConfig(), "not the pinned one"})

	k := p384(t)
	self := mint(t, spec{name: trust.ServerName, dns: []string{trust.ServerName}, eku: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}, ca: true}, &k.PublicKey, nil, k)
	cases = append(cases, tc{"a self-signed leaf for the fixed name, alone", crafted(k, self), "sent 1 certificates"})
	cases = append(cases, tc{"a self-signed leaf for the fixed name, twice", crafted(k, self, self), "not the pinned one"})
	cases = append(cases, tc{"a self-signed leaf and the real authority", crafted(k, self, authCert), "the control plane's certificate"})

	ok := mint(t, spec{name: "x", dns: []string{trust.ServerName}, eku: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}, &k.PublicKey, otherCert, otherKey)
	cases = append(cases, tc{"a leaf signed by another key, with the real authority", crafted(k, ok, authCert), "the control plane's certificate"})

	realLeaf, _ := real.Leaf()
	rl := mustParseDER(t, realLeaf.Certificate[0])
	cases = append(cases, tc{"the real leaf and authority, without the leaf's key", crafted(k, rl, authCert), "verif"})

	good := mint(t, leafOK, &k.PublicKey, authCert, ak)
	cases = append(cases, tc{"control: a leaf the real authority signed, crafted here", crafted(k, good, authCert), ""})
	cases = append(cases, tc{"a chain of 1: the good leaf alone", crafted(k, good), "sent 1 certificates"})
	cases = append(cases, tc{"a chain of 3: the good leaf, the authority twice", crafted(k, good, authCert, authCert), "sent 3 certificates"})
	ik := p384(t)
	inter := mint(t, spec{name: "intermediate", ca: true}, &ik.PublicKey, authCert, ak)
	viaInter := mint(t, leafOK, &k.PublicKey, inter, ik)
	cases = append(cases, tc{"a chain of 3 through an intermediate", crafted(k, viaInter, inter, authCert), "sent 3 certificates"})
	cases = append(cases, tc{"an intermediate's leaf sent as a chain of 2", crafted(k, viaInter, authCert), "the control plane's certificate"})

	noSA := leafOK
	noSA.eku = []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth}
	cases = append(cases, tc{"a leaf for client authentication only", crafted(k, mint(t, noSA, &k.PublicKey, authCert, ak), authCert), "usage"})
	noEKU := leafOK
	noEKU.eku = nil
	cases = append(cases, tc{"a leaf with no extended key usage at all (Go reads it as any usage; L1, now refused)", crafted(k, mint(t, noEKU, &k.PublicKey, authCert, ak), authCert), "does not name server authentication"})
	expired := leafOK
	expired.from, expired.to = time.Now().Add(-3*time.Hour), time.Now().Add(-time.Hour)
	cases = append(cases, tc{"an expired leaf", crafted(k, mint(t, expired, &k.PublicKey, authCert, ak), authCert), "expired"})
	future := leafOK
	future.from, future.to = time.Now().Add(time.Hour), time.Now().Add(3*time.Hour)
	cases = append(cases, tc{"a leaf not yet valid", crafted(k, mint(t, future, &k.PublicKey, authCert, ak), authCert), "expired or is not yet valid"})
	otherName := leafOK
	otherName.dns = []string{"control-plane.example.com"}
	cases = append(cases, tc{"a leaf for another name", crafted(k, mint(t, otherName, &k.PublicKey, authCert, ak), authCert), "valid for"})
	sha256leaf := leafOK
	sha256leaf.sigAlg = x509.ECDSAWithSHA256
	cases = append(cases, tc{"a leaf signed with SHA-256", crafted(k, mint(t, sha256leaf, &k.PublicKey, authCert, ak), authCert), "P-384 key signed with ECDSA and SHA-384"})
	k256, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	cases = append(cases, tc{"a P-256 leaf", crafted(k256, mint(t, leafOK, &k256.PublicKey, authCert, ak), authCert), "P-384 key signed with ECDSA and SHA-384"})

	notCA := mint(t, spec{name: "not a CA"}, &ak.PublicKey, nil, ak)
	cases = append(cases, tc{"the pinned key in a certificate that is not a CA", crafted(k, mint(t, leafOK, &k.PublicKey, notCA, ak), notCA), "not a CA"})
	ca256 := mint(t, spec{name: "ca sha256", ca: true, sigAlg: x509.ECDSAWithSHA256}, &ak.PublicKey, nil, ak)
	cases = append(cases, tc{"the pinned key as a CA self-signed with SHA-256", crafted(k, mint(t, leafOK, &k.PublicKey, ca256, ak), ca256), "not a CA"})
	// The pinned key in a CA certificate signed by another key: the pin matches, the
	// authority is not self-signed.
	crossCA := mint(t, spec{name: "cross", ca: true}, &ak.PublicKey, otherCert, otherKey)
	cases = append(cases, tc{"the pinned key in a CA certificate another key signed", crafted(k, mint(t, leafOK, &k.PublicKey, crossCA, ak), crossCA), "not self-signed"})
	// The authority certificate as the leaf: the pinned key signs the handshake itself.
	cases = append(cases, tc{"the authority's certificate as its own leaf", crafted(ak, authCert, authCert), "the control plane's certificate"})

	for _, c := range cases {
		cerr, _ := handshake(trust.ClientConfig(pins), c.server)
		switch {
		case c.want == "" && cerr != nil:
			t.Errorf("%s: refused, want accepted: %v", c.name, cerr)
		case c.want != "" && cerr == nil:
			t.Errorf("HELD NOT: %s: accepted", c.name)
		case c.want != "" && !strings.Contains(cerr.Error(), c.want):
			t.Errorf("%s: refused, but not by the expected rule (want %q): %v", c.name, c.want, cerr)
		case c.want == "" && strings.HasPrefix(c.name, "control:"):
			t.Logf("accepted, as it must be: %s", c.name)
		case c.want == "":
			t.Logf("ACCEPTED, a finding (low): %s", c.name)
		default:
			t.Logf("held: %s: %v", c.name, cerr)
		}
	}
}

// TestDowngrade: neither end completes a handshake with anything but TLS 1.3 and the hybrid group.
func TestDowngrade(t *testing.T) {
	real, err := authority.New(seed(7), "cluster-a", 0)
	if err != nil {
		t.Fatal(err)
	}
	pins := []string{real.Pin()}
	realLeaf, _ := real.Leaf()
	groups := map[string][]tls.CurveID{
		"X25519 only":         {tls.X25519},
		"X25519MLKEM768 only": {tls.X25519MLKEM768},
		"P-384 only":          {tls.CurveP384},
		"P-256 and P-384":     {tls.CurveP256, tls.CurveP384},
		"SecP256r1MLKEM768":   {tls.SecP256r1MLKEM768},
	}
	for name, g := range groups {
		// The control plane against a client offering only these groups.
		cli := &tls.Config{InsecureSkipVerify: true, CurvePreferences: g, MinVersion: tls.VersionTLS12}
		if cerr, serr := handshake(cli, real.ServerConfig()); cerr == nil {
			t.Errorf("HELD NOT: the control plane accepted a client with %s", name)
		} else {
			t.Logf("held: control plane vs client %s: client %v; server %v", name, cerr, serr)
		}
		// The agent's client against a server offering only these groups, with the real chain.
		srv := &tls.Config{Certificates: []tls.Certificate{*realLeaf}, CurvePreferences: g, MinVersion: tls.VersionTLS12}
		if cerr, _ := handshake(trust.ClientConfig(pins), srv); cerr == nil {
			t.Errorf("HELD NOT: the client accepted a server with %s", name)
		} else {
			t.Logf("held: client vs server %s: %v", name, cerr)
		}
	}
	// TLS 1.2, each way.
	cli := &tls.Config{InsecureSkipVerify: true, MaxVersion: tls.VersionTLS12}
	if cerr, serr := handshake(cli, real.ServerConfig()); cerr == nil {
		t.Errorf("HELD NOT: the control plane accepted TLS 1.2")
	} else {
		t.Logf("held: control plane vs a TLS 1.2 client: %v; server %v", cerr, serr)
	}
	srv := &tls.Config{Certificates: []tls.Certificate{*realLeaf}, MaxVersion: tls.VersionTLS12}
	if cerr, _ := handshake(trust.ClientConfig(pins), srv); cerr == nil {
		t.Errorf("HELD NOT: the client accepted a TLS 1.2 server")
	} else {
		t.Logf("held: client vs a TLS 1.2 server: %v", cerr)
	}
	// The hybrid first, then a classical group: the server must still choose the hybrid.
	cli = &tls.Config{InsecureSkipVerify: true, CurvePreferences: []tls.CurveID{tls.X25519, trust.Group}}
	a, b := net.Pipe()
	go func() { tls.Server(b, real.ServerConfig()).Handshake() }()
	c := tls.Client(a, cli)
	if err := c.Handshake(); err != nil {
		t.Errorf("a client offering X25519 then the hybrid: %v", err)
	} else if g := c.ConnectionState().CurveID; g != trust.Group {
		t.Errorf("HELD NOT: a client offering X25519 then the hybrid got group %d", g)
	} else {
		t.Logf("held: a client offering X25519 first gets group %d", g)
	}
	a.Close()
	b.Close()
}

func mustParse(t *testing.T, pemBytes []byte) *x509.Certificate {
	b, _ := pem.Decode(pemBytes)
	if b == nil {
		t.Fatal("no PEM block")
	}
	return mustParseDER(t, b.Bytes)
}

func mustParseDER(t *testing.T, der []byte) *x509.Certificate {
	c, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	return c
}
