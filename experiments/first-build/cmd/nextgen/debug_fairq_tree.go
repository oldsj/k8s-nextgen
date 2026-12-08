package main

import (
	"context"
	"errors"
	"fmt"
	"math/rand"
	"strings"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

// The tree cases of `debug fairq --tree`: the real queue driven one turn at a
// time, so turn order is exact, with tenants placed in a tree by WaitIn as
// admission places them. Every request is checked against the bound in the
// fairq package comment:
//
//	W <= 1 + (k+1) * (1+s_1) * (1+s_2) * ... * (1+s_d)
//
// W counts the turn in service at its arrival and its own turn; k is its
// actor's turns ahead of it; s_i is the number of distinct siblings of the
// i-th node on its path given a turn during its wait.

type tsim struct {
	q      *fairq.Queue
	ids    map[string]ident.ID
	grants chan tgrant
	cur    *fairq.Turn
	turn   int
	open   []*treq        // requests waiting, in arrival order
	ahead  map[string]int // turns waiting per actor path

	checked, broke, worstMargin int
	quiet                       bool          // no tracking or checks: T6
	inEnd, maxEnd               time.Duration // time spent in End, which dispatches the next turn
}

type tgrant struct {
	r *treq
	t *fairq.Turn
}

type treq struct {
	path  []string // tenants from the root down, then the actor
	label string
	at, k int
	sib   []map[string]bool
}

func newTsim() *tsim {
	s := &tsim{q: fairq.New(fairq.Options{}), ids: map[string]ident.ID{}, grants: make(chan tgrant, 1<<16), ahead: map[string]int{}, worstMargin: -1 << 30}
	t, _ := s.q.Wait(context.Background(), fairq.Key{Tenant: s.id("start"), Actor: "start"})
	s.cur = t
	return s
}

func (s *tsim) id(name string) ident.ID {
	if x, ok := s.ids[name]; ok {
		return x
	}
	x := ident.New()
	s.ids[name] = x
	return x
}

func (s *tsim) waiting() int {
	n := 0
	for _, w := range s.q.Stats().Waiting {
		n += w
	}
	return n
}

// send queues one request for the actor at the end of path ("root/r/a" is
// actor a in tenant root/r). It returns false if refused over its share.
func (s *tsim) send(path, label string) bool {
	p := strings.Split(path, "/")
	var anc []ident.ID
	for i := range len(p) - 2 {
		anc = append(anc, s.id(strings.Join(p[:i+1], "/")))
	}
	k := fairq.Key{Tenant: s.id(strings.Join(p[:len(p)-1], "/")), Actor: p[len(p)-1]}
	r := &treq{path: p, label: label, at: s.turn, k: s.ahead[path]}
	for range p {
		r.sib = append(r.sib, map[string]bool{})
	}
	before := s.waiting()
	errc := make(chan error, 1)
	go func() {
		t, err := s.q.WaitIn(context.Background(), anc, k)
		if err != nil {
			errc <- err
			return
		}
		s.grants <- tgrant{r, t}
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
			if s.quiet {
				return true
			}
			s.open = append(s.open, r)
			s.ahead[path]++
			return true
		}
		time.Sleep(10 * time.Microsecond)
	}
}

// next ends the turn out, gives the next, records it against every waiting
// request, and checks the bound for the one served.
func (s *tsim) next() *treq {
	t0 := time.Now()
	s.cur.End()
	d := time.Since(t0)
	s.inEnd += d
	s.maxEnd = max(s.maxEnd, d)
	g := <-s.grants
	s.cur = g.t
	s.turn++
	if s.quiet {
		return g.r
	}
	for i, r := range s.open {
		if r == g.r {
			s.open = append(s.open[:i], s.open[i+1:]...)
			break
		}
	}
	gp := g.r.path
	for _, r := range s.open {
		for i := 0; i < len(r.path) && i < len(gp); i++ {
			if r.path[i] != gp[i] {
				r.sib[i][strings.Join(gp[:i+1], "/")] = true
				break
			}
		}
	}
	r := g.r
	s.ahead[strings.Join(r.path, "/")]--
	w := s.turn - r.at + 1
	b := r.k + 1
	for _, m := range r.sib {
		b *= 1 + len(m)
	}
	b++
	s.checked++
	s.worstMargin = max(s.worstMargin, w-b)
	if w > b {
		s.broke++
		if s.broke <= 3 {
			fmt.Printf("  BROKE: %s waited %d turns, bound %d\n", strings.Join(r.path, "/"), w, b)
		}
	}
	return r
}

func (s *tsim) bound() string {
	return fmt.Sprintf("bound checked for %d requests, exceeded %d times, worst margin %+d", s.checked, s.broke, s.worstMargin)
}

func debugFairqTree() bool {
	ok := true
	check := func(s *tsim) {
		if s.broke > 0 {
			ok = false
		}
	}
	fmt.Println("tree cases: the real queue, one turn at a time; tenants placed under their ancestors from root")

	// T1: a closed-loop runaway of k writers in root/r, as one actor (refused over 4 and
	// retried each turn) or one actor each. Each writer sends its next just before its turn
	// ends. The victim writes in a closed loop in root/v, or as actor v in root/r.
	for _, oneActor := range []bool{true, false} {
		for _, same := range []bool{false, true} {
			line := ""
			for k := 1; k <= 8; k++ {
				s := newTsim()
				w := func(i int) string {
					if oneActor {
						return "root/r/r"
					}
					return fmt.Sprintf("root/r/r%d", i)
				}
				vp := "root/v/v"
				if same {
					vp = "root/r/v"
				}
				var pending []int
				for i := range k {
					if !s.send(w(i), fmt.Sprint(i)) {
						pending = append(pending, i)
					}
				}
				s.send(vp, "v")
				worst, last := 0, 0
				var prev *treq
				for range 600 {
					if prev != nil {
						if prev.label == "v" {
							s.send(vp, "v")
						} else {
							var i int
							fmt.Sscan(prev.label, &i)
							if !s.send(w(i), prev.label) {
								pending = append(pending, i)
							}
						}
					}
					var still []int
					for _, i := range pending {
						if !s.send(w(i), fmt.Sprint(i)) {
							still = append(still, i)
						}
					}
					pending = still
					prev = s.next()
					if prev.label == "v" {
						worst = max(worst, s.turn-last)
						last = s.turn
					}
				}
				check(s)
				line += fmt.Sprintf(" %d:%d", k, worst+1)
			}
			fmt.Printf("T1  closed-loop runaway in root/r, writers as one actor %-5v; victim in root/r %-5v: worst wait by writers%s\n", oneActor, same, line)
		}
	}

	// T2: a writer rotating over N sub-tenants of its own tenant root/r, 2 requests out, each
	// into the next sub-tenant. The victim writes in a closed loop in root/v.
	for _, n := range []int{16, 64, 256} {
		s := newTsim()
		s.send("root/v/v", "v")
		next := 0
		send := func() { s.send(fmt.Sprintf("root/r/s%d/a", next%n), "a"); next++ }
		send()
		send()
		worst, last, served, turns := 0, 0, 0, 4*n
		for range turns {
			if r := s.next(); r.label == "v" {
				worst = max(worst, s.turn-last)
				last = s.turn
				served++
				s.send("root/v/v", "v")
			} else {
				send()
			}
		}
		check(s)
		fmt.Printf("T2  a writer rotating over %3d sub-tenants of root/r: victim in root/v got %4.1f%% of %d turns, worst wait %d; %s\n",
			n, 100*float64(served)/float64(turns), turns, worst+1, s.bound())
	}

	// T3 and T4: a writer that creates B tenants in one turn of its own and then writes once
	// into each; under its own tenant root/r (T3), and directly under root (T4, the limit
	// that remains). The victim writes in a closed loop in root/v.
	for _, under := range []string{"root/r", "root"} {
		for _, b := range []int{10, 100, 1000} {
			s := newTsim()
			s.send("root/v/v", "v")
			s.send("root/r/c", "create")
			worst, last, served, turns, batch := 0, 0, 0, 4000, 0
			for range turns {
				switch r := s.next(); r.label {
				case "v":
					worst = max(worst, s.turn-last)
					last = s.turn
					served++
					s.send("root/v/v", "v")
				case "create":
					batch++
					for i := range b {
						s.send(fmt.Sprintf("%s/f%d-%d/c", under, batch, i), "fresh")
					}
					s.send("root/r/c", "create")
				}
			}
			check(s)
			name := "T3"
			if under == "root" {
				name = "T4"
			}
			fmt.Printf("%s  %4d fresh tenants under %-6s each turn of root/r, one write into each: victim got %4.1f%% of %d turns, worst wait %d; %s\n",
				name, b, under, 100*float64(served)/float64(turns), turns, worst+1, s.bound())
		}
	}

	// T5: random load on a tree three deep below root, with fresh tenants and actors, closed-
	// loop writers and writers that keep turns waiting.
	{
		rng := rand.New(rand.NewSource(7))
		s := newTsim()
		tenants := []string{"root"}
		for i := range 4 {
			t := fmt.Sprintf("root/t%d", i)
			tenants = append(tenants, t)
			for j := range 2 {
				tenants = append(tenants, fmt.Sprintf("%s/u%d", t, j))
			}
		}
		pick := func() string {
			t := tenants[rng.Intn(len(tenants))]
			if rng.Intn(60) == 0 && strings.Count(t, "/") < 3 {
				t = fmt.Sprintf("%s/n%d", t, s.turn)
				tenants = append(tenants, t)
			}
			a := fmt.Sprintf("a%d", rng.Intn(3))
			if rng.Intn(80) == 0 {
				a = fmt.Sprintf("fresh%d", s.turn)
			}
			return t + "/" + a
		}
		t0 := time.Now()
		for range 20000 {
			for i := rng.Intn(3); i > 0; i-- {
				s.send(pick(), "x")
			}
			for len(s.open) == 0 {
				s.send(pick(), "x")
			}
			if r := s.next(); rng.Intn(2) == 0 {
				s.send(strings.Join(r.path, "/"), "x") // a closed-loop writer sends again at once
			}
		}
		check(s)
		fmt.Printf("T5  random load, 20,000 turns, %d tenants up to 3 deep below root: %s (%.0f s)\n", len(tenants), s.bound(), time.Since(t0).Seconds())
	}

	// T6: the cost of a dispatch with many tenants waiting, flat and three deep.
	for _, deep := range []bool{false, true} {
		for _, n := range []int{1000, 20000} {
			s := newTsim()
			s.quiet = true
			for i := range n {
				p := fmt.Sprintf("root/t%d/a", i)
				if deep {
					p = fmt.Sprintf("root/g%d/h%d/t%d/a", i%10, i%100, i)
				}
				s.send(p, "a")
			}
			turns := min(5000, n-1) // past 4,096 turns, End also runs the sweep that forgets idle nodes
			t1 := time.Now()
			for range turns {
				s.next()
			}
			fmt.Printf("T6  %5d tenants waiting, %s, %d turns: End, which dispatches, %.2f µs a turn, longest %.0f µs; %.1f µs a turn with the sim's channel\n",
				n, map[bool]string{false: "one level below root", true: "three levels below root"}[deep], turns,
				float64(s.inEnd.Nanoseconds())/1000/float64(turns), float64(s.maxEnd.Nanoseconds())/1000, float64(time.Since(t1).Microseconds())/float64(turns))
		}
	}
	return ok
}
