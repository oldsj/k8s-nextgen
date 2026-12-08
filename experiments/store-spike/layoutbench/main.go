// layoutbench compares two physical layouts for kinds in the store spike:
// A = one typed table per kind revision, B = generic object tables with JSON
// fields and a generated view per kind (BJ = B with JSONB storage).
// Throwaway spike code. See ../PLAN.md and NOTE.md.
package main

import (
	"context"
	"database/sql"
	"encoding/json"
	"flag"
	"fmt"
	"math/rand/v2"
	"os"
	"path/filepath"
	"runtime"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	_ "modernc.org/sqlite"
)

// ---------- kinds ----------

type col struct {
	name, typ string // typ: TEXT or INTEGER
	indexed   bool
}

type kindDef struct {
	name string
	rev  int
	cols []col
}

func (k kindDef) colNames() []string {
	var s []string
	for _, c := range k.cols {
		s = append(s, c.name)
	}
	return s
}

var (
	kNode     = kindDef{"node", 1, []col{{"zone", "TEXT", false}, {"cpu", "INTEGER", false}, {"mem", "INTEGER", false}}}
	kWorkload = kindDef{"workload", 1, []col{{"name", "TEXT", false}}}
	kInst1    = kindDef{"instance", 1, []col{{"workload", "TEXT", true}, {"node", "TEXT", true}, {"cpu_milli", "INTEGER", false}, {"mem_mib", "INTEGER", false}, {"reason", "TEXT", false}, {"facts", "JSON", false}, {"actor", "TEXT", false}, {"req_id", "TEXT", false}}}
	kInst2    = kindDef{"instance", 2, []col{{"workload", "TEXT", true}, {"node", "TEXT", true}, {"zone", "TEXT", false}, {"cpu", "TEXT", false}, {"mem_mib", "INTEGER", false}, {"explanation", "TEXT", false}, {"facts", "JSON", false}, {"actor", "TEXT", false}, {"req_id", "TEXT", false}}}
	kFiller   = kindDef{"filler", 1, []col{{"body", "TEXT", false}}}
	baseKinds = []kindDef{kNode, kWorkload, kInst1, kFiller}
)

type sizeDef struct {
	nodes, workloads, inst, total, tenants int
}

var sizes = map[string]sizeDef{
	"homelab": {100, 300, 3000, 20000, 20},
	"5k":      {5000, 10000, 150000, 1000000, 500},
	"tiny":    {50, 100, 1000, 5000, 10},
}

// ---------- db ----------

const pragmas = "_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=busy_timeout(30000)&_pragma=cache_size(-1048576)"

func openW(path string) *sql.DB {
	db, err := sql.Open("sqlite", "file:"+path+"?"+pragmas+"&_txlock=immediate")
	must(err)
	db.SetMaxOpenConns(1)
	db.SetConnMaxLifetime(0)
	return db
}

func openR(path string) *sql.DB {
	db, err := sql.Open("sqlite", "file:"+path+"?"+pragmas+"&_pragma=query_only(1)")
	must(err)
	db.SetMaxOpenConns(1) // one reader at a time; it owns a warmed 1 GiB page cache
	return db
}

// warm reads every table and index once so the connection's page cache holds
// the file (the cluster node's OS cache cannot be counted on; see the note).
func warm(db *sql.DB) time.Duration {
	s := time.Now()
	type obj struct{ typ, name, tbl, sql string }
	var objs []obj
	rows, err := db.Query(`SELECT type, name, tbl_name, coalesce(sql,'') FROM sqlite_schema WHERE type IN ('table','index') AND name NOT LIKE 'sqlite_stat%'`)
	must(err)
	for rows.Next() {
		var o obj
		rows.Scan(&o.typ, &o.name, &o.tbl, &o.sql)
		objs = append(objs, o)
	}
	rows.Close()
	for _, o := range objs {
		if o.typ == "table" {
			runQuery(db, fmt.Sprintf(`SELECT * FROM "%s"`, o.name), nil)
			continue
		}
		where := ""
		if i := strings.Index(strings.ToUpper(o.sql), " WHERE "); i >= 0 {
			where = o.sql[i:]
		}
		if _, _, err := runQuery(db, fmt.Sprintf(`SELECT count(*) FROM "%s" INDEXED BY "%s"%s`, o.tbl, o.name, where), nil); err != nil {
			report("warm: %s: %v", o.name, err)
		}
	}
	return time.Since(s)
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func exec(q interface {
	Exec(string, ...any) (sql.Result, error)
}, s string, a ...any) {
	if _, err := q.Exec(s, a...); err != nil {
		panic(fmt.Errorf("%w\nSQL: %s", err, s))
	}
}

type L struct {
	name string // A, B, BJ
	db   *sql.DB
}

func (l L) generic() bool { return l.name != "A" }
func (l L) jsonb() bool   { return l.name == "BJ" }

func pn(p int) string { return fmt.Sprintf("p%04d", p) }

func tblCur(k kindDef) string        { return fmt.Sprintf("k_%s_r%d", k.name, k.rev) }
func tblHist(k kindDef, p int) string { return fmt.Sprintf("h_%s_r%d_%s", k.name, k.rev, pn(p)) }
func histView(k kindDef) string       { return fmt.Sprintf("hv_%s_r%d", k.name, k.rev) }

func sqlType(t string) string {
	if t == "JSON" {
		return "TEXT"
	}
	return t
}

// ddlBase creates the shared tables.
func (l L) ddlBase(tx *sql.Tx, parts int) {
	exec(tx, `CREATE TABLE kind_revs(kind TEXT, kind_rev INTEGER, from_rev INTEGER, to_rev INTEGER, cols TEXT, PRIMARY KEY(kind, kind_rev))`)
	exec(tx, `CREATE TABLE partitions(p INTEGER PRIMARY KEY, from_rev INTEGER)`)
	exec(tx, `CREATE TABLE requests(req_id TEXT PRIMARY KEY, rev INTEGER)`)
	exec(tx, `CREATE TABLE meta(k TEXT PRIMARY KEY, v INTEGER)`)
	if l.generic() {
		exec(tx, `CREATE TABLE obj(kind TEXT NOT NULL, kind_rev INTEGER NOT NULL, id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, f TEXT NOT NULL, PRIMARY KEY(kind, kind_rev, id))`)
		exec(tx, `CREATE INDEX obj_kind_tenant ON obj(kind, tenant)`)
		for p := 0; p < parts; p++ {
			exec(tx, fmt.Sprintf(`CREATE TABLE hist_%s(kind TEXT NOT NULL, kind_rev INTEGER NOT NULL, id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, op TEXT NOT NULL, f TEXT, PRIMARY KEY(kind, id, rev))`, pn(p)))
			exec(tx, fmt.Sprintf(`CREATE INDEX hist_%s_tenant ON hist_%s(kind, tenant, rev)`, pn(p), pn(p)))
		}
	}
}

// jx is the expression a generic view uses for a field.
func (l L) jx(alias, c string) string {
	a := ""
	if alias != "" {
		a = alias + "."
	}
	return fmt.Sprintf("json_extract(%sf,'$.%s')", a, c)
}

func (l L) viewCols(k kindDef, alias string) string {
	var s []string
	for _, c := range k.cols {
		if l.generic() {
			s = append(s, fmt.Sprintf("%s AS %s", l.jx(alias, c.name), c.name))
		} else {
			s = append(s, c.name)
		}
	}
	return strings.Join(s, ", ")
}

// createKind writes the DDL for a kind revision: physical tables (A) or
// views and partial indexes (B), the logical views, and the kind_revs row.
// It does not drop an older revision; the caller does that.
func (l L) createKind(tx *sql.Tx, k kindDef, parts []int, fromRev int64, withIndexes bool) {
	cj, _ := json.Marshal(k.colNames())
	exec(tx, `INSERT INTO kind_revs(kind, kind_rev, from_rev, cols) VALUES(?,?,?,?)`, k.name, k.rev, fromRev, string(cj))
	exec(tx, fmt.Sprintf(`DROP VIEW IF EXISTS "%s"`, k.name))
	if !l.generic() {
		var cd []string
		for _, c := range k.cols {
			cd = append(cd, c.name+" "+sqlType(c.typ))
		}
		exec(tx, fmt.Sprintf(`CREATE TABLE %s(id TEXT PRIMARY KEY, rev INTEGER NOT NULL, tenant TEXT NOT NULL, %s)`, tblCur(k), strings.Join(cd, ", ")))
		var arms []string
		for _, p := range parts {
			exec(tx, fmt.Sprintf(`CREATE TABLE %s(id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, op TEXT NOT NULL, %s, PRIMARY KEY(id, rev))`, tblHist(k, p), strings.Join(cd, ", ")))
			arms = append(arms, fmt.Sprintf("SELECT id, rev, tenant, op, %s FROM %s", strings.Join(k.colNames(), ", "), tblHist(k, p)))
		}
		if withIndexes {
			l.indexKind(tx, k, parts)
		}
		exec(tx, fmt.Sprintf(`CREATE VIEW "%s" AS SELECT id, rev, tenant, %s FROM %s`, k.name, strings.Join(k.colNames(), ", "), tblCur(k)))
		exec(tx, fmt.Sprintf(`CREATE VIEW %s AS %s`, histView(k), strings.Join(arms, " UNION ALL ")))
		return
	}
	if withIndexes {
		l.indexKind(tx, k, parts)
	}
	exec(tx, fmt.Sprintf(`CREATE VIEW "%s" AS SELECT id, rev, tenant, %s FROM obj WHERE kind='%s' AND kind_rev=%d`, k.name, l.viewCols(k, ""), k.name, k.rev))
	var arms []string
	for _, p := range parts {
		arms = append(arms, fmt.Sprintf("SELECT id, rev, tenant, op, %s FROM hist_%s WHERE kind='%s' AND kind_rev=%d", l.viewCols(k, ""), pn(p), k.name, k.rev))
	}
	exec(tx, fmt.Sprintf(`CREATE VIEW %s AS %s`, histView(k), strings.Join(arms, " UNION ALL ")))
}

func (l L) indexKind(tx *sql.Tx, k kindDef, parts []int) {
	if !l.generic() {
		exec(tx, fmt.Sprintf(`CREATE INDEX %s_tenant ON %s(tenant)`, tblCur(k), tblCur(k)))
		for _, c := range k.cols {
			if c.indexed {
				exec(tx, fmt.Sprintf(`CREATE INDEX %s_%s ON %s(%s)`, tblCur(k), c.name, tblCur(k), c.name))
			}
		}
		for _, p := range parts {
			exec(tx, fmt.Sprintf(`CREATE INDEX %s_tenant ON %s(tenant, rev)`, tblHist(k, p), tblHist(k, p)))
		}
		return
	}
	for _, c := range k.cols {
		if c.indexed {
			exec(tx, fmt.Sprintf(`CREATE INDEX IF NOT EXISTS obj_%s_%s ON obj(%s) WHERE kind='%s'`, k.name, c.name, l.jx("", c.name), k.name))
		}
	}
}

// ---------- row writes ----------

type row struct {
	k      kindDef
	id     string
	tenant string
	vals   []any // in k.cols order; JSON columns hold json.RawMessage
}

type stc struct {
	s  *sql.Stmt
	tx *sql.Tx // non-nil: prepared inside this transaction only
}

type writer struct {
	l     L
	cache map[string]stc
	part  int
	stmts []*sql.Stmt
	inTx  *sql.Tx // set while warming is impossible (DDL in same tx)
}

func (l L) newWriter(part int) *writer {
	return &writer{l: l, cache: map[string]stc{}, part: part}
}

func (w *writer) close() {
	for _, s := range w.stmts {
		s.Close()
	}
}

func qs(n int) string { return strings.TrimSuffix(strings.Repeat("?,", n), ",") }

func (w *writer) sqlFor(k kindDef) (string, string) {
	if !w.l.generic() {
		cn := k.colNames()
		var upd []string
		for _, c := range cn {
			upd = append(upd, c+"=excluded."+c)
		}
		return fmt.Sprintf(`INSERT INTO %s(id, rev, tenant, %s) VALUES(%s) ON CONFLICT(id) DO UPDATE SET rev=excluded.rev, %s`, tblCur(k), strings.Join(cn, ", "), qs(3+len(cn)), strings.Join(upd, ", ")),
			fmt.Sprintf(`INSERT INTO %s(id, rev, tenant, op, %s) VALUES(%s)`, tblHist(k, w.part), strings.Join(cn, ", "), qs(4+len(cn)))
	}
	fv := "?"
	if w.l.jsonb() {
		fv = "jsonb(?)"
	}
	return fmt.Sprintf(`INSERT INTO obj(kind, kind_rev, id, rev, tenant, f) VALUES('%s', %d, ?, ?, ?, %s) ON CONFLICT(kind, kind_rev, id) DO UPDATE SET rev=excluded.rev, f=excluded.f`, k.name, k.rev, fv),
		fmt.Sprintf(`INSERT INTO hist_%s(kind, kind_rev, id, rev, tenant, op, f) VALUES('%s', %d, ?, ?, ?, 'put', %s)`, pn(w.part), k.name, k.rev, fv)
}

// warm prepares a kind's statements outside any transaction.
func (w *writer) warm(ks ...kindDef) {
	for _, k := range ks {
		c, h := w.sqlFor(k)
		for _, q := range []string{c, h} {
			if _, ok := w.cache[q]; ok {
				continue
			}
			st, err := w.l.db.Prepare(q)
			if err != nil {
				panic(fmt.Errorf("%w\nSQL: %s", err, q))
			}
			w.stmts = append(w.stmts, st)
			w.cache[q] = stc{st, nil}
		}
	}
	q := `INSERT INTO requests(req_id, rev) VALUES(?,?)`
	if _, ok := w.cache[q]; !ok {
		st, err := w.l.db.Prepare(q)
		must(err)
		w.stmts = append(w.stmts, st)
		w.cache[q] = stc{st, nil}
	}
}

func (w *writer) get(tx *sql.Tx, q string) *sql.Stmt {
	if c, ok := w.cache[q]; ok {
		if c.tx == nil {
			return tx.Stmt(c.s)
		}
		if c.tx == tx {
			return c.s
		}
	}
	st, err := tx.Prepare(q)
	if err != nil {
		panic(fmt.Errorf("%w\nSQL: %s", err, q))
	}
	w.cache[q] = stc{st, tx}
	return st
}

func (w *writer) stmtsFor(tx *sql.Tx, k kindDef) (*sql.Stmt, *sql.Stmt) {
	c, h := w.sqlFor(k)
	return w.get(tx, c), w.get(tx, h)
}

// put applies one row result: current table, history row, request id.
func (w *writer) put(tx *sql.Tx, r row, rev int64, reqID string) {
	cur, hist := w.stmtsFor(tx, r.k)
	if !w.l.generic() {
		a := make([]any, 0, 4+len(r.vals))
		a = append(a, r.id, rev, r.tenant)
		for _, v := range r.vals {
			if rm, ok := v.(json.RawMessage); ok {
				v = string(rm)
			}
			a = append(a, v)
		}
		_, err := cur.Exec(a...)
		must(err)
		h := append([]any{r.id, rev, r.tenant, "put"}, a[3:]...)
		_, err = hist.Exec(h...)
		must(err)
	} else {
		m := make(map[string]any, len(r.vals))
		for i, c := range r.k.cols {
			if r.vals[i] != nil {
				m[c.name] = r.vals[i]
			}
		}
		f, err := json.Marshal(m)
		must(err)
		_, err = cur.Exec(r.id, rev, r.tenant, string(f))
		must(err)
		_, err = hist.Exec(r.id, rev, r.tenant, string(f))
		must(err)
	}
	if reqID != "" {
		_, err := w.get(tx, `INSERT INTO requests(req_id, rev) VALUES(?,?)`).Exec(reqID, rev)
		must(err)
	}
}

// ---------- data generation ----------

type gen struct {
	r   *rand.Rand
	sz  sizeDef
	pad string
}

func newGen(sz sizeDef, seed uint64) *gen {
	return &gen{r: rand.New(rand.NewPCG(seed, 7)), sz: sz, pad: strings.Repeat("x", 600)}
}

func nodeID(i int) string  { return fmt.Sprintf("n%05d", i) }
func wlID(i int) string    { return fmt.Sprintf("w%05d", i) }
func instID(i int) string  { return fmt.Sprintf("i%06d", i) }
func tenantOfWl(i, tenants int) string { return fmt.Sprintf("t%03d", i%tenants) }
func zoneOf(n int) string  { return fmt.Sprintf("zone-%c", 'a'+n%3) }

func (g *gen) facts() json.RawMessage {
	f := fmt.Sprintf(`{"cpu_free":%d,"mem_free":%d,"pressure":%.3f,"score":%.4f,"observed_at":%d,"pad":"%s"}`,
		g.r.IntN(64000), g.r.IntN(256000), g.r.Float64(), g.r.Float64(), 1765000000+g.r.IntN(1000000), g.pad[:520+g.r.IntN(40)])
	return json.RawMessage(f)
}

func (g *gen) instRow(i int, tag string) row {
	w := i % g.sz.workloads
	return row{kInst1, instID(i), tenantOfWl(w, g.sz.tenants), []any{
		wlID(w), nodeID(g.r.IntN(g.sz.nodes)), int64(50 * (1 + g.r.IntN(40))), int64(128 * (1 + g.r.IntN(64))),
		fmt.Sprintf("reason-%03d", g.r.IntN(1000)), g.facts(), "scheduler", fmt.Sprintf("%s-%d-%d", tag, i, g.r.Uint32())}}
}

// ---------- timing helpers ----------

type stats struct {
	n                  int
	p50, p99, max, avg time.Duration
}

func summarize(d []time.Duration) stats {
	if len(d) == 0 {
		return stats{}
	}
	s := append([]time.Duration(nil), d...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	var sum time.Duration
	for _, x := range s {
		sum += x
	}
	q := func(p float64) time.Duration { return s[min(len(s)-1, int(p*float64(len(s))))] }
	return stats{len(s), q(0.50), q(0.99), s[len(s)-1], sum / time.Duration(len(s))}
}

func ms(d time.Duration) string { return fmt.Sprintf("%.3f", float64(d.Microseconds())/1000) }

func fsize(p string) int64 {
	st, err := os.Stat(p)
	if err != nil {
		return 0
	}
	return st.Size()
}

func mib(b int64) string { return fmt.Sprintf("%.1f MiB", float64(b)/(1<<20)) }

var out *os.File

func report(format string, a ...any) {
	s := fmt.Sprintf(format, a...)
	fmt.Println(s)
	if out != nil {
		fmt.Fprintln(out, s)
	}
}

func getRev(db *sql.DB) int64 {
	var v int64
	must(db.QueryRow(`SELECT v FROM meta WHERE k='rev'`).Scan(&v))
	return v
}

func setRev(tx *sql.Tx, v int64) {
	exec(tx, `INSERT INTO meta(k, v) VALUES('rev', ?) ON CONFLICT(k) DO UPDATE SET v=excluded.v`, v)
	exec(tx, `INSERT INTO meta(k, v) VALUES('applied_index', ?) ON CONFLICT(k) DO UPDATE SET v=excluded.v`, v)
}

func checkpoint(db *sql.DB) {
	exec(db, `PRAGMA wal_checkpoint(TRUNCATE)`)
}

// ---------- seed ----------

func seed(l L, sz sizeDef) {
	t0 := time.Now()
	tx, err := l.db.Begin()
	must(err)
	l.ddlBase(tx, 2)
	for _, k := range baseKinds {
		l.createKind(tx, k, []int{0, 1}, 1, false)
	}
	exec(tx, `INSERT INTO partitions VALUES(0, 1)`)
	must(tx.Commit())
	g := newGen(sz, 42)
	w := l.newWriter(0)
	defer w.close()
	w.warm(baseKinds...)
	var rev int64
	tx, _ = l.db.Begin()
	n := 0
	emit := func(r row) {
		rev++
		w.put(tx, r, rev, "")
		n++
		if n%50000 == 0 {
			setRev(tx, rev)
			must(tx.Commit())
			tx, _ = l.db.Begin()
		}
	}
	for i := 0; i < sz.nodes; i++ {
		emit(row{kNode, nodeID(i), "system", []any{zoneOf(i), int64(32000), int64(131072)}})
	}
	for i := 0; i < sz.workloads; i++ {
		emit(row{kWorkload, wlID(i), tenantOfWl(i, sz.tenants), []any{fmt.Sprintf("app-%d", i)}})
	}
	for i := 0; i < sz.inst; i++ {
		emit(g.instRow(i, "seed"))
	}
	nf := sz.total - sz.nodes - sz.workloads - sz.inst
	for i := 0; i < nf; i++ {
		emit(row{kFiller, fmt.Sprintf("f%07d", i), fmt.Sprintf("t%03d", g.r.IntN(sz.tenants)), []any{g.pad[:250+g.r.IntN(30)]}})
	}
	setRev(tx, rev)
	must(tx.Commit())
	t1 := time.Now()
	// indexes after bulk load, both layouts
	tx, _ = l.db.Begin()
	if !l.generic() {
		for _, k := range baseKinds {
			l.indexKind(tx, k, []int{0, 1})
		}
	} else {
		for _, k := range baseKinds {
			l.indexKind(tx, k, nil)
		}
	}
	exec(tx, `INSERT INTO partitions VALUES(1, ?)`, rev+1)
	must(tx.Commit())
	exec(l.db, `ANALYZE`)
	checkpoint(l.db)
	report("seed layout=%s objects=%d rev=%d load=%s index=%s", l.name, n, rev, time.Since(t0).Round(time.Millisecond), time.Since(t1).Round(time.Millisecond))
}

// ---------- main ----------

func main() {
	if len(os.Args) < 2 {
		fmt.Println("usage: layoutbench seed|bench|schema|shapes ...")
		os.Exit(2)
	}
	cmd := os.Args[1]
	fs := flag.NewFlagSet(cmd, flag.ExitOnError)
	layout := fs.String("layout", "A", "A|B|BJ")
	size := fs.String("size", "homelab", "tiny|homelab|5k")
	dbp := fs.String("db", "", "database file")
	outp := fs.String("out", "", "results prefix (writes <out>.txt and <out>-eqp.txt)")
	phases := fs.String("phases", "write,read,ddl,mig,asof", "bench phases")
	mig := fs.String("mig", "rows", "rows|sql")
	kinds := fs.Int("kinds", 300, "schema: number of extra kinds")
	runs := fs.Int("runs", 200, "read runs per query")
	must(fs.Parse(os.Args[2:]))
	if *outp != "" {
		must(os.MkdirAll(filepath.Dir(*outp), 0o755))
		var err error
		out, err = os.OpenFile(*outp+".txt", os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
		must(err)
	}
	report("# layoutbench %s layout=%s size=%s gomaxprocs=%d at %s", cmd, *layout, *size, runtime.GOMAXPROCS(0), time.Now().UTC().Format(time.RFC3339))
	var sv string
	switch cmd {
	case "seed":
		os.Remove(*dbp)
		os.Remove(*dbp + "-wal")
		os.Remove(*dbp + "-shm")
		l := L{*layout, openW(*dbp)}
		must(l.db.QueryRow(`SELECT sqlite_version()`).Scan(&sv))
		report("sqlite %s", sv)
		seed(l, sizes[*size])
		report("size db=%s", mib(fsize(*dbp)))
	case "bench":
		l := L{*layout, openW(*dbp)}
		bench(l, *dbp, sizes[*size], *size, strings.Split(*phases, ","), *mig, *outp, *runs)
	case "schema":
		schemaBench(*layout, *dbp, *kinds)
	case "shapes":
		shapes(*dbp)
	case "cluster":
		clusterBench(*dbp, strings.Split(*layout, ","), *kinds, 500)
	case "shapes-scale":
		shapesScale(*dbp, *kinds)
	}
}

// ---------- bench ----------

type benchCtx struct {
	l      L
	path   string
	sz     sizeDef
	size   string
	r      *rand.Rand
	g      *gen
	eqp    *os.File
	runs   int
	reader *sql.DB
	preMigRev, postMigRev int64
}

func bench(l L, path string, sz sizeDef, size string, phases []string, mig, outp string, runs int) {
	b := &benchCtx{l: l, path: path, sz: sz, size: size, r: rand.New(rand.NewPCG(99, 1)), g: newGen(sz, 7), runs: runs}
	if outp != "" {
		var err error
		b.eqp, err = os.Create(outp + "-eqp.txt")
		must(err)
	}
	b.reader = openR(path)
	report("warm writer %s reader %s (untimed)", warm(b.l.db).Round(time.Millisecond), warm(b.reader).Round(time.Millisecond))
	report("size before db=%s wal=%s", mib(fsize(path)), mib(fsize(path+"-wal")))
	for _, p := range phases {
		switch p {
		case "write":
			b.write()
		case "read":
			b.read()
		case "ddl":
			b.ddl()
		case "mig":
			b.migrate(mig)
		case "asof":
			b.asof()
		case "flush":
			b.flush()
		}
	}
}

func (b *benchCtx) write() {
	plans := [][2]int{{1, 3000}, {100, 300}, {2000, 40}}
	if b.size == "homelab" || b.size == "tiny" {
		plans = [][2]int{{1, 2000}, {100, 100}, {2000, 10}}
	}
	w := b.l.newWriter(1)
	defer w.close()
	w.warm(kInst1)
	rev := getRev(b.l.db)
	for _, pl := range plans {
		bs, nb := pl[0], pl[1]
		// pre-generate rows: they arrive decoded from the log
		rows := make([][]row, nb)
		for i := range rows {
			rows[i] = make([]row, bs)
			for j := range rows[i] {
				rows[i][j] = b.g.instRow(b.r.IntN(b.sz.inst), fmt.Sprintf("d%d", bs))
			}
		}
		var lat []time.Duration
		t0 := time.Now()
		for i := 0; i < nb; i++ {
			s := time.Now()
			tx, err := b.l.db.Begin()
			must(err)
			for _, r := range rows[i] {
				rev++
				w.put(tx, r, rev, r.vals[7].(string))
			}
			setRev(tx, rev)
			must(tx.Commit())
			lat = append(lat, time.Since(s))
		}
		el := time.Since(t0)
		st := summarize(lat)
		report("write layout=%s batch=%d batches=%d rows/s=%.0f batch_p50_ms=%s batch_p99_ms=%s batch_max_ms=%s wal=%s",
			b.l.name, bs, nb, float64(bs*nb)/el.Seconds(), ms(st.p50), ms(st.p99), ms(st.max), mib(fsize(b.path+"-wal")))
	}
	checkpoint(b.l.db)
	report("size after writes db=%s", mib(fsize(b.path)))
	b.tableSizes()
}

func (b *benchCtx) tableSizes() {
	// dbstat may not be compiled in; try it.
	rows, err := b.l.db.Query(`SELECT name, sum(pgsize) FROM dbstat GROUP BY name ORDER BY 2 DESC LIMIT 12`)
	if err != nil {
		report("dbstat unavailable: %v", err)
		return
	}
	defer rows.Close()
	var parts []string
	for rows.Next() {
		var n string
		var s int64
		rows.Scan(&n, &s)
		parts = append(parts, fmt.Sprintf("%s=%s", n, mib(s)))
	}
	report("largest: %s", strings.Join(parts, ", "))
}

type query struct {
	name string
	sql  string
	args func() []any
}

func (b *benchCtx) explain(name, q string, args []any) {
	if b.eqp == nil {
		return
	}
	fmt.Fprintf(b.eqp, "== %s (layout %s)\n%s\n", name, b.l.name, q)
	rows, err := b.reader.Query("EXPLAIN QUERY PLAN "+q, args...)
	if err != nil {
		fmt.Fprintf(b.eqp, "error: %v\n\n", err)
		return
	}
	defer rows.Close()
	for rows.Next() {
		var id, parent, notused int
		var detail string
		rows.Scan(&id, &parent, &notused, &detail)
		fmt.Fprintf(b.eqp, "  %d %d %s\n", id, parent, detail)
	}
	fmt.Fprintln(b.eqp)
}

func runQuery(db *sql.DB, q string, args []any) (int, int, error) {
	rows, err := db.Query(q, args...)
	if err != nil {
		return 0, 0, err
	}
	defer rows.Close()
	cols, _ := rows.Columns()
	n := 0
	vals := make([]any, len(cols))
	ptr := make([]any, len(cols))
	for i := range vals {
		ptr[i] = &vals[i]
	}
	for rows.Next() {
		rows.Scan(ptr...)
		n++
	}
	return n, len(cols), rows.Err()
}

// asofJoinCorrelated is the obvious form. Over a UNION ALL history view
// (one arm per partition) SQLite cannot push the correlated id term into the
// arms, so each subquery scans the whole view. Kept to measure the trap.
const asofJoinCorrelated = `SELECT i.id, i.node, n.zone, w.name
FROM hv_instance_r1 i
JOIN hv_node_r1 n ON n.id = i.node
  AND n.rev = (SELECT max(rev) FROM hv_node_r1 WHERE id = i.node AND rev <= ?2)
JOIN hv_workload_r1 w ON w.id = i.workload
  AND w.rev = (SELECT max(rev) FROM hv_workload_r1 WHERE id = i.workload AND rev <= ?2)
WHERE i.tenant = ?1
  AND i.rev = (SELECT max(rev) FROM hv_instance_r1 WHERE id = i.id AND rev <= ?2)
  AND i.op = 'put'`

// asofJoinSQL resolves each side as of R with row_number(); its filters are
// not correlated, so SQLite pushes them into every partition arm.
const asofJoinSQL = `WITH i AS MATERIALIZED (SELECT * FROM (SELECT id, op, node, workload, row_number() OVER (PARTITION BY id ORDER BY rev DESC) AS rn
            FROM hv_instance_r1 WHERE tenant = ?1 AND rev <= ?2) WHERE rn = 1 AND op = 'put'),
     n AS MATERIALIZED (SELECT * FROM (SELECT id, op, zone, row_number() OVER (PARTITION BY id ORDER BY rev DESC) AS rn
            FROM hv_node_r1 WHERE rev <= ?2) WHERE rn = 1 AND op = 'put'),
     w AS MATERIALIZED (SELECT * FROM (SELECT id, op, name, row_number() OVER (PARTITION BY id ORDER BY rev DESC) AS rn
            FROM hv_workload_r1 WHERE tenant = ?1 AND rev <= ?2) WHERE rn = 1 AND op = 'put')
SELECT i.id, i.node, n.zone, w.name FROM i CROSS JOIN n CROSS JOIN w WHERE n.id = i.node AND w.id = i.workload`

func (b *benchCtx) read() {
	maxRev := getRev(b.l.db)
	seedEnd := int64(b.sz.total)
	R := func() int64 { return seedEnd + b.r.Int64N(maxRev-seedEnd+1) }
	inst := func() string { return instID(b.r.IntN(b.sz.inst)) }
	ten := func() string { return fmt.Sprintf("t%03d", b.r.IntN(b.sz.tenants)) }
	qs := []query{
		{"point", `SELECT * FROM instance WHERE id = ?`, func() []any { return []any{inst()} }},
		{"point_asof", `SELECT * FROM hv_instance_r1 WHERE id = ?1 AND rev <= ?2 ORDER BY rev DESC LIMIT 1`, func() []any { return []any{inst(), R()} }},
		{"asof_join", asofJoinSQL, func() []any { return []any{ten(), R()} }},
		{"tenant_list", `SELECT id, node, cpu_milli FROM instance WHERE tenant = ?`, func() []any { return []any{ten()} }},
		{"by_node", `SELECT id, workload FROM instance WHERE node = ?`, func() []any { return []any{nodeID(b.r.IntN(b.sz.nodes))} }},
		{"nonindexed", `SELECT id, node FROM instance WHERE reason = ?`, func() []any { return []any{fmt.Sprintf("reason-%03d", b.r.IntN(1000))} }},
	}
	b.explain("asof_join_correlated", asofJoinCorrelated, []any{ten(), R()})
	if b.size != "5k" {
		// the trap: a few runs with a time limit
		var lat []time.Duration
		for i := 0; i < 3; i++ {
			ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
			s := time.Now()
			rows, err := b.reader.QueryContext(ctx, asofJoinCorrelated, ten(), R())
			if err == nil {
				for rows.Next() {
				}
				err = rows.Err()
				rows.Close()
			}
			cancel()
			lat = append(lat, time.Since(s))
			if err != nil {
				report("read layout=%s q=asof_join_correlated stopped after %s: %v", b.l.name, time.Since(s).Round(time.Millisecond), err)
				break
			}
		}
		st := summarize(lat)
		report("read layout=%s q=asof_join_correlated runs=%d p50_ms=%s max_ms=%s", b.l.name, st.n, ms(st.p50), ms(st.max))
	}
	for _, q := range qs {
		b.explain(q.name, q.sql, q.args())
		// warm once
		runQuery(b.reader, q.sql, q.args())
		var lat []time.Duration
		var nrows int
		for i := 0; i < b.runs; i++ {
			a := q.args()
			s := time.Now()
			n, _, err := runQuery(b.reader, q.sql, a)
			must(err)
			lat = append(lat, time.Since(s))
			nrows += n
		}
		st := summarize(lat)
		report("read layout=%s q=%s runs=%d p50_ms=%s p99_ms=%s max_ms=%s avg_rows=%.1f", b.l.name, q.name, st.n, ms(st.p50), ms(st.p99), ms(st.max), float64(nrows)/float64(st.n))
	}
}

// ---------- reader probe for DDL and migration ----------

type probeRes struct {
	at   time.Duration
	lat  time.Duration
	cols int
	err  error
}

type prober struct {
	stop chan struct{}
	wg   sync.WaitGroup
	mu   sync.Mutex
	res  []probeRes
	t0   time.Time
	wal  atomic.Int64
}

func startProber(db *sql.DB, path string, q string, args func() []any) *prober {
	p := &prober{stop: make(chan struct{}), t0: time.Now()}
	p.wg.Add(2)
	go func() {
		defer p.wg.Done()
		for {
			select {
			case <-p.stop:
				return
			default:
			}
			s := time.Now()
			_, nc, err := runQuery(db, q, args())
			r := probeRes{s.Sub(p.t0), time.Since(s), nc, err}
			p.mu.Lock()
			p.res = append(p.res, r)
			p.mu.Unlock()
			time.Sleep(2 * time.Millisecond)
		}
	}()
	go func() {
		defer p.wg.Done()
		t := time.NewTicker(20 * time.Millisecond)
		defer t.Stop()
		for {
			select {
			case <-p.stop:
				return
			case <-t.C:
				if s := fsize(path + "-wal"); s > p.wal.Load() {
					p.wal.Store(s)
				}
			}
		}
	}()
	return p
}

// finish summarizes reader results inside [txStart, txEnd] and after.
func (p *prober) finish(txStart, txEnd time.Time) string {
	time.Sleep(100 * time.Millisecond)
	close(p.stop)
	p.wg.Wait()
	a, c := txStart.Sub(p.t0), txEnd.Sub(p.t0)
	var during, after []time.Duration
	colsDuring, colsAfter := map[int]int{}, map[int]int{}
	errs := 0
	var firstErr error
	var firstAfter time.Duration = -1
	for _, r := range p.res {
		if r.err != nil {
			errs++
			if firstErr == nil {
				firstErr = r.err
			}
			continue
		}
		end := r.at + r.lat
		if r.at < c && end > a {
			during = append(during, r.lat)
			colsDuring[r.cols]++
		} else if r.at >= c {
			after = append(after, r.lat)
			colsAfter[r.cols]++
			if firstAfter < 0 {
				firstAfter = r.lat
			}
		}
	}
	sd, sa := summarize(during), summarize(after)
	s := fmt.Sprintf("reader: during n=%d p50=%sms max=%sms cols=%v | after n=%d first=%sms max=%sms cols=%v | errors=%d | wal_peak=%s",
		sd.n, ms(sd.p50), ms(sd.max), colsDuring, sa.n, ms(firstAfter), ms(sa.max), colsAfter, errs, mib(p.wal.Load()))
	if firstErr != nil {
		s += fmt.Sprintf(" first_err=%q", firstErr.Error())
	}
	return s
}

// ---------- DDL phase ----------

func (b *benchCtx) ddl() {
	rev := getRev(b.l.db)
	// 1. new kind with 100 objects in the same transaction
	kVol := kindDef{"volume", 1, []col{{"size_gib", "INTEGER", false}, {"node", "TEXT", true}, {"class", "TEXT", false}}}
	pr := startProber(b.reader, b.path, `SELECT * FROM instance WHERE id = ?`, func() []any { return []any{instID(b.r.IntN(b.sz.inst))} })
	time.Sleep(200 * time.Millisecond)
	s := time.Now()
	tx, err := b.l.db.Begin()
	must(err)
	b.l.createKind(tx, kVol, []int{1}, rev+1, true)
	w := b.l.newWriter(1)
	for i := 0; i < 100; i++ {
		rev++
		w.put(tx, row{kVol, fmt.Sprintf("v%04d", i), "t001", []any{int64(10 + i), nodeID(i % b.sz.nodes), "ssd"}}, rev, "")
	}
	setRev(tx, rev)
	ddlDone := time.Since(s)
	must(tx.Commit())
	e := time.Now()
	w.close()
	report("ddl layout=%s op=new_kind_with_100_objects tx_ms=%s (inside tx before commit %s) %s", b.l.name, ms(e.Sub(s)), ms(ddlDone), pr.finish(s, e))

	// 2. add an optional field to workload (logical kind revision 2; compatible)
	kWl2 := kindDef{"workload", 2, append(append([]col{}, kWorkload.cols...), col{"owner", "TEXT", false})}
	pr = startProber(b.reader, b.path, `SELECT * FROM workload WHERE id = ?`, func() []any { return []any{wlID(b.r.IntN(b.sz.workloads))} })
	time.Sleep(200 * time.Millisecond)
	s = time.Now()
	tx, _ = b.l.db.Begin()
	b.addOptional(tx, kWorkload, kWl2, rev+1)
	must(tx.Commit())
	e = time.Now()
	report("ddl layout=%s op=add_optional_field tx_ms=%s %s", b.l.name, ms(e.Sub(s)), pr.finish(s, e))

	// 3. add an index on an existing instance field (mem_mib)
	pr = startProber(b.reader, b.path, `SELECT * FROM instance WHERE id = ?`, func() []any { return []any{instID(b.r.IntN(b.sz.inst))} })
	time.Sleep(200 * time.Millisecond)
	s = time.Now()
	tx, _ = b.l.db.Begin()
	if b.l.generic() {
		exec(tx, `CREATE INDEX obj_instance_mem_mib ON obj(json_extract(f,'$.mem_mib')) WHERE kind='instance'`)
	} else {
		exec(tx, `CREATE INDEX k_instance_r1_mem_mib ON k_instance_r1(mem_mib)`)
	}
	must(tx.Commit())
	e = time.Now()
	report("ddl layout=%s op=index_existing_field(instance.mem_mib) tx_ms=%s %s", b.l.name, ms(e.Sub(s)), pr.finish(s, e))
	// schema reload cost: new connection, first query
	s = time.Now()
	r2 := openR(b.path)
	runQuery(r2, `SELECT * FROM instance WHERE id = ?`, []any{instID(1)})
	report("ddl layout=%s new_connection_first_query_ms=%s schema_objects=%d", b.l.name, ms(time.Since(s)), countSchema(b.l.db))
	r2.Close()
}

func countSchema(db *sql.DB) int {
	var n int
	db.QueryRow(`SELECT count(*) FROM sqlite_schema`).Scan(&n)
	return n
}

// addOptional: A alters the current table and the current history partition
// (old partitions keep the shape they were written in); B only redefines views.
func (b *benchCtx) addOptional(tx *sql.Tx, from, to kindDef, fromRev int64) {
	cj, _ := json.Marshal(to.colNames())
	exec(tx, `UPDATE kind_revs SET to_rev=? WHERE kind=? AND kind_rev=?`, fromRev-1, from.name, from.rev)
	exec(tx, `INSERT INTO kind_revs(kind, kind_rev, from_rev, cols) VALUES(?,?,?,?)`, to.name, to.rev, fromRev, string(cj))
	exec(tx, fmt.Sprintf(`DROP VIEW "%s"`, to.name))
	if !b.l.generic() {
		// The physical table stays k_workload_r1; kind_revs maps r2 onto it.
		exec(tx, `ALTER TABLE k_workload_r1 ADD COLUMN owner TEXT`)
		exec(tx, `ALTER TABLE h_workload_r1_p0001 ADD COLUMN owner TEXT`)
		exec(tx, `CREATE VIEW workload AS SELECT id, rev, tenant, name, owner FROM k_workload_r1`)
		exec(tx, `CREATE VIEW hv_workload_r2 AS SELECT id, rev, tenant, op, name, owner FROM h_workload_r1_p0001 WHERE rev >= `+fmt.Sprint(fromRev))
		return
	}
	exec(tx, fmt.Sprintf(`CREATE VIEW workload AS SELECT id, rev, tenant, %s FROM obj WHERE kind='workload' AND kind_rev IN (1,2)`, b.l.viewCols(to, "")))
	exec(tx, fmt.Sprintf(`CREATE VIEW hv_workload_r2 AS SELECT id, rev, tenant, op, %s FROM hist_p0001 WHERE kind='workload' AND kind_rev IN (1,2) AND rev >= %d`, b.l.viewCols(to, ""), fromRev))
}

// ---------- migration ----------

type instCur struct {
	id, tenant, wl, node, reason, actor, req string
	cpu, mem                                 int64
	facts                                    string
}

func (b *benchCtx) loadInstances() ([]instCur, map[string]string) {
	zones := map[string]string{}
	rows, err := b.l.db.Query(`SELECT id, zone FROM node`)
	must(err)
	for rows.Next() {
		var id, z string
		rows.Scan(&id, &z)
		zones[id] = z
	}
	rows.Close()
	rows, err = b.l.db.Query(`SELECT id, tenant, workload, node, cpu_milli, mem_mib, reason, facts, actor, req_id FROM instance ORDER BY id`)
	must(err)
	var out []instCur
	for rows.Next() {
		var c instCur
		must(rows.Scan(&c.id, &c.tenant, &c.wl, &c.node, &c.cpu, &c.mem, &c.reason, &c.facts, &c.actor, &c.req))
		out = append(out, c)
	}
	rows.Close()
	return out, zones
}

func (b *benchCtx) migrate(variant string) {
	rev := getRev(b.l.db)
	b.preMigRev = rev
	t0 := time.Now()
	var insts []instCur
	var zones map[string]string
	var rows []row
	if variant == "rows" {
		// leader evaluation: read current objects and compute r2 rows (not part of apply)
		insts, zones = b.loadInstances()
		for _, c := range insts {
			rows = append(rows, row{kInst2, c.id, c.tenant, []any{c.wl, c.node, zones[c.node], fmt.Sprintf("%dm", c.cpu), c.mem, c.reason, json.RawMessage(c.facts), "migration:instance-r2", c.req}})
		}
	}
	eval := time.Since(t0)
	pr := startProber(b.reader, b.path, `SELECT * FROM instance WHERE id = ?`, func() []any { return []any{instID(b.r.IntN(b.sz.inst))} })
	time.Sleep(300 * time.Millisecond)
	checkpoint(b.l.db)
	s := time.Now()
	tx, err := b.l.db.Begin()
	must(err)
	fromRev := rev + 1
	exec(tx, `UPDATE kind_revs SET to_rev=? WHERE kind='instance' AND kind_rev=1`, rev)
	n := 0
	if !b.l.generic() {
		b.l.createKind(tx, kInst2, []int{1}, fromRev, false)
		if variant == "rows" {
			w := b.l.newWriter(1)
			for _, r := range rows {
				rev++
				w.put(tx, r, rev, "")
				n++
			}
			w.close()
		} else {
			base := rev
			exec(tx, fmt.Sprintf(`INSERT INTO k_instance_r2(id, rev, tenant, workload, node, zone, cpu, mem_mib, explanation, facts, actor, req_id)
SELECT i.id, %d + row_number() OVER (ORDER BY i.id), i.tenant, i.workload, i.node, n.zone, i.cpu_milli || 'm', i.mem_mib, i.reason, i.facts, 'migration:instance-r2', i.req_id
FROM k_instance_r1 i JOIN k_node_r1 n ON n.id = i.node`, base))
			exec(tx, `INSERT INTO h_instance_r2_p0001(id, rev, tenant, op, workload, node, zone, cpu, mem_mib, explanation, facts, actor, req_id)
SELECT id, rev, tenant, 'put', workload, node, zone, cpu, mem_mib, explanation, facts, actor, req_id FROM k_instance_r2`)
			tx.QueryRow(`SELECT count(*), max(rev) FROM k_instance_r2`).Scan(&n, &rev)
		}
		b.l.indexKind(tx, kInst2, []int{1})
		exec(tx, `DROP TABLE k_instance_r1`)
	} else {
		if variant == "rows" {
			fv := "?"
			if b.l.jsonb() {
				fv = "jsonb(?)"
			}
			upd, err := tx.Prepare(`UPDATE obj SET kind_rev=2, rev=?, f=` + fv + ` WHERE kind='instance' AND kind_rev=1 AND id=?`)
			must(err)
			hst, err := tx.Prepare(`INSERT INTO hist_p0001(kind, kind_rev, id, rev, tenant, op, f) VALUES('instance', 2, ?, ?, ?, 'put', ` + fv + `)`)
			must(err)
			for _, r := range rows {
				rev++
				m := map[string]any{}
				for i, c := range r.k.cols {
					m[c.name] = r.vals[i]
				}
				f, _ := json.Marshal(m)
				_, err = upd.Exec(rev, string(f), r.id)
				must(err)
				_, err = hst.Exec(r.id, rev, r.tenant, string(f))
				must(err)
				n++
			}
		} else {
			base := rev
			conv := "json"
			if b.l.jsonb() {
				conv = "jsonb"
			}
			// a temp mapping keeps rev assignment deterministic
			exec(tx, `CREATE TEMP TABLE mig AS SELECT id, `+fmt.Sprint(base)+` + row_number() OVER (ORDER BY id) AS nrev FROM obj WHERE kind='instance' AND kind_rev=1`)
			exec(tx, fmt.Sprintf(`UPDATE obj SET kind_rev=2, rev=mig.nrev,
  f=%s_set(%s_remove(f, '$.cpu_milli', '$.reason'), '$.cpu', json_extract(f,'$.cpu_milli') || 'm', '$.explanation', json_extract(f,'$.reason'), '$.zone', (SELECT json_extract(n.f,'$.zone') FROM obj n WHERE n.kind='node' AND n.kind_rev=1 AND n.id=json_extract(obj.f,'$.node')), '$.actor', 'migration:instance-r2')
FROM mig WHERE obj.kind='instance' AND obj.kind_rev=1 AND obj.id=mig.id`, conv, conv))
			exec(tx, `INSERT INTO hist_p0001(kind, kind_rev, id, rev, tenant, op, f) SELECT kind, kind_rev, id, rev, tenant, 'put', f FROM obj WHERE kind='instance' AND kind_rev=2`)
			tx.QueryRow(`SELECT count(*), max(nrev) FROM mig`).Scan(&n, &rev)
			exec(tx, `DROP TABLE temp.mig`)
		}
		exec(tx, `DROP VIEW instance`)
		exec(tx, `INSERT INTO kind_revs(kind, kind_rev, from_rev, cols) VALUES('instance', 2, ?, ?)`, fromRev, `["workload","node","zone","cpu","mem_mib","explanation","facts","actor","req_id"]`)
		exec(tx, fmt.Sprintf(`CREATE VIEW instance AS SELECT id, rev, tenant, %s FROM obj WHERE kind='instance' AND kind_rev=2`, b.l.viewCols(kInst2, "")))
		exec(tx, fmt.Sprintf(`CREATE VIEW hv_instance_r2 AS SELECT id, rev, tenant, op, %s FROM hist_p0001 WHERE kind='instance' AND kind_rev=2`, b.l.viewCols(kInst2, "")))
	}
	setRev(tx, rev)
	beforeCommit := time.Since(s)
	walBefore := fsize(b.path + "-wal")
	must(tx.Commit())
	e := time.Now()
	b.postMigRev = rev
	report("mig layout=%s variant=%s objects=%d leader_eval_ms=%s apply_tx_ms=%s (commit %s) wal_at_commit=%s %s",
		b.l.name, variant, n, ms(eval), ms(e.Sub(s)), ms(e.Sub(s)-beforeCommit), mib(max(walBefore, fsize(b.path+"-wal"))), pr.finish(s, e))
	s = time.Now()
	checkpoint(b.l.db)
	report("mig layout=%s checkpoint_after_ms=%s db=%s", b.l.name, ms(time.Since(s)), mib(fsize(b.path)))
	b.digest()
}

func (b *benchCtx) digest() {
	rows, err := b.l.db.Query(`SELECT id, rev, tenant, workload, node, zone, cpu, mem_mib, explanation, actor FROM instance ORDER BY id`)
	must(err)
	defer rows.Close()
	h := uint64(1469598103934665603)
	n := 0
	for rows.Next() {
		var v [10]any
		p := make([]any, 10)
		for i := range p {
			p[i] = &v[i]
		}
		rows.Scan(p...)
		for _, x := range v {
			for _, c := range []byte(fmt.Sprint(x)) {
				h = (h ^ uint64(c)) * 1099511628211
			}
		}
		n++
	}
	report("mig layout=%s digest rows=%d fnv=%016x (revision-free fields would match across layouts only with equal rev assignment)", b.l.name, n, h)
}

// flush: does a schema change cost a warm reader its page cache?
func (b *benchCtx) flush() {
	scan := `SELECT count(*), sum(length(facts)) FROM instance`
	pt := `SELECT * FROM instance WHERE id = ?`
	t := func(q string, a ...any) time.Duration { s := time.Now(); _, _, err := runQuery(b.reader, q, a); must(err); return time.Since(s) }
	t(scan)
	warmScan := t(scan)
	warmPt := t(pt, instID(1))
	for _, ddl := range []string{`INSERT INTO meta(k, v) VALUES('x', 1) ON CONFLICT(k) DO UPDATE SET v = v + 1`, `CREATE TABLE flush_probe(a)`} {
		exec(b.l.db, ddl)
		p1 := t(pt, instID(2))
		p2 := t(pt, instID(3))
		sc := t(scan)
		report("flush layout=%s after %q: first point %sms, second point %sms, instance scan %sms (warm scan %sms, warm point %sms)", b.l.name, ddl, ms(p1), ms(p2), ms(sc), ms(warmScan), ms(warmPt))
		t(scan)
	}
}
