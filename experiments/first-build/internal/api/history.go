package api

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/admission"
	"github.com/oldsj/k8s-nextgen/internal/authz"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// History that can be asked (plans/stage3.md, slice 2): reads as of an index or a commit
// time, each naming its read point, and diffs between two indexes.

// ReadPoint is the index an as-of answer was read at, and that index's commit time.
type ReadPoint struct {
	Index rev.Index `json:"index"`
	Time  string    `json:"time"` // RFC 3339, UTC
}

func (p ReadPoint) String() string {
	return fmt.Sprintf("as of index %s, commit time %s", p.Index, p.Time)
}

// Diff is GET /v1/diff's answer: each object that changed between two read points, in the
// plan's object and field diff form. Op is insert (new by the second point), update or
// retire (retired or gone by it).
type Diff struct {
	From    ReadPoint              `json:"from"`
	To      ReadPoint              `json:"to"`
	Tenant  string                 `json:"tenant,omitempty"`
	Objects []admission.ObjectDiff `json:"objects"`
}

// hidden is the one answer to an as-of read, a diff, or a read by a token whose grants lie
// below the root, that finds nothing it may show: a missing tenant, kind or object, and one in
// a tenant the token may not read, get the same words and status.
type hidden struct{}

func (hidden) Error() string {
	return "error[H0101] not found: there is no such object at this read point, or this token may not read it"
}
func (hidden) Is(target error) bool { return target == store.ErrNotFound }

// scopeKey carries a read's scope from authAs to the handler: absent, the token reads
// everything (admin on the root); present, the token's line holds below the root.
type scopeKey struct{}

func scopeOf(r *http.Request) *authz.Scope {
	sc, _ := r.Context().Value(scopeKey{}).(*authz.Scope)
	return sc
}

// hide gives the one not-found answer for an as-of read or a scoped token.
func hide(r *http.Request, at bool, err error) error {
	if errors.Is(err, store.ErrNotFound) && (at || scopeOf(r) != nil) {
		return hidden{}
	}
	return err
}

// mayRead says whether the request's scope holds the tenant t: t is the token's tenant or
// below it, and the token's actor holds admin on the token's tenant.
func mayRead(v store.View, r *http.Request, t ident.ID) (bool, error) {
	sc := scopeOf(r)
	if sc == nil || sc.All {
		return true, nil
	}
	for range store.MaxTenantDepth + 1 {
		x, err := v.TenantByID(t)
		if err != nil {
			return false, err
		}
		if x.Path == sc.Path {
			return slices.Contains(sc.Tenants, x.ID), nil
		}
		if x.Parent == t {
			return false, nil // the root
		}
		t = x.Parent
	}
	return false, nil
}

// scopeRefs leaves out, for a token scoped below the root, the identity of each reference's
// target in a tenant the token may not read: a reference from its tenant to a root gateway,
// domain or identity provider (plans/typed-references.md, decision 5). The name and the tenant
// stay, since the referring object holds the name and the kind says where it resolves. Every
// read route that shows an object's references calls it (object, objects, history; diff
// shows no references).
func scopeRefs(v store.View, r *http.Request, o *Object) error {
	if sc := scopeOf(r); sc == nil || sc.All {
		return nil
	}
	for i := range o.Refs {
		ref := &o.Refs[i]
		if ref.Target.IsZero() || ref.targetTenant.IsZero() || ref.targetTenant == o.TenantID {
			continue
		}
		ok, err := mayRead(v, r, ref.targetTenant)
		if err != nil {
			return err
		}
		if !ok {
			ref.Target, ref.Withheld = ident.ID{}, true
		}
	}
	return nil
}

// secretKind is the seed kind a scoped token never reads through these routes, not even an
// object's metadata (its versions, who set and revealed them): the secret routes refuse such
// a token too. A tenant cannot declare a kind of this name (P0207).
const secretKind = "secret"

// mayReadKind says whether the request's scope may read objects of the kind named kind.
func mayReadKind(r *http.Request, kind string) bool {
	sc := scopeOf(r)
	return sc == nil || sc.All || kind != secretKind
}

// scopeID decides a scoped token's read of the object id before any read whose cost depends
// on the object: Owner reads two small rows by primary key, whatever the object's size or
// history. A missing object, another tenant's and a secret get the same answer (H0101), and
// the same work up to it. A token that reads everything skips it.
func scopeID(v store.View, r *http.Request, id ident.ID) error {
	if sc := scopeOf(r); sc == nil || sc.All {
		return nil
	}
	t, kr, err := v.Owner(id)
	if err == nil {
		var ok bool
		if ok, err = mayRead(v, r, t); err == nil && (!ok || !mayReadKind(r, kr.Name)) {
			err = store.ErrNotFound
		}
	}
	if err != nil {
		return hide(r, true, err)
	}
	return nil
}

// readPoint resolves an `at` parameter in the request's view: GENERATION.COUNTER, a bare
// counter in the store's current generation, or an RFC 3339 commit time, which resolves to the
// last entry at or before it. An index after the view's is refused.
func readPoint(v store.View, a string) (ReadPoint, error) {
	var at rev.Index
	switch {
	case strings.ContainsAny(a, "T:"):
		t, err := time.Parse(time.RFC3339Nano, a)
		if err != nil {
			return ReadPoint{}, bad("at %q: not an index (1.42) or an RFC 3339 time: %v", a, err)
		}
		at, err = v.IndexAt(t.UnixMilli())
		if errors.Is(err, store.ErrBeforeFirst) {
			return ReadPoint{}, bad("%v", err)
		}
		if err != nil {
			return ReadPoint{}, err
		}
	case !strings.Contains(a, "."):
		n, err := strconv.ParseUint(a, 10, 64)
		if err != nil {
			return ReadPoint{}, bad("at %q: not an index (1.42) or an RFC 3339 time", a)
		}
		at = rev.Index{Gen: v.Index().Gen, I: n}
	default:
		x, err := rev.ParseIndex(a)
		if err != nil {
			return ReadPoint{}, bad("%v", err)
		}
		at = x
	}
	now := v.Index()
	if at.Gen > now.Gen || (at.Gen == now.Gen && at.I > now.I) {
		return ReadPoint{}, bad("index %s is after the store's applied index %s", at, now)
	}
	ms, err := v.CommitTimeAt(at)
	if err != nil {
		return ReadPoint{}, bad("%v", err)
	}
	return ReadPoint{Index: at, Time: store.FormatTime(ms)}, nil
}

// ShowAt turns a stored object into the API's form as of the index at: the kind revision the
// row was read under (the store projects it to its index's revision), the kind revision a kind
// object described then, and the references the object held then. With at nil it is Show.
func ShowAt(v store.View, o store.Object, at *rev.Index) (Object, error) {
	kr, err := v.KindRev(o.KindRev)
	if err != nil {
		return Object{}, err
	}
	t, err := v.TenantByID(o.Tenant)
	if err != nil {
		return Object{}, err
	}
	out := Object{ID: o.ID, Tenant: t.Path, TenantID: o.Tenant, Kind: kr.Name, KindID: kr.Kind, KindRev: kr.ID,
		Name: o.Name, Rev: o.Rev, Index: o.Index, Writer: v.ActorName(o.Writer), WriterID: o.Writer, Source: sourceText(o.Source), Changeset: o.Changeset, State: o.State.String(),
		Fields: []Field{}}
	for _, f := range kr.Fields {
		val, ok := o.Fields[f.ID]
		if !ok {
			continue
		}
		out.Fields = append(out.Fields, Field{ID: f.ID, Name: f.Name, Value: Display(f, val)})
	}
	if kr.Name == "kind" {
		var d kinds.KindRev
		var err error
		if at == nil {
			d, err = v.Kind(o.Tenant, o.Name)
		} else {
			d, err = v.KindRevAt(o.ID, *at)
		}
		if err == nil {
			out.Describes = &KindRevRef{ID: d.ID, N: d.N}
		}
	}
	var refs []store.Referrer
	if at == nil {
		refs, err = v.RefsFrom(o.ID)
	} else {
		// The first build shows a row read as of an index in the revision it was written
		// under. When the kind was at another revision then, the answer says so, rather than
		// show the kind's shape at the read point as ADR 0002 asks (slice 3's verification).
		if now, err := v.KindRevAt(kr.Kind, *at); err == nil && now.ID != kr.ID {
			out.KindRevN, out.KindRevNow = kr.N, now.N
		}
		refs, err = v.RefsFromAt(*at, o.ID)
		if errors.Is(err, store.ErrRefsUnknown) {
			out.RefsUnknown, err = err.Error(), nil
		}
	}
	if err != nil {
		return Object{}, err
	}
	for _, r := range refs {
		ref := Ref{Field: fieldName(kr, r.Field), Pos: r.Pos, Name: r.TargetName, Target: r.Target, targetTenant: r.TargetTenant}
		// A reference that resolves in another tenant: to a kind that lives only in the root
		// (plans/typed-references.md, decision 5).
		if !r.TargetTenant.IsZero() && r.TargetTenant != o.Tenant {
			if tt, err := v.TenantByID(r.TargetTenant); err == nil {
				ref.Tenant = tt.Path
			}
		}
		out.Refs = append(out.Refs, ref)
	}
	return out, nil
}

// diff is GET /v1/diff?from=A&to=B and id=ID or tenant=T: what changed after A, up to and
// including B. A tenant's diff scans the history of every declared kind it can see, under
// the scan budget, in one view (decision 11).
func (s *Server) diff(w http.ResponseWriter, r *http.Request, _ authz.Principal) error {
	q := r.URL.Query()
	if (q.Get("id") == "") == (q.Get("tenant") == "") || q.Get("from") == "" || q.Get("to") == "" {
		return bad("diff needs from, to, and one of id and tenant")
	}
	// A token granted below the root diffs a tenant under the default budget: four such diffs
	// must not hold the API's readers for the scan budget's minute.
	budget := s.Budget
	if q.Get("tenant") != "" && scopeOf(r) == nil {
		budget = store.ScanBudget
	}
	v, err := s.Store.Read(r.Context(), budget)
	if err != nil {
		return err
	}
	defer v.Close()
	out := Diff{Objects: []admission.ObjectDiff{}}
	if out.From, err = readPoint(v, q.Get("from")); err != nil {
		return err
	}
	if out.To, err = readPoint(v, q.Get("to")); err != nil {
		return err
	}
	a, b := out.From.Index, out.To.Index
	if b.Gen < a.Gen || (b.Gen == a.Gen && b.I < a.I) {
		return bad("from %s is after to %s", a, b)
	}
	var changed []store.ChangedObject
	if id := q.Get("id"); id != "" {
		oid, err := ident.Parse(id)
		if err != nil {
			return bad("%v", err)
		}
		if err := scopeID(v, r, oid); err != nil {
			return err
		}
		c := store.ChangedObject{ID: oid}
		for _, x := range []struct {
			at  rev.Index
			dst **store.Object
		}{{a, &c.Before}, {b, &c.After}} {
			o, err := v.AsOf(x.at, oid)
			if errors.Is(err, store.ErrNotFound) {
				continue
			}
			if err != nil {
				return hide(r, true, err)
			}
			*x.dst = &o
		}
		o := c.After
		if o == nil {
			o = c.Before
		}
		if o == nil {
			return hidden{}
		}
		if ok, err := mayRead(v, r, o.Tenant); err != nil || !ok {
			return hide(r, true, orElse(err, store.ErrNotFound))
		}
		changed = append(changed, c)
	} else {
		t, err := v.Tenant(q.Get("tenant"))
		if err != nil {
			return hide(r, true, err)
		}
		if ok, err := mayRead(v, r, t.ID); err != nil || !ok {
			return hide(r, true, orElse(err, store.ErrNotFound))
		}
		out.Tenant = t.Path
		if changed, err = v.Changed(t.ID, a, b); err != nil {
			return err
		}
	}
	for _, c := range changed {
		if c.KindName != "" && !mayReadKind(r, c.KindName) {
			continue
		}
		d, ok, err := objectDiff(v, c)
		if err != nil {
			return err
		}
		if ok {
			out.Objects = append(out.Objects, d)
		}
	}
	return writeJSON(w, out)
}

// orElse is err, or else the fallback.
func orElse(err, fallback error) error {
	if err != nil {
		return err
	}
	return fallback
}

// objectDiff is one object's change between two read points, in the plan's form: insert with
// its fields, retire, or update with the fields whose values differ. Reference targets are not
// fields: a reference that resolved in between is not a change. ok is false when nothing that
// shows changed.
func objectDiff(v store.View, c store.ChangedObject) (admission.ObjectDiff, bool, error) {
	live := func(o *store.Object) bool { return o != nil && o.State == store.Live }
	show := func(o *store.Object) (kinds.KindRev, error) { return v.KindRev(o.KindRev) }
	var d admission.ObjectDiff
	d.ID = c.ID
	switch {
	case !live(c.Before) && live(c.After):
		kr, err := show(c.After)
		if err != nil {
			return d, false, err
		}
		d.Op, d.Kind, d.Name = "insert", kr.Name, c.After.Name
		for _, f := range kr.Fields {
			if val, ok := c.After.Fields[f.ID]; ok {
				d.Fields = append(d.Fields, admission.FieldDiff{ID: f.ID, Name: f.Name, New: Display(f, val)})
			}
		}
		return d, true, nil
	case live(c.Before) && !live(c.After):
		kr, err := show(c.Before)
		if err != nil {
			return d, false, err
		}
		d.Op, d.Kind, d.Name = "retire", kr.Name, c.Before.Name
		return d, true, nil
	case !live(c.Before):
		return d, false, nil // retired before the first point
	}
	bk, err := show(c.Before)
	if err != nil {
		return d, false, err
	}
	ak, err := show(c.After)
	if err != nil {
		return d, false, err
	}
	d.Op, d.Kind, d.Name = "update", ak.Name, c.After.Name
	if bk.ID != ak.ID {
		d.FromRev, d.ToRev = bk.N, ak.N
	}
	var ids []kinds.FieldID
	for _, f := range append(slices.Clone(bk.Fields), ak.Fields...) {
		if !slices.Contains(ids, f.ID) {
			ids = append(ids, f.ID)
		}
	}
	for _, id := range ids {
		var old, nw []byte
		name := ""
		if f, ok := bk.Field(id); ok {
			name = f.Name
			if val, ok := c.Before.Fields[id]; ok {
				old = Display(f, val)
			}
		}
		if f, ok := ak.Field(id); ok {
			name = f.Name
			if val, ok := c.After.Fields[id]; ok {
				nw = Display(f, val)
			}
		}
		if bytes.Equal(old, nw) {
			continue
		}
		fd := admission.FieldDiff{ID: id, Name: name, Old: old, New: nw}
		if _, ok := bk.Field(id); !ok {
			fd.OldAbsent = true
		}
		if _, ok := ak.Field(id); !ok {
			fd.NewAbsent = true
		}
		if fd.Old == nil {
			fd.Old = []byte("null")
		}
		if fd.New == nil {
			fd.New = []byte("null")
		}
		d.Fields = append(d.Fields, fd)
	}
	if len(d.Fields) == 0 && c.Before.Name == c.After.Name {
		return d, false, nil
	}
	return d, true, nil
}

// Diff is GET /v1/diff: by object with id, else by tenant.
func (c *Client) Diff(ctx context.Context, from, to, id, tenant string) (Diff, error) {
	q := map[string][]string{"from": {from}, "to": {to}}
	if id != "" {
		q["id"] = []string{id}
	} else {
		q["tenant"] = []string{tenant}
	}
	var d Diff
	err := c.get(ctx, "/v1/diff", q, &d)
	return d, err
}
