// Package dnswrite writes and removes the TXT records of DNS challenges under a declared
// domain, and waits until every authoritative server answers them (plans/home-trial.md,
// "Build log: domains and DNS"). It serves the certificates half of a domain; the records
// half, when it is built, writes through the same methods.
//
// Each method is a libdns provider compiled in: RFC 2136 with TSIG, and Cloudflare's API. A
// write outside the challenge names, _acme-challenge.<domain> and _acme-challenge.<label>.<domain>,
// is refused before it leaves the process.
package dnswrite

import (
	"context"
	"errors"
	"fmt"
	"net"
	"slices"
	"strings"
	"time"

	"github.com/libdns/cloudflare"
	"github.com/libdns/libdns"
	"github.com/libdns/rfc2136"
	"github.com/miekg/dns"
)

// Methods are the DNS methods shipped in the binary.
var Methods = []string{"rfc2136", "cloudflare"}

// Method is how to write one domain's records: the method's name and what it needs. Secret
// is the credential's value: a TSIG secret in base64, or a Cloudflare API token. It is never
// logged or returned in an error.
type Method struct {
	Name    string // rfc2136 | cloudflare
	Server  string // rfc2136: the primary's host:port
	KeyName string // rfc2136: the TSIG key's name
	KeyAlg  string // rfc2136: default hmac-sha256
	Secret  string // rfc2136: the TSIG secret, base64; cloudflare: an API token, or two lines (see New)
}

// TTL of every record written.
const TTL = 60 * time.Second

// Writer writes challenge records under one zone, the declared domain.
type Writer struct {
	Zone string // the domain, without a trailing dot
	// Authority, when set, is the only authoritative server asked (host:port): a test hook,
	// for a zone that is not delegated in public DNS, such as the test bed's.
	Authority string
	// Resolver is the recursive server Wait asks for the zone's name servers (host:port);
	// default the first in /etc/resolv.conf.
	Resolver string
	p        interface {
		libdns.RecordAppender
		libdns.RecordDeleter
	}
}

// New makes a writer for zone through m.
func New(m Method, zone string) (*Writer, error) {
	zone = strings.TrimSuffix(strings.ToLower(zone), ".")
	if strings.Count(zone, ".") < 1 {
		return nil, fmt.Errorf("%q is not a domain of two labels or more", zone)
	}
	w := &Writer{Zone: zone}
	switch m.Name {
	case "rfc2136":
		if m.Server == "" || m.KeyName == "" {
			return nil, errors.New("rfc2136 needs a server and a TSIG key name")
		}
		if _, _, err := net.SplitHostPort(m.Server); err != nil {
			return nil, fmt.Errorf("rfc2136 server %q is not host:port", m.Server)
		}
		alg := m.KeyAlg
		if alg == "" {
			alg = "hmac-sha256"
		}
		if !slices.Contains([]string{"hmac-sha256", "hmac-sha384", "hmac-sha512"}, alg) {
			return nil, fmt.Errorf("TSIG algorithm %q: use hmac-sha256, hmac-sha384 or hmac-sha512", alg)
		}
		w.p = &rfc2136.Provider{Server: m.Server, KeyName: m.KeyName, KeyAlg: alg, Key: strings.TrimSpace(m.Secret)}
	case "cloudflare":
		// One token, or two lines: a token that edits DNS in this zone alone, then a token
		// that reads zones, which libdns/cloudflare uses to find the zone's identifier.
		dnsTok, zoneTok, _ := strings.Cut(strings.TrimSpace(m.Secret), "\n")
		w.p = &cloudflare.Provider{APIToken: strings.TrimSpace(dnsTok), ZoneToken: strings.TrimSpace(zoneTok)}
	default:
		return nil, fmt.Errorf("no DNS method %q in this release; it has %s", m.Name, strings.Join(Methods, ", "))
	}
	return w, nil
}

// ChallengeName is the TXT name a DNS challenge for host uses: _acme-challenge.<host>, with a
// wildcard's "*." removed.
func ChallengeName(host string) string {
	return "_acme-challenge." + strings.TrimPrefix(host, "*.")
}

// allowed says whether name is a challenge name under the zone.
func (w *Writer) allowed(name string) error {
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	rest, ok := strings.CutPrefix(name, "_acme-challenge.")
	if ok && (rest == w.Zone || (strings.HasSuffix(rest, "."+w.Zone) && !strings.Contains(strings.TrimSuffix(rest, "."+w.Zone), "."))) {
		return nil
	}
	return fmt.Errorf("refused: %s is not a challenge name under %s (_acme-challenge.%s, or one label below it)", name, w.Zone, w.Zone)
}

func (w *Writer) record(name, value string) []libdns.Record {
	rel := libdns.RelativeName(dns.Fqdn(name), dns.Fqdn(w.Zone))
	return []libdns.Record{libdns.TXT{Name: rel, TTL: TTL, Text: value}}
}

// Present adds the TXT record name = value, beside any other values at name.
func (w *Writer) Present(ctx context.Context, name, value string) error {
	if err := w.allowed(name); err != nil {
		return err
	}
	if _, err := w.p.AppendRecords(ctx, dns.Fqdn(w.Zone), w.record(name, value)); err != nil {
		return fmt.Errorf("add TXT %s: %w", name, scrub(err))
	}
	return nil
}

// Clear removes the TXT record name = value, and leaves any other values at name.
func (w *Writer) Clear(ctx context.Context, name, value string) error {
	if err := w.allowed(name); err != nil {
		return err
	}
	if _, err := w.p.DeleteRecords(ctx, dns.Fqdn(w.Zone), w.record(name, value)); err != nil {
		return fmt.Errorf("remove TXT %s: %w", name, scrub(err))
	}
	return nil
}

// scrub drops nothing today: neither provider puts its credential in an error. It is the one
// place to cut one out if a provider starts to.
func scrub(err error) error { return err }

// Wait polls every authoritative server of the zone until each answers name with value
// (present) or without it (!present), or ctx ends. It returns the servers it asked.
func (w *Writer) Wait(ctx context.Context, name, value string, present bool) ([]string, error) {
	servers, err := w.Servers(ctx)
	if err != nil {
		return nil, err
	}
	pending := slices.Clone(servers)
	for {
		var still []string
		var last error
		for _, s := range pending {
			vals, err := TXT(ctx, s, name)
			if err != nil {
				last = fmt.Errorf("%s: %w", s, err)
				still = append(still, s)
				continue
			}
			if slices.Contains(vals, value) != present {
				still = append(still, s)
			}
		}
		if len(still) == 0 {
			return servers, nil
		}
		pending = still
		select {
		case <-ctx.Done():
			what := "the record"
			if !present {
				what = "the record's removal"
			}
			if last != nil {
				return servers, fmt.Errorf("%s did not reach %s: %v", what, strings.Join(still, ", "), last)
			}
			return servers, fmt.Errorf("%s did not reach %s", what, strings.Join(still, ", "))
		case <-time.After(500 * time.Millisecond):
		}
	}
}

// Servers lists the zone's authoritative servers as host:port: Authority alone when set, else
// each NS record's addresses, port 53.
func (w *Writer) Servers(ctx context.Context) ([]string, error) {
	if w.Authority != "" {
		return []string{w.Authority}, nil
	}
	ns, err := NameServers(ctx, w.Resolver, w.Zone)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, n := range ns {
		addrs, err := lookupAddrs(ctx, w.Resolver, n)
		if err != nil {
			return nil, fmt.Errorf("name server %s: %w", n, err)
		}
		for _, a := range addrs {
			out = append(out, net.JoinHostPort(a, "53"))
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no address for any name server of %s", w.Zone)
	}
	return out, nil
}

// TXT asks server (host:port) for name's TXT values, without recursion.
func TXT(ctx context.Context, server, name string) ([]string, error) {
	m := new(dns.Msg)
	m.SetQuestion(dns.Fqdn(name), dns.TypeTXT)
	m.RecursionDesired = false
	r, err := exchange(ctx, server, m)
	if err != nil {
		return nil, err
	}
	if r.Rcode != dns.RcodeSuccess && r.Rcode != dns.RcodeNameError {
		return nil, fmt.Errorf("answered %s", dns.RcodeToString[r.Rcode])
	}
	var out []string
	for _, rr := range r.Answer {
		if t, ok := rr.(*dns.TXT); ok {
			out = append(out, strings.Join(t.Txt, ""))
		}
	}
	return out, nil
}

// NameServers asks resolver ("" for the system's) for zone's NS records.
func NameServers(ctx context.Context, resolver, zone string) ([]string, error) {
	r, err := ask(ctx, resolver, zone, dns.TypeNS)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, rr := range r.Answer {
		if n, ok := rr.(*dns.NS); ok {
			out = append(out, strings.TrimSuffix(strings.ToLower(n.Ns), "."))
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("%s has no NS records (is it the zone's apex?)", zone)
	}
	slices.Sort(out)
	return out, nil
}

// CNAME asks resolver for name's CNAME target, "" when it has none.
func CNAME(ctx context.Context, resolver, name string) (string, error) {
	r, err := ask(ctx, resolver, name, dns.TypeCNAME)
	if err != nil {
		return "", err
	}
	for _, rr := range r.Answer {
		if c, ok := rr.(*dns.CNAME); ok {
			return strings.TrimSuffix(c.Target, "."), nil
		}
	}
	return "", nil
}

func lookupAddrs(ctx context.Context, resolver, host string) ([]string, error) {
	var out []string
	for _, t := range []uint16{dns.TypeA, dns.TypeAAAA} {
		r, err := ask(ctx, resolver, host, t)
		if err != nil {
			return nil, err
		}
		for _, rr := range r.Answer {
			switch a := rr.(type) {
			case *dns.A:
				out = append(out, a.A.String())
			case *dns.AAAA:
				out = append(out, a.AAAA.String())
			}
		}
	}
	return out, nil
}

func ask(ctx context.Context, resolver, name string, t uint16) (*dns.Msg, error) {
	if resolver == "" {
		cc, err := dns.ClientConfigFromFile("/etc/resolv.conf")
		if err != nil || len(cc.Servers) == 0 {
			return nil, fmt.Errorf("no resolver: %v", err)
		}
		resolver = net.JoinHostPort(cc.Servers[0], cc.Port)
	}
	m := new(dns.Msg)
	m.SetQuestion(dns.Fqdn(name), t)
	r, err := exchange(ctx, resolver, m)
	if err != nil {
		return nil, err
	}
	if r.Rcode != dns.RcodeSuccess {
		return nil, fmt.Errorf("%s %s: %s answered %s", name, dns.TypeToString[t], resolver, dns.RcodeToString[r.Rcode])
	}
	return r, nil
}

func exchange(ctx context.Context, server string, m *dns.Msg) (*dns.Msg, error) {
	c := &dns.Client{Timeout: 3 * time.Second}
	r, _, err := c.ExchangeContext(ctx, m, server)
	if err == nil && r.Truncated {
		c.Net = "tcp"
		r, _, err = c.ExchangeContext(ctx, m, server)
	}
	return r, err
}

// MethodFor names the shipped method whose API serves a zone with these name servers, and the
// credential to create for it; "" when none does.
func MethodFor(nameServers []string) (method, credential string) {
	for _, n := range nameServers {
		if strings.HasSuffix(n, ".ns.cloudflare.com") {
			return "cloudflare", "two Cloudflare API tokens, never the global API key, in one secret on two lines: first one with Zone.DNS:Edit for this zone only, then one with Zone:Read for all zones (libdns/cloudflare finds the zone by name with it); or a single token with both permissions on all zones"
		}
	}
	return "", ""
}
