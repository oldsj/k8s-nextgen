package store

import (
	"cmp"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// View is a snapshot read at one applied index.
type View interface {
	Index() rev.Index
	Tenant(path string) (Tenant, error)                       // "root/demo"
	TenantByID(id ident.ID) (Tenant, error)                   // its path, for display
	Kind(tenant ident.ID, name string) (kinds.KindRev, error) // up the tenant tree
	KindRev(id ident.ID) (kinds.KindRev, error)
	Object(tenant, kind ident.ID, name string) (Object, error) // the live object; skips retiring ones
	ObjectByID(id ident.ID) (Object, error)
	Owner(id ident.ID) (tenant ident.ID, kr kinds.KindRev, err error) // two small indexed rows (history.go)
	// List is one page of a tenant's objects of a kind, live, retiring and gone, from a
	// Position: the zero Position for the first page, then the one the last call returned,
	// until it is Done. A limit of 0 is 1,000.
	List(tenant, kind ident.ID, from Position, limit int) ([]Object, Position, error)
	Referrers(target ident.ID) ([]Referrer, error)                  // dependency refs that resolve to target
	Waiting(tenant, kind ident.ID, name string) ([]Referrer, error) // unresolved refs to that name
	RefsFrom(id ident.ID) ([]Referrer, error)                       // the refs an object holds
	// ReferrersPage is Referrers in pages of at most limit, in the same order: the page after
	// the reference at after (the zero RefKey for the first). ReferrerCount counts them all
	// in one row of the read's budget (plans/referrers.md, decision 8).
	ReferrersPage(target ident.ID, after RefKey, limit int) ([]Referrer, error)
	ReferrerCount(target ident.ID) (int, error)
	Request(actor ident.ID, id ident.ID) (StoredRequest, bool, error)
	Changesets(tenant ident.ID, after ident.ID, limit int) ([]ChangesetRecord, error)
	Changeset(id ident.ID) (ChangesetRecord, bool, error)
	Outcomes(changeset ident.ID) ([]Object, error)
	// History is every revision of one object, oldest first, read through this view: a
	// holder of a view asks it here and needs no second reader connection (readcheck.go).
	History(id ident.ID) ([]Object, error)
	// AsOf is the revision of one object that was current at log index at, read through
	// this view. ErrNotFound if the object had no revision by then. History and AsOf show each
	// revision in the kind revision current at its log index (history.go).
	AsOf(at rev.Index, id ident.ID) (Object, error)
	// The history that can be asked (plans/stage3.md, slice 2; history.go). KindRevAt is the
	// kind object's newest revision at or before an index. ListAsOf and ObjectAsOf read a
	// tenant's objects of a kind as they were then, by the names they had then; ObjectAsOf
	// takes the live one of a name, or the one written last. RefsFromAt is the references an
	// object held then, from the reference history: ErrRefsUnknown before the store kept it.
	// IndexAt is the last entry at or before a commit time in ms (ErrBeforeFirst before the
	// bootstrap), and CommitTimeAt an index's commit time. Changed is a tenant diff.
	KindRevAt(kind ident.ID, at rev.Index) (kinds.KindRev, error)
	ListAsOf(at rev.Index, tenant, kind ident.ID, from Position, limit int) ([]Object, Position, error)
	ObjectAsOf(at rev.Index, tenant, kind ident.ID, name string) (Object, error)
	RefsFromAt(at rev.Index, id ident.ID) ([]Referrer, error)
	IndexAt(ms int64) (rev.Index, error)
	CommitTimeAt(at rev.Index) (int64, error)
	Changed(tenant ident.ID, a, b rev.Index) ([]ChangedObject, error)
	Approval(id ident.ID) (ApprovalRecord, error)
	SchemaObjects() (int, error)
	// LiveCount counts the live objects of the kind object kind, in every tenant and every
	// revision of the kind, as one row of the read's budget.
	LiveCount(kind ident.ID) (int, error)
	// Holding counts the live and retiring objects of the kind object kind in one tenant, in
	// every revision's tables, as one row of the read's budget per table: what a scan of the
	// kind in that tenant must read (admission's migration check).
	Holding(tenant, kind ident.ID) (int, error)
	// KindTenants lists the tenants that hold a kind of this name.
	KindTenants(name string) ([]ident.ID, error)
	// OutcomeCount counts a changeset's outcome rows in one row of the read's budget.
	OutcomeCount(changeset ident.ID) (int, error)
	// WithoutOutcomes counts changesets, and those with no outcome row: always 0 while every
	// changeset's entry writes its outcomes.
	WithoutOutcomes() (changesets, without int, err error)
	// Belonging lists the objects of the decision kind kind (the kind object's identity) that
	// belong to target, through their belongs-to references.
	Belonging(target, kind ident.ID) ([]Object, error)
	// Retiring lists every retiring object, of every declared kind in every tenant: what a
	// retirement has still to complete. It reads one table per kind.
	Retiring() ([]Object, error)
	// ByIndex lists the objects of the kind kind (the kind object's identity) whose one indexed
	// field is v. For a declared kind these are the live objects only.
	ByIndex(kind ident.ID, v kinds.Value) ([]Object, error)
	// Where lists the rows of the decision kind kind (the kind object's identity) whose field
	// named field is v. It reads the whole kind: the controller runtime's start-up read uses
	// it for the outcomes still progressing (plans/controllers.md, slice 2).
	Where(kind ident.ID, field string, v kinds.Value) ([]Object, error)
	// Decisions lists up to limit decision records after the log index after, in log order.
	Decisions(after rev.Index, f DecisionFilter, limit int) ([]DecisionRecord, error)
	// DecisionTimes gives the running times, in ms, of the newest and of the nth newest
	// decision controller has made about target, as one row of the read's budget (budget.go).
	DecisionTimes(controller, target ident.ID, n int) (newest, nth int64, have int, err error)
	// Actors lists every actor object, retired ones included, oldest first.
	Actors() ([]Actor, error)
	// ActorName shows an actor as the scripts and people read it: "owner", "owner via
	// agent-a", "controller:instances", "node:fake-a" or "release", with " (retired)" once
	// its token is gone. An identity with no actor shows as itself.
	ActorName(id ident.ID) string
	// Grants lists the live grants.
	Grants() ([]Grant, error)
	// Times are the last applied entry's commit time and running time, in ms.
	Times() (time, running int64, err error)
	// RunningAt is the running time, in ms, of the entry at index i. Deadlines and backoffs
	// are measured from it.
	RunningAt(i rev.Index) (int64, error)
	// ClusterVersion is the version recorded at bootstrap, or by the last finalize entry.
	ClusterVersion() (int, error)
	// Usage is what one tenant has been charged, by share and actor, and the index usage
	// counts from (usage.go).
	Usage(tenant ident.ID) (Usage, error)
	// Budgets is one tenant's write budget levels, and the release's actor (budget.go).
	Budgets(tenant ident.ID) (Budgets, error)
	Close() error
}

type Tenant struct {
	ID, Parent ident.ID // the root's parent is itself
	Path       string
}

// Referrer is one reference from an object's field to a target.
type Referrer struct {
	From       Object
	Field      kinds.FieldID
	Pos        int
	Target     ident.ID // zero while unresolved
	Obligation entry.Obligation
	// The target as named: its tenant, kind (the kind object) and name.
	TargetTenant, TargetKind ident.ID
	TargetName               string
}

// RefKey names one reference: the referring object, the field and the position. It is the
// key of store_refs, and the order Referrers reads in.
type RefKey struct {
	Src   ident.ID
	Field kinds.FieldID
	Pos   int
}

// Actor is one actor object.
type Actor struct {
	ID      ident.ID
	Display string // the name its token gives
	Type    string // person, agent, node, controller or release
	For     ident.ID
	State   State
}

// Grant is one grant object: a role for an actor on a tenant.
type Grant struct {
	ID, Actor, Tenant ident.ID
	Role              string
}

type StoredRequest struct {
	Actor               ident.ID
	ID                  ident.ID
	Content             entry.Hash
	Changeset, Approval ident.ID
	Reply               json.RawMessage
	Index               rev.Index
}

type ChangesetRecord struct {
	ID, Tenant          ident.ID
	Writer, Agent       ident.ID
	RequestID, Approval ident.ID
	DiffHash            entry.Hash
	Changes             int
	Index               rev.Index
}

// DecisionFilter narrows Decisions. Zero fields match all. Kind matches a record that wrote
// any row of that kind (by name).
type DecisionFilter struct {
	Tenant, Target ident.ID
	Kind           string
	Controller     ident.ID
	// Newest gives only the newest matching record, as one row of the read's budget.
	Newest bool
}

// DecisionRecord is one decision as store_decisions keeps it.
type DecisionRecord struct {
	ID, Tenant, Target ident.ID
	Controller         ident.ID
	RequestID          ident.ID
	Reason             string
	Rows               []DecisionRow
	Index              rev.Index
	// The cause: nil and zero for a decision that recorded none.
	Trigger *entry.Trigger
	ReadAt  rev.Index
	DeclRev rev.Revision
}

// DecisionRow is one object a decision wrote.
type DecisionRow struct {
	Op   entry.Op     `json:"op"`
	Kind string       `json:"kind"`
	ID   ident.ID     `json:"id"`
	Name string       `json:"name"`
	Rev  rev.Revision `json:"rev"`
	Note string       `json:"note,omitempty"`
}

type ApprovalRecord struct {
	ID, Tenant    ident.ID
	Writer, Agent ident.ID // the approver
	For           ident.ID // the proposer, who alone applies it
	Input, Diff   json.RawMessage
	DiffHash      entry.Hash
	Policies      []string
	Index         rev.Index
}

// Names adapts a view to what entry.Canonical needs.
func Names(v View) entry.Names { return names{v} }

type names struct{ v View }

func (n names) KindRev(id ident.ID) (kinds.KindRev, bool) {
	kr, err := n.v.KindRev(id)
	return kr, err == nil
}

func (n names) KindName(kind ident.ID) (string, bool) {
	o, err := n.v.ObjectByID(kind)
	return o.Name, err == nil
}

func (n names) TenantPath(id ident.ID) (string, bool) {
	t, err := n.v.TenantByID(id)
	return t.Path, err == nil
}

type view struct {
	s      *store
	r      *member.ReadTx
	cancel context.CancelFunc
	budget Budget
	rows   int
	seed   *seedInfo
	index  rev.Index
	names  map[ident.ID]string // ActorName's answers, for this read
	// The kind revisions this read has resolved, at its own index: each kind object's current
	// revision, and the revision an object stored under a revision reads as (view.effective).
	cur, eff map[ident.ID]kinds.KindRev
	revs     map[ident.ID][]revAt // every revision of a kind, for history reads (history.go)
	held     *heldRead            // the nested-read check's record (readcheck.go)
	free     func()               // gives the reader's place back to its counter, once (readers.go)
	bfrom    *Budgets             // whether levels are kept, and the release's actor, read once (budget.go)
}

// read opens a view with one of p's readers. The nested-read check comes first, so a nested
// read fails at once and never waits for a reader. The budget's time starts once the reader
// is held: a wait for one is bounded by ReadWait, not by the budget.
func (s *store) read(ctx context.Context, b Budget, p *readers) (View, error) {
	if b.Rows == 0 && b.Time == 0 {
		b = DefaultBudget
	}
	held, err := noteRead()
	if err != nil {
		return nil, err
	}
	release, err := p.take(ctx, held)
	if err != nil {
		forgetRead(held)
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, b.Time)
	// A view whose budget ends gives its connection back (database/sql rolls the read back),
	// so its place goes back too, whether or not it is ever closed.
	context.AfterFunc(ctx, release)
	r, err := s.m.Read(ctx)
	if err != nil {
		forgetRead(held)
		cancel()
		release()
		return nil, budgetErr(err)
	}
	si, err := s.seedInfo(r)
	if err != nil {
		forgetRead(held)
		r.Close()
		cancel()
		release()
		return nil, budgetErr(err)
	}
	v := &view{s: s, r: r, cancel: cancel, budget: b, seed: si, held: held, free: release}
	v.index = rev.Index{Gen: s.generation(), I: r.Applied()}
	return v, nil
}

func budgetErr(err error) error {
	if errors.Is(err, context.DeadlineExceeded) {
		return fmt.Errorf("%w: %v", ErrBudget, err)
	}
	return err
}

func (v *view) Index() rev.Index { return v.index }

func (v *view) Close() error {
	forgetRead(v.held)
	err := v.r.Close()
	v.cancel()
	v.free()
	return err
}

func (v *view) bootstrapped() error {
	if v.seed == nil {
		return fmt.Errorf("the store has no seed yet: %w", ErrNotFound)
	}
	return nil
}

// count charges n rows to the budget.
func (v *view) count(n int) error {
	v.rows += n
	if v.budget.Rows > 0 && v.rows > v.budget.Rows {
		return fmt.Errorf("%w: more than %d rows", ErrBudget, v.budget.Rows)
	}
	return nil
}

func (v *view) row(q string, args ...any) member.Row {
	return budgetRow{v.r.QueryRow(q, args...), v}
}

type budgetRow struct {
	r member.Row
	v *view
}

func (b budgetRow) Scan(dest ...any) error {
	err := b.r.Scan(dest...)
	if err == nil {
		err = b.v.count(1)
	}
	if errors.Is(err, member.ErrNoRows) {
		return ErrNotFound
	}
	return budgetErr(err)
}

// each runs q and calls f for every row, charging each to the budget.
func (v *view) each(f func(scan func(...any) error) error, q string, args ...any) error {
	rows, err := v.r.Query(q, args...)
	if err != nil {
		return budgetErr(err)
	}
	defer rows.Close()
	for rows.Next() {
		if err := v.count(1); err != nil {
			return err
		}
		if err := f(rows.Scan); err != nil {
			return err
		}
	}
	return budgetErr(rows.Err())
}

// MaxTenantDepth is how many tenants deep below the root the view resolves names and kinds.
// Admission refuses a tenant deeper than this (P0208), so every tenant that exists is usable.
const MaxTenantDepth = 64

func (v *view) KindRev(id ident.ID) (kinds.KindRev, error) { return v.s.kindRev(v.r, id) }

func (v *view) Tenant(path string) (Tenant, error) {
	if err := v.bootstrapped(); err != nil {
		return Tenant{}, err
	}
	parts := strings.Split(path, "/")
	if parts[0] != kinds.RootTenant {
		return Tenant{}, fmt.Errorf("tenant %q: a path starts at %s: %w", path, kinds.RootTenant, ErrNotFound)
	}
	t := Tenant{ID: v.seed.root, Parent: v.seed.root, Path: kinds.RootTenant}
	tt, err := v.kindTable(v.seed.tenantKind)
	if err != nil {
		return Tenant{}, err
	}
	for _, name := range parts[1:] {
		var id []byte
		err := v.row(fmt.Sprintf(`SELECT id FROM %s WHERE tenant = ? AND name = ? AND state = 0`, tt), b(t.ID), name).Scan(&id)
		if err != nil {
			return Tenant{}, fmt.Errorf("tenant %q: %w", path, err)
		}
		t = Tenant{ID: ident.ID(id), Parent: t.ID, Path: t.Path + "/" + name}
	}
	return t, nil
}

func (v *view) TenantByID(id ident.ID) (Tenant, error) {
	if err := v.bootstrapped(); err != nil {
		return Tenant{}, err
	}
	t := Tenant{ID: id}
	tt, err := v.kindTable(v.seed.tenantKind)
	if err != nil {
		return Tenant{}, err
	}
	var path []string
	for depth := 0; ; depth++ {
		if id == v.seed.root {
			path = append(path, kinds.RootTenant)
			if t.Parent.IsZero() {
				t.Parent = id
			}
			break
		}
		if depth > MaxTenantDepth {
			return Tenant{}, fmt.Errorf("tenant %s: deeper than %d", t.ID, MaxTenantDepth)
		}
		var parent []byte
		var name string
		if err := v.row(fmt.Sprintf(`SELECT tenant, name FROM %s WHERE id = ?`, tt), b(id)).Scan(&parent, &name); err != nil {
			return Tenant{}, fmt.Errorf("tenant %s: %w", t.ID, err)
		}
		if t.Parent.IsZero() {
			t.Parent = ident.ID(parent)
		}
		path = append(path, name)
		id = ident.ID(parent)
	}
	for i, j := 0, len(path)-1; i < j; i, j = i+1, j-1 {
		path[i], path[j] = path[j], path[i]
	}
	t.Path = strings.Join(path, "/")
	return t, nil
}

func (v *view) Kind(tenant ident.ID, name string) (kinds.KindRev, error) {
	if err := v.bootstrapped(); err != nil {
		return kinds.KindRev{}, err
	}
	for depth := 0; depth <= MaxTenantDepth; depth++ {
		var id []byte
		err := v.row(`SELECT id FROM store_kind_revs WHERE tenant = ? AND name = ? ORDER BY n DESC LIMIT 1`, b(tenant), name).Scan(&id)
		if err == nil {
			return v.KindRev(ident.ID(id))
		}
		if !errors.Is(err, ErrNotFound) {
			return kinds.KindRev{}, err
		}
		if tenant == v.seed.root {
			break
		}
		t, err := v.TenantByID(tenant)
		if err != nil {
			return kinds.KindRev{}, err
		}
		tenant = t.Parent
	}
	return kinds.KindRev{}, fmt.Errorf("kind %q: %w", name, ErrNotFound)
}

// currentRev is the newest kind revision of the kind object kind, at this read's index.
func (v *view) currentRev(kind ident.ID) (kinds.KindRev, error) {
	if kr, ok := v.cur[kind]; ok {
		return kr, nil
	}
	var id []byte
	if err := v.row(`SELECT id FROM store_kind_revs WHERE kind = ? ORDER BY n DESC LIMIT 1`, b(kind)).Scan(&id); err != nil {
		return kinds.KindRev{}, fmt.Errorf("kind %s: %w", kind, err)
	}
	kr, err := v.KindRev(ident.ID(id))
	if err != nil {
		return kinds.KindRev{}, err
	}
	if v.cur == nil {
		v.cur = map[ident.ID]kinds.KindRev{}
	}
	v.cur[kind] = kr
	return kr, nil
}

// tables names the tables that hold kr's rows: those of the first revision of its extends
// chain (plans/stage3.md, decision 2).
func (v *view) tables(kr kinds.KindRev) (string, string, error) {
	root, err := v.s.tableRoot(v.r, kr)
	if err != nil {
		return "", "", err
	}
	return table(root), history(root), nil
}

// kindTable names the table of the kind object kind, with its current revision.
func (v *view) kindTable(kind ident.ID) (string, error) {
	kr, err := v.currentRev(kind)
	if err != nil {
		return "", err
	}
	t, _, err := v.tables(kr)
	return t, err
}

// effective is the revision an object stored under the revision id reads as, at this read's
// index: its kind's newest revision whose rows are in the same tables (plans/stage3.md, slice
// 1). A row in a table that an extending revision has widened has every column of the newest
// one, the ones added after it holding their defaults. So an object reports its kind's current
// revision, and admission writes its next row under that revision.
func (v *view) effective(id ident.ID) (kinds.KindRev, error) {
	if kr, ok := v.eff[id]; ok {
		return kr, nil
	}
	kr, err := v.KindRev(id)
	if err != nil {
		return kinds.KindRev{}, err
	}
	cur, err := v.currentRev(kr.Kind)
	if err != nil {
		return kinds.KindRev{}, err
	}
	if cur.ID != kr.ID {
		root, err := v.s.tableRoot(v.r, kr)
		if err != nil {
			return kinds.KindRev{}, err
		}
		// The newest revision of the kind on the same tables: the current one unless a later
		// revision has tables of its own (an incompatible change, which slice 1 does not make).
		var later [][]byte
		if err := v.each(func(scan func(...any) error) error {
			var x []byte
			err := scan(&x)
			later = append(later, x)
			return err
		}, `SELECT id FROM store_kind_revs WHERE kind = ? AND n > ? ORDER BY n DESC`, b(kr.Kind), kr.N); err != nil {
			return kinds.KindRev{}, err
		}
		for _, x := range later {
			c, err := v.KindRev(ident.ID(x))
			if err != nil {
				return kinds.KindRev{}, err
			}
			if r, err := v.s.tableRoot(v.r, c); err != nil {
				return kinds.KindRev{}, err
			} else if r == root {
				kr = c
				break
			}
		}
	}
	if v.eff == nil {
		v.eff = map[ident.ID]kinds.KindRev{}
	}
	v.eff[id] = kr
	return kr, nil
}

// scanObject reads one row of a kind revision's table, in columns(kr) order.
func scanObject(kr kinds.KindRev, scan func(...any) error) (Object, error) {
	var id, tenant, cs []byte
	var gen, rv, idx int64
	var state int
	var source *string
	o := Object{Kind: kr.Kind, KindRev: kr.ID, Fields: map[kinds.FieldID]kinds.Value{}}
	vals := make([]any, len(kr.Fields))
	dest := []any{&id, &tenant, &o.Name, &gen, &rv, &o.Writer, &cs, &idx, &state, &source}
	for i := range vals {
		dest = append(dest, &vals[i])
	}
	if err := scan(dest...); err != nil {
		return Object{}, err
	}
	o.ID, o.Tenant, o.Changeset = ident.ID(id), ident.ID(tenant), ident.ID(cs)
	o.Rev = rev.Revision{Gen: rev.Gen(gen), N: uint64(rv)}
	o.Index = rev.Index{Gen: rev.Gen(gen), I: uint64(idx)}
	o.State = State(state)
	if source != nil {
		o.Source = &entry.Source{}
		if err := json.Unmarshal([]byte(*source), o.Source); err != nil {
			return Object{}, fmt.Errorf("object %s: its source: %w", o.ID, err)
		}
	}
	for i, f := range kr.Fields {
		val, err := fromSQL(f, vals[i])
		if err != nil {
			return Object{}, err
		}
		o.Fields[f.ID] = val
	}
	return o, nil
}

func (v *view) Object(tenant, kind ident.ID, name string) (Object, error) {
	kr, err := v.currentRev(kind)
	if err != nil {
		return Object{}, err
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return Object{}, err
	}
	return v.first(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE tenant = ? AND name = ? AND state = 0`, columns(kr), t), b(tenant), name)
}

// first returns the first row of q, or ErrNotFound.
func (v *view) first(kr kinds.KindRev, q string, args ...any) (Object, error) {
	var out []Object
	err := v.each(func(scan func(...any) error) error {
		o, err := scanObject(kr, scan)
		out = append(out, o)
		return err
	}, q+" LIMIT 1", args...)
	if err != nil {
		return Object{}, err
	}
	if len(out) == 0 {
		return Object{}, ErrNotFound
	}
	return out[0], nil
}

func (v *view) all(kr kinds.KindRev, q string, args ...any) ([]Object, error) {
	var out []Object
	err := v.each(func(scan func(...any) error) error {
		o, err := scanObject(kr, scan)
		out = append(out, o)
		return err
	}, q, args...)
	return out, err
}

// krOf is the revision the object id reads as, and the tables that hold it.
func (v *view) krOf(id ident.ID) (kr kinds.KindRev, t, h string, err error) {
	var krID []byte
	if err := v.row(`SELECT kind_rev FROM store_objects WHERE id = ?`, b(id)).Scan(&krID); err != nil {
		return kinds.KindRev{}, "", "", fmt.Errorf("object %s: %w", id, err)
	}
	if kr, err = v.effective(ident.ID(krID)); err != nil {
		return kinds.KindRev{}, "", "", err
	}
	t, h, err = v.tables(kr)
	return kr, t, h, err
}

func (v *view) ObjectByID(id ident.ID) (Object, error) {
	if err := v.bootstrapped(); err != nil {
		return Object{}, err
	}
	kr, t, _, err := v.krOf(id)
	if err != nil {
		return Object{}, err
	}
	o, err := v.first(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE id = ?`, columns(kr), t), b(id))
	if err != nil {
		return Object{}, fmt.Errorf("object %s: %w", id, err)
	}
	return o, nil
}

// Position is where a paged List or ListAsOf goes on from. The zero Position is the first
// page. Each call returns the Position after the last object it gave, Done when there is no
// more. A caller hands back the Position it was given and builds none: the order, by name and
// then identity, is the store's. Retired objects can share a name with a live one, so a page
// that went on from a name alone would skip the rest of that name's objects at a boundary
// (found by slice 3's verification).
type Position struct {
	name string
	id   ident.ID
	done bool
}

// Done says the last page has been read.
func (p Position) Done() bool { return p.done }

// ListAll is every object of a kind in a tenant, live, retiring and gone, read page by page
// through v: for a caller that needs all of them, not the first page.
func ListAll(v View, tenant, kind ident.ID) ([]Object, error) {
	var out []Object
	for at := (Position{}); !at.Done(); {
		objs, next, err := v.List(tenant, kind, at, 0)
		if err != nil {
			return nil, err
		}
		out = append(out, objs...)
		at = next
	}
	return out, nil
}

// passed says o is at or before p in the store's order.
func (p Position) passed(o Object) bool {
	return cmp.Or(cmp.Compare(o.Name, p.name), slices.Compare(o.ID[:], p.id[:])) <= 0
}

// nextPosition is the Position after a page of objs read with limit.
func nextPosition(objs []Object, limit int) Position {
	if len(objs) < limit {
		return Position{done: true}
	}
	last := objs[len(objs)-1]
	return Position{name: last.Name, id: last.ID}
}

// afterSQL is the condition, on the columns name and id, for the rows after p, and its
// arguments. The first term keeps the (tenant, name) index's range.
func afterSQL(p Position) (string, []any) {
	return `name >= ? AND (name > ? OR id > ?)`, []any{p.name, p.name, b(p.id)}
}

func (v *view) List(tenant, kind ident.ID, from Position, limit int) ([]Object, Position, error) {
	if from.done {
		return nil, from, nil
	}
	kr, err := v.currentRev(kind)
	if err != nil {
		return nil, Position{}, err
	}
	if limit <= 0 {
		limit = 1000
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return nil, Position{}, err
	}
	cond, args := afterSQL(from)
	objs, err := v.all(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE tenant = ? AND %s ORDER BY name, id LIMIT ?`, columns(kr), t, cond),
		append(append([]any{b(tenant)}, args...), limit)...)
	if err != nil {
		return nil, Position{}, err
	}
	return objs, nextPosition(objs, limit), nil
}

func (v *view) refs(withFrom bool, q string, args ...any) ([]Referrer, error) {
	type raw struct {
		src, target, tenant, kind []byte
		field, pos                int64
		obl                       int
		name                      string
	}
	var rs []raw
	err := v.each(func(scan func(...any) error) error {
		var r raw
		err := scan(&r.src, &r.field, &r.pos, &r.target, &r.obl, &r.tenant, &r.kind, &r.name)
		rs = append(rs, r)
		return err
	}, q, args...)
	if err != nil {
		return nil, err
	}
	var out []Referrer
	for _, r := range rs {
		ref := Referrer{Field: kinds.FieldID(r.field), Pos: int(r.pos), Obligation: entry.Obligation(r.obl),
			TargetTenant: ident.ID(r.tenant), TargetKind: ident.ID(r.kind), TargetName: r.name}
		if withFrom {
			from, err := v.ObjectByID(ident.ID(r.src))
			if err != nil {
				return nil, err
			}
			ref.From = from
		} else {
			ref.From.ID = ident.ID(r.src)
		}
		if r.target != nil {
			ref.Target = ident.ID(r.target)
		}
		out = append(out, ref)
	}
	return out, nil
}

const refCols = `src, field, pos, target, obligation, tenant, kind, name`

func (v *view) Referrers(target ident.ID) ([]Referrer, error) {
	return v.refs(true, `SELECT `+refCols+` FROM store_refs WHERE target = ? AND obligation = ? ORDER BY src, field, pos`,
		b(target), int(entry.Dependency))
}

func (v *view) ReferrersPage(target ident.ID, after RefKey, limit int) ([]Referrer, error) {
	if limit <= 0 {
		limit = 1000
	}
	return v.refs(true, `SELECT `+refCols+` FROM store_refs WHERE target = ? AND obligation = ? AND (src, field, pos) > (?, ?, ?)
		ORDER BY src, field, pos LIMIT ?`, b(target), int(entry.Dependency), b(after.Src), int64(after.Field), after.Pos, limit)
}

func (v *view) ReferrerCount(target ident.ID) (int, error) {
	var n int
	err := v.row(`SELECT count(*) FROM store_refs WHERE target = ? AND obligation = ?`, b(target), int(entry.Dependency)).Scan(&n)
	return n, err
}

func (v *view) Waiting(tenant, kind ident.ID, name string) ([]Referrer, error) {
	return v.refs(true, `SELECT `+refCols+` FROM store_refs WHERE tenant = ? AND kind = ? AND name = ? AND target IS NULL ORDER BY src, field, pos`,
		b(tenant), b(kind), name)
}

func (v *view) RefsFrom(id ident.ID) ([]Referrer, error) {
	return v.refs(false, `SELECT `+refCols+` FROM store_refs WHERE src = ? ORDER BY field, pos`, b(id))
}

func (v *view) Request(actor ident.ID, id ident.ID) (StoredRequest, bool, error) {
	var content, cs, ap []byte
	var reply string
	var gen, idx int64
	err := v.row(`SELECT content, changeset, approval, reply, gen, log_index FROM store_requests WHERE actor = ? AND id = ?`, b(actor), b(id)).
		Scan(&content, &cs, &ap, &reply, &gen, &idx)
	if errors.Is(err, ErrNotFound) {
		return StoredRequest{}, false, nil
	}
	if err != nil {
		return StoredRequest{}, false, err
	}
	r := StoredRequest{Actor: actor, ID: id, Reply: json.RawMessage(reply), Index: rev.Index{Gen: rev.Gen(gen), I: uint64(idx)}}
	copy(r.Content[:], content)
	copy(r.Changeset[:], cs)
	copy(r.Approval[:], ap)
	return r, true, nil
}

func (v *view) Changesets(tenant ident.ID, after ident.ID, limit int) ([]ChangesetRecord, error) {
	if limit <= 0 {
		limit = 1000
	}
	var out []ChangesetRecord
	err := v.each(func(scan func(...any) error) error {
		var id, t, req, ap, hash []byte
		var c ChangesetRecord
		var gen, idx int64
		if err := scan(&id, &t, &c.Writer, &c.Agent, &req, &ap, &hash, &c.Changes, &gen, &idx); err != nil {
			return err
		}
		c.ID, c.Tenant = ident.ID(id), ident.ID(t)
		copy(c.RequestID[:], req)
		copy(c.Approval[:], ap)
		copy(c.DiffHash[:], hash)
		c.Index = rev.Index{Gen: rev.Gen(gen), I: uint64(idx)}
		out = append(out, c)
		return nil
	}, `SELECT id, tenant, writer, agent, request_id, approval, diff_hash, changes, gen, log_index FROM store_changesets
		WHERE tenant = ? AND id > ? ORDER BY id LIMIT ?`, b(tenant), b(after), limit)
	return out, err
}

// Changeset reads one changeset's record by its identity.
func (v *view) Changeset(id ident.ID) (ChangesetRecord, bool, error) {
	var cid, t, req, ap, hash []byte
	var c ChangesetRecord
	var gen, idx int64
	err := v.row(`SELECT id, tenant, writer, agent, request_id, approval, diff_hash, changes, gen, log_index FROM store_changesets WHERE id = ?`, b(id)).
		Scan(&cid, &t, &c.Writer, &c.Agent, &req, &ap, &hash, &c.Changes, &gen, &idx)
	if errors.Is(err, ErrNotFound) {
		return ChangesetRecord{}, false, nil
	}
	if err != nil {
		return ChangesetRecord{}, false, err
	}
	c.ID, c.Tenant = ident.ID(cid), ident.ID(t)
	copy(c.RequestID[:], req)
	copy(c.Approval[:], ap)
	copy(c.DiffHash[:], hash)
	c.Index = rev.Index{Gen: rev.Gen(gen), I: uint64(idx)}
	return c, true, nil
}

func (v *view) Outcomes(changeset ident.ID) ([]Object, error) {
	if err := v.bootstrapped(); err != nil {
		return nil, err
	}
	kr, err := v.currentRev(v.seed.outcomeKind)
	if err != nil {
		return nil, err
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return nil, err
	}
	f, ok := kr.FieldByName("changeset")
	if !ok {
		return nil, errors.New("the outcome kind has no changeset field")
	}
	return v.all(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE %s = ? ORDER BY id`, columns(kr), t, col(f.ID)), changeset.String())
}

func (v *view) Approval(id ident.ID) (ApprovalRecord, error) {
	var t, hash []byte
	var input, diff, pol string
	var gen, idx int64
	a := ApprovalRecord{ID: id}
	err := v.row(`SELECT tenant, writer, agent, for_actor, input, diff, diff_hash, policies, gen, log_index FROM store_approvals WHERE id = ?`, b(id)).
		Scan(&t, &a.Writer, &a.Agent, &a.For, &input, &diff, &hash, &pol, &gen, &idx)
	if err != nil {
		return ApprovalRecord{}, fmt.Errorf("approval %s: %w", id, err)
	}
	a.Tenant = ident.ID(t)
	a.Input, a.Diff = json.RawMessage(input), json.RawMessage(diff)
	copy(a.DiffHash[:], hash)
	a.Index = rev.Index{Gen: rev.Gen(gen), I: uint64(idx)}
	return a, json.Unmarshal([]byte(pol), &a.Policies)
}

func (v *view) LiveCount(kind ident.ID) (int, error) {
	return v.countKind(kind, fmt.Sprintf(`state = %d`, Live))
}

func (v *view) Holding(tenant, kind ident.ID) (int, error) {
	return v.countKind(kind, fmt.Sprintf(`tenant = ? AND state IN (%d, %d)`, Live, Retiring), b(tenant))
}

// countKind counts the rows of every table of the kind object kind that meet cond.
func (v *view) countKind(kind ident.ID, cond string, args ...any) (int, error) {
	var revs [][]byte
	if err := v.each(func(scan func(...any) error) error {
		var id []byte
		if err := scan(&id); err != nil {
			return err
		}
		revs = append(revs, id)
		return nil
	}, `SELECT id FROM store_kind_revs WHERE kind = ?`, b(kind)); err != nil {
		return 0, err
	}
	// Revisions that extend another share its tables: each table is counted once.
	total := 0
	counted := map[string]bool{}
	for _, id := range revs {
		kr, err := v.KindRev(ident.ID(id))
		if err != nil {
			return 0, err
		}
		t, _, err := v.tables(kr)
		if err != nil {
			return 0, err
		}
		if counted[t] {
			continue
		}
		counted[t] = true
		var n int
		if err := v.row(fmt.Sprintf(`SELECT count(*) FROM %s WHERE %s`, t, cond), args...).Scan(&n); err != nil {
			return 0, err
		}
		total += n
	}
	return total, nil
}

func (v *view) SchemaObjects() (int, error) {
	var n int
	err := v.row(`SELECT count(*) FROM sqlite_schema`).Scan(&n)
	return n, err
}

func (v *view) WithoutOutcomes() (int, int, error) {
	if err := v.bootstrapped(); err != nil {
		return 0, 0, err
	}
	kr, err := v.currentRev(v.seed.outcomeKind)
	if err != nil {
		return 0, 0, err
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return 0, 0, err
	}
	f, ok := kr.FieldByName("changeset")
	if !ok {
		return 0, 0, errors.New("the outcome kind has no changeset field")
	}
	have := map[string]bool{}
	err = v.each(func(scan func(...any) error) error {
		var cs string
		err := scan(&cs)
		have[cs] = true
		return err
	}, fmt.Sprintf(`SELECT DISTINCT %s FROM %s`, col(f.ID), t))
	if err != nil {
		return 0, 0, err
	}
	total, without := 0, 0
	err = v.each(func(scan func(...any) error) error {
		var id []byte
		if err := scan(&id); err != nil {
			return err
		}
		total++
		if !have[ident.ID(id).String()] {
			without++
		}
		return nil
	}, `SELECT id FROM store_changesets`)
	return total, without, err
}

func (v *view) OutcomeCount(changeset ident.ID) (int, error) {
	if err := v.bootstrapped(); err != nil {
		return 0, err
	}
	kr, err := v.currentRev(v.seed.outcomeKind)
	if err != nil {
		return 0, err
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return 0, err
	}
	f, ok := kr.FieldByName("changeset")
	if !ok {
		return 0, errors.New("the outcome kind has no changeset field")
	}
	n := 0
	err = v.each(func(scan func(...any) error) error { return scan(&n) },
		fmt.Sprintf(`SELECT count(*) FROM %s WHERE %s = ?`, t, col(f.ID)), changeset.String())
	return n, err
}

func (v *view) KindTenants(name string) ([]ident.ID, error) {
	var out []ident.ID
	err := v.each(func(scan func(...any) error) error {
		var t []byte
		err := scan(&t)
		out = append(out, ident.ID(t))
		return err
	}, `SELECT DISTINCT tenant FROM store_kind_revs WHERE name = ?`, name)
	return out, err
}

func (v *view) Belonging(target, kind ident.ID) ([]Object, error) {
	var ids []ident.ID
	err := v.each(func(scan func(...any) error) error {
		var id []byte
		err := scan(&id)
		ids = append(ids, ident.ID(id))
		return err
	}, `SELECT DISTINCT r.src FROM store_refs r JOIN store_objects o ON o.id = r.src JOIN store_kind_revs k ON k.id = o.kind_rev
		WHERE r.target = ? AND r.obligation = ? AND k.kind = ? ORDER BY r.src`, b(target), int(entry.BelongsTo), b(kind))
	if err != nil {
		return nil, err
	}
	out := make([]Object, 0, len(ids))
	for _, id := range ids {
		o, err := v.ObjectByID(id)
		if err != nil {
			return nil, err
		}
		out = append(out, o)
	}
	return out, nil
}

func (v *view) Retiring() ([]Object, error) {
	if err := v.bootstrapped(); err != nil {
		return nil, err
	}
	var kindIDs []ident.ID
	if err := v.each(func(scan func(...any) error) error {
		var k []byte
		err := scan(&k)
		kindIDs = append(kindIDs, ident.ID(k))
		return err
	}, `SELECT DISTINCT kind FROM store_kind_revs ORDER BY kind`); err != nil {
		return nil, err
	}
	var out []Object
	for _, k := range kindIDs {
		rs, err := v.revsOf(k)
		if err != nil {
			return nil, err
		}
		if rs[len(rs)-1].kr.Class != kinds.Declared {
			continue
		}
		for _, r := range roots(rs) {
			objs, err := v.all(r.kr, fmt.Sprintf(`SELECT %s FROM %s WHERE state = %d ORDER BY id`, columns(r.kr), table(r.root), Retiring))
			if err != nil {
				return nil, err
			}
			out = append(out, objs...) // read as a current read does: in the table's newest revision
		}
	}
	return out, nil
}

func (v *view) ByIndex(kind ident.ID, val kinds.Value) ([]Object, error) {
	kr, err := v.currentRev(kind)
	if err != nil {
		return nil, err
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return nil, err
	}
	for _, f := range kr.Fields {
		if f.Indexed && kr.Class == kinds.Decision {
			return v.all(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE %s = ? ORDER BY id`, columns(kr), t, col(f.ID)), toSQL(val))
		}
		if f.Indexed { // a declared kind's: its live objects, through the partial index
			return v.all(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE %s = ? AND state = 0 ORDER BY id`, columns(kr), t, col(f.ID)), toSQL(val))
		}
	}
	return nil, fmt.Errorf("kind %s has no indexed field", kr.Name)
}

func (v *view) Where(kind ident.ID, field string, val kinds.Value) ([]Object, error) {
	kr, err := v.currentRev(kind)
	if err != nil {
		return nil, err
	}
	f, ok := kr.FieldByName(field)
	if !ok || kr.Class != kinds.Decision {
		return nil, fmt.Errorf("kind %s is not a decision kind with a field %q", kr.Name, field)
	}
	t, _, err := v.tables(kr)
	if err != nil {
		return nil, err
	}
	return v.all(kr, fmt.Sprintf(`SELECT %s FROM %s WHERE %s = ? ORDER BY id`, columns(kr), t, col(f.ID)), toSQL(val))
}

// decisionBatch is how many records Decisions reads at a time while it filters by kind.
const decisionBatch = 500

func (v *view) Decisions(after rev.Index, f DecisionFilter, limit int) ([]DecisionRecord, error) {
	if limit <= 0 {
		limit = 1000
	}
	var out []DecisionRecord
	for {
		q := `SELECT id, tenant, target, controller, request_id, reason, rows, gen, log_index, trigger, read_at, decl_rev FROM store_decisions
			WHERE (gen > ? OR (gen = ? AND log_index > ?))`
		args := []any{int64(after.Gen), int64(after.Gen), int64(after.I)}
		if !f.Target.IsZero() {
			q += ` AND target = ?`
			args = append(args, b(f.Target))
		}
		if !f.Tenant.IsZero() {
			q += ` AND tenant = ?`
			args = append(args, b(f.Tenant))
		}
		if !f.Controller.IsZero() {
			q += ` AND controller = ?`
			args = append(args, b(f.Controller))
		}
		if f.Newest {
			q += ` ORDER BY gen DESC, log_index DESC LIMIT 1`
		} else {
			q += ` ORDER BY gen, log_index LIMIT ?`
			args = append(args, decisionBatch)
		}
		n := 0
		err := v.each(func(scan func(...any) error) error {
			var id, t, target, req []byte
			var rows string
			var gen, idx int64
			var d DecisionRecord
			var trig, readAt, declRev *string
			if err := scan(&id, &t, &target, &d.Controller, &req, &d.Reason, &rows, &gen, &idx, &trig, &readAt, &declRev); err != nil {
				return err
			}
			if trig != nil {
				d.Trigger = &entry.Trigger{}
				if err := json.Unmarshal([]byte(*trig), d.Trigger); err != nil {
					return fmt.Errorf("decision %s: its trigger: %w", ident.ID(id), err)
				}
			}
			if readAt != nil {
				d.ReadAt, _ = rev.ParseIndex(*readAt)
			}
			if declRev != nil {
				d.DeclRev, _ = rev.ParseRevision(*declRev)
			}
			n++
			d.ID, d.Tenant = ident.ID(id), ident.ID(t)
			copy(d.Target[:], target)
			copy(d.RequestID[:], req)
			d.Index = rev.Index{Gen: rev.Gen(gen), I: uint64(idx)}
			after = d.Index
			if err := json.Unmarshal([]byte(rows), &d.Rows); err != nil {
				return fmt.Errorf("decision %s: its rows: %w", d.ID, err)
			}
			if f.Kind != "" && !slices.ContainsFunc(d.Rows, func(r DecisionRow) bool { return r.Kind == f.Kind }) {
				return nil
			}
			if len(out) < limit {
				out = append(out, d)
			}
			return nil
		}, q, args...)
		if err != nil {
			return nil, err
		}
		if n < decisionBatch || len(out) >= limit {
			return out, nil
		}
	}
}
