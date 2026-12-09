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
	"sync/atomic"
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
	// Zone is the DNS zone records are written in, when the domain is below its zone's apex
	// ("example.org" for the domain "trial.example.org"); "" when the domain is its own zone.
	Zone string
}

// TTL of every record written.
const TTL = 60 * time.Second

// Writer writes challenge records for one declared domain, in the zone that holds it.
type Writer struct {
	Domain string // the declared domain, without a trailing dot
	Zone   string // the zone records are written in: the domain, or a parent of it
	// Authority, when set, is the only authoritative server asked (host:port): a test hook,
	// for a zone that is not delegated in public DNS, such as the test bed's.
	Authority string
	// Resolver is the recursive server Wait asks for the zone's name servers (host:port);
	// default the first in /etc/resolv.conf.
	Resolver string
	p        interface {
		libdns.RecordGetter
		libdns.RecordAppender
		libdns.RecordDeleter
	}
	zoneArg string // the zone as the provider takes it
	// servers caches Servers for the writer's life (one domain's pass): the zone's name
	// servers are looked up once, not before every query.
	servers []string
	server  string // rfc2136's server, asked about the zone when a write fails
}

// zoneProblem is asked after a write fails: is the zone the writer writes in a zone the server
// holds? It asks the rfc2136 server (or Authority) for the zone's SOA without recursion. It
// returns "" when the server answers the zone's own SOA with authority, or when it cannot
// tell, and otherwise says what the zone is. A write to the wrong zone fails with an error
// that reads like a bad credential (BIND answers NOTAUTH, which a TSIG client reports as "bad
// authentication"), so the zone is checked before the credential is blamed.
func (w *Writer) zoneProblem(ctx context.Context) string {
	server := w.server
	if w.Authority != "" {
		server = w.Authority
	}
	if server == "" {
		return ""
	}
	m := new(dns.Msg)
	m.SetQuestion(dns.Fqdn(w.Zone), dns.TypeSOA)
	m.RecursionDesired = false
	qctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	r, err := exchange(qctx, server, m)
	if err != nil {
		return ""
	}
	for _, rr := range r.Answer {
		if soa, ok := rr.(*dns.SOA); ok && strings.EqualFold(soa.Hdr.Name, dns.Fqdn(w.Zone)) && r.Authoritative {
			return ""
		}
	}
	for _, rr := range r.Ns {
		if soa, ok := rr.(*dns.SOA); ok {
			z := strings.TrimSuffix(strings.ToLower(soa.Hdr.Name), ".")
			if z != w.Zone && strings.HasSuffix(w.Zone, "."+z) {
				return fmt.Sprintf("%s is not a zone: it is inside zone %s, which %s serves; set the domain's zone to %s", w.Zone, z, server, z)
			}
		}
	}
	if r.Rcode != dns.RcodeSuccess {
		return fmt.Sprintf("%s answered %s for the SOA of %s: it does not hold that zone; set the domain's zone to the zone that holds %s (nextgen domain check finds it)",
			server, dns.RcodeToString[r.Rcode], w.Zone, w.Domain)
	}
	return ""
}

// New makes a writer for domain through m, writing in m.Zone, or in the domain when m.Zone is
// empty.
func New(m Method, domain string) (*Writer, error) {
	domain = strings.TrimSuffix(strings.ToLower(domain), ".")
	if strings.Count(domain, ".") < 1 {
		return nil, fmt.Errorf("%q is not a domain of two labels or more", domain)
	}
	zone := strings.TrimSuffix(strings.ToLower(m.Zone), ".")
	if zone == "" {
		zone = domain
	}
	if zone != domain && !strings.HasSuffix(domain, "."+zone) {
		return nil, fmt.Errorf("zone %s does not hold domain %s", zone, domain)
	}
	w := &Writer{Domain: domain, Zone: zone, zoneArg: dns.Fqdn(zone), server: m.Server}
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
		// The module looks the zone up with GET /zones?name=<zone>, an exact match, so it
		// takes the name without the root's trailing dot.
		w.zoneArg = zone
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

// allowed says whether name is a challenge name of the domain: _acme-challenge.<domain>, or
// one label below it. Nothing else in the zone is ever written.
func (w *Writer) allowed(name string) error {
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	rest, ok := strings.CutPrefix(name, "_acme-challenge.")
	d := w.Domain
	if ok && (rest == d || (strings.HasSuffix(rest, "."+d) && !strings.Contains(strings.TrimSuffix(rest, "."+d), "."))) {
		return nil
	}
	return fmt.Errorf("refused: %s is not a challenge name of %s (_acme-challenge.%s, or one label below it)", name, d, d)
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
	if _, err := w.p.AppendRecords(ctx, w.zoneArg, w.record(name, value)); err != nil {
		if z := w.zoneProblem(ctx); z != "" {
			return fmt.Errorf("add TXT %s: %s (the server answered %q; a write sent to the wrong zone fails that way, so the credential is not known to be at fault)", name, z, scrub(err).Error())
		}
		return fmt.Errorf("add TXT %s: %w", name, scrub(err))
	}
	return nil
}

// Clear removes the TXT record name = value, and leaves any other values at name.
func (w *Writer) Clear(ctx context.Context, name, value string) error {
	if err := w.allowed(name); err != nil {
		return err
	}
	if _, err := w.p.DeleteRecords(ctx, w.zoneArg, w.record(name, value)); err != nil {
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
// each NS record's addresses, port 53. The resolver is asked only for the zone's NS records
// and the name servers' addresses, never for a name under the domain: a local resolver may
// answer names under the domain itself (a redirect zone), with no TXT data.
func (w *Writer) Servers(ctx context.Context) ([]string, error) {
	if w.Authority != "" {
		return []string{w.Authority}, nil
	}
	if w.servers != nil {
		return w.servers, nil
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
	w.servers = out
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

// queries counts the DNS queries this process has sent through exchange.
var queries atomic.Int64

// Queries is the number of DNS queries sent so far (updates through a provider not counted).
func Queries() int64 { return queries.Load() }

func exchange(ctx context.Context, server string, m *dns.Msg) (*dns.Msg, error) {
	queries.Add(1)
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
			return "cloudflare", "one Cloudflare API token, never the global API key, limited to this zone, with Zone.DNS:Edit; " +
				"libdns/cloudflare finds the zone with GET /zones?name=<zone> using that token, so if the self-check fails with \"expected 1 zone, got 0\", add Zone:Read on this same zone; never all zones"
		}
	}
	return "", ""
}

// FindZone finds the zone that holds domain by following delegations down from its top-level
// domain: the resolver is asked only for the top-level domain's name servers and for name
// servers' addresses; each level below is asked of the parent zone's own servers, with
// recursion off. So a local resolver that answers names under the domain itself (a redirect
// zone) cannot hide the real zone. It is for `domain check`; the control plane never guesses
// a zone.
func FindZone(ctx context.Context, resolver, domain string) (string, []string, error) {
	domain = strings.TrimSuffix(strings.ToLower(domain), ".")
	labels := strings.Split(domain, ".")
	if len(labels) < 2 {
		return "", nil, fmt.Errorf("%q is not a domain of two labels or more", domain)
	}
	zone := labels[len(labels)-1]
	ns, err := NameServers(ctx, resolver, zone)
	if err != nil {
		return "", nil, fmt.Errorf("the top-level domain %s: %w", zone, err)
	}
	for i := len(labels) - 2; i >= 0; i-- {
		child := strings.Join(labels[i:], ".")
		servers, err := addrsOf(ctx, resolver, ns)
		if err != nil {
			return "", nil, err
		}
		next, err := delegation(ctx, servers, child)
		if err != nil {
			return "", nil, fmt.Errorf("asking %s's servers about %s: %w", zone, child, err)
		}
		if len(next) > 0 {
			zone, ns = child, next
		}
	}
	return zone, ns, nil
}

func addrsOf(ctx context.Context, resolver string, hosts []string) ([]string, error) {
	var out []string
	for _, h := range hosts {
		as, err := lookupAddrs(ctx, resolver, h)
		if err != nil {
			continue
		}
		for _, a := range as {
			out = append(out, net.JoinHostPort(a, "53"))
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("no address for the name servers %s", strings.Join(hosts, ", "))
	}
	return out, nil
}

// delegation asks the parent's servers, without recursion, for child's NS records: a referral
// or an answer naming them means child is a zone of its own. It tries each server until one
// answers.
func delegation(ctx context.Context, servers []string, child string) ([]string, error) {
	var last error
	for _, s := range servers {
		m := new(dns.Msg)
		m.SetQuestion(dns.Fqdn(child), dns.TypeNS)
		m.RecursionDesired = false
		r, err := exchange(ctx, s, m)
		if err != nil {
			last = err
			continue
		}
		if r.Rcode != dns.RcodeSuccess && r.Rcode != dns.RcodeNameError {
			last = fmt.Errorf("%s answered %s", s, dns.RcodeToString[r.Rcode])
			continue
		}
		var ns []string
		for _, rr := range append(r.Answer, r.Ns...) {
			if n, ok := rr.(*dns.NS); ok && strings.EqualFold(strings.TrimSuffix(n.Hdr.Name, "."), child) {
				ns = append(ns, strings.TrimSuffix(strings.ToLower(n.Ns), "."))
			}
		}
		slices.Sort(ns)
		return slices.Compact(ns), nil
	}
	return nil, last
}

// CNAMEAt asks the zone's own servers (names, resolved through resolver), without recursion,
// for name's CNAME target; "" when it has none.
func CNAMEAt(ctx context.Context, resolver string, nameServers []string, name string) (string, error) {
	servers, err := addrsOf(ctx, resolver, nameServers)
	if err != nil {
		return "", err
	}
	var last error
	for _, s := range servers {
		m := new(dns.Msg)
		m.SetQuestion(dns.Fqdn(name), dns.TypeCNAME)
		m.RecursionDesired = false
		r, err := exchange(ctx, s, m)
		if err != nil {
			last = err
			continue
		}
		for _, rr := range r.Answer {
			if c, ok := rr.(*dns.CNAME); ok {
				return strings.TrimSuffix(c.Target, "."), nil
			}
		}
		return "", nil
	}
	return "", last
}
