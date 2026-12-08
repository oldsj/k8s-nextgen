// Package query runs read-only SQL over the logical schema (ADR 0012): each kind
// is a table, as of a log index, built from history in the shape each row was
// written in (ADR 0002). Throwaway spike code.
//
// The SQL surface: one SELECT (or WITH ... SELECT) statement in SQLite's dialect,
// over these tables only:
//
//	<kind>             one per kind visible at the read point, columns from that
//	                   kind revision: id, tenant, name, rev, writer, changeset,
//	                   log_index, kind_rev, [belongs_to], then the kind's fields
//	<kind>_history     with --from: every revision written in the span, columns
//	                   from every kind revision in the span (a column the row's
//	                   kind revision lacks is absent, not filled in); also op, actor,
//	                   cause, at, input_kind_rev (the shape the source wrote in)
//	reference          from_id, from_kind, from_tenant, from_name, path, to_kind,
//	                   to_name, to_id (NULL while unresolved)
//	changeset          id, tenant, actor, request_id, log_index, at
//	kind               name, revision, class, fields (JSON), log_index
//	observation        current reads only: what nodes report now
//
// Lists, records and copied facts are JSON text (json_extract, json_each work).
// The physical tables are not reachable: the logical tables are copied into a
// private in-memory database for each query, which is opened query-only.
package query

import (
	"context"
	"database/sql"
	"encoding/json"
	"fmt"
	"sort"
	"strings"
	"time"

	"tracerbullet/internal/model"
	"tracerbullet/internal/store"
)

type Request struct {
	SQL  string `json:"sql"`
	AsOf uint64 `json:"as_of,omitempty"` // log index
	At   string `json:"at,omitempty"`    // RFC 3339 time, resolved to the last log index at or before it
	From uint64 `json:"from,omitempty"`  // start of a span; the read point is its end
}

type ObsRow struct {
	InstanceID string
	Generation int
	State      string
	Node       string
	Session    string
	Seq        int64
	AgeS       float64
	Counts     bool
}

type Table struct {
	Name    string   `json:"name"`
	Schema  string   `json:"schema"`
	Columns []string `json:"columns"`
	Rows    int      `json:"rows"`
}

type Result struct {
	ReadIndex uint64   `json:"read_index"` // the newest index in the store
	AsOf      uint64   `json:"as_of"`
	AsOfTime  string   `json:"as_of_time"`
	From      uint64   `json:"from,omitempty"`
	Schema    []Table  `json:"schema"`
	Coverage  []string `json:"coverage"`
	Columns   []string `json:"columns"`
	Rows      [][]any  `json:"rows"`
	Truncated bool     `json:"truncated"`
	Absent    int      `json:"absent_cells"`
}

const maxRows = 500

type kindRev struct {
	name     string
	rev      int
	logIndex uint64
	ks       model.KindSchema
}

func checkSQL(q string) (string, error) {
	q = strings.TrimSpace(q)
	q = strings.TrimRight(q, "; \n\t")
	if strings.Contains(q, ";") {
		return "", fmt.Errorf("one statement only")
	}
	first := strings.ToLower(strings.Fields(q + " x")[0])
	if first != "select" && first != "with" {
		return "", fmt.Errorf("read-only: a query is one SELECT or WITH ... SELECT statement")
	}
	return q, nil
}

func visible(tenant, rowTenant string) bool {
	return tenant == model.SystemTenant || rowTenant == tenant || strings.HasPrefix(rowTenant, tenant+"/")
}

// Run answers one query for a tenant.
func Run(ctx context.Context, s *store.Store, tenant string, req Request, obs func() []ObsRow) (*Result, error) {
	q, err := checkSQL(req.SQL)
	if err != nil {
		return nil, err
	}
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	tx, err := s.DB.BeginTx(ctx, nil) // one snapshot for every read below
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	res := &Result{Rows: [][]any{}}
	var cur string
	tx.QueryRow(`SELECT value FROM meta WHERE key='applied_index'`).Scan(&cur)
	fmt.Sscan(cur, &res.ReadIndex)
	R := res.ReadIndex
	if req.At != "" {
		t, err := time.Parse(time.RFC3339Nano, req.At)
		if err != nil {
			return nil, fmt.Errorf("--at: %w", err)
		}
		var idx sql.NullInt64
		tx.QueryRow(`SELECT max(idx) FROM log WHERE at <= ?`, t.UTC().Format(store.TimeFormat)).Scan(&idx)
		if !idx.Valid {
			return nil, fmt.Errorf("nothing was written at or before %s", req.At)
		}
		R = uint64(idx.Int64)
	} else if req.AsOf > 0 && req.AsOf < R {
		R = req.AsOf
	}
	res.AsOf = R
	tx.QueryRow(`SELECT coalesce(at,'') FROM log WHERE idx<=? ORDER BY idx DESC LIMIT 1`, R).Scan(&res.AsOfTime)
	if req.From > 0 {
		if req.From > R {
			return nil, fmt.Errorf("the span starts after it ends (%d > %d)", req.From, R)
		}
		res.From = req.From
	}

	// Every revision of every kind, from history.
	all := map[string][]kindRev{}
	rows, err := tx.Query(`SELECT name, revision, fields, log_index FROM history WHERE kind='kind' AND op!='retire' ORDER BY name, revision`)
	if err != nil {
		return nil, err
	}
	for rows.Next() {
		var k kindRev
		var f string
		rows.Scan(&k.name, &k.rev, &f, &k.logIndex)
		json.Unmarshal([]byte(f), &k.ks)
		all[k.name] = append(all[k.name], k)
	}
	rows.Close()
	at := func(name string, idx uint64) *kindRev {
		var best *kindRev
		for i := range all[name] {
			if all[name][i].logIndex <= idx {
				best = &all[name][i]
			}
		}
		return best
	}
	var names []string
	for n := range all {
		if at(n, R) != nil {
			names = append(names, n)
		}
	}
	sort.Strings(names)

	mem, err := sql.Open("sqlite", ":memory:")
	if err != nil {
		return nil, err
	}
	defer mem.Close()
	mem.SetMaxOpenConns(1) // one connection, so one in-memory database
	conn, err := mem.Conn(ctx)
	if err != nil {
		return nil, err
	}
	defer conn.Close()

	type objKey struct{ tenant, kind, name string }
	ids := map[objKey]string{}
	type refRow struct{ fromID, fromKind, fromTenant, fromName, path, toKind, toName string }
	var refs []refRow
	absentCols := map[string]map[string]map[int]bool{} // table -> column -> kind revisions lacking it

	// One table per kind, as of R, in the shape of the kind revision current at R.
	for _, n := range names {
		if n == "kind" {
			continue
		}
		kr := at(n, R)
		cols := []string{"id", "tenant", "name", "rev", "writer", "changeset", "log_index", "kind_rev"}
		types := []string{"TEXT", "TEXT", "TEXT", "INTEGER", "TEXT", "TEXT", "INTEGER", "INTEGER"}
		if kr.ks.Class == "decision" {
			cols, types = append(cols, "belongs_to"), append(types, "TEXT")
		}
		for _, f := range kr.ks.Fields {
			cols, types = append(cols, colName(n, f.Name)), append(types, sqlType(f.Type))
		}
		if err := createTable(ctx, conn, n, cols, types); err != nil {
			return nil, err
		}
		hr, err := tx.Query(`SELECT h.id, h.tenant, h.name, h.revision, h.writer, coalesce(h.changeset,''), h.log_index, h.kind_rev, coalesce(h.belongs_to,''), h.fields
			FROM history h JOIN (SELECT id, max(revision) r FROM history WHERE kind=? AND log_index<=? GROUP BY id) m ON m.id=h.id AND m.r=h.revision
			WHERE h.op!='retire' ORDER BY h.log_index, h.id`, n, R)
		if err != nil {
			return nil, err
		}
		cnt := 0
		var batch [][]any
		for hr.Next() {
			var id, ten, name, writer, cs, bt, f string
			var rev, krev int
			var li int64
			hr.Scan(&id, &ten, &name, &rev, &writer, &cs, &li, &krev, &bt, &f)
			if !visible(tenant, ten) {
				continue
			}
			var fields map[string]json.RawMessage
			json.Unmarshal([]byte(f), &fields)
			vals := []any{id, ten, name, rev, writer, cs, li, krev}
			if kr.ks.Class == "decision" {
				vals = append(vals, nullable(bt))
			}
			for _, fs := range kr.ks.Fields {
				raw, ok := fields[fs.Name]
				if !ok && fs.Default != nil {
					raw, ok = fs.Default, true // a compatible field reads as its default
				}
				vals = append(vals, colValue(fs.Type, raw, ok))
				if ok && strings.HasPrefix(fs.Type, "list<ref:") {
					var targets []string
					json.Unmarshal(raw, &targets)
					tk := strings.TrimSuffix(strings.TrimPrefix(fs.Type, "list<ref:"), ">")
					for i, t := range targets {
						refs = append(refs, refRow{id, n, ten, name, fmt.Sprintf("%s[%d]", fs.Name, i), tk, t})
					}
				}
			}
			ids[objKey{ten, n, name}] = id
			batch = append(batch, vals)
			cnt++
		}
		hr.Close()
		if err := insert(ctx, conn, n, cols, batch); err != nil {
			return nil, err
		}
		res.Schema = append(res.Schema, Table{Name: n, Columns: cols, Rows: cnt,
			Schema: fmt.Sprintf("kind %s revision %d (since log %d)", n, kr.rev, kr.logIndex)})

		// The span: every revision written between From and R, each in its own shape.
		if res.From > 0 {
			var revs []kindRev
			if k0 := at(n, res.From); k0 != nil {
				revs = append(revs, *k0)
			}
			for _, k := range all[n] {
				if k.logIndex > res.From && k.logIndex <= R {
					revs = append(revs, k)
				}
			}
			var union []string
			have := map[int]map[string]bool{}
			ftype := map[string]string{}
			for _, k := range revs {
				have[k.rev] = map[string]bool{}
				for _, f := range k.ks.Fields {
					have[k.rev][f.Name] = true
					if _, ok := ftype[f.Name]; !ok {
						union = append(union, f.Name)
						ftype[f.Name] = f.Type
					}
				}
			}
			hn := n + "_history"
			hcols := []string{"id", "tenant", "name", "rev", "op", "writer", "actor", "cause", "changeset", "log_index", "at", "kind_rev", "input_kind_rev"}
			htypes := []string{"TEXT", "TEXT", "TEXT", "INTEGER", "TEXT", "TEXT", "TEXT", "TEXT", "TEXT", "INTEGER", "TEXT", "INTEGER", "INTEGER"}
			for _, u := range union {
				hcols, htypes = append(hcols, colName(n, u)), append(htypes, sqlType(ftype[u]))
			}
			if err := createTable(ctx, conn, hn, hcols, htypes); err != nil {
				return nil, err
			}
			absentCols[hn] = map[string]map[int]bool{}
			var notes []string
			for _, u := range union {
				var lack []string
				for _, k := range revs {
					if !have[k.rev][u] {
						if absentCols[hn][colName(n, u)] == nil {
							absentCols[hn][colName(n, u)] = map[int]bool{}
						}
						absentCols[hn][colName(n, u)][k.rev] = true
						lack = append(lack, fmt.Sprint(k.rev))
					}
				}
				if len(lack) > 0 {
					notes = append(notes, fmt.Sprintf("%s absent under revision %s", u, strings.Join(lack, ",")))
				}
			}
			var rv []string
			for _, k := range revs {
				rv = append(rv, fmt.Sprintf("%d (from log %d)", k.rev, k.logIndex))
			}
			hr, err := tx.Query(`SELECT id, tenant, name, revision, op, writer, coalesce(actor,''), coalesce(cause,''), coalesce(changeset,''), log_index, coalesce(at,''), kind_rev, input_kind_rev, fields
				FROM history WHERE kind=? AND log_index>=? AND log_index<=? ORDER BY log_index, id`, n, res.From, R)
			if err != nil {
				return nil, err
			}
			var hb [][]any
			for hr.Next() {
				var id, ten, name, op, writer, actor, cause, cs, atS, f string
				var rev, krev, ikrev int
				var li int64
				hr.Scan(&id, &ten, &name, &rev, &op, &writer, &actor, &cause, &cs, &li, &atS, &krev, &ikrev, &f)
				if !visible(tenant, ten) {
					continue
				}
				var fields map[string]json.RawMessage
				json.Unmarshal([]byte(f), &fields)
				vals := []any{id, ten, name, rev, op, writer, actor, cause, cs, li, atS, krev, ikrev}
				for _, u := range union {
					raw, ok := fields[u]
					vals = append(vals, colValue(ftype[u], raw, ok))
				}
				hb = append(hb, vals)
			}
			hr.Close()
			if err := insert(ctx, conn, hn, hcols, hb); err != nil {
				return nil, err
			}
			sch := "kind " + n + " revisions " + strings.Join(rv, ", ") + ": the union of their columns"
			if len(notes) > 0 {
				sch += "; " + strings.Join(notes, "; ")
			}
			res.Schema = append(res.Schema, Table{Name: hn, Columns: hcols, Rows: len(hb), Schema: sch})
		}
	}

	// kind
	{
		cols := []string{"name", "revision", "class", "fields", "log_index"}
		var b [][]any
		for _, n := range names {
			k := at(n, R)
			f, _ := json.Marshal(k.ks.Fields)
			b = append(b, []any{n, k.rev, k.ks.Class, string(f), int64(k.logIndex)})
		}
		createTable(ctx, conn, "kind", cols, []string{"TEXT", "INTEGER", "TEXT", "TEXT", "INTEGER"})
		insert(ctx, conn, "kind", cols, b)
		res.Schema = append(res.Schema, Table{Name: "kind", Columns: cols, Rows: len(b), Schema: "kinds as of the read point"})
	}
	// reference: a reference is a join (ADR 0012); resolved by name in the referrer's tenant as of R.
	{
		cols := []string{"from_id", "from_kind", "from_tenant", "from_name", "path", "to_kind", "to_name", "to_id"}
		var b [][]any
		for _, r := range refs {
			b = append(b, []any{r.fromID, r.fromKind, r.fromTenant, r.fromName, r.path, r.toKind, r.toName, nullable(ids[objKey{r.fromTenant, r.toKind, r.toName}])})
		}
		createTable(ctx, conn, "reference", cols, []string{"TEXT", "TEXT", "TEXT", "TEXT", "TEXT", "TEXT", "TEXT", "TEXT"})
		insert(ctx, conn, "reference", cols, b)
		res.Schema = append(res.Schema, Table{Name: "reference", Columns: cols, Rows: len(b), Schema: "derived from every list<ref:...> field as of the read point"})
	}
	// changeset
	{
		cols := []string{"id", "tenant", "actor", "request_id", "log_index", "at"}
		cr, err := tx.Query(`SELECT c.id, c.tenant, c.actor, coalesce(c.request_id,''), c.log_index, coalesce(l.at,'') FROM changesets c LEFT JOIN log l ON l.idx=c.log_index
			WHERE c.log_index<=? ORDER BY c.log_index`, R)
		if err != nil {
			return nil, err
		}
		var b [][]any
		for cr.Next() {
			var id, ten, actor, rid, atS string
			var li int64
			cr.Scan(&id, &ten, &actor, &rid, &li, &atS)
			if visible(tenant, ten) || ten == model.SystemTenant {
				b = append(b, []any{id, ten, actor, rid, li, atS})
			}
		}
		cr.Close()
		createTable(ctx, conn, "changeset", cols, []string{"TEXT", "TEXT", "TEXT", "TEXT", "INTEGER", "TEXT"})
		insert(ctx, conn, "changeset", cols, b)
		res.Schema = append(res.Schema, Table{Name: "changeset", Columns: cols, Rows: len(b), Schema: "changesets committed at or before the read point"})
	}
	// observation: only now. Observations are not kept (ADR 0028), so the past has none.
	current := R == res.ReadIndex && res.From == 0 && req.At == ""
	if current && obs != nil {
		cols := []string{"instance_id", "generation", "state", "node", "session", "seq", "age_s", "counts"}
		var b [][]any
		for _, o := range obs() {
			b = append(b, []any{o.InstanceID, o.Generation, o.State, o.Node, o.Session, o.Seq, o.AgeS, o.Counts})
		}
		createTable(ctx, conn, "observation", cols, []string{"TEXT", "INTEGER", "TEXT", "TEXT", "TEXT", "INTEGER", "REAL", "INTEGER"})
		insert(ctx, conn, "observation", cols, b)
		res.Schema = append(res.Schema, Table{Name: "observation", Columns: cols, Rows: len(b), Schema: "what nodes report now (not kept)"})
		res.Coverage = append(res.Coverage, "observations: current only, from memory")
	} else {
		res.Coverage = append(res.Coverage, "observations: none; they are not kept, so there is no table \"observation\" before now. "+
			"What ran is known only from decisions (instance desired running) and the evidence copied into outcomes")
	}
	res.Coverage = append(res.Coverage,
		"declared objects and decisions: complete from log index 1 (nothing has expired in this prototype)",
		fmt.Sprintf("rows: tenant %s and its subtree, by the asking actor's rights now", tenant))

	// The user's query, on a connection that cannot write.
	if _, err := conn.ExecContext(ctx, `PRAGMA query_only=1`); err != nil {
		return nil, err
	}
	qr, err := conn.QueryContext(ctx, q)
	if err != nil {
		return res, fmt.Errorf("query: %w", err)
	}
	defer qr.Close()
	res.Columns, _ = qr.Columns()
	krCol := -1
	for i, c := range res.Columns {
		if c == "kind_rev" {
			krCol = i
		}
	}
	for qr.Next() {
		if len(res.Rows) >= maxRows {
			res.Truncated = true
			break
		}
		v := make([]any, len(res.Columns))
		p := make([]any, len(v))
		for i := range v {
			p[i] = &v[i]
		}
		if err := qr.Scan(p...); err != nil {
			return nil, err
		}
		for i, x := range v {
			if b, ok := x.([]byte); ok {
				v[i] = string(b)
			}
		}
		// A column the row's kind revision does not have is reported as absent.
		if krCol >= 0 {
			if kr, ok := v[krCol].(int64); ok {
				for i, c := range res.Columns {
					if v[i] != nil {
						continue
					}
					for _, tbl := range absentCols {
						if tbl[c][int(kr)] {
							v[i] = map[string]bool{"absent": true}
							res.Absent++
							break
						}
					}
				}
			}
		}
		res.Rows = append(res.Rows, v)
	}
	if err := qr.Err(); err != nil {
		return nil, err
	}
	return res, nil
}

func sqlType(t string) string {
	switch t {
	case "int":
		return "INTEGER"
	case "number":
		return "REAL"
	}
	return "TEXT"
}

func colValue(t string, raw json.RawMessage, present bool) any {
	if !present || string(raw) == "null" {
		return nil
	}
	switch t {
	case "int":
		var n int64
		if json.Unmarshal(raw, &n) == nil {
			return n
		}
	case "string", "enum":
		var s string
		if json.Unmarshal(raw, &s) == nil {
			return s
		}
	}
	return string(raw) // lists, records, facts: JSON text
}

func nullable(s string) any {
	if s == "" {
		return nil
	}
	return s
}

func quote(id string) string { return `"` + strings.ReplaceAll(id, `"`, `""`) + `"` }

func createTable(ctx context.Context, c *sql.Conn, name string, cols, types []string) error {
	var defs []string
	for i := range cols {
		defs = append(defs, quote(cols[i])+" "+types[i])
	}
	_, err := c.ExecContext(ctx, "CREATE TABLE "+quote(name)+"("+strings.Join(defs, ", ")+")")
	return err
}

func insert(ctx context.Context, c *sql.Conn, name string, cols []string, rows [][]any) error {
	if len(rows) == 0 {
		return nil
	}
	ph := strings.TrimSuffix(strings.Repeat("?,", len(cols)), ",")
	var qc []string
	for _, x := range cols {
		qc = append(qc, quote(x))
	}
	st, err := c.PrepareContext(ctx, "INSERT INTO "+quote(name)+"("+strings.Join(qc, ",")+") VALUES("+ph+")")
	if err != nil {
		return err
	}
	defer st.Close()
	for _, r := range rows {
		if _, err := st.ExecContext(ctx, r...); err != nil {
			return err
		}
	}
	return nil
}

// systemCols are the columns every logical table has; a kind field with the same
// name is exposed as <kind>_<field> (only built-in decision kinds can collide).
var systemCols = map[string]bool{"id": true, "tenant": true, "name": true, "rev": true, "op": true, "writer": true, "actor": true,
	"cause": true, "changeset": true, "log_index": true, "at": true, "kind_rev": true, "belongs_to": true}

func colName(kind, field string) string {
	if systemCols[field] {
		return kind + "_" + field
	}
	return field
}
