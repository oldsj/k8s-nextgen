package entry

import (
	"encoding/json"
	"fmt"
	"sort"
	"strconv"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// Names resolves what an entry names by identity and already exists in the store. Canonical
// looks in the entry itself first, for kinds, kind revisions and tenants it creates.
type Names interface {
	KindRev(id ident.ID) (kinds.KindRev, bool)
	KindName(kind ident.ID) (string, bool) // by the kind object's identity
	TenantPath(id ident.ID) (string, bool) // "root/demo"
}

// MapNames is Names over maps, for the in-memory seed and for tests.
type MapNames struct {
	KindRevs map[ident.ID]kinds.KindRev
	Tenants  map[ident.ID]string
}

func (m MapNames) KindRev(id ident.ID) (kinds.KindRev, bool) { kr, ok := m.KindRevs[id]; return kr, ok }
func (m MapNames) TenantPath(id ident.ID) (string, bool)     { p, ok := m.Tenants[id]; return p, ok }
func (m MapNames) KindName(kind ident.ID) (string, bool) {
	for _, kr := range m.KindRevs {
		if kr.Kind == kind {
			return kr.Name, true
		}
	}
	return "", false
}

// Canonical returns the canonical diff of e's rows, refs and resolves, and its SHA-256. It is
// what an approval binds to. It is derived from the entry, never from the plan's display, so
// what was approved is what the leader proposes.
//
// It holds, for each declared object in (tenant, kind, name) order: the op, the kind's
// identity and kind revision, the object's identity or "new", and each changed field by
// identity with its old and new value after defaults; and each reference the object now holds,
// with its target as {"id": ...}, "unresolved" or {"new": name}. Then the waiting references
// the entry resolves, the policies in force ([] in stage 1) and the checks ("passed": the
// entry would not exist otherwise).
//
// It leaves out revisions, log indexes, timestamps, new identities, rows of decision kinds
// (outcomes the leader opens) and tombstone rows (the leader's, for a delete nothing holds),
// so unrelated writes do not change it.
func Canonical(e *Entry, names Names) (json.RawMessage, Hash, error) {
	newIDs := map[ident.ID]string{} // identities this entry creates, with their names
	krs := map[ident.ID]kinds.KindRev{}
	kindNames := map[ident.ID]string{}
	for _, kr := range e.KindRevs {
		newIDs[kr.ID] = kr.Name
		krs[kr.ID] = kr
		kindNames[kr.Kind] = kr.Name
	}
	for _, r := range e.Rows {
		if r.Op == Insert {
			newIDs[r.ID] = r.Name
		}
	}
	kindRev := func(id ident.ID) (kinds.KindRev, error) {
		if kr, ok := krs[id]; ok {
			return kr, nil
		}
		if kr, ok := names.KindRev(id); ok {
			return kr, nil
		}
		return kinds.KindRev{}, fmt.Errorf("canonical diff: no kind revision %s", id)
	}
	kindName := func(id ident.ID) (string, error) {
		if n, ok := kindNames[id]; ok {
			return n, nil
		}
		if n, ok := names.KindName(id); ok {
			return n, nil
		}
		return "", fmt.Errorf("canonical diff: no kind %s", id)
	}
	tenantPath := func(id ident.ID) (string, error) {
		if p, ok := names.TenantPath(id); ok {
			return p, nil
		}
		for _, r := range e.Rows { // a tenant this entry creates
			kr, err := kindRev(r.KindRev)
			if err != nil || kr.Name != "tenant" || r.ID != id {
				continue
			}
			if r.Tenant == r.ID {
				return r.Name, nil // the root tenant's tenant is itself
			}
			if p, ok := names.TenantPath(r.Tenant); ok {
				return p + "/" + r.Name, nil
			}
		}
		return "", fmt.Errorf("canonical diff: no tenant %s", id)
	}
	idOrNew := func(id ident.ID) any {
		if _, ok := newIDs[id]; ok {
			return "new"
		}
		return id.String()
	}

	type obj struct {
		tenant, kind, name string
		m                  map[string]any
	}
	var objs []obj
	byID := map[ident.ID]map[string]any{}
	for _, r := range e.Rows {
		kr, err := kindRev(r.KindRev)
		if err != nil {
			return nil, Hash{}, err
		}
		// A tombstone in a changeset's entry is the leader's, as an outcome is: whether a
		// delete also retires its object depends on what holds it at commit, so an approved
		// delete is the same diff either way.
		if kr.Class == kinds.Decision || r.Op == Tombstone {
			continue
		}
		tp, err := tenantPath(r.Tenant)
		if err != nil {
			return nil, Hash{}, err
		}
		fields := map[string]any{}
		for id, v := range r.Set {
			fd := map[string]any{"new": v}
			if old, ok := r.Old[id]; ok {
				fd["old"] = old
			}
			fields[strconv.FormatUint(uint64(id), 10)] = fd
		}
		m := map[string]any{
			"op": r.Op, "tenant": tp, "kind": kr.Name, "kind_id": idOrNew(kr.Kind),
			"kind_rev": idOrNew(kr.ID), "name": r.Name, "id": idOrNew(r.ID), "fields": fields,
		}
		objs = append(objs, obj{tp, kr.Name, r.Name, m})
		byID[r.ID] = m
	}
	for _, rs := range e.Refs {
		m, ok := byID[rs.From]
		if !ok {
			return nil, Hash{}, fmt.Errorf("canonical diff: references from %s, which no row writes", rs.From)
		}
		refs, _ := m["refs"].([]any)
		for _, r := range rs.Refs {
			tp, err := tenantPath(r.Tenant)
			if err != nil {
				return nil, Hash{}, err
			}
			kn, err := kindName(r.Kind)
			if err != nil {
				return nil, Hash{}, err
			}
			var to any = "unresolved"
			if !r.Target.IsZero() {
				if n, ok := newIDs[r.Target]; ok {
					to = map[string]any{"new": n}
				} else {
					to = map[string]any{"id": r.Target.String()}
				}
			}
			refs = append(refs, map[string]any{"field": rs.Field, "pos": r.Pos,
				"tenant": tp, "kind": kn, "name": r.Name, "to": to})
		}
		sort.SliceStable(refs, func(i, j int) bool {
			a, b := refs[i].(map[string]any), refs[j].(map[string]any)
			if a["field"] != b["field"] {
				return a["field"].(kinds.FieldID) < b["field"].(kinds.FieldID)
			}
			return a["pos"].(int) < b["pos"].(int)
		})
		m["refs"] = refs
	}
	sort.Slice(objs, func(i, j int) bool {
		a, b := objs[i], objs[j]
		if a.tenant != b.tenant {
			return a.tenant < b.tenant
		}
		if a.kind != b.kind {
			return a.kind < b.kind
		}
		return a.name < b.name
	})
	objects := make([]any, 0, len(objs))
	for _, o := range objs {
		objects = append(objects, o.m)
	}

	res := append([]Resolve(nil), e.Resolves...)
	sort.Slice(res, func(i, j int) bool {
		a, b := res[i], res[j]
		if c := a.From.Compare(b.From); c != 0 {
			return c < 0
		}
		if a.Field != b.Field {
			return a.Field < b.Field
		}
		return a.Pos < b.Pos
	})
	resolves := make([]any, 0, len(res))
	for _, r := range res {
		n, ok := newIDs[r.Target]
		var to any = map[string]any{"id": r.Target.String()}
		if ok {
			to = map[string]any{"new": n}
		}
		resolves = append(resolves, map[string]any{"from": r.From.String(), "field": r.Field, "pos": r.Pos, "to": to})
	}

	b, err := json.Marshal(map[string]any{
		"objects": objects, "resolves": resolves, "policies": []string{}, "checks": "passed",
	})
	if err != nil {
		return nil, Hash{}, err
	}
	return b, Sum(b), nil
}
