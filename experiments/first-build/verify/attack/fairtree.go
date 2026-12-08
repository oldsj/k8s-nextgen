package main

// Stage 2 pass, part C: the fair queue that follows the tenant tree (plans/stage1b.md, "Second
// fixes after verification", A). fairtreesim drives the real fairq.Queue turn by turn with
// WaitIn, as admission does; fairtree runs on a real server.

import (
	"context"
	"errors"
	"fmt"
	"net/http"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

func init() {
	stage2Attacks["fairtreesim"] = attackFairTreeSim
	stage2Attacks["fairtree"] = attackFairTree
}

// tq is a turn-by-turn driver of the real queue. A path is "t1/t2/.../actor"; each tenant is
// placed under the ones before it on the path. A path starting with "!" is placed with no
// ancestors, as admission does when its ancestry read fails. A path starting with "?/" names the
// zero tenant with no ancestors, as admission does when it cannot read the tenant at all (key).
type tq struct {
	q      *fairq.Queue
	ids    map[string]ident.ID
	grants chan tqGrant
	cur    *fairq.Turn
	turns  int
}

type tqGrant struct {
	path string
	t    *fairq.Turn
}

func newTQ() *tq {
	s := &tq{q: fairq.New(fairq.Options{}), ids: map[string]ident.ID{}, grants: make(chan tqGrant, 1<<16)}
	t, _ := s.q.Wait(context.Background(), fairq.Key{Tenant: s.id("start"), Actor: "start"})
	s.cur = t
	return s
}

func (s *tq) id(n string) ident.ID {
	if x, ok := s.ids[n]; ok {
		return x
	}
	x := ident.New()
	s.ids[n] = x
	return x
}

func (s *tq) waiting() int {
	n := 0
	for _, w := range s.q.Stats().Waiting {
		n += w
	}
	return n
}

// send queues one request; false if refused over its actor's share.
func (s *tq) send(path string) bool {
	flat := strings.HasPrefix(path, "!")
	p := strings.Split(strings.TrimPrefix(path, "!"), "/")
	var anc []ident.ID
	if !flat {
		for i := range len(p) - 2 {
			anc = append(anc, s.id(strings.Join(p[:i+1], "/")))
		}
	}
	tenant := s.id(strings.Join(p[:len(p)-1], "/"))
	if p[0] == "?" {
		tenant, anc = ident.ID{}, nil
	}
	k := fairq.Key{Tenant: tenant, Actor: p[len(p)-1]}
	before := s.waiting()
	errc := make(chan error, 1)
	go func() {
		t, err := s.q.WaitIn(context.Background(), anc, k)
		if err != nil {
			errc <- err
			return
		}
		s.grants <- tqGrant{path, t}
	}()
	for {
		select {
		case err := <-errc:
			var over *fairq.OverShare
			if !errors.As(err, &over) {
				panic(err)
			}
			return false
		default:
		}
		if s.waiting() > before {
			return true
		}
		time.Sleep(5 * time.Microsecond)
	}
}

// step ends the turn in service and returns whose turn is next.
func (s *tq) step() string {
	s.cur.End()
	g := <-s.grants
	s.cur = g.t
	s.turns++
	return g.path
}

func attackFairTreeSim() bool {
	ok := true
	deep := func(top string, n int) string {
		p := top
		for i := 1; i <= n; i++ {
			p += fmt.Sprintf("/d%d", i)
		}
		return p
	}
	// keepFull tops up every path to its share, so the runaway always has turns waiting.
	keepFull := func(s *tq, paths []string) {
		for _, p := range paths {
			for s.send(p) {
			}
		}
	}
	// waitTurns sends the victim's one request and counts turns until it is served, counting
	// the turn in service and its own; after each turn the runaway refills.
	waitTurns := func(s *tq, victim string, runaway []string, refill func(*tq)) int {
		if !s.send(victim) {
			panic("victim refused")
		}
		for n := 1; ; n++ {
			got := s.step()
			if refill != nil {
				refill(s)
			} else {
				keepFull(s, runaway)
			}
			if got == victim {
				return n + 1
			}
			if n > 200000 {
				return -1
			}
		}
	}
	run := func(name string, victim string, runaway []string, bound int) {
		s := newTQ()
		keepFull(s, runaway)
		worst := 0
		for i := 0; i < 20; i++ {
			// Let the runaway have a few turns between the victim's requests.
			for j := 0; j < 7; j++ {
				s.step()
				keepFull(s, runaway)
			}
			worst = max(worst, waitTurns(s, victim, runaway, nil))
		}
		verdict := "within"
		if worst > bound || worst < 0 {
			verdict = "OVER"
			broke(&ok, "%s: victim waited %d turns, bound %d", name, worst, bound)
		}
		say("%-80s worst of 20: %d turns (bound %d, %s)", name, worst, bound, verdict)
	}

	// T1/T2: a deep victim against a shallow runaway, and the reverse. The runaway is 8 actors in
	// 8 sub-tenants each, every actor kept at its share.
	var shallow, deepRun []string
	for t := 0; t < 8; t++ {
		for a := 0; a < 8; a++ {
			shallow = append(shallow, fmt.Sprintf("root/a/s%d/r%d", t, a))
			deepRun = append(deepRun, fmt.Sprintf("%s/s%d/r%d", deep("root/a", 10), t, a))
		}
	}
	// At the level below root the victim's tenant has one sibling (a); below that none.
	run("T1 victim 10 deep (root/v/d1..d10) vs 64 actors in 8 sub-tenants of root/a", deep("root/v", 10)+"/vic", shallow, 3)
	run("T2 victim root/v vs 64 actors in 8 sub-tenants 10 deep under root/a", "root/v/vic", deepRun, 3)
	run("T2b both 10 deep, in sibling subtrees root/x/v/... and root/x/a/...", deep("root/x/v", 10)+"/vic",
		func() []string {
			var r []string
			for _, p := range shallow {
				r = append(r, strings.Replace(p, "root/a", deep("root/x/a", 10), 1))
			}
			return r
		}(), 3)
	// The runaway shares the victim's tenant's parent chain down to d5, then splits off.
	run("T2c victim root/v/d1..d10, runaway 64 actors under root/v/d1..d5/b", deep("root/v", 10)+"/vic",
		func() []string {
			var r []string
			for _, p := range shallow {
				r = append(r, strings.Replace(p, "root/a", deep("root/v", 5)+"/b", 1))
			}
			return r
		}(), 3)

	// T3: a runaway that moves: each request from a new actor in a new sub-tenant of its own
	// tenant, never served before, so it sorts first among its siblings.
	{
		s := newTQ()
		n := 0
		fresh := func(s *tq) {
			for s.waiting() < 4 {
				n++
				s.send(fmt.Sprintf("root/a/m%d/x%d", n, n))
			}
		}
		fresh(s)
		worst := 0
		for i := 0; i < 20; i++ {
			for j := 0; j < 5; j++ {
				s.step()
				fresh(s)
			}
			worst = max(worst, waitTurns(s, "root/v/vic", nil, fresh))
		}
		say("%-80s worst of 20: %d turns (bound 3)", "T3 runaway moving to a fresh actor in a fresh sub-tenant of root/a for every request", worst)
		if worst > 3 {
			broke(&ok, "T3: %d turns", worst)
		}
	}

	// T4: fresh siblings of the victim's own tenant, below the root: root/x/v against B fresh
	// tenants made under root/x (any admin may make them there). The stated limit is for the
	// top; this shows it holds at every level.
	for _, B := range []int{10, 100, 1000} {
		s := newTQ()
		for i := 0; i < B; i++ {
			s.send(fmt.Sprintf("root/x/f%d/w", i))
		}
		got := waitTurns(s, "root/x/v/vic", nil, func(*tq) {})
		say("%-80s %d turns", fmt.Sprintf("T4 %d fresh siblings of root/x/v, one request each, then the victim", B), got)
	}

	// T5: the forget window. A is served once; then C alone takes X turns; then A arrives,
	// then D (never served). If A is still remembered, D goes first (D's last is 0); if A was
	// forgotten, A goes first (a tie at 0, and A arrived first).
	for _, X := range []int{60000, 65536, 66000, 69000, 69632, 70000} {
		s := newTQ()
		s.send("root/A/a")
		for s.step() != "root/A/a" {
		}
		for i := 0; i < X; i++ {
			s.send("root/C/c")
			s.step()
		}
		s.send("root/A/a")
		s.send("root/D/d")
		first := s.step()
		state := "remembered"
		if first == "root/A/a" {
			state = "forgotten"
		}
		say("T5 A idle for %6d turns of others: A %s", X, state)
	}

	// T6: inconsistent ancestry. Admission places a tenant under its ancestors only if its read
	// of them succeeds; otherwise directly under the top (!), and if it cannot read the tenant
	// at all, as the zero tenant under the top (?). Victim root/v; runaway in root/a.
	{
		cases := []struct {
			name    string
			runaway []string
		}{
			{"T6a runaway root/a, all reads succeed (baseline)", []string{"root/a/r"}},
			{"T6b runaway root/a, half its requests placed with no ancestors (read failed)", []string{"root/a/r", "!root/a/r"}},
			{"T6c runaway with requests keyed to the zero tenant (tenant read failed or not yet made)", []string{"root/a/r", "?/r"}},
		}
		for _, c := range cases {
			s := newTQ()
			keepFull(s, c.runaway)
			// share: the victim keeps one request waiting at all times; count its turns in 2,000.
			s.send("root/v/vic")
			mine := 0
			for i := 0; i < 2000; i++ {
				if s.step() == "root/v/vic" {
					mine++
					s.send("root/v/vic")
				}
				keepFull(s, c.runaway)
			}
			say("%-80s victim's share %.1f %%", c.name, float64(mine)/20)
		}
		// T6d: eight honest tenants under root, each always waiting, and one actor of the zero
		// tenant. Each honest tenant should get 1/8 of the turns.
		for _, zero := range []bool{false, true} {
			s := newTQ()
			var honest []string
			for i := 0; i < 8; i++ {
				honest = append(honest, fmt.Sprintf("root/h%d/w", i))
			}
			all := honest
			if zero {
				all = append(append([]string{}, honest...), "?/z")
			}
			keepFull(s, all)
			count := map[string]int{}
			for i := 0; i < 4000; i++ {
				count[s.step()]++
				keepFull(s, all)
			}
			say("T6d 8 honest tenants always waiting, zero-tenant actor %-5v: each honest tenant %.1f %% (h0), zero tenant %.1f %%",
				zero, float64(count["root/h0/w"])/40, float64(count["?/z"])/40)
			if zero && count["?/z"] > 4000/9+50 {
				broke(&ok, "T6d: one actor keyed to the zero tenant took %.1f %% of turns against 8 honest tenants", float64(count["?/z"])/40)
			}
		}
	}
	return ok
}

// attackFairTree runs the tree cases on a real server.
func attackFairTree() bool {
	ok := true
	who := []string{"owner", "v", "z"}
	for i := 0; i < 8; i++ {
		who = append(who, fmt.Sprintf("r%d", i), fmt.Sprintf("h%d", i))
	}
	tf, tok := makeTokens("ftree", who...)
	s := newServer("ftree", tf, nil)
	s.start()
	defer s.stop()
	o := s.as(tok["owner"])
	var seq atomic.Int64
	mkpath := func(top string, n int) string {
		o.tenant(top, "root")
		p := top
		for i := 1; i <= n; i++ {
			o.tenant(fmt.Sprintf("d%d", i), p)
			p += fmt.Sprintf("/d%d", i)
		}
		return p
	}
	vDeep := mkpath("v", 10)
	aDeep := mkpath("a", 10)
	for t := 0; t < 8; t++ {
		o.tenant(fmt.Sprintf("s%d", t), "a")
		o.tenant(fmt.Sprintf("s%d", t), aDeep)
	}
	for i := 0; i < 8; i++ {
		o.tenant(fmt.Sprintf("h%d", i), "root")
	}

	// loop runs closed-loop writers; each sends its next request as soon as the last returns.
	type loopRes struct{ com, ref, other atomic.Int64 }
	loop := func(stop *atomic.Bool, wg *sync.WaitGroup, actor string, tenants func(i int64) string, res *loopRes) {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c := s.as(tok[actor])
			for i := int64(0); !stop.Load(); i++ {
				code, _, err := c.apply(tenants(i), "", wl(fmt.Sprintf("x%d", seq.Add(1))))
				switch {
				case err == nil && code == 200:
					res.com.Add(1)
				case err == nil && code == http.StatusTooManyRequests:
					res.ref.Add(1)
				default:
					res.other.Add(1)
				}
			}
		}()
	}
	victim := func(tenant string, n int) (time.Duration, int64, int64) {
		c := s.as(tok["v"])
		var worst time.Duration
		var gap, turns int64
		for i := 0; i < n; i++ {
			st := o.status()
			before, tb := int64(st["applied"]), int64(st["admit_turns"])
			t0 := time.Now()
			code, r, err := c.apply(tenant, "", wl(fmt.Sprintf("v%d", seq.Add(1))))
			d := time.Since(t0)
			if err != nil || code != 200 {
				say("    victim in %s: HTTP %d %v %s", tenant, code, err, r.short())
				return 999 * time.Second, -1, -1
			}
			worst = max(worst, d)
			gap = max(gap, idx(r)-before)
			turns = max(turns, int64(o.status()["admit_turns"])-tb)
			time.Sleep(20 * time.Millisecond)
		}
		return worst, gap, turns
	}

	// R1, R2: deep victim vs shallow runaway and the reverse. The runaway is 8 actors, two
	// closed-loop writers each, rotating over 8 sub-tenants.
	for _, c := range []struct{ name, victimT, runBase string }{
		{"R1 victim 10 deep under root/v; runaway 8 actors x 2 writers over root/a/s0..s7", vDeep, "a"},
		{"R2 victim root/v; runaway 8 actors x 2 writers over 8 sub-tenants 10 deep under root/a", "v", aDeep},
	} {
		var stop atomic.Bool
		var wg sync.WaitGroup
		res := &loopRes{}
		for a := 0; a < 8; a++ {
			for k := 0; k < 2; k++ {
				loop(&stop, &wg, fmt.Sprintf("r%d", a), func(i int64) string { return fmt.Sprintf("%s/s%d", c.runBase, i%8) }, res)
			}
		}
		time.Sleep(500 * time.Millisecond)
		worst, gap, _ := victim(c.victimT, 10)
		st := o.status()
		stop.Store(true)
		wg.Wait()
		say("%-90s worst of 10: %.1f ms, %d entries between send and commit (turn p50 %.2f ms, max %.1f); runaway committed %d, refused Q0101 %d",
			c.name, float64(worst.Microseconds())/1000, gap, st["admit_recent_p50_ms"], st["admit_recent_max_ms"], res.com.Load(), res.ref.Load())
		if gap > 5 {
			broke(&ok, "%s: %d entries ahead of the victim", c.name, gap)
		}
	}

	// R3: writes keyed to the zero tenant. A request for a tenant that does not exist is keyed
	// with the zero tenant (admission's key cannot read it), so it waits directly under the
	// queue's top, beside the root. Eight honest tenants each run one closed-loop writer;
	// count their commits over 6 s, without and with one actor sending (refused) writes to a
	// tenant that does not exist, from 4 connections.
	for _, withZero := range []bool{false, true} {
		var stop atomic.Bool
		var wg sync.WaitGroup
		hon := make([]*loopRes, 8)
		for i := range hon {
			hon[i] = &loopRes{}
			t := fmt.Sprintf("h%d", i)
			loop(&stop, &wg, fmt.Sprintf("h%d", i), func(int64) string { return t }, hon[i])
		}
		zr := &loopRes{}
		if withZero {
			for k := 0; k < 4; k++ {
				loop(&stop, &wg, "z", func(i int64) string { return fmt.Sprintf("nosuch%d", i) }, zr)
			}
		}
		time.Sleep(500 * time.Millisecond)
		t0 := int64(o.status()["admit_turns"])
		var c0 int64
		for _, h := range hon {
			c0 += h.com.Load()
		}
		time.Sleep(6 * time.Second)
		t1 := int64(o.status()["admit_turns"])
		var c1 int64
		for _, h := range hon {
			c1 += h.com.Load()
		}
		stop.Store(true)
		wg.Wait()
		say("R3 8 honest tenants x 1 closed-loop writer; zero-tenant writer %-5v: %d turns in 6 s, honest commits %d (%.0f %% of turns); zero-tenant requests answered: %d 200, %d 429, %d other",
			withZero, t1-t0, c1-c0, 100*float64(c1-c0)/float64(max(1, t1-t0)), zr.com.Load(), zr.ref.Load(), zr.other.Load())
	}
	{
		c := s.as(tok["z"])
		code, r, _ := c.apply("nosuch", "", wl("x"))
		say("    a write to a tenant that does not exist: HTTP %d %s", code, r.short())
	}

	// R3b: the race that makes zero-tenant turns useful: create tenant root/a/n<i> and, at
	// once, write into it. The write is keyed before the tenant exists.
	{
		c := s.as(tok["r0"])
		var com, other int
		for i := 0; i < 50; i++ {
			var wg sync.WaitGroup
			var code2 int
			wg.Add(2)
			go func() { defer wg.Done(); c.apply("a", "", put("tenant", fmt.Sprintf("n%d", i), map[string]any{"description": "x"})) }()
			go func() {
				defer wg.Done()
				time.Sleep(200 * time.Microsecond)
				code2, _, _ = c.apply(fmt.Sprintf("a/n%d", i), "", wl("w"))
			}()
			wg.Wait()
			if code2 == 200 {
				com++
			} else {
				other++
			}
		}
		say("R3b create root/a/n<i> and write into it at once, 50 times: the write committed %d, refused %d (a committed one was keyed to the zero tenant if it arrived first)", com, other)
	}

	// R4: a read flood. 32 clients list a tenant of 2,000 workloads in a loop, holding the
	// store's 4 read connections. The victim applies 10 times.
	{
		for b := 0; b < 4; b++ {
			var ch []chg
			for i := 0; i < 500; i++ {
				ch = append(ch, wl(fmt.Sprintf("big%d-%d", b, i)))
			}
			o.must("h7", ch...)
		}
		base, _, _ := victim("v", 5)
		var stop atomic.Bool
		var wg sync.WaitGroup
		var reads, rerr atomic.Int64
		var rlat []time.Duration
		var mu sync.Mutex
		for i := 0; i < 32; i++ {
			wg.Add(1)
			go func() {
				defer wg.Done()
				c := s.as(tok["r1"])
				for !stop.Load() {
					t0 := time.Now()
					code, _, err := c.call("GET", "/v1/objects?tenant=root/h7&kind=workload", nil)
					if err != nil || code != 200 {
						rerr.Add(1)
					} else {
						reads.Add(1)
						mu.Lock()
						rlat = append(rlat, time.Since(t0))
						mu.Unlock()
					}
				}
			}()
		}
		time.Sleep(time.Second)
		c := s.as(tok["v"])
		var lat []time.Duration
		fails := map[int]int{}
		for i := 0; i < 10; i++ {
			t0 := time.Now()
			code, r, err := c.apply("v", "", wl(fmt.Sprintf("v%d", seq.Add(1))))
			lat = append(lat, time.Since(t0))
			if err != nil || code != 200 {
				fails[code]++
				if fails[code] == 1 {
					say("    victim under the read flood: HTTP %d %v %s", code, err, r.short())
				}
			}
		}
		stop.Store(true)
		wg.Wait()
		sort.Slice(lat, func(i, j int) bool { return lat[i] < lat[j] })
		sort.Slice(rlat, func(i, j int) bool { return rlat[i] < rlat[j] })
		p := func(d []time.Duration, q float64) float64 {
			if len(d) == 0 {
				return -1
			}
			return float64(d[int(q*float64(len(d)-1))].Microseconds()) / 1000
		}
		say("R4 read flood, 32 clients listing 2,000 workloads: %d reads (p50 %.0f ms), %d read errors; victim apply alone worst %.1f ms, under the flood p50 %.0f ms max %.0f ms, failures by HTTP code %v",
			reads.Load(), p(rlat, 0.5), rerr.Load(), float64(base.Microseconds())/1000, p(lat, 0.5), p(lat, 1), fails)
	}
	invariants(&ok, o, "after the tree cases")
	return ok
}
