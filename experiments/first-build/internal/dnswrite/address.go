package dnswrite

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"net/netip"
	"slices"
	"strings"
	"time"

	"github.com/libdns/libdns"
	"github.com/miekg/dns"
)

// The records half (plans/home-trial.md, "Build log: a route's DNS record"): one A or AAAA
// record per host, pointing at the gateway that serves it. These calls write and remove only
// address records, and only at a host under the writer's domain that is a plain host name:
// never a challenge name, a wildcard or any name starting with "_".

// RecordTTL is the TTL of every address record written: how long a resolver may keep a
// moved or removed route's old address.
const RecordTTL = 300 * time.Second

// hostAllowed says whether name is a host the records half may write: the domain or a name
// below it, each label a plain host label.
func (w *Writer) hostAllowed(name string) error {
	name = strings.TrimSuffix(strings.ToLower(name), ".")
	if name != w.Domain && !strings.HasSuffix(name, "."+w.Domain) {
		return fmt.Errorf("refused: %s is not under domain %s", name, w.Domain)
	}
	for _, l := range strings.Split(name, ".") {
		if l == "" || l == "*" || strings.HasPrefix(l, "_") {
			return fmt.Errorf("refused: %s is not a plain host name; the records half writes only those", name)
		}
	}
	return nil
}

func (w *Writer) address(name string, ip netip.Addr, ttl time.Duration) []libdns.Record {
	rel := libdns.RelativeName(dns.Fqdn(name), dns.Fqdn(w.Zone))
	return []libdns.Record{libdns.Address{Name: rel, TTL: ttl, IP: ip}}
}

// AddAddress adds the record name = ip (A or AAAA), beside any other values at name.
func (w *Writer) AddAddress(ctx context.Context, name string, ip netip.Addr) error {
	if err := w.hostAllowed(name); err != nil {
		return err
	}
	if _, err := w.p.AppendRecords(ctx, w.zoneArg, w.address(name, ip, RecordTTL)); err != nil {
		if z := w.zoneProblem(ctx); z != "" {
			return fmt.Errorf("add %s %s: %s (the server answered %q)", AddrType(ip), name, z, scrub(err).Error())
		}
		return fmt.Errorf("add %s %s: %w", AddrType(ip), name, scrub(err))
	}
	return nil
}

// RemoveAddress removes the record name = ip, and leaves any other values at name.
func (w *Writer) RemoveAddress(ctx context.Context, name string, ip netip.Addr) error {
	if err := w.hostAllowed(name); err != nil {
		return err
	}
	if _, err := w.p.DeleteRecords(ctx, w.zoneArg, w.address(name, ip, RecordTTL)); err != nil {
		return fmt.Errorf("remove %s %s: %w", AddrType(ip), name, scrub(err))
	}
	return nil
}

// AddrType is "A" for an IPv4 address and "AAAA" for an IPv6 one.
func AddrType(ip netip.Addr) string {
	if ip.Is4() || ip.Is4In6() {
		return "A"
	}
	return "AAAA"
}

// Held is what one authoritative server answers at a name, without recursion: its A and AAAA
// values and its CNAME target. Wildcard says the answer is the zone's wildcard's, not a record
// at the name itself.
type Held struct {
	Values   []string
	CNAME    string
	Wildcard bool
}

// Empty says no record is at the name itself.
func (h Held) Empty() bool { return h.Wildcard || (len(h.Values) == 0 && h.CNAME == "") }

func (h Held) String() string {
	var out []string
	if h.CNAME != "" {
		out = append(out, "CNAME "+h.CNAME)
	}
	for _, v := range h.Values {
		t := "A"
		if strings.Contains(v, ":") {
			t = "AAAA"
		}
		out = append(out, t+" "+v)
	}
	if len(out) == 0 {
		return "nothing"
	}
	return strings.Join(out, ", ")
}

// At asks the zone's first answering authoritative server what it holds at name. A name the
// zone's wildcard answers is told apart by asking a random sibling name too: when that gets
// the same answer, the answer is the wildcard's, and a record written at name takes
// precedence over it without changing it.
func (w *Writer) At(ctx context.Context, name string) (Held, error) {
	servers, err := w.Servers(ctx)
	if err != nil {
		return Held{}, err
	}
	var last error
	for _, s := range servers {
		h, err := held(ctx, s, name)
		if err != nil {
			last = fmt.Errorf("%s: %w", s, err)
			continue
		}
		if !h.Empty() {
			b := make([]byte, 6)
			rand.Read(b)
			parent := name[strings.Index(name, ".")+1:]
			if p, err := held(ctx, s, "nextgen-absent-"+hex.EncodeToString(b)+"."+parent); err == nil &&
				slices.Equal(p.Values, h.Values) && p.CNAME == h.CNAME {
				h.Wildcard = true
			}
		}
		return h, nil
	}
	return Held{}, last
}

func held(ctx context.Context, server, name string) (Held, error) {
	var h Held
	for _, t := range []uint16{dns.TypeA, dns.TypeAAAA} {
		m := new(dns.Msg)
		m.SetQuestion(dns.Fqdn(name), t)
		m.RecursionDesired = false
		r, err := exchange(ctx, server, m)
		if err != nil {
			return h, err
		}
		if r.Rcode != dns.RcodeSuccess && r.Rcode != dns.RcodeNameError {
			return h, fmt.Errorf("answered %s", dns.RcodeToString[r.Rcode])
		}
		for _, rr := range r.Answer {
			switch a := rr.(type) {
			case *dns.A:
				h.Values = append(h.Values, a.A.String())
			case *dns.AAAA:
				h.Values = append(h.Values, a.AAAA.String())
			case *dns.CNAME:
				h.CNAME = strings.TrimSuffix(a.Target, ".")
			}
		}
	}
	slices.Sort(h.Values)
	h.Values = slices.Compact(h.Values)
	return h, nil
}

// WaitAddress polls every authoritative server until each answers name with ip (present) or
// without it (!present), or ctx ends.
func (w *Writer) WaitAddress(ctx context.Context, name string, ip netip.Addr, present bool) error {
	servers, err := w.Servers(ctx)
	if err != nil {
		return err
	}
	pending := slices.Clone(servers)
	for {
		var still []string
		var last error
		for _, s := range pending {
			h, err := held(ctx, s, name)
			if err != nil {
				last = fmt.Errorf("%s: %w", s, err)
				still = append(still, s)
				continue
			}
			if slices.Contains(h.Values, ip.String()) != present {
				still = append(still, s)
			}
		}
		if len(still) == 0 {
			return nil
		}
		pending = still
		select {
		case <-ctx.Done():
			if last != nil {
				return fmt.Errorf("%s %s did not reach %s: %v", AddrType(ip), name, strings.Join(still, ", "), last)
			}
			return fmt.Errorf("%s %s did not reach %s", AddrType(ip), name, strings.Join(still, ", "))
		case <-time.After(500 * time.Millisecond):
		}
	}
}

// SelfCheckAddress writes an A record at a random name under the domain with a documentation
// address (192.0.2.1, RFC 5737), waits until every authoritative server answers it, and
// removes it: the records half's credential can write address records in the zone.
func (w *Writer) SelfCheckAddress(ctx context.Context) error {
	b := make([]byte, 6)
	rand.Read(b)
	name := "nextgen-self-check-" + hex.EncodeToString(b) + "." + w.Domain
	ip := netip.MustParseAddr("192.0.2.1")
	if err := w.AddAddress(ctx, name, ip); err != nil {
		return err
	}
	werr := w.WaitAddress(ctx, name, ip, true)
	rerr := w.RemoveAddress(context.WithoutCancel(ctx), name, ip)
	if werr != nil {
		return werr
	}
	return rerr
}
