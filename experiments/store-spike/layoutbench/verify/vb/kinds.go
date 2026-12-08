package main

import (
	"database/sql"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"modernc.org/sqlite"
)

// Kinds as the author's schemaBench builds them: six fields, a and b indexed.
// A: current table k_<kind>_r<rev> with indexes on tenant, a, b (three) and one history table per partition
// (PRIMARY KEY(id, rev), index (tenant, rev)), a current view and a history view.
// B: two partial expression indexes on obj per kind, a current view and a history view.
var noWrites, noViews bool

var kcols = []string{"a", "b", "c", "d", "e", "g"}

func kname(i int) string { return fmt.Sprintf("kind%05d", i) }

func pn(p int) string { return fmt.Sprintf("p%04d", p) }

func baseDDL(tx *sql.Tx, layout string, parts int) {
	ex(tx, `CREATE TABLE kind_revs(kind TEXT, kind_rev INTEGER, from_rev INTEGER, to_rev INTEGER, cols TEXT, PRIMARY KEY(kind, kind_rev))`)
	ex(tx, `CREATE TABLE meta(k TEXT PRIMARY KEY, v INTEGER)`)
	if layout != "A" {
		ex(tx, `CREATE TABLE obj(kind TEXT NOT NULL, kind_rev INTEGER NOT NULL, id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, f TEXT NOT NULL, PRIMARY KEY(kind, kind_rev, id))`)
		ex(tx, `CREATE INDEX obj_kind_tenant ON obj(kind, tenant)`)
		for p := 0; p < parts; p++ {
			ex(tx, fmt.Sprintf(`CREATE TABLE hist_%s(kind TEXT NOT NULL, kind_rev INTEGER NOT NULL, id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, op TEXT NOT NULL, f TEXT, PRIMARY KEY(kind, id, rev))`, pn(p)))
			ex(tx, fmt.Sprintf(`CREATE INDEX hist_%s_tenant ON hist_%s(kind, tenant, rev)`, pn(p), pn(p)))
		}
	}
}

// createKind: rev r of kind k. cur=false skips the current table (an old revision whose current table was dropped).
func createKind(tx *sql.Tx, layout, k string, rev, parts int, cur bool) {
	ex(tx, `INSERT INTO kind_revs(kind, kind_rev, from_rev, cols) VALUES(?,?,1,?)`, k, rev, strings.Join(kcols, ","))
	if layout == "A" {
		ct := fmt.Sprintf("k_%s_r%d", k, rev)
		cd := "a TEXT, b TEXT, c INTEGER, d TEXT, e INTEGER, g TEXT"
		if cur {
			ex(tx, fmt.Sprintf(`CREATE TABLE %s(id TEXT PRIMARY KEY, rev INTEGER NOT NULL, tenant TEXT NOT NULL, %s)`, ct, cd))
			ex(tx, fmt.Sprintf(`CREATE INDEX %s_tenant ON %s(tenant)`, ct, ct))
			ex(tx, fmt.Sprintf(`CREATE INDEX %s_a ON %s(a)`, ct, ct))
			ex(tx, fmt.Sprintf(`CREATE INDEX %s_b ON %s(b)`, ct, ct))
			if !noViews {
				ex(tx, fmt.Sprintf(`DROP VIEW IF EXISTS "%s"`, k))
				ex(tx, fmt.Sprintf(`CREATE VIEW "%s" AS SELECT id, rev, tenant, a, b, c, d, e, g FROM %s`, k, ct))
			}
		}
		var arms []string
		for p := 0; p < parts; p++ {
			ht := fmt.Sprintf("h_%s_r%d_%s", k, rev, pn(p))
			ex(tx, fmt.Sprintf(`CREATE TABLE %s(id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, op TEXT NOT NULL, %s, PRIMARY KEY(id, rev))`, ht, cd))
			ex(tx, fmt.Sprintf(`CREATE INDEX %s_tenant ON %s(tenant, rev)`, ht, ht))
			arms = append(arms, fmt.Sprintf("SELECT id, rev, tenant, op, a, b, c, d, e, g FROM %s", ht))
		}
		if !noViews {
			ex(tx, fmt.Sprintf(`CREATE VIEW hv_%s_r%d AS %s`, k, rev, strings.Join(arms, " UNION ALL ")))
		}
		return
	}
	jx := func(c string) string { return fmt.Sprintf("json_extract(f,'$.%s')", c) }
	var vc []string
	for _, c := range kcols {
		vc = append(vc, jx(c)+" AS "+c)
	}
	if cur {
		ex(tx, fmt.Sprintf(`CREATE INDEX IF NOT EXISTS obj_%s_a ON obj(%s) WHERE kind='%s'`, k, jx("a"), k))
		ex(tx, fmt.Sprintf(`CREATE INDEX IF NOT EXISTS obj_%s_b ON obj(%s) WHERE kind='%s'`, k, jx("b"), k))
		if !noViews {
			ex(tx, fmt.Sprintf(`DROP VIEW IF EXISTS "%s"`, k))
			ex(tx, fmt.Sprintf(`CREATE VIEW "%s" AS SELECT id, rev, tenant, %s FROM obj WHERE kind='%s' AND kind_rev=%d`, k, strings.Join(vc, ", "), k, rev))
		}
	}
	var arms []string
	for p := 0; p < parts; p++ {
		arms = append(arms, fmt.Sprintf("SELECT id, rev, tenant, op, %s FROM hist_%s WHERE kind='%s' AND kind_rev=%d", strings.Join(vc, ", "), pn(p), k, rev))
	}
	if !noViews {
		ex(tx, fmt.Sprintf(`CREATE VIEW hv_%s_r%d AS %s`, k, rev, strings.Join(arms, " UNION ALL ")))
	}
}

// kindsBuild creates kinds one per transaction and saves a copy of the file at each count.
func kindsBuild(layout, dir string, counts []int, parts int) {
	must(os.MkdirAll(dir, 0o755))
	path := fmt.Sprintf("%s/%s-build.db", dir, layout)
	os.Remove(path)
	os.Remove(path + "-wal")
	os.Remove(path + "-shm")
	w := open(path, 65536, 0, "&_txlock=immediate")
	tx, _ := w.Begin()
	baseDDL(tx, layout, parts)
	must(tx.Commit())
	n := 0
	s0 := time.Now()
	for _, target := range counts {
		var lat []time.Duration
		for ; n < target; n++ {
			s := time.Now()
			tx, err := w.Begin()
			must(err)
			createKind(tx, layout, kname(n), 1, parts, true)
			must(tx.Commit())
			lat = append(lat, time.Since(s))
		}
		var objs, sqlLen int
		w.QueryRow(`SELECT count(*), sum(length(sql)) FROM sqlite_schema`).Scan(&objs, &sqlLen)
		ex(w, `PRAGMA wal_checkpoint(TRUNCATE)`)
		cp := fmt.Sprintf("%s/%s-%d.db", dir, layout, target)
		os.Remove(cp)
		ex(w, fmt.Sprintf(`VACUUM INTO '%s'`, cp))
		report("kindsbuild layout=%s kinds=%d parts=%d schema_objects=%d schema_sql_bytes=%d file=%.1f MiB create_last_batch %v total=%s",
			layout, target, parts, objs, sqlLen, float64(fsize(cp))/(1<<20), sum(lat), time.Since(s0).Round(time.Millisecond))
	}
	w.Close()
}

// kindsMeasure: on a built file, the per-connection and per-DDL costs.
func kindsMeasure(layout, path string) {
	var objs, sqlLen int
	db0 := open(path, 2000, 0, "")
	db0.QueryRow(`SELECT count(*), sum(length(sql)) FROM sqlite_schema`).Scan(&objs, &sqlLen)
	var nk int
	db0.QueryRow(`SELECT count(*) FROM kind_revs`).Scan(&nk)
	db0.Close()
	report("kindsm layout=%s kinds=%d schema_objects=%d schema_sql_bytes=%d file=%.1f MiB", layout, nk, objs, sqlLen, float64(fsize(path))/(1<<20))
	q0 := fmt.Sprintf(`SELECT * FROM "%s" WHERE id = ?`, kname(0))
	if noViews {
		q0 = fmt.Sprintf(`SELECT * FROM k_%s_r1 WHERE id = ?`, kname(0))
		if layout != "A" {
			q0 = fmt.Sprintf(`SELECT * FROM obj WHERE kind = '%s' AND kind_rev = 1 AND id = ?`, kname(0))
		}
	}
	// open + first query
	var opens []time.Duration
	for i := 0; i < 8; i++ {
		s := time.Now()
		r := open(path, 2000, 0, "&_pragma=query_only(1)")
		_, err := runQ(r, q0, "o0001")
		must(err)
		opens = append(opens, time.Since(s))
		r.Close()
	}
	// memory per connection
	rss0 := rssKiB()
	var conns []*sql.DB
	for i := 0; i < 10; i++ {
		r := open(path, 2000, 0, "&_pragma=query_only(1)")
		runQ(r, q0, "o0001")
		conns = append(conns, r)
	}
	rss1 := rssKiB()
	schemaUsed := dbstat(conns[0], sqlite.DBStatusSchemaUsed)
	for _, c := range conns {
		c.Close()
	}
	report("kindsm layout=%s kinds=%d open+first_query %v schema_mem_per_conn=%.1f MiB rss_per_conn=%.1f MiB",
		layout, nk, sum(opens), float64(schemaUsed)/(1<<20), float64(rss1-rss0)/1024/10)
	// planning: prepare only, on a warm connection
	r := open(path, 2000, 0, "&_pragma=query_only(1)")
	runQ(r, q0, "o0001")
	k := kname(nk / 2)
	pqs := []string{
		fmt.Sprintf(`SELECT * FROM "%s" WHERE id = ?`, k),
		fmt.Sprintf(`SELECT * FROM "%s" WHERE tenant = ? AND a = ?`, k),
		fmt.Sprintf(`SELECT * FROM hv_%s_r1 WHERE id = ?1 AND rev <= ?2 ORDER BY rev DESC LIMIT 1`, k),
		fmt.Sprintf(`SELECT x.id, y.id FROM "%s" x JOIN "%s" y ON y.a = x.b WHERE x.tenant = ?`, k, kname(nk/2+1)),
	}
	if noViews {
		pqs = nil
	}
	for _, q := range pqs {
		var lat []time.Duration
		for i := 0; i < 200; i++ {
			s := time.Now()
			stmt, err := r.Prepare(q)
			must(err)
			lat = append(lat, time.Since(s))
			stmt.Close()
		}
		report("kindsm layout=%s kinds=%d prepare %q %v", layout, nk, q, sum(lat))
	}
	// writes: 2,000 rows of kind 0 in one tx, prepared statements warm
	w := open(path, 65536, 0, "&_txlock=immediate")
	var cur, hist string
	if layout == "A" {
		cur = fmt.Sprintf(`INSERT INTO k_%s_r1(id, rev, tenant, a, b, c, d, e, g) VALUES(?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET rev=excluded.rev, a=excluded.a, b=excluded.b, c=excluded.c, d=excluded.d, e=excluded.e, g=excluded.g`, kname(0))
		hist = fmt.Sprintf(`INSERT INTO h_%s_r1_p0000(id, rev, tenant, op, a, b, c, d, e, g) VALUES(?,?,?,'put',?,?,?,?,?,?)`, kname(0))
	} else {
		cur = fmt.Sprintf(`INSERT INTO obj(kind, kind_rev, id, rev, tenant, f) VALUES('%s', 1, ?, ?, ?, ?) ON CONFLICT(kind, kind_rev, id) DO UPDATE SET rev=excluded.rev, f=excluded.f`, kname(0))
		hist = fmt.Sprintf(`INSERT INTO hist_p0000(kind, kind_rev, id, rev, tenant, op, f) VALUES('%s', 1, ?, ?, ?, 'put', ?)`, kname(0))
	}
	cs, err := w.Prepare(cur)
	must(err)
	hs, err := w.Prepare(hist)
	must(err)
	rev := 0
	batch := func(tx *sql.Tx, n int) {
		c, h := tx.Stmt(cs), tx.Stmt(hs)
		for i := 0; i < n; i++ {
			rev++
			id := fmt.Sprintf("o%05d", rev%20000)
			if layout == "A" {
				_, err := c.Exec(id, rev, "t1", fmt.Sprint(rev%10), "x", rev, "d", rev, "g")
				must(err)
				_, err = h.Exec(id, rev, "t1", fmt.Sprint(rev%10), "x", rev, "d", rev, "g")
				must(err)
			} else {
				f := fmt.Sprintf(`{"a":"%d","b":"x","c":%d,"d":"d","e":%d,"g":"g"}`, rev%10, rev, rev)
				_, err := c.Exec(id, rev, "t1", f)
				must(err)
				_, err = h.Exec(id, rev, "t1", f)
				must(err)
			}
		}
	}
	timedBatch := func(n int, ddl func(tx *sql.Tx)) time.Duration {
		s := time.Now()
		tx, err := w.Begin()
		must(err)
		if ddl != nil {
			ddl(tx)
		}
		batch(tx, n)
		must(tx.Commit())
		return time.Since(s)
	}
	if noWrites {
		r.Close()
		w.Close()
		return
	}
	if layout != "A" {
		// B: every insert into obj touches every kind's partial indexes; one 1,000-row batch is enough
		d := timedBatch(1000, nil)
		report("kindsm layout=%s kinds=%d writer 1000-row tx of one kind: %s ms", layout, nk, ms(d))
		r.Close()
		w.Close()
		return
	}
	timedBatch(2000, nil)
	var plain, withCreate, after, withAlter, afterAlter, rdAfter, rdSteady []time.Duration
	extra := nk
	ridx := 0
	for i := 0; i < 5; i++ {
		// reader steady
		for j := 0; j < 5; j++ {
			ridx++
			rdSteady = append(rdSteady, tq(r, q0, fmt.Sprintf("o%05d", ridx)))
		}
		plain = append(plain, timedBatch(2000, nil))
		ridx++
		tq(r, q0, fmt.Sprintf("o%05d", ridx)) // reader catches up after the plain commit
		withCreate = append(withCreate, timedBatch(2000, func(tx *sql.Tx) { createKind(tx, layout, kname(extra), 1, 2, true); extra++ }))
		ridx++
		rdAfter = append(rdAfter, tq(r, q0, fmt.Sprintf("o%05d", ridx)))
		after = append(after, timedBatch(2000, nil))
		if layout == "A" {
			withAlter = append(withAlter, timedBatch(2000, func(tx *sql.Tx) {
				ex(tx, fmt.Sprintf(`ALTER TABLE k_%s_r1 ADD COLUMN x%d TEXT`, kname(1), i))
			}))
			afterAlter = append(afterAlter, timedBatch(2000, nil))
		}
	}
	report("kindsm layout=%s kinds=%d writer 2000-row tx: plain %v | with a new kind created in the same tx %v | next plain tx %v | with ALTER TABLE ADD COLUMN %v | next plain tx %v",
		layout, nk, sum(plain), sum(withCreate), sum(after), sum(withAlter), sum(afterAlter))
	report("kindsm layout=%s kinds=%d reader point query: steady %v | first after a kind was created %v", layout, nk, sum(rdSteady), sum(rdAfter))
	// many open readers: each pays the reload after one DDL
	var mu sync.Mutex
	var reloads []time.Duration
	var rs []*sql.DB
	for i := 0; i < 8; i++ {
		x := open(path, 2000, 0, "&_pragma=query_only(1)")
		runQ(x, q0, "o0001")
		rs = append(rs, x)
	}
	tx, _ := w.Begin()
	createKind(tx, layout, kname(extra), 1, 2, true)
	must(tx.Commit())
	var wg sync.WaitGroup
	s := time.Now()
	for _, x := range rs {
		wg.Add(1)
		go func(x *sql.DB) {
			defer wg.Done()
			d := tq(x, q0, "o0002")
			mu.Lock()
			reloads = append(reloads, d)
			mu.Unlock()
		}(x)
	}
	wg.Wait()
	report("kindsm layout=%s kinds=%d 8 readers' first query after one DDL, concurrently: %v, all done in %s", layout, nk, sum(reloads), ms(time.Since(s)))
	for _, x := range rs {
		x.Close()
	}
	r.Close()
	w.Close()
}
