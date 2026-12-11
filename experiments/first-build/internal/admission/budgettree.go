package admission

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/store"
)

// The write budget along the tree (plans/write-budgets.md, slice 3). A budget is shared with
// the budgets below it: a tenant's own rate is its budget less the budgets of its nearest
// budgeted descendants. P0605 refuses, when the write is planned, a budget that does not fit:
//   - one below what the budgets under its tenant already hold;
//   - one that would make the budgets under the nearest budgeted tenant above it hold more
//     than that tenant's budget.
//
// A negative budget is refused by the tenant kind's own bounds (min 0) before this check; it
// is refused here too, so the rule does not rest on the kind.

// budgetTree checks the write budgets that objs set on the tenants below t, the changeset's
// tenant, and calls reject for each that does not fit.
func (a *Admitter) budgetTree(v store.View, t store.Tenant, root ident.ID, objs []*pending,
	reject func(code, object, field, format string, args ...any)) error {
	var delta int64 // the change in what the budgets below t's nearest budget hold
	changed := false
	for _, pd := range objs {
		if pd.kr.Name != "tenant" || pd.kr.Tenant != root || (pd.row.Op != entry.Insert && pd.row.Op != entry.Update) {
			continue
		}
		f, ok := pd.kr.FieldByName(store.FieldWriteBudget)
		if !ok {
			continue
		}
		nv, ok := pd.row.Set[f.ID]
		if !ok {
			continue
		}
		b := int64(0)
		if nv.Int != nil {
			b = *nv.Int
		}
		y := pd.row.ID
		if b < 0 {
			reject(CodeBudgetTree, pd.row.Name, store.FieldWriteBudget, "a write budget of %d is negative", b)
			continue
		}
		var ownOld, held int64
		if pd.row.Op == entry.Update {
			bg, err := v.Budgets(y)
			if err != nil {
				return err
			}
			if len(bg.Levels) > 0 {
				ownOld = bg.Levels[0].Rate
				if len(bg.Allowance) > 0 {
					held = bg.Allowance[0].Rate - ownOld
				}
			} else if b > 0 {
				if held, err = heldBelow(v, y, root); err != nil {
					return err
				}
			}
		}
		if b > 0 && held > b {
			reject(CodeBudgetTree, pd.row.Name, store.FieldWriteBudget,
				"tenant %s would have a write budget of %s a minute, and the budgets of the tenants below it total %s",
				childPath(t, pd.row.Name), kib(b), kib(held))
			continue
		}
		ownNew := int64(0)
		if b > 0 {
			ownNew = b - held
		}
		if y != t.ID {
			delta += ownNew - ownOld
			changed = true
		}
	}
	if !changed || delta <= 0 {
		return nil // a budget lowered, or none changed: what is held above falls or stays
	}
	h, bg, ok, err := store.Draws(v, t.ID)
	if err != nil || !ok {
		return err
	}
	budget, own := bg.Levels[0].Rate, bg.Levels[0].Rate
	if len(bg.Allowance) > 0 {
		budget = bg.Allowance[0].Rate
	}
	if total := budget - own + delta; total > budget {
		path := h.String()
		if tt, err := v.TenantByID(h); err == nil {
			path = tt.Path
		}
		reject(CodeBudgetTree, "tenant", store.FieldWriteBudget,
			"tenant %s has a write budget of %s a minute, and the budgets of its nearest budgeted tenants below it would total %s",
			path, kib(budget), kib(total))
	}
	return nil
}

// heldBelow is what the budgets below y hold: the budgets of its nearest budgeted
// descendants, found by walking its subtree, which stops at each budgeted tenant. It reads each
// tenant down to those, within the read's budget.
func heldBelow(v store.View, y, root ident.ID) (int64, error) {
	tk, err := v.Kind(root, "tenant")
	if err != nil {
		return 0, err
	}
	var sum int64
	next := []ident.ID{y}
	for len(next) > 0 {
		p := next[0]
		next = next[1:]
		var pos store.Position
		for {
			kids, np, err := v.List(p, tk.Kind, pos, 0)
			if err != nil {
				return 0, err
			}
			for _, k := range kids {
				if k.ID == p {
					continue
				}
				bg, err := v.Budgets(k.ID)
				if err != nil {
					return 0, err
				}
				switch {
				case len(bg.Allowance) > 0:
					sum += bg.Allowance[0].Rate
				case len(bg.Levels) > 0:
					sum += bg.Levels[0].Rate
				default:
					next = append(next, k.ID)
				}
			}
			if np.Done() {
				break
			}
			pos = np
		}
	}
	return sum, nil
}

func childPath(t store.Tenant, name string) string {
	if t.Path == "" {
		return name
	}
	return t.Path + "/" + name
}

// kib shows a rate in bytes, and in KiB when it is a whole number of them.
func kib(n int64) string {
	if n != 0 && n%1024 == 0 {
		return fmt.Sprintf("%d bytes (%d KiB)", n, n/1024)
	}
	return fmt.Sprintf("%d bytes", n)
}
