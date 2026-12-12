package authority

// The route authority (plans/first-fifteen-minutes.md, decisions 1 to 3): the authority that
// signs the certificates of routes under the cluster's own domain, a domain whose certificates
// are "cluster". It is not the cluster authority above, which signs only the control plane's
// certificate: it has a key of its own and a root of its own, and its root carries a name
// constraint, so a person who installs the root on a device trusts the cluster for names under
// its own domain and for nothing else.
//
// Its key is ECDSA P-384, made from a seed derived by HKDF-SHA-384 from the cluster
// authority's seed under its own label (RouteInfo), so it comes from the secrets root key, is
// the same at every start and after a restore with the same root key, and is never stored.
// The cluster authority's key and the route authority's key are different keys: knowing the
// route authority's key gives nothing of the other.
//
// Its root certificate is a function of the key and the domain alone: a fixed start and end, a
// serial taken from a hash of the key and the domain, and a signature made deterministically
// (RFC 6979, which crypto/ecdsa uses when no random source is given). So the root a device
// installed is byte for byte the root this authority makes after a restart or a restore. A
// root for another domain is another certificate with another subject; a renamed domain needs
// every device to trust a new root.
//
// The constraint permits DNS names equal to the domain or under it, and excludes every IP
// address, since a name constraint on DNS names alone leaves a certificate's IP addresses
// unconstrained. Issue refuses any other name before a client's check is reached: the control
// plane's refusal holds for a client that does not enforce name constraints.

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/hkdf"
	"crypto/rand"
	"crypto/sha256"
	"crypto/sha512"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"errors"
	"fmt"
	"math/big"
	"net"
	"strings"
	"time"
)

// RouteInfo is the HKDF label of the route authority's seed, derived from the cluster
// authority's seed. It names the algorithm, so a later key type is a new label and a new root.
const RouteInfo = "nextgen route authority, ECDSA P-384, 1"

// RouteLife is how long a route certificate lives; the certificates controller renews it at
// two thirds of its life.
const RouteLife = 30 * 24 * time.Hour

// The root's fixed dates: the same root at every start.
var (
	RootNotBefore = time.Date(2026, time.December, 1, 0, 0, 0, 0, time.UTC)
	RootNotAfter  = time.Date(2046, time.December, 1, 0, 0, 0, 0, time.UTC)
)

// Route is the route authority for one domain: its key, held in memory only, and its root.
type Route struct {
	key    *ecdsa.PrivateKey
	domain string
	root   *x509.Certificate
	der    []byte
}

// RouteKey makes the route authority's key from the cluster authority's 48-byte seed.
func RouteKey(authoritySeed []byte) (*ecdsa.PrivateKey, error) {
	if len(authoritySeed) != 48 {
		return nil, fmt.Errorf("route authority: the cluster authority's seed is %d bytes, want 48", len(authoritySeed))
	}
	seed, err := hkdf.Key(sha512.New384, authoritySeed, nil, RouteInfo, 48)
	if err != nil {
		return nil, err
	}
	defer clear(seed)
	return KeyFromSeed(seed)
}

// NewRoute makes the route authority for domain, a lower-case DNS name, from the cluster
// authority's seed: its key and its root, which permits names equal to domain or under it.
func NewRoute(authoritySeed []byte, domain string) (*Route, error) {
	if domain == "" || domain != strings.ToLower(domain) || strings.HasPrefix(domain, ".") || strings.HasSuffix(domain, ".") {
		return nil, fmt.Errorf("route authority: %q is not a lower-case domain", domain)
	}
	k, err := RouteKey(authoritySeed)
	if err != nil {
		return nil, err
	}
	spki, err := x509.MarshalPKIXPublicKey(&k.PublicKey)
	if err != nil {
		return nil, err
	}
	h := sha256.Sum256(append(append(spki, 0), domain...))
	sn := new(big.Int).SetBytes(h[:16])
	sn.SetBit(sn, 127, 0)
	if sn.Sign() == 0 {
		sn.SetInt64(1)
	}
	tmpl := &x509.Certificate{
		SerialNumber:                sn,
		Subject:                     pkix.Name{CommonName: "nextgen route authority " + domain},
		NotBefore:                   RootNotBefore,
		NotAfter:                    RootNotAfter,
		IsCA:                        true,
		BasicConstraintsValid:       true,
		MaxPathLen:                  0,
		MaxPathLenZero:              true,
		KeyUsage:                    x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		SignatureAlgorithm:          x509.ECDSAWithSHA384,
		PermittedDNSDomainsCritical: true,
		PermittedDNSDomains:         []string{domain},
		ExcludedIPRanges: []*net.IPNet{
			{IP: net.IPv4zero.To4(), Mask: net.CIDRMask(0, 32)},
			{IP: net.IPv6zero, Mask: net.CIDRMask(0, 128)},
		},
	}
	// No random source: crypto/ecdsa then signs deterministically (RFC 6979), so the root is
	// the same bytes every time it is made.
	der, err := x509.CreateCertificate(nil, tmpl, tmpl, &k.PublicKey, k)
	if err != nil {
		return nil, fmt.Errorf("route authority: the root: %v", err)
	}
	root, err := x509.ParseCertificate(der)
	if err != nil {
		return nil, err
	}
	return &Route{key: k, domain: domain, root: root, der: der}, nil
}

// Domain is the domain the root permits.
func (r *Route) Domain() string { return r.domain }

// Root is the root certificate. It holds no key.
func (r *Route) Root() *x509.Certificate { return r.root }

// RootPEM is the root certificate, PEM-encoded.
func (r *Route) RootPEM() []byte {
	return pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: r.der})
}

// Fingerprint is the SHA-256 of the root certificate, as sha256:HEX, for logs and plans.
func (r *Route) Fingerprint() string {
	s := sha256.Sum256(r.der)
	return fmt.Sprintf("sha256:%x", s)
}

// Holds says whether name is the domain or under it; a leading "*." counts as one label.
func (r *Route) Holds(name string) bool {
	n := strings.TrimPrefix(name, "*.")
	return n == r.domain || strings.HasSuffix(n, "."+r.domain)
}

// Issued is a route certificate: the chain (the leaf, then the root), its key, and the leaf.
type Issued struct {
	ChainPEM string
	KeyPEM   []byte // PKCS #8; the caller keeps it as a secret and clears it
	Leaf     *x509.Certificate
}

// Issue signs a certificate for names, each the domain or a name under it, with a fresh P-256
// key, valid from an hour before now for life. Any other name is refused and nothing is signed.
func (r *Route) Issue(names []string, now time.Time, life time.Duration) (Issued, error) {
	if len(names) == 0 {
		return Issued{}, errors.New("route authority: no name to issue for")
	}
	for _, n := range names {
		if !r.Holds(n) {
			return Issued{}, fmt.Errorf("route authority: %q is not under %s, and the route authority signs only names under the cluster's own domain", n, r.domain)
		}
	}
	return r.issue(names, now, life)
}

// IssueAnyNameForTest signs for names without Issue's refusal: a test hook, so a script can
// show that a client trusting the root refuses a certificate for a name outside the domain
// (scripts/first-cert.sh, 5.4). cmd/nextgen calls it only with NEXTGEN_TEST_HOOKS=1.
func (r *Route) IssueAnyNameForTest(names []string, now time.Time, life time.Duration) (Issued, error) {
	return r.issue(names, now, life)
}

func (r *Route) issue(names []string, now time.Time, life time.Duration) (Issued, error) {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return Issued{}, err
	}
	tmpl := &x509.Certificate{
		SerialNumber:       serial(),
		Subject:            pkix.Name{CommonName: strings.TrimPrefix(names[len(names)-1], "*.")},
		DNSNames:           names,
		NotBefore:          now.Add(-time.Hour),
		NotAfter:           now.Add(life),
		KeyUsage:           x509.KeyUsageDigitalSignature,
		ExtKeyUsage:        []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		SignatureAlgorithm: x509.ECDSAWithSHA384,
	}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, r.root, &k.PublicKey, r.key)
	if err != nil {
		return Issued{}, fmt.Errorf("route authority: the certificate: %v", err)
	}
	leaf, err := x509.ParseCertificate(der)
	if err != nil {
		return Issued{}, err
	}
	kd, err := x509.MarshalPKCS8PrivateKey(k)
	if err != nil {
		return Issued{}, err
	}
	chain := string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})) + string(r.RootPEM())
	return Issued{ChainPEM: chain, KeyPEM: pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: kd}), Leaf: leaf}, nil
}

// SignedBy says whether leaf was signed by this authority's root: its issuer is the root's
// subject and its signature checks against the root's key.
func (r *Route) SignedBy(leaf *x509.Certificate) bool {
	return leaf != nil && string(leaf.RawIssuer) == string(r.root.RawSubject) && leaf.CheckSignatureFrom(r.root) == nil
}
