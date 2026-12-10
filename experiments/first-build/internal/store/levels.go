package store

import (
	"errors"
	"fmt"
	"math"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// Write budgets (plans/write-budgets.md, slice 2). A tenant whose tenant object has a
// write_budget above zero has a level in its changes share: a rate R in bytes a minute, with
// ten minutes of it in hand (C = 10 R). The applier keeps the level, derived only from each
// entry and the state before it, with the entry's own running time: it refills at R a minute
// of running time up to C, and falls by each charge. So every member, a replay and a rebuild
// reach the same rows, and the rule can be run again offline over the kept log (nextgen debug
// budgets). Admission refuses a refusable changeset or approval while the level is at or below
// zero (admission/budget.go); the store refuses nothing.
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

// budgetTables are the levels and what the rule needs from the bootstrap. store_budget holds
// one row per tenant and share with a budget: its rate in bytes a minute, its level in
// LevelUnit units and the running time in ms the level was last moved to. store_budget_from
// holds the bootstrap's index and the release's actor, whose entries no level is charged
// for. The bootstrap makes both, as it makes the usage tables.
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

// Capacity is the most the level holds, in units: ten minutes of its rate.
func (l Level) Capacity() int64 { return BudgetMinutes * l.Rate * LevelUnit }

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
// it is already.
func (l Level) AboveIn(run int64) int64 {
	v := l.At(run)
	if v > 0 || l.Rate <= 0 {
		return 0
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

// LevelStep is what one entry does to the levels, by the one rule (StepLevels).
type LevelStep struct {
	// Charged is set when the entry is charged to a level: a changeset or an approval not by
	// the release's actor, in a tenant with a write budget.
	Charged bool
	// Refusable is false for an entry admission never refuses (AlwaysAdmitted).
	Refusable bool
	Tenant    ident.ID
	Charge    int64 // bytes: ChargeBytes of the entry's size
	Before    int64 // units: the level at the entry's running time, before its charge
	After     Level // the level after the charge
	// Set are the levels this entry's rows set, in row order, after the charge: a tenant
	// object inserted or updated with a write_budget. A rate of 0 removes the level.
	Set []Level
}

// StepLevels is the rule, in one place, for the applier and for the offline check: what entry
// e, of size bytes of payload, does to the levels. root and release are the root tenant and
// the release's actor; kindOf finds a kind revision; level reads a tenant's level as it stood
// before the entry.
//
//   - A changeset or approval not by the release's actor is charged to its tenant's level, if
//     it has one: the level is refilled to the entry's running time, then ChargeBytes(size)
//     is taken whole. A refusable entry may take the level below zero by its whole charge;
//     an entry admission never refuses takes it no lower than minus the capacity, so one mass
//     teardown costs at most twenty minutes of refused writes. A level refills only at its
//     rate, however far below -C it is: no debt is forgiven by time alone.
//   - Then every row of the tenant kind (in the root) that inserts a tenant object with a
//     write_budget, or updates one's write_budget, sets that tenant's level: refilled at the
//     old rate to the entry's running time, then given the new rate and clamped to the new
//     [-C, C]; a level made new starts full; a rate of 0 removes it.
//
// Decisions, the bootstrap and finalize entries are charged to usage only.
func StepLevels(e *entry.Entry, size int, root, release ident.ID, kindOf func(ident.ID) (kinds.KindRev, error),
	level func(ident.ID) (Level, bool, error)) (LevelStep, error) {
	var st LevelStep
	tenant, actor, share := Charge(e, root)
	if share == ShareChanges && (e.Changeset != nil || e.Approval != nil) && actor != release {
		l, ok, err := level(tenant)
		if err != nil {
			return st, err
		}
		if ok {
			always, err := AlwaysAdmitted(e, root, release, kindOf)
			if err != nil {
				return st, err
			}
			st.Charged, st.Refusable, st.Tenant = true, !always, tenant
			st.Charge = ChargeBytes(size)
			st.Before = l.At(e.Running)
			after := st.Before - st.Charge*LevelUnit
			if always {
				after = max(after, min(st.Before, -l.Capacity())) // lowers to -C at most, raises nothing
			}
			st.After = Level{Tenant: tenant, Rate: l.Rate, Level: after, Running: max(e.Running, l.Running)}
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
		rate := int64(0)
		if v.Int != nil {
			rate = *v.Int
		}
		l, had, err := level(r.ID)
		if err != nil {
			return st, err
		}
		if st.Charged && st.Tenant == r.ID {
			l, had = st.After, true
		}
		for i := len(st.Set) - 1; i >= 0; i-- {
			if st.Set[i].Tenant == r.ID {
				l, had = st.Set[i], st.Set[i].Rate > 0
				break
			}
		}
		n := Level{Tenant: r.ID, Rate: rate, Running: e.Running}
		switch {
		case rate <= 0:
			n.Rate = 0
		case !had:
			n.Level = n.Capacity()
		default:
			n.Level = max(-n.Capacity(), min(n.Capacity(), l.At(e.Running)))
			n.Running = max(e.Running, l.Running)
		}
		st.Set = append(st.Set, n)
	}
	return st, nil
}

// isTenantKind says whether kr is a revision of the seed's tenant kind: the kind named tenant
// in the root.
func isTenantKind(kr kinds.KindRev, root ident.ID) bool {
	return kr.Name == "tenant" && kr.Tenant == root
}

// AlwaysAdmitted says whether admission never refuses e for a spent write budget, by its rows
// alone, so that the offline check reads the same answer from the log. Never refused:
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
	read := func(t ident.ID) (Level, bool, error) {
		l := Level{Tenant: t}
		err := tx.QueryRow(`SELECT rate, level, running FROM store_budget WHERE tenant = ? AND share = ?`, b(t), ShareChanges).
			Scan(&l.Rate, &l.Level, &l.Running)
		if errors.Is(err, member.ErrNoRows) {
			return Level{}, false, nil
		}
		return l, err == nil, err
	}
	st, err := StepLevels(e, size, root, ident.ID(rel), func(id ident.ID) (kinds.KindRev, error) { return a.s.kindRev(tx, id) }, read)
	if err != nil {
		return err
	}
	write := func(l Level) error {
		if l.Rate <= 0 {
			return tx.Exec(`DELETE FROM store_budget WHERE tenant = ? AND share = ?`, b(l.Tenant), ShareChanges)
		}
		return tx.Exec(`INSERT INTO store_budget (tenant, share, rate, level, running) VALUES (?, ?, ?, ?, ?)
			ON CONFLICT (tenant, share) DO UPDATE SET rate = excluded.rate, level = excluded.level, running = excluded.running`,
			b(l.Tenant), ShareChanges, l.Rate, l.Level, l.Running)
	}
	if st.Charged {
		if err := write(st.After); err != nil {
			return err
		}
	}
	for _, l := range st.Set {
		if err := write(l); err != nil {
			return err
		}
	}
	return nil
}

// Budgets is one tenant's levels as a view reads them, and what the rule needs: the release's
// actor. Kept is false on a store made before budgets were kept (refused at start, P0521).
type Budgets struct {
	Kept    bool
	Release ident.ID
	Levels  []Level // the changes share's, if the tenant has a budget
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
		l := Level{Tenant: tenant}
		if err := scan(&l.Rate, &l.Level, &l.Running); err != nil {
			return err
		}
		out.Levels = append(out.Levels, l)
		return nil
	}, `SELECT rate, level, running FROM store_budget WHERE tenant = ? AND share = ?`, b(tenant), ShareChanges)
	return out, err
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
