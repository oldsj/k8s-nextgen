// Command oidc-standin is a lying OpenID Connect provider for scripts/sign-in-cp.sh. It serves
// only what the sign-in controller reads, a description and a key set, and tells the lies
// about them that `nextgen debug oidc-provider` cannot: that test provider's lies are about ID
// tokens, for the gateway. Nobody can sign in here: there is no authorization or token
// endpoint behind the addresses it names.
//
//	oidc-standin --listen 127.0.0.1:PORT --ca-out FILE --mode-file FILE
//
// The mode file holds one word, read at each request:
//
//	good          a correct description and one P-256 public key
//	big           a description of over 1 MiB
//	wrong-issuer  a description that names another issuer
//	weak-keys     keys the gateway must never use: a symmetric key, an RSA key of 1024 bits, a
//	              key with its private part, and a key for HS256
//	hs-only       a description that offers only HS256 and none
//	redirect      a redirect to another host
//	other-origin  a key set address on another host
//
// It listens on loopback only, under a root it makes at start and writes to --ca-out.
package main

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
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
	"os"
	"strings"
	"time"
)

func main() {
	listen := flag.String("listen", "", "a loopback address and port")
	caOut := flag.String("ca-out", "", "where to write the root")
	modeFile := flag.String("mode-file", "", "a file holding the mode")
	flag.Parse()
	host, _, err := net.SplitHostPort(*listen)
	if ip := net.ParseIP(host); err != nil || ip == nil || !ip.IsLoopback() || *caOut == "" || *modeFile == "" {
		fmt.Fprintln(os.Stderr, "usage: oidc-standin --listen 127.0.0.1:PORT --ca-out FILE --mode-file FILE")
		os.Exit(2)
	}
	issuer := "https://" + *listen
	check := func(err error) {
		if err != nil {
			fmt.Fprintln(os.Stderr, "oidc-standin:", err)
			os.Exit(1)
		}
	}
	// A root and a certificate for the loopback address.
	rootKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(err)
	rootT := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "oidc-standin test root"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour), IsCA: true, BasicConstraintsValid: true,
		KeyUsage: x509.KeyUsageCertSign}
	rootDER, err := x509.CreateCertificate(rand.Reader, rootT, rootT, &rootKey.PublicKey, rootKey)
	check(err)
	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(err)
	leafT := &x509.Certificate{SerialNumber: big.NewInt(2), Subject: pkix.Name{CommonName: host}, IPAddresses: []net.IP{net.ParseIP(host)},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(24 * time.Hour), KeyUsage: x509.KeyUsageDigitalSignature,
		ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth}}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafT, rootT, &leafKey.PublicKey, rootKey)
	check(err)
	check(os.WriteFile(*caOut, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: rootDER}), 0o644))

	// The keys it publishes.
	b64 := base64.RawURLEncoding.EncodeToString
	sign, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	check(err)
	weak, err := rsa.GenerateKey(rand.Reader, 1024)
	check(err)
	pt := func(n *big.Int) string { return b64(n.FillBytes(make([]byte, 32))) }
	good := map[string]string{"kty": "EC", "crv": "P-256", "use": "sig", "alg": "ES256", "kid": "standin-1", "x": pt(sign.X), "y": pt(sign.Y),
		"x5u": "https://elsewhere.example/chain.pem"} // a member the controller must not pass on
	weakKeys := []map[string]string{
		{"kty": "oct", "kid": "symmetric", "k": b64([]byte("a symmetric key a provider must never publish"))},
		{"kty": "RSA", "kid": "rsa-1024", "use": "sig", "n": b64(weak.N.Bytes()), "e": "AQAB"},
		{"kty": "EC", "crv": "P-256", "kid": "with-private-part", "x": pt(sign.X), "y": pt(sign.Y), "d": pt(sign.D)},
		{"kty": "EC", "crv": "P-256", "kid": "for-hs256", "alg": "HS256", "x": pt(sign.X), "y": pt(sign.Y)},
	}
	mode := func() string {
		b, _ := os.ReadFile(*modeFile)
		return strings.TrimSpace(string(b))
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /.well-known/openid-configuration", func(w http.ResponseWriter, r *http.Request) {
		m := mode()
		fmt.Println("description asked, mode", m)
		doc := map[string]any{"issuer": issuer, "authorization_endpoint": issuer + "/authorize", "token_endpoint": issuer + "/token",
			"jwks_uri": issuer + "/keys", "response_types_supported": []string{"code"}, "code_challenge_methods_supported": []string{"S256"},
			"id_token_signing_alg_values_supported": []string{"ES256", "RS256", "HS256", "none"},
			"token_endpoint_auth_methods_supported": []string{"client_secret_post"}, "scopes_supported": []string{"openid", "email", "groups"}}
		switch m {
		case "big":
			doc["padding"] = strings.Repeat("x", 1<<20)
		case "wrong-issuer":
			doc["issuer"] = "https://accounts.elsewhere.example"
		case "hs-only":
			doc["id_token_signing_alg_values_supported"] = []string{"HS256", "none"}
		case "other-origin":
			doc["jwks_uri"] = "https://keys.elsewhere.example/keys"
		case "redirect":
			http.Redirect(w, r, "https://elsewhere.example/.well-known/openid-configuration", http.StatusFound)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(doc)
	})
	mux.HandleFunc("GET /keys", func(w http.ResponseWriter, r *http.Request) {
		m := mode()
		fmt.Println("keys asked, mode", m)
		keys := []map[string]string{good}
		if m == "weak-keys" {
			keys = weakKeys
		}
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{"keys": keys})
	})
	ln, err := tls.Listen("tcp", *listen, &tls.Config{MinVersion: tls.VersionTLS12,
		Certificates: []tls.Certificate{{Certificate: [][]byte{leafDER}, PrivateKey: leafKey}}})
	check(err)
	fmt.Println("listening on", *listen)
	check(http.Serve(ln, mux))
}
