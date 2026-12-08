package main

import (
	"fmt"
	"strings"
	"os"
	"runtime/pprof"
	"time"
)

// bInserts: why do B's inserts slow down with the number of kinds? For each kind count, 1,000 rows of
// kind 0 into obj in one tx: the author's upsert, a plain INSERT, the upsert with the other kinds'
// partial indexes dropped, and the VDBE program length of each statement.
func bInserts(dir string, counts []int) {
	must(os.MkdirAll(dir, 0o755))
	for _, n := range counts {
		path := fmt.Sprintf("%s/bins-%d.db", dir, n)
		os.Remove(path)
		os.Remove(path + "-wal")
		os.Remove(path + "-shm")
		w := open(path, 65536, 0, "&_txlock=immediate")
		tx, _ := w.Begin()
		baseDDL(tx, "B", 1)
		for i := 0; i < n; i++ {
			createKind(tx, "B", kname(i), 1, 1, true)
		}
		must(tx.Commit())
		ups := fmt.Sprintf(`INSERT INTO obj(kind, kind_rev, id, rev, tenant, f) VALUES('%s', 1, ?, ?, 't1', ?) ON CONFLICT(kind, kind_rev, id) DO UPDATE SET rev=excluded.rev, f=excluded.f`, kname(0))
		plain := fmt.Sprintf(`INSERT INTO obj(kind, kind_rev, id, rev, tenant, f) VALUES('%s', 1, ?, ?, 't1', ?)`, kname(0))
		param := `INSERT INTO obj(kind, kind_rev, id, rev, tenant, f) VALUES(?, 1, ?, ?, 't1', ?) ON CONFLICT(kind, kind_rev, id) DO UPDATE SET rev=excluded.rev, f=excluded.f`
		ops := func(q string) int {
			var c int
			args := make([]any, strings.Count(q, "?"))
			rows, err := w.Query("EXPLAIN "+q, args...)
			must(err)
			for rows.Next() {
				c++
			}
			rows.Close()
			return c
		}
		run := func(q string, base int, withKind bool, prof string) time.Duration {
			st, err := w.Prepare(q)
			must(err)
			defer st.Close()
			if prof != "" {
				f, _ := os.Create(prof)
				pprof.StartCPUProfile(f)
				defer func() { pprof.StopCPUProfile(); f.Close() }()
			}
			s := time.Now()
			tx, _ := w.Begin()
			ts := tx.Stmt(st)
			for i := 0; i < 1000; i++ {
				f := fmt.Sprintf(`{"a":"%d","b":"x","c":%d,"d":"d","e":%d,"g":"g"}`, i%10, i, i)
				if withKind {
					_, err = ts.Exec(kname(0), fmt.Sprintf("o%06d", base+i), base+i, f)
				} else {
					_, err = ts.Exec(fmt.Sprintf("o%06d", base+i), base+i, f)
				}
				must(err)
			}
			must(tx.Commit())
			return time.Since(s)
		}
		prof := ""
		if n == counts[len(counts)-1] {
			prof = dir + "/bins-upsert.prof"
		}
		u := run(ups, 0, false, prof)
		p := run(plain, 10000, false, "")
		upd := run(ups, 0, false, "") // all conflicts: the update path
		pk := run(param, 20000, true, "")
		uo, po, pko := ops(ups), ops(plain), ops(param)
		// drop the other kinds' partial indexes
		rows, _ := w.Query(`SELECT name FROM sqlite_schema WHERE type='index' AND name LIKE 'obj_kind%' AND name NOT LIKE ?`, "obj_"+kname(0)+"_%")
		var names []string
		for rows.Next() {
			var s string
			rows.Scan(&s)
			names = append(names, s)
		}
		rows.Close()
		for _, s := range names {
			ex(w, fmt.Sprintf(`DROP INDEX "%s"`, s))
		}
		u2 := run(ups, 30000, false, "")
		report("bins kinds=%d partial_indexes=%d | 1000 rows: upsert (new ids) %s ms, %d VDBE ops | plain insert %s ms, %d ops | upsert, all conflicts %s ms | upsert with kind as a bound parameter %s ms, %d ops | upsert after dropping the other kinds' indexes %s ms, %d ops",
			n, 2*n, ms(u), uo, ms(p), po, ms(upd), ms(pk), pko, ms(u2), ops(ups))
		w.Close()
		os.Remove(path)
		os.Remove(path + "-wal")
		os.Remove(path + "-shm")
	}
}

// bIdx: B without per-kind partial indexes; secondary fields indexed in one shared table
// idx(kind, field, v, id) maintained by the writer. Inserts of 1,000 rows at n kinds.
func bIdx(dir string, counts []int) {
	for _, n := range counts {
		path := fmt.Sprintf("%s/bidx-%d.db", dir, n)
		os.Remove(path)
		os.Remove(path + "-wal")
		w := open(path, 65536, 0, "&_txlock=immediate")
		ex(w, `CREATE TABLE obj(kind TEXT NOT NULL, kind_rev INTEGER NOT NULL, id TEXT NOT NULL, rev INTEGER NOT NULL, tenant TEXT NOT NULL, f TEXT NOT NULL, PRIMARY KEY(kind, kind_rev, id))`)
		ex(w, `CREATE INDEX obj_kind_tenant ON obj(kind, tenant)`)
		ex(w, `CREATE TABLE idx(kind TEXT NOT NULL, field TEXT NOT NULL, v ANY, id TEXT NOT NULL, PRIMARY KEY(kind, field, v, id)) WITHOUT ROWID`)
		tx, _ := w.Begin()
		for i := 0; i < n; i++ {
			// some data in every kind so idx is not trivially small
			for j := 0; j < 20; j++ {
				id := fmt.Sprintf("o%03d", j)
				ex(tx, `INSERT INTO obj VALUES(?, 1, ?, 1, 't1', ?)`, kname(i), id, fmt.Sprintf(`{"a":"%d","b":"x"}`, j))
				ex(tx, `INSERT INTO idx VALUES(?, 'a', ?, ?)`, kname(i), fmt.Sprint(j), id)
				ex(tx, `INSERT INTO idx VALUES(?, 'b', 'x', ?)`, kname(i), id)
			}
		}
		must(tx.Commit())
		ins, _ := w.Prepare(`INSERT INTO obj(kind, kind_rev, id, rev, tenant, f) VALUES(?, 1, ?, ?, 't1', ?) ON CONFLICT(kind, kind_rev, id) DO UPDATE SET rev=excluded.rev, f=excluded.f`)
		ix, _ := w.Prepare(`INSERT INTO idx(kind, field, v, id) VALUES(?, ?, ?, ?)`)
		s := time.Now()
		tx, _ = w.Begin()
		ti, tx2 := tx.Stmt(ins), tx.Stmt(ix)
		for i := 0; i < 1000; i++ {
			id := fmt.Sprintf("n%05d", i)
			_, err := ti.Exec(kname(0), id, i, fmt.Sprintf(`{"a":"%d","b":"x"}`, i%10))
			must(err)
			_, err = tx2.Exec(kname(0), "a", fmt.Sprint(i%10), id)
			must(err)
			_, err = tx2.Exec(kname(0), "b", "x", id)
			must(err)
		}
		must(tx.Commit())
		d := time.Since(s)
		q := `SELECT o.id, o.f FROM idx i JOIN obj o ON o.kind = i.kind AND o.kind_rev = 1 AND o.id = i.id WHERE i.kind = ? AND i.field = 'a' AND i.v = ?`
		var lat []time.Duration
		for i := 0; i < 200; i++ {
			lat = append(lat, tq(w, q, kname(i%n), fmt.Sprint(i%10)))
		}
		report("bidx kinds=%d 1000-row tx with two index-table rows each: %s ms | lookup by field through idx %v", n, ms(d), sum(lat))
		w.Close()
		os.Remove(path)
		os.Remove(path + "-wal")
		os.Remove(path + "-shm")
	}
}
