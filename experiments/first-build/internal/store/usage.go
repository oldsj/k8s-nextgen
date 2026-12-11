package store

import (
	"errors"
	"fmt"

	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// Usage (plans/write-budgets.md, slice 1). The applier charges every entry it applies to one
// tenant, under one actor, in one of two shares: one entry, and the entry's size in the log
// plus a fixed part. The charge is derived from the entry and the store before it, in the
// entry's own transaction, so it commits with the entry or not at all, and a replay or a
// rebuild reaches the same rows. Nothing is refused for it yet.

// The two shares a charge falls in.
const (
	ShareChanges   = "changes"   // people's and agents' changesets and approvals, and the release's entries
	ShareDecisions = "decisions" // controllers' decisions, node_session decisions included
)

// ChargeFixed is the part of every entry's charge that does not depend on its size: what every
// entry costs whatever its size (the log record's checksum and chain, its sync, a store_log
// row, a changeset or decision row, a request row). It is 1 KiB, about what a small entry
// costs on disk.
const ChargeFixed = 1024

// usageTables are the usage rows and the index they count from. store_usage holds one row per
// (tenant, share, actor): the entries charged and their bytes. store_usage_from is the first
// index charged, always the bootstrap's (applier.charge).
var usageTables = []string{
	`CREATE TABLE store_usage (tenant BLOB NOT NULL, share TEXT NOT NULL, actor BLOB NOT NULL,
		entries INTEGER NOT NULL, bytes INTEGER NOT NULL, PRIMARY KEY (tenant, share, actor)) STRICT, WITHOUT ROWID`,
	`CREATE TABLE store_usage_from (id INTEGER PRIMARY KEY CHECK (id = 1), gen INTEGER NOT NULL, idx INTEGER NOT NULL) STRICT`,
}

// Charge is the one rule that says what an entry is charged to: the tenant, the actor and the
// share. root is the root tenant.
//   - A changeset or an approval: its tenant, under its agent if it has one, else its writer,
//     in the changes share.
//   - A decision: its tenant (the root when it names none), under its controller, in the
//     decisions share. A node_session decision is the root's.
//   - The bootstrap and a finalize entry: the root, under the writer of its first row (the
//     release's actor), in the changes share.
//
// The bytes charged are ChargeBytes of the entry's payload.
func Charge(e *entry.Entry, root ident.ID) (tenant, actor ident.ID, share string) {
	orRoot := func(t ident.ID) ident.ID {
		if t.IsZero() {
			return root
		}
		return t
	}
	orWriter := func(agent, writer ident.ID) ident.ID {
		if !agent.IsZero() {
			return agent
		}
		return writer
	}
	switch {
	case e.Changeset != nil:
		return orRoot(e.Changeset.Tenant), orWriter(e.Changeset.Agent, e.Changeset.Writer), ShareChanges
	case e.Approval != nil:
		return orRoot(e.Approval.Tenant), orWriter(e.Approval.Agent, e.Approval.Writer), ShareChanges
	case e.Decision != nil:
		return orRoot(e.Decision.Tenant), e.Decision.Controller, ShareDecisions
	}
	var w ident.ID
	if len(e.Rows) > 0 {
		w = e.Rows[0].Writer
	}
	return root, w, ShareChanges
}

// ChargeBytes is what an entry of n bytes is charged: n, the payload as the applier receives
// it and the log keeps it inside the member's 17-byte envelope (the envelope's version byte and
// proposal ID are not counted), plus ChargeFixed.
func ChargeBytes(n int) int64 { return int64(n) + ChargeFixed }

// charge adds e's charge to store_usage, in the entry's transaction (index idx, generation
// gen). size is the payload's length. The bootstrap entry makes the tables, so on every store
// that has them usage counts from the bootstrap. A store made before them gains them only if
// its database is rebuilt from the start of the log; otherwise its entries are not charged
// here, and the server refuses it at start once its log is applied (P0521,
// admission.usageRefusal).
func (a *applier) charge(tx member.Tx, e *entry.Entry, gen, idx int64, size int) error {
	a.s.mu.Lock()
	known := a.s.usage
	a.s.mu.Unlock()
	if !known {
		var n int
		if err := tx.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_usage'`).Scan(&n); err != nil {
			return err
		}
		switch {
		case n > 0:
			// Committed by an earlier entry. (One made in this entry's own transaction is
			// not cached, as a failed entry rolls it back.)
			a.s.mu.Lock()
			a.s.usage = true
			a.s.mu.Unlock()
		case e.Type != entry.Bootstrap:
			return nil
		default:
			for _, q := range usageTables {
				if err := tx.Exec(q); err != nil {
					return fmt.Errorf("the usage tables: %w", err)
				}
			}
			if err := tx.Exec(`INSERT INTO store_usage_from (id, gen, idx) VALUES (1, ?, ?)`, gen, idx); err != nil {
				return err
			}
		}
	}
	var root []byte
	if err := tx.QueryRow(`SELECT root FROM store_info WHERE id = 1`).Scan(&root); err != nil {
		return fmt.Errorf("the usage charge: the root tenant: %w", err)
	}
	tenant, actor, share := Charge(e, ident.ID(root))
	if err := tx.Exec(`INSERT INTO store_usage (tenant, share, actor, entries, bytes) VALUES (?, ?, ?, 1, ?)
		ON CONFLICT (tenant, share, actor) DO UPDATE SET entries = entries + 1, bytes = bytes + excluded.bytes`,
		b(tenant), share, b(actor), ChargeBytes(size)); err != nil {
		return err
	}
	return a.levels(tx, e, idx, size, ident.ID(root)) // budget.go
}

// sizeFigures are the member's file sizes, in bytes, as status figures.
func sizeFigures(m *member.Member) []Figure {
	z := m.Sizes()
	return []Figure{{"db_bytes", z.DB}, {"wal_bytes", z.WAL}, {"log_live_bytes", z.LogLive},
		{"log_sealed_bytes", z.LogSealed}, {"snapshot_bytes", z.Snapshots}}
}

// UsageRow is what one actor has been charged in one share of one tenant.
type UsageRow struct {
	Tenant, Actor  ident.ID
	Share          string
	Entries, Bytes int64
}

// Usage is one tenant's usage rows, in share then actor order, and the index usage counts
// from, the bootstrap's. A zero From means the store has no usage tables: it was made before
// them, and the server refuses it at start (P0521).
type Usage struct {
	From rev.Index
	Rows []UsageRow
}

// Usage reads the usage rows of one tenant (not those below it): one row of the read's budget
// for the index counted from, and one for each row.
func (v *view) Usage(tenant ident.ID) (Usage, error) {
	if err := v.bootstrapped(); err != nil {
		return Usage{}, err
	}
	var n int
	if err := v.row(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_usage'`).Scan(&n); err != nil {
		return Usage{}, err
	}
	if n == 0 {
		return Usage{}, nil
	}
	var u Usage
	var gen, idx int64
	if err := v.row(`SELECT gen, idx FROM store_usage_from WHERE id = 1`).Scan(&gen, &idx); err != nil && !errors.Is(err, ErrNotFound) {
		return Usage{}, err
	}
	u.From = rev.Index{Gen: rev.Gen(gen), I: uint64(idx)}
	err := v.each(func(scan func(...any) error) error {
		var r UsageRow
		var actor []byte
		if err := scan(&r.Share, &actor, &r.Entries, &r.Bytes); err != nil {
			return err
		}
		r.Tenant, r.Actor = tenant, ident.ID(actor)
		u.Rows = append(u.Rows, r)
		return nil
	}, `SELECT share, actor, entries, bytes FROM store_usage WHERE tenant = ? ORDER BY share, actor`, b(tenant))
	return u, err
}

// PositionAfter is the position of List just after an object of the given name and identity:
// the next page starts with the object after it. usage's pages walk the tenant tree with it,
// one child at a time (plans/write-budgets.md, slice 3).
func PositionAfter(name string, id ident.ID) Position { return Position{name: name, id: id} }
