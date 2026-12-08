package main

import (
	"database/sql"
	"encoding/json"
	"fmt"
	"math/rand/v2"
	"os"
	"time"
)

// cluster: tenant-leading clustered variants (WITHOUT ROWID, PRIMARY KEY
// starting with tenant) against the rowid tables used elsewhere, for both
// layouts. Asked for after the query-security red team found that rows of
// different tenants sharing pages leak timing.
//
//   A   rowid table, id primary key (as in the main comparison)
//   AC  WITHOUT ROWID, PRIMARY KEY(tenant, id); extra unique index on id
//   B   generic obj rowid table, PRIMARY KEY(kind, id)
//   BC  generic obj WITHOUT ROWID, PRIMARY KEY(kind, tenant, id); extra index on (kind, id)

var clusterDDL = map[string][]string{
	"A": {
		`CREATE TABLE inst(id TEXT PRIMARY KEY, rev INTEGER, tenant TEXT, workload TEXT, node TEXT, cpu_milli INTEGER, mem_mib INTEGER, reason TEXT, facts TEXT, actor TEXT, req_id TEXT)`,
		`CREATE INDEX inst_tenant ON inst(tenant)`,
		`CREATE INDEX inst_node ON inst(node)`,
		`CREATE TABLE hist(id TEXT, rev INTEGER, tenant TEXT, op TEXT, workload TEXT, node TEXT, cpu_milli INTEGER, mem_mib INTEGER, reason TEXT, facts TEXT, actor TEXT, req_id TEXT, PRIMARY KEY(id, rev))`,
		`CREATE INDEX hist_tenant ON hist(tenant, rev)`,
		`CREATE TABLE filler(id TEXT PRIMARY KEY, rev INTEGER, tenant TEXT, body TEXT)`,
		`CREATE VIEW instance AS SELECT id, rev, tenant, workload, node, cpu_milli, mem_mib, reason, facts, actor, req_id FROM inst`,
		`CREATE VIEW hv_instance AS SELECT * FROM hist`,
	},
	"AC": {
		`CREATE TABLE inst(tenant TEXT, id TEXT, rev INTEGER, workload TEXT, node TEXT, cpu_milli INTEGER, mem_mib INTEGER, reason TEXT, facts TEXT, actor TEXT, req_id TEXT, PRIMARY KEY(tenant, id)) WITHOUT ROWID`,
		`CREATE UNIQUE INDEX inst_id ON inst(id)`,
		`CREATE INDEX inst_node ON inst(node)`,
		`CREATE TABLE hist(tenant TEXT, id TEXT, rev INTEGER, op TEXT, workload TEXT, node TEXT, cpu_milli INTEGER, mem_mib INTEGER, reason TEXT, facts TEXT, actor TEXT, req_id TEXT, PRIMARY KEY(tenant, id, rev)) WITHOUT ROWID`,
		`CREATE INDEX hist_id ON hist(id, rev)`,
		`CREATE TABLE filler(tenant TEXT, id TEXT, rev INTEGER, body TEXT, PRIMARY KEY(tenant, id)) WITHOUT ROWID`,
		`CREATE VIEW instance AS SELECT id, rev, tenant, workload, node, cpu_milli, mem_mib, reason, facts, actor, req_id FROM inst`,
		`CREATE VIEW hv_instance AS SELECT id, rev, tenant, op, workload, node, cpu_milli, mem_mib, reason, facts, actor, req_id FROM hist`,
	},
	"B": {
		`CREATE TABLE obj(kind TEXT, id TEXT, rev INTEGER, tenant TEXT, f TEXT, PRIMARY KEY(kind, id))`,
		`CREATE INDEX obj_tenant ON obj(kind, tenant)`,
		`CREATE INDEX obj_instance_node ON obj(json_extract(f,'$.node')) WHERE kind='instance'`,
		`CREATE TABLE hist(kind TEXT, id TEXT, rev INTEGER, tenant TEXT, op TEXT, f TEXT, PRIMARY KEY(kind, id, rev))`,
		`CREATE INDEX hist_tenant ON hist(kind, tenant, rev)`,
	},
	"BC": {
		`CREATE TABLE obj(kind TEXT, tenant TEXT, id TEXT, rev INTEGER, f TEXT, PRIMARY KEY(kind, tenant, id)) WITHOUT ROWID`,
		`CREATE UNIQUE INDEX obj_id ON obj(kind, id)`,
		`CREATE INDEX obj_instance_node ON obj(json_extract(f,'$.node')) WHERE kind='instance'`,
		`CREATE TABLE hist(kind TEXT, tenant TEXT, id TEXT, rev INTEGER, op TEXT, f TEXT, PRIMARY KEY(kind, tenant, id, rev)) WITHOUT ROWID`,
		`CREATE INDEX hist_id ON hist(kind, id, rev)`,
	},
}

const bView = `CREATE VIEW instance AS SELECT id, rev, tenant, json_extract(f,'$.workload') AS workload, json_extract(f,'$.node') AS node,
  json_extract(f,'$.cpu_milli') AS cpu_milli, json_extract(f,'$.mem_mib') AS mem_mib, json_extract(f,'$.reason') AS reason,
  json_extract(f,'$.facts') AS facts, json_extract(f,'$.actor') AS actor, json_extract(f,'$.req_id') AS req_id FROM obj WHERE kind='instance'`
const bHView = `CREATE VIEW hv_instance AS SELECT id, rev, tenant, op, json_extract(f,'$.workload') AS workload, json_extract(f,'$.node') AS node,
  json_extract(f,'$.cpu_milli') AS cpu_milli, json_extract(f,'$.mem_mib') AS mem_mib, json_extract(f,'$.reason') AS reason,
  json_extract(f,'$.facts') AS facts, json_extract(f,'$.actor') AS actor, json_extract(f,'$.req_id') AS req_id FROM hist WHERE kind='instance'`

type cdb struct {
	v                       string
	db                      *sql.DB
	putI, putH, putF, putFH *sql.Stmt
}

func openCluster(path, v string) *cdb {
	for _, s := range []string{"", "-wal", "-shm"} {
		os.Remove(path + s)
	}
	c := &cdb{v: v, db: openW(path)}
	for _, s := range clusterDDL[v] {
		exec(c.db, s)
	}
	generic := v == "B" || v == "BC"
	if generic {
		exec(c.db, bView)
		exec(c.db, bHView)
	}
	exec(c.db, `CREATE TABLE requests(req_id TEXT PRIMARY KEY, rev INTEGER)`)
	p := func(q string) *sql.Stmt { s, err := c.db.Prepare(q); must(err); return s }
	switch v {
	case "A":
		c.putI = p(`INSERT INTO inst VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET rev=excluded.rev, node=excluded.node, cpu_milli=excluded.cpu_milli, mem_mib=excluded.mem_mib, reason=excluded.reason, facts=excluded.facts, req_id=excluded.req_id`)
		c.putH = p(`INSERT INTO hist VALUES(?,?,?,'put',?,?,?,?,?,?,?,?)`)
		c.putF = p(`INSERT INTO filler VALUES(?,?,?,?)`)
	case "AC":
		c.putI = p(`INSERT INTO inst VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(tenant, id) DO UPDATE SET rev=excluded.rev, node=excluded.node, cpu_milli=excluded.cpu_milli, mem_mib=excluded.mem_mib, reason=excluded.reason, facts=excluded.facts, req_id=excluded.req_id`)
		c.putH = p(`INSERT INTO hist VALUES(?,?,?,'put',?,?,?,?,?,?,?,?)`)
		c.putF = p(`INSERT INTO filler VALUES(?,?,?,?)`)
	case "B":
		c.putI = p(`INSERT INTO obj VALUES('instance',?,?,?,?) ON CONFLICT(kind, id) DO UPDATE SET rev=excluded.rev, f=excluded.f`)
		c.putH = p(`INSERT INTO hist VALUES('instance',?,?,?,'put',?)`)
		c.putF = p(`INSERT INTO obj VALUES('filler',?,?,?,?)`)
		c.putFH = p(`INSERT INTO hist VALUES('filler',?,?,?,'put',?)`)
	case "BC":
		c.putI = p(`INSERT INTO obj VALUES('instance',?,?,?,?) ON CONFLICT(kind, tenant, id) DO UPDATE SET rev=excluded.rev, f=excluded.f`)
		c.putH = p(`INSERT INTO hist VALUES('instance',?,?,?,'put',?)`)
		c.putF = p(`INSERT INTO obj VALUES('filler',?,?,?,?)`)
		c.putFH = p(`INSERT INTO hist VALUES('filler',?,?,?,'put',?)`)
	}
	return c
}

func (c *cdb) put(tx *sql.Tx, r row, rev int64, req string) {
	v := r.vals
	facts := string(v[5].(json.RawMessage))
	var err error
	switch c.v {
	case "A":
		_, err = tx.Stmt(c.putI).Exec(r.id, rev, r.tenant, v[0], v[1], v[2], v[3], v[4], facts, v[6], v[7])
		must(err)
		_, err = tx.Stmt(c.putH).Exec(r.id, rev, r.tenant, v[0], v[1], v[2], v[3], v[4], facts, v[6], v[7])
	case "AC":
		_, err = tx.Stmt(c.putI).Exec(r.tenant, r.id, rev, v[0], v[1], v[2], v[3], v[4], facts, v[6], v[7])
		must(err)
		_, err = tx.Stmt(c.putH).Exec(r.tenant, r.id, rev, v[0], v[1], v[2], v[3], v[4], facts, v[6], v[7])
	default:
		m := map[string]any{}
		for i, col := range kInst1.cols {
			m[col.name] = v[i]
		}
		f, _ := json.Marshal(m)
		if c.v == "B" {
			_, err = tx.Stmt(c.putI).Exec(r.id, rev, r.tenant, string(f))
			must(err)
			_, err = tx.Stmt(c.putH).Exec(r.id, rev, r.tenant, string(f))
		} else {
			_, err = tx.Stmt(c.putI).Exec(r.tenant, r.id, rev, string(f))
			must(err)
			_, err = tx.Stmt(c.putH).Exec(r.tenant, r.id, rev, string(f))
		}
	}
	must(err)
	if req != "" {
		_, err = tx.Exec(`INSERT INTO requests VALUES(?,?)`, req, rev)
		must(err)
	}
}

func (c *cdb) filler(tx *sql.Tx, id, tenant, body string, rev int64) {
	var err error
	switch c.v {
	case "A":
		_, err = tx.Stmt(c.putF).Exec(id, rev, tenant, body)
	case "AC":
		_, err = tx.Stmt(c.putF).Exec(tenant, id, rev, body)
	case "B":
		_, err = tx.Stmt(c.putF).Exec(id, rev, tenant, `{"body":"`+body+`"}`)
		must(err)
		_, err = tx.Stmt(c.putFH).Exec(id, rev, tenant, `{"body":"`+body+`"}`)
	case "BC":
		_, err = tx.Stmt(c.putF).Exec(tenant, id, rev, `{"body":"`+body+`"}`)
		must(err)
		_, err = tx.Stmt(c.putFH).Exec(tenant, id, rev, `{"body":"`+body+`"}`)
	}
	must(err)
}

func timeRuns(db *sql.DB, n int, q string, args func() []any) (stats, float64) {
	var lat []time.Duration
	rows := 0
	for i := 0; i < n; i++ {
		s := time.Now()
		k, _, err := runQuery(db, q, args())
		must(err)
		lat = append(lat, time.Since(s))
		rows += k
	}
	return summarize(lat), float64(rows) / float64(n)
}

func clusterBench(dir string, variants []string, ninst, tenants int) {
	must(os.MkdirAll(dir, 0o755))
	for _, v := range variants {
		// ---- red-team shape: tenant t1's 50,000 rows, alone or interleaved 1:1 with t2's ----
		for _, inter := range []bool{false, true} {
			path := fmt.Sprintf("%s/inter-%s-%v.db", dir, v, inter)
			c := openCluster(path, v)
			g := newGen(sizeDef{100, 1000, 50000, 0, 2}, 3)
			tx, _ := c.db.Begin()
			rev := int64(0)
			for i := 0; i < 50000; i++ {
				r := g.instRow(i, "s")
				r.tenant = "t1"
				rev++
				c.put(tx, r, rev, "")
				if inter {
					r2 := g.instRow(i, "s")
					r2.id, r2.tenant = fmt.Sprintf("x%06d", i), "t2"
					rev++
					c.put(tx, r2, rev, "")
				}
				if i%5000 == 4999 {
					must(tx.Commit())
					tx, _ = c.db.Begin()
				}
			}
			must(tx.Commit())
			checkpoint(c.db)
			q := `SELECT * FROM instance WHERE tenant = 't1'`
			rd := openR(path)
			runQuery(rd, q, nil)
			warmS, n := timeRuns(rd, 20, q, func() []any { return nil })
			rd.Close()
			// cold SQLite cache: a fresh connection per run (the OS cache may still hold the file)
			var cold []time.Duration
			for i := 0; i < 5; i++ {
				r := openR(path)
				s := time.Now()
				runQuery(r, q, nil)
				cold = append(cold, time.Since(s))
				r.Close()
			}
			cs := summarize(cold)
			report("cluster layout=%s interleaved=%v t1_rows=%.0f warm p50_ms=%s p99_ms=%s | fresh connection p50_ms=%s max_ms=%s | file=%s",
				v, inter, n, ms(warmS.p50), ms(warmS.p99), ms(cs.p50), ms(cs.max), mib(fsize(path)))
			c.db.Close()
		}
		// ---- envelope: instances and filler arriving in random tenant order ----
		path := fmt.Sprintf("%s/env-%s.db", dir, v)
		c := openCluster(path, v)
		g := newGen(sizeDef{5000, 10000, ninst, 0, tenants}, 11)
		r := rand.New(rand.NewPCG(5, 5))
		order := r.Perm(ninst * 2)
		s := time.Now()
		tx, _ := c.db.Begin()
		rev := int64(0)
		for k, o := range order {
			rev++
			if o < ninst {
				c.put(tx, g.instRow(o, "seed"), rev, "")
			} else {
				c.filler(tx, fmt.Sprintf("f%07d", o), fmt.Sprintf("t%03d", r.IntN(tenants)), g.pad[:250+r.IntN(30)], rev)
			}
			if k%20000 == 19999 {
				must(tx.Commit())
				tx, _ = c.db.Begin()
			}
		}
		must(tx.Commit())
		seedT := time.Since(s)
		exec(c.db, "ANALYZE")
		checkpoint(c.db)
		report("cluster layout=%s seed %d instances + %d filler in random order: %s (%.0f rows/s) file=%s", v, ninst, ninst, seedT.Round(time.Millisecond), float64(2*ninst)/seedT.Seconds(), mib(fsize(path)))
		warm(c.db)
		for _, bs := range [][2]int{{1, 2000}, {100, 200}, {2000, 30}} {
			var lat []time.Duration
			t0 := time.Now()
			for b := 0; b < bs[1]; b++ {
				rows := make([]row, bs[0])
				for j := range rows {
					rows[j] = g.instRow(r.IntN(ninst), "d")
				}
				st := time.Now()
				tx, _ := c.db.Begin()
				for _, rr := range rows {
					rev++
					c.put(tx, rr, rev, rr.vals[7].(string))
				}
				must(tx.Commit())
				lat = append(lat, time.Since(st))
			}
			sm := summarize(lat)
			report("cluster layout=%s write batch=%d rows/s=%.0f batch_p50_ms=%s batch_p99_ms=%s", v, bs[0], float64(bs[0]*bs[1])/time.Since(t0).Seconds(), ms(sm.p50), ms(sm.p99))
		}
		checkpoint(c.db)
		rd := openR(path)
		warm(rd)
		inst := func() int { return r.IntN(ninst) }
		tenOf := func(i int) string { return tenantOfWl(i%10000, tenants) }
		R := rev
		qs := []struct {
			name, q string
			n       int
			args    func() []any
		}{
			{"point (tenant, id)", `SELECT * FROM instance WHERE tenant = ? AND id = ?`, 200, func() []any { i := inst(); return []any{tenOf(i), instID(i)} }},
			{"point by id only (admin)", `SELECT * FROM instance WHERE id = ?`, 200, func() []any { return []any{instID(inst())} }},
			{"point as-of (tenant, id, rev)", `SELECT * FROM hv_instance WHERE tenant = ? AND id = ? AND rev <= ? ORDER BY rev DESC LIMIT 1`, 200, func() []any { i := inst(); return []any{tenOf(i), instID(i), R - r.Int64N(100000)} }},
			{"tenant list (all columns)", `SELECT * FROM instance WHERE tenant = ?`, 200, func() []any { return []any{fmt.Sprintf("t%03d", r.IntN(tenants))} }},
			{"by node, all tenants (admin)", `SELECT id, tenant FROM instance WHERE node = ?`, 200, func() []any { return []any{nodeID(r.IntN(5000))} }},
			{"count by node, all tenants (admin scan)", `SELECT node, count(*) FROM instance GROUP BY node`, 10, func() []any { return nil }},
		}
		for _, q := range qs {
			st, n := timeRuns(rd, q.n, q.q, q.args)
			report("cluster layout=%s q=%q runs=%d p50_ms=%s p99_ms=%s avg_rows=%.1f", v, q.name, q.n, ms(st.p50), ms(st.p99), n)
		}
		rd.Close()
		// move objects between tenants: the current row changes tenant; history stays where it was written
		var mv []time.Duration
		for b := 0; b < 10; b++ {
			st := time.Now()
			tx, _ := c.db.Begin()
			for j := 0; j < 100; j++ {
				i := inst()
				rev++
				var res sql.Result
				var err error
				if c.v == "A" || c.v == "AC" {
					res, err = tx.Exec(`UPDATE inst SET tenant = 'moved', rev = ? WHERE id = ?`, rev, instID(i))
				} else {
					res, err = tx.Exec(`UPDATE obj SET tenant = 'moved', rev = ? WHERE kind = 'instance' AND id = ?`, rev, instID(i))
				}
				must(err)
				if k, _ := res.RowsAffected(); k != 1 {
					rev-- // already moved
				}
			}
			must(tx.Commit())
			mv = append(mv, time.Since(st))
		}
		ms2 := summarize(mv)
		report("cluster layout=%s move 100 objects to another tenant per tx: p50_ms=%s p99_ms=%s (history rows stay under the old tenant)", v, ms(ms2.p50), ms(ms2.p99))
		c.db.Close()
	}
}
