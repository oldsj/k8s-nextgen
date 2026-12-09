// Package trust is the client side of the cluster's authority (internal/authority): what a
// node, a probe or a tool needs to trust a control plane by its pin. It holds no key and
// issues nothing, and imports only the standard library, so the agent can import it under
// stage 4's import rule without linking the code that holds the authority's key
// (plans/node-link.md, Build log: N2).
//
// Both ends speak TLS 1.3 only, with the hybrid key exchange SecP384r1MLKEM1024 only, and
// accept only a P-384 chain signed with ECDSA and SHA-384 (internal/authority says why that
// also fixes the handshake's signature scheme).
package trust

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"errors"
	"fmt"
	"slices"
	"strings"
)

// ServerName is the name every control plane's leaf carries and every client verifies,
// whatever address it dialled. It is under .invalid (RFC 6761), so no public CA can issue it.
const ServerName = "control-plane.nextgen.invalid"

// Group is the only key exchange either end offers or accepts: X25519 is not offered, and
// neither is any classical group.
const Group = tls.SecP384r1MLKEM1024

// Fingerprint is the pin form: "sha256:" and the hex SHA-256 of a SubjectPublicKeyInfo DER.
func Fingerprint(spki []byte) string {
	h := sha256.Sum256(spki)
	return "sha256:" + hex.EncodeToString(h[:])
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
//     server authentication, which the leaf must name itself;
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
	// x509 reads a leaf with no extended key usage as good for any; the leaf must name server
	// authentication itself (the verification's L1).
	if !slices.Contains(leaf.ExtKeyUsage, x509.ExtKeyUsageServerAuth) {
		return errors.New("authority: the control plane's certificate does not name server authentication among its extended key usages")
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
