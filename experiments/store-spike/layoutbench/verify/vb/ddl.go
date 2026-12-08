package main

import (
	"database/sql"
	"fmt"
	"math/rand/v2"
	"os"
	"strings"
	"sync"
	"time"
)

// ddlTx: on a copy of the A 1,000,000-object seed, 2,000-row decision batches (the author's instance
// write: upsert current, insert history, insert request id, set rev) with and without DDL in the same
// transaction, while a reader polls point lookups every 2 ms on its own connection.
func ddlTx(path string, iters, ninst int) {
	w := open(path, 1048576, 0, "&_txlock=immediate")
	rd := open(path, 1048576, 0, "&_pragma=query_only(1)")
	report("ddltx warm writer %s reader %s", warm(w).Round(time.Millisecond), warm(rd).Round(time.Millisecond))
	cols := []string{"workload", "node", "cpu_milli", "mem_mib", "reason", "facts", "actor", "req_id"}
	var upd []string
	for _, c := range cols {
		upd = append(upd, c+"=excluded."+c)
	}
	cs, err := w.Prepare(fmt.Sprintf(`INSERT INTO k_instance_r1(id, rev, tenant, %s) VALUES(?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET rev=excluded.rev, %s`, strings.Join(cols, ", "), strings.Join(upd, ", ")))
	must(err)
	hs, err := w.Prepare(fmt.Sprintf(`INSERT INTO h_instance_r1_p0001(id, rev, tenant, op, %s) VALUES(?,?,?,'put',?,?,?,?,?,?,?,?)`, strings.Join(cols, ", ")))
	must(err)
	rq, err := w.Prepare(`INSERT INTO requests(req_id, rev) VALUES(?,?)`)
	must(err)
	var rev int64
	must(w.QueryRow(`SELECT v FROM meta WHERE k='rev'`).Scan(&rev))
	r := rand.New(rand.NewPCG(3, 4))
	pad := strings.Repeat("x", 560)
	batch := func(tx *sql.Tx, n int) {
		c, h, q := tx.Stmt(cs), tx.Stmt(hs), tx.Stmt(rq)
		for i := 0; i < n; i++ {
			rev++
			k := r.IntN(ninst)
			id := instID(k)
			wl := fmt.Sprintf("w%05d", k%10000)
			ten := fmt.Sprintf("t%03d", (k%10000)%500)
			req := fmt.Sprintf("vb-%d", rev)
			facts := fmt.Sprintf(`{"cpu_free":%d,"pad":"%s"}`, r.IntN(64000), pad)
			a := []any{id, rev, ten, wl, fmt.Sprintf("n%05d", r.IntN(5000)), 50 * (1 + r.IntN(40)), 128 * (1 + r.IntN(64)), fmt.Sprintf("reason-%03d", r.IntN(1000)), facts, "scheduler", req}
			_, err := c.Exec(a...)
			must(err)
			_, err = h.Exec(a...)
			must(err)
			_, err = q.Exec(req, rev)
			must(err)
		}
		_, err := tx.Exec(`UPDATE meta SET v=? WHERE k='rev'`, rev)
		must(err)
	}
	// reader prober
	type pr struct {
		at, lat time.Duration
	}
	var mu sync.Mutex
	var probes []pr
	t0 := time.Now()
	stop := make(chan struct{})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		pr2 := rand.New(rand.NewPCG(9, 9))
		for {
			select {
			case <-stop:
				return
			default:
			}
			s := time.Now()
			_, err := runQ(rd, `SELECT * FROM instance WHERE id = ?`, instID(pr2.IntN(ninst)))
			must(err)
			mu.Lock()
			probes = append(probes, pr{s.Sub(t0), time.Since(s)})
			mu.Unlock()
			time.Sleep(2 * time.Millisecond)
		}
	}()
	type win struct {
		variant    string
		start, end time.Duration
	}
	var wins []win
	timed := func(variant string, ddl func(tx *sql.Tx)) time.Duration {
		time.Sleep(300 * time.Millisecond) // let the reader settle
		s := time.Now()
		tx, err := w.Begin()
		must(err)
		if ddl != nil {
			ddl(tx)
		}
		batch(tx, 2000)
		must(tx.Commit())
		d := time.Since(s)
		wins = append(wins, win{variant, s.Sub(t0), time.Since(t0)})
		return d
	}
	res := map[string][]time.Duration{}
	order := []string{}
	add := func(k string, d time.Duration) {
		if _, ok := res[k]; !ok {
			order = append(order, k)
		}
		res[k] = append(res[k], d)
	}
	timed("warmup", nil)
	for i := 0; i < iters; i++ {
		add("plain", timed("plain", nil))
		add("create kind (table, 3 indexes, 2 history tables, 2 views) + 2,000 rows", timed("create", func(tx *sql.Tx) {
			createKind(tx, "A", fmt.Sprintf("vbkind%03d", i), 1, 2, true)
		}))
		add("next plain tx after create", timed("after-create", nil))
		add("ALTER TABLE k_workload_r1 ADD COLUMN + 2,000 rows", timed("alter", func(tx *sql.Tx) {
			ex(tx, fmt.Sprintf(`ALTER TABLE k_workload_r1 ADD COLUMN vbx%d TEXT`, i))
		}))
		add("next plain tx after alter", timed("after-alter", nil))
		add("ALTER TABLE k_instance_r1 ADD COLUMN (the table being written) + 2,000 rows", timed("alter-inst", func(tx *sql.Tx) {
			ex(tx, fmt.Sprintf(`ALTER TABLE k_instance_r1 ADD COLUMN vby%d TEXT`, i))
		}))
		add("next plain tx after alter of the written table", timed("after-alter-inst", nil))
	}
	time.Sleep(300 * time.Millisecond)
	close(stop)
	wg.Wait()
	for _, k := range order {
		report("ddltx writer 2000-row tx: %s %v", k, sum(res[k]))
	}
	// reader: probes overlapping each window, and the first probe that starts after it
	rdDuring := map[string][]time.Duration{}
	rdFirst := map[string][]time.Duration{}
	for _, wn := range wins {
		first := true
		for _, p := range probes {
			if p.at < wn.end && p.at+p.lat > wn.start {
				rdDuring[wn.variant] = append(rdDuring[wn.variant], p.lat)
			} else if p.at >= wn.end && first {
				rdFirst[wn.variant] = append(rdFirst[wn.variant], p.lat)
				first = false
			}
		}
	}
	for _, v := range []string{"plain", "create", "after-create", "alter", "after-alter", "alter-inst", "after-alter-inst"} {
		report("ddltx reader during %s tx %v | first query after its commit %v", v, sum(rdDuring[v]), sum(rdFirst[v]))
	}
	// statements prepared before a DDL: do they still run, and what does re-preparing cost?
	ps, err := rd.Prepare(`SELECT * FROM instance WHERE id = ?`)
	must(err)
	_, err = ps.Exec(instID(1))
	must(err)
	tx, _ := w.Begin()
	ex(tx, `ALTER TABLE k_instance_r1 ADD COLUMN vbz TEXT`)
	must(tx.Commit())
	s := time.Now()
	rows, err := ps.Query(instID(2))
	var ncols int
	if err == nil {
		c, _ := rows.Columns()
		ncols = len(c)
		for rows.Next() {
		}
		rows.Close()
	}
	report("ddltx prepared reader statement after ALTER of its table: err=%v, %s ms, columns=%d (view selects fixed columns, so 11 expected)", err, ms(time.Since(s)), ncols)
	ps2, err := rd.Prepare(`SELECT * FROM k_instance_r1 WHERE id = ?`)
	must(err)
	rows, _ = ps2.Query(instID(1))
	c1, _ := rows.Columns()
	rows.Close()
	tx, _ = w.Begin()
	ex(tx, `ALTER TABLE k_instance_r1 ADD COLUMN vbz2 TEXT`)
	must(tx.Commit())
	rows, err = ps2.Query(instID(2))
	var c2 []string
	if err == nil {
		c2, _ = rows.Columns()
		rows.Close()
	}
	report("ddltx prepared SELECT * on the table itself across an ALTER: columns before=%d after=%d err=%v", len(c1), len(c2), err)
	rd.Close()
	w.Close()
	_ = os.Stdout
}
