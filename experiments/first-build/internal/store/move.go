package store

import (
	"errors"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// A declared migration's rewrite (plans/stage3.md, slice 3, decision 16). The entry carries a
// kind revision with tables of its own, the kind object's update, and one move row per live
// or retiring object with all its new values. The applier runs no step: it moves each row out
// of the earlier tables and into the new ones, checking the row's previous revision, and then
// checks that no live or retiring object was left behind. Any failure fails the whole entry,
// so the kind is wholly old or wholly new. History stays in the earlier tables, and so do
// retired objects, which ObjectByID still finds there.

// migration checks kr, a revision with tables of its own of a kind that has one already: it is
// the next revision of that kind, by the same kind object, name and tenant.
func (a *applier) migration(tx member.Tx, kr kinds.KindRev, get func(ident.ID) (kinds.KindRev, error)) error {
	prev, err := newestRev(tx, kr.Kind, get)
	if err != nil {
		return err
	}
	if prev.Name != kr.Name || prev.Tenant != kr.Tenant || kr.N != prev.N+1 {
		return fmt.Errorf("it is not the next revision of %s (revision %d)", prev.Name, prev.N)
	}
	if prev.Class != kinds.Declared || kr.Class != kinds.Declared {
		return errors.New("only a declared kind is migrated")
	}
	return nil
}

// newestRev is the kind object kind's newest revision in store_kind_revs, this entry's
// included once inserted there.
func newestRev(tx member.Tx, kind ident.ID, get func(ident.ID) (kinds.KindRev, error)) (kinds.KindRev, error) {
	var id []byte
	if err := tx.QueryRow(`SELECT id FROM store_kind_revs WHERE kind = ? ORDER BY n DESC LIMIT 1`, b(kind)).Scan(&id); err != nil {
		if errors.Is(err, member.ErrNoRows) {
			return kinds.KindRev{}, fmt.Errorf("kind %s has no revision", kind)
		}
		return kinds.KindRev{}, err
	}
	return get(ident.ID(id))
}

// current checks that an insert of a declared kind goes into the tables of its kind's newest
// revision: after a migration, the earlier tables take no new object.
func (a *applier) current(tx member.Tx, kr kinds.KindRev, root ident.ID, get func(ident.ID) (kinds.KindRev, error)) error {
	cur, err := newestRev(tx, kr.Kind, get)
	if err != nil {
		return err
	}
	if cur.ID == kr.ID {
		return nil
	}
	r, err := rootOf(cur, get)
	if err != nil {
		return err
	}
	if r != root {
		return failWith(VerdictPrev, "tripwire: an insert under %s revision %d, and the kind's tables are revision %d's", kr.Name, kr.N, cur.N)
	}
	return nil
}

// moveRow moves one object from the tables of r.From's chain into root's, those of kr, a
// revision this entry makes with tables of its own. The row leaves the earlier table only at
// its previous revision (the tripwire), so a concurrent write to the object fails the entry.
// Its writer, state and source stay; its revision, changeset and log index are this entry's.
func (a *applier) moveRow(tx member.Tx, kr kinds.KindRev, root ident.ID, r entry.Row, gen, idx int64, changeset []byte,
	get func(ident.ID) (kinds.KindRev, error), made map[ident.ID]kinds.KindRev) error {
	if _, ok := made[kr.ID]; !ok || !kr.Extends.IsZero() || kr.Class != kinds.Declared {
		return errors.New("a move goes into a declared kind's revision with tables of its own, made by the same entry")
	}
	from, err := get(r.From)
	if err != nil {
		return fmt.Errorf("its source: %w", err)
	}
	froot, err := rootOf(from, get)
	if err != nil {
		return err
	}
	if from.Kind != kr.Kind || froot == root {
		return fmt.Errorf("a move from %s revision %d to %s revision %d: not an earlier table of the same kind", from.Name, from.N, kr.Name, kr.N)
	}
	if err := insertComplete(kr, r); err != nil {
		return err
	}
	var tenant, writer []byte
	var name string
	var state int
	var source *string
	err = tx.QueryRow(fmt.Sprintf(`DELETE FROM %s WHERE id = ? AND gen = ? AND rev = ? AND state IN (%d, %d) RETURNING tenant, name, writer, state, source`,
		table(froot), Live, Retiring), b(r.ID), int64(r.Prev.Gen), int64(r.Prev.N)).Scan(&tenant, &name, &writer, &state, &source)
	if errors.Is(err, member.ErrNoRows) {
		return failWith(VerdictPrev, "tripwire: no live or retiring row %s at revision %s to move", r.ID, r.Prev)
	}
	if err != nil {
		return err
	}
	if ident.ID(tenant) != r.Tenant || name != r.Name || ident.ID(writer) != r.Writer || (State(state) == Retiring) != r.Retiring {
		return fmt.Errorf("the row %s at revision %s is not the one the move names (tenant, name, writer or state)", r.ID, r.Prev)
	}
	if State(state) == Live {
		var one int
		err := tx.QueryRow(fmt.Sprintf(`SELECT 1 FROM %s WHERE tenant = ? AND name = ? AND state = %d`, table(root), Live), tenant, name).Scan(&one)
		if err == nil {
			return failWith(VerdictName, "the live name %s is taken", name)
		} else if !errors.Is(err, member.ErrNoRows) {
			return err
		}
	}
	var src any
	if source != nil {
		src = *source
	}
	args := []any{b(r.ID), tenant, name, int64(r.Rev.Gen), int64(r.Rev.N), writer, changeset, idx, state, src}
	for _, f := range kr.Fields {
		args = append(args, toSQL(r.Set[f.ID]))
	}
	cols := columns(kr)
	marks := strings.TrimSuffix(strings.Repeat("?, ", len(args)), ", ")
	if err := tx.Exec(fmt.Sprintf(`INSERT INTO %s (%s) VALUES (%s)`, table(root), cols, marks), args...); err != nil {
		return err
	}
	if err := tx.Exec(fmt.Sprintf(`INSERT INTO %s (%s) VALUES (%s)`, history(root), cols, marks), args...); err != nil {
		return err
	}
	var one []byte
	if err := tx.QueryRow(`UPDATE store_objects SET kind_rev = ? WHERE id = ? RETURNING id`, b(kr.ID), b(r.ID)).Scan(&one); err != nil {
		return fmt.Errorf("the object %s: %w", r.ID, err)
	}
	return nil
}

// movedAll checks, after the rows, that kr's kind has no live or retiring object left in the
// tables of its earlier revisions.
func (a *applier) movedAll(tx member.Tx, kr kinds.KindRev, get func(ident.ID) (kinds.KindRev, error)) error {
	seen := map[ident.ID]bool{}
	for n := 1; n < kr.N; n++ {
		var id []byte
		if err := tx.QueryRow(`SELECT id FROM store_kind_revs WHERE kind = ? AND n = ?`, b(kr.Kind), n).Scan(&id); err != nil {
			return fmt.Errorf("revision %d: %w", n, err)
		}
		p, err := get(ident.ID(id))
		if err != nil {
			return err
		}
		root, err := rootOf(p, get)
		if err != nil {
			return err
		}
		if seen[root] {
			continue
		}
		seen[root] = true
		var left int
		if err := tx.QueryRow(fmt.Sprintf(`SELECT count(*) FROM %s WHERE state IN (%d, %d)`, table(root), Live, Retiring)).Scan(&left); err != nil {
			return err
		}
		if left > 0 {
			return failWith(VerdictPrev, "tripwire: %d live or retiring objects of %s are left in revision %d's tables; the entry moves every one", left, kr.Name, p.N)
		}
	}
	return nil
}
