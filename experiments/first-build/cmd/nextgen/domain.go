package main

import (
	"context"
	"flag"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/dnswrite"
)

const domainUsage = "domain check NAME [--resolver HOST:PORT]"

// runDomain is `nextgen domain check NAME`: read-only. It looks up the domain's name servers,
// says which shipped DNS method serves them and what credential to create, or the CNAME
// delegation of _acme-challenge to use instead. It writes nothing anywhere.
func runDomain(args []string) int {
	if len(args) == 0 || args[0] != "check" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+domainUsage)
		return exitError
	}
	fs := flag.NewFlagSet("domain check", flag.ContinueOnError)
	resolver := fs.String("resolver", "", "the recursive server to ask (default: the first in /etc/resolv.conf)")
	pos := []string{}
	rest := args[1:]
	for len(rest) > 0 {
		if err := fs.Parse(rest); err != nil {
			return exitError
		}
		if fs.NArg() == 0 {
			break
		}
		pos, rest = append(pos, fs.Arg(0)), fs.Args()[1:]
	}
	if len(pos) != 1 {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+domainUsage)
		return exitError
	}
	name := strings.TrimSuffix(strings.ToLower(pos[0]), ".")
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()
	ns, err := dnswrite.NameServers(ctx, *resolver, name)
	if err != nil {
		fmt.Printf("domain %s: %v\n", name, err)
		fmt.Println("  declare the zone's apex, the name its DNS host lists as a zone, or delegate _acme-challenge (below)")
		printDelegation(name)
		return exitError
	}
	fmt.Printf("domain %s: name servers %s\n", name, strings.Join(ns, ", "))
	chal := dnswrite.ChallengeName(name)
	if t, err := dnswrite.CNAME(ctx, *resolver, chal); err == nil && t != "" {
		fmt.Printf("  %s is a CNAME to %s: challenges are answered in that name's zone, and the domain's method and credential must write there\n", chal, t)
	}
	m, scope := dnswrite.MethodFor(ns)
	if m != "" {
		fmt.Printf("  method: %s\n  credential: %s\n", m, scope)
		fmt.Printf("  then: nextgen secret set NAME --tenant root < the credential, and a domain object with domain %s, dns %s, credential NAME\n", name, m)
		return exitOK
	}
	fmt.Println("  no shipped method's API serves these name servers")
	fmt.Println("  method rfc2136, if a server you run is the zone's primary: give a TSIG key (hmac-sha256) the right to update TXT records under the zone, and no more;")
	fmt.Println("    BIND: update-policy { grant KEYNAME zonesub TXT; }; set dns_server to the primary's host:port and dns_key_name to KEYNAME")
	printDelegation(name)
	return exitOK
}

func printDelegation(name string) {
	chal := dnswrite.ChallengeName(name)
	fmt.Printf("  or delegate: at your DNS host, add the record\n    %s. CNAME %s.<a zone you hold on a shipped method>.\n", chal, chal)
	fmt.Printf("  and declare that zone as a domain with the method; the shipped methods are %s\n", strings.Join(dnswrite.Methods, ", "))
}
