package admission

import (
	"errors"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// rootOnly are the kinds whose objects live only in the root tenant, in place of offers
// (ADR 0026): a reference to one resolves in the root, from any tenant. Every other reference
// resolves in the referrer's own tenant (plans/typed-references.md, decision 5). When offers
// are built this list goes, and a reference resolves in its own tenant or in what is offered
// to it. A node object lives in the root too, written only by enrolment (slice 4).
var rootOnly = map[string]bool{"gateway": true, "domain": true, "identity_provider": true, "node": true}

// refResolver resolves the references a changeset's objects hold, once each, by one rule: a
// name this changeset creates resolves to the new object; a name it deletes resolves to
// nothing; any other name to the live object of that kind in the tenant where the reference
// resolves (where). The entry's reference sets are built from it, and so are the release's
// checks that read a reference's target (volumes.go, secrets.go, routes.go), so a check and
// the stored reference cannot disagree (plans/typed-references.md, slices 2 and 3).
type refResolver struct {
	v       store.View
	t, root store.Tenant
	creates map[nameKey]ident.ID
	deletes map[ident.ID]*pending
	kinds   map[string]kinds.KindRev
	done    map[*pending][]resolvedRef
	// line is the writer's token's line, a tenant's path (authz.Principal.LinePath): a
	// refusal names nothing of a tenant outside it (plans/two-tenants.md, G1 and G3).
	line string

	// The refusal's hints, bounded per changeset (hints).
	chain  []store.Tenant // the tenants above t, its parent first; read once
	hinted map[[2]string][]string
	capped bool
}

// resolvedRef is one reference an object's values hold, as admission resolves it. ref.Target
// is zero when it is unresolved.
type resolvedRef struct {
	use  kinds.RefUse
	ref  entry.Ref
	plan RefPlan
}

func newRefResolver(v store.View, t, root store.Tenant, creates map[nameKey]ident.ID, deletes map[ident.ID]*pending) *refResolver {
	return &refResolver{v: v, t: t, root: root, creates: creates, deletes: deletes, kinds: map[string]kinds.KindRev{},
		done: map[*pending][]resolvedRef{}, hinted: map[[2]string][]string{}}
}

// kind is the kind named name as tenant t sees it. A kind of the root is read there, in one
// lookup: no tenant may declare a name that a tenant above it uses (P0207), so the root's kind
// is the one every tenant sees. Only a tenant's own kinds are looked for up the tree.
func (r *refResolver) kind(name string) (kinds.KindRev, error) {
	if kr, ok := r.kinds[name]; ok {
		return kr, nil
	}
	kr, err := r.v.Kind(r.root.ID, name)
	if errors.Is(err, store.ErrNotFound) && r.t.ID != r.root.ID {
		kr, err = r.v.Kind(r.t.ID, name)
	}
	if err != nil {
		return kinds.KindRev{}, err
	}
	r.kinds[name] = kr
	return kr, nil
}

// where is the tenant a reference to kind resolves in.
func (r *refResolver) where(kind string) store.Tenant {
	if rootOnly[kind] {
		return r.root
	}
	return r.t
}

// resolve is the rule for one name of kind tk: its target, zero when unresolved, and the
// plan's word for it.
func (r *refResolver) resolve(tk kinds.KindRev, name string) (ident.ID, string, error) {
	in := r.where(tk.Name)
	if in.ID == r.t.ID { // the changeset's own objects are in its own tenant only
		if id, ok := r.creates[nameKey{tk.Kind, name}]; ok {
			return id, "new", nil
		}
	}
	o, err := r.v.Object(in.ID, tk.Kind, name)
	if errors.Is(err, store.ErrNotFound) {
		return ident.ID{}, "unresolved", nil
	}
	if err != nil {
		return ident.ID{}, "", err
	}
	if r.deletes[o.ID] != nil {
		return ident.ID{}, "unresolved", nil
	}
	return o.ID, "resolved", nil
}

// of is every reference pd's values hold after the change, resolved. A delete resolves none:
// its object keeps the references it has, as they are, until its tombstone. The answer is
// kept, so each reference is looked up once in an evaluation.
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
			target, state, err := r.resolve(tk, u.Name)
			if err != nil {
				return nil, err
			}
			ref := entry.Ref{Pos: u.Pos, Kind: tk.Kind, Tenant: r.where(tk.Name).ID, Name: u.Name, Target: target, Obl: entry.Dependency}
			rp := RefPlan{Object: pd.row.Name, Field: fieldName(pd.kr, u.Field), Pos: u.Pos, Key: u.Key, Target: u.Name, State: state}
			if state == "resolved" {
				rp.ID = target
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

// MaxHinted is how many missing names one changeset's refusals carry hints for. A name's
// hints are found once and kept. Past the bound a refusal still names its missing target, with
// no hint, and the first such refusal says the rest were left out. So a changeset naming many
// missing targets costs one lookup for each, plus the hints' reads for at most MaxHinted
// names, whatever the tenant depth.
const MaxHinted = 8

// hints says, for a reference to kind NAME that did not resolve, where that name is:
//   - held by another of hintKinds in the referrer's tenant ("db is a volume, not a secret"),
//     or, for a reference that resolves in the root, in the root ("db is a volume in root,
//     not a gateway");
//   - held by the same kind in a tenant above ("secret db is in root; ..."), for a reference
//     that resolves in its own tenant. A reference that resolves in the root has no tenant
//     above to name.
//
// It reads only on a refusal, for at most MaxHinted names a changeset: one object read per
// kind and place, and one per tenant above. The tenants above are read once per changeset,
// and a kind is not looked up again in each of them: a tenant above sees it exactly when the
// kind is declared there or higher.
//
// Only a token that may plan in the tenant is ever shown a refusal. Since plans/two-tenants.md,
// slice G1, that may be a token whose line is below the root: a hint names no tenant above
// its line (G3).
func (r *refResolver) hints(kind, name string) ([]string, error) {
	key := [2]string{kind, name}
	if h, ok := r.hinted[key]; ok {
		return h, nil
	}
	if len(r.hinted) >= MaxHinted {
		if r.capped {
			return nil, nil
		}
		r.capped = true
		return []string{fmt.Sprintf("hints are given for the first %d missing names of a changeset; the hints for the rest were left out", MaxHinted)}, nil
	}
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
	in := r.where(kind)
	places := []store.Tenant{r.t}
	if in.ID != r.t.ID {
		places = append(places, in)
	}
	for _, at := range places {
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
			if at.ID != r.t.ID && kr.Tenant != at.ID { // the other place is the root: a root kind only
				continue
			}
			ok, err := live(at.ID, kr)
			switch {
			case err != nil:
				return nil, err
			case ok && at.ID == r.t.ID:
				out = append(out, fmt.Sprintf("%s is a %s, not a %s", name, k, kind))
			case ok:
				out = append(out, fmt.Sprintf("%s is a %s in %s, not a %s", name, k, at.Path, kind))
			}
		}
	}
	tk, err := r.kind(kind)
	if err != nil && !errors.Is(err, store.ErrNotFound) {
		return nil, err
	}
	if err == nil && in.ID == r.t.ID && tk.Tenant != r.t.ID {
		chain, err := r.above()
		if err != nil {
			return nil, err
		}
		for _, up := range chain {
			if !r.sees(up.Path) { // a tenant the token may not read, and every one above it
				break
			}
			ok, err := live(up.ID, tk)
			if err != nil {
				return nil, err
			}
			if ok {
				out = append(out, fmt.Sprintf("%s %s is in %s; a reference does not reach another tenant (offers are not built)", kind, name, up.Path))
				break
			}
			if up.ID == tk.Tenant { // no tenant above the kind's own sees it
				break
			}
		}
	}
	r.hinted[key] = out
	return out, nil
}

// above is the tenants above the changeset's tenant, its parent first and the root last. It
// is read once per changeset.
func (r *refResolver) above() ([]store.Tenant, error) {
	if r.chain != nil || r.t.ID == r.t.Parent {
		return r.chain, nil
	}
	for t := r.t; t.ID != t.Parent; {
		up, err := r.v.TenantByID(t.Parent)
		if err != nil {
			return nil, err
		}
		r.chain = append(r.chain, up)
		t = up
	}
	return r.chain, nil
}

// withHints is a refusal's message with one indented line per hint.
func withHints(msg string, hints []string) string {
	for _, h := range hints {
		msg += "\n  " + h
	}
	return msg
}
