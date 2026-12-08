package store

import (
	"errors"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// applier writes what an entry says: row-level results, never SQL from the entry. It must be
// deterministic. An error fails the entry, the same way on every member; a payload this release
// cannot decode halts the member instead.
type applier struct{ s *store }

func (a *applier) Apply(tx member.Tx, index uint64, payload []byte) ([]byte, error) {
	e, err := entry.Decode(payload)
	if err != nil {
		if errors.Is(err, entry.ErrFormat) {
			return nil, fmt.Errorf("%w: %v", member.ErrHalt, err)
		}
		return nil, err
	}
	var n int
	if err := tx.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_info'`).Scan(&n); err != nil {
		return nil, err
	}
	if e.Type == entry.Bootstrap {
		if n > 0 {
			return nil, errors.New("bootstrap: the store is bootstrapped already")
		}
		if err := bootstrap(tx, e, index); err != nil {
			return nil, err
		}
	} else if n == 0 {
		return nil, fmt.Errorf("%s entry before the bootstrap", e.Type)
	}

	idx := int64(index)
	gen := int64(e.Gen)
	entryKRs := map[ident.ID]kinds.KindRev{}
	for _, kr := range e.KindRevs {
		def, err := jsonText(kr)
		if err != nil {
			return nil, err
		}
		for _, q := range createTable(kr) {
			if err := tx.Exec(q); err != nil {
				return nil, fmt.Errorf("kind revision %s: %w", kr.ID, err)
			}
		}
		if err := tx.Exec(`INSERT INTO store_kind_revs (id, kind, tenant, name, n, def, log_index) VALUES (?, ?, ?, ?, ?, ?, ?)`,
			b(kr.ID), b(kr.Kind), b(kr.Tenant), kr.Name, kr.N, def, idx); err != nil {
			return nil, err
		}
		entryKRs[kr.ID] = kr
	}
	kindRev := func(id ident.ID) (kinds.KindRev, error) {
		if kr, ok := entryKRs[id]; ok {
			return kr, nil
		}
		return a.s.kindRev(tx, id)
	}

	var changeset []byte
	type rowSum struct {
		Op   entry.Op     `json:"op"`
		Kind string       `json:"kind"`
		ID   ident.ID     `json:"id"`
		Name string       `json:"name"`
		Rev  rev.Revision `json:"rev"`
		Note string       `json:"note,omitempty"`
	}
	var sums []rowSum
	switch {
	case e.Changeset != nil:
		changeset = b(e.Changeset.ID)
	case e.Decision != nil:
		changeset = b(e.Decision.ID) // a decision's rows name the decision that wrote them
	default:
		changeset = b(ident.ID{}) // the bootstrap, and approvals, belong to no changeset
	}
	for i, r := range e.Rows {
		kr, err := kindRev(r.KindRev)
		if err != nil {
			return nil, fmt.Errorf("row %d: %w", i, err)
		}
		if err := writeRow(tx, kr, r, gen, idx, changeset); err != nil {
			return nil, fmt.Errorf("row %d (%s %s): %w", i, kr.Name, r.Name, err)
		}
		note := ""
		if e.Decision != nil && i < len(e.Decision.Notes) {
			note = e.Decision.Notes[i]
		}
		sums = append(sums, rowSum{r.Op, kr.Name, r.ID, r.Name, r.Rev, note})
	}
	crashpoint.Hit("apply-rows")

	for _, rs := range e.Refs {
		if err := tx.Exec(`DELETE FROM store_refs WHERE src = ? AND field = ?`, b(rs.From), int64(rs.Field)); err != nil {
			return nil, err
		}
		for _, r := range rs.Refs {
			var target any
			if !r.Target.IsZero() {
				target = b(r.Target)
			}
			if err := tx.Exec(`INSERT INTO store_refs (src, field, pos, kind, tenant, name, target, obligation) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
				b(rs.From), int64(rs.Field), r.Pos, b(r.Kind), b(r.Tenant), r.Name, target, int(r.Obl)); err != nil {
				return nil, err
			}
		}
	}
	for _, r := range e.Resolves {
		var src []byte
		err := tx.QueryRow(`UPDATE store_refs SET target = ? WHERE src = ? AND field = ? AND pos = ? AND target IS NULL RETURNING src`,
			b(r.Target), b(r.From), int64(r.Field), r.Pos).Scan(&src)
		if err != nil {
			return nil, fmt.Errorf("resolve %s field %d pos %d: no waiting reference: %w", r.From, r.Field, r.Pos, err)
		}
	}
	if c := e.Changeset; c != nil {
		if err := tx.Exec(`INSERT INTO store_changesets (id, tenant, writer, agent, request_id, approval, diff_hash, changes, gen, log_index)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, b(c.ID), b(c.Tenant), c.Writer, c.Agent, nullID(c.RequestID), nullID(c.Approval),
			c.DiffHash[:], c.Changes, gen, idx); err != nil {
			return nil, err
		}
	}
	if ap := e.Approval; ap != nil {
		pol, err := jsonText(append([]string{}, ap.Policies...))
		if err != nil {
			return nil, err
		}
		if err := tx.Exec(`INSERT INTO store_approvals (id, tenant, writer, agent, input, diff, diff_hash, policies, gen, log_index)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, b(ap.ID), b(ap.Tenant), ap.Writer, ap.Agent, string(ap.Input), string(ap.Diff),
			ap.DiffHash[:], pol, gen, idx); err != nil {
			return nil, err
		}
	}
	if d := e.Decision; d != nil {
		rows, err := jsonText(sums)
		if err != nil {
			return nil, err
		}
		if err := tx.Exec(`INSERT INTO store_decisions (id, tenant, target, controller, request_id, reason, rows, gen, log_index)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`, b(d.ID), b(d.Tenant), nullID(d.Target), d.Controller, nullID(d.RequestID),
			d.Reason, rows, gen, idx); err != nil {
			return nil, err
		}
	}
	if rq := e.Request; rq != nil {
		var cs, ap any
		if e.Changeset != nil {
			cs = b(e.Changeset.ID)
		}
		if e.Approval != nil {
			ap = b(e.Approval.ID)
		}
		if err := tx.Exec(`INSERT INTO store_requests (actor, id, content, changeset, approval, reply, gen, log_index)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?)`, rq.Actor, b(rq.ID), rq.Content[:], cs, ap, string(rq.Reply), gen, idx); err != nil {
			return nil, err
		}
		return rq.Reply, nil
	}
	return nil, nil
}

func bootstrap(tx member.Tx, e *entry.Entry, index uint64) error {
	for _, q := range systemTables {
		if err := tx.Exec(q); err != nil {
			return fmt.Errorf("bootstrap: %w", err)
		}
	}
	var root ident.ID
	for _, r := range e.Rows {
		if r.ID == r.Tenant {
			root = r.ID
		}
	}
	if root.IsZero() {
		return errors.New("bootstrap: no root tenant (an object that is its own tenant)")
	}
	return tx.Exec(`INSERT INTO store_info (id, generation, bootstrap_index, payload_format, root) VALUES (1, ?, ?, ?, ?)`,
		int64(e.Gen), int64(index), entry.Format, b(root))
}

// writeRow inserts, updates or retires one object, and adds the new revision to its history.
// An update or retirement matches the previous revision: the tripwire. If no row matches, the
// entry fails, the same way on every member.
func writeRow(tx member.Tx, kr kinds.KindRev, r entry.Row, gen, idx int64, changeset []byte) error {
	t, h := table(kr.ID), history(kr.ID)
	cols := columns(kr)
	switch r.Op {
	case entry.Insert:
		args := []any{b(r.ID), b(r.Tenant), r.Name, int64(r.Rev.Gen), int64(r.Rev.N), r.Writer, changeset, idx, int(Live)}
		for _, f := range kr.Fields {
			v, ok := r.Set[f.ID]
			if !ok {
				return fmt.Errorf("insert lacks field %d", f.ID)
			}
			args = append(args, toSQL(v))
		}
		marks := strings.TrimSuffix(strings.Repeat("?, ", len(args)), ", ")
		if err := tx.Exec(fmt.Sprintf(`INSERT INTO %s (%s) VALUES (%s)`, t, cols, marks), args...); err != nil {
			return err
		}
		if err := tx.Exec(`INSERT INTO store_objects (id, kind_rev) VALUES (?, ?)`, b(r.ID), b(kr.ID)); err != nil {
			return err
		}
		return tx.Exec(fmt.Sprintf(`INSERT INTO %s (%s) VALUES (%s)`, h, cols, marks), args...)
	case entry.Update, entry.Retire, entry.Tombstone:
		set := []string{"gen = ?", "rev = ?", "writer = ?", "changeset = ?", "log_index = ?"}
		args := []any{int64(r.Rev.Gen), int64(r.Rev.N), r.Writer, changeset, idx}
		switch r.Op {
		case entry.Retire:
			set = append(set, "state = ?")
			args = append(args, int(Retiring))
		case entry.Tombstone:
			// Only a retiring object is tombstoned; the tripwire matches its revision too.
			set = append(set, "state = ?")
			args = append(args, int(Retired))
		}
		for _, f := range kr.Fields {
			if v, ok := r.Set[f.ID]; ok {
				set = append(set, col(f.ID)+" = ?")
				args = append(args, toSQL(v))
			}
		}
		args = append(args, b(r.ID), int64(r.Prev.Gen), int64(r.Prev.N))
		n := 9 + len(kr.Fields)
		vals := make([]any, n)
		ptrs := make([]any, n)
		for i := range vals {
			ptrs[i] = &vals[i]
		}
		where := "id = ? AND gen = ? AND rev = ?"
		if r.Op == entry.Tombstone {
			where += fmt.Sprintf(" AND state = %d", Retiring)
		}
		q := fmt.Sprintf(`UPDATE %s SET %s WHERE %s RETURNING %s`, t, strings.Join(set, ", "), where, cols)
		if err := tx.QueryRow(q, args...).Scan(ptrs...); err != nil {
			if errors.Is(err, member.ErrNoRows) {
				return fmt.Errorf("tripwire: no row %s at revision %s", r.ID, r.Prev)
			}
			return err
		}
		marks := strings.TrimSuffix(strings.Repeat("?, ", n), ", ")
		return tx.Exec(fmt.Sprintf(`INSERT INTO %s (%s) VALUES (%s)`, h, cols, marks), vals...)
	}
	return fmt.Errorf("unknown op %q", r.Op)
}

func b(id ident.ID) []byte { return id[:] }

func nullID(id ident.ID) any {
	if id.IsZero() {
		return nil
	}
	return id[:]
}
