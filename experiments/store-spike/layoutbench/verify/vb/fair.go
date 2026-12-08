package main

import (
	"fmt"
	"math/rand/v2"
	"time"
)

// fairPrep adds, on copies of the B and BJ seeds: a VIRTUAL generated column for reason (the only kind
// ALTER TABLE can add), and in B a rebuilt copy of obj with STORED generated columns for reason, node and
// cpu_milli (what a table rebuild buys), indexed like obj.
func fairPrep(bdb, bjdb string) {
	for _, p := range []string{bdb, bjdb} {
		db := open(p, 262144, 0, "")
		s := time.Now()
		ex(db, `ALTER TABLE obj ADD COLUMN v_reason AS (json_extract(f,'$.reason')) VIRTUAL`)
		report("fairprep %s add virtual column %s", p, time.Since(s).Round(time.Millisecond))
		if p == bdb {
			s = time.Now()
			ex(db, `CREATE TABLE obj_s(kind TEXT NOT NULL, kind_rev INTEGER NOT NULL, id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, f TEXT NOT NULL,
  s_reason TEXT AS (json_extract(f,'$.reason')) STORED, s_node TEXT AS (json_extract(f,'$.node')) STORED, s_cpu INTEGER AS (json_extract(f,'$.cpu_milli')) STORED,
  PRIMARY KEY(kind, kind_rev, id))`)
			ex(db, `INSERT INTO obj_s(kind, kind_rev, id, rev, tenant, f) SELECT kind, kind_rev, id, rev, tenant, f FROM obj ORDER BY rowid`)
			ex(db, `CREATE INDEX obj_s_kind_tenant ON obj_s(kind, tenant)`)
			ex(db, `ANALYZE obj_s`)
			report("fairprep %s stored-column copy of obj %s", p, time.Since(s).Round(time.Millisecond))
		}
		ex(db, `PRAGMA wal_checkpoint(TRUNCATE)`)
		db.Close()
	}
}

// fair times the non-indexed filter and the tenant list, decomposed: the scan alone, the scan reading f,
// the json_extract filter, a VIRTUAL generated column, a STORED generated column.
func fair(adb, bdb, bjdb string, runs int) {
	r := rand.New(rand.NewPCG(5, 6))
	reason := func() []any { return []any{fmt.Sprintf("reason-%03d", r.IntN(1000))} }
	ten := func() []any { return []any{fmt.Sprintf("t%03d", r.IntN(500))} }
	none := func() []any { return nil }
	type qq struct {
		name, sql string
		args      func() []any
		n         int
	}
	sets := []struct {
		l, p string
		qs   []qq
	}{
		{"A", adb, []qq{
			{"nonindexed (view)", `SELECT id, node FROM instance WHERE reason = ?`, reason, runs},
			{"scan reading every row: max(rev)", `SELECT max(rev) FROM k_instance_r1`, none, runs},
			{"scan reading reason: count(reason)", `SELECT count(reason) FROM k_instance_r1`, none, runs},
			{"tenant_list (view)", `SELECT id, node, cpu_milli FROM instance WHERE tenant = ?`, ten, 200},
		}},
		{"B", bdb, []qq{
			{"nonindexed (view)", `SELECT id, node FROM instance WHERE reason = ?`, reason, runs},
			{"scan only: count(*) via the (kind,kind_rev,id) key", `SELECT count(*) FROM obj WHERE kind='instance' AND kind_rev=1`, none, runs},
			{"scan reading every row: max(rev)", `SELECT max(rev) FROM obj WHERE kind='instance' AND kind_rev=1`, none, runs},
			{"scan + json_extract(reason) per row", `SELECT count(json_extract(f,'$.reason')) FROM obj WHERE kind='instance' AND kind_rev=1`, none, runs},
			{"nonindexed via VIRTUAL generated column", `SELECT id, json_extract(f,'$.node') FROM obj WHERE kind='instance' AND kind_rev=1 AND v_reason = ?`, reason, runs},
			{"nonindexed via STORED generated column (rebuilt table)", `SELECT id, s_node FROM obj_s WHERE kind='instance' AND kind_rev=1 AND s_reason = ?`, reason, runs},
			{"tenant_list (view)", `SELECT id, node, cpu_milli FROM instance WHERE tenant = ?`, ten, 200},
			{"tenant_list, rows only: max(rev)", `SELECT max(rev) FROM obj WHERE kind='instance' AND kind_rev=1 AND tenant = ?`, ten, 200},
			{"tenant_list via STORED generated columns", `SELECT id, s_node, s_cpu FROM obj_s WHERE kind='instance' AND kind_rev=1 AND tenant = ?`, ten, 200},
		}},
		{"BJ", bjdb, []qq{
			{"nonindexed (view)", `SELECT id, node FROM instance WHERE reason = ?`, reason, runs},
			{"scan only: count(*) via the (kind,kind_rev,id) key", `SELECT count(*) FROM obj WHERE kind='instance' AND kind_rev=1`, none, runs},
			{"scan reading every row: max(rev)", `SELECT max(rev) FROM obj WHERE kind='instance' AND kind_rev=1`, none, runs},
			{"nonindexed via VIRTUAL generated column", `SELECT id, json_extract(f,'$.node') FROM obj WHERE kind='instance' AND kind_rev=1 AND v_reason = ?`, reason, runs},
			{"tenant_list (view)", `SELECT id, node, cpu_milli FROM instance WHERE tenant = ?`, ten, 200},
		}},
	}
	for _, set := range sets {
		db := open(set.p, 1048576, 0, "&_pragma=query_only(1)")
		w := warm(db)
		report("fair layout=%s warm=%s", set.l, w.Round(time.Millisecond))
		for _, q := range set.qs {
			var plan []string
			rows, err := db.Query("EXPLAIN QUERY PLAN "+q.sql, q.args()...)
			must(err)
			for rows.Next() {
				var a, b, c int
				var d string
				rows.Scan(&a, &b, &c, &d)
				plan = append(plan, d)
			}
			rows.Close()
			tq(db, q.sql, q.args()...)
			var lat []time.Duration
			for i := 0; i < q.n; i++ {
				lat = append(lat, tq(db, q.sql, q.args()...))
			}
			report("fair layout=%s q=%q %v plan=%q", set.l, q.name, sum(lat), plan)
		}
		db.Close()
	}
}
