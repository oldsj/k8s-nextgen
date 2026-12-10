package conformance

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// 12. budget: what a controller's decision budget is computed from (plans/controllers.md,
// slice 4). DecisionTimes gives the running times of the newest and of the nth newest
// decision one controller made about one target, counts no other target's and no other
// controller's, and answers the same after Close and Open.
func (r *run) budget() error {
	target, other := ident.New(), ident.New()
	for i, id := range []ident.ID{target, other} {
		if _, err := r.commit(r.insert(id, fmt.Sprintf("budget-%d", i), int64(i)), ""); err != nil {
			return err
		}
	}
	// decide commits one decision by the writer about id and gives its entry's running time.
	decide := func(id ident.ID, n int64) (int64, error) {
		e := r.update(id, r.revs[id], n)
		e.Type, e.Changeset = entry.DecisionT, nil
		e.Decision = &entry.Decision{ID: ident.New(), Tenant: r.root, Target: id, Controller: r.writer, Reason: "conformance: the budget's count"}
		if _, err := r.commit(e, ""); err != nil {
			return 0, err
		}
		return r.times[len(r.times)-1][1], nil
	}
	var runs []int64 // the running times of the five decisions about target, oldest first
	var otherRun int64
	for i := range 5 {
		at, err := decide(target, int64(700+i))
		if err != nil {
			return err
		}
		runs = append(runs, at)
		if i == 2 {
			if otherRun, err = decide(other, 800); err != nil {
				return err
			}
		}
	}
	check := func(when string) error {
		v, err := r.s.Read(r.ctx, store.DefaultBudget)
		if err != nil {
			return err
		}
		defer v.Close()
		for _, c := range []struct {
			who, about  ident.ID
			n           int
			newest, nth int64
			have        int
		}{
			{r.writer, target, 1, runs[4], runs[4], 2},
			{r.writer, target, 3, runs[4], runs[2], 2},
			{r.writer, target, 5, runs[4], runs[0], 2},
			{r.writer, target, 6, runs[4], 0, 1},
			{r.writer, other, 1, otherRun, otherRun, 2},
			{r.writer, other, 2, otherRun, 0, 1},
			{r.writer, ident.New(), 3, 0, 0, 0},
			{ident.New(), target, 1, 0, 0, 0},
		} {
			newest, nth, have, err := v.DecisionTimes(c.who, c.about, c.n)
			if err != nil {
				return err
			}
			if newest != c.newest || nth != c.nth || have != c.have {
				return fail("budget", "%s: DecisionTimes with n = %d gave newest %d, nth %d, have %d; want %d, %d, %d",
					when, c.n, newest, nth, have, c.newest, c.nth, c.have)
			}
		}
		return nil
	}
	if err := check("after the decisions"); err != nil {
		return err
	}
	if err := r.close(); err != nil {
		return err
	}
	if err := r.open(); err != nil {
		return err
	}
	return check("after Close and Open")
}
