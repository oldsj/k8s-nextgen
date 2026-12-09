package admission

import (
	"errors"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// refResolver resolves the references a changeset's objects hold, once each, by one rule: a
// name this changeset creates resolves to the new object; a name it deletes resolves to
// nothing; any other name to the live object of that kind in the tenant. The entry's
// reference sets are built from it, and so are the release's checks that read a reference's
// target (volumes.go, secrets.go), so a check and the stored reference cannot disagree
// (plans/typed-references.md, slice 2).
type refResolver struct {
	v       store.View
	t       store.Tenant
	creates map[nameKey]ident.ID
	deletes map[ident.ID]*pending
	kinds   map[string]kinds.KindRev
	done    map[*pending][]resolvedRef
}

// resolvedRef is one reference an object's values hold, as admission resolves it. ref.Target
// is zero when it is unresolved.
type resolvedRef struct {
	use  kinds.RefUse
	ref  entry.Ref
	plan RefPlan
}

func newRefResolver(v store.View, t store.Tenant, creates map[nameKey]ident.ID, deletes map[ident.ID]*pending) *refResolver {
	return &refResolver{v: v, t: t, creates: creates, deletes: deletes, kinds: map[string]kinds.KindRev{}, done: map[*pending][]resolvedRef{}}
}

func (r *refResolver) kind(name string) (kinds.KindRev, error) {
	if kr, ok := r.kinds[name]; ok {
		return kr, nil
	}
	kr, err := r.v.Kind(r.t.ID, name)
	if err != nil {
		return kinds.KindRev{}, err
	}
	r.kinds[name] = kr
	return kr, nil
}

// of is every reference pd's values hold after the change, resolved. A retiring object holds
// none. The answer is kept, so each reference is looked up once in an evaluation.
func (r *refResolver) of(pd *pending) ([]resolvedRef, error) {
	if got, ok := r.done[pd]; ok {
		return got, nil
	}
	var out []resolvedRef
	if pd.row.Op != entry.Retire && pd.newKR == nil {
		for _, u := range kinds.Refs(pd.kr, pd.vals) {
			tk, err := r.kind(u.Kind)
			if err != nil {
				return nil, fmt.Errorf("%s.%d: the referenced kind %s: %w", pd.row.Name, u.Field, u.Kind, err)
			}
			ref := entry.Ref{Pos: u.Pos, Kind: tk.Kind, Tenant: r.t.ID, Name: u.Name, Obl: entry.Dependency}
			rp := RefPlan{Object: pd.row.Name, Field: fieldName(pd.kr, u.Field), Pos: u.Pos, Key: u.Key, Target: u.Name, State: "unresolved"}
			if id, ok := r.creates[nameKey{tk.Kind, u.Name}]; ok {
				ref.Target, rp.State = id, "new"
			} else if o, err := r.v.Object(r.t.ID, tk.Kind, u.Name); err == nil {
				if r.deletes[o.ID] == nil {
					ref.Target, rp.State, rp.ID = o.ID, "resolved", o.ID
				}
			} else if !errors.Is(err, store.ErrNotFound) {
				return nil, err
			}
			out = append(out, resolvedRef{use: u, ref: ref, plan: rp})
		}
	}
	r.done[pd] = out
	return out, nil
}

// at is pd's reference stored under identity id (a field's, or a record's sub-field's) at
// position pos.
func (r *refResolver) at(pd *pending, id kinds.FieldID, pos int) (resolvedRef, bool, error) {
	refs, err := r.of(pd)
	if err != nil {
		return resolvedRef{}, false, err
	}
	for _, x := range refs {
		if x.use.Field == id && x.use.Pos == pos {
			return x, true, nil
		}
	}
	return resolvedRef{}, false, nil
}

// subFieldID is the identity of a list of records' sub-field, by the field's and the
// sub-field's names.
func subFieldID(kr kinds.KindRev, field, sub string) kinds.FieldID {
	f, ok := kr.FieldByName(field)
	if !ok || !kinds.IsRecordList(f.Type) {
		return 0
	}
	s, _ := f.Type.Elem.SubFieldByName(sub)
	return s.ID
}

// hintKinds are the kinds the release's references point to: where a name that did not
// resolve is looked for as another kind (plans/typed-references.md, decision 7). A kind this
// release does not declare is skipped.
var hintKinds = []string{"secret", "volume", "gateway", "workload", "node"}

// hints says, for a reference to kind NAME that did not resolve, where that name is: held by
// another of hintKinds in the tenant ("db is a volume, not a secret"), or by the same kind in
// a tenant above ("secret db is in root; ..."). It reads only on a refusal: at most one
// object read per kind, and one per tenant above, which the tenant depth bounds.
//
// Only a token that may plan in the tenant is ever shown a refusal, and in this build that is
// an admin of the root, who may read every tenant (attack 5 of the plan).
func (r *refResolver) hints(kind, name string) ([]string, error) {
	var out []string
	live := func(tenant ident.ID, kr kinds.KindRev) (bool, error) {
		o, err := r.v.Object(tenant, kr.Kind, name)
		if errors.Is(err, store.ErrNotFound) {
			return false, nil
		}
		if err != nil {
			return false, err
		}
		return r.deletes[o.ID] == nil, nil
	}
	for _, k := range hintKinds {
		if k == kind {
			continue
		}
		kr, err := r.kind(k)
		if errors.Is(err, store.ErrNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if ok, err := live(r.t.ID, kr); err != nil {
			return nil, err
		} else if ok {
			out = append(out, fmt.Sprintf("%s is a %s, not a %s", name, k, kind))
		}
	}
	for t := r.t; t.ID != t.Parent; {
		up, err := r.v.TenantByID(t.Parent)
		if err != nil {
			return nil, err
		}
		t = up
		kr, err := r.v.Kind(t.ID, kind)
		if errors.Is(err, store.ErrNotFound) {
			continue
		}
		if err != nil {
			return nil, err
		}
		if ok, err := live(t.ID, kr); err != nil {
			return nil, err
		} else if ok {
			out = append(out, fmt.Sprintf("%s %s is in %s; a reference does not reach another tenant (offers are not built)", kind, name, t.Path))
			break
		}
	}
	return out, nil
}

// withHints is a refusal's message with one indented line per hint.
func withHints(msg string, hints []string) string {
	for _, h := range hints {
		msg += "\n  " + h
	}
	return msg
}
