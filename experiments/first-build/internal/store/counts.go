package store

import (
	"encoding/json"
	"fmt"
	"path/filepath"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// RevisionCount is one revision of a kind and the live objects that read as it.
type RevisionCount struct {
	Tenant  ident.ID
	N       int
	Extends int // the revision it extends, or 0 for one with tables of its own
	Live    int
}

// RevisionCounts reads the database of the store in dir, read only, and counts the live
// objects of every kind named name in each of its revisions (`nextgen debug store --kind`,
// plans/stage3.md, slice 3). An object reads as the newest revision on its tables, so the
// count of a table goes to that revision, and an older revision on the same tables shows 0.
func RevisionCounts(dir, name string) ([]RevisionCount, error) {
	f, err := member.ReadFile(filepath.Join(dir, "state.db"))
	if err != nil {
		return nil, err
	}
	defer f.Close()
	rows, err := f.Query(`SELECT def FROM store_kind_revs WHERE name = ? ORDER BY kind, n`, name)
	if err != nil {
		return nil, err
	}
	var revs []kinds.KindRev
	for rows.Next() {
		var def string
		if err := rows.Scan(&def); err != nil {
			rows.Close()
			return nil, err
		}
		var kr kinds.KindRev
		if err := json.Unmarshal([]byte(def), &kr); err != nil {
			rows.Close()
			return nil, err
		}
		revs = append(revs, kr)
	}
	if err := rows.Close(); err != nil {
		return nil, err
	}
	if len(revs) == 0 {
		return nil, fmt.Errorf("no kind %q: %w", name, ErrNotFound)
	}
	byID := map[ident.ID]kinds.KindRev{}
	for _, kr := range revs {
		byID[kr.ID] = kr
	}
	get := func(id ident.ID) (kinds.KindRev, error) {
		if kr, ok := byID[id]; ok {
			return kr, nil
		}
		return kinds.KindRev{}, fmt.Errorf("kind revision %s: %w", id, ErrNotFound)
	}
	newest := map[ident.ID]int{} // table root -> index in revs of the newest revision on it
	roots := make([]ident.ID, len(revs))
	for i, kr := range revs {
		if roots[i], err = rootOf(kr, get); err != nil {
			return nil, err
		}
		newest[roots[i]] = i
	}
	out := make([]RevisionCount, len(revs))
	for i, kr := range revs {
		out[i] = RevisionCount{Tenant: kr.Tenant, N: kr.N}
		if !kr.Extends.IsZero() {
			out[i].Extends = byID[kr.Extends].N
		}
		if newest[roots[i]] != i {
			continue
		}
		if err := f.QueryRow(fmt.Sprintf(`SELECT count(*) FROM %s WHERE state = %d`, table(roots[i]), Live)).Scan(&out[i].Live); err != nil {
			return nil, err
		}
	}
	return out, nil
}
