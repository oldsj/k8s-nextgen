package main

import (
	"bufio"
	"crypto/ecdsa"
	"crypto/tls"
	"crypto/x509"
	"flag"
	"fmt"
	"net"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/authority"
)

// debugTLS is a probe of the control plane's TLS listener (plans/node-link.md, N1). It is a
// test hook: hidden, and refused without NEXTGEN_TEST_HOOKS=1.
//
// It connects with the client's configuration (authority.ClientConfig) and prints, one per
// line: `version`, `group` (its number), `suite`, `alpn`, `leaf` and `authority` (key and
// signature algorithm), `serial` (the leaf's, hex), `pin` (the authority's seen), then sends
// one `GET /` and prints `http STATUS`, so a probe that gets through is seen in the control
// plane's log. --groups and --max-version try a downgrade: the probe then offers what it is
// told and leaves the version and group unchecked on its side, so a refusal can come only from
// the control plane. A failed handshake prints `handshake failed: ERROR` and exits 1.
func debugTLS(args []string) int {
	fs := flag.NewFlagSet("debug tls", flag.ContinueOnError)
	server := fs.String("server", "", "https://IP:PORT")
	pinsFlag := fs.String("authority", "", "the pin or pins, comma-separated")
	groups := fs.String("groups", "", "offer these groups instead, comma-separated names or numbers")
	maxVersion := fs.String("max-version", "1.3", "the highest TLS version offered: 1.3 or 1.2")
	fail := func(a ...any) int {
		fmt.Fprintln(os.Stderr, append([]any{"nextgen debug tls:"}, a...)...)
		return exitError
	}
	if os.Getenv("NEXTGEN_TEST_HOOKS") != "1" {
		return fail("a test hook; it needs NEXTGEN_TEST_HOOKS=1")
	}
	if fs.Parse(args) != nil || fs.NArg() > 0 || *server == "" || *pinsFlag == "" {
		return fail("usage: nextgen debug tls --server https://IP:PORT --authority PIN[,PIN] [--groups G,G] [--max-version 1.2]")
	}
	u, err := url.Parse(*server)
	if err != nil || u.Scheme != "https" || u.Port() == "" {
		return fail("--server is https://IP:PORT")
	}
	pins, err := authority.ParsePins(*pinsFlag)
	if err != nil {
		return fail(err)
	}
	cfg := authority.ClientConfig(pins)
	loose := false
	if *groups != "" {
		cfg.CurvePreferences = nil
		for g := range strings.SplitSeq(*groups, ",") {
			id, ok := curveByName(strings.TrimSpace(g))
			if !ok {
				return fail("--groups: no group", g)
			}
			cfg.CurvePreferences = append(cfg.CurvePreferences, id)
		}
		loose = true
	}
	switch *maxVersion {
	case "1.3":
	case "1.2":
		cfg.MinVersion, cfg.MaxVersion = tls.VersionTLS12, tls.VersionTLS12
		if *groups == "" {
			cfg.CurvePreferences = nil // Go's defaults: the hybrid is TLS 1.3 only
		}
		loose = true
	default:
		return fail("--max-version is 1.3 or 1.2")
	}
	cfg.VerifyConnection = func(cs tls.ConnectionState) error { return authority.Verify(cs, pins, loose) }
	c, err := tls.DialWithDialer(&net.Dialer{Timeout: 10 * time.Second}, "tcp", u.Host, cfg)
	if err != nil {
		fmt.Println("handshake failed:", err)
		return exitError
	}
	defer c.Close()
	cs := c.ConnectionState()
	leaf, auth := cs.PeerCertificates[0], cs.PeerCertificates[1]
	fmt.Println("version", strings.ReplaceAll(tls.VersionName(cs.Version), " ", ""))
	fmt.Println("group", int(cs.CurveID))
	fmt.Println("suite", tls.CipherSuiteName(cs.CipherSuite))
	fmt.Println("alpn", cs.NegotiatedProtocol)
	fmt.Println("leaf", keyName(leaf), sigName(leaf.SignatureAlgorithm))
	fmt.Println("authority", keyName(auth), sigName(auth.SignatureAlgorithm))
	fmt.Println("serial", leaf.SerialNumber.Text(16))
	fmt.Println("pin", authority.Fingerprint(auth.RawSubjectPublicKeyInfo))
	c.SetDeadline(time.Now().Add(10 * time.Second))
	fmt.Fprintf(c, "GET / HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n", authority.ServerName)
	line, err := bufio.NewReader(c).ReadString('\n')
	if err != nil {
		return fail("the request after the handshake:", err)
	}
	fmt.Println("http", strings.Fields(line+" ?")[1])
	return exitOK
}

func curveByName(s string) (tls.CurveID, bool) {
	if n, err := strconv.Atoi(s); err == nil {
		return tls.CurveID(n), true
	}
	for _, id := range []tls.CurveID{tls.X25519, tls.CurveP256, tls.CurveP384, tls.CurveP521, tls.X25519MLKEM768, tls.SecP256r1MLKEM768, tls.SecP384r1MLKEM1024} {
		if id.String() == s {
			return id, true
		}
	}
	return 0, false
}

// keyName names a certificate's key as `ecdsa-p384`, or by its algorithm.
func keyName(c *x509.Certificate) string {
	if k, ok := c.PublicKey.(*ecdsa.PublicKey); ok {
		return "ecdsa-" + strings.ToLower(strings.ReplaceAll(k.Curve.Params().Name, "-", ""))
	}
	return strings.ToLower(c.PublicKeyAlgorithm.String())
}

// sigName names a signature algorithm as OpenSSL does for ECDSA (`ecdsa-with-SHA384`).
func sigName(a x509.SignatureAlgorithm) string {
	switch a {
	case x509.ECDSAWithSHA256:
		return "ecdsa-with-SHA256"
	case x509.ECDSAWithSHA384:
		return "ecdsa-with-SHA384"
	case x509.ECDSAWithSHA512:
		return "ecdsa-with-SHA512"
	}
	return a.String()
}
