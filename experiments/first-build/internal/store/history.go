package store

import (
	"cmp"
	"errors"
	"fmt"
	"slices"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
)

// History that can be asked (plans/stage3.md, slice 2). Every read here goes through the view
// it is asked of, so its holder needs no second reader.
//
// A history row reads in the kind revision that was current at its row's log index: the
// kind's newest revision whose log index is at or before it. A row's table holds every column
// of the newest revision on that table (an extending revision adds columns), so a row from
// before an extension is read with the newest revision's columns and then shown with only the
// fields of its own revision. An object's history spans every table of its kind's revisions.
//
// Limit: store_kind_revs and store_log carry a log index without its recovery generation, so
// a kind revision at an index and a time's index compare the counter only (plans/stage3.md,
// "Not verified").

var (
	// ErrRefsUnknown: the store kept no reference history at that index (decision 9: a store
	// bootstrapped before slice 2 has it from the first entry a later release applied).
	ErrRefsUnknown = errors.New("store: the references at that index are not known")
	// ErrBeforeFirst: a time before the store's first entry, the bootstrap.
	ErrBeforeFirst = errors.New("store: the time is before the store's first entry")
)

// ChangedObject is one object a tenant diff found changed between two indexes: as it was at
// each, nil where it had no revision yet.
type ChangedObject struct {
	ID, Kind      ident.ID // Kind is the kind object
	KindName      string
	Name          string
	Before, After *Object
}

// revAt is one revision of a kind, the log index that wrote it, and the first revision of its
// extends chain, whose tables hold its rows.
type revAt struct {
	kr   kinds.KindRev
	idx  uint64
	root ident.ID
}

// revsOf is every revision of the kind object kind visible to this read, in revision order.
func (v *view) revsOf(kind ident.ID) ([]revAt, error) {
	if rs, ok := v.revs[kind]; ok {
		return rs, nil
	}
	type raw struct {
		id  []byte
		idx int64
	}
	var rows []raw
	if err := v.each(func(scan func(...any) error) error {
		var r raw
		err := scan(&r.id, &r.idx)
		rows = append(rows, r)
		return err
	}, `SELECT id, log_index FROM store_kind_revs WHERE kind = ? ORDER BY n`, b(kind)); err != nil {
		return nil, err
	}
	if len(rows) == 0 {
		return nil, fmt.Errorf("kind %s: %w", kind, ErrNotFound)
	}
	out := make([]revAt, 0, len(rows))
	for _, r := range rows {
		kr, err := v.KindRev(ident.ID(r.id))
		if err != nil {
			return nil, err
		}
		root, err := v.s.tableRoot(v.r, kr)
		if err != nil {
			return nil, err
		}
		out = append(out, revAt{kr: kr, idx: uint64(r.idx), root: root})
	}
	if v.revs == nil {
		v.revs = map[ident.ID][]revAt{}
	}
	v.revs[kind] = out
	return out, nil
}

// atIndex is the newest revision written at or before the log index i.
func atIndex(rs []revAt, i uint64) (revAt, bool) {
	var out revAt
	found := false
	for _, r := range rs {
		if r.idx <= i {
			out, found = r, true
		}
	}
	return out, found
}

// roots is one revision per table: the newest on it, whose columns read every row there.
func roots(rs []revAt) []revAt {
	var out []revAt
	for _, r := range rs {
		if i := slices.IndexFunc(out, func(x revAt) bool { return x.root == r.root }); i >= 0 {
			out[i] = r
		} else {
			out = append(out, r)
		}
	}
	return out
}

// project shows a row read from root's table in the revision current at the row's index. A
// row whose revision at its index is on another table (none can be, as rows are written under
// the current revision) is left in the revision it was read with.
func project(o Object, rs []revAt, root ident.ID) Object {
	r, ok := atIndex(rs, o.Index.I)
	if !ok || r.root != root || r.kr.ID == o.KindRev {
		return o
	}
	o.KindRev = r.kr.ID
	for id := range o.Fields {
		if _, ok := r.kr.Field(id); !ok {
			delete(o.Fields, id)
		}
	}
	return o
}

// atOrBefore is the SQL condition for a row written at or before an index, and its arguments.
func atOrBefore(at rev.Index) (string, []any) {
	return `(gen < ? OR (gen = ? AND log_index <= ?))`, []any{int64(at.Gen), int64(at.Gen), int64(at.I)}
}

// objectKind is the kind object of the object id.
func (v *view) objectKind(id ident.ID) (ident.ID, error) {
	var krID []byte
	if err := v.row(`SELECT kind_rev FROM store_objects WHERE id = ?`, b(id)).Scan(&krID); err != nil {
		return ident.ID{}, fmt.Errorf("object %s: %w", id, err)
	}
	kr, err := v.KindRev(ident.ID(krID))
	if err != nil {
		return ident.ID{}, err
	}
	return kr.Kind, nil
}

// Owner is the tenant of the object id and the kind revision it reads as now: one row of
// store_objects and the tenant column of one row of its table, both by primary key, whatever
// the object's size or the length of its history. A read checked against a scope asks it
// before any read whose cost depends on the object (plans/stage3.md, "Verification and fix:
// slice 2"). Objects never move between tenants, so the tenant holds for every revision.
func (v *view) Owner(id ident.ID) (ident.ID, kinds.KindRev, error) {
	if err := v.bootstrapped(); err != nil {
		return ident.ID{}, kinds.KindRev{}, err
	}
	kr, t, _, err := v.krOf(id)
	if err != nil {
		return ident.ID{}, kinds.KindRev{}, err
	}
	var tenant []byte
	if err := v.row(fmt.Sprintf(`SELECT tenant FROM %s WHERE id = ?`, t), b(id)).Scan(&tenant); err != nil {
		return ident.ID{}, kinds.KindRev{}, fmt.Errorf("object %s: %w", id, err)
	}
	return ident.ID(tenant), kr, nil
}

// laterRev orders two revisions of one object.
func laterRev(a, b Object) bool {
	if a.Rev.Gen != b.Rev.Gen {
		return a.Rev.Gen > b.Rev.Gen
	}
	return a.Rev.N > b.Rev.N
}

func (v *view) History(id ident.ID) ([]Object, error) {
	if err := v.bootstrapped(); err != nil {
		return nil, err
	}
	kind, err := v.objectKind(id)
	if err != nil {
		return nil, err
	}
	rs, err := v.revsOf(kind)
	if err != nil {
		return nil, err
	}
	var out []Object
	for _, r := range roots(rs) {
		objs, err := v.all(r.kr, fmt.Sprintf(`SELECT %s FROM %s WHERE id = ? ORDER BY gen, rev`, columns(r.kr), history(r.root)), b(id))
		if err != nil {
			return nil, err
		}
		for _, o := range objs {
			out = append(out, project(o, rs, r.root))
		}
	}
	slices.SortStableFunc(out, func(a, b Object) int {
		return cmp.Or(cmp.Compare(a.Rev.Gen, b.Rev.Gen), cmp.Compare(a.Rev.N, b.Rev.N))
	})
	return out, nil
}

func (v *view) AsOf(at rev.Index, id ident.ID) (Object, error) {
	if err := v.bootstrapped(); err != nil {
		return Object{}, err
	}
	kind, err := v.objectKind(id)
	if err != nil {
		return Object{}, err
	}
	rs, err := v.revsOf(kind)
	if err != nil {
		return Object{}, err
	}
	cond, args := atOrBefore(at)
	var best *Object
	for _, r := range roots(rs) {
		o, err := v.first(r.kr, fmt.Sprintf(`SELECT %s FROM %s WHERE id = ? AND %s ORDER BY gen DESC, rev DESC`, columns(r.kr), history(r.root), cond),
			append([]any{b(id)}, args...)...)
		if errors.Is(err, ErrNotFound) {
			continue
		}
		if err != nil {
			return Object{}, err
		}
		o = project(o, rs, r.root)
		if best == nil || laterRev(o, *best) {
			best = &o
		}
	}
	if best == nil {
		return Object{}, fmt.Errorf("object %s as of %s: %w", id, at, ErrNotFound)
	}
	return *best, nil
}

func (v *view) KindRevAt(kind ident.ID, at rev.Index) (kinds.KindRev, error) {
	rs, err := v.revsOf(kind)
	if err != nil {
		return kinds.KindRev{}, err
	}
	r, ok := atIndex(rs, at.I)
	if !ok {
		return kinds.KindRev{}, fmt.Errorf("kind %s as of %s: %w", kind, at, ErrNotFound)
	}
	return r.kr, nil
}

// listAt is each object of kind in tenant as it was at at, by name: with name set, those of
// that name only; else those after the position after, up to limit.
func (v *view) listAt(at rev.Index, tenant, kind ident.ID, name *string, after Position, limit int) ([]Object, error) {
	if err := v.bootstrapped(); err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = 1000
	}
	rs, err := v.revsOf(kind)
	if err != nil {
		return nil, err
	}
	cond, args := atOrBefore(at)
	rts := roots(rs)
	one := len(rts) == 1
	byID := map[ident.ID]Object{}
	var order []ident.ID
	for _, r := range rts {
		cols := columns(r.kr)
		// The newest row of each object at the index, then the filter: an object's name is the
		// one it had then. SQLite takes the bare columns from the row that gives max().
		q := fmt.Sprintf(`SELECT %s FROM (SELECT %s, max((gen << 32) + rev) AS m FROM %s WHERE tenant = ? AND %s GROUP BY id)`,
			cols, cols, history(r.root), cond)
		qa := append([]any{b(tenant)}, args...)
		if one {
			if name != nil {
				q += ` WHERE name = ?`
				qa = append(qa, *name)
			} else {
				cond, args := afterSQL(after)
				q += ` WHERE ` + cond + ` ORDER BY name, id LIMIT ?`
				qa = append(append(qa, args...), limit)
			}
		}
		objs, err := v.all(r.kr, q, qa...)
		if err != nil {
			return nil, err
		}
		for _, o := range objs {
			o = project(o, rs, r.root)
			if x, ok := byID[o.ID]; !ok {
				order = append(order, o.ID)
				byID[o.ID] = o
			} else if laterRev(o, x) {
				byID[o.ID] = o
			}
		}
	}
	out := make([]Object, 0, len(order))
	for _, id := range order {
		o := byID[id]
		if !one && ((name != nil && o.Name != *name) || (name == nil && after.passed(o))) {
			continue
		}
		out = append(out, o)
	}
	if !one {
		slices.SortFunc(out, func(a, b Object) int {
			return cmp.Or(cmp.Compare(a.Name, b.Name), slices.Compare(a.ID[:], b.ID[:]))
		})
		if name == nil && len(out) > limit {
			out = out[:limit]
		}
	}
	return out, nil
}

func (v *view) ListAsOf(at rev.Index, tenant, kind ident.ID, from Position, limit int) ([]Object, Position, error) {
	if from.done {
		return nil, from, nil
	}
	if limit <= 0 {
		limit = 1000
	}
	objs, err := v.listAt(at, tenant, kind, nil, from, limit)
	if err != nil {
		return nil, Position{}, err
	}
	return objs, nextPosition(objs, limit), nil
}

// ObjectAsOf is the object that had the name then: the live one, or if none was live, the one
// written last.
func (v *view) ObjectAsOf(at rev.Index, tenant, kind ident.ID, name string) (Object, error) {
	objs, err := v.listAt(at, tenant, kind, &name, Position{}, 0)
	if err != nil {
		return Object{}, err
	}
	var best *Object
	for i := range objs {
		o := &objs[i]
		switch {
		case best == nil:
			best = o
		case (o.State == Live) != (best.State == Live):
			if o.State == Live {
				best = o
			}
		case o.Index.Gen > best.Index.Gen || (o.Index.Gen == best.Index.Gen && o.Index.I > best.Index.I):
			best = o
		}
	}
	if best == nil {
		return Object{}, fmt.Errorf("%s as of %s: %w", name, at, ErrNotFound)
	}
	return *best, nil
}

func (v *view) RefsFromAt(at rev.Index, id ident.ID) ([]Referrer, error) {
	var n int
	if err := v.row(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_ref_history_from'`).Scan(&n); err != nil {
		return nil, err
	}
	if n == 0 {
		return nil, fmt.Errorf("%w: this store has kept no history of references yet; it starts with the next entry", ErrRefsUnknown)
	}
	var fg, fi int64
	if err := v.row(`SELECT gen, idx FROM store_ref_history_from WHERE id = 1`).Scan(&fg, &fi); err != nil {
		return nil, err
	}
	from := rev.Index{Gen: rev.Gen(fg), I: uint64(fi)}
	if at.Gen < from.Gen || (at.Gen == from.Gen && at.I < from.I) {
		return nil, fmt.Errorf("%w: this store has kept the history of references from index %s", ErrRefsUnknown, from)
	}
	var out []Referrer
	err := v.each(func(scan func(...any) error) error {
		var field, pos, m int64
		var target, tenant, kind []byte
		var obl *int64
		var name *string
		if err := scan(&field, &pos, &target, &obl, &tenant, &kind, &name, &m); err != nil {
			return err
		}
		if kind == nil {
			return nil // gone at that index
		}
		r := Referrer{Field: kinds.FieldID(field), Pos: int(pos), TargetTenant: ident.ID(tenant), TargetKind: ident.ID(kind)}
		r.From.ID = id
		if name != nil {
			r.TargetName = *name
		}
		if obl != nil {
			r.Obligation = entry.Obligation(*obl)
		}
		if target != nil {
			r.Target = ident.ID(target)
		}
		out = append(out, r)
		return nil
	}, `SELECT field, pos, target, obligation, tenant, kind, name, max((gen << 40) + idx) FROM store_ref_history
		WHERE src = ? AND (gen < ? OR (gen = ? AND idx <= ?)) GROUP BY field, pos ORDER BY field, pos`,
		b(id), int64(at.Gen), int64(at.Gen), int64(at.I))
	return out, err
}

// FormatTime shows a commit time, in ms since the epoch, as RFC 3339 in UTC to the ms.
func FormatTime(ms int64) string {
	return time.UnixMilli(ms).UTC().Format("2006-01-02T15:04:05.000Z07:00")
}

func (v *view) IndexAt(ms int64) (rev.Index, error) {
	var idx, t int64
	err := v.row(`SELECT idx, time FROM store_log WHERE time <= ? ORDER BY idx DESC LIMIT 1`, ms).Scan(&idx, &t)
	if errors.Is(err, ErrNotFound) {
		var first int64
		if err := v.row(`SELECT time FROM store_log ORDER BY idx LIMIT 1`).Scan(&first); err != nil {
			return rev.Index{}, fmt.Errorf("%w: the store has no entry", ErrBeforeFirst)
		}
		return rev.Index{}, fmt.Errorf("%w: %s; the bootstrap was committed at %s", ErrBeforeFirst, FormatTime(ms), FormatTime(first))
	}
	if err != nil {
		return rev.Index{}, err
	}
	return rev.Index{Gen: v.index.Gen, I: uint64(idx)}, nil
}

func (v *view) CommitTimeAt(at rev.Index) (int64, error) {
	var t int64
	err := v.row(`SELECT time FROM store_log WHERE idx <= ? ORDER BY idx DESC LIMIT 1`, int64(at.I)).Scan(&t)
	if errors.Is(err, ErrNotFound) {
		return 0, fmt.Errorf("index %s is before the store's first entry: %w", at, ErrNotFound)
	}
	return t, err
}

// Changed scans the history tables of the declared kinds the tenant can see (its own and those
// of the tenants above it) for the tenant's rows written after a and at or before b, and reads
// each object it finds as of both (decision 11, option a). Decision and observation kinds are
// left out: a tenant diff shows what was declared. It reads all history of those kinds, under
// the view's budget.
func (v *view) Changed(tenant ident.ID, a, b2 rev.Index) ([]ChangedObject, error) {
	if err := v.bootstrapped(); err != nil {
		return nil, err
	}
	path := []ident.ID{tenant}
	for t := tenant; t != v.seed.root; {
		if len(path) > MaxTenantDepth+1 {
			return nil, fmt.Errorf("tenant %s: deeper than %d", tenant, MaxTenantDepth)
		}
		x, err := v.TenantByID(t)
		if err != nil {
			return nil, err
		}
		t = x.Parent
		path = append(path, t)
	}
	var kindIDs []ident.ID
	for _, t := range path {
		if err := v.each(func(scan func(...any) error) error {
			var k []byte
			err := scan(&k)
			if !slices.Contains(kindIDs, ident.ID(k)) {
				kindIDs = append(kindIDs, ident.ID(k))
			}
			return err
		}, `SELECT DISTINCT kind FROM store_kind_revs WHERE tenant = ?`, b(t)); err != nil {
			return nil, err
		}
	}
	after := `(gen > ? OR (gen = ? AND log_index > ?))`
	cond, args := atOrBefore(b2)
	var out []ChangedObject
	for _, k := range kindIDs {
		rs, err := v.revsOf(k)
		if err != nil {
			return nil, err
		}
		cur := rs[len(rs)-1].kr
		if cur.Class != kinds.Declared {
			continue
		}
		var ids []ident.ID
		for _, r := range roots(rs) {
			if err := v.each(func(scan func(...any) error) error {
				var id []byte
				err := scan(&id)
				if !slices.Contains(ids, ident.ID(id)) {
					ids = append(ids, ident.ID(id))
				}
				return err
			}, fmt.Sprintf(`SELECT DISTINCT id FROM %s WHERE tenant = ? AND %s AND %s`, history(r.root), after, cond),
				append([]any{b(tenant), int64(a.Gen), int64(a.Gen), int64(a.I)}, args...)...); err != nil {
				return nil, err
			}
		}
		for _, id := range ids {
			c := ChangedObject{ID: id, Kind: k, KindName: cur.Name}
			for _, x := range []struct {
				at  rev.Index
				dst **Object
			}{{a, &c.Before}, {b2, &c.After}} {
				o, err := v.AsOf(x.at, id)
				if errors.Is(err, ErrNotFound) {
					continue
				}
				if err != nil {
					return nil, err
				}
				*x.dst = &o
			}
			if c.After != nil {
				c.Name = c.After.Name
			} else if c.Before != nil {
				c.Name = c.Before.Name
			}
			out = append(out, c)
		}
	}
	slices.SortFunc(out, func(x, y ChangedObject) int {
		return cmp.Or(cmp.Compare(x.KindName, y.KindName), cmp.Compare(x.Name, y.Name), slices.Compare(x.ID[:], y.ID[:]))
	})
	return out, nil
}
