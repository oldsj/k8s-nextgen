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
	case "seedn":
		os.Exit(rtbSeedN(os.Args[2:]))
	case "grow":
		os.Exit(rtbGrow(os.Args[2:]))
	case "fair":
		os.Exit(rtbFair(os.Args[2:]))
	case "pin":
		os.Exit(rtbPin(os.Args[2:]))
	case "exec":
		db, err := sql.Open("sqlite", "file:"+dbPath)
		if err == nil {
			for _, q := range os.Args[2:] {
				if _, err = db.Exec(q); err != nil {
					break
				}
			}
		}
		if err != nil {
			fmt.Println(err)
			os.Exit(1)
		}
		os.Exit(0)
	case "copyonce":
		os.Exit(rtbCopyOnce(os.Args[2:]))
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
	smp := startSampler(cfg.cgRoot)
	cpu0 := cpuTimes()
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
	fmt.Println(smp.stop())
	fmt.Println(cpuSince(cpu0))
	fmt.Println(rcStats(sup))
	return 0
}

// ---- harness3 additions ----

type cpuT struct {
	self, kids time.Duration
	wall       time.Time
}

func cpuTimes() cpuT {
	var a, b syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &a)
	syscall.Getrusage(syscall.RUSAGE_CHILDREN, &b)
	tv := func(t syscall.Timeval) time.Duration { return time.Duration(t.Nano()) }
	return cpuT{tv(a.Utime) + tv(a.Stime), tv(b.Utime) + tv(b.Stime), time.Now()}
}

func cpuSince(c cpuT) string {
	n := cpuTimes()
	w := time.Since(c.wall).Seconds()
	return fmt.Sprintf("supervisor CPU %.2f s (%.0f%% of one CPU); reaped workers CPU %.2f s", (n.self - c.self).Seconds(), 100*(n.self-c.self).Seconds()/w, (n.kids - c.kids).Seconds())
}

func rcStats(sup *supervisor) string {
	if sup.copy == nil {
		return "read copy: off"
	}
	sup.copy.mu.Lock()
	defer sup.copy.mu.Unlock()
	var cd []time.Duration
	for _, u := range sup.copy.Stats.CopyUS {
		cd = append(cd, time.Duration(u)*time.Microsecond)
	}
	return fmt.Sprintf("read copy: %d copies, copy time p50=%s max=%s, old copies still referenced=%d", sup.copy.Stats.Copies, ms(rpct(cd, .5)), ms(rpct(cd, 1)), len(sup.copy.old))
}

// sampler: every 5 ms, the processes in each slot cgroup. A slot with two
// processes holds a killed worker that has not exited next to its
// replacement.
type sampler struct {
	quit                       chan struct{}
	done                       chan string
}

func startSampler(root string) *sampler {
	s := &sampler{quit: make(chan struct{}), done: make(chan string, 1)}
	go func() {
		maxSlot, maxTotal, multi, samples := 0, 0, 0, 0
		var maxCur int64
		for {
			select {
			case <-s.quit:
				s.done <- fmt.Sprintf("sampler: %d samples; max processes in one slot=%d, in all slots=%d; samples with a slot holding 2+ processes=%d; max slot memory.current then=%.1f MB", samples, maxSlot, maxTotal, multi, float64(maxCur)/(1<<20))
				return
			case <-time.After(5 * time.Millisecond):
			}
			if root == "" {
				continue
			}
			samples++
			slots, _ := filepath.Glob(filepath.Join(root, "t", "*", "slot*"))
			total, two := 0, false
			for _, sl := range slots {
				b, _ := os.ReadFile(filepath.Join(sl, "cgroup.procs"))
				n := len(strings.Fields(string(b)))
				total += n
				if n > maxSlot {
					maxSlot = n
				}
				if n >= 2 {
					two = true
					var c int64
					if b, err := os.ReadFile(filepath.Join(sl, "memory.current")); err == nil {
						fmt.Sscan(string(b), &c)
					}
					if c > maxCur {
						maxCur = c
					}
				}
			}
			if two {
				multi++
			}
			if total > maxTotal {
				maxTotal = total
			}
		}
	}()
	return s
}

func (s *sampler) stop() string { close(s.quit); return <-s.done }

func rtbSeedN(argv []string) int {
	fs := flag.NewFlagSet("seedn", flag.ExitOnError)
	n := fs.Int("n", 32, "tenants root/v1..vN")
	objs := fs.Int("objs", 2000, "instances per tenant")
	fs.Parse(argv)
	db, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	defer db.Close()
	var st []string
	for i := 1; i <= *n; i++ {
		t := fmt.Sprintf("root/v%d", i)
		st = append(st, fmt.Sprintf(`INSERT INTO tenants VALUES('%s','root')`, t),
			fmt.Sprintf(`INSERT INTO grants VALUES('v%d','%s','2026-01-01T00:00:00Z','9999-01-01T00:00:00Z')`, i, t),
			fmt.Sprintf(`WITH RECURSIVE s(j) AS (SELECT 0 UNION ALL SELECT j+1 FROM s WHERE j<%d) INSERT INTO objects SELECT %d+j,'%s',2,1,'v%d-'||j,'{"node":"n1","state":"running","revision":7}','2026-11-30T00:00:00Z','9999-12-31T00:00:00Z' FROM s`, *objs-1, 50000000+100000*i, t, i))
	}
	for i := 1; i <= 8; i++ {
		t := fmt.Sprintf("root/a/c%d", i)
		st = append(st, fmt.Sprintf(`INSERT INTO tenants VALUES('%s','root/a')`, t),
			fmt.Sprintf(`INSERT INTO grants VALUES('ca%d','%s','2026-01-01T00:00:00Z','9999-01-01T00:00:00Z')`, i, t))
	}
	for i := 1; i <= 64; i++ {
		st = append(st, fmt.Sprintf(`INSERT INTO grants VALUES('e%d','root/a','2026-01-01T00:00:00Z','2026-02-01T00:00:00Z')`, i))
	}
	for _, q := range st {
		if _, err := db.Exec(q); err != nil {
			fmt.Println(err, q)
			return 1
		}
	}
	fmt.Printf("added root/v1..v%d (%d instances each), root/a/c1..c8 (actors ca1..ca8), expired actors e1..e64\n", *n, *objs)
	return 0
}

func rtbGrow(argv []string) int {
	fs := flag.NewFlagSet("grow", flag.ExitOnError)
	mb := fs.Int64("mb", 170, "")
	fs.Parse(argv)
	db, err := sql.Open("sqlite", "file:"+dbPath)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	defer db.Close()
	db.SetMaxOpenConns(1)
	db.Exec(`INSERT OR IGNORE INTO tenants VALUES('root/fill','root')`)
	pad := strings.Repeat("p", 900)
	var start int64
	db.QueryRow(`SELECT coalesce(max(id), 900000000) + 1 FROM objects WHERE tenant = 'root/fill'`).Scan(&start)
	for b := int64(0); ; b++ {
		st, _ := os.Stat(dbPath)
		if st.Size() >= *mb<<20 {
			fmt.Printf("store %.0f MB\n", float64(st.Size())/(1<<20))
			return 0
		}
		if _, err := db.Exec(fmt.Sprintf(`WITH RECURSIVE s(j) AS (SELECT 0 UNION ALL SELECT j+1 FROM s WHERE j<49999) INSERT INTO objects SELECT %d+j,'root/fill',2,1,'f'||j,'{"node":"n1","pad":"%s"}','2026-11-30T00:00:00Z','9999-12-31T00:00:00Z' FROM s`, start+50000*b, pad)); err != nil {
			fmt.Println(err)
			return 1
		}
	}
}

// fair: -steady actors run -sk loops each of -attack back to back; -burst
// actors each send -bn concurrent -bq queries every -every; bob runs his
// ordinary query in a loop. Reports each group.
func rtbFair(argv []string) int {
	fs := flag.NewFlagSet("fair", flag.ExitOnError)
	execM := fs.String("exec", "pool", "")
	steady := fs.String("steady", "alice", "")
	sk := fs.Int("sk", 1, "")
	attack := fs.String("attack", "SELECT count(*) FROM instance a, instance b", "")
	burst := fs.String("burst", "", "")
	bn := fs.Int("bn", 4, "")
	bq := fs.String("bq", "SELECT count(*) FROM instance a, instance b WHERE a.name < 'x' LIMIT 1", "")
	every := fs.Duration("every", 500*time.Millisecond, "")
	vsql := fs.String("vsql", "SELECT name, node FROM instance ORDER BY node, name LIMIT 20", "")
	dur := fs.Duration("for", 6*time.Second, "")
	fs.Parse(argv)
	cfg := supervisorConfigFromEnv()
	sup := newSupervisor(*execM, cfg)
	defer sup.close()
	for i := 0; i < 10; i++ {
		sup.run(wreq{ID: newRef(), Actor: "bob", Mode: "v", SQL: *vsql})
	}
	var st, bt, vt tally
	stop := time.Now().Add(*dur)
	var wg sync.WaitGroup
	if *steady != "" {
		for _, a := range strings.Split(*steady, ",") {
			for i := 0; i < *sk; i++ {
				wg.Add(1)
				go func(a string) {
					defer wg.Done()
					for time.Now().Before(stop) {
						st.add(sup.run(wreq{ID: newRef(), Actor: a, Mode: "v", SQL: *attack}))
					}
				}(a)
			}
		}
	}
	if *burst != "" {
		for bi, a := range strings.Split(*burst, ",") {
			wg.Add(1)
			go func(a string, bi int) {
				defer wg.Done()
				time.Sleep(time.Duration(bi) * 37 * time.Millisecond)
				for time.Now().Before(stop) {
					t := time.Now()
					var bw sync.WaitGroup
					for j := 0; j < *bn; j++ {
						bw.Add(1)
						go func() { defer bw.Done(); bt.add(sup.run(wreq{ID: newRef(), Actor: a, Mode: "v", SQL: *bq})) }()
					}
					bw.Wait()
					time.Sleep(*every - time.Since(t))
				}
			}(a, bi)
		}
	}
	time.Sleep(50 * time.Millisecond)
	for time.Now().Before(stop) {
		vt.add(sup.run(wreq{ID: newRef(), Actor: "bob", Mode: "v", SQL: *vsql}))
		time.Sleep(20 * time.Millisecond)
	}
	wg.Wait()
	fmt.Printf("steady (%s x%d): %s\n", *steady, *sk, st.String())
	fmt.Printf("bursts (%s, %d every %v): %s\n", *burst, *bn, *every, bt.String())
	fmt.Printf("bob: %s\n", vt.String())
	return 0
}

// pin: each of -tenants actors runs -k queries at once, one tenant per
// -gap, then everything idles -idle. Reports the read copies that are
// deleted but still open, and the idle workers.
func rtbPin(argv []string) int {
	fs := flag.NewFlagSet("pin", flag.ExitOnError)
	execM := fs.String("exec", "pool", "")
	tenants := fs.String("tenants", "", "")
	k := fs.Int("k", 4, "")
	gap := fs.Duration("gap", 1100*time.Millisecond, "")
	idle := fs.Duration("idle", 3*time.Second, "")
	q := fs.String("q", "SELECT count(*) FROM instance", "")
	fs.Parse(argv)
	cfg := supervisorConfigFromEnv()
	sup := newSupervisor(*execM, cfg)
	defer sup.close()
	out := map[string]int{}
	var mu sync.Mutex
	for _, a := range strings.Split(*tenants, ",") {
		var wg sync.WaitGroup
		for i := 0; i < *k; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				r := sup.run(wreq{ID: newRef(), Actor: a, Mode: "v", SQL: *q})
				mu.Lock()
				out[r.Over+"|"+firstWords(r.Detail)]++
				mu.Unlock()
			}()
		}
		wg.Wait()
		time.Sleep(*gap)
	}
	time.Sleep(*idle)
	fmt.Println("outcomes:", out)
	dir := filepath.Join(filepath.Dir(dbPath), "readcopy")
	live, _ := filepath.Glob(filepath.Join(dir, "*.db"))
	held := map[string]int64{}
	procs := 0
	pids, _ := filepath.Glob("/proc/[0-9]*/fd/*")
	seen := map[string]bool{}
	for _, fd := range pids {
		l, err := os.Readlink(fd)
		if err != nil || !strings.HasPrefix(l, dir) {
			continue
		}
		pid := strings.Split(fd, "/")[2]
		if !seen[pid] {
			seen[pid] = true
			procs++
		}
		if strings.HasSuffix(l, "(deleted)") {
			if st, err := os.Stat(fd); err == nil {
				held[l] = st.Size()
			}
		}
	}
	var sum int64
	for _, v := range held {
		sum += v
	}
	var cur int64
	slots, _ := filepath.Glob(filepath.Join(cfg.cgRoot, "t", "*", "slot*"))
	nproc := 0
	for _, sl := range slots {
		var c int64
		if b, err := os.ReadFile(filepath.Join(sl, "memory.current")); err == nil {
			fmt.Sscan(string(b), &c)
		}
		cur += c
		b, _ := os.ReadFile(filepath.Join(sl, "cgroup.procs"))
		nproc += len(strings.Fields(string(b)))
	}
	fmt.Printf("copies on disk (listed)=%d; deleted copies still open=%d totalling %.1f MB, held by %d processes\n", len(live), len(held), float64(sum)/(1<<20), procs)
	fmt.Printf("idle worker processes=%d in %d slot cgroups, memory.current sum=%.1f MB; supervisor peak RSS=%.0f MB\n", nproc, len(slots), float64(cur)/(1<<20), selfRSSMB())
	fmt.Println(rcStats(sup))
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

// copyonce: the builder's read-copy refresh (VACUUM INTO) once, while a
// writer inserts a 4 kB row every 20 ms with a PASSIVE checkpoint after each
// and tries TRUNCATE every 5th. Writer statistics are for the copy's window.
func rtbCopyOnce(argv []string) int {
	fs := flag.NewFlagSet("copyonce", flag.ExitOnError)
	jmode := fs.String("journal", "wal", "")
	busy := fs.Int("busy", 0, "")
	nowrite := fs.Bool("nowrite", false, "")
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
	w.Exec(fmt.Sprintf("PRAGMA busy_timeout=%d", *busy))
	w.Exec("PRAGMA wal_checkpoint(TRUNCATE)")
	done := make(chan struct{})
	var lat []time.Duration
	fails, ok, tries, resets := 0, 0, 0, 0
	var maxWal int64
	payload := strings.Repeat("x", 4000)
	finished := make(chan struct{})
	go func() {
		defer close(finished)
		for i := 0; ; i++ {
			select {
			case <-done:
				return
			default:
			}
			if *nowrite {
				time.Sleep(time.Millisecond)
				continue
			}
			t := time.Now()
			_, err := w.Exec(`INSERT INTO tenants VALUES(?, 'root')`, fmt.Sprintf("c%d-%d-%s", time.Now().UnixNano(), i, payload))
			lat = append(lat, time.Since(t))
			if err != nil {
				fails++
			} else {
				ok++
			}
			var b, l, d int
			w.QueryRow("PRAGMA wal_checkpoint(PASSIVE)").Scan(&b, &l, &d)
			if i%5 == 0 {
				w.QueryRow("PRAGMA wal_checkpoint(TRUNCATE)").Scan(&b, &l, &d)
				tries++
				if b == 0 {
					resets++
				}
			}
			if st, _ := os.Stat(dbPath + "-wal"); st != nil && st.Size() > maxWal {
				maxWal = st.Size()
			}
			time.Sleep(20 * time.Millisecond)
		}
	}()
	time.Sleep(100 * time.Millisecond)
	st0, _ := os.Stat(dbPath)
	t := time.Now()
	rc, err := startReadCopy(dbPath, time.Hour)
	d := time.Since(t)
	close(done)
	<-finished
	if err != nil {
		fmt.Println("copy:", err)
		return 1
	}
	cs, _ := os.Stat(rc.path)
	rc.stop()
	fmt.Printf("journal=%s store %.0f MB: copy %.0f MB in %s; writer during the copy: %d ok, %d failed, latency p50=%s p99=%s max=%s; TRUNCATE %d of %d; WAL max %.1f MB\n",
		jm, float64(st0.Size())/(1<<20), float64(cs.Size())/(1<<20), ms(d), ok, fails, ms(rpct(lat, .5)), ms(rpct(lat, .99)), ms(rpct(lat, 1)), resets, tries, float64(maxWal)/(1<<20))
	return 0
}
