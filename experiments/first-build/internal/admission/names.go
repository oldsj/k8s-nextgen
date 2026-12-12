package admission

import (
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Names given to a tenant (plans/two-tenants.md, decision 11, slice G3 and its fix). A tenant
// object's hostnames are DNS suffixes, set where the tenant object lives, so by an admin of the
// parent. A host is under a suffix when it is the suffix or ends in "." and the suffix. Two
// names overlap when they are the same or one is under the other. A tenant's line is the
// tenant, the tenants above it and the tenants below it. At plan time, and again in the turn:
//
//   - R0217: a host under a suffix given to a tenant is routed only from that tenant or below.
//   - R0218: a tenant that has been given names, or sits below one that has, routes only under
//     them: under the names of every tenant at or above it that has some.
//   - R0219, three rules on a tenant object's names:
//     1. a name given to a tenant overlaps no name given to a tenant outside its line;
//     2. a name given to a tenant lies under one given to its parent, or, when the parent has
//        none, to the nearest tenant above with some; below the root's children with none
//        above, any name may be given;
//     3. when a tenant's names change, every name given to a tenant below it still lies under
//        one of them: narrowing them, or taking them all back, is refused while a tenant below
//        holds a name they would no longer cover.
//   - R0220: a name is not given while another tenant's live route sits under it.
//
// With nothing set, nothing changes: a tenant given no names, below none that has some, routes
// any free host. The root's own tenant object is not read: the root is never given names.
//
// Reads. A changeset that puts a route or changes a tenant's names walks every tenant once,
// reading each tenant object, one row each, within the turn's read budget; a name given also
// reads every live route in the cluster, to find one under it. Nothing is read for a changeset
// that does neither.
//
// What a refusal names. R0217, to a token that may read the tenant holding the name, names
// that tenant and the most particular name the host is under. To a token that may not, it
// names the outermost tenant holding a name the host is under, and that name, only when that
// tenant's object lives in a tenant at or above the token's line (it is a sibling of the
// token's tenant or of one above it): knowing who holds a name is what lets a person ask for
// it. Otherwise it names no tenant and no name. Rule 1 names nothing of the other line. Rule 3
// names the tenant below and its name: both are in the writer's line. R0220 names the route
// and its tenant only when the writer's token may read that tenant; otherwise it says "a route
// in another tenant".

// givenName is one name given to a tenant, after the changeset.
type givenName struct {
	suffix string
	tenant store.Tenant
}

// nameTree is every tenant and the names given to it, after the changeset.
type nameTree struct {
	tenants []store.Tenant
	given   map[ident.ID][]string
	all     []givenName
}

// under says whether host is the suffix or a name below it.
func under(host, suffix string) bool {
	return host == suffix || strings.HasSuffix(host, "."+suffix)
}

func underAny(host string, suffixes []string) bool {
	return slices.ContainsFunc(suffixes, func(s string) bool { return under(host, s) })
}

// inLine says whether tenant paths x and y are in one line: one is at or below the other.
func inLine(x, y string) bool { return authz.Within(x, y) || authz.Within(y, x) }

// parentPath is the path of the tenant a tenant's object lives in.
func parentPath(path string) string {
	if i := strings.LastIndexByte(path, '/'); i >= 0 {
		return path[:i]
	}
	return path
}

// linePath is the writer's token's line; the root's when the writer has none.
func (r *refResolver) linePath() string {
	if r.line == "" {
		return authz.RootPath
	}
	return r.line
}

// sees says whether the writer's token may read tenant path: it is at or below the token's line.
func (r *refResolver) sees(path string) bool { return authz.Within(path, r.linePath()) }

// beside says whether a refusal may name tenant path to the writer's token though the token
// may not read it: the tenant's object lives in a tenant at or above the token's line.
func (r *refResolver) beside(path string) bool { return authz.Within(r.linePath(), parentPath(path)) }

// hostnames is a tenant object's names.
func hostnames(kr kinds.KindRev, o store.Object) []string {
	var hs []string
	view.FJSON(kr, o, kinds.TenantHostnames, &hs)
	return hs
}

// checkNames applies decision 11's rules to the routes and the tenant objects the changeset
// puts in tenant t.
func checkNames(v store.View, t store.Tenant, rr *refResolver, objs []*pending, add func(kinds.Rejection)) error {
	// giving: the tenant objects whose names the changeset sets to some; changing: those that
	// exist and whose names it changes, to some or to none.
	var routes, giving, changing []*pending
	for _, pd := range objs {
		if pd.newKR != nil || (pd.row.Op != entry.Insert && pd.row.Op != entry.Update) {
			continue
		}
		switch pd.kr.Name {
		case "route":
			routes = append(routes, pd)
		case "tenant":
			if pd.row.ID == rr.root.ID {
				continue
			}
			f, ok := pd.kr.FieldByName(kinds.TenantHostnames.Name)
			if _, set := pd.row.Set[f.ID]; !ok || !set {
				continue
			}
			if len(hostnames(pd.kr, pd.object())) > 0 {
				giving = append(giving, pd)
			}
			if pd.row.Op == entry.Update {
				changing = append(changing, pd)
			}
		}
	}
	if len(routes) == 0 && len(giving) == 0 && len(changing) == 0 {
		return nil
	}
	nt, err := walkNames(v, t, rr, objs)
	if err != nil {
		return err
	}
	chain, err := rr.above()
	if err != nil {
		return err
	}
	// The tenants at or above t that may hold names, nearest first: the root never does.
	up := slices.DeleteFunc(append([]store.Tenant{t}, chain...), func(x store.Tenant) bool { return x.ID == rr.root.ID })

	if len(routes) > 0 {
		rk, err := v.Kind(rr.root.ID, "route")
		if err != nil {
			return err
		}
		for _, pd := range routes {
			host := view.FStr(pd.kr, pd.object(), kinds.RouteHost)
			if host == "" {
				continue
			}
			// R0217: of the names the host is under, given to a tenant t is not at or below,
			// the most particular and the outermost.
			var inner, outer *givenName
			for i, g := range nt.all {
				if !under(host, g.suffix) || authz.Within(t.Path, g.tenant.Path) {
					continue
				}
				if inner == nil || len(g.suffix) > len(inner.suffix) {
					inner = &nt.all[i]
				}
				if outer == nil || len(g.suffix) < len(outer.suffix) {
					outer = &nt.all[i]
				}
			}
			if inner != nil {
				switch {
				case rr.sees(inner.tenant.Path):
					refuseDeclared(rk, pd.row.Name, "host", "R0217", map[string]string{"host": host, "suffix": inner.suffix, "tenant": inner.tenant.Path}, add)
				case rr.beside(outer.tenant.Path):
					refuseDeclared(rk, pd.row.Name, "host", "R0217", map[string]string{"host": host, "suffix": outer.suffix, "tenant": outer.tenant.Path}, add)
				default:
					add(kinds.Rejection{Code: "R0217", Object: pd.row.Name, Field: "host",
						Message: fmt.Sprintf("%s is under a name given to another tenant", host),
						Help:    "choose a host that is not under a name given to another tenant"})
				}
				continue
			}
			// R0218: the nearest tenant at or above t whose names do not cover the host.
			for _, y := range up {
				names := nt.given[y.ID]
				if len(names) == 0 || underAny(host, names) {
					continue
				}
				who := t.Path
				if rr.sees(y.Path) {
					who = y.Path
				}
				refuseDeclared(rk, pd.row.Name, "host", "R0218", map[string]string{"host": host, "tenant": who, "suffixes": jsonList(names)}, add)
				break
			}
		}
	}

	for _, pd := range giving {
		child := childPath(t, pd.row.Name)
		names := hostnames(pd.kr, pd.object())
		var old []string
		if pd.row.Op == entry.Update {
			f, _ := pd.kr.FieldByName(kinds.TenantHostnames.Name)
			cur := pd.object()
			cur.Fields = map[kinds.FieldID]kinds.Value{f.ID: pd.row.Old[f.ID]}
			old = hostnames(pd.kr, cur)
		}
		// Rule 2: the names that apply to the parent: its own, or the nearest tenant's above it.
		var holder store.Tenant
		var applies []string
		for _, y := range up {
			if ns := nt.given[y.ID]; len(ns) > 0 {
				holder, applies = y, ns
				break
			}
		}
		for i, s := range names {
			if slices.Contains(old, s) {
				continue // given before: this changeset does not give it
			}
			field := fmt.Sprintf("hostnames[%d]", i)
			if len(applies) > 0 && !underAny(s, applies) {
				if holder.ID == t.ID {
					refuseDeclared(pd.kr, pd.row.Name, field, "R0219", map[string]string{"suffix": s, "tenant": child, "parent": holder.Path, "given": jsonList(applies)}, add)
				} else { // the declared words say "the parent"; the holder is further up
					add(kinds.Rejection{Code: "R0219", Object: pd.row.Name, Field: field,
						Message: fmt.Sprintf("%s is not under a name given to tenant %s, the nearest tenant above tenant %s that has names\nthe names given to %s: %s", s, holder.Path, child, holder.Path, strings.Join(applies, ", ")),
						Help:    fmt.Sprintf("give tenant %s a name under one given to %s", child, holder.Path)})
				}
				continue
			}
			// Rule 1: no tenant outside the child's line holds a name that overlaps s. The
			// refusal names nothing of that tenant: not it, not its name, not which way they
			// overlap.
			if slices.ContainsFunc(nt.all, func(g givenName) bool {
				return !inLine(g.tenant.Path, child) && (under(s, g.suffix) || under(g.suffix, s))
			}) {
				add(kinds.Rejection{Code: "R0219", Object: pd.row.Name, Field: field,
					Message: fmt.Sprintf("%s overlaps a name given to another tenant", s),
					Help:    fmt.Sprintf("give tenant %s another name: no name may be the same as, under or above one given to a tenant that is neither above it nor below it", child)})
			}
			// R0220.
			route, in, err := routeUnder(v, rr, nt, t, objs, s, child)
			if err != nil {
				return err
			}
			switch {
			case route == "":
			case rr.sees(in):
				refuseDeclared(pd.kr, pd.row.Name, field, "R0220", map[string]string{"suffix": s, "route": route, "tenant": in}, add)
			default:
				add(kinds.Rejection{Code: "R0220", Object: pd.row.Name, Field: field,
					Message: fmt.Sprintf("a route in another tenant is live under %s", s),
					Help:    "give a narrower name, or ask whoever writes that tenant's routes to move theirs"})
			}
		}
	}

	// Rule 3: a tenant whose names change still covers every name given to a tenant below it.
	// Those tenants are below the writer's line's tenant t, so the refusal names them.
	for _, pd := range changing {
		child := childPath(t, pd.row.Name)
		names := hostnames(pd.kr, pd.object())
		for _, x := range nt.tenants {
			if x.Path == child || !authz.Within(x.Path, child) {
				continue
			}
			for _, s := range nt.given[x.ID] {
				if underAny(s, names) {
					continue
				}
				msg := fmt.Sprintf("tenant %s holds %s, which would be under none of the names given to tenant %s\nthe names given to %s would be: %s", x.Path, s, child, child, strings.Join(names, ", "))
				if len(names) == 0 {
					msg = fmt.Sprintf("tenant %s holds %s, and tenant %s, above it, would hold no name", x.Path, s, child)
				}
				add(kinds.Rejection{Code: "R0219", Object: pd.row.Name, Field: "hostnames", Message: msg,
					Help: fmt.Sprintf("take %s from tenant %s first (whoever writes its object in tenant %s can), or keep a name for tenant %s that %s is under", s, x.Path, parentPath(x.Path), child, s)})
			}
		}
	}
	return nil
}

// walkNames reads every tenant below the root, and the names given to each after the
// changeset: a tenant object the changeset puts in t is read as it puts it.
func walkNames(v store.View, t store.Tenant, rr *refResolver, objs []*pending) (*nameTree, error) {
	tk, err := v.Kind(rr.root.ID, "tenant")
	if err != nil {
		return nil, err
	}
	puts := map[ident.ID]*pending{}
	for _, pd := range objs {
		if pd.kr.Name == "tenant" && pd.newKR == nil && (pd.row.Op == entry.Insert || pd.row.Op == entry.Update) {
			puts[pd.row.ID] = pd
		}
	}
	krs := map[ident.ID]kinds.KindRev{}
	nt := &nameTree{given: map[ident.ID][]string{}}
	seen := map[ident.ID]bool{}
	add := func(id ident.ID, parent store.Tenant, name string, hs []string) store.Tenant {
		x := store.Tenant{ID: id, Parent: parent.ID, Path: childPath(parent, name)}
		seen[id] = true
		nt.tenants = append(nt.tenants, x)
		if len(hs) > 0 {
			nt.given[id] = hs
			for _, s := range hs {
				nt.all = append(nt.all, givenName{suffix: s, tenant: x})
			}
		}
		return x
	}
	next := []store.Tenant{rr.root}
	for len(next) > 0 {
		p := next[0]
		next = next[1:]
		kids, err := store.ListAll(v, p.ID, tk.Kind)
		if err != nil {
			return nil, err
		}
		for _, k := range kids {
			if k.ID == p.ID || k.State != store.Live {
				continue
			}
			var hs []string
			if pd := puts[k.ID]; pd != nil {
				hs = hostnames(pd.kr, pd.object())
			} else {
				kr, ok := krs[k.KindRev]
				if !ok {
					if kr, err = v.KindRev(k.KindRev); err != nil {
						return nil, err
					}
					krs[k.KindRev] = kr
				}
				hs = hostnames(kr, k)
			}
			next = append(next, add(k.ID, p, k.Name, hs))
		}
	}
	// A tenant this changeset makes.
	for id, pd := range puts {
		if !seen[id] && pd.row.Op == entry.Insert {
			add(id, t, pd.row.Name, hostnames(pd.kr, pd.object()))
		}
	}
	return nt, nil
}

// routeUnder finds a live route under suffix s, after the changeset, in a tenant that is not
// child or below it: its name and its tenant's path, or "".
func routeUnder(v store.View, rr *refResolver, nt *nameTree, t store.Tenant, objs []*pending, s, child string) (string, string, error) {
	rk, err := v.Kind(rr.root.ID, "route")
	if err != nil {
		return "", "", err
	}
	// The routes this changeset puts or deletes, all in t.
	changed := map[string]bool{}
	for _, pd := range objs {
		if pd.kr.Name != "route" || pd.newKR != nil {
			continue
		}
		changed[pd.row.Name] = true
		if pd.row.Op == entry.Retire || authz.Within(t.Path, child) {
			continue
		}
		if under(view.FStr(pd.kr, pd.object(), kinds.RouteHost), s) {
			return pd.row.Name, t.Path, nil
		}
	}
	krs := map[ident.ID]kinds.KindRev{}
	for _, x := range append([]store.Tenant{rr.root}, nt.tenants...) {
		if authz.Within(x.Path, child) {
			continue
		}
		routes, err := store.ListAll(v, x.ID, rk.Kind)
		if err != nil {
			return "", "", err
		}
		for _, o := range routes {
			if o.State != store.Live || (x.ID == t.ID && changed[o.Name]) {
				continue
			}
			okr, ok := krs[o.KindRev]
			if !ok {
				if okr, err = v.KindRev(o.KindRev); err != nil {
					return "", "", err
				}
				krs[o.KindRev] = okr
			}
			if under(view.FStr(okr, o, kinds.RouteHost), s) {
				return o.Name, x.Path, nil
			}
		}
	}
	return "", "", nil
}
