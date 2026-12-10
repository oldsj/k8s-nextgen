package conformance

import (
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/runclock"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// Part of 12. usage: the write budgets' levels (plans/write-budgets.md, slice 2). The check
// gives the tenant below the root a write budget, by a tenant object the root writes, and
// after each entry compares the store's level with the plan's rule, written here apart from
// the store's: refilled at R units a ms of the entry's running time up to C = 10 R bytes, then
// charged the entry's size plus 1 KiB in units of 1/60,000 byte; a refusable entry takes its
// whole charge, an entry admission never refuses takes the level no lower than -C, and the
// release's entries, decisions and failed entries take nothing. A change of rate refills at
// the old rate, then clamps to the new [-C, C]; a budget made new starts full; 0 removes it.
// The levels are part of the text the check compares after Close and Open and after the
// child's rebuild.

// budgetRate is the check's write budget, in bytes a minute: C = 6,000 bytes, about four
// entries of the check's size.
const budgetRate = 600

// levelText reads the tenants' levels as text.
func levelText(v store.View, tenants []ident.ID) (string, error) {
	var w strings.Builder
	for _, t := range tenants {
		bg, err := v.Budgets(t)
		if err != nil {
			return "", err
		}
		for _, l := range bg.Levels {
			fmt.Fprintf(&w, " level %s %d %d %d;", t, l.Rate, l.Level, l.Running)
		}
	}
	return w.String(), nil
}

// want is the plan's level, restated: rate R in bytes a minute, level in units, running in ms.
type want struct {
	rate, level, running int64
	set                  bool
}

func (w want) cap() int64 { return 10 * w.rate * 60_000 }

// at refills at the rate for every ms, however far below -C the level is. The check's figures
// are small, so the product fits.
func (w want) at(run int64) int64 {
	if run <= w.running {
		return min(w.level, w.cap())
	}
	return min(w.cap(), w.level+w.rate*(run-w.running))
}

func (r *run) usageLevels(kid, w2 ident.ID) error {
	v, err := r.s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	tk, err := v.Kind(r.root, "tenant")
	v.Close()
	if err != nil {
		return err
	}
	wb, ok := tk.FieldByName(store.FieldWriteBudget)
	if !ok {
		return fail("usage", "the tenant kind has no %s field", store.FieldWriteBudget)
	}
	var exp want
	check := func(what string) error {
		v, err := r.s.Read(r.ctx, store.DefaultBudget)
		if err != nil {
			return err
		}
		defer v.Close()
		bg, err := v.Budgets(kid)
		if err != nil {
			return err
		}
		switch {
		case !bg.Kept:
			return fail("usage", "%s: the store keeps no budget tables", what)
		case !exp.set && len(bg.Levels) > 0:
			return fail("usage", "%s: a level %+v, want none", what, bg.Levels[0])
		case exp.set && len(bg.Levels) != 1:
			return fail("usage", "%s: %d levels, want one", what, len(bg.Levels))
		case exp.set && (bg.Levels[0].Rate != exp.rate || bg.Levels[0].Level != exp.level || bg.Levels[0].Running != exp.running):
			l := bg.Levels[0]
			return fail("usage", "%s: rate %d, level %d, running %d; want %d, %d, %d", what, l.Rate, l.Level, l.Running, exp.rate, exp.level, exp.running)
		}
		if root, err := v.Budgets(r.root); err != nil || len(root.Levels) > 0 {
			return fail("usage", "%s: the root has a level (%v), and was given none", what, err)
		}
		return nil
	}
	size := func(e *entry.Entry) int64 {
		p, err := entry.Encode(e)
		if err != nil {
			panic(err)
		}
		return int64(len(p)) + store.ChargeFixed
	}
	// charge moves exp as the rule says for an entry in kid; always for one never refused.
	charge := func(e *entry.Entry, always bool) {
		before := exp.at(e.Running)
		after := before - size(e)*60_000
		if always {
			after = max(after, min(before, -exp.cap()))
		}
		exp.level, exp.running = after, max(e.Running, exp.running)
	}
	in := func(e *entry.Entry, tenant, writer ident.ID) *entry.Entry {
		e.Changeset.Tenant, e.Changeset.Writer = tenant, writer
		for i := range e.Rows {
			e.Rows[i].Writer = writer
		}
		return e
	}
	tenantRev := uint64(0)
	setBudget := func(rate int64) *entry.Entry {
		e := in(r.changeset(), r.root, w2)
		row := entry.Row{Op: entry.Update, KindRev: tk.ID, ID: kid, Tenant: r.root, Name: "usage-kid", Writer: w2,
			Rev: rev.Revision{Gen: rev.First, N: tenantRev + 1}, Prev: rev.Revision{Gen: rev.First, N: tenantRev},
			Set: map[kinds.FieldID]kinds.Value{wb.ID: kinds.IntValue(rate)}, Old: map[kinds.FieldID]kinds.Value{wb.ID: kinds.IntValue(exp.rate)}}
		if tenantRev == 0 {
			// An insert sets every field of its kind.
			row.Op, row.Prev, row.Old = entry.Insert, rev.Revision{}, nil
			for _, f := range tk.Fields {
				if f.ID != wb.ID {
					row.Set[f.ID] = kinds.AbsentValue()
				}
			}
		}
		e.Rows = []entry.Row{row}
		return e
	}
	commit := func(what string, e *entry.Entry, verdict string) error {
		if _, err := r.commit(e, verdict); err != nil {
			return fmt.Errorf("%s: %w", what, err)
		}
		return check(what)
	}

	if err := check("before any budget"); err != nil {
		return err
	}
	// The root gives the tenant below it a budget: a tenant object, inserted. It starts full.
	e := setBudget(budgetRate)
	if _, err := r.commit(e, ""); err != nil {
		return err
	}
	tenantRev = 1
	exp = want{rate: budgetRate, running: e.Running, set: true}
	exp.level = exp.cap()
	if err := check("a budget given"); err != nil {
		return err
	}
	// Refusable changesets by a person: each takes its whole charge, below zero too.
	var objs []ident.ID
	for i := 0; exp.level > -exp.cap()/2; i++ {
		id := ident.New()
		e := in(r.insert(id, fmt.Sprintf("usage-level-%d", i), int64(i)), kid, w2)
		if err := r.commitThen(e, func() { charge(e, false) }); err != nil {
			return err
		}
		if err := check(fmt.Sprintf("refusable changeset %d", i)); err != nil {
			return err
		}
		objs = append(objs, id)
		if i > 50 {
			return fail("usage", "the level did not fall below zero in 50 changesets")
		}
	}
	// The release's changeset, a decision and a failed entry take nothing.
	e = in(r.insert(ident.New(), "usage-level-release", 1), kid, r.writer)
	if err := commit("the release's changeset", e, ""); err != nil {
		return err
	}
	e = r.update(objs[0], r.revs[objs[0]], 7)
	e.Type, e.Changeset = entry.DecisionT, nil
	e.Decision = &entry.Decision{ID: ident.New(), Tenant: kid, Target: objs[0], Controller: w2, Reason: "conformance: levels"}
	if err := commit("a decision", e, ""); err != nil {
		return err
	}
	e = in(r.insert(objs[0], "usage-level-again", 2), kid, w2)
	if err := commit("a failed entry", e, store.VerdictIdentity); err != nil {
		return err
	}
	// Deletes are never refused: each takes the level no lower than -C.
	clamped := false
	for _, id := range objs {
		e := in(r.retire(id), kid, w2)
		if err := r.commitThen(e, func() { charge(e, true) }); err != nil {
			return err
		}
		if err := check("a delete"); err != nil {
			return err
		}
		if exp.level == -exp.cap() {
			clamped = true
			break
		}
	}
	if !clamped {
		return fail("usage", "no delete reached the floor of -C: level %d", exp.level)
	}
	// A change of rate: refilled at the old rate, then clamped to the new range.
	e = setBudget(budgetRate / 2)
	if err := r.commitThen(e, func() {
		l := exp.at(e.Running)
		exp.rate, exp.running = budgetRate/2, max(e.Running, exp.running)
		exp.level = max(-exp.cap(), min(exp.cap(), l))
	}); err != nil {
		return err
	}
	tenantRev++
	if err := check("a change of rate"); err != nil {
		return err
	}
	// 0 removes the level; a budget given again starts full.
	if err := r.commitThen(setBudget(0), func() { exp = want{} }); err != nil {
		return err
	}
	tenantRev++
	if err := check("a budget of 0"); err != nil {
		return err
	}
	e = setBudget(budgetRate)
	if err := r.commitThen(e, func() { exp = want{rate: budgetRate, running: e.Running, set: true}; exp.level = exp.cap() }); err != nil {
		return err
	}
	if err := check("a budget given again"); err != nil {
		return err
	}
	return r.usageDebt()
}

// heldClock is a running clock that stands still at the time it is set to, so the check
// chooses each entry's running time.
type heldClock struct {
	mu sync.Mutex
	at runclock.Running
}

func (c *heldClock) Cluster() runclock.Running {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.at
}
func (c *heldClock) SetBase(runclock.Running) {}
func (c *heldClock) set(ms int64) {
	c.mu.Lock()
	c.at = runclock.Running(time.Duration(ms) * time.Millisecond)
	c.mu.Unlock()
}

// DebtDir is where the usage check leaves the store of its long debt, beside dir, for
// debug budgets to read: no entry of it is a violation.
func DebtDir(dir string) string { return dir + ".debt" }

// debtRate is the long debt's budget, in bytes a minute: C = 600 bytes.
const debtRate = 60

// usageDebt: a debt far below -C is not forgiven by time. On a store of its own whose running
// clock the check sets, a tenant with a budget of 60 bytes a minute is charged one entry of
// more than 21 C at a full level, which admission would admit; 20 minutes and 1 s of running
// time later the level has refilled 2 C and no more, so it is still below zero, and a delete
// stamped then, never refused, leaves it there. The store is left for debug budgets.
func (r *run) usageDebt() error {
	dir := DebtDir(r.dir)
	if _, err := os.Stat(dir); err == nil {
		return fail("usage", "%s exists: the long debt's store must be new", dir)
	}
	clk := &heldClock{}
	clk.set(60_000)
	s, err := store.Open(dir, store.Options{Clock: clk})
	if err != nil {
		return err
	}
	d := &run{dir: dir, child: r.child, out: r.out, ctx: r.ctx, s: s, revs: map[ident.ID]uint64{},
		after: map[uint64]string{}, names: map[ident.ID]string{}}
	defer s.Close()
	if err := d.setup(); err != nil {
		return err
	}
	v, err := s.Read(r.ctx, store.DefaultBudget)
	if err != nil {
		return err
	}
	tk, err := v.Kind(d.root, "tenant")
	v.Close()
	if err != nil {
		return err
	}
	wb, _ := tk.FieldByName(store.FieldWriteBudget)
	kid, w2 := ident.New(), ident.New()
	// The root gives kid a budget, by a writer that is not the release's actor.
	e := d.changeset()
	e.Changeset.Writer = w2
	row := entry.Row{Op: entry.Insert, KindRev: tk.ID, ID: kid, Tenant: d.root, Name: "debt-kid", Writer: w2,
		Rev: rev.Revision{Gen: rev.First, N: 1}, Set: map[kinds.FieldID]kinds.Value{}}
	for _, f := range tk.Fields {
		row.Set[f.ID] = kinds.AbsentValue()
	}
	row.Set[wb.ID] = kinds.IntValue(debtRate)
	e.Rows = []entry.Row{row}
	if _, err := d.commit(e, ""); err != nil {
		return err
	}
	exp := want{rate: debtRate, running: e.Running, set: true}
	exp.level = exp.cap()
	level := func(what string, run int64) (store.Level, error) {
		v, err := s.Read(r.ctx, store.DefaultBudget)
		if err != nil {
			return store.Level{}, err
		}
		defer v.Close()
		bg, err := v.Budgets(kid)
		if err != nil {
			return store.Level{}, err
		}
		if len(bg.Levels) != 1 {
			return store.Level{}, fail("usage", "long debt, %s: %d levels, want one", what, len(bg.Levels))
		}
		l := bg.Levels[0]
		if l.Rate != exp.rate || l.Level != exp.level || l.Running != exp.running {
			return l, fail("usage", "long debt, %s: rate %d, level %d, running %d; want %d, %d, %d", what, l.Rate, l.Level, l.Running, exp.rate, exp.level, exp.running)
		}
		if got, want := l.At(run), exp.at(run); got != want {
			return l, fail("usage", "long debt, %s: refilled to running %d ms the level is %d, want %d", what, run, got, want)
		}
		return l, nil
	}
	// One refusable entry of more than 21 C, at a full level.
	big := d.changeset()
	big.Changeset.Tenant, big.Changeset.Writer = kid, w2
	for i := 0; ; i++ {
		id := ident.New()
		big.Rows = append(big.Rows, entry.Row{Op: entry.Insert, KindRev: d.kr, ID: id, Tenant: d.root, Name: fmt.Sprintf("debt-%d", i),
			Rev: rev.Revision{Gen: rev.First, N: 1}, Writer: w2, Set: map[kinds.FieldID]kinds.Value{field: kinds.IntValue(int64(i))}})
		if p, err := entry.Encode(big); err != nil {
			return err
		} else if int64(len(p))+store.ChargeFixed > 21*exp.cap()/60_000+1_000 {
			break
		}
	}
	if _, err := d.commit(big, ""); err != nil {
		return err
	}
	p, err := entry.Encode(big)
	if err != nil {
		return err
	}
	exp.level, exp.running = exp.at(big.Running)-(int64(len(p))+store.ChargeFixed)*60_000, big.Running
	if exp.level > -20*exp.cap() {
		return fail("usage", "long debt: the entry took the level to %d units only, above -20 C", exp.level)
	}
	if _, err := level("after one entry of more than 21 C", big.Running); err != nil {
		return err
	}
	// 20 minutes and 1 s of running time later: 2 C refilled, still far below zero.
	later := big.Running + 20*60_000 + 1_000
	l, err := level("20 minutes later", later)
	if err != nil {
		return err
	}
	if l.At(later) >= 0 || l.AboveIn(later) <= 0 {
		return fail("usage", "long debt: 20 minutes later the level is %d, above in %d ms; a debt of %d was forgiven", l.At(later), l.AboveIn(later), exp.level)
	}
	// A delete stamped then is never refused, and leaves the level where it was.
	clk.set(later)
	del := d.retire(big.Rows[0].ID)
	del.Changeset.Tenant, del.Changeset.Writer = kid, w2
	del.Rows[0].Writer = w2
	if _, err := d.commit(del, ""); err != nil {
		return err
	}
	exp.level, exp.running = exp.at(del.Running), del.Running
	if _, err := level("a delete 20 minutes later", del.Running); err != nil {
		return err
	}
	return nil
}

// commitThen commits e, which must apply, then runs then: e's times are stamped by the commit.
func (r *run) commitThen(e *entry.Entry, then func()) error {
	if _, err := r.commit(e, ""); err != nil {
		return err
	}
	then()
	return nil
}
