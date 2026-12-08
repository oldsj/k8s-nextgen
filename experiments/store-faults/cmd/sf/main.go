// Command sf is the store-faults toolkit in one binary, so one file is
// copied into the pods:
//
//	sf faultfs ...      the FUSE fault emulator (PLAN.md "faultfs")
//	sf ctl SOCK CMD...  send one command to a running faultfs
//	sf member ...       sfmember: first-build's member with the test applier
//	sf seed ...         make a seed template
//	sf scenario ...     one run end to end: faultfs, member, generator (sfgen), faults, checker
//	sf check ...        sfcheck on a saved member directory
//	sf summarize DIR... recompute a run's summary.json
//	sf iobench ...      calibration probes G4 and G5
//	sf sqlprobe ...     calibration probe G2
//	sf dbstat DB        table and index sizes
//	sf spin SECS        a busy loop (scenario 2c)
package main

import (
	"database/sql"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
)

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "usage: sf faultfs|ctl|member|seed|scenario|check|summarize|iobench|sqlprobe|dbstat|spin ...")
		os.Exit(2)
	}
	var err error
	args := os.Args[2:]
	switch os.Args[1] {
	case "faultfs":
		err = faultfsMain(args)
	case "ctl":
		var out string
		out, err = ctlSend(args[0], strings.Join(args[1:], " "))
		fmt.Println(out)
	case "member":
		err = memberMain(args)
	case "seed":
		err = seedMain(args)
	case "scenario":
		err = scenarioMain(args)
	case "check":
		err = checkMain(args)
	case "openclose":
		err = openCloseMain(args)
	case "summarize":
		err = summarizeMain(args)
	case "iobench":
		err = iobenchMain(args)
	case "sqlprobe":
		err = sqlprobeMain(args)
	case "dbstat":
		err = dbstatMain(args)
	case "distq":
		// distq DIST PHASE: the target quantiles of a table under a phase
		d, e := loadDist(args[0])
		if e != nil {
			err = e
			break
		}
		m := phases[args[1]]
		for _, q := range []float64{.5, .9, .99, .999} {
			fmt.Printf("p%g=%.3f ", q*100, d.at(q)*phaseFactor(q, m))
		}
		fmt.Println()
	case "spin":
		err = spinMain(args)
	default:
		err = fmt.Errorf("unknown command %q", os.Args[1])
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "sf %s: %v\n", os.Args[1], err)
		os.Exit(1)
	}
}

// iobench: G4 (a 1 MiB write then a sync, n times) and G5's two parts
// (a sync held by a stall; write, sync, write, then a cut by the caller).
func iobenchMain(args []string) error {
	fs := flag.NewFlagSet("iobench", flag.ExitOnError)
	dir := fs.String("dir", "", "directory on the mount")
	mode := fs.String("mode", "big", "big | stallsync | cutwrite | cutverify")
	n := fs.Int("n", 50, "repetitions (big)")
	size := fs.Int("size", 1<<20, "bytes per write (big)")
	fs.Parse(args)
	p := filepath.Join(*dir, "iobench.dat")
	switch *mode {
	case "big":
		f, err := os.OpenFile(p, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0o644)
		if err != nil {
			return err
		}
		buf := make([]byte, *size)
		var lat []float64
		for i := 0; i < *n; i++ {
			t := time.Now()
			if _, err := f.WriteAt(buf, int64(i%8)*int64(*size)); err != nil {
				return err
			}
			if err := syscall.Fdatasync(int(f.Fd())); err != nil {
				return err
			}
			lat = append(lat, float64(time.Since(t).Microseconds())/1000)
			time.Sleep(20 * time.Millisecond)
		}
		f.Close()
		fmt.Printf("big n=%d size=%d p10=%.3f p50=%.3f p90=%.3f max=%.3f ms\n", *n, *size, pct(lat, .1), pct(lat, .5), pct(lat, .9), pct(lat, 1))
	case "stallsync":
		// One sync per 100 ms for n syncs; prints the slowest.
		f, err := os.OpenFile(p, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0o644)
		if err != nil {
			return err
		}
		var worst float64
		for i := 0; i < *n; i++ {
			f.Write(make([]byte, 4096))
			t := time.Now()
			syscall.Fdatasync(int(f.Fd()))
			if d := time.Since(t).Seconds(); d > worst {
				worst = d
			}
			time.Sleep(100 * time.Millisecond)
		}
		fmt.Printf("stallsync n=%d slowest=%.3f s\n", *n, worst)
	case "cutwrite":
		// A: 64 KiB synced; B: 64 KiB more plus an overwrite of A's first page, not synced.
		f, err := os.OpenFile(p, os.O_CREATE|os.O_RDWR|os.O_TRUNC, 0o644)
		if err != nil {
			return err
		}
		a := make([]byte, 65536)
		for i := range a {
			a[i] = 'A'
		}
		f.Write(a)
		f.Sync()
		os.WriteFile(filepath.Join(filepath.Dir(*dir), "iobench.expected"), a, 0o644)
		b := make([]byte, 65536)
		for i := range b {
			b[i] = 'B'
		}
		f.Write(b)
		f.WriteAt(b[:4096], 0)
		fmt.Println("cutwrite: wrote, synced, wrote again; now cut")
		select {} // the cut kills us
	case "cutverify":
		got, err := os.ReadFile(p)
		if err != nil {
			return err
		}
		want, _ := os.ReadFile(filepath.Join(filepath.Dir(*dir), "iobench.expected"))
		fmt.Printf("cutverify: size %d (want %d), equal=%v\n", len(got), len(want), string(got) == string(want))
		if string(got) != string(want) {
			return fmt.Errorf("content differs from the synced state")
		}
	}
	return nil
}

// sqlprobe (G2): two processes on one WAL database on the mount.
//
//	sf sqlprobe hold DB SECS   begin immediate, insert, hold, commit
//	sf sqlprobe write DB       begin immediate (waits on the lock), insert, commit; prints the wait
//	sf sqlprobe check DB       integrity_check and row count
func sqlprobeMain(args []string) error {
	db, err := sql.Open("sqlite", "file:"+args[1]+"?_pragma=journal_mode(WAL)&_pragma=busy_timeout(10000)&_txlock=immediate")
	if err != nil {
		return err
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	db.Exec(`CREATE TABLE IF NOT EXISTS t(id INTEGER PRIMARY KEY, who TEXT, at TEXT)`)
	switch args[0] {
	case "hold":
		var secs float64
		fmt.Sscan(args[2], &secs)
		tx, err := db.Begin()
		if err != nil {
			return err
		}
		tx.Exec(`INSERT INTO t(who, at) VALUES('hold', ?)`, time.Now().Format(time.RFC3339Nano))
		fmt.Println("hold: locked")
		time.Sleep(time.Duration(secs * float64(time.Second)))
		err = tx.Commit()
		fmt.Println("hold: committed", err)
		return err
	case "write":
		t := time.Now()
		tx, err := db.Begin()
		if err != nil {
			return err
		}
		wait := time.Since(t)
		tx.Exec(`INSERT INTO t(who, at) VALUES('write', ?)`, time.Now().Format(time.RFC3339Nano))
		err = tx.Commit()
		fmt.Printf("write: waited %.3f s for the lock; commit %v\n", wait.Seconds(), err)
		return err
	case "check":
		var s string
		var n int
		db.QueryRow("PRAGMA integrity_check").Scan(&s)
		db.QueryRow("SELECT count(*) FROM t").Scan(&n)
		fmt.Printf("check: integrity %s, rows %d\n", s, n)
	}
	return nil
}

// dbstat prints bytes per table and index, from SQLite's dbstat.
func dbstatMain(args []string) error {
	db, err := openDB(args[0])
	if err != nil {
		return err
	}
	defer db.Close()
	rows, err := db.Query(`SELECT name, sum(pgsize) FROM dbstat GROUP BY name`)
	if err != nil {
		return err
	}
	out := map[string]int64{}
	for rows.Next() {
		var n string
		var s int64
		rows.Scan(&n, &s)
		out[n] = s
	}
	rows.Close()
	var hist int64
	db.QueryRow(`SELECT count(*) FROM history`).Scan(&hist)
	out["_history_rows"] = hist
	keys := make([]string, 0, len(out))
	for k := range out {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	b, _ := json.Marshal(out)
	fmt.Println(string(b))
	return nil
}
