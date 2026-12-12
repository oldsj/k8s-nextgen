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
// address (192.0.2.1, RFC 5737) and its ownership record, waits until every authoritative
// server answers it, lists the zone and finds both, and removes both: the records half's
// credential can write address and TXT records in the zone, and list it.
func (w *Writer) SelfCheckAddress(ctx context.Context) error {
	b := make([]byte, 6)
	rand.Read(b)
	name := "nextgen-self-check-" + hex.EncodeToString(b) + "." + w.Domain
	ip := netip.MustParseAddr("192.0.2.1")
	owner := "nextgen self-check"
	if err := w.AddOwned(ctx, name, ip, owner); err != nil {
		return err
	}
	werr := w.WaitAddress(ctx, name, ip, true)
	if werr == nil {
		// The zone must list what was written, since the half decides from the listing.
		var l Listing
		if l, werr = w.List(ctx); werr == nil {
			addrs, _ := l.Holds(name, w.Zone)
			_, at := l.Owner(name, "-")
			if !slices.Contains(addrs, ip.String()) || !slices.Contains(at, "TXT "+owner) {
				werr = fmt.Errorf("the zone's listing does not show what was written at %s (addresses %v; at %s: %v)", name, addrs, OwnerName(name), at)
			}
		}
	}
	rerr := w.RemoveOwned(context.WithoutCancel(ctx), name, ip, []string{owner})
	if werr != nil {
		return werr
	}
	return rerr
}

// Ownership. Beside every address record the records half writes one TXT record at a companion
// name, OwnerName(host), whose value names this cluster and carries a token for the address
// written. A name is the cluster's own if and only if that record is there and names this
// cluster: the zone, not only the store, proves what the cluster wrote, so a store restored
// from before a record was written finds it again. The companion's first label starts with
// "_", which no host may, so it is never a route's host; "_nextgen" is not "_acme-challenge",
// so it never meets a challenge record; and a wildcard "*.D" in the zone never answers it in a
// listing, which holds only records written at their own names.
//
// The value is public, as every record in a public zone is. It names no tenant, route or
// gateway: only the cluster's identifier and the token.

// OwnerLabel is the companion name's first label.
const OwnerLabel = "_nextgen"

// OwnerName is the name of host's ownership record.
func OwnerName(host string) string { return OwnerLabel + "." + host }

// MAC keys ownership tokens: HMAC-SHA-256 under a key only the cluster holds (the secrets
// provider derives it from the root key; see secrets.File.OwnershipMAC).
type MAC func(msg []byte) []byte

// OwnerToken is the first 16 hex digits (64 bits) of mac over the cluster, the host and the
// address. Without the key it cannot be made, so a party that may write TXT records in the
// zone (another ACME client's key, say) cannot make the cluster take an address for its own.
// The key comes from the root key, which a restore keeps, so ownership survives a restore. It
// tells which address at a name the cluster wrote, so a value the owner put there in place of
// the cluster's is never taken for the cluster's.
func OwnerToken(mac MAC, cluster, host string, ip netip.Addr) string {
	h := mac([]byte("nextgen-owner\x00" + cluster + "\x00" + strings.ToLower(host) + "\x00" + ip.String()))
	return hex.EncodeToString(h[:8])
}

// OwnerValue is the ownership record's value for the address ip at host, written by cluster
// (the root tenant's identifier, which survives a restore).
func OwnerValue(mac MAC, cluster, host string, ip netip.Addr) string {
	return "nextgen cluster=" + cluster + " v=" + OwnerToken(mac, cluster, host, ip)
}

// OwnedBy says whether an ownership record's value names cluster.
func OwnedBy(value, cluster string) bool {
	return strings.HasPrefix(strings.Trim(value, `"`), "nextgen cluster="+cluster+" ")
}

// OwnedAddrs are the values of addrs that one of the ownership records own vouches for.
func OwnedAddrs(mac MAC, cluster, host string, addrs, own []string) []string {
	var out []string
	for _, a := range addrs {
		ip, err := netip.ParseAddr(a)
		if err == nil && slices.Contains(own, OwnerValue(mac, cluster, host, ip)) {
			out = append(out, a)
		}
	}
	return out
}

// Earlier is an ownership record that names another cluster and whose token verifies under
// this cluster's key for its host and one address (plans/recoverable.md, A4). The key comes
// from the root key, so only a store under the same root key could have written it: an
// earlier store on this machine, set aside by a fresh store. A record that names another
// cluster and does not verify is never one.
type Earlier struct {
	Value   string // the record's value, without quotes
	Cluster string // the cluster it names
	Addr    string // the address its token is for
}

// ownerCluster is the cluster an ownership record's value names, when the value has exactly
// the form OwnerValue writes.
func ownerCluster(value string) (string, bool) {
	rest, ok := strings.CutPrefix(value, "nextgen cluster=")
	if !ok {
		return "", false
	}
	c, tok, ok := strings.Cut(rest, " v=")
	if !ok || c == "" || strings.ContainsAny(c, " \"") || len(tok) != 16 {
		return "", false
	}
	return c, true
}

// EarlierOwners are host's ownership records that name a cluster other than cluster and whose
// token verifies under mac for host and one of addrs, each with the address it is for.
func (l Listing) EarlierOwners(mac MAC, host, cluster string, addrs []string) []Earlier {
	var out []Earlier
	for _, rr := range l[strings.ToLower(OwnerName(host))] {
		if rr.Type != "TXT" {
			continue
		}
		v := strings.Trim(rr.Data, `"`)
		c, ok := ownerCluster(v)
		if !ok || c == cluster {
			continue
		}
		for _, a := range addrs {
			if ip, err := netip.ParseAddr(a); err == nil && OwnerValue(mac, c, host, ip) == v {
				out = append(out, Earlier{Value: v, Cluster: c, Addr: ip.String()})
				break
			}
		}
	}
	return out
}

// EarlierHosts are the plain hosts that hold an address one of their EarlierOwners vouches
// for.
func (l Listing) EarlierHosts(mac MAC, cluster, zone string) []string {
	var out []string
	for n := range l {
		h, ok := strings.CutPrefix(n, OwnerLabel+".")
		if !ok || !plainHost(h) {
			continue
		}
		if addrs, _ := l.Holds(h, zone); len(l.EarlierOwners(mac, h, cluster, addrs)) > 0 {
			out = append(out, h)
		}
	}
	slices.Sort(out)
	return out
}

// OwnedHosts are the plain hosts whose companion name holds an ownership record naming
// cluster. Names are compared exactly as the zone lists them: a record at "_nextgen.*.D" is
// written at the literal name "*", is no host's companion, and is passed over, so one such
// record cannot stall the domain.
func (l Listing) OwnedHosts(cluster string) []string {
	var out []string
	for n, rrs := range l {
		h, ok := strings.CutPrefix(n, OwnerLabel+".")
		if !ok || !plainHost(h) {
			continue
		}
		for _, rr := range rrs {
			if rr.Type == "TXT" && OwnedBy(rr.Data, cluster) {
				out = append(out, h)
				break
			}
		}
	}
	slices.Sort(out)
	return out
}

// plainHost says whether h could be a route's host: letters, digits and hyphens in each label,
// no wildcard and no label starting with "_".
func plainHost(h string) bool {
	if h == "" || len(h) > 253 {
		return false
	}
	for _, l := range strings.Split(h, ".") {
		if l == "" || len(l) > 63 || l[0] == '-' || l[len(l)-1] == '-' {
			return false
		}
		for _, r := range l {
			if !(r >= 'a' && r <= 'z' || r >= '0' && r <= '9' || r == '-') {
				return false
			}
		}
	}
	return true
}

// Listing is the zone's own records as the method lists them, by absolute lower-case name
// without the trailing dot: what is written at each name, never what a wildcard answers.
// rfc2136 lists by a zone transfer (AXFR) signed with the same key, so the DNS server must
// allow the key to transfer the zone; Cloudflare lists through its API, every type.
type Listing map[string][]libdns.RR

// List reads the zone's records. An error means nothing can be told about any name, and the
// records half then writes and removes nothing.
func (w *Writer) List(ctx context.Context) (Listing, error) {
	recs, err := w.p.GetRecords(ctx, w.zoneArg)
	if err != nil {
		return nil, fmt.Errorf("the zone %s could not be listed, so nothing is written or removed (rfc2136 lists by a zone transfer, which the server must allow the key): %w", w.Zone, scrub(err))
	}
	l := Listing{}
	for _, r := range recs {
		rr := r.RR()
		n := strings.ToLower(strings.TrimSuffix(libdns.AbsoluteName(rr.Name, dns.Fqdn(w.Zone)), "."))
		l[n] = append(l[n], rr)
	}
	return l, nil
}

// apexOwn are the types a zone's apex always holds for itself, and the DNSSEC records any
// signed name holds: none of them is a record someone made at a host.
var apexOwn = map[string]bool{"SOA": true, "NS": true, "DNSKEY": true, "CDS": true, "CDNSKEY": true, "NSEC3PARAM": true}
var signing = map[string]bool{"RRSIG": true, "NSEC": true, "NSEC3": true}

// Holds is what the zone holds at name: its A and AAAA values, and every other record as
// "TYPE data". At the zone's apex its own SOA, NS and keys are left out, and DNSSEC records
// everywhere.
func (l Listing) Holds(name, zone string) (addrs, others []string) {
	name = strings.ToLower(strings.TrimSuffix(name, "."))
	apex := name == strings.ToLower(strings.TrimSuffix(zone, "."))
	for _, rr := range l[name] {
		switch {
		case rr.Type == "A" || rr.Type == "AAAA":
			if ip, err := netip.ParseAddr(rr.Data); err == nil {
				addrs = append(addrs, ip.String())
			}
		case signing[rr.Type], apex && apexOwn[rr.Type]:
		default:
			others = append(others, rr.Type+" "+rr.Data)
		}
	}
	slices.Sort(addrs)
	return slices.Compact(addrs), others
}

// Owner is what the zone holds at host's companion name: the ownership records that name
// cluster, and anything else there.
func (l Listing) Owner(host, cluster string) (own, others []string) {
	for _, rr := range l[strings.ToLower(OwnerName(host))] {
		if rr.Type == "TXT" && OwnedBy(rr.Data, cluster) {
			own = append(own, strings.Trim(rr.Data, `"`))
			continue
		}
		if !signing[rr.Type] {
			others = append(others, rr.Type+" "+rr.Data)
		}
	}
	return own, others
}

func (w *Writer) owner(host, value string) libdns.Record {
	return libdns.TXT{Name: libdns.RelativeName(dns.Fqdn(OwnerName(host)), dns.Fqdn(w.Zone)), TTL: RecordTTL, Text: strings.Trim(value, `"`)}
}

// AddOwned writes host's ownership record and its address record, in one update where the
// method allows (rfc2136: one message, so neither is ever there without the other).
func (w *Writer) AddOwned(ctx context.Context, host string, ip netip.Addr, owner string) error {
	if err := w.hostAllowed(host); err != nil {
		return err
	}
	recs := append([]libdns.Record{w.owner(host, owner)}, w.address(host, ip, RecordTTL)...)
	if _, err := w.p.AppendRecords(ctx, w.zoneArg, recs); err != nil {
		if z := w.zoneProblem(ctx); z != "" {
			return fmt.Errorf("add %s %s and its ownership record: %s (the server answered %q)", AddrType(ip), host, z, scrub(err).Error())
		}
		return fmt.Errorf("add %s %s and its ownership record: %w", AddrType(ip), host, scrub(err))
	}
	return nil
}

// AddOwner writes host's ownership record alone.
func (w *Writer) AddOwner(ctx context.Context, host, owner string) error {
	if err := w.hostAllowed(host); err != nil {
		return err
	}
	if _, err := w.p.AppendRecords(ctx, w.zoneArg, []libdns.Record{w.owner(host, owner)}); err != nil {
		return fmt.Errorf("add the ownership record of %s: %w", host, scrub(err))
	}
	return nil
}

// RemoveOwned removes host's address record ip (when valid) and the ownership records given,
// in one update where the method allows. Any other value at either name stays.
func (w *Writer) RemoveOwned(ctx context.Context, host string, ip netip.Addr, owners []string) error {
	if err := w.hostAllowed(host); err != nil {
		return err
	}
	var recs []libdns.Record
	if ip.IsValid() {
		recs = append(recs, w.address(host, ip, RecordTTL)...)
	}
	for _, o := range owners {
		recs = append(recs, w.owner(host, o))
	}
	if len(recs) == 0 {
		return nil
	}
	if _, err := w.p.DeleteRecords(ctx, w.zoneArg, recs); err != nil {
		return fmt.Errorf("remove %s and its ownership record: %w", host, scrub(err))
	}
	return nil
}
