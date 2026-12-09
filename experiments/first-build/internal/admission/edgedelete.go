package admission

import (
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// checkDelete checks the delete of a route, a domain or a gateway, and says in the plan what
// stops.
//   - A route: its host is no longer served, from each node's next assignment.
//   - A gateway: its node is no longer given it. Nothing names it by then: a route or tenant
//     that does refuses the delete (P0301).
//   - A domain: renewal and the DNS self-check stop, its open diagnosis ends, its certificate
//     ends (the controller drops its chain and names; the record stays), and the key secret is
//     left for `secret destroy`. Which routes
//     move, and the refusal while a route would be left with none (R0407), are checkMoves'.
func (e *edge) checkDelete(pd *pending) error {
	name := pd.row.Name
	if pd.kr.Name == "route" {
		host := view.FStr(pd.kr, pd.object(), kinds.RouteHost)
		e.lines[name] = []string{fmt.Sprintf("serving stops: %s is dropped from its gateway at each node's next assignment; requests for it then get no answer", host)}
		doms, err := e.domains()
		if err != nil {
			return err
		}
		for _, d := range doms {
			for _, r := range e.keptRecords(d.ID, host) {
				e.lines[name] = append(e.lines[name], fmt.Sprintf("record removed: %s, at the DNS host, by domain %s's records half", r, d.Name))
			}
		}
		return nil
	}
	if e.t.ID != e.root.ID {
		return nil // the delete's own lookup refuses a domain or gateway outside the root tenant: there is none
	}
	if pd.kr.Name == "gateway" {
		// A route or tenant that still names it refuses the delete (P0301, evaluate.go).
		e.lines["gateway/"+name] = []string{fmt.Sprintf("serving stops: node %s is no longer given gateway %s (%s) from its next assignment",
			view.FStr(pd.kr, pd.object(), kinds.GatewayNode), name, view.FStr(pd.kr, pd.object(), kinds.GatewayAddress))}
		return nil
	}
	d := view.FStr(pd.kr, pd.object(), kinds.DomainName)
	lines := []string{"renewal stops: no certificate is ordered or renewed for " + d + " and *." + d + ", and its DNS self-check and retries end; an open diagnosis on it ends"}
	if certs, err := e.v.ByIndex(e.k.Certificate.Kind, kinds.StrValue(pd.row.ID.String())); err == nil {
		for _, c := range certs {
			if c.State == store.Live {
				lines = append(lines, fmt.Sprintf("its certificate ends: the controller drops its chain and the names it covers and keeps the record (serial %s, not after %s); no node is sent it, and a domain declared again under this name orders a new one",
					view.Str(e.k.Certificate, c, "serial"), view.Str(e.k.Certificate, c, "not_after")))
			}
		}
	}
	for _, r := range e.keptRecords(pd.row.ID, "") {
		lines = append(lines, "record removed: "+r+", at the DNS host, by the records half before the domain goes; no other record in the zone is touched")
	}
	lines = append(lines, fmt.Sprintf("left behind: the certificate key's secret %s in the root tenant, with every version; nextgen secret destroy %s --version N --tenant root removes each", derive.CertificateKeySecret(name), derive.CertificateKeySecret(name)))
	e.lines["domain/"+name] = lines
	return nil
}

// domainNames lists the declared domains' names: before the changeset's deletes when
// withGone, else after them.
func (e *edge) domainNames(withGone bool) ([]string, error) {
	objs, err := e.domains()
	if err != nil {
		return nil, err
	}
	var out []string
	for _, o := range objs {
		out = append(out, view.FStr(e.dom, o, kinds.DomainName))
	}
	if withGone {
		for k, pd := range e.gone {
			if k[0] == "domain" {
				out = append(out, view.FStr(pd.kr, pd.object(), kinds.DomainName))
			}
		}
	}
	slices.Sort(out)
	return out, nil
}

type routeHost struct{ path, host string }

// allRoutes lists every route after the changeset, in every tenant, as "tenant/name" and host.
func (e *edge) allRoutes() ([]routeHost, error) {
	var out []routeHost
	for k, pd := range e.byName {
		if k[0] == "route" {
			out = append(out, routeHost{e.t.Path + "/" + k[1], view.FStr(e.route, pd.object(), kinds.RouteHost)})
		}
	}
	ts, err := view.Tenants(e.v, e.k)
	if err != nil {
		return nil, err
	}
	for _, t := range ts {
		var after store.Position
		for {
			objs, nextPos, err := e.v.List(t.ID, e.route.Kind, after, 0)
			if err != nil {
				return nil, err
			}
			for _, o := range objs {
				if o.State != store.Live || (t.ID == e.t.ID && (e.byName[[2]string{"route", o.Name}] != nil || e.gone[[2]string{"route", o.Name}] != nil)) {
					continue
				}
				kr, err := e.v.KindRev(o.KindRev)
				if err != nil {
					return nil, err
				}
				out = append(out, routeHost{t.Path + "/" + o.Name, view.FStr(kr, o, kinds.RouteHost)})
			}
			if nextPos.Done() {
				break
			}
			after = nextPos
		}
	}
	slices.SortFunc(out, func(a, b routeHost) int { return strings.Compare(a.path, b.path) })
	return out, nil
}

// checkMoves runs once per changeset that puts or deletes a domain. For every route it
// compares the domain whose certificate serves it before the changeset with the one after.
//   - A route served before and by no domain after refuses the change: R0407 on a deleted
//     domain, R0408 on a changed one, naming the routes.
//   - A route that moves says so under the domain it moves to, or, when that domain is not in
//     the changeset, under the one it leaves. A route moving to a domain declared or changed
//     here keeps its current certificate until the new one is issued (view.NodeCertificates).
func (e *edge) checkMoves() error {
	if e.t.ID != e.root.ID {
		return nil
	}
	touched := false
	for k := range e.byName {
		touched = touched || k[0] == "domain"
	}
	for k := range e.gone {
		touched = touched || k[0] == "domain"
	}
	if !touched {
		return nil
	}
	live, err := store.ListAll(e.v, e.root.ID, e.dom.Kind)
	if err != nil {
		return err
	}
	var before []string
	objOf := map[string]string{}         // domain name before -> its object's name
	liveObj := map[string]store.Object{} // domain name before -> its object
	for _, o := range live {
		if o.State == store.Live {
			n := view.FStr(e.dom, o, kinds.DomainName)
			before, objOf[n], liveObj[n] = append(before, n), o.Name, o
		}
	}
	after, err := e.domainNames(false)
	if err != nil {
		return err
	}
	afterObj := map[string]string{}
	for k, pd := range e.byName {
		if k[0] == "domain" {
			afterObj[view.FStr(pd.kr, pd.object(), kinds.DomainName)] = k[1]
		}
	}
	routes, err := e.allRoutes()
	if err != nil {
		return err
	}
	stranded := map[string][]string{} // object -> routes
	var order []string
	waiting := map[string][]string{} // object -> routes that would wait for another domain's certificate
	waitFor := map[string]string{}   // object -> the domain they would wait for
	var worder []string
	for _, r := range routes {
		b, bc := derive.CertificateFor(r.host, before)
		a, ac := derive.CertificateFor(r.host, after)
		// The domain whose issued certificate serves the route now, and the one that would
		// after the change. A route served now whose every covering domain after the change
		// has no certificate that names it would not be served until one is issued, or ever,
		// if the order fails: refused (R0409) until the certificate exists.
		if ac {
			now, then := "", ""
			for _, d := range derive.Covering(r.host, before) {
				if e.issuedFor(liveObj, d, r.host) {
					now = d
					break
				}
			}
			for _, d := range derive.Covering(r.host, after) {
				if e.issuedFor(liveObj, d, r.host) {
					then = d
					break
				}
			}
			if now != "" && then == "" {
				obj := objOf[now]
				if _, ok := waiting[obj]; !ok {
					worder = append(worder, obj)
				}
				waiting[obj] = append(waiting[obj], fmt.Sprintf("%s (%s)", r.path, r.host))
				waitFor[obj] = a
			}
		}
		switch {
		case bc && !ac:
			obj := objOf[b]
			if _, ok := stranded[obj]; !ok {
				order = append(order, obj)
			}
			stranded[obj] = append(stranded[obj], fmt.Sprintf("%s (%s)", r.path, r.host))
		case ac && a != b:
			if obj, ok := afterObj[a]; ok {
				line := fmt.Sprintf("route %s (%s) moves to this domain's certificate once it is issued", r.path, r.host)
				if bc {
					line += fmt.Sprintf("; until then it keeps %s's", b)
				} else {
					line += "; until then it is not served"
				}
				e.lines["domain/"+obj] = append(e.lines["domain/"+obj], line)
			} else if bc {
				e.lines["domain/"+objOf[b]] = append(e.lines["domain/"+objOf[b]],
					fmt.Sprintf("route %s (%s) is served by %s's certificate from the next assignment", r.path, r.host, a))
			}
		}
	}
	for _, obj := range order {
		code := "R0408"
		if e.gone[[2]string{"domain", obj}] != nil {
			code = "R0407"
		}
		d := obj
		for n, o := range objOf {
			if o == obj {
				d = n
			}
		}
		e.refuseDomain(obj, "", code, map[string]string{"domain": d, "routes": strings.Join(stranded[obj], ", ")})
	}
	for _, obj := range worder {
		d := obj
		for n, o := range objOf {
			if o == obj {
				d = n
			}
		}
		e.refuseDomain(obj, "", "R0409", map[string]string{"domain": d, "routes": strings.Join(waiting[obj], ", "), "other": waitFor[obj]})
	}
	return nil
}

// issuedFor says whether the domain named d, declared before the changeset, has a live
// certificate that names host and has not expired. A domain new in the changeset has none.
func (e *edge) issuedFor(liveObj map[string]store.Object, d, host string) bool {
	o, ok := liveObj[d]
	if !ok {
		return false
	}
	recs, err := e.v.ByIndex(e.k.Certificate.Kind, kinds.StrValue(o.ID.String()))
	if err != nil {
		return false
	}
	_, parent, _ := strings.Cut(host, ".")
	for _, c := range recs {
		if c.State != store.Live {
			continue
		}
		var names []string
		view.JSON(e.k.Certificate, c, "names", &names)
		if !slices.Contains(names, host) && (parent == "" || !slices.Contains(names, "*."+parent)) {
			continue
		}
		na, err := time.Parse(time.RFC3339, view.Str(e.k.Certificate, c, "not_after"))
		if err == nil && time.Now().Before(na) {
			return true
		}
	}
	return false
}
