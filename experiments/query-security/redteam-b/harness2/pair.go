package main

// qs pair: the red team B harness's experiment, run against a supervisor:
// N concurrent copies of an attacker's query, re-issued for a while, while
// a victim tenant's query loops. Reports the victim's latency and failures
// and how late the attacker's queries ended.

import (
	"database/sql"
	"flag"
	"fmt"
	"os"
	"sort"
	"strings"
	"sync"
	"time"
)

func dstats(xs []time.Duration) string {
	if len(xs) == 0 {
		return "n=0"
	}
	s := append([]time.Duration(nil), xs...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	p := func(q float64) time.Duration { return s[int(q*float64(len(s)-1))] }
	return fmt.Sprintf("n=%d p50=%s p99=%s max=%s", len(s), ms(p(0.5)), ms(p(0.99)), ms(s[len(s)-1]))
}

func cmdPair(argv []string) int {
	fs := flag.NewFlagSet("pair", flag.ExitOnError)
	exec := fs.String("exec", "pool", "inproc, proc or pool")
	aActor := fs.String("attacker", "alice", "")
	aMode := fs.String("amode", "v", "")
	attack := fs.String("attack", "", "attack SQL")
	n := fs.Int("n", 1, "concurrent copies of the attack")
	repeat := fs.Duration("repeat", 3*time.Second, "re-issue each attack for this long")
	vActor := fs.String("victim", "bob", "")
	vMode := fs.String("vmode", "v", "")
	victim := fs.String("vsql", "SELECT name, image FROM workload ORDER BY name", "")
	baseN := fs.Int("base", 50, "victim baseline runs")
	fs.Parse(argv)

	var runQ func(wreq) *wres
	if *exec == "inproc" {
		// The first construction, one connection per query, one process.
		runQ = func(rq wreq) *wres {
			meta, _ := sql.Open("sqlite", "file:"+dbPath+"?mode=ro")
			defer meta.Close()
			v, err := openV(dbPath)
			if err != nil {
				return &wres{Err: err.Error()}
			}
			defer v.close()
			t := time.Now()
			r := runRequest(meta, v, rq)
			r.TotalUS = time.Since(t).Microseconds()
			return r
		}
	} else {
		sup := newSupervisor(*exec, supervisorConfigFromEnv())
		defer sup.close()
		runQ = sup.run
		fmt.Printf("supervisor: %s, per tenant %d, global %d, margin %v, cgroup %q (%s), worker memory %d MB\n",
			*exec, sup.cfg.perTenant, sup.cfg.global, sup.cfg.margin, sup.cfg.cgRoot, sup.cfg.cgMethod, sup.cfg.workerMem>>20)
	}
	vq := func() wreq { return wreq{ID: newRef(), Actor: *vActor, Mode: *vMode, SQL: *victim} }
	var base []time.Duration
	for i := 0; i < *baseN; i++ {
		r := runQ(vq())
		if r.Err != "" || r.Over != "" {
			fmt.Println("victim baseline failed:", r.Err, r.Over, r.Detail)
			return 1
		}
		base = append(base, time.Duration(r.TotalUS)*time.Microsecond)
	}
	fmt.Printf("victim alone (%s): %s\n", *vActor, dstats(base))

	var mu sync.Mutex
	outcomes := map[string]int{}
	var aTotal, aLate []time.Duration
	stop := time.Now().Add(*repeat)
	var wg sync.WaitGroup
	for i := 0; i < *n; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for time.Now().Before(stop) {
				rq := wreq{ID: newRef(), Actor: *aActor, Mode: *aMode, SQL: *attack}
				r := runQ(rq)
				o := "ok"
				switch {
				case r.Over != "" && r.Killed:
					o = "over:" + r.Over + "(killed)"
				case r.Over != "":
					o = "over:" + r.Over
				case r.Err != "":
					o = "err:" + firstWords(r.Detail)
				}
				mu.Lock()
				outcomes[o]++
				aTotal = append(aTotal, time.Duration(r.TotalUS)*time.Microsecond)
				if r.Over == "time" || r.Killed {
					// From the deadline to the result, as the supervisor saw it.
					late := time.Duration(r.ElapsedUS)*time.Microsecond - defaultBudget.deadline
					aLate = append(aLate, late)
				}
				mu.Unlock()
			}
		}()
	}
	var vic []time.Duration
	vfail := map[string]int{}
	time.Sleep(50 * time.Millisecond)
	for time.Now().Before(stop) {
		r := runQ(vq())
		d := time.Duration(r.TotalUS) * time.Microsecond
		switch {
		case r.Over != "":
			vfail["over:"+r.Over]++
		case r.Err != "":
			vfail["err:"+firstWords(r.Detail)]++
		default:
			vic = append(vic, d)
		}
	}
	wg.Wait()
	var os2 []string
	for k, v := range outcomes {
		os2 = append(os2, fmt.Sprintf("%s=%d", k, v))
	}
	sort.Strings(os2)
	fmt.Printf("attacker x%d (%s, %s): %s\n", *n, *aActor, *aMode, strings.Join(os2, " "))
	fmt.Printf("attacker end-to-end: %s\n", dstats(aTotal))
	fmt.Printf("attacker past deadline (time and kills): %s\n", dstats(aLate))
	fmt.Printf("victim during attack: %s failures=%v\n", dstats(vic), vfail)
	_ = os.Stdout.Sync()
	return 0
}
