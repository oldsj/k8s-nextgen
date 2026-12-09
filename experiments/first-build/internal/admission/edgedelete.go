package admission

import (
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// checkDelete checks the delete of a route or a domain, and says in the plan what stops.
//   - A route: its host is no longer served, from each node's next assignment.
//   - A domain: renewal and the DNS self-check stop, its open diagnosis ends, the certificate
//     decision stays on record, and the key secret is left for `secret destroy`. Which routes
//     move, and the refusal while a route would be left with none (R0407), are checkMoves'.
func (e *edge) checkDelete(pd *pending) error {
	name := pd.row.Name
	if pd.kr.Name == "route" {
		host := view.FStr(pd.kr, pd.object(), kinds.RouteHost)
		e.lines[name] = []string{fmt.Sprintf("serving stops: %s is dropped from its gateway at each node's next assignment; requests for it then get no answer", host)}
		return nil
	}
	if e.t.ID != e.root.ID {
		return nil // the delete's own lookup refuses a domain outside the root tenant: there is none
	}
	d := view.FStr(pd.kr, pd.object(), kinds.DomainName)
	lines := []string{"renewal stops: no certificate is ordered or renewed for " + d + " and *." + d + ", and its DNS self-check and retries end; an open diagnosis on it ends"}
	if certs, err := e.v.ByIndex(e.k.Certificate.Kind, kinds.StrValue(pd.row.ID.String())); err == nil {
		for _, c := range certs {
			if c.State == store.Live {
				lines = append(lines, fmt.Sprintf("its certificate decision stays on record (serial %s, not after %s); no node is sent it",
					view.Str(e.k.Certificate, c, "serial"), view.Str(e.k.Certificate, c, "not_after")))
			}
		}
	}
	lines = append(lines, fmt.Sprintf("left behind: the certificate key's secret %s in the root tenant, with every version; `secret destroy` removes it", derive.CertificateKeySecret(name)))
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
		after := ""
		for {
			objs, err := e.v.List(t.ID, e.route.Kind, after, 0)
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
			if len(objs) < 1000 {
				break
			}
			after = objs[len(objs)-1].Name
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
	live, err := e.v.List(e.root.ID, e.dom.Kind, "", 0)
	if err != nil {
		return err
	}
	var before []string
	objOf := map[string]string{} // domain name before -> its object's name
	for _, o := range live {
		if o.State == store.Live {
			n := view.FStr(e.dom, o, kinds.DomainName)
			before, objOf[n] = append(before, n), o.Name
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
	for _, r := range routes {
		b, bc := derive.CertificateFor(r.host, before)
		a, ac := derive.CertificateFor(r.host, after)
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
	return nil
}
