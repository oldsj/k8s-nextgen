package admission

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/derive"
	"github.com/oldsj/k8s-nextgen/internal/diag"
	"github.com/oldsj/k8s-nextgen/internal/dnswrite"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// CodeRootOnly refuses a gateway or a domain outside the root tenant.
const CodeRootOnly = "P0209"

// edge is the state the route checks read: the store after the changeset, for the kinds they
// need. Gateways and domains live in the root tenant.
type edge struct {
	v        store.View
	k        view.Kinds
	gw, dom  kinds.KindRev
	route    kinds.KindRev
	root     store.Tenant
	t        store.Tenant
	rr       *refResolver           // a route's and a tenant's gateway are references (refs.go)
	byName   map[[2]string]*pending // (kind name, object name) -> a put in this changeset
	gone     map[[2]string]*pending // (kind name, object name) -> a delete in this changeset
	lines    map[string][]string    // route name, or "domain/" and a domain's name -> what plan prints under it
	reject   func(kinds.Rejection)
	rejected map[string]bool
	// Sign-in at the gateway (signin.go): the identity provider's kind, and the workloads this
	// changeset deletes.
	idp      kinds.KindRev
	retiring map[string]bool
}

// object is a pending put as an object, so the view's field helpers read it.
func (pd *pending) object() store.Object {
	return store.Object{ID: pd.row.ID, Name: pd.row.Name, Tenant: pd.row.Tenant, Fields: pd.vals, State: store.Live}
}

// checkRoutes checks every route the changeset puts, and every route a workload change
// leaves on a port the workload no longer declares. Each refusal is one of the route kind's
// declared diagnoses. It returns what plan prints under each route.
//
// A route's gateway and a tenant's gateway are references to a kind that lives only in the
// root, so they resolve there from any tenant (plans/typed-references.md, slice 3). Whether
// the gateway exists, and which one, is the reference as rr resolves it.
func (a *Admitter) checkRoutes(v store.View, t store.Tenant, rr *refResolver, objs []*pending, add func(kinds.Rejection)) (map[string][]string, error) {
	e := &edge{v: v, t: t, rr: rr, byName: map[[2]string]*pending{}, gone: map[[2]string]*pending{}, lines: map[string][]string{}, reject: add, rejected: map[string]bool{}}
	edgeObjs, workloads := 0, 0
	var tenantObjs []*pending
	e.retiring = map[string]bool{}
	for _, pd := range objs {
		if pd.row.Op == entry.Update && pd.newKR == nil && pd.kr.Name == "tenant" {
			tenantObjs = append(tenantObjs, pd)
		}
		if pd.row.Op == entry.Retire && pd.kr.Name == "workload" {
			e.retiring[pd.row.Name] = true
		}
		if pd.row.Op == entry.Retire && pd.newKR == nil && (pd.kr.Name == "route" || pd.kr.Name == "domain" || pd.kr.Name == "gateway") {
			e.gone[[2]string{pd.kr.Name, pd.row.Name}] = pd
			edgeObjs++
			continue
		}
		if pd.row.Op == entry.Retire || pd.newKR != nil {
			continue
		}
		e.byName[[2]string{pd.kr.Name, pd.row.Name}] = pd
		switch pd.kr.Name {
		case "route", "gateway", "domain", "identity_provider":
			edgeObjs++
		case "workload":
			workloads++
		}
	}
	if edgeObjs == 0 && workloads == 0 && len(tenantObjs) == 0 {
		return nil, nil
	}
	var err error
	if e.k, err = view.LoadKinds(v); err != nil {
		return nil, err
	}
	if e.root, err = v.TenantByID(e.k.Root); err != nil {
		return nil, err
	}
	for name, p := range map[string]*kinds.KindRev{"gateway": &e.gw, "domain": &e.dom, "route": &e.route, "identity_provider": &e.idp} {
		if *p, err = v.Kind(e.root.ID, name); err != nil {
			return nil, err
		}
	}
	for _, pd := range e.gone {
		if err := e.checkDelete(pd); err != nil {
			return nil, err
		}
	}
	for _, pd := range tenantObjs {
		if err := e.checkTenantDefault(pd); err != nil {
			return nil, err
		}
	}
	for _, pd := range objs {
		if pd.row.Op == entry.Retire || pd.newKR != nil {
			continue
		}
		switch pd.kr.Name {
		case "identity_provider":
			if t.ID != e.root.ID {
				add(kinds.Rejection{Code: CodeRootOnly, Object: pd.row.Name,
					Message: "an identity_provider lives in the root tenant: it is how people sign in to the cluster, on every gateway"})
				continue
			}
			if err := e.checkProvider(pd); err != nil {
				return nil, err
			}
		case "gateway", "domain":
			if t.ID != e.root.ID {
				add(kinds.Rejection{Code: CodeRootOnly, Object: pd.row.Name,
					Message: fmt.Sprintf("a %s lives in the root tenant, where every tenant's routes find it", pd.kr.Name)})
				continue
			}
			if pd.kr.Name == "gateway" {
				addr := view.FStr(pd.kr, pd.object(), kinds.GatewayAddress)
				if ip, err := netip.ParseAddr(addr); err != nil || ip.Zone() != "" {
					add(kinds.Rejection{Code: kinds.CodeRange, Object: pd.row.Name, Field: "address",
						Message: fmt.Sprintf("%q is not an IP address", addr)})
				}
				if err := e.checkGatewaySignIn(pd); err != nil {
					return nil, err
				}
				if err := e.gatewayNode(pd); err != nil {
					return nil, err
				}
			} else if err := e.checkDomain(pd); err != nil {
				return nil, err
			}
		case "route":
			if err := e.checkRoute(pd); err != nil {
				return nil, err
			}
		case "workload":
			if err := e.checkWorkloadPorts(pd); err != nil {
				return nil, err
			}
		}
	}
	if err := e.checkMoves(); err != nil {
		return nil, err
	}
	return e.lines, nil
}

// refuse adds one of the route kind's diagnoses as a refusal of the route, with a line for
// each hint.
func (e *edge) refuse(route, field, code string, facts map[string]string, hints ...string) {
	d, _ := e.route.Diagnosis(code)
	r := diag.Render(d, facts)
	msg := withHints(withHints(r.First, r.More), hints)
	e.rejected[route] = true
	e.reject(kinds.Rejection{Code: code, Object: route, Field: field, Message: msg, Help: r.Help, Facts: facts})
}

func (e *edge) checkRoute(pd *pending) error {
	o, name, rk := pd.object(), pd.row.Name, pd.kr
	host := view.FStr(rk, o, kinds.RouteHost)
	if !derive.ValidHost(host) {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "host",
			Message: fmt.Sprintf("%q is not a host: lower-case DNS labels, two or more", host)})
		return nil
	}

	// Who and where: nothing is served with less than the route declares.
	if setting, value, ability, fix := derive.Unserved(view.FStr(rk, o, kinds.RouteWho), view.FStr(rk, o, kinds.RouteWhere)); setting != "" {
		e.refuse(name, setting, "R0205", map[string]string{"setting": setting, "value": value, "ability": ability, "fix": fix})
	}

	// The gateway: named, or the tenant's default. Each is a reference that resolves in the
	// root, read as the resolver found it; R0206 when it does not resolve or there is none.
	gwName, tenantDefault := view.FStr(rk, o, kinds.RouteGateway), false
	var gwTarget ident.ID
	if gwName == "" {
		tenantDefault = true
		var err error
		if gwName, gwTarget, err = e.tenantGateway(); err != nil {
			return err
		}
		if gwName == "" {
			e.refuse(name, "gateway", "R0206", map[string]string{"tenant": e.t.Path})
		}
	} else {
		f, _ := rk.FieldByName(kinds.RouteGateway.Name)
		x, _, err := e.rr.at(pd, f.ID, 0)
		if err != nil {
			return err
		}
		gwTarget = x.ref.Target
	}
	var gw store.Object
	gwFound := false
	if gwName != "" {
		if gwTarget.IsZero() {
			hints, err := e.rr.hints("gateway", gwName)
			if err != nil {
				return err
			}
			e.refuse(name, "gateway", "R0206", map[string]string{"tenant": e.t.Path, "gateway": gwName}, hints...)
		} else {
			var err error
			if gw, err = e.gateway(gwName, gwTarget); err != nil {
				return err
			}
			gwFound = true
		}
	}

	// The certificate: a closed choice. Two are built: the domain's shared wildcard, and under
	// the cluster's own domain the route authority's, which a route gets only by saying
	// certificate: cluster. Neither is a default or a fallback for the other.
	choice := view.FStr(rk, o, kinds.RouteCertificate)
	if ability := derive.CertificateUnbuilt(choice); ability != "" {
		e.refuse(name, "certificate", "R0207", map[string]string{"value": choice, "ability": ability})
	}
	doms, err := e.domains()
	if err != nil {
		return err
	}
	names := make([]string, 0, len(doms))
	for _, d := range doms {
		names = append(names, view.FStr(e.dom, d, kinds.DomainName))
	}
	domain, covered := derive.CertificateFor(host, names)
	// The cluster's own domain (first-fifteen-minutes.md, decisions 1 and 2): a route gets the
	// route authority's certificate only by saying certificate: cluster, and only under it.
	own := ""
	for i, d := range doms {
		if view.FStr(e.dom, d, kinds.DomainCertificates) == "cluster" {
			own = names[i]
		}
	}
	var dom store.Object
	switch {
	case choice == "cluster" && (domain == "" || domain != own):
		facts := map[string]string{"host": host, "domain": own}
		if own == "" {
			facts["domain"] = "(none: no domain has certificates: cluster)"
		}
		e.refuse(name, "certificate", "R0215", facts)
	case domain == "":
		// The declared domains are the root's: a token below it is not shown them (G3).
		facts := map[string]string{"host": host, "domain": parentDomain(host)}
		if e.rr.sees(e.root.Path) {
			facts["domains"] = jsonList(names)
		}
		e.refuse(name, "host", "R0201", facts)
	case !covered && (choice == "shared" || choice == "cluster"):
		e.refuse(name, "host", "R0202", map[string]string{"host": host, "domain": domain, "instead": derive.Instead(host, domain)})
	default:
		dom = doms[slices.Index(names, domain)]
		switch certs := view.FStr(e.dom, dom, kinds.DomainCertificates); {
		case choice == "shared" && certs == "cluster":
			e.refuse(name, "certificate", "R0216", map[string]string{"host": host, "domain": domain})
		case choice == "shared" && certs != "dns-challenge":
			e.refuse(name, "certificate", "R0208", map[string]string{"host": host, "domain": domain, "object": dom.Name})
		}
		// A domain's apex is the owner's own name: with the records half on, only a route in
		// the root tenant may claim it (the third independent check, D5).
		if host == domain && view.FStr(e.dom, dom, kinds.DomainRecords) == "dns" && e.t.ID != e.t.Parent {
			e.refuse(name, "host", "R0214", map[string]string{"host": host, "domain": domain, "tenant": e.t.Path})
		}
	}

	// One route per host, in the whole cluster.
	other, err := e.routedBy(host, pd)
	if err != nil {
		return err
	}
	if other != "" {
		e.refuse(name, "host", "R0203", map[string]string{"host": host, "other": other})
	}

	// The port: one the workload declares, when the workload exists.
	to, port := view.FStr(rk, o, kinds.RouteTo), view.FInt(rk, o, kinds.RoutePort)
	if w, ok, err := e.workload(to); err != nil {
		return err
	} else if ok {
		e.checkPort(name, to, port, view.FPorts(e.k.Workload, w, kinds.WorkloadPorts))
	}

	// Sign-in: a route at a sign-in host, and what who signed-in needs (signin.go).
	signInLines, err := e.checkRouteSignIn(pd, host, gwName, gw, gwFound, domain)
	if err != nil {
		return err
	}

	if !e.rejected[name] {
		lines := derive.RouteLines(host, gwName, tenantDefault, view.FStr(e.gw, gw, kinds.GatewayAddress),
			view.FStr(rk, o, kinds.RouteWhere), domain, dom.Name, view.FStr(e.dom, dom, kinds.DomainDirectory))
		if choice == "cluster" {
			// A route that signs people in sends the browser to its gateway's sign-in host too,
			// which no DNS holds either: the curl line and the hosts line name it.
			signInHost, provider := "", ""
			if who := view.FStr(rk, o, kinds.RouteWho); (who == "members" || who == "signed-in") && gwFound {
				signInHost = view.FStr(e.gw, gw, kinds.GatewaySignInHost)
				ps, err := e.rootObjects(e.idp)
				if err != nil {
					return err
				}
				if len(ps) > 0 {
					provider = ps[0].Name
				}
			}
			lines = derive.ClusterRouteLines(host, gwName, tenantDefault, view.FStr(e.gw, gw, kinds.GatewayAddress),
				view.FStr(rk, o, kinds.RouteWhere), domain, dom.Name, signInHost, provider, e.clusterRoot(dom, domain))
		}
		if l := e.recordLine(host, dom, view.FStr(e.gw, gw, kinds.GatewayAddress)); l != "" {
			lines = append(lines, l)
		}
		e.lines[name] = append(lines, signInLines...)
	}
	return nil
}

// clusterRoot is the fingerprint of the route authority's root that signed the live certificate
// of dom, the cluster's own domain d (plans/one-application.md, slice D), or "" while none is
// issued or the domain is new in this changeset. It reads the domain's certificate decision in
// the root tenant, by the decision kind's index on its domain. A reader below the root is shown
// the fingerprint too: the chain is public, since the gateway sends the root after the leaf in
// every handshake of a route under d and serves it on port 80 at derive.ClusterRootPath.
func (e *edge) clusterRoot(dom store.Object, d string) string {
	if dom.ID.IsZero() {
		return ""
	}
	recs, err := e.v.ByIndex(e.k.Certificate.Kind, kinds.StrValue(dom.ID.String()))
	if err != nil {
		return ""
	}
	for _, c := range recs {
		if c.State != store.Live {
			continue
		}
		if root, err := derive.ClusterRoot(view.Str(e.k.Certificate, c, "chain"), d); err == nil {
			return derive.RootFingerprint(root)
		}
	}
	return ""
}

func (e *edge) checkPort(route, workload string, port int64, ports []view.Port) {
	var have []string
	for _, p := range ports {
		if int64(p.Port) == port {
			return
		}
		have = append(have, strconv.Itoa(p.Port))
	}
	e.refuse(route, "port", "R0204", map[string]string{"workload": workload, "port": strconv.FormatInt(port, 10), "ports": jsonList(have)})
}

// checkWorkloadPorts refuses a workload change that leaves a live route, which this changeset
// does not also change, on a port the workload no longer declares.
func (e *edge) checkWorkloadPorts(pd *pending) error {
	if pd.row.Op != entry.Update {
		return nil
	}
	refs, err := e.v.Referrers(pd.row.ID)
	if err != nil {
		return err
	}
	ports := view.FPorts(e.k.Workload, pd.object(), kinds.WorkloadPorts)
	for _, r := range refs {
		if r.From.State != store.Live || e.byName[[2]string{"route", r.From.Name}] != nil {
			continue
		}
		kr, err := e.v.KindRev(r.From.KindRev)
		if err != nil {
			return err
		}
		if kr.Kind != e.route.Kind {
			continue
		}
		e.checkPort(r.From.Name, pd.row.Name, view.FInt(kr, r.From, kinds.RoutePort), ports)
	}
	return nil
}

// gatewayNode adds a plan line under a gateway whose node reference does not resolve: the
// gateway waits until the node enrols (plans/typed-references.md, decisions 4 and 10), with
// the refusal's hints where the name is held by another kind. A waiting gateway is not
// refused: its reference resolves in the entry that enrols the node. The node is given its
// gateways by name (decision 8), so a node of that name that enrols is given it either way.
func (e *edge) gatewayNode(pd *pending) error {
	f, ok := pd.kr.FieldByName(kinds.GatewayNode.Name)
	if !ok || f.Type.Base != "ref" {
		return nil
	}
	x, found, err := e.rr.at(pd, f.ID, 0)
	if err != nil || !found || !x.ref.Target.IsZero() {
		return err
	}
	hints, err := e.rr.hints("node", x.ref.Name)
	if err != nil {
		return err
	}
	key := "gateway/" + pd.row.Name
	e.lines[key] = append(e.lines[key], fmt.Sprintf("node %s has not enrolled: the gateway waits, and its reference resolves when a token for node %s enrols it", x.ref.Name, x.ref.Name))
	e.lines[key] = append(e.lines[key], hints...)
	return nil
}

// MaxUnserved is how many routes a refusal of a tenant's default gateway names; the rest are
// counted.
const MaxUnserved = 8

// checkTenantDefault refuses a change to a tenant object's gateway that leaves a live route,
// one that names no gateway and so relies on the tenant's default, with no live gateway to
// serve it: R0206, as a new route on that default is refused (plans/typed-references.md,
// slice 4, the fix of slice 3's finding 2). The default is the tenant object's reference as
// the changeset leaves it: unresolved, empty, or naming a gateway the changeset deletes. A
// tenant with no route relying on its default may still name a gateway not made yet, and wait.
//
// It reads only when the change leaves the default without a live gateway, and then only the
// routes of that one tenant, a page at a time, under the plan's read budget. The first
// MaxUnserved routes are named, and the rest counted.
func (e *edge) checkTenantDefault(pd *pending) error {
	f, ok := pd.kr.FieldByName(kinds.TenantGateway.Name)
	if !ok {
		return nil
	}
	_, inSet := pd.row.Set[f.ID]
	_, inOld := pd.row.Old[f.ID]
	if !inSet && !inOld {
		return nil
	}
	name := view.FStr(pd.kr, pd.object(), kinds.TenantGateway)
	if name != "" {
		x, _, err := e.rr.at(pd, f.ID, 0)
		if err != nil {
			return err
		}
		if !x.ref.Target.IsZero() {
			return nil
		}
	}
	child, err := e.v.Tenant(e.t.Path + "/" + pd.row.Name)
	if errors.Is(err, store.ErrNotFound) {
		return nil
	}
	if err != nil {
		return err
	}
	krs := map[ident.ID]kinds.KindRev{e.route.ID: e.route}
	var unserved []string
	var after store.Position
	for {
		rs, next, err := e.v.List(child.ID, e.route.Kind, after, 0)
		if err != nil {
			return err
		}
		for _, r := range rs {
			if r.State != store.Live {
				continue
			}
			if child.ID == e.t.ID && (e.byName[[2]string{"route", r.Name}] != nil || e.gone[[2]string{"route", r.Name}] != nil) {
				continue // a route in the changeset is checked as it is put (checkRoute)
			}
			kr, ok := krs[r.KindRev]
			if !ok {
				if kr, err = e.v.KindRev(r.KindRev); err != nil {
					return err
				}
				krs[r.KindRev] = kr
			}
			if view.FStr(kr, r, kinds.RouteGateway) == "" {
				unserved = append(unserved, r.Name)
			}
		}
		if next.Done() {
			break
		}
		after = next
	}
	why := "clears it"
	switch {
	case name == "":
	case e.gone[[2]string{"gateway", name}] != nil:
		why = fmt.Sprintf("sets it to %s, which this changeset deletes", name)
	default:
		why = fmt.Sprintf("sets it to %s, which is not a gateway in the root tenant", name)
	}
	for i, r := range unserved {
		if i == MaxUnserved {
			break
		}
		hints := []string{fmt.Sprintf("route %s in %s names no gateway and relies on tenant %s's default; this changeset %s", r, child.Path, pd.row.Name, why)}
		if i == MaxUnserved-1 && len(unserved) > MaxUnserved {
			hints = append(hints, fmt.Sprintf("and %d more routes in %s rely on that default; the first %d are named", len(unserved)-MaxUnserved, child.Path, MaxUnserved))
		}
		e.refuse(r, "gateway", "R0206", map[string]string{"tenant": child.Path}, hints...)
	}
	return nil
}

// gateway is the gateway a resolved reference names, as it is after the changeset: a put in
// this changeset, which only the root's changesets hold, or the stored one.
func (e *edge) gateway(name string, target ident.ID) (store.Object, error) {
	if e.t.ID == e.root.ID {
		if pd := e.byName[[2]string{"gateway", name}]; pd != nil && pd.row.ID == target {
			return pd.object(), nil
		}
	}
	return e.v.ObjectByID(target)
}

// workload finds the route's workload in its tenant after the changeset.
func (e *edge) workload(name string) (store.Object, bool, error) {
	if pd := e.byName[[2]string{"workload", name}]; pd != nil {
		return pd.object(), true, nil
	}
	o, err := e.v.Object(e.t.ID, e.k.Workload.Kind, name)
	if errors.Is(err, store.ErrNotFound) {
		return store.Object{}, false, nil
	}
	return o, err == nil, err
}

// tenantGateway is the route's tenant's default gateway: the name its own tenant object's
// gateway reference holds, and its target after the changeset (zero when it does not
// resolve). It is not inherited from the tenants above. A tenant object lives in its parent,
// so only the root's own tenant object can be in the changeset (the root's routes): then its
// pending reference is read, not the stored one. Otherwise the stored reference is read; one
// still waiting resolves to a gateway this changeset creates, as the entry's own resolves
// will make it, and one whose gateway this changeset deletes resolves to nothing.
func (e *edge) tenantGateway() (string, ident.ID, error) {
	tn := e.t.Path[strings.LastIndex(e.t.Path, "/")+1:]
	if e.t.ID == e.root.ID { // only the root's tenant object is in the changeset's own tenant
		if pd := e.byName[[2]string{"tenant", tn}]; pd != nil {
			name := view.FStr(e.k.Tenant, pd.object(), kinds.TenantGateway)
			if name == "" {
				return "", ident.ID{}, nil
			}
			f, _ := pd.kr.FieldByName(kinds.TenantGateway.Name)
			x, _, err := e.rr.at(pd, f.ID, 0)
			return name, x.ref.Target, err
		}
	}
	o, err := e.v.Object(e.t.Parent, e.k.Tenant.Kind, tn)
	if errors.Is(err, store.ErrNotFound) {
		return "", ident.ID{}, nil
	}
	if err != nil {
		return "", ident.ID{}, err
	}
	name := view.FStr(e.k.Tenant, o, kinds.TenantGateway)
	if name == "" {
		return "", ident.ID{}, nil
	}
	f, _ := e.k.Tenant.FieldByName(kinds.TenantGateway.Name)
	refs, err := e.v.RefsFrom(o.ID)
	if err != nil {
		return "", ident.ID{}, err
	}
	var target ident.ID
	for _, r := range refs {
		if r.Field == f.ID {
			target = r.Target
		}
	}
	if target.IsZero() || e.rr.deletes[target] != nil {
		if target, _, err = e.rr.resolve(e.gw, name); err != nil {
			return "", ident.ID{}, err
		}
	}
	return name, target, nil
}

// domains lists the declared domains after the changeset.
func (e *edge) domains() ([]store.Object, error) {
	live, err := store.ListAll(e.v, e.root.ID, e.dom.Kind)
	if err != nil {
		return nil, err
	}
	var out []store.Object
	for _, o := range live {
		if o.State != store.Live {
			continue
		}
		if e.t.ID == e.root.ID && (e.byName[[2]string{"domain", o.Name}] != nil || e.gone[[2]string{"domain", o.Name}] != nil) {
			continue
		}
		out = append(out, o)
	}
	if e.t.ID == e.root.ID {
		for k, pd := range e.byName {
			if k[0] == "domain" {
				out = append(out, pd.object())
			}
		}
	}
	slices.SortFunc(out, func(a, b store.Object) int { return strings.Compare(a.Name, b.Name) })
	return out, nil
}

// routedBy names the other route that holds host after the changeset, as "tenant/name", or "".
// A route in a tenant the writer's token may not read is "a route in another tenant", with
// nothing of it (plans/two-tenants.md, G3).
func (e *edge) routedBy(host string, self *pending) (string, error) {
	for k, pd := range e.byName {
		if k[0] == "route" && pd != self && view.FStr(e.route, pd.object(), kinds.RouteHost) == host {
			return e.t.Path + "/" + k[1], nil
		}
	}
	// Every other tenant's live routes at host, through the index on the route kind's host:
	// one lookup, whatever the number of tenants.
	objs, err := e.v.ByIndex(e.route.Kind, kinds.StrValue(host))
	if err != nil {
		return "", err
	}
	for _, o := range objs {
		if o.State != store.Live || (o.Tenant == e.t.ID && (e.byName[[2]string{"route", o.Name}] != nil || e.gone[[2]string{"route", o.Name}] != nil)) {
			continue
		}
		t, err := e.v.TenantByID(o.Tenant)
		if err != nil {
			return "", err
		}
		if !e.rr.sees(t.Path) {
			return "a route in another tenant", nil
		}
		return t.Path + "/" + o.Name, nil
	}
	return "", nil
}

func parentDomain(host string) string {
	_, rest, _ := strings.Cut(host, ".")
	return rest
}

func jsonList(xs []string) string {
	b, _ := json.Marshal(append([]string{}, xs...))
	return string(b)
}

// refuseDomain adds one of the domain kind's diagnoses as a refusal of a domain.
func (e *edge) refuseDomain(object, field, code string, facts map[string]string) {
	d, _ := e.dom.Diagnosis(code)
	r := diag.Render(d, facts)
	msg := r.First
	for _, m := range r.More {
		msg += "\n  " + m
	}
	e.reject(kinds.Rejection{Code: code, Object: object, Field: field, Message: msg, Help: r.Help, Facts: facts})
}

// checkDomain checks a domain put: its name, that it is declared once, that each half it
// turns on has a DNS method and a credential, what RFC 2136 needs, and what is not built.
func (e *edge) checkDomain(pd *pending) error {
	o, name, kr := pd.object(), pd.row.Name, pd.kr
	d := view.FStr(kr, o, kinds.DomainName)
	if !derive.ValidHost(d) {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "domain",
			Message: fmt.Sprintf("%q is not a domain of two labels or more", d)})
		return nil
	}
	if len(name) > derive.MaxDomainObjectName {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name,
			Message: fmt.Sprintf("a domain's name is at most %d bytes, so its certificate key's secret name fits", derive.MaxDomainObjectName)})
	}
	// zone: the DNS zone the domain's records are written in, when the domain is below its
	// zone's apex. It must be the domain or a parent of it; plan never looks it up.
	if z := view.FStr(kr, o, kinds.DomainZone); z != "" && (!derive.ValidHost(z) || (z != d && !strings.HasSuffix(d, "."+z))) {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "zone",
			Message: fmt.Sprintf("zone %q does not hold domain %s: give the zone the domain is in, such as %s, or leave it empty when the domain is its own zone", z, d, d[strings.Index(d, ".")+1:])})
	}
	doms, err := e.domains()
	if err != nil {
		return err
	}
	for _, other := range doms {
		if other.Name != name && view.FStr(e.dom, other, kinds.DomainName) == d {
			e.refuseDomain(name, "domain", "R0406", map[string]string{"domain": d, "other": other.Name})
		}
	}
	checkHalf := func(half, method, cred string) {
		switch {
		case method == "":
			e.refuseDomain(name, "dns", "R0404", map[string]string{"half": half, "missing": "DNS method"})
		case cred == "":
			e.refuseDomain(name, "credential", "R0404", map[string]string{"half": half, "missing": "credential"})
		}
		if method == "rfc2136" {
			for _, f := range []kinds.ReadField{kinds.DomainServer, kinds.DomainKeyName} {
				if view.FStr(kr, o, f) == "" {
					e.refuseDomain(name, f.Name, "R0405", map[string]string{"missing": f.Name})
				}
			}
		}
	}
	if view.FStr(kr, o, kinds.DomainRecords) == "dns" {
		method := view.FStr(kr, o, kinds.DomainRecordsDNS)
		if method == "" {
			method = view.FStr(kr, o, kinds.DomainDNS)
		}
		cred := view.FStr(kr, o, kinds.DomainRecordsCredential)
		if cred == "" {
			cred = view.FStr(kr, o, kinds.DomainCredential)
		}
		checkHalf("records", method, cred)
		e.lines["domain/"+name] = append(e.lines["domain/"+name], fmt.Sprintf("records: dns through %s: controller:records keeps one A or AAAA record, TTL %d s, for each route under %s and each gateway's sign-in host under it, pointing at the gateway's address, with an ownership record beside each (TXT at _nextgen.HOST, naming this cluster); it self-checks the credential first, decides from the zone's own records (rfc2136 lists them by a zone transfer the key must be allowed), writes only names that hold nothing of any type, and never changes or removes a record it did not write",
			method, int(dnswrite.RecordTTL.Seconds()), d))
	}
	// remove_records: records this cluster wrote that no route wants (R0411), each named by a
	// person to be removed. Each is HOST TYPE VALUE under the domain; the plan lists them.
	var rm []string
	view.FJSON(kr, o, kinds.DomainRemoveRecords, &rm)
	for _, r := range rm {
		f := strings.Fields(strings.ToLower(r))
		ip, err := netip.ParseAddr(fieldAt(f, 2))
		ok := len(f) == 3 && err == nil && derive.ValidHost(f[0]) && (f[0] == d || strings.HasSuffix(f[0], "."+d)) &&
			((f[1] == "a" && ip.Is4()) || (f[1] == "aaaa" && ip.Is6() && !ip.Is4In6()))
		if !ok {
			e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "remove_records",
				Message: fmt.Sprintf("remove_records entry %q is not HOST TYPE VALUE with a host under %s, a type A or AAAA and an address of that type, as R0411 lists them", r, d)})
			continue
		}
		e.lines["domain/"+name] = append(e.lines["domain/"+name], fmt.Sprintf("remove_records: controller:records removes %s %s %s and its ownership record from the zone, if this cluster's ownership record vouches for it and no route or sign-in host in this store wants it; otherwise it is left alone", f[0], strings.ToUpper(f[1]), ip))
	}
	if pd.row.Op == entry.Update && view.FStr(kr, o, kinds.DomainRecords) != "dns" {
		if gone := e.keptRecords(pd.row.ID, ""); len(gone) > 0 {
			e.lines["domain/"+name] = append(e.lines["domain/"+name], "records removed at the DNS host, the ones controller:records wrote and no other: "+strings.Join(gone, ", "))
		}
	}
	if view.FStr(kr, o, kinds.DomainCertificates) == "cluster" {
		return e.checkClusterDomain(pd, d, doms)
	}
	if view.FStr(kr, o, kinds.DomainCertificates) != "dns-challenge" {
		return nil
	}
	method := view.FStr(kr, o, kinds.DomainCertificatesDNS)
	if method == "" {
		method = view.FStr(kr, o, kinds.DomainDNS)
	}
	cred := view.FStr(kr, o, kinds.DomainCertificatesCredential)
	if cred == "" {
		cred = view.FStr(kr, o, kinds.DomainCredential)
	}
	checkHalf("certificates", method, cred)
	// A change to the DNS set-up is not checked here, since plan writes no DNS records; the
	// certificates controller self-checks it at once after the change, and a failure opens
	// R0401 then, not at the next renewal.
	if pd.row.Op == entry.Update {
		var changed []string
		for _, f := range []kinds.ReadField{kinds.DomainDNS, kinds.DomainCertificatesDNS, kinds.DomainCredential, kinds.DomainCertificatesCredential,
			kinds.DomainServer, kinds.DomainKeyName, kinds.DomainZone} {
			if fd, ok := kr.FieldByName(f.Name); ok {
				if _, was := pd.row.Old[fd.ID]; was {
					changed = append(changed, f.Name)
				}
			}
		}
		if len(changed) > 0 {
			line := fmt.Sprintf("the DNS set-up changes (%s): the controller self-checks it at once after the change, and a failure opens R0401 on the domain", strings.Join(changed, ", "))
			if certs, err := e.v.ByIndex(e.k.Certificate.Kind, kinds.StrValue(pd.row.ID.String())); err == nil {
				for _, c := range certs {
					if c.State == store.Live && view.Str(e.k.Certificate, c, "renew_at") != "" {
						line += fmt.Sprintf("; the current certificate stays until %s, and its renewal at %s works only with the new set-up",
							view.Str(e.k.Certificate, c, "not_after"), view.Str(e.k.Certificate, c, "renew_at"))
					}
				}
			}
			e.lines["domain/"+name] = append(e.lines["domain/"+name], line)
		}
	}
	return nil
}

// checkClusterDomain checks a domain whose certificates are "cluster", the cluster's own domain
// (first-fifteen-minutes.md, decisions 1 and 2): there is one, its name ends in .internal, and
// plan says what its certificates are and what they are not. The route authority's root is
// made for the domain's name, so a renamed domain is a new root, and plan says so.
func (e *edge) checkClusterDomain(pd *pending, d string, doms []store.Object) error {
	name := pd.row.Name
	if !strings.HasSuffix(d, derive.ClusterDomainSuffix) {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "certificates",
			Message: fmt.Sprintf("certificates: cluster needs a domain under %s, the name reserved for private use, so that the cluster's root never vouches for a name held in public DNS; %s is not under it: use a name such as home%s, or certificates: dns-challenge for a domain you hold",
				derive.ClusterDomainSuffix, d, derive.ClusterDomainSuffix)})
	}
	for _, other := range doms {
		if other.Name != name && view.FStr(e.dom, other, kinds.DomainCertificates) == "cluster" {
			e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "certificates",
				Message: fmt.Sprintf("domain %s (%s) already has certificates: cluster; the cluster has one domain of its own, and its root vouches for that domain alone",
					other.Name, view.FStr(e.dom, other, kinds.DomainName))})
		}
	}
	lines := derive.ClusterDomainLines(d)
	becomes := pd.row.Op == entry.Insert // the domain is the cluster's own from this changeset on
	if pd.row.Op == entry.Update {
		if fd, ok := pd.kr.FieldByName(kinds.DomainName.Name); ok {
			if _, was := pd.row.Old[fd.ID]; was {
				becomes = true
				lines = append(lines, fmt.Sprintf("the domain's name changes to %s: the route authority's root changes with it, every device that trusts the old root must trust the new one, and the old root vouches for nothing the cluster serves", d))
			}
		}
		if fd, ok := pd.kr.FieldByName(kinds.DomainCertificates.Name); ok {
			if _, was := pd.row.Old[fd.ID]; was {
				becomes = true
				lines = append(lines, "the domain's certificates change to cluster: controller:certificates issues the route authority's certificate at once, and routes under the domain must say certificate: cluster")
			}
		}
	}
	e.lines["domain/"+name] = append(e.lines["domain/"+name], lines...)
	if !becomes {
		return nil
	}
	// No route gets the route authority's certificate without saying so. A route already
	// stored whose host the domain's certificate would now name was declared under another
	// domain, or under none, so it did not say certificate: cluster (R0215 refuses that outside
	// the cluster's own domain): the change is refused until such routes are gone. A route in
	// this changeset is checked by checkRoute against the domain as the changeset leaves it.
	names, err := e.domainNames(false)
	if err != nil {
		return err
	}
	routes, err := e.allRoutes()
	if err != nil {
		return err
	}
	var held []string
	for _, r := range routes {
		if _, here := e.byName[[2]string{"route", strings.TrimPrefix(r.path, e.t.Path+"/")}]; here && strings.HasPrefix(r.path, e.t.Path+"/") {
			continue
		}
		if under, covered := derive.CertificateFor(r.host, names); covered && under == d {
			held = append(held, fmt.Sprintf("%s (%s)", r.path, r.host))
		}
	}
	if len(held) > 0 {
		e.reject(kinds.Rejection{Code: kinds.CodeRange, Object: name, Field: "certificates",
			Message: fmt.Sprintf("routes %s are under %s and were not declared with certificate: cluster; a route gets the cluster's route authority only by saying so: delete them, make the domain the cluster's own, then declare them again with certificate: \"cluster\"",
				strings.Join(held, ", "), d)})
	}
	return nil
}

// keptRecords lists the records controller:records keeps for a domain, as "A host -> value".
func (e *edge) keptRecords(domain ident.ID, host string) []string {
	recs, err := e.v.ByIndex(e.k.DNSRecord.Kind, kinds.StrValue(domain.String()))
	if err != nil {
		return nil
	}
	var out []string
	for _, r := range recs {
		if r.State == store.Live && view.Str(e.k.DNSRecord, r, "status") == "kept" && (host == "" || view.Str(e.k.DNSRecord, r, "host") == host) {
			out = append(out, fmt.Sprintf("%s %s -> %s", view.Str(e.k.DNSRecord, r, "type"), view.Str(e.k.DNSRecord, r, "host"), view.Str(e.k.DNSRecord, r, "value")))
		}
	}
	slices.Sort(out)
	return out
}

// recordLine is a route's plan line for its DNS record. Under the cluster's own domain there is
// none: no DNS holds a name under it, and the route's lines say how a device finds it.
func (e *edge) recordLine(host string, dom store.Object, address string) string {
	if dom.ID.IsZero() || view.FStr(e.dom, dom, kinds.DomainCertificates) == "cluster" {
		return ""
	}
	if view.FStr(e.dom, dom, kinds.DomainRecords) != "dns" {
		return fmt.Sprintf("record: none written; domain %s has no records half, so DNS must already answer %s with %s (a record or a wildcard the owner keeps)", dom.Name, host, address)
	}
	method := view.FStr(e.dom, dom, kinds.DomainRecordsDNS)
	if method == "" {
		method = view.FStr(e.dom, dom, kinds.DomainDNS)
	}
	zone := view.FStr(e.dom, dom, kinds.DomainZone)
	if zone == "" {
		zone = view.FStr(e.dom, dom, kinds.DomainName)
	}
	t := "A"
	if strings.Contains(address, ":") {
		t = "AAAA"
	}
	return fmt.Sprintf("record: %s %s -> %s, TTL %d s, written in zone %s through %s by domain %s; with its ownership record at _nextgen.%[2]s; removed when the route goes or moves; if the name already holds a record the cluster did not write, of any type, that record is left alone and R0213 opens",
		t, host, address, int(dnswrite.RecordTTL.Seconds()), zone, method, dom.Name)
}

func fieldAt(f []string, i int) string {
	if i < len(f) {
		return f[i]
	}
	return ""
}
