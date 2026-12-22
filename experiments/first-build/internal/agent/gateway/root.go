package gateway

// The cluster's root on port 80 (plans/one-application.md, decision 10 and slice D). A device
// that will trust the cluster's root fetches it from the gateway: GET or HEAD of RootPath on port
// 80, at any address the gateway listens on and with any Host. Nothing else on port 80 changes:
// a routed host's other requests get the 308 to HTTPS, and everything else 404.
//
// Which root. The gateway serves bytes it was handed and nothing a request names: the last
// certificate of a chain it serves on 443, from its snapshot, which the agent built from the
// certificates the control plane sent. A chain's root is served only when all of these hold:
// it is a self-signed authority; its critical name constraint permits exactly one DNS domain,
// and that domain ends in ".internal", as the cluster's own domain must (admission refuses any
// other); it signed the chain's first certificate; and every name of that certificate is the
// domain or under it. That is the shape of the route authority's chain (internal/authority,
// route.go: the leaf, then the root). An ACME chain ends in an intermediate, which is not
// self-signed. When the chains the gateway serves end in more than one such root, none is served
// and the gateway logs it: the gateway never chooses between two roots. Nothing the control plane
// sends today makes two (admission keeps one domain with certificates: cluster, and a supplied
// certificate is not built); a domain renamed while its old certificate is still sent, or a
// supplied certificate built later, could.
//
// What it is not. Plain HTTP can be changed on the way. The root is as good as the comparison a
// person makes of its fingerprint with the one `nextgen authority root` prints on the node, or the
// route's plan prints; the file carries no proof of its own. The bytes served are the PEM that
// `nextgen authority root` prints, byte for byte.

import (
	"bytes"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/hex"
	"encoding/pem"
	"fmt"
	"net/http"
	"sort"
	"strconv"
	"strings"
)

// RootPath is the one path on port 80 that is not a redirect or a 404. internal/derive holds
// the same path as ClusterRootPath, for the route's plan.
const RootPath = "/.nextgen/root.pem"

// clusterDomainSuffix is the suffix the cluster's own domain must have (derive.ClusterDomainSuffix,
// which this package may not import).
const clusterDomainSuffix = ".internal"

// servedRoot is the root the gateway serves on port 80, made once at each snapshot.
type servedRoot struct {
	pem    []byte // nil: none is served
	domain string
	sum    string // "sha256:HEX" of the DER, for the log
}

// rootOf finds the cluster's root among the certificates the gateway serves on 443, as the
// header says, and a note for the log line.
func rootOf(certs map[string]*tls.Certificate) (servedRoot, string) {
	seen := map[*tls.Certificate]bool{}
	found := map[string]servedRoot{} // by sum
	for _, kp := range certs {
		if kp == nil || seen[kp] {
			continue
		}
		seen[kp] = true
		if r, ok := clusterRootOf(kp); ok {
			found[r.sum] = r
		}
	}
	switch len(found) {
	case 0:
		return servedRoot{}, "root: none (no certificate served ends in a root constrained to one domain under " + clusterDomainSuffix + "), so " + RootPath + " is 404"
	case 1:
		for _, r := range found {
			return r, fmt.Sprintf("root: %s for %s at %s on port 80", r.sum, r.domain, RootPath)
		}
	}
	var sums []string
	for s, r := range found {
		sums = append(sums, s+" for "+r.domain)
	}
	sort.Strings(sums)
	return servedRoot{}, fmt.Sprintf("root: none, since %d certificates served end in roots that could each be the cluster's (%s); %s is 404 until one is left", len(found), strings.Join(sums, ", "), RootPath)
}

// clusterRootOf is the root at the end of one served chain, when it has the route authority's
// shape.
func clusterRootOf(kp *tls.Certificate) (servedRoot, bool) {
	if len(kp.Certificate) < 2 {
		return servedRoot{}, false
	}
	leaf, err := x509.ParseCertificate(kp.Certificate[0])
	if err != nil {
		return servedRoot{}, false
	}
	root, err := x509.ParseCertificate(kp.Certificate[len(kp.Certificate)-1])
	if err != nil || !root.IsCA || !root.BasicConstraintsValid || !bytes.Equal(root.RawIssuer, root.RawSubject) ||
		root.CheckSignatureFrom(root) != nil || !root.PermittedDNSDomainsCritical || len(root.PermittedDNSDomains) != 1 {
		return servedRoot{}, false
	}
	d := root.PermittedDNSDomains[0]
	if !strings.HasSuffix(d, clusterDomainSuffix) || strings.HasPrefix(d, ".") || leaf.CheckSignatureFrom(root) != nil || len(leaf.DNSNames) == 0 {
		return servedRoot{}, false
	}
	for _, n := range leaf.DNSNames {
		n = strings.TrimPrefix(n, "*.")
		if n != d && !strings.HasSuffix(n, "."+d) {
			return servedRoot{}, false
		}
	}
	s := sha256.Sum256(root.Raw)
	return servedRoot{pem: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: root.Raw}), domain: d,
		sum: "sha256:" + hex.EncodeToString(s[:])}, true
}

// serveRoot answers RootPath on port 80: the root, for GET and HEAD; 405 for any other method;
// 404 while the gateway has no root to serve. It reads nothing of the request but its method.
func serveRoot(w http.ResponseWriter, r *http.Request, root servedRoot) {
	if r.Method != http.MethodGet && r.Method != http.MethodHead {
		w.Header().Set("Allow", "GET, HEAD")
		refuse(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if root.pem == nil {
		refuse(w, http.StatusNotFound, "not found: this gateway has no root of the cluster's own domain to serve; `nextgen authority root` on the node prints it")
		return
	}
	h := w.Header()
	// The type browsers and phones conventionally offer to install a root from, and the PEM
	// form, which certutil reads; what each phone and desktop system does with it was not tried.
	h.Set("Content-Type", "application/x-x509-ca-cert")
	h.Set("Content-Disposition", `attachment; filename="root.pem"`)
	h.Set("Content-Length", strconv.Itoa(len(root.pem)))
	h.Set("Cache-Control", "no-store")
	h.Set("X-Content-Type-Options", "nosniff")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(root.pem)
}
