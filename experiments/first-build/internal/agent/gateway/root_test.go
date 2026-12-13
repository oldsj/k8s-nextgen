package gateway

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"testing"
	"time"
)

// chain makes a root (constrained to domain when domain is not "") and a leaf it signs for
// names, as the gateway is handed them: the leaf, then the root.
func chain(t *testing.T, domain string, names ...string) (*tls.Certificate, *x509.Certificate) {
	t.Helper()
	rk, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	rt := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "root " + domain},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour), IsCA: true,
		BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	if domain != "" {
		rt.PermittedDNSDomainsCritical, rt.PermittedDNSDomains = true, []string{domain}
	}
	rd, err := x509.CreateCertificate(rand.Reader, rt, rt, &rk.PublicKey, rk)
	if err != nil {
		t.Fatal(err)
	}
	root, _ := x509.ParseCertificate(rd)
	lk, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	ld, err := x509.CreateCertificate(rand.Reader, &x509.Certificate{SerialNumber: big.NewInt(2), DNSNames: names,
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}, root, &lk.PublicKey, rk)
	if err != nil {
		t.Fatal(err)
	}
	return &tls.Certificate{Certificate: [][]byte{ld, rd}, PrivateKey: lk}, root
}

// The root served on port 80 is the one chain of the cluster's shape, or none when two could be.
func TestRootOf(t *testing.T) {
	cluster, root := chain(t, "home.internal", "*.home.internal", "home.internal")
	plain, _ := chain(t, "", "*.example.com")                       // a root with no constraint: not a candidate
	outside, _ := chain(t, "home.internal", "bank.example.com")     // a leaf outside its root's domain: not a candidate
	public, _ := chain(t, "home.example.com", "*.home.example.com") // not under .internal: not a candidate
	other, _ := chain(t, "other.internal", "*.other.internal")      // a second root of the cluster's shape
	got, note := rootOf(map[string]*tls.Certificate{"*.home.internal": cluster, "home.internal": cluster,
		"*.example.com": plain, "bank.example.com": outside, "*.home.example.com": public})
	want := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: root.Raw})
	if !bytes.Equal(got.pem, want) || got.domain != "home.internal" {
		t.Fatalf("served %q for %q (%s), want the cluster's root", got.pem, got.domain, note)
	}
	got, note = rootOf(map[string]*tls.Certificate{"*.home.internal": cluster, "*.other.internal": other})
	if got.pem != nil {
		t.Fatalf("two roots of the cluster's shape, and one was served: %s", note)
	}
}
