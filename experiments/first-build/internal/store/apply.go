package store

import (
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/crashpoint"
	"github.com/oldsj/k8s-nextgen/internal/entry"
	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
	"github.com/oldsj/k8s-nextgen/internal/release"
	"github.com/oldsj/k8s-nextgen/internal/rev"
	"github.com/oldsj/k8s-nextgen/internal/store/member"
)

// applier writes what an entry says: row-level results, never SQL from the entry. It must be
// deterministic. An error fails the entry, the same way on every member; a payload this release
// cannot decode halts the member instead.
type applier struct{ s *store }

// Verdicts. A data error fails the entry: its writes roll back, it is recorded as failed
// under one verdict, and the member keeps running. Three verdicts are the ones the design
// names, and a fourth is the tombstone's own; any other data error is recorded under other,
// so status shows it apart. An
// environment error (I/O, a full disk) is not a verdict: the member's transaction records it
// as a fault, and the process exits before anything is recorded; the restart replays.
const (
	VerdictPrev     = "prev"     // the previous revision does not match (the tripwire)
	VerdictIdentity = "identity" // the identity exists
	VerdictName     = "name"     // the live name is taken
	// VerdictHeld: the entry writes a tombstone of an object that a dependency reference still
	// resolves to once the entry's rows and references are applied (plans/controllers.md,
	// slice 1). A retiring object keeps its references until its own tombstone, so nothing it
	// refers to is retired before it.
	VerdictHeld  = "held"
	VerdictOther = "other" // any other data error
)

// Verdicts in the order status lists them.
var Verdicts = []string{VerdictPrev, VerdictIdentity, VerdictName, VerdictHeld, VerdictOther}

// verdictError is a failure the applier decided from the data it read in the entry's own
// transaction: the row at the previous revision, the identity lookup, the live-name lookup.
// The engine's error text decides nothing, so another engine gives the same verdicts.
type verdictError struct {
	verdict string
	msg     string
}

func (e *verdictError) Error() string { return e.msg }

func failWith(v, format string, a ...any) error {
	return &verdictError{v, fmt.Sprintf(format, a...)}
}

// verdict names the verdict for a data error: one of the three when the applier decided it,
// otherwise other. A constraint the engine enforces that the applier did not check first,
// a unique index say, lands under other, so status shows the check is missing.
func verdict(err error) string {
	if ve, ok := errors.AsType[*verdictError](err); ok {
		return ve.verdict
	}
	return VerdictOther
}

// Apply applies one entry. A failed entry's reason starts with its verdict: "name: ...". A
// panic in the applier is a data error too, recorded under other.
func (a *applier) Apply(tx member.Tx, index uint64, payload []byte) (out []byte, err error) {
	defer func() {
		if r := recover(); r != nil {
			out, err = nil, fmt.Errorf("%s: panic: %v", VerdictOther, r)
		}
	}()
	out, err = a.apply(tx, index, payload)
	if err != nil && !errors.Is(err, member.ErrHalt) {
		return nil, fmt.Errorf("%s: %w", verdict(err), err)
	}
	return out, err
}

func (a *applier) apply(tx member.Tx, index uint64, payload []byte) ([]byte, error) {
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
	// The commit time and the running time never decrease. Either one going back means a
	// leader bug, not a bad changeset, so the member halts at this entry.
	var lastTime, lastRunning int64
	if err := tx.QueryRow(`SELECT time, running FROM store_log ORDER BY idx DESC LIMIT 1`).Scan(&lastTime, &lastRunning); err != nil && !errors.Is(err, member.ErrNoRows) {
		return nil, err
	}
	if e.Time < lastTime || e.Running < lastRunning {
		return nil, fmt.Errorf("%w: entry %d: commit time %d and running time %d go back from %d and %d",
			member.ErrHalt, index, e.Time, e.Running, lastTime, lastRunning)
	}
	if err := tx.Exec(`INSERT INTO store_log (idx, time, running) VALUES (?, ?, ?)`, int64(index), e.Time, e.Running); err != nil {
		return nil, err
	}
	a.s.noteApplied(e.Time, e.Running)

	idx := int64(index)
	gen := int64(e.Gen)
	if err := finalize(tx, e); err != nil {
		return nil, err
	}
	if err := a.refHistory(tx, gen, idx); err != nil {
		return nil, err
	}
	entryKRs := map[ident.ID]kinds.KindRev{}
	kindRev := func(id ident.ID) (kinds.KindRev, error) {
		if kr, ok := entryKRs[id]; ok {
			return kr, nil
		}
		return a.s.kindRev(tx, id)
	}
	for _, kr := range e.KindRevs {
		def, err := jsonText(kr)
		if err != nil {
			return nil, err
		}
		stmts := createTable(kr)
		if !kr.Extends.IsZero() {
			if stmts, err = a.extension(tx, kr, kindRev); err != nil {
				return nil, fmt.Errorf("kind revision %s (%s revision %d): %w", kr.ID, kr.Name, kr.N, err)
			}
		} else if kr.N > 1 {
			if err := a.migration(tx, kr, kindRev); err != nil {
				return nil, fmt.Errorf("kind revision %s (%s revision %d): %w", kr.ID, kr.Name, kr.N, err)
			}
		}
		for _, q := range stmts {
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
	moves, moved := 0, 0
	var tombstoned []entry.Row
	for _, r := range e.Rows {
		if r.Op == entry.Move {
			moves++
		}
		if r.Op == entry.Tombstone {
			tombstoned = append(tombstoned, r)
		}
	}
	for i, r := range e.Rows {
		kr, err := kindRev(r.KindRev)
		if err != nil {
			return nil, fmt.Errorf("row %d: %w", i, err)
		}
		root, err := rootOf(kr, kindRev)
		if err != nil {
			return nil, fmt.Errorf("row %d: %w", i, err)
		}
		if r.Op == entry.Move {
			if err := a.moveRow(tx, kr, root, r, gen, idx, changeset, kindRev, entryKRs); err != nil {
				return nil, fmt.Errorf("row %d (%s %s): %w", i, kr.Name, r.Name, err)
			}
			if moved++; moved == (moves+1)/2 {
				crashpoint.Hit("apply-move")
			}
		} else {
			if r.Op == entry.Insert && kr.Class == kinds.Declared {
				if err := a.current(tx, kr, root, kindRev); err != nil {
					return nil, fmt.Errorf("row %d (%s %s): %w", i, kr.Name, r.Name, err)
				}
			}
			if err := writeRow(tx, kr, root, r, gen, idx, changeset); err != nil {
				return nil, fmt.Errorf("row %d (%s %s): %w", i, kr.Name, r.Name, err)
			}
		}
		note := ""
		if e.Decision != nil && i < len(e.Decision.Notes) {
			note = e.Decision.Notes[i]
		}
		sums = append(sums, rowSum{r.Op, kr.Name, r.ID, r.Name, r.Rev, note})
	}
	crashpoint.Hit("apply-rows")
	// A revision with tables of its own, of a kind that had objects, moves every one: the
	// earlier tables keep no live or retiring object, so the kind is wholly new.
	for _, kr := range e.KindRevs {
		if kr.Extends.IsZero() && kr.N > 1 {
			if err := a.movedAll(tx, kr, kindRev); err != nil {
				return nil, fmt.Errorf("kind revision %s (%s revision %d): %w", kr.ID, kr.Name, kr.N, err)
			}
		}
	}

	for _, rs := range e.Refs {
		if err := setRefs(tx, rs, gen, idx); err != nil {
			return nil, err
		}
	}
	for _, r := range e.Resolves {
		var kind, tenant []byte
		var name string
		var obl int
		err := tx.QueryRow(`UPDATE store_refs SET target = ? WHERE src = ? AND field = ? AND pos = ? AND target IS NULL RETURNING kind, tenant, name, obligation`,
			b(r.Target), b(r.From), int64(r.Field), r.Pos).Scan(&kind, &tenant, &name, &obl)
		if err != nil {
			return nil, fmt.Errorf("resolve %s field %d pos %d: no waiting reference: %w", r.From, r.Field, r.Pos, err)
		}
		ref := entry.Ref{Pos: r.Pos, Kind: ident.ID(kind), Tenant: ident.ID(tenant), Name: name, Target: r.Target, Obl: entry.Obligation(obl)}
		if err := refHistoryRow(tx, r.From, r.Field, &ref, gen, idx); err != nil {
			return nil, err
		}
	}
	// Tombstones, after every row, reference set and resolve of the entry. The references a
	// retired object held go, with a reference history row each, so the history shows them
	// up to the index before. Then no dependency reference may still resolve to it. Both come
	// at the entry's end, so an entry that retires a referrer and its target applies in either
	// row order, and a reference set the entry wrote for a tombstoned object does not stay.
	for _, r := range tombstoned {
		if err := clearRefs(tx, r.ID, gen, idx); err != nil {
			return nil, err
		}
	}
	for _, r := range tombstoned {
		var src []byte
		err := tx.QueryRow(`SELECT src FROM store_refs WHERE target = ? AND obligation = ? ORDER BY src, field, pos LIMIT 1`,
			b(r.ID), int(entry.Dependency)).Scan(&src)
		if err == nil {
			return nil, failWith(VerdictHeld, "tombstone of %s (%s): object %s still refers to it; a retiring object keeps its references until its own tombstone",
				r.ID, r.Name, ident.ID(src))
		} else if !errors.Is(err, member.ErrNoRows) {
			return nil, err
		}
	}
	if c := e.Changeset; c != nil {
		if err := tx.Exec(`INSERT INTO store_changesets (id, tenant, writer, agent, request_id, approval, diff_hash, changes, gen, log_index)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, b(c.ID), b(c.Tenant), b(c.Writer), nullID(c.Agent), nullID(c.RequestID), nullID(c.Approval),
			c.DiffHash[:], c.Changes, gen, idx); err != nil {
			return nil, err
		}
	}
	if ap := e.Approval; ap != nil {
		pol, err := jsonText(append([]string{}, ap.Policies...))
		if err != nil {
			return nil, err
		}
		if err := tx.Exec(`INSERT INTO store_approvals (id, tenant, writer, agent, for_actor, input, diff, diff_hash, policies, gen, log_index)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, b(ap.ID), b(ap.Tenant), b(ap.Writer), nullID(ap.Agent), b(ap.For), string(ap.Input), string(ap.Diff),
			ap.DiffHash[:], pol, gen, idx); err != nil {
			return nil, err
		}
	}
	if d := e.Decision; d != nil {
		rows, err := jsonText(sums)
		if err != nil {
			return nil, err
		}
		var trig, readAt, declRev any
		if d.Trigger != nil {
			t, err := jsonText(d.Trigger)
			if err != nil {
				return nil, err
			}
			trig = t
		}
		if !d.ReadAt.IsZero() {
			readAt = d.ReadAt.String()
		}
		if !d.DeclRev.IsZero() {
			declRev = d.DeclRev.String()
		}
		if err := tx.Exec(`INSERT INTO store_decisions (id, tenant, target, controller, request_id, reason, rows, gen, log_index, trigger, read_at, decl_rev)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, b(d.ID), b(d.Tenant), nullID(d.Target), b(d.Controller), nullID(d.RequestID),
			d.Reason, rows, gen, idx, trig, readAt, declRev); err != nil {
			return nil, err
		}
	}
	if err := a.charge(tx, e, gen, idx, len(payload)); err != nil {
		return nil, err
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
			VALUES (?, ?, ?, ?, ?, ?, ?, ?)`, b(rq.Actor), b(rq.ID), rq.Content[:], cs, ap, string(rq.Reply), gen, idx); err != nil {
			return nil, err
		}
		return rq.Reply, nil
	}
	return nil, nil
}

func bootstrap(tx member.Tx, e *entry.Entry, index uint64) error {
	for _, q := range append(append([]string{}, systemTables...), refHistoryTables...) {
		if err := tx.Exec(q); err != nil {
			return fmt.Errorf("bootstrap: %w", err)
		}
	}
	// The reference history is complete from the bootstrap on.
	if err := tx.Exec(`INSERT INTO store_ref_history_from (id, gen, idx) VALUES (1, ?, 0)`, int64(e.Gen)); err != nil {
		return fmt.Errorf("bootstrap: %w", err)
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
	// The cluster version the entry says, not this binary's: a newer release that rebuilds
	// the database from the log replays the bootstrap, and then the finalize entry that
	// brought the store forward. A bootstrap entry without one was written by release 1.
	version := 1
	if r := e.Release; r != nil {
		if r.From != 0 || r.To < 1 {
			return fmt.Errorf("bootstrap: cluster versions %d to %d; a bootstrap goes from 0 to the version the store starts at", r.From, r.To)
		}
		version = r.To
	}
	return tx.Exec(`INSERT INTO store_info (id, generation, bootstrap_index, payload_format, root, cluster_version) VALUES (1, ?, ?, ?, ?, ?)`,
		int64(e.Gen), int64(index), entry.Format, b(root), version)
}

// refHistory makes the reference history's tables in a store bootstrapped by a release
// without them, in the transaction of the first entry this release applies to it (index idx):
// the references as store_refs holds them are copied in at idx - 1, and the history is complete
// from there. Earlier indexes have no reference history, and an as-of read there says so.
//
// The plan had the member make the table at open. The member writes only in an entry's
// transaction, so a table made at open would make each member's file depend on when it was
// opened; made here, it is made at the same index on every member that applies the log.
func (a *applier) refHistory(tx member.Tx, gen, idx int64) error {
	a.s.mu.Lock()
	known := a.s.refHist
	a.s.mu.Unlock()
	if known {
		return nil
	}
	var n int
	if err := tx.QueryRow(`SELECT count(*) FROM sqlite_schema WHERE name = 'store_ref_history'`).Scan(&n); err != nil {
		return err
	}
	if n > 0 {
		// Committed by an earlier entry: from now on it is not looked for. (A table made in
		// this entry's own transaction is not cached, as a failed entry rolls it back.)
		a.s.mu.Lock()
		a.s.refHist = true
		a.s.mu.Unlock()
		return nil
	}
	for _, q := range refHistoryTables {
		if err := tx.Exec(q); err != nil {
			return fmt.Errorf("the reference history: %w", err)
		}
	}
	if err := tx.Exec(`INSERT INTO store_ref_history_from (id, gen, idx) VALUES (1, ?, ?)`, gen, idx-1); err != nil {
		return err
	}
	return tx.Exec(`INSERT INTO store_ref_history (src, field, pos, gen, idx, kind, tenant, name, target, obligation)
		SELECT src, field, pos, ?, ?, kind, tenant, name, target, obligation FROM store_refs`, gen, idx-1)
}

// setRefs replaces every reference of (rs.From, rs.Field) with rs.Refs, and writes a reference
// history row for each one that changed: a new or different reference, or one that is gone.
// One that stays as it was writes nothing.
func setRefs(tx member.Tx, rs entry.RefSet, gen, idx int64) error {
	// The references before, read in one row: the Tx has no multi-row query.
	type old struct {
		kind, tenant, target string // hex; target "" while unresolved
		name                 string
		obl                  int
	}
	var list string
	if err := tx.QueryRow(`SELECT json_group_array(json_array(pos, hex(kind), hex(tenant), name, CASE WHEN target IS NULL THEN '' ELSE hex(target) END, obligation))
		FROM store_refs WHERE src = ? AND field = ?`, b(rs.From), int64(rs.Field)).Scan(&list); err != nil {
		return err
	}
	var raw [][]any
	if err := json.Unmarshal([]byte(list), &raw); err != nil {
		return fmt.Errorf("the references of %s field %d: %w", rs.From, rs.Field, err)
	}
	before := map[int]old{}
	for _, x := range raw {
		if len(x) != 6 {
			return fmt.Errorf("the references of %s field %d: a row of %d values", rs.From, rs.Field, len(x))
		}
		pos, _ := x[0].(float64)
		obl, _ := x[5].(float64)
		o := old{obl: int(obl)}
		o.kind, _ = x[1].(string)
		o.tenant, _ = x[2].(string)
		o.name, _ = x[3].(string)
		o.target, _ = x[4].(string)
		before[int(pos)] = o
	}
	if err := tx.Exec(`DELETE FROM store_refs WHERE src = ? AND field = ?`, b(rs.From), int64(rs.Field)); err != nil {
		return err
	}
	for _, r := range rs.Refs {
		var target any
		if !r.Target.IsZero() {
			target = b(r.Target)
		}
		if err := tx.Exec(`INSERT INTO store_refs (src, field, pos, kind, tenant, name, target, obligation) VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
			b(rs.From), int64(rs.Field), r.Pos, b(r.Kind), b(r.Tenant), r.Name, target, int(r.Obl)); err != nil {
			return err
		}
		o, had := before[r.Pos]
		delete(before, r.Pos)
		target2 := ""
		if !r.Target.IsZero() {
			target2 = hexID(r.Target)
		}
		if had && o.kind == hexID(r.Kind) && o.tenant == hexID(r.Tenant) && o.name == r.Name && o.obl == int(r.Obl) && o.target == target2 {
			continue
		}
		if err := refHistoryRow(tx, rs.From, rs.Field, &r, gen, idx); err != nil {
			return err
		}
	}
	for pos := range before {
		if err := refHistoryRow(tx, rs.From, rs.Field, &entry.Ref{Pos: pos}, gen, idx); err != nil {
			return err
		}
	}
	return nil
}

// clearRefs removes every reference src holds, in every field, and writes the reference
// history row that says each is gone from this index. A tombstone's entry calls it.
func clearRefs(tx member.Tx, src ident.ID, gen, idx int64) error {
	var list string
	if err := tx.QueryRow(`SELECT json_group_array(json_array(field, pos)) FROM store_refs WHERE src = ?`, b(src)).Scan(&list); err != nil {
		return err
	}
	var held [][2]int64
	if err := json.Unmarshal([]byte(list), &held); err != nil {
		return fmt.Errorf("the references of %s: %w", src, err)
	}
	if len(held) == 0 {
		return nil
	}
	if err := tx.Exec(`DELETE FROM store_refs WHERE src = ?`, b(src)); err != nil {
		return err
	}
	for _, x := range held {
		if err := refHistoryRow(tx, src, kinds.FieldID(x[0]), &entry.Ref{Pos: int(x[1])}, gen, idx); err != nil {
			return err
		}
	}
	return nil
}

// refHistoryRow writes one reference history row; a zero kind writes the row that says the
// reference is gone. A second change of one reference in one entry replaces the first.
func refHistoryRow(tx member.Tx, src ident.ID, field kinds.FieldID, r *entry.Ref, gen, idx int64) error {
	var kind, tenant, name, target, obl any
	if !r.Kind.IsZero() {
		kind, tenant, name, obl = b(r.Kind), b(r.Tenant), r.Name, int(r.Obl)
		if !r.Target.IsZero() {
			target = b(r.Target)
		}
	}
	return tx.Exec(`INSERT OR REPLACE INTO store_ref_history (src, field, pos, gen, idx, kind, tenant, name, target, obligation)
		VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`, b(src), int64(field), r.Pos, gen, idx, kind, tenant, name, target, obl)
}

// finalize checks and applies a finalize entry's cluster versions (plans/stage3.md, slice 1):
// the store must be at From, and goes to To. Only a finalize entry and the bootstrap carry
// them; bootstrap applies its own. A finalize entry's kind revisions and rows are applied as
// any entry's are, in the same transaction, so a crash anywhere in it leaves the store at
// From, and the restart applies the entry from the log.
//
// A finalize entry to a cluster version above this release halts the member (ADR 0020;
// plans/release-13.md, slice F): a newer release wrote it, and this binary cannot know what
// that version means. Nothing of the entry is applied, the store stays at From, and every
// later start of this binary halts at the same index. It comes before the entry's other
// checks, which are the newer release's to judge.
func finalize(tx member.Tx, e *entry.Entry) error {
	switch {
	case e.Type == entry.Bootstrap:
		return nil
	case e.Type != entry.FinalizeT && e.Release == nil:
		return nil
	case e.Type != entry.FinalizeT:
		return fmt.Errorf("a %s entry carries cluster versions; only a finalize entry does", e.Type)
	case e.Release == nil:
		return errors.New("a finalize entry without its cluster versions")
	case e.Release.To > release.Version:
		return fmt.Errorf("%w: a finalize entry to cluster version %d, above this release, %d: start release %d or later",
			member.ErrHalt, e.Release.To, release.Version, e.Release.To)
	case e.Release.To <= e.Release.From:
		return fmt.Errorf("a finalize entry from cluster version %d to %d: it only goes up", e.Release.From, e.Release.To)
	}
	var cv int
	if err := tx.QueryRow(`SELECT cluster_version FROM store_info WHERE id = 1`).Scan(&cv); err != nil {
		return err
	}
	if cv != e.Release.From {
		return fmt.Errorf("a finalize entry from cluster version %d, and the store is at %d", e.Release.From, cv)
	}
	return tx.Exec(`UPDATE store_info SET cluster_version = ? WHERE id = 1`, e.Release.To)
}

// extension checks kr, a revision that extends another, and gives the statements that apply it
// to the chain's tables (extendTable). It extends its kind's newest revision, as the next one:
// the same kind object, name and tenant, and N one higher. get finds a revision, this entry's
// own first.
func (a *applier) extension(tx member.Tx, kr kinds.KindRev, get func(ident.ID) (kinds.KindRev, error)) ([]string, error) {
	prev, err := get(kr.Extends)
	if err != nil {
		return nil, fmt.Errorf("it extends %s: %w", kr.Extends, err)
	}
	if err := nextRevision(prev, kr); err != nil {
		return nil, err
	}
	var later int
	if err := tx.QueryRow(`SELECT count(*) FROM store_kind_revs WHERE kind = ? AND n >= ?`, b(kr.Kind), kr.N).Scan(&later); err != nil {
		return nil, err
	}
	if later > 0 {
		return nil, fmt.Errorf("the kind has a revision %d already", kr.N)
	}
	root, err := rootOf(prev, get)
	if err != nil {
		return nil, err
	}
	return extendTable(root, prev, kr)
}

// writeRow inserts, updates or retires one object, and adds the new revision to its history.
// An update or retirement matches the previous revision: the tripwire. If no row matches, the
// entry fails, the same way on every member. The rows are in the tables of root, the first
// revision of kr's extends chain.
func writeRow(tx member.Tx, kr kinds.KindRev, root ident.ID, r entry.Row, gen, idx int64, changeset []byte) error {
	t, h := table(root), history(root)
	cols := columns(kr)
	switch r.Op {
	case entry.Insert:
		// The identity and the live name are read first, in this transaction, so the verdict
		// comes from the data and not from which index the engine reports.
		var one int
		err := tx.QueryRow(`SELECT 1 FROM store_objects WHERE id = ?`, b(r.ID)).Scan(&one)
		if err == nil {
			return failWith(VerdictIdentity, "identity %s exists", r.ID)
		} else if !errors.Is(err, member.ErrNoRows) {
			return err
		}
		// A decision kind's names are not unique: many decisions share one (createTable).
		if kr.Class != kinds.Decision {
			err = tx.QueryRow(fmt.Sprintf(`SELECT 1 FROM %s WHERE tenant = ? AND name = ? AND state = %d`, t, Live), b(r.Tenant), r.Name).Scan(&one)
			if err == nil {
				return failWith(VerdictName, "the live name %s is taken", r.Name)
			} else if !errors.Is(err, member.ErrNoRows) {
				return err
			}
		}
		if err := insertComplete(kr, r); err != nil {
			return err
		}
		args := []any{b(r.ID), b(r.Tenant), r.Name, int64(r.Rev.Gen), int64(r.Rev.N), b(r.Writer), changeset, idx, int(Live), sourceSQL(r.Source)}
		for _, f := range kr.Fields {
			args = append(args, toSQL(r.Set[f.ID]))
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
		args := []any{int64(r.Rev.Gen), int64(r.Rev.N), b(r.Writer), changeset, idx}
		if r.Source != nil {
			set = append(set, "source = ?")
			args = append(args, sourceSQL(r.Source))
		}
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
		n := nSystem + len(kr.Fields)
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
				return failWith(VerdictPrev, "tripwire: no row %s at revision %s", r.ID, r.Prev)
			}
			return err
		}
		marks := strings.TrimSuffix(strings.Repeat("?, ", n), ", ")
		return tx.Exec(fmt.Sprintf(`INSERT INTO %s (%s) VALUES (%s)`, h, cols, marks), vals...)
	}
	return fmt.Errorf("unknown op %q", r.Op)
}

func b(id ident.ID) []byte { return id[:] }

// hexID is an identity as SQLite's hex() gives it.
func hexID(id ident.ID) string { return strings.ToUpper(hex.EncodeToString(id[:])) }

// sourceSQL is a row's source position as stored: JSON, or NULL.
func sourceSQL(s *entry.Source) any {
	if s == nil {
		return nil
	}
	j, _ := json.Marshal(s)
	return string(j)
}

func nullID(id ident.ID) any {
	if id.IsZero() {
		return nil
	}
	return id[:]
}
