package controllers

import (
	"context"
	"encoding/json"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/dnswrite"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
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

type recordsState struct {
	checked  string // the DNS set-up whose self-check last passed
	next     time.Time
	failures int
	verified time.Time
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
	for {
		if err := c.recordsPass(ctx, o, st, backoff, cap); err != nil && ctx.Err() == nil {
			c.o.Logf("controller:records: %v", err)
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
	doms, err := v.List(k.Root, k.Domain.Kind, "", 0)
	if err != nil {
		return nil, err
	}
	var live []string
	for _, d := range doms {
		if d.State == store.Live {
			live = append(live, view.FStr(k.Domain, d, kinds.DomainName))
		}
	}
	gws, err := v.List(k.Root, k.Gateway.Kind, "", 0)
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
		for _, r := range routes {
			host := view.FStr(k.Route, r.Route, kinds.RouteHost)
			if !under(host) {
				continue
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
		kept := false
		for _, r := range w.rows {
			kept = kept || view.Str(k.DNSRecord, r, "status") == "kept"
		}
		if w.on || kept || w.open || len(w.foreignOpen) > 0 {
			out = append(out, w)
		}
	}
	return out, nil
}

func (c *Controllers) recordsPass(ctx context.Context, o CertOptions, st map[ident.ID]*recordsState, backoff, cap time.Duration) error {
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	work, err := c.recordsWork(v)
	v.Close()
	if err != nil {
		return err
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
	if now.Sub(s.verified) >= recordsVerify {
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
	var errs []string
	hosts := make([]string, 0, len(w.rows))
	for h := range w.rows {
		hosts = append(hosts, h)
	}
	slices.Sort(hosts)
	// Removals and changes of kept records.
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
		switch {
		case !ok:
			if err := c.removeRecord(ctx, dw, w, r, old); err != nil {
				errs = append(errs, err.Error())
			}
		case want.ip != old:
			if err := c.moveRecord(ctx, dw, w, r, old, want); err != nil {
				errs = append(errs, err.Error())
			}
		case verify:
			h, err := dw.At(ctx, host)
			if err != nil {
				errs = append(errs, err.Error())
				continue
			}
			if !slices.Contains(h.Values, old.String()) {
				c.o.Logf("controller:records: %s %s is gone from the zone's servers; writing it again", dnswrite.AddrType(old), host)
				if err := dw.AddAddress(ctx, host, old); err != nil {
					errs = append(errs, err.Error())
				}
			}
		}
	}
	// First writes.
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
			continue // a foreign record is asked about again at the next periodic check
		}
		if err := c.writeRecord(ctx, dw, w, want, r, has); err != nil {
			errs = append(errs, err.Error())
		}
	}
	if verify {
		s.verified = now
	}
	if len(errs) > 0 {
		return fmt.Errorf("%s", strings.Join(errs, "; "))
	}
	return nil
}

func (c *Controllers) recordFields(w recordsWork, want wantRecord, zone string) map[string]json.RawMessage {
	return map[string]json.RawMessage{"host": raw(want.host), "type": raw(dnswrite.AddrType(want.ip)), "value": raw(want.ip.String()),
		"ttl": raw(int(dnswrite.RecordTTL / time.Second)), "zone": raw(zone), "for": raw(want.forWhat), "status": raw("kept")}
}

// writeRecord writes a host's first record: the zone's servers are asked what the name holds;
// anything there opens the foreign diagnosis and nothing is written. Otherwise the row is
// decided first, then the record written and waited for.
func (c *Controllers) writeRecord(ctx context.Context, dw *dnswrite.Writer, w recordsWork, want wantRecord, prev store.Object, has bool) error {
	domain := view.FStr(c.k.Domain, w.dom, kinds.DomainName)
	h, err := dw.At(ctx, want.host)
	if err != nil {
		return fmt.Errorf("asking the zone's servers about %s: %w", want.host, err)
	}
	wantS := dnswrite.AddrType(want.ip) + " " + want.ip.String()
	if !h.Empty() {
		if w.foreignOpen[want.host].ID.IsZero() {
			c.o.Logf("controller:records: %s already answers %s, a record the cluster did not write; left alone", want.host, h)
			c.openForeign(ctx, want, map[string]string{"host": want.host, "holds": h.String(), "want": wantS, "domain": w.dom.Name})
		}
		return nil
	}
	fields := c.recordFields(w, want, dw.Zone)
	row := admission.DecisionRow{Op: "insert", Kind: "dns_record", Name: want.host, Fields: fields}
	if has {
		row = admission.DecisionRow{Op: "update", Kind: "dns_record", ID: prev.ID, Prev: prev.Rev, Fields: fields}
	}
	if err := c.recordsDecide(ctx, admission.Decision{Tenant: w.dom.Tenant, RequestID: ident.New(), Target: w.dom.ID,
		Reason: fmt.Sprintf("%s %s -> %s, TTL %d s, in zone %s, for %s", dnswrite.AddrType(want.ip), want.host, want.ip,
			int(dnswrite.RecordTTL/time.Second), dw.Zone, want.forWhat),
		Rows: []admission.DecisionRow{row}}); err != nil {
		return err
	}
	if err := dw.AddAddress(ctx, want.host, want.ip); err != nil {
		return err
	}
	wctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := dw.WaitAddress(wctx, want.host, want.ip, true); err != nil {
		return err
	}
	c.o.Logf("controller:records: domain %s: %s %s -> %s is answered by the zone's servers", domain, dnswrite.AddrType(want.ip), want.host, want.ip)
	if dg := w.foreignOpen[want.host]; !dg.ID.IsZero() {
		c.recordsDecide(ctx, admission.Decision{Tenant: want.on.Tenant, RequestID: ident.New(), Target: want.on.ID,
			Reason: fmt.Sprintf("%s: the name no longer holds another record and the cluster's is written; %s ends", want.host, want.code),
			Rows:   []admission.DecisionRow{endRow(dg, "ready")}})
	}
	return nil
}

// removeRecord deletes the record at the DNS host, then marks its row removed.
func (c *Controllers) removeRecord(ctx context.Context, dw *dnswrite.Writer, w recordsWork, r store.Object, old netip.Addr) error {
	k := c.k
	host := view.Str(k.DNSRecord, r, "host")
	if err := dw.RemoveAddress(ctx, host, old); err != nil {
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
		Reason: fmt.Sprintf("%s %s -> %s removed from zone %s (%s)", view.Str(k.DNSRecord, r, "type"), host, old,
			view.Str(k.DNSRecord, r, "zone"), why),
		Rows: []admission.DecisionRow{{Op: "update", Kind: "dns_record", ID: r.ID, Prev: r.Rev, Fields: map[string]json.RawMessage{"status": raw("removed")}}}})
}

// moveRecord changes a kept record's address, make before break: the new value is written and
// waited for, then the old one removed, then the row names the new one. The name answers at
// every moment, for a few seconds with both values. A crash before the row is updated leaves
// the row on the old value; the next pass finds it differs from what is wanted and repeats
// the steps, each of which is then a no-op. rfc2136 could replace the value in one update
// message; libdns's SetRecords replaces the whole set at the name, which would also remove a
// value the owner added there, so it is not used.
func (c *Controllers) moveRecord(ctx context.Context, dw *dnswrite.Writer, w recordsWork, r store.Object, old netip.Addr, want wantRecord) error {
	if err := dw.AddAddress(ctx, want.host, want.ip); err != nil {
		return err
	}
	wctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	err := dw.WaitAddress(wctx, want.host, want.ip, true)
	cancel()
	if err != nil {
		return err
	}
	if err := dw.RemoveAddress(ctx, want.host, old); err != nil {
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
	v, err := c.o.Store.Read(ctx, c.o.Budget)
	if err != nil {
		return err
	}
	return c.decide(ctx, v, recordsP, d)
}
