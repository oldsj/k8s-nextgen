package main

// qs ckpt (fix round, B2): does killing the worker bound how long a reader
// holds a snapshot? A long uninterruptible query (the first function list,
// QS_LEGACY=1 in the worker) runs in a worker; a writer in this process
// inserts and checkpoints every 100 ms and reports what it got.

import (
	"database/sql"
	"flag"
	"fmt"
	"os"
	"time"
)

func cmdCkpt(argv []string) int {
	fs := flag.NewFlagSet("ckpt", flag.ExitOnError)
	execM := fs.String("exec", "proc", "inproc or proc")
	dur := fs.Duration("for", 3*time.Second, "how long the writer runs")
	wal := fs.Bool("wal", false, "switch the database to WAL first")
	fs.Parse(argv)
	os.Setenv("QS_LEGACY", "1") // the worker needs instr to run long
	legacy = true
	w, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	w.SetMaxOpenConns(1)
	var jm string
	if *wal {
		w.QueryRow("PRAGMA journal_mode=wal").Scan(&jm)
	}
	w.Exec("PRAGMA busy_timeout=0")
	w.QueryRow("PRAGMA journal_mode").Scan(&jm)
	fmt.Println("journal_mode:", jm)
	long := "SELECT count(*), instr(printf('%.*c', 800000, 'a'), printf('%.*c', 400000, 'a') || 'b') FROM workload"
	done := make(chan *wres, 1)
	t0 := time.Now()
	go func() {
		rq := wreq{ID: newRef(), Actor: "alice", Mode: "v", SQL: long}
		if *execM == "inproc" {
			meta := openMeta()
			v, _ := openV(dbPath)
			r := runRequest(meta, v, rq)
			v.close()
			meta.Close()
			done <- r
			return
		}
		cfg := supervisorConfigFromEnv()
		if os.Getenv("QS_READ_COPY") == "" {
			cfg.readCopy = 0 // this measures the kill, so read the live store
		}
		sup := newSupervisor("proc", cfg)
		done <- sup.run(rq)
		sup.close()
	}()
	var ended time.Duration
	firstOK := time.Duration(-1)
	for i := 0; time.Since(t0) < *dur; i++ {
		time.Sleep(100 * time.Millisecond)
		select {
		case r := <-done:
			ended = time.Since(t0)
			fmt.Printf("%6.0f ms  query ended: over=%s killed=%v elapsed=%.0f ms\n", ms64(ended), r.Over, r.Killed, float64(r.ElapsedUS)/1000)
		default:
		}
		at := time.Since(t0)
		_, ierr := w.Exec(fmt.Sprintf("INSERT INTO tenants VALUES('ck-%d-%d','root')", time.Now().UnixNano(), i))
		res := ""
		if jm == "wal" {
			var busy, logn, ck int
			w.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&busy, &logn, &ck)
			res = fmt.Sprintf("checkpoint busy=%d log=%d done=%d", busy, logn, ck)
			if busy == 0 && firstOK < 0 {
				firstOK = at
			}
		} else if ierr == nil && firstOK < 0 {
			firstOK = at
		}
		ins := "insert ok"
		if ierr != nil {
			ins = "insert: " + ierr.Error()
		}
		fmt.Printf("%6.0f ms  %s  %s\n", ms64(at), ins, res)
	}
	if firstOK < 0 {
		fmt.Printf("no write+checkpoint went through in %v\n", *dur)
	} else {
		fmt.Printf("first write+checkpoint that went through: %.0f ms after the query started\n", ms64(firstOK))
	}
	return 0
}

func ms64(d time.Duration) float64 { return float64(d.Microseconds()) / 1000 }
