package main

// Construction V: generated TEMP views on a dedicated query connection, and
// SQLite's authorizer. The tenant's SQL goes to SQLite unchanged, after three
// rejection-only checks (NUL byte, EXPLAIN, more than one statement).

import (
	"context"
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"fmt"
	"reflect"
	"regexp"
	"strings"
	"sync"
	"unsafe"

	"modernc.org/libc"
	"modernc.org/sqlite"
	sqlite3 "modernc.org/sqlite/lib"
)

// Limits from sqlite.org's "Defense against the dark arts", high-security
// column, applied after the server's own DDL.
var queryLimits = []struct {
	id, v int
	name  string
}{
	{sqlite3.SQLITE_LIMIT_LENGTH, 0, "LENGTH"}, // set from lengthLimit
	{sqlite3.SQLITE_LIMIT_SQL_LENGTH, 100000, "SQL_LENGTH"},
	{sqlite3.SQLITE_LIMIT_COLUMN, 100, "COLUMN"},
	{sqlite3.SQLITE_LIMIT_EXPR_DEPTH, exprDepth, "EXPR_DEPTH"},
	{sqlite3.SQLITE_LIMIT_PARSER_DEPTH, 100, "PARSER_DEPTH"},
	{sqlite3.SQLITE_LIMIT_COMPOUND_SELECT, 3, "COMPOUND_SELECT"},
	{sqlite3.SQLITE_LIMIT_VDBE_OP, 25000, "VDBE_OP"},
	{sqlite3.SQLITE_LIMIT_FUNCTION_ARG, 8, "FUNCTION_ARG"},
	{sqlite3.SQLITE_LIMIT_ATTACHED, 0, "ATTACHED"},
	{sqlite3.SQLITE_LIMIT_LIKE_PATTERN_LENGTH, 50, "LIKE_PATTERN_LENGTH"},
	{sqlite3.SQLITE_LIMIT_VARIABLE_NUMBER, 100, "VARIABLE_NUMBER"},
	{sqlite3.SQLITE_LIMIT_TRIGGER_DEPTH, 10, "TRIGGER_DEPTH"},
}

var exprDepth = 16

// legacy=true restores the construction as the red teams attacked it (old
// views, old function list, LENGTH 1,000,000, detailed errors). QS_LEGACY=1.
var legacy = false

// viewSet picks the views: "legacy" (first construction), "fix1" (first fix
// round: tenant seeks, ref_owner), "fix2" (second fix round, the default).
// QS_VIEWS; QS_LEGACY=1 implies legacy.
var viewSet = "fix2"

// dbImmutable: the worker reads a read copy that nothing writes (B7), so
// SQLite takes no locks on it.
var dbImmutable = false

func immutableParam() string {
	if dbImmutable {
		return "&immutable=1"
	}
	return ""
}

// lengthLimit caps every string and blob. With only linear functions left,
// one call costs at most a few times this many byte operations.
var lengthLimit = 100000

var baseTables = map[string]bool{"objects": true, "kinds": true, "refs": true, "offers": true, "grants": true, "tenants": true, "ref_owner": true}

// Functions a tenant's SQL may call, in every mode (fix round): only those
// whose cost is linear in their input, which LENGTH caps. Removed from the
// first list: instr, replace, trim, ltrim, rtrim (cost is the product of
// two lengths, and SQLite never checks the interrupt inside one call), glob
// (character classes), printf and format (build large strings from tiny
// input).
var vFunctions = map[string]bool{
	"count": true, "min": true, "max": true, "sum": true, "avg": true, "total": true,
	"coalesce": true, "ifnull": true, "nullif": true, "iif": true, "lower": true, "upper": true,
	"length": true, "abs": true, "round": true, "substr": true, "substring": true,
	"like": true, "typeof": true, "date": true, "time": true, "datetime": true, "julianday": true,
	"strftime": true, "unixepoch": true, "group_concat": true,
}

// The first list, kept for QS_LEGACY=1.
var vFunctionsLegacy = map[string]bool{
	"count": true, "min": true, "max": true, "sum": true, "avg": true, "total": true,
	"coalesce": true, "ifnull": true, "nullif": true, "lower": true, "upper": true,
	"length": true, "abs": true, "round": true, "substr": true, "substring": true, "instr": true,
	"trim": true, "ltrim": true, "rtrim": true, "replace": true, "like": true, "glob": true,
	"typeof": true, "date": true, "time": true, "datetime": true, "julianday": true,
	"strftime": true, "unixepoch": true, "group_concat": true, "printf": true, "format": true,
	"iif": true,
}

// Functions only the server's inner views may call.
var innerFunctions = map[string]bool{"json_extract": true}

type authCall struct {
	Action                 sqlite.AuthorizerActionCode
	A, B, DB, View, Result string
}

// vconn is one query connection with its views.
type vconn struct {
	db      *sql.DB
	c       *sql.Conn
	prefix  string // qs_<128-bit hex>_
	inner   map[string]bool
	logical map[string]bool
	built   string // scope key of the views now present
	mode    string // "v" (authorizer on) or "g" (allow-all)
	log     []authCall
	logOn   bool
	tls     *libc.TLS
	handle  uintptr
	limits  bool
	userSQL string
	gen     uint64
	running bool
	mu      sync.Mutex
}

var heapOnce sync.Once

// setupHeap turns on memory accounting (off in modernc's build) and sets the
// process-wide hard heap limit. Must run before the first open.
func setupHeap(limit int64) {
	heapOnce.Do(func() {
		tls := libc.NewTLS()
		va := libc.Xmalloc(tls, 8)
		sqlite3.Xsqlite3_config(tls, sqlite3.SQLITE_CONFIG_MEMSTATUS, libc.VaList(va, int32(1)))
		libc.Xfree(tls, va)
		if limit > 0 {
			sqlite3.Xsqlite3_hard_heap_limit64(tls, limit)
		}
		tls.Close()
	})
}

func openV(path string) (*vconn, error) {
	db, err := sql.Open("sqlite", "file:"+path+"?mode=ro&_defensive=1&_dqs=0"+immutableParam())
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(1)
	c, err := db.Conn(context.Background())
	if err != nil {
		return nil, err
	}
	var r [16]byte
	rand.Read(r[:])
	v := &vconn{db: db, c: c, prefix: "qs_" + hex.EncodeToString(r[:]) + "_", mode: "v"}
	for _, p := range []string{"trusted_schema=OFF", "temp_store=MEMORY", "cache_size=-2000"} {
		if _, err := c.ExecContext(context.Background(), "PRAGMA "+p); err != nil {
			return nil, err
		}
	}
	err = c.Raw(func(dc any) error {
		// The unexported sqlite3* handle, for our own interrupt watchdog: the
		// driver's deadline covers only the first step of a query.
		rv := reflect.ValueOf(dc).Elem()
		v.handle = uintptr(rv.FieldByName("db").Uint())
		v.tls = (*libc.TLS)(unsafe.Pointer(rv.FieldByName("tls").Pointer()))
		return nil
	})
	return v, err
}

func (v *vconn) close() { v.c.Close(); v.db.Close() }

func q(s string) string  { return "'" + strings.ReplaceAll(s, "'", "''") + "'" }
func qi(s string) string { return `"` + strings.ReplaceAll(s, `"`, `""`) + `"` }

// visibility predicate over objects alias o, with the server's literals inlined.
func visPred(s *scope, alias string) string {
	var ts []string
	for _, t := range s.Readable {
		ts = append(ts, q(t))
	}
	p := fmt.Sprintf("%s.tenant IN (%s)", alias, strings.Join(ts, ","))
	if len(s.Offered) > 0 {
		var ids []string
		for _, id := range s.Offered {
			ids = append(ids, fmt.Sprint(id))
		}
		p = fmt.Sprintf("(%s OR %s.id IN (%s))", p, alias, strings.Join(ids, ","))
	}
	return p
}

func validAt(alias, t string) string {
	return fmt.Sprintf("%s.valid_from <= %s AND %s.valid_to > %s", alias, q(t), alias, q(t))
}

// viewDDL returns the statements that create the views for a scope.
func (v *vconn) viewDDL(s *scope, guarded bool) []string {
	switch {
	case legacy || viewSet == "legacy":
	case viewSet == "fix1":
		return v.viewDDLSeek(s, guarded)
	default:
		return v.viewDDLTenant(s, guarded)
	}
	var out []string
	guard := func(pred, expr, name string) string {
		if !guarded {
			return expr + " AS " + qi(name)
		}
		return fmt.Sprintf("CASE WHEN %s THEN %s END AS %s", pred, expr, qi(name))
	}
	add := func(logical, innerSQL string, cols []string) {
		inner := v.prefix + logical
		out = append(out, fmt.Sprintf("CREATE TEMP VIEW %s AS %s", qi(inner), innerSQL))
		var qc []string
		for _, c := range cols {
			qc = append(qc, qi(c))
		}
		out = append(out, fmt.Sprintf("CREATE TEMP VIEW %s AS SELECT %s FROM %s", qi(logical), strings.Join(qc, ", "), qi(inner)))
	}
	tables := s.tables()
	for _, k := range s.Kinds {
		name := strings.ToLower(k.Name)
		if name == "kind" || name == "reference" {
			continue
		}
		vis := visPred(s, "o")
		// An offered object's tenant is not readable: show NULL, not its path.
		own := visPred(&scope{Readable: s.Readable}, "o")
		sel := []string{guard(vis, "o.id", "id"), guard(own, "o.tenant", "tenant"), guard(vis, "o.name", "name")}
		for _, c := range k.Columns {
			sel = append(sel, guard(vis, fmt.Sprintf("json_extract(o.fields_json, %s)", q(`$."`+c+`"`)), c))
		}
		add(name, fmt.Sprintf("SELECT %s FROM main.objects AS o WHERE o.kind_id = %d AND o.kind_rev = %d AND %s AND %s",
			strings.Join(sel, ", "), k.ID, k.Revision, validAt("o", s.AsOf), vis), tables[name])
	}
	// kind: the kinds visible at the context, as of the time.
	var kp []string
	for _, k := range s.Kinds {
		kp = append(kp, fmt.Sprintf("(k.kind_id = %d AND k.revision = %d)", k.ID, k.Revision))
	}
	kvis := "(" + strings.Join(kp, " OR ") + ")"
	if len(kp) == 0 {
		kvis = "0"
	}
	add("kind", fmt.Sprintf("SELECT %s, %s, %s, %s FROM main.kinds AS k WHERE %s",
		guard(kvis, "k.name", "name"), guard(kvis, "k.owner_tenant", "owner"), guard(kvis, "k.revision", "revision"),
		guard(kvis, "k.columns_json", "columns"), kvis), tables["kind"])
	// reference: rows whose referrer the actor may read, as of the time.
	rvis := visPred(s, "o")
	add("reference", fmt.Sprintf("SELECT %s, %s, %s FROM main.refs AS r JOIN main.objects AS o ON o.id = r.from_id AND %s WHERE %s AND %s",
		guard(rvis, "r.from_id", "from_id"), guard(rvis, "r.field", "field"), guard(rvis, "r.to_id", "to_id"),
		validAt("o", s.AsOf), validAt("r", s.AsOf), rvis), tables["reference"])
	return out
}

func inList(xs []string) string {
	var q2 []string
	for _, x := range xs {
		q2 = append(q2, q(x))
	}
	return "(" + strings.Join(q2, ",") + ")"
}

func idList(xs []int64) string {
	var q2 []string
	for _, x := range xs {
		q2 = append(q2, fmt.Sprint(x))
	}
	return "(" + strings.Join(q2, ",") + ")"
}

// viewDDLSeek (fix round, F2 and F3): every view reaches its rows by an
// index seek on the readable tenants (INDEXED BY, so the plan does not
// depend on statistics), and offered objects by a seek on their ids, so a
// query never visits another tenant's rows. reference keeps a row only if
// both its referrer and its target are visible.
func (v *vconn) viewDDLSeek(s *scope, guarded bool) []string {
	var out []string
	guard := func(pred, expr, name string) string {
		if !guarded {
			return expr + " AS " + qi(name)
		}
		return fmt.Sprintf("CASE WHEN %s THEN %s END AS %s", pred, expr, qi(name))
	}
	add := func(logical, innerSQL string, cols []string) {
		inner := v.prefix + logical
		out = append(out, fmt.Sprintf("CREATE TEMP VIEW %s AS %s", qi(inner), innerSQL))
		var qc []string
		for _, c := range cols {
			qc = append(qc, qi(c))
		}
		out = append(out, fmt.Sprintf("CREATE TEMP VIEW %s AS SELECT %s FROM %s", qi(logical), strings.Join(qc, ", "), qi(inner)))
	}
	readable := inList(s.Readable)
	tables := s.tables()
	for _, k := range s.Kinds {
		name := strings.ToLower(k.Name)
		if name == "kind" || name == "reference" {
			continue
		}
		cols := func(vis, own string) string {
			sel := []string{guard(vis, "o.id", "id"), guard(own, "o.tenant", "tenant"), guard(vis, "o.name", "name")}
			for _, c := range k.Columns {
				sel = append(sel, guard(vis, fmt.Sprintf("json_extract(o.fields_json, %s)", q(`$."`+c+`"`)), c))
			}
			return strings.Join(sel, ", ")
		}
		own := "o.tenant IN " + readable
		sql := fmt.Sprintf("SELECT %s FROM main.objects AS o INDEXED BY objects_k WHERE o.kind_id = %d AND o.tenant IN %s AND o.kind_rev = %d AND %s",
			cols(own, own), k.ID, readable, k.Revision, validAt("o", s.AsOf))
		if ids := s.OfferedByKind[k.ID]; len(ids) > 0 {
			offered := "o.id IN " + idList(ids)
			sql += fmt.Sprintf(" UNION ALL SELECT %s FROM main.objects AS o INDEXED BY objects_id WHERE o.id IN %s AND o.kind_id = %d AND o.tenant NOT IN %s AND o.kind_rev = %d AND %s",
				cols(offered, "0"), idList(ids), k.ID, readable, k.Revision, validAt("o", s.AsOf))
		}
		add(name, sql, tables[name])
	}
	// kind: seek on the primary key for each visible (kind, revision).
	var kp []string
	for _, k := range s.Kinds {
		kp = append(kp, fmt.Sprintf("(%d,%d)", k.ID, k.Revision))
	}
	if len(kp) == 0 {
		kp = []string{"(-1,-1)"}
	}
	kvis := "(k.kind_id, k.revision) IN (VALUES " + strings.Join(kp, ",") + ")"
	add("kind", fmt.Sprintf("SELECT %s, %s, %s, %s FROM main.kinds AS k WHERE %s",
		guard(kvis, "k.name", "name"), guard(kvis, "k.owner_tenant", "owner"), guard(kvis, "k.revision", "revision"),
		guard(kvis, "k.columns_json", "columns"), kvis), tables["kind"])
	// reference: referrer readable (seek on ref_owner by tenant) or offered
	// (seek on refs by from_id); target visible (seek on objects by id).
	tvis := fmt.Sprintf("EXISTS (SELECT 1 FROM main.objects AS t INDEXED BY objects_id WHERE t.id = r.to_id AND %s AND (t.tenant IN %s", validAt("t", s.AsOf), readable)
	if len(s.Offered) > 0 {
		tvis += " OR t.id IN " + idList(s.Offered)
	}
	tvis += "))"
	rcols := fmt.Sprintf("%s, %s, %s", guard(tvis, "r.from_id", "from_id"), guard(tvis, "r.field", "field"), guard(tvis, "r.to_id", "to_id"))
	rsql := fmt.Sprintf("SELECT %s FROM main.ref_owner AS ro INDEXED BY ref_owner_t JOIN main.refs AS r ON r.rowid = ro.ref_rowid WHERE ro.from_tenant IN %s AND %s AND %s",
		rcols, readable, validAt("r", s.AsOf), tvis)
	if len(s.Offered) > 0 {
		rsql += fmt.Sprintf(" UNION ALL SELECT %s FROM main.refs AS r INDEXED BY refs_from WHERE r.from_id IN %s AND %s AND %s AND EXISTS (SELECT 1 FROM main.objects AS f INDEXED BY objects_id WHERE f.id = r.from_id AND %s AND f.tenant NOT IN %s)",
			rcols, idList(s.Offered), validAt("r", s.AsOf), tvis, validAt("f", s.AsOf), readable)
	}
	add("reference", rsql, tables["reference"])
	return out
}

// viewDDLTenant (second fix round). Needs the tenant-clustered layout.
//   - Kind views read a range of the primary key (tenant IN readable,
//     kind_id): table pages that hold only readable tenants' rows (N1).
//   - reference has no stored owner (N3): it is driven from the readable
//     tenants' own object rows valid at the as-of time (a primary-key seek
//     on tenant), joined to their references; the target must be visible,
//     checked with a seek that can only visit readable tenants' versions of
//     it, or the offered object (N2). References whose referrer is merely
//     offered are not shown (they point into the owner's tenant).
func (v *vconn) viewDDLTenant(s *scope, guarded bool) []string {
	var out []string
	guard := func(pred, expr, name string) string {
		if !guarded {
			return expr + " AS " + qi(name)
		}
		return fmt.Sprintf("CASE WHEN %s THEN %s END AS %s", pred, expr, qi(name))
	}
	add := func(logical, innerSQL string, cols []string) {
		inner := v.prefix + logical
		out = append(out, fmt.Sprintf("CREATE TEMP VIEW %s AS %s", qi(inner), innerSQL))
		var qc []string
		for _, c := range cols {
			qc = append(qc, qi(c))
		}
		out = append(out, fmt.Sprintf("CREATE TEMP VIEW %s AS SELECT %s FROM %s", qi(logical), strings.Join(qc, ", "), qi(inner)))
	}
	readable := inList(s.Readable)
	tables := s.tables()
	for _, k := range s.Kinds {
		name := strings.ToLower(k.Name)
		if name == "kind" || name == "reference" {
			continue
		}
		cols := func(vis, own string) string {
			sel := []string{guard(vis, "o.id", "id"), guard(own, "o.tenant", "tenant"), guard(vis, "o.name", "name")}
			for _, c := range k.Columns {
				sel = append(sel, guard(vis, fmt.Sprintf("json_extract(o.fields_json, %s)", q(`$."`+c+`"`)), c))
			}
			return strings.Join(sel, ", ")
		}
		own := "o.tenant IN " + readable
		sql := fmt.Sprintf("SELECT %s FROM main.objects AS o INDEXED BY sqlite_autoindex_objects_1 WHERE o.tenant IN %s AND o.kind_id = %d AND o.kind_rev = %d AND %s",
			cols(own, own), readable, k.ID, k.Revision, validAt("o", s.AsOf))
		if ids := s.OfferedByKind[k.ID]; len(ids) > 0 {
			offered := "o.id IN " + idList(ids)
			sql += fmt.Sprintf(" UNION ALL SELECT %s FROM main.objects AS o INDEXED BY objects_id WHERE o.id IN %s AND o.kind_id = %d AND o.tenant NOT IN %s AND o.kind_rev = %d AND %s",
				cols(offered, "0"), idList(ids), k.ID, readable, k.Revision, validAt("o", s.AsOf))
		}
		add(name, sql, tables[name])
	}
	var kp []string
	for _, k := range s.Kinds {
		kp = append(kp, fmt.Sprintf("(%d,%d)", k.ID, k.Revision))
	}
	if len(kp) == 0 {
		kp = []string{"(-1,-1)"}
	}
	kvis := "(k.kind_id, k.revision) IN (VALUES " + strings.Join(kp, ",") + ")"
	add("kind", fmt.Sprintf("SELECT %s, %s, %s, %s FROM main.kinds AS k WHERE %s",
		guard(kvis, "k.name", "name"), guard(kvis, "k.owner_tenant", "owner"), guard(kvis, "k.revision", "revision"),
		guard(kvis, "k.columns_json", "columns"), kvis), tables["kind"])
	tvis := fmt.Sprintf("(EXISTS (SELECT 1 FROM main.objects AS t INDEXED BY objects_tv WHERE t.tenant IN %s AND t.id = r.to_id AND %s)", readable, validAt("t", s.AsOf))
	if len(s.Offered) > 0 {
		// The offered check seeks only offered ids, so it can never walk a
		// hidden, non-offered target's versions (N2).
		tvis += fmt.Sprintf(" OR EXISTS (SELECT 1 FROM main.objects AS t2 INDEXED BY objects_id WHERE t2.id IN %s AND t2.id = r.to_id AND %s)", idList(s.Offered), validAt("t2", s.AsOf))
	}
	tvis += ")"
	rcols := fmt.Sprintf("%s, %s, %s", guard(tvis, "r.from_id", "from_id"), guard(tvis, "r.field", "field"), guard(tvis, "r.to_id", "to_id"))
	// CROSS JOIN keeps the readable tenants' rows as the outer loop, so the
	// view never scans other tenants' references; LIMIT -1 keeps the view
	// from being flattened into a join (it is computed once per query).
	rsql := fmt.Sprintf("SELECT %s FROM main.objects AS f INDEXED BY objects_tv CROSS JOIN main.refs AS r INDEXED BY refs_from ON r.from_id = f.id WHERE f.tenant IN %s AND %s AND %s AND %s LIMIT -1",
		rcols, readable, validAt("f", s.AsOf), validAt("r", s.AsOf), tvis)
	add("reference", rsql, tables["reference"])
	return out
}

// build makes the connection's views match the scope, dropping old ones.
func (v *vconn) build(ctx context.Context, s *scope, guarded bool) error {
	key := s.key() + fmt.Sprint(guarded)
	if v.built == key {
		return nil
	}
	v.setAuthorizer(nil) // server DDL runs unrestricted and before the limits
	v.resetLimits()
	for name := range v.logical {
		if _, err := v.c.ExecContext(ctx, "DROP VIEW IF EXISTS temp."+qi(name)); err != nil {
			return err
		}
	}
	for name := range v.inner {
		if _, err := v.c.ExecContext(ctx, "DROP VIEW IF EXISTS temp."+qi(name)); err != nil {
			return err
		}
	}
	v.inner, v.logical = map[string]bool{}, map[string]bool{}
	ddl := v.viewDDL(s, guarded)
	if _, err := v.c.ExecContext(ctx, strings.Join(ddl, ";\n")); err != nil {
		return fmt.Errorf("building views: %w", err)
	}
	for name := range s.tables() {
		v.logical[name] = true
		v.inner[strings.ToLower(v.prefix+name)] = true
	}
	v.built = key
	return nil
}

var defaultLimits = map[int]int{}

func (v *vconn) applyLimits() error {
	for _, l := range queryLimits {
		if l.id == sqlite3.SQLITE_LIMIT_EXPR_DEPTH {
			l.v = exprDepth
		}
		if l.id == sqlite3.SQLITE_LIMIT_LENGTH {
			l.v = lengthLimit
			if legacy {
				l.v = 1000000
			}
		}
		old, err := sqlite.Limit(v.c, l.id, l.v)
		if err != nil {
			return err
		}
		if _, ok := defaultLimits[l.id]; !ok {
			defaultLimits[l.id] = old
		}
	}
	v.limits = true
	return nil
}

func (v *vconn) resetLimits() {
	if !v.limits {
		return
	}
	for id, old := range defaultLimits {
		sqlite.Limit(v.c, id, old)
	}
	v.limits = false
}

func (v *vconn) setAuthorizer(fn sqlite.AuthorizerFn) error {
	return v.c.Raw(func(dc any) error {
		return dc.(sqlite.AuthorizerRegisterer).RegisterAuthorizer(fn)
	})
}

// authorize is V's policy.
func (v *vconn) authorize(action sqlite.AuthorizerActionCode, a, b, db, view string) sqlite.AuthorizerReturnCode {
	la, lb, ldb, lview := strings.ToLower(a), strings.ToLower(b), strings.ToLower(db), strings.ToLower(view)
	res := sqlite.AuthorizerDeny
	switch action {
	case sqlite.AuthSelect:
		res = sqlite.AuthorizerOK
	case sqlite.AuthRead:
		switch {
		case ldb == "temp" && v.logical[la]:
			res = sqlite.AuthorizerOK
		case ldb == "temp" && v.inner[la] && v.logical[lview] && la == strings.ToLower(v.prefix)+lview:
			res = sqlite.AuthorizerOK
		case ldb == "main" && baseTables[la] && v.inner[lview]:
			res = sqlite.AuthorizerOK
		case ldb == "" && lview == "" && v.inner[la]:
			// Fix round: an inner view that is a UNION ALL is run as a
			// co-routine, and SQLite reports reading the co-routine's rows
			// under the inner view's (secret) name with no database. The
			// base-table reads inside it are still gated above.
			res = sqlite.AuthorizerOK
		}
	case sqlite.AuthFunction:
		fl := vFunctions
		if legacy {
			fl = vFunctionsLegacy
		}
		if fl[lb] || (innerFunctions[lb] && v.inner[lview]) {
			res = sqlite.AuthorizerOK
		}
	}
	if v.logOn {
		r := map[sqlite.AuthorizerReturnCode]string{sqlite.AuthorizerOK: "OK", sqlite.AuthorizerDeny: "DENY"}[res]
		v.log = append(v.log, authCall{action, a, b, db, view, r})
	}
	return res
}

func allowAll(sqlite.AuthorizerActionCode, string, string, string, string) sqlite.AuthorizerReturnCode {
	return sqlite.AuthorizerOK
}

// arm switches the connection to query mode: limits on, authorizer on.
func (v *vconn) arm(withAuth, withLimits bool) error {
	if withLimits {
		if err := v.applyLimits(); err != nil {
			return err
		}
	}
	if withAuth {
		return v.setAuthorizer(v.authorize)
	}
	if legacy {
		return v.setAuthorizer(allowAll)
	}
	// Mode g: everything is allowed except functions off the list.
	return v.setAuthorizer(func(a sqlite.AuthorizerActionCode, x, y, db, view string) sqlite.AuthorizerReturnCode {
		if a == sqlite.AuthFunction {
			return v.authorize(a, x, y, db, view)
		}
		return sqlite.AuthorizerOK
	})
}

var notThere = regexp.MustCompile(`(?i)authorization denied|not authorized|no such table|no such function|prohibited`)

var physNames = regexp.MustCompile(`(?i)\b(objects|kinds|refs|offers|grants|tenants|fields_json|kind_id|kind_rev|columns_json|owner_tenant|valid_from|valid_to)\b`)

// scrub removes the inner-view names and physical names from an error.
func (v *vconn) scrub(msg string) string {
	// One message for "does not exist" and "exists but not for you", so the
	// physical schema and the engine's function list are not an oracle.
	if notThere.MatchString(msg) {
		return "no such table, function or statement, or not permitted"
	}
	re := regexp.MustCompile(`(?i)` + regexp.QuoteMeta(v.prefix) + `\w*`)
	msg = re.ReplaceAllString(msg, "<view>")
	msg = regexp.MustCompile(`(?i)qs_[0-9a-f]{32}_\w*`).ReplaceAllString(msg, "<view>")
	// Physical names the tenant typed are left alone: replacing them would
	// itself tell the tenant that the name is a physical one.
	user := strings.ToLower(v.userSQL)
	return physNames.ReplaceAllStringFunc(msg, func(m string) string {
		if strings.Contains(user, strings.ToLower(m)) {
			return m
		}
		return "<internal>"
	})
}

// precheckRaw are V's only checks on the tenant's text. They reject, never rewrite.
func precheckRaw(sqlText string) error {
	if strings.IndexByte(sqlText, 0) >= 0 {
		return fmt.Errorf("NUL byte in query")
	}
	toks := lexWords(sqlText)
	if len(toks.words) == 0 {
		return fmt.Errorf("empty query")
	}
	if strings.EqualFold(toks.words[0], "EXPLAIN") {
		return fmt.Errorf("EXPLAIN is not offered")
	}
	if toks.multi {
		return fmt.Errorf("one statement per query")
	}
	return nil
}

type lexed struct {
	words []string
	multi bool
}

// lexWords skips comments, strings and quoted identifiers; it reports the bare
// words and whether anything but whitespace or comments follows a ';'.
func lexWords(s string) lexed {
	var out lexed
	semi := false
	for i := 0; i < len(s); {
		ch := s[i]
		switch {
		case ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r' || ch == '\f' || ch == '\v':
			i++
			continue
		case strings.HasPrefix(s[i:], "--"):
			j := strings.IndexByte(s[i:], '\n')
			if j < 0 {
				i = len(s)
			} else {
				i += j + 1
			}
			continue
		case strings.HasPrefix(s[i:], "/*"):
			j := strings.Index(s[i+2:], "*/")
			if j < 0 {
				i = len(s)
			} else {
				i += j + 4
			}
			continue
		}
		if semi && ch != ';' {
			out.multi = true
		}
		switch {
		case ch == ';':
			semi = true
			i++
		case ch == '\'' || ch == '"' || ch == '`' || ch == '[':
			end := ch
			if ch == '[' {
				end = ']'
			}
			j := i + 1
			for j < len(s) {
				if s[j] == end {
					if end != ']' && j+1 < len(s) && s[j+1] == end {
						j += 2
						continue
					}
					break
				}
				j++
			}
			i = j + 1
		case isWordByte(ch):
			j := i
			for j < len(s) && isWordByte(s[j]) {
				j++
			}
			out.words = append(out.words, s[i:j])
			i = j
		default:
			i++
		}
	}
	return out
}

func isWordByte(c byte) bool {
	return c == '_' || c == '$' || c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= 0x80
}
