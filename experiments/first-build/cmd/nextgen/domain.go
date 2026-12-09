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
	zone, ns, err := dnswrite.FindZone(ctx, *resolver, name)
	if err != nil {
		fmt.Printf("domain %s: %v\n", name, err)
		printDelegation(name)
		return exitError
	}
	fmt.Printf("domain %s: in zone %s, name servers %s\n", name, zone, strings.Join(ns, ", "))
	zoneLine := ""
	if zone != name {
		zoneLine = ", zone " + zone
		fmt.Printf("  the domain is below its zone's apex: add to the domain object\n    zone: %s\n", zone)
	}
	// The challenge name is asked of the zone's own servers, never of the local resolver,
	// which may answer names under the domain itself.
	chal := dnswrite.ChallengeName(name)
	if t, err := dnswrite.CNAMEAt(ctx, *resolver, ns, chal); err == nil && t != "" {
		fmt.Printf("  %s is a CNAME to %s: challenges are answered in that name's zone, and the domain's method and credential must write there\n", chal, t)
	}
	m, scope := dnswrite.MethodFor(ns)
	if m != "" {
		fmt.Printf("  method: %s\n  credential: %s\n", m, scope)
		fmt.Printf("  then: a secret in the root tenant holding the credential, and a domain object with domain %s%s, dns %s, credential <the secret>\n", name, zoneLine, m)
		printRecords(name, m)
		return exitOK
	}
	fmt.Println("  no shipped method's API serves these name servers")
	fmt.Println("  method rfc2136, if a server you run is the zone's primary: give a TSIG key (hmac-sha256) the right to update TXT records under the zone, and no more;")
	fmt.Println("    BIND: update-policy { grant KEYNAME zonesub TXT; }; set dns_server to the primary's host:port and dns_key_name to KEYNAME")
	printDelegation(name)
	printRecords(name, "rfc2136")
	return exitOK
}

func printDelegation(name string) {
	chal := dnswrite.ChallengeName(name)
	fmt.Printf("  or delegate: at your DNS host, add the record\n    %s. CNAME %s.<a zone you hold on a shipped method>.\n", chal, chal)
	fmt.Printf("  and declare that zone as a domain with the method; the shipped methods are %s\n", strings.Join(dnswrite.Methods, ", "))
}

// printRecords says what the records half needs: the right to write address records too.
func printRecords(name, method string) {
	fmt.Printf("  records half (records: dns), for a route's record to come unasked: the cluster writes one A or AAAA record per route under %s, TTL %d s, pointing at its gateway's address, private ones included, with an ownership record beside it (TXT at _nextgen.HOST naming this cluster); it reads the zone's own records to decide, writes only names that hold nothing of any type, and never touches a record it did not write\n",
		name, int(dnswrite.RecordTTL.Seconds()))
	switch method {
	case "cloudflare":
		fmt.Println("    the same token's Zone.DNS:Edit covers it, listing included; or give the half its own token with records_credential")
	default:
		fmt.Println("    BIND: the key also needs A and AAAA, and to list the zone: update-policy { grant KEYNAME zonesub TXT A AAAA; }; allow-transfer { key KEYNAME; }; or a second key for the half alone, set as records_credential")
	}
	fmt.Println("    a delegated _acme-challenge CNAME does not serve the records half: the half writes in the domain's own zone")
	fmt.Println("    without the half: DNS must already answer each route's name with its gateway's address (a record or a wildcard you keep), and nothing is written")
}
