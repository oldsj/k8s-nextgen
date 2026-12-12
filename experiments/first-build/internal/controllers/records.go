package controllers

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/dnswrite"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/restore"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// controller:records, the records half of a domain (plans/home-trial.md, "Build log: a
// route's DNS record"). For each domain whose records half is declared (records: dns), it
// keeps one address record for every live route under the domain and for every gateway's
// sign-in host under it, pointing at the address of the gateway that serves the host:
//   - a self-check first, whenever the half's DNS set-up changes: an A record at a random name
//     under the domain, seen by every authoritative server, then removed; a failure opens
//     R0410 on the domain and nothing is written or removed until it passes;
//   - a record is decided (a dns_record row, status kept) before it is written, so every
//     record the controller may have written has a row; a record is deleted at the DNS host
//     before its row says removed. So it removes exactly its own records;
//   - before a host's first write, the zone's servers are asked what the name holds. A name
//     that holds anything (beyond the zone's wildcard) is left alone: R0213 opens on the route,
//     or R0703 on the gateway, and nothing is written;
//   - a record whose host is no longer wanted (the route is deleted or moved to another host,
//     the half is set to none, the domain is deleted) is removed; one whose address changed
//     has its old value removed and the new one written;
//   - every kept record is checked at the zone's servers every two minutes and written again
//     if it is gone.
//
// The credential stays in the control plane, as the certificates half's does.

var recordsP = authz.Principal{Controller: admission.Records}

// recordsVerify is how often a kept record is checked at the zone's servers.
const recordsVerify = 2 * time.Minute

// recordsCache is the last pass's reading of the store, with the watch's change count when it
// was read.
type recordsCache struct {
	work []recordsWork
	gen  uint64
	ok   bool
}

type recordsState struct {
	checked  string // the DNS set-up whose self-check last passed
	next     time.Time
	failures int
	verified time.Time
	removing string // the domain's remove_records as last acted on
}

// wantRecord is one host the records half should hold.
type wantRecord struct {
	host    string
	ip      netip.Addr
	forWhat string
	on      store.Object // the route or gateway a foreign record's diagnosis opens on
	onKind  kinds.KindRev
	code    string // R0213 on a route, R0703 on a gateway
}

type recordsWork struct {
	dom  store.Object
	on   bool // the half is declared and the domain live
	want map[string]wantRecord
	rows map[string]store.Object // by host, live rows
	diag store.Object
	open bool
	// foreignOpen are the targets with an open R0213 or R0703, by host.
	foreignOpen map[string]store.Object
	// under says whether a host's record is this domain's to keep: the deepest live domain
	// that covers it.
	under func(host string) bool
	// remove are the domain's remove_records: "HOST TYPE VALUE", lower case, each a record
	// this cluster wrote that a person asked to remove.
	remove []string
	// orphanDiag is the open R0411, when orphanOpen.
	orphanDiag store.Object
	orphanOpen bool
}

func (c *Controllers) runRecords(ctx context.Context) {
	o := c.o.Certs
	if o.Secrets == nil {
		return
	}
	every := o.Every
	if every == 0 {
		every = 2 * time.Second
	}
	backoff, cap := o.Backoff, o.BackoffCap
	if backoff == 0 {
		backoff = time.Minute
	}
	if cap == 0 {
		cap = time.Hour
	}
	st := map[ident.ID]*recordsState{}
	cache := &recordsCache{}
	for {
		t0, q0 := time.Now(), dnswrite.Queries()
		if err := c.recordsPass(ctx, o, st, cache, backoff, cap); err != nil && ctx.Err() == nil {
			c.o.Logf("controller:records: %v", err)
		}
		if d, q := time.Since(t0), dnswrite.Queries()-q0; q > 0 || d > time.Second || passTimes() {
			c.o.Logf("controller:records: a pass took %d ms and sent %d DNS queries", d.Milliseconds(), q)
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(every):
		}
	}
}

func (c *Controllers) recordsWork(v store.View) ([]recordsWork, error) {
	k := c.k
	doms, err := store.ListAll(v, k.Root, k.Domain.Kind)
	if err != nil {
		return nil, err
	}
	var live []string
	for _, d := range doms {
		if d.State == store.Live {
			live = append(live, view.FStr(k.Domain, d, kinds.DomainName))
		}
	}
	gws, err := store.ListAll(v, k.Root, k.Gateway.Kind)
	if err != nil {
		return nil, err
	}
	addr := map[string]netip.Addr{}
	for _, g := range gws {
		if g.State != store.Live {
			continue
		}
		if ip, err := netip.ParseAddr(view.FStr(k.Gateway, g, kinds.GatewayAddress)); err == nil {
			addr[g.Name] = ip
		}
	}
	routes, err := view.Routes(v, k)
	if err != nil {
		return nil, err
	}
	var out []recordsWork
	for _, d := range doms {
		w := recordsWork{dom: d, want: map[string]wantRecord{}, rows: map[string]store.Object{}, foreignOpen: map[string]store.Object{}}
		name := view.FStr(k.Domain, d, kinds.DomainName)
		w.on = d.State == store.Live && view.FStr(k.Domain, d, kinds.DomainRecords) == "dns"
		recs, err := v.ByIndex(k.DNSRecord.Kind, kinds.StrValue(d.ID.String()))
		if err != nil {
			return nil, err
		}
		for _, r := range recs {
			if r.State == store.Live {
				w.rows[view.Str(k.DNSRecord, r, "host")] = r
			}
		}
		under := func(host string) bool {
			dom, _ := derive.CertificateFor(host, live)
			return dom == name
		}
		w.under = under
		for _, r := range routes {
			host := view.FStr(k.Route, r.Route, kinds.RouteHost)
			if !under(host) {
				continue
			}
			if host == name && strings.Contains(r.Path, "/") {
				continue // a domain's apex is written only for a route in the root tenant (R0214)
			}
			if dg, open, err := view.OpenDiagnosisOf(v, k, r.Route.ID, "R0213"); err != nil {
				return nil, err
			} else if open {
				w.foreignOpen[host] = dg
			}
			ip, ok := addr[r.Gateway]
			if w.on && r.Route.State == store.Live && ok {
				w.want[host] = wantRecord{host: host, ip: ip, forWhat: "route " + r.Path, on: r.Route, onKind: k.Route, code: "R0213"}
			}
		}
		for _, g := range gws {
			host := view.FStr(k.Gateway, g, kinds.GatewaySignInHost)
			if host == "" || !under(host) {
				continue
			}
			if dg, open, err := view.OpenDiagnosisOf(v, k, g.ID, "R0703"); err != nil {
				return nil, err
			} else if open {
				w.foreignOpen[host] = dg
			}
			ip, ok := addr[g.Name]
			if w.on && g.State == store.Live && ok {
				w.want[host] = wantRecord{host: host, ip: ip, forWhat: "gateway " + g.Name + " sign-in", on: g, onKind: k.Gateway, code: "R0703"}
			}
		}
		if w.diag, w.open, err = view.OpenDiagnosisOf(v, k, d.ID, "R0410"); err != nil {
			return nil, err
		}
		if w.orphanDiag, w.orphanOpen, err = view.OpenDiagnosisOf(v, k, d.ID, "R0411"); err != nil {
			return nil, err
		}
		view.FJSON(k.Domain, d, kinds.DomainRemoveRecords, &w.remove)
		for i, r := range w.remove {
			w.remove[i] = strings.ToLower(strings.Join(strings.Fields(r), " "))
		}
		kept := false
		for _, r := range w.rows {
			kept = kept || view.Str(k.DNSRecord, r, "status") == "kept"
		}
		if w.on || kept || w.open || w.orphanOpen || len(w.foreignOpen) > 0 {
			out = append(out, w)
		}
	}
	return out, nil
}

func (c *Controllers) recordsPass(ctx context.Context, o CertOptions, st map[ident.ID]*recordsState, cache *recordsCache, backoff, cap time.Duration) error {
	// What the records half wants changes only with the store: while the watch has seen no
	// change of a kind it reads, and this controller decided nothing, the last pass's reading
	// stands and nothing is read. Only the per-domain timers (the two-minute check, a
	// backoff) are looked at, and they cost nothing that grows with tenants.
	gen := c.recordsChanges.Load()
	work := cache.work
	if !cache.ok || gen != cache.gen || c.recordsDirty.Swap(false) {
		v, err := c.o.Store.Read(ctx, c.o.Budget)
		if err != nil {
			cache.ok = false // nothing was read, so the next pass is due whatever the watch shows
			return err
		}
		work, err = c.recordsWork(v)
		v.Close()
		if err != nil {
			cache.ok = false
			return err
		}
		cache.work, cache.gen, cache.ok = work, gen, true
	}
	now := time.Now()
	for _, w := range work {
		s := st[w.dom.ID]
		if s == nil {
			s = &recordsState{}
			st[w.dom.ID] = s
		}
		c.endForeign(ctx, w)
		if !c.recordsNeedWriter(w, now, s) {
			continue
		}
		if now.Before(s.next) {
			continue
		}
		if c.held("records") {
			continue // a restored control plane writes nothing outside the machine until lifted
		}
		if err := c.recordsDomain(ctx, o, w, s, now); err != nil {
			s.failures++
			wait := backoff
			for i := 1; i < s.failures && wait < cap; i++ {
				wait *= 2
			}
			s.next = now.Add(min(wait, cap))
			c.o.Logf("controller:records: domain %s: %v; next attempt in %s", w.dom.Name, err, min(wait, cap))
			continue
		}
		s.failures, s.next = 0, time.Time{}
	}
	return nil
}

// recordsNeedWriter says whether the domain needs a DNS write or check now.
func (c *Controllers) recordsNeedWriter(w recordsWork, now time.Time, s *recordsState) bool {
	k := c.k
	if w.on && s.checked != c.recordsSetup(w.dom) {
		return true
	}
	if now.Sub(s.verified) >= recordsVerify || strings.Join(w.remove, ",") != s.removing {
		return true
	}
	for host, r := range w.rows {
		kept := view.Str(k.DNSRecord, r, "status") == "kept"
		want, ok := w.want[host]
		if kept && (!ok || view.Str(k.DNSRecord, r, "value") != want.ip.String()) {
			return true
		}
	}
	for host := range w.want {
		r, ok := w.rows[host]
		if (!ok || view.Str(k.DNSRecord, r, "status") != "kept") && w.foreignOpen[host].ID.IsZero() {
			return true
		}
	}
	return false
}

// recordsMethod is the DNS method and credential of the domain's records half.
func (c *Controllers) recordsMethod(ctx context.Context, o CertOptions, dom store.Object) (dnswrite.Method, string, error) {
	dkr := c.k.Domain
	name, cred := c.recordsHalf(dom)
	m := dnswrite.Method{Name: name, Server: view.FStr(dkr, dom, kinds.DomainServer), KeyName: view.FStr(dkr, dom, kinds.DomainKeyName),
		Zone: view.FStr(dkr, dom, kinds.DomainZone)}
	n := view.DomainSecretVersions(dkr, dom)[cred]
	if n == 0 {
		return m, name, fmt.Errorf("its records credential, secret %s: no version is recorded for the domain; set it: nextgen secret set %s --tenant root", cred, cred)
	}
	b, err := o.Secrets.ReadVersion(ctx, "root", cred, n)
	if err != nil {
		return m, name, fmt.Errorf("its records credential, secret %s: %w", cred, err)
	}
	m.Secret = string(b)
	return m, name, nil
}

func (c *Controllers) recordsHalf(dom store.Object) (method, cred string) {
	dkr := c.k.Domain
	method = view.FStr(dkr, dom, kinds.DomainRecordsDNS)
	if method == "" {
		method = view.FStr(dkr, dom, kinds.DomainDNS)
	}
	cred = view.FStr(dkr, dom, kinds.DomainRecordsCredential)
	if cred == "" {
		cred = view.FStr(dkr, dom, kinds.DomainCredential)
	}
	return method, cred
}

// recordsSetup is what the records half's self-check depends on.
func (c *Controllers) recordsSetup(dom store.Object) string {
	dkr := c.k.Domain
	method, cred := c.recordsHalf(dom)
	return strings.Join([]string{method, view.FStr(dkr, dom, kinds.DomainServer), view.FStr(dkr, dom, kinds.DomainKeyName),
		view.FStr(dkr, dom, kinds.DomainZone), cred, strconv.FormatInt(view.DomainSecretVersions(dkr, dom)[cred], 10)}, "\x00")
}

// recordsDomain does one domain's DNS work: the self-check when due, removals, changes,
// first writes and the periodic check.
func (c *Controllers) recordsDomain(ctx context.Context, o CertOptions, w recordsWork, s *recordsState, now time.Time) error {
	k := c.k
	domain := view.FStr(k.Domain, w.dom, kinds.DomainName)
	m, mname, err := c.recordsMethod(ctx, o, w.dom)
	var dw *dnswrite.Writer
	if err == nil {
		dw, err = dnswrite.New(m, domain)
	}
	if err != nil {
		if w.on {
			c.openRecordsDiagnosis(ctx, w, map[string]string{"domain": domain, "method": mname, "error": err.Error()})
		}
		return err
	}
	dw.Authority = o.DNSAuthority
	if setup := c.recordsSetup(w.dom); w.on && s.checked != setup {
		cctx, cancel := context.WithTimeout(ctx, 20*time.Second)
		err := dw.SelfCheckAddress(cctx)
		cancel()
		if err != nil {
			c.openRecordsDiagnosis(ctx, w, map[string]string{"domain": domain, "method": mname, "error": err.Error()})
			return fmt.Errorf("self-check: %w", err)
		}
		c.o.Logf("controller:records: domain %s: the records half's DNS self-check through %s passed", w.dom.Name, mname)
		s.checked = setup
		if w.open {
			c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
				Reason: fmt.Sprintf("domain %s: the records half's self-check through %s passed; R0410 ends", w.dom.Name, mname),
				Rows:   []admission.DecisionRow{endRow(w.diag, "ready")}})
		}
	}
	verify := now.Sub(s.verified) >= recordsVerify
	// Every decision below is taken from the zone's own records, listed once: never from
	// what a resolver answers, which a wildcard can fill in.
	l, err := dw.List(ctx)
	if err != nil {
		return err
	}
	z := zoneNow{l: l, zone: dw.Zone, cluster: c.k.Root.String(), mac: c.ownMAC()}
	var errs []string
	hosts := make([]string, 0, len(w.rows))
	for h := range w.rows {
		hosts = append(hosts, h)
	}
	slices.Sort(hosts)
	// Removals, moves and the periodic check of kept records.
	for _, host := range hosts {
		r := w.rows[host]
		if view.Str(k.DNSRecord, r, "status") != "kept" {
			continue
		}
		old, err := netip.ParseAddr(view.Str(k.DNSRecord, r, "value"))
		if err != nil {
			continue
		}
		want, ok := w.want[host]
		addrs, others, own, ownOthers, earlier := z.at(host, old)
		// What the name holds beyond the cluster's own record: anything but the old value
		// at the name, and anything but the cluster's ownership record, or an earlier store's
		// for the old value, at its companion.
		extra := append(slices.DeleteFunc(slices.Clone(addrs), func(a string) bool { return a == old.String() }), others...)
		extra = append(extra, prefixed(dnswrite.OwnerName(host)+": ", ownOthers)...)
		gone := earlierValues(earlier, old.String()) // an earlier store's records for the old value
		switch {
		case !ok:
			if err := c.removeRecord(ctx, dw, w, r, old, append(slices.Clone(own), gone...)); err != nil {
				errs = append(errs, err.Error())
			}
		case len(extra) > 0:
			// Someone changed the name by hand: never written over. The owner chooses: delete
			// their record (the cluster's is then written again), or the route.
			if w.foreignOpen[host].ID.IsZero() {
				c.o.Logf("controller:records: %s holds %s beside or in place of the cluster's %s %s; left alone", host, strings.Join(extra, ", "), dnswrite.AddrType(old), old)
				c.openForeign(ctx, want, map[string]string{"host": host, "holds": strings.Join(holdsAll(addrs, others, ownOthers, host), ", "),
					"want": dnswrite.AddrType(want.ip) + " " + want.ip.String(), "domain": w.dom.Name})
			}
		case want.ip != old:
			if err := c.moveRecord(ctx, dw, w, r, old, want, append(slices.Clone(own), gone...)); err != nil {
				errs = append(errs, err.Error())
			}
		case verify || !w.foreignOpen[host].ID.IsZero() || len(gone) > 0:
			if !slices.Contains(own, c.ownerValue(host, old)) {
				if err := dw.AddOwner(ctx, host, c.ownerValue(host, old)); err != nil {
					errs = append(errs, err.Error())
					continue
				}
			}
			if !slices.Contains(addrs, old.String()) {
				c.o.Logf("controller:records: %s %s is gone from the zone and the name holds nothing else; writing it again", dnswrite.AddrType(old), host)
				if err := dw.AddAddress(ctx, host, old); err != nil {
					errs = append(errs, err.Error())
					continue
				}
			}
			// An earlier store's ownership record left beside this store's (a pass that
			// stopped between the two writes): it goes once this store's is there.
			if len(gone) > 0 {
				if err := dw.RemoveOwned(ctx, host, netip.Addr{}, gone); err != nil {
					errs = append(errs, err.Error())
					continue
				}
				c.o.Logf("controller:records: %s: the earlier store's ownership record (cluster %s) removed; this store's names the address", host, earlierClusters(earlier))
			}
			c.endForeignAt(ctx, w, want)
		}
	}
	// First writes, and a record found in the zone with this cluster's ownership record.
	wanted := make([]string, 0, len(w.want))
	for h := range w.want {
		wanted = append(wanted, h)
	}
	slices.Sort(wanted)
	for _, host := range wanted {
		want := w.want[host]
		r, has := w.rows[host]
		if has && view.Str(k.DNSRecord, r, "status") == "kept" {
			continue
		}
		if dg := w.foreignOpen[host]; !dg.ID.IsZero() && !verify {
			continue // a foreign name is looked at again at the next periodic check
		}
		if err := c.writeRecord(ctx, dw, w, want, r, has, z); err != nil {
			errs = append(errs, err.Error())
		}
	}
	// A record whose ownership record names this cluster, at a host no route or sign-in host in
	// the store wants and no row keeps. This store may be restored from before its route was
	// made, or another control plane restored from the same backup may serve it: so it is
	// never removed on its own. R0411 lists each; a person removes one by naming it in the
	// domain's remove_records, whose plan lists it. A value the owner put there is never one.
	// An earlier store's record under the same root key that verifies is the cluster's own too
	// (plans/recoverable.md, A4), and is listed the same way.
	var orphans []string
	ohosts := l.OwnedHosts(z.cluster)
	for _, h := range l.EarlierHosts(z.mac, z.cluster, z.zone) {
		if !slices.Contains(ohosts, h) {
			ohosts = append(ohosts, h)
		}
	}
	slices.Sort(ohosts)
	for _, host := range ohosts {
		if _, wanted := w.want[host]; wanted || !w.under(host) {
			continue
		}
		if r, has := w.rows[host]; has && view.Str(k.DNSRecord, r, "status") == "kept" {
			continue
		}
		addrs, _, own, _, earlier := z.at(host)
		owned := dnswrite.OwnedAddrs(z.mac, z.cluster, host, addrs, own)
		for _, e := range earlier {
			if !slices.Contains(owned, e.Addr) {
				owned = append(owned, e.Addr)
			}
		}
		slices.Sort(owned)
		for _, a := range owned {
			ip, _ := netip.ParseAddr(a)
			e := host + " " + strings.ToLower(dnswrite.AddrType(ip)) + " " + a
			if !w.on || !slices.Contains(w.remove, e) {
				orphans = append(orphans, host+" "+dnswrite.AddrType(ip)+" "+a)
				continue
			}
			if err := c.removeOrphan(ctx, dw, w, host, ip, earlierValues(earlier, a)); err != nil {
				errs = append(errs, err.Error())
			}
		}
	}
	c.reportOrphans(ctx, w, orphans)
	s.removing = strings.Join(w.remove, ",")
	if verify {
		s.verified = now
	}
	if len(errs) > 0 {
		return fmt.Errorf("%s", strings.Join(errs, "; "))
	}
	return nil
}

// zoneNow is the zone as listed at the start of a domain's pass.
type zoneNow struct {
	l       dnswrite.Listing
	zone    string
	cluster string
	mac     dnswrite.MAC
}

// at is what the zone holds at host (address values, every other record) and at its
// companion name (this cluster's ownership records, an earlier store's that verify, anything
// else). An earlier store's record is one whose token verifies for an address at the name or
// for one of also (plans/recoverable.md, A4); it is in earlier, not in ownOthers.
func (z zoneNow) at(host string, also ...netip.Addr) (addrs, others, own, ownOthers []string, earlier []dnswrite.Earlier) {
	addrs, others = z.l.Holds(host, z.zone)
	own, ownOthers = z.l.Owner(host, z.cluster)
	cand := slices.Clone(addrs)
	for _, ip := range also {
		if ip.IsValid() && !slices.Contains(cand, ip.String()) {
			cand = append(cand, ip.String())
		}
	}
	earlier = z.l.EarlierOwners(z.mac, host, z.cluster, cand)
	ownOthers = slices.DeleteFunc(ownOthers, func(x string) bool {
		v, ok := strings.CutPrefix(x, "TXT ")
		return ok && slices.ContainsFunc(earlier, func(e dnswrite.Earlier) bool { return e.Value == strings.Trim(v, `"`) })
	})
	return
}

// earlierValues are the values of the earlier store's records in earlier for the address a,
// or for every address when a is "".
func earlierValues(earlier []dnswrite.Earlier, a string) []string {
	var out []string
	for _, e := range earlier {
		if a == "" || e.Addr == a {
			out = append(out, e.Value)
		}
	}
	return out
}

// earlierClusters names the clusters of earlier, for a reason.
func earlierClusters(earlier []dnswrite.Earlier) string {
	var cs []string
	for _, e := range earlier {
		if !slices.Contains(cs, e.Cluster) {
			cs = append(cs, e.Cluster)
		}
	}
	return strings.Join(cs, ", ")
}

func prefixed(p string, xs []string) []string {
	out := make([]string, 0, len(xs))
	for _, x := range xs {
		out = append(out, p+x)
	}
	return out
}

// holdsAll says what a name holds, for a diagnosis.
func holdsAll(addrs, others, ownOthers []string, host string) []string {
	var out []string
	for _, a := range addrs {
		ip, _ := netip.ParseAddr(a)
		out = append(out, dnswrite.AddrType(ip)+" "+a)
	}
	out = append(out, others...)
	return append(out, prefixed(dnswrite.OwnerName(host)+": ", ownOthers)...)
}

// ownerValue is the ownership record's value for the address ip at host. The cluster is named
// by the root tenant's identifier, which the seed writes once and a restore brings back; the
// rest is a token derived from the cluster, the host and the address, which names no tenant,
// route or gateway.
func (c *Controllers) ownerValue(host string, ip netip.Addr) string {
	return dnswrite.OwnerValue(c.ownMAC(), c.k.Root.String(), host, ip)
}

// ownershipKeyed is the secrets service's ownership MAC: HMAC-SHA-256 under a key it derives
// from the root key with its own label. The controller never holds either key.
type ownershipKeyed interface{ OwnershipMAC([]byte) []byte }

// ownMAC keys ownership tokens. Without a secrets service that offers it, nothing is the
// cluster's own and every write is refused, as no token can be made.
func (c *Controllers) ownMAC() dnswrite.MAC {
	if m, ok := c.o.Certs.Secrets.(ownershipKeyed); ok {
		return m.OwnershipMAC
	}
	return func([]byte) []byte { panic("records: the secrets service keys no ownership tokens") }
}

// removeOrphan removes, at a host nothing in the store wants, an address this cluster's
// ownership record vouches for and that a person named in the domain's remove_records, with
// its ownership record and an earlier store's records for it (earlier), and says so in a
// decision on the domain.
func (c *Controllers) removeOrphan(ctx context.Context, dw *dnswrite.Writer, w recordsWork, host string, ip netip.Addr, earlier []string) error {
	if err := dw.RemoveOwned(ctx, host, ip, append([]string{c.ownerValue(host, ip)}, earlier...)); err != nil {
		return err
	}
	what := dnswrite.AddrType(ip) + " " + ip.String()
	c.o.Logf("controller:records: %s: removed %s and its ownership record, as the domain's remove_records asks", host, what)
	return c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
		Reason: fmt.Sprintf("%s: %s and its ownership record removed from zone %s, as the domain's remove_records asks: this cluster wrote it and no route or sign-in host in the store wants it",
			host, what, dw.Zone), Rows: []admission.DecisionRow{c.orphanRow(w, host, ip.String(), dw.Zone)}})
}

// reportOrphans keeps R0411 on the domain listing the records this cluster wrote that nothing
// in the store wants: opened when there are some, ended when there are none, and ended to be
// opened again at the next pass when the list changes.
func (c *Controllers) reportOrphans(ctx context.Context, w recordsWork, orphans []string) {
	list := strings.Join(orphans, ", ")
	if w.orphanOpen {
		var f map[string]string
		view.JSON(c.k.Diagnosis, w.orphanDiag, "facts", &f)
		if f["records"] == list {
			return
		}
		why := "the records it listed are gone or wanted again"
		if list != "" {
			why = "the list changed; it opens again with the new list"
		}
		c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
			Reason: fmt.Sprintf("domain %s: R0411 ends: %s", w.dom.Name, why), Rows: []admission.DecisionRow{endRow(w.orphanDiag, "ready")}})
		return
	}
	if list == "" {
		return
	}
	facts := map[string]string{"domain": w.dom.Name, "records": list}
	ins := admission.DecisionRow{Op: "insert", Kind: "diagnosis", Name: w.dom.Name, Fields: map[string]json.RawMessage{
		"target": raw(w.dom.ID.String()), "target_rev": raw(w.dom.Rev.String()), "code": raw("R0411"), "state": raw("open"), "facts": raw(facts)}}
	line := "R0411"
	if decl, ok := c.k.Domain.Diagnosis("R0411"); ok {
		line = diag.Render(decl, facts).Line()
	}
	c.o.Logf("controller:records: domain %s: %s", w.dom.Name, line)
	c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID, Reason: "opens " + line,
		Rows: []admission.DecisionRow{ins}})
}

// orphanRow records a removed orphan as a dns_record row with status removed, so the store
// holds what was done at that host.
func (c *Controllers) orphanRow(w recordsWork, host, a, zone string) admission.DecisionRow {
	ip, _ := netip.ParseAddr(a)
	f := c.recordFields(w, wantRecord{host: host, ip: ip, forWhat: "nothing in the store (found by its ownership record)"}, zone)
	f["status"] = raw("removed")
	if r, has := w.rows[host]; has {
		return admission.DecisionRow{Op: "update", Kind: "dns_record", ID: r.ID, Prev: r.Rev, Fields: f}
	}
	return admission.DecisionRow{Op: "insert", Kind: "dns_record", Name: host, Fields: f}
}

func (c *Controllers) recordFields(w recordsWork, want wantRecord, zone string) map[string]json.RawMessage {
	return map[string]json.RawMessage{"host": raw(want.host), "type": raw(dnswrite.AddrType(want.ip)), "value": raw(want.ip.String()),
		"ttl": raw(int(dnswrite.RecordTTL / time.Second)), "zone": raw(zone), "for": raw(want.forWhat), "status": raw("kept")}
}

// writeRecord writes a host's first record, from what the zone lists at the name:
//   - nothing at the name or its companion: the row is decided, then the ownership record and
//     the address written together;
//   - this cluster's ownership record, and at the name nothing or exactly the wanted value:
//     the record is the cluster's own (a store restored from before it was written); the row
//     is decided and what is missing written;
//   - an earlier store's ownership record whose token verifies under this store's key for the
//     name and its address (plans/recoverable.md, A4): the record is the cluster's own too; the
//     row is decided, this store's ownership record is written, and then the earlier one is
//     removed;
//   - anything else, of any type, at the name or its companion: foreign, left alone, and
//     R0213 (a route) or R0703 (a sign-in host) opens. An ownership record that names another
//     cluster and does not verify is foreign.
func (c *Controllers) writeRecord(ctx context.Context, dw *dnswrite.Writer, w recordsWork, want wantRecord, prev store.Object, has bool, z zoneNow) error {
	domain := view.FStr(c.k.Domain, w.dom, kinds.DomainName)
	addrs, others, own, ownOthers, earlier := z.at(want.host, want.ip)
	wantS := dnswrite.AddrType(want.ip) + " " + want.ip.String()
	owned := dnswrite.OwnedAddrs(z.mac, z.cluster, want.host, addrs, own)
	for _, e := range earlier {
		if slices.Contains(addrs, e.Addr) && !slices.Contains(owned, e.Addr) {
			owned = append(owned, e.Addr)
		}
	}
	slices.Sort(owned)
	foreign := len(others) > 0 || len(ownOthers) > 0 || len(owned) < len(addrs)
	if foreign {
		if w.foreignOpen[want.host].ID.IsZero() {
			h := strings.Join(holdsAll(addrs, others, ownOthers, want.host), ", ")
			c.o.Logf("controller:records: %s already holds %s, a record the cluster did not write; left alone", want.host, h)
			c.openForeign(ctx, want, map[string]string{"host": want.host, "holds": h, "want": wantS, "domain": w.dom.Name})
		}
		return nil
	}
	// A value this cluster wrote, found at the name: taken back as it is. When it is not the
	// value now wanted (the gateway moved while the store did not know of the record), the
	// next pass moves it, make before break.
	took := want
	if len(owned) > 0 && !slices.Contains(owned, want.ip.String()) {
		took.ip, _ = netip.ParseAddr(owned[0])
	}
	fields := c.recordFields(w, took, dw.Zone)
	row := admission.DecisionRow{Op: "insert", Kind: "dns_record", Name: want.host, Fields: fields}
	if has {
		row = admission.DecisionRow{Op: "update", Kind: "dns_record", ID: prev.ID, Prev: prev.Rev, Fields: fields}
	}
	reason := fmt.Sprintf("%s %s -> %s, TTL %d s, in zone %s, for %s", dnswrite.AddrType(took.ip), want.host, took.ip,
		int(dnswrite.RecordTTL/time.Second), dw.Zone, want.forWhat)
	rewrite := earlierValues(earlier, took.ip.String())
	switch {
	case len(owned) > 0 && len(rewrite) > 0:
		reason += fmt.Sprintf("; the zone holds an ownership record for it written by an earlier store under the same root key (cluster %s), whose token verifies for this name and address, so it is the cluster's own: taken back, and its ownership record written again to name this store",
			earlierClusters(earlier))
	case len(owned) > 0:
		reason += "; the zone holds this cluster's ownership record for it, so it is the cluster's own and taken back"
	}
	if err := c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
		Reason: reason, Rows: []admission.DecisionRow{row}}); err != nil {
		return err
	}
	if len(owned) == 0 {
		// Nothing at the name: an ownership record left with no address (a crash between
		// two updates, here or in an earlier store) goes, and the pair is written together.
		if dangling := append(slices.Clone(own), earlierValues(earlier, "")...); len(dangling) > 0 {
			if err := dw.RemoveOwned(ctx, want.host, netip.Addr{}, dangling); err != nil {
				return err
			}
		}
		if err := dw.AddOwned(ctx, want.host, want.ip, c.ownerValue(want.host, want.ip)); err != nil {
			return err
		}
	} else if len(rewrite) > 0 {
		// An earlier store's: this store's ownership record is written first, then the
		// earlier one removed, so the name is never without one.
		if nv := c.ownerValue(want.host, took.ip); !slices.Contains(own, nv) {
			if err := dw.AddOwner(ctx, want.host, nv); err != nil {
				return err
			}
		}
		if err := dw.RemoveOwned(ctx, want.host, netip.Addr{}, rewrite); err != nil {
			return err
		}
		c.o.Logf("controller:records: %s: the ownership record of the earlier store (cluster %s) was written again to name this store", want.host, earlierClusters(earlier))
	}
	wctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := dw.WaitAddress(wctx, want.host, took.ip, true); err != nil {
		return err
	}
	c.o.Logf("controller:records: domain %s: %s %s -> %s is answered by the zone's servers", domain, dnswrite.AddrType(took.ip), want.host, took.ip)
	c.endForeignAt(ctx, w, want)
	return nil
}

// endForeignAt ends the open R0213 or R0703 at a wanted host whose record is now the cluster's.
func (c *Controllers) endForeignAt(ctx context.Context, w recordsWork, want wantRecord) {
	if dg := w.foreignOpen[want.host]; !dg.ID.IsZero() {
		c.recordsDecide(ctx, admission.Decision{Tenant: want.on.Tenant, RequestID: ident.New(), Target: want.on.ID,
			Reason: fmt.Sprintf("%s: the name holds nothing the cluster did not write, and the cluster's record is there; %s ends", want.host, want.code),
			Rows:   []admission.DecisionRow{endRow(dg, "ready")}})
	}
}

// removeRecord deletes the cluster's address value and its ownership records at the DNS host,
// then marks the row removed. Anything else at either name stays.
func (c *Controllers) removeRecord(ctx context.Context, dw *dnswrite.Writer, w recordsWork, r store.Object, old netip.Addr, own []string) error {
	k := c.k
	host := view.Str(k.DNSRecord, r, "host")
	if err := dw.RemoveOwned(ctx, host, old, own); err != nil {
		return err
	}
	why := "the route or sign-in host is gone, or moved to another host"
	switch {
	case w.dom.State != store.Live:
		why = "the domain is deleted"
	case !w.on:
		why = "the domain's records half is set to none"
	}
	return c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
		Reason: fmt.Sprintf("%s %s -> %s removed from zone %s, with its ownership record (%s)", view.Str(k.DNSRecord, r, "type"), host, old,
			view.Str(k.DNSRecord, r, "zone"), why),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "dns_record", ID: r.ID, Prev: r.Rev, Fields: map[string]json.RawMessage{"status": raw("removed")}}}})
}

// moveRecord changes a kept record's address, make before break: the new value is written and
// waited for, then the old one removed, then the row names the new one. The name answers at
// every moment, for a few seconds with both values. A crash before the row is updated leaves
// the row on the old value; the next pass finds it differs from what is wanted and repeats
// the steps, each of which is then a no-op. rfc2136 could replace the value in one update
// message; libdns's SetRecords replaces the whole set at the name, which would also remove a
// value the owner added there, so it is not used. It is called only when the name holds
// nothing but the cluster's own record.
func (c *Controllers) moveRecord(ctx context.Context, dw *dnswrite.Writer, w recordsWork, r store.Object, old netip.Addr, want wantRecord, own []string) error {
	nv := c.ownerValue(want.host, want.ip)
	if err := dw.AddOwned(ctx, want.host, want.ip, nv); err != nil {
		return err
	}
	wctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	err := dw.WaitAddress(wctx, want.host, want.ip, true)
	cancel()
	if err != nil {
		return err
	}
	if err := dw.RemoveOwned(ctx, want.host, old, slices.DeleteFunc(slices.Clone(own), func(o string) bool { return o == nv })); err != nil {
		return err
	}
	return c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
		Reason: fmt.Sprintf("%s %s now points at %s, not %s (its gateway's address changed; the new value was written before the old was removed)",
			dnswrite.AddrType(want.ip), want.host, want.ip, old),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "dns_record", ID: r.ID, Prev: r.Rev, Fields: c.recordFields(w, want, dw.Zone)}}})
}

// endForeign ends an open R0213 or R0703 whose route or gateway is deleted, or whose domain's
// records half is no longer declared.
func (c *Controllers) endForeign(ctx context.Context, w recordsWork) {
	for host, dg := range w.foreignOpen {
		if _, wanted := w.want[host]; wanted {
			continue
		}
		reason := "retired"
		if w.on {
			reason = "ready"
		}
		target, err := c.objectByID(ctx, dg)
		if err != nil {
			continue
		}
		if target.State == store.Live {
			reason = "ready"
		}
		c.recordsDecide(ctx, admission.Decision{Tenant: target.Tenant, RequestID: ident.New(), Target: target.ID,
			Reason: fmt.Sprintf("%s: no record is wanted there any more; %s ends", host, view.Str(c.k.Diagnosis, dg, "code")),
			Rows:   []admission.DecisionRow{endRow(dg, reason)}})
	}
}

func (c *Controllers) objectByID(ctx context.Context, dg store.Object) (store.Object, error) {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return store.Object{}, err
	}
	defer v.Close()
	id, err := ident.Parse(view.Str(c.k.Diagnosis, dg, "target"))
	if err != nil {
		return store.Object{}, err
	}
	return v.ObjectByID(id)
}

func endRow(dg store.Object, reason string) admission.DecisionRow {
	return admission.DecisionRow{Op: "update", Kind: "diagnosis", ID: dg.ID, Prev: dg.Rev, Fields: map[string]json.RawMessage{
		"state": raw("ended"), "end_reason": raw(reason)}}
}

// openForeign opens a foreign record's diagnosis on the route or gateway, unless that object
// already has an open diagnosis of any code: one open diagnosis per object, and another
// controller's is left as it is.
func (c *Controllers) openForeign(ctx context.Context, want wantRecord, facts map[string]string) {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return
	}
	_, open, err := view.OpenDiagnosis(v, c.k, want.on.ID)
	v.Close()
	if err != nil || open {
		return
	}
	o := want.on
	ins := admission.DecisionRow{Op: "insert", Kind: "diagnosis", Name: o.Name, Fields: map[string]json.RawMessage{
		"target": raw(o.ID.String()), "target_rev": raw(o.Rev.String()), "code": raw(want.code), "state": raw("open"), "facts": raw(facts)}}
	line := want.code
	if decl, ok := want.onKind.Diagnosis(want.code); ok {
		line = diag.Render(decl, facts).Line()
	}
	c.recordsDecide(ctx, admission.Decision{Tenant: o.Tenant, RequestID: ident.New(), Target: o.ID, Reason: "opens " + line,
		Rows: []admission.DecisionRow{ins}})
}

// openRecordsDiagnosis opens R0410 on the domain; the same code open already writes nothing.
func (c *Controllers) openRecordsDiagnosis(ctx context.Context, w recordsWork, facts map[string]string) {
	if w.open {
		return
	}
	ins := admission.DecisionRow{Op: "insert", Kind: "diagnosis", Name: w.dom.Name, Fields: map[string]json.RawMessage{
		"target": raw(w.dom.ID.String()), "target_rev": raw(w.dom.Rev.String()), "code": raw("R0410"), "state": raw("open"), "facts": raw(facts)}}
	line := "R0410"
	if decl, ok := c.k.Domain.Diagnosis("R0410"); ok {
		line = diag.Render(decl, facts).Line()
	}
	c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID, Reason: "opens " + line,
		Rows: []admission.DecisionRow{ins}})
}

func (c *Controllers) recordsDecide(ctx context.Context, d admission.Decision) error {
	c.recordsDirty.Store(true) // the next pass reads the store again, whatever the watch has seen
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	return c.decide(ctx, v, recordsP, d)
}

// heldSaid records, per controller, that the hold was logged, so it is logged once.
var heldSaid sync.Map

// held says whether this control plane holds its outward writes (restore.Held): a restored
// store, until a person runs nextgen restore live. While held the caller does nothing outside
// the machine and changes nothing in the store about it: no failure counted, no backoff
// grown. The hold is logged once per controller; the views show it from the same sentence.
func (c *Controllers) held(controller string) bool {
	h, why := restore.Held()
	if !h {
		heldSaid.Delete(controller)
		return false
	}
	if _, said := heldSaid.LoadOrStore(controller, true); !said {
		c.o.Logf("controller:%s: %s", controller, why)
	}
	return true
}
