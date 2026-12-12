package cli

import (
	"crypto/sha256"
	"crypto/x509"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"slices"
	"time"
)

// AuthorityRoot is `nextgen authority root` (plans/first-fifteen-minutes.md, slice 5): it prints
// the route authority's root, PEM, the certificate a person installs so that a device trusts
// the routes under the cluster's own domain, and nothing else. It reads the root through the
// API, from the certificate decision of the domain whose certificates are "cluster": the
// decision's chain holds the leaf and then the root. Before it prints, it checks that the root
// is a self-signed authority whose name constraint permits that domain alone, and that it
// signed the leaf: so what it prints is the root that vouches for the certificate the gateway
// serves, and for nothing outside the domain. The route authority's key stays in the server.
//
// The server and token are found as every client command finds them (credential.go): on the
// machine, `sudo nextgen authority root > root.pem` names neither.
func AuthorityRoot(args []string) int {
	fs := flag.NewFlagSet("authority root", flag.ContinueOnError)
	cf := connFlags(fs)
	pos, err := Parse(fs, args)
	if err != nil || len(pos) != 0 {
		return usageErr("authority root", "usage: authority root [--dir DIR | --server URL]   (prints the route authority's root, PEM, on standard output)")
	}
	c, err := cf.client()
	if err != nil {
		return fail(err)
	}
	cx, cancel := ctx()
	defer cancel()
	doms, err := c.ObjectsAt(cx, "root", "domain", "")
	if err != nil {
		return fail(err)
	}
	var object, domain string
	for _, d := range doms {
		if d.State != "live" {
			continue
		}
		o, err := c.ObjectAt(cx, "root", "domain", d.Name, "")
		if err != nil {
			return fail(err)
		}
		if v, _ := Value(o, "certificates"); v == "cluster" {
			domain, _ = Value(o, "domain")
			object = d.Name
			break
		}
	}
	if object == "" {
		return fail(errors.New("nextgen authority root: no domain has certificates: cluster, so the cluster has no domain of its own and no route authority root; install declares one, <name>.internal"))
	}
	cert, err := c.ObjectAt(cx, "root", "certificate", object, "")
	if err != nil {
		return fail(fmt.Errorf("nextgen authority root: domain %s (%s) has no certificate yet: controller:certificates issues it within seconds of the domain's commit; see nextgen get certificate %s --tenant root: %w", object, domain, object, err))
	}
	var chain string
	for _, f := range cert.Fields {
		if f.Name == "chain" {
			if err := json.Unmarshal(f.Value, &chain); err != nil {
				return fail(fmt.Errorf("nextgen authority root: the certificate of domain %s: its chain does not read: %w", object, err))
			}
		}
	}
	root, err := checkedRoot(chain, domain)
	if err != nil {
		return fail(fmt.Errorf("nextgen authority root: the certificate of domain %s (%s): %w", object, domain, err))
	}
	sum := sha256.Sum256(root.Raw)
	fmt.Fprintf(Err, "the cluster's route authority root, for names under %s only, sha256:%x, valid until %s\n", domain, sum, root.NotAfter.UTC().Format(time.DateOnly))
	fmt.Fprint(Out, string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: root.Raw})))
	return ExitOK
}

// checkedRoot is the last certificate of chain, once it is shown to be a self-signed authority
// whose critical name constraint permits domain alone, and to have signed the first.
func checkedRoot(chain, domain string) (*x509.Certificate, error) {
	var certs []*x509.Certificate
	rest := []byte(chain)
	for {
		var b *pem.Block
		if b, rest = pem.Decode(rest); b == nil {
			break
		}
		if b.Type != "CERTIFICATE" {
			continue
		}
		x, err := x509.ParseCertificate(b.Bytes)
		if err != nil {
			return nil, err
		}
		certs = append(certs, x)
	}
	if len(certs) < 2 {
		return nil, fmt.Errorf("its chain holds %d certificates, not the leaf and the root", len(certs))
	}
	leaf, root := certs[0], certs[len(certs)-1]
	switch {
	case !root.IsCA || !root.BasicConstraintsValid:
		return nil, errors.New("the chain's last certificate is not an authority")
	case root.CheckSignatureFrom(root) != nil:
		return nil, errors.New("the chain's last certificate is not self-signed")
	case !root.PermittedDNSDomainsCritical || !slices.Equal(root.PermittedDNSDomains, []string{domain}):
		return nil, fmt.Errorf("the root's name constraint is %v, not %s alone", root.PermittedDNSDomains, domain)
	case leaf.CheckSignatureFrom(root) != nil:
		return nil, errors.New("the root did not sign the leaf")
	}
	return root, nil
}
