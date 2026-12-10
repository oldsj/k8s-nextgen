package admission

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
	"github.com/oldsj/k8s-nextgen/internal/view"
)

// Actors and grants (foundation slice 1). Every writer, agent, actor and controller in an
// entry is an actor object's identity. A token's principal carries its identity from the
// token file; a controller's and the release's are the seed's, found here by name.

const (
	CodeEnrolOnly  = "P0402" // actors and grants are written by enrolment only
	CodeNotFor     = "P0704" // an approval applied by an actor it is not for
	CodeSecretOnly = "P0403" // secret objects are written by secret set only
	CodeNodeNamed  = "A0105" // node remove, while an object refers to the node
)

// resolve gives p its actor identity if it has none: a controller's or the release's, from
// the seed's actor objects. A token's principal has one already.
func (a *Admitter) resolve(v store.View, p authz.Principal) (authz.Principal, error) {
	if !p.ID.IsZero() {
		return p, nil
	}
	typ, name := "", ""
	switch {
	case p.Controller != "":
		typ, name = kinds.ActorController, strings.TrimPrefix(p.Controller, "controller:")
	case p.Release:
		typ, name = kinds.ActorRelease, kinds.ReleaseActor
	default:
		return p, fmt.Errorf("admission: %s has no actor identity", p.Actor())
	}
	key := typ + "/" + name
	a.mu.Lock()
	id, ok := a.seeded[key]
	a.mu.Unlock()
	if !ok {
		actors, err := v.Actors()
		if err != nil {
			return p, err
		}
		for _, x := range actors {
			if x.Type == typ && x.Display == name && x.State == store.Live {
				id, ok = x.ID, true
			}
		}
		if !ok {
			return p, fmt.Errorf("admission: the seed has no %s actor %q", typ, name)
		}
		a.mu.Lock()
		a.seeded[key] = id
		a.mu.Unlock()
	}
	p.ID = id
	return p, nil
}

// ControllerID is a controller's actor identity, for filters by controller name.
func (a *Admitter) ControllerID(v store.View, name string) (ident.ID, error) {
	p, err := a.resolve(v, authz.Principal{Controller: name})
	return p.ID, err
}

// Enrol makes the actors and grants in the store match the token file: one changeset per new
// actor with its grants, one per actor whose roles changed, and one retiring the actors whose
// lines are gone, grants first. The release's actor writes them all. It runs after the seed
// and before the API serves. It returns one line per changeset, for the server's log.
//
// A node's line also puts its node object (plans/typed-references.md, decision 11): named by
// the node name, in the root, with actor its actor's identity, in the actor's own changeset.
// It is put when there is no live one of that name, or when its actor differs (a new token
// made a new actor). Enrolment never retires a node object, so no reference to one can make
// enrolment fail, and so no gateway can keep a server from starting; `node remove` retires it
// (RetireNode). A node name that is not an object name (it holds '.' or '_') gets no node
// object, and enrolment says so in its log.
func (a *Admitter) Enrol(ctx context.Context, lines []authz.Line) ([]string, error) {
	rel := authz.Principal{Release: true}
	type want struct {
		id, forID ident.ID
		typ, name string
		roles     []string
	}
	wants := map[ident.ID]*want{}
	var order []ident.ID
	add := func(w *want) {
		if x, ok := wants[w.id]; ok {
			for _, r := range w.roles {
				if !slices.Contains(x.roles, r) {
					x.roles = append(x.roles, r)
				}
			}
			return
		}
		wants[w.id] = w
		order = append(order, w.id)
	}
	for _, l := range lines {
		if l.Type == "agent" {
			// An agent's person is an actor even with no token of their own; they get no role.
			add(&want{id: l.For, typ: kinds.ActorPerson, name: l.Person})
		}
		roles := slices.Clone(l.Roles)
		if l.Tenant != "" && l.Tenant != kinds.RootTenant {
			for i := range roles {
				roles[i] += "@" + l.Tenant
			}
		}
		add(&want{id: l.ID, forID: l.For, typ: l.Type, name: l.Name, roles: roles})
	}
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return nil, err
	}
	actors, err := v.Actors()
	if err != nil {
		v.Close()
		return nil, err
	}
	grants, err := v.Grants()
	root, rerr := v.Tenant(kinds.RootTenant)
	if err != nil {
		v.Close()
		return nil, err
	}
	if rerr != nil {
		v.Close()
		return nil, rerr
	}
	nodeObj, err := liveNodes(v, root)
	if err != nil {
		v.Close()
		return nil, err
	}
	// A role is held on a tenant: "admin" on the root, "admin@root/demo" below it (a token
	// line's tenant, plans/stage3.md slice 2). Below the root, each path is resolved to its
	// tenant here; a tenant that does not exist yet gets its grant at a later enrolment.
	var log []string
	tenantOf := map[string]ident.ID{}
	for _, id := range order {
		w := wants[id]
		kept := w.roles[:0]
		for _, r := range w.roles {
			_, path, below := strings.Cut(r, "@")
			if below {
				if _, ok := tenantOf[path]; !ok {
					t, err := v.Tenant(path)
					if errors.Is(err, store.ErrNotFound) {
						log = append(log, fmt.Sprintf("enrolment: the grant %s for %s %s waits: there is no tenant %s yet", r, w.typ, w.name, path))
						continue
					}
					if err != nil {
						v.Close()
						return nil, err
					}
					tenantOf[path] = t.ID
				}
			}
			kept = append(kept, r)
		}
		w.roles = kept
	}
	rolesOf := map[ident.ID][]string{}
	for _, g := range grants {
		r := g.Role
		if g.Tenant != root.ID {
			path := g.Tenant.String()
			if t, err := v.TenantByID(g.Tenant); err == nil {
				path = t.Path
				tenantOf[path] = g.Tenant
			}
			r += "@" + path
		}
		rolesOf[g.Actor] = append(rolesOf[g.Actor], r)
	}
	v.Close()
	have := map[ident.ID]store.Actor{}
	for _, x := range actors {
		have[x.ID] = x
	}
	// on is the tenant a role is held on; a grant's name is its role and actor, and below the
	// root its tenant's identity too.
	on := func(r string) (string, ident.ID) {
		role, path, below := strings.Cut(r, "@")
		if !below {
			return role, root.ID
		}
		if id, ok := tenantOf[path]; ok {
			return role, id
		}
		id, _ := ident.Parse(path) // a grant whose tenant is gone shows its identity
		return role, id
	}
	grantName := func(r string, actor ident.ID) string {
		role, t := on(r)
		if t == root.ID {
			return role + "-" + actor.String()
		}
		// A name holds 63 characters: the tenant identity's last 12 digits, its random part.
		ts := t.String()
		return role + "-" + actor.String() + "-" + ts[len(ts)-12:]
	}
	str := func(s string) json.RawMessage { b, _ := json.Marshal(s); return b }
	grantPut := func(actor ident.ID, r string) Change {
		role, t := on(r)
		return Change{Op: "put", Kind: "grant", Name: grantName(r, actor), Fields: map[string]json.RawMessage{
			"actor": str(actor.String()), "tenant": str(t.String()), "role": str(role)}}
	}
	apply := func(what string, cs Changeset) error {
		res, err := a.Apply(ctx, rel, ApplyRequest{Tenant: kinds.RootTenant, Changeset: &cs})
		if err != nil {
			return fmt.Errorf("enrolment: %s: %w", what, err)
		}
		log = append(log, fmt.Sprintf("enrolled: %s (changeset %s at index %s)", what, res.Changeset, res.Index))
		return nil
	}
	for _, id := range order {
		w := wants[id]
		x, ok := have[id]
		if ok && x.State != store.Live {
			return log, fmt.Errorf("enrolment: the token file names actor %s (%s), which is retired; make its token again", id, w.name)
		}
		var cs Changeset
		if !ok {
			fields := map[string]json.RawMessage{"display": str(w.name), "type": str(w.typ)}
			if !w.forID.IsZero() {
				fields["for"] = str(w.forID.String())
			}
			cs.Changes = append(cs.Changes, Change{Op: "put", Kind: "actor", Name: id.String(), ID: id, Fields: fields})
		}
		for _, r := range w.roles {
			if !slices.Contains(rolesOf[id], r) {
				cs.Changes = append(cs.Changes, grantPut(id, r))
			}
		}
		for _, r := range rolesOf[id] {
			if !slices.Contains(w.roles, r) {
				cs.Changes = append(cs.Changes, Change{Op: "delete", Kind: "grant", Name: grantName(r, id)})
			}
		}
		if w.typ == kinds.ActorNode && nodeObj != nil {
			switch {
			case !kinds.ValidName(w.name):
				log = append(log, fmt.Sprintf("enrolment: node %s gets no node object: its name is not an object name (lower-case letters, digits and inner hyphens, at most 63), so no gateway can refer to it", w.name))
			case nodeObj[w.name] != id.String():
				cs.Changes = append(cs.Changes, Change{Op: "put", Kind: "node", Name: w.name, Fields: map[string]json.RawMessage{"actor": str(id.String())}})
			}
		}
		if len(cs.Changes) == 0 {
			continue
		}
		if err := apply(fmt.Sprintf("%s %s %s, roles %v", w.typ, w.name, id, w.roles), cs); err != nil {
			return log, err
		}
	}
	var gone Changeset
	var names []string
	for _, x := range actors {
		if x.State != store.Live || wants[x.ID] != nil {
			continue
		}
		switch x.Type {
		case kinds.ActorPerson, kinds.ActorAgent, kinds.ActorNode:
		default:
			continue // the release's actor and the controllers are the seed's
		}
		for _, r := range rolesOf[x.ID] {
			gone.Changes = append(gone.Changes, Change{Op: "delete", Kind: "grant", Name: grantName(r, x.ID)})
		}
		names = append(names, x.Type+" "+x.Display)
	}
	for _, x := range actors {
		if x.State == store.Live && wants[x.ID] == nil && (x.Type == kinds.ActorPerson || x.Type == kinds.ActorAgent || x.Type == kinds.ActorNode) {
			gone.Changes = append(gone.Changes, Change{Op: "delete", Kind: "actor", Name: x.ID.String()})
		}
	}
	if len(gone.Changes) > 0 {
		if err := apply("retired "+strings.Join(names, ", "), gone); err != nil {
			return log, err
		}
	}
	return log, nil
}

// liveNodes is each live node object in the root by name, with its actor; nil if this
// release has no node kind.
func liveNodes(v store.View, root store.Tenant) (map[string]string, error) {
	kr, err := v.Kind(root.ID, "node")
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	objs, err := store.ListAll(v, root.ID, kr.Kind)
	if err != nil {
		return nil, err
	}
	out := map[string]string{}
	for _, o := range objs {
		if o.State == store.Live {
			out[o.Name] = view.FStr(kr, o, kinds.NodeActor)
		}
	}
	return out, nil
}

// NodeReferrers names each live object that refers to the live node object name, as "KIND
// NAME" with " in TENANT" below the root, for `node remove`'s refusal (A0105). None if there is
// no such node object.
func (a *Admitter) NodeReferrers(ctx context.Context, name string) ([]string, error) {
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return nil, err
	}
	defer v.Close()
	root, err := v.Tenant(kinds.RootTenant)
	if err != nil {
		return nil, err
	}
	kr, err := v.Kind(root.ID, "node")
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	o, err := v.Object(root.ID, kr.Kind, name)
	if errors.Is(err, store.ErrNotFound) {
		return nil, nil
	}
	if err != nil {
		return nil, err
	}
	refs, err := v.Referrers(o.ID)
	if err != nil {
		return nil, err
	}
	var out []string
	for _, r := range refs {
		if r.From.State != store.Live {
			continue
		}
		fkr, err := v.KindRev(r.From.KindRev)
		if err != nil {
			return nil, err
		}
		s := fkr.Name + " " + r.From.Name
		if r.From.Tenant != root.ID {
			if t, err := v.TenantByID(r.From.Tenant); err == nil {
				s += " in " + t.Path
			}
		}
		if !slices.Contains(out, s) {
			out = append(out, s)
		}
	}
	return out, nil
}

// RetireNode retires the live node object name, in a changeset of the release's actor: the
// last step of `node remove` but one, after enrolment has retired its actor. The changeset
// goes through admission, so a reference made since NodeReferrers read refuses it by the one
// rule (P0301, a *Rejected), and nothing is retired. It says whether there was a live node
// object, and gives a line for the server's log.
func (a *Admitter) RetireNode(ctx context.Context, name string) (bool, string, error) {
	v, err := a.s.Read(ctx, a.o.Budget)
	if err != nil {
		return false, "", err
	}
	root, err := v.Tenant(kinds.RootTenant)
	var live map[string]string
	if err == nil {
		live, err = liveNodes(v, root)
	}
	v.Close()
	if err != nil {
		return false, "", err
	}
	if _, ok := live[name]; !ok {
		return false, "", nil
	}
	cs := Changeset{Changes: []Change{{Op: "delete", Kind: "node", Name: name}}}
	res, err := a.Apply(ctx, authz.Principal{Release: true}, ApplyRequest{Tenant: kinds.RootTenant, Changeset: &cs})
	if err != nil {
		return false, "", err
	}
	return true, fmt.Sprintf("retired node object %s (changeset %s at index %s)", name, res.Changeset, res.Index), nil
}

// proposer finds the person an approval is for, by the name their token gives. It is
// refused if no live person has that name, or more than one does.
func proposer(v store.View, name string) (ident.ID, error) {
	actors, err := v.Actors()
	if err != nil {
		return ident.ID{}, err
	}
	var found []ident.ID
	for _, x := range actors {
		if x.State == store.Live && x.Type == kinds.ActorPerson && x.Display == name {
			found = append(found, x.ID)
		}
	}
	switch len(found) {
	case 1:
		return found[0], nil
	case 0:
		return ident.ID{}, reject(CodeNotFor, name, "there is no enrolled person %s to approve for", name)
	}
	return ident.ID{}, reject(CodeNotFor, name, "%d enrolled persons are named %s", len(found), name)
}
