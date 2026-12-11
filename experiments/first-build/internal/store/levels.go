package store

import (
	"errors"
	"fmt"
	"math"
	"math/big"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// Write budgets (plans/write-budgets.md, slices 2 and 3). A tenant whose tenant object has a
// write_budget above zero has two levels, kept by the applier from each entry and the state
// before it, with the entry's own running time, so every member, a replay and a rebuild reach
// the same rows, and the rule can be run again offline over the kept log (nextgen debug
// budgets):
//
//   - its changes level, which refills at its own rate: its budget less the budgets of its
//     nearest budgeted descendants (slice 3, decision 2's option C). A write is charged to the
//     nearest tenant at or above its own that has a budget, so the budgets in a subtree share
//     its top's budget between them and the subtree never writes more than the top allows.
//   - its allowance, which refills at its whole budget and bounds the entries a spent changes
//     level never refuses: deletes and changes to a child's budget (slice 3).
//
// A level holds ten minutes of its rate (C = 10 R), refills at R a minute of running time up to
// C, and falls by each charge. Admission refuses a refusable changeset or approval while its
// changes level is at or below zero, and an entry it otherwise never refuses while its
// allowance is (admission/budget.go); the store refuses nothing.
//
// The level is kept in units of 1/60,000 of a byte, so that a rate of R bytes a minute refills
// exactly R units a millisecond, with no rounding.

// LevelUnit is how many units of a level make one byte.
const LevelUnit = 60_000

// BudgetMinutes is how many minutes of its rate a budget holds when full.
const BudgetMinutes = 10

// MaxBudget is the largest write_budget the tenant kind takes, in bytes a minute (1 TiB). It
// keeps every level's arithmetic inside an int64.
const MaxBudget = 1 << 40

// The tenant kind's budget fields, by name.
const (
	FieldWriteBudget    = "write_budget"
	FieldDecisionBudget = "decision_budget"
)

// ShareAllowance is the share of a budget's second level: the allowance that bounds the
// entries a spent changes level never refuses. Its rate is the tenant's whole write_budget.
const ShareAllowance = "allowance"

// budgetTables are the levels and what the rule needs from the bootstrap. store_budget holds
// one row per tenant and share with a budget: its rate in bytes a minute, its level in
// LevelUnit units and the running time in ms the level was last moved to. A budgeted tenant
// has a row in the changes share, whose rate is its own rate (its budget less what its
// nearest budgeted descendants hold, 0 or more), and one in the allowance share, whose rate is
// its budget. store_budget_from holds the bootstrap's index and the release's actor, whose
// entries no level is charged for. The bootstrap makes both, as it makes the usage tables.
var budgetTables = []string{
	`CREATE TABLE store_budget (tenant BLOB NOT NULL, share TEXT NOT NULL, rate INTEGER NOT NULL,
		level INTEGER NOT NULL, running INTEGER NOT NULL, PRIMARY KEY (tenant, share)) STRICT, WITHOUT ROWID`,
	`CREATE TABLE store_budget_from (id INTEGER PRIMARY KEY CHECK (id = 1), idx INTEGER NOT NULL, release BLOB NOT NULL) STRICT`,
}

// Level is one budget's level: the tenant, its rate in bytes a minute, the level in LevelUnit
// units, and the running time in ms it was moved to.
type Level struct {
	Tenant  ident.ID
	Rate    int64
	Level   int64
	Running int64
}

// Capacity is the most the level holds, in units: ten minutes of its rate. A rate of 0 holds
// nothing; so does one below 0, which only a store written without admission reaches.
func (l Level) Capacity() int64 { return BudgetMinutes * max(l.Rate, 0) * LevelUnit }

// At is the level refilled to the running time run (ms), never above its capacity. A running
// time before the level's own refills nothing. Refill is monotonic in run, so a level read at
// an earlier running time is never above one read at a later one.
func (l Level) At(run int64) int64 {
	c := l.Capacity()
	dt := run - l.Running
	if dt <= 0 || l.Level >= c || l.Rate <= 0 {
		return min(l.Level, c)
	}
	// The level is full once dt passes the time it needs, (c - level) / rate, which may be far
	// more than twenty minutes: a refusable entry takes its whole charge, so a level can be far
	// below -C. Compared by division, so rate * dt is formed only where it fits an int64; a
	// gap past 2^63 units, which only entries committed without admission reach, is refilled
	// in steps that fit.
	lv := l.Level
	for {
		gap, whole := c-lv, lv >= c-math.MaxInt64
		if !whole {
			gap = math.MaxInt64
		}
		d := gap / l.Rate
		if dt <= d {
			return lv + l.Rate*dt
		}
		if whole {
			return c
		}
		lv, dt = lv+l.Rate*d, dt-d
	}
}

// AboveIn is how many ms of running time, from run, the level takes to be above zero: 0 when
// it is already, and -1 when it never will at its rate (a rate of 0: the budgets below it hold
// all of its budget).
func (l Level) AboveIn(run int64) int64 {
	v := l.At(run)
	if v > 0 {
		return 0
	}
	if l.Rate <= 0 {
		return -1
	}
	return (-v)/l.Rate + 1
}

// Bytes shows a level in bytes, rounded toward minus infinity.
func Bytes(units int64) int64 {
	if units >= 0 {
		return units / LevelUnit
	}
	return -((-units + LevelUnit - 1) / LevelUnit)
}

// LevelChange is one level an entry writes: set to Level, or removed.
type LevelChange struct {
	Share  string
	Level  Level
	Remove bool
}

// LevelStep is what one entry does to the levels, by the one rule (StepLevels).
type LevelStep struct {
	// Charged is set when the entry is charged to a level: a changeset or an approval not by
	// the release's actor, in a tenant at or below one with a write budget.
	Charged bool
	// Refusable is false for an entry admission never refuses for a spent changes level
	// (AlwaysAdmitted); such an entry is charged to the allowance as well.
	Refusable bool
	Tenant    ident.ID // the tenant charged: the nearest at or above the entry's with a budget
	Charge    int64    // bytes: ChargeBytes of the entry's size
	Before    int64    // units: the changes level at the entry's running time, before its charge
	After     Level    // the changes level after the charge
	// Allowed is set when the entry is not refusable and was charged to the allowance too;
	// AllowBefore and AllowAfter are then the allowance's.
	Allowed     bool
	AllowBefore int64
	AllowAfter  Level
	// Changes are every level this entry writes, in order, the charge's first; the last of a
	// tenant and share is its row after the entry.
	Changes []LevelChange
}

// LevelTree is what the rule reads of the store as it stood before the entry.
type LevelTree struct {
	// Level reads a tenant's level in a share.
	Level func(t ident.ID, share string) (Level, bool, error)
	// Parent is a tenant's parent; the root's is itself.
	Parent func(t ident.ID) (ident.ID, error)
	// Budgeted is every level in the changes share.
	Budgeted func() ([]Level, error)
}

// levelState is the tree seen through the changes this entry has made so far.
type levelState struct {
	tree    LevelTree
	over    map[[2]string]*LevelChange
	out     []LevelChange
	parents map[ident.ID]ident.ID // read once each
}

func key(t ident.ID, share string) [2]string { return [2]string{string(t[:]), share} }

func (s *levelState) get(t ident.ID, share string) (Level, bool, error) {
	if c, ok := s.over[key(t, share)]; ok {
		return c.Level, !c.Remove, nil
	}
	return s.tree.Level(t, share)
}

func (s *levelState) put(share string, l Level) {
	c := LevelChange{Share: share, Level: l}
	s.over[key(l.Tenant, share)] = &c
	s.out = append(s.out, c)
}

func (s *levelState) remove(t ident.ID, share string) {
	c := LevelChange{Share: share, Level: Level{Tenant: t}, Remove: true}
	s.over[key(t, share)] = &c
	s.out = append(s.out, c)
}

// parent reads a tenant's parent once.
func (s *levelState) parent(t ident.ID) (ident.ID, error) {
	if p, ok := s.parents[t]; ok {
		return p, nil
	}
	p, err := s.tree.Parent(t)
	if err == nil {
		s.parents[t] = p
	}
	return p, err
}

// nearest is the nearest tenant at or above t with a changes level.
func (s *levelState) nearest(t ident.ID) (ident.ID, bool, error) {
	if t.IsZero() {
		return ident.ID{}, false, nil
	}
	for i := 0; i <= MaxTenantDepth+1; i++ {
		if _, ok, err := s.get(t, ShareChanges); err != nil || ok {
			return t, ok, err
		}
		p, err := s.parent(t)
		if err != nil {
			return ident.ID{}, false, err
		}
		if p == t {
			return ident.ID{}, false, nil
		}
		t = p
	}
	return ident.ID{}, false, fmt.Errorf("tenant %s: deeper than %d", t, MaxTenantDepth)
}

// above is the nearest tenant strictly above t with a changes level.
func (s *levelState) above(t ident.ID) (ident.ID, bool, error) {
	p, err := s.parent(t)
	if err != nil || p == t {
		return ident.ID{}, false, err
	}
	return s.nearest(p)
}

// heldBelow is what the budgets below t hold: the sum of the own rates of every budgeted
// tenant strictly below it, which is the sum of the budgets of t's nearest budgeted
// descendants (each budget is its own rate plus what its own nearest budgeted descendants
// hold). Read only when a tenant gains a budget: one pass over the budgeted tenants.
func (s *levelState) heldBelow(t ident.ID) (int64, error) {
	all, err := s.tree.Budgeted()
	if err != nil {
		return 0, err
	}
	seen := map[ident.ID]bool{}
	var sum int64
	add := func(l Level) error {
		if seen[l.Tenant] || l.Tenant == t {
			return nil
		}
		seen[l.Tenant] = true
		cur, ok, err := s.get(l.Tenant, ShareChanges)
		if err != nil || !ok {
			return err
		}
		below, err := s.isBelow(l.Tenant, t)
		if err != nil || !below {
			return err
		}
		sum += cur.Rate
		return nil
	}
	for _, l := range all {
		if err := add(l); err != nil {
			return 0, err
		}
	}
	for _, c := range s.out {
		if c.Share == ShareChanges && !c.Remove {
			if err := add(c.Level); err != nil {
				return 0, err
			}
		}
	}
	return sum, nil
}

// isBelow says whether d is strictly below t.
func (s *levelState) isBelow(d, t ident.ID) (bool, error) {
	for i := 0; i <= MaxTenantDepth+1; i++ {
		p, err := s.parent(d)
		if err != nil {
			return false, err
		}
		if p == t {
			return true, nil
		}
		if p == d {
			return false, nil
		}
		d = p
	}
	return false, fmt.Errorf("tenant %s: deeper than %d", d, MaxTenantDepth)
}

// capOf is the capacity of a rate, in units.
func capOf(rate int64) int64 { return Level{Rate: rate}.Capacity() }

// debtShare is the part of a level at or below zero, debt, that a rate of part takes of a rate
// of whole: debt × part / whole, rounded toward more debt. A whole of zero or less has no
// share to give, and leaves all of the debt where it is.
func debtShare(debt, part, whole int64) int64 {
	if debt >= 0 || part <= 0 || whole <= 0 {
		return 0
	}
	if part >= whole {
		return debt
	}
	n := new(big.Int).Mul(big.NewInt(debt), big.NewInt(part))
	return n.Div(n, big.NewInt(whole)).Int64() // Div floors for a positive divisor
}

// StepLevels is the rule, in one place, for the applier and for the offline check: what entry
// e, of size bytes of payload, does to the levels. root and release are the root tenant and
// the release's actor; kindOf finds a kind revision; tree reads the store before the entry.
//
//   - A changeset or approval not by the release's actor is charged to the nearest tenant at
//     or above its own that has a budget, if there is one: the changes level is refilled to
//     the entry's running time, then ChargeBytes(size) is taken whole. A refusable entry may
//     take it below zero by its whole charge. An entry admission never refuses for a spent
//     changes level takes it no lower than minus its capacity, and is charged whole to the
//     allowance too, which admission does refuse it for. A level refills only at its rate,
//     however far below -C it is: no debt is forgiven by time alone.
//   - Then every row of the tenant kind (in the root) that inserts a tenant object with a
//     write_budget, or updates one's write_budget, moves the levels of that tenant, Y, and of
//     the nearest budgeted tenant above it, A. Each level is first refilled at its old rate to
//     the entry's running time.
//   - Y gains a budget b: its own rate is b less what the budgets below it hold. With an A,
//     each of Y's levels starts with what A's has above zero, up to Y's capacity, taken from
//     A's; A's own rate falls by Y's. When A's changes level is at or below zero, Y's
//     changes level takes A's debt times Y's own rate over A's old own rate, rounded toward
//     more debt, and A keeps the rest: the debt follows the rate. With none, Y's levels start
//     full.
//   - Y's budget changes: Y's own rate and its allowance's rate move by the change, A's own
//     rate the other way. With an A, no level is raised: each is lowered to its new capacity
//     when above it. With none, each is clamped to its new [-C, C], as a parent's change of a
//     tenant's rate did in slice 2: whoever made the change writes under no budget.
//   - Y's budget goes to 0: its levels are removed. With an A, its changes level passes to
//     A's, debt included, and its allowance's debt to A's allowance, and A's own rate rises by
//     Y's; each of A's is then lowered to its capacity when above it. With none, they go.
//
// So within a budgeted subtree no change of budgets raises the sum of its levels: a debt
// moves up the tree, and is not forgiven, and a level made new is carved from the one above.
// Decisions, the bootstrap and finalize entries are charged to usage only.
func StepLevels(e *entry.Entry, size int, root, release ident.ID, kindOf func(ident.ID) (kinds.KindRev, error),
	tree LevelTree) (LevelStep, error) {
	var st LevelStep
	s := &levelState{tree: tree, over: map[[2]string]*LevelChange{}, parents: map[ident.ID]ident.ID{}}
	run := e.Running
	tenant, actor, share := Charge(e, root)
	if share == ShareChanges && (e.Changeset != nil || e.Approval != nil) && actor != release {
		h, ok, err := s.nearest(tenant)
		if err != nil {
			return st, err
		}
		if ok {
			l, _, err := s.get(h, ShareChanges)
			if err != nil {
				return st, err
			}
			always, err := AlwaysAdmitted(e, root, release, kindOf)
			if err != nil {
				return st, err
			}
			st.Charged, st.Refusable, st.Tenant = true, !always, h
			st.Charge = ChargeBytes(size)
			st.Before = l.At(run)
			after := st.Before - st.Charge*LevelUnit
			if always {
				after = max(after, min(st.Before, -l.Capacity())) // lowers to -C at most, raises nothing
			}
			st.After = Level{Tenant: h, Rate: l.Rate, Level: after, Running: max(run, l.Running)}
			s.put(ShareChanges, st.After)
			if always {
				// A store written before the allowance was kept has none: nothing is charged.
				if a, ok, err := s.get(h, ShareAllowance); err != nil {
					return st, err
				} else if ok {
					st.Allowed, st.AllowBefore = true, a.At(run)
					st.AllowAfter = Level{Tenant: h, Rate: a.Rate, Level: st.AllowBefore - st.Charge*LevelUnit, Running: max(run, a.Running)}
					s.put(ShareAllowance, st.AllowAfter)
				}
			}
		}
	}
	for _, r := range e.Rows {
		if r.Op != entry.Insert && r.Op != entry.Update {
			continue
		}
		kr, err := kindOf(r.KindRev)
		if err != nil {
			return st, err
		}
		if !isTenantKind(kr, root) {
			continue
		}
		f, ok := kr.FieldByName(FieldWriteBudget)
		if !ok {
			continue
		}
		v, ok := r.Set[f.ID]
		if !ok {
			continue
		}
		b := int64(0)
		if v.Int != nil {
			b = max(*v.Int, 0)
		}
		if err := s.budget(r.ID, b, run, r.Op == entry.Insert); err != nil {
			return st, err
		}
	}
	st.Changes = s.out
	return st, nil
}

// budget moves the levels for tenant y's write_budget set to b at running time run. A tenant
// inserted by this entry has no tenants below it.
func (s *levelState) budget(y ident.ID, b, run int64, inserted bool) error {
	my, had, err := s.get(y, ShareChanges)
	if err != nil {
		return err
	}
	ay, hadA, err := s.get(y, ShareAllowance)
	if err != nil {
		return err
	}
	if !hadA {
		// A level written before the allowance was kept: its budget is not known here, so
		// it is taken as its own rate.
		ay = Level{Tenant: y, Rate: my.Rate, Level: capOf(my.Rate), Running: my.Running}
	}
	if !had && b == 0 || had && hadA && ay.Rate == b {
		return nil // nothing changes
	}
	a, hasA, err := s.above(y)
	if err != nil {
		return err
	}
	var ma, aa Level
	if hasA {
		if ma, _, err = s.get(a, ShareChanges); err != nil {
			return err
		}
		var ok bool
		if aa, ok, err = s.get(a, ShareAllowance); err != nil {
			return err
		} else if !ok {
			aa = Level{Tenant: a, Rate: ma.Rate, Level: capOf(ma.Rate), Running: ma.Running}
		}
	}
	ownOld := int64(0)
	if had {
		ownOld = my.Rate
	}
	ownNew := int64(0)
	if b > 0 {
		held := ay.Rate - my.Rate // what the budgets below y hold, while it has one
		if !had && inserted {
			held = 0
		} else if !had {
			if held, err = s.heldBelow(y); err != nil {
				return err
			}
		}
		ownNew = b - held
	}
	// setA writes A's levels: its own rate moved by Y's, each lowered to its capacity.
	setA := func(mav, aav int64) {
		rate := ma.Rate - (ownNew - ownOld)
		s.put(ShareChanges, Level{Tenant: a, Rate: rate, Level: min(mav, capOf(rate)), Running: max(run, ma.Running)})
		s.put(ShareAllowance, Level{Tenant: a, Rate: aa.Rate, Level: min(aav, aa.Capacity()), Running: max(run, aa.Running)})
	}
	switch {
	case b == 0: // Y's budget goes: its levels pass to A's, or go.
		mv, av := my.At(run), ay.At(run)
		s.remove(y, ShareChanges)
		s.remove(y, ShareAllowance)
		if hasA {
			// Only the allowance's debt passes up: what it holds above zero was carved
			// from A's, or refilled at Y's own budget, and A's allowance takes back none of it.
			setA(ma.At(run)+mv, aa.At(run)+min(av, 0))
		}
	case !had: // Y gains a budget: carved from A's levels, or full.
		ny := Level{Tenant: y, Rate: ownNew, Running: run}
		na := Level{Tenant: y, Rate: b, Running: run}
		if hasA {
			mav, aav := ma.At(run), aa.At(run)
			ny.Level = max(0, min(mav, ny.Capacity()))
			if mav <= 0 {
				// The debt follows the rate: Y takes the share of A's debt that its own rate
				// takes of A's, rounded toward more debt, and A keeps the rest. Each level is
				// then above zero no sooner than A's would have been, so a spent tenant does
				// not write on through a child it gives a budget to.
				ny.Level = debtShare(mav, ownNew, ma.Rate)
			}
			na.Level = max(0, min(aav, na.Capacity()))
			s.put(ShareChanges, ny)
			s.put(ShareAllowance, na)
			setA(mav-ny.Level, aav-na.Level)
		} else {
			ny.Level, na.Level = ny.Capacity(), na.Capacity()
			s.put(ShareChanges, ny)
			s.put(ShareAllowance, na)
		}
	default: // Y's budget changes.
		ny := Level{Tenant: y, Rate: ownNew, Level: my.At(run), Running: max(run, my.Running)}
		na := Level{Tenant: y, Rate: b, Level: ay.At(run), Running: max(run, ay.Running)}
		if hasA {
			ny.Level, na.Level = min(ny.Level, ny.Capacity()), min(na.Level, na.Capacity())
		} else {
			ny.Level = max(-ny.Capacity(), min(ny.Capacity(), ny.Level))
			na.Level = max(-na.Capacity(), min(na.Capacity(), na.Level))
		}
		s.put(ShareChanges, ny)
		s.put(ShareAllowance, na)
		if hasA {
			setA(ma.At(run), aa.At(run))
		}
	}
	return nil
}

// isTenantKind says whether kr is a revision of the seed's tenant kind: the kind named tenant
// in the root.
func isTenantKind(kr kinds.KindRev, root ident.ID) bool {
	return kr.Name == "tenant" && kr.Tenant == root
}

// AlwaysAdmitted says whether admission never refuses e for a spent changes level, by its rows
// alone, so that the offline check reads the same answer from the log. Such an entry is
// charged to the allowance as well, and refused while the allowance is spent. Never refused
// for a spent changes level:
//   - every entry that is not a changeset or an approval, and every entry by the release's
//     actor (the seed, enrolment, a finalize);
//   - a changeset whose every change is a delete: its rows are retirements and tombstones, and
//     the outcome rows admission writes beside them;
//   - a changeset whose only changes are to child tenants' budget fields: updates of tenant
//     objects other than the changeset's own tenant, changing write_budget or
//     decision_budget and nothing else, with their outcome rows;
//   - a mix of the two.
//
// Everything else is refusable: an approval, a changeset that declares a kind, sets or
// resolves a reference, inserts or updates any other row, or changes the tenant's own budget.
func AlwaysAdmitted(e *entry.Entry, root, release ident.ID, kindOf func(ident.ID) (kinds.KindRev, error)) (bool, error) {
	if e.Approval != nil {
		return e.Approval.Writer == release, nil
	}
	cs := e.Changeset
	if cs == nil {
		return true, nil
	}
	if cs.Writer == release {
		return true, nil
	}
	if len(e.KindRevs) > 0 || len(e.Refs) > 0 || len(e.Resolves) > 0 || len(e.Rows) == 0 {
		return false, nil
	}
	tenant := cs.Tenant
	if tenant.IsZero() {
		tenant = root
	}
	for _, r := range e.Rows {
		if r.Op == entry.Retire || r.Op == entry.Tombstone {
			continue
		}
		kr, err := kindOf(r.KindRev)
		if err != nil {
			return false, err
		}
		switch {
		case kr.Name == "outcome" && kr.Tenant == root && (r.Op == entry.Insert || r.Op == entry.Update):
		case isTenantKind(kr, root) && r.Op == entry.Update && r.ID != tenant && budgetFieldsOnly(kr, r):
		default:
			return false, nil
		}
	}
	return true, nil
}

// budgetFieldsOnly says whether an update row changes the tenant kind's budget fields and
// nothing else.
func budgetFieldsOnly(kr kinds.KindRev, r entry.Row) bool {
	if len(r.Set) == 0 {
		return false
	}
	ok := map[kinds.FieldID]bool{}
	for _, n := range []string{FieldWriteBudget, FieldDecisionBudget} {
		if f, found := kr.FieldByName(n); found {
			ok[f.ID] = true
		}
	}
	for id := range r.Set {
		if !ok[id] {
			return false
		}
	}
	for id := range r.Old {
		if !ok[id] {
			return false
		}
	}
	return true
}

// levels moves the levels for e in the entry's transaction, after its usage charge.
func (a *applier) levels(tx member.Tx, e *entry.Entry, idx int64, size int, root ident.ID) error {
	if e.Type == entry.Bootstrap {
		for _, q := range budgetTables {
			if err := tx.Exec(q); err != nil {
				return fmt.Errorf("the budget tables: %w", err)
			}
		}
		var release ident.ID
		if len(e.Rows) > 0 {
			release = e.Rows[0].Writer
		}
		return tx.Exec(`INSERT INTO store_budget_from (id, idx, release) VALUES (1, ?, ?)`, idx, b(release))
	}
	a.s.mu.Lock()
	known := a.s.budgets
	a.s.mu.Unlock()
	if !known {
		var n int
		if err := tx.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_budget_from'`).Scan(&n); err != nil {
			return err
		}
		if n == 0 {
			// A store made before budgets were kept: the server refuses it at start (P0521),
			// and nothing here charges it.
			return nil
		}
		// Committed by an earlier entry: from now on it is not looked for.
		a.s.mu.Lock()
		a.s.budgets = true
		a.s.mu.Unlock()
	}
	var rel []byte
	if err := tx.QueryRow(`SELECT release FROM store_budget_from WHERE id = 1`).Scan(&rel); err != nil {
		return fmt.Errorf("the budget rule: the release's actor: %w", err)
	}
	tree, err := a.levelTree(tx, root)
	if err != nil {
		return err
	}
	st, err := StepLevels(e, size, root, ident.ID(rel), func(id ident.ID) (kinds.KindRev, error) { return a.s.kindRev(tx, id) }, tree)
	if err != nil {
		return err
	}
	for _, c := range st.Changes {
		if c.Remove {
			if err := tx.Exec(`DELETE FROM store_budget WHERE tenant = ? AND share = ?`, b(c.Level.Tenant), c.Share); err != nil {
				return err
			}
			continue
		}
		l := c.Level
		if err := tx.Exec(`INSERT INTO store_budget (tenant, share, rate, level, running) VALUES (?, ?, ?, ?, ?)
			ON CONFLICT (tenant, share) DO UPDATE SET rate = excluded.rate, level = excluded.level, running = excluded.running`,
			b(l.Tenant), c.Share, l.Rate, l.Level, l.Running); err != nil {
			return err
		}
	}
	return nil
}

// levelTree reads the levels and the tenant tree in the applier's transaction. The tenant
// objects there are already this entry's: a tenant it inserts has its parent.
func (a *applier) levelTree(tx member.Tx, root ident.ID) (LevelTree, error) {
	var tenants string
	parent := func(t ident.ID) (ident.ID, error) {
		if t == root {
			return root, nil
		}
		if tenants == "" {
			si, err := a.s.seedInfo(tx)
			if err != nil {
				return ident.ID{}, err
			}
			if si == nil {
				return ident.ID{}, fmt.Errorf("the budget rule: no seed")
			}
			var id []byte
			if err := tx.QueryRow(`SELECT id FROM store_kind_revs WHERE kind = ? ORDER BY n DESC LIMIT 1`, b(si.tenantKind)).Scan(&id); err != nil {
				return ident.ID{}, fmt.Errorf("the budget rule: the tenant kind: %w", err)
			}
			kr, err := a.s.kindRev(tx, ident.ID(id))
			if err != nil {
				return ident.ID{}, err
			}
			tr, err := a.s.tableRoot(tx, kr)
			if err != nil {
				return ident.ID{}, err
			}
			tenants = table(tr)
		}
		var p []byte
		if err := tx.QueryRow(fmt.Sprintf(`SELECT tenant FROM %s WHERE id = ?`, tenants), b(t)).Scan(&p); err != nil {
			return ident.ID{}, fmt.Errorf("the budget rule: tenant %s: %w", t, err)
		}
		return ident.ID(p), nil
	}
	return LevelTree{
		Level: func(t ident.ID, share string) (Level, bool, error) {
			l := Level{Tenant: t}
			err := tx.QueryRow(`SELECT rate, level, running FROM store_budget WHERE tenant = ? AND share = ?`, b(t), share).
				Scan(&l.Rate, &l.Level, &l.Running)
			if errors.Is(err, member.ErrNoRows) {
				return Level{}, false, nil
			}
			return l, err == nil, err
		},
		Parent: parent,
		// One row at a time, in tenant order: the apply loop's transaction reads single
		// rows. Read only when a tenant gains a budget.
		Budgeted: func() ([]Level, error) {
			var out []Level
			after := []byte{}
			for {
				var t []byte
				var l Level
				err := tx.QueryRow(`SELECT tenant, rate, level, running FROM store_budget WHERE share = ? AND tenant > ? ORDER BY tenant LIMIT 1`,
					ShareChanges, after).Scan(&t, &l.Rate, &l.Level, &l.Running)
				if errors.Is(err, member.ErrNoRows) {
					return out, nil
				}
				if err != nil {
					return nil, err
				}
				l.Tenant, after = ident.ID(t), t
				out = append(out, l)
			}
		},
	}, nil
}

// Budgets is one tenant's levels as a view reads them, and what the rule needs: the release's
// actor. Kept is false on a store made before budgets were kept (refused at start, P0521).
type Budgets struct {
	Kept    bool
	Release ident.ID
	Levels  []Level // the changes share's, if the tenant has a budget: its own rate
	// Allowance is the allowance's, if the tenant has a budget: its rate is the budget.
	Allowance []Level
}

// Budgets reads one tenant's levels: two rows of the read's budget at most.
func (v *view) Budgets(tenant ident.ID) (Budgets, error) {
	if err := v.bootstrapped(); err != nil {
		return Budgets{}, err
	}
	// Whether the tables exist and whose the release is are read once per view, so a read of
	// many tenants' levels (usage of a subtree) costs only their level rows.
	if v.bfrom == nil {
		var from Budgets
		var n int
		if err := v.row(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_budget_from'`).Scan(&n); err != nil {
			return Budgets{}, err
		}
		if n > 0 {
			var rel []byte
			err := v.row(`SELECT release FROM store_budget_from WHERE id = 1`).Scan(&rel)
			switch {
			case err == nil:
				from = Budgets{Kept: true, Release: ident.ID(rel)}
			case !errors.Is(err, ErrNotFound):
				return Budgets{}, err
			}
		}
		v.bfrom = &from
	}
	if !v.bfrom.Kept {
		return Budgets{}, nil
	}
	out := Budgets{Kept: true, Release: v.bfrom.Release}
	err := v.each(func(scan func(...any) error) error {
		var share string
		l := Level{Tenant: tenant}
		if err := scan(&share, &l.Rate, &l.Level, &l.Running); err != nil {
			return err
		}
		switch share {
		case ShareChanges:
			out.Levels = append(out.Levels, l)
		case ShareAllowance:
			out.Allowance = append(out.Allowance, l)
		}
		return nil
	}, `SELECT share, rate, level, running FROM store_budget WHERE tenant = ? ORDER BY share`, b(tenant))
	return out, err
}

// Draws finds the budget a write in tenant t draws on: the nearest tenant at or above t with a
// write budget, and its levels. ok is false when none has one. It reads each tenant's level
// rows up the tree, and each tenant's parent, until it finds one.
func Draws(v View, t ident.ID) (ident.ID, Budgets, bool, error) {
	for i := 0; i <= MaxTenantDepth+1 && !t.IsZero(); i++ {
		bg, err := v.Budgets(t)
		if err != nil {
			return ident.ID{}, Budgets{}, false, err
		}
		if len(bg.Levels) > 0 {
			return t, bg, true, nil
		}
		tt, err := v.TenantByID(t)
		if err != nil {
			return ident.ID{}, Budgets{}, false, err
		}
		if tt.Parent == t {
			break
		}
		t = tt.Parent
	}
	return ident.ID{}, Budgets{}, false, nil
}

// RunningNow is the running time in ms that the next entry's stamp will not be below: the
// running clock's reading now, and never below the last entry stamped or applied. Admission
// refills a level to it. The stamp reads the same clock later, under the propose lock, and
// takes the larger of its reading and the last entry's, so an entry's running time is never
// below a reading taken here before it was proposed.
func (s *store) RunningNow() int64 {
	var clk int64
	if s.clock != nil {
		clk = time.Duration(s.clock.Cluster()).Milliseconds()
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	run := max(s.lastRunning, s.appliedRun)
	if s.clock == nil && s.stamped {
		clk = s.base + time.Since(s.start).Milliseconds()
	}
	return max(run, clk)
}
