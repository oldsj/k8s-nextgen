package main

// Second pass, at f285bcb: the fair queue on a real server.

import (
	"fmt"
	"net/http"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

func idx(r result) int64 {
	// An index prints as "term.index".
	x := fmt.Sprint(r.Index)
	if i := strings.LastIndex(x, "."); i >= 0 {
		x = x[i+1:]
	}
	n, _ := strconv.ParseInt(x, 10, 64)
	return n
}

func attackFair2() bool {
	ok := true
	who := []string{"owner", "loop", "v", "w", "big"}
	for i := 0; i < 8; i++ {
		who = append(who, fmt.Sprintf("r%d", i))
	}
	tf, tok := makeTokens("fair2", who...)
	s := newServer("fair2", tf, nil)
	s.start()
	defer s.stop()
	o := s.as(tok["owner"])
	for _, t := range []string{"tr", "tv", "fz", "tbig"} {
		o.tenant(t, "root")
	}
	var seq atomic.Int64

	// closedLoop runs k writers, each sending its next request as soon as its last returns.
	closedLoop := func(tenant string, actors []string, k int, stop *atomic.Bool, big bool) (*sync.WaitGroup, *atomic.Int64, *atomic.Int64) {
		var wg sync.WaitGroup
		var com, ref atomic.Int64
		for i := 0; i < k; i++ {
			wg.Add(1)
			go func(a string) {
				defer wg.Done()
				c := s.as(tok[a])
				for !stop.Load() {
					var ch []chg
					if big {
						ch = bigChangeset(fmt.Sprintf("b%d", seq.Add(1)), 1000)
					} else {
						ch = []chg{wl(fmt.Sprintf("x%d", seq.Add(1)))}
					}
					code, _, err := c.apply(tenant, "", ch...)
					switch {
					case err == nil && code == 200:
						com.Add(1)
					case err == nil && code == http.StatusTooManyRequests:
						ref.Add(1)
					}
				}
			}(actors[i%len(actors)])
		}
		return &wg, &com, &ref
	}
	// victim applies n times, one at a time, and reports the worst time and the worst number of
	// log entries committed between its send and its own (its index minus the applied index read
	// just before it sent, so one or two more than the turns it waited).
	victim := func(tenant, actor string, n int) (time.Duration, int64) {
		c := s.as(tok[actor])
		var worst time.Duration
		var gap int64
		for i := 0; i < n; i++ {
			before := int64(o.status()["applied"])
			t0 := time.Now()
			code, r, err := c.apply(tenant, "", wl(fmt.Sprintf("v%d", seq.Add(1))))
			d := time.Since(t0)
			if err != nil || code != 200 {
				say("    victim %s/%s: HTTP %d %v %s", tenant, actor, code, err, r.short())
				return 999 * time.Second, -1
			}
			worst = max(worst, d)
			gap = max(gap, idx(r)-before)
			time.Sleep(20 * time.Millisecond)
		}
		return worst, gap
	}
	turnMs := func() (float64, float64) {
		st := o.status()
		return st["admit_recent_p50_ms"], st["admit_recent_max_ms"]
	}

	// G1: closed-loop runaways of 1 to 8 writers, as one actor and as one actor each; the
	// victim in another tenant and in the runaway's tenant.
	for _, oneActor := range []bool{true, false} {
		for _, vt := range []string{"tv", "tr"} {
			line := ""
			for k := 1; k <= 8; k++ {
				actors := []string{"loop"}
				if !oneActor {
					actors = nil
					for i := 0; i < k; i++ {
						actors = append(actors, fmt.Sprintf("r%d", i))
					}
				}
				var stop atomic.Bool
				wg, com, ref := closedLoop("tr", actors, k, &stop, false)
				time.Sleep(300 * time.Millisecond)
				worst, gap := victim(vt, "v", 5)
				p50, mx := turnMs()
				stop.Store(true)
				wg.Wait()
				line += fmt.Sprintf(" k=%d:%.1fms/%d", k, float64(worst.Microseconds())/1000, gap)
				if worst > time.Duration(3*mx+50)*time.Millisecond || worst > 500*time.Millisecond {
					broke(&ok, "G1: runaway of %d (one actor %v), victim in %s: %v, over 3 turns of %.1f ms + 50 ms", k, oneActor, vt, worst, mx)
				}
				_ = p50
				_, _ = com, ref
			}
			say("G1  closed loop in tr, one actor %-5v, victim in %s: worst of 5 (ms / entries between send and commit):%s", oneActor, vt, line)
		}
	}

	// G2: fresh tenants. The attacker makes B tenants in one changeset, then sends one request
	// into each at once; the victim, a tenant served before, sends right after.
	for _, B := range []int{0, 100, 1000} {
		var ch []chg
		for i := 0; i < B; i++ {
			ch = append(ch, put("tenant", fmt.Sprintf("f%d-%d", B, i), map[string]any{"description": "x"}))
		}
		if B > 0 {
			code, r, _ := o.apply("fz", "", ch...)
			if code != 200 {
				say("G2  making %d tenants in one changeset: HTTP %d %s", B, code, r.short())
				continue
			}
		}
		victim("tv", "v", 1)
		var wg sync.WaitGroup
		var started atomic.Int64
		for i := 0; i < B; i++ {
			wg.Add(1)
			go func(i int) {
				defer wg.Done()
				c := s.as(tok["loop"])
				started.Add(1)
				c.apply(fmt.Sprintf("fz/f%d-%d", B, i), "", wl("w"))
			}(i)
		}
		for started.Load() < int64(B) {
			time.Sleep(time.Millisecond)
		}
		time.Sleep(20 * time.Millisecond)
		worst, gap := victim("tv", "v", 1)
		wg.Wait()
		p50, _ := turnMs()
		say("G2  %4d fresh tenants each send one request, then the victim (served before) sends: victim took %.1f ms, %d entries between send and commit (turn p50 %.2f ms)", B, float64(worst.Microseconds())/1000, gap, p50)
	}

	// G3: large and small. Two closed-loop writers of 1,000-object changesets; the victim
	// writes one small object, in another tenant.
	{
		var stop atomic.Bool
		wg, com, _ := closedLoop("tbig", []string{"big"}, 2, &stop, true)
		time.Sleep(2 * time.Second)
		var ds []time.Duration
		gap := int64(0)
		for i := 0; i < 8; i++ {
			d, g := victim("tv", "v", 1)
			ds = append(ds, d)
			gap = max(gap, g)
		}
		_, mx := turnMs()
		stop.Store(true)
		wg.Wait()
		sort.Slice(ds, func(i, j int) bool { return ds[i] < ds[j] })
		say("G3  2 closed-loop writers of 1,000-object changesets (%d committed): victim's small apply p50 %.0f ms, max %.0f ms, at most %d entries between; admit_recent_max_ms %.0f",
			com.Load(), float64(ds[len(ds)/2].Milliseconds()), float64(ds[len(ds)-1].Milliseconds()), gap, mx)
		victim("tv", "v", 1)
		alone, _ := victim("tv", "v", 3)
		say("    the victim alone afterwards: %.1f ms", float64(alone.Microseconds())/1000)
	}
	invariants(&ok, o, "after the fair queue runs")
	return ok
}
