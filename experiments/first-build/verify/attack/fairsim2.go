package main

// Second pass, at f285bcb: the least-recently-served queue, driven turn by turn in the sim.

import (
	"fmt"
	"math/rand"
	"time"

	"github.com/oldsj/k8s-nextgen/internal/fairq"
	"github.com/oldsj/k8s-nextgen/internal/ident"
)

func attackFairSim2() bool {
	ok := true
	T := func() ident.ID { return ident.New() }
	refillAll := func(s *sim, k fairq.Key) {
		for s.enqueue(k, k.Actor) {
		}
	}

	// F1: closed-loop runaways of 1 to 8 writers. Each writer has one request out; just before its turn
	// ends it sends the next (the most eager timing: no gap at all). Writers are one actor
	// (refused over 4 waiting, and retried at the next turn) or one actor each. The victim is a
	// closed-loop writer of its own, in another tenant (bound n + 1 = 3, n = 2 tenants) or in
	// the runaway's tenant as another actor (bound 1 + (n-1) + (m-1)n + 1 = 3, n = 1, m = 2;
	// with k runaway actors m = k + 1).
	for _, sameActor := range []bool{true, false} {
		for _, sameTenant := range []bool{false, true} {
			line := ""
			for k := 1; k <= 8; k++ {
				s := newSim()
				R := T()
				V := T()
				if sameTenant {
					V = R
				}
				vk := fairq.Key{Tenant: V, Actor: "v"}
				key := func(i int) fairq.Key {
					if sameActor {
						return fairq.Key{Tenant: R, Actor: "r"}
					}
					return fairq.Key{Tenant: R, Actor: fmt.Sprintf("r%d", i)}
				}
				pending := []int{} // writers refused, retrying at the next turn
				for i := 0; i < k; i++ {
					if !s.enqueue(key(i), fmt.Sprint(i)) {
						pending = append(pending, i)
					}
				}
				s.enqueue(vk, "v")
				worst, waited := 0, 1
				var prev *simGrant
				for turn := 0; turn < 3000; turn++ {
					// The writer served last turn sends its next now, during this turn.
					if prev != nil && prev.label != "v" {
						var i int
						fmt.Sscan(prev.label, &i)
						if !s.enqueue(key(i), prev.label) {
							pending = append(pending, i)
						}
					}
					if prev != nil && prev.label == "v" {
						s.enqueue(vk, "v")
						waited = 1
					}
					var still []int
					for _, i := range pending {
						if !s.enqueue(key(i), fmt.Sprint(i)) {
							still = append(still, i)
						}
					}
					pending = still
					g := s.next()
					waited++
					if g.label == "v" {
						worst = max(worst, waited)
					}
					prev = &g
				}
				bound := 3
				if sameTenant && !sameActor {
					bound = 1 + 0 + k*1 + 1
				}
				line += fmt.Sprintf(" k=%d:%d(≤%d)", k, worst, bound)
				if worst > bound || worst == 0 {
					broke(&ok, "F1: closed-loop runaway of %d writers (same actor %v, same tenant %v): the victim's worst wait was %d turns, bound %d", k, sameActor, sameTenant, worst, bound)
				}
			}
			say("F1  closed-loop runaway, writers in one actor %-5v, victim in its tenant %-5v: worst turns%s", sameActor, sameTenant, line)
		}
	}

	// F2: a writer rotating over many actors of the victim's tenant, each actor sending once in
	// turn, so each looks never served the first time. The victim is a closed-loop actor there.
	for _, actors := range []int{16, 64, 256} {
		s := newSim()
		R := T()
		vk := fairq.Key{Tenant: R, Actor: "v"}
		s.enqueue(vk, "v")
		next := 0
		send := func() {
			s.enqueue(fairq.Key{Tenant: R, Actor: fmt.Sprintf("a%d", next%actors)}, "a")
			next++
		}
		send()
		send()
		worst, waited, vserved := 0, 1, 0
		for turn := 0; turn < 4*actors; turn++ {
			g := s.next()
			waited++
			if g.label == "v" {
				worst = max(worst, waited)
				waited = 1
				vserved++
				s.enqueue(vk, "v")
			} else {
				send()
			}
		}
		say("F2  a writer rotating over %3d actors in the victim's tenant (2 requests out at a time): victim served %d of %d turns, worst wait %d (stated per-actor bound with at most 3 actors waiting: 4)", actors, vserved, 4*actors, worst)
		if worst > 4 {
			broke(&ok, "F2: with at most 3 actors waiting in its tenant, the victim actor waited %d turns (stated bound 4)", worst)
		}
	}
	// The same rotation with every actor keeping 4 waiting, against the same victim.
	{
		s := newSim()
		R := T()
		vk := fairq.Key{Tenant: R, Actor: "v"}
		s.enqueue(vk, "v")
		s.next()
		s.enqueue(vk, "v") // v has been served once, so it is no longer new
		for a := 0; a < 64; a++ {
			refillAll(s, fairq.Key{Tenant: R, Actor: fmt.Sprintf("a%d", a)})
		}
		turns := 1
		for ; turns < 2000; turns++ {
			g := s.next()
			if g.label == "v" {
				break
			}
			refillAll(s, g.key)
		}
		say("F2b 64 never-served actors, 4 waiting each, arrive just after the victim actor (served once) in its tenant: victim served at turn %d (per-actor bound with m = 65: %d)", turns+1, 1+0+64+1)
	}

	// F2c: the same with tenants that already exist and have all been served, so none is new:
	// the writer keeps only 2 requests out, each in the next of N tenants. Only 3 tenants are
	// ever waiting at once, so the stated bound is n + 1 = 4 turns.
	for _, N := range []int{4, 16, 64} {
		s := newSim()
		var ts []fairq.Key
		for i := 0; i < N; i++ {
			k := fairq.Key{Tenant: T(), Actor: "r"}
			ts = append(ts, k)
			s.enqueue(k, "r")
			s.next()
		}
		vk := fairq.Key{Tenant: T(), Actor: "v"}
		s.enqueue(vk, "v")
		s.next() // the victim has been served too, after all of them
		s.enqueue(vk, "v")
		next := 0
		send := func() { s.enqueue(ts[next%N], "r"); next++ }
		send()
		send()
		worst, waited, vserved, maxWaiting := 0, 1, 0, 0
		for turn := 0; turn < 8*N; turn++ {
			maxWaiting = max(maxWaiting, len(s.q.Stats().Waiting))
			g := s.next()
			waited++
			if g.label == "v" {
				worst = max(worst, waited)
				waited = 1
				vserved++
				s.enqueue(vk, "v")
			} else {
				send()
			}
		}
		say("F2c a writer keeping 2 requests out, rotating over %2d served tenants: at most %d tenants waiting at once, victim served %d of %d turns, worst wait %d (stated bound n + 1 = %d)", N, maxWaiting, vserved, 8*N, worst, maxWaiting+1)
		if worst > maxWaiting+1 {
			broke(&ok, "F2c: with at most %d tenants waiting, the victim tenant waited %d turns: n in the bound is every tenant served less recently that writes during the wait, not the tenants waiting", maxWaiting, worst)
		}
	}

	// F3: fresh tenants. A writer that can create tenants puts B new tenants in one changeset
	// (one turn of its own tenant), then sends one request into each. A never-served tenant goes
	// ahead of every served one, so the victim (a closed-loop tenant, served before) waits for
	// all of them each round.
	for _, B := range []int{0, 10, 100, 1000} {
		s := newSim()
		root := fairq.Key{Tenant: T(), Actor: "c"} // the tenant the attacker creates tenants in
		vk := fairq.Key{Tenant: T(), Actor: "v"}
		s.enqueue(vk, "v")
		s.enqueue(root, "create")
		worst, waited, vserved, total := 0, 1, 0, 6000
		for turn := 0; turn < total; turn++ {
			g := s.next()
			waited++
			switch g.label {
			case "v":
				worst = max(worst, waited)
				waited = 1
				vserved++
				s.enqueue(vk, "v")
			case "create":
				for i := 0; i < B; i++ {
					s.enqueue(fairq.Key{Tenant: T(), Actor: "c"}, "fresh")
				}
				s.enqueue(root, "create")
			}
		}
		say("F3  a writer creating %4d tenants per turn of its own and writing once into each: the victim got %5.1f%% of %d turns, worst wait %d turns", B, 100*float64(vserved)/float64(total), total, worst)
		if B == 1000 && worst > 3 {
			say("    the n + 1 bound holds only with n the number of tenants waiting, and the writer chooses n: here up to %d", B+2)
		}
	}

	// F4: waiting out the record. X_j is served once at the start; other tenants A and B then
	// keep a turn waiting. After K_j turns X_j sends, then a never-served tenant N_j sends. If X_j
	// is still remembered it is behind N_j (it was served; N_j never was). Once forgotten it is
	// "never served" too, and goes first by arrival. The flip shows how many turns the record
	// really lasts. The queue counts both arrivals and grants on one sequence.
	{
		s := newSim()
		A, B := fairq.Key{Tenant: T(), Actor: "a"}, fairq.Key{Tenant: T(), Actor: "b"}
		probes := []int{16000, 30000, 32000, 34000, 40000, 60000, 66000, 70000}
		var xs []fairq.Key
		for range probes {
			x := fairq.Key{Tenant: T(), Actor: "x"}
			s.enqueue(x, "x")
			s.next()
			xs = append(xs, x)
		}
		s.enqueue(A, "a")
		s.enqueue(B, "b")
		turn, line := 0, ""
		start := time.Now()
		for j, K := range probes {
			for ; turn < K; turn++ {
				g := s.next()
				s.enqueue(g.key, g.label)
			}
			s.enqueue(xs[j], "x")
			s.enqueue(fairq.Key{Tenant: T(), Actor: "n"}, "n")
			first := ""
			for first == "" {
				g := s.next()
				turn++
				switch g.label {
				case "x", "n":
					first = g.label
				default:
					s.enqueue(g.key, g.label)
				}
			}
			s.next() // the other of the two
			turn++
			state := "remembered"
			if first == "x" {
				state = "forgotten"
			}
			line += fmt.Sprintf(" %d:%s", K, state)
		}
		say("F4  a tenant served once, after K turns of two other tenants (K:state):%s (%.0f s)", line, time.Since(start).Seconds())
	}

	// F5: the stated bounds, under random load. Tenants and actors come and go at random, some
	// keep turns waiting and some write in a closed loop; fresh tenants and actors appear. For
	// each request that arrives when its tenant has nothing waiting, the turns until its tenant
	// is served must be at most n + 1; for each that arrives when its actor has nothing waiting,
	// the turns until it is served must be at most 1 + (n-1) + (m-1)n + 1. n and m are the most
	// tenants waiting, and actors waiting in its tenant, seen while it waited.
	{
		rng := rand.New(rand.NewSource(7))
		s := newSim()
		var tenants []ident.ID
		for i := 0; i < 6; i++ {
			tenants = append(tenants, T())
		}
		type req struct {
			k              fairq.Key
			at             int
			tenantFirst    bool
			actorFirst     bool
			tenantServedAt int
			nmax, mmax     int
			label          string
		}
		waiting := map[string]*req{}
		var order []string
		tenantsWaiting := func() (map[ident.ID]int, map[ident.ID]map[string]bool) {
			tw := map[ident.ID]int{}
			aw := map[ident.ID]map[string]bool{}
			for _, l := range order {
				r := waiting[l]
				tw[r.k.Tenant]++
				if aw[r.k.Tenant] == nil {
					aw[r.k.Tenant] = map[string]bool{}
				}
				aw[r.k.Tenant][r.k.Actor] = true
			}
			return tw, aw
		}
		seq := 0
		send := func(k fairq.Key, turn int) {
			tw, aw := tenantsWaiting()
			seq++
			l := fmt.Sprintf("q%d", seq)
			r := &req{k: k, at: turn, tenantFirst: tw[k.Tenant] == 0, actorFirst: !aw[k.Tenant][k.Actor], label: l}
			if s.enqueue(k, l) {
				waiting[l] = r
				order = append(order, l)
			}
		}
		tViol, aViol, tChecked, aChecked, worstT, worstA := 0, 0, 0, 0, 0, 0
		for turn := 1; turn <= 20000; turn++ {
			for i := rng.Intn(4); i > 0; i-- {
				var t ident.ID
				if rng.Intn(50) == 0 {
					t = T()
					tenants = append(tenants, t)
				} else {
					t = tenants[rng.Intn(len(tenants))]
				}
				a := fmt.Sprintf("a%d", rng.Intn(4))
				if rng.Intn(80) == 0 {
					a = fmt.Sprintf("fresh%d", turn)
				}
				send(fairq.Key{Tenant: t, Actor: a}, turn)
			}
			for len(order) == 0 { // the sim needs a turn waiting to hand out
				send(fairq.Key{Tenant: tenants[rng.Intn(len(tenants))], Actor: fmt.Sprintf("a%d", rng.Intn(4))}, turn)
			}
			tw, aw := tenantsWaiting()
			for _, l := range order {
				r := waiting[l]
				r.nmax = max(r.nmax, len(tw))
				r.mmax = max(r.mmax, len(aw[r.k.Tenant]))
			}
			g := s.next()
			for _, l := range order {
				r := waiting[l]
				if r.tenantFirst && r.tenantServedAt == 0 && g.key.Tenant == r.k.Tenant {
					r.tenantServedAt = turn
					w := turn - r.at + 2
					tChecked++
					worstT = max(worstT, w-(r.nmax+1))
					if w > r.nmax+1 {
						tViol++
					}
				}
			}
			r := waiting[g.label]
			if r != nil {
				if r.actorFirst {
					w := turn - r.at + 2
					b := 1 + (r.nmax - 1) + (r.mmax-1)*r.nmax + 1
					aChecked++
					worstA = max(worstA, w-b)
					if w > b {
						aViol++
					}
				}
				delete(waiting, g.label)
				for i, l := range order {
					if l == g.label {
						order = append(order[:i], order[i+1:]...)
						break
					}
				}
			}
		}
		say("F5  random load, 20,000 turns, %d tenants seen: tenant bound n + 1 checked %d times, exceeded %d (worst margin %+d); actor bound checked %d times, exceeded %d (worst margin %+d)",
			len(tenants), tChecked, tViol, worstT, aChecked, aViol, worstA)
		if tViol > 0 || aViol > 0 {
			broke(&ok, "F5: the stated bounds were exceeded under random load (tenant %d, actor %d times)", tViol, aViol)
		}
	}

	// F6: the cost of a dispatch. The queue scans every remembered tenant at each turn.
	for _, n := range []int{1000, 20000} {
		s := newSim()
		for i := 0; i < n; i++ {
			s.enqueue(fairq.Key{Tenant: T(), Actor: "a"}, "a")
		}
		turns := min(2000, n-1)
		t0 := time.Now()
		for i := 0; i < turns; i++ {
			s.next()
		}
		say("F6  %5d tenants waiting: %.1f µs a turn in the sim (scan, grant and the sim's own channel)", n, float64(time.Since(t0).Microseconds())/float64(turns))
	}
	return ok
}
