package main

// Red team B retest harness: the builder's fix-round code, unchanged, plus
// this file. It drives the builder's supervisor (newSupervisor, run) the way
// a control plane would, with several actors at once, and reads the worker
// cgroups' memory.peak and memory.events afterwards.
//   harness2 seedx                      add actors a2..a4 and t1..t8 to QS_DB
//   harness2 multi [flags]              attackers x k concurrent loops + a victim
//   harness2 walhold [flags]            WAL growth while one tenant keeps slots busy
//   harness2 race [flags]               B6 stress, in process, one connection

import (
	"database/sql"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"syscall"
	"time"
)

func init() {
	if p := os.Getenv("QS_DB"); p != "" {
		dbPath = p
	}
	if len(os.Args) < 2 {
		return
	}
	switch os.Args[1] {
	case "seedx":
		os.Exit(rtbSeedx())
	case "multi":
		os.Exit(rtbMulti(os.Args[2:]))
	case "walhold":
		os.Exit(rtbWal(os.Args[2:]))
	case "race":
		os.Exit(rtbRace(os.Args[2:]))
	}
}

func rtbSeedx() int {
	db, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	defer db.Close()
	var actors []string
	actors = strings.Fields("a2 a3 a4 a5 a6 a7 a8 t1 t2 t3 t4 t5 t6 t7 t8")
	for i := 1; i <= 64; i++ {
		actors = append(actors, fmt.Sprintf("x%d", i))
	}
	for _, a := range actors {
		if _, err := db.Exec(`INSERT INTO grants VALUES(?, 'root/a', '2026-01-01T00:00:00Z', '9999-01-01T00:00:00Z')`, a); err != nil {
			fmt.Println(err)
			return 1
		}
	}
	fmt.Println("added actors a2..a8, t1..t8 reading root/a")
	return 0
}

func rpct(xs []time.Duration, q float64) time.Duration {
	if len(xs) == 0 {
		return 0
	}
	s := append([]time.Duration(nil), xs...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	return s[int(q*float64(len(s)-1))]
}

func selfRSSMB() float64 {
	var ru syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &ru)
	return float64(ru.Maxrss) / 1024 // KB on Linux
}

// cgPeaks reports the largest slot memory.peak and the total oom_kill count
// under the cgroup root.
func cgPeaks(root string) string {
	if root == "" {
		return "no cgroups"
	}
	var maxPeak int64
	var ooms int64
	var tenantPeak int64
	filepath.Walk(root, func(p string, info os.FileInfo, err error) error {
		if err != nil || !info.IsDir() || p == root {
			return nil
		}
		var n int64
		if b, err := os.ReadFile(filepath.Join(p, "memory.peak")); err == nil {
			fmt.Sscan(string(b), &n)
		}
		if strings.Contains(filepath.Base(p), "slot") {
			if n > maxPeak {
				maxPeak = n
			}
			if b, err := os.ReadFile(filepath.Join(p, "memory.events")); err == nil {
				for _, l := range strings.Split(string(b), "\n") {
					var k int64
					if _, err := fmt.Sscanf(l, "oom_kill %d", &k); err == nil {
						ooms += k
					}
				}
			}
		} else if n > tenantPeak {
			tenantPeak = n
		}
		return nil
	})
	return fmt.Sprintf("worker slot memory.peak max=%.1f MB, tenant dir max=%.1f MB, oom_kill=%d", float64(maxPeak)/(1<<20), float64(tenantPeak)/(1<<20), ooms)
}

type tally struct {
	mu   sync.Mutex
	out  map[string]int
	tot  []time.Duration
	late []time.Duration // ElapsedUS - deadline, when over time or killed
	wall []time.Duration // TotalUS - QueueUS - SpawnUS - deadline, killed or over time
	queue, run []time.Duration
}

func (t *tally) add(r *wres) {
	o := "ok"
	switch {
	case r.Over != "" && r.Killed:
		o = "over:" + r.Over + "(killed)"
	case r.Over != "":
		o = "over:" + r.Over
	case r.Err != "":
		o = "err:" + firstWords(r.Detail)
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.out == nil {
		t.out = map[string]int{}
	}
	t.out[o]++
	t.tot = append(t.tot, time.Duration(r.TotalUS)*time.Microsecond)
	t.queue = append(t.queue, time.Duration(r.QueueUS)*time.Microsecond)
	t.run = append(t.run, time.Duration(r.TotalUS-r.QueueUS)*time.Microsecond)
	if r.Over == "time" || r.Killed {
		t.late = append(t.late, time.Duration(r.ElapsedUS)*time.Microsecond-defaultBudget.deadline)
		t.wall = append(t.wall, time.Duration(r.TotalUS-r.QueueUS-r.SpawnUS)*time.Microsecond-defaultBudget.deadline)
	}
}

func (t *tally) String() string {
	var ks []string
	for k, v := range t.out {
		ks = append(ks, fmt.Sprintf("%s=%d", k, v))
	}
	sort.Strings(ks)
	return fmt.Sprintf("%s | queue p50=%s p99=%s | after admission p50=%s p99=%s | total p50=%s p99=%s max=%s | past deadline (from Started) p50=%s p99=%s max=%s | past deadline (total-queue-spawn) max=%s",
		strings.Join(ks, " "), ms(rpct(t.queue, .5)), ms(rpct(t.queue, .99)), ms(rpct(t.run, .5)), ms(rpct(t.run, .99)), ms(rpct(t.tot, .5)), ms(rpct(t.tot, .99)), ms(rpct(t.tot, 1)),
		ms(rpct(t.late, .5)), ms(rpct(t.late, .99)), ms(rpct(t.late, 1)), ms(rpct(t.wall, 1)))
}

func rtbMulti(argv []string) int {
	fs := flag.NewFlagSet("multi", flag.ExitOnError)
	execM := fs.String("exec", "proc", "proc or pool")
	attackers := fs.String("attackers", "alice", "comma-separated actors the attacker controls")
	k := fs.Int("k", 4, "concurrent loops per attacking actor")
	attack := fs.String("attack", "SELECT count(*) FROM instance a, instance b", "")
	amode := fs.String("amode", "v", "")
	victim := fs.String("victim", "bob", "")
	vsql := fs.String("vsql", "SELECT name, node FROM instance ORDER BY node, name LIMIT 20", "")
	dur := fs.Duration("for", 5*time.Second, "")
	base := fs.Int("base", 30, "")
	fs.Parse(argv)
	cfg := supervisorConfigFromEnv()
	sup := newSupervisor(*execM, cfg)
	defer sup.close()
	fmt.Printf("supervisor %s per-tenant=%d global=%d margin=%v cgroup=%q mem=%dMB heap=%dMB\n", *execM, cfg.perTenant, cfg.global, cfg.margin, cfg.cgRoot, cfg.workerMem>>20, cfg.workerHeap)
	vq := func() wreq { return wreq{ID: newRef(), Actor: *victim, Mode: "v", SQL: *vsql} }
	var vb tally
	for i := 0; i < *base && *victim != ""; i++ {
		vb.add(sup.run(vq()))
	}
	fmt.Printf("victim %s alone: %s\n", *victim, vb.String())
	var at, vt tally
	stop := time.Now().Add(*dur)
	var wg sync.WaitGroup
	for _, a := range strings.Split(*attackers, ",") {
		for i := 0; i < *k; i++ {
			wg.Add(1)
			go func(a string) {
				defer wg.Done()
				qs := strings.Split(*attack, ";;")
				for j := 0; time.Now().Before(stop); j++ {
					at.add(sup.run(wreq{ID: newRef(), Actor: a, Mode: *amode, SQL: qs[j%len(qs)]}))
				}
			}(a)
		}
	}
	time.Sleep(100 * time.Millisecond)
	for time.Now().Before(stop) {
		if *victim == "" {
			time.Sleep(10 * time.Millisecond)
			continue
		}
		vt.add(sup.run(vq()))
	}
	wg.Wait()
	fmt.Printf("attack (%s x%d each): %s\n", *attackers, *k, at.String())
	fmt.Printf("victim %s during: %s\n", *victim, vt.String())
	fmt.Printf("supervisor peak RSS=%.0f MB; %s\n", selfRSSMB(), cgPeaks(cfg.cgRoot))
	return 0
}

// walhold: a writer inserts every 20 ms and runs wal_checkpoint(PASSIVE);
// meanwhile -k loops of the attacker's query keep its slots busy. Reports the
// WAL file size over time and how often TRUNCATE could reset it.
func rtbWal(argv []string) int {
	fs := flag.NewFlagSet("walhold", flag.ExitOnError)
	execM := fs.String("exec", "pool", "")
	k := fs.Int("k", 4, "attacker loops")
	attack := fs.String("attack", "SELECT count(*) FROM instance a, instance b", "")
	dur := fs.Duration("for", 10*time.Second, "")
	jmode := fs.String("journal", "wal", "wal or delete")
	fs.Parse(argv)
	w, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	w.SetMaxOpenConns(1)
	var jm string
	w.QueryRow("PRAGMA journal_mode=" + *jmode).Scan(&jm)
	w.Exec("PRAGMA wal_autocheckpoint=0")
	w.Exec("PRAGMA busy_timeout=" + envOr("RTB_BUSY_MS", "0"))
	var insLat []time.Duration
	w.Exec("PRAGMA wal_checkpoint(TRUNCATE)")
	fmt.Println("journal_mode:", jm)
	sup := newSupervisor(*execM, supervisorConfigFromEnv())
	defer sup.close()
	stop := time.Now().Add(*dur)
	var at tally
	var wg sync.WaitGroup
	for i := 0; i < *k; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			time.Sleep(time.Duration(i) * 55 * time.Millisecond) // stagger
			for time.Now().Before(stop) {
				at.add(sup.run(wreq{ID: newRef(), Actor: "alice", Mode: "v", SQL: *attack}))
			}
		}(i)
	}
	t0 := time.Now()
	resets, tries := 0, 0
	insErr := map[string]int{}
	insOK := 0
	payload := strings.Repeat("x", 4000)
	for i := 0; time.Now().Before(stop); i++ {
		ti := time.Now()
		_, err := w.Exec(`INSERT INTO tenants VALUES(?, 'root')`, fmt.Sprintf("w%d-%s", i, payload))
		insLat = append(insLat, time.Since(ti))
		if err != nil {
			insErr[firstWords(err.Error())]++
		} else {
			insOK++
		}
		var busy, log, done int
		w.QueryRow("PRAGMA wal_checkpoint(PASSIVE)").Scan(&busy, &log, &done)
		if i%25 == 0 {
			var b2, l2, d2 int
			w.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&b2, &l2, &d2)
			tries++
			if b2 == 0 {
				resets++
			}
			st, _ := os.Stat(dbPath + "-wal")
			var sz int64
			if st != nil {
				sz = st.Size()
			}
			fmt.Printf("%6.0f ms  wal=%6.1f MB  passive(log=%d done=%d)  truncate busy=%d\n", ms64(time.Since(t0)), float64(sz)/(1<<20), log, done, b2)
		}
		time.Sleep(20 * time.Millisecond)
	}
	wg.Wait()
	fmt.Printf("attacker: %s\n", at.String())
	fmt.Printf("TRUNCATE succeeded %d of %d tries; inserts ok %d, failed %v\n", resets, tries, insOK, insErr)
	fmt.Printf("insert latency p50=%s p99=%s max=%s\n", ms(rpct(insLat, .5)), ms(rpct(insLat, .99)), ms(rpct(insLat, 1)))
	return 0
}

// race: B6. One connection, the builder's exec (with the mutex and generation
// fix). A query sized to end near the deadline, then a victim query at once;
// -load background queries on other connections. Counts victim failures.
func rtbRace(argv []string) int {
	fs := flag.NewFlagSet("race", flag.ExitOnError)
	attack := fs.String("attack", "SELECT count(*) FROM (SELECT 1 FROM instance a, instance b LIMIT 530000)", "")
	vsql := fs.String("vsql", "SELECT count(*) FROM workload", "")
	dur := fs.Duration("for", 20*time.Second, "")
	load := fs.Int("load", 0, "")
	deadline := fs.Duration("deadline", 200*time.Millisecond, "")
	fs.Parse(argv)
	setupHeap(0)
	mk := func(q string) (*vconn, string, []any) {
		meta := openMeta()
		v, err := openV(dbPath)
		if err != nil {
			panic(err)
		}
		_, s, a, _, err := prepare(meta, v, request{actor: "alice", mode: "v", sql: q, guarded: true})
		if err != nil {
			panic(err)
		}
		return v, s, a
	}
	v, s, a := mk(*attack)
	b := defaultBudget
	b.deadline = *deadline
	t0 := time.Now()
	for i := 0; i < *load; i++ {
		lv, ls, la := mk("SELECT count(*) FROM instance a, instance b")
		go func() {
			for time.Since(t0) < *dur {
				lv.exec(ls, la, defaultBudget, nil)
			}
		}()
	}
	res := map[string]int{}
	for time.Since(t0) < *dur {
		r := v.exec(s, a, b, nil)
		switch {
		case r.over != "":
			res["attack over:"+r.over]++
		case r.err != nil:
			res["attack err"]++
		default:
			res["attack ok"]++
		}
		r2 := v.exec(*vsql, nil, b, nil)
		switch {
		case r2.err != nil:
			res["victim err: "+r2.err.Error()]++
		case r2.over != "":
			res["victim over:"+r2.over]++
		default:
			res["victim ok"]++
		}
	}
	fmt.Println(res)
	return 0
}
