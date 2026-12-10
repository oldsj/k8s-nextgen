package store

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"strings"

	"github.com/oldsj/k8s-nextgen/internal/ident"
	"github.com/oldsj/k8s-nextgen/internal/kinds"
)

// systemTables are created by the bootstrap entry, through the applier. The member creates
// store_meta and store_failed_entries itself. store_info holds what the plan put in store_meta:
// the member's own INSERT into store_meta names its columns by position, so the store keeps its
// facts in a table of its own.
var systemTables = []string{
	`CREATE TABLE store_info (id INTEGER PRIMARY KEY CHECK (id = 1), generation INTEGER NOT NULL,
		bootstrap_index INTEGER NOT NULL, payload_format INTEGER NOT NULL, root BLOB NOT NULL,
		cluster_version INTEGER NOT NULL) STRICT`,
	// One row per applied entry: its commit time and the cluster's running time, both in ms.
	// About 25 bytes an entry. As-of resolves a time to the last entry at or before it.
	`CREATE TABLE store_log (idx INTEGER PRIMARY KEY, time INTEGER NOT NULL, running INTEGER NOT NULL) STRICT`,
	`CREATE TABLE store_kind_revs (id BLOB PRIMARY KEY, kind BLOB NOT NULL, tenant BLOB NOT NULL,
		name TEXT NOT NULL, n INTEGER NOT NULL, def TEXT NOT NULL, log_index INTEGER NOT NULL) STRICT`,
	`CREATE INDEX store_kind_revs_name ON store_kind_revs(tenant, name)`,
	`CREATE INDEX store_kind_revs_kind ON store_kind_revs(kind)`,
	`CREATE TABLE store_objects (id BLOB PRIMARY KEY, kind_rev BLOB NOT NULL) STRICT, WITHOUT ROWID`,
	`CREATE TABLE store_changesets (id BLOB PRIMARY KEY, tenant BLOB NOT NULL, writer BLOB NOT NULL,
		agent BLOB, request_id BLOB, approval BLOB, diff_hash BLOB NOT NULL, changes INTEGER NOT NULL,
		gen INTEGER NOT NULL, log_index INTEGER NOT NULL) STRICT`,
	`CREATE INDEX store_changesets_tenant ON store_changesets(tenant)`,
	`CREATE TABLE store_requests (actor BLOB NOT NULL, id BLOB NOT NULL, content BLOB NOT NULL,
		changeset BLOB, approval BLOB, reply TEXT NOT NULL, gen INTEGER NOT NULL, log_index INTEGER NOT NULL,
		PRIMARY KEY (actor, id)) STRICT, WITHOUT ROWID`,
	`CREATE TABLE store_approvals (id BLOB PRIMARY KEY, tenant BLOB NOT NULL, writer BLOB NOT NULL,
		agent BLOB, for_actor BLOB NOT NULL, input TEXT NOT NULL, diff TEXT NOT NULL, diff_hash BLOB NOT NULL,
		policies TEXT NOT NULL, gen INTEGER NOT NULL, log_index INTEGER NOT NULL) STRICT`,
	`CREATE TABLE store_refs (src BLOB NOT NULL, field INTEGER NOT NULL, pos INTEGER NOT NULL,
		kind BLOB NOT NULL, tenant BLOB NOT NULL, name TEXT NOT NULL, target BLOB, obligation INTEGER NOT NULL,
		PRIMARY KEY (src, field, pos)) STRICT, WITHOUT ROWID`,
	`CREATE INDEX store_refs_target ON store_refs(target) WHERE target IS NOT NULL`,
	`CREATE INDEX store_refs_waiting ON store_refs(tenant, kind, name) WHERE target IS NULL`,
	// One row per decision entry (stage 2): who decided what about which declared object, and
	// why. rows lists the objects it wrote as JSON, for display and the kind filter.
	// trigger, read_at and decl_rev are the decision's cause (plans/controllers.md, slice 2):
	// the trigger as JSON, the log index read at and the declaration's revision as text. Each
	// is NULL for a decision that records none.
	`CREATE TABLE store_decisions (id BLOB PRIMARY KEY, tenant BLOB NOT NULL, target BLOB, controller BLOB NOT NULL,
		request_id BLOB, reason TEXT NOT NULL, rows TEXT NOT NULL, gen INTEGER NOT NULL, log_index INTEGER NOT NULL,
		trigger TEXT, read_at TEXT, decl_rev TEXT) STRICT`,
	`CREATE INDEX store_decisions_index ON store_decisions(gen, log_index)`,
	`CREATE INDEX store_decisions_target ON store_decisions(target, gen, log_index) WHERE target IS NOT NULL`,
	// One controller's decisions about one object, in log order: what the damping rule counts.
	`CREATE INDEX store_decisions_controller ON store_decisions(controller, target, gen, log_index)`,
}

// refHistoryTables are the reference history (plans/stage3.md, decision 9). A reference binds
// to an identity, and a name can be reused, so a past reference's target cannot be found again
// from its name: the applier writes a row here, in the entry's own transaction, whenever a
// reference changes, from the entry's reference sets and resolves. A row with no kind says the
// reference was gone from that index. store_ref_history_from is the index from which the
// history is complete: 0 for a store whose bootstrap made it, or the index before the first
// entry a release with the table applied to an older store, whose references then were copied
// in at that index (refHistory).
var refHistoryTables = []string{
	`CREATE TABLE store_ref_history (src BLOB NOT NULL, field INTEGER NOT NULL, pos INTEGER NOT NULL,
		gen INTEGER NOT NULL, idx INTEGER NOT NULL, kind BLOB, tenant BLOB, name TEXT, target BLOB, obligation INTEGER,
		PRIMARY KEY (src, field, pos, gen, idx)) STRICT, WITHOUT ROWID`,
	`CREATE TABLE store_ref_history_from (id INTEGER PRIMARY KEY CHECK (id = 1), gen INTEGER NOT NULL, idx INTEGER NOT NULL) STRICT`,
}

// SchemaObjectsFor is what one new kind revision adds to the database file: the table and its
// key index, the name index, the history table and its key index, and for a kind with an
// indexed field, that field's index.
func SchemaObjectsFor(kr kinds.KindRev) int {
	for _, f := range kr.Fields {
		if f.Indexed {
			return 6
		}
	}
	return 5
}

func table(kr ident.ID) string    { return "k_" + hex.EncodeToString(kr[:]) }
func history(kr ident.ID) string  { return "h_" + hex.EncodeToString(kr[:]) }
func col(id kinds.FieldID) string { return fmt.Sprintf("f%d", id) }

// systemColumns are the columns of every kind revision's table, in order.
const systemColumns = "id, tenant, name, gen, rev, writer, changeset, log_index, state, source"

// nSystem is the number of system columns.
const nSystem = 10

// columns lists the system columns, then one column per field identity.
func columns(kr kinds.KindRev) string {
	var b strings.Builder
	b.WriteString(systemColumns)
	for _, f := range kr.Fields {
		b.WriteString(", " + col(f.ID))
	}
	return b.String()
}

func colType(t kinds.Type) string {
	switch t.Base {
	case "int", "bool", "quantity":
		return "INTEGER"
	}
	return "TEXT" // string, enum, ref; list and map as canonical JSON (assumed choice 4)
}

// createTable gives the statements that make one kind revision's tables: SchemaObjectsFor's
// count of schema objects.
//
// Assumed choice 6 lives here, in one place: keys lead with the identity, never the tenant.
// New time-ordered identities append at the right edge of the key and history indexes. The
// name index leads with the tenant because it serves lookups by name. The timing channel
// between tenants stays open: a tenant's query time depends on how other tenants' rows
// interleave with its own. To overturn it, lead both keys with the tenant here.
func createTable(kr kinds.KindRev) []string {
	var fields strings.Builder
	for _, f := range kr.Fields {
		fmt.Fprintf(&fields, ", %s %s", col(f.ID), colType(f.Type))
	}
	sys := `tenant BLOB NOT NULL, name TEXT NOT NULL, gen INTEGER NOT NULL, rev INTEGER NOT NULL,
		writer BLOB NOT NULL, changeset BLOB NOT NULL, log_index INTEGER NOT NULL, state INTEGER NOT NULL, source TEXT`
	t, h := table(kr.ID), history(kr.ID)
	out := []string{
		fmt.Sprintf(`CREATE TABLE %s (id BLOB PRIMARY KEY, %s%s) STRICT`, t, sys, fields.String()),
		fmt.Sprintf(`CREATE TABLE %s (id BLOB NOT NULL, %s%s, PRIMARY KEY (id, gen, rev)) STRICT`, h, sys, fields.String()),
	}
	// Every kind's name index covers every row, live or not, so a list of one tenant's objects
	// (View.List) reads that tenant's rows only. A partial index on live rows cannot serve that
	// query, and a walk over every tenant then read the whole table once per tenant: 22 s to
	// start a server with 19,000 tenants.
	switch {
	case kr.Class == kinds.Decision:
		out = append(out, fmt.Sprintf(`CREATE INDEX %s_name ON %s(tenant, name)`, t, t))
	default:
		// Names are unique among live objects (stage 2's assumed choice 10, applied now): every
		// live row's third key is 0, and every other row's is its own identity.
		out = append(out, fmt.Sprintf(`CREATE UNIQUE INDEX %s_name ON %s(tenant, name, (CASE WHEN state = 0 THEN 0 ELSE id END))`, t, t))
	}
	if indexed := indexedField(kr); indexed != 0 {
		out = append(out, indexStmt(kr.Class, t, indexed))
	}
	return out
}

// indexedField is kr's one indexed field, or 0.
func indexedField(kr kinds.KindRev) kinds.FieldID {
	for _, f := range kr.Fields {
		if f.Indexed {
			return f.ID
		}
	}
	return 0
}

// indexStmt makes the index on a kind's indexed field, in the table t. A declared kind's
// indexed field (a route's host) is looked up across every tenant, live rows only: a partial
// index, so it costs nothing for rows that are gone. A decision kind's covers every row.
func indexStmt(class kinds.Class, t string, f kinds.FieldID) string {
	if class == kinds.Decision {
		return fmt.Sprintf(`CREATE INDEX %s_%s ON %s(%s)`, t, col(f), t, col(f))
	}
	return fmt.Sprintf(`CREATE INDEX %s_%s ON %s(%s) WHERE state = 0`, t, col(f), t, col(f))
}

// extendTable gives the statements that apply kr, a revision that extends prev, to the tables
// of root, the first revision of the chain (plans/stage3.md, decision 2): one column per new
// field, on the kind's table and its history table, with the field's default as a constant,
// and the index created or dropped. No row is rewritten: SQLite's ADD COLUMN changes no row on
// disk, and a row from before reads the default. They are generated here from the revision
// alone; the entry carries no SQL.
//
// It refuses what an extension cannot be: a field of prev missing or in another column type,
// a new field that is required (rows before it would have no value), or another class. The
// release compiler refuses all of these first; this keeps a bad entry from changing a table.
func extendTable(root ident.ID, prev, kr kinds.KindRev) ([]string, error) {
	if kr.Class != prev.Class {
		return nil, fmt.Errorf("an extending revision keeps the class %s, got %s", prev.Class, kr.Class)
	}
	t, h := table(root), history(root)
	for _, f := range prev.Fields {
		nf, ok := kr.Field(f.ID)
		if !ok {
			return nil, fmt.Errorf("field %d (%s) is missing: an extending revision keeps every field", f.ID, f.Name)
		}
		if colType(nf.Type) != colType(f.Type) {
			return nil, fmt.Errorf("field %d (%s) changes its column from %s to %s", f.ID, f.Name, colType(f.Type), colType(nf.Type))
		}
	}
	var out []string
	for _, f := range kr.Fields {
		if _, ok := prev.Field(f.ID); ok {
			continue
		}
		if f.Required {
			return nil, fmt.Errorf("the new field %d (%s) is required: the rows before it would have no value", f.ID, f.Name)
		}
		def, err := sqlDefault(f)
		if err != nil {
			return nil, err
		}
		for _, tb := range []string{t, h} {
			out = append(out, fmt.Sprintf(`ALTER TABLE %s ADD COLUMN %s %s%s`, tb, col(f.ID), colType(f.Type), def))
		}
	}
	if pi, ki := indexedField(prev), indexedField(kr); pi != ki {
		if pi != 0 {
			out = append(out, fmt.Sprintf(`DROP INDEX %s_%s`, t, col(pi)))
		}
		if ki != 0 {
			out = append(out, indexStmt(kr.Class, t, ki))
		}
	}
	return out, nil
}

// sqlDefault is a new column's DEFAULT clause: the field's default as the constant toSQL
// stores for it, so a row from before reads exactly what an insert without the field would
// have written. No default gives NULL, which reads as absent.
func sqlDefault(f kinds.Field) (string, error) {
	if f.Default == nil {
		return "", nil
	}
	switch x := toSQL(*f.Default).(type) {
	case nil:
		return "", nil
	case int64:
		return fmt.Sprintf(" DEFAULT %d", x), nil
	case string:
		if strings.ContainsRune(x, 0) {
			return "", fmt.Errorf("field %d (%s): its default holds a NUL, which a constant cannot", f.ID, f.Name)
		}
		return " DEFAULT '" + strings.ReplaceAll(x, "'", "''") + "'", nil
	default:
		return "", fmt.Errorf("field %d (%s): a default of %T", f.ID, f.Name, x)
	}
}

// SchemaObjectsDelta is what a kind revision adds to the database file: SchemaObjectsFor's
// count for a revision with tables of its own; for one that extends prev, one for an index
// created and minus one for an index dropped. A column is not a schema object.
func SchemaObjectsDelta(prev *kinds.KindRev, kr kinds.KindRev) int {
	if prev == nil {
		return SchemaObjectsFor(kr)
	}
	pi, ki := indexedField(*prev), indexedField(kr)
	n := 0
	if pi != ki && pi != 0 {
		n--
	}
	if pi != ki && ki != 0 {
		n++
	}
	return n
}

// toSQL gives a value's column value: NULL for absent.
func toSQL(v kinds.Value) any {
	switch {
	case v.Int != nil:
		return *v.Int
	case v.Str != nil:
		return *v.Str
	case v.JSON != nil:
		return string(v.JSON)
	}
	return nil
}

// fromSQL reads a column value back as the field's value.
func fromSQL(f kinds.Field, x any) (kinds.Value, error) {
	if x == nil {
		return kinds.AbsentValue(), nil
	}
	switch f.Type.Base {
	case "int", "bool", "quantity":
		n, ok := x.(int64)
		if !ok {
			return kinds.Value{}, fmt.Errorf("field %d: %T in an INTEGER column", f.ID, x)
		}
		return kinds.IntValue(n), nil
	}
	var s string
	switch y := x.(type) {
	case string:
		s = y
	case []byte:
		s = string(y)
	default:
		return kinds.Value{}, fmt.Errorf("field %d: %T in a TEXT column", f.ID, x)
	}
	if f.Type.Base == "list" || f.Type.Base == "map" {
		return kinds.JSONValue([]byte(s)), nil
	}
	return kinds.StrValue(s), nil
}

func jsonText(v any) (string, error) {
	j, err := json.Marshal(v)
	return string(j), err
}
