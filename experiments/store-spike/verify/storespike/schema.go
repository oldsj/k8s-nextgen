package main

import (
	"database/sql"
	"fmt"
	"math/rand"
	"strings"
)

type colDef struct{ name, typ string }

// Layout A: one typed table per kind revision. Columns after (id, rev).
var kindCols = map[string][]colDef{
	"instance/1": {{"tenant", "TEXT"}, {"workload", "TEXT"}, {"node", "TEXT"}, {"cpu_milli", "INTEGER"}, {"mem_mib", "INTEGER"}, {"reason", "TEXT"}, {"facts", "TEXT"}, {"actor", "TEXT"}, {"req_id", "TEXT"}},
	"instance/2": {{"tenant", "TEXT"}, {"workload", "TEXT"}, {"node", "TEXT"}, {"zone", "TEXT"}, {"cpu", "TEXT"}, {"mem_mib", "INTEGER"}, {"explanation", "TEXT"}, {"facts", "TEXT"}, {"actor", "TEXT"}, {"req_id", "TEXT"}},
	"node/1":     {{"zone", "TEXT"}, {"cpu", "INTEGER"}, {"mem", "INTEGER"}},
	"workload/1": {{"tenant", "TEXT"}, {"name", "TEXT"}},
	"scale/1":    {{"tenant", "TEXT"}, {"count", "INTEGER"}, {"reason", "TEXT"}, {"facts", "TEXT"}, {"actor", "TEXT"}, {"req_id", "TEXT"}},
	"filler/1":   {{"tenant", "TEXT"}, {"body", "TEXT"}},
}

var kindIndexes = map[string][]string{
	"instance/1": {"tenant", "node", "workload"},
	"instance/2": {"tenant", "node", "workload"},
	"workload/1": {"tenant"},
	"scale/1":    {"tenant"},
	"filler/1":   {"tenant"},
}

func curTable(kind string, rev int) string { return fmt.Sprintf("k_%s_r%d", kind, rev) }
func histTable(kind string, rev int, p uint64) string {
	return fmt.Sprintf("h_%s_r%d_p%04d", kind, rev, p)
}

func colsOf(kind string, rev int) []colDef {
	c, ok := kindCols[fmt.Sprintf("%s/%d", kind, rev)]
	if !ok {
		panic("unknown kind " + kind)
	}
	return c
}

func colList(kind string, rev int) string {
	var s []string
	for _, c := range colsOf(kind, rev) {
		s = append(s, c.name)
	}
	return strings.Join(s, ",")
}

func tableDDL(name, kind string, rev int, hist bool) []string {
	var cols []string
	cols = append(cols, "id TEXT NOT NULL", "rev INTEGER NOT NULL")
	for _, c := range colsOf(kind, rev) {
		cols = append(cols, c.name+" "+c.typ)
	}
	var out []string
	if hist {
		cols = append(cols, "PRIMARY KEY(id, rev)")
		out = append(out, fmt.Sprintf("CREATE TABLE IF NOT EXISTS %s(%s)", name, strings.Join(cols, ", ")))
		if hasCol(kind, rev, "tenant") {
			out = append(out, fmt.Sprintf("CREATE INDEX IF NOT EXISTS %s_tenant_rev ON %s(tenant, rev)", name, name))
		}
	} else {
		cols[0] = "id TEXT PRIMARY KEY"
		out = append(out, fmt.Sprintf("CREATE TABLE IF NOT EXISTS %s(%s)", name, strings.Join(cols, ", ")))
		for _, ix := range kindIndexes[fmt.Sprintf("%s/%d", kind, rev)] {
			out = append(out, fmt.Sprintf("CREATE INDEX IF NOT EXISTS %s_%s ON %s(%s)", name, ix, name, ix))
		}
	}
	return out
}

func hasCol(kind string, rev int, col string) bool {
	for _, c := range colsOf(kind, rev) {
		if c.name == col {
			return true
		}
	}
	return false
}

type execer interface {
	Exec(q string, args ...any) (sql.Result, error)
}

func mustExec(db execer, q string, args ...any) {
	if _, err := db.Exec(q, args...); err != nil {
		panic(fmt.Sprintf("%v: %s", err, q))
	}
}

func createSchema(db execer) {
	for _, q := range []string{
		`CREATE TABLE IF NOT EXISTS kind_revs(kind TEXT, kind_rev INTEGER, from_rev INTEGER, to_rev INTEGER, columns TEXT, PRIMARY KEY(kind, kind_rev))`,
		`CREATE TABLE IF NOT EXISTS partitions(kind TEXT, kind_rev INTEGER, p INTEGER, from_rev INTEGER, to_rev INTEGER, PRIMARY KEY(kind, kind_rev, p))`,
		`CREATE TABLE IF NOT EXISTS requests(req_id TEXT PRIMARY KEY, rev INTEGER) WITHOUT ROWID`,
		`CREATE INDEX IF NOT EXISTS requests_rev ON requests(rev)`,
		`CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v)`,
	} {
		mustExec(db, q)
	}
	for _, kr := range []struct {
		k string
		r int
	}{{"instance", 1}, {"instance", 2}, {"node", 1}, {"workload", 1}, {"scale", 1}, {"filler", 1}} {
		for _, q := range tableDDL(curTable(kr.k, kr.r), kr.k, kr.r, false) {
			mustExec(db, q)
		}
		if kr.r == 1 {
			mustExec(db, `INSERT OR REPLACE INTO kind_revs VALUES(?,?,0,NULL,?)`, kr.k, kr.r, colList(kr.k, kr.r))
		}
	}
	mustExec(db, `INSERT OR REPLACE INTO meta VALUES('applied_index', 0)`)
}

// Envelope sizes.
type envelope struct {
	nodes, workloads, instances, total, tenants int
}

var envelopes = map[string]envelope{
	"homelab": {100, 300, 3000, 20000, 5},
	"5k":      {5000, 10000, 150000, 1000000, 50},
}

func nodeID(i int) string     { return fmt.Sprintf("n-%05d", i) }
func workloadID(i int) string { return fmt.Sprintf("w-%05d", i) }
func instanceID(i int) string { return fmt.Sprintf("i-%06d", i) }
func scaleID(i int) string    { return fmt.Sprintf("s-%05d", i) }
func tenantID(i int) string   { return fmt.Sprintf("t-%03d", i) }
func zoneOf(node int) string  { return fmt.Sprintf("z%d", node%3) }

func (e envelope) instWorkload(i int) int { return i % e.workloads }
func (e envelope) wlTenant(w int) int     { return w % e.tenants }

const hexd = "0123456789abcdef"

// facts returns about 700 bytes of JSON-ish copied facts.
func facts(r *rand.Rand) string {
	var b strings.Builder
	b.Grow(720)
	fmt.Fprintf(&b, `{"cpu_free":%d,"mem_free":%d,"pods":%d,"labels":{"rack":"r%d","pool":"p%d"},"pad":"`, r.Intn(64000), r.Intn(262144), r.Intn(200), r.Intn(40), r.Intn(8))
	for b.Len() < 698 {
		b.WriteByte(hexd[r.Intn(16)])
	}
	b.WriteString(`"}`)
	return b.String()
}

func body(r *rand.Rand, n int) string {
	bs := make([]byte, n)
	for i := range bs {
		bs[i] = hexd[r.Intn(16)]
	}
	return string(bs)
}
