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

const debugDNSTXTUsage = "debug dns-txt set|clear NAME --zone Z [--domain D] --value V --method rfc2136|cloudflare [--server HOST:PORT --key-name K] --secret-file F [--authority HOST:PORT] [--wait D]"

// debugDNSTXT writes or removes one challenge TXT record and waits until every authoritative
// server answers it: slice 5's test of the DNS methods. The credential is read from a file,
// never from the command line.
func debugDNSTXT(args []string) int {
	if len(args) == 0 || (args[0] != "set" && args[0] != "clear") {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugDNSTXTUsage)
		return exitError
	}
	op := args[0]
	fs := flag.NewFlagSet("debug dns-txt", flag.ContinueOnError)
	zone := fs.String("zone", "", "the DNS zone records are written in")
	domain := fs.String("domain", "", "the declared domain, when it is below the zone's apex (default: the zone)")
	value := fs.String("value", "", "the TXT value")
	method := fs.String("method", "rfc2136", "rfc2136 or cloudflare")
	server := fs.String("server", "", "rfc2136: the primary's host:port")
	keyName := fs.String("key-name", "", "rfc2136: the TSIG key's name")
	secretFile := fs.String("secret-file", "", "a file holding the TSIG secret (base64) or the API token")
	authority := fs.String("authority", "", "ask only this server as the zone's authority (test hook)")
	wait := fs.Duration("wait", 60*time.Second, "how long to wait for every authoritative server")
	if len(args) < 2 || fs.Parse(args[2:]) != nil || fs.NArg() > 0 || *zone == "" || *value == "" || *secretFile == "" {
		fmt.Fprintln(os.Stderr, "usage: nextgen "+debugDNSTXTUsage)
		return exitError
	}
	name := args[1]
	b, err := os.ReadFile(*secretFile)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug dns-txt:", err)
		return exitError
	}
	if *domain == "" {
		*domain = *zone
	}
	w, err := dnswrite.New(dnswrite.Method{Name: *method, Server: *server, KeyName: *keyName, Secret: strings.TrimSpace(string(b)), Zone: *zone}, *domain)
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug dns-txt:", err)
		return exitError
	}
	w.Authority = *authority
	ctx, cancel := context.WithTimeout(context.Background(), *wait+10*time.Second)
	defer cancel()
	start := time.Now()
	if op == "set" {
		err = w.Present(ctx, name, *value)
	} else {
		err = w.Clear(ctx, name, *value)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug dns-txt:", err)
		return exitRejected
	}
	wctx, wcancel := context.WithTimeout(ctx, *wait)
	defer wcancel()
	servers, err := w.Wait(wctx, name, *value, op == "set")
	if err != nil {
		fmt.Fprintln(os.Stderr, "nextgen debug dns-txt:", err)
		return exitError
	}
	what := "answered by"
	if op == "clear" {
		what = "gone from"
	}
	fmt.Printf("%s TXT %s %q: %s %s in %.1f s\n", op, name, *value, what, strings.Join(servers, ", "), time.Since(start).Seconds())
	return exitOK
}
