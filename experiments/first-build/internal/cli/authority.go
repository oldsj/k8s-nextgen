package cli

import (
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
)

// AuthorityRoot is `nextgen authority root` (plans/first-fifteen-minutes.md, slice 5): it prints
// the route authority's root, PEM, the certificate a person installs so that a device trusts
// the routes under the cluster's own domain, and nothing else. It reads the root through the
// API, from the certificate decision of the domain whose certificates are "cluster": the
// decision's chain holds the leaf and then the root. Before it prints, it checks that the root
// is a self-signed authority whose name constraint permits that domain alone, and that it
// signed the leaf (derive.ClusterRoot, which the route's plan uses too): so what it prints is
// the root that vouches for the certificate the gateway serves, and for nothing outside the
// domain. The route authority's key stays in the server.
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
	root, err := derive.ClusterRoot(chain, domain)
	if err != nil {
		return fail(fmt.Errorf("nextgen authority root: the certificate of domain %s (%s): %w", object, domain, err))
	}
	// The fingerprint is derive.RootFingerprint, as the plan of a route under the domain prints
	// it beside the address every gateway serves the root at on port 80 (plans/one-application.md,
	// slice D).
	fmt.Fprintf(Err, "the cluster's route authority root, for names under %s only, %s, valid until %s\n", domain, derive.RootFingerprint(root), root.NotAfter.UTC().Format(time.DateOnly))
	fmt.Fprint(Out, string(pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: root.Raw})))
	return ExitOK
}
