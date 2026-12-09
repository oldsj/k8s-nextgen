package store

import (
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// CheckEntry runs the applier's own checks on an entry's kind revisions and rows before the
// entry is proposed, and gives the error the applier would fail it with. A release's plan runs
// it on its finalize entry, so a plan that is accepted is one that applies (plans/stage3.md,
// "Verification and fix: slice 1"): a committed entry always applies (ADR 0009).
//
// It reads nothing. known holds the stored kind revisions the entry names; the entry's own
// come first, as in the applier. The checks are the ones that need only the entry and those
// revisions: an extending revision is the next of its kind (extension), its table change is
// one the applier makes (extendTable, with each new column's default), and an insert sets
// every field of its kind revision (writeRow). What needs the store's rows (an identity or a
// live name taken, the tripwire, a later revision of the kind) is not checked here.
func CheckEntry(e *entry.Entry, known []kinds.KindRev) error {
	have := map[ident.ID]kinds.KindRev{}
	for _, kr := range known {
		have[kr.ID] = kr
	}
	get := func(id ident.ID) (kinds.KindRev, error) {
		if kr, ok := have[id]; ok {
			return kr, nil
		}
		return kinds.KindRev{}, fmt.Errorf("kind revision %s is not known", id)
	}
	made := map[ident.ID]bool{}
	for _, kr := range e.KindRevs {
		made[kr.ID] = true
		if !kr.Extends.IsZero() {
			prev, err := get(kr.Extends)
			if err == nil {
				err = nextRevision(prev, kr)
			}
			if err == nil {
				// The tables' names do not matter here: the statements are not run.
				_, err = extendTable(prev.ID, prev, kr)
			}
			if err != nil {
				return fmt.Errorf("kind revision %s (%s revision %d): %w", kr.ID, kr.Name, kr.N, err)
			}
		}
		have[kr.ID] = kr
	}
	for i, r := range e.Rows {
		kr, err := get(r.KindRev)
		if err != nil {
			return fmt.Errorf("row %d: %w", i, err)
		}
		if r.Op == entry.Insert || r.Op == entry.Move {
			if err := insertComplete(kr, r); err != nil {
				return fmt.Errorf("row %d (%s %s): %w", i, kr.Name, r.Name, err)
			}
		}
		if r.Op == entry.Move {
			// A move goes from a known revision of the kind into one this entry makes with
			// tables of its own (moveRow).
			from, err := get(r.From)
			if err == nil && (from.Kind != kr.Kind || !kr.Extends.IsZero() || !made[kr.ID]) {
				err = fmt.Errorf("a move from %s revision %d into %s revision %d, which is not a new revision of the kind with tables of its own",
					from.Name, from.N, kr.Name, kr.N)
			}
			if err != nil {
				return fmt.Errorf("row %d (%s %s): %w", i, kr.Name, r.Name, err)
			}
		}
	}
	return nil
}

// nextRevision checks that kr, a revision that extends prev, is the next revision of the same
// kind: the same kind object, name and tenant, and N one higher.
func nextRevision(prev, kr kinds.KindRev) error {
	if prev.Kind != kr.Kind || prev.Name != kr.Name || prev.Tenant != kr.Tenant || kr.N != prev.N+1 {
		return fmt.Errorf("it extends %s (%s revision %d), which is not the revision before it of the same kind", prev.ID, prev.Name, prev.N)
	}
	return nil
}

// insertComplete checks that an insert sets every field of its kind revision: the applier
// writes no default of its own.
func insertComplete(kr kinds.KindRev, r entry.Row) error {
	for _, f := range kr.Fields {
		if _, ok := r.Set[f.ID]; !ok {
			return fmt.Errorf("insert lacks field %d", f.ID)
		}
	}
	return nil
}
