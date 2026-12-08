package main

import (
	"fmt"
	"net/http"
	"sort"
	"sync"
	"sync/atomic"
	"time"
)

// attackFair: the fair queue's bound on a real server.
func attackFair() bool {
	ok := true
	who := []string{"owner", "a", "b", "n", "r", "h"}
	for i := 0; i < 8; i++ {
		who = append(who, fmt.Sprintf("l%d", i))
	}
	tf, tok := makeTokens("fair", who...)
	s := newServer("fair", tf, nil)
	s.start()
	defer s.stop()
	o := s.as(tok["owner"])
	for _, t := range []string{"tl", "ta", "tb", "tr"} {
		o.tenant(t, "root")
	}

	var seq atomic.Int64
	// runaway runs closed-loop writers until stop; each retries a refusal after 5 ms.
	runaway := func(tenant string, actors []string, perActor int, stop *atomic.Bool, committed, refused *atomic.Int64) *sync.WaitGroup {
		var wg sync.WaitGroup
		for _, a := range actors {
			for i := 0; i < perActor; i++ {
				wg.Add(1)
				go func(a string) {
					defer wg.Done()
					c := s.as(tok[a])
					for !stop.Load() {
						code, _, err := c.apply(tenant, "", wl(fmt.Sprintf("x%d", seq.Add(1))))
						switch {
						case err == nil && code == 200:
							committed.Add(1)
						case err == nil && code == http.StatusTooManyRequests:
							refused.Add(1)
							time.Sleep(5 * time.Millisecond)
						}
					}
				}(a)
			}
		}
		return &wg
	}
	sample := func(tenant, actor string, n int, limit time.Duration) []time.Duration {
		c := s.as(tok[actor])
		c.h.Timeout = limit
		var out []time.Duration
		for i := 0; i < n; i++ {
			t0 := time.Now()
			code, r, err := c.apply(tenant, "", wl(fmt.Sprintf("nc%d", seq.Add(1))))
			d := time.Since(t0)
			if err != nil || code != 200 {
				say("    %s/%s sample %d: HTTP %d %v %s after %v", tenant, actor, i, code, err, r.short(), d.Round(time.Millisecond))
				d = limit
			}
			out = append(out, d)
			time.Sleep(150 * time.Millisecond)
		}
		return out
	}
	show := func(label string, ds []time.Duration) time.Duration {
		sort.Slice(ds, func(i, j int) bool { return ds[i] < ds[j] })
		st := o.status()
		say("%-58s p50 %6.1f ms, max %7.1f ms; admit_recent_p50_ms %v, admit_recent_max_ms %v", label,
			float64(ds[len(ds)/2].Microseconds())/1000, float64(ds[len(ds)-1].Microseconds())/1000, st["admit_recent_p50_ms"], st["admit_recent_max_ms"])
		return ds[len(ds)-1]
	}

	// Phase 1: 64 runaway writers in 8 actors of tenant L.
	var stop atomic.Bool
	var com, ref atomic.Int64
	var ls []string
	for i := 0; i < 8; i++ {
		ls = append(ls, fmt.Sprintf("l%d", i))
	}
	wg := runaway("tl", ls, 8, &stop, &com, &ref)
	time.Sleep(time.Second)
	base := show("idle baseline unavailable; newcomer in A (runaway in L)", sample("ta", "a", 15, 5*time.Second))
	show("newcomer in B (runaway in L)", sample("tb", "b", 15, 5*time.Second))
	show("newcomer actor n in L itself", sample("tl", "n", 15, 5*time.Second))
	stop.Store(true)
	wg.Wait()
	say("phase 1 runaway: committed %d, refused over share %d", com.Load(), ref.Load())
	_ = base

	// Phase 2: a runaway with only two closed-loop writers, in R and then in A's own tenant.
	for _, rt := range []string{"tr", "ta"} {
		var stop2 atomic.Bool
		var c2, r2 atomic.Int64
		wg2 := runaway(rt, []string{"r"}, 2, &stop2, &c2, &r2)
		time.Sleep(time.Second)
		worst := show(fmt.Sprintf("2 closed-loop writers in %s; newcomer h in A", rt), sample("ta", "h", 10, 5*time.Second))
		stop2.Store(true)
		wg2.Wait()
		say("    runaway committed %d, refused %d", c2.Load(), r2.Load())
		if worst >= 5*time.Second {
			broke(&ok, "with 2 closed-loop writers in %s, a newcomer in A waited 5 s or more (timed out)", rt)
		} else if worst > 500*time.Millisecond {
			broke(&ok, "with 2 closed-loop writers in %s, a newcomer in A waited %v", rt, worst)
		}
	}
	invariants(&ok, o, "after the fairness runs")
	return ok
}
