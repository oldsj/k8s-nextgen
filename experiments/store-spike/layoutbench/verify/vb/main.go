// vb: independent verification of the store spike's layout comparison.
// Throwaway. Reuses the author's schema conventions (../../main.go) but none of its code paths,
// so the author's files stay untouched. Subcommands: cache, fair, fairprep, kinds, ddltx, bins, revs.
package main

import (
	"bufio"
	"context"
	"database/sql"
	"flag"
	"fmt"
	"math/rand/v2"
	"os"
	"runtime/pprof"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"modernc.org/sqlite"
)

var out *os.File

func report(f string, a ...any) {
	s := fmt.Sprintf(f, a...)
	fmt.Println(s)
	if out != nil {
		fmt.Fprintln(out, s)
	}
}

func must(err error) {
	if err != nil {
		panic(err)
	}
}

func ex(db interface {
	Exec(string, ...any) (sql.Result, error)
}, q string, a ...any) {
	if _, err := db.Exec(q, a...); err != nil {
		panic(fmt.Errorf("%w\nSQL: %s", err, q))
	}
}

// open opens one connection. cacheKiB > 0 sets cache_size(-cacheKiB); mmap sets mmap_size.
func open(path string, cacheKiB int, mmap int64, extra string) *sql.DB {
	dsn := "file:" + path + "?_pragma=journal_mode(WAL)&_pragma=synchronous(NORMAL)&_pragma=busy_timeout(30000)"
	if cacheKiB > 0 {
		dsn += fmt.Sprintf("&_pragma=cache_size(-%d)", cacheKiB)
	}
	dsn += fmt.Sprintf("&_pragma=mmap_size(%d)", mmap)
	dsn += extra
	db, err := sql.Open("sqlite", dsn)
	must(err)
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	db.SetConnMaxLifetime(0)
	must(db.Ping())
	return db
}

func runQ(db *sql.DB, q string, a ...any) (int, error) {
	rows, err := db.Query(q, a...)
	if err != nil {
		return 0, err
	}
	defer rows.Close()
	cols, _ := rows.Columns()
	v := make([]any, len(cols))
	p := make([]any, len(cols))
	for i := range v {
		p[i] = &v[i]
	}
	n := 0
	for rows.Next() {
		rows.Scan(p...)
		n++
	}
	return n, rows.Err()
}

func tq(db *sql.DB, q string, a ...any) time.Duration {
	s := time.Now()
	_, err := runQ(db, q, a...)
	if err != nil {
		panic(fmt.Errorf("%w\nSQL: %s", err, q))
	}
	return time.Since(s)
}

type st struct {
	n             int
	p50, p99, max time.Duration
}

func sum(d []time.Duration) st {
	if len(d) == 0 {
		return st{}
	}
	s := append([]time.Duration(nil), d...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	q := func(p float64) time.Duration { return s[min(len(s)-1, int(p*float64(len(s))))] }
	return st{len(s), q(0.5), q(0.99), s[len(s)-1]}
}

func ms(d time.Duration) string { return fmt.Sprintf("%.3f", float64(d.Nanoseconds())/1e6) }
func (s st) String() string {
	return fmt.Sprintf("n=%d p50=%sms p99=%sms max=%sms", s.n, ms(s.p50), ms(s.p99), ms(s.max))
}

func dbstat(db *sql.DB, op sqlite.DBStatusOp) int {
	c, err := db.Conn(context.Background())
	must(err)
	defer c.Close()
	var v int
	must(c.Raw(func(dc any) error {
		cur, _, err := dc.(sqlite.DBStatus).Status(op, false)
		v = cur
		return err
	}))
	return v
}

func rssKiB() int {
	f, err := os.Open("/proc/self/status")
	if err != nil {
		return 0
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		if strings.HasPrefix(sc.Text(), "VmRSS:") {
			v, _ := strconv.Atoi(strings.Fields(sc.Text())[1])
			return v
		}
	}
	return 0
}

func fsize(p string) int64 {
	s, err := os.Stat(p)
	if err != nil {
		return 0
	}
	return s.Size()
}

// warm reads every table and index so a connection's page cache holds the file (as the author's warm()).
func warm(db *sql.DB) time.Duration {
	s := time.Now()
	rows, err := db.Query(`SELECT type, name, tbl_name FROM sqlite_schema WHERE type IN ('table','index') AND name NOT LIKE 'sqlite_stat%'`)
	must(err)
	type o struct{ t, n, tb string }
	var os []o
	for rows.Next() {
		var x o
		rows.Scan(&x.t, &x.n, &x.tb)
		os = append(os, x)
	}
	rows.Close()
	for _, x := range os {
		if x.t == "table" {
			runQ(db, fmt.Sprintf(`SELECT * FROM "%s"`, x.n))
		} else {
			runQ(db, fmt.Sprintf(`SELECT count(*) FROM "%s" INDEXED BY "%s"`, x.tb, x.n))
		}
	}
	return time.Since(s)
}

func main() {
	cmd := os.Args[1]
	fs := flag.NewFlagSet(cmd, flag.ExitOnError)
	dbp := fs.String("db", "", "database")
	outp := fs.String("out", "", "append results here")
	layout := fs.String("layout", "A", "A|B|BJ")
	caches := fs.String("caches", "2000,65536,262144,1048576", "reader cache sizes in KiB")
	mmaps := fs.String("mmaps", "0", "reader mmap sizes in bytes")
	iters := fs.Int("iters", 5, "iterations")
	nk := fs.String("kinds", "300,1000,2500,5000", "kind counts")
	parts := fs.Int("parts", 2, "history partitions")
	inst := fs.Int("inst", 150000, "instances in the db (for random ids)")
	tenants := fs.Int("tenants", 500, "tenants")
	prof := fs.String("prof", "", "cpu profile file")
	runs := fs.Int("runs", 50, "runs")
	adb := fs.String("a", "", "A db")
	bdb := fs.String("b", "", "B db")
	bjdb := fs.String("bj", "", "BJ db")
	nw := fs.Bool("nowrites", false, "kindsm: skip the write measurements")
	nv := fs.Bool("noviews", false, "kinds: no per-kind views in the SQLite schema")
	must(fs.Parse(os.Args[2:]))
	noWrites = *nw
	noViews = *nv
	if *outp != "" {
		var err error
		out, err = os.OpenFile(*outp, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0o644)
		must(err)
	}
	report("# vb %s %s at %s", cmd, strings.Join(os.Args[2:], " "), time.Now().UTC().Format(time.RFC3339))
	switch cmd {
	case "cache":
		cacheBench(*dbp, ints(*caches), ints64(*mmaps), *iters, *inst, *tenants, *prof)
	case "fairprep":
		fairPrep(*bdb, *bjdb)
	case "fair":
		fair(*adb, *bdb, *bjdb, *runs)
	case "kinds":
		kindsBuild(*layout, *dbp, ints(*nk), *parts)
	case "kindsm":
		kindsMeasure(*layout, *dbp)
	case "ddltx":
		ddlTx(*dbp, *iters, *inst)
	case "bins":
		bInserts(*dbp, ints(*nk))
	case "bidx":
		bIdx(*dbp, ints(*nk))
	case "revs":
		revs(*dbp, ints(*nk)[0], *iters, *parts)
	case "revsm":
		revsMeasure(*dbp)
	}
}

func ints(s string) []int {
	var r []int
	for _, x := range strings.Split(s, ",") {
		v, err := strconv.Atoi(x)
		must(err)
		r = append(r, v)
	}
	return r
}

func ints64(s string) []int64 {
	var r []int64
	for _, x := range ints(s) {
		r = append(r, int64(x))
	}
	return r
}

// ---------------------------------------------------------------- cache

func instID(i int) string { return fmt.Sprintf("i%06d", i) }

// cacheBench: does a commit by another connection empty a reader's page cache, what does the first
// read after it cost, as a function of the reader's cache size and mmap; and what does a reader see
// while a writer commits 100 times a second.
func cacheBench(path string, caches []int, mmaps []int64, iters, ninst, ntenants int, prof string) {
	w := open(path, 1048576, 0, "&_txlock=immediate")
	defer w.Close()
	report("db=%s size=%.0f MiB", path, float64(fsize(path))/(1<<20))
	r := rand.New(rand.NewPCG(1, 2))
	pt := `SELECT * FROM instance WHERE id = ?`
	tl := `SELECT id, node, cpu_milli FROM instance WHERE tenant = ?`
	commit := func() { ex(w, `INSERT INTO meta(k, v) VALUES('vb', 1) ON CONFLICT(k) DO UPDATE SET v = v + 1`) }
	var pf *os.File
	for _, mm := range mmaps {
		for _, c := range caches {
			rd := open(path, c, mm, "&_pragma=query_only(1)")
			wt := warm(rd)
			used := dbstat(rd, sqlite.DBStatusCacheUsed)
			// steady state, no writes
			var steady []time.Duration
			for i := 0; i < 300; i++ {
				steady = append(steady, tq(rd, pt, instID(r.IntN(ninst))))
			}
			var tls []time.Duration
			for i := 0; i < 100; i++ {
				tls = append(tls, tq(rd, tl, fmt.Sprintf("t%03d", r.IntN(ntenants))))
			}
			// first read after a commit, cache refilled before each
			var first, second []time.Duration
			var usedBefore []int
			for i := 0; i < iters; i++ {
				if i > 0 {
					warm(rd)
				}
				usedBefore = append(usedBefore, dbstat(rd, sqlite.DBStatusCacheUsed)>>20)
				commit()
				if prof != "" && i == 0 && c >= 1048576 && mm == 0 && pf == nil {
					var err error
					pf, err = os.Create(prof)
					must(err)
					must(pprof.StartCPUProfile(pf))
					first = append(first, tq(rd, pt, instID(r.IntN(ninst))))
					pprof.StopCPUProfile()
					pf.Close()
				} else {
					first = append(first, tq(rd, pt, instID(r.IntN(ninst))))
				}
				second = append(second, tq(rd, pt, instID(r.IntN(ninst))))
			}
			afterUsed := dbstat(rd, sqlite.DBStatusCacheUsed)
			// under a writer committing every 10 ms
			stop := make(chan struct{})
			var wg sync.WaitGroup
			var commits atomic.Int64
			wg.Add(1)
			go func() {
				defer wg.Done()
				t := time.NewTicker(10 * time.Millisecond)
				defer t.Stop()
				for {
					select {
					case <-stop:
						return
					case <-t.C:
						commit()
						commits.Add(1)
					}
				}
			}()
			var lp, lt []time.Duration
			end := time.Now().Add(5 * time.Second)
			for time.Now().Before(end) {
				lp = append(lp, tq(rd, pt, instID(r.IntN(ninst))))
				lt = append(lt, tq(rd, tl, fmt.Sprintf("t%03d", r.IntN(ntenants))))
				time.Sleep(time.Millisecond)
			}
			close(stop)
			wg.Wait()
			hits := dbstat(rd, sqlite.DBStatusCacheHit)
			miss := dbstat(rd, sqlite.DBStatusCacheMiss)
			report("cache reader_cache_kib=%d mmap=%d warm=%s cache_used_after_warm=%d MiB | steady point %v | steady tenant_list %v", c, mm, wt.Round(time.Millisecond), used>>20, sum(steady), sum(tls))
			report("  after one commit: cache_used_before=%v MiB first point %v | second point %v | cache_used_after=%d MiB", usedBefore, sum(first), sum(second), afterUsed>>20)
			report("  writer at 100 commits/s (%d commits): point %v | tenant_list %v | reader cache hits=%d misses=%d", commits.Load(), sum(lp), sum(lt), hits, miss)
			rd.Close()
		}
	}
	// shared cache: writer and reader share one page cache in one process
	ws := open(path, 1048576, 0, "&cache=shared&_txlock=immediate")
	rs := open(path, 1048576, 0, "&cache=shared")
	warm(rs)
	var sh []time.Duration
	var errs int
	var firstErr error
	for i := 0; i < 20; i++ {
		ex(ws, `INSERT INTO meta(k, v) VALUES('vb', 1) ON CONFLICT(k) DO UPDATE SET v = v + 1`)
		s := time.Now()
		_, err := runQ(rs, pt, instID(r.IntN(ninst)))
		if err != nil {
			errs++
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		sh = append(sh, time.Since(s))
	}
	// reader during an open write transaction (in a goroutine: it may block)
	tx, err := ws.Begin()
	must(err)
	_, err = tx.Exec(`UPDATE meta SET v = v + 1 WHERE k = 'vb'`)
	must(err)
	done := make(chan [2]error, 1)
	go func() {
		_, e1 := runQ(rs, `SELECT v FROM meta WHERE k = 'vb'`)
		_, e2 := runQ(rs, pt, instID(1))
		done <- [2]error{e1, e2}
	}()
	var rerr, rerr2 error
	select {
	case e := <-done:
		rerr, rerr2 = e[0], e[1]
	case <-time.After(3 * time.Second):
		rerr = fmt.Errorf("blocked for 3 s")
	}
	tx.Rollback()
	report("cache shared-cache (one process, writer and reader share the cache): first point after commit %v errors=%d first_err=%v | reader on the written table during an open write tx: err=%v | other table: err=%v", sum(sh), errs, firstErr, rerr, rerr2)
	rs.Close()
	ws.Close()
}
