// Package authority is the cluster's own certificate authority, and the TLS configurations
// that use it (plans/node-link.md, N1).
//
// The authority's key is ECDSA P-384, made from a 48-byte seed the secret provider derives
// from its root key (secrets.File.AuthoritySeed), so it is the same at every start and after a
// restore with the same root key, and nothing about it is stored. Its certificate is
// self-signed and made again at each start; clients pin the key, by the SHA-256 of its
// SubjectPublicKeyInfo, never the certificate. It signs a leaf for the fixed name ServerName,
// with a fresh P-384 key held in memory only, renewed at two-thirds of its life.
//
// Both ends speak TLS 1.3 only, with the hybrid key exchange SecP384r1MLKEM1024 only, and
// accept only a P-384 chain signed with ECDSA and SHA-384. In TLS 1.3 Go lets a P-384 key sign
// the handshake only with ecdsa_secp384r1_sha384 (crypto/tls signatureSchemesForPublicKey), so
// requiring a P-384 leaf fixes the handshake's signature scheme too. The record cipher is
// Go's choice: TLS 1.3 suites are not configurable (crypto/tls Config.CipherSuites).
package authority

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/hex"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"slices"
	"strings"
	"sync"
	"time"
)

// ServerName is the name every control plane's leaf carries and every client verifies,
// whatever address it dialled. It is under .invalid (RFC 6761), so no public CA can issue it.
const ServerName = "control-plane.nextgen.invalid"

// Group is the only key exchange either end offers or accepts: X25519 is not offered, and
// neither is any classical group.
const Group = tls.SecP384r1MLKEM1024

// DefaultLeafLife is how long a leaf certificate lives. It is renewed at two-thirds of it.
const DefaultLeafLife = 7 * 24 * time.Hour

// retryInfo labels the derivations tried when the seed itself is not a valid P-384 scalar
// (zero, or not below the curve's order: about one seed in 2^190).
const retryInfo = "nextgen cluster authority, ECDSA P-384, 1, retry "

// Authority is the cluster's authority: its key, its certificate, and the current leaf.
type Authority struct {
	key  *ecdsa.PrivateKey
	cert *x509.Certificate
	der  []byte
	pin  string

	life time.Duration
	ips  []net.IP

	mu   sync.Mutex
	leaf *tls.Certificate
	made time.Time
}

// KeyFromSeed makes the authority's P-384 key from its 48-byte seed: the seed itself as the
// scalar when it is valid, else HKDF-SHA-384 of the seed under a counted label, until one is.
func KeyFromSeed(seed []byte) (*ecdsa.PrivateKey, error) {
	if len(seed) != 48 {
		return nil, fmt.Errorf("authority: the seed is %d bytes, want 48", len(seed))
	}
	d := seed
	for i := 1; ; i++ {
		k, err := ecdsa.ParseRawPrivateKey(elliptic.P384(), d)
		if err == nil {
			return k, nil
		}
		if i > 64 {
			return nil, fmt.Errorf("authority: no valid key from the seed after %d tries: %v", i, err)
		}
		if d, err = hkdf.Key(sha512.New384, seed, nil, fmt.Sprint(retryInfo, i), 48); err != nil {
			return nil, err
		}
	}
}

// Fingerprint is the pin form: "sha256:" and the hex SHA-256 of a SubjectPublicKeyInfo DER.
func Fingerprint(spki []byte) string {
	h := sha256.Sum256(spki)
	return "sha256:" + hex.EncodeToString(h[:])
}

// PinOf is the pin of the authority made from seed, without making a certificate.
func PinOf(seed []byte) (string, error) {
	k, err := KeyFromSeed(seed)
	if err != nil {
		return "", err
	}
	spki, err := x509.MarshalPKIXPublicKey(&k.PublicKey)
	if err != nil {
		return "", err
	}
	return Fingerprint(spki), nil
}

// New makes the authority from its seed: its key, and a self-signed certificate whose subject
// names the cluster. leafLife is how long each leaf lives (DefaultLeafLife when 0); ips are
// the addresses the leaf names besides ServerName (127.0.0.1 and ::1 always). The first leaf
// is issued here.
func New(seed []byte, cluster string, leafLife time.Duration, ips ...net.IP) (*Authority, error) {
	k, err := KeyFromSeed(seed)
	if err != nil {
		return nil, err
	}
	if leafLife <= 0 {
		leafLife = DefaultLeafLife
	}
	now := time.Now()
	tmpl := &x509.Certificate{
		SerialNumber:          serial(),
		Subject:               pkix.Name{CommonName: "nextgen cluster authority " + cluster},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.AddDate(10, 0, 0),
		IsCA:                  true,
		BasicConstraintsValid: true,
		MaxPathLen:            0,
		MaxPathLenZero:        true,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		SignatureAlgorithm:    x509.ECDSAWithSHA384,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &k.PublicKey, k)
	if err != nil {
		return nil, fmt.Errorf("authority: the certificate: %v", err)
	}
	cert, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, err
	}
	a := &Authority{key: k, cert: cert, der: der, pin: Fingerprint(cert.RawSubjectPublicKeyInfo), life: leafLife,
		ips: []net.IP{net.IPv4(127, 0, 0, 1), net.IPv6loopback}}
	for _, ip := range ips {
		if ip != nil && !ip.IsUnspecified() && !slices.ContainsFunc(a.ips, ip.Equal) {
			a.ips = append(a.ips, ip)
		}
	}
	if _, err := a.Leaf(); err != nil {
		return nil, err
	}
	return a, nil
}

// Pin is the authority's pin, the form `--authority` takes.
func (a *Authority) Pin() string { return a.pin }

// PEM is the authority's certificate, PEM-encoded. It holds no key.
func (a *Authority) PEM() []byte {
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: a.der})
}

func serial() *big.Int {
	n, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 127))
	if err != nil {
		panic(err) // crypto/rand does not fail (Go 1.24 and later)
	}
	return n.Add(n, big.NewInt(1))
}

// Leaf returns the current leaf, issuing a new one when none exists or two-thirds of the
// current one's life has passed.
func (a *Authority) Leaf() (*tls.Certificate, error) {
	a.mu.Lock()
	defer a.mu.Unlock()
	now := time.Now()
	if a.leaf != nil && now.Sub(a.made) < a.life*2/3 {
		return a.leaf, nil
	}
	k, err := ecdsa.GenerateKey(elliptic.P384(), rand.Reader)
	if err != nil {
		return nil, err
	}
	tmpl := &x509.Certificate{
		SerialNumber:       serial(),
		Subject:            pkix.Name{CommonName: ServerName},
		DNSNames:           []string{ServerName},
		IPAddresses:        a.ips,
		NotBefore:          now.Add(-time.Hour),
		NotAfter:           now.Add(a.life),
		KeyUsage:           x509.KeyUsageDigitalSignature,
		ExtKeyUsage:        []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		SignatureAlgorithm: x509.ECDSAWithSHA384,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, a.cert, &k.PublicKey, a.key)
	if err != nil {
		return nil, fmt.Errorf("authority: the leaf: %v", err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, err
	}
	a.leaf = &tls.Certificate{
		Certificate:                  [][]byte{der, a.der},
		PrivateKey:                   k,
		Leaf:                         leaf,
		SupportedSignatureAlgorithms: []tls.SignatureScheme{tls.ECDSAWithP384AndSHA384},
	}
	a.made = now
	return a.leaf, nil
}

// ServerConfig is the control plane's TLS configuration: TLS 1.3 and SecP384r1MLKEM1024 only,
// the current leaf, no session tickets (every connection is a full handshake), and HTTP/1.1
// only (the node route hijacks the connection, which HTTP/2 does not allow).
func (a *Authority) ServerConfig() *tls.Config {
	return &tls.Config{
		MinVersion:             tls.VersionTLS13,
		MaxVersion:             tls.VersionTLS13,
		CurvePreferences:       []tls.CurveID{Group},
		GetCertificate:         func(*tls.ClientHelloInfo) (*tls.Certificate, error) { return a.Leaf() },
		SessionTicketsDisabled: true,
		NextProtos:             []string{"http/1.1"},
		// The configuration already allows nothing else; this says so for every connection.
		VerifyConnection: func(cs tls.ConnectionState) error {
			if cs.Version != tls.VersionTLS13 || cs.CurveID != Group {
				return fmt.Errorf("authority: refused %s with group %d", tls.VersionName(cs.Version), cs.CurveID)
			}
			return nil
		},
	}
}

// ParsePins reads `--authority`: one pin, or several separated by commas.
func ParsePins(s string) ([]string, error) {
	var pins []string
	for p := range strings.SplitSeq(s, ",") {
		p = strings.TrimSpace(p)
		h, ok := strings.CutPrefix(p, "sha256:")
		if b, err := hex.DecodeString(h); !ok || err != nil || len(b) != sha256.Size {
			return nil, fmt.Errorf("--authority %q: a pin is sha256: and 64 hex digits, as `nextgen authority --dir DIR` prints it", p)
		}
		pins = append(pins, strings.ToLower(p))
	}
	return pins, nil
}

// ClientConfig is a client's TLS configuration for a control plane whose authority is one of
// pins. The system's roots are never used: crypto/tls's own chain check is replaced, through
// InsecureSkipVerify, by Verify, which crypto/tls runs for every connection whatever
// InsecureSkipVerify says.
func ClientConfig(pins []string) *tls.Config {
	return &tls.Config{
		MinVersion:             tls.VersionTLS13,
		MaxVersion:             tls.VersionTLS13,
		CurvePreferences:       []tls.CurveID{Group},
		ServerName:             ServerName,
		RootCAs:                x509.NewCertPool(), // empty: if the check below were skipped, nothing would verify
		InsecureSkipVerify:     true,
		SessionTicketsDisabled: true,
		NextProtos:             []string{"http/1.1"},
		VerifyConnection:       func(cs tls.ConnectionState) error { return Verify(cs, pins, false) },
	}
}

// ErrPin is wrapped by Verify's error when the authority is not one of the pins.
var ErrPin = errors.New("the control plane's authority is not the pinned one")

// Verify is the client's check of a connection (ClientConfig). Unless loose (a probe that
// tries a downgrade, which must then fail at the server), it requires TLS 1.3 and the group.
// It always requires:
//   - exactly two certificates, the leaf and the authority;
//   - the authority's SubjectPublicKeyInfo hash among pins;
//   - the authority to be a CA with a P-384 key, self-signed with ECDSA and SHA-384;
//   - the leaf to verify against a pool holding only that authority, for ServerName and
//     server authentication;
//   - a P-384 leaf key, signed with ECDSA and SHA-384.
func Verify(cs tls.ConnectionState, pins []string, loose bool) error {
	if !loose && cs.Version != tls.VersionTLS13 {
		return fmt.Errorf("authority: the connection is %s, not TLS 1.3", tls.VersionName(cs.Version))
	}
	if !loose && cs.CurveID != Group {
		return fmt.Errorf("authority: the key exchange is group %d, not %d (SecP384r1MLKEM1024)", cs.CurveID, Group)
	}
	if len(cs.PeerCertificates) != 2 {
		return fmt.Errorf("authority: the control plane sent %d certificates, want 2 (its leaf and the cluster's authority)", len(cs.PeerCertificates))
	}
	leaf, auth := cs.PeerCertificates[0], cs.PeerCertificates[1]
	got := Fingerprint(auth.RawSubjectPublicKeyInfo)
	if !slices.Contains(pins, got) {
		return fmt.Errorf("%w: it is %s, and the pin is %s", ErrPin, got, strings.Join(pins, " or "))
	}
	if !auth.IsCA || !auth.BasicConstraintsValid || !p384(auth) || auth.SignatureAlgorithm != x509.ECDSAWithSHA384 {
		return errors.New("authority: the pinned key's certificate is not a CA with a P-384 key signed with ECDSA and SHA-384")
	}
	if err := auth.CheckSignatureFrom(auth); err != nil {
		return fmt.Errorf("authority: the authority's certificate is not self-signed: %v", err)
	}
	pool := x509.NewCertPool()
	pool.AddCert(auth)
	if _, err := leaf.Verify(x509.VerifyOptions{Roots: pool, DNSName: ServerName, KeyUsages: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}); err != nil {
		return fmt.Errorf("authority: the control plane's certificate: %v", err)
	}
	if !p384(leaf) || leaf.SignatureAlgorithm != x509.ECDSAWithSHA384 {
		return errors.New("authority: the control plane's certificate is not a P-384 key signed with ECDSA and SHA-384")
	}
	return nil
}

func p384(c *x509.Certificate) bool {
	k, ok := c.PublicKey.(*ecdsa.PublicKey)
	return ok && k.Curve == elliptic.P384()
}
