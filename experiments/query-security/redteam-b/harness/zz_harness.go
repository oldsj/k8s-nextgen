package main

// Red team B harness: the builder's code, unchanged, driven the way a
// control plane would drive it: one process, one connection per query,
// several tenants at once. Started by `harness pair ...` (see init).

import (
	"flag"
	"fmt"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"modernc.org/libc"
	sqlite3 "modernc.org/sqlite/lib"
)

func cmdBench([]string) {}

func init() {
	if p := os.Getenv("QS_DB"); p != "" {
		dbPath = p
	}
	if len(os.Args) > 1 && os.Args[1] == "pair" {
		os.Exit(pair(os.Args[2:]))
	}
	if len(os.Args) > 1 && os.Args[1] == "race" {
		os.Exit(race(os.Args[2:]))
	}
}

type one struct {
	v    *vconn
	sql  string
	args []any
	b    budget
}

func prep(actor, mode, q string) (*one, error) {
	meta := openMeta()
	v, err := openV(dbPath)
	if err != nil {
		return nil, err
	}
	_, sqlText, args, _, err := prepare(meta, v, request{actor: actor, mode: mode, sql: q, guarded: true})
	if err != nil {
		return nil, err
	}
	b := defaultBudget
	if d, ok := actorDeadline[actor]; ok {
		b.deadline = d
	}
	return &one{v, sqlText, args, b}, nil
}

func memUsed() int64 {
	tls := libc.NewTLS()
	defer tls.Close()
	return sqlite3.Xsqlite3_memory_used(tls)
}

func peakRSS() int64 {
	var ru syscall.Rusage
	syscall.Getrusage(syscall.RUSAGE_SELF, &ru)
	return ru.Maxrss // bytes on darwin
}

func stats(xs []time.Duration) string {
	if len(xs) == 0 {
		return "n=0"
	}
	s := append([]time.Duration(nil), xs...)
	sort.Slice(s, func(i, j int) bool { return s[i] < s[j] })
	p := func(q float64) time.Duration { return s[int(q*float64(len(s)-1))] }
	return fmt.Sprintf("n=%d p50=%s p99=%s max=%s", len(s), ms(p(0.5)), ms(p(0.99)), ms(s[len(s)-1]))
}

// pair: baseline the victim, then run N copies of the attack at once and
// loop the victim's query on its own connection until they all return.
func pair(argv []string) int {
	fs := flag.NewFlagSet("pair", flag.ExitOnError)
	aActor := fs.String("attacker", "alice", "")
	aMode := fs.String("amode", "v", "")
	attack := fs.String("attack", "", "attack SQL")
	n := fs.Int("n", 1, "concurrent copies of the attack")
	repeat := fs.Duration("repeat", 0, "re-issue each attack as soon as it returns, for this long")
	vActor := fs.String("victim", "bob", "")
	vMode := fs.String("vmode", "v", "")
	victim := fs.String("vsql", "SELECT name, image FROM workload ORDER BY name", "victim SQL")
	heap := fs.Int64("heap", 64, "MB")
	fs.Parse(argv)
	if *heap > 0 {
		setupHeap(*heap << 20)
	}
	vic, err := prep(*vActor, *vMode, *victim)
	if err != nil {
		fmt.Println("victim prep:", err)
		return 1
	}
	var base []time.Duration
	for i := 0; i < 200; i++ {
		r := vic.v.exec(vic.sql, vic.args, vic.b, nil)
		if r.err != nil || r.over != "" {
			fmt.Println("victim baseline failed:", r.err, r.over)
			return 1
		}
		base = append(base, r.elapsed)
	}
	fmt.Printf("victim baseline (%s, %s): %s rows=%d\n", *vActor, *victim, stats(base), 0)
	var atk []*one
	for i := 0; i < *n; i++ {
		a, err := prep(*aActor, *aMode, *attack)
		if err != nil {
			fmt.Println("attack prep:", err)
			return 1
		}
		atk = append(atk, a)
	}
	var peakMem atomic.Int64
	stop := make(chan struct{})
	go func() {
		for {
			select {
			case <-stop:
				return
			default:
			}
			if m := memUsed(); m > peakMem.Load() {
				peakMem.Store(m)
			}
			time.Sleep(time.Millisecond)
		}
	}()
	var wg sync.WaitGroup
	var running atomic.Int32
	var mu sync.Mutex
	outcomes := map[string]int{}
	var aEl, aLate []time.Duration
	t0 := time.Now()
	for _, a := range atk {
		wg.Add(1)
		running.Add(1)
		go func(a *one) {
			defer wg.Done()
			defer running.Add(-1)
			for {
				r := a.v.exec(a.sql, a.args, a.b, nil)
				o := "ok"
				if r.over != "" {
					o = "over:" + r.over
				} else if r.err != nil {
					o = "err:" + r.err.Error()
				}
				mu.Lock()
				outcomes[o]++
				aEl = append(aEl, r.elapsed)
				aLate = append(aLate, r.late)
				mu.Unlock()
				if time.Since(t0) >= *repeat {
					return
				}
			}
		}(a)
	}
	var during []time.Duration
	verr := map[string]int{}
	time.Sleep(2 * time.Millisecond)
	for running.Load() > 0 {
		r := vic.v.exec(vic.sql, vic.args, vic.b, nil)
		if r.err != nil || r.over != "" {
			k := r.over
			if r.err != nil {
				k = r.err.Error()
			}
			verr[k]++
			continue
		}
		during = append(during, r.elapsed)
	}
	wg.Wait()
	close(stop)
	wall := time.Since(t0)
	fmt.Printf("attack x%d (%s, %s): wall=%s outcomes=%v elapsed{%s} late{%s}\n", *n, *aActor, *aMode, ms(wall), outcomes, stats(aEl), stats(aLate))
	fmt.Printf("victim during attack: ok{%s} failures=%v\n", stats(during), verr)
	fmt.Printf("peak sqlite heap=%.1f MB  peak RSS=%.0f MB\n", float64(peakMem.Load())/(1<<20), float64(peakRSS())/(1<<20))
	_ = strings.Join
	return 0
}

// race: one connection reused by two tenants in turn, as a pool would. The
// attacker's query is sized to end near the deadline; count how often the
// following victim query fails with "interrupted".
func race(argv []string) int {
	fs := flag.NewFlagSet("race", flag.ExitOnError)
	attack := fs.String("attack", "", "attack SQL (alice, v)")
	victim := fs.String("vsql", "SELECT count(*) FROM workload", "victim SQL (alice, v)")
	dur := fs.Duration("for", 20*time.Second, "")
	load := fs.Int("load", 0, "background CPU-bound attack queries (own connections)")
	fs.Parse(argv)
	setupHeap(64 << 20)
	a, err := prep("alice", "v", *attack)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	t0 := time.Now()
	for i := 0; i < *load; i++ {
		l, err := prep("alice", "v", "SELECT count(*) FROM instance a, instance b")
		if err != nil {
			fmt.Println(err)
			return 1
		}
		go func() {
			for time.Since(t0) < *dur {
				l.v.exec(l.sql, l.args, l.b, nil)
			}
		}()
	}
	res := map[string]int{}
	var vlat []time.Duration
	for time.Since(t0) < *dur {
		r := a.v.exec(a.sql, a.args, a.b, nil)
		k := "attack ok"
		if r.over != "" {
			k = "attack over:" + r.over
		} else if r.err != nil {
			k = "attack err"
		}
		res[k]++
		// same connection, same scope, next request right away
		r2 := a.v.exec(*victim, nil, a.b, nil)
		switch {
		case r2.err != nil:
			res["victim err: "+r2.err.Error()]++
		case r2.over != "":
			res["victim over:"+r2.over]++
		default:
			res["victim ok"]++
			vlat = append(vlat, r2.elapsed)
		}
	}
	fmt.Println(res)
	fmt.Println("victim", stats(vlat))
	return 0
}
